import HeydayWidgetKit
import SwiftUI

/// Heyday Dawn palette & compact reusable components shared across both widgets.
/// Uses adaptive sRGB colors matching `App/Components/Theme.swift` without pulling
/// in the main app target or `ProtonNative`.
enum WidgetTheme {
    static let rose = Color(red: 0.878, green: 0.275, blue: 0.420)
    static let violet = Color(red: 0.580, green: 0.310, blue: 0.929)
    static let coral = Color(red: 0.933, green: 0.416, blue: 0.196)
    static let sun = Color(red: 0.875, green: 0.608, blue: 0.055)

    static var dawnGradient: LinearGradient {
        LinearGradient(
            colors: [violet, rose, coral],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static let avatarPalette: [Color] = [
        rose,
        violet,
        coral,
        sun,
        Color(red: 0.24, green: 0.56, blue: 0.88),
        Color(red: 0.16, green: 0.64, blue: 0.60),
        Color(red: 0.34, green: 0.66, blue: 0.40),
        Color(red: 0.62, green: 0.42, blue: 0.56),
    ]

    static func avatarColor(for index: Int) -> Color {
        avatarPalette[abs(index) % avatarPalette.count]
    }
}

struct WidgetAvatar: View {
    let initials: String
    let colorIndex: Int
    var size: CGFloat = 26

    var body: some View {
        Text(initials)
            .font(.system(size: size * 0.4, weight: .semibold, design: .rounded))
            .foregroundStyle(.white)
            .minimumScaleFactor(0.5)
            .lineLimit(1)
            .frame(width: size, height: size)
            .background(WidgetTheme.avatarColor(for: colorIndex).gradient, in: Circle())
            .widgetAccentable()
    }
}

struct WidgetBadgePill: View {
    let count: Int
    var color: Color = WidgetTheme.rose

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : "\(count)")
                .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(color.gradient, in: Capsule())
                .widgetAccentable()
        }
    }
}

struct WidgetHeaderBar: View {
    let title: String
    let systemImage: String
    let unreadCount: Int
    let screenerCount: Int
    var showsPrivacyLock: Bool = false
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.system(size: compact ? 12 : 13, weight: .semibold))
                .foregroundStyle(WidgetTheme.rose)
                .widgetAccentable()

            Text(title)
                .font(.system(size: compact ? 13 : 14, weight: .bold, design: .rounded))
                .lineLimit(1)

            if showsPrivacyLock {
                Image(systemName: "lock.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 4)

            if !compact && screenerCount > 0 {
                HStack(spacing: 3) {
                    Image(systemName: "hand.thumbsup.fill")
                        .font(.system(size: 9))
                    Text("\(screenerCount)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded).monospacedDigit())
                }
                .foregroundStyle(WidgetTheme.sun)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(WidgetTheme.sun.opacity(0.14), in: Capsule())
            }

            WidgetBadgePill(count: unreadCount)
        }
    }
}

struct WidgetEmptyState: View {
    let hasConnectedAccount: Bool
    var isPrivate: Bool = false
    var compact: Bool = false

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            Image(systemName: hasConnectedAccount ? "checkmark.circle.fill" : "envelope.badge")
                .font(.system(size: compact ? 22 : 28, weight: .medium))
                .foregroundStyle(WidgetTheme.dawnGradient)
                .widgetAccentable()

            Text(hasConnectedAccount ? "All caught up" : "Open Heyday")
                .font(.system(size: compact ? 13 : 15, weight: .semibold, design: .rounded))
                .foregroundStyle(.primary)

            if !compact {
                Text(
                    hasConnectedAccount
                        ? (isPrivate ? "No unread mail in Mebox" : "New mail in Mebox appears here")
                        : "Sign in to see your incoming mail"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

enum WidgetDateFormat {
    static func compact(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        let calendar = Calendar.current
        if calendar.isDateInYesterday(date) { return "1d" }
        let days = seconds / 86400
        if days < 7 { return "\(days)d" }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }
}
