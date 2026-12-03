import Foundation
import HeydayKit
import HeydayWidgetKit
import Observation

/// One configured mail account: its connection state machine, live mail service,
/// and (once connected) its running `Workspace`.
@MainActor
@Observable
final class AccountSlot: Identifiable {
    let id: MailAccount.ID
    var account: MailAccount
    let session: Store<AccountFeature>
    var workspace: Workspace?
    @ObservationIgnored let connection = Connection()

    init(account: MailAccount, session: Store<AccountFeature>, workspace: Workspace? = nil) {
        self.id = account.id
        self.account = account
        self.session = session
        self.workspace = workspace
    }
}

/// The composition root: manages one or more connected mail accounts, their live
/// workspaces, shared translation settings, keychain credentials, and OAuth sign-in.
@MainActor
@Observable
final class AppServices {
    /// Shared composition root used by both the SwiftUI app scene and iOS background task
    /// wakes so cold background launches and foreground UI always share live accounts.
    static let shared = AppServices()

    /// All configured accounts, in the order added.
    private(set) var slots: [AccountSlot] = []
    /// Which account is shown in the main window.
    private(set) var activeAccountID: MailAccount.ID?
    /// True once saved accounts have been read from disk.
    private(set) var hasRestored = false
    /// Full-window onboarding store shown only when zero accounts are configured.
    private(set) var onboardingSession: Store<AccountFeature>?
    /// Modal sheet store shown when adding another account alongside existing ones.
    var addingSession: Store<AccountFeature>?
    /// Outcome of the most recent background or manual full sync pass, shown in iOS Settings.
    private(set) var lastBackgroundSync: BackgroundSyncRecord?
    /// True while a full background/manual sync pass is actively running.
    private(set) var isBackgroundSyncRunning = false
    /// Deep link queued while accounts are still restoring on cold launch.
    @ObservationIgnored var pendingWidgetDeepLink: WidgetDeepLink?

    /// The translation service and language chosen, shared across accounts and windows.
    let translation: Store<TranslationSettingsFeature>

    @ObservationIgnored private let accountStore: AccountStore
    @ObservationIgnored private let announcedMailStore: JSONFileStore<AnnouncedMailLedger>
    @ObservationIgnored private let backgroundSyncRecordStore: JSONFileStore<BackgroundSyncRecord>
    @ObservationIgnored private var announcedMailLedger: AnnouncedMailLedger
    @ObservationIgnored private var isInBackground = false
    @ObservationIgnored private let passwords = KeychainPasswordStore()
    @ObservationIgnored private let oauthController = OAuthSignInController()
    @ObservationIgnored private let protonTransport = ProtonNativeBridge()
    @ObservationIgnored private let translationKeys = KeychainTranslationKeyStore()
    /// Shared ephemeral in-memory image cache & request coalescer (zero disk writes).
    @ObservationIgnored private let imageLoader = CachingImageLoader(upstream: URLSessionImageLoader())
    /// Holds the newly verified `MailService` for an onboarding or Add Account flow
    /// until the store transitions to `.ready` and promotes it into an `AccountSlot`.
    @ObservationIgnored private let draftConnection = Connection()

    init() {
        accountStore = AccountStore(
            accountsURL: Self.supportDirectory.appending(path: "accounts.json"),
            legacyAccountURL: Self.supportDirectory.appending(path: "account.json")
        )
        announcedMailStore = JSONFileStore(url: Self.supportDirectory.appending(path: "announced-mail.json"))
        backgroundSyncRecordStore = JSONFileStore(url: Self.supportDirectory.appending(path: "background-sync.json"))
        announcedMailLedger = (try? announcedMailStore.load()) ?? AnnouncedMailLedger()
        lastBackgroundSync = try? backgroundSyncRecordStore.load()
        translation = Store(
            // Until the saved choices are read: Google Translate, into the Mac's own language.
            initialState: .init(settings: TranslationSettings(
                language: TranslationLanguages.code(forLocale: Locale.preferredLanguages.first ?? "")
            )),
            feature: TranslationSettingsFeature(),
            runEffect: TranslationSettingsFeature.effects(
                store: JSONFileStore(url: Self.supportDirectory.appending(path: "translation.json")),
                keys: translationKeys
            )
        )
        translation.send(.loadRequested)
    }

