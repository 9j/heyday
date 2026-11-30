import Foundation

/// One message prepared for inclusion in a printed single-message or thread document.
public struct MailPrintMessage: Equatable, Sendable {
    public let summary: MessageSummary
    /// Ready-to-render HTML body (either `ProtectedBody.htmlForPrinting(loadedImages:)`
    /// or the sender's raw HTML when `isShownAsSent` is true).
    public let bodyHTML: String
    public let attachments: [Attachment]
    /// Whether the user explicitly opted to view this message as sent (with remote assets).
    public let isShownAsSent: Bool

    public init(
        summary: MessageSummary,
        bodyHTML: String,
        attachments: [Attachment] = [],
        isShownAsSent: Bool = false
    ) {
        self.summary = summary
        self.bodyHTML = bodyHTML
        self.attachments = attachments
        self.isShownAsSent = isShownAsSent
    }
}

/// A self-contained, print-ready HTML document for a single email or an entire thread.
///
/// Forces crisp black ink on white paper regardless of system appearance, isolates each
/// message's `<style>` rules to its own container so messages in a thread cannot corrupt
/// one another or the header chrome, keeps message headers attached to their bodies across
/// page breaks, and lists attachments cleanly beneath each message.
public struct MailPrintDocument: Equatable, Sendable {
    public let html: String
    public let jobTitle: String
    /// True only when at least one message being printed was explicitly loaded as sent.
    public let allowsRemoteResources: Bool

    public static func render(
        subject: String,
        messages: [MailPrintMessage],
        locale: Locale = .current,
        timeZone: TimeZone = .current
    ) -> MailPrintDocument {
        let trimmedSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let displaySubject = trimmedSubject.isEmpty ? "(No Subject)" : trimmedSubject
        let isThread = messages.count > 1
        let allowsRemote = messages.contains(where: \.isShownAsSent)
        let csp = allowsRemote
            ? "default-src 'none'; img-src data: https:; style-src 'unsafe-inline' https:; font-src data: https:; form-action 'none'; base-uri 'none'"
            : "default-src 'none'; img-src data:; style-src 'unsafe-inline'; font-src data:; form-action 'none'; base-uri 'none'"

        let dateFormatter = DateFormatter()
        dateFormatter.locale = locale
        dateFormatter.timeZone = timeZone
        dateFormatter.dateStyle = .medium
        dateFormatter.timeStyle = .short

        let byteFormatter = ByteCountFormatter()
        byteFormatter.countStyle = .file

        var scopedStyles: [String] = []
        var preservedLinks: [String] = []
        var articles: [String] = []

        for (index, message) in messages.enumerated() {
            let scopeID = "heyday-print-msg-\(index)"
            let extracted = BodyNormalizer.extract(
                from: message.bodyHTML,
                scopeID: scopeID,
                preserveStylesheetLinks: !isThread && message.isShownAsSent
            )
            scopedStyles.append(contentsOf: extracted.scopedStyles)
            preservedLinks.append(contentsOf: extracted.stylesheetLinks)
            articles.append(renderArticle(
                message: message,
                bodyFragment: extracted.bodyFragment,
                scopeID: scopeID,
                index: index,
                total: messages.count,
                threadSubject: displaySubject,
                dateFormatter: dateFormatter,
                byteFormatter: byteFormatter
            ))
        }

        let subtitleHTML: String
        if isThread {
            subtitleHTML = "<div class=\"heyday-print-subtitle\">\(messages.count) messages</div>"
        } else {
            subtitleHTML = ""
        }

        let scopedCSSBlock = scopedStyles.isEmpty
            ? ""
            : "<style>\n\(scopedStyles.joined(separator: "\n"))\n</style>"
        let linkTags = preservedLinks.joined(separator: "\n")

        let html = """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <title>\(HTMLText.escape(displaySubject))</title>
        \(linkTags)
        <style>\(baseStylesheet)</style>
        \(scopedCSSBlock)
        <style>\(guardrailStylesheet)</style>
        </head>
        <body>
        <main class="heyday-print-sheet">
          <header class="heyday-print-doc-header">
            <h1 class="heyday-print-title">\(HTMLText.escape(displaySubject))</h1>
            \(subtitleHTML)
          </header>
          \(articles.joined(separator: "\n"))
        </main>
        </body>
        </html>
        """

        return MailPrintDocument(
            html: html,
            jobTitle: MailExport.printJobTitle(subject: displaySubject, messageCount: messages.count),
            allowsRemoteResources: allowsRemote
        )
    }

