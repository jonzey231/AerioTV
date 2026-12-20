import SwiftUI

/// Settings > Media Server: Plex sign-in and server, the request server (Seerr), and which Plex
/// libraries to show. With nothing connected the rest of the app is unchanged.
struct MediaServerSettingsView: View {
    @ObservedObject private var m = MediaServerManager.shared
    @State private var address = ""
    @State private var home = ""
    @State private var connecting = false
    @State private var confirmSignOut = false

    var body: some View {
        List {
            profilesSection
            plexSection
            if m.plexConnected { seerrSection }
            if m.plexConnected && !m.availableLibraries.isEmpty { librariesSection }
            if let text = m.message {
                Section { Text(text).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Media Server")
        .onAppear {
            address = m.config.seerrURL ?? ""
            home = m.config.seerrHomeURL ?? ""
        }
        .task { await m.loadLibraryIfNeeded() }
        .confirmationDialog("Sign out of Plex?", isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { m.signOutPlex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This also disconnects the request server on this device.")
        }
    }

    // MARK: Profiles

    /// Only with a profile besides the default one: otherwise there is no one to keep apart.
    private var hasOtherProfiles: Bool {
        guard let pid = DsyncLocal.activeDispatcharrPlaylist()?.id.uuidString else { return false }
        return ProfileManager.shared.profiles(pid).contains { !$0.isDefault }
    }

    @ViewBuilder private var profilesSection: some View {
        if hasOtherProfiles {
            Section {
                Toggle("Separate Plex account for each profile", isOn: Binding(get: { m.perProfile }, set: { m.setPerProfile($0) }))
                if m.perProfile && m.plexSignedIn {
                    Button("Apply to All Profiles") { m.applyToAllProfiles() }
                }
            } header: {
                Text("Profiles")
            } footer: {
                Text(m.perProfile ? "Each profile signs in to Plex on its own, with its own watch history."
                                  : "All profiles use the same Plex sign-in.")
            }
        }
    }

    // MARK: Plex

    @ViewBuilder private var plexSection: some View {
        Section {
            if m.plexSignedIn {
                row("Signed in as", m.config.plexAccountName ?? "Plex")
                if !m.serversToPick.isEmpty {
                    ForEach(m.serversToPick, id: \.id) { server in
                        Button(server.name) { Task { await m.chooseServer(server) } }
                    }
                } else if m.config.plexConnected {
                    row("Server", m.config.plexServerName ?? "Server")
                    if let route = m.route { row("Connection", PlexAccess.routeLabel(route)) }
                    Button("Reconnect") {
                        Task { await m.reconnect() }
                    }
                    Button("Change Server") { Task { await m.changeServer() } }
                } else {
                    Button("Choose a Server") { Task { await m.changeServer() } }
                }
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
            } else if let pin = m.pin {
                VStack(alignment: .leading, spacing: 8) {
                    Text("On any device, go to plex.tv/link and enter this code:")
                    Text(pin.code).font(.system(size: 44, weight: .bold, design: .monospaced))
                    Text("Waiting for you to enter it.").font(.footnote).foregroundStyle(.secondary)
                }
                Button("Cancel") { m.cancelPlexSignIn() }
            } else {
                if m.needsSignInToFinish {
                    Text("This setup came from another device. Sign in to finish.").foregroundStyle(.secondary)
                }
                Button(m.isSigningIn ? "Contacting Plex" : "Sign In With a Code") { m.beginPlexSignIn() }
                    .disabled(m.isSigningIn)
            }
        } header: {
            Text("Plex")
        } footer: {
            if m.plexConnected {
                Text(PlexAccess.awayFromHomeNote(serverHasPass: m.link?.serverHasPass ?? false, accountHasPass: m.config.plexAccountHasPass))
            } else {
                Text("Watch your Plex library in Movies and TV Shows. You sign in with a code, so no password is typed here.")
            }
        }
    }

    // MARK: Seerr

    @ViewBuilder private var seerrSection: some View {
        Section {
            if m.config.seerrConnected {
                row("Server Address", m.config.seerrURL ?? "")
                if let h = m.config.seerrHomeURL { row("Home Network Address", h) }
                row("Status", m.seerrSignedIn ? "Connected" : "Not signed in")
                Toggle("Notify Me When Ready", isOn: Binding(
                    get: { m.config.notifyReady },
                    set: { on in
                        m.update { $0.notifyReady = on }
                        if on { Task { await MediaRequestBackground.requestPermission() } }
                        MediaRequestBackground.update()
                    }))
                Button("Disconnect", role: .destructive) { m.disconnectSeerr() }
            } else {
                TextField("Server Address", text: $address)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                TextField("Home Network Address (Optional)", text: $home)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                Button(connecting ? "Connecting" : "Connect") {
                    connecting = true
                    Task {
                        await m.connectSeerr(address: address, home: home)
                        connecting = false
                    }
                }
                .disabled(connecting || address.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Seerr")
        } footer: {
            Text(MediaServerCopy.seerrFooter)
        }
    }

    // MARK: Libraries

    @ViewBuilder private var librariesSection: some View {
        Section {
            ForEach(m.availableLibraries) { lib in
                Toggle(lib.title, isOn: Binding(
                    get: { m.config.plexLibraries.map { $0.contains(lib.key) } ?? true },
                    set: { on in toggle(lib, on: on) }))
            }
            // Playing a playlist title Plex also has reports the watching to Plex.
            Toggle("Update Plex from playlist playback", isOn: Binding(
                get: { m.config.playlistWatch },
                set: { on in m.update { $0.playlistWatch = on } }))
        } header: {
            Text("Libraries")
        } footer: {
            Text("Choose which Plex libraries appear in Movies and TV Shows.")
        }
    }

    private func toggle(_ lib: ServerLibrary, on: Bool) {
        var keys = Set(m.config.plexLibraries ?? m.availableLibraries.map(\.key))
        if on { keys.insert(lib.key) } else { keys.remove(lib.key) }
        // Everything chosen is stored as "all", so a library added later shows up by itself.
        let all = Set(m.availableLibraries.map(\.key))
        m.setLibraries(keys == all ? nil : keys.sorted())
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

extension MediaServerManager {
    /// Looks for the server's addresses again, for when the network changed.
    func reconnect() async {
        resetLink()
        _ = await ensureLink()
        await reloadLibrary()
    }
}
