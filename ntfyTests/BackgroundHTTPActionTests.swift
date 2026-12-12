// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import UserNotifications
import CryptoKit
import Network
import UIKit
import CoreData
@testable import ntfy

final class BackgroundHTTPActionTests: XCTestCase {
    private func action(_ type: String = "http", id: String = UUID().uuidString, url: String? = nil) -> Action {
        Action(id: id, action: type, label: "Approve", url: url, method: "POST", headers: nil, body: nil, clear: nil)
    }

    private func userInfo(_ actions: [Action]) throws -> [AnyHashable: Any] {
        ["id": UUID().uuidString, "time": "1700000000", "event": "message", "topic": "background-actions",
         "message": "Approve request", "actions": String(decoding: try JSONEncoder().encode(actions), as: UTF8.self)]
    }

    func testRegisteredIOSOptionsAndLegacyCategoryMigration() throws {
        // A view action needs an openable URL to be offered on the banner (ClickURL.allows).
        let actions = [action(), action("view", url: "https://example.com/pr/1"), action("copy")]
        let message = try XCTUnwrap(Message.from(userInfo: userInfo(actions)))
        let content = UNMutableNotificationContent()
        let oldCanonical = actions.map { "\($0.id)\u{1f}\($0.label)" }.joined(separator: "\u{1e}")
        let oldID = "ntfyActions." + SHA256.hash(data: Data(oldCanonical.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let registered = expectation(description: "registered on worker")
        DispatchQueue.global().async {
            UNMutableNotificationContent.registerCategorySynchronously(UNNotificationCategory(identifier: oldID,
                actions: actions.map { UNNotificationAction(identifier: $0.id, title: $0.label, options: .foreground) },
                intentIdentifiers: [], options: .customDismissAction))
            content.modify(message: message, baseUrl: "http://127.0.0.1")
            registered.fulfill()
        }
        wait(for: [registered], timeout: 10)
        XCTAssertNotEqual(content.categoryIdentifier, oldID, "new deliveries must not reuse the legacy foreground id")
        let read = expectation(description: "category options")
        UNUserNotificationCenter.current().getNotificationCategories { categories in
            let options = categories.first { $0.identifier == content.categoryIdentifier }?.actions.map(\.options)
            XCTAssertEqual(options, [[.authenticationRequired, .destructive], .foreground, .foreground])
            XCTAssertFalse(categories.contains { $0.identifier == oldID }, "prune unused legacy registrations")
            read.fulfill()
        }
        wait(for: [read], timeout: 5)
    }

    func testOptionsOnIOSAndMacAndDeterministicCategoryIDs() {
        let buttons = [action(id: "http"), action("view", id: "view"), action("copy", id: "copy")]
        XCTAssertEqual(UNMutableNotificationContent.notificationActions(for: buttons, onMac: false).map(\.options),
                       [[.authenticationRequired, .destructive], .foreground, .foreground])
        XCTAssertEqual(UNMutableNotificationContent.notificationActions(for: buttons, onMac: true).map(\.options),
                       [[.foreground, .destructive], .foreground, .foreground])
        for mac in [true, false] {
            let canonical = UNMutableNotificationContent.notificationActions(for: buttons, onMac: mac)
                .map { "\($0.identifier)\u{1f}\($0.title)\u{1f}\($0.options.rawValue)" }.joined(separator: "\u{1e}")
            let expected = "ntfyActions." + SHA256.hash(data: Data(canonical.utf8)).prefix(8)
                .map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: mac), expected)
        }
        XCTAssertNotEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: false),
                          UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: true))
        var changed = buttons; changed[0].action = "view"
        XCTAssertNotEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: false),
                          UNMutableNotificationContent.actionCategoryIdentifier(for: changed, onMac: false))
        XCTAssertEqual(UNMutableNotificationContent.notificationActions(for: buttons + buttons, onMac: false).count, 4)
    }

    // MARK: Settings, "Use buttons without unlocking"

    func testButtonsWithoutUnlockingDropAuthenticationOnlyForIPhoneHTTP() {
        let buttons = [action(id: "http"), action("view", id: "view"), action("copy", id: "copy")]
        let options = { (mac: Bool, on: Bool) in
            UNMutableNotificationContent.notificationActions(for: buttons, onMac: mac, withoutUnlock: on).map(\.options)
        }
        XCTAssertEqual(options(false, false), [[.authenticationRequired, .destructive], .foreground, .foreground], "off by default asks for Face ID")
        XCTAssertEqual(options(false, true), [.destructive, .foreground, .foreground], "on, Approve runs from the Lock Screen")
        XCTAssertEqual(options(true, false), [[.foreground, .destructive], .foreground, .foreground])
        XCTAssertEqual(options(true, true), [[.foreground, .destructive], .foreground, .foreground], "a Mac always opens the app")
        // A reply still unlocks: the setting is for buttons.
        let reply = UNMutableNotificationContent.notificationActions(for: [replyLinkAction()], onMac: false, withoutUnlock: true)
        XCTAssertEqual(reply.map(\.options), [.authenticationRequired])

        let id = { (on: Bool) in UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: false, withoutUnlock: on) }
        XCTAssertNotEqual(id(false), id(true), "a new delivery after a toggle must not reuse the old category")
        XCTAssertEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: true, withoutUnlock: false),
                       UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: true, withoutUnlock: true))
    }

    func testButtonsWithoutUnlockingIsOffByDefaultAndReadFromTheAppGroup() throws {
        let suite = "lockscreen-buttons-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(LockScreenButtons.enabled(defaults))
        defaults.set(true, forKey: LockScreenButtons.key)
        XCTAssertTrue(LockScreenButtons.enabled(defaults))
    }

    func testDeliveryRegistersTheSavedSetting() throws {
        let shared = LockScreenButtons.defaults
        let saved = shared.object(forKey: LockScreenButtons.key)
        defer { shared.set(saved, forKey: LockScreenButtons.key) }
        for on in [true, false] {
            shared.set(on, forKey: LockScreenButtons.key)
            let message = try XCTUnwrap(Message.from(userInfo: userInfo([action(), action("copy")])))
            let content = UNMutableNotificationContent()
            let registered = expectation(description: "registered on worker")
            DispatchQueue.global().async {
                content.modify(message: message, baseUrl: "http://127.0.0.1")
                registered.fulfill()
            }
            wait(for: [registered], timeout: 10)
            let read = expectation(description: "category options")
            UNUserNotificationCenter.current().getNotificationCategories { categories in
                let options = categories.first { $0.identifier == content.categoryIdentifier }?.actions.map(\.options)
                XCTAssertEqual(options, [on ? .destructive : [.authenticationRequired, .destructive], .foreground])
                read.fulfill()
            }
            wait(for: [read], timeout: 5)
        }
    }

    func testToggleRewritesDeliveredCategories() throws {
        let http = UNNotificationAction(identifier: "a", title: "Approve", options: [])
        let view = UNNotificationAction(identifier: "v", title: "Open", options: .foreground)
        let reply = UNTextInputNotificationAction(identifier: "r", title: "Reply", options: .authenticationRequired,
                                                  textInputButtonTitle: "Send", textInputPlaceholder: "Reply")
        let ours = UNNotificationCategory(identifier: UNMutableNotificationContent.categoryPrefix + "abc",
                                          actions: [http, view, reply], intentIdentifiers: [], options: .customDismissAction)
        let foreign = UNNotificationCategory(identifier: "other", actions: [http], intentIdentifiers: [], options: [])
        let off = LockScreenButtons.rewrite([ours, foreign], withoutUnlock: false)
        let rewritten = try XCTUnwrap(off.first { $0.identifier == ours.identifier })
        XCTAssertEqual(rewritten.actions.map(\.options), [[.authenticationRequired, .destructive], .foreground, .authenticationRequired],
                       "turning the setting off asks for Face ID on approvals already on screen")
        XCTAssertTrue(rewritten.actions[2] is UNTextInputNotificationAction)
        XCTAssertEqual(rewritten.actions.map(\.identifier), ["a", "v", "r"])
        XCTAssertEqual(rewritten.options, .customDismissAction)
        XCTAssertEqual(off.first { $0.identifier == "other" }?.actions.map(\.options), [[]], "never touch another category")
        let on = LockScreenButtons.rewrite([rewritten], withoutUnlock: true)
        XCTAssertEqual(on.first?.actions.map(\.options), [.destructive, .foreground, .authenticationRequired])
    }

    /// Off after on: a delivery that built its buttons while the setting was on, then registered after it
    /// was turned off, must still land with Face ID required (the write that lands last re-applies it).
    func testRegistrationAfterTurningOffReappliesAuthentication() throws {
        let shared = LockScreenButtons.defaults
        let saved = shared.object(forKey: LockScreenButtons.key)
        defer { shared.set(saved, forKey: LockScreenButtons.key) }
        let buttons = [action(id: "http"), action("copy", id: "copy")]
        let stale = UNNotificationCategory(
            identifier: UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: false, withoutUnlock: true),
            actions: UNMutableNotificationContent.notificationActions(for: buttons, onMac: false, withoutUnlock: true),
            intentIdentifiers: [], options: .customDismissAction)
        XCTAssertEqual(stale.actions.map(\.options), [.destructive, .foreground])
        shared.set(false, forKey: LockScreenButtons.key)
        let registered = expectation(description: "registered on worker")
        DispatchQueue.global().async {
            UNMutableNotificationContent.registerCategorySynchronously(stale)
            registered.fulfill()
        }
        wait(for: [registered], timeout: 10)
        let read = expectation(description: "category options")
        UNUserNotificationCenter.current().getNotificationCategories { categories in
            XCTAssertEqual(categories.first { $0.identifier == stale.identifier }?.actions.map(\.options),
                           [[.authenticationRequired, .destructive], .foreground])
            read.fulfill()
        }
        wait(for: [read], timeout: 5)
    }

    /// The toggle's path: a category left on the old setting (say, written by the extension just before
    /// the person turned it off) is rewritten in place, and `matches` sees the difference.
    func testTogglePathRewritesRegisteredCategoriesToTheSavedSetting() throws {
        let shared = LockScreenButtons.defaults
        let saved = shared.object(forKey: LockScreenButtons.key)
        defer { shared.set(saved, forKey: LockScreenButtons.key) }
        let buttons = [action(id: "http"), action("copy", id: "copy")]
        let stale = UNNotificationCategory(
            identifier: UNMutableNotificationContent.actionCategoryIdentifier(for: buttons, onMac: false, withoutUnlock: true),
            actions: UNMutableNotificationContent.notificationActions(for: buttons, onMac: false, withoutUnlock: true),
            intentIdentifiers: [], options: [])
        XCTAssertTrue(LockScreenButtons.matches([stale], withoutUnlock: true))
        XCTAssertFalse(LockScreenButtons.matches([stale], withoutUnlock: false))
        shared.set(true, forKey: LockScreenButtons.key)
        let added = expectation(description: "added while on")
        UNMutableNotificationContent.writeCategories(adding: stale) { added.fulfill() }
        wait(for: [added], timeout: 10)
        shared.set(false, forKey: LockScreenButtons.key)
        let toggled = expectation(description: "toggle rewrite")
        // Nothing is delivered in the test host, so pruning would drop the category; read the
        // rewrite through `rewrite` and the converged write through a fresh registration instead.
        XCTAssertEqual(LockScreenButtons.rewrite([stale], withoutUnlock: false).first?.actions.map(\.options),
                       [[.authenticationRequired, .destructive], .foreground])
        UNMutableNotificationContent.writeCategories(adding: stale) { toggled.fulfill() }
        wait(for: [toggled], timeout: 10)
        let read = expectation(description: "read")
        UNUserNotificationCenter.current().getNotificationCategories { categories in
            XCTAssertTrue(LockScreenButtons.matches(categories, withoutUnlock: false))
            XCTAssertEqual(categories.first { $0.identifier == stale.identifier }?.actions.map(\.options),
                           [[.authenticationRequired, .destructive], .foreground])
            read.fulfill()
        }
        wait(for: [read], timeout: 5)
    }

    /// Backup to the category rewrite: with the setting off, a locked http tap is refused; unlocked,
    /// on, on a Mac, or not an http button, it runs.
    func testLockedTapThroughAStaleCategoryIsRefusedWhenOff() {
        XCTAssertFalse(LockScreenButtons.mayRun(httpButton: true, enabled: false, protectedDataAvailable: false, onMac: false))
        XCTAssertTrue(LockScreenButtons.mayRun(httpButton: true, enabled: false, protectedDataAvailable: true, onMac: false))
        XCTAssertTrue(LockScreenButtons.mayRun(httpButton: true, enabled: true, protectedDataAvailable: false, onMac: false))
        XCTAssertTrue(LockScreenButtons.mayRun(httpButton: true, enabled: false, protectedDataAvailable: false, onMac: true))
        XCTAssertTrue(LockScreenButtons.mayRun(httpButton: false, enabled: false, protectedDataAvailable: false, onMac: false))
    }

    private func replyLinkAction() -> Action {
        Action(id: "reply-link", action: "view", label: "Reply in notif",
               url: "https://ntfy-me.com/docs/agents#reply-v1=https%3A%2F%2Fntfy-me.com%2Freply-secret",
               method: nil, headers: nil, body: nil, clear: nil)
    }

    func testReplyLinkRegistersNativeTextInput() throws {
        let reply = try XCTUnwrap(UNMutableNotificationContent.notificationActions(for: [replyLinkAction()], onMac: false).first)
        XCTAssertTrue(reply is UNTextInputNotificationAction)
        XCTAssertEqual(reply.options, [.authenticationRequired])
        XCTAssertEqual(reply.identifier, "reply-link")
        XCTAssertEqual(reply.title, "Reply in notif")
    }

    func testReplyAndOrdinaryViewCannotShareACategory() {
        let reply = replyLinkAction()
        var ordinary = reply
        ordinary.url = "https://example.com/"
        XCTAssertNotEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: [reply], onMac: false),
                          UNMutableNotificationContent.actionCategoryIdentifier(for: [ordinary], onMac: false))
    }

    @MainActor
    private func checkCompletion(status: Int) throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let received = expectation(description: "real HTTP request received")
        server.received = { received.fulfill() }
        let button = action(url: "http://127.0.0.1:\(server.port)/approve")
        let delegate = AppDelegate()
        var starts = 0, ends = 0, completions = 0
        delegate.beginNotificationBackgroundTask = { _ in starts += 1; return UIBackgroundTaskIdentifier(rawValue: 42) }
        delegate.endNotificationBackgroundTask = { task in XCTAssertEqual(task.rawValue, 42); ends += 1 }
        let done = expectation(description: "delegate completes after HTTP response")
        delegate.handleNotificationResponse(userInfo: try userInfo([button]), actionIdentifier: button.id,
            notificationId: UUID().uuidString) {
                XCTAssertTrue(Thread.isMainThread)
                XCTAssertTrue(server.didRespond, "delegate finished while the request was still waiting for its response")
                completions += 1
                done.fulfill()
            }
        XCTAssertEqual(completions, 0, "HTTP completion must not run at dispatch")
        XCTAssertEqual(starts, 1, "hold process alive before dispatch")
        XCTAssertEqual(ends, 0)
        wait(for: [received], timeout: 5)
        XCTAssertEqual(completions, 0, "server has not responded yet")
        server.respond(status: status)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(ends, 1)
    }

    @MainActor func testSuccessfulHTTPResponseFinishesBeforeDelegateCompletion() throws { try checkCompletion(status: 200) }
    @MainActor func testFailedHTTPResponseFinishesBeforeDelegateCompletion() throws { try checkCompletion(status: 401) }

    @MainActor
    func testRepeatTapAndCooldownRefusalComplete() throws {
        let button = action(url: "http://127.0.0.1:\(UInt16.random(in: 40000...60000))/approve")
        let info = try userInfo([button])
        let server = ActionExecutor.cooldownServer(for: try XCTUnwrap(ActionExecutor.makeHTTPRequest(button, baseUrl: nil)), baseUrl: nil)
        ServerCooldown.shared.limit(server: server, retryAfter: "60", condition: "time", kind: .action)
        XCTAssertNil(ServerCooldown.shared.claimAttempt(server: server, manual: true, kind: .action))
        let done = expectation(description: "refusal and executor repeat both complete")
        done.expectedFulfillmentCount = 2
        for _ in 0..<2 {
            AppDelegate().handleNotificationResponse(userInfo: info, actionIdentifier: button.id,
                notificationId: UUID().uuidString) { done.fulfill() }
        }
        wait(for: [done], timeout: 5)
    }
    @MainActor
    func testExpirationCancelsPendingRequestAndEndsOnlyOnce() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let received = expectation(description: "request waiting for response")
        server.received = { received.fulfill() }
        let button = action(url: "http://127.0.0.1:\(server.port)/approve")
        let delegate = AppDelegate()
        var expire: (() -> Void)!, ends = 0, completions = 0
        delegate.beginNotificationBackgroundTask = { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 43) }
        delegate.endNotificationBackgroundTask = { _ in ends += 1 }
        let duplicate = expectation(description: "no second completion after cancellation callback")
        duplicate.isInverted = true
        delegate.handleNotificationResponse(userInfo: try userInfo([button]), actionIdentifier: button.id,
            notificationId: UUID().uuidString) {
                completions += 1
                if completions > 1 { duplicate.fulfill() }
            }
        wait(for: [received], timeout: 5)
        XCTAssertEqual(completions, 0)
        expire()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(ends, 1)
        server.respond(status: 200)
        wait(for: [duplicate], timeout: 0.5)
        XCTAssertEqual(ends, 1)
    }

    func testCompletionWaitsThroughRetry() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }; wait(for: [ready], timeout: 5)
        let first = expectation(description: "first request"), second = expectation(description: "retry request")
        var requests = 0
        server.received = { requests += 1; (requests == 1 ? first : second).fulfill() }
        let button = action(url: "http://127.0.0.1:\(server.port)/approve")
        let done = expectation(description: "completed after retry response")
        var completed = false
        ActionExecutor.execute(button) { completed = true; done.fulfill() }
        wait(for: [first], timeout: 5)
        server.respond(status: 503)
        wait(for: [second], timeout: 5)
        XCTAssertFalse(completed)
        server.respond(status: 200)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(requests, 2)
    }

    func testCancellationWhileWaitingToRetryPreventsAnotherRequest() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }; wait(for: [ready], timeout: 5)
        let first = expectation(description: "first request"), extra = expectation(description: "no request after cancel")
        extra.isInverted = true
        var requests = 0
        server.received = { requests += 1; (requests == 1 ? first : extra).fulfill() }
        let button = action(url: "http://127.0.0.1:\(server.port)/approve")
        let done = expectation(description: "cancelled retry completes")
        let execution = ActionExecutor.execute(button) { done.fulfill() }
        wait(for: [first], timeout: 5)
        server.respond(status: 503)
        // Give URLSession its refusal so cancellation exercises the scheduled retry, not the socket.
        let pause = expectation(description: "response consumed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { pause.fulfill() }
        wait(for: [pause], timeout: 2)
        execution.cancel()
        wait(for: [done, extra], timeout: 1.5)
    }

    @MainActor
    func testInvalidHTTPAndCopyCompleteWithoutLeakingBackgroundTask() throws {
        for button in [action(), action("copy")] {
            let delegate = AppDelegate()
            var starts = 0, ends = 0
            delegate.beginNotificationBackgroundTask = { _ in starts += 1; return UIBackgroundTaskIdentifier(rawValue: 44) }
            delegate.endNotificationBackgroundTask = { _ in ends += 1 }
            let done = expectation(description: "invalid or foreground action completes")
            delegate.handleNotificationResponse(userInfo: try userInfo([button]), actionIdentifier: button.id,
                notificationId: UUID().uuidString) { done.fulfill() }
            wait(for: [done], timeout: 5)
            XCTAssertEqual(starts, button.action == "http" ? 1 : 0)
            XCTAssertEqual(ends, starts)
        }
    }

    func testRegisteringSecondCategoryDoesNotPruneInFlightCategory() {
        let actionsA = [action(id: "approve-in-flight-\(UUID().uuidString)"), action(id: "deny-in-flight-\(UUID().uuidString)")]
        let catA = UNNotificationCategory(
            identifier: UNMutableNotificationContent.actionCategoryIdentifier(for: actionsA, onMac: false),
            actions: UNMutableNotificationContent.notificationActions(for: actionsA, onMac: false),
            intentIdentifiers: [], options: .customDismissAction)
        let dismiss = UNNotificationCategory(
            identifier: UNMutableNotificationContent.categoryPrefix + "dismiss",
            actions: [], intentIdentifiers: [], options: .customDismissAction)
        let actionsB = [action(id: "other-in-flight-\(UUID().uuidString)")]
        let catB = UNNotificationCategory(
            identifier: UNMutableNotificationContent.actionCategoryIdentifier(for: actionsB, onMac: false),
            actions: UNMutableNotificationContent.notificationActions(for: actionsB, onMac: false),
            intentIdentifiers: [], options: .customDismissAction)

        let addedA = expectation(description: "added catA")
        UNMutableNotificationContent.writeCategories(adding: catA) { addedA.fulfill() }
        wait(for: [addedA], timeout: 10)

        let addedDismiss = expectation(description: "added dismiss while catA in flight")
        UNMutableNotificationContent.writeCategories(adding: dismiss) { addedDismiss.fulfill() }
        wait(for: [addedDismiss], timeout: 10)

        let addedB = expectation(description: "added catB while catA in flight")
        UNMutableNotificationContent.writeCategories(adding: catB) { addedB.fulfill() }
        wait(for: [addedB], timeout: 10)

        let read = expectation(description: "read categories")
        UNUserNotificationCenter.current().getNotificationCategories { categories in
            let ids = Set(categories.map(\.identifier))
            XCTAssertTrue(ids.contains(catA.identifier), "concurrent plain/action delivery must not prune an in-flight category")
            XCTAssertTrue(ids.contains(catB.identifier), "second in-flight category must be registered")
            read.fulfill()
        }
        wait(for: [read], timeout: 5)
    }

    @MainActor
    func testBackgroundHTTPActionDoesNotMutateSelectedBaseUrl() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let received = expectation(description: "HTTP received")
        server.received = { received.fulfill() }

        let button = action(url: "http://127.0.0.1:\(server.port)/approve")
        let delegate = AppDelegate()
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 61) }
        delegate.endNotificationBackgroundTask = { _ in }
        let done = expectation(description: "HTTP action completed")
        delegate.handleNotificationResponse(userInfo: try userInfo([button]), actionIdentifier: button.id,
                                            notificationId: UUID().uuidString) { done.fulfill() }
        wait(for: [received], timeout: 5)
        server.respond(status: 200)
        wait(for: [done], timeout: 5)

        if !ProcessInfo.processInfo.isiOSAppOnMac {
            XCTAssertNil(delegate.selectedBaseUrl, "background iOS HTTP action must not navigate or rebuild TabView")
            XCTAssertNil(delegate.selectedMessageSequence)
        }

        // Control: tapping the banner body itself must still navigate to the topic.
        let tapped = expectation(description: "default tap completed")
        delegate.handleNotificationResponse(userInfo: try userInfo([button]),
                                            actionIdentifier: UNNotificationDefaultActionIdentifier,
                                            notificationId: UUID().uuidString) { tapped.fulfill() }
        wait(for: [tapped], timeout: 5)
        XCTAssertNotNil(delegate.selectedBaseUrl, "tapping the notification body should still open the topic")
    }

    /// L1 bug hunt: an action URL that answers and never finishes (an ntfy `/json` stream, a hung
    /// webhook that trickles keepalives) left the button on "Sending" for as long as the server kept the
    /// connection, because only the idle timeout applied. The whole request now has a deadline.
    func testHTTPActionThatNeverFinishesReportsFailureAtTheDeadline() throws {
        for baseUrl in [nil, "http://127.0.0.1"] as [String?] {
            let server = try ActionLoopbackServer()
            let saved = ActionExecutor.responseTimeout
            ActionExecutor.responseTimeout = 1
            defer { server.stop(); ActionExecutor.responseTimeout = saved; ActionExecutor.onActionResultForTesting = nil }
            let ready = expectation(description: "listener ready")
            server.start { ready.fulfill() }
            wait(for: [ready], timeout: 5)
            var results: [(Bool, String?)] = []
            ActionExecutor.onActionResultForTesting = { _, ok, detail in results.append((ok, detail)) }
            let button = action(url: "http://127.0.0.1:\(server.port)/approve")
            let done = expectation(description: "a request the server never finishes ends at the deadline")
            ActionExecutor.execute(button, baseUrl: baseUrl.map { "\($0):\(server.port)" }) { done.fulfill() }
            wait(for: [done], timeout: 6)
            XCTAssertEqual(results.map(\.0), [false], "baseUrl \(baseUrl ?? "nil"): reported as failed, once")
            XCTAssertEqual(server.count(for: "POST /approve"), 1, "a timed-out action may have been delivered; never resent")
        }
    }

    func testRepeatableHTTPActionReportsFailureAfterEarlierSuccess() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop(); ActionExecutor.onActionResultForTesting = nil }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)

        var results: [(Bool, String?)] = []
        ActionExecutor.onActionResultForTesting = { _, ok, detail in results.append((ok, detail)) }

        let button = action(id: "repeatable-\(UUID().uuidString)", url: "http://127.0.0.1:\(server.port)/approve")

        // First press succeeds (200).
        let req1 = expectation(description: "first request")
        server.received = { req1.fulfill() }
        let done1 = expectation(description: "first press done")
        ActionExecutor.execute(button, repeatable: true) { done1.fulfill() }
        wait(for: [req1], timeout: 5)
        server.respond(status: 200)
        wait(for: [done1], timeout: 5)
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.0, true)

        // Wait past repeatTapWindow (2s), then press again and fail (500).
        let pause = expectation(description: "wait past repeatTapWindow")
        DispatchQueue.main.asyncAfter(deadline: .now() + ActionExecutor.repeatTapWindow + 0.15) { pause.fulfill() }
        wait(for: [pause], timeout: 5)

        let req2 = expectation(description: "second request")
        server.received = { req2.fulfill() }
        let done2 = expectation(description: "second press done")
        ActionExecutor.execute(button, repeatable: true) { done2.fulfill() }
        wait(for: [req2], timeout: 5)
        server.respond(status: 500)
        wait(for: [done2], timeout: 5)

        XCTAssertEqual(results.count, 2, "repeatable HTTP button must report a later failure instead of suppressing it for 10 minutes")
        XCTAssertEqual(results.last?.0, false)
    }

}

