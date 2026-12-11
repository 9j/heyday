import HeydayKit
#if !os(macOS)
import PhotosUI
#endif
import SwiftUI
import UniformTypeIdentifiers

/// One draft, for a new email, a reply or a forward: a window on a Mac, a sheet on
/// iPhone and iPad. Closing it discards the draft.
struct ComposeWindow: View {
    let request: ComposeRequest
    let services: AppServices

    @State private var selectedAccountID: MailAccount.ID?

    private var resolvedWorkspace: Workspace? {
        let targetID = selectedAccountID ?? request.accountID ?? services.activeAccountID
        return targetID.flatMap(services.workspace(for:)) ?? services.activeWorkspace
    }

    var body: some View {
        if let workspace = resolvedWorkspace {
            ComposeView(
                intent: request.intent,
                workspace: workspace,
                availableAccounts: request.intent == .newMessage ? services.connectedWorkspaces.map(\.account) : [],
                onSelectAccount: { selectedAccountID = $0 }
            )
        } else {
            ContentUnavailableView("No Account Connected", systemImage: "envelope.badge")
        }
    }
}

private struct ComposeView: View {
    let intent: ComposeIntent
    let workspace: Workspace
    let availableAccounts: [MailAccount]
    let onSelectAccount: (MailAccount.ID) -> Void

