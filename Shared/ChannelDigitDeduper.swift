// ChannelDigitDeduper.swift
// GH #71 channel-number entry: folds the two deliveries of one key press
// into one digit.
//
// On Apple TV one physical digit key can reach ChannelNumberEntry twice:
// through SwiftUI's key press path and through the GameController keyboard
// fallback. The old filter dropped the same digit seen again within 0.15 s,
// which also dropped real repeats: "999" typed fast became "9" and tuned
// the 9th channel. The rule here pairs deliveries by source instead:
//
// - A digit from one path is the twin of the same digit from the OTHER path
//   within `pairWindow`, and each delivery pairs with at most one twin.
// - Two digits from the SAME path are always two presses. Each path reports
//   a key only on its down edge, and a key cannot go down again before it
//   comes up, so a path never repeats one press.
//
// No app singletons, no UIKit: Scripts/cast-hls-proxy-tests compiles this
// file directly and tests it.

import Foundation

struct ChannelDigitDeduper {
    /// The two paths deliver one press a few milliseconds apart. A real
    /// second press of the same key from a fast keypad still arrives on the
    /// same path as the first, so it never pairs, however short the gap.
    static let pairWindow: TimeInterval = 0.1

    private struct Delivery {
        let digit: Character
        let source: String
        let at: TimeInterval
    }

    /// Accepted deliveries whose twin from the other path has not arrived.
    private var unpaired: [Delivery] = []

    /// True when `digit` is a new press; false when it is the other path's
    /// copy of a press already counted. `time` is any monotonic seconds.
    mutating func accept(_ digit: Character, source: String, at time: TimeInterval) -> Bool {
        unpaired.removeAll { time - $0.at > Self.pairWindow }
        if let twin = unpaired.firstIndex(where: { $0.digit == digit && $0.source != source }) {
            unpaired.remove(at: twin)
            return false
        }
        unpaired.append(Delivery(digit: digit, source: source, at: time))
        return true
    }
}
