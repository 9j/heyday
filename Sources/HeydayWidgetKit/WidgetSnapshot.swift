import Foundation
import Security
#if os(macOS)
import Darwin
#endif

/// Single source of truth for Heyday's App Group identifier, shared Keychain access group
/// suffix, and URL scheme shared between the main app and its WidgetKit extensions.
public enum HeydayWidgetConstants {
    public static let appGroupID = "group.app.heyday.Heyday"
    public static let sharedKeychainGroupSuffix = "app.heyday.widget"
    public static let appIdentifierPrefixInfoKey = "HeydayAppIdentifierPrefix"
    public static let keychainService = "app.heyday.widget.snapshot"
    public static let keychainAccount = "mebox"
    public static let urlScheme = "heyday"
    public static let snapshotFilename = "widget-snapshot.json"
    public static let visibleWidgetKind = "app.heyday.widget.recent-mail"
    public static let privateWidgetKind = "app.heyday.widget.private-mail"
    public static let maxStoredItems = 12
}

/// One incoming conversation summarized for display inside a content-visible widget.
public struct WidgetMailItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var accountID: String
    public var accountEmail: String
    public var conversationID: String
    public var senderName: String
    public var senderAddress: String
    public var subject: String
    public var preview: String
    public var date: Date?
    public var isSeen: Bool
    public var hasAttachments: Bool
    public var messageCount: Int

    public init(
        accountID: String,
        accountEmail: String,
        conversationID: String,
        senderName: String,
        senderAddress: String,
        subject: String,
        preview: String,
        date: Date?,
        isSeen: Bool,
        hasAttachments: Bool = false,
        messageCount: Int = 1
    ) {
        self.id = "\(accountID)|\(conversationID)"
        self.accountID = accountID
        self.accountEmail = accountEmail
        self.conversationID = conversationID
        self.senderName = senderName
        self.senderAddress = senderAddress
        self.subject = subject
        self.preview = preview
        self.date = date
        self.isSeen = isSeen
        self.hasAttachments = hasAttachments
        self.messageCount = messageCount
    }

    /// Sender's display label, falling back to their address when no display name exists.
    public var displaySender: String {
        let trimmed = senderName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let addr = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return addr.isEmpty ? "Unknown Sender" : addr
    }

    /// Two-letter uppercase initials matching `AvatarView` in the main app.
    public var senderInitials: String {
        let words = displaySender.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        return letters.isEmpty ? "?" : letters
    }

    /// Deterministic color bucket index matching `AvatarView` in the main app.
    public var avatarColorIndex: Int {
        let key = senderAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return 0 }
        let sum = key.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return sum % 8
    }

    /// Subject text safe for single-line widget display.
    public var displaySubject: String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "(No Subject)" : trimmed
    }

    /// Deep link opening this exact conversation inside Heyday.
    public var deepLinkURL: URL {
        WidgetDeepLink.conversation(accountID: accountID, conversationID: conversationID).url
    }
}

