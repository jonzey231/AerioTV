//
//  StandardFiller.swift
//  Aerio
//
//  Dispatcharr's guide grid invents six 4 hour blocks a day, titled with the
//  channel name, for every channel with no guide assigned (ids
//  "dummy-standard-..."). The guide already draws the channel name on a row
//  with no programs, so storing them only grows the cache: about 800,000 of
//  1.13 million rows on a 7,891 channel lineup (measured on Android).
//  The user's own dummy EPG sources ("dummy-custom-...") are real guide data.
//
//  Port of the Android StandardFiller. Foundation only, so
//  Scripts/filler-tests compiles it as is.
//

import Foundation

enum StandardFiller {
    static let length: TimeInterval = 4 * 3600
    /// Names per query while removing what earlier builds stored.
    static let namesPerBatch = 50

    static func isStandard(id: String?) -> Bool {
        id?.hasPrefix("dummy-standard-") == true
    }

    /// A stored row has no server id, so it is recognized by shape: titled
    /// with its own channel's name and exactly one filler block long.
    static func isStored(title: String, channelName: String?, start: Date, end: Date) -> Bool {
        guard let channelName, !channelName.isEmpty, title == channelName else { return false }
        return abs(end.timeIntervalSince(start) - length) < 1
    }
}
