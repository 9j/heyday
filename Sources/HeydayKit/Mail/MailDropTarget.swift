import Foundation

/// Identifies one or more conversations being dragged within an account.
public struct ConversationDragPayload: Codable, Hashable, Sendable {
    public let accountID: MailAccount.ID
    public let conversationIDs: [Conversation.ID]
    /// Mailboxes where the dragged conversations' messages live, so the drop target
    /// can resolve them whether they came from Inbox, Set Aside, a folder, or Search.
    public let sourceMailboxes: [String]

    public init(accountID: MailAccount.ID, conversations: [Conversation]) {
        self.accountID = accountID
        self.conversationIDs = conversations.map(\.id)
        var seen = Set<String>()
        var mailboxes: [String] = []
        for conversation in conversations {
            for id in conversation.messageIDs where seen.insert(id.mailbox).inserted {
                mailboxes.append(id.mailbox)
            }
        }
        self.sourceMailboxes = mailboxes
    }
}

/// What dropping dragged conversations onto a sidebar `Listing` should perform.
public enum MailDropAction: Equatable, Sendable {
    /// Route each sender to `Destination` and move any non-inbox messages back to Inbox.
    case deliverToBox(Destination)
    /// Screen out each dragged sender.
    case screenOut
    /// Move conversations to a Heyday app folder (`Reply Later` or `Set Aside`).
    case moveToAppFolder(MailboxDirectory.AppFolder)
    /// Move conversations to a standard server role mailbox (`Archive`, `Spam`, `Trash`).
    case moveToRole(Mailbox.Role)
    /// Move conversations to a user folder or label (`Labels/...`, `Folders/...`, `Starred`).
    case moveToFolder(path: String)
}

/// Pure rules deciding which sidebar rows accept dropped mail and what action they take.
public enum MailDropTarget {
    public static func action(for listing: Listing, directory: MailboxDirectory) -> MailDropAction? {
        switch listing {
        case .box(let destination):
            return .deliverToBox(destination)
        case .screener:
            return nil
        case .screenedOut:
            return .screenOut
        case .appFolder(let folder):
            return .moveToAppFolder(folder)
        case .mailbox(let path):
            guard let mailbox = directory.mailboxes.first(where: { $0.path == path }),
                  mailbox.isSelectable
            else { return nil }
            switch mailbox.role {
            case .sent, .drafts, .all:
                return nil
            case .inbox:
                return .deliverToBox(.mebox)
            case .archive:
                return .moveToRole(.archive)
            case .spam:
                return .moveToRole(.spam)
            case .trash:
                return .moveToRole(.trash)
            case nil:
                return .moveToFolder(path: mailbox.path)
            }
        }
    }
}
