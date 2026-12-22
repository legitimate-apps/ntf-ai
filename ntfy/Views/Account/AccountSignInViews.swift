// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import AuthenticationServices

/// Offers a new password to the person's password manager. iOS watches sign-in forms by itself, but it makes no offer
/// for a password someone typed into a new-password form, and one it generated can go unsaved, which leaves only the
/// recovery code to get back in. A login that's already saved with this password isn't asked about again.
enum SavedLogin {
    static let domain = "ntf-ai.app"

    /// What the password manager calls the login. One domain covers every server, so a self-hosted one is named.
    static func title(server: String) -> String { server == domain ? "notif" : "notif (\(server))" }

    /// `account` is the signed-in account: its username is the one the server knows, whatever case was typed.
    @MainActor static func offer(password: String, for account: AccountSnapshot) {
        guard #available(iOS 26.2, *), let username = account.username, !password.isEmpty else { return }
        Task { @MainActor in
            // Asked while a sheet or screen is still changing, iOS never shows the offer.
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: { $0.isKeyWindow }) else { return }
            // Declined, no password manager, or the domain isn't verified yet: the account works either way.
            try? await ASCredentialDataManager().save(password: ASPasswordCredential(user: username, password: password),
                                                      for: ASAutoFillURLScope(host: domain),
                                                      title: title(server: account.serverLabel), anchor: window)
        }
    }
}

/// What a form accepts before it calls the server.
enum AccountFormRules {
    static let minimumPassword = 8

    static func username(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }

    enum PasswordField { case password, confirm }

    /// What to say under a new password typed twice. `typing` is the field being typed in. A password that can still
    /// come right gets a hint or nothing; one that can't, or was left that way, gets an error.
    enum PasswordNote: Equatable { case hint(String), error(String) }

    static func passwordNote(_ password: String, confirm: String, typing: PasswordField?) -> PasswordNote? {
        if !password.isEmpty, password.count < minimumPassword {
            let text = String(localized: "Use at least 8 characters.")
            return typing == .password ? .hint(text) : .error(text)
        }
        if confirm.isEmpty || confirm == password || typing == .password { return nil }
        if typing == .confirm, password.hasPrefix(confirm) { return nil }
        return .error(String(localized: "The passwords don't match."))
    }

    static func newPasswordReady(_ password: String, confirm: String) -> Bool {
        password.count >= minimumPassword && password == confirm
    }
}

// MARK: - Sign up

struct SignUpView: View {
    @ObservedObject var flow: AccountFlow
    /// Leaves the sign-up, done or not; without it the account sheet closes.
    private let onClose: (() -> Void)?
    enum Step: Equatable { case form, finish, code(String), done, firstTopic }

    @State private var step: Step = .form
    @State private var username = ""
    @State private var password = ""
    @State private var confirm = ""
    @State private var error: String?
    @State private var busy = false

    init(flow: AccountFlow, onClose: (() -> Void)? = nil) {
        self.flow = flow
        self.onClose = onClose
        #if DEBUG
        switch flow.scene {
        case "signUp.filled": _username = State(initialValue: "maya"); _password = State(initialValue: "correct horse 42"); _confirm = State(initialValue: "correct horse 4")
        case "signUp.taken": _username = State(initialValue: "maya"); _error = State(initialValue: AccountErrorText.message(for: AccountError.userExists))
        case "signUp.offline": _username = State(initialValue: "maya"); _error = State(initialValue: AccountErrorText.message(for: AccountError.network("")))
        case "signUp.busy": _username = State(initialValue: "maya"); _error = State(initialValue: AccountErrorText.message(for: AccountError.signUpLimit))
        case "signUp.oldapp": _username = State(initialValue: "maya"); _error = State(initialValue: AccountErrorText.message(for: AccountError.server(status: 400, code: 40090, message: nil)))
        case "signUp.spinning": _username = State(initialValue: "maya"); _password = State(initialValue: "correct horse 42")
            _confirm = State(initialValue: "correct horse 42"); _busy = State(initialValue: true)
        case "signUp.code": _step = State(initialValue: .code(FixtureAccountEngine.sampleCode))
        case "signUp.finish": _username = State(initialValue: "maya"); _step = State(initialValue: .finish)
        case "signUp.finishFailed": _step = State(initialValue: .finish)
            _error = State(initialValue: AccountErrorText.message(for: AccountError.network("")))
        case "signUp.done": _step = State(initialValue: .done)
        default: break
        }
        #endif
    }

