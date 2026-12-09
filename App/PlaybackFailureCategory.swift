//
//  PlaybackFailureCategory.swift
//  Aerio
//
//  What a viewer reads when playback fails. Every failure surface (the
//  AVPlayer tile card, Radio Mode, the legacy mpv cards, the catch-up
//  alerts) maps its internal reason through here, so no raw player error,
//  URL, hostname, IP address, or server message body reaches the screen.
//  The raw reason stays in the debug log at each call site.
//
//  The sentences are shared word for word with AerioTV Android. Pure logic
//  (Foundation only, no app singletons) so Scripts/cast-hls-proxy-tests
//  compiles it with swiftc and tests the mapping.
//

import Foundation

/// What was playing: live channels (and catch-up) say "this channel";
/// movies, episodes, and recordings say "this title".
enum PlaybackFailureContent: Sendable {
    case channel
    case title
}

enum PlaybackFailureCategory: Equatable, Sendable {
    case offline
    case unreachable
    case noData
    case accessDenied(status: Int)
    case notFound
    case serverError(status: Int)
    case noStreams
    case mpeg2
    case audioUnsupported(codec: String)
    case videoUnsupported(codec: String)
    case missingSeekIndex
    case compressedTracks
    case decodeFailed
    case drm
    case archiveUnavailable
    case catchupExpired
    case fileChanged
    case streamMismatch
    case playbackFrozen
    case neverStarted
    case generic
}

struct PlaybackFailureText: Equatable, Sendable {
    let title: String
    /// What is wrong, in one sentence.
    let message: String
    /// What to do about it, when there is something to do.
    let action: String?

    /// The body a card shows: the message, then the action.
    var fullMessage: String { action.map { "\(message) \($0)" } ?? message }
}

enum PlaybackFailure {

    // MARK: - Classification