    @State private var store: Store<ComposeFeature>?
    @State private var isImportingFiles = false
    @State private var isLoadingAttachments = false
    #if !os(macOS)
    @State private var isConfirmingDiscard = false
    @State private var isPickingPhotos = false
    @State private var selectedPhotos: [PhotosPickerItem] = []
    #endif
    /// How many times sending was refused, for the device to answer each one.
    @State private var problemCount = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Group {
            switch store?.state.phase {
            case nil, .preparing:
                WaitingIndicator()
            case .preparationFailed(let error):
                ContentUnavailableView {
                    Label("Can’t Load the Original Message", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error.userMessage)
                } actions: {
                    Button("Try Again") { store?.send(.opened) }
                }
            case .editing, .sending, .sent:
                if let store {
                    ComposeForm(
                        store: store,
                        activeAccountID: workspace.account.id,
                        availableAccounts: availableAccounts,
                        isLoadingAttachments: isLoadingAttachments,
                        onSelectAccount: onSelectAccount,
                        onPickFiles: { isImportingFiles = true },
                        onDropFileURLs: attachFileURLs
                    )
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 360, maxHeight: .infinity)
        #endif
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .automatic) {
                attachToolbarItem
            }
            ToolbarItem(placement: .primaryAction) {
                // The button stays where it is while the email goes, so nothing
                // in the bar jumps; its arrow gives way to the wait.
                Button {
                    store?.send(.sendRequested)
                } label: {
                    ZStack {
                        Label("Send", systemImage: Self.sendSymbol)
                            .opacity(isSending ? 0 : 1)
                        if isSending {
                            ProgressView()
                                .controlSize(.small)
                                .transition(.opacity)
                        }
                    }
                }
                .sendButtonStyled()
                .keyboardShortcut(.return, modifiers: .command)
                .help("Send (⌘↩)")
                .disabled(!canSend || isLoadingAttachments)
                .motion(Motion.response, value: isSending)
            }
        }
        .fileImporter(
            isPresented: $isImportingFiles,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                attachFileURLs(urls)
            case .failure(let error):
                store?.send(.attachmentFailed("Couldn’t open the file picker: \(error.localizedDescription)"))
            }
        }
        #if !os(macOS)
        .photosPicker(
            isPresented: $isPickingPhotos,
            selection: $selectedPhotos,
            matching: .any(of: [.images, .videos])
        )
        .onChange(of: selectedPhotos) { _, items in
            guard !items.isEmpty else { return }
            selectedPhotos = []
            attachPhotoItems(items)
        }
        #endif
        .sensoryFeedback(.success, trigger: store?.state.phase == .sent)
        .sensoryFeedback(.error, trigger: problemCount)
        .task(id: workspace.account.id) {
            let preserved = store?.state.draft ?? .init()
            let next = workspace.makeComposer(intent, draft: intent == .newMessage ? preserved : .init())
            store = next
            next.send(.opened)
        }
        .onChange(of: store?.state.phase) { _, phase in
            if phase == .sent { dismiss() }
            if case .editing(_?) = phase { problemCount += 1 }
        }
        // Closing is how a draft is discarded, so ask first when there is writing to lose.
        #if os(macOS)
        .dismissalConfirmationDialog("Discard this draft?", shouldPresent: hasUnsentWriting) {
            Button("Discard Draft", role: .destructive) { dismiss() }
            Button("Keep Writing", role: .cancel) {}
        }
        #else
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    if hasUnsentWriting { isConfirmingDiscard = true } else { dismiss() }
                }
            }
        }
        .confirmationDialog("Discard this draft?", isPresented: $isConfirmingDiscard, titleVisibility: .visible) {
            Button("Discard Draft", role: .destructive) { dismiss() }
            Button("Keep Writing", role: .cancel) {}
        }
        // Swiping the sheet away would discard without asking.
        .interactiveDismissDisabled(hasUnsentWriting)
        #endif
    }

    @ViewBuilder
    private var attachToolbarItem: some View {
        #if os(macOS)
        Button {
            isImportingFiles = true
        } label: {
            if isLoadingAttachments {
                ProgressView()
                    .controlSize(.small)
            } else {
                Label("Attach Files", systemImage: "paperclip")
            }
        }
        .keyboardShortcut("a", modifiers: [.command, .shift])
        .help("Attach Files (⇧⌘A)")
        .disabled(!canSend || isLoadingAttachments)
        #else
        Menu {
            Button("Choose Files…", systemImage: "folder") {
                isImportingFiles = true
            }
            Button("Choose Photos…", systemImage: "photo.on.rectangle") {
                isPickingPhotos = true
            }
        } label: {
            if isLoadingAttachments {
                ProgressView()
                    .controlSize(.small)
            } else {
                Label("Attach", systemImage: "paperclip")
            }
        }
        .disabled(!canSend || isLoadingAttachments)
        #endif
    }

    private func attachFileURLs(_ urls: [URL]) {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty, let store else { return }
        let existingBytes = store.state.draft.totalAttachmentBytes
        isLoadingAttachments = true
        Task {
            let outcome = await ComposeAttachmentLoader.loadFiles(from: fileURLs, existingBytes: existingBytes)
            isLoadingAttachments = false
            switch outcome {
            case .success(let attachments):
                store.send(.attachmentsAdded(attachments))
            case .failure(let message):
                store.send(.attachmentFailed(message))
            }
        }
    }

    #if !os(macOS)
    private func attachPhotoItems(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, let store else { return }
        let existingCount = store.state.draft.attachments.count
        let existingBytes = store.state.draft.totalAttachmentBytes
        isLoadingAttachments = true
        Task {
            let outcome = await ComposeAttachmentLoader.loadPhotos(
                from: items,
                startingIndex: existingCount + 1,
                existingBytes: existingBytes
            )
            isLoadingAttachments = false
            switch outcome {
            case .success(let attachments):
                store.send(.attachmentsAdded(attachments))
            case .failure(let message):
                store.send(.attachmentFailed(message))
            }
        }
    }
    #endif

    private var canSend: Bool {
        if case .editing = store?.state.phase { true } else { false }
    }

    private var isSending: Bool {
        store?.state.phase == .sending
    }

    /// An arrow going up on iPhone and iPad, as their own Mail has it; a paper
    /// plane in a Mac's toolbar.
    private static var sendSymbol: String {
        #if os(macOS)
        "paperplane.fill"
        #else
        "arrow.up"
        #endif
    }

    private var hasUnsentWriting: Bool {
        guard let state = store?.state, state.phase != .sent else { return false }
        return !state.draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !state.draft.attachments.isEmpty
    }

    private var title: String {
        if let subject = store?.state.draft.subject, !subject.isEmpty { return subject }
        return switch intent {
        case .newMessage: "New Message"
        case .reply: "Reply"
        case .forward: "Forward"
        }
    }
}

/// The address rows, attachments, message body, and under it the original a reply or forward carries.
private struct ComposeForm: View {
    let store: Store<ComposeFeature>
    let activeAccountID: MailAccount.ID
    let availableAccounts: [MailAccount]
    let isLoadingAttachments: Bool
    let onSelectAccount: (MailAccount.ID) -> Void
    let onPickFiles: () -> Void
    let onDropFileURLs: ([URL]) -> Void