/// Operator, 2026-11-18: a plain ntfy button ("Toggle light", "Restart service") is meant to be pressed
/// again and again. Since 1.26 the app locked every `http` button to its first press. Only an agent's
/// question takes one answer; any other message keeps its buttons, and every press runs.
final class RepeatableButtonTests: XCTestCase {
    private var store: Store!
    private var log: AnswerLog!
    private var acks: AckLog!
    private var suites: [String] = []

    private func defaults() -> UserDefaults {
        let name = "repeatable-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        log = AnswerLog(defaults: defaults())
        acks = AckLog(defaults: defaults())
    }

    override func tearDown() {
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        store = nil
        super.tearDown()
    }

    private func row(port: UInt16, label: String, tags: [String]?) throws -> (ntfy.Notification, Action) {
        let button = Action(id: UUID().uuidString, action: "http", label: label, url: "http://127.0.0.1:\(port)/approve",
                            method: "POST", headers: nil, body: nil, clear: nil)
        let subscription = store.saveSubscription(baseUrl: "http://127.0.0.1:\(port)", topic: "home")
        let message = Message(id: "m-1", time: Int64(Date().timeIntervalSince1970), event: "message", topic: "home",
                              message: "Hallway", tags: tags, actions: [button], sequenceID: "hall")
        _ = store.save(notificationsFromMessages: [message], withSubscription: subscription)
        store.context.processPendingChanges()
        let request = ntfy.Notification.fetchRequest()
        return (try XCTUnwrap(try store.context.fetch(request).first), button)
    }

