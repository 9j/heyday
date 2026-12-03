import CoreTransferable
import HeydayKit
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    /// Dynamic private type used only for in-app Heyday conversation drag-and-drop so
    /// unrelated Finder files or text drops never highlight sidebar mailboxes.
    static let heydayConversationDrag = UTType(
        tag: "heyday-conversations",
        tagClass: .filenameExtension,
        conformingTo: .data
    ) ?? .data
}

extension ConversationDragPayload: @retroactive Transferable {
    public static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .heydayConversationDrag)
    }
}

/// Compact floating preview shown under the pointer while dragging one or more conversations.
struct ConversationDragPreview: View {
    let conversations: [Conversation]

    var body: some View {
        if let first = conversations.first {
            let sender = first.latest.from?.displayName ?? "Unknown Sender"
            let subject = first.subject.isEmpty ? "(No Subject)" : first.subject
            HStack(spacing: 10) {
                AvatarView(address: first.latest.from, size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(sender)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(subject)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: 220, alignment: .leading)

                if conversations.count > 1 {
                    Text("\(conversations.count)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(HeydayTheme.rose, in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.textBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(HeydayTheme.rose.opacity(0.35), lineWidth: 1))
            .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
        }
    }
}

extension Workspace {
    /// The conversations dragged when starting a drag on `conversation`: if that row is
    /// part of a multi-row selection, all selected conversations travel together (as in Apple Mail).
    func dragConversations(startingFrom conversation: Conversation) -> [Conversation] {
        if navigation.state.batchSelection.contains(conversation.id) {
            let selected = batchSelectedConversations
            if !selected.isEmpty { return selected }
        }
        if navigation.state.selection.contains(conversation.id) {
            let selected = selectedConversations
            if !selected.isEmpty { return selected }
        }
        return [conversation]
    }

    func dragPayload(for conversations: [Conversation]) -> ConversationDragPayload {
        ConversationDragPayload(accountID: account.id, conversations: conversations)
    }

    /// Resolves dragged payloads back into live `Conversation` values for this account.
    func resolveDraggedConversations(from payloads: [ConversationDragPayload]) -> [Conversation] {
        let matching = payloads.filter { $0.accountID == account.id }
        guard !matching.isEmpty else { return [] }

        var wantedIDs: [Conversation.ID] = []
        var wantedSet = Set<Conversation.ID>()
        var sourceMailboxes = Set<String>()
        for payload in matching {
            for id in payload.conversationIDs where wantedSet.insert(id).inserted {
                wantedIDs.append(id)
            }
            sourceMailboxes.formUnion(payload.sourceMailboxes)
        }
        guard !wantedIDs.isEmpty else { return [] }

        var lookup: [Conversation.ID: Conversation] = [:]
        func index(_ list: [Conversation]) {
            for conversation in list where wantedSet.contains(conversation.id) && lookup[conversation.id] == nil {
                lookup[conversation.id] = conversation
            }
        }

        index(visibleConversations)
        if lookup.count < wantedIDs.count { index(setAsideConversations) }
        if lookup.count < wantedIDs.count {
            for path in sourceMailboxes {
                index(conversations(for: .mailbox(path: path)))
            }
        }
        if lookup.count < wantedIDs.count {
            index(waitingSenders.flatMap(\.conversations))
        }
        if lookup.count < wantedIDs.count {
            index(conversations(for: .box(.mebox)))
            index(conversations(for: .box(.feed)))
            index(conversations(for: .box(.paperTrail)))
            index(conversations(for: .screenedOut))
        }

        return wantedIDs.compactMap { lookup[$0] }
    }

    /// Executes dropping `payloads` onto a sidebar `Listing`. Returns true if any move or
    /// Screener decision was performed.
    @discardableResult
    func performDrop(_ payloads: [ConversationDragPayload], onto listing: Listing) -> Bool {
        let conversations = resolveDraggedConversations(from: payloads)
        guard !conversations.isEmpty,
              let action = MailDropTarget.action(for: listing, directory: directory)
        else { return false }

        switch action {
        case .moveToAppFolder(let folder):
            guard canMove(conversations, to: .appFolder(folder)) else { return false }
            move(conversations, to: .appFolder(folder))
            return true

        case .moveToRole(let role):
            guard canMove(conversations, to: .role(role)) else { return false }
            move(conversations, to: .role(role))
            return true

        case .moveToFolder(let path):
            guard canMove(conversations, to: .folder(path: path)) else { return false }
            move(conversations, to: .folder(path: path))
            return true

        case .deliverToBox(let destination):
            return deliverDropped(conversations, toBox: destination)

        case .screenOut:
            let senders = uniqueSenders(in: conversations).filter { sender in
                rules.state.rules?.decision(for: sender) != .screenedOut
            }
            guard !senders.isEmpty else { return false }
            for sender in senders {
                decide(.screenedOut, for: sender)
            }
            return true
        }
    }

    private func deliverDropped(_ conversations: [Conversation], toBox destination: Destination) -> Bool {
        var didChange = false

        // 1. Return any Set Aside or non-Inbox conversations back to Inbox.
        var nonInboxToMove: [Conversation] = []
        for conversation in conversations {
            if isInAppFolder(.setAside, conversation) {
                putBackFromSetAside(conversation)
                didChange = true
            } else if canMove([conversation], to: .inbox) {
                nonInboxToMove.append(conversation)
            }
        }
        if !nonInboxToMove.isEmpty {
            move(nonInboxToMove, to: .inbox)
            didChange = true
        }

        // 2. Route every dragged sender whose placement isn't already this box.
        let sendersNeedingRule = uniqueSenders(in: conversations).filter { sender in
            if rules.state.rules?.decision(for: sender) == .approved(destination) {
                return false
            }
            // If delivering to Mebox and every message from this sender was already placed in Mebox
            // (e.g. pre-screening old mail already in Inbox), avoid an unnecessary decision rule.
            if destination == .mebox, let activeRules = rules.state.rules {
                let alreadyAllInMebox = conversations.allSatisfy { conv in
                    conv.latest.from?.key != sender.key
                        || activeRules.placement(for: conv.latest) == .box(.mebox)
                }
                if alreadyAllInMebox { return false }
            }
            return true
        }
        for sender in sendersNeedingRule {
            decide(.approved(destination), for: sender)
            didChange = true
        }

        return didChange
    }

    private func uniqueSenders(in conversations: [Conversation]) -> [EmailAddress] {
        var seen = Set<String>()
        var senders: [EmailAddress] = []
        for conversation in conversations {
            if let sender = conversation.latest.from, seen.insert(sender.key).inserted {
                senders.append(sender)
            }
        }
        return senders
    }
}
