import Foundation

var failures = 0
@MainActor func check(_ ok: Bool, _ name: String) {
    if !ok { failures += 1; print("FAIL: \(name)") }
}
@MainActor func equal(_ got: String, _ want: String, _ name: String) {
    if got != want { failures += 1; print("FAIL: \(name): got \"\(got)\", want \"\(want)\"") }
}

/// Stands in for the app's APIError.
struct AppError: Error, PlaylistErrorFacts {
    var playlistErrorKind: PlaylistErrorCopy.Kind? = nil
    var playlistHTTPStatus: Int? = nil
    var playlistOwnWording: String? = nil
    var playlistUnderlyingError: Error? = nil
}
/// An error the app knows nothing about, with text that names a server.
struct Unknown: Error, LocalizedError {
    var errorDescription: String? { "HTTP 503 Service Unavailable from https://tv.example.org:9191/api/channels/" }
}

// MARK: - The fixed sentences (Android's, word for word)

equal(PlaylistErrorCopy.text(.unreachable),
      "AerioTV can't reach your server right now. Check that the server is online.", "unreachable")
equal(PlaylistErrorCopy.text(.timeout), "The server took too long to answer. Try again in a moment.", "timeout")
equal(PlaylistErrorCopy.text(.accessDenied, httpStatus: 401),
      "The server refused the sign-in. (Error 401) Check the playlist in Edit Playlist.", "sign-in refused keeps the status")
equal(PlaylistErrorCopy.text(.accessDenied),
      "The server refused the sign-in. Check the playlist in Edit Playlist.", "sign-in refused without a status")
equal(PlaylistErrorCopy.text(.notFound, httpStatus: 404),
      "The server has no playlist at this address. (Error 404) Check the playlist in Edit Playlist.", "not found")
equal(PlaylistErrorCopy.text(.serverError, httpStatus: 503),
      "The server reported a problem. (Error 503) Try again in a moment.", "server error")
equal(PlaylistErrorCopy.text(.httpOther, httpStatus: 418), "The server answered with an error. (Error 418)", "other HTTP error")
equal(PlaylistErrorCopy.text(.badResponse),
      "The server's answer could not be read. Check the playlist in Edit Playlist.", "unreadable answer")
equal(PlaylistErrorCopy.text(.generic), "Something went wrong. Try again in a moment.", "generic")
equal(PlaylistErrorCopy.text(.serverError, httpStatus: 9000), "The server reported a problem. Try again in a moment.",
      "a number that is no HTTP status is left out")

// MARK: - Kinds

check(PlaylistErrorCopy.kind(httpStatus: 401) == .accessDenied && PlaylistErrorCopy.kind(httpStatus: 403) == .accessDenied,
      "401 and 403: sign-in refused")
check(PlaylistErrorCopy.kind(httpStatus: 404) == .notFound && PlaylistErrorCopy.kind(httpStatus: 410) == .notFound,
      "404 and 410: not found")
check(PlaylistErrorCopy.kind(httpStatus: 500) == .serverError && PlaylistErrorCopy.kind(httpStatus: 599) == .serverError,
      "5xx: server error")
check(PlaylistErrorCopy.kind(httpStatus: 400) == .httpOther, "another 4xx: other")

check(PlaylistErrorCopy.kind(urlErrorCode: -1001) == .timeout, "timed out")
for code in [-1003, -1004, -1005, -1006, -1009, -1022, -1200, -1202, -1206] {
    check(PlaylistErrorCopy.kind(urlErrorCode: code) == .unreachable, "URL error \(code): unreachable")
}
check(PlaylistErrorCopy.kind(urlErrorCode: -1013) == .accessDenied, "authentication required")
check(PlaylistErrorCopy.kind(urlErrorCode: -1100) == .notFound, "file does not exist")
check(PlaylistErrorCopy.kind(urlErrorCode: -1011) == .badResponse && PlaylistErrorCopy.kind(urlErrorCode: -1017) == .badResponse,
      "bad or unparseable answer")
