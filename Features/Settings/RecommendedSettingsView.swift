//
//  RecommendedSettingsView.swift
//  Aerio
//
//  Settings > Recommended Settings: suggestions for the settings that stay
//  on this device (never the synced ones), tuned to what this device is and
//  how it is connected. The rules are pure (Shared/DeviceRecommendations.swift);
//  this file reads the device (DeviceProfileGatherer) and shows the page.
//  Nothing changes until the user applies; every suggestion starts ticked.
//

import SwiftUI
import Network

// MARK: - Gatherer

/// One reading of the current network path.
struct DeviceNetworkReading: Sendable {
    var kind: DeviceNetworkKind = .unknown
    var isExpensive: Bool? = nil
    var isConstrained: Bool? = nil
}

/// One-shot resume guard that also owns the monitor, so the path handler
/// never captures the monitor itself.
private final class PathReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var monitor: NWPathMonitor?

    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return false }
        done = true
        monitor?.cancel()
        monitor = nil
        return true
    }
}


/// Reads the signals DeviceRecommendations uses from the system. Every
/// reading that fails stays nil (or `.unknown`) so the rules skip the
/// setting instead of guessing.
@MainActor
enum DeviceProfileGatherer {

    static var currentFormFactor: DeviceFormFactor {
        #if os(tvOS)
        return .tv
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone
        #endif
    }

    static func gather() async -> DeviceProfile {
        var p = DeviceProfile(formFactor: currentFormFactor)
        p.modelName = DeviceInfo.modelName
        p.physicalMemoryBytes = ProcessInfo.processInfo.physicalMemory
        p.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let net = await readNetwork()
        p.network = net.kind
        p.networkIsExpensive = net.isExpensive
        p.networkIsConstrained = net.isConstrained
        p.freeDiskBytes = freeDiskBytes()
        if let dir = RecordingCoordinator.shared.localRecordingsDirectory {
            p.localRecordingsBytes = await Task.detached(priority: .utility) {
                DVRStorageUsage.bytes(in: dir)
            }.value
        }
        debugLog("[RECOMMEND] profile: \(p.formFactor.rawValue) net=\(p.network.rawValue) expensive=\(String(describing: p.networkIsExpensive)) constrained=\(String(describing: p.networkIsConstrained)) lowPower=\(String(describing: p.lowPowerMode)) free=\(String(describing: p.freeDiskBytes)) recordings=\(String(describing: p.localRecordingsBytes))")
        return p
    }

    // MARK: Free space

    /// Free space on the app's volume. iPhone and iPad report the space
    /// available for important data (what the system would free for us);
    /// tvOS does not offer that key, so it reports the plain free space.
    nonisolated static func freeDiskBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        #if os(tvOS)
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity {
            return Int64(v)
        }
        #else
        if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage, v > 0 {
            return v
        }
        #endif
        if let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()),
           let n = attrs[.systemFreeSize] as? NSNumber {
            return n.int64Value
        }
        return nil
    }

    // MARK: Network path

    /// The current path's interface and cost, or `.unknown` when no reading
    /// arrives within [timeout] seconds or the device is offline.
    nonisolated static func readNetwork(timeout: TimeInterval = 1.5) async -> DeviceNetworkReading {
        await withCheckedContinuation { (cont: CheckedContinuation<DeviceNetworkReading, Never>) in
            let gate = PathReadGate()
            let monitor = NWPathMonitor()
            gate.monitor = monitor
            let queue = DispatchQueue(label: "app.molinete.aerio.recommend.path")
            monitor.pathUpdateHandler = { path in
                var r = DeviceNetworkReading()
                if path.status == .satisfied {
                    if path.usesInterfaceType(.wiredEthernet) {
                        r.kind = .wired
                    } else if path.usesInterfaceType(.wifi) {
                        r.kind = .wifi
                    } else if path.usesInterfaceType(.cellular) {
                        r.kind = .cellular
                    } else {
                        r.kind = .other
                    }
                    r.isExpensive = path.isExpensive
                    r.isConstrained = path.isConstrained
                }
                if gate.claim() { cont.resume(returning: r) }
            }
            monitor.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if gate.claim() { cont.resume(returning: DeviceNetworkReading()) }
            }
        }
    }
}

// MARK: - Page

struct RecommendedSettingsView: View {
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var profileManager = ProfileManager.shared

    @State private var profile: DeviceProfile?
    @State private var recommendations: [SettingRecommendation] = []
    @State private var selected: Set<String> = []
    @State private var appliedMessage: String?
    @State private var isLoading = true

