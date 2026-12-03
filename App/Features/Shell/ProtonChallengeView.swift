import HeydayKit
import SwiftUI
import WebKit

/// Interactive challenge view for multi-step Proton Mail direct sign-in:
/// 2FA authenticator code, Two-Password Mode mailbox password, or Proton's
/// official human verification page (presented directly in-app for the user).
struct ProtonChallengeView: View {
    let account: MailAccount
    let challenge: ProtonAuthChallenge
    let problem: String?
    let isSubmitting: Bool
    let onSubmit2FA: (String) -> Void
    let onSubmitMailboxPassword: (String) -> Void
    let onCompleteHumanVerification: (String, String) -> Void
    let onCancel: () -> Void

    @State private var code = ""
    @State private var mailboxPassword = ""
    @FocusState private var isFieldFocused: Bool

    var body: some View {
        Group {
            switch challenge {
            case .twoFactor:
                twoFactorView
            case .mailboxPassword:
                mailboxPasswordView
            case .humanVerification(let hv):
                humanVerificationView(hv)
            }
        }
        .onAppear {
            isFieldFocused = true
        }
    }

    private var twoFactorView: some View {
        Form {
            Section {
                TextField("6-digit code", text: $code, prompt: Text("123456"))
                    .focused($isFieldFocused)
                    .disabled(isSubmitting)
                    #if !os(macOS)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    #else
                    .textContentType(.oneTimeCode)
                    #endif
                    .onSubmit {
                        if !isSubmitting { onSubmit2FA(code) }
                    }
            } header: {
                challengeHeader(
                    icon: "lock.shield",
                    title: "Two-Factor Authentication",
                    subtitle: "Enter the 6-digit verification code from your authenticator app for \(account.sender.address)."
                )
            }

            if let problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 520)
        .safeAreaInset(edge: .bottom) {
            actionBar(primaryTitle: isSubmitting ? "Verifying…" : "Verify") {
                onSubmit2FA(code)
            }
        }
    }

    private var mailboxPasswordView: some View {
        Form {
            Section {
                SecureField("Mailbox password", text: $mailboxPassword, prompt: Text("Second password"))
                    .focused($isFieldFocused)
                    .disabled(isSubmitting)
                    .onSubmit {
                        if !isSubmitting { onSubmitMailboxPassword(mailboxPassword) }
                    }
            } header: {
                challengeHeader(
                    icon: "key.fill",
                    title: "Unlock Your Mailbox",
                    subtitle: "This Proton account uses Two-Password Mode. Enter your mailbox password to decrypt your OpenPGP keys locally."
                )
            }

            if let problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .frame(maxWidth: 520)
        .safeAreaInset(edge: .bottom) {
            actionBar(primaryTitle: isSubmitting ? "Unlocking…" : "Unlock") {
                onSubmitMailboxPassword(mailboxPassword)
            }
        }
    }

    private func humanVerificationView(_ hv: ProtonHumanVerification) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "person.badge.shield.checkmark")
                    .font(.title3)
                    .foregroundStyle(HeydayTheme.rose)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Human Verification Required")
                        .font(.headline)
                    Text("Complete Proton Mail’s verification below to continue signing in.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", action: onCancel)
                    .disabled(isSubmitting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 8)
            }

            Divider()

            ZStack {
                ProtonVerificationWebView(
                    url: hv.verificationURL,
                    onComplete: { token, method in
                        onCompleteHumanVerification(token, method)
                    },
                    onClose: onCancel
                )
                if isSubmitting {
                    Color.black.opacity(0.15)
                    WaitingIndicator(label: "Finishing sign-in…")
                        .padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 540)
        #endif
    }

    private func challengeHeader(icon: String, title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.title2)
                    .foregroundStyle(HeydayTheme.rose)
                Text(title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .textCase(nil)
        .padding(.bottom, 6)
    }

    private func actionBar(primaryTitle: String, onPrimary: @escaping () -> Void) -> some View {
        HStack {
            Button("Back", action: onCancel)
                .disabled(isSubmitting)
            Spacer()
            if isSubmitting {
                ProgressView()
                    .controlSize(.small)
                    .padding(.trailing, 4)
            }
            Button(primaryTitle, action: onPrimary)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isSubmitting)
        }
        .controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        #if !os(macOS)
        .background(.bar)
        #endif
    }
}

// MARK: - Cross-platform WKWebView hosting Proton's official verify.proton.me page

#if os(macOS)
private struct ProtonVerificationWebView: NSViewRepresentable {
    let url: URL
    let onComplete: (String, String) -> Void
    let onClose: () -> Void

    func makeCoordinator() -> ProtonHVWebCoordinator {
        ProtonHVWebCoordinator(onComplete: onComplete, onClose: onClose)
    }

    func makeNSView(context: Context) -> WKWebView {
        context.coordinator.makeWebView(loading: url)
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct ProtonVerificationWebView: UIViewRepresentable {
    let url: URL
    let onComplete: (String, String) -> Void
    let onClose: () -> Void

    func makeCoordinator() -> ProtonHVWebCoordinator {
        ProtonHVWebCoordinator(onComplete: onComplete, onClose: onClose)
    }

    func makeUIView(context: Context) -> WKWebView {
        context.coordinator.makeWebView(loading: url)
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif

@MainActor
private final class ProtonHVWebCoordinator: NSObject, WKScriptMessageHandler {
    private let onComplete: (String, String) -> Void
    private let onClose: () -> Void
    private var didFinish = false

    init(onComplete: @escaping (String, String) -> Void, onClose: @escaping () -> Void) {
        self.onComplete = onComplete
        self.onClose = onClose
    }

    func makeWebView(loading url: URL) -> WKWebView {
        let controller = WKUserContentController()
        // On iOS WKWebView, verify.proton.me broadcasts JSON strings to `webkit.messageHandlers.iOS`.
        // On macOS WKWebView, it posts JSON strings to `window.parent.postMessage`, which we bridge
        // from the main frame only (`forMainFrameOnly: true`).
        controller.add(self, name: "iOS")
        controller.add(self, name: "heydayHV")

        let bridgeScript = WKUserScript(
            source: """
            window.addEventListener("message", function(event) {
                if (!event || !event.data) { return; }
                try {
                    window.webkit.messageHandlers.heydayHV.postMessage(event.data);
                } catch (_) {}
            }, false);
            """,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        controller.addUserScript(bridgeScript)

        let config = WKWebViewConfiguration()
        config.userContentController = controller
        config.websiteDataStore = .nonPersistent()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.load(URLRequest(url: url))
        return webView
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard !didFinish else { return }
        let parsed: ProtonVerificationMessage? = if let str = message.body as? String {
            ProtonVerificationMessage.parse(jsonString: str)
        } else if let dict = message.body as? [String: Any] {
            ProtonVerificationMessage.parse(dictionary: dict)
        } else {
            nil
        }

        switch parsed {
        case .success(let token, let method):
            didFinish = true
            onComplete(token, method)
        case .closed:
            didFinish = true
            onClose()
        case nil:
            break
        }
    }
}
