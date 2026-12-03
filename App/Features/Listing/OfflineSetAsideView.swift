import HeydayKit
import SwiftUI

/// Read-only Set Aside browser & message reader backed entirely by `OfflineSetAsideStore`.
/// Shown when the app is cold-launched offline so pinned confirmations, boarding passes,
/// tickets, and notes remain readable, searchable, printable, and exportable without network.
struct OfflineSetAsideView: View {
    let account: MailAccount
    let store: OfflineSetAsideStore
    let onReconnect: () -> Void
    let onClose: () -> Void

    @State private var conversations: [Conversation] = []
    @State private var updatedAt: Date?
    @State private var isLoading = true
    @State private var selectedConversationID: Conversation.ID?
    @State private var searchText = ""
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var exportProblem: Workspace.ExportProblem?
    @Environment(\.horizontalSizeClass) private var widthClass

    private var filteredConversations: [Conversation] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return conversations }
        return conversations.filter { conversation in
            conversation.subject.lowercased().contains(query)
                || conversation.latest.preview.lowercased().contains(query)
                || conversation.senders.contains {
                    $0.displayName.lowercased().contains(query) || $0.address.lowercased().contains(query)
                }
                || conversation.messages.contains {
                    $0.subject.lowercased().contains(query) || $0.preview.lowercased().contains(query)
                }
        }
    }

    private var selectedConversation: Conversation? {
        guard let selectedConversationID else { return nil }
        return filteredConversations.first { $0.id == selectedConversationID }
            ?? conversations.first { $0.id == selectedConversationID }
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            listColumn
                .navigationTitle("Set Aside")
                .subtitled(subtitleText)
                #if os(macOS)
                .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 440)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close", action: onClose)
                    }
                    ToolbarItem(placement: Self.reconnectPlacement) {
                        Button("Try Again", systemImage: "arrow.clockwise", action: onReconnect)
                            .help("Try reconnecting to \(account.sender.address)")
                    }
                }
        } detail: {
            if let conversation = selectedConversation {
                OfflineSetAsideThreadView(
                    conversation: conversation,
                    store: store,
                    onExportProblem: { exportProblem = $0 }
                )
                .id(conversation.id)
            } else {
                ContentUnavailableView(
                    conversations.isEmpty ? "No Saved Set Aside Mail" : "Select a Conversation",
                    systemImage: "pin",
                    description: Text(conversations.isEmpty
                        ? "Emails you put in Set Aside while online are saved here automatically."
                        : "Choose a saved Set Aside email to read offline.")
                )
            }
        }
        .task {
            let index = await store.loadIndex()
            let grouped = Conversation.group(index.summaries.filter { !$0.isAppData })
            conversations = grouped
            updatedAt = index.updatedAt > .distantPast ? index.updatedAt : nil
            isLoading = false
            #if os(macOS)
            if selectedConversationID == nil {
                selectedConversationID = grouped.first?.id
            }
            #else
            if widthClass == .regular, selectedConversationID == nil {
                selectedConversationID = grouped.first?.id
            }
            #endif
        }
        .alert(
            exportProblem?.title ?? "Couldn’t Complete Action",
            isPresented: Binding(
                get: { exportProblem != nil },
                set: { if !$0 { exportProblem = nil } }
            ),
            presenting: exportProblem
        ) { _ in
            Button("OK") {}
        } message: { problem in
            Text(problem.message)
        }
    }

    private var subtitleText: String {
        if let updatedAt {
            return "Offline · Saved \(updatedAt.formatted(date: .abbreviated, time: .shortened))"
        }
        return "Offline"
    }

    private static var reconnectPlacement: ToolbarItemPlacement {
        #if os(macOS)
        .primaryAction
        #else
        .topBarTrailing
        #endif
    }

    @ViewBuilder
    private var listColumn: some View {
        VStack(spacing: 0) {
            offlineBanner
            Divider()
            if isLoading {
                ConversationListPlaceholder()
            } else if conversations.isEmpty {
                ContentUnavailableView(
                    "Nothing Saved Offline",
                    systemImage: "pin.slash",
                    description: Text("Emails placed in Set Aside while online are automatically saved for offline reading.")
                )
            } else if filteredConversations.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else {
                List(filteredConversations, selection: $selectedConversationID) { conversation in
                    ConversationRow(
                        conversation: conversation,
                        showsUnreadIndicator: true
                    )
                    .tag(conversation.id)
                }
                #if os(macOS)
                .listStyle(.inset)
                #else
                .listStyle(.plain)
                #endif
            }
        }
        .searchable(text: $searchText, prompt: "Search Saved Set Aside")
    }

    private var offlineBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "wifi.slash")
                .font(.caption.weight(.semibold))
                .foregroundStyle(HeydayTheme.coral)
            VStack(alignment: .leading, spacing: 1) {
                Text("Offline Mode · \(account.sender.address)")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text("Read-only copy saved on this device")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(HeydayTheme.sun.opacity(0.10))
    }
}