    static let intro = "Suggestions for settings that stay on this device. Nothing changes until you apply."
    static let emptyText = "This device already uses the recommended settings."

    /// The root row's subtitle.
    static var rowSubtitle: String {
        #if os(tvOS)
        return "Tuned for this TV"
        #else
        return "Tuned for this device"
        #endif
    }

    private var dvrVisible: Bool {
        RoleRules.settingsSectionVisible(profileManager.activeRoleNow, SettingsDestination.dvr.rawValue)
    }

    var body: some View {
        ZStack {
            Color.appBackground.ignoresSafeArea()
            #if os(tvOS)
            tvOSBody
            #else
            iOSBody
            #endif
        }
        .navigationTitle("Recommended Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #else
        .toolbar(.hidden, for: .navigationBar)
        #endif
        .toolbarBackground(Color.appBackground, for: .navigationBar)
        .task { await load() }
    }

    // MARK: Logic

    private func load() async {
        let p = await DeviceProfileGatherer.gather()
        profile = p
        let recs = DeviceRecommendations.recommendations(
            for: p, current: DeviceLocalSettings.read(from: .standard, dvrVisible: dvrVisible))
        recommendations = recs
        selected = Set(recs.map { $0.id })
        isLoading = false
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func applySelected() {
        guard let profile else { return }
        let chosen = recommendations.filter { selected.contains($0.id) }
        guard !chosen.isEmpty else { return }
        let ud = UserDefaults.standard
        for rec in chosen { rec.change.apply(to: ud) }
        debugLog("[RECOMMEND] applied \(chosen.map { $0.id })")
        appliedMessage = chosen.count == 1
            ? "Applied 1 change."
            : "Applied \(chosen.count) changes."
        // Re-run against the new values: applied rows drop out, rows the
        // user left unticked stay as they were.
        let recs = DeviceRecommendations.recommendations(
            for: profile, current: DeviceLocalSettings.read(from: ud, dvrVisible: dvrVisible))
        recommendations = recs
        selected = selected.intersection(Set(recs.map { $0.id }))
    }

    private var checkedLine: String? {
        guard let profile else { return nil }
        let parts = profile.summary
        guard !parts.isEmpty else { return nil }
        return "Checked: " + parts.joined(separator: " · ")
    }

    private func valuesLine(_ rec: SettingRecommendation) -> String {
        "\(rec.currentLabel) → \(rec.recommendedLabel)"
    }

    // MARK: iOS

    #if os(iOS)
    private var iOSBody: some View {
        List {
            Section {
                Text(Self.intro)
                    .scaledFont(.bodySmall)
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .fixedSize(horizontal: false, vertical: true)
                    .listRowBackground(Color.cardBackground)
            }
            .listSectionSeparator(.hidden)

            if isLoading {
                Section {
                    HStack(spacing: 12) {
                        ProgressView().controlSize(.small)
                        Text("Checking this device…")
                            .scaledFont(.bodyMedium)
                            .foregroundColor(Color.contrastText(.textSecondary))
                    }
                    .listRowBackground(Color.cardBackground)
                }
                .listSectionSeparator(.hidden)
            } else if recommendations.isEmpty {
                Section {
                    Label(Self.emptyText, systemImage: "checkmark.seal.fill")
                        .scaledFont(.bodyMedium)
                        .foregroundColor(.textPrimary)
                        .listRowBackground(Color.cardBackground)
                } footer: {
                    pageFooter
                }
                .listSectionSeparator(.hidden)
            } else {
                Section {
                    ForEach(recommendations) { rec in
                        Button { toggle(rec.id) } label: { iOSRow(rec) }
                            .buttonStyle(PressableButtonStyle())
                            .accessibilityAddTraits(selected.contains(rec.id) ? .isSelected : [])
                            .listRowBackground(Color.cardBackground)
                    }
                } header: {
                    Text("Suggestions").sectionHeaderStyle()
                }
                .listSectionSeparator(.hidden)

                Section {
                    Button { applySelected() } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "checkmark.circle.fill")
                                .scaledFont(.system(size: 20))
                                .foregroundStyle(LinearGradient.accentGradient)
                            Text("Apply Selected")
                                .scaledFont(.bodyMedium)
                                .foregroundColor(Color.contrastText(selected.isEmpty ? .textTertiary : .accentPrimary))
                        }
                        .settingsRowHitTarget()
                    }
                    .buttonStyle(PressableButtonStyle())
                    .disabled(selected.isEmpty)
                    .listRowBackground(Color.cardBackground)
                } footer: {
                    pageFooter
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .settingsPhoneTabBarChrome()
    }

    private func iOSRow(_ rec: SettingRecommendation) -> some View {
        let on = selected.contains(rec.id)
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .scaledFont(.system(size: 22))
                .foregroundColor(on ? theme.accent : Color.contrastText(.textTertiary))
            VStack(alignment: .leading, spacing: 4) {
                Text(rec.title)
                    .scaledFont(.bodyMedium)
                    .foregroundColor(.textPrimary)
                Text(valuesLine(rec))
                    .scaledFont(.monoSmall)
                    .foregroundColor(Color.contrastText(theme.accent))
                Text(rec.reason)
                    .scaledFont(.labelSmall.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
                    .fixedSize(horizontal: false, vertical: true)
                Text(rec.page)
                    .scaledFont(.labelSmall.subtext())
                    .foregroundColor(Color.contrastText(.textTertiary))
            }
        }
        .padding(.vertical, 4)
        .settingsRowHitTarget()
    }

    @ViewBuilder
    private var pageFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let appliedMessage {
                Label(appliedMessage, systemImage: "checkmark")
                    .scaledFont(.labelSmall)
                    .foregroundColor(Color.contrastText(theme.accent))
            }
            if let checkedLine {
                Text(checkedLine).settingsFooterStyle()
            }
        }
        .padding(.top, 4)
    }
    #endif

