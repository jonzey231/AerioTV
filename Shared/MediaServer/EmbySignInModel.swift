import Foundation

/// Signing in to Emby: a typed address, or an Emby Connect code that finds the account's servers.
@MainActor
final class EmbySignInModel: ServerSignInModel {
    /// What this needs from the app.
    struct Host {
        var client: @MainActor () -> EmbyClient
        var connect: @MainActor () -> EmbyConnect
        /// Signed in: keep it.
        var signedIn: @MainActor (UserServer, UserSignIn) -> Void
        /// How long to wait before asking again whether the code was entered.
        var pause: @Sendable () async -> Void
    }

    private let host: Host
    private var account: EmbyConnectAccount?

    init(_ host: Host) {
        self.host = host
        super.init(.emby, client: { host.client() }, signedIn: host.signedIn)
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
        working()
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
        guard let joined else { return fail(ServerSignInCopy.unreachable(server.name)) }
        finish(joined.server, joined.signIn)
    }

    // MARK: Moving between steps

    override func cancel() {
        account = nil
        super.cancel()
    }

    override func finish(_ server: UserServer, _ signIn: UserSignIn) {
        account = nil
        super.finish(server, signIn)
    }
}

/// The words only Emby's sign-in has, the same in every AerioTV app.
enum EmbyCopy {
    static let connectSignIn = "Sign In with Emby Connect"
    static let noConnect = "Could not reach Emby Connect. Check the connection and try again."
    static let expired = "That code expired. Start again for a new one."
    static let connectUnfinished = "Emby Connect did not finish signing in. Try again."
    static let noServerList = "Could not get your servers from Emby Connect."
    static let noServers = "This Emby Connect account has no server it can use."
    static let startAgain = "Start again for a new code."
    static let connectHint = "Emby Connect finds your servers through your emby.media account, including servers away from home."
    static let codeHint = "On a phone or computer, go to \(EmbyConnect.pinPage) and enter this code."
}
