import Combine
import Foundation
import UIKit
import UserNotifications
import BackgroundTasks

@MainActor
final class ReminderManager: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = ReminderManager()
    static let refreshTaskId = "com.tko80.aunglan.refresh"
    static let processingTaskId = "com.tko80.aunglan.sync"

    @Published var isAuthorized: Bool = false

    private let lastSigKey = "aunglan.latest.update.sig"
    private let apiURL = URL(string: "https://aunglan.alwaysdata.net/get_update.php")!
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var backgroundPollTask: Task<Void, Never>?

    private override init() {
        super.init()
    }

    func configure() {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        registerBackgroundTasks()
        scheduleBackgroundRefresh()
        Task {
            await requestPermissionIfNeeded(openSettingsIfDenied: false)
            await checkForUpdate(notifyIfChanged: false)
        }
    }

    @discardableResult
    func requestPermissionIfNeeded(openSettingsIfDenied: Bool) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        var authorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        if !authorized && settings.authorizationStatus == .notDetermined {
            do {
                authorized = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            } catch {
                authorized = false
            }
        }
        isAuthorized = authorized
        if !authorized && openSettingsIfDenied {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
        }
        return authorized
    }

    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.refreshTaskId, using: nil) { task in
            guard let refreshTask = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.scheduleBackgroundRefresh()
                let ok = await self.checkForUpdate(notifyIfChanged: true)
                refreshTask.setTaskCompleted(success: ok)
            }
            refreshTask.expirationHandler = {
                refreshTask.setTaskCompleted(success: false)
            }
        }

        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.processingTaskId, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                self.scheduleBackgroundRefresh()
                let ok = await self.checkForUpdate(notifyIfChanged: true)
                processingTask.setTaskCompleted(success: ok)
            }
            processingTask.expirationHandler = {
                processingTask.setTaskCompleted(success: false)
            }
        }
    }

    func scheduleBackgroundRefresh() {
        let refreshReq = BGAppRefreshTaskRequest(identifier: Self.refreshTaskId)
        refreshReq.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(refreshReq)

        let procReq = BGProcessingTaskRequest(identifier: Self.processingTaskId)
        procReq.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        procReq.requiresNetworkConnectivity = true
        try? BGTaskScheduler.shared.submit(procReq)
    }

    func handleDidEnterBackground() {
        scheduleBackgroundRefresh()
        endBackgroundPolling()

        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "AunglanUpdateSync") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundPolling()
            }
        }

        backgroundPollTask = Task { [weak self] in
            guard let self else { return }
            // Check immediately upon screen lock / background, then keep checking while iOS grants background execution time
            await self.checkForUpdate(notifyIfChanged: true)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                if Task.isCancelled { break }
                await self.checkForUpdate(notifyIfChanged: true)
            }
        }
    }

    func handleDidBecomeActive() {
        endBackgroundPolling()
        Task {
            await checkForUpdate(notifyIfChanged: false)
        }
    }

    private func endBackgroundPolling() {
        backgroundPollTask?.cancel()
        backgroundPollTask = nil
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }

    func recordKnownSignature(announcement: String, location: String, updatedAt: String) {
        let sig = "\(updatedAt)|\(location)|\(announcement)"
        UserDefaults.standard.set(sig, forKey: lastSigKey)
    }

    @discardableResult
    func checkForUpdate(notifyIfChanged: Bool) async -> Bool {
        var comps = URLComponents(url: apiURL, resolvingAgainstBaseURL: false)
        comps?.queryItems = [URLQueryItem(name: "t", value: String(Int(Date().timeIntervalSince1970 * 1000)))]
        guard let url = comps?.url else { return false }

        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 15

        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            guard
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                (json["success"] as? Bool) == true,
                let payload = json["data"] as? [String: Any]
            else {
                return false
            }

            let ann = (payload["announcement"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let loc = (payload["location"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let updatedAt = (payload["updated_at"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let sig = "\(updatedAt)|\(loc)|\(ann)"
            let prevSig = UserDefaults.standard.string(forKey: lastSigKey)
            UserDefaults.standard.set(sig, forKey: lastSigKey)

            if notifyIfChanged, let prevSig, prevSig != sig, (!ann.isEmpty || !loc.isEmpty) {
                await scheduleLockScreenReminder(announcement: ann, location: loc, updatedAt: updatedAt)
            }
            return true
        } catch {
            return false
        }
    }

    func scheduleLockScreenReminder(announcement: String, location: String, updatedAt: String) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        let authorized = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
        guard authorized else { return }

        let identifier = "aunglan.latest.update"
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        center.removeDeliveredNotifications(withIdentifiers: [identifier])

        let content = UNMutableNotificationContent()
        content.title = announcement.isEmpty ? "Aunglan" : announcement
        if !location.isEmpty {
            content.subtitle = "📌 Next — \(location)"
        }
        if !updatedAt.isEmpty {
            content.body = "🕐 \(updatedAt) MMT"
        } else if !location.isEmpty {
            content.body = "📌 Next — \(location)"
            content.subtitle = ""
        }
        content.sound = .default
        if #available(iOS 15.0, *) {
            content.interruptionLevel = .timeSensitive
        }

        // Using UNTimeIntervalNotificationTrigger (same local notification mechanism as EFM)
        // ensures reliable delivery on the iOS Lock Screen for unsigned IPAs.
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        try? await center.add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Task { @MainActor in
            if UIApplication.shared.applicationState == .active {
                // In-app card handles foreground display so we don't duplicate
                completionHandler([])
            } else {
                // Screen locked / background: show Lock Screen banner, list, and sound
                completionHandler([.banner, .list, .sound])
            }
        }
    }
}
