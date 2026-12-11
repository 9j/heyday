import Foundation

/// An email ready to be sent.
public struct OutgoingMail: Equatable, Sendable {
    /// Conservative total attachment limit matching Proton Mail and major SMTP providers (25 MB).
    public static let maxTotalAttachmentBytes = 25 * 1024 * 1024

    public var from: EmailAddress
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var textBody: String
    public var htmlBody: String
    public var attachments: [Attachment]
    /// The message this one answers, and the conversation before it, so mail clients
    /// keep the reply in its thread.
    public var inReplyTo: String?
    public var references: [String]

    public init(
        from: EmailAddress,
        to: [EmailAddress],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        subject: String,
        textBody: String,
        htmlBody: String,
        attachments: [Attachment] = [],
        inReplyTo: String? = nil,
        references: [String] = []
    ) {
        self.from = from
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.attachments = attachments
        self.inReplyTo = inReplyTo
        self.references = references
    }

    /// Everyone the SMTP server must deliver to, blind copies included.
    public var recipients: [EmailAddress] { to + cc + bcc }

    /// The message as it goes over the wire: headers, then the body as both plain
    /// text and HTML, plus any attachments wrapped in `multipart/mixed`. Blind-copy
    /// recipients are deliberately absent from the headers.
    public func rfc5322(messageID: String, date: Date) -> Data {
        let token = messageID.filter { $0.isLetter || $0.isNumber }.prefix(24)
        let altBoundary = "heyday-\(token)"
        var headers = [
            "From: \(Self.header(from))",
            "To: \(to.map(Self.header).joined(separator: ", "))",
        ]
        if !cc.isEmpty { headers.append("Cc: \(cc.map(Self.header).joined(separator: ", "))") }
        headers += [
            "Subject: \(EncodedWord.encode(subject))",
            "Date: \(MailDate.format(date))",
            "Message-ID: \(messageID)",
        ]
        if let inReplyTo { headers.append("In-Reply-To: \(inReplyTo)") }
        if !references.isEmpty { headers.append("References: \(references.joined(separator: " "))") }
        headers.append("MIME-Version: 1.0")

        func textPart(_ type: String, _ content: String) -> String {
            """
            --\(altBoundary)\r
            Content-Type: \(type); charset=utf-8\r
            Content-Transfer-Encoding: base64\r
            \r
            \(TransferEncoding.encodeBase64(Data(content.utf8)))\r

            """
        }
        let alternativeBody = textPart("text/plain", textBody) + textPart("text/html", htmlBody) + "--\(altBoundary)--\r\n"

        if attachments.isEmpty {
            headers.append("Content-Type: multipart/alternative; boundary=\"\(altBoundary)\"")
            return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + alternativeBody).utf8)
        }

        let mixedBoundary = "heyday-mixed-\(token)"
        headers.append("Content-Type: multipart/mixed; boundary=\"\(mixedBoundary)\"")

        var body = """
        --\(mixedBoundary)\r
        Content-Type: multipart/alternative; boundary="\(altBoundary)"\r
        \r
        \(alternativeBody)
        """
        for attachment in attachments {
            let mimeType = Self.sanitizedMIMEType(attachment.mimeType)
            let cleanName = Self.sanitizedFilename(attachment.filename)
            let nameParams = Self.filenameParameters(key: "name", filename: cleanName)
            let dispositionParams = Self.filenameParameters(key: "filename", filename: cleanName)
            body += """
            --\(mixedBoundary)\r
            Content-Type: \(mimeType); \(nameParams)\r
            Content-Disposition: attachment; \(dispositionParams)\r
            Content-Transfer-Encoding: base64\r
            \r
            \(TransferEncoding.encodeBase64(attachment.data))\r

            """
        }
        body += "--\(mixedBoundary)--\r\n"
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    private static func sanitizedMIMEType(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: ";", with: "")
        return trimmed.contains("/") ? trimmed : "application/octet-stream"
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    /// Formats `key="..."` plus RFC 2231 `key*=UTF-8''...` when the filename contains non-ASCII characters.
    private static func filenameParameters(key: String, filename: String) -> String {
        if filename.allSatisfy({ $0.isASCII && $0 != "\"" && $0 != "\\" }) {
            return "\(key)=\"\(filename)\""
        }
        let encodedWord = EncodedWord.encode(filename)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let rfc2231 = percentEncodeRFC2231(filename)
        return "\(key)=\"\(encodedWord)\"; \(key)*=UTF-8''\(rfc2231)"
    }

    private static func percentEncodeRFC2231(_ value: String) -> String {
        var result = ""
        for byte in value.utf8 {
            let isUnreserved = (byte >= 0x30 && byte <= 0x39)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x2D || byte == 0x2E || byte == 0x5F
            if isUnreserved {
                result.append(Character(UnicodeScalar(byte)))
            } else {
                result.append(String(format: "%%%02X", byte))
            }
        }
        return result
    }

    /// `<random@sender-domain>`, unique to one message.
    public static func newMessageID(for sender: EmailAddress, uuid: UUID = UUID()) -> String {
        let domain = sender.address.split(separator: "@").last.map(String.init) ?? "localhost"
        return "<\(uuid.uuidString.lowercased())@\(domain)>"
    }

    private static func header(_ address: EmailAddress) -> String {
        guard !address.name.isEmpty else { return address.address }
        let name = address.name.allSatisfy(\.isASCII)
            ? "\"\(address.name.replacingOccurrences(of: "\"", with: "\\\""))\""
            : EncodedWord.encode(address.name)
        return "\(name) <\(address.address)>"
    }
}

