import HeydayKit
import SwiftUI

/// The main window's content: switches cleanly between any configured account,
/// full-window onboarding when none exist, and a modal Add Account sheet.
struct RootView: View {
    let services: AppServices
    @State private var offlineSetAsideAccount: MailAccount?

    private var activeSlot: AccountSlot? { services.activeSlot }

    var body: some View {
        Group {
            if !services.hasRestored {
                WaitingIndicator()
            } else if let slot = activeSlot {
                activeSlotView(slot)
            } else if let onboarding = services.onboardingSession {
                AccountSetupFlowView(store: onboarding, services: services, showsCancel: false)
            } else {
                WaitingIndicator()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motion(Motion.layout, value: stage)
        .task {
            services.restoreIfNeeded()
        }
        // Coming back to the app refreshes and syncs every connected account.
        .onReceive(NotificationCenter.default.publisher(for: .appBecameActive)) { _ in
            #if os(iOS)
            BackgroundSyncManager.shared.handleBecameActive()
            #endif
            services.cameToTheFront()
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .appEnteredBackground)) { _ in
            BackgroundSyncManager.shared.handleEnterBackground(services: services)
        }
        #endif
        .announcesNewMail(services: services)
        .publishesWidgetSnapshot(services: services)
        .sheet(isPresented: Binding(
            get: { services.addingSession != nil },
            set: { if !$0 { services.dismissAddingAccount() } }
        )) {
            if let adding = services.addingSession {
                AddAccountSheet(store: adding, services: services)
            }
        }
        #if os(macOS)
        .sheet(item: $offlineSetAsideAccount) { account in
            offlineSetAsideModal(for: account)
                .frame(minWidth: 820, idealWidth: 980, minHeight: 560, idealHeight: 680)
        }
        #else
        .fullScreenCover(item: $offlineSetAsideAccount) { account in
            offlineSetAsideModal(for: account)
        }
        #endif
    }

    private func offlineSetAsideModal(for account: MailAccount) -> some View {
        OfflineSetAsideView(
            account: account,
            store: services.offlineSetAsideStore(for: account),
            onReconnect: {
                let targetID = account.id
                offlineSetAsideAccount = nil
                if let slot = services.slot(for: targetID) {
                    slot.session.send(.retryRequested)
                }
            },
            onClose: {
                offlineSetAsideAccount = nil
            }
        )
    }

    @ViewBuilder
    private func activeSlotView(_ slot: AccountSlot) -> some View {
        switch slot.session.state {
        case .restoring:
            statusScreen(slot: slot) {
                WaitingIndicator(label: "Opening \(slot.account.sender.address)…")
            }
        case .settingUp(let setup, let problem):
            AccountSetupView(
                setup: setup,
                problem: problem,
                onChange: { slot.session.send(.setupChanged($0)) },
                onAutoconfig: { domain in slot.session.send(.autoconfigRequested(domain: domain)) },
                onConnect: { slot.session.send(.connectRequested) }
            )
        case .authorizing(let account, _):
            statusScreen(slot: slot) {
                VStack(spacing: 14) {
                    WaitingIndicator(label: Self.authorizingLabel(for: account))
                    Button("Cancel") {
                        services.cancelOAuthSignIn(for: slot.session)
                    }
                    .controlSize(.regular)
                }
            }
        case .protonChallenging(let account, _, let challenge, let problem):
            statusScreen(slot: slot) {
                ProtonChallengeView(
                    account: account,
                    challenge: challenge,
                    problem: problem,
                    isSubmitting: false,
                    onSubmit2FA: { slot.session.send(.proton2FASubmitted(code: $0)) },
                    onSubmitMailboxPassword: { slot.session.send(.protonMailboxPasswordSubmitted(password: $0)) },
                    onCompleteHumanVerification: { token, method in
                        slot.session.send(.protonHumanVerificationCompleted(token: token, method: method))
                    },
                    onCancel: { slot.session.send(.protonChallengeCancelled) }
                )
            }
        case .protonSubmittingChallenge(let account, _, let challenge):
            statusScreen(slot: slot) {
                ProtonChallengeView(
                    account: account,
                    challenge: challenge,
                    problem: nil,
                    isSubmitting: true,
                    onSubmit2FA: { _ in },
                    onSubmitMailboxPassword: { _ in },
                    onCompleteHumanVerification: { _, _ in },
                    onCancel: { slot.session.send(.protonChallengeCancelled) }
                )
            }
        case .connecting(let account, _):
            let savedOfflineCount = services.offlineSetAsideCount(for: account)
            statusScreen(slot: slot) {
                VStack(spacing: 16) {
                    WaitingIndicator(label: Self.connectingLabel(for: account))
                    if savedOfflineCount > 0 {
                        Button {
                            offlineSetAsideAccount = account
                        } label: {
                            Label(Self.offlineSetAsideButtonLabel(count: savedOfflineCount), systemImage: "pin.fill")
                        }
                        .buttonStyle(.bordered)
                        .tint(HeydayTheme.coral)
                    }
                }
            }
        case .unavailable(let account, let error):
            let savedOfflineCount = services.offlineSetAsideCount(for: account)
            statusScreen(slot: slot) {
                ContentUnavailableView {
                    Label("Can’t Connect", systemImage: "wifi.exclamationmark")
                } description: {
                    Text(error.userMessage)
                    Text(Self.accountTargetSummary(for: account))
                } actions: {
                    if savedOfflineCount > 0 {
                        Button {
                            offlineSetAsideAccount = account
                        } label: {
                            Label(Self.offlineSetAsideButtonLabel(count: savedOfflineCount), systemImage: "pin.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(HeydayTheme.coral)
                    }
                    let canReauthorize = account.authMethod.isOAuth2 || account.authMethod.isProtonNative
                    if canReauthorize, error.kind == .loginRefused {
                        Button("Sign In Again") { slot.session.send(.reauthorizeRequested) }
                            .buttonStyle(.borderedProminent)
                        Button("Try Again") { slot.session.send(.retryRequested) }
                    } else if savedOfflineCount > 0 {
                        Button("Try Again") { slot.session.send(.retryRequested) }
                        if canReauthorize {
                            Button("Sign In Again") { slot.session.send(.reauthorizeRequested) }
                        }
                    } else {
                        Button("Try Again") { slot.session.send(.retryRequested) }
                            .buttonStyle(.borderedProminent)
                        if canReauthorize {
                            Button("Sign In Again") { slot.session.send(.reauthorizeRequested) }
                        }
                    }
                    Button(services.slots.count > 1 ? "Remove Account" : "Use a Different Account", role: .destructive) {
                        services.removeAccount(slot.id)
                    }
                }
            }
        case .ready:
            if let workspace = slot.workspace {
                MainView(workspace: workspace, services: services)
                    .id(slot.id)
                    .transition(.opacity)
            } else {
                WaitingIndicator()
            }
        }
    }

    /// Keeps a quick account switcher accessible when one of several accounts is
    /// offline, connecting, or awaiting re-authentication.
    @ViewBuilder
    private func statusScreen<Content: View>(slot: AccountSlot, @ViewBuilder content: () -> Content) -> some View {
        ZStack(alignment: .topTrailing) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if services.slots.count > 1 {
                Menu {
                    ForEach(services.slots) { candidate in
                        Button {
                            services.selectAccount(candidate.id)
                        } label: {
                            HStack {
                                Text(candidate.account.sender.address)
                                if candidate.id == slot.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Add Account…", systemImage: "plus") {
                        services.beginAddingAccount()
                    }
                } label: {
                    Label(slot.account.sender.address, systemImage: "person.crop.circle")
                        .font(.subheadline)
                }
                .padding(16)
            }
        }
        .transition(.opacity)
    }

    static func authorizingLabel(for account: MailAccount) -> String {
        let providerName = account.authMethod.oauthConfig?.provider.displayName ?? "your provider"
        return "Finish signing in to \(providerName) in your browser…"
    }

    static func connectingLabel(for account: MailAccount) -> String {
        if account.authMethod.isProtonNative {
            return "Signing in to Proton Mail…"
        }
        return "Connecting to \(account.imap.host)…"
    }

    static func accountTargetSummary(for account: MailAccount) -> String {
        if account.authMethod.isProtonNative {
            return "\(account.sender.address) · Proton Mail (Direct)"
        }
        return "\(account.sender.address) on \(account.imap.host):\(String(account.imap.port))"
    }

    static func offlineSetAsideButtonLabel(count: Int) -> String {
        "Open Set Aside Offline (\(count))"
    }

    private var stage: String {
        guard services.hasRestored else { return "restoring" }
        guard let slot = activeSlot else { return "onboarding" }
        let phase = switch slot.session.state {
        case .restoring: "restoring"
        case .settingUp: "setup"
        case .authorizing: "authorizing"
        case .protonChallenging, .protonSubmittingChallenge: "protonChallenge"
        case .connecting: "connecting"
        case .unavailable: "unavailable"
        case .ready: slot.workspace == nil ? "opening" : "ready"
        }
        return "\(slot.id):\(phase)"
    }
}

/// Modal sheet for adding a second (or subsequent) account without disturbing the active one.
private struct AddAccountSheet: View {
    let store: Store<AccountFeature>
    let services: AppServices

    var body: some View {
        NavigationStack {
            AccountSetupFlowView(store: store, services: services, showsCancel: true)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") {
                            services.dismissAddingAccount()
                        }
                    }
                }
                #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
        }
        #if os(macOS)
        .frame(minWidth: 560, idealWidth: 580, minHeight: 540, idealHeight: 620)
        #endif
    }
}

/// Drives a standalone `AccountFeature` store (first-run onboarding or Add Account sheet)
/// and promotes the newly verified account into `AppServices` once ready.
private struct AccountSetupFlowView: View {
    let store: Store<AccountFeature>
    let services: AppServices
    let showsCancel: Bool

