import HeydayKit
import SwiftUI

/// Everything that can be done to the given conversations, as menu items. Used for
/// the right-click menu in a list and for the toolbar's More menu.
struct ConversationMenu: View {
    let workspace: Workspace
    let conversations: [Conversation]
    /// When available (e.g. from an open thread or Feed card), avoids re-fetching from IMAP
    /// and preserves any images the reader already revealed.
    var loadedThread: ThreadFeature.Loaded? = nil

    @Environment(\.compose) private var compose

    private var single: Conversation? { conversations.count == 1 ? conversations.first : nil }

    var body: some View {
        if let single {
            Button("Reply", systemImage: "arrowshape.turn.up.left") { compose(.reply(to: single.latest.id)) }
            Button("Forward", systemImage: "arrowshape.turn.up.right") { compose(.forward(single.latest.id)) }
            Divider()
        }

        let allSeen = conversations.allSatisfy(\.isSeen)
        Button(allSeen ? "Mark as Unseen" : "Mark as Seen", systemImage: allSeen ? "envelope.badge" : "envelope.open") {
            workspace.setSeen(!allSeen, conversations)
        }

        let canMoveToMebox = workspace.canDeliver(conversations, toBox: .mebox)
        let canMoveToFeed = workspace.canDeliver(conversations, toBox: .feed)
        let canMoveToPaperTrail = workspace.canDeliver(conversations, toBox: .paperTrail)
        if canMoveToMebox || canMoveToFeed || canMoveToPaperTrail {
            Divider()
            if canMoveToMebox {
                Button("Move to Mebox", systemImage: "tray.full") {
                    workspace.deliver(conversations, toBox: .mebox)
                }
            }
            if canMoveToFeed {
                Button("Move to The Feed", systemImage: "newspaper") {
                    workspace.deliver(conversations, toBox: .feed)
                }
            }
            if canMoveToPaperTrail {
                Button("Move to Paper Trail", systemImage: "scroll") {
                    workspace.deliver(conversations, toBox: .paperTrail)
                }
            }
        }

        Divider()

        Button("Reply Later", systemImage: "clock") { workspace.move(conversations, to: .appFolder(.replyLater)) }
            .disabled(!workspace.canMove(conversations, to: .appFolder(.replyLater)))
        Button("Set Aside", systemImage: "pin") { workspace.move(conversations, to: .appFolder(.setAside)) }
            .disabled(!workspace.canMove(conversations, to: .appFolder(.setAside)))
        if let single {
            Menu("Bubble Up", systemImage: "bubbles.and.sparkles") {
                let now = Date()
                Button("Now") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .now, now: now, calendar: .current))
                }
                Button("Later today (\(BubbleUpSchedule.shortLabel(for: BubbleUpSchedule.date(for: .laterToday, now: now, calendar: .current), now: now, calendar: .current, locale: .current)))") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .laterToday, now: now, calendar: .current))
                }
                Button("Tomorrow (\(BubbleUpSchedule.shortLabel(for: BubbleUpSchedule.date(for: .tomorrow, now: now, calendar: .current), now: now, calendar: .current, locale: .current)))") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .tomorrow, now: now, calendar: .current))
                }
                Button("This weekend (\(BubbleUpSchedule.shortLabel(for: BubbleUpSchedule.date(for: .thisWeekend, now: now, calendar: .current), now: now, calendar: .current, locale: .current)))") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .thisWeekend, now: now, calendar: .current))
                }
                Button("Next week (\(BubbleUpSchedule.shortLabel(for: BubbleUpSchedule.date(for: .nextWeek, now: now, calendar: .current), now: now, calendar: .current, locale: .current)))") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .nextWeek, now: now, calendar: .current))
                }
                Button("Surprise me") {
                    workspace.scheduleBubbleUp(single, dueAt: BubbleUpSchedule.date(for: .surpriseMe, now: now, calendar: .current))
                }
                if workspace.bubbleUp(for: single) != nil {
                    Divider()
                    Button("Dismiss Bubble Up", role: .destructive) {
                        workspace.dismissBubbleUp(for: single)
                    }
                }
            }
        }
        Menu("Move to Folder", systemImage: "folder") {
            Button("Inbox", systemImage: "tray") { workspace.move(conversations, to: .inbox) }
                .disabled(!workspace.canMove(conversations, to: .inbox))
            if workspace.path(for: .role(.archive)) != nil {
                Button("Archive", systemImage: "archivebox") { workspace.move(conversations, to: .role(.archive)) }
                    .disabled(!workspace.canMove(conversations, to: .role(.archive)))
            }
            if !workspace.userFolders.isEmpty {
                Divider()
                ForEach(workspace.userFolders) { folder in
                    // The full path: a folder and a label can share a name.
                    Button(folder.displayPath, systemImage: "folder") { workspace.move(conversations, to: .folder(path: folder.path)) }
                }
            }
        }

        if let single {
            Divider()
            if single.messages.count > 1 {
                Menu("Print", systemImage: "printer") {
                    Button("Entire Thread (\(single.messages.count) messages)…", systemImage: "doc.on.doc") {
                        printConversation(single, scope: .entireThread)
                    }
                    Button("Latest Message…", systemImage: "doc.text") {
                        printConversation(single, scope: .singleMessage(single.latest.id))
                    }
                    if single.messages.count <= 15 {
                        Divider()
                        ForEach(Array(single.messages.enumerated()), id: \.element.id) { index, summary in
                            Button(messageMenuLabel(index: index, summary: summary)) {
                                printConversation(single, scope: .singleMessage(summary.id))
                            }
                        }
                    }
                }
                Menu("Download Original (.eml)", systemImage: "arrow.down.doc") {
                    Button("Latest Message…") {
                        workspace.downloadOriginal(messageID: single.latest.id, in: single, loaded: loadedThread)
                    }
                    Button("All \(single.messages.count) Messages…") {
                        workspace.downloadAllOriginals(for: single, loaded: loadedThread)
                    }
                    if single.messages.count <= 15 {
                        Divider()
                        ForEach(Array(single.messages.enumerated()), id: \.element.id) { index, summary in
                            Button(messageMenuLabel(index: index, summary: summary)) {
                                workspace.downloadOriginal(messageID: summary.id, in: single, loaded: loadedThread)
                            }
                        }
                    }
                }
            } else {
                Button("Print…", systemImage: "printer") {
                    printConversation(single, scope: .singleMessage(single.latest.id))
                }
                Button("Download Original (.eml)…", systemImage: "arrow.down.doc") {
                    workspace.downloadOriginal(messageID: single.latest.id, in: single, loaded: loadedThread)
                }
            }
        }

        if let single {
            Divider()
            NotificationChoices(conversation: single, workspace: workspace)
        }

        Divider()

        if workspace.canScreenOut(conversations) {
            let label = single?.latest.from.map { "Screen Out \($0.displayName)" } ?? "Screen Out"
            Button(label, systemImage: "hand.thumbsdown") {
                workspace.screenOut(conversations)
            }
        }
        if workspace.canMove(conversations, to: .role(.spam)) {
            Button("Mark as Spam", systemImage: "xmark.bin") { workspace.move(conversations, to: .role(.spam)) }
        }
        if workspace.canMove(conversations, to: .role(.trash)) {
            Button("Move to Trash", systemImage: "trash", role: .destructive) { workspace.move(conversations, to: .role(.trash)) }
        }
    }

    private func printConversation(_ conversation: Conversation, scope: MailExport.PrintScope) {
        if let loadedThread {
            workspace.printLoadedThread(loadedThread, subject: conversation.subject, scope: scope)
        } else {
            workspace.printConversation(conversation, scope: scope)
        }
    }

    private func messageMenuLabel(index: Int, summary: MessageSummary) -> String {
        let sender = summary.from?.displayName ?? "Unknown Sender"
        if let date = summary.date {
            let formatted = ThreadTimestamp.text(for: date, now: .now, calendar: .current, locale: .current)
            return "\(index + 1). \(sender) — \(formatted)"
        }
        return "\(index + 1). \(sender)"
    }
}

