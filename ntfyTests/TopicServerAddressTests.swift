// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

final class TopicServerAddressTests: XCTestCase {
    func testDefaultHidesAddressesForUniqueNames() {
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: "alerts", ambiguousNames: []))
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: "alerts", showAddresses: true, ambiguousNames: []))
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: "alerts", showAddresses: false, ambiguousNames: []))
    }

    func testSameNamesOnDifferentServersRemainIdentifiable() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "alerts")
        let second = store.saveSubscription(baseUrl: "https://two.example", topic: "alerts")
        let unique = store.saveSubscription(baseUrl: "https://two.example", topic: "weather")
        let names = TopicServerAddressPolicy.ambiguousNames(in: [first, second, unique])
        XCTAssertEqual(names, ["alerts"])
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: second.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: unique.shortDisplayName(), showAddresses: false, ambiguousNames: names))
    }

    func testCustomNamesAndCaseCollisionsUseTheRenderedName() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "first")
        let second = store.saveSubscription(baseUrl: "https://two.example", topic: "second")
        first.customDisplayName = " Work "; second.customDisplayName = "work"
        var names = TopicServerAddressPolicy.ambiguousNames(in: [first, second])
        XCTAssertEqual(names, ["work"])
        XCTAssertTrue(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
        second.customDisplayName = "Personal"
        names = TopicServerAddressPolicy.ambiguousNames(in: [first, second])
        XCTAssertTrue(names.isEmpty)
        XCTAssertFalse(TopicServerAddressPolicy.showsAddress(name: first.shortDisplayName(), showAddresses: false, ambiguousNames: names))
    }

    func testCustomNamesOnSameServerAreAlsoAmbiguousUntilRemoved() {
        let store = Store(inMemory: true)
        let first = store.saveSubscription(baseUrl: "https://one.example", topic: "first")
        let second = store.saveSubscription(baseUrl: "https://one.example", topic: "second")
        first.customDisplayName = "Work"; second.customDisplayName = "Work"
        XCTAssertEqual(TopicServerAddressPolicy.ambiguousNames(in: [first, second]), ["work"])
        XCTAssertTrue(TopicServerAddressPolicy.ambiguousNames(in: [first]).isEmpty)
    }

    func testANameTypedInSettingsIsStoredOnlyWhenItDiffersFromTheTopics() {
        let topic = Store(inMemory: true).saveSubscription(baseUrl: "https://one.example", topic: "backup")
        for same in ["backup", " backup ", ""] { XCTAssertNil(topic.rename(to: same), same) }
        XCTAssertEqual(topic.rename(to: " Nightly backup "), "Nightly backup")
        topic.customDisplayName = "Nightly backup"
        XCTAssertNil(topic.rename(to: "Nightly backup"))
        for none in ["backup", " "] { XCTAssertEqual(topic.rename(to: none), "", none) }
    }
}

