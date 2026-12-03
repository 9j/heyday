import Foundation
import Testing
@testable import HeydayKit

@Suite struct FastParserTests {
    @Test func mailDateFastPathsMatchExactEpochAcrossFormatsAndTimezones() {
        #expect(MailDate.parseInternal("26-Nov-2026 01:32:37 +0900") == Date(timeIntervalSince1970: 1_795_624_357))
        #expect(MailDate.parse("Thu, 26 Nov 2026 01:32:37 +0900 (KST)") == Date(timeIntervalSince1970: 1_795_624_357))
        #expect(MailDate.parse("26 Nov 2026 01:32:37 +0900") == Date(timeIntervalSince1970: 1_795_624_357))
        #expect(MailDate.parse("Wed, 25 Nov 2026 16:32:37 GMT") == Date(timeIntervalSince1970: 1_795_624_357))
        #expect(MailDate.parse("Wed, 25 Nov 2026 11:32:37 EST") == Date(timeIntervalSince1970: 1_795_624_357))
        #expect(MailDate.parse("Thu, 29 Feb 2024 12:00:00 +0000") == Date(timeIntervalSince1970: 1_709_208_000))
        #expect(MailDate.parse("25 Nov 2026 16:32 +0000") == Date(timeIntervalSince1970: 1_795_624_320))
        #expect(MailDate.parse("not a date") == nil)
        #expect(MailDate.parse("32 Feb 2026 99:99:99 +0000") == nil)

        // Round-trip formatting stays parseable.
        let instant = Date(timeIntervalSince1970: 1_795_624_357)
        #expect(MailDate.parse(MailDate.format(instant)) == instant)
    }

    @Test func transferEncodingDecodesKoreanQuotedPrintableAndTruncatedBase64() {
        let korean = "안녕하세요 Heyday 프린트 테스트!"
        let qpEncoded = korean.utf8.map { byte in String(format: "=%02X", byte) }.joined()
        let withSoftBreaks = qpEncoded.prefix(18) + "=\r\n" + qpEncoded.dropFirst(18) + "=\n"
        let decoded = TransferEncoding.decode(Data(withSoftBreaks.utf8), as: "quoted-printable")
        #expect(String(decoding: decoded, as: UTF8.self) == korean)

        // Complete base64 (fast SIMD path) and truncated preview base64 (fallback path).
        let fullB64 = Data(Data("Hello World!".utf8).base64EncodedString().utf8)
        #expect(String(decoding: TransferEncoding.decode(fullB64, as: "base64"), as: UTF8.self) == "Hello World!")
        let truncatedB64 = Data("SGVsbG8".utf8) // 7 chars -> drops last 3, decodes "SGVs" -> "Hel"
        #expect(String(decoding: TransferEncoding.decode(truncatedB64, as: "base64"), as: UTF8.self) == "Hel")
    }

    @Test func bufferedReaderHandlesLargeMultiChunkStreamsAndDiscardsCleanly() async throws {
        let payload = Data(repeating: 0x41, count: 140_000)
        var wire = Data()
        for i in 0..<200 {
            wire.append(Data("LINE \(i)\r\n".utf8))
        }
        wire.append(payload)
        wire.append(Data("\r\nTAIL\r\n".utf8))

        let reader = BufferedReader(stream: ChunkedStream(data: wire, chunkSize: 137))
        for i in 0..<200 {
            let line = try await reader.line(timeout: 5)
            #expect(String(decoding: line, as: UTF8.self) == "LINE \(i)")
        }
        let body = try await reader.bytes(payload.count, timeout: 5)
        #expect(body == payload)
        #expect(try await reader.line(timeout: 5) == Data())
        #expect(String(decoding: try await reader.line(timeout: 5), as: UTF8.self) == "TAIL")
    }

