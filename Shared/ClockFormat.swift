import Foundation

/// Settings > Appearance > Time Format. One key ("timeFormat": "system",
/// "12" or "24", Drive/iCloud-synced under the same name Android uses) that
/// every clock in the app reads, so the guide header, cell ranges, program
/// info, search and recordings all agree. System follows the device's
/// 24-hour setting exactly as before the option existed.
enum ClockFormat {
    static let defaultsKey = "timeFormat"

    static var mode: String {
        UserDefaults.standard.string(forKey: defaultsKey) ?? "system"
    }

    static var uses24Hour: Bool {
        switch mode {
        case "12": return false
        case "24": return true
        default:
            let t = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current) ?? ""
            return t.contains("H") || t.contains("k")
        }
    }

    // Guarded by `lock` below.
    nonisolated(unsafe) private static var cache: [String: DateFormatter] = [:]
    private static let lock = NSLock()

    private static func formatter(_ kind: String, _ build: (DateFormatter) -> Void) -> DateFormatter {
        let key = "\(kind):\(mode)"
        lock.lock(); defer { lock.unlock() }
        if let f = cache[key] { return f }
        let f = DateFormatter()
        f.dateStyle = .none
        build(f)
        cache[key] = f
        return f
    }

    /// The pattern behind every time of day the app shows. Do not add
    /// another pattern for a new screen: build on this one.
    static func timePattern(uses24Hour: Bool) -> String {
        uses24Hour ? "HH:mm" : "h:mm a"
    }

    /// An hour on its own (the Jump To Day chips): "7 PM" / "19:00".
    static func hourPattern(uses24Hour: Bool) -> String {
        uses24Hour ? "HH:mm" : "h a"
    }

    /// "7:30 PM" / "19:30": a single time of day, everywhere. The marker is
    /// the locale's own ("PM", "p.m."), always after a space. The guide
    /// header used to have its own compact form ("7:30pm") and the cells and
    /// the preview banner a third with no marker ("7:30 - 8:00"), so one
    /// screen read three ways (2026-12-22, same fix as Android).
    static func short() -> DateFormatter {
        formatter("short") { f in
            f.dateFormat = timePattern(uses24Hour: uses24Hour)
        }
    }

    /// Guide header labels: the same style as `short()`.
    static func guideLabel() -> DateFormatter { short() }

    /// The guide's per-format formatter. Still "7:30" / "19:30" because the
    /// guide rows compare and cache by it; the text of a cell's start and
    /// end comes from `range(_:_:)`.
    static func guideShort() -> DateFormatter {
        formatter("guideShort") { f in
            f.dateFormat = uses24Hour ? "HH:mm" : "h:mm"
        }
    }

    /// An hour on its own: "7 PM" / "19:00".
    static func hour() -> DateFormatter {
        formatter("hour") { f in
            f.dateFormat = hourPattern(uses24Hour: uses24Hour)
        }
    }

    /// A start and an end: "6:00 - 7:00 AM", "11:30 AM - 12:30 PM",
    /// "18:00 - 19:00". Uses the cached formatters: guide cells call this
    /// on every draw.
    static func range(_ start: Date, _ end: Date) -> String {
        let full = short()
        let is24 = !(full.dateFormat ?? "").contains("a")
        return timeRangeText(start: start, end: end, uses24Hour: is24, full: full,
                             marker: formatter("marker") { f in f.dateFormat = "a" },
                             bare: guideShort())
    }

    /// A program's start and end as one string, in the style of a single
    /// time. In 12-hour form the marker is written once when both ends share
    /// it and the span is under twelve hours ("6:00 - 7:00 AM"), which keeps
    /// a guide cell's time line short; across noon or midnight both ends
    /// carry theirs ("11:30 AM - 12:30 PM"). `full` writes a whole time,
    /// `marker` the AM or PM alone and `bare` a time without it.
    static func timeRangeText(start: Date, end: Date, uses24Hour: Bool,
                              full: DateFormatter, marker: DateFormatter,
                              bare: DateFormatter) -> String {
        let endText = full.string(from: end)
        if uses24Hour { return full.string(from: start) + " - " + endText }
        let span = end.timeIntervalSince(start)
        let sameHalf = span >= 0 && span < 12 * 3600
            && marker.string(from: start) == marker.string(from: end)
        let startText = sameHalf ? bare.string(from: start) : full.string(from: start)
        return startText + " - " + endText
    }

    /// The same rule with the locale and zone passed in, for the logic tests.
    static func timeRangeText(start: Date, end: Date, uses24Hour: Bool,
                              locale: Locale, timeZone: TimeZone) -> String {
        func make(_ pattern: String) -> DateFormatter {
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = timeZone
            f.dateFormat = pattern
            return f
        }
        return timeRangeText(start: start, end: end, uses24Hour: uses24Hour,
                             full: make(timePattern(uses24Hour: uses24Hour)),
                             marker: make("a"), bare: make("h:mm"))
    }

    /// Medium date plus the short clock: "Sep 2, 2026 at 7:30 PM".
    static func dateAndShortTime() -> DateFormatter {
        formatter("dateTime") { f in
            switch mode {
            case "12":
                f.dateFormat = DateFormatter.dateFormat(fromTemplate: "yMMMd hmm a", options: 0, locale: .current)
            case "24":
                f.dateFormat = DateFormatter.dateFormat(fromTemplate: "yMMMd HHmm", options: 0, locale: .current)
            default:
                f.dateStyle = .medium
                f.timeStyle = .short
            }
        }
    }
}