    /// Classifies an internal failure reason (TSHLSRemuxer / tile reason
    /// strings, `"\(error)"` NSError descriptions, mpv error text).
    /// `isCatchup`: a 404 is the archive session expiring, not the channel
    /// going away. `receivedData`: a timeout after bytes arrived is the
    /// server going quiet, not an unreachable server.
    static func classify(_ reason: String, isCatchup: Bool = false,
                         receivedData: Bool = false) -> PlaybackFailureCategory {
        let r = reason.lowercased()
        if r.contains("archive unavailable") { return .archiveUnavailable }
        if r.contains("unsupported codec: mpeg-2") { return .mpeg2 }
        if r.contains("audio codec") { return .audioUnsupported(codec: codecName(reason, marker: "audio codec ")) }
        if r.contains("video codec") { return .videoUnsupported(codec: codecName(reason, marker: "video codec ")) }
        if r.contains("no cues") || r.contains("empty cues") { return .missingSeekIndex }
        if r.contains("contentencodings") { return .compressedTracks }
        if r.contains("file changed upstream") { return .fileChanged }
        if r.contains("no video samples") || r.contains("segment build failures") { return .streamMismatch }
        if r.contains("playback frozen") { return .playbackFrozen }
        // The server's own words: it already tried every stream.
        if r.contains("no available streams") || r.contains("resources unavailable") { return .noStreams }
        // NSError domain and code pairs in a described error.
        for (domain, code) in domainCodes(reason) {
            if let c = category(domain: domain, code: code, receivedData: receivedData) { return c }
        }
        if r.range(of: #"code=-4(?![0-9])"#, options: .regularExpression) != nil { return .decodeFailed }
        if let status = httpStatus(reason) {
            switch status {
            case 404, 410: return isCatchup ? .catchupExpired : .notFound
            case 401, 403: return .accessDenied(status: status)
            case 500...599: return .serverError(status: status)
            default: break
            }
        }
        if r.contains("appears to be offline") || r.contains("not connected to the internet")
            || r.contains("data connection is not currently allowed") {
            return .offline
        }
        if r.contains("hostname could not be found") || r.contains("could not connect to the server")
            || r.contains("secure connection") || r.contains("ssl error")
            || r.contains("dns lookup") || r.contains("connection refused") {
            return .unreachable
        }
        if r.contains("timed out") { return receivedData ? .noData : .unreachable }
        if r.contains("network connection was lost") || r.contains("stream failed")
            || r.contains("stream cancelled") || r.contains("persistent fetch error")
            || r.contains("range fetch") || r.contains("no bytes for")
            || r.contains("upstream closed") {
            return .noData
        }
        if r.contains("never became ready") || r.contains("no video size") { return .neverStarted }
        return .generic
    }

    /// Classifies a thrown error by its NSError domain and code, walking
    /// NSUnderlyingErrorKey, then by its description.
    static func classify(error: Error, isCatchup: Bool = false,
                         receivedData: Bool = false) -> PlaybackFailureCategory {
        var current: NSError? = error as NSError
        var depth = 0
        while let e = current, depth < 8 {
            if let c = category(domain: e.domain, code: e.code, receivedData: receivedData) { return c }
            current = e.userInfo[NSUnderlyingErrorKey] as? NSError
            depth += 1
        }
        return classify(String(describing: error), isCatchup: isCatchup, receivedData: receivedData)
    }

    /// Network (NSURLErrorDomain) and AVFoundation codes that name a
    /// category on their own; nil for everything else.
    static func category(domain: String, code: Int, receivedData: Bool = false) -> PlaybackFailureCategory? {
        switch domain {
        case "NSURLErrorDomain":
            switch code {
            case -1009, -1020: return .offline              // not connected, data not allowed
            case -1003, -1004, -1006: return .unreachable   // cannot find host, cannot connect, DNS
            case -1206 ... -1200: return .unreachable       // TLS / certificate failures
            case -1001: return receivedData ? .noData : .unreachable
            case -1005: return .noData                      // connection lost
            default: return nil
            }
        case "AVFoundationErrorDomain":
            switch code {
            case -11831, -11835: return .drm                // content protected, not authorized
            case -11821, -11833, -11839: return .decodeFailed
            default: return nil
            }
        default:
            return nil
        }
    }

    // MARK: - Copy

    static func text(for category: PlaybackFailureCategory, content: PlaybackFailureContent,
                     retryNowAvailable: Bool = false) -> PlaybackFailureText {
        let noun = content == .channel ? "channel" : "title"
        let unavailableTitle = content == .channel ? "Channel Unavailable" : "Unable to Play"
        switch category {
        case .offline:
            return PlaybackFailureText(title: "Connection Problem",
                                       message: "This device is offline.",
                                       action: "Check your network connection.")
        case .unreachable:
            return PlaybackFailureText(title: "Connection Problem",
                                       message: "AerioTV can't reach your server right now.",
                                       action: "Check that the server is online.")
        case .noData:
            return PlaybackFailureText(title: "Connection Problem",
                                       message: "The server isn't sending any video for this \(noun).",
                                       action: nil)
        case .accessDenied(let status):
            return PlaybackFailureText(title: unavailableTitle,
                                       message: "The server refused access to this \(noun). (Error \(status))",
                                       action: "Check the playlist in Edit Playlist.")
        case .notFound:
            if content == .channel {
                return PlaybackFailureText(title: "Channel Unavailable",
                                           message: "The server no longer offers this stream. (Error 404) Event channels disappear when their coverage ends; the channel list is refreshing now, so check the guide again in a moment.",
                                           action: nil)
            }
            return PlaybackFailureText(title: "Unable to Play",
                                       message: "The server no longer offers this title. (Error 404)",
                                       action: nil)
        case .serverError(let status):
            let busy = status == 502 || status == 503 || status == 504
            return PlaybackFailureText(title: busy ? "Server Busy" : unavailableTitle,
                                       message: "The server couldn't start this \(noun). (Error \(status))",
                                       action: "Try again in a moment.")
        case .noStreams:
            return PlaybackFailureText(title: unavailableTitle,
                                       message: "This \(noun) has no working streams on the server right now.",
                                       action: nil)
        case .mpeg2:
            // OTA/ATSC broadcast channels: Apple silicon has no MPEG-2
            // decoder; name the real constraint.
            return PlaybackFailureText(title: "Channel Not Supported",
                                       message: "This channel broadcasts MPEG-2 video (over-the-air TV), "
                                           + "which this device can't decode natively. See the "
                                           + "OTA / HDHomeRun section of the AerioTV GitHub README "
                                           + "for a Dispatcharr Stream Profile that fixes this.",
                                       action: nil)
        case .audioUnsupported(let codec):
            return PlaybackFailureText(title: "Audio Not Supported",
                                       message: "This copy's audio format (\(codec)) can't be decoded by this device's native player. Try another version if one is available.",
                                       action: nil)
        case .videoUnsupported(let codec):
            return PlaybackFailureText(title: "Video Not Supported",
                                       message: "This copy's video format (\(codec)) can't be decoded by this device's native player. Try another version if one is available.",
                                       action: nil)
        case .missingSeekIndex:
            return PlaybackFailureText(title: "File Can't Be Streamed",
                                       message: "This copy is missing its seek index, so it can't be streamed. Try another version if one is available.",
                                       action: nil)
        case .compressedTracks:
            return PlaybackFailureText(title: "File Can't Be Streamed",
                                       message: "This copy uses compressed or encrypted tracks that can't be streamed. Try another version if one is available.",
                                       action: nil)
        case .decodeFailed:
            return PlaybackFailureText(title: "Unable to Play",
                                       message: "This device couldn't decode this stream.",
                                       action: nil)
        case .drm:
            return PlaybackFailureText(title: "Unable to Play",
                                       message: "This \(noun) is protected and can't be played in AerioTV.",
                                       action: nil)
        case .archiveUnavailable:
            return PlaybackFailureText(title: "Not Available in the Archive",
                                       message: "Your provider doesn't have an archive for this program.",
                                       action: nil)
        case .catchupExpired:
            return PlaybackFailureText(title: "Catch-up Unavailable",
                                       message: "This catch-up session expired.",
                                       action: retryNowAvailable ? "Press Retry Now to start it again." : nil)
        case .fileChanged:
            return PlaybackFailureText(title: "Stream Changed",
                                       message: "The provider replaced this file while it was playing. Play again to pick up the new copy, or try another version.",
                                       action: nil)
        case .streamMismatch:
            return PlaybackFailureText(title: "Stream Mismatch",
                                       message: "The provider is sending media that doesn't match this copy's index (it may be failing over between sources). Try another version or play again.",
                                       action: nil)
        case .playbackFrozen:
            return PlaybackFailureText(title: "Playback Stalled",
                                       message: "Playback stopped advancing and couldn't recover. Play again, or try another version if one is available.",
                                       action: nil)
        case .neverStarted:
            return PlaybackFailureText(title: "Playback Didn't Start",
                                       message: "The stream loaded but never produced playable video. Try again, or try another version if one is available.",
                                       action: nil)
        case .generic:
            return PlaybackFailureText(title: "Unable to Play",
                                       message: "This \(noun) couldn't be played right now.",
                                       action: nil)
        }
    }

    /// Reason string straight to copy.
    static func userFacing(_ reason: String, content: PlaybackFailureContent,
                           isCatchup: Bool = false, receivedData: Bool = false,
                           retryNowAvailable: Bool = false) -> PlaybackFailureText {
        text(for: classify(reason, isCatchup: isCatchup, receivedData: receivedData),
             content: content, retryNowAvailable: retryNowAvailable)
    }

    // MARK: - Server-supplied reasons

    /// The server's own sentence (a JSON error field) when it is safe to
    /// show: at most 120 characters, and no URL, IP address, hostname-like
    /// token, HTML, or control characters. nil means show the category
    /// sentence instead.
    static func displayableServerReason(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 120 else { return nil }
        for scalar in text.unicodeScalars {
            if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value) { return nil }
            if (0x200B...0x200F).contains(scalar.value) || (0x202A...0x202E).contains(scalar.value)
                || (0x2066...0x2069).contains(scalar.value) || scalar.value == 0xFEFF { return nil }
        }
        let lower = text.lowercased()
        if lower.contains("://") || lower.contains("www.") { return nil }
        if text.contains("<") || text.contains(">") || lower.contains("&lt;") || lower.contains("&gt;")
            || lower.contains("&#") || lower.contains("&amp;") { return nil }
        let patterns = [
            #"\b\d{1,3}(\.\d{1,3}){3}\b"#,                          // IPv4
            #"(?i)\b[0-9a-f]{0,4}(:[0-9a-f]{0,4}){2,}\b"#,          // IPv6 (a::b, a:b:c)
            #"(?i)\b[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}\b"#,       // host.tld, a.b.tld
            #"(?i)\b[a-z0-9-]+:\d{2,5}\b"#,                          // host:port
        ]
        for p in patterns where text.range(of: p, options: .regularExpression) != nil { return nil }
        return text
    }

