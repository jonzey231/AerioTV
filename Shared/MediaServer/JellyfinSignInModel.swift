import Foundation

/// Signing in to Jellyfin: a server that offers Quick Connect shows a code to approve in another
/// Jellyfin app, so nothing has to be typed here; any other asks who is watching.
@MainActor
final class JellyfinSignInModel: ServerSignInModel {
    /// What this needs from the app.
    struct Host {
        var client: @MainActor () -> JellyfinClient
        /// Signed in: keep it.
        var signedIn: @MainActor (UserServer, UserSignIn) -> Void
        /// How long to wait before asking again whether the code was approved.
        var pause: @Sendable () async -> Void
    }

    /// Codes shown one after another before a forgotten screen stops asking for more.
    static let maxCodes = 3

    private let host: Host

    init(_ host: Host) {
        self.host = host
        super.init(.jellyfin, client: { host.client() }, signedIn: host.signedIn)
    }

    /// There is only one way to find a server here, so its address is asked for at once.
    override func start() { show(.address) }

    override func reached(_ server: UserServer) async {
        let client = host.client()
        var code: JellyfinCode?
        if await client.quickConnectOffered(server.address) == true, !Task.isCancelled { code = await client.newCode(server.address) }
        guard !Task.isCancelled else { return }
        if let code { return await wait(for: code, server) }
        let users = await client.publicUsers(server.address)
        guard !Task.isCancelled else { return }
        guard let users else { return fail(ServerSignInCopy.unreachable(server.name)) }
        showUsers(server, users)
    }

    private func wait(for first: JellyfinCode, _ server: UserServer) async {
        let client = host.client()
        var code = first
        var codes = 1
        settle(.quickCode(server, code.shown))
        waiting: while true {
            await host.pause()
            if Task.isCancelled { return }
            let state = await client.codeState(server.address, code)
            if Task.isCancelled { return }
            switch state {
            case .approved: break waiting
            // No answer: keep waiting; the person may still be typing it in.
            case .waiting, .unreachable: continue
            case .gone:
                // Expired, or the server restarted: a new code takes its place.
                guard codes < Self.maxCodes else { return await askWho(server, note: JellyfinCopy.expired) }
                codes += 1
                let next = await client.newCode(server.address)
                if Task.isCancelled { return }
                guard let next else { return await askWho(server) }
                code = next
                settle(.quickCode(server, code.shown))
            }
        }
        working()
        let answer = await client.signIn(server.address, code: code)
        guard !Task.isCancelled else { return }
        // The code is used up, so there is nothing left on that step to try again with.
        guard let answer else { return await askWho(server, note: JellyfinCopy.unfinished) }
        finish(server, answer)
    }

    /// "Use a Password Instead": the code on screen is dropped.
    func usePassword(_ server: UserServer) { run { [self] in await askWho(server) } }
}

/// The words only Jellyfin's sign-in has, the same in every AerioTV app.
enum JellyfinCopy {
    static let usePassword = "Use a Password Instead"
    static let expired = "That code expired. Sign in with a password, or start again for a new code."
    static let unfinished = "Jellyfin did not finish signing in with that code. Sign in with a password instead."
    static let codeHint = "In a Jellyfin app you are signed in to, open Quick Connect from your user menu and enter this code."
}