    // MARK: Rendering

    private static func renderArticle(
        message: MailPrintMessage,
        bodyFragment: String,
        scopeID: String,
        index: Int,
        total: Int,
        threadSubject: String,
        dateFormatter: DateFormatter,
        byteFormatter: ByteCountFormatter
    ) -> String {
        let summary = message.summary
        let senderName = summary.from?.displayName ?? "Unknown Sender"
        let senderAddress = (summary.from.flatMap { $0.name.isEmpty ? nil : $0.address }) ?? ""
        let dateText = summary.date.map { dateFormatter.string(from: $0) } ?? ""
        let positionBadge = total > 1
            ? "<span class=\"heyday-print-index\">\(index + 1) / \(total)</span>"
            : ""

        var metaRows: [String] = []
        if !summary.to.isEmpty {
            let recipients = summary.to.map(\.formatted).joined(separator: ", ")
            metaRows.append(metaRow(label: "To", value: recipients))
        }
        if !summary.cc.isEmpty {
            let copied = summary.cc.map(\.formatted).joined(separator: ", ")
            metaRows.append(metaRow(label: "Cc", value: copied))
        }
        let messageSubject = summary.subject.trimmingCharacters(in: .whitespacesAndNewlines)
        if total > 1, !messageSubject.isEmpty, normalizedSubject(messageSubject) != normalizedSubject(threadSubject) {
            metaRows.append(metaRow(label: "Subject", value: messageSubject))
        }

        let addressHTML = senderAddress.isEmpty
            ? ""
            : " <span class=\"heyday-print-address\">&lt;\(HTMLText.escape(senderAddress))&gt;</span>"

        let dateHTML = dateText.isEmpty
            ? ""
            : "<span class=\"heyday-print-date\">\(HTMLText.escape(dateText))</span>"

        let metaRowsHTML = metaRows.isEmpty
            ? ""
            : "<dl class=\"heyday-print-recipients\">\(metaRows.joined())</dl>"

        let attachmentsHTML: String
        if message.attachments.isEmpty {
            attachmentsHTML = ""
        } else {
            let chips = message.attachments.map { attachment -> String in
                let size = byteFormatter.string(fromByteCount: Int64(attachment.data.count))
                return "<li class=\"heyday-print-attachment\">"
                    + "<span class=\"heyday-print-attachment-name\">\(HTMLText.escape(attachment.filename))</span>"
                    + "<span class=\"heyday-print-attachment-size\"> (\(HTMLText.escape(size)))</span>"
                    + "</li>"
            }.joined()
            let countLabel = message.attachments.count == 1
                ? "1 Attachment"
                : "\(message.attachments.count) Attachments"
            attachmentsHTML = """
            <footer class="heyday-print-attachments">
              <div class="heyday-print-attachments-label">\(countLabel)</div>
              <ul class="heyday-print-attachment-list">\(chips)</ul>
            </footer>
            """
        }

        let separatorClass = index == 0 ? "heyday-print-message heyday-print-first" : "heyday-print-message"
        return """
        <article class="\(separatorClass)">
          <header class="heyday-print-meta">
            <div class="heyday-print-meta-top">
              <div class="heyday-print-from">
                <strong class="heyday-print-sender">\(HTMLText.escape(senderName))</strong>\(addressHTML)
              </div>
              <div class="heyday-print-right">
                \(positionBadge)\(dateHTML)
              </div>
            </div>
            \(metaRowsHTML)
          </header>
          <div class="heyday-print-body" id="\(scopeID)">
            \(bodyFragment)
          </div>
          \(attachmentsHTML)
        </article>
        """
    }

    private static func metaRow(label: String, value: String) -> String {
        "<div class=\"heyday-print-recipient-row\">"
            + "<dt>\(HTMLText.escape(label)):</dt>"
            + "<dd>\(HTMLText.escape(value))</dd>"
            + "</div>"
    }