    var body: some View {
        switch step {
        case .form: form
        case .finish: retry
        case .code(let code):
            RecoveryCodeView(code: code, snapshot: flow.snapshot, replacedOld: false, onDone: finish)
        case .firstTopic: FirstPrivateTopicFlow(flow: flow, onClose: close)
        case .done:
            AccountSuccessView(title: String(localized: "You're all set"),
                               subtitle: String(localized: "Signed in as \(breakableName(signedInName))."),
                               subtitleLabel: String(localized: "Signed in as \(signedInName)."),
                               identifier: "signup-done", onDone: close)
        }
    }

    private func close() { if let onClose { onClose() } else { flow.route = nil } }

    /// The account exists: on to a first private topic, or "You're all set" for someone who already has topics here.
    private func finish() {
        let topics = Store.shared.getSubscriptions()?.count ?? 0
        step = FirstPrivateTopicFlow.follows(signUpWith: flow.snapshot, topics: topics) ? .firstTopic : .done
    }

    private var signedInName: String { flow.snapshot.username ?? "" }

    /// The server didn't take the recovery code yet. The password is still in memory, so trying again needs
    /// nothing typed; Later leaves it to the account page, which asks for the password then.
    private var retry: some View {
        AccountScreen(title: String(localized: "Your recovery code didn't go through"),
                      subtitle: String(localized: "Your account works. Try again now, so you can get back in if you forget your password."),
                      onClose: leaveRetry) {
            AccountHero()
        } content: {
            if let error { AccountErrorBanner(message: error) }
        } buttons: {
            VStack(spacing: 10) {
                Button(action: retryCode) { BusyLabel(title: String(localized: "Try again"), busy: busy) }
                    .answerButtonStyle(.primary)
                    .disabled(busy)
                    .accessibilityIdentifier("signup-retry")
                Button(action: leaveRetry) {
                    Text(String(localized: "Later")).font(.body.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(InboxColor.ink)
                .textButtonHover()
                .disabled(busy)
                .accessibilityIdentifier("signup-retry-later")
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func leaveRetry() {
        password = ""
        finish()
    }

    private func retryCode() {
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let code = try await flow.engine.retryRecoveryRegistration(password: password)
                flow.reload()
                password = ""
                if let code { step = .code(code) } else { finish() }
            } catch {
                self.error = AccountErrorText.message(for: error)
            }
        }
    }

    /// Where sign-up goes once the account exists: the code when the server has it, a password step when it
    /// couldn't be registered (never a code that doesn't work yet), or straight to done on servers without codes.
    static func step(after code: String?, snapshot: AccountSnapshot) -> Step {
        if let code { return .code(code) }
        return snapshot.recoveryCodeNeedsReset || snapshot.recoveryCodePending ? .finish : .done
    }

    private var ready: Bool {
        !AccountFormRules.username(username).isEmpty && AccountFormRules.newPasswordReady(password, confirm: confirm) && !busy
    }

    private var form: some View {
        AccountScreen(title: String(localized: "Create your account"),
                      subtitle: String(localized: "Just a username and a password. No email."),
                      onClose: close) {
            AccountHero()
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                AccountField(label: String(localized: "Username"), text: $username, kind: .username, identifier: "signup-username")
                NewPasswordFields(label: String(localized: "Password"), confirmLabel: String(localized: "Confirm password"),
                                  password: $password, confirm: $confirm, identifier: "signup")
                if let error { AccountErrorBanner(message: error) }
            }
        } buttons: {
            Button(action: create) {
                BusyLabel(title: String(localized: "Create account"), busy: busy)
            }
            .answerButtonStyle(.primary)
            .disabled(!ready)
            .accessibilityIdentifier("signup-create")
        }
        .returnSubmits(when: ready, create)
        .interactiveDismissDisabled(busy)
        // Not sooner: iOS reads the fields as the form leaves to offer saving the password. Kept only for the
        // retry step, which sends the same code again with it.
        .onDisappear {
            confirm = ""
            if step != .finish { password = "" }
        }
    }

    private func create() {
        // New usernames are lowercase and signing in is case-sensitive. The box shows the real name from here on, so a
        // login iOS saves from it works. Not while typing: rewriting the box then drops letters.
        let name = AccountFormRules.username(username).lowercased()
        username = name
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let chosen = password
                let code = try await flow.engine.signUp(username: name, password: chosen)
                flow.reload()
                SavedLogin.offer(password: chosen, for: flow.snapshot)
                let next = Self.step(after: code, snapshot: flow.snapshot)
                if next == .done { finish() } else { step = next }
            } catch {
                self.error = AccountErrorText.message(for: error)
            }
        }
    }
}

