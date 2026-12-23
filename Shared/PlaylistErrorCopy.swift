import Foundation

/// An error of the app's own that knows what kind of playlist failure it is.
/// `APIError` conforms (Networking/StreamingAPIs.swift); this file names no
/// app type, so the logic tests compile it alone.
protocol PlaylistErrorFacts {
    /// The kind, or nil when the wrapped error decides.
    var playlistErrorKind: PlaylistErrorCopy.Kind? { get }
    /// The HTTP status the server answered with, if it answered.
    var playlistHTTPStatus: Int? { get }
    /// A sentence the app wrote for the person for this exact error. Never a
    /// server's or the system's text. nil: the fixed line for the kind.
    var playlistOwnWording: String? { get }
    /// The error this one wraps, if any.
    var playlistUnderlyingError: Error? { get }
}

/// What a person reads when loading, refreshing or testing a playlist fails.
///
/// These screens used to show the thrown error's own text, and the channel
/// list went further and wrote the server's host and port into its lines
/// ("Can't reach tv.example.org:9191: ..."), so a screenshot of a failed
/// load named the person's server. Every such line now comes from here: a
/// fixed sentence chosen from the kind of failure, never the error's text.
/// The raw text goes to the log at the call site (`debugLog`, which removes
/// credentials).
///
/// One exception, the same one the rest of the app makes: errors the app
/// itself words for the person (a rejected API key, a rate limit, an empty
/// answer) keep their sentence, and only when it carries no address.
///
/// Foundation only. The sentences are Android's PlaylistErrorCopy, word for
/// word, so the two apps read the same.
enum PlaylistErrorCopy {
    enum Kind: Equatable {
        case unreachable, timeout, accessDenied, notFound, serverError, httpOther, badResponse, generic
    }

    static let unreachableText = "AerioTV can't reach your server right now. Check that the server is online."
    static let timeoutText = "The server took too long to answer. Try again in a moment."
    static let badResponseText = "The server's answer could not be read. Check the playlist in Edit Playlist."
    static let genericText = "Something went wrong. Try again in a moment."

    /// The sentence for `error`: the app's own wording when it has one, else
    /// the fixed line for its kind.
    static func reason(_ error: Error) -> String {
        var current: Error? = error
        var depth = 0
        while let e = current, depth < 8 {
            depth += 1
            if let facts = e as? PlaylistErrorFacts {
                if let own = facts.playlistOwnWording?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !own.isEmpty, !carriesAddress(own) {
                    return own
                }
                if let kind = facts.playlistErrorKind {
                    return text(kind, httpStatus: facts.playlistHTTPStatus)
                }
                current = facts.playlistUnderlyingError
                continue
            }
            if let url = e as? URLError {
                return text(kind(urlErrorCode: url.code.rawValue))
            }
            if e is DecodingError { return text(.badResponse) }
            current = nil
        }
        return text(.generic)
    }

    /// The fixed sentence for `kind`; `httpStatus` fills "(Error N)" where
    /// the kind has one.
    static func text(_ kind: Kind, httpStatus: Int? = nil) -> String {
        var code = ""
        if let status = httpStatus, (100...599).contains(status) { code = " (Error \(status))" }
        switch kind {
        case .unreachable: return unreachableText
        case .timeout: return timeoutText
        case .accessDenied: return "The server refused the sign-in.\(code) Check the playlist in Edit Playlist."
        case .notFound: return "The server has no playlist at this address.\(code) Check the playlist in Edit Playlist."
        case .serverError: return "The server reported a problem.\(code) Try again in a moment."
        case .httpOther: return "The server answered with an error.\(code)"
        case .badResponse: return badResponseText
        case .generic: return genericText
        }
    }

    /// The kind of an HTTP answer that is an error.
    static func kind(httpStatus: Int) -> Kind {
        switch httpStatus {
        case 401, 403: return .accessDenied
        case 404, 410: return .notFound
        case 500...599: return .serverError
        default: return .httpOther
        }
    }

    /// The kind of a URL loading failure, from its code in the URL error
    /// domain (the numbers of `URLError.Code`).
    static func kind(urlErrorCode code: Int) -> Kind {
        switch code {
        case -1001: return .timeout                       // timed out
        case -1003, -1004, -1006: return .unreachable     // cannot find host, cannot connect, DNS
        case -1005, -1009: return .unreachable            // connection lost, not connected
        case -1018, -1019, -1020: return .unreachable     // roaming off, call active, data not allowed
        case -1022: return .unreachable                   // plain HTTP refused by the system
        case -1206 ... -1200: return .unreachable         // TLS and certificate failures
        case -1012, -1013: return .accessDenied           // authentication cancelled or required
        case -1100: return .notFound                      // file does not exist
        case -1011, -1014, -1015, -1016, -1017: return .badResponse  // bad or undecodable answer
        default: return .generic
        }
    }

    /// True when `text` could name a server: a URL, an IP address, a host
    /// name (a.b.tld), host:port, or markup. Used to refuse even the app's
    /// own wording if a name was interpolated into it.
    static func carriesAddress(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("://") || lower.contains("www.") { return true }
        let patterns = [
            #"<\s*[A-Za-z/!]"#,                                    // markup: a tag
            #"\b\d{1,3}(\.\d{1,3}){3}\b"#,                         // IPv4
            #"(?i)\b[0-9a-f]{1,4}(:[0-9a-f]{0,4}){3,}\b"#,         // IPv6
            #"(?i)\b[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}\b"#,      // host.tld, a.b.tld
            #"(?i)\b[a-z0-9-]+:\d{2,5}\b"#,                        // host:port
        ]
        for p in patterns where text.range(of: p, options: .regularExpression) != nil { return true }
        return false
    }
}
