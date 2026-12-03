import Foundation

/// Everything the app asks of a mail account. The state machines talk to this, so
/// tests can stand in for a server without a socket.
public protocol MailService: Sendable {
    func directory() async throws(MailError) -> MailboxDirectory
    /// The newest `limit` messages in a mailbox, or the next `limit` older than a UID.
    func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage
    /// Whole messages, bodies included, in the order asked for.
    func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage]
    func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError)
    func createMailbox(_ path: String) async throws(MailError)
    /// Moves messages to another mailbox, which must exist.
    func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError)
    func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary]
    /// Where in a mailbox the messages with these Message-IDs are, for those that
    /// are there: every copy of each, oldest arrival first. A move gives a message
    /// a new number, so this is how moved mail is found again.
    func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]]
    func send(_ mail: OutgoingMail) async throws(MailError)
    /// Puts a message into a mailbox, which must exist, as one already read.
    func append(_ message: Data, to mailbox: String) async throws(MailError)
    /// Removes messages from the mailbox they are in. Whether that removes them from
    /// the account is the server's own affair: most drop them, Proton and Gmail keep
    /// them under All Mail unless the mailbox was the trash.
    func delete(_ ids: [MessageSummary.ID]) async throws(MailError)
    /// Returns when something in the mailbox changes. Throws when the wait cannot continue.
    func waitForChange(in mailbox: String) async throws(MailError)
}

/// Where an account's password is kept.
public protocol PasswordStore: Sendable {
    func password(for account: MailAccount) throws(StorageError) -> String?
    func save(_ password: String, for account: MailAccount) throws(StorageError)
    func delete(for account: MailAccount) throws(StorageError)
}

/// Passwords in the login keychain, one generic-password item per account.
public struct KeychainPasswordStore: PasswordStore {
    private let service: String

    public init(service: String = "app.heyday.mac.mail") {
        self.service = service
    }

    public func password(for account: MailAccount) throws(StorageError) -> String? {
        try item(for: account).read()
    }

    public func save(_ password: String, for account: MailAccount) throws(StorageError) {
        try item(for: account).save(password)
    }

    public func delete(for account: MailAccount) throws(StorageError) {
        try item(for: account).delete()
    }

    private func item(for account: MailAccount) -> KeychainItem {
        KeychainItem(
            service: service,
            account: "\(account.username)@\(account.imap.host):\(account.imap.port)",
            label: "Heyday mail password",
            noun: "password"
        )
    }
}