    /// The tile status line while a server-explained failure is retried:
    /// "Server: <reason>. Reconnecting..." when the server's words pass
    /// `displayableServerReason`, otherwise the category sentence for that
    /// reason and status, then the same tail. No reason: the tail alone.
    static func statusLine(serverReason: String?, httpStatus: Int, tail: String,
                           content: PlaybackFailureContent = .channel) -> String {
        guard let serverReason else { return tail }
        if let shown = displayableServerReason(serverReason) {
            var text = shown
            while text.hasSuffix(".") { text = String(text.dropLast()) }
            guard let first = text.first else { return tail }
            return "Server: \(first.uppercased())\(text.dropFirst()). \(tail)"
        }
        let category = classify("HTTP \(httpStatus) | reason=\(serverReason)")
        return "\(text(for: category, content: content).message) \(tail)"
    }

    /// The grey second line under a live tile's spinner while its standing
    /// retry waits to reconnect: the failure's one-sentence message in
    /// place of "Connecting to server". nil (keep the normal line) with no
    /// failure, or when the status line above already explains it: the
    /// server's own words ("Server: ...") or the same sentence.
    static func retryDetailLine(statusText: String, failureMessage: String?) -> String? {
        guard let failureMessage, !failureMessage.isEmpty else { return nil }
        if statusText.hasPrefix("Server: ") || statusText.contains(failureMessage) { return nil }
        return failureMessage
    }

