import Foundation

// Words the media server screens show, kept out of the SwiftUI files so the tests can run them.
// Foundation only.

/// What a request's row in My Requests says, and the note after sending one.
enum MSRequestCopy {
    static func label(_ r: OpenRequest, now: Date = Date()) -> String {
        switch r.state {
        case .awaitingApproval: return "Waiting for approval"
        case .searching: return "Searching"
        case .downloading: return DownloadEta.label(percent: r.percent ?? 0, finishesAt: r.finishesAt, now: now)
        case .notOnServerYet: return "Not in \(ServerNaming.requests) yet"
        case .ready: return "Ready"
        case .declined: return "Declined"
        case .failed: return "Failed"
        }
    }

    static func result(_ r: SeerrRequestResult) -> String {
        switch r {
        case .sent: return "Request sent."
        case .alreadyRequested: return "Already requested."
        case .notAllowed: return "This account is not allowed to request that."
        case .signedOut: return "Signed out of the request server. Connect it again in Settings."
        case .failed: return "The request could not be sent. Try again."
        }
    }
}

/// The line that says when a show's next episode comes out, in the person's calendar.
enum NextEpisodeText {
    static func of(_ next: SeerrNextEpisode?, now: Date = Date(), calendar cal: Calendar = .current) -> String? {
        let today = DayStamp(now, calendar: cal)
        return NextEpisodeLabel.of(next, today: today) { day in
            var comps = DateComponents()
            comps.year = day.year; comps.month = day.month; comps.day = day.day
            guard let date = cal.date(from: comps) else { return "\(day.month)/\(day.day)" }
            return date.formatted(date: .abbreviated, time: .omitted)
        }
    }
}