/// `MailService` over IMAP and SMTP.
///
/// One connection carries the app's commands and is redialled when it drops; a second
/// is opened only to wait for changes, since a connection that is idling cannot be
/// asked anything else.
///
/// Requests take turns on the shared connection. IMAP is a single conversation in
/// which a mailbox is selected and the commands after it act on that mailbox, so two
/// requests running at once would select different mailboxes under each other and
/// read each other's replies. Being an actor does not prevent that: an actor lets a
/// second call in whenever the first is waiting on the network.
public actor IMAPMailService: MailService {
    /// The headers a list needs, plus the start of the body for the preview line.
    private static let summaryItems =
        "BODY.PEEK[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID IN-REPLY-TO REFERENCES CONTENT-TYPE CONTENT-TRANSFER-ENCODING)] BODY.PEEK[TEXT]<0.2048>"
    /// IMAP servers drop an idle connection after half an hour; ask again before that.
    private static let idlePatience: TimeInterval = 25 * 60
    private static let maxCachedSummariesPerMailbox = 2_500

    private struct CachedMailbox {
        var uidValidity: UInt32?
        var summaries: [UInt32: MessageSummary] = [:]
    }

    private struct ConnectionWaiter {
        let id: UInt64
        let continuation: CheckedContinuation<Bool, Never>
    }

    private let account: MailAccount
    private let credentials: any CredentialProvider
    private let connector: any ByteStreamConnector
    private let now: @Sendable () -> Date
    private var session: IMAPSession?
    /// Whether a request has the shared connection, and the requests queued behind it.
    private var isConnectionTaken = false
    private var nextWaiterID: UInt64 = 0
    private var waitingForConnection: [ConnectionWaiter] = []
    /// Per-mailbox summary cache keyed by UID and guarded by server `UIDVALIDITY`.
    private var mailboxCaches: [String: CachedMailbox] = [:]
    /// Bounded LRU cache of fetched RFC 5322 `FullMessage` values.
    private var messageCache = FullMessageCache()

    public init(
        account: MailAccount,
        password: String,
        connector: any ByteStreamConnector,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.init(
            account: account,
            credentials: StaticCredentialProvider(.password(password)),
            connector: connector,
            now: now
        )
    }

    public init(
        account: MailAccount,
        credentials: any CredentialProvider,
        connector: any ByteStreamConnector,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.account = account
        self.credentials = credentials
        self.connector = connector
        self.now = now
    }

    // MARK: Reading

    public func directory() async throws(MailError) -> MailboxDirectory {
        let listed = try await withSession { session throws(MailError) in try await session.mailboxes() }
        return MailboxDirectory(
            mailboxes: listed.map(Self.mailbox),
            delimiter: listed.compactMap(\.delimiter).first ?? "/"
        )
    }

    public func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage {
        let batch: (
            page: [UInt32],
            hasMore: Bool,
            fetchedRaw: [IMAPSession.Message],
            freshFlags: [UInt32: Set<String>],
            uidValidity: UInt32?
        ) = try await withSession { session throws(MailError) in
            try await session.select(mailbox, readOnly: true)
            let validity = await session.selectedUIDValidity
            self.reconcileUIDValidity(validity, for: mailbox)

            var uids = try await session.search([.text("ALL")])
            if let uid { uids.removeAll { $0 >= uid } }
            let page = Array(uids.suffix(limit))
            guard !page.isEmpty else {
                return (page, uids.count > page.count, [], [:], validity)
            }

            let cached = self.mailboxCaches[mailbox]?.summaries ?? [:]
            let cachedUIDs = page.filter { cached[$0] != nil }
            let missingUIDs = page.filter { cached[$0] == nil }

            let freshFlags = cachedUIDs.isEmpty ? [:] : try await session.fetchFlags(cachedUIDs)
            let fetchedRaw = missingUIDs.isEmpty ? [] : try await session.fetch(missingUIDs, items: Self.summaryItems)
            return (page, uids.count > page.count, fetchedRaw, freshFlags, validity)
        }

        // Parse newly fetched headers and previews after releasing the IMAP connection lock.
        let parsedNew = await Self.parseSummaries(batch.fetchedRaw, in: mailbox)

        var cache = mailboxCaches[mailbox] ?? CachedMailbox(uidValidity: batch.uidValidity)
        if let validity = batch.uidValidity { cache.uidValidity = validity }
        for (cachedUID, flags) in batch.freshFlags {
            cache.summaries[cachedUID]?.isSeen = flags.contains("\\seen")
        }
        for summary in parsedNew {
            cache.summaries[summary.id.uid] = summary
        }
        if cache.summaries.count > Self.maxCachedSummariesPerMailbox {
            let kept = Set(cache.summaries.keys.sorted().suffix(Self.maxCachedSummariesPerMailbox))
            cache.summaries = cache.summaries.filter { kept.contains($0.key) }
        }
        mailboxCaches[mailbox] = cache

        let messages = batch.page.compactMap { cache.summaries[$0] }.sorted { $0.id.uid > $1.id.uid }
        return SummaryPage(messages: messages, hasMore: batch.hasMore)
    }

    public func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage] {
        guard !ids.isEmpty else { return [] }
        var loaded: [MessageSummary.ID: FullMessage] = [:]
        var missing: [MessageSummary.ID] = []
        for id in ids {
            if let cached = messageCache.get(id) {
                loaded[id] = cached
            } else {
                missing.append(id)
            }
        }
        if missing.isEmpty {
            return ids.compactMap { loaded[$0] }
        }

        for (mailbox, group) in Dictionary(grouping: missing, by: \.mailbox) {
            let (fetched, invalidated) = try await withSession { session throws(MailError) -> ([IMAPSession.Message], Bool) in
                try await session.select(mailbox, readOnly: true)
                let validity = await session.selectedUIDValidity
                let didReset = self.reconcileUIDValidity(validity, for: mailbox)
                let uidsToFetch = didReset
                    ? ids.filter { $0.mailbox == mailbox }.map(\.uid)
                    : group.map(\.uid)
                let fetched = try await session.fetch(uidsToFetch, items: "BODY.PEEK[]")
                return (fetched, didReset)
            }
            if invalidated {
                for id in ids where id.mailbox == mailbox { loaded[id] = nil }
            }
            let parsed = await Self.parseFullMessages(fetched, in: mailbox)
            for full in parsed {
                loaded[full.id] = full
                messageCache.insert(full)
            }
        }
        return ids.compactMap { loaded[$0] }
    }

    public func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]] {
        guard !messageIDs.isEmpty else { return [:] }
        return try await withSession { session throws(MailError) in
            try await session.select(mailbox, readOnly: true)
            var found: [String: [MessageSummary.ID]] = [:]
            // Each id is asked about once, however many moved messages share it.
            for messageID in messageIDs where found[messageID] == nil {
                let uids = try await session.search([.text("HEADER Message-ID "), .string(messageID)])
                if !uids.isEmpty {
                    found[messageID] = uids.map { MessageSummary.ID(mailbox: mailbox, uid: $0) }
                }
            }
            return found
        }
    }

    public func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary] {
        try await withSession { session throws(MailError) in
            try await session.select(mailbox, readOnly: true)
            // Naming the charset is required for anything but ASCII, and harmless for ASCII.
            let uids = try await session.search([.text("CHARSET UTF-8 TEXT "), .string(query)])
            let fetched = try await session.fetch(Array(uids.suffix(limit)), items: Self.summaryItems)
            return fetched.map { Self.summary($0, in: mailbox) }.sorted { $0.id.uid > $1.id.uid }
        }
    }

    // MARK: Changing

    public func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError) {
        for (mailbox, group) in Dictionary(grouping: ids, by: \.mailbox) {
            try await withSession { session throws(MailError) in
                try await session.select(mailbox, readOnly: false)
                try await session.store(group.map(\.uid), flag: "\\Seen", set: seen)
            }
            for id in group {
                mailboxCaches[mailbox]?.summaries[id.uid]?.isSeen = seen
                messageCache.updateSeen(seen, for: id)
            }
        }
    }

    public func createMailbox(_ path: String) async throws(MailError) {
        try await withSession { session throws(MailError) in try await session.create(path) }
    }

    public func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError) {
        for (source, group) in Dictionary(grouping: ids, by: \.mailbox) where source != mailbox {
            var copiedOnly = false
            try await withSession { session throws(MailError) in
                try await session.select(source, readOnly: false)
                let uids = group.map(\.uid)
                do throws(MailError) {
                    try await session.move(uids, to: mailbox)
                } catch where error.kind == .refused && Self.isVirtualAllMail(source) && Self.isLabelMailbox(mailbox) {
                    // Proton Mail Bridge (and some All Mail views) refuse removing a message
                    // from All Mail when applying a Label; UID COPY applies the label cleanly.
                    try await session.copy(uids, to: mailbox)
                    copiedOnly = true
                }
            }
            if !copiedOnly {
                evict(group)
            }
        }
    }

    private static func isVirtualAllMail(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower == "all mail" || lower.hasSuffix("/all mail")
    }

    private static func isLabelMailbox(_ path: String) -> Bool {
        path.lowercased().hasPrefix("labels/")
    }

    public func append(_ message: Data, to mailbox: String) async throws(MailError) {
        try await withSession { session throws(MailError) in
            try await session.append(message, to: mailbox, flags: "\\Seen")
        }
    }

    public func delete(_ ids: [MessageSummary.ID]) async throws(MailError) {
        for (mailbox, group) in Dictionary(grouping: ids, by: \.mailbox) {
            try await withSession { session throws(MailError) in
                try await session.select(mailbox, readOnly: false)
                try await session.delete(group.map(\.uid))
            }
            evict(group)
        }
    }

    public func send(_ mail: OutgoingMail) async throws(MailError) {
        let message = mail.rfc5322(messageID: OutgoingMail.newMessageID(for: mail.from), date: now())
        let recipients = mail.recipients.map(\.address)
        try await withFreshCredential { credential throws(MailError) in
            try await SMTPClient.send(
                message,
                from: mail.from.address,
                to: recipients,
                via: account.smtp,
                username: account.username,
                credential: credential,
                using: connector
            )
        }
        guard !account.serverSavesSentMail else { return }
        let directory = try await self.directory()
        if let sent = directory.path(for: .sent) {
            try await append(message, to: sent)
        }
    }

    public func waitForChange(in mailbox: String) async throws(MailError) {
        let idle = try await openSession()
        do {
            try await idle.select(mailbox, readOnly: true)
            try await idle.waitForChange(patience: Self.idlePatience)
            await idle.close()
        } catch {
            await idle.close()
            throw error
        }
    }

    // MARK: Connection

    private func openSession() async throws(MailError) -> IMAPSession {
        try await withFreshCredential { credential throws(MailError) in
            try await IMAPSession.open(account.imap, username: account.username, credential: credential, using: connector)
        }
    }

    /// Runs a login-bearing operation and retries once with a forced OAuth refresh if
    /// the server refused an access token that was revoked before its local expiry.
    private func withFreshCredential<Value: Sendable>(
        _ operation: (MailCredential) async throws(MailError) -> Value
    ) async throws(MailError) -> Value {
        let initial = try await credentials.credential(forceRefresh: false)
        do {
            return try await operation(initial)
        } catch where error.kind == .loginRefused && credentials.supportsRefresh {
            let refreshed = try await credentials.credential(forceRefresh: true)
            return try await operation(refreshed)
        }
    }

    /// Runs commands on the shared connection, dialling it if needed, once every
    /// request ahead of this one has finished. A connection that turns out to be dead
    /// is replaced and the commands run once more; a desynchronised (`.garbled`) socket
    /// is closed so subsequent requests start cleanly.
    private func withSession<Value: Sendable>(
        _ commands: (IMAPSession) async throws(MailError) -> Value
    ) async throws(MailError) -> Value {
        guard await takeConnection() else {
            throw MailError(.unreachable, "Cancelled")
        }
        defer { releaseConnection() }
        if Task.isCancelled {
            throw MailError(.unreachable, "Cancelled")
        }
        if let session {
            do {
                return try await commands(session)
            } catch {
                if error.kind == .garbled {
                    await session.close()
                    self.session = nil
                    throw error
                }
                guard error.kind == .unreachable else { throw error }
                await session.close()
                self.session = nil
                if Task.isCancelled { throw error }
            }
        }
        let fresh = try await openSession()
        session = fresh
        do {
            return try await commands(fresh)
        } catch {
            if error.kind == .unreachable || error.kind == .garbled {
                await fresh.close()
                self.session = nil
            }
            throw error
        }
    }

    private func takeConnection() async -> Bool {
        if Task.isCancelled { return false }
        guard isConnectionTaken else {
            isConnectionTaken = true
            return true
        }
        let waiterID = nextWaiterID
        nextWaiterID &+= 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: false)
                    return
                }
                waitingForConnection.append(ConnectionWaiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waitingForConnection.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waitingForConnection.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    /// Hands the connection straight to the next request in line, if there is one.
    private func releaseConnection() {
        if waitingForConnection.isEmpty {
            isConnectionTaken = false
        } else {
            waitingForConnection.removeFirst().continuation.resume(returning: true)
        }
    }

    // MARK: Cache coherence & parallel parsing

    @discardableResult
    private func reconcileUIDValidity(_ validity: UInt32?, for mailbox: String) -> Bool {
        guard let validity else { return false }
        if let existing = mailboxCaches[mailbox]?.uidValidity, existing != validity {
            mailboxCaches[mailbox] = CachedMailbox(uidValidity: validity)
            messageCache.removeAll(in: mailbox)
            return true
        }
        if mailboxCaches[mailbox] == nil {
            mailboxCaches[mailbox] = CachedMailbox(uidValidity: validity)
        } else {
            mailboxCaches[mailbox]?.uidValidity = validity
        }
        return false
    }

    private func evict(_ ids: [MessageSummary.ID]) {
        for id in ids {
            mailboxCaches[id.mailbox]?.summaries.removeValue(forKey: id.uid)
            messageCache.remove(id)
        }
    }

    private static func parseSummaries(_ raw: [IMAPSession.Message], in mailbox: String) async -> [MessageSummary] {
        guard raw.count >= 16 else {
            return raw.map { summary($0, in: mailbox) }
        }
        let chunkSize = max(8, (raw.count + 5) / 6)
        return await withTaskGroup(of: [MessageSummary].self) { group in
            for start in stride(from: 0, to: raw.count, by: chunkSize) {
                let slice = Array(raw[start..<min(start + chunkSize, raw.count)])
                group.addTask {
                    slice.map { summary($0, in: mailbox) }
                }
            }
            var parsed: [MessageSummary] = []
            parsed.reserveCapacity(raw.count)
            for await chunk in group {
                parsed.append(contentsOf: chunk)
            }
            return parsed
        }
    }

    private static func parseFullMessages(_ raw: [IMAPSession.Message], in mailbox: String) async -> [FullMessage] {
        guard raw.count > 1 else {
            return raw.compactMap { parseFullMessage($0, in: mailbox) }
        }
        return await withTaskGroup(of: FullMessage?.self) { group in
            for item in raw {
                group.addTask {
                    parseFullMessage(item, in: mailbox)
                }
            }
            var parsed: [FullMessage] = []
            parsed.reserveCapacity(raw.count)
            for await message in group {
                if let message { parsed.append(message) }
            }
            return parsed
        }
    }

    private static func parseFullMessage(_ message: IMAPSession.Message, in mailbox: String) -> FullMessage? {
        guard let raw = message.full else { return nil }
        let parsed = MIMEMessage(raw)
        let id = MessageSummary.ID(mailbox: mailbox, uid: message.uid)
        return FullMessage(
            summary: MessageSummary(id: id, flags: message.flags, received: message.received, headers: parsed.headers, partialBody: Data()),
            html: parsed.html,
            attachments: parsed.attachments,
            references: parsed.headers.messageIDs("references"),
            raw: raw
        )
    }

    // MARK: Mapping

    private static func summary(_ message: IMAPSession.Message, in mailbox: String) -> MessageSummary {
        MessageSummary(
            id: .init(mailbox: mailbox, uid: message.uid),
            flags: message.flags,
            received: message.received,
            headers: MIMEHeaders(message.header ?? Data()),
            partialBody: message.text ?? Data()
        )
    }

    static func mailbox(_ listed: IMAPSession.Mailbox) -> Mailbox {
        let readable = IMAPMailboxName.decode(listed.name)
        let leaf = listed.delimiter.flatMap { readable.components(separatedBy: $0).last } ?? readable
        return Mailbox(
            path: listed.name,
            displayPath: readable,
            name: leaf,
            role: role(of: listed),
            isSelectable: !listed.attributes.contains("\\noselect")
        )
    }

    /// The server's own special-use flag where it gives one, and otherwise the names
    /// servers conventionally use.
    private static func role(of listed: IMAPSession.Mailbox) -> Mailbox.Role? {
        if listed.name.uppercased() == "INBOX" { return .inbox }
        let flagged: [(String, Mailbox.Role)] = [
            ("\\sent", .sent), ("\\drafts", .drafts), ("\\trash", .trash),
            ("\\junk", .spam), ("\\archive", .archive), ("\\all", .all),
        ]
        if let match = flagged.first(where: { listed.attributes.contains($0.0) }) { return match.1 }
        switch listed.name.lowercased() {
        case "sent", "sent mail", "sent messages", "sent items": return .sent
        case "drafts": return .drafts
        case "trash", "deleted messages", "deleted items": return .trash
        case "spam", "junk", "junk mail": return .spam
        case "archive": return .archive
        case "all mail": return .all
        default: return nil
        }
    }
}