    /// Compares subjects ignoring leading `Re:` / `Fwd:` prefixes so ordinary replies in a
    /// thread do not repeat the thread's title in every header.
    private static func normalizedSubject(_ subject: String) -> String {
        var value = subject.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let prefixes = ["re:", "fwd:", "fw:"]
        var stripped = true
        while stripped {
            stripped = false
            for prefix in prefixes where value.hasPrefix(prefix) {
                value = value.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                stripped = true
            }
        }
        return value
    }

    // MARK: Stylesheets

    private static let baseStylesheet = """
    @page {
      margin: 14mm;
    }
    html, body {
      margin: 0;
      padding: 0;
      background: #ffffff;
      color: #1d1d1f;
      color-scheme: light;
      font: 13.5px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
      -webkit-font-smoothing: antialiased;
      overflow-wrap: break-word;
    }
    .heyday-print-sheet {
      max-width: 100%;
    }
    .heyday-print-doc-header {
      padding-bottom: 12px;
      margin-bottom: 16px;
      border-bottom: 2px solid #1d1d1f;
      break-inside: avoid;
      break-after: avoid;
    }
    .heyday-print-title {
      margin: 0;
      font: 700 20px/1.25 -apple-system, BlinkMacSystemFont, "SF Pro Display", "Helvetica Neue", sans-serif;
      color: #1d1d1f;
    }
    .heyday-print-subtitle {
      margin-top: 4px;
      font: 500 12px/1.3 -apple-system, BlinkMacSystemFont, sans-serif;
      color: #6e6e73;
    }
    .heyday-print-message {
      margin-top: 22px;
      padding-top: 18px;
      border-top: 1.5px solid #d2d2d7;
      break-inside: auto;
    }
    .heyday-print-message.heyday-print-first {
      margin-top: 0;
      padding-top: 0;
      border-top: none;
    }
    .heyday-print-meta {
      background: #f5f5f7;
      border: 1px solid #e5e5ea;
      border-radius: 8px;
      padding: 10px 12px;
      margin-bottom: 14px;
      break-inside: avoid;
      break-after: avoid;
      -webkit-print-color-adjust: exact;
      print-color-adjust: exact;
    }
    .heyday-print-meta-top {
      display: flex;
      align-items: baseline;
      justify-content: space-between;
      gap: 12px;
      flex-wrap: wrap;
    }
    .heyday-print-from {
      font-size: 13.5px;
      line-height: 1.35;
      color: #1d1d1f;
    }
    .heyday-print-sender {
      font-weight: 600;
      color: #1d1d1f;
    }
    .heyday-print-address {
      color: #6e6e73;
      font-weight: 400;
    }
    .heyday-print-right {
      display: inline-flex;
      align-items: baseline;
      gap: 8px;
      flex-shrink: 0;
    }
    .heyday-print-index {
      display: inline-block;
      padding: 1px 7px;
      border-radius: 999px;
      background: #e5e5ea;
      color: #3a3a3c;
      font: 600 11px/1.4 -apple-system, BlinkMacSystemFont, sans-serif;
      font-variant-numeric: tabular-nums;
      -webkit-print-color-adjust: exact;
      print-color-adjust: exact;
    }
    .heyday-print-date {
      font-size: 12px;
      color: #6e6e73;
      white-space: nowrap;
    }
    .heyday-print-recipients {
      margin: 6px 0 0 0;
      padding: 0;
      font-size: 12px;
      line-height: 1.45;
      color: #48484a;
    }
    .heyday-print-recipient-row {
      display: flex;
      gap: 6px;
      margin-top: 2px;
    }
    .heyday-print-recipient-row dt {
      font-weight: 600;
      color: #6e6e73;
      margin: 0;
      flex-shrink: 0;
    }
    .heyday-print-recipient-row dd {
      margin: 0;
      overflow-wrap: anywhere;
    }
    .heyday-print-body {
      font: 13.5px/1.5 -apple-system, BlinkMacSystemFont, "SF Pro Text", "Helvetica Neue", sans-serif;
      color: #1d1d1f;
      overflow-wrap: break-word;
    }
    .heyday-print-body a { color: #0a64d6; }
    .heyday-print-body pre {
      white-space: pre-wrap;
      overflow-wrap: anywhere;
      font: 0.9em/1.45 ui-monospace, Menlo, monospace;
    }
    .heyday-print-body blockquote {
      margin: 0.75em 0;
      padding-left: 1em;
      border-left: 0.22em solid #d2d2d7;
      color: #515154;
    }
    .heyday-print-held-image {
      display: inline-block;
      padding: 2px 8px;
      border: 1px dashed #c7c7cc;
      border-radius: 5px;
      color: #6e6e73;
      font: 11.5px/1.35 -apple-system, BlinkMacSystemFont, sans-serif;
    }
    .heyday-print-attachments {
      margin-top: 14px;
      padding-top: 10px;
      border-top: 1px dashed #d2d2d7;
      break-inside: avoid;
    }
    .heyday-print-attachments-label {
      font: 600 11.5px/1.3 -apple-system, BlinkMacSystemFont, sans-serif;
      color: #6e6e73;
      margin-bottom: 6px;
      text-transform: uppercase;
      letter-spacing: 0.03em;
    }
    .heyday-print-attachment-list {
      list-style: none;
      margin: 0;
      padding: 0;
      display: flex;
      flex-wrap: wrap;
      gap: 6px;
    }
    .heyday-print-attachment {
      display: inline-block;
      padding: 3px 9px;
      border: 1px solid #d2d2d7;
      border-radius: 6px;
      background: #fafafa;
      font: 12px/1.35 -apple-system, BlinkMacSystemFont, sans-serif;
      color: #1d1d1f;
      -webkit-print-color-adjust: exact;
      print-color-adjust: exact;
    }
    .heyday-print-attachment-size {
      color: #6e6e73;
    }
    """

