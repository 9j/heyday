import Foundation

/// Persisted Proton Mail direct session credentials, stored as JSON in the keychain.
/// Mirrors `OAuth2Tokens` so the existing `PasswordStore` keychain abstraction handles both.
public struct ProtonSession: Codable, Equatable, Hashable, Sendable {
    public var uid: String
    public var accessToken: String
    public var refreshToken: String
    /// Base64-encoded salted key passphrase used to unlock Proton OpenPGP keys on resume.
    public var saltedKeyPass: String
    public var primaryAddress: String
    public var displayName: String

    public init(
        uid: String,
        accessToken: String,
        refreshToken: String,
        saltedKeyPass: String,
        primaryAddress: String,
        displayName: String = ""
    ) {
        self.uid = uid
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.saltedKeyPass = saltedKeyPass
        self.primaryAddress = primaryAddress
        self.displayName = displayName
    }

    public func encodedSecret() throws(StorageError) -> String {
        do {
            let data = try JSONEncoder().encode(self)
            return String(decoding: data, as: UTF8.self)
        } catch {
            throw StorageError("Could not encode Proton session (\(error.localizedDescription)).")
        }
    }

    public static func decoded(from secret: String) throws(StorageError) -> ProtonSession {
        do {
            return try JSONDecoder().decode(ProtonSession.self, from: Data(secret.utf8))
        } catch {
            throw StorageError("Could not read saved Proton session (\(error.localizedDescription)).")
        }
    }
}

/// Proton's human-verification challenge returned when signing in from an unfamiliar client or IP.
/// Heyday presents `verificationURL` in a visible in-app web sheet for the user to complete directly.
public struct ProtonHumanVerification: Equatable, Hashable, Sendable {
    public let methods: [String]
    public let token: String

    public init(methods: [String], token: String) {
        self.methods = methods
        self.token = token
    }

    /// Official Proton verification URL for the user to complete in-app.
    public var verificationURL: URL {
        var components = URLComponents(string: "https://verify.proton.me/")!
        let joinedMethods = methods.isEmpty ? "captcha" : methods.joined(separator: ",")
        components.queryItems = [
            URLQueryItem(name: "methods", value: joinedMethods),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "embed", value: "true"),
        ]
        return components.url!
    }
}

/// Pure parser for messages broadcast by `verify.proton.me` (`broadcast.ts`).
/// Strictly matches `HUMAN_VERIFICATION_SUCCESS` and `CLOSE` so internal iframe
/// events (such as `pm_captcha` or `pm_height`) are never mistaken for final tokens.
public enum ProtonVerificationMessage: Equatable, Sendable {
    case success(token: String, method: String)
    case closed

    public static func parse(jsonString: String) -> ProtonVerificationMessage? {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return parse(dictionary: object)
    }

    public static func parse(dictionary: [String: Any]) -> ProtonVerificationMessage? {
        guard let type = dictionary["type"] as? String else { return nil }
        switch type {
        case "HUMAN_VERIFICATION_SUCCESS":
            guard let payload = dictionary["payload"] as? [String: Any],
                  let token = payload["token"] as? String,
                  !token.isEmpty,
                  let method = payload["type"] as? String,
                  !method.isEmpty
            else { return nil }
            return .success(token: token, method: method)
        case "CLOSE":
            return .closed
        default:
            return nil
        }
    }
}

/// Result of one step in the Proton direct sign-in flow.
public enum ProtonAuthStep: Equatable, Sendable {
    case twoFactorRequired(handle: UInt64)
    case mailboxPasswordRequired(handle: UInt64)
    case ready(handle: UInt64, session: ProtonSession)
}

/// Interactive challenge presented during Proton direct sign-in.
public enum ProtonAuthChallenge: Equatable, Sendable {
    case twoFactor(handle: UInt64)
    case mailboxPassword(handle: UInt64)
    case humanVerification(ProtonHumanVerification)

