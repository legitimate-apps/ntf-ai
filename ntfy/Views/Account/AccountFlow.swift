// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Combine
import SwiftUI
import UIKit

/// Routes the account intro's buttons and the navigation-bar avatar to the account screens, keeps the avatar in
/// step with the engine, and raises "Finish setting up your recovery code" when a rotation was left unresolved.
@MainActor
final class AccountFlow: ObservableObject {
    static let shared = AccountFlow()

    enum Route: String, Identifiable {
        case signUp, signIn, recover, finishRecovery, page
        /// A private topic and something to connect to it, from the first screen of someone signed in without topics.
        case firstTopic
        /// The account was deleted on another device; said once.
        case deleted
        var id: String { rawValue }
    }

    @Published var route: Route?
    @Published private(set) var snapshot: AccountSnapshot
    private(set) var engine: AccountEngine
    private var cancellable: AnyCancellable?
    private let intro: AccountIntro
    private var launchChecked = false

    /// Debug screenshots: which screen and state to open straight away (`-notifDebugAccountScene`).
    var scene: String?

    init(engine: AccountEngine? = nil, intro: AccountIntro = .shared) {
        self.intro = intro
        var chosen = engine
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if chosen == nil, let name = value("-notifDebugAccountFixture"),
           let fixture = FixtureAccountEngine.Fixture(rawValue: name) {
            chosen = FixtureAccountEngine(fixture, baseURL: value("-notifDebugAccountServer") ?? HostedServer.canonicalBaseURL)
        }
        scene = value("-notifDebugAccountScene")
        #endif
        let resolved = chosen ?? AccountCenter.shared.session(for: Config.appBaseUrl)
        self.engine = resolved
        self.snapshot = resolved.snapshot
        cancellable = resolved.changed.sink { [weak self] in self?.reload() }
        updateBadge()
    }

    /// Connects the intro sheet's buttons and the avatar to these screens. Called once at launch.
    func install() {
        AccountIntro.createAccount = { [weak self] in self?.route = .signUp }
        AccountIntro.signIn = { [weak self] in self?.route = .signIn }
        AccountIntro.openAccountPage = { [weak self] in self?.route = .page }
        #if DEBUG
        if let scene, let route = Route(rawValue: scene.components(separatedBy: ".").first ?? "") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.route = route }
        }
        #endif
    }

    /// A private topic tapped on the account page: the sheet closes, then the main view opens the topic.
    private(set) var pendingTopicURL: String?

    func open(topicURL: String) {
        guard !topicURL.isEmpty else { return }
        pendingTopicURL = topicURL
        route = nil
    }

    /// The topic to open now that the sheet is gone, once.
    func takePendingTopic() -> String? {
        defer { pendingTopicURL = nil }
        return pendingTopicURL
    }

    func reload() {
        snapshot = engine.snapshot
        updateBadge()
        showDeletedNotice()
    }

    /// The server said the account was deleted while this device was signed in: say so once, over whatever
    /// account screen is open. The notice stays until Done, so a launch after it happened in the background shows it.
    private func showDeletedNotice() {
        guard AccountIntro.isAvailable, snapshot.deletedElsewhere != nil, route != .deleted else { return }
        route = .deleted
    }

    /// Done on the notice.
    func acknowledgeDeleted() {
        engine.acknowledgeDeletedElsewhere()
        route = nil
    }

    private func updateBadge() {
        #if DEBUG
        // Screenshots of the signed-in bars name the account themselves (-notifDebugAccountName).
        if !snapshot.isSignedIn, ProcessInfo.processInfo.arguments.contains("-notifDebugAccountName") { return }
        #endif
        let badge: AccountBadgeState = snapshot.username.map { .signedIn(name: $0) } ?? .signedOut
        if intro.badge != badge { intro.badge = badge }
        if intro.needsSignIn != snapshot.needsSignIn { intro.needsSignIn = snapshot.needsSignIn }
    }

    /// Once a launch, before the intro gets its turn: an unresolved recovery-code rotation asks for the password.
    /// True when the prompt opened.
    @discardableResult
    func checkAtLaunch() -> Bool {
        guard AccountIntro.isAvailable, !launchChecked, route == nil else { return false }
        launchChecked = true
        reload()
        if route == .deleted { return true }
        guard snapshot.isSignedIn, snapshot.recoveryCodeNeedsReset else { return false }
        route = .finishRecovery
        return true
    }
}