    /// Placed after per-message scoped styles so no email CSS can clip pagination or
    /// push images/tables off the printed page.
    private static let guardrailStylesheet = """
    .heyday-print-body {
      height: auto !important;
      min-height: 0 !important;
      max-height: none !important;
      overflow: visible !important;
    }
    .heyday-print-body img {
      max-width: 100% !important;
      height: auto !important;
      break-inside: avoid;
    }
    .heyday-print-body table {
      max-width: 100% !important;
    }
    """
}

// MARK: - Body Normalization & CSS Scoping

private enum BodyNormalizer {
    struct Extracted {
        let bodyFragment: String
        let scopedStyles: [String]
        let stylesheetLinks: [String]
    }

    /// Strips outer document wrappers (`<!doctype>`, `<html>`, `<head>`, `<body>`,
    /// `<script>`, `<meta>`, `<title>`, `<base>`) and scopes every `<style>` block to
    /// `#<scopeID>` so multiple HTML emails can share one print document cleanly.
    static func extract(from html: String, scopeID: String, preserveStylesheetLinks: Bool) -> Extracted {
        var working = removeElementBlocks(named: "script", in: html)

        var scopedStyles: [String] = []
        working = extractElementBlocks(named: "style", in: working) { css in
            let scoped = CSSScoper.scope(css, to: "#\(scopeID)")
            if !scoped.isEmpty { scopedStyles.append(scoped) }
        }

        var stylesheetLinks: [String] = []
        if preserveStylesheetLinks {
            working = HTMLTags.rewrite(working) { tag in
                guard tag.name == "link" else { return nil }
                if tag["rel"]?.lowercased().contains("stylesheet") == true,
                   let href = tag["href"], href.lowercased().hasPrefix("https://") {
                    stylesheetLinks.append(tag.html)
                }
                return ""
            }
        }

        working = removeElementBlocks(named: "head", in: working)
        working = removeElementBlocks(named: "title", in: working)
        working = stripDocumentWrapperTags(in: working)

        return Extracted(
            bodyFragment: working.trimmingCharacters(in: .whitespacesAndNewlines),
            scopedStyles: scopedStyles,
            stylesheetLinks: stylesheetLinks
        )
    }

    private static func removeElementBlocks(named tagName: String, in html: String) -> String {
        extractElementBlocks(named: tagName, in: html) { _ in }
    }