    @Test func singlePassMailBodyProtectorPreservesDisplayAndQuotableSemantics() {
        let html = """
        <p>Hello</p>
        <img src="https://acme.us1.list-manage.com/track/open.php?u=1&id=2&e=3" width="1" height="1">
        <img src="https://cdn.example.com/banner.png?utm_source=x" alt="Banner" width="600" height="200">
        <img src="https://cdn.example.com/hidden.png" style="display:none">
        <a href="https://example.com/page?utm_medium=email&id=5">Read</a>
        <base href="https://evil.example/">
        <meta http-equiv="refresh" content="0;url=https://evil.example/">
        """
        let body = MailBodyProtector.protect(html)

        #expect(body.report.pixels.count == 1)
        #expect(body.report.cleanedLinks == 1)
        #expect(body.images.count == 1)
        #expect(body.displayHTML.contains("data-heyday-image=\"0\""))
        #expect(!body.displayHTML.contains("hidden.png"))
        #expect(!body.displayHTML.contains("list-manage.com"))
        #expect(!body.displayHTML.contains("<base"))
        #expect(!body.displayHTML.contains("refresh"))
        #expect(body.displayHTML.contains("https://example.com/page?id=5"))

        // Quotable HTML strips trackers & cleans links, while keeping regular sender images intact.
        #expect(!body.quotableHTML.contains("list-manage.com"))
        #expect(body.quotableHTML.contains("cdn.example.com/banner.png"))
        #expect(body.quotableHTML.contains("https://example.com/page?id=5"))
        #expect(!body.quotableHTML.contains("<base"))
    }
}

@Suite struct CachingAndReliabilityTests {
    private let account = MailAccount(
        sender: EmailAddress(name: "Bob", address: "bob@example.com"),
        username: "bob@example.com",
        imap: ServerEndpoint(host: "127.0.0.1", port: 1143, security: .none),
        smtp: ServerEndpoint(host: "127.0.0.1", port: 1025, security: .none),
        serverSavesSentMail: true
    )

    @Test func imapDeltaSummariesRefreshOnlyFetchesFlagsForCachedUIDsAndResetsOnUIDValidityChange() async throws {
        let header1 = "From: Alice <alice@example.com>\r\nSubject: First\r\nMessage-ID: <1@x>\r\n\r\n"
        let header2 = "From: Carol <carol@example.com>\r\nSubject: Second\r\nMessage-ID: <2@x>\r\n\r\n"
        let header1New = "From: Dan <dan@example.com>\r\nSubject: Rebuilt\r\nMessage-ID: <new1@x>\r\n\r\n"

        let server = ScriptedServer(greeting: "* OK ready\r\n", [
            ("LOGIN", "{tag} OK\r\n"),
            ("CAPABILITY", "* CAPABILITY IMAP4rev1\r\n{tag} OK\r\n"),
            // 1st refresh: UIDVALIDITY 100, UID 1 fetched in full.
            ("EXAMINE", "* 1 EXISTS\r\n* OK [UIDVALIDITY 100] ok\r\n{tag} OK\r\n"),
            ("UID SEARCH ALL", "* SEARCH 1\r\n{tag} OK\r\n"),
            ("UID FETCH 1 (UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS",
             "* 1 FETCH (UID 1 FLAGS () BODY[HEADER.FIELDS (FROM)] {\(header1.utf8.count)}\r\n\(header1) BODY[TEXT]<0> \"hi\")\r\n{tag} OK\r\n"),
            // 2nd refresh: UIDVALIDITY still 100, UID 1 gets flags-only fetch (now \Seen), UID 2 gets full fetch.
            ("EXAMINE", "* 2 EXISTS\r\n* OK [UIDVALIDITY 100] ok\r\n{tag} OK\r\n"),
            ("UID SEARCH ALL", "* SEARCH 1 2\r\n{tag} OK\r\n"),
            ("UID FETCH 1 (UID FLAGS)", "* 1 FETCH (UID 1 FLAGS (\\Seen))\r\n{tag} OK\r\n"),
            ("UID FETCH 2 (UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS",
             "* 2 FETCH (UID 2 FLAGS () BODY[HEADER.FIELDS (FROM)] {\(header2.utf8.count)}\r\n\(header2) BODY[TEXT]<0> \"yo\")\r\n{tag} OK\r\n"),
            // 3rd refresh: UIDVALIDITY changed to 200 -> cache invalidated, UID 1 refetched in full.
            ("EXAMINE", "* 1 EXISTS\r\n* OK [UIDVALIDITY 200] ok\r\n{tag} OK\r\n"),
            ("UID SEARCH ALL", "* SEARCH 1\r\n{tag} OK\r\n"),
            ("UID FETCH 1 (UID FLAGS INTERNALDATE BODY.PEEK[HEADER.FIELDS",
             "* 1 FETCH (UID 1 FLAGS () BODY[HEADER.FIELDS (FROM)] {\(header1New.utf8.count)}\r\n\(header1New) BODY[TEXT]<0> \"fresh\")\r\n{tag} OK\r\n"),
        ])

        let service = IMAPMailService(account: account, password: "pw", connector: server)

        let first = try await service.summaries(in: "INBOX", olderThan: nil, limit: 10)
        #expect(first.messages.map(\.subject) == ["First"])
        #expect(!first.messages[0].isSeen)

        let second = try await service.summaries(in: "INBOX", olderThan: nil, limit: 10)
        #expect(second.messages.map(\.subject) == ["Second", "First"])
        #expect(second.messages.first { $0.id.uid == 1 }?.isSeen == true)

        let third = try await service.summaries(in: "INBOX", olderThan: nil, limit: 10)
        #expect(third.messages.map(\.subject) == ["Rebuilt"])
    }