/// Sends one message through an SMTP server.
enum SMTPClient {
    static func send(
        _ message: Data,
        from sender: String,
        to recipients: [String],
        via endpoint: ServerEndpoint,
        username: String,
        password: String,
        using connector: any ByteStreamConnector
    ) async throws(MailError) {
        try await send(
            message,
            from: sender,
            to: recipients,
            via: endpoint,
            username: username,
            credential: .password(password),
            using: connector
        )
    }

    static func send(
        _ message: Data,
        from sender: String,
        to recipients: [String],
        via endpoint: ServerEndpoint,
        username: String,
        credential: MailCredential,
        using connector: any ByteStreamConnector
    ) async throws(MailError) {
        let stream: any ByteStream
        do {
            stream = try await connector.connect(to: endpoint)
        } catch {
            throw MailError(.unreachable, error.message)
        }
        defer { stream.close() }
        let reader = BufferedReader(stream: stream)

        func readReply(afterSending command: String?) async throws(MailError) -> (code: Int, line: String) {
            do {
                if let command {
                    try await stream.write(Data("\(command)\r\n".utf8))
                }
                // A reply is one or more lines; the last has a space after the code.
                var line: String
                repeat {
                    line = String(decoding: try await reader.line(timeout: 60), as: UTF8.self)
                } while line.count > 3 && line[line.index(line.startIndex, offsetBy: 3)] == "-"
                guard let code = Int(line.prefix(3)) else { throw MailError(.garbled, line) }
                return (code, line)
            } catch let error as StreamError {
                throw MailError(.unreachable, error.message)
            } catch let error as MailError {
                throw error
            } catch {
                throw MailError(.garbled, String(describing: error))
            }
        }

        func expect(_ accepted: Set<Int>, afterSending command: String?) async throws(MailError) {
            let reply = try await readReply(afterSending: command)
            guard accepted.contains(reply.code) else { throw MailError(.refused, reply.line) }
        }

        try await expect([220], afterSending: nil)
        try await expect([250], afterSending: "EHLO localhost")
        if endpoint.security == .startTLS {
            try await expect([220], afterSending: "STARTTLS")
            do {
                try await stream.startTLS()
            } catch {
                throw MailError(.unreachable, error.message)
            }
            await reader.discardBuffer()
            try await expect([250], afterSending: "EHLO localhost")
        }
        switch credential {
        case .password(let password):
            let credentials = Data("\u{0}\(username)\u{0}\(password)".utf8).base64EncodedString()
            do {
                try await expect([235], afterSending: "AUTH PLAIN \(credentials)")
            } catch {
                // Servers disagree on the code for a bad login (535, 534, 454…); whatever
                // refusal answers AUTH is one.
                throw error.kind == .refused ? MailError(.loginRefused, error.detail) : error
            }
        case .xoauth2:
            guard let initial = credential.xoauth2SASLResponse(username: username) else {
                throw MailError(.notConfigured, "Missing XOAUTH2 token")
            }
            let reply = try await readReply(afterSending: "AUTH XOAUTH2 \(initial)")
            if reply.code == 334 {
                let challenge = reply.line.count > 4 ? String(reply.line.dropFirst(4)) : ""
                let challengeDetail = MailCredential.decodeXOAuth2ErrorChallenge(challenge)
                let finalReply = try? await readReply(afterSending: "")
                let detail = [challengeDetail, finalReply?.line].compactMap { $0 }.joined(separator: " — ")
                throw MailError(.loginRefused, detail)
            }
            guard reply.code == 235 else {
                throw MailError(.loginRefused, reply.line)
            }
        }
        try await expect([250], afterSending: "MAIL FROM:<\(sender)>")
        for recipient in recipients {
            try await expect([250, 251], afterSending: "RCPT TO:<\(recipient)>")
        }
        try await expect([354], afterSending: "DATA")
        do {
            try await stream.write(dotStuffed(message) + Data("\r\n.\r\n".utf8))
        } catch {
            throw MailError(.unreachable, error.message)
        }
        try await expect([250], afterSending: nil)
        // The message is accepted; a failed goodbye changes nothing.
        try? await expect([221], afterSending: "QUIT")
    }

    /// A line that is a lone "." ends the message, so lines that start with one get a second.
    static func dotStuffed(_ message: Data) -> Data {
        let text = String(decoding: message, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n").map { $0.hasPrefix(".") ? "." + $0 : $0 }
        var stuffed = lines.joined(separator: "\r\n")
        // The caller adds the terminating line; "\r\n" is a single Character in Swift.
        while stuffed.hasSuffix("\r\n") { stuffed.removeLast() }
        return Data(stuffed.utf8)
    }
}
