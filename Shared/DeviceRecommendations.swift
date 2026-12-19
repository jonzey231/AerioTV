//
//  DeviceRecommendations.swift
//  Aerio
//
//  Settings > Recommended Settings, pure: given what this device is (a
//  `DeviceProfile` gathered by DeviceProfileGatherer in
//  RecommendedSettingsView.swift) and the current values of the settings
//  that stay on this device, suggest better values. Android and Roku run
//  the same rules (DeviceRecommendations.kt / .brs) on their own settings.
//
//  Only DEVICE-LOCAL settings are ever suggested. Everything the iCloud or
//  Dispatcharr sync lanes carry (SyncItemCatalog in Shared/SyncFlags.swift)
//  is a cross-device choice and is left alone. The settings covered here
//  are the ones SyncManager lists as device-local by owner decision
//  (`legacyReadOnlyKeys`: buffer, network, background refresh) plus the DVR
//  storage cap, which DVRStorageCapRules documents as never synced.
//
//  Deliberately NOT covered, because the app has no setting for them:
//  frame rate and dynamic range matching (the player always hands tvOS its
//  display criteria; whether the TV switches is the system's Match Content
//  setting) and audio passthrough for this device's own output (AVPlayer
//  passes surround through whenever the route accepts it). AirPlay Audio is
//  about the receiver, which this device cannot see, so it is not suggested.
//
//  Conservative by rule: when a signal is unknown, nothing is suggested for
//  the setting that depends on it, and a suggestion is only returned when
//  it differs from the current value.
//
//  Pure: Foundation only. No UIKit, AVFoundation, Network, or singletons.
//  Tested by Scripts/settings-tests.
//

import Foundation

// MARK: - Device profile

enum DeviceFormFactor: String, Sendable, Equatable {
    case tv, phone, pad

    /// "this Apple TV" / "this iPhone" / "this iPad", for reason text.
    var thisDevice: String {
        switch self {
        case .tv: return "this Apple TV"
        case .phone: return "this iPhone"
        case .pad: return "this iPad"
        }
    }

    /// Background Refresh, Max Retries, and other rows the TV pages do not show.
    var isMobile: Bool { self != .tv }
}

enum DeviceNetworkKind: String, Sendable, Equatable {
    case wired, wifi, cellular, other
    /// No path reading arrived, or the device is offline.
    case unknown
}

/// What the gatherer could read about this device. Every optional is nil
/// when the platform does not offer the signal or reading it failed.
struct DeviceProfile: Sendable, Equatable {
    var formFactor: DeviceFormFactor
    /// Marketing name ("Apple TV 4K (3rd generation)") or the raw identifier.
    var modelName: String? = nil
    var physicalMemoryBytes: UInt64? = nil
    var network: DeviceNetworkKind = .unknown
    /// NWPath.isExpensive (cellular, or a phone hotspot over Wi-Fi).
    var networkIsExpensive: Bool? = nil
    /// NWPath.isConstrained (Low Data Mode).
    var networkIsConstrained: Bool? = nil
    var lowPowerMode: Bool? = nil
    /// Free space for important data on the app's volume.
    var freeDiskBytes: Int64? = nil
    /// Bytes this device's local recordings already use (they count as
    /// room the DVR can reuse).
    var localRecordingsBytes: Int64? = nil

    /// True on a metered or Low Data connection.
    var isMeteredNetwork: Bool {
        network == .cellular || networkIsExpensive == true || networkIsConstrained == true
    }

    /// Short lines for the page's "Checked on this device" footer. Only
    /// signals the rules actually read, so the footer never claims a
    /// suggestion came from something it did not.
    var summary: [String] {
        var out: [String] = []
        if let modelName, !modelName.isEmpty { out.append(modelName) }
        switch network {
        case .wired: out.append("Wired Ethernet")
        case .wifi: out.append(networkIsExpensive == true ? "Wi-Fi (metered)" : "Wi-Fi")
        case .cellular: out.append("Cellular data")
        case .other: out.append("Other network")
        case .unknown: out.append("Network unknown")
        }
        if networkIsConstrained == true { out.append("Low Data Mode") }
        if lowPowerMode == true { out.append("Low Power Mode") }
        if let freeDiskBytes { out.append("\(DeviceRecommendations.gbLabel(bytes: freeDiskBytes)) free") }
        return out
    }
}

