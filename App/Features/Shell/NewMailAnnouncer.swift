import HeydayKit
import os
import SwiftUI
import UserNotifications

extension View {
    /// Keeps the app's badge at the total unread Mebox conversations across all
    /// connected accounts, and posts a notification for each newly arrived
    /// conversation the person asked to be told about.
    func announcesNewMail(services: AppServices) -> some View {
        modifier(NewMailAnnouncer(services: services))
    }
}

/// The app's dealings with the system's notifications and Home Screen / Dock badge.
enum NewMail {
    /// Says when something was announced, and whether the system let it through.
    /// Never says what or from whom.
    private static let log = Logger(subsystem: "app.heyday.mac", category: "notifications")

    /// Asks the system for leave to notify. The system asks the person the first
    /// time and remembers the answer; declining is a choice, not an error.
    @discardableResult
    static func askToNotify() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) == true
    }

    /// Checks whether notifications are already permitted without presenting a permission prompt.
    /// Used during background wakes when UI prompts cannot be shown.
    static func canNotifyWithoutPrompt() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional:
            return true
        default:
            return false
        }
    }

    /// Updates the count on the Dock icon or Home Screen icon.
    @MainActor
    static func showBadge(_ count: Int) async {
        #if os(macOS)
        NSApp.dockTile.badgeLabel = count == 0 ? nil : String(count)
        #else
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
        #endif
    }

    /// Posts local notifications for newly arrived conversations and returns how many
    /// requests were delivered to `UNUserNotificationCenter`.
    @discardableResult
    static func notify(
        about arrivals: [Conversation],
        accountID: MailAccount.ID,
        accountEmail: String?,
        allowPrompt: Bool
    ) async -> Int {
        guard !arrivals.isEmpty else { return 0 }
        let allowed = allowPrompt ? await askToNotify() : await canNotifyWithoutPrompt()
        guard allowed else {
            log.info("\(arrivals.count, privacy: .public) to announce, but notifications are not allowed for Heyday")
            return 0
        }

        log.info("Announcing \(arrivals.count, privacy: .public)")
        var posted = 0
        for conversation in arrivals {
            let content = UNMutableNotificationContent()
            content.title = conversation.latest.from?.displayName ?? "New email"
            if let accountEmail {
                content.subtitle = "\(conversation.subject) — \(accountEmail)"
            } else {
                content.subtitle = conversation.subject
            }
            content.body = conversation.latest.preview
            content.sound = .default
            let identifier = "\(accountID)|\(conversation.id)"
            do {
                try await UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
                )
                posted += 1
            } catch {
                log.error("Failed to schedule notification: \(error.localizedDescription, privacy: .public)")
            }
        }
        return posted
    }
}

private struct NewMailAnnouncer: ViewModifier {
    let services: AppServices

    func body(content: Content) -> some View {
        let unseen = services.totalUnseenMeboxCount
        let byAccount = services.unseenToAnnounceByAccount

        content
            .onChange(of: unseen, initial: true) {
                if let unseen {
                    Task { await NewMail.showBadge(unseen) }
                }
            }
            .onChange(of: byAccount, initial: true) {
                Task { await services.syncBadgeAndAnnounceNewMail(allowPrompt: true) }
            }
    }
}
