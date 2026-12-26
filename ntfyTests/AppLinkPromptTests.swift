// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import XCTest
@testable import ntfy

/// 1.45: "Always open" is per topic and scheme, goes with the topic, and the latest tap is the one asked about.
final class AppLinkPromptTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""

    override func setUp() {
        super.setUp()
        suite = "AppLinkPromptTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func url(_ s: String) -> URL { URL(string: s)! }

    private func request(_ s: String, topic: String = "home") -> AppLinkRequest {
        AppLinkRequest(url: url(s), baseUrl: "https://ntfy.example.com", topic: topic, topicName: topic)
    }

    // MARK: memory

    func testAlwaysIsRememberedPerTopicAndScheme() {
        let memory = AppLinkMemory(defaults: defaults)
        let dashboard = "homeassistant://navigate/lovelace/security"
        XCTAssertTrue(memory.remember(url("HomeAssistant://navigate/x"), baseUrl: "https://ntfy.example.com/", topic: "home"))
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), ["homeassistant"])
        // Another topic, the same topic on another server: still asked.
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "garage"), [])
        XCTAssertEqual(memory.schemes(baseUrl: "https://other.example.com", topic: "home"), [])
        XCTAssertEqual(AppLink.decide(dashboard, always: memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home")), .open(url(dashboard)))
        XCTAssertEqual(AppLink.decide(dashboard, always: memory.schemes(baseUrl: "https://ntfy.example.com", topic: "garage")), .ask(url(dashboard)))
        // Topic names keep their case, as ntfy's do.
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "Home"), [])
        // Any spelling of ntfy.sh is one server.
        XCTAssertTrue(memory.remember(url("ssh://pi@10.0.0.4"), baseUrl: "http://www.ntfy.sh", topic: "pi"))
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.sh", topic: "pi"), ["ssh"])
    }

    func testShortcutsAndLinksThatNeverOpenAreNotRemembered() {
        let memory = AppLinkMemory(defaults: defaults)
        XCTAssertFalse(memory.remember(url("shortcuts://run-shortcut?name=Lights"), baseUrl: "https://ntfy.example.com", topic: "home"))
        XCTAssertFalse(memory.remember(url("file:///etc/hosts"), baseUrl: "https://ntfy.example.com", topic: "home"))
        XCTAssertFalse(memory.remember(url("https://example.com"), baseUrl: "https://ntfy.example.com", topic: "home"))
        XCTAssertFalse(memory.remember(url("homeassistant://navigate/x"), baseUrl: nil, topic: "home"))
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), [])
    }

    func testAnAlwaysCanBeTakenBack() {
        let memory = AppLinkMemory(defaults: defaults)
        memory.remember(url("homeassistant://navigate/x"), baseUrl: "https://ntfy.example.com", topic: "home")
        memory.remember(url("spotify:track:abc"), baseUrl: "https://ntfy.example.com", topic: "home")
        memory.forget(scheme: "HomeAssistant", baseUrl: "https://ntfy.example.com", topic: "home")
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), ["spotify"])
        memory.forget(scheme: "spotify", baseUrl: "https://ntfy.example.com", topic: "home")
        XCTAssertNil(defaults.object(forKey: AppLinkMemory.key))
    }

    func testRemovingATopicForgetsItsAlways() {
        let memory = AppLinkMemory(defaults: defaults)
        let store = Store(inMemory: true)
        let home = store.saveSubscription(baseUrl: "https://ntfy.example.com", topic: "home")
        _ = store.saveSubscription(baseUrl: "https://ntfy.example.com", topic: "garage")
        memory.remember(url("homeassistant://navigate/x"), baseUrl: "https://ntfy.example.com", topic: "home")
        memory.remember(url("homeassistant://navigate/y"), baseUrl: "https://ntfy.example.com", topic: "garage")
        XCTAssertTrue(store.delete(subscription: home, appLinks: memory))
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), [])
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "garage"), ["homeassistant"])
        // Subscribing again starts from asking.
        _ = store.saveSubscription(baseUrl: "https://ntfy.example.com", topic: "home")
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), [])
    }

    // MARK: one prompt, the latest

    func testALinkInTheTextGoesTheWayAButtonsLinkDoes() {
        let memory = AppLinkMemory(defaults: defaults)
        let prompter = AppLinkPrompter(memory: memory, presents: false)
        let gate = AppLinkGate(prompter: prompter, memory: memory)
        var opened: [URL] = [], unopened: [URL] = []
        prompter.opener = { url, done in opened.append(url); done(url.scheme != "mailto") }
        prompter.onUnopened = { unopened.append($0) }
        func tap(_ s: String) { LinkOpener.openTapped(url(s), notification: nil, browserURL: .constant(nil), gate: gate) }

        tap("https://example.com/x")
        XCTAssertEqual(opened, [url("https://example.com/x")])
        // Another app's link asks first; before 1.49.2 it did nothing when no app opened it.
        tap("ssh://pi@10.0.0.4")
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(prompter.current?.url, url("ssh://pi@10.0.0.4"))
        // No mail app: the person is told.
        tap("mailto:a@example.com")
        let told = expectation(description: "told")
        DispatchQueue.main.async { told.fulfill() }
        wait(for: [told], timeout: 2)
        XCTAssertEqual(unopened, [url("mailto:a@example.com")])
    }

    func testTheLatestTapIsTheOneAskedAbout() {
        let memory = AppLinkMemory(defaults: defaults)
        let prompter = AppLinkPrompter(memory: memory, presents: false)
        var opened: [URL] = []
        prompter.opener = { url, done in opened.append(url); done(true) }

        // The first prompt was left unanswered; a later notification's button asks about its own link.
        let first = prompter.ask(request("homeassistant://navigate/a"))
        let second = prompter.ask(request("ssh://pi@10.0.0.4"))
        XCTAssertEqual(prompter.current?.url, url("ssh://pi@10.0.0.4"))
        prompter.respond(.open, ticket: first)
        XCTAssertEqual(opened, [], "an answer to the replaced prompt opens nothing")
        XCTAssertNotNil(prompter.current)
        prompter.respond(.open, ticket: second)
        XCTAssertEqual(opened, [url("ssh://pi@10.0.0.4")])
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), [], "Open is for this time only")

        // A second answer does nothing, and Cancel opens nothing.
        prompter.respond(.open, ticket: second)
        prompter.respond(.cancel, ticket: prompter.ask(request("homeassistant://navigate/b")))
        XCTAssertEqual(opened.count, 1)
        XCTAssertNil(prompter.current)
    }

    func testAlwaysOpensAndRemembersButNotForShortcuts() {
        let memory = AppLinkMemory(defaults: defaults)
        let prompter = AppLinkPrompter(memory: memory, presents: false)
        var opened: [URL] = []
        prompter.opener = { url, done in opened.append(url); done(true) }
        prompter.ask(request("homeassistant://navigate/a"))
        prompter.respond(.always, ticket: prompter.ticket)
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), ["homeassistant"])
        prompter.ask(request("shortcuts://run-shortcut?name=Lights"))
        prompter.respond(.always, ticket: prompter.ticket)
        XCTAssertEqual(memory.schemes(baseUrl: "https://ntfy.example.com", topic: "home"), ["homeassistant"])
        XCTAssertEqual(opened, [url("homeassistant://navigate/a"), url("shortcuts://run-shortcut?name=Lights")])
    }

    /// A tapped banner asks about its link and opens its topic, which closes the app's sheets first. From 1.46 it closed
    /// the question instead, and the question's empty window took every tap.
    @MainActor func testOpeningATopicLeavesTheLinkQuestionAloneAndItsEmptyWindowTakesNoTaps() throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let app = UIWindow(windowScene: scene), question = AppLinkWindow(windowScene: scene)
        for window in [app, question] { window.rootViewController = UIViewController(); window.makeKeyAndVisible() }
        defer { app.isHidden = true; question.isHidden = true }
        XCTAssertTrue(question.isKeyWindow)
        XCTAssertTrue(AppLinkWindow.appWindow(in: [question, app]) === app)
        XCTAssertNil(question.hitTest(CGPoint(x: 100, y: 100), with: nil))
    }

    func testALinkNothingOpensIsReported() {
        let prompter = AppLinkPrompter(memory: AppLinkMemory(defaults: defaults), presents: false)
        prompter.opener = { _, done in done(false) }
        let reported = expectation(description: "reported")
        prompter.onUnopened = { XCTAssertEqual($0, URL(string: "nosuchapp://x")); reported.fulfill() }
        prompter.ask(request("nosuchapp://x"))
        prompter.respond(.open, ticket: prompter.ticket)
        wait(for: [reported], timeout: 2)
    }

    // MARK: the gate every tap goes through

    func testTheGateOpensWebLinksAsksForAppsAndOpensRememberedOnes() {
        let memory = AppLinkMemory(defaults: defaults)
        let prompter = AppLinkPrompter(memory: memory, presents: false)
        var launched: [URL] = []
        prompter.opener = { url, done in launched.append(url); done(true) }
        let gate = AppLinkGate(prompter: prompter, memory: memory)
        var surface: [URL] = []
        let base = "https://ntfy.example.com"

        XCTAssertEqual(gate.handle("https://example.com/pr/1", baseUrl: base, topic: nil) { surface.append($0) }, .open(url("https://example.com/pr/1")))
        XCTAssertEqual(surface, [url("https://example.com/pr/1")])

        XCTAssertEqual(gate.handle("homeassistant://navigate/x", baseUrl: base, topic: nil) { surface.append($0) }, .ask(url("homeassistant://navigate/x")))
        XCTAssertEqual(prompter.current?.url, url("homeassistant://navigate/x"))
        XCTAssertEqual(launched, [])
        prompter.respond(.cancel, ticket: prompter.ticket)

        memory.remember(url("homeassistant://navigate/x"), baseUrl: base, topic: "home")
        XCTAssertEqual(gate.handle("homeassistant://navigate/y", baseUrl: base, topic: "home") { surface.append($0) }, .open(url("homeassistant://navigate/y")))
        XCTAssertEqual(launched, [url("homeassistant://navigate/y")], "an app link goes through UIApplication.open, so a failure is seen")
        XCTAssertNil(prompter.current)

        XCTAssertEqual(gate.handle("file:///etc/hosts", baseUrl: base, topic: "home") { surface.append($0) }, .refuse)
        XCTAssertEqual(surface.count, 1)
    }

    // MARK: text

    func testThePromptNamesTheTopicAndCutsALongLinkInTheMiddle() {
        let r = request("homeassistant://navigate/lovelace/security", topic: "Front door")
        XCTAssertEqual(AppLinkPrompter.title(), "Open another app?")
        XCTAssertEqual(AppLinkPrompter.message(r), "A message in Front door wants to open this link:\n\nhomeassistant://navigate/lovelace/security")
        XCTAssertEqual(AppLinkPrompter.alwaysTitle(), "Always for this topic")

        let long = "homeassistant://navigate/" + String(repeating: "a", count: 300) + "/END"
        let shown = AppLink.displayed(long)
        XCTAssertEqual(shown.count, 200)
        XCTAssertTrue(shown.hasPrefix("homeassistant://navigate/"))
        XCTAssertTrue(shown.hasSuffix("/END"))
        XCTAssertTrue(shown.contains("…"))
        XCTAssertEqual(AppLink.displayed("short://x"), "short://x")
    }
}
