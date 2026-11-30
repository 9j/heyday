import Foundation
import Testing
@testable import HeydayKit

@Suite struct MailExportTests {
    private func summary(
        uid: UInt32 = 1,
        subject: String = "",
        from: EmailAddress? = nil,
        to: [EmailAddress] = [],
        cc: [EmailAddress] = [],
        date: Date? = nil
    ) -> MessageSummary {
        MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: uid),
            from: from,
            to: to,
            cc: cc,
            subject: subject,
            date: date
        )
    }

    @Test func emlFilenameUsesSanitizedSubjectWithFallbacks() {
        #expect(MailExport.emlFilename(for: summary(subject: "Q4 Launch / Roadmap: Final?")) == "Q4 Launch - Roadmap- Final.eml")
        #expect(MailExport.emlFilename(for: summary(subject: "  report.eml  ")) == "report.eml")
        #expect(MailExport.emlFilename(for: summary(subject: "   ", from: EmailAddress(name: "Alice Kim", address: "alice@example.com"))) == "Alice Kim.eml")
        #expect(MailExport.emlFilename(for: summary(subject: "///...")) == "Message.eml")
        #expect(MailExport.emlFilename(for: summary(subject: "회의록 안내")) == "회의록 안내.eml")

        let longSubject = String(repeating: "a", count: 140)
        let filename = MailExport.emlFilename(for: summary(subject: longSubject))
        #expect(filename.hasSuffix(".eml"))
        #expect(filename.count <= 84)
    }

    @Test func numberedEmlFilenameSortsChronologicallyAndDistinguishesSenders() {
        let first = summary(uid: 1, subject: "Re: Dinner", from: EmailAddress(name: "Alice", address: "alice@example.com"))
        let second = summary(uid: 2, subject: "Re: Dinner", from: EmailAddress(name: "Bob", address: "bob@example.com"))

        #expect(MailExport.numberedEmlFilename(index: 0, total: 2, for: first) == "01 - Re- Dinner - Alice.eml")
        #expect(MailExport.numberedEmlFilename(index: 1, total: 2, for: second) == "02 - Re- Dinner - Bob.eml")
        #expect(MailExport.numberedEmlFilename(index: 9, total: 120, for: first).hasPrefix("010 - "))
    }

    @Test func printJobTitleDistinguishesSingleMessageAndThread() {
        #expect(MailExport.printJobTitle(subject: "Invoice #42", messageCount: 1) == "Invoice #42")
        #expect(MailExport.printJobTitle(subject: "Invoice #42", messageCount: 4) == "Invoice #42 (4 messages)")
        #expect(MailExport.printJobTitle(subject: "   ", messageCount: 1) == "(No Subject)")
    }

    @Test func imapMessagesFetchPreservesExactRawRFC5322Bytes() async throws {
        let rawEmail = """
        From: Alice <alice@example.com>\r
        To: Bob <bob@example.com>\r
        Subject: Exact Original\r
        Message-ID: <orig-1@example.com>\r
        Content-Type: text/plain; charset=utf-8\r
        \r
        Hello exact raw bytes!\r
        """
        let rawData = Data(rawEmail.utf8)
        let server = ScriptedServer(greeting: "* OK ready\r\n", [
            ("LOGIN", "{tag} OK\r\n"),
            ("CAPABILITY", "* CAPABILITY IMAP4rev1\r\n{tag} OK\r\n"),
            ("EXAMINE", "* 1 EXISTS\r\n{tag} OK\r\n"),
            ("UID FETCH 7 (UID FLAGS INTERNALDATE BODY.PEEK[])", "* 1 FETCH (UID 7 FLAGS (\\Seen) BODY[] {\(rawData.count)}\r\n\(rawEmail))\r\n{tag} OK\r\n"),
        ])
        let account = MailAccount(
            sender: EmailAddress(name: "Bob", address: "bob@example.com"),
            username: "bob@example.com",
            imap: ServerEndpoint(host: "127.0.0.1", port: 1143, security: .none),
            smtp: ServerEndpoint(host: "127.0.0.1", port: 1025, security: .none),
            serverSavesSentMail: true
        )
        let service = IMAPMailService(account: account, password: "pw", connector: server)

        let messages = try await service.messages([MessageSummary.ID(mailbox: "INBOX", uid: 7)])
        #expect(messages.count == 1)
        #expect(messages[0].raw == rawData)
        #expect(messages[0].summary.subject == "Exact Original")
    }
}

@Suite struct MailPrintDocumentTests {
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let posix = Locale(identifier: "en_US_POSIX")

    @Test func protectedBodyHtmlForPrintingInlinesLoadedImagesAndReplacesUnfetchedPlaceholders() {
        let rawHTML = """
        <p>Before</p>
        <img src="https://cdn.example.com/logo.png" alt="Logo" width="120" height="40">
        <img src="https://cdn.example.com/private.png?uid=999" alt="Secret chart">
        <img src="https://acme.us1.list-manage.com/track/open.php?u=1&id=2&e=3" width="1" height="1">
        """
        let protected = MailBodyProtector.protect(rawHTML)
        #expect(protected.images.count == 2)

        let png = RemoteImage(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
        let printable = protected.htmlForPrinting(loadedImages: [0: png])

        #expect(printable.contains("data:image/png;base64,iVBORw=="))
        #expect(printable.contains("[Image held back: Secret chart]"))
        #expect(!printable.contains("Show image"))
        #expect(!printable.contains("Loading…"))
        #expect(!printable.contains("list-manage.com"))
    }

    @Test func singleMessagePrintDocumentIncludesMetadataAttachmentsAndStrictCSP() {
        let summary = MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: 10),
            from: EmailAddress(name: "Alice <Admin>", address: "alice@example.com"),
            to: [EmailAddress(name: "Bob", address: "bob@example.com")],
            cc: [EmailAddress(name: "Carol", address: "carol@example.com")],
            subject: "Quarterly <Review>",
            date: Date(timeIntervalSince1970: 1_764_000_000)
        )
        let attachment = Attachment(id: 0, filename: "Q4 & <Summary>.pdf", mimeType: "application/pdf", data: Data(repeating: 0, count: 2048))
        let doc = MailPrintDocument.render(
            subject: summary.subject,
            messages: [MailPrintMessage(summary: summary, bodyHTML: "<p>Looks great!</p>", attachments: [attachment])],
            locale: posix,
            timeZone: utc
        )

