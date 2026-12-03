import Foundation
@testable import HeydayKit
import Testing

@Suite("ProtonNativeTests")
struct ProtonNativeTests {
    // MARK: - Pure mappers & models

    @Test func directoryMapperMatchesProtonBridgePathsAndGroups() {
        let labels: [ProtonLabel] = [
            ProtonLabel(id: "f1", name: "Heyday", path: ["Heyday"], type: ProtonLabel.typeFolder),
            ProtonLabel(id: "f2", name: "Set Aside", path: ["Set Aside"], type: ProtonLabel.typeFolder),
            ProtonLabel(id: "f3", parentId: "f4", name: "Receipts", path: ["Work", "Receipts"], type: ProtonLabel.typeFolder),
            ProtonLabel(id: "l1", name: "VIP", path: ["VIP"], type: ProtonLabel.typeLabel),
        ]

        let mapped = ProtonDirectoryMapper.build(from: labels)
        let dir = mapped.directory

        #expect(dir.inbox == "INBOX")
        #expect(dir.path(for: .sent) == "Sent")
        #expect(dir.path(for: .trash) == "Trash")
        #expect(dir.path(for: .archive) == "Archive")
        #expect(dir.path(for: .all) == "All Mail")
        #expect(dir.path(forNewFolderNamed: "Heyday") == "Folders/Heyday")
        #expect(dir.path(for: .setAside) == "Folders/Set Aside")
        #expect(dir.path(for: .replyLater) == "Folders/Reply Later")

        #expect(mapped.pathToLabelID["Folders/Work/Receipts"] == "f3")
        #expect(mapped.pathToLabelID["Labels/VIP"] == "l1")
        #expect(mapped.labelIDToKind["f3"] == .exclusiveLocation)
        #expect(mapped.labelIDToKind["l1"] == .tag)

        let groups = dir.userFolderGroups(excluding: ["Folders/Set Aside", "Folders/Heyday"])
        #expect(groups.contains { $0.title == "Folders" && $0.mailboxes.contains { $0.path == "Folders/Work/Receipts" } })
        #expect(groups.contains { $0.title == "Labels" && $0.mailboxes.contains { $0.path == "Labels/VIP" } })
    }

    @Test func uidTableIsStableTimeOrderedAndCollisionFree() {
        var table = ProtonUIDTable()
        let older = table.uid(for: "msg-old", timestamp: 1_700_000_000)
        let newer = table.uid(for: "msg-new", timestamp: 1_700_000_500)
        let sameTime = table.uid(for: "msg-same", timestamp: 1_700_000_500)

        #expect(older < newer)
        #expect(sameTime != newer)
        #expect(table.uid(for: "msg-old", timestamp: 1_700_000_000) == older)
        #expect(table.protonID(for: older) == "msg-old")
        #expect(table.protonID(for: newer) == "msg-new")
        #expect(table.protonID(for: sameTime) == "msg-same")
    }

    @Test func protonAccountAndSessionCodableRoundTrip() throws {
        var setup = AccountSetup.protonDirect
        setup.name = "Alice"
        setup.address = "alice@proton.me"
        setup.password = "secret-pass"

        let account = try setup.account().get()
        #expect(account.authMethod == .protonNative)
        #expect(account.imap.host == "mail.proton.me")
        #expect(account.serverSavesSentMail == true)

        let data = try JSONEncoder().encode(account)
        let decoded = try JSONDecoder().decode(MailAccount.self, from: data)
        #expect(decoded == account)

        let session = ProtonSession(
            uid: "uid-1",
            accessToken: "acc-1",
            refreshToken: "ref-1",
            saltedKeyPass: "c2FsdGVk",
            primaryAddress: "alice@proton.me",
            displayName: "Alice"
        )
        let secret = try session.encodedSecret()
        #expect(try ProtonSession.decoded(from: secret) == session)
    }

    @Test func humanVerificationURLIncludesMethodsAndToken() {
        let hv = ProtonHumanVerification(methods: ["captcha", "email"], token: "tok-123")
        let components = URLComponents(url: hv.verificationURL, resolvingAgainstBaseURL: false)
        #expect(components?.host == "verify.proton.me")
        #expect(components?.queryItems?.first(where: { $0.name == "methods" })?.value == "captcha,email")
        #expect(components?.queryItems?.first(where: { $0.name == "token" })?.value == "tok-123")
    }