    public var pendingHandle: UInt64? {
        switch self {
        case .twoFactor(let handle), .mailboxPassword(let handle): handle
        case .humanVerification: nil
        }
    }
}

/// Typed errors surfaced by the embedded `ProtonNative` Go bridge.
public struct ProtonBridgeError: Error, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case auth
        case humanVerification(ProtonHumanVerification)
        case network
        case api
        case missing
        case cancelled
        case invalidInput
    }

    public let kind: Kind
    public let detail: String
    public let code: Int?

    public init(_ kind: Kind, _ detail: String = "", code: Int? = nil) {
        self.kind = kind
        self.detail = detail
        self.code = code
    }

    public var userMessage: String {
        switch kind {
        case .auth:
            detail.isEmpty ? "Proton Mail didn’t accept those credentials." : detail
        case .humanVerification:
            "Proton Mail requires human verification before signing in."
        case .network:
            detail.isEmpty ? "Couldn’t reach Proton Mail." : "Couldn’t reach Proton Mail (\(detail))."
        case .api:
            detail.isEmpty ? "Proton Mail refused that request." : detail
        case .missing:
            detail.isEmpty ? "That message is no longer on Proton Mail." : detail
        case .cancelled:
            "Sign-in was cancelled."
        case .invalidInput:
            detail.isEmpty ? "Invalid Proton request." : detail
        }
    }

    public var asMailError: MailError {
        switch kind {
        case .auth: MailError(.loginRefused, detail)
        case .humanVerification: MailError(.loginRefused, "Proton Mail requires human verification.")
        case .network: MailError(.unreachable, detail)
        case .api: MailError(.refused, detail)
        case .missing: MailError(.missing, detail)
        case .cancelled: MailError(.unreachable, "Cancelled.")
        case .invalidInput: MailError(.garbled, detail)
        }
    }
}

// MARK: - Wire DTOs shared between `ProtonNativeBridge` and `ProtonMailService`

public struct ProtonAuthTokens: Codable, Equatable, Sendable {
    public let uid: String
    public let accessToken: String
    public let refreshToken: String

    public init(uid: String, accessToken: String, refreshToken: String) {
        self.uid = uid
        self.accessToken = accessToken
        self.refreshToken = refreshToken
    }
}

public struct ProtonLabel: Codable, Equatable, Hashable, Sendable {
    public static let typeLabel = 1
    public static let typeFolder = 3

    public let id: String
    public let parentId: String
    public let name: String
    public let path: [String]
    public let type: Int

    public init(id: String, parentId: String = "", name: String, path: [String], type: Int) {
        self.id = id
        self.parentId = parentId
        self.name = name
        self.path = path
        self.type = type
    }

    public var isFolder: Bool { type == Self.typeFolder }
    public var isLabel: Bool { type == Self.typeLabel }
}

public struct ProtonEmailAddress: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let address: String

    public init(name: String = "", address: String) {
        self.name = name
        self.address = address
    }

    public var asEmailAddress: EmailAddress {
        EmailAddress(name: name, address: address)
    }
}

public struct ProtonMessageMeta: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let conversationId: String
    public let addressId: String
    public let labelIds: [String]
    public let externalId: String
    public let subject: String
    public let sender: ProtonEmailAddress?
    public let toList: [ProtonEmailAddress]
    public let ccList: [ProtonEmailAddress]
    public let time: Int64
    public let size: Int
    public let unread: Bool
    public let numAttachments: Int

    public init(
        id: String,
        conversationId: String = "",
        addressId: String = "",
        labelIds: [String] = [],
        externalId: String = "",
        subject: String = "",
        sender: ProtonEmailAddress? = nil,
        toList: [ProtonEmailAddress] = [],
        ccList: [ProtonEmailAddress] = [],
        time: Int64 = 0,
        size: Int = 0,
        unread: Bool = false,
        numAttachments: Int = 0
    ) {
        self.id = id
        self.conversationId = conversationId
        self.addressId = addressId
        self.labelIds = labelIds
        self.externalId = externalId
        self.subject = subject
        self.sender = sender
        self.toList = toList
        self.ccList = ccList
        self.time = time
        self.size = size
        self.unread = unread
        self.numAttachments = numAttachments
    }
}

