import HeydayKit
import SwiftUI

/// What the menu bar can act on: the mail window in front and what is selected in it.
struct MailWindow {
    let services: AppServices
    let workspace: Workspace
    let selection: [Conversation]
    let compose: ComposeAction
    let focusSearch: () -> Void
}

/// The translation of the conversation open in the window in front.
struct ConversationTranslation {
    /// Whether any open message shows its translation.
    let isShown: Bool
    /// Translates the open messages, or shows them as written again.
    let toggle: () -> Void
}

/// Printing and original `.eml` export for the conversation open in the window in front.
struct ConversationExport {
    let messageCount: Int
    /// Prints directly for a single message, or opens the thread-vs-single print sheet.
    let printDefault: () -> Void
    /// Prints the entire thread immediately.
    let printThread: () -> Void
    /// Saves the active message as a raw `.eml` file.
    let downloadOriginal: () -> Void
    /// Saves every message in a multi-message thread as numbered `.eml` files.
    let downloadAllOriginals: (() -> Void)?
}

extension FocusedValues {
    @Entry var mailWindow: MailWindow?
    @Entry var conversationTranslation: ConversationTranslation?
    @Entry var conversationExport: ConversationExport?
}

/// The app's own menus, with Mail's shortcuts where Mail has one.
struct MailCommands: Commands {
    @FocusedValue(\.mailWindow) private var window
    @FocusedValue(\.conversationTranslation) private var translation
    @FocusedValue(\.conversationExport) private var conversationExport

    /// The lists reachable with ⌘1 to ⌘6.
    private static let numberedListings: [Listing] = [
        .box(.mebox), .box(.feed), .box(.paperTrail), .screener, .appFolder(.replyLater), .appFolder(.setAside),
    ]

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Message") { window?.compose(.newMessage) }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(window == nil)
            Button("Get New Mail") {
                guard let workspace = window?.workspace else { return }
                Task { await workspace.refresh(workspace.navigation.state.listing) }
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(window == nil)

            Divider()

            Button("Add Account…") {
                window?.services.beginAddingAccount()
            }
            .disabled(window == nil)
        }

        CommandGroup(replacing: .printItem) {
            let single = window?.selection.count == 1 ? window?.selection.first : nil

            Button("Print…") {
                if let conversationExport {
                    conversationExport.printDefault()
                } else if let window, let single {
                    let scope: MailExport.PrintScope = single.messages.count > 1
                        ? .entireThread
                        : .singleMessage(single.latest.id)
                    window.workspace.printConversation(single, scope: scope)
                }
            }
            .keyboardShortcut("p", modifiers: .command)
            .disabled(conversationExport == nil && single == nil)

            if let conversationExport, conversationExport.messageCount > 1 {
                Button("Print Entire Thread (\(conversationExport.messageCount) messages)…") {
                    conversationExport.printThread()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }
        }

        CommandGroup(after: .textEditing) {
            Button("Search Mail") { window?.focusSearch() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(window == nil)
        }

        CommandMenu("Go") {
            ForEach(Array(Self.numberedListings.enumerated()), id: \.element) { index, listing in
                // These six are the app's own lists; none takes its name from a server folder.
                Button(ListingPresentation(listing, directory: MailboxDirectory(mailboxes: [])).title) {
                    window?.workspace.navigation.send(.listingChosen(listing))
                }
                .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
            }
            .disabled(window == nil)

            if let services = window?.services, services.slots.count > 1 {
                Divider()
                ForEach(Array(services.slots.prefix(9).enumerated()), id: \.element.id) { index, slot in
                    Button(slot.account.sender.address) {
                        services.selectAccount(slot.id)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option])
                }
                Button("Next Account") {
                    services.selectNextAccount()
                }
                .keyboardShortcut("]", modifiers: [.command, .option])
            }
        }

        CommandMenu("Message") {
            let selection = window?.selection ?? []
            let single = selection.count == 1 ? selection.first : nil

            Button("Reply") {
                if let single { window?.compose(.reply(to: single.latest.id)) }
            }
            .keyboardShortcut("r", modifiers: .command)
            .disabled(single == nil)

            Button("Forward") {
                if let single { window?.compose(.forward(single.latest.id)) }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(single == nil)

            Divider()

            Button(selection.allSatisfy(\.isSeen) ? "Mark as Unseen" : "Mark as Seen") {
                window?.workspace.setSeen(!selection.allSatisfy(\.isSeen), selection)
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(selection.isEmpty)

            Button(translation?.isShown == true ? "Show Original" : "Translate") { translation?.toggle() }
                .keyboardShortcut("t", modifiers: [.command, .shift])
                .disabled(translation == nil)

            Divider()

            Button("Download Original (.eml)…") {
                if let conversationExport {
                    conversationExport.downloadOriginal()
                } else if let window, let single {
                    window.workspace.downloadOriginal(messageID: single.latest.id, in: single)
                }
            }
            .disabled(conversationExport == nil && single == nil)

            if let conversationExport, let downloadAll = conversationExport.downloadAllOriginals {
                Button("Download All Original Messages (.eml)…", action: downloadAll)
            }

            Divider()

            Button("Reply Later") { window?.workspace.move(selection, to: .appFolder(.replyLater)) }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(window?.workspace.canMove(selection, to: .appFolder(.replyLater)) != true)
            Button("Set Aside") { window?.workspace.move(selection, to: .appFolder(.setAside)) }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(window?.workspace.canMove(selection, to: .appFolder(.setAside)) != true)
            Button("Bubble Up Now") {
                if let single { window?.workspace.scheduleBubbleUp(single, dueAt: .now) }
            }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(single == nil)
            if let window, let single, window.workspace.bubbleUp(for: single) != nil {
                Button("Dismiss Bubble Up") {
                    window.workspace.dismissBubbleUp(for: single)
                }
            }
            Button("Archive") { window?.workspace.move(selection, to: .role(.archive)) }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .disabled(window?.workspace.canMove(selection, to: .role(.archive)) != true)
            Button("Move to Trash") { window?.workspace.move(selection, to: .role(.trash)) }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(window?.workspace.canMove(selection, to: .role(.trash)) != true)

            Divider()

            Menu("Deliver Sender to") {
                if let window, let sender = single?.latest.from {
                    DeliveryChoices(sender: sender, workspace: window.workspace)
                }
            }
            .disabled(single?.latest.from == nil)

            if let window, let single {
                Divider()
                NotificationChoices(conversation: single, workspace: window.workspace)
            }
        }
    }
}