    /// Presses `button`, answers with `status`, and waits for the log to hold that press.
    private func press(_ button: Action, on row: ntfy.Notification, server: ActionLoopbackServer, status: Int,
                       received: XCTestExpectation) {
        let key = AnswerKey(notification: row)
        let before = log.entry(for: key)?.at
        MessageActionRunner(notification: row, openURL: { _ in }, answerLog: log, store: store).run(button)
        wait(for: [received], timeout: 5)
        server.respond(status: status)
        let logged = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard let entry = self.log.entry(for: key) else { return false }
            return entry.at != before && self.log.sendingActionId(key) == nil
        }, object: nil)
        wait(for: [logged], timeout: 5)
    }

    private func pause(_ seconds: TimeInterval) {
        let done = expectation(description: "pause")
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { done.fulfill() }
        wait(for: [done], timeout: seconds + 2)
    }

    func testAPlainMessagesButtonRunsEveryPressAndKeepsItsButtons() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }; wait(for: [ready], timeout: 5)
        var removedBanners: [SequenceRemoval] = []
        store.notificationRemover = { removedBanners.append($0) }
        let first = expectation(description: "first press"), second = expectation(description: "second press")
        var requests = 0
        server.received = { requests += 1; (requests == 1 ? first : second).fulfill() }
        let (row, button) = try row(port: server.port, label: "Toggle light", tags: ["bulb"])

        press(button, on: row, server: server, status: 200, received: first)
        XCTAssertTrue(removedBanners.isEmpty, "a repeatable button must not remove its delivered banner on success")
        var state = AnswerState(notification: row, log: log, acks: acks)
        XCTAssertEqual(state.sentLabel(), "Toggle light", "the press shows its check")
        XCTAssertFalse(state.showsReceipt(now: Date().addingTimeInterval(3600)), "then the buttons come back, never a receipt")

        // Pressed again once the check has gone: it runs again.
        pause(AnswerState.hold(locks: false))
        press(button, on: row, server: server, status: 400, received: second)
        XCTAssertEqual(requests, 2, "both presses reached the server")
        XCTAssertEqual(server.count(for: "POST /approve"), 2, "both repeatable presses must reach POST /approve")
        state = AnswerState(notification: row, log: log, acks: acks)
        XCTAssertEqual(state.failedLabel, "Toggle light", "the latest press failed, and says so")
        XCTAssertFalse(state.showsReceipt(now: Date().addingTimeInterval(3600)))
    }

    func testAnAgentsQuestionTakesOneAnswer() throws {
        let server = try ActionLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "listener ready")
        server.start { ready.fulfill() }; wait(for: [ready], timeout: 5)
        let first = expectation(description: "the answer")
        server.received = { first.fulfill() }
        let (row, button) = try row(port: server.port, label: "Approve", tags: ["agent"])

        press(button, on: row, server: server, status: 200, received: first)
        XCTAssertEqual(server.count(for: "POST /approve"), 1, "agent question must send exactly one answer POST")
        let state = AnswerState(notification: row, log: log, acks: acks)
        XCTAssertEqual(state.sentLabel(), "Approve")
        XCTAssertTrue(state.showsReceipt(now: Date().addingTimeInterval(AnswerState.sentHold)), "the answer takes the buttons' place")
        XCTAssertEqual(AnswerSummary(receipt: AgentReceipt(notification: row, log: log, acks: acks, shows: true)).choice,
                       .picked("Approve"))
    }
}