// MARK: - Current values

/// The current values of every device-local setting the rules look at,
/// read from UserDefaults with the same defaults the Settings pages use.
struct DeviceLocalSettings: Sendable, Equatable {
    /// "streamBufferSize": small / default / large / xlarge.
    var bufferSize: String = "default"
    /// "appBehaviorsStreamBufferSeconds", 0...5 in 0.5 steps.
    var streamBufferSeconds: Double = 0
    /// "networkTimeout", seconds.
    var networkTimeoutSeconds: Double = 15
    /// "maxRetries" (iPhone and iPad only).
    var maxRetries: Int = 3
    /// "bgRefreshEnabled" / "bgRefreshType" / "bgRefreshIntervalMins" (iPhone and iPad only).
    var bgRefreshEnabled: Bool = false
    var bgRefreshType: String = "interval"
    var bgRefreshIntervalMins: Int = 1440
    /// DVRStorageCapRules.defaultsKey, already resolved with storedMB.
    var dvrStorageCapMB: Int = DVRStorageCapRules.defaultMB
    /// Whether the DVR page is shown to the active profile (a Child never sees it).
    var dvrVisible: Bool = true

    static let bufferSizeKey = "streamBufferSize"
    static let streamBufferSecondsKey = "appBehaviorsStreamBufferSeconds"
    static let networkTimeoutKey = "networkTimeout"
    static let maxRetriesKey = "maxRetries"
    static let bgRefreshEnabledKey = "bgRefreshEnabled"
    static let bgRefreshTypeKey = "bgRefreshType"
    static let bgRefreshIntervalKey = "bgRefreshIntervalMins"

    /// Reads the values with the defaults the @AppStorage declarations use
    /// (PlayerSettingsView, GeneralSettingsView, DVRSettingsView).
    static func read(from ud: UserDefaults, dvrVisible: Bool) -> DeviceLocalSettings {
        var s = DeviceLocalSettings()
        s.bufferSize = ud.string(forKey: bufferSizeKey) ?? "default"
        s.streamBufferSeconds = ud.object(forKey: streamBufferSecondsKey) == nil ? 0 : ud.double(forKey: streamBufferSecondsKey)
        s.networkTimeoutSeconds = ud.object(forKey: networkTimeoutKey) == nil ? 15 : ud.double(forKey: networkTimeoutKey)
        s.maxRetries = ud.object(forKey: maxRetriesKey) == nil ? 3 : ud.integer(forKey: maxRetriesKey)
        s.bgRefreshEnabled = ud.bool(forKey: bgRefreshEnabledKey)
        s.bgRefreshType = ud.string(forKey: bgRefreshTypeKey) ?? "interval"
        s.bgRefreshIntervalMins = ud.object(forKey: bgRefreshIntervalKey) == nil ? 1440 : ud.integer(forKey: bgRefreshIntervalKey)
        s.dvrStorageCapMB = DVRStorageCapRules.storedMB(ud.integer(forKey: DVRStorageCapRules.defaultsKey))
        s.dvrVisible = dvrVisible
        return s
    }
}

// MARK: - Recommendation

/// One value to write. The caller applies it (`apply(to:)`), so the rules
/// stay pure and the page decides which ones the user ticked.
enum RecommendedChange: Sendable, Equatable {
    case bufferSize(String)
    case streamBufferSeconds(Double)
    case networkTimeout(Double)
    case maxRetries(Int)
    case bgRefreshIntervalMins(Int)
    case dvrStorageCapMB(Int)

    func apply(to ud: UserDefaults) {
        switch self {
        case .bufferSize(let v): ud.set(v, forKey: DeviceLocalSettings.bufferSizeKey)
        case .streamBufferSeconds(let v): ud.set(v, forKey: DeviceLocalSettings.streamBufferSecondsKey)
        case .networkTimeout(let v): ud.set(v, forKey: DeviceLocalSettings.networkTimeoutKey)
        case .maxRetries(let v): ud.set(v, forKey: DeviceLocalSettings.maxRetriesKey)
        case .bgRefreshIntervalMins(let v): ud.set(v, forKey: DeviceLocalSettings.bgRefreshIntervalKey)
        case .dvrStorageCapMB(let v): ud.set(DVRStorageCapRules.clamped(v), forKey: DVRStorageCapRules.defaultsKey)
        }
    }
}

