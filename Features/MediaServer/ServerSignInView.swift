import SwiftUI

/// The rows of each step of a sign-in to a server with its own users: a typed address or a code,
/// then who is watching. Used by Settings and by first-run setup, which gives the buttons its own look.
struct ServerSignInRows<Action: View>: View {
    @ObservedObject var model: ServerSignInModel
    @ViewBuilder let button: (_ title: String, _ action: @escaping () -> Void) -> Action

    @State private var address = ""
    @State private var userName = ""
    /// Held only while its step is on screen; never saved or logged.
    @State private var password = ""

    var body: some View {
        Group {
            switch model.step {
            case .idle:
                button(ServerSignInCopy.signIn(model.kind)) { model.start() }
            case .choosing:
                button(EmbyCopy.connectSignIn) { (model as? EmbySignInModel)?.startConnect() }.disabled(model.busy)
                button(ServerSignInCopy.enterAddress) { model.typeAddress() }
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
                    button("\(user.name) (\(ServerSignInCopy.user(user)))") { model.pick(server, user) }.disabled(model.busy)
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
                codeText(code)
            case .quickCode(let server, let code):
                HStack {
                    Text("Server")
                    Spacer()
                    Text(server.name).foregroundStyle(.secondary).lineLimit(1)
                }
                codeText(code)
                button(JellyfinCopy.usePassword) { (model as? JellyfinSignInModel)?.usePassword(server) }.disabled(model.busy)
            case .connectServers(let servers):
                ForEach(servers, id: \.id) { server in
                    button(server.name) { (model as? EmbySignInModel)?.pickConnectServer(server) }.disabled(model.busy)
                }
            }
            if model.step != .idle { button("Cancel") { model.cancel() } }
        }
        .onChange(of: model.step) { _, _ in password = "" }
    }

    private func codeText(_ code: String) -> some View {
        Text(code)
            .font(.system(size: 44, weight: .bold, design: .monospaced))
            .accessibilityLabel(code.filter { $0 != " " }.map(String.init).joined(separator: " "))
    }
}

/// One such server's part of Settings > Media Server: sign in, then the server and its libraries.
/// The page holds `model` and tells it when the page goes away: these rows also go away when they
/// are only scrolled out of view, which must not drop a code someone is typing in elsewhere.
struct UserServerSections: View {
    let kind: ServerKind
    @ObservedObject var model: ServerSignInModel
    @ObservedObject private var m = MediaServerManager.shared
    @State private var confirmSignOut = false
    @State private var reconnecting = false

    init(_ model: ServerSignInModel) {
        kind = model.kind
        self.model = model
    }

    private var signedIn: Bool { m.connected(kind) }

    var body: some View {
        Section {
            if model.step == .idle && signedIn {
                MSInfoRow(title: "Signed in as", value: m.config[kind].userName ?? kind.label)
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
                    .confirmationDialog("Sign out of \(kind.label)?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                        Button("Sign Out", role: .destructive) { m.signOut(kind) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        if m.config.seerrVia(kind) { Text("This also disconnects the request server on this device.") }
                    }
            } else {
                ServerSignInRows(model: model) { title, action in Button(title, action: action) }
            }
        } header: {
            Text(kind.label)
        } footer: {
            if let text = model.error ?? model.hint(signedIn: signedIn) { Text(text) }
        }
        if model.step == .idle && signedIn {
            Section {
                MSInfoRow(title: m.config[kind].serverName ?? "Server", value: m.route(kind).map { PlexAccess.routeLabel($0) } ?? "")
                Button(reconnecting ? "Connecting" : "Reconnect") {
                    reconnecting = true
                    Task {
                        await m.reconnect(kind)
                        reconnecting = false
                    }
                }
                .disabled(reconnecting)
                Button("Change Server") { model.start() }
            } header: {
                Text("\(kind.label) Server")
            }
            let libraries = m.libraryChoices(kind)
            if !libraries.isEmpty {
                Section {
                    ForEach(libraries) { lib in
                        Toggle(lib.title, isOn: Binding(
                            get: { m.config[kind].libraries.map { $0.contains(lib.key) } ?? true },
                            set: { on in
                                m.setLibraries(LibraryChoice.toggled(lib.key, on: on, chosen: m.config[kind].libraries,
                                                                     all: libraries.map(\.key)), of: kind)
                            }))
                    }
                } header: {
                    Text("\(kind.label) Libraries")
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