/// Read-only thread view for an offline Set Aside conversation, reusing `ThreadFeature`,
/// `MessageCard`, `AttachmentStrip`, `MailPrintDocument`, and `MailFileExporter`.
private struct OfflineSetAsideThreadView: View {
    let conversation: Conversation
    let store: OfflineSetAsideStore
    let onExportProblem: (Workspace.ExportProblem) -> Void

    @State private var threadStore: Store<ThreadFeature>
    @State private var attachmentProblem: String?
    @State private var showsPrintSheet = false
    @Environment(\.horizontalSizeClass) private var widthClass

    init(
        conversation: Conversation,
        store: OfflineSetAsideStore,
        onExportProblem: @escaping (Workspace.ExportProblem) -> Void
    ) {
        self.conversation = conversation
        self.store = store
        self.onExportProblem = onExportProblem
        let service = OfflineSetAsideMailService(store: store)
        let imageLoader = OfflineSetAsideImageLoader(upstream: nil, store: store)
        _threadStore = State(initialValue: Store(
            initialState: ThreadFeature.State(thread: ThreadRef(conversation)),
            feature: ThreadFeature(),
            runEffect: ThreadFeature.effects(service: service, images: imageLoader)
        ))
    }

    private var subject: String {
        conversation.subject.isEmpty ? "(No Subject)" : conversation.subject
    }

    private var loaded: ThreadFeature.Loaded? {
        if case .loaded(let loaded) = threadStore.state.content { loaded } else { nil }
    }

    private var summaries: [MessageSummary] {
        guard let loaded else { return conversation.messages }
        let fetched = Set(loaded.messages.map(\.id))
        return conversation.messages.filter { fetched.contains($0.id) }
    }

    private var expanded: Set<MessageSummary.ID> {
        loaded?.expanded ?? Set(conversation.messages.last.map { [$0.id] } ?? [])
    }