    @Test func verificationMessageParserIgnoresInnerCaptchaIframeAndParsesFinalBroadcast() {
        // Inner `/core/v4/captcha` iframe message MUST be ignored so we wait for
        // `verify.proton.me`'s final `HUMAN_VERIFICATION_SUCCESS` broadcast.
        #expect(ProtonVerificationMessage.parse(dictionary: [
            "type": "pm_captcha",
            "token": "raw-inner-token",
        ]) == nil)
        #expect(ProtonVerificationMessage.parse(jsonString: #"{"type":"RESIZE","payload":{"height":420}}"#) == nil)
        #expect(ProtonVerificationMessage.parse(jsonString: #"{"type":"CLOSE"}"#) == .closed)
        #expect(
            ProtonVerificationMessage.parse(
                jsonString: #"{"type":"HUMAN_VERIFICATION_SUCCESS","payload":{"token":"solved-tok","type":"captcha"}}"#
            ) == .success(token: "solved-tok", method: "captcha")
        )
    }

    @Test func bridgeEnvelopeDecodingHandlesHVAndTypedErrors() {
        let hvRaw = """
        {"ok":false,"error":{"kind":"human_verification","code":9001,"status":422,"detail":"Verify","hv":{"methods":["captcha"],"token":"hv-xyz"}}}
        """
        let hvResult: Result<ProtonAuthTokens, ProtonBridgeError> = ProtonNativeBridge.decodeEnvelope(hvRaw)
        guard case .failure(let error) = hvResult,
              case .humanVerification(let hv) = error.kind
        else {
            Issue.record("Expected humanVerification error, got \(hvResult)")
            return
        }
        #expect(hv.token == "hv-xyz")
        #expect(hv.methods == ["captcha"])
    }

    @Test func liveCBridgeSmokeTestHandlesInvalidInputCleanly() async {
        // Exercises the real compiled `libprotonnative.a` inside `ProtonNative.xcframework`
        // without making any network calls.
        let bridge = ProtonNativeBridge()
        do {
            _ = try await bridge.login(username: "", password: "")
            Issue.record("Expected error for empty credentials")
        } catch let error {
            #expect(!error.detail.isEmpty)
        }
    }

    // MARK: - ProtonMailService behavior

    @Test func protonMailServiceListsDecryptsMovesDeletesAndPersistsRotatedTokens() async throws {
        let transport = FakeProtonTransport()
        let savedSessions = LockedBox<[ProtonSession]>([])
        let account = MailAccount(
            sender: EmailAddress(name: "Alice", address: "alice@proton.me"),
            username: "alice@proton.me",
            imap: MailProviderCatalog.proton.imap,
            smtp: MailProviderCatalog.proton.smtp,
            serverSavesSentMail: true,
            authMethod: .protonNative
        )
        let initialSession = ProtonSession(
            uid: "uid-1",
            accessToken: "acc-old",
            refreshToken: "ref-old",
            saltedKeyPass: "a2V5",
            primaryAddress: "alice@proton.me"
        )

        let service = ProtonMailService(
            account: account,
            handle: 42,
            session: initialSession,
            transport: transport,
            onSessionRefreshed: { updated in
                savedSessions.withLock { $0.append(updated) }
            }
        )

        let dir = try await service.directory()
        #expect(dir.path(for: .setAside) == "Folders/Set Aside")

        // Page 1 (limit 1, 2 messages exist -> hasMore == true)
        let page1 = try await service.summaries(in: "INBOX", olderThan: nil, limit: 1)
        #expect(page1.messages.count == 1)
        #expect(page1.hasMore == true)
        #expect(page1.messages[0].subject == "Second")
        #expect(page1.messages[0].threadRoot == "proton:conv-1")
        #expect(page1.messages[0].messageID == "<second@example.com>")

        // Page 2 using olderThan excludes inclusive EndID boundary cleanly
        let page2 = try await service.summaries(in: "INBOX", olderThan: page1.messages[0].id.uid, limit: 10)
        #expect(page2.messages.count == 1)
        #expect(page2.hasMore == false)
        #expect(page2.messages[0].subject == "First")

        // Full message fetch parses RFC 822 & populates raw `.eml` bytes + caches second call
        let full = try await service.messages([page1.messages[0].id])
        #expect(full.count == 1)
        #expect(full[0].html.contains("Decrypted hello"))
        #expect(String(decoding: full[0].raw, as: UTF8.self).contains("Decrypted hello"))
        #expect(await transport.fetchCount == 1)
        _ = try await service.messages([page1.messages[0].id])
        #expect(await transport.fetchCount == 1)

        // Move from INBOX to Set Aside
        try await service.move([page1.messages[0].id], to: "Folders/Set Aside")
        let labelOps = await transport.labelOps
        #expect(labelOps.contains { $0.labelID == "f-set-aside" && $0.add == true })

        // Delete from INBOX moves to Trash; delete from Trash permanently deletes
        try await service.delete([page2.messages[0].id])
        #expect(await transport.labelOps.contains { $0.labelID == ProtonDirectoryMapper.SystemLabel.trash && $0.add == true })

        let trashPage = try await service.summaries(in: "Trash", olderThan: nil, limit: 10)
        if let trashItem = trashPage.messages.first {
            try await service.delete([trashItem.id])
            #expect(await transport.deletedIDs.contains("p-1"))
        }

        // Token rotation observed via latestAuth was persisted via callback
        let persisted = savedSessions.withLock { $0 }
        #expect(persisted.last?.accessToken == "acc-rotated")
    }

    // MARK: - AccountFeature Proton multi-step auth state machine

    @MainActor
    @Test func accountFeatureHandles2FAAndTwoPasswordChallengesThenConnects() async {
        let transport = FakeProtonTransport()
        await transport.setLoginSequence([
            .success(.twoFactorRequired(handle: 99)),
        ])
        await transport.set2FAResult(.success(.mailboxPasswordRequired(handle: 99)))
        let unlockedSession = ProtonSession(
            uid: "u1",
            accessToken: "a1",
            refreshToken: "r1",
            saltedKeyPass: "s1",
            primaryAddress: "alice@proton.me",
            displayName: "Alice"
        )
        await transport.setMailboxPasswordResult(.success(.ready(handle: 99, session: unlockedSession)))

        let savedAccount = LockedBox<MailAccount?>(nil)
        let savedSecret = LockedBox<String?>(nil)
        let store = Store(
            initialState: AccountFeature.State.settingUp(AccountSetup.protonDirect, problem: nil),
            feature: AccountFeature(),
            runEffect: AccountFeature.effects(
                accounts: ClosureAccountPersistence(
                    load: { savedAccount.withLock { $0 } },
                    save: { acc in savedAccount.withLock { $0 = acc } },
                    delete: { _ in savedAccount.withLock { $0 = nil } }
                ),
                passwords: InMemoryPasswordStore(box: savedSecret),
                protonTransport: transport,
                authorizeOAuth: { _, _ throws(OAuth2Error) in throw OAuth2Error(.cancelled) },
                connect: { _, _ throws(MailError) in throw MailError(.notConfigured) },
                connectProton: { _, _, _ in ProtonDirectoryMapper.build(from: []).directory },
                disconnect: {}
            )
        )

        var setup = AccountSetup.protonDirect
        setup.address = "alice@proton.me"
        setup.password = "login-pass"
        store.send(.setupChanged(setup))
        store.send(.connectRequested)

        await store.state(where: { state in
            if case .protonChallenging(_, _, .twoFactor(99), _) = state { return true }
            return false
        })

        store.send(.proton2FASubmitted(code: "123456"))
        await store.state(where: { state in
            if case .protonChallenging(_, _, .mailboxPassword(99), _) = state { return true }
            return false
        })

        store.send(.protonMailboxPasswordSubmitted(password: "mailbox-pass"))
        await store.state(where: { state in
            if case .ready = state { return true }
            return false
        })
        guard case .ready(let finalAccount, _) = store.state else {
            Issue.record("Expected .ready, got \(store.state)")
            return
        }
        #expect(finalAccount.authMethod == .protonNative)
        #expect(finalAccount.sender.name == "Alice")
        #expect(savedAccount.withLock { $0 } == finalAccount)
        let storedSecret = savedSecret.withLock { $0 }
        #expect(storedSecret != nil)
        #expect((try? ProtonSession.decoded(from: storedSecret!)) == unlockedSession)
    }

    @MainActor
    @Test func accountFeatureHandlesHumanVerificationChallengeAndRetry() async {
        let transport = FakeProtonTransport()
        let hv = ProtonHumanVerification(methods: ["captcha"], token: "hv-initial")
        let unlocked = ProtonSession(
            uid: "u2",
            accessToken: "a2",
            refreshToken: "r2",
            saltedKeyPass: "s2",
            primaryAddress: "bob@proton.me"
        )
        await transport.setLoginSequence([
            .failure(ProtonBridgeError(.humanVerification(hv), "Verify")),
            .success(.ready(handle: 77, session: unlocked)),
        ])

        let savedSecret = LockedBox<String?>(nil)
        let store = Store(
            initialState: AccountFeature.State.settingUp(AccountSetup.protonDirect, problem: nil),
            feature: AccountFeature(),
            runEffect: AccountFeature.effects(
                accounts: ClosureAccountPersistence(load: { nil }, save: { _ in }, delete: { _ in }),
                passwords: InMemoryPasswordStore(box: savedSecret),
                protonTransport: transport,
                authorizeOAuth: { _, _ throws(OAuth2Error) in throw OAuth2Error(.cancelled) },
                connect: { _, _ throws(MailError) in throw MailError(.notConfigured) },
                connectProton: { _, _, _ in ProtonDirectoryMapper.build(from: []).directory },
                disconnect: {}
            )
        )

        var setup = AccountSetup.protonDirect
        setup.address = "bob@proton.me"
        setup.password = "pw"
        store.send(.setupChanged(setup))
        store.send(.connectRequested)

        await store.state(where: { state in
            if case .protonChallenging(_, _, .humanVerification(hv), _) = state { return true }
            return false
        })

        store.send(.protonHumanVerificationCompleted(token: "hv-solved", method: "captcha"))
        await store.state(where: { state in
            if case .ready = state { return true }
            return false
        })
        guard case .ready = store.state else {
            Issue.record("Expected .ready, got \(store.state)")
            return
        }
        #expect(await transport.lastHVToken == "hv-solved")
    }
}

