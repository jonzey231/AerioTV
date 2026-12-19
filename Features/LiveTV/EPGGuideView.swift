import Combine
import SwiftUI
import SwiftData
import os
import Combine  // Xcode 26.5 requires explicit Combine import for the
               // Timer.publish().autoconnect() (Publishers.Autoconnect)
               // stored-property type; transitive SwiftUI import no longer suffices.

// MARK: - EPG Guide Program
/// A program block in the guide grid. Carries enough data to render a cell
/// and to play the associated channel.
struct GuideProgram: Identifiable, Equatable {
    var id: String { "\(channelID)-\(title)-\(start.timeIntervalSinceReferenceDate)" }
    let channelID: String  // matches ChannelDisplayItem.id
    let title: String
    let description: String
    let start: Date
    let end: Date
    let category: String

    /// v1.7.x: Dispatcharr's `ProgramData.id` (server-side primary key)
    /// when the program came from `/api/epg/grid/`. Used by ProgramInfoView
    /// to lazy-load `<category>` data via `/api/epg/programs/<id>/` for
    /// programs that the bulk grid intentionally strips categories from.
    /// Nil for programs sourced from XMLTV streams or Xtream Codes (those
    /// paths already carry categories inline, no detail call needed).
    let programID: Int?

    // MARK: EPG badge metadata (guide/list/info-sheet badges)
    // `isLiveBroadcast` is the feed's XMLTV `<live/>` / Dispatcharr
    // `is_live` flag, distinct from the clock-derived `isLive` below.
    let subTitle: String?
    let season: Int?
    let episode: Int?
    let isNew: Bool
    let isLiveBroadcast: Bool
    let isPremiere: Bool
    let isFinale: Bool
    let isRepeat: Bool
    /// Programme art from the EPG feed (XMLTV <icon>, Dispatcharr icon when
    /// the grid carries one). Defaulted last so every existing constructor
    /// call keeps compiling; the cache-load path fills it.
    var posterURL: String? = nil

    /// Computed: the program is currently airing.
    var isLive: Bool {
        let now = Date()
        return start <= now && end > now
    }

    /// Convenience initializer that defaults `programID` and the badge
    /// metadata so the dozen+ existing call sites (XMLTV merge, Xtream,
    /// dummy fillers, etc.) don't need to change. Data-bearing sites pass
    /// explicit values.
    init(channelID: String, title: String, description: String,
         start: Date, end: Date, category: String, programID: Int? = nil,
         subTitle: String? = nil, season: Int? = nil, episode: Int? = nil,
         isNew: Bool = false, isLiveBroadcast: Bool = false,
         isPremiere: Bool = false, isFinale: Bool = false, isRepeat: Bool = false,
         posterURL: String? = nil) {
        self.channelID = channelID
        self.title = title
        self.description = description
        self.start = start
        self.end = end
        self.category = category
        self.programID = programID
        self.subTitle = subTitle
        self.season = season
        self.episode = episode
        self.isNew = isNew
        self.isLiveBroadcast = isLiveBroadcast
        self.isPremiere = isPremiere
        self.isFinale = isFinale
        self.isRepeat = isRepeat
        self.posterURL = posterURL
    }
}

import SwiftData

/// One writer at a time for the on-disk EPG cache (iPad duplicates, Logan
/// 2026-10-07). `saveToCache` deletes the replaceable span and then inserts in
/// 5000-row chunks over minutes; nothing stopped a second save from starting
/// mid-insert. ipad2 log 2026-10-05: saves began at 23:50:21, 23:51:43 and
/// 23:54:34 and ran 229569, 242988 and 199169 ms, so each later save's delete
/// ran while the earlier one was still inserting, and the earlier save's later
/// chunks landed on top of the later save's full copy. Those rows came back on
/// every cache load (22:33:01.545: 5 duplicate ids right after `cache-load`).
/// Saves and swept-day writes now queue behind each other here.
actor EPGCacheWriteGate {
    static let shared = EPGCacheWriteGate()
    private var tail: Task<Void, Never>?
    private var latestTicket: [String: Int] = [:]

    /// A save that is still queued when a newer save for the same server
    /// arrives has nothing left to write: the newer snapshot replaces it.
    func ticket(for key: String) -> Int {
        let next = (latestTicket[key] ?? 0) + 1
        latestTicket[key] = next
        return next
    }

    func isLatest(_ ticket: Int, for key: String) -> Bool { latestTicket[key] == ticket }

    func run<T: Sendable>(_ label: String, _ body: @escaping @Sendable () async -> T) async -> T {
        let previous = tail
        let waitStart = CFAbsoluteTimeGetCurrent()
        let task = Task<T, Never> {
            await previous?.value
            let waited = Int((CFAbsoluteTimeGetCurrent() - waitStart) * 1000)
            if waited >= 50 { debugLog("[GUIDE] epg cache write \(label) waited \(waited)ms for the previous write") }
            return await body()
        }
        tail = Task { _ = await task.value }
        return await task.value
    }
}

extension GuideProgram {
    /// Drops entries whose `id` repeats within each channel list, keeping the
    /// first. Returns the cleaned map and how many entries were dropped.
    nonisolated static func dedupedByID(_ dict: [String: [GuideProgram]]) -> (dict: [String: [GuideProgram]], dropped: Int) {
        var out = dict
        var dropped = 0
        for (channelID, list) in dict where list.count > 1 {
            var seen = Set<String>()
            seen.reserveCapacity(list.count)
            let kept = list.filter { seen.insert($0.id).inserted }
            if kept.count != list.count {
                dropped += list.count - kept.count
                out[channelID] = kept
            }
        }
        return (out, dropped)
    }
}

// MARK: - EPG grid chunk coverage (incremental guide loading)

/// What one-day grid chunks this playlist has already fetched, persisted so a
/// relaunch refetches only what is missing or stale instead of re-downloading
/// every day of the Guide Days range (Logan 2026-09-11: the old launch path
/// refetched EVERY chunk on every launch).
///
/// Rebuildable derived data, so it goes through `AppCacheDirectory` like the
/// VOD library snapshot and the TMDB art cache: tvOS has no writable
/// Application Support. Never `try?` the write; failures are logged.
///
/// Identity follows the EPG cache rule: a record whose identity does not match
/// the current playlist/server is stale regardless of age, and both the cached
/// programs and the coverage are dropped rather than trusted.
enum EPGGridCoverage {
    /// Bump when `Chunk` changes shape; a mismatch is a miss.
    private static let schema = 1

    struct Chunk: Codable, Sendable {
        var start: Date
        var end: Date
        var fetchedAt: Date
        var programCount: Int
    }

    struct Record: Codable, Sendable {
        var identity: String
        var chunks: [Chunk]
        var at: Date
        /// Sorted "id:updated_at" over the server's EPG sources at the time the
        /// chunks were written ("id:none" for a source with no stamp, e.g. a
        /// dummy source). Dispatcharr's `ProgramData` carries no `updated_at`
        /// and a source refresh replaces that source's programs wholesale, so
        /// the source stamps are the only cheap change signal the API gives.
        /// Optional so a record written by an older build still decodes; a nil
        /// fingerprint simply reads as "unknown" and the sweep runs once.
        var sourcesFingerprint: String?
    }

    /// One file PER SERVER (Logan 2026-09-16). A single shared file made a
    /// playlist switch look like an identity change to the playlist being
    /// switched TO, which then deleted that playlist's cached EPGProgram
    /// rows and refetched the whole guide. Caches stay on disk keyed by
    /// server so switching back is instant; only deleting a playlist
    /// removes its file.
    private static func fileURL(identity: String) -> URL {
        AppCacheDirectory.url.appendingPathComponent(
            "epg-grid-coverage-\(VODLibraryCache.serverSlug(identity)).json")
    }

    /// Same shape as `VODLibraryCache.identity`: another server, base URL or
    /// account is a different guide and must not reuse this coverage.
    static func identity(serverID: String, server: ServerConnection?) -> String {
        guard let server else { return "v\(schema)|\(serverID)" }
        return "v\(schema)|\(serverID)|\(server.effectiveBaseURL)|\(server.username)"
    }

    /// Decodes off the main actor. `identityChanged` is true when a record
    /// exists but belongs to another playlist identity, which is the caller's
    /// signal to drop the cached programs too.
    static func load(identity: String) async -> (chunks: [Chunk], identityChanged: Bool, sourcesFingerprint: String?) {
        let url = fileURL(identity: identity)
        return await Task.detached(priority: .userInitiated) { () -> (chunks: [Chunk], identityChanged: Bool, sourcesFingerprint: String?) in
            guard let data = try? Data(contentsOf: url) else { return ([], false, nil) }
            guard let record = try? JSONDecoder().decode(Record.self, from: data) else {
                // Unreadable record: treat as an identity change so the guide
                // is rebuilt from the server rather than trusted blind.
                return ([], true, nil)
            }
            guard record.identity == identity else { return ([], true, nil) }
            return (record.chunks, false, record.sourcesFingerprint)
        }.value
    }

    static func save(identity: String, chunks: [Chunk], sourcesFingerprint: String?) {
        let url = fileURL(identity: identity)
        let record = Record(identity: identity, chunks: chunks, at: Date(),
                            sourcesFingerprint: sourcesFingerprint)
        Task.detached(priority: .utility) {
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try JSONEncoder().encode(record)
                try data.write(to: url, options: .atomic)
                debugLog("[EPG grid window] coverage saved: \(record.chunks.count) chunk(s)")
            } catch {
                debugLog("[EPG grid window] coverage save failed: \(error.localizedDescription)")
            }
        }
    }

    static func clear(identity: String) {
        let url = fileURL(identity: identity)
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            debugLog("[EPG grid window] coverage clear failed: \(error.localizedDescription)")
        }
    }
}

// MARK: - Guide Store
/// Manages EPG programs for the guide grid.
/// Phase 0: loads from SwiftData persistent cache (instant, survives app restart).
/// Phase 1: seeds from current-program data on each ChannelDisplayItem.
/// Phase 2: fetches upcoming programs from network (only if cache is stale).
@MainActor
final class GuideStore: ObservableObject {
    /// Singleton so non-guide views (MainTabView's initial-sync
    /// loading cover, specifically) can observe `isLoading` during
    /// the XMLTV parse. Previously GuideStore was a per-view
    /// `@StateObject` in EPGGuideView, which meant MainTabView had
    /// no visibility into whether XMLTV had finished, so the loading
    /// cover would dismiss on the faster JSON bulk path and drop
    /// the user into a partially-populated guide while XMLTV was
    /// still parsing silently.
    static let shared = GuideStore()

    /// The airing program for a channel by binary search on the start
    /// time (each channel's array is kept sorted by start). The linear
    /// `first(where: isLive)` walked up to 30 days of history per call and
    /// the channel rows called it several times per render (Time Profiler
    /// 2026-09-06: tab switches away from Live TV hung on it).
    func liveProgram(for channelID: String, at now: Date = Date()) -> GuideProgram? {
        guard let list = programs[channelID], !list.isEmpty else { return nil }
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].start <= now { lo = mid + 1 } else { hi = mid }
        }
        // lo = first index with start > now; the candidate is the one before.
        var i = lo - 1
        // Overlapping entries (feed glitches): step back a little for one
        // that still covers now.
        var steps = 0
        while i >= 0, steps < 3 {
            let p = list[i]
            if p.end > now { return p.start <= now ? p : nil }
            i -= 1; steps += 1
        }
        return nil
    }

    // MARK: Derived observation state (render-scope split, 2026-10-03)
    //
    // One publish of `programs` re-renders every observer: MainTabView, ~650
    // ChannelRows and the guide grid. The objects below carry narrower
    // slices so each view re-renders only when ITS slice moves. `programs`
    // stays @Published for now; these are mirrors written from its didSet.

    /// Per-channel now/next cells, created lazily by the rows that show them
    /// and pruned when the channel list changes.
    private(set) var nowNextCells: [String: GuideNowNextCell] = [:]
    /// Per-channel schedule slices, alive only while a row is expanded.
    private var sliceCells: [String: GuideChannelSliceCell] = [:]
    /// Set by callers that know the single channel a write touches.
    private var _changedHint: Set<String>?
    /// Nesting count of grid walks in flight (fetchGridChunks).
    private var _walkInFlight = 0
    /// Counts from the last derived-state pass, for the [PUBLISH] line.
    private(set) var lastDerive: (changedChannels: Int, cellsFired: Int) = (0, 0)
    /// Store-level rollover timer for the now/next cells.
    private var nowNextTimerTask: Task<Void, Never>?
    private var nowNextDeadline: Date?

    @Published var programs: [String: [GuideProgram]] = [:] {  // channelID → programs
        // Task #188: any EPG mutation invalidates the focus-path memo below.
        didSet {
            programChannelMemo.removeAll()
            loadedEdges = nil
            refreshDerivedState(previous: oldValue)
        }
    }

    /// Furthest-back and furthest-forward programme edges of the resident map,
    /// computed ONCE per EPG write and reused by every render afterwards.
    ///
    /// 2026-09-12 profile (session15): `loadedForwardDays()` was 100% of a
    /// 235 ms DOWN-press turn and 83% of a 3884 ms turn, because
    /// `EPGGuideView.hoursForward` called it from a view body and it scanned
    /// every resident programme list (plus `windowEnd` / `totalDuration` /
    /// `totalGridWidth`, which all derive from `hoursForward`, so the scan ran
    /// several times per render). Edges are absolute dates, so they do not
    /// depend on "now" and survive until `programs` actually changes; the day
    /// counts below are then pure arithmetic.
    private var loadedEdges: (minStart: Date, maxEnd: Date, count: Int)?

    /// One pass over the resident map, at most once per EPG write. Not
    /// `@Published` state, so filling it from a view body cannot invalidate
    /// anything.
    private func loadedProgramEdges() -> (minStart: Date, maxEnd: Date, count: Int) {
        if let cached = loadedEdges { return cached }
        var minStart = Date.distantFuture
        var maxEnd = Date.distantPast
        var count = 0
        for list in programs.values {
            count += list.count
            if let first = list.first, first.start < minStart { minStart = first.start }
            if let last = list.last, last.end > maxEnd { maxEnd = last.end }
        }
        let edges = (minStart: minStart, maxEnd: maxEnd, count: count)
        loadedEdges = edges
        return edges
    }

    /// Total resident programme count (O(1) after the first call following an
    /// EPG write). Render paths that only want the number must use this instead
    /// of `programs.values.reduce`.
    var loadedProgramCount: Int { loadedProgramEdges().count }

    /// Furthest forward programme end currently loaded (O(1) after the first
    /// call following an EPG write). `Date.distantPast` when nothing is loaded.
    var loadedMaxProgramEnd: Date { loadedProgramEdges().maxEnd }

    /// Furthest back programme start currently loaded (O(1) after the first
    /// call following an EPG write). `Date.distantFuture` when nothing is
    /// loaded.
    var loadedMinProgramStart: Date { loadedProgramEdges().minStart }
    /// Task #188: programID -> channelID memo for the D-pad focus hot path.
    /// `channelID(ofProgram:)` is an O(channels) scan (string prefix + list
    /// membership per candidate) that ran on EVERY focus change and up to
    /// ~5x per horizontal press via the retarget/assert-retry loops. Focus
    /// revisits the same programme ids constantly, so a lazy memo turns the
    /// steady state into a dictionary hit. Grows only with programmes the
    /// user actually focuses; cleared on every EPG write.
    var programChannelMemo: [String: String] = [:]

    /// Fill the memo in ONE pass over the resident map instead of paying an
    /// O(channels x programmes) scan per focus move (2026-09-12 lag hunt: a
    /// mid-session `category-apply` publish clears the memo via the didSet
    /// above, and every focus move after it re-scanned up to 903 channels).
    /// One pass over ~17k programmes is cheaper than two such scans, and it
    /// happens at most once per EPG write.
    func rebuildProgramChannelMemoIfNeeded() {
        guard programChannelMemo.isEmpty, !programs.isEmpty else { return }
        var memo: [String: String] = [:]
        memo.reserveCapacity(programs.values.reduce(0) { $0 + $1.count })
        for (chID, list) in programs {
            for prog in list { memo[prog.id] = chID }
        }
        programChannelMemo = memo
        debugLog("[SLOW] guide.memoRebuild \(memo.count) programme ids")
    }
    @Published var isLoading = false {
        // Mirrored into GuideLoadState so MainTabView (the initial-sync cover)
        // observes the flag without re-rendering on every programs publish.
        didSet { GuideLoadState.shared.mirror(isLoading: isLoading, store: self) }
    }

    /// Wall-clock age of the currently-loaded EPG data: the newest
    /// `fetchedAt` across loaded rows (set by `loadFromCache`) or `now`
    /// after a successful network refresh (`fetchUpcoming`). Drives the
    /// warm-foreground staleness check that fixes issue #24 (opening the
    /// app after hours showed an old, never-refreshed guide). `nil` before
    /// the first load.
    var newestFetchedAt: Date?

    /// True when the loaded EPG data is older than `olderThan` (or there is
    /// none yet). Used on `scenePhase .active` to decide whether to kick a
    /// guide refresh, since the orchestrator only runs on cold launch /
    /// server change, not on warm foreground.
    func isEPGStale(olderThan seconds: TimeInterval) -> Bool {
        guard let newestFetchedAt else { return true }
        return Date().timeIntervalSince(newestFetchedAt) > seconds
    }

    // Batch mode: accumulate merges into a backing dict, publish once at end.
    private var _pendingPrograms: [String: [GuideProgram]] = [:]
    private var _isBatching = false

    /// Idempotency cache for `loadFromCache`. Both
    /// `MainTabView.task(channelServerKey)` and
    /// `EPGGuideView.task(id: channels.count)` call `loadFromCache`
    /// on the same `channels.count` transition. Storing the result
    /// here lets the second call replay in microseconds once the
    /// first call has completed. Invalidated by `saveToCache` so a
    /// fresh network-fetch → cache-save cycle triggers a real
    /// SwiftData read on the next caller.
    private var lastLoadFromCacheResult: (serverID: String, isFresh: Bool)? = nil

    /// The last network guide fetch that completed for the playlist on
    /// screen. A re-added playlist (its cache purged by the delete) or a
    /// fresh install reads an EMPTY cache at launch, so the cache read's
    /// answer stays "not fresh" for the whole run; every channel-set change
    /// in the guide (a group pick, a search) then replayed that answer and
    /// fetched the whole guide again (atv log 2026-11-12 22:13:38 to
    /// 22:13:57, three full fetches in 19 s). A completed fetch now counts
    /// as fresh, and the orchestrator's held fetch skips itself after one.
    private(set) var lastCompletedFetch: (serverID: String, at: Date)? = nil

    /// Coalesces concurrent `loadFromCache` calls. The old sync
    /// version of `loadFromCache` couldn't race because MainActor
    /// serialization ran the first call to completion (including the
    /// `lastLoadFromCacheResult` write) before the second call ever
    /// entered. Now that the fetch is `async` and hits `await
    /// Task.detached.value` internally, the first caller suspends
    /// BEFORE it writes `lastLoadFromCacheResult`, so a second
    /// concurrent caller would otherwise spawn its own duplicate 97k-
    /// row fetch. When an in-flight task exists for the matching
    /// `serverID`, the new caller awaits its `.value` instead.
    private var inFlightLoadTask: (serverID: String, task: Task<Bool, Never>)? = nil

    /// Result payload returned by the off-main XMLTV merge task in
    /// `performXMLTVFetch`. `Sendable` so the compiler lets us
    /// cross the `Task.detached` boundary; all field types are
    /// value types of `Sendable` primitives (`String`, `Date`, `Int`
    /// `GuideProgram` itself is a struct of these).
    fileprivate struct XMLTVMergeResult: Sendable {
        let dict: [String: [GuideProgram]]
        let matched: Int
        let missed: Int
        let currentCategoriesByChannelID: [String: String]
    }

    /// Coalesces concurrent `fetchXMLTVFromURL` calls. On cold
    /// install with a Dispatcharr playlist, two separate code paths
    /// each kick off an XMLTV download+parse against the same
    /// `{baseURL}/output/epg?tvg_id_source=tvg_id` URL:
    ///
    ///   1. `ChannelStore.loadAllEPG` → `primeXMLTVFromURL` (for
    ///      first-frame tint data on iPhone, which never mounts
    ///      EPGGuideView)
    ///   2. `EPGGuideView.task(id: channels.count)` →
    ///      `fetchUpcoming` → `fetchDispatcharr` (for the guide
    ///      grid itself)
    ///
    /// Both produce byte-identical program data on the 97k-entry
    /// torture playlist; running them serially doubles the cold-
    /// install wait. When the second caller arrives while the
    /// first is still parsing, it awaits the first's `.value`
    /// instead of starting a duplicate download. Coalescing also
    /// has to respect the non-URL semantics introduced later:
    /// `replaceExisting` changes whether the fetched window
    /// replaces the old slice, and `categoryServerID` scopes where
    /// the resulting tint metadata is published. Callers only join
    /// when all three match.
    private struct InFlightXMLTVKey: Equatable {
        let url: URL
        let categoryServerID: String
        let replaceExisting: Bool
    }

    private var inFlightXMLTVTask: (key: InFlightXMLTVKey, task: Task<Bool, Never>)? = nil

    /// The last bulk-XMLTV pass that completed successfully, so a caller
    /// arriving *after* it finished is served from the merge that already
    /// landed instead of re-downloading the feed.
    ///
    /// `inFlightXMLTVTask` above only coalesces callers that overlap in time.
    /// The expensive duplicates are sequential: `ChannelStore.loadAllEPG` →
    /// `primeXMLTVFromURL` pulls the provider's whole guide, finishes, and then
    /// `fetchUpcoming` → `fetchXtreamBulkXMLTV` pulls the identical bytes again
    /// a moment later. Nothing in the in-flight path can see that.
    ///
    /// A hit requires the same request shape AND that this call's channels are
    /// already covered by the completed pass. That subset test is what makes
    /// skipping safe rather than merely cheap: `performXMLTVFetch` parses the
    /// whole feed but merges only the channels it was handed, so a channel the
    /// earlier pass carried has *already* been merged, while one it did not
    /// carry still needs a real fetch.
    private struct CompletedXMLTVPass {
        let key: InFlightXMLTVKey
        let channelKeys: Set<String>
        /// The parse window the pass actually kept programmes for. Reuse must
        /// require the new request's window to fit inside this (with slack for
        /// the natural forward drift of `now`-derived windows): the parser
        /// window-filters at parse time, so a later caller wanting a deeper
        /// window would otherwise be told "already merged" for programmes the
        /// recorded pass threw away. Today all same-URL callers use the same
        /// window shape and this never rejects; it exists so the first future
        /// deep-window caller (catch-up backfill) fails safe into a real fetch.
        let windowStart: Date
        let windowEnd: Date
        let at: Date
    }
    private var lastCompletedXMLTVPass: CompletedXMLTVPass? = nil

    /// How long a completed pass stays reusable. Long enough to absorb a cold
    /// start's overlapping loaders, short enough that a user who waits a few
    /// minutes and pulls to refresh gets real bytes. Explicit refresh carries
    /// `replaceExisting: true`, a different key, so it never lands here at all.
    private static let xmltvReuseWindow: TimeInterval = 180

    /// Generation of the on-disk EPG cache this build trusts. Bump whenever a
    /// shipped defect could have written cache rows that cannot be repaired in
    /// place; the next `loadFromCache` then runs ONE full purge, stamps the
    /// new epoch, and forces a real refetch (see the epoch block inside
    /// `loadFromCache`). Replaces the old chain of per-defect one-shot
    /// UserDefaults keys, which purged the cache serially across several
    /// consecutive app updates.
    /// Epoch 1 covers everything the legacy keys covered
    /// (`xmltvCategoryFixMigrationV2`, `epg.badgeCacheClearedV1`,
    /// `epg.crossPlaylistPurgeV1`).
    nonisolated private static let epgCacheEpoch = 1
    nonisolated private static let epgCacheEpochKey = "epg.cacheEpoch"

    /// Drop the completed-pass record so the next bulk-XMLTV request goes to
    /// the network. Called when the user explicitly asks for fresh data: the
    /// reuse window exists to stop redundant background re-fetches, and must
    /// never turn a deliberate Refresh into a no-op.
    func invalidateBulkGuideReuse() {
        guard lastCompletedXMLTVPass != nil else { return }
        lastCompletedXMLTVPass = nil
        debugLog("📺 GuideStore: bulk-guide reuse invalidated, the next XMLTV request will re-download")
    }

    /// Un-latch a server's EPG refusal state so the next fetch is a real
    /// attempt. The latches exist to stop the app re-asking a refusing
    /// provider hundreds of times per session (measured 155 xmltv.php
    /// repeats, 5,374 get_short_epg calls), but a 403 is NOT always
    /// permanent, Cloudflare rate-limits lift, bans expire. Without a reset,
    /// one transient 403 silenced EPG for the rest of the process and even
    /// Settings → Refresh EPG Data could not recover; a user who purged their
    /// cache on that screen was left with an EMPTY guide until force-quit.
    /// Called from `ChannelStore.forceRefresh` (the user asked; ask again)
    /// and from `beginDisplaying` (the incoming playlist gets a fresh chance).
    func resetEPGRefusalLatches(forServerKey serverKey: String) {
        let hadRefusal = Self.xmltvRefused.remove(serverKey) != nil
        let hadExhausted = Self.xtreamFallbackExhausted.remove(serverKey) != nil
        if hadRefusal || hadExhausted {
            debugLog("📺 GuideStore: cleared EPG refusal latches for \(serverKey.prefix(8)) (refused=\(hadRefusal), fallbackExhausted=\(hadExhausted)), next fetch is a real attempt")
        }
    }

    /// Every key the XMLTV merge loop can match a programme on, lowercased to
    /// match the parser's case-folded comparison. Shared by the reuse check and
    /// the filter-during-parse allowlist so the two can never drift apart.
    private static func channelMatchKeys(_ channels: [ChannelDisplayItem]) -> Set<String> {
        var keys = Set<String>()
        for ch in channels {
            if let tvg = ch.tvgID, !tvg.isEmpty { keys.insert(tvg.lowercased()) }
            if !ch.number.isEmpty { keys.insert(ch.number.lowercased()) }
            if let uuid = ch.uuid, !uuid.isEmpty { keys.insert(uuid.lowercased()) }
        }
        return keys
    }

    /// Signature of the last seedEPGCache run, "serverID|channelCount|programCount".
    /// Warm relaunch fires `seedEPGCache` three times with identical
    /// inputs (MainTabView.task after loadFromCache, EPGGuideView.task
    /// after its loadFromCache, and the onChange handler when
    /// isEPGLoading flips false). The write is actor-serialized and
    /// idempotent, but iterating 2183 channel refs + snapshotting a
    /// 97k-entry dict three times is pure wasted CPU. If a caller
    /// arrives with the same signature as the last run, we skip,
    /// the first call already populated the EPGCache with the same
    /// data. Synchronous set-before-suspend means concurrent callers
    /// on the same @MainActor won't race.
    private var lastSeedEPGCacheSignature: String? = nil

    // MARK: - Display ownership (2026-08-11, multi-playlist EPG contamination)
    //
    // GuideStore is a singleton and `programs` is keyed by CHANNEL id -- which
    // for Xtream playlists is the panel's bare stream_id ("1", "2", ...). Two
    // playlists routinely collide on those keys. The bug this fixes: open the
    // guide on playlist A (crx, 33MB XMLTV, slow parse), switch to playlist B
    // (Tuliprox) while A's merge is still in flight. B loads and renders
    // correctly, then A's merge completes and does `programs = result.dict`,
    // replacing B's schedule with A's under the same keys. On screen: ESPN's
    // "First Take" on Global Toronto, and colliding cells collapsed to 20pt
    // slivers. Three earlier "sliver fixes" (duration filter, cache-load
    // filter, narrow-cell text gate) all treated symptoms of this race.
    //
    // The rule, which is how every multi-playlist IPTV client stays sane: a
    // bulk programme write is only valid for the playlist the guide is
    // CURRENTLY displaying. Anything else is a stale writer and is discarded.
    // The per-server SwiftData cache still gets saved by the fetch paths, so
    // the discarded work isn't wasted -- it's there when the user switches
    // back. Persisted identifiers are untouched.

    /// UUID string of the server whose programmes the guide is displaying.
    /// Set by `loadFromCache` and `fetchUpcoming` (the two per-server entry
    /// points); every bulk write checks it via `commitPrograms`.
    private(set) var displayedServerID: String? = nil

    /// Records a playlist switch and cancels in-flight EPG work that belongs
    /// to the previous playlist. Deliberately does NOT clear `programs`:
    /// the new server's cache load replaces it wholesale moments later, and
    /// clearing early would blank the guide during the transition.
    private func beginDisplaying(serverID: String) {
        guard displayedServerID != serverID else { return }
        debugLog("📺 GuideStore: display switch \(displayedServerID?.prefix(8) ?? "none") → \(serverID.prefix(8)); cancelling stale in-flight EPG work")
        displayedServerID = serverID
        inFlightLoadTask?.task.cancel()
        inFlightLoadTask = nil
        inFlightXMLTVTask?.task.cancel()
        inFlightXMLTVTask = nil
        // A completed pass belongs to the playlist that was on screen when it
        // ran. Its key is already server-scoped, so a stale entry could not be
        // served to the new playlist, but holding a foreign playlist's channel
        // key set across a switch is exactly the kind of cross-playlist state
        // that caused the contamination this section exists to prevent.
        lastCompletedXMLTVPass = nil
        // The incoming playlist gets a fresh EPG attempt even if it was
        // refusal-latched earlier in the session, see resetEPGRefusalLatches.
        resetEPGRefusalLatches(forServerKey: serverID)
        // Per-cell prefetches belong to the outgoing playlist too. Their
        // merge path also re-checks display ownership (a task already past
        // its cancellation checkpoints still completes), and the fetched-ids
        // / breaker state resets so the new playlist prefetches cleanly.
        resetPrefetchCache()
    }

    /// The single gate for bulk replacement of `programs`. Returns false and
    /// discards when the result was computed for a server the guide has
    /// since navigated away from.
    @discardableResult
    private func commitPrograms(_ dict: [String: [GuideProgram]],
                                for serverID: String, source: String) -> Bool {
        let signpostState = GuideSignposts.signposter.beginInterval("guide.commit")
        defer { GuideSignposts.signposter.endInterval("guide.commit", signpostState) }
        debugLog("[MEM] commitPrograms begin rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        guard displayedServerID == nil || displayedServerID == serverID else {
            debugLog("📺 GuideStore: DISCARDED stale \(source) write for \(serverID.prefix(8)), guide now displays \(displayedServerID!.prefix(8))")
            return false
        }
        // Inside a batch the write lands on the staging map; endBatch publishes
        // once. The two prunes after a grid walk used to publish the whole map
        // back to back (history-bound-prune, catchup-reach-prune), 1.6 s of
        // main-thread render apiece on the Apple TV (atv log 2026-10-02
        // 16:16:26 to 16:16:29, three publishes of ~200k programs in 3 s).
        var dict = dict
        reapplyEnrichedCategories(&dict, serverID: serverID)
        if _isCoalescingPrunes {
            _pendingPrograms = dict
            debugLog("[PUBLISH] guide.programs \(source) staged for one publish")
            return true
        }
        // A bulk write that would leave the guide with NOTHING is a failed
        // fetch, not an empty guide, and it never wins over data we already
        // have. The bulk paths pre-strip the fetch window out of their base
        // dict before the network answers (replacingWindowBase), so a server
        // that returns 200 with zero rows -- an expired token, a hiccup, a
        // provider ban -- used to commit that hole: the guide emptied on
        // screen, and the caller then wrote the empty snapshot over the disk
        // cache and stamped it fresh, so the next launch had nothing either.
        // Android carried the same bug (fixed there 2026-08-20); Logan hit it
        // on the Streamer as "the guide shows for a second, then disappears".
        if !programs.isEmpty && !dict.contains(where: { !$0.value.isEmpty }) {
            debugLog("📺 GuideStore: REJECTED empty \(source) write, keeping the existing guide")
            return false
        }
        // Identical-content guard (Logan 2026-09-12). session8 shows the launch
        // publishing the whole map four times - cache-load 15885,
        // resident-page-in 22188, dispatcharr-grid 22323, category-apply 18431 -
        // and a publish costs a SwiftUI invalidation of every observer even when
        // the content did not move. The signature is a cheap hash walk over the
        // map (no allocation), so a no-op write now costs the hash instead of a
        // render pass. `category-apply` on a warm relaunch is exactly that.
        let incomingSignature = Self.contentSignature(dict)
        if let current = residentSignature, current == incomingSignature, !programs.isEmpty {
            debugLog("[PUBLISH] guide.programs skipped, content unchanged (\(source))")
            return true
        }
        residentSignature = incomingSignature
        // [PUBLISH] instrumentation + off-main release (Logan 2026-09-12).
        //
        // Measured from session7.txt: every `[MEM] commitPrograms begin` is
        // followed by the next main-thread `[TAB]` flush ~4 s later instead of
        // the scheduled 1 s (14:22:22.925 -> 14:22:27.019, 14:23:18.595 ->
        // 14:23:22.664, 14:24:27.023 -> 14:24:30.849, 14:25:10.820 ->
        // 14:25:14.533). So a whole-map publish costs roughly 3 s of BLOCKED
        // MAIN THREAD, and the 91-day re-sweep fires six of them back to back.
        // The dominant cost is not SwiftUI (the probe shows one body each for
        // MainTabView / ChannelListView / DVRView): it is tearing down the
        // OUTGOING map, ~90k `GuideProgram` structs with several String refs
        // apiece, which the assignment does synchronously on main.
        //
        // Holding the outgoing value in a detached task moves that deallocation
        // to a background thread; the main actor only swaps the buffer pointer.
        let programCount = dict.values.reduce(0) { $0 + $1.count }
        let publishStart = CFAbsoluteTimeGetCurrent()
        MainThreadWatchdog.shared.begin("publish guide.programs \(source)")
        let outgoing = programs
        programs = dict
        MainThreadWatchdog.shared.end("publish guide.programs \(source)")
        // Attribute the render pass this publish is about to cause.
        MainThreadWatchdog.shared.notePublish("publish guide.programs \(programCount) items (\(source))")
        Task.detached(priority: .background) {
            // Sole purpose: keep the old map alive until this background task
            // ends, so its release happens here and not on the main thread.
            _ = outgoing.count
        }
        let publishMs = Int((CFAbsoluteTimeGetCurrent() - publishStart) * 1000)
        debugLog("[PUBLISH] guide.programs \(programCount) items across \(dict.count) channels took \(publishMs)ms (\(source)) changedChannels=\(lastDerive.changedChannels) cellsFired=\(lastDerive.cellsFired)")
        return true
    }

    private func beginBatch(basePrograms: [String: [GuideProgram]]? = nil) {
        _isBatching = true
        _pendingPrograms = basePrograms ?? programs
    }

    private func endBatch(for serverID: String, source: String) {
        _isBatching = false
        commitPrograms(_pendingPrograms, for: serverID, source: source)
        _pendingPrograms = [:]
        debugLog("[MEM] endBatch done rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
    }

    private func cancelBatch() {
        _isBatching = false
        _pendingPrograms = [:]
    }

    private func replacingWindowBase(
        for channels: [ChannelDisplayItem],
        windowStart: Date,
        windowEnd: Date
    ) -> [String: [GuideProgram]] {
        let channelIDs = Set(channels.map(\.id))
        guard !channelIDs.isEmpty else { return programs }

        var result = programs
        for channelID in channelIDs {
            guard var existing = result[channelID] else { continue }
            existing.removeAll { $0.end > windowStart && $0.start < windowEnd }
            if existing.isEmpty {
                result.removeValue(forKey: channelID)
            } else {
                result[channelID] = existing
            }
        }
        return result
    }

    /// Phase 0, load persisted EPG from SwiftData. Returns true if cache was fresh enough.
    ///
    /// Scopes the query to the given `serverID` so EPG data from a
    /// previously-configured server (e.g. the user deleted an Xtream Codes
    /// playlist and added the same server back via Dispatcharr API) doesn't
    /// leak into the guide for the current server. Without this filter,
    /// the freshness check would pass on stale rows from a deleted server
    /// and the network fetch would be skipped, leaving the guide empty
    /// because the channel IDs no longer match.
    /// Replays of the completed-fetch shortcut in this launch. Logged so a
    /// second caller per launch is visible rather than inferred.
    private var replayCount = 0

    func loadFromCache(modelContext: ModelContext, channels: [ChannelDisplayItem], serverID: String) async -> Bool {
        // Completed-fetch shortcut. Match on serverID so a playlist
        // switch still forces a real read.
        beginDisplaying(serverID: serverID)
        if let cached = lastLoadFromCacheResult, cached.serverID == serverID {
            replayCount += 1
            debugLog("📺 GuideStore.loadFromCache: idempotent replay #\(replayCount) (serverID=\(serverID), fresh=\(cached.isFresh), programs already loaded=\(programs.count) channels)")
            // Names the run loop turn that follows, which session12 could not
            // attribute (items c and e of the 2026-09-12 list).
            MainThreadWatchdog.shared.notePublish("loadFromCache replay #\(replayCount)")
            return cached.isFresh
        }
        // In-flight shortcut, see `inFlightLoadTask` doc comment.
        // Without this, two concurrent callers that both arrive
        // before the first fetch completes would each spawn their
        // own off-main fetch and pay for the 97k-row read twice.
        if let inFlight = inFlightLoadTask, inFlight.serverID == serverID {
            debugLog("📺 GuideStore.loadFromCache: joining in-flight fetch (serverID=\(serverID))")
            return await inFlight.task.value
        }

        // Snapshot config + container for the off-main fetch. On the
        // torture playlist, `modelContext.fetch` returns ~97k
        // EPGProgram rows and we then wrap each one in a GuideProgram
        // while bucketing by channelID, that's a 2-3 second main-
        // thread hang. We move both the fetch and the dict build to
        // a background ModelContext (same pattern as saveToCache
        // below) so the initial-sync loading cover keeps advancing
        // instead of freezing. `EPGProgram` instances themselves
        // never cross the thread boundary, they're read + converted
        // to plain `GuideProgram` structs on the bg context; only
        // the resulting Sendable dict (plus counts) comes back.
        let container = modelContext.container
        // Incremental guide loading: restore (or drop) this playlist's chunk
        // coverage before the cache read, so the window walk later in this
        // launch knows what it already holds. An identity change drops the
        // cached programs here, which makes the read below come back empty and
        // the follow-up fetch a real one.
        await prepareGridCoverage(
            identity: EPGGridCoverage.identity(serverID: serverID,
                                               server: ChannelStore.shared.activeServer),
            serverID: serverID,
            container: container
        )
        // Guide Days (Logan 2026-09-11): the playlist's own setting governs
        // the window in BOTH directions; Settings > Network no longer has a
        // "Guide Window" preference.
        let effectiveWindowHours = GuideStore.activeForwardDays() * 24
        // Catch-up: load retained history too, not just the last hour.
        let retentionSecs = GuideStore.activeRetentionSeconds()
        let channelCount = channels.count
        let refreshMins = UserDefaults.standard.integer(forKey: "bgRefreshIntervalMins")
        let effectiveMins = refreshMins > 0 ? refreshMins : 1440 // 0 means unset → default 24h
        let stalenessThreshold = TimeInterval(effectiveMins * 60)

        // Wrap the fetch in a Task that concurrent callers can join
        // via `inFlightLoadTask`. The Task inherits @MainActor from
        // the enclosing function, so `self.programs = …` + log +
        // lastLoadFromCacheResult writes all happen on main. The
        // expensive work is still in the nested Task.detached.
        let fetchTask = Task<Bool, Never> { [self] in
            let fetchResult: (loaded: (dict: [String: [GuideProgram]], programCount: Int, isFresh: Bool, newestFetchAgoSec: Int)?, purgedForEpoch: Bool) = await Task.detached(priority: .userInitiated) {
                let bgContext = ModelContext(container)

                // EPG cache epoch. Single integer generation stamp for the
                // on-disk EPG cache, replacing the old chain of per-defect
                // one-shot UserDefaults keys (category-fix migration, badge
                // upgrade, cross-playlist purge). The cache is pure derived
                // data: when the stored epoch is behind the build's epoch,
                // ONE full purge runs here, inside the same detached task
                // that is about to fetch, so there is no race with a
                // concurrent read. Returning a nil load makes the caller
                // treat the cache as empty, and the caller then clears the
                // bulk-guide reuse window and the EPG refusal latches so the
                // follow-up fetch is a real network attempt (the same resets
                // a user-initiated Refresh performs). Bump `epgCacheEpoch`
                // whenever a shipped defect could have written a cache that
                // cannot be repaired in place.
                let defaults = UserDefaults.standard
                if defaults.integer(forKey: Self.epgCacheEpochKey) == 0 {
                    // Devices upgrading from builds that used the legacy
                    // one-shot keys: if every legacy purge already ran, the
                    // cache is exactly what epoch 1 would produce, so stamp
                    // without purging again. Anything less gets the single
                    // epoch purge below, which satisfies all legacy
                    // semantics at once (each legacy one-shot only ever
                    // needed "any full purge plus refetch").
                    if defaults.bool(forKey: "xmltvCategoryFixMigrationV2"),
                       defaults.bool(forKey: "epg.badgeCacheClearedV1"),
                       defaults.bool(forKey: "epg.crossPlaylistPurgeV1") {
                        defaults.set(Self.epgCacheEpoch, forKey: Self.epgCacheEpochKey)
                    }
                }
                if defaults.integer(forKey: Self.epgCacheEpochKey) < Self.epgCacheEpoch {
                    if let allRows = try? bgContext.fetch(FetchDescriptor<EPGProgram>()) {
                        for ep in allRows { bgContext.delete(ep) }
                        try? bgContext.save()
                        debugLog("🗑️ EPG cache epoch purge: dropped \(allRows.count) rows written before epoch \(Self.epgCacheEpoch)")
                    }
                    defaults.set(Self.epgCacheEpoch, forKey: Self.epgCacheEpochKey)
                    return (nil, true)
                }

                let now = Date()
                // Huge playlists (Xtream panels with tens of thousands of
                // channels): the full history window put 322k programmes in
                // memory and pushed the Apple TV to its jetsam line (1.68 GB
                // RSS, repeated crashes, 2026-09-03). Cap the IN-MEMORY
                // history for those; the SwiftData cache keeps the full
                // retention and catch-up still resolves from the server.
                let historySecs = channelCount > GuideStore.largePlaylistChannels
                    ? min(retentionSecs, GuideStore.largePlaylistHistorySecs)
                    : retentionSecs
                // Resident cap: read (and therefore publish) only the days the
                // guide can draw at launch. `effectiveWindowHours` still
                // governs what the cache HOLDS; see `residentHistorySeconds`.
                // Day-aligned, matching what `residentWindow` will record and
                // what `ensureResidentRange` asks for.
                let windowStart = GuideStore.gridDayFloor(
                    now.addingTimeInterval(-min(historySecs, GuideStore.residentHistorySeconds)))
                let windowEnd = GuideStore.gridDayCeil(
                    now.addingTimeInterval(min(Double(effectiveWindowHours) * 3600,
                                               GuideStore.residentForwardSeconds)))
                let descriptor = FetchDescriptor<EPGProgram>(
                    predicate: #Predicate<EPGProgram> {
                        $0.serverID == serverID && $0.endTime > windowStart && $0.startTime < windowEnd
                    },
                    sortBy: [SortDescriptor(\.startTime)]
                )
                // Paged read (Apple TV, 2026-09-03): fetching 208k rows in
                // one call materialised every managed object at once and took
                // the process from 380 MB to 1.8 GB. Pages of 20k rows, each in
                // its own context so the objects are released as we go.
                var dict: [String: [GuideProgram]] = [:]
                var total = 0
                var newestFetch = Date.distantPast
                var offset = 0
                let pageSize = 20_000
                while true {
                    var page = descriptor
                    page.fetchOffset = offset
                    page.fetchLimit = pageSize
                    let rows: [EPGProgram] = autoreleasepool {
                        let pageContext = ModelContext(container)
                        return (try? pageContext.fetch(page)) ?? []
                    }
                    if rows.isEmpty { break }
                    for ep in rows {
                        let gp = GuideProgram(channelID: ep.channelID, title: ep.title,
                                              description: ep.programDescription,
                                              start: ep.startTime, end: ep.endTime,
                                              category: ep.category,
                                              programID: ep.programID,
                                              subTitle: ep.subTitle, season: ep.season,
                                              episode: ep.episode, isNew: ep.isNew,
                                              isLiveBroadcast: ep.isLiveBroadcast,
                                              isPremiere: ep.isPremiere, isFinale: ep.isFinale,
                                              isRepeat: ep.isRepeat,
                                              posterURL: ep.posterURL.isEmpty ? nil : ep.posterURL)
                        dict[ep.channelID, default: []].append(gp)
                        if ep.fetchedAt > newestFetch { newestFetch = ep.fetchedAt }
                    }
                    total += rows.count
                    offset += rows.count
                    if rows.count < pageSize { break }
                }
                guard total > 0 else { return (nil, false) }
                // Rows the cache holds twice (overlapping saves before
                // EPGCacheWriteGate, see there) are dropped here, so the map
                // never carries one id twice and the next save heals the disk.
                let deduped = GuideProgram.dedupedByID(dict)
                if deduped.dropped > 0 {
                    debugLog("[GUIDE] cache-load dropped \(deduped.dropped) duplicate row(s) the cache held (same channel, title and start)")
                    dict = deduped.dict
                    total -= deduped.dropped
                }
                let isFresh = now.timeIntervalSince(newestFetch) < stalenessThreshold
                return ((dict, total, isFresh, Int(now.timeIntervalSince(newestFetch))), false)
            }.value

            if fetchResult.purgedForEpoch {
                // The epoch purge just emptied the cache; make sure the
                // follow-up fetch is a real one. Reuses the exact resets the
                // user-facing Refresh path performs (ChannelStore.forceRefresh)
                // instead of duplicating fetch logic here: the reuse window
                // must not serve a pre-purge pass, and a refusal latch from
                // earlier in the session must not silence the refetch.
                self.invalidateBulkGuideReuse()
                self.resetEPGRefusalLatches(forServerKey: serverID)
            }
            guard let loaded = fetchResult.loaded else {
                debugLog("📺 GuideStore.loadFromCache: no cached programs for server \(serverID)")
                self.lastLoadFromCacheResult = (serverID: serverID, isFresh: false)
                return false
            }

            // Back on the MainActor. The only remaining main-thread
            // work is the `programs` assignment (fires @Published)
            // plus two log lines. The 97k-row fetch + dict build
            // already happened off-main.
            self.commitPrograms(Self.drawableOnly(loaded.dict), for: serverID, source: "cache-load")
            let residentNow = Date()
            // Day-ALIGNED bounds. `ensureResidentRange` floors/ceils its request
            // to the same UTC day grid, so an unaligned window made the guide's
            // first `onChange(of: horizontalOffset)` always look like a miss:
            // session8 shows exactly that, a `resident-page-in` publish of 6303
            // programmes at 14:53:50 on a launch that needed none.
            self.residentWindow = (
                Self.gridDayFloor(residentNow.addingTimeInterval(-GuideStore.residentHistorySeconds)),
                Self.gridDayCeil(residentNow.addingTimeInterval(GuideStore.residentForwardSeconds))
            )
            debugLog("📺 GuideStore.loadFromCache: resident window \(Self.chunkStamp(self.residentWindow!.start)) to \(Self.chunkStamp(self.residentWindow!.end)) (the cache still holds the full \(effectiveWindowHours / 24)-day span)")
            // Record how old the loaded data actually is (newest cached
            // fetch), so the warm-foreground staleness check (issue #24)
            // measures the real age of what the user is looking at, not
            // just this session's network activity.
            self.newestFetchedAt = Date().addingTimeInterval(-Double(loaded.newestFetchAgoSec))
            debugLog("📺 GuideStore.loadFromCache: loaded \(loaded.programCount) programs across \(loaded.dict.count) channels (server \(serverID)) rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
            debugLog("📺 GuideStore.loadFromCache: newest fetch \(loaded.newestFetchAgoSec)s ago, threshold \(Int(stalenessThreshold))s, fresh=\(loaded.isFresh)")
            self.lastLoadFromCacheResult = (serverID: serverID, isFresh: loaded.isFresh)
            // Catch-up reach prune after the restore (Logan 2026-09-12). Fired
            // detached so the guide paints first; the delete runs off the main
            // actor inside.
            Task { [weak self] in
                await self?.pruneBeyondCatchupReach(channels: ChannelStore.shared.channels,
                                                    serverID: serverID)
            }
            return loaded.isFresh
        }
        inFlightLoadTask = (serverID: serverID, task: fetchTask)
        let result = await fetchTask.value
        // Only clear if we're still the registered in-flight task
        // for this serverID. If a caller with a different serverID
        // overwrote us mid-fetch (extreme edge case, server switch
        // during initial sync), we leave their entry alone.
        if inFlightLoadTask?.serverID == serverID {
            inFlightLoadTask = nil
        }
        return result
    }

    /// User-facing cache reset. Resets the in-memory state to a
    /// pristine "no programs loaded" condition so the next
    /// `loadFromCache` call performs a real SwiftData read instead
    /// of replaying a stale idempotency entry, and so any pending
    /// in-flight loads / parses get cancelled rather than landing
    /// their results into freshly-purged state.
    ///
    /// Caller is responsible for actually clearing SwiftData (see
    /// `purgeAllPrograms(modelContext:)`). Used by:
    /// - The Settings → Guide Display → "Refresh EPG Data" action,
    ///   so users can recover from corrupted cache rows that
    ///   sometimes ship in mid-fetch interrupts (observed user
    ///   report: program cells render as 1-pixel slivers because
    ///   stop-times got truncated mid-parse, leaving rows with
    ///   ~1-minute durations).
    /// - The cache-epoch purge inside `loadFromCache`'s detached
    ///   task (which already does the SwiftData purge inline; just
    ///   calls this for the in-memory side).
    func invalidateCache() {
        programs = [:]
        lastLoadFromCacheResult = nil
        inFlightLoadTask?.task.cancel()
        inFlightLoadTask = nil
        inFlightXMLTVTask?.task.cancel()
        inFlightXMLTVTask = nil
        lastSeedEPGCacheSignature = nil
        // A purge empties the programs this coverage record claims to describe,
        // so the record has to go with it or the next walk would skip chunks it
        // no longer holds.
        invalidateGridCoverage()
        // `programs` was just emptied; a completed-pass record claiming "these
        // channels are already merged" would be a lie until the next fetch.
        // Every current caller pairs this with forceRefresh (which also
        // clears it), but the invariant belongs HERE, not in the callers.
        lastCompletedXMLTVPass = nil
    }

    /// User-facing "nuke the EPG cache" action. Clears the in-memory
    /// state via `invalidateCache()` and deletes every `EPGProgram`
    /// row in SwiftData on a background context (matches the
    /// `pruneOrphanedEPGPrograms` pattern in `AerioApp.swift`). The
    /// `await … .value` form means callers can sequence a fresh
    /// fetch right after, typical pattern is
    /// `await purgeAllPrograms(...)` followed by
    /// `await ChannelStore.shared.forceRefresh(servers:)`.
    func purgeAllPrograms(modelContext: ModelContext) async {
        invalidateCache()
        let container = modelContext.container
        await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            let all = (try? bgContext.fetch(FetchDescriptor<EPGProgram>())) ?? []
            for ep in all { bgContext.delete(ep) }
            try? bgContext.save()
            debugLog("🗑️ User-initiated EPG cache purge: removed \(all.count) EPGProgram rows")
        }.value
    }

    /// Per-playlist EPG purge. Deletes only the `EPGProgram` rows
    /// whose `serverID` matches the given playlist UUID string, so
    /// the user can scrub a single misbehaving playlist's cached
    /// guide data without touching the others. v1.6.8: replaces
    /// the global `purgeAllPrograms` action that used to live in
    /// Settings → Appearance → EPG Cache; the per-playlist surface
    /// is `ServerDetailView`'s "EPG Cache" section.
    ///
    /// In-memory state is only flushed when the purged server is
    /// the currently-active one, `programs` is a single dictionary
    /// scoped to whichever server `ChannelStore` last loaded, so
    /// blowing it away while a different server is active would
    /// hide a fresh guide that has nothing to do with the user's
    /// purge target. Callers who need an immediate re-fetch should
    /// pair this with `ChannelStore.shared.forceRefresh(servers:)`
    /// when (and only when) the purge target is active.
    ///
    /// - Parameters:
    ///   - serverID: stringified `ServerConnection.id.uuidString`.
    ///     Matches the `EPGProgram.serverID` field written by the
    ///     normal fetch path.
    ///   - isActiveServer: callers know whether this purge applies
    ///     to the currently-loaded server; only that case wipes the
    ///     in-memory `programs` dictionary.
    ///   - modelContext: any `MainActor` context, used to grab the
    ///     `ModelContainer` so the actual delete can run on a
    ///     background context.
    func purgePrograms(
        for serverID: String,
        isActiveServer: Bool,
        modelContext: ModelContext
    ) async {
        if isActiveServer {
            invalidateCache()
        }
        let container = modelContext.container
        await Task.detached(priority: .userInitiated) {
            let bgContext = ModelContext(container)
            let predicate = #Predicate<EPGProgram> { $0.serverID == serverID }
            let descriptor = FetchDescriptor<EPGProgram>(predicate: predicate)
            let matched = (try? bgContext.fetch(descriptor)) ?? []
            for ep in matched { bgContext.delete(ep) }
            try? bgContext.save()
            debugLog("🗑️ Per-playlist EPG cache purge (server=\(serverID)): removed \(matched.count) EPGProgram rows")
        }.value
    }

    /// Save current programs to SwiftData for persistent caching.
    /// Runs on a background ModelContext (Task.detached) to avoid blocking the main thread.
    /// For 4000+ programs, a main-thread save can cause a 700ms+ hang.
    /// Signature of the last guide persisted per server, so a fetch that
    /// changed nothing (the common Xtream case: the bulk XMLTV yields nothing
    /// and the per-channel fallback is refused) does not rewrite 322k rows.
    private var lastSavedSignature: [String: Int] = [:]

    /// Order-INDEPENDENT content signature for the publish guard. Dictionary
    /// iteration order is not stable between two snapshots, so a plain `Hasher`
    /// walk (like `programsSignature` below, which only gates disk writes)
    /// cannot be compared across calls. XOR-folding per-channel hashes can.
    /// Includes the fields a publish can legitimately change on identical
    /// timings - category, repeat flag, description length - so a real
    /// `category-apply` still publishes.
    nonisolated static func contentSignature(_ snapshot: [String: [GuideProgram]]) -> Int {
        var fold = 0
        for (channelID, progs) in snapshot {
            var h = Hasher()
            h.combine(channelID)
            h.combine(progs.count)
            for gp in progs {
                h.combine(Int(gp.start.timeIntervalSince1970))
                h.combine(Int(gp.end.timeIntervalSince1970))
                h.combine(gp.title)
                h.combine(gp.category)
                h.combine(gp.isRepeat)
                h.combine(gp.description.count)
            }
            fold ^= h.finalize()
        }
        return fold
    }

    private func programsSignature(_ snapshot: [String: [GuideProgram]]) -> Int {
        var h = Hasher()
        var count = 0
        for (channelID, progs) in snapshot {
            h.combine(channelID)
            for gp in progs {
                h.combine(Int(gp.start.timeIntervalSince1970))
                h.combine(Int(gp.end.timeIntervalSince1970))
                h.combine(gp.title.count)
                count += 1
            }
        }
        h.combine(count)
        return h.finalize()
    }

    /// Rows per SwiftData context in `saveToCache`.
    nonisolated static let saveBatchRows = 10_000

    func saveToCache(modelContext: ModelContext, serverID: String) {
        let container = modelContext.container
        let snapshot = programs
        guard snapshot.contains(where: { !$0.value.isEmpty }) else {
            debugLog("📺 GuideStore: skipped saveToCache, nothing to save (refusing to blank the cache)")
            return
        }
        let signature = programsSignature(snapshot)
        if lastSavedSignature[serverID] == signature {
            debugLog("📺 GuideStore.saveToCache: skipped, guide unchanged since the last save (server \(serverID))")
            return
        }
        lastSavedSignature[serverID] = signature
        let retentionSecs = GuideStore.activeRetentionSeconds()
        let reach = catchupReachDays
        let historyCap = historyCapSeconds(channelCount: ChannelStore.shared.channels.count)
        let snapshotTotal = snapshot.values.reduce(0) { $0 + $1.count }
        debugLog("📺 GuideStore.saveToCache: persisting \(snapshotTotal) programs across \(snapshot.count) channels (server \(serverID))")
        // The in-memory guide IS what was just persisted: do not force the next
        // guide appearance to re-read the whole cache from disk (that reload
        // was the 380 MB -> 1.8 GB jump on a 36k-channel panel, 2026-09-03).

        // Memory discipline (Apple TV, 36k-channel Xtream panel, 2026-09-03):
        // the old save fetched every existing row to delete it and inserted
        // the whole guide into ONE context: three copies of 322k managed
        // objects, +900 MB, jetsam. Deletes go by predicate without
        // materialising rows, past-key dedup only fetches the aired window,
        // and inserts run in chunks with a fresh context per chunk.
        // [PUBLISH] timing for the chunked SwiftData write.
        let saveStart = CFAbsoluteTimeGetCurrent()
        Task.detached(priority: .utility) {
          let gate = EPGCacheWriteGate.shared
          let ticket = await gate.ticket(for: serverID)
          await gate.run("save") {
            guard await gate.isLatest(ticket, for: serverID) else {
                debugLog("📺 GuideStore.saveToCache: queued save superseded by a newer one, skipped (server \(serverID))")
                return
            }
            let now = Date()
            // Delta save (Logan's rule for this release: the EPG cache is never
            // rewritten wholesale). The old save deleted every future row up to
            // the snapshot's furthest end and reinserted the resident map: on
            // the iPhone 18 Pro simulator (2026-11-07) that dropped the rows of
            // channels whose resident list ended earlier, lost poster URLs, and
            // the next sweep re-added about 4,500 rows a day. Now the snapshot
            // is diffed against the stored rows of its own span, a batch of
            // channels at a time, and only additions, changes, and removals
            // (within each channel's own span, never before now) are written.
            let retentionCutoff = now.addingTimeInterval(-retentionSecs)
            do {
                let ctx = ModelContext(container)
                ctx.autosaveEnabled = false
                try ctx.delete(model: EPGProgram.self, where: #Predicate<EPGProgram> { $0.endTime < retentionCutoff })
                try ctx.save()
            } catch {
                debugLog("📺 GuideStore.saveToCache: retention delete failed: \(error)")
            }
            var count = 0, added = 0, changed = 0, removed = 0, unchanged = 0, skippedOld = 0
            var batch: [String] = []
            var failed = false
            func flush() {
                guard !batch.isEmpty, !failed else { batch.removeAll(); return }
                var rows: [EPGDiffRow] = []
                var spanStart = Date.distantFuture, spanEnd = Date.distantPast
                for channelID in batch {
                    let floor = EPGHistoryWindow.floor(reachDays: reach[channelID], capSeconds: historyCap, now: now)
                    for gp in snapshot[channelID] ?? [] {
                        if gp.end <= floor { skippedOld += 1; continue }
                        rows.append(EPGDiffRow(channelID: channelID, start: gp.start, end: gp.end,
                                               title: gp.title, description: gp.description,
                                               subTitle: gp.subTitle, season: gp.season,
                                               episode: gp.episode, isNew: gp.isNew,
                                               isLiveBroadcast: gp.isLiveBroadcast,
                                               isPremiere: gp.isPremiere, isFinale: gp.isFinale,
                                               isRepeat: gp.isRepeat, iconURL: gp.posterURL ?? "",
                                               category: gp.category, programID: gp.programID))
                        if gp.start < spanStart { spanStart = gp.start }
                        if gp.end > spanEnd { spanEnd = gp.end }
                    }
                }
                let ids = Set(batch)
                batch.removeAll()
                guard !rows.isEmpty else { return }
                autoreleasepool {
                    guard let o = EPGSweepStore.applyDay(container: container, serverID: serverID,
                                                         fetched: rows, day: spanStart, dayEnd: spanEnd,
                                                         inScope: nil, now: now, channelIDs: ids) else {
                        failed = true; return
                    }
                    count += o.writes; added += o.added; changed += o.changed
                    removed += o.removed; unchanged += o.unchanged
                }
            }
            // About 10k rows per batch, each its own context (EPGSweepStore.applyDay).
            // Batches of 500 CHANNELS held one context of ~127k inserted rows
            // when the guide was All Available (61 days ahead) and the cache was
            // empty (a re-added playlist): RSS 412 MB to 1676 MB and a memory
            // warning on the Apple TV (atv log 2026-11-12 22:13:41 to 22:14:44).
            var batchRows = 0
            for channelID in snapshot.keys {
                batch.append(channelID)
                batchRows += snapshot[channelID]?.count ?? 0
                if batchRows >= GuideStore.saveBatchRows || batch.count >= 500 {
                    flush()
                    batchRows = 0
                }
            }
            flush()
            debugLog("📺 GuideStore.saveToCache: delta added=\(added) changed=\(changed) removed=\(removed) unchanged=\(unchanged) belowHistoryFloor=\(skippedOld) writes=\(count)\(failed ? " (stopped: a batch write failed)" : "")")
            debugLog("[PUBLISH] swiftdata epg save \(count) items took \(Int((CFAbsoluteTimeGetCurrent() - saveStart) * 1000))ms (background context)")
            debugLog("📺 GuideStore.saveToCache: saved \(count) programs for server \(serverID) (background, chunked) rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
          }
        }
    }

    func seedFromChannels(_ channels: [ChannelDisplayItem]) {
        var result: [String: [GuideProgram]] = programs // preserve cached data
        var mutated = false
        for ch in channels {
            guard let title = ch.currentProgram, !title.isEmpty,
                  let start = ch.currentProgramStart,
                  let end = ch.currentProgramEnd else { continue }
            let desc = ch.currentProgramDescription ?? ""
            let gp = GuideProgram(channelID: ch.id, title: title,
                                  description: desc, start: start, end: end, category: "")
            if result[ch.id] == nil || result[ch.id]?.isEmpty == true {
                // No programs yet for this channel, seed it
                result[ch.id] = [gp]
                mutated = true
            } else if !desc.isEmpty, var list = result[ch.id] {
                // Channel has programs but check if current one is missing its description
                var updated = false
                for i in list.indices {
                    if list[i].title == title
                        && abs(list[i].start.timeIntervalSince(start)) < 60
                        && list[i].description.isEmpty {
                        list[i] = gp
                        updated = true
                    }
                }
                if updated {
                    result[ch.id] = list
                    mutated = true
                }
            }
        }
        // Only fire @Published if we actually changed anything. On
        // warm relaunch where loadFromCache already populated 97k
        // programs with descriptions, the loop above does nothing
        // useful, but the unconditional `programs = result`
        // re-assignment still triggers SwiftUI invalidations on
        // three observers (MainTabView, EPGGuideView,
        // ChannelListView). Skipping the assignment when nothing
        // changed eliminates that spurious re-render.
        if mutated {
            programs = result
        }
    }

    /// Drops programs that ended more than an hour ago and empties their
    /// channel keys, so the resident `programs` dict tracks the live window
    /// instead of accumulating every aired program for the process lifetime
    /// (audit P1, the dominant steady-state EPG memory cost on Apple TV; the
    /// SwiftData cache already purges `endTime < hourAgo`, this mirrors it in
    /// memory). Only mutates @Published state when something was actually
    /// removed, so a no-op foreground doesn't churn the guide. Aired programs
    /// sit below "now" in the grid and are never visible, so the trim is
    /// invisible to the user. Runs on warm foreground.
    /// Guide Days (Edit Playlist > Guide Days, default 7): how many days of
    /// guide data this playlist loads, BACK and AHEAD (Logan 2026-09-11).
    /// Stored raw: 0 = "All Available", otherwise 1...14. A legacy stored 30
    /// reads as All Available.
    static func guideDaysRaw() -> Int {
        let d = ChannelStore.shared.activeServer?.epgRetentionDays ?? 7
        if d <= 0 || d >= 30 { return 0 }
        return min(max(d, 1), 14)
    }

    /// True when the playlist asks for everything the server carries.
    static var guideDaysIsAllAvailable: Bool { guideDaysRaw() == 0 }

    /// Hard bounds for All Available so a huge server cannot run forever.
    nonisolated static let allAvailableMaxDaysBack = 30
    nonisolated static let allAvailableMaxDaysAhead = 60

    /// Catch-up (task: Android parity): how many days of ALREADY-AIRED
    /// programming the active server keeps. Everything that used to
    /// hard-code the 1-hour history horizon derives from this so aired
    /// programmes stay replayable. All Available uses the 30-day bound.
    static func activeRetentionDays() -> Int {
        let raw = guideDaysRaw()
        return raw == 0 ? allAvailableMaxDaysBack : raw
    }

    /// Days of guide data to load AHEAD. All Available uses the 60-day bound.
    static func activeForwardDays() -> Int {
        let raw = guideDaysRaw()
        return raw == 0 ? allAvailableMaxDaysAhead : raw
    }

    /// Furthest forward edge of the programmes actually loaded, for All
    /// Available where the extent follows the data rather than a count.
    /// O(1) at render time: reads the cached edge instead of rescanning the
    /// resident programme map (2026-09-12 render-path fix).
    func loadedForwardDays() -> Int {
        let maxEnd = loadedMaxProgramEnd
        guard maxEnd > Date() else { return 1 }
        let days = Int(ceil(maxEnd.timeIntervalSinceNow / 86_400))
        return min(GuideStore.allAvailableMaxDaysAhead, max(1, days))
    }

    /// Furthest back edge of the programmes actually loaded (All Available).
    func loadedBackDays() -> Int {
        let minStart = loadedMinProgramStart
        guard minStart < Date() else { return 1 }
        let days = Int(ceil(-minStart.timeIntervalSinceNow / 86_400))
        return min(GuideStore.allAvailableMaxDaysBack, max(1, days))
    }

    static func activeRetentionSeconds() -> TimeInterval {
        TimeInterval(activeRetentionDays()) * 86_400
    }

    /// Above this many channels the in-memory guide keeps only
    /// [largePlaylistHistorySecs] of aired programming (see loadFromCache).
    nonisolated static let largePlaylistChannels = 5_000
    nonisolated static let largePlaylistHistorySecs: TimeInterval = 6 * 3_600

    /// Channel-matching maps from the last base grid fetch, kept for the
    /// 0.30 window extension (same maps, later chunks).
    struct DispatcharrGridMaps {
        let serverID: String
        let tvgIDToChannelIDs: [String: [String]]
        let intIDToChannelID: [Int: String]
        let uuidToChannelID: [String: String]
    }
    private var lastDispatcharrMaps: DispatcharrGridMaps?

    // MARK: Incremental grid coverage

    /// One entry per one-day chunk this playlist has fetched (plus the live
    /// window). Loaded once per playlist by `prepareGridCoverage`, consulted by
    /// the window walk, persisted through `EPGGridCoverage`.
    private var gridCoverage: [EPGGridCoverage.Chunk] = []
    /// Playlist identity `gridCoverage` belongs to.
    private var gridCoverageIdentity: String?
    /// Signature of the currently published `programs`, so `commitPrograms` can
    /// drop a write whose content is identical.
    private var residentSignature: Int?
    /// Categories learned from the per-program enrichment, by channel then
    /// title, for the server they came from. The grid endpoint carries no
    /// category, so every later grid-window publish (and any walk whose
    /// staging copy was snapshotted before category-apply ran) used to write
    /// the same programmes back with an empty category and the tint vanished
    /// with no input (iPad log 2026-10-04 19:09:20 category-apply, then
    /// dispatcharr-grid-window at 19:09:21). commitPrograms re-applies these.
    private var enrichedCategories: [String: [String: String]] = [:]
    private var enrichedCategoriesServerID: String?

    /// Fill empty categories from `enrichedCategories`. Touches only the
    /// enriched channels (a few hundred programmes), so it is cheap on main.
    private func reapplyEnrichedCategories(_ dict: inout [String: [GuideProgram]], serverID: String) {
        guard enrichedCategoriesServerID == serverID, !enrichedCategories.isEmpty else { return }
        for (cid, byTitle) in enrichedCategories {
            guard var progs = dict[cid] else { continue }
            var changed = false
            for j in progs.indices {
                let p = progs[j]
                guard p.category.isEmpty, let cat = byTitle[p.title] else { continue }
                progs[j] = GuideProgram(channelID: p.channelID, title: p.title,
                                        description: p.description, start: p.start, end: p.end,
                                        category: cat, programID: p.programID,
                                        subTitle: p.subTitle, season: p.season,
                                        episode: p.episode, isNew: p.isNew,
                                        isLiveBroadcast: p.isLiveBroadcast,
                                        isPremiere: p.isPremiere, isFinale: p.isFinale,
                                        isRepeat: p.isRepeat, posterURL: p.posterURL)
                changed = true
            }
            if changed { dict[cid] = progs }
        }
    }
    /// Container captured by `loadFromCache`, so the coverage paths can prune
    /// or drop cached rows without threading a `ModelContext` through the
    /// background walk.
    private var cachedContainer: ModelContainer?
    /// Set by the user-facing Refresh paths: the next window walk ignores
    /// coverage and refetches every chunk.
    private var forceFullGridReload = false

    // MARK: Background EPG re-sweep state
    //
    // Logan 2026-09-12: he refreshes EPG sources in Dispatcharr every few
    // hours, so a changed source fingerprint must NEVER cost the user a
    // foreground reload. Launch and guide open always serve from the cached
    // chunks; the fingerprint is only a gate on a quiet background re-sweep
    // that replaces one day at a time so a program that moved to another day
    // stops showing its old time without anybody waiting for it.

    // MARK: Resident programme window
    //
    // Guide Days = All Available (shipped 7e2db11 the evening of 2026-09-11)
    // took this playlist from a 24 h window to 91 days, and the lag Logan
    // reported the next day started with it. What the cap fixes, measured in
    // atvlogs/session7.txt: `loadFromCache` published 90,038 programmes across
    // 809 channels at 14:19:26.771 and RSS went 120 MB -> 230 MB, and every
    // later whole-map publish blocked the main thread about 3 s (each
    // `[MEM] commitPrograms begin` is followed by the next main-thread `[TAB]`
    // flush ~4 s later instead of the scheduled 1 s: 14:22:22.925 ->
    // 14:22:27.019, 14:23:18.595 -> 14:23:22.664, 14:24:27.023 ->
    // 14:24:30.849, 14:25:10.820 -> 14:25:14.533).
    //
    // So the published map now holds only the window the guide can draw
    // (today plus or minus a day), exactly the model Android moved to
    // (guideLaunchSpanDays + ensureGuideRange). The SwiftData cache still
    // holds every day, and `ensureResidentRange` pages a day in from it when
    // the user jumps or scrolls past the resident edge. Nothing about
    // catch-up changes: it resolves timeshift URLs from the server.

    /// How much aired guide data stays resident at launch.
    nonisolated static let residentHistorySeconds: TimeInterval = 24 * 3600
    /// How much future guide data stays resident at launch.
    nonisolated static let residentForwardSeconds: TimeInterval = 48 * 3600
    /// Page a further day in once the view's right edge is this close to the
    /// resident edge, so the cells are there before the user reaches them.
    nonisolated static let residentPagePadding: TimeInterval = 6 * 3600
    // MARK: Catch-up reach
    //
    // Logan 2026-09-12: "delete EPG from the previous days that are no longer
    // reachable for catch-up." An aired programme is only worth keeping while
    // its channel can still replay it, which is exactly
    // `ChannelDisplayItem.canReplay` (catchupDays, capped at 30 like the
    // Dispatcharr server cap). Channels with no archive keep a day of recent
    // past so the guide can still be scrolled back a little.

    /// Kept for a channel the provider does not archive.
    nonisolated static let noCatchupHistorySeconds: TimeInterval = 24 * 3600
    /// Per-channel catch-up reach in days, from the last prune pass. Also the
    /// history bound for the grid walk and the coverage prune.
    private var catchupReachDays: [String: Int] = [:]
    /// Max reach across the playlist, 0 when nothing archives.
    private var maxCatchupReachDays = 0
    /// True once `pruneBeyondCatchupReach` has read the channels' reach.
    private var catchupReachKnown = false

    /// History bound for the grid walk and the coverage prune: never further
    /// back than the playlist can actually replay.
    private func historyReachSeconds(default fallback: TimeInterval) -> TimeInterval {
        // Until a prune pass has read the channels' catch-up days the reach is
        // unknown, not zero. Treating it as zero shrank the bound to 24 h, and
        // the launch walk's history-bound prune then deleted every older row
        // on disk (simulator 2026-11-07: 11-01 to 11-05, about 8,100 rows),
        // which the next sweep added back, every run.
        guard catchupReachKnown else { return fallback }
        guard maxCatchupReachDays > 0 else {
            return min(fallback, Self.noCatchupHistorySeconds)
        }
        return min(fallback, TimeInterval(maxCatchupReachDays) * 86_400)
    }

    /// The playlist's history bound: retention (6 h above
    /// `largePlaylistChannels`), never further back than anything replays.
    /// With `EPGHistoryWindow.floor` it is the one rule shared by the prunes,
    /// the sweep, and the launch save.
    func historyCapSeconds(channelCount: Int) -> TimeInterval {
        let raw: TimeInterval = channelCount > Self.largePlaylistChannels
            ? Self.largePlaylistHistorySecs : Self.activeRetentionSeconds()
        return historyReachSeconds(default: raw)
    }

    /// Delete cached programmes that have aired and can no longer be replayed,
    /// and drop the coverage records for the days they were in so the sweep
    /// never re-fetches them. Runs off the main actor; called after the launch
    /// cache restore and at the end of every sweep.
    func pruneBeyondCatchupReach(channels: [ChannelDisplayItem], serverID: String) async {
        guard let container = cachedContainer, !channels.isEmpty else { return }
        MainThreadWatchdog.shared.begin("pruneBeyondCatchupReach")
        defer { MainThreadWatchdog.shared.end("pruneBeyondCatchupReach") }
        // Cap at 30 days to match `ChannelDisplayItem.canReplay`.
        var reach: [String: Int] = [:]
        var maxDays = 0
        for ch in channels {
            let days = min(ch.catchupDays, 30)
            reach[ch.id] = days
            if days > maxDays { maxDays = days }
        }
        catchupReachDays = reach
        maxCatchupReachDays = maxDays
        catchupReachKnown = true
        let now = Date()
        // Group channels by reach so the delete is a handful of predicates
        // rather than one per channel.
        var idsByDays: [Int: Set<String>] = [:]
        for (id, days) in reach { idsByDays[days, default: []].insert(id) }
        let cap = historyCapSeconds(channelCount: channels.count)
        let pruned = await Task.detached(priority: .utility) { () -> Int in
            var removed = 0
            for (days, ids) in idsByDays {
                let cutoff = EPGHistoryWindow.floor(reachDays: days, capSeconds: cap, now: now)
                let ctx = ModelContext(container)
                ctx.autosaveEnabled = false
                let descriptor = FetchDescriptor<EPGProgram>(predicate: #Predicate<EPGProgram> {
                    $0.serverID == serverID && $0.endTime < cutoff && ids.contains($0.channelID)
                })
                let count = (try? ctx.fetchCount(descriptor)) ?? 0
                guard count > 0 else { continue }
                do {
                    try ctx.delete(model: EPGProgram.self, where: #Predicate<EPGProgram> {
                        $0.serverID == serverID && $0.endTime < cutoff && ids.contains($0.channelID)
                    })
                    try ctx.save()
                    removed += count
                } catch {
                    debugLog("[EPG grid window] catch-up prune delete failed: \(error.localizedDescription)")
                }
            }
            return removed
        }.value
        // Coverage: a day entirely outside the playlist's maximum reach can
        // never be shown again, so forget it and the sweep stops re-fetching it.
        let coverageCutoff = Self.gridDayFloor(now.addingTimeInterval(-historyReachSeconds(default: Self.activeRetentionSeconds())))
        let beforeChunks = gridCoverage.count
        gridCoverage.removeAll { $0.end <= coverageCutoff }
        let droppedChunks = beforeChunks - gridCoverage.count
        if droppedChunks > 0 { persistGridCoverage() }
        // Resident map: drop the same programmes so memory and disk agree. The
        // filter runs off the main actor (session8: the sibling
        // `pruneOutsideGridWindow` filter was inside a 1004 ms [HANG] at
        // 14:54:12.903); main only commits the result.
        let snapshot = residentPrograms
        let trim: (dict: [String: [GuideProgram]], dropped: Int) = await Task.detached(priority: .utility) {
            var trimmed: [String: [GuideProgram]] = [:]
            var dropped = 0
            for (channelID, list) in snapshot {
                let cutoff = EPGHistoryWindow.floor(reachDays: reach[channelID] ?? 0, capSeconds: cap, now: now)
                let kept = list.filter { $0.end >= cutoff }
                dropped += list.count - kept.count
                if !kept.isEmpty { trimmed[channelID] = kept }
            }
            return (trimmed, dropped)
        }.value
        let trimmed = trim.dict
        let droppedResident = trim.dropped
        if droppedResident > 0 {
            _ = commitPrograms(trimmed, for: serverID, source: "catchup-reach-prune")
            if var window = residentWindow {
                window.start = max(window.start, now.addingTimeInterval(-historyReachSeconds(default: Self.residentHistorySeconds)))
                residentWindow = window
            }
        }
        guard pruned > 0 || droppedChunks > 0 || droppedResident > 0 else { return }
        debugLog("[EPG grid window] pruned \(pruned) programs older than catch-up reach (max \(maxDays) days), \(droppedResident) resident, \(droppedChunks) coverage entry(ies)")
    }

    /// The span `programs` currently holds, nil before the first cache load.
    /// Widened only by `ensureResidentRange`.
    private var residentWindow: (start: Date, end: Date)?
    /// Read-only view of the resident span for the guide's [GUIDE] lines.
    var residentSpan: (start: Date, end: Date)? { residentWindow }
    /// One page-in at a time.
    private var residentPagingInFlight = false

    /// Fingerprint of the EPG sources the cached chunks were fetched under.
    private var gridCoverageSourcesFingerprint: String?
    /// Fingerprint observed by the most recent gate check, adopted only when a
    /// sweep completes (an interrupted sweep must be retried, not forgotten).
    private var pendingSweepFingerprint: String?
    /// The per-source plan the pending sweep runs under (delta-only sweep).
    private var pendingSweepPlan: EPGSweepPlanner.Plan?
    /// When the gate last asked the server for its source list.
    private var lastEPGSourceGateCheckAt: Date?
    /// The sources list is unreadable on this server: log once, then fall back
    /// to the 12 h chunk TTL for freshness.
    private var loggedEPGSourcesUnreadable = false
    /// The running sweep, so a playlist switch or an explicit Refresh can stop
    /// it and a second trigger cannot start a duplicate.
    private var backgroundSweepTask: Task<Void, Never>?
    /// Days the current sweep has still to re-fetch, in sweep order (today,
    /// then forward, then history). Kept so a pause can resume where it left
    /// off instead of starting over.
    private var backgroundSweepRemaining: [Date] = []
    /// Bumped by every sweep start and cancel. A sweep task keeps working on
    /// `backgroundSweepRemaining` only while this still equals the value it
    /// started with (TestFlight 1.8.40 crash: two sweep tasks shared the array
    /// across awaits and `removeFirst` trapped on an empty array).
    private var backgroundSweepGeneration = 0

    /// Gate re-check cadence in the foreground.
    nonisolated static let epgSourceGateInterval: TimeInterval = 15 * 60
    /// How long after launch or a foreground return the app is considered
    /// settled enough to start sweeping (the guide has painted from cache by
    /// then, and a tune started with it is past first frame).
    nonisolated static let backgroundSweepSettleDelay: TimeInterval = 20
    /// Pause between chunk requests. Deliberately lazy: the sweep is a
    /// correctness backstop, not something anybody is waiting on.
    nonisolated static let backgroundSweepChunkPause: TimeInterval = 1.5
    /// How many swept chunks may merge into the staging dict before a publish.
    /// One publish re-renders the tab roots and every channel row (iPhone List
    /// evaluates ALL row bodies per render), so the sweep publishes in batches
    /// rather than per chunk.
    ///
    /// Raised from 4 to 24 on 2026-09-12. At 4, a 91-day sweep published the
    /// WHOLE programme map 23 times; the tvOS log shows one such publish every
    /// ~9 s for four and a half minutes (atvlogs/session5.txt 02:30:11 through
    /// 02:34:39), each one a `pub:guide.programs=1` re-render, and the iPhone
    /// log shows the same cadence landing in the middle of a cast session
    /// (iphlogs/session5.txt 02:28:00 through 02:29:02, RSS 336-345 MB). The
    /// sweep's first chunk is today, and it still publishes on its own, so the
    /// day the user is looking at is corrected immediately; the remaining 90
    /// days are off screen and cost nothing by waiting. 24 gives four further
    /// publishes instead of twenty-two.
    nonisolated static let backgroundSweepPublishEvery = 24

    /// How many already-aired days a background re-sweep re-fetches. See
    /// `backgroundSweepDays()` for why this is not the full history window.
    nonisolated static let backgroundSweepHistoryDays = 2


    /// How long a fetched chunk stays trusted. Long enough that relaunches
    /// within a day cost nothing, short enough that a provider's late EPG
    /// corrections land the same day.
    nonisolated static let gridCoverageTTL: TimeInterval = 12 * 3600

    /// One chunk is one UTC day.
    nonisolated static let gridChunkSeconds: TimeInterval = 86_400

    /// FIXED UTC day grid (Android `dayFloorMs`, Logan 2026-09-12). Chunk edges
    /// must NOT be derived from `now`: edges that drift by the wall clock give
    /// every launch a brand new set of start times, so the saved coverage never
    /// matches the walk, every chunk is refetched and the record grows without
    /// bound (field log: 360 chunks restored, 89 of 89 refetched, 450 saved).
    /// Every chunk and every coverage key is aligned to this grid instead.
    nonisolated static func gridDayFloor(_ d: Date) -> Date {
        let s = d.timeIntervalSince1970
        return Date(timeIntervalSince1970: (s / gridChunkSeconds).rounded(.down) * gridChunkSeconds)
    }

    nonisolated static func gridDayCeil(_ d: Date) -> Date {
        let floor = gridDayFloor(d)
        return floor == d ? d : floor.addingTimeInterval(gridChunkSeconds)
    }

    /// True when the aligned day holding `start` was fetched inside the TTL and
    /// that entry reaches `end`. Keyed on the aligned day, so the match no
    /// longer depends on two launches happening to pick the same second.
    private func gridChunkIsCovered(start: Date, end: Date, now: Date) -> Bool {
        guard !forceFullGridReload else { return false }
        let key = Self.gridDayFloor(start)
        return gridCoverage.contains {
            Self.gridDayFloor($0.start) == key
                && $0.end >= end.addingTimeInterval(-60)
                && now.timeIntervalSince($0.fetchedAt) < Self.gridCoverageTTL
        }
    }

    /// Record a fetched chunk under its aligned day key, replacing whatever
    /// that day held (at most ONE entry per day, so relaunches cannot pile up
    /// near-duplicate rows).
    private func recordGridCoverage(start: Date, end: Date, programCount: Int) {
        let key = Self.gridDayFloor(start)
        gridCoverage.removeAll { Self.gridDayFloor($0.start) == key }
        gridCoverage.append(EPGGridCoverage.Chunk(start: key, end: end,
                                                  fetchedAt: Date(), programCount: programCount))
    }

    /// Collapse to one newest entry per aligned day before writing, so a record
    /// carried over from an older build cannot keep growing.
    private func dedupedGridCoverage() -> [EPGGridCoverage.Chunk] {
        var byDay: [Date: EPGGridCoverage.Chunk] = [:]
        for chunk in gridCoverage {
            let key = Self.gridDayFloor(chunk.start)
            if let held = byDay[key], held.fetchedAt >= chunk.fetchedAt { continue }
            var aligned = chunk
            aligned.start = key
            aligned.end = max(chunk.end, key.addingTimeInterval(Self.gridChunkSeconds))
            byDay[key] = aligned
        }
        return byDay.values.sorted { $0.start < $1.start }
    }

    private func persistGridCoverage() {
        guard let identity = gridCoverageIdentity else { return }
        gridCoverage = dedupedGridCoverage()
        EPGGridCoverage.save(identity: identity, chunks: gridCoverage,
                             sourcesFingerprint: gridCoverageSourcesFingerprint)
    }

    /// The user asked for fresh data (Edit Playlist > Refresh, Refresh EPG
    /// Data, Refresh Everything, pull to refresh): the next window walk must
    /// refetch every chunk, not skip the ones it already holds.
    func invalidateGridCoverage() {
        forceFullGridReload = true
        gridCoverage = []
        gridCoverageSourcesFingerprint = nil
        cancelBackgroundGridSweep(reason: "explicit refresh")
        if let identity = gridCoverageIdentity { EPGGridCoverage.clear(identity: identity) }
        debugLog("[EPG grid window] coverage invalidated by an explicit refresh; the next walk refetches every chunk")
    }

    /// Load (or drop) this playlist's coverage record. An identity change is
    /// stale regardless of age per the EPG cache rule, so it drops the cached
    /// programs AND the coverage, and resets the fetch latches so the rebuild
    /// is a real network attempt.
    private func prepareGridCoverage(identity: String, serverID: String, container: ModelContainer) async {
        cachedContainer = container
        guard gridCoverageIdentity != identity else { return }
        let result = await EPGGridCoverage.load(identity: identity)
        gridCoverageIdentity = identity
        gridCoverage = result.chunks
        gridCoverageSourcesFingerprint = result.sourcesFingerprint
        guard result.identityChanged else {
            debugLog("[EPG grid window] coverage restored: \(result.chunks.count) chunk(s) for \(serverID.prefix(8))")
            return
        }
        EPGGridCoverage.clear(identity: identity)
        gridCoverage = []
        gridCoverageSourcesFingerprint = nil
        programs = [:]
        lastLoadFromCacheResult = nil
        await Task.detached(priority: .userInitiated) {
            let ctx = ModelContext(container)
            ctx.autosaveEnabled = false
            do {
                try ctx.delete(model: EPGProgram.self,
                               where: #Predicate<EPGProgram> { $0.serverID == serverID })
                try ctx.save()
            } catch {
                debugLog("[EPG grid window] identity purge failed: \(error.localizedDescription)")
            }
        }.value
        invalidateBulkGuideReuse()
        resetEPGRefusalLatches(forServerKey: serverID)
        debugLog("[EPG grid window] playlist identity changed; dropped cached programs and chunk coverage for \(serverID.prefix(8))")
    }

    /// Incremental pruning (Logan 2026-09-11): a smaller Guide Days range must
    /// shrink what the app holds, the same way a larger one only fetches the
    /// chunks it is missing. Drops programs that ended before the history
    /// bound, in memory and on disk, and coverage entries that fall entirely
    /// outside the current range.
    private func pruneOutsideGridWindow(historyStart: Date, forwardEnd: Date, serverID: String) async {
        MainThreadWatchdog.shared.begin("pruneOutsideGridWindow")
        defer { MainThreadWatchdog.shared.end("pruneOutsideGridWindow") }
        let before = gridCoverage.count
        let rangeStart = Self.gridDayFloor(historyStart)
        let rangeEnd = Self.gridDayCeil(forwardEnd)
        gridCoverage.removeAll { $0.end <= rangeStart || $0.start >= rangeEnd }
        gridCoverage = dedupedGridCoverage()
        let droppedChunks = before - gridCoverage.count

        // Off the main actor: this filter over the whole resident map was inside
        // the 1004 ms [HANG] at 14:54:12.903 in session8.
        let snapshot = residentPrograms
        let trim: (dict: [String: [GuideProgram]], dropped: Int) = await Task.detached(priority: .utility) {
            var trimmed: [String: [GuideProgram]] = [:]
            var dropped = 0
            for (channelID, list) in snapshot {
                let kept = list.filter { $0.end >= historyStart }
                dropped += list.count - kept.count
                if !kept.isEmpty { trimmed[channelID] = kept }
            }
            return (trimmed, dropped)
        }.value
        let trimmed = trim.dict
        let droppedPrograms = trim.dropped
        if droppedPrograms > 0 { _ = commitPrograms(trimmed, for: serverID, source: "history-bound-prune") }

        if droppedPrograms > 0, let container = cachedContainer {
            await Task.detached(priority: .utility) {
                let ctx = ModelContext(container)
                ctx.autosaveEnabled = false
                do {
                    try ctx.delete(model: EPGProgram.self,
                                   where: #Predicate<EPGProgram> {
                                       $0.serverID == serverID && $0.endTime < historyStart
                                   })
                    try ctx.save()
                } catch {
                    debugLog("[EPG grid window] prune delete failed: \(error.localizedDescription)")
                }
            }.value
        }
        if droppedChunks > 0 || droppedPrograms > 0 {
            debugLog("[EPG grid window] pruned \(droppedPrograms) program(s) older than the history bound and \(droppedChunks) coverage entry(ies) outside the range")
        }
    }

    func trimExpiredPrograms() {
        let cutoff = Date().addingTimeInterval(-GuideStore.activeRetentionSeconds())
        var trimmed: [String: [GuideProgram]] = [:]
        var removedAny = false
        for (channelID, list) in programs {
            let kept = list.filter { $0.end >= cutoff }
            if kept.count != list.count { removedAny = true }
            if !kept.isEmpty { trimmed[channelID] = kept }
        }
        guard removedAny else { return }
        let total = trimmed.values.reduce(0) { $0 + $1.count }
        programs = trimmed
        debugLog("📺 GuideStore.trimExpiredPrograms: trimmed resident EPG to live window, \(total) programs across \(trimmed.count) channels")
    }

    /// Phase 2, async: fetch upcoming programs to fill in the timeline beyond "now playing."
    /// Loads an initial batch quickly, then backfills remaining channels at lower priority.
    @discardableResult
    func fetchUpcoming(
        channels: [ChannelDisplayItem],
        servers: [ServerConnection],
        replaceExisting: Bool = false
    ) async -> Bool {
        guard !isLoading else {
            debugLog("📺 GuideStore.fetchUpcoming: already loading, skipping")
            return false
        }
        isLoading = true
        // Previously the only `isLoading = false` assignment was on
        // the "no server found" early-return path. The normal happy
        // path fell through without resetting the flag, which meant
        // subsequent `fetchUpcoming` calls (tab switch, pull-to-
        // refresh, iCloud sync triggering a channels refresh) would
        // hit the guard above and no-op forever. It also kept the
        // "Syncing…" indicator pinned and the initial-sync loading
        // cover waiting indefinitely.
        defer { isLoading = false }

        let now = Date()
        let windowStart = now.addingTimeInterval(-3600)
        // Guide Days (Logan 2026-09-11): the playlist's Guide Days setting
        // (1...30, default 7) drives the window forward as well as back.
        let effectiveWindowHours = GuideStore.activeForwardDays() * 24
        let windowEnd = now.addingTimeInterval(Double(effectiveWindowHours) * 3600)

        guard let server = servers.first(where: { $0.isActive }) ?? servers.first else {
            debugLog("📺 GuideStore.fetchUpcoming: no server found")
            return false  // `defer` above resets isLoading
        }
        debugLog("📺 GuideStore.fetchUpcoming: server=\(server.name), type=\(server.type), channels=\(channels.count), rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        let fetchServerID = server.id.uuidString
        beginDisplaying(serverID: fetchServerID)

        // Android parity (Logan 2026-09-11): if the stored Dispatcharr server
        // version is blank when the EPG loads, fetch version + permissions
        // once, persist them, and gate this same run's grid window pass on
        // the fresh value. Launch-time refreshDispatcharrPermissions() is a
        // detached task and can lose the race with the first EPG load, which
        // would silently drop the 0.30 window pass for that run.
        // Capability snapshot, not just the version. The old trigger fired
        // only when `dispatcharrServerVersion` was blank, so a device whose
        // version was already known never re-read the per-user permissions
        // here at all. Now the guide opportunistically refreshes a MISSING
        // or STALE snapshot (about 6 hours) and gates this same run's grid
        // window pass on the fresh value; the launch probe is a detached
        // task and can lose the race with the first EPG load.
        if server.type == .dispatcharrAPI,
           server.dispatcharrServerVersion.isEmpty || server.dispatcharrCapabilities.isStale {
            await DispatcharrCapabilityProbe.refresh(server, reason: "EPG load")
            // Playlist deleted during the probe: never read the model again.
            guard !server.isGone else {
                debugLog("[PLAYLIST] fetchUpcoming: playlist deleted during capability probe, stopping")
                return false
            }
            debugLog("📺 GuideStore.fetchUpcoming: primed Dispatcharr version=\(server.dispatcharrServerVersion.isEmpty ? "?" : server.dispatcharrServerVersion) caps=\(server.dispatcharrCapabilities.debugDescription) for \(server.name)")
        }

        let didRefresh: Bool
        switch server.type {
        case .dispatcharrAPI:
            // Dispatcharr: bulk fetch ALL programs at once (no batching needed).
            // getCurrentPrograms + getBulkUpcomingPrograms handles everything.
            didRefresh = await fetchDispatcharr(
                server: server,
                channels: channels,
                windowStart: windowStart,
                windowEnd: windowEnd,
                replaceExisting: replaceExisting
            )
            // Catch-up depth: after the grid lands, layer the server's
            // own upstream XMLTV sources for deep history. Runs OUTSIDE
            // fetchDispatcharr because its beginBatch/endBatch must
            // commit before fetchXMLTVFromURL writes `programs` (a
            // write between begin and end would be lost to the batch
            // re-assignment).
            //
            // NOT awaited (Discord reports 2026-08-08, verified against an
            // affected server): awaiting here held fetchUpcoming - and the
            // sync indicator, and the guide's first paint on a cold cache -
            // hostage to downloads of multi-hundred-MB national XMLTV feeds.
            // The grid is already committed at this point; the layering only
            // ADDS history, and fetchXMLTVFromURL merges into `programs`
            // per-source, so detaching changes nothing about correctness,
            // only about who waits. Android shipped the same restructure
            // (grid in 4.1s, 31,625 history rows merged 104s later in
            // background, measured on the affected server).
            if !upstreamLayeringInFlight,
               // The playlist's address is changing: the walk waits for the new one.
               !RouteChangeJobs.holdStart(.init(guide: true), what: "guide window walk") {
                upstreamLayeringInFlight = true
                let gridWindowCapable = server.dispatcharrVersionAtLeast("0.30.0")
                upstreamLayeringTask = Task { [weak self] in
                    guard let self else { return }
                    guard !server.isGone else {
                        self.upstreamLayeringInFlight = false
                        return
                    }
                    if gridWindowCapable, didRefresh {
                        // Dispatcharr 0.30: the grid itself serves history and
                        // days ahead; no third-party XMLTV layering needed.
                        await self.extendDispatcharrGridWindow(server: server,
                                                               channels: channels,
                                                               windowEnd: windowEnd)
                    } else {
                        await self.layerDispatcharrUpstreamSources(
                            server: server,
                            channels: channels,
                            windowEnd: windowEnd
                        )
                    }
                    self.upstreamLayeringInFlight = false
                }
            }
        case .xtreamCodes:
            // ONE request covers the whole playlist, so ask for the whole
            // playlist once. This used to be batched (40, then 20 at a time),
            // and because the bulk-XMLTV attempt lived inside the per-batch
            // function, every batch re-downloaded and re-parsed the provider's
            // complete guide. See `fetchXtreamBulkXMLTV` for the measurements.
            var didReceiveAnyResponse = await fetchXtreamBulkXMLTV(
                server: server,
                channels: channels,
                windowStart: windowStart,
                windowEnd: windowEnd,
                replaceExisting: replaceExisting
            )

            // Only when the provider has no usable bulk guide: walk channels
            // individually via get_short_epg. Also unbatched, for a different
            // reason, the walk latches itself off after one run per session
            // (`xtreamFallbackExhausted`), so under the old batching only the
            // FIRST batch ever ran and the remaining batches no-opped. Passing
            // the full list means the walk's own 300-channel cap decides the
            // coverage instead of an arbitrary first-40, which is strictly more
            // EPG for the same request budget.
            if !didReceiveAnyResponse {
                didReceiveAnyResponse = await fetchXtream(
                    server: server,
                    channels: channels,
                    windowStart: windowStart,
                    windowEnd: windowEnd,
                    replaceExisting: replaceExisting
                )
            }
            didRefresh = didReceiveAnyResponse
        case .m3uPlaylist:
            didRefresh = await fetchXMLTV(
                server: server,
                channels: channels,
                windowStart: windowStart,
                windowEnd: windowEnd,
                replaceExisting: replaceExisting
            )
        }

        // Log final state
        let totalPrograms = programs.values.reduce(0) { $0 + $1.count }
        let channelsWithMultiple = programs.values.filter { $0.count > 1 }.count
        debugLog("📺 GuideStore done: \(totalPrograms) programs across \(programs.count) channels, \(channelsWithMultiple) channels have >1 program, rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        // A real network refresh landed, so the loaded data is current as of
        // `now`. Resets the warm-foreground staleness clock (issue #24).
        // Guarded on display ownership: a fetch whose merge was discarded
        // because the user switched playlists mid-flight reports true (to
        // suppress the backstop) but refreshed nothing the user can see, and
        // must not mark the NEW playlist's guide as fresh.
        if didRefresh, displayedServerID == fetchServerID {
            newestFetchedAt = now
            lastCompletedFetch = (serverID: fetchServerID, at: Date())
            // Later replays of the launch's cache read answer "fresh", so a
            // channel-set change with future programs on screen fetches nothing.
            if lastLoadFromCacheResult?.serverID == fetchServerID {
                lastLoadFromCacheResult = (serverID: fetchServerID, isFresh: true)
            }
        }
        return didRefresh
    }

    // MARK: - Dispatcharr
    private func fetchDispatcharr(server: ServerConnection, channels: [ChannelDisplayItem],
                                   windowStart: Date, windowEnd: Date,
                                   replaceExisting: Bool = false) async -> Bool {
        // v1.6.22: use Dispatcharr's REST API exclusively. The
        // previous `{baseURL}/output/epg` XMLTV path was attractive
        // because it included `<category>` tags, but it's:
        //   1. Not part of Dispatcharr's documented API surface.
        //   2. Gated by a LAN-only network access policy by default
        //      since Dispatcharr 0.23.0 (commit 3c55649, Feb 2026).
        //      Every WAN / Cloudflare / Synology QuickConnect user
        //      gets HTTP 403 on the public hostname.
        //   3. A separate Django view from `/api/*`, with its own
        //      auth model. Using it meant maintaining two access
        //      paths to the same underlying data.
        // The `/api/epg/grid/` JSON endpoint covers programs+timing
        // for every Dispatcharr deployment regardless of network
        // policy. Categories are missing from the bulk grid response
        // (server-side serializer omission, ProgramData.custom_properties
        // has them but the hand-rolled grid view drops them; see
        // `apps/epg/api_views.py`'s EPGGridAPIView). Acceptable
        // trade-off: programs render universally, categories can be
        // lazily backfilled per visible cell via /api/epg/programs/<id>/
        // in a future pass if the visual loss matters.

        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                  auth: .apiKey(server.effectiveApiKey),
                                  userAgent: server.effectiveUserAgent,
                                  authMode: server.dispatcharrHeaderMode,
                                  serverID: server.id,
                                  savedUsername: server.dispatcharrCredentialType == .usernamePassword
                                      ? server.username : nil)
        let categoryServerID = server.id.uuidString
        debugLog("📺 [EPG source=dispatcharr-api grid] server=\(server.name)")

        // v1.6.22: honor user-provided XMLTV override URL if set.
        // The auto-derived `/output/epg` fallback is gone, but power
        // users who have a reachable XMLTV source can opt in via
        // Settings → Custom XMLTV URL to pick up `<category>` data
        // the bulk grid omits. We layer the XMLTV merge on top of
        // the REST grid below so categories enrich the same dict.
        let explicitXMLTV = server.dispatcharrXMLTVURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var didLoadXMLTVOverride = false
        if !explicitXMLTV.isEmpty, let xmltvURL = URL(string: explicitXMLTV) {
            debugLog("📺 [EPG source=dispatcharr-api grid + xmltv-override] server=\(server.name) override=\(xmltvURL.host ?? "?")")
            // The override can be any URL, a separate XMLTV aggregator
            // included: the API key goes only to this playlist's own
            // addresses (Server URL or Local URL, by host and port,
            // RedirectAuthPolicy); anywhere else it is fetched without it.
            let xmltvHeaders = server.isOwnAddress(xmltvURL)
                ? api.streamAuthHeaders : RedirectAuthPolicy.withoutSignIn(api.streamAuthHeaders)
            didLoadXMLTVOverride = await fetchXMLTVFromURL(
                url: xmltvURL,
                channels: channels,
                windowStart: windowStart,
                windowEnd: windowEnd,
                headers: xmltvHeaders,
                categoryServerID: categoryServerID,
                replaceExisting: replaceExisting
            )
            // Fall through to bulk grid below: the merge dedupes by
            // (channel, time) so the REST data fills any gaps the
            // override XMLTV missed.
        }

        let batchBasePrograms: [String: [GuideProgram]]? = {
            guard replaceExisting else { return nil }
            guard !didLoadXMLTVOverride else { return programs }
            return replacingWindowBase(for: channels, windowStart: windowStart, windowEnd: windowEnd)
        }()
        beginBatch(basePrograms: batchBasePrograms)
        var shouldCommitBatch = false
        let batchServerID = server.id.uuidString
        defer {
            if shouldCommitBatch {
                endBatch(for: batchServerID, source: "dispatcharr-grid")
            } else {
                cancelBatch()
            }
        }

        // v1.6.22: fetch the EPGData lookup so we can bridge
        // `Channel.epg_data_id → EPGData.tvg_id` when
        // `Channel.tvg_id` doesn't match how the bulk grid keys
        // programs. About 25% of channels on a real Dispatcharr
        // instance have mismatched ids (EPGData is set at XMLTV
        // ingest, Channel.tvg_id is user-configurable). Without
        // this, those channels appear blank in the guide. Failure
        // is non-fatal: an empty map degrades to today's behavior.
        var epgDataIDToTvgID: [Int: String] = [:]
        do {
            epgDataIDToTvgID = try await api.getAllEPGData()
            debugLog("📺 Dispatcharr: fetched epg_data_id → tvg_id map (\(epgDataIDToTvgID.count) rows)")
        } catch {
            debugLog("📺 Dispatcharr: epg_data_id map fetch failed (\(error.localizedDescription)); channels with mismatched tvg_id won't be bridged")
        }

        // Build tvgID ↔ channelID mapping (case-insensitive keys for matching).
        // Includes BOTH the channel's own tvg_id AND its bridged
        // EPGData.tvg_id (via Channel.epg_data_id) so the program
        // match loop below resolves either casing in a single
        // dictionary lookup.
        //
        // v1.7.3 (Issue #20, jdfrey1 2026-05-16): value type is
        // `[String]` rather than `String` so a tvg-id shared by
        // multiple channels (e.g. Teamarr's multi-source channels
        // for one game: Arsenal-1, Arsenal-2, Arsenal-3 all
        // pointing at one EPG entry) routes the matched programs
        // to EVERY channel that shares the tvg-id, not just one
        // winner. The previous `[String: String]` collapsed shared
        // tvg-ids to whichever channel was iterated last, leaving
        // the others with no Guide programs.
        var tvgIDToChannelIDsBuild: [String: [String]] = [:]
        for ch in channels {
            guard let tvg = ch.tvgID, !tvg.isEmpty else { continue }
            let key = tvg.lowercased()
            if tvgIDToChannelIDsBuild[key]?.contains(ch.id) != true {
                tvgIDToChannelIDsBuild[key, default: []].append(ch.id)
            }
        }
        var bridgedEntryCount = 0
        for ch in channels {
            guard let epgID = ch.dispatcharrEPGDataID,
                  let bridgedTvgID = epgDataIDToTvgID[epgID],
                  !bridgedTvgID.isEmpty else { continue }
            let key = bridgedTvgID.lowercased()
            if tvgIDToChannelIDsBuild[key]?.contains(ch.id) != true {
                tvgIDToChannelIDsBuild[key, default: []].append(ch.id)
                bridgedEntryCount += 1
            }
        }
        if bridgedEntryCount > 0 {
            debugLog("📺 Dispatcharr: bridged \(bridgedEntryCount) channels via epg_data_id → EPGData.tvg_id")
        }
        let tvgIDToChannelIDs = tvgIDToChannelIDsBuild
        // Also build channel int ID → display ID mapping for fallback
        let intIDToChannelID: [Int: String] = Dictionary(
            channels.compactMap { ch in
                guard let intID = Int(ch.id) else { return nil }
                return (intID, ch.id)
            },
            uniquingKeysWith: { first, _ in first }
        )
        // THIRD key: channel UUID → display ID. Dispatcharr's Dummy
        // EPG feature (custom-pattern + standard no-EPG fallback)
        // synthesizes program entries whose `tvg_id` is NOT the
        // channel's real tvg_id but the channel's UUID string
        // (`str(channel.uuid)` in Dispatcharr's Python source, see
        // `apps/epg/api_views.py::EPGGridAPIView`). Without this
        // mapping, every channel relying on Dummy EPG would appear
        // blank in the Aerio guide because the first-pass
        // `tvgIDToChannelIDs` lookup misses and the `intIDToChannelID`
        // fallback runs only when `prog.tvg_id` is absent. Lowercase
        // both sides for consistency with the tvgID map.
        let uuidToChannelID: [String: String] = Dictionary(
            channels.compactMap { ch in
                guard let u = ch.uuid, !u.isEmpty else { return nil }
                return (u.lowercased(), ch.id)
            },
            uniquingKeysWith: { first, _ in first }
        )

        // Try the EPG grid endpoint first, returns -1h to +24h in one request with
        // synthetic dummy programs for channels without EPG data.
        lastDispatcharrMaps = DispatcharrGridMaps(serverID: categoryServerID,
                                                  tvgIDToChannelIDs: tvgIDToChannelIDs,
                                                  intIDToChannelID: intIDToChannelID,
                                                  uuidToChannelID: uuidToChannelID)
        #if DEBUG
        debugLog("📺 Dispatcharr: fetching EPG grid, tvgID map has \(tvgIDToChannelIDs.count) entries, intID map has \(intIDToChannelID.count) entries, uuid map has \(uuidToChannelID.count) entries")
        #endif
        do {
            let gridPrograms = try await api.getEPGGrid()
            #if DEBUG
            debugLog("📺 Dispatcharr: EPG grid returned \(gridPrograms.count) programs")
            #endif
            // v1.7.x: run the grid match+merge OFF the main actor. This
            // ~7000-iteration loop (per-program dedup scan + sort) previously
            // ran on the @MainActor and was the dominant cold-start hang
            // (watchdog ~900ms+, plus part of the 2.5s hang). It mirrors the
            // proven off-main XMLTV merge (performXMLTVFetch): build a LOCAL
            // dict seeded from the current batch base, merge via the nonisolated
            // GuideStore.mergeProgramInto(deferSort: true), sort each touched
            // list ONCE at the end, then do a single @Published write. The cids
            // match logic below (Issue #20 shared-tvg-id fan-out, Dummy-EPG UUID
            // key, and intID fallback) is byte-identical to the prior on-main
            // version; only the thread changed. `_pendingPrograms` was seeded
            // by beginBatch above; assigning the merged result back lets the
            // existing `defer`/endBatch commit it with one invalidation.
            let base = _pendingPrograms
            let merged: (dict: [String: [GuideProgram]], matched: Int, viaUUID: Int) =
                await Task.detached(priority: .userInitiated) {
                    GuideStore.mergeGridPrograms(gridPrograms, into: base,
                                                 tvgIDToChannelIDs: tvgIDToChannelIDs,
                                                 intIDToChannelID: intIDToChannelID,
                                                 uuidToChannelID: uuidToChannelID,
                                                 windowStart: windowStart, windowEnd: windowEnd)
                }.value
            _pendingPrograms = merged.dict
            let matched = merged.matched
            let matchedViaUUID = merged.viaUUID
            #if DEBUG
            debugLog("📺 Dispatcharr: EPG grid matched \(matched) programs to channels (\(matchedViaUUID) via Dummy EPG UUID key)")
            #endif

            // v1.6.22: API-only category enrichment for Guide cells
            // and Live-TV cards. Walks the gridPrograms we just
            // merged, identifies the currently-airing program per
            // channel, fans out `/api/epg/programs/<id>/` (the only
            // REST endpoint with categories), throttles at cap-of-4,
            // applies results to BOTH `GuideStore.programs[cid]`
            // (the matching airing GuideProgram's `category` for
            // grid cell tinting) AND `ChannelStore.applyXMLTVCategories`
            // (channel card stripe). API-only. No XMLTV stream.
            //
            // Fire-and-forget: don't block the Guide tab from
            // becoming interactive on the enrichment fan-out (which
            // can be 300+ requests, several seconds of background
            // work even on a healthy server). The Guide cells render
            // with grid data immediately; categories tint in
            // progressively as detail responses land.
            Task { [self] in
                await self.enrichDispatcharrCategories(gridPrograms: gridPrograms,
                                                        api: api,
                                                        tvgIDToChannelIDs: tvgIDToChannelIDs,
                                                        uuidToChannelID: uuidToChannelID,
                                                        serverID: categoryServerID)
            }

            // An empty grid is a failed fetch, not an empty guide: leave
            // shouldCommitBatch false so cancelBatch discards the pending
            // (window-stripped) dict, and report failure so the caller runs its
            // fallback instead of treating the blank as fresh data.
            guard !gridPrograms.isEmpty else {
                debugLog("📺 Dispatcharr: EPG grid returned 0 programmes, discarding batch, falling back")
                return false
            }
            shouldCommitBatch = true
            return true // Grid endpoint succeeded, no need for fallback
        } catch {
            #if DEBUG
            debugLog("📺 Dispatcharr: EPG grid failed (\(error)), falling back to current+bulk approach")
            #endif
        }

        // Fallback: getCurrentPrograms + getBulkUpcomingPrograms (for older Dispatcharr versions
        // that may not have the /api/epg/grid/ endpoint)
        var didFetchFallback = false
        if let current = try? await api.getCurrentPrograms() {
            didFetchFallback = true
            for prog in current {
                guard let start = prog.startTime?.toDate(),
                      let end = prog.endTime?.toDate(),
                      end > windowStart && start < windowEnd else { continue }
                // v1.7.3 (Issue #20): tvg-id may match multiple
                // channels; fan the program out to every matched cid.
                let cids: [String]
                if let tvg = prog.tvgID, !tvg.isEmpty {
                    let key = tvg.lowercased()
                    if let arr = tvgIDToChannelIDs[key], !arr.isEmpty {
                        cids = arr
                    } else if let cid = uuidToChannelID[key] {
                        cids = [cid]
                    } else {
                        cids = []
                    }
                } else if let chInt = prog.channel, let cid = intIDToChannelID[chInt] {
                    cids = [cid]
                } else {
                    cids = []
                }
                if cids.isEmpty { continue }
                let desc = prog.description.isEmpty ? prog.subTitle : prog.description
                for cid in cids {
                    let gp = GuideProgram(channelID: cid, title: prog.title,
                                          description: desc, start: start, end: end,
                                          category: "", programID: prog.programID,
                                          subTitle: prog.subTitle.isEmpty ? nil : prog.subTitle,
                                          season: prog.season, episode: prog.episode,
                                          isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
                                          isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                          isRepeat: prog.isRepeat, posterURL: prog.icon)
                    mergeProgram(gp, for: cid)
                }
            }
        }

        // Bulk fetch upcoming programs as supplement
        if let allPrograms = try? await api.getBulkUpcomingPrograms(maxPages: 10) {
            didFetchFallback = true
            for prog in allPrograms {
                guard let start = prog.startTime?.toDate(),
                      let end = prog.endTime?.toDate(),
                      end > windowStart && start < windowEnd else { continue }
                // v1.7.3 (Issue #20): tvg-id may match multiple
                // channels; fan the program out to every matched cid.
                let cids: [String]
                if let tvg = prog.tvgID, !tvg.isEmpty {
                    let key = tvg.lowercased()
                    if let arr = tvgIDToChannelIDs[key], !arr.isEmpty {
                        cids = arr
                    } else if let cid = uuidToChannelID[key] {
                        cids = [cid]
                    } else {
                        cids = []
                    }
                } else if let chInt = prog.channel, let cid = intIDToChannelID[chInt] {
                    cids = [cid]
                } else {
                    cids = []
                }
                if cids.isEmpty { continue }
                let desc = prog.description.isEmpty ? prog.subTitle : prog.description
                for cid in cids {
                    let gp = GuideProgram(channelID: cid, title: prog.title,
                                          description: desc, start: start, end: end,
                                          category: "", programID: prog.programID,
                                          subTitle: prog.subTitle.isEmpty ? nil : prog.subTitle,
                                          season: prog.season, episode: prog.episode,
                                          isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
                                          isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                          isRepeat: prog.isRepeat, posterURL: prog.icon)
                    mergeProgram(gp, for: cid)
                }
            }
        }

        let didRefresh = didLoadXMLTVOverride || didFetchFallback
        shouldCommitBatch = didRefresh
        return didRefresh
    }

    /// Catch-up depth: Dispatcharr's grid only retains a couple of days
    /// of already-aired programming, so Direct Connect users could not
    /// browse catch-up content older than that even when Guide History
    /// (Edit Server) allows up to 30 days. The server knows where its
    /// guide comes from though: `/api/epg/sources/` lists the XMLTV
    /// feeds assigned to channels, and those upstream feeds usually
    /// carry a much deeper past window. Fetch each active xmltv source
    /// directly and layer it on the already-merged grid exactly like
    /// the manual Custom XMLTV URL override, but with a retention-deep
    /// windowStart so history actually survives the merge's time
    /// filter. The bridged `epg_data_id -> EPGData.tvg_id` keys are
    /// passed through because upstream feeds key programmes by exactly
    /// those ids, which routinely differ from a channel's own tvg_id.
    ///
    /// Per-source failures are silent: sources that point at LAN-only
    /// paths or file mounts on the server simply are not reachable from
    /// the app, and the grid data the user already has is never at
    /// risk. No Dispatcharr auth headers are sent to these URLs (they
    /// are third-party providers; the API key must not leak to them).
    private func layerDispatcharrUpstreamSources(server: ServerConnection,
                                                 channels: [ChannelDisplayItem],
                                                 windowEnd: Date) async {
        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                  auth: .apiKey(server.effectiveApiKey),
                                  userAgent: server.effectiveUserAgent,
                                  authMode: server.dispatcharrHeaderMode,
                                  serverID: server.id,
                                  savedUsername: server.dispatcharrCredentialType == .usernamePassword
                                      ? server.username : nil)
        let sources: [DispatcharrEPGSource]
        do {
            sources = try await api.getEPGSources()
        } catch {
            debugLog("📺 Dispatcharr upstream-source list failed (\(error.localizedDescription)); catch-up depth stays grid-only")
            return
        }
        guard !server.isGone else { return }
        let layerServerID = server.id.uuidString
        let explicit = server.dispatcharrXMLTVURL.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        let candidates: [(sourceID: Int, url: URL)] = sources.compactMap { src in
            guard src.isActive ?? true,
                  src.sourceType == "xmltv",
                  src.hasChannels != false,
                  let raw = src.url?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, raw != explicit,
                  let u = URL(string: raw),
                  let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  seen.insert(raw).inserted else { return nil }
            return (src.id, u)
        }
        guard !candidates.isEmpty else { return }
        // GH #53: scope every feed to the channels Dispatcharr actually
        // sourced FROM it. Previously all channels and all bridged keys went
        // to every feed, so two providers reusing one tvg-id (common; the
        // value is a broadcaster string, not a GUID) both wrote into the same
        // channel. That is the second half of the FANSEAT report: named
        // matches belonging to sibling channels turning up on `120 1`.
        //
        // Each EPGData row names both its tvg_id and its source, so
        // source -> channels falls straight out of /api/epg/epgdata/. If that
        // call fails there is nothing to scope BY, and layering wholesale is
        // what caused the bug, so skip the pass entirely: this is bonus
        // catch-up depth, never the user's guide.
        guard let epgRows = try? await api.getAllEPGDataRows() else {
            debugLog("📺 Dispatcharr upstream layering: epgdata unavailable, cannot scope feeds; skipping")
            return
        }
        var sourceIDByEPGDataID: [Int: Int] = [:]
        var tvgIDByEPGDataID: [Int: String] = [:]
        for row in epgRows where !row.tvgID.isEmpty {
            tvgIDByEPGDataID[row.id] = row.tvgID
            if let src = row.epgSource { sourceIDByEPGDataID[row.id] = src }
        }
        var channelsBySource: [Int: [ChannelDisplayItem]] = [:]
        var bridgedBySource: [Int: [String: [String]]] = [:]
        for ch in channels {
            guard let epgID = ch.dispatcharrEPGDataID,
                  let sourceID = sourceIDByEPGDataID[epgID],
                  let tvg = tvgIDByEPGDataID[epgID], !tvg.isEmpty else { continue }
            channelsBySource[sourceID, default: []].append(ch)
            let key = tvg.lowercased()
            if bridgedBySource[sourceID]?[key]?.contains(ch.id) != true {
                bridgedBySource[sourceID, default: [:]][key, default: []].append(ch.id)
            }
        }
        let urls = candidates.filter { channelsBySource[$0.sourceID]?.isEmpty == false }
        guard !urls.isEmpty else {
            debugLog("📺 Dispatcharr upstream layering: no feed supplies any loaded channel; nothing to layer")
            return
        }
        let historyStart = Date().addingTimeInterval(-GuideStore.activeRetentionSeconds())
        // Android's identical loop caused the 2026-08-08 Discord report: every
        // EPG load downloaded up to EIGHT full upstream XMLTV feeds with no
        // ceiling, so on a server whose feeds are large or slow the guide never
        // populated and sat "syncing" forever. This is BONUS history, never the
        // user's guide, so it runs on a strict budget: fewer sources, a ceiling
        // per source, and a whole-phase deadline checked between sources.
        let deadline = Date().addingTimeInterval(Self.upstreamEPGTotalBudget)
        var layered = 0
        for (sourceID, url) in urls.prefix(Self.maxUpstreamEPGSources) {
            if Date() >= deadline {
                debugLog("📺 upstream-source layering: budget spent after \(layered) source(s); skipping \(min(urls.count, Self.maxUpstreamEPGSources) - layered) more")
                break
            }
            let scopedChannels = channelsBySource[sourceID] ?? []
            debugLog("📺 [EPG source=dispatcharr upstream-source] host=\(url.host ?? "?") scopedChannels=\(scopedChannels.count) historyDays=\(GuideStore.activeRetentionDays())")
            // Per-source ceiling: one enormous or stalled feed must not hold the
            // grid (which the user already has) hostage behind it.
            let sourceTask = Task {
                // GH #53: scopedChannels, not every channel. The channel maps
                // fetchXMLTVFromURL builds (tvg-id, number, UUID) are derived
                // from this list, so a duplicate tvg-id in an unrelated feed
                // has no channel here to land on.
                await fetchXMLTVFromURL(url: url,
                                        channels: scopedChannels,
                                        windowStart: historyStart,
                                        windowEnd: windowEnd,
                                        extraTVGIDs: bridgedBySource[sourceID] ?? [:],
                                        categoryServerID: layerServerID,
                                        replaceExisting: false)
            }
            let watchdog = Task {
                try? await Task.sleep(for: .seconds(Self.upstreamEPGPerSource))
                if !sourceTask.isCancelled {
                    debugLog("📺 upstream-source \(url.host ?? "?") exceeded \(Int(Self.upstreamEPGPerSource))s; skipping it")
                    sourceTask.cancel()
                }
            }
            await sourceTask.value
            watchdog.cancel()
            layered += 1
        }
    }

    /// True while a background upstream-layering pass is running. A refresh
    /// mid-pass must not start a second one: the feeds are identical and the
    /// downloads are enormous.
    private var upstreamLayeringInFlight = false
    /// The window walk or upstream layering launched by fetchUpcoming.
    private var upstreamLayeringTask: Task<Void, Never>?

    /// A background re-sweep or a window walk is paging the server.
    var isGridWorkRunning: Bool { backgroundSweepTask != nil || upstreamLayeringInFlight }

    /// The playlist's address is changing (RouteChangeJobs): the re-sweep and
    /// the window walk read the old address when they started, so they stop.
    func stopGridWorkForRouteChange() {
        cancelBackgroundGridSweep(reason: "the playlist's address is changing")
        if upstreamLayeringInFlight {
            upstreamLayeringTask?.cancel()
            upstreamLayeringTask = nil
            upstreamLayeringInFlight = false
            debugLog("[EPG grid window] window walk stopped: the playlist's address is changing")
        }
    }

    /// Upstream Dispatcharr XMLTV feeds layered for catch-up depth (task #210).
    /// Was 8. Each is a FULL XMLTV download on every EPG load, and the value of
    /// the fourth feed is negligible next to the cost of fetching it.
    private static let maxUpstreamEPGSources = 3
    /// Ceiling on ONE upstream feed.
    private static let upstreamEPGPerSource: TimeInterval = 90
    /// Ceiling on the whole layering phase; past this the grid ships as-is.
    private static let upstreamEPGTotalBudget: TimeInterval = 180

    // MARK: - Xtream Codes

    /// Servers whose per-channel EPG fallback has already been run to
    /// exhaustion this session, and must not be run again.
    ///
    /// The cap and the circuit breaker each bound ONE pass. They do not bound
    /// how many passes happen, and that turned out to be the real multiplier:
    /// measured on an iPhone 2026-08-11, the breaker fired 46 times in a single
    /// session and 5,374 get_short_epg requests still went out, because the
    /// guide re-enters this path on every repaint / group change / refresh.
    /// A provider that has no usable per-stream EPG will not grow one thirty
    /// seconds later, so the answer is remembered per server for the life of
    /// the process. Static (not @State) so it survives the view being torn
    /// down and rebuilt, which is exactly what was re-arming it.
    private static var xtreamFallbackExhausted = Set<String>()
    /// Servers whose bulk xmltv.php answered with a definitive refusal.
    /// 403 is not a transient error and re-asking 155 times in one session
    /// (measured, same device) is indistinguishable from an attack.
    private static var xmltvRefused = Set<String>()


    /// Grid programme -> channel matching and merge (shared-tvg-id fan-out,
    /// Dummy-EPG UUID key, integer channel fallback). Pure: runs off the
    /// main actor for the base grid and for the 0.30 window extension.
    nonisolated static func mergeGridPrograms(_ gridPrograms: [DispatcharrCurrentProgram],
                                              into base: [String: [GuideProgram]],
                                              tvgIDToChannelIDs: [String: [String]],
                                              intIDToChannelID: [Int: String],
                                              uuidToChannelID: [String: String],
                                              windowStart: Date,
                                              windowEnd: Date) -> (dict: [String: [GuideProgram]], matched: Int, viaUUID: Int) {

                    var dict = base
                    var matched = 0
                    var viaUUID = 0
                    var touched = Set<String>()
                    for prog in gridPrograms {
                        guard let start = prog.startTime?.toDate(),
                              let end = prog.endTime?.toDate(),
                              end > windowStart && start < windowEnd else { continue }
                        let cids: [String]
                        if let tvg = prog.tvgID, !tvg.isEmpty {
                            let key = tvg.lowercased()
                            if let arr = tvgIDToChannelIDs[key], !arr.isEmpty {
                                cids = arr
                            } else if let cid = uuidToChannelID[key] {
                                // Dummy EPG entry; the `tvg_id` IS the channel UUID.
                                cids = [cid]
                                viaUUID += 1
                            } else {
                                cids = []
                            }
                        } else if let chInt = prog.channel, let cid = intIDToChannelID[chInt] {
                            cids = [cid]
                        } else {
                            cids = []
                        }
                        if cids.isEmpty { continue }
                        matched += 1
                        let desc = prog.description.isEmpty ? prog.subTitle : prog.description
                        // thread `programID` so ProgramInfoView can lazy-load
                        // `<category>` via /api/epg/programs/<id>/.
                        for cid in cids {
                            let gp = GuideProgram(channelID: cid, title: prog.title,
                                                  description: desc, start: start, end: end,
                                                  category: "", programID: prog.programID,
                                                  subTitle: prog.subTitle.isEmpty ? nil : prog.subTitle,
                                                  season: prog.season, episode: prog.episode,
                                                  isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
                                                  isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                                  isRepeat: prog.isRepeat, posterURL: prog.icon)
                            GuideStore.mergeProgramInto(&dict, program: gp, for: cid, deferSort: true)
                            touched.insert(cid)
                        }
                    }
                    // deferSort:true above; sort each touched list once.
                    for cid in touched { dict[cid]?.sort { $0.start < $1.start } }
                    return (dict, matched, viaUUID)
    }

    /// Dispatcharr 0.30 window extension: the base grid paints the default
    /// -1h..+24h fast; this then fills history back to the playlist's Guide
    /// Days setting (6 h on very large playlists) and forward the same
    /// number of days, one day per request through `start`/`end`, merging via the
    /// same matcher and committing each chunk. Replaces the upstream XMLTV
    /// layering on servers that support the window (no third-party fetch,
    /// no LAN-only 403s).
    /// Furthest point the grid window has been fetched forward to, for
    /// the guide's jump-to-day (Roman via Discord, 2026-09-06).
    private(set) var forwardLoadedUntil: Date?
    private var forwardExtensionInFlight = false

    /// Jump-to-day: fetch the grid forward through `end` (day chunks) when
    /// a Dispatcharr 0.30 server is active and that range is not loaded.
    /// Widen the RESIDENT programme map from the SwiftData cache so the guide
    /// can draw `start...end`. Reads only the days that are missing, merges
    /// them in one publish, and never touches the network: the cache already
    /// holds every day the window walk fetched. Called from the day-strip jump
    /// and from the horizontal-scroll edge, so paging happens before the cells
    /// come on screen.
    func ensureResidentRange(from start: Date? = nil, through end: Date) async {
        guard let container = cachedContainer,
              let serverID = displayedServerID,
              var window = residentWindow,
              !residentPagingInFlight else { return }
        let wantStart = min(start ?? window.start, window.start)
        let wantEnd = max(end, window.end)
        // Align to the same fixed day grid the coverage keys use, and page a
        // whole day at a time: a per-hour page would publish the whole map
        // several times for one scroll.
        let readStart = Self.gridDayFloor(wantStart)
        let readEnd = Self.gridDayCeil(wantEnd)
        guard readStart < window.start || readEnd > window.end else { return }
        residentPagingInFlight = true
        MainThreadWatchdog.shared.begin("ensureResidentRange")
        defer {
            residentPagingInFlight = false
            MainThreadWatchdog.shared.end("ensureResidentRange")
        }
        let existingStart = window.start
        let existingEnd = window.end
        let pageStart = CFAbsoluteTimeGetCurrent()
        // Read only the missing spans (before the resident start, after the
        // resident end), off the main actor, in the same paged form as
        // `loadFromCache`.
        let spans: [(Date, Date)] = [
            readStart < existingStart ? (readStart, existingStart) : nil,
            readEnd > existingEnd ? (existingEnd, readEnd) : nil
        ].compactMap { $0 }
        // Merge base goes INTO the detached task: the 2026-09-12 session8 log
        // measured this page-in at 667 ms
        // ("ensureResidentRange: paged in 6303 programme(s) ... in 667ms",
        // 14:53:50.171) with [HANG] 614 ms and 554 ms on either side of it,
        // because the merge and the per-channel sort ran on the main actor.
        // Now the task returns the finished map and main only commits it.
        let base = programs
        let fetched: (dict: [String: [GuideProgram]], count: Int, skipped: Int) = await Task.detached(priority: .userInitiated) {
            var dict: [String: [GuideProgram]] = base
            var touched: Set<String> = []
            var total = 0
            // Rows already in the map are skipped (iPad blank cells, Logan
            // 2026-10-07 22:20). The span predicate is an overlap test, so a
            // programme straddling the resident edge is read again, and after
            // `catchup-reach-prune` moves the window start off the day grid
            // the floored read re-covers hours the map still holds (log
            // 22:21:14: 1588 rows across 625 channels with the window ending
            // where it began). The copies shared the original's id, which
            // broke the row ForEach's identity: cells drew blank and came
            // back depending on which slice the scroll position produced.
            var residentIDs: [String: Set<String>] = [:]
            var skipped = 0
            for (spanStart, spanEnd) in spans {
                let descriptor = FetchDescriptor<EPGProgram>(
                    predicate: #Predicate<EPGProgram> {
                        $0.serverID == serverID && $0.endTime > spanStart && $0.startTime < spanEnd
                    },
                    sortBy: [SortDescriptor(\.startTime)]
                )
                var offset = 0
                let pageSize = 20_000
                while true {
                    var page = descriptor
                    page.fetchOffset = offset
                    page.fetchLimit = pageSize
                    let rows: [EPGProgram] = autoreleasepool {
                        let ctx = ModelContext(container)
                        return (try? ctx.fetch(page)) ?? []
                    }
                    if rows.isEmpty { break }
                    for ep in rows {
                        let gp = GuideProgram(channelID: ep.channelID, title: ep.title,
                                         description: ep.programDescription,
                                         start: ep.startTime, end: ep.endTime,
                                         category: ep.category,
                                         programID: ep.programID,
                                         subTitle: ep.subTitle, season: ep.season,
                                         episode: ep.episode, isNew: ep.isNew,
                                         isLiveBroadcast: ep.isLiveBroadcast,
                                         isPremiere: ep.isPremiere, isFinale: ep.isFinale,
                                         isRepeat: ep.isRepeat,
                                         posterURL: ep.posterURL.isEmpty ? nil : ep.posterURL)
                        if residentIDs[ep.channelID] == nil {
                            residentIDs[ep.channelID] = Set((dict[ep.channelID] ?? []).map(\.id))
                        }
                        guard residentIDs[ep.channelID]!.insert(gp.id).inserted else {
                            skipped += 1
                            continue
                        }
                        touched.insert(ep.channelID)
                        dict[ep.channelID, default: []].append(gp)
                        total += 1
                    }
                    offset += rows.count
                    if rows.count < pageSize { break }
                }
            }
            // Sort only the channels that gained programmes.
            for cid in touched { dict[cid]?.sort { $0.start < $1.start } }
            return (dict, total, skipped)
        }.value
        // Widen the window even when the cache had nothing for those days, so
        // a quiet day is not re-read on every scroll tick.
        window = (min(window.start, readStart), max(window.end, readEnd))
        residentWindow = window
        if fetched.skipped > 0 {
            debugLog("[GUIDE] resident page-in skipped \(fetched.skipped) row(s) already resident (span \(spans.map { "\(Self.chunkStamp($0.0))..\(Self.chunkStamp($0.1))" }.joined(separator: ", ")))")
        }
        guard fetched.count > 0 else {
            debugLog("📺 GuideStore.ensureResidentRange: cache had no programmes for the new span; window now \(Self.chunkStamp(window.start)) to \(Self.chunkStamp(window.end))")
            return
        }
        _ = commitPrograms(fetched.dict, for: serverID, source: "resident-page-in")
        debugLog("📺 GuideStore.ensureResidentRange: paged in \(fetched.count) programme(s) across \(fetched.dict.count) channel(s) in \(Int((CFAbsoluteTimeGetCurrent() - pageStart) * 1000))ms; window now \(Self.chunkStamp(window.start)) to \(Self.chunkStamp(window.end))")
    }

    func ensureForwardWindow(through end: Date, channels: [ChannelDisplayItem],
                             servers: [ServerConnection]) async {
        guard let server = servers.first(where: { $0.isActive }) ?? servers.first,
              server.type == .dispatcharrAPI, server.dispatcharrVersionAtLeast("0.30.0"),
              let maps = lastDispatcharrMaps, maps.serverID == server.id.uuidString,
              !forwardExtensionInFlight else { return }
        let from = max(forwardLoadedUntil ?? Date().addingTimeInterval(24 * 3600), Date())
        guard end > from.addingTimeInterval(60) else { return }
        forwardExtensionInFlight = true
        defer { forwardExtensionInFlight = false }
        // Aligned to the same fixed UTC day grid as the launch walk, so a jump
        // and a launch walk share coverage keys instead of fighting over them.
        var chunks: [(Date, Date)] = []
        var fStart = Self.gridDayFloor(from)
        let jumpEnd = Self.gridDayCeil(end)
        while fStart < jumpEnd {
            let fEnd = fStart.addingTimeInterval(Self.gridChunkSeconds)
            chunks.append((fStart, fEnd))
            fStart = fEnd
        }
        debugLog("📺 [EPG grid window] jump: \(chunks.count) forward chunk(s) to \(Self.chunkStamp(jumpEnd))")
        let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                 auth: .apiKey(server.effectiveApiKey),
                                 userAgent: server.effectiveUserAgent,
                                 authMode: server.dispatcharrHeaderMode,
                                 serverID: server.id,
                                 savedUsername: server.dispatcharrCredentialType == .usernamePassword
                                     ? server.username : nil)
        await fetchGridChunks(chunks, api: api, maps: maps, serverID: server.id.uuidString)
        persistGridCoverage()
    }

    /// Result of one chunk walk, for the summary log and the All Available
    /// stop rule. `depth` is how many one-day chunks were covered (fetched or
    /// already held) before the walk stopped.
    private struct GridWalkResult {
        var depth = 0
        var visited = 0
        var fetched = 0
        var cached = 0
        static func + (a: GridWalkResult, b: GridWalkResult) -> GridWalkResult {
            GridWalkResult(depth: max(a.depth, b.depth), visited: a.visited + b.visited,
                           fetched: a.fetched + b.fetched, cached: a.cached + b.cached)
        }
    }

    /// Programmes currently resident inside a window, recorded with the live
    /// window's coverage entry.
    private func residentProgramCount(from start: Date, to end: Date) -> Int {
        var count = 0
        for list in programs.values {
            for gp in list where gp.end > start && gp.start < end { count += 1 }
        }
        return count
    }

    private func extendDispatcharrGridWindow(server: ServerConnection,
                                             channels: [ChannelDisplayItem],
                                             windowEnd: Date) async {
        guard let maps = lastDispatcharrMaps, maps.serverID == server.id.uuidString else { return }
        let serverID = server.id.uuidString
        let api = dispatcharrAPI(for: server)
        // Captured before the walk clears the flag: a user-initiated Refresh
        // refetches every chunk in the foreground, which makes the background
        // re-sweep redundant for this round.
        let wasForcedReload = forceFullGridReload
        let now = Date()
        // Guide Days (Logan 2026-09-11): the playlist's own setting governs
        // BOTH directions. History keeps its >5000-channel clamp; forward is
        // days * 24 h. The base grid (-1h..+24h) has already painted.
        let playlistDays = Self.guideDaysRaw()
        let allAvailable = playlistDays == 0
        let rawHistorySecs: TimeInterval = channels.count > Self.largePlaylistChannels
            ? Self.largePlaylistHistorySecs : Self.activeRetentionSeconds()
        // Never fetch further back than the playlist can replay (Logan
        // 2026-09-12): a day nothing archives is a day nobody can open.
        let historySecs = historyReachSeconds(default: rawHistorySecs)
        let historyStart = now.addingTimeInterval(-historySecs)
        let baseStart = now.addingTimeInterval(-3600)
        let baseEnd = now.addingTimeInterval(24 * 3600)
        let forwardEnd = allAvailable
            ? now.addingTimeInterval(TimeInterval(Self.allAvailableMaxDaysAhead) * 86_400)
            : max(windowEnd, now.addingTimeInterval(TimeInterval(playlistDays) * 86_400))
        // The live window is fetched unconditionally on every load (the base
        // grid just committed it), so record whichever aligned days it fully
        // covers rather than let a later walk ask for them again.
        var covered = Self.gridDayCeil(baseStart)
        while covered.addingTimeInterval(Self.gridChunkSeconds) <= baseEnd {
            let dayEnd = covered.addingTimeInterval(Self.gridChunkSeconds)
            recordGridCoverage(start: covered, end: dayEnd,
                               programCount: residentProgramCount(from: covered, to: dayEnd))
            covered = dayEnd
        }
        // Chunks: whole aligned UTC days across the range, history newest-first
        // (catch-up depth users reach first), then forward. Fixed edges are what
        // make the saved coverage reusable on the next launch.
        let today = Self.gridDayFloor(now)
        let rangeStart = Self.gridDayFloor(historyStart)
        let rangeEnd = Self.gridDayCeil(forwardEnd)
        var historyChunks: [(Date, Date)] = []
        var forwardChunks: [(Date, Date)] = []
        var day = rangeStart
        while day < rangeEnd {
            let dayEnd = day.addingTimeInterval(Self.gridChunkSeconds)
            if day < today {
                historyChunks.append((day, dayEnd))
            } else {
                forwardChunks.append((day, dayEnd))
            }
            day = dayEnd
        }
        historyChunks.reverse()
        let historyHours = Int(historySecs / 3600)
        let forwardHours = Int(forwardEnd.timeIntervalSince(now) / 3600)
        guard !historyChunks.isEmpty || !forwardChunks.isEmpty else {
            forceFullGridReload = false
            await pruneOutsideGridWindow(historyStart: historyStart, forwardEnd: forwardEnd, serverID: serverID)
            persistGridCoverage()
            return
        }
        var walk: GridWalkResult
        if allAvailable {
            // All Available (Logan 2026-09-11): walk one-day chunks until a
            // direction runs dry (two consecutive empty chunks), bounded at
            // 30 days back / 60 days ahead so a huge server cannot run
            // forever. The >5000-channel history clamp still applies. A chunk
            // that is already covered counts as covered for the stop rule even
            // when the server had nothing in it.
            debugLog("📺 [EPG source=dispatcharr-api grid window] all available: up to \(historyChunks.count) history + \(forwardChunks.count) forward chunk(s), history clamp \(historyHours)h")
            let back = await fetchGridChunks(historyChunks, api: api, maps: maps,
                                             serverID: serverID,
                                             stopAfterConsecutiveEmpty: 2)
            let ahead = await fetchGridChunks(forwardChunks, api: api, maps: maps,
                                              serverID: serverID,
                                              stopAfterConsecutiveEmpty: 2)
            walk = back + ahead
            debugLog("📺 grid window: all available, back \(back.depth)d ahead \(ahead.depth)d")
        } else {
            let chunks = historyChunks + forwardChunks
            debugLog("📺 [EPG source=dispatcharr-api grid window] \(chunks.count) chunk(s): guideDays=\(playlistDays), history \(historyHours)h, forward to +\(forwardHours)h")
            walk = await fetchGridChunks(chunks, api: api, maps: maps, serverID: serverID)
        }
        debugLog("📺 grid window: \(walk.fetched) of \(walk.visited) chunk(s) fetched (\(walk.cached) cached)")
        debugLog("📺 [EPG grid window] \(walk.fetched) of \(walk.visited) chunk(s) fetched (\(walk.cached) cached), history \(historyHours)h, forward +\(forwardHours)h")
        // An explicit refresh forced this walk to ignore coverage; the walk has
        // now rewritten it, so later walks in this session are incremental again.
        forceFullGridReload = false
        // Both prunes inside one batch: one publish instead of two (see
        // commitPrograms). The identical-content guard skips it when neither
        // prune dropped anything.
        _isCoalescingPrunes = true
        _pendingPrograms = programs
        await pruneOutsideGridWindow(historyStart: historyStart, forwardEnd: forwardEnd, serverID: serverID)
        // Catch-up reach prune on the launch guide load. This is the first point
        // where `channels` (and therefore every channel's catchupDays) is known:
        // `loadFromCache` runs in parallel with the channel fetch, so its own
        // prune call is a no-op on a cold launch.
        await pruneBeyondCatchupReach(channels: channels, serverID: serverID)
        _isCoalescingPrunes = false
        let pruned = _pendingPrograms
        _pendingPrograms = [:]
        _ = commitPrograms(pruned, for: serverID, source: "grid-window-prune")
        // Source-change gate (Logan 2026-09-12). One request for the source
        // list: an explicit Refresh just rewrote every chunk in the foreground
        // so it simply ADOPTS the current fingerprint, while an ordinary load
        // hands the gate to the quiet background re-sweep.
        guard !server.isGone else { return }
        if wasForcedReload {
            if let probe = await fetchEPGSourcesFingerprint(server: server) {
                gridCoverageSourcesFingerprint = probe.fingerprint
                pendingSweepFingerprint = nil
                lastEPGSourceGateCheckAt = Date()
                debugLog("[EPG grid window] explicit refresh adopted the current sources fingerprint (\(probe.count) sources)")
            }
        } else {
            await considerBackgroundGridSweep(server: server, channels: channels,
                                              reason: "guide load", force: true)
        }
        persistGridCoverage()
    }

    /// Fetch, merge and commit grid chunks in order, skipping any chunk this
    /// playlist already fetched inside `gridCoverageTTL`; records the furthest
    /// forward edge reached so a later jump does not refetch it.
    @discardableResult
    private func fetchGridChunks(_ chunks: [(Date, Date)], api: DispatcharrAPI,
                                 maps: DispatcharrGridMaps, serverID: String,
                                 stopAfterConsecutiveEmpty: Int? = nil) async -> GridWalkResult {
        var result = GridWalkResult()
        var total = 0
        var consecutiveEmpty = 0
        let now = Date()
        // Hold grid extent bumps until the walk is over (GuideGridSignal):
        // each batched publish moves the loaded edge, and a re-render of the
        // whole grid per batch is what this walk is trying to avoid.
        _walkInFlight += 1
        defer {
            _walkInFlight -= 1
            if _walkInFlight == 0 { GuideGridSignal.shared.releaseHeldExtentBump() }
        }
        // Publish sparingly: every chunk used to replace `programs`, and one
        // publish re-renders the tab roots and every channel row (probe
        // 2026-09-06: 656 row bodies twice a second for the ~25 s of a
        // 30-day history fill, the tab-switch "hang"). Forward chunks change
        // what is on screen and publish at once; history chunks merge into
        // a staging copy and publish every few chunks and at the end.
        var staged = programs_snapshotForMerge()
        var unpublished = 0
        for (i, (start, end)) in chunks.enumerated() {
            guard displayedServerID == nil || displayedServerID == serverID else { return result }
            result.visited += 1
            // Incremental load: a chunk already fetched inside the TTL is kept
            // as-is. It counts as covered, never as empty, so an already-loaded
            // quiet day cannot end an All Available walk early.
            if gridChunkIsCovered(start: start, end: end, now: now) {
                consecutiveEmpty = 0
                result.cached += 1
                result.depth = i + 1
                continue
            }
            let programs: [DispatcharrCurrentProgram]
            do {
                programs = try await api.getEPGGrid(start: start, end: end)
            } catch {
                debugLog("📺 grid window chunk failed (\(error.localizedDescription)); stopping extension")
                break
            }
            result.fetched += 1
            recordGridCoverage(start: start, end: end, programCount: programs.count)
            if programs.isEmpty {
                consecutiveEmpty += 1
                if let limit = stopAfterConsecutiveEmpty, consecutiveEmpty >= limit {
                    debugLog("📺 grid window: \(limit) empty chunk(s) in a row, direction done")
                    break
                }
                continue
            }
            consecutiveEmpty = 0
            result.depth = i + 1
            let base = staged
            let merged = await Task.detached(priority: .utility) {
                GuideStore.mergeGridPrograms(programs, into: base,
                                             tvgIDToChannelIDs: maps.tvgIDToChannelIDs,
                                             intIDToChannelID: maps.intIDToChannelID,
                                             uuidToChannelID: maps.uuidToChannelID,
                                             windowStart: start, windowEnd: end)
            }.value
            staged = merged.dict
            total += merged.matched
            unpublished += 1
            debugLog("📺 grid window chunk \(Self.chunkStamp(start))..\(Self.chunkStamp(end)): \(programs.count) from server, \(merged.matched) matched")
            let isForward = end > Date()
            // Publish at once only for the chunks the guide can show right
            // now (the next 48 h). Every forward chunk used to publish, and on
            // the Apple TV each publish of the whole map cost a 500 to 960 ms
            // main-thread stall as 663 rows re-rendered; an All Available walk
            // is 61 chunks, so the app stuttered for most of a minute after
            // every launch and refresh (atv log 2026-10-02 16:13 to 16:14,
            // 279 [HANG] lines). Later days merge into the staging copy and
            // publish every six chunks and at the end.
            // Far chunks batch 20 at a time: on the Release build every
            // batched publish past 100k programs still cost 500 to 700 ms
            // (16:55 run, 12 publishes for 43 chunks), so a 61-chunk walk now
            // publishes about five times in all.
            let isNearTerm = isForward && start < Date().addingTimeInterval(48 * 3600)
            if isNearTerm || unpublished >= 20 || i == chunks.count - 1 {
                guard commitPrograms(staged, for: serverID, source: "dispatcharr-grid-window") else { return result }
                unpublished = 0
                staged = programs_snapshotForMerge()
            }
            if isForward, end > (forwardLoadedUntil ?? .distantPast) { forwardLoadedUntil = end }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if unpublished > 0 {
            _ = commitPrograms(staged, for: serverID, source: "dispatcharr-grid-window")
        }
        debugLog("📺 grid window extension done: \(total) programmes merged over \(result.fetched) fetched chunk(s) of \(chunks.count)")
        return result
    }

    // MARK: - Background EPG re-sweep (Dispatcharr source changes)

    /// Sorted "id:updated_at" over the server's EPG sources. A source with no
    /// stamp (a dummy source never refreshes) contributes "id:none", so adding
    /// or removing one still changes the fingerprint.
    nonisolated static func epgSourcesFingerprint(_ sources: [DispatcharrEPGSource]) -> String {
        sources.map { src -> String in
            let stamp = src.updatedAt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return "\(src.id):\(stamp.isEmpty ? "none" : stamp)"
        }
        .sorted()
        .joined(separator: ",")
    }

    private func dispatcharrAPI(for server: ServerConnection) -> DispatcharrAPI {
        DispatcharrAPI(baseURL: server.effectiveBaseURL,
                       auth: .apiKey(server.effectiveApiKey),
                       userAgent: server.effectiveUserAgent,
                       authMode: server.dispatcharrHeaderMode,
                       serverID: server.id,
                       savedUsername: server.dispatcharrCredentialType == .usernamePassword
                           ? server.username : nil)
    }

    /// One request: the EPG source list, reduced to its fingerprint. nil when
    /// the list is unreadable, which is logged once per session and leaves the
    /// 12 h chunk TTL as the only freshness mechanism.
    private func fetchEPGSourcesFingerprint(server: ServerConnection) async -> (fingerprint: String, count: Int)? {
        do {
            let sources = try await dispatcharrAPI(for: server).getEPGSources()
            loggedEPGSourcesUnreadable = false
            return (Self.epgSourcesFingerprint(sources), sources.count)
        } catch {
            if !loggedEPGSourcesUnreadable {
                loggedEPGSourcesUnreadable = true
                debugLog("[EPG grid window] sources list unreadable (\(error.localizedDescription)); falling back to the 12 h chunk TTL")
            }
            return nil
        }
    }

    /// The gate. Fetches the source list, compares it with the fingerprint the
    /// cached chunks were written under, and starts the background sweep only
    /// when something actually changed. Throttled to
    /// `epgSourceGateInterval`, so the 5-minute foreground sweep hook and the
    /// foreground edge can both call it freely.
    ///
    /// Never drops coverage and never blocks the guide: the cached chunks stay
    /// on screen either way (Logan 2026-09-12).
    func considerBackgroundGridSweep(server: ServerConnection,
                                     channels: [ChannelDisplayItem],
                                     reason: String,
                                     force: Bool = false) async {
        guard !server.isGone, server.type == .dispatcharrAPI,
              server.dispatcharrVersionAtLeast("0.30.0") else { return }
        guard let maps = lastDispatcharrMaps, maps.serverID == server.id.uuidString else { return }
        if backgroundSweepTask != nil { return }
        if RouteChangeJobs.holdStart(.init(guide: true), what: "guide re-sweep") { return }
        if !force, let last = lastEPGSourceGateCheckAt,
           Date().timeIntervalSince(last) < Self.epgSourceGateInterval { return }
        guard let probe = await fetchEPGSourcesFingerprint(server: server) else { return }
        // Playlist deleted while the fingerprint request ran (2026-10-14
        // delete crash audit): never read the model again.
        guard !server.isGone else {
            debugLog("[PLAYLIST] background grid sweep gate: skipped, playlist was deleted")
            return
        }
        lastEPGSourceGateCheckAt = Date()
        // Per source (Android bacd6d0e): only the sources whose
        // (id, last-updated) pair is new since the cached guide are in scope.
        let forced = EPGSweepStore.forcedSourceID
        guard let plan = EPGSweepPlanner.plan(fresh: probe.fingerprint,
                                              stored: gridCoverageSourcesFingerprint,
                                              forcedSourceID: forced) else {
            debugLog("[EPG grid window] sources unchanged, background sweep skipped")
            return
        }
        debugLog("[EPG grid window] sources changed (\(plan.changedSourceIDs.count) of \(probe.count) refreshed since cache\(forced.map { ", source \($0) forced" } ?? "")\(plan.allChannels ? ", all channels" : ""), gate: \(reason)); scheduling background re-sweep")
        pendingSweepFingerprint = probe.fingerprint
        pendingSweepPlan = plan
        startBackgroundGridSweep(server: server, channels: channels, maps: maps)
    }

    func cancelBackgroundGridSweep(reason: String) {
        guard backgroundSweepTask != nil else { return }
        backgroundSweepTask?.cancel()
        backgroundSweepTask = nil
        backgroundSweepGeneration &+= 1
        debugLog("[EPG grid window] background re-sweep cancelled (\(reason))")
    }

    /// Sweep order: today first (what the guide is showing), then forward days
    /// ascending, then history newest-first. Same fixed UTC day grid as the
    /// launch walk, so each swept day lands on the coverage key it replaces.
    private func backgroundSweepDays() -> [Date] {
        let now = Date()
        let playlistDays = Self.guideDaysRaw()
        let forwardDays = playlistDays == 0 ? Self.allAvailableMaxDaysAhead : playlistDays
        let historySecs = historyReachSeconds(default: Self.activeRetentionSeconds())
        let today = Self.gridDayFloor(now)
        let rangeStart = Self.gridDayFloor(now.addingTimeInterval(-historySecs))
        let rangeEnd = Self.gridDayCeil(now.addingTimeInterval(TimeInterval(forwardDays) * 86_400))
        var forward: [Date] = []
        var history: [Date] = []
        var day = rangeStart
        while day < rangeEnd {
            if day > today { forward.append(day) } else if day < today { history.append(day) }
            day = day.addingTimeInterval(Self.gridChunkSeconds)
        }
        history.reverse()
        // History is almost immutable: a day that has already aired does not
        // change when Dispatcharr refreshes a source, and re-fetching it costs
        // a request plus a full-map merge for nothing.
        //
        // Evidence (session7.txt, the 14:19 launch): the gate fired at
        // 14:19:56.012 ("sources changed (7 sources, gate: guide load)") and
        // the sweep then ran 91 days from 14:19:56.020 to 14:25:14.556,
        // 5 min 18 s of continuous fetch + merge + publish starting 30 s after
        // launch, merging 65,570 programs to correct at most a day or two.
        // Logan refreshes his EPG sources every few hours, so the fingerprint
        // legitimately differs on EVERY launch and this ran every time.
        //
        // Keeping a two-day history tail still catches a provider correcting
        // last night's schedule (which catch-up plays back); everything older
        // stays on the cached chunk and is refreshed only by an explicit
        // Refresh, which still walks the full window.
        let historyTail = Array(history.prefix(Self.backgroundSweepHistoryDays))
        // The sweep covers the WHOLE cached forward range (Logan 2026-09-12:
        // full cache kept, and a low-resource sweep scans for changes after
        // settle). Days outside the resident window do not publish: see
        // `persistSweptDay`, which merges them straight into the on-disk store
        // off the main actor, so the resident cap holds while the cache stays
        // correct all the way out to the last cached day.
        return [today] + forward + historyTail
    }

    private func startBackgroundGridSweep(server: ServerConnection,
                                          channels: [ChannelDisplayItem],
                                          maps: DispatcharrGridMaps) {
        let serverID = server.id.uuidString
        if let previous = backgroundSweepTask {
            previous.cancel()
            debugLog("[EPG grid window] background re-sweep superseded (a new sweep is starting)")
        }
        backgroundSweepGeneration &+= 1
        let generation = backgroundSweepGeneration
        backgroundSweepRemaining = backgroundSweepDays()
        let api = dispatcharrAPI(for: server)
        // Background priority on purpose: this competes with nothing.
        backgroundSweepTask = Task(priority: .background) { [weak self] in
            await self?.runBackgroundGridSweep(api: api, maps: maps, serverID: serverID,
                                               generation: generation)
        }
    }

    /// True while the sweep must hold still: a tune is between press and first
    /// frame, or the app is not in the foreground.
    private var backgroundSweepShouldPause: Bool {
        if TuneTimeline.shared.isTuning { return true }
        if !MultiviewStore.shared.tiles.isEmpty { return true }
        return UIApplication.shared.applicationState != .active
    }

    /// Re-fetch one day per request, pausing between them, replacing that day's
    /// programs as each chunk lands. A day the server answers empty is left
    /// alone: an empty answer is a failed fetch far more often than it is a day
    /// with no programming, and blanking a day on screen is the one outcome
    /// worse than a stale one.
    private func runBackgroundGridSweep(api: DispatcharrAPI,
                                        maps: DispatcharrGridMaps,
                                        serverID: String,
                                        generation: Int) async {
        /// False once a newer sweep started or this one was cancelled: the
        /// shared remaining list and task slot then belong to someone else.
        var isCurrent: Bool { generation == backgroundSweepGeneration }
        let startedWith = backgroundSweepRemaining.count
        debugLog("[EPG grid window] background re-sweep starting: \(startedWith) day(s), \(Int(Self.backgroundSweepChunkPause * 1000))ms apart")
        // Settle first: the guide paints from cache, and a tune started with
        // the launch is past first frame, before the first request goes out.
        try? await Task.sleep(for: .seconds(Self.backgroundSweepSettleDelay))
        guard isCurrent, !Task.isCancelled, let container = cachedContainer else { return }
        // Delta-only sweep (Android bacd6d0e, Logan: never rewrite everything).
        // Scope: only channels fed by the refreshed sources; a first sweep or
        // a decoder bump covers every channel.
        let plan = pendingSweepPlan
        var scopeIDs: Set<String>? = nil
        if let plan, !plan.allChannels {
            guard let keys = await EPGSweepStore.keysForSources(api: api, sourceIDs: plan.changedSourceIDs) else {
                if isCurrent { backgroundSweepTask = nil }
                return
            }
            let ids = EPGSweepStore.channelIDs(forKeys: keys, tvgIDToChannelIDs: maps.tvgIDToChannelIDs)
            guard isCurrent else { return }
            if ids.isEmpty {
                debugLog("[EPG grid window] refreshed sources feed no channels here; nothing to sweep")
                if let fp = pendingSweepFingerprint { gridCoverageSourcesFingerprint = fp }
                pendingSweepFingerprint = nil
                pendingSweepPlan = nil
                persistGridCoverage()
                backgroundSweepTask = nil
                return
            }
            scopeIDs = ids
        }
        let scope = scopeIDs
        let sweepReach = catchupReachDays
        let sweepCap = historyCapSeconds(channelCount: ChannelStore.shared.channels.count)
        // Resume: a day applied toward this same server state is not fetched
        // again after an interruption.
        let progressKey = EPGSweepStore.progressKey(fingerprint: pendingSweepFingerprint ?? "")
        var doneDays = EPGSweepStore.progress(serverID: serverID, key: progressKey)
        if !doneDays.isEmpty {
            let before = backgroundSweepRemaining.count
            backgroundSweepRemaining.removeAll { doneDays.contains($0) }
            debugLog("[EPG grid window] background re-sweep resuming: \(before - backgroundSweepRemaining.count) of \(before) day(s) already applied")
        }
        let sweepT0 = Date()
        var totalWrites = 0
        var totalIDOnly = 0
        var staged = programs_snapshotForMerge()
        var unpublished = 0
        var swept = 0
        var merged = 0
        while isCurrent, !backgroundSweepRemaining.isEmpty {
            if Task.isCancelled { break }
            guard displayedServerID == nil || displayedServerID == serverID else {
                debugLog("[EPG grid window] background re-sweep stopped: the guide now displays another playlist")
                if isCurrent { backgroundSweepTask = nil }
                return
            }
            // Pause (do not abandon): resume on the same remaining list.
            while backgroundSweepShouldPause {
                if Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(5))
            }
            if Task.isCancelled { break }
            // Re-check after the awaits above: a newer sweep or a cancel may
            // own (or have emptied) the list now. Never pop an empty array.
            guard isCurrent else {
                debugLog("[EPG grid window] background re-sweep superseded")
                return
            }
            guard !backgroundSweepRemaining.isEmpty else { break }
            let day = backgroundSweepRemaining.removeFirst()
            let dayEnd = day.addingTimeInterval(Self.gridChunkSeconds)
            // A day the published map does not hold must not be merged into it:
            // that is what would pull the whole cached span back into memory.
            // It goes to the on-disk store instead, off the main actor, with no
            // publish, and is paged in later by `ensureResidentRange`.
            let isResidentDay: Bool = {
                guard let w = residentWindow else { return true }
                return day < w.end && dayEnd > w.start
            }()
            let t0Day = Date()
            let fetched: [DispatcharrCurrentProgram]
            do {
                fetched = try await api.getEPGGrid(start: day, end: dayEnd, lowPriority: true)
            } catch {
                debugLog("[EPG grid window] background re-sweep chunk \(Self.chunkStamp(day)) failed (\(error.localizedDescription)); stopping, will retry on the next gate")
                break
            }
            swept += 1
            guard !fetched.isEmpty else {
                debugLog("[EPG grid window] background re-sweep chunk \(Self.chunkStamp(day)): server returned nothing, keeping the cached day")
                try? await Task.sleep(for: .seconds(Self.backgroundSweepChunkPause))
                continue
            }
            // Diff the day against the cache and write only the additions,
            // removals, and changes (EPGDayDiff), off the main actor.
            let now = Date()
            let tFetch = Date()
            let dayResult = await EPGCacheWriteGate.shared.run("swept day") {
              await Task.detached(priority: .background) { () -> (EPGSweepStore.DayOutcome?, [String: [GuideProgram]]) in
                let fresh = GuideStore.mergeGridPrograms(fetched, into: [:],
                                                         tvgIDToChannelIDs: maps.tvgIDToChannelIDs,
                                                         intIDToChannelID: maps.intIDToChannelID,
                                                         uuidToChannelID: maps.uuidToChannelID,
                                                         windowStart: day, windowEnd: dayEnd)
                let inScope: ((String) -> Bool)? = scope.map { ids in { ids.contains($0) } }
                var rows: [EPGDiffRow] = []
                var scoped: [String: [GuideProgram]] = [:]
                for (channelID, all) in fresh.dict where inScope?(channelID) ?? true {
                    // Never write an aired row the catch-up prune would drop
                    // again before the next run (see EPGHistoryWindow).
                    let floor = EPGHistoryWindow.floor(reachDays: sweepReach[channelID], capSeconds: sweepCap, now: now)
                    let list = all.filter { $0.end > floor }
                    guard !list.isEmpty else { continue }
                    scoped[channelID] = list
                    for gp in list {
                        rows.append(EPGDiffRow(channelID: channelID, start: gp.start, end: gp.end,
                                               title: gp.title, description: gp.description,
                                               subTitle: gp.subTitle, season: gp.season,
                                               episode: gp.episode, isNew: gp.isNew,
                                               isLiveBroadcast: gp.isLiveBroadcast,
                                               isPremiere: gp.isPremiere, isFinale: gp.isFinale,
                                               isRepeat: gp.isRepeat, iconURL: gp.posterURL ?? "",
                                               category: gp.category, programID: gp.programID))
                    }
                }
                let outcome = EPGSweepStore.applyDay(container: container, serverID: serverID,
                                                     fetched: rows, day: day, dayEnd: dayEnd,
                                                     inScope: inScope, now: now)
                return (outcome, scoped)
              }.value
            }
            guard let outcome = dayResult.0 else { break }
            let dayMs = Int(Date().timeIntervalSince(t0Day) * 1000)
            debugLog("[EPG grid window] sweep day=\(Self.chunkStamp(day)) fetched=\(fetched.count) inScope=\(outcome.fetchedInScope) unchanged=\(outcome.unchanged) added=\(outcome.added) removed=\(outcome.removed) changed=\(outcome.changed) writes=\(outcome.writes) idOnly=\(outcome.idOnly) fetchMs=\(Int(tFetch.timeIntervalSince(t0Day) * 1000)) diffMs=\(outcome.diffMs) ms=\(dayMs)")
            totalWrites += outcome.writes
            totalIDOnly += outcome.idOnly
            doneDays.insert(day)
            EPGSweepStore.saveProgress(serverID: serverID, key: progressKey, days: doneDays)
            recordGridCoverage(start: day, end: dayEnd, programCount: fetched.count)
            // Republish only resident days that actually changed.
            guard isResidentDay, outcome.writes + outcome.idOnly > 0 else {
                try? await Task.sleep(for: .seconds(Self.backgroundSweepChunkPause))
                continue
            }
            let freshScoped = dayResult.1
            let stagedIn = staged
            staged = [:]
            let result = await Task.detached(priority: .background) {
                var dict = stagedIn
                for (channelID, replacement) in freshScoped where !replacement.isEmpty {
                    var out = (stagedIn[channelID] ?? []).filter { $0.end <= day || $0.start >= dayEnd }
                    out.append(contentsOf: replacement)
                    out.sort { $0.start < $1.start }
                    dict[channelID] = out
                }
                return dict
            }.value
            staged = result
            merged += outcome.writes
            unpublished += 1
            // Batched publishes: see `backgroundSweepPublishEvery`. The FIRST
            // chunk is today, the day the guide is showing, so it publishes on
            // its own the moment it lands; every later chunk is off screen and
            // coalesces into a much larger batch.
            let isFirstChunk = swept == 1
            if isFirstChunk || unpublished >= Self.backgroundSweepPublishEvery || backgroundSweepRemaining.isEmpty {
                guard isCurrent else {
                    debugLog("[EPG grid window] background re-sweep superseded")
                    return
                }
                guard commitPrograms(staged, for: serverID, source: "dispatcharr-grid-resweep") else {
                    backgroundSweepTask = nil
                    return
                }
                unpublished = 0
                staged = programs_snapshotForMerge()
            }
            try? await Task.sleep(for: .seconds(Self.backgroundSweepChunkPause))
        }
        guard isCurrent else {
            debugLog("[EPG grid window] background re-sweep superseded: \(swept) of \(startedWith) day(s) done")
            return
        }
        if unpublished > 0 {
            _ = commitPrograms(staged, for: serverID, source: "dispatcharr-grid-resweep")
        }
        let finished = backgroundSweepRemaining.isEmpty && !Task.isCancelled
        if finished, let fingerprint = pendingSweepFingerprint {
            // Only a COMPLETED sweep adopts the fingerprint; an interrupted one
            // leaves the old value so the next gate check sweeps again.
            gridCoverageSourcesFingerprint = fingerprint
            pendingSweepFingerprint = nil
            pendingSweepPlan = nil
            EPGSweepStore.clearProgress(serverID: serverID)
        }
        persistGridCoverage()
        // Catch-up reach prune at the end of every sweep (Logan 2026-09-12).
        // No whole-cache save afterwards: every applied day already wrote its
        // delta to the store.
        await pruneBeyondCatchupReach(channels: ChannelStore.shared.channels, serverID: serverID)
        debugLog("[EPG grid window] background re-sweep \(finished ? "complete" : "interrupted"): \(swept) of \(startedWith) day(s) fetched, \(doneDays.count) applied, writes=\(totalWrites) idOnly=\(totalIDOnly) in \(Int(Date().timeIntervalSince(sweepT0) * 1000)) ms")
        if isCurrent { backgroundSweepTask = nil }
    }

    private static func chunkStamp(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"; return f.string(from: d)
    }

    /// Current committed programmes as the merge base for a window chunk.
    private func programs_snapshotForMerge() -> [String: [GuideProgram]] { residentPrograms }

    /// The map a merge or prune must start from: the staging copy while a
    /// batch is open (so a second pass sees the first pass's result), else
    /// the published map.
    private var residentPrograms: [String: [GuideProgram]] { _isCoalescingPrunes ? _pendingPrograms : programs }
    /// Set only around the post-walk prunes. Kept apart from `_isBatching`,
    /// whose XMLTV batch writes `_pendingPrograms` itself and must not have a
    /// concurrent commit land on top of it.
    private var _isCoalescingPrunes = false

    /// Standard XC EPG: the server's bulk `xmltv.php` guide (full programmes,
    /// server-native naming + categories), matched by tvg-id through the same
    /// XMLTV path M3U uses. XC channels carry their epg_channel_id as tvgID
    /// (`ChannelStore.fetchXtream`).
    ///
    /// SEPARATE from the per-stream fallback below, and that separation is the
    /// whole point. One `xmltv.php` request returns the programmes for the
    /// ENTIRE playlist, so it is a whole-playlist operation that must run once.
    /// It used to live at the top of the per-channel function, which
    /// `fetchUpcoming` called once per 20-channel batch, so a single guide
    /// load re-downloaded and re-parsed the complete feed once per batch.
    /// Measured 2026-08-11: 91 downloads of a 44 MB feed in five minutes on one
    /// provider, and 576 downloads of another's 33 MB feed (~19 GB) in a single
    /// session, which is the other half of why that provider's Cloudflare
    /// banned the user's IP. Callers must hand this the FULL channel list.
    private func fetchXtreamBulkXMLTV(server: ServerConnection, channels: [ChannelDisplayItem],
                                      windowStart: Date, windowEnd: Date,
                                      replaceExisting: Bool = false) async -> Bool {
        let api = XtreamCodesAPI(baseURL: server.effectiveBaseURL,
                                  username: server.username,
                                  password: server.effectivePassword)
        let serverKey = server.id.uuidString
        guard let xmltvURL = api.xmltvURL(), !Self.xmltvRefused.contains(serverKey) else { return false }
        return await fetchXMLTVFromURL(
            url: xmltvURL, channels: channels,
            windowStart: windowStart, windowEnd: windowEnd,
            categoryServerID: serverKey,
            replaceExisting: replaceExisting)
    }

    /// Per-stream `get_short_epg` fallback, for providers whose bulk
    /// `xmltv.php` yields nothing usable (no such endpoint, or no channel
    /// carries an epg_channel_id). Genuinely per-channel, hence the cap, the
    /// circuit breaker and the once-per-session latch below.
    private func fetchXtream(server: ServerConnection, channels: [ChannelDisplayItem],
                              windowStart: Date, windowEnd: Date,
                              replaceExisting: Bool = false) async -> Bool {
        debugLog("[MEM] fetchXtream begin rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        let api = XtreamCodesAPI(baseURL: server.effectiveBaseURL,
                                  username: server.username,
                                  password: server.effectivePassword)
        let serverKey = server.id.uuidString

        if Self.xtreamFallbackExhausted.contains(serverKey) {
            debugLog("📺 XC per-channel EPG fallback skipped for \(server.name): already exhausted this session.")
            return false
        }
        Self.xtreamFallbackExhausted.insert(serverKey)

        let batchBasePrograms = replaceExisting
            ? replacingWindowBase(for: channels, windowStart: windowStart, windowEnd: windowEnd)
            : nil
        beginBatch(basePrograms: batchBasePrograms)
        var shouldCommitBatch = false
        defer {
            if shouldCommitBatch {
                endBatch(for: serverKey, source: "xtream-short-epg")
            } else {
                cancelBatch()
            }
        }

        // Fetch with limited concurrency (max 3 concurrent) and 15s timeout per request.
        //
        // HARD CAP + CIRCUIT BREAKER (2026-08-11). This loop used to walk EVERY
        // channel in the playlist. On a 14k-channel panel that is 14,263 API
        // calls in one guide load, three at a time, for minutes on end. Measured
        // on crx.watch: 14,264 get_short_epg requests in a single session, which
        // tripped the provider's Cloudflare bot protection and got the user's IP
        // banned outright -- the stream endpoint then answered every play with
        // `403 [Bot-Protection]: You are banned for repeated abuse` while the
        // (Cloudflare-fronted) API kept working, so it looked like a playback
        // bug rather than what it was: this app hammering the provider.
        //
        // Two independent brakes, because either alone is insufficient:
        //   * the cap bounds a SUCCESSFUL walk (a provider that answers happily
        //     still must not receive thousands of requests for one guide paint),
        //   * the breaker aborts a FAILING walk immediately (when the provider
        //     is rejecting us, continuing is both useless and what escalates a
        //     rate-limit into a ban).
        let maxFallbackChannels = 300
        let breakerFailureThreshold = 8
        let cappedChannels = Array(channels.prefix(maxFallbackChannels))
        if channels.count > maxFallbackChannels {
            DebugLogger.shared.log(
                "EPG per-channel fallback capped: \(cappedChannels.count) of \(channels.count) channels "
                + "(bulk xmltv.php yielded nothing for this provider). The rest keep whatever the grid already has.",
                category: "EPG", level: .warning)
        }

        let didReceiveAnyResponse = await withTaskGroup(of: (String, [GuideProgram], Bool).self) { group in
            let maxConcurrent = 3
            var launched = 0
            var didReceiveAnyResponse = false
            var consecutiveFailures = 0
            var tripped = false

            for ch in cappedChannels {
                if tripped { break }
                if launched >= maxConcurrent {
                    if let (channelID, progs, didRespond) = await group.next() {
                        didReceiveAnyResponse = didReceiveAnyResponse || didRespond
                        if didRespond {
                            consecutiveFailures = 0
                        } else {
                            consecutiveFailures += 1
                            if consecutiveFailures >= breakerFailureThreshold {
                                tripped = true
                                DebugLogger.shared.log(
                                    "EPG per-channel fallback ABORTED after \(consecutiveFailures) consecutive "
                                    + "failures. The provider is refusing these requests; continuing would only "
                                    + "deepen a rate-limit or ban.",
                                    category: "EPG", level: .warning)
                            }
                        }
                        for p in progs { mergeProgram(p, for: channelID) }
                    }
                }
                launched += 1

                group.addTask { [api] in
                    let result: ([GuideProgram], Bool) = await withTaskGroup(of: ([GuideProgram], Bool).self) { inner in
                        inner.addTask {
                            let response = try? await api.getEPG(streamID: ch.id, limit: 12)
                            // Aerio integration fix: PR #13's tuple wrapping
                            // (the inner.addTask now returns `(progs, ok)`)
                            // breaks Swift's type inference on the
                            // compactMap below, the closure has both
                            // `return nil` and `return GuideProgram(...)`
                            // branches, and the outer tuple makes
                            // `ElementOfResult` ambiguous between
                            // `GuideProgram` and `GuideProgram?`. Explicit
                            // closure return type annotation pins it.
                            let progs: [GuideProgram] = (response?.epgListings ?? []).compactMap { item -> GuideProgram? in
                                guard let start = Self.parseXtreamDate(item.start),
                                      let end = Self.parseXtreamDate(item.end),
                                      end > windowStart && start < windowEnd else { return nil }
                                return GuideProgram(channelID: ch.id, title: item.title,
                                                    description: item.description,
                                                    start: start, end: end, category: "")
                            }
                            return (progs, response != nil)
                        }
                        inner.addTask {
                            try? await Task.sleep(nanoseconds: 15_000_000_000)
                            return ([], false)
                        }
                        let result = await inner.next() ?? ([], false)
                        inner.cancelAll()
                        return result
                    }
                    return (ch.id, result.0, result.1)
                }
            }

            for await (channelID, progs, didRespond) in group {
                didReceiveAnyResponse = didReceiveAnyResponse || didRespond
                for p in progs { mergeProgram(p, for: channelID) }
            }

            return didReceiveAnyResponse
        }

        shouldCommitBatch = didReceiveAnyResponse
        return didReceiveAnyResponse
    }

    // MARK: - Dispatcharr Category Enrichment (v1.6.22)

    /// Pulls categories for the currently-airing program per channel
    /// via `/api/epg/programs/<id>/` (the only REST endpoint with
    /// the `categories` array (the bulk `/api/epg/grid/` strips
    /// them server-side). Fans out at cap-of-4 concurrency, then
    /// writes the result to BOTH the matching `GuideProgram.category`
    /// in `programs[channelID]` (for Guide-grid cell tinting) AND
    /// `ChannelStore.applyXMLTVCategories` (for Live-TV card stripe).
    /// Pure REST API path; no XMLTV stream involved.
    private func enrichDispatcharrCategories(
        gridPrograms: [DispatcharrCurrentProgram],
        api: DispatcharrAPI,
        tvgIDToChannelIDs: [String: [String]],
        uuidToChannelID: [String: String],
        serverID: String
    ) async {
        let now = Date()
        var currentByChannelID: [String: Int] = [:]
        var programIDByChannelID: [String: Int] = [:]
        for prog in gridPrograms {
            guard let pid = prog.programID,
                  let start = prog.startTime?.toDate(),
                  let end = prog.endTime?.toDate(),
                  start <= now, end > now else { continue }
            let key = (prog.tvgID ?? "").lowercased()
            guard !key.isEmpty else { continue }
            // v1.7.3 (Issue #20): a single program can match multiple
            // channels sharing the tvg-id; fan the categories out so
            // all of them get the same currently-airing category tint.
            let cids: [String]
            if let arr = tvgIDToChannelIDs[key], !arr.isEmpty {
                cids = arr
            } else if let cid = uuidToChannelID[key] {
                cids = [cid]
            } else {
                continue
            }
            for cid in cids {
                if currentByChannelID[cid] == nil {
                    currentByChannelID[cid] = pid
                    programIDByChannelID[cid] = pid
                }
            }
        }
        guard !currentByChannelID.isEmpty else {
            // v1.7.x diagnostic: surface why enrichment skipped so a
            // user with empty pills can capture the exact condition.
            // Three failure modes worth distinguishing:
            //   • gridPrograms empty (grid endpoint returned nothing)
            //   • gridPrograms had entries but none had a non-nil
            //     programID (Dummy EPG / string-id rows only)
            //   • programIDs were present but none mapped to a channel
            //     via tvgID/uuid lookup (mapping miss)
            debugLog("📺 enrich SKIP: gridPrograms=\(gridPrograms.count) tvgMap=\(tvgIDToChannelIDs.count) uuidMap=\(uuidToChannelID.count); no currently-airing program matched all guards")
            return
        }
        debugLog("📺 Dispatcharr category enrichment: \(currentByChannelID.count) currently-airing programs; programs search (per-program fallback)")
        let cats = await api.enrichCategories(programIDs: Array(currentByChannelID.values))
        var byChannel: [String: String] = [:]
        var repeatChannels: Set<String> = []
        for (cid, pid) in currentByChannelID {
            guard let entry = cats[pid] else { continue }
            if let c = entry.categories { byChannel[cid] = c }
            if entry.isRepeat { repeatChannels.insert(cid) }
        }
        debugLog("📺 Dispatcharr category enrichment: \(byChannel.count)/\(currentByChannelID.count) channels got categories, \(repeatChannels.count) reruns")
        // v1.7.x diagnostic: print a sample of what came back. If this
        // line says `sample=` with an empty suffix or `nil`, Dispatcharr
        // is returning empty categories arrays, the data simply isn't
        // there (XMLTV source dropped it, Dummy EPG, etc.).
        let sample = byChannel.first.map { "\($0.key.prefix(16))→\($0.value)" } ?? "<none>"
        debugLog("📺 enrich sample: \(sample)")

        // Write categories to the matching airing GuideProgram in
        // `programs[cid]` so Guide-grid cells tint. Single
        // @Published mutation at end (COW snapshot + reassign) keeps
        // SwiftUI invalidations to one even with many channels.
        //
        // v1.7.x: also propagate the now-airing category to every
        // future program of the same channel whose title matches.
        // Mirrors the title-matched heuristic Phase 3 already
        // applies to `EPGCache` entries (HomeView.loadAllEPG): a
        // recurring show like SportsCenter on ESPN HD or Fox 8
        // News on FOX 8 keeps its tint on the 1 AM / 6 AM / etc.
        // re-airings, while one-off programs (NHL Hockey, Big
        // Bang Theory) stay neutral until we have their own
        // category. Without this, PR #13's pull-to-refresh path
        // (which routes through fetchUpcoming → fetchDispatcharr
        // → enrichDispatcharrCategories) populates
        // `GuideStore.programs` for the Live-TV List expanded
        // panel; and since `futurePrograms` prefers
        // `guideStore.programs[item.id]` over EPGCache, the
        // expanded rows lost the title-matched tints my Phase 3
        // had applied to EPGCache. Replicating the same propagation
        // here keeps both data sources visually identical.
        var updated = self.programs
        /// 2026-09-12: a warm relaunch re-applies categories that are already
        /// on every programme, and the publish alone cost a 704 ms run loop
        /// turn plus a 17222-entry memo rebuild. Nothing is published unless a
        /// value actually changes.
        var didChange = false
        // Rerun flag applies even to channels that got no categories back, so
        // walk the union of both result sets (mikec79: REPEAT on the guide).
        for cid in Set(byChannel.keys).union(repeatChannels) {
            let cats = byChannel[cid]
            guard var progs = updated[cid] else { continue }
            guard let idx = progs.firstIndex(where: { $0.start <= now && $0.end > now }) else { continue }
            // GuideProgram.category is `let` (struct value). Build a
            // fresh one with the same fields plus the enriched
            // category and swap it in.
            let old = progs[idx]
            let nowTitle = old.title
            if let cats, !nowTitle.isEmpty {
                if enrichedCategoriesServerID != serverID {
                    enrichedCategories = [:]
                    enrichedCategoriesServerID = serverID
                }
                enrichedCategories[cid, default: [:]][nowTitle] = cats
            }
            progs[idx] = GuideProgram(channelID: old.channelID,
                                       title: old.title,
                                       description: old.description,
                                       start: old.start,
                                       end: old.end,
                                       category: cats ?? old.category,
                                       programID: old.programID,
                                       subTitle: old.subTitle, season: old.season,
                                       episode: old.episode, isNew: old.isNew,
                                       isLiveBroadcast: old.isLiveBroadcast,
                                       isPremiere: old.isPremiere, isFinale: old.isFinale,
                                       isRepeat: old.isRepeat || repeatChannels.contains(cid))
            if progs[idx].category != old.category || progs[idx].isRepeat != old.isRepeat {
                didChange = true
            }

            // Title-matched propagation across the rest of the
            // channel's programs. Skip the now-airing index (just
            // updated above) and any program that already carries
            // a non-empty category (idempotent on warm relaunch +
            // respects categories from XMLTV-merge if that ran
            // first).
            if !nowTitle.isEmpty, let cats {
                for j in progs.indices where j != idx {
                    let p = progs[j]
                    guard p.title == nowTitle, p.category.isEmpty else { continue }
                    didChange = true
                    progs[j] = GuideProgram(channelID: p.channelID,
                                             title: p.title,
                                             description: p.description,
                                             start: p.start,
                                             end: p.end,
                                             category: cats,
                                             programID: p.programID,
                                             subTitle: p.subTitle, season: p.season,
                                             episode: p.episode, isNew: p.isNew,
                                             isLiveBroadcast: p.isLiveBroadcast,
                                             isPremiere: p.isPremiere, isFinale: p.isFinale,
                                             isRepeat: p.isRepeat, posterURL: p.posterURL)
                }
            }

            updated[cid] = progs
        }
        guard didChange else {
            debugLog("📺 category-apply: nothing changed, no publish")
            // The channel-card stripe is cheap and idempotent; still applied.
            ChannelStore.shared.applyXMLTVCategories(byChannel, serverID: serverID)
            return
        }
        guard commitPrograms(updated, for: serverID, source: "category-apply") else { return }

        // Apply to Live-TV channel-card stripe.
        ChannelStore.shared.applyXMLTVCategories(byChannel, serverID: serverID)
    }

    // MARK: - M3U + XMLTV
    private func fetchXMLTV(server: ServerConnection, channels: [ChannelDisplayItem],
                             windowStart: Date, windowEnd: Date,
                             replaceExisting: Bool = false) async -> Bool {
        let epgURLStr = server.effectiveEPGURL
        guard !epgURLStr.isEmpty, let epgURL = URL(string: epgURLStr) else { return false }
        return await fetchXMLTVFromURL(
            url: epgURL,
            channels: channels,
            windowStart: windowStart,
            windowEnd: windowEnd,
            categoryServerID: server.id.uuidString,
            replaceExisting: replaceExisting
        )
    }

    /// Core XMLTV fetch/parse path. Accepts a pre-resolved URL so callers
    /// that source their XMLTV feed from somewhere other than
    /// `server.effectiveEPGURL` (e.g. the per-server Dispatcharr XMLTV
    /// override) can reuse the exact same parsing + matching logic.
    ///
    /// Matching strategy: the XMLTV spec says `<programme channel="...">`
    /// must match a `<channel id="...">` earlier in the document, but
    /// the spec is silent on what that id looks like. In the wild we
    /// see three patterns:
    ///   • tvg_id (e.g. "espn.us"), what most pure-XMLTV sources use
    ///   • channel number (e.g. "5"), what Dispatcharr's `/output/epg`
    ///     uses by default when the `tvg_id_source` query param isn't set
    ///   • Dispatcharr channel UUID, used for synthetic "Dummy EPG"
    ///     entries on channels that have no upstream XMLTV mapping
    ///
    /// We build maps for all three (case-insensitive) and try them in
    /// order: tvg_id → number → UUID. A programme matches the first
    /// map that contains its `channel=...` value. This mirrors the
    /// logic in the JSON-API Dispatcharr fetch path above and makes
    /// us resilient to whichever identifier shape the XMLTV source
    /// happened to use.
    /// Internal (no `private`) so `ChannelStore.loadAllEPG` can call
    /// the same path from the non-Guide-view code flow (iPhone never
    /// mounts EPGGuideView, but it still needs XMLTV data for the
    /// Live-TV list tint + per-program expanded-schedule colors).
    /// Both call sites end up populating `programs` + seeding
    /// `EPGCache` via `seedEPGCache`, so Guide view and List view
    /// read from one unified dataset.
    /// Returns `true` when the XMLTV fetch produced parsed programs
    /// (which were merged into `GuideStore.programs`). Returns
    /// `false` when the fetch failed (network error, HTTP 4xx/5xx,
    /// parse error). Callers can use the result to fall through to
    /// a backstop. See `fetchDispatcharr` for the Dispatcharr 403
    /// path (LAN-only `/output/epg` policy on WAN deployments,
    /// v1.6.22 fix).
    @discardableResult
    func fetchXMLTVFromURL(url: URL, channels: [ChannelDisplayItem],
                                    windowStart: Date, windowEnd: Date,
                                    headers: [String: String] = [:],
                                    extraTVGIDs: [String: [String]] = [:],
                                    categoryServerID: String,
                                    replaceExisting: Bool = false) async -> Bool {
        debugLog("[MEM] fetchXMLTVFromURL begin rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        let inFlightKey = InFlightXMLTVKey(
            url: url,
            categoryServerID: categoryServerID,
            replaceExisting: replaceExisting
        )
        // In-flight coalescing, see `inFlightXMLTVTask` doc. On
        // cold install two call sites hit this method with the
        // same URL back-to-back; without dedupe we pay the XMLTV
        // download + parse twice (~3 min each on the 98k-program
        // torture playlist).
        if let inFlight = inFlightXMLTVTask, inFlight.key == inFlightKey {
            debugLog("📺 GuideStore.fetchXMLTVFromURL: joining in-flight parse (url=\(url.host ?? "?"))")
            return await inFlight.task.value
        }

        // Recently-completed reuse, see `lastCompletedXMLTVPass`. Catches the
        // sequential duplicates that in-flight coalescing structurally cannot.
        let requestedKeys = Self.channelMatchKeys(channels)
        if let done = lastCompletedXMLTVPass,
           done.key == inFlightKey,
           Date().timeIntervalSince(done.at) < Self.xmltvReuseWindow,
           windowStart >= done.windowStart - Self.xmltvReuseWindow,
           windowEnd <= done.windowEnd + Self.xmltvReuseWindow,
           requestedKeys.isSubset(of: done.channelKeys) {
            let age = Int(Date().timeIntervalSince(done.at))
            debugLog("📺 GuideStore.fetchXMLTVFromURL: reusing the bulk guide fetched \(age)s ago from \(url.host ?? "?"), these \(channels.count) channels were already merged from it, skipping the re-download")
            return true
        }

        // Wrap the fetch+parse+merge body in a Task so a concurrent
        // caller with the same URL can join via `inFlightXMLTVTask`.
        // Inherits @MainActor from the enclosing GuideStore, which
        // matters for the `beginBatch`/`endBatch` + `mergeProgram`
        // calls that follow.
        let fetchTask = Task<Bool, Never> { [self] in
            return await performXMLTVFetch(url: url, channels: channels,
                                           windowStart: windowStart, windowEnd: windowEnd,
                                           headers: headers,
                                           extraTVGIDs: extraTVGIDs,
                                           categoryServerID: categoryServerID,
                                           replaceExisting: replaceExisting)
        }
        inFlightXMLTVTask = (key: inFlightKey, task: fetchTask)
        let success = await fetchTask.value
        // Only clear if we're still the registered in-flight task
        // for this full request shape. A different XMLTV request
        // starting later would have overwritten the entry; don't
        // stomp it.
        if inFlightXMLTVTask?.key == inFlightKey {
            inFlightXMLTVTask = nil
        }
        // Record the pass so a later caller asking for the same feed and a
        // subset of these channels can be served without touching the network.
        // Successes only: a failed pass merged nothing, so there is nothing to
        // reuse and the next caller should get a real attempt.
        //
        // The display check closes a phantom-success hole: when the user
        // switches playlists mid-parse, performXMLTVFetch's merge is DISCARDED
        // by commitPrograms but it still returns true (deliberately, so the
        // caller does not run its per-channel backstop for a playlist nobody
        // is looking at). beginDisplaying cleared this latch, but that ran
        // BEFORE this line, so recording on `success` alone would re-create a
        // pass whose data was never kept. Switching back within the reuse
        // window would then skip a real fetch. Only a merge that landed on the
        // currently-displayed playlist is reusable.
        if success, displayedServerID == nil || displayedServerID == inFlightKey.categoryServerID {
            lastCompletedXMLTVPass = CompletedXMLTVPass(
                key: inFlightKey,
                channelKeys: requestedKeys,
                windowStart: windowStart,
                windowEnd: windowEnd,
                at: Date()
            )
        }
        return success
    }

    /// Body of `fetchXMLTVFromURL`, split out so the outer function
    /// can wrap it in an in-flight-coalescing `Task`. See
    /// `inFlightXMLTVTask` for the rationale.
    ///
    /// The merge loop runs on a detached task. On the torture
    /// playlist a full XMLTV parse yields ~98k programs, each
    /// triggering an O(m) duplicate scan over the target channel's
    /// current list (m ≈ 45 programs/channel). That's ~4–5 million
    /// comparison ops plus 98k `list.sort` calls, a 5+ second
    /// main-thread freeze at the end of cold-install setup
    /// (observed as `MAIN THREAD FROZEN >5s!` in the watchdog logs
    /// right before the initial-sync cover dismissed).
    ///
    /// Off-main, the merge becomes invisible to the user. The
    /// `@Published programs` property fires exactly once, the
    /// single `programs = result.dict` assignment after the
    /// detached task returns, so SwiftUI invalidations land the
    /// same way they did with the old `beginBatch`/`endBatch`
    /// pattern, just without blocking the main thread in between.
    ///
    /// Trade-off / race: between snapshot time and re-assignment,
    /// a concurrent caller (practically: `seedFromChannels` firing
    /// from `EPGGuideView.task` right after channels publish) may
    /// write stub entries into `programs`. Those stubs get
    /// overwritten when we assign. In practice with a comprehensive
    /// Dispatcharr XMLTV feed the stubs cover the same channels
    /// the XMLTV feed does, so the overwrite is a no-op. Channels
    /// with partial XMLTV coverage lose their stub until the next
    /// per-cell prefetch lands, acceptable given the alternative
    /// is a multi-second frozen UI.
    /// Returns `true` when the fetch+parse+merge completed and at
    /// least some programs landed in `programs`. Returns `false` on
    /// network/HTTP/parse failure, OR when the feed parsed but matched
    /// zero of these channels, so callers can fall through to a
    /// non-XMLTV backstop. The Dispatcharr-specific 403 case
    /// (LAN-only `/output/epg` policy) is the v1.6.22 reason this
    /// signal exists; Dispatcharr also publishes its programs via
    /// `/api/epg/grid/` (no categories), and `EPGGuideView.fetchDispatcharr`
    /// uses the false return to fall through to that endpoint
    /// instead of leaving the Guide grid empty.
    private func performXMLTVFetch(url: URL, channels: [ChannelDisplayItem],
                                   windowStart: Date, windowEnd: Date,
                                   headers: [String: String],
                                   extraTVGIDs: [String: [String]] = [:],
                                   categoryServerID: String,
                                   replaceExisting: Bool) async -> Bool {
        // v1.6.22: log the actual error instead of swallowing it via
        // `try?`. The previous "XMLTV fetch/parse failed for <host>"
        // line told us nothing about WHY (auth? timeout? parse error?),
        // which made Freyguy1975's 403-on-/output/epg invisible until
        // we curl-probed the endpoint manually. Surface status + error
        // so the next case is diagnosable from the log alone.
        // v1.7.3: build the channel allowlist for filter-during-parse.
        // Covers every key the merge loop below can match on (tvg-id,
        // channel number, Dispatcharr UUID), lowercased to match the
        // parser's case-folded comparison. Only the gzip path inside
        // `fetchAndParse` consults this; uncompressed XMLTV parses
        // whole (small enough) and ignores it. Empty set passes nil
        // so a misconfigured channel list never filters everything out.
        var knownChannelKeys = Self.channelMatchKeys(channels)
        // Catch-up depth: bridged `epg_data_id -> EPGData.tvg_id` keys from
        // the caller (layerDispatcharrUpstreamSources). Upstream feeds key
        // programmes by exactly these ids, which routinely differ from a
        // channel's own tvg_id. Already lowercased by the builder.
        for key in extraTVGIDs.keys { knownChannelKeys.insert(key) }
        let parsed: [ParsedEPGProgram]
        do {
            parsed = try await XMLTVParser.fetchAndParse(
                url: url,
                headers: headers,
                knownChannelIDs: knownChannelKeys.isEmpty ? nil : knownChannelKeys
            )
            debugLog("📺 XMLTV fetched OK from \(url.host ?? "?") (headers=\(headers.count), \(parsed.count) programs parsed) rss=\(ProcessMetrics.residentSetSizeBytes() / 1_048_576) MB")
        } catch let APIError.serverError(code) {
            // v1.6.22: spell out the most common WAN-deployment
            // root cause when we hit 403. Dispatcharr 0.23.0+
            // defaults `/output/epg` to LAN-only. Every Cloudflare
            // tunnel / Synology QuickConnect / public hostname user
            // hits this.
            if code == 403 {
                // Definitive refusal: remember it so this session stops asking.
                // Measured 155 repeats in a single session before this latch.
                Self.xmltvRefused.insert(categoryServerID)
                // Only name the Dispatcharr policy when this actually IS a
                // Dispatcharr server. On a plain Xtream panel the same 403
                // means something completely different (commonly the provider
                // rate-limiting or banning the client's IP), and confidently
                // pointing at a Dispatcharr setting the user does not have
                // sent this investigation down the wrong path on 2026-08-11.
                // Dispatcharr requests carry auth headers (API key / bearer);
                // a plain Xtream panel is fetched with none, which is exactly
                // what the crx.watch log showed (`headers=0`) while this text
                // confidently blamed a Dispatcharr setting the user does not have.
                if !headers.isEmpty {
                    debugLog("📺 XMLTV fetch failed for \(url.host ?? "?"): HTTP 403 (headers=\(headers.count)). Likely Dispatcharr's M3U/EPG Network Access policy blocking non-LAN clients (default since Dispatcharr 0.23.0). Fix in Dispatcharr → Settings → Network Access → 'M3U / EPG Endpoints': add 0.0.0.0/0,::/0 or the client's public IP.")
                } else {
                    debugLog("📺 XMLTV fetch failed for \(url.host ?? "?"): HTTP 403 (headers=\(headers.count)). The provider refused the bulk guide for this client. Common causes: the plan does not include xmltv.php, or the provider is rate-limiting or has banned this IP. Not retried this session.")
                }
            } else {
                debugLog("📺 XMLTV fetch failed for \(url.host ?? "?"): HTTP \(code) (headers=\(headers.count))")
            }
            return false
        } catch {
            debugLog("📺 XMLTV fetch failed for \(url.host ?? "?"): \(error.localizedDescription) (headers=\(headers.count))")
            return false
        }

        // Build channel-lookup dictionaries on the MainActor. All
        // three are small (one entry per channel) and cheap.
        //
        // v1.7.3 (Issue #20, jdfrey1 2026-05-16): `tvgIDToChannelIDs`
        // value is `[String]` rather than `String` so a tvg-id shared
        // by multiple channels routes the matched programs to every
        // channel that shares the tvg-id, not just the first iterated.
        var tvgIDToChannelIDsBuild: [String: [String]] = [:]
        for ch in channels {
            guard let tvg = ch.tvgID, !tvg.isEmpty else { continue }
            let key = tvg.lowercased()
            if tvgIDToChannelIDsBuild[key]?.contains(ch.id) != true {
                tvgIDToChannelIDsBuild[key, default: []].append(ch.id)
            }
        }
        // Catch-up depth: merge the caller's bridged EPGData tvg_id keys so
        // upstream-source programmes route to channels whose own tvg_id
        // differs from the EPGData row they map to (about 25% of channels
        // on a real Dispatcharr instance; see fetchDispatcharr's bridge).
        for (key, ids) in extraTVGIDs {
            for id in ids where tvgIDToChannelIDsBuild[key]?.contains(id) != true {
                tvgIDToChannelIDsBuild[key, default: []].append(id)
            }
        }
        let tvgIDToChannelIDs = tvgIDToChannelIDsBuild
        let numberToChannelID: [String: String] = Dictionary(
            channels.map { ($0.number, $0.id) },
            uniquingKeysWith: { first, _ in first }
        )
        let uuidToChannelID: [String: String] = Dictionary(
            channels.compactMap { ch in
                guard let uuid = ch.uuid, !uuid.isEmpty else { return nil }
                return (uuid.lowercased(), ch.id)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let hostLabel = url.host ?? "?"
        // Snapshot the current programs dict. Swift dict COW, this
        // is an O(1) reference bump, not a full copy. The detached
        // task below mutates its own local copy; the first write
        // triggers the deep copy, off-main. `self.programs` itself
        // stays untouched until the final assignment.
        let snapshot = replaceExisting
            ? replacingWindowBase(for: channels, windowStart: windowStart, windowEnd: windowEnd)
            : programs

        // Run the 98k-iteration merge off the MainActor.
        let result = await Task.detached(priority: .userInitiated) { () -> XMLTVMergeResult in
            var dict = snapshot
            var matched = 0
            var missed = 0
            // Collect currently-airing categories keyed by channel
            // id so we can push them back to ChannelStore after the
            // loop, that makes the Live TV list view's "Tint
            // Channel Cards" stripe work off the same XMLTV source
            // as the guide itself.
            let now = Date()
            var currentCategoriesByChannelID: [String: String] = [:]
            // Track which channels received at least one insert so
            // we only sort their lists at the end (avoids 98k
            // redundant sort calls on channels whose lists never
            // grew beyond what was in the snapshot).
            var touchedChannelIDs = Set<String>()

            // Same in-memory history cap as loadFromCache for huge playlists.
            let mergeStart = channels.count > GuideStore.largePlaylistChannels
                ? max(windowStart, Date().addingTimeInterval(-GuideStore.largePlaylistHistorySecs))
                : windowStart
            for prog in parsed {
                guard prog.endTime > mergeStart && prog.startTime < windowEnd else { continue }
                let key = prog.channelID.lowercased()
                // v1.7.3 (Issue #20): tvg-id may match multiple
                // channels (shared-EPG case). `numberToChannelID`
                // and `uuidToChannelID` stay single-channel because
                // their keys are unique by construction.
                let cids: [String]
                if let arr = tvgIDToChannelIDs[key], !arr.isEmpty {
                    cids = arr
                } else if let cid = numberToChannelID[prog.channelID] {
                    cids = [cid]
                } else if let cid = uuidToChannelID[key] {
                    cids = [cid]
                } else {
                    missed += 1
                    continue
                }
                matched += 1
                // deferSort: true, a 98k-iteration loop over ~2,100
                // channels means each channel gets ~46 inserts on
                // average; sorting per insert is 46× more work than
                // sorting each list once at the end.
                for cid in cids {
                    let gp = GuideProgram(channelID: cid, title: prog.title,
                                          description: prog.description,
                                          start: prog.startTime, end: prog.endTime,
                                          category: prog.category, programID: nil,
                                          subTitle: prog.subTitle, season: prog.season,
                                          episode: prog.episode, isNew: prog.isNew,
                                          isLiveBroadcast: prog.isLiveBroadcast,
                                          isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                          isRepeat: prog.isRepeat)
                    GuideStore.mergeProgramInto(&dict, program: gp, for: cid, deferSort: true)
                    touchedChannelIDs.insert(cid)
                    // Track currently-airing program category.
                    if !prog.category.isEmpty, prog.startTime <= now, prog.endTime > now {
                        currentCategoriesByChannelID[cid] = prog.category
                    }
                }
            }
            // Sort the lists we actually modified.
            for cid in touchedChannelIDs {
                dict[cid]?.sort { $0.start < $1.start }
            }
            return XMLTVMergeResult(
                dict: dict,
                matched: matched,
                missed: missed,
                currentCategoriesByChannelID: currentCategoriesByChannelID
            )
        }.value

        // Single @Published write on MainActor. SwiftUI sees one
        // invalidation instead of 98k (which is what the old
        // beginBatch/endBatch pair was also designed to do, but
        // that version still ran the merge loop on main).
        // Check the match count BEFORE committing. The dict handed to the merge
        // has the fetch window pre-stripped when replaceExisting is set, so
        // committing a zero-match parse installs that hole over a good guide.
        // The contract below already treats zero matches as "did not land"; it
        // just used to say so 22 lines too late to protect anything.
        guard result.matched > 0 else {
            debugLog("📺 XMLTV \(hostLabel): 0 programs matched, guide left untouched, caller falls through to its backstop")
            return false
        }
        guard commitPrograms(result.dict, for: categoryServerID, source: "xmltv-merge") else {
            // Stale writer: the user switched playlists during this parse.
            // Return true so the caller does NOT fall through to its
            // per-channel backstop for a playlist nobody is looking at.
            // (The persistent save happens in the caller via saveToCache,
            // which snapshots the displayed dict -- correctly the OTHER
            // playlist's by now -- so nothing stale is persisted either.)
            return true
        }
        debugLog("📺 XMLTV \(hostLabel): \(result.matched) programs matched, \(result.missed) skipped (no channel)")
        // Back-fill ChannelStore so Tint Channel Cards reflects
        // the XMLTV categories on every channel row.
        ChannelStore.shared.applyXMLTVCategories(result.currentCategoriesByChannelID, serverID: categoryServerID)
        // Honor the documented contract: "landed" means programmes actually
        // matched channels, not merely that the HTTP fetch + parse succeeded. A
        // reachable feed that matches zero of these channels (an XC provider
        // whose channels carry no epg_channel_id, or an empty <tv/>) must read
        // as false so the caller falls through to its backstop (XC
        // get_short_epg, Dispatcharr /api/epg/grid/). Returning true
        // unconditionally silently stranded those channels with no guide at all
        // (issue #49's own "no channel carries an epg_channel_id" fallback case
        // never fired, because a 0-match parse still reported success).
        return result.matched > 0
    }

    // MARK: - Rolling Prefetch
    /// Tracks channels that have either populated data (via the bulk
    /// fetch) or returned from a per-channel fetch. Reset by
    /// `resetPrefetchCache()` after bulk refresh / pull-to-refresh so
    /// the set doesn't poison subsequent scroll cycles (GH #3:
    /// "scroll past and back = empty", the set persisted forever
    /// even when the per-channel fetch had returned zero programs,
    /// so the user could never recover without switching views).
    private var fetchedChannelIDs: Set<String> = []

    /// Tail of the serial prefetch chain. Each new prefetch awaits
    /// the previous one before issuing its own network call, which
    /// caps in-flight per-cell fetches at one. Needed because cells
    /// fire `.onAppear` in bursts on Guide open (3-8 at once on tvOS,
    /// more on iOS), and without this gate every burst turned into
    /// that many concurrent `/api/epg/programs/?tvg_id=...` requests
    /// enough to pin every uwsgi worker on large Dispatcharr
    /// instances and freeze the whole container.
    private var lastPrefetchTask: Task<Void, Never>?

    /// Debounced, per-channel prefetch entry. Each call to
    /// `prefetchIfNeeded` cancels any prior in-flight entry for the
    /// same channel id, then schedules a 250ms-delayed task. A cell
    /// that appears and disappears faster than the debounce never
    /// issues a network request; only rows that stay visible long
    /// enough to actually be read enter the serial chain above.
    ///
    /// The per-entry `id` is a submission token used by the task's
    /// own cleanup block to distinguish "I'm still the current task
    /// for this channel" from "a newer prefetchIfNeeded replaced me
    /// while I was running". Without this identity guard the task
    /// would remove whatever entry happened to be under the key,
    /// including a newer submission's entry, which would then
    /// leak (no way to cancel it on disappear) and could run
    /// concurrently with a subsequent submission, defeating the
    /// serialization goal.
    private struct PendingPrefetch {
        let id: UUID
        let task: Task<Void, Never>
    }
    private var pendingPrefetchTasks: [String: PendingPrefetch] = [:]

    /// Circuit breaker state. On servers that genuinely can't answer
    /// per-cell `/api/epg/programs/` requests (overloaded large
    /// Dispatcharr instance, upstream EPG provider flaking, etc.),
    /// the prior behaviour was to fire a 5s-timeout request for every
    /// visible cell, uselessly burning the server's uwsgi workers
    /// AND our radio for hundreds of guaranteed-to-fail requests.
    /// Once three per-cell fetches in a row time out we trip the
    /// breaker and stop firing until `resetPrefetchCache()` clears
    /// it (pull-to-refresh / bulk re-fetch).
    private var consecutivePrefetchTimeouts: Int = 0
    private var prefetchCircuitBreakerTripped: Bool = false
    /// Timestamp of the most recent breaker trip. `resetPrefetchCache`
    /// consults this to apply a cooldown, if the breaker tripped
    /// recently (within `prefetchBreakerCooldown`), a view-reappear-
    /// triggered reset keeps the breaker tripped instead of giving
    /// the server another round of 3 timeouts. Only a "long enough"
    /// reset (after the cooldown OR explicit user refresh) lets the
    /// breaker clear.
    private var prefetchBreakerTrippedAt: Date? = nil
    private let prefetchBreakerCooldown: TimeInterval = 30

    /// Called by the outer Guide task after a bulk re-fetch or a
    /// pull-to-refresh so that subsequent per-cell `.onAppear`
    /// handlers are free to re-check. Without this, channels that
    /// were fetched during the previous session's scroll remain
    /// flagged and the per-channel prefetch never retries, even
    /// when the bulk fetch has since populated data.
    func resetPrefetchCache() {
        fetchedChannelIDs.removeAll(keepingCapacity: true)
        // Also drop any pending debounce tasks, they're about to
        // fire against stale state. Active in-flight fetches stay
        // and finish naturally; the serial chain just drains.
        for entry in pendingPrefetchTasks.values { entry.task.cancel() }
        pendingPrefetchTasks.removeAll(keepingCapacity: true)
        // Breaker reset is gated on a cooldown. This function fires
        // on every `.task(id: channels.count)` activation, which
        // includes view re-appear after backing out of playback, not
        // just genuine pull-to-refresh. Without the cooldown, we'd
        // un-trip the breaker every time the user stops a stream
        // and then immediately fire three fresh timeouts against
        // the still-unresponsive server. Skipping the breaker clear
        // inside the cooldown window keeps the app quiet until the
        // server has had time to recover (or the user waits long
        // enough that the server probably has).
        if let trippedAt = prefetchBreakerTrippedAt,
           Date().timeIntervalSince(trippedAt) < prefetchBreakerCooldown {
            return
        }
        consecutivePrefetchTimeouts = 0
        prefetchCircuitBreakerTripped = false
        prefetchBreakerTrippedAt = nil
    }

    /// Timeout detector shared with the fetch task. Matches
    /// `VODStore.isTimeoutError`, kept locally so we don't
    /// introduce a new cross-file shared helper just yet. Marked
    /// `nonisolated` so it can be called from inside `withTaskGroup`
    /// closures (which run off the MainActor).
    nonisolated fileprivate static func isTimeoutError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
            return true
        }
        if let urlError = error as? URLError, urlError.code == .timedOut {
            return true
        }
        return nsError.localizedDescription.lowercased().contains("timed out")
    }

    /// Cancel the pending (debounced, not-yet-fired) prefetch for a
    /// channel. Called from the cell's `.onDisappear` so a row that
    /// scrolls off-screen before its 250ms timer elapses doesn't
    /// waste a server request. In-flight fetches (past the debounce)
    /// are allowed to finish, their data is still useful when the
    /// user scrolls back.
    func cancelPrefetch(channelID: String) {
        pendingPrefetchTasks[channelID]?.task.cancel()
        pendingPrefetchTasks.removeValue(forKey: channelID)
    }

    /// Called when a guide row appears on screen. Fetches EPG for
    /// this channel if not already loaded AND the bulk fetch didn't
    /// already populate its future programs.
    func prefetchIfNeeded(channel: ChannelDisplayItem, servers: [ServerConnection]) {
        guard !fetchedChannelIDs.contains(channel.id) else { return }
        // Circuit breaker, don't fire more per-cell requests once
        // we've seen three consecutive timeouts. The serial chain
        // would otherwise keep working its way through the entire
        // visible channel list, each cell taking 5s to fail.
        guard !prefetchCircuitBreakerTripped else { return }
        // v1.6.22: don't fire per-cell prefetch while a bulk
        // `fetchUpcoming` is in flight. On large Dispatcharr
        // instances (jesmannstl: 2,186 channels, ~19,500 EPGData
        // rows) the bulk grid fetch can take 90+ seconds, and
        // racing 20 visible-cell requests against it on the same
        // worker pool drowns the upstream uWSGI workers; the
        // grid response gets truncated mid-stream, returning
        // NSURLError -1017 "cannot parse response", and per-cell
        // requests time out at 5s each, tripping the circuit
        // breaker. Deferring per-cell prefetch until the bulk
        // path completes lets the server breathe. After the bulk
        // finishes successfully, cells already have data; if the
        // bulk fails, the user can pull-to-refresh to retry.
        guard !isLoading else { return }

        // Skip the per-channel network fetch when we already have
        // upcoming program data for this channel from the bulk
        // fetch. Dispatcharr's `fetchDispatcharr` populates this
        // map for every tvg_id-matched channel in a single XMLTV
        // request, and Xtream's `fetchXtream` does the same via
        // its first batched pass. Without this gate, every guide
        // row's `.onAppear` would fire a redundant per-channel
        // request on top of the bulk response.
        let futureThreshold = Date().addingTimeInterval(30 * 60) // 30 min
        let hasUpcoming = (programs[channel.id] ?? []).contains { $0.end > futureThreshold }
        if hasUpcoming {
            // Cache hit, bulk fetch covered us. Mark as fetched
            // because no per-channel work is needed.
            fetchedChannelIDs.insert(channel.id)
            return
        }

        guard let server = servers.first(where: { $0.isActive }) ?? servers.first else { return }
        let now = Date()
        let windowStart = now.addingTimeInterval(-3600)
        // Respect the playlist's Guide Days setting (Edit Playlist >
        // Guide Days, 1...14 or All Available, default 7). Previously 3
        // hours, which meant per-cell fetches only ever retrieved 3
        // hours and the guide appeared sparse past that (GH #3 symptom
        // "Not respecting the Time from Settings").
        let effectiveWindowHours = GuideStore.activeForwardDays() * 24
        let windowEnd = now.addingTimeInterval(Double(effectiveWindowHours) * 3600)

        // Capture server properties before entering sendable closure
        let serverType = server.type
        let baseURL = server.effectiveBaseURL
        let apiKey = server.effectiveApiKey
        // v1.7.x: capture identity + saved-username for silent
        // api_key re-bootstrap on 401.
        let dispatcharrServerID = server.id
        let dispatcharrSavedUsername: String? =
            server.dispatcharrCredentialType == .usernamePassword ? server.username : nil
        // v1.6.20: per-server auth shape capture for the off-main API client.
        let authMode = server.dispatcharrHeaderMode
        let userAgent = server.effectiveUserAgent
        let username = server.username
        let password = server.effectivePassword
        let channelID = channel.id
        let tvgID = channel.tvgID
        // Which playlist this prefetch belongs to, checked again at merge
        // time. The task can outlive a playlist switch (beginDisplaying now
        // also cancels these, but a task already past its cancellation checks
        // still completes), and `mergeProgram` writes straight into `programs`
        // where bare stream_id keys collide across playlists, the exact
        // contamination the display-ownership gate exists to stop.
        let prefetchServerKey = server.id.uuidString

        // Cancel any previous debounced task for this same channel
        // so a quickly-repeating `.onAppear` (e.g. SwiftUI diffing a
        // reused cell) restarts the 250ms timer instead of piling
        // two tasks into the serial chain.
        pendingPrefetchTasks[channelID]?.task.cancel()

        // Tail of the serial chain as of this call. We capture it
        // here so each new prefetch awaits the previous one's
        // completion before issuing its own network request,
        // effectively max-concurrency=1 across all prefetches.
        let previousTail = lastPrefetchTask

        // Submission token for this specific prefetch. Used by the
        // cleanup block at the end of the Task to verify we're still
        // the entry under `pendingPrefetchTasks[channelID]` before
        // removing it, a newer prefetchIfNeeded for the same
        // channel could have replaced us while our fetch was running.
        let submissionID = UUID()

        let task = Task { [weak self] in
            // Debounce: drop the request if the cell scrolls off
            // screen (triggering `cancelPrefetch`) before this
            // timer elapses. 250ms is enough to filter out cells
            // that flicker in/out during fast scroll, but short
            // enough that users who stop scrolling don't perceive
            // a stall before "now airing" text starts appearing.
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }

            // Serial gate. Waiting on `previousTail.value` chains
            // this fetch behind every earlier-submitted prefetch.
            // If the tail was cancelled, its `value` resolves
            // immediately, we don't care about its result here,
            // just the ordering barrier.
            await previousTail?.value
            if Task.isCancelled { return }

            // Fetch programs with a 15-second timeout (race against
            // a sleep task). Task-group result is now a tuple
            // (programs, didTimeout) so the circuit breaker below can
            // distinguish "server answered empty" from "server didn't
            // answer", we only count the latter against the breaker.
            let fetchResult: ([GuideProgram], Bool) = await withTaskGroup(of: ([GuideProgram], Bool).self) { group in
                group.addTask {
                    switch serverType {
                    case .dispatcharrAPI:
                        let api = DispatcharrAPI(baseURL: baseURL, auth: .apiKey(apiKey),
                                                 userAgent: userAgent, authMode: authMode,
                                                 serverID: dispatcharrServerID,
                                                 savedUsername: dispatcharrSavedUsername)
                        let hasTvgID = tvgID != nil && !tvgID!.isEmpty
                        let chID = Int(channelID)
                        guard hasTvgID || chID != nil else { return ([], false) }
                        do {
                            let upcoming = try await api.getUpcomingPrograms(
                                tvgIDs: hasTvgID ? [tvgID!] : nil,
                                channelIDs: hasTvgID ? nil : (chID.map { [$0] })
                            )
                            let programs: [GuideProgram] = upcoming.compactMap { prog in
                                guard let start = prog.startTime?.toDate(),
                                      let end = prog.endTime?.toDate(),
                                      end > windowStart && start < windowEnd else { return nil }
                                let desc = prog.description.isEmpty ? prog.subTitle : prog.description
                                return GuideProgram(channelID: channelID, title: prog.title,
                                                    description: desc, start: start, end: end,
                                                    category: "", programID: prog.programID,
                                                    subTitle: prog.subTitle.isEmpty ? nil : prog.subTitle,
                                                    season: prog.season, episode: prog.episode,
                                                    isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
                                                    isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                                    isRepeat: prog.isRepeat, posterURL: prog.icon)
                            }
                            return (programs, false)
                        } catch {
                            return ([], GuideStore.isTimeoutError(error))
                        }
                    case .xtreamCodes:
                        let api = XtreamCodesAPI(baseURL: baseURL, username: username, password: password)
                        do {
                            let response = try await api.getEPG(streamID: channelID, limit: 12)
                            let programs: [GuideProgram] = response.epgListings.compactMap { item in
                                guard let start = Self.parseXtreamDate(item.start),
                                      let end = Self.parseXtreamDate(item.end),
                                      end > windowStart && start < windowEnd else { return nil }
                                return GuideProgram(channelID: channelID, title: item.title,
                                                    description: item.description,
                                                    start: start, end: end, category: "")
                            }
                            return (programs, false)
                        } catch {
                            return ([], GuideStore.isTimeoutError(error))
                        }
                    case .m3uPlaylist:
                        return ([], false)
                    }
                }
                group.addTask {
                    // Hard outer ceiling. Each underlying request also
                    // enforces its own timeout (5s for Dispatcharr's
                    // `getUpcomingPrograms`), so this mostly catches
                    // pathological network stalls where even socket
                    // close takes forever. If this branch wins, treat
                    // it as a timeout signal.
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    return ([], true)
                }
                let result = await group.next() ?? ([], false)
                group.cancelAll()
                return result
            }
            let (fetched, didTimeout) = fetchResult
            if Task.isCancelled { return }
            // Merge results back on main actor
            await MainActor.run {
                guard let self else { return }
                // Display ownership: discard if the guide moved to another
                // playlist while this fetch was in flight. Same rule as
                // commitPrograms, applied to the one write path that does
                // not go through it.
                guard self.displayedServerID == nil || self.displayedServerID == prefetchServerKey else {
                    debugLog("📺 GuideStore.prefetch: DISCARDED stale per-cell result for \(prefetchServerKey.prefix(8)), guide now displays \(self.displayedServerID!.prefix(8))")
                    return
                }
                // One write per prefetch (iPad log 2026-10-07 22:33:11 to
                // 22:33:20: pub:guide.programs=121 with no [PUBLISH] line, the
                // count climbing 38208 to 38339 while the guide scrolled). Each
                // per-programme merge was its own publish of the whole map.
                self.mergePrefetched(fetched, for: channelID)
                // Mark this channel as fetched ONLY if we actually got
                // programs back. Previously the id was inserted BEFORE
                // the fetch ran, so a timeout / transient failure left
                // the channel flagged but empty forever (GH #3 symptom
                // "scroll past and back and the cell stays empty").
                // Deferring the insert until we have data means a later
                // scroll into the same row will retry the fetch.
                if !fetched.isEmpty {
                    self.fetchedChannelIDs.insert(channelID)
                }
                // Update the circuit breaker. A timeout here increments
                // the consecutive counter; any other outcome (success,
                // empty success, non-timeout error) resets it. Three in
                // a row trips the breaker, subsequent prefetchIfNeeded
                // calls short-circuit until resetPrefetchCache clears
                // it (pull-to-refresh / bulk re-fetch).
                if didTimeout {
                    self.consecutivePrefetchTimeouts += 1
                    if self.consecutivePrefetchTimeouts >= 3 && !self.prefetchCircuitBreakerTripped {
                        self.prefetchCircuitBreakerTripped = true
                        self.prefetchBreakerTrippedAt = Date()
                        debugLog("📺 GuideStore.prefetchIfNeeded: CIRCUIT BREAKER tripped, 3 consecutive per-cell timeouts, stopping per-cell prefetch for \(Int(self.prefetchBreakerCooldown))s cooldown")
                        // Cancel every already-queued task in the
                        // serial chain. By the time we trip, the
                        // chain is usually dozens deep (every
                        // visible cell's `.onAppear` from initial
                        // guide paint queued a task before the
                        // first three timeouts came back). Without
                        // this, those queued tasks keep walking the
                        // chain one by one, each firing a fresh
                        // 5-second request against a server we've
                        // already decided is unresponsive. The
                        // `Task.isCancelled` checks inside the task
                        // body catch the cancellation, cancelled
                        // tasks skip their fetch and return early.
                        let cancelledCount = self.pendingPrefetchTasks.count
                        for entry in self.pendingPrefetchTasks.values {
                            entry.task.cancel()
                        }
                        self.pendingPrefetchTasks.removeAll(keepingCapacity: true)
                        if cancelledCount > 0 {
                            debugLog("📺 GuideStore.prefetchIfNeeded: cancelled \(cancelledCount) queued prefetch task(s) on breaker trip")
                        }
                    }
                } else {
                    self.consecutivePrefetchTimeouts = 0
                }
                // Clear our slot in the pending map, but only if
                // we're still the registered task for this channel.
                // A newer `.onAppear` may have replaced our entry
                // while our fetch was running; in that case leaving
                // its entry in place keeps it cancellable on disappear
                // and prevents two in-flight fetches for the same
                // channel from racing.
                if self.pendingPrefetchTasks[channelID]?.id == submissionID {
                    self.pendingPrefetchTasks.removeValue(forKey: channelID)
                }
            }
        }

        pendingPrefetchTasks[channelID] = PendingPrefetch(id: submissionID, task: task)
        lastPrefetchTask = task
    }

    // MARK: - Merge Helper
    /// Adds a program to the store, avoiding duplicates, and keeps
    /// sorted by start time. MainActor-isolated wrapper, picks the
    /// right backing store (`_pendingPrograms` during a batch,
    /// `programs` otherwise) and delegates to the nonisolated static
    /// implementation so the logic can be shared with the
    /// `performXMLTVFetch` off-main merge path.
    /// Merges one channel's prefetch result with a single write to
    /// `programs` (one publish) instead of one per programme.
    private func mergePrefetched(_ fetched: [GuideProgram], for channelID: String) {
        guard !fetched.isEmpty else { return }
        if _isBatching {
            for prog in fetched { Self.mergeProgramInto(&_pendingPrograms, program: prog, for: channelID) }
            return
        }
        let before = programs[channelID] ?? []
        var scratch: [String: [GuideProgram]] = [channelID: before]
        for prog in fetched {
            Self.mergeProgramInto(&scratch, program: prog, for: channelID, deferSort: true)
        }
        var merged = scratch[channelID] ?? []
        merged.sort { $0.start < $1.start }
        guard merged != before else { return }
        _changedHint = [channelID]
        defer { _changedHint = nil }
        programs[channelID] = merged
        debugLog("[GUIDE] prefetch merged \(merged.count - before.count) new program(s) for channel \(channelID) in one write")
    }

    private func mergeProgram(_ prog: GuideProgram, for channelID: String) {
        if _isBatching {
            Self.mergeProgramInto(&_pendingPrograms, program: prog, for: channelID)
        } else {
            // The only channel this write can touch; the derived-state pass
            // uses it instead of diffing the whole map.
            _changedHint = [channelID]
            defer { _changedHint = nil }
            Self.mergeProgramInto(&programs, program: prog, for: channelID)
        }
    }

    /// Pure data-manipulation version of `mergeProgram`. `nonisolated`
    /// + `static` so the XMLTV off-main merge loop can call it from
    /// inside a `Task.detached` against a local dictionary, without
    /// crossing the @MainActor boundary per iteration. Produces
    /// identical results to the instance method above.
    ///
    /// `deferSort: true` lets bulk callers (the 98k-iteration XMLTV
    /// merge) postpone sorting each channel's list until after all
    /// inserts land, one sort per channel instead of one per
    /// insert. For the single-item callers (Dispatcharr JSON fallback,
    /// Xtream per-channel fetch) the default `false` preserves the
    /// pre-refactor contract of "list is sorted on return."
    /// Minimum duration a programme must have to be drawable, in seconds.
    /// Shared by the live merge path and the disk-cache load path so both
    /// entry points into `programs` enforce the same invariant.
    nonisolated static let minDrawableDuration: TimeInterval = 30

    /// Strips programmes that cannot be rendered (end at or before start, or
    /// shorter than `minDrawableDuration`).
    ///
    /// `mergeProgramInto` guards the LIVE path, but the cache load assigns
    /// `programs` wholesale (`self.programs = loaded.dict`) and never goes
    /// through it. That is why the tvOS guide briefly drew correctly and then
    /// reverted to slivers: the fresh merge was clean, then the disk cache
    /// overwrote it with rows persisted before the guard existed. Filtering on
    /// load also heals caches already holding bad rows, without a migration.
    nonisolated static func drawableOnly(
        _ dict: [String: [GuideProgram]]
    ) -> [String: [GuideProgram]] {
        var out = dict
        for (channelID, list) in dict {
            let kept = list.filter {
                $0.end.timeIntervalSince($0.start) >= minDrawableDuration
            }
            if kept.count != list.count {
                if kept.isEmpty { out.removeValue(forKey: channelID) }
                else { out[channelID] = kept }
            }
        }
        return out
    }

    nonisolated static func mergeProgramInto(
        _ dict: inout [String: [GuideProgram]],
        program prog: GuideProgram,
        for channelID: String,
        deferSort: Bool = false
    ) {
        // Reject degenerate programmes at the single point every source funnels
        // through (bulk XMLTV, get_short_epg, Dispatcharr grid, catch-up).
        //
        // A programme whose end is at or before its start renders as a ~10px
        // vertical sliver with its title wrapped to one character per line --
        // the "weird formatting" visible on TVO / Global / City TV / CTV /
        // Yes TV in the tvOS guide on 2026-08-11. The per-source guards only
        // checked that the programme OVERLAPS the requested window
        // (`end > windowStart && start < windowEnd`), which a zero-length or
        // inverted programme satisfies happily. Nothing downstream can render
        // one sensibly, and the dedup pass below already has to special-case
        // `progDuration > 0`, so drop them here rather than teaching every
        // consumer to cope.
        //
        // 30s floor rather than 0: sub-30s "programmes" are feed noise
        // (placeholder or truncated entries), not schedule data, and they
        // produce the same unreadable sliver.
        guard prog.end.timeIntervalSince(prog.start) >= minDrawableDuration else { return }

        var list = dict[channelID] ?? []
        // Check for duplicate: same title + similar start time, OR
        // >80% time overlap. The overlap check catches feeds that
        // re-emit the same program with slightly-shifted timestamps
        // (e.g. 6 PM vs. 6:01 PM from two mirrored XMLTV sources).
        if let idx = list.firstIndex(where: { existing in
            if existing.title == prog.title && abs(existing.start.timeIntervalSince(prog.start)) < 60 {
                return true
            }
            let overlapStart = max(existing.start, prog.start)
            let overlapEnd   = min(existing.end, prog.end)
            let overlap = overlapEnd.timeIntervalSince(overlapStart)
            let progDuration = prog.end.timeIntervalSince(prog.start)
            return progDuration > 0 && overlap > 0 && overlap / progDuration > 0.8
        }) {
            // Duplicate found. Build a merged GuideProgram so we
            // never drop a useful piece of metadata that one source
            // had and another didn't. Fields handled:
            //
            //   - description: take the longer one. seedFromChannels
            //     creates placeholders without description; later
            //     fetchUpcoming returns the same slot with a real
            //     `<desc>`. Keep the richer text.
            //   - category: prefer existing if non-empty. The
            //     bulk grid endpoint deliberately returns
            //     category="" for every program (Dispatcharr's
            //     hand-rolled serializer strips it). Without this
            //     guard, the second-pass grid call would clobber
            //     categories that `enrichDispatcharrCategories`
            //     wrote in a prior pass.
            //   - programID: prefer existing if set, else take
            //     new. v1.7.x: pre-v1.7.x SwiftData caches loaded
            //     with `programID = nil`. When the background
            //     fetchUpcoming brings a fresh grid response with
            //     real programIDs, the prior code path would skip
            //     the merge entirely (because the cached
            //     description was the same length or longer), and
            //     the new programID was dropped on the floor.
            //     Result: ProgramInfoView's lazy-load couldn't
            //     fire for non-now-airing programs, leaving them
            //     pill-less on cold-launch upgrades. Capturing
            //     the programID here closes that gap.
            let existing = list[idx]
            let mergedDescription = prog.description.count > existing.description.count
                ? prog.description
                : existing.description
            let mergedCategory = existing.category.isEmpty ? prog.category : existing.category
            let mergedProgramID = existing.programID ?? prog.programID
            // Badge metadata: never drop it during a dedup merge. A
            // seed/JSON entry may carry no flags while the XMLTV merge for
            // the same slot does (or vice versa), so coalesce optionals
            // and OR the Bools - whichever source has data wins.
            let mergedSubTitle = existing.subTitle ?? prog.subTitle
            let mergedSeason = existing.season ?? prog.season
            let mergedEpisode = existing.episode ?? prog.episode
            let mergedIsNew = existing.isNew || prog.isNew
            let mergedIsLiveBroadcast = existing.isLiveBroadcast || prog.isLiveBroadcast
            let mergedIsPremiere = existing.isPremiere || prog.isPremiere
            let mergedIsFinale = existing.isFinale || prog.isFinale
            let mergedIsRepeat = existing.isRepeat || prog.isRepeat
            let needsUpdate = mergedDescription != existing.description
                || mergedCategory != existing.category
                || mergedProgramID != existing.programID
                || mergedSubTitle != existing.subTitle
                || mergedSeason != existing.season
                || mergedEpisode != existing.episode
                || mergedIsNew != existing.isNew
                || mergedIsLiveBroadcast != existing.isLiveBroadcast
                || mergedIsPremiere != existing.isPremiere
                || mergedIsFinale != existing.isFinale
                || mergedIsRepeat != existing.isRepeat
            if needsUpdate {
                list[idx] = GuideProgram(
                    channelID: existing.channelID,
                    title: existing.title,
                    description: mergedDescription,
                    start: existing.start,
                    end: existing.end,
                    category: mergedCategory,
                    programID: mergedProgramID,
                    subTitle: mergedSubTitle,
                    season: mergedSeason,
                    episode: mergedEpisode,
                    isNew: mergedIsNew,
                    isLiveBroadcast: mergedIsLiveBroadcast,
                    isPremiere: mergedIsPremiere,
                    isFinale: mergedIsFinale,
                    isRepeat: mergedIsRepeat
                )
                dict[channelID] = list
            }
            return
        }
        list.append(prog)
        if !deferSort {
            list.sort { $0.start < $1.start }
        }
        dict[channelID] = list
    }

    // MARK: - Seed EPGCache for List-View Cards
    /// Populates the in-memory EPGCache (used by channel card expansion) from
    /// GuideStore data so that cards open instantly without a network fetch.
    /// Runs in a single background Task so 691 channels don't spawn 691 tasks and
    /// block the main thread with the building of entries.
    /// `async` so callers can await the write to `EPGCache` before
    /// dismissing the initial-sync loading cover. Prior version
    /// fire-and-forgot the detached work, which meant the cover
    /// could drop the user into Live TV while the seed was still
    /// running, and the first read of `fetchUpcoming` returned
    /// the JSON bulk's category-less entries, leaving expanded
    /// schedule rows uncolored (user feedback: "still not getting
    /// per-program gradient"). Callers inside the Guide view that
    /// don't care about completion can ignore the await.
    func seedEPGCache(channels: [ChannelDisplayItem], server: ServerConnection?) async {
        MainThreadWatchdog.shared.begin("seedEPGCache")
        defer { MainThreadWatchdog.shared.end("seedEPGCache") }
        guard let server, !server.isGone, !Task.isCancelled else {
            if server?.isGone == true { debugLog("[PLAYLIST] seedEPGCache: skipped, playlist was deleted") }
            return
        }

        // Dedupe, see `lastSeedEPGCacheSignature` doc. On warm
        // relaunch three call sites fire this back-to-back with
        // identical inputs. The signature is set synchronously
        // BEFORE the `await Task.detached` suspension so concurrent
        // MainActor callers don't race past the check.
        let programCount = programs.values.reduce(0) { $0 + $1.count }
        let signature = "\(server.id.uuidString)|\(channels.count)|\(programCount)"
        if lastSeedEPGCacheSignature == signature {
            debugLog("📺 GuideStore.seedEPGCache: skip duplicate (signature=\(signature))")
            return
        }
        lastSeedEPGCacheSignature = signature

        let serverType = server.type
        let baseURL = server.effectiveBaseURL
        // Snapshot the programs dictionary (MainActor-isolated) before detaching
        let snapshot = programs
        let channelRefs: [(id: String, tvgID: String?)] = channels.map { ($0.id, $0.tvgID) }

        await Task.detached(priority: .utility) {
            let now = Date()
            var built: [(key: String, entries: [EPGEntry])] = []
            built.reserveCapacity(channelRefs.count)
            for ref in channelRefs {
                let tvgID = ref.tvgID ?? ""
                let cacheKey: String
                switch serverType {
                case .dispatcharrAPI:
                    cacheKey = "d_\(baseURL)_\(tvgID.isEmpty ? ref.id : tvgID)"
                case .xtreamCodes:
                    cacheKey = "x_\(baseURL)_\(ref.id)"
                case .m3uPlaylist:
                    guard !tvgID.isEmpty else { continue }
                    cacheKey = "m3u_\(tvgID)"
                }
                guard let progs = snapshot[ref.id], !progs.isEmpty else { continue }
                let entries = progs
                    .filter { $0.end > now }
                    .sorted { $0.start < $1.start }
                    .map {
                        // Passing `category: $0.category` is the bridge
                        // that lets the List-view expanded panel render
                        // per-program gradient tints the same way the
                        // Guide view does, both read from this same
                        // GuideStore dataset, so there's no risk of one
                        // view showing a category color the other doesn't.
                        EPGEntry(title: $0.title, description: $0.description,
                                 startTime: $0.start, endTime: $0.end,
                                 category: $0.category)
                    }
                guard !entries.isEmpty else { continue }
                built.append((cacheKey, entries))
            }
            // Write all entries to the actor-protected cache
            for item in built {
                await EPGCache.shared.set(item.entries, for: item.key)
            }
            debugLog("📺 GuideStore.seedEPGCache: seeded \(built.count) entries (background)")
        }.value
        MainThreadWatchdog.shared.notePublish("seedEPGCache return")
    }

    // MARK: - Helpers
    nonisolated private static func parseXtreamDate(_ s: String) -> Date? {
        XtreamDateParser.parse(s)
    }
}

// MARK: - Guide derived observation (render-scope split, 2026-10-03)

/// Signposts for the guide publish path (Instruments: Points of Interest /
/// os_signpost, subsystem app.molinete.aerio, category Guide).
enum GuideSignposts {
    nonisolated static let signposter = OSSignposter(subsystem: "app.molinete.aerio", category: "Guide")
}

/// Loading flag and a program count for views that need only those
/// (MainTabView's initial-sync cover). Mirrored from GuideStore; every write
/// is guarded so an equal value never publishes.
@MainActor
final class GuideLoadState: ObservableObject {
    static let shared = GuideLoadState()
    @Published private(set) var isLoading = false
    /// Resident program count, refreshed only when a load ends.
    @Published private(set) var programCount = 0

    func mirror(isLoading newValue: Bool, store: GuideStore) {
        if isLoading != newValue { isLoading = newValue }
        guard !newValue else { return }
        let count = store.loadedProgramCount
        if programCount != count { programCount = count }
    }
}

/// Now/next for one channel. Written only when the pair differs, so a whole
/// map publish that leaves this channel alone does not re-render its row.
@MainActor
final class GuideNowNextCell: ObservableObject {
    typealias NowNext = (live: GuideProgram?, next: GuideProgram?)
    @Published private(set) var nowNext: NowNext
    /// When this pair next goes stale: the live program's end, else the next
    /// program's start.
    private(set) var boundary: Date?

    init(_ value: NowNext) {
        nowNext = value
        boundary = value.live?.end ?? value.next?.start
    }

    @discardableResult
    func update(_ value: NowNext) -> Bool {
        guard value.live != nowNext.live || value.next != nowNext.next else { return false }
        nowNext = value
        boundary = value.live?.end ?? value.next?.start
        return true
    }
}

/// One channel's full program list, alive only while a channel row's
/// schedule panel is expanded.
@MainActor
final class GuideChannelSliceCell: ObservableObject {
    @Published private(set) var programs: [GuideProgram]
    var refs = 0

    init(_ programs: [GuideProgram]) { self.programs = programs }

    @discardableResult
    func update(_ value: [GuideProgram]) -> Bool {
        guard value != programs else { return false }
        programs = value
        return true
    }
}

/// Guide row identity guard (iPad blank cells, Logan 2026-10-07). The row
/// ForEach is keyed by `GuideProgram.id`; two entries with one id in a slice
/// leave SwiftUI's identity undefined and cells draw blank or reappear with
/// the scroll position. The resident page-in no longer writes copies, but
/// the row drops any that reach it (cache rows written twice included) and
/// says so, throttled, in a [GUIDE] line.
@MainActor
enum GuideRowIdentity {
    private static var lastLog = Date.distantPast
    private static var droppedSinceLog = 0

    static func unique(_ slice: [GuideProgram], channelID: String) -> [GuideProgram] {
        guard slice.count > 1 else { return slice }
        // Allocation-free fast path: lists are start-sorted and the id carries
        // the start, so a repeated id always sits next to an equal start.
        // Rows with no two equal starts (every row once the sources are clean)
        // return here without building a set on the render path.
        var equalStarts = false
        for i in 1..<slice.count where slice[i].start == slice[i - 1].start {
            equalStarts = true
            break
        }
        guard equalStarts else { return slice }
        var seen = Set<String>()
        seen.reserveCapacity(slice.count)
        var out: [GuideProgram] = []
        out.reserveCapacity(slice.count)
        for p in slice where seen.insert(p.id).inserted { out.append(p) }
        let dropped = slice.count - out.count
        if dropped > 0 {
            droppedSinceLog += dropped
            let now = Date()
            if now.timeIntervalSince(lastLog) >= 5 {
                debugLog("[GUIDE] row identity: dropped \(droppedSinceLog) duplicate program id(s) in the last \(lastLog == .distantPast ? 0 : Int(now.timeIntervalSince(lastLog)))s, e.g. channel \(channelID)")
                lastLog = now
                droppedSinceLog = 0
            }
        }
        return out
    }
}

/// Bumped only when the guide grid has something new to draw: a changed
/// channel with programs overlapping the grid window, or a moved loaded
/// extent. Extent bumps are held while a grid walk is in flight and released
/// once at the end.
@MainActor
final class GuideGridSignal: ObservableObject {
    static let shared = GuideGridSignal()
    @Published private(set) var revision = 0

    /// True while a guide cell (program or channel) holds focus. Left and
    /// Right holds move the timeline only then; a hold on the pills, the
    /// clock, the hero or the nav bar leaves the grid alone (Logan, Apple
    /// TV 2026-10-11). Plain storage, never published.
    var gridHasFocus = false

    /// Grid window registered by EPGGuideView (plain storage, never
    /// published). Nil until the guide has rendered once; then every change
    /// counts.
    private(set) var window: (start: Date, end: Date)?
    /// Programs this far before the window start still count (the grid
    /// draws a cell that started before its left edge).
    static let windowPadding: TimeInterval = 6 * 3600

    private var lastExtent: (minStart: Date, maxEnd: Date)?
    private var heldExtentBump = false

    func noteWindow(start: Date, end: Date) {
        window = (start, end)
    }

    func releaseHeldExtentBump() {
        guard heldExtentBump else { return }
        heldExtentBump = false
        revision &+= 1
        debugLog("[PUBLISH] guide.grid revision \(revision) (held extent bump released)")
    }

    /// Returns true when it bumped.
    @discardableResult
    func evaluate(changed: [String], old: [String: [GuideProgram]], new: [String: [GuideProgram]],
                  extent: (minStart: Date, maxEnd: Date), walkInFlight: Bool) -> Bool {
        var bump = false
        if !changed.isEmpty {
            if let window {
                let lo = window.start.addingTimeInterval(-Self.windowPadding)
                let hi = window.end
                for id in changed where Self.slice(old[id], lo, hi) != Self.slice(new[id], lo, hi) {
                    bump = true
                    break
                }
            } else {
                bump = true
            }
        }
        let extentMoved = lastExtent.map { $0.minStart != extent.minStart || $0.maxEnd != extent.maxEnd } ?? true
        if extentMoved {
            lastExtent = extent
            if walkInFlight && !bump {
                heldExtentBump = true
            } else {
                bump = true
            }
        }
        if bump {
            heldExtentBump = false
            revision &+= 1
        }
        return bump
    }

    /// Programs of a start-sorted list overlapping [lo, hi).
    private static func slice(_ list: [GuideProgram]?, _ lo: Date, _ hi: Date) -> ArraySlice<GuideProgram> {
        guard let list, !list.isEmpty else { return [] }
        // First index whose end is after lo (ends are monotonic in a sorted,
        // non-overlapping feed; a glitchy feed only widens the slice).
        var a = 0, b = list.count
        while a < b {
            let m = (a + b) / 2
            if list[m].start < lo { a = m + 1 } else { b = m }
        }
        var first = a
        while first > 0, list[first - 1].end > lo { first -= 1 }
        var last = first
        while last < list.count, list[last].start < hi { last += 1 }
        return list[first..<last]
    }
}

/// Adapter a view holds as @StateObject to observe one channel's now/next
/// cell. Rebinding is plain storage (no publish), so `bind` is safe to call
/// from a view body; the cell's changes are forwarded to this object.
@MainActor
final class GuideNowNextWatch: ObservableObject {
    private var cell: GuideNowNextCell?
    private var subscription: AnyCancellable?

    @discardableResult
    func bind(_ channelID: String?) -> GuideNowNextCell? {
        guard let channelID else {
            cell = nil
            subscription = nil
            return nil
        }
        let current = GuideStore.shared.nowNextCell(for: channelID)
        if current !== cell {
            cell = current
            subscription = current.objectWillChange.sink { [weak self] _ in
                MainActor.assumeIsolated { self?.objectWillChange.send() }
            }
        }
        return current
    }

    func live(for channelID: String) -> GuideProgram? {
        bind(channelID)?.nowNext.live
    }
}

/// Adapter for the expanded schedule: holds a slice cell while bound.
@MainActor
final class GuideChannelSliceWatch: ObservableObject {
    private var channelID: String?
    private var subscription: AnyCancellable?

    func bind(_ id: String) {
        guard id != channelID else { return }
        unbind()
        channelID = id
        let cell = GuideStore.shared.acquireSliceCell(for: id)
        subscription = cell.objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.objectWillChange.send() }
        }
    }

    func unbind() {
        guard let id = channelID else { return }
        channelID = nil
        subscription = nil
        GuideStore.shared.releaseSliceCell(for: id)
    }
}

/// Wraps a channel's expanded schedule so only this subtree re-renders when
/// that channel's programs change. The content reads GuideStore directly.
struct GuideChannelSliceScope<Content: View>: View {
    let channelID: String
    @ViewBuilder let content: () -> Content
    @StateObject private var watch = GuideChannelSliceWatch()

    var body: some View {
        let _ = watch.bind(channelID)
        content()
            .onAppear { watch.bind(channelID) }
            .onDisappear { watch.unbind() }
    }
}

extension GuideStore {
    /// Live program and the one after it for a channel at `now`.
    func nowNext(for channelID: String, at now: Date = Date()) -> GuideNowNextCell.NowNext {
        let live = liveProgram(for: channelID, at: now)
        guard let list = programs[channelID], !list.isEmpty else { return (live, nil) }
        var lo = 0, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].start <= now { lo = mid + 1 } else { hi = mid }
        }
        return (live, lo < list.count ? list[lo] : nil)
    }

    /// The now/next cell for a channel, created on first use.
    func nowNextCell(for channelID: String) -> GuideNowNextCell {
        if let cell = nowNextCells[channelID] { return cell }
        let cell = GuideNowNextCell(nowNext(for: channelID))
        nowNextCells[channelID] = cell
        if let b = cell.boundary, b > Date(), nowNextDeadline.map({ b < $0 }) ?? true {
            armNowNextTimer(at: b)
        }
        return cell
    }

    /// Drops cells for channels no longer in the list.
    func pruneNowNextCells(keeping ids: Set<String>) {
        let stale = nowNextCells.keys.filter { !ids.contains($0) }
        guard !stale.isEmpty else { return }
        for id in stale { nowNextCells[id] = nil }
    }

    func acquireSliceCell(for channelID: String) -> GuideChannelSliceCell {
        let cell = sliceCells[channelID] ?? GuideChannelSliceCell(programs[channelID] ?? [])
        cell.refs += 1
        sliceCells[channelID] = cell
        return cell
    }

    func releaseSliceCell(for channelID: String) {
        guard let cell = sliceCells[channelID] else { return }
        cell.refs -= 1
        if cell.refs <= 0 { sliceCells[channelID] = nil }
    }

    /// Runs after every write to `programs`: works out which channels moved
    /// and updates only the cells and grid signal that care.
    func refreshDerivedState(previous old: [String: [GuideProgram]]) {
        var changed: [String] = []
        if let hint = _changedHint {
            changed = Array(hint)
        } else {
            for (id, list) in programs where !Self.sameStorage(list, old[id]) { changed.append(id) }
            for id in old.keys where programs[id] == nil { changed.append(id) }
        }
        var fired = 0
        if !changed.isEmpty {
            let now = Date()
            if !nowNextCells.isEmpty {
                for id in changed {
                    if let cell = nowNextCells[id], cell.update(nowNext(for: id, at: now)) { fired += 1 }
                }
            }
            if !sliceCells.isEmpty {
                for id in changed {
                    if let cell = sliceCells[id], cell.update(programs[id] ?? []) { fired += 1 }
                }
            }
        }
        lastDerive = (changed.count, fired)
        if fired > 0 { scheduleNowNextTimer() }
        GuideGridSignal.shared.evaluate(changed: changed, old: old, new: programs,
                                        extent: (loadedMinProgramStart, loadedMaxProgramEnd),
                                        walkInFlight: _walkInFlight > 0)
    }

    /// Same backing buffer (an untouched channel after a merge) or both absent.
    nonisolated static func sameStorage(_ a: [GuideProgram]?, _ b: [GuideProgram]?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?):
            guard x.count == y.count else { return false }
            if x.isEmpty { return true }
            return x.withUnsafeBufferPointer { px in
                y.withUnsafeBufferPointer { py in px.baseAddress == py.baseAddress }
            }
        default: return false
        }
    }

    /// Re-arms the rollover timer at the earliest boundary among live cells.
    func scheduleNowNextTimer() {
        let now = Date()
        var earliest: Date?
        for cell in nowNextCells.values {
            guard let b = cell.boundary, b > now else { continue }
            if earliest.map({ b < $0 }) ?? true { earliest = b }
        }
        guard let earliest else {
            nowNextTimerTask?.cancel()
            nowNextTimerTask = nil
            nowNextDeadline = nil
            return
        }
        guard earliest != nowNextDeadline else { return }
        armNowNextTimer(at: earliest)
    }

    private func armNowNextTimer(at deadline: Date) {
        nowNextTimerTask?.cancel()
        nowNextDeadline = deadline
        // A quarter second past the boundary so `now` lands inside the next program.
        let delay = max(0.25, deadline.timeIntervalSinceNow + 0.25)
        nowNextTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.nowNextDeadline = nil
            self.rollNowNextCells()
        }
    }

    /// Program-boundary pass: re-evaluates every live cell, writes only the
    /// ones whose pair moved.
    private func rollNowNextCells() {
        let now = Date()
        var fired = 0
        for (id, cell) in nowNextCells where cell.update(nowNext(for: id, at: now)) { fired += 1 }
        if fired > 0 {
            GuideSignposts.signposter.emitEvent("guide.nowNext.roll")
            debugLog("[PUBLISH] guide.nowNext rollover cellsFired=\(fired) of \(nowNextCells.count)")
        }
        scheduleNowNextTimer()
    }
}

// MARK: - EPG Guide View
/// Per-focus-step bookkeeping that NO view body reads.
///
/// Every one of these used to be `@State` on `EPGGuideView`. A D-pad move
/// writes three of them (lastFocusChangeAt, lastFocusedChannelForSnap, and on
/// a snap verticalSnapInFlight twice), and each write invalidated the guide's
/// own body, which rebuilds every visible channel row and program cell.
/// Device trace 2026-09-13 11:58:52: `GuideChannelRow=42 (7 distinct)
/// GuideProgramCell=174 (29 distinct)` in one second, i.e. six full-grid
/// passes for roughly two presses, ending in `[HANG] main runloop turn
/// 1246ms`.
///
/// A reference type held in `@State` is created once and never re-assigned, so
/// mutating its properties is invisible to SwiftUI. All of these are read only
/// from event handlers, never from a body, so nothing needs the invalidation.
@MainActor
final class GuideFocusScratch {
    /// Corner clock frame in the window (for the [FOCUS] clock line).
    var clockFrame: CGRect = .zero
    /// Task #185: channel of the previously focused programme, so the
    /// vertical-move corrective snap can tell a channel change from a
    /// same-row change (our own snap / restore, which must not loop).
    var lastFocusedChannel: String?
    /// Stands the vertical column snap down while a programmatic jump owns
    /// focus (Menu to the top channel, a search or channel-number jump), so
    /// the jump is the only writer.
    var verticalSnapInFlight = false
    /// Ends a jump's stand-down of the column snap. Only the live jump
    /// does: a canceled one was superseded, and the newer jump owns it.
    func endVerticalSnapIfLive() {
        if !Task.isCancelled { verticalSnapInFlight = false }
    }
    /// The column snap asserting focus onto the anchor-time cell, and the
    /// cell it is writing. Any other landing cancels it: the user moved on,
    /// and a retry from here would pull focus back up the grid (JCBird1012,
    /// 2026-11-05: a held or fast Down rubber-banded a row or two).
    var columnSnapTask: Task<Void, Never>?
    var columnSnapTarget: String?
    /// The pending search or channel-number jump. A newer jump cancels it,
    /// so two jumps never write focus at once.
    var guideJumpTask: Task<Void, Never>?
    /// When focus last moved; the Left handler uses it to tell a real move
    /// from a press that the engine refused at the edge.
    var lastFocusChangeAt = Date.distantPast
    /// When the guide last ran a move command (an arrow press or a touch
    /// surface swipe). A programmatic jump yields to any move made after it
    /// began (see `jumpYieldsToUser`).
    var lastUserMoveAt = Date.distantPast
    /// iOS #66: channel index a page move is currently asserting focus onto.
    var pagePendingChannelIndex: Int?
    /// Timeline offset before the most recent Right-step (hold-Right revert).
    var preRightStepOffset: CGFloat?
    /// When the offset above was last touched.
    var preRightStepAt = Date.distantPast
    /// A short Right step deferred to the press RELEASE.
    var pendingRightStep = false
    /// The cell the engine moved the ring onto for that deferred Right.
    var pendingRightDestPID: String?
    /// Guide key rows: the programme focused BEFORE the latest focus change,
    /// so a remapped short Left/Right can put the ring back where the press
    /// started (onMoveCommand runs after the engine already moved it).
    var previousFocusedProgramID: String?
    /// Recent focus history (time, program id focused from then), newest
    /// last, so a hold can recover the cell focused at its press-down even
    /// when a repeat moved focus before the hold threshold fired.
    var focusHistory: [(at: Date, pid: String?)] = []
    /// The id that was focused before the oldest kept history entry.
    var focusBeforeHistory: String?

    /// The program focused at `instant`.
    func focusedProgram(at instant: Date, fallback: String?) -> String? {
        guard !focusHistory.isEmpty else { return fallback }
        if let entry = focusHistory.last(where: { $0.at <= instant }) { return entry.pid }
        return focusBeforeHistory
    }
    /// Radio Mode double-Menu stop: the cell focused at the first press,
    /// and until when a teardown focus move (to nil or the clock) is undone.
    var radioStopOriginPID: String?
    var radioStopOriginChannel: String?
    /// The cell a stop restored to, and until when a teardown move to the
    /// clock is undone.
    var radioStopRestorePID: String?
    var radioStopRestoreUntil: Date?
    /// A remapped short Left/Right action waiting out the hold threshold;
    /// cancelled when the same press turns into a hold.
    var pendingArrowAction: Task<Void, Never>?
    /// tvOS boundary refocus: the focused programme last seen airing, so only
    /// a cell that was live while focused is moved when it ends.
    var boundaryLiveProgramID: String?
    /// tvOS: the focused cell when the scene left active, restored when it
    /// comes back (plain guide, no player).
    var backgroundFocusedProgramID: String?
    /// When a remapped arrow's focus move was last vetoed before the engine
    /// applied it, and for which key; the onMoveCommand that follows the
    /// same press skips so the action runs once.
    var arrowVetoAt = Date.distantPast
    var arrowVetoKey: String?
}

#if os(tvOS)
/// Guide key rows (Logan 2026-09-14): a remapped short Left/Right must not
/// move the ring at all. onMoveCommand runs AFTER the engine has applied the
/// move, so the only place to refuse it is `shouldUpdateFocus(in:)`, which
/// the engine asks every environment containing the focused item, the window
/// included, before it commits. The guide installs `handler` while it is on
/// screen; returning true blocks that one update.
@MainActor
enum GuideArrowFocusVeto {
    static var handler: ((UIFocusUpdateContext) -> Bool)?
    static var owner: ObjectIdentifier?
    private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        let cls: AnyClass = UIWindow.self
        let sel = #selector(UIWindow.shouldUpdateFocus(in:))
        let alt = #selector(UIWindow.aerio_guideShouldUpdateFocus(in:))
        guard let original = class_getInstanceMethod(cls, sel),
              let swizzled = class_getInstanceMethod(cls, alt) else { return }
        // UIWindow inherits the method from UIView: add it on UIWindow first
        // so the exchange never touches every UIView.
        if class_addMethod(cls, sel, method_getImplementation(swizzled), method_getTypeEncoding(swizzled)) {
            class_replaceMethod(cls, alt, method_getImplementation(original), method_getTypeEncoding(original))
        } else {
            method_exchangeImplementations(original, swizzled)
        }
    }
}

/// Guide key rows: raw Left/Right press edges, recorded by the app-wide
/// UIApplication.sendEvent swizzle (TVFocusTracer, the source of the
/// `[PRESS] LEFT began|ended` lines) before UIKit routes the press. A
/// remapped short arrow with an armed hold slot fires at the RELEASE edge
/// when the press ends before the hold threshold.
@MainActor
enum GuideArrowPressEdges {
    static var downAt: [String: Date] = [:]
    static var upAt: [String: Date] = [:]
    /// Last down edge of any arrow. A guide jump still placing focus yields
    /// to an arrow pressed after it began, even before the engine moves
    /// (see `jumpYieldsToUser`).
    static var lastArrowDownAt: Date = .distantPast

    /// True while `key` is physically held (a press began and has not ended).
    static func isDown(_ key: String) -> Bool {
        guard let down = downAt[key] else { return false }
        return (upAt[key] ?? .distantPast) < down
    }

    /// GH Android #128 parity: when the player last left fullscreen for the
    /// guide (hold-Left minimize, Back). Set from the guide's refocus hold.
    static var guideOpenedAt: Date = .distantPast

    /// True while `key` is still held from a press that began BEFORE the
    /// guide opened: the press that minimized the player. Its repeats and
    /// its release must never reach the guide (they scrolled the timeline
    /// back in time on Android). Swallowed until key-up; a new press works.
    /// Radio Mode hold-Right stop (Apple TV 2026-10-15): the held Right kept
    /// auto-repeating after the stop and fought the focus restore. Every
    /// Right of that press is swallowed until it is released, or until no
    /// repeat arrived for 300 ms (a lost release must not lock Right).
    static var rightStopPressDown: Date?
    static var rightStopLastSwallowAt: Date = .distantPast

    static func armRightSwallowAfterStop() {
        guard isDown("RIGHT"), let down = downAt["RIGHT"] else { return }
        rightStopPressDown = down
        rightStopLastSwallowAt = Date()
        debugLog("[PRESS] hold-Right stop: swallowing Right until release")
    }

    static func shouldSwallowRightAfterStop() -> Bool {
        guard let armed = rightStopPressDown else { return false }
        let now = Date()
        guard isDown("RIGHT"), downAt["RIGHT"] == armed,
              now.timeIntervalSince(rightStopLastSwallowAt) < 0.3 else {
            rightStopPressDown = nil
            debugLog("[PRESS] hold-Right stop: Right swallow ended")
            return false
        }
        rightStopLastSwallowAt = now
        return true
    }

    static func isHeldFromBeforeGuideOpen(_ key: String) -> Bool {
        guard isDown(key), let down = downAt[key] else { return false }
        return down < guideOpenedAt
    }

    static func record(_ press: UIPress) {
        if press.phase == .began,
           [.upArrow, .downArrow, .leftArrow, .rightArrow].contains(press.type) {
            lastArrowDownAt = Date()
        }
        let key: String
        switch press.type {
        case .leftArrow: key = "LEFT"
        case .rightArrow: key = "RIGHT"
        default: return
        }
        switch press.phase {
        case .began:
            // A repeated began for a press still held keeps the original
            // down edge; a missed release older than 5 s is forgotten.
            if !isDown(key) || Date().timeIntervalSince(downAt[key] ?? .distantPast) > 5 {
                downAt[key] = Date()
            }
        case .ended, .cancelled:
            upAt[key] = Date()
        default:
            break
        }
    }
}

extension UIWindow {
    @objc func aerio_guideShouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
        if let handler = GuideArrowFocusVeto.handler, handler(context) { return false }
        return aerio_guideShouldUpdateFocus(in: context)
    }
}
#endif

struct EPGGuideView: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    /// Focus bookkeeping that no body reads. Held as a reference so writes
    /// during a D-pad move do not invalidate the guide (see GuideFocusScratch).
    @State private var focusScratch = GuideFocusScratch()

    let channels: [ChannelDisplayItem]
    let servers: [ServerConnection]
    let onSelectChannel: (ChannelDisplayItem) -> Void
    /// Docked group sidebar (Group Selection: Sidebar Menu) state, threaded
    /// from ChannelListView. When true the grid cells go non-focusable so the
    /// sidebar owns focus and Right can't escape into the guide (tvOS analog of
    /// Android's onPreviewKeyEvent-consumes-Right). Default false = no change.
    var sidebarOpen: Bool = false
    /// tvOS: true while NowPlayingManager.guideRefocusPending is set (the
    /// player just left fullscreen and the guide is reclaiming focus). The
    /// corner clock refuses focus meanwhile, so tvOS cannot park focus on it
    /// before the guide's refocus lands (PressCatcherView @0,378 240x50 in
    /// the 2026-10-03 20:23 trace). Always false on iOS.
    var chromeFocusHold: Bool = false
    /// Called with the focused now-airing program id when a short-Left on the
    /// now column should open the group sidebar (sidebar mode only).
    /// Optional programme id = the cell to restore focus to when the sidebar
    /// closes. nil when nothing is focused (GH #72: an empty group has no
    /// cells, and the hold must still open the sidebar).
    /// tvOS Channel Preview: fires when the focused programme changes (and
    /// on the first seed) so the host can draw the banner.
    var onPreviewProgramChange: ((GuideProgram?, ChannelDisplayItem?) -> Void)? = nil
    /// GH #102 (iPhone and iPad): with Swipe from Left Edge Opens Sidebar on,
    /// a horizontal drag on the fixed channel column slides the group drawer
    /// out. nil (the default) leaves the column without the gesture.
    var onChannelColumnDragChanged: GuideColumnDragHandler? = nil
    var onChannelColumnDragEnded: GuideColumnDragHandler? = nil
    var onRequestGroupSidebar: ((String?) -> Void)? = nil
    /// Single-flight guard for the return-from-player focus restore: the
    /// notification arrives more than once per minimize (log 2026-08-28:
    /// two handler runs ~50ms apart), and two overlapping scroll+assert
    /// tasks ping-pong focus visibly. New trigger cancels the old task.
    @State private var focusRestoreTask: Task<Void, Never>?
    /// Single-flight guard for the Menu-to-top jump (`.guideScrollToTop`):
    /// two quick Back presses used to run two assert loops at once (Apple TV
    /// trace 2026-11-06 14:15:12). A new jump cancels the previous task.
    @State private var scrollToTopTask: Task<Void, Never>?

    // Observe the shared GuideStore so its loading state is visible to
    // MainTabView's initial-sync loading cover (see HomeView's
    // `initialSyncKey`). Using `.shared` instead of instantiating per-view
    // also means the guide keeps its populated programs dictionary across
    // view mounts, no more blank guide on a tab switch while XMLTV
    // re-parses from scratch.
    //
    // 2026-10-03: the store itself is no longer observed. The grid
    // re-renders on GuideGridSignal.revision, which bumps only when a
    // changed channel overlaps the grid window or the loaded extent moves.
    // Reads of the map stay direct.
    private var guideStore: GuideStore { GuideStore.shared }
    @ObservedObject private var gridSignal = GuideGridSignal.shared
    /// v1.7.x: observed so the staging banner appears / disappears
    /// when `isStagingFromGuide` flips, and so the cell-level tap
    /// behavior swaps between "play" and "toggle in pile". Shared
    /// singleton; observation cost is the same as having the cells
    /// observe it directly, with the bonus that the top-level
    /// banner can react to `tiles.count` changes too.
    /// Not observed (iPad 2026-10-14: every MultiviewStore publish, e.g. a
    /// session reset, re-evaluated the whole guide 8 times in a second).
    /// Rendering reads `staging`, which publishes only the staging flag.
    private var multiviewStore: MultiviewStore { .shared }
    @ObservedObject private var staging = GuideStagingState.shared
    @EnvironmentObject private var channelStore: ChannelStore
    @Environment(\.modelContext) private var modelContext
    /// Settings > Appearance > Text Size. Row and time-header heights grow
    /// with it (never shrink) so larger cell text is not clipped; column
    /// widths and pixels-per-hour stay put (text truncates horizontally).
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.aerioSubtextScale) private var subtextScale
    @State private var _epgCacheIsFresh = false

/// The channel row that `resetFocus(in: guideFocusNS)` on tvOS
    /// should land on. Set before each `.forceGuideFocus` reset to the
    /// currently-playing channel (single-stream) or the last-added
    /// tile's channel (multiview). Nil falls back to `channels.first`
    /// the historical default. Only set within the tvOS `.forceGuideFocus`
    /// handler; always nil on iOS, so the inline `focusTargetID`
    /// resolution falls through to `channels.first?.id`.
    @State private var guideFocusTargetChannelID: String? = nil

    /// v1.7.x: transient toast string for staging actions ("Added X
    /// to Multiview", "Removed Y", "Max reached", etc.). Set by
    /// `handleMultiviewIntent`; auto-clears after ~2.5s via the
    /// `showStagingToast` helper. Same pattern as
    /// `AddToMultiviewSheet.toastMessage`.
    @State private var stagingToast: String? = nil
    /// Catch-up: the resolved timeshift playback being presented full
    /// screen (recordings-pattern presentation), or nil when none.
    @State private var playingCatchup: CatchupPlayback? = nil
    /// Catch-up: user-facing resolve failure (missing XC password,
    /// unsupported server, URL build failure), shown as an alert.
    @State private var catchupErrorMessage: String? = nil
    /// "API key no longer valid" when a held key stopped the catch-up.
    @State private var catchupErrorTitle = "Catch-up Unavailable"

    /// Hoisted out of `.alert(isPresented:)`. Written inline there, the
    /// `Binding(get:set:)` literal trips Swift's type-inference budget on Xcode
    /// 26.6 ("unable to type-check this expression in reasonable time"); 27's
    /// checker accepts it. App Store builds have to come from the RELEASE
    /// toolchain, so this has to compile on 26.6. Naming the type is what makes
    /// it cheap - the solver no longer has to infer it through the alert call.
    private var catchupErrorAlertPresented: Binding<Bool> {
        Binding(
            get: { catchupErrorMessage != nil },
            set: { if !$0 { catchupErrorMessage = nil } }
        )
    }
    #if os(iOS)
    /// GH #20 (Android parity): hide the iPhone tab bar while the guide
    /// scrolls down; any upward scroll reveals it (TabBarScrollTracker).
    /// Same phone gate as ChannelListView; iPad keeps its bar.
    @State private var guideTabBarHidden = false
    @State private var tabBarTracker = TabBarScrollTracker()
    /// Drives the width-adaptive channel-rail width: compact width (iPhone
    /// portrait, folded foldable) uses a narrower rail so it doesn't eat the
    /// small screen; regular width (iPad, unfolded foldable) keeps the wider
    /// rail. Matches the Android guide, which narrowed its rail for the same
    /// reason.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    /// Channel rows back to the first channel, timeline untouched. The scroll
    /// trackers treat a jump this large as programmatic and never report it,
    /// so the tab bar is expanded here instead of waiting for the scroll.
    private func scrollChannelRowsToTop(_ proxy: ScrollViewProxy) {
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo("guide.top", anchor: .top)
            if guideTabBarHidden { guideTabBarHidden = false }
        }
    }
    #endif
    /// Cheap identity of the visible channel set (count plus first and last
    /// id) so a group change is seen without hashing every row. All
    /// platforms: tvOS needs it for the same scroll reset as iPad.
    private var channelSetKey: String {
        "\(channels.count)|\(channels.first?.id ?? "")|\(channels.last?.id ?? "")"
    }

    #if os(tvOS)
    /// Programmatic focus target for a channel row's left-hand cell.
    /// Normally nil (focus engine drives navigation).
    @FocusState private var focusedChannelID: String?

    /// Programmatic focus target keyed by PROGRAM id. The program cells are
    /// the real focusable elements in the grid (the channel column stays a
    /// non-focusable label, which keeps D-pad navigation on the programs).
    /// Each cell binds `.focused($focusedProgramID, equals: prog.id)`, so
    /// the return-from-player / Menu-to-top handlers can land focus on a
    /// specific channel's now-airing program by setting this. Driving a
    /// SwiftUI-native focusable (the cells are now `.focusable()`, not a
    /// UIKit press overlay) is what finally makes the restore work.
    @FocusState private var focusedProgramID: String?

    /// Programmatic focus target for a row that draws no program cell in
    /// view (no guide data, or none in the visible hours): its empty-row
    /// cell, keyed by channel id. Kept apart from `focusedProgramID`, which
    /// every program-cell rule reads, so those rules see such a row exactly
    /// as before. Only the channel-number, search, and Back-to-top jumps
    /// write it.
    @FocusState private var focusedEmptyRowChannelID: String?

    /// Task #185 (guide "gets away"): channel of the previously focused
    /// programme, so the vertical-move corrective snap can tell a channel
    /// change (UP/DOWN, needs column correction) from a same-row change
    /// (our own snap / restore, must not loop).

    /// iOS #66: channel index a page move is currently asserting focus onto.
    /// Rapid channel-key presses arrive while the previous write is still in
    /// flight and focusedProgramID reads nil between unfocus and focus - the
    /// exact bug the Android pager hit - so the next press chains off this
    /// instead of bailing.
    /// Task #185: guards the corrective snap's own focus writes from
    /// re-triggering a second snap while the first is still asserting.

    /// #42: while a hold-Right (close corner mini) is in progress, pin the guide
    /// timeline so the still-held Right does not scroll the EPG forward after the
    /// mini closes. Gated in `onMoveCommand(.right)`; driven by the
    /// `.guideRightHold*` notifications with a 2.5s safety backstop.
    @State private var rightHoldPinningTimeline = false
    /// The focused cell when a hold-Right began; restored on release.
    @State private var rightHoldOriginPID: String?
    @State private var rightHoldSafetyTask: Task<Void, Never>?
    /// Timeline offset before the most recent Right-step. A hold-Right
    /// close-mini gesture delivers its press-down as a normal Right
    /// move BEFORE the 0.5s hold recognizes, so the guide scrolls one
    /// step it should not have; the holdBegan handler reverts to this.
    /// A short Right step deferred to the press RELEASE while the hold-Right
    /// (close mini) detector is armed, so the hold never scrolls first
    /// (Logan 2026-09-02). Dropped if the hold recognizes before release.
    /// When the offset above was last touched; lets repeats of one held press
    /// share a single capture while a fresh gesture re-captures.

    /// Namespace + imperative reset hook for the guide's focus
    /// scope. See ChannelListView's identical setup for the full
    /// rationale, `resetFocus(in:)` is the only reliable way to
    /// pull focus back into the guide from a minimized mini-player
    /// tile, because tvOS's focus engine has already committed to
    /// the mini by the time a plain `@FocusState` write can fire.
    @Namespace private var guideFocusNS
    @Environment(\.resetFocus) private var resetFocus

    #endif

    // Time window: 1h back + user-configured hours forward.
    //
    // `hoursForward` derives from the playlist's Guide Days setting
    // (Edit Playlist > Guide Days, 1...30, default 7). The EPG *fetch*
    // layer uses the same value in three places in this file
    // (effectiveWindowHours), so rendering matches the data actually
    // downloaded. The old Settings > Network "Guide Window" preference
    // was removed 2026-09-11 (Logan).
    //
    // Before this was a computed property the grid was hardcoded to
    // 3h forward regardless of the Settings picker, users saw
    // only ~2.5 hours ahead and horizontal scroll felt broken
    // because there was nothing left to scroll to. The computed
    // form also means toggling Settings live updates the grid on
    // the next render without any observer plumbing.
    // Catch-up: the grid scrolls back through aired programmes. Capped at
    // 24h (not the full retention) because every visible row lays out one
    // cell per programme across the whole window -- 7 days of columns
    // would multiply the per-row cell count ~5x on tvOS. Deeper history
    // stays reachable from the channel list's expanded schedule panel,
    // which lists ALL retained aired programmes.
    /// Days the Jump To sheet offers ahead. A Dispatcharr 0.30+ server keeps
    /// many days and the guide fetches the jumped day on demand
    /// (ensureForwardWindow), so offer the playlist's Guide Days there
    /// (Logan 2026-09-11); other sources are limited to what is loaded.
    private var loadedEpgDaysAhead: Int {
        if GuideStore.guideDaysIsAllAvailable { return guideStore.loadedForwardDays() }
        if let server = servers.first(where: { $0.isActive }) ?? servers.first,
           server.type == .dispatcharrAPI, server.dispatcharrVersionAtLeast("0.30.0") {
            return GuideStore.activeForwardDays()
        }
        // Cached edge, not a scan over the resident programme map
        // (2026-09-12 render-path fix).
        let maxEnd = guideStore.loadedMaxProgramEnd
        let days = Int(ceil(maxEnd.timeIntervalSinceNow / 86_400))
        return min(14, max(1, days))
    }

    private var hoursBack: TimeInterval {
        let retention = TimeInterval(GuideStore.activeRetentionDays()) * 24
        let base = min(retention, 24)
        // Jump-to-day into the past (Logan 2026-09-10): like the forward
        // window, the grid grows to hold the target day only while a jump
        // is active, so the everyday layout keeps its 24h of columns.
        guard let target = jumpTarget, target < Date() else { return base }
        let needed = (-target.timeIntervalSinceNow / 3600) + 12
        return min(max(base, needed), retention)
    }
    private var hoursForward: TimeInterval {
        // All Available: the extent follows the programmes actually loaded,
        // not a fixed day count (Logan 2026-09-11).
        let days = GuideStore.guideDaysIsAllAvailable
            ? guideStore.loadedForwardDays() : GuideStore.activeForwardDays()
        let setting = TimeInterval(days * 24)
        // Jump-to-day (Roman via Discord, 2026-09-06): the grid grows to
        // hold the target day so the timeline can scroll there.
        guard let target = jumpTarget else { return setting }
        let needed = (target.timeIntervalSinceNow / 3600) + 12
        return min(max(setting, needed), TimeInterval(GuideStore.activeForwardDays() * 24))
    }
    /// Jump-to-day target; nil = the live timeline anchored on now.
    @State private var jumpTarget: Date?
    @State private var showJumpSheet = false
    #if os(tvOS)
    @State private var clockFocused = false
    #endif

    /// Long press on the clock: choose a day and a time of day. A tap on the
    /// clock returns to now (Logan 2026-09-06).
    private func jump(to date: Date) {
        jumpTarget = date
        Task {
            // Cache first (instant, no network), then the network walk for days
            // the cache genuinely does not hold.
            await guideStore.ensureResidentRange(from: date.addingTimeInterval(-12 * 3600),
                                                 through: date.addingTimeInterval(36 * 3600))
            await guideStore.ensureForwardWindow(through: date.addingTimeInterval(12 * 3600),
                                                 channels: channels, servers: servers)
        }
        let target = min(0, max(maxHorizontalOffset, -xOffset(for: date) + pixelsPerHour * 0.1))
        debugLog("[GUIDE] jump to \(date) offset=\(Int(target)) forward=\(Int(hoursForward))h")
        withAnimation(.easeInOut(duration: 0.35)) { horizontalOffset = target }
    }

    private func snapToNow() {
        jumpTarget = nil
        withAnimation(.easeInOut(duration: 0.35)) { horizontalOffset = nowAnchorOffset() }
    }
    private var windowStart: Date { Date().addingTimeInterval(-hoursBack * 3600) }
    private var windowEnd: Date { Date().addingTimeInterval(hoursForward * 3600) }
    private var totalDuration: TimeInterval { (hoursBack + hoursForward) * 3600 }

    // Layout constants
    #if os(tvOS)
    /// Broadcast widens the Apple TV channel column (340 vs 240 pt) for a bigger logo
    /// and full channel names; the time grid gives up the difference.
    private var channelColumnWidth: CGFloat { GuideStyle(stored: railGuideStyleRaw) == .broadcast ? 340 : 240 }
    /// Channel Preview layout (Logan 2026-09-05): a banner above the grid
    /// shows the focused programme, and the cells keep only the title and
    /// the LIVE / NEW / REPEAT tags, so rows are shorter.
    @AppStorage("liveTVLayout") private var liveTVLayout = "basic"
    private var previewMode: Bool { liveTVLayout == "preview" }
    // previewProgram / previewChannel used to live here as @State. Writing
    // them on every focus move re-evaluated the entire grid; they now live in
    // GuidePreviewState, which only the banner observes (2026-09-12).
    // Preview rows hold title, subtitle and the badge row (Logan 2026-09-06:
    // 80 pt clipped the badges against the subtitle).
    // Basic rows grew from 110 to 132 on 2026-09-16 (Logan): every tvOS
    // channel cell now reserves a constant band across its top
    // (`GuideChannelButton.LogoMetrics.glyphBand`, 22 pt) carrying the
    // channel number on the left and the favorite star / catch-up clock on
    // the right, whether or not the row has any of them, so the logo keeps
    // its old size below. Program cells, the now-line and the focus ring all
    // read this same constant.
    private var rowHeight: CGFloat {
        // Broadcast shows one line per cell, so its rows are shorter.
        let broadcast = GuideStyle(stored: railGuideStyleRaw) == .broadcast
        return TextScale.growMixed(broadcast ? 76 : (previewMode ? 96 : 132), textScale, subtext: subtextScale)
    }
    private var timeHeaderHeight: CGFloat { TextScale.grow(50, textScale) }
    private let pixelsPerHour: CGFloat = 600
    /// Hairline gap between program cells (Emby style); Broadcast leaves a visible gutter so
    /// the rounded tiles read as separate at TV distance.
    private var cellGap: CGFloat { GuideStyle(stored: railGuideStyleRaw) == .broadcast ? 4 : 1 }
    /// Sticky label (Logan 2026-10-11): the airing cell never shows less than
    /// this while its right edge is on screen (18 minutes at 600 pt/h), so a
    /// program with a few minutes left still shows its title.
    static let liveMinVisibleWidth: CGFloat = 180
    private var rowGap: CGFloat { GuideStyle(stored: railGuideStyleRaw) == .broadcast ? 4 : 1 }
    #else
    /// User-controllable guide scale (Settings → Network → Guide Display →
    /// Guide Size). Range 0.75…1.5, default 1.0. Multiplies the iOS/iPadOS/Mac
    /// layout constants below so the whole grid (column width, row height,
    /// header height, pixels-per-hour, and per-cell font sizes, see
    /// `GuideProgramButton.cellContent`) scales together. tvOS uses fixed
    /// constants because the slider isn't exposed there.
    @AppStorage("guideScale") private var guideScaleRaw: Double = 1.0
    /// Clamp to the slider range (85-150%, Logan 2026-09-18) so a value
    /// saved under the old 175% range, or a corrupted UserDefaults value,
    /// can't blow up the grid metrics.
    private var guideScale: CGFloat { CGFloat(max(0.85, min(1.5, guideScaleRaw))) }
    /// Width-adaptive: a 100pt rail eats roughly a quarter of a 375pt phone,
    /// so compact width narrows it to 78pt. Regular width (iPad, unfolded
    /// foldable) keeps 100pt. Both still scale with guideScale.
    private var channelColumnWidth: CGFloat { (horizontalSizeClass == .compact ? 78 : 100) * guideScale }
    /// Phone cells carry the subtitle and two description lines (Logan
    /// 2026-09-05), so they are taller.
    private var rowHeight: CGFloat {
        // Broadcast shows one line per cell, so its rows are shorter.
        let broadcast = GuideStyle(stored: railGuideStyleRaw) == .broadcast
        let base: CGFloat = UIDevice.current.userInterfaceIdiom == .phone ? (broadcast ? 64 : 98) : (broadcast ? 58 : 72)
        return TextScale.growMixed(base * guideScale, textScale, subtext: subtextScale)
    }
    private var timeHeaderHeight: CGFloat { TextScale.grow(32 * guideScale, textScale) }
    private var pixelsPerHour: CGFloat { 360 * guideScale }
    private let cellGap: CGFloat = 1
    private let rowGap: CGFloat = 1
    #endif

    private var totalGridWidth: CGFloat { pixelsPerHour * CGFloat(hoursBack + hoursForward) }

    // Timer removed, time indicator uses TimelineView instead (avoids full view invalidation)

    // Time Format setting (Settings > Appearance): cached per mode inside
    // ClockFormat, so these stay cheap to read per label.
    private var timeFormatter: DateFormatter { ClockFormat.guideLabel() }
    private var shortTimeFormatter: DateFormatter { ClockFormat.guideShort() }

    var body: some View {
        // Register the grid window with the signal (plain storage, no
        // publish) so off-window writes do not re-render the grid.
        let _ = gridSignal.noteWindow(start: windowStart, end: windowEnd)
        bodyContent
            // Input-to-frame + render-load probe runs only while the guide is
            // on screen (Logan 2026-09-12).
            .onAppear { FrameProbe.start("guide") }
            .onDisappear { FrameProbe.stop() }
            // GH #71: digit keys (attached keyboard, CEC / universal
            // remote number pad) jump the guide to that channel row
            // without tuning. Resolves against the list the guide is
            // showing, so the index fallback matches what is on screen.
            .channelNumberEntry(scope: .guide,
                                channels: { channels },
                                onResolve: { jumpToChannelByNumber($0) })
            .animation(.easeInOut(duration: 0.2), value: stagingToast)
            .animation(.easeInOut(duration: 0.2), value: staging.isStaging)
        #if os(tvOS)
            .ignoresSafeArea(.all, edges: [.leading, .trailing, .bottom])
        #endif
            #if os(tvOS)
            .onChange(of: gridSignal.revision) { _, _ in seedPreviewIfNeeded() }
            .onAppear { seedPreviewIfNeeded() }
            // The Channel Preview banner is drawn by ChannelListView above the
            // pill row (focus order: rows, pills, banner, tab bar; Logan
            // 2026-09-05). The guide reports the focused programme straight
            // into GuidePreviewState, which ONLY the banner observes, so a
            // focus move no longer re-renders the grid or its host
            // (2026-09-12 lag hunt).
            #endif
            .task(id: channels.count) {
                guard !channels.isEmpty else { return }
                // Reset the rolling-prefetch "already fetched" set
                // every time the channel list changes (server switch,
                // initial load, iCloud-sync import). Otherwise the
                // set poisoned subsequent scroll cycles: a cell that
                // got fetched empty would stay flagged forever and
                // never retry, producing the GH #3 "scroll past and
                // come back, cell is empty" regression. This line +
                // the "only insert on non-empty fetch" change in
                // `prefetchIfNeeded` together close the loop.
                guideStore.resetPrefetchCache()

                let activeServer = servers.first(where: { $0.isActive }) ?? servers.first
                let activeServerID = activeServer?.id.uuidString ?? "unknown"

                // Phase 0: load from persistent SwiftData cache (scoped to active
                // server so orphaned rows from a deleted server can't populate
                // the guide with mismatched channel IDs).
                let cacheIsFresh = await guideStore.loadFromCache(modelContext: modelContext, channels: channels, serverID: activeServerID)
                // Phase 1: seed from current-program data on channels (fills gaps)
                guideStore.seedFromChannels(channels)
                // Seed EPGCache so List-view card expansion is instant
                await guideStore.seedEPGCache(channels: channels, server: activeServer)

                // Phase 2: fetch from network only if cache is stale.
                // Also fetch if the cache has no future programs (e.g., fresh install with only
                // seedFromChannels data: only current programs, nothing upcoming).
                //
                // The previous form (`.values.flatMap { $0 }.contains { … }`)
                // eagerly allocated a flattened Array across every cached
                // program on the main thread; on the 97k-row torture-test
                // playlist that's a 15+ MB alloc and a ~2-3s hang per call.
                // The nested-contains form short-circuits twice: outer on
                // the first channel with any future program, inner on the
                // first future program in that channel. On a healthy EPG
                // cache this is effectively O(1).
                // A program that has NOT STARTED yet means genuine upcoming
                // schedule is cached. The previous `end > now+30min` test was
                // satisfied by the single still-airing program that
                // seedFromChannels seeds per channel, so a cache holding only
                // current programs (e.g. after a silent grid-fetch failure)
                // looked complete and the network refetch was skipped, leaving
                // the guide stuck on the now-playing show with everything in
                // the future blank. `start > now` excludes the airing program
                // and is true only when real future programming is present.
                let gateNow = Date()
                // Identity invariant (matches the orchestrator gate in
                // HomeView): only rows keyed to a channel the guide can
                // display count. Rows keyed to channels that no longer exist
                // are orphans, and a cache that does not match the current
                // channel identity is stale regardless of age; letting
                // orphans satisfy this guard skips the network while the
                // guide renders blank.
                let liveChannelIDs = Set(channels.map(\.id))
                let hasFuturePrograms = guideStore.programs.contains { channelID, progs in
                    liveChannelIDs.contains(channelID) && progs.contains { $0.start > gateNow }
                }
                guard !cacheIsFresh || !hasFuturePrograms else {
                    debugLog("📺 EPG cache is fresh with future programs; skipping network fetch")
                    return
                }
                // A channel-set change (group pick, search) while a fetch for this
                // playlist is running or already completed: the channels on screen
                // have future programs, so nothing is fetched again.
                if hasFuturePrograms,
                   guideStore.isLoading || guideStore.lastCompletedFetch?.serverID == activeServerID {
                    debugLog("📺 EPG: channel set changed (\(channels.count) rows) with future programs and a guide fetch \(guideStore.isLoading ? "running" : "completed"); skipping network fetch")
                    // What the completed fetch and its window walk loaded is still
                    // persisted here, as the refetch used to do (a no-op when the
                    // guide is unchanged since the last save).
                    if !guideStore.isLoading { guideStore.saveToCache(modelContext: modelContext, serverID: activeServerID) }
                    return
                }
                channelStore.isEPGLoading = true
                await guideStore.fetchUpcoming(channels: channels, servers: servers)
                // Save fetched data to persistent cache
                let serverID = activeServer?.id.uuidString ?? "unknown"
                guideStore.saveToCache(modelContext: modelContext, serverID: serverID)
                // Re-seed EPGCache with freshly fetched data
                await guideStore.seedEPGCache(channels: channels, server: activeServer)
                channelStore.isEPGLoading = false
            }
            // When MainTabView's loadAllEPG() finishes, re-seed guide from EPGCache
            .onChange(of: channelStore.isEPGLoading) { wasLoading, isLoading in
                if wasLoading && !isLoading && !channels.isEmpty {
                    let activeServer = servers.first(where: { $0.isActive }) ?? servers.first
                    guideStore.seedFromChannels(channels)
                    Task {
                        await guideStore.seedEPGCache(channels: channels, server: activeServer)
                    }
                }
            }
    }

    /// Body shell that swaps the staging-banner placement strategy
    /// per platform. iOS pins the banner via `safeAreaInset(edge:
    /// .top)` so it stays above the scrolling guide content. tvOS
    /// places the banner as a sibling of `guideContent` in a `VStack`
    /// so the focus engine's spatial search routes from the topmost
    /// guide row up into the banner buttons. (`safeAreaInset` on
    /// tvOS doesn't reliably participate in focus traversal, which
    /// was the symptom Freyguy1975 reported in v1.7.2: he could SEE
    /// the Done button but couldn't D-pad to it.)
    @ViewBuilder
    private var bodyContent: some View {
        #if os(tvOS)
        ZStack {
            Color.appBackground.ignoresSafeArea()
            VStack(spacing: 0) {
                // Back to Guide: the background Multiview's banner takes
                // the staging banner's slot (they never coexist).
                MultiviewBackgroundBannerSlot()
                // Guide (Logan 2026-10-15): focus stays on the chosen cell
                // when Radio Mode starts; the banner is reachable with Up.
                RadioModeBannerSlot(takesFocusOnAppear: false)
                if staging.isStaging && !MultiviewBackgroundSession.shared.isActive {
                    stagingBanner
                }
                guideContent
            }
            stagingToastOverlay
        }
        #else
        // iPhone and iPad: the staging strip became the Multiview dock card
        // above the tab bar (HomeView, Logan 2026-10-06).
        ZStack {
            Color.appBackground.ignoresSafeArea()
            guideContent
            stagingToastOverlay
        }
        #endif
    }

    /// Staging-mode toast bottom-center. Sits in the ZStack rather
    /// than as a sibling modifier so it floats above the guide grid
    /// (including the horizontal ScrollView contents) while staying
    /// out of the way of the time header and channel column.
    @ViewBuilder
    private var stagingToastOverlay: some View {
        if let msg = stagingToast {
            VStack {
                Spacer()
                stagingToastView(msg)
                    .padding(.bottom, 32)
            }
            .transition(.opacity)
        }
    }

    // MARK: - Horizontal Scroll State
    // Manual horizontal offset, only changes when user explicitly scrolls (drag/swipe).
    // Focus changes do NOT cause horizontal movement.
    // Initial value positions "now" at the left edge of the visible area.
    // The literal defaults assume the legacy 1h-back window; the guide's
    // .onAppear immediately re-lands on "now" using the real catch-up
    // history depth (hoursBack * pixelsPerHour), gated by
    // `didSetInitialGuideOffset` so later size changes don't re-jump.
    // The offset lives in `GuideHScroll` (iPad drag lag, 2026-10-07): only
    // small reader views read it, so a drag frame or release no longer
    // re-runs this body. `horizontalOffset` stays as the read/write name for
    // the event handlers; reading it in a body path would bring the
    // full-body re-render back, so body paths go through the readers.
    #if os(tvOS)
    @State private var hScroll = GuideHScroll(offset: -600, stepWidth: 300)  // -(hoursBack=1 * pixelsPerHour=600)
    #else
    @State private var hScroll = GuideHScroll(offset: -360, stepWidth: 180)  // -(hoursBack=1 * pixelsPerHour=360)
    #endif
    private var horizontalOffset: CGFloat {
        get { hScroll.offset }
        nonmutating set { hScroll.set(newValue) }
    }
    @State private var didSetInitialGuideOffset = false
    /// When focusedProgramID last changed: a Left whose engine move landed
    /// within the last quarter second is judged by its destination cell.

    /// Captured `horizontalOffset` at the start of an active drag
    /// gesture. `DragGesture.Value.translation` is cumulative from
    /// the gesture's start, so we need a baseline to add it to.
    /// `nil` = no drag in progress; any callback sets it on first
    /// frame and clears it on `.onEnded`.
    #if os(iOS)
    @State private var dragBaselineOffset: CGFloat? = nil
    /// True once the active drag moved the timeline (see the drag onEnded).
    @State private var dragIsHorizontal = false
    /// True when the current drag locked to the horizontal axis on its first event.
    @State private var dragAxisLocked = false
    /// Release speed (pt/s) below which a drag adds no momentum.
    private static let flickMinVelocity: CGFloat = 300
    /// Glide distance per pt/s of release speed: 0.99 / (1 - 0.99) / 1000.
    private static let flickDistancePerVelocity: CGFloat = 0.099
    #endif

    /// Maximum the user can scroll right (negative = content shifts left).
    /// Uses the visible program area width (screen minus channel column).
    @State private var visibleProgramWidth: CGFloat = 600
    private var maxHorizontalOffset: CGFloat {
        min(0, -(totalGridWidth - visibleProgramWidth))
    }

    // MARK: - Guide Content
    // Vertical ScrollView + LazyVStack for rows.
    // Horizontal position is driven by manual @State offset, not ScrollView,
    // so focus changes never cause horizontal jumps.
    private var guideContent: some View {
        GeometryReader { geo in
            // `ScrollViewReader` so the Menu-button handler on tvOS
            // (see HomeView → posts `.guideScrollToTop`) can jump the
            // guide back to the first channel. The `Color.clear`
            // anchor with `.id("guide.top")` is the first child of the
            // LazyVStack (above the ForEach), so `.scrollTo(..., anchor:
            // .top)` pins it to the top of the scroll viewport, i.e.
            // just below the fixed time-header bar (now a sibling above
            // the ScrollView, no longer a pinned section header), which
            // is exactly where the first channel row belongs.
            ScrollViewReader { proxy in
            VStack(spacing: 0) {
                // ── Fixed time header ──
                // Lifted OUT of the LazyVStack's pinned `Section` header.
                // tvOS 27's AttributeGraph aborts (precondition_failure,
                // input_value_ref_slow, 0 app frames) when the pinned-
                // section-header path reduces its DisplayList.Key /
                // LazyPreference during scroll-recycle layout, confirmed
                // on-device 2026-06-16 (3 identical .ips, guide-scroll under
                // cold-start load). A plain fixed bar above the ScrollView is
                // visually identical (it reads `horizontalOffset` so the time
                // strip stays synced with the program cells) and keeps that
                // machinery out of the scroll-recycle path entirely.
                guideTimeHeader(geoWidth: geo.size.width)

                ScrollView(.vertical, showsIndicators: false) {
                    LazyVStack(spacing: rowGap) {
                        Color.clear
                            .frame(height: 0)
                            .id("guide.top")
                        // Resolve the focus target once before the
                        // ForEach so the O(n) channels scan happens
                        // once per render pass rather than once per
                        // row. Each guideRow receives the pre-resolved
                        // value and does a single O(1) equality check.
                        let focusTargetID: String? = guideFocusTargetChannelID.flatMap { id in
                            channels.first(where: { $0.id == id })?.id
                        } ?? channels.first?.id
                        // Keyed by the channel id (Identifiable), not the
                        // stream URL, because the guide's focus + scroll
                        // restore targets rows by id (focusedChannelID,
                        // proxy.scrollTo(channelID)). The channel list is
                        // deduped by stream URL at load time, so these ids
                        // are unique even when a provider reuses a tvg-id
                        // across distinct channels.
                        ForEach(channels) { channel in
                            guideRow(for: channel, screenWidth: geo.size.width, focusTargetID: focusTargetID)
                        }
                        #if os(iOS)
                        // iPad bottom pill: the last row scrolls clear of it.
                        if PadTabPill.isActive {
                            Color.clear.frame(height: PadTabPill.clearanceUnderSafeArea)
                        }
                        #endif
                    }
                    .overlay(alignment: .topLeading) {
                        // The overlay spans the whole stack, which on iPad
                        // includes the bottom-pill clearance spacer: with a
                        // one-row group the now line ran down that empty
                        // space (Logan 2026-10-12). Stop it at the rows.
                        GeometryReader { stack in
                            TimelineView(.periodic(from: .now, by: 60)) { context in
                                GuideHOffsetReader(scroll: hScroll) { liveOffset in
                                    timeIndicatorLine(screenWidth: geo.size.width, now: context.date,
                                                      offset: liveOffset)
                                        .allowsHitTesting(false)
                                }
                            }
                            .frame(height: max(0, stack.size.height - guideRowsBottomClearance),
                                   alignment: .top)
                        }
                    }
                }
                #if os(iOS)
                // GH #20 (Android parity): auto-hide the iPhone tab bar on
                // vertical guide scroll. Direction-based (2026-07-12): hide
                // on a deliberate downward scroll, full bar back on any
                // upward scroll (TabBarScrollTracker); only vertical offset
                // is observed so timeline scrubbing can't toggle the bar.
                .onScrollGeometryChange(for: CGFloat.self) { scrollGeo in
                    scrollGeo.contentOffset.y
                } action: { oldY, y in
                    // iPad: the bottom pill never collapses and the system
                    // bar is hidden, so a toggle here only re-rendered the
                    // whole guide body inside an animated transaction on
                    // every scroll direction change (iPad lag, 2026-10-04).
                    guard usesPhoneLiveTVLayout, !PadTabPill.isActive else { return }
                    if let hidden = tabBarTracker.update(oldY: oldY, newY: y,
                                                         hidden: guideTabBarHidden) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            guideTabBarHidden = hidden
                        }
                    }
                }
                .scrollAwayTabBar(collapsed: guideTabBarHidden)
                // iPad blank guide after a group pick (Logan 2026-10-04,
                // ipad_nfl.log 20:12:17): the rows WERE rebuilt (GuideChannelRow
                // bodies ran) but the vertical offset kept from the previous,
                // longer group sat past the end of the new, shorter one, so
                // the LazyVStack had no row inside the viewport (live rows 0)
                // until another group reset it. A changed channel set now
                // always lands the rows at the top.
                .onChange(of: channelSetKey) { _, _ in
                    debugLog("[GUIDE] channel set changed: rows=\(channels.count) first=\(channels.first?.name ?? "none")")
                    scrollChannelRowsToTop(proxy)
                }
                #elseif os(tvOS)
                // Apple TV blank guide after a group pick (Logan 2026-10-05,
                // atv 20:14:24 NFL): same defect as the iPad fix above. The
                // vertical offset from the longer previous group sat past the
                // end of the new one (rows evaluated, live rows 0), so focus
                // fell to the clock cell and the hero kept the old channel.
                // A changed channel set lands the rows at the top; the
                // sidebar-dismiss handler then focuses the first row.
                .onChange(of: channelSetKey) { _, _ in
                    debugLog("[GUIDE] channel set changed: rows=\(channels.count) first=\(channels.first?.name ?? "none")")
                    proxy.scrollTo("guide.top", anchor: .top)
                }
                #endif
            .clipped()
            #if os(iOS)
            // iOS 26: the Guide is now shown on iPhone too, and it was missing
            // the tab-bar treatment the List already has. Without it the hard
            // bottom scroll-edge effect paints an opaque platter behind the
            // floating tab bar (the "solid bar" regression). Same fix as
            // ChannelListView: hide the bottom scroll-edge effect so guide rows
            // sit cleanly under the floating bar. The container already extends
            // under the bar via .ignoresSafeArea(.bottom) above.
            .aerioContentUnderTabBar()
            #endif
            .onAppear {
                    visibleProgramWidth = geo.size.width - channelColumnWidth
                    hScroll.setStepWidth(pixelsPerHour / 2)
                // Audit #50: seed the guide-cell recording markers so the red
                // "set to record" dot renders on first guide open, before any
                // recording mutation or reconcile has refreshed the snapshot.
                RecordingCoordinator.shared.refreshGuideRecordingMarkers(modelContext: modelContext)
                // Task #185: anchor "now" left-aligned (15-min lead) fresh
                // from the wall clock on EVERY appear when the timeline is
                // stale. The old one-shot `-hoursBack * pixelsPerHour` was
                // computed against the view's BUILD time and never refreshed,
                // so a guide revisited hours later opened that far in the
                // past (the "sometimes launches wrong" report - it tracked
                // how long the view had been alive). First appear anchors
                // unanimated before first paint; re-appears only correct
                // when the timeline drifted from now (a user mid-browse
                // within the slop is left alone).
                if !didSetInitialGuideOffset {
                    didSetInitialGuideOffset = true
                    reAnchorTimelineToNow(animated: false)
                } else if timelineIsAwayFromNow() {
                    reAnchorTimelineToNow(animated: false)
                }
                logVisibleWindow(offset: horizontalOffset, reason: "appear")
            }
            .onChange(of: geo.size.width) { _, w in
                visibleProgramWidth = w - channelColumnWidth
                // A wider grid (Shift guide sidebar closing) has less room to
                // scroll: pull an offset past the new end back in, unanimated.
                if horizontalOffset < maxHorizontalOffset { horizontalOffset = maxHorizontalOffset }
            }
            // Jump-to-day (Logan 2026-09-06): scrolling back until the now
            // line is on screen ends the jump on its own; the clock returns
            // to the live time and the grid width settles back.
            .background(GuideHOffsetReader(scroll: hScroll) { liveOffset in
                Color.clear.onChange(of: liveOffset) { _, offset in
                // Page the next cached day in before the user scrolls onto it
                // (the resident map holds today plus or minus a day; see
                // `GuideStore.residentForwardSeconds`).
                let visibleEnd = windowStart.addingTimeInterval(
                    Double(-offset + visibleProgramWidth) / Double(pixelsPerHour) * 3600)
                Task { await guideStore.ensureResidentRange(through: visibleEnd.addingTimeInterval(GuideStore.residentPagePadding)) }
                guard jumpTarget != nil, -offset <= xOffset(for: Date()) else { return }
                debugLog("[GUIDE] jump ended: scrolled back to now")
                jumpTarget = nil
                }
            })
            #if os(iOS)
            // iOS-only: `guideScale` (the Settings -> Appearance -> Display
            // Scale -> Guide slider) exists only on iOS; the tvOS guide uses
            // fixed sizing and has no scale slider, so there is nothing to
            // re-anchor there. When the scale changes, pixelsPerHour changes but
            // horizontalOffset (points) does NOT, so the same offset now maps to
            // a different wall-clock time and the grid can jump into an empty
            // window and blank (the Android TV report, same code shape here).
            // Re-anchor to "now" at the new scale, clamped to the valid range.
            // This guide has no live pinch, so guideScale only changes from the
            // discrete slider and this never fights a gesture.
            .onChange(of: guideScale) { _, _ in
                hScroll.setStepWidth(pixelsPerHour / 2)
                horizontalOffset = min(0, max(maxHorizontalOffset, -CGFloat(hoursBack) * pixelsPerHour))
            }
            #endif
            #if os(iOS)
            // Horizontal drag for scrubbing the guide timeline.
            // Uses `.simultaneousGesture` so it coexists with the
            // outer `ScrollView(.vertical)`'s internal pan, the
            // earlier approach (`HorizontalPanGestureView`, a
            // `PassthroughView` + `UIPanGestureRecognizer` overlay)
            // had been silently broken on iPad: `PassthroughView`'s
            // `hitTest` returned nil on every touch, which in turn
            // prevented UIKit from routing touches to the attached
            // pan recognizer. The bug was invisible when
            // `hoursForward` was hardcoded to 3 because there was
            // almost nothing to scroll to, but became obvious once
            // the grid grew to 36+ hours via the Settings picker.
            //
            // We keep `abs(width) > abs(height)` filtering so a
            // primarily-vertical drag (row scrolling) doesn't steal
            // the horizontal offset, and `.simultaneousGesture`
            // explicitly tells SwiftUI not to race this against
            // ScrollView's own pan, both fire in parallel.
            .simultaneousGesture(
                DragGesture(minimumDistance: 10)
                    .onChanged { value in
                        // Direction lock (Logan 2026-10-08, iPad: a vertical
                        // row scroll with a slight angle moved the timeline):
                        // the first event past the threshold decides the axis
                        // for the whole gesture. A drag that starts vertical
                        // never touches the timeline, whatever later events do.
                        if dragBaselineOffset == nil {
                            dragBaselineOffset = horizontalOffset
                            dragAxisLocked = abs(value.translation.width) > abs(value.translation.height) * 1.5
                        }
                        guard dragAxisLocked, let base = dragBaselineOffset else { return }
                        dragIsHorizontal = true
                        let target = base + value.translation.width
                        horizontalOffset = min(0, max(maxHorizontalOffset, target))
                    }
                    .onEnded { value in
                        let dragEndStart = CFAbsoluteTimeGetCurrent()
                        // Names the render turn this release causes in the
                        // [HANG] line instead of a bare "main runloop turn".
                        MainThreadWatchdog.shared.notePublish("guide drag end")
                        let wasHorizontal = dragIsHorizontal
                        dragBaselineOffset = nil
                        dragIsHorizontal = false
                        dragAxisLocked = false
                        // A vertical row scroll never moves the timeline on
                        // release (its predicted width used to be applied).
                        guard wasHorizontal else { return }
                        // Release momentum (iPad, Logan 2026-10-08: "Works
                        // until I release and then it snaps"). The full
                        // `predictedEndTranslation` was applied in a fixed
                        // 0.25 s ease-out, so even a slow release threw the
                        // grid 580 to 860 pt. Now: the finger's position is
                        // kept, momentum comes from the release velocity
                        // with a fast deceleration (rate 0.99 per ms, the
                        // UIScrollView .fast rate: distance = v * 0.099),
                        // capped at one viewport width, and slow releases
                        // add none.
                        let velocity = value.velocity.width
                        let released = horizontalOffset
                        var momentum: CGFloat = 0
                        if abs(velocity) >= Self.flickMinVelocity {
                            let cap = max(1, UIScreen.main.bounds.width - channelColumnWidth)
                            momentum = min(cap, max(-cap, velocity * Self.flickDistancePerVelocity))
                        }
                        let landed = min(0, max(maxHorizontalOffset, released + momentum))
                        let travel = Int(abs(landed - released))
                        if abs(landed - released) < 8 {
                            // Stops exactly where the finger let go.
                            if landed != released { horizontalOffset = landed }
                        } else {
                            // Ease-out whose initial slope is 4x the mean
                            // speed (control point 0.25,1), so the glide
                            // starts at the release velocity: T = 4d / v.
                            let duration = min(0.9, max(0.2, Double(4 * abs(landed - released) / max(1, abs(velocity)))))
                            hScroll.nextChangeAnimation = duration
                            withAnimation(.timingCurve(0.25, 1, 0.5, 1, duration: duration)) {
                                horizontalOffset = landed
                            }
                        }
                        logVisibleWindow(offset: landed, reason: "drag end")
                        GuideDragEndCost.measure(start: dragEndStart, travel: travel)
                    }
            )
            #endif
            #if os(tvOS)
            // iOS #66 (knmplace): channel up/down page the guide. The Siri
            // Remote has no channel buttons, but tvOS maps the channel keys
            // of CEC-bridged TV remotes to .pageUp/.pageDown presses
            // (tvOS 14.3+), so this serves every "I use my TV's remote"
            // setup. Window-level catcher because the presses route to the
            // focused cell, not to any ancestor this background could own.
            .background(pagePressCatcher(proxy: proxy))
            .onMoveCommand { handleGuideMoveCommand($0) }
            // Task #185: vertical corrective snap. UP/DOWN still move focus via
            // the system focus engine, but the engine picks by raw geometry
            // (widest overlap with the outgoing cell), which drifts the column
            // - most visibly landing on programmes that ENDED hours ago when
            // the outgoing cell was long. When focus lands on a DIFFERENT
            // channel and the landed cell does not contain the viewport anchor
            // column, snap to the cell that does. Same-channel changes (our
            // own snaps/restores/pans) are ignored so this can never loop.
            .onChange(of: focusedChannelID) { _, newValue in
                GuideGridSignal.shared.gridHasFocus = newValue != nil || focusedProgramID != nil
            }
            .onChange(of: focusedProgramID) { oldValue, newValue in
                GuideGridSignal.shared.gridHasFocus = newValue != nil || focusedChannelID != nil
                focusScratch.lastFocusChangeAt = Date()
                focusScratch.previousFocusedProgramID = oldValue
                if focusScratch.focusHistory.isEmpty { focusScratch.focusBeforeHistory = oldValue }
                focusScratch.focusHistory.append((at: Date(), pid: newValue))
                if focusScratch.focusHistory.count > 12 {
                    focusScratch.focusBeforeHistory = focusScratch.focusHistory.removeFirst().pid
                }
                guard let pid = newValue else { focusScratch.lastFocusedChannel = nil; return }
                let chID = channelID(ofProgram: pid)
                debugLog("[FOCUS] guide cell row=\(chID.flatMap { c in channels.firstIndex(where: { $0.id == c }) }.map(String.init) ?? "?") pid=\(pid)")
                // Focus landed somewhere other than the pending column snap's
                // target: the user moved on (a held or fast Down/Up, a page
                // move, a jump). Stop that snap so it cannot pull focus back.
                if let snapTarget = focusScratch.columnSnapTarget, snapTarget != pid {
                    focusScratch.columnSnapTask?.cancel()
                    focusScratch.columnSnapTask = nil
                    focusScratch.columnSnapTarget = nil
                    debugLog("🧭 [GuideFocus] column snap stood down: focus moved on to \(pid)")
                }
                #if os(tvOS)
                // Channel Preview: report from the guide's own focus binding,
                // which changes only after the engine has settled. Reporting
                // from the cell's isFocused re-rendered the guide mid-move and
                // SwiftUI re-applied the stale focus id: every Right in a wide
                // cell bounced back 200 ms later (trace 2026-09-05 13:45).
                // Reported for the cell focus will SETTLE on: when the column
                // snap below is about to move focus, the banner goes straight
                // to the snap target instead of flashing the off-screen cell
                // the engine landed on (recording 2026-09-05 15:18).
                let reportPreview: @MainActor (String) -> Void = { id in
                    Slow.time("focus.reportPreview") {
                        guard previewMode, let chID,
                              let prog = guideStore.programs[chID]?.first(where: { $0.id == id }),
                              let ch = channels.first(where: { $0.id == chID }) else { return }
                        GuidePreviewState.shared.set(prog, ch)
                    }
                }
                #endif
                defer { focusScratch.lastFocusedChannel = chID }
                guard let chID,
                      let previous = focusScratch.lastFocusedChannel,
                      previous != chID,
                      !focusScratch.verticalSnapInFlight else {
                    #if os(tvOS)
                    reportPreview(pid)
                    #endif
                    return
                }
                let anchor = viewportAnchorTime
                let progs = guideStore.programs[chID] ?? []
                LiveCensus.noteScan(progs.count)
                guard let landed = Slow.time("focus.landedLookup", { progs.first(where: { $0.id == pid }) })
                else { return }
                // Engine already picked the anchor-column cell: nothing to do.
                if landed.start <= anchor && anchor < landed.end {
                    #if os(tvOS)
                    reportPreview(pid)
                    #endif
                    return
                }
                guard let target = Slow.time("focus.anchorLookup", {
                          programID(forChannel: chID, containing: anchor)
                      }), target != pid else {
                    #if os(tvOS)
                    reportPreview(pid)
                    #endif
                    return
                }
                #if os(tvOS)
                reportPreview(target)
                #endif
                debugLog("🧭 [GuideFocus] column snap ch=\(chID) landed=\(landed.start) -> anchor cell")
                // A single write can be dropped while the row is still laying
                // out, so the snap retries, but ONLY while focus still sits on
                // the cell the engine landed on. The old loop retried whenever
                // focus was not on the target, which could not tell a dropped
                // write from the user having moved on: during a held or fast
                // Down it wrote the target back up to 240 ms later and focus
                // jumped up a row or two, and its in-flight flag skipped the
                // snap for every row passed meanwhile (JCBird1012 video,
                // 2026-11-05). Now each landing gets its own snap, and a later
                // landing cancels this one (see the top of this handler).
                let landedID = pid
                focusScratch.columnSnapTarget = target
                focusScratch.columnSnapTask = Task { @MainActor in
                    defer {
                        // A superseding landing owns the fields now.
                        if !Task.isCancelled {
                            focusScratch.columnSnapTask = nil
                            focusScratch.columnSnapTarget = nil
                        }
                    }
                    for attempt in 0..<4 {
                        if Task.isCancelled { return }
                        guard focusedProgramID == landedID else {
                            debugLog("🧭 [GuideFocus] column snap stopped: focus is on \(focusedProgramID ?? "nil"), not the landed cell (attempt \(attempt))")
                            return
                        }
                        Slow.time("focus.columnSnapWrite") { focusedProgramID = target }
                        try? await Task.sleep(nanoseconds: 60_000_000)
                        if Task.isCancelled { return }
                        if focusedProgramID == target {
                            if attempt > 0 { debugLog("🧭 [GuideFocus] column snap landed on attempt \(attempt)") }
                            return
                        }
                    }
                    debugLog("🧭 [GuideFocus] column snap gave up after 4 writes, focus=\(focusedProgramID ?? "nil")")
                }
            }
            #endif
            .onReceive(NotificationCenter.default.publisher(for: .guideRightHoldBegan)) { _ in
                #if os(tvOS)
                guard GuideGridSignal.shared.gridHasFocus else {
                    debugLog("[PRESS] guide hold-Right ignored: focus outside the grid")
                    return
                }
                // The hold owns this press: the deferred short step is dropped.
                focusScratch.pendingRightStep = false
                // Freeze the EPG timeline for the duration of the close-mini hold.
                // A safety backstop clears the pin if the release event is missed.
                rightHoldPinningTimeline = true
                // The hold's action (Close mini / Radio Mode Stop) owns the
                // rest of this press: every further Right is swallowed until
                // key-up (the guide-open "held from before" veto, reused),
                // and focus returns to where the hold began (Apple TV
                // 2026-10-13: three more RIGHT moves after the stop).
                // Origin = the cell focused at the RIGHT press-down, not at
                // the threshold (a repeat may have moved focus in between).
                let downAt = GuideArrowPressEdges.downAt["RIGHT"] ?? Date()
                rightHoldOriginPID = focusScratch.focusedProgram(at: downAt, fallback: focusedProgramID)
                GuideArrowPressEdges.guideOpenedAt = Date()
                debugLog("[PRESS] guide hold-Right: swallowing Right until release origin=\(rightHoldOriginPID ?? "nil") (at press-down) nowFocused=\(focusedProgramID ?? "nil")")
                if let origin = rightHoldOriginPID, focusedProgramID != origin {
                    focusedProgramID = origin
                }
                // The hold's press-down already scrolled one step before
                // recognition; put the timeline back where it was.
                if let restore = focusScratch.preRightStepOffset {
                    withAnimation(.easeOut(duration: 0.3)) { horizontalOffset = restore }
                    focusScratch.preRightStepOffset = nil
                    // The pre-recognition step already RETARGETED focus one
                    // column right; putting the offset back without moving
                    // focus left the focused cell visibly walked to the right
                    // (Logan 2026-08-12). Re-anchor focus to the restored
                    // viewport as well.
                    retargetFocusToViewportColumn()
                }
                rightHoldSafetyTask?.cancel()
                rightHoldSafetyTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    if !Task.isCancelled { rightHoldPinningTimeline = false }
                }
                #endif
            }
            // One receiver for both Right release notifications (a second
            // `.onReceive` in this chain pushes the type-checker past its
            // budget): the hold's release unpins the timeline; a short press's
            // release performs the step that was deferred on press-down.
            .onReceive(rightReleasePublisher) { note in
                #if os(tvOS)
                if note.name == .radioModeDidStart {
                    captureRadioOrigin()
                } else if note.name == .guideRadioStopFocusCapture {
                    // First Menu of a double: overrides the start origin
                    // only when a grid cell really has focus (often the
                    // banner does).
                    if let pid = focusedProgramID {
                        focusScratch.radioStopOriginPID = pid
                        focusScratch.radioStopOriginChannel = channelID(ofProgram: pid)
                        debugLog("[FOCUS] radio origin captured at first Menu -> \(pid)")
                    }
                } else if note.name == .radioModeDidStop {
                    restoreFocusAfterRadioStop(reason: (note.userInfo?["reason"] as? String) ?? "unknown")
                } else if note.name == .guideRightHoldEnded {
                    rightHoldPinningTimeline = false
                    rightHoldSafetyTask?.cancel()
                    rightHoldSafetyTask = nil
                    if let origin = rightHoldOriginPID, focusedProgramID != origin {
                        debugLog("[PRESS] guide hold-Right released: focus back to origin=\(origin)")
                        focusedProgramID = origin
                    }
                    rightHoldOriginPID = nil
                } else if focusScratch.pendingRightStep {
                    focusScratch.pendingRightStep = false
                    let dest = focusScratch.pendingRightDestPID
                    focusScratch.pendingRightDestPID = nil
                    if !rightHoldPinningTimeline { performRightStep(destinationPID: dest) }
                }
                #endif
            }
            // Hold Right to close the corner mini-player. The detector was
            // wired into the LIST view only; the Guide (where tvOS users
            // actually live) merely LISTENED for the pinning notifications
            // and never armed it, so hold-Right did nothing here (ATV
            // field report: "can't stop playback"). Isolated in a wrapper
            // view so this perf-sensitive body does not re-render on
            // every NowPlayingManager publish.
            .background(GuideMiniCloseRightHoldArm())
            .fullScreenCover(item: $playingCatchup) { pb in
                // Catch-up playback: the recordings-pattern presentation.
                // PlayerSession.exit() already silenced any live session
                // before this cover was set, so exactly one player runs.
                PlayerView(
                    urls: [pb.url],
                    title: pb.title,
                    headers: pb.headers,
                    isLive: false,
                    isDVR: false,
                    catchup: pb
                )
            }
            .alert(catchupErrorTitle,
                   isPresented: catchupErrorAlertPresented) {
                Button("OK", role: .cancel) { catchupErrorMessage = nil }
            } message: {
                Text(catchupErrorMessage ?? "")
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .guideScrollToTop)
            ) { _ in
                #if os(tvOS)
                // Menu on the guide = jump focus to the very top channel.
                // resetFocus alone does NOT honor prefersDefaultFocus in this
                // grid (it lands on whatever row is topmost-realized after the
                // scroll, e.g. ch16 instead of ch1), so we drive the
                // @FocusState target directly: instant-scroll the top row into
                // view to realize it, then re-assert focusedChannelID until the
                // engine accepts it (a single write is dropped while the row is
                // still laying out). The readback log shows what actually stuck.
                // Task #185: the same press also restores a wandered timeline
                // to left-aligned now - "return to top channel" with the axis
                // still hours in the future was useless. This keeps the sacred
                // Menu semantics (top channel) and completes the home position.
                // Focus the top of the guide. Channel-column cells are non-
                // focusable on tvOS, so we focus the top row's drawn cell: its
                // program in view, or its empty-row cell when it has no guide
                // data in view (`jumpFocusTarget`, picked once the timeline is
                // re-anchored). The old target scanned down for a row with
                // data and could pick a cell no row draws (a program hours
                // before the visible window), so focus went nowhere (#125
                // simulator: "assert(top) ... got=nil"). The viewport stays
                // pinned to guide.top so channel 1 is the topmost visible row.
                // `target` is the top row's airing program, when it has one.
                let target = channels.first.flatMap { programID(forChannel: $0.id, containing: Date()) }
                // Apple TV trace 2026-11-06 14:15:12: with the timeline a few
                // minutes in the past (under the half-hour re-anchor slop) the
                // viewport anchor column sat in the PREVIOUS program of the top
                // channel. Landing on the current program is a channel change,
                // so the column snap in onChange(of: focusedProgramID) pulled
                // focus to that previous cell while this loop pushed it back:
                // focus flipped between the two cells every ~35 ms for 300 ms.
                // Two fixes: the jump re-anchors to now whenever the anchor
                // column would miss the target cell (the home position is
                // "top channel, current program, now at the left"), and the
                // snap stands down for the whole jump (verticalSnapInFlight),
                // so the current program is the only writer of focus.
                let anchorMissesTarget: Bool = {
                    guard let target, let chID = channelID(ofProgram: target),
                          let prog = guideStore.programs[chID]?.first(where: { $0.id == target }) else { return false }
                    let anchor = viewportAnchorTime
                    return !(prog.start <= anchor && anchor < prog.end)
                }()
                if timelineIsAwayFromNow() || anchorMissesTarget {
                    debugLog("🧭 [GuideFocus] scrollToTop(epg) re-anchor timeline to now (away=\(timelineIsAwayFromNow()) anchorMissesTarget=\(anchorMissesTarget))")
                    reAnchorTimelineToNow()
                }
                if scrollToTopTask != nil { debugLog("🧭 [GuideFocus] scrollToTop(epg) superseding prior jump task") }
                scrollToTopTask?.cancel()
                // A channel-number or search jump still re-asserting its row
                // would pull focus back down. The newest jump wins.
                focusScratch.guideJumpTask?.cancel()
                let startedAt = Date()
                scrollToTopTask = Task { @MainActor in
                    defer { focusScratch.endVerticalSnapIfLive() }
                    guard let topID = channels.first?.id else {
                        proxy.scrollTo("guide.top", anchor: .top); return
                    }
                    // The re-anchor above has already set the timeline, so
                    // this sees the row as it will draw.
                    let focusTarget = jumpFocusTarget(forChannel: topID, at: Date())
                    debugLog("🧭 [GuideFocus] scrollToTop(epg) → \(focusTarget) count=\(channels.count)")
                    focusScratch.verticalSnapInFlight = true
                    focusScratch.columnSnapTask?.cancel()
                    focusScratch.columnSnapTask = nil
                    focusScratch.columnSnapTarget = nil
                    _ = await assertJumpFocus(focusTarget, label: "assert(top)", since: startedAt) {
                        proxy.scrollTo("guide.top", anchor: .top)
                    }
                    // The focus engine reveal-scrolls the freshly focused cell
                    // and can stop a row short of the absolute top, leaving the
                    // first channel hidden just above the viewport. Let the
                    // engine settle, then force the top so ch1 is the topmost
                    // visible row. Not after the user moved: that would scroll
                    // their row away.
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    if Task.isCancelled || userMovedSince(startedAt) { return }
                    proxy.scrollTo("guide.top", anchor: .top)
                    debugLog("🧭 [GuideFocus] scrollToTop(epg) final force-top, focus=\(focusedProgramID ?? "nil")")
                    scrollToTopTask = nil
                }
                #else
                scrollChannelRowsToTop(proxy)
                #endif
            }
            #if os(iOS)
            // Tapping the Live TV tab while already on it: channel rows go
            // back to the top. The timeline is left where it is - there is no
            // reset-to-now on the iOS guide, and the hours the user scrolled
            // to are not "a pushed page" to come back from.
            .onReceive(
                NotificationCenter.default.publisher(for: .aerioTabReselected)
            ) { note in
                guard (note.userInfo?["tab"] as? String) == AppTab.liveTV.rawValue else { return }
                scrollChannelRowsToTop(proxy)
            }
            #endif
            #if os(tvOS)
            // Remote Control #196: mapped guide actions posted by
            // GuideRemoteDispatch (hold-Left / hold-Right / hold-Select
            // handlers). Receivers ride a background child - even three
            // slim modifiers appended directly pushed this already-huge
            // body over the type-checker's budget.
            .background(guideRemoteReceivers(proxy: proxy))
            #endif
            // EPG-search jump: consume a pending guide target (set by
            // SearchView) and scroll to that channel + program time.
            // Warm path (guide already on screen) and cold path (guide
            // just mounted / channels just loaded) both route through
            // the same idempotent, guarded consume.
            .onReceive(NotificationCenter.default.publisher(for: .aerioJumpToGuideProgram)) { _ in
                consumePendingGuideJump(proxy: proxy)
            }
            .task(id: channels.count) {
                consumePendingGuideJump(proxy: proxy)
            }
            #if os(tvOS)
            .focusScope(guideFocusNS)
            .onReceive(
                NotificationCenter.default.publisher(for: .forceGuideFocus)
            ) { _ in
                // All work runs on the main actor so @MainActor-
                // isolated singletons (MultiviewStore, NowPlayingManager)
                // and @State mutations are accessed safely regardless
                // of which thread NotificationCenter delivers on.
                if focusRestoreTask != nil { debugLog("🧭 [GuideFocus] superseding prior restore task") }
                focusRestoreTask?.cancel()
                focusRestoreTask = Task { @MainActor in
                    // TEST (branch test/avplayer-hls-engine): the native
                    // AVPlayer cover keeps PlayerSession.mode at .idle,
                    // so without this guard the guide's focus restore
                    // would steal focus from the presented cover (the
                    // delayed resetFocus below lands AFTER the cover
                    // presents), leaving the remote driving the guide
                    // behind fullscreen video.
                    guard PlayerSession.shared.nativeHLSItem == nil else {
                        debugLog("[GuideFocus] forceGuideFocus suppressed (native player presented)")
                        return
                    }
                    // Resolve target: use the last-added multiview tile
                    // (keyed by addedAt, not array order which can change
                    // via drag-rearrange), then fall back to the single-
                    // stream playing item, then nil for the top row.
                    let mvLastID = MultiviewStore.shared.tiles
                        .max(by: { $0.addedAt < $1.addedAt })?.item.id
                    let singleID = NowPlayingManager.shared.playingItem?.id
                    // Full exit (double Back, catch-up exit) clears playingItem
                    // before this runs; the breadcrumb still names the channel
                    // that was on screen, so focus returns there, not row 0.
                    let lastID = NowPlayingManager.shared.lastPlayedChannelID
                    let candidateID = mvLastID ?? singleID ?? lastID
                    debugLog("[FOCUS] guide refocus requested (epg): mvLast=\(mvLastID ?? "nil") playing=\(singleID ?? "nil") last=\(lastID ?? "nil") focused=\(TVFocusTracer.focusedItemDescription())")
                    // No focus system while the scene is not active (Home /
                    // TV button): owe the refocus to the next scene-active
                    // instead of asserting into the void.
                    guard NowPlayingManager.sceneIsActive else {
                        NowPlayingManager.shared.guideRefocusOwed = true
                        NowPlayingManager.shared.endGuideRefocusHold()
                        debugLog("[FOCUS] guide refocus deferred (epg): scene not active")
                        return
                    }
                    // The 400ms delay covers the 350ms minimize spring
                    // animation; triggering during it lets tvOS ignore the
                    // reset because the mini tile's frame is still in flux.
                    // Full exit (nothing active): no minimize spring to wait out,
                    // so claim focus now, before tvOS settles on a default.
                    if NowPlayingManager.shared.isActive {
                        try? await Task.sleep(nanoseconds: 400_000_000)  // minimize spring
                    }
                    if Task.isCancelled { return }
                    // Never pull focus out from under a fullscreen player
                    // (expanded again, or a new tune, during the delay).
                    if NowPlayingManager.shared.isActive && !NowPlayingManager.shared.isMinimized {
                        NowPlayingManager.shared.endGuideRefocusHold()
                        debugLog("[FOCUS] guide refocus skipped (epg): player is fullscreen")
                        return
                    }
                    // Re-validate against the current (possibly filtered)
                    // channel list AFTER the delay, in case it changed.
                    let valid = candidateID.flatMap { id in
                        channels.first(where: { $0.id == id })?.id
                    }
                    guideFocusTargetChannelID = valid
                    debugLog("🧭 [GuideFocus] forceGuideFocus(epg) → mvLast=\(mvLastID ?? "nil") single=\(singleID ?? "nil") valid=\(valid ?? "nil") count=\(channels.count)")
                    guard let valid else {
                        NowPlayingManager.shared.catchupRefocusTarget = nil
                        resetFocus(in: guideFocusNS); return
                    }
                    // Focus the watched channel's PROGRAM cell (channel-column
                    // cells are non-focusable on tvOS). resolveFocusProgramID falls
                    // back to the nearest channel-with-guide-data if this one has
                    // none, so focus never bails to the List toggle. resetFocus
                    // first pulls focus off the minimized mini tile into the guide;
                    // then scroll the channel into view and re-assert focusedProgramID.
                    // Catch-up exit: the exact program cell that was played
                    // (same row, matching start) when it is still in the
                    // loaded window; otherwise the row's now cell.
                    let catchupTarget = NowPlayingManager.shared.catchupRefocusTarget
                    NowPlayingManager.shared.catchupRefocusTarget = nil
                    var catchupCellID: String?
                    if let ct = catchupTarget, ct.channelID == valid {
                        catchupCellID = guideStore.programs[valid]?
                            .first(where: { abs($0.start.timeIntervalSince(ct.start)) < 1 })?.id
                        debugLog("[FOCUS] guide refocus (epg): catch-up cell=\(catchupCellID ?? "nil, falling back to now cell")")
                    }
                    guard let target = catchupCellID ?? resolveFocusProgramID(preferringChannel: valid) else {
                        resetFocus(in: guideFocusNS); return
                    }
                    // Realize the target row BEFORE resetFocus: reset lands on
                    // the topmost realized cell, so resetting first produced a
                    // visible hop to the top and then a walk back down as the
                    // assert loop corrected it (Logan 2026-08-27, return from
                    // a retention Jump). With the row on screen,
                    // prefersDefaultFocus (guideFocusTargetChannelID) lets the
                    // reset land directly; the loop below is now a backstop.
                    proxy.scrollTo(valid, anchor: .center)
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    if Task.isCancelled { return }
                    resetFocus(in: guideFocusNS)
                    for attempt in 0..<8 {
                        if Task.isCancelled { return }
                        if !NowPlayingManager.sceneIsActive {
                            NowPlayingManager.shared.guideRefocusOwed = true
                            NowPlayingManager.shared.endGuideRefocusHold()
                            debugLog("[FOCUS] guide refocus deferred (epg): scene left active mid-assert")
                            return
                        }
                        proxy.scrollTo(valid, anchor: .center)
                        focusedProgramID = target
                        try? await Task.sleep(nanoseconds: 70_000_000)
                        debugLog("🧭 [GuideFocus] assert(return) attempt=\(attempt) set=\(target) got=\(focusedProgramID ?? "nil")")
                        if focusedProgramID == target { break }
                    }
                    NowPlayingManager.shared.endGuideRefocusHold()
                    debugLog("[FOCUS] guide refocus landed (epg): channel=\(valid) cell=\(target) state=\(focusedProgramID ?? "nil") engine=\(TVFocusTracer.focusedItemDescription())")
                    // Late steal guard: the container teardown / tab bar can
                    // re-seat focus after the assert loop (the Android TV
                    // symptom: cell focused, then the top bar within ~0.5 s).
                    // Watch for that and put focus back on the cell.
                    let landedAt = Date()
                    for check in [250, 600] as [UInt64] {
                        try? await Task.sleep(nanoseconds: check * 1_000_000)
                        if Task.isCancelled { return }
                        // Exactly two checks (250, 600 ms), never more. No
                        // focus system (scene not active, engine=nil) means
                        // nothing can act: stop, and owe it to scene-active.
                        guard NowPlayingManager.sceneIsActive, TVFocusTracer.engineHasFocus else {
                            if !NowPlayingManager.sceneIsActive { NowPlayingManager.shared.guideRefocusOwed = true }
                            debugLog("[FOCUS] guide refocus check +\(check)ms (epg): cannot act (sceneActive=\(NowPlayingManager.sceneIsActive) engine=nil); stopping")
                            return
                        }
                        let userMoved = TVFocusTracer.lastPressAt > landedAt
                        let stolen = !userMoved && (TVFocusTracer.focusIsOnTabBar() || focusedProgramID == nil)
                        debugLog("[FOCUS] guide refocus check +\(check)ms (epg): userMoved=\(userMoved) state=\(focusedProgramID ?? "nil") engine=\(TVFocusTracer.focusedItemDescription()) stolen=\(stolen)")
                        guard stolen else { continue }
                        if NowPlayingManager.shared.isActive && !NowPlayingManager.shared.isMinimized { return }
                        // Search owns focus while it is up (tvOS review
                        // 2026-11-05: "re-asserted (epg) ... stolen=true"
                        // pulled focus off the opened Search row).
                        if TVSearchOverlayState.shared.isUp {
                            debugLog("[FOCUS] guide refocus skipped (epg): search up")
                            return
                        }
                        for _ in 0..<6 {
                            if Task.isCancelled || !NowPlayingManager.sceneIsActive { return }
                            proxy.scrollTo(valid, anchor: .center)
                            focusedProgramID = target
                            try? await Task.sleep(nanoseconds: 70_000_000)
                            if focusedProgramID == target && !TVFocusTracer.focusIsOnTabBar() { break }
                        }
                        debugLog("[FOCUS] guide refocus re-asserted (epg): state=\(focusedProgramID ?? "nil") engine=\(TVFocusTracer.focusedItemDescription())")
                    }
                }
            }
            // Background round trip (Home / TV button, app switcher): record
            // the focused cell on the way out, land focus on the way back.
            .onReceive(
                NotificationCenter.default.publisher(for: .guideScenePhaseChanged)
            ) { note in
                handleGuideScenePhase(note, proxy: proxy)
            }
            // Docked group sidebar closed: re-assert focus onto the guide grid
            // (the cells became focusable again the same render pass) so Right /
            // Back never orphan focus onto the Live TV nav tab. Reuses the same
            // resetFocus + retry-assert loop as forceGuideFocus.
            .onReceive(
                NotificationCenter.default.publisher(for: .guideGroupSidebarDismissed)
            ) { note in
                let rebind = (note.userInfo?["rebind"] as? Bool) ?? false
                let returnID = note.userInfo?["returnID"] as? String
                Task { @MainActor in
                    // Let the pane tear down + the grid cells become focusable.
                    try? await Task.sleep(nanoseconds: 40_000_000)
                    // Group changed: make sure the first rows are realized in
                    // the LazyVStack before focusing one (an offset left past
                    // the end of a shorter group realizes no rows at all).
                    if rebind { proxy.scrollTo("guide.top", anchor: .top) }
                    // Unchanged group → restore the exact origin cell. Group
                    // changed → the origin cell is likely gone, so land on a
                    // fresh now-cell of the newly-filtered list (never the List
                    // toggle).
                    let target: String? = (!rebind ? returnID : nil)
                        ?? resolveFocusProgramID(preferringChannel: channels.first?.id)
                    guard let target else { resetFocus(in: guideFocusNS); return }
                    resetFocus(in: guideFocusNS)
                    for _ in 0..<8 {
                        focusedProgramID = target
                        try? await Task.sleep(nanoseconds: 70_000_000)
                        if focusedProgramID == target { break }
                    }
                }
            }
            #endif
            } // VStack (fixed time header + scrolling body)
            } // ScrollViewReader
        }
    }

    // MARK: - Guide Row (single channel)
    //
    // HStack layout on both tvOS and iPadOS/macOS. Before this change
    // the row was a `ZStack` with `programRow` extended to
    // `totalGridWidth` (~22,200 pt on tvOS, ~13,320 pt on iPad) and
    // offset via `.offset(x:)`, with `channelCell` drawn on top at
    // `zIndex(0.5)` with an opaque `Color.cardBackground`. Program
    // cells whose clamped start landed at `windowStart` (the common
    // case for currently-airing programs that began before the visible
    // scroll window) had their UIView frames extending *behind* the
    // opaque channel column. The tvOS focus engine and iPadOS click
    // routing both treated the occluded regions inconsistently: some
    // cells remained reachable (focus center happened to land clear of
    // the channel column), others disappeared from the focus graph
    // entirely. Specifically reported: a long-duration program
    // (3:00–5:30, overlapping the channel column) was unfocusable on
    // tvOS while a similar program on a different channel (3:00–5:00,
    // same clamped start and offset) worked, likely due to subtle
    // differences in how tvOS samples focus regions across rows in
    // the section.
    //
    // The HStack below mirrors the pinned `timeHeaderRow` structure at
    // line ~807: channel column and program area are siblings, never
    // overlapping. `programRow` still renders at `totalGridWidth` and
    // gets `.offset(x: horizontalOffset)` for the scroll effect, but
    // the enclosing `.frame(width: screenWidth - channelColumnWidth)
    // .clipped()` bounds its visible region so program cell UIViews
    // are always fully inside the program area and never collide with
    // the channel column's bounds. Focus / hit testing becomes
    // unambiguous.
    //
    // Note on the removed "overflow left over the channel column"
    // comment: the previous layout claimed focused cells could
    // overflow left, but no `zIndex(1)` was ever applied to focused
    // cells, they remained at the default `zIndex(0)`, under the
    // channel column's `zIndex(0.5)`. Any leftward overflow was
    // therefore invisible (covered by the opaque channel column),
    // which means this simplification loses no visible behaviour.
    @KeyedAppStorage(LogoCorners.guideStyleKey) private var railGuideStyleRaw = LogoCorners.guideStyleDefault
    @KeyedAppStorage(LogoCorners.guideColorsKey) private var railGuideColorsRaw = LogoCorners.guideColorsDefault
    private var guideIsBroadcast: Bool { GuideStyle(stored: railGuideStyleRaw) == .broadcast }
    @Environment(\.colorScheme) private var railColorScheme
    /// Channel column fill: Studio's rail layer, else the card color.
    private var guideRailBackground: Color {
        if let s = GuideStudioPalette.resolved(colors: railGuideColorsRaw, style: railGuideStyleRaw, isDark: railColorScheme == .dark) {
            return Color(s.rail)
        }
        return Color.cardBackground
    }

    /// Broadcast: one corner radius for the clock, rail and program tiles
    /// (the program cells' radius, under the same quarter-height cap).
    private var broadcastTileRadius: CGFloat {
        min(GuideStyle.broadcast.cellRadius ?? 0, rowHeight * LogoCorners.maxRadiusFraction)
    }
    /// Broadcast: the gutter between tiles side by side, kept on the trailing
    /// edge of the rail and clock tiles (and under the clock tile).
    private var broadcastGutter: CGFloat {
        #if os(tvOS)
        return cellGap
        #else
        return cellGap + GuideStyle.broadcast.cellGap
        #endif
    }
    /// Broadcast: what a rail tile leaves at its bottom on top of the row gap,
    /// so it lines up with the program tiles beside it.
    private var broadcastRailBottomInset: CGFloat {
        #if os(tvOS)
        return 0
        #else
        return GuideStyle.broadcast.cellGap
        #endif
    }
    /// Broadcast: a rounded rail-colored tile inset by the gutters.
    private func broadcastTile(bottomInset: CGFloat, highlight: Color = .clear) -> some View {
        let shape = RoundedRectangle(cornerRadius: broadcastTileRadius, style: .continuous)
        return ZStack {
            shape.fill(guideRailBackground)
            shape.fill(highlight)
        }
        .padding(.trailing, broadcastGutter)
        .padding(.bottom, bottomInset)
    }

    private func guideRow(for channel: ChannelDisplayItem, screenWidth: CGFloat, focusTargetID: String? = nil) -> some View {
        HStack(spacing: 0) {
            // Left: fixed-width channel column. Standalone UIView;
            // no overlap with program cells.
            channelCell(for: channel)
                .frame(width: channelColumnWidth, height: rowHeight)
                // Broadcast: a rounded tile with the program tiles' radius and
                // gutter, instead of a full-bleed column with an edge rule.
                .background(guideIsBroadcast ? Color.clear : guideRailBackground)
                .background {
                    if guideIsBroadcast { broadcastTile(bottomInset: broadcastRailBottomInset) }
                }
                .overlay(alignment: .trailing) {
                    if !guideIsBroadcast {
                        Rectangle().fill(Color.accentPrimary.opacity(0.2)).frame(width: 1)
                    }
                }
                #if os(iOS)
                .modifier(ChannelColumnDrawerDrag(onChanged: onChannelColumnDragChanged,
                                                  onEnded: onChannelColumnDragEnded))
                #endif
                #if os(tvOS)
                // Bind the channel cell (which contains a focusable
                // `GuideChannelButton` on tvOS) to the row-level
                // focus state. Normally left nil, used by the
                // `.forceGuideFocus` notification handler on the
                // outer ScrollView to claim focus from a minimized
                // mini player.
                .focused($focusedChannelID, equals: channel.id)
                // Mark the playing channel as the default-focus
                // target so `resetFocus(in: guideFocusNS)` lands
                // there. `focusTargetID` is resolved once before the
                // ForEach (O(n) total), so this comparison is O(1).
                .prefersDefaultFocus(
                    channel.id == focusTargetID,
                    in: guideFocusNS
                )
                #endif

            // Right: program area, clipped to exactly the visible
            // program-area width. `programRow` is still
            // `totalGridWidth` wide internally and `.offset` by
            // the horizontal scroll amount, but the outer `.frame`
            // + `.clipped()` bound its visible region so program
            // cell UIViews can no longer extend behind the
            // channel column sibling above.
            programRow(for: channel)
                .frame(width: totalGridWidth, height: rowHeight)
                .modifier(GuideHOffsetModifier(scroll: hScroll))
                .frame(width: max(0, screenWidth - channelColumnWidth),
                       height: rowHeight,
                       alignment: .leading)
                .clipped()
        }
        .frame(width: screenWidth, height: rowHeight, alignment: .leading)
        #if os(tvOS)
        .focusSection() // each row is a distinct focus region, Down always moves to the next row
        #endif
        .overlay(alignment: .bottom) {
            // Broadcast: the gutters between tiles separate the rows, so no
            // rule runs through them.
            if !guideIsBroadcast {
                Rectangle().fill(Color.accentPrimary.opacity(0.08)).frame(height: 1)
            }
        }
        .onAppear {
            LiveCensus.rowAppeared()
            guideStore.prefetchIfNeeded(channel: channel, servers: servers)
        }
        .onDisappear {
            LiveCensus.rowDisappeared()
            // Cancel the debounced (not-yet-fired) prefetch for this
            // row. If it hasn't slept past its 250ms timer yet, no
            // network request goes out, which is the whole point on
            // fast scrolls where rows flicker on and off screen
            // faster than a human could read them.
            guideStore.cancelPrefetch(channelID: channel.id)
        }
    }

    // MARK: - Channel Cell
    private func channelCell(for channel: ChannelDisplayItem) -> some View {
        GuideChannelButton(channel: channel, columnWidth: channelColumnWidth,
                           rowHeight: rowHeight, onSelect: onSelectChannel)
    }

    #if os(tvOS)
    /// The program id to focus for a channel: the now-airing program if
    /// known, else the first available. Program cells are the focusable
    /// elements, so restoring focus to a channel means focusing one of its
    /// program cells.
    private func focusTargetProgramID(forChannel channelID: String) -> String? {
        let progs = guideStore.programs[channelID] ?? []
        let now = Date()
        return (progs.first { $0.start <= now && now < $0.end } ?? progs.first)?.id
    }

    /// Scene-phase half of the guide focus model (tvOS). Leaving active saves
    /// the focused cell. Returning dumps the focus flags and, once the guide
    /// has rendered, either pays a refocus owed by a background player stop
    /// (`.forceGuideFocus`, the last channel's cell) or restores the saved
    /// cell. Both paths scroll the target row to center first, which also
    /// re-seats the vertical offset (the 2026-10-04 01:48 return drew one
    /// row: the offset had been driven by scrollTo calls made while the
    /// scene was in the background).
    private func handleGuideScenePhase(_ note: Notification, proxy: ScrollViewProxy) {
        let active = (note.userInfo?["active"] as? Bool) ?? false
        guard active else {
            if let pid = focusedProgramID { focusScratch.backgroundFocusedProgramID = pid }
            if focusRestoreTask != nil {
                focusRestoreTask?.cancel()
                focusRestoreTask = nil
            }
            debugLog("[FOCUS] scene leaving active (epg): saved=\(focusScratch.backgroundFocusedProgramID ?? "nil")")
            return
        }
        let owed = (note.userInfo?["owed"] as? Bool) ?? false
        let saved = focusScratch.backgroundFocusedProgramID
        debugLog("[FOCUS] scene active (epg): owed=\(owed) pending=\(NowPlayingManager.shared.guideRefocusPending) chromeHold=\(chromeFocusHold) clockCanFocus=\(!chromeFocusHold) clockFocused=\(clockFocused) state=\(focusedProgramID ?? "nil") saved=\(saved ?? "nil") boundaryLive=\(focusScratch.boundaryLiveProgramID ?? "nil") target=\(guideFocusTargetChannelID ?? "nil") sidebar=\(sidebarOpen) gridRev=\(gridSignal.revision) channels=\(channels.count) hOffset=\(Int(horizontalOffset)) engine=\(TVFocusTracer.focusedItemDescription())")
        // A cell seen live before the trip may have ended; re-learn it.
        focusScratch.boundaryLiveProgramID = nil
        focusRestoreTask?.cancel()
        focusRestoreTask = Task { @MainActor in
            let activeAt = Date()
            // Let the resumed guide lay out, and wait (bounded) for rows.
            try? await Task.sleep(nanoseconds: 350_000_000)
            var waited = 0
            while channels.isEmpty && waited < 20 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 1
            }
            if Task.isCancelled || !NowPlayingManager.sceneIsActive { return }
            if TVFocusTracer.lastPressAt > activeAt {
                NowPlayingManager.shared.endGuideRefocusHold()
                debugLog("[FOCUS] scene return refocus skipped (epg): remote pressed since active")
                return
            }
            if owed {
                debugLog("[FOCUS] scene return (epg): paying owed refocus, last=\(NowPlayingManager.shared.lastPlayedChannelID ?? "nil")")
                focusRestoreTask = nil
                NotificationCenter.default.post(name: .forceGuideFocus, object: nil)
                return
            }
            // Plain return: the saved cell, or the cell now airing on its row
            // if it ended while away; else the guide's default target row.
            var target: String?
            var chID: String?
            if let saved, let ch = channelID(ofProgram: saved), channels.contains(where: { $0.id == ch }) {
                chID = ch
                let prog = guideStore.programs[ch]?.first(where: { $0.id == saved })
                if let prog, Date() < prog.end {
                    target = saved
                } else {
                    target = programID(forChannel: ch, containing: Date()) ?? resolveFocusProgramID(preferringChannel: ch)
                }
            } else {
                target = resolveFocusProgramID(preferringChannel: guideFocusTargetChannelID)
            }
            if let t = target, chID == nil { chID = channelID(ofProgram: t) }
            guard let target, let chID else {
                debugLog("[FOCUS] scene return refocus (epg): no target")
                return
            }
            if focusedProgramID == target && TVFocusTracer.engineHasFocus && !TVFocusTracer.focusIsOnTabBar() {
                proxy.scrollTo(chID, anchor: .center)
                debugLog("[FOCUS] scene return (epg): focus already on \(target); row re-centered")
                return
            }
            guideFocusTargetChannelID = chID
            proxy.scrollTo(chID, anchor: .center)
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled || !NowPlayingManager.sceneIsActive { return }
            if focusedProgramID == nil { resetFocus(in: guideFocusNS) }
            for attempt in 0..<8 {
                if Task.isCancelled || !NowPlayingManager.sceneIsActive { return }
                proxy.scrollTo(chID, anchor: .center)
                focusedProgramID = target
                try? await Task.sleep(nanoseconds: 70_000_000)
                if focusedProgramID == target {
                    debugLog("[FOCUS] scene return refocus landed (epg): attempt=\(attempt) channel=\(chID) cell=\(target) engine=\(TVFocusTracer.focusedItemDescription())")
                    return
                }
            }
            debugLog("[FOCUS] scene return refocus missed (epg): channel=\(chID) cell=\(target) state=\(focusedProgramID ?? "nil") engine=\(TVFocusTracer.focusedItemDescription())")
        }
    }

    /// Boundary refocus (Logan 2026-10-03, Android TV parity): when the guide
    /// is idle and the focused cell's program ends, move focus to the cell now
    /// airing on the same row. Runs on the corner clock's tick. Only a cell
    /// that was seen live while focused qualifies, so a past program the user
    /// browsed to on purpose is never moved. Same row, so the vertical snap in
    /// the focusedProgramID handler ignores it, and the timeline does not pan
    /// (the new cell starts at the old end, which is now, already on screen).
    private func boundaryRefocusTick(now: Date) {
        guard let pid = focusedProgramID, let chID = channelID(ofProgram: pid),
              let current = guideStore.programs[chID]?.first(where: { $0.id == pid }) else {
            focusScratch.boundaryLiveProgramID = nil
            return
        }
        if current.start <= now && now < current.end {
            focusScratch.boundaryLiveProgramID = pid
            return
        }
        guard focusScratch.boundaryLiveProgramID == pid, now >= current.end else { return }
        // Idle only: no press in the last few seconds, grid holds focus, no
        // sheet, sidebar, search or fullscreen player over the guide.
        let nowPlaying = NowPlayingManager.shared
        guard now.timeIntervalSince(TVFocusTracer.lastPressAt) >= 4,
              !sidebarOpen, !showJumpSheet, !clockFocused,
              !(nowPlaying.isActive && !nowPlaying.isMinimized),
              PlayerSession.shared.nativeHLSItem == nil,
              !TVSearchOverlayState.shared.isUp,
              !TVFocusTracer.focusIsOnTabBar() else { return }
        guard let target = programID(forChannel: chID, containing: now), target != pid else { return }
        let toTitle = guideStore.programs[chID]?.first(where: { $0.id == target })?.title ?? "nil"
        let rowName = channels.first(where: { $0.id == chID })?.name ?? chID
        debugLog("[FOCUS] boundary refocus row=\(rowName) from=\(current.title) to=\(toTitle)")
        focusScratch.boundaryLiveProgramID = target
        focusedProgramID = target
    }
    #endif

    // MARK: - Task #185: viewport-anchored focus (the "guide gets away" fix)
    // Field-traced on the Apple TV 2026-07-18 against Emby's guide as the
    // reference: focus must live at a stable on-screen time column. Before
    // this, LEFT/RIGHT panned the timeline while focus stayed glued to the
    // old cell (which could slide clean off-screen yet remain focused, so
    // OK acted on something invisible), and UP/DOWN's default focus search
    // then navigated by that off-screen geometry - landing on programmes
    // that ended hours ago.

    /// Wall-clock time at the programme strip's visible LEFT edge.
    private var timeAtViewportLeft: Date {
        let x = -horizontalOffset
        let elapsed = TimeInterval(x / totalGridWidth) * totalDuration
        return windowStart.addingTimeInterval(elapsed)
    }

    /// The time column focus should occupy: a quarter-hour inside the
    /// visible window, so it always falls within the first visible slot.
    private var viewportAnchorTime: Date {
        timeAtViewportLeft.addingTimeInterval(15 * 60)
    }

    /// The programme cell on `channelID` containing `date`, if composed data
    /// covers it.
    private func programID(forChannel channelID: String, containing date: Date) -> String? {
        // Binary search, not a linear .first (2026-09-12): every write path in
        // GuideStore keeps each channel's programmes start-sorted, and with the
        // resident window at 72 h a channel carries a few hundred entries that
        // this ran over on every focus move and up to ~5x per horizontal press.
        let list = guideStore.programs[channelID] ?? []
        guard !list.isEmpty else { return nil }
        var lo = 0, hi = list.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if list[mid].start <= date { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0, date < list[found].end else { return nil }
        return list[found].id
    }

    #if os(tvOS)
    /// Radio Mode start: remember the grid cell the session came from (the
    /// long-pressed or picked cell). Focus may already be on the menu or the
    /// banner, so the latest grid cell in the focus history is used.
    private func captureRadioOrigin() {
        let pid = focusedProgramID
            ?? focusScratch.focusHistory.last(where: { $0.pid != nil })?.pid
            ?? focusScratch.previousFocusedProgramID
            ?? focusScratch.focusBeforeHistory
        focusScratch.radioStopOriginPID = pid
        focusScratch.radioStopOriginChannel = pid.flatMap { channelID(ofProgram: $0) }
            ?? RadioModeSession.shared.channel?.id
        debugLog("[FOCUS] radio origin captured at start -> \(pid ?? "nil") channel=\(focusScratch.radioStopOriginChannel ?? "nil")")
        // Keep focus on the chosen cell through the start (menu dismissal
        // and the banner's arrival); the banner no longer takes focus here.
        guard let pid else { return }
        Task { @MainActor in
            var waited: UInt64 = 0
            for step: UInt64 in [150, 200, 300] {
                try? await Task.sleep(nanoseconds: step * 1_000_000)
                waited += step
                guard RadioModeSession.shared.isActive,
                      focusScratch.radioStopOriginPID == pid else { return }
                if focusedProgramID != pid {
                    debugLog("[FOCUS] radio start keep -> \(pid) at \(waited) ms (was \(focusedProgramID ?? "nil"))")
                    focusedProgramID = pid
                }
            }
            debugLog("[FOCUS] radio start keep -> \(pid) result=\(focusedProgramID == pid ? "ok" : "failed (focused=\(focusedProgramID ?? "nil"))")")
        }
    }

    /// Radio Mode stop (double Menu, hold Right, banner Stop, any reason):
    /// focus goes back to the stored origin cell, else the airing cell on
    /// the same row, else the top channel. The stop's teardown drops focus
    /// (nil, then the clock ~250 ms later on the Apple TV), so the target is
    /// re-applied for a short window and the clock guard undoes a late move.
    private func restoreFocusAfterRadioStop(reason: String) {
        let origin = focusScratch.radioStopOriginPID
        let chID = focusScratch.radioStopOriginChannel ?? origin.flatMap { channelID(ofProgram: $0) }
        var target: String?
        var via = "top"
        if let origin, let chID, guideStore.programs[chID]?.contains(where: { $0.id == origin }) == true {
            target = origin; via = "cell"
        } else if let chID, let airing = programID(forChannel: chID, containing: Date()) {
            target = airing; via = "airing"
        }
        focusScratch.radioStopOriginPID = nil
        focusScratch.radioStopOriginChannel = nil
        guard let target else {
            NotificationCenter.default.post(name: .guideScrollToTop, object: nil)
            debugLog("[FOCUS] radio stop restore -> top via=top reason=\(reason) result=posted top channel (origin=\(origin ?? "nil") channel=\(chID ?? "nil"))")
            return
        }
        focusScratch.radioStopRestorePID = target
        focusScratch.radioStopRestoreUntil = Date().addingTimeInterval(1.5)
        focusedProgramID = target
        debugLog("[FOCUS] radio stop restore -> \(target) via=\(via) reason=\(reason) result=applied")
        Task { @MainActor in
            var waited: UInt64 = 0
            for step: UInt64 in [250, 250, 400] {
                try? await Task.sleep(nanoseconds: step * 1_000_000)
                waited += step
                if focusedProgramID != target {
                    debugLog("[FOCUS] radio stop restore -> \(target) via=\(via) reason=\(reason) result=re-applied at \(waited) ms (was \(focusedProgramID ?? "nil"))")
                    focusedProgramID = target
                }
            }
            try? await Task.sleep(nanoseconds: 600_000_000)
            let ok = focusedProgramID == target
            debugLog("[FOCUS] radio stop restore -> \(target) via=\(via) reason=\(reason) result=\(ok ? "ok" : "failed (focused=\(focusedProgramID ?? "nil"))")")
            focusScratch.radioStopRestoreUntil = nil
            focusScratch.radioStopRestorePID = nil
        }
    }
    #endif

    /// The channel that owns programme `pid`. Programme ids are prefixed
    /// with their channel id, but a channel id can be a prefix of another,
    /// so membership in that channel's programme list is the authority.
    /// Task #188: memoized in GuideStore (cleared on EPG writes) -- the
    /// linear scan ran on every focus change and up to ~5x per horizontal
    /// press via the retarget/assert-retry loops.
    // Both platforms: the receiver in the view body is unconditional.
    private var rightReleasePublisher: AnyPublisher<Notification, Never> {
        #if os(tvOS)
        NotificationCenter.default.publisher(for: .guideRightHoldEnded)
            .merge(with: NotificationCenter.default.publisher(for: .guideRightPressEnded))
            .merge(with: NotificationCenter.default.publisher(for: .guideRadioStopFocusCapture))
            .merge(with: NotificationCenter.default.publisher(for: .radioModeDidStart))
            .merge(with: NotificationCenter.default.publisher(for: .radioModeDidStop))
            .eraseToAnyPublisher()
        #else
        NotificationCenter.default.publisher(for: .guideRightHoldEnded)
            .merge(with: NotificationCenter.default.publisher(for: .guideRightPressEnded))
            .eraseToAnyPublisher()
        #endif
    }

    #if os(tvOS)
    /// iOS #66: move focus one viewport of channels up or down, driven by the
    /// CEC channel keys (delivered as pageUp/pageDown). Mirrors the Android
    /// CHANNEL_UP/DOWN pager: clamps at the list edges and never escapes the
    /// grid. Uses the same assert-until-accepted focus write the top-channel
    /// and return-from-player paths need (a single write is dropped while the
    /// target row is still laying out).

    /// Body of the guide's onMoveCommand, hoisted to a method: the inline
    /// closure pushed the grid's modifier chain past the RELEASE compiler's
    /// type-check budget once the page-press catcher joined the chain
    /// (archive-only failure; the beta compiler managed the inline form).
    private func handleGuideMoveCommand(_ direction: MoveCommandDirection) {
        focusScratch.lastUserMoveAt = Date()
        // #42 Part 1: only scroll the EPG timeline when a guide program
        // cell is actually focused. A held Left whose focus has jumped to
        // the "All" pill still resolves ONE onMoveCommand(.left) into the
        // guide on release (focusedProgramID == nil); gating on a focused
        // cell drops that stray scroll, while normal scrolling (which
        // always has a focused cell) is untouched.
        // GH Android #128 parity: a move command from the arrow that
        // minimized the player (still held) never scrolls the guide.
        if direction == .right, GuideArrowPressEdges.shouldSwallowRightAfterStop() {
            debugLog("[PRESS] swallowed Right after hold-Right stop (move command)")
            return
        }
        let heldKey: String? = direction == .left ? "LEFT" : (direction == .right ? "RIGHT" : nil)
        if let heldKey, GuideArrowPressEdges.isHeldFromBeforeGuideOpen(heldKey) {
            debugLog("[PRESS] swallowed repeat after guide open key=\(heldKey) (move command)")
            return
        }
        guard focusedProgramID != nil else { return }
        switch direction {
        case .left:
            // Guide key rows: this press was already handled by the focus
            // veto (nothing moved, action dispatched). Only a remapped Left
            // is ever vetoed, so the default rule below never sees this.
            if arrowPressWasVetoed("LEFT") {
                debugLog("[PRESS] guide LEFT move command skipped: handled by the veto")
                break
            }
            // Guide key rows (Logan 2026-09-14, both TVs): a remapped short
            // Left. The default (.navigate) skips straight to the LOCKED rule
            // below, untouched. Program actions fire on every press; any
            // other action fires only when the press started on the program
            // airing now, and elsewhere this Left is plain navigation (the
            // locked rule below). Normally the veto already handled a firing
            // press; this is the path when the engine did not ask first.
            let leftAction = RemoteControlStore.shared.effectiveGuideAction(.leftShort)
            if leftAction != .navigate,
               let scope = remappedArrowScope(leftAction, key: "LEFT", originPID: arrowPressOriginPID()) {
                runRemappedArrow(leftAction, key: "LEFT", holdSlot: .leftLong, scope: scope)
                break
            }
            // Sidebar mode used to open the docked group menu on a
            // short-Left at the now column. REVERSED per Logan
            // 2026-08-06 (matching his Android ruling the same day):
            // hold-Left opens the sidebar (window-level detector ->
            // .guideOpenGroupSidebar) and a single Left is ALWAYS
            // plain navigation, because the tap-opens scheme made the
            // EPG history left of "now" unreachable in sidebar mode.
            // The engine has already moved focus by the time onMoveCommand
            // runs (trace 2026-09-05 13:54), so the cell under the ring here
            // is the DESTINATION. The old "pid != pidBeforeLeft" guard
            // compared the destination with itself and never fired, which
            // left every Left onto the live programme panning the whole
            // grid half an hour into the past (Logan video 2026-09-10 17:06).
            // Rules, tvOS being the reference the Android guide copies:
            //  - landed on the live programme: re-anchor to now if the
            //    timeline drifted, otherwise nothing moves;
            //  - landed on a cell whose start is already on screen: nothing
            //    moves (a pan would only slide the target away);
            //  - otherwise (focus stayed put at the left edge, or the target
            //    starts off-screen): pan half an hour and let the ring ride
            //    the viewport (Task #185).
            let movedRecently = Date().timeIntervalSince(focusScratch.lastFocusChangeAt) < 0.25
            if movedRecently, let pid = focusedProgramID,
               let chID = channelID(ofProgram: pid),
               let prog = guideStore.programs[chID]?.first(where: { $0.id == pid }) {
                if prog.isLive {
                    if abs(horizontalOffset - nowAnchorOffset()) > pixelsPerHour * 0.05 {
                        debugLog("[GuideFocus] back on the live programme: re-anchoring to now")
                        reAnchorTimelineToNow()
                    }
                    break
                }
                // The edge sits a few minutes past the half hour (now minus
                // the 15-minute lead), so a cell starting ON the half hour
                // counts as on screen when its start is within the lead.
                if prog.start >= timeAtViewportLeft.addingTimeInterval(-15 * 60) {
                    break   // the target is on screen already
                }
            }
            withAnimation(.easeOut(duration: 0.3)) {
                horizontalOffset = min(0, horizontalOffset + pixelsPerHour * 0.5)
            }
            // Task #185: focus rides the viewport. Without this, the
            // pan left the OLD cell focused - it slid off-screen while
            // still holding focus, so the ring vanished and OK acted
            // on an invisible programme.
            retargetFocusToViewportColumn()
        case .right:
            // #42: a hold-Right (close corner mini) freezes the timeline so
            // the still-held Right does not scroll the EPG forward after the
            // mini closes. Short/normal Right scrolling is unaffected.
            if rightHoldPinningTimeline { break }
            if arrowPressWasVetoed("RIGHT") {
                debugLog("[PRESS] guide RIGHT move command skipped: handled by the veto")
                break
            }
            // Guide key rows: a remapped short Right. Program actions fire on
            // every press; any other action fires only on the row's last
            // program, and elsewhere Right steps normally.
            let rightAction = RemoteControlStore.shared.effectiveGuideAction(.rightShort)
            if rightAction != .navigate,
               let scope = remappedArrowScope(rightAction, key: "RIGHT", originPID: arrowPressOriginPID()) {
                runRemappedArrow(rightAction, key: "RIGHT", holdSlot: .rightLong, scope: scope)
                break
            }
            // While a corner mini is minimized this Right may be the start of
            // a hold-to-close: step on the RELEASE (guideRightPressEnded), not
            // on press-down, so a hold never scrolls the timeline first.
            if !TVSearchOverlayState.shared.isUp
                && NowPlayingManager.shared.isActive
                && NowPlayingManager.shared.isMinimized {
                focusScratch.pendingRightStep = true
                focusScratch.pendingRightDestPID = rightStepDestinationPID()
                break
            }
            performRightStep(destinationPID: rightStepDestinationPID())
        default:
            break
        }
    }

    /// Run a remapped short-arrow guide action. The engine has already
    /// moved focus for this press, so the ring goes back to the cell the
    /// press started on first. When the same key's hold slot does something,
    /// the short action fires at the press RELEASE if the press ends before
    /// the hold threshold (Logan 2026-09-14: waiting out the threshold from
    /// press-down made a quick Left open the sidebar too slowly), and is
    /// dropped when the press is still down at the threshold or turns into a
    /// hold (the hold detectors post *HoldBegan and own that press). Never
    /// both for one press. Without a tracked press edge it falls back to
    /// waiting out the threshold.
    private func runRemappedArrow(_ action: GuideRemoteAction, key: String, holdSlot: RemoteSlot,
                                  scope: String, restoreOrigin: Bool = true) {
        // A vetoed press never moved the ring, so there is nothing to restore
        // (and a recent unrelated focus change must not be undone).
        let origin: String? = restoreOrigin
            && Date().timeIntervalSince(focusScratch.lastFocusChangeAt) < 0.25
            ? focusScratch.previousFocusedProgramID : nil
        let holdAction = RemoteControlStore.shared.effectiveGuideAction(holdSlot)
        let holdArmed = holdAction != .navigate && holdAction != .none
            && !(holdSlot == .rightLong && holdAction == .closeMiniPlayer
                 && !(NowPlayingManager.shared.isActive && NowPlayingManager.shared.isMinimized)
                 && !RadioModeSession.shared.isActive)
        let wait: UInt64 = !holdArmed ? 0
            : (holdSlot == .leftLong && holdAction == .openGroupSidebar
               && RemoteControlStore.shared.useGroupSidebar) ? 370_000_000 : 550_000_000
        let thresholdMs = Int(wait / 1_000_000)
        let threshold = TimeInterval(wait) / 1_000_000_000
        // The press this action belongs to: its down edge must be recent.
        let downAt = GuideArrowPressEdges.downAt[key] ?? .distantPast
        let tracked = wait > 0 && Date().timeIntervalSince(downAt) < 1.5
        let mode = wait == 0 ? "immediate" : (tracked ? "release" : "wait")
        debugLog("[PRESS] guide \(key) mapped action=\(action.wire) scope=\(scope) origin=\(origin ?? "nil") holdThreshold=\(thresholdMs)ms mode=\(mode)")
        focusScratch.pendingArrowAction?.cancel()
        focusScratch.pendingArrowAction = Task { @MainActor in
            if let origin, focusedProgramID != origin {
                for _ in 0..<4 {
                    focusedProgramID = origin
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if focusedProgramID == origin { break }
                }
            }
            if tracked {
                // Watch the release edge. A recognized hold cancels this task
                // first (guideLeft/RightHoldBegan receiver).
                while !Task.isCancelled {
                    let upAt = GuideArrowPressEdges.upAt[key] ?? .distantPast
                    if upAt >= downAt {
                        let heldMs = Int(upAt.timeIntervalSince(downAt) * 1000)
                        if upAt.timeIntervalSince(downAt) < threshold {
                            debugLog("[PRESS] guide \(key) short decision: released after \(heldMs)ms (< \(thresholdMs)ms), firing \(action.wire)")
                            break
                        }
                        debugLog("[PRESS] guide \(key) hold decision: released after \(heldMs)ms (>= \(thresholdMs)ms), short action dropped")
                        return
                    }
                    if Date().timeIntervalSince(downAt) >= threshold {
                        debugLog("[PRESS] guide \(key) hold decision: still pressed at \(thresholdMs)ms, short action dropped (hold slot owns this press)")
                        return
                    }
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            } else if wait > 0 {
                try? await Task.sleep(nanoseconds: wait)
            }
            guard !Task.isCancelled else {
                debugLog("[PRESS] guide \(key) mapped action dropped: press became a hold")
                return
            }
            GuideRemoteDispatch.perform(action)
        }
    }

    /// One half-hour Right step of the timeline plus the focus retarget.
    /// The cell the engine moved the ring onto for this Right, or nil when
    /// focus did not move (end of the row, or no next cell composed yet).
    /// onMoveCommand runs AFTER the engine moved focus, so the focused cell
    /// is the destination only when the change is this press's.
    private func rightStepDestinationPID() -> String? {
        guard Date().timeIntervalSince(focusScratch.lastFocusChangeAt) < 0.25 else { return nil }
        return focusedProgramID
    }

    /// Capture the pre-gesture offset ONCE per press train. A held Right
    /// emits repeats before the hold recognizes; overwriting per step made
    /// the hold's restore land one or more steps to the RIGHT of where the
    /// user started. 0.35s of quiet = a new gesture; repeats arrive faster.
    private func stampPreRightStepOffset() {
        let stepNow = Date()
        if focusScratch.preRightStepOffset == nil
            || stepNow.timeIntervalSince(focusScratch.preRightStepAt) > 0.35 {
            focusScratch.preRightStepOffset = horizontalOffset
        }
        focusScratch.preRightStepAt = stepNow
    }

    /// Short Right (Android GuideGridState.stepRight, 2135661a + 6775a5ec):
    /// focus moves to the next program first. The grid scrolls only when
    /// that program starts at or past the right edge, by the minimum that
    /// shows its first half hour (never more than one page). Without a next
    /// program the timeline pans half an hour and the ring rides it.
    private func performRightStep(destinationPID: String?) {
        stampPreRightStepOffset()
        if let pid = destinationPID,
           let chID = channelID(ofProgram: pid),
           let prog = guideStore.programs[chID]?.first(where: { $0.id == pid }) {
            let left = timeAtViewportLeft
            let span = TimeInterval(visibleProgramWidth / pixelsPerHour) * 3600
            let viewportEnd = left.addingTimeInterval(span)
            guard prog.start >= viewportEnd else {
                debugLog("[GuideFocus] Right: next program on screen, no scroll")
                return
            }
            let wanted = prog.start.addingTimeInterval(30 * 60 - span)
            let target = min(max(wanted, left), viewportEnd)
            let offset = -CGFloat(target.timeIntervalSince(windowStart) / totalDuration) * totalGridWidth
            let clamped = min(0, max(maxHorizontalOffset, offset))
            debugLog("[GuideFocus] Right: next program starts off screen, scroll to its start plus 30 min")
            withAnimation(.easeOut(duration: 0.3)) {
                horizontalOffset = clamped
            }
            return
        }
        do {
            withAnimation(.easeOut(duration: 0.3)) {
                horizontalOffset = max(maxHorizontalOffset, horizontalOffset - pixelsPerHour * 0.5)
            }
            retargetFocusToViewportColumn()
        }
    }

    /// Hoisted out of the body's modifier chain: the inline closure pushed the
    /// already-huge expression past the RELEASE Xcode type-checker's time
    /// budget (archive-only failure; the beta compiler managed it).
    private func pagePressCatcher(proxy: ScrollViewProxy) -> some View {
        TVPagePressCatcher { (down: Bool, source: String) in
            handleGuideChannelKey(down: down, source: source, proxy: proxy)
        }
        // GH Android #128 parity: stamp the moment the player leaves
        // fullscreen for the guide (chromeFocusHold mirrors
        // NowPlayingManager.guideRefocusPending, set by applyMinimized), so
        // a still-held arrow from that press is swallowed until key-up.
        .onChange(of: chromeFocusHold) { _, holding in
            if holding { GuideArrowPressEdges.guideOpenedAt = Date() }
        }
        // Guide key rows: the arrow focus veto lives as long as the grid.
        .onAppear {
            GuideArrowFocusVeto.install()
            GuideArrowFocusVeto.owner = ObjectIdentifier(focusScratch)
            GuideArrowFocusVeto.handler = { context in shouldVetoArrowFocusMove(context) }
        }
        .onDisappear {
            guard GuideArrowFocusVeto.owner == ObjectIdentifier(focusScratch) else { return }
            GuideArrowFocusVeto.handler = nil
            GuideArrowFocusVeto.owner = nil
        }
    }

    /// Guide key rows: refuse the engine's move for a remapped short arrow
    /// before it is applied, then run the mapped action with nothing moved.
    /// Vetoes only when the action will fire under the rule settled for both
    /// TVs (see `remappedArrowScope`); a press that will not fire keeps its
    /// normal focus move. `.navigate` never vetoes, so the default rule is
    /// untouched.
    private func shouldVetoArrowFocusMove(_ context: UIFocusUpdateContext) -> Bool {
        let heading = context.focusHeading
        let isLeft = heading.contains(.left)
        guard isLeft || heading.contains(.right) else { return false }
        // Radio Mode hold-Right stop: the rest of that press never moves
        // focus (grid cells and the banner alike: this veto is window-wide).
        if !isLeft, GuideArrowPressEdges.shouldSwallowRightAfterStop() {
            debugLog("[PRESS] swallowed Right after hold-Right stop (focus move)")
            return true
        }
        // GH Android #128 parity: the arrow that minimized the player is
        // still held; refuse every move it asks for until key-up.
        if GuideArrowPressEdges.isHeldFromBeforeGuideOpen(isLeft ? "LEFT" : "RIGHT") {
            debugLog("[PRESS] swallowed repeat after guide open key=\(isLeft ? "LEFT" : "RIGHT") (focus move)")
            return true
        }
        guard !TVSearchOverlayState.shared.isUp,
              let pid = focusedProgramID else { return false }
        if !isLeft && rightHoldPinningTimeline { return false }
        let key = isLeft ? "LEFT" : "RIGHT"
        // A press already vetoed stays vetoed while it is held: its short or
        // hold action is being decided, and a hold that panned the timeline
        // (Browse earlier) must not turn the rest of the press into a move.
        if GuideArrowPressEdges.isDown(key), focusScratch.arrowVetoKey == key,
           let down = GuideArrowPressEdges.downAt[key], focusScratch.arrowVetoAt >= down {
            return true
        }
        let action = RemoteControlStore.shared.effectiveGuideAction(isLeft ? .leftShort : .rightShort)
        guard action != .navigate,
              let scope = remappedArrowScope(action, key: key, originPID: pid) else { return false }
        let now = Date()
        // The engine can ask again for the same press (window plus retries):
        // block every ask, dispatch once.
        if focusScratch.arrowVetoKey == key, now.timeIntervalSince(focusScratch.arrowVetoAt) < 0.2 {
            return true
        }
        focusScratch.arrowVetoAt = now
        focusScratch.arrowVetoKey = key
        debugLog("[PRESS] guide \(key) veto: focus move blocked before the engine applied it origin=\(pid) action=\(action.wire) scope=\(scope)")
        let holdSlot: RemoteSlot = isLeft ? .leftLong : .rightLong
        DispatchQueue.main.async {
            runRemappedArrow(action, key: key, holdSlot: holdSlot, scope: scope, restoreOrigin: false)
        }
        return true
    }

    /// True when this key's latest press (or one within the last 0.3 s) was
    /// already handled by the focus veto, so its onMoveCommand must not run
    /// the action or the locked rule a second time (a hold held past 0.3 s
    /// used to fall out of the time window).
    private func arrowPressWasVetoed(_ key: String) -> Bool {
        guard focusScratch.arrowVetoKey == key else { return false }
        if Date().timeIntervalSince(focusScratch.arrowVetoAt) < 0.3 { return true }
        guard let down = GuideArrowPressEdges.downAt[key] else { return false }
        return focusScratch.arrowVetoAt >= down && Date().timeIntervalSince(down) < 5
    }

    /// Settled rule for a remapped short arrow (Logan 2026-09-14, both TVs).
    /// Returns the log scope when the action fires from `originPID`, nil when
    /// the press is plain navigation instead:
    ///  - program actions (Play, Record, Program info, Program menu): every
    ///    press ("any");
    ///  - any other action on Left: only from the program airing now on its
    ///    row, start <= now < end, AND with the timeline at its live position
    ///    (`timelineIsAtLive`); once Browse earlier panned into history a
    ///    single Left is plain navigation so the user keeps scrolling back
    ///    ("live");
    ///  - any other action on Right: only from the row's last program
    ///    ("lastCell").
    private func remappedArrowScope(_ action: GuideRemoteAction, key: String, originPID: String?) -> String? {
        if GuideRemoteDispatch.isProgramAction(action) { return "any" }
        guard let pid = originPID,
              let chID = channelID(ofProgram: pid),
              let list = guideStore.programs[chID] else { return nil }
        if key == "LEFT" {
            guard let prog = list.first(where: { $0.id == pid }) else { return nil }
            let now = Date()
            guard prog.start <= now && now < prog.end else { return nil }
            guard timelineIsAtLive() else {
                debugLog("[PRESS] guide LEFT on the live program but the timeline is panned earlier than now: plain navigation")
                return nil
            }
            return "live"
        }
        return list.last?.id == pid ? "lastCell" : nil
    }

    /// The program a Left/Right press started on, as seen from onMoveCommand
    /// (which runs after the engine moved focus): the previously focused
    /// program when focus just changed, else the focused one.
    private func arrowPressOriginPID() -> String? {
        Date().timeIntervalSince(focusScratch.lastFocusChangeAt) < 0.25
            ? focusScratch.previousFocusedProgramID : focusedProgramID
    }

    /// AerioTV#98: Channel Up / Channel Down in the guide, routed through
    /// the remote map (Settings > Remote Control > In the TV Guide). The
    /// default Page channels up / down keeps the focus-following page
    /// step; any other mapped action goes to the shared dispatcher.
    private func handleGuideChannelKey(down: Bool, source: String, proxy: ScrollViewProxy) {
        let slot: RemoteSlot = down ? .channelDown : .channelUp
        let action = RemoteControlStore.shared.guideAction(slot)
        debugLog("[PRESS] guide \(down ? "CHANNEL_DOWN" : "CHANNEL_UP") source=\(source) mapped action=\(action.wire)")
        switch action {
        case .pageUp:   pageGuideFocus(down: false, proxy: proxy)
        case .pageDown: pageGuideFocus(down: true, proxy: proxy)
        case .none, .navigate: break
        default:        GuideRemoteDispatch.perform(action)
        }
    }

    private func pageGuideFocus(down: Bool, proxy: ScrollViewProxy) {
        // Current row: the in-flight page target first (rapid presses land
        // while the previous focus write is still asserting and
        // focusedProgramID reads nil between unfocus and focus), then live
        // focus, then the sticky last-focused channel. Device pass 2026-08-19:
        // the first cut read focusedProgramID only, so every press after the
        // first bailed here.
        let curIdx: Int
        if let pending = focusScratch.pagePendingChannelIndex {
            curIdx = pending
        } else if let pid = focusedProgramID,
                  let ch = channelID(ofProgram: pid),
                  let i = channels.firstIndex(where: { $0.id == ch }) {
            curIdx = i
        } else if let ch = focusScratch.lastFocusedChannel,
                  let i = channels.firstIndex(where: { $0.id == ch }) {
            curIdx = i
        } else {
            debugLog("🧭 [GuideFocus] page\(down ? "Down" : "Up") skipped: no current row")
            return
        }
        let visibleRows = max(1, Int(UIScreen.main.bounds.height / rowHeight) - 2)
        let wanted = down ? curIdx + visibleRows : curIdx - visibleRows
        let clampedIdx = min(max(wanted, 0), channels.count - 1)
        // Item 15 (2026-10-12): the target must be a row with a focusable
        // cell BETWEEN the current row and the clamped target. The old
        // resolveFocusProgramID scan ran past the end and wrapped to row 0
        // (off screen, not composed), so the focus write dropped and focus
        // left the screen. Walk back from the target toward the current row.
        var target = clampedIdx
        var targetPID: String?
        let step = down ? -1 : 1
        while target != curIdx {
            if let pid = focusTargetProgramID(forChannel: channels[target].id) { targetPID = pid; break }
            target += step
        }
        guard target != curIdx, let targetPID else {
            debugLog("🧭 [GuideFocus] page\(down ? "Down" : "Up") clamped at ch#\(curIdx): already at the \(down ? "last" : "first") channel with guide cells (wanted ch#\(wanted), count=\(channels.count))")
            return
        }
        if target != wanted {
            debugLog("🧭 [GuideFocus] page\(down ? "Down" : "Up") clamped: wanted ch#\(wanted) -> ch#\(target) (count=\(channels.count))")
        }
        let originPID = focusedProgramID
        focusScratch.pagePendingChannelIndex = target
        debugLog("🧭 [GuideFocus] page\(down ? "Down" : "Up") ch#\(curIdx) -> ch#\(target) rows=\(visibleRows)")
        Task { @MainActor in
            defer { if focusScratch.pagePendingChannelIndex == target { focusScratch.pagePendingChannelIndex = nil } }
            // Realize the target row FIRST: the rows live in a LazyVStack, so
            // a row a full page away is not composed and a focus write into
            // it is silently dropped. Scroll it in, then move focus.
            proxy.scrollTo(channels[target].id, anchor: down ? .bottom : .top)
            try? await Task.sleep(nanoseconds: 50_000_000)
            var landed = false
            for attempt in 0..<8 {
                focusedProgramID = targetPID
                try? await Task.sleep(nanoseconds: 70_000_000)
                if focusedProgramID == targetPID { landed = true; break }
                if attempt == 3 {
                    proxy.scrollTo(channels[target].id, anchor: .center)
                }
            }
            if !landed {
                // Never leave focus off screen: go back to the row it came from.
                debugLog("🧭 [GuideFocus] page\(down ? "Down" : "Up") focus did not land on ch#\(target); restoring ch#\(curIdx)")
                proxy.scrollTo(channels[curIdx].id, anchor: .center)
                try? await Task.sleep(nanoseconds: 50_000_000)
                if let originPID { focusedProgramID = originPID }
            }
        }
    }
    #endif

    private func channelID(ofProgram pid: String) -> String? {
        if let hit = guideStore.programChannelMemo[pid] { return hit }
        Slow.time("focus.memoRebuild") { guideStore.rebuildProgramChannelMemoIfNeeded() }
        if let hit = guideStore.programChannelMemo[pid] { return hit }
        // Fallback scan: a programme id the resident map does not carry.
        LiveCensus.noteScan(channels.count)
        let resolved = Slow.time("focus.channelIDScan") { channels.first { ch in
            pid.hasPrefix("\(ch.id)-") &&
                (guideStore.programs[ch.id]?.contains { $0.id == pid } ?? false)
        }?.id }
        if let resolved { guideStore.programChannelMemo[pid] = resolved }
        return resolved
    }

    /// True when the timeline sits more than half an hour away from the
    /// "now left-aligned" anchor position (the same slop the Android guide
    /// uses, so a Menu press near now doesn't burn on a micro-correction).
    private func timelineIsAwayFromNow() -> Bool {
        abs(horizontalOffset - nowAnchorOffset()) > pixelsPerHour * 0.5
    }

    /// True when the timeline is at its live position: not panned earlier
    /// than the "now left-aligned" anchor beyond the same 3-minute slop
    /// (0.05 h) the locked Left rule uses to decide it is already at now.
    /// Larger offsets are earlier in time (a Left pan adds to the offset).
    private func timelineIsAtLive() -> Bool {
        horizontalOffset - nowAnchorOffset() <= pixelsPerHour * 0.05
    }

    /// The offset that puts "now" a 15-minute lead right of the channel
    /// column, clamped to the composed window.
    private func nowAnchorOffset() -> CGFloat {
        let lead = pixelsPerHour * 0.25
        return min(0, max(maxHorizontalOffset, -xOffset(for: Date()) + lead))
    }

    /// Snap the timeline so "now" sits just right of the channel column
    /// (a 15-minute lead of past visible - the Emby/Android-fix anchor).
    /// Recomputed fresh from the wall clock every call: the old one-shot
    /// initial offset went stale as the guide view outlived its build time
    /// (the "opens two hours in the past" launches).
    private func reAnchorTimelineToNow(animated: Bool = true) {
        let target = nowAnchorOffset()
        if animated {
            withAnimation(.easeOut(duration: 0.3)) { horizontalOffset = target }
        } else {
            horizontalOffset = target
        }
    }

    #if os(tvOS)
    /// Focus left the clock: if it landed on a programme cell that does not
    /// cover the anchor column, move it to the one that does on the same row.
    private func retargetAfterClockExit() {
        let startedAt = Date()
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            // A press since the clock exit means the user is already moving
            // (rapid Down): rewriting focus here pulled it back a row
            // (trace 2026-10-04 22:53:18, top-channel bounce).
            guard TVFocusTracer.lastPressAt <= startedAt else {
                debugLog("[GuideFocus] clock exit: retarget skipped, user pressed")
                return
            }
            guard let pid = focusedProgramID, let chID = channelID(ofProgram: pid) else { return }
            let anchor = viewportAnchorTime
            if let focused = guideStore.programs[chID]?.first(where: { $0.id == pid }),
               focused.start <= anchor, focused.end > anchor {
                return
            }
            guard let target = programID(forChannel: chID, containing: anchor), target != pid else { return }
            debugLog("[GuideFocus] clock exit: retarget \(pid) -> \(target)")
            for _ in 0..<4 {
                if TVFocusTracer.lastPressAt > startedAt {
                    debugLog("[GuideFocus] clock exit: retarget abandoned, user pressed")
                    break
                }
                Slow.time("focus.clockExitWrite") { focusedProgramID = target }
                try? await Task.sleep(nanoseconds: 60_000_000)
                if focusedProgramID == target { break }
            }
        }
    }

    /// After a LEFT/RIGHT timeline pan, walk focus to the cell at the NEW
    /// viewport anchor column on the same channel row, so the ring rides
    /// the visible window instead of sliding off-screen with the old cell.
    private func retargetFocusToViewportColumn() {
        Task { @MainActor in
            // Runs after the engine has resolved the same press (trace
            // 2026-09-05 13:54: onMoveCommand fires with focus already on the
            // next cell). The ring only needs rescuing when the focused cell
            // has left the viewport; re-anchoring a cell that is still on
            // screen dragged focus back into the wide cell the user had just
            // stepped out of. Let the pan animation start, then check.
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard let pid = focusedProgramID, let chID = channelID(ofProgram: pid) else { return }
            let left = timeAtViewportLeft
            let right = left.addingTimeInterval(TimeInterval((1920 - channelColumnWidth) / pixelsPerHour) * 3600)
            if let focused = guideStore.programs[chID]?.first(where: { $0.id == pid }),
               focused.start < right, focused.end > left {
                return   // still visible: leave the user's target alone
            }
            let anchor = viewportAnchorTime
            guard let target = programID(forChannel: chID, containing: anchor),
                  target != pid else { return }
            debugLog("[GuideFocus] retarget off-screen \(pid) -> \(target)")
            for _ in 0..<4 {
                focusedProgramID = target
                try? await Task.sleep(nanoseconds: 60_000_000)
                if focusedProgramID == target { break }
            }
        }
    }
    #endif

    #if os(tvOS)
    /// Resolve a REAL focusable program id for programmatic focus. Channel-
    /// column cells are intentionally non-focusable on tvOS (only program
    /// cells accept focus), so focus restore must land on a program cell. If
    /// the preferred channel has no guide data (focusTargetProgramID nil; the
    /// very top channel frequently has none), scan forward from it, then
    /// anywhere, for the first channel that DOES. This stops focus from bailing
    /// to the List toggle (the "scroll to top focused the List button" bug).
    // Remote Control #196: mapped guide-action handlers (posted by
    // GuideRemoteDispatch from the hold-press sites).

    /// The notification receivers as an invisible background child, so the
    /// main body chain gains exactly one modifier.
    private func guideRemoteReceivers(proxy: ScrollViewProxy) -> some View {
        Color.clear
            .onReceive(
                NotificationCenter.default.publisher(for: .guideTimelineJump),
                perform: handleTimelineJump
            )
            .onReceive(
                NotificationCenter.default.publisher(for: .guideJumpToNow)
            ) { _ in handleJumpToNow() }
            .onReceive(
                NotificationCenter.default.publisher(for: .guideLeftHoldBegan)
                    .merge(with: NotificationCenter.default.publisher(for: .guideRightHoldBegan))
            ) { _ in
                focusScratch.pendingArrowAction?.cancel()
                focusScratch.pendingArrowAction = nil
            }
            .onReceive(
                NotificationCenter.default.publisher(for: .guidePageStep)
            ) { note in handlePageStep(note, proxy: proxy) }
            .onReceive(
                NotificationCenter.default.publisher(for: .guideOpenGroupSidebar)
            ) { _ in
                // Sidebar mode's hold-Left (Logan 2026-08-06 ruling): the
                // host posts, we answer with the focused programme so the
                // sidebar knows where to restore focus on dismiss.
                //
                // GH #72: a focused programme must NOT be a precondition.
                // An empty group has no cells, so focusedProgramID is nil and
                // the old `let fpid =` binding failed the guard - hold-Left
                // went dead exactly when the sidebar was the only way out.
                // The return id is optional all the way down (the dismiss
                // handler already falls back to resolveFocusProgramID and
                // then to resetFocus), so nil just means "no cell to
                // restore".
                guard RemoteControlStore.shared.useGroupSidebar, !sidebarOpen,
                      let request = onRequestGroupSidebar else { return }
                request(focusedProgramID)
            }
    }

    /// Timeline jump by userInfo["hours"] (signed; negative = earlier).
    /// Same pan + clamp + focus-retarget as the short-press arrows.
    private func handleTimelineJump(_ note: Notification) {
        guard let hours = note.userInfo?["hours"] as? Double else { return }
        withAnimation(.easeOut(duration: 0.3)) {
            if hours < 0 {
                horizontalOffset = min(0, horizontalOffset + pixelsPerHour * -hours)
            } else {
                horizontalOffset = max(maxHorizontalOffset, horizontalOffset - pixelsPerHour * hours)
            }
        }
        retargetFocusToViewportColumn()
    }

    private func handleJumpToNow() {
        reAnchorTimelineToNow()
        retargetFocusToViewportColumn()
    }

    /// Page the focused row by userInfo["step"] channels (signed, clamped).
    /// Same resolve/scroll pattern as the EPG-search jump.
    private func handlePageStep(_ note: Notification, proxy: ScrollViewProxy) {
        guard let step = note.userInfo?["step"] as? Int, step != 0 else { return }
        let currentIdx = focusedProgramID
            .flatMap { channelID(ofProgram: $0) }
            .flatMap { id in channels.firstIndex(where: { $0.id == id }) } ?? 0
        let targetIdx = max(0, min(channels.count - 1, currentIdx + step))
        guard targetIdx != currentIdx, targetIdx < channels.count else { return }
        let targetChannel = channels[targetIdx]
        withAnimation(.easeInOut(duration: 0.25)) {
            proxy.scrollTo(targetChannel.id, anchor: .center)
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            if let target = resolveFocusProgramID(preferringChannel: targetChannel.id) {
                focusedProgramID = target
            }
        }
    }

    private func resolveFocusProgramID(preferringChannel channelID: String?) -> String? {
        if let channelID, let pid = focusTargetProgramID(forChannel: channelID) {
            return pid
        }
        let startIdx = channelID
            .flatMap { id in channels.firstIndex(where: { $0.id == id }) } ?? 0
        if startIdx < channels.count {
            for ch in channels[startIdx...] {
                if let pid = focusTargetProgramID(forChannel: ch.id) { return pid }
            }
        }
        for ch in channels {
            if let pid = focusTargetProgramID(forChannel: ch.id) { return pid }
        }
        return nil
    }
    #endif

    // MARK: - Fixed Time Header (above the scroll body)
    /// The guide's time strip, rendered as a fixed bar ABOVE the
    /// ScrollView. It used to be the `header:` of a pinned `Section`
    /// inside `LazyVStack(pinnedViews: [.sectionHeaders])`, but that
    /// pinned-section-header path drove the DisplayList.Key /
    /// LazyPreference reduce that aborts tvOS 27's AttributeGraph during
    /// scroll-recycle layout. As a plain sibling above the scroll it is
    /// visually identical: it reads `horizontalOffset` directly so the
    /// time labels stay horizontally synced with the program cells.
    @ViewBuilder
    private func guideTimeHeader(geoWidth: CGFloat) -> some View {
        HStack(spacing: 0) {
            (guideIsBroadcast ? Color.clear : Color.cardBackground)
                .frame(width: channelColumnWidth, height: timeHeaderHeight)
                // Broadcast: the clock is a rounded tile like the rail below.
                .background {
                    if guideIsBroadcast {
                        #if os(tvOS)
                        broadcastTile(bottomInset: broadcastGutter,
                                      highlight: clockFocused ? Color.accentPrimary.opacity(0.22) : .clear)
                        #else
                        broadcastTile(bottomInset: broadcastGutter)
                        #endif
                    }
                }
                // Coolwolf (Discord): show the current time in the
                // guide. Top-left corner cell (the mini-player sits
                // top-right), refreshes each minute, and uses the
                // locale-aware format so it honors the device's
                // 12 or 24-hour setting.
                .overlay {
                    #if os(tvOS)
                    GuideCornerClock(fontSize: timeHeaderHeight / max(1, textScale) * 0.4, target: jumpTarget,
                                     onTick: { boundaryRefocusTick(now: $0) })
                    #else
                    GuideCornerClock(fontSize: timeHeaderHeight / max(1, textScale) * 0.4, target: jumpTarget)
                    #endif
                }
                // Tap: back to now. Long press: jump to a day and time
                // (Roman via Discord; Logan 2026-09-06).
                #if os(tvOS)
                .overlay {
                    TVPressOverlay(minimumPressDuration: 0.45,
                                   isFocused: $clockFocused,
                                   canFocus: !chromeFocusHold,
                                   onTap: { snapToNow() },
                                   onLongPress: { showJumpSheet = true })
                }
                // Focus visual: focus reached the cell but nothing showed
                // (trace 2026-09-06 01:16), so it read as a dead corner.
                // `Color` here resolves to the ShapeStyle background, which
                // by default IGNORES THE SAFE AREA: when the time strip sits
                // against the top safe-area edge (layouts where nothing is
                // above it), the focus fill ran up through the inset to the
                // top of the screen at the column's width (TestFlight 1.8.42
                // photo, 2026-10-12). Confine it to the clock cell.
                .background(clockFocused && !guideIsBroadcast ? Color.accentPrimary.opacity(0.22) : Color.clear,
                            ignoresSafeAreaEdges: [])
                .overlay(
                    RoundedRectangle(cornerRadius: guideIsBroadcast ? max(0, broadcastTileRadius - 3) : 8,
                                     style: .continuous)
                        .stroke(Color.accentPrimary, lineWidth: clockFocused ? 3 : 0)
                        .padding(3)
                        .padding(.trailing, guideIsBroadcast ? broadcastGutter : 0)
                        .padding(.bottom, guideIsBroadcast ? broadcastGutter : 0)
                )
                .animation(.easeInOut(duration: 0.12), value: clockFocused)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    focusScratch.clockFrame = frame
                }
                // Down out of the clock: the engine picks the cell whose
                // frame overlaps the clock's column, which is the just-ended
                // programme hidden under the channel column (trace
                // 2026-09-10 17:06:59, cell @-279 with 80 pt showing), so
                // the ring vanished. Land on the row's cell at the anchor
                // column instead, like the Android guide's clock Down.
                .onChange(of: clockFocused) { _, focused in
                    if focused, let origin = focusScratch.radioStopRestorePID,
                       let until = focusScratch.radioStopRestoreUntil, Date() < until {
                        debugLog("[FOCUS] radio stop restore -> \(origin) via=clock-guard reason=clock took focus in teardown result=re-applied")
                        focusedProgramID = origin
                        return
                    }
                    if focused {
                        let f = focusScratch.clockFrame
                        debugLog("[FOCUS] clock focused frame=\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)) column=\(Int(channelColumnWidth)) stripTop=\(Int(f.minY))")
                    }
                    if !focused { retargetAfterClockExit() }
                }
                #else
                .contentShape(Rectangle())
                .onTapGesture { snapToNow() }
                .onLongPressGesture(minimumDuration: 0.4) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    showJumpSheet = true
                }
                #endif
                .sheet(isPresented: $showJumpSheet) {
                    // Days follow the EPG actually loaded (Logan 2026-09-10):
                    // back no further than the grid's history window, ahead
                    // to the last programme end in the store.
                    GuideJumpSheet(daysBack: GuideStore.guideDaysIsAllAvailable
                                           ? guideStore.loadedBackDays()
                                           : GuideStore.activeRetentionDays(),
                                   daysAhead: loadedEpgDaysAhead) { date in
                        showJumpSheet = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            if let date { jump(to: date) } else { snapToNow() }
                        }
                    }
                }
                .overlay(alignment: .trailing) {
                    if !guideIsBroadcast {
                        Rectangle().fill(Color.accentPrimary.opacity(0.2)).frame(width: 1)
                    }
                }
                .zIndex(1)

            timeHeaderRow
                .frame(width: totalGridWidth, height: timeHeaderHeight)
                .modifier(GuideHOffsetModifier(scroll: hScroll))
                .frame(width: geoWidth - channelColumnWidth, height: timeHeaderHeight, alignment: .leading)
                .clipped()
        }
        .frame(width: geoWidth, height: timeHeaderHeight, alignment: .leading)
        .background(Color.appBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color.accentPrimary.opacity(0.15)).frame(height: 1)
        }
        #if os(tvOS)
        // The whole time strip is one focus section whose only focusable is
        // the clock, so Down from the banner description (sidebar mode) or
        // from the group pills (pill mode) lands on the clock wherever the
        // focus was horizontally (Logan 2026-09-06).
        .focusSection()
        #endif
    }

    // MARK: - Time Header
    private var timeHeaderRow: some View {
        ZStack(alignment: .leading) {
            Color.appBackground

            // Only the markers over the visible strip (plus the same 30 min
            // pad the program rows use). The strip spans the whole loaded
            // extent, which at All Available is up to 60 days ahead: about
            // 2,900 half-hour labels, each formatted and laid out on every
            // guide body pass (every D-pad move). 2026-10-04.
            GuideHSliceReader(scroll: hScroll) { sliceOffset in
            let range = visibleTimeRange(sliceOffset: sliceOffset)
            ForEach(hourMarkers(from: range.start, to: range.end), id: \.self) { date in
                let offset = xOffset(for: date)
                // Broadcast reads in hour blocks: hour labels bold and bright,
                // half-hour labels smaller and dimmer. Classic: one weight.
                let tier = GuideTimeLabelTier(broadcast: guideIsBroadcast, date: date)
                VStack(spacing: 0) {
                    #if os(tvOS)
                    Text(timeFormatter.string(from: date).lowercased())
                        .scaledFont(.system(size: 20 * tier.sizeFactor, weight: tier.weight).subtext())
                        .foregroundColor(tier.color)
                    #else
                    // Scale with `guideScale` so shrinking / enlarging
                    // the grid also resizes the time-column labels.
                    // Without this the time strip keeps a fixed 10pt
                    // font while the row / column dimensions stretch,
                    // producing oversized headers at 0.75x and
                    // undersized ones at 1.5x (R3 review finding).
                    Text(timeFormatter.string(from: date).lowercased())
                        .scaledFont(.system(size: 10 * guideScale * tier.sizeFactor, weight: tier.weight).subtext())
                        .foregroundColor(tier.color)
                    #endif
                }
                .offset(x: offset + 8)
            }
            }

            Rectangle().fill(Color.accentPrimary.opacity(0.15))
                .frame(height: 1)
                .offset(y: timeHeaderHeight / 2 - 0.5)
        }
    }

    // MARK: - Program Row
    /// Label for a row with no guide cells: the current programme when the
    /// channel list knows one, else the channel NAME (Logan 2026-09-03:
    /// Xtream event feeds are named after the event) plus the start time
    /// parsed out of that name when it carries one.
    private func emptyRowLabel(for channel: ChannelDisplayItem) -> String {
        if let p = channel.currentProgram, !p.isEmpty { return p }
        if let when = EventTimeParser.startLabel(for: channel.name) {
            return "\(channel.name)  \u{00B7}  \(when)"
        }
        return channel.name
    }

    /// Start-sorted slice of `list` overlapping [from, to). Counts the
    /// comparisons it makes into the [RENDER] line's "programs scanned".
    private func visibleSlice(of list: [GuideProgram], from: Date, to: Date) -> [GuideProgram] {
        guard !list.isEmpty else { return [] }
        func lowerBound(_ date: Date) -> Int {
            var lo = 0, hi = list.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if list[mid].start < date { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        var startIdx = lowerBound(from)
        let endIdx = lowerBound(to)
        var walked = 0
        while startIdx > 0, list[startIdx - 1].end > from {
            startIdx -= 1
            walked += 1
        }
        LiveCensus.noteScan(walked + 2 * Int(log2(Double(list.count)).rounded(.up)))
        guard startIdx < endIdx else { return [] }
        return Array(list[startIdx..<endIdx])
    }

    private func programRow(for channel: ChannelDisplayItem) -> some View {
        ZStack(alignment: .leading) {
            Color.appBackground.opacity(0.5)

            let progs = guideStore.programs[channel.id] ?? []

            // Only this reader re-runs when the viewport crosses a half-hour
            // step; a drag frame inside a step touches none of it.
            GuideHSliceReader(scroll: hScroll) { sliceOffset in
            // Viewport clipping: only render programs overlapping the visible time window
            // plus 30-min padding on each side for smooth scrolling.
            let visibleFraction = -sliceOffset / totalGridWidth
            let visibleWidthFraction = (visibleProgramWidth + hScroll.stepWidth) / totalGridWidth
            let visibleTimeStart = windowStart.addingTimeInterval(Double(visibleFraction) * totalDuration)
            let visibleTimeEnd = visibleTimeStart.addingTimeInterval(Double(visibleWidthFraction) * totalDuration)
            let pad: TimeInterval = 1800 // 30 minutes
            // Hour-aligned slice bounds (iPad drag lag, Logan 2026-10-07): with
            // raw bounds the slice moved on every offset change, so cells
            // entered and left the ForEach on every drag frame and on every
            // release. Rounded outward to the hour, the slice (and the cells
            // SwiftUI keeps) changes only when the viewport crosses an hour.
            let hour: TimeInterval = 3600
            let filterStart = Date(timeIntervalSinceReferenceDate:
                (visibleTimeStart.addingTimeInterval(-pad).timeIntervalSinceReferenceDate / hour).rounded(.down) * hour)
            let filterEnd = Date(timeIntervalSinceReferenceDate:
                (visibleTimeEnd.addingTimeInterval(pad).timeIntervalSinceReferenceDate / hour).rounded(.up) * hour)

            // Task #188: no re-sort. Every GuideStore write path stores each
            // channel's programmes start-sorted (loadFromCache uses a
            // SortDescriptor, mergeProgramInto re-sorts touched lists), and
            // .filter preserves order -- the old per-row per-pass .sorted was
            // a pure allocation + O(n log n) tax on the render path.
            // 2026-09-12: binary-search the window instead of filtering the
            // whole per-channel list on every render pass. The lists are
            // start-sorted (see above), and with the resident window at 72 h a
            // channel carries a few hundred entries while only 3 to 8 are
            // visible, so this row build is now O(log n + visible) rather than
            // O(n). The backward walk picks up a long programme that started
            // before the window and still overlaps it.
            let sortedProgs = GuideRowIdentity.unique(
                visibleSlice(of: progs, from: filterStart, to: filterEnd), channelID: channel.id)

            if sortedProgs.isEmpty {
                // No VISIBLE guide cells - truly EPG-less channels AND channels
                // whose data all falls outside the current window (task #185
                // follow-up: channel 5 had stale out-of-window entries, so the
                // old `progs.isEmpty` gate rendered NOTHING and the row was
                // unreachable by D-pad). Show a tappable/focusable row either
                // way so the channel is always selectable.
                #if os(tvOS)
                // Sized to the visible viewport and pinned there (the row
                // content is offset by horizontalOffset, so -horizontalOffset
                // is the viewport's left edge). The old full-strip width put
                // the button's frame center hours off-screen and the focus
                // engine's candidate scoring always preferred the next row.
                GuideEmptyRowButton(
                    label: emptyRowLabel(for: channel),
                    width: max(1, visibleProgramWidth), rowHeight: rowHeight,
                    channelID: channel.id, focusedRow: $focusedEmptyRowChannelID,
                    cornerRadius: guideIsBroadcast ? broadcastTileRadius : 0
                ) { onSelectChannel(channel) }
                .modifier(GuideHOffsetModifier(scroll: hScroll, sign: -1))
                #else
                Text(emptyRowLabel(for: channel))
                    .scaledFont(.labelSmall.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .frame(width: max(1, visibleProgramWidth), height: rowHeight, alignment: .center)
                    .contentShape(Rectangle())
                    .onTapGesture { onSelectChannel(channel) }
                    .modifier(GuideHOffsetModifier(scroll: hScroll, sign: -1))
                #endif
            } else {
                #if os(tvOS)
                ForEach(Array(sortedProgs.enumerated()), id: \.element.id) { index, prog in
                    let nextStart: Date? = index + 1 < sortedProgs.count ? sortedProgs[index + 1].start : nil
                    programCell(prog, channelItem: channel, nextProgramStart: nextStart,
                                previous: index > 0 ? sortedProgs[index - 1] : nil)
                }
                #else
                // iPad drag lag round 3 (Logan 2026-10-07): the row draws its
                // cells itself (GuideCanvasRow) instead of one SwiftUI view
                // per programme. See GuideCanvasRow for the measurements.
                let slots = canvasSlots(sortedProgs)
                let originX = slots.map(\.x).min() ?? 0
                let sliceWidth = max(1, (slots.map { $0.x + $0.width }.max() ?? 1) - originX)
                GuideCanvasRow(
                    channel: channel, slots: slots, originX: originX,
                    rowHeight: rowHeight, viewportWidth: visibleProgramWidth,
                    shortTimeFormatter: shortTimeFormatter, scroll: hScroll,
                    onSelect: onSelectChannel,
                    onMultiviewIntent: { handleMultiviewIntent(channel: $0) },
                    onWatchCatchup: { ch, gp in handleWatchCatchup(channel: ch, prog: gp) }
                )
                .equatable()
                .frame(width: sliceWidth, height: rowHeight)
                .offset(x: originX)
                // Program cells jumping on release (iPad, Logan 2026-10-08):
                // the release glide is a withAnimation(.easeOut 0.25 s) and the
                // half-hour slice step that the same write crosses changes
                // originX and sliceWidth inside that transaction. SwiftUI then
                // animated this row's frame from the old origin to the new one
                // while the UIKit cell layers (placed at x - originX, actions
                // off) moved at once, so every cell jumped by the origin delta
                // and slid back over 0.25 s. The glide itself lives on the
                // ancestor offset; this row's origin and width always snap.
                .transaction { t in
                    t.animation = nil
                    t.disablesAnimations = true
                }
                #endif
            }
            }

            // Row bottom border (Classic only: Broadcast's gutters separate rows)
            if !guideIsBroadcast {
                Rectangle().fill(Color.accentPrimary.opacity(0.08))
                    .frame(height: 1)
                    .offset(y: rowHeight / 2 - 0.5)
            }
        }
    }

    #if !os(tvOS)
    /// Same geometry `programCell` computes, for the canvas row: grid x and
    /// width per programme, end clamped to the next start, 20 pt minimum.
    private func canvasSlots(_ progs: [GuideProgram]) -> [GuideCanvasSlot] {
        var out: [GuideCanvasSlot] = []
        out.reserveCapacity(progs.count)
        for (i, prog) in progs.enumerated() {
            let clampedStart = max(prog.start, windowStart)
            var maxEnd = min(prog.end, windowEnd)
            if i + 1 < progs.count { maxEnd = min(maxEnd, max(progs[i + 1].start, windowStart)) }
            let x = xOffset(for: clampedStart)
            let rawWidth = CGFloat(maxEnd.timeIntervalSince(clampedStart) / totalDuration) * totalGridWidth
            out.append(GuideCanvasSlot(prog: prog, x: x, width: max(20, rawWidth - cellGap),
                                       start: clampedStart, pointsPerSecond: pixelsPerHour / 3600))
        }
        return out
    }
    #endif

    // MARK: - Program Cell
    private func programCell(_ prog: GuideProgram, channelItem: ChannelDisplayItem, nextProgramStart: Date? = nil,
                             previous: GuideProgram? = nil) -> some View {
        let clampedStart = max(prog.start, windowStart)
        let clampedEnd   = min(prog.end, windowEnd)
        // Clamp end to the next program's start to prevent overlap
        let maxEnd: Date = {
            if let next = nextProgramStart {
                let clampedNext = max(next, windowStart)
                return min(clampedEnd, clampedNext)
            }
            return clampedEnd
        }()
        let x = xOffset(for: clampedStart)
        let rawWidth = CGFloat(maxEnd.timeIntervalSince(clampedStart) / totalDuration) * totalGridWidth
        let width = max(20, rawWidth - cellGap)

        // How much of the cell is hidden behind the channel column?
        // screenX = channelColumnWidth + horizontalOffset + x
        // If screenX < channelColumnWidth, the difference is the hidden portion.
        // The clip follows the live offset inside GuideCellClipReader, so a
        // drag frame re-runs the reader, not this function.
        let columnWidth = channelColumnWidth

        // The program cell now owns the `.focused(focusedProgramID, equals:)`
        // binding internally (on its single SwiftUI-native focusable). There
        // is no longer a competing UIKit overlay, so the binding is safe and
        // is what the focus-restore handlers drive. tvOS passes the binding;
        // iOS uses the no-binding init.
        #if os(tvOS)
        // Sticky labels (Logan 2026-10-11): the airing cell keeps a minimum
        // visible width, and the cell after it pins its text past that.
        let now = Date()
        let isLive = prog.start <= now && prog.end > now
        let previousLive: (x: CGFloat, width: CGFloat)? = previous.flatMap { p in
            guard p.start <= now, p.end > now else { return nil }
            let pStart = max(p.start, windowStart)
            let pEnd = min(min(p.end, windowEnd), max(prog.start, windowStart))
            let pWidth = max(20, CGFloat(pEnd.timeIntervalSince(pStart) / totalDuration) * totalGridWidth - cellGap)
            return (xOffset(for: pStart), pWidth)
        }
        return GuideCellPinReader(scroll: hScroll, cellX: x, cellWidth: width, isLive: isLive,
                                  previousLive: previousLive,
                                  minVisible: Self.liveMinVisibleWidth) { leadingClip, extra in
        GuideProgramButton(
            prog: prog, channelItem: channelItem, width: width + extra, rowHeight: rowHeight,
            leadingClip: leadingClip,
            shortTimeFormatter: shortTimeFormatter,
            onSelect: onSelectChannel,
            onMultiviewIntent: { handleMultiviewIntent(channel: $0) },
            onWatchCatchup: { ch, gp in handleWatchCatchup(channel: ch, prog: gp) },
            focusedProgramID: $focusedProgramID,
            sidebarOpen: sidebarOpen,
            compact: previewMode,
            drawnStart: clampedStart,
            pointsPerSecond: pixelsPerHour / 3600
        )
        .equatable()
        }
        .offset(x: x, y: 0)
        #else
        return GuideCellClipReader(scroll: hScroll, cellX: x, cellWidth: width, columnWidth: columnWidth) { leadingClip in
        GuideProgramButton(
            prog: prog, channelItem: channelItem, width: width, rowHeight: rowHeight,
            leadingClip: leadingClip,
            shortTimeFormatter: shortTimeFormatter,
            onSelect: onSelectChannel,
            onMultiviewIntent: { handleMultiviewIntent(channel: $0) },
            onWatchCatchup: { ch, gp in handleWatchCatchup(channel: ch, prog: gp) }
        )
        .equatable()
        }
        .offset(x: x, y: 0)
        #endif
    }

    #if os(tvOS)
    /// Before any cell has focus, the banner shows what is on the first
    /// channel now (never an empty banner over a full guide).
    private func seedPreviewIfNeeded() {
        guard previewMode, GuidePreviewState.shared.program == nil,
              let ch = channels.first,
              let live = guideStore.liveProgram(for: ch.id) else { return }
        GuidePreviewState.shared.set(live, ch)
    }
    #endif

    /// Height under the last row that is not rows (iPad bottom-pill
    /// clearance); the now line stops above it.
    private var guideRowsBottomClearance: CGFloat {
        #if os(iOS)
        return PadTabPill.isActive ? PadTabPill.clearanceUnderSafeArea : 0
        #else
        return 0
        #endif
    }

    // MARK: - Time Indicator Line
    private func timeIndicatorLine(screenWidth: CGFloat, now: Date = Date(), offset: CGFloat) -> some View {
        let x = xOffset(for: now)
        let screenX = channelColumnWidth + offset + x
        // Only show if it's within the visible program area
        let visible = screenX >= channelColumnWidth && screenX <= screenWidth
        return Rectangle()
            .fill(Color.statusLive)
            .frame(width: 2)
            .frame(maxHeight: .infinity)
            .offset(x: screenX)
            .opacity(visible ? 1 : 0)
    }

    // MARK: - Multiview Staging (v1.7.x)

    /// Top-edge banner shown while `MultiviewStore.shared.isStagingFromGuide`
    /// is true. Surfaces the current tile count plus Play and Done
    /// actions. Tapping a channel in the Guide while this banner is
    /// showing toggles that channel in/out of the multiview pile
    /// instead of starting playback. See `handleMultiviewIntent(channel:)`
    /// for the toggle logic.
    ///
    /// v1.7.3 (Freyguy1975 Discord 2026-05-11): added the Play button.
    /// Tapping Done only exits staging mode; users on Apple TV had no
    /// obvious path from "I've staged 3 channels" to "start watching
    /// them." Play flips `PlayerSession.mode` to `.multiview` without
    /// re-seeding (the staged tiles are already in
    /// `MultiviewStore.tiles`), which mounts `MultiviewContainerView`
    /// against them via the existing observer at `HomeView.swift:3583`.
    ///
    /// The banner is wrapped in `.focusSection()` on tvOS so the focus
    /// engine treats the button row as one reachable region. The host
    /// view places the banner inside a `VStack` on tvOS (so spatial
    /// focus routes from the topmost guide row up into the banner) and
    /// inside `safeAreaInset(edge: .top)` on iOS (so the banner stays
    /// pinned during scroll).
    private var stagingBanner: some View {
        MultiviewStagingBanner(activeServer: servers.first(where: { $0.isActive }) ?? servers.first)
    }

    /// Toast bubble for staging-mode add / remove confirmations.
    /// Auto-dismisses after ~2.5s via `showStagingToast(_:)`.
    private func stagingToastView(_ text: String) -> some View {
        Text(text)
            #if os(tvOS)
            .scaledFont(.system(size: 22, weight: .semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            #else
            .scaledFont(.subheadline.weight(.semibold))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            #endif
            .foregroundColor(.white)
            .background(
                Capsule()
                    .fill(Color.black.opacity(0.85))
            )
            .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
    }

    /// Sets `stagingToast` and schedules an auto-clear ~2.5s later.
    /// Idempotent against rapid successive calls: the second toast
    /// replaces the first, and only the latest message's auto-clear
    /// will null out the state.
    private func showStagingToast(_ message: String) {
        stagingToast = message
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run {
                if stagingToast == message { stagingToast = nil }
            }
        }
    }

    /// Routes a channel selection through the staging-mode toggle:
    /// the first invocation (when staging isn't yet active) wipes
    /// the existing pile and switches the flag on so subsequent
    /// single-taps in the Guide flow back through this same method.
    /// Already-staged channels get removed; not-yet-staged channels
    /// get added. Hitting the hard cap auto-exits staging.
    private func handleMultiviewIntent(channel: ChannelDisplayItem) {
        // First entry: wipe and flip the flag. Subsequent calls just
        // toggle (the flag is already true and the pile is whatever
        // the user has built so far).
        // A running Multiview (on the phone, or feeding a receiver as the
        // composite) takes the channel as one more tile instead of a fresh
        // pile (device log 2026-10-07 13:30:15: the wipe stopped the
        // composite cast and left the new tile playing hidden).
        // A single session (incl. the mini player) becomes staged channel 1
        // rather than growing into a grid (PlayerSession).
        let activeServer = servers.first(where: { $0.isActive }) ?? servers.first
        switch PlayerSession.shared.handleLiveTVMultiviewIntent(channel, server: activeServer) {
        case .added, .alreadyPlaying:
            showStagingToast("Added \(channel.name)")
        case .removed:
            showStagingToast("Removed \(channel.name)")
        case .maxReached:
            showStagingToast("Maximum \(multiviewStore.maxTiles) streams reached")
        case .alreadyAdded:
            showStagingToast("Already added")
        case .unresolvable:
            showStagingToast("\(channel.name) has no playable stream")
        }
    }

    // MARK: - Helpers

    /// Catch-up: resolve the aired programme into a playable timeshift URL
    /// and present the player. Silences any live/multiview session FIRST
    /// (the recordings-pattern teardown) so live audio can't keep playing
    /// under the catch-up programme. Resolve failures (missing XC password,
    /// unsupported server type) surface as an alert.
    private func handleWatchCatchup(channel: ChannelDisplayItem, prog: GuideProgram) {
        guard ChannelStore.shared.activeServer != nil else { return }
        PlayWhereRouter.shared.request(title: prog.title, item: .nonLive) {
            resolveCatchup(channel: channel, prog: prog)
        }
    }

    private func resolveCatchup(channel: ChannelDisplayItem, prog: GuideProgram) {
        guard let server = ChannelStore.shared.activeServer else { return }
        Task { @MainActor in
            do {
                let pb = CatchupResumeStore.prepare(try await CatchupSupport.resolve(
                    server: server,
                    channel: channel,
                    programTitle: prog.title,
                    programStart: prog.start,
                    programEnd: prog.end
                ), channelID: channel.id)
                // Unified pipeline (task #147): catch-up plays in the
                // SAME container/chrome as live on every platform (resume,
                // pinch-to-mini, Options, readout). The legacy mpv cover is
                // no longer reached, even with the dev mpv engine on.
                PlayerSession.shared.beginCatchup(pb)
            } catch {
                debugLog("[CATCHUP] resolve failed for \(channel.name) \(prog.title): \(error)")
                catchupErrorTitle = DispatcharrRateLimitCopy.catchupAlertTitle(error)
                catchupErrorMessage = PlaybackFailure.catchupAlertMessage(error)
            }
        }
    }

    /// [GUIDE] visible window vs what the store holds: the time span on
    /// screen, the resident span and the loaded programme extent, plus the
    /// viewport width the slice math used. A visible span outside the
    /// resident one, or a width that is not the screen's, shows here.
    private static let visibleWindowFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    private func logVisibleWindow(offset: CGFloat, reason: String) {
        let f = Self.visibleWindowFormatter
        let visStart = windowStart.addingTimeInterval(Double(-offset) / Double(pixelsPerHour) * 3600)
        let visEnd = visStart.addingTimeInterval(Double(visibleProgramWidth) / Double(pixelsPerHour) * 3600)
        let resident = guideStore.residentSpan.map { "\(f.string(from: $0.start))..\(f.string(from: $0.end))" } ?? "none"
        let loaded = guideStore.loadedProgramCount > 0
            ? "\(f.string(from: guideStore.loadedMinProgramStart))..\(f.string(from: guideStore.loadedMaxProgramEnd))"
            : "none"
        debugLog("[GUIDE] visible window \(f.string(from: visStart))..\(f.string(from: visEnd)) (\(reason), width \(Int(visibleProgramWidth))pt) resident \(resident) loaded \(loaded) programs \(guideStore.loadedProgramCount)")
    }

    private func xOffset(for date: Date) -> CGFloat {
        let elapsed = date.timeIntervalSince(windowStart)
        return CGFloat(elapsed / totalDuration) * totalGridWidth
    }

    /// Consume a pending EPG-search "jump to program" target (stashed
    /// in UserDefaults by SearchView) and scroll the guide to that
    /// channel + start time. Idempotent and guarded: it clears the
    /// keys only once a matching, loaded channel exists, so an early
    /// call (channels not yet present) leaves the target for a later
    /// retry via `.task(id: channels.count)`. The horizontal position
    /// uses the same `xOffset(for:)` date→pixel map the now-line uses,
    /// biased a little right of the channel column.
    /// GH #71: number-entry target. Rides the same stash + notification
    /// path the EPG-search jump uses (`consumePendingGuideJump` owns the
    /// scroll, and on tvOS the focus hand-off to the row's airing
    /// programme), aimed at "now" so the row lands on the live column.
    @MainActor
    private func jumpToChannelByNumber(_ item: ChannelDisplayItem) {
        let defaults = UserDefaults.standard
        defaults.set(item.id, forKey: "guideJumpChannelID")
        defaults.set(Date().timeIntervalSince1970, forKey: "guideJumpStart")
        NotificationCenter.default.post(name: .aerioJumpToGuideProgram, object: nil)
    }

    @MainActor
    private func consumePendingGuideJump(proxy: ScrollViewProxy) {
        let defaults = UserDefaults.standard
        guard let channelID = defaults.string(forKey: "guideJumpChannelID"),
              let startTS = defaults.object(forKey: "guideJumpStart") as? Double,
              channels.contains(where: { $0.id == channelID })
        else { return }
        defaults.removeObject(forKey: "guideJumpChannelID")
        defaults.removeObject(forKey: "guideJumpStart")
        let start = Date(timeIntervalSince1970: startTS)
        focusScratch.guideJumpTask?.cancel()
        // A top-of-guide jump still re-asserting the first row would pull
        // focus back up. The newest jump wins.
        scrollToTopTask?.cancel()
        scrollToTopTask = nil
        #if os(tvOS)
        let startedAt = Date()
        #endif
        focusScratch.guideJumpTask = Task { @MainActor in
            // Let the guide's own initial scroll-to-now settle first.
            try? await Task.sleep(nanoseconds: 250_000_000)
            if Task.isCancelled { return }
            #if os(tvOS)
            // An arrow pressed in this wait is the user's next move, made
            // from where focus was: scrolling away now would strand focus
            // off screen (#125 simulator: Down 217 ms after Select moved a
            // row, then the jump scrolled the grid to the number's row).
            if userMovedSince(startedAt) {
                debugLog("🧭 [GuideFocus] guide jump yielded before scrolling: the user moved")
                return
            }
            #endif
            withAnimation(.easeInOut(duration: 0.3)) {
                proxy.scrollTo(channelID, anchor: .center)
                let lead = pixelsPerHour * 0.25
                horizontalOffset = min(0, max(maxHorizontalOffset, -xOffset(for: start) + lead))
            }
            #if os(tvOS)
            await focusJumpedRow(channelID, at: start, proxy: proxy, since: startedAt)
            #endif
        }
    }

    #if os(tvOS)
    /// Focus the jumped-to row's cell at `time` (see `jumpFocusTarget`). A
    /// row scrolled in from off screen may not exist yet, so one focus write
    /// can be dropped. So re-assert, as the return-from-player refocus does,
    /// with the column snap stood down so this is the only writer.
    @MainActor
    private func focusJumpedRow(_ channelID: String, at time: Date, proxy: ScrollViewProxy,
                                since startedAt: Date) async {
        defer { focusScratch.endVerticalSnapIfLive() }
        guideFocusTargetChannelID = channelID
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard !Task.isCancelled else { return }
        let target = jumpFocusTarget(forChannel: channelID, at: time)
        focusScratch.columnSnapTask?.cancel()
        focusScratch.columnSnapTask = nil
        focusScratch.columnSnapTarget = nil
        focusScratch.verticalSnapInFlight = true
        _ = await assertJumpFocus(target, label: "guide jump", since: startedAt) {
            proxy.scrollTo(channelID, anchor: .center)
        }
    }

    /// The user moved (an arrow press, or a move command from a swipe)
    /// after `date`.
    private func userMovedSince(_ date: Date) -> Bool {
        GuideArrowPressEdges.lastArrowDownAt > date || focusScratch.lastUserMoveAt > date
    }

    /// Where focus sits, in jump terms.
    private var currentJumpFocus: GuideJumpFocus? {
        if let pid = focusedProgramID { return .program(pid) }
        if let channelID = focusedEmptyRowChannelID { return .emptyRow(channelID) }
        return nil
    }

    private func writeJumpFocus(_ target: GuideJumpFocus) {
        switch target {
        case .program(let id): focusedProgramID = id
        case .emptyRow(let channelID): focusedEmptyRowChannelID = channelID
        }
    }

    /// The cell a jump to `channelID` at `time` focuses: one the row really
    /// draws in view. The program airing at `time` when the row draws it,
    /// else the drawn program nearest `time`, else the row's empty-row cell
    /// (no guide data, or none in the visible hours). The old target fell
    /// back to the channel's first program, often hours before the visible
    /// window and so never drawn: the write went nowhere and focus stayed on
    /// the row it came from (#125 simulator, "set=... got=nil" for every
    /// attempt). The row also builds cells up to about 90 minutes past each
    /// edge of the view; one of those is the last resort, since a row that
    /// builds any program cell draws no empty-row cell.
    private func jumpFocusTarget(forChannel channelID: String, at time: Date) -> GuideJumpFocus {
        let progs = guideStore.programs[channelID] ?? []
        func distance(_ p: GuideProgram) -> TimeInterval {
            if p.start <= time && time < p.end { return 0 }
            return min(abs(p.start.timeIntervalSince(time)), abs(p.end.timeIntervalSince(time)))
        }
        func nearest(from: Date, to: Date) -> GuideProgram? {
            visibleSlice(of: progs, from: from, to: to).min { distance($0) < distance($1) }
        }
        let viewStart = timeAtViewportLeft
        let viewEnd = viewStart.addingTimeInterval(Double(visibleProgramWidth / totalGridWidth) * totalDuration)
        if let onScreen = nearest(from: viewStart, to: viewEnd) { return .program(onScreen.id) }
        let built = visibleTimeRange(sliceOffset: horizontalOffset)
        let hour: TimeInterval = 3600
        let builtStart = Date(timeIntervalSinceReferenceDate:
            (built.start.timeIntervalSinceReferenceDate / hour).rounded(.down) * hour)
        let builtEnd = Date(timeIntervalSinceReferenceDate:
            (built.end.timeIntervalSinceReferenceDate / hour).rounded(.up) * hour)
        if let offScreen = nearest(from: builtStart, to: builtEnd) { return .program(offScreen.id) }
        return .emptyRow(channelID)
    }

    /// Writes a jump's focus target until it sticks. It yields at once to a
    /// move the user made after the jump began (`startedAt`). After the
    /// first write it retries only while focus stays where that write left
    /// it (a dropped write), and stops on any other landing, the rule the
    /// column snap follows: a later landing is the user's, or the engine's,
    /// and is kept. Returns true when focus landed on the target.
    @MainActor
    private func assertJumpFocus(_ target: GuideJumpFocus, label: String, since startedAt: Date,
                                 reveal: () -> Void) async -> Bool {
        var firstLanding: GuideJumpFocus??
        for attempt in 0..<8 {
            if Task.isCancelled { return false }
            if userMovedSince(startedAt) {
                debugLog("🧭 [GuideFocus] \(label) yielded: the user moved (attempt \(attempt))")
                return false
            }
            if let firstLanding, currentJumpFocus != firstLanding {
                debugLog("🧭 [GuideFocus] \(label) stopped: focus moved on to \(currentJumpFocus?.description ?? "nil") (attempt \(attempt))")
                return false
            }
            reveal()
            writeJumpFocus(target)
            try? await Task.sleep(nanoseconds: 70_000_000)
            if Task.isCancelled { return false }
            let landed = currentJumpFocus
            debugLog("🧭 [GuideFocus] \(label) attempt=\(attempt) set=\(target) got=\(landed?.description ?? "nil")")
            if landed == target { return true }
            if firstLanding == nil { firstLanding = .some(landed) }
        }
        return false
    }
    #endif

    /// Time span the program area shows at the current horizontal offset,
    /// padded 30 min each side. Shared by the program rows and the time strip
    /// so both build only what is on screen.
    /// `sliceOffset` is the step-aligned offset from `GuideHScroll`: at most
    /// one step left of the real viewport edge, so the end gets one step more.
    private func visibleTimeRange(sliceOffset: CGFloat) -> (start: Date, end: Date) {
        let visibleFraction = -sliceOffset / totalGridWidth
        let visibleWidthFraction = (visibleProgramWidth + hScroll.stepWidth) / totalGridWidth
        let visibleTimeStart = windowStart.addingTimeInterval(Double(visibleFraction) * totalDuration)
        let visibleTimeEnd = visibleTimeStart.addingTimeInterval(Double(visibleWidthFraction) * totalDuration)
        let pad: TimeInterval = 1800 // 30 minutes
        return (visibleTimeStart.addingTimeInterval(-pad), visibleTimeEnd.addingTimeInterval(pad))
    }

    private func hourMarkers(from: Date, to: Date) -> [Date] {
        var markers: [Date] = []
        let cal = Calendar.current
        let lower = max(windowStart, from.addingTimeInterval(-1800))
        let upper = min(windowEnd, to)
        var comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: lower)
        let m = comps.minute ?? 0
        if m < 30 {
            comps.minute = 30
        } else {
            comps.minute = 0
            comps.hour = (comps.hour ?? 0) + 1
        }
        comps.second = 0
        guard var cursor = cal.date(from: comps) else { return markers }

        while cursor < upper {
            markers.append(cursor)
            cursor = cursor.addingTimeInterval(1800)
        }
        #if os(tvOS)
        LiveCensus.noteMarkers(markers.count)
        #endif
        return markers
    }
}

// MARK: - Guide Channel Button (own @FocusState for tvOS highlight)
/// Literal wall-clock time of day shown in the Guide's top-left corner
/// cell (Coolwolf, Discord request) - the time of day, not anything to do
/// with the program schedule. Self-contained and Timer-driven: it paints
/// the current time immediately on appear, then re-paints every 30s. A
/// schedule-driven view did not reliably paint this in the pinned guide
/// header on tvOS (the corner read blank), so this uses a plain Timer and
/// @State instead. The locale-aware hour/minute format honors the
/// device's 12 or 24-hour setting.
private struct GuideCornerClock: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let fontSize: CGFloat
    /// Jump target while the guide is away from now; drawn in the accent.
    var target: Date? = nil
    /// tvOS: the guide's boundary refocus rides this tick (every 15 s).
    var onTick: ((Date) -> Void)? = nil
    @State private var now = Date()
    private let tick = Timer.publish(every: 15, on: .main, in: .common).autoconnect()
    /// Re-render when the Time Format setting changes.
    @AppStorage(ClockFormat.defaultsKey) private var timeFormatMode = "system"

    var body: some View {
        Group {
            if let target {
                let day = DateFormatter(); let _ = day.setLocalizedDateFormatFromTemplate("EEE")
                Text("\(day.string(from: target)) \(ClockFormat.short().string(from: target))")
                    .foregroundColor(Color.contrastText(.accentPrimary))
            } else {
                Text(ClockFormat.short().string(from: now))
                    .foregroundColor(.textPrimary)
            }
        }
        .scaledFont(.system(size: fontSize, weight: .semibold).monospacedDigit())
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .padding(.horizontal, 4)
        .onReceive(tick) { date in
            // Re-render only when the shown minute changes.
            if Int(date.timeIntervalSince1970 / 60) != Int(now.timeIntervalSince1970 / 60) { now = date }
            onTick?(date)
        }
    }
}

#if os(tvOS)
/// The constant band across the top of every tvOS guide channel cell (Logan
/// 2026-09-16). It carries the channel number at the top LEFT and the
/// favorite star / catch-up clock at the top RIGHT, and it is reserved on
/// EVERY row whatever that row carries, so the logo below it always starts
/// at the same Y and the rows stay geometrically identical. Because the
/// number lives here, there is no number COLUMN on tvOS any more: the logo
/// and the name center in the full cell width in every toggle state.
private struct GuideGlyphBand: ViewModifier {
    /// Observes the theme itself. Every stored input of this modifier is a
    /// plain value (sizes, the number, four flags), so when the host cell's
    /// body re-ran on an accent change SwiftUI compared the new modifier to
    /// the old one, found it equal, and skipped this body: the clock, the
    /// radio glyph, and the number kept the accent they were first drawn
    /// with (tvOS simulator 2026-11-06: Custom Accent Color flipped, the
    /// time labels recolored, the channel column badges did not, with
    /// GuideChannelRow bodies logged as evaluated). Reading the object here
    /// makes the accent one of this body's own dependencies.
    @ObservedObject private var themeLive = ThemeManager.shared
    let height: CGFloat
    let glyphSize: CGFloat
    let numberSize: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let number: String
    let showsNumber: Bool
    let showsFavorite: Bool
    let showsCatchup: Bool
    let showsRadio: Bool

    /// Width of one trailing glyph slot. The three trailing marks (star,
    /// radio, catch-up clock) pack against the trailing corner in that
    /// order, and an absent mark takes no slot (Android parity): the clock
    /// keeps the corner when shown, the radio glyph sits one slot before
    /// the clock or takes the corner without it, and the star sits
    /// immediately before whichever of the two are present, or takes the
    /// corner when neither is. The marks stay in the band, not after the
    /// name, so they never wander with the name's length.
    private var slotWidth: CGFloat { glyphSize + 6 }

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                if showsNumber {
                    Text(number)
                        .scaledFont(.system(size: numberSize, weight: .bold, design: .monospaced))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .foregroundColor(Color.contrastText(.textTertiary))
                        .padding(.leading, leadingInset)
                }
                Spacer(minLength: 0)
                // Packed slots, left to right: favorite star, radio, catch-up
                // clock. Only the marks shown take a slot.
                glyphSlot(showsFavorite) {
                    Image(systemName: "star.fill")
                        .scaledFont(.system(size: glyphSize))
                        .foregroundColor(.statusWarning)
                }
                glyphSlot(showsRadio) {
                    Image(systemName: "radio")
                        .scaledFont(.system(size: glyphSize, weight: .semibold))
                        .foregroundColor(.accentPrimary)
                        .accessibilityLabel("Radio")
                }
                glyphSlot(showsCatchup) {
                    Image(systemName: "clock.arrow.circlepath")
                        .scaledFont(.system(size: glyphSize, weight: .semibold))
                        .foregroundColor(.accentPrimary)
                }
            }
            .padding(.trailing, trailingInset)
            // Fixed height, top aligned: what the number and the glyphs do
            // not use is the gap between the band and the logo.
            .frame(maxWidth: .infinity)
            .frame(height: height, alignment: .top)
            .allowsHitTesting(false)
            content
        }
    }

    /// One trailing slot: the mark at the fixed slot width when shown,
    /// nothing at all when not, so empty slots collapse.
    @ViewBuilder
    private func glyphSlot<Mark: View>(_ shown: Bool, @ViewBuilder mark: () -> Mark) -> some View {
        if shown {
            mark()
                .frame(width: slotWidth, height: glyphSize + 4, alignment: .trailing)
        }
    }
}
#endif

private struct GuideChannelButton: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let channel: ChannelDisplayItem
    /// Channel cell size, so the logo can grow into the space a hidden
    /// number and/or name frees up without changing the column or row.
    let columnWidth: CGFloat
    let rowHeight: CGFloat
    let onSelect: (ChannelDisplayItem) -> Void
    @EnvironmentObject private var favoritesStore: FavoritesStore
    /// GH #19 (Android parity): hide the channel number in the guide rail.
    /// Same key as the List view's toggle; the guide's logo is gated by
    /// logoURL presence only, so this is the guide's first appearance flag.
    @KeyedAppStorage("ui.showChannelNumbers") private var showChannelNumbers = true
    /// GH #73 (ant462, filed on Android; applied here for parity): hide the
    /// channel NAME text in the guide rail, leaving logo and number.
    @KeyedAppStorage("ui.showChannelNames") private var showChannelNames = true
    /// Settings > Live TV > Logo Size. Multiplies the logo box this row
    /// would draw today; growth is capped at the room the cell has.
    @KeyedAppStorage(liveTVLogoSizeKey) private var logoSizePercent = liveTVLogoSizeDefault
    private var logoFactor: CGFloat { LiveTVLogoSize.factor(logoSizePercent) }
    /// Widest channel number on screen, and the app-wide Text Size: the
    /// tvOS number column is measured from both (see `ChannelNumberColumn`).
    @Environment(\.aerioChannelNumberChars) private var numberChars
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.liveSearchMatchLines) private var searchMatchLines

    /// Rail logo sizing. Both shown keeps the stock box; a hidden number
    /// and/or name lets the box grow to the cell's free width and height.
    /// `iconClear` keeps the grown box below the top-trailing star and
    /// catch-up clock; the line heights approximate the rail's text rows.
    private enum LogoMetrics {
        #if os(tvOS)
        static let stockWidth: CGFloat = 72
        static let stockHeight: CGFloat = 48
        static let horizontalPadding: CGFloat = 8
        /// LEADING inset for the channel column, deliberately smaller than
        /// the trailing one (Logan 2026-09-16): the number column starts at
        /// the cell's left edge, so every point saved here goes to the
        /// channel name, which used to truncate ("NBC Sports NO...").
        static let leadingPadding: CGFloat = 8
        /// tvOS no longer stacks the number with the logo: it lives in the
        /// band across the top of the cell. Kept for the shared arithmetic.
        static let numberLine: CGFloat = 26
        static let nameLine: CGFloat = 22
        static let textGap: CGFloat = 4
        static let inset: CGFloat = 8
        static let iconClear: CGFloat = 26
        /// Point size of the favorite star and the catch-up clock.
        static let glyphSize: CGFloat = 14
        /// Point size of the channel number inside the band. One point under
        /// the old 22 pt column so a monospaced bold line fits the 22 pt band.
        static let bandNumberSize: CGFloat = 18
        /// Constant band across the TOP of every tvOS guide channel cell
        /// (Logan 2026-09-16): channel number on the left, favorite star and
        /// catch-up clock on the right. Every row reserves it whatever it
        /// carries, so the rows stay geometrically identical and the logo
        /// below always starts at the same Y.
        static let glyphBand: CGFloat = 22
        #else
        static let stockWidth: CGFloat = 40
        static let stockHeight: CGFloat = 28
        static let horizontalPadding: CGFloat = 4
        /// Phone / iPad keep a symmetric inset.
        static let leadingPadding: CGFloat = 4
        static let nameLine: CGFloat = 12
        static let numberLine: CGFloat = 10
        static let textGap: CGFloat = 4
        static let inset: CGFloat = 4
        static let iconClear: CGFloat = 14
        #endif
    }

    #if os(tvOS)
    /// tvOS has no trailing width gutter and no leading glyph column (Logan
    /// 2026-09-16): the favorite star and the catch-up clock sit back in the
    /// top-right corner, inside a constant-height band every row reserves,
    /// so the logo and name are centered in ALL of the width below it.
    #else
    /// Top inset for a grown logo: clears the corner icons when present.
    private var logoTopInset: CGFloat {
        favoritesStore.isFavorite(channel.id) || channel.hasCatchup
            ? LogoMetrics.iconClear : LogoMetrics.inset
    }
    #endif

    #if !os(tvOS)
    /// The logo box for the current toggles, or nil for the stock box (both
    /// shown, or a cell too small to grow without crowding the icons).
    private var grownLogoSize: CGSize? {
        // The slot ChannelBadge is handed: the whole cell minus its padding
        // and minus whatever the text lines cost. The badge splits it
        // internally.
        //
        // tvOS (Logan 2026-09-16): the rail is 240 x 110, so three stacked
        // lines squeezed the logo to a sliver. The number sits in its own
        // column on the LEFT there, so it costs WIDTH, not height, and with
        // both toggles on the logo now genuinely grows instead of falling
        // back to the stock box. iPhone / iPad keep the stacked layout, so
        // the number still costs a line of height.
        let width = columnWidth - LogoMetrics.leadingPadding - LogoMetrics.horizontalPadding
        var textHeight: CGFloat = 0
        if showChannelNames { textHeight += LogoMetrics.nameLine }
        #if !os(tvOS)
        if showChannelNumbers { textHeight += LogoMetrics.numberLine }
        #endif
        if textHeight > 0 { textHeight += LogoMetrics.textGap }
        // The badge is handed the FULL height between the insets and
        // subtracts its own text lines; subtracting them here as well shrank
        // the logo twice over (Logan 2026-09-16, tvOS rail). `logoHeight` is
        // the same arithmetic, used only for the "is there room to grow"
        // guard below.
        let height = rowHeight - logoTopInset - LogoMetrics.inset
        let logoHeight = height - textHeight
        // What is left for the LOGO once the number column takes its share,
        // for the "is there room to grow" test only; the badge does the
        // exact split itself.
        #if os(tvOS)
        let logoWidth = showChannelNumbers
            ? width - ChannelNumberColumn.width(characters: numberChars,
                                                fontSize: 22 * max(1, textScale)) - 10
            : width
        #else
        let logoWidth = width
        #endif
        guard logoWidth >= LogoMetrics.stockWidth,
              logoHeight >= LogoMetrics.stockHeight else { return nil }
        return CGSize(width: width, height: height)
    }
    #endif

    var body: some View {
        let _ = TabProbe.body("GuideChannelRow", key: channel.id)
        #if os(tvOS)
        // Non-focusable label on tvOS, users select program cells to play.
        // This prevents focus from jumping to the channel column when scrolling down.
        // tvOS long-press overlay lets users still manage favorites from here
        // without having to switch to List view.
        // Star directly left of the catch-up clock in the top-right corner,
        // alone in the corner when the channel has no archive (Logan
        // 2026-09-05: the two badges sat on top of each other).
        // The favorite star is drawn by ChannelBadge in the LEADING column
        // now, not as a top-trailing overlay.
        channelLabel
            .overlay(alignment: .bottomTrailing) {
                KeptChannelBadge(channelID: channel.id)
                    .padding(.trailing, 6)
                    .padding(.bottom, 4)
            }
        #else
        channelLabel
            .overlay(alignment: .bottomTrailing) {
                KeptChannelBadge(channelID: channel.id)
                    .padding(.trailing, 3)
                    .padding(.bottom, 2)
            }
            // Program-only search match (Android GuideGrid match line): one
            // ellipsized accent line, also read by VoiceOver.
            .overlay(alignment: .bottom) {
                if let line = searchMatchLines[channel.id] {
                    Text(line)
                        .scaledFont(.system(size: 9, weight: .semibold))
                        .foregroundColor(.contrastText(.accentPrimary))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 3)
                        .frame(maxWidth: .infinity)
                        .background(Color.cardBackground.opacity(0.92))
                        .accessibilityLabel("matched: \(line)")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { onSelect(channel) }
            .overlay(alignment: .topTrailing) {
                // Tappable favorite star (issue #35). This used to be a
                // display-only star (drawn only when already favorited)
                // plus a hidden long-press contextMenu, so iPad users had
                // no visible way to ADD a favorite from the guide, which is
                // where iPad lands by default. The recurring "can't add
                // favorites for Xtream" reports (#18, #35) were really this
                // discoverability gap, not an XC bug. The star is now always
                // visible and toggles on tap: a subtle outline when not
                // favorited, filled gold when favorited. The contextMenu is
                // dropped on purpose: a parent .contextMenu steals a child
                // Button's tap (see feedback_context_menu_limitation).
                // Star only on favorites (Logan 2026-09-05: the outline on
                // every channel collided with the catch-up clock; the long
                // press menu adds favorites now). Sits left of the clock when
                // both show.
                // Display only: favorites are added and removed from the
                // long-press menu (Logan 2026-09-05).
                // Centred on the same line as the 9pt catch-up clock (top 3 +
                // 4.5 = 7.5): 2 + 11 / 2 = 7.5 (Logan 2026-09-09: the star sat
                // below the clock).
                if favoritesStore.isFavorite(channel.id) {
                    Image(systemName: "star.fill")
                        .scaledFont(.system(size: 11, weight: .semibold))
                        .foregroundColor(.statusWarning)
                        .padding(.top, 2)
                        .padding(.trailing, channel.hasCatchup ? 17 : 3)
                        .allowsHitTesting(false)
                }
            }
        #endif
    }

    @KeyedAppStorage(LogoCorners.guideStyleKey) private var railStyleRaw = LogoCorners.guideStyleDefault

    private var channelLabel: some View {
        #if os(tvOS)
        if GuideStyle(stored: railStyleRaw) == .broadcast {
            return AnyView(broadcastChannelLabel)
        }
        return AnyView(classicChannelLabel)
        #else
        return classicChannelLabel
        #endif
    }

    #if os(tvOS)
    /// Broadcast rail row: channel number, logo and name on ONE line, like a TV
    /// guide's channel column, instead of the classic stack (number band over
    /// logo over name) that does not fit the shorter Broadcast rows.
    private var broadcastChannelLabel: some View {
        let logoHeight = max(0, rowHeight - LogoMetrics.inset * 2)
        let logoWidth: CGFloat = 60
        return HStack(spacing: 10) {
            if showChannelNumbers {
                Text(channel.number)
                    .font(.system(size: 21, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundColor(.white.opacity(0.55))
                    .lineLimit(1)
                    .frame(width: 38, alignment: .trailing)
            }
            ChannelBadge(logoURL: channel.logoURL,
                         number: channel.number,
                         name: channel.name,
                         showNumber: false,
                         showName: false,
                         isRadio: false,
                         width: logoWidth,
                         maxHeight: logoHeight,
                         numberFontSize: LogoMetrics.bandNumberSize,
                         nameFontSize: 18,
                         containerRadius: LogoCorners.guideRadius,
                         lineGap: LogoMetrics.textGap,
                         minimumLogoHeight: 32,
                         usesGuideCorners: true,
                         logoScale: logoFactor,
                         logoRoom: CGSize(width: logoWidth, height: logoHeight))
                .frame(width: logoWidth, height: logoHeight)
            if showChannelNames {
                Text(channel.name)
                    .font(.system(size: 21, weight: .medium))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if favoritesStore.isFavorite(channel.id) {
                Image(systemName: "star.fill")
                    .font(.system(size: 14))
                    .foregroundColor(.accentPrimary)
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }
    #endif

    private var classicChannelLabel: some View {
        #if os(tvOS)
        // The cell's usable box below the band: the full column width minus
        // the two 8 pt insets, and the row height minus those insets and the
        // band.
        //
        // There is no number column, no trailing width gutter and no mirror
        // inset on tvOS (Logan 2026-09-16): the number, the star and the
        // clock all live in the constant band across the TOP of the cell,
        // reserved on every row whatever that row carries, so the logo and
        // the name are centered in ALL of the width below it in EVERY toggle
        // state and the geometry is uniform row to row.
        let boxWidth = max(0, columnWidth - LogoMetrics.leadingPadding
                              - LogoMetrics.horizontalPadding)
        let boxHeight = max(0, rowHeight - LogoMetrics.inset * 2 - LogoMetrics.glyphBand)
        // The SHARED ChannelBadge, the same component the Live TV list rows
        // use, so the two surfaces cannot disagree. `showNumber: false`: the
        // number is drawn in the band above, so the badge is logo over name
        // only and never reserves a leading column here. There is no
        // stock-box fallback; the badge floors the logo at
        // `minimumLogoHeight` instead.
        return ChannelBadge(logoURL: channel.logoURL,
                            number: channel.number,
                            name: channel.name,
                            showNumber: false,
                            showName: showChannelNames,
                            // The radio mark sits in the band above (fixed
                            // slot), never after the name on tvOS.
                            isRadio: false,
                            width: boxWidth,
                            maxHeight: boxHeight,
                            numberFontSize: LogoMetrics.bandNumberSize,
                            nameFontSize: 18,
                            // Settings > Appearance > "Rounded corners in
                            // Guide view" (default OFF). The column has no
                            // card behind the logo, so it rounds at the small
                            // `guideRadius` rather than a cell radius, under
                            // the same corner-alpha tile rule and 25% cap.
                            containerRadius: LogoCorners.guideRadius,
                            lineGap: LogoMetrics.textGap,
                            // Tighter than the default 14: every point saved
                            // between the number and the logo column goes to
                            // the channel name (Logan 2026-09-16).
                            minimumLogoHeight: LogoMetrics.stockHeight,
                            usesGuideCorners: true,
                            logoScale: logoFactor,
                            logoRoom: CGSize(width: boxWidth, height: boxHeight))
        // Centered: with the number in the band there is nothing pinned to
        // the cell's left edge any more, so the logo and the name sit in the
        // middle of the full width.
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.leading, LogoMetrics.leadingPadding)
        .padding(.trailing, LogoMetrics.horizontalPadding)
        .modifier(GuideGlyphBand(height: LogoMetrics.glyphBand,
                                 glyphSize: LogoMetrics.glyphSize,
                                 numberSize: LogoMetrics.bandNumberSize,
                                 leadingInset: LogoMetrics.leadingPadding,
                                 trailingInset: LogoMetrics.horizontalPadding,
                                 number: channel.number,
                                 showsNumber: showChannelNumbers,
                                 showsFavorite: favoritesStore.isFavorite(channel.id),
                                 showsCatchup: channel.hasCatchup,
                                 showsRadio: channel.isRadio))
        .padding(.vertical, LogoMetrics.inset)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        let grown = grownLogoSize
        // Logo Size above 10% grows a stock box toward the cell, so the
        // grown-box insets apply then too (clear of the corner icons).
        let padded = grown != nil || logoFactor > 1
        let room = CGSize(width: columnWidth - LogoMetrics.leadingPadding - LogoMetrics.horizontalPadding,
                          height: rowHeight - logoTopInset - LogoMetrics.inset)
        // Same SHARED ChannelBadge as the tvOS branch and the Live TV list
        // rows (Logan 2026-09-16), phone point sizes.
        return ChannelBadge(logoURL: channel.logoURL,
                            number: channel.number,
                            name: channel.name,
                            showNumber: showChannelNumbers,
                            showName: showChannelNames,
                            isRadio: channel.isRadio,
                            width: grown?.width ?? LogoMetrics.stockWidth,
                            maxHeight: grown == nil
                                ? 0
                                : rowHeight - logoTopInset - LogoMetrics.inset,
                            numberFontSize: 8,
                            nameFontSize: 10,
                            // See the tvOS branch: the Guide-view toggle,
                            // default OFF, at the small guide radius.
                            containerRadius: LogoCorners.guideRadius,
                            lineGap: 2,
                            minimumLogoHeight: LogoMetrics.stockHeight,
                            usesGuideCorners: true,
                            logoScale: logoFactor,
                            logoRoom: room)
        .padding(.top, padded ? logoTopInset : 0)
        .padding(.bottom, padded ? LogoMetrics.inset : 0)
        .padding(.leading, LogoMetrics.leadingPadding)
        .padding(.trailing, LogoMetrics.horizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        // Catch-up badge, phone-scaled (see tvOS branch above).
        .overlay(alignment: .topTrailing) {
            if channel.hasCatchup {
                Image(systemName: "clock.arrow.circlepath")
                    .scaledFont(.system(size: 9, weight: .semibold))
                    .foregroundColor(.accentPrimary)
                    .padding(.top, 3)
                    .padding(.trailing, 3)
            }
        }
        #endif
    }

    // The rail's hand-rolled logo placeholder is gone: ChannelBadge (via
    // CachedLogoImage) draws the same placeholder tile for a channel with no
    // logo, so the guide and the list agree there too.
}

// MARK: - Guide Program Button (own @FocusState for tvOS highlight)
/// Cell inputs that change what it draws. The closures are left out on
/// purpose: they route to `EPGGuideView` methods and differ on every parent
/// render, which made SwiftUI re-run every cell body whenever a row body ran
/// (iPad log 2026-10-07 22:33:55: GuideProgramCell=571 bodies for 78 distinct
/// cells in one second of horizontal drags). Observed objects inside the cell
/// still invalidate it on their own.
extension GuideProgramButton: @MainActor Equatable {
    static func == (a: GuideProgramButton, b: GuideProgramButton) -> Bool {
        guard a.prog == b.prog, a.channelItem == b.channelItem,
              a.width == b.width, a.rowHeight == b.rowHeight,
              a.leadingClip == b.leadingClip,
              a.shortTimeFormatter === b.shortTimeFormatter else { return false }
        #if os(tvOS)
        guard a.sidebarOpen == b.sidebarOpen, a.compact == b.compact,
              a.drawnStart == b.drawnStart, a.pointsPerSecond == b.pointsPerSecond else { return false }
        #endif
        return true
    }
}

/// [GUIDE] drag end cost: main-thread time from the drag release to the end
/// of the run loop turn that rendered the landed position (after the Core
/// Animation commit), so the number covers the row and cell rebuild the
/// release caused, not just the gesture handler.
@MainActor
enum GuideDragEndCost {
    static func measure(start: CFAbsoluteTime, travel: Int) {
        let handlerMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        let cellsBefore = LiveCensus.cells
        // Order CFIndex.max: runs after the commit observers of this turn.
        let observer = CFRunLoopObserverCreateWithHandler(
            nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
        ) { _, _ in
            let totalMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
            let cellsAfter = MainActor.assumeIsolated { LiveCensus.cells }
            debugLog(String(format: "[GUIDE] drag end cost %.1fms (handler %.1fms, travel %dpt, live cells %d -> %d)",
                            totalMs, handlerMs, travel, cellsBefore, cellsAfter))
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }
}

private struct GuideProgramButton: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let prog: GuideProgram
    let channelItem: ChannelDisplayItem
    let width: CGFloat
    let rowHeight: CGFloat
    /// Pixels of the cell hidden behind the channel column (text pins to visible edge).
    let leadingClip: CGFloat
    let shortTimeFormatter: DateFormatter
    let onSelect: (ChannelDisplayItem) -> Void
    /// v1.7.x: routes "Add to Multiview" context-menu taps AND
    /// single-taps-while-staging back to `EPGGuideView`'s
    /// `handleMultiviewIntent(channel:)`. The cell itself doesn't
    /// know whether staging mode is active; it just calls this
    /// closure whenever the user expresses multiview-pile intent.
    /// The parent does the wipe-on-first-entry, the add / remove
    /// toggle, and the toast.
    let onMultiviewIntent: (ChannelDisplayItem) -> Void
    /// Catch-up: routes a "Watch" tap on an aired, replayable programme
    /// back to `EPGGuideView`, which resolves the timeshift URL and
    /// presents the player. The same `canReplayNow` gate drives the
    /// cell badge and this action so the two can never disagree.
    let onWatchCatchup: (ChannelDisplayItem, GuideProgram) -> Void
    #if os(tvOS)
    /// Parent's program-focus binding. The cell binds
    /// `.focused(focusedProgramID, equals: prog.id)` so the guide can
    /// programmatically focus this cell for focus restore.
    var focusedProgramID: FocusState<String?>.Binding
    /// True while the docked group sidebar is open: makes this cell
    /// non-focusable so the sidebar owns focus and a Right press can't 2D-move
    /// back into the guide (the tvOS analog of Android consuming Right).
    var sidebarOpen: Bool = false
    /// Channel Preview layout: title + tags only (the banner carries the rest).
    var compact: Bool = false
    /// Broadcast elapsed shade: the instant at the cell's leading edge and the
    /// grid scale, so the now line sits (now - drawnStart) * pointsPerSecond in.
    var drawnStart: Date? = nil
    var pointsPerSecond: CGFloat = 0
    /// Fires the moment this cell takes focus (Channel Preview banner).
    #endif
    // Access ReminderManager directly, @ObservedObject on a singleton
    // would invalidate every program cell whenever any reminder changes.
    private var reminderManager: ReminderManager { .shared }
    /// Observed (unlike reminderManager above) so a cancelled/deleted
    /// recording drops its red dot without waiting for the guide's next
    /// onAppear (field report 2026-08-27: dot survived a DVR-tab delete
    /// because a tab switch never re-fires onAppear). Cheap in practice:
    /// the marker snapshot is equatable-gated to publish only on REAL
    /// changes, and the coordinator's other @Published fields
    /// (activeSessions/isRecording) mutate only on local-session events.
    @ObservedObject private var recordingCoordinator = RecordingCoordinator.shared
    /// v1.7.x: observed so the cell-level tap behavior swaps between
    /// "play this channel" and "toggle in multiview pile" when the
    /// `isStagingFromGuide` flag flips, and so the long-press menu
    /// label reads "Remove from Multiview" instead of "Add to
    /// Multiview" for an already-staged channel.
    /// Not observed: the cell reads the staging flag only in its tap actions.
    private var multiviewStore: MultiviewStore { .shared }
    /// FavoritesStore lets us offer "Add/Remove from Favorites" from a
    /// program cell's long-press menu, users expect that action to
    /// work from anywhere they long-press in the guide, not just the
    /// channel column cell on the left.
    @EnvironmentObject private var favoritesStore: FavoritesStore
    /// Observe the category-colour setting so flipping it in
    /// Settings → Guide Display refreshes every visible cell live
    /// (without this, `cellBackground` would keep reading the old
    /// value through `CategoryColor.isEnabled` until SwiftUI
    /// re-rendered the cell for another reason, e.g. scroll or
    /// focus change). The property is unused inside the body,
    /// its purpose is to tie the cell's render cycle to the
    /// `AppStorage` value so SwiftUI invalidates the view on
    /// toggle. Zero-cost: reading `AppStorage` is the same lookup
    /// as `UserDefaults.standard.bool(forKey:)`.
    @AppStorage(CategoryColor.enabledKey) private var categoryColorsEnabled: Bool = true
    #if !os(tvOS)
    /// User-controllable guide scale (see `EPGGuideView.guideScale`). Multiplies
    /// the iOS/iPadOS/Mac per-cell font sizes so text scales with the grid.
    /// tvOS sizes stay fixed.
    @AppStorage("guideScale") private var guideScaleRaw: Double = 1.0
    /// Same 85-150% clamp as `EPGGuideView.guideScale`.
    private var guideScale: CGFloat { CGFloat(max(0.85, min(1.5, guideScaleRaw))) }
    #endif
    #if os(tvOS)
    // The cell is now a SwiftUI-native focusable, so its focus drives this
    // @FocusState directly (the old UIKit TVPressOverlay is gone). Used for
    // the cell highlight.
    @FocusState private var isFocused: Bool
    #endif

    @KeyedAppStorage(epgBadgesVisibleKey) private var showEpgBadges = true
    /// GH #87: Settings > Live TV > Rounded Program Cells, separate from the
    /// logo corner setting. Off keeps the flat Emby-style strip.
    @KeyedAppStorage(LogoCorners.guideCellsKey) private var roundedGuideCorners = LogoCorners.guideCellsDefault
    /// Settings > Live TV > Guide Style ("classic" | "broadcast").
    @KeyedAppStorage(LogoCorners.guideStyleKey) private var guideStyleRaw = LogoCorners.guideStyleDefault
    private var guideStyle: GuideStyle { GuideStyle(stored: guideStyleRaw) }
    /// Settings > Live TV > Guide Colors ("auto" | "theme" | "studio").
    @KeyedAppStorage(LogoCorners.guideColorsKey) private var guideColorsRaw = LogoCorners.guideColorsDefault
    @Environment(\.colorScheme) private var cellColorScheme
    /// The Studio palette when it applies to this cell, else nil (app theme).
    private var studio: GuideStudioPalette? {
        GuideStudioPalette.resolved(colors: guideColorsRaw, style: guideStyleRaw, isDark: cellColorScheme == .dark)
    }
    /// Broadcast one-line cell title: the title, then the season / episode after it.
    private var broadcastTitle: String {
        guard let label = seasonEpisodeLabel(season: prog.season, episode: prog.episode) else { return prog.title }
        return "\(prog.title)   \(label)"
    }
    /// Category tint wins over Studio, as it wins over the neutral fills.
    private var hasCategoryTint: Bool {
        categoryColorsEnabled && CategoryColor.backgroundColor(
            rawCategory: prog.category, isLive: prog.isLive, isFocused: false) != nil
    }
    #if os(tvOS)
    /// Text color on the focused cell: white normally, dark ink on Studio's
    /// near-white focus cell (unless a category tint is in play).
    private var focusInk: Color {
        if let s = studio, !hasCategoryTint { return Color(s.ink) }
        return .white
    }
    private func focusInkSecondary(_ whiteOpacity: Double) -> Color {
        if let s = studio, !hasCategoryTint { return Color(s.inkSecondary) }
        return .white.opacity(whiteOpacity)
    }
    #endif
    /// Cell outline: square when Rounded Program Cells is off, else
    /// `LogoCorners.guideRadius`, capped at a quarter of the shorter side so
    /// a one-minute sliver never turns into a pill. Broadcast style always
    /// rounds, at its own larger radius, under the same cap.
    private var cellShape: RoundedRectangle {
        let r: CGFloat
        if let broadcast = guideStyle.cellRadius {
            r = min(broadcast, min(width, rowHeight) * LogoCorners.maxRadiusFraction)
        } else {
            r = roundedGuideCorners
                ? min(LogoCorners.guideRadius, min(width, rowHeight) * LogoCorners.maxRadiusFraction)
                : 0
        }
        return RoundedRectangle(cornerRadius: max(0, r), style: .continuous)
    }
    /// Settings > Appearance > Channel List > Show Program Subtitles.
    @KeyedAppStorage("ui.showProgramSubtitles") private var showProgramSubtitles = true
    #if !os(tvOS)
    /// Settings > Live TV > Program Info Button: "off" | "current" | "all".
    @AppStorage(GuideProgramInfoButton.key) private var programInfoButtonMode = GuideProgramInfoButton.defaultValue
    @AppStorage(GuideProgramInfoButton.guideViewKey) private var programInfoInGuide = true
    #endif

    private var hasReminder: Bool {
        isFutureProgram && reminderManager.hasReminder(forKey: reminderKey)
    }

    /// Audit #50: this cell's programme has a Scheduled or in-progress
    /// recording. Read directly off RecordingCoordinator's marker snapshot,
    /// same non-observing pattern as `reminderManager` above.
    private var hasScheduledRecording: Bool {
        recordingCoordinator.hasGuideRecordingMarker(
            channelID: channelItem.id, channelName: channelItem.name,
            dispatcharrChannelID: channelItem.dispatcharrChannelID,
            title: prog.title, start: prog.start, end: prog.end)
    }

    /// iPhone/compact guide cell: season/episode pill + feed badges on
    /// their own row below the title and description. Renders nothing when
    /// the program carries neither. (tvOS keeps them on the time-range
    /// line, which reads fine at 10-foot distance.)
    /// Whether compactBadgeRow will render anything (mirrors its own guard).
    private var compactBadgeRowVisible: Bool {
        guard showEpgBadges else { return false }
        return seasonEpisodeLabel(season: prog.season, episode: prog.episode) != nil
            || !epgFlagBadges(isLiveBroadcast: prog.isLiveBroadcast, isNew: prog.isNew,
                              isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                              isRepeat: prog.isRepeat).isEmpty
    }

    @ViewBuilder
    private var compactBadgeRow: some View {
        let seLabel = seasonEpisodeLabel(season: prog.season, episode: prog.episode)
        let flags = epgFlagBadges(isLiveBroadcast: prog.isLiveBroadcast, isNew: prog.isNew,
                                  isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                  isRepeat: prog.isRepeat)
        if showEpgBadges, seLabel != nil || !flags.isEmpty {
            HStack(spacing: 4) {
                SeasonEpisodePill(label: seLabel, compact: true)
                EPGFlagsRow(flags: flags, compact: true)
            }
        }
    }

    /// Below this cell width, text is omitted entirely.
    ///
    /// `programCell` clamps every cell to `max(20, …)` so a very short
    /// programme still has a hit target. Real feeds contain plenty of them:
    /// the Tuliprox XMLTV measured 2026-08-11 carries 1,685 one-minute
    /// programmes out of 147,463 (and only 18 that are truly degenerate), and
    /// at a 2.5-hour viewport one minute is roughly 12 points wide.
    ///
    /// `cellContent` stacks four rows -- title, subtitle, time, badges -- so at
    /// that width each row rendered a one-or-two character fragment and the
    /// cell became a vertical column of punctuation. `.lineLimit(1)` does not
    /// help: the problem is four STACKED rows, not wrapping within one.
    ///
    /// So this is a rendering rule, not a data rule. An earlier attempt
    /// filtered these out by duration, which was wrong -- a 1-minute programme
    /// is real schedule data the provider published, and dropping it loses
    /// information. Keeping the cell (focusable, selectable, correctly placed
    /// on the timeline) while omitting text that cannot fit is honest about
    /// both.
    ///
    /// 44pt: below roughly two glyphs plus padding there is nothing legible to
    /// show at any of the guide's font sizes.
    #if os(tvOS)
    /// Apple TV: the narrow cell of a program that ends just inside the
    /// window showed "H…" and clipped "L N" badges (review 2026-11-05).
    private var minWidthForText: CGFloat { 96 }
    #else
    private var minWidthForText: CGFloat { 44 }
    #endif
    /// Feed badges need room for at least one whole badge plus the title.
    private var minWidthForBadges: CGFloat { 160 }

    /// Live-cell census (Logan 2026-09-12): counts cells that EXIST, which is
    /// the render-server load, as opposed to the [TAB] body counter which
    /// counts re-evaluations.
    private var cellContent: some View {
        censusTrackedCellContent
    }

    private var censusTrackedCellContent: some View {
        rawCellContent
            .onAppear { LiveCensus.cellAppeared() }
            .onDisappear { LiveCensus.cellDisappeared() }
    }

    @ViewBuilder
    private var rawCellContent: some View {
        if width < minWidthForText {
            // Deliberately empty: the cell's background still draws, so the
            // programme remains visible as a block on the timeline and stays
            // focusable/selectable. Details are available on selection.
            Color.clear
        } else {
        VStack(alignment: .leading, spacing: 2) {
            #if os(tvOS)
            HStack(spacing: 4) {
                // Catch-up badge: aired + replayable from the archive.
                if canReplayNow {
                    Image(systemName: "clock.arrow.circlepath")
                        .scaledFont(.system(size: 18, weight: .semibold))
                        .foregroundColor(isFocused ? focusInk : .accentPrimary)
                }
                Text(guideStyle == .broadcast ? broadcastTitle : prog.title)
                    .scaledFont(.system(size: 26, weight: .semibold))
                    .foregroundColor(isFocused ? focusInk : .textPrimary)
                    .lineLimit(1)
                if hasReminder {
                    Image(systemName: "bell.fill")
                        .scaledFont(.system(size: 14))
                        .foregroundColor(isFocused ? .white : .accentPrimary)
                }
                if guideStyle == .broadcast && showEpgBadges && width >= minWidthForBadges {
                    // Broadcast: only a NEW / LIVE flag, right after the title.
                    Spacer(minLength: 4)
                    EPGFlagsRow(isLiveBroadcast: prog.isLiveBroadcast, isNew: prog.isNew,
                                isPremiere: false, isFinale: false, isRepeat: false, compact: true)
                }
                // Audit #50: red dot on cells with a scheduled or
                // in-progress recording (same DVR red as the Android twin).
                if hasScheduledRecording {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.28, blue: 0.34))
                        .frame(width: 10, height: 10)
                }
            }
            .layoutPriority(1)
            if guideStyle == .broadcast {
                // One line per cell: the time lives in the guide header and Program Info.
                EmptyView()
            } else if compact {
                // Channel Preview: the banner shows time and description; the
                // cell keeps the subtitle line and the feed tags (Logan
                // 2026-09-05: the subtitle stays even in the hero layout).
                if showProgramSubtitles, let sub = prog.subTitle,
                   !EPGText.subtitleIsRedundant(sub, title: prog.title, description: prog.description) {
                    Text(sub)
                        .scaledFont(.system(size: 20).subtext())
                        .italic()
                        .foregroundColor(Color.contrastText(.textSecondary))
                        .lineLimit(1)
                }
                if showEpgBadges && width >= minWidthForBadges {
                    EPGFlagsRow(isLiveBroadcast: prog.isLiveBroadcast, isNew: prog.isNew,
                                isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                isRepeat: prog.isRepeat, compact: true)
                        .padding(.top, 3)
                }
            } else {
            // GH #34: the XMLTV <sub-title> (episode / sports-match name) is what
            // distinguishes same-title back-to-back programmes. Guarded against
            // the Dispatcharr paths that promote subTitle into description when
            // <desc> is empty, so it never double-prints.
            if showProgramSubtitles, let sub = prog.subTitle,
               !EPGText.subtitleIsRedundant(sub, title: prog.title, description: prog.description) {
                Text(sub)
                    .scaledFont(.system(size: 18))
                    .italic()
                    .foregroundColor(isFocused ? focusInkSecondary(0.85) : Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            if !prog.description.isEmpty {
                Text(prog.description)
                    .scaledFont(.system(size: 18).subtext())
                    .foregroundColor(isFocused ? focusInkSecondary(0.8) : Color.contrastText(.textSecondary))
                    .lineLimit(nil)
            }
            // Time range + season/episode pill + feed badges, folded onto
            // one line so the height-limited cell doesn't gain a row.
            // Trailing badges clip first on narrow (short-duration) cells.
            // layoutPriority(1): in the fixed-height cell the description
            // (priority 0) must be what compresses -- without it, a long
            // description left this row a partial sliver that .clipped()
            // cut through the badges (Logan 2026-08-07 screenshot).
            HStack(spacing: 4) {
                Text("\(shortTimeFormatter.string(from: prog.start)) - \(shortTimeFormatter.string(from: prog.end))")
                    .scaledFont(.system(size: 17))
                    .foregroundColor(isFocused ? focusInkSecondary(0.6) : Color.contrastText(.textTertiary))
                if showEpgBadges && width >= minWidthForBadges {
                    SeasonEpisodePill(season: prog.season, episode: prog.episode, compact: true)
                    EPGFlagsRow(isLiveBroadcast: prog.isLiveBroadcast, isNew: prog.isNew,
                                isPremiere: prog.isPremiere, isFinale: prog.isFinale,
                                isRepeat: prog.isRepeat, compact: true)
                }
            }
            .layoutPriority(1)
            }   // compact
            #else
            HStack(spacing: 4) {
                // Catch-up badge: aired + replayable from the archive.
                if canReplayNow {
                    Image(systemName: "clock.arrow.circlepath")
                        .scaledFont(.system(size: 9 * guideScale, weight: .semibold))
                        .foregroundColor(.accentPrimary)
                }
                Text(prog.title)
                    .scaledFont(.system(size: 12 * guideScale, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .lineLimit(1)
                if hasReminder {
                    Image(systemName: "bell.fill")
                        .scaledFont(.system(size: 9 * guideScale))
                        .foregroundColor(.accentPrimary)
                }
                // Audit #50: red dot on cells with a scheduled or
                // in-progress recording (same DVR red as the Android twin).
                if hasScheduledRecording {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.28, blue: 0.34))
                        .frame(width: 6 * guideScale, height: 6 * guideScale)
                }
            }
            .layoutPriority(1)
            // GH #34: XMLTV <sub-title> (match/episode name), guarded against the
            // Dispatcharr promote-into-description case so it never double-prints.
            let subShown = prog.subTitle.map {
                !$0.isEmpty && $0 != prog.title && $0 != prog.description
            } ?? false
            if subShown, let sub = prog.subTitle {
                Text(sub)
                    .scaledFont(.system(size: 10 * guideScale).subtext())
                    .italic()
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .layoutPriority(1)
            }
            // Skip the description when BOTH a sub-title and a badge row
            // render: the 72pt compact cell fits four priority rows (title,
            // sub, time, badges) but not five - the flexible description was
            // offered a sub-line sliver, still drew a full line, and pushed
            // the badge pills into the clip (Logan's iPhone pass 2026-08-19,
            // channels with REPEAT + sub-title). Same rule as the Android
            // cell: the description is the line that gives way. It remains in
            // Program Info.
            // Phone: always two lines of description (the taller cell has
            // the room; Logan 2026-09-05). Other idioms keep the give-way rule.
            if UIDevice.current.userInterfaceIdiom == .phone {
                if !prog.description.isEmpty {
                    Text(prog.description)
                        .scaledFont(.system(size: 10 * guideScale).subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                        .lineLimit(2)
                }
            } else if !prog.description.isEmpty, !(subShown && compactBadgeRowVisible) {
                Text(prog.description)
                    .scaledFont(.system(size: 10 * guideScale).subtext())
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(nil)
            }
            Text("\(shortTimeFormatter.string(from: prog.start)) - \(shortTimeFormatter.string(from: prog.end))")
                .scaledFont(.system(size: 9 * guideScale).subtext())
                .foregroundColor(Color.contrastText(.textTertiary))
                .layoutPriority(1)
            // Season/episode pill + feed badges on their own row at the
            // bottom of the cell content. On the narrow iPhone/compact cell
            // they read too busy folded onto the time line, so the cell
            // stacks title -> description -> badges top-down.
            // layoutPriority(1) on this row + the time line: the flexible
            // description (priority 0) must absorb the height shortfall in
            // the fixed-height cell -- without it these rows got a partial
            // sliver and .clipped() cut the badge pills mid-glyph
            // (Logan 2026-08-07 screenshot).
            compactBadgeRow
                .layoutPriority(1)
            #endif
        }
        #if os(tvOS)
        // Broadcast: a program that has ended reads dimmer; the focused cell
        // keeps full ink.
        .opacity(guideStyle == .broadcast && !isFocused && prog.end <= Date() ? 0.58 : 1)
        #endif
        .padding(.leading, 8 + leadingClip)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
        // Emby style: full row height, flat rectangle unless Rounded
        // Program Cells is on (GH #87).
        .frame(width: width, height: rowHeight, alignment: guideStyle == .broadcast ? .leading : .topLeading)
        #if os(tvOS)
        // Broadcast: the part of the airing program already gone is shaded,
        // between the fill and the text (not on the focused cell).
        .background(alignment: .leading) {
            if guideStyle == .broadcast, !isFocused, let start = drawnStart,
               pointsPerSecond > 0, prog.end > Date() {
                TimelineView(.everyMinute) { context in
                    let elapsed = context.date >= prog.start && context.date < prog.end
                        ? min(width, max(0, CGFloat(context.date.timeIntervalSince(start)) * pointsPerSecond))
                        : 0
                    Color.black.opacity(0.22)
                        .frame(width: elapsed)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                        .clipShape(cellShape)
                }
            }
        }
        #endif
        .background(cellBackground, in: cellShape)
        #if os(tvOS)
        // The focus highlight is the brighter cellBackground, but on
        // category-tinted (and live) cells that is only a same-hue opacity
        // bump (0.35/0.45 -> 0.55) and reads as "no change" at TV distance,
        // so focus looked lost on colored cells even though it was correctly
        // held (the cell's isFocused state tracks the focus engine fine; the
        // tint delta is just invisible at TV distance). Add a category-
        // independent cue: a light white brightening wash plus a crisp inset
        // outline, both flat (no scale or shadow pop-out, matching the
        // v1.6.21 guide styling) so focus reads on any tint.
        .overlay {
            if isFocused {
                ZStack {
                    if studio == nil { Color.white.opacity(0.20) }
                    cellShape.strokeBorder(studio == nil ? Color.white : Color.accentPrimary, lineWidth: 4)
                }
            }
        }
        #endif
        .clipShape(cellShape)
        }
    }

    private var reminderKey: String {
        ReminderManager.programKey(channelName: channelItem.name, title: prog.title, start: prog.start)
    }

    private var isFutureProgram: Bool {
        prog.start > Date()
    }

    /// Catch-up: this programme has ENDED and is inside the channel's
    /// archive retention window, so the provider can replay it.
    private var canReplayNow: Bool {
        channelItem.canReplay(start: prog.start, end: prog.end)
    }

    /// Whether this program can be recorded (future or currently live).
    private var isRecordable: Bool {
        prog.end > Date()
    }

    #if os(tvOS)
    /// Guide key rows (Logan 2026-09-14): run a mapped action on THIS cell.
    /// Cell-owned actions (tune, program menu, Program Info, record) run
    /// here; everything else goes through the shared dispatcher.
    private func runCellAction(_ action: GuideRemoteAction) {
        switch action {
        case .play:
            // Catch-up (Logan 2026-09-16): a single click on a past,
            // replayable program PLAYS it rather than tuning the channel
            // live. Select-and-hold keeps the full program menu.
            if canReplayNow {
                onWatchCatchup(channelItem, prog)
            } else {
                onSelect(channelItem)
            }
        case .programInfo:
            showCtxDialog = true
        case .programDetails:
            presentProgramInfo(after: 0)
        case .record:
            if canOfferRecord { activeSheet = .record }
        case .navigate, .none:
            break
        default:
            GuideRemoteDispatch.perform(action)
        }
    }
    #endif

    /// Present the Program Info sheet for this cell's programme.
    private func presentProgramInfo(after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            activeSheet = .programInfo(
                ProgramInfoTarget(
                    channelName: channelItem.name,
                    title: prog.title,
                    start: prog.start,
                    end: prog.end,
                    description: prog.description,
                    category: prog.category,
                    programID: prog.programID,
                    posterURLString: prog.posterURL,
                    subTitle: prog.subTitle,
                    season: prog.season,
                    episode: prog.episode,
                    isNew: prog.isNew,
                    isLiveBroadcast: prog.isLiveBroadcast,
                    isPremiere: prog.isPremiere,
                    isFinale: prog.isFinale,
                    isRepeat: prog.isRepeat
                )
            )
        }
    }

    /// v1.7.x: whether to offer a Record action for this program given
    /// the connected account's permission tier. A future program can
    /// only be recorded on the Dispatcharr server (POST
    /// /api/channels/recordings/, IsAdmin-only), so when the active
    /// Dispatcharr account isn't an admin we hide Record for future
    /// programs (it would 403 with no fallback; AerioTV can't
    /// auto-start a future local recording). Live programs always keep
    /// Record because the sheet falls back to local recording, which
    /// any account can do while the app is foregrounded.
    /// `dispatcharrCanRecordToServer` is true for non-Dispatcharr and
    /// admin servers, so their behavior is unchanged.
    private var canOfferRecord: Bool {
        guard isRecordable else { return false }
        if prog.isLive { return true }
        let canServer = ChannelStore.shared.activeServer?.dispatcharrCanRecordToServer ?? true
        return canServer
    }

    /// Unified sheet/cover driver for the program cell. Replaces the
    /// previous `showRecordSheet: Bool` + `programInfoTarget:
    /// ProgramInfoTarget?` pair of separate `.sheet` modifiers.
    ///
    /// Why: chaining two `.sheet(...)` modifiers on the same view
    /// (or two `.fullScreenCover(...)` on tvOS) is a known SwiftUI
    /// foot-gun, presenting one rebuilds the view hierarchy while
    /// the other's binding is observed, which cascades back and
    /// visibly flashes any active `contextMenu` during the open
    /// animation. User report on iPad (v1.6.7 Debug): "Long press
    /// on any program → Context menu flickers in and out of focus."
    /// Consolidating to one `.sheet(item:)` (or `.fullScreenCover
    /// (item:)`) + an enum payload keeps a single presentation
    /// channel and eliminates the cross-modifier invalidation.
    fileprivate enum GuideCellSheet: Identifiable {
        case record
        case programInfo(ProgramInfoTarget)
        var id: String {
            switch self {
            case .record:               return "record"
            case .programInfo(let t):   return "info-\(t.id)"
            }
        }
    }
    @State private var activeSheet: GuideCellSheet? = nil
    /// tvOS: the Program Info case of `activeSheet` as its own binding so it
    /// can present through `.sheet` while Record keeps the full-screen cover.
    private var programInfoTarget: Binding<ProgramInfoTarget?> {
        Binding(
            get: { if case .programInfo(let t) = activeSheet { return t } else { return nil } },
            set: { if $0 == nil, case .programInfo = activeSheet { activeSheet = nil } }
        )
    }
    /// tvOS: the Record case only, so the full-screen cover never presents
    /// (empty) for Program Info and blocks the sheet (trace 2026-09-05 12:32:
    /// focus went to nil with nothing on screen).
    private var recordSheet: Binding<GuideCellSheet?> {
        Binding(
            get: { if case .record = activeSheet { return activeSheet } else { return nil } },
            set: { if $0 == nil, case .record = activeSheet { activeSheet = nil } }
        )
    }
    #if os(tvOS)
    // tvOS uses a confirmationDialog instead of .contextMenu because SwiftUI's
    // .contextMenu on tvOS rebuilds its UIMenu items every time the backing
    // cell re-renders, which visibly flashes the highlighted item. The dialog
    // route is a self-contained modal that is not re-evaluated from cell
    // updates, so the highlight stays stable.
    @State private var showCtxDialog = false
    #endif
    // #45: per-channel "Add to Collection" picker + new-collection name alert
    // (both platforms' menus).
    @State private var showCollectionPicker = false
    @State private var showNewCollectionAlert = false
    @State private var newCollectionName = ""
    #if os(iOS)
    /// iOS long-press menu. Mirrors the mechanism ChannelListView
    /// already uses on upcoming-schedule rows (`.popover` over
    /// `.onLongPressGesture`) rather than `.contextMenu(menuItems:)`.
    ///
    /// Why: `.contextMenu` compiles to a UIKit `UIMenu` whose elements
    /// are rebuilt every time SwiftUI re-evaluates the cell body. Any
    /// ancestor `@Published` fire (VODStore still churning through
    /// its 779+479 categories on a slow server, for instance)
    /// cascades down to the cell, rebuilds the UIMenuElement array,
    /// and UIKit's "menu appearing" animation fades each item in,
    /// which the user sees as the four menu rows dimming and
    /// brightening over and over while the menu sits open. We
    /// proved this via Equatable + `.equatable()` (didn't help
    /// because `@EnvironmentObject favoritesStore` on the cell is a
    /// second re-render trigger that Equatable can't gate) before
    /// switching to this pure-SwiftUI popover approach.
    ///
    /// The popover renders a custom action-list view (see
    /// `guideProgramActionPopover`). It's SwiftUI all the way down,
    /// so SwiftUI's own diffing handles any ancestor re-renders
    /// without visible animation churn.
    #endif

    var body: some View {
        // [RENDER] per-cell body counter (Logan 2026-09-12). TabProbe flushes
        // one "[TAB] bodies/1s" line with the count and the number of DISTINCT
        // cells, so the next field log says whether a publish re-evaluated 20
        // visible cells or the whole grid.
        let _ = TabProbe.body("GuideProgramCell", key: prog.id)
        #if os(tvOS)
        cellContent
            // tvOS: SwiftUI-native focusable cell (not a UIKit press overlay,
            // not a Button). `.focusable()` + `.focused` let the guide restore
            // focus to a specific program cell (return-from-player,
            // Menu-to-top), which the old UIKit overlay could not support
            // because SwiftUI focus APIs cannot drive a UIKit focus object. A
            // Button would swallow the long-press (its action fires on
            // release), so tap and long-press stay separate gestures, as on
            // iOS. isFocused drives the highlight; focusedProgramID is the
            // programmatic restore target.
            .focusable(!sidebarOpen)
            .focused($isFocused)
            .focused(focusedProgramID, equals: prog.id)
            .onTapGesture {
                // Multiview staging owns Select regardless of the map: the
                // staging flow has no other way to pile channels.
                if multiviewStore.isStagingFromGuide {
                    onMultiviewIntent(channelItem)
                    return
                }
                // Guide "Select" row (2026-09-14): default .play = tune.
                let action = RemoteControlStore.shared.effectiveGuideAction(.okShort)
                debugLog("[PRESS] guide SELECT action=\(action.wire) prog=\(prog.id)")
                runCellAction(action)
            }
            .onLongPressGesture(minimumDuration: 0.25) {
                // Guide "Select (hold)" slot, dispatched BY ACTION VALUE
                // (#196). The confirmationDialog below IS the program menu
                // (okLong = .programInfo by default); cell actions run here,
                // any other mapped action runs through the shared
                // dispatcher, and Do Nothing suppresses the press entirely.
                let action = RemoteControlStore.shared.effectiveGuideAction(.okLong)
                // The default hold mapping (programInfo) opens the program
                // menu below, so the trace names what actually shows.
                debugLog("[PRESS] guide SELECT-HOLD action=\(action == .programInfo ? "programMenu" : action.wire) prog=\(prog.id)")
                runCellAction(action)
            }
            // Mapped cell actions from arrow keys reach ONLY the focused
            // cell: the subscription exists while this cell holds focus.
            .background {
                if isFocused {
                    Color.clear.onReceive(
                        NotificationCenter.default.publisher(for: .guideFocusedCellAction)
                    ) { note in
                        guard let wire = note.userInfo?["action"] as? String,
                              let action = GuideRemoteAction.fromWire(wire) else { return }
                        runCellAction(action)
                    }
                }
            }
            .confirmationDialog(prog.title,
                                isPresented: $showCtxDialog,
                                titleVisibility: .visible) {
                // Catch-up: a replayable aired programme leads with Watch
                // (the primary action for a show that already aired).
                if canReplayNow {
                    Button("Watch") {
                        onWatchCatchup(channelItem, prog)
                    }
                } else if prog.isLive {
                    // Watch always leads a live program's menu (2026-10-14
                    // decision, iPhone parity); on a radio channel it is
                    // the way into the full-screen player.
                    Button("Watch") {
                        RadioModeSession.noteWatchVideo(channelItem)
                        onSelect(channelItem)
                    }
                }
                // Radio Mode: the channel's audio with no video.
                if let radioTitle = RadioModeSession.menuTitle(for: channelItem) {
                    Button(radioTitle) { RadioModeSession.menuAction(for: channelItem) }
                }
                if let flagTitle = RadioModeSession.radioFlagMenuTitle(for: channelItem) {
                    Button(flagTitle) { RadioModeSession.radioFlagMenuAction(for: channelItem) }
                }
                // Favorite toggle first, most frequent action users take
                // on a program cell that isn't "just play it."
                Button(favoritesStore.isFavorite(channelItem.id)
                       ? "Remove from Favorites"
                       : "Add to Favorites") {
                    favoritesStore.toggle(channelItem)
                }
                // GH Android#130 parity with the List view card menu.
                if RecentChannelsStore.shared.contains(channelItem.id) {
                    Button("Remove from Recently Watched", role: .destructive) {
                        RecentChannelsStore.shared.remove(id: channelItem.id)
                    }
                }
                // v1.7.x: Add / Remove from Multiview. Label flips
                // based on whether this channel is currently staged
                // so the action verb always describes what tapping
                // will do.
                let mvState = PlayerSession.shared.liveTVMultiviewMenuState(channelID: channelItem.id)
                Button(mvState == .remove ? "Remove from Multiview" : "Add to Multiview") {
                    onMultiviewIntent(channelItem)
                }
                // The channel playing in the mini player is already staged
                // channel 1: shown, grayed out (Logan 2026-10-11).
                .disabled(mvState == .addDisabled)
                // #45: add/remove this channel from a user collection.
                Button("Add Channel to Collection") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showCollectionPicker = true }
                }
                // #45: contextual remove (viewing a collection -> that one;
                // otherwise remove from all, when it's in any).
                if let cid = ChannelCollectionsStore.shared.activeFilterCollectionID,
                   let coll = ChannelCollectionsStore.shared.collection(id: cid),
                   coll.memberIDs.contains(channelItem.id) {
                    Button("Remove from \(coll.name)", role: .destructive) {
                        ChannelCollectionsStore.shared.removeMember(channelID: channelItem.id, in: cid)
                    }
                } else if ChannelCollectionsStore.shared.activeFilterCollectionID == nil,
                          ChannelCollectionsStore.shared.isInAnyCollection(channelItem.id) {
                    Button("Remove from All Collections", role: .destructive) {
                        ChannelCollectionsStore.shared.removeFromAllCollections(channelItem.id)
                    }
                }
                Button("Program Info") {
                    // tvOS swallowed the sheet when it was asked to present while the
                    // long-press dialog was still dismissing (trace 2026-09-05 12:32):
                    // let the dialog finish first.
                    presentProgramInfo(after: 0.35)
                }
                if canOfferRecord {
                    Button(prog.isLive ? "Record from Now" : "Record") {
                        activeSheet = .record
                    }
                }
                if isFutureProgram {
                    if reminderManager.hasReminder(forKey: reminderKey) {
                        Button("Cancel Reminder", role: .destructive) {
                            reminderManager.cancelReminder(forKey: reminderKey)
                        }
                    } else {
                        Button("Set Reminder") {
                            reminderManager.scheduleReminder(
                                programTitle: prog.title,
                                channelName: channelItem.name,
                                startTime: prog.start
                            )
                        }
                    }
                }
            }
            // #45: per-channel "Add to Collection" (guide tvOS menu), toggle
            // membership in any existing collection (✓ = member) or create one.
            .confirmationDialog("Add to Collection", isPresented: $showCollectionPicker, titleVisibility: .visible) {
                ForEach(ChannelCollectionsStore.shared.collections) { c in
                    Button((ChannelCollectionsStore.shared.contains(channelID: channelItem.id, in: c.id) ? "✓ " : "") + c.name) {
                        ChannelCollectionsStore.shared.toggleMember(channelID: channelItem.id, in: c.id)
                    }
                }
                Button("New Collection") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showNewCollectionAlert = true }
                }
            }
            .alert("New Collection", isPresented: $showNewCollectionAlert) {
                TextField("Name", text: $newCollectionName)
                Button("Add at Beginning") {
                    ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channelItem.id], placement: .beginning)
                    newCollectionName = ""
                }
                Button("Add at End") {
                    ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channelItem.id], placement: .end)
                    newCollectionName = ""
                }
                Button("Cancel", role: .cancel) { newCollectionName = "" }
            } message: {
                Text("Name the collection and choose where its pill appears in the Live TV row.")
            }
            // tvOS: .fullScreenCover (single, item-driven), see
            // `GuideCellSheet` doc for why we consolidated.
            .sheet(item: recordSheet) { sheet in
                switch sheet {
                case .record:
                    RecordProgramSheet(
                        programTitle: prog.title,
                        programDescription: prog.description,
                        channelID: channelItem.id,
                        channelName: channelItem.name,
                        scheduledStart: prog.start,
                        scheduledEnd: prog.end,
                        isLive: prog.isLive,
                        dispatcharrChannelID: channelItem.dispatcharrChannelID,
                        streamURL: channelItem.streamURL,
                        channelLogoURL: channelItem.logoURL,
                        programSubTitle: prog.subTitle,
                        programSeason: prog.season,
                        programEpisode: prog.episode,
                        programID: prog.programID,
                        channelTVGID: channelItem.tvgID
                    )
                case .programInfo:
                    // Presented by the .sheet below (Logan 2026-09-05: Program
                    // Info is an Apple sheet, not a full-screen page).
                    EmptyView()
                }
            }
            .sheet(item: programInfoTarget) { target in
                ProgramInfoView(target: target, usesGuideCorners: true)
            }
        #else
        // The system menu with no preview and no change to the cell (Logan
        // 2026-09-06). SwiftUI's context menu always lifts (or hides) its
        // source, so a clear UIKit anchor over the VISIBLE part of the cell
        // owns the interaction: its snapshot is transparent, the menu
        // anchors on screen even when the cell spans hours, and the cell
        // underneath never moves. The anchor also carries the tap.
        cellContent
            .overlay(alignment: .leading) {
                SystemMenuAnchor(items: { guideMenuItems }) {
                    // v1.7.x: when staging is active, the cell tap toggles
                    // the channel in the multiview pile rather than starting
                    // playback. See `EPGGuideView.handleMultiviewIntent`.
                    if multiviewStore.isStagingFromGuide {
                        onMultiviewIntent(channelItem)
                    } else if canReplayNow {
                        // Catch-up (Logan 2026-09-16): a single tap on a past,
                        // replayable program PLAYS it. The long-press menu
                        // still carries record / Program Info / the rest.
                        onWatchCatchup(channelItem, prog)
                    } else {
                        onSelect(channelItem)
                    }
                }
                .frame(width: max(20, min(width - leadingClip, UIScreen.main.bounds.width)),
                       height: rowHeight)
                .overlay(alignment: .trailing) {
                    // GH Android #127 part 2 (Logan 2026-10-07): the on-air
                    // cell keeps tap-to-tune; a small "i" at the trailing
                    // edge of its VISIBLE part opens the full Program Info
                    // without the long-press menu. Only on cells wide
                    // enough to show text, so it never crowds a short slot.
                    // Behind Settings > Live TV > Program Info Button (Logan
                    // 2026-10-07): Off by default, Current Programs, or All.
                    if programInfoInGuide,
                       GuideProgramInfoButton.shows(mode: programInfoButtonMode, isLive: prog.isLive),
                       min(width - leadingClip, UIScreen.main.bounds.width) >= 120 {
                        Button {
                            presentProgramInfo(after: 0)
                        } label: {
                            Image(systemName: "info.circle")
                                .font(.system(size: 18, weight: .medium))
                                .foregroundColor(.textSecondary)
                                .frame(width: 44, height: rowHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Program Info")
                    }
                }
                .offset(x: leadingClip)
            }
            .confirmationDialog("Add to Collection", isPresented: $showCollectionPicker, titleVisibility: .visible) {
                ForEach(ChannelCollectionsStore.shared.collections) { c in
                    Button((ChannelCollectionsStore.shared.contains(channelID: channelItem.id, in: c.id) ? "\u{2713} " : "") + c.name) {
                        ChannelCollectionsStore.shared.toggleMember(channelID: channelItem.id, in: c.id)
                    }
                }
                Button("New Collection") {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showNewCollectionAlert = true }
                }
            }
            .alert("New Collection", isPresented: $showNewCollectionAlert) {
                TextField("Name", text: $newCollectionName)
                Button("Add at Beginning") {
                    ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channelItem.id], placement: .beginning)
                    newCollectionName = ""
                }
                Button("Add at End") {
                    ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channelItem.id], placement: .end)
                    newCollectionName = ""
                }
                Button("Cancel", role: .cancel) { newCollectionName = "" }
            } message: {
                Text("Name the collection and choose where its pill appears in the Live TV row.")
            }
            // iOS: single .sheet(item:), see `GuideCellSheet` doc
            // for why presenting both Record + Program Info through
            // separate sheet modifiers was bad.
            .sheet(item: recordSheet) { sheet in
                switch sheet {
                case .record:
                    RecordProgramSheet(
                        programTitle: prog.title,
                        programDescription: prog.description,
                        channelID: channelItem.id,
                        channelName: channelItem.name,
                        scheduledStart: prog.start,
                        scheduledEnd: prog.end,
                        isLive: prog.isLive,
                        dispatcharrChannelID: channelItem.dispatcharrChannelID,
                        streamURL: channelItem.streamURL,
                        channelLogoURL: channelItem.logoURL,
                        programSubTitle: prog.subTitle,
                        programSeason: prog.season,
                        programEpisode: prog.episode,
                        programID: prog.programID,
                        channelTVGID: channelItem.tvgID
                    )
                case .programInfo:
                    EmptyView()   // presented by the presenter below
                }
            }
            // Phone: floating card like tvOS; iPad: system sheet.
            .programInfoPresenter(item: programInfoTarget, usesGuideCorners: true)
        #endif
    }

    #if os(iOS)
    /// The guide cell's menu as data for `SystemMenuAnchor`. Same options,
    /// order and icons as `ChannelListView.cardMenuButtons` (Logan
    /// 2026-09-06). Follow-on sheets wait for the menu's dismiss animation.
    private var guideMenuItems: [SystemMenuItem] {
        var items: [SystemMenuItem] = []
        if canReplayNow {
            items.append(.init(title: "Watch", systemImage: "clock.arrow.circlepath") { onWatchCatchup(channelItem, prog) })
        } else if prog.isLive {
            items.append(.init(title: "Watch", systemImage: "play.fill") {
                RadioModeSession.noteWatchVideo(channelItem)
                onSelect(channelItem)
            })
        }
        if let radioTitle = RadioModeSession.menuTitle(for: channelItem) {
            items.append(.init(title: radioTitle, systemImage: RadioModeSession.menuSymbol) {
                RadioModeSession.menuAction(for: channelItem)
            })
        }
        if let flagTitle = RadioModeSession.radioFlagMenuTitle(for: channelItem) {
            items.append(.init(title: flagTitle, systemImage: RadioModeSession.radioFlagMenuSymbol) {
                RadioModeSession.radioFlagMenuAction(for: channelItem)
            })
        }
        let isFav = favoritesStore.isFavorite(channelItem.id)
        items.append(.init(title: isFav ? "Remove from Favorites" : "Add to Favorites",
                           systemImage: isFav ? "star.slash" : "star") { favoritesStore.toggle(channelItem) })
        // GH Android#130 parity with the List view card menu.
        if RecentChannelsStore.shared.contains(channelItem.id) {
            items.append(.init(title: "Remove from Recently Watched", systemImage: "clock.badge.xmark", destructive: true) {
                RecentChannelsStore.shared.remove(id: channelItem.id)
            })
        }
        let mvState = PlayerSession.shared.liveTVMultiviewMenuState(channelID: channelItem.id)
        let isStaged = mvState == .remove
        items.append(.init(title: isStaged ? "Remove from Multiview" : "Add to Multiview",
                           systemImage: isStaged ? "rectangle.3.group" : "rectangle.3.group.fill",
                           disabled: mvState == .addDisabled) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { onMultiviewIntent(channelItem) }
        })
        items.append(.init(title: "Add Channel to Collection", systemImage: "folder.badge.plus") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showCollectionPicker = true }
        })
        if let cid = ChannelCollectionsStore.shared.activeFilterCollectionID,
           let coll = ChannelCollectionsStore.shared.collection(id: cid),
           coll.memberIDs.contains(channelItem.id) {
            items.append(.init(title: "Remove from \(coll.name)", systemImage: "folder.badge.minus", destructive: true) {
                ChannelCollectionsStore.shared.removeMember(channelID: channelItem.id, in: cid)
            })
        } else if ChannelCollectionsStore.shared.activeFilterCollectionID == nil,
                  ChannelCollectionsStore.shared.isInAnyCollection(channelItem.id) {
            items.append(.init(title: "Remove from All Collections", systemImage: "folder.badge.minus", destructive: true) {
                ChannelCollectionsStore.shared.removeFromAllCollections(channelItem.id)
            })
        }
        items.append(.init(title: "Program Info", systemImage: "info.circle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                activeSheet = .programInfo(
                    ProgramInfoTarget(
                        channelName: channelItem.name, title: prog.title, start: prog.start, end: prog.end,
                        description: prog.description, category: prog.category, programID: prog.programID,
                        posterURLString: prog.posterURL,
                        subTitle: prog.subTitle, season: prog.season, episode: prog.episode,
                        isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
                        isPremiere: prog.isPremiere, isFinale: prog.isFinale, isRepeat: prog.isRepeat))
            }
        })
        if canOfferRecord {
            items.append(.init(title: prog.isLive ? "Record from Now" : "Record", systemImage: "record.circle") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { activeSheet = .record }
            })
        }
        if isFutureProgram {
            if reminderManager.hasReminder(forKey: reminderKey) {
                items.append(.init(title: "Cancel Reminder", systemImage: "bell.slash", destructive: true) {
                    reminderManager.cancelReminder(forKey: reminderKey)
                })
            } else {
                items.append(.init(title: "Set Reminder", systemImage: "bell.badge") {
                    reminderManager.scheduleReminder(programTitle: prog.title, channelName: channelItem.name,
                                                     startTime: prog.start)
                })
            }
        }
        return items
    }

    /// Context menu for an iOS guide cell. Same options, order and icons as
    /// `ChannelListView.cardMenuButtons` (Logan 2026-09-06). Follow-on
    /// sheets wait for the menu's dismiss animation.
    @ViewBuilder
    private var guideMenuButtons: some View {
        if canReplayNow {
            Button { onWatchCatchup(channelItem, prog) } label: {
                Label("Watch", systemImage: "clock.arrow.circlepath")
            }
        } else if prog.isLive {
            Button {
                RadioModeSession.noteWatchVideo(channelItem)
                onSelect(channelItem)
            } label: { Label("Watch", systemImage: "play.fill") }
        }
        if let radioTitle = RadioModeSession.menuTitle(for: channelItem) {
            Button { RadioModeSession.menuAction(for: channelItem) } label: {
                Label(radioTitle, systemImage: RadioModeSession.menuSymbol)
            }
        }
        if let flagTitle = RadioModeSession.radioFlagMenuTitle(for: channelItem) {
            Button { RadioModeSession.radioFlagMenuAction(for: channelItem) } label: {
                Label(flagTitle, systemImage: RadioModeSession.radioFlagMenuSymbol)
            }
        }
        let isFav = favoritesStore.isFavorite(channelItem.id)
        Button { favoritesStore.toggle(channelItem) } label: {
            Label(isFav ? "Remove from Favorites" : "Add to Favorites", systemImage: isFav ? "star.slash" : "star")
        }
        if RecentChannelsStore.shared.contains(channelItem.id) {
            Button(role: .destructive) {
                RecentChannelsStore.shared.remove(id: channelItem.id)
            } label: { Label("Remove from Recently Watched", systemImage: "clock.badge.xmark") }
        }
        let mvState = PlayerSession.shared.liveTVMultiviewMenuState(channelID: channelItem.id)
        let isStaged = mvState == .remove
        Button {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { onMultiviewIntent(channelItem) }
        } label: {
            Label(isStaged ? "Remove from Multiview" : "Add to Multiview",
                  systemImage: isStaged ? "rectangle.3.group" : "rectangle.3.group.fill")
        }
        .disabled(mvState == .addDisabled)
        Button {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showCollectionPicker = true }
        } label: { Label("Add Channel to Collection", systemImage: "folder.badge.plus") }
        if let cid = ChannelCollectionsStore.shared.activeFilterCollectionID,
           let coll = ChannelCollectionsStore.shared.collection(id: cid),
           coll.memberIDs.contains(channelItem.id) {
            Button(role: .destructive) {
                ChannelCollectionsStore.shared.removeMember(channelID: channelItem.id, in: cid)
            } label: { Label("Remove from \(coll.name)", systemImage: "folder.badge.minus") }
        } else if ChannelCollectionsStore.shared.activeFilterCollectionID == nil,
                  ChannelCollectionsStore.shared.isInAnyCollection(channelItem.id) {
            Button(role: .destructive) {
                ChannelCollectionsStore.shared.removeFromAllCollections(channelItem.id)
            } label: { Label("Remove from All Collections", systemImage: "folder.badge.minus") }
        }
        Button {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                activeSheet = .programInfo(
                    ProgramInfoTarget(
                        channelName: channelItem.name,
                        title: prog.title,
                        start: prog.start,
                        end: prog.end,
                        description: prog.description,
                        category: prog.category,
                        programID: prog.programID,
                        posterURLString: prog.posterURL,
                        subTitle: prog.subTitle,
                        season: prog.season,
                        episode: prog.episode,
                        isNew: prog.isNew,
                        isLiveBroadcast: prog.isLiveBroadcast,
                        isPremiere: prog.isPremiere,
                        isFinale: prog.isFinale,
                        isRepeat: prog.isRepeat
                    )
                )
            }
        } label: { Label("Program Info", systemImage: "info.circle") }
        if canOfferRecord {
            Button {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { activeSheet = .record }
            } label: { Label(prog.isLive ? "Record from Now" : "Record", systemImage: "record.circle") }
        }
        if isFutureProgram {
            if reminderManager.hasReminder(forKey: reminderKey) {
                Button(role: .destructive) { reminderManager.cancelReminder(forKey: reminderKey) } label: {
                    Label("Cancel Reminder", systemImage: "bell.slash")
                }
            } else {
                Button {
                    reminderManager.scheduleReminder(programTitle: prog.title, channelName: channelItem.name,
                                                     startTime: prog.start)
                } label: { Label("Set Reminder", systemImage: "bell.badge") }
            }
        }
    }
    #endif

    // `programPreviewCard` removed, previously fed the iOS
    // `.contextMenu(menuItems:preview:)` preview slot (#23 fix in
    // v1.6.4). The header strip inside `guideProgramActionPopover`
    // now carries the same "what am I about to act on?" affordance
    // (channel name + LIVE badge + program title + time range)
    // inside the popover itself, so the separate preview card is
    // no longer needed.

    #if os(tvOS)
    /// Focused = bright highlight, live = lighter gray, future = dark.
    private var cellBackground: Color {
        // Category colour (indigo / purple / light-blue / green by
        // default) takes precedence over the neutral white tint when
        // the user has the feature on and the program's category
        // matches a bucket.
        // The helper returns nil when the feature is off or no bucket
        // matches, so we fall through to the existing white-tint logic.
        // `categoryColorsEnabled` is intentionally read here (not just
        // via `CategoryColor.isEnabled`) so SwiftUI's dependency
        // tracking observes the `@AppStorage` and invalidates this
        // cell the instant the user flips the toggle in Settings.
        if categoryColorsEnabled,
           let cat = CategoryColor.backgroundColor(
            rawCategory: prog.category,
            isLive: prog.isLive,
            isFocused: isFocused
        ) {
            return cat
        }
        if let s = studio { return Color(isFocused ? s.focus : (prog.isLive && guideStyle != .broadcast ? s.airing : s.cell)) }
        if isFocused { return Color.white.opacity(0.25) }
        if prog.isLive && guideStyle != .broadcast { return Color.white.opacity(0.12) }
        return Color.white.opacity(0.05)
    }
    #else
    private var cellBackground: Color {
        // See tvOS branch above, same fallthrough behaviour when the
        // feature is off or category doesn't match a known bucket.
        // Same `categoryColorsEnabled` dependency-tracking trick so
        // the iOS guide refreshes live on toggle.
        if categoryColorsEnabled,
           let cat = CategoryColor.backgroundColor(
            rawCategory: prog.category,
            isLive: prog.isLive,
            isFocused: false
        ) {
            return cat
        }
        if let s = studio { return Color(prog.isLive && guideStyle != .broadcast ? s.airing : s.cell) }
        return prog.isLive && guideStyle != .broadcast ? Color.accentPrimary.opacity(0.25) : Color.cardBackground
    }
    #endif
}

#if os(tvOS)
/// A guide jump's focus target: a program cell, or the empty-row cell of a
/// row that draws no program in view (`EPGGuideView.jumpFocusTarget`).
private enum GuideJumpFocus: Equatable, CustomStringConvertible {
    case program(String)
    case emptyRow(String)

    var description: String {
        switch self {
        case .program(let id): return id
        case .emptyRow(let channelID): return "empty-row(\(channelID))"
        }
    }
}
#endif

// MARK: - Guide Empty Row Button (tvOS, channels without EPG data)
#if os(tvOS)
private struct GuideEmptyRowButton: View {
    let label: String
    let width: CGFloat
    let rowHeight: CGFloat
    /// Lets a guide jump focus this row (`focusedEmptyRowChannelID`).
    let channelID: String
    var focusedRow: FocusState<String?>.Binding
    /// Broadcast rounds the placeholder like the program tiles; 0 is square.
    var cornerRadius: CGFloat = 0
    let action: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        Button(action: action) {
            Text(label)
                .scaledFont(.system(size: 24, weight: .medium))
                .foregroundColor(isFocused ? .white : Color.contrastText(.textTertiary))
                .frame(width: width, height: rowHeight, alignment: .center)
                .background(isFocused ? Color.white.opacity(0.25) : Color.white.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(GuideButtonStyle())
        .focused($isFocused)
        .focused(focusedRow, equals: channelID)
    }
}
#endif

/// Time header label look. Classic: every label medium weight in the
/// secondary text color. Broadcast: hour labels bold in the primary color,
/// half-hour labels 85% size in the tertiary color, so the ruler reads in
/// hour blocks.
private struct GuideTimeLabelTier {
    let sizeFactor: CGFloat
    let weight: Font.Weight
    let color: Color

    @MainActor
    init(broadcast: Bool, date: Date) {
        guard broadcast else {
            sizeFactor = 1; weight = .medium; color = Color.contrastText(.textSecondary)
            return
        }
        if Calendar.current.component(.minute, from: date) == 0 {
            sizeFactor = 1; weight = .bold; color = Color.contrastText(.textPrimary)
        } else {
            sizeFactor = 0.85; weight = .medium; color = Color.contrastText(.textTertiary)
        }
    }
}

// MARK: - Guide Button Style (tvOS)
// Emby-style: NO scale on focus, just color change handled by the cell itself.
// Prevents program blocks from overlapping when focused.
#if os(tvOS)
private struct GuideButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.7 : 1.0)
    }
}
#endif

// NOTE: `HorizontalPanGestureView` + `PassthroughView` were
// removed in favour of `.simultaneousGesture(DragGesture())`
// attached to the ScrollView (see `guideContent` above). The
// UIKit bridge claimed to "evaluate gesture recognizers before
// hitTest routing," but on iPad that's simply not true, UIKit
// only considers gesture recognizers whose attached view hit-
// tests to the touch, and the `PassthroughView`'s `hitTest`
// unconditionally returned nil. The gesture therefore never
// fired, which only became visible once the guide grid was
// wide enough to actually require horizontal scrolling.

#if os(tvOS)
/// Arms the hold-Right close-mini detector for the Guide (parity with
/// the List view's wiring in ChannelListView). Isolated struct so only
/// THIS invisible background re-renders when NowPlayingManager
/// publishes, never the guide grid.
private struct GuideMiniCloseRightHoldArm: View {
    @ObservedObject private var nowPlaying = NowPlayingManager.shared
    // Disarm while the in-place Search screen is up: the recognizer is on the
    // WINDOW, and a hold-Right while typing in the search keyboard closed the
    // mini (Logan 2026-08-12). The gesture belongs to the guide only.
    @ObservedObject private var searchOverlay = TVSearchOverlayState.shared
    var body: some View {
        GuideLongPressRightDetector(
            isEnabled: !searchOverlay.isUp && nowPlaying.isActive && nowPlaying.isMinimized,
            onBegan: {
                NotificationCenter.default.post(name: .guideRightHoldBegan, object: nil)
                // Full session teardown, not just the manager flags: on
                // the unified path the corner mini's player is owned by
                // PlayerSession, so nowPlaying.stop() alone cleared the
                // hint state while the video kept rendering, and Back
                // then EXPANDED the orphan (ATV field report: hold-Right
                // "resumed" the mini).
                withAnimation(.spring(response: 0.35)) { PlayerSession.shared.exit() }
            },
            onEnded: {
                NotificationCenter.default.post(name: .guideRightHoldEnded, object: nil)
            }
        )
    }
}
#else
private struct GuideMiniCloseRightHoldArm: View {
    var body: some View { Color.clear }
}
#endif

#if os(tvOS)
/// Window-level catcher for the pageUp/pageDown presses tvOS synthesizes from
/// CEC TV-remote channel keys (iOS #66). The presses are delivered to the
/// FOCUSED view, so a background sibling never sees them; recognizers on the
/// window do. Installed while the guide is on screen, removed with the view.
/// isUserInteractionEnabled=false keeps this view itself out of hit-testing
/// and the focus system entirely.
private struct TVPagePressCatcher: UIViewRepresentable {
    /// (down, source): source is "press" for UIPress pageUp/pageDown, which
    /// tvOS synthesizes from CEC channel keys and HID Channel/Page keys.
    let onPage: (Bool, String) -> Void

    func makeUIView(context: Context) -> CatcherView { CatcherView(onPage: onPage) }
    func updateUIView(_ view: CatcherView, context: Context) { view.onPage = onPage }

    final class CatcherView: UIView {
        var onPage: (Bool, String) -> Void
        private var recognizers: [UITapGestureRecognizer] = []

        init(onPage: @escaping (Bool, String) -> Void) {
            self.onPage = onPage
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError("unused") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // Remove from the OLD window on the way out (view holds the ref).
            recognizers.forEach { $0.view?.removeGestureRecognizer($0) }
            recognizers = []
            guard let window else { return }
            let up = UITapGestureRecognizer(target: self, action: #selector(firePageUp))
            up.allowedPressTypes = [NSNumber(value: UIPress.PressType.pageUp.rawValue)]
            let down = UITapGestureRecognizer(target: self, action: #selector(firePageDown))
            down.allowedPressTypes = [NSNumber(value: UIPress.PressType.pageDown.rawValue)]
            window.addGestureRecognizer(up)
            window.addGestureRecognizer(down)
            recognizers = [up, down]
        }

        @objc private func firePageUp() {
            debugLog("[PRESS] CHANNEL_UP began (UIPress pageUp)")
            onPage(false, "press")
        }
        @objc private func firePageDown() {
            debugLog("[PRESS] CHANNEL_DOWN began (UIPress pageDown)")
            onPage(true, "press")
        }
    }
}
#endif


#if os(iOS)
// MARK: - System menu anchor (no preview)

struct SystemMenuItem {
    let title: String
    let systemImage: String
    var destructive = false
    var disabled = false
    let action: () -> Void
    init(title: String, systemImage: String, destructive: Bool = false, disabled: Bool = false, action: @escaping () -> Void) {
        self.title = title; self.systemImage = systemImage; self.destructive = destructive
        self.disabled = disabled; self.action = action
    }
}

/// A clear view that owns a UIKit context menu interaction and a tap. Its
/// highlight preview is its own (transparent) snapshot with no shadow, so
/// the system menu opens with nothing lifted and the content beneath is
/// untouched (guide cells, Logan 2026-09-06).
struct SystemMenuAnchor: UIViewRepresentable {
    /// Built only when the menu opens: the anchor is updated on every row
    /// render, and building the items scanned guide data per row.
    let items: () -> [SystemMenuItem]
    let onTap: () -> Void

    func makeUIView(context: Context) -> AnchorView {
        let v = AnchorView()
        v.backgroundColor = .clear
        v.addInteraction(UIContextMenuInteraction(delegate: v))
        v.addGestureRecognizer(UITapGestureRecognizer(target: v, action: #selector(AnchorView.tapped)))
        return v
    }

    func updateUIView(_ v: AnchorView, context: Context) {
        v.items = items
        v.onTap = onTap
    }

    final class AnchorView: UIView, UIContextMenuInteractionDelegate {
        var items: () -> [SystemMenuItem] = { [] }
        var onTap: () -> Void = {}

        @objc func tapped() { onTap() }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            let items = self.items()
            // Which long-press menu opened, with its rows (round 6: a "no
            // long press options" report had no line to place it).
            debugLog("[MENU] long-press menu: \(items.map(\.title).joined(separator: " | "))")
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
                UIMenu(children: items.map { item in
                    UIAction(title: item.title, image: UIImage(systemName: item.systemImage),
                             attributes: (item.destructive ? UIMenuElement.Attributes.destructive : []).union(item.disabled ? .disabled : [])) { _ in item.action() }
                })
            }
        }

        private func clearPreview() -> UITargetedPreview {
            let p = UIPreviewParameters()
            p.backgroundColor = .clear
            p.shadowPath = UIBezierPath()
            return UITargetedPreview(view: self, parameters: p)
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            clearPreview()
        }

        func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                    previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            clearPreview()
        }
    }
}
#endif

// MARK: - Multiview staging banner (shared)

/// The "N channels staged for Multiview" banner with Clear, Play and Done.
/// Shared by the Guide and the List so staging from either Live TV view
/// shows the same banner in the same top-edge placement.
struct MultiviewStagingBanner: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject private var multiviewStore = MultiviewStore.shared
    let activeServer: ServerConnection?

    // tvOS (Logan 2026-10-11): Clear, Play and Done match TVGroupPill
    // (ChannelListView) exactly: 22 pt medium text, 18 pt glyph, 26 pt
    // horizontal and 13 pt vertical padding, so the banner capsules are the
    // same height as the group pills above them. Android TV parity:
    // MultiviewStagingBanner.kt TvBannerCapsule.
    #if os(tvOS)
    private static let actionFont: AerioFont = .system(size: 22, weight: .medium)
    private static let glyphFont: AerioFont = .system(size: 18, weight: .medium)
    private static let hPad: CGFloat = 26
    private static let vPad: CGFloat = 13
    #else
    private static let actionFont: AerioFont = .system(size: 15, weight: .semibold)
    private static let glyphFont: AerioFont = .system(size: 13, weight: .semibold)
    private static let hPad: CGFloat = 14
    private static let vPad: CGFloat = 6
    #endif

    var body: some View {
        // The channel playing in the mini player counts as staged
        // channel 1 (PlayerSession.liveTVStagedCount).
        let count = PlayerSession.shared.liveTVStagedCount
        let label = count == 1
            ? "1 channel staged for Multiview"
            : "\(count) channels staged for Multiview"
        #if os(tvOS)
        let spacing: CGFloat = 12
        #else
        let spacing: CGFloat = 8
        #endif
        let banner = HStack(spacing: spacing) {
            Image(systemName: "rectangle.3.group.fill")
                .scaledFont(.system(size: 16, weight: .semibold))
                .foregroundColor(.accentPrimary)
            // Narrow phones at large text sizes cannot fit the full label
            // beside three pills: fall back to the short form before
            // truncating, and never let the pills wrap.
            ViewThatFits(in: .horizontal) {
                Text(label)
                Text("\(count) staged")
            }
            .scaledFont(.system(size: 15, weight: .semibold))
            .foregroundColor(.textPrimary)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .layoutPriority(1)
            Spacer()
            // Clear (Android parity P2): one-press way to abandon a
            // staged set without launching it. The banner persists
            // across tabs, so without this the only outs were Play or
            // unstaging channels one by one.
            Button {
                PlayerSession.shared.clearLiveTVStaged()
            } label: {
                Text("Clear")
                    .scaledFont(Self.actionFont)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .padding(.horizontal, Self.hPad)
                    .padding(.vertical, Self.vPad)
            }
            #if os(tvOS)
            .buttonStyle(TVNoHighlightButtonStyle())
            .tvFocusRingShape(.capsule)
            #else
            .buttonStyle(.plain)
            #endif
            .disabled(count == 0)
            .opacity(count == 0 ? 0.5 : 1.0)
            // Play (primary action). Disabled when no tiles are
            // staged so the user doesn't fire `enterMultiview` with
            // an empty store.
            Button {
                PlayerSession.shared.playLiveTVStaged(server: activeServer)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .scaledFont(Self.glyphFont)
                    Text("Play")
                        .scaledFont(Self.actionFont)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                // Never wrap ("Pla / y" at 402 pt, Logan 2026-10-06): the
                // pill keeps its ideal width and the count label shrinks.
                .fixedSize()
                .foregroundColor(.white)
                .padding(.horizontal, Self.hPad)
                .padding(.vertical, Self.vPad)
                .background(Capsule().fill(Color.accentPrimary))
            }
            // tvOS: use the app's themed focus style (accent stroke ring)
            // instead of leaving .plain, which lets the default white system
            // focus glow blob through and clashes with the capsule pill.
            // Play is filled with the accent, so the accent ring vanished on
            // it (Logan, Apple TV 2026-10-11); it rings in white instead.
            #if os(tvOS)
            .buttonStyle(TVNoHighlightButtonStyle(isSelected: true))
            .tvFocusRingShape(.capsule)
            #else
            .buttonStyle(.plain)
            #endif
            .disabled(count == 0)
            .opacity(count == 0 ? 0.5 : 1.0)
            // Done (secondary action). Outlined rather than filled so
            // the visual hierarchy reads Play-then-Done.
            Button {
                multiviewStore.isStagingFromGuide = false
                DebugLogger.shared.log(
                    "[MV-Tile] staging mode: user tapped Done (count=\(PlayerSession.shared.liveTVStagedCount))",
                    category: "Playback", level: .info
                )
            } label: {
                Text("Done")
                    .scaledFont(Self.actionFont)
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(Color.contrastText(.accentPrimary))
                    .padding(.horizontal, Self.hPad)
                    .padding(.vertical, Self.vPad)
                    .background(
                        Capsule().stroke(Color.accentPrimary, lineWidth: 1)
                    )
            }
            #if os(tvOS)
            .buttonStyle(TVNoHighlightButtonStyle())
            .tvFocusRingShape(.capsule)
            #else
            .buttonStyle(.plain)
            #endif
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.accentPrimary.opacity(0.4))
                .frame(height: 1)
        }
        #if os(tvOS)
        return banner.focusSection()
        #else
        return banner
        #endif
    }


}

#if os(tvOS)
/// Apple TV Radio Mode banner, the card's tvOS form: channel logo, name,
/// "Playing in Radio Mode", then Switch to Video Mode (default focus; back to
/// the video, no re-tune) and Stop. Foreground only on Apple TV.
struct RadioModeBannerSlot: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject private var radio = RadioModeSession.shared
    @ObservedObject private var store = MultiviewStore.shared
    @FocusState private var returnFocused: Bool
    /// False in the guide grid: Radio Mode start keeps focus on the cell the
    /// user chose (EPGGuideView logs "[FOCUS] radio start keep").
    var takesFocusOnAppear: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            if radio.isActive, let ch = radio.channel {
                banner(ch).transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: radio.isActive)
    }

    private func banner(_ ch: ChannelDisplayItem) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.25))
                if let url = ch.logoURL {
                    AsyncImage(url: DispatcharrRequestGate.unlessHeld(url)) { $0.resizable().scaledToFit() } placeholder: {
                        Image(systemName: RadioModeSession.menuSymbol)
                            .foregroundColor(.accentPrimary)
                    }
                    .frame(width: 36, height: 36)
                } else {
                    Image(systemName: RadioModeSession.menuSymbol)
                        .foregroundColor(.accentPrimary)
                }
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(ch.name)
                    .scaledFont(.system(size: 15, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .lineLimit(1)
                Text(radio.isFailed ? "\(radio.statusLine) \u{00B7} \(radio.retryLine)" : radio.statusLine)
                    .scaledFont(.system(size: 13))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
            }
            .layoutPriority(1)
            Spacer()
            // Failed stream: Retry Now beside the two capsules.
            if radio.isFailed {
                Button {
                    radio.retryNow(source: "banner")
                } label: {
                    Text(PlaybackFailureCopy.retryNow)
                        .scaledFont(.system(size: 22, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                        .foregroundColor(Color.contrastText(.accentPrimary))
                        .padding(.horizontal, 26)
                        .padding(.vertical, 13)
                        .background(Capsule().stroke(Color.accentPrimary, lineWidth: 1))
                }
                .buttonStyle(TVNoHighlightButtonStyle())
                .tvFocusRingShape(.capsule)
            }
            // Android TV parity: two capsules like the background Multiview
            // banner; Switch to Video Mode takes focus by default.
            Button {
                radio.returnToVideo()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .scaledFont(.system(size: 18, weight: .medium))
                    Text("Switch to Video Mode")
                        .scaledFont(.system(size: 22, weight: .medium))
                        .lineLimit(1)
                }
                .fixedSize()
                .foregroundColor(.white)
                .padding(.horizontal, 26)
                .padding(.vertical, 13)
                .background(Capsule().fill(Color.accentPrimary))
            }
            .buttonStyle(TVNoHighlightButtonStyle(isSelected: true))
            .tvFocusRingShape(.capsule)
            .focused($returnFocused)
            .onAppear {
                guard takesFocusOnAppear else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { returnFocused = true }
            }
            Button {
                radio.stop(reason: "banner Stop")
            } label: {
                Text("Stop")
                    .scaledFont(.system(size: 22, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(Color.contrastText(.accentPrimary))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 13)
                    .background(Capsule().stroke(Color.accentPrimary, lineWidth: 1))
            }
            .buttonStyle(TVNoHighlightButtonStyle())
            .tvFocusRingShape(.capsule)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.accentPrimary.opacity(0.4))
                .frame(height: 1)
        }
        .focusSection()
    }
}

/// Apple TV banner for a Multiview left with Back to Guide: same shape and
/// pill sizes as the staging banner. Count and names follow the live tiles
/// (Add / Remove from Multiview in the long-press menu change them in place).
/// Return to Multiview expands it as it was; Stop ends it.
struct MultiviewBackgroundBannerSlot: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    @ObservedObject private var session = MultiviewBackgroundSession.shared
    @ObservedObject private var store = MultiviewStore.shared

    var body: some View {
        VStack(spacing: 0) {
            if session.isActive {
                banner.transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: session.isActive)
    }

    private var banner: some View {
        let count = store.tiles.count
        let label = count == 1
            ? "Multiview playing in background, 1 channel"
            : "Multiview playing in background, \(count) channels"
        return HStack(spacing: 12) {
            Image(systemName: "rectangle.split.2x2")
                .scaledFont(.system(size: 16, weight: .semibold))
                .foregroundColor(.accentPrimary)
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .scaledFont(.system(size: 15, weight: .semibold))
                    .foregroundColor(.textPrimary)
                    .lineLimit(1)
                Text(store.tiles.map(\.item.name).joined(separator: ", "))
                    .scaledFont(.system(size: 13))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .layoutPriority(1)
            Spacer()
            Button {
                session.returnToFullscreen()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .scaledFont(.system(size: 18, weight: .medium))
                    Text("Return to Multiview")
                        .scaledFont(.system(size: 22, weight: .medium))
                        .lineLimit(1)
                }
                .fixedSize()
                .foregroundColor(.white)
                .padding(.horizontal, 26)
                .padding(.vertical, 13)
                .background(Capsule().fill(Color.accentPrimary))
            }
            .buttonStyle(TVNoHighlightButtonStyle(isSelected: true))
            .tvFocusRingShape(.capsule)
            Button {
                session.stop()
            } label: {
                Text("Stop")
                    .scaledFont(.system(size: 22, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
                    .foregroundColor(Color.contrastText(.accentPrimary))
                    .padding(.horizontal, 26)
                    .padding(.vertical, 13)
                    .background(Capsule().stroke(Color.accentPrimary, lineWidth: 1))
            }
            .buttonStyle(TVNoHighlightButtonStyle())
            .tvFocusRingShape(.capsule)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.accentPrimary.opacity(0.4))
                .frame(height: 1)
        }
        .focusSection()
    }
}
#endif

/// Leaf wrapper that observes the store itself, so the List's body does not
/// re-render on every Multiview store publish; only this slot does.
struct MultiviewStagingBannerSlot: View {
    @ObservedObject private var multiviewStore = MultiviewStore.shared
    let activeServer: ServerConnection?

    var body: some View {
        VStack(spacing: 0) {
            #if os(tvOS)
            MultiviewBackgroundBannerSlot()
            RadioModeBannerSlot()
            #endif
            if multiviewStore.isStagingFromGuide {
                MultiviewStagingBanner(activeServer: activeServer)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: multiviewStore.isStagingFromGuide)
    }
}

/// Settings > Live TV > Program Info Button (Logan 2026-10-07). Android key
/// is the same string with the same values.
enum GuideProgramInfoButton {
    static let key = "guideProgramInfoButton"
    static let off = "off"
    static let current = "current"
    static let all = "all"
    static let defaultValue = off
    /// Which views carry the button (2026-10-13). Guide View defaults on so
    /// the existing setting keeps its meaning; List View defaults off. The
    /// Off / Current / All choice above applies to both.
    static let guideViewKey = "guideProgramInfoButtonGuideView"
    static let listViewKey = "guideProgramInfoButtonListView"

    static func shows(mode: String, isLive: Bool) -> Bool {
        switch mode {
        case all: return true
        case current: return isLive
        default: return false
        }
    }
}

// MARK: - Guide horizontal scroll (iPad drag lag, Logan 2026-10-07)

/// The guide's horizontal offset, kept OUT of `EPGGuideView`'s body.
///
/// The offset used to be `@State` on the guide, so every drag frame and every
/// release re-ran the whole guide body: every visible row, every channel
/// column cell (GuideChannelRow) and every program cell whose inputs the pass
/// touched. iPad log 2026-10-07 23:07:41: one second of drags evaluated
/// `GuideChannelRow=104 (13 distinct) GuideProgramCell=241 (91 distinct)`,
/// `[GUIDE] drag end cost 315.6ms (handler 0.1ms ...)`, and a release that
/// moved 2 pt still cost 64.7 ms (23:07:45.134), i.e. the cost was the full
/// body pass, not the cells the slice added.
///
/// Now only small reader views read `offset` (the per-row `.offset`, the time
/// strip, the now line, each cell's text pin), so a frame re-runs those and
/// nothing else. The row slice reads `sliceStep`, which changes only when the
/// viewport crosses a half-hour step, and then only the row slices re-run;
/// existing cells skip on their Equatable inputs.
/// Receives every guide horizontal offset change (see `GuideHScroll`).
@MainActor
protocol GuideHScrollListener: AnyObject {
    func guideHScrollChanged(offset: CGFloat, animation: Double)
}

@MainActor
@Observable
final class GuideHScroll {
    private(set) var offset: CGFloat
    /// floor(-offset / stepWidth): the half-hour step the viewport's left
    /// edge is in. Written only when it changes.
    private(set) var sliceStep: Int
    @ObservationIgnored private(set) var stepWidth: CGFloat

    init(offset: CGFloat, stepWidth: CGFloat) {
        self.offset = offset
        self.stepWidth = max(1, stepWidth)
        self.sliceStep = Self.step(for: offset, width: max(1, stepWidth))
    }

    /// UIKit rows (iOS canvas rows) that follow every offset change without
    /// a SwiftUI body pass: they move their text pins and info buttons with
    /// layer frame writes only.
    @ObservationIgnored private let listeners = NSHashTable<AnyObject>.weakObjects()
    /// Duration of the animation the NEXT `set` is wrapped in (the drag
    /// release glides 0.25 s), so listeners can animate their pins with the
    /// SwiftUI offset instead of jumping. Consumed by that `set`.
    @ObservationIgnored var nextChangeAnimation: Double = 0

    func addListener(_ listener: GuideHScrollListener) { listeners.add(listener) }
    func removeListener(_ listener: GuideHScrollListener) { listeners.remove(listener) }

    func set(_ value: CGFloat) {
        let animation = nextChangeAnimation
        nextChangeAnimation = 0
        // An equal write still invalidates every reader under Observation.
        guard value != offset else { return }
        offset = value
        let s = Self.step(for: value, width: stepWidth)
        if s != sliceStep { sliceStep = s }
        for case let l as GuideHScrollListener in listeners.allObjects {
            l.guideHScrollChanged(offset: value, animation: animation)
        }
    }

    func setStepWidth(_ width: CGFloat) {
        let w = max(1, width)
        guard w != stepWidth else { return }
        stepWidth = w
        let s = Self.step(for: offset, width: w)
        if s != sliceStep { sliceStep = s }
    }

    /// Offset of the step's leading edge (never right of the real viewport
    /// edge; at most one step left of it).
    var sliceOffset: CGFloat { -CGFloat(sliceStep) * stepWidth }

    nonisolated static func step(for offset: CGFloat, width: CGFloat) -> Int {
        Int((-offset / width).rounded(.down))
    }
}

/// Applies the live horizontal offset (times `sign`) to its content. The only
/// thing that re-runs per drag frame for a row.
struct GuideHOffsetModifier: ViewModifier {
    let scroll: GuideHScroll
    var sign: CGFloat = 1
    func body(content: Content) -> some View {
        content.offset(x: scroll.offset * sign)
    }
}

/// Hands the live offset to `content`. For the few views that must follow
/// every frame (time strip, now line, change hooks).
struct GuideHOffsetReader<Content: View>: View {
    let scroll: GuideHScroll
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View { content(scroll.offset) }
}

/// Hands the step-aligned slice offset to `content`: re-runs only when the
/// viewport crosses a half-hour step.
struct GuideHSliceReader<Content: View>: View {
    let scroll: GuideHScroll
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View { content(scroll.sliceOffset) }
}

/// Pixels of a cell hidden behind the channel column at the live offset,
/// clamped to the cell width and whole points, so only the cell under the
/// left edge sees a new value on a frame. Cells fully visible stay at 0 and
/// cells fully hidden stay at their width, and their Equatable body skips.
struct GuideCellClipReader<Content: View>: View {
    let scroll: GuideHScroll
    let cellX: CGFloat
    let cellWidth: CGFloat
    let columnWidth: CGFloat
    @ViewBuilder let content: (CGFloat) -> Content
    var body: some View {
        let screenX = columnWidth + scroll.offset + cellX
        let clip = min(max(0, columnWidth - screenX), cellWidth).rounded()
        content(clip)
    }
}

/// Sticky program labels (Logan 2026-10-11). Titles already pin to the
/// visible left edge through the leading clip; this adds the airing cell's
/// minimum visible width. Pure geometry in grid points, shared by the iOS
/// canvas rows and the tvOS cells.
enum GuideStickyLabel {
    /// Points the airing cell grows past its right edge so its visible part
    /// (from `viewLeft`, the program area's left edge in grid x) is at least
    /// `minVisible`. 0 when the cell is not airing, already that wide, or its
    /// right edge is off screen. Whole points, so only the cell under the
    /// left edge sees a new value on a frame.
    static func `extension`(isLive: Bool, cellX: CGFloat, cellWidth: CGFloat,
                            viewLeft: CGFloat, minVisible: CGFloat) -> CGFloat {
        guard isLive else { return 0 }
        let visible = cellX + cellWidth - max(viewLeft, cellX)
        guard visible > 0, visible < minVisible else { return 0 }
        return (minVisible - visible).rounded()
    }
}

/// tvOS cell clip reader with the sticky-label rules: the leading clip
/// (pinned text), the airing cell's extension, and for the cell right after
/// an airing cell, a clip that pushes its text past that extension.
struct GuideCellPinReader<Content: View>: View {
    let scroll: GuideHScroll
    let cellX: CGFloat
    let cellWidth: CGFloat
    let isLive: Bool
    /// Grid x and width of the previous cell in the row when it is airing.
    let previousLive: (x: CGFloat, width: CGFloat)?
    let minVisible: CGFloat
    @ViewBuilder let content: (_ clip: CGFloat, _ extra: CGFloat) -> Content
    var body: some View {
        let (clip, extra) = pins(viewLeft: -scroll.offset)
        content(clip, extra)
            .zIndex(extra > 0 ? 1 : 0)
    }

    private func pins(viewLeft: CGFloat) -> (CGFloat, CGFloat) {
        let extra = GuideStickyLabel.extension(isLive: isLive, cellX: cellX, cellWidth: cellWidth,
                                               viewLeft: viewLeft, minVisible: minVisible)
        var edge = viewLeft
        if let p = previousLive {
            let pExtra = GuideStickyLabel.extension(isLive: true, cellX: p.x, cellWidth: p.width,
                                                    viewLeft: viewLeft, minVisible: minVisible)
            if pExtra > 0 { edge = max(edge, p.x + p.width + pExtra) }
        }
        return (min(max(0, edge - cellX), cellWidth).rounded(), extra)
    }
}

#if !os(tvOS)
// MARK: - Guide canvas row (iOS / iPadOS)

/// iPad drag lag, round 3 (Logan 2026-10-07). Two rounds of trimming the
/// one-SwiftUI-view-per-programme cell left the release at 88 to 135 ms
/// (iPad log 23:36:04 to 23:36:11: `[GUIDE] drag end cost 116.1ms (handler
/// 19.7ms, travel 322pt, live cells 79 -> 89)`), with every [PROFILE] sample
/// inside SwiftUI/AttributeGraph/CoreGraphics render and ~900 layers for 13
/// rows. The cost was the SwiftUI cell tree itself (about 90 live cells, each
/// a stack of Text views, observers and an anchor view), not app logic, so
/// the row now draws its cells the way the Android guide does: one UIKit view
/// per row, one background layer and one CoreText bitmap per programme,
/// cached until the programme, its state, the row geometry or the theme
/// changes. A drag frame moves layers only; a release adds the few cells the
/// new hour slice brings in and renders their text off the main thread.
/// tvOS keeps the focusable `GuideProgramButton` cells (the focus engine
/// needs a focusable view per programme).
struct GuideCanvasSlot: Equatable {
    let prog: GuideProgram
    /// Grid x of the cell's leading edge and its drawn width.
    let x: CGFloat
    let width: CGFloat
    /// The instant at the leading edge and the grid scale (Broadcast's
    /// elapsed shade ends at (now - start) * pointsPerSecond).
    var start: Date = .distantPast
    var pointsPerSecond: CGFloat = 0
}

/// Everything one cell draws. Equal models draw the same pixels.
struct GuideCanvasCellModel: Equatable {
    let prog: GuideProgram
    let x: CGFloat
    let width: CGFloat
    let isLive: Bool
    let canReplay: Bool
    let hasReminder: Bool
    let hasRecording: Bool
    /// Program Info Button setting allows it for this programme and the
    /// guide is not picking for Multiview. The width gate is applied per
    /// frame by the row view.
    let infoAllowed: Bool
    let timeText: String
    /// Broadcast: points of the airing cell already gone (shaded), else 0.
    var elapsed: CGFloat = 0
    /// Broadcast: the program has ended (its text draws dimmer).
    var hasEnded: Bool = false
}

/// Row-wide drawing inputs. A change re-renders every cell of the row.
struct GuideCanvasStyle: Equatable {
    var guideScale: CGFloat
    var textScale: CGFloat
    var subtextScale: CGFloat
    var showBadges: Bool
    var hiddenBadges: String
    var categoryColors: Bool
    var rounded: Bool
    /// Settings > Live TV > Guide Style is Broadcast.
    var broadcast: Bool = false
    /// Settings > Live TV > Guide Colors resolves to the Studio palette.
    var studio: Bool = false
    var isPhone: Bool
    var themeToken: String
}

struct GuideCanvasRow: View {
    let channel: ChannelDisplayItem
    let slots: [GuideCanvasSlot]
    let originX: CGFloat
    let rowHeight: CGFloat
    let viewportWidth: CGFloat
    let shortTimeFormatter: DateFormatter
    let scroll: GuideHScroll
    let onSelect: (ChannelDisplayItem) -> Void
    let onMultiviewIntent: (ChannelDisplayItem) -> Void
    let onWatchCatchup: (ChannelDisplayItem, GuideProgram) -> Void

    @ObservedObject private var recordingCoordinator = RecordingCoordinator.shared
    /// Not observed (iPad 2026-10-14: every MultiviewStore publish, e.g. a
    /// session reset, re-evaluated the whole guide 8 times in a second).
    /// Rendering reads `staging`, which publishes only the staging flag.
    private var multiviewStore: MultiviewStore { .shared }
    @ObservedObject private var staging = GuideStagingState.shared
    @ObservedObject private var theme = ThemeManager.shared
    @EnvironmentObject private var favoritesStore: FavoritesStore
    @AppStorage(CategoryColor.enabledKey) private var categoryColorsEnabled: Bool = true
    @KeyedAppStorage(epgBadgesVisibleKey) private var showEpgBadges = true
    @KeyedAppStorage(LogoCorners.guideCellsKey) private var roundedGuideCorners = LogoCorners.guideCellsDefault
    @KeyedAppStorage(LogoCorners.guideStyleKey) private var guideStyleRaw = LogoCorners.guideStyleDefault
    @KeyedAppStorage(LogoCorners.guideColorsKey) private var guideColorsRaw = LogoCorners.guideColorsDefault
    @Environment(\.colorScheme) private var rowColorScheme
    @AppStorage(GuideProgramInfoButton.key) private var programInfoButtonMode = GuideProgramInfoButton.defaultValue
    /// Settings > Live TV > Program Info Button > Guide View.
    @AppStorage(GuideProgramInfoButton.guideViewKey) private var programInfoInGuide = true
    @AppStorage("guideScale") private var guideScaleRaw: Double = 1.0
    @KeyedAppStorage("ui.hiddenEpgBadges") private var hiddenEpgBadgesRaw = ""
    @Environment(\.aerioTextScale) private var textScale
    @Environment(\.aerioSubtextScale) private var subtextScale

    @State private var recordTarget: GuideProgram?
    @State private var programInfo: ProgramInfoTarget?
    @State private var collectionChannel: ChannelDisplayItem?
    @State private var showCollectionPicker = false
    @State private var showNewCollectionAlert = false
    @State private var newCollectionName = ""

    /// "h:mm - h:mm" strings, shared by every row. Keyed by the two
    /// instants; dropped when the clock format changes.
    private static var timeCache: [String: String] = [:]
    private static var timeCacheFormat = ""

    private func timeText(_ p: GuideProgram) -> String {
        let fmt = shortTimeFormatter.dateFormat ?? ""
        if fmt != Self.timeCacheFormat || Self.timeCache.count > 4000 {
            Self.timeCache.removeAll(keepingCapacity: true)
            Self.timeCacheFormat = fmt
        }
        let key = "\(p.start.timeIntervalSinceReferenceDate)|\(p.end.timeIntervalSinceReferenceDate)"
        if let s = Self.timeCache[key] { return s }
        let s = "\(shortTimeFormatter.string(from: p.start)) - \(shortTimeFormatter.string(from: p.end))"
        Self.timeCache[key] = s
        return s
    }

    private var style: GuideCanvasStyle {
        GuideCanvasStyle(
            guideScale: CGFloat(max(0.85, min(1.5, guideScaleRaw))),
            textScale: textScale, subtextScale: subtextScale,
            showBadges: showEpgBadges, hiddenBadges: hiddenEpgBadgesRaw,
            categoryColors: categoryColorsEnabled, rounded: roundedGuideCorners,
            broadcast: GuideStyle(stored: guideStyleRaw) == .broadcast,
            studio: GuideStudioPalette.active(colors: guideColorsRaw, style: guideStyleRaw, isDark: rowColorScheme == .dark),
            isPhone: UIDevice.current.userInterfaceIdiom == .phone,
            themeToken: "\(theme.selectedTheme)|\(theme.appearanceMode)|\(theme.useCustomAccent)|\(theme.customAccentHex)|\(theme.customThemeHex)|\(theme.textContrast)|\(theme.trueBlack)")
    }

    private func models(now: Date) -> [GuideCanvasCellModel] {
        _ = staging.isStaging
        let reminders = ReminderManager.shared
        let broadcast = GuideStyle(stored: guideStyleRaw) == .broadcast
        return slots.map { slot in
            let p = slot.prog
            let live = p.start <= now && p.end > now
            let future = p.start > now
            let elapsed = broadcast && live
                ? min(slot.width, max(0, CGFloat(now.timeIntervalSince(slot.start)) * slot.pointsPerSecond).rounded())
                : 0
            return GuideCanvasCellModel(
                prog: p, x: slot.x, width: slot.width, isLive: live,
                canReplay: channel.canReplay(start: p.start, end: p.end, now: now),
                hasReminder: future && reminders.hasReminder(
                    forKey: ReminderManager.programKey(channelName: channel.name, title: p.title, start: p.start)),
                hasRecording: recordingCoordinator.hasGuideRecordingMarker(
                    channelID: channel.id, channelName: channel.name,
                    dispatcharrChannelID: channel.dispatcharrChannelID,
                    title: p.title, start: p.start, end: p.end),
                infoAllowed: programInfoInGuide
                    && GuideProgramInfoButton.shows(mode: programInfoButtonMode, isLive: live),
                timeText: timeText(p),
                elapsed: elapsed,
                hasEnded: broadcast && p.end <= now)
        }
    }

    var body: some View {
        let _ = TabProbe.body("GuideCanvasRow", key: channel.id)
        // Minute tick: the live tint, catch-up badge and reminder bell follow
        // the clock. Only cells whose model changed redraw.
        TimelineView(.everyMinute) { context in
            GuideCanvasRowRepresentable(
                cells: models(now: context.date), originX: originX, rowHeight: rowHeight,
                viewportWidth: viewportWidth, style: style, scroll: scroll,
                onTap: { handleTap($0) },
                onInfo: { programInfo = infoTarget(for: $0) },
                menuItems: { menuItems(for: $0) })
        }
        .background(
            Color.clear
                .sheet(item: $recordTarget) { prog in
                    RecordProgramSheet(
                        programTitle: prog.title,
                        programDescription: prog.description,
                        channelID: channel.id,
                        channelName: channel.name,
                        scheduledStart: prog.start,
                        scheduledEnd: prog.end,
                        isLive: prog.isLive,
                        dispatcharrChannelID: channel.dispatcharrChannelID,
                        streamURL: channel.streamURL,
                        channelLogoURL: channel.logoURL,
                        programSubTitle: prog.subTitle,
                        programSeason: prog.season,
                        programEpisode: prog.episode,
                        programID: prog.programID,
                        channelTVGID: channel.tvgID
                    )
                }
        )
        .programInfoPresenter(item: $programInfo, usesGuideCorners: true)
        .confirmationDialog("Add to Collection", isPresented: $showCollectionPicker, titleVisibility: .visible) {
            ForEach(ChannelCollectionsStore.shared.collections) { c in
                Button((ChannelCollectionsStore.shared.contains(channelID: channel.id, in: c.id) ? "\u{2713} " : "") + c.name) {
                    ChannelCollectionsStore.shared.toggleMember(channelID: channel.id, in: c.id)
                }
            }
            Button("New Collection") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showNewCollectionAlert = true }
            }
        }
        .alert("New Collection", isPresented: $showNewCollectionAlert) {
            TextField("Name", text: $newCollectionName)
            Button("Add at Beginning") {
                ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channel.id], placement: .beginning)
                newCollectionName = ""
            }
            Button("Add at End") {
                ChannelCollectionsStore.shared.create(name: newCollectionName, memberIDs: [channel.id], placement: .end)
                newCollectionName = ""
            }
            Button("Cancel", role: .cancel) { newCollectionName = "" }
        } message: {
            Text("Name the collection and choose where its pill appears in the Live TV row.")
        }
    }

    private func handleTap(_ prog: GuideProgram) {
        if multiviewStore.isStagingFromGuide {
            onMultiviewIntent(channel)
        } else if channel.canReplay(start: prog.start, end: prog.end) {
            onWatchCatchup(channel, prog)
        } else {
            onSelect(channel)
        }
    }

    private func infoTarget(for prog: GuideProgram) -> ProgramInfoTarget {
        ProgramInfoTarget(
            channelName: channel.name, title: prog.title, start: prog.start, end: prog.end,
            description: prog.description, category: prog.category, programID: prog.programID,
            posterURLString: prog.posterURL,
            subTitle: prog.subTitle, season: prog.season, episode: prog.episode,
            isNew: prog.isNew, isLiveBroadcast: prog.isLiveBroadcast,
            isPremiere: prog.isPremiere, isFinale: prog.isFinale, isRepeat: prog.isRepeat)
    }

    /// Same items, order and wording as the former per-cell menu.
    private func menuItems(for prog: GuideProgram) -> [SystemMenuItem] {
        let channelItem = channel
        let reminderManager = ReminderManager.shared
        let reminderKey = ReminderManager.programKey(channelName: channelItem.name, title: prog.title, start: prog.start)
        let canReplayNow = channelItem.canReplay(start: prog.start, end: prog.end)
        var items: [SystemMenuItem] = []
        if canReplayNow {
            items.append(.init(title: "Watch", systemImage: "clock.arrow.circlepath") { onWatchCatchup(channelItem, prog) })
        } else if prog.isLive {
            items.append(.init(title: "Watch", systemImage: "play.fill") {
                RadioModeSession.noteWatchVideo(channelItem)
                onSelect(channelItem)
            })
        }
        if let radioTitle = RadioModeSession.menuTitle(for: channelItem) {
            items.append(.init(title: radioTitle, systemImage: RadioModeSession.menuSymbol) {
                RadioModeSession.menuAction(for: channelItem)
            })
        }
        if let flagTitle = RadioModeSession.radioFlagMenuTitle(for: channelItem) {
            items.append(.init(title: flagTitle, systemImage: RadioModeSession.radioFlagMenuSymbol) {
                RadioModeSession.radioFlagMenuAction(for: channelItem)
            })
        }
        let isFav = favoritesStore.isFavorite(channelItem.id)
        let favorites = favoritesStore
        items.append(.init(title: isFav ? "Remove from Favorites" : "Add to Favorites",
                           systemImage: isFav ? "star.slash" : "star") { favorites.toggle(channelItem) })
        if RecentChannelsStore.shared.contains(channelItem.id) {
            items.append(.init(title: "Remove from Recently Watched", systemImage: "clock.badge.xmark", destructive: true) {
                RecentChannelsStore.shared.remove(id: channelItem.id)
            })
        }
        let mvState = PlayerSession.shared.liveTVMultiviewMenuState(channelID: channelItem.id)
        let isStaged = mvState == .remove
        items.append(.init(title: isStaged ? "Remove from Multiview" : "Add to Multiview",
                           systemImage: isStaged ? "rectangle.3.group" : "rectangle.3.group.fill",
                           disabled: mvState == .addDisabled) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { onMultiviewIntent(channelItem) }
        })
        items.append(.init(title: "Add Channel to Collection", systemImage: "folder.badge.plus") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { showCollectionPicker = true }
        })
        if let cid = ChannelCollectionsStore.shared.activeFilterCollectionID,
           let coll = ChannelCollectionsStore.shared.collection(id: cid),
           coll.memberIDs.contains(channelItem.id) {
            items.append(.init(title: "Remove from \(coll.name)", systemImage: "folder.badge.minus", destructive: true) {
                ChannelCollectionsStore.shared.removeMember(channelID: channelItem.id, in: cid)
            })
        } else if ChannelCollectionsStore.shared.activeFilterCollectionID == nil,
                  ChannelCollectionsStore.shared.isInAnyCollection(channelItem.id) {
            items.append(.init(title: "Remove from All Collections", systemImage: "folder.badge.minus", destructive: true) {
                ChannelCollectionsStore.shared.removeFromAllCollections(channelItem.id)
            })
        }
        let target = infoTarget(for: prog)
        items.append(.init(title: "Program Info", systemImage: "info.circle") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { programInfo = target }
        })
        // Same tier gate as the former cell: a future programme records on
        // the server only, which needs an admin Dispatcharr account.
        if prog.end > Date(),
           prog.isLive || (ChannelStore.shared.activeServer?.dispatcharrCanRecordToServer ?? true) {
            items.append(.init(title: prog.isLive ? "Record from Now" : "Record", systemImage: "record.circle") {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { recordTarget = prog }
            })
        }
        if prog.start > Date() {
            if reminderManager.hasReminder(forKey: reminderKey) {
                items.append(.init(title: "Cancel Reminder", systemImage: "bell.slash", destructive: true) {
                    reminderManager.cancelReminder(forKey: reminderKey)
                })
            } else {
                items.append(.init(title: "Set Reminder", systemImage: "bell.badge") {
                    reminderManager.scheduleReminder(programTitle: prog.title, channelName: channelItem.name,
                                                     startTime: prog.start)
                })
            }
        }
        return items
    }
}

/// Inputs that change the drawing. Closures are left out (they differ on
/// every parent render); observed objects inside still invalidate the row.
extension GuideCanvasRow: @MainActor Equatable {
    static func == (a: GuideCanvasRow, b: GuideCanvasRow) -> Bool {
        a.channel == b.channel && a.slots == b.slots && a.originX == b.originX
            && a.rowHeight == b.rowHeight && a.viewportWidth == b.viewportWidth
            && a.shortTimeFormatter === b.shortTimeFormatter && a.scroll === b.scroll
    }
}

struct GuideCanvasRowRepresentable: UIViewRepresentable {
    let cells: [GuideCanvasCellModel]
    let originX: CGFloat
    let rowHeight: CGFloat
    let viewportWidth: CGFloat
    let style: GuideCanvasStyle
    let scroll: GuideHScroll
    let onTap: (GuideProgram) -> Void
    let onInfo: (GuideProgram) -> Void
    let menuItems: (GuideProgram) -> [SystemMenuItem]

    func makeUIView(context: Context) -> GuideCanvasRowView {
        GuideCanvasRowView(scroll: scroll)
    }

    func updateUIView(_ v: GuideCanvasRowView, context: Context) {
        v.onTap = onTap
        v.onInfo = onInfo
        v.menuItems = menuItems
        v.apply(cells: cells, originX: originX, rowHeight: rowHeight,
                viewportWidth: viewportWidth, style: style)
    }

    static func dismantleUIView(_ v: GuideCanvasRowView, coordinator: ()) {
        v.tearDown()
    }
}

/// Colors resolved for the row's trait collection, rebuilt on a style or
/// appearance change.
private struct GuideCanvasPalette {
    let primary: CGColor
    let secondary: CGColor
    let tertiary: CGColor
    let accent: CGColor
    let border: CGColor
    let record: CGColor
    var liveFill: CGColor
    var cardFill: CGColor
    let infoImage: CGImage?
    var categoryFills: [String: CGColor] = [:]

    @MainActor
    init(traits: UITraitCollection) {
        func cg(_ c: Color) -> CGColor { UIColor(c).resolvedColor(with: traits).cgColor }
        primary = cg(.textPrimary)
        secondary = cg(Color.contrastText(.textSecondary))
        tertiary = cg(Color.contrastText(.textTertiary))
        accent = cg(.accentPrimary)
        border = cg(.borderMedium)
        record = UIColor(red: 1.0, green: 0.28, blue: 0.34, alpha: 1).cgColor
        liveFill = cg(Color.accentPrimary.opacity(0.25))
        cardFill = cg(.cardBackground)
        let tint = UIColor(Color.textSecondary).resolvedColor(with: traits)
        infoImage = UIImage(systemName: "info.circle",
                            withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium))?
            .withTintColor(tint, renderingMode: .alwaysOriginal)
            .rasterized(scale: traits.displayScale > 0 ? traits.displayScale : 2)
    }
}

private extension UIImage {
    func rasterized(scale: CGFloat) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }
}

final class GuideCanvasRowView: UIView, GuideHScrollListener, UIContextMenuInteractionDelegate {
    private final class Cell {
        var model: GuideCanvasCellModel
        let container = CALayer()
        /// Broadcast: the shade over the elapsed part of the airing cell.
        let shade = CALayer()
        let text = CALayer()
        let info = CALayer()
        /// Left clip and text width the current bitmap was drawn for.
        var renderedClip: CGFloat = -1
        var renderedWidth: CGFloat = 0
        var renderedReserve = false
        var token = 0
        init(model: GuideCanvasCellModel) { self.model = model }
    }

    var onTap: (GuideProgram) -> Void = { _ in }
    var onInfo: (GuideProgram) -> Void = { _ in }
    var menuItems: (GuideProgram) -> [SystemMenuItem] = { _ in [] }

    private var cells: [String: Cell] = [:]
    private var originX: CGFloat = 0
    private var rowHeight: CGFloat = 0
    private var viewportWidth: CGFloat = 0
    private var style: GuideCanvasStyle?
    private var palette: GuideCanvasPalette?
    /// Broadcast gutter on each tile's trailing and bottom edge (0 in Classic).
    private var gutter: CGFloat { style?.broadcast == true ? GuideStyle.broadcast.cellGap : 0 }
    /// Height of a cell's tile: the row less the Broadcast bottom gutter.
    private var cellHeight: CGFloat { max(1, rowHeight - gutter) }
    private weak var scroll: GuideHScroll?
    private var offset: CGFloat
    private var settleWork: DispatchWorkItem?
    private var menuGhost: UIView?

    private static let renderQueue = DispatchQueue(label: "app.molinete.aerio.guide-canvas",
                                                   qos: .userInitiated, attributes: .concurrent)
    private static let paddingH: CGFloat = 8
    private static let paddingV: CGFloat = 6
    private static let minWidthForText: CGFloat = 44
    private static let infoSide: CGFloat = 18
    private static let infoInset: CGFloat = 4
    private static let infoMinVisibleWidth: CGFloat = 120
    /// Sticky label (Logan 2026-10-11): while the airing cell's right edge is
    /// on screen it never shows less than this much, so a program with a few
    /// minutes left still shows its title. The extension draws over the start
    /// of the next cell, whose text pins past it.
    static let liveMinVisibleWidth: CGFloat = 72

    init(scroll: GuideHScroll) {
        self.scroll = scroll
        self.offset = scroll.offset
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        scroll.addListener(self)
        addInteraction(UIContextMenuInteraction(delegate: self))
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        isAccessibilityElement = false
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) { (view: GuideCanvasRowView, _: UITraitCollection) in
            view.palette = nil
            view.rebuildAll()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func tearDown() {
        scroll?.removeListener(self)
        settleWork?.cancel()
        for _ in cells.values { LiveCensus.cellDisappeared() }
        cells.removeAll()
    }

    // MARK: Model

    func apply(cells models: [GuideCanvasCellModel], originX: CGFloat, rowHeight: CGFloat,
               viewportWidth: CGFloat, style: GuideCanvasStyle) {
        let styleChanged = style != self.style
        let heightChanged = rowHeight != self.rowHeight
        let viewportChanged = viewportWidth != self.viewportWidth
        let initial = cells.isEmpty
        self.originX = originX
        self.rowHeight = rowHeight
        self.viewportWidth = viewportWidth
        self.style = style
        if styleChanged || palette == nil {
            var fresh = GuideCanvasPalette(traits: traitCollection)
            if style.studio {
                // Studio: lifted cell and airing layers derived from the theme.
                let studio = GuideStudioPalette.make(
                    background: UIColor(Color.appBackground).resolvedColor(with: traitCollection),
                    accent: UIColor(Color.accentPrimary).resolvedColor(with: traitCollection))
                fresh.cardFill = studio.cell.cgColor
                fresh.liveFill = studio.airing.cgColor
            }
            // Broadcast leaves the airing program unhighlighted.
            if style.broadcast { fresh.liveFill = fresh.cardFill }
            palette = fresh
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var keep = Set<String>()
        keep.reserveCapacity(models.count)
        for m in models {
            let id = m.prog.id
            keep.insert(id)
            if let cell = cells[id] {
                let redraw = styleChanged || heightChanged || viewportChanged || cell.model != m
                cell.model = m
                layoutContainer(cell)
                if redraw { render(cell, sync: false) }
            } else {
                let cell = Cell(model: m)
                cell.shade.backgroundColor = UIColor.black.withAlphaComponent(0.22).cgColor
                cell.container.addSublayer(cell.shade)
                for l in [cell.text, cell.info] {
                    l.contentsGravity = .topLeft
                    l.contentsScale = currentScale
                    cell.container.addSublayer(l)
                }
                cell.info.contentsGravity = .resizeAspect
                cell.container.masksToBounds = true
                cell.container.cornerCurve = .continuous
                layer.addSublayer(cell.container)
                cells[id] = cell
                LiveCensus.cellAppeared()
                layoutContainer(cell)
                // A row coming on screen draws its visible cells now (no
                // blank flash); slice growth on a release renders off-main.
                render(cell, sync: initial && intersectsViewport(cell))
            }
        }
        for (id, cell) in cells where !keep.contains(id) {
            cell.container.removeFromSuperlayer()
            cells[id] = nil
            LiveCensus.cellDisappeared()
        }
        layoutPins()
        CATransaction.commit()
        rebuildAccessibility()
        auditLayout()
    }

    // MARK: Layout audit

    /// Window x of each cell at the previous layout, and the guide offset it
    /// was measured at.
    private var auditX: [String: CGFloat] = [:]
    private var auditOffset: CGFloat = .nan
    private static var lastAuditLog: CFAbsoluteTime = 0

    /// `[GUIDE] row layout`: a cell whose on-screen x moved more than 2 pt
    /// between two consecutive layouts with no guide offset change, or a row
    /// whose own frame is being animated (its cells would slide while their
    /// layers are already placed). At most once per second, app wide.
    private func auditLayout() {
        guard window != nil else { return }
        var moved: (String, CGFloat)? = nil
        var next: [String: CGFloat] = [:]
        next.reserveCapacity(cells.count)
        for (id, cell) in cells {
            let x = layer.convert(cell.container.frame, to: nil).minX
            next[id] = x
            if offset == auditOffset, let prev = auditX[id], abs(prev - x) > 2,
               moved == nil || abs(prev - x) > abs(moved!.1) {
                moved = (cell.model.prog.title, x - prev)
            }
        }
        auditX = next
        auditOffset = offset
        if let (title, dx) = moved, Self.auditMayLog() {
            debugLog(String(format: "[GUIDE] row layout: cell moved %.1fpt without an offset change (\"%@\", originX %.0f, offset %.0f)",
                            dx, title, originX, offset))
        }
        // SwiftUI attaches a frame animation after updateUIView returns, so
        // look once the current transaction has been committed.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.window != nil else { return }
                let layers = [self.layer, self.superview?.layer].compactMap { $0 }
                let keys = layers.flatMap { $0.animationKeys() ?? [] }
                    .filter { $0.hasPrefix("position") || $0.hasPrefix("bounds") }
                guard !keys.isEmpty, Self.auditMayLog() else { return }
                let model = self.layer.frame.minX
                let shown = (self.layer.presentation() ?? self.layer).frame.minX
                debugLog(String(format: "[GUIDE] row layout: row frame animating (keys %@, presentation x %.0f, model x %.0f, originX %.0f)",
                                keys.joined(separator: ","), shown, model, self.originX))
            }
        }
    }

    private static func auditMayLog() -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        guard now - lastAuditLog >= 1 else { return false }
        lastAuditLog = now
        return true
    }

    private func rebuildAll() {
        guard let style else { return }
        let models = cells.values.map(\.model)
        self.style = nil   // force a full redraw
        apply(cells: models, originX: originX, rowHeight: rowHeight,
              viewportWidth: viewportWidth, style: style)
    }

    private var currentScale: CGFloat {
        traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    }

    private func intersectsViewport(_ cell: Cell) -> Bool {
        let vL = -offset, vR = vL + viewportWidth
        return cell.model.x < vR && cell.model.x + cell.model.width > vL
    }

    private func layoutContainer(_ cell: Cell) {
        guard let style, var palette else { return }
        let m = cell.model
        // Broadcast leaves a gutter on each cell's trailing and bottom edge so
        // the guide reads as separate rounded tiles, the same 2 pt both ways
        // (the old inset on all four sides was undone horizontally by
        // layoutPins, leaving 1 pt between cells and 5 pt between rows).
        cell.container.frame = CGRect(x: m.x - originX, y: 0,
                                      width: max(1, m.width - gutter), height: cellHeight)
        if style.broadcast, let radius = GuideStyle.broadcast.cellRadius {
            cell.container.cornerRadius = max(0, min(radius, min(m.width, cellHeight) * LogoCorners.maxRadiusFraction))
            cell.container.cornerCurve = .continuous
            cell.container.borderWidth = 0
        } else {
            cell.container.cornerRadius = style.rounded
                ? max(0, min(LogoCorners.guideRadius, min(m.width, rowHeight) * LogoCorners.maxRadiusFraction))
                : 0
            cell.container.borderWidth = 0
        }
        let key = "\(m.prog.category)|\(m.isLive)"
        let fill: CGColor
        if style.categoryColors, let cached = palette.categoryFills[key] {
            fill = cached
        } else if style.categoryColors,
                  let c = CategoryColor.backgroundColor(rawCategory: m.prog.category, isLive: m.isLive, isFocused: false) {
            fill = UIColor(c).resolvedColor(with: traitCollection).cgColor
            palette.categoryFills[key] = fill
            self.palette = palette
        } else {
            fill = m.isLive ? palette.liveFill : palette.cardFill
        }
        cell.container.backgroundColor = fill
        cell.shade.isHidden = m.elapsed <= 0
        cell.text.opacity = m.hasEnded ? 0.58 : 1
        cell.shade.frame = CGRect(x: 0, y: 0, width: min(m.elapsed, max(1, m.width - gutter)), height: cellHeight)
        cell.info.contents = palette.infoImage
    }

    // MARK: Scroll

    func guideHScrollChanged(offset: CGFloat, animation: Double) {
        self.offset = offset
        CATransaction.begin()
        if animation > 0 {
            CATransaction.setAnimationDuration(animation)
            // Same curve as the guide's release glide so pins track it.
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.25, 1, 0.5, 1))
        } else {
            CATransaction.setDisableActions(true)
        }
        layoutPins()
        CATransaction.commit()
        // Once the guide settles, redraw the (at most one or two) cells whose
        // pinned text now has a different width.
        settleWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.redrawPinnedCells() }
        }
        settleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15 + animation, execute: work)
    }

    /// Pixels of the cell hidden left of the program area (text pins to the
    /// visible edge), whole points, clamped to the width.
    /// The pin edge is the program area's left edge, or the right edge of an
    /// airing cell extended over this one (see `liveExtension`).
    private func leftClip(_ m: GuideCanvasCellModel) -> CGFloat {
        var edge = -offset
        if !m.isLive, let cover = liveCoverEdge, cover > m.x { edge = max(edge, cover) }
        return min(max(0, edge - m.x), m.width).rounded()
    }

    /// Points the airing cell grows past its right edge so its visible part
    /// is at least `liveMinVisibleWidth`; 0 once it is wider or off screen.
    private func liveExtension(_ m: GuideCanvasCellModel) -> CGFloat {
        GuideStickyLabel.extension(isLive: m.isLive, cellX: m.x, cellWidth: m.width,
                                   viewLeft: -offset, minVisible: Self.liveMinVisibleWidth)
    }

    /// Grid x where the extended airing cell of this row ends, if extended.
    private var liveCoverEdge: CGFloat? {
        for cell in cells.values where cell.model.isLive {
            let ext = liveExtension(cell.model)
            if ext > 0 { return cell.model.x + cell.model.width + ext }
        }
        return nil
    }

    /// Width the cell draws at most: its own, or the minimum visible width
    /// for the airing cell (text is laid out once for that).
    private func drawWidth(_ m: GuideCanvasCellModel) -> CGFloat {
        m.isLive ? max(m.width, Self.liveMinVisibleWidth) : m.width
    }

    private func infoVisible(_ m: GuideCanvasCellModel, clip: CGFloat) -> Bool {
        m.infoAllowed && m.width >= Self.minWidthForText && m.width - clip >= Self.infoMinVisibleWidth
    }

    private func textWidth(_ m: GuideCanvasCellModel, clip: CGFloat) -> CGFloat {
        let visible = m.width - gutter + liveExtension(m) - clip
        // Lay out for the widest the pinned text can get while the airing
        // cell stays extended, so a drag only crops the bitmap.
        let w = m.isLive ? max(visible, Self.liveMinVisibleWidth) : visible
        return min(w, max(viewportWidth, 1)) - 2 * Self.paddingH
    }

    private func layoutPins() {
        for cell in cells.values {
            let m = cell.model
            let ext = liveExtension(m)
            let frameWidth = max(1, m.width - gutter) + ext
            if cell.container.frame.width != frameWidth {
                cell.container.frame.size.width = frameWidth
            }
            let z: CGFloat = ext > 0 ? 1 : 0
            if cell.container.zPosition != z { cell.container.zPosition = z }
            let clip = leftClip(m)
            let visibleTextWidth = max(0, frameWidth - clip - 2 * Self.paddingH)
            let shownWidth = min(cell.renderedWidth, visibleTextWidth)
            let frame = CGRect(x: clip + Self.paddingH, y: Self.paddingV,
                               width: shownWidth, height: max(0, cellHeight - 2 * Self.paddingV))
            if cell.text.frame != frame {
                cell.text.frame = frame
                cell.text.masksToBounds = true
            }
            let showInfo = infoVisible(m, clip: clip)
            if cell.info.isHidden == showInfo { cell.info.isHidden = !showInfo }
            if showInfo {
                // Bottom-right corner of the cell (Logan 2026-10-07): clear of
                // the description, which the text layout keeps out of this box.
                let f = CGRect(x: frameWidth - Self.infoInset - Self.infoSide,
                               y: cellHeight - Self.infoInset - Self.infoSide,
                               width: Self.infoSide, height: Self.infoSide)
                if cell.info.frame != f { cell.info.frame = f }
            }
        }
    }

    private func redrawPinnedCells() {
        for cell in cells.values {
            let clip = leftClip(cell.model)
            let reserve = infoVisible(cell.model, clip: clip)
            if clip != cell.renderedClip || reserve != cell.renderedReserve {
                render(cell, sync: false)
            }
        }
    }

    // MARK: Rendering

    private func render(_ cell: Cell, sync: Bool) {
        cell.token &+= 1
        let token = cell.token
        let clip = leftClip(cell.model)
        cell.renderedClip = clip
        let reserve = infoVisible(cell.model, clip: clip)
        cell.renderedReserve = reserve
        guard let spec = makeSpec(cell.model, clip: clip, reserveInfo: reserve) else {
            cell.text.contents = nil
            cell.renderedWidth = 0
            return
        }
        if sync {
            cell.text.contents = GuideCanvasRenderer.render(spec)
            cell.renderedWidth = spec.size.width
            return
        }
        let box = GuideCanvasSpecBox(spec: spec)
        Self.renderQueue.async { [weak self] in
            let image = GuideCanvasImageBox(image: GuideCanvasRenderer.render(box.spec))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let cell = self.cells[box.spec.id], cell.token == token else { return }
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    cell.text.contents = image.image
                    cell.renderedWidth = box.spec.size.width
                    self.layoutPins()
                    CATransaction.commit()
                }
            }
        }
    }

    private func makeSpec(_ m: GuideCanvasCellModel, clip: CGFloat, reserveInfo: Bool) -> GuideCanvasRenderSpec? {
        guard let style, let palette, drawWidth(m) >= Self.minWidthForText else { return nil }
        let width = textWidth(m, clip: clip)
        let height = cellHeight - 2 * Self.paddingV
        guard width >= 4, height > 0 else { return nil }
        let p = m.prog
        let gs = style.guideScale
        let ts = style.textScale
        let sub = ts * style.subtextScale
        func font(_ size: CGFloat, _ weight: UIFont.Weight, italic: Bool = false) -> UIFont {
            let f = UIFont.systemFont(ofSize: size, weight: weight)
            guard italic, let d = f.fontDescriptor.withSymbolicTraits(.traitItalic) else { return f }
            return UIFont(descriptor: d, size: size)
        }
        let oneLine = style.broadcast
        let subShown = !oneLine && (p.subTitle.map { !$0.isEmpty && $0 != p.title && $0 != p.description } ?? false)
        let seLabel = style.showBadges ? seasonEpisodeLabel(season: p.season, episode: p.episode) : nil
        var flags: [(String, CGColor)] = []
        if style.showBadges {
            let hidden = Set(style.hiddenBadges.split(separator: "\n").map(String.init))
            for f in epgFlagBadges(isLiveBroadcast: p.isLiveBroadcast, isNew: p.isNew, isPremiere: p.isPremiere,
                                   isFinale: p.isFinale, isRepeat: p.isRepeat) where !hidden.contains(f.label) {
                flags.append((f.label, UIColor(f.color).cgColor))
            }
        }
        // Broadcast: only NEW / LIVE, and the episode rides the title line.
        if oneLine { flags = flags.filter { $0.0 == "NEW" || $0.0 == "LIVE" } }
        let badgesVisible = !oneLine && (seLabel != nil || !flags.isEmpty)
        // Same give-way rule as the former cell: phone always offers two
        // description lines; other idioms skip the description when both a
        // sub-title and a badge row render.
        let showDesc = !oneLine && !p.description.isEmpty && (style.isPhone || !(subShown && badgesVisible))
        // Info box in text-image coordinates (the image starts at clip + 8).
        var reserve: CGRect? = nil
        if reserveInfo {
            let boxLeftInCell = m.width - gutter - Self.infoInset - Self.infoSide - 4
            let boxTopInCell = cellHeight - Self.infoInset - Self.infoSide - 2
            let x = boxLeftInCell - (clip + Self.paddingH)
            if x < width { reserve = CGRect(x: max(0, x), y: boxTopInCell - Self.paddingV,
                                            width: width - max(0, x), height: height) }
        }
        let symbol = { (name: String, size: CGFloat, weight: UIImage.SymbolWeight, color: CGColor) -> CGImage? in
            UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
                .withTintColor(UIColor(cgColor: color), renderingMode: .alwaysOriginal)
                .rasterized(scale: self.currentScale)
        }
        return GuideCanvasRenderSpec(
            id: p.id,
            size: CGSize(width: width, height: height), scale: currentScale,
            title: oneLine ? (seLabel.map { "\(p.title)   \($0)" } ?? p.title) : p.title,
            sub: subShown ? p.subTitle : nil,
            desc: showDesc ? p.description : nil, descMaxLines: style.isPhone ? 2 : 0,
            time: oneLine ? "" : m.timeText, seLabel: oneLine ? nil : seLabel, flags: flags,
            replayImage: m.canReplay ? symbol("clock.arrow.circlepath", 9 * gs * ts, .semibold, palette.accent) : nil,
            bellImage: m.hasReminder ? symbol("bell.fill", 9 * gs * ts, .regular, palette.accent) : nil,
            hasRecording: m.hasRecording,
            titleFont: font(12 * gs * ts, .semibold),
            subFont: font(10 * gs * sub, .regular, italic: true),
            descFont: font(10 * gs * sub, .regular),
            timeFont: font(9 * gs * sub, .regular),
            seFont: font(7 * sub, .medium),
            flagFont: font(7 * ts, .bold),
            primary: palette.primary, secondary: palette.secondary, tertiary: palette.tertiary,
            border: palette.border, record: palette.record,
            dotSide: 6 * gs, reserve: reserve, oneLine: oneLine)
    }

    // MARK: Hit testing

    private func cell(atX x: CGFloat) -> Cell? {
        let gx = x + originX
        // The extended airing cell is drawn on top, so it wins the overlap.
        if let live = cells.values.first(where: {
            $0.model.isLive && gx >= $0.model.x && gx < $0.model.x + $0.model.width + liveExtension($0.model)
        }) { return live }
        return cells.values.first { gx >= $0.model.x && gx < $0.model.x + $0.model.width }
    }

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        let pt = g.location(in: self)
        guard let cell = cell(atX: pt.x) else { return }
        let m = cell.model
        if !cell.info.isHidden {
            // 40 pt target around the bottom-right info glyph.
            let cellRight = m.x - originX + m.width + liveExtension(m)
            let target = CGRect(x: cellRight - 40, y: rowHeight - 40, width: 40, height: 40)
            if target.contains(pt) {
                onInfo(m.prog)
                return
            }
        }
        onTap(m.prog)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let cell = cell(atX: location.x) else { return nil }
        let items = menuItems(cell.model.prog)
        debugLog("[MENU] long-press menu: \(items.map(\.title).joined(separator: " | "))")
        // A clear stand-in over the cell anchors the menu there with nothing
        // lifted (same look as SystemMenuAnchor).
        menuGhost?.removeFromSuperview()
        let ghost = UIView(frame: cell.container.frame)
        ghost.backgroundColor = .clear
        ghost.isUserInteractionEnabled = false
        addSubview(ghost)
        menuGhost = ghost
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in
            UIMenu(children: items.map { item in
                UIAction(title: item.title, image: UIImage(systemName: item.systemImage),
                         attributes: (item.destructive ? UIMenuElement.Attributes.destructive : []).union(item.disabled ? .disabled : [])) { _ in item.action() }
            })
        }
    }

    private func clearPreview() -> UITargetedPreview? {
        guard let ghost = menuGhost else { return nil }
        let p = UIPreviewParameters()
        p.backgroundColor = .clear
        p.shadowPath = UIBezierPath()
        return UITargetedPreview(view: ghost, parameters: p)
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        clearPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
        clearPreview()
    }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                willEndFor configuration: UIContextMenuConfiguration,
                                animator: (any UIContextMenuInteractionAnimating)?) {
        let ghost = menuGhost
        menuGhost = nil
        if let animator {
            animator.addCompletion { ghost?.removeFromSuperview() }
        } else {
            ghost?.removeFromSuperview()
        }
    }

    // MARK: Accessibility

    private func rebuildAccessibility() {
        accessibilityElements = cells.values
            .sorted { $0.model.x < $1.model.x }
            .map { cell in
                let e = UIAccessibilityElement(accessibilityContainer: self)
                e.accessibilityLabel = "\(cell.model.prog.title), \(cell.model.timeText)"
                e.accessibilityTraits = .button
                e.accessibilityFrameInContainerSpace = cell.container.frame
                return e
            }
    }
}

/// Immutable inputs for one cell bitmap; built on the main actor, drawn on
/// the render queue.
struct GuideCanvasRenderSpec {
    let id: String
    let size: CGSize
    let scale: CGFloat
    let title: String
    let sub: String?
    let desc: String?
    /// 0 = as many as fit.
    let descMaxLines: Int
    let time: String
    let seLabel: String?
    let flags: [(String, CGColor)]
    let replayImage: CGImage?
    let bellImage: CGImage?
    let hasRecording: Bool
    let titleFont: UIFont
    let subFont: UIFont
    let descFont: UIFont
    let timeFont: UIFont
    let seFont: UIFont
    let flagFont: UIFont
    let primary: CGColor
    let secondary: CGColor
    let tertiary: CGColor
    let border: CGColor
    let record: CGColor
    let dotSide: CGFloat
    /// Info glyph box in image coordinates; lines that reach it stop short.
    let reserve: CGRect?
    /// Broadcast: the title on one vertically centered line, with NEW / LIVE chips at the right.
    var oneLine: Bool = false
}

private struct GuideCanvasSpecBox: @unchecked Sendable { let spec: GuideCanvasRenderSpec }
private struct GuideCanvasImageBox: @unchecked Sendable { let image: CGImage? }

/// Draws one cell's text in a single CoreText pass. Pure: safe off the main
/// thread. Layout matches the former SwiftUI cell: title row (catch-up
/// glyph, title, bell, record dot), sub-title, flexible description, time,
/// then the season/episode and flag pills, 2 pt apart, top-leading.
enum GuideCanvasRenderer {
    nonisolated static func render(_ s: GuideCanvasRenderSpec) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = s.scale
        format.opaque = false
        let image = UIGraphicsImageRenderer(size: s.size, format: format).image { ctx in
            draw(s, in: ctx.cgContext)
        }
        return image.cgImage
    }

    private nonisolated static func attr(_ text: String, _ font: UIFont, _ color: CGColor) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
    }

    private nonisolated static func ellipsis(_ font: UIFont, _ color: CGColor) -> CTLine {
        CTLineCreateWithAttributedString(attr("\u{2026}", font, color))
    }

    /// Width available to a line occupying [top, top + h).
    private nonisolated static func avail(_ s: GuideCanvasRenderSpec, top: CGFloat, h: CGFloat, from x: CGFloat = 0) -> CGFloat {
        if let r = s.reserve, top + h > r.minY { return max(0, r.minX - x) }
        return max(0, s.size.width - x)
    }

    @discardableResult
    private nonisolated static func drawLine(_ str: NSAttributedString, font: UIFont, color: CGColor,
                                             x: CGFloat, top: CGFloat, maxWidth: CGFloat, in c: CGContext) -> CGFloat {
        guard maxWidth > 0 else { return 0 }
        var line = CTLineCreateWithAttributedString(str)
        var w = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        if w > maxWidth {
            line = CTLineCreateTruncatedLine(line, Double(maxWidth), .end, ellipsis(font, color)) ?? line
            w = min(w, maxWidth)
        }
        c.saveGState()
        c.textMatrix = .identity
        c.translateBy(x: x, y: top + font.ascender)
        c.scaleBy(x: 1, y: -1)
        c.textPosition = .zero
        CTLineDraw(line, c)
        c.restoreGState()
        return w
    }

    /// Broadcast: the title (episode after it) centered on one line, replay / bell /
    /// record marks after it, and NEW / LIVE chips right-aligned.
    private nonisolated static func drawOneLine(_ s: GuideCanvasRenderSpec, in c: CGContext) {
        let H = s.size.height
        let titleH = s.titleFont.lineHeight
        let y = (H - titleH) / 2
        let white = UIColor.white.cgColor
        // Chips first, so the title leaves room for them (only on a cell wide enough).
        struct Chip { let line: CTLine; let width: CGFloat; let fill: CGColor }
        var chips: [Chip] = []
        if s.size.width >= 110 {
            for (label, color) in s.flags {
                let line = CTLineCreateWithAttributedString(attr(label, s.flagFont, white))
                chips.append(Chip(line: line, width: CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)) + 10, fill: color))
            }
        }
        let chipsWidth = chips.reduce(0) { $0 + $1.width + 4 }
        var x: CGFloat = 0
        let iconGap: CGFloat = 4
        if let img = s.replayImage {
            let sz = CGSize(width: CGFloat(img.width) / s.scale, height: CGFloat(img.height) / s.scale)
            drawImage(img, CGRect(x: 0, y: y + (titleH - sz.height) / 2, width: sz.width, height: sz.height), c)
            x += sz.width + iconGap
        }
        var trailing: CGFloat = chipsWidth
        let bellSize = s.bellImage.map { CGSize(width: CGFloat($0.width) / s.scale, height: CGFloat($0.height) / s.scale) }
        if let b = bellSize { trailing += iconGap + b.width }
        if s.hasRecording { trailing += iconGap + s.dotSide }
        let titleMax = max(0, avail(s, top: y, h: titleH) - x - trailing)
        x += drawLine(attr(s.title, s.titleFont, s.primary), font: s.titleFont, color: s.primary,
                      x: x, top: y, maxWidth: titleMax, in: c)
        if let img = s.bellImage, let b = bellSize {
            x += iconGap
            drawImage(img, CGRect(x: x, y: y + (titleH - b.height) / 2, width: b.width, height: b.height), c)
            x += b.width
        }
        if s.hasRecording {
            x += iconGap
            c.setFillColor(s.record)
            c.fillEllipse(in: CGRect(x: x, y: y + (titleH - s.dotSide) / 2, width: s.dotSide, height: s.dotSide))
        }
        var right = avail(s, top: y, h: titleH)
        let chipH = s.flagFont.lineHeight + 4
        for chip in chips.reversed() {
            right -= chip.width
            let rect = CGRect(x: right, y: (H - chipH) / 2, width: chip.width, height: chipH)
            c.setFillColor(chip.fill)
            c.addPath(UIBezierPath(roundedRect: rect, cornerRadius: chipH / 2).cgPath)
            c.fillPath()
            c.saveGState()
            c.textMatrix = .identity
            c.translateBy(x: rect.minX + 5, y: rect.minY + (chipH - s.flagFont.lineHeight) / 2 + s.flagFont.ascender)
            c.scaleBy(x: 1, y: -1)
            c.textPosition = .zero
            CTLineDraw(chip.line, c)
            c.restoreGState()
            right -= 4
        }
    }

    private nonisolated static func draw(_ s: GuideCanvasRenderSpec, in c: CGContext) {
        if s.oneLine { drawOneLine(s, in: c); return }
        let spacing: CGFloat = 2
        let H = s.size.height
        let titleH = s.titleFont.lineHeight
        let subH = s.sub != nil ? s.subFont.lineHeight : 0
        let timeH = s.timeFont.lineHeight
        let badgesVisible = s.seLabel != nil || !s.flags.isEmpty
        let badgeH = badgesVisible ? max(s.seFont.lineHeight, s.flagFont.lineHeight) + 1 : 0
        var fixedRows = 2 + (s.sub != nil ? 1 : 0) + (badgesVisible ? 1 : 0)
        let fixed = titleH + subH + timeH + badgeH
        // Description: the flexible row, it gets what the fixed rows leave.
        var descLines = 0
        if s.desc != nil {
            let room = H - fixed - CGFloat(fixedRows) * spacing
            descLines = max(0, Int((room / s.descFont.lineHeight).rounded(.down)))
            if s.descMaxLines > 0 { descLines = min(descLines, s.descMaxLines) }
            if descLines > 0 { fixedRows += 1 }
        }
        var y: CGFloat = 0

        // Title row.
        var x: CGFloat = 0
        let iconGap: CGFloat = 4
        if let img = s.replayImage {
            let sz = CGSize(width: CGFloat(img.width) / s.scale, height: CGFloat(img.height) / s.scale)
            drawImage(img, CGRect(x: 0, y: y + (titleH - sz.height) / 2, width: sz.width, height: sz.height), c)
            x += sz.width + iconGap
        }
        var trailing: CGFloat = 0
        let bellSize = s.bellImage.map { CGSize(width: CGFloat($0.width) / s.scale, height: CGFloat($0.height) / s.scale) }
        if let b = bellSize { trailing += iconGap + b.width }
        if s.hasRecording { trailing += iconGap + s.dotSide }
        let titleMax = max(0, avail(s, top: y, h: titleH) - x - trailing)
        let tw = drawLine(attr(s.title, s.titleFont, s.primary), font: s.titleFont, color: s.primary,
                          x: x, top: y, maxWidth: titleMax, in: c)
        x += tw
        if let img = s.bellImage, let b = bellSize {
            x += iconGap
            drawImage(img, CGRect(x: x, y: y + (titleH - b.height) / 2, width: b.width, height: b.height), c)
            x += b.width
        }
        if s.hasRecording {
            x += iconGap
            c.setFillColor(s.record)
            c.fillEllipse(in: CGRect(x: x, y: y + (titleH - s.dotSide) / 2, width: s.dotSide, height: s.dotSide))
        }
        y += titleH

        if let sub = s.sub {
            y += spacing
            drawLine(attr(sub, s.subFont, s.secondary), font: s.subFont, color: s.secondary,
                     x: 0, top: y, maxWidth: avail(s, top: y, h: subH), in: c)
            y += subH
        }

        if let desc = s.desc, descLines > 0 {
            y += spacing
            y = drawWrapped(attr(desc, s.descFont, s.secondary), s, font: s.descFont, color: s.secondary,
                            top: y, maxLines: descLines, in: c)
        }

        y += spacing
        drawLine(attr(s.time, s.timeFont, s.tertiary), font: s.timeFont, color: s.tertiary,
                 x: 0, top: y, maxWidth: avail(s, top: y, h: timeH), in: c)
        y += timeH

        if badgesVisible {
            y += spacing
            drawBadges(s, top: y, height: badgeH, in: c)
        }
    }

    private nonisolated static func drawImage(_ img: CGImage, _ rect: CGRect, _ c: CGContext) {
        c.saveGState()
        c.translateBy(x: rect.minX, y: rect.maxY)
        c.scaleBy(x: 1, y: -1)
        c.draw(img, in: CGRect(origin: .zero, size: rect.size))
        c.restoreGState()
    }

    /// Wraps line by line so a line that reaches the info box breaks short of
    /// it; the last allowed line ends in an ellipsis when text remains.
    private nonisolated static func drawWrapped(_ str: NSAttributedString, _ s: GuideCanvasRenderSpec,
                                                font: UIFont, color: CGColor, top: CGFloat,
                                                maxLines: Int, in c: CGContext) -> CGFloat {
        let typesetter = CTTypesetterCreateWithAttributedString(str)
        let length = str.length
        let lh = font.lineHeight
        var start = 0
        var y = top
        var lines = 0
        while start < length, lines < maxLines {
            let width = avail(s, top: y, h: lh)
            guard width > 0 else { break }
            var count = CTTypesetterSuggestLineBreak(typesetter, start, Double(width))
            if count <= 0 { count = 1 }
            var line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: count))
            if lines == maxLines - 1, start + count < length {
                let rest = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: length - start))
                line = CTLineCreateTruncatedLine(rest, Double(width), .end, ellipsis(font, color)) ?? line
            }
            c.saveGState()
            c.textMatrix = .identity
            c.translateBy(x: 0, y: y + font.ascender)
            c.scaleBy(x: 1, y: -1)
            c.textPosition = .zero
            CTLineDraw(line, c)
            c.restoreGState()
            y += lh
            start += count
            lines += 1
        }
        return y
    }

    private nonisolated static func drawBadges(_ s: GuideCanvasRenderSpec, top: CGFloat, height: CGFloat, in c: CGContext) {
        var x: CGFloat = 0
        let limit = avail(s, top: top, h: height)
        func pill(_ text: String, font: UIFont, textColor: CGColor, fill: CGColor?, stroke: CGColor?) -> Bool {
            let line = CTLineCreateWithAttributedString(attr(text, font, textColor))
            let tw = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            let w = tw + 6
            guard x + w <= limit else { return false }
            let rect = CGRect(x: x, y: top, width: w, height: height)
            let path = UIBezierPath(roundedRect: rect, cornerRadius: 3).cgPath
            if let fill {
                c.setFillColor(fill)
                c.addPath(path)
                c.fillPath()
            }
            if let stroke {
                c.setStrokeColor(stroke)
                c.setLineWidth(1)
                c.addPath(UIBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 3).cgPath)
                c.strokePath()
            }
            c.saveGState()
            c.textMatrix = .identity
            c.translateBy(x: x + 3, y: top + (height - font.lineHeight) / 2 + font.ascender)
            c.scaleBy(x: 1, y: -1)
            c.textPosition = .zero
            CTLineDraw(line, c)
            c.restoreGState()
            x += w + 4
            return true
        }
        if let se = s.seLabel {
            guard pill(se, font: s.seFont, textColor: s.secondary, fill: nil, stroke: s.border) else { return }
        }
        let white = UIColor.white.cgColor
        for (label, color) in s.flags {
            guard pill(label, font: s.flagFont, textColor: white, fill: color, stroke: nil) else { return }
        }
    }
}
#endif

#if os(iOS)
/// GH #102: attaches the drawer drag to a channel column cell only when the
/// host passes handlers. simultaneousGesture keeps the vertical scroll and the
/// cell tap; the host's dominance latch ignores vertical drags.
private struct ChannelColumnDrawerDrag: ViewModifier {
    let onChanged: ((DragGesture.Value) -> Void)?
    let onEnded: ((DragGesture.Value) -> Void)?

    func body(content: Content) -> some View {
        if let onChanged, let onEnded {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 10, coordinateSpace: .global)
                    .onChanged(onChanged)
                    .onEnded(onEnded)
            )
        } else {
            content
        }
    }
}
#endif

/// GH #102: the channel column drawer drag handler. tvOS has no DragGesture
/// and never passes one, so it gets a placeholder type.
#if os(iOS)
typealias GuideColumnDragHandler = (DragGesture.Value) -> Void
#else
typealias GuideColumnDragHandler = () -> Void
#endif
