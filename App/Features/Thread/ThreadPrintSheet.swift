import HeydayKit
import SwiftUI

/// Asks whether to print the entire conversation thread or one specific message when
/// printing a multi-message conversation.
struct ThreadPrintSheet: View {
    enum Choice: Hashable {
        case entireThread
        case singleMessage
    }

    let subject: String
    let messages: [MessageSummary]
    let onPrint: (MailExport.PrintScope) -> Void

    @State private var choice: Choice = .entireThread
    @State private var selectedMessageID: MessageSummary.ID
    @Environment(\.dismiss) private var dismiss

    init(
        subject: String,
        messages: [MessageSummary],
        initialSingleMessageID: MessageSummary.ID?,
        onPrint: @escaping (MailExport.PrintScope) -> Void
    ) {
        self.subject = subject
        self.messages = messages
        self.onPrint = onPrint
        let fallback = initialSingleMessageID ?? messages.last?.id ?? MessageSummary.ID(mailbox: "", uid: 0)
        _selectedMessageID = State(initialValue: fallback)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Print Conversation")
                    .font(.headline)
                Text("\(subject) · \(messages.count) messages")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            VStack(alignment: .leading, spacing: 12) {
                Picker("What to print", selection: $choice) {
                    Text("Entire thread (\(messages.count) messages)")
                        .tag(Choice.entireThread)
                    Text("Single message")
                        .tag(Choice.singleMessage)
                }
                .labelsHidden()
                .choiceOfSentences()

                if choice == .singleMessage {
                    Picker("Message", selection: $selectedMessageID) {
                        ForEach(Array(messages.enumerated()), id: \.element.id) { index, summary in
                            Text(label(for: summary, at: index))
                                .tag(summary.id)
                        }
                    }
                    .padding(.leading, 22)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Print…") {
                    switch choice {
                    case .entireThread:
                        onPrint(.entireThread)
                    case .singleMessage:
                        onPrint(.singleMessage(selectedMessageID))
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        #if os(macOS)
        .frame(width: 400)
        #else
        .presentationDetents([.medium])
        #endif
    }

    private func label(for summary: MessageSummary, at index: Int) -> String {
        let sender = summary.from?.displayName ?? "Unknown Sender"
        if let date = summary.date {
            let formatted = ThreadTimestamp.text(for: date, now: .now, calendar: .current, locale: .current)
            return "\(index + 1). \(sender) — \(formatted)"
        }
        return "\(index + 1). \(sender)"
    }
}
