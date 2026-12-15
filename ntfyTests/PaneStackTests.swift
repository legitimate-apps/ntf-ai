// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import XCTest
@testable import ntfy

/// Two panes on iPad: which row opens by itself, and what that does to its message.
@MainActor
final class PaneStackTests: XCTestCase {
    func testOnlyAWideIPadWindowHasTwoPanes() {
        XCTAssertTrue(PaneLayout.isTwo(.regular, idiom: .pad, onMac: false))
        XCTAssertFalse(PaneLayout.isTwo(.regular, idiom: .pad, onMac: true), "the Mac runs the iPad app and keeps one column")
        XCTAssertFalse(PaneLayout.isTwo(.compact, idiom: .pad), "Split View and Slide Over")
        XCTAssertFalse(PaneLayout.isTwo(.regular, idiom: .phone), "a big iPhone on its side")
    }

    func testTheNextRowTakesARemovedOnesPlace() {
        XCTAssertEqual(PaneSelection.replacement(for: 2, in: [1, 2, 3], now: [1, 3]), 3)
        XCTAssertEqual(PaneSelection.replacement(for: 3, in: [1, 2, 3], now: [1, 2]), 2, "the last row: the one above")
        XCTAssertEqual(PaneSelection.replacement(for: 2, in: [1, 2, 3, 4], now: [9, 1, 4]), 4, "several left and one came in")
        XCTAssertNil(PaneSelection.replacement(for: 1, in: [1], now: [Int]()))
    }

    func testTheArrowKeysStopAtEitherEnd() {
        XCTAssertEqual(PaneSelection.moved(from: 1, by: 1, in: [1, 2]), 2)
        XCTAssertNil(PaneSelection.moved(from: 2, by: 1, in: [1, 2]))
        XCTAssertNil(PaneSelection.moved(from: 1, by: -1, in: [1, 2]))
        XCTAssertEqual(PaneSelection.moved(from: nil, by: 1, in: [1, 2]), 1)
        XCTAssertNil(PaneSelection.moved(from: nil, by: 1, in: [Int]()))
    }

    /// The app shows a message by itself on launch; only a message someone picked is read.
    func testAMessageNobodyPickedStaysUnread() async throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let subscription = store.saveSubscription(baseUrl: "https://example.com", topic: "panes")
        store.save(notificationFromMessage: Message(id: "pane-1", time: 1, event: "message", topic: "panes", message: "Build passed"),
                   withSubscription: subscription)
        let row = try XCTUnwrap((subscription.notifications as? Set<ntfy.Notification>)?.first)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil; previous?.makeKey() }
        func show(chosen: Bool) async throws {
            let appeared = expectation(description: "page appeared, chosen \(chosen)")
            let pane = MessagePane(opened: OpenedMessage(notification: row, chosen: chosen)).onAppear { appeared.fulfill() }
            window.rootViewController = UIHostingController(
                rootView: NavigationView { pane }.navigationViewStyle(StackNavigationViewStyle()).environmentObject(store))
            window.makeKeyAndVisible()
            await fulfillment(of: [appeared], timeout: 10)
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        try await show(chosen: false)
        XCTAssertFalse(row.read)
        try await show(chosen: true)
        XCTAssertTrue(row.read)
    }
}
