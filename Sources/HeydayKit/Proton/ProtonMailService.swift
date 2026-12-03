import Foundation

/// `MailService` speaking directly to Proton Mail's end-to-end encrypted API via the
/// embedded `ProtonNative` Go bridge — works identically on iPhone, iPad, and Mac
/// without Proton Mail Bridge or any external server.
public actor ProtonMailService: MailService {
    private let account: MailAccount
    private let handle: UInt64
    private let transport: any ProtonNativeTransport
    private let onSessionRefreshed: (@Sendable (ProtonSession) -> Void)?

    private var session: ProtonSession
    private var isClosed = false
    private var uidTable = ProtonUIDTable()
    private var cachedLabels: [ProtonLabel] = []
    private var mapping = ProtonDirectoryMapper.build(from: [])
    private var metaByProtonID: [String: ProtonMessageMeta] = [:]
    private var messageCache = FullMessageCache()
    private var lastEventID: String?

    public init(
        account: MailAccount,
        handle: UInt64,
        session: ProtonSession,
        transport: any ProtonNativeTransport = ProtonNativeBridge(),
        onSessionRefreshed: (@Sendable (ProtonSession) -> Void)? = nil
    ) {
        self.account = account
        self.handle = handle
        self.session = session
        self.transport = transport
        self.onSessionRefreshed = onSessionRefreshed
    }

    /// Closes the underlying Go session and wipes unlocked OpenPGP private keys from memory.
    public func close(logout: Bool = false) async {
        guard !isClosed else { return }
        isClosed = true
        await transport.close(handle: handle, logout: logout)
    }

    // MARK: - MailService

    public func directory() async throws(MailError) -> MailboxDirectory {
        try await refreshLabels()
        await syncTokensIfChanged()
        return mapping.directory
    }

    public func summaries(in mailbox: String, olderThan uid: UInt32?, limit: Int) async throws(MailError) -> SummaryPage {
        let clampedLimit = max(1, limit)
        let labelID = try await resolveLabelID(for: mailbox)

        var endID: String?
        if let uid {
            guard let resolvedEndID = uidTable.protonID(for: uid) else {
                return SummaryPage(messages: [], hasMore: false)
            }
            endID = resolvedEndID
        }

        // Proton's `EndID` is inclusive, so ask for extra slots to exclude `endID`
        // and still detect whether more pages exist.
        let requestedSize = endID == nil ? clampedLimit + 1 : clampedLimit + 2
        let listed: ProtonMessageList
        do throws(ProtonBridgeError) {
            listed = try await transport.listMessages(
                handle: handle,
                labelID: labelID,
                endID: endID,
                keyword: nil,
                externalID: nil,
                pageSize: requestedSize,
                desc: true
            )
        } catch {
            throw error.asMailError
        }

        await syncTokensIfChanged()

        var filtered = listed.messages
        if let endID {
            filtered.removeAll { $0.id == endID }
        }

        let hasMore = filtered.count > clampedLimit
        let pageItems = filtered.prefix(clampedLimit)
        let summaries = pageItems.map { makeSummary(from: $0, in: mailbox) }
        return SummaryPage(messages: summaries, hasMore: hasMore)
    }

    public func messages(_ ids: [MessageSummary.ID]) async throws(MailError) -> [FullMessage] {
        guard !ids.isEmpty else { return [] }

        var cachedResults: [MessageSummary.ID: FullMessage] = [:]
        var missing: [(id: MessageSummary.ID, protonID: String)] = []

        for id in ids {
            if let hit = messageCache.get(id) {
                cachedResults[id] = hit
            } else if let protonID = uidTable.protonID(for: id.uid) {
                missing.append((id, protonID))
            }
        }

        if !missing.isEmpty {
            let transport = transport
            let handle = handle
            let fetched: [(MessageSummary.ID, ProtonFetchedMessage)]
            do {
                fetched = try await fetchMessagesConcurrently(
                    missing,
                    handle: handle,
                    transport: transport
                )
            } catch let error as MailError {
                throw error
            } catch let error as ProtonBridgeError {
                throw error.asMailError
            } catch {
                throw MailError(.unreachable, error.localizedDescription)
            }

            await syncTokensIfChanged()

            for (id, item) in fetched {
                let full = buildFullMessage(from: item, id: id)
                messageCache.insert(full)
                cachedResults[id] = full
            }
        }

        return ids.compactMap { cachedResults[$0] }
    }

    public func setSeen(_ seen: Bool, for ids: [MessageSummary.ID]) async throws(MailError) {
        let protonIDs = uniqueProtonIDs(for: ids)
        guard !protonIDs.isEmpty else { return }

        do throws(ProtonBridgeError) {
            try await transport.setRead(handle: handle, messageIDs: protonIDs, read: seen)
        } catch {
            throw error.asMailError
        }

        await syncTokensIfChanged()

        for id in ids {
            messageCache.updateSeen(seen, for: id)
            if let pid = uidTable.protonID(for: id.uid), let meta = metaByProtonID[pid] {
                metaByProtonID[pid] = ProtonMessageMeta(
                    id: meta.id,
                    conversationId: meta.conversationId,
                    addressId: meta.addressId,
                    labelIds: meta.labelIds,
                    externalId: meta.externalId,
                    subject: meta.subject,
                    sender: meta.sender,
                    toList: meta.toList,
                    ccList: meta.ccList,
                    time: meta.time,
                    size: meta.size,
                    unread: !seen,
                    numAttachments: meta.numAttachments
                )
            }
        }
    }

    public func createMailbox(_ path: String) async throws(MailError) {
        try await refreshLabels()
        if mapping.pathToLabelID[path] != nil { return }

        let parsed = ProtonDirectoryMapper.parseCreationPath(path)
        guard !parsed.segments.isEmpty else {
            throw MailError(.refused, "Folder name cannot be empty.")
        }

        var parentID: String?
        var prefix = parsed.isFolder ? "Folders" : "Labels"

        for segment in parsed.segments {
            let candidatePath = "\(prefix)/\(segment)"
            if let existingID = mapping.pathToLabelID[candidatePath] {
                parentID = existingID
                prefix = candidatePath
                continue
            }

            let created: ProtonLabel
            do throws(ProtonBridgeError) {
                created = try await transport.createLabel(
                    handle: handle,
                    name: segment,
                    parentID: parsed.isFolder ? parentID : nil,
                    isFolder: parsed.isFolder
                )
            } catch {
                throw error.asMailError
            }
            parentID = created.id
            prefix = candidatePath
        }

        try await refreshLabels()
        await syncTokensIfChanged()
    }

    public func move(_ ids: [MessageSummary.ID], to mailbox: String) async throws(MailError) {
        guard !ids.isEmpty else { return }
        let destLabelID = try await resolveLabelID(for: mailbox)
        let destKind = mapping.labelIDToKind[destLabelID] ?? .exclusiveLocation

        let bySource = Dictionary(grouping: ids, by: \.mailbox)
        for (sourceMailbox, group) in bySource {
            let protonIDs = uniqueProtonIDs(for: group)
            guard !protonIDs.isEmpty else { continue }

            do throws(ProtonBridgeError) {
                try await transport.labelMessages(handle: handle, messageIDs: protonIDs, labelID: destLabelID, add: true)
            } catch {
                throw error.asMailError
            }

            // Moving from one non-exclusive tag (`Labels/*` or `Starred`) to another tag
            // should also drop the source tag so drag-and-drop moves behave intuitively.
            if destKind == .tag,
               let sourceLabelID = mapping.pathToLabelID[sourceMailbox],
               sourceLabelID != destLabelID,
               mapping.labelIDToKind[sourceLabelID] == .tag {
                do throws(ProtonBridgeError) {
                    try await transport.labelMessages(handle: handle, messageIDs: protonIDs, labelID: sourceLabelID, add: false)
                } catch {
                    throw error.asMailError
                }
            }
        }

        await syncTokensIfChanged()
        for id in ids {
            messageCache.remove(id)
        }
    }

    public func search(_ query: String, in mailbox: String, limit: Int) async throws(MailError) -> [MessageSummary] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let labelID = try await resolveLabelID(for: mailbox)
        // Proton's `All Mail` ("5") covers every folder; omitting `LabelID` searches across
        // the account while still respecting specific folder/label scopes when chosen.
        let filterLabelID = labelID == ProtonDirectoryMapper.SystemLabel.allMail ? nil : labelID

        let listed: ProtonMessageList
        do throws(ProtonBridgeError) {
            listed = try await transport.listMessages(
                handle: handle,
                labelID: filterLabelID,
                endID: nil,
                keyword: trimmed,
                externalID: nil,
                pageSize: max(1, min(limit, 150)),
                desc: true
            )
        } catch {
            throw error.asMailError
        }

        await syncTokensIfChanged()
        return listed.messages.prefix(limit).map { makeSummary(from: $0, in: mailbox) }
    }

    public func find(messageIDs: [String], in mailbox: String) async throws(MailError) -> [String: [MessageSummary.ID]] {
        guard !messageIDs.isEmpty else { return [:] }
        let labelID = try await resolveLabelID(for: mailbox)

        var found: [String: [MessageSummary.ID]] = [:]
        for original in messageIDs {
            let rawExternal = ProtonDirectoryMapper.rawExternalID(original)
            guard !rawExternal.isEmpty else { continue }

            let listed: ProtonMessageList
            do throws(ProtonBridgeError) {
                listed = try await transport.listMessages(
                    handle: handle,
                    labelID: labelID,
                    endID: nil,
                    keyword: nil,
                    externalID: rawExternal,
                    pageSize: 50,
                    desc: false
                )
            } catch {
                throw error.asMailError
            }

            let matches = listed.messages.map { meta in
                MessageSummary.ID(mailbox: mailbox, uid: uidTable.uid(for: meta.id, timestamp: meta.time))
            }
            if !matches.isEmpty {
                found[original] = matches
            }
        }

        await syncTokensIfChanged()
        return found
    }

    public func send(_ mail: OutgoingMail) async throws(MailError) {
        let externalID = OutgoingMail.newMessageID(for: mail.from)
        var parentID: String?

        if let inReplyTo = mail.inReplyTo {
            let rawParentExternal = ProtonDirectoryMapper.rawExternalID(inReplyTo)
            if !rawParentExternal.isEmpty,
               let match = try? await transport.listMessages(
                   handle: handle,
                   labelID: nil,
                   endID: nil,
                   keyword: nil,
                   externalID: rawParentExternal,
                   pageSize: 1,
                   desc: true
               ).messages.first {
                parentID = match.id
            }
        }

        do throws(ProtonBridgeError) {
            _ = try await transport.sendMessage(
                handle: handle,
                mail: mail,
                parentID: parentID,
                externalID: externalID
            )
        } catch {
            throw error.asMailError
        }

        await syncTokensIfChanged()
    }

    public func append(_ message: Data, to mailbox: String) async throws(MailError) {
        let labelID = try await resolveLabelID(for: mailbox)
        do throws(ProtonBridgeError) {
            _ = try await transport.importMessage(
                handle: handle,
                labelIDs: [labelID],
                rfc822: message,
                unread: false,
                fromEmail: account.sender.address
            )
        } catch {
            throw error.asMailError
        }
        await syncTokensIfChanged()
    }

    public func delete(_ ids: [MessageSummary.ID]) async throws(MailError) {
        guard !ids.isEmpty else { return }

        let byMailbox = Dictionary(grouping: ids, by: \.mailbox)
        for (mailbox, group) in byMailbox {
            let protonIDs = uniqueProtonIDs(for: group)
            guard !protonIDs.isEmpty else { continue }

            let labelID = (try? await resolveLabelID(for: mailbox)) ?? ""
            let kind = mapping.labelIDToKind[labelID]

            do throws(ProtonBridgeError) {
                if labelID == ProtonDirectoryMapper.SystemLabel.trash || labelID == ProtonDirectoryMapper.SystemLabel.spam {
                    // Deleting inside Trash or Spam permanently expunges the message
                    // (required by `MailDocumentStore.remove` and user empty-trash actions).
                    try await transport.deleteMessages(handle: handle, messageIDs: protonIDs)
                } else if kind == .tag, !labelID.isEmpty {
                    // Removing from a user Label or Starred simply unlabels it.
                    try await transport.labelMessages(handle: handle, messageIDs: protonIDs, labelID: labelID, add: false)
                } else {
                    // Deleting from Inbox / Archive / Folders moves it to Trash.
                    try await transport.labelMessages(
                        handle: handle,
                        messageIDs: protonIDs,
                        labelID: ProtonDirectoryMapper.SystemLabel.trash,
                        add: true
                    )
                }
            } catch {
                throw error.asMailError
            }
        }

        await syncTokensIfChanged()
        for id in ids {
            messageCache.remove(id)
        }
    }

    public func waitForChange(in mailbox: String) async throws(MailError) {
        let targetLabelID = try? await resolveLabelID(for: mailbox)

        while !Task.isCancelled {
            let poll: ProtonPollResult
            do throws(ProtonBridgeError) {
                poll = try await transport.pollEvents(
                    handle: handle,
                    lastEventID: lastEventID,
                    intervalMS: 12_000,
                    maxWaitMS: 300_000
                )
            } catch {
                if error.kind == .cancelled { return }
                throw error.asMailError
            }

            lastEventID = poll.eventId
            await syncTokensIfChanged()

            guard poll.hasChanges else { continue }
            if poll.refreshAll == true { return }
            guard let targetLabelID,
                  targetLabelID != ProtonDirectoryMapper.SystemLabel.allMail,
                  let changed = poll.changedLabelIds,
                  !changed.isEmpty
            else {
                return
            }
            if changed.contains(targetLabelID) {
                return
            }
        }
    }

    // MARK: - Helpers

    private func refreshLabels() async throws(MailError) {
        let labels: [ProtonLabel]
        do throws(ProtonBridgeError) {
            labels = try await transport.getLabels(handle: handle)
        } catch {
            throw error.asMailError
        }
        cachedLabels = labels
        mapping = ProtonDirectoryMapper.build(from: labels)
    }

    private func resolveLabelID(for mailbox: String) async throws(MailError) -> String {
        if let hit = mapping.pathToLabelID[mailbox] {
            return hit
        }
        try await refreshLabels()
        if let hit = mapping.pathToLabelID[mailbox] {
            return hit
        }
        if let ciMatch = mapping.pathToLabelID.first(where: { $0.key.caseInsensitiveCompare(mailbox) == .orderedSame })?.value {
            return ciMatch
        }
        throw MailError(.missing, "Proton mailbox “\(mailbox)” does not exist.")
    }

    private func uniqueProtonIDs(for ids: [MessageSummary.ID]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(ids.count)
        for id in ids {
            guard let pid = uidTable.protonID(for: id.uid), seen.insert(pid).inserted else { continue }
            result.append(pid)
        }
        return result
    }

    private func makeSummary(from meta: ProtonMessageMeta, in mailbox: String) -> MessageSummary {
        metaByProtonID[meta.id] = meta
        let uid = uidTable.uid(for: meta.id, timestamp: meta.time)
        let id = MessageSummary.ID(mailbox: mailbox, uid: uid)
        let date = meta.time > 0 ? Date(timeIntervalSince1970: TimeInterval(meta.time)) : nil
        let messageID = ProtonDirectoryMapper.normalizedMessageID(meta.externalId)
        let threadRoot = meta.conversationId.isEmpty ? messageID : "proton:\(meta.conversationId)"
        let cachedPreview = messageCache.get(id)?.summary.preview ?? ""

        return MessageSummary(
            id: id,
            messageID: messageID,
            threadRoot: threadRoot,
            from: meta.sender?.asEmailAddress,
            to: meta.toList.map(\.asEmailAddress),
            cc: meta.ccList.map(\.asEmailAddress),
            subject: meta.subject,
            date: date,
            received: date,
            isSeen: !meta.unread,
            hasAttachments: meta.numAttachments > 0,
            preview: cachedPreview
        )
    }

    private func buildFullMessage(from fetched: ProtonFetchedMessage, id: MessageSummary.ID) -> FullMessage {
        let parsed = MIMEMessage(fetched.rfc822)
        let meta = metaByProtonID[fetched.id]
        let date = parsed.headers.date ?? (fetched.time > 0 ? Date(timeIntervalSince1970: TimeInterval(fetched.time)) : nil)
        let messageID = parsed.headers.messageIDs("message-id").first
            ?? ProtonDirectoryMapper.normalizedMessageID(fetched.externalId)
        let references = parsed.headers.messageIDs("references")
        let threadRoot: String?
        if let convID = meta?.conversationId, !convID.isEmpty {
            threadRoot = "proton:\(convID)"
        } else {
            threadRoot = references.first ?? parsed.headers.messageIDs("in-reply-to").first ?? messageID
        }

        let summary = MessageSummary(
            id: id,
            messageID: messageID,
            threadRoot: threadRoot,
            from: parsed.headers.addresses("from").first ?? meta?.sender?.asEmailAddress,
            to: parsed.headers.addresses("to").isEmpty ? (meta?.toList.map(\.asEmailAddress) ?? []) : parsed.headers.addresses("to"),
            cc: parsed.headers.addresses("cc").isEmpty ? (meta?.ccList.map(\.asEmailAddress) ?? []) : parsed.headers.addresses("cc"),
            subject: parsed.headers.text("subject") ?? meta?.subject ?? "",
            date: date,
            received: fetched.time > 0 ? Date(timeIntervalSince1970: TimeInterval(fetched.time)) : date,
            isSeen: !fetched.unread,
            hasAttachments: !parsed.attachments.isEmpty || (meta?.numAttachments ?? 0) > 0,
            preview: Self.previewSnippet(from: parsed.html)
        )

        return FullMessage(
            summary: summary,
            html: parsed.html,
            attachments: parsed.attachments,
            references: references,
            raw: fetched.rfc822
        )
    }

    private func fetchMessagesConcurrently(
        _ items: [(id: MessageSummary.ID, protonID: String)],
        handle: UInt64,
        transport: any ProtonNativeTransport
    ) async throws -> [(MessageSummary.ID, ProtonFetchedMessage)] {
        if items.count == 1, let only = items.first {
            let fetched = try await transport.getMessageRFC822(handle: handle, messageID: only.protonID)
            return [(only.id, fetched)]
        }

        let maxConcurrency = 4
        return try await withThrowingTaskGroup(of: (MessageSummary.ID, ProtonFetchedMessage).self) { group in
            var results: [(MessageSummary.ID, ProtonFetchedMessage)] = []
            results.reserveCapacity(items.count)
            var index = 0

            while index < min(maxConcurrency, items.count) {
                let item = items[index]
                index += 1
                group.addTask {
                    let fetched = try await transport.getMessageRFC822(handle: handle, messageID: item.protonID)
                    return (item.id, fetched)
                }
            }

            for try await pair in group {
                results.append(pair)
                if index < items.count {
                    let next = items[index]
                    index += 1
                    group.addTask {
                        let fetched = try await transport.getMessageRFC822(handle: handle, messageID: next.protonID)
                        return (next.id, fetched)
                    }
                }
            }
            return results
        }
    }

    private func syncTokensIfChanged() async {
        guard let onSessionRefreshed,
              let tokens = try? await transport.latestAuth(handle: handle)
        else { return }
        if tokens.accessToken != session.accessToken || tokens.refreshToken != session.refreshToken {
            session.uid = tokens.uid
            session.accessToken = tokens.accessToken
            session.refreshToken = tokens.refreshToken
            onSessionRefreshed(session)
        }
    }

    private static func previewSnippet(from html: String) -> String {
        guard !html.isEmpty else { return "" }
        // Fast strip of HTML tags to produce a compact one-line preview when cached.
        var out = ""
        out.reserveCapacity(min(200, html.count))
        var inTag = false
        var lastWasSpace = true
        for ch in html {
            if ch == "<" {
                inTag = true
                continue
            }
            if ch == ">" {
                inTag = false
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
                continue
            }
            guard !inTag else { continue }
            if ch.isWhitespace || ch.isNewline {
                if !lastWasSpace {
                    out.append(" ")
                    lastWasSpace = true
                }
            } else {
                out.append(ch)
                lastWasSpace = false
                if out.count >= 180 { break }
            }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