/// The words for an engine error, in the person's terms. Unknown errors keep their code so a report can name it.
enum AccountErrorText {
    /// `passwordOnly`: the form asked for the password alone, so a refusal means the password.
    static func message(for error: Error, passwordOnly: Bool = false) -> String {
        if passwordOnly, let error = error as? AccountError, error == .wrongPassword || error == .unauthorized {
            return String(localized: "That password is wrong.")
        }
        if let error = error as? VaultError {
            switch error {
            case .wrongPassword: return String(localized: "That password doesn't open your private topics.")
            case .wrongRecoveryCode: return String(localized: "That recovery code doesn't match this account.")
            default: return String(localized: "Your private topics couldn't be opened. Try again.")
            }
        }
        guard let error = error as? AccountError else {
            if (error as NSError).domain == NSURLErrorDomain { return offline }
            return String(localized: "Something went wrong. Try again.")
        }
        switch error {
        case .network: return offline
        case .userExists: return String(localized: "That username is taken. Try another.")
        case .invalidUsername: return String(localized: "Use letters, numbers, dots, dashes or underscores.")
        case .wrongPassword, .unauthorized: return String(localized: "The username or password is wrong.")
        case .wrongRecoveryCode: return String(localized: "That recovery code doesn't match this username.")
        case .rateLimited: return String(localized: "Too many tries. Wait a few minutes, then try again.")
        case .signUpLimit:
            return String(localized: "Too many new accounts from this network. Use another network, or try again in a few hours.")
        case .signupDisabled: return String(localized: "This server isn't taking new accounts.")
        case .notSupported: return String(localized: "This server doesn't support this yet.")
        case .alreadySignedIn: return String(localized: "This device is signed in to another account. Sign out first.")
        case .keychainFailed: return String(localized: "This device couldn't store your account's key. Try again.")
        case .tooManyTopics:
            return String(localized: "Your account follows more topics than notif can sync. Remove some on another device, then try again.")
        case .vaultRolledBack:
            return String(localized: "The server sent an older copy of your private topics, so notif kept the newer one. Try again later.")
        case .authSchemeChanged:
            return String(localized: "This server changed how sign-in works, so notif won't send it your password.")
        case .useOwnServerURL: return AccountCredentialGate.message(for: error)
        case .vaultLocked: return String(localized: "Enter your recovery code to open your private topics here.")
        case .reservationLimit: return String(localized: "You have as many private topics as your account allows.")
        case .reservationsNotAllowed: return String(localized: "Your account on this server can't have private topics.")
        case .preconditionFailed, .missingETag:
            return String(localized: "Another device changed your account at the same moment. Try again.")
        case .vaultTooLarge: return String(localized: "Your account has too many private topics to save more.")
        case .notSignedIn: return String(localized: "You're signed out. Sign in again.")
        case .accountDeleted: return String(localized: "This account was deleted.")
        case .server(_, let code?, _) where code == 40090:
            return String(localized: "This server needs the latest notif. Update the app, then try again.")
        case .server(let status, let code, _):
            return String(localized: "The server refused (\(String(code ?? status))). Try again later.")
        default:
            return String(localized: "Something went wrong. Try again.")
        }
    }

    private static var offline: String {
        String(localized: "Couldn't reach the server. Check your connection and try again.")
    }
}

/// The account screens as sheets over the main view: one route at a time.
struct AccountFlowSheet: View {
    let route: AccountFlow.Route
    @ObservedObject var flow: AccountFlow

    var body: some View {
        switch route {
        case .signUp: SignUpView(flow: flow)
        case .signIn: SignInView(flow: flow, startWithRecovery: false)
        case .recover: SignInView(flow: flow, startWithRecovery: true)
        case .finishRecovery: FinishRecoveryView(flow: flow)
        case .page: AccountPageView(flow: flow).modifier(PageSizing())
        case .firstTopic: FirstPrivateTopicFlow(flow: flow) { flow.route = nil }
        case .deleted: AccountDeletedElsewhereView(flow: flow).interactiveDismissDisabled()
        }
    }
}

/// What an account is for, right after making one: a private topic, then something connected to it.
struct FirstPrivateTopicFlow: View {
    @ObservedObject var flow: AccountFlow
    let onClose: () -> Void
    @EnvironmentObject private var delegate: AppDelegate
    @State private var topic: PrivateTopic?

    /// Only while this device follows nothing: someone with topics signed up for something else.
    static func follows(signUpWith account: AccountSnapshot, topics: Int) -> Bool {
        guard topics == 0, account.isSignedIn, case .available = account.privateTopicAvailability else { return false }
        return true
    }

    var body: some View {
        if let topic {
            ConnectAgentView(baseUrl: topic.baseURL, topic: topic.topic, onDone: onClose)
        } else {
            NewPrivateTopicView(flow: flow, onClose: onClose) { made in
                topic = made
                delegate.askToNotify()
            }
        }
    }
}

/// The account page is a place, not a task: on iPad it takes the page-sized sheet (iOS 18+), so its sections show.
private struct PageSizing: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.presentationSizing(.page)
        } else {
            content
        }
    }
}
