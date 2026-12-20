import Foundation

/// What the user typed as the server's address, made safe to send a sign-in to.
enum SeerrAddress: Sendable, Equatable {
    case ok(String)
    /// Plain http to a public address would send the sign-in readable over the internet.
    case needsHTTPS
    case invalid

    static func parse(_ typed: String) -> SeerrAddress {
        var text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if text.isEmpty { return .invalid }
        let withScheme = text.contains("://") ? text : "https://\(text)"
        guard let url = URLComponents(string: withScheme), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { return .invalid }
        if scheme != "http" && scheme != "https" { return .invalid }
        if url.user != nil || url.password != nil || url.query != nil || url.fragment != nil { return .invalid }
        if scheme == "http" && !isLocal(host) { return .needsHTTPS }
        return .ok(withScheme)
    }

    private static func isLocal(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" || host == "[::1]" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        if parts.count != 4 || parts.contains(where: { $0 == nil || !(0...255).contains($0!) }) { return !host.contains(".") }
        let a = parts[0]!, b = parts[1]!
        // Carrier-grade and mesh VPN addresses (100.64.0.0/10) count as local too.
        return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 100 && (64...127).contains(b))
    }
}

/// Remembers that the address on the home network did not answer, so away from home it is not
/// tried again (and waited on) for every call. It is tried again after `downMs`.
final class SeerrReach: @unchecked Sendable {
    static let downSeconds: TimeInterval = 60
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var downAt: Date?

    init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    func worthTrying() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let d = downAt else { return true }
        return now().timeIntervalSince(d) >= Self.downSeconds
    }
    func answered() { lock.lock(); downAt = nil; lock.unlock() }
    func silent() { lock.lock(); downAt = now(); lock.unlock() }
}