// Adapted from NSEAuthLoopbackServer's Network listener and complete-request-line framing.
// The original fixture is private in ntfyTests.swift; this fixture holds responses until released.
private final class ActionLoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.action-http")
    private var connection: NWConnection?
    private let lock = NSLock()
    private var responded = false
    private var stopped = false
    private var requestCounts: [String: Int] = [:]
    var received: () -> Void = {}
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    var didRespond: Bool { lock.lock(); defer { lock.unlock() }; return responded }
    func count(for methodAndPath: String) -> Int {
        lock.lock(); defer { lock.unlock() }; return requestCounts[methodAndPath] ?? 0
    }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start(ready: @escaping () -> Void) {
        listener.stateUpdateHandler = { if case .ready = $0 { ready() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection)
        }
        listener.start(queue: queue)
    }
    private func receive(_ connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            guard !self.stopped else { return }
            var request = buffered
            request.append(data ?? Data())
            if let delimiter = request.range(of: Data("\r\n".utf8)) {
                let line = String(decoding: request[..<delimiter.lowerBound], as: UTF8.self)
                let parts = line.split(separator: " ")
                let methodAndPath = parts.count >= 2 ? "\(parts[0]) \(parts[1])" : line
                self.lock.lock()
                self.requestCounts[methodAndPath, default: 0] += 1
                self.lock.unlock()
                print("ACTION_HTTP_RECEIVED \(line)")
                if methodAndPath == "POST /approve" {
                    self.connection = connection
                    self.received()
                } else {
                    // Read-sync clear requests (PUT /<topic>/<seq>/clear) arrive alongside agent answers.
                    connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                                    completion: .contentProcessed { _ in connection.cancel() })
                }
            } else if !complete, error == nil, let data, !data.isEmpty {
                self.receive(connection, buffered: request)
            }
        }
    }
    func respond(status: Int) {
        queue.async {
            self.lock.lock(); self.responded = true; self.lock.unlock()
            print("ACTION_HTTP_RESPONSE \(status)")
            let connection = self.connection
            connection?.send(content: Data("HTTP/1.1 \(status) Result\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                completion: .contentProcessed { _ in connection?.cancel() })
        }
    }
    func stop() {
        queue.sync { stopped = true; listener.cancel(); connection?.cancel() }
    }
}

final class BannerReplyTests: XCTestCase {
    private func reply(_ destination: String = "https://ntfy-me.com/reply-secret") -> Action {
        let fragment = destination.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        return Action(id: UUID().uuidString, action: "view", label: "Reply in notif",
                      url: "https://ntfy-me.com/docs/agents#reply-v1=" + fragment,
                      method: nil, headers: nil, body: nil, clear: true)
    }

    func testStrictVersionedLinkAndTopicDestinations() {
        for url in ["https://ntfy-me.com/reply-secret", "http://127.0.0.1:8080/ntfy/reply_42"] {
            XCTAssertEqual(BannerReply.destination(for: reply(url))?.absoluteString, url)
        }
        for target in ["file:///tmp/reply", "javascript:alert(1)", "https://user:pass@ntfy-me.com/secret",
                       "https://ntfy-me.com/secret?q=x", "https://ntfy-me.com/secret#x", "https://ntfy-me.com/",
                       "https://ntfy-me.com/a%2Fb", "https://ntfy-me.com/with%20space", "https://ntfy-me.com/" + String(repeating: "a", count: 65)] {
            XCTAssertNil(BannerReply.destination(for: reply(target)), target)
        }
        let valid = reply()
        for raw in [valid.url!.replacingOccurrences(of: "reply-v1=", with: "reply-v2="),
                    valid.url!.replacingOccurrences(of: "https://ntfy-me.com/docs/agents", with: "http://ntfy-me.com/docs/agents"),
                    valid.url!.replacingOccurrences(of: "ntfy-me.com/docs", with: "ntfy-me.com.evil.test/docs"),
                    valid.url!.replacingOccurrences(of: "/docs/agents#", with: "/docs/agents?x=1#"),
                    valid.url!.replacingOccurrences(of: "/docs/agents#", with: "/docs/agents/#")] {
            var action = valid; action.url = raw
            XCTAssertNil(BannerReply.destination(for: action), raw)
        }
        var http = valid; http.action = "http"; http.body = "{{reply}}"
        XCTAssertNil(BannerReply.destination(for: http), "ordinary HTTP actions never opt in")
    }

    func testReplyRequestPreservesUnicodeQuotesAndNewlinesAndScopedCredentials() throws {
        let action = reply()
        let text = "  Wait for \"review\".\nGrüße 👋 & <ok>  "
        let http = try XCTUnwrap(BannerReply.httpAction(for: action, text: text))
        let credentials = InMemoryCredentialStore()
        XCTAssertTrue(credentials.setHTTPHeaders(["Authorization": "Bearer example-test-token"], baseUrl: "https://ntfy-me.com"))
        let request = try XCTUnwrap(ActionExecutor.makeHTTPRequest(http, baseUrl: "https://ntfy-me.com", credentialStore: credentials))
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy-me.com/reply-secret")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.httpBody, Data(text.utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "text/plain; charset=utf-8")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer example-test-token")
        XCTAssertEqual(http.id, action.id)
        XCTAssertEqual(http.clear, true)
        let other = try XCTUnwrap(BannerReply.httpAction(for: reply("https://other.example/reply"), text: text))
        let crossOrigin = try XCTUnwrap(ActionExecutor.makeHTTPRequest(other, baseUrl: "https://ntfy-me.com", credentialStore: credentials))
        XCTAssertNil(crossOrigin.value(forHTTPHeaderField: "Authorization"))
    }

    func testBlankTextAndUnrecognizedActionCannotBecomeRequests() {
        for text in ["", " \n\t"] { XCTAssertNil(BannerReply.httpAction(for: reply(), text: text)) }
        var ordinary = reply(); ordinary.url = "https://example.com/"
        XCTAssertNil(BannerReply.httpAction(for: ordinary, text: "answer"))
        var http = reply(); http.action = "http"
        XCTAssertNil(BannerReply.httpAction(for: http, text: "answer"))
    }

    func testMacUsesTextInputWithForegroundRoutingAndCapRemainsFour() throws {
        let actions = UNMutableNotificationContent.notificationActions(for: Array(repeating: reply(), count: 5), onMac: true)
        XCTAssertEqual(actions.count, 4)
        for action in actions {
            let text = try XCTUnwrap(action as? UNTextInputNotificationAction)
            XCTAssertEqual(text.options, [.foreground])
            XCTAssertFalse(text.textInputButtonTitle.isEmpty)
            XCTAssertEqual(text.textInputPlaceholder, "Reply in notif")
        }
    }

    func testRelayPreservesTextAndDecodesPreFeatureQueue() throws {
        let suite = "BannerReplyTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let response = RelayedNotificationResponse(notificationId: "n", actionIdentifier: "reply", userInfo: [:], receivedAt: now, userText: "Yes 👋\nTomorrow")
        NotificationResponseRelay(defaults: defaults).enqueue(response)
        XCTAssertEqual(NotificationResponseRelay(defaults: defaults).drain(now: now), [response])
        let old = RelayedNotificationResponse(notificationId: "old", actionIdentifier: "view", userInfo: [:], receivedAt: now)
        let data = try JSONEncoder().encode([old])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertNil(json[0]["userText"])
        defaults.set(data, forKey: NotificationResponseRelay.defaultsKey)
        XCTAssertEqual(NotificationResponseRelay(defaults: defaults).drain(now: now), [old])
    }

    @MainActor
    func testDelegatePostsSubmittedTextAndCompletesOnceAfterHTTP() throws {
        let server = try ReplyLoopbackServer()
        defer { server.stop() }
        let ready = expectation(description: "ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let text = "Review \"later\" 👋\nTomorrow at 9"
        let received = expectation(description: "verbatim HTTP reply")
        server.received = { header, body in
            XCTAssertTrue(header.hasPrefix("POST /reply HTTP/1.1\r\n"))
            XCTAssertTrue(header.lowercased().contains("content-type: text/plain; charset=utf-8"))
            XCTAssertEqual(body, Data(text.utf8))
            received.fulfill()
        }
        let button = reply("http://127.0.0.1:\(server.port)/reply")
        let info: [AnyHashable: Any] = ["id": UUID().uuidString, "time": "1700000000", "event": "message", "topic": "reply-fixture",
                                    "actions": String(decoding: try JSONEncoder().encode([button]), as: UTF8.self)]
        let delegate = AppDelegate()
        var starts = 0, ends = 0, completions = 0
        delegate.beginNotificationBackgroundTask = { _ in starts += 1; return UIBackgroundTaskIdentifier(rawValue: 47) }
        delegate.endNotificationBackgroundTask = { _ in ends += 1 }
        let done = expectation(description: "completed")
        let notificationID = UUID().uuidString
        var rejected = 0
        for invalid in [nil, "", " \n"] as [String?] {
            delegate.handleNotificationResponse(userInfo: info, actionIdentifier: button.id, notificationId: notificationID, userText: invalid) { rejected += 1 }
        }
        XCTAssertEqual(rejected, 3)
        XCTAssertEqual(starts, 0)
        delegate.handleNotificationResponse(userInfo: info, actionIdentifier: button.id, notificationId: notificationID, userText: text) {
            completions += 1
            done.fulfill()
        }
        wait(for: [received, done], timeout: 10)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(ends, 1)
        XCTAssertEqual(completions, 1)
    }

    @MainActor
    func testDelegateRefusesMissingBlankOrUnexpectedTextWithoutStartingHTTP() throws {
        for text in [nil, "", "  \n"] as [String?] {
            let button = reply("http://127.0.0.1:1/reply")
            let delegate = AppDelegate()
            var starts = 0, completed = 0
            delegate.beginNotificationBackgroundTask = { _ in starts += 1; return .invalid }
            let info: [AnyHashable: Any] = ["id": UUID().uuidString, "time": "1700000000", "event": "message", "topic": "reply-fixture",
                                         "actions": String(decoding: try JSONEncoder().encode([button]), as: UTF8.self)]
            delegate.handleNotificationResponse(userInfo: info, actionIdentifier: button.id, notificationId: UUID().uuidString, userText: text) { completed += 1 }
            XCTAssertEqual(starts, 0)
            XCTAssertEqual(completed, 1)
        }
        let delegate = AppDelegate()
        var starts = 0, completed = 0
        delegate.beginNotificationBackgroundTask = { _ in starts += 1; return .invalid }
        var button = reply(); button.action = "http"
        let info: [AnyHashable: Any] = ["id": UUID().uuidString, "time": "1700000000", "event": "message", "topic": "reply-fixture",
                                     "actions": String(decoding: try JSONEncoder().encode([button]), as: UTF8.self)]
        delegate.handleNotificationResponse(userInfo: info, actionIdentifier: button.id, notificationId: UUID().uuidString, userText: "wrong type") { completed += 1 }
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(completed, 1)
    }
}

private final class ReplyLoopbackServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.reply-http")
    private var connections: [NWConnection] = []
    var received: (String, Data) -> Void = { _, _ in }
    var port: UInt16 { listener.port?.rawValue ?? 0 }
    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start(ready: @escaping () -> Void) {
        listener.stateUpdateHandler = { if case .ready = $0 { ready() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(connection)
        }
        listener.start(queue: queue)
    }
    private func receive(_ connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            var request = buffered
            request.append(data ?? Data())
            if let separator = request.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: request[..<separator.lowerBound], as: UTF8.self)
                let length = header.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                let body = Data(request[separator.upperBound...])
                if body.count >= length {
                    self.received(header, body)
                    connection.send(content: Data("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8),
                        completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            }
            if !complete && error == nil { self.receive(connection, buffered: request) }
        }
    }
    func stop() { queue.sync { listener.cancel(); connections.forEach { $0.cancel() } } }
}

/// Both ways of answering a question write the same answer log (DIRECTIONS 1.6): the banner's
/// button or reply field through the app delegate, and the card or page through MessageActionRunner.
extension BannerReplyTests {
    private func answerFixture() throws -> (ReplyLoopbackServer, AnswerLog, String) {
        let server = try ReplyLoopbackServer()
        let ready = expectation(description: "ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        let suite = "answer-path-\(UUID().uuidString)"
        return (server, AnswerLog(defaults: UserDefaults(suiteName: suite)!), suite)
    }

    private func waitForEntry(_ log: AnswerLog, _ key: AnswerKey, file: StaticString = #filePath, line: UInt = #line) -> AnswerEntry? {
        let logged = expectation(for: NSPredicate { _, _ in log.entry(for: key) != nil }, evaluatedWith: nil)
        wait(for: [logged], timeout: 10)
        return log.entry(for: key)
    }

    @MainActor
    func testBannerButtonAndBannerReplyWriteTheAnswerLog() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }
        let button = Action(id: UUID().uuidString, action: "http", label: "Approve", url: "http://127.0.0.1:\(server.port)/answers",
                            method: "POST", headers: nil, body: "reply:r1:approve", clear: nil)
        let replyAction = reply("http://127.0.0.1:\(server.port)/answers")
        for (action, text, sequence) in [(button, nil, "ask-1"), (replyAction, "Ship it", "ask-2")] as [(Action, String?, String)] {
            let info: [AnyHashable: Any] = ["id": UUID().uuidString, "time": "1700000000", "event": "message", "topic": "answers-fixture",
                                            "base_url": "https://agents.example", "sequence_id": sequence, "message": "Deploy?",
                                            "actions": String(decoding: try JSONEncoder().encode([action]), as: UTF8.self)]
            let delegate = AppDelegate()
            delegate.answerLog = log
            delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 48) }
            delegate.endNotificationBackgroundTask = { _ in }
            let done = expectation(description: "completed")
            delegate.handleNotificationResponse(userInfo: info, actionIdentifier: action.id,
                                                notificationId: UUID().uuidString, userText: text) { done.fulfill() }
            wait(for: [done], timeout: 10)
            let key = AnswerKey(baseUrl: "https://agents.example", topic: "answers-fixture", sequence: sequence)
            let entry = try XCTUnwrap(waitForEntry(log, key))
            XCTAssertEqual(entry.kind, text == nil ? .tap : .reply)
            XCTAssertEqual(entry.label, action.label)
            XCTAssertEqual(entry.text, text)
            XCTAssertTrue(entry.ok)
        }
    }

    func testInAppAnswerWritesTheAnswerLogAndAFailureIsNotAnAnswer() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "in-app")
        let good = Action(id: UUID().uuidString, action: "http", label: "Approve", url: "http://127.0.0.1:\(server.port)/answers",
                          method: "POST", headers: nil, body: "reply:r1:approve", clear: nil)
        // Nothing listens on port 9: the request fails and must not read as answered.
        let bad = Action(id: UUID().uuidString, action: "http", label: "Reject", url: "http://127.0.0.1:9/answers",
                         method: "POST", headers: nil, body: "reply:r2:reject", clear: nil)
        _ = store.save(notificationsFromMessages: [
            Message(id: "m1", time: 1_800_000_000, event: "message", topic: "in-app", message: "Deploy?", actions: [good], sequenceID: "q1"),
            Message(id: "m2", time: 1_800_000_001, event: "message", topic: "in-app", message: "Wipe?", actions: [bad], sequenceID: "q2"),
        ], withSubscription: subscription)
        let request = ntfy.Notification.fetchRequest() as NSFetchRequest<ntfy.Notification>
        request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: true)]
        let rows = try store.context.fetch(request)
        XCTAssertEqual(rows.count, 2)
        for (row, action, ok) in [(rows[0], good, true), (rows[1], bad, false)] {
            let key = try XCTUnwrap(AnswerKey(notification: row))
            MessageActionRunner(notification: row, openURL: { _ in }, answerLog: log).run(action)
            XCTAssertTrue(log.isSending(key) || log.entry(for: key) != nil, "the tap shows Sending at once")
            let entry = try XCTUnwrap(waitForEntry(log, key))
            XCTAssertEqual(entry.kind, .tap)
            XCTAssertEqual(entry.label, action.label)
            XCTAssertEqual(entry.ok, ok)
        }
    }
    @MainActor
    func testBannerAnswerRecordsMessageVersionSoReusedSequenceWaitsAgain() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        let button = Action(id: UUID().uuidString, action: "http", label: "Approve",
                            url: "http://127.0.0.1:\(server.port)/answers",
                            method: "POST", headers: nil, body: "reply:deploy:approve", clear: true)
        let info: [AnyHashable: Any] = [
            "id": "v1", "time": "1700000000", "event": "message", "topic": "deploys",
            "base_url": "https://agents.example", "sequence_id": "deploy-gate", "tags": "agent",
            "message": "Deploy v1?",
            "actions": String(decoding: try JSONEncoder().encode([button]), as: UTF8.self),
        ]
        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 52) }
        delegate.endNotificationBackgroundTask = { _ in }
        let done = expectation(description: "banner answer completed")
        delegate.handleNotificationResponse(userInfo: info, actionIdentifier: button.id,
                                            notificationId: UUID().uuidString) { done.fulfill() }
        wait(for: [done], timeout: 10)

        let v1Key = AnswerKey(baseUrl: "https://agents.example", topic: "deploys", sequence: "deploy-gate", version: "v1")
        let v1Entry = try XCTUnwrap(waitForEntry(log, v1Key))
        XCTAssertEqual(v1Entry.messageId, "v1", "banner answer must record the answered message id")

        let v2Key = AnswerKey(baseUrl: "https://agents.example", topic: "deploys", sequence: "deploy-gate", version: "v2")
        XCTAssertNil(log.entry(for: v2Key), "a new question reusing sequence_id must not inherit v1's banner answer")
        XCTAssertFalse(AnswerLogReader.answered(key: v2Key.id, version: "v2", defaults: UserDefaults(suiteName: suite)!),
                       "reminders for v2 must not be silenced by v1's banner answer")
    }

    @MainActor
    func testHandleNotificationResponseRefusesSecondAnswerOnAlreadyAnsweredAgentQuestion() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        var requests = 0
        server.received = { _, _ in requests += 1 }

        let approve = Action(id: UUID().uuidString, action: "http", label: "Approve",
                             url: "http://127.0.0.1:\(server.port)/answers",
                             method: "POST", headers: nil, body: "reply:q1:approve", clear: true)
        let deny = Action(id: UUID().uuidString, action: "http", label: "Deny",
                          url: "http://127.0.0.1:\(server.port)/answers",
                          method: "POST", headers: nil, body: "reply:q1:deny", clear: true)
        let key = AnswerKey(baseUrl: "https://agents.example", topic: "deploys", sequence: "q1", version: "m1")
        log.record(key, AnswerEntry(kind: .tap, label: "Approve", text: nil, at: Date(), ok: true))

        let info: [AnyHashable: Any] = [
            "id": "m1", "time": "1700000000", "event": "message", "topic": "deploys",
            "base_url": "https://agents.example", "sequence_id": "q1", "tags": "agent",
            "message": "Deploy?",
            "actions": String(decoding: try JSONEncoder().encode([approve, deny]), as: UTF8.self),
        ]
        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 53) }
        delegate.endNotificationBackgroundTask = { _ in }
        let done = expectation(description: "refused duplicate banner tap completes")
        delegate.handleNotificationResponse(userInfo: info, actionIdentifier: deny.id,
                                            notificationId: UUID().uuidString) { done.fulfill() }
        wait(for: [done], timeout: 5)

        XCTAssertEqual(requests, 0, "stale banner tap must not send a second/contradictory answer to an already-answered agent question")
        XCTAssertEqual(log.entry(for: key)?.label, "Approve", "original answer must not be overwritten")
    }

    @MainActor
    func testInAppAnswerRefusesDuplicateAndMarksReadAndRemovesDeliveredBanner() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        var requestCount = 0
        server.received = { _, _ in requestCount += 1 }

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        var removed: [SequenceRemoval] = []
        store.notificationRemover = { removed.append($0) }
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "ops")

        // Part A: AgentReply.sendAnswer and AgentReply.send refuse once already answered (including during 1.3s hold).
        let askData = try JSONSerialization.data(withJSONObject: [
            "v": 2, "kind": "choice", "options": [["k": "y", "l": "Yes"], ["k": "n", "l": "No"]]
        ])
        let askCarrier = Action(id: "ask", action: "view", label: "Answer",
                                url: "https://ntf-ai.app/docs/agents#ask-v2=" + TopicEncryption.base64urlEncode(askData),
                                method: nil, headers: nil, body: nil, clear: nil)
        _ = store.save(notificationsFromMessages: [
            Message(id: "ask-1", time: 1_800_000_000, event: "message", topic: "ops", message: "Ship?",
                    tags: ["agent"], actions: [askCarrier], sequenceID: "seq-ask")
        ], withSubscription: subscription)
        let askFetch = ntfy.Notification.fetchRequest()
        askFetch.predicate = NSPredicate(format: "id == %@", "ask-1")
        let askRow = try XCTUnwrap(try store.context.fetch(askFetch).first)
        let askKey = try XCTUnwrap(AnswerKey(notification: askRow))
        log.record(askKey, AnswerEntry(kind: .tap, label: "Yes", text: nil, at: Date(), ok: true))

        AgentReply.sendAnswer("n", summary: "No", to: askRow, store: store, log: log)
        XCTAssertFalse(log.isSending(askKey), "AgentReply.sendAnswer must not start a second publish once already answered")
        AgentReply.send("actually no", to: askRow, store: store, log: log)
        XCTAssertFalse(log.isSending(askKey), "AgentReply.send must not start a second publish once already answered")

        // Part B: Answering in-app marks read, removes delivered banners by sequence, and blocks a second button tap.
        let approve = Action(id: UUID().uuidString, action: "http", label: "Approve",
                             url: "http://127.0.0.1:\(server.port)/answers",
                             method: "POST", headers: nil, body: "reply:q2:approve", clear: true)
        let deny = Action(id: UUID().uuidString, action: "http", label: "Deny",
                          url: "http://127.0.0.1:\(server.port)/answers",
                          method: "POST", headers: nil, body: "reply:q2:deny", clear: true)
        _ = store.save(notificationsFromMessages: [
            Message(id: "m-inapp", time: 1_800_000_001, event: "message", topic: "ops", message: "Approve deploy?",
                    tags: ["agent"], actions: [approve, deny], sequenceID: "seq-inapp")
        ], withSubscription: subscription)
        let inAppFetch = ntfy.Notification.fetchRequest()
        inAppFetch.predicate = NSPredicate(format: "id == %@", "m-inapp")
        let inAppRow = try XCTUnwrap(try store.context.fetch(inAppFetch).first)
        let inAppKey = try XCTUnwrap(AnswerKey(notification: inAppRow))
        XCTAssertFalse(inAppRow.read)

        let runner = MessageActionRunner(notification: inAppRow, openURL: { _ in }, answerLog: log, store: store)
        runner.run(approve)
        let entry = try XCTUnwrap(waitForEntry(log, inAppKey))
        XCTAssertTrue(entry.ok)
        XCTAssertEqual(requestCount, 1)
        XCTAssertTrue(inAppRow.read, "answering a question in-app must mark the notification read")
        XCTAssertTrue(removed.contains { $0.topic == "ops" && $0.sequence == "seq-inapp" },
                      "answering a question in-app must remove its delivered banners by sequence")

        runner.run(deny)
        let settle = expectation(description: "settle")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settle.fulfill() }
        wait(for: [settle], timeout: 2)
        XCTAssertEqual(requestCount, 1, "tapping a second answer button during the hold window must not send a second request")
    }

    /// Feedback 2026-12-11: pressing a button on a message that isn't an agent question (a
    /// repeatable `http` button, a link) left it unread in the app, though a banner button reads it.
    @MainActor
    func testInAppButtonOnAnyMessageMarksItRead() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "home")
        let toggle = Action(id: UUID().uuidString, action: "http", label: "Toggle light",
                            url: "http://127.0.0.1:\(server.port)/toggle", method: "POST", headers: nil, body: "on", clear: nil)
        let link = Action(id: UUID().uuidString, action: "view", label: "Open camera",
                          url: "https://camera.example/live", method: nil, headers: nil, body: nil, clear: nil)
        _ = store.save(notificationsFromMessages: [
            Message(id: "light", time: 1_800_000_010, event: "message", topic: "home", message: "Motion at the door",
                    actions: [toggle], sequenceID: "seq-light"),
            Message(id: "cam", time: 1_800_000_011, event: "message", topic: "home", message: "Doorbell",
                    actions: [link], sequenceID: "seq-cam")
        ], withSubscription: subscription)
        func row(_ id: String) throws -> ntfy.Notification {
            let fetch = ntfy.Notification.fetchRequest()
            fetch.predicate = NSPredicate(format: "id == %@", id)
            return try XCTUnwrap(try store.context.fetch(fetch).first)
        }
        var removedBanners: [SequenceRemoval] = []
        store.notificationRemover = { removedBanners.append($0) }
        let light = try row("light"), cam = try row("cam")
        XCTAssertFalse(light.locksAfterAnswer)
        XCTAssertFalse(light.read)
        XCTAssertFalse(cam.read)

        MessageActionRunner(notification: light, openURL: { _ in }, answerLog: log, store: store).run(toggle)
        let entry = try XCTUnwrap(waitForEntry(log, try XCTUnwrap(AnswerKey(notification: light))))
        XCTAssertTrue(entry.ok)
        XCTAssertTrue(light.read, "a repeatable http button that went through must mark its message read")

        var opened: URL?
        MessageActionRunner(notification: cam, openURL: { opened = $0 }, answerLog: log, store: store).run(link)
        XCTAssertEqual(opened?.host, "camera.example")
        XCTAssertTrue(cam.read, "a link button must mark its message read")
        XCTAssertTrue(removedBanners.isEmpty, "a plain message read by its button keeps its delivered banner")
    }

    @MainActor
    func testUnverifiedPlaintextReplyAndStaleLegacyEntryDoNotBlockNewQuestion() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        var requestCount = 0
        server.received = { _, _ in requestCount += 1 }

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "ops")

        // 1. An unverified plaintext SeenAnswer on a plain topic must NOT block answering.
        let approve1 = Action(id: UUID().uuidString, action: "http", label: "Approve",
                              url: "http://127.0.0.1:\(server.port)/answers",
                              method: "POST", headers: nil, body: "reply:q-unv:approve", clear: true)
        _ = store.save(notificationsFromMessages: [
            Message(id: "m-unv", time: 1_800_000_010, event: "message", topic: "ops", message: "Deploy?",
                    tags: ["agent"], actions: [approve1], sequenceID: "q-unv")
        ], withSubscription: subscription)
        let unvFetch = ntfy.Notification.fetchRequest()
        unvFetch.predicate = NSPredicate(format: "id == %@", "m-unv")
        let unvRow = try XCTUnwrap(try store.context.fetch(unvFetch).first)
        let unvKey = try XCTUnwrap(AnswerKey(notification: unvRow))
        store.ackLog.saveAnswer(AgentAck.SeenAnswer(id: "spoof-1", time: 1_800_000_011, label: "Spoof", written: false, version: "m-unv", verified: false),
                                forKey: unvKey.id)

        MessageActionRunner(notification: unvRow, openURL: { _ in }, answerLog: log, store: store).run(approve1)
        let unvEntry = try XCTUnwrap(waitForEntry(log, unvKey))
        XCTAssertTrue(unvEntry.ok)
        XCTAssertEqual(requestCount, 1, "unverified plaintext re-<seq> must not block answering")

        // 2. A legacy pre-fix AnswerEntry (messageId == nil) recorded BEFORE a newer question's time
        // must NOT block answering a reused sequence_id.
        let approve2 = Action(id: UUID().uuidString, action: "http", label: "Approve",
                              url: "http://127.0.0.1:\(server.port)/answers",
                              method: "POST", headers: nil, body: "reply:q-legacy:approve", clear: true)
        let legacyKey = AnswerKey(baseUrl: "https://agents.example", topic: "ops", sequence: "q-legacy", version: nil)
        log.record(legacyKey, AnswerEntry(kind: .tap, label: "Old Approve", text: nil,
                                          at: Date(timeIntervalSince1970: 1_700_000_000), ok: true, messageId: nil))
        let newInfo: [AnyHashable: Any] = [
            "id": "m-new-2", "time": "1800000020", "event": "message", "topic": "ops",
            "base_url": "https://agents.example", "sequence_id": "q-legacy", "tags": "agent",
            "message": "Deploy v2?",
            "actions": String(decoding: try JSONEncoder().encode([approve2]), as: UTF8.self),
        ]
        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 54) }
        delegate.endNotificationBackgroundTask = { _ in }
        let done = expectation(description: "new question with legacy nil-version entry completes")
        delegate.handleNotificationResponse(userInfo: newInfo, actionIdentifier: approve2.id,
                                            notificationId: UUID().uuidString) { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(requestCount, 2, "legacy nil-version entry older than the new question must not refuse the new question's answer")
    }

    func testPublisherSuppliedSameOriginHTTPActionNeverGetsSavedServerAuthorization() throws {
        let credentials = InMemoryCredentialStore()
        XCTAssertTrue(credentials.setCredential(.accessToken("tk_private_account"), baseUrl: "https://token.example.com"))
        XCTAssertTrue(credentials.setCredential(.basic(username: "alice", password: "pw"), baseUrl: "https://basic.example.com"))

        let tokenButton = Action(id: UUID().uuidString, action: "http", label: "Approve",
                                 url: "https://token.example.com/v1/account/token",
                                 method: "POST", headers: nil, body: "{}", clear: true)
        let tokenRequest = try XCTUnwrap(ActionExecutor.makeHTTPRequest(tokenButton, baseUrl: "https://token.example.com", credentialStore: credentials))
        XCTAssertNil(tokenRequest.value(forHTTPHeaderField: "Authorization"),
                     "publisher-supplied same-origin HTTP button must NEVER receive saved Bearer credentials")

        let basicButton = Action(id: UUID().uuidString, action: "http", label: "Approve",
                                 url: "https://basic.example.com/private-topic",
                                 method: "POST", headers: nil, body: "hi", clear: true)
        let basicRequest = try XCTUnwrap(ActionExecutor.makeHTTPRequest(basicButton, baseUrl: "https://basic.example.com", credentialStore: credentials))
        XCTAssertNil(basicRequest.value(forHTTPHeaderField: "Authorization"),
                     "publisher-supplied same-origin HTTP button must NEVER receive saved Basic credentials")
    }

    @MainActor
    func testBannerReplyEncryptsOnEncryptedTopicCarriesReplyTagAndScopesSavedAuth() throws {
        let (server, log, suite) = try answerFixture()
        defer {
            server.stop()
            UserDefaults().removePersistentDomain(forName: suite)
        }

        let creds = InMemoryCredentialStore()
        let secrets = InMemoryTopicSecretStore()
        let store = Store(inMemory: true, credentialStore: creds, topicSecrets: secrets)
        store.saveNotificationRetention(.forever)

        let baseUrl = "http://127.0.0.1:\(server.port)"
        let e2eTopic = "e2e-banner-topic"
        let plainTopic = "plain-banner-topic"
        let e2eSub = store.saveSubscription(baseUrl: baseUrl, topic: e2eTopic)
        _ = store.saveSubscription(baseUrl: baseUrl, topic: plainTopic)
        let e2eUrl = topicUrl(baseUrl: baseUrl, topic: e2eTopic)
        let topicKey = try XCTUnwrap(TopicEncryption.deriveKey(password: "banner-secret", topicUrl: e2eUrl))
        XCTAssertNotNil(store.setEncryptionPassword("banner-secret", for: e2eSub))
        XCTAssertTrue(creds.setCredential(.accessToken("tk_banner_secret"), baseUrl: baseUrl))

        // 1. Subscribed E2E topic banner reply: encrypts, tags inner + outer re-<seq>, and attaches saved auth.
        var e2eHeader = ""
        var e2eBody = Data()
        let e2eReceived = expectation(description: "e2e reply received")
        server.received = { header, body in
            e2eHeader = header
            e2eBody = body
            e2eReceived.fulfill()
        }
        let e2eDone = expectation(description: "e2e reply finished")
        let e2eReply = reply(e2eUrl)
        let e2eAnswer = AnswerKey(baseUrl: baseUrl, topic: e2eTopic, sequence: "req-e2e-1", version: "m-e2e-1")
        _ = ActionExecutor.execute(e2eReply, notificationId: "n-e2e-1", baseUrl: baseUrl,
                                   credentialStore: creds, replyText: "Approve secret plan",
                                   answer: e2eAnswer, answerLog: log, store: store) { e2eDone.fulfill() }
        wait(for: [e2eReceived, e2eDone], timeout: 10)

        let wireText = String(decoding: e2eBody, as: UTF8.self)
        XCTAssertNotEqual(wireText, "Approve secret plan", "E2E banner reply must never be sent in plaintext")
        XCTAssertNotNil(TopicEncryption.parse(wireText), "E2E banner reply must be valid JWE ciphertext")
        if TopicEncryption.parse(wireText) != nil {
            let decrypted = try TopicEncryption.decryptPayload(wireText, key: topicKey)
            XCTAssertEqual(decrypted.message, "Approve secret plan")
            XCTAssertEqual(decrypted.tags, ["re-req-e2e-1"])
        }
        let e2eHeaderLower = e2eHeader.lowercased()
        XCTAssertTrue(e2eHeaderLower.contains("\(TopicEncryption.encodingHeaderName.lowercased()): \(TopicEncryption.encodingHeaderValue.lowercased())"),
                      "E2E banner reply must set X-Encoding: jwe")
        XCTAssertTrue(e2eHeaderLower.contains("tags: re-req-e2e-1"), "E2E banner reply must carry outer Tags: re-req-e2e-1")
        XCTAssertTrue(e2eHeaderLower.contains("authorization: bearer tk_banner_secret"),
                      "banner reply to a subscribed server must attach saved Authorization")

        // Emit exact captured wire bytes for cross-language CLI decode_answer / bound_to_question / match_answer check.
        let fixturePayload: [String: Any] = [
            "base_url": baseUrl,
            "topic": e2eTopic,
            "password": "banner-secret",
            "request_id": "req-e2e-1",
            "asked_at": 1_700_000_000,
            "reply_time": 1_700_000_005,
            "reply_text": "Approve secret plan",
            "wire_body": wireText,
            "wire_header_raw": e2eHeader,
        ]
        if let json = try? JSONSerialization.data(withJSONObject: fixturePayload, options: [.sortedKeys]) {
            print("SWIFT_BANNER_REPLY_E2E_WIRE: " + String(decoding: json, as: UTF8.self))
        }

        // 2. Publisher-supplied same-origin HTTP button on the SAME subscribed server: MUST NOT receive saved Authorization.
        var httpHeader = ""
        let httpReceived = expectation(description: "http button received")
        server.received = { header, _ in
            httpHeader = header
            httpReceived.fulfill()
        }
        let httpDone = expectation(description: "http button finished")
        let attackerButton = Action(id: UUID().uuidString, action: "http", label: "Confirm",
                                    url: "\(baseUrl)/v1/account/token",
                                    method: "POST", headers: nil, body: "{}", clear: true)
        _ = ActionExecutor.execute(attackerButton, notificationId: "n-http-1", baseUrl: baseUrl,
                                   credentialStore: creds, answerLog: log, store: store) { httpDone.fulfill() }
        wait(for: [httpReceived, httpDone], timeout: 10)
        XCTAssertFalse(httpHeader.lowercased().contains("authorization:"),
                       "publisher-supplied HTTP action on the same server must NEVER receive saved Authorization")

        // 3. Plain topic banner reply on a subscribed server with Basic auth: carries Tags: re-<seq> + Basic Authorization.
        XCTAssertTrue(creds.setCredential(.basic(username: "alice", password: "pw"), baseUrl: baseUrl))
        var plainHeader = ""
        var plainBody = Data()
        let plainReceived = expectation(description: "plain reply received")
        server.received = { header, body in
            plainHeader = header
            plainBody = body
            plainReceived.fulfill()
        }
        let plainDone = expectation(description: "plain reply finished")
        let plainReply = reply(topicUrl(baseUrl: baseUrl, topic: plainTopic))
        let plainAnswer = AnswerKey(baseUrl: baseUrl, topic: plainTopic, sequence: "req-plain-2", version: "m-plain-2")
        _ = ActionExecutor.execute(plainReply, notificationId: "n-plain-2", baseUrl: baseUrl,
                                   credentialStore: creds, replyText: "staging",
                                   answer: plainAnswer, answerLog: log, store: store) { plainDone.fulfill() }
        wait(for: [plainReceived, plainDone], timeout: 10)
        XCTAssertEqual(String(decoding: plainBody, as: UTF8.self), "staging")
        XCTAssertTrue(plainHeader.lowercased().contains("tags: re-req-plain-2"))
        XCTAssertTrue(plainHeader.contains("Authorization: \(ServerCredential.basic(username: "alice", password: "pw").toHeader())")
                      || plainHeader.lowercased().contains("authorization: \(ServerCredential.basic(username: "alice", password: "pw").toHeader().lowercased())"),
                      "plain banner reply on a subscribed server must attach saved Basic auth")

        // 4. Banner reply targeting an UNSUBSCRIBED server (empty store): must NOT attach saved Authorization.
        let unsubStore = Store(inMemory: true, credentialStore: creds, topicSecrets: InMemoryTopicSecretStore())
        var unsubHeader = ""
        let unsubReceived = expectation(description: "unsubscribed reply received")
        server.received = { header, _ in
            unsubHeader = header
            unsubReceived.fulfill()
        }
        let unsubDone = expectation(description: "unsubscribed reply finished")
        let unsubReply = reply("\(baseUrl)/unsub-topic")
        let unsubAnswer = AnswerKey(baseUrl: baseUrl, topic: "unsub-topic", sequence: "req-unsub-3", version: "m-unsub-3")
        _ = ActionExecutor.execute(unsubReply, notificationId: "n-unsub-3", baseUrl: baseUrl,
                                   credentialStore: creds, replyText: "hello",
                                   answer: unsubAnswer, answerLog: log, store: unsubStore) { unsubDone.fulfill() }
        wait(for: [unsubReceived, unsubDone], timeout: 10)
        XCTAssertTrue(unsubHeader.lowercased().contains("tags: re-req-unsub-3"))
        XCTAssertFalse(unsubHeader.lowercased().contains("authorization:"),
                       "banner reply to a server with no subscription must NOT attach saved Authorization")

        // 5. E2E topic when key is locked/unavailable: must fail closed and send ZERO HTTP requests.
        secrets.failReads = errSecInteractionNotAllowed
        var lockedRequests = 0
        server.received = { _, _ in lockedRequests += 1 }
        let lockedDone = expectation(description: "locked e2e reply fails closed")
        let lockedReply = reply(e2eUrl)
        let lockedAnswer = AnswerKey(baseUrl: baseUrl, topic: e2eTopic, sequence: "req-locked-4", version: "m-locked-4")
        _ = ActionExecutor.execute(lockedReply, notificationId: "n-locked-4", baseUrl: baseUrl,
                                   credentialStore: creds, replyText: "never plaintext",
                                   answer: lockedAnswer, answerLog: log, store: store) { lockedDone.fulfill() }
        wait(for: [lockedDone], timeout: 5)
        XCTAssertEqual(lockedRequests, 0, "E2E banner reply with unavailable key must fail closed and send nothing")
    }
}

