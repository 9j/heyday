import Foundation

/// Transparent `MailService` decorator that keeps the account's Set Aside mailbox
/// cached on disk (`OfflineSetAsideStore`) — syncing summaries, serving Set Aside
/// bodies instantaneously from disk, prefetching missing bodies in the background,
/// and falling back seamlessly to offline storage whenever the network drops.
public actor SetAsideCachingMailService: MailService {
    private let upstream: any MailService
    public let store: OfflineSetAsideStore
    private var setAsidePath: String
    /// Latest known `Message-ID` lookup for Set Aside UIDs in this session so
    /// cross-session UID changes (e.g. Proton Direct or IMAP UIDVALIDITY resets)
    /// still hit cached bodies by immutable `Message-ID`.
    private var messageIDByUID: [MessageSummary.ID: String] = [:]

    public init(
        upstream: any MailService,
        store: OfflineSetAsideStore,
        setAsidePath: String
    ) {
        self.upstream = upstream
        self.store = store
        self.setAsidePath = setAsidePath
    }

    public func updateSetAsidePath(_ path: String) {
        setAsidePath = path
    }

    // MARK: - Background prefetch

    /// Downloads and stores full decrypted bodies (including attachments & raw `.eml`)
    /// for every Set Aside summary not yet persisted on disk.
    public func prefetchSetAside(
        summaries: [MessageSummary],
        isComplete: Bool = true,
        onStatus: (@Sendable (OfflineSetAsideStatus) -> Void)? = nil
    ) async -> OfflineSetAsideStatus {
        let visible = summaries.filter { !$0.isAppData }
        for summary in visible {
            if let mid = summary.messageID {
                messageIDByUID[summary.id] = mid
            }
        }

        await store.syncSummaries(visible, mailboxPath: setAsidePath, pruneMissing: isComplete)

        guard !visible.isEmpty else {
            onStatus?(.empty)
            return .empty
        }

        let missing = await store.missingBodySummaries(among: visible)
        if missing.isEmpty {
            let status = OfflineSetAsideStatus.saved(count: visible.count)
            onStatus?(status)
            return status
        }

        var cachedCount = visible.count - missing.count
        onStatus?(.saving(cached: cachedCount, total: visible.count))

        let batchSize = 6
        for start in stride(from: 0, to: missing.count, by: batchSize) {
            if Task.isCancelled { break }
            let batch = Array(missing[start..<min(start + batchSize, missing.count)])
            do {
                let fetched = try await upstream.messages(batch.map(\.id))
                if !fetched.isEmpty {
                    await store.saveFullMessages(fetched)
                    cachedCount = min(visible.count, cachedCount + fetched.count)
                    onStatus?(.saving(cached: cachedCount, total: visible.count))
                }
            } catch {
                // Network dropped or server refused mid-prefetch: keep everything
                // saved so far and stop politely until the next refresh.
                break
            }
        }

        let finalStatus = await store.status(for: visible)
        onStatus?(finalStatus)
        return finalStatus
    }

    // MARK: - MailService

    public func directory() async throws(MailError) -> MailboxDirectory {
        try await upstream.directory()
    }

    public func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage {
        let isSetAside = mailbox == setAsidePath
        do throws(MailError) {
            let page = try await upstream.summaries(in: mailbox, olderThan: uid, limit: limit)
            if isSetAside {
                for summary in page.messages {
                    if let mid = summary.messageID {
                        messageIDByUID[summary.id] = mid
                    }
                }
                if uid == nil {
                    await store.syncSummaries(page.messages, mailboxPath: mailbox, pruneMissing: !page.hasMore)
                }
            }
            return page
        } catch {
            if isSetAside && error.kind == .unreachable {
                let cached = await store.loadIndex()
                if !cached.summaries.isEmpty || cached.updatedAt > .distantPast {
                    return Self.paginate(cached.summaries, mailbox: mailbox, olderThan: uid, limit: limit)
                }
            }
            throw error
        }
    }

    public func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage] {
        guard !ids.isEmpty else { return [] }

        var resolved: [MessageSummary.ID: FullMessage] = [:]
        var missing: [MessageSummary.ID] = []

        for id in ids {
            if id.mailbox == setAsidePath,
               let cached = await store.loadFullMessage(for: id, messageID: messageIDByUID[id]) {
                resolved[id] = cached
            } else {
                missing.append(id)
            }
        }

        if !missing.isEmpty {
            do throws(MailError) {
                let fetched = try await upstream.messages(missing)
                let setAsideFetched = fetched.filter { $0.id.mailbox == setAsidePath }
                if !setAsideFetched.isEmpty {
                    await store.saveFullMessages(setAsideFetched)
                }
                for message in fetched {
                    resolved[message.id] = message
                }
            } catch {
                // If offline and any remaining IDs exist in the offline store (e.g. opened
                // from Search/Mebox referencing a Set Aside copy), serve them before failing.
                if error.kind == .unreachable {
                    for id in missing where resolved[id] == nil {
                        if let cached = await store.loadFullMessage(for: id, messageID: messageIDByUID[id]) {
                            resolved[id] = cached
                        }
                    }
                    let ordered = ids.compactMap { resolved[$0] }
                    if !ordered.isEmpty {
                        return ordered
                    }
                }
                throw error
            }
        }

        return ids.compactMap { resolved[$0] }
    }

    public func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError) {
        let setAsideIDs = ids.filter { $0.mailbox == setAsidePath }
        if !setAsideIDs.isEmpty {
            await store.updateSeen(seen, for: setAsideIDs)
        }
        do throws(MailError) {
            try await upstream.setSeen(seen, for: ids)
        } catch {
            // Reading a cached Set Aside email while offline should stay silent
            // instead of showing a server-refusal alert.
            if error.kind == .unreachable, !setAsideIDs.isEmpty, setAsideIDs.count == ids.count {
                return
            }
            throw error
        }
    }

    public func createMailbox(_ path: String) async throws(MailError) {
        try await upstream.createMailbox(path)
    }

    public func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError) {
        try await upstream.move(ids, to: mailbox)
    }

    public func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary] {
        try await upstream.search(query, in: mailbox, limit: limit)
    }

    public func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]] {
        try await upstream.find(messageIDs: messageIDs, in: mailbox)
    }

    public func send(_ mail: OutgoingMail) async throws(MailError) {
        try await upstream.send(mail)
    }

    public func append(_ message: Data, to mailbox: String) async throws(MailError) {
        try await upstream.append(message, to: mailbox)
    }

    public func delete(_ ids: [MessageSummary.ID]) async throws(MailError) {
        try await upstream.delete(ids)
    }

    public func waitForChange(in mailbox: String) async throws(MailError) {
        try await upstream.waitForChange(in: mailbox)
    }

    // MARK: - Pagination helper

    static func paginate(
        _ summaries: [MessageSummary],
        mailbox: String,
        olderThan uid: UInt32?,
        limit: Int
    ) -> SummaryPage {
        let clampedLimit = max(1, limit)
        let matching = summaries.map { summary -> MessageSummary in
            guard summary.id.mailbox != mailbox else { return summary }
            return MessageSummary(
                id: MessageSummary.ID(mailbox: mailbox, uid: summary.id.uid),
                messageID: summary.messageID,
                threadRoot: summary.threadRoot,
                from: summary.from,
                to: summary.to,
                cc: summary.cc,
                subject: summary.subject,
                date: summary.date,
                received: summary.received,
                isSeen: summary.isSeen,
                hasAttachments: summary.hasAttachments,
                preview: summary.preview
            )
        }

        let slice: ArraySlice<MessageSummary>
        if let uid, let idx = matching.firstIndex(where: { $0.id.uid == uid }) {
            let nextStart = matching.index(after: idx)
            slice = nextStart < matching.endIndex ? matching[nextStart...] : []
        } else if uid != nil {
            slice = []
        } else {
            slice = matching[...]
        }

        let pageItems = Array(slice.prefix(clampedLimit))
        let hasMore = slice.count > clampedLimit
        return SummaryPage(messages: pageItems, hasMore: hasMore)
    }
}

