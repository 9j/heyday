import Foundation

/// A file carried by a message.
public struct Attachment: Identifiable, Codable, Hashable, Sendable {
    public let id: Int
    public let filename: String
    public let mimeType: String
    public let data: Data

    public init(id: Int, filename: String, mimeType: String, data: Data) {
        self.id = id
        self.filename = filename
        self.mimeType = mimeType
        self.data = data
    }
}

/// A raw RFC 5322 message taken apart: its headers, the body to show, and its files.
public struct MIMEMessage: Sendable, Equatable {
    public let headers: MIMEHeaders
    /// The body as HTML, ready to display. A plain-text message is wrapped so its line
    /// breaks survive, and pictures embedded in the message (`cid:` references) are
    /// inlined as data URLs.
    public let html: String
    public let attachments: [Attachment]

    public init(_ raw: Data) {
        let (headerBlock, body) = Self.splitHeaders(raw)
        headers = MIMEHeaders(headerBlock)
        let leaves = Self.leaves(headers: headers, body: body)

        let htmlLeaf = leaves.first { $0.contentType.type == "text/html" && !$0.isAttachment }
        let textLeaf = leaves.first { $0.contentType.type == "text/plain" && !$0.isAttachment }
        var html: String
        if let htmlLeaf {
            html = htmlLeaf.text
        } else {
            html = HTMLText.wrapPlainText(textLeaf?.text ?? "")
        }

        var files: [Attachment] = []
        for leaf in leaves where leaf !== htmlLeaf && leaf !== textLeaf {
            // A part the body refers to by content id is drawn in place, not listed.
            if let contentID = leaf.contentID, html.contains("cid:\(contentID)") {
                let url = "data:\(leaf.contentType.type);base64,\(leaf.data.base64EncodedString())"
                html = html.replacingOccurrences(of: "cid:\(contentID)", with: url)
            } else {
                files.append(Attachment(
                    id: files.count,
                    filename: leaf.filename ?? "Attachment \(files.count + 1)",
                    mimeType: leaf.contentType.type,
                    data: leaf.data
                ))
            }
        }
        self.html = html
        attachments = files
    }

    /// A one-line preview from the start of a message whose body may be cut short.
    ///
    /// Lists fetch only the first kilobyte or two of each body, so this tolerates a
    /// missing closing boundary and a base64 or quoted-printable run that stops mid-way.
    public static func preview(headers: MIMEHeaders, partialBody: Data, limit: Int = 200) -> String {
        let leaves = leaves(headers: headers, body: partialBody)
        let leaf = leaves.first { $0.contentType.type == "text/plain" && !$0.isAttachment }
            ?? leaves.first { $0.contentType.type == "text/html" && !$0.isAttachment }
        guard let leaf else { return "" }
        let text = leaf.contentType.type == "text/html" ? HTMLText.plainText(fromHTML: leaf.text) : leaf.text
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return String(collapsed.prefix(limit))
    }

    // MARK: Structure

    /// One non-multipart part, decoded.
    final class Leaf {
        let contentType: ContentType
        let data: Data
        let filename: String?
        let contentID: String?
        let isAttachment: Bool

        init(headers: MIMEHeaders, body: Data) {
            contentType = headers.contentType
            data = TransferEncoding.decode(body, as: headers.transferEncoding)
            let disposition = ContentType(headers.raw("content-disposition") ?? "")
            filename = disposition.parameters["filename"] ?? contentType.parameters["name"]
            contentID = headers.raw("content-id").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")) }
            isAttachment = disposition.type == "attachment"
        }

        var text: String {
            Charset.string(from: data, named: contentType.parameters["charset"])
        }
    }

    static func leaves(headers: MIMEHeaders, body: Data) -> [Leaf] {
        let contentType = headers.contentType
        guard contentType.isMultipart, let boundary = contentType.parameters["boundary"] else {
            return [Leaf(headers: headers, body: body)]
        }
        return parts(of: body, boundary: boundary).flatMap { part in
            let (headerBlock, partBody) = splitHeaders(part)
            return leaves(headers: MIMEHeaders(headerBlock), body: partBody)
        }
    }

    private static let crlf2 = Data("\r\n\r\n".utf8)
    private static let lf2 = Data("\n\n".utf8)
    private static let crlf = Data("\r\n".utf8)
    private static let lf = Data("\n".utf8)
    private static let doubleDash = Data("--".utf8)

    /// The pieces between `--boundary` lines. A body that ends before the closing
    /// boundary still yields the pieces that are there.
    static func parts(of body: Data, boundary: String) -> [Data] {
        let delimiter = Data("--\(boundary)".utf8)
        var parts: [Data] = []
        var searchStart = body.startIndex
        var partStart: Data.Index?
        while let range = body.range(of: delimiter, in: searchStart..<body.endIndex) {
            // Only a delimiter at the start of a line separates parts.
            let atLineStart = range.lowerBound == body.startIndex || body[body.index(before: range.lowerBound)] == UInt8(ascii: "\n")
            if atLineStart {
                if let start = partStart {
                    parts.append(trimmingLineBreak(body[start..<range.lowerBound]))
                }
                let isClosing = body[range.upperBound...].starts(with: doubleDash)
                if isClosing {
                    partStart = nil
                    break
                }
                // The part begins after the rest of the delimiter line.
                if let lineEnd = body[range.upperBound...].firstIndex(of: UInt8(ascii: "\n")) {
                    partStart = body.index(after: lineEnd)
                } else {
                    partStart = nil
                    break
                }
            }
            searchStart = range.upperBound
        }
        if let start = partStart, start < body.endIndex {
            parts.append(Data(body[start...]))
        }
        return parts
    }