// MARK: - Recovery code, shown once

/// The recovery code, shown once: save or copy it, tick that it's kept, then Done. No swipe-away. The engine returns
/// a code only once the server has it, so the code on this screen always works.
struct RecoveryCodeView: View {
    let code: String
    let snapshot: AccountSnapshot
    /// After a recovery or a reset: the previous code stopped working.
    let replacedOld: Bool
    let onDone: () -> Void
    @State private var saved = false
    @State private var nudge = 0

    private var username: String { snapshot.username ?? "" }

    private var shareText: String {
        String(localized: "notif recovery code for \(username) on \(snapshot.serverLabel):\n\(code)\nKeep it private. It resets your password.")
    }

    var body: some View {
        AccountScreen(title: String(localized: "Save your recovery code"),
                      subtitle: replacedOld
                        ? String(localized: "Your old code no longer works. This one is the only way back in if you forget your password.")
                        : String(localized: "It's the only way back in if you forget your password. You'll only see it now.")) {
            AccountHero()
        } content: {
            VStack(alignment: .leading, spacing: 18) {
                SecretCard(secret: code, shareText: shareText, copyIdentifier: "recovery-copy")
                SavedCheck(label: String(localized: "I've saved my recovery code"), isOn: $saved, nudge: nudge)
            }
        } buttons: {
            Button { if saved { onDone() } else { nudge += 1 } } label: {
                Text(String(localized: "Done")).frame(maxWidth: .infinity)
            }
            .answerButtonStyle(.primary)
            .accessibilityIdentifier("recovery-done")
        }
        .interactiveDismissDisabled(true)
    }
}

/// A finished task: the hero with a check, seated the way the intro's lock closes, a centred title and Done.
struct AccountSuccessView: View {
    let title: String
    var subtitle: String?
    var subtitleLabel: String?
    var identifier = "account-success-done"
    let onDone: () -> Void

    var body: some View {
        AccountScreen(title: title, subtitle: subtitle, subtitleLabel: subtitleLabel, centered: true) {
            AccountHero(mark: .check, size: 88, animated: true)
        } content: {
            EmptyView()
        } buttons: {
            Button(action: onDone) { Text(String(localized: "Done")).frame(maxWidth: .infinity) }
                .answerButtonStyle(.primary)
                .accessibilityIdentifier(identifier)
        }
        .onAppear { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    }
}

// MARK: - Sign in and recovery

struct SignInView: View {
    @ObservedObject var flow: AccountFlow
    enum Step: Equatable { case signIn, recover, code(String), rotationKept }

    @State private var step: Step
    @State private var username = ""
    @State private var password = ""
    @State private var recoveryCode = ""
    @State private var newPassword = ""
    @State private var confirm = ""
    @State private var error: String?
    @State private var busy = false
    @State private var confirmSignOut: String?
    @State private var confirmReplace: String?
    /// Signing in again was refused: the password changed, or the account is gone on a server that can't say so.
    @State private var offerSignOut = false
    @State private var confirmLeave = false

    init(flow: AccountFlow, startWithRecovery: Bool) {
        self.flow = flow
        var step: Step = startWithRecovery ? .recover : .signIn
        // The server stopped taking this device's token: the same account signs in again, nothing was removed.
        if flow.snapshot.needsSignIn, let name = flow.snapshot.username { _username = State(initialValue: name) }
        #if DEBUG
        switch flow.scene {
        case "signIn.wrong": _username = State(initialValue: "maya"); _error = State(initialValue: AccountErrorText.message(for: AccountError.wrongPassword))
        case "signIn.already": _username = State(initialValue: "sam"); _confirmSignOut = State(initialValue: "maya")
        case "signIn.resignWrong":
            _error = State(initialValue: SignInView.resignRefused); _offerSignOut = State(initialValue: true)
        case "recover.filled": _username = State(initialValue: "maya"); _recoveryCode = State(initialValue: "7K2MQ-9XD4F-HTR8W")
        case "recover.wrong": _username = State(initialValue: "maya"); _recoveryCode = State(initialValue: "7K2MQ-9XD4F-HTR8W-C2NBJ-P5VEX")
            _error = State(initialValue: AccountErrorText.message(for: AccountError.wrongRecoveryCode))
        case "recover.code": step = .code(FixtureAccountEngine.recoveredCode)
        case "recover.kept": step = .rotationKept
        default: break
        }
        #endif
        _step = State(initialValue: step)
    }

