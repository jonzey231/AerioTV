import SwiftUI
import CoreImage

/// The optional last step of first-run setup: one Plex or Emby sign-in, then the request server found
/// for the user. Skip for Now is always there. Wording in `MediaSetupCopy`, rules in `MediaSetupRules`.
struct MediaServerSetupStepView: View {
    let playlistId: String?
    let onDone: () -> Void

    @ObservedObject private var m = MediaServerManager.shared
    @State private var phase: Phase = .intro
    @State private var finding = false
    @State private var found: String?
    @State private var searched = false
    @State private var address = ""
    @State private var connecting = false

    @StateObject private var emby = MediaServerManager.shared.embySignInModel()
    /// Held only while its field is on screen; never saved or logged.
    @State private var embyPassword = ""

    private enum Phase { case intro, signingIn, emby, result }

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
                case .emby: embySignIn
                case .result: result
                }
                if let text = m.message {
                    Text(text)
                        .scaledFont(tv ? .system(size: 22) : .bodySmall)
                        .foregroundColor(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            .onboardingPadWidth(560, other: tv ? 900 : 520)
        }
        .navigationBarHidden(true)
        .onChange(of: m.serverConnected) { _, connected in
            if connected && phase != .result { toResult() }
        }
    }

    // MARK: Intro

    @ViewBuilder private var intro: some View {
        heading(m.needsSignInToFinish ? MediaSetupCopy.finishTitle(server: m.config.plexServerName) : MediaSetupCopy.title)
        if !m.needsSignInToFinish { caption(MediaSetupCopy.body) }
        SyncStepPrimaryButton(title: MediaSetupCopy.signIn, busy: m.isSigningIn) {
            m.beginPlexSignIn()
            phase = .signingIn
        }
        .padding(.top, 8)
        // Finishing what another device set up needs that server's sign-in.
        if !m.needsSignInToFinish {
            SyncStepSecondaryButton(title: EmbyCopy.signIn) {
                emby.start()
                phase = .emby
            }
        }
        SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        // The words above already say so when nothing is waiting to be finished.
        if m.needsSignInToFinish { caption(MediaSetupCopy.laterHint) }
    }

    // MARK: Emby

    /// The same steps as in Settings.
    @ViewBuilder private var embySignIn: some View {
        heading(EmbyCopy.signIn)
        if let hint = EmbyCopy.hint(emby.step, signedIn: m.embyConnected) { caption(hint) }
        EmbySignInRows(model: emby) { title, action in SyncStepSecondaryButton(title: title, action: action) }
            #if os(iOS)
            .textFieldStyle(.roundedBorder)
            #endif
        if let text = emby.error {
            Text(text)
                .scaledFont(tv ? .system(size: 22) : .bodySmall)
                .foregroundColor(.orange)
                .multilineTextAlignment(.center)
        }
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
                phase = .intro
            }
        } else if m.isSigningIn || (m.plexSignedIn && m.message == nil) {
            ProgressView().tint(.accentPrimary)
        } else if m.plexSignedIn {
            // Signed in, but no server could be used: the message says why.
            SyncStepPrimaryButton(title: MediaSetupCopy.tryAgain) { Task { await m.changeServer() } }
            SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        } else {
            // The code expired or Plex could not be reached: the message says which.
            SyncStepPrimaryButton(title: MediaSetupCopy.signIn) { m.beginPlexSignIn() }
            SyncStepSecondaryButton(title: MediaSetupCopy.skip) { skip() }
        }
    }

    // MARK: Result

    @ViewBuilder private var result: some View {
        heading(MediaSetupCopy.doneTitle)
        if m.embyConnected, let name = m.config.embyServerName { caption(MediaSetupCopy.embyLine(name)) }
        if let name = m.config.plexServerName { caption(MediaSetupCopy.plexLine(name)) }
        requestPart
        if m.plexConnected, MediaSetupRules.asksSameAccount(adultProfiles: adultProfiles) {
            caption(MediaSetupCopy.sameAccountQuestion).padding(.top, 8)
            HStack(spacing: 16) {
                OnboardingPillButton(title: MediaSetupCopy.sameAccount, filled: !m.perProfile) { m.setPerProfile(false) }
                OnboardingPillButton(title: MediaSetupCopy.ownAccounts, filled: m.perProfile) { m.setPerProfile(true) }
            }
        }
        SyncStepPrimaryButton(title: MediaSetupCopy.done) { onDone() }
            .padding(.top, 8)
    }

    @ViewBuilder private var requestPart: some View {
        if m.config.seerrConnected {
            caption(MediaSetupCopy.foundLine(m.config.seerrURL ?? ""))
        } else if finding {
            HStack(spacing: 10) {
                ProgressView().tint(.accentPrimary)
                caption(MediaSetupCopy.looking)
            }
        } else if let found {
            caption(MediaSetupCopy.foundLine(found))
            embyPasswordField
            HStack(spacing: 16) {
                OnboardingPillButton(title: connecting ? MediaSetupCopy.connecting : MediaSetupCopy.useIt, filled: true) { connect(found) }
                OnboardingPillButton(title: MediaSetupCopy.notNow) { self.found = nil; searched = true; dismissedFound = true }
            }
        } else if searched {
            if tv {
                caption(MediaSetupCopy.notFoundTV)
            } else if !dismissedFound {
                caption(MediaSetupCopy.notFoundPhone)
                #if os(iOS)
                TextField(MediaSetupCopy.addressLabel, text: $address)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    .textFieldStyle(.roundedBorder)
                #endif
                embyPasswordField
                if !address.trimmingCharacters(in: .whitespaces).isEmpty {
                    OnboardingPillButton(title: connecting ? MediaSetupCopy.connecting : MediaSetupCopy.connect) { connect(address) }
                }
            }
        }
    }

    /// With only Emby signed in to, the request server is signed in to with that account.
    @ViewBuilder private var embyPasswordField: some View {
        if m.seerrAsksForEmby {
            SecureField("Emby Password", text: $embyPassword)
                #if os(iOS)
                .textFieldStyle(.roundedBorder)
                #endif
        }
    }

    @State private var dismissedFound = false

    // MARK: Actions

    private func skip() {
        m.cancelPlexSignIn()
        emby.cancel()
        debugLog("[MEDIA] setup step skipped")
        onDone()
    }

    private func toResult() {
        phase = .result
        guard !m.config.seerrConnected, !finding, !searched else { return }
        finding = true
        Task { @MainActor in
            // The synced address is applied by the sign-in itself when there is one.
            let list = MediaSetupRules.candidates(
                synced: SharedSetup.seerrURL(MediaSharedStore.stored()),
                plexConnections: m.config.plexConnections,
                dispatcharrURL: DsyncLocal.activeDispatcharrPlaylist()?.baseURL,
                embyAddress: m.embyAddress)
            let hit = await MediaRequestFinder(transport: m.transport).find(list)
            debugLog("[MEDIA] setup: request server \(hit == nil ? "not found" : "found") among \(list.count)")
            found = m.config.seerrConnected ? nil : hit
            finding = false
            searched = true
        }
    }

    private func connect(_ url: String) {
        guard !connecting else { return }
        connecting = true
        let password = m.seerrAsksForEmby ? embyPassword : nil
        embyPassword = ""
        Task { @MainActor in
            await m.connectSeerr(address: url, home: "", embyPassword: password)
            connecting = false
            if m.config.seerrConnected { found = nil }
        }
    }

    private var adultProfiles: Int {
        guard let playlistId else { return 0 }
        return ProfileManager.shared.profiles(playlistId).filter { $0.effectiveRole != .child }.count
    }

    // MARK: Pieces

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
