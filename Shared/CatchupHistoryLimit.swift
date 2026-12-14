//
//  CatchupHistoryLimit.swift
//  Aerio
//
//  Settings > Live TV > Catch-up History: how many days of past programs this
//  device keeps. It can only shorten what the server offers for a channel.
//  Device-local: not synced and not per profile.
//
//  Port of the Android CatchupHistoryLimit. Foundation only, so
//  Scripts/history-tests compiles it as is.
//

import Foundation

enum CatchupHistoryLimit {
    static let key = "guide.catchupHistoryDays"
    /// 0 is All.
    static let choices = [1, 3, 7, 14, 0]

    static func label(_ days: Int) -> String {
        switch days {
        case 0: return "All"
        case 1: return "1 Day"
        default: return "\(days) Days"
        }
    }

    static var stored: Int { max(UserDefaults.standard.integer(forKey: key), 0) }

    /// A channel's catch-up days after the limit. 0 (no archive) stays 0.
    static func capped(channelDays: Int, limitDays: Int) -> Int {
        limitDays > 0 ? min(channelDays, limitDays) : channelDays
    }
}