        #expect(!doc.allowsRemoteResources)
        #expect(doc.jobTitle == "Quarterly <Review>")
        #expect(doc.html.contains("img-src data:;"))
        #expect(doc.html.contains("Quarterly &lt;Review&gt;"))
        #expect(doc.html.contains("Alice &lt;Admin&gt;"))
        #expect(doc.html.contains("bob@example.com"))
        #expect(doc.html.contains("carol@example.com"))
        #expect(doc.html.contains("Looks great!"))
        #expect(doc.html.contains("1 Attachment"))
        #expect(doc.html.contains("Q4 &amp; &lt;Summary&gt;.pdf"))
        #expect(!doc.html.contains("<div class=\"heyday-print-subtitle\""))
        #expect(!doc.html.contains("1 / 1"))
    }

    @Test func multiMessageThreadPrintDocumentOrdersMessagesSeparatelyAndIsolatesCSS() {
        let firstSummary = MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: 1),
            from: EmailAddress(name: "Alice", address: "alice@example.com"),
            to: [EmailAddress(name: "Bob", address: "bob@example.com")],
            subject: "Project Plan",
            date: Date(timeIntervalSince1970: 1_764_000_000)
        )
        let secondSummary = MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: 2),
            from: EmailAddress(name: "Bob", address: "bob@example.com"),
            to: [EmailAddress(name: "Alice", address: "alice@example.com")],
            subject: "Re: Project Plan",
            date: Date(timeIntervalSince1970: 1_764_003_600)
        )
        let thirdSummary = MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: 3),
            from: EmailAddress(name: "Carol", address: "carol@example.com"),
            to: [EmailAddress(name: "Alice", address: "alice@example.com")],
            subject: "Updated Timeline",
            date: Date(timeIntervalSince1970: 1_764_007_200)
        )

        let firstHTML = """
        <!doctype html>
        <html>
        <head>
          <title>Ignore Me</title>
          <style>
            @page { margin: 0; }
            @import url("https://evil.example/x.css");
            body { color: #111; }
            .callout { font-weight: bold; }
            @media print { p { font-size: 12pt; } }
          </style>
        </head>
        <body><p class="callout">İstanbul plan ready</p><script>alert(1)</script></body>
        </html>
        """
        let secondHTML = "<html><body><style>p { color: blue; }</style><p>Sounds good!</p></body></html>"
        let thirdHTML = "<p>Moved to Friday.</p>"

        let doc = MailPrintDocument.render(
            subject: "Project Plan",
            messages: [
                MailPrintMessage(summary: firstSummary, bodyHTML: firstHTML),
                MailPrintMessage(summary: secondSummary, bodyHTML: secondHTML),
                MailPrintMessage(summary: thirdSummary, bodyHTML: thirdHTML),
            ],
            locale: posix,
            timeZone: utc
        )

        #expect(doc.jobTitle == "Project Plan (3 messages)")
        #expect(doc.html.contains("3 messages"))
        #expect(doc.html.contains("1 / 3"))
        #expect(doc.html.contains("2 / 3"))
        #expect(doc.html.contains("3 / 3"))

        // Message order is preserved oldest-first.
        let firstIndex = doc.html.range(of: "İstanbul plan ready")?.lowerBound
        let secondIndex = doc.html.range(of: "Sounds good!")?.lowerBound
        let thirdIndex = doc.html.range(of: "Moved to Friday.")?.lowerBound
        #expect(firstIndex != nil && secondIndex != nil && thirdIndex != nil)
        #expect(firstIndex! < secondIndex! && secondIndex! < thirdIndex!)

        // Ordinary "Re: Project Plan" is not repeated in message 2's metadata, while renamed subject is shown.
        #expect(!doc.html.contains("<dd>Re: Project Plan</dd>"))
        #expect(doc.html.contains("<dd>Updated Timeline</dd>"))

        // Scripts, @import, email @page rules, and nested <body> wrappers are stripped; styles are scoped per message.
        #expect(!doc.html.contains("alert(1)"))
        #expect(!doc.html.contains("evil.example"))
        #expect(!doc.html.contains("Ignore Me"))
        #expect(doc.html.contains("#heyday-print-msg-0 { color: #111; }"))
        #expect(doc.html.contains("#heyday-print-msg-0 .callout { font-weight: bold; }"))
        #expect(doc.html.contains("#heyday-print-msg-0 p { font-size: 12pt; }"))
        #expect(doc.html.contains("#heyday-print-msg-1 p { color: blue; }"))
    }

    @Test func shownAsSentRelaxesCSPForPrintedDocument() {
        let summary = MessageSummary(
            id: MessageSummary.ID(mailbox: "INBOX", uid: 1),
            subject: "Newsletter"
        )
        let doc = MailPrintDocument.render(
            subject: "Newsletter",
            messages: [MailPrintMessage(summary: summary, bodyHTML: "<img src=\"https://example.com/a.jpg\">", isShownAsSent: true)],
            locale: posix,
            timeZone: utc
        )

        #expect(doc.allowsRemoteResources)
        #expect(doc.html.contains("img-src data: https:;"))
    }
}
