//
//  ServerDetailView.swift
//  Aerio
//
//  Extracted verbatim from SettingsView.swift (Settings redesign Phase 1,
//  SettingsUIRedesign.md A4). No behavior change intended in this move.
//

import SwiftUI
import SwiftData

// MARK: - Playlist delete: nothing of it stays reachable (owner 2026-11-12)

/// "If the playlist is deleted then the app should no longer have access to
/// anything within that playlist. Immediately." (Logan). At the moment of the
/// delete: its network traffic is refused and what is in flight cancelled
/// (PlaylistRevocation), its playback stops through the normal stop path,
/// on-device recording sessions stop, its sign-ins and tokens go, and what
/// it put on screen is cleared. Server-side Dispatcharr recordings are never
/// touched: nothing is sent to the server for them.
@MainActor
enum PlaylistLockdown {
    /// Kept recordings, detached from the deleted playlist: shown under every
    /// playlist in the DVR's "Saved on this device" section, played from the
    /// file only.
    nonisolated static let savedOnDeviceServerID = "saved-on-this-device"

    /// The playlist's recordings with a file on this device: local captures,
    /// finished or in progress, and "Save to Device" copies of server ones.
    static func deviceRecordings(_ server: ServerConnection, in ctx: ModelContext) -> [Recording] {
        let sid = server.id.uuidString
        let rows = (try? ctx.fetch(FetchDescriptor<Recording>(predicate: #Predicate { $0.serverID == sid }))) ?? []
        return rows.filter { r in
            guard let path = r.resolvedLocalFilePath, !path.isEmpty,
                  r.status != .failed, r.status != .cancelled, r.status != .scheduled else { return false }
            return FileManager.default.fileExists(atPath: path) || RecordingCoordinator.shared.activeSessions[r.id] != nil
        }
    }

    /// What identifies the playlist's traffic, against the playlists that remain.
    static func fingerprint(_ server: ServerConnection, remaining: [ServerConnection]) -> PlaylistFingerprint {
        let sid = server.id.uuidString
        var f = PlaylistFingerprint(playlistID: sid)
        for k in [server.baseApiKey] + ProfileManager.shared.storedKeys(sid) {
            let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { f.keys.insert(t) }
        }
        switch server.type {
        case .xtreamCodes:
            f.urlSecrets = PlaylistFingerprint.xtreamSecrets(username: server.username, password: server.effectivePassword)
        case .m3uPlaylist:
            f.urlSecrets = [server.baseURL, server.epgURL, server.localURL, server.localEPGURL]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        case .dispatcharrAPI:
            break
        }
        // Its hosts; revocable below keeps only those no remaining playlist
        // uses, so anything sent there was for it.
        if server.type != .m3uPlaylist {
            f.hosts = Set([server.baseURL, server.localURL].filter { !$0.isEmpty }.map(DispatcharrRequestGate.serverKey))
        }
        // A key, host, or URL a remaining playlist still uses is never refused
        // (the same account or server added twice keeps working).
        return f.revocable(keeping: remaining.map(inUse),
                           serverBases: remaining.filter { $0.type == .dispatcharrAPI }.flatMap { [$0.baseURL, $0.localURL] })
    }

    /// What a remaining playlist sends: its key and its profiles' keys, its
    /// Xtream Codes credentials, every URL it requests, and every host it reaches.
    private static func inUse(_ server: ServerConnection) -> PlaylistFingerprint {
        let sid = server.id.uuidString
        var f = PlaylistFingerprint(playlistID: sid)
        for k in [server.baseApiKey] + ProfileManager.shared.storedKeys(sid) {
            let t = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { f.keys.insert(t) }
        }
        let urls = [server.baseURL, server.epgURL, server.localURL, server.localEPGURL]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        f.urlSecrets = (server.type == .xtreamCodes
            ? PlaylistFingerprint.xtreamSecrets(username: server.username, password: server.effectivePassword) : []) + urls
        f.hosts = Set(urls.map(DispatcharrRequestGate.serverKey))
        return f
    }

    /// The same for a playlist in use again (added, set up, restored), to lift
    /// what a delete revoked.
    static func liftFingerprint(id: String?, baseURL: String, localURL: String = "", apiKey: String = "",
                                username: String = "", password: String = "") -> PlaylistFingerprint {
        var f = PlaylistFingerprint(playlistID: id ?? UUID().uuidString)
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty { f.keys = [k] }
        f.hosts = Set([baseURL, localURL].filter { !$0.isEmpty }.map(DispatcharrRequestGate.serverKey))
        f.urlSecrets = PlaylistFingerprint.xtreamSecrets(username: username, password: password)
            + [baseURL].filter { !$0.isEmpty }
        return f
    }

    /// Stop everything playing from the playlist, through the normal stop
    /// paths (Now Playing, the dock cards, and the remote-session card clear
    /// with them). Playback from other playlists keeps going.
    static func stopPlayback(deletedID: String, onScreen: Bool, name: String) {
        var stopped: [String] = []
        let store = MultiviewStore.shared
        let gate = PlaylistRevocation.shared
        let mine = store.tiles.filter { t in
            let key = DispatcharrRequestGate.requestApiKey(
                xApiKey: t.headers.first { $0.key.caseInsensitiveCompare("X-API-Key") == .orderedSame }?.value,
                authorization: t.headers.first { $0.key.caseInsensitiveCompare("Authorization") == .orderedSame }?.value)
            return PlaylistDeletePlan.stopsTile(isLive: t.kind == .live || t.kind == .catchup,
                                                deletedIsOnScreen: onScreen, tileServerID: t.vodServerID,
                                                deletedID: deletedID,
                                                refusedByFingerprint: gate.isRevoked(url: t.streamURL.absoluteString, apiKey: key))
        }
        if !mine.isEmpty {
            if mine.count == store.tiles.count {
                PlayerSession.shared.stop()
                stopped.append("player (\(mine.count) tile\(mine.count == 1 ? "" : "s"))")
            } else {
                for t in mine { store.remove(id: t.id) }
                stopped.append("\(mine.count) Multiview tile(s); other playlists keep playing")
            }
        }
        if onScreen, RadioModeSession.shared.isActive {
            RadioModeSession.shared.stop(reason: "playlist deleted")
            stopped.append("Radio Mode")
        }
        LivePrewarm.shared.cancel(reason: "playlist deleted")
        #if os(iOS)
        if onScreen, AerioCastController.shared.isCasting {
            AerioCastController.shared.stopPlaybackKeepingSession()
            stopped.append("Cast")
        }
        #endif
        debugLog("[PLAYLIST] delete: stopped \(stopped.isEmpty ? "nothing (nothing played from it)" : stopped.joined(separator: ", ")) for \(name)")
    }

    /// On-device recordings: in-progress sessions stop and keep what they
    /// captured; then every one is kept (detached, played from its file only)
    /// or removed with its file, as the user chose.
    static func settleDeviceRecordings(_ rows: [Recording], keep: Bool, deletedHosts: Set<String>,
                                       modelContext: ModelContext, name: String) {
        guard !rows.isEmpty else { return }
        let coordinator = RecordingCoordinator.shared
        let active = rows.filter { coordinator.activeSessions[$0.id] != nil }
        if keep {
            for r in rows { detach(r, deletedHosts: deletedHosts) }
            try? modelContext.save()
            debugLog("[PLAYLIST] delete: kept \(rows.count) recording(s) saved on this device from \(name) (detached)")
        }
        Task { @MainActor in
            for r in active { await coordinator.stopLocalRecording(r, modelContext: modelContext) }
            if !active.isEmpty { debugLog("[PLAYLIST] delete: stopped \(active.count) on-device recording session(s) for \(name)") }
            guard !keep else { return }
            for r in rows { coordinator.deleteLocalRecording(r, modelContext: modelContext) }
            debugLog("[PLAYLIST] delete: removed \(rows.count) recording(s) saved on this device from \(name)")
        }
    }

    /// A kept recording no longer belongs to any playlist: a local file, its
    /// server link and the deleted server's art dropped.
    private static func detach(_ r: Recording, deletedHosts: Set<String>) {
        r.serverID = savedOnDeviceServerID
        r.destinationRaw = RecordingDestination.local.rawValue
        r.remoteRecordingID = nil
        r.dispatcharrFileURL = nil
        func onDeletedServer(_ url: String?) -> Bool {
            guard let url, !url.isEmpty else { return false }
            return deletedHosts.contains(DispatcharrRequestGate.serverKey(url))
        }
        if onDeletedServer(r.posterURL) { r.posterURL = nil }
        if onDeletedServer(r.backdropURL) { r.backdropURL = nil }
        if r.status == .scheduled || r.status == .recording { r.status = .stopped }
    }
}

@MainActor
func performServerCascadeDelete(_ server: ServerConnection,
                                servers: [ServerConnection],
                                modelContext: ModelContext,
                                keepDeviceRecordings: Bool = true) {
    let sid = server.id.uuidString
    let deletedID = server.id
    let name = server.name
    // First, before anything else can send for it: refuse the playlist's
    // traffic and cancel what is in flight (PlaylistRevocation).
    let remaining = servers.filter { !$0.isGone && $0.id != deletedID }
    let fp = PlaylistLockdown.fingerprint(server, remaining: remaining)
    let cancelled = PlaylistRevocation.shared.revoke(fp)
    debugLog("[PLAYLIST] delete: \(name): no request for it from here on (cancelled \(cancelled) in flight)")
    // Its held-key re-checks, rejected-login parks, tokens, and catch-up credentials.
    let gate = DispatcharrRequestGate.shared
    gate.clearPlaylist(sid)
    for k in fp.keys { gate.clearKey(k) }
    DispatcharrLoginGate.shared.clearRejected(serverID: deletedID)
    DispatcharrTokenStore.shared.clear(serverID: deletedID)
    CatchupSupport.invalidateCredentials(serverID: deletedID)
    // Playback from it, through the normal stop path.
    let onScreen = server.isActive || ChannelStore.shared.channelServerID == deletedID
    PlaylistLockdown.stopPlayback(deletedID: sid, onScreen: onScreen, name: name)
    // Recordings saved on this device: stopped, then kept (detached) or removed.
    PlaylistLockdown.settleDeviceRecordings(PlaylistLockdown.deviceRecordings(server, in: modelContext),
                                            keep: keepDeviceRecordings,
                                            deletedHosts: Set([server.baseURL, server.localURL].filter { !$0.isEmpty }
                                                .map(DispatcharrRequestGate.serverKey)),
                                            modelContext: modelContext, name: name)
    // Reminders stay (here, iCloud, Dispatcharr Sync); those for channels no
    // remaining playlist has are hidden on this device and never notify.
    let shownNames = onScreen && ChannelStore.shared.channelServerID == deletedID
        ? Set(ChannelStore.shared.channels.map(\.name)) : []
    ReminderManager.shared.playlistDeleted(sid, displayedNames: shownNames)
    if onScreen {
        // What it put on screen: open searches close, and the guide's programs go
        // (the channel list clears with ChannelStore.cancelWork below).
        SearchDismissCenter.dismissAll(reason: "playlist deleted")
        if GuideStore.shared.displayedServerID == sid { GuideStore.shared.invalidateCache() }
    }
    #if os(tvOS)
    // Top Shelf: its channels and its Continue Watching rows go at once.
    if onScreen { TopShelfDataManager.syncTopChannels(channels: []) }
    if let rows = try? modelContext.fetch(FetchDescriptor<WatchProgress>()) {
        TopShelfDataManager.syncContinueWatching(rows.filter { $0.serverID != sid && !$0.isDeleted }, servers: remaining)
    }
    #endif
    // TestFlight 1.8.41 crash: the channel-server task was inside
    // seedEPGCache holding this model when it was deleted. Cancel every
    // long task that holds it first; they re-check `isGone` after each
    // suspension.
    ChannelStore.shared.cancelWork(forDeletedServerID: deletedID, name: name)
    // 2026-10-14 crash: the launch permissions pass was sleeping between
    // retries and resumed into `server.type` on the deleted model.
    DispatcharrCapabilityProbe.cancelWork(forDeletedServerID: deletedID, name: name)
    GuideStore.shared.cancelBackgroundGridSweep(reason: "playlist \(name) deleted")
    VODStore.shared.clear()
    debugLog("[PLAYLIST] delete: cancelled VOD loads and sweeps for \(name)")
    server.deleteCredentialsFromKeychain()
    // Display-only account facts for the permissions section.
    DispatcharrAccountFactsStore.clear(deletedID)
    // The default profile's recorded account and any profile sign-in hold (ProfileHostHold).
    ProfileManager.shared.playlistDeleted(sid)
    // Rebuildable on-disk caches are keyed per server and are kept across
    // playlist switches so switching back is instant (Logan 2026-09-16).
    // DELETING the playlist is the one moment they are removed.
    let vodIdentity = VODLibraryCache.identity(for: server)
    VODLibraryCache.clear(kinds: [.movie, .series], identity: vodIdentity)
    VODSweepProgress.clear(identity: VODSweepProgress.identity(for: server))
    // The paged VOD catalog (GH #109) is keyed per server and survives a
    // playlist switch; deleting the playlist is what removes its rows.
    // Values captured now: the Task body runs after the model is deleted.
    let deletedRef = VODStore.DeletedCatalogRef(server)
    Task { await VODStore.shared.deleteCatalog(deletedRef) }
    EPGGridCoverage.clear(identity: EPGGridCoverage.identity(serverID: sid, server: server))
    // The server row goes first, on the main context, so nothing in the UI
    // can resolve it any more. The per-server rows below are keyed only by
    // the id STRING, so they are purged afterwards off the main thread.
    modelContext.delete(server)
    try? modelContext.save()
    // The active playlist was deleted and others remain: the first in the
    // Settings list becomes active at once (pushed to iCloud just below).
    ActivePlaylistHeal.ensure(remaining, modelContext: modelContext, reason: "delete")
    // Issue #25: wipe in-memory VOD so On Demand stops
    // showing the removed server's movies / series. Live
    // already clears (ChannelStore.refresh re-runs on the
    // server-list change), but VODStore's no-active-server
    // path returns without clearing, so stale, unplayable
    // entries lingered. The orchestrator re-fires on the
    // allServers change and repopulates VOD for whatever
    // server remains active (if any).
    VODStore.shared.clear()
    // Push updated list to iCloud (server removed)
    // `server` is deleted now: compare against the id captured up front and
    // skip any row that is gone, never read the deleted model.
    SyncManager.shared.pushServers(servers.filter { !$0.isGone && $0.id != deletedID })

    // Orphan-row purge, OFF the main thread (2026-10-14: deleting 19,513
    // EPGProgram rows on the main context blocked the UI for 996 ms inside
    // the Delete button's animation completion). Same background-context
    // pattern as `GuideStore.purgePrograms`.
    //
    // - EPGProgram: rows scoped to this server, so a later server of a
    //   different type with different channel ids never reuses them (an
    //   Xtream playlist deleted and re-added via Dispatcharr API otherwise
    //   left stale XC EPG rows that loadFromCache returned).
    // - WatchProgress: resume positions for this server. The predicate
    //   matches only rows whose Optional serverID is exactly `sid`, so
    //   legacy nil-serverID rows stay untouched.
    // - Recording: server-side Dispatcharr recordings only
    //   (`localFilePath == nil`); their playback URLs point at the deleted
    //   server. Local recordings are kept on purpose: the user may want the
    //   `.ts` files in `Documents/Recordings/` after the server is gone.
    let container = modelContext.container
    Task { @MainActor in
        await Task.detached(priority: .utility) {
            purgeOrphanRows(forDeletedServerID: sid, container: container)
        }.value
        // Push the post-cascade WatchProgress set to iCloud (immediate, not
        // debounced) so the deletion replicates to other devices before they
        // next pull; otherwise another device would re-introduce the
        // orphaned rows on its next merge pass via the KVS payload. Filtered
        // by id in case the main context has not merged the purge yet.
        if let remaining = try? modelContext.fetch(FetchDescriptor<WatchProgress>()) {
            let kept = remaining.filter { !$0.isDeleted && $0.serverID != sid }
            SyncManager.shared.pushWatchProgress(kept, immediate: true)
        }
    }
}

/// One server account is one playlist (playlist-identity-spec.md, Logan
/// 2026-11-10). The losing row's data moves to the winner first: watch
/// progress, My List, server-side recordings, hidden titles, recents,
/// profiles, account facts, the active flag, the catch-up offset, the DVR
/// destination, and a working sign-in the winner lacks. Then the loser goes
/// through the normal delete cleanup; that removes only its own keychain
/// items (keyed by its id), never the winner's. Rebuildable caches (guide,
/// VOD catalog) are not moved: the winner fetches its own.
/// `winnerPendingApiKey`: a key the merge adopted for the winner and has not
/// written to the keychain yet.
@MainActor
func performPlaylistMerge(loser: ServerConnection, into winner: ServerConnection,
                          servers: [ServerConnection], modelContext: ModelContext,
                          winnerPendingApiKey: String = "") {
    let lid = loser.id.uuidString, wid = winner.id.uuidString
    let ud = UserDefaults.standard
    let gate = DispatcharrRequestGate.shared
    let lKey = loser.baseApiKey
    let wKey = winner.baseApiKey.isEmpty ? winnerPendingApiKey : winner.baseApiKey
    func offset(_ s: ServerConnection) -> Int? { ud.object(forKey: CatchupSupport.timeOffsetKey(serverID: s.id)) as? Int }
    let plan = PlaylistMergePlan.plan(
        loser: .init(active: loser.isActive, apiKey: lKey, apiKeyRejected: !lKey.isEmpty && gate.isKeyRejected(lKey),
                     password: loser.effectivePassword, catchupOffset: offset(loser),
                     recordingDestination: loser.defaultRecordingDestinationRaw,
                     apiKeyChangedAt: SyncManager.credentialChangedAt(.apiKey, loser.id)),
        winner: .init(active: winner.isActive, apiKey: wKey, apiKeyRejected: !wKey.isEmpty && gate.isKeyRejected(wKey),
                      password: winner.effectivePassword, catchupOffset: offset(winner),
                      recordingDestination: winner.defaultRecordingDestinationRaw,
                      apiKeyChangedAt: SyncManager.credentialChangedAt(.apiKey, winner.id)),
        defaultDestination: RecordingDestination.dispatcharrServer.rawValue)

    // Watch progress and My List: rows only the loser has move; a shared row keeps the newer copy.
    var movedProgress = 0, movedList = 0, movedRecordings = 0
    if let rows = try? modelContext.fetch(FetchDescriptor<WatchProgress>()) {
        let l = rows.filter { $0.serverID == lid && !$0.isDeleted }
        let w = Dictionary(rows.filter { $0.serverID == wid && !$0.isDeleted }.map { ($0.vodID, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        let r = PlaylistMergePlan.rows(loser: Dictionary(l.map { ($0.vodID, $0.updatedAt.timeIntervalSince1970) }, uniquingKeysWith: max),
                                       winner: w.mapValues { $0.updatedAt.timeIntervalSince1970 })
        for row in l {
            if r.move.contains(row.vodID) { row.serverID = wid; movedProgress += 1 }
            else if r.loserNewer.contains(row.vodID), let target = w[row.vodID] {
                target.positionMs = row.positionMs; target.durationMs = row.durationMs; target.isFinished = row.isFinished
                target.updatedAt = row.updatedAt; target.title = row.title; target.posterURL = row.posterURL
                target.streamURL = row.streamURL; target.seriesID = row.seriesID
                modelContext.delete(row); movedProgress += 1
            } else { modelContext.delete(row) }
        }
    }
    if let rows = try? modelContext.fetch(FetchDescriptor<WatchlistEntry>()) {
        let have = Set(rows.filter { $0.serverID == wid }.map(\.vodID))
        for row in rows where row.serverID == lid {
            if have.contains(row.vodID) { modelContext.delete(row) } else { row.serverID = wid; movedList += 1 }
        }
    }
    if let rows = try? modelContext.fetch(FetchDescriptor<Recording>()) {
        for row in rows where row.serverID == lid && row.localFilePath == nil { row.serverID = wid; movedRecordings += 1 }
    }
    let movedHidden = HiddenVODStore.shared.moveServer(from: lid, to: wid)
    RecentChannelsStore.moveList(from: lid, to: wid)
    ProfileManager.shared.movePlaylistProfiles(from: lid, to: wid,
                                               loserRoute: (base: loser.baseURL, local: loser.localURL),
                                               winnerRoute: (base: winner.baseURL, local: winner.localURL))
    if DispatcharrAccountFactsStore.load(winner.id).username.isEmpty {
        let facts = DispatcharrAccountFactsStore.load(loser.id)
        if !facts.username.isEmpty { DispatcharrAccountFactsStore.save(facts, for: winner.id) }
    }
    if plan.copyCatchupOffset, let o = offset(loser) { ud.set(o, forKey: CatchupSupport.timeOffsetKey(serverID: winner.id)) }
    if plan.copyRecordingDestination { winner.defaultRecordingDestinationRaw = loser.defaultRecordingDestinationRaw }
    if plan.makeWinnerActive {
        for s in servers where s.id != winner.id { s.isActive = false }
        winner.isActive = true
    }
    if plan.copyApiKey || plan.copyPassword {
        if plan.copyApiKey { winner.apiKey = lKey }
        if plan.copyPassword { winner.password = loser.effectivePassword }
        SyncManager.shared.saveCredentialsSynced(for: winner)
    }
    DispatcharrTokenStore.shared.clear(serverID: loser.id)
    try? modelContext.save()
    SyncManager.shared.notePlaylistMergedAway(lid, into: wid)
    debugLog("[SYNC] playlists merged into one (\(lid.prefix(8)) into \(wid.prefix(8))): progress=\(movedProgress) "
             + "myList=\(movedList) recordings=\(movedRecordings) hidden=\(movedHidden) active=\(plan.makeWinnerActive) "
             + "key=\(plan.copyApiKey) password=\(plan.copyPassword)")
    // The normal delete cleanup (the loser's own keychain items, caches, guide rows).
    performServerCascadeDelete(loser, servers: servers, modelContext: modelContext)
}

/// Background half of `performServerCascadeDelete`. Plain values only: the
/// server row is already deleted, and this runs on its own ModelContext.
nonisolated private func purgeOrphanRows(forDeletedServerID sid: String,
                                         container: ModelContainer) {
    let started = Date()
    let ctx = ModelContext(container)
    ctx.autosaveEnabled = false

    let epgPredicate = #Predicate<EPGProgram> { $0.serverID == sid }
    let epgCount = (try? ctx.fetchCount(FetchDescriptor<EPGProgram>(predicate: epgPredicate))) ?? 0
    if epgCount > 0 { try? ctx.delete(model: EPGProgram.self, where: epgPredicate) }
    debugLog("🗑️ Deleted \(epgCount) orphaned EPGProgram rows for server \(sid) (background)")

    let wpPredicate = #Predicate<WatchProgress> { $0.serverID == sid }
    let wpCount = (try? ctx.fetchCount(FetchDescriptor<WatchProgress>(predicate: wpPredicate))) ?? 0
    if wpCount > 0 { try? ctx.delete(model: WatchProgress.self, where: wpPredicate) }
    debugLog("🗑️ Deleted \(wpCount) orphaned WatchProgress rows for server \(sid) (background)")

    let recPredicate = #Predicate<Recording> { $0.serverID == sid && $0.localFilePath == nil }
    let recCount = (try? ctx.fetchCount(FetchDescriptor<Recording>(predicate: recPredicate))) ?? 0
    if recCount > 0 { try? ctx.delete(model: Recording.self, where: recPredicate) }
    debugLog("🗑️ Deleted \(recCount) orphaned server-side Recording rows for server \(sid) (background)")

    try? ctx.save()
    let ms = Int(Date().timeIntervalSince(started) * 1000)
    debugLog("[PLAYLIST] delete: orphan-row purge off main finished in \(ms) ms for server \(sid) "
             + "(main=\(Thread.isMainThread))")
}

/// One active playlist (owner 2026-11-12): when playlists exist and none is
/// active (the active one was deleted, an iCloud merge brought a state with
/// none, or a launch found none), the first one in the Settings list becomes
/// active (ActivePlaylistRule). Logged. Before this, Settings showed no active
/// circle while Live TV fell back to the first row, and every feature that
/// reads the active playlist (Set up another device among them) was off.
@MainActor
enum ActivePlaylistHeal {
    @discardableResult
    static func ensure(_ servers: [ServerConnection], modelContext: ModelContext, reason: String) -> ServerConnection? {
        let live = servers.filter { !$0.isGone }
        let entries = live.map {
            ActivePlaylistRule.Entry(id: $0.id.uuidString, name: $0.name, createdAt: $0.createdAt, isActive: $0.isActive)
        }
        guard let pick = ActivePlaylistRule.heal(entries),
              let server = live.first(where: { $0.id.uuidString == pick }) else { return nil }
        server.isActive = true
        try? modelContext.save()
        debugLog("[PLAYLIST] self-heal (\(reason)): no playlist was active; \(server.name) is active now (first in the Settings list)")
        return server
    }
}

/// Activate a playlist: stop whatever the old source is still playing
/// (GH #22 parity), flip the isActive flags, persist, and push to iCloud.
/// Shared by the root list activation and the Playlist Detail "Set Active"
/// row (Rev 2 canon amendment 1) so both paths stay in lockstep.
@MainActor
func performSetActiveServer(_ server: ServerConnection,
                            servers: [ServerConnection],
                            modelContext: ModelContext) {
    PlayerSession.shared.stop()
    for s in servers { s.isActive = false }
    server.isActive = true
    try? modelContext.save()
    SyncManager.shared.pushServers(servers)
}

struct ServerDetailView: View {
    let server: ServerConnection
    /// See SettingsView for the rationale, observing ThemeManager
    /// makes every accent-tinted row in this detail page reactive to
    /// theme changes (icons, status pills, action buttons).
    @ObservedObject private var theme = ThemeManager.shared
    @Query private var servers: [ServerConnection]
    /// Used by the per-playlist "Refresh EPG Data" action so the
    /// detached delete can grab a `ModelContainer` from this context.
    @Environment(\.modelContext) private var modelContext
    @State private var isTestingConnection = false
    @State private var connectionResult: String? = nil
    @State private var connectionSuccess = false
    /// While a 429 counts down: "The server is busy. Trying again in N seconds."
    @State private var connectionWaiting: String? = nil
    /// Per-playlist EPG-purge UX. v1.6.8: replaces the global
    /// "Refresh EPG Data" action that used to live on
    /// `AppearanceSettingsView`. Each playlist now owns its own
    /// EPG-purge action so users with multiple servers can fix one
    /// playlist's corrupted cache without nuking the others.
    @State private var showPurgeConfirmation = false
    @State private var isPurgingEPG = false
    /// "Refresh Everything" (nuclear) UX. Unlike "Refresh EPG Data"
    /// (which only purges this playlist's EPGProgram rows), this clears
    /// EVERY cache: all guide data + the in-memory per-channel EPG actor
    /// cache + all On Demand state, then reloads channels (so newly-added
    /// channels appear), the guide, and On Demand from scratch. Added
    /// after a user hit a stuck-guide state that survived "Refresh EPG
    /// Data", clearing cache, and force-quitting repeatedly.
    @State private var showRefreshAllConfirmation = false
    @State private var isRefreshingAll = false
    /// Cross-platform LAN-probe observer. `TVLANProbe` is the
    /// (legacy-named) cross-platform reachability checker, see
    /// `AerioApp.swift` for the rationale. Observing the singleton
    /// lets ServerDetailView surface the last probe result on every
    /// platform so users can see WHY the app thinks it's on LAN, plus
    /// drive the "Refresh LAN Detection" button. The probe is the sole
    /// LAN signal, there is no SSID / location dependence.
    @ObservedObject private var tvLANProbe = TVLANProbe.shared
    @State private var lanRefreshAcked = false
    /// Unified playlist page (2026-07): edit is a top-right toolbar
    /// button on iOS and the first Actions row on tvOS (a corner
    /// button is off the D-pad path). Delete lives in Danger Zone.
    @State private var editingServer: ServerConnection? = nil
    @State private var showDeleteConfirm = false
    /// Recordings saved on this device from this playlist (the prompt's variant).
    @State private var deleteDeviceCount = 0

    private func deleteThis(keepRecordings: Bool) {
        performServerCascadeDelete(server, servers: Array(servers), modelContext: modelContext,
                                   keepDeviceRecordings: keepRecordings)
        dismiss()
    }
    #if os(iOS)
    /// Set up a TV with this playlist (docs/DeviceSetupHandoff.md).
    @State private var showSetUpTv = false
    #endif
    @State private var isRefreshingPlaylist = false
    /// Profiles section (Dispatcharr playlists): one presentation for every profile prompt.
    @StateObject private var profilesFlow = ProfilesFlowModel()
    /// "Refresh Permissions" row: an unthrottled capability probe.
    @State private var isRefreshingPermissions = false
    @State private var playlistRefreshDone = false
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @Environment(\.editPlaylist) private var editPlaylist
    #endif

    private var hasLANConfigured: Bool {
        // LAN means "we have a localURL we can probe" on every
        // platform. The TVLANProbe reachability check is the only
        // signal that decides LAN vs WAN.
        return server.type != .m3uPlaylist && !server.localURL.isEmpty
    }

    private var isOnLAN: Bool {
        hasLANConfigured && server.effectiveBaseURL != server.normalizedBaseURL
    }

    var body: some View {
        // The held `server` model can be deleted out from under this pushed
        // detail view by an iCloud sync merge (SyncManager / AerioApp
        // delete+recreate local ServerConnection rows on a remote merge). SwiftUI
        // then re-renders this view and reading ANY @Persisted property
        // (server.type, server.localURL, ...) traps in SwiftData with
        // `_KKMDBackingData.getValue` assertion (TestFlight crash, 1.7.12). Guard
        // on the detached model (modelContext goes nil after delete) BEFORE any
        // persisted read, render an inert background, and pop.
        Group {
            if server.modelContext == nil {
                Color.appBackground.ignoresSafeArea()
            } else {
                detailContent
            }
        }
        .onChange(of: server.modelContext == nil) { _, deleted in
            if deleted { dismiss() }
        }
    }

    private var detailContent: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            #if os(tvOS)
            tvBody
            #else
            iosList
            #endif
        }
        .navigationTitle(server.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #else
        // tvOS: hide the navigation bar, exactly as every other pushed
        // Settings page does. This page was the one that set a
        // navigationTitle without hiding the bar, so tvOS drew the
        // playlist name as a large system title UNDER the list, which
        // showed through the first Connection Details row as a faint
        // oversized "Test" behind "Type". The title stays set for
        // VoiceOver and for the back affordance; it is just not drawn
        // a second time.
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .toolbarBackground(Color.appBackground, for: .navigationBar)
        #if os(iOS)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Edit") {
                    if let editPlaylist {
                        debugLog("[Settings] Edit playlist tapped: \(server.name) via root serverToEdit")
                        editPlaylist(server)
                    } else {
                        debugLog("[Settings] Edit playlist tapped: \(server.name) via local sheet")
                        editingServer = server
                    }
                }
                    .foregroundColor(.accentPrimary)
            }
        }
        .sheet(item: $editingServer) { EditServerSheet(server: $0) }
        .profilesFlowPresentation(server.type == .dispatcharrAPI ? server.id.uuidString : nil, model: profilesFlow)
        .sheet(isPresented: $showSetUpTv) {
            SetUpTvView(server: server) { showSetUpTv = false }
        }
        #endif
        // Opening the ACTIVE playlist re-reads its permissions, throttled
        // to once a minute like a return to foreground, so the User
        // Permissions block is never minutes stale. The section reads the
        // SwiftData row, so the probe's writes re-render it directly.
        // Android parity: PlaylistDetailScreen, trigger "playlist detail".
        .task(id: server.isActive) {
            guard !server.isGone, server.isActive, server.type == .dispatcharrAPI else { return }
            await DispatcharrCapabilityProbe.refresh(server, reason: "playlist detail",
                                                     minInterval: 60)
        }
        .alert(deleteDeviceCount > 0 ? PlaylistDeleteCopy.title(server.name) : "Delete Playlist?",
               isPresented: $showDeleteConfirm) {
            if deleteDeviceCount > 0 {
                // Recordings saved on this device came from it (owner 2026-11-12).
                Button(PlaylistDeleteCopy.keepRecordings) { deleteThis(keepRecordings: true) }
                Button(PlaylistDeleteCopy.deleteRecordings, role: .destructive) { deleteThis(keepRecordings: false) }
                Button(PlaylistDeleteCopy.cancel, role: .cancel) {}
            } else {
                Button("Delete", role: .destructive) { deleteThis(keepRecordings: true) }
                Button("Cancel", role: .cancel) {}
            }
        } message: {
            Text(deleteDeviceCount > 0 ? PlaylistDeleteCopy.body(recordings: deleteDeviceCount)
                 : "This will remove \"\(server.name)\" from the app. Your server data will not be affected.")
        }
        // Per-playlist EPG-purge confirmation. The action handler:
        //   1. Always calls `GuideStore.shared.purgePrograms(for:…)`
        //      to delete this playlist's EPGProgram rows on a
        //      background context.
        //   2. Only triggers `ChannelStore.shared.forceRefresh(...)`
        //      when this playlist is the active one: refreshing a
        //      non-active server would either no-op (forceRefresh
        //      bails on non-active first(where:isActive)) or, worse,
        //      hijack the user's currently-loaded data with a
        //      different server's payload. For non-active purges we
        //      just clear the cache and let the next activation
        //      refetch normally.
        .alert("Refresh EPG Data?", isPresented: $showPurgeConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Refresh", role: .destructive) {
                // Plain values captured up front; the model is re-checked
                // after every await (2026-10-14 delete crash audit).
                guard !server.isGone else { return }
                let sid = server.id.uuidString
                let wasActive = server.isActive
                Task {
                    isPurgingEPG = true
                    await GuideStore.shared.purgePrograms(
                        for: sid,
                        isActiveServer: wasActive,
                        modelContext: modelContext
                    )
                    // Also drop the in-memory per-channel "upcoming" actor
                    // cache. Without this, purging the SwiftData rows still
                    // left stale guide data sitting in EPGCache, so a wedged
                    // guide could survive "Refresh EPG Data". (This is a
                    // 30-minute in-memory cache that repopulates lazily, so
                    // clearing it for all servers is harmless.)
                    await EPGCache.shared.invalidateAll()
                    if !server.isGone, server.isActive {
                        // Refresh EPG Data must refetch the grid too: with the
                        // chunk coverage still valid the walk fetched 0 of 61
                        // chunks after a purge (atv log 2026-10-02 16:21:03).
                        GuideStore.shared.invalidateGridCoverage()
                        await ChannelStore.shared.forceRefresh(servers: Array(servers), modelContext: modelContext)
                    }
                    isPurgingEPG = false
                }
            }
        } message: {
            Text(server.isActive
                 ? "All cached guide data for \"\(server.name)\" will be cleared and reloaded from the server. This may take a few minutes on large playlists."
                 : "All cached guide data for \"\(server.name)\" will be cleared. The next time you make this playlist active, fresh guide data will load automatically.")
        }
        // Refresh Everything: nuke every cache, then reload. Strictly more
        // thorough than "Refresh EPG Data" so a wedged guide / missing
        // channels can't survive it.
        .alert("Refresh Everything?", isPresented: $showRefreshAllConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Refresh", role: .destructive) {
                Task {
                    isRefreshingAll = true
                    // 1. Purge ALL guide data: every EPGProgram row in
                    //    SwiftData plus GuideStore's in-memory state and
                    //    load-idempotency flags (via invalidateCache).
                    await GuideStore.shared.purgeAllPrograms(modelContext: modelContext)
                    guard !server.isGone else { isRefreshingAll = false; return }
                    // 2. Clear the per-channel "upcoming" actor cache.
                    //    "Refresh EPG Data" leaves this in place, which is
                    //    how stale guide data can survive that action.
                    await EPGCache.shared.invalidateAll()
                    guard !server.isGone else { isRefreshingAll = false; return }
                    // 3. Drop all On Demand state, INCLUDING this server's
                    //    stored catalog: its rows, sweep state and lanes, the
                    //    legacy snapshot and the sweep position files. Only
                    //    this server's; another playlist's catalog is what
                    //    makes switching back instant and is never touched.
                    VODStore.shared.clear()
                    let name = server.name
                    await VODStore.shared.deleteCatalog(for: server)
                    debugLog("[VOD-CAT] refresh everything: catalog cleared for server=\(name), full sweep starting")
                    guard !server.isGone else { isRefreshingAll = false; return }
                    // 4. Reload from scratch for the active playlist:
                    //    channels are re-fetched (newly-added channels
                    //    appear), the guide is rebuilt and re-cached, and
                    //    On Demand repopulates. Non-active playlists just
                    //    keep the cleared state and reload on activation.
                    if server.isActive {
                        await ChannelStore.shared.forceRefresh(servers: Array(servers), modelContext: modelContext)
                        VODStore.shared.refresh(servers: Array(servers))
                    }
                    isRefreshingAll = false
                }
            }
        } message: {
            Text(server.isActive
                 ? "Clears all cached channels, guide data, and On Demand, then reloads \"\(server.name)\" from scratch. Use this if channels or guide data are missing or stale. May take a few minutes on large playlists."
                 : "Clears all cached channels, guide data, and On Demand. \"\(server.name)\" reloads automatically the next time you make it active.")
        }
    }

