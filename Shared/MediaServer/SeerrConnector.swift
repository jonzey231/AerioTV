import Foundation

/// Signing in to a request server with an account of the media servers signed in to here. Which one
/// works depends on the server the request server is set up for, so this also says which to ask for
/// instead. Rules and words from the Android app (core/media/seerr/SeerrRepository.kt).
struct SeerrConnector: Sendable {
    enum Outcome: Sendable, Equatable {
        case connected(session: String, with: ServerKind)
        /// `needs` is the server whose password to ask for, when the request server uses that one.
        case failed(String, needs: ServerKind?)

        /// The request server did not answer at all, as against saying no: worth trying again later.
        var unanswered: Bool { self == .failed(SeerrConnector.words(.unreachable, .plex), needs: nil) }
    }

    let transport: MediaTransport
    /// The Plex account signed in to here, if one is.
    let plexToken: String?
    /// The account name on each other server signed in to here.
    let userNames: [ServerKind: String]

    /// Signs in at the first of `urls` that answers, as `kind`. A `password` is sent once and never
    /// kept. A request server that uses Plex is signed in to with Plex when that is signed in to here.
    func connect(_ kind: ServerKind, password: String = "", urls: [String]) async -> Outcome {
        guard let signIn = method(kind, password) else { return .failed("Sign in to \(kind.label) first.", needs: nil) }
        // Two servers may share a name and password, and the request server takes either at the same
        // address: with several signed in to, it is asked which one it uses before the password goes.
        let asksFirst = kind != .plex && userNames.count > 1
        // With Plex alone a refusal is the account's: nothing more is asked of the request server.
        let asksWhy = kind != .plex || !userNames.isEmpty
        var last: SeerrSignIn = .unreachable
        for url in urls {
            let client = SeerrClient(transport: transport, baseURL: url)
            if asksFirst, let type = await client.mediaServerType(), Self.kinds[type] != nil, let why = refusal(type, kind) {
                return await insteadOf(why, urls)
            }
            last = await signIn(client)
            if case .ok(let session) = last { return .connected(session: session, with: kind) }
            // Say why a server of the wrong kind refused, rather than blaming the account.
            if last == .refused, asksWhy {
                guard let why = refusal(await client.mediaServerType(), kind) else { break }
                return await insteadOf(why, urls)
            }
        }
        return .failed(Self.words(last, kind), needs: nil)
    }

    /// Signs in again on the request server already connected, whose kind is known.
    func renew(_ kind: ServerKind, password: String, urls: [String]) async -> Outcome {
        guard let signIn = method(kind, password) else { return .failed("Sign in to \(kind.label) first.", needs: nil) }
        var last: SeerrSignIn = .unreachable
        for url in urls where last == .unreachable {
            last = await signIn(SeerrClient(transport: transport, baseURL: url))
        }
        if case .ok(let session) = last { return .connected(session: session, with: kind) }
        return .failed(Self.words(last, kind), needs: nil)
    }

    private func method(_ kind: ServerKind, _ password: String) -> (@Sendable (SeerrClient) async -> SeerrSignIn)? {
        if kind == .plex {
            guard let plexToken else { return nil }
            return { await $0.signIn(plexToken: plexToken) }
        }
        guard let name = userNames[kind], !name.isEmpty else { return nil }
        return { await $0.signIn(user: name, password: password) }
    }

    private typealias Refusal = (message: String, needs: ServerKind?)

    private func insteadOf(_ why: Refusal, _ urls: [String]) async -> Outcome {
        // Plex needs no password, so it is not asked about.
        if why.needs == .plex { return await connect(.plex, urls: urls) }
        return .failed(why.message, needs: why.needs)
    }

    /// Why a request server of `type` cannot take a sign-in with `kind`; nil when it can.
    private func refusal(_ type: Int?, _ kind: ServerKind) -> Refusal? {
        if type == Self.notSetUp { return ("Finish setting up the request server first.", nil) }
        // Overseerr names no server: it only knows Plex.
        let known = type.flatMap { Self.kinds[$0] } ?? (plexToken == nil ? nil : .plex)
        guard let uses = known else { return ("This request server cannot sign in with \(kind.label). It needs Seerr or Jellyseerr.", nil) }
        if uses == kind { return nil }
        if uses == .plex { return ("This request server uses Plex. Sign in to Plex to use it.", plexToken == nil ? nil : .plex) }
        guard userNames[uses] != nil else { return ("This request server uses \(uses.label), not \(kind.label).", nil) }
        return ("This request server uses \(uses.label). Enter your \(uses.label) password to sign in.", uses)
    }

    private static func words(_ result: SeerrSignIn, _ kind: ServerKind) -> String {
        switch result {
        case .blocked: return "A protection page in front of the server answered instead of it. Allow this device or try the home network address."
        case .unreachable: return "Could not reach the request server."
        case .refused, .ok: return kind == .plex ? "The request server did not accept this Plex account." : "The server did not accept this \(kind.label) account."
        }
    }

    /// Seerr's `MediaServerType` numbers.
    private static let kinds: [Int: ServerKind] = [1: .plex, 2: .jellyfin, 3: .emby]
    private static let notSetUp = 4

    /// The server whose password a sign-in here takes; nil when Plex signs in, which needs none.
    /// `via` is the server the request server was signed in to with, nil when none is connected;
    /// `asked` the one the last refusal named.
    static func passwordKind(via: ServerKind?, asked: ServerKind?, signedIn: Set<ServerKind>) -> ServerKind? {
        if let via { return via == .plex ? nil : via }
        if let asked, asked != .plex, signedIn.contains(asked) { return asked }
        return signedIn.contains(.plex) ? nil : ServerKind.userKinds.first { signedIn.contains($0) }
    }
}

/// Looking for a request server at the end of first-run setup. Not finding one stands until another
/// media server is signed in to, which is another place to look.
struct RequestSearch: Equatable {
    private(set) var searching = false
    private(set) var found: String?
    /// A search ended with nothing found.
    private(set) var missed = false
    /// "Not Now": the one found is not used, and no address is asked for.
    private(set) var declined = false
    private var lookedFrom: Set<String>?

    /// Whether to look now, beside the servers signed in to (`servers`, by tag).
    mutating func begin(beside servers: Set<String>, connected: Bool) -> Bool {
        guard !connected, !searching, found == nil, lookedFrom != servers else { return false }
        lookedFrom = servers
        searching = true
        declined = false
        return true
    }

    /// The search ended at `hit`, or found nothing. True when it should start again: another server
    /// was signed in to meanwhile.
    mutating func end(_ hit: String?, beside servers: Set<String>, connected: Bool) -> Bool {
        searching = false
        found = connected ? nil : hit
        missed = found == nil
        return missed && !connected && lookedFrom != servers
    }

    mutating func decline() {
        found = nil
        missed = true
        declined = true
    }

    /// The one found is in use now.
    mutating func use() { found = nil }
}
