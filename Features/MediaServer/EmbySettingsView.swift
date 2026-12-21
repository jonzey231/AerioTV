import SwiftUI

/// The rows of each step of an Emby sign-in: a typed address or an Emby Connect code, then who is
/// watching. Used by Settings and by first-run setup, which gives the buttons its own look.
struct EmbySignInRows<Action: View>: View {
    @ObservedObject var model: EmbySignInModel
    @ViewBuilder let button: (_ title: String, _ action: @escaping () -> Void) -> Action

    @State private var address = ""
    @State private var userName = ""
    /// Held only while its step is on screen; never saved or logged.
    @State private var password = ""

    var body: some View {
        Group {
            switch model.step {
            case .idle:
                button(EmbyCopy.signIn) { model.start() }
            case .choosing:
                button(EmbyCopy.connectSignIn) { model.startConnect() }.disabled(model.busy)
                button(EmbyCopy.enterAddress) { model.typeAddress() }
            case .address:
                TextField("Server Address", text: $address, prompt: Text("http://192.168.1.20:8096"))
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                button(model.busy ? "Connecting" : "Connect") { model.submitAddress(address) }.disabled(model.busy)
            case .users(let server, let users):
                ForEach(users, id: \.id) { user in
                    button("\(user.name) (\(EmbyCopy.user(user)))") { model.pick(server, user) }.disabled(model.busy)
                }
                button("Another User") { model.anotherUser(server) }
            case .password(let server, let known):
                if let known {
                    HStack {
                        Text("User")
                        Spacer()
                        Text(known).foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    TextField("User Name", text: $userName)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                SecureField("Password", text: $password)
                button(model.busy ? "Signing In" : "Sign In") {
                    model.signIn(server, userName: known ?? userName, password: password)
                    password = ""
                }
                .disabled(model.busy)
            case .code(let code):
                Text(code)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .accessibilityLabel(code.map(String.init).joined(separator: " "))
            case .connectServers(let servers):
                ForEach(servers, id: \.id) { server in
                    button(server.name) { model.pickConnectServer(server) }.disabled(model.busy)
                }
            }
            if model.step != .idle { button("Cancel") { model.cancel() } }
        }
        .onChange(of: model.step) { _, _ in password = "" }
        // Leaving the page stops waiting for a code.
        .onDisappear { if case .code = model.step { model.cancel() } }
    }
}

/// The Emby part of Settings > Media Server, below Plex's: sign in, then the server and its libraries.
struct EmbySettingsSections: View {
    @ObservedObject private var m = MediaServerManager.shared
    @StateObject private var model = MediaServerManager.shared.embySignInModel()
    @State private var confirmSignOut = false
    @State private var reconnecting = false

    var body: some View {
        Section {
            if model.step == .idle && m.embyConnected {
                MSInfoRow(title: "Signed in as", value: m.config.embyUserName ?? "Emby")
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    .confirmationDialog("Sign out of Emby?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { m.signOutEmby() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        if m.config.seerrViaEmby { Text("This also disconnects the request server on this device.") }
                    }
            } else {
                EmbySignInRows(model: model) { title, action in Button(title, action: action) }
            }
        } header: {
            Text("Emby")
        } footer: {
            if let text = model.error ?? EmbyCopy.hint(model.step, signedIn: m.embyConnected) { Text(text) }
        }
        if model.step == .idle && m.embyConnected {
            Section {
                MSInfoRow(title: m.config.embyServerName ?? "Server", value: m.embyRoute.map { PlexAccess.routeLabel($0) } ?? "")
                Button(reconnecting ? "Connecting" : "Reconnect") {
                    reconnecting = true
                    Task {
                        await m.reconnectEmby()
                        reconnecting = false
                    }
                }
                .disabled(reconnecting)
                Button("Change Server") { model.start() }
            } header: {
                Text("Emby Server")
            }
            if !m.embyLibraryChoices.isEmpty {
                Section {
                    ForEach(m.embyLibraryChoices) { lib in
                        Toggle(lib.title, isOn: Binding(
                            get: { m.config.embyLibraries.map { $0.contains(lib.key) } ?? true },
                            set: { on in
                                m.setEmbyLibraries(LibraryChoice.toggled(lib.key, on: on, chosen: m.config.embyLibraries,
                                                                         all: m.embyLibraryChoices.map(\.key)))
                            }))
                    }
                } header: {
                    Text("Emby Libraries")
                }
            }
        }
    }
}

/// A name and its value on one line of a settings list.
struct MSInfoRow: View {
    let title: String
    let value: String

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}