    #if !os(tvOS)
    /// iOS / iPadOS body, unchanged: details first, then the actions.
    private var iosList: some View {
            List {
                // tvOS scroll fix (Logan 2026-09-19, "cannot scroll AT ALL"
                // on the playlist page). tvOS scrolls by MOVING FOCUS, and
                // a SwiftUI List realizes its cells lazily. Connection
                // Details plus the new Dispatcharr User Permissions block
                // are ~14 read-only, deliberately NON-focusable rows, which
                // is more than one 1080p screen: on push there was no
                // focusable cell realized anywhere on screen, the focus
                // engine had nothing to land on, and every D-pad press did
                // nothing. Putting Actions first puts a real focus stop on
                // the first screen; the read-only reference blocks follow
                // and are reached by scrolling past the actions. iOS and
                // iPadOS keep the details-first order they shipped with.
                #if !os(tvOS)
                readOnlyInfoSections
                #endif

                Section {
                    // Rev 2 canon amendment 1: activation lives on the
                    // Playlist Detail page on EVERY form factor. The rail
                    // and sidebar models make focus/selection show the
                    // detail, so OK-to-activate cannot survive on TV roots;
                    // this row replaces it one focus-move away. Disabled
                    // with a checkmark when already active, mirroring the
                    // old tvOS root action.
                    Button {
                        performSetActiveServer(server, servers: Array(servers), modelContext: modelContext)
                    } label: {
                        HStack {
                            Image(systemName: server.isActive ? "checkmark.circle.fill" : "power.circle")
                                .foregroundColor(server.isActive ? .statusOnline : .accentPrimary)
                            Text(server.isActive ? "Active Playlist" : "Set Active")
                                .foregroundColor(server.isActive ? .statusOnline : .accentPrimary)
                        }
                    }
                    .disabled(server.isActive)
                    .tvActionRowChrome()

                    #if os(tvOS)
                    // TV: a top-right toolbar button is off the D-pad
                    // path, so editing is the first action row here
                    // (same pattern as Android TV).
                    NavigationLink(destination: EditServerPage(server: server).trackedAsClassicSettingsChild("Edit Playlist")) {
                        HStack {
                            Image(systemName: "pencil")
                                .foregroundColor(.accentPrimary)
                            Text("Edit Playlist")
                                .foregroundColor(Color.contrastText(.accentPrimary))
                        }
                    }
                    .tvActionRowChrome()
                    #endif

                    Button {
                        Task { await testConnection() }
                    } label: {
                        HStack {
                            if isTestingConnection {
                                ProgressView().tint(.accentPrimary)
                            } else {
                                Image(systemName: "network")
                                    .foregroundColor(.accentPrimary)
                            }
                            Text(isTestingConnection ? "Testing..." : "Test Connection")
                                .foregroundColor(Color.contrastText(.accentPrimary))
                        }
                    }
                    .tvActionRowChrome()

                    if let waiting = connectionWaiting {
                        Text(waiting)
                            .scaledFont(.bodySmall.subtext())
                            .foregroundColor(Color.contrastText(.textSecondary))
                            .listRowBackground(Color.cardBackground)
                    }

                    if let result = connectionResult {
                        HStack(spacing: 8) {
                            Image(systemName: connectionSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                                .foregroundColor(connectionSuccess ? .statusOnline : .statusLive)
                            Text(result)
                                .scaledFont(.bodySmall)
                                .foregroundColor(connectionSuccess ? .statusOnline : .statusLive)
                        }
                        .listRowBackground(Color.cardBackground)
                    }

                    // Re-fetch channels (and the guide) for the active
                    // playlist. Parity with Android's "Refresh Playlist"
                    // action; non-active playlists reload on activation,
                    // so the row only shows for the active one.
                    if server.isActive {
                        Button {
                            refreshPlaylist()
                        } label: {
                            HStack {
                                if isRefreshingPlaylist {
                                    ProgressView().tint(.accentPrimary)
                                } else {
                                    Image(systemName: playlistRefreshDone ? "checkmark.circle.fill" : "arrow.clockwise")
                                        .foregroundColor(playlistRefreshDone ? .statusOnline : .accentPrimary)
                                }
                                Text(isRefreshingPlaylist ? "Refreshing…"
                                     : playlistRefreshDone ? "Refreshed"
                                     : "Refresh Playlist")
                                    .foregroundColor(isRefreshingPlaylist ? .textSecondary
                                                     : playlistRefreshDone ? .statusOnline : .accentPrimary)
                            }
                        }
                        .disabled(isRefreshingPlaylist)
                        .tvActionRowChrome()
                    }

                    if hasLANConfigured {
                        Button {
                            tvLANProbe.probe(servers: Array(servers))
                        } label: {
                            HStack(spacing: 8) {
                                if tvLANProbe.isProbing {
                                    ProgressView().tint(.accentPrimary).scaleEffect(0.8)
                                } else {
                                    Image(systemName: lanRefreshAcked ? "checkmark.circle.fill" : "wifi.circle")
                                        .foregroundColor(lanRefreshAcked ? .statusOnline : .accentPrimary)
                                }
                                Text(tvLANProbe.isProbing ? "Probing…"
                                     : lanRefreshAcked ? "Up to date"
                                     : "Refresh LAN Detection")
                                    .foregroundColor(tvLANProbe.isProbing ? .textSecondary
                                                     : lanRefreshAcked ? .statusOnline : .accentPrimary)
                            }
                        }
                        .disabled(tvLANProbe.isProbing)
                        .tvActionRowChrome()
                        .onChange(of: tvLANProbe.isProbing) { _, nowProbing in
                            if !nowProbing {
                                lanRefreshAcked = true
                                Task {
                                    try? await Task.sleep(for: .seconds(2))
                                    lanRefreshAcked = false
                                }
                            }
                        }
                    }
                } header: {
                    Text("Actions").sectionHeaderStyle()
                }

                #if os(iOS)
                // Set up a TV: iPhone and iPad, Admin or default profile.
                if SetupGate.canSetUpTv(server) {
                    Section {
                        SetUpTvSettingsRow(subtitle: SetUpTvSettingsRow.detailSubtitle) { showSetUpTv = true }
                            .listRowBackground(Color.cardBackground)
                    }
                }
                #endif

                #if os(iOS)
                if server.type == .dispatcharrAPI {
                    ProfilesSettingsSection(playlistId: server.id.uuidString, model: profilesFlow)
                }
                #endif

                // MARK: EPG Cache (per-playlist)
                //
                // Per-playlist "nuke + re-fetch" action. Lives here
                // (instead of a single global toggle in Appearance)
                // so users with multiple playlists can scrub one
                // playlist's corrupted guide data without touching
                // the others. The SwiftData delete is filtered by
                // `EPGProgram.serverID == server.id`, and we only
                // call `ChannelStore.forceRefresh` when the purged
                // playlist is the active one, purging a non-active
                // playlist just clears the cache, and the next time
                // the user activates it the normal load path will
                // refetch fresh EPG data.
                Section {
                    Button(role: .destructive) {
                        showPurgeConfirmation = true
                    } label: {
                        HStack(spacing: 10) {
                            if isPurgingEPG {
                                ProgressView().scaleEffect(0.8)
                                    .frame(width: 14)
                            } else {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                    .scaledFont(.system(size: 14, weight: .semibold))
                            }
                            Text(isPurgingEPG ? "Refreshing EPG Data…" : "Refresh EPG Data")
                                .scaledFont(.bodyMedium)
                            Spacer()
                        }
                        .foregroundColor(isPurgingEPG ? .textSecondary : .statusWarning)
                    }
                    .tvActionRowChrome()
                    .disabled(isPurgingEPG)
                } header: {
                    Text("EPG Cache").sectionHeaderStyle()
                } footer: {
                    Text(server.isActive
                         ? "Clears this playlist's cached guide data and downloads it fresh from the server. Use this if program cells look wrong or are missing. Takes a few minutes on large playlists."
                         : "Clears this playlist's cached guide data. The fresh fetch will run automatically the next time you make this playlist active.")
                        .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textTertiary))
                }

                // MARK: Refresh Everything (nuclear)
                //
                // The heavier sibling of "Refresh EPG Data". That action only
                // purges this playlist's EPGProgram rows; if a channel or the
                // guide gets wedged, stale state can survive in the in-memory
                // EPGCache actor and the On Demand store. This button clears
                // ALL of it and reloads from scratch, so a user never has to
                // resort to force-quitting and clearing cache by hand.
                Section {
                    Button(role: .destructive) {
                        showRefreshAllConfirmation = true
                    } label: {
                        HStack(spacing: 10) {
                            if isRefreshingAll {
                                ProgressView().scaleEffect(0.8)
                                    .frame(width: 14)
                            } else {
                                Image(systemName: "arrow.clockwise.circle")
                                    .scaledFont(.system(size: 14, weight: .semibold))
                            }
                            Text(isRefreshingAll ? "Refreshing Everything…" : "Refresh Everything")
                                .scaledFont(.bodyMedium)
                            Spacer()
                        }
                        .foregroundColor(isRefreshingAll ? .textSecondary : .statusWarning)
                    }
                    .tvActionRowChrome()
                    .disabled(isRefreshingAll || isPurgingEPG)
                } header: {
                    Text("Full Refresh").sectionHeaderStyle()
                } footer: {
                    Text(server.isActive
                         ? "Clears every cache (channels, guide data, and On Demand) and reloads this playlist from scratch. Use this if newly-added channels, guide data, or movies and shows are missing or stale after changes on the server."
                         : "Clears every cache (channels, guide data, and On Demand). This playlist reloads automatically the next time you make it active.")
                        .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textTertiary))
                }
            
                // MARK: Danger Zone
                Section {
                    Button(role: .destructive) {
                        deleteDeviceCount = PlaylistLockdown.deviceRecordings(server, in: modelContext).count
                        showDeleteConfirm = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "trash")
                                .scaledFont(.system(size: 14, weight: .semibold))
                            Text("Delete Playlist")
                                .scaledFont(.bodyMedium)
                            Spacer()
                        }
                        .foregroundColor(.statusLive)
                    }
                    .tvActionRowChrome()
                } header: {
                    Text("Danger Zone").sectionHeaderStyle()
                } footer: {
                    Text("Removes this playlist and its credentials from this device. Your server data will not be affected.")
                        .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textTertiary))
                }

                // tvOS: the read-only reference blocks come last, after
                // every focusable action (see the note at the top of this
                // List). They stay inert - no focus stops are added.
                #if os(tvOS)
                readOnlyInfoSections
                #endif
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            #if os(iOS)
            // Phase 3 (Logan 2026-09-18): floating tab bar parity -
            // content runs under the bar, the bar tucks away on scroll,
            // and the last row clears it.
            .settingsPhoneTabBarChrome()
            #endif
            #else
            .listStyle(.plain)
            // v1.7.5: cap to a centered 1200pt column on tvOS so the
            // detail rows do not stretch the full TV width (matches the
            // server edit screen). The enclosing ZStack centers it.
            .frame(maxWidth: 1200)
            // Focus visual for Set Active / Edit Playlist / Test
            // Connection and the rest of the action rows. Without this
            // tvOS drops its own squared white platter, which did not
            // match the rows' corner radius (Logan 2026-09-15). One
            // container-level style covers every button and link in the
            // page; inherited through the environment.
            //
            // `fillsRow` is REQUIRED here: these labels are bare HStacks
            // of icon + text (several without even a trailing Spacer),
            // and the row card comes from `.listRowBackground`, which a
            // ButtonStyle cannot see. Without it the ring measured the
            // label and drew a small outline around the words, floating
            // inside the card (Logan 2026-09-15, Refresh Playlist).
            .buttonStyle(TVInlineCardRowButtonStyle(cornerRadius: 12, fillsRow: true))
            #endif
    }
    #endif

    #if os(tvOS)
    // MARK: - tvOS body (rebuilt 2026-09-19)
    //
    // This was the last Settings page still built on a SwiftUI List on
    // tvOS, and every symptom Logan reported came from that:
    //
    //   * Focus stopped at "Delete Playlist". The Connection Details and
    //     Dispatcharr User Permissions blocks below it were deliberately
    //     non-focusable, and tvOS scrolls by MOVING FOCUS, so those two
    //     blocks were cut off at the bottom edge forever. Each block is
    //     now ONE focusable card (`TVSettingsReadOnlyCard`): a single
    //     focus stop with the standard accent ring, Select inert, so
    //     focus travels through it and the page scrolls to reveal it.
    //   * A white pill fragment clipped the top edge and the first rows
    //     sat faded. That was the List's own top fade plus the system
    //     bar's leftover chrome; a plain ScrollView with the page's own
    //     heading has neither.
    //   * Section headers jammed against cards, inline glyphs instead of
    //     tiles, and the first three rows laid out differently from the
    //     rest. All of that is now the shared `SettingsSection(.plain)`
    //     plus `TVSettingsTileActionRow` / `TVSettingsNavRow`.
    //
    // Order (Logan): heading, Actions, Connection Details, Dispatcharr
    // User Permissions (Direct Connect only), EPG Cache, Full Refresh,
    // Danger Zone last. Every action and confirmation is the same call
    // the List rows made. iOS / iPadOS keep `iosList` unchanged.
    private var tvBody: some View {
        tvScroll.profilesFlowPresentation(server.type == .dispatcharrAPI ? server.id.uuidString : nil, model: profilesFlow)
    }

    private var tvScroll: some View {
        // The Settings pages' container: rows stop and fade below the tab
        // bar and the profile avatar (Apple TV device capture 2026-11-13).
        TVSettingsPane(title: server.name) {
            Group { tvActionsSection }.disabled(profilesFlow.liftActive)
            if server.type == .dispatcharrAPI {
                ProfilesTVSection(playlistId: server.id.uuidString, model: profilesFlow)
            }
            Group {
                tvConnectionDetailsSection
                tvPermissionsSection
                tvEPGCacheSection
                tvFullRefreshSection
                tvDangerZoneSection
            }
            .disabled(profilesFlow.liftActive)
        }
    }

    private var tvActionsSection: some View {
        SettingsSection("Actions", style: .plain) {
            TVSettingsTileActionRow(
                icon: server.isActive ? "checkmark.circle.fill" : "power.circle",
                iconColor: server.isActive ? .statusOnline : .accentPrimary,
                title: server.isActive ? "Active Playlist" : "Set Active",
                titleColor: server.isActive ? .statusOnline : .accentPrimary
            ) {
                performSetActiveServer(server, servers: Array(servers),
                                       modelContext: modelContext)
            }
            .disabled(server.isActive)
            .opacity(server.isActive ? 0.6 : 1)

            // TV: a top-right toolbar button is off the D-pad path, so
            // editing is an action row here (same pattern as Android TV).
            TVSettingsNavRow(
                destination: EditServerPage(server: server)
                    .trackedAsClassicSettingsChild("Edit Playlist"),
                logTitle: "Edit Playlist"
            ) {
                SettingsRow(icon: "pencil", iconColor: .accentPrimary,
                            title: "Edit Playlist")
            }

            TVSettingsTileActionRow(
                icon: "network",
                title: isTestingConnection ? "Testing…" : "Test Connection",
                titleColor: .accentPrimary,
                isBusy: isTestingConnection
            ) {
                Task { await testConnection() }
            }
            .disabled(isTestingConnection)

            if let waiting = connectionWaiting {
                Text(waiting)
                    .scaledFont(.system(size: SettingsMetrics.tvEyebrowSize))
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .padding(.horizontal, 20)
                    .padding(.top, 2)
            }

            if let result = connectionResult {
                HStack(spacing: 10) {
                    Image(systemName: connectionSuccess ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .scaledFont(.system(size: 24))
                    Text(result)
                        .scaledFont(.system(size: SettingsMetrics.tvEyebrowSize))
                }
                .foregroundColor(connectionSuccess ? .statusOnline : .statusLive)
                .padding(.horizontal, 20)
                .padding(.top, 2)
            }

            // Re-fetch channels (and the guide) for the active playlist.
            // Non-active playlists reload on activation, so the row only
            // shows for the active one.
            if server.isActive {
                TVSettingsTileActionRow(
                    icon: playlistRefreshDone ? "checkmark.circle.fill" : "arrow.clockwise",
                    iconColor: playlistRefreshDone ? .statusOnline : .accentPrimary,
                    title: isRefreshingPlaylist ? "Refreshing…"
                        : playlistRefreshDone ? "Refreshed" : "Refresh Playlist",
                    titleColor: isRefreshingPlaylist ? Color.contrastText(.textSecondary)
                        : playlistRefreshDone ? .statusOnline : .accentPrimary,
                    isBusy: isRefreshingPlaylist
                ) {
                    refreshPlaylist()
                }
                .disabled(isRefreshingPlaylist)
            }

            if hasLANConfigured {
                TVSettingsTileActionRow(
                    icon: lanRefreshAcked ? "checkmark.circle.fill" : "wifi.circle",
                    iconColor: lanRefreshAcked ? .statusOnline : .accentPrimary,
                    title: tvLANProbe.isProbing ? "Probing…"
                        : lanRefreshAcked ? "Up to date" : "Refresh LAN Detection",
                    titleColor: tvLANProbe.isProbing ? Color.contrastText(.textSecondary)
                        : lanRefreshAcked ? .statusOnline : .accentPrimary,
                    isBusy: tvLANProbe.isProbing
                ) {
                    tvLANProbe.probe(servers: Array(servers))
                }
                .disabled(tvLANProbe.isProbing)
                .onChange(of: tvLANProbe.isProbing) { _, nowProbing in
                    if !nowProbing {
                        lanRefreshAcked = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            lanRefreshAcked = false
                        }
                    }
                }
            }
        }
    }

    private var tvConnectionDetailsSection: some View {
        SettingsSection("Connection Details", style: .plain) {
            TVSettingsReadOnlyCard {
                infoRow("Type", value: server.type.displayName)
                connectionURLRow("Remote URL", value: server.normalizedBaseURL,
                                 isActiveRoute: !isOnLAN)
                if hasLANConfigured {
                    connectionURLRow("Local URL", value: server.localURL,
                                     isActiveRoute: isOnLAN)
                }
                if !server.username.isEmpty {
                    infoRow("Username", value: server.username)
                }
                infoRow("Status", value: server.isVerified ? "Verified" : "Unverified")
                if let last = server.lastConnected {
                    infoRow("Last Connected",
                            value: last.formatted(.relative(presentation: .named)))
                }
                if server.isActive {
                    infoRow("Channels", value: "\(ChannelStore.shared.channels.count)")
                }
                if !server.epgURL.isEmpty {
                    infoRow("EPG", value: server.epgURL, isMonospaced: true)
                }
            }
            if hasLANConfigured {
                tvFooter("A checkmark marks the connection in use right now. The local URL is used automatically whenever the server answers on your home network; run Refresh LAN Detection after a network change.")
            }
        }
    }

    /// Dispatcharr Direct Connect only. Split into TWO cards so neither
    /// is taller than the screen: a block that does not fit cannot be
    /// fully viewed, because one focus stop only scrolls it into view
    /// once.
    @ViewBuilder
    private var tvPermissionsSection: some View {
        if server.type == .dispatcharrAPI {
            let caps = server.dispatcharrCapabilities
            let facts = DispatcharrAccountFactsStore.load(server.id)
            SettingsSection("Dispatcharr User Permissions", style: .plain) {
                if !caps.hasSnapshot {
                    TVSettingsReadOnlyCard {
                        Text("Make this playlist active to load permissions")
                            .scaledFont(.system(size: SettingsMetrics.tvEyebrowSize).subtext())
                            .foregroundColor(Color.contrastText(.textSecondary))
                    }
                } else {
                    let account = facts.username.isEmpty ? activeAccountUsername : facts.username
                    TVSettingsReadOnlyCard {
                        if !account.isEmpty {
                            infoRow("Account", value: account)
                        }
                        infoRow("Role", value: roleText(caps))
                        // Any account that can authenticate can watch live
                        // TV; Dispatcharr has no per-user live gate.
                        permissionRow("Live TV", value: "Allowed", allowed: true)
                        permissionRow("Movies & TV Shows",
                                      value: vodText(caps),
                                      allowed: caps.canViewVod.isAllowed || caps.canViewSeries.isAllowed)
                        permissionRow("DVR", value: dvrText(caps),
                                      allowed: caps.canViewDvr.isAllowed)
                    }
                    TVSettingsReadOnlyCard {
                        permissionRow("Catch-Up", value: catchupText(caps),
                                      allowed: caps.canUseCatchup.isAllowed)
                        infoRow("Channel Profiles", value: profilesText(facts))
                        // Real, separately-derived flag: the /proxy control
                        // endpoints (Switch Stream) stay server-side IsAdmin.
                        permissionRow("Switch Stream",
                                      value: caps.canSwitchStream.isAllowed ? "Allowed" : "Not Allowed",
                                      allowed: caps.canSwitchStream.isAllowed)
                        if let fetched = caps.fetchedAt,
                           fetched.timeIntervalSince1970 > 0 {
                            infoRow("Last Checked",
                                    value: fetched.formatted(.relative(presentation: .named)))
                        }
                    }
                }
                // Unthrottled re-read of the user level (Android parity:
                // PlaylistDetailScreen). Active playlist only (hidden otherwise); the rows
                // above read the SwiftData row, so they update live.
                if server.isActive {
                    TVSettingsTileActionRow(
                        icon: "arrow.clockwise",
                        iconColor: .accentPrimary,
                        title: isRefreshingPermissions ? "Refreshing..." : "Refresh Permissions",
                        titleColor: isRefreshingPermissions ? Color.contrastText(.textSecondary) : .accentPrimary,
                        isBusy: isRefreshingPermissions
                    ) {
                        refreshPermissions()
                    }
                    .disabled(isRefreshingPermissions)
                }
                tvFooter("Set by your Dispatcharr admin. Permissions also refresh when you open the app or use Refresh Playlist.")
            }
        }
    }

    private var tvEPGCacheSection: some View {
        SettingsSection("EPG Cache", style: .plain) {
            TVSettingsTileActionRow(
                icon: "arrow.triangle.2.circlepath",
                iconColor: .statusWarning,
                title: isPurgingEPG ? "Refreshing EPG Data…" : "Refresh EPG Data",
                titleColor: isPurgingEPG ? Color.contrastText(.textSecondary) : .statusWarning,
                isBusy: isPurgingEPG
            ) {
                showPurgeConfirmation = true
            }
            .disabled(isPurgingEPG)
            tvFooter(server.isActive
                     ? "Clears this playlist's cached guide data and downloads it fresh from the server. Use this if program cells look wrong or are missing. Takes a few minutes on large playlists."
                     : "Clears this playlist's cached guide data. The fresh fetch will run automatically the next time you make this playlist active.")
        }
    }

    private var tvFullRefreshSection: some View {
        SettingsSection("Full Refresh", style: .plain) {
            TVSettingsTileActionRow(
                icon: "arrow.clockwise.circle",
                iconColor: .statusWarning,
                title: isRefreshingAll ? "Refreshing Everything…" : "Refresh Everything",
                titleColor: isRefreshingAll ? Color.contrastText(.textSecondary) : .statusWarning,
                isBusy: isRefreshingAll
            ) {
                showRefreshAllConfirmation = true
            }
            .disabled(isRefreshingAll || isPurgingEPG)
            tvFooter(server.isActive
                     ? "Clears every cache (channels, guide data, and On Demand) and reloads this playlist from scratch. Use this if newly-added channels, guide data, or movies and shows are missing or stale after changes on the server."
                     : "Clears every cache (channels, guide data, and On Demand). This playlist reloads automatically the next time you make it active.")
        }
    }

    private var tvDangerZoneSection: some View {
        SettingsSection("Danger Zone", style: .plain) {
            TVSettingsTileActionRow(
                icon: "trash",
                iconColor: .statusLive,
                title: "Delete Playlist",
                titleColor: .statusLive
            ) {
                deleteDeviceCount = PlaylistLockdown.deviceRecordings(server, in: modelContext).count
                showDeleteConfirm = true
            }
            tvFooter("Removes this playlist and its credentials from this device. Your server data will not be affected.")
        }
    }

    private func tvFooter(_ text: String) -> some View {
        Text(text)
            .scaledFont(.system(size: SettingsMetrics.tvFootnoteSize).subtext())
            .foregroundColor(Color.contrastText(.textTertiary))
            .padding(.horizontal, 20)
            .padding(.top, 4)
            .fixedSize(horizontal: false, vertical: true)
    }
    #endif

    // MARK: - About computed properties

    private var aboutDevice: String { DeviceInfo.modelName }

    private var aboutSystem: String {
#if canImport(UIKit)
        return "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)"
#else
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
#endif
    }

    private var aboutVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
        let build   = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    private var aboutInstallDate: String { DeviceInfo.firstInstalledText }

    private var aboutUpdateDate: String { DeviceInfo.lastUpdatedText }

    private var aboutCopyText: String {
        [
            "AerioTV \(aboutVersion)",
            "Device: \(aboutDevice)",
            "System: \(aboutSystem)",
            "First Installed: \(aboutInstallDate)",
            "Last Updated: \(aboutUpdateDate)"
        ].joined(separator: "\n")
    }

    /// Connection Details URL row: like `infoRow` but with a green
    /// checkmark marking the route (LAN or WAN) currently in use.
    private func connectionURLRow(_ label: String, value: String, isActiveRoute: Bool) -> some View {
        HStack {
            Text(label)
                .scaledFont(.bodyMedium.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
            Spacer()
            if isActiveRoute {
                Image(systemName: "checkmark.circle.fill")
                    .scaledFont(.system(size: 13))
                    .foregroundColor(.statusOnline)
            }
            Text(value)
                .scaledFont(.bodyMedium)
                .foregroundColor(.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    /// Android-parity "Refresh Playlist": re-fetch channels and the
    /// guide for the active playlist without purging any caches.
    private func refreshPlaylist() {
        guard !isRefreshingPlaylist else { return }
        isRefreshingPlaylist = true
        Task {
            await ChannelStore.shared.forceRefresh(servers: Array(servers), modelContext: modelContext)
            isRefreshingPlaylist = false
            playlistRefreshDone = true
            try? await Task.sleep(for: .seconds(2))
            playlistRefreshDone = false
        }
    }

    /// "Refresh Permissions": run the capability probe now, no throttle.
    private func refreshPermissions() {
        guard server.isActive, server.type == .dispatcharrAPI, !isRefreshingPermissions else { return }
        isRefreshingPermissions = true
        // The probe re-checks the model after each await and bails when the
        // playlist is deleted meanwhile.
        Task {
            _ = await DispatcharrCapabilityProbe.refresh(server, reason: "manual refresh",
                                                     waitIfInFlight: true)
            isRefreshingPermissions = false
        }
    }

    // MARK: - Dispatcharr User Permissions (read-only)
    //
    // Facts only: everything here is read from the persisted
    // per-user capability snapshot on this playlist's row
    // (`/api/accounts/users/me/`, refreshed at connect / launch / foreground
    // by `DispatcharrCapabilityProbe`, plus a throttled re-read when the
    // active playlist's page opens) plus the two display-only strings in
    // `DispatcharrAccountFactsStore`. Shown for Dispatcharr Direct Connect
    // playlists only (`.dispatcharrAPI`, i.e. API key OR username+password
    // against the Dispatcharr API). Xtream Codes rows -- including
    // Dispatcharr's own XC emulation, which the app sees as `.xtreamCodes`
    // -- and M3U rows have no per-user permission model to show.
    //
    // Inactive playlists are NOT probed by design, so when no snapshot has
    // ever been stored the section says so instead of guessing. A playlist
    // that WAS active keeps its snapshot in SwiftData, so its last known
    // values survive relaunch and deactivation.
    //
    // tvOS: every row is a plain HStack of Text, exactly like the
    // Connection Details rows above, so nothing here becomes a focus stop
    // that the remote can get stuck on.
    /// Connection Details + Dispatcharr User Permissions, the page's two
    /// read-only reference blocks. Extracted so the two platforms can
    /// order them differently: iOS/iPadOS put them first, tvOS puts them
    /// last so a focusable Actions row is on the first screen (the
    /// "cannot scroll" fix, Logan 2026-09-19). Content is identical.
    @ViewBuilder
    private var readOnlyInfoSections: some View {
        Section {
            infoRow("Type", value: server.type.displayName)
            connectionURLRow("Remote URL", value: server.normalizedBaseURL,
                             isActiveRoute: !isOnLAN)
            if hasLANConfigured {
                connectionURLRow("Local URL", value: server.localURL,
                                 isActiveRoute: isOnLAN)
            }
            if !server.username.isEmpty {
                infoRow("Username", value: server.username)
            }
            infoRow("Status", value: server.isVerified ? "Verified" : "Unverified")
            if let last = server.lastConnected {
                infoRow("Last Connected", value: last.formatted(.relative(presentation: .named)))
            }
            if server.isActive {
                infoRow("Channels", value: "\(ChannelStore.shared.channels.count)")
            }
            if !server.epgURL.isEmpty {
                infoRow("EPG", value: server.epgURL, isMonospaced: true)
            }
        } header: {
            Text("Connection Details").sectionHeaderStyle()
        } footer: {
            if hasLANConfigured {
                Text("A checkmark marks the connection in use right now. The local URL is used automatically whenever the server answers on your home network; run Refresh LAN Detection after a network change.")
                    .scaledFont(.labelSmall.subtext()).foregroundColor(Color.contrastText(.textTertiary))
            }
        }
        .listRowBackground(Color.cardBackground)

        dispatcharrPermissionsSection
    }

    /// The username the active profile signs in as: a non-default profile
    /// names its own Dispatcharr user, the default the playlist's credential.
    private var activeAccountUsername: String {
        if let p = ProfileManager.shared.activeProfile(server.id.uuidString), !p.isDefault, !p.username.isEmpty {
            return p.username
        }
        return server.username
    }

    @ViewBuilder
    private var dispatcharrPermissionsSection: some View {
        if server.type == .dispatcharrAPI {
            let caps = server.dispatcharrCapabilities
            let facts = DispatcharrAccountFactsStore.load(server.id)
            Section {
                if !caps.hasSnapshot {
                    Text("Make this playlist active to load permissions")
                        .scaledFont(.bodyMedium.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                } else {
                    let account = facts.username.isEmpty ? activeAccountUsername : facts.username
                    if !account.isEmpty {
                        infoRow("Account", value: account)
                    }
                    infoRow("Role", value: roleText(caps))
                    // Any account that can authenticate can watch live TV;
                    // Dispatcharr has no per-user live gate.
                    permissionRow("Live TV", value: "Allowed", allowed: true)
                    permissionRow("Movies & TV Shows",
                                  value: vodText(caps),
                                  allowed: caps.canViewVod.isAllowed || caps.canViewSeries.isAllowed)
                    permissionRow("DVR", value: dvrText(caps),
                                  allowed: caps.canViewDvr.isAllowed)
                    permissionRow("Catch-Up", value: catchupText(caps),
                                  allowed: caps.canUseCatchup.isAllowed)
                    infoRow("Channel Profiles", value: profilesText(facts))
                    // Real, separately-derived flag: the /proxy control
                    // endpoints (Switch Stream) stay server-side IsAdmin.
                    permissionRow("Switch Stream",
                                  value: caps.canSwitchStream.isAllowed ? "Allowed" : "Not Allowed",
                                  allowed: caps.canSwitchStream.isAllowed)
                    if let fetched = caps.fetchedAt,
                       fetched.timeIntervalSince1970 > 0 {
                        infoRow("Last Checked",
                                value: fetched.formatted(.relative(presentation: .named)))
                    }
                }
                // Unthrottled re-read of the user level (Android parity:
                // PlaylistDetailScreen). Active playlist only (hidden otherwise); the rows
                // above read the SwiftData row, so they update live.
                if server.isActive {
                    Button {
                        refreshPermissions()
                    } label: {
                        HStack {
                            if isRefreshingPermissions {
                                ProgressView().tint(.accentPrimary)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .foregroundColor(.accentPrimary)
                            }
                            Text(isRefreshingPermissions ? "Refreshing..." : "Refresh Permissions")
                                .foregroundColor(isRefreshingPermissions ? .textSecondary : .accentPrimary)
                        }
                    }
                    .disabled(isRefreshingPermissions)
                    .tvActionRowChrome()
                }
            } header: {
                Text("Dispatcharr User Permissions").sectionHeaderStyle()
            } footer: {
                Text("Set by your Dispatcharr admin. Permissions also refresh when you open the app or use Refresh Playlist.")
                    .scaledFont(.labelSmall.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
            }
            .listRowBackground(Color.cardBackground)
        }
    }

    /// Dispatcharr's own tiers: `user_level` 0 = Streamer, 1 = Standard,
    /// 10 = Admin. `effectiveUserLevel` promotes a Django staff /
    /// superuser account to 10 the way the server does.
    private func roleText(_ caps: DispatcharrCapabilitySet) -> String {
        let level = caps.effectiveUserLevel
        if level >= 10 { return "Admin" }
        if level >= 1 { return "Standard" }
        return "Streamer"
    }

    /// One row for two real flags (`vod_movies_enabled`,
    /// `vod_series_enabled`), so a half-granted account is not misreported.
    private func vodText(_ caps: DispatcharrCapabilitySet) -> String {
        switch (caps.canViewVod.isAllowed, caps.canViewSeries.isAllowed) {
        case (true, true): return "Allowed"
        case (true, false): return "Movies Only"
        case (false, true): return "TV Shows Only"
        case (false, false): return "Not Allowed"
        }
    }

    /// `dvr_access` (none / view / manage), admins always "manage".
    private func dvrText(_ caps: DispatcharrCapabilitySet) -> String {
        switch caps.dvrAccess {
        case .manage: return "Allowed"
        case .view: return "View Only"
        case .none: return "Not Allowed"
        }
    }

    /// Per-user `catchup_enabled` AND the server-wide
    /// `system_settings.catchup_enabled`; the latter being off is a server
    /// fact, not a permission, so it gets its own wording.
    private func catchupText(_ caps: DispatcharrCapabilitySet) -> String {
        if server.dispatcharrSystemCatchupEnabled == false { return "Not Supported by Server" }
        return caps.canUseCatchup.isAllowed ? "Allowed" : "Not Allowed"
    }

    /// Assigned Channel Profile names when known, else the ids, else the
    /// unrestricted case.
    private func profilesText(_ facts: DispatcharrAccountFacts) -> String {
        if !facts.profileNames.isEmpty { return facts.profileNames.joined(separator: ", ") }
        let ids = server.dispatcharrProfileIDList
        if ids.isEmpty { return "All Channels" }
        return ids.map { "#\($0)" }.joined(separator: ", ")
    }

    /// `infoRow` with the value muted (never red) when the account is not
    /// allowed, so a denial reads as absence rather than as an error.
    private func permissionRow(_ label: String, value: String, allowed: Bool) -> some View {
        HStack {
            Text(label)
                .scaledFont(.bodyMedium.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
            Spacer()
            Text(value)
                .scaledFont(.bodyMedium)
                .foregroundColor(allowed ? .textPrimary : Color.contrastText(.textTertiary))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func infoRow(_ label: String, value: String, isMonospaced: Bool = false) -> some View {
        HStack {
            Text(label)
                .scaledFont(.bodyMedium.subtext())
                .foregroundColor(Color.contrastText(.textSecondary))
            Spacer()
            Text(value)
                .scaledFont(isMonospaced ? .monoSmall : .bodyMedium)
                .foregroundColor(.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func testConnection() async {
        // A user refresh also re-checks a held API key (at most once a minute).
        DispatcharrKeyRecheck.shared.userRefresh()
        isTestingConnection = true
        connectionResult = nil
        connectionWaiting = nil
        do {
            // A 429: countdown, two automatic retries, then the rate-limit
            // copy (RateLimitRetry, Android 289112b4).
            try await RateLimitRetry.run(
                rateLimit: { DispatcharrHTTPGate.rateLimit(in: $0) },
                onCountdown: { left, reason in
                    connectionWaiting = DispatcharrRateLimitCopy.serverBusyCountdown(left, reason: reason)
                },
                onRetry: { connectionWaiting = nil }
            ) {
                try await testConnectionOnce()
            }
            guard !server.isGone else { isTestingConnection = false; return }
            connectionSuccess = true
            connectionResult = "Connection successful"
        } catch let final as RateLimitedFinal {
            connectionSuccess = false
            connectionResult = final.errorDescription
        } catch {
            // A fixed sentence by kind of failure; the error's own text,
            // which can name the server, goes to the log (PlaylistErrorCopy).
            debugLog("[TestConnection] failed: \(error.localizedDescription)")
            connectionSuccess = false
            connectionResult = PlaylistErrorCopy.reason(error)
        }
        connectionWaiting = nil
        isTestingConnection = false
    }

    /// One Test Connection pass; throws on failure.
    private func testConnectionOnce() async throws {
        switch server.type {
        case .xtreamCodes:
            let api = XtreamCodesAPI(baseURL: server.effectiveBaseURL, username: server.username, password: server.effectivePassword)
            _ = try await api.verifyConnection()
        case .dispatcharrAPI:
            // Re-verify with the persisted auth mode as the
            // starting hint, verifyConnection auto-falls-back if
            // the server now wants a different shape (e.g. user
            // upgraded Dispatcharr to a build with stricter auth).
            let api = DispatcharrAPI(baseURL: server.effectiveBaseURL,
                                     auth: .apiKey(server.effectiveApiKey),
                                     userAgent: server.effectiveUserAgent,
                                     authMode: server.dispatcharrHeaderMode)
            // Not an explicit key check: a key the gate holds fails
            // locally here, and the held-key re-check above makes the
            // one request (Android Test Connection parity).
            let info = try await api.verifyConnection(keyCheck: false)
            // Playlist deleted while the request ran (2026-10-14 delete
            // crash audit): never write to the deleted model.
            guard !server.isGone else { return }
            // v1.6.20: persist the discovered auth shape so
            // subsequent API calls and stream playback use it.
            if let mode = info.discoveredAuthMode,
               mode.rawValue != server.dispatcharrAuthMode {
                server.dispatcharrAuthMode = mode.rawValue
                debugLog("SettingsView Test Connection: persisting auth mode .\(mode.rawValue) for \(server.name)")
                // Immediate cross-device push so other devices on
                // the same iCloud account inherit the working
                // shape without waiting for the next debounce.
                SyncManager.shared.pushServers(servers, immediate: true)
            }
            // v1.7.x: refresh the connected user's permission tier
            // so the server-side Record / DVR affordances stay
            // accurate if the account was promoted/demoted in
            // Dispatcharr since it was first saved. Best-effort: a
            // failed users/me fetch leaves the stored level
            // unchanged. Re-fetch with the (possibly newly)
            // discovered header shape.
            // Test Connection re-probes the FULL per-user capability
            // snapshot, not just the level, through the one shared
            // probe so this path can never drift from the launch /
            // foreground / 403 paths. A failed probe keeps the last
            // good snapshot.
            let probed = await DispatcharrCapabilityProbe.refresh(server, reason: "Test Connection")
            guard !server.isGone else { return }
            if probed {
                SyncManager.shared.pushServers(servers.filter { !$0.isGone }, immediate: true)
            }
            if let version = info.version, !version.isEmpty {
                server.dispatcharrServerVersion = version
            }
        case .m3uPlaylist:
            guard let url = URL(string: server.baseURL) else { throw APIError.invalidURL }
            let (_, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                throw APIError.serverError((response as? HTTPURLResponse)?.statusCode ?? -1)
            }
        }
    }
}

// MARK: - Playlist List Row
struct PlaylistListRow: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    let playlist: M3UPlaylist

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentPrimary.opacity(0.18))
                    .frame(width: 36, height: 36)
                Image(systemName: playlist.sourceType == .url ? "link" : "doc.fill")
                    .scaledFont(.system(size: 15, weight: .medium))
                    .foregroundColor(.accentPrimary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(playlist.name)
                    .scaledFont(.bodyMedium)
                    .foregroundColor(.textPrimary)
                HStack(spacing: 6) {
                    Text("\(playlist.channelCount) channels")
                        .scaledFont(.labelSmall.subtext())
                        .foregroundColor(Color.contrastText(.textSecondary))
                    if let refreshed = playlist.lastRefreshed {
                        Text("·")
                            .foregroundColor(Color.contrastText(.textTertiary))
                        Text(refreshed, style: .relative)
                            .scaledFont(.labelSmall.subtext())
                            .foregroundColor(Color.contrastText(.textTertiary))
                    }
                }
            }

            Spacer()

            Circle()
                .fill(Color.statusOnline)
                .frame(width: 8, height: 8)
        }
        .padding(.vertical, 4)
    }
}

// AppearanceSettingsView is defined in AppearanceSettingsView.swift

// MARK: - Edit Playlist Sheet
struct EditPlaylistSheet: View {
    @Bindable var playlist: M3UPlaylist
    @Environment(\.dismiss) private var dismiss
    /// See SettingsView for rationale.
    @ObservedObject private var theme = ThemeManager.shared

    var body: some View {
        NavigationStack {
            ZStack {
                Color.appBackground.ignoresSafeArea()
                Form {
                    Section {
                        TextField("Name", text: $playlist.name)
                            .listRowBackground(Color.cardBackground)
                        if playlist.sourceType == .url {
                            TextField("URL", text: $playlist.urlString)
                                .keyboardType(.URL)
                                .autocorrectionDisabled()
                                .textInputAutocapitalization(.never)
                                .listRowBackground(Color.cardBackground)
                        } else {
                            HStack {
                                Text("Source")
                                    .foregroundColor(Color.contrastText(.textSecondary))
                                Spacer()
                                Text("Local file")
                                    .foregroundColor(Color.contrastText(.textTertiary))
                            }
                            .listRowBackground(Color.cardBackground)
                        }
                    } header: {
                        Text("Playlist Details").sectionHeaderStyle()
                    }
                }
                #if os(iOS)
                .scrollContentBackground(.hidden)
                #endif
            }
            .navigationTitle("Edit Playlist")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(.accentPrimary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { dismiss() }
                        .foregroundColor(.accentPrimary)
                        .fontWeight(.semibold)
                        .disabled(playlist.name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

// MARK: - Edit Server Sheet


// MARK: - tvOS action row chrome

private extension View {
    /// Row chrome for the playlist detail page's ACTION rows.
    ///
    /// On tvOS the card is handed to `TVInlineCardRowButtonStyle
    /// (fillsRow: true)`, which draws the card fill and the focus ring on
    /// one rounded rectangle. The list must therefore contribute neither a
    /// background nor insets, or the style's card would sit inset inside a
    /// second card with a different corner radius (Logan 2026-09-15). The
    /// style re-applies the 20pt leading inset the list was providing, so
    /// the icon and label do not move. iOS is untouched.
    @ViewBuilder
    func tvActionRowChrome() -> some View {
        #if os(tvOS)
        self
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets())
        #else
        self.listRowBackground(Color.cardBackground)
        #endif
    }
}
