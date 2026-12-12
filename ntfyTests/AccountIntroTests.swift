// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// When the account intro opens by itself, and that Not now is remembered (DESIGN-account-sheet.md).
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
                        declined: Bool = false, lastAutoShown: Date? = nil) -> AccountIntroPolicy.Inputs {
        .init(launchCount: launches, firstLaunch: installedDaysAgo.map { now.addingTimeInterval(-$0 * day) },
              topicCount: topics, notificationCount: notifications, declined: declined, lastAutoShown: lastAutoShown,
              signedIn: false, whatsNewShownThisLaunch: false, openedForNotification: false, now: now)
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

    func testNeverTwiceADay() {
        XCTAssertFalse(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-60))))
        XCTAssertTrue(AccountIntroPolicy.shouldAutoShow(inputs(lastAutoShown: now.addingTimeInterval(-2 * day))))
    }

    private func usedApp() -> AccountIntro {
        defaults.set(4, forKey: ReviewPrompt.launchCountKey)
        defaults.set(now.addingTimeInterval(-10 * day), forKey: LaunchExperience.firstLaunchKey)
        return AccountIntro(defaults: defaults, topicCount: { 3 }, notificationCount: { 25 })
    }

    func testNotNowMeansNeverAutomaticallyButTheButtonStillOpensIt() {
        let intro = usedApp()
        XCTAssertTrue(intro.autoShowIfDue(openedForNotification: false, now: now))
        XCTAssertTrue(intro.showing)
        intro.choose(.notNow)
        intro.sheetDismissed()
        XCTAssertTrue(defaults.bool(forKey: AccountIntro.declinedKey))

        // A later launch, days on: still never by itself.
        let next = usedApp()
        XCTAssertFalse(next.autoShowIfDue(openedForNotification: false, now: now.addingTimeInterval(5 * day)))
        XCTAssertFalse(next.showing)
        next.accountButtonTapped()
        XCTAssertTrue(next.showing)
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
