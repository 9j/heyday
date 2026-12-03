import Foundation
import Testing
@testable import HeydayKit

@Suite struct OfflineSetAsideTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "heyday-offline-setaside-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeSummary(
        mailbox: String = "Folders/Set Aside",
        uid: UInt32,
        messageID: String? = nil,
        subject: String = "Boarding Pass",
        isSeen: Bool = false
    ) -> MessageSummary {
        MessageSummary(
            id: MessageSummary.ID(mailbox: mailbox, uid: uid),
            messageID: messageID ?? "<msg-\(uid)@example.com>",
            threadRoot: nil,
            from: EmailAddress(name: "Korean Air", address: "check-in@koreanair.com"),
            to: [EmailAddress(name: "Alex", address: "alex@example.com")],
            cc: [],
            subject: subject,
            date: Date(timeIntervalSince1970: 1_796_000_000 + Double(uid)),
            received: Date(timeIntervalSince1970: 1_796_000_000 + Double(uid)),
            isSeen: isSeen,
            hasAttachments: true,
            preview: "Gate 24 · Seat 14A"
        )
    }

    private static func makeFullMessage(
        summary: MessageSummary,
        html: String = "<html><body><h1>KE017</h1><p>Seat 14A</p></body></html>"
    ) -> FullMessage {
        FullMessage(
            summary: summary,
            html: html,
            attachments: [
                Attachment(id: 0, filename: "boarding-pass.pdf", mimeType: "application/pdf", data: Data([0x25, 0x50, 0x44, 0x46]))
            ],
            references: ["<root@example.com>"],
            raw: Data("From: check-in@koreanair.com\r\nSubject: \(summary.subject)\r\n\r\nKE017".utf8)
        )
    }

    @Test func storePersistsFullBodiesAttachmentsRawEmlAndSurvivesRelaunch() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let s1 = Self.makeSummary(uid: 10, messageID: "<flight-10@airline.com>", subject: "ICN -> SFO")
        let m1 = Self.makeFullMessage(summary: s1)

        let writer = OfflineSetAsideStore(directoryURL: dir)
        await writer.syncSummaries([s1], mailboxPath: "Folders/Set Aside")
        await writer.saveFullMessages([m1])

        // Cold relaunch: fresh store instance reads everything straight off disk.
        let reader = OfflineSetAsideStore(directoryURL: dir)
        let syncIndex = reader.loadIndexSynchronously()
        #expect(syncIndex.summaries.count == 1)
        #expect(syncIndex.summaries.first?.subject == "ICN -> SFO")

        let loaded = await reader.loadFullMessage(for: s1.id)
        #expect(loaded == m1)
        #expect(loaded?.attachments.first?.filename == "boarding-pass.pdf")
        #expect(loaded?.raw == m1.raw)

        // Cross-session UID change (e.g. Proton Direct or IMAP UIDVALIDITY reset) still hits via Message-ID.
        let remappedID = MessageSummary.ID(mailbox: "Folders/Set Aside", uid: 999)
        let remapped = await reader.loadFullMessage(for: remappedID, messageID: "<FLIGHT-10@airline.com>")
        #expect(remapped?.id == remappedID)
        #expect(remapped?.html == m1.html)
        #expect(remapped?.attachments == m1.attachments)
    }

    @Test func storePrunesRemovedMessagesAndPreservesOnPartialSync() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let s1 = Self.makeSummary(uid: 1, messageID: "<one@x>", subject: "Keep")
        let s2 = Self.makeSummary(uid: 2, messageID: "<two@x>", subject: "Remove")
        let store = OfflineSetAsideStore(directoryURL: dir)
        await store.syncSummaries([s1, s2], mailboxPath: "Set Aside")
        await store.saveFullMessages([Self.makeFullMessage(summary: s1), Self.makeFullMessage(summary: s2)])

        #expect(await store.status(for: [s1, s2]) == .saved(count: 2))

        // Partial page sync (pruneMissing: false) keeps s2 on disk.
        await store.syncSummaries([s1], mailboxPath: "Set Aside", pruneMissing: false)
        #expect(await store.loadFullMessage(for: s2.id) != nil)

        // Full sync without s2 deletes s2's body file from disk.
        await store.syncSummaries([s1], mailboxPath: "Set Aside", pruneMissing: true)
        #expect(await store.loadFullMessage(for: s1.id) != nil)
        #expect(await store.loadFullMessage(for: s2.id) == nil)
        #expect(await store.cachedConversationCount() == 1)

        // Seen state updates persist to both summary index and body file.
        await store.updateSeen(true, for: [s1.id])
        let reloaded = OfflineSetAsideStore(directoryURL: dir)
        #expect(await reloaded.loadIndex().summaries.first?.isSeen == true)
        #expect(await reloaded.loadFullMessage(for: s1.id)?.summary.isSeen == true)

        // Removing an account wipes the entire directory.
        await reloaded.removeAll()
        #expect(!FileManager.default.fileExists(atPath: dir.path()))
    }

    @Test func cachingMailServicePrefetchesServesLocallyAndFallsBackOffline() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let setAsidePath = "Folders/Set Aside"
        let s1 = Self.makeSummary(mailbox: setAsidePath, uid: 1, subject: "Hotel Booking")
        let s2 = Self.makeSummary(mailbox: setAsidePath, uid: 2, subject: "Concert Ticket")
        let m1 = Self.makeFullMessage(summary: s1, html: "<p>Hotel Confirmed</p>")
        let m2 = Self.makeFullMessage(summary: s2, html: "<p>QR Code Ticket</p>")

        let upstream = MockSetAsideMailService(
            summariesByMailbox: [setAsidePath: [s2, s1]],
            messagesByID: [s1.id: m1, s2.id: m2]
        )
        let store = OfflineSetAsideStore(directoryURL: dir)
        let caching = SetAsideCachingMailService(upstream: upstream, store: store, setAsidePath: setAsidePath)

        // Prefetch downloads missing bodies once.
        let firstStatus = await caching.prefetchSetAside(summaries: [s2, s1])
        #expect(firstStatus == .saved(count: 2))
        #expect(await upstream.messagesFetchCount == 1)

        // Second prefetch skips everything already on disk (zero network calls).
        let secondStatus = await caching.prefetchSetAside(summaries: [s2, s1])
        #expect(secondStatus == .saved(count: 2))
        #expect(await upstream.messagesFetchCount == 1)

        // Reading cached Set Aside bodies serves directly from disk (zero network calls).
        let fastRead = try await caching.messages([s1.id, s2.id])
        #expect(fastRead == [m1, m2])
        #expect(await upstream.messagesFetchCount == 1)

        // Simulate network loss (Airplane Mode): Set Aside list, bodies, and mark-seen all stay working!
        await upstream.setOffline(true)
        let offlinePage = try await caching.summaries(in: setAsidePath, olderThan: nil, limit: 50)
        #expect(offlinePage.messages.map(\.id) == [s2.id, s1.id])

        let offlineBody = try await caching.messages([s2.id])
        #expect(offlineBody == [m2])

        try await caching.setSeen(true, for: [s2.id])
        #expect(await store.loadIndex().summaries.first(where: { $0.id == s2.id })?.isSeen == true)

        // Non-Set-Aside mailboxes still propagate `.unreachable`.
        await #expect(throws: MailError.self) {
            _ = try await caching.summaries(in: "INBOX", olderThan: nil, limit: 50)
        }
    }

    @Test func offlineMailServiceAndImageLoaderWorkWithoutNetwork() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let setAsidePath = "Set Aside"
        let s1 = Self.makeSummary(mailbox: setAsidePath, uid: 7, subject: "Train Pass Tokyo")
        let m1 = Self.makeFullMessage(summary: s1, html: "<p>Shinkansen Car 8</p>")

        let store = OfflineSetAsideStore(directoryURL: dir)
        await store.syncSummaries([s1], mailboxPath: setAsidePath)
        await store.saveFullMessages([m1])

        // Online image loader caches legitimately fetched remote images to disk.
        let qrURL = URL(string: "https://cdn.example.com/qr-ticket.png")!
        let sampleImage = RemoteImage(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        let onlineLoader = OfflineSetAsideImageLoader(
            upstream: StubImageLoader(images: [qrURL: sampleImage]),
            store: store
        )
        #expect(try await onlineLoader.image(at: qrURL) == sampleImage)

        // Cold-launch offline image loader serves cached image from disk and fails cleanly on uncached URLs.
        let offlineLoader = OfflineSetAsideImageLoader(upstream: nil, store: store)
        #expect(try await offlineLoader.image(at: qrURL) == sampleImage)
        await #expect(throws: ImageLoadError.self) {
            _ = try await offlineLoader.image(at: URL(string: "https://cdn.example.com/missing.png")!)
        }

        // Cold-launch offline MailService serves summaries, bodies, and search, while blocking mutations.
        let offlineService = OfflineSetAsideMailService(store: store)
        let directory = try await offlineService.directory()
        #expect(directory.mailboxes.first?.path == setAsidePath)

        let page = try await offlineService.summaries(in: setAsidePath, olderThan: nil, limit: 20)
        #expect(page.messages == [s1])
        #expect(!page.hasMore)

        let bodies = try await offlineService.messages([s1.id])
        #expect(bodies == [m1])

        let hits = try await offlineService.search("shinkansen", in: setAsidePath, limit: 10)
        #expect(hits.isEmpty) // search runs over summary fields
        let subjectHits = try await offlineService.search("tokyo", in: setAsidePath, limit: 10)
        #expect(subjectHits == [s1])

        await #expect(throws: MailError.self) {
            try await offlineService.move([s1.id], to: "INBOX")
        }
        await #expect(throws: MailError.self) {
            try await offlineService.delete([s1.id])
        }
    }
}

