//
//  GuideStorageSampler.swift
//  Aerio
//
//  Reads what `GuideStorage` needs from the guide cache and the device. Only
//  the active playlist can be sampled: its channels carry the catch-up reach.
//

import Foundation
import SwiftData

enum GuideStorageSampler {
    /// Nil when this is not the active Dispatcharr playlist or nothing is
    /// cached for it yet.
    @MainActor
    static func sample(server: ServerConnection, container: ModelContainer) async -> GuideStorageSample? {
        guard !server.isGone, server.type == .dispatcharrAPI,
              ChannelStore.shared.activeServer?.id == server.id else { return nil }
        let serverID = server.id.uuidString
        let reach = ChannelStore.shared.channels.map { min($0.catchupDays, 30) }.max() ?? 0
        // A lineup with no catch-up still keeps a day of past programs.
        let serverPastDays = max(reach, 1)
        let pastDaysLimit = CatchupHistoryLimit.capped(channelDays: serverPastDays,
                                                       limitDays: CatchupHistoryLimit.stored)
        let rewindOn = UserDefaults.standard.bool(forKey: "liveRewindEnabled")
        let depth = UserDefaults.standard.integer(forKey: "liveRewindDepthMinutes")

        return await Task.detached(priority: .utility) { () -> GuideStorageSample? in
            let ctx = ModelContext(container)
            ctx.autosaveEnabled = false
            func count(_ predicate: Predicate<EPGProgram>) -> Int {
                (try? ctx.fetchCount(FetchDescriptor<EPGProgram>(predicate: predicate))) ?? 0
            }
            let cached = count(#Predicate<EPGProgram> { $0.serverID == serverID })
            let now = Date()
            var byDay: [Int: Int] = [:]
            for day in 0..<60 {
                let start = now.addingTimeInterval(Double(day) * 86_400)
                let end = start.addingTimeInterval(86_400)
                let n = count(#Predicate<EPGProgram> {
                    $0.serverID == serverID && $0.startTime >= start && $0.startTime < end
                })
                if n > 0 { byDay[day] = n }
            }
            let perDay = byDay[0] ?? 0
            guard cached > 0, perDay > 0 else { return nil }

            var upcoming = FetchDescriptor<EPGProgram>(predicate: #Predicate<EPGProgram> {
                $0.serverID == serverID && $0.startTime >= now
            })
            upcoming.fetchLimit = 2_000
            let rows = (try? ctx.fetch(upcoming)) ?? []
            let text = rows.reduce(0) { total, p in
                total + p.serverID.utf8.count * 5 + p.channelID.utf8.count * 3 + p.title.utf8.count
                    + p.programDescription.utf8.count + p.category.utf8.count + p.posterURL.utf8.count
                    + (p.subTitle?.utf8.count ?? 0)
            }
            let bytes = GuideStorage.programBytes(averageText: rows.isEmpty ? 0 : Double(text) / Double(rows.count))
            let attributes = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
            let free = (attributes?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0

            let sample = GuideStorageSample(
                programsPerDay: perDay,
                cachedPrograms: cached,
                freeBytes: free,
                pastDaysLimit: pastDaysLimit,
                daysAheadSeen: GuideStorage.horizonDays(programsByDay: byDay),
                bytesPerProgram: bytes,
                serverPastDays: serverPastDays,
                rewindReserveBytes: GuideStorage.rewindReserveBytes(
                    enabled: rewindOn, depthMinutes: depth > 0 ? depth : 30,
                    availableBytes: free + Int64(cached) * bytes))
            debugLog("[GUIDE] guide size: \(sample)")
            return sample
        }.value
    }
}