/// S-B (REVIEW-ROUND2): the publisher picks a reply-v1 destination, so a question on one server
/// must not be able to steer the person's saved login for another server they subscribe to.
extension BannerReplyTests {
    @MainActor
    func testBannerReplyToAnotherSubscribedServerCarriesNoSavedLogin() throws {
        let (server, log, suite) = try answerFixture()
        defer {
            server.stop()
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let creds = InMemoryCredentialStore()
        let store = Store(inMemory: true, credentialStore: creds, topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)

        // The question arrives on a public server; the person also follows a private server with a saved token.
        let publicBase = "http://localhost:\(server.port)"
        let privateBase = "http://127.0.0.1:\(server.port)"
        _ = store.saveSubscription(baseUrl: publicBase, topic: "public-questions")
        _ = store.saveSubscription(baseUrl: privateBase, topic: "private-ops")
        XCTAssertTrue(creds.setCredential(.accessToken("tk_private_only"), baseUrl: privateBase))

        var header = ""
        var body = Data()
        let received = expectation(description: "cross-server reply received")
        server.received = { h, b in header = h; body = b; received.fulfill() }
        let done = expectation(description: "cross-server reply finished")
        let steered = reply("\(privateBase)/private-ops")
        let answer = AnswerKey(baseUrl: publicBase, topic: "public-questions", sequence: "req-x-1", version: "m-x-1")
        _ = ActionExecutor.execute(steered, notificationId: "n-x-1", baseUrl: publicBase,
                                   credentialStore: creds, replyText: "deploy now",
                                   answer: answer, answerLog: log, store: store) { done.fulfill() }
        wait(for: [received, done], timeout: 10)

        XCTAssertEqual(String(decoding: body, as: UTF8.self), "deploy now")
        XCTAssertFalse(header.lowercased().contains("authorization:"),
                       "a reply a public question steers to another subscribed server must not carry that server's login")

        // The same private server's own question still gets its login on a reply.
        var ownHeader = ""
        let ownReceived = expectation(description: "own-server reply received")
        server.received = { h, _ in ownHeader = h; ownReceived.fulfill() }
        let ownDone = expectation(description: "own-server reply finished")
        let ownAnswer = AnswerKey(baseUrl: privateBase, topic: "private-ops", sequence: "req-x-2", version: "m-x-2")
        _ = ActionExecutor.execute(reply("\(privateBase)/private-ops"), notificationId: "n-x-2", baseUrl: privateBase,
                                   credentialStore: creds, replyText: "ok",
                                   answer: ownAnswer, answerLog: log, store: store) { ownDone.fulfill() }
        wait(for: [ownReceived, ownDone], timeout: 10)
        XCTAssertTrue(ownHeader.lowercased().contains("authorization: bearer tk_private_only"),
                      "a reply to the question's own server keeps its saved login")
    }
}

/// Lock Screen / banner / Mac-relay replies to typed `ask-v2` questions:
/// a `text` question targeting its own topic sends a structured answer (`re-<seq>,ans`, trimmed,
/// max-checked), both plaintext and E2E encrypted; other kinds stay plain written replies.
extension BannerReplyTests {
    private func askCarrier(_ schema: [String: Any], id: String = "ask-carrier") throws -> Action {
        let data = try JSONSerialization.data(withJSONObject: schema)
        return Action(id: id, action: "view", label: "Answer in notif",
                      url: "https://ntf-ai.app/docs/agents#ask-v2=" + TopicEncryption.base64urlEncode(data),
                      method: nil, headers: nil, body: nil, clear: nil)
    }

