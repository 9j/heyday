import Dispatch
import Foundation
import ProtonNative

/// Dependency boundary for the embedded Go Proton client, allowing `ProtonMailService`
/// and `AccountFeature` to be tested cleanly without hitting live Proton servers.
public protocol ProtonNativeTransport: Sendable {
    func login(
        username: String,
        password: String,
        hvToken: String?,
        hvMethod: String?
    ) async throws(ProtonBridgeError) -> ProtonAuthStep

    func submit2FA(handle: UInt64, code: String) async throws(ProtonBridgeError) -> ProtonAuthStep
    func submitMailboxPassword(handle: UInt64, password: String) async throws(ProtonBridgeError) -> ProtonAuthStep
    func resume(session: ProtonSession) async throws(ProtonBridgeError) -> ProtonAuthStep
    func latestAuth(handle: UInt64) async throws(ProtonBridgeError) -> ProtonAuthTokens
    func close(handle: UInt64, logout: Bool) async

    func getLabels(handle: UInt64) async throws(ProtonBridgeError) -> [ProtonLabel]
    func createLabel(handle: UInt64, name: String, parentID: String?, isFolder: Bool) async throws(ProtonBridgeError) -> ProtonLabel
    func listMessages(
        handle: UInt64,
        labelID: String?,
        endID: String?,
        keyword: String?,
        externalID: String?,
        pageSize: Int,
        desc: Bool
    ) async throws(ProtonBridgeError) -> ProtonMessageList
    func getMessageRFC822(handle: UInt64, messageID: String) async throws(ProtonBridgeError) -> ProtonFetchedMessage
    func setRead(handle: UInt64, messageIDs: [String], read: Bool) async throws(ProtonBridgeError)
    func labelMessages(handle: UInt64, messageIDs: [String], labelID: String, add: Bool) async throws(ProtonBridgeError)
    func deleteMessages(handle: UInt64, messageIDs: [String]) async throws(ProtonBridgeError)
    func importMessage(
        handle: UInt64,
        labelIDs: [String],
        rfc822: Data,
        unread: Bool,
        fromEmail: String
    ) async throws(ProtonBridgeError) -> String
    func sendMessage(
        handle: UInt64,
        mail: OutgoingMail,
        parentID: String?,
        externalID: String
    ) async throws(ProtonBridgeError) -> String
    func pollEvents(
        handle: UInt64,
        lastEventID: String?,
        intervalMS: Int,
        maxWaitMS: Int
    ) async throws(ProtonBridgeError) -> ProtonPollResult
}

