import Foundation
import UIKit
#if os(iOS)
import BackgroundTasks
import UserNotifications
#endif

/// Tells the person that a requested title is ready while the app is closed: a local notification
/// on iPhone and iPad, from a background refresh that runs only while something is waited for.
/// Apple TV cannot be woken in the background, so there the notice is the banner shown the next
/// time the app opens.
enum MediaRequestBackground {
    static var identifier: String { (Bundle.main.bundleIdentifier ?? "app.molinete.aerio") + ".requests" }

    /// Before the app finishes launching. Not main-actor isolated: the system calls the handler on its own queue.
    static func register() {
        #if os(iOS)
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            handle(task)
        }
        #endif
    }

    #if os(iOS)
    private final class TaskBox: @unchecked Sendable {
        let task: BGTask
        init(_ task: BGTask) { self.task = task }
    }

    private static func handle(_ task: BGTask) {
        let box = TaskBox(task)
        let work = Task { @MainActor in
            await MediaServerManager.shared.checkRequestsInBackground()
            update()
            box.task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }
    #endif

    /// Schedules the check while something is waited for, and cancels it otherwise.
    @MainActor static func update() {
        #if os(iOS)
        let manager = MediaServerManager.shared
        // A title the media server never shows stops being checked after a bounded number of tries.
        let wanted = manager.seerrConnected && manager.config.notifyReady && !manager.pollWaiting.isEmpty
        if wanted {
            let request = BGAppRefreshTaskRequest(identifier: identifier)
            request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
            try? BGTaskScheduler.shared.submit(request)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        #endif
    }

    /// Asks once, when the person turns the notice on or connects the request server.
    static func requestPermission() async {
        #if os(iOS)
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        #endif
    }

    @MainActor static func notify(_ titles: [RequestedTitle]) {
        #if os(iOS)
        let center = UNUserNotificationCenter.current()
        for title in titles {
            let content = UNMutableNotificationContent()
            content.title = title.title
            content.body = "Ready to watch"
            content.sound = .default
            let request = UNNotificationRequest(identifier: "mediaserver.ready.\(title.key)", content: content, trigger: nil)
            center.add(request) { _ in }
        }
        #endif
    }
}