    var body: some View {
        Group {
            switch store.state {
            case .restoring:
                WaitingIndicator()
            case .settingUp(let setup, let problem):
                AccountSetupView(
                    setup: setup,
                    problem: problem,
                    onChange: { store.send(.setupChanged($0)) },
                    onAutoconfig: { domain in store.send(.autoconfigRequested(domain: domain)) },
                    onConnect: { store.send(.connectRequested) }
                )
            case .authorizing(let account, _):
                VStack(spacing: 14) {
                    WaitingIndicator(label: RootView.authorizingLabel(for: account))
                    Button("Cancel") {
                        services.cancelOAuthSignIn(for: store)
                    }
                    .controlSize(.regular)
                }
            case .protonChallenging(let account, _, let challenge, let problem):
                ProtonChallengeView(
                    account: account,
                    challenge: challenge,
                    problem: problem,
                    isSubmitting: false,
                    onSubmit2FA: { store.send(.proton2FASubmitted(code: $0)) },
                    onSubmitMailboxPassword: { store.send(.protonMailboxPasswordSubmitted(password: $0)) },
                    onCompleteHumanVerification: { token, method in
                        store.send(.protonHumanVerificationCompleted(token: token, method: method))
                    },
                    onCancel: { store.send(.protonChallengeCancelled) }
                )
            case .protonSubmittingChallenge(let account, _, let challenge):
                ProtonChallengeView(
                    account: account,
                    challenge: challenge,
                    problem: nil,
                    isSubmitting: true,
                    onSubmit2FA: { _ in },
                    onSubmitMailboxPassword: { _ in },
                    onCompleteHumanVerification: { _, _ in },
                    onCancel: { store.send(.protonChallengeCancelled) }
                )
            case .connecting(let account, _):
                WaitingIndicator(label: RootView.connectingLabel(for: account))
            case .unavailable(_, let error):
                ContentUnavailableView("Can’t Connect", systemImage: "wifi.exclamationmark", description: Text(error.userMessage))
            case .ready(let account, let directory):
                WaitingIndicator(label: "Opening \(account.sender.address)…")
                    .task(id: account.id) {
                        await services.promoteDraftAccount(account, directory: directory)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