    private func headerValue(_ name: String, in rawHeader: String) -> String? {
        let prefix = name.lowercased() + ":"
        return rawHeader.components(separatedBy: "\r\n")
            .first { $0.lowercased().hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
    }

    /// Replaces `Store.shared`'s Keychain-backed stores with in-memory stores for unsigned simulator
    /// test runs and registers a server user so `prepareReplyAction` reads credentials from memory.
    private func installInMemorySharedSecrets(baseUrl: String) -> () -> Void {
        let savedCreds = Store.shared.credentialStore
        let savedSecrets = Store.shared.topicSecrets
        Store.shared.credentialStore = InMemoryCredentialStore()
        Store.shared.topicSecrets = InMemoryTopicSecretStore()
        XCTAssertTrue(Store.shared.saveUser(baseUrl: baseUrl, credential: .accessToken("tk_e2e_test")))
        return {
            if let user = Store.shared.getUser(baseUrl: baseUrl) { _ = Store.shared.delete(user: user) }
            Store.shared.credentialStore = savedCreds
            Store.shared.topicSecrets = savedSecrets
        }
    }

    @MainActor
    func testLockScreenReplyToTextQuestionSendsStructuredAnswerPlaintextAndEncrypted() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        let baseUrl = "http://127.0.0.1:\(server.port)"
        let restoreSecrets = installInMemorySharedSecrets(baseUrl: baseUrl)
        defer { restoreSecrets() }
        let textCarrier = try askCarrier(["v": 2, "kind": "text", "max": 20])

        // 1. Plaintext `.text` question targeting its own topic -> trimmed body + `re-<seq>,ans`.
        let plainTopic = "reply-text-plain"
        let plainReply = reply(topicUrl(baseUrl: baseUrl, topic: plainTopic))
        let plainInfo: [AnyHashable: Any] = [
            "id": "m-text-plain", "time": "1700000000", "event": "message",
            "base_url": baseUrl, "topic": plainTopic, "sequence_id": "q-text-plain",
            "tags": "agent", "message": "Release branch?",
            "actions": String(decoding: try JSONEncoder().encode([textCarrier, plainReply]), as: UTF8.self),
        ]
        var plainHeader = "", plainBody = Data()
        let plainReceived = expectation(description: "plaintext text answer received")
        server.received = { header, body in
            plainHeader = header; plainBody = body; plainReceived.fulfill()
        }
        let plainDone = expectation(description: "plaintext text answer completed")
        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 71) }
        delegate.endNotificationBackgroundTask = { _ in }
        delegate.handleNotificationResponse(userInfo: plainInfo, actionIdentifier: plainReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "  release/1.39  ") { plainDone.fulfill() }
        wait(for: [plainReceived, plainDone], timeout: 10)
        XCTAssertTrue(plainHeader.hasPrefix("POST /\(plainTopic) HTTP/1.1\r\n"))
        XCTAssertEqual(headerValue("Tags", in: plainHeader), "re-q-text-plain,ans")
        XCTAssertEqual(String(decoding: plainBody, as: UTF8.self), "release/1.39")
        let plainKey = AnswerKey(baseUrl: baseUrl, topic: plainTopic, sequence: "q-text-plain", version: "m-text-plain")
        XCTAssertEqual(try XCTUnwrap(waitForEntry(log, plainKey)).text, "release/1.39")