// MARK: - Test doubles

private actor MockSetAsideMailService: MailService {
    var summariesByMailbox: [String: [MessageSummary]]
    var messagesByID: [MessageSummary.ID: FullMessage]
    var isOffline = false
    private(set) var messagesFetchCount = 0

    init(
        summariesByMailbox: [String: [MessageSummary]],
        messagesByID: [MessageSummary.ID: FullMessage]
    ) {
        self.summariesByMailbox = summariesByMailbox
        self.messagesByID = messagesByID
    }

    func setOffline(_ offline: Bool) {
        isOffline = offline
    }

    func directory() async throws(MailError) -> MailboxDirectory {
        if isOffline { throw MailError(.unreachable) }
        return MailboxDirectory(mailboxes: summariesByMailbox.keys.map { Mailbox(path: $0, name: $0, role: nil) })
    }

    func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage {
        if isOffline { throw MailError(.unreachable) }
        let items = summariesByMailbox[mailbox] ?? []
        return SummaryPage(messages: Array(items.prefix(limit)), hasMore: items.count > limit)
    }

    func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage] {
        if isOffline { throw MailError(.unreachable) }
        messagesFetchCount += 1
        return ids.compactMap { messagesByID[$0] }
    }

    func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func createMailbox(_ path: String) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary] {
        if isOffline { throw MailError(.unreachable) }
        return []
    }

    func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]] {
        if isOffline { throw MailError(.unreachable) }
        return [:]
    }

    func send(_ mail: OutgoingMail) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func append(_ message: Data, to mailbox: String) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func delete(_ ids: [MessageSummary.ID]) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }

    func waitForChange(in mailbox: String) async throws(MailError) {
        if isOffline { throw MailError(.unreachable) }
    }
}

private struct StubImageLoader: RemoteImageLoader {
    let images: [URL: RemoteImage]

    func image(at url: URL) async throws(ImageLoadError) -> RemoteImage {
        guard let image = images[url] else {
            throw ImageLoadError("Not found")
        }
        return image
    }
}
