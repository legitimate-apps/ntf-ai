// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CoreData

/// What the navigation bar's account button shows. The account engine (feat/accounts-core) sets
/// `AccountIntro.shared.badge` when someone signs in or out; nothing else writes it.
enum AccountBadgeState: Equatable {
    case signedOut
    case signedIn(name: String)

    /// The letter in the signed-in circle: the name's first character, upper-cased.
    var initial: String? {
        guard case .signedIn(let name) = self,
              let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first else { return nil }
        return String(first).uppercased()
    }
}

/// When the account intro sheet opens by itself (DESIGN-account-sheet.md, "When it shows"): once, after
/// real use, never at first launch, never straight after What's new and never over a notification someone
/// opened. If it closed without Don't show again (operator, 2026-12-21), it opens by itself once more, a month
/// later, and then never again.
enum AccountIntroPolicy {
    static let minimumTopics = 3
    static let minimumDaysOfUse: TimeInterval = 7 * 24 * 60 * 60
    static let minimumNotifications = 20
    static let daysBetween: TimeInterval = 30 * 24 * 60 * 60
    static let mostAutoShows = 2

    struct Inputs {
        var launchCount: Int
        var firstLaunch: Date?
        var topicCount: Int
        var notificationCount: Int
        /// Don't show again was ticked, or the person opened the sheet themselves and closed it.
        var declined: Bool
        var lastAutoShown: Date?
        var autoShows = 0
        var signedIn: Bool
        var whatsNewShownThisLaunch: Bool
        /// The app came forward for a notification (a banner tap or a topic link).
        var openedForNotification: Bool
        var now: Date
    }

    /// Real use: three topics, or a week since the first launch, and twenty notifications either way.
    static func hasRealUse(_ i: Inputs) -> Bool {
        let week = i.firstLaunch.map { i.now.timeIntervalSince($0) >= minimumDaysOfUse } ?? false
        return (i.topicCount >= minimumTopics || week) && i.notificationCount >= minimumNotifications
    }

    static func shouldAutoShow(_ i: Inputs) -> Bool {
        guard i.launchCount > 1, i.firstLaunch != nil else { return false }
        guard !i.declined, !i.signedIn, !i.whatsNewShownThisLaunch, !i.openedForNotification else { return false }
        guard i.autoShows < mostAutoShows else { return false }
        if let last = i.lastAutoShown, i.now.timeIntervalSince(last) < daysBetween { return false }
        return hasRealUse(i)
    }
}

/// The account intro sheet and the navigation-bar button that opens it, for the whole app. MainView presents
/// the sheet so Inbox and Topics share one.
final class AccountIntro: ObservableObject {
    static let shared = AccountIntro()

    /// Set by Don't show again, and by closing a sheet the person opened: it never opens by itself again.
    static let declinedKey = "accountIntroDeclinedAutoShow"
    /// When it last opened by itself, and how often it has. Counted when it opens, so an app that quits under it,
    /// a notification tapped over it or a sign-up left halfway can't bring it back the next day.
    static let lastAutoShownKey = "accountIntroLastAutoShownDate"
    static let autoShowsKey = "accountIntroAutoShows"

    /// On from 1.40, once the account engine, the flows and the device check landed. Turning it off hides the account
    /// button, the intro and every account screen again; accounts already signed in keep syncing.
    static var isAvailable = true

    /// The engine's flows, run after the sheet has closed. Until it lands they do nothing.
    static var createAccount: () -> Void = {}
    static var signIn: () -> Void = {}
    static var openAccountPage: () -> Void = {}

    enum Choice { case create, signIn, notNow }
    enum Source { case button, automatic, privateTopic }

    @Published var showing = false
    /// The tick above Not now, offered when the sheet opened by itself.
    @Published var dontShowAgain = false
    @Published var badge: AccountBadgeState = .signedOut
    /// The server stopped taking this device's sign-in: the button's VoiceOver value says so.
    @Published var needsSignIn = false
    private(set) var source: Source = .button
    private var choice: Choice?
    private var interrupted = false
    private var autoConsidered = false
    var whatsNewShownThisLaunch = false

    private let defaults: UserDefaults
    private let topicCount: () -> Int
    private let notificationCount: () -> Int