check(PlaylistErrorCopy.kind(urlErrorCode: -999) == .generic && PlaylistErrorCopy.kind(urlErrorCode: 7) == .generic,
      "anything else: generic")

// MARK: - reason(_:)

equal(PlaylistErrorCopy.reason(URLError(.cannotConnectToHost)), PlaylistErrorCopy.unreachableText, "a URL error by its code")
equal(PlaylistErrorCopy.reason(URLError(.timedOut)), PlaylistErrorCopy.timeoutText, "a URL timeout")
equal(PlaylistErrorCopy.reason(Unknown()), PlaylistErrorCopy.genericText, "an unknown error: never its own text")
check(!PlaylistErrorCopy.reason(Unknown()).contains("example"), "the server's name never reaches the screen")
equal(PlaylistErrorCopy.reason(AppError(playlistErrorKind: .serverError, playlistHTTPStatus: 502)),
      "The server reported a problem. (Error 502) Try again in a moment.", "an app error by its kind and status")
equal(PlaylistErrorCopy.reason(AppError(playlistErrorKind: .accessDenied, playlistOwnWording: "Your API key was not found.")),
      "Your API key was not found.", "the app's own wording wins")
equal(PlaylistErrorCopy.reason(AppError(playlistErrorKind: .accessDenied, playlistHTTPStatus: 403,
                                        playlistOwnWording: "Access denied, tv.example.org said no")),
      "The server refused the sign-in. (Error 403) Check the playlist in Edit Playlist.",
      "own wording that names a server is refused")
equal(PlaylistErrorCopy.reason(AppError(playlistOwnWording: "   ")), PlaylistErrorCopy.genericText, "blank own wording: generic")
equal(PlaylistErrorCopy.reason(AppError(playlistUnderlyingError: URLError(.dnsLookupFailed))),
      PlaylistErrorCopy.unreachableText, "a wrapped error decides when the wrapper has no kind")
equal(PlaylistErrorCopy.reason(AppError(playlistUnderlyingError: AppError(playlistUnderlyingError: Unknown()))),
      PlaylistErrorCopy.genericText, "wrapped twice, still no raw text")
do {
    // A chain that never ends is cut off.
    final class Loop: Error, PlaylistErrorFacts, @unchecked Sendable {
        var playlistErrorKind: PlaylistErrorCopy.Kind? { nil }
        var playlistHTTPStatus: Int? { nil }
        var playlistOwnWording: String? { nil }
        var playlistUnderlyingError: Error? { self }
    }
    equal(PlaylistErrorCopy.reason(Loop()), PlaylistErrorCopy.genericText, "an endless chain ends as generic")
}
do {
    struct Row: Decodable { let id: Int }
    do {
        _ = try JSONDecoder().decode(Row.self, from: Data("{\"id\":\"x\"}".utf8))
        check(false, "the bad JSON should not decode")
    } catch {
        equal(PlaylistErrorCopy.reason(error), PlaylistErrorCopy.badResponseText, "a decoding error: unreadable answer")
    }
}

// MARK: - carriesAddress

for text in ["see https://tv.example.org/api", "from tv.example.org", "at 192.168.1.20", "host dispatcharr:9191",
             "www.example", "<html><body>502</body></html>", "fe80:0:0:0:1 refused"] {
    check(PlaylistErrorCopy.carriesAddress(text), "names a server: \(text)")
}
for text in ["Invalid server URL",
             "Rate limited (429), too many requests, try again shortly",
             "Go to Settings → your server → Admin API Key and verify it in Dispatcharr → System → Users → Edit User → API & XC.",
             "The server accepted the request but returned no data (HTTP 204). That usually means it could not build the playlist for these credentials: check the username and password, and that this device is allowed to connect.",
             "Access denied (403), the server refused this request. Your credentials may be fine: providers commonly return 403 when the plan does not cover this, or when they are rate-limiting or have blocked your IP."] {
    check(!PlaylistErrorCopy.carriesAddress(text), "the app's own wording passes: \(text.prefix(30))")
}

if failures == 0 { print("ALL TESTS PASSED") } else { print("\(failures) FAILED"); exit(1) }
