import Foundation

/// Where a reminder goes when its program moved. Same rule as Android
/// (MovedReminders.kt, docs/guide-semantics.md there) and Roku
/// (ReminderModel.brs). Foundation only: Scripts/reminder-tests compiles it.
enum MovedReminders {
    /// The furthest a program is followed from its saved start.
    static let reach: TimeInterval = 60 * 60
    /// How long before the start a reminder alerts.
    static let lead: TimeInterval = 5 * 60

    struct Showing: Equatable, Sendable {
        let title: String
        let start: Date
        let end: Date
    }

    /// True while a reminder still has its alert to give. Later than that it
    /// has alerted, and moving it would alert twice.
    static func waiting(start: Date, now: Date) -> Bool { start.addingTimeInterval(-lead) > now }

    /// The showing a reminder should follow, or nil to leave it alone: its
    /// program is still there, nothing with its title is in reach, two
    /// showings are equally near, the nearest is over or already has a
    /// reminder (`taken`), or the guide load stopped (`loadedUntil`) before
    /// the point where a nearer one could be.
    ///
    /// `channels`: the loaded showings of each channel with the reminder's
    /// channel name. A reminder keeps only the name, so when several channels
    /// share it they must agree.
    static func target(title: String, start: Date, channels: [[Showing]], loadedUntil: Date, now: Date,
                       taken: (Showing) -> Bool) -> Showing? {
        let listed = channels
            .map { rows in rows.filter { distance($0, start) <= reach } }
            .filter { !$0.isEmpty }
            .map { rows in rows.filter { sameTitle(saved: title, guide: $0.title) } }
        // Whole seconds: a reminder that came through sync has no fraction.
        if listed.contains(where: { rows in rows.contains { distance($0, start) < 1 } }) { return nil }
        var found: Showing?
        for rows in listed {
            guard let closest = nearest(rows, to: start) else { return nil }
            if let other = found, other.start != closest.start { return nil }
            found = closest
        }
        guard let found, start.addingTimeInterval(distance(found, start)) <= loadedUntil,
              found.end > now, !taken(found) else { return nil }
        return found
    }

    private static func distance(_ s: Showing, _ start: Date) -> TimeInterval {
        abs(s.start.timeIntervalSince(start))
    }

    /// The one showing nearest to `start`, or nil with none or two equally near.
    private static func nearest(_ rows: [Showing], to start: Date) -> Showing? {
        guard let away = rows.map({ distance($0, start) }).min() else { return nil }
        let near = rows.filter { distance($0, start) == away }
        guard let first = near.first, near.allSatisfy({ $0.start == first.start }) else { return nil }
        return first
    }

    /// Dispatcharr Sync shortens a reminder's title to 60 bytes, never inside a character.
    private static func sameTitle(saved: String, guide: String) -> Bool {
        let a = saved.trimmingCharacters(in: .whitespacesAndNewlines)
        let b = guide.trimmingCharacters(in: .whitespacesAndNewlines)
        if a == b { return true }
        return b.utf8.count > 60 && (57...60).contains(saved.utf8.count) && guide.hasPrefix(saved)
    }
}