    // MARK: Active & connected accounts

    var activeSlot: AccountSlot? {
        if let activeAccountID, let match = slots.first(where: { $0.id == activeAccountID }) {
            return match
        }
        return slots.first
    }

    var activeWorkspace: Workspace? {
        activeSlot?.workspace
    }

    var connectedWorkspaces: [Workspace] {
        slots.compactMap(\.workspace)
    }

    func slot(for id: MailAccount.ID) -> AccountSlot? {
        slots.first { $0.id == id }
    }

    func workspace(for id: MailAccount.ID) -> Workspace? {
        slot(for: id)?.workspace
    }

    /// Total unread Mebox count across every connected account whose inbox has loaded.
    /// Nil until at least one account has finished loading Mebox.
    var totalUnseenMeboxCount: Int? {
        let counts = connectedWorkspaces.compactMap { $0.unseenMeboxConversations?.count }
        guard !counts.isEmpty else { return nil }
        return counts.reduce(0, +)
    }

    /// Per-account conversations awaiting notification announcements.
    var unseenToAnnounceByAccount: [MailAccount.ID: [Conversation]] {
        var result: [MailAccount.ID: [Conversation]] = [:]
        for workspace in connectedWorkspaces {
            if let conversations = workspace.unseenToAnnounce {
                result[workspace.account.id] = conversations
            }
        }
        return result
    }

    // MARK: Lifecycle

    func restoreIfNeeded() {
        guard !hasRestored else { return }
        hasRestored = true
        let saved = (try? accountStore.load()) ?? SavedAccounts()
        if saved.accounts.isEmpty {
            onboardingSession = makeDraftSession()
        } else {
            activeAccountID = saved.activeAccount?.id
            for account in saved.accounts {
                let slot = makeSavedSlot(for: account)
                slots.append(slot)
                slot.session.send(.launched)
            }
        }
    }

    /// Brings every connected workspace up to date when the app comes to the front.
    func cameToTheFront() {
        isInBackground = false
        for workspace in connectedWorkspaces {
            workspace.cameToTheFront()
        }
    }

    /// Pauses long-running foreground listeners cleanly when iOS moves the app into the background.
    func enteredBackground() {
        isInBackground = true
        for workspace in connectedWorkspaces {
            workspace.pauseLiveUpdates()
        }
    }

    /// Whether any connected workspace is still finishing Set Aside caching or move confirmations.
    var hasPendingBackgroundWork: Bool {
        connectedWorkspaces.contains { $0.hasPendingBackgroundWork }
    }