/// Complete mailbox snapshot written by Heyday and rendered by both the content-visible
/// and content-hidden (privacy) widgets.
public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public var updatedAt: Date
    public var hasConnectedAccount: Bool
    public var accountCount: Int
    public var unreadMeboxCount: Int
    public var screenerCount: Int
    public var replyLaterCount: Int
    public var setAsideCount: Int
    public var items: [WidgetMailItem]

    public init(
        updatedAt: Date = Date(),
        hasConnectedAccount: Bool = false,
        accountCount: Int = 0,
        unreadMeboxCount: Int = 0,
        screenerCount: Int = 0,
        replyLaterCount: Int = 0,
        setAsideCount: Int = 0,
        items: [WidgetMailItem] = []
    ) {
        self.updatedAt = updatedAt
        self.hasConnectedAccount = hasConnectedAccount
        self.accountCount = accountCount
        self.unreadMeboxCount = unreadMeboxCount
        self.screenerCount = screenerCount
        self.replyLaterCount = replyLaterCount
        self.setAsideCount = setAsideCount
        self.items = items
    }

    public static let empty = WidgetSnapshot(
        updatedAt: .distantPast,
        hasConnectedAccount: false
    )

    /// Unread items first, followed by recently read Mebox items.
    public var unreadItems: [WidgetMailItem] {
        items.filter { !$0.isSeen }
    }

    /// Anonymized arrival timestamps for the privacy widget — strictly strips sender,
    /// subject, and preview so no sensitive email content is ever exposed.
    public var privateArrivalDates: [(id: String, date: Date?, isSeen: Bool)] {
        items.map { (id: $0.id, date: $0.date, isSeen: $0.isSeen) }
    }

    /// Realistic sample snapshot used by WidgetKit gallery previews and placeholders.
    public static func sample(referenceDate now: Date = Date()) -> WidgetSnapshot {
        WidgetSnapshot(
            updatedAt: now,
            hasConnectedAccount: true,
            accountCount: 1,
            unreadMeboxCount: 3,
            screenerCount: 2,
            replyLaterCount: 1,
            setAsideCount: 2,
            items: [
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c1",
                    senderName: "Mina Park",
                    senderAddress: "mina@studio.kr",
                    subject: "Design review notes for tomorrow",
                    preview: "Shared the updated typography scale and icon crops for the next build.",
                    date: now.addingTimeInterval(-3 * 60),
                    isSeen: false,
                    hasAttachments: true,
                    messageCount: 2
                ),
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c2",
                    senderName: "Alex Chen",
                    senderAddress: "alex@example.com",
                    subject: "Lunch near Euljiro this Thursday?",
                    preview: "Are you free around 12:30? Found a great noodle spot nearby.",
                    date: now.addingTimeInterval(-28 * 60),
                    isSeen: false,
                    hasAttachments: false,
                    messageCount: 1
                ),
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c3",
                    senderName: "Apple Developer",
                    senderAddress: "developer@apple.com",
                    subject: "Your TestFlight build is ready to test",
                    preview: "Heyday 0.2.2 (5) has finished processing and is available for testing.",
                    date: now.addingTimeInterval(-95 * 60),
                    isSeen: false,
                    hasAttachments: false,
                    messageCount: 1
                ),
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c4",
                    senderName: "Jisoo Kim",
                    senderAddress: "jisoo@team.io",
                    subject: "Flight confirmation — Tokyo trip",
                    preview: "Attached the boarding details and hotel reservation PDF.",
                    date: now.addingTimeInterval(-4 * 3600),
                    isSeen: true,
                    hasAttachments: true,
                    messageCount: 3
                ),
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c5",
                    senderName: "Proton Team",
                    senderAddress: "notify@proton.me",
                    subject: "Security checkup complete",
                    preview: "Your end-to-end encryption keys are backed up and active.",
                    date: now.addingTimeInterval(-7 * 3600),
                    isSeen: true,
                    hasAttachments: false,
                    messageCount: 1
                ),
                WidgetMailItem(
                    accountID: "sample",
                    accountEmail: "you@proton.me",
                    conversationID: "c6",
                    senderName: "Dan Rivera",
                    senderAddress: "dan@acme.dev",
                    subject: "Re: API rollout timeline",
                    preview: "Sounds good — let’s lock the schema by Friday afternoon.",
                    date: now.addingTimeInterval(-19 * 3600),
                    isSeen: true,
                    hasAttachments: false,
                    messageCount: 4
                ),
            ]
        )
    }
}

/// Deep links emitted by Heyday widgets and handled by the main app via `.onOpenURL`.
public enum WidgetDeepLink: Equatable, Hashable, Sendable {
    case mebox
    case screener
    case replyLater
    case setAside
    case conversation(accountID: String, conversationID: String)

    public var url: URL {
        var components = URLComponents()
        components.scheme = HeydayWidgetConstants.urlScheme
        switch self {
        case .mebox:
            components.host = "mebox"
        case .screener:
            components.host = "screener"
        case .replyLater:
            components.host = "reply-later"
        case .setAside:
            components.host = "set-aside"
        case .conversation(let accountID, let conversationID):
            components.host = "conversation"
            components.queryItems = [
                URLQueryItem(name: "account", value: accountID),
                URLQueryItem(name: "id", value: conversationID),
            ]
        }
        return components.url!
    }

    public init?(url: URL) {
        guard url.scheme?.lowercased() == HeydayWidgetConstants.urlScheme,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased()
        else { return nil }

        switch host {
        case "mebox":
            self = .mebox
        case "screener":
            self = .screener
        case "reply-later":
            self = .replyLater
        case "set-aside":
            self = .setAside
        case "conversation":
            let items = components.queryItems ?? []
            guard let accountID = items.first(where: { $0.name == "account" })?.value,
                  !accountID.isEmpty,
                  let conversationID = items.first(where: { $0.name == "id" })?.value,
                  !conversationID.isEmpty
            else { return nil }
            self = .conversation(accountID: accountID, conversationID: conversationID)
        default:
            return nil
        }
    }
}

/// Persists and reads `WidgetSnapshot` between Heyday and its WidgetKit extensions.
///
/// - On iOS, stores the compact (~2 KB) JSON snapshot encrypted at rest in the shared
///   Keychain Access Group (`$(AppIdentifierPrefix)app.heyday.widget`, accessible after
///   first unlock so Lock Screen & Home Screen widgets stay live), with automatic fallback
///   to the App Group container if configured.
/// - On macOS (and unit tests using `init(fileURL:)`), stores atomically in the shared
///   App Group container file (`widget-snapshot.json`).
public struct WidgetSnapshotStore: Sendable {
    private enum Backend: Sendable {
        case file(URL)
        case shared(appGroupID: String, keychainAccessGroup: String?)
    }

    private let backend: Backend

    public init(
        appGroupID: String = HeydayWidgetConstants.appGroupID,
        keychainAccessGroup: String? = WidgetSnapshotStore.defaultSharedKeychainAccessGroup()
    ) {
        self.backend = .shared(appGroupID: appGroupID, keychainAccessGroup: keychainAccessGroup)
    }

    public init(fileURL: URL) {
        self.backend = .file(fileURL)
    }

