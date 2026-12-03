import Foundation
import Testing
@testable import HeydayKit

@Suite struct MailDropTargetTests {
    private let directory = MailboxDirectory(mailboxes: [
        Mailbox(path: "INBOX", displayPath: "INBOX", name: "INBOX", role: .inbox, isSelectable: true),
        Mailbox(path: "Sent", displayPath: "Sent", name: "Sent", role: .sent, isSelectable: true),
        Mailbox(path: "Drafts", displayPath: "Drafts", name: "Drafts", role: .drafts, isSelectable: true),
        Mailbox(path: "Archive", displayPath: "Archive", name: "Archive", role: .archive, isSelectable: true),
        Mailbox(path: "Spam", displayPath: "Spam", name: "Spam", role: .spam, isSelectable: true),
        Mailbox(path: "Trash", displayPath: "Trash", name: "Trash", role: .trash, isSelectable: true),
        Mailbox(path: "All Mail", displayPath: "All Mail", name: "All Mail", role: .all, isSelectable: true),
        Mailbox(path: "Starred", displayPath: "Starred", name: "Starred", role: nil, isSelectable: true),
        Mailbox(path: "Labels", displayPath: "Labels", name: "Labels", role: nil, isSelectable: false),
        Mailbox(path: "Labels/라이센스, 구입증빙", displayPath: "Labels/라이센스, 구입증빙", name: "라이센스, 구입증빙", role: nil, isSelectable: true),
        Mailbox(path: "Folders/Work", displayPath: "Folders/Work", name: "Work", role: nil, isSelectable: true),
    ])

    @Test func sidebarListingsMapToExpectedDropActions() {
        #expect(MailDropTarget.action(for: .box(.mebox), directory: directory) == .deliverToBox(.mebox))
        #expect(MailDropTarget.action(for: .box(.feed), directory: directory) == .deliverToBox(.feed))
        #expect(MailDropTarget.action(for: .box(.paperTrail), directory: directory) == .deliverToBox(.paperTrail))
        #expect(MailDropTarget.action(for: .screenedOut, directory: directory) == .screenOut)
        #expect(MailDropTarget.action(for: .appFolder(.replyLater), directory: directory) == .moveToAppFolder(.replyLater))
        #expect(MailDropTarget.action(for: .appFolder(.setAside), directory: directory) == .moveToAppFolder(.setAside))
        #expect(MailDropTarget.action(for: .mailbox(path: "Archive"), directory: directory) == .moveToRole(.archive))
        #expect(MailDropTarget.action(for: .mailbox(path: "Spam"), directory: directory) == .moveToRole(.spam))
        #expect(MailDropTarget.action(for: .mailbox(path: "Trash"), directory: directory) == .moveToRole(.trash))
        #expect(MailDropTarget.action(for: .mailbox(path: "Starred"), directory: directory) == .moveToFolder(path: "Starred"))
        #expect(MailDropTarget.action(for: .mailbox(path: "Labels/라이센스, 구입증빙"), directory: directory) == .moveToFolder(path: "Labels/라이센스, 구입증빙"))
        #expect(MailDropTarget.action(for: .mailbox(path: "Folders/Work"), directory: directory) == .moveToFolder(path: "Folders/Work"))
    }

    @Test func nonDroppableListingsAndNonSelectableContainersAreRejected() {
        #expect(MailDropTarget.action(for: .screener, directory: directory) == nil)
        #expect(MailDropTarget.action(for: .mailbox(path: "Sent"), directory: directory) == nil)
        #expect(MailDropTarget.action(for: .mailbox(path: "Drafts"), directory: directory) == nil)
        #expect(MailDropTarget.action(for: .mailbox(path: "All Mail"), directory: directory) == nil)
        #expect(MailDropTarget.action(for: .mailbox(path: "Labels"), directory: directory) == nil)
        #expect(MailDropTarget.action(for: .mailbox(path: "DoesNotExist"), directory: directory) == nil)
    }

    @Test func conversationDragPayloadRoundTripsAndDeduplicatesSourceMailboxes() throws {
        let m1 = MessageSummary(id: .init(mailbox: "INBOX", uid: 1), messageID: "<1@x>", subject: "One")
        let m2 = MessageSummary(id: .init(mailbox: "INBOX", uid: 2), messageID: "<2@x>", subject: "Two")
        let m3 = MessageSummary(id: .init(mailbox: "Labels/Set Aside", uid: 9), messageID: "<3@x>", subject: "Three")
        let conversations = Conversation.group([m1, m2, m3])
        let accountID = "user@example.com|127.0.0.1:1143"

        let payload = ConversationDragPayload(accountID: accountID, conversations: conversations)
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(ConversationDragPayload.self, from: encoded)

        #expect(decoded == payload)
        #expect(decoded.accountID == accountID)
        #expect(decoded.conversationIDs.count == 3)
        #expect(Set(decoded.sourceMailboxes) == ["INBOX", "Labels/Set Aside"])
        #expect(decoded.sourceMailboxes.count == 2)
    }
}
