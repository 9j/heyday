import HeydayKit
import Observation
import os
import SwiftUI

/// The connected app: what the window's columns show, the state machine behind each
/// mailbox, and the HEY-style sorting laid over the account's plain IMAP folders.
@MainActor
@Observable
final class Workspace {
    /// Where a conversation can be sent from a list or a thread.
    enum MoveTarget {
        case inbox
        case appFolder(MailboxDirectory.AppFolder)
        case role(Mailbox.Role)
        case folder(path: String)
    }

    let account: MailAccount
    let directory: MailboxDirectory
    let navigation = Store(initialState: NavigationFeature.State(), feature: NavigationFeature()) { _, _ in }
    let rules: Store<RulesFeature>
    /// Which senders and conversations the person asked to be told about.
    let notifications: Store<NotificationsFeature>
    /// When Paper Trail and The Feed were last visited, for the "new since last visited" divider.
    let visits: Store<BoxVisitsFeature>
    /// Scheduled and active Bubble Up reminders, synced across devices.
    let bubbleUps: Store<BubbleUpFeature>
    /// Advances when a scheduled Bubble Up becomes due (or when returning to the app)
    /// so Mebox updates at the exact scheduled time without polling.
    var bubbleUpClock = Date()
    /// The translation service and language chosen. Shared with Settings.
    let translation: Store<TranslationSettingsFeature>
    /// Keeping the Screener's decisions and the folder choices the same on every Mac.
    let sync: Store<SyncFeature>
    /// The last thing done to the mail, and the chance to take it back.
    let recentAction: Store<RecentActionFeature>
    /// Why a print or original-email export could not complete, until dismissed.
    var exportProblem: ExportProblem?
    /// How up to date this account's local offline copy of Set Aside is.
    var offlineSetAsideStatus: OfflineSetAsideStatus = .empty

    struct ExportProblem: Equatable {
        let title: String
        let message: String
    }

    @ObservationIgnored private let service: any MailService
    @ObservationIgnored private let cachingService: SetAsideCachingMailService
    @ObservationIgnored private let offlineSetAsideStore: OfflineSetAsideStore
    @ObservationIgnored private let imageLoader: any RemoteImageLoader
    @ObservationIgnored private let translationKeys: any TranslationKeyStore
    @ObservationIgnored private let translationTransport: any HTTPTransport
    @ObservationIgnored private let foldersStore: JSONFileStore<FolderAssignments>
    @ObservationIgnored private var liveUpdates: Task<Void, Never>?
    @ObservationIgnored private var regularSync: Task<Void, Never>?
    @ObservationIgnored private var bubbleUpWakeTask: Task<Void, Never>?
    @ObservationIgnored private var setAsidePrefetchTask: Task<Void, Never>?
    @ObservationIgnored private var sentRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastPrefetchedSetAsideKey: SetAsidePrefetchKey?
    /// Where the app keeps its own data in the account. Not a folder of mail.
    @ObservationIgnored private let dataMailbox: String
    @ObservationIgnored private var mailboxes: [String: Store<MailboxFeature>] = [:]
    @ObservationIgnored private var appFoldersStore: Store<AppFoldersFeature>?
    /// The search on screen. Only one is kept: a new query replaces it.
    @ObservationIgnored private var currentSearch: (query: String, store: Store<SearchFeature>)?
    /// Loaded thread stores kept for The Feed so scrolling back does not re-fetch bodies.
    @ObservationIgnored private var feedThreads: [ThreadRef: Store<ThreadFeature>] = [:]
    /// Recently opened thread stores kept in an LRU cache so switching between emails is instant.
    @ObservationIgnored private var recentThreads: [ThreadRef: (store: Store<ThreadFeature>, lastUsed: UInt64)] = [:]
    @ObservationIgnored private var recentThreadClock: UInt64 = 0
    /// O(1) revision-keyed memoized indexes so SwiftUI render passes never re-group or re-sort unchanged mailboxes.
    @ObservationIgnored private var mailboxIndexCache: [String: CachedMailboxIndex] = [:]
    @ObservationIgnored private var inboxIndexCache: CachedInboxIndex?
    @ObservationIgnored private var meboxSectionsCache: CachedMeboxSections?
    /// The moves the server has yet to answer for, oldest first.
    @ObservationIgnored private var movesAwaitingAnswer: [PendingMove] = []
    /// Quiet-box mail (The Feed, Paper Trail, Screened Out) this device has asked
    /// the server to mark read. Each message is asked about once while the app runs:
    /// a refusal is not retried over and over, and one marked unread by hand stays so.
    @ObservationIgnored private var markedReadAutomatically: Set<MessageSummary.ID> = []

    init(
        account: MailAccount,
        directory: MailboxDirectory,
        service: any MailService,
        imageLoader: any RemoteImageLoader,
        translation: Store<TranslationSettingsFeature>,
        translationKeys: any TranslationKeyStore,
        translationTransport: any HTTPTransport,
        rulesStore: JSONFileStore<SenderRules>,
        foldersStore: JSONFileStore<FolderAssignments>,
        notificationsStore: JSONFileStore<NotificationRules>,
        visitsStore: JSONFileStore<BoxVisits>,
        bubbleUpsStore: JSONFileStore<BubbleUpRules>,
        offlineSetAsideStore: OfflineSetAsideStore,
        startLiveUpdatesImmediately: Bool = true
    ) {
        self.account = account
        self.directory = directory
        self.offlineSetAsideStore = offlineSetAsideStore
        let caching = SetAsideCachingMailService(
            upstream: service,
            store: offlineSetAsideStore,
            setAsidePath: directory.path(for: .setAside)
        )
        self.cachingService = caching
        self.service = caching
        self.imageLoader = imageLoader
        self.translation = translation
        self.translationKeys = translationKeys
        self.translationTransport = translationTransport
        self.foldersStore = foldersStore
        rules = Store(initialState: RulesFeature.State(), feature: RulesFeature(), runEffect: RulesFeature.effects(store: rulesStore))
        notifications = Store(
            initialState: NotificationsFeature.State(),
            feature: NotificationsFeature(),
            runEffect: NotificationsFeature.effects(store: notificationsStore) { await NewMail.askToNotify() }
        )
        visits = Store(
            initialState: BoxVisitsFeature.State(),
            feature: BoxVisitsFeature(),
            runEffect: BoxVisitsFeature.effects(store: visitsStore)
        )
        bubbleUps = Store(
            initialState: BubbleUpFeature.State(),
            feature: BubbleUpFeature(),
            runEffect: BubbleUpFeature.effects(store: bubbleUpsStore)
        )

        let document = MailDocumentStore<SyncedState>(
            service: caching,
            mailbox: directory.path(forNewFolderNamed: Self.dataFolderName),
            name: "state",
            owner: account.sender
        )
        dataMailbox = document.mailbox
        // These two reach back into the workspace, which does not exist yet: it
        // is handed to them just below.
        let owner = Owner()
        sync = Store(
            initialState: SyncFeature.State(),
            feature: SyncFeature(),
            runEffect: SyncFeature.effects(store: document) { state in await owner.workspace?.adopt(state) }
        )
        recentAction = Store(
            initialState: RecentActionFeature.State(),
            feature: RecentActionFeature(),
            runEffect: RecentActionFeature.effects(lifetime: Self.noticeLifetime) { action in
                await owner.workspace?.takeBack(action)
            }
        )
        owner.workspace = self

        rules.send(.loadRequested)
        notifications.send(.loadRequested)
        visits.send(.loadRequested)
        bubbleUps.send(.loadRequested)
        syncWhenThisMacChanges()
        keepQuietMailRead()
        observeBubbleUpSchedule()
        observeSetAsideForOffline()
        if startLiveUpdatesImmediately {
            startLiveUpdates()
        }
    }