    @State private var showsCarbonCopies = false
    @State private var isDropTargeted = false
    @FocusState private var focus: ComposeFeature.Field?

    private var state: ComposeFeature.State { store.state }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                row("To:") {
                    field(.to, text: state.draft.to)
                    if !showsCopyRows {
                        Button("Cc/Bcc") {
                            showsCarbonCopies = true
                            focus = .cc
                        }
                        .linkStyled()
                    }
                }
                if showsCopyRows {
                    Group {
                        row("Cc:") { field(.cc, text: state.draft.cc) }
                        row("Bcc:") { field(.bcc, text: state.draft.bcc) }
                    }
                    .transition(.opacity)
                }
                row("Subject:") { field(.subject, text: state.draft.subject) }
                row("From:") {
                    if availableAccounts.count > 1 {
                        Picker("", selection: Binding(
                            get: { activeAccountID },
                            set: { onSelectAccount($0) }
                        )) {
                            ForEach(availableAccounts) { account in
                                Text(account.sender.formatted).tag(account.id)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text(state.sender.formatted)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, 16)

            if case .editing(let problem?) = state.phase {
                VStack(spacing: 0) {
                    Label(problem.userMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    Divider()
                }
                .transition(.opacity)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if !state.draft.attachments.isEmpty {
                        attachmentsSection
                    }
                    bodyEditor
                    if let quoted = state.draft.quotedHTML, !quoted.isEmpty {
                        // The original travels with a reply or forward; show what will be sent.
                        MessageBodyView(html: quoted)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .allowsHitTesting(false)
                    }
                }
                .padding(16)
            }
            #if !os(macOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(HeydayTheme.rose, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(HeydayTheme.rose.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        Label("Drop Files to Attach", systemImage: "paperclip")
                            .font(.headline)
                            .foregroundStyle(HeydayTheme.rose)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .floatingSurface(in: Capsule())
                    }
                    .padding(10)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let fileURLs = urls.filter(\.isFileURL)
            guard !fileURLs.isEmpty else { return false }
            onDropFileURLs(fileURLs)
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .motion(Motion.layout, value: showsCopyRows)
        .motion(Motion.layout, value: state.phase)
        .motion(Motion.layout, value: state.draft.attachments.map(\.id))
        .motion(Motion.response, value: isDropTargeted)
        .background(Color.textBackground)
        .disabled(state.phase == .sending)
        .task {
            // Wait a beat: the click or keystroke that opened the window is still
            // settling focus, and would otherwise take it straight back.
            try? await Task.sleep(for: .milliseconds(50))
            focus = state.draft.to.isEmpty ? .to : .body
        }
    }

    private var attachmentsSection: some View {
        let count = state.draft.attachments.count
        let totalSize = ByteCountFormatter.string(
            fromByteCount: Int64(state.draft.totalAttachmentBytes),
            countStyle: .file
        )
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(
                    count == 1 ? "1 Attachment · \(totalSize)" : "\(count) Attachments · \(totalSize)",
                    systemImage: "paperclip"
                )
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                Spacer()
                Button("Add…", action: onPickFiles)
                    .font(.caption.weight(.medium))
                    .linkStyled()
                    .disabled(isLoadingAttachments)
            }
            AttachmentStrip(
                attachments: state.draft.attachments,
                onRemove: { store.send(.attachmentRemoved($0.id)) },
                onProblem: { store.send(.attachmentFailed($0)) }
            )
            Divider()
                .padding(.top, 4)
        }
    }

    private var showsCopyRows: Bool {
        showsCarbonCopies || !state.draft.cc.isEmpty || !state.draft.bcc.isEmpty
    }

    /// Wide enough for "Subject:" in the platform's body text, which is larger on a phone.
    private static var labelWidth: CGFloat {
        #if os(macOS)
        56
        #else
        72
        #endif
    }

    private func row(_ label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(label)
                    .foregroundStyle(.secondary)
                    .frame(width: Self.labelWidth, alignment: .trailing)
                content()
            }
            .padding(.vertical, 9)
            Divider()
        }
    }

    private func field(_ field: ComposeFeature.Field, text: String) -> some View {
        TextField("", text: Binding(get: { text }, set: { store.send(.edited(field, $0)) }))
            .textFieldStyle(.plain)
            .focused($focus, equals: field)
            // Return goes on to the next thing to fill in.
            .submitLabel(.next)
            .onSubmit { focus = nextField(after: field) }
            #if !os(macOS)
            // An address is not a sentence.
            .textInputAutocapitalization(field == .subject ? .sentences : .never)
            .autocorrectionDisabled(field != .subject)
            .keyboardType(field == .subject ? .default : .emailAddress)
            #endif
    }

    /// Where Return takes the cursor from an address or subject field.
    private func nextField(after field: ComposeFeature.Field) -> ComposeFeature.Field {
        switch field {
        case .to: showsCopyRows ? .cc : .subject
        case .cc: .bcc
        case .bcc: .subject
        case .subject, .body: .body
        }
    }

    private var bodyEditor: some View {
        TextEditor(text: Binding(get: { state.draft.body }, set: { store.send(.edited(.body, $0)) }))
            .font(.body)
            .scrollContentBackground(.hidden)
            .scrollDisabled(true)
            .focused($focus, equals: .body)
            .frame(minHeight: state.draft.quotedHTML == nil ? 280 : 120)
            // TextEditor insets its text by 5pt; pull it back in line with the rows above.
            .padding(.leading, -5)
    }
}

