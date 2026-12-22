import Combine
import Foundation

/// Signing in to a server with its own users, step by step: its address, then who is watching. What
/// Emby and Jellyfin share; each one's own model adds its sign-in by code. A password is sent once
/// and never kept. The steps, the rules and the words are the Android app's
/// (feature/mediaserver/EmbyViewModel.kt, JellyfinViewModel.kt). Servers on the home network are not
/// looked for here: both kinds answer a broadcast, which iOS allows only with a multicast entitlement.
@MainActor
class ServerSignInModel: ObservableObject {
    enum Step: Sendable, Equatable {
        /// Signed out, or signed in already.
        case idle
        case choosing
        case address
        case users(UserServer, [ServerUser])
        /// `userName` is nil when the name has to be typed too.
        case password(UserServer, userName: String?)
        /// An Emby Connect code to enter at emby.media/pin.
        case code(String)
        case connectServers([EmbyConnectServer])
        /// A Quick Connect code to approve in another Jellyfin app.
        case quickCode(UserServer, String)
    }

    /// How often to ask whether a code has been entered. Neither kind's own apps set an interval.
    nonisolated static let pollSeconds: UInt64 = 5

    let kind: ServerKind
    @Published private(set) var step: Step = .idle
    @Published private(set) var busy = false
    @Published private(set) var error: String?
    private(set) var job: Task<Void, Never>?

    private let client: @MainActor () -> any UserServerClient
    private let signedIn: @MainActor (UserServer, UserSignIn) -> Void

    /// `signedIn` keeps the sign-in; the model is idle again by then.
    init(_ kind: ServerKind, client: @escaping @MainActor () -> any UserServerClient,
         signedIn: @escaping @MainActor (UserServer, UserSignIn) -> Void) {
        self.kind = kind
        self.client = client
        self.signedIn = signedIn
    }

    func start() { show(.choosing) }
    func typeAddress() { show(.address) }

    func submitAddress(_ typed: String) {
        run { [self] in
            let found = await client().server(at: typed)
            guard !Task.isCancelled else { return }
            guard let server = found else { return fail(ServerSignInCopy.noServer(kind, typed: typed)) }
            await reached(server)
        }
    }

    /// The server answered at the address typed: ask who is watching.
    func reached(_ server: UserServer) async { await askWho(server) }

    /// The server's users to pick from. A server that hides them still signs in by name, and one
    /// that did not say is taken as hiding them. `note` stays on the page as its message.
    func askWho(_ server: UserServer, note: String? = nil) async {
        let users = await client().publicUsers(server.address)
        if !Task.isCancelled { showUsers(server, users ?? [], note: note) }
    }

    func showUsers(_ server: UserServer, _ users: [ServerUser], note: String? = nil) {
        settle(users.isEmpty ? .password(server, userName: nil) : .users(server, users))
        error = note
    }

    /// A user with no password signs in at once; otherwise the password is asked for.
    func pick(_ server: UserServer, _ user: ServerUser) {
        if user.hasPassword { show(.password(server, userName: user.name)) } else { signIn(server, userName: user.name, password: "") }
    }

    func anotherUser(_ server: UserServer) { show(.password(server, userName: nil)) }

    func signIn(_ server: UserServer, userName: String, password: String) {
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        run { [self] in
            guard !name.isEmpty else { return fail(ServerSignInCopy.enterName) }
            let answer = await client().signIn(server.address, userName: name, password: password)
            guard !Task.isCancelled else { return }
            guard let answer else { return fail(ServerSignInCopy.refused(kind)) }
            finish(server, answer)
        }
    }

    // MARK: Moving between steps

    /// Leaves the sign-in, and stops waiting for a code.
    func cancel() { show(.idle) }

    /// The page went away: nothing goes on asking a server behind it. Only the page calls this, not
    /// the sign-in's own rows, which also go away when scrolled out of view.
    func leave() {
        switch step {
        case .code, .quickCode: cancel()
        default: if busy { cancel() }
        }
    }

    /// What the page says under a step, or nil.
    func hint(signedIn: Bool) -> String? { ServerSignInCopy.hint(step, kind, signedIn: signedIn) }

    func finish(_ server: UserServer, _ signIn: UserSignIn) {
        settle(.idle)
        signedIn(server, signIn)
    }

    func show(_ next: Step) {
        job?.cancel()
        job = nil
        settle(next)
    }

    func settle(_ next: Step) {
        step = next
        busy = false
        error = nil
    }

    func fail(_ message: String) {
        busy = false
        error = message
    }

    func working() { busy = true }

    func run(_ work: @escaping @MainActor () async -> Void) {
        job?.cancel()
        working()
        error = nil
        job = Task { await work() }
    }
}

/// The words every such sign-in shares, the same in every AerioTV app.
enum ServerSignInCopy {
    static func signIn(_ kind: ServerKind) -> String { "Sign In to \(kind.label)" }
    static let enterAddress = "Enter Server Address"
    static let enterName = "Enter a user name."
    /// An internet address typed without http:// or https:// is tried with https only, so the
    /// password never goes out readable: say how to reach a server that has only http.
    static func noServer(_ kind: ServerKind, typed: String = "") -> String {
        let triedHTTPS = !typed.contains("://") && (ServerAddress.normalize(typed)?.hasPrefix("https://") ?? false)
        return "No \(kind.label) server answered at that address. "
            + (triedHTTPS ? "It was tried with https; if the server uses plain http, type http:// in front of it." : "Check it and try again.")
    }
    static func refused(_ kind: ServerKind) -> String { "\(kind.label) did not accept that name and password. Check them and try again." }
    static func unreachable(_ server: String) -> String { "Could not reach \(server). Check that it is on, then try again." }
    static func user(_ user: ServerUser) -> String { user.hasPassword ? "Password needed" : "No password" }

    static func hint(_ step: ServerSignInModel.Step, _ kind: ServerKind, signedIn: Bool) -> String? {
        switch step {
        case .idle: return signedIn ? nil : "Browse and play your \(kind.label) libraries in AerioTV."
        case .choosing: return EmbyCopy.connectHint
        case .address: return "For example 192.168.1.20 or https://\(kind.id).example.com. Port 8096 is used when none is given."
        case .users: return "A user with no password signs in at once. Otherwise the password is asked for once and never kept."
        case .password: return "The password is sent to your server once and never kept."
        case .code: return EmbyCopy.codeHint
        case .quickCode: return JellyfinCopy.codeHint
        case .connectServers: return nil
        }
    }
}