    private var signedInName: String { confirmSignOut ?? "" }

    /// Signing back in to the account this device is still set up for (`needsSignIn`): no sign-out, no replace.
    private var resigning: Bool {
        flow.snapshot.needsSignIn && flow.snapshot.username == AccountFormRules.username(username)
    }

    var body: some View {
        Group {
            switch step {
            case .signIn: signInForm
            case .recover: recoverForm
            case .code(let code): RecoveryCodeView(code: code, snapshot: flow.snapshot, replacedOld: true) { flow.route = nil }
            case .rotationKept: rotationKept
            }
        }
        .alert(String(localized: "Sign out first?"), isPresented: Binding(get: { confirmSignOut != nil }, set: { if !$0 { confirmSignOut = nil } })) {
            Button(String(localized: "Sign out and continue"), role: .destructive) { signOutThenContinue() }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "You're signed in as \(signedInName). Signing out takes your private topics off this device until you sign in as \(signedInName) again."))
        }
        .alert(String(localized: "Replace the saved login?"), isPresented: Binding(get: { confirmReplace != nil }, set: { if !$0 { confirmReplace = nil } })) {
            Button(String(localized: "Replace")) { submit(skipChecks: true) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(confirmReplace ?? "")
        }
    }

    /// On the app's own server the host is noise (and an old name); on anyone else's it's the real information.
    private var signInSubtitle: String {
        if flow.snapshot.isDefaultServer { return String(localized: "Welcome back.") }
        return String(localized: "Your account on \(unbrokenHost(flow.snapshot.serverLabel))")
    }

    private var signInReady: Bool { !AccountFormRules.username(username).isEmpty && !password.isEmpty && !busy }

