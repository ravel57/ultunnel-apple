import Foundation
import UserNotifications

public enum EventNotifier {
    public static func requestPermissionIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else {
            return
        }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    public static func notifyServerSwitched(to profileName: String) async {
        guard await SharedPreferences.eventNotifications.get() else {
            return
        }
        await post(
            identifier: "ultunnel.server_switched",
            title: String(localized: "Switched to another server"),
            body: String(localized: "Connected to \"\(profileName)\": the previous server stopped responding")
        )
    }

    public static func notifyDisconnected(reason: String? = nil) async {
        guard await SharedPreferences.eventNotifications.get() else {
            return
        }
        let body = reason ?? String(localized: "VPN connection was interrupted")
        await post(
            identifier: "ultunnel.disconnected",
            title: String(localized: "VPN disconnected"),
            body: body
        )
    }

    private static func post(identifier: String, title: String, body: String) async {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        try? await UNUserNotificationCenter.current().add(request)
    }
}
