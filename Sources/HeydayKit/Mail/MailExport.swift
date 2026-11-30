import Foundation

/// Pure naming and scope helpers for exporting and printing email messages.
public enum MailExport {
    /// Whether printing a conversation prints one message or the entire thread.
    public enum PrintScope: Equatable, Sendable {
        case singleMessage(MessageSummary.ID)
        case entireThread
    }

    private static let maxStemLength = 80
    private static let invalidFilenameCharacters = CharacterSet(charactersIn: "/\\:*?\"<>|")
        .union(.controlCharacters)
        .union(.newlines)

    /// A filesystem-safe `.eml` filename for one message, derived from its subject
    /// (falling back to sender name or `"Message"`).
    public static func emlFilename(for summary: MessageSummary) -> String {
        let base = preferredBaseName(for: summary)
        let stem = sanitizedStem(from: base, maxLength: maxStemLength)
        return "\(stem).eml"
    }

    /// A filesystem-safe `.eml` filename prefixed with its chronological position in a
    /// thread (`01 - Subject - Sender.eml`) so every exported message sorts in order
    /// and never collides with replies sharing the same subject.
    public static func numberedEmlFilename(index: Int, total: Int, for summary: MessageSummary) -> String {
        let digits = max(2, String(max(total, 1)).count)
        let number = String(format: "%0\(digits)d", index + 1)
        let subject = sanitizedStem(from: preferredBaseName(for: summary), maxLength: 56)
        let sender = summary.from.map { sanitizedStem(from: $0.displayName, maxLength: 24, fallback: "") } ?? ""
        let parts = [number, subject, sender].filter { !$0.isEmpty }
        return "\(parts.joined(separator: " - ")).eml"
    }

    /// The print job title shown in the system Print sheet and used as the default
    /// filename when the user chooses Save as PDF.
    public static func printJobTitle(subject: String, messageCount: Int) -> String {
        let trimmed = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? "(No Subject)" : trimmed
        if messageCount > 1 {
            return "\(base) (\(messageCount) messages)"
        }
        return base
    }

    private static func preferredBaseName(for summary: MessageSummary) -> String {
        let subject = summary.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if !subject.isEmpty { return subject }
        if let sender = summary.from?.displayName.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty {
            return sender
        }
        return "Message"
    }

    private static func sanitizedStem(from raw: String, maxLength: Int, fallback: String = "Message") -> String {
        var text = raw
        if text.lowercased().hasSuffix(".eml") {
            text = String(text.dropLast(4))
        }
        let replaced = text.unicodeScalars.map { scalar -> Character in
            invalidFilenameCharacters.contains(scalar) ? "-" : Character(scalar)
        }
        let collapsed = String(replaced)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        guard !collapsed.isEmpty else { return fallback }
        let truncated = String(collapsed.prefix(maxLength))
            .trimmingCharacters(in: CharacterSet(charactersIn: ". -"))
        return truncated.isEmpty ? fallback : truncated
    }
}