final class NtfyShMoveMigrationTests: XCTestCase {
    private final class FakeFcmSubscriber: FcmTopicSubscriber {
        let hasApnsToken = true
        var subscribed = [String](), unsubscribed = [String]()
        func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
            subscribed.append(topic)
            completion(nil)
        }
        func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
            unsubscribed.append(topic)
            completion(nil)
        }
    }

    private lazy var store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
    private let suite = "move-\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var groups = TopicGroupStore(defaults: defaults)
    private let fake = FakeFcmSubscriber()
    private let old = "https://ntfy.sh"
    private let hosted = HostedServer.canonicalBaseURL
    private lazy var source = store.saveSubscription(baseUrl: old, topic: "garage")
    private lazy var reconciler = FcmSubscriptionReconciler(store: store, subscriber: fake, defaults: defaults)

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func move() throws {
        defaults.set(Config.appBaseUrl, forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl)
        try store.context.save()
        try NtfyShMoveMigration.move(source, store: store, defaults: defaults, reconciler: reconciler, groups: groups)
        let drained = expectation(description: "FCM callbacks")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
    }

    private func message(_ row: Subscription) {
        let note = ntfy.Notification(context: store.context)
        note.id = UUID().uuidString
        note.message = "hello"
        note.subscription = row
    }

    func testMoveKeepsSettingsAndHistoryAndRebinds() throws {
        message(source)
        source.pinned = true
        source.customDisplayName = "Door"
        source.mutedUntil = .distantFuture
        source.minimumPriority = 4
        source.fcmSubscribed = true
        source.lastNotificationId = "old"
        groups.update { $0.create("Home", topics: [source.groupIdentity], id: "h") }
        var hours = QuietHours()
        hours.setAllowed(true, source)
        hours.save(to: defaults)
        try move()
        XCTAssertEqual(source.baseUrl, hosted)
        XCTAssertEqual(source.notificationCount(), 1)
        XCTAssertTrue(source.pinned)
        XCTAssertEqual(source.customDisplayName, "Door")
        XCTAssertEqual(source.mutedUntil, .distantFuture)
        XCTAssertEqual(source.minimumPriority, 4)
        XCTAssertNil(source.lastNotificationId)
        XCTAssertEqual(groups.book.members[source.groupIdentity], "h")
        XCTAssertEqual(QuietHours.load(from: defaults).exceptions, [hosted + "/garage"])
        XCTAssertTrue(fake.unsubscribed.contains(topicHash(baseUrl: old, topic: "garage")))
        XCTAssertTrue(fake.subscribed.contains("garage"))
    }

    func testFoldKeepsBothHistoriesAndGroup() throws {
        let twin = store.saveSubscription(baseUrl: hosted, topic: "garage")
        groups.update { $0.create("Home", topics: [twin.groupIdentity], id: "h") }
        message(twin)
        message(source)
        try move()
        XCTAssertEqual(store.getSubscriptions()?.count, 1)
        XCTAssertEqual(store.getSubscription(baseUrl: hosted, topic: "garage")?.notificationCount(), 2)
        XCTAssertEqual(groups.book.members, [source.groupIdentity: "h"])
    }

    /// The rule "one row per server and topic" only holds in a database on disk, not in memory.
    func testFoldOnDiskSurvivesReopening() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("move.sqlite")
        func open() -> Store {
            Store(storeURL: url, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        }
        store = open()
        let twin = store.saveSubscription(baseUrl: hosted, topic: "garage")
        message(twin)
        message(source)
        source.customDisplayName = "Door"
        try move()
        XCTAssertEqual(source.baseUrl, hosted)

        let rows = try XCTUnwrap(open().getSubscriptions())
        XCTAssertEqual(rows.map(\.baseUrl), [hosted])
        XCTAssertEqual(rows.first?.customDisplayName, "Door")
        XCTAssertEqual(rows.first?.notificationCount(), 2)
    }

    func testAppOnlyStaysUnbound() throws {
        source.appOnly = true
        try move()
        XCTAssertEqual(source.baseUrl, hosted)
        XCTAssertTrue(source.appOnly)
        XCTAssertFalse(source.fcmSubscribed)
        XCTAssertFalse(fake.subscribed.contains("garage"))
    }

    func testEncryptedStaysPut() throws {
        source.encrypted = true
        XCTAssertThrowsError(try move()) { error in
            guard case NtfyShMoveMigration.Failure.encrypted = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(source.baseUrl, old)
        XCTAssertTrue(source.encrypted)
        XCTAssertTrue(fake.unsubscribed.isEmpty)
    }
}

final class HostedServerOfferTests: XCTestCase {
    private let old = NtfyShAddress.canonical

    func testOnlyNtfyShAliasesOfferTheSwitch() {
        for url in [old, "ntfy.sh", " WWW.NTFY.SH/ ", "http://ntfy.sh:80", "HTTPS://www.ntfy.sh:443//"] {
            XCTAssertEqual(HostedServerOffer.destination(for: url), HostedServer.canonicalBaseURL, url)
        }
        for url in [HostedServer.canonicalBaseURL, HostedServer.publicBaseURL, "https://example.org", old + "/custom"] {
            XCTAssertNil(HostedServerOffer.destination(for: url), url)
        }
    }

    func testSuppliedAddressesAndEncryptedTopicsAreExcluded() throws {
        let link = try XCTUnwrap(TopicLink(scanned: old + "/Garage"))
        XCTAssertNil(HostedServerOffer.destination(for: old, topicLink: link))
        XCTAssertNil(HostedServerOffer.destination(for: old, scannedLink: link))
        XCTAssertNil(HostedServerOffer.destination(for: old, managedDefault: true))
        XCTAssertNil(HostedServerOffer.destination(for: old, encrypted: true))
    }

    func testSwitchKeepsTopicInSendAddress() {
        let chosen = HostedServerOffer.destination(for: old)
        let server = SubscriptionAddServer.selectedBaseUrl(chosen: chosen, defaultBaseUrl: old)
        XCTAssertEqual(server, HostedServer.canonicalBaseURL)
        XCTAssertEqual(PublishCommand.publishUrl(baseUrl: server, topic: "Garage-42"), HostedServer.publicBaseURL + "/Garage-42")
    }
}
