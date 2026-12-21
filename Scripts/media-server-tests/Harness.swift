// Shared test helpers for the media server suite: the checks, fixtures and a fake network.

import Foundation

nonisolated(unsafe) var failures = 0
nonisolated(unsafe) var checks = 0

func check(_ cond: Bool, _ msg: String, file: String = #fileID, line: Int = #line) {
    checks += 1
    if !cond { failures += 1; print("FAIL \(file.split(separator: "/").last ?? ""):\(line): \(msg)") }
}
func eq<T: Equatable>(_ a: T, _ b: T, _ msg: String, file: String = #fileID, line: Int = #line) {
    check(a == b, "\(msg): expected \(b), got \(a)", file: file, line: line)
}

/// Ends the run if it is not done in time: a test that waits for something that never comes fails,
/// with what was printed so far, instead of holding the build.
func startWatchdog(seconds: Int) {
    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(seconds)) {
        print("FAIL the tests did not finish within \(seconds) s; \(checks) checks were done")
        fflush(nil)
        exit(1)
    }
}

/// A file under fixtures/, as text. The run script runs the tests from this folder.
func fixtureText(_ name: String) -> String {
    let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("fixtures").appendingPathComponent(name)
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { fatalError("missing fixtures/\(name)") }
    return text
}

func fixtureObject(_ name: String) -> [String: Any] {
    guard let o = (try? JSONSerialization.jsonObject(with: Data(fixtureText(name).utf8))) as? [String: Any] else {
        fatalError("fixtures/\(name) is not a JSON object")
    }
    return o
}

/// Answers each request with `reply` and keeps every request it was sent.
final class FakeTransport: MediaTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var sent: [MediaHTTPRequest] = []
    let reply: @Sendable (MediaHTTPRequest) async -> MediaHTTPResponse?
    init(_ reply: @escaping @Sendable (MediaHTTPRequest) async -> MediaHTTPResponse?) { self.reply = reply }
    func send(_ request: MediaHTTPRequest) async -> MediaHTTPResponse? {
        record(request)
        return await reply(request)
    }
    private func record(_ r: MediaHTTPRequest) { lock.lock(); sent.append(r); lock.unlock() }
    var requests: [MediaHTTPRequest] { lock.lock(); defer { lock.unlock() }; return sent }
    var last: MediaHTTPRequest? { requests.last }
}

/// A count that several tasks can bump.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

func res200(_ body: String) -> MediaHTTPResponse { MediaHTTPResponse(status: 200, body: body) }
func res(_ code: Int, _ body: String = "") -> MediaHTTPResponse { MediaHTTPResponse(status: code, body: body) }

/// The path of an address, without its query.
func pathOf(_ url: String) -> String { URLComponents(string: url)?.path ?? "" }

/// One query value of an address, decoded.
func queryOf(_ url: String, _ name: String) -> String? {
    URLComponents(string: url)?.queryItems?.first { $0.name == name }?.value
}

/// The JSON body a request sent.
func bodyObject(_ r: MediaHTTPRequest?) -> [String: Any]? {
    guard let data = r?.body else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}