    /// Reconciles the app icon badge and persisted announcement ledger across all loaded
    /// accounts, posting local notifications only for genuinely new arrivals.
    @discardableResult
    func syncBadgeAndAnnounceNewMail(allowPrompt: Bool) async -> Int {
        if let unseen = totalUnseenMeboxCount {
            await NewMail.showBadge(unseen)
        }

        let byAccount = unseenToAnnounceByAccount
        guard !byAccount.isEmpty else { return 0 }

        var ledger = announcedMailLedger
        if hasRestored {
            ledger.prune(keeping: Set(slots.map(\.id)))
        }

        let accountEmails = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.account.sender.address) })
        let showsAccountLabel = accountEmails.count > 1

        var arrivalsByAccount: [(accountID: MailAccount.ID, label: String?, arrivals: [Conversation])] = []
        for (accountID, conversations) in byAccount {
            let newIDs = Set(ledger.reconcile(accountID: accountID, currentConversationIDs: conversations.map(\.id)))
            if !newIDs.isEmpty {
                let arrivals = conversations.filter { newIDs.contains($0.id) }
                let label = showsAccountLabel ? accountEmails[accountID] : nil
                arrivalsByAccount.append((accountID, label, arrivals))
            }
        }

        if ledger != announcedMailLedger {
            announcedMailLedger = ledger
            try? announcedMailStore.save(ledger)
        }

        var posted = 0
        for batch in arrivalsByAccount {
            posted += await NewMail.notify(
                about: batch.arrivals,
                accountID: batch.accountID,
                accountEmail: batch.label,
                allowPrompt: allowPrompt
            )
        }
        return posted
    }

    /// Runs a bounded, one-shot background sync across every configured account: restores
    /// credentials if cold-launched, refreshes Inbox / Set Aside / Reply Later / cross-device
    /// rules, writes fresh WidgetKit snapshots, updates the Home Screen badge, and announces
    /// genuinely new mail using the persisted ledger.
    @discardableResult
    func performBackgroundSync(kind: BackgroundSyncKind) async -> BackgroundSyncRecord {
        isBackgroundSyncRunning = true
        defer { isBackgroundSyncRunning = false }

        restoreIfNeeded()

        guard !slots.isEmpty else {
            return recordBackgroundSync(
                kind: kind,
                outcome: .noAccounts,
                accountsSynced: 0,
                notificationsPosted: 0
            )
        }

        for slot in slots {
            if case .unavailable(_, let error) = slot.session.state, error.kind != .loginRefused {
                slot.session.send(.retryRequested)
            }
        }

        let clock = ContinuousClock()
        let connectDeadline = clock.now + kind.connectTimeout
        while !Task.isCancelled && clock.now < connectDeadline {
            let allSettled = slots.allSatisfy { slot in
                if slot.workspace != nil { return true }
                switch slot.session.state {
                case .restoring, .connecting, .ready:
                    return false
                case .settingUp, .authorizing, .protonChallenging, .protonSubmittingChallenge, .unavailable:
                    return true
                }
            }
            if allSettled { break }
            try? await Task.sleep(for: .milliseconds(75))
        }

        let workspaces = connectedWorkspaces
        guard !workspaces.isEmpty else {
            let outcome: BackgroundSyncRecord.Outcome = Task.isCancelled ? .timedOut : .failed
            return recordBackgroundSync(
                kind: kind,
                outcome: outcome,
                accountsSynced: 0,
                notificationsPosted: 0
            )
        }

        let includeOfflineSetAside = kind.includesOfflineSetAside
        let syncTimeout = kind.syncTimeout
        var accountsSynced = 0
        await withTaskGroup(of: Bool.self) { group in
            for workspace in workspaces {
                group.addTask {
                    await workspace.performBackgroundRefresh(
                        includeOfflineSetAside: includeOfflineSetAside,
                        timeout: syncTimeout
                    )
                }
            }
            for await succeeded in group {
                if succeeded { accountsSynced += 1 }
            }
        }

        // Persist fresh widget data, badge, and notifications even if one account timed out,
        // so any mail that arrived during the wake is reflected immediately.
        _ = await publishWidgetSnapshotNow()
        let notificationsPosted = await syncBadgeAndAnnounceNewMail(allowPrompt: kind == .manual)

        let outcome: BackgroundSyncRecord.Outcome = if Task.isCancelled {
            .timedOut
        } else if accountsSynced > 0 {
            .succeeded
        } else {
            .failed
        }

        return recordBackgroundSync(
            kind: kind,
            outcome: outcome,
            accountsSynced: accountsSynced,
            notificationsPosted: notificationsPosted
        )
    }

    private func recordBackgroundSync(
        kind: BackgroundSyncKind,
        outcome: BackgroundSyncRecord.Outcome,
        accountsSynced: Int,
        notificationsPosted: Int
    ) -> BackgroundSyncRecord {
        let record = BackgroundSyncRecord(
            completedAt: Date(),
            kind: kind,
            outcome: outcome,
            accountsSynced: accountsSynced,
            unreadMeboxCount: totalUnseenMeboxCount,
            notificationsPosted: notificationsPosted
        )
        lastBackgroundSync = record
        try? backgroundSyncRecordStore.save(record)
        return record
    }

    // MARK: Switching, adding, and removing accounts

    func selectAccount(_ id: MailAccount.ID) {
        guard slots.contains(where: { $0.id == id }), activeAccountID != id else { return }
        activeAccountID = id
        persistSavedAccounts()
    }

    func selectNextAccount() {
        guard slots.count > 1,
              let activeID = activeSlot?.id,
              let index = slots.firstIndex(where: { $0.id == activeID })
        else { return }
        let next = slots[(index + 1) % slots.count]
        selectAccount(next.id)
    }

    func beginAddingAccount() {
        guard addingSession == nil else { return }
        addingSession = makeDraftSession()
    }

    func dismissAddingAccount() {
        if let addingSession {
            switch addingSession.state {
            case .authorizing:
                Task { await oauthController.cancel() }
            case .protonChallenging, .protonSubmittingChallenge:
                addingSession.send(.protonChallengeCancelled)
            default:
                break
            }
        }
        addingSession = nil
        Task { await draftConnection.set(nil) }
    }

    /// Promotes a newly connected onboarding or Add Account flow into a live `AccountSlot`.
    func promoteDraftAccount(_ account: MailAccount, directory: MailboxDirectory) async {
        guard let service = await draftConnection.take() else { return }

        let workspace = makeWorkspace(for: account, directory: directory, service: service)
        if let existingIndex = slots.firstIndex(where: { $0.id == account.id }) {
            let slot = makeSavedSlot(for: account, initialState: .ready(account, directory), workspace: workspace)
            await slot.connection.set(service)
            slots[existingIndex] = slot
        } else {
            let slot = makeSavedSlot(for: account, initialState: .ready(account, directory), workspace: workspace)
            await slot.connection.set(service)
            slots.append(slot)
        }
        activeAccountID = account.id
        onboardingSession = nil
        addingSession = nil
        persistSavedAccounts()
    }

    /// Removes a configured account from disk, keychain, and memory without disturbing others.
    func removeAccount(_ id: MailAccount.ID) {
        guard let slot = slot(for: id) else { return }
        if case .authorizing = slot.session.state {
            Task { await oauthController.cancel() }
        }
        slot.session.send(.signOutRequested)
    }

    /// Cancels an in-flight OAuth browser sign-in for the given store and frees its listener immediately.
    func cancelOAuthSignIn(for store: Store<AccountFeature>) {
        Task { await oauthController.cancel() }
        store.send(.authorizationCancelled)
    }

    // MARK: Slot & draft store builders

    private func makeSavedSlot(
        for account: MailAccount,
        initialState: AccountFeature.State = .restoring,
        workspace: Workspace? = nil
    ) -> AccountSlot {
        let slotBox = SlotBox()
        let accountStore = accountStore
        let passwords = passwords
        let oauthController = oauthController

        let persistence = ClosureAccountPersistence(
            load: { account },
            save: { updated throws(StorageError) in
                var saved = (try? accountStore.load()) ?? SavedAccounts()
                saved.upsert(updated, makeActive: false)
                try accountStore.save(saved)
            },
            delete: { removed throws(StorageError) in
                var saved = (try? accountStore.load()) ?? SavedAccounts()
                saved.remove(id: removed.id)
                try accountStore.save(saved)
            }
        )

        let session = Store(
            initialState: initialState,
            feature: AccountFeature(),
            runEffect: AccountFeature.effects(
                accounts: persistence,
                passwords: passwords,
                ispdb: ISPDBClient(),
                oauthClient: OAuth2Client(),
                protonTransport: protonTransport,
                authorizeOAuth: { account, config throws(OAuth2Error) in
                    try await oauthController.authorize(account: account, config: config)
                },
                connect: { [weak self] account, credentials throws(MailError) in
                    let service = IMAPMailService(
                        account: account,
                        credentials: credentials,
                        connector: URLSessionStreamConnector()
                    )
                    // Listing the folders is also the proof that the login works.
                    let directory = try await service.directory()
                    if let slot = await slotBox.slot {
                        await slot.connection.set(service)
                        await self?.attachWorkspace(to: slot, account: account, directory: directory, service: service)
                    }
                    return directory
                },
                connectProton: { [weak self, protonTransport] account, handle, protonSession throws(MailError) in
                    let service = ProtonMailService(
                        account: account,
                        handle: handle,
                        session: protonSession,
                        transport: protonTransport,
                        onSessionRefreshed: { updated in
                            if let secret = try? updated.encodedSecret() {
                                try? passwords.save(secret, for: account)
                            }
                        }
                    )
                    let directory = try await service.directory()
                    if let slot = await slotBox.slot {
                        await slot.connection.set(service)
                        await self?.attachWorkspace(to: slot, account: account, directory: directory, service: service)
                    }
                    return directory
                },
                disconnect: { [weak self] in
                    if let slot = await slotBox.slot {
                        await slot.connection.set(nil, logoutOnClose: true)
                        await self?.finishRemovingSlot(id: slot.id)
                    }
                }
            )
        )

        let slot = AccountSlot(account: account, session: session, workspace: workspace)
        slotBox.slot = slot
        return slot
    }

    private func makeDraftSession() -> Store<AccountFeature> {
        let accountStore = accountStore
        let passwords = passwords
        let oauthController = oauthController
        let draftConnection = draftConnection

        let persistence = ClosureAccountPersistence(
            load: { nil },
            save: { account throws(StorageError) in
                var saved = (try? accountStore.load()) ?? SavedAccounts()
                saved.upsert(account, makeActive: true)
                try accountStore.save(saved)
            },
            delete: { _ in }
        )

        return Store(
            initialState: .settingUp(AccountSetup(), problem: nil),
            feature: AccountFeature(),
            runEffect: AccountFeature.effects(
                accounts: persistence,
                passwords: passwords,
                ispdb: ISPDBClient(),
                oauthClient: OAuth2Client(),
                protonTransport: protonTransport,
                authorizeOAuth: { account, config throws(OAuth2Error) in
                    try await oauthController.authorize(account: account, config: config)
                },
                connect: { account, credentials throws(MailError) in
                    let service = IMAPMailService(
                        account: account,
                        credentials: credentials,
                        connector: URLSessionStreamConnector()
                    )
                    let directory = try await service.directory()
                    await draftConnection.set(service)
                    return directory
                },
                connectProton: { [protonTransport] account, handle, protonSession throws(MailError) in
                    let service = ProtonMailService(
                        account: account,
                        handle: handle,
                        session: protonSession,
                        transport: protonTransport,
                        onSessionRefreshed: { updated in
                            if let secret = try? updated.encodedSecret() {
                                try? passwords.save(secret, for: account)
                            }
                        }
                    )
                    let directory = try await service.directory()
                    await draftConnection.set(service)
                    return directory
                },
                disconnect: {
                    await draftConnection.set(nil, logoutOnClose: true)
                }
            )
        )
    }

    private func attachWorkspace(
        to slot: AccountSlot,
        account: MailAccount,
        directory: MailboxDirectory,
        service: any MailService
    ) {
        slot.account = account
        slot.workspace = makeWorkspace(for: account, directory: directory, service: service)
        flushPendingWidgetDeepLinkIfReady()
    }

    private func finishRemovingSlot(id: MailAccount.ID) {
        if let removed = slots.first(where: { $0.id == id }) {
            let offlineStore = offlineSetAsideStore(for: removed.account)
            Task { await offlineStore.removeAll() }
        }
        announcedMailLedger.removeAccount(id)
        try? announcedMailStore.save(announcedMailLedger)
        slots.removeAll { $0.id == id }
        if activeAccountID == id {
            activeAccountID = slots.first?.id
        }
        persistSavedAccounts()
        if slots.isEmpty, onboardingSession == nil {
            onboardingSession = makeDraftSession()
        }
    }

    private func persistSavedAccounts() {
        let saved = SavedAccounts(accounts: slots.map(\.account), activeAccountID: activeAccountID)
        try? accountStore.save(saved)
    }

    func offlineSetAsideStore(for account: MailAccount) -> OfflineSetAsideStore {
        OfflineSetAsideStore(directoryURL: Self.offlineSetAsideDirectory(for: account))
    }

    func offlineSetAsideCount(for account: MailAccount) -> Int {
        let index = offlineSetAsideStore(for: account).loadIndexSynchronously()
        return Conversation.group(index.summaries.filter { !$0.isAppData }).count
    }

    private static func offlineSetAsideDirectory(for account: MailAccount) -> URL {
        supportDirectory.appending(path: "offline-set-aside-\(account.sender.key)", directoryHint: .isDirectory)
    }

    private func makeWorkspace(for account: MailAccount, directory: MailboxDirectory, service: any MailService) -> Workspace {
        Workspace(
            account: account,
            directory: directory,
            service: service,
            imageLoader: imageLoader,
            translation: translation,
            translationKeys: translationKeys,
            translationTransport: URLSessionTransport(),
            rulesStore: JSONFileStore(url: Self.supportDirectory.appending(path: "rules-\(account.sender.key).json")),
            foldersStore: JSONFileStore(url: Self.supportDirectory.appending(path: "folders-\(account.sender.key).json")),
            notificationsStore: JSONFileStore(url: Self.supportDirectory.appending(path: "notifications-\(account.sender.key).json")),
            visitsStore: JSONFileStore(url: Self.supportDirectory.appending(path: "visits-\(account.sender.key).json")),
            bubbleUpsStore: JSONFileStore(url: Self.supportDirectory.appending(path: "bubbleups-\(account.sender.key).json")),
            offlineSetAsideStore: offlineSetAsideStore(for: account),
            startLiveUpdatesImmediately: !(isInBackground || PlatformLifecycle.isApplicationInBackground)
        )
    }

    /// Optional build-time or environment default OAuth Client ID for a provider.
    static func defaultOAuthClientID(for provider: OAuth2ProviderID) -> String? {
        let keys: (env: String, info: String)? = switch provider {
        case .google: ("HEYDAY_GOOGLE_CLIENT_ID", "HeydayGoogleClientID")
        case .microsoft: ("HEYDAY_MICROSOFT_CLIENT_ID", "HeydayMicrosoftClientID")
        case .fastmail, .custom: nil
        }
        guard let keys else { return nil }
        if let env = ProcessInfo.processInfo.environment[keys.env]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return env
        }
        if let info = Bundle.main.object(forInfoDictionaryKey: keys.info) as? String {
            let trimmed = info.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    private static var supportDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "Heyday", directoryHint: .isDirectory)
    }
}

