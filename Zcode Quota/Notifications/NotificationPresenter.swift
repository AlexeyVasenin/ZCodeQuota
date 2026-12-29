import Foundation
import os
import UserNotifications

/// Presents notifications while the menu bar app runs, so banners show
/// instead of being swallowed.
nonisolated final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    /// The single retained instance assigned as the center's delegate (the
    /// center holds its delegate weakly).
    static let shared = NotificationDelegate()

    private override init() {
        super.init()
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// Posts quota alerts as local user notifications.
nonisolated enum QuotaNotifier {
    private static let logger = Logger(subsystem: "dev.zcode-quota", category: "alerts")

    /// Requests alert+sound authorization. Returns whether it was granted.
    @discardableResult
    static func requestAuthorizationIfNeeded() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
        if !granted {
            logger.error("notification authorization denied")
        }
        return granted
    }

    /// Posts one alert immediately (errors are logged, never thrown).
    static func post(_ alert: QuotaAlert) async {
        let content = UNMutableNotificationContent()
        content.title = "ZCode Quota"
        switch alert {
        case .lowQuota(let percent):
            content.body = "Only \(percent)% of the 5-hour quota remaining"
        case .quotaReset:
            content.body = "5-hour quota has been reset"
        }
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "quota-alert-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        do {
            try await UNUserNotificationCenter.current().add(request)
        } catch {
            logger.error("failed to post notification: \(error.localizedDescription, privacy: .public)")
        }
    }
}
