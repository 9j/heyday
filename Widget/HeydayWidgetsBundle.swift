import HeydayWidgetKit
import SwiftUI
import WidgetKit

struct HeydayMailEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
}

struct HeydayMailTimelineProvider: TimelineProvider {
    private let store = WidgetSnapshotStore()

    func placeholder(in context: Context) -> HeydayMailEntry {
        HeydayMailEntry(date: Date(), snapshot: .sample())
    }

    func getSnapshot(in context: Context, completion: @escaping (HeydayMailEntry) -> Void) {
        if context.isPreview {
            let live = store.load()
            let preview = live.hasConnectedAccount ? live : .sample()
            completion(HeydayMailEntry(date: Date(), snapshot: preview))
            return
        }
        completion(HeydayMailEntry(date: Date(), snapshot: store.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<HeydayMailEntry>) -> Void) {
        let now = Date()
        let snapshot = store.load()
        let entry = HeydayMailEntry(date: now, snapshot: snapshot)
        // Refresh relative timestamps every 15 minutes; the main app also pushes
        // immediate reloads via `WidgetCenter.shared.reloadAllTimelines()`.
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now)
            ?? now.addingTimeInterval(15 * 60)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}

/// Content-visible incoming mail widget (Small, Medium, Large, Extra Large, Lock Screen).
struct HeydayRecentMailWidget: Widget {
    let kind = HeydayWidgetConstants.visibleWidgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: HeydayMailTimelineProvider()) { entry in
            VisibleMailWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Recent Mail")
        .description("See your latest incoming emails, senders, and previews.")
        .supportedFamilies(Self.supportedFamilies)
    }

    private static var supportedFamilies: [WidgetFamily] {
        #if os(iOS)
        [
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
            .accessoryRectangular,
            .accessoryInline,
        ]
        #else
        [
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
        ]
        #endif
    }
}

/// Privacy-mode incoming mail widget: hides senders, subjects, and previews while
/// keeping unread counts, Screener/Reply Later/Set Aside counts, and activity visible.
struct HeydayPrivateMailWidget: Widget {
    let kind = HeydayWidgetConstants.privateWidgetKind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: HeydayMailTimelineProvider()) { entry in
            PrivateMailWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Private Mail")
        .description("See unread mail counts and activity without exposing message contents.")
        .supportedFamilies(Self.supportedFamilies)
    }

    private static var supportedFamilies: [WidgetFamily] {
        #if os(iOS)
        [
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
            .accessoryCircular,
            .accessoryRectangular,
            .accessoryInline,
        ]
        #else
        [
            .systemSmall,
            .systemMedium,
            .systemLarge,
            .systemExtraLarge,
        ]
        #endif
    }
}

@main
struct HeydayWidgetsBundle: WidgetBundle {
    var body: some Widget {
        HeydayRecentMailWidget()
        HeydayPrivateMailWidget()
    }
}