    private var activeMessageID: MessageSummary.ID? {
        guard let loaded else { return summaries.last?.id }
        let open = loaded.messages.map(\.id).filter(loaded.expanded.contains)
        return open.last ?? summaries.last?.id
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(subject)
                        .font(.title2.weight(.semibold))
                        .textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    if conversation.messages.count > 1 {
                        Text("\(conversation.messages.count) messages · Saved offline")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Saved offline")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .padding(.bottom, 2)

                content
            }
            .padding(widthClass == .compact ? 12 : 20)
            .frame(maxWidth: 860, alignment: .leading)
            .frame(maxWidth: .infinity)
            .motion(Motion.layout, value: expanded)
            .motion(Motion.layout, value: loaded != nil)
        }
        .background(Color.windowBackground)
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: Self.actionsPlacement) {
                Menu {
                    if summaries.count > 1 {
                        Button("Print Entire Thread…", systemImage: "doc.on.doc") {
                            printMessages(.entireThread)
                        }
                        Button("Print Single Message…", systemImage: "printer") {
                            showsPrintSheet = true
                        }
                        Divider()
                        Button("Download All Originals (.eml)…", systemImage: "arrow.down.doc.fill") {
                            downloadAllOriginals()
                        }
                    } else {
                        Button("Print…", systemImage: "printer") {
                            if let id = activeMessageID {
                                printMessages(.singleMessage(id))
                            }
                        }
                    }
                    Button("Download Original (.eml)…", systemImage: "arrow.down.doc") {
                        if let id = activeMessageID {
                            downloadOriginal(messageID: id)
                        }
                    }
                } label: {
                    Label("Export & Print", systemImage: "square.and.arrow.up")
                }
                .disabled(loaded == nil)
            }
        }
        .task {
            threadStore.send(.opened)
        }
        .sheet(isPresented: $showsPrintSheet) {
            ThreadPrintSheet(
                subject: subject,
                messages: summaries,
                initialSingleMessageID: activeMessageID
            ) { scope in
                showsPrintSheet = false
                printMessages(scope)
            }
        }
        .alert(
            "Couldn’t Open the Attachment",
            isPresented: Binding(get: { attachmentProblem != nil }, set: { if !$0 { attachmentProblem = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(attachmentProblem ?? "")
        }
    }

    private static var actionsPlacement: ToolbarItemPlacement {
        #if os(macOS)
        .automatic
        #else
        .topBarTrailing
        #endif
    }

    @ViewBuilder
    private var content: some View {
        if case .unavailable(let error) = threadStore.state.content {
            ContentUnavailableView {
                Label("Not Downloaded Yet", systemImage: "icloud.slash")
            } description: {
                Text(error.userMessage)
            }
        } else {
            ForEach(summaries) { summary in
                card(for: summary)
                    .transition(.opacity)
            }
        }
    }

    private func card(for summary: MessageSummary) -> some View {
        let id = summary.id
        return MessageCard(
            summary: summary,
            message: loaded?.messages.first { $0.id == id },
            content: loaded?.bodies[id],
            images: loaded?.images(in: id) ?? [:],
            translation: nil,
            translationReplacesOriginal: false,
            isShownAsSent: loaded?.shownAsSent.contains(id) ?? false,
            isExpanded: expanded.contains(id),
            canFold: loaded != nil && summaries.count > 1,
            actions: MessageCard.Actions(
                toggle: { threadStore.send(.messageToggled(id)) },
                showImage: { threadStore.send(.imageRequested(ImageRef(message: id, index: $0))) },
                showAllImages: { threadStore.send(.allImagesRequested(id)) },
                loadAsSent: { threadStore.send(.asSentRequested(id)) },
                protect: { threadStore.send(.protectionRequested(id)) },
                translate: nil,
                showOriginal: nil,
                chooseLanguage: nil,
                paragraphs: nil,
                reply: nil,
                forward: nil,
                printMessage: { printMessages(.singleMessage(id)) },
                printThread: summaries.count > 1 ? { printMessages(.entireThread) } : nil,
                downloadOriginal: { downloadOriginal(messageID: id) },
                problem: { attachmentProblem = $0 }
            )
        )
    }

    private func printMessages(_ scope: MailExport.PrintScope) {
        guard let loaded else { return }
        let targets: [FullMessage] = switch scope {
        case .entireThread: loaded.messages
        case .singleMessage(let id): loaded.messages.filter { $0.id == id }
        }
        guard !targets.isEmpty else {
            onExportProblem(.init(title: "Couldn’t Print", message: "The message isn’t available to print."))
            return
        }
        let imageLoader = OfflineSetAsideImageLoader(upstream: nil, store: store)
        Task {
            let prepared = await MailPrintController.prepareMessages(targets, from: loaded, imageLoader: imageLoader)
            let document = MailPrintDocument.render(subject: conversation.subject, messages: prepared)
            MailPrintController.shared.printDocument(document) { message in
                onExportProblem(.init(title: "Couldn’t Print", message: message))
            }
        }
    }

    private func downloadOriginal(messageID: MessageSummary.ID) {
        guard let message = loaded?.messages.first(where: { $0.id == messageID }) else { return }
        let item = MailFileExporter.ExportItem(
            filename: MailExport.emlFilename(for: message.summary),
            data: message.raw
        )
        MailFileExporter.saveOriginal(item) { message in
            onExportProblem(.init(title: "Couldn’t Save Original Email", message: message))
        }
    }

    private func downloadAllOriginals() {
        guard let messages = loaded?.messages, !messages.isEmpty else { return }
        let items = messages.enumerated().map { index, message in
            MailFileExporter.ExportItem(
                filename: MailExport.numberedEmlFilename(index: index, total: messages.count, for: message.summary),
                data: message.raw
            )
        }
        MailFileExporter.saveMultipleOriginals(items) { message in
            onExportProblem(.init(title: "Couldn’t Save Original Emails", message: message))
        }
    }
}
