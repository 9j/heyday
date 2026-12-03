import HeydayWidgetKit
import SwiftUI
import WidgetKit

/// Privacy-first incoming mail widget: shows unread counts, Heyday workflow box counts,
/// and anonymized arrival timestamps while NEVER displaying sender names, email addresses,
/// subjects, or message previews.
struct PrivateMailWidgetView: View {
    let entry: HeydayMailEntry

    @Environment(\.widgetFamily) private var family

    private var snapshot: WidgetSnapshot { entry.snapshot }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            case .systemExtraLarge:
                extraLargeView
            #if os(iOS)
            case .accessoryCircular:
                accessoryCircularView
            case .accessoryRectangular:
                accessoryRectangularView
            case .accessoryInline:
                accessoryInlineView
            #endif
            default:
                mediumView
            }
        }
        .widgetURL(WidgetDeepLink.mebox.url)
    }

    // MARK: - Small

    private var smallView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "envelope.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(WidgetTheme.rose)
                    .widgetAccentable()
                Spacer()
                Image(systemName: "lock.fill")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 2)

            if !snapshot.hasConnectedAccount {
                WidgetEmptyState(hasConnectedAccount: false, isPrivate: true, compact: true)
            } else if snapshot.unreadMeboxCount == 0 {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(WidgetTheme.dawnGradient)
                    .widgetAccentable()
                Text("All caught up")
                    .font(.system(size: 14, weight: .bold, design: .rounded))
                Text(snapshot.screenerCount > 0 ? "\(snapshot.screenerCount) in Screener" : "No unread mail")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else {
                Text("\(snapshot.unreadMeboxCount)")
                    .font(.system(size: 40, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(WidgetTheme.dawnGradient)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
                    .widgetAccentable()

                Text(snapshot.unreadMeboxCount == 1 ? "New email" : "New emails")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .foregroundStyle(.primary)

                if let latestDate = snapshot.privateArrivalDates.first?.date {
                    Text("Latest · \(WidgetDateFormat.compact(latestDate, now: entry.date))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    // MARK: - Medium

    private var mediumView: some View {
        HStack(spacing: 14) {
            // Left private unread hero
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(WidgetTheme.rose)
                    Text("Private")
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 2)

                if !snapshot.hasConnectedAccount {
                    Text("—")
                        .font(.system(size: 34, weight: .bold, design: .rounded))
                        .foregroundStyle(.secondary)
                    Text("Open Heyday")
                        .font(.caption.weight(.semibold))
                } else {
                    Text("\(snapshot.unreadMeboxCount)")
                        .font(.system(size: 42, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(WidgetTheme.dawnGradient)
                        .minimumScaleFactor(0.6)
                        .lineLimit(1)
                        .widgetAccentable()

                    Text(unreadLabel)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let latestDate = snapshot.privateArrivalDates.first?.date {
                        Text("Latest · \(WidgetDateFormat.compact(latestDate, now: entry.date))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Contents hidden")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: 112, maxHeight: .infinity, alignment: .leading)

            // Right 2x2 private box grid
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    privateBoxTile(title: "Mebox", count: snapshot.unreadMeboxCount, icon: "tray.fill", color: WidgetTheme.rose, destination: .mebox)
                    privateBoxTile(title: "Screener", count: snapshot.screenerCount, icon: "hand.thumbsup.fill", color: WidgetTheme.sun, destination: .screener)
                }
                HStack(spacing: 8) {
                    privateBoxTile(title: "Reply Later", count: snapshot.replyLaterCount, icon: "clock.fill", color: WidgetTheme.coral, destination: .replyLater)
                    privateBoxTile(title: "Set Aside", count: snapshot.setAsideCount, icon: "pin.fill", color: WidgetTheme.violet, destination: .setAside)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Large

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 12) {
            WidgetHeaderBar(
                title: "Heyday Mail",
                systemImage: "tray.fill",
                unreadCount: snapshot.unreadMeboxCount,
                screenerCount: 0,
                showsPrivacyLock: true
            )

            // 2x2 clickable workflow tiles
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    privateBoxTile(title: "Mebox Unread", count: snapshot.unreadMeboxCount, icon: "tray.fill", color: WidgetTheme.rose, destination: .mebox)
                    privateBoxTile(title: "Screener", count: snapshot.screenerCount, icon: "hand.thumbsup.fill", color: WidgetTheme.sun, destination: .screener)
                }
                HStack(spacing: 8) {
                    privateBoxTile(title: "Reply Later", count: snapshot.replyLaterCount, icon: "clock.fill", color: WidgetTheme.coral, destination: .replyLater)
                    privateBoxTile(title: "Set Aside", count: snapshot.setAsideCount, icon: "pin.fill", color: WidgetTheme.violet, destination: .setAside)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Recent Activity")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label("Contents Hidden", systemImage: "eye.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !snapshot.hasConnectedAccount || snapshot.privateArrivalDates.isEmpty {
                    WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount, isPrivate: true, compact: true)
                } else {
                    ForEach(Array(snapshot.privateArrivalDates.prefix(4)), id: \.id) { arrival in
                        anonymizedActivityRow(date: arrival.date, isSeen: arrival.isSeen)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Extra Large (iPad & macOS)

    private var extraLargeView: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                WidgetHeaderBar(
                    title: "Heyday Mail",
                    systemImage: "tray.fill",
                    unreadCount: snapshot.unreadMeboxCount,
                    screenerCount: 0,
                    showsPrivacyLock: true
                )

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(snapshot.unreadMeboxCount)")
                        .font(.system(size: 46, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(WidgetTheme.dawnGradient)
                        .widgetAccentable()
                    VStack(alignment: .leading, spacing: 2) {
                        Text(unreadLabel)
                            .font(.headline)
                        Text("Senders & subjects are hidden")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        privateBoxTile(title: "Mebox Unread", count: snapshot.unreadMeboxCount, icon: "tray.fill", color: WidgetTheme.rose, destination: .mebox)
                        privateBoxTile(title: "Screener", count: snapshot.screenerCount, icon: "hand.thumbsup.fill", color: WidgetTheme.sun, destination: .screener)
                    }
                    HStack(spacing: 8) {
                        privateBoxTile(title: "Reply Later", count: snapshot.replyLaterCount, icon: "clock.fill", color: WidgetTheme.coral, destination: .replyLater)
                        privateBoxTile(title: "Set Aside", count: snapshot.setAsideCount, icon: "pin.fill", color: WidgetTheme.violet, destination: .setAside)
                    }
                }
            }
            .frame(maxWidth: .infinity)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Recent Activity")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Label("Private", systemImage: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if !snapshot.hasConnectedAccount || snapshot.privateArrivalDates.isEmpty {
                    WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount, isPrivate: true)
                } else {
                    ForEach(Array(snapshot.privateArrivalDates.prefix(6)), id: \.id) { arrival in
                        anonymizedActivityRow(date: arrival.date, isSeen: arrival.isSeen)
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - iOS Lock Screen Accessories

    #if os(iOS)
    private var accessoryCircularView: some View {
        ZStack {
            AccessoryWidgetBackground()
            VStack(spacing: 1) {
                Image(systemName: snapshot.unreadMeboxCount > 0 ? "envelope.badge.fill" : "envelope.open")
                    .font(.system(size: 14, weight: .semibold))
                Text("\(snapshot.unreadMeboxCount)")
                    .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                    .minimumScaleFactor(0.6)
            }
        }
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                Text("Heyday Mail")
                    .font(.caption2.weight(.bold))
            }
            Text(snapshot.unreadMeboxCount > 0 ? "\(snapshot.unreadMeboxCount) unread" : "All caught up")
                .font(.headline)
                .lineLimit(1)
            if snapshot.screenerCount > 0 {
                Text("\(snapshot.screenerCount) waiting in Screener")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let date = snapshot.privateArrivalDates.first?.date {
                Text("Last arrival · \(WidgetDateFormat.compact(date, now: entry.date))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessoryInlineView: some View {
        if !snapshot.hasConnectedAccount {
            Label("Heyday Mail", systemImage: "envelope")
        } else if snapshot.unreadMeboxCount > 0 {
            Label(
                snapshot.unreadMeboxCount == 1 ? "1 new email" : "\(snapshot.unreadMeboxCount) new emails",
                systemImage: "envelope.badge.fill"
            )
        } else {
            Label("No new mail", systemImage: "checkmark.circle")
        }
    }
    #endif

    // MARK: - Helpers

    private var unreadLabel: String {
        switch snapshot.unreadMeboxCount {
        case 0: "All caught up"
        case 1: "New email"
        default: "New emails"
        }
    }

    private func privateBoxTile(title: String, count: Int, icon: String, color: Color, destination: WidgetDeepLink) -> some View {
        Link(destination: destination.url) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(color)
                        .widgetAccentable()
                    Spacer()
                    Text("\(count)")
                        .font(.system(size: 16, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(count > 0 ? .primary : .secondary)
                }
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func anonymizedActivityRow(date: Date?, isSeen: Bool) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isSeen ? Color.secondary.opacity(0.35) : WidgetTheme.rose)
                .frame(width: 7, height: 7)
                .widgetAccentable()

            Text(isSeen ? "Read email" : "New email")
                .font(.system(size: 12, weight: isSeen ? .regular : .semibold))
                .foregroundStyle(isSeen ? .secondary : .primary)

            // Subtle privacy-masked bar visually reinforcing hidden content without leaking data.
            Capsule()
                .fill(Color.primary.opacity(0.09))
                .frame(maxWidth: .infinity, maxHeight: 6)

            Text(WidgetDateFormat.compact(date, now: entry.date))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
