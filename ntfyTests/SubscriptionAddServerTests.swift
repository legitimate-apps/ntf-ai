// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import Network
import SwiftUI
import UIKit
import UserNotifications
import Vision
@testable import ntfy

final class SubscriptionAddServerTests: XCTestCase {
    /// ntfy#1294: the signed-in add sheet must expose account discovery without adding anything.
    /// This uses only pre-feature public entry points, so it runs unchanged on the base commit.
    @MainActor
    func testSignedInAddSheetOffersSavedAccountTopicsWithoutSubscribing() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        XCTAssertTrue(store.saveUser(baseUrl: store.getDefaultBaseUrl(), credential: .accessToken("tk_test")))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        window.rootViewController = UIHostingController(rootView:
            SubscriptionAddView(isShowing: .constant(true))
                .environmentObject(store).environmentObject(AppDelegate())
                .environment(\.sizeCategory, .large).environment(\.colorScheme, .light))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.7))
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "account-topics-render"
        attachment.lifetime = .keepAlways
        add(attachment)
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        let text = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        XCTAssertTrue(text.localizedCaseInsensitiveContains("Topics saved in account"), "Signed-in user must be able to discover existing account topics. Rendered: \(text)")
        XCTAssertEqual(store.getSubscriptions()?.count, 0, "Opening the add sheet must never silently subscribe")
    }

    func testNoChoiceUsesTheDefaultAndDetectsAnExistingTopic() {
        let store = Store(inMemory: true)
        let app = normalizeBaseUrl(Config.appBaseUrl)
        let existing = store.saveSubscription(baseUrl: app, topic: "already-subscribed")
        let unset = SubscriptionAddServer.selectedBaseUrl(chosen: nil, defaultBaseUrl: store.getDefaultBaseUrl())
        XCTAssertEqual(unset, app)
        XCTAssertEqual(store.getSubscription(baseUrl: unset, topic: "already-subscribed"), existing)
        store.saveDefaultBaseUrl(baseUrl: "https://configured.example/prefix/")
        XCTAssertEqual(SubscriptionAddServer.selectedBaseUrl(chosen: nil, defaultBaseUrl: store.getDefaultBaseUrl()), "https://configured.example/prefix")
    }

    func testAChosenServerWinsOverTheDefault() {
        XCTAssertEqual(SubscriptionAddServer.selectedBaseUrl(chosen: "https://other.example/prefix/", defaultBaseUrl: "https://default.example"), "https://other.example/prefix")
        XCTAssertEqual(SubscriptionAddServer.selectedBaseUrl(chosen: "http://www.ntfy.sh", defaultBaseUrl: "https://default.example"), "https://ntfy.sh")
    }

    @MainActor
    func testCancelDuringSlowAuthAbandonsSubscribeConnectStepAndTabSwitch() throws {
        let server = try DeferredAuthServer()
        defer { server.stop() }
        let ready = expectation(description: "auth server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveDefaultBaseUrl(baseUrl: "http://127.0.0.1:\(server.port)")
        let delegate = AppDelegate()
        let box = AddSheetBox()
        let window = try hostWindow(
            SubscriptionAddView(isShowing: Binding(get: { box.isShowing }, set: { box.isShowing = $0 }))
                .environmentObject(store).environmentObject(delegate)
                .environment(\.sizeCategory, .large).environment(\.colorScheme, .light)
        )
        defer { teardownWindow(window) }

        let topicField = try XCTUnwrap(descendants(window).compactMap { $0 as? UITextField }.first)
        topicField.text = "slow-cancel"
        topicField.sendActions(for: .editingChanged)
        settle(window, seconds: 0.3)

        let authStarted = expectation(description: "GET /slow-cancel/auth received")
        server.onAuthRequest = { path in
            if path == "/slow-cancel/auth" { authStarted.fulfill() }
        }
        try tapBarButton(in: window, title: "Subscribe")
        wait(for: [authStarted], timeout: 5)

        try tapBarButton(in: window, title: "Cancel")
        XCTAssertFalse(box.isShowing, "Cancel must close the Add topic sheet")

        // Wait past resetAndHide's 0.8 s reset that blanks `topic = ""` before the slow auth check returns.
        settle(window, seconds: 1.0)
        server.releaseAuth(status: 200)
        settle(window, seconds: 1.0)

        XCTAssertEqual(store.getSubscriptions() ?? [], [],
                       "Cancelling while auth is in flight must not subscribe anything (including an empty topic)")
        XCTAssertNil(delegate.selectedBaseUrl, "Cancelling while auth is in flight must not schedule a tab switch")
        let rendered = try recognizedText(in: window)
        XCTAssertFalse(rendered.localizedCaseInsensitiveContains("Connect an AI or app"),
                       "Connect an agent step must not appear after Cancel. Rendered: \(rendered)")
        XCTAssertFalse(rendered.localizedCaseInsensitiveContains("Get notified"),
                       "Notification priming step must not appear after Cancel. Rendered: \(rendered)")
    }

    @MainActor
    func testSwipeDownDuringSlowAuthAbandonsSubscribeAndTabSwitch() throws {
        let server = try DeferredAuthServer()
        defer { server.stop() }
        let ready = expectation(description: "auth server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let delegate = AppDelegate()
        let box = AddSheetBox()
        let link = try XCTUnwrap(TopicLink(scanned: "http://127.0.0.1:\(server.port)/abandoned-swipe"))
        let window = try hostWindow(
            AddSheetHost(box: box, topicLink: link)
                .environmentObject(store).environmentObject(delegate)
                .environment(\.sizeCategory, .large).environment(\.colorScheme, .light)
        )
        defer { teardownWindow(window) }

        let authStarted = expectation(description: "GET /abandoned-swipe/auth received")
        server.onAuthRequest = { path in
            if path == "/abandoned-swipe/auth" { authStarted.fulfill() }
        }
        try tapBarButton(in: window, title: "Subscribe")
        wait(for: [authStarted], timeout: 5)

        // Swipe-down sets isShowing = false and unmounts the sheet without invoking cancelAction().
        box.isShowing = false
        settle(window, seconds: 0.3)

        server.releaseAuth(status: 200)
        settle(window, seconds: 1.0)

        XCTAssertEqual(store.getSubscriptions() ?? [], [],
                       "Swiping down while auth is in flight must abandon the subscribe")
        XCTAssertNil(delegate.selectedBaseUrl,
                     "Swiping down while auth is in flight must not switch tabs later")
    }

    @MainActor
    func testInFlightAuthUsesSubmittedServerAndTopicEvenIfTheyChangeWhileOpen() throws {
        let server = try DeferredAuthServer()
        defer { server.stop() }
        let ready = expectation(description: "auth server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)

        let submittedBase = "http://127.0.0.1:\(server.port)"
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let delegate = AppDelegate()
        let box = AddSheetBox()
        store.saveDefaultBaseUrl(baseUrl: submittedBase)
        let window = try hostWindow(
            SubscriptionAddView(isShowing: Binding(get: { box.isShowing }, set: { box.isShowing = $0 }))
                .environmentObject(store).environmentObject(delegate)
                .environment(\.sizeCategory, .large).environment(\.colorScheme, .light)
        )
        defer { teardownWindow(window) }

        let authStarted = expectation(description: "GET /submitted-topic/auth received")
        server.onAuthRequest = { path in
            if path == "/submitted-topic/auth" { authStarted.fulfill() }
        }
        let topicField = try XCTUnwrap(descendants(window).compactMap { $0 as? UITextField }.first)
        topicField.text = "submitted-topic"
        topicField.sendActions(for: .editingChanged)
        settle(window, seconds: 0.3)
        try tapBarButton(in: window, title: "Subscribe")
        wait(for: [authStarted], timeout: 5)

        // Change both while the auth check is still in flight and the sheet stays open.
        topicField.text = "edited-later"
        topicField.sendActions(for: .editingChanged)
        store.saveDefaultBaseUrl(baseUrl: "https://edited-server.invalid")
        settle(window, seconds: 0.3)

        server.releaseAuth(status: 200)
        let saved = expectation(for: NSPredicate { _, _ in !(store.getSubscriptions() ?? []).isEmpty }, evaluatedWith: nil)
        wait(for: [saved], timeout: 5)

        let subs = store.getSubscriptions() ?? []
        XCTAssertEqual(subs.count, 1)
        XCTAssertEqual(subs.first?.topic, "submitted-topic", "Must subscribe the topic submitted before auth started")
        XCTAssertEqual(subs.first?.baseUrl, submittedBase, "Must subscribe the server submitted before auth started")
    }

    func testEmptyTopicNameIsNeverSaved() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let manager = SubscriptionManager(store: store)
        manager.subscribe(baseUrl: "http://127.0.0.1:1", topic: "")
        manager.subscribe(baseUrl: "http://127.0.0.1:1", topic: "   \n ")
        XCTAssertEqual(store.getSubscriptions() ?? [], [], "An empty or whitespace-only topic name must never be saved")
    }

    func testSubscriptionAddSessionAbandonsChecksAndGuardsDelayedTopicOpen() throws {
        let session = SubscriptionAddSession()
        XCTAssertNil(session.beginCheck(baseUrl: "https://ntf-ai.app", topic: ""))
        XCTAssertNil(session.beginCheck(baseUrl: "https://ntf-ai.app", topic: "   \n"))

        let first = try XCTUnwrap(session.beginCheck(baseUrl: "https://a.example", topic: " alerts "))
        XCTAssertEqual(first.baseUrl, "https://a.example")
        XCTAssertEqual(first.topic, "alerts")
        XCTAssertTrue(session.isActive(first.generation, isShowing: true))
        XCTAssertFalse(session.isActive(first.generation, isShowing: false))

        // Cancel invalidates the in-flight check, even if the sheet is reopened later.
        session.cancel()
        XCTAssertFalse(session.isActive(first.generation, isShowing: true))
        XCTAssertNil(session.beginCheck(baseUrl: "https://a.example", topic: "alerts"))
        session.reopen()
        XCTAssertFalse(session.isActive(first.generation, isShowing: true))

        // Swipe-down (dismissed) invalidates an in-flight check without calling cancelAction().
        let second = try XCTUnwrap(session.beginCheck(baseUrl: "https://b.example", topic: "deploys"))
        session.dismissed()
        XCTAssertFalse(session.isActive(second.generation, isShowing: true))

        // Intentional closeOpeningTopic survives the ensuing dismissed() callback and opens once.
        session.reopen()
        let open = session.closeOpeningTopic()
        session.dismissed()
        XCTAssertTrue(session.consumeTopicOpen(open))
        XCTAssertFalse(session.consumeTopicOpen(open))

        // Reopening the sheet before the 0.6 s timer fires also cancels the stale delayed open.
        session.reopen()
        let openBeforeReopen = session.closeOpeningTopic()
        session.reopen()
        XCTAssertFalse(session.consumeTopicOpen(openBeforeReopen))
    }

    @MainActor
    func testSuccessfulAddStillOpensTheNewTopic() throws {
        let server = try DeferredAuthServer()
        defer { server.stop() }
        let ready = expectation(description: "auth server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)

        let base = "http://127.0.0.1:\(server.port)"
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let delegate = AppDelegate()
        let box = AddSheetBox()
        let link = try XCTUnwrap(TopicLink(scanned: "\(base)/stay-here"))
        let window = try hostWindow(
            AddSheetHost(box: box, topicLink: link, checkNotificationStatus: { $0(.authorized) })
                .environmentObject(store).environmentObject(delegate)
                .environment(\.sizeCategory, .large).environment(\.colorScheme, .light)
        )
        defer { teardownWindow(window) }

        let authStarted = expectation(description: "GET /stay-here/auth")
        server.onAuthRequest = { if $0 == "/stay-here/auth" { authStarted.fulfill() } }
        try tapBarButton(in: window, title: "Subscribe")
        wait(for: [authStarted], timeout: 5)
        server.releaseAuth(status: 200)
        let closed = expectation(for: NSPredicate { _, _ in !box.isShowing }, evaluatedWith: nil)
        wait(for: [closed], timeout: 5)
        let opened = expectation(for: NSPredicate { _, _ in delegate.selectedBaseUrl == "\(base)/stay-here" }, evaluatedWith: nil)
        wait(for: [opened], timeout: 5)
    }

    /// Add topic closes on this answer, so one the system never gives must not hold the sheet open.
    @MainActor
    func testAQuestionTheSystemNeverAnswersFallsBackOnce() {
        var answers: [String] = []
        var late: ((String) -> Void)?
        let answered = expectation(description: "fell back")
        AppDelegate.answer(within: 0.2, otherwise: { "last known" }, from: { late = $0 }) { answers.append($0); answered.fulfill() }
        wait(for: [answered], timeout: 5)
        late?("too late")
        let prompt = expectation(description: "answered")
        AppDelegate.answer(within: 0.2, otherwise: { "last known" }, from: { $0("now") }) { answers.append($0); prompt.fulfill() }
        wait(for: [prompt], timeout: 5)
        let settled = expectation(description: "nothing else arrives")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settled.fulfill() }
        wait(for: [settled], timeout: 5)
        XCTAssertEqual(answers, ["last known", "now"])
    }

    /// 1.45: "Connect an AI or app" opens only when asked for. A name typed on the default server used to open it after
    /// Subscribe; only the first-run choice still does.
    @MainActor
    func testSubscribeByHandOpensTheTopicAndOnlyTheFirstRunChoiceGoesOnToConnect() throws {
        for newAgentTopic in [false, true] {
            let server = try DeferredAuthServer()
            defer { server.stop() }
            let ready = expectation(description: "auth server ready")
            server.start { ready.fulfill() }
            wait(for: [ready], timeout: 5)

            let base = "http://127.0.0.1:\(server.port)"
            let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
            store.saveDefaultBaseUrl(baseUrl: base)
            let delegate = AppDelegate()
            let box = AddSheetBox()
            let window = try hostWindow(
                AddSheetHost(box: box, topicLink: nil, newAgentTopic: newAgentTopic, checkNotificationStatus: { $0(.authorized) })
                    .environmentObject(store).environmentObject(delegate)
                    .environment(\.sizeCategory, .large).environment(\.colorScheme, .light)
            )
            defer { teardownWindow(window) }

            let topicField = try XCTUnwrap(descendants(window).compactMap { $0 as? UITextField }.first)
            topicField.text = "printer"
            topicField.sendActions(for: .editingChanged)
            settle(window, seconds: 0.3)
            let authStarted = expectation(description: "GET /printer/auth")
            server.onAuthRequest = { if $0 == "/printer/auth" { authStarted.fulfill() } }
            try tapBarButton(in: window, title: "Subscribe")
            wait(for: [authStarted], timeout: 5)
            server.releaseAuth(status: 200)

            if newAgentTopic {
                settle(window, seconds: 1.5)
                XCTAssertTrue(box.isShowing, "the sheet goes on to Connect")
                XCTAssertNil(delegate.selectedBaseUrl)
                let rendered = try recognizedText(in: window)
                // Vision reads the title's "AI" as "Al", so look for the first step.
                XCTAssertTrue(rendered.contains("Copy the message"), "Rendered: \(rendered)")
            } else {
                let opened = expectation(for: NSPredicate { _, _ in delegate.selectedBaseUrl == "\(base)/printer" }, evaluatedWith: nil)
                wait(for: [opened], timeout: 5)
                XCTAssertFalse(box.isShowing)
            }
            XCTAssertNotNil(store.getSubscription(baseUrl: base, topic: "printer"))
        }
    }

    // MARK: - Helpers

    @MainActor
    private func hostWindow<V: View>(_ view: V) throws -> UIWindow {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        window.rootViewController = UIHostingController(rootView: view)
        window.makeKeyAndVisible()
        settle(window, seconds: 0.5)
        return window
    }

    @MainActor
    private func teardownWindow(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    @MainActor
    private func settle(_ window: UIWindow, seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        window.layoutIfNeeded()
    }

    @MainActor
    private func descendants(_ view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor
    private func tapBarButton(in window: UIWindow, title: String, file: StaticString = #filePath, line: UInt = #line) throws {
        func controllers(_ vc: UIViewController) -> [UIViewController] {
            [vc] + vc.children.flatMap(controllers) + (vc.presentedViewController.map(controllers) ?? [])
        }
        let navigationItems = controllers(try XCTUnwrap(window.rootViewController, file: file, line: line)).map(\.navigationItem)
            + descendants(window).compactMap { $0 as? UINavigationBar }.flatMap { $0.items ?? [] }
        let items = navigationItems.flatMap { item -> [UIBarButtonItem] in
            if #available(iOS 16.0, *) {
                return (item.leftBarButtonItems ?? [])
                    + (item.rightBarButtonItems ?? [])
                    + item.leadingItemGroups.flatMap(\.barButtonItems)
                    + item.trailingItemGroups.flatMap(\.barButtonItems)
            }
            return (item.leftBarButtonItems ?? []) + (item.rightBarButtonItems ?? [])
        }
        if let item = items.first(where: { $0.title == title }), let action = item.action {
            XCTAssertTrue(item.isEnabled, "Expected '\(title)' bar button to be enabled", file: file, line: line)
            UIApplication.shared.sendAction(action, to: item.target, from: item, for: nil)
            return
        }
        if let button = descendants(window).compactMap({ $0 as? UIButton }).first(where: {
            $0.title(for: .normal) == title || $0.currentTitle == title || $0.accessibilityLabel == title
        }) {
            XCTAssertTrue(button.isEnabled, "Expected '\(title)' button to be enabled", file: file, line: line)
            button.sendActions(for: .touchUpInside)
            return
        }
        XCTFail("Could not find toolbar button '\(title)'", file: file, line: line)
    }

    @MainActor
    private func recognizedText(in window: UIWindow) throws -> String {
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
    }

    /// A topic address in the topic field was refused as an invalid name (persona review, 2026-12-07).
    func testATopicAddressInTheTopicFieldSplitsIntoServerAndTopic() {
        let bare = SubscriptionAddServer.pastedAddress("ntfy.sh/alerts-k7m2")
        XCTAssertEqual(bare?.server, "https://ntfy.sh")
        XCTAssertEqual(bare?.topic, "alerts-k7m2")
        let full = SubscriptionAddServer.pastedAddress(" https://push.example.com:8443/home_door \n")
        XCTAssertEqual(full?.server, "https://push.example.com:8443")
        XCTAssertEqual(full?.topic, "home_door")
        XCTAssertNil(SubscriptionAddServer.pastedAddress("alerts-k7m2"))
        XCTAssertNil(SubscriptionAddServer.pastedAddress("ntfy.sh/"))
        XCTAssertNil(SubscriptionAddServer.pastedAddress("ntfy.sh"))
        // A slash typed into a name isn't a server; a single-label host needs its scheme.
        XCTAssertNil(SubscriptionAddServer.pastedAddress("home/alerts"))
        XCTAssertEqual(SubscriptionAddServer.pastedAddress("http://nas:8080/alerts")?.server, "http://nas:8080")
        // A copied subscribe URL names the topic before its endpoint.
        XCTAssertEqual(SubscriptionAddServer.pastedAddress("ntfy.sh/alerts-k7m2/json?poll=1&since=10m")?.topic, "alerts-k7m2")
        let stream = SubscriptionAddServer.pastedAddress("https://push.example.com/alerts/sse")
        XCTAssertEqual(stream?.server, "https://push.example.com")
        XCTAssertEqual(stream?.topic, "alerts")
        XCTAssertEqual(SubscriptionAddServer.pastedAddress("https://push.example.com/json")?.topic, "json")
    }
}

private final class AddSheetBox: ObservableObject {
    @Published var isShowing = true
}

private struct AddSheetHost: View {
    @ObservedObject var box: AddSheetBox
    let topicLink: TopicLink?
    var newAgentTopic = false
    var checkNotificationStatus: ((@escaping (UNAuthorizationStatus) -> Void) -> Void)? = nil

    var body: some View {
        Group {
            if box.isShowing {
                SubscriptionAddView(isShowing: $box.isShowing, topicLink: topicLink, newAgentTopic: newAgentTopic,
                                    checkNotificationStatus: checkNotificationStatus)
            } else {
                Color.clear
            }
        }
    }
}

/// Loopback HTTP server that pauses `/auth` responses until `releaseAuth(status:)` is called,
/// while answering follow-up poll requests immediately so `SubscriptionManager.poll` never hangs.
private final class DeferredAuthServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.deferred-auth")
    private var connections: [NWConnection] = []
    private var heldAuthConnections: [NWConnection] = []
    var onAuthRequest: (String) -> Void = { _ in }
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

    func releaseAuth(status: Int) {
        queue.async {
            let pending = self.heldAuthConnections
            self.heldAuthConnections.removeAll()
            let body = status == 200 ? "{\"success\":true}" : ""
            for connection in pending {
                self.sendResponse(connection, status: status, body: body)
            }
        }
    }

    private func receive(_ connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            var request = buffered
            request.append(data ?? Data())
            if let separator = request.range(of: Data("\r\n\r\n".utf8)) {
                let header = String(decoding: request[..<separator.lowerBound], as: UTF8.self)
                let firstLine = header.components(separatedBy: "\r\n").first ?? ""
                let parts = firstLine.split(separator: " ")
                let path = parts.count >= 2 ? String(parts[1]) : ""
                if path.hasSuffix("/auth") {
                    self.heldAuthConnections.append(connection)
                    self.onAuthRequest(path)
                } else {
                    self.sendResponse(connection, status: 200, body: "")
                }
                return
            }
            if !complete && error == nil { self.receive(connection, buffered: request) }
        }
    }

    private func sendResponse(_ connection: NWConnection, status: Int, body: String) {
        let reason = status == 200 ? "OK" : "Error"
        let bodyData = Data(body.utf8)
        let payload = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n" + body
        connection.send(content: Data(payload.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    func stop() {
        queue.sync {
            listener.cancel()
            heldAuthConnections.removeAll()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}