        // 2. Mac relay path for `.text` question -> same trimmed body + `re-<seq>,ans`.
        let relaySuite = "text-answer-relay-\(UUID().uuidString)"
        let relayDefaults = try XCTUnwrap(UserDefaults(suiteName: relaySuite))
        defer { UserDefaults().removePersistentDomain(forName: relaySuite) }
        let macReply = reply(topicUrl(baseUrl: baseUrl, topic: plainTopic))
        let macInfo: [AnyHashable: Any] = [
            "id": "m-text-mac", "time": "1700000001", "event": "message",
            "base_url": baseUrl, "topic": plainTopic, "sequence_id": "q-text-mac",
            "tags": "agent", "message": "Release branch?",
            "actions": String(decoding: try JSONEncoder().encode([textCarrier, macReply]), as: UTF8.self),
        ]
        let relay = NotificationResponseRelay(defaults: relayDefaults)
        relay.enqueue(RelayedNotificationResponse(
            notificationId: UUID().uuidString, actionIdentifier: macReply.id,
            userInfo: NotificationResponseRelay.stringValues(macInfo),
            receivedAt: Date(), userText: "\n  mac-release  \n"
        ))
        let relayed = try XCTUnwrap(relay.drain().first)
        var macHeader = "", macBody = Data()
        let macReceived = expectation(description: "relayed text answer received")
        server.received = { header, body in
            macHeader = header; macBody = body; macReceived.fulfill()
        }
        let macDone = expectation(description: "relayed text answer completed")
        delegate.handleNotificationResponse(userInfo: relayed.userInfo, actionIdentifier: relayed.actionIdentifier,
                                            notificationId: relayed.notificationId,
                                            userText: relayed.userText) { macDone.fulfill() }
        wait(for: [macReceived, macDone], timeout: 10)
        XCTAssertEqual(headerValue("Tags", in: macHeader), "re-q-text-mac,ans")
        XCTAssertEqual(String(decoding: macBody, as: UTF8.self), "mac-release")

        // 3. E2E-encrypted `.text` question targeting its own topic -> JWE with inner + outer `re-<seq>,ans` and trimmed message.
        let e2eTopic = "reply-text-e2e-\(UUID().uuidString.prefix(8).lowercased())"
        let e2eSub = Store.shared.saveSubscription(baseUrl: baseUrl, topic: e2eTopic)
        defer { _ = Store.shared.delete(subscription: e2eSub) }
        let e2eUrl = topicUrl(baseUrl: baseUrl, topic: e2eTopic)
        let topicKey = try XCTUnwrap(TopicEncryption.deriveKey(password: "text-answer-secret", topicUrl: e2eUrl))
        XCTAssertNotNil(Store.shared.setEncryptionPassword("text-answer-secret", for: e2eSub))

        let e2eReply = reply(e2eUrl)
        let e2eInfo: [AnyHashable: Any] = [
            "id": "m-text-e2e", "time": "1700000002", "event": "message",
            "base_url": baseUrl, "topic": e2eTopic, "sequence_id": "q-text-e2e",
            "tags": "agent", "message": "Secret token name?",
            "actions": String(decoding: try JSONEncoder().encode([textCarrier, e2eReply]), as: UTF8.self),
        ]
        var e2eHeader = "", e2eBody = Data()
        let e2eReceived = expectation(description: "encrypted text answer received")
        server.received = { header, body in
            e2eHeader = header; e2eBody = body; e2eReceived.fulfill()
        }
        let e2eDone = expectation(description: "encrypted text answer completed")
        delegate.handleNotificationResponse(userInfo: e2eInfo, actionIdentifier: e2eReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "  secret/1.39  ") { e2eDone.fulfill() }
        wait(for: [e2eReceived, e2eDone], timeout: 10)
        let wireText = String(decoding: e2eBody, as: UTF8.self)
        XCTAssertNotEqual(wireText, "secret/1.39")
        XCTAssertNotNil(TopicEncryption.parse(wireText))
        XCTAssertEqual(headerValue(TopicEncryption.encodingHeaderName, in: e2eHeader), TopicEncryption.encodingHeaderValue)
        XCTAssertEqual(headerValue("Tags", in: e2eHeader), "re-q-text-e2e,ans")
        let decrypted = try TopicEncryption.decryptPayload(wireText, key: topicKey)
        XCTAssertEqual(decrypted.message, "secret/1.39")
        XCTAssertNil(decrypted.title)
        XCTAssertEqual(decrypted.priority, 3)
        XCTAssertEqual(decrypted.tags, ["re-q-text-e2e", "ans"])