    private static func extractElementBlocks(
        named tagName: String,
        in html: String,
        onContent: (String) -> Void
    ) -> String {
        let openNeedle = "<\(tagName)"
        let closeNeedle = "</\(tagName)"
        var result = ""
        var cursor = html.startIndex

        while let openRange = html.range(of: openNeedle, options: .caseInsensitive, range: cursor..<html.endIndex) {
            // Confirm tag boundary so `<head>` does not match `<header>`.
            let afterName = openRange.upperBound
            if afterName < html.endIndex {
                let nextChar = html[afterName]
                let isBoundary = nextChar == ">" || nextChar == "/" || nextChar.isWhitespace
                if !isBoundary {
                    result.append(contentsOf: html[cursor..<afterName])
                    cursor = afterName
                    continue
                }
            }
            result.append(contentsOf: html[cursor..<openRange.lowerBound])
            guard let openEnd = html[afterName...].firstIndex(of: ">") else {
                cursor = html.endIndex
                break
            }
            let contentStart = html.index(after: openEnd)
            if let closeRange = html.range(of: closeNeedle, options: .caseInsensitive, range: contentStart..<html.endIndex),
               let closeEnd = html[closeRange.upperBound...].firstIndex(of: ">") {
                onContent(String(html[contentStart..<closeRange.lowerBound]))
                cursor = html.index(after: closeEnd)
            } else {
                onContent(String(html[contentStart..<html.endIndex]))
                cursor = html.endIndex
            }
        }
        if cursor < html.endIndex {
            result.append(contentsOf: html[cursor..<html.endIndex])
        }
        return result
    }

    private static func stripDocumentWrapperTags(in html: String) -> String {
        var cleaned = html.replacing(/(?i)<!doctype[^>]*>/, with: "")
        cleaned = HTMLTags.rewrite(cleaned) { tag in
            switch tag.name {
            case "html", "body", "meta", "base", "link":
                return ""
            default:
                return nil
            }
        }
        cleaned = cleaned.replacing(/(?i)<\/(?:html|body|head)\s*>/, with: "")
        return cleaned
    }
}

/// Scopes an email's CSS rules under a container selector (`#heyday-print-msg-N`),
/// rewriting `html`/`body`/`:root` selectors to the container and dropping `@page` and
/// `@import` rules so email CSS cannot hijack page margins or fetch remote stylesheets.
enum CSSScoper {
    static func scope(_ css: String, to scopeSelector: String) -> String {
        let stripped = stripComments(css)
        return scopeBlock(stripped, to: scopeSelector).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func scopeBlock(_ css: String, to scopeSelector: String) -> String {
        var output = ""
        var index = css.startIndex

        while index < css.endIndex {
            skipWhitespace(in: css, index: &index)
            guard index < css.endIndex else { break }

            let preludeStart = index
            var inQuote: Character?
            var foundBrace = false
            var foundSemicolon = false

            while index < css.endIndex {
                let ch = css[index]
                if let quote = inQuote {
                    if ch == "\\" {
                        index = css.index(after: index)
                        if index < css.endIndex { index = css.index(after: index) }
                        continue
                    }
                    if ch == quote { inQuote = nil }
                } else if ch == "\"" || ch == "'" {
                    inQuote = ch
                } else if ch == "{" {
                    foundBrace = true
                    break
                } else if ch == ";" {
                    foundSemicolon = true
                    break
                }
                index = css.index(after: index)
            }

            let prelude = css[preludeStart..<index].trimmingCharacters(in: .whitespacesAndNewlines)

            if foundSemicolon {
                index = css.index(after: index)
                let lowered = prelude.lowercased()
                if lowered.hasPrefix("@import") || lowered.hasPrefix("@charset") {
                    continue
                }
                continue
            }

            guard foundBrace else { break }
            let bodyStart = css.index(after: index)
            let bodyEnd = findMatchingCloseBrace(in: css, from: bodyStart)
            let inner = String(css[bodyStart..<bodyEnd])
            index = bodyEnd < css.endIndex ? css.index(after: bodyEnd) : css.endIndex

            guard !prelude.isEmpty else { continue }
            let lowered = prelude.lowercased()

            if lowered.hasPrefix("@page") {
                // Never allow an email to override print margins or paper sizing.
                continue
            } else if lowered.hasPrefix("@media") || lowered.hasPrefix("@supports") || lowered.hasPrefix("@layer") {
                let scopedInner = scopeBlock(inner, to: scopeSelector)
                if !scopedInner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    output.append("\(prelude) {\n\(scopedInner)\n}\n")
                }
            } else if lowered.hasPrefix("@") {
                // Keep @font-face / @keyframes intact without prefixing keyframe stops.
                output.append("\(prelude) {\(inner)}\n")
            } else {
                let scopedSelectors = scopeSelectorList(prelude, to: scopeSelector)
                if !scopedSelectors.isEmpty {
                    output.append("\(scopedSelectors) {\(inner)}\n")
                }
            }
        }

        return output
    }

