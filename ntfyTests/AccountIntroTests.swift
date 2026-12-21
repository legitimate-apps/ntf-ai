// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// When the account intro opens by itself, and what stops it (DESIGN-account-sheet.md).
final class AccountIntroTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var defaults: UserDefaults!
    private var suite: String!
    private var wasAvailable = false

    override func setUp() {
        super.setUp()
        suite = "AccountIntroTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        wasAvailable = AccountIntro.isAvailable
        AccountIntro.isAvailable = true
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        AccountIntro.isAvailable = wasAvailable
        super.tearDown()
    }

    private func inputs(launches: Int = 5, installedDaysAgo: Double? = 10, topics: Int = 3, notifications: Int = 20,
                        declined: Bool = false, lastAutoShown: Date? = nil, autoShows: Int = 0) -> AccountIntroPolicy.Inputs {
        .init(launchCount: launches, firstLaunch: installedDaysAgo.map { now.addingTimeInterval(-$0 * day) },
              topicCount: topics, notificationCount: notifications, declined: declined, lastAutoShown: lastAutoShown,
              autoShows: autoShows, signedIn: false, whatsNewShownThisLaunch: false, openedForNotification: false, now: now)
    }

    func testNeverOnFirstLaunch() {
        XCTAssertTrue(AccountIntroPolicy.shouldAutoShow(inputs()))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(launches: 1)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(launches: 0)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: nil)))
    }

    func testThresholds() {
        // Three topics, or a week of use, with twenty notifications either way.
        XCTAssertTrue(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: 1, topics: 3, notifications: 20)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: 1, topics: 2, notifications: 500)))
        XCTAssertTrue(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: 7, topics: 1, notifications: 20)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: 6.9, topics: 1, notifications: 20)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(installedDaysAgo: 30, topics: 10, notifications: 19)))
    }

    func testNeverStraightAfterWhatsNewOverANotificationOrWhenSignedIn() {
        var i = inputs()
        i.whatsNewShownThisLaunch = true
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(i))
        i = inputs()
        i.openedForNotification = true
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(i))
        i = inputs()
        i.signedIn = true
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(i))
    }

    /// Operator, 2026-12-21: it kept coming back. Twice on a device at most, a month apart.
    func testAMonthApartAndTwiceAtMost() {
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-60))))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-29 * day), autoShows: 1)))
        XCTAssertTrue(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-31 * day), autoShows: 1)))
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-300 * day), autoShows: 2)))
    }

    private func usedApp() -> AccountIntro {
        defaults.set(4, forKey: ReviewPrompt.launchCountKey)
        defaults.set(now.addingTimeInterval(-10 * day), forKey: LaunchExperience.firstLaunchKey)
        return AccountIntro(defaults: defaults, topicCount: { 3 }, notificationCount: { 25 })
    }

    /// One launch, `days` on, closed the way `close` does. True when the sheet opened by itself.
    private func launch(_ days: Double, close: (AccountIntro) -> Void = { $0.choose(.notNow) }) -> Bool {
        let intro = usedApp()
        guard intro.autoShowIfDue(openedForNotification: false, now: now.addingTimeInterval(days * day)) else { return false }
        XCTAssertFalse(intro.dontShowAgain, "never ticked for the person")
        close(intro)
        intro.sheetDismissed()
        return true
    }

    func testDontShowAgainStopsItAndTheButtonStillOpensIt() {
        XCTAssertTrue(launch(0) { $0.dontShowAgain = true; $0.choose(.notNow) })
        XCTAssertTrue(defaults.bool(forKey: AccountIntro.declinedKey))
        for days in [1.0, 31, 400] { XCTAssertFalse(launch(days)) }
        let intro = usedApp()
        intro.accountButtonTapped()
        XCTAssertTrue(intro.showing)
    }

    func testNotNowWithoutTheTickBringsItBackOnceAMonthLater() {
        XCTAssertTrue(launch(0))
        for days in [1.0, 5, 29] { XCTAssertFalse(launch(days)) }
        XCTAssertTrue(launch(31))
        for days in [32.0, 62, 400] { XCTAssertFalse(launch(days)) }
    }

    func testTheTickCountsHoweverTheSheetCloses() {
        XCTAssertTrue(launch(0) { $0.dontShowAgain = true; $0.showing = false })
        XCTAssertFalse(launch(31), "a swipe")
        defaults.removePersistentDomain(forName: suite)
        XCTAssertTrue(launch(0) { $0.dontShowAgain = true; $0.closeForNavigation() })
        XCTAssertFalse(launch(31), "a notification tapped over it")
    }

    /// Before 1.48 each of these brought it back the next day.
    func testASignUpLeftHalfwayOrAnAppThatQuitWaitsTheMonthToo() {
        let original = AccountIntro.createAccount
        defer { AccountIntro.createAccount = original }
        AccountIntro.createAccount = {}
        XCTAssertTrue(launch(0) { $0.choose(.create) })
        XCTAssertFalse(launch(1))
        defaults.removePersistentDomain(forName: suite)
        XCTAssertTrue(usedApp().autoShowIfDue(openedForNotification: false, now: now)) // and the app quits under it
        XCTAssertFalse(launch(1))
        XCTAssertTrue(launch(31))
    }

    func testSwipeDownCountsAsNotNowButAppNavigationDoesNot() {
        let intro = usedApp()
        intro.present(from: .button)
        intro.closeForNavigation()
        intro.sheetDismissed()
        XCTAssertFalse(defaults.bool(forKey: AccountIntro.declinedKey))

        intro.present(from: .button)
        intro.showing = false // the swipe
        intro.sheetDismissed()
        XCTAssertTrue(defaults.bool(forKey: AccountIntro.declinedKey))
    }

    func testCreateRunsTheEngineFlowAndIsNotADecline() {
        let original = AccountIntro.createAccount
        defer { AccountIntro.createAccount = original }
        var created = 0
        AccountIntro.createAccount = { created += 1 }
        let intro = usedApp()
        intro.present(from: .button)
        intro.choose(.create)
        intro.sheetDismissed()
        XCTAssertEqual(created, 1)
        XCTAssertFalse(defaults.bool(forKey: AccountIntro.declinedKey))
    }

    func testOnlyOncePerLaunchAndNothingWhileUnavailable() {
        AccountIntro.isAvailable = false
        let off = usedApp()
        XCTAssertFalse(off.autoShowIfDue(openedForNotification: false, now: now))
        off.accountButtonTapped()
        XCTAssertFalse(off.showing)

        AccountIntro.isAvailable = true
        let intro = usedApp()
        XCTAssertTrue(intro.autoShowIfDue(openedForNotification: false, now: now))
        intro.choose(.signIn)
        intro.sheetDismissed()
        XCTAssertFalse(intro.autoShowIfDue(openedForNotification: false, now: now.addingTimeInterval(2 * day)))
    }

    func testSignedInBadgeShowsTheInitial() {
        XCTAssertNil(AccountBadgeState.signedOut.initial)
        XCTAssertEqual(AccountBadgeState.signedIn(name: " alex").initial, "A")
        XCTAssertNil(AccountBadgeState.signedIn(name: "  ").initial)
    }
}
