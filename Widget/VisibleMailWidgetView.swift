import HeydayWidgetKit
import SwiftUI
import WidgetKit

/// Content-visible incoming mail widget: displays sender, subject, preview snippet,
/// unread indicators, and clickable deep links across every Home Screen, Desktop,
/// and Lock Screen widget size.
struct VisibleMailWidgetView: View {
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
        VStack(alignment: .leading, spacing: 8) {
            WidgetHeaderBar(
                title: "Mebox",
                systemImage: "tray.fill",
                unreadCount: snapshot.unreadMeboxCount,
                screenerCount: 0,
                compact: true
            )

            if !snapshot.hasConnectedAccount || snapshot.items.isEmpty {
                WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount, compact: true)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(snapshot.items.prefix(2))) { item in
                        compactMailRow(item)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Medium

    private var mediumView: some View {
        VStack(alignment: .leading, spacing: 8) {
            WidgetHeaderBar(
                title: "Mebox",
                systemImage: "tray.fill",
                unreadCount: snapshot.unreadMeboxCount,
                screenerCount: snapshot.screenerCount
            )

            if !snapshot.hasConnectedAccount || snapshot.items.isEmpty {
                WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount)
            } else {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(Array(snapshot.items.prefix(3))) { item in
                        Link(destination: item.deepLinkURL) {
                            detailedMailRow(item, showsPreview: false)
                        }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: - Large

    private var largeView: some View {
        VStack(alignment: .leading, spacing: 10) {
            WidgetHeaderBar(
                title: "Mebox",
                systemImage: "tray.fill",
                unreadCount: snapshot.unreadMeboxCount,
                screenerCount: snapshot.screenerCount
            )

            if !snapshot.hasConnectedAccount || snapshot.items.isEmpty {
                WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount)
            } else {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(Array(snapshot.items.prefix(5))) { item in
                        Link(destination: item.deepLinkURL) {
                            detailedMailRow(item, showsPreview: true)
                        }
                    }
                }
                Spacer(minLength: 0)
                footerBoxesBar
            }
        }
    }

    // MARK: - Extra Large (iPad & macOS)

    private var extraLargeView: some View {
        HStack(alignment: .top, spacing: 16) {
            // Left hero summary + featured latest conversation
            VStack(alignment: .leading, spacing: 10) {
                WidgetHeaderBar(
                    title: "Mebox",
                    systemImage: "tray.fill",
                    unreadCount: snapshot.unreadMeboxCount,
                    screenerCount: snapshot.screenerCount
                )

                if let featured = snapshot.items.first {
                    Link(destination: featured.deepLinkURL) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                WidgetAvatar(initials: featured.senderInitials, colorIndex: featured.avatarColorIndex, size: 30)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(featured.displaySender)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(WidgetDateFormat.compact(featured.date, now: entry.date))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 0)
                                if !featured.isSeen {
                                    Circle()
                                        .fill(WidgetTheme.rose)
                                        .frame(width: 7, height: 7)
                                }
                            }

                            Text(featured.displaySubject)
                                .font(.system(size: 14, weight: featured.isSeen ? .medium : .bold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)

                            if !featured.preview.isEmpty {
                                Text(featured.preview)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(4)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                } else {
                    WidgetEmptyState(hasConnectedAccount: snapshot.hasConnectedAccount)
                }

                footerBoxesBar
            }
            .frame(maxWidth: .infinity)

            Divider()

            // Right column: up to 6 recent conversations
            VStack(alignment: .leading, spacing: 8) {
                Text("Recent")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                let rest = snapshot.items.count > 1 ? Array(snapshot.items.dropFirst().prefix(5)) : []
                if rest.isEmpty {
                    Spacer()
                    Text("No more messages")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                    Spacer()
                } else {
                    ForEach(rest) { item in
                        Link(destination: item.deepLinkURL) {
                            detailedMailRow(item, showsPreview: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: - iOS Lock Screen Accessories

    #if os(iOS)
    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: "tray.fill")
                    .font(.caption2.weight(.semibold))
                Text(snapshot.unreadMeboxCount > 0 ? "Mebox · \(snapshot.unreadMeboxCount) new" : "Mebox")
                    .font(.caption2.weight(.bold))
                Spacer(minLength: 0)
                if let date = snapshot.items.first?.date {
                    Text(WidgetDateFormat.compact(date, now: entry.date))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let latest = snapshot.items.first {
                Text(latest.displaySender)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(latest.displaySubject)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                Text(snapshot.hasConnectedAccount ? "All caught up" : "Open Heyday")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var accessoryInlineView: some View {
        if let latest = snapshot.unreadItems.first {
            Label("\(snapshot.unreadMeboxCount) · \(latest.displaySender)", systemImage: "envelope.badge.fill")
        } else if snapshot.hasConnectedAccount {
            Label("All caught up", systemImage: "checkmark.circle")
        } else {
            Label("Heyday Mail", systemImage: "envelope")
        }
    }
    #endif

    // MARK: - Row & Footer Helpers

    private func compactMailRow(_ item: WidgetMailItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if !item.isSeen {
                    Circle()
                        .fill(WidgetTheme.rose)
                        .frame(width: 6, height: 6)
                        .widgetAccentable()
                }
                Text(item.displaySender)
                    .font(.system(size: 12, weight: item.isSeen ? .medium : .bold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text(WidgetDateFormat.compact(item.date, now: entry.date))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(item.displaySubject)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func detailedMailRow(_ item: WidgetMailItem, showsPreview: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            WidgetAvatar(initials: item.senderInitials, colorIndex: item.avatarColorIndex, size: showsPreview ? 28 : 24)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 4) {
                    if !item.isSeen {
                        Circle()
                            .fill(WidgetTheme.rose)
                            .frame(width: 6, height: 6)
                            .widgetAccentable()
                    }
                    Text(item.displaySender)
                        .font(.system(size: 12, weight: item.isSeen ? .medium : .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if item.messageCount > 1 {
                        Text("\(item.messageCount)")
                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if item.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                    }

                    Text(WidgetDateFormat.compact(item.date, now: entry.date))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(item.displaySubject)
                    .font(.system(size: 12, weight: item.isSeen ? .regular : .semibold))
                    .foregroundStyle(item.isSeen ? .secondary : .primary)
                    .lineLimit(1)

                if showsPreview && !item.preview.isEmpty {
                    Text(item.preview)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var footerBoxesBar: some View {
        HStack(spacing: 6) {
            boxChip(title: "Screener", count: snapshot.screenerCount, icon: "hand.thumbsup.fill", color: WidgetTheme.sun, destination: .screener)
            boxChip(title: "Reply Later", count: snapshot.replyLaterCount, icon: "clock.fill", color: WidgetTheme.coral, destination: .replyLater)
            boxChip(title: "Set Aside", count: snapshot.setAsideCount, icon: "pin.fill", color: WidgetTheme.violet, destination: .setAside)
        }
    }

    private func boxChip(title: String, count: Int, icon: String, color: Color, destination: WidgetDeepLink) -> some View {
        Link(destination: destination.url) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(color)
                    .widgetAccentable()
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                Text("\(count)")
                    .font(.system(size: 11, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(count > 0 ? .primary : .secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}
