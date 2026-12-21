import SwiftUI
import CoreImage

/// The optional last step of first-run setup: signing in to media servers, as many as the home has,
/// then the request server found for the user. Skip for Now is always there. Wording in
/// `MediaSetupCopy`, rules in `MediaSetupRules`.
struct MediaServerSetupStepView: View {
    let playlistId: String?
    let onDone: () -> Void

    @ObservedObject private var m = MediaServerManager.shared
    @State private var phase: Phase = .intro
    @State private var search = RequestSearch()
    @State private var address = ""
    @State private var connecting = false

    @StateObject private var emby = MediaServerManager.shared.signInModel(.emby)
    @StateObject private var jellyfin = MediaServerManager.shared.signInModel(.jellyfin)
    /// Held only while its field is on screen; never saved or logged.
    @State private var password = ""
    @FocusState private var focus: Focus?

    private enum Phase: Equatable { case intro, signingIn, user(ServerKind), result }
    private enum Focus { case done, use, password }

    private var tv: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }

    var body: some View {
        SyncStepFrame {
            VStack(spacing: tv ? 20 : 12) {
                switch phase {
                case .intro: intro
                case .signingIn: signingIn
                case .user(let kind): userSignIn(kind == .jellyfin ? jellyfin : emby)
                case .result: result
                }
                if let text = m.message { warning(text) }
            }
            .onboardingPadWidth(560, other: tv ? 900 : 520)
        }
        .navigationBarHidden(true)
        .onChange(of: m.setUpTags) { old, new in
            if !Set(new).subtracting(old).isEmpty { toResult() }
        }
        .onChange(of: emby.step) { _, step in if step == .idle { left(.emby) } }
        .onChange(of: jellyfin.step) { _, step in if step == .idle { left(.jellyfin) } }
        // Leaving the step stops waiting for a code. Not the sign-in's own rows: they scroll.
        .onDisappear {
            emby.leave()
            jellyfin.leave()
        }
    }

    // MARK: Intro

    @ViewBuilder private var intro: some View {
        heading(m.needsSignInToFinish ? MediaSetupCopy.finishTitle(server: m.config.plexServerName) : MediaSetupCopy.title)
        if !m.needsSignInToFinish { caption(MediaSetupCopy.body) }
        SyncStepPrimaryButton(title: MediaSetupCopy.signIn, busy: m.isSigningIn) { signIn(.plex) }
            .padding(.top, 8)
        // Finishing what another device set up needs that server's sign-in.
        if !m.needsSignInToFinish {
            ForEach(ServerKind.userKinds, id: \.self) { kind in
                SyncStepSecondaryButton(title: ServerSignInCopy.signIn(kind)) { signIn(kind) }
            }
        }
        SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        // The words above already say so when nothing is waiting to be finished.
        if m.needsSignInToFinish { caption(MediaSetupCopy.laterHint) }
    }

    // MARK: Emby and Jellyfin

    /// The same steps as in Settings.
    @ViewBuilder private func userSignIn(_ model: ServerSignInModel) -> some View {
        heading(ServerSignInCopy.signIn(model.kind))
        if let hint = model.hint(signedIn: false) { caption(hint) }
        ServerSignInRows(model: model) { title, action in SyncStepSecondaryButton(title: title, action: action) }
            #if os(iOS)
            .textFieldStyle(.roundedBorder)
            #endif
        if let text = model.error { warning(text) }
        SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
    }

    // MARK: Sign-in code and server pick

    @ViewBuilder private var signingIn: some View {
        if !m.serversToPick.isEmpty {
            heading(MediaSetupCopy.pickServer)
            ForEach(m.serversToPick, id: \.id) { server in
                SyncStepSecondaryButton(title: server.name) { Task { await m.chooseServer(server) } }
            }
        } else if let pin = m.pin {
            heading(MediaSetupCopy.signIn)
            HStack(spacing: 40) {
                if tv, let qr = Self.qr("https://plex.tv/link") {
                    // The QR opens the page the code is typed into; the code is not in the link.
                    Image(uiImage: qr).interpolation(.none).resizable().frame(width: 220, height: 220)
                        .accessibilityLabel("QR code for plex.tv/link")
                }
                VStack(spacing: 10) {
                    caption(tv ? MediaSetupCopy.codeLeadQr : MediaSetupCopy.codeLead)
                    Text(pin.code)
                        .font(.system(size: tv ? 64 : 44, weight: .bold, design: .monospaced))
                        .foregroundColor(.textPrimary)
                        .accessibilityLabel(pin.code.map(String.init).joined(separator: " "))
                    caption(MediaSetupCopy.waiting)
                }
            }
            SyncStepSecondaryButton(title: MediaSetupCopy.cancel) {
                m.cancelPlexSignIn()
                back()
            }
        } else if m.isSigningIn || (m.plexSignedIn && m.message == nil) {
            ProgressView().tint(.accentPrimary)
        } else if m.plexSignedIn {
            // Signed in, but no server could be used: the message says why.
            SyncStepPrimaryButton(title: MediaSetupCopy.tryAgain) { Task { await m.changeServer() } }
            backButton
            SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        } else {
            // The code expired or Plex could not be reached: the message says which.
            SyncStepPrimaryButton(title: MediaSetupCopy.signIn) { m.beginPlexSignIn() }
            backButton
            SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        }
    }

    /// Back to what is set up already, when Plex was to be added to it.
    @ViewBuilder private var backButton: some View {
        if m.serverConnected { SyncStepSecondaryButton(title: MediaSetupCopy.cancel) { back() } }
    }

    // MARK: Result

    @ViewBuilder private var result: some View {
        heading(MediaSetupCopy.doneTitle)
        ForEach(ServerKind.allCases.filter { m.connected($0) }, id: \.self) { kind in
            caption(MediaSetupCopy.serverLine(kind, serverName(kind)))
        }
        moreServers
        if MediaSetupRules.asksSameAccount(adultProfiles: adultProfiles) {
            caption(MediaSetupCopy.sameAccountQuestion(others: m.othersConnected)).padding(.top, 8)
            HStack(spacing: 16) {
                OnboardingPillButton(title: MediaSetupCopy.sameAccount, filled: !m.perProfile) { m.setPerProfile(false) }
                OnboardingPillButton(title: MediaSetupCopy.ownAccounts, filled: m.perProfile) { m.setPerProfile(true) }
            }
        }
        requestPart
        SyncStepPrimaryButton(title: MediaSetupCopy.done) { onDone() }
            .focused($focus, equals: .done)
            .padding(.top, 8)
            .onAppear { aim() }
            .onChange(of: firstFocus) { _, _ in aim() }
    }

    /// Where the remote starts on a TV: on a request server to accept, or its password, else on
    /// Done; never on the buttons for more servers above them. A phone's keyboard stays down.
    private var firstFocus: Focus {
        guard requestAddress != nil else { return .done }
        return m.seerrPasswordKind == nil ? .use : .password
    }

    private func aim() {
        #if os(tvOS)
        // Once the row is there to take it.
        Task { @MainActor in focus = firstFocus }
        #endif
    }

    private func serverName(_ kind: ServerKind) -> String {
        (kind == .plex ? m.config.plexServerName : m.config[kind].serverName) ?? "Server"
    }

    /// A button for each server not signed in to: side by side on a TV, where height is short.
    @ViewBuilder private var moreServers: some View {
        let missing = ServerKind.allCases.filter { !m.connected($0) }
        let buttons = ForEach(missing, id: \.self) { kind in
            SyncStepSecondaryButton(title: MediaSetupCopy.signInAlso(kind)) { signIn(kind) }
        }
        if tv { HStack(spacing: 16) { buttons } } else { buttons }
    }

    /// The request server found, or the one connected here whose sign-in still needs a password.
    private var requestAddress: String? {
        m.config.seerrConnected ? (m.seerrNeedsPassword ? m.config.seerrURL : nil) : search.found
    }

    @ViewBuilder private var requestPart: some View {
        if let address = requestAddress {
            caption(MediaSetupCopy.foundLine(address))
            passwordField
            HStack(spacing: 16) {
                OnboardingPillButton(title: connecting ? MediaSetupCopy.connecting : MediaSetupCopy.useIt, filled: true) { connect(address) }
                    .focused($focus, equals: .use)
                if !m.config.seerrConnected { OnboardingPillButton(title: MediaSetupCopy.notNow) { search.decline() } }
            }
        } else if m.config.seerrConnected {
            caption(MediaSetupCopy.requestsOn(m.config.seerrKind.flatMap { ServerKind(rawValue: $0) } ?? .plex))
        } else if search.searching {
            HStack(spacing: 10) {
                ProgressView().tint(.accentPrimary)
                caption(MediaSetupCopy.looking)
            }
        } else if search.missed {
            if tv {
                caption(MediaSetupCopy.notFoundTV)
            } else if !search.declined {
                caption(MediaSetupCopy.notFoundPhone)
                #if os(iOS)
                TextField(MediaSetupCopy.addressLabel, text: $address)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .textFieldStyle(.roundedBorder)
                #endif
                passwordField
                if !address.trimmingCharacters(in: .whitespaces).isEmpty {
                    OnboardingPillButton(title: connecting ? MediaSetupCopy.connecting : MediaSetupCopy.connect) { connect(address) }
                }
            }
        }
    }

    /// For a request server signed in to with an account other than Plex's.
    @ViewBuilder private var passwordField: some View {
        if let kind = m.seerrPasswordKind {
            caption(MediaSetupCopy.passwordNote(kind))
            SecureField(MediaSetupCopy.password(kind), text: $password)
                .focused($focus, equals: .password)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
        }
    }

    // MARK: Actions

    private func signIn(_ kind: ServerKind) {
        m.message = nil
        switch kind {
        case .plex:
            m.beginPlexSignIn()
            phase = .signingIn
        case .emby, .jellyfin:
            (kind == .jellyfin ? jellyfin : emby).start()
            phase = .user(kind)
        }
    }

    /// A sign-in was cancelled: back to what is set up, or to the start.
    private func back() { phase = m.serverConnected ? .result : .intro }

    private func left(_ kind: ServerKind) {
        if phase == .user(kind), !m.connected(kind) { back() }
    }

    private func skip() {
        m.cancelPlexSignIn()
        debugLog("[MEDIA] setup step skipped")
        onDone()
    }

    private func toResult() {
        phase = .result
        lookForRequests()
    }

    private func lookForRequests() {
        guard search.begin(beside: Set(m.setUpTags), connected: m.config.seerrConnected) else { return }
        Task { @MainActor in
            // The synced address is applied by the sign-in itself when there is one.
            let list = MediaSetupRules.candidates(
                synced: SharedSetup.seerrURL(MediaSharedStore.stored()),
                plexConnections: m.config.plexConnections,
                dispatcharrURL: DsyncLocal.activeDispatcharrPlaylist()?.baseURL,
                addresses: m.userServerAddresses)
            let hit = await MediaRequestFinder(transport: m.transport).find(list)
            debugLog("[MEDIA] setup: request server \(hit == nil ? "not found" : "found") among \(list.count)")
            if search.end(hit, beside: Set(m.setUpTags), connected: m.config.seerrConnected) { lookForRequests() }
        }
    }

    private func connect(_ url: String) {
        guard !connecting else { return }
        connecting = true
        let typed = password
        password = ""
        Task { @MainActor in
            if m.seerrNeedsPassword {
                await m.renewSeerr(password: typed)
            } else {
                await m.connectSeerr(address: url, home: "", with: m.seerrPasswordKind ?? .plex, password: typed)
            }
            connecting = false
            if m.config.seerrConnected { search.use() }
        }
    }

    private var adultProfiles: Int {
        guard let playlistId else { return 0 }
        return ProfileManager.shared.profiles(playlistId).filter { $0.effectiveRole != .child }.count
    }

    // MARK: Pieces

    private func warning(_ text: String) -> some View {
        Text(text)
            .scaledFont(tv ? .system(size: 22) : .bodySmall)
            .foregroundColor(.orange)
            .multilineTextAlignment(.center)
    }

    private func heading(_ text: String) -> some View {
        Text(text)
            .scaledFont(tv ? .system(size: 38, weight: .semibold) : .headlineLarge)
            .foregroundColor(.textPrimary)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .scaledFont(tv ? .system(size: 24).subtext() : .bodyMedium.subtext())
            .foregroundColor(Color.contrastText(.textSecondary))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private static func qr(_ string: String) -> UIImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(string.utf8), forKey: "inputMessage")
        filter.setValue("H", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        guard let cg = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