    // MARK: tvOS

    #if os(tvOS)
    private var tvOSBody: some View {
        TVSettingsPane(spacing: 32) {
            Text(Self.intro)
                .settingsFooterStyle()
                .padding(.horizontal, 20)
                .fixedSize(horizontal: false, vertical: true)

            if isLoading {
                TVSettingsReadOnlyCard {
                    HStack(spacing: 16) {
                        ProgressView()
                        Text("Checking this TV…")
                            .scaledFont(.bodyMedium)
                            .foregroundColor(Color.contrastText(.textSecondary))
                    }
                }
            } else if recommendations.isEmpty {
                TVSettingsReadOnlyCard {
                    HStack(spacing: 14) {
                        SettingsIconTile(icon: "checkmark.seal.fill", color: theme.accent)
                        Text(Self.emptyText)
                            .scaledFont(.bodyMedium)
                            .foregroundColor(.textPrimary)
                    }
                }
            } else {
                SettingsSection("Suggestions", style: .plain) {
                    ForEach(recommendations) { rec in
                        TVSettingsCardButtonRow(action: { toggle(rec.id) }, logTitle: rec.title) {
                            tvRow(rec)
                        }
                        .accessibilityAddTraits(selected.contains(rec.id) ? .isSelected : [])
                    }
                    TVSettingsActionRow(icon: "checkmark.circle.fill",
                                        label: "Apply Selected",
                                        subtitle: selected.isEmpty ? "Select at least one suggestion" : nil,
                                        isAccent: true) {
                        applySelected()
                    }
                }
            }

            if appliedMessage != nil || checkedLine != nil {
                VStack(alignment: .leading, spacing: 8) {
                    if let appliedMessage {
                        Label(appliedMessage, systemImage: "checkmark")
                            .scaledFont(.system(size: SettingsMetrics.tvFootnoteSize, weight: .semibold))
                            .foregroundColor(Color.contrastText(theme.accent))
                    }
                    if let checkedLine {
                        Text(checkedLine).settingsFooterStyle()
                    }
                }
                .padding(.horizontal, 20)
            }
        }
    }

    private func tvRow(_ rec: SettingRecommendation) -> some View {
        let on = selected.contains(rec.id)
        return HStack(alignment: .top, spacing: 18) {
            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                .scaledFont(.system(size: 30, weight: .semibold))
                .foregroundColor(on ? theme.accent : Color.contrastText(.textTertiary))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(rec.title)
                        .scaledFont(.bodyMedium)
                        .foregroundColor(.textPrimary)
                    Text(rec.page)
                        .scaledFont(.system(size: SettingsMetrics.tvFootnoteSize).subtext())
                        .foregroundColor(Color.contrastText(.textTertiary))
                }
                Text(valuesLine(rec))
                    .scaledFont(.system(size: 24, weight: .semibold).monospacedDigit())
                    .foregroundColor(Color.contrastText(theme.accent))
                Text(rec.reason)
                    .scaledFont(.bodySmall)
                    .foregroundColor(Color.contrastText(.textSecondary))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
    }
    #endif
}