/// The Screener's four answers about one sender. They apply to everything the
/// sender has sent, old mail included.
struct DeliveryChoices: View {
    let sender: EmailAddress
    let workspace: Workspace

    var body: some View {
        Button("Mebox", systemImage: "tray.full") { workspace.decide(.approved(.mebox), for: sender) }
        Button("The Feed", systemImage: "newspaper") { workspace.decide(.approved(.feed), for: sender) }
        Button("Paper Trail", systemImage: "scroll") { workspace.decide(.approved(.paperTrail), for: sender) }
        Divider()
        Button("Screen Out", systemImage: "hand.thumbsdown") { workspace.decide(.screenedOut, for: sender) }
    }
}

/// Whether to be told about one conversation, and about everything its sender
/// writes. Mail is quiet unless one of these is on.
struct NotificationChoices: View {
    let conversation: Conversation
    let workspace: Workspace

    var body: some View {
        Toggle("Notify Me About This Conversation", isOn: Binding(
            get: { workspace.notifies(about: conversation) },
            set: { workspace.setNotifying($0, about: conversation) }
        ))
        if let sender = conversation.latest.from {
            Toggle("Notify Me When \(sender.displayName) Writes", isOn: Binding(
                get: { workspace.notifies(about: sender) },
                set: { workspace.setNotifying($0, about: sender) }
            ))
        }
    }
}