/// Loads local files or photos off the main actor with security-scoped access and size checks.
private enum ComposeAttachmentLoader {
    enum LoadOutcome: Sendable {
        case success([Attachment])
        case failure(String)
    }

    static func loadFiles(from urls: [URL], existingBytes: Int) async -> LoadOutcome {
        await Task.detached(priority: .userInitiated) {
            var loaded: [Attachment] = []
            var runningTotal = existingBytes
            let limit = OutgoingMail.maxTotalAttachmentBytes
            let limitText = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)

            for (offset, url) in urls.enumerated() {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }

                let filename = url.lastPathComponent.isEmpty ? "Attachment" : url.lastPathComponent
                do {
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
                    if values.isDirectory == true {
                        return .failure("“\(filename)” is a folder. Compress it first to attach.")
                    }
                    if let fileSize = values.fileSize, runningTotal + fileSize > limit {
                        return .failure("Attachments can’t exceed \(limitText) in total.")
                    }
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    if runningTotal + data.count > limit {
                        return .failure("Attachments can’t exceed \(limitText) in total.")
                    }
                    runningTotal += data.count
                    let mimeType = values.contentType?.preferredMIMEType
                        ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                        ?? "application/octet-stream"
                    loaded.append(Attachment(id: offset, filename: filename, mimeType: mimeType, data: data))
                } catch {
                    return .failure("Couldn’t read “\(filename)”: \(error.localizedDescription)")
                }
            }
            return .success(loaded)
        }.value
    }

    #if !os(macOS)
    static func loadPhotos(
        from items: [PhotosPickerItem],
        startingIndex: Int,
        existingBytes: Int
    ) async -> LoadOutcome {
        var loaded: [Attachment] = []
        var runningTotal = existingBytes
        let limit = OutgoingMail.maxTotalAttachmentBytes
        let limitText = ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)

        for (offset, item) in items.enumerated() {
            do {
                guard let data = try await item.loadTransferable(type: Data.self) else {
                    return .failure("Couldn’t load one of the selected photos.")
                }
                if runningTotal + data.count > limit {
                    return .failure("Attachments can’t exceed \(limitText) in total.")
                }
                runningTotal += data.count
                let contentType = item.supportedContentTypes.first
                let mimeType = contentType?.preferredMIMEType ?? "image/jpeg"
                let ext = contentType?.preferredFilenameExtension ?? "jpg"
                let prefix = contentType?.conforms(to: .movie) == true ? "Video" : "Photo"
                let filename = "\(prefix)-\(startingIndex + offset).\(ext)"
                loaded.append(Attachment(id: offset, filename: filename, mimeType: mimeType, data: data))
            } catch {
                return .failure("Couldn’t load photo: \(error.localizedDescription)")
            }
        }
        return .success(loaded)
    }
    #endif
}

private extension View {
    /// On iPhone and iPad the send button is a filled circle in the bar, which is
    /// how the system marks the one action a sheet is for.
    @ViewBuilder
    func sendButtonStyled() -> some View {
        #if os(macOS)
        self
        #else
        labelStyle(.iconOnly)
            .fontWeight(.semibold)
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.circle)
        #endif
    }
}