/// The live connection to one mail server, owned by its `AccountSlot`.
actor Connection {
    private(set) var service: (any MailService)?

    func set(_ newService: (any MailService)?, logoutOnClose: Bool = false) async {
        let previous = service
        service = newService
        if let proton = previous as? ProtonMailService {
            await proton.close(logout: logoutOnClose)
        }
    }

    /// Transfers ownership of the live service without closing it (used when promoting a draft flow).
    func take() -> (any MailService)? {
        let current = service
        service = nil
        return current
    }
}

/// Lets a slot's effect closures reach the `AccountSlot` created right after them.
@MainActor
private final class SlotBox {
    weak var slot: AccountSlot?
}

/// Serializes and cancels interactive OAuth 2.0 browser sign-in attempts cleanly.
private actor OAuthSignInController {
    private let authenticator = OAuthWebAuthenticator()
    private var currentTask: Task<(MailAccount, OAuth2Tokens), Error>?

    func authorize(account: MailAccount, config: OAuth2AccountConfig) async throws(OAuth2Error) -> (MailAccount, OAuth2Tokens) {
        currentTask?.cancel()
        let authenticator = authenticator
        let task = Task<(MailAccount, OAuth2Tokens), Error> {
            try await authenticator.authorize(account: account, config: config)
        }
        currentTask = task
        defer { currentTask = nil }
        do {
            return try await task.value
        } catch let error as OAuth2Error {
            throw error
        } catch is CancellationError {
            throw OAuth2Error(.cancelled)
        } catch {
            throw OAuth2Error(.network, error.localizedDescription)
        }
    }

    func cancel() {
        currentTask?.cancel()
        currentTask = nil
    }
}