struct SettingRecommendation: Identifiable, Sendable, Equatable {
    /// Stable across runs and platforms (Android and Roku use the same ids).
    let id: String
    /// The Settings row's own title.
    let title: String
    /// The page the row lives on, for context ("Player").
    let page: String
    let currentLabel: String
    let recommendedLabel: String
    /// One plain-English sentence.
    let reason: String
    let change: RecommendedChange
}

// MARK: - Rules

enum DeviceRecommendations {
    static let bufferSizeID = "bufferSize"
    static let streamBufferID = "streamBuffer"
    static let requestTimeoutID = "requestTimeout"
    static let maxRetriesID = "maxRetries"
    static let backgroundRefreshID = "backgroundRefreshInterval"
    static let dvrStorageID = "dvrStorageCap"

    /// Every suggestion for this device, in Settings page order. Empty when
    /// the device already uses the recommended values (or nothing is known).
    static func recommendations(for p: DeviceProfile, current s: DeviceLocalSettings) -> [SettingRecommendation] {
        [
            bufferSize(p, s),
            streamBuffer(p, s),
            requestTimeout(p, s),
            maxRetries(p, s),
            backgroundRefresh(p, s),
            dvrStorage(p, s),
        ].compactMap { $0 }
    }

    // MARK: Player > Buffer Size

    static func bufferSize(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        let target: String
        let reason: String
        switch p.network {
        case .cellular:
            guard s.bufferSize == "small" || s.bufferSize == "default" else { return nil }
            target = "large"
            reason = "On cellular data a 3-second buffer rides out signal dips with fewer stalls, at the cost of a slightly slower start."
        case .wifi:
            if p.networkIsConstrained == true || p.networkIsExpensive == true {
                guard s.bufferSize == "small" || s.bufferSize == "default" else { return nil }
                target = "large"
                reason = "This Wi-Fi is metered or in Low Data Mode, which can throttle video; a 3-second buffer avoids stalls."
            } else {
                guard s.bufferSize == "small" else { return nil }
                target = "default"
                reason = "Wi-Fi can dip for a moment; the 1-second default absorbs that where a 300 ms buffer stalls."
            }
        case .wired:
            guard s.bufferSize == "large" || s.bufferSize == "xlarge" else { return nil }
            target = "default"
            reason = "\(p.formFactor.thisDevice.capitalizedFirst) is on wired Ethernet, so the 1-second default starts channels faster without more stutter."
        case .other, .unknown:
            return nil
        }
        guard target != s.bufferSize else { return nil }
        return SettingRecommendation(
            id: bufferSizeID, title: "Buffer Size", page: "Player",
            currentLabel: bufferSizeLabel(s.bufferSize), recommendedLabel: bufferSizeLabel(target),
            reason: reason, change: .bufferSize(target))
    }

    // MARK: Player > Stream Buffer

    static func streamBuffer(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        guard p.network == .cellular, s.streamBufferSeconds < 1.0 else { return nil }
        let target = 2.0
        return SettingRecommendation(
            id: streamBufferID, title: "Stream Buffer", page: "Player",
            currentLabel: streamBufferLabel(s.streamBufferSeconds), recommendedLabel: streamBufferLabel(target),
            reason: "Cellular data is jittery; 2 seconds of extra buffer smooths live streams, putting you that much behind live.",
            change: .streamBufferSeconds(target))
    }

    // MARK: General > Request Timeout

    static func requestTimeout(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        let target: Double
        let reason: String
        if p.network == .cellular || (p.network != .unknown && p.networkIsConstrained == true) {
            guard s.networkTimeoutSeconds < 30 else { return nil }
            target = 30
            reason = "Slow or Low Data connections can take a while to answer; 30 seconds keeps guide and playlist loads from failing early."
        } else if p.network == .wifi {
            guard s.networkTimeoutSeconds < 10 else { return nil }
            target = 15
            reason = "Over Wi-Fi a 5-second timeout can give up on a server that is only slow; 15 seconds (the default) is safer."
        } else {
            return nil
        }
        guard target != s.networkTimeoutSeconds else { return nil }
        return SettingRecommendation(
            id: requestTimeoutID, title: "Request Timeout", page: "General",
            currentLabel: secondsLabel(s.networkTimeoutSeconds), recommendedLabel: secondsLabel(target),
            reason: reason, change: .networkTimeout(target))
    }