/// Live `ProtonNativeTransport` backed by `Vendor/ProtonNative.xcframework` (Go c-archive).
/// Blocking cgo calls run on a dedicated concurrent GCD queue so Swift's cooperative
/// executor is never starved.
public struct ProtonNativeBridge: ProtonNativeTransport {
    private static let workerQueue = DispatchQueue(
        label: "app.heyday.proton-native",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let hostURL: String?
    private let appVersion: String?

    public init(hostURL: String? = nil, appVersion: String? = nil) {
        self.hostURL = hostURL
        self.appVersion = appVersion
    }

    // MARK: - Auth

    public func login(
        username: String,
        password: String,
        hvToken: String? = nil,
        hvMethod: String? = nil
    ) async throws(ProtonBridgeError) -> ProtonAuthStep {
        let req = LoginReq(
            username: username,
            password: password,
            hvToken: hvToken,
            hvMethod: hvMethod,
            hostURL: hostURL,
            appVersion: appVersion
        )
        let res: LoginRes = try await callJSON(req) { json in
            json.withCString { proton_login($0) }
        }
        return try res.asAuthStep()
    }

    public func submit2FA(handle: UInt64, code: String) async throws(ProtonBridgeError) -> ProtonAuthStep {
        let res: LoginRes = try await callJSON(Submit2FAReq(code: code)) { json in
            json.withCString { proton_submit_2fa(handle, $0) }
        }
        return try res.asAuthStep()
    }

    public func submitMailboxPassword(handle: UInt64, password: String) async throws(ProtonBridgeError) -> ProtonAuthStep {
        let res: LoginRes = try await callJSON(SubmitMailboxPasswordReq(mailboxPassword: password)) { json in
            json.withCString { proton_submit_mailbox_password(handle, $0) }
        }
        return try res.asAuthStep()
    }

    public func resume(session: ProtonSession) async throws(ProtonBridgeError) -> ProtonAuthStep {
        let req = ResumeReq(
            uid: session.uid,
            accessToken: session.accessToken,
            refreshToken: session.refreshToken,
            saltedKeyPass: session.saltedKeyPass,
            hostURL: hostURL,
            appVersion: appVersion
        )
        let res: LoginRes = try await callJSON(req) { json in
            json.withCString { proton_resume($0) }
        }
        return try res.asAuthStep()
    }

    public func latestAuth(handle: UInt64) async throws(ProtonBridgeError) -> ProtonAuthTokens {
        try await callRaw {
            proton_latest_auth(handle)
        }
    }

    public func close(handle: UInt64, logout: Bool) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Self.workerQueue.async {
                if let ptr = proton_close(handle, logout ? 1 : 0) {
                    proton_free_string(ptr)
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Mail operations

    public func getLabels(handle: UInt64) async throws(ProtonBridgeError) -> [ProtonLabel] {
        try await callRaw {
            proton_get_labels(handle)
        }
    }

    public func createLabel(
        handle: UInt64,
        name: String,
        parentID: String?,
        isFolder: Bool
    ) async throws(ProtonBridgeError) -> ProtonLabel {
        try await callJSON(CreateLabelReq(name: name, parentId: parentID, isFolder: isFolder)) { json in
            json.withCString { proton_create_label(handle, $0) }
        }
    }

    public func listMessages(
        handle: UInt64,
        labelID: String?,
        endID: String?,
        keyword: String?,
        externalID: String?,
        pageSize: Int,
        desc: Bool
    ) async throws(ProtonBridgeError) -> ProtonMessageList {
        let req = ListMessagesReq(
            labelId: labelID,
            endId: endID,
            keyword: keyword,
            externalId: externalID,
            page: 0,
            pageSize: pageSize,
            desc: desc
        )
        return try await callJSON(req) { json in
            json.withCString { proton_list_messages(handle, $0) }
        }
    }

    public func getMessageRFC822(handle: UInt64, messageID: String) async throws(ProtonBridgeError) -> ProtonFetchedMessage {
        let res: GetMessageRes = try await callJSON(GetMessageReq(messageId: messageID)) { json in
            json.withCString { proton_get_message_rfc822(handle, $0) }
        }
        guard let raw = Data(base64Encoded: res.rfc822Base64) else {
            throw ProtonBridgeError(.api, "Proton bridge returned malformed RFC 822 data.")
        }
        return ProtonFetchedMessage(
            id: res.id,
            time: res.time,
            unread: res.unread,
            rfc822: raw,
            externalId: res.externalId
        )
    }

    public func setRead(handle: UInt64, messageIDs: [String], read: Bool) async throws(ProtonBridgeError) {
        let _: StatusRes = try await callJSON(SetReadReq(messageIds: messageIDs, read: read)) { json in
            json.withCString { proton_set_read(handle, $0) }
        }
    }

    public func labelMessages(handle: UInt64, messageIDs: [String], labelID: String, add: Bool) async throws(ProtonBridgeError) {
        let _: StatusRes = try await callJSON(LabelMessagesReq(messageIds: messageIDs, labelId: labelID, add: add)) { json in
            json.withCString { proton_label_messages(handle, $0) }
        }
    }

    public func deleteMessages(handle: UInt64, messageIDs: [String]) async throws(ProtonBridgeError) {
        let _: StatusRes = try await callJSON(DeleteMessagesReq(messageIds: messageIDs)) { json in
            json.withCString { proton_delete_messages(handle, $0) }
        }
    }

    public func importMessage(
        handle: UInt64,
        labelIDs: [String],
        rfc822: Data,
        unread: Bool,
        fromEmail: String
    ) async throws(ProtonBridgeError) -> String {
        let req = ImportMessageReq(
            labelIds: labelIDs,
            rfc822Base64: rfc822.base64EncodedString(),
            unread: unread,
            fromEmail: fromEmail
        )
        let res: MessageIDRes = try await callJSON(req) { json in
            json.withCString { proton_import_message(handle, $0) }
        }
        return res.messageId
    }

    public func sendMessage(
        handle: UInt64,
        mail: OutgoingMail,
        parentID: String?,
        externalID: String
    ) async throws(ProtonBridgeError) -> String {
        let attachments = mail.attachments.map { attachment in
            let filename = attachment.filename
                .replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let mimeType = attachment.mimeType.trimmingCharacters(in: .whitespacesAndNewlines)
            return SendAttachmentReq(
                filename: filename.isEmpty ? "attachment" : filename,
                mimeType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
                contentBase64: attachment.data.base64EncodedString(),
                disposition: "attachment"
            )
        }
        let req = SendMessageReq(
            from: ProtonEmailAddress(name: mail.from.name, address: mail.from.address),
            to: mail.to.map { ProtonEmailAddress(name: $0.name, address: $0.address) },
            cc: mail.cc.map { ProtonEmailAddress(name: $0.name, address: $0.address) },
            bcc: mail.bcc.map { ProtonEmailAddress(name: $0.name, address: $0.address) },
            subject: mail.subject,
            htmlBody: mail.htmlBody,
            textBody: mail.textBody,
            parentId: parentID,
            externalId: externalID,
            attachments: attachments.isEmpty ? nil : attachments
        )
        let res: MessageIDRes = try await callJSON(req) { json in
            json.withCString { proton_send_message(handle, $0) }
        }
        return res.messageId
    }

    public func pollEvents(
        handle: UInt64,
        lastEventID: String?,
        intervalMS: Int,
        maxWaitMS: Int
    ) async throws(ProtonBridgeError) -> ProtonPollResult {
        let req = PollEventsReq(lastEventId: lastEventID, intervalMs: intervalMS, maxWaitMs: maxWaitMS)
        let encoded: String
        do {
            let data = try JSONEncoder().encode(req)
            encoded = String(decoding: data, as: UTF8.self)
        } catch {
            throw ProtonBridgeError(.invalidInput, error.localizedDescription)
        }

        do {
            return try await withTaskCancellationHandler {
                try await callRaw {
                    encoded.withCString { proton_poll_events(handle, $0) }
                }
            } onCancel: {
                proton_cancel_poll(handle)
            }
        } catch let error as ProtonBridgeError {
            throw error
        } catch {
            throw ProtonBridgeError(.cancelled, error.localizedDescription)
        }
    }

    // MARK: - C ABI plumbing

    private func callJSON<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        _ request: Req,
        invoke: @escaping @Sendable (String) -> UnsafeMutablePointer<CChar>?
    ) async throws(ProtonBridgeError) -> Res {
        let encoded: String
        do {
            let data = try JSONEncoder().encode(request)
            encoded = String(decoding: data, as: UTF8.self)
        } catch {
            throw ProtonBridgeError(.invalidInput, error.localizedDescription)
        }
        return try await callRaw { invoke(encoded) }
    }

    private func callRaw<Res: Decodable & Sendable>(
        _ invoke: @escaping @Sendable () -> UnsafeMutablePointer<CChar>?
    ) async throws(ProtonBridgeError) -> Res {
        let result: Result<Res, ProtonBridgeError> = await withCheckedContinuation { continuation in
            Self.workerQueue.async {
                guard let ptr = invoke() else {
                    continuation.resume(returning: .failure(ProtonBridgeError(.api, "Empty response from ProtonNative.")))
                    return
                }
                defer { proton_free_string(ptr) }
                let raw = String(cString: ptr)
                continuation.resume(returning: Self.decodeEnvelope(raw))
            }
        }
        switch result {
        case .success(let value): return value
        case .failure(let error): throw error
        }
    }

    static func decodeEnvelope<Res: Decodable>(_ raw: String) -> Result<Res, ProtonBridgeError> {
        let data = Data(raw.utf8)
        let envelope: WireEnvelope<Res>
        do {
            envelope = try JSONDecoder().decode(WireEnvelope<Res>.self, from: data)
        } catch {
            return .failure(ProtonBridgeError(.api, "Malformed bridge response: \(error.localizedDescription)"))
        }

        if envelope.ok, let payload = envelope.data {
            return .success(payload)
        }

        guard let err = envelope.error else {
            return .failure(ProtonBridgeError(.api, "Proton request failed with no error details."))
        }

        let kind: ProtonBridgeError.Kind = switch err.kind {
        case "auth":
            .auth
        case "human_verification":
            if let hv = err.hv, !hv.token.isEmpty {
                .humanVerification(ProtonHumanVerification(methods: hv.methods, token: hv.token))
            } else {
                .auth
            }
        case "network":
            .network
        case "missing":
            .missing
        case "cancelled":
            .cancelled
        case "invalid_input":
            .invalidInput
        default:
            .api
        }

        return .failure(ProtonBridgeError(kind, err.detail, code: err.code))
    }

    // MARK: - Private wire structs

    private struct WireEnvelope<T: Decodable>: Decodable {
        let ok: Bool
        let data: T?
        let error: WireError?
    }

    private struct WireError: Decodable {
        let kind: String
        let code: Int?
        let status: Int?
        let detail: String
        let hv: WireHV?
    }

    private struct WireHV: Decodable {
        let methods: [String]
        let token: String
    }

    private struct LoginReq: Encodable {
        let username: String
        let password: String
        let hvToken: String?
        let hvMethod: String?
        let hostURL: String?
        let appVersion: String?
    }

    private struct Submit2FAReq: Encodable {
        let code: String
    }

    private struct SubmitMailboxPasswordReq: Encodable {
        let mailboxPassword: String
    }

    private struct ResumeReq: Encodable {
        let uid: String
        let accessToken: String
        let refreshToken: String
        let saltedKeyPass: String
        let hostURL: String?
        let appVersion: String?
    }

    private struct LoginRes: Decodable {
        let status: String
        let handle: UInt64
        let session: ProtonSession?

        func asAuthStep() throws(ProtonBridgeError) -> ProtonAuthStep {
            switch status {
            case "two_factor_required":
                return .twoFactorRequired(handle: handle)
            case "mailbox_password_required":
                return .mailboxPasswordRequired(handle: handle)
            case "ready":
                guard let session else {
                    throw ProtonBridgeError(.api, "Proton login completed without session details.")
                }
                return .ready(handle: handle, session: session)
            default:
                throw ProtonBridgeError(.api, "Unknown Proton login status: \(status)")
            }
        }
    }

    private struct CreateLabelReq: Encodable {
        let name: String
        let parentId: String?
        let isFolder: Bool
    }

    private struct ListMessagesReq: Encodable {
        let labelId: String?
        let endId: String?
        let keyword: String?
        let externalId: String?
        let page: Int
        let pageSize: Int
        let desc: Bool
    }

    private struct GetMessageReq: Encodable {
        let messageId: String
    }

    private struct GetMessageRes: Decodable {
        let id: String
        let time: Int64
        let unread: Bool
        let rfc822Base64: String
        let externalId: String
    }

    private struct SetReadReq: Encodable {
        let messageIds: [String]
        let read: Bool
    }

    private struct LabelMessagesReq: Encodable {
        let messageIds: [String]
        let labelId: String
        let add: Bool
    }

    private struct DeleteMessagesReq: Encodable {
        let messageIds: [String]
    }

    private struct ImportMessageReq: Encodable {
        let labelIds: [String]
        let rfc822Base64: String
        let unread: Bool
        let fromEmail: String
    }

    private struct SendAttachmentReq: Encodable {
        let filename: String
        let mimeType: String
        let contentBase64: String
        let disposition: String
    }

    private struct SendMessageReq: Encodable {
        let from: ProtonEmailAddress
        let to: [ProtonEmailAddress]
        let cc: [ProtonEmailAddress]
        let bcc: [ProtonEmailAddress]
        let subject: String
        let htmlBody: String
        let textBody: String
        let parentId: String?
        let externalId: String
        let attachments: [SendAttachmentReq]?
    }

    private struct PollEventsReq: Encodable {
        let lastEventId: String?
        let intervalMs: Int
        let maxWaitMs: Int
    }

    private struct MessageIDRes: Decodable {
        let messageId: String
    }

    private struct StatusRes: Decodable {}
}