    init(defaults: UserDefaults = .standard,
         topicCount: @escaping () -> Int = { Store.shared.getSubscriptions()?.count ?? 0 },
         notificationCount: @escaping () -> Int = { Store.shared.notificationCount() }) {
        self.defaults = defaults
        self.topicCount = topicCount
        self.notificationCount = notificationCount
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        if value("-notifDebugAccounts") == "1" { Self.isAvailable = true }
        if let name = value("-notifDebugAccountName"), !name.isEmpty { badge = .signedIn(name: name) }
        if value("-notifDebugAccountIntro") == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.present(from: value("-notifDebugAccountIntroSource") == "automatic" ? .automatic : .button)
            }
        }
        #endif
    }

    var declined: Bool { defaults.bool(forKey: Self.declinedKey) }

    /// The navigation-bar button: the intro while signed out (even after Not now), the account page once signed in.
    func accountButtonTapped() {
        if case .signedIn = badge {
            Self.openAccountPage()
        } else {
            present(from: .button)
        }
    }

    func present(from source: Source) {
        guard Self.isAvailable, !showing else { return }
        self.source = source
        choice = nil
        dontShowAgain = false
        showing = true
    }

    /// A button in the sheet. The sheet closes first; `sheetDismissed` runs the engine's flow.
    func choose(_ choice: Choice) {
        self.choice = choice
        showing = false
    }

    /// The app is closing the sheet for something the person asked for elsewhere (a notification tap, a topic
    /// link). That isn't their answer, so it doesn't count as Not now.
    func closeForNavigation() {
        guard showing else { return }
        interrupted = true
        showing = false
    }

    /// The sheet's onDismiss: a swipe-down counts as Not now.
    func sheetDismissed() {
        defer { interrupted = false }
        // Ticked counts however the sheet closed.
        if dontShowAgain { defaults.set(true, forKey: Self.declinedKey) }
        if interrupted, choice == nil { return }
        let choice = self.choice ?? .notNow
        self.choice = nil
        switch choice {
        case .notNow: if source != .automatic { defaults.set(true, forKey: Self.declinedKey) }
        case .create: Self.createAccount()
        case .signIn: Self.signIn()
        }
    }

    func inputs(openedForNotification: Bool, now: Date) -> AccountIntroPolicy.Inputs {
        let signedIn: Bool
        if case .signedIn = badge { signedIn = true } else { signedIn = false }
        let declined = self.declined
        // The counts read the store, so they are read only when nothing else has already ruled the sheet out.
        let cheapNo = declined || signedIn || whatsNewShownThisLaunch || openedForNotification
        return .init(launchCount: defaults.integer(forKey: ReviewPrompt.launchCountKey),
                     firstLaunch: defaults.object(forKey: LaunchExperience.firstLaunchKey) as? Date,
                     topicCount: cheapNo ? 0 : topicCount(),
                     notificationCount: cheapNo ? 0 : notificationCount(),
                     declined: declined,
                     lastAutoShown: defaults.object(forKey: Self.lastAutoShownKey) as? Date,
                     autoShows: defaults.integer(forKey: Self.autoShowsKey),
                     signedIn: signedIn,
                     whatsNewShownThisLaunch: whatsNewShownThisLaunch,
                     openedForNotification: openedForNotification,
                     now: now)
    }

    /// Called once a launch, when the app is in front with nothing else on screen. True when the sheet opened.
    @discardableResult
    func autoShowIfDue(openedForNotification: Bool, now: Date = Date()) -> Bool {
        guard Self.isAvailable, !autoConsidered, !showing else { return false }
        autoConsidered = true
        guard AccountIntroPolicy.shouldAutoShow(inputs(openedForNotification: openedForNotification, now: now)) else {
            return false
        }
        defaults.set(now, forKey: Self.lastAutoShownKey)
        defaults.set(defaults.integer(forKey: Self.autoShowsKey) + 1, forKey: Self.autoShowsKey)
        present(from: .automatic)
        return true
    }
}

extension Store {
    /// Every notification kept on this device, counted without loading any.
    func notificationCount() -> Int {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "Notification")
        return (try? context.count(for: request)) ?? 0
    }
}
