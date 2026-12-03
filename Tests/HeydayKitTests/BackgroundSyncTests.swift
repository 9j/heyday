import Foundation
@testable import HeydayKit
import Testing

@Suite("Background Sync & Notification Ledger")
struct BackgroundSyncTests {
    @Test("First observation seeds an account without announcing existing unread mail")
    func firstObservationSeedsQuietly() {
        var ledger = AnnouncedMailLedger()
        let arrivals = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c3", "c2", "c1"])
        #expect(arrivals.isEmpty)
        #expect(ledger.knownIDs(for: "acct-1") == ["c3", "c2", "c1"])
    }

    @Test("Subsequent reconciliation returns only genuinely new arrivals in order")
    func detectsNewArrivalsAfterSeed() {
        var ledger = AnnouncedMailLedger()
        _ = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c2", "c1"])

        let arrivals = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c4", "c3", "c2"])
        #expect(arrivals == ["c4", "c3"])
        #expect(ledger.knownIDs(for: "acct-1") == ["c4", "c3", "c2"])

        let repeatCheck = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c4", "c3", "c2"])
        #expect(repeatCheck.isEmpty)
    }

    @Test("Reading all mail keeps account seeded so the next arrival or reply is announced")
    func emptyInboxStillAnnouncesFutureArrivals() {
        var ledger = AnnouncedMailLedger()
        _ = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c1"])
        let afterRead = ledger.reconcile(accountID: "acct-1", currentConversationIDs: [])
        #expect(afterRead.isEmpty)
        #expect(ledger.knownIDs(for: "acct-1") == [])

        // A new reply on c1 makes it unread again and should announce.
        let replyArrival = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["c1"])
        #expect(replyArrival == ["c1"])
    }

    @Test("Ledger deduplicates and caps stored IDs per account")
    func deduplicatesAndCapsStoredIDs() {
        var ledger = AnnouncedMailLedger()
        let oversized = ["dup", "dup"] + (0..<400).map { "conv-\($0)" }
        _ = ledger.reconcile(accountID: "acct-1", currentConversationIDs: oversized)

        let stored = ledger.knownIDs(for: "acct-1") ?? []
        #expect(stored.count == AnnouncedMailLedger.maxStoredIDsPerAccount)
        #expect(stored.first == "dup")
        #expect(Set(stored).count == stored.count)
    }

    @Test("Removing or pruning accounts drops stale ledger state")
    func removeAndPruneAccounts() {
        var ledger = AnnouncedMailLedger()
        _ = ledger.reconcile(accountID: "acct-1", currentConversationIDs: ["a"])
        _ = ledger.reconcile(accountID: "acct-2", currentConversationIDs: ["b"])
        _ = ledger.reconcile(accountID: "acct-3", currentConversationIDs: ["c"])

        ledger.removeAccount("acct-2")
        #expect(ledger.knownIDs(for: "acct-2") == nil)

        ledger.prune(keeping: ["acct-1"])
        #expect(ledger.knownIDs(for: "acct-1") == ["a"])
        #expect(ledger.knownIDs(for: "acct-3") == nil)
    }

    @Test("Ledger persists across cold launches via JSONFileStore without re-announcing")
    func ledgerPersistsAcrossColdLaunch() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "heyday-ledger-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONFileStore<AnnouncedMailLedger>(url: dir.appending(path: "announced-mail.json"))

        var initial = AnnouncedMailLedger()
        _ = initial.reconcile(accountID: "proton", currentConversationIDs: ["m2", "m1"])
        try store.save(initial)

        var reloaded = try #require(try store.load())
        #expect(reloaded == initial)
        // Cold background wake sees m3 arrived alongside m2, m1 -> only m3 should notify.
        let arrivals = reloaded.reconcile(accountID: "proton", currentConversationIDs: ["m3", "m2", "m1"])
        #expect(arrivals == ["m3"])
    }

    @Test("BackgroundSyncSchedule, Kind, and Record persistence contracts")
    func backgroundSyncPolicyAndRecordRoundTrip() throws {
        let anchor = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(BackgroundSyncSchedule.nextAppRefreshDate(from: anchor) == anchor.addingTimeInterval(15 * 60))
        #expect(BackgroundSyncSchedule.nextProcessingDate(from: anchor) == anchor.addingTimeInterval(45 * 60))
        #expect(!BackgroundSyncKind.appRefresh.includesOfflineSetAside)
        #expect(BackgroundSyncKind.processing.includesOfflineSetAside)
        #expect(BackgroundSyncKind.manual.includesOfflineSetAside)

        let dir = FileManager.default.temporaryDirectory.appending(path: "heyday-bgsync-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONFileStore<BackgroundSyncRecord>(url: dir.appending(path: "background-sync.json"))

        let succeeded = BackgroundSyncRecord(
            completedAt: anchor,
            kind: .appRefresh,
            outcome: .succeeded,
            accountsSynced: 2,
            unreadMeboxCount: 5,
            notificationsPosted: 1
        )
        #expect(succeeded.isTaskSuccess)
        try store.save(succeeded)
        #expect(try store.load() == succeeded)

        let timedOut = BackgroundSyncRecord(
            completedAt: anchor,
            kind: .processing,
            outcome: .timedOut,
            accountsSynced: 0,
            unreadMeboxCount: nil,
            notificationsPosted: 0
        )
        #expect(!timedOut.isTaskSuccess)

        let noAccounts = BackgroundSyncRecord(
            completedAt: anchor,
            kind: .appRefresh,
            outcome: .noAccounts,
            accountsSynced: 0,
            unreadMeboxCount: nil,
            notificationsPosted: 0
        )
        #expect(noAccounts.isTaskSuccess)
    }

    @Test("App/Info-iOS.plist permits the exact BGTaskScheduler identifiers defined in BackgroundSyncSchedule")
    func infoIOSPlistMatchesScheduleIdentifiers() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // HeydayKitTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // Heyday
        let plistURL = repoRoot.appending(path: "App/Info-iOS.plist")
        let data = try Data(contentsOf: plistURL)
        let raw = try PropertyListSerialization.propertyList(from: data, format: nil)
        let dict = try #require(raw as? [String: Any])

        let modes = try #require(dict["UIBackgroundModes"] as? [String])
        #expect(modes.contains("fetch"))
        #expect(modes.contains("processing"))

        let identifiers = try #require(dict["BGTaskSchedulerPermittedIdentifiers"] as? [String])
        #expect(identifiers.contains(BackgroundSyncSchedule.appRefreshTaskIdentifier))
        #expect(identifiers.contains(BackgroundSyncSchedule.processingTaskIdentifier))
    }
}