    private var signInForm: some View {
        AccountScreen(title: resigning ? String(localized: "Sign in again") : String(localized: "Sign in"),
                      subtitle: resigning ? String(localized: "Everything on this device is still here.") : signInSubtitle,
                      onClose: { flow.route = nil }) {
            AccountHero()
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                AccountField(label: String(localized: "Username"), text: $username, kind: .username, identifier: "signin-username")
                AccountField(label: String(localized: "Password"), text: $password, kind: .password, identifier: "signin-password")
                if let error { AccountErrorBanner(message: error) }
                if offerSignOut && resigning { signOutOfDevice }
                Button(String(localized: "Forgot password?")) { error = nil; offerSignOut = false; step = .recover }
                    .font(.body.weight(.medium))
                    .foregroundColor(InboxColor.ink)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44)
                    .textButtonHover()
                    .accessibilityIdentifier("signin-forgot")
            }
        } buttons: {
            Button { submit(skipChecks: false) } label: { BusyLabel(title: String(localized: "Sign in"), busy: busy) }
                .answerButtonStyle(.primary)
                .disabled(!signInReady)
                .accessibilityIdentifier("signin-submit")
        }
        .returnSubmits(when: signInReady) { submit(skipChecks: false) }
        .interactiveDismissDisabled(busy)
        .onDisappear { if step != .recover { password = "" } } // Not sooner: see SignUpView's form.
    }

    /// The words for a refused password while signing in again. Servers without the deleted-account code (40190)
    /// answer a deleted account the same way as a wrong password.
    static var resignRefused: String {
        String(localized: "That password didn't work. It may have changed on another device, or the account may have been deleted.")
    }

    /// A way out when signing in again can't work: the existing sign-out, quieter than Sign in.
    private var signOutOfDevice: some View {
        Button { confirmLeave = true } label: {
            Text(String(localized: "Sign out of this device")).font(.body.weight(.medium))
        }
        .foregroundColor(InboxColor.ink)
        .buttonStyle(.plain)
        .frame(minHeight: 44)
        .textButtonHover()
        .disabled(busy)
        .accessibilityIdentifier("signin-sign-out")
        .modifier(AnchoredConfirm(
            title: String(localized: "Sign out of notif?"),
            message: String(localized: "You're signed in as \(flow.snapshot.username ?? ""). Your private topics leave this device until you sign in again."),
            confirmTitle: String(localized: "Sign out"), isPresented: $confirmLeave, action: leaveAccount))
    }

    private func leaveAccount() {
        busy = true
        Task {
            await flow.engine.signOut()
            flow.reload()
            busy = false
            flow.route = nil
        }
    }

    private var recoverForm: some View {
        AccountScreen(title: String(localized: "Reset your password"),
                      subtitle: String(localized: "Your other devices will need the new password, and your agents new keys."),
                      onBack: { error = nil; step = .signIn },
                      onClose: { flow.route = nil }) {
            AccountHero()
        } content: {
            VStack(alignment: .leading, spacing: 16) {
                AccountField(label: String(localized: "Username"), text: $username, kind: .username, identifier: "recover-username")
                AccountField(label: String(localized: "Recovery code"), text: $recoveryCode, kind: .code,
                             identifier: "recover-code")
                NewPasswordFields(label: String(localized: "New password"), confirmLabel: String(localized: "Confirm new password"),
                                  password: $newPassword, confirm: $confirm, identifier: "recover")
                if let error { AccountErrorBanner(message: error) }
            }
        } buttons: {
            Button(action: recover) { BusyLabel(title: String(localized: "Reset password"), busy: busy) }
                .answerButtonStyle(.primary)
                .disabled(!recoverReady)
                .accessibilityIdentifier("recover-submit")
        }
        .returnSubmits(when: recoverReady, recover)
        .interactiveDismissDisabled(busy)
        .onDisappear { if step != .signIn { newPassword = ""; confirm = ""; recoveryCode = "" } } // Not sooner: see SignUpView's form.
    }

    private var recoverReady: Bool {
        !AccountFormRules.username(username).isEmpty && VaultCrypto.validRecoveryCode(recoveryCode) != nil
            && AccountFormRules.newPasswordReady(newPassword, confirm: confirm) && !busy
    }

    private var rotationKept: some View {
        AccountSuccessView(title: String(localized: "Password changed"),
                           subtitle: String(localized: "Your recovery code didn't change. Keep using the one you have."),
                           identifier: "recover-kept-done") { flow.route = nil }
    }

    private func submit(skipChecks: Bool) {
        let name = AccountFormRules.username(username)
        if !skipChecks && !resigning {
            if let current = flow.snapshot.username { confirmSignOut = current; return }
            switch flow.engine.loginReplaced(bySigningInAs: name) {
            case .user(let other)?:
                confirmReplace = String(localized: "This server has a saved login for \(other). Signing in as \(name) replaces it.")
                return
            case .accessToken?:
                confirmReplace = String(localized: "This server has a saved access token. Signing in as \(name) replaces it.")
                return
            case nil: break
            }
        }
        error = nil
        offerSignOut = false
        let again = resigning
        busy = true
        Task {
            defer { busy = false }
            do {
                let code = try await flow.engine.signIn(username: name, password: password)
                flow.reload()
                if let code { step = .code(code) } else { flow.route = nil }
            } catch AccountError.alreadySignedIn {
                confirmSignOut = flow.snapshot.username ?? ""
            } catch let refused as AccountError where again && (refused == .wrongPassword || refused == .unauthorized) {
                self.error = Self.resignRefused
                offerSignOut = true
            } catch {
                self.error = AccountErrorText.message(for: error)
            }
        }
    }

    private func signOutThenContinue() {
        busy = true
        Task {
            await flow.engine.signOut()
            flow.reload()
            busy = false
            switch step {
            case .recover: recover()
            default: submit(skipChecks: false)
            }
        }
    }

    private func recover() {
        if let current = flow.snapshot.username { confirmSignOut = current; return }
        let name = AccountFormRules.username(username)
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let chosen = newPassword
                let code = try await flow.engine.recover(username: name, recoveryCode: recoveryCode, newPassword: chosen)
                flow.reload()
                SavedLogin.offer(password: chosen, for: flow.snapshot)
                if let code { step = .code(code) } else { step = .rotationKept }
            } catch AccountError.alreadySignedIn {
                confirmSignOut = flow.snapshot.username ?? ""
            } catch {
                self.error = AccountErrorText.message(for: error)
            }
        }
    }
}

