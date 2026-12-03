import HeydayKit
import HeydayWidgetKit
import SwiftUI
import WidgetKit

extension AppServices {
    /// Builds a fresh `WidgetSnapshot` from every connected workspace's Mebox, Screener,
    /// Reply Later, and Set Aside state. Pure projection over already-memoized workspace indexes.
    func makeWidgetSnapshot(now: Date = Date()) -> WidgetSnapshot {
        let workspaces = connectedWorkspaces
        guard !workspaces.isEmpty else {
            return WidgetSnapshot(
                updatedAt: now,
                hasConnectedAccount: !slots.isEmpty,
                accountCount: slots.count
            )
        }

        var unreadMebox = 0
        var screener = 0
        var replyLater = 0
        var setAside = 0
        var items: [WidgetMailItem] = []

        for workspace in workspaces {
            unreadMebox += workspace.unseenMeboxConversations?.count ?? 0
            screener += workspace.waitingSenders.count
            replyLater += workspace.badge(for: .appFolder(.replyLater))
            setAside += workspace.badge(for: .appFolder(.setAside))

            let meboxConversations = workspace.conversations(for: .box(.mebox))
            for conversation in meboxConversations.prefix(HeydayWidgetConstants.maxStoredItems) {
                let latest = conversation.latest
                let sender = latest.from
                items.append(WidgetMailItem(
                    accountID: workspace.account.id,
                    accountEmail: workspace.account.sender.address,
                    conversationID: conversation.id,
                    senderName: sender?.name ?? "",
                    senderAddress: sender?.address ?? "",
                    subject: conversation.subject,
                    preview: latest.preview,
                    date: latest.date ?? latest.received,
                    isSeen: conversation.isSeen,
                    hasAttachments: conversation.hasAttachments,
                    messageCount: conversation.messages.count
                ))
            }
        }

        items.sort { lhs, rhs in
            let lDate = lhs.date ?? .distantPast
            let rDate = rhs.date ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.id < rhs.id
        }

        return WidgetSnapshot(
            updatedAt: now,
            hasConnectedAccount: true,
            accountCount: slots.count,
            unreadMeboxCount: unreadMebox,
            screenerCount: screener,
            replyLaterCount: replyLater,
            setAsideCount: setAside,
            items: Array(items.prefix(HeydayWidgetConstants.maxStoredItems))
        )
    }

    /// Builds and writes a fresh widget snapshot immediately, then asks WidgetKit to reload.
    /// Awaits the disk write so iOS background sync finishes persisting before suspension.
    @discardableResult
    func publishWidgetSnapshotNow(now: Date = Date()) async -> Bool {
        let snapshot = makeWidgetSnapshot(now: now)
        let saved = await Task.detached(priority: .utility) {
            WidgetSnapshotStore().save(snapshot)
        }.value
        if saved {
            WidgetCenter.shared.reloadAllTimelines()
        }
        return saved
    }

    /// Handles a `heyday://` deep link from a widget tap. If the target account is still
    /// restoring on cold launch, remembers the link and applies it once connected.
    func handleWidgetURL(_ url: URL) {
        guard let link = WidgetDeepLink(url: url) else { return }
        if !applyWidgetDeepLinkIfReady(link) {
            pendingWidgetDeepLink = link
        }
    }

    func flushPendingWidgetDeepLinkIfReady() {
        guard let pending = pendingWidgetDeepLink else { return }
        if applyWidgetDeepLinkIfReady(pending) {
            pendingWidgetDeepLink = nil
        }
    }

    @discardableResult
    private func applyWidgetDeepLinkIfReady(_ link: WidgetDeepLink) -> Bool {
        switch link {
        case .mebox:
            guard let workspace = activeWorkspace else { return false }
            workspace.navigation.send(.listingChosen(.box(.mebox)))
            return true
        case .screener:
            guard let workspace = activeWorkspace else { return false }
            workspace.navigation.send(.listingChosen(.screener))
            return true
        case .replyLater:
            guard let workspace = activeWorkspace else { return false }
            workspace.navigation.send(.listingChosen(.appFolder(.replyLater)))
            return true
        case .setAside:
            guard let workspace = activeWorkspace else { return false }
            workspace.navigation.send(.listingChosen(.appFolder(.setAside)))
            return true
        case .conversation(let accountID, let conversationID):
            if slot(for: accountID) != nil {
                selectAccount(accountID)
            }
            guard let workspace = workspace(for: accountID) ?? activeWorkspace else { return false }
            workspace.navigation.send(.listingChosen(.box(.mebox)))
            workspace.navigation.send(.selectionChanged([conversationID]))
            return true
        }
    }
}

extension View {
    /// Keeps Heyday's App Group widget snapshot synchronized with live mail updates
    /// and routes `heyday://` widget taps to the right box or conversation.
    func publishesWidgetSnapshot(services: AppServices) -> some View {
        modifier(WidgetSnapshotPublisherModifier(services: services))
    }
}

private struct WidgetSnapshotPublisherModifier: ViewModifier {
    let services: AppServices

    @Environment(\.scenePhase) private var scenePhase
    @State private var lastPublishedContent: SnapshotFingerprint?
    @State private var debounceTask: Task<Void, Never>?

    private let store = WidgetSnapshotStore()

    private struct SnapshotFingerprint: Equatable {
        let hasConnectedAccount: Bool
        let accountCount: Int
        let unreadMeboxCount: Int
        let screenerCount: Int
        let replyLaterCount: Int
        let setAsideCount: Int
        let items: [WidgetMailItem]

        init(_ snapshot: WidgetSnapshot) {
            self.hasConnectedAccount = snapshot.hasConnectedAccount
            self.accountCount = snapshot.accountCount
            self.unreadMeboxCount = snapshot.unreadMeboxCount
            self.screenerCount = snapshot.screenerCount
            self.replyLaterCount = snapshot.replyLaterCount
            self.setAsideCount = snapshot.setAsideCount
            self.items = snapshot.items
        }
    }

    func body(content: Content) -> some View {
        let snapshot = services.makeWidgetSnapshot(now: .distantPast)
        let fingerprint = SnapshotFingerprint(snapshot)

        content
            .onChange(of: fingerprint, initial: true) { _, next in
                schedulePublish(fingerprint: next)
            }
            .onChange(of: services.connectedWorkspaces.count) { _, _ in
                services.flushPendingWidgetDeepLinkIfReady()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    publishNow()
                }
            }
            .onOpenURL { url in
                services.handleWidgetURL(url)
            }
    }

    private func schedulePublish(fingerprint: SnapshotFingerprint) {
        guard fingerprint != lastPublishedContent else { return }
        debounceTask?.cancel()
        debounceTask = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            publishNow()
        }
    }

    private func publishNow() {
        let liveSnapshot = services.makeWidgetSnapshot(now: Date())
        let fingerprint = SnapshotFingerprint(liveSnapshot)
        guard fingerprint != lastPublishedContent else { return }
        lastPublishedContent = fingerprint
        let store = store
        Task.detached(priority: .utility) {
            if store.save(liveSnapshot) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
}