    @Test func imapFullMessageCacheAvoidsDuplicateFetchesAndStaysCoherentOnDelete() async throws {
        let raw = "From: Alice <alice@example.com>\r\nSubject: Cached\r\n\r\nBody text"
        let server = ScriptedServer(greeting: "* OK ready\r\n", [
            ("LOGIN", "{tag} OK\r\n"),
            ("CAPABILITY", "* CAPABILITY IMAP4rev1 UIDPLUS\r\n{tag} OK\r\n"),
            ("EXAMINE", "* 1 EXISTS\r\n* OK [UIDVALIDITY 55] ok\r\n{tag} OK\r\n"),
            ("UID FETCH 9 (UID FLAGS INTERNALDATE BODY.PEEK[])",
             "* 1 FETCH (UID 9 FLAGS () BODY[] {\(raw.utf8.count)}\r\n\(raw))\r\n{tag} OK\r\n"),
            // Delete evicts cache entry.
            ("SELECT", "* 1 EXISTS\r\n{tag} OK\r\n"),
            ("UID STORE 9 +FLAGS.SILENT (\\Deleted)", "{tag} OK\r\n"),
            ("UID EXPUNGE 9", "{tag} OK\r\n"),
            // Next fetch after delete hits the server again.
            ("EXAMINE", "* 0 EXISTS\r\n* OK [UIDVALIDITY 55] ok\r\n{tag} OK\r\n"),
            ("UID FETCH 9 (UID FLAGS INTERNALDATE BODY.PEEK[])", "{tag} OK\r\n"),
        ])
        let service = IMAPMailService(account: account, password: "pw", connector: server)
        let id = MessageSummary.ID(mailbox: "INBOX", uid: 9)

        let loaded1 = try await service.messages([id])
        let loaded2 = try await service.messages([id]) // 100% cache hit, zero IMAP traffic!
        #expect(loaded1 == loaded2)
        #expect(loaded2.first?.raw == Data(raw.utf8))

        try await service.delete([id])
        let afterDelete = try await service.messages([id])
        #expect(afterDelete.isEmpty)
    }