    /// Splits a message or part at the blank line after its headers.
    static func splitHeaders(_ data: Data) -> (headers: Data, body: Data) {
        if let range = data.range(of: crlf2) {
            return (Data(data[..<range.lowerBound]), Data(data[range.upperBound...]))
        }
        if let range = data.range(of: lf2) {
            return (Data(data[..<range.lowerBound]), Data(data[range.upperBound...]))
        }
        // No blank line: a part with no headers starts with one; otherwise it is all headers.
        if data.starts(with: crlf) { return (Data(), Data(data.dropFirst(2))) }
        if data.starts(with: lf) { return (Data(), Data(data.dropFirst(1))) }
        return (data, Data())
    }

    /// The line break before a boundary belongs to the boundary, not to the part.
    private static func trimmingLineBreak(_ slice: Data) -> Data {
        var end = slice.endIndex
        if end > slice.startIndex, slice[slice.index(before: end)] == UInt8(ascii: "\n") { end = slice.index(before: end) }
        if end > slice.startIndex, slice[slice.index(before: end)] == UInt8(ascii: "\r") { end = slice.index(before: end) }
        return Data(slice[slice.startIndex..<end])
    }
}

/// Content-Transfer-Encoding: how a part's bytes were made safe for mail transport.
enum TransferEncoding {
    static func decode(_ data: Data, as encoding: String) -> Data {
        switch encoding {
        case "base64":
            // Fast path: complete base64 decodes directly via Foundation's SIMD decoder
            // without an intermediate byte-filter copy.
            if let decoded = Data(base64Encoded: data, options: .ignoreUnknownCharacters) {
                return decoded
            }
            // Truncated preview fallback: drop any trailing partial 4-character quantum.
            var cleaned = Data(capacity: data.count)
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                let count = raw.count
                for i in 0..<count {
                    let b = base[i]
                    if (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
                        || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                        || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                        || b == UInt8(ascii: "+") || b == UInt8(ascii: "/") || b == UInt8(ascii: "=") {
                        cleaned.append(b)
                    }
                }
            }
            let validCount = cleaned.count - (cleaned.count % 4)
            guard validCount > 0 else { return Data() }
            return Data(base64Encoded: cleaned.prefix(validCount)) ?? Data()
        case "quoted-printable":
            return decodeQuotedPrintable(data)
        default:
            return data
        }
    }

    static func decodeQuotedPrintable(_ data: Data) -> Data {
        var output = Data(capacity: data.count)
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let count = raw.count
            var i = 0
            while i < count {
                let byte = base[i]
                guard byte == UInt8(ascii: "=") else {
                    output.append(byte)
                    i += 1
                    continue
                }
                if i + 2 < count, base[i + 1] == UInt8(ascii: "\r"), base[i + 2] == UInt8(ascii: "\n") {
                    i += 3 // soft line break CRLF
                } else if i + 1 < count, base[i + 1] == UInt8(ascii: "\n") {
                    i += 2 // soft line break LF
                } else if i + 2 < count,
                          let hi = hexNibble(base[i + 1]),
                          let lo = hexNibble(base[i + 2]) {
                    output.append((hi << 4) | lo)
                    i += 3
                } else {
                    output.append(byte) // stray "=" or truncated preview
                    i += 1
                }
            }
        }
        return output
    }

    private static func hexNibble(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): byte - UInt8(ascii: "0")
        case UInt8(ascii: "A")...UInt8(ascii: "F"): byte - UInt8(ascii: "A") + 10
        case UInt8(ascii: "a")...UInt8(ascii: "f"): byte - UInt8(ascii: "a") + 10
        default: nil
        }
    }

    /// Base64 in 76-column lines, for a part being sent.
    static func encodeBase64(_ data: Data) -> String {
        data.base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
    }
}

/// Conversions between plain text and the HTML the message view displays.
public enum HTMLText {
    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Plain text as HTML that keeps its line breaks and spacing.
    static func wrapPlainText(_ text: String) -> String {
        "<div style=\"white-space: pre-wrap\">\(escape(text))</div>"
    }

    /// Typed text as the HTML to send: one block per line.
    static func blocks(fromPlainText text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { "<div>\($0.isEmpty ? "<br>" : escape(String($0)))</div>" }
            .joined()
    }

    /// A rough reading of an HTML document's text, good enough for a preview line.
    static func plainText(fromHTML html: String) -> String {
        html.replacing(/(?is)<(style|script|head)\b.*?(<\/\1>|$)/, with: " ")
            .replacing(/(?s)<!--.*?(-->|$)/, with: " ")
            .replacing(/(?s)<[^>]*(>|$)/, with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&zwnj;", with: "")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }
}