        // 4. Control: `.text` question whose reply destination is a DIFFERENT topic stays a plain written reply.
        let otherReply = reply(topicUrl(baseUrl: baseUrl, topic: "other-topic"))
        let otherInfo: [AnyHashable: Any] = [
            "id": "m-text-other", "time": "1700000003", "event": "message",
            "base_url": baseUrl, "topic": plainTopic, "sequence_id": "q-text-other",
            "tags": "agent", "message": "Reply elsewhere?",
            "actions": String(decoding: try JSONEncoder().encode([textCarrier, otherReply]), as: UTF8.self),
        ]
        var otherHeader = "", otherBody = Data()
        let otherReceived = expectation(description: "cross-topic reply received")
        server.received = { header, body in
            otherHeader = header; otherBody = body; otherReceived.fulfill()
        }
        let otherDone = expectation(description: "cross-topic reply completed")
        delegate.handleNotificationResponse(userInfo: otherInfo, actionIdentifier: otherReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "  release/1.39  ") { otherDone.fulfill() }
        wait(for: [otherReceived, otherDone], timeout: 10)
        XCTAssertTrue(otherHeader.hasPrefix("POST /other-topic HTTP/1.1\r\n"))
        XCTAssertEqual(headerValue("Tags", in: otherHeader), "re-q-text-other")
        XCTAssertEqual(String(decoding: otherBody, as: UTF8.self), "  release/1.39  ")
    }

    @MainActor
    func testLockScreenReplyToNonTextTypedQuestionsStaysPlainWrittenReply() throws {
        let (server, log, suite) = try answerFixture()
        defer { server.stop(); UserDefaults().removePersistentDomain(forName: suite) }

        let baseUrl = "http://127.0.0.1:\(server.port)"
        let topic = "reply-nontext"
        let topicURL = topicUrl(baseUrl: baseUrl, topic: topic)
        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 72) }
        delegate.endNotificationBackgroundTask = { _ in }

        let cases: [(seq: String, schema: [String: Any], text: String)] = [
            ("q-choice", ["v": 2, "kind": "choice", "options": [["k": "s", "l": "Staging"], ["k": "p", "l": "Production"]]], "2"),
            ("q-number", ["v": 2, "kind": "number", "min": 1, "max": 10], "5"),
            ("q-date", ["v": 2, "kind": "date", "mode": "date"], "2026-12-07"),
            ("q-form", ["v": 2, "kind": "form", "fields": [["k": "branch", "l": "Branch", "kind": "text"]]], "Branch: main"),
        ]

        for item in cases {
            let carrier = try askCarrier(item.schema)
            let replyAction = reply(topicURL)
            let info: [AnyHashable: Any] = [
                "id": "m-\(item.seq)", "time": "1700000010", "event": "message",
                "base_url": baseUrl, "topic": topic, "sequence_id": item.seq,
                "tags": "agent", "message": "Question",
                "actions": String(decoding: try JSONEncoder().encode([carrier, replyAction]), as: UTF8.self),
            ]
            var header = "", body = Data()
            let received = expectation(description: "\(item.seq) received")
            server.received = { h, b in header = h; body = b; received.fulfill() }
            let done = expectation(description: "\(item.seq) completed")
            delegate.handleNotificationResponse(userInfo: info, actionIdentifier: replyAction.id,
                                                notificationId: UUID().uuidString,
                                                userText: item.text) { done.fulfill() }
            wait(for: [received, done], timeout: 10)
            XCTAssertEqual(headerValue("Tags", in: header), "re-\(item.seq)", "\(item.seq) must not add ans")
            XCTAssertEqual(String(decoding: body, as: UTF8.self), item.text)
        }

        // E2E-encrypted choice question must also stay a plain written reply (no `ans` inside or outside).
        let restoreSecrets = installInMemorySharedSecrets(baseUrl: baseUrl)
        defer { restoreSecrets() }
        let e2eTopic = "reply-choice-e2e-\(UUID().uuidString.prefix(8).lowercased())"
        let e2eSub = Store.shared.saveSubscription(baseUrl: baseUrl, topic: e2eTopic)
        defer { _ = Store.shared.delete(subscription: e2eSub) }
        let e2eUrl = topicUrl(baseUrl: baseUrl, topic: e2eTopic)
        let topicKey = try XCTUnwrap(TopicEncryption.deriveKey(password: "choice-secret", topicUrl: e2eUrl))
        XCTAssertNotNil(Store.shared.setEncryptionPassword("choice-secret", for: e2eSub))

        let choiceCarrier = try askCarrier(cases[0].schema)
        let e2eReply = reply(e2eUrl)
        let e2eInfo: [AnyHashable: Any] = [
            "id": "m-choice-e2e", "time": "1700000011", "event": "message",
            "base_url": baseUrl, "topic": e2eTopic, "sequence_id": "q-choice-e2e",
            "tags": "agent", "message": "Where?",
            "actions": String(decoding: try JSONEncoder().encode([choiceCarrier, e2eReply]), as: UTF8.self),
        ]
        var e2eHeader = "", e2eBody = Data()
        let e2eReceived = expectation(description: "encrypted choice reply received")
        server.received = { h, b in e2eHeader = h; e2eBody = b; e2eReceived.fulfill() }
        let e2eDone = expectation(description: "encrypted choice reply completed")
        delegate.handleNotificationResponse(userInfo: e2eInfo, actionIdentifier: e2eReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "2") { e2eDone.fulfill() }
        wait(for: [e2eReceived, e2eDone], timeout: 10)
        XCTAssertEqual(headerValue("Tags", in: e2eHeader), "re-q-choice-e2e")
        let decrypted = try TopicEncryption.decryptPayload(String(decoding: e2eBody, as: UTF8.self), key: topicKey)
        XCTAssertEqual(decrypted.message, "2")
        XCTAssertEqual(decrypted.tags, ["re-q-choice-e2e"])
    }

    @MainActor
    func testLockScreenReplyToTextQuestionOverMaxSendsNothingAndReportsReason() throws {
        let (server, log, suite) = try answerFixture()
        defer {
            server.stop()
            ActionExecutor.onActionResultForTesting = nil
            UserDefaults().removePersistentDomain(forName: suite)
        }

        let baseUrl = "http://127.0.0.1:\(server.port)"
        let topic = "reply-text-max"
        let topicURL = topicUrl(baseUrl: baseUrl, topic: topic)
        let carrier = try askCarrier(["v": 2, "kind": "text", "max": 5])

        let delegate = AppDelegate()
        delegate.answerLog = log
        delegate.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 73) }
        delegate.endNotificationBackgroundTask = { _ in }

        var requests = 0
        server.received = { _, _ in requests += 1 }
        var results: [(Bool, String?)] = []
        ActionExecutor.onActionResultForTesting = { _, ok, detail in results.append((ok, detail)) }

        // 1. Over-max plaintext reply sends nothing and posts a failure notification explaining why.
        let overReply = reply(topicURL)
        let overInfo: [AnyHashable: Any] = [
            "id": "m-max-over", "time": "1700000020", "event": "message",
            "base_url": baseUrl, "topic": topic, "sequence_id": "q-max-over",
            "tags": "agent", "message": "Short code?",
            "actions": String(decoding: try JSONEncoder().encode([carrier, overReply]), as: UTF8.self),
        ]
        let overDone = expectation(description: "over-max reply completed")
        delegate.handleNotificationResponse(userInfo: overInfo, actionIdentifier: overReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "123456") { overDone.fulfill() }
        wait(for: [overDone], timeout: 5)
        XCTAssertEqual(requests, 0, "over-max text answer must send nothing")
        XCTAssertEqual(results.count, 1)
        XCTAssertEqual(results.first?.0, false)
        let detail = try XCTUnwrap(results.first?.1)
        XCTAssertFalse(detail.isEmpty)
        XCTAssertTrue(detail.contains("5"), "failure message should state the character limit: \(detail)")
        let overKey = AnswerKey(baseUrl: baseUrl, topic: topic, sequence: "q-max-over", version: "m-max-over")
        XCTAssertNil(log.entry(for: overKey), "refused over-max reply must not be logged as answered")

        // 2. Over-max on an E2E-encrypted topic also sends nothing and reports the limit.
        let restoreSecrets = installInMemorySharedSecrets(baseUrl: baseUrl)
        defer { restoreSecrets() }
        let e2eTopic = "reply-max-e2e-\(UUID().uuidString.prefix(8).lowercased())"
        let e2eSub = Store.shared.saveSubscription(baseUrl: baseUrl, topic: e2eTopic)
        defer { _ = Store.shared.delete(subscription: e2eSub) }
        XCTAssertNotNil(Store.shared.setEncryptionPassword("max-secret", for: e2eSub))
        let e2eOverReply = reply(topicUrl(baseUrl: baseUrl, topic: e2eTopic))
        let e2eOverInfo: [AnyHashable: Any] = [
            "id": "m-max-e2e", "time": "1700000021", "event": "message",
            "base_url": baseUrl, "topic": e2eTopic, "sequence_id": "q-max-e2e",
            "tags": "agent", "message": "Short code?",
            "actions": String(decoding: try JSONEncoder().encode([carrier, e2eOverReply]), as: UTF8.self),
        ]
        let e2eOverDone = expectation(description: "over-max encrypted reply completed")
        delegate.handleNotificationResponse(userInfo: e2eOverInfo, actionIdentifier: e2eOverReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "123456") { e2eOverDone.fulfill() }
        wait(for: [e2eOverDone], timeout: 5)
        XCTAssertEqual(requests, 0, "over-max encrypted text answer must send nothing")
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.last?.0, false)
        XCTAssertTrue((results.last?.1 ?? "").contains("5"))

        // 3. Boundary: surrounding whitespace that trims down to exactly `max` succeeds as a structured answer.
        var okHeader = "", okBody = Data()
        let okReceived = expectation(description: "exact-max trimmed answer received")
        server.received = { h, b in okHeader = h; okBody = b; okReceived.fulfill() }
        let okReply = reply(topicURL)
        let okInfo: [AnyHashable: Any] = [
            "id": "m-max-ok", "time": "1700000022", "event": "message",
            "base_url": baseUrl, "topic": topic, "sequence_id": "q-max-ok",
            "tags": "agent", "message": "Short code?",
            "actions": String(decoding: try JSONEncoder().encode([carrier, okReply]), as: UTF8.self),
        ]
        let okDone = expectation(description: "exact-max trimmed answer completed")
        delegate.handleNotificationResponse(userInfo: okInfo, actionIdentifier: okReply.id,
                                            notificationId: UUID().uuidString,
                                            userText: "  12345  ") { okDone.fulfill() }
        wait(for: [okReceived, okDone], timeout: 10)
        XCTAssertEqual(headerValue("Tags", in: okHeader), "re-q-max-ok,ans")
        XCTAssertEqual(String(decoding: okBody, as: UTF8.self), "12345")
    }
}