public struct ProtonMessageList: Codable, Equatable, Sendable {
    public let messages: [ProtonMessageMeta]
    public let total: Int

    public init(messages: [ProtonMessageMeta], total: Int) {
        self.messages = messages
        self.total = total
    }
}

public struct ProtonFetchedMessage: Equatable, Sendable {
    public let id: String
    public let time: Int64
    public let unread: Bool
    public let rfc822: Data
    public let externalId: String

    public init(id: String, time: Int64, unread: Bool, rfc822: Data, externalId: String) {
        self.id = id
        self.time = time
        self.unread = unread
        self.rfc822 = rfc822
        self.externalId = externalId
    }
}

public struct ProtonPollResult: Codable, Equatable, Sendable {
    public let eventId: String
    public let hasChanges: Bool
    public let changedLabelIds: [String]?
    public let refreshAll: Bool?

    public init(eventId: String, hasChanges: Bool, changedLabelIds: [String]? = nil, refreshAll: Bool? = nil) {
        self.eventId = eventId
        self.hasChanges = hasChanges
        self.changedLabelIds = changedLabelIds
        self.refreshAll = refreshAll
    }
}

// MARK: - Pure Proton <-> Heyday Directory Mapping

/// Maps Proton's system label IDs and user Folders/Labels to the exact mailbox
/// paths used by Proton Mail Bridge (`Folders/<path>`, `Labels/<name>`), so
/// cross-device Heyday sync (`Folders/Heyday`) and app folders (`Folders/Set Aside`,
/// `Folders/Reply Later`) stay 100% compatible between macOS Bridge and iOS/macOS Direct.
public enum ProtonDirectoryMapper {
    public enum SystemLabel {
        public static let inbox = "0"
        public static let trash = "3"
        public static let spam = "4"
        public static let allMail = "5"
        public static let archive = "6"
        public static let sent = "7"
        public static let drafts = "8"
        public static let starred = "10"
    }

    public struct Mapping: Equatable, Sendable {
        public let directory: MailboxDirectory
        public let pathToLabelID: [String: String]
        public let labelIDToKind: [String: LabelKind]
    }

    public enum LabelKind: Equatable, Sendable {
        case exclusiveLocation // Inbox, Trash, Spam, Archive, Sent, Drafts, Folders/*
        case tag               // Starred, Labels/*
        case allMail           // All Mail ("5")
    }