    @Test func cachingImageLoaderDeduplicatesInFlightRequestsAndEvictsByBudget() async throws {
        let counter = CountingImageLoader(delay: .milliseconds(30), payloadBytes: 600)
        let cache = CachingImageLoader(upstream: counter, maxBytes: 1_000, maxEntries: 10)
        let urlA = URL(string: "https://cdn.example.com/a.png")!
        let urlB = URL(string: "https://cdn.example.com/b.png")!

        // 8 simultaneous requests for urlA must coalesce into 1 upstream call.
        let results = try await withThrowingTaskGroup(of: RemoteImage.self) { group in
            for _ in 0..<8 {
                group.addTask { try await cache.image(at: urlA) }
            }
            var images: [RemoteImage] = []
            for try await image in group { images.append(image) }
            return images
        }
        #expect(results.count == 8)
        #expect(await counter.calls == 1)

        // Subsequent hit is served from cache.
        _ = try await cache.image(at: urlA)
        #expect(await counter.calls == 1)

        // Loading urlB (600B) pushes total over 1000B budget, evicting urlA.
        _ = try await cache.image(at: urlB)
        #expect(await counter.calls == 2)
        _ = try await cache.image(at: urlA)
        #expect(await counter.calls == 3)
    }

    @Test func mailboxFeatureCoalescesBurstRefreshesAndSkipsNoOpRevisionBump() {
        let feature = MailboxFeature()
        var state = MailboxFeature.State(mailbox: "INBOX")
        let initial = SummaryPage(messages: [MessageSummary(id: .init(mailbox: "INBOX", uid: 1))], hasMore: false)

        #expect(feature.reduce(&state, .refreshRequested).count == 1)
        // Burst of 4 additional refreshes while loading coalesces into zero extra immediate effects.
        for _ in 0..<4 {
            #expect(feature.reduce(&state, .refreshRequested).isEmpty)
        }
        // First response triggers exactly one coalesced follow-up refresh.
        let followUp = feature.reduce(&state, .pageLoaded(.success(initial)))
        #expect(followUp.count == 1)
        #expect(state.isRefreshing)
        let revisionAfterLoad = state.messagesRevision

        // Identical follow-up page does NOT bump messagesRevision.
        #expect(feature.reduce(&state, .pageLoaded(.success(initial))).isEmpty)
        #expect(!state.isRefreshing)
        #expect(state.messagesRevision == revisionAfterLoad)
    }

    @Test @MainActor func storeStateWaitExitsPromptlyWhenTaskIsCancelled() async {
        let store = Store(
            initialState: MailboxFeature.State(mailbox: "INBOX"),
            feature: MailboxFeature(),
            runEffect: { _, _ in }
        )
        let waiter = Task { @MainActor in
            await store.state { $0.messages.count == 999 }
        }
        try? await Task.sleep(for: .milliseconds(20))
        waiter.cancel()
        await waiter.value
        #expect(waiter.isCancelled)
    }
}

/// Feeds `data` in fixed-size chunks to exercise `BufferedReader` across chunk boundaries.
private final class ChunkedStream: ByteStream, @unchecked Sendable {
    private let lock = NSLock()
    private let data: Data
    private let chunkSize: Int
    private var offset = 0

    init(data: Data, chunkSize: Int) {
        self.data = data
        self.chunkSize = chunkSize
    }

    func read(timeout: TimeInterval) async throws(StreamError) -> Data {
        let chunk: Data? = lock.withLock {
            guard offset < data.count else { return nil }
            let end = min(offset + chunkSize, data.count)
            let slice = Data(data[offset..<end])
            offset = end
            return slice
        }
        guard let chunk else { throw StreamError("EOF") }
        return chunk
    }

    func write(_ data: Data) async throws(StreamError) {}
    func startTLS() async throws(StreamError) {}
    func close() {}
}

private actor CountingImageLoader: RemoteImageLoader {
    private(set) var calls = 0
    private let delay: Duration
    private let payloadBytes: Int

    init(delay: Duration, payloadBytes: Int) {
        self.delay = delay
        self.payloadBytes = payloadBytes
    }

    func image(at url: URL) async throws(ImageLoadError) -> RemoteImage {
        calls += 1
        try? await Task.sleep(for: delay)
        return RemoteImage(data: Data(repeating: 0xFF, count: payloadBytes), mimeType: "image/png")
    }
}
