import Foundation

/// A name and address as they appear in a From or To header.
public struct EmailAddress: Hashable, Sendable, Codable {
    public let name: String
    public let address: String

    public init(name: String = "", address: String) {
        self.name = name
        self.address = address
    }

    /// What to call this correspondent in a list.
    public var displayName: String { name.isEmpty ? address : name }
    /// The form of the address that identifies a sender: case does not matter in practice.
    public var key: String { address.lowercased() }
    /// `Jane Doe <jane@example.com>`, for a header or a recipient field.
    public var formatted: String { name.isEmpty ? address : "\(name) <\(address)>" }
}

/// A message's (or a MIME part's) header block, decoded for reading.
public struct MIMEHeaders: Sendable, Equatable {
    /// Field names lowercased; a field that appears twice keeps both values in order.
    private var fields: [String: [String]] = [:]

    public init(_ block: Data) {
        // Unfold: a line that starts with whitespace continues the previous one.
        var lines: [String] = []
        for raw in String(decoding: block, as: UTF8.self).components(separatedBy: "\n") {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if let first = line.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else if !line.isEmpty {
                lines.append(line)
            }
        }
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            fields[name, default: []].append(value)
        }
    }

    /// The field as written, still carrying any `=?utf-8?B?…?=` encoding.
    public func raw(_ name: String) -> String? {
        fields[name.lowercased()]?.first
    }

    /// The field with encoded words turned back into text.
    public func text(_ name: String) -> String? {
        raw(name).map(EncodedWord.decode)
    }

    public func addresses(_ name: String) -> [EmailAddress] {
        (fields[name.lowercased()] ?? []).flatMap(AddressList.parse)
    }

    /// Every `<id>` in the field, for Message-ID, In-Reply-To and References.
    public func messageIDs(_ name: String) -> [String] {
        guard let value = raw(name) else { return [] }
        return value.matches(of: /<[^<>\s]+>/).map { String($0.0) }
    }

    public var date: Date? {
        raw("date").flatMap(MailDate.parse)
    }

    public var contentType: ContentType {
        ContentType(raw("content-type") ?? "text/plain")
    }

    public var transferEncoding: String {
        (raw("content-transfer-encoding") ?? "7bit").lowercased()
    }
}

/// A `type/subtype; key=value` header value, as used by Content-Type and Content-Disposition.
public struct ContentType: Sendable, Equatable {
    /// Lowercased, e.g. `text/html`.
    public let type: String
    public let parameters: [String: String]