    /// Starts (or resumes) the foreground inbox change listener and periodic cross-device sync.
    /// Idempotent so returning from iOS background always gets a clean listener.
    func startLiveUpdates() {
        if regularSync == nil || regularSync?.isCancelled == true {
            regularSync = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.syncInterval)
                    guard !Task.isCancelled else { break }
                    self?.syncNow()
                }
            }
        }

        if liveUpdates == nil || liveUpdates?.isCancelled == true {
            let inboxPath = directory.inbox
            let caching = cachingService
            liveUpdates = Task { [weak self] in
                var pause = Duration.seconds(5)
                while !Task.isCancelled {
                    do throws(MailError) {
                        try await caching.waitForChange(in: inboxPath)
                        guard !Task.isCancelled else { break }
                        pause = .seconds(5)
                        self?.inbox.send(.refreshRequested)
                    } catch {
                        guard !Task.isCancelled else { break }
                        // The wait could not continue (network gone, server restarted, or
                        // simply the periodic re-dial). Back off, then listen again.
                        try? await Task.sleep(for: pause)
                        guard !Task.isCancelled else { break }
                        pause = min(pause * 2, .seconds(60))
                        self?.inbox.send(.refreshRequested)
                    }
                }
            }
        }
    }

    /// Cancels long-running foreground polling/IDLE connections cleanly when iOS suspends
    /// the app so no half-open sockets linger across background sleep.
    func pauseLiveUpdates() {
        liveUpdates?.cancel()
        liveUpdates = nil
        regularSync?.cancel()
        regularSync = nil
    }

    deinit {
        liveUpdates?.cancel()
        regularSync?.cancel()
        bubbleUpWakeTask?.cancel()
        setAsidePrefetchTask?.cancel()
        sentRefreshTask?.cancel()
    }

    // MARK: Stores

    var inbox: Store<MailboxFeature> { mailbox(directory.inbox) }

    func mailbox(_ path: String) -> Store<MailboxFeature> {
        if let store = mailboxes[path] { return store }
        let store = Store(
            initialState: MailboxFeature.State(mailbox: path),
            feature: MailboxFeature(),
            runEffect: MailboxFeature.effects(service: service) { [weak self] destination, succeeded in
                await self?.moveAnswered(from: path, to: destination, succeeded: succeeded)
            }
        )
        mailboxes[path] = store
        return store
    }

    /// Where Reply Later and Set Aside live, and the setting-up of them. Built on
    /// first use, since delivering waiting mail needs the workspace itself.
    var appFolders: Store<AppFoldersFeature> {
        if let appFoldersStore { return appFoldersStore }
        let store = Store(
            initialState: AppFoldersFeature.State(),
            feature: AppFoldersFeature(),
            runEffect: AppFoldersFeature.effects(store: foldersStore, service: service) { [weak self] ids, destination in
                await self?.deliver(ids, to: destination)
            }
        )
        appFoldersStore = store
        store.send(.loadRequested)
        return store
    }

    func search(_ query: String) -> Store<SearchFeature> {
        if let currentSearch, currentSearch.query == query { return currentSearch.store }
        let store = Store(
            initialState: SearchFeature.State(query: query),
            feature: SearchFeature(),
            runEffect: SearchFeature.effects(service: service, mailbox: directory.path(for: .all) ?? directory.inbox)
        )
        currentSearch = (query, store)
        return store
    }

    /// A thread's own state. The view showing the thread keeps it.
    func makeThread(_ thread: ThreadRef) -> Store<ThreadFeature> {
        let loader: any RemoteImageLoader = isSetAsideThread(thread)
            ? OfflineSetAsideImageLoader(upstream: imageLoader, store: offlineSetAsideStore)
            : imageLoader
        return Store(
            initialState: ThreadFeature.State(thread: thread),
            feature: ThreadFeature(),
            runEffect: ThreadFeature.effects(service: service, images: loader)
        )
    }

    private func isSetAsideThread(_ thread: ThreadRef) -> Bool {
        guard isSetUp(.setAside) else { return false }
        let setAsidePath = folderPath(.setAside)
        return thread.messageIDs.contains { $0.mailbox == setAsidePath }
    }

    /// Returns an already-loaded thread store if cached (from recent threads or The Feed),
    /// allowing `ThreadView` to render immediately on frame 1 without a loading flash.
    func cachedThread(for ref: ThreadRef) -> Store<ThreadFeature>? {
        if let cached = recentThreads[ref]?.store { return cached }
        if let feed = feedThreads[ref] { return feed }
        return nil
    }

    /// Returns a cached thread store or creates and starts loading one, retaining up to 25
    /// recent conversations in memory so clicking back and forth between emails is instant.
    func openThread(for ref: ThreadRef) -> Store<ThreadFeature> {
        recentThreadClock &+= 1
        if let existing = recentThreads[ref]?.store {
            recentThreads[ref] = (existing, recentThreadClock)
            if case .unavailable = existing.state.content {
                existing.send(.opened)
            }
            return existing
        }
        let store: Store<ThreadFeature>
        if let feed = feedThreads[ref] {
            store = feed
            if case .unavailable = store.state.content {
                store.send(.opened)
            }
        } else {
            store = makeThread(ref)
            store.send(.opened)
        }
        recentThreads[ref] = (store, recentThreadClock)
        if recentThreads.count > 25,
           let oldest = recentThreads.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            recentThreads.removeValue(forKey: oldest)
        }
        return store
    }

    /// The cached thread store for a card in The Feed, starting its load once so
    /// scrolling back past a newsletter does not fetch its body from the server again.
    func feedThread(for conversation: Conversation) -> Store<ThreadFeature> {
        let ref = ThreadRef(conversation)
        if let cached = feedThreads[ref] { return cached }
        if feedThreads.count >= 50 {
            let visible = Set(placed(.box(.feed)).prefix(40).map(ThreadRef.init))
            feedThreads = feedThreads.filter { visible.contains($0.key) }
        }
        let store = makeThread(ref)
        feedThreads[ref] = store
        store.send(.opened)
        return store
    }

    /// The translations of one open conversation. The view showing it keeps them.
    /// Each is made by whichever service is chosen at the moment it is asked for.
    func makeTranslations() -> Store<TranslationFeature> {
        let translation = translation
        let keys = translationKeys
        return Store(
            initialState: TranslationFeature.State(),
            feature: TranslationFeature(),
            runEffect: TranslationFeature.effects(
                route: {
                    let settings = await translation.state.settings
                    // Off the main actor: reading a key can wait on the keychain.
                    return settings.route(readingKeyFrom: keys)
                },
                transport: translationTransport
            )
        )
    }

    /// Makes a language the one mail is translated into, as Settings does.
    func translate(into languageCode: String) {
        var settings = translation.state.settings
        settings.language = languageCode
        translation.send(.changed(settings))
    }

    /// A draft's own state. The window holding the draft keeps it.
    func makeComposer(_ intent: ComposeIntent, draft: ComposeFeature.Draft = .init()) -> Store<ComposeFeature> {
        Store(
            initialState: ComposeFeature.State(intent: intent, sender: account.sender, draft: draft),
            feature: ComposeFeature(),
            runEffect: ComposeFeature.effects(service: service) { [weak self] mail in
                await self?.mailSent(mail)
            }
        )
    }

    /// Announces delivery and refreshes Sent (with delayed follow-ups when the server
    /// files Sent copies asynchronously, as Proton Mail Bridge and Gmail do).
    private func mailSent(_ mail: OutgoingMail) {
        let recipients = mail.to.isEmpty ? mail.recipients : mail.to
        let summary: String = switch recipients.count {
        case 0: ""
        case 1: recipients[0].displayName
        default: "\(recipients[0].displayName) +\(recipients.count - 1)"
        }
        recentAction.send(.performed(.sent(recipientSummary: summary)))

        let sentPath = directory.path(for: .sent)
        let allMailPath = directory.path(for: .all)
        if let sentPath {
            mailbox(sentPath).send(.refreshRequested)
        }
        if let allMailPath, mailboxes[allMailPath] != nil {
            mailbox(allMailPath).send(.refreshRequested)
        }

        guard account.serverSavesSentMail, let sentPath else { return }
        sentRefreshTask?.cancel()
        sentRefreshTask = Task { [weak self] in
            for delay in [Duration.seconds(5), Duration.seconds(12)] {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self else { return }
                self.mailbox(sentPath).send(.refreshRequested)
                if let allMailPath, self.mailboxes[allMailPath] != nil {
                    self.mailbox(allMailPath).send(.refreshRequested)
                }
            }
        }
    }

    // MARK: Reply Later and Set Aside

    /// The mailbox a folder is kept in: wherever it was settled, or else where the
    /// app would find or make one under the folder's own name.
    func folderPath(_ folder: MailboxDirectory.AppFolder) -> String {
        appFolders.state.assignments?[folder] ?? directory.path(for: folder)
    }

    /// Whether a folder has a mailbox yet. One that has never been used has none
    /// until something is put in it.
    func isSetUp(_ folder: MailboxDirectory.AppFolder) -> Bool {
        if appFolders.state.assignments?[folder] != nil { return true }
        let path = directory.path(for: folder)
        return appFolders.state.createdPaths.contains(path)
            || directory.mailboxes.contains { $0.path == path }
    }

    /// Whether every message in `conversation` is currently in `folder` — either directly
    /// from that mailbox or matched by Message-ID when opened from Search (`All Mail`) or Inbox.
    func isInAppFolder(_ folder: MailboxDirectory.AppFolder, _ conversation: Conversation) -> Bool {
        guard isSetUp(folder), !conversation.messages.isEmpty else { return false }
        let path = folderPath(folder)
        if conversation.messageIDs.allSatisfy({ $0.mailbox == path }) { return true }
        let known = mailboxIndex(for: path).messageIDs
        guard !known.isEmpty else { return false }
        return conversation.messages.allSatisfy { message in
            message.id.mailbox == path || message.messageID.map(known.contains) == true
        }
    }

    /// Returns a Set Aside conversation to Mebox — resolving the Set Aside copy's UID
    /// when invoked from Search (`All Mail`) or another view so Proton labels are removed cleanly.
    func putBackFromSetAside(_ conversation: Conversation) {
        guard isSetUp(.setAside) else { return }
        let path = folderPath(.setAside)
        if conversation.messageIDs.allSatisfy({ $0.mailbox == path }) {
            move([conversation], to: .inbox)
            return
        }
        let messageIDs = Set(conversation.messages.compactMap(\.messageID))
        let setAsideIDs = mailbox(path).state.messages
            .filter { $0.messageID.map(messageIDs.contains) == true }
            .map(\.id)
        if !setAsideIDs.isEmpty {
            deliver(setAsideIDs, to: directory.inbox)
        } else {
            move([conversation], to: .inbox)
        }
    }

    /// The person's own folders and labels, without the ones kept for the app's use.
    var userFolders: [Mailbox] {
        directory.userFolders(excluding: appFolderPaths)
    }

    var userFolderGroups: [MailboxGroup] {
        directory.userFolderGroups(excluding: appFolderPaths)
    }

    /// The mailboxes the app shows as something of its own, or not at all.
    private var appFolderPaths: Set<String> {
        Set(MailboxDirectory.AppFolder.allCases.map(folderPath)).union([dataMailbox])
    }

    // MARK: HEY's sorting, over IMAP

    /// The server mailbox a list is drawn from.
    func mailboxPath(for listing: Listing) -> String {
        switch listing {
        case .box, .screener, .screenedOut: directory.inbox
        case .appFolder(let folder): folderPath(folder)
        case .mailbox(let path): path
        }
    }

    /// Whether a list's mailbox exists on the server.
    func hasMailbox(for listing: Listing) -> Bool {
        switch listing {
        case .appFolder(let folder): isSetUp(folder)
        case .box, .screener, .screenedOut, .mailbox: true
        }
    }

    /// The conversations a list shows, in the order it shows them.
    func conversations(for listing: Listing) -> [Conversation] {
        switch listing {
        case .box(.mebox): meboxSections.all
        case .box(let destination): placed(.box(destination))
        case .screener: waitingSenders.map(\.latest)
        case .screenedOut: placed(.screenedOut)
        case .appFolder, .mailbox: mailboxIndex(for: mailboxPath(for: listing)).conversations
        }
    }

    var meboxSections: MeboxSections {
        let index = inboxIndex()
        let readThisVisit = navigation.state.readThisVisit
        let bubbleUpRevision = bubbleUps.revision
        let now = bubbleUpClock
        let key = MeboxSectionsKey(
            inbox: index.key,
            readThisVisit: readThisVisit,
            bubbleUpRevision: bubbleUpRevision,
            bubbleUpClock: now
        )
        if let cached = meboxSectionsCache, cached.key == key {
            return cached.sections
        }
        let mebox = index.byPlacement[.box(.mebox)] ?? []
        let due = computeDueBubbledUpConversations(using: index, now: now)
        let sections = MeboxSections(mebox, readThisVisit: readThisVisit, bubbledUp: due)
        meboxSectionsCache = CachedMeboxSections(key: key, sections: sections)
        return sections
    }

    /// Conversations pinned to Set Aside, shown both in the Set Aside list and in the
    /// floating pile at the bottom of Mebox.
    var setAsideConversations: [Conversation] {
        guard isSetUp(.setAside) else { return [] }
        return mailboxIndex(for: folderPath(.setAside)).conversations
    }

    /// Opens a Set Aside conversation directly from the floating pile.
    func openSetAsideConversation(_ conversation: Conversation) {
        navigation.send(.listingChosen(.appFolder(.setAside)))
        navigation.send(.selectionChanged([conversation.id]))
    }

    /// Conversations whose Bubble Up time has arrived and whose condition still holds,
    /// ordered most recently due first.
    private func computeDueBubbledUpConversations(using index: CachedInboxIndex, now: Date) -> [Conversation] {
        guard let rules = bubbleUps.state.rules, rules.hasActiveBubbleUps else { return [] }
        var seen = Set<Conversation.ID>()
        var due: [(Conversation, BubbleUp)] = []

        func consider(_ conversations: [Conversation]) {
            for conversation in conversations where seen.insert(conversation.id).inserted {
                if let entry = rules.bubbleUp(for: conversation.id), entry.isDue(for: conversation, at: now) {
                    due.append((conversation, entry))
                }
            }
        }

        consider(index.byPlacement[.box(.mebox)] ?? [])
        consider(index.allSortableConversations)
        if let setAsidePath = index.key.setAsidePath {
            consider(mailboxIndex(for: setAsidePath).conversations)
        }
        if let replyLaterPath = index.key.replyLaterPath {
            consider(mailboxIndex(for: replyLaterPath).conversations)
        }

        return due
            .sorted { lhs, rhs in
                if lhs.1.dueAt != rhs.1.dueAt { return lhs.1.dueAt > rhs.1.dueAt }
                return lhs.1.scheduledAt > rhs.1.scheduledAt
            }
            .map(\.0)
    }

    /// Paper Trail or The Feed split into what arrived since the previous visit and
    /// what was already there then.
    func visitedBoxSections(for destination: Destination) -> VisitedBoxSections {
        let conversations = placed(.box(destination))
        let cutoff: Date? = switch navigation.state.visitCutoff {
        case .captured(let date): date
        case .pending: visits.state.visits?.lastVisited(destination)
        }
        return VisitedBoxSections(conversations, lastVisited: cutoff)
    }

    /// Captures the previous-visit watermark for this visit (once per visit) and
    /// advances the saved watermark so the next visit knows what was seen now.
    func noteVisited(_ destination: Destination) {
        guard let saved = visits.state.visits,
              rules.state.rules != nil,
              case .loaded = inbox.state.content
        else { return }
        if navigation.state.visitCutoff == .pending {
            navigation.send(.visitCutoffCaptured(saved.lastVisited(destination)))
        }
        let watermark = VisitedBoxSections.watermark(for: placed(.box(destination)), now: .now)
        visits.send(.visited(destination, at: watermark))
    }

    /// Senders waiting for a yes or no, the most recent to write first.
    var waitingSenders: [WaitingSender] {
        inboxIndex().waitingSenders
    }

    /// Mebox's unread conversations, once the inbox has loaded and been sorted.
    /// Nil before that, so "nothing new" is never confused with "not known yet".
    var unseenMeboxConversations: [Conversation]? {
        inboxIndex().unseenMebox
    }

    /// The unread conversations the person asked to be told about: delivered to one
    /// of the boxes, and from a sender or in a conversation that notifications are
    /// on for. Nil until everything that decides it has loaded.
    var unseenToAnnounce: [Conversation]? {
        let index = inboxIndex()
        guard let asked = notifications.state.rules, let deliveredUnseen = index.deliveredUnseen else { return nil }
        return deliveredUnseen.filter { asked.announces($0) }
    }

    /// The number shown beside a list in the sidebar. Zero shows nothing.
    func badge(for listing: Listing) -> Int {
        switch listing {
        case .box(.mebox): unseenMeboxConversations?.count ?? 0
        case .screener: waitingSenders.count
        case .appFolder: hasMailbox(for: listing) ? mailboxIndex(for: mailboxPath(for: listing)).conversations.count : 0
        case .box, .screenedOut, .mailbox: 0
        }
    }

    private func placed(_ placement: Placement) -> [Conversation] {
        inboxIndex().byPlacement[placement] ?? []
    }

    /// The inbox mail that the boxes and the Screener share out between them.
    private var sortableInbox: [MessageSummary] {
        inboxIndex().sortableMessages
    }

    // MARK: Revision-keyed memoized indexes

    private func mailboxIndex(for path: String) -> CachedMailboxIndex {
        let store = mailbox(path)
        let revision = store.state.messagesRevision
        if let cached = mailboxIndexCache[path], cached.revision == revision {
            return cached
        }
        let messages = store.state.messages
        let visible = messages.filter { !$0.isAppData }
        let conversations = Conversation.group(visible)
        let messageIDs = Set(messages.compactMap(\.messageID))
        let byID = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let built = CachedMailboxIndex(
            revision: revision,
            conversations: conversations,
            messageIDs: messageIDs,
            byID: byID
        )
        mailboxIndexCache[path] = built
        return built
    }

    /// Single-pass memoized partitioning of the inbox across Mebox, The Feed, Paper Trail,
    /// Screener, and Screened Out. Reading the revision keys registers exact `@Observable`
    /// dependencies while avoiding repeated grouping/sorting across SwiftUI render passes.
    private func inboxIndex() -> CachedInboxIndex {
        let inboxStore = inbox
        let inboxLoaded: Bool = if case .loaded = inboxStore.state.content { true } else { false }
        let inboxRev = inboxStore.state.messagesRevision
        let rulesRev = rules.revision
        let replyLaterPath = isSetUp(.replyLater) ? folderPath(.replyLater) : nil
        let replyLaterRev = replyLaterPath.map { mailbox($0).state.messagesRevision } ?? 0
        let setAsidePath = isSetUp(.setAside) ? folderPath(.setAside) : nil
        let setAsideRev = setAsidePath.map { mailbox($0).state.messagesRevision } ?? 0

        let key = InboxIndexKey(
            inboxRevision: inboxRev,
            inboxLoaded: inboxLoaded,
            rulesRevision: rulesRev,
            replyLaterPath: replyLaterPath,
            replyLaterRevision: replyLaterRev,
            setAsidePath: setAsidePath,
            setAsideRevision: setAsideRev
        )
        if let cached = inboxIndexCache, cached.key == key {
            return cached
        }

        var held = Set<String>()
        if let replyLaterPath { held.formUnion(mailboxIndex(for: replyLaterPath).messageIDs) }
        if let setAsidePath { held.formUnion(mailboxIndex(for: setAsidePath).messageIDs) }

        let rawMessages = inboxStore.state.messages
        let sortable: [MessageSummary] = held.isEmpty
            ? rawMessages
            : rawMessages.filter { message in message.messageID.map { !held.contains($0) } ?? true }

        guard let activeRules = rules.state.rules else {
            let built = CachedInboxIndex(
                key: key,
                sortableMessages: sortable,
                allSortableConversations: [],
                byPlacement: [:],
                waitingSenders: [],
                unseenMebox: nil,
                deliveredUnseen: nil
            )
            inboxIndexCache = built
            return built
        }

        var bucketed: [Placement: [MessageSummary]] = [:]
        var deliveredMessages: [MessageSummary] = []
        deliveredMessages.reserveCapacity(sortable.count)
        for message in sortable {
            let placement = activeRules.placement(for: message)
            bucketed[placement, default: []].append(message)
            if case .box = placement {
                deliveredMessages.append(message)
            }
        }

        var byPlacement: [Placement: [Conversation]] = [:]
        for placement: Placement in [.box(.mebox), .box(.feed), .box(.paperTrail), .screenedOut] {
            if let bucket = bucketed[placement], !bucket.isEmpty {
                byPlacement[placement] = Conversation.group(bucket)
            }
        }

        let waitingMessages = bucketed[.screener] ?? []
        let waitingSenders: [WaitingSender] = waitingMessages.isEmpty
            ? []
            : activeRules.waitingSenders(in: waitingMessages)

        let allSortable = Conversation.group(sortable)
        let unseenMebox: [Conversation]? = inboxLoaded
            ? (byPlacement[.box(.mebox)] ?? []).filter { !$0.isSeen }
            : nil
        let deliveredUnseen: [Conversation]? = inboxLoaded
            ? Conversation.group(deliveredMessages).filter { !$0.isSeen }
            : nil

        let built = CachedInboxIndex(
            key: key,
            sortableMessages: sortable,
            allSortableConversations: allSortable,
            byPlacement: byPlacement,
            waitingSenders: waitingSenders,
            unseenMebox: unseenMebox,
            deliveredUnseen: deliveredUnseen
        )
        inboxIndexCache = built
        return built
    }

    // MARK: What is on screen

    /// The middle column's conversations, in the order shown.
    var visibleConversations: [Conversation] {
        guard let query = navigation.state.search else { return conversations(for: navigation.state.listing) }
        // A search of everything finds the app's own messages too.
        if case .found(let found) = search(query).state.results { return found.filter { !$0.latest.isAppData } }
        return []
    }

    var selectedConversations: [Conversation] {
        let selection = navigation.state.selection
        return selection.isEmpty ? [] : visibleConversations.filter { selection.contains($0.id) }
    }

    /// Whether mobile avatar-tap multi-selection is active.
    var isBatchSelecting: Bool {
        navigation.state.isBatchSelecting
    }

    /// Conversations currently checked in mobile batch-selection mode, in visible list order.
    var batchSelectedConversations: [Conversation] {
        let selection = navigation.state.batchSelection
        return selection.isEmpty ? [] : visibleConversations.filter { selection.contains($0.id) }
    }

    var allVisibleBatchSelected: Bool {
        let visible = visibleConversations
        guard !visible.isEmpty else { return false }
        let selected = navigation.state.batchSelection
        return visible.allSatisfy { selected.contains($0.id) }
    }

    func isBatchSelected(_ conversation: Conversation) -> Bool {
        navigation.state.batchSelection.contains(conversation.id)
    }

    func toggleBatchSelection(_ conversation: Conversation) {
        navigation.send(.batchSelectionToggled(conversation.id))
    }

    func toggleSelectAllBatch() {
        let allIDs = Set(visibleConversations.map(\.id))
        guard !allIDs.isEmpty else { return }
        if allVisibleBatchSelected {
            navigation.send(.batchSelectionCleared)
        } else {
            navigation.send(.batchSelectionSet(allIDs))
        }
    }

    func clearBatchSelection() {
        navigation.send(.batchSelectionCleared)
    }

    // MARK: Actions

    func setSeen(_ seen: Bool, _ conversations: [Conversation]) {
        for (path, ids) in Dictionary(grouping: conversations.flatMap(\.messageIDs), by: \.mailbox) {
            mailbox(path).send(.seenChangeRequested(seen, ids: ids))
        }
        if isBatchSelecting {
            clearBatchSelection()
        }
    }

    /// Asks the server for a list's newest mail, and returns when it has answered.
    func refresh(_ listing: Listing) async {
        guard hasMailbox(for: listing) else { return }
        let store = mailbox(mailboxPath(for: listing))
        store.send(.refreshRequested)
        await store.state { !$0.isRefreshing }
    }

    /// Opening a conversation is reading it.
    func read(_ conversation: Conversation) {
        guard !conversation.isSeen else { return }
        navigation.send(.conversationRead(conversation.id))
        setSeen(true, [conversation])
    }

    /// The server mailbox for a move, or nil when this account has no such folder
    /// (not every server has an Archive, say).
    func path(for target: MoveTarget) -> String? {
        switch target {
        case .inbox: directory.inbox
        case .appFolder(let folder): folderPath(folder)
        case .role(let role): directory.path(for: role)
        case .folder(let path): path
        }
    }

    /// Whether moving these conversations there would change anything: the account
    /// has such a mailbox, or the app can make it, and some of the mail is elsewhere.
    func canMove(_ conversations: [Conversation], to target: MoveTarget) -> Bool {
        guard !conversations.isEmpty else { return false }
        if case .appFolder(let folder) = target {
            if !isSetUp(folder) { return true }
            return conversations.contains { !isInAppFolder(folder, $0) }
        }
        guard let destination = path(for: target) else { return false }
        return conversations.contains { $0.messageIDs.contains { $0.mailbox != destination } }
    }

    func move(_ conversations: [Conversation], to target: MoveTarget) {
        if case .role(let role) = target, role == .trash || role == .spam {
            for conversation in conversations where bubbleUp(for: conversation) != nil {
                bubbleUps.send(.dismissed(conversation.id, at: .now))
            }
        }
        let ids = conversations.flatMap(\.messageIDs)
        if case .appFolder(let folder) = target, !isSetUp(folder) {
            // First use: the folder has to be made before anything can go into it.
            // The mail is delivered once it is, or once the person picks another.
            appFolders.send(.folderNeeded(folder, path: folderPath(folder), for: ids))
            if isBatchSelecting { clearBatchSelection() }
            return
        }
        guard let destination = path(for: target) else { return }
        deliver(ids, to: destination)
        if isBatchSelecting { clearBatchSelection() }
    }

    /// Moves messages into a mailbox that exists. Once the server has said they
    /// went, the move is on offer to be taken back.
    private func deliver(_ ids: [MessageSummary.ID], to destination: String) {
        let allMail = directory.path(for: .all)
        let inboxByMessageID: [String: MessageSummary.ID] = if destination != directory.inbox {
            Dictionary(
                inbox.state.messages.compactMap { msg in msg.messageID.map { ($0, msg.id) } },
                uniquingKeysWith: { first, _ in first }
            )
        } else {
            [:]
        }
        // When acting on a Search result from All Mail that is also in Inbox, move the
        // Inbox copy so servers that restrict moves from All Mail succeed and Undo works.
        let resolved = ids.map { id -> MessageSummary.ID in
            guard id.mailbox == allMail,
                  let messageID = summary(of: id)?.messageID,
                  let inboxID = inboxByMessageID[messageID]
            else { return id }
            return inboxID
        }
        let leaving = resolved.filter { $0.mailbox != destination }
        guard !leaving.isEmpty else { return }
        // Noted before the move, which takes the messages off the lists they are read from.
        let moved = leaving.map { id in
            // What a search finds under All Mail is in another mailbox as well, on
            // the servers that have one. Moved back to All Mail it would not be
            // there again, so that move is not offered to be taken back.
            MovedMessage(messageID: id.mailbox == allMail ? nil : summary(of: id)?.messageID, source: id.mailbox)
        }
        movesAwaitingAnswer.append(PendingMove(messages: moved, destination: destination, unanswered: Set(moved.map(\.source))))
        changingTheList {
            for (path, group) in Dictionary(grouping: leaving, by: \.mailbox) {
                mailbox(path).send(.moveRequested(ids: group, to: destination))
            }
        }
    }

    /// The server has answered a move out of one mailbox into another. When every
    /// mailbox an action took mail from has answered, what did move is put on
    /// offer to be taken back; a move that was refused is never claimed.
    private func moveAnswered(from source: String, to destination: String, succeeded: Bool) {
        if succeeded { mailArrived(in: destination) }
        // A mailbox answers its moves in the order they were asked for.
        guard let index = movesAwaitingAnswer.firstIndex(where: { $0.destination == destination && $0.unanswered.contains(source) }) else { return }
        movesAwaitingAnswer[index].unanswered.remove(source)
        if succeeded { movesAwaitingAnswer[index].left.insert(source) }
        guard movesAwaitingAnswer[index].unanswered.isEmpty else { return }
        let move = movesAwaitingAnswer.remove(at: index)
        let moved = move.messages.filter { move.left.contains($0.source) }
        if !moved.isEmpty { recentAction.send(.performed(.moved(moved, to: destination))) }
    }

    /// What is known of a message on screen: from its mailbox's list, or from the search.
    private func summary(of id: MessageSummary.ID) -> MessageSummary? {
        if mailboxes[id.mailbox] != nil, let listed = mailboxIndex(for: id.mailbox).byID[id] { return listed }
        guard case .found(let conversations) = currentSearch?.store.state.results else { return nil }
        return conversations.lazy.flatMap(\.messages).first { $0.id == id }
    }

    func decide(_ decision: SenderDecision, for sender: EmailAddress) {
        let previous = rules.state.rules?.decision(for: sender)
        guard decision != previous else { return }
        // Feed, Paper Trail, and Screened Out mail never counts as unread: mark what
        // was unread as read now, and note it so taking the answer back undoes that too.
        let markedRead = decision.marksMailRead ? unreadMail(from: sender) : []
        changingTheList {
            rules.send(.decided(decision, for: sender, at: .now))
        }
        markReadAutomatically(markedRead)
        recentAction.send(.performed(.senderDecided(sender, decision, previously: previous, markedRead: markedRead)))
    }

    // MARK: Quiet mail is kept read

    /// Keeps The Feed, Paper Trail, and Screened Out mail read on the server: as it
    /// arrives, when another device's answers are taken in, and for mail already
    /// there. Looks now, and again after every change to the inbox or to the answers.
    private func keepQuietMailRead() {
        let unread = withObservationTracking {
            guard let rules = rules.state.rules, case .loaded = inbox.state.content else { return [MessageSummary.ID]() }
            return rules.unreadKeptRead(in: sortableInbox)
        } onChange: { [weak self] in
            // Called just before the change; look again once it has been made.
            Task { @MainActor in self?.keepQuietMailRead() }
        }
        markReadAutomatically(unread)
    }

    /// Asks the server to mark quiet-box mail read, each message once.
    private func markReadAutomatically(_ ids: [MessageSummary.ID]) {
        let fresh = ids.filter { !markedReadAutomatically.contains($0) }
        guard !fresh.isEmpty else { return }
        markedReadAutomatically.formUnion(fresh)
        inbox.send(.seenChangeRequested(true, ids: fresh))
        Self.screenerLog.info("Marked \(fresh.count, privacy: .public) quiet-box messages read")
    }

    /// A sender's unread mail, among what the boxes and the Screener share out.
    private func unreadMail(from sender: EmailAddress) -> [MessageSummary.ID] {
        sortableInbox.filter { !$0.isSeen && $0.from?.key == sender.key }.map(\.id)
    }

    private static let screenerLog = Logger(subsystem: "app.heyday.mac", category: "screener")

    // MARK: Taking things back

    /// How long the offer to take an action back stays on screen.
    private static let noticeLifetime = Duration.seconds(6)

    /// Undoes an action. Returns why it could not, when it could not.
    private func takeBack(_ action: MailAction) async -> MailError? {
        switch action {
        case .senderDecided(let sender, _, let previous, let markedRead):
            changingTheList {
                if let previous {
                    rules.send(.decided(previous, for: sender, at: .now))
                } else {
                    rules.send(.decisionWithdrawn(for: sender, at: .now))
                }
            }
            // What the answer marked read is unread again, as it was before it. Should
            // the sender be placed in a quiet box again, it is marked read once more.
            if !markedRead.isEmpty {
                markedReadAutomatically.subtract(markedRead)
                inbox.send(.seenChangeRequested(false, ids: markedRead))
            }
            return nil

        case .bubbleUpChanged(let id, _, _, let previous):
            if let previous {
                bubbleUps.send(.scheduled(id, previous, at: .now))
            } else {
                bubbleUps.send(.dismissed(id, at: .now))
            }
            bubbleUpClock = .now
            return nil

        case .moved(let messages, let destination):
            do throws(MailError) {
                var copies = try await service.find(messageIDs: messages.compactMap(\.messageID), in: destination)
                var restored = 0
                for (source, group) in Dictionary(grouping: messages, by: \.source) {
                    // The newest copy of each is the one the move brought: an older
                    // one with the same Message-ID was there before, and stays.
                    let ids = group.compactMap { $0.messageID.flatMap { copies[$0]?.popLast() } }
                    try await service.move(ids, to: source)
                    restored += ids.count
                    mailArrived(in: source)
                }
                mailArrived(in: destination)
                // Whatever was found has gone back; say so if that was not all of it.
                return restored == messages.count ? nil : MailError(.missing)
            } catch {
                return error
            }

        case .sent:
            return nil
        }
    }

    // MARK: The same on every Mac

    /// The folder the app's own data is kept under in the account.
    private static let dataFolderName = "Heyday"
    /// How often to look for what other Macs changed, besides when this one changes
    /// something or comes to the front.
    private static let syncInterval = Duration.seconds(300)

    /// What this device holds that every device should: nil until every part is loaded.
    private var syncedState: SyncedState? {
        guard let rules = rules.state.rules,
              let folders = appFolders.state.assignments,
              let notifications = notifications.state.rules,
              let visits = visits.state.visits,
              let bubbleUps = bubbleUps.state.rules
        else { return nil }
        return SyncedState(rules: rules, folders: folders, notifications: notifications, visits: visits, bubbleUps: bubbleUps)
    }

    /// The app is in front again. Another device may have changed things meanwhile,
    /// and a phone that was put away has not been listening for new mail.
    func cameToTheFront() {
        startLiveUpdates()
        bubbleUpClock = .now
        rescheduleBubbleUpWake()
        syncNow()
        inbox.send(.refreshRequested)
        if isSetUp(.setAside) {
            mailbox(folderPath(.setAside)).send(.refreshRequested)
        }
        let currentListing = navigation.state.listing
        if hasMailbox(for: currentListing) {
            let currentPath = mailboxPath(for: currentListing)
            if currentPath != directory.inbox && (!isSetUp(.setAside) || currentPath != folderPath(.setAside)) {
                mailbox(currentPath).send(.refreshRequested)
            }
        }
        if let sentPath = directory.path(for: .sent), mailboxes[sentPath] != nil {
            mailbox(sentPath).send(.refreshRequested)
        }
    }

    /// Whether any Set Aside offline caching or move confirmation is still finishing.
    var hasPendingBackgroundWork: Bool {
        if case .saving = offlineSetAsideStatus { return true }
        return !movesAwaitingAnswer.isEmpty
    }

    /// Runs a bounded, one-shot mail + state sync suitable for iOS `BGAppRefreshTask` and
    /// `BGProcessingTask` wakes. Returns `true` if the inbox finished loading cleanly.
    func performBackgroundRefresh(includeOfflineSetAside: Bool, timeout: Duration) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout

        // On a cold background launch, let local rule/folder/notification stores load from disk
        // first so inbox sorting, announcements, and cross-device sync have their baseline state.
        let metadataDeadline = min(deadline, clock.now + .seconds(2))
        while syncedState == nil && !Task.isCancelled && clock.now < metadataDeadline {
            try? await Task.sleep(for: .milliseconds(40))
        }

        guard !Task.isCancelled else { return false }

        bubbleUpClock = .now
        inbox.send(.refreshRequested)
        syncNow()

        var refreshedSetAside = false
        var refreshedReplyLater = false
        if isSetUp(.setAside) {
            mailbox(folderPath(.setAside)).send(.refreshRequested)
            refreshedSetAside = true
        }
        if isSetUp(.replyLater) {
            mailbox(folderPath(.replyLater)).send(.refreshRequested)
            refreshedReplyLater = true
        }

        // Wait boundedly for inbox, cross-device state, and app-folder listings to settle.
        while !Task.isCancelled && clock.now < deadline {
            if !refreshedSetAside && isSetUp(.setAside) {
                mailbox(folderPath(.setAside)).send(.refreshRequested)
                refreshedSetAside = true
            }
            if !refreshedReplyLater && isSetUp(.replyLater) {
                mailbox(folderPath(.replyLater)).send(.refreshRequested)
                refreshedReplyLater = true
            }

            let inboxSettled = !inbox.state.isRefreshing && inbox.state.content != .loading
            let syncSettled = sync.state.status != .running
            let setAsideSettled = !refreshedSetAside || !mailbox(folderPath(.setAside)).state.isRefreshing
            let replyLaterSettled = !refreshedReplyLater || !mailbox(folderPath(.replyLater)).state.isRefreshing

            if inboxSettled && syncSettled && setAsideSettled && replyLaterSettled {
                break
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        // During longer BGProcessingTask / manual runs, also allow Set Aside offline body prefetching
        // to finish caching pinned mail before iOS suspends the process.
        if includeOfflineSetAside && isSetUp(.setAside) && !Task.isCancelled && clock.now < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(80))
            while !Task.isCancelled && clock.now < deadline {
                if case .saving = offlineSetAsideStatus {
                    try? await Task.sleep(for: .milliseconds(100))
                } else {
                    break
                }
            }
        }

        if case .loaded = inbox.state.content {
            return true
        }
        return false
    }

    // MARK: Offline Set Aside

    /// Keeps Set Aside summaries and full decrypted message bodies saved on disk for
    /// offline reading — refreshing on launch and after any Set Aside change.
    private func observeSetAsideForOffline() {
        let snapshot: (setUp: Bool, path: String, content: MailboxFeature.Content, revision: UInt64, isRefreshing: Bool) = withObservationTracking {
            let setUp = isSetUp(.setAside)
            let path = folderPath(.setAside)
            guard setUp else {
                return (false, path, .loading, 0, false)
            }
            let store = mailbox(path)
            return (true, path, store.state.content, store.state.messagesRevision, store.state.isRefreshing)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSetAsideForOffline() }
        }

        let cachingService = self.cachingService
        let setAsidePath = snapshot.path
        Task {
            await cachingService.updateSetAsidePath(setAsidePath)
        }

        guard snapshot.setUp else {
            offlineSetAsideStatus = .empty
            return
        }

        if case .loading = snapshot.content, !snapshot.isRefreshing {
            mailbox(setAsidePath).send(.refreshRequested)
            return
        }

        guard case .loaded(let loaded) = snapshot.content else { return }
        let key = SetAsidePrefetchKey(path: setAsidePath, revision: snapshot.revision, hasMore: loaded.hasMore)
        guard lastPrefetchedSetAsideKey != key else { return }
        lastPrefetchedSetAsideKey = key

        let messages = loaded.messages
        let isComplete = !loaded.hasMore
        let reportStatus: @Sendable (OfflineSetAsideStatus) -> Void = { [weak self] status in
            guard let workspace = self else { return }
            Task { @MainActor in
                workspace.offlineSetAsideStatus = status
            }
        }
        setAsidePrefetchTask?.cancel()
        setAsidePrefetchTask = Task { [weak self] in
            let finalStatus = await cachingService.prefetchSetAside(
                summaries: messages,
                isComplete: isComplete,
                onStatus: reportStatus
            )
            guard !Task.isCancelled else { return }
            self?.offlineSetAsideStatus = finalStatus
        }
    }

    /// Brings this Mac and the account into line.
    func syncNow() {
        guard let syncedState else { return }
        sync.send(.requested(syncedState))
    }

    /// Syncs once this Mac's own state is loaded, and again each time it changes.
    private func syncWhenThisMacChanges() {
        withObservationTracking {
            _ = syncedState
        } onChange: { [weak self] in
            // Called just before the change; look again once it has been made.
            Task { @MainActor in
                self?.syncNow()
                self?.syncWhenThisMacChanges()
            }
        }
    }

    /// Takes in what other Macs changed.
    private func adopt(_ state: SyncedState) {
        changingTheList {
            if let rules = state.rules { self.rules.send(.remoteArrived(rules)) }
        }
        if let folders = state.folders { appFolders.send(.remoteArrived(folders)) }
        if let asked = state.notifications { notifications.send(.remoteArrived(asked)) }
        if let remoteVisits = state.visits { visits.send(.remoteArrived(remoteVisits)) }
        if let remoteBubbleUps = state.bubbleUps { bubbleUps.send(.remoteArrived(remoteBubbleUps)) }
    }

    // MARK: Bubble Up

    /// The active or scheduled Bubble Up on `conversation`, if any (ignoring `.ifNoReply`
    /// reminders that were already satisfied by a newer reply).
    func bubbleUp(for conversation: Conversation) -> BubbleUp? {
        guard let entry = bubbleUps.state.rules?.bubbleUp(for: conversation.id),
              !entry.isSatisfiedByReply(in: conversation)
        else { return nil }
        return entry
    }

    /// Whether `conversation` is currently due and floating at the top of Mebox.
    func isBubbledUp(_ conversation: Conversation) -> Bool {
        bubbleUp(for: conversation)?.isDue(for: conversation, at: bubbleUpClock) ?? false
    }

    /// A Bubble Up scheduled for a future time (not yet due).
    func scheduledBubbleUp(for conversation: Conversation) -> BubbleUp? {
        guard let entry = bubbleUp(for: conversation), !entry.isDue(for: conversation, at: bubbleUpClock) else { return nil }
        return entry
    }

    /// Schedules (or immediately activates) a Bubble Up on `conversation`.
    func scheduleBubbleUp(_ conversation: Conversation, dueAt: Date, condition: BubbleUp.Condition = .always) {
        let now = Date()
        let previous = bubbleUps.state.rules?.bubbleUp(for: conversation.id)
        let entry = BubbleUp(
            dueAt: dueAt,
            condition: condition,
            baselineMessageCount: conversation.messages.count,
            scheduledAt: now
        )
        bubbleUps.send(.scheduled(conversation.id, entry, at: now))
        bubbleUpClock = now
        recentAction.send(.performed(.bubbleUpChanged(
            conversation.id,
            subject: conversation.subject,
            entry,
            previously: previous
        )))
    }

    /// Pops an active Bubble Up or cancels a future scheduled one.
    func dismissBubbleUp(for conversation: Conversation) {
        guard let previous = bubbleUps.state.rules?.bubbleUp(for: conversation.id) else { return }
        let now = Date()
        bubbleUps.send(.dismissed(conversation.id, at: now))
        bubbleUpClock = now
        recentAction.send(.performed(.bubbleUpChanged(
            conversation.id,
            subject: conversation.subject,
            nil,
            previously: previous
        )))
    }

    /// Observes changes to saved/synced Bubble Up rules once, re-arming the wake timer.
    private func observeBubbleUpSchedule() {
        withObservationTracking {
            _ = bubbleUps.state.rules
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeBubbleUpSchedule() }
        }
        rescheduleBubbleUpWake()
    }

    /// Cancels any previous wake task and sleeps until the next future Bubble Up comes due.
    private func rescheduleBubbleUpWake() {
        bubbleUpWakeTask?.cancel()
        guard let nextDue = bubbleUps.state.rules?.nextDueDate(after: Date()) else {
            bubbleUpWakeTask = nil
            return
        }
        // Cap individual sleeps to 1 hour so Mac sleep/wake drift still catches up promptly.
        let delay = max(0.5, min(nextDue.timeIntervalSinceNow, 3600))
        bubbleUpWakeTask = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(delay))) != nil else { return }
            self?.bubbleUpClock = Date()
            self?.rescheduleBubbleUpWake()
        }
    }

    // MARK: Notifications

    func notifies(about sender: EmailAddress) -> Bool {
        notifications.state.rules?.notifies(about: sender) ?? false
    }

    func notifies(about conversation: Conversation) -> Bool {
        notifications.state.rules?.notifies(aboutConversation: conversation.id) ?? false
    }

    func setNotifying(_ isOn: Bool, about sender: EmailAddress) {
        notifications.send(.senderSwitched(sender, isOn: isOn, at: .now))
    }

    func setNotifying(_ isOn: Bool, about conversation: Conversation) {
        notifications.send(.conversationSwitched(conversation.id, isOn: isOn, at: .now))
    }

    // MARK: Coordination

    /// Runs a change that may take conversations off the list on screen, then lets
    /// the selection move on from any selected one that went.
    private func changingTheList(_ change: () -> Void) {
        let before = visibleConversations.map(\.id)
        change()
        navigation.send(.conversationsLeft(listBefore: before, listAfter: visibleConversations.map(\.id)))
    }

    /// Mail has been moved into a mailbox, so any list of it is out of date.
    /// App folders (Reply Later / Set Aside) are created and refreshed even if never
    /// opened yet so sidebar badges, the Set Aside pile, and inbox filtering stay live.
    private func mailArrived(in path: String) {
        if appFolderPaths.contains(path) {
            mailbox(path).send(.refreshRequested)
        } else {
            mailboxes[path]?.send(.refreshRequested)
        }
    }

    // MARK: Printing & Exporting

    /// Prints one message or an entire thread from an already-loaded `ThreadFeature.Loaded`,
    /// preserving any images the reader chose to reveal and fetching shared images for folded
    /// messages so the full thread prints cleanly.
    func printLoadedThread(_ loaded: ThreadFeature.Loaded, subject: String, scope: MailExport.PrintScope) {
        let targets: [FullMessage]
        switch scope {
        case .entireThread:
            targets = loaded.messages
        case .singleMessage(let id):
            targets = loaded.messages.filter { $0.id == id }
        }
        guard !targets.isEmpty else {
            exportProblem = ExportProblem(title: "Couldn’t Print", message: "The message isn’t available to print.")
            return
        }

        Task { [weak self] in
            guard let self else { return }
            let prepared = await self.preparePrintMessages(targets, from: loaded)
            let document = MailPrintDocument.render(subject: subject, messages: prepared)
            MailPrintController.shared.printDocument(document) { [weak self] message in
                self?.exportProblem = ExportProblem(title: "Couldn’t Print", message: message)
            }
        }
    }

    /// Prints a conversation even if its thread view is not open, reusing any cached thread
    /// or fetching the required messages from the server on demand.
    func printConversation(_ conversation: Conversation, scope: MailExport.PrintScope) {
        if let cached = cachedThread(for: ThreadRef(conversation)),
           case .loaded(let loaded) = cached.state.content {
            printLoadedThread(loaded, subject: conversation.subject, scope: scope)
            return
        }

        let ids: [MessageSummary.ID]
        switch scope {
        case .entireThread:
            ids = conversation.messageIDs
        case .singleMessage(let id):
            ids = [id]
        }

        Task { [weak self] in
            guard let self else { return }
            do throws(MailError) {
                let fetched = try await self.service.messages(ids)
                let loaded = ThreadFeature.Loaded(messages: fetched)
                self.printLoadedThread(loaded, subject: conversation.subject, scope: scope)
            } catch {
                self.exportProblem = ExportProblem(title: "Couldn’t Print", message: error.userMessage)
            }
        }
    }

    /// Saves one loaded message's raw RFC 5322 source as an `.eml` file.
    func downloadOriginal(_ message: FullMessage) {
        let item = MailFileExporter.ExportItem(
            filename: MailExport.emlFilename(for: message.summary),
            data: message.raw
        )
        MailFileExporter.saveOriginal(item) { [weak self] message in
            self?.exportProblem = ExportProblem(title: "Couldn’t Save Original Email", message: message)
        }
    }

    /// Saves one message's raw `.eml` source, fetching it on demand if not already loaded.
    func downloadOriginal(messageID: MessageSummary.ID, in conversation: Conversation, loaded: ThreadFeature.Loaded? = nil) {
        if let existing = loaded?.messages.first(where: { $0.id == messageID }) {
            downloadOriginal(existing)
            return
        }
        if let cachedStore = cachedThread(for: ThreadRef(conversation)),
           case .loaded(let cached) = cachedStore.state.content,
           let existing = cached.messages.first(where: { $0.id == messageID }) {
            downloadOriginal(existing)
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do throws(MailError) {
                let fetched = try await self.service.messages([messageID])
                guard let message = fetched.first else {
                    self.exportProblem = ExportProblem(
                        title: "Couldn’t Save Original Email",
                        message: "The message could not be retrieved from the server."
                    )
                    return
                }
                self.downloadOriginal(message)
            } catch {
                self.exportProblem = ExportProblem(title: "Couldn’t Save Original Email", message: error.userMessage)
            }
        }
    }

    /// Saves every message in a conversation as numbered `.eml` files in chronological order.
    func downloadAllOriginals(for conversation: Conversation, loaded: ThreadFeature.Loaded? = nil) {
        let readyMessages: [FullMessage]?
        if let loaded, !loaded.messages.isEmpty {
            readyMessages = loaded.messages
        } else if let cachedStore = cachedThread(for: ThreadRef(conversation)),
                  case .loaded(let cached) = cachedStore.state.content,
                  !cached.messages.isEmpty {
            readyMessages = cached.messages
        } else {
            readyMessages = nil
        }

        if let readyMessages {
            exportAllOriginals(readyMessages)
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do throws(MailError) {
                let fetched = try await self.service.messages(conversation.messageIDs)
                self.exportAllOriginals(fetched)
            } catch {
                self.exportProblem = ExportProblem(title: "Couldn’t Save Original Emails", message: error.userMessage)
            }
        }
    }

    private func exportAllOriginals(_ messages: [FullMessage]) {
        let items = messages.enumerated().map { index, message in
            MailFileExporter.ExportItem(
                filename: MailExport.numberedEmlFilename(index: index, total: messages.count, for: message.summary),
                data: message.raw
            )
        }
        MailFileExporter.saveMultipleOriginals(items) { [weak self] message in
            self?.exportProblem = ExportProblem(title: "Couldn’t Save Original Emails", message: message)
        }
    }

    private func preparePrintMessages(_ targets: [FullMessage], from loaded: ThreadFeature.Loaded) async -> [MailPrintMessage] {
        let usesOfflineImages = isSetUp(.setAside) && targets.contains { $0.id.mailbox == folderPath(.setAside) }
        let loader: any RemoteImageLoader = usesOfflineImages
            ? OfflineSetAsideImageLoader(upstream: imageLoader, store: offlineSetAsideStore)
            : imageLoader
        return await MailPrintController.prepareMessages(targets, from: loaded, imageLoader: loader)
    }

    // MARK: Problems saving

    /// Why the Screener's decisions or the folder choices could not be stored.
    var storageProblem: String? {
        rules.state.storageProblem
            ?? appFolders.state.storageProblem
            ?? notifications.state.storageProblem
            ?? visits.state.storageProblem
            ?? bubbleUps.state.storageProblem
    }

    func dismissStorageProblem() {
        rules.send(.storageProblemDismissed)
        appFolders.send(.storageProblemDismissed)
        notifications.send(.storageProblemDismissed)
        visits.send(.storageProblemDismissed)
        bubbleUps.send(.storageProblemDismissed)
    }
}