    private static func scopeSelectorList(_ list: String, to scopeSelector: String) -> String {
        splitSelectors(list)
            .map { raw -> String in
                let selector = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !selector.isEmpty else { return "" }
                return rewriteRootSelector(selector, to: scopeSelector)
            }
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }

    private static func rewriteRootSelector(_ selector: String, to scopeSelector: String) -> String {
        // Rewrite leading `html`, `body`, or `:root` selectors onto the message container itself.
        let lowered = selector.lowercased()
        for root in ["html", "body", ":root"] {
            if lowered == root {
                return scopeSelector
            }
            if lowered.hasPrefix(root) {
                let nextIndex = selector.index(selector.startIndex, offsetBy: root.count)
                let next = selector[nextIndex]
                if next.isWhitespace || next == "." || next == "#" || next == "[" || next == ":" || next == ">" || next == "+" || next == "~" {
                    let tail = String(selector[nextIndex...])
                    // `html body p` -> `#scope p`
                    let trimmedTail = tail.trimmingCharacters(in: .whitespaces)
                    if root == "html", trimmedTail.lowercased().hasPrefix("body") {
                        let afterBody = trimmedTail.index(trimmedTail.startIndex, offsetBy: 4)
                        if afterBody == trimmedTail.endIndex {
                            return scopeSelector
                        }
                        let ch = trimmedTail[afterBody]
                        if ch.isWhitespace || ch == "." || ch == "#" || ch == "[" || ch == ":" || ch == ">" {
                            return scopeSelector + String(trimmedTail[afterBody...])
                        }
                    }
                    return scopeSelector + tail
                }
            }
        }
        return "\(scopeSelector) \(selector)"
    }

    /// Splits a comma-separated selector list while respecting `[...]` and `(...)` groups.
    private static func splitSelectors(_ list: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var parenDepth = 0
        var bracketDepth = 0
        var inQuote: Character?

        for ch in list {
            if let quote = inQuote {
                current.append(ch)
                if ch == quote { inQuote = nil }
                continue
            }
            switch ch {
            case "\"", "'":
                inQuote = ch
                current.append(ch)
            case "(":
                parenDepth += 1
                current.append(ch)
            case ")":
                parenDepth = max(0, parenDepth - 1)
                current.append(ch)
            case "[":
                bracketDepth += 1
                current.append(ch)
            case "]":
                bracketDepth = max(0, bracketDepth - 1)
                current.append(ch)
            case "," where parenDepth == 0 && bracketDepth == 0:
                parts.append(current)
                current = ""
            default:
                current.append(ch)
            }
        }
        parts.append(current)
        return parts
    }

    private static func findMatchingCloseBrace(in css: String, from start: String.Index) -> String.Index {
        var depth = 1
        var index = start
        var inQuote: Character?

        while index < css.endIndex {
            let ch = css[index]
            if let quote = inQuote {
                if ch == "\\" {
                    index = css.index(after: index)
                    if index < css.endIndex { index = css.index(after: index) }
                    continue
                }
                if ch == quote { inQuote = nil }
            } else if ch == "\"" || ch == "'" {
                inQuote = ch
            } else if ch == "{" {
                depth += 1
            } else if ch == "}" {
                depth -= 1
                if depth == 0 { return index }
            }
            index = css.index(after: index)
        }
        return css.endIndex
    }

    private static func stripComments(_ css: String) -> String {
        css.replacing(/\/\*[\s\S]*?\*\//, with: "")
    }

    private static func skipWhitespace(in text: String, index: inout String.Index) {
        while index < text.endIndex, text[index].isWhitespace {
            index = text.index(after: index)
        }
    }
}
