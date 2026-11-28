import Foundation
import UserNotifications

/// macOS notifications for auto-switch. Only a bundled app has a notification center: elsewhere (`swift run`) these do nothing.
enum SystemNotifications {
    private static var available: Bool { Bundle.main.bundleIdentifier != nil }

    /// Asked when the owner first turns auto-switch on for a tool.
    static func ask() {
        guard available else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard available else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