    public static func build(from labels: [ProtonLabel]) -> Mapping {
        var mailboxes: [Mailbox] = [
            Mailbox(path: "INBOX", name: "INBOX", role: .inbox),
            Mailbox(path: "Sent", name: "Sent", role: .sent),
            Mailbox(path: "Drafts", name: "Drafts", role: .drafts),
            Mailbox(path: "Archive", name: "Archive", role: .archive),
            Mailbox(path: "Spam", name: "Spam", role: .spam),
            Mailbox(path: "Trash", name: "Trash", role: .trash),
            Mailbox(path: "All Mail", name: "All Mail", role: .all),
            Mailbox(path: "Starred", name: "Starred", role: nil),
            Mailbox(path: "Folders", name: "Folders", role: nil, isSelectable: false),
            Mailbox(path: "Labels", name: "Labels", role: nil, isSelectable: false),
        ]

        var pathToID: [String: String] = [
            "INBOX": SystemLabel.inbox,
            "Sent": SystemLabel.sent,
            "Drafts": SystemLabel.drafts,
            "Archive": SystemLabel.archive,
            "Spam": SystemLabel.spam,
            "Trash": SystemLabel.trash,
            "All Mail": SystemLabel.allMail,
            "Starred": SystemLabel.starred,
        ]

        var idToKind: [String: LabelKind] = [
            SystemLabel.inbox: .exclusiveLocation,
            SystemLabel.sent: .exclusiveLocation,
            SystemLabel.drafts: .exclusiveLocation,
            SystemLabel.archive: .exclusiveLocation,
            SystemLabel.spam: .exclusiveLocation,
            SystemLabel.trash: .exclusiveLocation,
            SystemLabel.allMail: .allMail,
            SystemLabel.starred: .tag,
        ]

        let sorted = labels.sorted { lhs, rhs in
            if lhs.type != rhs.type { return lhs.type > rhs.type }
            return lhs.path.joined(separator: "/").localizedCaseInsensitiveCompare(rhs.path.joined(separator: "/")) == .orderedAscending
        }

        for label in sorted {
            let components = label.path.filter { !$0.isEmpty }
            let joined = components.isEmpty ? label.name : components.joined(separator: "/")
            let leaf = components.last ?? label.name
            guard !joined.isEmpty else { continue }

            if label.isFolder {
                let fullPath = "Folders/\(joined)"
                mailboxes.append(Mailbox(path: fullPath, displayPath: fullPath, name: leaf, role: nil))
                pathToID[fullPath] = label.id
                idToKind[label.id] = .exclusiveLocation
            } else if label.isLabel {
                let fullPath = "Labels/\(joined)"
                mailboxes.append(Mailbox(path: fullPath, displayPath: fullPath, name: leaf, role: nil))
                pathToID[fullPath] = label.id
                idToKind[label.id] = .tag
            }
        }

        return Mapping(
            directory: MailboxDirectory(mailboxes: mailboxes, delimiter: "/"),
            pathToLabelID: pathToID,
            labelIDToKind: idToKind
        )
    }

    /// Parses a Heyday mailbox path such as `"Folders/Set Aside"` or `"Labels/Receipts"`
    /// into its container type (`isFolder`) and path segments.
    public static func parseCreationPath(_ rawPath: String) -> (isFolder: Bool, segments: [String]) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Labels/") {
            let segments = trimmed.dropFirst("Labels/".count)
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty }
            return (isFolder: false, segments: segments)
        }
        let withoutPrefix = trimmed.hasPrefix("Folders/")
            ? String(trimmed.dropFirst("Folders/".count))
            : trimmed
        let segments = withoutPrefix
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty }
        return (isFolder: true, segments: segments)
    }

    /// Normalizes a Proton `ExternalID` into standard RFC 5322 `<message-id>` form.
    public static func normalizedMessageID(_ externalID: String) -> String? {
        let trimmed = externalID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("<") && trimmed.hasSuffix(">") {
            return trimmed
        }
        return "<\(trimmed)>"
    }

    /// Strips enclosing `< >` for Proton's `ExternalID` API filter.
    public static func rawExternalID(_ messageID: String) -> String {
        var s = messageID.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<") { s.removeFirst() }
        if s.hasSuffix(">") { s.removeLast() }
        return s
    }
}

// MARK: - Deterministic, time-ordered UInt32 UID table for Proton string message IDs

/// Maps Proton's opaque string message IDs bidirectionally to Heyday's `UInt32` UIDs
/// within a session, seeded by Unix timestamp so newer messages have higher UIDs.
public struct ProtonUIDTable: Sendable {
    private var idToUID: [String: UInt32] = [:]
    private var uidToID: [UInt32: String] = [:]

    public init() {}

    public mutating func uid(for protonID: String, timestamp: Int64) -> UInt32 {
        if let existing = idToUID[protonID] {
            return existing
        }
        var candidate = UInt32(clamping: max(1, timestamp))
        if candidate == 0 { candidate = 1 }
        while let occupant = uidToID[candidate], occupant != protonID {
            candidate &+= 1
            if candidate == 0 { candidate = 1 }
        }
        idToUID[protonID] = candidate
        uidToID[candidate] = protonID
        return candidate
    }

    public func protonID(for uid: UInt32) -> String? {
        uidToID[uid]
    }

    public func existingUID(for protonID: String) -> UInt32? {
        idToUID[protonID]
    }
}