    public func load() -> WidgetSnapshot {
        switch backend {
        case .file(let url):
            return Self.readFile(at: url) ?? .empty
        case .shared(let appGroupID, let keychainAccessGroup):
            #if os(iOS)
            if let group = keychainAccessGroup, let data = Self.readKeychain(accessGroup: group),
               let decoded = Self.decode(data) {
                return decoded
            }
            if let url = Self.appGroupFileURL(appGroupID: appGroupID),
               let decoded = Self.readFile(at: url) {
                return decoded
            }
            return .empty
            #else
            if let url = Self.macSnapshotFileURL(appGroupID: appGroupID),
               let decoded = Self.readFile(at: url) {
                return decoded
            }
            return .empty
            #endif
        }
    }

    @discardableResult
    public func save(_ snapshot: WidgetSnapshot) -> Bool {
        guard let data = Self.encode(snapshot) else { return false }
        switch backend {
        case .file(let url):
            return Self.writeFile(data, to: url)
        case .shared(let appGroupID, let keychainAccessGroup):
            var savedAny = false
            #if os(iOS)
            if let group = keychainAccessGroup, Self.writeKeychain(data, accessGroup: group) {
                savedAny = true
            }
            if let url = Self.appGroupFileURL(appGroupID: appGroupID), Self.writeFile(data, to: url) {
                savedAny = true
            }
            return savedAny
            #else
            if let url = Self.macSnapshotFileURL(appGroupID: appGroupID), Self.writeFile(data, to: url) {
                savedAny = true
            }
            return savedAny
            #endif
        }
    }

    public func clear() {
        switch backend {
        case .file(let url):
            try? FileManager.default.removeItem(at: url)
        case .shared(let appGroupID, let keychainAccessGroup):
            #if os(iOS)
            if let url = Self.appGroupFileURL(appGroupID: appGroupID) {
                try? FileManager.default.removeItem(at: url)
            }
            if let group = keychainAccessGroup {
                Self.deleteKeychain(accessGroup: group)
            }
            #else
            if let url = Self.macSnapshotFileURL(appGroupID: appGroupID) {
                try? FileManager.default.removeItem(at: url)
            }
            #endif
        }
    }

    /// Resolves `$(AppIdentifierPrefix)app.heyday.widget` from `Info.plist` when built
    /// with a signing team (empty/nil on unsigned builds).
    public static func defaultSharedKeychainAccessGroup(bundle: Bundle = .main) -> String? {
        guard let rawPrefix = bundle.object(forInfoDictionaryKey: HeydayWidgetConstants.appIdentifierPrefixInfoKey) as? String else {
            return nil
        }
        let prefix = rawPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty, !prefix.contains("$(") else { return nil }
        return "\(prefix)\(HeydayWidgetConstants.sharedKeychainGroupSuffix)"
    }

    // MARK: - Encoding & File I/O

    private static func encode(_ snapshot: WidgetSnapshot) -> Data? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try? encoder.encode(snapshot)
    }

    private static func decode(_ data: Data) -> WidgetSnapshot? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(WidgetSnapshot.self, from: data)
    }

    private static func appGroupFileURL(appGroupID: String) -> URL? {
        FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: appGroupID)?
            .appending(path: HeydayWidgetConstants.snapshotFilename)
    }

    #if os(macOS)
    /// Resolves the shared snapshot file on macOS so both the unsandboxed ad-hoc app
    /// and the sandboxed WidgetKit extension point to `~/Library/Application Support/Heyday/widget-snapshot.json`.
    private static func macSnapshotFileURL(appGroupID: String) -> URL? {
        if let pw = getpwuid(getuid()), let homeCStr = pw.pointee.pw_dir {
            let realHome = URL(fileURLWithPath: String(cString: homeCStr), isDirectory: true)
            return realHome
                .appending(path: "Library/Application Support/Heyday", directoryHint: .isDirectory)
                .appending(path: HeydayWidgetConstants.snapshotFilename)
        }
        return appGroupFileURL(appGroupID: appGroupID)
            ?? URL.applicationSupportDirectory
                .appending(path: "Heyday", directoryHint: .isDirectory)
                .appending(path: HeydayWidgetConstants.snapshotFilename)
    }
    #endif

    private static func readFile(at url: URL) -> WidgetSnapshot? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decode(data)
    }

    private static func writeFile(_ data: Data, to url: URL) -> Bool {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Shared Keychain I/O (iOS App <-> Widget Extension)

    #if os(iOS)
    private static func keychainQuery(accessGroup: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: HeydayWidgetConstants.keychainService,
            kSecAttrAccount as String: HeydayWidgetConstants.keychainAccount,
            kSecAttrAccessGroup as String: accessGroup,
        ]
    }

    private static func readKeychain(accessGroup: String) -> Data? {
        var query = keychainQuery(accessGroup: accessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }

    private static func writeKeychain(_ data: Data, accessGroup: String) -> Bool {
        let query = keychainQuery(accessGroup: accessGroup)
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        if updateStatus == errSecItemNotFound {
            var addQuery = query
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
        }
        return false
    }

    private static func deleteKeychain(accessGroup: String) {
        SecItemDelete(keychainQuery(accessGroup: accessGroup) as CFDictionary)
    }
    #endif
}
