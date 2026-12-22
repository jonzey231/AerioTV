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
        if scheme == "http" && !LocalHost.isLocal(host) { return .needsHTTPS }
        return .ok(withScheme)
    }
}

/// Whether an address stays on the home network, where plain http is usual and does no harm. One
/// rule for every server's address (Android core/media/server/LocalHost.kt).
enum LocalHost {
    /// Endings routers give names at home; none of them exists on the internet.
    private static let homeSuffixes = [".local", ".lan", ".home", ".home.arpa", ".internal", ".localdomain"]

    /// `host` with or without the brackets around an IPv6 address.
    static func isLocal(_ host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || homeSuffixes.contains(where: { name.hasSuffix($0) }) { return true }
        if name.contains(":") {
            let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            return isLocalV6(String(bare.prefix { $0 != "%" }))
        }
        let parts = name.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        // One word is a name only the home network knows.
        if parts.count != 4 || parts.contains(where: { $0 == nil || !(0...255).contains($0!) }) { return !name.contains(".") }
        let a = parts[0]!, b = parts[1]!
        return a == 10 || a == 127 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
            // Carrier-grade and mesh VPN addresses.
            || (a == 100 && (64...127).contains(b))
    }

    /// Loopback, link-local (fe80::/10) and unique local (fc00::/7) addresses.
    private static func isLocalV6(_ address: String) -> Bool {
        if address == "::1" { return true }
        guard let first = Int(address.prefix { $0 != ":" }, radix: 16) else { return false }
        return (0xfe80...0xfebf).contains(first) || (0xfc00...0xfdff).contains(first)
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

/// Remembers for a short while that a media server did not answer. Every poster, title page and
/// progress report asks for it; without this each would wait out its own timeout, one after the
/// other. A person pressing Reconnect or Retry asks at once (`back`). Android core/media/server/AwayMemory.kt.
struct AwayMemory: Sendable, Equatable {
    /// How long an unanswered server is left alone.
    static let retrySeconds: TimeInterval = 20
    /// Its id, address and account, so another server or sign-in is asked at once.
    private var server = ""
    private var since = Date.distantPast

    func isAway(_ server: String, now: Date) -> Bool {
        let gone = now.timeIntervalSince(since)
        return self.server == server && gone >= 0 && gone < Self.retrySeconds
    }

    mutating func away(_ server: String, now: Date) {
        self.server = server
        since = now
    }

    mutating func back() { server = "" }
}