    // MARK: - Parsing helpers

    /// The first "HTTP nnn" status in a reason.
    static func httpStatus(_ reason: String) -> Int? {
        guard let range = reason.range(of: #"(?i)http \d{3}(?![0-9])"#, options: .regularExpression) else {
            return nil
        }
        return Int(reason[range].suffix(3))
    }

    /// Every "Domain=X Code=N" pair in a described NSError, outermost first.
    static func domainCodes(_ reason: String) -> [(String, Int)] {
        var out: [(String, Int)] = []
        var searchStart = reason.startIndex
        while let range = reason.range(of: #"Domain=[A-Za-z_.]+ Code=-?\d+"#,
                                       options: .regularExpression,
                                       range: searchStart..<reason.endIndex) {
            let match = reason[range]
            let parts = match.split(separator: " ")
            if parts.count == 2 {
                let domain = String(parts[0].dropFirst("Domain=".count))
                if let code = Int(parts[1].dropFirst("Code=".count)) { out.append((domain, code)) }
            }
            searchStart = range.upperBound
        }
        return out
    }

    /// "audio codec A_DTS" -> "DTS"; "video codec V_MPEGH/ISO/HEVC" -> "HEVC".
    private static func codecName(_ reason: String, marker: String) -> String {
        guard let range = reason.range(of: marker, options: .caseInsensitive) else { return "" }
        let raw = reason[range.upperBound...].trimmingCharacters(in: .whitespaces)
        return raw.replacingOccurrences(of: "A_", with: "")
            .replacingOccurrences(of: "V_", with: "")
            .replacingOccurrences(of: "MPEGH/ISO/", with: "")
            .replacingOccurrences(of: "MPEG4/ISO/", with: "")
    }
}