// MARK: - Make a new recovery code

/// Asks for the password, then shows a fresh recovery code once. At launch when an earlier code never became active
/// (`.launch`), from the account page (`.accountPage`), and at sign-up when the first code couldn't be registered.
struct FinishRecoveryView: View {
    enum Mode { case launch, accountPage }

    @ObservedObject var flow: AccountFlow
    var mode: Mode
    var onClose: (() -> Void)?
    /// After the new code is saved (Done on the code screen). Defaults to closing.
    var onFinished: (() -> Void)?
    @State private var password = ""
    @State private var error: String?
    @State private var busy = false
    @State private var code: String?

    init(flow: AccountFlow, mode: Mode = .launch, onClose: (() -> Void)? = nil, onFinished: (() -> Void)? = nil) {
        self.flow = flow
        self.mode = mode
        self.onClose = onClose
        self.onFinished = onFinished
        #if DEBUG
        if flow.scene == "finishRecovery.wrong" {
            _error = State(initialValue: AccountErrorText.message(for: AccountError.unauthorized, passwordOnly: true))
        }
        #endif
    }

    private func close() {
        if let onClose { onClose() } else { flow.route = nil }
    }

    private var title: String {
        switch mode {
        case .launch: return String(localized: "Make a new recovery code")
        case .accountPage: return String(localized: "New recovery code")
        }
    }

    private var subtitle: String {
        switch mode {
        case .launch: return String(localized: "The last one didn't finish. Throw it away and save the new one.")
        case .accountPage: return String(localized: "Enter your password. Your current code stops working.")
        }
    }

    var body: some View {
        if let code {
            RecoveryCodeView(code: code, snapshot: flow.snapshot, replacedOld: true, onDone: onFinished ?? close)
        } else {
            AccountScreen(title: title, subtitle: subtitle, onClose: close) {
                AccountHero()
            } content: {
                VStack(alignment: .leading, spacing: 16) {
                    AccountField(label: String(localized: "Password"), text: $password, kind: .password, identifier: "finish-password")
                    if let error { AccountErrorBanner(message: error) }
                }
            } buttons: {
                VStack(spacing: 10) {
                    Button(action: submit) { BusyLabel(title: String(localized: "Continue"), busy: busy) }
                        .answerButtonStyle(.primary)
                        .disabled(password.isEmpty || busy)
                        .accessibilityIdentifier("finish-submit")
                    if mode != .accountPage {
                        Button(action: close) {
                            Text(String(localized: "Later")).font(.body.weight(.medium))
                                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(InboxColor.ink)
                        .textButtonHover()
                        .accessibilityIdentifier("finish-later")
                    }
                }
            }
            .returnSubmits(when: !password.isEmpty && !busy, submit)
            .interactiveDismissDisabled(busy)
        }
    }

    private func submit() {
        error = nil
        busy = true
        Task {
            defer { busy = false }
            do {
                let fresh = try await flow.engine.resetRecoveryCode(password: password)
                flow.reload()
                password = ""
                if let fresh { code = fresh } else { (onFinished ?? close)() }
            } catch {
                self.error = AccountErrorText.message(for: error, passwordOnly: true)
            }
        }
    }
}

// MARK: - Deleted on another device

/// The server said this device's account was deleted (40190): its private topics and keys have left this device,
/// as deleting it here would have done. Said once; Done clears it.
struct AccountDeletedElsewhereView: View {
    @ObservedObject var flow: AccountFlow

    var body: some View {
        AccountScreen(title: String(localized: "Your account was deleted"),
                      subtitle: String(localized: "It was deleted on another device, so its private topics were removed from this one. Your other topics are still here."),
                      centered: true) {
            AccountHero(mark: .trash, size: 88)
        } content: {
            EmptyView()
        } buttons: {
            Button { flow.acknowledgeDeleted() } label: { Text(String(localized: "Done")).frame(maxWidth: .infinity) }
                .answerButtonStyle(.primary)
                .accessibilityIdentifier("account-deleted-done")
        }
    }
}