// MARK: - Test doubles

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private struct InMemoryPasswordStore: PasswordStore {
    let box: LockedBox<String?>

    func password(for account: MailAccount) throws(StorageError) -> String? {
        box.withLock { $0 }
    }

    func save(_ password: String, for account: MailAccount) throws(StorageError) {
        box.withLock { $0 = password }
    }

    func delete(for account: MailAccount) throws(StorageError) {
        box.withLock { $0 = nil }
    }
}

private actor FakeProtonTransport: ProtonNativeTransport {
    struct LabelOp: Equatable {
        let messageIDs: [String]
        let labelID: String
        let add: Bool
    }

    var loginSequence: [Result<ProtonAuthStep, ProtonBridgeError>] = []
    var twoFAResult: Result<ProtonAuthStep, ProtonBridgeError> = .failure(ProtonBridgeError(.auth, "wrong code"))
    var mailboxPasswordResult: Result<ProtonAuthStep, ProtonBridgeError> = .failure(ProtonBridgeError(.auth, "wrong mailbox pass"))
    var lastHVToken: String?
    var fetchCount = 0
    var labelOps: [LabelOp] = []
    var deletedIDs: [String] = []

    func setLoginSequence(_ seq: [Result<ProtonAuthStep, ProtonBridgeError>]) { loginSequence = seq }
    func set2FAResult(_ res: Result<ProtonAuthStep, ProtonBridgeError>) { twoFAResult = res }
    func setMailboxPasswordResult(_ res: Result<ProtonAuthStep, ProtonBridgeError>) { mailboxPasswordResult = res }

    func login(username: String, password: String, hvToken: String?, hvMethod: String?) async throws(ProtonBridgeError) -> ProtonAuthStep {
        lastHVToken = hvToken
        guard !loginSequence.isEmpty else {
            throw ProtonBridgeError(.auth, "unexpected login")
        }
        let next = loginSequence.removeFirst()
        switch next {
        case .success(let step): return step
        case .failure(let err): throw err
        }
    }

    func submit2FA(handle: UInt64, code: String) async throws(ProtonBridgeError) -> ProtonAuthStep {
        switch twoFAResult {
        case .success(let step): return step
        case .failure(let err): throw err
        }
    }

    func submitMailboxPassword(handle: UInt64, password: String) async throws(ProtonBridgeError) -> ProtonAuthStep {
        switch mailboxPasswordResult {
        case .success(let step): return step
        case .failure(let err): throw err
        }
    }

    func resume(session: ProtonSession) async throws(ProtonBridgeError) -> ProtonAuthStep {
        .ready(handle: 1, session: session)
    }

    func latestAuth(handle: UInt64) async throws(ProtonBridgeError) -> ProtonAuthTokens {
        ProtonAuthTokens(uid: "uid-1", accessToken: "acc-rotated", refreshToken: "ref-rotated")
    }

    func close(handle: UInt64, logout: Bool) async {}

    func getLabels(handle: UInt64) async throws(ProtonBridgeError) -> [ProtonLabel] {
        [
            ProtonLabel(id: "f-set-aside", name: "Set Aside", path: ["Set Aside"], type: ProtonLabel.typeFolder),
        ]
    }

    func createLabel(handle: UInt64, name: String, parentID: String?, isFolder: Bool) async throws(ProtonBridgeError) -> ProtonLabel {
        ProtonLabel(id: "new-\(name)", parentId: parentID ?? "", name: name, path: [name], type: isFolder ? 3 : 1)
    }

    func listMessages(
        handle: UInt64,
        labelID: String?,
        endID: String?,
        keyword: String?,
        externalID: String?,
        pageSize: Int,
        desc: Bool
    ) async throws(ProtonBridgeError) -> ProtonMessageList {
        let all = [
            ProtonMessageMeta(
                id: "p-2",
                conversationId: "conv-1",
                labelIds: ["0"],
                externalId: "second@example.com",
                subject: "Second",
                sender: ProtonEmailAddress(name: "Bob", address: "bob@example.com"),
                time: 1_700_000_200,
                unread: true
            ),
            ProtonMessageMeta(
                id: "p-1",
                conversationId: "conv-1",
                labelIds: ["0", "3"],
                externalId: "first@example.com",
                subject: "First",
                sender: ProtonEmailAddress(name: "Bob", address: "bob@example.com"),
                time: 1_700_000_100,
                unread: false
            ),
        ]

        var filtered = all
        if let labelID {
            filtered = filtered.filter { $0.labelIds.contains(labelID) }
        }
        if let endID, let idx = filtered.firstIndex(where: { $0.id == endID }) {
            filtered = Array(filtered[idx...])
        }
        return ProtonMessageList(messages: Array(filtered.prefix(pageSize)), total: filtered.count)
    }

    func getMessageRFC822(handle: UInt64, messageID: String) async throws(ProtonBridgeError) -> ProtonFetchedMessage {
        fetchCount += 1
        let raw = """
        From: Bob <bob@example.com>\r
        To: Alice <alice@proton.me>\r
        Subject: Second\r
        Message-ID: <second@example.com>\r
        MIME-Version: 1.0\r
        Content-Type: text/html; charset=utf-8\r
        \r
        <p>Decrypted hello</p>
        """
        return ProtonFetchedMessage(
            id: messageID,
            time: 1_700_000_200,
            unread: true,
            rfc822: Data(raw.utf8),
            externalId: "second@example.com"
        )
    }

    func setRead(handle: UInt64, messageIDs: [String], read: Bool) async throws(ProtonBridgeError) {}

    func labelMessages(handle: UInt64, messageIDs: [String], labelID: String, add: Bool) async throws(ProtonBridgeError) {
        labelOps.append(LabelOp(messageIDs: messageIDs, labelID: labelID, add: add))
    }

    func deleteMessages(handle: UInt64, messageIDs: [String]) async throws(ProtonBridgeError) {
        deletedIDs.append(contentsOf: messageIDs)
    }

    func importMessage(handle: UInt64, labelIDs: [String], rfc822: Data, unread: Bool, fromEmail: String) async throws(ProtonBridgeError) -> String {
        "imported-1"
    }

    func sendMessage(handle: UInt64, mail: OutgoingMail, parentID: String?, externalID: String) async throws(ProtonBridgeError) -> String {
        "sent-1"
    }

    func pollEvents(handle: UInt64, lastEventID: String?, intervalMS: Int, maxWaitMS: Int) async throws(ProtonBridgeError) -> ProtonPollResult {
        ProtonPollResult(eventId: "evt-1", hasChanges: true, changedLabelIds: ["0"], refreshAll: false)
    }
}