/// A move the server has yet to answer for. One action can take mail out of several
/// mailboxes, each of which answers for its own.
private struct PendingMove {
    let messages: [MovedMessage]
    let destination: String
    /// The mailboxes whose answer is still awaited.
    var unanswered: Set<String>
    /// The mailboxes the mail did leave.
    var left: Set<String> = []
}

/// Lets an effect reach the workspace that owns it, which is made after the effect is.
@MainActor
private final class Owner {
    weak var workspace: Workspace?
}

private struct CachedMailboxIndex {
    let revision: UInt64
    let conversations: [Conversation]
    let messageIDs: Set<String>
    let byID: [MessageSummary.ID: MessageSummary]
}

private struct InboxIndexKey: Equatable {
    let inboxRevision: UInt64
    let inboxLoaded: Bool
    let rulesRevision: UInt64
    let replyLaterPath: String?
    let replyLaterRevision: UInt64
    let setAsidePath: String?
    let setAsideRevision: UInt64
}

private struct CachedInboxIndex {
    let key: InboxIndexKey
    let sortableMessages: [MessageSummary]
    let allSortableConversations: [Conversation]
    let byPlacement: [Placement: [Conversation]]
    let waitingSenders: [WaitingSender]
    let unseenMebox: [Conversation]?
    let deliveredUnseen: [Conversation]?
}

private struct MeboxSectionsKey: Equatable {
    let inbox: InboxIndexKey
    let readThisVisit: Set<Conversation.ID>
    let bubbleUpRevision: UInt64
    let bubbleUpClock: Date
}

private struct CachedMeboxSections {
    let key: MeboxSectionsKey
    let sections: MeboxSections
}

private struct SetAsidePrefetchKey: Equatable {
    let path: String
    let revision: UInt64
    let hasMore: Bool
}
