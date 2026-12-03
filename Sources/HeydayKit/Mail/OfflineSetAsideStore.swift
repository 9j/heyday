import CryptoKit
import Foundation

/// On-disk snapshot metadata for one account's offline Set Aside cache.
public struct OfflineSetAsideIndex: Codable, Equatable, Sendable {
    public var mailboxPath: String
    public var updatedAt: Date
    public var summaries: [MessageSummary]
    /// Maps each message's stable key (`messageID` when present, else `uid:<mailbox>:<uid>`)
    /// to its filename inside the `messages/` subdirectory.
    public var bodyFiles: [String: String]

    public init(
        mailboxPath: String = "",
        updatedAt: Date = .distantPast,
        summaries: [MessageSummary] = [],
        bodyFiles: [String: String] = [:]
    ) {
        self.mailboxPath = mailboxPath
        self.updatedAt = updatedAt
        self.summaries = summaries
        self.bodyFiles = bodyFiles
    }
}

/// Explicit finite state describing how up to date an account's offline Set Aside copy is.
public enum OfflineSetAsideStatus: Equatable, Sendable {
    case empty
    case saving(cached: Int, total: Int)
    case saved(count: Int)
}

/// Persists Set Aside conversations — summaries, full decrypted bodies, inline `cid:` images,
/// attachments, raw `.eml` bytes, and any loaded remote images — in a per-account directory so
/// pinned mail (boarding passes, confirmations, tickets, notes) stays readable completely offline.
///
/// Each message body lives in its own atomic file keyed by a stable identity (`Message-ID` when
/// available, falling back to `mailbox:uid`) so refreshing summaries never rewrites attachments
/// and messages removed from Set Aside are pruned promptly from disk.
public actor OfflineSetAsideStore {
    private static let indexFilename = "index.json"
    private static let messagesDirName = "messages"
    private static let imagesDirName = "images"
    private static let maxCachedImageBytes = 32 * 1024 * 1024

    public let directoryURL: URL
    private let fileManager = FileManager.default
    private var cachedIndex: OfflineSetAsideIndex?

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }

    // MARK: - Stable keys

    public static func stableKey(for summary: MessageSummary) -> String {
        if let messageID = summary.messageID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !messageID.isEmpty {
            return "mid:\(messageID.lowercased())"
        }
        return "uid:\(summary.id.mailbox):\(summary.id.uid)"
    }

    private static func hashedFilename(for key: String, ext: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).\(ext)"
    }

    // MARK: - Reading

    public func loadIndex() -> OfflineSetAsideIndex {
        if let cachedIndex { return cachedIndex }
        let url = directoryURL.appending(path: Self.indexFilename)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? Self.decoder.decode(OfflineSetAsideIndex.self, from: data)
        else {
            return OfflineSetAsideIndex()
        }
        cachedIndex = decoded
        return decoded
    }

    /// Synchronous lightweight snapshot for UI badges (e.g. "Open Set Aside Offline (3)")
    /// without blocking on actor hops.
    public nonisolated func loadIndexSynchronously() -> OfflineSetAsideIndex {
        let url = directoryURL.appending(path: Self.indexFilename)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? Self.decoder.decode(OfflineSetAsideIndex.self, from: data)
        else {
            return OfflineSetAsideIndex()
        }
        return decoded
    }

    public func cachedConversationCount() -> Int {
        let summaries = loadIndex().summaries.filter { !$0.isAppData }
        return Conversation.group(summaries).count
    }

    /// Loads a cached `FullMessage` matching `id` (or its `Message-ID` across UID changes),
    /// remapping `summary.id` to the requested `id` so callers in a live session match it cleanly.
    public func loadFullMessage(for id: MessageSummary.ID, messageID: String? = nil) -> FullMessage? {
        let index = loadIndex()
        var candidateKeys: [String] = []
        if let messageID, !messageID.isEmpty {
            candidateKeys.append("mid:\(messageID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())")
        }
        if let matchedSummary = index.summaries.first(where: { $0.id == id }) {
            let key = Self.stableKey(for: matchedSummary)
            if !candidateKeys.contains(key) { candidateKeys.append(key) }
        }
        candidateKeys.append("uid:\(id.mailbox):\(id.uid)")

        for key in candidateKeys {
            guard let filename = index.bodyFiles[key] else { continue }
            let url = messagesDirectory.appending(path: filename)
            guard let data = try? Data(contentsOf: url),
                  let stored = try? Self.decoder.decode(FullMessage.self, from: data)
            else { continue }
            if stored.id == id {
                return stored
            }
            // Remap UID/mailbox when a session (e.g. Proton Direct or UIDVALIDITY reset)
            // assigned a fresh session UID to the exact same Message-ID.
            let remappedSummary = MessageSummary(
                id: id,
                messageID: stored.summary.messageID,
                threadRoot: stored.summary.threadRoot,
                from: stored.summary.from,
                to: stored.summary.to,
                cc: stored.summary.cc,
                subject: stored.summary.subject,
                date: stored.summary.date,
                received: stored.summary.received,
                isSeen: stored.summary.isSeen,
                hasAttachments: stored.summary.hasAttachments,
                preview: stored.summary.preview
            )
            return FullMessage(
                summary: remappedSummary,
                html: stored.html,
                attachments: stored.attachments,
                references: stored.references,
                raw: stored.raw
            )
        }
        return nil
    }

    /// Returns which Set Aside summaries do not yet have a full body saved on disk.
    public func missingBodySummaries(among summaries: [MessageSummary]) -> [MessageSummary] {
        let index = loadIndex()
        return summaries.filter { summary in
            guard !summary.isAppData else { return false }
            let key = Self.stableKey(for: summary)
            guard let filename = index.bodyFiles[key] else { return true }
            let path = messagesDirectory.appending(path: filename).path()
            return !fileManager.fileExists(atPath: path)
        }
    }

    /// Computes the current offline sync status against the given Set Aside summaries.
    public func status(for summaries: [MessageSummary]) -> OfflineSetAsideStatus {
        let visible = summaries.filter { !$0.isAppData }
        guard !visible.isEmpty else { return .empty }
        let missing = missingBodySummaries(among: visible).count
        let cached = visible.count - missing
        return missing == 0 ? .saved(count: visible.count) : .saving(cached: cached, total: visible.count)
    }

    // MARK: - Writing & Pruning

    /// Replaces or merges the saved Set Aside summary list. When `pruneMissing` is true
    /// (the entire Set Aside mailbox was loaded), body files for messages removed from
    /// Set Aside are deleted promptly from disk.
    public func syncSummaries(
        _ summaries: [MessageSummary],
        mailboxPath: String,
        pruneMissing: Bool = true,
        now: Date = Date()
    ) {
        var index = loadIndex()
        let visible = summaries.filter { !$0.isAppData }

        let mergedSummaries: [MessageSummary]
        if pruneMissing {
            mergedSummaries = visible
        } else {
            let incomingKeys = Set(visible.map(Self.stableKey(for:)))
            let retained = index.summaries.filter { !incomingKeys.contains(Self.stableKey(for: $0)) }
            mergedSummaries = visible + retained
        }

        let activeKeys = Set(mergedSummaries.map(Self.stableKey(for:)))

        // Prune body files no longer in Set Aside.
        var keptFiles: [String: String] = [:]
        var removedFilenames: [String] = []
        for (key, filename) in index.bodyFiles {
            if !pruneMissing || activeKeys.contains(key) {
                keptFiles[key] = filename
            } else {
                removedFilenames.append(filename)
            }
        }
        for filename in removedFilenames {
            try? fileManager.removeItem(at: messagesDirectory.appending(path: filename))
        }

        if pruneMissing {
            // Also drop orphaned message files on disk not referenced by `keptFiles`.
            let referenced = Set(keptFiles.values)
            if let onDisk = try? fileManager.contentsOfDirectory(atPath: messagesDirectory.path()) {
                for file in onDisk where !referenced.contains(file) {
                    try? fileManager.removeItem(at: messagesDirectory.appending(path: file))
                }
            }

            // If Set Aside became completely empty, also clear cached remote images.
            if mergedSummaries.isEmpty {
                try? fileManager.removeItem(at: imagesDirectory)
            }
        }

        index.mailboxPath = mailboxPath
        index.updatedAt = now
        index.summaries = mergedSummaries
        index.bodyFiles = keptFiles
        saveIndex(index)
    }

    /// Saves one or more full decrypted messages atomically to disk and registers them in the index.
    public func saveFullMessages(_ messages: [FullMessage], now: Date = Date()) {
        guard !messages.isEmpty else { return }
        ensureDirectories()
        var index = loadIndex()

        for message in messages where !message.summary.isAppData {
            let key = Self.stableKey(for: message.summary)
            let filename = Self.hashedFilename(for: key, ext: "json")
            let fileURL = messagesDirectory.appending(path: filename)
            if let data = try? Self.encoder.encode(message) {
                if writeProtected(data, to: fileURL) {
                    index.bodyFiles[key] = filename
                }
            }
            // Refresh matching summary metadata (e.g. richer preview decoded from full body).
            if let idx = index.summaries.firstIndex(where: { Self.stableKey(for: $0) == key }) {
                index.summaries[idx] = message.summary
            }
        }

        index.updatedAt = now
        saveIndex(index)
    }

    /// Updates the seen flag on cached Set Aside summaries and stored bodies.
    public func updateSeen(_ seen: Bool, for ids: [MessageSummary.ID]) {
        guard !ids.isEmpty else { return }
        let targetSet = Set(ids)
        var index = loadIndex()
        var changed = false

        for idx in index.summaries.indices where targetSet.contains(index.summaries[idx].id) {
            if index.summaries[idx].isSeen != seen {
                index.summaries[idx].isSeen = seen
                changed = true
                let key = Self.stableKey(for: index.summaries[idx])
                if let filename = index.bodyFiles[key] {
                    let url = messagesDirectory.appending(path: filename)
                    if let data = try? Data(contentsOf: url),
                       let existing = try? Self.decoder.decode(FullMessage.self, from: data) {
                        var updatedSummary = existing.summary
                        updatedSummary.isSeen = seen
                        let updated = FullMessage(
                            summary: updatedSummary,
                            html: existing.html,
                            attachments: existing.attachments,
                            references: existing.references,
                            raw: existing.raw
                        )
                        if let encoded = try? Self.encoder.encode(updated) {
                            _ = writeProtected(encoded, to: url)
                        }
                    }
                }
            }
        }

        if changed {
            saveIndex(index)
        }
    }

    // MARK: - Remote images cache for Set Aside messages

    private struct CachedRemoteImageRecord: Codable {
        let mimeType: String
        let data: Data
    }

    public func loadRemoteImage(for url: URL) -> RemoteImage? {
        let filename = Self.hashedFilename(for: url.absoluteString, ext: "json")
        let fileURL = imagesDirectory.appending(path: filename)
        guard let data = try? Data(contentsOf: fileURL),
              let record = try? Self.decoder.decode(CachedRemoteImageRecord.self, from: data)
        else { return nil }
        return RemoteImage(data: record.data, mimeType: record.mimeType)
    }

    public func saveRemoteImage(_ image: RemoteImage, for url: URL) {
        guard image.data.count <= 8 * 1024 * 1024 else { return }
        ensureDirectories()
        let filename = Self.hashedFilename(for: url.absoluteString, ext: "json")
        let fileURL = imagesDirectory.appending(path: filename)
        let record = CachedRemoteImageRecord(mimeType: image.mimeType, data: image.data)
        if let encoded = try? Self.encoder.encode(record) {
            _ = writeProtected(encoded, to: fileURL)
            pruneImageCacheIfNeeded()
        }
    }

    /// Removes the entire offline cache directory (called when signing out / removing an account).
    public func removeAll() {
        cachedIndex = nil
        try? fileManager.removeItem(at: directoryURL)
    }

    // MARK: - File helpers

    private var messagesDirectory: URL {
        directoryURL.appending(path: Self.messagesDirName, directoryHint: .isDirectory)
    }

    private var imagesDirectory: URL {
        directoryURL.appending(path: Self.imagesDirName, directoryHint: .isDirectory)
    }

    private func ensureDirectories() {
        try? fileManager.createDirectory(at: messagesDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
    }

    private func saveIndex(_ index: OfflineSetAsideIndex) {
        cachedIndex = index
        try? fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let url = directoryURL.appending(path: Self.indexFilename)
        if let data = try? Self.encoder.encode(index) {
            _ = writeProtected(data, to: url)
        }
    }

    @discardableResult
    private func writeProtected(_ data: Data, to url: URL) -> Bool {
        do {
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: [.atomic])
            #endif
            return true
        } catch {
            return false
        }
    }

    private func pruneImageCacheIfNeeded() {
        guard let entries = try? fileManager.contentsOfDirectory(
            at: imagesDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return }

        var sized: [(url: URL, bytes: Int, modified: Date)] = []
        var totalBytes = 0
        for url in entries {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let bytes = values?.fileSize ?? 0
            let modified = values?.contentModificationDate ?? .distantPast
            totalBytes += bytes
            sized.append((url, bytes, modified))
        }
        guard totalBytes > Self.maxCachedImageBytes else { return }

        sized.sort { $0.modified < $1.modified }
        for entry in sized {
            guard totalBytes > Self.maxCachedImageBytes else { break }
            try? fileManager.removeItem(at: entry.url)
            totalBytes -= entry.bytes
        }
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
