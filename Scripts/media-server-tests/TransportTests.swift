// URLSessionMediaTransport against a small HTTP server on 127.0.0.1, so the real network seam is
// run: headers, bodies, cookies, statuses, and a redirect that must not be followed.

import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// One connection at a time, closed after each answer. Answers by path:
/// /ok, /echo (the request as it arrived), /redirect (302 to /ok), anything else 404.
private final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var paths: [String] = []

    init?() {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, size) } }
        guard bound == 0, listen(s, 16) == 0 else { close(s); return nil }
        var len = size
        let named = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &len) } }
        guard named == 0 else { close(s); return nil }
        fd = s
        port = UInt16(bigEndian: addr.sin_port)
        let thread = Thread { [self] in self.serve() }
        thread.start()
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func seen() -> [String] {
        lock.lock(); defer { lock.unlock() }
        return paths
    }

    func stop() { close(fd) }

    private func note(_ path: String) {
        lock.lock(); paths.append(path); lock.unlock()
    }

    private func serve() {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            var on: Int32 = 1
            setsockopt(c, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            answer(c)
            close(c)
        }
    }

    private func answer(_ c: Int32) {
        var buf: [UInt8] = []
        var chunk = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Int?
        var bodyLength = 0
        let marker: [UInt8] = Array("\r\n\r\n".utf8)
        while true {
            let n = recv(c, &chunk, chunk.count, 0)
            if n <= 0 { break }
            buf.append(contentsOf: chunk[0..<n])
            if headerEnd == nil, buf.count >= 4 {
                for i in 0...(buf.count - 4) where Array(buf[i..<(i + 4)]) == marker {
                    headerEnd = i + 4
                    let head = String(decoding: buf[0..<i], as: UTF8.self)
                    for line in head.components(separatedBy: "\r\n") {
                        let parts = line.split(separator: ":", maxSplits: 1)
                        if parts.count == 2, parts[0].lowercased() == "content-length" {
                            bodyLength = Int(parts[1].trimmingCharacters(in: .whitespaces)) ?? 0
                        }
                    }
                    break
                }
            }
            if let h = headerEnd, buf.count >= h + bodyLength { break }
        }
        let request = String(decoding: buf, as: UTF8.self)
        let path = request.split(separator: " ", maxSplits: 2).dropFirst().first.map(String.init) ?? ""
        note(path)
        var status = "404 Not Found", body = "nope", extra = ""
        switch path {
        case "/ok":
            status = "200 OK"; body = "hello"; extra = "Set-Cookie: connect.sid=abc; Path=/; HttpOnly\r\n"
        case "/echo":
            status = "200 OK"; body = request
        case "/redirect":
            status = "302 Found"; body = "moved"; extra = "Location: /ok\r\n"
        default:
            break
        }
        let bodyBytes = Array(body.utf8)
        let reply = Array("HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(bodyBytes.count)\r\n\(extra)Connection: close\r\n\r\n".utf8) + bodyBytes
        var sent = 0
        while sent < reply.count {
            let n = reply[sent...].withUnsafeBytes { write(c, $0.baseAddress, $0.count) }
            if n <= 0 { break }
            sent += n
        }
    }
}

func transportTests() async {
    guard let server = LoopbackServer() else {
        print("  (transport tests skipped: no loopback socket)")
        return
    }
    defer { server.stop() }
    let transport = URLSessionMediaTransport(userAgent: "AerioTV-Test/1.0")

    let ok = await transport.send(MediaHTTPRequest(method: "GET", url: server.base + "/ok", timeout: 5))
    eq(ok?.status, 200, "transport: status")
    eq(ok?.body, "hello", "transport: body")
    check(ok?.setCookie?.contains("connect.sid=abc") == true, "transport: the Set-Cookie header is passed back")

    let echo = await transport.send(MediaHTTPRequest(method: "POST", url: server.base + "/echo", headers: ["X-Test": "yes"],
                                                     body: Data(#"{"a":1}"#.utf8), timeout: 5))
    let sent = echo?.body.lowercased() ?? ""
    check(sent.hasPrefix("post /echo http/1.1"), "transport: method and path")
    check(sent.contains("user-agent: aeriotv-test/1.0"), "transport: the app's User-Agent")
    check(sent.contains("x-test: yes"), "transport: the caller's headers")
    check(sent.contains("content-type: application/json"), "transport: a body is sent as JSON by default")
    check(sent.hasSuffix(#"{"a":1}"#), "transport: the body arrives")
    check(echo?.setCookie == nil, "transport: no cookie when none is sent")

    let typed = await transport.send(MediaHTTPRequest(method: "POST", url: server.base + "/echo", headers: ["Content-Type": "text/plain"],
                                                      body: Data("hi".utf8), timeout: 5))
    let typedText = typed?.body.lowercased() ?? ""
    check(typedText.contains("content-type: text/plain") && !typedText.contains("application/json"), "transport: a caller's Content-Type is kept")

    let get = await transport.send(MediaHTTPRequest(method: "GET", url: server.base + "/echo", timeout: 5))
    check(!(get?.body.lowercased().contains("content-type:") ?? true), "transport: no Content-Type without a body")
    check(get?.body.lowercased().contains("cookie:") == false, "transport: no stored cookie is sent")

    let before = server.seen().filter { $0 == "/ok" }.count
    let moved = await transport.send(MediaHTTPRequest(method: "GET", url: server.base + "/redirect", timeout: 5))
    eq(moved?.status, 302, "transport: a redirect is answered, not followed")
    eq(moved?.body, "moved", "transport: the redirect's own body")
    eq(server.seen().filter { $0 == "/ok" }.count, before, "transport: the redirect target is never asked")

    let missing = await transport.send(MediaHTTPRequest(method: "GET", url: server.base + "/missing", timeout: 5))
    eq(missing?.status, 404, "transport: an error status is an answer")
    eq(missing?.body, "nope", "transport: an error body")

    check(await transport.send(MediaHTTPRequest(method: "GET", url: "", timeout: 5)) == nil, "transport: not an address")
    check(await transport.send(MediaHTTPRequest(method: "GET", url: "http://127.0.0.1:1/", timeout: 5)) == nil, "transport: nothing listening")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("aerio-transport-\(UUID().uuidString).txt")
    try? Data("x".utf8).write(to: file)
    check(await transport.send(MediaHTTPRequest(method: "GET", url: file.absoluteString, timeout: 5)) == nil, "transport: a file is not an HTTP answer")
    try? FileManager.default.removeItem(at: file)
}