    // MARK: General > Max Retries (iPhone and iPad)

    static func maxRetries(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        guard p.formFactor.isMobile,
              p.network == .wifi || p.network == .cellular,
              s.maxRetries < 2 else { return nil }
        let target = 3
        return SettingRecommendation(
            id: maxRetriesID, title: "Max Retries", page: "General",
            currentLabel: "\(s.maxRetries)", recommendedLabel: "\(target)",
            reason: "Wireless connections drop a request now and then; 3 retries (the default) recovers from that quietly.",
            change: .maxRetries(target))
    }

    // MARK: General > Background Refresh interval (iPhone and iPad)

    static func backgroundRefresh(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        guard p.formFactor.isMobile, s.bgRefreshEnabled, s.bgRefreshType == "interval",
              s.bgRefreshIntervalMins < 60 else { return nil }
        let reason: String
        if p.isMeteredNetwork, p.network != .unknown {
            reason = "\(p.formFactor.thisDevice.capitalizedFirst) is on a metered or Low Data connection; refreshing every 2 hours saves data and battery and keeps the guide current."
        } else if p.lowPowerMode == true {
            reason = "Low Power Mode is on; refreshing every 2 hours saves battery and keeps the guide current."
        } else {
            return nil
        }
        let target = 120
        return SettingRecommendation(
            id: backgroundRefreshID, title: "Background Refresh Interval", page: "General",
            currentLabel: intervalLabel(s.bgRefreshIntervalMins), recommendedLabel: intervalLabel(target),
            reason: reason, change: .bgRefreshIntervalMins(target))
    }

    // MARK: DVR > Local Storage Maximum

    static func dvrStorage(_ p: DeviceProfile, _ s: DeviceLocalSettings) -> SettingRecommendation? {
        guard s.dvrVisible, let free = p.freeDiskBytes, free >= 0 else { return nil }
        let room = free + max(p.localRecordingsBytes ?? 0, 0)
        let capBytes = Int64(s.dvrStorageCapMB) * 1_048_576
        // Leave half of the room to the system and other apps.
        guard capBytes > room / 2 else { return nil }
        let halfMB = Int(room / 2 / 1_048_576)
        let target = DVRStorageCapRules.clamped((halfMB / 1024) * 1024)
        guard target < s.dvrStorageCapMB else { return nil }
        var reason = "About \(gbLabel(bytes: free)) is free on \(p.formFactor.thisDevice); a \(DVRStorageCapRules.label(mb: target)) cap keeps local recordings from taking more than half of it."
        if p.formFactor == .tv { reason += " tvOS can remove app data when storage runs low." }
        return SettingRecommendation(
            id: dvrStorageID, title: "Local Storage Maximum", page: "DVR",
            currentLabel: DVRStorageCapRules.label(mb: s.dvrStorageCapMB),
            recommendedLabel: DVRStorageCapRules.label(mb: target),
            reason: reason, change: .dvrStorageCapMB(target))
    }

    // MARK: Labels (the Settings pages' own wording)

    static func bufferSizeLabel(_ id: String) -> String {
        switch id {
        case "small": return "Small"
        case "large": return "Large"
        case "xlarge": return "Extra Large"
        default: return "Default"
        }
    }

    /// StreamBufferSlider's value label.
    static func streamBufferLabel(_ v: Double) -> String {
        v <= 0 ? "Off" : String(format: "%.1fs", v)
    }

    static func secondsLabel(_ v: Double) -> String { "\(Int(v)) Seconds" }

    /// GeneralSettingsView.intervalOptions wording.
    static func intervalLabel(_ mins: Int) -> String {
        if mins < 60 { return "\(mins) Minutes" }
        let h = mins / 60
        return h == 1 ? "1 Hour" : "\(h) Hours"
    }

    /// "12 GB", "1.5 GB", "512 MB".
    static func gbLabel(bytes: Int64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        if gb < 1 { return "\(Int((Double(bytes) / 1_048_576).rounded())) MB" }
        if gb < 10 { return String(format: "%.1f GB", gb) }
        return "\(Int(gb.rounded())) GB"
    }
}

private extension String {
    /// "this Apple TV" -> "This Apple TV".
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