/// Bounded in-memory LRU cache of `FullMessage` instances keyed by `(mailbox, uid)`.
struct FullMessageCache {
    private struct Entry {
        var message: FullMessage
        let bytes: Int
        var lastUsed: UInt64
    }

    private let maxBytes: Int
    private let maxCount: Int
    private var entries: [MessageSummary.ID: Entry] = [:]
    private var totalBytes = 0
    private var clock: UInt64 = 0

    init(maxBytes: Int = 48 * 1024 * 1024, maxCount: Int = 120) {
        self.maxBytes = maxBytes
        self.maxCount = maxCount
    }

    mutating func get(_ id: MessageSummary.ID) -> FullMessage? {
        guard var entry = entries[id] else { return nil }
        clock &+= 1
        entry.lastUsed = clock
        entries[id] = entry
        return entry.message
    }

    mutating func insert(_ message: FullMessage) {
        let size = max(1, message.raw.count + message.html.utf8.count)
        guard size <= maxBytes else { return }
        if let existing = entries[message.id] {
            totalBytes -= existing.bytes
        }
        clock &+= 1
        entries[message.id] = Entry(message: message, bytes: size, lastUsed: clock)
        totalBytes += size
        evictIfNeeded()
    }

    mutating func updateSeen(_ seen: Bool, for id: MessageSummary.ID) {
        guard var entry = entries[id] else { return }
        var summary = entry.message.summary
        summary.isSeen = seen
        entry.message = FullMessage(
            summary: summary,
            html: entry.message.html,
            attachments: entry.message.attachments,
            references: entry.message.references,
            raw: entry.message.raw
        )
        entries[id] = entry
    }

    mutating func remove(_ id: MessageSummary.ID) {
        if let removed = entries.removeValue(forKey: id) {
            totalBytes -= removed.bytes
        }
    }

    mutating func removeAll(in mailbox: String) {
        let victims = entries.keys.filter { $0.mailbox == mailbox }
        for id in victims {
            remove(id)
        }
    }

    private mutating func evictIfNeeded() {
        while (totalBytes > maxBytes || entries.count > maxCount),
              let oldest = entries.min(by: { $0.value.lastUsed < $1.value.lastUsed })?.key {
            remove(oldest)
        }
    }
}
