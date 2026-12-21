import Foundation

/// Wording for the optional "your own servers" step at the end of first-run setup. The same words
/// as the Android app, so a household sees one setup on every device. Foundation only.
enum MediaSetupCopy {
    static let title = "Movies and TV from your own servers"
    static let body = "Sign in to Plex, Emby or Jellyfin to watch your own libraries next to your playlist, and to request movies and shows. You can do this later in Settings."
    static let signIn = "Sign In to Plex"
    static let skip = "Skip for Now"
    static let laterHint = "You can do this later in Settings > Media Server."

    /// Another device already set Plex up; only this device's sign-in is missing.
    static func finishTitle(server: String?) -> String {
        guard let server, !server.isEmpty else { return "Your home uses Plex. Sign in to finish." }
        return "Your home uses Plex on \(server). Sign in to finish."
    }

    static let codeLead = "On a phone or computer, go to plex.tv/link and enter this code:"
    static let codeLeadQr = "Scan the code with your phone, or go to plex.tv/link, and enter this code:"
    static let waiting = "Waiting for you to enter it."
    static let cancel = "Cancel"
    static let pickServer = "Which Plex server?"

    static let doneTitle = "You're set up"
    static func serverLine(_ kind: ServerKind, _ server: String) -> String { "\(kind.label): \(server)" }
    /// For each server not signed in to yet.
    static func signInAlso(_ kind: ServerKind) -> String { "Also Sign In to \(kind.label)" }
    static let looking = "Looking for your request server..."
    static func foundLine(_ address: String) -> String { "Request server found at \(address)" }
    static func requestsOn(_ kind: ServerKind) -> String { "Requests are on. Signed in with your \(kind.label) account." }
    static func password(_ kind: ServerKind) -> String { "\(kind.label) Password" }
    static func passwordNote(_ kind: ServerKind) -> String { "Signs in with your \(kind.label) account. The password is sent once and never kept." }
    static let useIt = "Use It"
    static let notNow = "Not Now"
    static let addressLabel = "Request Server Address (Optional)"
    static let connect = "Connect"
    /// Apple TV: no typing on the TV; the address set on a phone reaches this TV by itself.
    static let notFoundTV = "No request server found. To add one, open Settings > Media Server on your phone. It reaches this TV by itself."
    static let notFoundPhone = "No request server found. If you have one, enter its address."

    /// The answer covers every media server, so with one other than Plex it does not name Plex alone.
    static func sameAccountQuestion(others: Bool) -> String {
        others ? "Does everyone use the same media server account?" : "Does everyone use the same Plex account?"
    }
    static let sameAccount = "Same Account"
    static let ownAccounts = "Each Has Their Own"
    static let done = "Done"
    static let tryAgain = "Try Again"
    static let connecting = "Connecting"
}

/// When the step shows and which addresses to try for the request server. Foundation only.
enum MediaSetupRules {
    /// The port Seerr (and Overseerr) answer on by default.
    static let seerrPort = 5055

    /// Skipped on a device set up only for children, and when this device is already connected.
    static func shows(childOnly: Bool, connected: Bool) -> Bool { !childOnly && !connected }

    /// The account question only matters with two or more adult profiles; "Same" is the default.
    static func asksSameAccount(adultProfiles: Int) -> Bool { adultProfiles >= 2 }

    /// The request server addresses to try, best first: the one another device already uses, then
    /// port 5055 on the media server's home addresses and on the Dispatcharr host. No duplicates.
    static func candidates(synced: String?, plexConnections: [PlexConnection], dispatcharrURL: String?, addresses: [String] = []) -> [String] {
        var out: [String] = []
        func add(_ s: String?) {
            guard let s, !s.isEmpty, !out.contains(s) else { return }
            out.append(s)
        }
        if let synced, case .ok(let u) = SeerrAddress.parse(synced) { add(u) }
        for c in plexConnections where c.local && !c.relay { add(onSeerrPort(c.uri)) }
        for address in addresses where ServerPlayback.route(address) == .local { add(onSeerrPort(address)) }
        add(onSeerrPort(dispatcharrURL))
        return out
    }

    /// `uri` with its path dropped and the port set to 5055, over http (a home address).
    static func onSeerrPort(_ uri: String?) -> String? {
        guard let uri, let c = URLComponents(string: uri), var host = c.host, !host.isEmpty else { return nil }
        // Plex's "192-168-1-5.<hash>.plex.direct" names carry the home address in the first label.
        if host.hasSuffix(".plex.direct") {
            let ip = host.split(separator: ".").first.map { $0.replacingOccurrences(of: "-", with: ".") } ?? ""
            guard ip.split(separator: ".").count == 4, ip.split(separator: ".").allSatisfy({ Int($0) != nil }) else { return nil }
            host = ip
        }
        let h = host.contains(":") ? "[\(host)]" : host
        guard case .ok(let u) = SeerrAddress.parse("http://\(h):\(seerrPort)") else { return nil }
        return u
    }
}

/// Tries the candidates at once with short timeouts and returns the first (in order) that answers.
struct MediaRequestFinder: Sendable {
    let transport: MediaTransport

    func find(_ candidates: [String]) async -> String? {
        guard !candidates.isEmpty else { return nil }
        let answered: [Int: Bool] = await withTaskGroup(of: (Int, Bool).self) { group in
            for (i, url) in candidates.enumerated() {
                group.addTask { (i, await SeerrClient(transport: transport, baseURL: url).reachable()) }
            }
            var out: [Int: Bool] = [:]
            for await (i, ok) in group { out[i] = ok }
            return out
        }
        return candidates.indices.first { answered[$0] == true }.map { candidates[$0] }
    }
}
