import Foundation
import Network
import UniformTypeIdentifiers
import SwiftData
import SwiftUI
import AVFoundation
import AVKit
import CoreMedia
import Combine

// MARK: - TS-to-HLS remuxer (TEST, branch test/avplayer-hls-engine)

/// On-device MPEG-TS to HLS remuxer: ingests a continuous raw MPEG-TS HTTP
/// stream (Dispatcharr /proxy/ts/), cuts it into HLS segments on keyframe
/// boundaries WITHOUT transcoding (pure 188-byte packet copy), and serves a
/// rolling live playlist from 127.0.0.1 so AVPlayer can play it natively.
///
/// Why this exists: AVPlayer cannot play raw MPEG-TS over HTTP at all
/// (CoreMedia -12939); TS is only legal inside an HLS playlist. H.264 +
/// AC-3/AAC in TS segments is fully HLS-legal (RFC 8216 sec 3.2; Apple
/// authoring rules 1.2/2.5), so for those streams segmentation alone makes
/// them AVPlayer-playable, which buys the native HDR pipeline, Atmos
/// passthrough, and AirPlay.
///
/// Codec gate (checked from the PMT before anything is served):
/// - video MUST be H.264 (stream_type 0x1B). HEVC (0x24) needs fMP4
///   segments per Apple authoring rule 1.5 (a real repackager, out of
///   scope here); MPEG-2 (0x01/0x02) is not decodable by AVPlayer at all.
/// - audio entries must be AC-3 (0x81), E-AC-3 (0x87), or ADTS AAC (0x0F).
///   MP2 (0x03/0x04) is not in Apple's HLS codec list.
/// On a gate failure `onError` fires with the codec name and the caller
/// falls back to the mpv pipeline.
///
/// Latency expectation: AVPlayer joins a live playlist about three target
/// durations behind the newest segment, so with ~2s segments expect roughly
/// 4-8s tap-to-video and 6-10s behind the live edge (vs ~3.5s on mpv).
/// Segment length is ultimately dictated by the provider's GOP cadence
/// because segments must start on keyframes.
/// How the remuxed HLS reaches AVPlayer. Loopback HTTP (127.0.0.1) is the
/// proven path. iOS and iPadOS route EVERY URL request, loopback included,
/// through a configured Wi-Fi proxy or PAC, so on such a network the
/// player's playlist and segment fetches never come back and the item sits
/// at .unknown until the watchdog gives up, while mpv (its own networking)
/// plays the same channel (Freyguy1975, iPad at work, 2026-09-09: nine
/// straight 12 s timeouts on one afternoon, sub-second starts at home).
/// In-process delivery hands the same bytes to AVFoundation through an
/// AVAssetResourceLoader on a custom scheme: no socket, no proxy.
enum HLSDelivery {
    static let scheme = "aeriohls"

    /// A one-line description of the system proxy configuration, nil when
    /// there is none.
    static func systemProxyDescription() -> String? {
        guard let dict = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return nil }
        var parts: [String] = []
        if (dict["HTTPEnable"] as? Int) == 1 {
            parts.append("HTTP=\(dict["HTTPProxy"] as? String ?? "?"):\(dict["HTTPPort"] as? Int ?? 0)")
        }
        if (dict["HTTPSEnable"] as? Int) == 1 {
            parts.append("HTTPS=\(dict["HTTPSProxy"] as? String ?? "?"):\(dict["HTTPSPort"] as? Int ?? 0)")
        }
        if (dict["ProxyAutoConfigEnable"] as? Int) == 1 {
            parts.append("PAC=\(dict["ProxyAutoConfigURLString"] as? String ?? "?")")
        }
        if (dict["ProxyAutoDiscoveryEnable"] as? Int) == 1 {
            parts.append("WPAD")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Set when a loopback start died at .unknown (a proxy or VPN that
    /// captures loopback without showing up in the system settings); the
    /// next remuxer in this process delivers in-process instead.
    nonisolated(unsafe) static var forceInProcessNextStart = false

    /// An AirPlay output is on the audio route. In-process delivery
    /// (custom-scheme URLs) cannot be handed to a receiver, so a tune with
    /// the route up always takes loopback + LAN (device log 2026-09-25
    /// 16:22:50: an in-process start left the TV with nothing to play).
    static var airPlayRouteActive: Bool {
        #if os(iOS)
        return AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        #else
        return false
        #endif
    }

    /// Developer override: UserDefaults "hlsInProcessDelivery" = true.
    static var developerForced: Bool { UserDefaults.standard.bool(forKey: "hlsInProcessDelivery") }
}

/// Serves the remuxers' playlists and segments to AVFoundation on the
/// custom scheme. One delegate for every session; the URL host is the
/// session id.
final class HLSResourceLoaderRegistry: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = HLSResourceLoaderRegistry()
    let queue = DispatchQueue(label: "com.aerio.hls-loader")
    private let lock = NSLock()
    private var sessions: [String: () -> TSHLSRemuxer?] = [:]

    func register(_ remuxer: TSHLSRemuxer, id: String) {
        lock.lock(); sessions[id] = { [weak remuxer] in remuxer }; lock.unlock()
    }

    func unregister(id: String) {
        lock.lock(); sessions[id] = nil; lock.unlock()
    }

    private func remuxer(for id: String) -> TSHLSRemuxer? {
        lock.lock(); defer { lock.unlock() }
        return sessions[id]?()
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == HLSDelivery.scheme,
              let id = url.host, let remuxer = remuxer(for: id) else { return false }
        // AVFoundation only takes PLAYLISTS (and keys) from a resource
        // loader: a media segment answered with bytes, or redirected to a
        // file, fails with CoreMedia -12881 "custom url not redirect", and a
        // file-scheme playlist never opens (Mac harness 2026-09-10). What it
        // DOES accept is a segment given as a data: URI inside the playlist,
        // so in-process delivery inlines the segments (see playlistText).
        guard url.path.hasSuffix(".m3u8") else {
            loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorUnsupportedURL))
            return true
        }
        remuxer.serve(path: url.path) { response in
            if response.status != 200 {
                loadingRequest.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorFileDoesNotExist))
                return
            }
            if let info = loadingRequest.contentInformationRequest {
                info.contentType = response.uti
                info.contentLength = Int64(response.body.count)
                info.isByteRangeAccessSupported = true
            }
            if let data = loadingRequest.dataRequest {
                let start = Int(data.requestedOffset)
                let end = data.requestsAllDataToEndOfResource
                    ? response.body.count
                    : min(response.body.count, start + data.requestedLength)
                if start < end { data.respond(with: response.body.subdata(in: start..<end)) }
            }
            loadingRequest.finishLoading()
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {}
}

/// Direct-play MP4 / M4V / MOV whose HEVC sample entry is tagged 'hev1'.
/// AVFoundation only decodes HEVC from MP4 when the sample entry is
/// 'hvc1': a 'hev1' file reaches .readyToPlay with its video track listed
/// but presentationSize 0x0, so the watchdog called it "ready but no
/// renderable video" (iPhone 2026-11-04 15:42:36, Continue Watching
/// resume: [AVP-HDR] codec=hev1, 1566 MB non-Matroska VOD). The two tags
/// differ only in whether parameter sets may also travel in-band; when
/// the hvcC box already carries VPS/SPS/PPS (checked by `probe`), the
/// 'hvc1' reading of the same bytes is valid. This loader serves the file
/// through a resource loader with byte ranges passed straight through and
/// only those four fourcc bytes per sample entry rewritten to 'hvc1'.
/// Files that already say 'hvc1', or whose hvcC has no parameter sets,
/// never take this path.
final class MP4HEVCTagLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "aeriomp4hvc"
    static let secureScheme = "aeriomp4hvcs"

    struct Probe: Sendable {
        let contentLength: Int64
        /// Absolute file offsets of each 'hev1' sample entry fourcc.
        let patchOffsets: [Int64]
    }

    // MARK: Probe registry (probe runs before the player opens)

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [URL: Probe] = [:]

    static func register(_ probe: Probe, for url: URL) {
        registryLock.lock(); registry[url] = probe; registryLock.unlock()
    }

    static func take(for url: URL) -> Probe? {
        registryLock.lock(); defer { registryLock.unlock() }
        return registry.removeValue(forKey: url)
    }

    static func customURL(for url: URL) -> URL? {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        switch c.scheme?.lowercased() {
        case "http": c.scheme = scheme
        case "https": c.scheme = secureScheme
        default: return nil
        }
        return c.url
    }

    // MARK: Probe

    private static func fetch(_ url: URL, headers: [String: String],
                              from start: Int64, to end: Int64) async -> (Data, Int64?)? {
        guard let sendHeaders = StreamFetchAuth.headers(headers, url: url) else { return nil }
        var req = URLRequest(url: url)
        for (k, v) in sendHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        req.timeoutInterval = 15
        // bytes(for:) so a server that ignores Range (200 with the whole
        // file) is cut off at the headers instead of downloaded. The VOD
        // URL can 30x elsewhere: the guard keeps the sign-in off other hosts
        // and ports.
        guard let (stream, resp) = try? await URLSession.shared.bytes(for: req, delegate: RedirectAuthGuard.shared) else { return nil }
        guard let http = resp as? HTTPURLResponse, http.statusCode == 206 else {
            stream.task.cancel()
            if (resp as? HTTPURLResponse)?.statusCode == 401 { StreamFetchAuth.note401(sendHeaders, url: url) }
            return nil
        }
        var data = Data()
        data.reserveCapacity(Int(end - start + 1))
        do {
            for try await byte in stream { data.append(byte) }
        } catch { return nil }
        var total: Int64?
        if let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/") {
            total = Int64(cr[cr.index(after: slash)...])
        }
        return (data, total)
    }

    private static func u32(_ d: Data, _ i: Int) -> UInt32 {
        guard i >= 0, i + 4 <= d.count else { return 0 }
        let b = d.startIndex + i
        return UInt32(d[b]) << 24 | UInt32(d[b + 1]) << 16 | UInt32(d[b + 2]) << 8 | UInt32(d[b + 3])
    }

    private static func u64(_ d: Data, _ i: Int) -> UInt64 {
        UInt64(u32(d, i)) << 32 | UInt64(u32(d, i + 4))
    }

    private static func fourcc(_ d: Data, _ i: Int) -> String {
        guard i >= 0, i + 4 <= d.count else { return "" }
        let b = d.startIndex + i
        return String(bytes: d[b..<(b + 4)], encoding: .ascii) ?? ""
    }

    /// Returns the patch plan when the file is MP4-family with at least one
    /// 'hev1' sample entry whose hvcC carries parameter sets; nil otherwise
    /// (including any server without byte-range support).
    static func probe(url: URL, headers: [String: String]) async -> Probe? {
        guard let (head, totalOpt) = await fetch(url, headers: headers, from: 0, to: 65_535),
              let total = totalOpt, total > 16 else { return nil }
        guard fourcc(head, 4) == "ftyp" else { return nil }
        // Walk the top-level boxes to find moov (front or back of file).
        var offset: Int64 = 0
        var moov: (Data, Int64)?
        for _ in 0..<64 where offset + 8 <= total {
            var hdr: Data
            if offset + 16 <= Int64(head.count) {
                hdr = head.subdata(in: Int(offset)..<Int(offset + 16))
            } else {
                guard let (d, _) = await fetch(url, headers: headers, from: offset,
                                                to: min(offset + 15, total - 1)) else { return nil }
                hdr = d
            }
            var size = Int64(u32(hdr, 0))
            let type = fourcc(hdr, 4)
            if size == 1 { size = Int64(u64(hdr, 8)) }
            if size == 0 { size = total - offset }
            guard size >= 8 else { return nil }
            if type == "moov" {
                guard size <= 64 * 1024 * 1024 else { return nil }
                if offset + size <= Int64(head.count) {
                    moov = (head.subdata(in: Int(offset)..<Int(offset + size)), offset)
                } else {
                    guard let (d, _) = await fetch(url, headers: headers, from: offset,
                                                    to: offset + size - 1),
                          Int64(d.count) == size else { return nil }
                    moov = (d, offset)
                }
                break
            }
            offset += size
        }
        guard let (moovData, moovOffset) = moov else { return nil }
        var patches: [Int64] = []
        var unusable = false
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
        func walk(_ start: Int, _ end: Int) {
            var i = start
            while i + 8 <= end {
                var size = Int(u32(moovData, i))
                var hdrLen = 8
                if size == 1 { size = Int(u64(moovData, i + 8)); hdrLen = 16 }
                if size == 0 { size = end - i }
                guard size >= hdrLen, i + size <= end else { return }
                let type = fourcc(moovData, i + 4)
                if containers.contains(type) {
                    walk(i + hdrLen, i + size)
                } else if type == "stsd" {
                    let count = Int(u32(moovData, i + hdrLen + 4))
                    var e = i + hdrLen + 8
                    for _ in 0..<min(count, 16) where e + 8 <= i + size {
                        let eSize = Int(u32(moovData, e))
                        guard eSize >= 8, e + eSize <= i + size else { break }
                        if fourcc(moovData, e + 4) == "hev1" {
                            // VisualSampleEntry fields end 86 bytes in; the
                            // child boxes (hvcC, colr, pasp...) follow.
                            var c = e + 86
                            var hasParams = false
                            while c + 8 <= e + eSize {
                                let cSize = Int(u32(moovData, c))
                                guard cSize >= 8, c + cSize <= e + eSize else { break }
                                if fourcc(moovData, c + 4) == "hvcC", cSize > 8 + 22 {
                                    let b = moovData.startIndex + c + 8 + 22
                                    hasParams = moovData[b] > 0
                                }
                                c += cSize
                            }
                            if hasParams {
                                patches.append(moovOffset + Int64(e + 4))
                            } else {
                                unusable = true
                            }
                        }
                        e += eSize
                    }
                }
                i += size
            }
        }
        walk(8, moovData.count)
        guard !unusable, !patches.isEmpty else { return nil }
        return Probe(contentLength: total, patchOffsets: patches)
    }

    // MARK: Loader

    let queue = DispatchQueue(label: "com.aerio.mp4-hvc-loader")
    private let realURL: URL
    private let headers: [String: String]
    private let probeResult: Probe
    private var session: URLSession!
    /// taskIdentifier -> (loading request, next absolute file offset)
    private var active: [Int: (AVAssetResourceLoadingRequest, Int64)] = [:]
    private static let hvc1 = Array("hvc1".utf8)

    init(realURL: URL, headers: [String: String], probe: Probe) {
        self.realURL = realURL
        self.headers = headers
        self.probeResult = probe
        super.init()
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = queue
        opQueue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: .default,
                             delegate: MP4HEVCTagSessionDelegate(owner: self),
                             delegateQueue: opQueue)
    }

    deinit { session.invalidateAndCancel() }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = probeResult.contentLength
            info.isByteRangeAccessSupported = true
        }
        guard let dr = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let start = dr.currentOffset != 0 ? dr.currentOffset : dr.requestedOffset
        let end: Int64 = dr.requestsAllDataToEndOfResource
            ? probeResult.contentLength - 1
            : min(dr.requestedOffset + Int64(dr.requestedLength), probeResult.contentLength) - 1
        guard end >= start else { loadingRequest.finishLoading(); return true }
        guard let sendHeaders = StreamFetchAuth.headers(headers, url: realURL) else {
            loadingRequest.finishLoading(with: StreamFetchAuth.heldError)
            return true
        }
        var req = URLRequest(url: realURL)
        for (k, v) in sendHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        let task = session.dataTask(with: req)
        active[task.taskIdentifier] = (loadingRequest, start)
        task.resume()
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        session.getAllTasks { [weak self] tasks in
            self?.queue.async {
                guard let self else { return }
                for t in tasks where self.active[t.taskIdentifier]?.0 === loadingRequest {
                    self.active[t.taskIdentifier] = nil
                    t.cancel()
                }
            }
        }
    }

    fileprivate func received(_ data: Data, task: URLSessionDataTask) {
        guard let (request, offset) = active[task.taskIdentifier],
              let dr = request.dataRequest else { return }
        var chunk = data
        let chunkEnd = offset + Int64(data.count)
        for p in probeResult.patchOffsets where p + 4 > offset && p < chunkEnd {
            for k in 0..<4 {
                let abs = p + Int64(k)
                if abs >= offset && abs < chunkEnd {
                    chunk[chunk.startIndex + Int(abs - offset)] = Self.hvc1[k]
                }
            }
        }
        dr.respond(with: chunk)
        active[task.taskIdentifier] = (request, chunkEnd)
    }

    fileprivate func completed(task: URLSessionTask, error: Error?) {
        guard let (request, _) = active.removeValue(forKey: task.taskIdentifier) else { return }
        if (task.response as? HTTPURLResponse)?.statusCode == 401 {
            StreamFetchAuth.note401(task.originalRequest?.allHTTPHeaderFields ?? [:], url: task.originalRequest?.url)
            request.finishLoading(with: StreamFetchAuth.heldError)
            return
        }
        if let error, (error as NSError).code != NSURLErrorCancelled {
            request.finishLoading(with: error)
        } else if error == nil {
            request.finishLoading()
        }
    }
}

/// Weak bridge so the URLSession (which retains its delegate) never keeps
/// the loader alive; the loader invalidates the session in deinit.
private final class MP4HEVCTagSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    weak var owner: MP4HEVCTagLoader?
    init(owner: MP4HEVCTagLoader) { self.owner = owner }

    /// Range reads carry the stream sign-in; a 30x to another host or
    /// port, or from https to http, must not (RedirectAuthPolicy).
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(RedirectAuthPolicy.redirect(request, previous: task.currentRequest, original: task.originalRequest))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner?.received(data, task: dataTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.completed(task: task, error: error)
    }
}

/// GH #93: in-progress server recordings play through the player relay
/// (App/PlayerRelay.swift), which applies DVRPlaylistTransform to every
/// playlist (leading #EXT-X-DISCONTINUITY dropped, start point as
/// #EXT-X-START) and carries the key the recording needs on every segment.
/// Developer A/B switch for the transform: UserDefaults
/// "dvrPlaylistRewriteDisabled" = true (the relay still carries the key).
enum DVRPlaylistRewrite {
    static var disabled: Bool { UserDefaults.standard.bool(forKey: "dvrPlaylistRewriteDisabled") }
}

nonisolated(unsafe) private var mp4HEVCTagLoaderKey: UInt8 = 0

/// Thread-safe scalar slot.
/// Mutable flag with reference semantics for SwiftUI views (see
/// AVPlayerMultiviewTile.resumeFlag).
final class CarPlayResumeFlag {
    var on = false
}

final class DoubleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Double
    init(_ initial: Double) { value = initial }
    func set(_ v: Double) { lock.lock(); value = v; lock.unlock() }
    func get() -> Double { lock.lock(); defer { lock.unlock() }; return value }
}

/// Rolling 30 s wall window of segment closures, shared by every live
/// remuxer and read from the main thread by the playback driver.
///
/// Separates the two shapes of a bad feed, which the starvation
/// timestamp alone cannot tell apart (2026-09-11, atvlogs/s6_85.txt):
/// a BURSTY feed delivers nothing for 5 to 8 s and then hands over two
/// or three segments at once while its AVERAGE rate stays at real time
/// (a bigger hold-back absorbs that), and a SLOW feed delivers below
/// real time (no hold-back can fill a buffer the feed is not filling).
final class FeedRateWindow: @unchecked Sendable {
    private let lock = NSLock()
    private let windowSeconds: TimeInterval = 30
    /// (wall clock of the closure, media seconds it carried, extra wall
    /// time beyond that media length since the previous closure).
    private var samples: [(wall: Date, media: Double, excess: Double)] = []
    private var lastWall: Date?
    private var published = 0
    /// Monotonic media seconds closed since launch (never resets), so the
    /// audio-only pause-to-fill hold can measure how much the local window
    /// grew while AVPlayer sits paused and is not reloading the playlist.
    private var publishedMedia = 0.0

    func record(closeWall: Date, mediaDuration: Double) {
        lock.lock(); defer { lock.unlock() }
        let excess: Double
        if let lastWall { excess = max(0, closeWall.timeIntervalSince(lastWall) - mediaDuration) }
        else { excess = 0 }
        lastWall = closeWall
        samples.append((wall: closeWall, media: mediaDuration, excess: excess))
        published &+= 1
        if mediaDuration.isFinite, mediaDuration > 0 { publishedMedia += mediaDuration }
        let cutoff = closeWall.addingTimeInterval(-windowSeconds)
        while let first = samples.first, first.wall < cutoff { samples.removeFirst() }
    }

    /// Media seconds closed in the window / wall seconds it spans.
    /// Nil until the window covers at least 15 s, so a fresh tune never
    /// looks like a slow feed.
    func rateRatio(_ now: Date = Date()) -> Double? {
        lock.lock(); defer { lock.unlock() }
        guard let first = samples.first, let last = samples.last else { return nil }
        let span = last.wall.timeIntervalSince(first.wall)
        guard span >= 15, span > 0 else { return nil }
        // The first sample bounds the window; its media landed before it.
        let media = samples.dropFirst().reduce(0.0) { $0 + $1.media }
        return media / span
    }

    /// Worst "extra" wall time beyond the media length in the window.
    func worstGap() -> Double {
        lock.lock(); defer { lock.unlock() }
        return samples.reduce(0.0) { max($0, $1.excess) }
    }

    /// Monotonic count of segments closed since launch. Never resets, so
    /// a captured value can be compared later for "did anything arrive".
    func publishedCount() -> Int {
        lock.lock(); defer { lock.unlock() }
        return published
    }

    /// Monotonic media seconds closed since launch. Compare two reads for
    /// "how much media arrived in between".
    func mediaPublished() -> Double {
        lock.lock(); defer { lock.unlock() }
        return publishedMedia
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        samples.removeAll()
        lastWall = nil
    }
}

/// Thread-safe "when did this last happen" slot.
final class TimestampBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date?
    func set(_ date: Date) { lock.lock(); value = date; lock.unlock() }
    func get() -> Date? { lock.lock(); defer { lock.unlock() }; return value }
    func secondsSince(_ now: Date = Date()) -> TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        guard let value else { return nil }
        return now.timeIntervalSince(value)
    }
}

final class TSHLSRemuxer: NSObject, @unchecked Sendable {

    enum RemuxError: Error, CustomStringConvertible {
        case unsupportedCodec(String)
        case ingestFailed(String)
        case serverFailed
        /// jonzey231/AerioTV-Android#159: the live URL was redirected
        /// (Redirect stream profile) and the target answered an HLS
        /// playlist, not MPEG-TS. The host re-tunes `upstreamHLSRedirect`
        /// through direct HLS. The description never carries the URL.
        case upstreamHLS

        var description: String {
            switch self {
            case .unsupportedCodec(let codec): return "unsupported codec: \(codec)"
            case .ingestFailed(let reason):    return "ingest failed: \(reason)"
            case .upstreamHLS:                 return "live redirect answered HLS"
            case .serverFailed:                return "local HLS server failed"
            }
        }
    }

    // MARK: Tunables

    /// Minimum seconds between segment cuts; the actual cut lands on the
    /// FIRST keyframe at or after this much elapsed PTS.
    private let targetSegmentSeconds = 2.0
    /// The phone's own Multiview composite (loopback `/multiview.ts`, the
    /// AirPlay composite tile), not a channel. Round 8 gave it 1 s cuts,
    /// TARGETDURATION 1 and a 4 s hold-back floor; round 9 reverts that
    /// (Logan 2026-10-07 17:00: "lots of stalls" on the 3-tile AirPlay
    /// composite). Device log r10 16:59:12 to 17:02:21: the LAN reservoir
    /// sat at 1 seg / 1.0 s, "LAN reserve released: no segment for 1.0 s"
    /// fired about every 30 s (a 1.03 s cut alone crosses the 1 s
    /// threshold) and each release was followed by 1 to 2 s of
    /// "rebuilding" with the edge held, while TARGETDURATION 1 leaves the
    /// Apple TV only 1.5 s before it treats an unchanged playlist as a
    /// stall (-12888). The composite is back on the proven channel values
    /// (2 s cuts, TARGETDURATION 4, 8 s floor, 12 s hold-back). Kept as a
    /// flag for logging and for a later measured change.
    private let compositeSource: Bool
    /// Startup ramp (2026-08-25 ESPN capture): the 6.15s tune-in was
    /// 1.9s connect + 4s of accumulating readyThreshold 2.0s segments.
    /// The first few segments therefore cut at the first keyframe after
    /// 1.0s instead, halving the accumulation phase wherever the feed's
    /// keyframe cadence is denser than 2s. On a 2s-GOP feed the cuts
    /// still land at 2s and this is a no-op, never a regression.
    private let startupRampSegments = 3
    /// REVERTED to 1.0 on 2026-09-11 after the 17:15 device session.
    /// The 0.0 "cut at the first keyframe after any media" ramp produced
    /// a 1.05 s segment 0 on ESPN2 (session2.txt:381) and CoreMedia
    /// answered -16832 "restarting 1.051000s from end of live playlist;
    /// target duration 2s - stall danger" twice on that item
    /// (session2.txt:398, 400). A segment shorter than the advertised
    /// target duration is its own hazard, so the ramp stays at 1.0: on a
    /// feed with a denser-than-2 s GOP it still halves the accumulation
    /// phase, and on a 2.5 s-GOP feed it is a no-op rather than a risk.
    private let startupSegmentSeconds = 1.0
    /// Segments advertised in the live playlist window. 8 (not 6): the
    /// same capture showed AVPlayer recovers from an upstream delivery
    /// gap by re-buffering deeper behind the edge; a 16s window gives
    /// that recovery room where 12s ran out during a 9.2s feed gap.
    private let liveWindowSegments = 8
    /// Segments retained in memory; old ones beyond this are dropped even
    /// if a slow client might still want them (live TV: it should not).
    private let maxBufferedSegments = 12
    /// A BYTE ceiling (40 MB) was added to this ring on 2026-09-11 and
    /// REVERTED the same day. On Sky Sports Main Event UHD it held the
    /// ring at SEVEN segments instead of twelve ("buffered 7" with 5 to
    /// 7 MB segments, session4.txt 17:48:24-17:48:46), so every segment
    /// the player fetched more than ~25 s behind the edge came off DISK
    /// instead of RAM on a 4K path that was already running 8 to 11 s
    /// behind the live edge and stalling. The memory it saved was never
    /// the thing that killed the app; a count-only ring is what the
    /// delivery path was tuned against.
    /// Channel retention: while this remuxer ingests DETACHED (no tile
    /// playing it), keep only a couple of segments in RAM - the disk
    /// spill holds the window, and a retained UHD channel at 12 in-RAM
    /// segments would be ~350MB of dead weight (jetsam bait on tvOS).
    /// Restored to the full buffer on adoption.
    private var retainedRAMCap: Int?
    /// Catch-up: the upstream killed (or finished) the ingest but the
    /// downloaded window is intact on disk. Marking complete finalizes
    /// the playlist with EXT-X-ENDLIST so AVPlayer treats the window as
    /// a finished VOD - smooth playback to the end, no stale-playlist
    /// escalation - and the tile re-tunes only when the playhead gets
    /// there.
    private var playlistComplete = false
    /// Catch-up: declare the playlist EXT-X-PLAYLIST-TYPE:EVENT
    /// (append-only, nothing ever removed - true under full spill).
    /// Players START event playlists at the BEGINNING, which kills the
    /// join-at-edge -> seek-back-to-zero dance outright (play() was
    /// committing to the edge before the queued zero-seek applied:
    /// double buffering, a frozen edge frame, audio-before-video).
    /// NEVER set for Live Rewind - live joins want the edge.
    var eventPlaylist = false

    func markComplete() {
        queue.async {
            // Close any partial segment so its media is in the window.
            if !self.currentSegment.isEmpty, let start = self.currentStartPTS {
                self.closeSegment(endPTS: start + self.targetSegmentSeconds)
            }
            self.playlistComplete = true
        }
    }

    /// Called by the tile when Dispatcharr confirmed change_stream on this
    /// ingest's channel. The connection is kept as is; this only arms the
    /// demux to expect a new source (an SPS change alone then counts),
    /// keeps the switch gap out of the starvation telemetry, and marks the
    /// switch for the playback driver's hold-back learner.
    /// The URL this ingest is actually reading. Switch Stream observers
    /// match on this, not on a view's item/override URL, which can lag an
    /// in-place tile swap.
    var ingestURL: URL { sourceURL }

    func noteSourceSwitch() {
        let now = Date()
        Self.lastSourceSwitch.set(now)
        switchLock.lock()
        switchNotedAtShared = now
        switchSegmentAtShared = nil
        switchLock.unlock()
        queue.async {
            self.switchExpectedUntil = now.addingTimeInterval(30)
            self.switchAccountingSuppressed = true
            self.switchQuietClosures = 0
            debugLog("[TS-REMUX] switch: change_stream noted; expecting a new source on the same connection")
        }
    }

    enum RetargetResult {
        /// The old ingest is closed and the new one is opening. `firstSeq`
        /// is the sequence number the new source's first segment will get
        /// (the one tagged EXT-X-DISCONTINUITY).
        case started(generation: Int, firstSeq: Int)
        case refused(String)
    }

    /// Fires on the main queue when a segment that opens a new source (a
    /// retarget or a Switch Stream change) is stored, with its seq and the
    /// new source's audio codec as `sourceAudioCodec` names it.
    var onNewSourceStarted: ((_ seq: Int, _ audioCodec: String) -> Void)?

    /// In-place channel flip for an AirPlay receiver (2026-09-27): point
    /// this remuxer's ingest at another channel while the loopback and LAN
    /// listeners, the segment ring, the sequence numbering and every
    /// served playlist URL stay as they are. The old ingest is cancelled
    /// first (release before acquire, the Dispatcharr ordering rule), the
    /// open segment of the old channel is closed, and the demux re-gates
    /// exactly as for a Switch Stream source change: the new channel's
    /// first IDR+SPS opens a segment tagged EXT-X-DISCONTINUITY, so every
    /// playlist (receiver and phone) simply crosses into the new channel.
    /// Refused on the HEVC fMP4 arm (its init segment is per stream),
    /// in-process delivery, catch-up / finished playlists, and before
    /// READY; the caller then re-tunes the classic way.
    /// `delay`: seconds to wait before opening the new ingest (the
    /// flip-back settle for a channel this app released moments ago).
    func retarget(to url: URL, headers newHeaders: [String: String], delay: TimeInterval,
                  completion: @escaping @MainActor (RetargetResult) -> Void) {
        retargetIngest(to: url, headers: newHeaders, delay: delay, reconnect: false, completion: completion)
    }

    /// Ingest reconnect in place (device log 2026-10-04 16:09:45): the
    /// ingest of the SAME channel died (a Wi-Fi blip) while an AirPlay
    /// receiver is served from this remuxer. Same mechanics as a channel
    /// flip in place, on the same URL: the LAN listener, the segment ring
    /// (the receiver's reserve), the sequence numbering and every playlist
    /// URL stay up, and the new connection's first IDR+SPS opens a segment
    /// tagged EXT-X-DISCONTINUITY. Allowed after an ingest error: the error
    /// latch is cleared so a failure of the new connection reports again.
    func reconnectIngestInPlace(completion: @escaping @MainActor (RetargetResult) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(.refused("remuxer gone")) } }
                return
            }
            self.retargetIngest(to: self.sourceURL, headers: self.headers, delay: 0,
                                reconnect: true, completion: completion)
        }
    }

    /// The in-place reconnect is possible on this remuxer right now (live
    /// TS arm, socket delivery, READY, not stopped). Blocks on `queue`
    /// briefly.
    var supportsInPlaceReconnect: Bool {
        queue.sync {
            connLock.lock(); let abandoned = stopRequested; connLock.unlock()
            return !stopped && !abandoned && fmp4 == nil && !inProcessDelivery
                && !eventPlaylist && !playlistComplete && readySignaled
        }
    }

    private func retargetIngest(to url: URL, headers newHeaders: [String: String], delay: TimeInterval,
                                reconnect: Bool,
                                completion: @escaping @MainActor (RetargetResult) -> Void) {
        queue.async { [weak self] in
            func finish(_ r: RetargetResult) {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(r) } }
            }
            guard let self else { finish(.refused("remuxer gone")); return }
            self.connLock.lock(); let abandoned = self.stopRequested; self.connLock.unlock()
            if self.stopped || abandoned || (self.errorSignaled && !reconnect) { finish(.refused("pipeline stopped")); return }
            if self.fmp4 != nil { finish(.refused("HEVC fMP4 arm")); return }
            if self.inProcessDelivery { finish(.refused("in-process delivery")); return }
            if self.eventPlaylist || self.playlistComplete { finish(.refused("event playlist")); return }
            if !self.readySignaled { finish(.refused("not READY yet")); return }
            // Close the outgoing ingest. Its late callbacks are dropped by
            // the session / epoch checks in the delegate.
            self.firstByteLock.lock()
            self.activeSession = nil
            self.ingestEpoch += 1
            self.firstByteArrived = false
            self.connectedAt = nil
            self.lastByteAt = nil
            self.firstByteLock.unlock()
            self.ingestTask?.cancel()
            self.ingestTask = nil
            self.urlSession?.invalidateAndCancel()
            self.urlSession = nil
            self.releaseConnection()
            self.errorStatusCode = nil
            self.errorRetryAfter = nil
            self.errorRetryAfterRaw = nil
            self.errorResponseFailed = false
            self.errorBody = Data()
            if self.silenceReported {
                self.silenceReported = false
                DispatchQueue.main.async { [weak self] in self?.onIngestSilence?(false) }
            }
            // The old channel's open segment closes on its own clock and the
            // demux waits for the new source's IDR+SPS (same path as a
            // Switch Stream change). Then the program is forgotten outright:
            // two channels behind one Dispatcharr often share PIDs and even
            // the PMT bytes, so change detection alone could miss the flip.
            // A reconnect clears the error latch only once it is certain
            // to start: a refused reconnect leaves the failed state as is.
            if reconnect { self.errorSignaled = false }
            self.beginSourceSwitch(reason: reconnect ? "ingest reconnect in place" : "channel flip in place")
            self.resetProgramState()
            self.pmtPID = -1
            self.patPacket = nil
            self.pending = Data()
            self.videoParamsSent = false
            self.videoPTSDeltas.removeAll()
            self.flipGeneration += 1
            let generation = self.flipGeneration
            let firstSeq = self.nextSeq
            self.sourceURL = url
            self.headers = newHeaders
            DispatchQueue.main.async { RemuxMeasuredVideo.shared.reset() }
            debugLog("[TS-REMUX] retarget: \(reconnect ? "ingest reconnected to the same channel" : "ingest moved to a new channel") in place (gen \(generation), next seg \(firstSeq) opens it), listeners and playlist URLs kept\(delay > 0 ? String(format: ", opening after a %.1f s settle", delay) : "")")
            let epoch = self.currentIngestEpoch
            if delay > 0 {
                self.queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.stopped, self.currentIngestEpoch == epoch else { return }
                    self.startIngest()
                }
            } else {
                self.startIngest()
            }
            finish(.started(generation: generation, firstSeq: firstSeq))
        }
    }

    /// Switch Stream watch readout, safe from any thread: whether the
    /// demux is still re-acquiring the new source (PSI re-gate or waiting
    /// for its first IDR), and when the last segment after the most recent
    /// noted switch was stored (nil until one lands).
    var sourceSwitchProgress: (regating: Bool, lastSegmentAt: Date?) {
        switchLock.lock(); defer { switchLock.unlock() }
        return (switchRegatingShared, switchSegmentAtShared)
    }

    private func setRegatingShared(_ on: Bool) {
        switchLock.lock(); switchRegatingShared = on; switchLock.unlock()
    }

    func setRetained(_ on: Bool) {
        queue.async {
            self.retainedRAMCap = on ? 2 : nil
            if on, self.segments.count > 2 {
                self.segments.removeFirst(self.segments.count - 2)
            }
        }
    }
    /// Segments that must exist before `onReady` fires with the playlist
    /// URL. Two keeps startup low; AVPlayer refreshes the playlist as more
    /// land.
    ///
    /// Tried at ONE on 2026-09-11 (review section 1 proposal 3) and
    /// REVERTED the same day: a one-segment live playlist puts AVPlayer at
    /// the end of the playlist with nothing ahead of it, and every tune of
    /// the 17:15 session then froze at pos 0.0 with status playing
    /// (session2.txt:302-347, with CoreMedia -16832 "stall danger" at
    /// :398). The 487 to 1885 ms this was meant to save is not worth a
    /// stream that never starts.
    private let readyThreshold = 2

    // MARK: Callbacks (delivered on the main queue, each at most once)

    var onReady: ((URL) -> Void)?
    var onError: ((RemuxError) -> Void)?
    /// Fires once with the stream's measured geometry / frame rate /
    /// 10-bit flag, from whichever arm is producing. The tile uses it to
    /// set AVDisplayManager.preferredDisplayCriteria: a bare
    /// AVPlayerLayer never triggers a display-mode match on its own
    /// (that is an AVPlayerViewController perk), so without this the
    /// panel stays at the home-screen 4K SDR 60 regardless of content.
    /// Width/height are 0 from the TS arm (it never parses the SPS);
    /// the tile falls back to a nominal geometry there.
    var onVideoParameters: ((_ width: Int, _ height: Int, _ fps: Double, _ is10Bit: Bool) -> Void)?
    /// Main-queue only. True once `onVideoParameters` fired from the
    /// H.264 SPS VUI declaration (8-bit SDR H.264, rate from the stream
    /// headers), set just before the callback runs. The tile uses it to
    /// request the display mode at SPS time instead of after the first
    /// frame, so the HDMI blank overlaps the join buffering
    /// (atv_hz.log 2026-10-04: 8 s frozen start, then a 3 s blank).
    private(set) var videoParamsDeclaredAtSPS = false
    /// Fires once, on the main queue, the moment the upstream delivers
    /// its FIRST byte. The live tile arms a first-byte deadline against
    /// it: a Dispatcharr connection can open and then stay silent for
    /// the whole 30 s URLSession timeout while the server's own health
    /// checks sit behind a 60 s init grace period (s7_86.txt:353-395,
    /// ESPN2 HD at 18:37:12 - zero bytes for 30 s, then a fresh pipeline
    /// silent for another 12 s until the user flipped away).
    var onFirstByte: (() -> Void)?
    /// Live stall signal (Android parity, 2026-09-14). Fires on the main
    /// queue with `true` the moment the ingest has gone
    /// `ingestSilenceThreshold` with no bytes on the wire, and again with
    /// `false` the moment bytes resume. Armed only when
    /// `reportsIngestStall` is set (live tunes); VOD/catch-up/DVR
    /// downloads legitimately go quiet and must never flash a status.
    /// The first-byte window is NOT covered here: an ingest that has
    /// never delivered a byte belongs to the tile's first-byte deadline
    /// and its stream-failover walk.
    var onIngestSilence: ((Bool) -> Void)?
    /// Fires once on the main queue when the upstream CLOSES a live
    /// ingest cleanly (EOF with no error, e.g. the stream was stopped in
    /// Dispatcharr). Before this the live branch of didCompleteWithError
    /// did nothing at all, so a server-side stop was only ever noticed
    /// later by the silence/stale-frame ladder; a closed connection is
    /// proof the upstream is gone, so the consumer re-tunes at once.
    var onIngestClosed: (() -> Void)?
    /// Fires on the main queue once per new LAN peer (its first request on
    /// the LAN listener). CarPlay video logs the head unit's first fetch.
    var onLANFirstRequest: ((String) -> Void)?
    /// Multiview composite (2026-10-06): the raw ingest bytes, on `queue`,
    /// for the phone-side composite's audio. nil when no composite runs.
    fileprivate var ingestTap: ((Data) -> Void)?
    /// Set by live consumers before start(); see onIngestSilence.
    var reportsIngestStall = false
    /// Live ingest request (idle) timeout override, set before start().
    /// A tile that can walk the channel's streams keeps its ingest open
    /// while Dispatcharr swaps the upstream behind it, so URLSession's
    /// 30 s no-bytes timeout must not end that connection mid-walk; the
    /// tile's own silent-start deadline owns the silence instead.
    var ingestRequestTimeout: TimeInterval?
    /// Seconds of dead air that count as a stall (Android parity: the
    /// Android player shows its "Reconnecting" line at 2 s).
    static let ingestSilenceThreshold: Double = 2
    /// True once the upstream has delivered any byte. Readable from any
    /// thread (set on the URLSession delegate queue, read on the main
    /// queue by a tile adopting a WARM ingest, whose first byte can
    /// easily land before the tile mounts and its callback exists).
    var hasReceivedFirstByte: Bool {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return firstByteArrived
    }
    private let firstByteLock = NSLock()
    private var firstByteArrived = false
    /// When the upstream's HTTP response landed (nil until it does), and
    /// the running total of ingested bytes, both readable from any
    /// thread. The tile's loading detail line polls these to tell
    /// "still connecting" from "connected but silent" from "receiving"
    /// while the spinner is up. Kept separate from totalBytesIngested,
    /// which is touched only on the remuxer's own queue.
    var ingestConnectedAt: Date? {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return connectedAt
    }
    var bytesIngested: Int64 {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return ingestedBytes
    }
    /// When the last ingest byte landed, readable from any thread (nil
    /// until the first one does). The tile's silent-start deadline polls
    /// this so it can measure SILENCE rather than elapsed time: a feed
    /// that is crawling in below real time is still alive and must never
    /// be walked away from (Glitzbr 2026-09-15, an over-the-air
    /// HDHomeRun feed that degraded to 0.68 of real time was abandoned
    /// for much worse backups).
    var lastIngestByteAt: Date? {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return lastByteAt
    }
    private var connectedAt: Date?
    private var ingestedBytes: Int64 = 0
    /// When the last ingest byte landed (nil until the first one does).
    /// Written on the URLSession delegate queue under firstByteLock, read
    /// by the silence poll on the remuxer's own queue.
    private var lastByteAt: Date?
    /// Latched state of the silence signal, touched only on `queue`.
    private var silenceReported = false
    /// One clean-close report per ingest, touched only on the delegate queue.
    private var closeReported = false
    /// A non-200 ingest response whose (small) JSON body we are buffering
    /// before failing, plus its Retry-After. Dispatcharr answers every
    /// live-proxy 503 with {"error": "<reason>"}, and that reason is the
    /// difference between "the proxy is still tearing down the previous
    /// session for this channel, the same URL works in a second" and
    /// "the server already tried this channel's streams and has none",
    /// which need opposite recoveries. Only 503 is buffered; every other
    /// status still fails the moment the response head lands. Touched
    /// only on the URLSession delegate queue.
    private var errorStatusCode: Int?
    private var errorRetryAfter: Double?
    /// The 429's Retry-After as sent (seconds or an HTTP date), for the gate.
    private var errorRetryAfterRaw: String?
    /// Set once an HTTP error response has failed this ingest: its task's
    /// completion is not a "clean EOF" (a 429 re-opened at once through the
    /// clean-end reconnect, spending the rate-limit retry).
    private var errorResponseFailed = false
    private var errorBody = Data()

    // MARK: State

    /// The ingest's source. Mutable only for the in-place AirPlay flip
    /// (`retarget`), which points this remuxer at another channel so the
    /// LAN listener and the receiver's playlist URL survive the flip.
    /// Read from any thread (Switch Stream observers match on it).
    private var sourceURL: URL {
        get { sourceLock.lock(); defer { sourceLock.unlock() }; return sourceURLStorage }
        set { sourceLock.lock(); sourceURLStorage = newValue; sourceLock.unlock() }
    }
    private var sourceURLStorage: URL
    private let sourceLock = NSLock()
    /// Upstream host of the ingest (Stream Info SOURCE row); host only,
    /// never the path (XC URLs carry credentials in the path).
    var sourceHost: String? { sourceURL.host }
    /// Touched only on `queue` (startIngest, retarget).
    private var headers: [String: String]
    /// The URLSession of the ingest that is current, and a counter bumped
    /// on every retarget. Delegate callbacks from a cancelled session (a
    /// flip's outgoing channel) can still be in flight; they must never
    /// feed the new source's demux. Both under firstByteLock.
    private var activeSession: URLSession?
    private var ingestEpoch = 0
    /// Retargets done on this remuxer (the flip's generation number).
    private var flipGeneration = 0
    private let queue = DispatchQueue(label: "com.aerio.tsremux")
    private var urlSession: URLSession?

    // MARK: Redirect stream profile (jonzey231/AerioTV-Android#159)

    /// Dispatcharr's Redirect stream profile answers the live URL with a
    /// 302 straight to the provider (live_proxy/views.py
    /// _handle_redirect_stream), and the provider serves whatever it
    /// serves: MPEG-TS, an HLS playlist, or another redirect. Set on the
    /// URLSession delegate queue when a redirect hop happens; the first
    /// bytes after it are sniffed before the demux sees them.
    private var redirectSniffPending = false
    private var redirectSniffBuffer = Data()
    /// A hop of this ingest dropped Dispatcharr's sign-in
    /// (RedirectAuthPolicy: another host or port, or https to http).
    private var redirectDroppedSignIn = false
    private var redirectLandedURL: URL?
    /// Set when a redirected live open answered an HLS playlist: the
    /// landed URL and whether a hop dropped the sign-in (the host then
    /// plays it without Dispatcharr's auth headers). Read on main after
    /// onError.
    private(set) var upstreamHLSRedirect: (url: URL, signInDropped: Bool)?

    enum SniffedContent: String { case ts, hls, unknown }

    /// Classifies the first bytes of a body: 0x47 TS sync, `#EXTM3U`, or neither.
    static func sniffContent(_ data: Data) -> SniffedContent {
        let b = [UInt8](data.prefix(1024))
        var i = 0
        if b.count >= 3, b[0] == 0xEF, b[1] == 0xBB, b[2] == 0xBF { i = 3 }
        while i < b.count, [0x20, 0x0D, 0x0A, 0x09].contains(b[i]) { i += 1 }
        let tag = Array("#EXTM3U".utf8)
        if b.count - i >= tag.count, Array(b[i..<(i + tag.count)]) == tag { return .hls }
        if let first = b.first, first == 0x47 {
            if b.count > 188 { return b[188] == 0x47 ? .ts : .unknown }
            return .ts
        }
        return .unknown
    }
    private var ingestTask: URLSessionDataTask?
    /// LiveConnectionRegistry id of the open ingest (single-connection
    /// invariant). Lock-free reads are fine: written on `queue` in
    /// startIngest, read by stop() on main only to mark it closing.
    private let connLock = NSLock()
    private var connID: UUID?
    /// Set synchronously by stop() (under connLock) so a start() still
    /// queued behind it never opens a connection nobody will use.
    private var stopRequested = false
    /// First-byte marker state (see the didReceive hook). Touched only
    /// from the URLSession delegate queue and startIngest.
    private var ingestStartedAt = Date()
    private var firstByteLogged = false
    private var listener: NWListener?
    private var localPort: UInt16 = 0
    /// In-process delivery: base64 of each RAM-window segment (and the fMP4
    /// init), computed once per segment for the inlined playlist.
    private var deliveryBase64: [Int: String] = [:]
    /// Segments advertised by the inlined playlist. Smaller than the
    /// loopback window: every reload carries the segments themselves
    /// (~1.3 MB per 2 s segment as base64).
    private let inlineWindowSegments = 4
    /// In-process delivery (see HLSDelivery): decided once at init.
    let inProcessDelivery: Bool
    let deliveryID = UUID().uuidString.lowercased()
    private let deliveryNote: String
    private var stopped = false

    // TS demux state
    private var pending = Data()
    private var pmtPID = -1
    private var videoPID = -1
    /// AirPlay HEVC delivery for this session (set by the tile before the
    /// PMT; `.fmp4` is the loopback / Apple path). Touched on `queue`
    /// after `setHEVCArm`.
    private var hevcArm: AirPlayHEVCArm = .fmp4
    /// The TS arm carries HEVC (stream_type 0x24) for an AirPlay receiver.
    private var hevcInTS = false
    private var hevcInTSShared = false
    /// H.264 transcode of the LAN copy (AirPlay, non-Apple receiver that
    /// rejected HEVC in TS). Touched on `queue`.
    private var lanTranscodeStage: TSLANTranscodeStage?
    private var patPacket: Data?
    private var pmtPacket: Data?
    private var codecGatePassed = false
    /// Elementary PIDs the PMT declared as audio, and the first audio
    /// stream type it declared. The TS arm never touches the audio
    /// bytes, but it has to know which PID they ride so a segment cut
    /// never lands INSIDE an audio PES (see heldAudio).
    private var audioPIDs = Set<Int>()
    private var audioStreamType: UInt8 = 0
    /// Audio-only program (GH #90, radio channels: MPEG-TS with an audio
    /// PES and no video). Either the PMT declares no video elementary
    /// stream, or it declares one that carries no packets in the first
    /// 3 s of audio PTS. Segments then open on the primary audio PID's
    /// PES starts (each begins on a frame sync word) and cut on PTS
    /// duration, since there is no keyframe to wait for. Before this the
    /// codec gate never passed on such a PMT, nothing was segmented, and
    /// the tile sat on "Preparing" while the ingest counter climbed.
    private var audioOnly = false
    /// The audio PID that drives audio-only cuts (first audio entry in
    /// the PMT) and its stream type.
    private var primaryAudioPID = -1
    private var primaryAudioType: UInt8 = 0
    /// Video-declared program, start of the session: any video packet
    /// seen yet, and the PTS of the first audio PES, for the 3 s
    /// no-video fallback. PTS rather than wall time: Dispatcharr delivers
    /// in 8 to 9.5 s bursts, so wall time says nothing about media time.
    private var videoPacketSeen = false
    private var firstAudioPTSWithoutVideo: Double = -1
    private let audioOnlyVideoGraceSeconds = 3.0
    /// Wall clock of the first audio PES seen without video. A Dispatcharr
    /// burst can carry 3 s of audio PTS in its first 10 KB before the first
    /// video packet (Apple TV 2026-10-11 22:49: audio-only called 106 ms after
    /// first byte on a 1080p channel), so media time alone is not enough: the
    /// no-video call also needs this much real time to have passed.
    private var firstAudioWallWithoutVideo: Date?
    private let audioOnlyWallFloorSeconds = 4.0
    /// How a PMT that DECLARES a video PID may be called audio-only on this
    /// tune (GH AerioTV#90, SiriusXM channels up to 15 s to start).
    /// Read once in start(); see AudioOnlyStartPolicy for the exact
    /// conditions of each case.
    private var audioOnlyPolicy: AudioOnlyStartPolicy = .unknown
    /// Shorter grace for a channel REMEMBERED audio-only: 2 s of audio PTS
    /// and 1 s of wall time with zero packets on the declared video PID.
    private let rememberedAudioOnlyMediaSeconds = 2.0
    private let rememberedAudioOnlyWallSeconds = 1.0
    /// Video packets arrived after an audio-only call over a PMT that
    /// declares video (reported once per source).
    private var videoAfterAudioOnlyReported = false
    /// Fires on the main queue when the declared video PID starts carrying
    /// packets after this remuxer went audio-only on the remembered or the
    /// 3 s / 4 s path: the tile restarts the tune as a video program.
    /// Not fired for a Radio Mode tune (the user chose audio; Switch to
    /// Video Mode restarts it instead).
    var onVideoAppearedAfterAudioOnly: (() -> Void)?
    /// Memory key for this channel (the ingest URL).
    private var audioOnlyMemoryKey: String { sourceURL.absoluteString }
    /// Audio-only by the 3 s fallback: the PMT still declares a video PID,
    /// so segments lead with a rewritten PMT that drops it.
    private var audioOnlyDroppedVideo = false
    private let audioOnlyLock = NSLock()
    private var audioOnlyShared = false
    /// Thread-safe: the program is being segmented audio-only. Read by
    /// the tile (logo presentation) and its stall watchdog (an
    /// audio-only item legitimately reports presentationSize 0x0).
    var isAudioOnlyProgram: Bool {
        audioOnlyLock.lock(); defer { audioOnlyLock.unlock() }
        return audioOnlyShared
    }
    /// Fires on the main queue when the program turns audio-only (true)
    /// or a later source brings video back (false).
    var onAudioOnlyChanged: ((Bool) -> Void)?
    /// Packets of the audio PES currently in flight, withheld from the
    /// open segment until the PES is complete.
    ///
    /// Why (Logan 2026-09-12, ESPN HD): Dispatcharr's "Web Player (AAC
    /// Audio)" output profile re-muxes with ffmpeg, whose mpegts muxer
    /// accumulates audio up to pes_payload_size (2930 B) before it
    /// writes a PES. Measured on a matching local encode: AAC = one PES
    /// every ~170 ms carrying ~8 ADTS frames across 16 TS packets, with
    /// a NON-ZERO PES_packet_length (~2800); AC-3 off the provider's own
    /// mux = one 32 ms syncframe per PES in 9 packets. Cutting a segment
    /// at a video keyframe used to slice whichever audio PES was in
    /// flight, so every 2.5 s segment ended with a PES whose declared
    /// length never arrives and the next began with an orphan
    /// continuation carrying no PUSI. CoreMedia discards both, which is
    /// ~85-170 ms of AAC missing per segment (audible as audio
    /// "constantly cutting in and out") against <=32 ms of AC-3, and the
    /// resulting stalls are what trained this channel's learned live-edge
    /// hold-back up to 12 s and pushed tune-to-first-frame to 16.7 s.
    /// Holding the PES and carrying it whole into the next segment loses
    /// nothing: TS PIDs are independent streams and the PES keeps its own
    /// PTS.
    private var heldAudio: [Data] = []
    /// Corruption guard: a PES this long is not a PES. ~24 kB of payload,
    /// an order of magnitude past ffmpeg's 2930 B cap.
    private let heldAudioPacketCap = 140
    private var adtsLogged = false
    /// Developer dump of the audio-only segments and playlists served on
    /// the loopback (Settings > Developer > Dump Audio-Only Segments).
    /// Created on the first audio-only segment of a tune; remux queue only.
    private var audioOnlyDumper: AudioOnlySegmentDumper?
    private var adtsSampleRate = 0
    private var lastAudioPESPTS = -1.0
    private var lastAudioPESFrames = 0
    /// Audio-only programs: primary audio PES timestamps come from the
    /// sample count, not the provider (see AudioOnlySampleClock).
    private var audioOnlyClock: AudioOnlySampleClock?
    private var audioGapWarnings = 0
    private var lastAudioGapLogAt = Date.distantPast
    /// Non-nil after the PMT declared HEVC: the fMP4 arm (Apple HLS rule
    /// 1.5 - HEVC only rides fMP4 segments; the TS passthrough below is
    /// the H.264 arm). Bytes route to it INSTEAD of the TS segmenter, the
    /// playlist grows EXT-X-MAP/VERSION 7, and the loopback serves
    /// init.mp4 + .m4s. Audio passes through (AC-3/E-AC-3/AAC), which is
    /// what hands the system pipeline its 5.1/Atmos bitstream.
    private var fmp4: LiveFMP4Remuxer?
    private var fmp4InitSegment: Data?
    /// TS-arm frame-rate measurement: successive video PES PTS deltas.
    /// The median of ~60 access units nails 25/30/50/59.94 without
    /// parsing the SPS.
    private var videoPTSDeltas: [Double] = []
    private var lastVideoAUPTS: Double = -1
    private var videoParamsSent = false

    // MARK: Source switch state (Dispatcharr Switch Stream, 2026-09-15)
    //
    // POST /proxy/ts/change_stream swaps the upstream behind the SAME HTTP
    // TS connection. The new source typically arrives with its own PAT/PMT
    // (different PMT, video and audio PIDs), a new SPS (FHD -> SD), and a
    // PTS / continuity jump. The PSI parsers used to latch the first
    // program forever, so every packet of the new source was dropped while
    // bytes kept flowing (device 16:08:48: 27.8 s with no segment, then
    // -12888). Everything below lets the demux re-acquire the program in
    // place, cut at the new source's first IDR, and tag the playlist with
    // EXT-X-DISCONTINUITY. The connection itself is never touched.
    /// Last PMT content the gate accepted: video PID/type plus the sorted
    /// audio PID/type pairs. A change means a new program.
    private var pmtSignature = ""
    /// Last video PES PTS seen on the TS arm (-1 = none yet).
    private var lastSeenVideoPTS: Double = -1
    /// Last continuity counter seen on the video PID (-1 = none yet).
    private var lastVideoCC = -1
    /// Wall time of the last continuity break or discontinuity_indicator
    /// on the video PID.
    private var lastVideoCCBreakAt = Date.distantPast
    /// Raw bytes of the last SPS seen on the video PID.
    private var lastSPS: [UInt8]?
    /// True from a detected source change until the new source's first
    /// IDR carrying an SPS opens a segment. That segment gets the tag.
    private var awaitingSwitchKeyframe = false
    /// The next stored segment starts a new source: EXT-X-DISCONTINUITY.
    private var nextSegmentDiscontinuity = false
    /// Sequence numbers of every segment that carries the tag. Tiny (one
    /// entry per switch) and never pruned, so the DISCONTINUITY-SEQUENCE
    /// of any window (live RAM, spill, inlined, event) is simply the count
    /// of tagged segments that slid out ahead of that window's first seq.
    private var discontinuitySeqs = Set<Int>()
    /// Set by noteSourceSwitch(): a change_stream was confirmed and the
    /// next source change is expected, so an SPS change alone is enough.
    private var switchExpectedUntil = Date.distantPast
    /// While set, segment closures do not feed the starvation telemetry
    /// (the switch gap is not upstream jitter). Cleared on the first
    /// closure after the discontinuity segment, or after a quiet window.
    private var switchAccountingSuppressed = false
    private var switchQuietClosures = 0
    /// Post-switch reservoir drain deadline (see advancePacedEdge).
    private var pacedDrainUntil: Date?
    /// Normal reservoir the drain pulls back to: two 2 s segments.
    private let pacedDrainReservoirSeconds = 4.0
    /// PTS jumps beyond these are a new source, not B-frame reordering
    /// (reorder is a few frames) or ordinary jitter.
    private let switchPTSJumpForward = 5.0
    private let switchPTSJumpBackward = 2.0
    /// Thread-safe switch progress for the tile's Switch Stream watch:
    /// when the last switch was noted, and when the last segment was
    /// stored after it (nil until one lands).
    private let switchLock = NSLock()
    private var switchNotedAtShared: Date?
    private var switchSegmentAtShared: Date?
    private var switchRegatingShared = false
    /// When ANY live remuxer last saw (or was told about) a source switch.
    /// Read on main by the playback driver so a switch gap never trains
    /// the live-edge hold-back or arms a backward rejoin.
    static let lastSourceSwitch = TimestampBox()

    // Segmenter state
    private var currentSegment = Data()
    private var currentStartPTS: Double?
    private var awaitingFirstKeyframe = true
    private var segments: [(seq: Int, data: Data, duration: Double)] = []
    private var nextSeq = 0
    private var readySignaled = false
    private var errorSignaled = false
    /// Loopback requests logged so far (the first 24 per session).
    private var loggedRequests = 0
    private var lastPollLogAt = Date.distantPast
    private var totalBytesIngested = 0

    // Live Rewind window (task #145): when > 0, every closed segment is
    // also spilled to disk and the playlist advertises the WHOLE spilled
    // window instead of the last `liveWindowSegments`. AVPlayer's own
    // seekableTimeRanges then spans the rewind depth, so native
    // pause/scrub IS the rewind UI. Memory stays bounded by
    // `maxBufferedSegments`; scrubbed-back requests read from disk.
    // Fullscreen single-stream only; multiview tiles pass 0.
    private let rewindWindowSeconds: Double
    private var spillDir: URL?
    private var spilled: [(seq: Int, url: URL, duration: Double)] = []
    /// Byte size of each `spilled` entry, in lockstep (RewindDiskGovernor cap).
    private var spilledBytes: [Int64] = []
    private var spillCreatedMs: Int64 = 0

    init(sourceURL: URL, headers: [String: String], rewindWindowSeconds: Double = 0) {
        self.sourceURLStorage = sourceURL
        self.headers = headers
        self.rewindWindowSeconds = rewindWindowSeconds
        self.compositeSource = sourceURL.host == "127.0.0.1" && sourceURL.path == "/multiview.ts"
        let proxy = HLSDelivery.systemProxyDescription()
        let forced = HLSDelivery.forceInProcessNextStart
        HLSDelivery.forceInProcessNextStart = false
        if HLSDelivery.airPlayRouteActive,
           HLSDelivery.developerForced || proxy != nil || forced {
            // Device log 2026-09-25 16:22:50 / 16:25:12 / 16:26:01: the
            // in-process fallback on an AirPlay route made the tune
            // un-AirPlayable ("LAN delivery unavailable").
            let why = HLSDelivery.developerForced ? "developer override"
                : proxy != nil ? "system proxy" : "previous loopback start never became ready"
            inProcessDelivery = false
            deliveryNote = "loopback (AirPlay route active: in-process fallback for \(why) skipped, the receiver needs the LAN URL)"
        } else if HLSDelivery.developerForced {
            inProcessDelivery = true; deliveryNote = "in-process (developer override)"
        } else if let proxy {
            inProcessDelivery = true; deliveryNote = "in-process (system proxy: \(proxy))"
        } else if forced {
            inProcessDelivery = true; deliveryNote = "in-process (previous loopback start never became ready)"
        } else {
            inProcessDelivery = false; deliveryNote = "loopback (no system proxy)"
        }
        super.init()
    }

    // MARK: Lifecycle

    func start() {
        // New remux session = new source: drop the previous stream's
        // cadence so a channel change cannot leave it on the readouts.
        // Done HERE and not on the player-item swap, because the SPS is
        // parsed before the item exists on this path.
        DispatchQueue.main.async { RemuxMeasuredVideo.shared.reset() }
        let policy = AudioOnlyStartPolicy.current(forKey: audioOnlyMemoryKey)
        queue.async { [weak self] in
            guard let self else { return }
            self.audioOnlyPolicy = policy
            if policy != .unknown {
                debugLog("[TS-REMUX] audio-only start policy: \(policy.logName)")
            }
            if self.rewindWindowSeconds > 0 {
                self.setupSpillDir()
            }
            debugLog("[TS-REMUX] delivery: \(self.deliveryNote)")
            if self.inProcessDelivery {
                HLSResourceLoaderRegistry.shared.register(self, id: self.deliveryID)
                self.localPort = 1   // READY gate: "server ready" marker
            } else {
                self.startServer()
            }
            self.startIngest()
        }
    }

    /// Spill lives under the same LiveRewind root the mpv-path engine
    /// uses, so the retention reaper's stale-directory sweep collects
    /// abandoned sessions (e.g. after a crash) on the next launch.
    private func setupSpillDir() {
        // Same platform split as LiveRewindEngine.rootDir: tvOS denies
        // Application Support writes on device; Caches is the only option.
        #if os(tvOS)
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        #else
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        #endif
        let createdMs = Int64(Date().timeIntervalSince1970 * 1000)
        // Unique even when two remuxers start in the same millisecond.
        let dir = base
            .appendingPathComponent("LiveRewind", isDirectory: true)
            .appendingPathComponent("avp_sess_\(createdMs)_\(deliveryID.prefix(6))", isDirectory: true)
        // Claimed BEFORE the folder exists so a concurrent launch sweep
        // never sees it as an orphan.
        RewindDiskGovernor.shared.claim(dirName: dir.lastPathComponent)
        spillCreatedMs = createdMs
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(values)
            spillDir = dir
            debugLog("[TS-REMUX] rewind spill dir ready (window \(Int(rewindWindowSeconds))s): \(dir.lastPathComponent)")
        } catch {
            // No disk window: degrade to the classic 6-segment live edge.
            spillDir = nil
            RewindDiskGovernor.shared.release(dirName: dir.lastPathComponent)
            debugLog("[TS-REMUX] rewind spill dir FAILED (\(error)); classic live window only")
        }
    }

    /// `completion` runs on the main queue AFTER every teardown step has
    /// executed on the serial queue. The channel-flip path waits on it so
    /// the outgoing upstream is genuinely released before the incoming one
    /// is opened (review 2026-09-11 section 2 proposal 2: session.txt:3497
    /// shows the new ingest starting BEFORE `stopped (ingested 205 MB)`).
    func stop(completion: (@Sendable () -> Void)? = nil) {
        // Synchronous: a new ingest to this channel started right after
        // this call waits for our cancel instead of overlapping it.
        connLock.lock(); stopRequested = true; let closingID = connID; connLock.unlock()
        LiveConnectionRegistry.shared.markClosing(closingID)
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async(execute: completion) }
                return
            }
            defer { if let completion { DispatchQueue.main.async(execute: completion) } }
            self.stopped = true
            NetworkPathLog.shared.removeObserver(self.pathObserver)
            self.pathObserver = nil
            self.ingestTask?.cancel()
            self.urlSession?.invalidateAndCancel()
            self.releaseConnection()
            self.listener?.cancel()
            self.stopLANDeliveryLocked()
            HLSResourceLoaderRegistry.shared.unregister(id: self.deliveryID)
            self.deliveryBase64.removeAll()
            self.segments.removeAll()
            self.currentSegment.removeAll()
            self.segmentCloseWall.removeAll()
            self.segmentTimelineStart.removeAll()
            self.segmentSourceStart.removeAll()
            self.localTimeBase = nil
            // Assign a fresh Data rather than removeAll(): the latter keeps
            // the backing allocation, so a stopped-but-still-retained remuxer
            // would hold its whole dead buffer (Apple #74).
            self.pending = Data()
            self.spilled.removeAll()
            self.spilledBytes.removeAll()
            if let dir = self.spillDir {
                try? FileManager.default.removeItem(at: dir)
                RewindDiskGovernor.shared.release(dirName: dir.lastPathComponent)
                self.spillDir = nil
            }
            debugLog("[TS-REMUX] stopped (ingested \(self.totalBytesIngested / 1_048_576) MB)")
        }
    }

    private func fail(_ error: RemuxError) {
        guard !errorSignaled else { return }
        errorSignaled = true
        debugLog("[TS-REMUX] ERROR: \(error)")
        DispatchQueue.main.async { [weak self] in self?.onError?(error) }
    }

    // MARK: Ingest

    private func releaseConnection() {
        connLock.lock(); let id = connID; connID = nil; connLock.unlock()
        LiveConnectionRegistry.shared.close(id)
    }

    private func startIngest() {
        // Single-connection invariant: a previous ingest to this channel
        // that is being cancelled (warm prewarm dropped, re-tune after an
        // upstream close) must be gone before this one opens.
        // Open ones too: a second ingest to a channel the app already
        // holds waits for the first to go ([SINGLE-CONN] overlap guard).
        LiveConnectionRegistry.shared.waitForRelease(sourceURL, timeout: 3)
        connLock.lock(); let abandoned = stopRequested; connLock.unlock()
        guard !stopped, !abandoned else { return }
        errorResponseFailed = false
        // No stream opens while the server is paused after a 429 (first
        // try, retry, failover, AirPlay re-ingest): fail at once, locally.
        let wait = DispatcharrRequestGate.shared.streamOpenWaitSeconds(sourceURL.absoluteString)
        if wait > 0 {
            let why = DispatcharrRequestGate.shared.pausedReason(DispatcharrRequestGate.serverKey(sourceURL.absoluteString))
            debugLog("[RATE] stream open skipped: server paused after a 429 (\(why.rawValue)), \(wait)s left")
            queue.async { [weak self] in
                self?.fail(.ingestFailed("HTTP 429 | refusal=lockout | wait=\(wait) | why=\(why.rawValue) | paused"))
            }
            return
        }
        // Headers re-read on every open, retry, and reconnect (2026-11-10):
        // a key the silent re-login replaced goes out as its successor, and
        // a key held as rejected never goes out (no request at all).
        let openHeaders: [String: String]
        switch StreamKeyGate.headersForOpen(headers, url: sourceURL.absoluteString) {
        case .send(let h): openHeaders = h
        case .held:
            debugLog("[AUTH] stream open skipped: this API key is held as rejected; waiting for Edit Playlist")
            queue.async { [weak self] in self?.fail(.ingestFailed("HTTP 401 | held")) }
            return
        }
        let config = URLSessionConfiguration.default
        // First-bytes patience (Freyguy, 2026-09-03): a Dispatcharr behind a
        // slow provider can take 20-30 s to deliver the first TS bytes; at
        // 15 s the ingest timed out three times in a row and the user saw
        // "Preparing" then an error while Dispatcharr Stats showed the
        // stream. Honour the Network Timeout setting with a 30 s floor.
        let userTimeout = UserDefaults.standard.double(forKey: "networkTimeout")
        config.timeoutIntervalForRequest = max(30, userTimeout > 0 ? userTimeout : 15, ingestRequestTimeout ?? 0)
        // A live stream never "completes"; rely on data flow.
        config.timeoutIntervalForResource = .infinity
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        urlSession = session
        firstByteLock.lock(); activeSession = session; firstByteLock.unlock()
        var request = URLRequest(url: sourceURL)
        for (key, value) in openHeaders { request.setValue(value, forHTTPHeaderField: key) }
        redirectSniffPending = false
        redirectSniffBuffer.removeAll()
        redirectDroppedSignIn = false
        redirectLandedURL = nil
        upstreamHLSRedirect = nil
        let task = session.dataTask(with: request)
        ingestTask = task
        releaseConnection()
        let newConnID = LiveConnectionRegistry.shared.open(sourceURL, owner: "ts-remux#\(deliveryID.prefix(6))")
        connLock.lock(); connID = newConnID; connLock.unlock()
        ingestStartedAt = Date()
        firstByteLogged = false
        firstByteLock.lock(); lastByteAt = nil; firstByteLock.unlock()
        closeReported = false
        queue.async { [weak self] in
            guard let self else { return }
            self.silenceReported = false
            // One poll loop per remuxer: a retarget starts a second ingest
            // on the same remuxer and must not stack another loop.
            if !self.silencePollArmed {
                self.silencePollArmed = true
                self.scheduleSilenceCheck()
            }
        }
        task.resume()
        TuneTimeline.shared.mark("ingest")
        // New ingest, new window: without this the first closure of a flip
        // measures its gap against the PREVIOUS channel's last segment and
        // poisons worstGap for the next 30 s.
        Self.feedRateWindow.reset()
        debugLog("[TS-REMUX] ingest started (headers: \(headers.keys.sorted().joined(separator: ",")))")
        logIngestNetworkPolicy(config)
    }

    // MARK: Ingest network policy (device log 2026-09-25 17:04)

    private var pathObserver: UUID?

    /// The ingest URLSession is `.default`: cellular, expensive and
    /// constrained access allowed, no waitsForConnectivity, no multipath.
    /// Behavior unchanged; the policy and the current path are logged at
    /// ingest start, and every path change while this ingest runs is
    /// logged, loudly when it leaves Wi-Fi / wired while an AirPlay
    /// receiver is on the route (Wi-Fi Assist moving the ingest to
    /// cellular while the TV stays on Wi-Fi).
    private func logIngestNetworkPolicy(_ config: URLSessionConfiguration) {
        let airPlay = HLSDelivery.airPlayRouteActive
        #if os(iOS)
        let multipath = "\(config.multipathServiceType.rawValue)"
        #else
        let multipath = "n/a"
        #endif
        debugLog("[TS-REMUX] ingest network policy: allowsCellular=\(config.allowsCellularAccess) "
            + "allowsExpensive=\(config.allowsExpensiveNetworkAccess) "
            + "allowsConstrained=\(config.allowsConstrainedNetworkAccess) "
            + "waitsForConnectivity=\(config.waitsForConnectivity) "
            + "multipath=\(multipath) airPlayRoute=\(airPlay); "
            + NetworkPathLog.shared.currentWithPower)
        NetworkPathLog.shared.removeObserver(pathObserver)
        pathObserver = NetworkPathLog.shared.addObserver { [weak self] text in
            guard let self else { return }
            self.queue.async {
                guard !self.stopped else { return }
                let receiver = self.lanListener != nil || HLSDelivery.airPlayRouteActive
                let offLAN = !text.contains("via wifi") && !text.contains("via wired")
                if receiver, offLAN {
                    debugLog("[TS-REMUX] ingest path changed while an AirPlay receiver is served: \(text); "
                        + "the ingest may now ride cellular (Wi-Fi Assist) while the receiver stays on Wi-Fi")
                } else {
                    debugLog("[TS-REMUX] ingest path changed: \(text)")
                }
            }
        }
    }

    // MARK: Ingest silence poll (live "Reconnecting" signal)

    /// Self-rescheduling 0.5 s poll on the remuxer's own queue. Cheap
    /// (one Date compare) and it dies with the remuxer, so no timer
    /// outlives a teardown.
    private var silencePollArmed = false

    private func scheduleSilenceCheck() {
        guard reportsIngestStall, !stopped, !errorSignaled else { silencePollArmed = false; return }
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            guard !self.stopped, !self.errorSignaled else { self.silencePollArmed = false; return }
            self.checkIngestSilence()
            self.scheduleSilenceCheck()
        }
    }

    private func checkIngestSilence() {
        firstByteLock.lock()
        let last = lastByteAt
        firstByteLock.unlock()
        // Nothing has arrived yet: the first-byte deadline owns that window.
        guard let last else { return }
        let gap = Date().timeIntervalSince(last)
        let silent = gap >= Self.ingestSilenceThreshold
        guard silent != silenceReported else { return }
        silenceReported = silent
        if silent {
            debugLog("[TS-REMUX] ingest silent for \(String(format: "%.1f", gap))s (>= \(Int(Self.ingestSilenceThreshold))s); reporting stall")
        } else {
            debugLog("[TS-REMUX] ingest bytes resumed; clearing stall")
        }
        DispatchQueue.main.async { [weak self] in self?.onIngestSilence?(silent) }
    }

    // MARK: TS packet walk

    private func consume(_ data: Data) {
        guard !stopped, !errorSignaled else { return }
        totalBytesIngested += data.count
        if let fmp4 {
            // HEVC arm: the sub-remuxer does its own sync/PSI/PES walk.
            // It re-acquires PAT/PMT from their in-stream repetition, so
            // the partial chunk consumed before the switch costs nothing.
            fmp4.feed(data)
            return
        }
        pending.append(data)

        // Resync to 0x47 if alignment was lost (provider hiccup).
        while pending.count >= 188 {
            if pending[pending.startIndex] != 0x47 {
                if let sync = pending.firstIndex(of: 0x47) {
                    pending.removeSubrange(pending.startIndex..<sync)
                    continue
                } else {
                    pending.removeAll()
                    break
                }
            }
            // Require the NEXT packet to also start with 0x47 (or be the
            // tail) so a stray 0x47 inside payload does not fake a sync.
            if pending.count >= 189, pending[pending.index(pending.startIndex, offsetBy: 188)] != 0x47 {
                pending.removeFirst(1)
                continue
            }
            let packet = pending.prefix(188)
            pending.removeFirst(188)
            handlePacket(Data(packet))
        }

        // Apple #74. Foundation's Data is a __DataStorage reference plus a
        // Range, and removeFirst/removeSubrange at the FRONT only advance the
        // range's lower bound: the tail is never memmoved down and the
        // allocation is never compacted, while append keeps extending the far
        // end. So this buffer retains EVERY byte ever ingested and stays
        // dirty-resident until the remuxer deallocates, even though
        // `pending.count` reads back under 188 on every pass and the
        // "buffered N" segment counter stays honestly pinned at 10. Nothing
        // the app logs could see it.
        //
        // Measured against this exact loop: 218 MB ingested cost +220.1 MB of
        // phys_footprint (1.0096 bytes resident per byte in) with startIndex
        // equal to the total consumed; re-seating holds it at +0.1 MB for the
        // same input and the same packet count. That 1:1 slope is what walked
        // ochaos's Apple TV from ~450 MB to the ~2 GB jetsam ceiling in under
        // an hour on a single channel, and why time-to-crash tracked the
        // channel's bitrate rather than anything the user did.
        //
        // The surviving tail is at most one TS packet, so the copy is free.
        // Placed after the loop so it also covers the `break` out of the
        // resync path above.
        pending = pending.isEmpty ? Data() : Data(pending)
    }

    private func handlePacket(_ p: Data) {
        guard p.count == 188 else { return }
        var p = p
        let pid = (Int(p[1] & 0x1F) << 8) | Int(p[2])
        let pusi = (p[1] & 0x40) != 0

        // Catch-up (event) streams from the archive carry MALFORMED
        // IDR access units: the mux orders them SPS,PPS,AUD,SEI,slice -
        // the AUD sits mid-AU instead of leading it. ffmpeg/mpv shrug;
        // VideoToolbox's AU assembler REFUSES the track (AVFoundation
        // 'Cannot Open' -12430; on HLS the symptom was ~10s of audio
        // before any video). Non-IDR AUs are already conformant
        // (AUD,SEI,slice). Fix = length-preserving byte ROTATION inside
        // the packet: move the AUD block in front of the SPS. Bench-
        // verified: first video frame went from pos 10.3s to 0.00s.
        // Gated to eventPlaylist so the proven live path is untouched,
        // and to PES-start packets: the malformed pattern only occurs at
        // IDR AU starts, which begin a PES - scanning EVERY video packet
        // (~86k/s at line rate) fell behind ingest and ballooned the
        // pending buffer past 1GB (field 2026-08-28: stall at 5s,
        // fp=1061MB, playlist stopped growing).
        if eventPlaylist, pid == videoPID, pusi {
            fixAUDOrder(&p)
        }

        // PSI is watched for the whole session, not just until the first
        // program is found: Switch Stream swaps the source on this same
        // connection and the new mux can carry a different program.
        if pid == 0 {
            parsePAT(p, pusi: pusi)
        } else if pid == pmtPID {
            parsePMT(p, pusi: pusi)
        }

        guard codecGatePassed else { return }

        if audioOnly {
            handleAudioOnlyPacket(p, pid: pid, pusi: pusi)
            return
        }
        if fmp4 == nil, videoPID >= 0, nextSeq == 0, !videoPacketSeen {
            // Audio-only call over a PMT that DECLARES a video PID. The
            // three cases (AudioOnlyStartPolicy) and their exact conditions:
            //  - requested (Radio Mode tune or channel step): the first
            //    audio PES with no video packet seen yet. No video wait.
            //  - remembered (an earlier tune of this channel ended
            //    audio-only and no video was seen since): zero packets on
            //    the video PID while 2 s of audio PTS and 1 s of wall time
            //    passed.
            //  - unknown (every other channel, including every normal video
            //    channel): unchanged, zero video packets over 3 s of audio
            //    PTS AND 4 s of wall time.
            //  - declared (the backend flags the channel radio): same
            //    first-audio-PES cut as requested.
            // Any packet on the video PID before the call ends the window
            // for good (video program, timing exactly as before).
            if pid == videoPID {
                videoPacketSeen = true
                if audioOnlyPolicy == .remembered {
                    AudioOnlyChannelMemory.forget(audioOnlyMemoryKey, reason: "video packets before the audio-only call")
                }
            } else if pid == primaryAudioPID, pusi, let apts = extractPTS(p) {
                if firstAudioPTSWithoutVideo < 0 || apts < firstAudioPTSWithoutVideo
                    || apts - firstAudioPTSWithoutVideo > 30 {
                    // First audio, or a wrap/jump: (re)start the window.
                    firstAudioPTSWithoutVideo = apts
                    firstAudioWallWithoutVideo = Date()
                    if audioOnlyPolicy == .requested || audioOnlyPolicy == .declared {
                        let why = audioOnlyPolicy == .declared ? "declared radio" : "Radio Mode requested"
                        debugLog("[TS-REMUX] audio-only program (\(why)): first audio PES, no video wait (PMT video PID \(videoPID), audio PID \(primaryAudioPID) type \(String(format: "0x%02X", primaryAudioType)))")
                        enterAudioOnly(dropVideoFromPMT: true)
                        handleAudioOnlyPacket(p, pid: pid, pusi: pusi)
                        return
                    }
                } else {
                    let media = apts - firstAudioPTSWithoutVideo
                    let wall = Date().timeIntervalSince(firstAudioWallWithoutVideo ?? Date())
                    if audioOnlyPolicy == .remembered,
                       media >= rememberedAudioOnlyMediaSeconds, wall >= rememberedAudioOnlyWallSeconds {
                        debugLog(String(format: "[TS-REMUX] audio-only program (optimistic): %.1f s audio, no video packets; starting (remembered audio-only channel, PMT video PID %d, wall %.1f s)",
                                        media, videoPID, wall))
                        enterAudioOnly(dropVideoFromPMT: true)
                        handleAudioOnlyPacket(p, pid: pid, pusi: pusi)
                        return
                    }
                    if media >= audioOnlyVideoGraceSeconds, wall >= audioOnlyWallFloorSeconds {
                        debugLog("[TS-REMUX] audio-only program detected: no video packets in \(Int(audioOnlyVideoGraceSeconds)) s (PMT video PID \(videoPID) silent, audio PID \(primaryAudioPID) type \(String(format: "0x%02X", primaryAudioType)))")
                        enterAudioOnly(dropVideoFromPMT: true)
                        handleAudioOnlyPacket(p, pid: pid, pusi: pusi)
                        return
                    }
                }
            }
        }

        if pid == videoPID { noteVideoContinuity(p) }

        // Keyframe-aligned cuts: only video PES starts can open segments.
        if pid == videoPID, pusi {
            if let pts = extractPTS(p) {
                if !videoParamsSent {
                    // FIRST choice: the stream's OWN declared cadence from
                    // the SPS VUI timing info. A measured rate is perturbed
                    // by genpts / nobuffer / discontinuity handling and read
                    // 32fps on a 59.94 feed (Logan 2026-09-11), so the
                    // declaration wins whenever the SPS carries one.
                    if let sps = firstSPSNAL(p), let info = H264SPSTiming.parse(sps) {
                        videoParamsSent = true
                        debugLog("[TS-REMUX] video: declared \(String(format: "%.2f", info.fps))fps \(info.isInterlaced ? "interlaced" : "progressive") (H.264 SPS VUI)")
                        let cb = onVideoParameters
                        let declaredFPS = info.fps
                        let interlaced = info.isInterlaced
                        DispatchQueue.main.async { [weak self] in
                            RemuxMeasuredVideo.shared.note(fps: declaredFPS, declared: true,
                                                           interlaced: interlaced)
                            self?.videoParamsDeclaredAtSPS = true
                            cb?(0, 0, declaredFPS, false)
                        }
                    }
                }
                if !videoParamsSent {
                    if lastVideoAUPTS >= 0 {
                        let d = pts - lastVideoAUPTS
                        if d > 0.005, d < 0.1 { videoPTSDeltas.append(d) }
                    }
                    lastVideoAUPTS = pts
                    // 240 access units (4-10s of video), not 60: a short
                    // window over a feed that is still settling is exactly
                    // what produced the bogus 32fps. Deltas further than 3x
                    // from the median are discontinuities and are dropped
                    // before the median is taken again.
                    if videoPTSDeltas.count >= 240 {
                        videoParamsSent = true
                        let sorted = videoPTSDeltas.sorted()
                        let rough = sorted[sorted.count / 2]
                        let kept = sorted.filter { $0 <= rough * 3 && $0 >= rough / 3 }
                        let median = kept.isEmpty ? rough : kept[kept.count / 2]
                        var fps = median > 0 ? 1.0 / median : 0
                        // Snap to the nearest broadcast rate within 1%.
                        fps = VideoRateStandards.snap(fps)
                        if fps >= 23, fps <= 61 {
                            debugLog("[TS-REMUX] video: measured \(String(format: "%.2f", fps))fps over \(videoPTSDeltas.count) AUs (H.264 arm, no SPS timing)")
                            let cb = onVideoParameters
                            DispatchQueue.main.async { cb?(0, 0, fps, false) }
                        } else {
                            debugLog("[TS-REMUX] video: measured \(String(format: "%.2f", fps))fps implausible; NOT driving display criteria")
                        }
                    }
                }
                let isKeyframe = packetStartsKeyframeAccessUnit(p)
                let sps = isKeyframe ? firstSPSNAL(p) : nil
                if !awaitingFirstKeyframe,
                   let reason = sourceChangeReason(pts: pts, sps: sps) {
                    beginSourceSwitch(reason: reason)
                }
                if let sps {
                    if sps != lastSPS, let pic = H264SPSTiming.picture(sps) { setSourceVideoPicture(pic) }
                    lastSPS = sps
                }
                lastSeenVideoPTS = pts
                if awaitingSwitchKeyframe {
                    // Only an IDR access unit that carries its own SPS (and
                    // so its PPS) may open the first segment of the new
                    // source: anything earlier references parameter sets
                    // the decoder has not seen and renders as garbage.
                    let nals = leadingNALTypes(p, limit: 16)
                    if isKeyframe, nals.contains(hevcInTS ? 33 : 7) {
                        awaitingSwitchKeyframe = false
                        awaitingFirstKeyframe = false
                        setRegatingShared(false)
                        // Segment 0 has nothing before it to be discontinuous with.
                        nextSegmentDiscontinuity = nextSeq > 0
                        beginSegment(at: pts)
                        currentSegmentLeadNALs = nals
                        var spsDesc = ""
                        if let sps, let info = H264SPSTiming.parse(sps) {
                            spsDesc = String(format: ", SPS %.2ffps %@", info.fps,
                                             info.isInterlaced ? "interlaced" : "progressive")
                        }
                        debugLog("[TS-REMUX] switch: new source IDR+SPS at pts \(String(format: "%.3f", pts)) lead=\(nals)\(spsDesc); segment \(nextSeq) tagged EXT-X-DISCONTINUITY")
                    }
                } else if awaitingFirstKeyframe {
                    if isKeyframe {
                        awaitingFirstKeyframe = false
                        beginSegment(at: pts)
                        if nextSeq < 12 { currentSegmentLeadNALs = leadingNALTypes(p) }
                    }
                } else if isKeyframe,
                          let start = currentStartPTS {
                    var elapsed = pts - start
                    let cutAt = nextSeq < startupRampSegments
                        ? startupSegmentSeconds : targetSegmentSeconds
                    // 33-bit PTS wrap (~26.5h) or discontinuity: cut here.
                    if elapsed < 0 { elapsed = cutAt }
                    if elapsed >= cutAt {
                        closeSegment(endPTS: pts)
                        beginSegment(at: pts)
                        if nextSeq < 12 { currentSegmentLeadNALs = leadingNALTypes(p) }
                    }
                }
            }
        }

        guard !awaitingFirstKeyframe else { return }

        // Audio rides a hold buffer so a whole PES always lands in one
        // segment (rationale at the heldAudio declaration).
        if audioPIDs.contains(pid) {
            if pusi {
                flushHeldAudio()
                heldAudio = [p]
            } else if !heldAudio.isEmpty {
                heldAudio.append(p)
                // Never withhold unboundedly: a PES start we missed or a
                // corrupt length would otherwise park audio forever.
                if heldAudio.count >= heldAudioPacketCap { flushHeldAudio() }
            } else {
                // Continuation of a PES that started before this segment
                // opened (or before the PMT was read): pass it through.
                currentSegment.append(p)
            }
            return
        }

        currentSegment.append(p)
    }

    // MARK: Source switch detection

    /// Continuity bookkeeping on the video PID. A counter that skips, or
    /// an adaptation-field discontinuity_indicator, is recorded with its
    /// wall time; on its own it is ordinary packet loss, but together
    /// with a changed SPS it marks a new source.
    private func noteVideoContinuity(_ p: Data) {
        let afc = (p[3] >> 4) & 0x03
        if (afc & 0x02) != 0, p[4] > 0, (p[5] & 0x80) != 0 {
            lastVideoCCBreakAt = Date()
        }
        guard (afc & 0x01) != 0 else { return }
        let cc = Int(p[3] & 0x0F)
        if lastVideoCC >= 0, cc != lastVideoCC, cc != (lastVideoCC + 1) & 0x0F {
            lastVideoCCBreakAt = Date()
        }
        lastVideoCC = cc
    }

    /// Why this video PES start begins a new source, or nil. Two shapes:
    /// a PTS jump far beyond reordering or jitter (never the 33-bit wrap),
    /// or a changed SPS together with a recent continuity break (or with
    /// a change_stream the tile has just confirmed).
    private func sourceChangeReason(pts: Double, sps: [UInt8]?) -> String? {
        if lastSeenVideoPTS >= 0 {
            let delta = pts - lastSeenVideoPTS
            let wrap = 8_589_934_592.0 / 90_000.0
            let wrapped = lastSeenVideoPTS > wrap - 60 && pts < 60
            if !wrapped, delta > switchPTSJumpForward || delta < -switchPTSJumpBackward {
                return String(format: "PTS jump %+.3fs (%.3f -> %.3f)", delta, lastSeenVideoPTS, pts)
            }
        }
        if let sps, let previous = lastSPS, spsDiffers(previous, sps) {
            let now = Date()
            let ccBreak = now.timeIntervalSince(lastVideoCCBreakAt) < 3
            let expected = now < switchExpectedUntil
            if ccBreak || expected {
                return "SPS changed (\(ccBreak ? "continuity break" : "change_stream noted"))"
            }
        }
        return nil
    }

    /// Compare the leading bytes of two SPS NALs. The extracted slices can
    /// be cut short by the TS packet end, so only the common prefix counts
    /// (profile, level, ids and the picture size live in it).
    private func spsDiffers(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        let n = min(16, min(a.count, b.count) - 1)
        guard n >= 4 else { return false }
        return a[0..<n] != b[0..<n]
    }

    /// Close whatever the old source left open and wait for the new
    /// source's first IDR with an SPS. The connection is never touched.
    private func beginSourceSwitch(reason: String) {
        debugLog("[TS-REMUX] switch: source change detected (\(reason)); closing seg \(nextSeq) and waiting for the new source's IDR+SPS")
        Self.lastSourceSwitch.set(Date())
        setRegatingShared(true)
        switchAccountingSuppressed = true
        switchQuietClosures = 0
        if !currentSegment.isEmpty, let start = currentStartPTS {
            flushHeldAudio()
            // End on the old source's own clock: one frame past its last
            // video PES (the new source's PTS says nothing about it).
            let frame = videoPTSDeltas.isEmpty ? 1.0 / 30.0
                : videoPTSDeltas.sorted()[videoPTSDeltas.count / 2]
            let end = lastSeenVideoPTS >= start ? lastSeenVideoPTS + frame : start + targetSegmentSeconds
            closeSegment(endPTS: end)
        }
        heldAudio.removeAll(keepingCapacity: true)
        currentSegment = Data()
        currentStartPTS = nil
        awaitingFirstKeyframe = true
        awaitingSwitchKeyframe = true
        lastSeenVideoPTS = -1
        lastVideoAUPTS = -1
        lastAudioPESPTS = -1
        lastAudioPESFrames = 0
        audioOnlyClock?.requestResync("source switch")
    }

    /// Append the completed audio PES to the open segment and read its
    /// ADTS telemetry on the way past.
    private func flushHeldAudio() {
        guard !heldAudio.isEmpty else { return }
        inspectAudioPES(heldAudio)
        for packet in heldAudio { currentSegment.append(packet) }
        heldAudio.removeAll(keepingCapacity: true)
    }

    /// One-time AAC shape line plus a continuity check on audio PES
    /// timestamps. Reads only; the bytes go out untouched.
    private func inspectAudioPES(_ packets: [Data]) {
        guard audioStreamType == 0x0F, let first = packets.first else { return }
        var es = [UInt8]()
        es.reserveCapacity(packets.count * 184)
        for (index, packet) in packets.enumerated() {
            guard var off = payloadStart(packet) else { continue }
            if index == 0 {
                guard off + 8 < 188,
                      packet[off] == 0x00, packet[off + 1] == 0x00, packet[off + 2] == 0x01
                else { return }
                off += 9 + Int(packet[off + 8])
                guard off < 188 else { return }
            }
            es.append(contentsOf: packet[off..<188])
        }

        var frames = 0
        var profile = 0
        var rate = 0
        var channels = 0
        var i = 0
        while i + 7 <= es.count {
            guard es[i] == 0xFF, (es[i + 1] & 0xF0) == 0xF0 else { i += 1; continue }
            let frameLen = (Int(es[i + 3] & 0x03) << 11)
                | (Int(es[i + 4]) << 3)
                | (Int(es[i + 5]) >> 5)
            guard frameLen > 7, es.count - i >= frameLen else { break }
            if frames == 0 {
                profile = (Int(es[i + 2]) >> 6) + 1
                let freqIndex = (Int(es[i + 2]) >> 2) & 0x0F
                let rates = [96000, 88200, 64000, 48000, 44100, 32000,
                             24000, 22050, 16000, 12000, 11025, 8000, 7350]
                rate = freqIndex < rates.count ? rates[freqIndex] : 0
                channels = ((Int(es[i + 2]) & 0x01) << 2) | (Int(es[i + 3]) >> 6)
            }
            frames += 1
            i += frameLen
        }
        guard frames > 0, rate > 0 else { return }

        if !adtsLogged {
            adtsLogged = true
            adtsSampleRate = rate
            debugLog("[TS-REMUX] AAC: profile=\(profile) sr=\(rate) ch=\(channels) frames/PES=\(frames)")
        }

        // Consecutive PES timestamps must advance by exactly the frames
        // the previous PES carried. A bigger step is missing audio (the
        // symptom that sent us here); a smaller one is an overlap.
        if let pts = extractPTS(first) {
            let frameSeconds = 1024.0 / Double(rate)
            if lastAudioPESPTS >= 0, lastAudioPESFrames > 0 {
                let expected = Double(lastAudioPESFrames) * frameSeconds
                let drift = pts - lastAudioPESPTS - expected
                if abs(drift) > frameSeconds, abs(drift) < 10 {
                    audioGapWarnings += 1
                    let now = Date()
                    if now.timeIntervalSince(lastAudioGapLogAt) > 10 {
                        lastAudioGapLogAt = now
                        debugLog(String(format:
                            "[TS-REMUX] WARNING audio PTS gap %+.0f ms (%.1f frames) at pts %.3f, %d so far",
                            drift * 1000, drift / frameSeconds, pts, audioGapWarnings))
                    }
                }
            }
            lastAudioPESPTS = pts
            lastAudioPESFrames = frames
        }
    }

    /// Rotate a malformed IDR AU's AUD in front of its SPS/PPS, in
    /// place (details at the call site). Both NALs must sit in the same
    /// TS packet - true in practice: the mux emits SPS,PPS,AUD
    /// adjacently at each PES start. A straddling case is skipped
    /// (that one AU stays malformed; VT tolerates isolated ones once
    /// the stream has opened).
    private func fixAUDOrder(_ p: inout Data) {
        guard let off = payloadStart(p), off < p.count else { return }
        var bytes = [UInt8](p)
        func find(_ pattern: [UInt8], from: Int) -> Int? {
            guard bytes.count >= pattern.count, from >= 0 else { return nil }
            var i = from
            while i <= bytes.count - pattern.count {
                if bytes[i] == pattern[0], bytes[i+1] == pattern[1],
                   bytes[i+2] == pattern[2], bytes[i+3] == pattern[3] { return i }
                i += 1
            }
            return nil
        }
        guard let sps = find([0, 0, 1, 0x67], from: off),
              let aud = find([0, 0, 1, 0x09], from: sps + 4) else { return }
        let aStart = (aud > off && bytes[aud - 1] == 0) ? aud - 1 : aud
        let aLen = (aud - aStart) + 5   // startcode(3|4) + type + payload byte
        guard aStart + aLen <= bytes.count else { return }
        let sStart = (sps > off && bytes[sps - 1] == 0) ? sps - 1 : sps
        let audBlock = Array(bytes[aStart..<(aStart + aLen)])
        let midBlock = Array(bytes[sStart..<aStart])
        bytes.replaceSubrange(sStart..<(aStart + aLen), with: audBlock + midBlock)
        p = Data(bytes)
    }

    // MARK: PSI parsing

    private func payloadStart(_ p: Data) -> Int? {
        let afc = (p[3] >> 4) & 0x03
        switch afc {
        case 0x01: return 4                              // payload only
        case 0x03:
            let afLen = Int(p[4])
            let start = 5 + afLen
            return start < 188 ? start : nil             // adaptation + payload
        default: return nil                              // no payload
        }
    }

    private func parsePAT(_ p: Data, pusi: Bool) {
        guard pusi, let base = payloadStart(p), base + 1 < 188 else { return }
        let pointer = Int(p[base])
        let section = base + 1 + pointer
        // table_id 0x00 only: anything else on PID 0 is not a PAT.
        guard section + 8 < 188, p[section] == 0x00 else { return }
        // table_id(1) section_length(2) tsid(2) ver(1) sec(1) last(1) = 8,
        // then program entries of 4 bytes each.
        var offset = section + 8
        while offset + 3 < 188 {
            let programNumber = (Int(p[offset]) << 8) | Int(p[offset + 1])
            let pidValue = (Int(p[offset + 2] & 0x1F) << 8) | Int(p[offset + 3])
            if programNumber != 0 {
                if pmtPID < 0 {
                    pmtPID = pidValue
                    patPacket = p
                    TuneTimeline.shared.mark("PAT")
                    debugLog("[TS-REMUX] PAT: program \(programNumber) -> PMT PID \(pmtPID)")
                } else if pidValue != pmtPID {
                    // Switch Stream: a new mux on the same connection.
                    debugLog("[TS-REMUX] switch: PAT changed, program \(programNumber) -> PMT PID \(pmtPID) -> \(pidValue); re-running the codec gate")
                    if codecGatePassed, fmp4 == nil { beginSourceSwitch(reason: "PAT PMT PID \(pmtPID) -> \(pidValue)") }
                    resetProgramState()
                    pmtPID = pidValue
                    patPacket = p
                } else {
                    patPacket = p
                }
                return
            }
            offset += 4
        }
    }

    /// Forget the program so the next PMT runs the codec gate afresh.
    /// Segments already stored, the playlist, pacing and the connection
    /// all stay; only the demux's view of the program is dropped.
    private func resetProgramState() {
        videoPID = -1
        pmtPacket = nil
        pmtSignature = ""
        codecGatePassed = false
        audioPIDs.removeAll()
        audioStreamType = 0
        setSourceAudioStreamType(0)
        primaryAudioPID = -1
        primaryAudioType = 0
        videoPacketSeen = false
        firstAudioPTSWithoutVideo = -1
        setAudioOnly(false)
        audioOnlyDroppedVideo = false
        videoAfterAudioOnlyReported = false
        if audioOnlyPolicy == .requested { AudioOnlyTuneIntent.shared.setRequestedCutActive(false) }
        lastVideoCC = -1
        lastSPS = nil
        adtsLogged = false
        setRegatingShared(true)
    }

    private func parsePMT(_ p: Data, pusi: Bool) {
        guard pusi, let base = payloadStart(p), base + 1 < 188 else { return }
        let pointer = Int(p[base])
        let section = base + 1 + pointer
        guard section + 12 < 188, p[section] == 0x02 else { return }
        let sectionLength = (Int(p[section + 1] & 0x0F) << 8) | Int(p[section + 2])
        let programInfoLength = (Int(p[section + 10] & 0x0F) << 8) | Int(p[section + 11])
        var offset = section + 12 + programInfoLength
        let sectionEnd = min(section + 3 + sectionLength - 4, 187) // minus CRC32

        var foundVideo: (pid: Int, type: UInt8)?
        var audioTypes: [UInt8] = []
        var foundAudioPIDs = Set<Int>()
        var audioPairs: [String] = []
        var firstAudio: (pid: Int, type: UInt8)?

        while offset + 4 < sectionEnd {
            let streamType = p[offset]
            let esPID = (Int(p[offset + 1] & 0x1F) << 8) | Int(p[offset + 2])
            let esInfoLength = (Int(p[offset + 3] & 0x0F) << 8) | Int(p[offset + 4])
            switch streamType {
            case 0x1B, 0x24, 0x01, 0x02:           // H.264 / HEVC / MPEG-1/2 video
                if foundVideo == nil { foundVideo = (esPID, streamType) }
            case 0x81, 0x87, 0x0F, 0x03, 0x04, 0x11: // AC-3 / E-AC-3 / AAC / MP2 / LATM
                audioTypes.append(streamType)
                foundAudioPIDs.insert(esPID)
                if firstAudio == nil { firstAudio = (esPID, streamType) }
                audioPairs.append("\(esPID):\(streamType)")
            default:
                break
            }
            offset += 5 + esInfoLength
        }

        guard let video = foundVideo else {
            gateAudioOnlyPMT(p, audioTypes: audioTypes, audioPIDs: foundAudioPIDs,
                             audioPairs: audioPairs, firstAudio: firstAudio)
            return
        }
        let signature = "v\(video.pid):\(video.type) a" + audioPairs.sorted().joined(separator: ",")

        if videoPID >= 0 || audioOnly {
            // Program already gated. Same content: just refresh the cached
            // PMT the segments lead with. Different content: a new source.
            if signature == pmtSignature {
                pmtPacket = audioOnlyDroppedVideo ? (pmtDroppingVideo(p) ?? pmtPacket) : p
                return
            }
            // The HEVC arm owns its own demux; a mid-stream change there is
            // its sub-remuxer's to handle.
            guard fmp4 == nil else { return }
            debugLog("[TS-REMUX] switch: PMT changed [\(pmtSignature)] -> [\(signature)]; re-running the codec gate")
            if codecGatePassed { beginSourceSwitch(reason: "PMT content changed") }
            resetProgramState()
        }
        videoPID = video.pid
        pmtPacket = p
        pmtSignature = signature

        // The codec gate, per Apple's HLS authoring rules. H.264 stays on
        // the TS passthrough below; HEVC switches to the fMP4 arm (rule
        // 1.5); MPEG-2 has no decoder on this platform at all.
        if video.type == 0x24, hevcArm == .fmp4 {
            if nextSeq > 0 {
                // A TS playlist cannot turn into an fMP4 one mid-stream.
                // Report it and let the tile's failure handling decide.
                debugLog("[TS-REMUX] switch: new source is HEVC after \(nextSeq) H.264 segments -> codec gate FAILED")
                fail(.unsupportedCodec("HEVC after Switch Stream"))
                return
            }
            startFMP4Pipeline()
            return
        }
        if video.type == 0x24 {
            // AirPlay to a non-Apple receiver (Logan 2026-11-06): HEVC
            // stays in muxed TS on this arm. The phone's own AVPlayer
            // cannot render HEVC from TS segments, but the receiver
            // fetches the LAN playlist itself and the loopback item only
            // holds the route; the tile's watchdog knows (isHEVCInTS).
            // The H.264 transcode arm re-muxes the LAN copy per segment
            // (TSLANTranscodeStage) from these same TS segments.
            hevcInTS = true
            airPlayLock.lock(); hevcInTSShared = true; airPlayLock.unlock()
            debugLog("[TS-REMUX] PMT: HEVC video PID \(video.pid) -> TS arm for the AirPlay receiver (\(hevcArm.label))")
            // The transcode runs from the first segment, in parallel with
            // the handover's publication wait (iPhone 2026-11-06 16:58:
            // started after that wait, it fed 12 s of ring at once, the
            // encoder dropped 168 frames, and the copies added 2 s to a
            // 9 s handover).
            if hevcArm == .h264Transcode { startLANTranscodeStage(prefillSegments: 0) }
        } else if video.type != 0x1B {
            fail(.unsupportedCodec("MPEG-2 video"))
            return
        }
        if audioTypes.contains(where: { $0 == 0x03 || $0 == 0x04 }) {
            fail(.unsupportedCodec("MP2 audio"))
            return
        }
        codecGatePassed = true
        audioPIDs = foundAudioPIDs
        audioStreamType = audioTypes.first ?? 0
        primaryAudioPID = firstAudio?.pid ?? -1
        primaryAudioType = firstAudio?.type ?? 0
        setSourceAudioStreamType(audioStreamType)
        let audioDesc = audioTypes.map { String(format: "0x%02X", $0) }.joined(separator: ",")
        debugLog("[TS-REMUX] PMT: \(hevcInTS ? "HEVC" : "H.264") video PID \(videoPID), audio types [\(audioDesc)] -> codec gate PASSED")
    }

    // MARK: Audio-only programs (GH #90)

    private func setAudioOnly(_ on: Bool) {
        audioOnlyLock.lock()
        let changed = audioOnlyShared != on
        audioOnlyShared = on
        audioOnlyLock.unlock()
        audioOnly = on
        if on { prepareLANCardIfNeeded() } else { lanCardStage = nil; lanCardAU = nil }
        guard changed else { return }
        let cb = onAudioOnlyChanged
        DispatchQueue.main.async { cb?(on) }
    }

    /// PMT with audio and no video elementary stream: gate it as an
    /// audio-only program. Change detection mirrors the video path.
    private func gateAudioOnlyPMT(_ p: Data, audioTypes: [UInt8], audioPIDs found: Set<Int>,
                                  audioPairs: [String],
                                  firstAudio: (pid: Int, type: UInt8)?) {
        guard let firstAudio else { return }
        let signature = "a" + audioPairs.sorted().joined(separator: ",")
        if videoPID >= 0 || audioOnly {
            if signature == pmtSignature {
                pmtPacket = p
                return
            }
            guard fmp4 == nil else { return }
            debugLog("[TS-REMUX] switch: PMT changed [\(pmtSignature)] -> [\(signature)]; re-running the codec gate")
            if codecGatePassed { beginSourceSwitch(reason: "PMT content changed") }
            resetProgramState()
        }
        if fmp4 != nil {
            // An fMP4 (HEVC) playlist cannot turn into an audio TS one.
            debugLog("[TS-REMUX] switch: new source is audio-only on the fMP4 arm -> codec gate FAILED")
            fail(.unsupportedCodec("audio-only after HEVC"))
            return
        }
        pmtPacket = p
        pmtSignature = signature
        codecGatePassed = true
        audioPIDs = found
        audioStreamType = audioTypes.first ?? 0
        primaryAudioPID = firstAudio.pid
        primaryAudioType = firstAudio.type
        setSourceAudioStreamType(audioStreamType)
        let audioDesc = audioTypes.map { String(format: "0x%02X", $0) }.joined(separator: ",")
        debugLog("[TS-REMUX] audio-only program detected: no video PID in PMT (audio types [\(audioDesc)], primary PID \(primaryAudioPID)) -> codec gate PASSED, cutting on audio PES boundaries every \(String(format: "%.1f", targetSegmentSeconds)) s")
        enterAudioOnly(dropVideoFromPMT: false)
    }

    /// Switch the TS arm to audio-only cutting. With `dropVideoFromPMT`
    /// (the 3 s fallback) the cached PMT is rewritten without the silent
    /// video entry so AVPlayer does not wait on a track that never comes.
    private func enterAudioOnly(dropVideoFromPMT: Bool) {
        if dropVideoFromPMT, let pmt = pmtPacket {
            if let rewritten = pmtDroppingVideo(pmt) {
                pmtPacket = rewritten
                audioOnlyDroppedVideo = true
            } else {
                debugLog("[TS-REMUX] audio-only: could not rewrite the PMT without its video entry; serving it as sent")
            }
        }
        // Nothing has been segmented yet on this source: a video
        // keyframe never arrived. Drop anything a video path buffered.
        heldAudio.removeAll(keepingCapacity: true)
        currentSegment = Data()
        currentStartPTS = nil
        awaitingFirstKeyframe = true
        if audioOnlyClock == nil {
            audioOnlyClock = AudioOnlySampleClock(streamType: primaryAudioType, primaryPID: primaryAudioPID)
            audioOnlyClock?.requestResync(nil)
        } else {
            audioOnlyClock?.streamType = primaryAudioType
            audioOnlyClock?.primaryPID = primaryAudioPID
            audioOnlyClock?.requestResync("source switch")
        }
        setAudioOnly(true)
        TuneTimeline.shared.markAudioOnly()
        if audioOnlyPolicy == .requested {
            // No evidence about the channel: the user asked for audio.
            // Switch to Video Mode restarts a PMT that declares video.
            if dropVideoFromPMT { AudioOnlyTuneIntent.shared.setRequestedCutActive(true) }
        } else if audioOnlyPolicy != .declared {
            // A declared radio channel is known from the backend flag; it
            // never writes the per-URL memory unflagged channels rely on.
            AudioOnlyChannelMemory.remember(audioOnlyMemoryKey)
        }
    }

    /// Audio-only demux: the primary audio PID's PES starts (on a frame
    /// sync word) open and cut segments; every packet still rides the
    /// heldAudio buffer so a PES never splits across a cut.
    private func handleAudioOnlyPacket(_ p: Data, pid: Int, pusi: Bool) {
        // The silent video PID and in-stream PMT repeats (which may still
        // declare it) stay out; each segment leads with the cached PMT.
        if videoPID >= 0, pid == videoPID, !videoAfterAudioOnlyReported {
            // The declared video PID woke up after the audio-only call.
            videoAfterAudioOnlyReported = true
            if audioOnlyPolicy == .declared {
                DeclaredRadioChannels.shared.noteVideoSeen(audioOnlyMemoryKey)
            } else {
                AudioOnlyChannelMemory.forget(audioOnlyMemoryKey, reason: "video appeared after the audio-only call")
            }
            if audioOnlyPolicy == .requested {
                debugLog("[TS-REMUX] video packets on PID \(videoPID) during a Radio Mode audio-only tune; Switch to Video Mode restarts as video")
            } else {
                debugLog("[TS-REMUX] video appeared after optimistic audio-only start; restarting as video (policy \(audioOnlyPolicy.logName), PID \(videoPID))")
                let cb = onVideoAppearedAfterAudioOnly
                DispatchQueue.main.async { cb?() }
            }
        }
        if pid == videoPID || pid == pmtPID || pid == 0 { return }
        var p = p
        if pid == primaryAudioPID, let clocked = audioOnlyClock?.process(p) {
            // PTS/DTS restamped from the sample clock; every cut and
            // EXTINF below reads the rewritten value. PCR stays as sent.
            p = clocked.packet
            for line in clocked.logs { debugLog(line) }
        }
        if pid == primaryAudioPID, pusi, let pts = extractPTS(p), audioPESStartsOnSync(p) {
            // Completes the previous PES into the segment it belongs to.
            flushHeldAudio()
            if awaitingFirstKeyframe {
                awaitingFirstKeyframe = false
                if awaitingSwitchKeyframe {
                    awaitingSwitchKeyframe = false
                    setRegatingShared(false)
                    nextSegmentDiscontinuity = nextSeq > 0
                }
                beginSegment(at: pts)
                currentSegmentLeadNALs = []
                startAudioOnlyDumpIfEnabled(firstPTS: pts)
                debugLog("[TS-REMUX] audio-only: first audio segment \(nextSeq) opened at pts \(String(format: "%.3f", pts)) (PID \(primaryAudioPID), type \(String(format: "0x%02X", primaryAudioType)))")
            } else if let start = currentStartPTS {
                var elapsed = pts - start
                // 33-bit PTS wrap or a discontinuity: cut here.
                if elapsed < 0 || elapsed > 30 { elapsed = targetSegmentSeconds }
                if elapsed >= targetSegmentSeconds {
                    closeSegment(endPTS: start + elapsed)
                    beginSegment(at: pts)
                }
            }
            heldAudio = [p]
            return
        }
        guard !awaitingFirstKeyframe else { return }
        if audioPIDs.contains(pid) {
            if pusi {
                flushHeldAudio()
                heldAudio = [p]
            } else if !heldAudio.isEmpty {
                heldAudio.append(p)
                if heldAudio.count >= heldAudioPacketCap { flushHeldAudio() }
            } else {
                currentSegment.append(p)
            }
            return
        }
        currentSegment.append(p)
    }

    /// Does this PES-start packet's payload begin on an audio frame sync
    /// word for the primary stream type (ADTS, AC-3/E-AC-3, MPEG audio,
    /// LATM)? Cuts only land there, so a segment never opens mid-frame.
    /// An unknown type, or a header too long to see the payload in this
    /// packet, is accepted (the PES start itself is the boundary).
    private func audioPESStartsOnSync(_ p: Data) -> Bool {
        guard let base = payloadStart(p), base + 9 < 188 else { return false }
        let es = base + 9 + Int(p[base + 8])
        guard es + 1 < 188 else { return true }
        let b0 = p[es], b1 = p[es + 1]
        switch primaryAudioType {
        case 0x0F: return b0 == 0xFF && (b1 & 0xF0) == 0xF0          // ADTS
        case 0x81, 0x87: return b0 == 0x0B && b1 == 0x77             // AC-3 / E-AC-3
        case 0x03, 0x04: return b0 == 0xFF && (b1 & 0xE0) == 0xE0    // MPEG audio
        case 0x11: return b0 == 0x56 && (b1 & 0xE0) == 0xE0          // LATM/LOAS
        default: return true
        }
    }

    /// The PMT packet with its video elementary-stream entry removed
    /// (PCR_PID moved to the primary audio PID when it pointed at the
    /// video) and the CRC recomputed. Nil when the section does not fit
    /// the single packet this demux reads it from.
    private func pmtDroppingVideo(_ p: Data) -> Data? {
        guard let base = payloadStart(p), base + 1 < 188 else { return nil }
        var b = [UInt8](p)
        let section = base + 1 + Int(b[base])
        guard section + 12 < 188, b[section] == 0x02 else { return nil }
        let sectionLength = (Int(b[section + 1] & 0x0F) << 8) | Int(b[section + 2])
        let end = section + 3 + sectionLength           // one past the CRC
        guard end <= 188, sectionLength >= 13 else { return nil }
        let programInfoLength = (Int(b[section + 10] & 0x0F) << 8) | Int(b[section + 11])
        var offset = section + 12 + programInfoLength
        var kept = [UInt8]()
        var removed = false
        while offset + 4 < end - 4 {
            let type = b[offset]
            let esPID = (Int(b[offset + 1] & 0x1F) << 8) | Int(b[offset + 2])
            let infoLen = (Int(b[offset + 3] & 0x0F) << 8) | Int(b[offset + 4])
            let next = offset + 5 + infoLen
            guard next <= end - 4 else { return nil }
            if esPID == videoPID, [0x1B, 0x24, 0x01, 0x02].contains(type) {
                removed = true
            } else {
                kept.append(contentsOf: b[offset..<next])
            }
            offset = next
        }
        guard removed else { return nil }
        let pcrPID = (Int(b[section + 8] & 0x1F) << 8) | Int(b[section + 9])
        if pcrPID == videoPID, primaryAudioPID >= 0 {
            b[section + 8] = (b[section + 8] & 0xE0) | UInt8((primaryAudioPID >> 8) & 0x1F)
            b[section + 9] = UInt8(primaryAudioPID & 0xFF)
        }
        let esStart = section + 12 + programInfoLength
        var out = Array(b[0..<esStart]) + kept
        let newSectionLength = out.count - (section + 3) + 4
        out[section + 1] = (out[section + 1] & 0xF0) | UInt8((newSectionLength >> 8) & 0x0F)
        out[section + 2] = UInt8(newSectionLength & 0xFF)
        let crc = Self.crc32MPEG2(out[section..<out.count])
        out.append(UInt8((crc >> 24) & 0xFF)); out.append(UInt8((crc >> 16) & 0xFF))
        out.append(UInt8((crc >> 8) & 0xFF)); out.append(UInt8(crc & 0xFF))
        while out.count < 188 { out.append(0xFF) }
        return Data(out)
    }

    /// CRC-32/MPEG-2 (poly 0x04C11DB7, init 0xFFFFFFFF, no reflection,
    /// no final XOR), as PSI sections use.
    static func crc32MPEG2<C: Collection>(_ bytes: C) -> UInt32 where C.Element == UInt8 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            crc ^= UInt32(byte) << 24
            for _ in 0..<8 {
                crc = (crc & 0x8000_0000) != 0 ? (crc << 1) ^ 0x04C1_1DB7 : crc << 1
            }
        }
        return crc
    }

    // MARK: PES / NAL inspection

    /// PTS (seconds) from a PES header at the start of this packet's
    /// payload, when present.
    private func extractPTS(_ p: Data) -> Double? {
        guard let base = payloadStart(p), base + 13 < 188 else { return nil }
        // PES start code 00 00 01
        guard p[base] == 0x00, p[base + 1] == 0x00, p[base + 2] == 0x01 else { return nil }
        let flags = p[base + 7]
        guard (flags & 0x80) != 0 else { return nil }    // PTS present
        let b0 = UInt64(p[base + 9]), b1 = UInt64(p[base + 10]), b2 = UInt64(p[base + 11])
        let b3 = UInt64(p[base + 12]), b4 = UInt64(p[base + 13])
        let pts: UInt64 = ((b0 >> 1) & 0x07) << 30
            | b1 << 22
            | ((b2 >> 1) & 0x7F) << 15
            | b3 << 7
            | (b4 >> 1)
        return Double(pts) / 90_000.0
    }

    /// Does this PUSI packet's payload open a keyframe access unit? Scans
    /// the visible NAL start codes for SPS (7) or IDR (5); encoders emit
    /// SPS/PPS immediately before each IDR, so SPS in the first packet is
    /// a reliable keyframe marker even when the IDR NAL itself starts in
    /// a later packet of the same PES.
    private func packetStartsKeyframeAccessUnit(_ p: Data) -> Bool {
        guard let base = payloadStart(p), base + 9 < 188 else { return false }
        let headerLen = Int(p[base + 8])
        var i = base + 9 + headerLen
        let end = 188 - 4
        while i < end {
            if p[i] == 0x00, p[i + 1] == 0x00 {
                var nalStart = -1
                if p[i + 2] == 0x01 { nalStart = i + 3 }
                else if p[i + 2] == 0x00, i + 3 < end, p[i + 3] == 0x01 { nalStart = i + 4 }
                if nalStart > 0, nalStart < 188 {
                    if hevcInTS {
                        // IRAP (16...23) or VPS / SPS ahead of one.
                        let t = (p[nalStart] >> 1) & 0x3F
                        if (16...23).contains(t) || t == 32 || t == 33 { return true }
                    } else {
                        let nalType = p[nalStart] & 0x1F
                        if nalType == 5 || nalType == 7 { return true }
                    }
                    i = nalStart
                    continue
                }
            }
            i += 1
        }
        return false
    }

    // MARK: Segmenter

    private func beginSegment(at pts: Double) {
        currentSegment = Data()
        // Every segment must lead with PAT + PMT so a client can join at
        // any segment. The cached packets carry stale continuity counters;
        // AVPlayer tolerates that on PSI PIDs.
        if let pat = patPacket { currentSegment.append(pat) }
        if let pmt = pmtPacket { currentSegment.append(pmt) }
        // heldAudio is deliberately NOT flushed here: an audio PES still
        // in flight when the cut landed belongs whole to THIS segment,
        // and flushes into it as soon as its last packet arrives.
        currentStartPTS = pts
    }

    /// Switch this remuxer into fMP4 mode for an HEVC mux. Storage,
    /// playlist window, READY gating, ramp, spill and jitter telemetry
    /// are all shared with the TS arm; only production differs.
    private func startFMP4Pipeline() {
        guard fmp4 == nil else { return }
        let mux = LiveFMP4Remuxer(
            targetSegmentSeconds: targetSegmentSeconds,
            rampSegmentSeconds: startupSegmentSeconds,
            rampSegments: startupRampSegments,
            log: { debugLog("[TS-REMUX] \($0)") })
        mux.onPMT = { desc in
            debugLog("[TS-REMUX] PMT: \(desc) -> fMP4 arm ENGAGED")
        }
        mux.onInitSegment = { [weak self] data in
            self?.fmp4InitSegment = data
        }
        mux.onMediaSegment = { [weak self] data, duration in
            self?.storeSegment(data: data, duration: duration)
        }
        mux.onError = { [weak self] error in
            self?.fail(.unsupportedCodec(error.codecName))
        }
        mux.onVideoParameters = { [weak self] w, h, fps, tenBit in
            let cb = self?.onVideoParameters
            DispatchQueue.main.async {
                // The remuxer MEASURES the cadence off frame timestamps.
                // fMP4 built here carries no nominal frame rate, so the
                // AVPlayer driver has nothing else to report until frames
                // render; park it where the driver can pick it up
                // (Logan 2026-09-11: badge showed a resolution and no fps).
                RemuxMeasuredVideo.shared.note(fps: VideoRateStandards.snap(fps))
                cb?(w, h, fps, tenBit)
            }
        }
        fmp4 = mux
        airPlayLock.lock(); fmp4ArmShared = true; airPlayLock.unlock()
        codecGatePassed = true
        // Bytes already sitting in the TS arm's buffer belong to the new
        // arm; hand them over before the next network chunk arrives.
        if !pending.isEmpty {
            mux.feed(Data(pending))
            pending.removeAll()
        }
    }

    private func closeSegment(endPTS: Double) {
        guard let start = currentStartPTS, !currentSegment.isEmpty else { return }
        var duration = endPTS - start
        if duration <= 0 || duration > 10 { duration = targetSegmentSeconds }
        if nextSeq < 12 {
            // Startup detail for the next unexplained "never became ready"
            // (2026-09-09): where each early segment starts, how long it
            // really is, and what its first video access unit opens with.
            debugLog("[TS-REMUX] seg \(nextSeq) start=\(String(format: "%.3f", start)) end=\(String(format: "%.3f", endPTS)) dur=\(String(format: "%.3f", duration)) bytes=\(currentSegment.count) lead=\(currentSegmentLeadNALs)")
        }
        if audioOnly, let dumper = audioOnlyDumper {
            dumper.note(String(format: "seg %05d start_pts=%.6f end_pts=%.6f dur=%.6f bytes=%d%@",
                               nextSeq, start, endPTS, duration, currentSegment.count,
                               nextSegmentDiscontinuity ? " discontinuity" : ""))
        }
        storeSegment(data: currentSegment, duration: duration)
    }

    /// Opens the developer dump for this tune when the toggle is on.
    private func startAudioOnlyDumpIfEnabled(firstPTS: Double) {
        guard AudioOnlySegmentDumper.enabled else { return }
        if let dumper = audioOnlyDumper {
            dumper.note(String(format: "audio-only re-gated at pts %.6f (source switch), PID %d type 0x%02X, PMT %@",
                               firstPTS, primaryAudioPID, primaryAudioType, pmtPacket.map(Self.hex) ?? "none"))
            return
        }
        let label = sourceURL.pathComponents.filter { $0 != "/" }.suffix(2).joined(separator: "_")
        guard let dumper = AudioOnlySegmentDumper(channel: label.isEmpty ? "channel" : label) else { return }
        audioOnlyDumper = dumper
        debugLog("[TS-REMUX] dump: \(dumper.path)")
        var lines = [
            "source: \(sourceURL.host ?? "")\(sourceURL.path)",
            String(format: "audio PID %d (0x%04X), stream type 0x%02X, PMT PID %d, droppedVideo=%@",
                   primaryAudioPID, primaryAudioPID, primaryAudioType, pmtPID,
                   audioOnlyDroppedVideo ? "yes" : "no"),
            "PAT: \(patPacket.map(Self.hex) ?? "none")",
            "PMT (as served): \(pmtPacket.map(Self.hex) ?? "none")",
            String(format: "first segment opens at pts %.6f, target %.1f s", firstPTS, targetSegmentSeconds)
        ]
        if audioOnlyDroppedVideo { lines.insert("PMT rewritten without the video entry", at: 3) }
        dumper.note(lines.joined(separator: "\n"))
    }

    private static func hex(_ d: Data) -> String {
        d.map { String(format: "%02x", $0) }.joined()
    }

    /// NAL types (in order) of the first video PES in the open segment,
    /// captured when the segment begins. Logging only.
    private var currentSegmentLeadNALs: [Int] = []

    /// The first SPS (NAL type 7) inside this 188-byte packet's PES
    /// payload, start code stripped. Nil when the packet carries none, or
    /// when the SPS continues into the next packet - the caller simply
    /// tries again on the next PES start rather than reassembling.
    private func firstSPSNAL(_ p: Data) -> [UInt8]? {
        guard let base = payloadStart(p), base + 9 < 188 else { return nil }
        var i = base + 9 + Int(p[base + 8])
        let end = 188 - 4
        while i < end {
            if p[i] == 0x00, p[i + 1] == 0x00 {
                var nalStart = -1
                if p[i + 2] == 0x01 { nalStart = i + 3 }
                else if p[i + 2] == 0x00, i + 3 < end, p[i + 3] == 0x01 { nalStart = i + 4 }
                if nalStart > 0, nalStart < 188 {
                    if (p[nalStart] & 0x1F) == 7 {
                        // Run to the next start code, or the packet end.
                        var j = nalStart + 1
                        while j < 188 - 3 {
                            if p[j] == 0x00, p[j + 1] == 0x00,
                               (p[j + 2] == 0x01 || (p[j + 2] == 0x00 && p[j + 3] == 0x01)) {
                                break
                            }
                            j += 1
                        }
                        let slice = Array(p[nalStart..<min(j + 1, 188)])
                        return slice.count > 8 ? slice : nil
                    }
                    i = nalStart
                    continue
                }
            }
            i += 1
        }
        return nil
    }

    private func leadingNALTypes(_ p: Data, limit: Int = 6) -> [Int] {
        guard let base = payloadStart(p), base + 9 < 188 else { return [] }
        var i = base + 9 + Int(p[base + 8])
        var out: [Int] = []
        let end = 188 - 4
        while i < end, out.count < limit {
            if p[i] == 0x00, p[i + 1] == 0x00 {
                var nalStart = -1
                if p[i + 2] == 0x01 { nalStart = i + 3 }
                else if p[i + 2] == 0x00, i + 3 < end, p[i + 3] == 0x01 { nalStart = i + 4 }
                if nalStart > 0, nalStart < 188 {
                    out.append(hevcInTS ? Int((p[nalStart] >> 1) & 0x3F) : Int(p[nalStart] & 0x1F))
                    i = nalStart
                    continue
                }
            }
            i += 1
        }
        return out
    }

    /// Shared segment store for BOTH arms (TS passthrough and fMP4):
    /// window buffering, rewind spill, READY gating, and the feed-jitter
    /// telemetry all behave identically regardless of who produced the
    /// bytes.
    private func storeSegment(data: Data, duration: Double) {
        // Upstream delivery jitter telemetry (2026-08-25 capture: 174 of
        // 940 closures arrived >2.6s apart, worst 9.2s, and the two
        // AVPlayer stalls line up with the worst gaps). Wall-clock gap
        // between closures minus the media duration ~= feed starvation.
        let nowWall = Date()
        let isDiscontinuity = nextSegmentDiscontinuity
        nextSegmentDiscontinuity = false
        if isDiscontinuity {
            discontinuitySeqs.insert(nextSeq)
            // The first segment of the new source is live media again:
            // drain whatever the switch left in the paced reservoir back
            // to the normal target for the next 20 s (see advancePacedEdge).
            pacedDrainUntil = nowWall.addingTimeInterval(20)
            Self.lastSourceSwitch.set(nowWall)
        }
        if switchAccountingSuppressed {
            // The switch gap is not upstream jitter: keep it out of the
            // rate window, the worst-gap figure and lastFeedStarvation, or
            // the hold-back learner and the resume gate train on it. The
            // window restarts at the first closure after the new source's
            // first segment, or after three closures when a noted
            // change_stream never showed a detectable change.
            switchQuietClosures = isDiscontinuity ? 0 : switchQuietClosures + 1
            let afterNewSource = !isDiscontinuity && discontinuitySeqs.contains(nextSeq - 1)
            if afterNewSource || (!awaitingSwitchKeyframe && !isDiscontinuity && switchQuietClosures >= 3) {
                switchAccountingSuppressed = false
                Self.feedRateWindow.reset()
                debugLog("[TS-REMUX] switch: feed telemetry restarted after the source change")
            }
            lastSegmentCloseWall = nil
        }
        switchLock.lock()
        if switchNotedAtShared != nil || isDiscontinuity { switchSegmentAtShared = nowWall }
        switchLock.unlock()
        // Rate window first: the driver reads it in the same tick it reads
        // lastFeedStarvation, and needs THIS closure counted.
        if !switchAccountingSuppressed {
            Self.feedRateWindow.record(closeWall: nowWall, mediaDuration: duration)
        }
        if !switchAccountingSuppressed, let lastWall = lastSegmentCloseWall {
            let gap = nowWall.timeIntervalSince(lastWall)
            if gap > duration + 0.6 {
                starvedClosures += 1
                worstClosureGap = max(worstClosureGap, gap)
                recentStarvations.append((wall: nowWall, gap: gap))
                linkLock.lock(); linkStats.starvedClosures += 1; linkLock.unlock()
                // Publish the moment of starvation, not just the 150-segment
                // summary: an AVPlayer stall that lands within a few seconds
                // of an upstream gap must NOT be answered by holding further
                // back from the live edge (2026-09-11, see the holdback note
                // in AVPlayerProgressDriver).
                // Gap first, then the stamp: the driver reads the stamp and
                // then the gap, so it never pairs a new stamp with an old gap.
                Self.lastFeedStarvationGap.set(gap)
                Self.lastFeedStarvation.set(nowWall)
                if nowWall.timeIntervalSince(lastStarvationLogAt) > 10 {
                    lastStarvationLogAt = nowWall
                    debugLog("[TS-REMUX] feed starved: \(String(format: "%.1f", gap))s wall for a \(String(format: "%.1f", duration))s segment (\(starvedClosures) so far)")
                }
            }
        }
        lastSegmentCloseWall = nowWall
        if nextSeq > 0, nextSeq % 150 == 0 {
            debugLog("[TS-REMUX] feed-jitter: \(starvedClosures) starved closures so far, worst gap \(String(format: "%.1f", worstClosureGap))s")
        }
        segments.append((seq: nextSeq, data: data, duration: duration))
        if let stage = lanTranscodeStage, videoPID >= 0 {
            stage.ingest(seq: nextSeq, segment: data, videoPID: videoPID)
        }
        segmentCloseWall[nextSeq] = nowWall
        // Playlist timeline: the EXTINF value as written (3 decimals), summed.
        segmentTimelineStart[nextSeq] = timelineEnd
        // TS arm only: the segment's first source PTS (closeSegment stores
        // before the next segment begins, so currentStartPTS is still it).
        if fmp4 == nil, let start = currentStartPTS { segmentSourceStart[nextSeq] = start }
        timelineEnd += (duration * 1000).rounded() / 1000
        pruneTimeline()
        if duration > Double(lanTargetDuration) + 0.5, !overTargetLogged {
            overTargetLogged = true
            debugLog(String(format: "[TS-REMUX] segment %d is %.2f s, over the advertised LAN target %d s",
                            nextSeq, duration, lanTargetDuration))
        }
        if lanListener != nil {
            refreshLANHoldBack(now: nowWall)
            updateLANReservoir()
        }
        spillSegment(seq: nextSeq, data: data, duration: duration)
        if inProcessDelivery { deliveryBase64[nextSeq] = data.base64EncodedString() }
        nextSeq += 1
        closedSegmentCount.set(Double(nextSeq))
        let ramCap = retainedRAMCap ?? (lanListener != nil ? lanRingSegments : maxBufferedSegments)
        if segments.count > ramCap {
            let evicted = segments.prefix(segments.count - ramCap)
            // Rule 4: the reservoir can hold at most the ring itself. If the
            // ring is about to evict a segment the playlist never showed,
            // advertise it first; the player must never lose a segment it
            // has not seen.
            if let advertised = pacedAdvertisedSeq, let lastEvicted = evicted.last?.seq,
               lastEvicted > advertised {
                pacedAdvertisedSeq = lastEvicted
                pacedNextReleaseAt = Date() + (evicted.last?.duration ?? targetSegmentSeconds)
            }
            for e in evicted { segmentCloseWall[e.seq] = nil }
            segments.removeFirst(segments.count - ramCap)
        }
        if inProcessDelivery, let first = segments.first?.seq {
            for k in deliveryBase64.keys where k >= 0 && k < first { deliveryBase64[k] = nil }
        }
        // nextSeq, not segments.count: the count pins at maxBufferedSegments
        // once the window fills, and 12 % 5 != 0 silenced every close after
        // the first ten seconds of the 2026-08-25 UHD soak.
        if nextSeq == 1 { TuneTimeline.shared.mark("seg0") }
        if isDiscontinuity {
            debugLog("[TS-REMUX] switch: segment \(nextSeq - 1) closed (\(String(format: "%.2f", duration))s, \(data.count / 1024) KB) opens the new source, discontinuity sequence now \(discontinuitySeqs.count)")
            // The AirPlay delivery re-plans the receiver's audio against
            // the new source's codec (a Roku flipping from an AAC channel
            // to an AC-3 one needs the LAN rewrite turned on).
            let cb = onNewSourceStarted
            let seq = nextSeq - 1
            let codec = sourceAudioCodec
            DispatchQueue.main.async { cb?(seq, codec) }
        }
        if nextSeq == 1 || nextSeq % 5 == 0 {
            debugLog("[TS-REMUX] segment \(nextSeq - 1) closed (\(String(format: "%.2f", duration))s, \(data.count / 1024) KB), buffered \(segments.count)")
        }
        // READY gate: TWO segments, always. Publishing on a full-length
        // segment 0 alone was tried on 2026-09-11 (78a7fd0) and looped the
        // very first tune: the player started with 2.5 s buffered, the
        // feed delivered segment 1 three seconds later (below realtime at
        // start), the buffer ran empty for 7 s, AVPlayer raised its
        // holdback and answered -12640 "Cannot get that close to live",
        // then jumped back 9 s (session5.txt:489-519). One GOP of start
        // time is not worth that; the gain has to come from upstream.
        if !readySignaled, segments.count >= readyThreshold,
           localPort != 0,
           fmp4 == nil || fmp4InitSegment != nil {
            readySignaled = true
            let url = inProcessDelivery
                ? URL(string: "\(HLSDelivery.scheme)://\(deliveryID)/live.m3u8")!
                : URL(string: "http://127.0.0.1:\(localPort)/live.m3u8")!
            TuneTimeline.shared.mark("remuxReady")
            debugLog("[TS-REMUX] READY on seg\(readyThreshold - 1) -> \(url.absoluteString)")
            debugLog("[TS-REMUX] \(pacingStateDescription)")
            DispatchQueue.main.async { [weak self] in self?.onReady?(url) }
        }
        // Start (or advance) the paced live edge. The first call, in the
        // same closure that declared READY, makes the two READY segments
        // visible at once; every later call releases only what the 1.0x
        // clock allows.
        advancePacedEdge()
    }

    /// Write the closed segment into the rewind spill window, then ring
    /// it by total duration so the playlist never exceeds the depth.
    private func spillSegment(seq: Int, data: Data, duration: Double) {
        guard rewindWindowSeconds > 0, let dir = spillDir else { return }
        let url = dir.appendingPathComponent("seg\(seq).\(segmentFileExtension)")
        do {
            try data.write(to: url)
        } catch {
            debugLog("[TS-REMUX] spill write failed (\(error)); dropping disk window")
            spillDir = nil
            spilled.removeAll()
            spilledBytes.removeAll()
            return
        }
        spilled.append((seq: seq, url: url, duration: duration))
        spilledBytes.append(Int64(data.count))
        var total = spilled.reduce(0) { $0 + $1.duration }
        while total > rewindWindowSeconds, spilled.count > liveWindowSegments {
            let oldest = spilled.removeFirst()
            spilledBytes.removeFirst()
            total -= oldest.duration
            try? FileManager.default.removeItem(at: oldest.url)
        }
        // Hard byte cap across every rewind session (2026-11-08: 43.64 GB
        // container on macOS). The governor answers how many of OUR oldest
        // segments must go; retained channels are asked first.
        let bytes = spilledBytes.reduce(0, +)
        let rate = total > 0 ? Double(bytes) / total : 0
        let drop = RewindDiskGovernor.shared.report(
            dirName: dir.lastPathComponent, createdMs: spillCreatedMs,
            active: retainedRAMCap == nil, segmentBytes: spilledBytes,
            keepMin: liveWindowSegments, bytesPerSecond: rate)
        if drop > 0 {
            for _ in 0..<min(drop, max(0, spilled.count - liveWindowSegments)) {
                let oldest = spilled.removeFirst()
                spilledBytes.removeFirst()
                try? FileManager.default.removeItem(at: oldest.url)
            }
            RewindDiskGovernor.shared.update(dirName: dir.lastPathComponent, segmentBytes: spilledBytes)
        }
    }

    // MARK: Feed-jitter telemetry (read the [TS-REMUX] feed-jitter lines)
    private var lastSegmentCloseWall: Date?
    private var lastStarvationLogAt = Date.distantPast
    /// When ANY live remuxer last cut a segment short because bytes
    /// stopped arriving. Read from the main thread by the playback
    /// driver; written from the ingest queue, hence the box.
    static let lastFeedStarvation = TimestampBox()
    /// Wall seconds between the closures of the starvation stamped in
    /// `lastFeedStarvation` (the "Ws wall for a 2.0s segment" figure). The
    /// audio-only hold-back rule sizes its offset from it.
    static let lastFeedStarvationGap = DoubleBox(0)
    /// Rolling 30 s delivery window behind `lastFeedStarvation`: it says
    /// whether the feed is bursty (average at real time) or genuinely
    /// slow, and carries the monotonic published-segment counter the
    /// post-stall nudge uses.
    static let feedRateWindow = FeedRateWindow()
    private var starvedClosures = 0
    private var worstClosureGap = 0.0

    /// Loopback TARGETDURATION. See playlistText: monotonic, never
    /// shrinks, seeded at the target.
    private var pinnedTargetDuration = 2.0 {
        didSet { advertisedTargetDuration.set(pinnedTargetDuration) }
    }
    /// The loopback TARGETDURATION this remuxer is currently advertising,
    /// readable from the main thread. AVPlayer polls a live playlist once
    /// per TARGETDURATION and parks roughly 3 x TARGETDURATION behind the
    /// edge, so the tile sizes its join offset from this (session7,
    /// 18:07: the value grew from 3 to 4 when a 3.92 s segment closed and
    /// the poll cadence went with it).
    let advertisedTargetDuration = DoubleBox(2.0)
    /// Segments closed so far (any thread). The tile watchdog reads a
    /// growing count as "the playlist is still filling toward the join
    /// offset", not a dead start.
    let closedSegmentCount = DoubleBox(0)
    /// Media segments the loopback server answered 200 (any thread). A
    /// start that fetched segments was not a proxy capturing 127.0.0.1.
    let loopbackSegmentsServed = DoubleBox(0)
    /// LAN (AirPlay receiver) TARGETDURATION: a constant for the session.
    /// 4 covers the fMP4/HEVC arm's keyframe cuts (cut at or after 2.0 s,
    /// 3.8 s segments all session on Sky Sports UHD, device log
    /// 2026-09-26 09:49, which made a target of 3 illegal) as well as the
    /// TS arm's 2.5 s cuts (EXTINF rounded to the nearest integer must be
    /// <= TARGETDURATION); a longer segment is logged once, never
    /// re-advertised.
    private let lanTargetDuration = 4
    /// Segment seq -> wall clock of its close, for the LAN publication
    /// delay. Touched only on `queue`; pruned with the RAM ring.
    private var segmentCloseWall: [Int: Date] = [:]
    /// The over-target segment line is logged once per session.
    private var overTargetLogged = false
    /// Seq -> start of the segment on the playlist timeline: the running
    /// sum of the EXTINF values written for every segment before it, from
    /// seg 0 (= 0). Covers the RAM ring and the spill window. Touched only
    /// on `queue`.
    private var segmentTimelineStart: [Int: Double] = [:]
    /// End of the newest closed segment on the same timeline.
    private var timelineEnd = 0.0
    /// Seq -> the segment's first source PTS in seconds (TS arm only).
    /// Pruned with the timeline. Touched only on `queue`.
    private var segmentSourceStart: [Int: Double] = [:]
    /// The phone's own (loopback) player item time base, recorded from the
    /// first non-empty loopback playlist served: item time 0 is the start
    /// of that playlist's first segment (the same rule the LAN receiver
    /// time base uses). Touched only on `queue`.
    private var localTimeBase: (seq: Int, start: Double)?

    /// Runs on `queue`. Records the loopback time base.
    private func noteLocalPlaylist(_ text: String) {
        guard localTimeBase == nil, text.contains("#EXTINF"),
              let r = text.range(of: #"#EXT-X-MEDIA-SEQUENCE:(\d+)"#, options: .regularExpression),
              let seq = Int(text[r].dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)),
              let start = segmentTimelineStart[seq] else { return }
        localTimeBase = (seq, start)
    }

    /// A new local player item reads a new first playlist.
    func resetLocalTimeBase() {
        queue.async { self.localTimeBase = nil }
    }

    /// The source PTS (seconds, 33-bit clock) the phone's player shows at
    /// item time `itemTime`, from the loopback time base and the per-
    /// segment source starts. Nil until the time base is known, for the
    /// fMP4 arm, or when the position falls outside the stored window.
    /// Blocks on `queue` briefly; call off the main thread.
    func localSourcePTS(itemTime: Double) -> Double? {
        guard itemTime.isFinite else { return nil }
        return queue.sync {
            guard fmp4 == nil, let base = localTimeBase else { return nil }
            let pos = base.start + itemTime
            var best: (seq: Int, start: Double)?
            for (seq, start) in segmentTimelineStart where start <= pos + 0.0005 {
                if best == nil || seq > best!.seq { best = (seq, start) }
            }
            guard let best, let src = segmentSourceStart[best.seq] else { return nil }
            let end = segmentTimelineStart[best.seq + 1] ?? timelineEnd
            guard pos <= end + 0.5 else { return nil }
            return src + (pos - best.start)
        }
    }
    /// Entries below this seq are already pruned.
    private var timelinePrunedBelow = 0

    /// Runs on `queue`. Drops timeline entries no playlist can list any more.
    private func pruneTimeline() {
        let floor = min(spilled.first?.seq ?? Int.max, segments.first?.seq ?? Int.max)
        guard floor != Int.max, floor > timelinePrunedBelow else { return }
        for seq in timelinePrunedBelow..<floor {
            segmentTimelineStart[seq] = nil
            segmentSourceStart[seq] = nil
        }
        timelinePrunedBelow = floor
    }

    // MARK: Live-edge pacing (proxy burst join, 2026-09-13)
    //
    // Dispatcharr's "proxy" stream profile dumps ~30 s of backlog in the
    // first second of a tune: ten to twelve segments close inside 1 s, the
    // advertised live edge jumps 30 s under AVPlayer's feet right after it
    // joined, and it chases with -12640 "Cannot get that close to live",
    // a frozen first frame and a 17 s time-to-video. Join-side fixes were
    // tried and all failed on device (see the memory note). This paces the
    // PLAYLIST instead: after READY the advertised edge advances at 1.0x
    // wall time, and segments that close faster than that wait in a
    // reservoir. They are already stored; only their visibility is delayed,
    // never their order, and nothing is ever dropped.
    /// Highest sequence number the live playlist is allowed to advertise.
    /// nil until READY, which means "no pacing yet": before READY the
    /// playlist is rendered exactly as it always was.
    private var pacedAdvertisedSeq: Int?
    /// Wall time at which the next held segment may become visible:
    /// the previous advertised segment's visibility time plus its duration.
    private var pacedNextReleaseAt = Date.distantPast
    /// Highest /segN.ts (or .m4s) the player has fetched; the starvation
    /// guard reads it as the player's position. -1 = nothing fetched yet.
    private var pacedHighestRequestedSeq = -1
    private var pacedLastLogAt = Date.distantPast
    /// Ordinary upstream jitter (a 2.0 s segment closing 2.0 s minus a few
    /// tens of ms after the last one) must not start holding segments on a
    /// real-time feed, so a closure this close to its deadline counts as on
    /// time. Bursts miss the deadline by whole seconds, not by 0.25 s.
    private let pacedGrace = 0.25

    /// Pacing applies to the LIVE playlist, which on this app is normally
    /// the SPILL rendering: every live tune arms a 1800 s Live Rewind
    /// window, so `spilled` is non-empty from the first segment and the
    /// live playlist is the spilled list (2026-09-13 device log: the live
    /// playlist grew from 280 B to 2 KB across one tune). An earlier gate
    /// excluded the spill branch and so disabled pacing on every tune.
    /// What is genuinely excluded is the rewind / timeshift playlist
    /// ITSELF: catch-up and DVR render EXT-X-PLAYLIST-TYPE:EVENT
    /// (`eventPlaylist`) or an ENDLIST (`playlistComplete`), and those are
    /// never a live join. In-process delivery is excluded too: its
    /// segments are inlined as data URIs, so there are no segment GETs to
    /// read the player's position from and the starvation guard (rule 3)
    /// could not be honored there.
    private var pacingApplies: Bool {
        readySignaled && !eventPlaylist && !playlistComplete && !inProcessDelivery
    }

    /// Reason string for the one-shot READY log line.
    private var pacingStateDescription: String {
        if eventPlaylist { return "pacing off: event playlist (catch-up/DVR)" }
        if playlistComplete { return "pacing off: completed playlist" }
        if inProcessDelivery { return "pacing off: in-process delivery (inlined segments)" }
        return "pacing active"
    }

    /// Advance the paced live edge for `now`. Called on `queue` from
    /// playlistText (every playlist poll) and from storeSegment.
    private func advancePacedEdge(now: Date = Date()) {
        guard pacingApplies, let lastStored = segments.last?.seq else { return }
        guard var advertised = pacedAdvertisedSeq else {
            // READY just fired: the two segments READY was declared on are
            // visible immediately (rule 1), and the clock starts from the
            // edge segment's duration.
            pacedAdvertisedSeq = lastStored
            pacedNextReleaseAt = now + (segments.last?.duration ?? targetSegmentSeconds)
            return
        }
        while advertised < lastStored {
            let next = advertised + 1
            guard let segment = segments.first(where: { $0.seq == next }) else {
                // Ringed out before it could be advertised (rule 4 keeps
                // this from happening, but never stall the edge on a hole).
                advertised = next
                continue
            }
            guard now >= pacedNextReleaseAt - pacedGrace else { break }
            advertised = next
            // Anchor the next deadline on the later of now and this one, so
            // a late feed never banks credit and an on-time feed never
            // accumulates debt: one 2 s segment every 2 s releases on
            // arrival, forever, exactly as before this change.
            pacedNextReleaseAt = max(now, pacedNextReleaseAt) + segment.duration
        }
        // Post-switch drain: the switch starved the player, and the new
        // source then arrives as a burst that pacing would bank as a
        // reservoir, walking the advertised edge ever further behind real
        // time (device 16:09:15: 45 s behind live). For 20 s after the new
        // source's first segment, release held segments until the
        // reservoir is back at the normal two-segment target.
        if let drainUntil = pacedDrainUntil {
            if now >= drainUntil {
                pacedDrainUntil = nil
            } else {
                let before = advertised
                var held = segments.filter { $0.seq > advertised }.reduce(0.0) { $0 + $1.duration }
                while held > pacedDrainReservoirSeconds, advertised < lastStored {
                    advertised += 1
                    held -= segments.first(where: { $0.seq == advertised })?.duration ?? 0
                }
                if advertised > before {
                    pacedNextReleaseAt = now + (segments.first(where: { $0.seq == advertised })?.duration
                                                ?? targetSegmentSeconds)
                    debugLog("[TS-REMUX] paced: switch drain released segs \(before + 1)-\(advertised) (reservoir now \(String(format: "%.1f", max(0, held))) s)")
                }
            }
        }
        pacedAdvertisedSeq = advertised
        pacedStarvationRelease(now: now)
        pacedLog(now: now, lastStored: lastStored)
    }

    /// Rule 3: pacing must never cause a stall the reservoir could have
    /// prevented. If the player is within one target duration of the
    /// advertised edge and segments are held, release one at once.
    private func pacedStarvationRelease(now: Date) {
        guard let advertised = pacedAdvertisedSeq,
              let lastStored = segments.last?.seq,
              advertised < lastStored,
              pacedHighestRequestedSeq >= 0 else { return }
        // Audio-only (2026-10-15): READY is two 2 s audio segments and the
        // join sits 3 x targetDuration back, so a held segment leaves the
        // player with no margin on a clean feed (AVPlayer reported
        // WaitingToMinimizeStalls at the first frame and the audio chopped).
        // Never hold while the player has fewer than 3 segments ahead.
        if isAudioOnlyProgram {
            var advertisedNow = advertised
            var aheadCount = segments.filter { $0.seq > pacedHighestRequestedSeq && $0.seq <= advertisedNow }.count
            guard aheadCount < 3 else { return }
            let before = advertisedNow
            while aheadCount < 3, advertisedNow < lastStored {
                advertisedNow += 1
                aheadCount += 1
            }
            pacedAdvertisedSeq = advertisedNow
            pacedNextReleaseAt = now + (segments.first(where: { $0.seq == advertisedNow })?.duration
                                        ?? targetSegmentSeconds)
            debugLog("[TS-REMUX] paced: audio-only, released early (player below 3 segments) segs \(before + 1)-\(advertisedNow)")
            return
        }
        let ahead = segments
            .filter { $0.seq > pacedHighestRequestedSeq && $0.seq <= advertised }
            .reduce(0.0) { $0 + $1.duration }
        guard ahead <= pinnedTargetDuration else { return }
        let next = advertised + 1
        pacedAdvertisedSeq = next
        pacedNextReleaseAt = now + (segments.first(where: { $0.seq == next })?.duration
                                    ?? targetSegmentSeconds)
        debugLog("[TS-REMUX] paced: starvation release seg \(next)")
    }

    /// Rule 6: at most one held-segment line per second.
    private func pacedLog(now: Date, lastStored: Int) {
        guard let advertised = pacedAdvertisedSeq, advertised < lastStored,
              now.timeIntervalSince(pacedLastLogAt) >= 1 else { return }
        pacedLastLogAt = now
        let held = segments.filter { $0.seq > advertised }
        let heldSeconds = held.reduce(0.0) { $0 + $1.duration }
        let heldMS = Int(max(0, pacedNextReleaseAt.timeIntervalSince(now)) * 1000)
        debugLog("[TS-REMUX] paced: seg \(advertised + 1) held \(heldMS) ms "
                 + "(reservoir \(held.count) segs, \(String(format: "%.1f", heldSeconds)) s)")
    }

    /// `lan`: the AirPlay LAN listener's copy (see `refreshLANHoldBack`):
    /// never paced, a deeper RAM window, and its head held back by the
    /// publication delay.
    private func playlistText(lan: Bool = false) -> String {
        advancePacedEdge()
        // Rewind mode: advertise the whole disk window; AVPlayer's
        // seekable range then IS the rewind window. Every spilled entry
        // also existed in memory when written, so seq numbering is one
        // continuous run either way.
        // In-process delivery inlines the segments, so the window is the
        // last few RAM segments only; the rewind disk window is not
        // advertised there (a 30-minute window would be a 1 GB playlist).
        // Live-edge pacing clamps the LIVE window to the paced edge; the
        // spill (Live Rewind) window is rendered whole, as always.
        // Live-edge pacing clamps the HEAD of whichever live window is
        // rendered (RAM window or Live Rewind spill window) to the paced
        // edge. Clamping the head only: the rewind depth behind the player
        // is untouched, so the seekable range keeps its full 1800 s.
        // LAN (AirPlay receiver): no pacing (device log 2026-09-25 17:04:
        // the paced one-segment reservoir left the receiver no runway
        // through a feed gap); the head is the publication-delay edge.
        var edgeCap: Int? = lan ? lanPublishedEdgeSeq(now: Date())
            : (pacingApplies ? pacedAdvertisedSeq : nil)
        // Transcode arm: only segments whose H.264 copy is complete, and
        // nothing from before the stage started.
        var floorSeq = -1
        if lan, let stage = lanTranscodeStage {
            edgeCap = min(edgeCap ?? Int.max, stage.highestCompleteSeq)
            floorSeq = stage.startSeq
        }
        func capped<T>(_ items: [T], _ seq: (T) -> Int) -> [T] {
            guard let cap = edgeCap else { return items }
            return items.filter { seq($0) <= cap && seq($0) >= floorSeq }
        }
        let window: [(seq: Int, duration: Double)] = inProcessDelivery
            ? segments.suffix(inlineWindowSegments).map { (seq: $0.seq, duration: $0.duration) }
            : (spillDir != nil && !spilled.isEmpty)
                ? capped(spilled, { $0.seq }).map { (seq: $0.seq, duration: $0.duration) }
                : capped(segments, { $0.seq }).suffix(lan ? lanRingSegments : liveWindowSegments)
                    .map { (seq: $0.seq, duration: $0.duration) }
        guard !window.isEmpty else {
            let td = lan ? lanTargetDuration : Int(pinnedTargetDuration.rounded(.up))
            return TSHLSPlaylist.emptyText(targetDuration: td)
        }
        // RFC 8216 4.3.3.1: TARGETDURATION MUST NOT change between playlist
        // reloads. The old `window.max()` recomputation could report 1 during
        // the startup ramp and grow to 2 (or beyond, after a long-GOP cut)
        // later, which is exactly the heuristic CoreMedia's -12888 staleness
        // check keys off. Pin it monotonically, seeded at the steady-state
        // target. The LAN copy advertises its own constant instead.
        if !lan {
            pinnedTargetDuration = max(pinnedTargetDuration,
                                       window.map(\.duration).max() ?? targetSegmentSeconds)
        }
        let targetDuration = lan ? lanTargetDuration : Int(pinnedTargetDuration.rounded(.up))
        // fMP4 arm: EXT-X-MAP requires protocol version 6+; 7 matches
        // Apple's own fMP4 playlists. The TS arm stays at 3.
        let version = fmp4 != nil ? 7 : 3
        var mapURI: String?
        if fmp4 != nil {
            if inProcessDelivery, let initSeg = fmp4InitSegment {
                mapURI = "data:video/mp4;base64,\(initSeg.base64EncodedString())"
            } else {
                mapURI = "init.mp4"
            }
        }
        // Switch Stream and the in-place AirPlay flip both tag the new
        // source's first segment (discontinuitySeqs); the renderer derives
        // DISCONTINUITY-SEQUENCE from the same set for every variant.
        let mime = fmp4 != nil ? "video/iso.segment" : "video/mp2t"
        let entries = window.map { segment -> TSHLSPlaylist.Entry in
            let uri: String
            if inProcessDelivery, let b64 = deliveryBase64[segment.seq] {
                uri = "data:\(mime);base64,\(b64)"
            } else {
                uri = "seg\(segment.seq).\(segmentFileExtension)"
            }
            return TSHLSPlaylist.Entry(seq: segment.seq, duration: segment.duration, uri: uri)
        }
        return TSHLSPlaylist.render(window: entries, targetDuration: targetDuration, version: version,
                                    discontinuitySeqs: discontinuitySeqs, eventPlaylist: eventPlaylist,
                                    mapURI: mapURI, complete: playlistComplete)
    }

    /// Media-segment URI extension per arm. Cosmetic to AVPlayer (the
    /// playlist context decides), load-bearing for a human reading a
    /// packet capture.
    private var segmentFileExtension: String { fmp4 != nil ? "m4s" : "ts" }

    /// Memory-first (live edge), disk-fallback (scrubbed back into the
    /// rewind window). Called on `queue`.
    private func segmentData(seq: Int) -> Data? {
        if let segment = segments.first(where: { $0.seq == seq }) {
            return segment.data
        }
        if let entry = spilled.first(where: { $0.seq == seq }) {
            return try? Data(contentsOf: entry.url)
        }
        return nil
    }

    // MARK: Loopback HTTP server

    private func startServer() {
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            // Loopback only; never expose the stream on the LAN. The
            // 127.0.0.1 bind is what refuses a connection made to the LAN
            // address (measured 2026-11-14 in the iOS 27 simulator: the
            // interface requirement alone still accepted one). The AirPlay
            // receiver has its own LAN listener.
            params.requiredInterfaceType = .loopback
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: params, on: .any)
            self.listener = listener
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleConnection(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.queue.async {
                        self.localPort = listener.port?.rawValue ?? 0
                        debugLog("[TS-REMUX] loopback server ready on port \(self.localPort)")
                    }
                case .failed:
                    self.queue.async { self.fail(.serverFailed) }
                default:
                    break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        } catch {
            fail(.serverFailed)
        }
    }

    // MARK: AirPlay LAN delivery (2026-09-21 rebuild)

    /// Result of `startLANDelivery`.
    enum LANDeliveryResult: Sendable {
        /// `path` is the receiver's playlist path under this session's
        /// token ("/<token>/live.m3u8", LANStreamToken).
        case ready(ip: String, port: UInt16, path: String)
        /// No Wi-Fi / Ethernet IPv4 address to serve on.
        case noAddress
        /// In-process delivery, or the listener would not come up.
        case unavailable
    }

    /// Second listener, bound to Wi-Fi (Ethernet as fallback), up ONLY while
    /// an AirPlay receiver is being served: in AirPlay video mode AVPlayer
    /// hands the item URL to the receiver, which cannot reach 127.0.0.1.
    /// Touched only on `queue`.
    private var lanListener: NWListener?
    private var lanPort: UInt16 = 0
    /// This LAN session's path token (LANStreamToken): set before the
    /// listener opens, cleared when LAN delivery stops. Any device on the
    /// network can reach the listener, so a request without the token gets
    /// 404. Written on `queue`, read under `linkLock` from the connections.
    private var lanToken: String?
    private var lanTokenlessLogged = Set<String>()
    private var lanPeersLogged = Set<String>()
    private var lanUALogged = Set<String>()
    private var lanPlaylistLogged = Set<String>()
    /// LAN audio rewrite (AAC-LC stereo muxed into the LAN copy of each TS
    /// segment) while the receiver's plan is `aacStereo`; nil = the LAN
    /// serves the segments exactly as the loopback does. Touched only on
    /// `queue`; the stage itself is thread-safe.
    private var lanAudioStage: TSLANAudioStage?

    // MARK: AirPlay LAN card video (audio-only programs)
    //
    // An AirPlay receiver (Roku, Apple TV) shows black for a TS with no
    // video track. While the program is audio-only, the LAN copy of each
    // segment carries the app's audio-only card as a static H.264 picture
    // (TSCardVideoMuxer), rendered by the app (`setLANCardRenderer`) and
    // encoded once per card with VideoToolbox. Loopback is never touched:
    // the local player keeps the in-app card. All touched only on `queue`.

    /// Renders the card picture (1280x720); injected by the tile.
    typealias LANCardRenderer = @Sendable () async -> CGImage?
    static let lanCardFPS = 1
    private var lanCardKey: String?
    private var lanCardRenderer: LANCardRenderer?
    private var lanCardAU: [UInt8]?
    private var lanCardStage: TSLANCardStage?
    private var lanCardPending = false
    private var lanCardFailedKey: String?
    private var lanCardLogged = false

    // MARK: AirPlay LAN runway (device log 2026-09-25 17:04)
    //
    // The receiver played a bursty feed (11-13 stalls a minute, 4.5-6 s
    // wall for a 2.5 s segment) from a paced playlist whose reservoir was
    // one segment, and rebuffered until AVPlayer dropped external
    // playback. The LAN copy of the playlist is never paced, the RAM ring
    // is deeper while a receiver is served, and the receiver is kept
    // `lanHoldBackSeconds` (>= 12 s, grown for a bursty ingest and for high
    // bitrates, up to `lanHoldBackCeiling`) behind the real edge by a
    // publication delay: the LAN playlist lists a segment only once it
    // closed `lanHoldBackSeconds - 3 x TARGETDURATION` ago, and the
    // receiver's default start point (3 x TARGETDURATION from the end of
    // the playlist) covers the rest. No steering tags, no player offset.
    // Loopback playback is untouched.

    /// RAM ring (and LAN RAM window) while a receiver is served. It must
    /// hold the largest publication delay (40 s ceiling - 3 x 4 s = 28 s,
    /// 14 segments at 2 s) plus a normal 3-segment live window; never
    /// shrink it below that. Live tunes also have the disk spill behind it.
    /// Device log 2026-09-26 11:44: proxy ingest gaps of 4.0, 4.7, 7.8 and
    /// 15.6 s within 30 s overran the old 20 s ceiling.
    private let lanRingSegments = 24
    private let lanHoldBackFloor = 8.0
    private let lanHoldBackCeiling = 40.0
    /// Touched only on `queue`. Monotonic per LAN session (only grows), so
    /// a receiver that re-joins after a stall joins at least as deep.
    private var lanHoldBackSeconds = 0.0
    private var lanHoldBackReason = ""
    /// Wall time of the last applied hold-back raise (ramp clock), on `queue`.
    private var lastHoldBackRaiseAt: Date?
    /// Starved closures (wall, gap) for the last 60 s, touched on `queue`.
    private var recentStarvations: [(wall: Date, gap: Double)] = []
    /// Highest segment the receiver fetched on the LAN (-1 = none).
    private var lanHighestRequestedSeq = -1 {
        didSet { updateLANReservoir() }
    }

    // MARK: AirPlay link counters (read by the tile's 10 s link line)

    struct LANLinkStats: Sendable {
        /// Monotonic ingest bytes (same counter as `bytesIngested`).
        var ingestBytes: Int64 = 0
        /// Monotonic starved closures.
        var starvedClosures = 0
        /// Monotonic bytes sent on the LAN listener.
        var servedBytes: Int64 = 0
        /// Monotonic LAN playlist / media segment requests answered 200.
        var servedPlaylistRequests = 0
        var servedSegmentRequests = 0
        var peer: String?
        /// Per-peer LAN requests answered 200 (peer IP -> counts), so the
        /// release grace can ignore the phone's own fetches.
        var peerRequests: [String: (playlist: Int, segment: Int)] = [:]
        /// The IP the LAN listener advertised (the phone's own Wi-Fi IP).
        var localIP: String?
        /// Highest media segment seq fetched by a peer other than the
        /// phone itself (-1 = none).
        var receiverHighestSeq = -1
        /// Cut segments the receiver has not fetched yet.
        var reservoirSegments = 0
        var reservoirSeconds = 0.0
        var holdBack = 0.0
    }
    private let linkLock = NSLock()
    private var linkStats = LANLinkStats()

    var lanLinkStats: LANLinkStats {
        var st: LANLinkStats
        linkLock.lock(); st = linkStats; linkLock.unlock()
        st.ingestBytes = bytesIngested
        st.holdBack = lanHoldBack.get()
        return st
    }

    /// Runs on `queue`.
    private func updateLANReservoir() {
        let ahead = segments.filter { $0.seq > lanHighestRequestedSeq }
        let secs = ahead.reduce(0.0) { $0 + $1.duration }
        linkLock.lock()
        linkStats.reservoirSegments = ahead.count
        linkStats.reservoirSeconds = secs
        linkLock.unlock()
    }

    /// Requests answered 200 by peers other than `localIP`.
    static func remotePeerRequests(_ st: LANLinkStats) -> Int {
        st.peerRequests.reduce(0) { sum, e in
            e.key == st.localIP ? sum : sum + e.value.playlist + e.value.segment
        }
    }

    /// The seq in a `seg<N>.<ext>` path, or nil.
    private static func segmentSeq(inPath path: String) -> Int? {
        guard let r = path.range(of: #"seg(\d+)"#, options: .regularExpression) else { return nil }
        return Int(path[r].dropFirst(3))
    }

    private func noteLANServed(bytes: Int, peer: String?, path: String, status: Int) {
        linkLock.lock()
        linkStats.servedBytes += Int64(bytes)
        if status == 200 {
            var isPlaylist = false, isSegment = false
            if path.hasSuffix(".m3u8") {
                linkStats.servedPlaylistRequests += 1
                isPlaylist = true
            } else if path.hasSuffix(".ts") || path.hasSuffix(".m4s") || path.hasSuffix(".aac") {
                linkStats.servedSegmentRequests += 1
                isSegment = true
            }
            if let peer, isPlaylist || isSegment {
                var c = linkStats.peerRequests[peer] ?? (0, 0)
                if isPlaylist { c.playlist += 1 } else { c.segment += 1 }
                linkStats.peerRequests[peer] = c
                if isSegment, peer != linkStats.localIP, let seq = Self.segmentSeq(inPath: path) {
                    linkStats.receiverHighestSeq = max(linkStats.receiverHighestSeq, seq)
                }
            }
        }
        if let peer { linkStats.peer = peer }
        linkLock.unlock()
    }
    /// The stated LAN hold-back, readable from any thread (0 = no LAN).
    let lanHoldBack = DoubleBox(0)

    /// Starved closures in the last 60 s and the worst gap among them.
    private func recentStarvationStats(now: Date) -> (count: Int, worst: Double) {
        recentStarvations.removeAll { now.timeIntervalSince($0.wall) > 60 }
        return (recentStarvations.count,
                recentStarvations.reduce(0.0) { max($0, $1.gap) })
    }

    /// Bitrate of the RAM ring, kbps.
    private func ringKbps() -> Int {
        let bytes = segments.reduce(0) { $0 + $1.data.count }
        let secs = segments.reduce(0.0) { $0 + $1.duration }
        return secs > 0 ? Int(Double(bytes) * 8 / secs / 1000) : 0
    }

    /// Seconds a closed segment waits before the LAN playlist lists it.
    /// Touched only on `queue`.
    private var lanPublicationDelay: Double {
        max(0, lanHoldBackSeconds - 3 * Double(lanTargetDuration))
    }
    /// Highest seq the LAN playlist has listed (-1 = none). Monotonic per
    /// LAN session: a grown delay slows the edge, never pulls it back.
    private var lanPublishedEdge = -1

    /// True while an ingest gap has released the publication delay's
    /// reserve (touched only on `queue`, reset per LAN session).
    private var lanReserveReleased = false

    /// Runs on `queue`. The newest seq past the publication delay (or the
    /// last published one, whichever is higher); nil when the ring is empty.
    /// The delay applies only while ingest flows: once no segment has
    /// closed for `lanTargetDuration` s, everything closed is published so
    /// the receiver spends the reserve instead of draining against a
    /// frozen edge (device log 2026-09-26 10:10:05, 11.2 s ingest gap).
    private func lanPublishedEdgeSeq(now: Date) -> Int? {
        guard let first = segments.first, let newest = segments.last else { return nil }
        let delay = lanPublicationDelay
        let sinceClose = segmentCloseWall[newest.seq].map { now.timeIntervalSince($0) } ?? 0
        if sinceClose >= Double(lanTargetDuration) {
            let held = segments.filter { $0.seq > lanPublishedEdge }
            if !held.isEmpty, !lanReserveReleased {
                lanReserveReleased = true
                debugLog(String(format: "[TS-REMUX] LAN reserve released: no segment for %.1f s, publishing %d held segs (%.1f s)",
                                sinceClose, held.count, held.reduce(0.0) { $0 + $1.duration }))
            }
            lanPublishedEdge = max(lanPublishedEdge, newest.seq)
            return lanPublishedEdge
        }
        if lanReserveReleased {
            lanReserveReleased = false
            debugLog("[TS-REMUX] LAN reserve rebuilding")
        }
        let ready = segments.last(where: { seg in
            segmentCloseWall[seg.seq].map { now.timeIntervalSince($0) >= delay } ?? true
        })?.seq ?? (first.seq - 1)
        lanPublishedEdge = max(lanPublishedEdge, ready)
        return lanPublishedEdge
    }

    struct LANPublishedState: Sendable {
        var segments = 0
        var delay = 0.0
        /// Published edge seq (-1 = none).
        var edge = -1
        /// End of the newest closed segment and of the published edge
        /// segment, in the receiver's item time (nil until the receiver
        /// fetched its first LAN playlist).
        var realEdgeTime: Double?
        var publishedEdgeTime: Double?
        /// Seq whose start is the receiver's item time 0 (-1 = unknown).
        var timeBaseSeq = -1
    }

    /// Segments the LAN playlist would list right now, the delay in
    /// force, the published edge seq and both edges in the receiver's
    /// time base. Blocks on `queue` briefly; the handover wait and the
    /// 10 s link line call it.
    func lanPublishedState() -> LANPublishedState {
        queue.sync {
            var st = LANPublishedState(delay: lanPublicationDelay)
            guard lanListener != nil, let edge = lanPublishedEdgeSeq(now: Date()) else { return st }
            st.edge = edge
            st.segments = (spillDir != nil && !spilled.isEmpty)
                ? spilled.filter { $0.seq <= edge }.count
                : min(lanRingSegments, segments.filter { $0.seq <= edge }.count)
            if let base = lanReceiverTimeBase {
                st.timeBaseSeq = base.seq
                st.realEdgeTime = timelineEnd - base.start
                let pEnd = segmentTimelineStart[edge + 1] ?? (edge == segments.last?.seq ? timelineEnd : nil)
                st.publishedEdgeTime = pEnd.map { $0 - base.start }
            }
            return st
        }
    }

    struct LANSpliceState: Sendable {
        /// Start of `firstSeq` in the receiver's item time (nil until the
        /// time base is known or the segment is stored).
        var itemTime: Double?
        /// Segments of the new generation the LAN playlist lists now, and
        /// their total duration.
        var publishedSegments = 0
        var publishedSeconds = 0.0
    }

    /// The in-place flip's splice point as the receiver sees it: where the
    /// generation starting at `firstSeq` begins in its item time, and how
    /// much of that generation the LAN playlist already publishes.
    func lanSpliceState(firstSeq: Int) -> LANSpliceState {
        queue.sync {
            var st = LANSpliceState()
            guard lanListener != nil, let edge = lanPublishedEdgeSeq(now: Date()),
                  let start = segmentTimelineStart[firstSeq] else { return st }
            if let base = lanReceiverTimeBase { st.itemTime = start - base.start }
            if edge >= firstSeq {
                st.publishedSegments = edge - firstSeq + 1
                let end = segmentTimelineStart[edge + 1] ?? (edge == segments.last?.seq ? timelineEnd : start)
                st.publishedSeconds = max(0, end - start)
            }
            return st
        }
    }

    /// The receiver's item time base: AVPlayer puts item time 0 at the
    /// start of the first segment in the first playlist it reads, and
    /// later evictions do not shift it. Recorded from the first LAN
    /// playlist served to a peer other than the phone. Touched only on
    /// `queue`, reset per LAN session and per receiver item.
    private var lanReceiverTimeBase: (seq: Int, start: Double)?

    /// Runs on `queue`. Records the time base from a served LAN playlist.
    private func noteLANReceiverPlaylist(_ text: String, peer: String) {
        guard lanReceiverTimeBase == nil else { return }
        linkLock.lock(); let local = linkStats.localIP; linkLock.unlock()
        guard peer != local,
              let r = text.range(of: #"#EXT-X-MEDIA-SEQUENCE:(\d+)"#, options: .regularExpression),
              let seq = Int(text[r].dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)),
              let start = segmentTimelineStart[seq] else { return }
        lanReceiverTimeBase = (seq, start)
        debugLog(String(format: "[TS-REMUX] LAN receiver time base: item t=0 is seg %d start (playlist timeline %.3f s)",
                        seq, start))
    }

    /// A new receiver item reads a new first playlist: forget the time base.
    func resetLANReceiverTimeBase() {
        queue.async { self.lanReceiverTimeBase = nil }
    }

    /// Runs on `queue`. Chooses the LAN hold-back and logs when it grows.
    private func refreshLANHoldBack(now: Date) {
        let target = Double(lanTargetDuration)
        let stats = recentStarvationStats(now: now)
        let kbps = ringKbps()
        var hb = max(3 * target, lanHoldBackFloor)
        var why = String(format: "3 x target %.0f s = %.0f s, floor %.0f s", target, 3 * target, lanHoldBackFloor)
        if stats.count > 6 {
            let add = stats.count > 12 ? 8.0 : 4.0
            hb += add
            why += String(format: "; bursty ingest %d stalls in 60 s +%.0f s", stats.count, add)
        }
        if stats.worst > 0, stats.worst + target > hb {
            hb = stats.worst + target
            why += String(format: "; worst gap %.1f s + target", stats.worst)
        }
        if kbps > 10_000 {
            hb += 4
            why += "; \(kbps) kbps > 10 Mbps +4 s"
        }
        hb = min(lanHoldBackCeiling, hb)
        let targetHoldBack = hb
        // Growth is rate-limited to 1 s per 10 s of wall time: every raise
        // lengthens the publication delay, and the edge holds still until
        // segments age past it. A fast climb froze the edge ~30 s and the
        // receiver drained (device log 2026-09-26 11:49 to 11:51). At 0.1 s
        // per s the edge still advances at ~0.9x real time.
        var ramping = false
        if lanHoldBackSeconds > 0, hb > lanHoldBackSeconds {
            let elapsed = max(0, now.timeIntervalSince(lastHoldBackRaiseAt ?? now))
            let allowed = lanHoldBackSeconds + 0.1 * elapsed
            if allowed < hb { hb = allowed; ramping = true }
        }
        guard hb > lanHoldBackSeconds + 0.4 else {
            // No growth pending: restart the ramp clock so a later raise
            // cannot bank idle time into one big step.
            if targetHoldBack <= lanHoldBackSeconds || lastHoldBackRaiseAt == nil { lastHoldBackRaiseAt = now }
            return
        }
        lanHoldBackSeconds = hb
        lastHoldBackRaiseAt = now
        if ramping { why += String(format: " (ramping toward %.1f s)", targetHoldBack) }
        lanHoldBackReason = why
        lanHoldBack.set(hb)
        debugLog(String(format: "[TS-REMUX] LAN hold-back %.1f s (%@; ceiling %.0f s); LAN playlist unpaced, RAM ring %d segs, publication delay %.1f s%@",
                        hb, why, lanHoldBackCeiling, lanRingSegments, lanPublicationDelay,
                        compositeSource ? " (Multiview composite)" : ""))
    }
    private let airPlayLock = NSLock()
    private var sourceAudioStreamTypeShared: UInt8 = 0
    private var fmp4ArmShared = false

    /// True once the codec gate switched this session to the HEVC fMP4
    /// arm (init.mp4 + .m4s on both loopback and LAN). Readable from main.
    var isHEVCFMP4Arm: Bool {
        airPlayLock.lock(); defer { airPlayLock.unlock() }
        return fmp4ArmShared
    }

    /// True once the PMT put HEVC on the TS arm for an AirPlay receiver:
    /// the phone's loopback item then has no renderable video, by design.
    var isHEVCInTS: Bool {
        airPlayLock.lock(); defer { airPlayLock.unlock() }
        return hevcInTSShared
    }

    /// The HEVC arm the session will take at the PMT. Call before the
    /// ingest reaches its PMT (the tile sets it at creation).
    func setHEVCArm(_ arm: AirPlayHEVCArm) {
        queue.async { [weak self] in
            guard let self, self.videoPID < 0 else { return }
            self.hevcArm = arm
        }
    }

    /// Switch the LAN copy to the H.264 transcode arm (or off). Runs the
    /// stage over the newest few ring segments so the receiver's next
    /// playlist already lists complete copies. `completion` runs on main
    /// with true when the stage is up; false when this session cannot
    /// (not HEVC in TS, no LAN, or the stage refused).
    func setLANVideoTranscode(_ on: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async { [weak self] in
            func finish(_ ok: Bool) { DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } } }
            guard let self, !self.stopped else { finish(false); return }
            guard on else {
                self.lanTranscodeStage?.release()
                self.lanTranscodeStage = nil
                finish(false)
                return
            }
            if self.lanTranscodeStage != nil { finish(true); return }
            guard self.hevcInTS, self.lanListener != nil, self.videoPID >= 0 else {
                debugLog("[TS-REMUX] LAN transcode: not HEVC in TS with a LAN listener; refused")
                finish(false)
                return
            }
            // Mid-session fallback: the receiver restarts at the playlist's
            // default point (three target durations back); four segments
            // (8 s) cover it and stay under the encoder's 11 s backlog cap.
            self.startLANTranscodeStage(prefillSegments: 4)
            finish(true)
        }
    }

    /// Runs on `queue`. Builds the transcode stage and feeds it the
    /// newest `prefillSegments` ring segments (0 at PMT time: nothing is
    /// closed yet and storeSegment feeds every segment as it closes).
    private func startLANTranscodeStage(prefillSegments: Int) {
        guard lanTranscodeStage == nil, videoPID >= 0 else { return }
        let q = queue
        let stage = TSLANTranscodeStage(
            log: { debugLog($0) },
            factory: { info, spec, keyTicks, sink, deliver in
                CastVideoTranscoder(source: info, spec: spec, targetKeyTicks: keyTicks,
                                    sink: sink, deliver: deliver, log: { debugLog("[TS-REMUX] \($0)") })
            },
            deliver: { work in q.async(execute: work) })
        lanTranscodeStage = stage
        hevcArm = .h264Transcode
        let tail = segments.suffix(prefillSegments)
        for seg in tail { stage.ingest(seq: seg.seq, segment: seg.data, videoPID: videoPID) }
        debugLog("[TS-REMUX] LAN transcode: stage up from seg \(tail.first?.seq ?? nextSeq), \(tail.count) ring segments queued; LAN playlist lists completed copies only")
    }

    /// Ring segments the transcode arm can serve right now (0 when off).
    func lanTranscodeReadySegments() -> Int {
        queue.sync {
            guard let st = lanTranscodeStage else { return 0 }
            let top = st.highestCompleteSeq
            return segments.filter { $0.seq >= st.startSeq && $0.seq <= top }.count
        }
    }

    /// Why the transcode stage stopped (nil while off or healthy).
    var lanTranscodeFailure: String? {
        queue.sync { lanTranscodeStage?.failure }
    }

    /// The transcode stage's progress line (nil when off).
    var lanTranscodeStats: String? {
        queue.sync { lanTranscodeStage.map { "\($0.stats)\($0.failure.map { ", FAILED: \($0)" } ?? "")" } }
    }

    private func setSourceAudioStreamType(_ type: UInt8) {
        airPlayLock.lock(); sourceAudioStreamTypeShared = type; airPlayLock.unlock()
    }

    private var sourceVideoPictureShared: H264SPSTiming.Picture?

    private func setSourceVideoPicture(_ p: H264SPSTiming.Picture) {
        airPlayLock.lock(); sourceVideoPictureShared = p; airPlayLock.unlock()
    }

    /// The source's H.264 picture (size, declared rate) from its latest
    /// SPS, for the AirPlay Stream Info card; nil before the first SPS.
    var sourceVideoPicture: H264SPSTiming.Picture? {
        airPlayLock.lock(); defer { airPlayLock.unlock() }
        return sourceVideoPictureShared
    }

    /// The PMT's first audio stream as the AirPlay log names it:
    /// AC-3 / E-AC-3 / AAC, "unknown" before the PMT (or on the HEVC arm).
    var sourceAudioCodec: String {
        airPlayLock.lock(); let t = sourceAudioStreamTypeShared; airPlayLock.unlock()
        switch t {
        case 0x81: return "AC-3"
        case 0x87: return "E-AC-3"
        case 0x0F: return "AAC"
        default: return "unknown"
        }
    }

    /// Start (or reuse) the LAN listener. `completion` runs on the main
    /// queue exactly once.
    func startLANDelivery(completion: @escaping @MainActor (LANDeliveryResult) -> Void) {
        let once = LANStartOnce()
        queue.async { [weak self] in
            @Sendable func finish(_ r: LANDeliveryResult) {
                guard once.claim() else { return }
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(r) } }
            }
            guard let self, !self.stopped, !self.inProcessDelivery else { finish(.unavailable); return }
            guard let ip = CastHLSProxySession.wifiLANAddress() else { finish(.noAddress); return }
            self.linkLock.lock(); self.linkStats.localIP = ip; self.linkLock.unlock()
            if self.lanListener != nil, self.lanPort != 0 {
                // The listener this session already opened, under its token.
                self.linkLock.lock()
                let token = self.lanToken ?? LANStreamToken.make()
                self.lanToken = token
                self.linkLock.unlock()
                finish(.ready(ip: ip, port: self.lanPort, path: LANStreamToken.path("live.m3u8", token: token)))
                return
            }
            // A new LAN session: a new token, in place before the listener opens.
            let token = LANStreamToken.make()
            self.linkLock.lock(); self.lanToken = token; self.linkLock.unlock()
            self.openLANListener(interfaces: [.wifi, .wiredEthernet]) { port in
                // Runs on `queue`.
                if port != nil { self.refreshLANHoldBack(now: Date()) }
                if let port {
                    finish(.ready(ip: ip, port: port, path: LANStreamToken.path("live.m3u8", token: token)))
                } else {
                    self.linkLock.lock(); if self.lanToken == token { self.lanToken = nil }; self.linkLock.unlock()
                    finish(.unavailable)
                }
            }
            self.queue.asyncAfter(deadline: .now() + 3) { finish(.unavailable) }
        }
    }

    /// Runs on `queue`. Tries each interface type in order.
    private func openLANListener(interfaces: [NWInterface.InterfaceType],
                                 ready: @escaping @Sendable (UInt16?) -> Void) {
        guard let type = interfaces.first else { ready(nil); return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredInterfaceType = type
            let listener = try NWListener(using: params, on: .any)
            lanListener = listener
            listener.newConnectionHandler = { [weak self] connection in
                self?.handleLANConnection(connection)
            }
            listener.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.queue.async {
                        guard self.lanListener === listener else { return }
                        self.lanPort = listener.port?.rawValue ?? 0
                        ready(self.lanPort == 0 ? nil : self.lanPort)
                    }
                case .failed, .cancelled:
                    self.queue.async {
                        guard self.lanListener === listener else { return }
                        listener.cancel()
                        self.lanListener = nil
                        self.lanPort = 0
                        self.openLANListener(interfaces: Array(interfaces.dropFirst()), ready: ready)
                    }
                default:
                    break
                }
            }
            listener.start(queue: .global(qos: .userInitiated))
        } catch {
            openLANListener(interfaces: Array(interfaces.dropFirst()), ready: ready)
        }
    }

    /// One-shot latch for `startLANDelivery`'s completion (ready, failure
    /// and the 3 s timeout race each other).
    private final class LANStartOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    func stopLANDelivery() {
        queue.async { [weak self] in self?.stopLANDeliveryLocked() }
    }

    private func stopLANDeliveryLocked() {
        guard let listener = lanListener else { return }
        lanListener = nil
        lanPort = 0
        lanPeersLogged.removeAll()
        lanUALogged.removeAll()
        lanPlaylistLogged.removeAll()
        lanAudioStage = nil
        lanTranscodeStage?.release()
        lanTranscodeStage = nil
        resetLANCardStage()
        lanCardLogged = false
        lanHoldBackSeconds = 0
        lastHoldBackRaiseAt = nil
        lanHoldBack.set(0)
        lanHoldBackReason = ""
        lanPublishedEdge = -1
        lanReserveReleased = false
        lanReceiverTimeBase = nil
        lanHighestRequestedSeq = -1
        lanTokenlessLogged.removeAll()
        linkLock.lock()
        linkStats.peer = nil
        linkStats.peerRequests = [:]
        linkStats.localIP = nil
        linkStats.receiverHighestSeq = -1
        lanToken = nil
        linkLock.unlock()
        listener.cancel()
        // Accepted keep-alive connections outlive their listener: close
        // them so the receiver sees the stream end instead of a stale one.
        httpConnLock.lock()
        let open = lanConns.allObjects
        lanConns.removeAllObjects()
        httpConnLock.unlock()
        open.forEach { $0.shutdown() }
        debugLog("[TS-REMUX] LAN delivery stopped (loopback only)\(open.isEmpty ? "" : "; closed \(open.count) receiver connection(s)")")
    }

    /// Peer filter: the stream leaves the device on this listener, so only
    /// private (RFC 1918), link-local and unique-local peers are served;
    /// anything else gets 403.
    private func handleLANConnection(_ connection: NWConnection) {
        let peer = Self.peerHost(connection.endpoint)
        guard Self.isPrivatePeer(connection.endpoint) else {
            debugLog("[TS-REMUX] LAN delivery refused \(peer ?? "?") (not a private address): 403")
            connection.start(queue: .global(qos: .userInitiated))
            let body = Data("forbidden".utf8)
            var response = Data(("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n"
                + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
            response.append(body)
            // FIN follows the data; cancel only after a short grace so the
            // peer can read the body before the socket is torn down.
            connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) { connection.cancel() }
            })
            return
        }
        if let peer {
            queue.async { [weak self] in
                guard let self, self.lanPeersLogged.insert(peer).inserted else { return }
                debugLog("[TS-REMUX] LAN delivery: first request from \(peer)")
                if let cb = self.onLANFirstRequest {
                    DispatchQueue.main.async { cb(peer) }
                }
            }
        }
        handleConnection(connection, lan: true, peer: peer)
    }

    static func peerHost(_ endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        case .name(let n, _): return n
        @unknown default: return nil
        }
    }

    static func isPrivatePeer(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let a):
            return isPrivateIPv4([UInt8](a.rawValue))
        case .ipv6(let a):
            let b = [UInt8](a.rawValue)
            guard b.count == 16 else { return false }
            // IPv4-mapped ::ffff:a.b.c.d
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xFF, b[11] == 0xFF {
                return isPrivateIPv4(Array(b[12..<16]))
            }
            if b[0] == 0xFE, b[1] & 0xC0 == 0x80 { return true }   // fe80::/10 link-local
            if b[0] & 0xFE == 0xFC { return true }                 // fc00::/7 unique-local
            return b[0..<15].allSatisfy({ $0 == 0 }) && b[15] == 1 // ::1
        default:
            return false
        }
    }

    static func isPrivateIPv4(_ b: [UInt8]) -> Bool {
        guard b.count == 4 else { return false }
        switch (b[0], b[1]) {
        case (10, _), (127, _): return true
        case (172, 16...31): return true
        case (192, 168): return true
        case (169, 254): return true
        default: return false
        }
    }

    /// Turn the LAN audio rewrite on (AAC-LC stereo muxed into the LAN TS
    /// segments) or off (passthrough). `completion` runs on main with true
    /// when the LAN now carries AAC; false when this session cannot (the
    /// HEVC fMP4 arm, a source that is not AC-3 / E-AC-3, or no platform
    /// decoder), and the LAN stays passthrough. The loopback playlist and
    /// segments are never touched.
    func setLANAudioAAC(_ on: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        queue.async { [weak self] in
            func finish(_ ok: Bool) {
                DispatchQueue.main.async { MainActor.assumeIsolated { completion(ok) } }
            }
            guard let self, !self.stopped else { finish(false); return }
            guard on else {
                if self.lanAudioStage != nil { self.lanAudioStage = nil; self.resetLANCardStage() }
                finish(false)
                return
            }
            if self.lanAudioStage != nil { finish(true); return }
            let source: CastAudioSourceCodec?
            switch self.audioStreamType {
            case 0x81: source = .ac3
            case 0x87: source = .eac3
            default: source = nil
            }
            guard self.fmp4 == nil, self.codecGatePassed, let source, CastAudioTranscoder.canDecode(source) else {
                let why = self.fmp4 != nil ? "HEVC fMP4 arm"
                    : source.map { "no platform decoder for \($0.displayName)" } ?? "source audio \(self.sourceAudioCodec)"
                debugLog("[TS-REMUX] LAN audio: \(why) is not supported by the transcoder; LAN audio stays passthrough")
                finish(false)
                return
            }
            self.lanAudioStage = TSLANAudioStage(rewriter: TSLANAudioRewriter(
                log: { debugLog("[TS-REMUX] \($0)") }))
            self.resetLANCardStage()
            finish(true)
        }
    }

    /// The card the LAN shows while the program is audio-only. `key` names
    /// the card (channel name and logo): a new key drops the old picture.
    /// Rendering and encoding start only once the program is audio-only.
    func setLANCardRenderer(key: String, _ render: @escaping LANCardRenderer) {
        queue.async { [weak self] in
            guard let self, !self.stopped, key != self.lanCardKey else { return }
            self.lanCardKey = key
            self.lanCardRenderer = render
            self.lanCardAU = nil
            self.lanCardStage = nil
            self.lanCardPending = false
            self.prepareLANCardIfNeeded()
        }
    }

    /// On `queue`: render and encode the card when an audio-only program
    /// has a renderer and no picture yet.
    private func prepareLANCardIfNeeded() {
        guard audioOnly, let render = lanCardRenderer, let key = lanCardKey,
              lanCardAU == nil, !lanCardPending, lanCardFailedKey != key else { return }
        lanCardPending = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let image = await render()
            let au = image.flatMap { TSCardFrameEncoder.encodeIDR($0) }
            self?.queue.async { [weak self] in
                guard let self, self.lanCardKey == key else { return }
                self.lanCardPending = false
                guard let au else {
                    self.lanCardFailedKey = key
                    debugLog("[AUDIO-ONLY] card frame encode failed\(image == nil ? " (no card image)" : ""); AirPlay LAN stays audio-only TS")
                    return
                }
                self.lanCardAU = au
                self.lanCardStage = TSLANCardStage(accessUnit: au, fps: Self.lanCardFPS)
                if !self.lanCardLogged {
                    self.lanCardLogged = true
                    debugLog("[AUDIO-ONLY] AirPlay card video: \(TSCardFrameEncoder.width)x\(TSCardFrameEncoder.height) H.264 \(Self.lanCardFPS) fps (IDR \(au.count) B)")
                }
            }
        }
    }

    /// A fresh card stage (empty cache, CC from 0) for the current picture:
    /// the LAN copies it cached were built on the old audio output.
    private func resetLANCardStage() {
        lanCardStage = lanCardAU.map { TSLANCardStage(accessUnit: $0, fps: Self.lanCardFPS) }
    }

    // MARK: HTTP/1.1 keep-alive server (shared by loopback and LAN)
    //
    // Device log 2026-09-26 11:08 / 11:15: a Roku fetched one playlist and
    // failed within a second on every variant. Every response used to carry
    // `Connection: close` and cancel the socket as soon as the bytes reached
    // the stack (an abortive close that can RST before the peer reads). Each
    // connection now serves requests in a loop, keeps alive by default, and
    // closes gracefully (FIN after the data) on request, peer EOF or idle.

    static let httpIdleTimeout: TimeInterval = 30
    static let httpCloseGrace: TimeInterval = 5
    static let httpMaxConnections = 32
    private let httpConnLock = NSLock()
    private var httpConnCount = 0
    private var httpConnSeq = 0
    /// Open LAN connections (httpConnLock), closed when LAN delivery stops.
    private let lanConns = NSHashTable<HTTPConn>.weakObjects()

    private func handleConnection(_ connection: NWConnection, lan: Bool = false, peer: String? = nil) {
        httpConnLock.lock()
        let atCap = httpConnCount >= Self.httpMaxConnections
        if !atCap { httpConnCount += 1 }
        httpConnSeq += 1
        let id = httpConnSeq
        httpConnLock.unlock()
        if atCap {
            debugLog("[TS-REMUX] HTTP connection cap (\(Self.httpMaxConnections)) reached; refusing "
                + "\(lan ? "LAN" : "loopback") conn#\(id) from \(peer ?? "?")")
            connection.cancel()
            return
        }
        linkLock.lock(); let localIP = linkStats.localIP; linkLock.unlock()
        let isLocal = peer == nil || peer!.hasPrefix("127.") || peer == "::1"
            || peer == "::ffff:127.0.0.1" || (localIP != nil && peer == localIP)
        let conn = HTTPConn(id: id, connection: connection, lan: lan, peer: peer,
                            logLAN: lan && !isLocal, owner: self)
        if lan { httpConnLock.lock(); lanConns.add(conn); httpConnLock.unlock() }
        conn.start()
    }

    fileprivate func httpConnectionEnded() {
        httpConnLock.lock(); httpConnCount -= 1; httpConnLock.unlock()
    }

    /// One HTTP/1.1 connection. All state is touched only on `q`, which is
    /// also the NWConnection's queue, so every callback lands serialized.
    /// Requests are served strictly one at a time in arrival order; bytes of
    /// pipelined requests wait in `buffer` until the previous response is sent.
    fileprivate final class HTTPConn: @unchecked Sendable {
        let id: Int
        let connection: NWConnection
        let lan: Bool
        let peer: String?
        let logLAN: Bool
        weak var owner: TSHLSRemuxer?
        let q: DispatchQueue
        private var buffer = Data()
        private var busy = false
        private var peerEOF = false
        private var closing = false
        private var ended = false
        private var served = 0
        private var idle: DispatchWorkItem?

        init(id: Int, connection: NWConnection, lan: Bool, peer: String?, logLAN: Bool, owner: TSHLSRemuxer) {
            self.id = id; self.connection = connection; self.lan = lan
            self.peer = peer; self.logLAN = logLAN; self.owner = owner
            q = DispatchQueue(label: "aerio.tsremux.http.\(id)", qos: .userInitiated)
        }

        private var tag: String { "\(peer ?? "?")#\(id)" }

        /// LAN delivery ended: drop the socket now.
        func shutdown() {
            q.async { [self] in
                guard !ended else { return }
                closing = true
                connection.cancel()
            }
        }

        func start() {
            connection.stateUpdateHandler = { [self] state in
                switch state {
                case .failed, .cancelled: end()
                default: break
                }
            }
            connection.start(queue: q)
            if logLAN { debugLog("[TS-REMUX] LAN conn#\(id) from \(peer ?? "?") opened") }
            armIdle(Self.idle)
            receive()
        }

        private static var idle: TimeInterval { TSHLSRemuxer.httpIdleTimeout }

        private func end() {
            guard !ended else { return }
            ended = true
            idle?.cancel(); idle = nil
            connection.stateUpdateHandler = nil
            owner?.httpConnectionEnded()
        }

        private func receive() {
            guard !peerEOF, !ended else { return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
                if let data { buffer.append(data) }
                if error != nil || isComplete { peerEOF = true } else { receive() }
                if error != nil && !busy {
                    if logLAN && !closing { debugLog("[TS-REMUX] LAN conn#\(id) from \(peer ?? "?") closed by peer") }
                    connection.cancel()
                    return
                }
                processBuffer()
            }
        }

        /// Serves the next buffered request, if any and if idle. Parse BEFORE
        /// honoring EOF: a request whose last bytes arrive with FIN
        /// piggybacked must still be served.
        private func processBuffer() {
            guard !busy, !closing, !ended else { return }
            guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if peerEOF {
                    if logLAN { debugLog("[TS-REMUX] LAN conn#\(id) from \(peer ?? "?") closed by peer") }
                    closeGracefully()
                } else if buffer.count >= 16_384 {
                    debugLog("[TS-REMUX] HTTP conn \(tag): oversized request head, closing")
                    closeGracefully()
                }
                return
            }
            let head = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self)
            buffer.removeSubrange(..<headerEnd.upperBound)
            // Tolerate stray CRLFs between pipelined requests (RFC 9112 2.2).
            while buffer.starts(with: Data("\r\n".utf8)) { buffer.removeFirst(2) }
            busy = true
            idle?.cancel(); idle = nil
            handle(head: head)
        }

        private func handle(head: String) {
            let lines = head.components(separatedBy: "\r\n")
            let requestLine = lines.first?.split(separator: " ").map(String.init) ?? []
            let method = requestLine.first?.uppercased() ?? ""
            let path = requestLine.count > 1 ? requestLine[1] : "/"
            let version = requestLine.count > 2 ? requestLine[2].uppercased() : "HTTP/1.0"
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            let connTokens = (headers["connection"] ?? "").lowercased()
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let keepAlive = version == "HTTP/1.1"
                ? !connTokens.contains("close")
                : connTokens.contains("keep-alive")

            if served == 0 && logLAN {
                var text = LANStreamToken.redacted(lines.joined(separator: " | "))
                if text.count > 600 { text = String(text.prefix(600)) }
                debugLog("[TS-REMUX] LAN request head from \(tag): \(text)")
            }
            if lan, let peer, let owner {
                let ua = headers["user-agent"] ?? "(none)"
                owner.queue.async {
                    guard owner.lanUALogged.insert(peer).inserted else { return }
                    debugLog("[TS-REMUX] LAN delivery: User-Agent from \(peer): \(ua)")
                }
            }

            guard method == "GET" || method == "HEAD" else {
                let body = Data("method not allowed".utf8)
                send(status: "405 Method Not Allowed", contentType: "text/plain", body: body,
                     headOnly: false, keepAlive: false, extra: "Allow: GET, HEAD\r\n")
                return
            }
            guard let owner else {
                send(status: "410 Gone", contentType: "text/plain", body: Data(),
                     headOnly: method == "HEAD", keepAlive: false, extra: "")
                return
            }
            owner.resolve(path: path, lan: lan, peer: peer) { [self] r in
                q.async { [self] in
                    let status: String
                    switch r.status {
                    case 200: status = "200 OK"
                    case 403: status = "403 Forbidden"
                    case 404: status = "404 Not Found"
                    default: status = "410 Gone"
                    }
                    send(status: status, contentType: r.contentType, body: r.body,
                         headOnly: method == "HEAD", keepAlive: keepAlive, extra: "")
                }
            }
        }

        /// Runs on `q`. A closing response goes out as the final message, so
        /// the FIN trails the body; the socket is cancelled only after the
        /// peer closes or a short grace.
        private func send(status: String, contentType: String, body: Data,
                          headOnly: Bool, keepAlive: Bool, extra: String) {
            guard !ended else { return }
            let header = "HTTP/1.1 \(status)\r\n"
                + "Content-Type: \(contentType)\r\n"
                + "Content-Length: \(body.count)\r\n"
                + "Accept-Ranges: none\r\n"
                + "Access-Control-Allow-Origin: *\r\n"
                + "Cache-Control: no-cache\r\n"
                + extra
                + (keepAlive
                    ? "Connection: keep-alive\r\nKeep-Alive: timeout=\(Int(Self.idle))\r\n\r\n"
                    : "Connection: close\r\n\r\n")
            var response = Data(header.utf8)
            if !headOnly { response.append(body) }
            if keepAlive {
                connection.send(content: response, completion: .contentProcessed { [self] error in
                    busy = false
                    served += 1
                    if error != nil { connection.cancel(); return }
                    armIdle(Self.idle)
                    processBuffer()
                })
            } else {
                closing = true
                connection.send(content: response, contentContext: .finalMessage, isComplete: true,
                                completion: .contentProcessed { [self] _ in
                    busy = false
                    served += 1
                    if logLAN { debugLog("[TS-REMUX] LAN conn#\(id) from \(peer ?? "?") closed after response") }
                    armCancel()
                })
            }
        }

        /// Half-close our side (FIN after any queued data), then cancel once
        /// the grace runs out.
        private func closeGracefully() {
            guard !closing, !ended else { return }
            closing = true
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true,
                            completion: .contentProcessed { [self] _ in armCancel() })
        }

        private func armCancel() {
            idle?.cancel()
            // Peer already closed: nothing left to read, cancel now.
            if peerEOF { connection.cancel(); return }
            let item = DispatchWorkItem { [self] in connection.cancel() }
            idle = item
            q.asyncAfter(deadline: .now() + TSHLSRemuxer.httpCloseGrace, execute: item)
        }

        private func armIdle(_ seconds: TimeInterval) {
            idle?.cancel()
            let item = DispatchWorkItem { [self] in
                guard !busy, !closing, !ended else { return }
                if logLAN { debugLog("[TS-REMUX] LAN conn#\(id) from \(peer ?? "?") closed idle") }
                closeGracefully()
            }
            idle = item
            q.asyncAfter(deadline: .now() + seconds, execute: item)
        }
    }

    /// NSError domain/code, the underlying error, and the newest errorLog
    /// event of a failed AVPlayerItem, on one line. Shared with
    /// AirPlayTileDelivery's LAN item failure log.
    /// The item's last error was an HTTP 401 (AVFoundation reports it as
    /// the status itself, or as CoreMedia's authentication error -12937
    /// with "HTTP 401" in the comment).
    nonisolated static func itemSaw401(_ item: AVPlayerItem) -> Bool {
        guard let ev = item.errorLog()?.events.last else { return false }
        if ev.errorStatusCode == 401 || ev.errorStatusCode == -12937 { return true }
        return ev.errorComment?.contains("HTTP 401") == true
    }

    nonisolated static func itemFailureDetail(_ item: AVPlayerItem) -> String {
        var out = "error=-"
        if let e = item.error as NSError? {
            out = "error=\(e.domain) \(e.code)"
            if let u = e.userInfo[NSUnderlyingErrorKey] as? NSError {
                out += " underlying=\(u.domain) \(u.code) '\(u.localizedDescription)'"
            } else {
                out += " underlying=-"
            }
        }
        if let ev = item.errorLog()?.events.last {
            out += " errorLog last: status=\(ev.errorStatusCode) domain=\(ev.errorDomain)"
            out += " comment=\(ev.errorComment ?? "-") uri=\(DebugLogger.loggableURI(ev.uri))"
        } else {
            out += " errorLog: none"
        }
        return out
    }

    struct ServedResource {
        let status: Int
        let body: Data
        let contentType: String
        let uti: String
    }

    /// Resolves one playlist / init / segment request on the remux queue.
    /// Shared by the loopback HTTP server and the in-process loader.
    func serve(path: String, lan: Bool = false, completion: @escaping (ServedResource) -> Void) {
        queue.async { [weak self] in
            guard let self else {
                completion(ServedResource(status: 410, body: Data(), contentType: "text/plain", uti: "public.plain-text"))
                return
            }
            // LAN delivery ended (Play Here, X, a flip away): a receiver
            // still on a kept-alive connection gets 410, never a playlist
            // rebuilt from reset LAN state (device log 2026-10-07 12:01:13:
            // the Apple TV re-polled after Play Here and got MEDIA-SEQUENCE 0
            // from the retained remuxer, then sat paused).
            if lan, self.lanListener == nil {
                completion(ServedResource(status: 410, body: Data(), contentType: "text/plain", uti: "public.plain-text"))
                return
            }
            let r: ServedResource
            if path.hasSuffix("live.m3u8") {
                var text = self.playlistText(lan: lan)
                // The LAN copy lists every URI under this session's token.
                if lan, let token = self.currentLANToken() { text = LANStreamToken.tokenize(playlist: text, token: token) }
                if !lan { self.noteLocalPlaylist(text) }
                if !lan, self.audioOnly { self.audioOnlyDumper?.playlist(text) }
                r = ServedResource(status: 200, body: Data(text.utf8),
                                   contentType: "application/vnd.apple.mpegurl", uti: "public.m3u-playlist")
            } else if path.hasSuffix("init.mp4"), let initSeg = self.fmp4InitSegment {
                r = ServedResource(status: 200, body: initSeg, contentType: "video/mp4", uti: "public.mpeg-4")
            } else if path.hasPrefix("/seg"), path.hasSuffix(".ts"),
                      let seq = Int(path.dropFirst(4).dropLast(3)),
                      let data = self.segmentData(seq: seq) {
                // The player's position, for the pacing starvation guard
                // (loopback only: the LAN copy is unpaced).
                if lan { self.lanHighestRequestedSeq = max(self.lanHighestRequestedSeq, seq) }
                else { self.pacedHighestRequestedSeq = max(self.pacedHighestRequestedSeq, seq) }
                // Audio-only program: the LAN copy also carries the card
                // picture as H.264 (after any AAC rewrite).
                let card = (lan && self.audioOnly) ? self.lanCardStage : nil
                let video = lan ? self.lanTranscodeStage : nil
                if lan, let video, !video.isComplete(seq: seq) {
                    // Not listed by the LAN playlist yet (its edge is capped
                    // to completed copies); a receiver asking early waits.
                    r = ServedResource(status: 404, body: Data("transcoding".utf8), contentType: "text/plain", uti: "public.plain-text")
                    completion(r)
                    return
                }
                if lan, self.lanAudioStage != nil || video != nil {
                    // AAC LAN copy (and the H.264 video copy on the
                    // transcode arm), produced off the remux queue so the
                    // transcode never stalls the ingest.
                    let stage = self.lanAudioStage
                    let sources = (stage?.sourcesNeeded(for: seq) ?? []).compactMap { s in
                        s == seq ? (seq: s, data: data) : self.segmentData(seq: s).map { (seq: s, data: $0) }
                    }
                    let oldest = self.segments.first?.seq ?? seq
                    let discontinuities = self.discontinuitySeqs
                    DispatchQueue.global(qos: .userInitiated).async {
                        var body = stage?.produce(seq: seq, sources: sources, oldestSeq: oldest,
                                                  discontinuities: discontinuities) ?? data
                        if let video, let replaced = video.produce(seq: seq, source: body, oldestSeq: oldest) {
                            body = replaced
                        }
                        if let card { body = card.produce(seq: seq, segment: body, oldestSeq: oldest) ?? body }
                        completion(ServedResource(status: 200, body: body, contentType: "video/mp2t",
                                                  uti: "public.mpeg-2-transport-stream"))
                    }
                    return
                }
                if let card {
                    let oldest = self.segments.first?.seq ?? seq
                    DispatchQueue.global(qos: .userInitiated).async {
                        let body = card.produce(seq: seq, segment: data, oldestSeq: oldest) ?? data
                        completion(ServedResource(status: 200, body: body, contentType: "video/mp2t",
                                                  uti: "public.mpeg-2-transport-stream"))
                    }
                    return
                }
                if !lan, self.audioOnly { self.audioOnlyDumper?.segment(seq: seq, data: data) }
                r = ServedResource(status: 200, body: data, contentType: "video/mp2t", uti: "public.mpeg-2-transport-stream")
            } else if path.hasPrefix("/seg"), path.hasSuffix(".m4s"),
                      let seq = Int(path.dropFirst(4).dropLast(4)),
                      let data = self.segmentData(seq: seq) {
                if lan { self.lanHighestRequestedSeq = max(self.lanHighestRequestedSeq, seq) }
                else { self.pacedHighestRequestedSeq = max(self.pacedHighestRequestedSeq, seq) }
                r = ServedResource(status: 200, body: data, contentType: "video/iso.segment", uti: "public.mpeg-4")
            } else {
                r = ServedResource(status: 404, body: Data("not found".utf8), contentType: "text/plain", uti: "public.plain-text")
            }
            // First 24 requests verbose, then playlist polls only, at most
            // one every 10 s. The flat 24-line cap is why the 17:58:55
            // buffer-empty could not be diagnosed: every GET line had been
            // spent 15 s earlier, so "AVPlayer stopped fetching" and
            // "AVPlayer kept fetching" looked identical in the log
            // (session6.txt, exactly 24 GET lines, last at 17:58:40).
            if !lan, r.status == 200, path.hasPrefix("/seg") {
                self.loopbackSegmentsServed.set(self.loopbackSegmentsServed.get() + 1)
            }
            let isPlaylistPoll = path.hasSuffix("live.m3u8")
            let throttledPoll = isPlaylistPoll
                && Date().timeIntervalSince(self.lastPollLogAt) > 10
            if self.loggedRequests < 24 || throttledPoll || r.status != 200 {
                if throttledPoll { self.lastPollLogAt = Date() }
                self.loggedRequests += 1
                debugLog("[TS-REMUX] GET \(path) -> \(r.status) \(r.body.count) B (segments \(self.segments.first?.seq ?? -1)...\(self.segments.last?.seq ?? -1))")
            }
            completion(r)
        }
    }

    /// This LAN session's token, or nil while LAN delivery is off.
    private func currentLANToken() -> String? {
        linkLock.lock(); defer { linkLock.unlock() }
        return lanToken
    }

    /// Serves `path` and records the LAN diagnostics; the HTTP connection
    /// writes the response. A LAN request must carry the session token.
    fileprivate func resolve(path requestPath: String, lan: Bool, peer: String?,
                             completion: @escaping @Sendable (ServedResource) -> Void) {
        var path = requestPath
        if lan {
            // LAN delivery ended (no token): 410, as serve() answers it.
            guard let token = currentLANToken() else {
                completion(ServedResource(status: 410, body: Data(), contentType: "text/plain", uti: "public.plain-text"))
                return
            }
            // Only the URL this session handed out reaches the stream.
            guard let inner = LANStreamToken.strip(requestPath, token: token) else {
                if let peer {
                    queue.async { [weak self] in
                        guard let self, self.lanTokenlessLogged.insert(peer).inserted else { return }
                        debugLog("[TS-REMUX] LAN request without the session token from \(peer): 404")
                    }
                }
                completion(ServedResource(status: 404, body: Data("not found".utf8), contentType: "text/plain",
                                          uti: "public.plain-text"))
                return
            }
            path = inner
        }
        serve(path: path, lan: lan) { [weak self] r in
            defer { completion(r) }
            if lan { self?.noteLANServed(bytes: r.body.count, peer: peer, path: path, status: r.status) }
            if lan, let self, let peer, r.status == 200, path.hasSuffix("live.m3u8") {
                let text = LANStreamToken.redacted(String(decoding: r.body, as: UTF8.self))
                    .trimmingCharacters(in: .newlines)
                    .replacingOccurrences(of: "\n", with: " | ")
                let raw = String(decoding: r.body, as: UTF8.self)
                self.queue.async {
                    self.noteLANReceiverPlaylist(raw, peer: peer)
                    guard self.lanPlaylistLogged.insert(peer).inserted else { return }
                    debugLog("[TS-REMUX] LAN playlist for \(peer): \(text)")
                }
            }
        }
    }
}

// MARK: - URLSessionDataDelegate (ingest)

extension TSHLSRemuxer: URLSessionDataDelegate {
    /// The interface the ingest actually rode (a live ingest reports this
    /// only when the task ends: reconnect, stop, failure). Device log
    /// 2026-09-25 17:04.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last else { return }
        debugLog("[TS-REMUX] ingest transport: cellular=\(t.isCellular) expensive=\(t.isExpensive) "
            + "constrained=\(t.isConstrained) multipath=\(t.isMultipath) "
            + "local=\(t.localAddress ?? "?") reused=\(t.isReusedConnection)")
    }

    /// Redirect stream profile (jonzey231/AerioTV-Android#159): follow the
    /// hop, but never carry Dispatcharr's sign-in where it may not go.
    /// URLSession re-sends X-API-Key and Cookie to any host a redirect
    /// names (measured 2026-11-13), so each hop runs RedirectAuthPolicy,
    /// the rule every redirect-following path in the app uses: removed on
    /// another host or port or from https to http, copied back on the same
    /// host and port (or an http to https upgrade from 80 to 443).
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard isCurrentIngest(session) else { completionHandler(nil); return }
        let original = task.originalRequest ?? URLRequest(url: sourceURL)
        let followed = RedirectAuthPolicy.redirect(request, previous: task.currentRequest, original: original)
        if !RedirectAuthPolicy.carriesSignIn(followed, of: original) {
            redirectDroppedSignIn = true
        }
        redirectSniffPending = true
        redirectSniffBuffer.removeAll()
        // The URL actually followed: a same-host http hop from an https
        // chain goes out as https (RedirectAuthPolicy.tlsUpgraded), and the
        // direct HLS re-tune must play that one, not the server's http form.
        redirectLandedURL = followed?.url ?? request.url
        completionHandler(followed)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        // A flip's outgoing ingest: never let its response fail the new one.
        guard isCurrentIngest(session) else { completionHandler(.cancel); return }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            // 503 carries the server's own explanation in its body, and the
            // tile's recovery depends on WHICH 503 this is (Logan
            // 2026-09-12: never assume the cause, and fail over when the
            // server says it has no stream). Allow the tiny body through so
            // the failure reason can quote Dispatcharr verbatim.
            // 429 too: Dispatcharr's "Stream limit exceeded" body is the
            // only proof of a session-limit refusal (DispatcharrConnectionLimit).
            if http.statusCode == 503 || http.statusCode == 429 || http.statusCode == 403 {
                errorStatusCode = http.statusCode
                errorBody.removeAll()
                errorRetryAfterRaw = http.value(forHTTPHeaderField: "Retry-After")
                if let header = errorRetryAfterRaw,
                   let secs = Double(header.trimmingCharacters(in: .whitespaces)) {
                    errorRetryAfter = secs
                }
                completionHandler(.allow)
                return
            }
            queue.async { [weak self] in self?.fail(.ingestFailed("HTTP \(http.statusCode)")) }
            completionHandler(.cancel)
            return
        }
        firstByteLock.lock()
        if connectedAt == nil { connectedAt = Date() }
        firstByteLock.unlock()
        completionHandler(.allow)
    }

    func setIngestTap(_ tap: (@Sendable (Data) -> Void)?) {
        queue.async { [weak self] in self?.ingestTap = tap }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // Bytes still in flight from a flip's outgoing channel belong to
        // the old source; the new demux must never see them.
        firstByteLock.lock()
        let current = activeSession === session
        let epoch = ingestEpoch
        firstByteLock.unlock()
        guard current else { return }
        // Error body, not media: buffer it and fail as soon as the JSON
        // parses (or the body grows past anything Dispatcharr would send).
        if errorStatusCode != nil {
            errorBody.append(data)
            if ingestErrorReason() != nil || errorBody.count > 8192 {
                failWithIngestError()
            }
            return
        }
        var data = data
        if redirectSniffPending {
            // Two TS packets is enough to tell TS from a playlist.
            redirectSniffBuffer.append(data)
            guard redirectSniffBuffer.count >= 376 else { return }
            redirectSniffPending = false
            data = redirectSniffBuffer
            redirectSniffBuffer.removeAll()
            let content = Self.sniffContent(data)
            debugLog("[LIVE] redirect -> \(redirectDroppedSignIn ? "sign-in dropped" : "sign-in kept") content=\(content.rawValue)")
            if content == .hls, let landed = redirectLandedURL {
                upstreamHLSRedirect = (landed, redirectDroppedSignIn)
                dataTask.cancel()
                queue.async { [weak self] in self?.fail(.upstreamHLS) }
                return
            }
        }
        // "First byte" marker (review 2026-09-11, marker inventory): the
        // log had NOTHING between `ingest started` and the PAT parse, so
        // connect + TLS + the upstream open (220 to 2532 ms) could not be
        // separated from the PSI walk.
        firstByteLock.lock()
        ingestedBytes += Int64(data.count)
        lastByteAt = Date()
        // A response we never saw (a 200 with no delegate callback is not
        // possible, but an adopted/warm ingest can hand us data first)
        // still counts as connected for the loading detail line.
        if connectedAt == nil { connectedAt = Date() }
        firstByteLock.unlock()
        if !firstByteLogged {
            firstByteLogged = true
            let ms = Int(Date().timeIntervalSince(ingestStartedAt) * 1000)
            TuneTimeline.shared.mark("firstByte")
            firstByteLock.lock(); firstByteArrived = true; firstByteLock.unlock()
            debugLog("[TS-REMUX] first byte after \(ms)ms (\(data.count) B)")
            // Cancels the tile's first-byte deadline / failover walk
            // (s7_86.txt:353-395).
            DispatchQueue.main.async { [weak self] in self?.onFirstByte?() }
        }
        queue.async { [weak self] in
            // A retarget that ran between the check above and this block
            // reset the demux for the new source: drop the old bytes.
            guard let self, self.currentIngestEpoch == epoch else { return }
            self.ingestTap?(data)
            self.consume(data)
        }
    }

    private func isCurrentIngest(_ session: URLSession) -> Bool {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return activeSession === session
    }

    private var currentIngestEpoch: Int {
        firstByteLock.lock(); defer { firstByteLock.unlock() }
        return ingestEpoch
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // The socket is closed whatever the outcome; release the slot so
        // a re-tune does not see a phantom overlap.
        if task === ingestTask { releaseConnection() }
        // A flip's outgoing ingest ending (cancelled by the retarget) is
        // neither an error nor the upstream closing.
        guard isCurrentIngest(session) else { return }
        // The buffered error response ended (a body too short to trip the
        // parse above, or no body at all): report it now, never as a
        // clean EOF.
        if errorStatusCode != nil {
            failWithIngestError()
            return
        }
        // The error response already failed this ingest (its body parsed
        // before the task ended): the end of that body is not a clean EOF.
        if errorResponseFailed { return }
        // A redirected answer shorter than the sniff window (a small HLS
        // playlist): classify what arrived before treating it as EOF.
        if redirectSniffPending, error == nil, !redirectSniffBuffer.isEmpty {
            redirectSniffPending = false
            let content = Self.sniffContent(redirectSniffBuffer)
            debugLog("[LIVE] redirect -> \(redirectDroppedSignIn ? "sign-in dropped" : "sign-in kept") content=\(content.rawValue)")
            redirectSniffBuffer.removeAll()
            if content == .hls, let landed = redirectLandedURL {
                upstreamHLSRedirect = (landed, redirectDroppedSignIn)
                queue.async { [weak self] in self?.fail(.upstreamHLS) }
                return
            }
        }
        guard let error, (error as NSError).code != NSURLErrorCancelled else {
            // Clean EOF. For event (catch-up / local-file) playlists this
            // IS the happy ending: finalize with ENDLIST so AVPlayer gets
            // a finite VOD instead of a forever-stale live playlist (the
            // old behavior wedged the end of a fully-downloaded catch-up
            // programme into the stale-escalation path).
            if eventPlaylist {
                debugLog("[TS-REMUX] ingest complete (clean EOF); finalizing event playlist")
                markComplete()
                return
            }
            // Our own stop() cancels the task; that is a teardown, not the
            // upstream going away.
            let cancelled = (error as NSError?)?.code == NSURLErrorCancelled
            guard !cancelled, !closeReported else { return }
            closeReported = true
            debugLog("[TS-REMUX] upstream CLOSED the live ingest (clean EOF) after "
                + "\(bytesIngested / 1_048_576) MB; the stream is gone, so this re-tunes "
                + "now instead of waiting out the \(Int(Self.ingestSilenceThreshold))s silence timer")
            DispatchQueue.main.async { [weak self] in self?.onIngestClosed?() }
            return
        }
        queue.async { [weak self] in self?.fail(.ingestFailed(error.localizedDescription)) }
    }

    /// Dispatcharr's reason string out of the buffered body
    /// ({"error": "<reason>"}), nil while the body is still partial or
    /// is not the JSON shape we expect.
    private func ingestErrorReason() -> String? {
        guard !errorBody.isEmpty,
              let object = try? JSONSerialization.jsonObject(with: errorBody),
              let dict = object as? [String: Any],
              // "detail": DRF's Throttled (the API key lockout) uses it.
              let reason = (dict["error"] as? String) ?? (dict["detail"] as? String) else { return nil }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Fails the buffered error response with the server's own words
    /// attached, in the " | " field form the tile parses (see
    /// AVPlayerMultiviewTile.parse503). "waited" rides along for the log
    /// only: it is the server telling us how long it spent trying this
    /// channel's streams itself.
    private func failWithIngestError() {
        guard let code = errorStatusCode else { return }
        errorStatusCode = nil
        errorResponseFailed = true
        var text = "HTTP \(code)"
        if let reason = ingestErrorReason() { text += " | reason=\(reason)" }
        if code == 429, DispatcharrConnectionLimit.directConnectActive {
            // Stream 429 (stream-429-spec.md), Dispatcharr playlists only
            // (Xtream and M3U keep their handling): a rate limit pauses the
            // shared gate like an API 429 so nothing reopens this server
            // until it ends; a stream-limit refusal never touches the gate.
            let refusal = Dispatcharr429.classify(body: errorBody, retryAfter: errorRetryAfterRaw)
            DispatcharrRequestGate.shared.noteStream429(sourceURL.absoluteString, refusal)
            text += Stream429Marker.marker(refusal)
        } else if code == 403, let said = Dispatcharr429.reasonText(errorBody),
                  case .streamLimit(let count) = Dispatcharr429.classify(reasonText: said, retryAfter: nil) {
            // Timeshift answers its stream limit as 403 "Stream limit exceeded":
            // the same as the 429 stream limit.
            text += Stream429Marker.marker(.streamLimit(count: count))
        }
        if let retryAfter = errorRetryAfter { text += " | retryAfter=\(retryAfter)" }
        if let object = try? JSONSerialization.jsonObject(with: errorBody),
           let dict = object as? [String: Any], let waited = dict["waited"] as? String {
            text += " | waited=\(waited)"
        }
        errorBody.removeAll()
        errorRetryAfter = nil
        // No cancel here: the tile's error path tears the pipeline down
        // (stop() cancels the task), and ingestTask is not ours to touch
        // from the delegate queue.
        queue.async { [weak self] in self?.fail(.ingestFailed(text)) }
    }
}

// MARK: - AVPlayer multiview tile (TEST, branch test/avplayer-hls-engine)

/// AVPlayer-backed video surface for ONE multiview tile, the per-tile
/// engine-swap counterpart of `MPVPlayerViewRepresentable`. Multiview's
/// features (layouts, spotlight, relocate, audio routing, staging,
/// chrome, focus) all live in the container and store and are
/// tile-agnostic, so swapping the video view per tile is all that
/// AVPlayer multiview requires; nothing else is duplicated.
///
/// Direct HLS URLs play as-is; raw TS rides a per-tile TSHLSRemuxer
/// instance (each binds its own loopback port, so N concurrent tiles
/// remux independently). On any remux/codec-gate/playback failure the
/// tile reports back and the parent swaps it to an mpv tile, so
/// mixed-engine grids (e.g. an HEVC UHD channel on mpv next to H.264
/// channels on AVPlayer) are the normal failure mode, not an error.
///
/// Self-rescheduling stall/freeze watchdog for a live AVPlayer item. Polls
/// every `interval` while `player.currentItem === item`; calls `onDead(reason)`
/// exactly once and stops when the item fails, never becomes ready, renders no
/// video, or freezes (clock not advancing while the player is trying to play).
/// The one-shot +Ns "no renderable video" check it replaces could be
/// permanently disarmed by a single rendered frame; this keeps watching, so a
/// mid-stream server wedge (a rejected reload, a stuck live edge) self-heals to
/// the mpv engine instead of stranding the viewer on a frozen frame. Store the
/// instance and `cancel()` it on teardown / channel swap.
///
/// Uses DispatchQueue.main.asyncAfter (not Timer, whose @Sendable block rejects
/// the non-Sendable AVPlayer/closure captures) and MainActor.assumeIsolated on
/// each fire, matching the codebase's main-queue-callback idiom.
@MainActor
final class AVPStallWatchdog {
    private weak var player: AVPlayer?
    private weak var item: AVPlayerItem?
    private let label: String
    private let interval: TimeInterval
    private let onDead: (String) -> Void
    private var lastTime = -1.0
    private var stuckPolls = 0     // consecutive polls with a frozen clock
    private var unknownPolls = 0   // consecutive polls stuck at .unknown
    private var cancelled = false
    private var fired = false      // onDead is strictly one-shot

    /// Media-byte progress probe (MKV VOD tiles): the engine's total
    /// received bytes. A stream that is still ADVANCING is a slow link,
    /// not a wedge - a resumed 4K title's first segment build is ~190MB,
    /// nearly a minute at 30Mbps Wi-Fi, and the fixed 12s no-ready kill
    /// was exactly why iPhone UHD VOD "would not play at all"
    /// (2026-08-26; the watchdog's own retry cancelled every healthy
    /// build mid-flight). nil = no probe (live/direct), old behavior.
    private let mediaBytes: (() -> Int64)?
    private var lastMediaBytes: Int64 = -1
    /// True when the source is a known audio-only program (GH #90): the
    /// item legitimately reports presentationSize 0x0, so that is not a
    /// death verdict there. The clock checks still apply.
    var audioOnlyExpected: (() -> Bool)?
    /// Direct HLS tiles only (Force HLS, iPhone 2026-10-15 00:31:56,
    /// SiriusXM Hits 1): there is no remuxer to call the program
    /// audio-only, so a 0x0 item that is playing audio is judged here.
    /// Returns the acceptance reason, or nil when the 0x0 item must keep
    /// the undecodable-video fallback. Called with whether the item has
    /// video and audio tracks and whether the player is playing.
    var audioOnlyAccept: ((_ hasVideoTrack: Bool, _ hasAudioTrack: Bool, _ playing: Bool) -> String?)?
    /// Fired once when `audioOnlyAccept` accepts the program.
    var onAudioOnlyAccepted: ((String) -> Void)?
    private var audioOnlyAccepted = false

    init(player: AVPlayer, item: AVPlayerItem, label: String,
         interval: TimeInterval = 4.0,
         mediaBytes: (() -> Int64)? = nil,
         onDead: @escaping (String) -> Void) {
        self.player = player
        self.item = item
        self.label = label
        self.interval = interval
        self.mediaBytes = mediaBytes
        self.onDead = onDead
    }

    /// True when the media stream received bytes since the last poll.
    /// Call at most once per poll (it advances the baseline).
    private func pollStreamingProgress() -> Bool {
        guard let mediaBytes else { return false }
        let now = mediaBytes()
        defer { lastMediaBytes = now }
        return now > lastMediaBytes
    }

    func start() { schedule() }
    func cancel() { cancelled = true }

    /// An out-of-band verdict request: the tile saw evidence the next
    /// scheduled poll would act on (a direct HLS item ready with no video
    /// track) and does not want to wait out the interval. The regular
    /// schedule keeps running; `fired` keeps the verdict one-shot.
    func pollNow() { poll() }

    /// AirPlay (2026-09-21 rebuild): while an external receiver plays, the
    /// local clock and presentation size are not a render this phone can
    /// judge, so polls pass without verdicts. Re-arming resets every
    /// baseline and, after the tile swapped items, binds to `item`.
    private(set) var suspended = false

    func setSuspended(_ on: Bool, item newItem: AVPlayerItem?) {
        if let newItem { item = newItem }
        guard suspended != on else { return }
        suspended = on
        if !on {
            lastTime = -1
            stuckPolls = 0
            unknownPolls = 0
            lastMediaBytes = -1
        }
    }

    private func schedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        guard !cancelled, !fired else { return }
        if suspended { schedule(); return }
        guard let player, let item, player.currentItem === item else { return }
        func die(_ reason: String) {
            fired = true
            debugLog("[AVP-WATCHDOG] \(label): \(reason); falling back to mpv")
            // What AVFoundation itself thinks went wrong (Freyguy1975
            // 2026-09-09: one channel sat at .unknown for 12 s with no
            // app-side clue; the item's own logs name playlist parse
            // errors, segment fetch failures and format rejections).
            if let events = item.errorLog()?.events, !events.isEmpty {
                // Identical consecutive events collapse to one line with a
                // count (device log 2026-10-07: six identical -16832 lines
                // per watchdog verdict).
                var lines: [(text: String, count: Int)] = []
                for e in events.suffix(6) {
                    let text = "code=\(e.errorStatusCode) domain=\(e.errorDomain) uri=\(DebugLogger.loggableURI(e.uri)) comment=\(e.errorComment ?? "-")"
                    if let last = lines.last, last.text == text {
                        lines[lines.count - 1].count += 1
                    } else {
                        lines.append((text, 1))
                    }
                }
                for l in lines {
                    debugLog("[AVP-WATCHDOG] errorLog: \(l.text)\(l.count > 1 ? " (x\(l.count))" : "")")
                }
            } else {
                debugLog("[AVP-WATCHDOG] errorLog: none")
            }
            if let a = item.accessLog()?.events.last {
                debugLog("[AVP-WATCHDOG] accessLog: segments=\(a.numberOfMediaRequests) bytes=\(a.numberOfBytesTransferred) stalls=\(a.numberOfStalls) startup=\(String(format: "%.2f", a.startupTime)) indicated=\(Int(a.indicatedBitrate)) observed=\(Int(a.observedBitrate)) uri=\(DebugLogger.loggableURI(a.uri))")
            } else {
                debugLog("[AVP-WATCHDOG] accessLog: none")
            }
            onDead(reason)
        }
        let progressing = pollStreamingProgress()
        switch item.status {
        case .failed:
            die("item failed (\(item.error.map { "\($0)" } ?? "unknown error"))")
            return
        case .unknown:
            unknownPolls += 1
            if unknownPolls >= 15 {
                die("never became ready (~\(Int(interval * 15))s, stream \(progressing ? "still advancing" : "stalled"))")
                return
            }
            if unknownPolls >= 3 {
                if progressing {
                    debugLog("[AVP-WATCHDOG] \(label): .unknown ~\(Int(interval) * unknownPolls)s but media stream advancing (slow link); waiting")
                } else {
                    die("never became ready (~\(Int(interval * 3))s at .unknown)")
                    return
                }
            }
        case .readyToPlay:
            unknownPolls = 0
            #if os(iOS)
            // The receiver owns playback: its clock and presentation size
            // are not a render this phone can judge, whichever path put the
            // player there (the tile normally suspends this watchdog for a
            // receiver; this covers any player that went external without
            // that). Device log 2026-11-17 11:16:49.671: "clock stuck at
            // 589.63s" on a player held by a receiver that could not fetch
            // its item tore down a healthy AirPlay session. Baselines reset
            // so the first local polls afterwards start clean. AirPlay only:
            // a wired display's external fullscreen is this phone's render.
            if player.isExternalPlaybackActive, AirPlayReceiverResolver.currentAirPlayOutput() != nil {
                lastTime = -1
                stuckPolls = 0
                break
            }
            #endif
            let size = item.presentationSize
            if size.width == 0 && size.height == 0, audioOnlyExpected?() != true, !audioOnlyAccepted {
                var accepted: String?
                if let accept = audioOnlyAccept {
                    let types = item.tracks.compactMap { $0.assetTrack?.mediaType }
                    accepted = accept(types.contains(.video), types.contains(.audio),
                                      player.timeControlStatus == .playing && player.rate > 0)
                }
                if let accepted {
                    audioOnlyAccepted = true
                    onAudioOnlyAccepted?(accepted)
                } else {
                    die("ready but no renderable video (audio-only / undecodable video)")
                    return
                }
            }
            // Frozen clock: only count when the player claims to be
            // PLAYING with a stuck playhead (a true wedge), or when it is
            // waiting AND the media stream has stopped advancing. A
            // waiting player whose stream is still receiving bytes is a
            // slow-link rebuffer (UHD seek at 30Mbps takes ~a minute) and
            // must be left alone.
            let status = player.timeControlStatus
            if status == .playing
                || (status == .waitingToPlayAtSpecifiedRate && !progressing) {
                let t = CMTimeGetSeconds(item.currentTime())
                // abs(): a SEEK moves the clock in either direction and is
                // never a wedge. The signed test read every backward jump
                // (rewind-30 spam) as "stuck" - two rewinds inside ~8s
                // killed a perfectly healthy VOD session (field find
                // 2026-08-26, #7 Seventhdary while rewinding).
                if t.isFinite, lastTime >= 0, abs(t - lastTime) < 0.25 {
                    stuckPolls += 1
                    // A PLAYING player with a stuck clock is a wedge in
                    // ~2 polls. A WAITING one gets a longer fuse (4): a
                    // flow-control-suspended stream can look idle for a
                    // poll while the pipeline is healthy.
                    if stuckPolls >= (status == .playing ? 2 : 4) {
                        die(String(format: "playback frozen (clock stuck at %.2fs while not paused)", t))
                        return
                    }
                } else {
                    stuckPolls = 0
                }
                if t.isFinite { lastTime = t }
            } else {
                stuckPolls = 0   // user paused: never accumulate
            }
        @unknown default:
            break
        }
        schedule()
    }
}

#if os(tvOS)
/// Debounces display-criteria teardown across tile generations. A tile
/// stop used to clear the criteria immediately, and a session that
/// started 160ms later set new ones (2026-08-25 log, 72 HOURS): the
/// panel gets told "revert to SDR 60" and "switch to HDR 24" back to
/// back, risking two HDMI re-handshakes where one (or zero, when the
/// formats match) would do. The clear now waits 3s and a new apply
/// cancels it, so movie-to-movie and channel-zap transitions hand the
/// panel one coherent instruction.
@MainActor
enum DisplayCriteriaCoordinator {
    private static var pendingClear: DispatchWorkItem?
    /// What the panel was last ASKED for ("1920x1080|SDR|59.94"), so a
    /// repeat request can be recognised as a no-op and skipped rather
    /// than stalling the tune across an HDMI mode change that changes
    /// nothing (review 2026-09-11 section 1 proposal 6).
    private(set) static var lastAppliedSignature: String?
    /// Bumped on every apply. A debounced clear scheduled before an apply
    /// carries the older generation and is dropped when it fires, so a
    /// clear from a tile that went away can never nil criteria a newer
    /// tile just set (the cancel() alone covered only the case where the
    /// apply ran on the same coordinator instance before the 3 s).
    private static var generation = 0
    private static var switchObservation: NSKeyValueObservation?
    private static var switchWatchEnd: DispatchWorkItem?

    static func apply(_ criteria: AVDisplayCriteria, to dm: AVDisplayManager,
                      signature: String? = nil) {
        pendingClear?.cancel()
        pendingClear = nil
        generation += 1
        let gen = generation
        let before = dm.preferredDisplayCriteria
        // Apple TV 2026-11-06 12:06, 12:08, 12:16: three HDR requests in a
        // row with identical "set" lines and no HDR on the panel, each in
        // a process whose predecessor was killed by an install while it
        // still held bt.2020/PQ criteria. The first apply in a process
        // writes nil first so tvOS sees a fresh request rather than one
        // it may consider already satisfied by the dead process.
        if lastAppliedSignature == nil {
            dm.preferredDisplayCriteria = nil
        }
        dm.preferredDisplayCriteria = criteria
        lastAppliedSignature = signature
        debugLog("[AVP-DISPLAY] apply gen=\(gen) sig=\(signature ?? "none") "
            + "previousCriteria=\(before == nil ? "nil" : "set") "
            + "readback=\(dm.preferredDisplayCriteria == nil ? "nil" : "set") "
            + "switchInProgress=\(dm.isDisplayModeSwitchInProgress) "
            + "matchingEnabled=\(dm.isDisplayCriteriaMatchingEnabled)")
        watchSwitch(dm, generation: gen)
    }

    /// Logs every isDisplayModeSwitchInProgress transition for 10 s after
    /// an apply, plus a final read-back, so the log shows whether tvOS
    /// started an HDMI mode change at all.
    private static func watchSwitch(_ dm: AVDisplayManager, generation gen: Int) {
        switchWatchEnd?.cancel()
        switchObservation = dm.observe(\.isDisplayModeSwitchInProgress, options: [.new]) { dm, _ in
            let inProgress = dm.isDisplayModeSwitchInProgress
            DispatchQueue.main.async {
                debugLog("[AVP-DISPLAY] gen=\(gen) isDisplayModeSwitchInProgress -> \(inProgress)")
            }
        }
        let end = DispatchWorkItem {
            switchObservation = nil
            let readback = dm.preferredDisplayCriteria
            debugLog("[AVP-DISPLAY] gen=\(gen) watch ended 10s after apply: "
                + "switchInProgress=\(dm.isDisplayModeSwitchInProgress) "
                + "readback=\(readback == nil ? "nil" : "set") "
                + "matchingEnabled=\(dm.isDisplayCriteriaMatchingEnabled)")
            if readback == nil, lastAppliedSignature != nil {
                debugLog("[AVP-DISPLAY] gen=\(gen) preferredDisplayCriteria read back nil after being set "
                    + "(\(lastAppliedSignature ?? "none"))")
            }
        }
        switchWatchEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: end)
    }

    static func scheduleClear(_ dm: AVDisplayManager) {
        pendingClear?.cancel()
        let gen = generation
        let work = DispatchWorkItem {
            guard gen == generation else {
                debugLog("[AVP-DISPLAY] debounced clear from gen=\(gen) dropped; gen=\(generation) applied since")
                return
            }
            dm.preferredDisplayCriteria = nil
            lastAppliedSignature = nil
            debugLog("[AVP-DISPLAY] display criteria cleared (debounced; panel returns to default mode) "
                + "gen=\(gen) switchInProgress=\(dm.isDisplayModeSwitchInProgress)")
        }
        pendingClear = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }
}
#endif

/// Known evaluation limitations: the chrome scrubber and track pickers
/// bind to the mpv progress store, so they are inert while the audio
/// tile is AVPlayer-backed; play/pause via `shouldPause` works.
/// Accumulates subtitle cues harvested by the MKV engine's A/V builds
/// and answers "what text is on screen at time T". Rendering is our own
/// overlay (mpv also drew its own subs): native VTT renditions were
/// measured unusable - AVPlayer prefetches subtitle segments ~2 minutes
/// ahead, each costing a 3-span media fetch on a UHD remux. Harvested
/// cues instead ride the spans the A/V build already parsed, so
/// coverage always leads the playhead by the forward buffer for free.
@MainActor final class AVPSubtitleCueStore: ObservableObject {
    struct Cue { let startMs: Int64; let endMs: Int64; let text: String }
    private(set) var tracks: [(number: Int, name: String, language: String)] = []
    private var cuesByTrack: [Int: [Cue]] = [:]
    /// MKV track number of the enabled subtitle track; nil = off.
    @Published var activeTrack: Int?

    func setTracks(_ t: [(number: Int, name: String, language: String)]) { tracks = t }

    func add(track: Int, newCues: [MKVFMP4Remuxer.SubtitleCue]) {
        cuesByTrack[track, default: []].append(contentsOf: newCues.map {
            Cue(startMs: $0.ptsTicks / 90,
                endMs: ($0.ptsTicks + $0.durTicks) / 90,
                text: Self.displayText($0.text))
        })
    }

    /// Linear scan is fine: a feature film carries ~1-2k cues per track
    /// and this runs 4x/second.
    func text(atMs ms: Int64) -> String? {
        guard let t = activeTrack, let list = cuesByTrack[t] else { return nil }
        var lines: [String] = []
        for cue in list where ms >= cue.startMs && ms < cue.endMs {
            lines.append(cue.text)
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func reset() {
        tracks = []
        cuesByTrack = [:]
        activeTrack = nil
    }

    /// SRT markup (<i>, <font ...>) means nothing to a Text view; strip
    /// every angle-bracket tag for display.
    private static func displayText(_ raw: String) -> String {
        guard raw.contains("<") else { return raw }
        var out = ""
        var depth = 0
        for c in raw {
            if c == "<" { depth += 1 }
            else if c == ">" { if depth > 0 { depth -= 1 } }
            else if depth == 0 { out.append(c) }
        }
        return out
    }
}

/// Bottom-center subtitle text over an AVPlayer tile, driven by a 4Hz
/// clock against the harvested-cue store. Hidden entirely while no
/// track is enabled.
struct AVPSubtitleOverlay: View {
    @ObservedObject var store: AVPSubtitleCueStore
    let timeMs: () -> Int64
    /// The playing video's aspect ratio (width/height) when known, so
    /// the cue text anchors to the VIDEO's bottom edge, not the tile's.
    /// iPhone portrait letterboxes a 16:9 movie mid-screen, and a
    /// tile-anchored cue sat way below the picture (field find
    /// 2026-08-26). nil = assume 16:9.
    var videoAspect: () -> CGFloat? = { nil }
    @State private var text: String?
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    #if os(tvOS)
    private var fontSize: CGFloat { 38 }
    private var baseInset: CGFloat { 90 }
    #else
    private var fontSize: CGFloat { 18 }
    private var baseInset: CGFloat { 24 }
    #endif

    private func bottomInset(_ geo: GeometryProxy) -> CGFloat {
        let aspect = max(0.2, videoAspect() ?? (16.0 / 9.0))
        let videoHeight = min(geo.size.height, geo.size.width / aspect)
        return (geo.size.height - videoHeight) / 2 + baseInset
    }

    var body: some View {
        GeometryReader { geo in
            VStack {
                Spacer()
                if let text, store.activeTrack != nil {
                    Text(text)
                        .scaledFont(.system(size: fontSize, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.9), radius: 2, x: 0, y: 1)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.bottom, bottomInset(geo))
                        .padding(.horizontal, 40)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .allowsHitTesting(false)
        .onReceive(tick) { _ in
            let now = store.activeTrack == nil ? nil : store.text(atMs: timeMs())
            if now != text { text = now }
        }
    }
}

// MARK: - Live channel retention (Logan 2026-08-27, Option B)
//
// With "Keep Recent Channels Live" on, flipping away from a live channel
// hands its still-ingesting remuxer (and its rewind spill window) to this
// manager instead of stopping it. Tuning the channel again ADOPTS the
// running remuxer, so the rewind timeline is complete - including the
// minutes spent away. Costs one concurrent upstream connection per
// retained channel, which is why it is opt-in and capped at 5.
@MainActor
final class LiveChannelRetention: ObservableObject {
    static let shared = LiveChannelRetention()

    struct Entry {
        /// Which pipeline is being kept: the TS remuxer's ingest (rewind
        /// window included) or a direct-HLS AVPlayer kept playing muted.
        enum Engine: String { case remuxTS, directHLS }
        let key: String            // resolved stream URL - the channel identity
        let channelID: String      // guide channel id (solo tile id) - the Jump target
        let channelName: String
        let remuxer: TSHLSRemuxer? // remuxTS only
        let localURL: URL?         // remuxTS only: loopback playlist URL (already READY)
        let direct: RetainedDirectHLS? // directHLS only
        var engine: Engine { direct != nil ? .directHLS : .remuxTS }
        /// Ends whichever pipeline this entry holds.
        @MainActor func stopSession() {
            remuxer?.stop()
            direct?.stop()
        }
        var lastActiveAt: Date
        var videoParams: (width: Int, height: Int, fps: Double, tenBit: Bool)?
        /// When the channel went into the background (card "since" line).
        var retainedAt: Date = Date()
    }
    @Published private(set) var entries: [Entry] = [] {
        // The UI's view of the set (card, Kept Live rows, KEPT badges)
        // lives in KeptLiveChannels and is written only on a real change:
        // videoParams updates rewrite `entries` without changing it.
        didSet { KeptLiveChannels.shared.sync(from: entries) }
    }

    private init() {
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { _ in
            Task { @MainActor in
                LiveChannelRetention.shared.stopAll(reason: "memory warning")
            }
        }
    }

    /// Set while CarPlay is connected (Logan 2026-10-08): nothing is kept
    /// alive while the car owns playback. Main thread only.
    nonisolated(unsafe) static var suspendedForCarPlay = false

    static var isEnabled: Bool {
        !suspendedForCarPlay
            && UserDefaults.standard.bool(forKey: "liveRewindEnabled")
            && UserDefaults.standard.bool(forKey: "liveRewindRetainChannels")
    }
    /// User-facing "channels to keep going" INCLUDING the one playing.
    static var maxChannels: Int {
        let v = UserDefaults.standard.integer(forKey: "liveRewindRetainCount")
        return min(5, max(1, v == 0 ? 2 : v))
    }

    /// Take over a still-running remuxer from a tile that is going away.
    func retain(key: String, channelID: String, channelName: String, remuxer: TSHLSRemuxer, localURL: URL) {
        guard Self.isEnabled else { remuxer.stop(); return }
        // Replace a stale entry for the same channel outright.
        if let idx = entries.firstIndex(where: { $0.key == key || $0.channelID == channelID }) {
            entries[idx].stopSession()
            entries.remove(at: idx)
        }
        remuxer.setRetained(true)
        remuxer.onReady = nil
        // The previous tile's handlers must not act for a retained channel:
        // its clean-close re-tune would restart whatever that tile shows
        // now. A retained connection never reconnects; a clean end (a
        // server-side terminate) releases it.
        remuxer.onFirstByte = nil
        remuxer.onIngestSilence = nil
        remuxer.reportsIngestStall = false
        remuxer.onIngestClosed = { [weak self] in
            Task { @MainActor in
                DebugLogger.shared.log(
                    "[AVP-RETAIN] retained '\(channelName)' ended by the server; released, no reconnect",
                    category: "Playback", level: .info)
                self?.drop(key: key)
            }
        }
        remuxer.onError = { [weak self] error in
            Task { @MainActor in
                DebugLogger.shared.log(
                    "[AVP-RETAIN] retained '\(channelName)' died (\(error)); dropping",
                    category: "Playback", level: .warning)
                self?.drop(key: key)
            }
        }
        let entry = Entry(key: key, channelID: channelID, channelName: channelName, remuxer: remuxer,
                          localURL: localURL, direct: nil, lastActiveAt: Date(), videoParams: nil)
        remuxer.onVideoParameters = { [weak self] w, h, fps, tenBit in
            Task { @MainActor in
                guard let self, let idx = self.entries.firstIndex(where: { $0.key == key }) else { return }
                self.entries[idx].videoParams = (w, h, fps, tenBit)
            }
        }
        entries.append(entry)
        DebugLogger.shared.log(
            "[AVP-RETAIN] keeping '\(channelName)' live in background (\(entries.count) retained, cap \(Self.maxChannels - 1))",
            category: "Playback", level: .info)
    }

    /// Take over a still-playing direct-HLS AVPlayer from a tile that is
    /// going away (iPhone 2026-10-11 18:56:54: X on a direct-HLS channel
    /// tore everything down because retention only held remuxers). The
    /// player keeps playing MUTED with no layer, so its server session
    /// stays alive; same cap, eviction, CarPlay and memory rules as a
    /// kept remuxer. A failed or server-ended item releases it.
    func retainDirectHLS(key: String, channelID: String, channelName: String, player: AVPlayer) {
        guard Self.isEnabled, player.currentItem != nil else {
            player.pause()
            player.replaceCurrentItem(with: nil)
            return
        }
        if let idx = entries.firstIndex(where: { $0.key == key || $0.channelID == channelID }) {
            entries[idx].stopSession()
            entries.remove(at: idx)
        }
        player.isMuted = true
        let held = RetainedDirectHLS(player: player)
        held.watch { [weak self] why in
            DebugLogger.shared.log(
                "[AVP-RETAIN] retained '\(channelName)' \(why) engine=directHLS; released, no reconnect",
                category: "Playback", level: .info)
            self?.drop(key: key)
        }
        if player.rate == 0 { player.play() }
        entries.append(Entry(key: key, channelID: channelID, channelName: channelName,
                             remuxer: nil, localURL: nil, direct: held,
                             lastActiveAt: Date(), videoParams: nil))
        DebugLogger.shared.log(
            "[AVP-RETAIN] keeping '\(channelName)' live in background engine=directHLS (\(entries.count) retained, cap \(Self.maxChannels - 1))",
            category: "Playback", level: .info)
    }

    /// A tile tuning this channel takes the running pipeline back, if
    /// kept. Channel id is the PRIMARY match: the URL key can drift
    /// between the flip-away snapshot and a fresh tune's resolution,
    /// and a missed adopt leaves a stale duplicate ingesting upstream
    /// (field find 2026-08-27: ESPNU playing AND listed as retained).
    /// Only an entry of the tile's engine is adopted; one of the other
    /// engine is stale and evictForNewActive drops it.
    func adopt(key: String, channelID: String, engine: Entry.Engine = .remuxTS) -> Entry? {
        guard let idx = entries.firstIndex(where: {
            ($0.channelID == channelID || $0.key == key) && $0.engine == engine
        }) else { return nil }
        var e = entries.remove(at: idx)
        e.lastActiveAt = Date()
        e.remuxer?.setRetained(false)
        e.direct?.unwatch()
        DebugLogger.shared.log(
            "[AVP-RETAIN] adopting '\(e.channelName)' engine=\(e.engine.rawValue) (\(e.engine == .directHLS ? "player still playing" : "window intact"); \(entries.count) still retained)",
            category: "Playback", level: .info)
        return e
    }

    /// A NEW channel is starting fresh: the active session takes one of
    /// the user's N slots, so retained entries shrink to N-1, oldest out
    /// ("open a 6th, the first drops off").
    func evictForNewActive(activeChannelID: String? = nil) {
        guard Self.isEnabled else { stopAll(reason: "retention disabled"); return }
        // Any entry for the channel being tuned is stale by definition
        // (the tile adopts BEFORE this runs; reaching here means adopt
        // missed or a duplicate survived) - kill it before it double-
        // ingests alongside the fresh session.
        if let id = activeChannelID, let idx = entries.firstIndex(where: { $0.channelID == id }) {
            let e = entries.remove(at: idx)
            e.stopSession()
            LiveUpstreamReleases.note(e.key)
            DebugLogger.shared.log(
                "[AVP-RETAIN] dropped stale entry for now-active '\(e.channelName)'",
                category: "Playback", level: .warning)
        }
        let keep = Self.maxChannels - 1
        while entries.count > keep {
            if let idx = entries.indices.min(by: { entries[$0].lastActiveAt < entries[$1].lastActiveAt }) {
                let e = entries.remove(at: idx)
                e.stopSession()
                LiveUpstreamReleases.note(e.key)
                DebugLogger.shared.log(
                    "[AVP-RETAIN] evicted oldest '\(e.channelName)' (over cap)",
                    category: "Playback", level: .info)
            } else { break }
        }
    }

    /// The user's Stop on the Kept Live card, Options rows or the tvOS
    /// status circle. Same release path as the server-ended case.
    func releaseByUser(channelID: String) {
        guard let e = entries.first(where: { $0.channelID == channelID }) else { return }
        DebugLogger.shared.log(
            "[AVP-RETAIN] released by user '\(e.channelName)'",
            category: "Playback", level: .info)
        drop(key: e.key)
    }

    /// Stop All on the Kept Live card or Options rows.
    func releaseAllByUser() {
        for e in entries {
            DebugLogger.shared.log(
                "[AVP-RETAIN] released by user '\(e.channelName)'",
                category: "Playback", level: .info)
        }
        stopAll(reason: "user (Stop All)")
    }

    func drop(key: String) {
        guard let idx = entries.firstIndex(where: { $0.key == key }) else { return }
        entries[idx].stopSession()
        LiveUpstreamReleases.note(key)
        entries.remove(at: idx)
    }

    func stopAll(reason: String) {
        guard !entries.isEmpty else { return }
        DebugLogger.shared.log(
            "[AVP-RETAIN] stopping all \(entries.count) retained channels (\(reason))",
            category: "Playback", level: .info)
        entries.forEach {
            $0.stopSession()
            LiveUpstreamReleases.note($0.key)
        }
        entries.removeAll()
    }
}

/// A direct-HLS AVPlayer held by LiveChannelRetention: playing muted with
/// no layer, watched for a failed or ended item until a tile adopts it.
@MainActor
final class RetainedDirectHLS {
    let player: AVPlayer
    private var tokens: [NSObjectProtocol] = []
    private var onEnd: ((String) -> Void)?

    init(player: AVPlayer) { self.player = player }

    func watch(onEnd: @escaping (String) -> Void) {
        unwatch()
        self.onEnd = onEnd
        guard let item = player.currentItem else { return }
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification,
                                     object: item, queue: .main) { [weak self] note in
            let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?
                .localizedDescription ?? "unknown"
            MainActor.assumeIsolated { self?.fire("died (\(err))") }
        })
        tokens.append(nc.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                     object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fire("ended by the server") }
        })
    }

    private func fire(_ why: String) {
        let cb = onEnd
        unwatch()
        cb?(why)
    }

    func unwatch() {
        tokens.forEach { NotificationCenter.default.removeObserver($0) }
        tokens.removeAll()
        onEnd = nil
    }

    func stop() {
        unwatch()
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
}

/// What the UI shows of the retained set: the Kept Live card above the tab
/// bar, the player's Kept Live options and the KEPT badges in the guide and
/// the channel list. Separate from LiveChannelRetention so the badges do not
/// re-render on its other publishes, and written only when the set changes
/// (an equal-value @Published write still re-renders every observer).
@MainActor
final class KeptLiveChannels: ObservableObject {
    static let shared = KeptLiveChannels()

    struct Channel: Equatable, Identifiable {
        let id: String          // guide channel id
        let name: String
        let logoURL: URL?
        let since: Date
    }

    @Published private(set) var channels: [Channel] = []
    @Published private(set) var ids: Set<String> = []

    private init() {}

    func sync(from entries: [LiveChannelRetention.Entry]) {
        let next: [Channel] = entries.map { e in
            // Reuse the logo already resolved for a channel that stays.
            let logo = channels.first(where: { $0.id == e.channelID })?.logoURL
                ?? ChannelStore.shared.channels.first(where: { $0.id == e.channelID })?.logoURL
            return Channel(id: e.channelID, name: e.channelName, logoURL: logo, since: e.retainedAt)
        }
        if next != channels { channels = next }
        let nextIDs = Set(next.map(\.id))
        if nextIDs != ids { ids = nextIDs }
    }

    /// Tune a kept channel: the same path as a re-tune, so the tile adopts
    /// the running remuxer with its window intact.
    func tune(_ channel: Channel) {
        DebugLogger.shared.log(
            "[AVP-RETAIN] tune from Kept Live '\(channel.name)'",
            category: "Playback", level: .info)
        NotificationCenter.default.post(
            name: .aerioOpenChannel, object: nil,
            userInfo: ["channelID": channel.id])
    }
}

/// Upstreams released in the last few seconds, by ANY tile or by channel
/// retention. Dispatcharr drops a provider connection asynchronously, so
/// re-opening a channel the app JUST let go of is what draws the 503
/// "max connections" (session.txt:3546-3550, 2026-09-11). Re-opening a
/// channel nobody was holding needs no such wait, which is why the flip
/// path settles only on a hit here (session3: every flip was paying a
/// blanket 1.16 s for a case that almost never applies).
@MainActor
enum LiveUpstreamReleases {
    private static var released: [(key: String, at: Date)] = []

    static func note(_ key: String) {
        prune()
        released.append((key: key, at: Date()))
    }

    static func releasedRecently(_ key: String, within: TimeInterval = 5) -> Bool {
        prune()
        return released.contains { $0.key == key && Date().timeIntervalSince($0.at) < within }
    }

    private static func prune() {
        released.removeAll { Date().timeIntervalSince($0.at) > 10 }
    }
}

/// Process-lifetime cache of a Dispatcharr channel's member-stream ids
/// (highest priority first), keyed by the channel's INTEGER pk. The
/// no-first-byte failover walk (s7_86.txt:353-395) must not spend a
/// round trip on the list every time it steps, and the list changes only
/// when the server's M3U sources are re-scanned.
@MainActor
enum LiveFailoverStreamCache {
    private static var byChannel: [Int: [Int]] = [:]

    static func cached(_ channelPK: Int) -> [Int]? {
        guard let ids = byChannel[channelPK], !ids.isEmpty else { return nil }
        return ids
    }

    static func store(_ ids: [Int], for channelPK: Int) {
        // Never cache an empty answer: the brief's refetch-if-empty rule.
        guard !ids.isEmpty else { return }
        byChannel[channelPK] = ids
    }
}

/// One 250 ms poll of whichever byte source a loading tile is using.
/// `connectedAt` is nil until the source's HTTP response has landed
/// (the AVPlayer access-log source has no such timestamp: it reports
/// connected with a nil date and the line times from its own clock).
struct LoadingDetailSample {
    var connected: Bool
    var bytes: Int64
    var connectedAt: Date?
}

/// The small line under a loading spinner that says what the network is
/// actually doing (Logan 2026-09-11: a slow server must LOOK like a slow
/// server instead of a broken player). Mounted only while the status
/// text is non-nil, so its own lifetime IS the "statusText went nil ->
/// non-nil" clock the 3 s delay is keyed to; a change between two
/// non-nil status texts leaves it mounted and the clock running.
/// Side insets of a tile's centered message text, shared by the loading
/// status line and the stop-notice card so both wrap at the same width.
enum TileMessageInsets {
    /// On the text itself.
    static func text(compact: Bool) -> CGFloat { compact ? 8 : 24 }
    /// On the stack that holds it.
    static func stack(compact: Bool) -> CGFloat { compact ? 12 : 32 }
}

struct LoadingDetailLine: View {
    /// Current status text, watched only for the failover step ("Trying
    /// another stream..."), which restarts the waiting counter.
    let statusText: String
    /// Small tile (Multiview grid cell): fewer lines for a failure sentence.
    var compact: Bool = false
    /// Live standing retry: the failure's one sentence, shown in place of
    /// "Connecting to server" (PlaybackFailure.retryDetailLine). Polled on
    /// every tick; nil outside a standing retry, so a first connect and
    /// the fast retries keep the normal line.
    var failureDetail: () -> String? = { nil }
    /// Polled on every tick; never captured, because the tile's byte
    /// source can be swapped out under it (failover, MKV -> direct).
    let sample: () -> LoadingDetailSample

    @State private var detail: String?
    @State private var showsFailure = false
    @State private var appearedAt = Date()
    /// Fallback connection clock for sources with no response timestamp,
    /// and the failover step's restart point.
    @State private var stepStartedAt: Date?
    @State private var connectedFallbackAt: Date?
    private let tick = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    var body: some View {
        Text(detail ?? " ")
            .scaledFont(.caption2)
            .foregroundColor(.white.opacity(0.55))
            .monospacedDigit()
            // A failure sentence wraps like the status line above it
            // (whole words); the byte counter stays one line.
            .multilineTextAlignment(.center)
            .lineLimit(showsFailure ? (compact ? 2 : 3) : 1)
            .padding(.horizontal, showsFailure ? TileMessageInsets.text(compact: compact) : 0)
            .opacity(detail == nil ? 0 : 1)
            .onAppear { appearedAt = Date(); refresh() }
            .onReceive(tick) { _ in refresh() }
            .onChange(of: statusText) { _, new in
                if new.contains("Trying another stream") {
                    stepStartedAt = Date()
                    connectedFallbackAt = nil
                }
            }
    }

    private func refresh() {
        let s = sample()
        // Standing retry with nothing connected: say why the channel is
        // not playing. Not held back; the tile already failed.
        if !s.connected, let failure = failureDetail() {
            if !showsFailure { showsFailure = true }
            if failure != detail { detail = failure }
            return
        }
        if showsFailure { showsFailure = false }
        // Held back 3 s: a tune that completes promptly never shows a
        // line at all, so the detail only appears when there is genuinely
        // something to explain.
        guard Date().timeIntervalSince(appearedAt) >= 3.0 else {
            if detail != nil { detail = nil }
            return
        }
        var next: String
        if !s.connected {
            next = "Connecting to server"
        } else if s.bytes <= 0 {
            if connectedFallbackAt == nil { connectedFallbackAt = Date() }
            let base = [s.connectedAt, stepStartedAt, connectedFallbackAt]
                .compactMap { $0 }.max() ?? Date()
            let secs = max(0, Int(Date().timeIntervalSince(base)))
            next = "Waiting for stream data  \(secs) s"
        } else {
            next = Self.received(s.bytes)
        }
        if next != detail { detail = next }
    }

    /// KB below 1 MB, one decimal MB below 1024 MB, one decimal GB above.
    static func received(_ bytes: Int64) -> String {
        if bytes < 1_048_576 { return "Received \(bytes / 1024) KB" }
        let mb = Double(bytes) / 1_048_576
        if mb < 1024 { return String(format: "Received %.1f MB", mb) }
        return String(format: "Received %.1f GB", mb / 1024)
    }
}

/// How a tune may call a video-declaring PMT audio-only (GH AerioTV#90).
///
/// Hard rule (Logan 2026-10-14): a regular video channel is never started
/// audio-only by this. The two fast cases need strong evidence:
/// - `requested`: Radio Mode is on (a Radio Mode start, a guide or list
///   pick in Radio Mode, or a sheet Channel Up / Down). The user chose
///   audio, so the first audio PES starts the program.
/// - `remembered`: an earlier tune of this exact channel URL was called
///   audio-only (PMT without video, or the full 3 s / 4 s grace) and no
///   video has been seen on it since (`AudioOnlyChannelMemory`, 7 day TTL).
///   2 s of audio PTS plus 1 s of wall time with zero video packets.
/// - `unknown`: everything else. Unchanged 3 s audio PTS AND 4 s wall time.
/// Video after a remembered or unknown call restarts the tune as video
/// and clears the memory.
///
/// - `declared`: the backend flags the channel radio (Dispatcharr
///   `effective_is_radio`, M3U `radio="true"`, Xtream `radio_streams`)
///   and Radio Mode is off (a plain Watch of it). Same first-audio-PES
///   cut as `requested`; video turning up later restarts the tune as
///   video (safety net). Never reads or writes AudioOnlyChannelMemory.
enum AudioOnlyStartPolicy: Equatable {
    case unknown, remembered, requested, declared

    var logName: String {
        switch self {
        case .unknown: return "unknown (3 s audio / 4 s wall grace)"
        case .remembered: return "remembered audio-only (2 s audio / 1 s wall)"
        case .requested: return "Radio Mode requested (no video wait)"
        case .declared: return "declared radio channel (no video wait)"
        }
    }

    static func current(forKey key: String) -> AudioOnlyStartPolicy {
        if AudioOnlyTuneIntent.shared.radioRequested { return .requested }
        if DeclaredRadioChannels.shared.contains(key) { return .declared }
        return AudioOnlyChannelMemory.isRemembered(key) ? .remembered : .unknown
    }
}

/// Ingest URLs of the loaded channels the backend declares radio, keyed
/// by path and query (host-independent, so a LAN/WAN failover base still
/// matches). Rebuilt on every channel list publish.
final class DeclaredRadioChannels: @unchecked Sendable {
    static let shared = DeclaredRadioChannels()
    private let lock = NSLock()
    private var keys: Set<String> = []
    /// Flagged channels that showed video on a declared tune this app
    /// run: later tunes use the normal path, so the safety-net restart
    /// cannot loop back into another audio-only cut.
    private var videoSeen: Set<String> = []

    static func key(_ url: URL) -> String {
        let q = url.query.map { "?\($0)" } ?? ""
        return url.path + q
    }

    func update(from channels: [ChannelDisplayItem]) {
        var next = Set<String>()
        for ch in channels where ch.isRadio {
            for u in ch.streamURLs { next.insert(Self.key(u)) }
        }
        lock.lock(); keys = next; lock.unlock()
    }

    func contains(_ urlString: String) -> Bool {
        guard let url = URL(string: urlString) else { return false }
        let k = Self.key(url)
        lock.lock(); defer { lock.unlock() }
        return keys.contains(k) && !videoSeen.contains(k)
    }

    func noteVideoSeen(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        let k = Self.key(url)
        lock.lock(); videoSeen.insert(k); lock.unlock()
        debugLog("[TS-REMUX] declared radio channel carries video; next tunes use the normal start")
    }
}

/// Thread-safe Radio Mode intent, read by the remuxer when a tune starts.
final class AudioOnlyTuneIntent: @unchecked Sendable {
    static let shared = AudioOnlyTuneIntent()
    private let lock = NSLock()
    private var requested = false
    private var cutActive = false

    /// Mirrors RadioModeSession.isActive.
    var radioRequested: Bool {
        get { lock.lock(); defer { lock.unlock() }; return requested }
        set { lock.lock(); requested = newValue; lock.unlock() }
    }
    /// A Radio Mode tune is cutting audio-only over a PMT that declares a
    /// video PID: Switch to Video Mode must restart it as a video program.
    var requestedCutActive: Bool {
        lock.lock(); defer { lock.unlock() }; return cutActive
    }
    func setRequestedCutActive(_ on: Bool) {
        lock.lock(); cutActive = on; lock.unlock()
    }
}

/// Per-channel memory "this channel was audio-only", keyed by ingest URL.
/// Device-local like LiveFirstByteLearner. Cleared the moment the channel
/// shows a video packet.
enum AudioOnlyChannelMemory {
    private static let defaultsKey = "playback.audioOnlyChannelsAt"
    static let ttl: TimeInterval = 7 * 24 * 60 * 60
    private static let maxEntries = 400

    static func isRemembered(_ key: String) -> Bool {
        let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]
        guard let stamp = map?[key] else { return false }
        let age = Date().timeIntervalSince1970 - stamp
        return age >= 0 && age < ttl
    }

    static func remember(_ key: String) {
        guard !key.isEmpty else { return }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]) ?? [:]
        let now = Date().timeIntervalSince1970
        map = map.filter { now - $0.value < ttl }
        if map.count >= maxEntries { map.removeAll() }
        let known = map[key] != nil
        map[key] = now
        UserDefaults.standard.set(map, forKey: defaultsKey)
        if !known { debugLog("[TS-REMUX] audio-only channel remembered (next tune starts after 2 s of audio)") }
    }

    static func forget(_ key: String, reason: String) {
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]) ?? [:]
        guard map.removeValue(forKey: key) != nil else { return }
        UserDefaults.standard.set(map, forKey: defaultsKey)
        debugLog("[TS-REMUX] audio-only channel memory cleared: \(reason)")
    }
}

extension Notification.Name {
    /// Switch to Video Mode on a Radio Mode tune that cut audio-only over
    /// a video-declaring PMT: the live tile restarts as a video program.
    static let aerioRadioRestartAsVideo = Notification.Name("AerioRadioRestartAsVideo")
}

/// Per-channel learned time-to-first-byte for the live silent-start
/// deadline (see `AVPlayerMultiviewTile.armFirstByteDeadline`).
///
/// Glitzbr 2026-09-15: over-the-air HDHomeRun channels through
/// Dispatcharr have to LOCK A TUNER before a single byte exists, and a
/// 12 s client deadline walked away from a working-but-slow source onto
/// much worse backups. A channel that has historically taken a long time
/// to produce its first byte earns a proportionally longer budget on
/// later tunes, with a ceiling so one pathological sample cannot stretch
/// the wait forever and a TTL so a one-off slow start is forgotten.
///
/// Storage is deliberately the SAME shape as `LiveEdgeHoldback`: a
/// UserDefaults dictionary of values plus a SEPARATE dictionary of learn
/// stamps, bounded entry count, expiry read by the reader. Device-local,
/// never synced: like the learned hold-back this is a property of THIS
/// device's network and provider path.
enum LiveFirstByteLearner {
    private static let defaultsKey = "playback.liveFirstByte"
    private static let learnedAtKey = "playback.liveFirstByteAt"

    /// Ceiling on a single learned sample (seconds).
    static let maxLearned: Double = 45
    /// Past this a learned value is ignored and relearned: a tuner's lock
    /// time is a property of the channel, not of one session.
    static let ttl: TimeInterval = 24 * 60 * 60
    /// A faster start pulls the learned value down by half the difference.
    private static let decayShare: Double = 0.5
    private static let maxEntries = 400

    /// This channel's learned time-to-first-byte in seconds, or nil when
    /// nothing is known or the value has expired.
    static func learned(for key: String) -> Double? {
        let map = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]
        guard let value = map?[key], value > 0 else { return nil }
        let stamps = UserDefaults.standard.dictionary(forKey: learnedAtKey) as? [String: Double]
        guard let stamp = stamps?[key] else { forget(key); return nil }
        let age = Date().timeIntervalSince1970 - stamp
        guard age >= 0, age < ttl else { forget(key); return nil }
        return value
    }

    /// Record a SUCCESSFUL time-to-first-byte. The stored value is a
    /// decayed maximum: a slower start raises it at once (that is the
    /// case we must not walk away from), a faster start pulls it down
    /// gradually, so one bad tune does not pin the channel and one good
    /// tune does not erase a genuinely slow tuner.
    static func record(_ seconds: Double, for key: String) {
        guard seconds > 0, !key.isEmpty else { return }
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]) ?? [:]
        var stamps = (UserDefaults.standard.dictionary(forKey: learnedAtKey) as? [String: Double]) ?? [:]
        let now = Date().timeIntervalSince1970
        let previous = map[key]
        let expired = (now - (stamps[key] ?? 0)) > ttl
        let next: Double
        if let previous, !expired, seconds < previous {
            next = previous - (previous - seconds) * decayShare
        } else {
            next = seconds
        }
        let value = min(max(next, 0.001), maxLearned)
        map[key] = value
        stamps[key] = now
        if map.count > maxEntries { map = [key: value]; stamps = [key: now] }
        stamps = stamps.filter { map[$0.key] != nil }
        UserDefaults.standard.set(map, forKey: defaultsKey)
        UserDefaults.standard.set(stamps, forKey: learnedAtKey)
        debugLog(String(format: "[FAILOVER] learned first byte %.1fs (observed %.1fs, TTL %.0fh)",
                        value, seconds, ttl / 3600))
    }

    /// Drop one stale learned value with its stamp, so an expired entry
    /// is not re-read on every tune of that channel.
    private static func forget(_ key: String) {
        var map = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Double]) ?? [:]
        var stamps = (UserDefaults.standard.dictionary(forKey: learnedAtKey) as? [String: Double]) ?? [:]
        guard map.removeValue(forKey: key) != nil || stamps.removeValue(forKey: key) != nil else { return }
        UserDefaults.standard.set(map, forKey: defaultsKey)
        UserDefaults.standard.set(stamps, forKey: learnedAtKey)
    }
}

#if os(iOS)
/// Background grace window for live tiles (shade / Control Center pulls).
/// Well under iOS's ~30 s background task allowance.
enum AVPBackgroundGrace {
    static let seconds: TimeInterval = 20
}
#endif

struct AVPlayerMultiviewTile: View {
    /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
    @ObservedObject private var themeLive = ThemeManager.shared
    /// The owning tile's id; mute state derives from comparing this to
    /// the store's audioTileID LIVE (never from a captured snapshot,
    /// see the audio note below).
    #if os(iOS)
    /// Spinner while the video comes back after Radio Mode.
    @ObservedObject private var radioSession = RadioModeSession.shared
    #endif
    let tileID: String
    let streamURL: URL
    let headers: [String: String]
    let shouldPause: Bool
    let channelName: String
    /// The GUIDE channel id (tile.item.id). NOT tileID: a tile's id is
    /// pinned at seed and survives in-place channel flips, so it names
    /// the ORIGINAL channel forever - keying retention on it made the
    /// first flip adopt the just-retained old channel back (black
    /// screen, 2026-08-27). This is the retention identity and the
    /// Jump-to-Channel deep-link target.
    var channelID: String = ""
    /// Dispatcharr channel identity for the no-first-byte failover walk
    /// (s7_86.txt:353-395): the INTEGER pk keys the member-streams list,
    /// the uuid keys change_stream. Both nil off Dispatcharr Direct
    /// Connect, which leaves the tile on its existing retry path.
    var dispatcharrChannelPK: Int? = nil
    var dispatcharrChannelUUID: String? = nil
    /// Channel logo, shown in place of the video surface when the live
    /// source turns out to be an audio-only program (GH #90, radio).
    var channelLogoURL: URL? = nil

    /// VOD tile: route MP4 direct / MKV through MKVVODServer, apply the
    /// resume offset, and never treat the URL as a live TS stream.
    var isVOD: Bool = false
    /// In-progress server recording over its live-style HLS playlist.
    /// Plays direct (AVPlayer speaks HLS natively - no remuxer, no MKV
    /// server) with the driver in DVR-window mode: growing scrubber,
    /// live-edge default, exact seeks anywhere in the recorded window.
    var isDVR: Bool = false
    /// Resume offset handed straight from tile.resumePositionMs. The
    /// progress-store copy (explicitResumeMs) is applied by the PARENT
    /// view's onAppear, which fires AFTER this child's - so a player
    /// started synchronously in start() (direct HLS/MP4) read nil and
    /// never seeked (field find 2026-08-27: DVR resume landed at the
    /// live edge). The store copy still wins when present (version
    /// switches update it mid-session); this is the launch fallback.
    var resumePositionMs: Int32? = nil
    /// Catch-up replay payload (.catchup tiles): archive TS window with
    /// the mpv-parity re-tune seek model. The remuxer's single plain GET
    /// is exactly the transport contract the archive needs (one session,
    /// no range probes, no duration probe).
    var catchup: CatchupPlayback? = nil
    /// The per-tile store the container chrome binds to (scrubber,
    /// play-pause, track pickers, stream info). AVPlayerProgressDriver
    /// feeds it from this tile's AVPlayer, so the unified chrome works
    /// identically over an AVPlayer tile as over an mpv tile.
    let progressStore: PlayerProgressStore
    /// Solo/fullscreen tile: arm Picture in Picture on the video layer
    /// (grid tiles never PiP, mpv-path parity). Passed by the parent as
    /// isSoleTile so the flag tracks tile-count changes.
    var pipEnabled: Bool = false
    /// Solo/fullscreen tile: the status line takes the stop-notice card's
    /// full-size insets; grid tiles take its compact ones.
    var isSoleTile: Bool = false
    /// Parent flips this tile back to the mpv engine.
    let onEngineFallback: (String) -> Void

    @State private var player: AVPlayer?
    @State private var driver: AVPlayerProgressDriver?
    @State private var remuxer: TSHLSRemuxer?
    /// Live direct-HLS tile that failed on the server's redirect target
    /// (field 2026-09-03: a Redirect stream profile 302s to raw upstream
    /// TS, AVPlayer -11850): the same channel re-tuned once through the
    /// on-device TS remux, on the URL without the HLS upgrade.
    @State private var directHLSFallbackURL: URL?
    /// jonzey231/AerioTV-Android#159: a Redirect-profile live URL whose
    /// target answered an HLS playlist. start() plays it through direct
    /// HLS (without Dispatcharr's auth headers when a hop dropped them:
    /// another host or port, or https to http) instead of the TS remux.
    /// Cleared on a channel flip.
    @State private var redirectHLSTarget: (url: URL, signInDropped: Bool)?
    /// Developer Force HLS: when the forced direct-HLS tile started, for
    /// the [FORCE-HLS] first-frame time. Nil on every other path.
    @State private var forceHLSStartedAt: Date?
    /// Developer Force HLS: the server session behind the token playlist
    /// AVPlayer is playing, ended with DELETE on stop so the client does not
    /// linger for the ghost reaper (and count against stream_limit).
    @State private var forceHLSSession: HLSSessionResolver.Resolved?
    /// Developer Force HLS: the channel the direct-HLS AVPlayer is playing,
    /// snapshotted at start() (a flip's onChange has already advanced
    /// streamURL by the time stop() runs). `key` is the plain TS URL, the
    /// same key a later re-tune of a Kept Live channel adopts under.
    @State private var forceHLSKeep: (key: String, channelID: String, name: String)?
    private var liveSourceURL: URL { directHLSFallbackURL ?? streamURL }
    @State private var mkvServer: MKVVODServer?
    @State private var statusText: String?
    /// Terminal playback failure shown when mpv is disabled: a plain
    /// English explanation (PlaybackFailure). The raw internal reason goes
    /// to the debug log only: a user's screenshot of the card must never
    /// show their server address or a raw player error. Distinct from
    /// statusText, which means loading.
    struct TileError {
        let title: String
        let message: String
        /// Which provider copy was playing ("#1 Primary · 8.0 Mbps"),
        /// nil outside a version-switching session. Field ask
        /// 2026-08-26: the card must say WHICH version failed.
        let version: String?
    }
    @State private var tileError: TileError?
    /// One silent re-index retry per stream URL for index/media
    /// mismatches (provider rotating the file behind the URL). Reset on
    /// URL change so every copy gets its own retry.
    /// Budget 2 (was a one-shot): Dispatcharr's per-connection VOD
    /// failover can serve a DIFFERENT provider copy under the same URL
    /// mid-session, so a fresh re-index can land on a copy whose cues
    /// disagree with the next connection's media again (field
    /// 2026-08-29, Thor #6: first mismatch retried at 1min, second at
    /// 3.6min went straight to the card). Two fresh pipelines before
    /// giving up absorbs a one-time flip AND a flip-back.
    @State private var mismatchAutoRetries = 0
    /// Fresh pipelines already spent on "sound, no picture" for this tune
    /// (NoPictureLadder). Back to 0 on a channel change, Retry, and a
    /// picture with a known size.
    @State private var noPictureRetries = 0
    /// Server-busy (HTTP 502/503) retries at tile start, with backoff:
    /// Dispatcharr answers 503 while it is still tearing down the previous
    /// connection for the same channel (fullscreen -> multiview tile, fast
    /// swap-back), which takes a few seconds; three 1s retries all landed
    /// inside that window (FS1, Logan 2026-09-02).
    @State private var serverBusyRetries = 0
    /// Same-URL retries spent on Dispatcharr's "Channel is stopping,
    /// retry shortly" 503 (Logan 2026-09-12). That 503 is the proxy
    /// tearing down the PREVIOUS session for this channel - a cast that
    /// just ended, a fast flip back - so the same URL is the right URL;
    /// it only needs the teardown to drain. Reset on a user tune.
    @State private var channelStoppingRetries = 0
    /// Seconds already spent waiting on "Channel is stopping".
    @State private var channelStoppingWaited: Double = 0
    /// Live Rewind armed for this tile: the remuxer was created with a
    /// spill window (solo live + setting on), so the driver runs in
    /// rewind-window mode and LiveRewindEngine mirrors the window for
    /// the chrome. Dropped when a second tile joins (grid chrome has no
    /// scrubber; the spill ring keeps running, disk-bounded).
    @State private var liveRewindArmed = false
    /// Solo live direct-HLS session (not Force HLS) that Kept Live may
    /// hand to LiveChannelRetention when the tile goes away or flips.
    @State private var directHLSRetainable = false
    /// Solo live tile on direct HLS: the server playlist's own sliding
    /// window (AVPlayer seekableTimeRanges) drives the same Live Rewind
    /// chrome the remux spill does, so the full transport row shows on
    /// every live engine (Logan 2026-11-02).
    @State private var directHLSWindowArmed = false
    /// Identity of the session THIS tile is actually running, snapshotted
    /// at start(). stop() retains under these - NEVER under the struct's
    /// current streamURL/channelID, which a channel-flip onChange has
    /// already advanced to the INCOMING channel (two field black-screens
    /// from exactly that trap, 2026-08-27).
    @State private var sessionRetainKey: String?
    @State private var sessionRetainChannelID: String?
    @State private var sessionRetainName: String?
    /// Catch-up: programme-relative ms offset of the CURRENT window and
    /// the (re-minted/rebuilt) URL serving it. streamURL stays the
    /// original programme-start URL.
    @State private var catchupBaseMs: Int32 = 0
    @State private var catchupURL: URL?
    /// The stored catch-up resume offset is applied once per tile.
    @State private var catchupResumeApplied = false
    @State private var catchupMintInFlight = false
    @State private var lastCatchupReportAt = Date.distantPast
    /// Position of the last dead-pipeline reconnect; a fresh reconnect
    /// is allowed only after 15s of real progress past it.
    @State private var lastCatchupReconnectMs: Int32 = -1
    /// The pipeline was quiesced by didEnterBackground (PiP inactive):
    /// ingest + loopback sockets die under app suspension anyway, so the
    /// tile tears down CLEANLY on the way out (freeing the provider
    /// slot) instead of waking up to "ingest failed: The request timed
    /// out." + a -12888 stale playlist and the error card (field
    /// 2026-08-29). willEnterForeground rebuilds the pipeline.
    @State private var backgroundSuspended = false
    #if os(iOS)
    /// Set only for the synchronous resumeFromBackground -> start() call, so
    /// the CarPlay background deferral in start() lets the rebuild through.
    /// A reference box: a @State Bool written and read in the same call is
    /// not guaranteed to read back the new value.
    @State private var resumeFlag = CarPlayResumeFlag()
    #endif
    /// Position saved at quiesce for kinds that can resume in place.
    @State private var backgroundResumeMs: Int32 = 0
    #if os(iOS)
    /// Background grace (2026-10-04): a notification shade or Control
    /// Center pull backgrounds the scene for a second or two. The tile
    /// keeps its pipeline alive under a UIApplication background task
    /// for AVPBackgroundGrace.seconds, so a quick return is a resume,
    /// not a rebuild. Expiry quiesces exactly as before.
    @State private var graceTaskID: UIBackgroundTaskIdentifier = .invalid
    @State private var graceTimer: DispatchWorkItem?
    @State private var graceStartedAt: Date?
    /// True when the grace paused a playing player (resume plays it).
    @State private var gracePausedPlayer = false
    /// Live edge offset (seconds behind the seekable end) at pause.
    @State private var graceEdgeOffset: Double = -1
    #endif
    /// Previous isPiPActive, to catch "PiP closed while the app is
    /// still backgrounded" - the ONE path where suspension arrives with
    /// no didEnterBackground left to quiesce for it.
    @State private var pipWasActive = false
    /// Harvested-cue subtitle state for MKV VOD playback (see
    /// AVPSubtitleCueStore). A class ref, so the server callbacks can
    /// capture it directly without the stale-struct hazard below.
    @StateObject private var subtitleStore = AVPSubtitleCueStore()
    /// AUDIO CORRECTNESS: the remuxer's onReady closure captures this
    /// view struct BY VALUE at start() time. Adding tiles moves
    /// audioTileID to the newest tile while older tiles' remuxers are
    /// still spinning up, so a closure that calls startPlayer directly
    /// would create the player from a STALE "I own audio" snapshot,
    /// unmuted. Multiple unmuted tiles was the audible result on
    /// device. Routing READY through @State (shared storage across
    /// struct copies) makes startPlayer run from onChange on the FRESH
    /// struct, and the mute decision reads the store at that moment.
    @State private var readyLocalURL: URL?
    /// KVO on the item's presentationSize; registers the tile's real
    /// video aspect with the store so the focus border hugs the video.
    @State private var sizeObservation: AnyCancellable?
    /// Fires a few seconds after start: if the item became ready but never
    /// reported a video size, the stream is audio-only to AVFoundation
    /// (e.g. HEVC carried in MPEG-TS HLS) and we fall the tile back to mpv.
    @State private var stallWatchdog: AVPStallWatchdog?
    #if os(iOS)
    /// AirPlay LAN handoff for this tile (2026-09-21 rebuild).
    @State private var airPlayDelivery = AirPlayTileDelivery()
    /// AirPlay for an on-demand item the relay serves: the receiver gets
    /// the server's own URL without the key (RelayVODAirPlayHandover).
    @State private var vodAirPlayHandover: RelayVODAirPlayHandover?
    /// A mid-play pick the format gate already let through: the restart for
    /// the receiver carries that verdict for this URL instead of probing
    /// the formats again (one start only; cleared when read).
    @State private var vodAirPlayRestartURL: URL?
    /// A restart for the receiver whose take timed out: this URL starts
    /// once more on this device (relay, key, external held off) with no
    /// receiver decision at start; only a new pick tries the receiver again.
    @State private var vodAirPlayLocalRestartURL: URL?
    /// AirPlay for an MKV movie or episode (loopback remux): kept on this
    /// device for a known non-Apple receiver (MKVVODAirPlayGate).
    @State private var mkvAirPlayGate: MKVVODAirPlayGate?
    /// This tune already rebuilt its pipeline for an AirPlay pick (one
    /// per tune; a channel change clears it).
    @State private var airPlayReceiverRebuildUsed = false
    /// An in-place AirPlay flip retargeted the remuxer and the new
    /// channel has not stored its first segment yet; a codec-gate failure
    /// in that window re-tunes the classic way instead of failing the tile.
    @State private var inPlaceFlipAwaitingSource = false
    #endif
    #if os(tvOS)
    /// The display manager our criteria landed on, for teardown. Mirrors
    /// the mpv path's clearDisplayCriteria bookkeeping.
    @State private var appliedDisplayManager: AVDisplayManager?
    #endif
    /// Set by stop(). Device log 2026-09-03 18:33: Menu two seconds into
    /// an MKV movie tore the tile down, then the still-running prepare
    /// finished and applied HDR display criteria with no tile left to
    /// clear them (the panel stayed in HDR). Late applies are dropped.
    /// Declared on every platform (start/stop touch it unconditionally).
    @State private var tileStopped = false
    /// Clean-close reconnect ladder (immediate, 5 s, 15 s, 30 s, then 60 s)
    /// with "Reconnecting" showing. A live stream is never abandoned on a
    /// guess: only a VERIFIED session-limit reading stops it (see
    /// DispatcharrSessionLimitVerifier). Cleared with the failover walk
    /// (teardown / user tune) and by Retry.
    @State private var cleanEndPolicy = LiveCleanEndPolicy()
    /// When this tile itself let go of the channel's previous session
    /// (direct HLS fallback to TS, or a re-tune after the server closed
    /// the stream). A "Channel is stopping" answer right after that is the
    /// server draining OUR session, so it is waited out on the same URL
    /// and never escalated into the stream walk (device 2026-11-03
    /// 17:42:26 and 2026-11-04 10:39:02).
    @State private var selfReleasedAt: Date?
    /// When the session that is playing now was opened, for the verifier's
    /// "a newer session took our slot" test.
    @State private var liveSessionStartedAt = Date()
    /// Live stall state: the remuxer's latched silence signal, and the
    /// token that keeps exactly one buffer-evaluation loop running.
    @State private var ingestSilent = false
    @State private var stallEvalToken = UUID()
    /// Standing slow retry for a live tile whose fast retries ran out
    /// (review 2026-09-11 section 2 proposal 3): ESPNews HD died at
    /// 15:05:36 and the tile stayed dead for 5 minutes 6 seconds
    /// (session.txt:3610-3619) because nothing tried again. Cancelled by
    /// bumping `teardownToken` on teardown or a channel change.
    @State private var standingRetries = 0
    /// Retries after a stream 429 lockout (stream-429-spec.md): each waits
    /// out the shared pause with a countdown; past RateLimitRetry's budget
    /// the tile shows the rate-limit card instead.
    @State private var streamLockoutRetries = 0
    /// Broker rounds this open took after a stream 401 (StreamKeyGate.retriesPerOpen).
    @State private var streamAuthRetries = 0
    /// Guide channel id of a live stream that failed (standing retry or
    /// the terminal card) and has not shown a frame since. stop() never
    /// hands that channel to Keep Recent Channels Live.
    @State private var failedChannelID: String?
    @State private var teardownToken = UUID()
    /// First-byte deadline / stream-failover walk (s7_86.txt:353-395).
    /// ESPN2 HD opened its ingest at 18:37:12 and delivered ZERO bytes:
    /// URLSession sat on its 30 s timeout, the auto-retry's fresh
    /// pipeline was silent for another 12 s, and Dispatcharr's own
    /// health checks cannot fail a connected-but-silent stream over for
    /// about 75 s (60 s channel_init_grace_period + 3 checks at 5 s).
    /// So the CLIENT walks the channel's member streams instead.
    @State private var firstByteSeen = false
    /// Re-rolled every time the deadline is armed; a fired timer whose
    /// token moved on is a stale one and does nothing.
    @State private var firstByteDeadlineToken = UUID()
    /// When the CURRENT silent-start deadline was armed, and the budget
    /// it is running with (seconds of SILENCE, see armFirstByteDeadline).
    @State private var firstByteArmedAt: Date?
    @State private var firstByteBudget: Double = 28
    /// When THIS tune first armed a deadline, so a learned
    /// time-to-first-byte measures the whole tap-to-first-byte rather
    /// than just the last walk step.
    @State private var tuneStartedAt: Date?
    /// Streams already walked this tune, so the walk never revisits one.
    @State private var failoverTriedStreamIDs: Set<Int> = []
    /// The stream the walk believes is live right now (seeded from
    /// /status.url on the first step, then from our own change_stream).
    @State private var failoverCurrentStreamID: Int?
    /// Steps taken this tune, for the recovery log line.
    @State private var failoverSteps = 0
    @State private var failoverInFlight = false
    @State private var failoverStartedAt: Date?
    /// Display-mode switch deferred until the first frame is on screen
    /// (review section 1 proposal 6): the HDMI mode change used to land
    /// mid-tune and stalled the remuxer for 3.99 s on the session's worst
    /// tune (session.txt:3375-3380).
    @State private var pendingDisplayCriteria: (width: Int, height: Int, fps: Double, tenBit: Bool)?
    @State private var firstFrameSeen = false
    /// The playing remuxed source is an audio-only program (GH #90):
    /// the tile draws the channel logo instead of a black video layer.
    @State private var audioOnlyProgram = false
    /// Video Scale: gravity for this tile's layer, kept in step with the
    /// shared store (Fill only when this tile owns the whole screen and
    /// PiP is not driving it).
    @State private var tileGravity: AVLayerVideoGravity = .resizeAspect

    /// Single place the tile's video gravity is decided, so a device log
    /// proves a Video Scale pill actually reached the layer.
    private func applyTileGravity(mode: VideoAspectMode,
                                  allowsFill: Bool,
                                  pipActive: Bool) {
        let gravity: AVLayerVideoGravity =
            (allowsFill && !pipActive) ? mode.videoGravity : .resizeAspect
        tileGravity = gravity
        debugLog("[VIDEO-SCALE] applied \(mode.rawValue) gravity=\(gravity.rawValue) tile=\(tileID) allowsFill=\(allowsFill) pip=\(pipActive)")
    }

    /// Audio-only program (GH #90): the channel logo (music note when the
    /// channel has none), the channel name and "Audio Only", sized to the
    /// tile so a Multiview grid cell reads the same as fullscreen. Android
    /// parity: gradient #1C2230 to #07080C, logo 40 percent of the shorter
    /// side solo, 55 percent in a grid tile, captions from 160 pt tall.
    #if os(iOS)
    /// Hands the remuxer this channel's audio-only card for the AirPlay LAN
    /// copy (used only once the program turns out audio-only). Always true,
    /// so it can sit in a condition list.
    @discardableResult
    private func setLANCard(on mux: TSHLSRemuxer) -> Bool {
        let name = channelName
        let logo = channelLogoURL
        mux.setLANCardRenderer(key: "\(name)|\(logo?.absoluteString ?? "")") {
            await AudioOnlyCardRenderer.render(channelName: name, logoURL: logo)
        }
        return true
    }
    #endif

    private var audioOnlyPresentation: some View {
        GeometryReader { geo in
            // The card occupies the 16:9 rect a video tile would (aspect fit,
            // centered); the tile's black shows outside it like letterbox
            // bars, so a 2-up grid reads as two pictures, not a half-screen
            // card beside a letterboxed video.
            let rect: CGSize = {
                let w = geo.size.width, h = geo.size.height
                guard w > 0, h > 0 else { return .zero }
                return w / h > 16.0 / 9.0
                    ? CGSize(width: h * 16.0 / 9.0, height: h)
                    : CGSize(width: w, height: w * 9.0 / 16.0)
            }()
            let side = max(40, min(rect.width, rect.height) * (pipEnabled ? 0.40 : 0.55))
            ZStack {
                LinearGradient(colors: [Color(hex: "1C2230"), Color(hex: "07080C")],
                               startPoint: .top, endPoint: .bottom)
                VStack(spacing: side * 0.14) {
                    if channelLogoURL != nil {
                        CachedLogoImage(url: channelLogoURL, width: side, height: side,
                                        containerRadius: 12)
                    } else {
                        ZStack {
                            Circle()
                                .fill(Color.accentPrimary.opacity(0.15))
                                .frame(width: side, height: side)
                            Image(systemName: "music.note")
                                .font(.system(size: side * 0.4, weight: .light))
                                .foregroundStyle(LinearGradient.accentGradient)
                        }
                    }
                    if rect.height >= 160 {
                        Text(channelName)
                            .scaledFont(.headline)
                            .foregroundColor(.white)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .padding(.horizontal, 16)
                        Text("Audio Only")
                            .scaledFont(.subheadline)
                            .foregroundColor(.gray)
                    }
                }
                .frame(width: rect.width, height: rect.height)
            }
            .frame(width: rect.width, height: rect.height)
            .clipped()
            .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }

    var body: some View {
        ZStack {
            Color.black
            if let player {
                AVPlayerLayerView(player: player,
                                  videoGravity: tileGravity,
                                  pipStore: pipEnabled ? progressStore : nil)
                AVPSubtitleOverlay(store: subtitleStore, timeMs: {
                    let s = player.currentTime().seconds
                    return s.isFinite ? Int64(s * 1000) : 0
                }, videoAspect: { [tileID] in
                    MultiviewStore.shared.tileVideoAspects[tileID]
                })
            }
            if audioOnlyProgram, tileError == nil {
                audioOnlyPresentation
            }
            // A tile the user paused sits still: no Reconnecting / Retrying
            // spinner while its feed recovers silently underneath.
            #if os(iOS)
            if statusText == nil, tileError == nil, let p = player,
               radioSession.videoWarmingPlayer === p {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Loading...")
                        .scaledFont(.caption)
                        .foregroundColor(.white.opacity(0.8))
                }
            }
            #endif
            if let statusText, tileError == nil,
               !(progressStore.userPaused && (statusText.hasPrefix("Reconnecting") || statusText.hasPrefix("Retrying"))) {
                VStack(spacing: 8) {
                    ProgressView()
                    // Same side insets and centering as the stop-notice
                    // card, so a long line (the 429 countdown) wraps like
                    // the card that follows it.
                    Text(statusText)
                        .scaledFont(.caption)
                        .foregroundColor(.white.opacity(0.8))
                        .multilineTextAlignment(.center)
                        .lineLimit(isSoleTile ? nil : 3)
                        .padding(.horizontal, TileMessageInsets.text(compact: !isSoleTile))
                    // Polled like the byte sample: the store is not
                    // observed by this view.
                    LoadingDetailLine(statusText: statusText,
                                      compact: !isSoleTile,
                                      failureDetail: { [progressStore] in
                                          PlaybackFailure.retryDetailLine(
                                              statusText: statusText,
                                              failureMessage: progressStore.liveFailureDetail)
                                      }) { loadingDetailSample() }
                }
                .padding(.horizontal, TileMessageInsets.stack(compact: !isSoleTile))
            }
            if let tileError {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash.fill")
                        .scaledFont(.system(size: 34, weight: .medium))
                        .foregroundColor(.white.opacity(0.85))
                    Text(tileError.title)
                        .scaledFont(.headline)
                        .foregroundColor(.white)
                    Text(tileError.message)
                        .scaledFont(.subheadline)
                        .foregroundColor(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                    if let version = tileError.version {
                        Text("Version: \(version)")
                            .scaledFont(.caption)
                            .foregroundColor(.white.opacity(0.7))
                    }
                }
                .padding(36)
            }
        }
        .onAppear {
            AudioSessionRefCount.increment(caller: "avp-tile")
            progressStore.liveStopRetryAction = { retryLiveStopNotice() }
            progressStore.liveFailureRetryAction = { retryLiveFailure() }
            start()
        }
        .onDisappear {
            let disT0 = CACurrentMediaTime()
            defer { MainActor.assumeIsolated { RadioStopTrace.log("tile onDisappear total", since: disT0) } }
            #if os(iOS)
            // A tile removed mid-grace must still release its background task.
            endBackgroundGrace()
            #endif
            // Catch-up resume position (CatchupResumeStore): saved on exit,
            // cleared when the program reached its last 2 minutes.
            if let cu = catchup {
                CatchupResumeStore.save(cu, positionMs: progressStore.currentMs)
            }
            // Cancels any standing slow retry in flight.
            teardownToken = UUID()
            stop(keepForceHLS: true, releaseDisplay: true)
            progressStore.liveStopNotice = nil
            progressStore.liveStopRetryAction = nil
            progressStore.liveFailureRetryAction = nil
            clearLiveFailureDisplay("tile gone")
            // Tile teardown clears the stream-failover walk
            // (s7_86.txt:353-395).
            resetFailoverWalk()
            // Final teardown of a native catch-up session frees its
            // provider slot server-side (seek re-tunes revoke their own
            // predecessors; this covers the last window).
            if let cu = catchup, cu.nativeChannelUUID != nil {
                CatchupSupport.revokeNative(playback: cu, currentURL: catchupURL ?? streamURL)
            }
            let audioT0 = CACurrentMediaTime()
            AudioSessionRefCount.decrement(caller: "avp-tile")
            MainActor.assumeIsolated { RadioStopTrace.log("audio session decrement (main)", since: audioT0) }
        }
        #if os(iOS)
        // Background lifecycle (field 2026-08-29): quiesce cleanly on the
        // way out, rebuild on the way back. PiP-active sessions skip both
        // (iOS keeps the process running and the pipeline healthy).
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didEnterBackgroundNotification)) { _ in
            beginBackgroundGrace()
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.willEnterForegroundNotification)) { _ in
            vodAirPlayHandover?.handleForegroundReturn()
            if !resumeFromBackgroundGrace() { resumeFromBackground() }
        }
        // The AirPlay tune went local before the receiver took it (iPhone
        // 2026-11-06 16:52:58): a remuxer carrying HEVC in TS for the
        // receiver has no picture this device can render, so retune on
        // the loopback path (the fMP4 arm).
        .onReceive(NotificationCenter.default.publisher(
            for: .aerioAirPlayHeadlessTuneWentLocal)) { _ in
            guard let mux = remuxer, mux.isHEVCInTS, !isVOD, !isDVR else { return }
            debugLog("[AVP-MV] AirPlay tune went local on the HEVC TS arm; retuning for this device channel=\(channelName)")
            stop()
            statusText = "Retrying..."
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard token == teardownToken else { return }
                start()
            }
        }
        // PiP closed while still backgrounded: suspension follows with no
        // further lifecycle callback, so quiesce right here.
        .onReceive(progressStore.$isPiPActive) { active in
            applyTileGravity(mode: progressStore.aspectMode,
                             allowsFill: progressStore.allowsVideoFill,
                             pipActive: active)
            if pipWasActive, !active,
               UIApplication.shared.applicationState == .background {
                debugLog("[AVP-PIP] closed while backgrounded; quiescing pipeline")
                quiesceForBackground()
            }
            pipWasActive = active
        }
        #endif
        // Remux READY lands here with fresh property values.
        .onChange(of: readyLocalURL) { _, url in
            guard let url else { return }
            statusText = nil
            // Playing: a later rate limit earns the full retry budget again.
            streamLockoutRetries = 0
            streamAuthRetries = 0
            #if os(iOS)
            airPlayDelivery.onRebuildForReceiver = { rebuildForAirPlayReceiver() }
            // AirPlay route already selected: resolve the receiver, plan
            // the audio and start on the LAN URL instead (plan 4c).
            if MultiviewCompositeTaps.ownsAirPlay(tileID: tileID), let mux = remuxer,
               setLANCard(on: mux),
               airPlayDelivery.prepareStart(remuxer: mux, loopbackURL: url, channelName: channelName,
                                            start: { startURL in
                                                // The tile moved on while the receiver resolved.
                                                guard readyLocalURL == url, player == nil else { return }
                                                startPlayer(url: startURL, requestHeaders: [:])
                                            }) {
                debugLog("[AVP-MV] tile playing REMUXED channel=\(channelName) muted=false")
                return
            }
            #endif
            startPlayer(url: url, requestHeaders: [:])
            debugLog("[AVP-MV] tile playing REMUXED channel=\(channelName) muted=\(player?.isMuted == true)")
        }
        // Clear the VOD "Buffering..." spinner the moment the playhead
        // actually advances (the driver's periodic observer writes
        // currentMs for VOD only, so live is untouched).
        // Video Scale: follow the shared aspect + solo-tile eligibility.
        .onReceive(progressStore.$aspectMode) { mode in
            applyTileGravity(mode: mode,
                             allowsFill: progressStore.allowsVideoFill,
                             pipActive: progressStore.isPiPActive)
        }
        .onReceive(progressStore.$allowsVideoFill) { allowsFill in
            applyTileGravity(mode: progressStore.aspectMode,
                             allowsFill: allowsFill,
                             pipActive: progressStore.isPiPActive)
        }
        .onReceive(progressStore.$currentMs) { ms in
            if ms > 0, statusText == "Buffering..." { statusText = nil }
            // Native catch-up sessions want periodic position reports
            // (server-side resume + session keepalive), mpv parity 20s.
            if let cu = catchup, cu.nativeChannelUUID != nil, ms > 0,
               Date().timeIntervalSince(lastCatchupReportAt) >= 20 {
                lastCatchupReportAt = Date()
                let url = catchupURL ?? streamURL
                let paused = progressStore.isPaused
                Task {
                    _ = await CatchupSupport.reportNativePosition(
                        playback: cu, currentURL: url,
                        positionSecs: Double(ms) / 1000.0, paused: paused)
                }
            }
        }
        // Mute follows the store's published audio owner directly:
        // independent of SwiftUI prop diffing, fires for every change,
        // and uses the EMITTED value (the store property itself is
        // willSet-old inside this handler).
        .onReceive(MultiviewStore.shared.$audioTileID) { newAudioID in
            #if os(iOS)
            // A running Multiview composite keeps the phone silent, and so
            // does a headless CarPlay engine (the car owns audio).
            player?.isMuted = MultiviewCompositeTaps.isMuted(tileID: tileID, audioID: newAudioID)
                || HeadlessPlaybackController.shared.isActive
            #else
            player?.isMuted = (newAudioID != tileID)
            #endif
        }
        #if os(iOS)
        // The car took or released audio (headless CarPlay engine started,
        // stopped, or the car disconnected): follow it without a rebuild.
        .onReceive(HeadlessPlaybackController.shared.activeSubject.removeDuplicates()) { carOwns in
            guard let p = player else { return }
            let muted = MultiviewCompositeTaps.isMuted(tileID: tileID, audioID: MultiviewStore.shared.audioTileID)
                || carOwns
            if p.isMuted != muted {
                p.isMuted = muted
                debugLog("[CARPLAY] yield: tile \(muted ? "muted, car owns audio" : "unmuted, phone owns audio") channel=\(channelName)")
            }
        }
        #endif
        .onChange(of: shouldPause) { _, paused in
            driver?.expectPlaying = !paused
            if !paused, progressStore.userPaused {
                debugLog("[AVP-NUDGE] skipped: user paused (tile un-paused by the session)")
                return
            }
            if paused { player?.pause() } else { player?.play() }
        }
        // In-place channel swap on the same tile id (the container
        // swaps `tile.streamURL` without changing tile identity).
        .onChange(of: streamURL) { oldURL, newURL in
            // A new tune starts playing: the user's pause belonged to the old one.
            progressStore.userPaused = false
            #if os(iOS)
            airPlayReceiverRebuildUsed = false
            #endif
            // A previous channel's TS fallback / Force HLS bypass URL must
            // not follow the flip: liveSourceURL prefers it over streamURL,
            // so the flip would re-open the OLD channel.
            directHLSFallbackURL = nil
            redirectHLSTarget = nil
            forceHLSStartedAt = nil
            mismatchAutoRetries = 0
            noPictureRetries = 0
            serverBusyRetries = 0
            channelStoppingRetries = 0
            channelStoppingWaited = 0
            standingRetries = 0
            streamLockoutRetries = 0
            streamAuthRetries = 0
            selfReleasedAt = nil
            teardownToken = UUID()
            // The failed-channel id stays for stop()'s Kept Live check (it
            // names the outgoing channel); only the display comes down.
            clearLiveFailureDisplay("channel change")
            // User-initiated tune: the incoming channel starts its own
            // stream-failover walk (s7_86.txt:353-395).
            resetFailoverWalk()
            // Channel-flip ordering (review 2026-09-11 section 2 proposals
            // 1 and 2). session.txt:3546-3547: the flip STOPPED the
            // ESPNews upstream and re-opened the SAME channel in the
            // identical millisecond; Dispatcharr still held the old
            // connection, answered 503 six times, and the tile died for
            // five minutes. The fix that matters is ORDER - release, wait
            // for the confirmed teardown, then acquire.
            //
            // Narrowed 2026-09-11 (session3): the blanket 1 s settle on
            // top of that cost every flip 1.16 s before the ingest even
            // started, for a hazard that only exists when the app itself
            // was holding the TARGET channel moments ago. So: no wait at
            // all in the normal case, and 2 s only when this tile or
            // channel retention released that same upstream inside the
            // last 5 s.
            let justReleased = LiveUpstreamReleases.releasedRecently(newURL.absoluteString)
            LiveUpstreamReleases.note(oldURL.absoluteString)
            let settle = justReleased ? 2.0 : 0.0
            let token = teardownToken
            // Classic flip: tear the pipeline down, then start the new one.
            let classicFlip = {
                guard token == teardownToken else { return }
                let outgoing = remuxer
                stop(keepForceHLS: true)
                statusText = "Tuning..."
                let resume = {
                    let go = {
                        guard token == teardownToken else { return }
                        debugLog("[AVP-MV] flip start after confirmed teardown "
                            + "(\(justReleased ? "2.0s settle: target released <5s ago" : "no settle: target was not ours")) "
                            + "channel=\(channelName)")
                        start()
                    }
                    if settle > 0 {
                        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: go)
                    } else {
                        go()
                    }
                }
                // stop() hands a healthy rewind session to channel retention
                // (Keep Recent Channels Live) instead of stopping it; stopping
                // `outgoing` here would kill the channel just retained.
                if let outgoing,
                   !LiveChannelRetention.shared.entries.contains(where: { $0.remuxer === outgoing }) {
                    outgoing.stop { resume() }
                } else {
                    resume()
                }
            }
            #if os(iOS)
            if flipInPlaceForAirPlay(to: newURL, settle: settle, token: token, fallback: classicFlip) {
                return
            }
            #endif
            classicFlip()
        }
        // A second tile joining drops the rewind UI (grid chrome has no
        // scrubber; mpv parity - its relay falls back to direct too).
        // Switch Stream (live remux tile). The unified single-tile player
        // is this tile, not NativeHLSPlayerScreen, so the reprime must be
        // observed here too. Dispatcharr keeps the socket; arm the
        // remuxer's re-gate on the ingest actually reading that channel.
        .onReceive(NotificationCenter.default.publisher(for: .switchStreamReprime)) { note in
            guard let uuid = note.userInfo?["uuid"] as? String else {
                debugLog("[SWITCH] AVP tile ignored reprime: no uuid"); return
            }
            guard let mux = remuxer else {
                debugLog("[SWITCH] AVP tile ignored reprime: no remuxer (channel=\(channelName))"); return
            }
            guard mux.ingestURL.absoluteString.contains("/proxy/ts/stream/\(uuid)") else {
                debugLog("[SWITCH] AVP tile ignored reprime: ingest url is not /proxy/ts/stream/\(uuid) (channel=\(channelName))"); return
            }
            debugLog("[SWITCH] kept connection (AVPlayer remux tile) channel=\(channelName)")
            mux.noteSourceSwitch()
        }
        // iOS rebuilt its media services: every AVPlayer and item from
        // before the reset is dead, and nothing else reopens a movie
        // (device pass 2026-11-15 17:35:38: the movie sat on a black 0:00
        // with no item until it was closed). The auto-retry reopens it at
        // its position.
        .onReceive(NotificationCenter.default
            .publisher(for: AVAudioSession.mediaServicesWereResetNotification)
            .receive(on: DispatchQueue.main)) { _ in
            guard isVOD, player != nil else { return }
            debugLog("[AVP-MV] media services were reset; reopening at the position title=\(channelName)")
            failOrFallback("media services were reset")
        }
        .onReceive(NotificationCenter.default.publisher(for: .aerioRadioRestartAsVideo)) { _ in
            guard !isVOD, !isDVR, catchup == nil else { return }
            restartAsVideoProgram("Switch to Video Mode")
        }
        .onReceive(NotificationCenter.default.publisher(for: .aerioLiveRewindDropRelay)) { _ in
            guard liveRewindArmed || directHLSWindowArmed else { return }
            liveRewindArmed = false
            directHLSWindowArmed = false
            driver?.liveRewindWindowActive = false
            LiveRewindEngine.shared.endExternalWindow(owner: tileID)
            debugLog("[AVP-REWIND] window dropped (second tile)")
        }
        // Catch-up: EOF of the finalized downloaded window with programme
        // left = re-tune a fresh session at the playhead. A real
        // programme end (within 30s of the pinned duration) just stops.
        .onReceive(NotificationCenter.default.publisher(
            for: .AVPlayerItemDidPlayToEndTime)) { note in
            guard let cu = catchup,
                  let ended = note.object as? AVPlayerItem,
                  ended === player?.currentItem else { return }
            let pos = progressStore.currentMs
            if pos < cu.programDurationMs - 30_000 {
                debugLog("[AVP-CU] downloaded window exhausted at \(pos / 1000)s; re-tuning for the next window")
                statusText = "Loading..."
                retuneCatchupWindow(pos, cu)
            } else {
                debugLog("[AVP-CU] programme complete at \(pos / 1000)s")
            }
        }
        // Direct-HLS playback failures have no remuxer to report them;
        // catch the item-level failure and fall back to mpv.
        .onReceive(NotificationCenter.default.publisher(
            for: .AVPlayerItemFailedToPlayToEndTime)) { note in
            guard let failed = note.object as? AVPlayerItem,
                  failed === player?.currentItem else { return }
            #if os(iOS)
            // Device log 2026-09-26 11:26:58: a Roku receiver never reports
            // its buffer back, so the phone's item "failed to play to end"
            // on a stall and the retry tore the receiver session down.
            // While a receiver owns playback the delivery's own
            // lanItemFailed handles a real LAN item failure; the tile never
            // rebuilds the pipeline under it.
            if airPlayDelivery.isServing || player?.isExternalPlaybackActive == true {
                debugLog("[AVP-MV] tile playback-failed ignored: receiver owns playback (item status \(failed.status.rawValue)) channel=\(channelName)")
                // A non-Apple receiver (Roku, device log 2026-09-26 11:44)
                // quits on underrun instead of waiting: the delivery
                // reissues the LAN item.
                airPlayDelivery.receiverFailedToPlayToEnd(failed)
                return
            }
            #endif
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let lastEvent = failed.errorLog()?.events.last
            debugLog("[AVP-MV] tile playback failed channel=\(channelName) error=\(err?.domain ?? "none")/\(err?.code ?? 0) log=\(lastEvent?.errorDomain ?? "none")/\(lastEvent?.errorStatusCode ?? 0) \(lastEvent?.errorComment ?? ""); falling back to mpv tile")
            failOrFallback(TSHLSRemuxer.itemSaw401(failed) && StreamKeyGate.apiKey(in: headers) != nil
                           ? "playback failed HTTP 401" : "playback failed")
        }
    }

    /// 503/502 backoff ladder. See the call site in failOrFallback.
    private static let serverBusyDelays: [Double] = [2, 5, 10, 20, 40]
    /// Slow standing retry cadence after the fast ladder is spent: 15 s,
    /// 30 s, then every 60 s, for as long as the tile is mounted and
    /// still showing the user's channel.
    private static let standingRetryDelays: [Double] = [15, 30]

    /// A live tile is never permanently abandoned (review 2026-09-11
    /// section 2 proposal 3). Cancelled by `teardownToken` on teardown
    /// or a channel change, so nothing survives the tile.
    ///
    /// One exception, decided in failOrFallback before this is reached:
    /// sound with no picture (NoPictureLadder). A stream this device cannot
    /// draw fails the same way on every open, so each lap of this retry
    /// played seconds of sound under "Reconnecting...". That one ends in a
    /// card with Retry and does not retry by itself. A 404 keeps its card
    /// as before.
    private func scheduleStandingRetry(_ reason: String, serverReason: String? = nil) {
        let delay = standingRetries < Self.standingRetryDelays.count
            ? Self.standingRetryDelays[standingRetries] : 60
        standingRetries += 1
        // Before stop(): a failed stream is never Kept Live.
        markLiveFailure(reason)
        stop()
        // Copy rule (Logan 2026-09-12): quote the server when it said
        // something, and say nothing about a cause when it did not. The
        // old line claimed "Too many connections" for every 503, which
        // Dispatcharr never states.
        showStatus(serverReason: serverReason, tail: "Reconnecting...")
        let token = teardownToken
        debugLog("[AVP-MV] standing retry #\(standingRetries) in \(delay)s (\(reason)) channel=\(channelName)")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard token == teardownToken,
                  MultiviewStore.shared.tiles.contains(where: {
                      $0.id == tileID && $0.streamURL == streamURL
                  }) else {
                debugLog("[AVP-MV] standing retry dropped (tile gone or channel changed)")
                return
            }
            start()
        }
    }

    // MARK: - Live ingest stall ("Reconnecting", Android parity 2026-09-14)

    /// Status copy this tile owns for a mid-stream stall. Compared by
    /// value so the clear never wipes a status some other path put up.
    private static let reconnectingStatus = "Reconnecting..."
    /// Developer Force HLS: join distance from the live edge (about three
    /// of the server's 4 s segments) and forward buffer (about two).
    private static let forceHLSLiveOffset: Double = 12
    private static let forceHLSForwardBuffer: Double = 8
    /// Device 2026-10-12 (f6a407c): an EXACT seek to 0 on the server's
    /// in-progress HLS (leading #EXT-X-DISCONTINUITY, AC-3 audio first
    /// PTS 1.400 s, H.264 first PTS 2.658 s) rendered two frames and
    /// then the layer stopped while the clock ran. Target 0 sits 1.26 s
    /// before the first video sample. Letting AVPlayer land up to 2 s
    /// after 0 lets it start on the first video sample instead of in
    /// the audio-only lead-in. Test lever, confirmed by [AVP-VIDEO].
    static let dvrStartSeekTolerance = CMTime(seconds: 2, preferredTimescale: 600)

    /// GH #93: 3 s after play, the loaded ranges must cover the clock. If
    /// not, replace the item once with a fresh one on the same rewritten
    /// playlist URL.
    static func armDVRNoMediaWatchdog(_ avPlayer: AVPlayer, item: AVPlayerItem, url: URL,
                                      options: [String: Any]) {
        func mediaReqs() -> Int { (item.accessLog()?.events ?? []).reduce(0) { $0 + $1.numberOfMediaRequests } }
        let reqsAtPlay = mediaReqs()
        let clockAtPlay = item.currentTime().seconds
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard avPlayer.currentItem === item else { return }
            let now = item.currentTime()
            let t = now.seconds
            // Device 2026-10-12 (d0739d5): loaded=[2.02-63.25] at clock
            // 2.0 s read as "not covered" and forced a reload loop. A range
            // that starts up to 2 s after the playhead counts as covered.
            let covered = item.loadedTimeRanges.contains {
                let r = $0.timeRangeValue
                let start = r.start.seconds
                return CMTimeRangeContainsTime(r, time: now) || (start >= t && start - t <= 2)
            }
            let reqsNow = mediaReqs()
            let advanced = t.isFinite && clockAtPlay.isFinite ? t - clockAtPlay : 0
            if covered || reqsNow > reqsAtPlay || advanced > 1 {
                debugLog("[AVP-DVR] media loaded at \(String(format: "%.1f", t))s; watchdog satisfied (covered=\(covered) mediaReqs \(reqsAtPlay)->\(reqsNow) clock +\(String(format: "%.1f", advanced))s)")
                return
            }
            let loaded = item.loadedTimeRanges.map {
                String(format: "%.2f-%.2f", $0.timeRangeValue.start.seconds, CMTimeRangeGetEnd($0.timeRangeValue).seconds)
            }.joined(separator: ",")
            debugLog("[AVP-DVR] no media loaded at \(String(format: "%.1f", now.seconds))s (loaded=[\(loaded)]); reloading item")
            // Same relay URL: the session is the player's, so it is still up.
            let asset = AVURLAsset(url: url, options: options)
            let fresh = AVPlayerItem(asset: asset)
            avPlayer.replaceCurrentItem(with: fresh)
            avPlayer.play()
        }
    }

    /// Held DVR start: play, then prove the rate took two seconds later.
    static func playAndVerify(_ avPlayer: AVPlayer, item: AVPlayerItem) {
        avPlayer.play()
        let store = MainActor.assumeIsolated { MultiviewStore.shared.audioProgressStore }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard avPlayer.currentItem === item else { return }
            let layer = AVPlayerDisplayLayerRegistry.layer(for: avPlayer)
            let layerNote = layer.map { "layerPlayerSame=\($0.player === avPlayer) readyForDisplay=\($0.isReadyForDisplay)" } ?? "layer=none"
            if avPlayer.rate == 1 {
                debugLog("[AVP-DVR] play took: rate=1 pos=\(String(format: "%.1f", avPlayer.currentTime().seconds))s \(layerNote)")
            } else {
                if store?.userPaused == true {
                    debugLog("[AVP-NUDGE] skipped: user paused (play check)")
                    return
                }
                debugLog("[AVP-DVR] play did not take, retrying (rate=\(avPlayer.rate) status=\(avPlayer.timeControlStatus.rawValue) pos=\(String(format: "%.1f", avPlayer.currentTime().seconds))s) \(layerNote)")
                avPlayer.play()
            }
        }
    }

    /// Live tunes only: arm the remuxer's 2 s silence signal and its
    /// clean-close signal.
    private func attachLiveStallHandlers(_ mux: TSHLSRemuxer) {
        guard !isVOD, !isDVR, catchup == nil else { return }
        mux.reportsIngestStall = true
        // Walk-capable tile: the 28 s first-tune budget plus up to eight
        // 12 s walk steps must fit inside one open ingest (device
        // 2026-11-04 11:14:45: the 30 s timeout of the ingest opened at
        // 11:14:17 ended it 2 s into walk step 1, and again at 11:15:32
        // 2 s into step 2, so streams 3 to 6 were never tried).
        if failoverServer() != nil {
            mux.ingestRequestTimeout = Self.firstTuneFirstByteDeadline + 8 * Self.stepFirstByteDeadline + 10
        }
        mux.onIngestSilence = { silent in handleIngestSilence(silent) }
        mux.onIngestClosed = { handleUpstreamClosed() }
        mux.onVideoAppearedAfterAudioOnly = { restartAsVideoProgram("video appeared after audio-only start") }
    }

    /// The tune went audio-only over a PMT that declares video and video
    /// turned up (or the user left Radio Mode): rebuild the pipeline so the
    /// new remuxer and player item carry the video track from the start.
    private func restartAsVideoProgram(_ why: String) {
        guard !tileStopped, tileError == nil, remuxer?.isAudioOnlyProgram == true else { return }
        debugLog("[AVP-MV] restarting tile as video program (\(why)) channel=\(channelName)")
        stop(allowRetain: false)
        start()
    }

    /// Bytes stopped (or resumed) on a channel that is already playing.
    ///
    /// Silence ALONE is not a stall: Dispatcharr's proxy delivers this
    /// stream in 8 to 9.5 s bursts while playback is perfect with ~10 s
    /// buffered (Android log analysis 2026-09-14), so a bare 2 s gap
    /// would flash "Reconnecting" during healthy playback. Even a low
    /// buffer is only "starving": the overlay waits for playback itself to
    /// stop (a rebuffer, the playhead frozen >= 1 s, or an empty buffer)
    /// and clears as soon as the playhead advances again.
    private func handleIngestSilence(_ silent: Bool) {
        guard tileError == nil, !tileStopped else { return }
        ingestSilent = silent
        if silent {
            guard firstFrameSeen else { return }
            stallEvalToken = UUID()
            evaluateStallOverlay(token: stallEvalToken)
        }
        // Bytes resuming does not clear the overlay by itself: a running
        // evaluator hides it once the playhead actually advances again.
    }

    /// Seconds of media loaded ahead of the playhead, or nil when the
    /// item cannot answer yet.
    private func loadedAheadSeconds() -> Double? {
        guard let item = player?.currentItem,
              let range = item.loadedTimeRanges.last?.timeRangeValue else { return nil }
        let end = CMTimeGetSeconds(CMTimeAdd(range.start, range.duration))
        let now = CMTimeGetSeconds(item.currentTime())
        guard end.isFinite, now.isFinite else { return nil }
        return max(0, end - now)
    }

    /// Re-evaluates the overlay every 0.5 s for as long as the ingest is
    /// silent; the silence signal itself only latches at its edges.
    private func evaluateStallOverlay(token: UUID, lastPosition: Double? = nil,
                                      lastAdvance: Date = Date(), sawAdvance: Bool = false) {
        guard token == stallEvalToken, tileError == nil, !tileStopped else { return }
        guard ingestSilent || statusText == Self.reconnectingStatus else { return }
        guard let player else { return }
        let ahead = loadedAheadSeconds() ?? 0
        let position = player.currentItem.map { CMTimeGetSeconds($0.currentTime()) } ?? .nan
        let advanced = position.isFinite && lastPosition != nil && position != lastPosition
        let now = Date()
        let wantsToPlay = player.timeControlStatus != .paused
        // Paused time is not frozen time: the clock restarts while paused
        // and at a user resume (Apple TV 2026-10-13: Play after a long
        // pause counted the paused minutes and showed Reconnecting at once
        // with 254 s loaded ahead).
        let resumedAt = progressStore.userResumedAt
        var advanceAt = (advanced || lastPosition == nil || !wantsToPlay) ? now : lastAdvance
        if let resumedAt, resumedAt > advanceAt { advanceAt = resumedAt }
        let waiting = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        let frozen = wantsToPlay && !advanced && now.timeIntervalSince(advanceAt) >= Self.stallFrozenSeconds
        let empty = wantsToPlay && ingestSilent && ahead < Self.stallEmptyBuffer
        // AVPlayer evaluates its buffering rate for a moment after a resume
        // (waitingToPlay); with a healthy buffer that is not a stall.
        let resumeGrace = resumedAt.map { now.timeIntervalSince($0) < Self.stallResumeGraceSeconds } ?? false
            && ahead > Self.stallResumeGraceBuffer
        let stalled = !resumeGrace && ((waiting && (sawAdvance || advanced)) || frozen || empty)
        if statusText == nil, stalled {
            statusText = Self.reconnectingStatus
            debugLog("[AVP-STREAM] STALL: playback stalled (status=\(player.timeControlStatus.rawValue), frozen=\(frozen)) with "
                + "\(String(format: "%.1f", ahead))s loaded ahead; showing Reconnecting channel=\(channelName)")
        } else if statusText == Self.reconnectingStatus, advanced, !waiting {
            statusText = nil
            debugLog("[AVP-STREAM] playback advancing with \(String(format: "%.1f", ahead))s ahead; "
                + "cleared Reconnecting channel=\(channelName)")
        }
        let next = stallEvalToken
        let pos: Double? = position.isFinite ? position : lastPosition
        let saw = sawAdvance || advanced
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            evaluateStallOverlay(token: next, lastPosition: pos, lastAdvance: advanceAt, sawAdvance: saw)
        }
    }

    /// Overlay thresholds. Silence plus a low buffer (under 1.5 s) is only
    /// "starving" and routinely happens between Dispatcharr bursts while the
    /// picture plays perfectly (Streamer 2026-09-14), so the overlay needs a
    /// REAL stall: a rebuffer after playing, the playhead frozen this long
    /// while playback is requested, or the buffer effectively empty.
    private static let stallFrozenSeconds: Double = 1
    private static let stallEmptyBuffer: Double = 0.25
    /// No Reconnecting this soon after a user resume while this much is
    /// loaded ahead.
    private static let stallResumeGraceSeconds: Double = 3
    private static let stallResumeGraceBuffer: Double = 3

    /// The upstream closed cleanly (server-side stop). A closed socket is
    /// proof, not a guess, so this re-tunes at once rather than letting
    /// the silence/stale-frame ladder run its course.
    private func handleUpstreamClosed() {
        guard tileError == nil, !tileStopped, progressStore.liveStopNotice == nil else { return }
        let firstEnd = cleanEndPolicy.isFirstEnd
        let sessionStartedAt = liveSessionStartedAt
        let sessionBytes = remuxer?.bytesIngested ?? 0
        let delivered = sessionBytes >= LiveCleanEndPolicy.emptySessionBytes
        let delay = cleanEndPolicy.nextDelay(delivered: delivered)
        if cleanEndPolicy.emptyEndsExhausted {
            debugLog("[RECONNECT] upstream closed the live stream after \(sessionBytes) B; "
                + "\(cleanEndPolicy.emptyEnds) empty sessions in a row, stopping reconnects channel=\(channelName)")
            showLiveStopNotice(.streamEnded, reason: "\(cleanEndPolicy.emptyEnds) consecutive empty sessions")
            return
        }
        debugLog("[RECONNECT] upstream closed the live stream; attempt \(cleanEndPolicy.attempts) "
            + "in \(Int(delay))s (session \(sessionBytes) B, empty in a row \(cleanEndPolicy.emptyEnds)) channel=\(channelName)")
        // Never hand the dead remuxer to channel retention: start() would
        // adopt it back and sit on a closed ingest. stop() cancels it; the
        // fresh ingest's startIngest waits for that cancel to land
        // (LiveConnectionRegistry), so the re-tune cannot overlap it.
        selfReleasedAt = Date()
        stop(allowRetain: false)
        statusText = Self.reconnectingStatus
        let token = teardownToken
        // From the SECOND clean end on, ask Dispatcharr whether this
        // account is actually at its session limit with a newer session
        // elsewhere. Only that verified answer stops the reconnects.
        if !firstEnd {
            Task { @MainActor in
                let verdict = await DispatcharrSessionLimitVerifier.verify(sessionStartedAt: sessionStartedAt)
                debugLog("[VERIFY] clean end check: \(verdict.logText) channel=\(channelName)")
                guard token == teardownToken, case .atLimit = verdict else { return }
                showLiveStopNotice(.streamEnded, reason: "verified session limit reached elsewhere")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0.5)) {
            guard token == teardownToken, progressStore.liveStopNotice == nil else {
                debugLog("[RECONNECT] upstream-close re-tune dropped (channel changed, tile gone or stopped)")
                return
            }
            start()
        }
    }

    // MARK: - Live stop notice (connection limit / reconnect bounce)

    /// Stops the pipeline for good and shows the notice. No retry, no
    /// failover walk, no Reconnecting status: the connection is released
    /// and the tile waits for Retry.
    /// Seconds to wait for a stream 429 lockout reason (built by
    /// TSHLSRemuxer.failWithIngestError or its paused-open guard); nil for
    /// anything else, the stream-limit 429 included.
    private static func streamLockoutWait(_ reason: String) -> (seconds: Int, why: RateLimitReason)? {
        guard reason.contains("HTTP 429"), reason.contains("refusal=lockout") else { return nil }
        var seconds = DispatcharrRequestGate.defaultRetryAfter
        var why = RateLimitReason.other
        for field in reason.components(separatedBy: " | ") {
            if field.hasPrefix("wait="), let n = Int(field.dropFirst("wait=".count)) { seconds = max(1, n) }
            if field.hasPrefix("why="), let r = RateLimitReason(rawValue: String(field.dropFirst("why=".count))) { why = r }
        }
        return (seconds, why)
    }

    /// The server's stream-limit sentence from a stream 429 reason, or the
    /// marker phrase when the body was not read; nil for anything else.
    private static func streamLimitCount(_ reason: String) -> Int?? {
        guard reason.contains("HTTP 429"), reason.contains("refusal=limit") else { return nil }
        for field in reason.components(separatedBy: " | ") where field.hasPrefix("count=") {
            return .some(Int(field.dropFirst("count=".count)))
        }
        return .some(nil)
    }



    /// A 401 from the ingest, an MKV range read, or a resource-loader read.
    static func isStream401(_ reason: String) -> Bool {
        reason.contains("HTTP 401") || reason.contains("range fetch HTTP 401")
    }

    /// Stream 401: one broker round (DispatcharrKeyBroker.after401), then
    /// one retry (its open re-reads the headers), or the hold.
    private func handleStream401(_ reason: String) {
        if reason.contains("| held") { stopForHeldKey(reason); return }
        streamAuthRetries += 1
        let sent = headers
        stop()
        statusText = "Connecting..."
        let token = teardownToken
        Task { @MainActor in
            let outcome = await DispatcharrKeyBroker.after401(streamHeaders: sent, url: (catchupURL ?? liveSourceURL).absoluteString)
            guard token == teardownToken else { return }
            switch outcome {
            case .retry:
                debugLog("[AUTH] stream 401: retrying once channel=\(channelName)")
                start()
            case .held:
                stopForHeldKey(reason)
            case .unchanged:
                // No answer: the normal failure path (its next open re-reads the headers).
                failOrFallback(reason)
            }
        }
    }

    /// The key is held as rejected: stop, no standing retry; the playlist prompts.
    private func stopForHeldKey(_ reason: String) {
        debugLog("[AUTH] stream stopped: API key held as rejected channel=\(channelName)")
        // A held profile (item 15) reads "Could not reach your Dispatcharr server".
        if isVOD || isDVR || catchup != nil {
            failOrFallbackTerminal(reason, message: DispatcharrRateLimitCopy.heldStreamMessage(headers))
        } else {
            showLiveStopNotice(.heldOpen(headers), reason: reason)
        }
    }

    private func handleStreamLockout(_ reason: String, wait: Int, why: RateLimitReason) {
        if streamLockoutRetries >= RateLimitRetry.maxAutoRetries {
            debugLog("[RATE] stream still rate-limited (\(why.rawValue)) after \(streamLockoutRetries) retries; stopping channel=\(channelName)")
            if isVOD || isDVR || catchup != nil {
                // The VOD error card keeps its header; the rate-limit line
                // replaces its text (and the countdown line comes down).
                failOrFallbackTerminal(reason, message: DispatcharrRateLimitCopy.rateLimitedMessage(wait, reason: why))
            } else {
                showLiveStopNotice(.rateLimited(seconds: wait, reason: why), reason: reason)
            }
            return
        }
        streamLockoutRetries += 1
        debugLog("[RATE] stream rate-limited; retry \(streamLockoutRetries)/\(RateLimitRetry.maxAutoRetries) "
            + "when the pause ends in \(wait)s channel=\(channelName)")
        stop()
        let token = teardownToken
        func tick(_ left: Int) {
            guard token == teardownToken else { return }
            if left <= 0 { start(); return }
            statusText = DispatcharrRateLimitCopy.serverBusyCountdown(left, reason: why)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { tick(left - 1) }
        }
        tick(wait)
    }

    private func showLiveStopNotice(_ notice: LiveStopNotice, reason: String) {
        guard progressStore.liveStopNotice == nil else { return }
        debugLog("[LIMIT] \(notice.kind.rawValue) (\(reason)); connection released, waiting for Retry channel=\(channelName)")
        // Cancels every scheduled retry (standing, 503 ladders, deadlines).
        teardownToken = UUID()
        failoverInFlight = false
        firstByteDeadlineToken = UUID()
        stop(allowRetain: false)
        statusText = nil
        progressStore.liveStopNotice = notice
    }

    /// A live stream failed: remember the channel for the Kept Live check
    /// and publish the error for Radio Mode (card, sheet, banner, lock
    /// screen), which retries on the player's 5 s cadence.
    private func markLiveFailure(_ reason: String) {
        guard !isVOD, !isDVR, catchup == nil else { return }
        failedChannelID = sessionRetainChannelID ?? channelID
        let text = failureText(reason, retryNowAvailable: true)
        let message = text.fullMessage
        if progressStore.liveFailureMessage != message { progressStore.liveFailureMessage = message }
        if progressStore.liveFailureDetail != text.message { progressStore.liveFailureDetail = text.message }
        RadioModeSession.shared.noteTileFailure(tileID: tileID, message: message)
    }

    /// The stream plays again (first frame) or the tile tuned another
    /// channel: the failure display comes down.
    private func clearLiveFailureDisplay(_ why: String) {
        if progressStore.liveFailureDetail != nil { progressStore.liveFailureDetail = nil }
        guard progressStore.liveFailureMessage != nil else { return }
        progressStore.liveFailureMessage = nil
        RadioModeSession.shared.noteTileFailureCleared(tileID: tileID, why: why)
    }

    /// Radio Mode Retry Now (and its 5 s auto retry): one fresh tune of
    /// the failed channel, cancelling any standing retry in flight.
    private func retryLiveFailure() {
        guard progressStore.liveFailureMessage != nil, !isVOD, !isDVR, catchup == nil else { return }
        debugLog("[AVP-MV] failure retry channel=\(channelName)")
        teardownToken = UUID()
        resetFailoverWalk()
        mismatchAutoRetries = 0
        noPictureRetries = 0
        serverBusyRetries = 0
        channelStoppingRetries = 0
        channelStoppingWaited = 0
        stop(allowRetain: false)
        start()
    }

    /// Retry button of the notice: one fresh tune of the same channel.
    private func retryLiveStopNotice() {
        guard progressStore.liveStopNotice != nil else { return }
        debugLog("[LIMIT] Retry pressed channel=\(channelName)")
        progressStore.liveStopNotice = nil
        teardownToken = UUID()
        resetFailoverWalk()
        cleanEndPolicy.reset()
        mismatchAutoRetries = 0
        noPictureRetries = 0
        serverBusyRetries = 0
        channelStoppingRetries = 0
        channelStoppingWaited = 0
        standingRetries = 0
        streamLockoutRetries = 0
        streamAuthRetries = 0
        start()
    }

    // MARK: - No-first-byte stream failover (s7_86.txt:353-395)

    /// Seconds a live ingest may stay connected-but-SILENT on the FIRST
    /// attempt of a tune before the client starts walking the channel's
    /// other streams. Deliberately SEPARATE from the ingest's 30 s
    /// URLSession request timeout, which stays where the Freyguy
    /// first-bytes-patience comment put it.
    ///
    /// Was 12 s. Raised 2026-09-15 (Glitzbr, over-the-air HDHomeRun
    /// tuners through Dispatcharr): a tuner has to LOCK before a single
    /// byte exists, and 12 s walked a working channel onto much worse
    /// backups.
    private static let firstTuneFirstByteDeadline: Double = 28

    /// Budget for every ingest AFTER the first of a tune. The server has
    /// already swapped a stream in behind the same connection, so there
    /// is no tuner lock left to wait for and failover stays responsive.
    private static let stepFirstByteDeadline: Double = 12

    /// Hard ceiling on a learned-stretched budget.
    private static let firstByteBudgetMax: Double = 45

    /// A channel learned to start slowly gets 1.5x its learned
    /// time-to-first-byte (never less than the base budget).
    private static let learnedFirstByteHeadroom: Double = 1.5

    /// How often the deadline re-checks silence.
    private static let silencePollInterval: Double = 0.5

    /// Live tune only. Arms (or re-arms, after a failover step) the
    /// deadline; the remuxer's onFirstByte disarms it.
    ///
    /// The wait measures SILENCE, not wall clock: each poll restarts the
    /// budget from the last ingest byte, so a slow but live feed is
    /// never abandoned.
    private func armFirstByteDeadline(firstAttempt: Bool = true) {
        guard !isVOD, !isDVR, catchup == nil else { return }
        firstByteSeen = false
        firstByteDeadlineToken = UUID()
        let armedAt = Date()
        firstByteArmedAt = armedAt
        if firstAttempt { tuneStartedAt = armedAt }
        let key = liveSourceURL.absoluteString
        let learned = LiveFirstByteLearner.learned(for: key)
        let budget: Double
        if firstAttempt {
            let stretched = (learned ?? 0) * Self.learnedFirstByteHeadroom
            budget = min(max(Self.firstTuneFirstByteDeadline, stretched), Self.firstByteBudgetMax)
        } else {
            budget = Self.stepFirstByteDeadline
        }
        firstByteBudget = budget
        debugLog(String(format: "[FAILOVER] channel=%@ silent-start budget %.0fs (learned %@, %@)",
                        channelName, budget,
                        learned.map { String(format: "%.1fs", $0) } ?? "none",
                        firstAttempt ? "first attempt" : "walk step"))
        pollFirstByteSilence(deadlineToken: firstByteDeadlineToken,
                             token: teardownToken, armedAt: armedAt, budget: budget)
    }

    /// One tick of the silent-start poll. Re-schedules itself until a
    /// byte lands (any byte, not just the first) or the ingest has been
    /// quiet for the whole budget.
    private func pollFirstByteSilence(deadlineToken: UUID, token: UUID,
                                      armedAt: Date, budget: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.silencePollInterval) {
            guard token == teardownToken, deadlineToken == firstByteDeadlineToken,
                  !firstByteSeen, !tileStopped, tileError == nil else { return }
            // Bytes from BEFORE this arm (a re-armed deadline on the same
            // open ingest) must not count as activity for this attempt.
            let lastByte = remuxer?.lastIngestByteAt
            let since = Date().timeIntervalSince(max(armedAt, lastByte ?? armedAt))
            guard since >= budget else {
                pollFirstByteSilence(deadlineToken: deadlineToken, token: token,
                                     armedAt: armedAt, budget: budget)
                return
            }
            handleNoFirstByte(silentFor: since)
        }
    }

    /// The budget the current deadline is running with, for the logs and
    /// the walk's reason text.
    private var firstByteDeadlineText: String {
        String(format: "no bytes for %.0fs", firstByteBudget)
    }

    /// Wipes the walk. Called on teardown and on every user-initiated
    /// tune, so a new channel never inherits the old channel's tried set.
    private func resetFailoverWalk() {
        cleanEndPolicy.reset()
        ingestSilent = false
        stallEvalToken = UUID()
        firstByteDeadlineToken = UUID()
        firstByteSeen = false
        failoverTriedStreamIDs.removeAll()
        failoverCurrentStreamID = nil
        failoverSteps = 0
        failoverInFlight = false
        failoverStartedAt = nil
        firstByteArmedAt = nil
        tuneStartedAt = nil
    }

    /// The remuxer delivered its first byte: disarm, and if we had
    /// already stepped the walk, say what recovered us.
    private func noteFirstByte() {
        guard !firstByteSeen else { return }
        firstByteSeen = true
        firstByteDeadlineToken = UUID()
        // Learn only clean successes on this channel's own stream: a time
        // measured after a change_stream walk is the backup's, not this
        // channel's normal tuner-lock time.
        if failoverSteps == 0, let started = tuneStartedAt {
            let ttfb = Date().timeIntervalSince(started)
            if ttfb > 0 {
                debugLog(String(format: "[FAILOVER] channel=%@ firstByte in %.1fs; learning",
                                channelName, ttfb))
                LiveFirstByteLearner.record(ttfb, for: liveSourceURL.absoluteString)
            }
        }
        if failoverSteps > 0 {
            let ms = failoverStartedAt.map { Int(Date().timeIntervalSince($0) * 1000) } ?? 0
            let id = failoverCurrentStreamID.map(String.init) ?? "unknown"
            debugLog("[FAILOVER] channel=\(channelName) recovered on stream id=\(id) after \(ms)ms")
        }
        // statusText is cleared by the normal ready/first-frame path.
    }

    /// Can this tile drive Dispatcharr's change_stream? Direct Connect,
    /// admin account, and a channel identity to key both endpoints.
    private func failoverServer() -> ServerConnection? {
        guard dispatcharrChannelPK != nil,
              let uuid = dispatcharrChannelUUID, !uuid.isEmpty,
              let server = ChannelStore.shared.activeServer,
              server.type == .dispatcharrAPI,
              server.dispatcharrCanSwitchStream else { return nil }
        return server
    }

    /// Deadline fired: the ingest has been silent for the whole budget.
    private func handleNoFirstByte(silentFor silentSeconds: Double) {
        guard !failoverInFlight else { return }
        // A paused live tile is expected to sit still: no failover walk,
        // no overlay. The ingest keeps its own retry path.
        if progressStore.userPaused {
            debugLog(String(format: "[FAILOVER] channel=%@ no bytes for %.0fs while user paused; no walk, no overlay",
                            channelName, silentSeconds))
            return
        }
        guard let server = failoverServer(),
              let pk = dispatcharrChannelPK,
              let uuid = dispatcharrChannelUUID else {
            // Non-admin, Xtream/M3U, or a single-stream channel: nothing
            // to fail over TO. Say the tile is working on it and leave
            // the 30 s URLSession timeout plus the existing retry ladder
            // exactly as they are.
            statusText = "Reconnecting..."
            debugLog(String(format: "[FAILOVER] channel=%@ no bytes for %.0fs (budget %.0fs); "
                + "no switchable streams, staying on the retry path",
                            channelName, silentSeconds, firstByteBudget))
            return
        }
        failoverInFlight = true
        if failoverStartedAt == nil { failoverStartedAt = Date() }
        debugLog(String(format: "[FAILOVER] channel=%@ no bytes for %.0fs (budget %.0fs); "
            + "walking to the next stream", channelName, silentSeconds, firstByteBudget))
        let walkSession = teardownToken
        Task { @MainActor in
            // A step that outlived its session (channel change, Retry, tile
            // gone) leaves the flag alone: every session change clears it,
            // and by now it may belong to a walk the new channel started.
            defer { if walkSession == teardownToken { failoverInFlight = false } }
            await stepFailover(server: server, channelPK: pk, channelUUID: uuid, session: walkSession)
        }
    }

    /// One step of the walk: resolve the list, mark where we are, POST
    /// change_stream for the next untried entry, re-arm the deadline.
    /// The ingest connection is deliberately LEFT OPEN - Dispatcharr
    /// swaps the upstream in place behind the proxy connection (see
    /// DispatcharrAPI.changeStream), so tearing it down here would only
    /// cost us the connection and revert the channel to its default.
    ///
    /// `walkToken` is the `teardownToken` of the tune the step was started
    /// for, captured by the caller before its Task ran. The step waits on
    /// the network three times (stream list, status read, change_stream);
    /// after each wait it checks the token before it writes walk state,
    /// shows a status line, schedules a start or sends change_stream. A
    /// viewer who changed channel during the status read used to have the
    /// OLD channel's stream switched on the server (which moves everyone
    /// watching it) and the old channel's stream id written into the new
    /// channel's walk.
    @MainActor
    private func stepFailover(server: ServerConnection, channelPK: Int, channelUUID: String,
                              session walkToken: UUID,
                              serverReason: String? = nil,
                              restartPipeline: Bool = false) async {
        guard let api = SwitchStreamFlow.makeAPI(server: server) else {
            debugLog("[FAILOVER] channel=\(channelName) no Dispatcharr API; staying on the retry path")
            if restartPipeline, walkToken == teardownToken {
                scheduleStandingRetry(firstByteDeadlineText, serverReason: serverReason)
            }
            return
        }
        // Every status line in the walk quotes the server's reason when we
        // have one (the 503 entry point) and says nothing about a cause
        // when we do not (the silent-stream entry point).
        let say: (String) -> Void = { tail in
            showStatus(serverReason: serverReason, tail: tail)
        }
        var ids: [Int]
        if let cached = LiveFailoverStreamCache.cached(channelPK) {
            ids = cached
        } else {
            guard let fetched = try? await api.getChannelStreams(channelID: channelPK) else {
                debugLog("[FAILOVER] channel=\(channelName) stream list unavailable; staying on the retry path")
                // The status line belongs to the tune showing now.
                guard walkToken == teardownToken else {
                    debugLog("[FAILOVER] channel=\(channelName) walk ended at stream list: tile gone or channel changed")
                    return
                }
                if restartPipeline {
                    scheduleStandingRetry(firstByteDeadlineText, serverReason: serverReason)
                    return
                }
                say("Reconnecting...")
                return
            }
            ids = fetched.map(\.id)
            LiveFailoverStreamCache.store(ids, for: channelPK)
        }
        // The 503 entry point (restartPipeline) stopped the pipeline on
        // purpose before walking, so tileStopped is expected there. The
        // old guard treated it as "tile gone" and returned without a log,
        // leaving the tile on "Trying another stream..." with nothing
        // scheduled (device 2026-11-04 10:39:23 to 10:52, no change_stream
        // ever sent). The token is the real "tile gone or channel changed"
        // signal.
        guard walkStillWanted(token: walkToken, restartPipeline: restartPipeline, at: "stream list") else { return }
        guard ids.count >= 2 else {
            debugLog("[FAILOVER] channel=\(channelName) single stream; staying on the retry path")
            if restartPipeline {
                scheduleStandingRetry(firstByteDeadlineText, serverReason: serverReason)
                return
            }
            say("Reconnecting...")
            return
        }
        // Seed "where are we" once. /status.url is the trustworthy field
        // (stream_id goes stale on the event path), but the streams list
        // is keyed by id, so we resolve the id by status and fall back to
        // the highest-priority entry when the read does not land in 3 s.
        if failoverCurrentStreamID == nil {
            let seeded = await currentStreamID(api: api, channelUUID: channelUUID) ?? ids[0]
            // Up to 3 s passed: nothing below (walk state, change_stream)
            // may run for a channel the viewer left, or after bytes arrived.
            guard walkStillWanted(token: walkToken, restartPipeline: restartPipeline, at: "status read") else { return }
            failoverCurrentStreamID = seeded
        }
        if let current = failoverCurrentStreamID { failoverTriedStreamIDs.insert(current) }
        let startIndex = failoverCurrentStreamID.flatMap { ids.firstIndex(of: $0) } ?? 0
        // Walk forward from the current entry, wrapping once; the tried
        // set is what guarantees we never revisit a stream.
        var next: Int?
        for offset in 1...ids.count {
            let candidate = ids[(startIndex + offset) % ids.count]
            if !failoverTriedStreamIDs.contains(candidate) { next = candidate; break }
        }
        guard let target = next else {
            debugLog("[FAILOVER] channel=\(channelName) exhausted \(ids.count) streams")
            scheduleStandingRetry(firstByteDeadlineText, serverReason: serverReason)
            // scheduleStandingRetry's generic copy is wrong here: the
            // streams all answered, none of them delivered. With a server
            // reason in hand, its own words stay in front of the user.
            if serverReason == nil { statusText = "Channel unavailable. Retrying..." }
            return
        }
        failoverSteps += 1
        failoverTriedStreamIDs.insert(target)
        let step = failoverSteps
        do {
            _ = try await api.changeStream(channelUUID: channelUUID, streamID: target)
        } catch {
            debugLog("[FAILOVER] channel=\(channelName) change_stream to id=\(target) failed: "
                + error.localizedDescription)
            guard walkToken == teardownToken else {
                debugLog("[FAILOVER] channel=\(channelName) walk ended at change_stream: tile gone or channel changed")
                return
            }
            if restartPipeline {
                scheduleStandingRetry(firstByteDeadlineText, serverReason: serverReason)
                return
            }
            say("Reconnecting...")
            return
        }
        guard walkStillWanted(token: walkToken, restartPipeline: restartPipeline, at: "change_stream") else { return }
        failoverCurrentStreamID = target
        say("Trying another stream...")
        // No owner= field here: change_stream already logs the server's
        // own owner flag ([SwitchStream] change_stream ... owner=).
        debugLog("[FAILOVER] channel=\(channelName) stream \(step)/\(ids.count) id=\(target) "
            + "reason=\(serverReason ?? "\(firstByteDeadlineText) within the silent-start budget")")
        // The silent-stream entry point deliberately LEAVES the ingest
        // open (Dispatcharr swaps the upstream in place behind it). The
        // 503 entry point has no connection at all - the response WAS the
        // failure - so that one needs a fresh pipeline, which arms its own
        // first-byte deadline inside start().
        if restartPipeline {
            stop()
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard token == teardownToken else {
                    debugLog("[FAILOVER] post-switch start dropped (channel changed or tile gone)")
                    return
                }
                start()
            }
            return
        }
        armFirstByteDeadline(firstAttempt: false)
    }

    // MARK: - Dispatcharr 503 reasons (Logan 2026-09-12)

    /// "Channel is stopping, retry shortly": same-URL waits.
    /// Backoff ladder for "Channel is stopping" (iPhone 2026-10-15
    /// 00:32:00-00:32:05: five 1 s retries all landed inside the previous
    /// HLS session's drain). The server's Retry-After is the floor; the
    /// ladder is 1, 2, 4, 8 s, then 8 s, until about 20 s have been spent.
    private static let channelStoppingBackoff: [Double] = [1, 2, 4, 8]
    private static let channelStoppingBudget: Double = 20
    /// "Channel is stopping" right after this tile released the channel
    /// itself: the server took 18 s (2026-11-03) and over 22 s
    /// (2026-11-04) to drain, so the same-URL wait runs longer.
    private static let selfReleaseStoppingBudget: Double = 45
    private static let selfReleaseWindow: TimeInterval = 90
    /// Cap on the server's Retry-After, so a generous header cannot park
    /// a live tile on a spinner.
    private static let channelStoppingMaxDelay: Double = 3

    /// Pulls Dispatcharr's own explanation out of an ingest-failure
    /// reason built by TSHLSRemuxer.failWithIngestError. nil for anything
    /// that is not a live ingest 503 - notably the VOD "range fetch HTTP
    /// 503" text, whose terminal card is unrelated.
    private static func parse503(_ reason: String) -> (serverReason: String?, retryAfter: Double?)? {
        guard reason.contains("ingest failed: HTTP 503") else { return nil }
        var serverReason: String?
        var retryAfter: Double?
        for field in reason.components(separatedBy: " | ") {
            if field.hasPrefix("reason=") {
                let text = String(field.dropFirst("reason=".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { serverReason = text }
            } else if field.hasPrefix("retryAfter=") {
                retryAfter = Double(field.dropFirst("retryAfter=".count))
            }
        }
        return (serverReason, retryAfter)
    }

    /// The server's sentence, quoted verbatim apart from its first letter
    /// and a trailing period, then what the tile is doing about it.
    /// Sets the tile status line. A line that quotes the server is
    /// logged verbatim as [STATUS], so a report of on-screen text can be
    /// matched to the log.
    private func showStatus(serverReason: String?, tail: String) {
        let text = serverReason.map { Self.serverStatus($0, tail) } ?? tail
        if serverReason != nil, statusText != text {
            debugLog("[STATUS] tile shows \"\(text)\" channel=\(channelName)")
        }
        statusText = text
    }

    /// The failover walk is still the tile's business: same teardown
    /// generation, no error card, no first byte yet, and (outside the
    /// 503 entry point, which stops the pipeline itself) not stopped.
    /// Every early exit is logged.
    private func walkStillWanted(token: UUID, restartPipeline: Bool, at step: String) -> Bool {
        var why: String?
        if token != teardownToken { why = "tile gone or channel changed" }
        else if tileError != nil { why = "tile shows an error" }
        else if firstByteSeen { why = "bytes arrived" }
        else if tileStopped, !restartPipeline { why = "tile stopped" }
        guard let why else { return true }
        debugLog("[FAILOVER] channel=\(channelName) walk ended at \(step): \(why)")
        return false
    }

    /// "Server: <reason>. <tail>" only when the server's words are safe
    /// to show (PlaybackFailure.displayableServerReason); otherwise the
    /// category sentence. serverReason only comes from a live 503.
    private static func serverStatus(_ serverReason: String, _ tail: String) -> String {
        PlaybackFailure.statusLine(serverReason: serverReason, httpStatus: 503, tail: tail)
    }

    /// A 503 the server explained as "nothing available here" (no
    /// available streams, a specific upstream error_reason it already
    /// waited on, or resources unavailable). A backoff ladder cannot
    /// help: Dispatcharr has already walked this channel's streams
    /// itself. So run the existing failover walk right now where we are
    /// allowed to drive change_stream, and the standing slow retry where
    /// we are not.
    private func handle503Unavailable(reason: String, serverReason: String) {
        guard let server = failoverServer(),
              let pk = dispatcharrChannelPK,
              let uuid = dispatcharrChannelUUID else {
            debugLog("[FAILOVER] 503 reason=\"\(serverReason)\" -> standing retry channel=\(channelName)")
            scheduleStandingRetry(reason, serverReason: serverReason)
            return
        }
        guard !failoverInFlight else { return }
        debugLog("[FAILOVER] 503 reason=\"\(serverReason)\" -> next stream channel=\(channelName)")
        failoverInFlight = true
        if failoverStartedAt == nil { failoverStartedAt = Date() }
        stop()
        showStatus(serverReason: serverReason, tail: "Trying another stream...")
        let walkSession = teardownToken
        Task { @MainActor in
            // See handleNoFirstByte: a stale step leaves the flag alone.
            defer { if walkSession == teardownToken { failoverInFlight = false } }
            await stepFailover(server: server, channelPK: pk, channelUUID: uuid, session: walkSession,
                               serverReason: serverReason, restartPipeline: true)
        }
    }

    /// `/status.streamID` with a 3 s cap. The change_stream flow only
    /// trusts this field BEFORE any in-session switch (see
    /// DispatcharrAPI.getChannelStatus), which is exactly where the walk
    /// reads it: once, to seed its starting point.
    @MainActor
    private func currentStreamID(api: DispatcharrAPI, channelUUID: String) async -> Int? {
        let read = Task { @MainActor in
            try? await api.getChannelStatus(channelUUID: channelUUID).streamID
        }
        let cap = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            read.cancel()
        }
        let value = await read.value
        cap.cancel()
        return value
    }

    /// Every mpv-fallback trigger routes through here. With the mpv
    /// engine disabled (test flag, see PlaybackFeatureFlags), the
    /// failure stays ON SCREEN instead of being silently rescued - the
    /// whole point of the no-mpv field test is to see what breaks.
    private func failOrFallback(_ reason: String) {
        #if os(iOS)
        // Quiesced (or mid-quiesce) for background: any error racing the
        // teardown is noise from the pipeline we are already stopping;
        // foreground rebuilds fresh. Same for an error arriving while
        // suspended-adjacent (state .background with PiP inactive) - the
        // resume handler owns recovery, not the card.
        if backgroundSuspended { return }
        #endif
        // Stream 429 lockout (stream-429-spec.md): the server refuses every
        // request from this network for a while. No retry, failover, or
        // AirPlay re-ingest until the shared pause ends; a countdown, then
        // one retry, and past the budget the rate-limit card.
        if tileError == nil, progressStore.liveStopNotice == nil,
           let lockout = Self.streamLockoutWait(reason) {
            handleStreamLockout(reason, wait: lockout.seconds, why: lockout.why)
            return
        }
        // Stream 401 (2026-11-10): the key broker decides once per open: a
        // silent re-login (one retry with the new key), the key proven good
        // (one retry), or the hold (the sign-in card, no further opens).
        // Never a standing retry that resends a dead key.
        if tileError == nil, progressStore.liveStopNotice == nil, Self.isStream401(reason),
           reason.contains("| held") || streamAuthRetries < StreamKeyGate.retriesPerOpen {
            handleStream401(reason)
            return
        }
        // Stream-limit 429: stop trying this stream, no retry or failover
        // (live, VOD, DVR, catch-up).
        if tileError == nil, progressStore.liveStopNotice == nil,
           let count = Self.streamLimitCount(reason) {
            showLiveStopNotice(.streamLimit(count: count), reason: reason)
            return
        }
        // Redirect stream profile answered HLS: re-tune the redirect
        // target through direct HLS once, ahead of every other recovery.
        if !isVOD, !isDVR, catchup == nil, redirectHLSTarget == nil,
           let target = remuxer?.upstreamHLSRedirect {
            debugLog("[LIVE] redirect answered HLS; re-tuning the redirect target through HLS channel=\(channelName)")
            redirectHLSTarget = target
            stop()
            statusText = "Retrying..."
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard token == teardownToken else { return }
                start()
            }
            return
        }
        #if os(iOS)
        // An AirPlay receiver is served from this tile's remuxer (device
        // log 2026-10-04 16:09:45): a dead ingest is retried IN PLACE, in
        // the background as in the foreground, so the LAN listener and the
        // published playlist stay up and the receiver keeps draining its
        // reserve. Deferring to a foreground rebuild (background) or the
        // fresh-pipeline retry (foreground, stop() tears LAN delivery
        // down) both ended the receiver's session.
        if !isVOD, !isDVR, catchup == nil, let mux = remuxer,
           airPlayDelivery.retryIngestInPlace(
               reason: reason, remuxer: mux,
               backgrounded: UIApplication.shared.applicationState == .background) {
            return
        }
        if UIApplication.shared.applicationState == .background,
           !progressStore.isPiPActive {
            debugLog("[AVP-MV] failure while backgrounded (\(reason)); deferring to foreground rebuild channel=\(channelName)")
            quiesceForBackground()
            return
        }
        #endif
        // A stopped notice owns the tile until Retry; late errors from the
        // torn-down pipeline are noise.
        if progressStore.liveStopNotice != nil { return }
        // Dispatcharr connection-limit refusal (exact server signal, Direct
        // Connect only): show the notice and stop. No retry ladder, no
        // failover walk, no change_stream.
        if !isVOD, !isDVR, let notice = DispatcharrConnectionLimit.fromIngestFailure(reason) {
            showLiveStopNotice(notice, reason: reason)
            return
        }
        // MKV master-playlist rejection (field 2026-08-29, -12927 on a
        // UHD remux whose SPS carries custom scaling lists): CoreMedia's
        // MULTIVARIANT loader parses the init's parameter sets with a
        // stricter reader than the plain media-playlist path, and fails
        // the item before the first segment. The server is healthy -
        // re-point the SAME session at its bare vod.m3u8 (alternate
        // audio renditions are lost, playback is not). One-shot by
        // construction: the retry flips readyLocalURL off master.m3u8.
        if reason.contains("-12927"), mkvServer != nil,
           let ready = readyLocalURL, ready.lastPathComponent == "master.m3u8" {
            let media = ready.deletingLastPathComponent().appendingPathComponent("vod.m3u8")
            debugLog("[AVP-MV] master playlist rejected (-12927); retrying on plain media playlist (alternate audio dropped) title=\(channelName)")
            readyLocalURL = media
            statusText = "Buffering..."
            startPlayer(url: media, requestHeaders: [:])
            return
        }
        // In-progress DVR: ANY terminal error most likely means the
        // recording just finished (Dispatcharr finalizes and the /hls/
        // playlist route starts serving the SPA's HTML -> -12646
        // "Playlist parse error"; a stop without finalize just starves
        // the edge into the stale-playlist escalation). Runs BEFORE the
        // generic auto-retry: re-tuning a finalized playlist just flashes
        // "Retrying..." and fails again (field find 2026-08-27). One shot:
        // migrate the tile onto the completed /file/ endpoint at the
        // current position. The store swap changes streamURL, which the
        // onChange restart picks up; a false return (unexpected URL
        // shape) falls through to the normal card.
        // GH #93: the other half of the migration below. /file/ answered
        // with an MKV that has no Cues yet, i.e. the server is still
        // writing it. Go back to the in-progress HLS at the same position
        // instead of letting mpv play the unseekable file from the start.
        if !isDVR, tileError == nil, reason.contains("no Cues index"),
           MultiviewStore.shared.revertUnfinalizedDVRFileTile(tileID: tileID, reason: reason) {
            debugLog("[AVP-MV] DVR file not finalized; resuming the in-progress stream title=\(channelName)")
            statusText = "Reloading..."
            stop()
            return
        }
        if isDVR, tileError == nil {
            let pos = progressStore.currentMs
            debugLog("[AVP-MV] DVR terminal (\(reason)); attempting completed-file migration at \(pos)ms title=\(channelName)")
            if MultiviewStore.shared.migrateDVRTileToCompletedFile(tileID: tileID, positionMs: pos) {
                statusText = "Recording finished. Reloading..."
                stop()
                return
            }
        }

        // One silent full-chain retry per stream URL for the transient
        // classes, BEFORE any mpv fallback or error card: provider
        // mid-rotation mismatches and the wedges they cause downstream
        // (the 13:33 field freeze was a dead upstream connection
        // starving the buffer - the watchdog's 'playback frozen'
        // never passed the old server.onError retry). A fresh start
        // re-indexes and reconnects; a second failure proceeds below.
        let retryable = reason.contains("file changed upstream")
            || reason.contains("no video samples")
            || reason.contains("segment build failures")
            || reason.contains("playback frozen")
            || reason.contains("playback failed")
            || reason.contains("never became ready")
            // Every AVPlayer and item from before a media-services reset
            // is dead (device pass 2026-11-15 17:35:38).
            || reason.contains("media services were reset")
            || reason.contains("range fetch HTTP 5")
            // A fresh live ingest can 500 while the proxy is still
            // tearing down the previous connection for the same channel
            // (fast swap-back; field 2026-08-28 ESPN at pos=0). Same
            // transient class as the version-switch 503 - the 1s-delayed
            // one-shot retry lets the teardown drain.
            || reason.contains("ingest failed: HTTP 5")
            // Suspension-adjacent socket death that slipped past the
            // background quiesce (notification shade dwell, brief app
            // switch): the connection is simply gone, and a fresh
            // pipeline is what any viewer would try (field 2026-08-29).
            // NOT for catch-up tiles: their session-bound URL must go
            // through the position-preserving re-mint branch below, not
            // a generic programme-start restart.
            || (catchup == nil && (reason.contains("timed out")
                    || reason.contains("network connection was lost")))
            || reason.contains("persistent fetch error")
            || (reason.contains("span") && reason.contains("unreadable"))
        // LIVE included (2026-08-26 field: Sky Sports UHD died with
        // 'persistent fetch error -12888 x3' after 8 healthy minutes -
        // a one-shot re-tune is what any viewer would do before giving
        // up; the old mpv downgrade used to absorb exactly this class).
        // Deterministic mid-file CoreMedia decode failure on the MKV remux
        // path (tester 2026-08-31: Code=-4 at exactly 63813ms on two
        // separate attempts of the same 20Mbps title): one cluster in this
        // copy remuxes into something CoreMedia refuses. A plain retry at
        // the same position dies identically, so retry once skipping 3s
        // past the poisonous sample -- and log the segment/byte range so
        // the copy can be fetched and benched offline. Bounded by the same
        // retry budget as the generic path.
        if reason.contains("Code=-4"), isVOD, let srv = mkvServer,
           mismatchAutoRetries < 2, tileError == nil {
            let pos = max(progressStore.currentMs, 0)
            mismatchAutoRetries += 1
            debugLog("[AVP-MV] CoreMedia -4 at \(pos)ms (\(srv.diagnostics(forMs: pos))); "
                + "retrying 3s past the failing sample title=\(channelName)")
            progressStore.explicitResumeMs = pos + 3_000
            stop()
            statusText = "Retrying..."
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard token == teardownToken else { return }
                start()
            }
            return
        }
        // A live 503 that Dispatcharr EXPLAINED (Logan 2026-09-12: never
        // assume the cause in the copy, and fail over when the server says
        // it has no stream). Two different servers hide behind one status
        // code, and they need opposite recoveries:
        //   "Channel is stopping, retry shortly" (Retry-After: 1) is the
        //   proxy tearing down the previous session for THIS channel - a
        //   cast that just ended, a fast channel flip - and the same URL
        //   works as soon as that drains.
        //   "No available streams for this channel", a specific upstream
        //   error_reason with the server's own "waited", or "Channel
        //   resources unavailable" means the server already tried this
        //   channel's streams, so waiting buys nothing and the client
        //   walks to another stream instead.
        // The 502/503 ladder below stays for a bare, unexplained 503.
        if !isVOD, !isDVR, catchup == nil, tileError == nil,
           let info = Self.parse503(reason) {
            if let serverReason = info.serverReason {
                if serverReason.lowercased().contains("is stopping") {
                    let step = Self.channelStoppingBackoff[min(channelStoppingRetries, Self.channelStoppingBackoff.count - 1)]
                    let serverFloor = min(max(info.retryAfter ?? 1, 1), Self.channelStoppingMaxDelay)
                    // The last wait is trimmed to what is left of the budget.
                    let drainingOurs = selfReleasedAt.map { Date().timeIntervalSince($0) < Self.selfReleaseWindow } ?? false
                    let budget = drainingOurs ? Self.selfReleaseStoppingBudget : Self.channelStoppingBudget
                    let remaining = budget - channelStoppingWaited
                    let delay = max(min(max(step, serverFloor), remaining), serverFloor)
                    if remaining >= serverFloor {
                        channelStoppingRetries += 1
                        channelStoppingWaited += delay
                        debugLog("[AVP-MV] 503 reason=\"\(serverReason)\"; same-URL retry "
                            + "\(channelStoppingRetries) in \(delay)s (backoff, server retryAfter=\(info.retryAfter.map { "\($0)" } ?? "-"), "
                            + "waited \(channelStoppingWaited)s of \(budget)s\(drainingOurs ? ", draining this tile's own previous session" : "")) "
                            + "channel=\(channelName)")
                        stop()
                        statusText = "Reconnecting..."
                        let token = teardownToken
                        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                            guard token == teardownToken else {
                                debugLog("[AVP-MV] stale channel-stopping retry dropped")
                                return
                            }
                            start()
                        }
                        return
                    }
                    // Waited out the whole budget and the previous session
                    // is still there: treat it as an unavailable channel
                    // and go looking for another stream. Not when the
                    // session draining is this tile's own: another stream
                    // cannot help while the server tears ours down, so the
                    // tile keeps its slow same-URL retry instead.
                    if drainingOurs {
                        debugLog("[AVP-MV] 503 reason=\"\(serverReason)\" after this tile's own release; "
                            + "no stream walk, standing retry channel=\(channelName)")
                        scheduleStandingRetry(reason)
                        return
                    }
                }
                handle503Unavailable(reason: reason, serverReason: serverReason)
                return
            }
        }
        let serverBusy = reason.contains("HTTP 503") || reason.contains("HTTP 502")
        if serverBusy, serverBusyRetries < Self.serverBusyDelays.count, tileError == nil {
            // Widened from [1.5, 3, 5, 8] (review 2026-09-11 section 2
            // proposal 4): a provider connection cap is a TIME problem,
            // and the old ladder plus the generic retries all fired
            // inside 21 s of the first 503 (session.txt:3550-3600), just
            // before the cap would have cleared.
            let delay = Self.serverBusyDelays[serverBusyRetries]
            serverBusyRetries += 1
            debugLog("[AVP-MV] server busy (\(reason)); retry \(serverBusyRetries)/\(Self.serverBusyDelays.count) in \(delay)s title=\(channelName)")
            stop()
            // No cause in the copy (Logan 2026-09-12). This ladder is now
            // only reached by a 502, or by a 503 that carried no reason at
            // all; an explained 503 is handled above and never guesses.
            statusText = "Reconnecting..."
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                guard token == teardownToken else { return }
                start()
            }
            return
        }
        if retryable, mismatchAutoRetries < 2, tileError == nil {
            mismatchAutoRetries += 1
            // Device log 2026-09-25 16:22:49 / 16:25:10: the loopback item
            // "never became ready" because the RECEIVER held it (external
            // playback after a failed LAN item; 127.0.0.1 is unreachable
            // from the TV), not because a proxy captured loopback. A
            // session served to AirPlay is not a failed loopback start.
            #if os(iOS)
            let airPlayServed = HLSDelivery.airPlayRouteActive
                || player?.isExternalPlaybackActive == true
                || airPlayDelivery.isServing
            #else
            let airPlayServed = false
            #endif
            if reason.contains("never became ready"), reason.contains(".unknown"), airPlayServed {
                debugLog("[AVP-MV] loopback start not counted as failed (AirPlay route / external playback active); retry stays on loopback title=\(channelName)")
            } else if reason.contains("never became ready"), reason.contains(".unknown"),
                      let mux = remuxer, !mux.inProcessDelivery, mux.loopbackSegmentsServed.get() > 0 {
                // Device log 2026-10-07 16:55:01 to 16:55:37 (ESPNU HD
                // tile): loopback served seg0 to seg5 with 200 and the item
                // still sat at .unknown, because its 18 s learned join
                // offset exceeded the playlist (AVFoundation -16832
                // "restarting 8.0 s from end of live playlist"). Blaming
                // loopback switched the retry to in-process delivery,
                // whose segments are data: URIs (1.77 MB log lines).
                debugLog("[AVP-MV] loopback served \(Int(mux.loopbackSegmentsServed.get())) segment(s); not a loopback capture, retry stays on loopback title=\(channelName)")
            } else if reason.contains("never became ready"), reason.contains(".unknown"),
               let mux = remuxer, !mux.inProcessDelivery {
                // Loopback fetches never answered: a proxy or VPN is
                // capturing 127.0.0.1 (see HLSDelivery). The retry hands
                // the bytes to AVFoundation in-process instead.
                HLSDelivery.forceInProcessNextStart = true
                debugLog("[AVP-MV] loopback delivery never became ready; retrying with in-process delivery title=\(channelName)")
            }
            // With an AirPlay video route up, a VOD retry is a start with the
            // route up: start() -> startVOD -> startPlayer takes the same
            // receiver decision as a movie started with the route up (the
            // gate, or the hand-off a fresh player is built for); no plain
            // local start while the route serves a receiver.
            #if os(iOS)
            let routeNote = isVOD && AirPlayMonitor.shared.willServeReceiver
                ? " (AirPlay video route up: the restart takes the start-for-the-receiver decision)" : ""
            #else
            let routeNote = ""
            #endif
            debugLog("[AVP-MV] recoverable failure (\(reason)); auto-retrying with a fresh pipeline\(routeNote) title=\(channelName)")
            if isVOD, progressStore.currentMs > 2_000 {
                progressStore.explicitResumeMs = progressStore.currentMs
            }
            stop()
            // A beat before the fresh start: a version switch's outgoing
            // AVPlayer drops its provider connections ASYNCHRONOUSLY, and
            // the incoming prepare landing ~250ms later can hit the
            // provider's connection cap (field find 2026-08-26, Her
            // Private Hell #7: 'range fetch HTTP 503' on every switch to
            // it). One second lets the old connections die first.
            statusText = "Retrying..."
            // Cancellable like every other deferred start (device session
            // 2026-09-11 17:15): this retry was armed at 17:15:32.863, the
            // user flipped to ESPN2 at 17:15:33.597, and BOTH the retry
            // (port 64097, session2.txt:369) and the flip settle (port
            // 64098, :375) opened an ingest - two upstream connections and
            // two players for one tile. The token is re-rolled by
            // onChange(streamURL) and onDisappear, so a stale retry is
            // dropped instead of racing the new channel.
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard token == teardownToken else {
                    debugLog("[AVP-MV] stale auto-retry dropped (channel changed or tile gone)")
                    return
                }
                start()
            }
            return
        }
        // Catch-up: the archive session is single-use and the upstream
        // KILLS greedy connections (field 2026-08-28: 2GB in ~2min,
        // then 'network connection was lost'). A generic retry would
        // replay the dead session URL; re-mint/rebuild at the current
        // position instead. Allowed again each time playback has
        // advanced 15s+ since the last reconnect - repeated failures
        // at the same spot fall through to the card.
        // Catch-up 404 before anything played: the archive has no
        // recording for this time (a provider that advertises more days
        // than it keeps; Logan 2026-09-05, ESPN 7d flag, 3d archive).
        // Re-minting the session only asks the same question again, so
        // this is terminal, with a card that says what happened.
        if catchup != nil, tileError == nil,
           reason.contains("ingest failed: HTTP 404"),
           progressStore.currentMs <= catchupBaseMs, readyLocalURL == nil {
            debugLog("[AVP-CU] archive 404 at \(catchupBaseMs / 1000)s; not retrying title=\(channelName)")
            failOrFallbackTerminal("archive unavailable (HTTP 404)")
            return
        }
        if let cu = catchup, tileError == nil {
            let pos = progressStore.currentMs
            if pos > lastCatchupReconnectMs + 15_000 || lastCatchupReconnectMs < 0 {
                lastCatchupReconnectMs = max(pos, 0)
                debugLog("[AVP-CU] pipeline died (\(reason)); reconnecting at \(pos / 1000)s title=\(channelName)")
                statusText = "Reconnecting..."
                retuneCatchupWindow(max(pos, 0), cu)
                return
            }
        }
        // Direct-HLS live tile whose upgrade URL did not play: the host's
        // 302 went somewhere that is not HLS (Redirect stream profile ->
        // raw upstream TS; field 2026-09-03, iPhone on a LAN Dispatcharr:
        // -11850 "server is not correctly configured"). Drop the host's
        // capability and re-tune ONCE through the TS remux arm on the
        // plain URL. Ahead of the mpv fallback: the remux is the engine
        // every other Dispatcharr channel already plays through.
        if !isVOD, !isDVR, catchup == nil, directHLSFallbackURL == nil,
           tileError == nil,
           classifyStreamURL(streamURL) == .hls,
           (streamURL.query ?? "").contains("output_format=hls") {
            // A stream AVPlayer cannot render over HLS (no video track:
            // HEVC in TS segments) says nothing about the host; keep the
            // host's HLS verdict and route only this channel to the remux.
            let channelOnly = reason.contains("no renderable video")
            if !channelOnly { HLSCapabilityStore.shared.markNotCapable(streamURL) }
            let plain = removingHLSOutputFormat(streamURL)
            if channelOnly {
                ForceHLSNotHLSMemory.remember(streamURL, channelID: channelID)
            }
            if PlaybackFeatureFlags.forceHLS {
                debugLog("[FORCE-HLS] direct HLS FAILED channel=\(channelName) reason=\(reason); falling back to TS remux on host=\(Self.logHostClass(plain)) path=\(Self.logPathKind(plain))")
                debugLog("[FORCE-HLS] entry is not HLS (AVPlayer: \(reason)); falling back to TS for this tune")
                ForceHLSNotHLSMemory.remember(streamURL, channelID: channelID)
            }
            debugLog("[AVP-MV] direct HLS failed (\(reason)); re-tuning via TS remux channel=\(channelName)")
            directHLSFallbackURL = plain
            selfReleasedAt = Date()
            stop()
            statusText = "Retrying..."
            let token = teardownToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                guard token == teardownToken else { return }
                start()
            }
            return
        }
        if PlaybackFeatureFlags.mpvEngineEnabled {
            onEngineFallback(reason)
            return
        }
        // Sound with no picture on a live tile (Android parity 2026-12-22,
        // NoPictureLadder): two fresh pipelines, then a card that waits
        // for Retry or a channel change. Never the standing retry below: a
        // stream this device cannot draw fails the same way on every open,
        // and each lap played seconds of sound under "Reconnecting...".
        if !isVOD, !isDVR, catchup == nil, tileError == nil, !tileStopped,
           let step = NoPictureLadder.next(reason: reason, attempts: noPictureRetries) {
            switch step {
            case .freshPipeline:
                noPictureRetries += 1
                debugLog("[AVP-MV] sound, no picture (\(reason)); fresh pipeline "
                    + "\(noPictureRetries)/\(NoPictureLadder.freshPipelines) channel=\(channelName)")
                // Never retained: start() would adopt the same pipeline back.
                stop(allowRetain: false)
                statusText = "Retrying..."
                let token = teardownToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    guard token == teardownToken else {
                        debugLog("[AVP-MV] stale no-picture retry dropped (channel changed or tile gone)")
                        return
                    }
                    start()
                }
            case .card:
                debugLog("[AVP-NO-MPV] live '\(channelName)' still has sound and no picture after "
                    + "\(noPictureRetries) fresh pipelines; card, no automatic retry")
                // The copy of every other decode failure; the notice card
                // is the one with Retry and no retry of its own.
                let text = PlaybackFailure.text(for: .decodeFailed, content: .channel)
                showLiveStopNotice(LiveStopNotice(kind: .noPicture, title: text.title, message: text.message),
                                   reason: reason)
            }
            return
        }
        // Live ingest 404: the channel's stream UUID is GONE server-side
        // (Dispatcharr removed or rotated the channel - PGA/event
        // streams are torn down when coverage ends, and the app's
        // channel row keeps the stale UUID until the next playlist
        // sync). Playback cannot be saved, but kick a channel refresh
        // so the guide corrects itself while the user reads the card
        // (field 2026-08-30: three PGA event channels 404'd in a row).
        if !isVOD, !isDVR, catchup == nil, reason.contains("ingest failed: HTTP 404") {
            Task { @MainActor in
                guard let container = AerioApp.sharedContainer else { return }
                let servers = (try? ModelContext(container).fetch(FetchDescriptor<ServerConnection>())) ?? []
                guard !servers.isEmpty else { return }
                debugLog("[AVP-MV] live ingest 404; kicking channel refresh to re-resolve the stale channel list")
                ChannelStore.shared.refresh(servers: servers)
            }
        }
        // Which provider copy was playing, for the card and the log
        // (field ask: "Stream Mismatch on WHICH version?"). Nil when
        // this session has no version context (single-copy titles,
        // live).
        let store = MultiviewStore.shared
        let versionLabel: String? = {
            guard isVOD, !store.vodVersionOptions.isEmpty else { return nil }
            guard let id = store.vodCurrentVersionID else { return "Auto" }
            return store.vodVersionOptions.first(where: { $0.id == id })?.label
        }()
        // A LIVE tile that is still mounted and still the user's channel
        // falls into the slow standing retry instead of the terminal card
        // (review 2026-09-11 section 2 proposal 3). A 404 means the
        // channel is gone server-side, which no amount of retrying fixes,
        // so that one keeps its card. Sound with no picture never gets
        // here either: NoPictureLadder above ends it in the notice card.
        if !isVOD, !isDVR, catchup == nil, tileError == nil, !tileStopped,
           !reason.contains("HTTP 404") {
            debugLog("[AVP-NO-MPV] live '\(channelName)' exhausted fast retries (\(reason)); "
                + "entering standing retry rather than abandoning the tile")
            scheduleStandingRetry(reason)
            return
        }
        // One line with everything an iteration needs: what, where,
        // which copy, which file (sanitized), how far in, which chain.
        debugLog("[AVP-NO-MPV] FAILED \(isVOD ? "VOD" : "live") '\(channelName)' "
            + "version=\(versionLabel ?? "-") reason=\(reason) pos=\(progressStore.currentMs)ms "
            + "engine=\(mkvServer != nil ? "mkv-remux" : (remuxer != nil ? "ts-remux" : "direct")) "
            + "url=\(DebugLogger.sanitize(streamURL.absoluteString))")
        // FIRST error wins the card: the root failure (e.g. Stream
        // Mismatch with its census) must not be papered over by the
        // startup watchdog firing a generic "never became ready" a few
        // seconds later (field find, 2026-08-26: two cards back to
        // back, the informative one lost).
        failOrFallbackTerminal(reason, version: versionLabel)
    }

    /// The error card, with playback torn down. Shared by the generic
    /// failure tail and the catch-up archive 404.
    private func failOrFallbackTerminal(_ reason: String, version: String? = nil, message: String? = nil) {
        guard tileError == nil else { return }
        player?.pause()
        // A paused AVPlayer still reloads a live playlist (field log
        // 2026-08-27: ~10s of -12646 spam AFTER the card went up).
        // Dropping the item ends the loading session outright; Retry
        // rebuilds a fresh player from streamURL anyway.
        player?.replaceCurrentItem(with: nil)
        statusText = nil
        // Terminal for this tile: stop the engines so AVPlayer's retry
        // loop can't keep hammering dead segment builds every 5s.
        mkvServer?.stop()
        remuxer?.stop()
        let friendly = failureText(reason)
        // The raw reason is never on screen; this line keeps it for every
        // path to the card (rate limit and held key included).
        debugLog("[AVP-NO-MPV] error card \"\(friendly.title)\" channel=\(channelName) reason=\(reason)")
        if !isVOD, !isDVR, catchup == nil { markLiveFailure(reason) }
        tileError = TileError(title: friendly.title,
                              message: message ?? friendly.fullMessage,
                              version: version)
    }

    /// Viewer copy for a failure reason (PlaybackFailure): channel wording
    /// for live and catch-up, title wording for movies, episodes, and
    /// recordings.
    private func failureText(_ reason: String, retryNowAvailable: Bool = false) -> PlaybackFailureText {
        PlaybackFailure.userFacing(reason,
                                   content: (isVOD || isDVR) ? .title : .channel,
                                   isCatchup: catchup != nil,
                                   receivedData: firstByteSeen || progressStore.currentMs > 0,
                                   retryNowAvailable: retryNowAvailable)
    }

    #if os(iOS)
    /// didEnterBackground with PiP inactive: the process is about to be
    /// suspended, which kills the ingest connection and the loopback
    /// server's sockets no matter what we do - so tear the pipeline down
    /// CLEANLY now (freeing the provider slot for the whole background
    /// stay) and remember to rebuild on foreground. Without this, the
    /// wake-up delivered "ingest failed: The request timed out." plus a
    /// -12888 stale-playlist error and the terminal card (field log
    /// 2026-08-29, Clippers game).
    /// didEnterBackground: start the grace window instead of quiescing
    /// at once. Exemptions (AirPlay/Cast receiver, PiP) behave exactly as
    /// in quiesceForBackground.
    private func beginBackgroundGrace() {
        if airPlayDelivery.handleBackgroundEntry() { return }
        // A movie or episode the AirPlay receiver plays from the server's
        // URL (device log 2026-11-17 08:37:13): the pause below stopped it
        // on the TV and the grace expiry tore it down.
        if vodAirPlayHandover?.handleBackgroundEntry(userPaused: progressStore.userPaused) == true { return }
        // A Multiview composite reads this tile's frames and audio; the
        // composite's keepalive holds the process (Logan 2026-10-07).
        if MultiviewCompositeTaps.shared.currentTransport != nil {
            debugLog("[MV-CAST] background: tile keeps playing for the composite channel=\(channelName)")
            return
        }
        // Radio Mode: the audio keeps playing in the background.
        if RadioModeSession.shared.keepsPlayingInBackground(tileID: tileID, player: player) { return }
        guard !progressStore.isPiPActive else { return }
        guard tileError == nil, player != nil || statusText != nil else { return }
        guard !backgroundSuspended, graceStartedAt == nil else { return }
        // CarPlay connected (2026-10-07): locking the phone used to pause the
        // tile here and the car went silent. Hand a live channel to the
        // headless CarPlay engine, which is built to play with no view.
        if NowPlayingManager.shared.isCarPlayConnected, !isVOD, !isDVR, catchup == nil {
            debugLog("[CARPLAY] yield: tile backgrounded with a car connected, handing off channel=\(channelName)")
            quiesceForBackground()
            HeadlessPlaybackController.shared.takeOverFromBackgroundedView(reason: "phone locked or app left")
            return
        }
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "aerio.tile.backgroundGrace") {
            // iOS is about to expire the task: quiesce now (which ends it).
            debugLog("[AVP-MV] background grace: task expiration handler fired; quiescing channel=\(channelName)")
            quiesceForBackground()
        }
        if taskID == .invalid {
            // No background time granted: behave exactly as before.
            quiesceForBackground()
            return
        }
        graceTaskID = taskID
        graceStartedAt = Date()
        // Pause (never tear down) so no audio plays from a backgrounded
        // app without a keep-alive holder; ingest and remuxer keep running
        // and the reserve keeps filling.
        gracePausedPlayer = false
        graceEdgeOffset = -1
        if let p = player {
            if let item = p.currentItem,
               let range = item.seekableTimeRanges.last?.timeRangeValue {
                let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
                let now = CMTimeGetSeconds(item.currentTime())
                if end.isFinite, now.isFinite { graceEdgeOffset = max(0, end - now) }
            }
            if p.timeControlStatus != .paused || p.rate != 0 {
                p.pause()
                gracePausedPlayer = true
            }
        }
        stallWatchdog?.setSuspended(true, item: nil)
        let work = DispatchWorkItem {
            guard let started = graceStartedAt else { return }
            let secs = Int(Date().timeIntervalSince(started).rounded())
            debugLog("[AVP-MV] background grace expired after \(secs) s: quiesced channel=\(channelName)")
            quiesceForBackground()
        }
        graceTimer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + AVPBackgroundGrace.seconds, execute: work)
        debugLog("[AVP-MV] background grace: started (\(Int(AVPBackgroundGrace.seconds)) s) paused=\(gracePausedPlayer) edgeOffset=\(String(format: "%.1f", graceEdgeOffset))s channel=\(channelName)")
    }

    /// Cancels the grace timer and ends the background task. Safe to call
    /// any number of times.
    private func endBackgroundGrace() {
        graceTimer?.cancel()
        graceTimer = nil
        graceStartedAt = nil
        if graceTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(graceTaskID)
            graceTaskID = .invalid
        }
    }

    /// willEnterForeground inside the grace window: resume in place.
    /// Returns false when no grace was pending (caller rebuilds if the
    /// tile was quiesced).
    private func resumeFromBackgroundGrace() -> Bool {
        guard let started = graceStartedAt else { return false }
        let secs = Date().timeIntervalSince(started)
        endBackgroundGrace()
        stallWatchdog?.setSuspended(false, item: player?.currentItem)
        if let p = player, gracePausedPlayer {
            let isLive = !isVOD && !isDVR && catchup == nil
            if isLive, graceEdgeOffset >= 0, let item = p.currentItem,
               let range = item.seekableTimeRanges.last?.timeRangeValue {
                let start = CMTimeGetSeconds(range.start)
                let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
                if start.isFinite, end.isFinite {
                    let target = max(start, end - graceEdgeOffset)
                    p.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                           toleranceBefore: .zero, toleranceAfter: .positiveInfinity)
                }
            }
            if !shouldPause, !progressStore.userPaused { p.play() }
            else if progressStore.userPaused { debugLog("[AVP-NUDGE] skipped: user paused (background resume)") }
        }
        gracePausedPlayer = false
        debugLog("[AVP-MV] background grace: resumed after \(String(format: "%.1f", secs)) s, no rebuild channel=\(channelName)")
        return true
    }

    private func quiesceForBackground() {
        // Any pending grace ends here (expiry, PiP close, failure, or a
        // direct quiesce); the background task is always released.
        endBackgroundGrace()
        gracePausedPlayer = false
        // A receiver is being served from this phone (plan section 6):
        // the keepalive holds the process, and quiescing would starve it.
        if airPlayDelivery.handleBackgroundEntry() { return }
        if vodAirPlayHandover?.handleBackgroundEntry(userPaused: progressStore.userPaused) == true { return }
        if MultiviewCompositeTaps.shared.currentTransport != nil { return }
        if RadioModeSession.shared.isActive, MultiviewStore.shared.audioTileID == tileID, player != nil { return }
        guard !progressStore.isPiPActive else { return }
        guard tileError == nil, player != nil || statusText != nil else { return }
        backgroundResumeMs = progressStore.currentMs
        if isVOD, progressStore.currentMs > 2_000 {
            progressStore.explicitResumeMs = progressStore.currentMs
        }
        // Never hand the remuxer to LiveChannelRetention from here: the
        // app is leaving the screen and retention's own app-background
        // policy stops every kept session anyway. Clearing the retain
        // snapshot makes stop() release instead of retain.
        sessionRetainKey = nil
        sessionRetainChannelID = nil
        stop()
        backgroundSuspended = true
        debugLog("[AVP-MV] pipeline quiesced for background channel=\(channelName) pos=\(backgroundResumeMs)ms")
    }

    /// willEnterForeground after a quiesce: rebuild the pipeline. Live
    /// returns at the live edge, VOD resumes via explicitResumeMs, DVR
    /// returns at its live edge, catch-up re-tunes its window at the
    /// saved position (the dead-pipeline reconnect path).
    private func resumeFromBackground() {
        guard backgroundSuspended else { return }
        backgroundSuspended = false
        // Back on screen with a headless CarPlay engine running: the car keeps
        // the audio and this tile rebuilds with video only (muted). Must not
        // be deferred again, so mark the scene as returning before start().
        if HeadlessPlaybackController.shared.isActive {
            debugLog("[CARPLAY] yield: tile back on screen, video only while the car owns audio channel=\(channelName)")
        }
        resumeFlag.on = true
        defer { resumeFlag.on = false }
        // Each background cycle earns fresh silent retries; without the
        // reset the second background trip went straight to the card.
        mismatchAutoRetries = 0
        statusText = "Reconnecting..."
        debugLog("[AVP-MV] rebuilding pipeline after background channel=\(channelName)")
        if let cu = catchup, backgroundResumeMs > 0 {
            lastCatchupReconnectMs = backgroundResumeMs
            retuneCatchupWindow(backgroundResumeMs, cu)
        } else {
            start()
        }
    }
    #endif

    /// Force HLS entry proved not HLS before AVPlayer opened it: remember
    /// the channel for the session and start the TS remuxer arm at once.
    private func fallBackFromForceHLS(entry: URL, reason: String) {
        debugLog("[FORCE-HLS] entry is not HLS (\(reason)); falling back to TS for this tune")
        ForceHLSNotHLSMemory.remember(entry, channelID: channelID)
        forceHLSStartedAt = nil
        forceHLSKeep = nil
        directHLSFallbackURL = removingHLSOutputFormat(entry)
        start()
    }

    #if os(iOS)
    /// A mid-play AirPlay pick on a live channel: rebuild the pipeline so
    /// the receiver gets the fresh-tune handover (a new player whose first
    /// item is the LAN URL, started with the route already up), the path
    /// every device test passed on. Device pass 2026-11-14: the in-place
    /// swap onto the playing player left the Roku parked on its first
    /// playlist fetch (no segment ever requested) whenever the pick came in
    /// the first seconds of a tune. Once per tune; false when this tile
    /// cannot (VOD, recordings, catch-up, already rebuilt), and the
    /// delivery then swaps the item in place as before.
    private func rebuildForAirPlayReceiver() -> Bool {
        guard !airPlayReceiverRebuildUsed, !isVOD, !isDVR, catchup == nil else { return false }
        airPlayReceiverRebuildUsed = true
        debugLog("[AVP-MV] rebuilding the pipeline for the AirPlay receiver picked mid-play channel=\(channelName)")
        stop(allowRetain: false)
        statusText = "Preparing..."
        let token = teardownToken
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard token == teardownToken else { return }
            start()
        }
        return true
    }
    #endif

    #if os(iOS)
    /// A mid-play AirPlay pick on a movie or episode the format gate let
    /// through (owner 2026-11-17): no item swap on the running player (it
    /// blocked the main thread 2 to 4.3 s inside AVFoundation, device log
    /// 2026-11-17 08:32:16.986). The player is torn down at once (no double
    /// audio) and the tile starts again at `seconds` through the start for
    /// the receiver a movie picked with the route up takes: a fresh player
    /// on the server's URL without the key, the route already up, the
    /// verdict carried. The fullscreen player stays until the receiver
    /// takes it (AirPlayMonitor.handOffToReceiver closes it to the card);
    /// the take deadline, the background hold, and a re-pick are the
    /// handover's, as for that start. A user pause carries over.
    private func restartVODForAirPlayReceiver(at seconds: Double, why: String, forReceiver: Bool = true) {
        guard isVOD, player != nil else { return }
        let ms = Int32(max(0, min(seconds, Double(Int32.max) / 1000)) * 1000)
        // Exact position (0 = from the start, no older resume point).
        progressStore.explicitResumeMs = ms
        // An extensionless URL that played direct was bounced off the MKV
        // probe; the restart goes straight to direct play.
        if streamURL.pathExtension.isEmpty,
           MultiviewStore.shared.vodDirectContainerHint?.url != streamURL {
            MultiviewStore.shared.setVODDirectContainerHint(url: streamURL, ext: "mp4")
        }
        if forReceiver {
            vodAirPlayRestartURL = streamURL
        } else {
            vodAirPlayLocalRestartURL = streamURL
        }
        debugLog(String(format: "[AVP-AIRPLAY] VOD %@: restart %@ at %.1fs (%@): player torn down, fresh player next%@",
                        channelName, forReceiver ? "for the receiver" : "on this device (relay, external playback held off)",
                        Double(ms) / 1000, why, progressStore.userPaused ? " (user paused: stays paused)" : ""))
        stop(allowRetain: false)
        statusText = "Preparing..."
        let token = teardownToken
        // The beat is for the server, not for AirPlay (the relay player was
        // never external, see the hold in startPlayer): the relay's
        // upstream connection closes asynchronously (34 ms after the
        // teardown, device log 2026-11-17 11:15:42.877), and the restart's
        // first request is a range probe of the same title, the overlap
        // that hit provider connection caps (HTTP 503) on version switches.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard token == teardownToken else { return }
            start()
        }
    }
    #endif

    /// Why this tile must not take Force HLS's direct HLS path, or nil.
    private var forceHLSBypassReason: String? {
        #if os(iOS)
        if AirPlayMonitor.shared.willServeReceiver { return "AirPlay needs the TS remuxer" }
        #endif
        if KeptLiveChannels.shared.ids.contains(channelID) { return "Kept Live needs the TS remuxer" }
        if ForceHLSNotHLSMemory.contains(streamURL, channelID: channelID) {
            return "entry proved not HLS within the last day"
        }
        return nil
    }

    private func start() {
        // Exactly ONE pipeline per tile. A deferred start that raced a
        // fresh one left two remuxers ingesting the same tile on
        // 2026-09-11 (session2.txt:369 port 64097 and :375 port 64098,
        // two READY URLs and two players for one channel). The deferred
        // starts are token-guarded now; this is the backstop for any path
        // that reaches start() with a pipeline still up.
        if remuxer != nil || player != nil || mkvServer != nil {
            debugLog("[AVP-MV] start() with a live pipeline present; tearing it down first channel=\(channelName)")
            stop()
        }
        #if os(iOS)
        // CarPlay coexistence (2026-10-08): while the headless CarPlay engine
        // runs, the car owns audio. In the background this tile would be a
        // second producer with nothing to show, so it waits for the next
        // foreground (resumeFromBackground rebuilds it). In the foreground it
        // plays video MUTED (see the activeSubject receiver below).
        if UIApplication.shared.applicationState == .background,
           !resumeFlag.on,
           HeadlessPlaybackController.shared.isActive {
            endBackgroundGrace()
            backgroundSuspended = true
            debugLog("[CARPLAY] yield: tile start deferred to foreground, headless engine owns the car channel=\(channelName)")
            return
        }
        #endif
        tileStopped = false
        tileError = nil
        progressStore.liveStopNotice = nil
        liveSessionStartedAt = Date()
        if let cu = catchup {
            startCatchup(cu)
            return
        }
        if isDVR {
            // Growing HLS window from the server's DVR pipeline: direct
            // play, no remux chain. The driver (DVR-window mode via
            // progressStore.isDVRWindow) owns the timeline.
            startPlayer(url: streamURL, requestHeaders: headers)
            MultiviewStore.shared.registerEngine("AVPlayer · DVR HLS", for: tileID)
            debugLog("[AVP-MV] DVR tile playing direct HLS title=\(channelName)")
            return
        }
        if isVOD {
            startVOD()
            return
        }
        if let target = redirectHLSTarget {
            let hopHeaders = target.signInDropped ? RedirectAuthPolicy.withoutSignIn(headers) : headers
            LivePrewarm.shared.cancel(reason: "redirect target playing direct HLS")
            startPlayer(url: target.url, requestHeaders: hopHeaders)
            debugLog("[AVP-MV] tile playing redirect target as direct HLS signInDropped=\(target.signInDropped) channel=\(channelName)")
            return
        }
        var sourceURL = liveSourceURL
        if PlaybackFeatureFlags.forceHLS || ForceHLSNotHLSMemory.contains(streamURL, channelID: channelID),
           directHLSFallbackURL == nil,
           classifyStreamURL(sourceURL) == .hls,
           (sourceURL.query ?? "").contains("output_format=hls"),
           let why = forceHLSBypassReason {
            // Device log 2026-10-05 22:54-22:55: an AirPlay tune still tried
            // direct HLS first (15 s entry timeout, -11850) before the TS
            // remux fallback; first frame 36 s. The receiver is served from
            // the TS remuxer's LAN playlist, and Kept Live adopts a retained
            // remuxer, so those tiles skip Force HLS up front.
            debugLog("[FORCE-HLS] bypassed: \(why) channel=\(channelName)")
            directHLSFallbackURL = removingHLSOutputFormat(sourceURL)
            sourceURL = removingHLSOutputFormat(sourceURL)
        }
        switch classifyStreamURL(sourceURL) {
        case .hls:
            directHLSWindowArmed = MultiviewStore.shared.tiles.count == 1
                && !isVOD && !isDVR && catchup == nil
            // Full headers, not just UA: server-side HLS upgrades hit the
            // same Dispatcharr endpoints as the TS path and expect the
            // same auth.
            if PlaybackFeatureFlags.forceHLS,
               (sourceURL.query ?? "").contains("output_format=hls") {
                forceHLSStartedAt = Date()
                forceHLSKeep = (removingHLSOutputFormat(sourceURL).absoluteString, channelID, channelName)
                // Resolve the entry 302 ONCE: every GET of the entry URL
                // mints a new server client, and AVPlayer refetches the
                // asset URL several times while opening. Hand AVPlayer the
                // token playlist instead.
                let token = teardownToken
                let entry = sourceURL
                let hdrs = headers
                statusText = "Preparing..."
                Task { @MainActor in
                    let t0 = Date()
                    let outcome = await HLSSessionResolver.resolve(entry: entry, headers: hdrs)
                    guard token == teardownToken else { return }
                    let ms = Int(Date().timeIntervalSince(t0) * 1000)
                    if case .notHLS(let why) = outcome {
                        // Redirect stream profile: no direct HLS attempt, no
                        // retry, no Channel Unavailable. TS remuxer now.
                        fallBackFromForceHLS(entry: entry, reason: why)
                        return
                    }
                    if case .hls(let resolved) = outcome {
                        forceHLSSession = resolved
                        debugLog("[FORCE-HLS] tile channel=\(channelName) entry 302 -> \(resolved.playlistURL.absoluteString) token=\(resolved.token?.prefix(8) ?? "none") in \(ms)ms")
                        debugLog("[FORCE-HLS] tile channel=\(channelName) AVPlayer opening token playlist (engine=AVPlayer direct HLS, no TS remuxer, no mpv)")
                        // The token playlist and its segments need no key:
                        // the token authorizes them, and the mint above
                        // (with the key) made the session the user's for
                        // limits, stats, and the DELETE (Dispatcharr
                        // live_proxy/output/hls, main 1241b3f). AVPlayer
                        // sends its asset headers with every request it
                        // makes, to every host, so it gets none.
                        startPlayer(url: resolved.playlistURL,
                                    requestHeaders: RedirectAuthPolicy.withoutSignIn(hdrs))
                    } else {
                        // Unresolved entry: handing AVPlayer the entry URL
                        // with the server's auth headers let AVFoundation
                        // follow a 302 to a provider host carrying them. The
                        // TS remux arm follows redirects itself and strips
                        // auth cross-host.
                        debugLog("[FORCE-HLS] tile channel=\(channelName) could not resolve the entry redirect in \(ms)ms; falling back to the TS remux")
                        fallBackFromForceHLS(entry: entry, reason: "entry redirect unresolved")
                    }
                    LivePrewarm.shared.cancel(reason: "tile playing direct HLS")
                }
                return
            } else {
                forceHLSStartedAt = nil
            }
            // Kept Live on the direct-HLS engine (iPhone 2026-10-11
            // 18:56:54): same solo-live gate as the remux path's rewind
            // arm. A kept AVPlayer for this channel is adopted as is: no
            // re-tune, the item keeps its position and buffer.
            directHLSRetainable = MultiviewStore.shared.tiles.count == 1
                && UserDefaults.standard.bool(forKey: "liveRewindEnabled")
            sessionRetainKey = sourceURL.absoluteString
            sessionRetainChannelID = channelID
            sessionRetainName = channelName
            if directHLSRetainable {
                if let entry = LiveChannelRetention.shared.adopt(key: sourceURL.absoluteString,
                                                                 channelID: channelID,
                                                                 engine: .directHLS),
                   let held = entry.direct, held.player.currentItem != nil {
                    // A player kept from Radio Mode still has its video
                    // track off (the Radio stop no longer reattaches):
                    // turn it back on and seek in place so decode restarts
                    // from the preceding keyframe instead of lazily.
                    if let item = held.player.currentItem {
                        let off = item.tracks.filter { $0.assetTrack?.mediaType == .video && !$0.isEnabled }
                        if !off.isEmpty {
                            off.forEach { $0.isEnabled = true }
                            held.player.seek(to: held.player.currentTime(),
                                             toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
                            debugLog("[AVP-RETAIN] adopted player video track re-enabled (kept from Radio Mode) channel=\(channelName)")
                        }
                    }
                    startPlayer(url: sourceURL, requestHeaders: headers, adoptedPlayer: held.player)
                    LivePrewarm.shared.cancel(reason: "retained direct HLS player adopted")
                    debugLog("[AVP-RETAIN] tile resuming adopted player engine=directHLS channel=\(channelName)")
                    return
                }
                LiveChannelRetention.shared.evictForNewActive(activeChannelID: channelID)
            }
            startPlayer(url: sourceURL, requestHeaders: headers)
            // No remux ingest here to adopt a warm one; release it now.
            LivePrewarm.shared.cancel(reason: "tile playing direct HLS")
            debugLog("[AVP-MV] tile playing direct HLS channel=\(channelName)")
        default:
            if directHLSWindowArmed {
                // Fell back from direct HLS to the remux path: the remux
                // spill owns the window from here.
                directHLSWindowArmed = false
                driver?.liveRewindWindowActive = false
                LiveRewindEngine.shared.endExternalWindow(owner: tileID)
            }
            statusText = "Preparing..."
            // Live Rewind (task #145, AVPlayer port 2026-08-27): solo
            // live sessions spill every closed segment to disk and the
            // playlist advertises the whole window - AVPlayer native
            // seek IS the rewind. Both arms spill (TS .ts / fMP4 .m4s).
            let rewindSeconds: Double = {
                guard MultiviewStore.shared.tiles.count == 1,
                      UserDefaults.standard.bool(forKey: "liveRewindEnabled") else { return 0 }
                let mins = UserDefaults.standard.integer(forKey: "liveRewindDepthMinutes")
                return Double(mins > 0 ? mins : 30) * 60
            }()
            liveRewindArmed = rewindSeconds > 0
            sessionRetainKey = sourceURL.absoluteString
            sessionRetainChannelID = channelID
            sessionRetainName = channelName
            if liveRewindArmed {
                debugLog("[AVP-REWIND] armed: \(Int(rewindSeconds))s spill window channel=\(channelName)")
                // Channel retention: if this channel's remuxer is still
                // ingesting from a recent flip, adopt it - the rewind
                // window (including the time away) comes back intact.
                if let entry = LiveChannelRetention.shared.adopt(key: sourceURL.absoluteString,
                                                                 channelID: channelID),
                   let mux = entry.remuxer, let adoptedURL = entry.localURL {
                    mux.onError = { error in
                        debugLog("[AVP-MV] tile remux failed (\(error)) channel=\(channelName)")
                        failOrFallback("\(error)")
                    }
                    mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
                        applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                             declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
                    }
                    if let vp = entry.videoParams {
                        applyDisplayCriteria(width: vp.width, height: vp.height,
                                             fps: vp.fps, is10Bit: vp.tenBit,
                                         declaredAtSPS: mux.videoParamsDeclaredAtSPS)
                    }
                    // The retained entry pointed these at retention; the
                    // clean-close / silence signals belong to this tile again.
                    mux.onFirstByte = nil
                    attachLiveStallHandlers(mux)
                    remuxer = mux
                    statusText = nil
                    // The onChange(readyLocalURL) handler starts the player.
                    // With retain keys correct this always sees a real value
                    // change (fresh tile: nil -> URL; flip-back: other
                    // channel's port -> this one's), so no direct start here
                    // - that would double-start the player.
                    readyLocalURL = adoptedURL
                    // A warm ingest for this channel would now be a
                    // duplicate upstream connection; release it.
                    LivePrewarm.shared.cancel(reason: "retained window adopted instead")
                    debugLog("[AVP-RETAIN] tile resuming adopted window channel=\(channelName)")
                    return
                }
                // Fresh live session takes one of the N retention slots.
                LiveChannelRetention.shared.evictForNewActive(activeChannelID: channelID)
            }
            // Warm start (review 2026-09-11 section 1 proposal 8): the
            // ingest may already be open, started at press time in
            // parallel with the multiview transition. Adopting it skips
            // the 125 to 183 ms lock->ingest gap AND overlaps the 220 to
            // 2532 ms upstream open with the SwiftUI transition.
            if let warm = LivePrewarm.shared.adopt(key: sourceURL.absoluteString,
                                                   channelID: channelID,
                                                   rewindSeconds: rewindSeconds) {
                let mux = warm.remuxer
                mux.onReady = { url in readyLocalURL = url }
                mux.onError = { error in
                    debugLog("[AVP-MV] tile remux failed (\(error)) channel=\(channelName)")
                    failOrFallback("\(error)")
                }
                mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
                    applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                         declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
                }
                remuxer = mux
                if let vp = warm.videoParams {
                    applyDisplayCriteria(width: vp.width, height: vp.height,
                                         fps: vp.fps, is10Bit: vp.tenBit,
                                         declaredAtSPS: mux.videoParamsDeclaredAtSPS)
                }
                // A warm ingest can be silent too (s7_86.txt:353-395):
                // it is the same upstream open, just started earlier.
                mux.onFirstByte = { noteFirstByte() }
                attachLiveStallHandlers(mux)
                if mux.hasReceivedFirstByte {
                    // Bytes arrived before this tile existed, so the
                    // callback will never fire for it; nothing to guard.
                    noteFirstByte()
                } else if warm.failure == nil, warm.readyURL == nil {
                    armFirstByteDeadline()
                }
                if let failure = warm.failure {
                    failOrFallback(failure)
                } else if let url = warm.readyURL {
                    // The onChange(readyLocalURL) handler starts the player.
                    readyLocalURL = url
                }
                debugLog("[AVP-MV] tile adopted warm ingest channel=\(channelName)")
                return
            }
            // This tile is opening its own ingest, so any warm one left
            // over (different channel, or a rewind-window mismatch) is
            // dead weight holding a provider slot.
            LivePrewarm.shared.cancel(reason: "tile started its own ingest")
            let mux = TSHLSRemuxer(sourceURL: sourceURL, headers: headers,
                                   rewindWindowSeconds: rewindSeconds)
            #if os(iOS)
            if AirPlayMonitor.shared.willServeReceiver {
                mux.setHEVCArm(AirPlayTileDelivery.plannedHEVCArm(channelName: channelName))
            }
            #endif
            mux.onReady = { url in
                // @State write only; the fresh-struct onChange handler
                // does the actual player start (see readyLocalURL doc).
                readyLocalURL = url
            }
            mux.onError = { error in
                debugLog("[AVP-MV] tile remux failed (\(error)) channel=\(channelName)")
                failOrFallback("\(error)")
            }
            mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
                applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                     declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
            }
            // Connected-but-silent ingest guard (s7_86.txt:353-395).
            mux.onFirstByte = { noteFirstByte() }
            attachLiveStallHandlers(mux)
            remuxer = mux
            mux.start()
            armFirstByteDeadline()
        }
    }

    /// Catch-up: ingest the archive TS window through the live remux arm
    /// (ONE plain GET - the exact transport contract the single-use
    /// session needs) and pin the chrome timeline to the EPG duration.
    /// Seeks are window re-tunes (mpv parity): rebuild/re-mint the URL
    /// at the target offset and restart the pipeline.
    private func startCatchup(_ cu: CatchupPlayback) {
        // Resume a previously exited catch-up program: the first window
        // opens at the stored offset through the same re-tune a seek uses.
        if !catchupResumeApplied {
            catchupResumeApplied = true
            if catchupURL == nil, catchupBaseMs == 0, let resume = cu.resumeOffsetMs {
                debugLog("[AVP-CU] resume -> \(resume / 1000)s title=\(channelName)")
                retuneCatchupWindow(resume, cu)
                return
            }
        }
        statusText = "Loading..."
        progressStore.durationMs = cu.programDurationMs
        progressStore.currentMs = catchupBaseMs
        let source = catchupURL ?? streamURL
        // Spill the WHOLE window to disk: archive servers deliver at
        // line rate, not realtime (the reason mpv's relay spooled to
        // disk and tailed at playback speed). Without spill the live
        // arm's 12-segment RAM ring rolls segments off faster than the
        // player consumes them - stutter, then a dead pipeline (field,
        // 2026-08-28 First Take). With it, nothing rolls off and
        // in-window seeks are native.
        let windowSecs = Double(max(60_000, cu.programDurationMs)) / 1000.0 + 300
        let mux = TSHLSRemuxer(sourceURL: source, headers: headers,
                               rewindWindowSeconds: windowSecs)
        mux.eventPlaylist = true
        mux.onReady = { url in
            readyLocalURL = url
            MultiviewStore.shared.registerEngine("AVPlayer · Catch-up", for: tileID)
        }
        mux.onError = { [weak mux] error in
            let reason = "\(error)"
            // The upstream kills greedy line-rate connections every ~2min
            // with 20+ min of content already spilled. Ingest death is
            // NOT playback death: finalize the playlist (ENDLIST) and
            // keep playing the downloaded window; the EOF handler
            // re-tunes when the playhead reaches its end. Only a death
            // BEFORE anything played falls through to the error path.
            if reason.contains("ingest failed"), progressStore.currentMs > 0 || readyLocalURL != nil {
                debugLog("[AVP-CU] ingest died (\(reason)); window finalized, playback continues title=\(channelName)")
                mux?.markComplete()
                return
            }
            debugLog("[AVP-CU] remux failed (\(reason)) title=\(channelName)")
            failOrFallback(reason)
        }
        mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
            applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                 declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
        }
        remuxer = mux
        mux.start()
        debugLog("[AVP-CU] ingest start base=\(catchupBaseMs / 1000)s title=\(channelName)")
    }

    /// Chrome seekAction in catch-up mode: target is programme-relative
    /// ms. Native Dispatcharr sessions re-mint (full-second precision,
    /// old session revoked); XC-shaped rebuilds the timeshift URL floored
    /// to the minute. Both restart the remux pipeline at the new window.
    private func performCatchupSeek(_ targetMs: Int32, _ cu: CatchupPlayback) {
        let dur = max(0, cu.programDurationMs)
        let clamped = min(max(targetMs, 0), max(0, dur - 5_000))
        // In-window fast path: the whole window spills to disk and the
        // ingest runs at line rate, so most targets are ALREADY local -
        // seek the player natively instead of burning a server re-tune
        // (and, on native sessions, a mint/revoke round trip).
        if let item = player?.currentItem,
           let range = item.seekableTimeRanges.last?.timeRangeValue {
            let start = CMTimeGetSeconds(range.start)
            let end = CMTimeGetSeconds(CMTimeRangeGetEnd(range))
            let rel = Double(clamped - catchupBaseMs) / 1000.0
            if start.isFinite, end.isFinite, rel >= start, rel <= end - 2 {
                debugLog("[AVP-CU] in-window seek -> \(clamped / 1000)s (local)")
                player?.seek(to: CMTime(seconds: rel, preferredTimescale: 600),
                             toleranceBefore: .zero, toleranceAfter: .zero)
                progressStore.currentMs = clamped
                if player?.timeControlStatus == .paused { player?.play() }
                return
            }
        }
        retuneCatchupWindow(clamped, cu)
    }

    /// The actual window re-tune (server round trip + pipeline restart),
    /// shared by out-of-window seeks and dead-pipeline reconnects (which
    /// must NOT take the in-window fast path - the loopback is dead).
    private func retuneCatchupWindow(_ clamped: Int32, _ cu: CatchupPlayback) {
        if cu.nativeChannelUUID != nil {
            guard !catchupMintInFlight else {
                debugLog("[AVP-CU] seek dropped (mint in flight)")
                return
            }
            catchupMintInFlight = true
            statusText = "Loading..."
            progressStore.currentMs = clamped   // optimistic, mpv parity
            let previous = catchupURL ?? streamURL
            debugLog("[AVP-CU] native re-tune -> \(clamped / 1000)s title=\(channelName)")
            Task { @MainActor in
                defer { catchupMintInFlight = false }
                guard let newURL = await CatchupSupport.remintNative(
                    playback: cu, currentURL: previous,
                    offsetSeconds: Double(clamped) / 1000.0) else {
                    debugLog("[AVP-CU] native re-mint failed; keeping current window")
                    statusText = nil
                    // A resume re-tune runs before any window exists: fall
                    // back to the session minted at the program start.
                    if remuxer == nil, player == nil, catchupURL == nil {
                        startCatchup(cu)
                    }
                    return
                }
                CatchupSupport.revokeNative(playback: cu, currentURL: previous)
                catchupURL = newURL
                catchupBaseMs = clamped
                stop()
                start()
            }
        } else {
            let flooredSecs = Double((Int(clamped) / 60_000) * 60)
            guard let newURL = CatchupSupport.rebuildForOffset(
                url: catchupURL ?? streamURL,
                panelTimeZoneID: cu.panelTimeZoneID,
                programStart: cu.programStart, programEnd: cu.programEnd,
                offsetSeconds: flooredSecs,
                requestShiftSeconds: cu.requestShiftSeconds) else {
                debugLog("[AVP-CU] XC rebuild failed; keeping current window")
                return
            }
            catchupURL = newURL
            catchupBaseMs = Int32(flooredSecs * 1000)
            progressStore.currentMs = catchupBaseMs
            statusText = "Loading..."
            debugLog("[AVP-CU] XC re-tune -> \(Int(flooredSecs))s (minute-floored) title=\(channelName)")
            stop()
            start()
        }
    }

    /// VOD chain: MP4-family plays direct; everything else attempts the
    /// MKV cue-indexed remux, and a non-Matroska file gets one direct
    /// try (Dispatcharr's extensionless proxy URL can front an MP4)
    /// before the tile falls back to mpv.
    /// Byte source for the loading detail line, chosen by which pipeline
    /// this tile is actually running: the TS/fMP4 ingest (live, catch-up,
    /// local-file and raw-TS VOD), the MKV VOD server, or, for direct
    /// AVPlayer sources (MP4/MOV VOD, server-side DVR, direct HLS), the
    /// player item's own access log. Exactly one of them, never a mix.
    private func loadingDetailSample() -> LoadingDetailSample {
        if let mux = remuxer {
            let at = mux.ingestConnectedAt
            return LoadingDetailSample(connected: at != nil,
                                       bytes: mux.bytesIngested,
                                       connectedAt: at)
        }
        if let srv = mkvServer {
            let at = srv.mediaConnectedAt
            return LoadingDetailSample(connected: at != nil,
                                       bytes: srv.mediaBytesStreamed,
                                       connectedAt: at)
        }
        if let events = player?.currentItem?.accessLog()?.events, !events.isEmpty {
            // An access-log event exists only once AVFoundation has a
            // response for the item, so its presence IS "connected";
            // numberOfBytesTransferred is -1 when unknown.
            let bytes = events.reduce(Int64(0)) { $0 + max(0, $1.numberOfBytesTransferred) }
            return LoadingDetailSample(connected: true, bytes: bytes, connectedAt: nil)
        }
        return LoadingDetailSample(connected: false, bytes: 0, connectedAt: nil)
    }

    private func startVOD() {
        var ext = streamURL.pathExtension.lowercased()
        // Version URLs carry no extension; the AirPlay version fallback
        // leaves the server-reported container for the copy it switched to.
        if ext.isEmpty, let hint = MultiviewStore.shared.vodDirectContainerHint, hint.url == streamURL {
            ext = hint.ext
            debugLog("[AVP-MV] VOD container hint \(ext) from the server; skipping the MKV probe title=\(channelName)")
        }
        if streamURL.isFileURL || ext == "ts" {
            // Local-file recordings (and any raw .ts VOD): AVPlayer can't
            // open bare TS, so ingest through the live remux arm as an
            // event playlist - disk-speed ingest finalizes with ENDLIST
            // within seconds and the file plays as normal seekable VOD.
            // The spill window temporarily duplicates the file next to
            // the LiveRewind spill (same budget sweeper bounds it).
            statusText = "Preparing..."
            let mux = TSHLSRemuxer(sourceURL: streamURL, headers: headers,
                                   rewindWindowSeconds: 21_600)
            mux.eventPlaylist = true
            mux.onReady = { url in
                readyLocalURL = url
                MultiviewStore.shared.registerEngine("AVPlayer · TS Remux", for: tileID)
            }
            mux.onError = { error in
                debugLog("[AVP-MV] TS-file remux failed (\(error)) title=\(channelName)")
                failOrFallback("\(error)")
            }
            mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
                applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                     declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
            }
            remuxer = mux
            mux.start()
            debugLog("[AVP-MV] VOD via TS ingest (\(streamURL.isFileURL ? "local file" : "raw ts")) title=\(channelName)")
            return
        }
        if ext == "m3u8" {
            // HLS-fronted VOD (e.g. a finished server recording exposed
            // as a playlist): native AVPlayer territory, never the MKV
            // chain (the magic-bytes probe would just bounce it anyway).
            startPlayer(url: streamURL, requestHeaders: headers)
            MultiviewStore.shared.registerEngine("AVPlayer · Direct HLS", for: tileID)
            debugLog("[AVP-MV] VOD playing direct HLS title=\(channelName)")
            return
        }
        if ["mp4", "m4v", "mov"].contains(ext) {
            startDirectVODPlayer(url: streamURL, requestHeaders: headers)
            // Truthful badge: the generic session label says "Remux TS",
            // which is a live-arm name; VOD is direct-play or MKV remux
            // and the dev badge should say which (field ask, 2026-08-25).
            MultiviewStore.shared.registerEngine("AVPlayer · Direct", for: tileID)
            debugLog("[AVP-MV] VOD playing direct \(ext.uppercased()) title=\(channelName)")
            return
        }
        statusText = "Preparing..."
        let server = MKVVODServer(url: streamURL, headers: headers)
        // A probe still running when the tile went away (or flipped, or
        // retried) must not start anything (device log 2026-11-17
        // 11:16:14.152 tile gone, 11:16:14.503 "not an EBML" started a
        // direct player for it anyway; that player went external at the
        // next AirPlay pick and its watchdog tore down the receiver's
        // movie at 11:16:49.671). The server also drops callbacks after
        // stop(); this is the tile's own check.
        let serverToken = teardownToken
        let serverIsCurrent: (MKVVODServer?) -> Bool = { s in
            guard let s, serverToken == teardownToken, mkvServer === s, !tileStopped else {
                debugLog("[AVP-MV] stale MKV server callback dropped (tile gone, flipped, or restarted) title=\(channelName)")
                return false
            }
            return true
        }
        server.onReady = { [weak server] url in
            guard serverIsCurrent(server) else { return }
            readyLocalURL = url
            MultiviewStore.shared.registerEngine("AVPlayer · MKV Remux", for: tileID)
        }
        server.onVideoParameters = { w, h, fps, tenBit in
            applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit)
        }
        // Class ref captured directly - safe across view-struct copies
        // (unlike @State value snapshots, see AUDIO CORRECTNESS above).
        let subStore = subtitleStore
        server.onSubtitleTracks = { tracks in
            subStore.setTracks(tracks)
            debugLog("[AVP-MV] subtitle tracks: \(tracks.map(\.name).joined(separator: ", "))")
        }
        server.onSubtitleCues = { track, cues in
            subStore.add(track: track, newCues: cues)
        }
        server.onError = { [weak server] reason in
            guard serverIsCurrent(server) else { return }
            if reason.contains("not an EBML") {
                debugLog("[AVP-MV] VOD not Matroska; trying direct AVPlayer title=\(channelName)")
                // Clear the loading text: only the remux-READY path did,
                // so the direct fallback played underneath a permanent
                // "Preparing..." (field find 2026-08-26, Her Private
                // Hell - the provider had rotated the 'MKV' copies to
                // MP4s, making direct the common path for that title).
                statusText = nil
                startDirectVODPlayer(url: streamURL, requestHeaders: headers)
            } else {
                // failOrFallback owns the one-shot auto-retry for the
                // transient mismatch/wedge classes.
                debugLog("[AVP-MV] VOD remux failed (\(reason)) title=\(channelName)")
                failOrFallback(reason)
            }
        }
        mkvServer = server
        server.start()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { [weak server] _ in
            server?.purgeOnMemoryWarning()
        }
    }

    /// No AirPlay LAN item gets a configured join offset.
    /// `adoptedPlayer`: a direct-HLS AVPlayer handed back by Kept Live.
    /// Its item is already playing, so no new asset and no join offset
    /// (writing one on a playing live item seeks it backward).
    /// VOD played direct (MP4/M4V/MOV) on a bare AVPlayerLayer gets no
    /// automatic display-mode match, so the film rate (23.976 / 24) and
    /// 25 / 50 Hz titles played on the home-screen 60 Hz mode. Android
    /// VodFrameRateMatch requests the content rate for VOD (filmRate = true);
    /// this reads the track's nominal rate and goes through the same
    /// applyDisplayCriteria path the remuxed tiles use. tvOS only; the
    /// system Match Content settings still decide whether the panel switches.
    private func requestDirectVODFrameRate(_ asset: AVURLAsset) {
        #if os(tvOS)
        Task { @MainActor in
            guard let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let fps = try? await track.load(.nominalFrameRate), fps > 10 else {
                debugLog("[AVP-DISPLAY] direct VOD: no nominal frame rate, no criteria")
                return
            }
            let size = (try? await track.load(.naturalSize)) ?? .zero
            var hdr = false
            if let fd = (try? await track.load(.formatDescriptions))?.first {
                let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                hdr = tf == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String)
                    || tf == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
            }
            debugLog("[AVP-DISPLAY] direct VOD frame rate request fps=\(String(format: "%.3f", fps)) hdr=\(hdr)")
            applyDisplayCriteria(width: Int(abs(size.width)), height: Int(abs(size.height)),
                                 fps: Double(fps), is10Bit: hdr)
        }
        #endif
    }

    /// Direct-play VOD (MP4 family): probe the sample entries first so a
    /// 'hev1'-tagged HEVC file plays through MP4HEVCTagLoader instead of
    /// rendering no video. Any probe miss plays the URL as before.
    private func startDirectVODPlayer(url: URL, requestHeaders: [String: String]) {
        let token = teardownToken
        Task { @MainActor in
            let probe = await MP4HEVCTagLoader.probe(url: url, headers: requestHeaders)
            guard token == teardownToken else { return }
            if let probe {
                MP4HEVCTagLoader.register(probe, for: url)
                debugLog("[AVP-MV] VOD sample entry hev1 (\(probe.patchOffsets.count) entr\(probe.patchOffsets.count == 1 ? "y" : "ies")); serving as hvc1 title=\(channelName)")
            }
            startPlayer(url: url, requestHeaders: requestHeaders)
        }
    }

    /// `vodAirPlay`: a movie or episode started with the AirPlay video route
    /// up has its receiver verdict taken first (iOS); the second call
    /// carries it and builds the player for that answer.
    /// `restartedForReceiver`: this start is a mid-play restart for the
    /// receiver (verdict carried); a take that times out starts once more
    /// on this device through the relay.
    private func startPlayer(url: URL, requestHeaders: [String: String], adoptedPlayer: AVPlayer? = nil,
                             vodAirPlay: VODAirPlayVerdict? = nil, restartedForReceiver: Bool = false) {
        // Direct opens re-read the key on every open: a replaced key is
        // swapped for its successor, a held one is never sent.
        var requestHeaders = requestHeaders
        if adoptedPlayer == nil, !requestHeaders.isEmpty {
            switch StreamKeyGate.headersForOpen(requestHeaders, url: url.absoluteString) {
            case .send(let h): requestHeaders = h
            case .held:
                stopForHeldKey("direct HTTP 401 | held")
                return
            }
        }
        // Segments exist by now, so the remuxer has already decided
        // whether this program is audio-only (GH #90).
        let audioOnlyNow = remuxer?.isAudioOnlyProgram ?? false
        if progressStore.isAudioOnlyProgram != audioOnlyNow {
            progressStore.isAudioOnlyProgram = audioOnlyNow
        }
        if audioOnlyNow != audioOnlyProgram {
            audioOnlyProgram = audioOnlyNow
            if audioOnlyNow { debugLog("[AVP-MV] tile \(channelName): audio-only program, showing the channel logo") }
        }
        // Audio-only has no presentationSize; report the card's 16:9 rect
        // like a video tile so the focus border and the Show Channel Logos
        // corner overlay size against it.
        if audioOnlyNow { MultiviewStore.shared.registerVideoAspect(16.0 / 9.0, for: tileID) }
        // AVPlayer sends its asset headers with every request it makes for
        // the asset, to every host (measured 2026-11-13: segments a playlist
        // names elsewhere, 302s, inits, keys, MP4 ranges), so it never gets
        // the sign-in. A source that needs the key plays through the
        // loopback relay, which makes the requests itself
        // (App/PlayerRelay.swift); `requestHeaders` keeps the key for that
        // and for the 401 handling below.
        var options: [String: Any] = [:]
        let playerHeaders = RedirectAuthPolicy.withoutSignIn(requestHeaders)
        if !playerHeaders.isEmpty {
            options["AVURLAssetHTTPHeaderFieldsKey"] = playerHeaders
        }
        #if os(iOS)
        // Headless AirPlay start for a movie or episode (owner 2026-11-17):
        // the route is up, so decide the receiver BEFORE any player exists,
        // as live does. A swap of a running player's item to the server's
        // URL blocked the main thread 2 to 4.3 s inside AVFoundation on
        // every such start (device log 2026-11-17).
        let vodMKVRemuxStart = isVOD && mkvServer != nil && url == readyLocalURL
        // The verdict a mid-play pick carried into this restart, for this
        // URL only; read once.
        var carriedHandOff = false
        if vodAirPlay == nil, adoptedPlayer == nil, let carried = vodAirPlayRestartURL {
            vodAirPlayRestartURL = nil
            carriedHandOff = carried == url && !vodMKVRemuxStart
        }
        // The local start after a timed-out take, for this URL only; read
        // once. It skips the receiver decision below (no loop).
        var localAfterTimeout = false
        if vodAirPlay == nil, adoptedPlayer == nil, let local = vodAirPlayLocalRestartURL {
            vodAirPlayLocalRestartURL = nil
            localAfterTimeout = local == url
        }
        if vodAirPlay == nil, isVOD, adoptedPlayer == nil, !localAfterTimeout,
           vodMKVRemuxStart || (url.host != "127.0.0.1" && url.host != "localhost"),
           AirPlayMonitor.servableAirPlayOutput() != nil, AirPlayMonitor.shared.willServeReceiver,
           MultiviewCompositeTaps.ownsAirPlay(tileID: tileID) {
            let token = teardownToken
            let label = channelName
            let source = vodMKVRemuxStart ? streamURL : url
            let gated = requestHeaders
            if carriedHandOff {
                // Owner 2026-11-17: the mid-play pick restarts through the
                // headless start's player build, so no running player's item
                // is swapped (the 2 to 4.3 s AVFoundation main-thread hang).
                debugLog("[AVP-AIRPLAY] VOD \(label): restart for the receiver: verdict carried from the mid-play pick (hand-off), no second format read")
                startPlayer(url: url, requestHeaders: gated, vodAirPlay: .handOff, restartedForReceiver: true)
                return
            }
            debugLog("[AVP-AIRPLAY] VOD \(label): AirPlay video route up at start (\(vodMKVRemuxStart ? "MKV remux" : "direct")); receiver verdict before any playback")
            Task { @MainActor in
                let verdict = await VODAirPlayFormatGate.startVerdict(url: source, headers: playerHeaders,
                                                                      mkvRemux: vodMKVRemuxStart, label: label)
                guard token == teardownToken else { return }
                // Owner 2026-11-17: refused (or held) with no version search
                // behind the card: the alert only, the title is not started
                // and no player is built or shown.
                if verdict != .handOff, !AirPlayVersionFallback.shared.holdsHeadlessStart,
                   AirPlayMonitor.shared.headlessStartNotStarted(
                       label: label,
                       reason: verdict == .refused ? "refused, no version search" : "held, no version search") {
                    return
                }
                startPlayer(url: url, requestHeaders: gated, vodAirPlay: verdict)
            }
            return
        }
        #endif
        var driverJoinOffset = 0.0
        var driverOffsetFloor = 0.0
        var assetURL = url
        var relay: PlayerRelay.Handle?
        let keyedOpen = adoptedPlayer == nil && RedirectAuthPolicy.headersCarrySignIn(requestHeaders)
            && HLSRelayPlaylist.isRelayable(url)
        // GH #93: an in-progress recording over the server's HLS gets its
        // playlist transformed (DVRPlaylistTransform: leading DISCONTINUITY
        // dropped, start point as #EXT-X-START) by the relay, which also
        // carries the key the recording needs on every segment.
        var dvrRewrite = false
        // A keyed recording always goes through the relay, whatever its
        // host; without a key, the app's own loopback URLs are left alone.
        if isDVR, adoptedPlayer == nil, HLSRelayPlaylist.isRelayable(url),
           keyedOpen || (url.host != "127.0.0.1" && url.host != "localhost") {
            let transform = !DVRPlaylistRewrite.disabled && url.path.lowercased().hasSuffix(".m3u8")
            // Same resume rule as below: 0 = from the beginning, >2 s =
            // resume there, nil = server start point (live edge).
            let startMs = progressStore.explicitResumeMs ?? resumePositionMs
            let startOffset: Double? = startMs.flatMap { ms in
                ms == 0 ? 0 : (ms > 2_000 ? Double(ms) / 1000.0 : nil)
            }
            if transform || keyedOpen,
               let handle = PlayerRelay.shared.open(url, headers: requestHeaders,
                                                    purpose: .dvr(startOffset: startOffset, transform: transform)) {
                relay = handle
                assetURL = handle.url
                dvrRewrite = transform
                debugLog("[AVP-DVR] playlist rewrite \(transform ? "on (leading DISCONTINUITY dropped locally)" : "off (\(DVRPlaylistRewrite.disabled ? "developer switch" : "not a server HLS URL"))"), through the relay title=\(channelName)")
            } else if keyedOpen {
                debugLog("[AVP-DVR] relay unavailable: playing without the key title=\(channelName)")
            }
        }
        var hvcLoader: MP4HEVCTagLoader?
        if adoptedPlayer == nil, relay == nil, let probe = MP4HEVCTagLoader.take(for: url),
           let custom = MP4HEVCTagLoader.customURL(for: url) {
            // The loader fetches every byte itself, with the key and the
            // redirect rule; the player only sees the custom scheme.
            assetURL = custom
            hvcLoader = MP4HEVCTagLoader(realURL: url, headers: requestHeaders, probe: probe)
        }
        #if os(iOS)
        var vodHandoverUpstream: URL?
        #endif
        /// Set when the handover takes the start decision: the tile does not
        /// start playback itself (refused stays paused at the resume point).
        var vodStartAwaitsGate = false
        if keyedOpen, relay == nil, hvcLoader == nil, !isDVR {
            // On demand stays the user's on Dispatcharr (limits, flags,
            // stats) only with the key on every request, so it plays through
            // the relay. Two exceptions play the server's own session URL
            // with no key at all, which the server answers anonymously:
            // a system HTTP proxy or PAC (it can capture 127.0.0.1, see
            // HLSDelivery), and an AirPlay route already up (the receiver
            // fetches the item URL itself and cannot reach 127.0.0.1; this
            // is what AirPlay did before). A recording needs the key on
            // every request and has no such form.
            let headerFree: String? = {
                guard isVOD, !PlayerRelayPolicy.needsSignInOnEveryRequest(url) else { return nil }
                if HLSDelivery.systemProxyDescription() != nil { return "system proxy" }
                // The headless start's verdict (decided above): the
                // receiver plays the server's URL; anything else stays on
                // the relay here, held off the receiver.
                if vodAirPlay == .handOff { return "AirPlay route up" }
                return nil
            }()
            if let headerFree {
                if headerFree == "system proxy" { PlayerRelay.shared.noteSystemProxyFallback() }
                debugLog("[AVP-MV] VOD plays without the key (\(headerFree)) title=\(channelName)")
            } else if let handle = PlayerRelay.shared.open(url, headers: requestHeaders, purpose: isVOD ? .vod : .live) {
                relay = handle
                assetURL = handle.url
                #if os(iOS)
                if isVOD { vodHandoverUpstream = url }
                #endif
            } else {
                debugLog("[AVP-MV] relay unavailable: playing without the key title=\(channelName)")
            }
        }
        let asset = AVURLAsset(url: assetURL, options: options)
        if let hvcLoader {
            asset.resourceLoader.setDelegate(hvcLoader, queue: hvcLoader.queue)
            objc_setAssociatedObject(asset, &mp4HEVCTagLoaderKey, hvcLoader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        if url.scheme == HLSDelivery.scheme {
            asset.resourceLoader.setDelegate(HLSResourceLoaderRegistry.shared,
                                             queue: HLSResourceLoaderRegistry.shared.queue)
        }
        let playerItem = adoptedPlayer?.currentItem ?? AVPlayerItem(asset: asset)
        if adoptedPlayer == nil, ["mp4", "m4v", "mov"].contains(url.pathExtension.lowercased()) {
            requestDirectVODFrameRate(asset)
        }
        // Live-edge point: trust the server, do not force an offset. The
        // Dispatcharr HLS output now pins the join point itself, correctly for
        // each mode: #EXT-X-START ~3 target durations back on the standard
        // output (safe, no CoreMedia -16832 stall-danger), and PART-HOLD-BACK
        // ~1.5s on the Low-Latency output. A hard-coded configuredTimeOffsetFromLive
        // would override both and, on the LL path, pin latency at our guess
        // instead of riding the live edge. Preserve whatever start point the
        // server hands us across stalls. (mpv never needs this: it reads a
        // continuous MPEG-TS stream with no live edge to ride.) Deliberately no
        // fallback configuredTimeOffsetFromLive when EXT-X-START is absent:
        // AVPlayer's own PART-HOLD-BACK / 3x-TARGETDURATION default is safe, an
        // override would pin LL latency, and a server that joins us into an
        // unservable edge is recovered by the stall watchdog below.
        playerItem.automaticallyPreservesTimeOffsetFromLive = true
        // Stream Buffer (Settings > App Behaviors), AVPlayer-live parity
        // with mpv's cache-secs: a bursty upstream (field 2026-08-30, MLS
        // event feed arriving at 0.8x realtime for ~25s stretches, then
        // catching up in bursts) starves a player holding only the
        // default ~3-target-duration edge distance - one ~2s stall per
        // window. The user's chosen seconds ride ON TOP of that default
        // so 0 stays byte-identical to today's low-latency join, and a
        // 3-5s setting absorbs the deficit at the cost of that much
        // added latency. Live tiles only: VOD/DVR/catch-up have no edge.
        let streamBufferSeconds = UserDefaults.standard.double(forKey: "appBehaviorsStreamBufferSeconds")
        let isLiveTune = !isVOD && !isDVR && catchup == nil
        // Hold-back learned from this channel's PREVIOUS stalls, applied
        // here at join time. Raising it mid-playback is what replayed
        // content on the user (see the holdback note in
        // AVPlayerProgressDriver.logPerfSummary); at join there is no
        // playhead to move, so it is free.
        let holdbackKey = isLiveTune ? liveSourceURL.absoluteString : nil
        let learned = holdbackKey.map { LiveEdgeHoldback.offset(for: $0) } ?? LiveEdgeHoldback.base
        // Join offset geometry (session7, ESPN 18:06:52-18:07:18). The
        // playlist's TARGETDURATION sets AVPlayer's poll cadence, so a
        // player parked only 6 s back has barely one poll of slack. Three
        // target durations is AVPlayer's own default hold-back for a
        // reason; take the largest of that, what this channel's stalls
        // have taught us, and the 6 s floor, then add the user's Stream
        // Buffer. Same 18 s ceiling as before.
        let joinTargetDuration = isLiveTune ? (remuxer?.advertisedTargetDuration.get() ?? 0) : 0
        // An AirPlay LAN item gets no configured
        // offset: the receiver starts at the playlist's default point and
        // the LAN playlist's publication delay sets its distance from the
        // real edge.
        let isLANItem = url.scheme == "http" && url.host != "127.0.0.1"
            && (remuxer?.lanHoldBack.get() ?? 0) > 0
        // Developer Force HLS (device log 2026-10-07 09:47-10:01, ESPN2 HD):
        // the server's token playlist joined 6 s back (no remuxer, so no
        // advertised target duration) with 4 s segments, TARGETDURATION 6
        // and a proxy that publishes in 5 to 6 s bursts. AVP-PERF edge
        // swung between -0.9 and -12.9 s, CoreMedia logged -12888
        // (playlist unchanged > 1.5x target duration) seven times, and the
        // buffer ran empty at +28 s and +71 s for 7 to 8 s each. Sit about
        // three segments back and ask for two segments of forward buffer;
        // the content behind the edge already exists on the server, so the
        // buffer fills at link speed and does not gate the start.
        let isForceHLSDirect = isLiveTune && !isLANItem && PlaybackFeatureFlags.forceHLS
            && (forceHLSSession != nil || (url.query ?? "").contains("output_format=hls"))
        if adoptedPlayer != nil {
            debugLog("[AVP-RETAIN] adopted item keeps its live offset channel=\(channelName)")
        } else if isLiveTune, isLANItem {
            debugLog("[AVP-AIRPLAY] LAN item: no configured join offset (default start point; the LAN publication delay holds it back) channel=\(channelName)")
        } else if isForceHLSDirect {
            let offset = min(18.0, max(Self.forceHLSLiveOffset, learned) + streamBufferSeconds)
            playerItem.configuredTimeOffsetFromLive = CMTime(seconds: offset, preferredTimescale: 600)
            playerItem.preferredForwardBufferDuration = Self.forceHLSForwardBuffer
            debugLog(String(format:
                "[FORCE-HLS] join offset %.1fs (floor %.1f, learned %.1f, stream buffer %.1f), fwdBuf %.0fs channel=%@",
                offset, Self.forceHLSLiveOffset, learned, streamBufferSeconds,
                Self.forceHLSForwardBuffer, channelName))
            // The recommended offset is known only once the playlist has
            // loaded; honor it when it asks for more distance.
            var offsetObs: NSKeyValueObservation?
            offsetObs = playerItem.observe(\.status, options: [.new]) { item, _ in
                guard item.status != .unknown else { return }
                offsetObs?.invalidate()
                offsetObs = nil
                guard item.status == .readyToPlay else { return }
                let recommended = item.recommendedTimeOffsetFromLive.seconds
                var chosen = offset
                if recommended.isFinite, recommended > offset, recommended <= 30 {
                    chosen = recommended
                    item.configuredTimeOffsetFromLive = CMTime(seconds: chosen, preferredTimescale: 600)
                }
                debugLog(String(format: "[FORCE-HLS] live offset %.1fs (recommended %@s) channel=%@",
                                chosen, recommended.isFinite ? String(format: "%.1f", recommended) : "-",
                                channelName))
            }
        } else if isLiveTune, remuxer?.isAudioOnlyProgram == true {
            // Audio-only program (GH AerioTV#90): no video GOPs to hold back
            // for, and READY already means two full 2 s audio segments. Join
            // three target durations back (2026-10-15: 2x left AVPlayer no
            // margin on a clean AAC feed and it chopped from the first
            // seconds); a stall-learned hold-back above it still applies. Capped
            // at 20 s, not 18: the audio-only bursty-feed rule learns up to
            // 20 s (AVPlayerProgressDriver.checkAudioOnlyBurstyFeed).
            let learnedExtra = learned > LiveEdgeHoldback.base ? learned : 0
            let offset = min(LiveEdgeHoldback.audioOnlyCap, max(3 * max(joinTargetDuration, 2), learnedExtra) + streamBufferSeconds)
            playerItem.configuredTimeOffsetFromLive =
                CMTime(seconds: offset, preferredTimescale: 600)
            debugLog(String(format:
                "[AVP-MV] live edge offset %.1fs at join (audio-only program: 3x targetDuration %.1f, learned %.1f, stream buffer %.1f) channel=%@",
                offset, joinTargetDuration, learned, streamBufferSeconds, channelName))
            driverJoinOffset = offset
            driverOffsetFloor = offset
        } else if isLiveTune {
            let floor = max(3 * joinTargetDuration, learned, LiveEdgeHoldback.base)
            let offset = min(18.0, floor + streamBufferSeconds)
            playerItem.configuredTimeOffsetFromLive =
                CMTime(seconds: offset, preferredTimescale: 600)
            debugLog(String(format:
                "[AVP-MV] live edge offset %.1fs at join (3x targetDuration %.1f = %.1f, learned %.1f, floor %.1f, stream buffer %.1f) channel=%@",
                offset, joinTargetDuration, 3 * joinTargetDuration, learned,
                LiveEdgeHoldback.base, streamBufferSeconds, channelName))
            driverJoinOffset = offset
            driverOffsetFloor = max(learned, LiveEdgeHoldback.base) + streamBufferSeconds
        }
        // Forward buffer: left at AVPlayer's automatic default (0). A device
        // capture DISPROVED the idea that a forced preferredForwardBufferDuration
        // does not gate first frame: forcing 12s gated tune-in to ~11.8s on a
        // bandwidth-limited (WAN/cellular) path, because
        // automaticallyWaitsToMinimizeStalling (default true) waits to fill that
        // buffer and a ~1x-realtime link needs ~12s to do so (Apple's own caveat
        // that a large value delays start). On LAN the same 12s filled instantly
        // (343ms first frame, zero stalls over a long run), so the cushion was
        // invisible there but pure downside off-LAN, and it did NOT prevent the
        // one WAN stall anyway. Automatic adapts per link: near-instant on LAN
        // (huge headroom keeps it stall-free), fastest-safe off-LAN. The 9s
        // offset above stays as the only explicit live-edge lever; the real
        // low-latency-AND-no-stall fix off-LAN is server-side LL-HLS.
        // EXCEPTION (2026-08-26 jetsam, second event): the MKV-remux VOD
        // path serves from loopback, where AVPlayer observes ~1.9 Gbps
        // and its automatic forward buffer balloons - on a ~65 Mbps UHD
        // remux that alone is hundreds of MB, and the app died at 1.19GB
        // footprint DURING SMOOTH PLAYBACK (rss hit 808MB within 90s of
        // start). Localhost refills 15s in ~1s, so a bounded buffer
        // costs nothing there; the WAN caveat above does not apply
        // because the slow hop (provider -> engine) has its own
        // flow-controlled buffer ahead of the loopback server.
        let isLoopback = (url.host == "127.0.0.1" || url.host == "localhost")
        let isLoopbackVOD = isVOD && isLoopback
        // Catch-up loopback too: line-rate ingest leaves an hours-deep
        // "live" window that automatic buffering gorges on at ~3Gbps
        // during startup - churn that lets audio start while video
        // decode lags seconds behind (field 2026-08-28). 15s bounds it;
        // the disk window makes deeper buffering pointless anyway.
        if adoptedPlayer == nil, isLoopbackVOD || (catchup != nil && isLoopback) {
            playerItem.preferredForwardBufferDuration = 15
        }
        // NO first-play buffering override. The 2026-09-11 17:15 device
        // session (session2.txt) is the counter-experiment: with
        // `automaticallyWaitsToMinimizeStalling = false` and a 2 s
        // forward buffer, AVPlayer reported timeControlStatus .playing
        // IMMEDIATELY and then never advanced the clock - eleven
        // consecutive "[AVP-FREEZE] clock advanced 0.000s ... pos 0.0s,
        // status playing" ticks per tune (session2.txt:302-347), and
        // CoreMedia answered -16832 "restarting from end of live
        // playlist - stall danger" (session2.txt:398). The ONE channel
        // that played that session was the one whose second remuxer ran
        // under the automatic policy. Automatic waiting is what actually
        // starts a live remux stream; leave it alone.
        debugLog("[AVP-MV] live offset=server fwdBuf=\(isLoopbackVOD ? "15s (loopback VOD)" : (isForceHLSDirect ? "\(Int(Self.forceHLSForwardBuffer))s (Force HLS)" : "automatic")) channel=\(channelName)")
        let avPlayer = adoptedPlayer ?? AVPlayer(playerItem: playerItem)
        #if os(iOS)
        let externalAllowedAtInit = avPlayer.allowsExternalPlayback
        #endif
        // The relay session lives as long as this player (Kept Live keeps
        // it; the DVR no-media reload rebuilds the item on the same URL).
        avPlayer.retainRelay(relay)
        // FORCE-HLS: automaticallyWaitsToMinimizeStalling stays ON for server
        // HLS items. Turning it off (tested 2026-10-05, iPhone) started 2 ms
        // after open but parked AVPlayer at the live edge with no buffer: the
        // clock froze 4 to 9 s every cycle for the whole session while the
        // stall counter stayed at zero. The default waits ~3 s and then
        // holds 10 to 15 s behind the edge with no freezes.
        // Explicit readyToPlay marker (review 2026-09-11, marker
        // inventory): the log had no discrete line for it, only the
        // layer's isReadyForDisplay, so "how long did AVPlayer take to
        // accept the playlist" was guesswork.
        let authToken = teardownToken
        var itemReadyObs: NSKeyValueObservation?
        itemReadyObs = playerItem.observe(\.status, options: [.new]) { item, _ in
            guard item.status != .unknown else { return }
            if item.status == .readyToPlay {
                TuneTimeline.shared.mark("ready")
                debugLog("[AVP-ITEM] AVPlayerItem readyToPlay")
                // HDR evidence: what AVFoundation decided the video track's
                // colour is (an SDR transfer here means the picture is tone
                // mapped no matter what the panel mode is).
                let videoTracks = item.tracks.filter { $0.assetTrack?.mediaType == .video }
                if videoTracks.isEmpty {
                    debugLog("[AVP-HDR] ready with no video track (tracks=\(item.tracks.count))")
                    // Direct HLS on an HEVC channel (iPhone 2026-11-06
                    // 16:05:01, ESPN UHD; Apple TV the same path): AVPlayer
                    // drops HEVC carried in TS segments, reaches readyToPlay
                    // with audio only, and play() was already called, so
                    // about a second of audio played before the watchdog's
                    // next poll handed the tune to the TS remuxer. Mute this
                    // player now (the fallback builds a fresh one) and ask
                    // for the verdict at once. Radio tunes keep their audio;
                    // the watchdog accepts those.
                    if isForceHLSDirect,
                       !AudioOnlyTuneIntent.shared.radioRequested,
                       !DeclaredRadioChannels.shared.contains(removingHLSOutputFormat(url).absoluteString) {
                        avPlayer.isMuted = true
                        debugLog("[FORCE-HLS] ready with no video track channel=\(channelName): output muted, asking the watchdog now")
                        stallWatchdog?.pollNow()
                    }
                }
                for t in videoTracks {
                    guard let at = t.assetTrack else { continue }
                    Task {
                        let fds = (try? await at.load(.formatDescriptions)) ?? []
                        for fd in fds {
                            let sub = CMFormatDescriptionGetMediaSubType(fd)
                            let fourcc = String(bytes: [24, 16, 8, 0].map { UInt8((sub >> $0) & 0xFF) }, encoding: .ascii) ?? "?"
                            let tf = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String ?? "none"
                            let prim = CMFormatDescriptionGetExtension(fd, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String ?? "none"
                            debugLog("[AVP-HDR] video track codec=\(fourcc) transfer=\(tf) primaries=\(prim)")
                        }
                    }
                }
                if PlaybackFeatureFlags.forceHLS,
                   (url.query ?? "").contains("output_format=hls") {
                    // AVPlayer follows the 302 internally; the access log
                    // is the only record of where it actually landed.
                    let events = item.accessLog()?.events ?? []
                    let uris = events.compactMap { $0.uri }
                    debugLog("[FORCE-HLS] readyToPlay channel=\(channelName) requested=\(url.absoluteString) accessLog uri=\(uris.isEmpty ? "-" : uris.joined(separator: " | ")) server=\(events.last?.serverAddress ?? "-") redirectedToHLS=\(uris.contains { HLSCapabilityStore.redirectLooksLikeHLS(URL(string: $0)) && !$0.contains("output_format=hls") })")
                }
            } else {
                debugLog("[AVP-ITEM] AVPlayerItem status=failed (\(item.error?.localizedDescription ?? "unknown")) \(TSHLSRemuxer.itemFailureDetail(item))")
                // A direct open the server refused with 401: the key broker
                // decides (one retry, or the hold), not the fallback ladder.
                if TSHLSRemuxer.itemSaw401(item), StreamKeyGate.apiKey(in: requestHeaders) != nil {
                    Task { @MainActor in
                        guard authToken == teardownToken else { return }
                        failOrFallback("direct HTTP 401")
                    }
                }
            }
            itemReadyObs?.invalidate()
            itemReadyObs = nil
        }
        #if os(iOS)
        // Remote-session card (2026-09-12): AirPlay state for the card comes
        // off whichever AVPlayer is currently feeding output. The audio tile
        // is the one that can own an external route.
        // Multiview composite (2026-10-06): every real tile is a source the
        // compositor reads; while an AirPlay composite runs they stay on
        // this device and the hidden composite tile owns the route.
        MultiviewCompositeTaps.shared.register(tileID: tileID, player: avPlayer, item: playerItem, remuxer: remuxer)
        vodAirPlayHandover?.detach()
        vodAirPlayHandover = nil
        mkvAirPlayGate?.detach()
        mkvAirPlayGate = nil
        if MultiviewCompositeTaps.ownsAirPlay(tileID: tileID) {
            // Held before attach, which would otherwise hand the receiver
            // the 127.0.0.1 relay item.
            // Headless start refused or held: off the receiver before
            // attach, which would otherwise hand it the item.
            if let v = vodAirPlay, v != .handOff { AirPlayTileDelivery.holdExternalOff(avPlayer) }
            // A movie or episode playing here through the relay (127.0.0.1)
            // never goes external: no receiver can fetch that item. With
            // external allowed, an AirPlay pick mid-play made AVFoundation
            // hand the receiver the relay item at once (device log
            // 2026-11-17 11:15:42.685: the fullscreen player was dismissed
            // for it before the gate's decision at 11:15:42.843), a receiver
            // session that was torn down 160 ms later for the fresh player
            // the restart builds, and that player's take then waited 1.3 s on
            // the main thread inside AVFoundation (11:15:50.021). The hold
            // starts with the player, because the system flips a player to
            // external the instant the route is picked, before any app code
            // runs; the route change still reaches the handover, which
            // decides and restarts for the receiver. Held for the player's
            // life (the hold is weak; teardown ends it).
            // Not with a wired display or Screen Mirroring and no AirPlay
            // output: that external fullscreen plays the loopback item, as
            // before. A later switch to AirPlay still reaches the handover.
            let loopbackHoldApplies = !AirPlayMonitor.wiredOrMirroredWithoutAirPlay
            if vodAirPlay == nil, vodHandoverUpstream != nil, assetURL != url, loopbackHoldApplies {
                AirPlayTileDelivery.holdExternalOff(avPlayer)
                debugLog("[AVP-AIRPLAY] VOD \(channelName): relay item (127.0.0.1): external playback held off for this player; an AirPlay pick restarts for the receiver")
            }
            // The MKV loopback remux the same way: a mid-play pick flipped
            // it to the receiver before MKVVODAirPlayGate decided (the card
            // went active, the player closed to it, and the gate's hold then
            // started the monitor's release grace). The gate releases this
            // hold for a receiver it hands the item to.
            let mkvHeldAtCreation = vodMKVRemuxStart && vodAirPlay == nil && loopbackHoldApplies
            if mkvHeldAtCreation {
                AirPlayTileDelivery.holdExternalOff(avPlayer)
                debugLog("[AVP-AIRPLAY] VOD \(channelName): MKV remux item (127.0.0.1): external playback held off until the AirPlay gate decides")
            }
            AirPlayMonitor.shared.attach(avPlayer)
            // Only the loopback remux item: a non-Matroska file the MKV
            // probe bounced to direct play keeps mkvServer set.
            if vodMKVRemuxStart {
                let gate = MKVVODAirPlayGate(player: avPlayer, source: streamURL, label: channelName)
                let pauseStore = progressStore
                gate.onRefused = { pauseStore.noteUserPause(true, positionSeconds: avPlayer.currentTime().seconds) }
                gate.attach(startVerdict: vodAirPlay, heldAtCreation: mkvHeldAtCreation)
                mkvAirPlayGate = gate
            }
            // A direct headless start gets the handover too (take deadline,
            // background, a later re-pick), keyed or not.
            if let upstream = vodHandoverUpstream ?? ((vodAirPlay != nil && !vodMKVRemuxStart) ? url : nil) {
                let handover = RelayVODAirPlayHandover(player: avPlayer, upstream: upstream, relayURL: assetURL,
                                                       label: channelName)
                handover.onItemSwapped = { item, receiverPlays in
                    stallWatchdog?.setSuspended(receiverPlays, item: item)
                }
                handover.onRestartForReceiver = { seconds, why in
                    restartVODForAirPlayReceiver(at: seconds, why: why)
                }
                let pauseStore = progressStore
                handover.onRefused = { pauseStore.noteUserPause(true, positionSeconds: avPlayer.currentTime().seconds) }
                if let v = vodAirPlay {
                    // A keyed title's restart for the receiver: a take that
                    // times out goes back to the relay here, with the key
                    // (the local start skips the receiver decision, so once).
                    if restartedForReceiver, v == .handOff, keyedOpen {
                        handover.onTakeTimedOut = { seconds in
                            restartVODForAirPlayReceiver(at: seconds, why: "the receiver did not take the restart",
                                                         forReceiver: false)
                        }
                    }
                    handover.attachStarted(verdict: v)
                } else if localAfterTimeout {
                    // Kept here like a take that timed out: only a newly
                    // picked receiver tries again.
                    handover.attachStarted(verdict: .held)
                } else {
                    handover.attach()
                }
                vodAirPlayHandover = handover
            }
            if let v = vodAirPlay, v != .handOff {
                // The movie stays on this device, not started (the version
                // fallback runs or the alert is up), paused when refused.
                // A headless start with no search never gets here (not
                // started at the verdict, owner 2026-11-17); the expand
                // below is a no-op unless the start is still headless.
                vodStartAwaitsGate = true
                if v == .refused {
                    progressStore.noteUserPause(true, positionSeconds: Double(progressStore.explicitResumeMs ?? resumePositionMs ?? 0) / 1000)
                }
                debugLog("[AVP-AIRPLAY] VOD \(channelName): path=this device (\(v == .refused ? "refused, paused" : "held for the version fallback's own copy")), external playback held off")
                if AirPlayVersionFallback.shared.holdsHeadlessStart {
                    // Owner 2026-11-17: the search (and a switched copy's own
                    // headless start) runs behind the card; when nothing
                    // reaches the receiver the title is not started.
                    debugLog("[AVP-AIRPLAY] VOD \(channelName): stayed behind the card for the version search (no fullscreen player)")
                } else {
                    debugLog("[AVP-AIRPLAY] VOD \(channelName): expanded on this device (\(v == .refused ? "refused, no version search" : "held, no version search"))")
                    AirPlayMonitor.shared.headlessTuneFellBack(reason: "the receiver cannot play this movie")
                }
            }
            if let mux = remuxer {
                airPlayDelivery.onWatchdogs = { suspend, item in
                    stallWatchdog?.setSuspended(suspend, item: item)
                }
                // Class ref, safe across view-struct copies.
                let store = progressStore
                airPlayDelivery.isUserPaused = { store.userPaused }
                airPlayDelivery.onRebuildForReceiver = { rebuildForAirPlayReceiver() }
                setLANCard(on: mux)
                airPlayDelivery.attach(player: avPlayer, remuxer: mux,
                                       loopbackURL: readyLocalURL, channelName: channelName)
                airPlayDelivery.noteStartItem(playerItem)
            }
        }
        #endif
        // Live truth at this instant, never a captured snapshot.
        #if os(iOS)
        avPlayer.isMuted = MultiviewCompositeTaps.isMuted(tileID: tileID, audioID: MultiviewStore.shared.audioTileID)
            || HeadlessPlaybackController.shared.isActive
        #else
        avPlayer.isMuted = (MultiviewStore.shared.audioTileID != tileID)
        #endif
        // VOD resume (Continue Watching): the store carries the offset
        // the container preloaded; AVPlayer queues the seek until the
        // item is ready, so firing it here is safe and race-free.
        let resumeMs = progressStore.explicitResumeMs ?? resumePositionMs
        var deferDVRStartPlay = false
        if isDVR, resumeMs == 0, !dvrRewrite {
            // "Watch from Beginning" on an in-progress recording: without
            // a seek, a live-shaped playlist starts at the live edge.
            // The pre-ready queued seek alone is NOT enough: when the item
            // reaches readyToPlay, AVPlayer's live-edge positioning for a
            // live-shaped playlist stomps it, and playback lands at the
            // edge anyway (tester 2026-08-31: "Watch from Beginning went
            // to Live"; log showed the queued seek then edge=-7.0s). So
            // re-issue the seek at readiness, when it sticks. The DVR
            // playlist never rolls anything off, so position 0 is always
            // in the window.
            // GH #93: play() is HELD until the readiness seek lands.
            // Playing first started the item at the live edge, so the
            // reporter heard edge audio and saw the edge frame ("first
            // frame rendered ... clock at 2857.15s") before the seek to 0
            // threw it away and the picture had to rebuild from the start
            // while audio raced ahead. Nothing renders until we are at 0.
            deferDVRStartPlay = true
            avPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: Self.dvrStartSeekTolerance)
            let startPaused = shouldPause
            var readyObs: NSKeyValueObservation?
            readyObs = playerItem.observe(\.status, options: [.new]) { item, _ in
                guard item.status != .unknown else { return }
                if item.status == .readyToPlay {
                    // Device 2026-10-12 (f6a407c): re-issue ONLY when the
                    // queued seek did not stick (that run sat at 675.8 s,
                    // the edge, so it is still needed there). When the
                    // item is already at the start, a second seek is pure
                    // pipeline churn; start playback directly.
                    let here = avPlayer.currentTime().seconds
                    if here.isFinite, here < Self.dvrStartSeekTolerance.seconds + 0.5 {
                        debugLog("[AVP-DVR] queued from-beginning seek already landed (pos=\(String(format: "%.2f", here))s); no re-issue")
                        if !startPaused { Self.playAndVerify(avPlayer, item: item) }
                        // Safety net for the 2026-08-31 stomp (live-edge
                        // positioning AT readiness): if the item jumped to
                        // the edge after all, seek back once.
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                            guard avPlayer.currentItem === item else { return }
                            let pos = avPlayer.currentTime().seconds
                            if pos.isFinite, pos > 10 {
                                debugLog("[AVP-DVR] start jumped to \(String(format: "%.1f", pos))s after readiness; seeking back to the beginning")
                                avPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: Self.dvrStartSeekTolerance)
                            }
                        }
                        readyObs?.invalidate()
                        readyObs = nil
                        return
                    }
                    let issued = Date()
                    avPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: Self.dvrStartSeekTolerance) { finished in
                        debugLog("[AVP-DVR] from-beginning seek landed finished=\(finished) in \(Int(Date().timeIntervalSince(issued) * 1000))ms pos=\(String(format: "%.1f", avPlayer.currentTime().seconds))s; \(startPaused ? "staying paused" : "starting playback")")
                        guard !startPaused else { return }
                        Self.playAndVerify(avPlayer, item: item)
                    }
                    debugLog("[AVP-MV] DVR from-beginning seek re-issued at readyToPlay")
                } else if !startPaused {
                    // Failed item: let the normal failure path see a
                    // player that was asked to play.
                    avPlayer.play()
                }
                readyObs?.invalidate()
                readyObs = nil
            }
            debugLog("[AVP-MV] DVR from-beginning seek queued (play held until it lands) title=\(channelName)")
        }
        if isVOD || (isDVR && !dvrRewrite), let ms = resumeMs, ms > 2_000 {
            let t = CMTime(value: CMTimeValue(ms), timescale: 1_000)
            // EXACT seek: infinite tolerance snapped to the nearest
            // segment boundary - up to ~6s drift per version switch with
            // 6s cue segments, which read as "doesn't pick back up at
            // the same time" when A/B-ing copies (field find
            // 2026-08-26). Exact costs one keyframe-to-target decode.
            avPlayer.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
            debugLog("[AVP-MV] VOD resume seek to \(ms / 1000)s (exact) title=\(channelName)")
        }
        // A rebuild (reconnect, retune after an error) of a tile the user
        // paused stays paused; a new tune clears the flag (streamURL change).
        let userHeld = progressStore.userPaused
        if userHeld { debugLog("[AVP-NUDGE] skipped: user paused (pipeline start) channel=\(channelName)") }
        if vodStartAwaitsGate { debugLog("[AVP-AIRPLAY] VOD \(channelName): start play left to the AirPlay format gate") }
        if !shouldPause, !deferDVRStartPlay, !userHeld, !vodStartAwaitsGate {
            if dvrRewrite {
                // Start point comes from #EXT-X-START in the rewritten
                // playlist; no client seek. Prove the rate took, and
                // reload the item once if nothing is loaded at the clock.
                Self.playAndVerify(avPlayer, item: playerItem)
                Self.armDVRNoMediaWatchdog(avPlayer, item: playerItem, url: assetURL, options: options)
            } else {
                avPlayer.play()
            }
        }
        #if os(iOS)
        if vodAirPlay == .handOff {
            debugLog("[AVP-AIRPLAY] VOD \(channelName): path=receiver; start order (as live): AVPlayer(playerItem: \(vodMKVRemuxStart ? "loopback remux" : (relay == nil ? "server URL, no key" : "relay"))) with allowsExternalPlayback=\(externalAllowedAtInit) at init, route up -> AirPlayMonitor.attach (external on) -> resume seek \(resumeMs.map { $0 > 2_000 ? "\($0 / 1000)s" : "none" } ?? "none") -> \(!shouldPause && !userHeld ? "play" : "no play (paused)"); no item swap")
        }
        #endif
        // Loopback VOD: keep a spinner up until the clock actually
        // moves. The first segment build on a resumed 4K title over
        // slow Wi-Fi can take close to a minute, and the screen was
        // pure black the whole time (2026-08-26 iPhone find). Cleared
        // by the currentMs observer below the body.
        if isLoopbackVOD { statusText = "Buffering..." }
        player = avPlayer
        // Bridge this tile's AVPlayer into the chrome's store. When this
        // tile is the audio tile, the container chrome's scrubber /
        // play-pause / track pickers / stream info now drive it (they
        // were inert over an AVPlayer tile before). Tear any prior one
        // down first (channel swap reuses the tile).
        driver?.teardown()
        // isLive must be truthful: the driver's duration/position
        // observers all guard on it, so a VOD tile driven as live gets
        // durationMs 0 and the chrome renders the scrubber-less live
        // layout (field find: "can't scrub at all", Speak No Evil).
        driver = AVPlayerProgressDriver(
            player: avPlayer, store: progressStore,
            isLive: !(isVOD || isDVR || catchup != nil), applyGravity: { _ in })
        // Where a stall-learned hold-back is recorded for the NEXT tune.
        driver?.liveHoldbackKey = holdbackKey
        driver?.liveChannelName = channelName
        // Freeze detector: a player we asked to play that sits at rate 0
        // is a freeze too (device 2026-10-12, held DVR start).
        driver?.expectPlaying = !shouldPause
        // The driver re-applies the join offset only inside the first 30 s
        // and only with an empty buffer (writing it on a healthy playing
        // item is what seeks backward). Never wired for a LAN item, which
        // must carry no configured offset.
        if isLiveTune, !isLANItem, let mux = remuxer {
            driver?.appliedLiveOffset = driverJoinOffset
            driver?.liveOffsetFloor = driverOffsetFloor
            driver?.liveTargetDuration = { mux.advertisedTargetDuration.get() }
        }
        // First frame closes the press-to-picture clock and releases any
        // display-mode switch that was deferred out of the tune.
        driver?.onFirstFrame = {
            // TuneTimeline.firstFrame() is closed by the driver itself at
            // the same moment (it owns the clock-advance detection).
            guard !firstFrameSeen else { return }
            firstFrameSeen = true
            failedChannelID = nil
            clearLiveFailureDisplay("first frame")
            if let started = forceHLSStartedAt {
                forceHLSStartedAt = nil
                debugLog("[FORCE-HLS] first frame channel=\(channelName) in \(Int(Date().timeIntervalSince(started) * 1000))ms from AVPlayer open (direct HLS)")
            }
            // The direct-HLS paths never set readyLocalURL (no remuxer), so
            // the handler that clears the loading overlay for remux tiles
            // never runs; "Preparing..." with its byte counter stayed over
            // live video for a whole Force HLS session (2026-10-07), and
            // "Retrying..." stayed for minutes after the watchdog's fresh
            // pipeline came up on direct HLS (Apple TV 2026-10-11 11:14).
            if remuxer == nil, mkvServer == nil,
               statusText == "Preparing..." || statusText == "Tuning..."
                || statusText == "Retrying..." {
                statusText = nil
            }
            if let pending = pendingDisplayCriteria {
                pendingDisplayCriteria = nil
                debugLog("[AVP-DISPLAY] applying deferred display criteria now that the first frame is up")
                applyDisplayCriteria(width: pending.width, height: pending.height,
                                     fps: pending.fps, is10Bit: pending.tenBit, force: true)
            }
        }
        if let cu = catchup {
            // Pinned EPG duration + base-offset position composition; the
            // chrome's seekAction becomes the window re-tune (must come
            // AFTER driver init - wireCommands just installed the plain
            // seek).
            driver?.catchupBaseMs = catchupBaseMs
            progressStore.durationMs = cu.programDurationMs
            progressStore.seekAction = { target in performCatchupSeek(target, cu) }
        }
        if liveRewindArmed || directHLSWindowArmed, !isVOD, !isDVR {
            driver?.liveRewindWindowActive = true
            LiveRewindEngine.shared.beginExternalWindow(owner: tileID)
            if directHLSWindowArmed {
                debugLog("[AVP-REWIND] direct HLS: server playlist window drives the transport channel=\(channelName)")
            }
        }
        // MKV-remux tiles: tell the loopback server about every user seek
        // so it can drop the old neighbourhood's span/segment caches
        // (~200MB of stale Data on a high-bitrate title). Wrap must come
        // AFTER driver init (wireCommands just installed the plain seek)
        // and stays out of the catch-up branch (mutually exclusive with
        // mkvServer, but ordering here keeps that obvious).
        if isVOD, let srv = mkvServer {
            let baseSeek = progressStore.seekAction
            progressStore.seekAction = { [weak srv] target in
                srv?.noteSeek(targetMs: target)
                baseSeek?(target)
            }
        }
        // MKV subtitle picker: the overlay store owns subtitle state, so
        // the store's subtitle fields are OURS, not the driver's (the
        // legible group is empty - subs never ride the HLS master, see
        // AVPSubtitleCueStore). Must come AFTER the driver init above:
        // wireCommands just reassigned setSubtitleTrackAction.
        if isVOD, mkvServer != nil, !subtitleStore.tracks.isEmpty {
            let subStore = subtitleStore
            let store = progressStore
            store.externalSubtitleControl = true
            store.subtitleTracks = subStore.tracks.map {
                MediaTrack(id: $0.number, type: "sub", title: $0.name,
                           lang: $0.language, codec: "", isDefault: false)
            }
            store.currentSubtitleTrackID = 0
            store.setSubtitleTrackAction = { id in
                subStore.activeTrack = id == 0 ? nil : id
                store.currentSubtitleTrackID = id
                debugLog("[AVP-MV] subtitle track -> \(id == 0 ? "off" : String(id))")
            }
        }
        // Fast path: AVFoundation's own diagnosis of a rejected playlist / failed
        // reload arrives as an errorLog entry; escalate the fatal codes straight
        // to the mpv engine instead of logging and stranding the tile.
        driver?.onUnrecoverable = { failOrFallback($0) }
        // Report the real video aspect once decode knows it, so the
        // focus border can trace the picture instead of the tile frame.
        // presentationSize fires repeatedly (often with the SAME size) as the
        // pipeline settles; each distinct value writes @Published
        // tileVideoAspects, which re-lays out the whole container. removeDuplicates()
        // collapses the redundant fires so the aspect (and its layout pass) lands
        // once instead of on every KVO tick during the first-frame window. The
        // timing log tells us, from the next device run, whether that layout pass
        // is the ~650ms first-frame hang or whether the cost is inside
        // AVFoundation's own first-frame decode (in which case it isn't ours to fix).
        sizeObservation = playerItem.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .removeDuplicates()
            .sink { size in
                guard size.width > 0, size.height > 0 else { return }
                // A picture with a size: the no-picture ladder starts over.
                if noPictureRetries != 0 { noPictureRetries = 0 }
                let t0 = Date()
                MultiviewStore.shared.registerVideoAspect(size.width / size.height, for: tileID)
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                if ms > 50 {
                    debugLog("[AVP-MV] registerVideoAspect relayout took \(ms)ms (size=\(Int(size.width))x\(Int(size.height)))")
                }
            }

        // Stall/freeze watchdog. Covers the old audio-only/no-renderable-video
        // case (HEVC-in-TS reaches readyToPlay with presentationSize 0x0) AND,
        // unlike the previous one-shot +4s check, keeps watching so a mid-stream
        // wedge (a rejected LL reload, a stuck live edge) that arrives AFTER the
        // first frame still self-heals to the mpv engine. Self-invalidates on
        // channel swap (currentItem changes); stop() invalidates it on teardown.
        stallWatchdog?.cancel()
        let progressServer = mkvServer
        let watchdog = AVPStallWatchdog(
            player: avPlayer, item: playerItem, label: "tile \(channelName)",
            // TS remux tiles: closed segments are the progress signal. A
            // tile whose learned join offset (up to 18 s) is longer than
            // the playlist sits at .unknown while the playlist fills; the
            // watchdog's 12 s "at .unknown, stalled" verdict killed every
            // such start (ESPNU HD, device log 2026-10-07 16:55:01,
            // 16:56:39, 16:57:33: 6 segments served, isReadyForDisplay at
            // +9.2 s, then torn down at +12 s; the composite's picture of
            // that tile froze for 30 s per cycle). With segments still
            // closing the watchdog waits ("media stream advancing") up to
            // its 60 s cap.
            mediaBytes: progressServer.map { s in { s.mediaBytesStreamed } }
                ?? remuxer.map { mux in { [weak mux] in Int64(mux?.closedSegmentCount.get() ?? 0) } },
            onDead: { failOrFallback($0) })
        if let mux = remuxer {
            watchdog.audioOnlyExpected = { [weak mux] in
                (mux?.isAudioOnlyProgram ?? false) || (mux?.isHEVCInTS ?? false)
            }
        } else if isForceHLSDirect {
            // Direct HLS has no remuxer to call a program audio-only, so an
            // audio-only provider stream (SiriusXM, AAC in TS) reached
            // readyToPlay at 0x0 and was torn down at +4 s as undecodable
            // video (iPhone 2026-10-15 00:31:56). The TS remux path that
            // replaced it then hit five 503 "Channel is stopping" answers
            // while the HLS session drained. Accept audio-only here the
            // same way the TS path does; only a video track that never
            // renders keeps the fallback.
            let memoryKey = forceHLSKeep?.key ?? removingHLSOutputFormat(url).absoluteString
            let name = channelName
            watchdog.audioOnlyAccept = { hasVideo, hasAudio, playing in
                if AudioOnlyTuneIntent.shared.radioRequested { return "Radio Mode requested" }
                if DeclaredRadioChannels.shared.contains(memoryKey) { return "declared radio channel" }
                // A memory entry written by this path (the old "no video
                // track" accept) is not evidence either: drop it and let the
                // TS remuxer decide, which remembers under its own key.
                if AudioOnlyChannelMemory.isRemembered(memoryKey) {
                    AudioOnlyChannelMemory.forget(memoryKey, reason: "direct HLS entry is not evidence; TS remuxer decides")
                }
                // No video track is NOT evidence of radio on direct HLS:
                // HEVC carried in TS HLS segments is dropped by AVPlayer
                // (Apple TV 2026-11-02: a 4K HDR HEVC channel came up as
                // "audio-only program accepted (no video track)" with a
                // logo and sound). Fall back to the TS remuxer instead; it
                // reads the PMT and makes the audio-only call itself.
                if !hasVideo, hasAudio, playing {
                    debugLog("[FORCE-HLS] ready with audio but no video track channel=\(name); handing the tune to the TS remuxer")
                }
                return nil
            }
            watchdog.onAudioOnlyAccepted = { why in
                debugLog("[FORCE-HLS] audio-only program accepted (\(why)) channel=\(name)")
                if !progressStore.isAudioOnlyProgram { progressStore.isAudioOnlyProgram = true }
                if !audioOnlyProgram {
                    audioOnlyProgram = true
                    debugLog("[AVP-MV] tile \(name): audio-only program, showing the channel logo")
                }
                MultiviewStore.shared.registerVideoAspect(16.0 / 9.0, for: tileID)
                // Radio Mode tunes are audio by request, not evidence.
            }
        }
        #if os(iOS)
        // Started on the LAN for an AirPlay receiver: the local clock is
        // the receiver's, not a render the phone can judge.
        // A movie started for the receiver (headless start), the same.
        if airPlayDelivery.isServing || (vodAirPlay == .handOff && !vodMKVRemuxStart) {
            watchdog.setSuspended(true, item: nil)
        }
        #endif
        watchdog.start()
        stallWatchdog = watchdog
    }

    #if os(iOS)
    /// Seamless AirPlay flip (2026-09-27, device measurement 2026-09-25:
    /// the classic flip dropped the Apple TV to its home screen for 3 to
    /// 7 s and then waited ~10 s for the handover). While this tile serves
    /// a receiver, the flip keeps the AVPlayer, its LAN item, the delivery
    /// and the remuxer with its LAN listener, and only retargets the
    /// remuxer's ingest at the new channel. The tile view itself is not
    /// recreated on a flip (same tile id, `streamURL` changes in place), so
    /// nothing has to outlive it. Returns false when the classic flip must
    /// run instead (not serving, not a live TS remux, HLS source, ...).
    private func flipInPlaceForAirPlay(to newURL: URL, settle: Double, token: UUID,
                                       fallback: @escaping () -> Void) -> Bool {
        guard airPlayDelivery.canFlipInPlace, let mux = remuxer, player != nil,
              !isVOD, !isDVR, catchup == nil, directHLSFallbackURL == nil,
              !mux.inProcessDelivery else { return false }
        if case .hls = classifyStreamURL(newURL) { return false }
        let oldName = sessionRetainName ?? "?"
        let newName = channelName
        let key = newURL.absoluteString
        // A retained or warm ingest of the incoming channel would be a
        // second connection to it next to the retargeted one.
        for e in LiveChannelRetention.shared.entries where e.key == key || e.channelID == channelID {
            LiveChannelRetention.shared.drop(key: e.key)
        }
        LivePrewarm.shared.cancel(reason: "AirPlay flip in place opens its own ingest")
        // Retain / release bookkeeping follows the channel this remuxer
        // now reads. The outgoing channel is not retained: its remuxer is
        // the one being reused.
        sessionRetainKey = key
        sessionRetainChannelID = channelID
        sessionRetainName = newName
        liveSessionStartedAt = Date()
        ingestSilent = false
        inPlaceFlipAwaitingSource = true
        // The closures set at start() captured the old channel's name.
        mux.onError = { error in
            // The new channel cannot ride this remuxer (HEVC after H.264
            // segments, MPEG-2, MP2): re-tune it the classic way, which
            // builds a fresh remuxer and hands over like a new tune.
            if inPlaceFlipAwaitingSource, case .unsupportedCodec = error {
                debugLog("[AVP-AIRPLAY] flip in place: \(newName) cannot join this LAN playlist (\(error)); full re-tune")
                inPlaceFlipAwaitingSource = false
                stop(allowRetain: false)
                start()
                return
            }
            debugLog("[AVP-MV] tile remux failed (\(error)) channel=\(newName)")
            failOrFallback("\(error)")
        }
        mux.onVideoParameters = { [weak mux] w, h, fps, tenBit in
            applyDisplayCriteria(width: w, height: h, fps: fps, is10Bit: tenBit,
                                 declaredAtSPS: mux?.videoParamsDeclaredAtSPS == true)
        }
        mux.onFirstByte = { noteFirstByte() }
        mux.onNewSourceStarted = { seq, codec in
            inPlaceFlipAwaitingSource = false
            airPlayDelivery.newSourceStarted(seq: seq, audioCodec: codec)
        }
        setLANCard(on: mux)
        airPlayDelivery.beginInPlaceFlip(to: newName)
        mux.retarget(to: newURL, headers: headers, delay: settle) { result in
            guard token == teardownToken else { return }
            switch result {
            case .started(let generation, let firstSeq):
                airPlayDelivery.flipStarted(from: oldName, to: newName,
                                            generation: generation, firstSeq: firstSeq)
                armFirstByteDeadline()
            case .refused(let why):
                inPlaceFlipAwaitingSource = false
                airPlayDelivery.cancelInPlaceFlip(why)
                fallback()
            }
        }
        return true
    }
    #endif

    /// Kept Live under Developer Force HLS (2026-10-07: closing the player
    /// with X kept nothing). Retention holds a running TS remuxer and a
    /// re-tune adopts it, and a Kept Live channel already bypasses Force
    /// HLS onto the TS remuxer, so the kept channel is re-tuned headless
    /// through the TS remuxer and handed to retention once READY. The
    /// direct-HLS AVPlayer itself is torn down as before (its server
    /// session is ended with DELETE below).
    private func keepForceHLSChannelLive(_ keep: (key: String, channelID: String, name: String)) {
        guard LiveChannelRetention.isEnabled, !isVOD, !isDVR, catchup == nil,
              let url = URL(string: keep.key) else { return }
        // A Kept Live channel already takes the TS path; nothing to do.
        guard !KeptLiveChannels.shared.ids.contains(keep.channelID) else { return }
        let mins = UserDefaults.standard.integer(forKey: "liveRewindDepthMinutes")
        let rewindSeconds = Double(mins > 0 ? mins : 30) * 60
        let mux = TSHLSRemuxer(sourceURL: url, headers: headers, rewindWindowSeconds: rewindSeconds)
        let name = keep.name
        mux.onReady = { [mux] localURL in
            Task { @MainActor in
                // The user re-tuned this channel while the headless ingest
                // was opening: the new tile owns the channel now.
                if MultiviewStore.shared.tiles.contains(where: { $0.item.id == keep.channelID }) {
                    debugLog("[FORCE-HLS] kept live dropped: '\(name)' is playing again")
                    mux.onReady = nil
                    mux.onError = nil
                    mux.stop()
                    return
                }
                LiveChannelRetention.shared.retain(key: keep.key, channelID: keep.channelID,
                                                   channelName: name, remuxer: mux, localURL: localURL)
                debugLog("[FORCE-HLS] kept live via TS remuxer channel=\(name)")
            }
        }
        mux.onError = { [mux] error in
            Task { @MainActor in
                debugLog("[FORCE-HLS] kept live failed channel=\(name): \(error)")
                mux.onReady = nil
                mux.onError = nil
                mux.stop()
            }
        }
        debugLog("[FORCE-HLS] keeping live: re-tuning headless through the TS remuxer channel=\(name) url=\(url.absoluteString)")
        mux.start()
    }

    /// `keepForceHLS`: the tile is going away or flipping (not an internal
    /// retry), so a healthy Force HLS channel may be Kept Live.
    /// `releaseDisplay`: only the tile going away hands the panel back to
    /// its default mode. Every internal retry (reconnect ladder, 503 waits,
    /// fallbacks, failover) keeps the display criteria, so a reconnect does
    /// not cost two HDMI re-handshakes (device 2026-11-04: cleared at
    /// 10:37:39, re-applied 10:38:25, cleared again 10:39:05, all on one
    /// reconnecting tile while four others played).
    private func stop(allowRetain: Bool = true, keepForceHLS: Bool = false, releaseDisplay: Bool = false) {
        let stopT0 = CACurrentMediaTime()
        defer { MainActor.assumeIsolated { RadioStopTrace.log("tile stop total", since: stopT0) } }
        let firstFrameSeenAtStop = firstFrameSeen
        tileStopped = true
        audioOnlyProgram = false
        if progressStore.isAudioOnlyProgram { progressStore.isAudioOnlyProgram = false }
        if let keep = forceHLSKeep {
            forceHLSKeep = nil
            if keepForceHLS, allowRetain, firstFrameSeen, tileError == nil, player != nil {
                keepForceHLSChannelLive(keep)
            }
        }
        if let session = forceHLSSession {
            forceHLSSession = nil
            if let token = session.token {
                HLSSessionResolver.endSession(session, token: token, headers: headers)
            } else {
                debugLog("[FORCE-HLS] stop: no session token captured, server will ghost-reap this client")
            }
        }
        #if os(iOS)
        inPlaceFlipAwaitingSource = false
        #endif
        // No stall overlay survives a pipeline teardown.
        ingestSilent = false
        stallEvalToken = UUID()
        // Disarm the deadline with the pipeline, but KEEP the tried set:
        // an internal retry (503 ladder, fresh pipeline) is the same tune
        // on the same channel, and re-walking streams we already proved
        // silent would loop (s7_86.txt:353-395). Only a channel flip or
        // the tile going away clears the walk.
        firstByteDeadlineToken = UUID()
        firstByteSeen = false
        // Next tune gets its own fast start and its own deferred
        // display-mode switch.
        firstFrameSeen = false
        pendingDisplayCriteria = nil
        // A channel whose stream failed and has not played since is
        // released, never handed to Keep Recent Channels Live.
        let streamFailed = failedChannelID != nil
            && failedChannelID == (sessionRetainChannelID ?? channelID)
        if streamFailed, allowRetain, LiveChannelRetention.isEnabled,
           liveRewindArmed || directHLSRetainable {
            debugLog("[AVP-RETAIN] not kept \(sessionRetainName ?? channelName): stream failed")
        }
        if directHLSWindowArmed {
            directHLSWindowArmed = false
            if !liveRewindArmed { LiveRewindEngine.shared.endExternalWindow(owner: tileID) }
        }
        if liveRewindArmed {
            LiveRewindEngine.shared.endExternalWindow(owner: tileID)
            // Channel retention: hand a HEALTHY rewind session to the
            // manager instead of stopping it, so flipping back resumes
            // the full window. Errored tiles stop as before.
            if allowRetain, LiveChannelRetention.isEnabled, tileError == nil, !streamFailed,
               let mux = remuxer, let url = readyLocalURL,
               let key = sessionRetainKey, let chID = sessionRetainChannelID {
                let retainT0 = CACurrentMediaTime()
                LiveChannelRetention.shared.retain(
                    key: key, channelID: chID,
                    channelName: sessionRetainName ?? channelName,
                    remuxer: mux, localURL: url)
                MainActor.assumeIsolated { RadioStopTrace.log("AVP-RETAIN retain", since: retainT0) }
                remuxer = nil
            }
            sessionRetainKey = nil
            sessionRetainChannelID = nil
        }
        // Kept Live on the direct-HLS engine: only when the tile goes away
        // or flips (keepForceHLS), never on an internal retry, which wants
        // a fresh player. The AVPlayer keeps playing muted in retention.
        var retainedPlayer: AVPlayer?
        if directHLSRetainable {
            directHLSRetainable = false
            if keepForceHLS, allowRetain, LiveChannelRetention.isEnabled, tileError == nil,
               !streamFailed, firstFrameSeenAtStop, remuxer == nil, mkvServer == nil,
               !isVOD, !isDVR, catchup == nil,
               let p = player, p.currentItem?.status == .readyToPlay,
               sessionRetainKey != nil, sessionRetainChannelID != nil {
                retainedPlayer = p
            }
        }
        driver?.teardown()
        driver = nil
        if let p = retainedPlayer, let key = sessionRetainKey, let chID = sessionRetainChannelID {
            LiveChannelRetention.shared.retainDirectHLS(
                key: key, channelID: chID,
                channelName: sessionRetainName ?? channelName, player: p)
            sessionRetainKey = nil
            sessionRetainChannelID = nil
        } else {
            player?.pause()
        }
        let releasedPlayer = player
        let releaseT0 = CACurrentMediaTime()
        player = nil
        MainActor.assumeIsolated { RadioStopTrace.log("tile player release", since: releaseT0) }
        // Radio Mode Stop: hold the paused player past the SwiftUI update
        // that discards this view, then drop the last reference off the
        // main thread so a teardown inside the AVPlayer deinit (IPC to the
        // media server) cannot block the update. The line says how long the
        // final release took (0 ms when something else still held it).
        if retainedPlayer == nil, let p = releasedPlayer,
           MainActor.assumeIsolated({ RadioStopTrace.isOn }) {
            let box = DeferredObjectRelease(p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                DispatchQueue.global(qos: .utility).async {
                    let t0 = CACurrentMediaTime()
                    box.object = nil
                    debugLog("[RADIO-STOP] player final release (off main) \(Int((CACurrentMediaTime() - t0) * 1000))ms")
                }
            }
        }
        #if os(iOS)
        MultiviewCompositeTaps.shared.unregister(tileID: tileID)
        // Only the route owner releases AirPlay state (device log
        // 2026-10-07 11:32:35): during an AirPlay composite that is the
        // composite tile; a real tile's retry must leave the session alone.
        if MultiviewCompositeTaps.ownsAirPlay(tileID: tileID) || airPlayDelivery.isEngaged {
            airPlayDelivery.reset()
        }
        vodAirPlayHandover?.detach()
        vodAirPlayHandover = nil
        mkvAirPlayGate?.detach()
        mkvAirPlayGate = nil
        AirPlayMonitor.shared.detach(ifAttached: releasedPlayer)
        #endif
        if remuxer != nil, !isVOD, !isDVR, catchup == nil, let releasedKey = sessionRetainKey {
            // This upstream is now in the provider's asynchronous
            // teardown; a re-open of it inside the next few seconds is
            // the 503 case the flip path settles for. sessionRetainKey,
            // NEVER the struct's streamURL: a channel-flip onChange has
            // already advanced streamURL to the INCOMING channel (same
            // trap the retain snapshot documents above), so using it here
            // would mark the channel we are about to open as released.
            LiveUpstreamReleases.note(releasedKey)
        }
        remuxer?.stop()
        remuxer = nil
        mkvServer?.stop()
        mkvServer = nil
        statusText = nil
        tileError = nil
        readyLocalURL = nil
        sizeObservation = nil
        stallWatchdog?.cancel()
        stallWatchdog = nil
        subtitleStore.reset()
        progressStore.externalSubtitleControl = false
        MultiviewStore.shared.unregisterVideoAspect(for: tileID)
        #if os(tvOS)
        if let dm = appliedDisplayManager {
            if releaseDisplay {
                appliedDisplayManager = nil
                DispatchQueue.main.async { DisplayCriteriaCoordinator.scheduleClear(dm) }
            } else {
                debugLog("[AVP-DISPLAY] display criteria kept across tile retry "
                    + "(\(DisplayCriteriaCoordinator.lastAppliedSignature ?? "none")) channel=\(channelName)")
            }
        }
        #endif
    }

    /// tvOS display-mode match for the AVPlayer tile. A bare
    /// AVPlayerLayer never triggers Match Content on its own (that is an
    /// AVPlayerViewController behavior), so the panel would stay at the
    /// home-screen 4K SDR 60 no matter what plays - the 2026-08-25 field
    /// report for the fMP4 arm's first run (HDR did not engage, TV stayed
    /// at 60Hz). Mirrors MPVPlayerView.applyMetalHDRDisplayCriteria: a
    /// distinctive-shape CMVideoFormatDescription, BT.2020/PQ extensions
    /// when the mux is 10-bit, at the measured refresh rate. The system
    /// converts HLG under an HDR10 HDMI mode, same as the mpv Metal path.
    /// `force` skips the defer check: it is the deferred apply itself,
    /// running from the first-frame callback, and must not re-defer on a
    /// stale read of `firstFrameSeen`.
    /// `declaredAtSPS`: the remuxer read the rate from the H.264 SPS VUI
    /// (8-bit SDR, nothing left for the first frame to reveal), so the
    /// switch is requested right away and the HDMI blank overlaps the
    /// join buffering instead of following it (atv_hz.log 2026-10-04:
    /// SPS at 02:03:05.408, first frame 02:03:13.778, criteria only at
    /// 02:03:14.482, panel at 50 Hz 3 s later). HDR, measured rates and
    /// anything from the fMP4/MKV arms still defer to the first frame.
    private func applyDisplayCriteria(width: Int, height: Int, fps: Double,
                                      is10Bit: Bool, force: Bool = false,
                                      declaredAtSPS: Bool = false) {
        #if os(tvOS)
        guard !tileStopped else {
            debugLog("[AVP-DISPLAY] criteria apply skipped: tile already stopped")
            return
        }
        guard fps > 10, fps < 130 else { return }
        // The HDMI mode change is SERIALIZED INTO THE TUNE (review
        // 2026-09-11 section 1 proposal 6). session.txt:3375-3380: the
        // criteria were set at 15:00:31.839, the panel answered 3 s
        // later, and the remuxer produced nothing for 3.99 s across the
        // switch - on a request for 59.94 Hz SDR while the panel was
        // ALREADY at 60. Two changes: skip a no-op switch outright, and
        // otherwise defer the real one until the first frame is playing
        // (HDR and 50 Hz still engage, just a beat later).
        let signature = String(format: "%dx%d|%@|%.2f", width, height,
                               is10Bit ? "PQ" : "SDR", fps)
        if DisplayCriteriaCoordinator.lastAppliedSignature == signature {
            debugLog("[AVP-DISPLAY] display criteria unchanged (\(signature)); no mode switch")
            return
        }
        let early = !force && !firstFrameSeen && declaredAtSPS && !is10Bit
        if early {
            // Any criteria parked by an earlier report are superseded; a
            // later different report before the first frame defers and
            // applies once, an equal one hits the unchanged skip above.
            pendingDisplayCriteria = nil
        } else if !force, !firstFrameSeen {
            pendingDisplayCriteria = (width, height, fps, is10Bit)
            debugLog("[AVP-DISPLAY] display criteria deferred until first frame (\(signature))")
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
        let window: UIWindow? = activeScene?.keyWindow
        guard let window else {
            debugLog("[AVP-DISPLAY] display criteria skipped: no window available "
                + "(scenes=\(scenes.count) states=\(scenes.map { "\($0.activationState.rawValue)" }))")
            return
        }
        debugLog("[AVP-DISPLAY] window for criteria: \(Unmanaged.passUnretained(window).toOpaque()) "
            + "isKeyWindow=\(window.isKeyWindow) sceneWindows=\(activeScene?.windows.count ?? 0) "
            + "scenes=\(scenes.count) firstFrameSeen=\(firstFrameSeen) force=\(force)")
        // Nothing applied yet this session and the panel already runs at
        // the requested SDR rate: the switch would be a no-op that costs
        // seconds of ingest (row 8 of the review's table).
        if DisplayCriteriaCoordinator.lastAppliedSignature == nil, !is10Bit,
           Int(fps.rounded()) == window.screen.maximumFramesPerSecond {
            debugLog("[AVP-DISPLAY] panel already at \(window.screen.maximumFramesPerSecond)Hz SDR; "
                + "skipping no-op mode switch (\(signature))")
            return
        }
        var extensions: [CFString: Any]?
        if is10Bit {
            extensions = [
                kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_2020,
                kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ,
                kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_2020,
            ]
        }
        var formatDesc: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: is10Bit ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            width: width > 0 ? Int32(width) : 1920,
            height: height > 0 ? Int32(height) : 1080,
            extensions: extensions as CFDictionary?,
            formatDescriptionOut: &formatDesc)
        guard status == noErr, let formatDesc else {
            debugLog("[AVP-DISPLAY] CMVideoFormatDescriptionCreate failed: \(status)")
            return
        }
        let dm = window.avDisplayManager
        appliedDisplayManager = dm
        DisplayCriteriaCoordinator.apply(
            AVDisplayCriteria(refreshRate: Float(fps), formatDescription: formatDesc), to: dm,
            signature: signature)
        if early {
            debugLog("[AVP-DISPLAY] display criteria applied early at SPS (\(signature))")
        }
        debugLog("[AVP-DISPLAY] display criteria set: \(width)x\(height) " +
                 "\(is10Bit ? "bt.2020/PQ" : "SDR") @ \(String(format: "%.2f", fps))Hz " +
                 "(matchingEnabled=\(dm.isDisplayCriteriaMatchingEnabled))")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak window] in
            guard let screen = window?.screen else { return }
            debugLog("[AVP-DISPLAY] panel reports \(screen.maximumFramesPerSecond)Hz 3s after criteria request")
        }
        #endif
    }
}

/// Holds one reference so its final release can happen on another queue.
final class DeferredObjectRelease: @unchecked Sendable {
    var object: AnyObject?
    init(_ object: AnyObject) { self.object = object }
}

/// Bare AVPlayerLayer host: video only, no system chrome, sized by
/// SwiftUI like any other tile content.
struct AVPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// Sizing mode for the video inside the layer. Defaults to the
    /// previous hardcoded letterbox so existing call sites (multiview
    /// tiles) are unaffected; the unified player chrome drives it from
    /// the shared aspect setting.
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    /// Non-nil arms Picture in Picture on THIS layer (solo/fullscreen
    /// hosts only; grid tiles pass nil). PiP under the AVPlayer engine
    /// is a plain AVPlayerLayer controller - the mpv path's sample-
    /// buffer PiP never applied here, which is why swipe-home produced
    /// no PiP window at all on the remux engine (field 2026-08-29).
    /// Auto-start from inline only, matching the mpv policy; the
    /// delegate mirrors active state into the store so the tile's
    /// background handler knows iOS is driving the window.
    var pipStore: PlayerProgressStore? = nil

    final class HostView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        /// Diagnostic: when the video plane ACTUALLY has a frame to
        /// show, vs the item clock/audio (audio-before-video hunts).
        var readyObservation: NSKeyValueObservation?
        var attachedAt = Date()
    }

    final class PiPCoordinator: NSObject, AVPictureInPictureControllerDelegate {
        var controller: AVPictureInPictureController?
        weak var store: PlayerProgressStore?
        /// AirPlay (plan section 7): auto-start from inline is disarmed
        /// while a receiver is served from this tile, re-armed after.
        var airPlaySubscription: AnyCancellable?
        /// Radio Mode: the controller is released while it is on and
        /// rebuilt on this layer when it ends (no video surface at all).
        var radioSubscription: AnyCancellable?
        weak var layer: AVPlayerLayer?

        #if os(iOS)
        /// Build the controller on `layer` (auto-start from inline unless
        /// an AirPlay receiver is served from this tile).
        @MainActor func arm() {
            let t0 = CACurrentMediaTime()
            defer { if controller != nil { RadioStopTrace.log("PiP arm", since: t0) } }
            guard controller == nil, let layer,
                  AVPictureInPictureController.isPictureInPictureSupported(),
                  let pip = AVPictureInPictureController(playerLayer: layer) else { return }
            pip.delegate = self
            let external = AirPlayTileDelivery.isServingReceiver
            pip.canStartPictureInPictureAutomaticallyFromInline = !external
            controller = pip
            ForegroundPiPBridge.shared.register(pip)
            debugLog("[AVP-PIP] controller armed (auto-start from inline: \(external ? "disarmed, AirPlay external" : "on"))")
            airPlaySubscription = AirPlayTileDelivery.serving
                .dropFirst()
                .removeDuplicates()
                .sink { [weak pip] serving in
                    guard let pip,
                          pip.canStartPictureInPictureAutomaticallyFromInline == serving else { return }
                    pip.canStartPictureInPictureAutomaticallyFromInline = !serving
                    debugLog(serving ? "[AVP-PIP] auto-start from inline disarmed (AirPlay external)"
                                     : "[AVP-PIP] auto-start from inline re-armed")
                }
        }

        /// Stop any PiP window and drop the controller.
        @MainActor func release(reason: String) {
            guard let existing = controller else { return }
            let t0 = CACurrentMediaTime()
            defer { RadioStopTrace.log("PiP release", since: t0) }
            if existing.isPictureInPictureActive { existing.stopPictureInPicture() }
            existing.canStartPictureInPictureAutomaticallyFromInline = false
            existing.delegate = nil
            controller = nil
            airPlaySubscription = nil
            store?.isPiPActive = false
            ForegroundPiPBridge.shared.unregister(existing)
            debugLog("[AVP-PIP] controller released (\(reason))")
        }
        #endif

        func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
            // Synchronous, and iOS fires it BEFORE didEnterBackground -
            // the tile's background quiesce reads this flag to stand
            // down while PiP owns playback (mpv-path parity).
            store?.isPiPActive = true
            debugLog("[AVP-PIP] will start")
        }

        func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
            debugLog("[AVP-PIP] did start")
            #if os(iOS)
            let pipID = ObjectIdentifier(controller)
            MainActor.assumeIsolated { ForegroundPiPBridge.shared.handleDidStart(pipID) }
            #endif
        }

        func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
            store?.isPiPActive = false
            debugLog("[AVP-PIP] did stop")
            #if os(iOS)
            let pipID = ObjectIdentifier(controller)
            MainActor.assumeIsolated {
                ForegroundPiPBridge.shared.handleDidStop(pipID)
                // The scene restore after PiP can relayout the tab bar.
                TabBarCollapseState.shared.reassertPlayerHideAcrossTransition(reason: "pip stop")
            }
            #endif
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController,
                                        failedToStartPictureInPictureWithError error: Error) {
            store?.isPiPActive = false
            debugLog("[AVP-PIP] failed to start: \(error.localizedDescription)")
            #if os(iOS)
            let pipID = ObjectIdentifier(controller)
            MainActor.assumeIsolated { ForegroundPiPBridge.shared.handleFailedToStart(pipID) }
            #endif
        }

        func pictureInPictureController(_ controller: AVPictureInPictureController,
                                        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                        completionHandler: @escaping (Bool) -> Void) {
            // The hosting SwiftUI screen stays mounted through PiP, so
            // there is nothing to rebuild - just confirm. A swipe-started
            // PiP ran with the player minimized: expand it first so the
            // window animates back into a fullscreen layer.
            #if os(iOS)
            let pipID = ObjectIdentifier(controller)
            MainActor.assumeIsolated { _ = ForegroundPiPBridge.shared.handleRestore(pipID) }
            #endif
            completionHandler(true)
        }
    }

    func makeCoordinator() -> PiPCoordinator { PiPCoordinator() }

    /// Timing only (Radio Mode Stop hunt, iPad 2026-10-14).
    static func dismantleUIView(_ view: HostView, coordinator: PiPCoordinator) {
        let t0 = CACurrentMediaTime()
        view.readyObservation = nil
        MainActor.assumeIsolated { RadioStopTrace.log("layer host dismantle", since: t0) }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.playerLayer.player = radioHoldsSurface ? nil : player
        AVPlayerDisplayLayerRegistry.register(view.playerLayer, for: player)
        view.playerLayer.videoGravity = videoGravity
        view.attachedAt = Date()
        view.readyObservation = view.playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            let ms = Int(Date().timeIntervalSince(view.attachedAt) * 1000)
            debugLog("[AVP-LAYER] isReadyForDisplay=\(layer.isReadyForDisplay) at +\(ms)ms from layer attach")
        }
        syncPiP(view, context.coordinator)
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {
        let t0 = CACurrentMediaTime()
        defer { MainActor.assumeIsolated { RadioStopTrace.log("layer host update", since: t0) } }
        if radioHoldsSurface {
            // Radio Mode: no video surface; Switch to Video Mode reattaches.
            AVPlayerDisplayLayerRegistry.register(view.playerLayer, for: player)
            if view.playerLayer.player != nil { view.playerLayer.player = nil }
        } else if view.playerLayer.player !== player {
            view.playerLayer.player = player
            AVPlayerDisplayLayerRegistry.register(view.playerLayer, for: player)
        }
        if view.playerLayer.videoGravity != videoGravity {
            view.playerLayer.videoGravity = videoGravity
            debugLog("[VIDEO-SCALE] applied layer=avplayerlayer gravity=\(videoGravity.rawValue)")
        }
        syncPiP(view, context.coordinator)
    }

    /// Arm or disarm the PiP controller to match [pipStore]. The
    /// controller binds to the LAYER, so player swaps on the same host
    /// view (retry, version switch) keep the same controller.
    /// True while Radio Mode owns this layer's player (the audio tile).
    private var radioHoldsSurface: Bool {
        #if os(iOS)
        let p = player
        return MainActor.assumeIsolated { RadioModeSession.shared.ownsPlayer(p) }
        #else
        return false
        #endif
    }

    private func syncPiP(_ view: HostView, _ coordinator: PiPCoordinator) {
        #if os(iOS)
        if let store = pipStore {
            coordinator.store = store
            coordinator.layer = view.playerLayer
            MainActor.assumeIsolated {
                if coordinator.radioSubscription == nil {
                    // Radio Mode: release on entry, rebuild on exit.
                    coordinator.radioSubscription = RadioModeSession.shared.$isActive
                        .removeDuplicates()
                        .sink { [weak coordinator] radio in
                            guard let coordinator else { return }
                            if radio { coordinator.release(reason: "Radio Mode") }
                            // iPad 2026-10-13 23:09:22: the card Stop armed PiP
                            // (a synchronous AVKit build) on a tile that was
                            // being torn down. Radio Mode now ends after the
                            // session reset; arm only for a live session
                            // (Switch to Video Mode).
                            else if !MultiviewStore.shared.tiles.isEmpty { coordinator.arm() }
                        }
                }
                if RadioModeSession.shared.isActive || radioHoldsSurface {
                    coordinator.release(reason: "Radio Mode")
                } else {
                    coordinator.arm()
                }
            }
        } else if coordinator.controller != nil {
            // Tile count grew past solo: PiP is a fullscreen-only
            // affordance, mirror the mpv policy and drop it.
            MainActor.assumeIsolated {
                coordinator.release(reason: "no longer solo")
                coordinator.radioSubscription = nil
            }
        }
        #endif
    }
}


/// Last video cadence MEASURED by the TS/fMP4 remuxer, for readouts that
/// have no other source: remuxed fMP4 declares no nominal frame rate, so
/// `AVAssetTrack.nominalFrameRate` is 0 on that path and
/// `currentVideoFrameRate` only fills in once frames render.
@MainActor
final class RemuxMeasuredVideo: ObservableObject {
    static let shared = RemuxMeasuredVideo()
    /// 0 when nothing is known for the current stream.
    @Published private(set) var fps: Double = 0
    /// True once the rate came from the stream's OWN declaration (H.264
    /// SPS VUI timing). A declared rate is never replaced by a measured
    /// one (Logan 2026-09-11).
    @Published private(set) var isDeclared = false
    /// Interlaced per the SPS (frame_mbs_only_flag == 0).
    @Published private(set) var isInterlaced = false

    private init() {}

    func note(fps: Double, declared: Bool = false, interlaced: Bool? = nil) {
        if let interlaced, interlaced != isInterlaced { isInterlaced = interlaced }
        guard fps > 0 else { return }
        if isDeclared, !declared { return }
        if declared, !isDeclared { isDeclared = true }
        if abs(fps - self.fps) > 0.001 { self.fps = fps }
    }

    /// New source: forget the previous stream's cadence.
    func reset() {
        if fps != 0 { fps = 0 }
        if isDeclared { isDeclared = false }
        if isInterlaced { isInterlaced = false }
    }
}

/// Standard broadcast frame rates every readout snaps to.
enum VideoRateStandards {
    static let all: [Double] = [23.976, 24, 25, 29.97, 30, 50, 59.94, 60]

    /// Snap to the nearest standard when within `tolerance` (default 1%),
    /// otherwise return the input untouched. Measured cadences drift; a
    /// declared one does not, but snapping a declared 29.97 that arrives
    /// as 29.969999 is harmless.
    static func snap(_ fps: Double, tolerance: Double = 0.01) -> Double {
        guard fps > 0, let nearest = all.min(by: { abs($0 - fps) < abs($1 - fps) }) else { return fps }
        return abs(nearest - fps) / nearest <= tolerance ? nearest : fps
    }
}

/// H.264 SPS reader for the bits the readouts need: the VUI timing info
/// (the stream's OWN declared cadence) and `frame_mbs_only_flag` (0 for
/// an interlaced source). Reading the declared rate is the only way to
/// be right on a feed whose PTS deltas are perturbed by genpts /
/// nobuffer / discontinuity handling (Logan 2026-09-11: a 59.94 feed
/// measured as 32).
enum H264SPSTiming {
    struct Info {
        /// FRAME rate. For H.264 the VUI clock ticks twice per frame, so
        /// this is time_scale / (2 * num_units_in_tick). A 1080i59.94
        /// ATSC feed carries time_scale 60000 / num_units_in_tick 1001,
        /// i.e. 29.97 FRAMES per second (59.94 fields), and its
        /// frame_mbs_only_flag is 0, so the readouts say 1080i 29.97.
        var fps: Double
        var isInterlaced: Bool
    }

    /// Coded picture size (frame cropping applied, 4:2:0 assumed for the
    /// crop units) and the timing when the SPS carries it.
    struct Picture {
        var width: Int
        var height: Int
        var fps: Double?
        var isInterlaced: Bool
    }

    /// `nal` is one SPS NAL unit WITHOUT its start code, first byte the
    /// NAL header. Returns nil when the SPS carries no timing info or
    /// cannot be parsed.
    static func parse(_ nal: [UInt8]) -> Info? {
        guard let p = picture(nal), let fps = p.fps else { return nil }
        return Info(fps: fps, isInterlaced: p.isInterlaced)
    }

    /// The SPS's picture size and (optional) timing; nil when it cannot
    /// be parsed.
    static func picture(_ nal: [UInt8]) -> Picture? {
        guard nal.count > 4, (nal[0] & 0x1F) == 7 else { return nil }
        // Strip emulation prevention bytes.
        var rbsp: [UInt8] = []
        rbsp.reserveCapacity(nal.count)
        var zeros = 0
        for b in nal.dropFirst() {
            if zeros == 2, b == 0x03 { zeros = 0; continue }
            rbsp.append(b)
            zeros = b == 0 ? zeros + 1 : 0
        }
        var r = Reader(rbsp)
        do {
            let profile = try r.bits(8)
            _ = try r.bits(8)            // constraint flags + reserved
            _ = try r.bits(8)            // level_idc
            _ = try r.ue()               // seq_parameter_set_id
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
                let chroma = try r.ue()
                if chroma == 3 { _ = try r.bit() }  // separate_colour_plane_flag
                _ = try r.ue()           // bit_depth_luma_minus8
                _ = try r.ue()           // bit_depth_chroma_minus8
                _ = try r.bit()          // qpprime_y_zero_transform_bypass_flag
                if try r.bit() == 1 {    // seq_scaling_matrix_present_flag
                    let count = chroma != 3 ? 8 : 12
                    for i in 0..<count where try r.bit() == 1 {
                        try skipScalingList(&r, size: i < 6 ? 16 : 64)
                    }
                }
            }
            _ = try r.ue()               // log2_max_frame_num_minus4
            let pocType = try r.ue()
            if pocType == 0 {
                _ = try r.ue()           // log2_max_pic_order_cnt_lsb_minus4
            } else if pocType == 1 {
                _ = try r.bit()          // delta_pic_order_always_zero_flag
                _ = try r.se()           // offset_for_non_ref_pic
                _ = try r.se()           // offset_for_top_to_bottom_field
                let cycle = try r.ue()
                for _ in 0..<cycle { _ = try r.se() }
            }
            _ = try r.ue()               // max_num_ref_frames
            _ = try r.bit()              // gaps_in_frame_num_value_allowed_flag
            let widthMbs = try r.ue() + 1    // pic_width_in_mbs_minus1
            let heightUnits = try r.ue() + 1 // pic_height_in_map_units_minus1
            let frameMbsOnly = try r.bit()
            if frameMbsOnly == 0 { _ = try r.bit() }   // mb_adaptive_frame_field_flag
            _ = try r.bit()              // direct_8x8_inference_flag
            var width = widthMbs * 16
            var height = heightUnits * 16 * (frameMbsOnly == 0 ? 2 : 1)
            if try r.bit() == 1 {        // frame_cropping_flag
                let l = try r.ue(), rt = try r.ue(), t = try r.ue(), b = try r.ue()
                width -= 2 * (l + rt)
                height -= 2 * (frameMbsOnly == 0 ? 2 : 1) * (t + b)
            }
            let interlaced = frameMbsOnly == 0
            let noTiming = Picture(width: width, height: height, fps: nil, isInterlaced: interlaced)
            guard try r.bit() == 1 else { return noTiming }  // vui_parameters_present_flag
            if try r.bit() == 1 {        // aspect_ratio_info_present_flag
                let idc = try r.bits(8)
                if idc == 255 { _ = try r.bits(16); _ = try r.bits(16) }
            }
            if try r.bit() == 1 { _ = try r.bit() }     // overscan
            if try r.bit() == 1 {        // video_signal_type_present_flag
                _ = try r.bits(3)        // video_format
                _ = try r.bit()          // video_full_range_flag
                if try r.bit() == 1 { _ = try r.bits(24) }  // colour description
            }
            if try r.bit() == 1 { _ = try r.ue(); _ = try r.ue() }  // chroma_loc
            guard try r.bit() == 1 else { return noTiming }  // timing_info_present_flag
            let numUnitsInTick = try r.bits(32)
            let timeScale = try r.bits(32)
            guard numUnitsInTick > 0, timeScale > 0 else { return noTiming }
            let fps = Double(timeScale) / (2.0 * Double(numUnitsInTick))
            guard fps >= 1, fps <= 480 else { return noTiming }
            return Picture(width: width, height: height, fps: VideoRateStandards.snap(fps), isInterlaced: interlaced)
        } catch {
            return nil
        }
    }

    private static func skipScalingList(_ r: inout Reader, size: Int) throws {
        var last = 8, next = 8
        for _ in 0..<size {
            if next != 0 {
                let delta = try r.se()
                next = (last + delta + 256) % 256
            }
            last = next == 0 ? last : next
        }
    }

    struct Reader {
        private let bytes: [UInt8]
        private var pos = 0
        enum Err: Error { case eof }
        init(_ b: [UInt8]) { bytes = b }

        mutating func bit() throws -> Int {
            let byte = pos >> 3
            guard byte < bytes.count else { throw Err.eof }
            let v = (Int(bytes[byte]) >> (7 - (pos & 7))) & 1
            pos += 1
            return v
        }
        mutating func bits(_ n: Int) throws -> UInt32 {
            var v: UInt32 = 0
            for _ in 0..<n { v = (v << 1) | UInt32(try bit()) }
            return v
        }
        mutating func ue() throws -> Int {
            var zeros = 0
            while try bit() == 0 { zeros += 1; if zeros > 31 { throw Err.eof } }
            if zeros == 0 { return 0 }
            let rest = Int(try bits(zeros))
            return (1 << zeros) - 1 + rest
        }
        mutating func se() throws -> Int {
            let k = try ue()
            return k % 2 == 0 ? -(k / 2) : (k + 1) / 2
        }
    }
}



// MARK: - Audio-only card picture (AirPlay LAN video)

/// The tile's audio-only card (GH #90) drawn at 1280x720 for the AirPlay
/// LAN copy of an audio-only program: same gradient, logo (music note
/// fallback), channel name and "Audio Only" as `audioOnlyPresentation` in
/// a full-screen tile (logo 40 percent of the height), scaled for 720 px.
enum AudioOnlyCardRenderer {
    @MainActor
    static func render(channelName: String, logoURL: URL?) async -> CGImage? {
        var logo: UIImage?
        if let logoURL {
            let key = logoURL.absoluteString
            if let cached = LogoCache.shared.image(for: key) {
                logo = cached
            } else if let data = try? await LogoFetcher.fetch(logoURL) {
                let decoded: UIImage? = await Task.detached(priority: .utility) {
                    AerioImageDecoding.decode(data)
                }.value
                if let decoded { LogoCache.shared.store(decoded, for: key) }
                logo = decoded
            }
        }
        let size = CGSize(width: TSCardFrameEncoder.width, height: TSCardFrameEncoder.height)
        let renderer = ImageRenderer(content: Card(channelName: channelName, logo: logo, size: size))
        renderer.scale = 1
        renderer.proposedSize = ProposedViewSize(size)
        return renderer.cgImage
    }

    private struct Card: View {
        /// Re-renders on a live theme change (sync apply, profile switch); the Color tokens read ThemeManager.shared directly.
        @ObservedObject private var themeLive = ThemeManager.shared
        let channelName: String
        let logo: UIImage?
        let size: CGSize

        var body: some View {
            let side = size.height * 0.40
            // The in-app card's headline / subheadline at a ~390 pt tall
            // full-screen tile, scaled to 720 px.
            let scale = size.height / 390
            ZStack {
                LinearGradient(colors: [Color(hex: "1C2230"), Color(hex: "07080C")],
                               startPoint: .top, endPoint: .bottom)
                VStack(spacing: side * 0.14) {
                    if let logo {
                        Image(uiImage: logo)
                            .resizable()
                            .scaledToFit()
                            .frame(width: side, height: side)
                    } else {
                        ZStack {
                            Circle()
                                .fill(Color.accentPrimary.opacity(0.15))
                                .frame(width: side, height: side)
                            Image(systemName: "music.note")
                                .font(.system(size: side * 0.4, weight: .light))
                                .foregroundStyle(LinearGradient.accentGradient)
                        }
                    }
                    Text(channelName)
                        .font(.system(size: 17 * scale, weight: .semibold))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, 16 * scale)
                    Text("Audio Only")
                        .font(.system(size: 15 * scale))
                        .foregroundColor(.gray)
                }
            }
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
        }
    }
}

// MARK: - Audio-only segment dump (developer diagnostic, 2026-10-15)

/// Writes the audio-only segments and playlists the remuxer serves on the
/// loopback to Documents/AudioOnlyDump/<channel>/<timestamp>/ (seg_NNNNN.ts,
/// live_NNNNN.m3u8, notes.txt) so the bytes AVPlayer actually received can
/// be checked offline (Scripts/audio-only-ts-check/tscheck.py). Writes run
/// on a private utility queue; the <channel> folder is cleared on each new
/// tune; at most 200 segments and 600 playlists per tune.
final class AudioOnlySegmentDumper {
    static let defaultsKey = "developer.dumpAudioOnlySegments"
    static var enabled: Bool {
        #if os(iOS)
        return UserDefaults.standard.bool(forKey: defaultsKey)
        #else
        return false   // tvOS Documents is not a writable, pullable place
        #endif
    }

    let path: String
    private let dir: URL
    private let ioQueue = DispatchQueue(label: "aerio.audioOnlyDump", qos: .utility)
    private var dumpedSeqs = Set<Int>()
    private var playlistCount = 0
    private let segmentCap = 200
    private let playlistCap = 600

    init?(channel: String) {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let safe = String(channel.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(80))
        let channelDir = docs.appendingPathComponent("AudioOnlyDump", isDirectory: true)
            .appendingPathComponent(safe, isDirectory: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        dir = channelDir.appendingPathComponent(f.string(from: Date()), isDirectory: true)
        path = "Documents/AudioOnlyDump/\(safe)/\(dir.lastPathComponent)"
        let target = dir
        ioQueue.async {
            try? fm.removeItem(at: channelDir)
            try? fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
    }

    /// Caller: the remux queue. `data` is an immutable value copy.
    func segment(seq: Int, data: Data) {
        guard dumpedSeqs.count < segmentCap, dumpedSeqs.insert(seq).inserted else { return }
        let url = dir.appendingPathComponent(String(format: "seg_%05d.ts", seq))
        ioQueue.async { try? data.write(to: url) }
    }

    func playlist(_ text: String) {
        guard playlistCount < playlistCap else { return }
        let url = dir.appendingPathComponent(String(format: "live_%05d.m3u8", playlistCount))
        playlistCount += 1
        ioQueue.async { try? Data(text.utf8).write(to: url) }
    }

    func note(_ line: String) {
        let url = dir.appendingPathComponent("notes.txt")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let bytes = Data("[\(stamp)] \(line)\n".utf8)
        ioQueue.async {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(bytes); try? h.close()
            } else {
                try? bytes.write(to: url)
            }
        }
    }
}

// MARK: - Log-safe URL shape

extension AVPlayerMultiviewTile {
    /// "loopback", "lan", or "remote": never the host itself.
    nonisolated static func logHostClass(_ u: URL) -> String {
        let h = (u.host ?? "").lowercased()
        if h == "localhost" || h.hasPrefix("127.") || h == "::1" { return "loopback" }
        if h.hasSuffix(".local") || h.hasPrefix("10.") || h.hasPrefix("192.168.") || h.hasPrefix("169.254.") { return "lan" }
        if h.hasPrefix("172."), let second = Int(h.split(separator: ".").dropFirst().first ?? ""), (16...31).contains(second) { return "lan" }
        return "remote"
    }

    /// The leading non-identifier path segments (for example "proxy/ts"):
    /// never ids, tokens, or the query.
    nonisolated static func logPathKind(_ u: URL) -> String {
        let parts = u.pathComponents.filter { $0 != "/" }
        var kind: [String] = []
        for p in parts.prefix(2) {
            if p.count > 24 || p.contains(where: \.isNumber) { break }
            kind.append(p)
        }
        return kind.isEmpty ? "other" : kind.joined(separator: "/")
    }
}

/// Stream 429 (stream-429-spec.md): the marker added to a stream failure
/// reason, read by AVPlayerMultiviewTile's failure handler.
enum Stream429Marker {
    /// Logged with the classified reason, never the key.
    static func marker(_ refusal: Dispatcharr429) -> String {
        switch refusal {
        case .rateLimited(let why, let seconds):
            debugLog("[RATE] stream HTTP 429 reason=\(why.rawValue); server paused \(seconds)s, no reopen until then")
            return " | refusal=lockout | wait=\(seconds) | why=\(why.rawValue)"
        case .streamLimit(let count):
            debugLog("[LIMIT] stream HTTP 429 reason=streamLimit count=\(count.map(String.init) ?? "-"); not retried")
            return " | refusal=limit" + (count.map { " | count=\($0)" } ?? "")
        }
    }
}

/// Stream fetches outside the live ingest (resource-loader reads, probes,
/// the DVR playlist rewrite), 2026-11-10: the same key rules as every open.
enum StreamFetchAuth {
    /// The headers to send now (a replaced key swapped for its successor),
    /// or nil when the key is held as rejected (no request at all).
    static func headers(_ h: [String: String], url: URL?) -> [String: String]? {
        if case .send(let s) = StreamKeyGate.headersForOpen(h, url: url?.absoluteString) { return s }
        return nil
    }

    /// A 401 on a stream fetch: the broker decides once (probe, silent
    /// re-login, or the hold); later fetches re-read and never resend a dead key.
    static func note401(_ h: [String: String], url: URL?) {
        guard StreamKeyGate.apiKey(in: h) != nil else { return }
        Task { _ = await DispatcharrKeyBroker.after401(streamHeaders: h, url: url?.absoluteString) }
    }

    static let heldError = NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired,
                                   userInfo: [NSLocalizedDescriptionKey: "HTTP 401"])
}

