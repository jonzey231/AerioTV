import Combine
import Foundation

/// Signing in to Emby, step by step: type an address or use an Emby Connect code, then pick who is
/// watching. A password is sent once and never kept. The steps, the rules and the words are the
/// Android app's (feature/mediaserver/EmbyViewModel.kt). Servers on the home network are not looked
/// for here: Emby answers a broadcast, which iOS allows only with a multicast entitlement.
@MainActor
final class EmbySignInModel: ObservableObject {
    enum Step: Sendable, Equatable {
        /// Signed out, or signed in already.
        case idle
        case choosing
        case address
        case users(EmbyServer, [EmbyServerUser])
        /// `userName` is nil when the name has to be typed too.
        case password(EmbyServer, userName: String?)
        case code(String)
        case connectServers([EmbyConnectServer])
    }

    /// What this needs from the app.
    struct Host {
        var client: @MainActor () -> EmbyClient
        var connect: @MainActor () -> EmbyConnect
        /// Signed in: keep it. The model is idle again by then.
        var signedIn: @MainActor (EmbyServer, EmbySignIn) -> Void
        /// How long to wait before asking again whether the code was entered.
        var pause: @Sendable () async -> Void
    }

    /// How often to ask whether the code has been entered. Emby's clients set no interval.
    static let pollSeconds: UInt64 = 5

    @Published private(set) var step: Step = .idle
    @Published private(set) var busy = false
    @Published private(set) var error: String?

    private let host: Host
    private(set) var job: Task<Void, Never>?
    private var account: EmbyConnectAccount?

    init(_ host: Host) { self.host = host }

    func start() { show(.choosing) }
    func typeAddress() { show(.address) }

    func submitAddress(_ typed: String) {
        run { [self] in
            let found = await host.client().server(at: typed)
            guard !Task.isCancelled else { return }
            guard let server = found else { return fail(EmbyCopy.noServer) }
            // A server that hides its user list still signs in by name.
            let users = await host.client().publicUsers(server.address) ?? []
            if !Task.isCancelled { settle(users.isEmpty ? .password(server, userName: nil) : .users(server, users)) }
        }
    }

    /// A user with no password signs in at once; otherwise the password is asked for.
    func pick(_ server: EmbyServer, _ user: EmbyServerUser) {
        if user.hasPassword { show(.password(server, userName: user.name)) } else { signIn(server, userName: user.name, password: "") }
    }

    func anotherUser(_ server: EmbyServer) { show(.password(server, userName: nil)) }

    func signIn(_ server: EmbyServer, userName: String, password: String) {
        let name = userName.trimmingCharacters(in: .whitespacesAndNewlines)
        run { [self] in
            guard !name.isEmpty else { return fail(EmbyCopy.enterName) }
            let answer = await host.client().signIn(server.address, userName: name, password: password)
            guard !Task.isCancelled else { return }
            guard let answer else { return fail(EmbyCopy.refused) }
            finish(server, answer)
        }
    }

    // MARK: Emby Connect

    /// Shows a code, then waits for it to be entered.
    func startConnect() {
        run { [self] in
            let connect = host.connect()
            let pin = await connect.createPin()
            guard !Task.isCancelled else { return }
            guard let pin else { return fail(EmbyCopy.noConnect) }
            settle(.code(pin.code))
            await wait(for: pin, connect)
        }
    }

    private func wait(for pin: EmbyPin, _ connect: EmbyConnect) async {
        waiting: while true {
            await host.pause()
            if Task.isCancelled { return }
            let state = await connect.check(pin)
            if Task.isCancelled { return }
            switch state {
            case .confirmed: break waiting
            case .expired: return fail(EmbyCopy.expired)
            // No answer: keep waiting; the person may still be typing it in.
            case .waiting, nil: continue
            }
        }
        busy = true
        let signedIn = await connect.account(pin)
        guard !Task.isCancelled else { return }
        guard let signedIn else { return fail(EmbyCopy.connectUnfinished) }
        account = signedIn
        let servers = await connect.servers(signedIn)
        guard !Task.isCancelled else { return }
        guard let servers else { return fail(EmbyCopy.noServerList) }
        switch servers.count {
        case 0: fail(EmbyCopy.noServers)
        case 1: await join(servers[0])
        default: settle(.connectServers(servers))
        }
    }

    func pickConnectServer(_ server: EmbyConnectServer) { run { [self] in await join(server) } }

    private func join(_ server: EmbyConnectServer) async {
        guard let account else { return fail(EmbyCopy.startAgain) }
        let joined = await host.client().join(server, account: account)
        guard !Task.isCancelled else { return }
        guard let joined else { return fail(EmbyCopy.unreachable(server.name)) }
        finish(joined.server, joined.signIn)
    }

    // MARK: Moving between steps

    /// Leaves the sign-in, and stops waiting for a code.
    func cancel() {
        account = nil
        show(.idle)
    }

    private func finish(_ server: EmbyServer, _ signIn: EmbySignIn) {
        account = nil
        settle(.idle)
        host.signedIn(server, signIn)
    }

    private func show(_ next: Step) {
        job?.cancel()
        job = nil
        settle(next)
    }

    private func settle(_ next: Step) {
        step = next
        busy = false
        error = nil
    }

    private func fail(_ message: String) {
        busy = false
        error = message
    }

    private func run(_ work: @escaping @MainActor () async -> Void) {
        job?.cancel()
        busy = true
        error = nil
        job = Task { await work() }
    }
}

/// The words of the Emby sign-in, the same in every AerioTV app.
enum EmbyCopy {
    static let signIn = "Sign In to Emby"
    static let connectSignIn = "Sign In with Emby Connect"
    static let enterAddress = "Enter Server Address"
    static let noServer = "No Emby server answered at that address. Check it and try again."
    static let enterName = "Enter a user name."
    static let refused = "Emby did not accept that name and password. Check them and try again."
    static let noConnect = "Could not reach Emby Connect. Check the connection and try again."
    static let expired = "That code expired. Start again for a new one."
    static let connectUnfinished = "Emby Connect did not finish signing in. Try again."
    static let noServerList = "Could not get your servers from Emby Connect."
    static let noServers = "This Emby Connect account has no server it can use."
    static let startAgain = "Start again for a new code."
    static func unreachable(_ server: String) -> String { "Could not reach \(server). Check that it is on, then try again." }

    static func user(_ user: EmbyServerUser) -> String { user.hasPassword ? "Password needed" : "No password" }

    /// What the page says under a step, or nil.
    static func hint(_ step: EmbySignInModel.Step, signedIn: Bool) -> String? {
        switch step {
        case .idle: return signedIn ? nil : "Browse and play your Emby libraries in AerioTV."
        case .choosing: return "Emby Connect finds your servers through your emby.media account, including servers away from home."
        case .address: return "For example 192.168.1.20 or https://emby.example.com. Port 8096 is used when none is given."
        case .users: return "A user with no password signs in at once. Otherwise the password is asked for once and never kept."
        case .password: return "The password is sent to your server once and never kept."
        case .code: return "On a phone or computer, go to \(EmbyConnect.pinPage) and enter this code."
        case .connectServers: return nil
        }
    }
}