    public init(_ value: String) {
        var pieces = Self.split(value)
        type = pieces.isEmpty ? "" : pieces.removeFirst().lowercased()
        var parameters: [String: String] = [:]
        for piece in pieces {
            guard let equals = piece.firstIndex(of: "=") else { continue }
            var key = piece[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            var text = piece[piece.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
                text = String(text.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
            }
            // RFC 2231: `filename*=UTF-8''na%C3%AFve.pdf`.
            if key.hasSuffix("*") {
                key.removeLast()
                let parts = text.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                if parts.count == 3 {
                    text = String(parts[2]).removingPercentEncoding ?? String(parts[2])
                }
            }
            parameters[key] = EncodedWord.decode(text)
        }
        self.parameters = parameters
    }

    public var isMultipart: Bool { type.hasPrefix("multipart/") }

    /// Splits on semicolons that are not inside a quoted string.
    private static func split(_ value: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        var inQuotes = false
        for character in value {
            if character == "\"" { inQuotes.toggle() }
            if character == ";", !inQuotes {
                pieces.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        pieces.append(current.trimmingCharacters(in: .whitespaces))
        return pieces.filter { !$0.isEmpty }
    }
}

/// RFC 2047 "encoded words": how non-ASCII text travels in headers.
enum EncodedWord {
    static func decode(_ value: String) -> String {
        guard value.contains("=?") else { return value }
        // Whitespace between two adjacent encoded words is not part of the text.
        let joined = value.replacing(/\?=\s+=\?/, with: "?==?")
        return joined.replacing(/=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?=/) { match in
            let payload = String(match.3)
            let data: Data? = switch match.2.lowercased() {
            case "b": Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
            default: TransferEncoding.decodeQuotedPrintable(Data(payload.replacingOccurrences(of: "_", with: " ").utf8))
            }
            return data.map { Charset.string(from: $0, named: String(match.1)) } ?? String(match.0)
        }
    }

    /// Encodes a header value for sending, leaving plain ASCII untouched.
    static func encode(_ value: String) -> String {
        guard !value.allSatisfy(\.isASCII) else { return value }
        // Split so no encoded word passes 75 characters, on character boundaries.
        var words: [String] = []
        var chunk = ""
        for character in value {
            if (chunk + String(character)).utf8.count > 39 {
                words.append(chunk)
                chunk = ""
            }
            chunk.append(character)
        }
        words.append(chunk)
        return words.map { "=?UTF-8?B?\(Data($0.utf8).base64EncodedString())?=" }.joined(separator: " ")
    }
}

/// Turns bytes in a named character set into text. Korean mail still arrives in
/// EUC-KR and ISO-2022-KR, so the IANA name is honoured rather than assuming UTF-8.
enum Charset {
    static func string(from data: Data, named name: String?) -> String {
        if let name, !name.isEmpty {
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if cfEncoding != kCFStringEncodingInvalidId {
                let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
                if let text = String(data: data, encoding: encoding) { return text }
            }
        }
        // Unknown or mislabelled: UTF-8, with replacement characters for what is not.
        return String(decoding: data, as: UTF8.self)
    }
}

/// Splits an address header into its correspondents.
enum AddressList {
    static func parse(_ value: String) -> [EmailAddress] {
        split(value).compactMap(parseOne)
    }

    private static func parseOne(_ entry: String) -> EmailAddress? {
        let entry = entry.trimmingCharacters(in: .whitespaces)
        guard !entry.isEmpty else { return nil }
        if let open = entry.lastIndex(of: "<"), let close = entry.lastIndex(of: ">"), open < close {
            let address = entry[entry.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
            var name = entry[..<open].trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 {
                name = String(name.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"")
            }
            return address.isEmpty ? nil : EmailAddress(name: EncodedWord.decode(name), address: address)
        }
        return entry.contains("@") ? EmailAddress(address: entry) : nil
    }

    /// Splits on commas that are outside quotes and angle brackets.
    private static func split(_ value: String) -> [String] {
        var entries: [String] = []
        var current = ""
        var inQuotes = false
        var depth = 0
        var previous: Character?
        for character in value {
            if character == "\"", previous != "\\" { inQuotes.toggle() }
            if !inQuotes {
                if character == "<" { depth += 1 }
                if character == ">" { depth = max(0, depth - 1) }
            }
            if character == ",", !inQuotes, depth == 0 {
                entries.append(current)
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        entries.append(current)
        return entries
    }
}

/// RFC 5322 dates: `Wed, 25 Nov 2026 16:32:37 +0900 (KST)`.
enum MailDate {
    static func parse(_ value: String) -> Date? {
        // Strip optional trailing parenthesised comment such as `(KST)` without regex overhead.
        var slice = value[...]
        if let open = slice.lastIndex(of: "("),
           let close = slice.lastIndex(of: ")"),
           open < close,
           slice[slice.index(after: close)...].allSatisfy(\.isWhitespace) {
            slice = slice[..<open]
        }
        let trimmed = slice.trimmingCharacters(in: .whitespaces)
        if let fast = parseFastRFC5322(trimmed) {
            return fast
        }
        return fallbackLock.withLock {
            for formatter in fallbackFormatters {
                if let date = formatter.date(from: trimmed) { return date }
            }
            return nil
        }
    }

    /// IMAP's own date form, as in `INTERNALDATE " 7-Jul-2026 02:44:25 +0900"`.
    static func parseInternal(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if let fast = parseFastInternal(trimmed) {
            return fast
        }
        return fallbackLock.withLock {
            internalFallbackFormatter.date(from: trimmed)
        }
    }

    static func format(_ date: Date) -> String {
        fallbackLock.withLock {
            outputFormatter.string(from: date)
        }
    }

    // MARK: Zero-allocation fast paths

    /// Parses `d-MMM-yyyy HH:mm:ss ±HHMM` directly without allocating a `DateFormatter`.
    private static func parseFastInternal(_ text: String) -> Date? {
        // Split on space into date (`d-MMM-yyyy`), time (`HH:mm:ss`), and offset (`+0900`).
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3 else { return nil }
        let dateParts = parts[0].split(separator: "-")
        guard dateParts.count == 3,
              let day = parseASCIIInt(dateParts[0]),
              let month = monthNumber(dateParts[1]),
              let year = parseASCIIInt(dateParts[2]),
              let (hour, minute, second) = parseTime(parts[1]),
              let tzOffset = parseTimezoneOffset(parts[2])
        else { return nil }
        return epochDate(year: year, month: month, day: day, hour: hour, minute: minute, second: second, tzOffsetSeconds: tzOffset)
    }

    /// Parses `[EEE,] d MMM yyyy HH:mm[:ss] (±HHMM|zone)` directly without `DateFormatter`.
    private static func parseFastRFC5322(_ text: String) -> Date? {
        var rest = text[...]
        if let comma = rest.firstIndex(of: ",") {
            rest = rest[rest.index(after: comma)...]
        }
        let tokens = rest.split(whereSeparator: \.isWhitespace)
        guard tokens.count == 5,
              let day = parseASCIIInt(tokens[0]),
              let month = monthNumber(tokens[1]),
              let rawYear = parseASCIIInt(tokens[2]),
              let (hour, minute, second) = parseTime(tokens[3]),
              let tzOffset = parseTimezoneOffset(tokens[4])
        else { return nil }
        let year: Int = switch rawYear {
        case 0...49: 2000 + rawYear
        case 50...99: 1900 + rawYear
        default: rawYear
        }
        return epochDate(year: year, month: month, day: day, hour: hour, minute: minute, second: second, tzOffsetSeconds: tzOffset)
    }

    private static func parseTime(_ token: Substring) -> (Int, Int, Int)? {
        let parts = token.split(separator: ":")
        guard parts.count == 2 || parts.count == 3,
              let hour = parseASCIIInt(parts[0]),
              let minute = parseASCIIInt(parts[1])
        else { return nil }
        let second = parts.count == 3 ? parseASCIIInt(parts[2]) : 0
        guard let second else { return nil }
        return (hour, minute, second)
    }

    private static func parseTimezoneOffset(_ token: Substring) -> Int? {
        let bytes = Array(token.utf8)
        if bytes.count == 5, (bytes[0] == UInt8(ascii: "+") || bytes[0] == UInt8(ascii: "-")),
           let h1 = asciiDigit(bytes[1]), let h2 = asciiDigit(bytes[2]),
           let m1 = asciiDigit(bytes[3]), let m2 = asciiDigit(bytes[4]) {
            let hours = h1 * 10 + h2
            let minutes = m1 * 10 + m2
            guard hours <= 23, minutes <= 59 else { return nil }
            let total = (hours * 60 + minutes) * 60
            return bytes[0] == UInt8(ascii: "-") ? -total : total
        }
        switch token.uppercased() {
        case "UTC", "GMT", "UT", "Z": return 0
        case "EST", "CDT": return -5 * 3600
        case "EDT": return -4 * 3600
        case "CST", "MDT": return -6 * 3600
        case "MST", "PDT": return -7 * 3600
        case "PST": return -8 * 3600
        case "CET": return 1 * 3600
        case "CEST": return 2 * 3600
        case "KST", "JST": return 9 * 3600
        default: return nil
        }
    }

    private static func monthNumber(_ token: Substring) -> Int? {
        guard token.utf8.count == 3 else { return nil }
        switch token.lowercased() {
        case "jan": return 1
        case "feb": return 2
        case "mar": return 3
        case "apr": return 4
        case "may": return 5
        case "jun": return 6
        case "jul": return 7
        case "aug": return 8
        case "sep": return 9
        case "oct": return 10
        case "nov": return 11
        case "dec": return 12
        default: return nil
        }
    }

    private static func parseASCIIInt(_ token: Substring) -> Int? {
        guard !token.isEmpty else { return nil }
        var value = 0
        for byte in token.utf8 {
            guard let digit = asciiDigit(byte) else { return nil }
            value = value * 10 + digit
        }
        return value
    }

    private static func asciiDigit(_ byte: UInt8) -> Int? {
        guard byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") else { return nil }
        return Int(byte - UInt8(ascii: "0"))
    }

    /// Converts a civil Gregorian date/time + offset to a `Date` using Howard Hinnant's
    /// exact days-from-civil algorithm (zero Foundation `Calendar` or `DateFormatter` work).
    private static func epochDate(
        year: Int, month: Int, day: Int,
        hour: Int, minute: Int, second: Int,
        tzOffsetSeconds: Int
    ) -> Date? {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second)
        else { return nil }
        let adjustedYear = year - (month <= 2 ? 1 : 0)
        let era = (adjustedYear >= 0 ? adjustedYear : adjustedYear - 399) / 400
        let yoe = adjustedYear - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = Int64(era) * 146_097 + Int64(doe) - 719_468
        let seconds = days * 86_400 + Int64(hour) * 3600 + Int64(minute) * 60 + Int64(second) - Int64(tzOffsetSeconds)
        return Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    // MARK: Cached DateFormatter fallbacks (rare named timezones & RFC 5322 output)

    private static let fallbackLock = NSLock()

    private static let fallbackFormatters: [DateFormatter] = [
        "EEE, d MMM yyyy HH:mm:ss Z",
        "d MMM yyyy HH:mm:ss Z",
        "EEE, d MMM yyyy HH:mm Z",
        "EEE, d MMM yyyy HH:mm:ss zzz",
        "d MMM yyyy HH:mm:ss zzz",
    ].map { format in
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    private static let internalFallbackFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return formatter
    }()

    private static let outputFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return formatter
    }()
}