/// Pure local read-only `MailService` backed by `OfflineSetAsideStore`, used when the app
/// is cold-launched completely offline (e.g. Airplane Mode) so saved Set Aside emails remain
/// browsable, readable, printable, and exportable.
public actor OfflineSetAsideMailService: MailService {
    private let store: OfflineSetAsideStore

    public init(store: OfflineSetAsideStore) {
        self.store = store
    }

    public func directory() async throws(MailError) -> MailboxDirectory {
        let index = await store.loadIndex()
        let path = index.mailboxPath.isEmpty ? MailboxDirectory.AppFolder.setAside.rawValue : index.mailboxPath
        return MailboxDirectory(mailboxes: [
            Mailbox(path: path, name: MailboxDirectory.AppFolder.setAside.rawValue, role: nil),
        ])
    }

    public func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage {
        let index = await store.loadIndex()
        return SetAsideCachingMailService.paginate(index.summaries, mailbox: mailbox, olderThan: uid, limit: limit)
    }

    public func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage] {
        var result: [FullMessage] = []
        result.reserveCapacity(ids.count)
        for id in ids {
            if let message = await store.loadFullMessage(for: id) {
                result.append(message)
            }
        }
        if result.isEmpty && !ids.isEmpty {
            throw MailError(.unreachable, "This email was not downloaded before going offline.")
        }
        return result
    }

    public func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError) {
        await store.updateSeen(seen, for: ids)
    }

    public func createMailbox(_ path: String) async throws(MailError) {
        throw MailError(.unreachable, "Offline mode is read-only.")
    }

    public func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError) {
        throw MailError(.unreachable, "Offline mode is read-only.")
    }

    public func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        let index = await store.loadIndex()
        return Array(index.summaries.filter { summary in
            summary.subject.lowercased().contains(q)
                || summary.preview.lowercased().contains(q)
                || (summary.from?.displayName.lowercased().contains(q) ?? false)
                || (summary.from?.address.lowercased().contains(q) ?? false)
        }.prefix(max(1, limit)))
    }

    public func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]] {
        let targets = Set(messageIDs)
        let index = await store.loadIndex()
        var found: [String: [MessageSummary.ID]] = [:]
        for summary in index.summaries {
            if let mid = summary.messageID, targets.contains(mid) {
                found[mid, default: []].append(summary.id)
            }
        }
        return found
    }

    public func send(_ mail: OutgoingMail) async throws(MailError) {
        throw MailError(.unreachable, "Reconnect to send mail.")
    }

    public func append(_ message: Data, to mailbox: String) async throws(MailError) {
        throw MailError(.unreachable, "Offline mode is read-only.")
    }

    public func delete(_ ids: [MessageSummary.ID]) async throws(MailError) {
        throw MailError(.unreachable, "Offline mode is read-only.")
    }

    public func waitForChange(in mailbox: String) async throws(MailError) {
        try? await Task.sleep(for: .seconds(3600))
    }
}

/// Persists remote images that were legitimately loaded inside Set Aside emails (safe/shared
/// images or images the user explicitly tapped "Load Images" on — never tracking pixels) and
/// serves them from disk whenever offline.
public struct OfflineSetAsideImageLoader: RemoteImageLoader {
    private let upstream: (any RemoteImageLoader)?
    private let store: OfflineSetAsideStore

    public init(upstream: (any RemoteImageLoader)?, store: OfflineSetAsideStore) {
        self.upstream = upstream
        self.store = store
    }

    public func image(at url: URL) async throws(ImageLoadError) -> RemoteImage {
        if let cached = await store.loadRemoteImage(for: url) {
            return cached
        }
        guard let upstream else {
            throw ImageLoadError("Offline — image not saved locally.")
        }
        let fetched = try await upstream.image(at: url)
        await store.saveRemoteImage(fetched, for: url)
        return fetched
    }
}
