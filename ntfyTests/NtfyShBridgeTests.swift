// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import CryptoKit
import UIKit
import SwiftUI
import UserNotifications
@testable import ntfy

/// Answers every request from `reply` and records what was sent. No real network.
private final class BridgeStubProtocol: URLProtocol {
    struct Sent { let request: URLRequest; let body: Data? }
    /// Written on the loading threads and read by the tests on the main thread, so behind `lock`.
    static var sent: [Sent] {
        get { lock.lock(); defer { lock.unlock() }; return recorded }
        set { lock.lock(); defer { lock.unlock() }; recorded = newValue }
    }
    private static var recorded: [Sent] = []
    private static let lock = NSLock()
    /// XCTest keeps every finished test case, and so its bridge, alive until the run ends, and an
    /// earlier test's admission retry or status follow can still fire. Each test's sessions carry
    /// its generation (`session()`); a request from an earlier test fails here unrecorded, so it
    /// can't land in a later test's `sent` (CI 2026-12-09: a bodiless stray after the watch POST).
    private static let generationHeader = "X-Bridge-Stub-Test"
    private static var generation = UUID().uuidString
    /// Starts a test: a new generation and nothing recorded.
    static func beginTest() {
        lock.lock(); generation = UUID().uuidString; recorded = []; lock.unlock()
    }
    /// A session answered by this stub for the current test only.
    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BridgeStubProtocol.self]
        lock.lock(); config.httpAdditionalHeaders = [generationHeader: generation]; lock.unlock()
        return URLSession(configuration: config)
    }
    /// Requests get no answer until cancelled or `releaseHeld()`.
    static var holdRequests: Bool {
        get { lock.lock(); defer { lock.unlock() }; return holding }
        set { lock.lock(); defer { lock.unlock() }; holding = newValue }
    }
    private static var holding = false
    private static var held: [(BridgeStubProtocol, Thread)] = []
    /// Answers the held requests, each on the thread that loads it.
    static func releaseHeld() {
        lock.lock(); let waiting = held; held = []; lock.unlock()
        waiting.forEach { $0.0.perform(#selector(answer), on: $0.1, with: nil, waitUntilDone: false) }
    }
    static var reply: (URLRequest) -> Result<(Int, [String: String], String), URLError> = { request in
        request.url?.path.hasSuffix("/auth") == true
            ? .success((200, [:], #"{"success":true}"#))
            : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let sent = Sent(request: request, body: request.httpBody ?? Self.read(request.httpBodyStream))
        Self.lock.lock()
        guard request.value(forHTTPHeaderField: Self.generationHeader) == Self.generation else {
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        Self.recorded.append(sent)
        let hold = Self.holding
        if hold { Self.held.append((self, Thread.current)) }
        Self.lock.unlock()
        if hold { return }
        answer()
    }
    @objc private func answer() {
        switch Self.reply(request) {
        case .failure(let error):
            client?.urlProtocol(self, didFailWithError: error)
        case .success(let (status, headers, body)):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class NoApnsSubscriber: FcmTopicSubscriber {
    var hasApnsToken: Bool { false }
    func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) { completion(nil) }
    func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) { completion(nil) }
}

/// A fresh directory for a bridge's shared state files, so tests never touch the app group's.
enum BridgeTestState {
    static func directory() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("bridge-state-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

final class NtfyShBridgeTests: XCTestCase {
    private var stateDirectory: URL!
    private var store: Store!
    private var defaults: UserDefaults!
    private var suite = ""
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var bridge: NtfyShBridge!

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        suite = "NtfyShBridgeTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        stateDirectory = BridgeTestState.directory()
        BridgeStubProtocol.beginTest()
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        bridge = makeBridge()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeBridge() -> NtfyShBridge {
        return NtfyShBridge(store: store, defaults: defaults, session: BridgeStubProtocol.session(),
                            appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
    }

    private func sync(_ reason: String = "test") {
        let done = expectation(description: reason)
        bridge.sync(reason: reason) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    /// A subscription whose push binding FCM confirmed, as a working install has.
    @discardableResult
    private func save(_ baseUrl: String, _ topic: String, bound: Bool = true) -> Subscription {
        let row = store.saveSubscription(baseUrl: baseUrl, topic: topic)
        if bound { store.setFcmSubscribed(row, true) }
        return row
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(timeout)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func sha(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func lastBody() throws -> [String: Any] {
        let body = try XCTUnwrap(BridgeStubProtocol.sent.last?.body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
    }

    // MARK: Set computation

    private func rows(_ pairs: [(String, String)], login: Bool = false) -> [(baseUrl: String, topic: String, hasLogin: Bool)] {
        pairs.map { ($0.0, $0.1, login) }
    }

    func testWatchSetSplitsNtfyShTopicsFromHashesAndLeavesOutTheAppServer() {
        let set = BridgeWatchSet.compute(subscriptions: rows([
            ("https://ntfy-me.com", "own"),            // already pushes to this app
            ("https://ntfy.sh", "zeta"),
            ("https://ntfy.sh/", "alerts_home"),
            ("https://ntfy.sh", "alerts_home"),         // duplicate
            ("https://ntfy.sh", "has space"),           // the server would reject the whole body
            ("http://ntfy.sh", "plain"),                // 1.30: every spelling of ntfy.sh is ntfy.sh
            ("https://home.example/ntfy", "garage"),
            ("https://home.example/ntfy/", "garage"),   // same topic URL once normalized
        ]), appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(set.ntfyShTopics, ["alerts_home", "plain", "zeta"])
        XCTAssertEqual(set.hashes, [sha("https://home.example/ntfy/garage")])
        XCTAssertEqual(set.hashes, [topicHash(baseUrl: "https://home.example/ntfy", topic: "garage")])
        XCTAssertEqual(set.held, [.init(baseUrl: "https://ntfy.sh", topic: "has space", hold: .invalidName)])
    }

    /// Red on b0f4a48: http://, www., case and :443 were each skipped, so they never got banners.
    func testEverySpellingOfNtfyShIsWatched() {
        let spellings = ["http://ntfy.sh", "https://www.ntfy.sh", "HTTPS://NTFY.SH", "https://ntfy.sh:443", "http://ntfy.sh:80/", "ntfy.sh", "www.ntfy.sh"]
        for spelling in spellings {
            XCTAssertEqual(NtfyShAddress.canonicalize(spelling), "https://ntfy.sh", spelling)
            let set = BridgeWatchSet.compute(subscriptions: rows([(spelling, "alerts")]), appBaseUrl: "https://ntfy-me.com")
            XCTAssertEqual(set.ntfyShTopics, ["alerts"], spelling)
            XCTAssertEqual(set.hashes, [], spelling)
        }
        for other in ["https://ntfy.sh/sub", "https://ntfy.sh:8443", "https://user:pw@ntfy.sh", "https://notntfy.sh", "ftp://ntfy.sh", "https://ntfy.sh?x=1"] {
            XCTAssertNil(NtfyShAddress.canonicalize(other), other)
        }
    }

    /// Red on b0f4a48: the FCM name came from the stored spelling, so http://ntfy.sh bound a hash
    /// the bridge never wakes, and the extension couldn't match the wake-up to the row.
    func testEverySpellingBindsAndMatchesTheHashTheBridgeWakes() {
        let wakes = sha("https://ntfy.sh/alerts")
        for spelling in ["http://ntfy.sh", "https://www.ntfy.sh/", "https://NTFY.sh"] {
            XCTAssertEqual(topicHash(baseUrl: spelling, topic: "alerts"), wakes, spelling)
            XCTAssertEqual(firebaseTopic(baseUrl: spelling, topic: "alerts"), wakes, spelling)
        }
        _ = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts")
        let match = store.findSubscriptionMatch(forPollRequestTopic: wakes)
        XCTAssertEqual(match?.baseUrl, "http://ntfy.sh")
        XCTAssertEqual(match?.topic, "alerts")
        // Other servers keep their hash exactly.
        XCTAssertEqual(topicHash(baseUrl: "http://home.example", topic: "a"), sha("http://home.example/a"))
    }

    /// The add sheet and links store ntfy.sh as https://ntfy.sh, however it was typed.
    func testNewSubscriptionsStoreTheCanonicalNtfyShAddress() {
        XCTAssertEqual(NtfyShAddress.ingress("http://www.ntfy.sh/"), "https://ntfy.sh")
        XCTAssertEqual(NtfyShAddress.ingress("http://home.example"), "http://home.example")
        XCTAssertEqual(TopicLink(scanned: "ntfy.sh/alerts")?.server, "https://ntfy.sh")
        XCTAssertEqual(TopicLink(scanned: "http://www.ntfy.sh/alerts")?.server, "https://ntfy.sh")
    }

    /// Red on b0f4a48: one saved ntfy.sh login dropped every ntfy.sh topic, public ones included.
    func testWithALoginOnlyTopicsThatAreOpenAnonymouslyAreSent() {
        let checked = Date(timeIntervalSince1970: 1_800_000_000)
        let access: [String: NtfyShAccess] = [
            "public": .init(state: .open, checked: checked),
            "private": .init(state: .protected, checked: checked),
            "flaky": .init(state: .unknown, checked: checked),
        ]
        let set = BridgeWatchSet.compute(subscriptions: rows([("https://ntfy.sh", "public"), ("https://ntfy.sh", "private"),
                                                              ("https://ntfy.sh", "flaky"), ("https://ntfy.sh", "new"),
                                                              ("https://home.example", "a")], login: true),
                                         access: access, now: checked.addingTimeInterval(60), appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(set.ntfyShTopics, ["public"])
        XCTAssertEqual(set.hashes.count, 1)
        XCTAssertEqual(set.hold(baseUrl: "https://ntfy.sh", topic: "private"), .needsLogin)
        XCTAssertEqual(set.hold(baseUrl: "https://ntfy.sh", topic: "flaky"), .checkingAccess)
        XCTAssertEqual(set.hold(baseUrl: "https://ntfy.sh", topic: "new"), .checkingAccess)
        XCTAssertEqual(set.needsProbe, ["new"])
        // Answers expire: open after 7 days, protected after 1, unknown after an hour.
        let later = BridgeWatchSet.compute(subscriptions: rows([("https://ntfy.sh", "flaky"), ("https://ntfy.sh", "private")], login: true),
                                           access: access, now: checked.addingTimeInterval(2 * 3600), appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(later.needsProbe, ["flaky"])
        let nextDay = BridgeWatchSet.compute(subscriptions: rows([("https://ntfy.sh", "private")], login: true),
                                             access: access, now: checked.addingTimeInterval(25 * 3600), appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(nextDay.needsProbe, ["private"])
    }

    func testAccessAnswersAreClassifiedByStatus() {
        let ok = Data(#"{"success":true}"#.utf8)
        XCTAssertEqual(NtfyShAccess.classify(status: 200, data: ok), .open)
        XCTAssertEqual(NtfyShAccess.classify(status: 200, data: Data("<html>login</html>".utf8)), .unknown)
        XCTAssertEqual(NtfyShAccess.classify(status: 200, data: nil), .unknown)
        XCTAssertEqual(NtfyShAccess.classify(status: 401, data: nil), .protected)
        XCTAssertEqual(NtfyShAccess.classify(status: 403, data: nil), .protected)
        XCTAssertEqual(NtfyShAccess.classify(status: 400, data: nil), .invalid)
        XCTAssertEqual(NtfyShAccess.classify(status: 429, data: nil), .unknown)
        XCTAssertEqual(NtfyShAccess.classify(status: nil, data: nil), .unknown)
    }

    func testEachListIsCappedAtTheContractLimit() {
        let pairs = (0..<130).map { ("https://ntfy.sh", "t\($0)") } + (0..<105).map { ("https://h\($0).example", "x") }
        let set = BridgeWatchSet.compute(subscriptions: rows(pairs), appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(set.ntfyShTopics.count, 100)
        XCTAssertEqual(set.hashes.count, 100)
        XCTAssertEqual(set.skipped, 35)
        XCTAssertTrue(set.held.allSatisfy { $0.hold == .overCap })
    }

    func testTopicNamePatternMatchesTheContract() {
        for ok in ["a", "A-b_9", String(repeating: "x", count: 64)] { XCTAssertTrue(BridgeWatchSet.isValidNtfyShTopic(ok), ok) }
        for bad in ["", "a b", "ü", "a/b", String(repeating: "x", count: 65)] { XCTAssertFalse(BridgeWatchSet.isValidNtfyShTopic(bad), bad) }
    }

    /// Red on b0f4a48: with a login saved, `alerts` (public) was never sent. Now it is checked
    /// anonymously, the way the bridge reads it, and sent; `mine` (403) is held back and named.
    func testStoreLoginOnNtfyShChecksEachTopicAnonymouslyAndSendsTheOpenOnes() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        _ = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "mine")
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, ["alerts", "mine"])
        XCTAssertTrue(store.saveUser(baseUrl: "https://ntfy.sh", username: "me", password: "pw"))
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, [])
        XCTAssertEqual(bridge.subscribedSet().needsProbe, ["alerts", "mine"])
        BridgeStubProtocol.reply = { request in
            if request.url?.path == "/mine/auth" { return .success((403, [:], #"{"code":40301}"#)) }
            if request.url?.path == "/alerts/auth" { return .success((200, [:], #"{"success":true}"#)) }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        let probes = BridgeStubProtocol.sent.filter { $0.request.url?.path.hasSuffix("/auth") == true }
        XCTAssertEqual(probes.count, 2)
        for probe in probes {
            XCTAssertEqual(probe.request.url?.host, "ntfy.sh")
            XCTAssertEqual(probe.request.httpMethod ?? "GET", "GET")
            XCTAssertNil(probe.request.value(forHTTPHeaderField: "Authorization"), "the check must be anonymous")
        }
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["alerts"])
        XCTAssertEqual(bridge.topicState(baseUrl: "http://ntfy.sh", topic: "mine", wakes: nil), .held(.needsLogin))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "alerts", wakes: nil), .watched)
        // Cached: the next sync doesn't ask again within a day.
        BridgeStubProtocol.sent = []
        clock = clock.addingTimeInterval(3600)
        sync()
        XCTAssertTrue(BridgeStubProtocol.sent.filter { $0.request.url?.path.hasSuffix("/auth") == true }.isEmpty)
        // After a day both answers are due again (review-130 #4: a 200 is sendable for a day only).
        clock = clock.addingTimeInterval(24 * 3600)
        sync()
        XCTAssertEqual(Set(BridgeStubProtocol.sent.filter { $0.request.url?.path.hasSuffix("/auth") == true }.map { $0.request.url!.path }),
                       ["/alerts/auth", "/mine/auth"])
    }

    func testARateLimitedCheckSendsNothingAndWaitsAnHour() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "a")
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "b")
        XCTAssertTrue(store.saveUser(baseUrl: "https://ntfy.sh", username: "me", password: "pw"))
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true ? .success((429, [:], "")) : .success((200, [:], #"{"watching":0}"#))
        }
        sync()
        let probes = { BridgeStubProtocol.sent.filter { $0.request.url?.path.hasSuffix("/auth") == true }.count }
        XCTAssertEqual(probes(), 1, "a 429 stops the round")
        XCTAssertEqual(bridge.probeBlockedUntil, clock.addingTimeInterval(3600))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "b", wakes: nil), .held(.waitingToCheck), "no check out now (review-130e E8)")
        clock = clock.addingTimeInterval(1800)
        sync()
        XCTAssertEqual(probes(), 1, "no check inside the hour")
        clock = clock.addingTimeInterval(1801)
        XCTAssertNil(bridge.probeBlockedUntil)
        sync()
        XCTAssertEqual(probes(), 2)
    }

    /// The server's own `unwatchable` list (S1) names topics it couldn't watch. Since fix round 2
    /// (review-130b #12) that reads as a refusal, not as "needs a login": the cause isn't given.
    func testUnwatchableFromThePostAndStatusIsShownAsRefused() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "phil")
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0,"expires":1900000000,"unwatchable":["phil"]}"#)) }
        sync()
        XCTAssertEqual(bridge.currentRecord.unwatchable, ["phil"])
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "phil", wakes: nil), .held(.refused))
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"connected":true,"unwatchable":[]}"#)) }
        let done = expectation(description: "status")
        bridge.fetchStatus { _ in done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(bridge.currentRecord.unwatchable, [])
        // review-130 #4: the refusal is cached, so it stays out until a fresh anonymous 200.
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "phil", wakes: nil), .held(.refused))
        clock = clock.addingTimeInterval(25 * 3600)
        BridgeStubProtocol.reply = { request in
            request.url?.path == "/phil/auth" ? .success((200, [:], #"{"success":true}"#)) : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(bridge.access["phil"]?.state, .open)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "phil", wakes: nil), .watched)
    }

    func testTopicStateNamesBridgeOffAndUnavailable() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "a")
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy-me.com", topic: "x", wakes: nil), .direct)
        BridgeStubProtocol.reply = { _ in .success((503, [:], "")) }
        sync()
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", wakes: nil), .held(.bridgeUnavailable))
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0}"#)) }
        bridge.setEnabled(false)
        // The user's own action skips the backoff; until the empty list is accepted, it is pending.
        waitUntil { bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", wakes: nil) == .held(.bridgeOff) }
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", wakes: nil), .held(.bridgeOff))
    }

    // MARK: Notification status (A6)

    /// Red on b0f4a48: status showed two counts, so a topic with no banners was invisible.
    func testReportListsEachServerWithItsCountAndEveryTopicThatGetsNoBanners() throws {
        let suite = "wakes.\(UUID())"
        let wakeDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { wakeDefaults.removePersistentDomain(forName: suite) }
        let wakes = SelfHostedWakeCheck(defaults: wakeDefaults, network: false, now: { [unowned self] in self.clock },
                                        stateDirectory: BridgeTestState.directory())
        for (base, topic) in [("https://ntfy.sh", "alerts"), ("http://www.ntfy.sh", "lights"), ("https://ntfy.sh", "bad name"),
                              ("https://home.example", "garage"), ("https://home.example", "backups"), ("https://ntfy-me.com", "own")] {
            save(base, topic)
        }
        sync()
        let garage = topicHash(baseUrl: "https://home.example", topic: "garage")
        // A "Check again" miss with the connection confirmed.
        wakeDefaults.set(try JSONEncoder().encode([garage: SelfHostedWakeCheck.Entry(misses: 1, lastWake: nil, lastCheck: clock, watchedSince: clock)]),
                         forKey: SelfHostedWakeCheck.key)
        let report = bridge.report(wakes: wakes)
        XCTAssertEqual(report.groups.map(\.server), ["https://ntfy.sh", "https://home.example"])
        XCTAssertEqual(report.groups[0].watching, 2)
        XCTAssertEqual(report.groups[0].held, [.init(topic: "bad name", hold: .invalidName)])
        XCTAssertEqual(report.groups[1].watching, 1)
        XCTAssertEqual(report.groups[1].held, [.init(topic: "garage", hold: .checkMissed)])
        // A wake-up clears it.
        wakes.recordWake(hash: garage)
        XCTAssertEqual(bridge.report(wakes: wakes).groups[1].held, [])
        bridge.setEnabled(false)
        // Until the server confirms the empty list, the entries may still be there.
        XCTAssertEqual(bridge.report(wakes: wakes).groups.first?.serverWide, .removalPending)
        sync("settle off")
        let off = bridge.report(wakes: wakes)
        XCTAssertTrue(off.groups.flatMap(\.held).allSatisfy { $0.hold == .bridgeOff || $0.hold == .invalidName })
        // Off is said once per server, not once per topic.
        XCTAssertEqual(off.groups.map(\.serverWide), [.bridgeOff, .bridgeOff])
        XCTAssertTrue(off.groups.flatMap(\.topicHeld).allSatisfy { $0.hold == .invalidName })
        XCTAssertNil(report.groups[0].serverWide)
        XCTAssertEqual(report.groups[1].topicHeld, report.groups[1].held)
    }

    // MARK: Users who never open the app (A3)

    private func extensionBridge() -> NtfyShBridge {
        return NtfyShBridge(store: store, defaults: defaults, session: BridgeStubProtocol.session(),
                            appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock },
                            stateDirectory: stateDirectory, isExtension: true)
    }

    private func renew(_ bridge: NtfyShBridge) {
        let done = expectation(description: "renew")
        bridge.renewFromExtensionIfStale { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    /// Red on 0c3563e (review-130 #1): the extension re-sent its own idea of the watch list, which
    /// could undo the app's newer one (an unsubscribe, or the setting turned off).
    func testExtensionNeverSendsAWatchListOnlyRenewsTheDevice() throws {
        save("https://ntfy.sh", "a")
        let nse = extensionBridge()
        let done = expectation(description: "sync")
        nse.sync(reason: "from the extension") { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(BridgeStubProtocol.sent.isEmpty, "only the app changes what is watched")
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1)
        renew(nse)
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1, "just registered: nothing to renew")
        clock += 7 * 24 * 3600 + 1
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"expires":1900000000}"#)) }
        renew(nse)
        let request = try XCTUnwrap(BridgeStubProtocol.sent.last?.request)
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy-me.com/v1/ntfai/watch/renew")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(Set(try lastBody().keys), ["device"])
        XCTAssertEqual(try lastBody()["device"] as? String, bridge.deviceId)
        XCTAssertEqual(bridge.currentRecord.expires, Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertEqual(bridge.currentRecord.lastRenew, clock)
        let count = BridgeStubProtocol.sent.count
        renew(nse)
        XCTAssertEqual(BridgeStubProtocol.sent.count, count, "renewed: another week before the next")
    }

    /// Until the server offers renewal, everyone gets 404 or 405: nothing shows as broken, and a
    /// 404 only makes the app send its list at its next trigger. Never creates an install ID.
    func testRenewalThatIsNotSupportedChangesNothingVisible() throws {
        let nse = extensionBridge()
        save("https://ntfy.sh", "a")
        renew(nse)
        XCTAssertNil(nse.existingDeviceId, "renewal never makes an install ID")
        sync()
        clock += 8 * 24 * 3600
        BridgeStubProtocol.reply = { _ in .success((405, [:], "")) }
        renew(nse)
        XCTAssertNil(bridge.currentRecord.renewMissed)
        clock += 3601
        BridgeStubProtocol.reply = { _ in .success((404, [:], #"{"error":"page not found"}"#)) }
        renew(nse)
        XCTAssertEqual(bridge.currentRecord.renewMissed, true)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .watched)
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, before + 1, "the app sends its list")
        XCTAssertEqual(BridgeStubProtocol.sent.last?.request.url?.path, "/v1/ntfai/watch")
        XCTAssertNil(bridge.currentRecord.renewMissed)
        // S8's own "no such device" answer is a repair the topics show until the app re-sends.
        clock += 8 * 24 * 3600
        BridgeStubProtocol.reply = { _ in .success((404, [:], #"{"code":40400,"http":404,"error":"watch not found; open the app to register the current watch list"}"#)) }
        renew(nse)
        XCTAssertEqual(bridge.currentRecord.repairRequested, true)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .held(.notRegistered))
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertNil(bridge.currentRecord.repairRequested)
    }

    /// Red on 0c3563e: two processes could each make an install ID.
    func testTwoCreatorsRacingMakeOneInstallId() {
        let path = NSTemporaryDirectory() + "bridge-lock-\(UUID()).lock"
        let first = NtfyShBridge(store: store, defaults: defaults, network: false, lock: SharedFileLock(path: path), stateDirectory: stateDirectory)
        let second = NtfyShBridge(store: store, defaults: defaults, network: false, lock: SharedFileLock(path: path), stateDirectory: stateDirectory)
        var ids = [String](repeating: "", count: 64)
        let idsLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            let id = (i % 2 == 0 ? first : second).deviceId ?? "lock timed out"
            idsLock.lock(); ids[i] = id; idsLock.unlock()
        }
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(first.existingDeviceId, ids[0])
    }

    /// Red on 0c3563e: the reply to an older registration overwrote the record of a newer one
    /// (another process or a rerun had started since).
    func testAReplyToAnOlderRegistrationIsDropped() throws {
        save("https://ntfy.sh", "a")
        let file = bridge.recordFile
        BridgeStubProtocol.reply = { _ in
            // A newer registration starts elsewhere while this one is on the wire.
            file.update { record -> (write: Bool, result: Void) in
                var next = record ?? BridgeRecord()
                next.revision = (next.revision ?? 0) + 1
                record = next
                return (true, ())
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertNil(bridge.currentRecord.acceptedSignature, "an obsolete reply records nothing")
        XCTAssertNil(bridge.currentRecord.lastOutcome)
    }

    /// Red on 0c3563e (review-130 #7): one failed POST (adding b) turned every topic, a included,
    /// into "couldn't take this device's list".
    func testAcceptedTopicStaysWatchedWhenAddingAnotherFails() {
        save("https://ntfy.sh", "a")
        sync()
        save("https://ntfy.sh", "b")
        BridgeStubProtocol.reply = { _ in .success((503, [:], #"{"error":"could not save watches"}"#)) }
        sync()
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .unavailable, "503 without 'full' is not 'full'")
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .watched)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "b", fcmBound: true), .held(.bridgeUnavailable))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: false), .held(.pushNotReady))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "b", fcmBound: false), .held(.pushNotReady),
                       "an unbound row gets no wake even once accepted, so it doesn't say 'being added'")
        XCTAssertEqual(NtfyShBridgeCopy.outcome(.unavailable), String(localized: "Unavailable, will retry"))
    }

    /// Red on 0c3563e: a status 404 (the server lost this device) still showed every topic watched.
    func testStatusThatDoesNotKnowTheDeviceRepairs() {
        save("https://ntfy.sh", "a")
        sync()
        BridgeStubProtocol.reply = { request in
            request.httpMethod == "GET" ? .success((404, [:], "")) : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let status = expectation(description: "status")
        bridge.fetchStatus { XCTAssertEqual($0, .unknownDevice); status.fulfill() }
        wait(for: [status], timeout: 5)
        XCTAssertEqual(bridge.currentRecord.repairRequested, true)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .held(.notRegistered))
        waitUntil { BridgeStubProtocol.sent.filter { $0.request.httpMethod == "POST" }.count == 2 }
        waitUntil { bridge.currentRecord.repairRequested == nil }
        XCTAssertEqual(BridgeStubProtocol.sent.filter { $0.request.httpMethod == "POST" }.count, 2, "re-sent at once")
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .watched)
        // A status reply saying the bridge's ntfy.sh connection is down.
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"connected":false}"#)) }
        let down = expectation(description: "down")
        bridge.fetchStatus { _ in down.fulfill() }
        wait(for: [down], timeout: 5)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .held(.upstreamPending))
    }

    // MARK: Protected names (review-130 #4)

    /// Red on 0c3563e: a custom Authorization header didn't count as a login, so a private topic
    /// was sent without the anonymous check.
    func testACustomHeaderCountsAsALogin() {
        _ = store.credentialStore.setHTTPHeaders(["Authorization": "Bearer tk_x"], baseUrl: "https://ntfy.sh")
        save("https://ntfy.sh", "private_q7x")
        let set = bridge.subscribedSet()
        XCTAssertEqual(set.ntfyShTopics, [])
        XCTAssertEqual(set.needsProbe, ["private_q7x"])
    }

    /// Red on 0c3563e: the relay's `unwatchable` left the cached 200 in place, so the name kept
    /// being sent. Now it leaves the set until a fresh anonymous 200.
    func testUnwatchableDropsTheCachedPositive() throws {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        save("https://ntfy.sh", "a_q7x")
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":0,"expires":1900000000,"unwatchable":["a_q7x"]}"#))
        }
        sync()
        // Red on 15669a0 (review-130b #12): any refusal read as "needs a login".
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .refused)
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, [])
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a_q7x", fcmBound: true), .held(.refused))
    }

    /// Red on 0c3563e: a 200 cached for a week kept a name in the set after it was made private.
    /// Red on 15669a0 (review-130b #4): a name the server already held stayed in every full
    /// replacement while its recheck was outstanding, with no bound. Now, with a login, a 200 is
    /// sendable for 36 hours (rechecked from 24), and past that the name is held, accepted or not.
    func testAPositiveIsSendableFor36HoursThenHeldUntilRechecked() throws {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        save("https://ntfy.sh", "a_q7x")
        save("https://ntfy.sh", "b_q7x")
        sync()
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, ["a_q7x", "b_q7x"])
        let subs: [(baseUrl: String, topic: String, hasLogin: Bool)] = [("https://ntfy.sh", "a_q7x", true)]
        let checked = clock
        func at(_ hours: Double) -> BridgeWatchSet {
            BridgeWatchSet.compute(subscriptions: subs, access: ["a_q7x": NtfyShAccess(state: .open, checked: checked)],
                                   now: checked.addingTimeInterval(hours * 3600), appBaseUrl: "https://ntfy-me.com")
        }
        XCTAssertEqual(at(23).needsProbe, [])
        XCTAssertEqual(at(25).ntfyShTopics, ["a_q7x"], "inside 36 h: still sent")
        XCTAssertEqual(at(25).needsProbe, ["a_q7x"], "from 24 h: rechecked")
        XCTAssertEqual(at(35.9).ntfyShTopics, ["a_q7x"])
        XCTAssertEqual(at(36.1).ntfyShTopics, [], "past 36 h: never sent on an old answer")
        XCTAssertEqual(at(36.1).held.map(\.hold), [.checkingAccess])
        XCTAssertEqual(at(36.1).needsProbe, ["a_q7x"])
        // Without a login nothing is withheld: ntfy.sh's own answer decides.
        let anonymous = BridgeWatchSet.compute(subscriptions: [("https://ntfy.sh", "a_q7x", false)], access: [:],
                                               now: clock, appBaseUrl: "https://ntfy-me.com")
        XCTAssertEqual(anonymous.ntfyShTopics, ["a_q7x"])
        clock += 2 * 24 * 3600
        // The recheck says private now: it goes.
        BridgeStubProtocol.reply = { request in
            if request.url?.path == "/a_q7x/auth" { return .success((401, [:], "")) }
            if request.url?.path.hasSuffix("/auth") == true { return .success((200, [:], #"{"success":true}"#)) }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["b_q7x"])
    }

    /// Probes are saved one at a time, and a 429 from ntfy.sh stops the round and waits.
    func testProbesAreSavedAsTheyLandAndA429Waits() {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        for topic in ["a_q7x", "b_q7x", "c_q7x"] { save("https://ntfy.sh", topic) }
        BridgeStubProtocol.reply = { request in
            switch request.url?.path {
            case "/a_q7x/auth": return .success((200, [:], #"{"success":true}"#))
            case "/b_q7x/auth": return .success((429, ["Retry-After": "600"], ""))
            case "/c_q7x/auth": return .success((200, [:], #"{"success":true}"#))
            default: return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
            }
        }
        sync()
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .open)
        // Since fix round 2 (review-130b #4) a rate-limited check is recorded as a failure: with a
        // login saved, the name then waits for a fresh 200.
        XCTAssertEqual(bridge.access["b_q7x"]?.state, .unknown)
        XCTAssertNil(bridge.access["c_q7x"], "stopped at the 429")
        XCTAssertEqual(bridge.probeBlockedUntil, clock.addingTimeInterval(600))
        XCTAssertEqual(try? lastBody()["ntfy_sh_topics"] as? [String], ["a_q7x"])
    }

    // MARK: Budgets (review-130 #2, #9)

    /// Red on 0c3563e: a background wake waited on the bridge with no deadline.
    func testNoRequestStartsThatCouldNotFinishByTheDeadline() {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        save("https://ntfy.sh", "a_q7x")
        let done = expectation(description: "sync")
        bridge.sync(reason: "background wake", deadline: clock.addingTimeInterval(2)) { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertTrue(BridgeStubProtocol.sent.isEmpty)
        let later = expectation(description: "sync")
        bridge.sync(reason: "background wake", deadline: clock.addingTimeInterval(20)) { later.fulfill() }
        wait(for: [later], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, 2, "a probe, then the list")
        XCTAssertLessThanOrEqual(BridgeStubProtocol.sent[0].request.timeoutInterval, 15)
    }

    func testBackgroundWakeCompletesOnceAtTheDeadlineAtTheLatest() {
        var calls: [UIBackgroundFetchResult] = []
        var delays: [TimeInterval] = []
        var fire: (() -> Void)?
        let wake = BackgroundWakeCompletion(deadline: 25, schedule: { delay, work in
            delays.append(delay); if fire == nil { fire = work }
        }) { calls.append($0) }
        fire?()
        XCTAssertEqual(calls, [.noData], "the deadline completes a wake whose work never finished")
        // The deadline also arms the settle limit for a save in progress (none here, so it already completed).
        XCTAssertEqual(delays, [25, BackgroundWakeCompletion.settleLimit])
        wake.noteNewData()
        wake.complete()
        XCTAssertEqual(calls.count, 1)
        var second: [UIBackgroundFetchResult] = []
        var fire2: (() -> Void)?
        let quick = BackgroundWakeCompletion(deadline: 25, schedule: { _, work in fire2 = work }) { second.append($0) }
        quick.noteNewData()
        quick.complete()
        fire2?()
        XCTAssertEqual(second, [.newData])
    }

    /// Red on 0c3563e: a Retry-After over an hour was cut to an hour, and nothing was shared.
    func testRetryAfterIsHonouredInFullAcrossEveryRequestToTheServer() throws {
        save("https://ntfy.sh", "a")
        sync()
        clock += 8 * 24 * 3600
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "\(3 * 24 * 3600)"], "")) }
        sync()
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .rateLimited)
        let sent = BridgeStubProtocol.sent.count
        clock += 2 * 24 * 3600
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let user = expectation(description: "user")
        bridge.sync(reason: "setting", userInitiated: true) { user.fulfill() }
        wait(for: [user], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent, "even the user's own action waits for the server's Retry-After")
        // The extension's renewal and the relay check share the cooldown.
        renew(extensionBridge())
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent)
        let wakes = SelfHostedWakeCheck(defaults: defaults, read: { _, _ in XCTFail("no relay check in the cooldown") },
                                        schedule: { _, work in work() }, now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
        XCTAssertNil(wakes.plan(hash: topicHash(baseUrl: "https://home.example", topic: "g"), messageTime: clock))
        let status = expectation(description: "status")
        // Since fix round 2 (review-130b #7) it says when it will ask again, not "Couldn't check".
        bridge.fetchStatus { result in
            if case .waiting = result {} else { XCTFail("\(result)") }
            status.fulfill()
        }
        wait(for: [status], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent, "nor the status read")
        clock += 24 * 3600 + 1
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent + 1)
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .ok)
    }

    /// Without a Retry-After, failures back off 30 s, 60 s, 120 s... to an hour; the user's own
    /// action skips that backoff.
    func testFailuresBackOffExponentiallyAndTheUserCanSkipIt() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.reply = { _ in .failure(URLError(.notConnectedToInternet)) }
        sync()
        XCTAssertEqual(NtfyMeHostCooldown.read(bridge.lock).notBefore(now: clock), clock.addingTimeInterval(30))
        clock += 31
        sync()
        XCTAssertEqual(NtfyMeHostCooldown.read(bridge.lock).notBefore(now: clock), clock.addingTimeInterval(60))
        let sent = BridgeStubProtocol.sent.count
        clock += 30
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent, "inside the backoff")
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let user = expectation(description: "user")
        bridge.sync(reason: "setting", userInitiated: true) { user.fulfill() }
        wait(for: [user], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent + 1)
        XCTAssertNil(NtfyMeHostCooldown.read(bridge.lock).notBefore(now: clock), "a success clears it")
        for _ in 0..<20 { NtfyMeHostCooldown.note(status: 500, retryAfter: nil, lock: bridge.lock, now: clock) }
        XCTAssertEqual(NtfyMeHostCooldown.read(bridge.lock).notBefore(now: clock), clock.addingTimeInterval(3600), "capped at an hour")
    }

    /// The extension compiles the bridge, so it can refresh without the app.
    func testBridgeAndWakeCheckBuildIntoTheExtension() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ntfy.xcodeproj/project.pbxproj")
        let project = try String(contentsOf: url, encoding: .utf8)
        let nse = try XCTUnwrap(project.range(of: "9474F1E0282F3FFD00CDE4DD /* Sources */ = {"))
        let phase = project[nse.upperBound...].prefix { $0 != ")" }
        XCTAssertTrue(phase.contains("NtfyShBridge.swift in Sources"))
        XCTAssertTrue(phase.contains("SelfHostedWakeCheck.swift in Sources"))
    }

    // MARK: Registration

    func testRequestMatchesTheContractExactly() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "mytopic")
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        _ = store.saveSubscription(baseUrl: "https://ntfy-me.com", topic: "own")
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1)
        let request = try XCTUnwrap(BridgeStubProtocol.sent.first?.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy-me.com/v1/ntfai/watch")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try lastBody()
        XCTAssertEqual(Set(body.keys), ["device", "ntfy_sh_topics", "hashes"])
        let device = try XCTUnwrap(body["device"] as? String)
        XCTAssertNotNil(device.range(of: "^[0-9a-f]{32}$", options: .regularExpression), device)
        XCTAssertEqual(body["ntfy_sh_topics"] as? [String], ["mytopic"])
        XCTAssertEqual(body["hashes"] as? [String], [sha("https://home.example/door")])
        // The id is made once per install.
        XCTAssertEqual(bridge.deviceId, device)
        XCTAssertEqual(makeBridge().deviceId, device)
        XCTAssertEqual(bridge.record.lastOutcome, .ok)
        XCTAssertEqual(bridge.record.watching, 1)
    }

    func testUnchangedSetIsNotResentUntilADayHasPassed() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        sync()
        clock += 23 * 60 * 60
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1, "an unchanged set within a day must not be re-posted")
        clock += 2 * 60 * 60
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 2, "the 24 h refresh keeps the server's 30-day expiry away")
    }

    func testAChangedSetIsSentAtOnce() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        sync()
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "backups")
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 2)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["alerts", "backups"])
    }

    func testUnsubscribeDropsTheEntryAndTheLastOnePostsEmptyLists() throws {
        let first = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        let second = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        sync()
        XCTAssertTrue(store.delete(subscription: first))
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [sha("https://home.example/door")])
        XCTAssertTrue(store.delete(subscription: second))
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 3)
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [])
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 3, "an accepted empty set needs no refresh")
    }

    func testFreshInstallWithNothingToWatchSendsNothing() {
        _ = store.saveSubscription(baseUrl: "https://ntfy-me.com", topic: "own")
        sync()
        XCTAssertTrue(BridgeStubProtocol.sent.isEmpty)
    }

    func testAdmissionPauseSurvivesOffOnAndRelaunchThenRetriesAutomatically() throws {
        let server = "https://home.example"
        save("https://ntfy.sh", "alerts")
        sync()
        save(server, "door")
        BridgeStubProtocol.reply = { _ in
            .success((429, ["Retry-After": "3600"], #"{"code":42912,"error":"watch limit per IP"}"#))
        }
        sync()
        let until = try XCTUnwrap(bridge.currentRecord.admissionBlockedUntil)
        XCTAssertEqual(until, clock + 3600)

        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0}"#)) }
        sync("off")
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .ok)
        XCTAssertEqual(bridge.currentRecord.acceptedSignature, BridgeWatchSet.empty.signature)
        let afterRemoval = watchPosts

        defaults.set(true, forKey: NtfyShBridge.enabledKey)
        let toggled = expectation(description: "on")
        bridge.sync(reason: "on", userInitiated: true) { toggled.fulfill() }
        wait(for: [toggled], timeout: 5)
        bridge = makeBridge()
        clock = until - 1
        sync("relaunch")
        BridgeStubProtocol.reply = { _ in
            .success((404, [:], #"{"code":40400,"error":"watch not found"}"#))
        }
        XCTAssertEqual(status(), .unknownDevice)
        sync("after status repair")
        XCTAssertEqual(watchPosts, afterRemoval, "even a 404 cannot bypass admission")
        for (base, topic) in [("https://ntfy.sh", "alerts"), (server, "door")] {
            guard case .held(let reason) = bridge.topicState(baseUrl: base, topic: topic, wakes: nil) else {
                XCTFail("a topic absent from the server should show the admission pause")
                continue
            }
            XCTAssertTrue(NtfyShBridgeCopy.reason(reason).contains(NtfyShBridgeCopy.outcome(.admissionLimited)))
        }

        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":2,"expires":1900000000}"#)) }
        clock = until
        // No sync, status read, setting change or new wake after the deadline.
        waitUntil(4) { self.bridge.currentRecord.watching == 2 }
        XCTAssertEqual(watchPosts, afterRemoval + 1)
        XCTAssertEqual(bridge.topicState(baseUrl: server, topic: "door", wakes: nil), .watched)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "alerts", wakes: nil), .watched)
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [topicHash(baseUrl: server, topic: "door")])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["alerts"])
    }

    /// Red on b95ea6a: the server's Retry-After for 42912 is when its oldest other registration from
    /// the network expires (up to 30 days), and the app added nothing until then, though room opens
    /// sooner when another device leaves or the limit is raised. It asks again within the hour.
    func testAWeeksLongAdmissionRetryAfterHoldsAdditionsForAtMostAnHour() throws {
        save("https://ntfy.sh", "alerts")
        sync()
        save("https://home.example", "door")
        BridgeStubProtocol.reply = { _ in
            .success((429, ["Retry-After": "\(20 * 86_400)"], #"{"code":42912,"error":"watch limit per IP"}"#))
        }
        sync()
        let refused = watchPosts
        XCTAssertEqual(bridge.currentRecord.admissionBlockedUntil, clock + 3600, "the pause is at most an hour")
        guard case .held(.admissionLimited(let until)) = bridge.topicState(baseUrl: "https://home.example", topic: "door", wakes: nil) else {
            return XCTFail("the added topic should show the admission pause")
        }
        XCTAssertEqual(until, clock + 3600, "the status names the hour, not the server's 20 days")

        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":2,"expires":1900000000}"#)) }
        clock += 3600
        sync("an hour later")
        XCTAssertEqual(watchPosts, refused + 1)
        XCTAssertEqual(bridge.topicState(baseUrl: "https://home.example", topic: "door", wakes: nil), .watched)
    }

    /// Red on b95ea6a: a pause an earlier build saved from a month-long Retry-After outlived the
    /// update, so the device stayed refused for weeks after installing a build with the cap.
    func testAMonthLongPauseSavedByAnEarlierBuildEndsAnHourAfterTheRefusal() throws {
        var saved = BridgeRecord()
        saved.lastAttempt = clock
        saved.lastOutcome = .admissionLimited
        saved.admissionBlockedUntil = clock + 30 * 86_400
        defaults.set(try JSONEncoder().encode(saved), forKey: NtfyShBridge.recordKey)
        bridge = makeBridge()
        save("https://ntfy.sh", "alerts")
        clock += 3599
        sync("still inside the hour")
        XCTAssertEqual(watchPosts, 0)

        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"expires":1900000000}"#)) }
        clock += 1
        sync("an hour after the refusal")
        XCTAssertEqual(watchPosts, 1)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["alerts"])
        XCTAssertNil(bridge.currentRecord.admissionBlockedUntil)
    }

    func testToggleOffSendsEmptyListsAndOnResendsTheSet() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        XCTAssertTrue(bridge.isEnabled, "on by default")
        sync()
        let off = expectation(description: "off")
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        bridge.sync(reason: "off") { off.fulfill() }
        wait(for: [off], timeout: 5)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [])
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 2, "off, nothing more is sent")
        bridge.setEnabled(true)
        let settle = expectation(description: "on")
        bridge.sync(reason: "settle") { settle.fulfill() }
        wait(for: [settle], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, 3)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["alerts"])
    }

    func testFailuresRetryAtTheNextTrigger() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        BridgeStubProtocol.reply = { _ in .failure(URLError(.notConnectedToInternet)) }
        sync()
        XCTAssertEqual(bridge.record.lastOutcome, .network)
        clock += 31
        BridgeStubProtocol.reply = { _ in .success((503, [:], #"{"error":"bridge is full, try later"}"#)) }
        sync()
        XCTAssertEqual(bridge.record.lastOutcome, .full)
        clock += 61
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 3)
        XCTAssertEqual(bridge.record.lastOutcome, .ok)
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 3)
    }

    func testRateLimitWaitsForRetryAfterThenRetries() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "120"], "")) }
        sync()
        XCTAssertEqual(bridge.record.lastOutcome, .rateLimited)
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"expires":1900000000}"#)) }
        clock += 60
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1, "the server asked for 120 s")
        clock += 61
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 2)
        XCTAssertEqual(bridge.record.lastOutcome, .ok)
    }

    func testRecordSurvivesRelaunch() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        sync()
        bridge = makeBridge()
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1)
        XCTAssertEqual(bridge.record.lastOutcome, .ok)
    }

    func testEveryReconcileTriggerAlsoSyncsTheBridge() {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        let reconciler = FcmSubscriptionReconciler(store: store, subscriber: NoApnsSubscriber(), defaults: defaults, bridge: bridge)
        reconciler.reconcile(reason: "app became active")
        let done = expectation(description: "settled")
        bridge.sync(reason: "after") { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1, "registers even before an APNs token exists")
    }

    func testStatusReadsConnectedAndUnknownDevice() {
        BridgeStubProtocol.reply = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/ntfai/watch")
            return .success((200, [:], #"{"watching":2,"expires":1900000000,"connected":true}"#))
        }
        _ = bridge.deviceId
        var statuses: [NtfyShBridge.Status] = []
        let first = expectation(description: "status")
        bridge.fetchStatus { statuses.append($0); first.fulfill() }
        wait(for: [first], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.last?.request.url?.query, "device=\(bridge.deviceId ?? "none")")
        BridgeStubProtocol.reply = { _ in .success((404, [:], "")) }
        let second = expectation(description: "unknown")
        bridge.fetchStatus { statuses.append($0); second.fulfill() }
        wait(for: [second], timeout: 5)
        XCTAssertEqual(statuses, [.connected(watching: 2), .unknownDevice])
    }

    func testDiagnosticSummaryHasNoTopicNamesOrDeviceId() throws {
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "secret_topic_name")
        sync()
        let summary = bridge.diagnosticSummary
        XCTAssertFalse(summary.contains("secret_topic_name"))
        XCTAssertFalse(summary.contains(try XCTUnwrap(bridge.deviceId)))
        XCTAssertTrue(summary.contains("sent 1t/0h, last ok (200)"), summary)
    }

    // MARK: Copy

    /// Red before the bridge: the ntfy.sh hint said there were no instant banners at all.
    func testNtfyShHintTellsTheTruthInBothStates() throws {
        let on = try XCTUnwrap(Config.ntfyShDeliveryHint(baseUrl: "https://ntfy.sh", bridgeOn: true))
        XCTAssertEqual(on, String(localized: "For instant banners, \("ntf-ai.app") watches your ntfy.sh topics. It keeps no message text."))
        let off = try XCTUnwrap(Config.ntfyShDeliveryHint(baseUrl: "https://ntfy.sh", bridgeOn: false))
        XCTAssertEqual(off, String(localized: "Instant banners for ntfy.sh and other servers is off in Settings, so messages on ntfy.sh appear only when you open the app or refresh. See \("https://ntf-ai.app/docs/migrate")."))
        XCTAssertNil(Config.ntfyShDeliveryHint(baseUrl: "https://home.example", bridgeOn: true))
    }

    /// Add server's line is ntfy.sh, which keeps the official ntfy app working too, while this app watches it.
    func testAddServerNamesTheUsualNtfyShUpstream() {
        guard Config.ntfyShBridgeEnabled else { return }
        XCTAssertEqual(ServerSetupView.line, NtfyShBridgeCopy.offerFixSetting)
        XCTAssertTrue(ServerSetupView.line.contains("https://ntfy.sh"), ServerSetupView.line)
    }

    func testPermissionPrimingAsksAsUsualForNtfyShWhileTheBridgeIsOn() {
        guard Config.ntfyShBridgeEnabled else { return }
        XCTAssertEqual(SubscriptionPermissionCopy.message(baseUrl: "https://ntfy.sh", topicURL: "https://ntfy.sh/a", topicCount: 1),
                       String(localized: "Allow notifications so messages show up on your lock screen, even when notif is closed."))
    }

    static let newKeys = [
        "For instant banners, %@ watches your ntfy.sh topics. It keeps no message text.",
        "Instant banners for ntfy.sh and other servers is off in Settings, so messages on ntfy.sh appear only when you open the app or refresh. See %@.",
        "Instant banners for ntfy.sh and other servers",
        "notif sends %@ this installation's ID, your ntfy.sh topic names and a hash of each topic on your other servers, so it can wake this device. It keeps no message text.", "Privacy details",
        "For these topics, opening the app lets it set up or repair banners. notif also keeps this device's list current in the background when the system allows it, which isn't guaranteed.",
        "With push working, servers set to forward directly to %@ can still wake this device.",
        "Instant banners", "No topics watched yet", "%lld topics watched", "Show %lld more",
        "This ntfy.sh topic needs a login, so there are no banners. With your login saved, open or refresh the app to see messages.",
        "Checking whether this topic is public on ntfy.sh. Until then, new messages show when you open the app.",
        "Waiting to check if this ntfy.sh topic is public. Open or refresh the app to see messages.",
        "%@ couldn't watch this ntfy.sh topic. notif checks again when it next runs, about once a day. Until then, open the app to see messages.",
        "This address or topic name can't be watched on ntfy.sh. Open the app to see messages.",
        "This list is over the 100-topic limit. Open the app to see messages.",
        "Instant banners through ntfy.sh are off in Settings. Open the app to see messages via ntfy.sh.",
        "Waiting for %@ to stop watching this device's topics. Without confirmation, notif asks again when it next runs.",
        "%@ couldn't take this device's topic list. notif tries again when it next runs. Until then, messages through ntfy.sh show when you open the app.",
        "Waiting for %@ to accept the list. Then messages can wake this device.",
        "%@ no longer has this device's list. notif resends it when it next runs. If banners don't return, open notif.",
        "%@ may not be watching all ntfy.sh topics while reconnecting or waiting for request limits to reset. Some messages may only appear when you open the app.",
        "Push setup for this topic isn't complete. For now, open the app to see messages.",
        "No recent forwarding confirmed for this topic. Tap Check again to check the next eligible message.",
        "Check again", "notif will try to check the next eligible message it fetches for this topic within 24 hours.", "Pending", "Unavailable, will retry",
        "This message isn't available from %@ right now. It may have expired, the server may not keep messages, or it may not have arrived there yet.",
        "The relay didn’t confirm a wake-up for the last checked message. If this keeps happening, ask your server admin to check the forwarding settings.",
        "Last registration", "Never", "Bridge connection",
        "Checking…", "Accepted", "Rejected by the server", "Rate limited, will retry", "Bridge full, will retry",
        "Server error, will retry", "No connection, will retry", "Connected", "Some topics may be waiting for push", "Waiting to retry", "Waiting to retry after %@",
        "Removing %lld topics from %@", "%@ hasn't confirmed yet. notif asks again the next time it runs.", "Watch limit reached, will retry",
        "Not registered yet", "Couldn't check", "%@, %@", "On", "Off",
        "This relay does not offer an automatic check. On your server, check upstream-base-url (https://ntfy.sh with instant banners on in Settings, or https://ntf-ai.app), its canonical base-url, and outbound HTTPS. No automatic result is available.",
        "No newer forwarded wake-up was observed during this check (about 10 seconds). Check upstream-base-url (https://ntfy.sh with instant banners on in Settings, or https://ntf-ai.app), the canonical base-url, outbound HTTPS, and the relay's status. Network or FCM trouble, delays, or evicted history can give the same result.",
        "Your server's upstream-base-url must be https://ntfy.sh, with instant banners on in Settings, or %@. Its configured base-url must exactly match the server address used for this subscription, including scheme, port, path and spelling. The relay keeps only recent acceptance times (up to 2 minutes); it does not report device delivery.",
    ]

    func testRefusedListOnlyMentionsDirectForwardingForSelfHostedServers() {
        let reason = NtfyShBridgeCopy.reason(.bridgeUnavailable)
        XCTAssertFalse(reason.contains(NtfyShBridgeCopy.directUpstreamNote))
        XCTAssertEqual(NtfyShBridgeCopy.reason(.bridgeUnavailable, selfHosted: true),
                       reason + " " + NtfyShBridgeCopy.directUpstreamNote)
        XCTAssertFalse(NtfyShBridgeCopy.reason(.directWatchUnreachable, selfHosted: true)
            .contains(NtfyShBridgeCopy.directUpstreamNote))
    }

    func testEveryNewStringResolvesInEveryLanguage() throws {
        for language in ["en", "de", "es", "fr", "it", "nl", "pl"] {
            let bundle = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj").flatMap(Bundle.init(path:)), language)
            for key in Self.newKeys {
                let value = bundle.localizedString(forKey: key, value: "__missing__", table: nil)
                XCTAssertNotEqual(value, "__missing__", "\(language): \(key)")
                if language != "en", key != "%@, %@" {
                    XCTAssertNotEqual(value, key, "\(language) is untranslated: \(key)")
                }
            }
        }
    }

    /// From 1.39 the footer is two sentences and links to the privacy page, which carries the rest: both hash checks
    /// ("Check again", "Check self-hosted wake-ups"), the credential checks and the opt-out (operator, 2026-12-08;
    /// inline it filled over half an iPad screen at accessibility sizes). The footer still says what is sent.
    func testTheFooterSaysWhatIsSentAndLinksToThePrivacyPage() throws {
        let footer = NtfyShBridgeCopy.settingFooter
        for part in ["installation's ID", "ntfy.sh topic names", "a hash of each topic", "no message text"] {
            XCTAssertTrue(footer.contains(part), part)
        }
        XCTAssertEqual(URL(string: Config.privacyUrl)?.host, URL(string: Config.supportUrl)?.host)
        XCTAssertEqual(URL(string: Config.privacyUrl)?.path, "/docs/privacy")
    }

    func testRetiredStringsAreGone() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).resourceURL?.appendingPathComponent("Localization/Localizable.xcstrings"))
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let keys = try XCTUnwrap(catalog["strings"] as? [String: Any]).keys
        XCTAssertFalse(keys.contains("Topics on ntfy.sh have no instant banners in this app. Messages appear when you open the app or refresh. For banners, move your topic to %@. See %@."))
        XCTAssertFalse(keys.contains { $0.hasPrefix("For instant delivery from your own server, add") })
        XCTAssertFalse(keys.contains { $0.contains("Topics that need a login on ntfy.sh aren't watched.") })
        XCTAssertFalse(keys.contains("ntfy.sh topics watched"))
        XCTAssertFalse(keys.contains("%@ couldn't watch this ntfy.sh topic. When active, notif checks again about once a day. Until then, open the app to see messages."))
        // Retired in the 1.30 fix round (review-130 #4, #7, #12).
        for retired in ["And %lld more", "Needs a login on ntfy.sh, so new messages show when you open the app.",
                        "Checking whether anyone can read this topic on ntfy.sh. Until then, new messages show when you open the app.",
                        "Instant banners for ntfy.sh and other servers is off in Settings, so new messages show when you open the app.",
                        "%@ is busy or unreachable and will retry on its own. Until then, new messages show when you open the app.",
                        // Retired in fix round 2 (review-130b #10, #11, #12).
                        "Reconnecting to ntfy.sh", "%@ is reconnecting to ntfy.sh. Until it is back, new messages show when you open the app.",
                        "A server whose upstream is %@ still wakes this device.", "The next message from this server will be checked.",
                        "This message is no longer on %@, or the server doesn't keep messages.",
                        "Being added to what %@ watches. Instant banners start once it accepts the list.",
                        "Checking with ntfy.sh whether anyone can read this topic. Until then, new messages show when you open the app.",
                        "Instant banners start once notif has been opened after installing or updating. notif keeps this device's list current in the background when the system allows it, which isn't guaranteed; if banners stop, open notif.",
                        // Retired in fix round 3 (review-130c C8, C9).
                        "ntfy.sh didn't let notif check this topic, so it gets no instant banners for now. notif checks again when it next runs, about once a day. Until then, new messages show when you open the app.",
                        "Removing this device's topics from %@. notif tries again the next time it runs.",
                        "%@ isn't watching ntfy.sh for this device right now. It may be reconnecting, or waiting until ntfy.sh accepts more requests. Until then, new messages show when you open the app.",
                        "Not watching ntfy.sh right now", "Will check again shortly",
                        "notif checks the next message from this server that arrives within a day.",
                        // Retired in fix round 4 (review-130d D6, D8).
                        "Topics added as http://ntfy.sh or www.ntfy.sh get instant banners too.",
                        "Notification status lists each topic that won't get instant banners and why, including a self-hosted server that isn't set up for them.",
                        "Background wake-ups now renew instant banners, so you rarely need to open the app to keep them.",
                        // Retired in fix round 5 (review-130e E1, E2, E7, E8).
                        "Public ntfy.sh topics get instant banners even with an ntfy.sh login saved. A topic that needs that login says so, and its messages show when you open the app.",
                        "When the system wakes notif in the background, it now renews instant banners, so you rarely need to open the app to keep them.",
                        "Waiting to check whether this topic is public on ntfy.sh. notif checks a few topics each time it runs, and this one is waiting its turn. Until then, new messages show when you open the app.",
                        "No wake-up arrived for recent messages, so this server isn't set up for instant banners. Ask its admin to set upstream-base-url to https://ntfy.sh and base-url to exactly %@, the address this app uses. Until then, new messages show when you open the app.",
                        "No recent forwarding confirmed for this server. If banners don't come, its upstream-base-url may not be https://ntfy.sh, or its base-url may not be exactly %@. Check again to test with the next message.",
                        "notif checks the next eligible message from this server that arrives within 24 hours."] {
            XCTAssertFalse(keys.contains(retired), retired)
        }
        XCTAssertFalse(keys.contains { $0.hasPrefix("%@ watches your ntfy.sh topics") })
        XCTAssertFalse(keys.contains { $0.contains("within about a day") })
        XCTAssertFalse(keys.contains { $0.contains("For your other servers, notif may ask") })
        XCTAssertFalse(keys.contains { $0.contains("isn't set up for instant banners") }, "no setup verdict from one lookup (review-130e E2)")
    }

    func testLocalNetworkHostsAreRecognized() {
        for url in ["http://192.168.1.20:8080", "http://192.168.1.5", "https://172.20.0.2", "http://169.254.3.4",
                    "http://ntfy.local", "http://nas.lan", "http://server.home.arpa", "http://nas", "http://[fd12:3456::1]:80", "http://[fe80::1]"] {
            XCTAssertTrue(LocalNetworkHint.isLocalHost(url), url)
        }
        for url in ["https://ntfy.sh", "https://ntfy-me.com", "http://172.32.0.1", "http://8.8.8.8", "http://localhost:8080",
                    "https://ntfy.example.com", "http://100.64.0.1", "not a url"] {
            XCTAssertFalse(LocalNetworkHint.isLocalHost(url), url)
        }
    }

    func testOfflineErrorFromLocalServerExplainsLocalNetworkAccess() {
        let offline = URLError(.notConnectedToInternet)
        let hint = LocalNetworkHint.message(for: offline, baseUrl: "http://192.168.1.20:8080")
        XCTAssertNotNil(hint)
        XCTAssertTrue(hint?.contains("Local Network") ?? false)
        XCTAssertNil(LocalNetworkHint.message(for: offline, baseUrl: "https://ntfy.sh"), "a public server keeps the real offline error")
        XCTAssertNil(LocalNetworkHint.message(for: URLError(.timedOut), baseUrl: "http://192.168.1.20:8080"), "only the refused-connection error gets the hint")
    }
}

// MARK: - A5: a wake-up that beats the server's cache write

final class SingleMessagePollTests: XCTestCase {
    private func message(_ id: String = "m1") -> Message {
        Message(id: id, time: 1_800_000_000, event: "message", topic: "alerts", message: "real text")
    }

    /// A clock the scheduler advances, so the backoff runs instantly.
    private final class FakeTime {
        var now: TimeInterval = 0
        var delays: [TimeInterval] = []
        var timeouts: [TimeInterval] = []
    }

    private func run(_ answers: [(Message?, Error?)], deadline: TimeInterval = NotificationServiceTiming.pollTimeout,
                     answerTakes: TimeInterval = 0.1, dispatchLate: TimeInterval = 0) -> (Message?, Error?, Int, FakeTime) {
        let time = FakeTime()
        var queue = answers
        var result: (Message?, Error?, Int)?
        SingleMessagePoll.run(deadline: deadline, clock: { time.now }, schedule: { delay, work in
            time.delays.append(delay); time.now += delay + dispatchLate; work()
        }, cutoff: { _, _ in }, fetch: { timeout, done in
            time.timeouts.append(timeout)
            // Like URLSession: a read that would take longer than its timeout times out.
            guard answerTakes <= timeout else { time.now += timeout; done(nil, URLError(.timedOut)); return nil }
            time.now += answerTakes
            let next = queue.isEmpty ? (nil, PollEmptyResult()) : queue.removeFirst()
            done(next.0, next.1)
            return nil
        }) { message, error, attempts in
            XCTAssertNil(result, "completion runs once")
            result = (message, error, attempts)
        }
        let r = try! XCTUnwrap(result)
        return (r.0, r.1, r.2, time)
    }

    /// Red on b0f4a48: the first empty 200 delivered "Open the app to load it".
    func testEmptyAnswersAreAskedAgainUntilTheMessageIsStored() {
        let (message, error, attempts, time) = run([(nil, PollEmptyResult()), (nil, PollEmptyResult()), (self.message(), nil)])
        XCTAssertEqual(message?.message, "real text")
        XCTAssertNil(error)
        XCTAssertEqual(attempts, 3)
        XCTAssertEqual(time.delays, [0.4, 0.8])
    }

    func testRealErrorsAreNotRetried() {
        for failure: Error in [URLError(.timedOut), URLError(.notConnectedToInternet), PollHTTPError(status: 401, retryAfter: nil, retryCondition: nil)] {
            let (message, error, attempts, time) = run([(nil, failure), (self.message(), nil)])
            XCTAssertNil(message)
            XCTAssertNotNil(error)
            XCTAssertEqual(attempts, 1, "\(failure)")
            XCTAssertEqual(time.delays, [])
        }
    }

    /// A request limit frees up in seconds. Giving up at once put "Open the app to load it" on the Lock
    /// Screen while the server had the message (Test iPhone, 2026-12-21).
    func testALimitedReadIsAskedAgainInsideTheDeadline() {
        func limited(_ retryAfter: String? = nil, _ condition: String? = nil) -> (Message?, Error?) {
            (nil, PollHTTPError(status: 429, retryAfter: retryAfter, retryCondition: condition))
        }
        let (message, error, attempts, time) = run([limited(), limited("3"), (nil, PollEmptyResult()), (self.message(), nil)])
        XCTAssertEqual(message?.message, "real text")
        XCTAssertNil(error)
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(time.delays, [2, 4, 0.4])
        let (_, stillLimited, tries, end) = run([limited(), limited(), limited(), (self.message(), nil)])
        XCTAssertEqual(PollFailure.classify(stillLimited), .rateLimited)
        XCTAssertEqual(tries, 3)
        XCTAssertLessThanOrEqual(end.now, NotificationServiceTiming.pollTimeout)
        // A server that names a longer wait, or says waiting won't help, is believed.
        for answer in [limited("60"), limited("60", "time"), limited(nil, "state-change")] {
            XCTAssertEqual(run([answer, (self.message(), nil)]).2, 1)
        }
    }

    /// Every retry empty: the server consistently says it doesn't have the message (review-130 #11).
    func testRetriesStayInsideTheDeadlineAndAConsistentEmptyIsMissing() {
        let (message, error, attempts, time) = run([], answerTakes: 0.3)
        XCTAssertNil(message)
        XCTAssertTrue(error is PollMissingResult, "\(String(describing: error))")
        XCTAssertEqual(time.delays, [0.4, 0.8, 1.6, 3.2])
        XCTAssertEqual(attempts, 5)
        XCTAssertLessThanOrEqual(time.now, NotificationServiceTiming.pollTimeout)
        XCTAssertEqual(time.timeouts.first, NotificationServiceTiming.pollTimeout)
        XCTAssertTrue(zip(time.timeouts, time.timeouts.dropFirst()).allSatisfy { $0 > $1 })
        // A slow server: the next wait would pass the deadline, so it stops early, inconclusive.
        let (_, slowError, slowAttempts, slow) = run([], answerTakes: 1.5)
        XCTAssertLessThan(slowAttempts, 5)
        XCTAssertFalse(slowError is PollMissingResult, "running out of time is not evidence the message is gone")
        XCTAssertLessThanOrEqual(slow.now, NotificationServiceTiming.pollTimeout)
    }

    /// Red on 5e5938c: a home server that took 0.2 to 0.9 s an answer said four times that it had no
    /// such message, and a stranger's alert still said "Open the app to load it" (Test iPhone, 2026-12-22).
    func testFourEmptyAnswersSettleItOnASlowServer() {
        for takes in [0.45, 0.6, 0.8] {
            let (message, error, attempts, time) = run([], answerTakes: takes)
            XCTAssertNil(message)
            XCTAssertTrue(error is PollMissingResult, "\(takes) s: \(String(describing: error))")
            XCTAssertEqual(attempts, 4)
            XCTAssertGreaterThan(time.now, 4)
            XCTAssertLessThanOrEqual(time.now, NotificationServiceTiming.pollTimeout)
        }
        // A real failure after four empty answers is still that failure.
        let empty: (Message?, Error?) = (nil, PollEmptyResult())
        let (_, refused, _, _) = run([empty, empty, empty, empty, (nil, PollHTTPError(status: 401, retryAfter: nil, retryCondition: nil))])
        XCTAssertEqual(PollFailure.classify(refused), .unauthorized)
        // Three are not enough.
        XCTAssertFalse(run([], answerTakes: 1.4).1 is PollMissingResult)
    }

    /// Red on 0c3563e (review-130 #5): a retry that dequeued late, or an answer that came after
    /// the budget, still ran.
    func testALateRetryOrALateAnswerDoesNotRunPastTheDeadline() {
        let (_, error, attempts, time) = run([], dispatchLate: 5)
        XCTAssertEqual(attempts, 2, "the second retry dequeued past the deadline and didn't start")
        XCTAssertTrue(error is PollEmptyResult)
        XCTAssertLessThanOrEqual(time.timeouts.count, 2)
        let (message, lateError, _, _) = run([(self.message(), nil)], deadline: 2, answerTakes: 3)
        XCTAssertNil(message, "an answer after the deadline is dropped")
        XCTAssertEqual((lateError as? URLError)?.code, .timedOut)
    }

    func testTheCutoffCancelsTheReadAndCompletesOnce() {
        var fire: (() -> Void)?
        var cancelled = 0
        var answer: ((Message?, Error?) -> Void)?
        var results: [Error?] = []
        SingleMessagePoll.run(deadline: 8, clock: { 0 }, schedule: { _, work in work() }, cutoff: { _, work in fire = work },
                              fetch: { _, done in answer = done; return { cancelled += 1 } }) { _, error, _ in results.append(error) }
        XCTAssertTrue(results.isEmpty)
        fire?()
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(results.count, 1)
        answer?(Message(id: "m1", time: 1, event: "message", topic: "alerts"), nil)
        XCTAssertEqual(results.count, 1, "a late answer finds the gate closed")
    }

    func testAnOldWakeIsReadOnce() {
        XCTAssertEqual(SingleMessagePoll.delays(messageAge: 5), SingleMessagePoll.emptyRetryDelays)
        XCTAssertEqual(SingleMessagePoll.delays(messageAge: nil), SingleMessagePoll.emptyRetryDelays)
        XCTAssertEqual(SingleMessagePoll.delays(messageAge: 120), [])
    }

    /// Red on 0c3563e (review-130 #11): a message the server no longer has said "Open the app to load it".
    func testMissingMessageCopyOnlyForAConsistentEmpty() {
        let content = UNMutableNotificationContent()
        let missing = NotificationHealth.fetchFailureContent(content, topic: "alerts", missingOn: "home.example")
        XCTAssertEqual(missing.body, DeliveryHealthCopy.missingMessage(server: "home.example"))
        XCTAssertEqual(missing.body, String(localized: "This message isn't available from \("home.example") right now. It may have expired, the server may not keep messages, or it may not have arrived there yet."))
        let network = NotificationHealth.fetchFailureContent(content, topic: "alerts")
        XCTAssertEqual(network.body, DeliveryHealthCopy.fetchFailure(topic: "alerts"))
    }

    /// Red on b0f4a48: an empty 200 was a JSON decode error, indistinguishable from garbage.
    func testEmptyBodyIsTheDistinctNotStoredYetError() throws {
        for body in ["", "\n", "  \n\n"] {
            XCTAssertThrowsError(try ApiService.singleMessage(from: Data(body.utf8), id: "m1")) { XCTAssertTrue($0 is PollEmptyResult) }
        }
        let other = #"{"id":"zz","time":1,"event":"message","topic":"alerts","message":"x"}"#
        XCTAssertThrowsError(try ApiService.singleMessage(from: Data(other.utf8), id: "m1")) { XCTAssertTrue($0 is PollEmptyResult) }
        XCTAssertThrowsError(try ApiService.singleMessage(from: Data("<html>".utf8), id: "m1")) { XCTAssertFalse($0 is PollEmptyResult) }
        let line = #"{"id":"m1","time":1,"event":"message","topic":"alerts","message":"real text"}"#
        XCTAssertEqual(try ApiService.singleMessage(from: Data((line + "\n").utf8), id: "m1").message, "real text")
    }
}

// MARK: - A4: self-hosted servers that never wake the device

final class SelfHostedWakeCheckTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite = ""
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var replies: [(Int, String)] = []
    private var sent: [URLRequest] = []
    private var check: SelfHostedWakeCheck!
    private let base = "http://192.168.1.20:8099"
    private var dir: URL!

    override func setUp() {
        super.setUp()
        suite = "SelfHostedWakeCheckTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        dir = BridgeTestState.directory()
        check = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { [unowned self] request, done in
            self.sent.append(request)
            let (status, body) = self.replies.isEmpty ? (200, #"{"relayed":false,"relayed_at":null,"window_seconds":120}"#) : self.replies.removeFirst()
            done(Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil), nil)
        }, schedule: { [unowned self] delay, work in self.clock = self.clock.addingTimeInterval(delay); work() },
           now: { [unowned self] in self.clock }, stateDirectory: dir)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private var garageHash: String { topicHash(baseUrl: base, topic: "garage") }

    /// One fresh message found by a poll after "Check again" (`armed`), for the watch that began at
    /// `watchStart`; the verdict, if a check ran.
    @discardableResult
    private func arrive(age: TimeInterval = 2, topic: String = "garage", strong: Bool = true, armed: Bool = true,
                        watch: @escaping () -> Date? = { .distantPast }) -> SelfHostedWakeCheck.Verdict? {
        if armed { check.arm(hash: topicHash(baseUrl: base, topic: topic)) }
        var verdict: SelfHostedWakeCheck.Verdict?? = .none
        check.messageArrivedByPoll(baseUrl: base, topic: topic, messageTime: clock.addingTimeInterval(-age),
                                   watch: watch, evidence: { strong }) { verdict = .some($0) }
        return verdict ?? nil
    }

    /// Red on b0f4a48: a server that never forwarded looked the same as a working one. Since fix
    /// round 4 the hard state comes only from a "Check again" miss with the connection confirmed.
    func testACheckAgainMissFlagsNotSetUpAndAWakeClearsIt() throws {
        XCTAssertEqual(arrive(), .missed)
        XCTAssertEqual(sent.count, 1)
        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy-me.com/v1/ntfyme/relay-check")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String], ["hash": garageHash])
        XCTAssertEqual(check.diagnosis(hash: garageHash, watchStart: .distantPast), .checkMissed)
        XCTAssertFalse(check.isArmed(hash: garageHash), "one message per tap")
        check.recordWake(hash: garageHash)
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: .distantPast))
    }

    /// Red on 0c3563e (review-130 #8): misses while the bridge's connection wasn't confirmed told
    /// the admin to fix a server that may be fine. Since fix round 5 (review-130e E2) such a
    /// "Check again" answer says nothing, and never feeds the automatic count.
    func testCheckMissesWithoutConfirmedForwardingSayNothing() {
        for _ in 0..<3 {
            XCTAssertEqual(arrive(strong: false), .missed)
            clock = clock.addingTimeInterval(SelfHostedWakeCheck.globalInterval)
        }
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: .distantPast))
        XCTAssertNil(check.entry(hash: garageHash)?.weakMisses)
    }

    /// Red on 0c3563e: a wake recorded by the extension while the check was on the wire was
    /// overwritten by the miss computed before it.
    func testAWakeThatLandsDuringTheCheckWins() {
        let lateWake = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { [unowned self] request, done in
            self.clock = self.clock.addingTimeInterval(1)
            SelfHostedWakeCheck(defaults: self.defaults, network: false, now: { self.clock }, stateDirectory: self.dir).recordWake(hash: self.garageHash)
            done(Data(#"{"relayed":false,"relayed_at":null,"window_seconds":120}"#.utf8),
                 HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }, schedule: { _, work in work() }, now: { [unowned self] in self.clock }, stateDirectory: dir)
        check = lateWake
        _ = arrive()
        XCTAssertEqual(check.entry(hash: garageHash)?.misses, 0)
        XCTAssertNil(check.entry(hash: garageHash)?.weakMisses)
    }

    /// At most one relay check a minute across all topics, so many taps can't burst the relay.
    func testChecksArePacedAcrossTopics() {
        XCTAssertEqual(arrive(topic: "garage"), .missed)
        XCTAssertNil(arrive(topic: "porch"))
        clock = clock.addingTimeInterval(SelfHostedWakeCheck.globalInterval)
        XCTAssertEqual(arrive(topic: "porch"), .missed)
        XCTAssertEqual(sent.count, 2)
    }

    func testARelayedWakeUpAtTheMessageTimeIsWorking() {
        let at = Int64(clock.timeIntervalSince1970 * 1000)
        replies = [(200, #"{"relayed":true,"relayed_at":\#(at),"window_seconds":120}"#)]
        XCTAssertEqual(arrive(age: 12), .relayed)
        XCTAssertEqual(check.entry(hash: garageHash)?.misses, 0)
    }

    func testAnOlderRelayDoesNotCountForThisMessage() {
        let at = Int64((clock.timeIntervalSince1970 - 60) * 1000)
        replies = [(200, #"{"relayed":true,"relayed_at":\#(at),"window_seconds":120}"#)]
        XCTAssertEqual(arrive(age: 2), .missed)
    }

    func testErrorsAndRateLimitsChangeNothing() {
        replies = [(429, ""), (500, ""), (200, "nonsense")]
        for _ in 0..<3 {
            XCTAssertEqual(arrive(), .unknown)
            clock = clock.addingTimeInterval(NtfyMeHostCooldown.maxRetryAfter + 1)
        }
        XCTAssertEqual(check.entry(hash: garageHash)?.misses, 0)
    }

    /// Fix round 4 (review-130d D6): nothing is looked up that "Check again" didn't ask for.
    func testNoCheckUnlessArmedOrForOldMessages() {
        XCTAssertNil(arrive(armed: false), "nobody asked")
        XCTAssertNil(arrive(age: 300), "the relay keeps 120 s")
        XCTAssertEqual(sent.count, 0)
        clock = clock.addingTimeInterval(SelfHostedWakeCheck.globalInterval)
        XCTAssertEqual(arrive(), .missed)
        XCTAssertEqual(sent.count, 1)
    }

    func testWaitsUntilTheForwardHadTimeToLand() {
        var waited: TimeInterval = 0
        check = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { _, done in
            done(Data(#"{"relayed":false,"relayed_at":null,"window_seconds":120}"#.utf8),
                 HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }, schedule: { delay, work in waited = delay; work() }, now: { [unowned self] in self.clock }, stateDirectory: dir)
        arrive(age: 1)
        XCTAssertGreaterThan(waited, 0)
        XCTAssertEqual(waited, SelfHostedWakeCheck.minMessageAge - 1, accuracy: 0.001)
    }

    /// Only polled self-hosted messages, and only for a hash the bridge's last accepted list holds.
    func testOnlyPolledSelfHostedMessagesTheBridgeHoldsAreChecked() throws {
        let m = Message(id: "m", time: Int64(clock.timeIntervalSince1970) - 2, event: "message", topic: "garage")
        let bridge = NtfyShBridge(store: Store(inMemory: true, credentialStore: InMemoryCredentialStore()), defaults: defaults,
                                  network: false, appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock },
                                  stateDirectory: BridgeTestState.directory())
        check.arm(hash: garageHash)
        for server in ["https://ntfy.sh", "https://ntfy-me.com", base] {
            SubscriptionManager.checkWakeUps(baseUrl: server, messages: [m], check: check, bridge: bridge, appBaseUrl: "https://ntfy-me.com",
                                             subscribed: { _, _ in true })
        }
        XCTAssertEqual(sent.count, 0, "not admitted: the bridge never accepted this hash")
        var record = BridgeRecord()
        record.acceptedSignature = "t:|h:" + garageHash
        record.lastOutcome = .ok
        bridge.recordFile.update { stored -> (write: Bool, result: Void) in stored = record; return (true, ()) }
        SubscriptionManager.checkWakeUps(baseUrl: base, messages: [m], check: check, bridge: bridge, appBaseUrl: "https://ntfy-me.com",
                                         subscribed: { _, _ in true })
        XCTAssertEqual(sent.count, 1)
        XCTAssertNil(check.entry(hash: garageHash)?.weakMisses, "no confirmed connection: says nothing")
        XCTAssertEqual(check.entry(hash: garageHash)?.misses, 0)
    }
}

// MARK: - review-130 #3: every ntfy.sh alias is fetched over https://ntfy.sh

final class NtfyShTransportTests: XCTestCase {
    /// Red on 0c3563e: a row saved as http://ntfy.sh polled over plain http (credentials in the
    /// clear), and one saved as www.ntfy.sh polled a host that doesn't resolve.
    func testEveryAliasIsFetchedOverHttpsNtfySh() {
        let cases = [
            ("http://ntfy.sh/alerts/json?poll=1&id=m1", "https://ntfy.sh/alerts/json?poll=1&id=m1"),
            ("https://www.ntfy.sh/alerts/json?poll=1", "https://ntfy.sh/alerts/json?poll=1"),
            ("http://WWW.ntfy.sh:80/a", "https://ntfy.sh/a"),
            ("https://ntfy.sh:443/a", "https://ntfy.sh/a"),
            ("https://ntfy.sh/a", "https://ntfy.sh/a"),
        ]
        for (from, to) in cases {
            XCTAssertEqual(NtfyShAddress.transportURL(URL(string: from)!).absoluteString, to, from)
        }
        for same in ["https://ntfy.sh:8443/a", "http://home.example/a", "https://notntfy.sh/a", "http://192.168.1.20:8080/a"] {
            XCTAssertEqual(NtfyShAddress.transportURL(URL(string: same)!).absoluteString, same)
        }
    }

    func testCredentialsGoWithTheCanonicalRequestAndStayOffOtherHosts() {
        let credentials = InMemoryCredentialStore()
        _ = credentials.setHTTPHeaders(["X-Token": "secret"], baseUrl: "https://ntfy.sh")
        let api = ApiService(credentialStore: credentials)
        for row in ["http://ntfy.sh", "https://www.ntfy.sh"] {
            let url = URL(string: topicUrl(baseUrl: row, topic: "alerts") + "/json?poll=1")!
            let request = api.newRequest(url: url, baseUrl: row, user: BasicUser(username: "u", password: "p"))
            XCTAssertEqual(request.url?.absoluteString, "https://ntfy.sh/alerts/json?poll=1", row)
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"), row)
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Token"), "secret", "headers saved for https://ntfy.sh serve every alias")
            var away = request
            away.url = URL(string: "https://elsewhere.example/x")
            let redirected = ServerCredentials.removingCredentialsFromCrossOriginRedirect(away, baseUrl: row, customHeaderNames: ["X-Token"])
            XCTAssertNil(redirected.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(redirected.value(forHTTPHeaderField: "X-Token"))
            let same = ServerCredentials.removingCredentialsFromCrossOriginRedirect(request, baseUrl: row, customHeaderNames: ["X-Token"])
            XCTAssertNotNil(same.value(forHTTPHeaderField: "Authorization"), "https://ntfy.sh is this row's origin now")
        }
    }

    /// Upgrade fixture: rows saved as http:// and www. keep their spelling, object and messages;
    /// only the transport changes, and a login saved under any spelling serves them.
    func testUpgradedAliasRowsKeepTheirDataAndFindTheLogin() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        for row in ["http://ntfy.sh", "https://www.ntfy.sh"] {
            let subscription = store.saveSubscription(baseUrl: row, topic: "alerts")
            let id = subscription.objectID
            XCTAssertEqual(store.getBasicUser(baseUrl: row)?.username, "u", row)
            XCTAssertEqual(store.getSubscription(baseUrl: row, topic: "alerts")?.objectID, id)
            XCTAssertEqual(subscription.baseUrl, row)
        }
        XCTAssertNil(store.getBasicUser(baseUrl: "https://home.example"))
    }
}

// MARK: - review-130 #5: an alert claimed before its row exists

final class PresentationClaimTests: XCTestCase {
    /// Red on 0c3563e: the extension's fallback for a poll_request recorded nothing (no row yet),
    /// so the app's next poll alerted the same message again.
    func testAClaimBeforeTheRowExistsKeepsTheLaterPollQuiet() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        let message = Message(id: "m1_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "open")
        XCTAssertFalse(store.wasAlerted(message: message, baseUrl: "https://home.example"))
        store.recordPresentation(message: message, baseUrl: "https://home.example")
        XCTAssertTrue(store.wasAlerted(message: message, baseUrl: "https://home.example"))
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://home.example/"))
        let other = Message(id: "m2_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        XCTAssertFalse(store.wasAlerted(message: other, baseUrl: "https://home.example"))
        // The app's poll stores the row later: it is not a candidate to alert.
        _ = store.ingest(pushedMessage: message, baseUrl: "https://home.example", topic: "door")
        XCTAssertTrue(store.alertCandidates(from: [message], baseUrl: "https://home.example").isEmpty)
    }
}

extension PresentationClaimTests {
    /// The claims go with the topic's rows: resubscribing doesn't inherit a deleted topic's claims.
    func testUnsubscribingDropsTheTopicsClaims() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let row = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        let message = Message(id: "m3_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "open")
        store.recordPresentation(message: message, baseUrl: "https://home.example")
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://home.example"))
        XCTAssertTrue(store.delete(subscription: row))
        XCTAssertFalse(store.hasClaimBeforeRow(message: message, baseUrl: "https://home.example"))
    }
}

// MARK: - 1.30 fix round 2 (review-130b)

extension NtfyShBridgeTests {
    private func spin(_ seconds: TimeInterval = 0.2) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

    private var watchPosts: Int {
        BridgeStubProtocol.sent.filter { $0.request.httpMethod == "POST" && $0.request.url?.path == "/v1/ntfai/watch" }.count
    }

    private func stubSession() -> URLSession { BridgeStubProtocol.session() }

    private func until(_ timeout: TimeInterval = 3, _ condition: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !condition() && Date() < end { spin(0.05) }
        return condition()
    }

    // A: observer recursion

    /// Red on 15669a0 (review-130b A): `reload()` posted the notification that the status screen
    /// and Topic details answer with `reload()`.
    func testReloadNeverPostsTheChangeNotification() {
        save("https://ntfy.sh", "a")
        sync()
        spin()
        var posts = 0
        let token = NotificationCenter.default.addObserver(forName: .ntfyShBridgeStateChanged, object: nil, queue: nil) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        bridge.reload()
        let other = makeBridge()
        other.reload()
        spin()
        XCTAssertEqual(posts, 0)
    }

    /// Red on 15669a0 (review-130b A): the first change posted while the screen was open recursed
    /// until the stack overflowed. Hosted unseeded: a post terminates, and a real change written
    /// by another writer on the same files (as the extension is) reaches the open screen.
    func testTheHostedStatusScreenSurvivesAChangeAndShowsIt() {
        save("https://ntfy.sh", "a")
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIHostingController(rootView: NotificationStatusView(bridge: bridge).environmentObject(AppDelegate()).environmentObject(Store.shared))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        spin(0.3)
        NotificationCenter.default.post(name: .ntfyShBridgeStateChanged, object: nil)
        spin(0.3)
        // Another writer registers; the Darwin signal brings the open screen's bridge up to date.
        BridgeStateSignal.observeOtherProcesses()
        let other = makeBridge()
        let done = expectation(description: "other writer")
        other.sync(reason: "other process") { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertNotNil(other.currentRecord.acceptedSignature)
        XCTAssertTrue(until { self.bridge.record == other.currentRecord }, "the open screen re-read the other writer's record")
    }

    // E: unreadable store

    /// Red on 15669a0 (review-130b E): an unreadable store read as no subscriptions, and the empty
    /// replacement removed every name the server held.
    func testAnUnreadableStoreSendsNoReplacement() throws {
        save("https://ntfy.sh", "a")
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a"])
        let posts = watchPosts
        bridge.readSubscriptions = { nil }
        clock += 2 * 24 * 3600
        sync("store unreadable")
        XCTAssertEqual(watchPosts, posts, "no replacement from an unreadable store")
        XCTAssertNotNil(bridge.currentRecord.acceptedSignature)
        XCTAssertEqual(bridge.subscribedSet(), .empty, "the screens show nothing rather than a guess")
    }

    // #4: names that may be protected

    /// Red on 15669a0 (review-130b #4): a Keychain read failure read as "no headers", so the name
    /// went out unchecked. Unknown credentials count as a login, and a failed check withholds it.
    func testAnUnreadableKeychainCountsAsALogin() throws {
        let credentials = try XCTUnwrap(store.credentialStore as? InMemoryCredentialStore)
        credentials.setHeaderReadsFail(true)
        save("https://ntfy.sh", "a_q7x")
        BridgeStubProtocol.reply = { request in
            request.url?.path == "/a_q7x/auth" ? .success((429, [:], "")) : .success((200, [:], #"{"watching":0,"expires":1900000000}"#))
        }
        sync()
        XCTAssertTrue(BridgeStubProtocol.sent.contains { $0.request.url?.path == "/a_q7x/auth" }, "checked first")
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, [])
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a_q7x", fcmBound: true), .held(.waitingToCheck), "no check out now (review-130e E8)")
    }

    /// Red on 15669a0 (review-130b #4): a name the server already held stayed in every
    /// replacement while its recheck failed. A failed or rate-limited recheck withholds it until a fresh 200.
    func testAFailedRecheckWithholdsTheNameUntilAFresh200() throws {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        save("https://ntfy.sh", "a_q7x")
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a_q7x"])
        clock += 25 * 3600
        BridgeStubProtocol.reply = { request in
            request.url?.path == "/a_q7x/auth" ? .success((429, ["Retry-After": "60"], "")) : .success((200, [:], #"{"watching":0,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(bridge.subscribedSet().ntfyShTopics, [])
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a_q7x", fcmBound: true), .held(.waitingToCheck), "no check out now (review-130e E8)")
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [], "the replacement drops it")
        clock += 2 * 3600
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a_q7x"], "a fresh 200 brings it back")
    }

    /// Red on 15669a0 (review-130b #4): the last answer saved won, so a check that started before
    /// the relay's refusal could undo it.
    func testNewerAccessEvidenceWins() {
        let refusal = NtfyShAccess(state: .refused, checked: clock)
        let olderCheck = NtfyShAccess(state: .open, checked: clock.addingTimeInterval(-5))
        XCTAssertEqual(refusal.merged(with: olderCheck), refusal)
        XCTAssertEqual(olderCheck.merged(with: refusal), refusal)
        let failed = NtfyShAccess(state: .unknown, checked: clock.addingTimeInterval(10))
        XCTAssertEqual(refusal.merged(with: failed).state, .refused, "a failed check isn't evidence")
        XCTAssertEqual(refusal.merged(with: failed).failedAt, clock.addingTimeInterval(10))
        XCTAssertFalse(refusal.merged(with: failed).mayCheck(now: clock.addingTimeInterval(20)))
    }

    /// Red on 15669a0 (review-130b #4): saving, editing or removing a credential changed nothing
    /// until some later trigger, so a name could go out unchecked meanwhile.
    func testACredentialChangeReevaluatesTheList() {
        save("https://ntfy.sh", "a_q7x")
        let watcher = NtfyShBridge(store: store, defaults: defaults, session: stubSession(), appBaseUrl: "https://ntfy-me.com",
                                   now: { [unowned self] in self.clock }, stateDirectory: stateDirectory,
                                   isExtension: false, observesCredentialChanges: true)
        let done = expectation(description: "first")
        watcher.sync(reason: "first") { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertFalse(BridgeStubProtocol.sent.contains { $0.request.url?.path == "/a_q7x/auth" }, "no login: no check")
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        ServerCredentialChange.announce()
        XCTAssertTrue(until { BridgeStubProtocol.sent.contains { $0.request.url?.path == "/a_q7x/auth" } }, "re-evaluated: now checked")
        withExtendedLifetime(watcher) {}
    }

    // #1 and D: shared state

    /// Red on 15669a0 (review-130b #1): the shared lock waited without bound. Now a busy lock skips
    /// the operation after its timeout, never running it unlocked.
    func testABusySharedLockSkipsTheOperation() {
        let path = NSTemporaryDirectory() + "bridge-lock-\(UUID()).lock"
        let holder = SharedFileLock(path: path)
        let waiter = SharedFileLock(path: path)
        let held = expectation(description: "held")
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { holder.withLock { held.fulfill(); release.wait() } }
        wait(for: [held], timeout: 2)
        let started = Date()
        var ran = false
        XCTAssertNil(waiter.withLock(timeout: 0.2) { ran = true })
        XCTAssertFalse(ran)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        release.signal()
        XCTAssertNotNil(waiter.withLock(timeout: 2) { ran = true })
        XCTAssertTrue(ran)
    }

    /// Red on 15669a0 (review-130b D): a renewal answer was applied to whatever registration was
    /// current when it landed, so a 40400 for an older one asked a newer one for repair.
    func testARenewalAnswerForAnOlderRegistrationIsDropped() {
        let nse = extensionBridge()
        save("https://ntfy.sh", "a")
        sync()
        clock += 8 * 24 * 3600
        let file = bridge.recordFile
        BridgeStubProtocol.reply = { _ in
            file.update { stored -> (write: Bool, result: Void) in
                var next = stored ?? BridgeRecord()
                next.revision = (next.revision ?? 0) + 1
                stored = next
                return (true, ())
            }
            return .success((404, [:], #"{"code":40400,"error":"no such device"}"#))
        }
        renew(nse)
        XCTAssertNil(bridge.currentRecord.repairRequested, "the answer belonged to the registration it replaced")
        XCTAssertNil(bridge.currentRecord.lastRenewAttempt.flatMap { _ in bridge.currentRecord.renewMissed })
    }

    /// Red on 15669a0 (review-130b, generic 404): a 404 without S8's code deferred renewal until
    /// the app next registered, which a banner-only user may never do. Now it retries about daily.
    func testAGeneric404RenewalIsRetriedAboutOnceADay() {
        let nse = extensionBridge()
        save("https://ntfy.sh", "a")
        sync()
        clock += 8 * 24 * 3600
        BridgeStubProtocol.reply = { _ in .success((404, [:], #"{"error":"page not found"}"#)) }
        renew(nse)
        XCTAssertEqual(bridge.currentRecord.renewMissed, true)
        let count = BridgeStubProtocol.sent.count
        clock += 2 * 3600
        renew(nse)
        XCTAssertEqual(BridgeStubProtocol.sent.count, count, "not hourly")
        clock += NtfyShBridge.renewMissedRetryInterval
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"expires":1900000000}"#)) }
        renew(nse)
        XCTAssertEqual(BridgeStubProtocol.sent.count, count + 1, "retried after a day")
        XCTAssertNil(bridge.currentRecord.renewMissed)
    }

    // #7: status truth

    /// Red on 15669a0 (review-130b #7): an answer overtaken by a newer status read still landed,
    /// in the record and on screen. Since fix round 3 (review-130c C7) reads are coalesced, so a
    /// read is overtaken only when the screen cancels it (left, or the setting changed) and asks anew.
    func testAnOvertakenStatusAnswerIsDropped() {
        save("https://ntfy.sh", "a")
        sync()
        let bridge = self.bridge!
        var first: NtfyShBridge.Status?
        let second = expectation(description: "newest")
        var newest: NtfyShBridge.Status?
        var asked = 0
        BridgeStubProtocol.reply = { request in
            guard request.httpMethod == "GET" else { return .success((200, [:], "{}")) }
            asked += 1
            if asked == 1 {
                // The screen drops the read on the wire and starts a newer one.
                bridge.cancelStatus()
                bridge.fetchStatus { newest = $0; second.fulfill() }
                return .success((200, [:], #"{"watching":1,"connected":false}"#))
            }
            return .success((200, [:], #"{"watching":1,"connected":true}"#))
        }
        bridge.fetchStatus { first = $0 }
        wait(for: [second], timeout: 5)
        spin(0.3)
        XCTAssertEqual(newest, .connected(watching: 1))
        XCTAssertNil(first, "the overtaken answer never reaches the screen")
        XCTAssertEqual(bridge.currentRecord.statusConnected, true)
    }

    /// Red on 15669a0 (review-130b #7): an expired registration still read as watched, and a topic
    /// on the app's own server read as direct before its push binding was confirmed.
    func testWatchingRespectsExpiryAndDirectNeedsPush() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"expires":1800003600}"#)) }
        sync()
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .watched)
        clock += 3601
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "a", fcmBound: true), .held(.notRegistered))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy-me.com", topic: "x", fcmBound: false), .held(.pushNotReady))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy-me.com", topic: "x", fcmBound: true), .direct)
    }

    /// Red on 15669a0 (review-130b #7): a status read skipped for the cooldown showed
    /// "Couldn't check" for the rest of the visit. It says when it will ask again.
    func testAStatusReadInTheCooldownWaits() {
        save("https://ntfy.sh", "a")
        sync()
        NtfyMeHostCooldown.note(status: 429, retryAfter: "120", lock: bridge.lock, now: clock)
        var status: NtfyShBridge.Status?
        let read = expectation(description: "status")
        bridge.fetchStatus { status = $0; read.fulfill() }
        wait(for: [read], timeout: 5)
        XCTAssertEqual(status, .waiting(until: clock.addingTimeInterval(120)))
        XCTAssertEqual(NtfyShBridgeCopy.status(.waiting(until: .distantPast)), String(localized: "Waiting to retry"))
    }

    // #8: forwarding evidence

    /// Red on 15669a0 (review-130b #8): a connected status up to a day old, for any registration,
    /// made a miss strong. Now it must be within 10 minutes and for the current registration.
    func testStrongEvidenceNeedsARecentStatusForThisRegistration() {
        let base = "http://192.168.1.20:8099"
        save(base, "garage")
        sync()
        let hash = topicHash(baseUrl: base, topic: "garage")
        BridgeStubProtocol.reply = { request in
            request.httpMethod == "GET" ? .success((200, [:], #"{"watching":1,"connected":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let read = expectation(description: "status")
        bridge.fetchStatus { _ in read.fulfill() }
        wait(for: [read], timeout: 5)
        XCTAssertTrue(bridge.forwardingEvidence(hash: hash))
        clock += 11 * 60
        XCTAssertFalse(bridge.forwardingEvidence(hash: hash), "over 10 minutes old")
        clock -= 11 * 60
        bridge.recordFile.update { stored -> (write: Bool, result: Void) in
            var next = stored ?? BridgeRecord()
            next.revision = (next.revision ?? 0) + 1
            next.acceptedRevision = next.revision
            stored = next
            return (true, ())
        }
        XCTAssertFalse(bridge.forwardingEvidence(hash: hash), "read for an earlier registration")
    }

    // #9: cooldown scope

    /// Red on 15669a0 (review-130b #9): an unrelated success ended a pause the server asked for, and
    /// a later failure without Retry-After could shorten it.
    func testTheStrongestCooldownWins() {
        let lock = SharedFileLock(path: NSTemporaryDirectory() + "cd-\(UUID()).lock")
        NtfyMeHostCooldown.note(status: 429, retryAfter: "600", lock: lock, now: clock)
        NtfyMeHostCooldown.note(status: 200, retryAfter: nil, lock: lock, now: clock.addingTimeInterval(1))
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(2)), clock.addingTimeInterval(600))
        NtfyMeHostCooldown.note(status: 503, retryAfter: nil, lock: lock, now: clock.addingTimeInterval(3))
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(4)), clock.addingTimeInterval(600))
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(4), userInitiated: true),
                       clock.addingTimeInterval(600), "the server's pause holds even for the user")
        XCTAssertNil(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(601)))
    }

    /// Red on 15669a0 (review-130b #9): 42912 (this network's watch admission limit) paused every
    /// request to the server. It pauses only lists that add entries; removals still go out.
    func testAdmissionLimitHoldsAdditionsButNotRemovals() throws {
        save("https://ntfy.sh", "a")
        sync()
        let b = save("https://ntfy.sh", "b")
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "3600"], #"{"code":42912,"error":"admission limit"}"#)) }
        sync()
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .admissionLimited)
        XCTAssertNil(NtfyMeHostCooldown.blockedUntil(bridge.lock, now: clock), "not a pause for every request")
        let posts = watchPosts
        clock += 60
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0,"expires":1900000000}"#)) }
        sync()
        XCTAssertEqual(watchPosts, posts, "still adds b: waits")
        XCTAssertTrue(store.delete(subscription: b))
        XCTAssertTrue(store.delete(subscription: try XCTUnwrap(store.getSubscription(baseUrl: "https://ntfy.sh", topic: "a"))))
        sync()
        XCTAssertEqual(watchPosts, posts + 1, "a removal goes out")
        // Since fix round 3 a removal's 200 says nothing about admission (it is exempt, S9).
        XCTAssertNotNil(bridge.currentRecord.admissionBlockedUntil)
    }

    // #2: the ~poll wake budget

    /// Red on 15669a0 (review-130b #2): the wake's watchdog ran on main, so a busy main thread
    /// could push the completion past the system's limit. Maintenance needs enough budget left.
    func testTheWakeWatchdogFiresWhileMainIsBusy() {
        let lock = NSLock()
        var result: UIBackgroundFetchResult?
        let wake = BackgroundWakeCompletion(deadline: 0.2) { outcome in lock.lock(); result = outcome; lock.unlock() }
        Thread.sleep(forTimeInterval: 0.6)
        lock.lock(); let got = result; lock.unlock()
        XCTAssertEqual(got, .noData)
        XCTAssertFalse(wake.isPending)
        XCTAssertFalse(wake.admitsMaintenance)
        XCTAssertFalse(BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.maintenanceMinimum - 1) { _ in }.admitsMaintenance)
        XCTAssertTrue(BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.budget) { _ in }.admitsMaintenance)
    }

    /// Red on 6b139b8 (review-130c C4): the content polls, presentation and bridge maintenance each
    /// kept their own clock. They share the wake's context, which ends with the wake's deadline.
    func testTheWakeDeadlineEndsTheSharedContext() {
        let finish = BackgroundWakeCompletion(deadline: 0.2) { _ in }
        XCTAssertFalse(finish.wake.isCancelled)
        XCTAssertGreaterThan(finish.wake.remaining, 0)
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(finish.wake.isCancelled)
        XCTAssertEqual(finish.wake.remaining, 0)
    }
}

extension SelfHostedWakeCheckTests {
    /// Red on 15669a0 (review-130b #8): "Check again" was view state, so it never ended. It now
    /// clears on an answer, stays for the next message after an inconclusive check (review-130e
    /// E7), and lapses after a day.
    func testCheckAgainStaysAfterAnInconclusiveCheckAndLapses() {
        let hash = topicHash(baseUrl: "http://192.168.1.20:8099", topic: "garage")
        check.arm(hash: hash)
        XCTAssertTrue(check.isArmed(hash: hash))
        replies = [(500, "")]
        XCTAssertEqual(check.messageArrivedByPollVerdict(baseUrl: "http://192.168.1.20:8099", topic: "garage", at: clock), .unknown)
        XCTAssertTrue(check.isArmed(hash: hash), "an inconclusive check keeps the arm")
        check.arm(hash: hash)
        clock = clock.addingTimeInterval(SelfHostedWakeCheck.armLifetime + 1)
        XCTAssertFalse(check.isArmed(hash: hash), "lapsed")
    }

    /// Red on 15669a0 (review-130b #9): the cooldown and admission were checked when a check was
    /// planned, not when it ran after its wait.
    func testACheckRechecksTheCooldownWhenItRuns() {
        var sent = 0
        let defaults = UserDefaults(suiteName: "SelfHostedWakeCheckTests.dispatch.\(UUID())")!
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let dir = BridgeTestState.directory()
        let lock = SharedFileLock.at(dir, NtfyShBridge.lockName)
        let check = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { request, done in
            sent += 1
            done(Data(#"{"relayed":false}"#.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }, schedule: { delay, work in
            now = now.addingTimeInterval(delay)
            // The server asks for a pause while the check waits.
            NtfyMeHostCooldown.note(status: 429, retryAfter: "600", lock: lock, now: now)
            work()
        }, now: { now }, stateDirectory: dir)
        var verdict: SelfHostedWakeCheck.Verdict?? = .none
        let hash = topicHash(baseUrl: "http://192.168.1.20:8099", topic: "garage")
        check.arm(hash: hash)
        check.messageArrivedByPoll(baseUrl: "http://192.168.1.20:8099", topic: "garage", messageTime: now.addingTimeInterval(-2)) { verdict = .some($0) }
        XCTAssertEqual(sent, 0)
        XCTAssertEqual(verdict, .some(nil))
        var admittedVerdict: SelfHostedWakeCheck.Verdict?? = .none
        let other = SelfHostedWakeCheck(defaults: UserDefaults(suiteName: "SelfHostedWakeCheckTests.admit.\(UUID())")!, relayBaseUrl: "https://ntfy-me.com",
                                        read: { _, _ in sent += 1 }, schedule: { _, work in work() }, now: { now },
                                        stateDirectory: BridgeTestState.directory())
        other.arm(hash: hash)
        var watched = true
        other.messageArrivedByPoll(baseUrl: "http://192.168.1.20:8099", topic: "garage", messageTime: now.addingTimeInterval(-2),
                                   watch: { defer { watched = false }; return watched ? .distantPast : nil }) { admittedVerdict = .some($0) }
        XCTAssertEqual(sent, 0, "no longer admitted when it runs: not asked")
        XCTAssertEqual(admittedVerdict, .some(nil))
    }
}

extension SelfHostedWakeCheck {
    /// Test helper: one poll arrival with the schedule the test installed; the verdict, if any.
    func messageArrivedByPollVerdict(baseUrl: String, topic: String, at time: Date) -> Verdict? {
        var verdict: Verdict?? = .none
        messageArrivedByPoll(baseUrl: baseUrl, topic: topic, messageTime: time.addingTimeInterval(-2)) { verdict = .some($0) }
        return verdict ?? nil
    }
}

extension PresentationClaimTests {
    /// Red on 15669a0 (review-130b D): claims were keyed by the row's normalized URL, so two
    /// spellings of ntfy.sh could each alert the same message.
    func testAliasRowsShareOneClaim() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let message = Message(id: "m4_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "open")
        XCTAssertEqual(Store.claimTopicUrl(baseUrl: "http://ntfy.sh", topic: "door"), Store.claimTopicUrl(baseUrl: "https://ntfy.sh/", topic: "door"))
        store.recordPresentation(message: message, baseUrl: "http://ntfy.sh")
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://ntfy.sh"))
        XCTAssertTrue(store.wasAlerted(message: message, baseUrl: "https://ntfy.sh"))
    }

    /// Red on 15669a0 (review-130b #5): at expiry the extension sounded its fallback without
    /// claiming the message, so the app's next poll alerted it again; and it ignored an app
    /// holding the alert lock for it. Now: claim, or stay passive.
    /// Fix after the 41a2a18 full run: expiry treated a held alert lock as "someone else alerted",
    /// and the lock was usually the extension's own claim in flight, so a loaded device gave an
    /// unseen message a silent banner. Only a fresh claim on disk is evidence; the rest alerts.
    func testTheExtensionsExpiryClaimsOrStaysPassive() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        let message = Message(id: "m5_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "open")
        XCTAssertEqual(store.claimAtExpiry(message: message, baseUrl: "https://home.example"), .alert)
        XCTAssertTrue(store.wasAlerted(message: message, baseUrl: "https://home.example"), "a later app poll stays quiet")
        XCTAssertEqual(store.claimAtExpiry(message: message, baseUrl: "https://home.example"), .alreadyAlerted)
        // The alert lock is held (by whoever) with no claim written for this message: uncertain, alerts.
        let other = Message(id: "m6_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        let holding = expectation(description: "alert lock held")
        let release = DispatchSemaphore(value: 0)
        _ = store.deliverAlert(message: Message(id: "m7_q7x", time: 1_800_000_000, event: "message", topic: "door"),
                               baseUrl: "https://home.example", delivery: { done in
            holding.fulfill()
            DispatchQueue.global().async { release.wait(); done(true) }
        })
        wait(for: [holding], timeout: 5)
        XCTAssertEqual(store.claimAtExpiry(message: other, baseUrl: "https://home.example"), .alert)
        // A claim the app wrote for this message is confirmed evidence: passive.
        let alerted = Message(id: "m8_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "y")
        store.recordPresentation(message: alerted, baseUrl: "https://home.example")
        XCTAssertEqual(store.claimAtExpiry(message: alerted, baseUrl: "https://home.example"), .alreadyAlerted)
        release.signal()
    }
}

final class NotificationBestAttemptTests: XCTestCase {
    /// Red on 15669a0 (review-130b #5): the best attempt was the live object a running step kept
    /// changing, so what an expiry handed iOS could change after the handoff.
    func testTheBestAttemptIsASnapshot() {
        let content = UNMutableNotificationContent()
        content.body = "ready"
        let attempt = NotificationBestAttempt(content)
        content.body = "changed later"
        XCTAssertEqual(attempt.content.body, "ready")
        let read = attempt.content
        read.body = "changed by a reader"
        XCTAssertEqual(attempt.content.body, "ready")
    }
}

final class NotificationServiceExpiryTests: XCTestCase {
    private func request(_ id: String, baseUrl: String, topic: String, sound: Bool = true) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = topic
        content.body = "alive"
        if sound { content.sound = .default }
        content.userInfo = Message(id: id, time: 1_800_000_000, event: "message", topic: topic, message: "alive").toUserInfo()
        content.userInfo["base_url"] = baseUrl
        return UNNotificationRequest(identifier: id, content: content, trigger: nil)
    }

    /// Red on 15669a0 (review-130b #5): the deadline and its watchdog started after the store
    /// opened, so a slow open pushed the handoff past the system's limit. No wall clock: the store
    /// open blocks until the handoff has happened, which only an entry-time watchdog can do.
    func testTheDeadlineStartsBeforeTheStoreOpens() {
        let store = Store(inMemory: true)
        _ = store.saveSubscription(baseUrl: "https://slow-open.example", topic: "door")
        let service = NotificationService()
        service.processingBudget = 0.05
        let handed = DispatchSemaphore(value: 0)
        var openedAfterHandoff = false
        service.makeStore = { openedAfterHandoff = handed.wait(timeout: .now() + 30) == .success; return store }
        let lock = NSLock()
        var outputs: [UNNotificationContent] = []
        let done = expectation(description: "didReceive returned")
        DispatchQueue.global().async {
            service.didReceive(self.request("slow_q7x", baseUrl: "https://slow-open.example", topic: "door", sound: false)) { output in
                lock.lock(); outputs.append(output); lock.unlock()
                handed.signal()
            }
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        XCTAssertTrue(openedAfterHandoff, "the handoff came while the store was still opening")
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        lock.lock(); let delivered = outputs; lock.unlock()
        XCTAssertEqual(delivered.count, 1)
        // Fix after the 41a2a18 full run: the entry fallback alerts even when the payload has no sound.
        XCTAssertNotNil(delivered.first?.sound)
        XCTAssertNotEqual(delivered.first?.interruptionLevel, .passive)
        withExtendedLifetime(service) {}
    }

    /// Red on 0e9f502 (CI on #130, 2026-12-07): the deadline timer was started before the alerting
    /// fallback was installed, so a deadline that came first handed iOS the empty placeholder, a
    /// silent notification with no text. A zero budget makes the timer race the install every time.
    func testADeadlineBeforeTheFallbackIsInstalledStillDeliversTheMessage() {
        for attempt in 0..<10 {
            let store = Store(inMemory: true)
            _ = store.saveSubscription(baseUrl: "https://zero-budget.example", topic: "door")
            let service = NotificationService()
            service.processingBudget = 0
            let handed = DispatchSemaphore(value: 0)
            service.makeStore = { _ = handed.wait(timeout: .now() + 30); return store }
            let lock = NSLock()
            var outputs: [UNNotificationContent] = []
            let done = expectation(description: "didReceive returned")
            DispatchQueue.global().async {
                service.didReceive(self.request("zero_\(attempt)", baseUrl: "https://zero-budget.example", topic: "door", sound: false)) { output in
                    lock.lock(); outputs.append(output); lock.unlock()
                    handed.signal()
                }
                done.fulfill()
            }
            wait(for: [done], timeout: 60)
            lock.lock(); let delivered = outputs; lock.unlock()
            XCTAssertEqual(delivered.count, 1, "attempt \(attempt)")
            XCTAssertEqual(delivered.first?.body, "alive", "attempt \(attempt): the placeholder was delivered")
            XCTAssertNotNil(delivered.first?.sound, "attempt \(attempt)")
            withExtendedLifetime(service) {}
        }
    }

    /// Fix after the 41a2a18 full run: an expiry while the alert lock is held (the extension's own
    /// claim, or the app alerting something) and no claim on disk alerts; it is not evidence.
    func testExpiryWhileTheAlertLockIsHeldStillAlerts() {
        let store = Store(inMemory: true)
        let baseUrl = "https://expiry-claim.example"
        _ = store.saveSubscription(baseUrl: baseUrl, topic: "door")
        let holding = expectation(description: "alert lock held")
        let release = DispatchSemaphore(value: 0)
        let other = Message(id: "held_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        _ = store.deliverAlert(message: other, baseUrl: baseUrl, delivery: { done in
            holding.fulfill()
            DispatchQueue.global().async { release.wait(); done(true) }
        })
        wait(for: [holding], timeout: 5)
        let service = NotificationService(); service.makeStore = { store }
        var outputs: [UNNotificationContent] = []
        service.didReceive(request("claim_q7x", baseUrl: baseUrl, topic: "door")) { outputs.append($0) }
        service.serviceExtensionTimeWillExpire()
        XCTAssertEqual(outputs.count, 1, "expiry hands off synchronously")
        XCTAssertNotNil(outputs.first?.sound)
        XCTAssertNotEqual(outputs.first?.interruptionLevel, .passive)
        release.signal()
        withExtendedLifetime(service) {}
    }

    /// Only a claim on disk for this message (the app alerted it) makes the expiry passive.
    func testExpiryAfterTheAppAlertedTheMessageIsPassive() {
        let store = Store(inMemory: true)
        let baseUrl = "https://expiry-claim.example"
        _ = store.saveSubscription(baseUrl: baseUrl, topic: "door")
        store.recordPresentation(message: Message(id: "seen_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "alive"), baseUrl: baseUrl)
        let service = NotificationService(); service.makeStore = { store }
        var outputs: [UNNotificationContent] = []
        service.didReceive(request("seen_q7x", baseUrl: baseUrl, topic: "door")) { outputs.append($0) }
        service.serviceExtensionTimeWillExpire()
        XCTAssertEqual(outputs.count, 1)
        XCTAssertNil(outputs.first?.sound)
        XCTAssertEqual(outputs.first?.interruptionLevel, .passive)
        withExtendedLifetime(service) {}
    }
}

extension NtfyShBridgeTests {
    /// Red on e46c1d6 (security review of fix round 2): a refusal that arrived while the shared
    /// lock was busy was dropped (the status path read it inside the skipped record write, and
    /// `saveAccess` skipped silently), so the earlier 200 stayed and the protected name went out in
    /// the next list. Now the refusal is kept in force in the process and saved with the next write.
    func testALockTimeoutWhileSavingARefusalKeepsTheNameOutOfTheNextPost() throws {
        let path = NSTemporaryDirectory() + "bridge-refusal-\(UUID()).lock"
        bridge = NtfyShBridge(store: store, defaults: defaults, session: BridgeStubProtocol.session(),
                              appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock },
                              lock: SharedFileLock(path: path), stateDirectory: stateDirectory)
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        save("https://ntfy.sh", "a_q7x")
        save("https://ntfy.sh", "b_q7x")
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":2,"expires":1900000000}"#))
        }
        sync()
        XCTAssertEqual(Set(try lastBody()["ntfy_sh_topics"] as? [String] ?? []), ["a_q7x", "b_q7x"])

        // Another process takes the lock while the status read is on the wire and holds it past the
        // answer (since fix round 3 a read that can't register itself first isn't sent at all).
        let holder = SharedFileLock(path: path)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        BridgeStubProtocol.reply = { _ in
            DispatchQueue.global().async { holder.withLock { held.signal(); release.wait() } }
            held.wait()
            return .success((200, [:], #"{"watching":1,"connected":true,"unwatchable":["a_q7x"]}"#))
        }
        let status = expectation(description: "status")
        bridge.fetchStatus { _ in status.fulfill() }
        wait(for: [status], timeout: 10)
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .refused, "in force although it couldn't be saved")
        release.signal()

        // The next registration leaves the name out, and asks ntfy.sh nothing (the refusal is fresh).
        let before = BridgeStubProtocol.sent.count
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        sync()
        let newer = BridgeStubProtocol.sent.dropFirst(before)
        XCTAssertFalse(newer.contains { $0.request.url?.path.hasSuffix("/auth") == true })
        let post = try XCTUnwrap(newer.last { $0.request.url?.path.hasSuffix("/v1/ntfai/watch") == true })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: post.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body["ntfy_sh_topics"] as? [String], ["b_q7x"])

        // And it was written with that save, so a fresh process sees it too.
        let fresh = NtfyShBridge(store: store, defaults: defaults, network: false, now: { [unowned self] in self.clock },
                                 lock: SharedFileLock(path: path), stateDirectory: stateDirectory)
        XCTAssertEqual(fresh.access["a_q7x"]?.state, .refused)
    }
}

// MARK: - 1.30 fix round 3 (review-130c)

extension NtfyShBridgeTests {
    private func credentialed(_ topics: String...) {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "u", password: "p")
        for topic in topics { save("https://ntfy.sh", topic) }
    }

    /// Anonymous checks answer `answer(topic)`; everything else accepts.
    private func authReplies(_ answer: @escaping (String) -> Int) {
        BridgeStubProtocol.reply = { request in
            if request.url?.path.hasSuffix("/auth") == true {
                let status = answer(request.url?.pathComponents.dropLast().last ?? "")
                return .success((status, [:], status == 200 ? #"{"success":true}"# : ""))
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
    }

    private func probes(after index: Int = 0) -> [String] {
        BridgeStubProtocol.sent.dropFirst(index).compactMap { sent in
            sent.request.url?.path.hasSuffix("/auth") == true ? sent.request.url?.pathComponents.dropLast().last : nil
        }
    }

    private func status() -> NtfyShBridge.Status? {
        var result: NtfyShBridge.Status?
        let done = expectation(description: "status")
        bridge.fetchStatus { result = $0; done.fulfill() }
        wait(for: [done], timeout: 10)
        return result
    }

    // C1: privacy evidence survives restarts

    /// Red on 6b139b8 (review-130c C1): a refusal that couldn't be saved lived only in the dying
    /// process, so after a restart the earlier anonymous 200 sent the protected name again. The
    /// read's barrier is on disk before it is sent: a fresh process re-checks and holds the name.
    func testARefusalLostWithItsProcessStillKeepsTheNameOutAfterARestart() throws {
        credentialed("a_q7x", "b_q7x")
        authReplies { _ in 200 }
        sync()
        XCTAssertEqual(Set(try lastBody()["ntfy_sh_topics"] as? [String] ?? []), ["a_q7x", "b_q7x"])
        clock += 1
        let holder = SharedFileLock(path: bridge.lock.path)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        BridgeStubProtocol.reply = { _ in
            DispatchQueue.global().async { holder.withLock { held.signal(); release.wait() } }
            held.wait()
            return .success((200, [:], #"{"watching":2,"connected":true,"unwatchable":["a_q7x"]}"#))
        }
        _ = status()
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .refused, "in force in this process")
        // The process is killed before the lock frees: what it learned is gone, its barrier isn't.
        bridge = makeBridge()
        release.signal()
        XCTAssertNotEqual(bridge.access["a_q7x"]?.state, .refused)
        clock += 1
        authReplies { $0 == "a_q7x" ? 403 : 200 }
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(Set(probes(after: before)), ["a_q7x", "b_q7x"], "the barrier makes every earlier 200 unconfirmed")
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["b_q7x"])
    }

    /// Red on 6b139b8 (review-130c C1, C7): a newer status read that then timed out discarded the
    /// refusal the older one reported, because the older read was superseded.
    func testASupersededStatusReadStillAppliesItsRefusals() throws {
        credentialed("a_q7x", "b_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 1
        var asked = 0
        let bridge = self.bridge!
        BridgeStubProtocol.reply = { request in
            guard request.httpMethod == "GET" else { return .success((200, [:], #"{"watching":1,"expires":1900000000}"#)) }
            asked += 1
            if asked == 1 {
                bridge.cancelStatus()
                bridge.fetchStatus { _ in }
                return .success((200, [:], #"{"watching":2,"connected":true,"unwatchable":["a_q7x"]}"#))
            }
            return .failure(URLError(.timedOut))
        }
        bridge.fetchStatus { _ in XCTFail("superseded: never shown") }
        waitUntil { asked >= 2 }
        spin(0.3)
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .refused)
        clock += 3601
        authReplies { _ in 200 }
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["b_q7x"])
    }

    /// Red on 6b139b8 (review-130c C1): the set was computed before the access checks ran, so a
    /// refusal another process committed meanwhile still went out in the body. Eligibility is now
    /// decided in the same lock hold that builds and starts the request.
    func testARefusalCommittedWhileTheChecksRunLeavesTheBody() throws {
        credentialed("a_q7x")
        authReplies { _ in 200 }
        sync()
        save("https://ntfy.sh", "b_q7x")
        let other = NtfyShBridge(store: store, defaults: defaults, network: false, now: { [unowned self] in self.clock },
                                 stateDirectory: stateDirectory)
        BridgeStubProtocol.reply = { [unowned self] request in
            if request.url?.path.hasSuffix("/auth") == true {
                // Another process learns, while this one checks b, that a is refused.
                XCTAssertTrue(other.recordRefusals(["a_q7x"], asked: self.clock))
                return .success((200, [:], #"{"success":true}"#))
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(probes(after: before), ["b_q7x"])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["b_q7x"])
    }

    /// Red on 6b139b8 (review-130c C1): when the recheck mark couldn't be written, the cycle still
    /// sent its list. Now it sends nothing.
    func testNoListGoesOutWhenTheRecheckMarkCantBeWritten() throws {
        credentialed("a_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 25 * 3600 // due for a recheck
        try Data("{not json".utf8).write(to: stateDirectory.appendingPathComponent(NtfyShAccessLedger.fileName))
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, before, "an unreadable ledger sends nothing and asks nothing")
    }

    /// Load (review-130c): at most five anonymous checks per sync, the oldest evidence first.
    func testAtMostFiveAccessChecksPerSync() throws {
        credentialed("t1_q7x", "t2_q7x", "t3_q7x", "t4_q7x", "t5_q7x", "t6_q7x", "t7_q7x")
        authReplies { _ in 200 }
        sync()
        XCTAssertEqual(probes().count, NtfyShBridge.maxProbesPerSync)
        XCTAssertEqual((try lastBody()["ntfy_sh_topics"] as? [String])?.count, 5, "only checked names go out")
        let before = BridgeStubProtocol.sent.count
        clock += 3601
        sync()
        XCTAssertEqual(probes(after: before).count, 2, "the rest next time")
        XCTAssertEqual((try lastBody()["ntfy_sh_topics"] as? [String])?.count, 7)
    }

    // C2: durable removal and opt-out

    /// Red on 6b139b8 (review-130c C2): under the admission limit (42912) a list that removes b
    /// but adds c waited, so b stayed watched. The shrink-only part (what is still wanted of what
    /// the server holds) goes out; c waits.
    func testUnderTheAdmissionLimitTheShrinkOnlyPartGoesOut() throws {
        save("https://ntfy.sh", "a")
        let b = save("https://ntfy.sh", "b")
        sync()
        save("https://ntfy.sh", "c")
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "3600"], #"{"code":42912,"error":"admission limit"}"#)) }
        sync()
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .admissionLimited)
        XCTAssertTrue(store.delete(subscription: b))
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        clock += 60
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before + 1)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a"])
        XCTAssertEqual(bridge.report(wakes: nil).removing, 0, "b acknowledged")
    }

    /// Red on 6b139b8 (review-130c C2): a removal or opt-out the server hadn't acknowledged was
    /// invisible, and with no rows left the status screen showed nothing at all.
    func testStatusCountsRemovalsUntilTheServerAcknowledges() throws {
        save("https://ntfy.sh", "a")
        let b = save("https://ntfy.sh", "b")
        sync()
        XCTAssertTrue(store.delete(subscription: b))
        BridgeStubProtocol.reply = { _ in .success((500, [:], "")) }
        sync()
        var report = bridge.report(wakes: nil)
        XCTAssertEqual(report.removing, 1)
        XCTAssertFalse(report.optOutPending)
        // Turned off, with no rows left, and the server still unreachable.
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        XCTAssertTrue(store.delete(subscription: try XCTUnwrap(store.getSubscription(baseUrl: "https://ntfy.sh", topic: "a"))))
        clock += 3601
        sync()
        report = bridge.report(wakes: nil)
        XCTAssertTrue(report.optOutPending)
        XCTAssertTrue(report.groups.isEmpty)
        XCTAssertEqual(report.removing, 2)
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0}"#)) }
        clock += 3601
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
        report = bridge.report(wakes: nil)
        XCTAssertFalse(report.optOutPending)
        XCTAssertEqual(report.removing, 0)
    }

    // C3: renewal from committed state

    /// Red on 6b139b8 (review-130c C3): an unreadable record was read as empty, so the next sync
    /// registered from scratch and the extension renewed with nothing to go on.
    func testAnUnreadableRecordSendsNothingAndRenewsNothing() throws {
        save("https://ntfy.sh", "a")
        sync()
        try Data("{not json".utf8).write(to: bridge.recordFile.url)
        let before = BridgeStubProtocol.sent.count
        clock += 8 * 24 * 3600
        renew(extensionBridge())
        save("https://ntfy.sh", "b")
        sync()
        XCTAssertEqual(BridgeStubProtocol.sent.count, before)
        XCTAssertEqual(try Data(contentsOf: bridge.recordFile.url), Data("{not json".utf8), "never overwritten as if empty")
    }

    /// Red on 6b139b8 (review-130c C3): renewal ran while a replacement list was on the wire, so it
    /// could renew, or report missing, the list being replaced.
    func testRenewalWaitsWhileAReplacementIsUnresolved() {
        save("https://ntfy.sh", "a")
        sync()
        clock += 8 * 24 * 3600
        var record = bridge.currentRecord
        XCTAssertTrue(bridge.extensionShouldRenew(record))
        record.attempting = record.revision
        record.lastAttempt = clock
        XCTAssertFalse(bridge.extensionShouldRenew(record))
        clock += NtfyShBridge.attemptLifetime + 1
        XCTAssertTrue(bridge.extensionShouldRenew(record), "a process that died mid-attempt doesn't block renewal")
        record.optedOut = true
        XCTAssertFalse(bridge.extensionShouldRenew(record), "the committed opt-out, not the defaults, decides")
    }

    // C4: one wake context

    /// Red on 6b139b8 (review-130c C4): a foreground request queued behind a background wake
    /// inherited its deadline, so it died with the wake.
    func testAForegroundRequestQueuedBehindAWakeIsntBoundByIt() {
        save("https://ntfy.sh", "a")
        let wake = WakeContext(deadline: 25)
        let bridge = self.bridge!
        var posts = 0
        let foreground = expectation(description: "foreground")
        BridgeStubProtocol.reply = { request in
            guard request.httpMethod == "POST" else { return .success((200, [:], "{}")) }
            posts += 1
            if posts == 1 {
                bridge.sync(reason: "setting", userInitiated: true) { foreground.fulfill() }
                wake.cancel()
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        bridge.sync(reason: "background wake", wake: wake)
        save("https://ntfy.sh", "b") // so the queued request has something to send
        wait(for: [foreground], timeout: 10)
        XCTAssertEqual(posts, 2, "the queued foreground request went out after the wake ended")
        XCTAssertEqual(Set(try XCTUnwrap(lastBody()["ntfy_sh_topics"] as? [String])), ["a", "b"])
    }

    /// The wake installs a request's cancellation before it checks the time left, and ends every
    /// request it started.
    func testAWakeStartsNothingOnceEndedAndCancelsWhatItStarted() {
        var uptime: TimeInterval = 100
        let wake = WakeContext(deadline: 10, uptime: { uptime })
        let task = RecordingTask()
        XCTAssertTrue(wake.start(task, minimum: 1))
        XCTAssertEqual(task.calls, ["resume"])
        wake.cancel()
        XCTAssertEqual(task.calls, ["resume", "cancel"], "cancelled with the wake")
        let late = RecordingTask()
        XCTAssertFalse(wake.start(late, minimum: 1))
        XCTAssertEqual(late.calls, ["cancel"], "cancelled, never resumed")
        let other = WakeContext(deadline: 10, uptime: { uptime })
        uptime += 9.5
        let short = RecordingTask()
        XCTAssertFalse(other.start(short, minimum: 1), "too little time left")
        XCTAssertEqual(short.calls, [], "never resumed")
        var ended = 0
        other.onCancel { ended += 1 }
        other.cancel(); other.cancel()
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(other.remaining, 0)
    }

    // C7: status reads

    /// Red on 6b139b8 (review-130c C7): two status calls made two reads, and a read went out with
    /// the setting off.
    func testStatusReadsAreCoalescedAndNeverAskedWhileOff() {
        save("https://ntfy.sh", "a")
        sync()
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"connected":true}"#)) }
        let before = BridgeStubProtocol.sent.count
        var answers: [NtfyShBridge.Status] = []
        let both = expectation(description: "both")
        both.expectedFulfillmentCount = 2
        bridge.fetchStatus { answers.append($0); both.fulfill() }
        bridge.fetchStatus { answers.append($0); both.fulfill() }
        wait(for: [both], timeout: 5)
        XCTAssertEqual(answers, [.connected(watching: 1), .connected(watching: 1)])
        XCTAssertEqual(BridgeStubProtocol.sent.count, before + 1)
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        XCTAssertEqual(status(), .off)
        XCTAssertEqual(BridgeStubProtocol.sent.count, before + 1)
    }

    /// Red on 6b139b8 (review-130c C7): a real 429 on the status read showed "Couldn't check"
    /// instead of waiting until the deadline the server returned.
    func testARateLimitedStatusReadWaitsForTheServersDeadline() {
        save("https://ntfy.sh", "a")
        sync()
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "300"], "{}")) }
        XCTAssertEqual(status(), .waiting(until: clock.addingTimeInterval(300)))
        XCTAssertNotEqual(NtfyShBridgeCopy.status(.waiting(until: clock.addingTimeInterval(300))), NtfyShBridgeCopy.status(.unavailable))
    }

    // C10: separate deadlines

    /// Red on 6b139b8 (review-130c C10): one deadline held both the server's Retry-After and the
    /// client's backoff, so the user's own action could skip the server's pause, or a success end it.
    func testTheServersPauseAndTheClientsBackoffAreSeparate() {
        let lock = bridge.lock
        NtfyMeHostCooldown.note(status: 500, retryAfter: nil, lock: lock, now: clock)
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock), clock.addingTimeInterval(30))
        XCTAssertNil(NtfyMeHostCooldown.blockedUntil(lock, now: clock, userInitiated: true), "the user skips the client's backoff")
        NtfyMeHostCooldown.note(status: 429, retryAfter: "600", lock: lock, now: clock)
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock, userInitiated: true), clock.addingTimeInterval(600))
        NtfyMeHostCooldown.note(status: 200, retryAfter: nil, lock: lock, now: clock)
        let stored = NtfyMeHostCooldown.read(lock)
        XCTAssertNil(stored.clientNotBefore, "a success ends the backoff")
        XCTAssertEqual(stored.serverNotBefore, clock.addingTimeInterval(600), "but not the server's pause")
    }
}

extension SelfHostedWakeCheckTests {
    /// Load (review-130c): an armed relay lookup at most once a minute across all topics.
    func testArmedRelayLookupsAreAtMostOnceAMinute() {
        XCTAssertEqual(SelfHostedWakeCheck.globalInterval, 60)
    }
}

// MARK: C5, C6: alert ownership and the policy snapshot

extension PresentationClaimTests {
    private func pair() -> (Store, Message) {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        return (store, Message(id: "c5_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "open"))
    }

    /// Red on 6b139b8 (review-130c C5): the app checked for duplicates, then presented; the
    /// extension, held between those steps, alerted too. Now the app reserves first: the
    /// extension's normal path is passive; its expiry still alerts (fail open).
    func testTheAppsReservationKeepsTheExtensionPassiveUntilExpiry() {
        let (store, message) = pair()
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "app", by: .app), .reserved)
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "nse", by: .nse), .reservedElsewhere)
        XCTAssertEqual(store.claimAtExpiry(message: message, baseUrl: "https://home.example", token: "nse"), .alert,
                       "the app hasn't delivered: a rare duplicate beats a lost alert")
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://home.example"))
    }

    /// Red on 6b139b8 (review-130c C5): the extension, held after its reservation, then expiring,
    /// stayed quiet while the app presented nothing. Its own reservation alerts; the app is passive.
    func testTheExtensionsOwnReservationAlertsAtExpiryAndTheAppStaysPassive() {
        let (store, message) = pair()
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "nse", by: .nse), .reserved)
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "app", by: .app), .reservedElsewhere)
        XCTAssertEqual(store.claimAtExpiry(message: message, baseUrl: "https://home.example", token: "nse"), .alert)
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "app2", by: .app), .passive)
        // Delivered by the app first: the extension's expiry is passive.
        let other = Message(id: "c5b_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        store.recordPresentation(message: other, baseUrl: "https://home.example", by: .app, token: "app")
        XCTAssertEqual(store.claimAtExpiry(message: other, baseUrl: "https://home.example", token: "nse"), .alreadyAlerted)
    }

    /// The documented C5 tradeoff: the extension killed after marking but before its handoff
    /// leaves iOS to show the original payload, and a later app poll stays quiet.
    func testAnExtensionKilledAfterMarkingLeavesTheLaterPollQuiet() {
        let (store, message) = pair()
        store.recordPresentation(message: message, baseUrl: "https://home.example", by: .nse, token: "nse")
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "poll", by: .app), .passive)
        _ = store.ingest(pushedMessage: message, baseUrl: "https://home.example", topic: "door")
        XCTAssertTrue(store.alertCandidates(from: [message], baseUrl: "https://home.example").isEmpty)
    }

    /// A reservation older than 30 s is from a delivery that died: another may take it over.
    func testAStaleReservationCanBeTakenOver() throws {
        let (store, message) = pair()
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "dead", by: .nse), .reserved)
        let url = store.legacyClaimFile.url.deletingLastPathComponent().appendingPathComponent(Store.alertClaimsFile)
        var claims = try JSONDecoder().decode([String: Store.AlertClaim].self, from: Data(contentsOf: url))
        for key in claims.keys { claims[key]?.at = Date().addingTimeInterval(-(Store.reservationLifetime + 1)) }
        try JSONEncoder().encode(claims).write(to: url)
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://home.example", token: "app", by: .app), .reserved)
    }

    /// Red on 6b139b8 (review-130c C6): beta claims kept the row's spelling of ntfy.sh, so a claim
    /// under http://ntfy.sh missed the canonical key and the message alerted again.
    func testLegacyClaimKeysAreCanonicalizedKeepingTheNewestStamp() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        _ = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "door")
        let older = Date().addingTimeInterval(-600), newer = Date().addingTimeInterval(-60)
        try JSONEncoder().encode(["http://ntfy.sh/door#c6_q7x": older, "https://www.ntfy.sh/door#c6_q7x": newer])
            .write(to: store.legacyClaimFile.url)
        let message = Message(id: "c6_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://ntfy.sh"))
        XCTAssertEqual(store.reserveAlert(message: message, baseUrl: "https://ntfy.sh", token: "app", by: .app), .passive)
        XCTAssertEqual(Store.canonicalClaimKey("http://www.ntfy.sh/door#m1"), "https://ntfy.sh/door#m1")
    }

    /// Red on 6b139b8 (review-130c C6): removing one alias of a topic cleared the claims the other
    /// alias still relies on.
    func testClaimsStayWhileAnotherAliasOfTheTopicRemains() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let http = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "door")
        _ = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "door")
        let message = Message(id: "c6b_q7x", time: 1_800_000_000, event: "message", topic: "door", message: "x")
        store.recordPresentation(message: message, baseUrl: "https://ntfy.sh")
        XCTAssertTrue(store.delete(subscription: http))
        XCTAssertTrue(store.hasClaimBeforeRow(message: message, baseUrl: "https://ntfy.sh"), "the other alias remains")
        XCTAssertTrue(store.delete(subscription: try XCTUnwrap(store.getSubscription(baseUrl: "https://ntfy.sh", topic: "door"))))
        XCTAssertFalse(store.hasClaimBeforeRow(message: message, baseUrl: "https://ntfy.sh"))
    }

    /// Red on 6b139b8 (review-130c C6): the extension's entry fallback ignored a topic's mute and
    /// its quiet-hours exception for a hash-only wake-up (it can't open the store to map the hash).
    func testThePolicySnapshotResolvesAHashToTheTopicsMuteAndException() {
        let hash = topicHash(baseUrl: "https://home.example", topic: "door")
        var snapshot = NotificationPolicySnapshot(topics: [
            .init(baseUrl: "https://home.example", topic: "door", hash: hash, mutedUntil: nil),
            .init(baseUrl: "https://home.example", topic: "quiet", hash: topicHash(baseUrl: "https://home.example", topic: "quiet"),
                  mutedUntil: Date().addingTimeInterval(3600)),
        ])
        var hours = QuietHours()
        hours.enabled = true
        hours.start = 0; hours.end = 0 // the whole day
        let push: [AnyHashable: Any] = ["topic": hash, "base_url": "https://ntfy-me.com"]
        XCTAssertTrue(snapshot.isQuiet(userInfo: push, quietHours: hours))
        hours.exceptions = [topicUrl(baseUrl: "https://home.example", topic: "door")]
        XCTAssertFalse(snapshot.isQuiet(userInfo: push, quietHours: hours), "the exception holds for a hash wake-up")
        let muted: [AnyHashable: Any] = ["topic": topicHash(baseUrl: "https://home.example", topic: "quiet")]
        XCTAssertTrue(snapshot.isQuiet(userInfo: muted, quietHours: QuietHours()), "muted, quiet hours off")
        snapshot.topics = []
        XCTAssertFalse(snapshot.isQuiet(userInfo: push, quietHours: QuietHours()), "unknown and no quiet hours: alerts")
    }
}

// MARK: Device check of build 62: A4 diagnosis from one app open, and the status note

extension SelfHostedWakeCheckTests {
    private func admittedBridge(watchStart: Date?, expires: Date? = nil) -> NtfyShBridge {
        let bridge = NtfyShBridge(store: Store(inMemory: true, credentialStore: InMemoryCredentialStore()), defaults: defaults,
                                  network: false, appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock },
                                  stateDirectory: BridgeTestState.directory())
        var record = BridgeRecord()
        record.acceptedSignature = "t:|h:" + garageHash
        record.lastOutcome = .ok
        record.lastSuccess = watchStart
        record.watchStarts = watchStart.map { ["h:" + garageHash: $0] }
        record.expires = expires
        bridge.recordFile.update { stored -> (write: Bool, result: Void) in stored = record; return (true, ()) }
        return bridge
    }

    private func open(_ messages: [Message], bridge: NtfyShBridge, subscribed: @escaping () -> Bool = { true }) {
        SubscriptionManager.checkWakeUps(baseUrl: base, topic: "garage", messages: messages, check: check, bridge: bridge,
                                         appBaseUrl: "https://ntfy-me.com", subscribed: { _, _ in subscribed() })
    }

    private func messages(agedSeconds ages: [Int64], prefix: String = "bg") -> [Message] {
        let now = Int64(clock.timeIntervalSince1970)
        return ages.map { Message(id: "\(prefix)\($0)", time: now - $0, event: "message", topic: "garage") }
    }

    func testFirstPollForWatchKeepsServerWake() {
        let start = clock
        let bridge = admittedBridge(watchStart: start)
        clock += 60
        let wake = clock
        check.recordWake(hash: garageHash, userInfo: ["event": "poll_request", "topic": garageHash])
        XCTAssertEqual(check.entry(hash: garageHash)?.lastServerWake, wake)

        open([], bridge: bridge)
        XCTAssertEqual(check.entry(hash: garageHash)?.watchedSince, start)
        XCTAssertEqual(check.entry(hash: garageHash)?.lastServerWake, wake)
    }

    /// Red on 1050490 (review-130d D6): three messages no push brought, then the first open since
    /// the bridge took the topic, showed nothing: that first poll only set where evidence starts.
    /// Evidence now starts at the bridge's accepted watch, so the first open counts them.
    func testThreeMissesThenTheFirstOpenShowTheWeakDiagnosis() throws {
        let start = clock
        let bridge = admittedBridge(watchStart: start)
        clock += 3600
        let three = messages(agedSeconds: [1800, 1200, 600])
        open(three, bridge: bridge)
        XCTAssertEqual(check.diagnosis(hash: garageHash, watchStart: start), .unconfirmed, "weak copy only")
        XCTAssertEqual(sent.count, 0, "no request: ntfy.sh doesn't keep forwarded poll_requests")
        open(three, bridge: bridge)
        XCTAssertEqual(check.entry(hash: garageHash)?.weakMisses, 3, "each message counts once, by ID")
        check.recordWake(hash: garageHash)
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: start), "a wake-up clears it")
    }

    /// Red on 1050490 (review-130d D6): counted by time, two messages in the same second, or one
    /// polled out of order, counted once or not at all.
    func testMissesCountByMessageIdNotTime() {
        let start = clock
        clock += 3600
        let now = Int64(clock.timeIntervalSince1970)
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: start, messages: [
            ("a", Date(timeIntervalSince1970: TimeInterval(now - 600))), ("b", Date(timeIntervalSince1970: TimeInterval(now - 600)))]), 2)
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: start, messages: [
            ("c", Date(timeIntervalSince1970: TimeInterval(now - 1200)))]), 1, "older than the last counted, still new")
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: start, messages: [
            ("a", Date(timeIntervalSince1970: TimeInterval(now - 600)))]), 0)
    }

    /// Red on 1050490 (review-130d D6): evidence of an earlier watch carried into the next one.
    func testANewWatchStartsTheEvidenceOver() {
        let first = clock
        clock += 3600
        let three = messages(agedSeconds: [1800, 1200, 600]).map { ($0.id, Date(timeIntervalSince1970: TimeInterval($0.time))) }
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: first, messages: three), 3)
        XCTAssertEqual(check.diagnosis(hash: garageHash, watchStart: first), .unconfirmed)
        let second = clock
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: second, messages: three), 0, "sent before this watch")
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: second))
        check.notWatched(hash: garageHash)
        XCTAssertNil(check.entry(hash: garageHash)?.watchedSince)
    }

    /// History from before the watch, fresh messages and messages from before the last wake-up
    /// say nothing about forwarding; at most three count per poll.
    func testPollEvidenceSkipsHistoryFreshMessagesAndAnythingBeforeAWake() {
        let start = clock
        func found(_ ages: [TimeInterval]) -> Int {
            check.messagesFoundByPoll(hash: garageHash, watchStart: start,
                                      messages: ages.map { ("m\(clock.timeIntervalSince1970 - $0)", clock.addingTimeInterval(-$0)) })
        }
        XCTAssertEqual(found([600]), 0, "a new topic's history")
        clock += 3600
        XCTAssertEqual(found([5, 50, 1800]), 1)
        check.recordWake(hash: garageHash)
        clock += 600
        XCTAssertEqual(found([900]), 0, "before the wake-up")
        clock += 3600
        XCTAssertEqual(found((1...5).map { TimeInterval(200 * $0) }), SelfHostedWakeCheck.pollEvidenceLimit)
    }

    /// Red on 1050490 (review-130d D6): every fresh polled message asked ntfy-me.com about its hash.
    func testThePollPathMakesNoRelayCheckRequest() {
        let bridge = admittedBridge(watchStart: clock.addingTimeInterval(-3600))
        open(messages(agedSeconds: [20]), bridge: bridge)
        clock += 600
        open(messages(agedSeconds: [20], prefix: "n"), bridge: bridge)
        XCTAssertEqual(sent.count, 0)
        check.arm(hash: garageHash)
        clock += 600
        open(messages(agedSeconds: [20], prefix: "x"), bridge: bridge)
        XCTAssertEqual(sent.count, 1, "Check again is the one lookup")
    }

    /// Red on 1050490 (review-130d D6): an answer that landed after the topic was removed wrote a
    /// new entry (and a miss) for it.
    func testALateCheckAgainAnswerAfterUnsubscribeChangesNothing() {
        var answer: (() -> Void)?
        check = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { request, done in
            answer = {
                done(Data(#"{"relayed":false,"relayed_at":null,"window_seconds":120}"#.utf8),
                     HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
            }
        }, schedule: { _, work in work() }, now: { [unowned self] in self.clock }, stateDirectory: dir)
        let bridge = admittedBridge(watchStart: clock.addingTimeInterval(-3600))
        var subscribed = true
        check.arm(hash: garageHash)
        open(messages(agedSeconds: [20]), bridge: bridge, subscribed: { subscribed })
        XCTAssertNotNil(answer)
        subscribed = false
        check.forget(hash: garageHash)
        answer?()
        XCTAssertNil(check.entry(hash: garageHash), "not recreated")
        // Still subscribed, but forgotten meanwhile (the unsubscribe's own order): still not recreated.
        subscribed = true
        check.arm(hash: garageHash)
        clock += SelfHostedWakeCheck.globalInterval
        open(messages(agedSeconds: [20], prefix: "y"), bridge: bridge)
        check.forget(hash: garageHash)
        answer?()
        XCTAssertNil(check.entry(hash: garageHash))
    }

    /// Red on 1050490 (review-130d D6): an expired watch still counted as admitted.
    func testAnExpiredWatchIsNotAdmitted() {
        let bridge = admittedBridge(watchStart: clock.addingTimeInterval(-3600), expires: clock.addingTimeInterval(60))
        XCTAssertNotNil(bridge.watchStart(hash: garageHash))
        clock += 61
        XCTAssertFalse(bridge.isAdmitted(hash: garageHash))
        clock += 3600
        open(messages(agedSeconds: [1800, 1200, 600]), bridge: bridge)
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: clock.addingTimeInterval(-2 * 3600 - 61)))
        XCTAssertNil(check.entry(hash: garageHash)?.weakMisses)
    }

    /// Red on 81d8a8b (review-130e E7): after a repair the bridge's new watch began, but until the
    /// next poll the screens showed the old watch's diagnosis, and a poll that read the old watch
    /// before the new one began took the entry back to it.
    func testAnOldWatchsEvidenceShowsNothingDuringTheNextWatch() {
        let first = clock
        clock += 3600
        let three = messages(agedSeconds: [1800, 1200, 600]).map { ($0.id, Date(timeIntervalSince1970: TimeInterval($0.time))) }
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: first, messages: three), 3)
        let bridge = admittedBridge(watchStart: clock)
        let second = clock
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: second), "the new watch has no evidence yet")
        XCTAssertEqual(bridge.topicState(baseUrl: base, topic: "garage", wakes: check), .watched)
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: second, messages: []), 0)
        clock += 60
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: first, messages: three), 0, "a late poll of the old watch")
        XCTAssertEqual(check.entry(hash: garageHash)?.watchedSince, second)
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: first))
    }

    /// Red on 81d8a8b (review-130e E7): a check planned just inside the 24 hours of its tap sent
    /// the hash after they ended; the arm was checked when planned, not when dispatched.
    func testAnArmThatLapsesBeforeDispatchSendsNothing() {
        check.arm(hash: garageHash)
        clock += SelfHostedWakeCheck.armLifetime - 3
        XCTAssertNil(arrive(age: 2, armed: false), "dispatched 8 s later, past the 24 hours")
        XCTAssertEqual(sent.count, 0)
    }

    /// Red on 81d8a8b (review-130e E7): a timeout ended the tap as if it were an answer.
    func testATimeoutIsInconclusiveAndLeavesTheTapArmed() {
        replies = [(504, "")]
        XCTAssertEqual(arrive(), .unknown)
        XCTAssertTrue(check.isArmed(hash: garageHash))
        XCTAssertNil(check.diagnosis(hash: garageHash, watchStart: .distantPast))
        XCTAssertNil(check.entry(hash: garageHash)?.lastCheck, "no answer recorded")
    }

    /// Red on 81d8a8b (review-130e E2): one "Check again" miss read as a verdict on the server's
    /// setup ("isn't set up") and named only one of the two forwarding routes.
    func testOneCheckMissIsAnObservationAboutThatMessage() {
        let bridge = admittedBridge(watchStart: clock.addingTimeInterval(-3600))
        XCTAssertEqual(arrive(watch: { bridge.watchStart(hash: self.garageHash) }), .missed)
        XCTAssertEqual(bridge.topicState(baseUrl: base, topic: "garage", wakes: check), .held(.checkMissed))
        let text = NtfyShBridgeCopy.reason(.checkMissed, selfHosted: true)
        XCTAssertEqual(text, String(localized: "The relay didn’t confirm a wake-up for the last checked message. If this keeps happening, ask your server admin to check the forwarding settings."))
        XCTAssertFalse(text.contains("set up"))
        XCTAssertNil(check.entry(hash: garageHash)?.weakMisses, "kept apart from the automatic count")
    }

    /// A self-hosted row held while the relay reconnects named "this device's ntfy.sh topics",
    /// which that user never subscribed to (1.39 device re-run).
    func testSelfHostedPendingNoteNamesTheServersWakeUps() {
        XCTAssertFalse(NtfyShBridgeCopy.reason(.upstreamPending, selfHosted: true).contains("ntfy.sh topics"))
        XCTAssertTrue(NtfyShBridgeCopy.reason(.upstreamPending).contains("ntfy.sh topics"))
    }

    /// Red on 1050490 (review-130d D6): going inactive cancelled a waiting status read, and
    /// returning left it idle.
    func testReturningToTheAppRestartsAWaitingStatusRead() {
        typealias Rows = NotificationStatusView
        XCTAssertEqual(Rows.onActive(status: .waiting(until: clock), visible: true, enabled: true), .reschedule)
        XCTAssertEqual(Rows.onActive(status: nil, visible: true, enabled: true), .read)
        XCTAssertEqual(Rows.onActive(status: .waiting(until: clock), visible: false, enabled: true), .none)
        XCTAssertEqual(Rows.onActive(status: .waiting(until: clock), visible: true, enabled: false), .none)
    }
}

extension NtfyShBridgeTests {
    /// Red on 6b139b8 (device check of build 62): "For these topics, opening the app lets it set
    /// up or repair banners" showed with no topic listed above it.
    func testTheRenewalNoteNeedsAListedTopic() {
        save("https://ntfy.sh", "a")
        sync()
        XCTAssertFalse(bridge.report(wakes: nil).listsTopics, "every topic watched: nothing listed")
        save("https://ntfy.sh", "bad name")
        XCTAssertTrue(bridge.report(wakes: nil).listsTopics)
    }
}

extension NtfyShBridgeTests {
    func testPollPayloadIdentifiesServerWakeWhileBridgeHoldsHash() {
        let wakes = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", network: false,
                                        now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
        save(Self.home, "door")
        sync()
        let hash = topicHash(baseUrl: Self.home, topic: "door")
        XCTAssertTrue(bridge.isEnabled)
        XCTAssertTrue(bridge.currentRecord.mayHold.contains("h:" + hash))

        // A disconnected bridge warns only until the server proves it can wake us itself.
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":1,"connected":false}"#)) }
        let down = expectation(description: "bridge disconnected")
        bridge.fetchStatus { _ in down.fulfill() }
        wait(for: [down], timeout: 5)
        let poll = ["event": "poll_request", "topic": hash, "poll_id": "fOv6k1QbCzo6"]
        var relayed = poll
        relayed["bridge"] = "1"
        wakes.recordWake(hash: hash, userInfo: relayed)
        XCTAssertEqual(wakes.entry(hash: hash)?.lastWake, clock)
        XCTAssertNil(wakes.entry(hash: hash)?.lastServerWake)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true), .held(.upstreamPending))

        clock += 60
        let serverWake = clock
        wakes.recordWake(hash: hash, userInfo: poll)
        XCTAssertEqual(wakes.entry(hash: hash)?.lastServerWake, serverWake)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true), .direct)

        clock += 60
        wakes.recordWake(hash: hash, userInfo: relayed)
        XCTAssertEqual(wakes.entry(hash: hash)?.lastWake, clock)
        XCTAssertEqual(wakes.entry(hash: hash)?.lastServerWake, serverWake)
    }

    /// 1.39 polish: a self-hosted server that wakes the device on its own counts as having push,
    /// so the bridge's watch limit isn't shown against it. Recent, stale, none, ntfy.sh, accepted.
    func testAServerWithARecentWakeOfItsOwnHasPush() {
        let limited = NtfyShBridge.TopicHold.admissionLimited(until: clock.addingTimeInterval(3600))
        let decide = { (base: String, hold: NtfyShBridge.TopicHold, wake: Date?) in
            NtfyShBridge.serverPushesItself(baseUrl: base, hold: hold, lastServerWake: wake, now: self.clock)
        }
        XCTAssertTrue(decide(Self.home, limited, clock.addingTimeInterval(-3600)), "recent wake")
        XCTAssertTrue(decide(Self.home, .notRegistered, clock.addingTimeInterval(-6 * 86_400)), "six days")
        XCTAssertFalse(decide(Self.home, limited, clock.addingTimeInterval(-8 * 86_400)), "stale wake")
        XCTAssertFalse(decide(Self.home, limited, nil), "no wake")
        XCTAssertFalse(decide("https://ntfy.sh", limited, clock.addingTimeInterval(-60)), "ntfy.sh always needs the bridge")
        XCTAssertFalse(decide(Self.home, .needsLogin, clock.addingTimeInterval(-60)), "a reason of the topic's own stays")
        XCTAssertFalse(decide(Self.home, .checkMissed, clock.addingTimeInterval(-60)))
    }

    /// The same decision end to end: an IP at the watch limit shows no warning for a self-hosted
    /// topic whose server woke the device itself this week, and still does for one with no wake.
    func testTheWatchLimitWarnsOnlyTopicsItBlocks() throws {
        // Shares the bridge's state, so a wake sees what the bridge holds.
        let wakes = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", network: false,
                                        now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
        BridgeStubProtocol.reply = { _ in .success((429, ["Retry-After": "3600"], #"{"code":42912,"error":"admission limit"}"#)) }
        save(Self.home, "door")
        save(Self.home, "quiet")
        save("https://ntfy.sh", "alerts")
        sync()
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .admissionLimited)
        wakes.recordWake(hash: topicHash(baseUrl: Self.home, topic: "door"))
        clock += 600 // inside the server's hour-long pause

        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true), .direct)
        guard case .held(.admissionLimited) = bridge.topicState(baseUrl: Self.home, topic: "quiet", wakes: wakes, fcmBound: true) else {
            return XCTFail("a quiet topic keeps today's display")
        }
        guard case .held(.admissionLimited) = bridge.topicState(baseUrl: "https://ntfy.sh", topic: "alerts", wakes: wakes, fcmBound: true) else {
            return XCTFail("ntfy.sh still warns")
        }
        let report = bridge.report(wakes: wakes)
        XCTAssertEqual(report.groups.first { $0.server == normalizeBaseUrl(Self.home) }?.held.map(\.topic), ["quiet"])
        XCTAssertTrue(report.reliesOnBridge)

        clock += 8 * 86_400
        guard case .held = bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true) else {
            return XCTFail("a week-old wake proves nothing")
        }

        // Once the bridge holds the hash, a wake could have come through it: no proof of the server.
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":3,"expires":1900000000}"#)) }
        sync()
        let quiet = topicHash(baseUrl: Self.home, topic: "quiet")
        XCTAssertTrue(bridge.currentRecord.mayHold.contains("h:" + quiet))
        wakes.recordWake(hash: quiet)
        XCTAssertNotNil(wakes.entry(hash: quiet)?.lastWake)
        XCTAssertNil(wakes.entry(hash: quiet)?.lastServerWake)
    }

    /// The quiet fallback isn't drawn as a fault; reasons of a topic's own still are.
    func testAQuietSelfHostedTopicIsNotShownAsAFault() {
        XCTAssertEqual(NotificationStatusView.heldSymbol(.notRegistered, selfHosted: true), "info.circle")
        XCTAssertEqual(NotificationStatusView.heldSymbol(.notRegistered, selfHosted: false), "exclamationmark.triangle.fill")
        XCTAssertEqual(NotificationStatusView.heldSymbol(.needsLogin, selfHosted: true), "exclamationmark.triangle.fill")
        XCTAssertEqual(NotificationStatusView.heldSymbol(.registering, selfHosted: true), "clock")
    }
}

/// A data task that records what was asked of it, never touching the network.
private final class RecordingTask: URLSessionDataTask {
    private(set) var calls: [String] = []
    override init() {}
    override func resume() { calls.append("resume") }
    override func cancel() { calls.append("cancel") }
}

// MARK: Fix round 4 (review-130d D6): the watch start the self-hosted evidence is keyed by

extension NtfyShBridgeTests {
    /// Red on 1050490: the record kept no per-hash start, so evidence started at the first
    /// admitted poll. A hash keeps its start across registrations that keep it; a new watch
    /// (removed and added again, or after a repair) starts anew.
    func testEachAcceptedHashKeepsItsWatchStart() {
        let garage = sha("http://192.168.1.20:8099/garage")
        save("http://192.168.1.20:8099", "garage")
        sync()
        let first = clock
        XCTAssertEqual(bridge.watchStart(hash: garage), first)
        clock += 3600
        save("http://192.168.1.20:8099", "porch")
        sync()
        XCTAssertEqual(bridge.watchStart(hash: garage), first, "still watched: same watch")
        XCTAssertEqual(bridge.watchStart(hash: sha("http://192.168.1.20:8099/porch")), clock)
        clock += 3600
        _ = store.delete(subscription: store.getSubscription(baseUrl: "http://192.168.1.20:8099", topic: "garage")!)
        sync()
        XCTAssertNil(bridge.watchStart(hash: garage))
        clock += 3600
        save("http://192.168.1.20:8099", "garage")
        sync()
        XCTAssertEqual(bridge.watchStart(hash: garage), clock, "a new watch")
    }
}

// MARK: Fix round 4 (review-130d D1, D2, D9, D10)

extension NtfyShBridgeTests {
    private func syncInWake(seconds: TimeInterval) {
        let done = expectation(description: "wake")
        bridge.sync(reason: "wake", deadline: clock.addingTimeInterval(seconds)) { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    private var renewals: Int {
        BridgeStubProtocol.sent.filter { $0.request.url?.path == "/v1/ntfai/watch/renew" }.count
    }

    private var ledgerURL: URL { stateDirectory.appendingPathComponent(NtfyShAccessLedger.fileName) }

    /// Holds `path`'s lock from another descriptor (as another process would) until `release` fires.
    private func holdLock(_ path: String) -> DispatchSemaphore {
        let holder = SharedFileLock(path: path)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { holder.withLock { held.signal(); release.wait() } }
        held.wait()
        return release
    }

    // D2: removals

    /// Red on e573bc4 (review-130d D2): the server applied a+b but the 200 was lost; after b was
    /// removed the app compared a with the acknowledged a, showed nothing pending and skipped as
    /// up to date, so b stayed watched. What an unacknowledged POST may have installed counts.
    func testADroppedReplyThenARemovalSendsTheShrink() throws {
        save("https://ntfy.sh", "a")
        sync()
        let b = save("https://ntfy.sh", "b")
        BridgeStubProtocol.reply = { _ in .failure(URLError(.networkConnectionLost)) }
        sync()
        XCTAssertEqual(bridge.currentRecord.unconfirmed, ["t:b"])
        XCTAssertTrue(store.delete(subscription: b))
        XCTAssertEqual(bridge.report(wakes: nil).removing, 1, "b may still be watched")
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        clock += 31 // past the client's backoff
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before + 1)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a"])
        // 1.32 (followups-1301 E4, second bullet): the lost POST may still land after this 200,
        // so b stays pending for one more list (testALaterListDoesNotForgetWhatALostRegistrationMayStillAdd).
        XCTAssertEqual(bridge.currentRecord.unconfirmed, ["t:b"])
        clock += 3601
        sync()
        XCTAssertEqual(watchPosts, before + 2)
        XCTAssertNil(bridge.currentRecord.unconfirmed, "acknowledged")
        XCTAssertEqual(bridge.report(wakes: nil).removing, 0)
    }

    /// Red on e573bc4 (review-130d D2): an empty removal required the access ledger, so after a
    /// failed first removal an unreadable ledger held it (and an opt-out) indefinitely. An empty
    /// list has no names to decide or to be refused.
    func testAnEmptyStoreRetriesAFailedRemovalWithoutTheAccessLedger() throws {
        let a = save("https://ntfy.sh", "a")
        sync()
        XCTAssertTrue(store.delete(subscription: a))
        BridgeStubProtocol.reply = { _ in .success((500, [:], "")) }
        sync()
        XCTAssertEqual(bridge.report(wakes: nil).removing, 1)
        try Data("{not json".utf8).write(to: ledgerURL)
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0}"#)) }
        clock += 3601
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before + 1)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
        XCTAssertEqual(bridge.report(wakes: nil).removing, 0)
        XCTAssertFalse(bridge.currentRecord.mayHaveEntries)
    }

    /// Red on e573bc4 (review-130d D2): turning off with the ledger unreadable sent nothing.
    func testTurningOffWithAnUnreadableLedgerStillRemoves() throws {
        save("https://ntfy.sh", "a")
        sync()
        try Data("{not json".utf8).write(to: ledgerURL)
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"watching":0}"#)) }
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before + 1)
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
    }

    /// Red on e573bc4 (review-130d D2): the extension's opt-out bit was written only when the
    /// empty POST was about to go, so a wake while the server's pause held it renewed the old list.
    func testAWakeBetweenTurningOffAndTheFirstPostDoesntRenew() {
        save("https://ntfy.sh", "a")
        sync()
        clock += 8 * 24 * 3600 // renewal due
        NtfyMeHostCooldown.note(status: 429, retryAfter: "60", lock: bridge.lock, now: clock)
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before, "the server's pause holds the empty list")
        XCTAssertEqual(bridge.currentRecord.optedOut, true, "committed before any gate")
        clock += 61
        renew(extensionBridge())
        XCTAssertEqual(renewals, 0)
    }

    /// Red on e573bc4 (review-130d D2): a known removal waited behind the anonymous checks, which
    /// can use up a wake. It goes first; the checks then change nothing, so no second list goes.
    func testAKnownRemovalGoesOutBeforeTheAccessChecks() throws {
        credentialed("a_q7x", "b_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 25 * 3600 // both due for a recheck, still sendable
        XCTAssertTrue(store.delete(subscription: try XCTUnwrap(store.getSubscription(baseUrl: "https://ntfy.sh", topic: "b_q7x"))))
        let before = BridgeStubProtocol.sent.count
        let posts = watchPosts
        sync()
        let paths = BridgeStubProtocol.sent.dropFirst(before).map { $0.request.url?.path ?? "" }
        let post = try XCTUnwrap(paths.firstIndex(of: "/v1/ntfai/watch"))
        let check = try XCTUnwrap(paths.firstIndex { $0.hasSuffix("/auth") })
        XCTAssertLessThan(post, check, "the removal first")
        let body = try XCTUnwrap(BridgeStubProtocol.sent.dropFirst(before)[before + post].body)
        XCTAssertEqual((try JSONSerialization.jsonObject(with: body) as? [String: Any])?["ntfy_sh_topics"] as? [String], ["a_q7x"])
        XCTAssertEqual(watchPosts, posts + 1)
    }

    // D1: the refusal barrier

    /// Red on e573bc4 (review-130d D1): with no saved login the restart barrier was ignored, so a
    /// refusal lost with its process let the next replacement resend the name. The status read
    /// records the names it can report on; each needs a fresh public answer first.
    func testWithoutALoginALostRefusalStillKeepsTheNameOutAfterARestart() throws {
        save("https://ntfy.sh", "a_q7x")
        save("https://ntfy.sh", "b_q7x")
        sync()
        XCTAssertEqual(Set(try lastBody()["ntfy_sh_topics"] as? [String] ?? []), ["a_q7x", "b_q7x"])
        XCTAssertTrue(probes().isEmpty, "no login: no check")
        clock += 1
        let holder = SharedFileLock(path: bridge.lock.path)
        let held = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        BridgeStubProtocol.reply = { _ in
            DispatchQueue.global().async { holder.withLock { held.signal(); release.wait() } }
            held.wait()
            return .success((200, [:], #"{"watching":2,"connected":true,"unwatchable":["a_q7x"]}"#))
        }
        _ = status()
        XCTAssertEqual(bridge.access["a_q7x"]?.state, .refused, "in force in this process")
        bridge = makeBridge() // killed before the lock freed
        release.signal()
        XCTAssertNotEqual(bridge.access["a_q7x"]?.state, .refused)
        clock += 1
        authReplies { $0 == "a_q7x" ? 403 : 200 }
        save("https://ntfy.sh", "c_q7x")
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(Set(probes(after: before)), ["a_q7x", "b_q7x"], "only the names the read could report on")
        XCTAssertEqual(Set(try lastBody()["ntfy_sh_topics"] as? [String] ?? []), ["b_q7x", "c_q7x"])
    }

    /// Red on e573bc4 (review-130d D1): the barrier was the oldest unresolved request, so an old
    /// orphan before the last 200 masked a newer one after it. The latest one decides.
    func testTwoPendingRequestsStraddlingTheLast200() throws {
        credentialed("a_q7x")
        authReplies { _ in 200 }
        sync()
        let checked = clock
        var ledger = try JSONDecoder().decode(NtfyShAccessLedger.self, from: Data(contentsOf: ledgerURL))
        ledger.pending = ["dead-run/1": checked.addingTimeInterval(-10), "dead-run/2": checked.addingTimeInterval(5)]
        ledger.pendingNames = ["dead-run/1": ["a_q7x"], "dead-run/2": ["a_q7x"]]
        try JSONEncoder().encode(ledger).write(to: ledgerURL)
        clock += 10
        authReplies { $0 == "a_q7x" ? 403 : 200 }
        save("http://192.168.1.20:8099", "garage")
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(probes(after: before), ["a_q7x"])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], [])
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [sha("http://192.168.1.20:8099/garage")])
    }

    // D9: the cooldown file

    /// Red on e573bc4 (review-130d D9): an unreadable cooldown file read as no pause at all.
    func testAnUnreadableCooldownIsAShortPauseThenRecovers() throws {
        let lock = SharedFileLock(path: NSTemporaryDirectory() + "cooldown-\(UUID()).lock")
        try Data("{not json".utf8).write(to: NtfyMeHostCooldown.file(lock).url)
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock), clock.addingTimeInterval(60))
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(30), userInitiated: true),
                       clock.addingTimeInterval(60), "from when it was first found, for every request")
        XCTAssertNil(NtfyMeHostCooldown.blockedUntil(lock, now: clock.addingTimeInterval(61)), "then requests resume")
        NtfyMeHostCooldown.note(status: 429, retryAfter: "600", lock: lock, now: clock.addingTimeInterval(62))
        XCTAssertEqual(NtfyMeHostCooldown.file(lock).read()?.serverNotBefore, clock.addingTimeInterval(662), "the next answer rewrites the file")
    }

    /// Red on e573bc4 (review-130d D9): a pause this process couldn't save stayed in its memory
    /// only, so the other process kept sending. It is written before this process's next request.
    func testAPauseThatCouldntBeSavedIsWrittenBeforeTheNextRequest() {
        let lock = SharedFileLock(path: NSTemporaryDirectory() + "cooldown-\(UUID()).lock")
        let release = holdLock(lock.path)
        NtfyMeHostCooldown.note(status: 429, retryAfter: "600", lock: lock, now: clock)
        release.signal()
        XCTAssertNil(NtfyMeHostCooldown.file(lock).read()?.serverNotBefore, "not saved yet")
        XCTAssertEqual(NtfyMeHostCooldown.blockedUntil(lock, now: clock), clock.addingTimeInterval(600))
        XCTAssertEqual(NtfyMeHostCooldown.file(lock).read()?.serverNotBefore, clock.addingTimeInterval(600), "now the other process sees it")
    }

    /// Red on e573bc4 (review-130d D9): a save cleared this process's whole unsaved slot after
    /// releasing the lock, erasing a newer pause noted (and not saved) meanwhile.
    func testASaveClearsOnlyThePauseItWrote() {
        let lock = SharedFileLock(path: NSTemporaryDirectory() + "cooldown-\(UUID()).lock")
        defer { NtfyMeHostCooldown.afterSaveForTesting = nil }
        NtfyMeHostCooldown.afterSaveForTesting = { [unowned self] in
            NtfyMeHostCooldown.afterSaveForTesting = nil
            let release = self.holdLock(lock.path)
            NtfyMeHostCooldown.note(status: 429, retryAfter: "900", lock: lock, now: self.clock)
            release.signal()
        }
        NtfyMeHostCooldown.note(status: 500, retryAfter: nil, lock: lock, now: clock)
        XCTAssertEqual(NtfyMeHostCooldown.read(lock, now: clock).serverNotBefore, clock.addingTimeInterval(900))
    }

    // D10: probe scheduling

    /// Red on e573bc4 (review-130d D10): all five names were marked as rechecking before the first
    /// check, so when a 429 stopped the round after one, the others lost their valid 200s too.
    func testEachNameIsMarkedJustBeforeItsOwnCheck() throws {
        credentialed("t1_q7x", "t2_q7x", "t3_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 25 * 3600 // all due, all still sendable
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true ? .success((429, ["Retry-After": "3600"], ""))
                : .success((200, [:], #"{"watching":2,"expires":1900000000}"#))
        }
        let before = BridgeStubProtocol.sent.count
        sync()
        XCTAssertEqual(probes(after: before), ["t1_q7x"], "the 429 stops the round")
        XCTAssertEqual(Set(try lastBody()["ntfy_sh_topics"] as? [String] ?? []), ["t2_q7x", "t3_q7x"])
    }

    /// Red on e573bc4 (review-130d D10): checks could use the last seconds of a wake, leaving no
    /// time for the list. With too little left for both, the checks wait and the list goes.
    func testAWakeKeepsTimeForTheListBeforeChecking() throws {
        credentialed("a_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 25 * 3600
        save("http://192.168.1.20:8099", "garage")
        let before = BridgeStubProtocol.sent.count
        syncInWake(seconds: 6)
        XCTAssertEqual(probes(after: before), [])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a_q7x"])
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [sha("http://192.168.1.20:8099/garage")])
    }

    /// Review-130d D10, and review-130e E8: a name whose check hasn't been sent, queued behind the
    /// cap or among the first five, says it is waiting; none says "Checking" while nothing is out.
    func testTopicsQueuedBehindTheCapSayWaitingToCheck() {
        credentialed("t1_q7x", "t2_q7x", "t3_q7x", "t4_q7x", "t5_q7x", "t6_q7x", "t7_q7x")
        let set = bridge.subscribedSet()
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "t1_q7x", set: set, wakes: nil, fcmBound: true), .held(.waitingToCheck))
        XCTAssertEqual(bridge.topicState(baseUrl: "https://ntfy.sh", topic: "t6_q7x", set: set, wakes: nil, fcmBound: true), .held(.waitingToCheck))
        let held = bridge.report(wakes: nil).groups.first?.held ?? []
        XCTAssertEqual(held.filter { $0.hold == .waitingToCheck }.count, 7)
        XCTAssertTrue(held.allSatisfy { $0.hold != .checkingAccess })
        XCTAssertTrue(NtfyShBridge.TopicHold.waitingToCheck.isPending)
    }
}

// MARK: Fix round 5 (review-130e E4, E8, E9)

extension NtfyShBridgeTests {
    private func watchBodies(after index: Int) -> [[String]] {
        BridgeStubProtocol.sent.dropFirst(index).filter { $0.request.url?.path == "/v1/ntfai/watch" }.compactMap { sent in
            sent.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["ntfy_sh_topics"] as? [String]
        }
    }

    /// What the Settings toggle does: `@AppStorage` writes the setting, then `onChange` syncs.
    private func turnOffAsSettingsDoes() {
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        bridge.sync(reason: "setting turned off", userInitiated: true)
    }

    // E9: the probe cutoff

    /// Red on 81d8a8b (review-130e E9): a check that kept receiving data outlived its inactivity
    /// timeout and ran until the wake ended, so the list after it never went. It is cancelled at
    /// the cutoff, `registrationReserve` before the wake's end, and the list still goes.
    func testACheckStillRunningAtTheCutoffIsCancelledAndTheListStillGoes() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TricklingAuthProtocol.self]
        bridge = NtfyShBridge(store: store, defaults: defaults, session: URLSession(configuration: config),
                              appBaseUrl: "https://ntfy-me.com", now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
        TricklingAuthProtocol.reset()
        credentialed("a_q7x")
        save("http://192.168.1.20:8099", "garage")
        let wake = WakeContext(deadline: 9)
        DispatchQueue.main.asyncAfter(deadline: .now() + 9) { wake.cancel() } // the wake's watchdog
        let done = expectation(description: "wake")
        let began = Date()
        bridge.sync(reason: "wake", wake: wake) { done.fulfill() }
        wait(for: [done], timeout: 15)
        XCTAssertEqual(TricklingAuthProtocol.counts.checks, 1, "the check started")
        XCTAssertGreaterThanOrEqual(TricklingAuthProtocol.counts.chunks, 3, "and kept making progress")
        let bodies = TricklingAuthProtocol.counts.lists
        XCTAssertEqual(bodies.count, 1, "the list still went")
        XCTAssertEqual(bodies.first?["hashes"] as? [String], [sha("http://192.168.1.20:8099/garage")])
        XCTAssertEqual(bodies.first?["ntfy_sh_topics"] as? [String], [], "the unanswered name waits")
        XCTAssertLessThan(Date().timeIntervalSince(began), 8.5, "before the wake ended")
    }

    /// Red on 81d8a8b (review-130e E9): the time left was computed before the name's mark was
    /// committed and not checked after, so a slow commit could start a check past the cutoff.
    /// It starts none, takes the mark back (nothing can answer it) and the list keeps the name.
    func testAMarkThatCrossesTheCutoffStartsNoCheck() throws {
        credentialed("a_q7x")
        authReplies { _ in 200 }
        sync()
        clock += 25 * 3600 // due for its recheck, still sendable
        save("http://192.168.1.20:8099", "garage")
        bridge.afterProbeMarkForTesting = { _ in Thread.sleep(forTimeInterval: 1.5) } // cutoff 4 s away: 2.5 s left
        let before = BridgeStubProtocol.sent.count
        syncInWake(seconds: 9)
        XCTAssertEqual(probes(after: before), [])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a_q7x"], "an unsent check doesn't withhold the name")
        XCTAssertEqual(try lastBody()["hashes"] as? [String], [sha("http://192.168.1.20:8099/garage")])
    }

    // E4: an opt-out crossing a captured setting

    /// Red on 81d8a8b (review-130e E4): a registration read the setting as on, paused in the row
    /// read while the user turned it off, then sent the list and cleared `optedOut` before the
    /// empty one. The setting's generation is committed with the record and checked before the POST.
    func testTurningOffDuringTheRowReadSendsNoListAndKeepsTheOptOut() {
        save("https://ntfy.sh", "a")
        sync()
        save("https://ntfy.sh", "b")
        var reads = 0
        bridge.readSubscriptions = { [unowned self] in
            reads += 1
            if reads == 2 { self.turnOffAsSettingsDoes() } // during the registration's own read
            return self.store.getSubscriptions()
        }
        let before = BridgeStubProtocol.sent.count
        var optedOut: Bool?
        let done = expectation(description: "race")
        bridge.sync(reason: "race") { optedOut = self.bridge.currentRecord.optedOut; done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertGreaterThanOrEqual(reads, 2)
        XCTAssertEqual(optedOut, true, "the stale registration didn't clear the opt-out")
        waitUntil { self.watchBodies(after: before).count >= 1 }
        spin(0.3)
        XCTAssertEqual(watchBodies(after: before), [[]], "only the removal the opt-out queued")
        XCTAssertEqual(bridge.currentRecord.optedOut, true)
    }

    /// R3e-1. Red before: a queued opt-out whose task expired while another process held the
    /// bridge lock waited out the full 2 s lock timeout; now it gives up 0.25 s after the expiry.
    func testAQueuedOptOutWhoseTaskExpiresWaitsBrieflyForTheLock() throws {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var firstDone = false
        bridge.sync(reason: "first") { firstDone = true }
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertFalse(BridgeStubProtocol.sent.isEmpty, "premise: a sync is in flight")
        let fd = open(bridge.lock.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0, "premise: another process holds the bridge lock")
        let expireLock = NSLock()
        var expire: (() -> Void)?
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { handler in
            expireLock.lock(); expire = handler; expireLock.unlock()
            return UIBackgroundTaskIdentifier(rawValue: 660)
        }, end: { _ in })
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        let returned = expectation(description: "the queued opt-out returned")
        var waited: TimeInterval = 0
        DispatchQueue.global().async { [bridge] in
            bridge!.sync(reason: "setting turned off", userInitiated: true)
            returned.fulfill()
        }
        let end = Date().addingTimeInterval(1)
        while Date() < end { expireLock.lock(); let ready = expire != nil; expireLock.unlock(); if ready { break }; Thread.sleep(forTimeInterval: 0.005) }
        Thread.sleep(forTimeInterval: 0.1) // waiting for the lock
        let expired = Date()
        expireLock.lock(); let handler = expire; expireLock.unlock()
        XCTAssertNotNil(handler, "premise: the opt-out began a task")
        handler?()
        wait(for: [returned], timeout: 5)
        waited = Date().timeIntervalSince(expired)
        XCTAssertLessThan(waited, 1.5, "gave up soon after the expiry, not at the 2 s lock timeout")
        flock(fd, LOCK_UN); close(fd)
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { firstDone }
    }

    /// R3d-1. The same race with no background time for the opt-out when it is turned off: the
    /// registration in flight still sends no list, since the setting it read changed. Red before:
    /// only the record's generation was checked, and nothing had bumped it.
    func testTurningOffDuringTheRowReadWithNoTaskForTheOptOutSendsNoList() {
        save("https://ntfy.sh", "a")
        sync()
        save("https://ntfy.sh", "b")
        var tasks = 0
        bridge.runForegroundSync = { _ in tasks += 1; return tasks == 2 ? nil : {} } // none for the opt-out
        var reads = 0, tasksAtOptOut = 0
        bridge.readSubscriptions = { [unowned self] in
            reads += 1
            if reads == 2 { self.turnOffAsSettingsDoes(); tasksAtOptOut = tasks }
            return self.store.getSubscriptions()
        }
        let before = BridgeStubProtocol.sent.count
        let done = expectation(description: "race")
        bridge.sync(reason: "race") { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertGreaterThanOrEqual(reads, 2)
        XCTAssertEqual(tasksAtOptOut, 2, "premise: the opt-out asked for a task and found none")
        waitUntil { self.watchBodies(after: before).count >= 1 }
        spin(0.3)
        XCTAssertEqual(watchBodies(after: before), [[]], "no stale list; the queued sync's removal only")
        XCTAssertEqual(bridge.currentRecord.optedOut, true, "the queued sync recorded it in its task")
    }

    /// Red on 81d8a8b (review-130e E4): the round kept checking after the setting was turned off.
    func testTurningOffDuringTheChecksStopsThem() {
        credentialed("t1_q7x", "t2_q7x")
        authReplies { _ in 200 }
        bridge.afterProbeMarkForTesting = { [unowned self] topic in
            if topic == "t1_q7x" { self.turnOffAsSettingsDoes() }
        }
        let before = BridgeStubProtocol.sent.count
        sync()
        spin(0.3)
        XCTAssertEqual(probes(after: before), ["t1_q7x"])
        XCTAssertTrue(watchBodies(after: before).allSatisfy { $0.isEmpty }, "no list after the opt-out")
    }

    /// Red on 81d8a8b (review-130e E4): a topic removed during the round was still checked,
    /// disclosing its name to ntfy.sh.
    func testATopicRemovedDuringTheChecksIsNotChecked() throws {
        credentialed("t1_q7x", "t2_q7x")
        authReplies { _ in 200 }
        bridge.afterProbeMarkForTesting = { [unowned self] topic in
            guard topic == "t1_q7x", let row = self.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "t2_q7x") else { return }
            XCTAssertTrue(self.store.delete(subscription: row))
        }
        sync()
        XCTAssertEqual(probes(), ["t1_q7x"])
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["t1_q7x"])
    }

    // E8: "Checking" only for a check that was sent

    /// Red on 81d8a8b (review-130e E8): the first five names needing a check all said "Checking"
    /// whether or not any request was out. Only the one being checked does; the rest wait.
    func testOnlyTheNameBeingCheckedSaysChecking() {
        credentialed("t1_q7x", "t2_q7x", "t3_q7x", "t4_q7x", "t5_q7x", "t6_q7x")
        let issued = expectation(description: "t1 checked")
        let release = DispatchSemaphore(value: 0)
        BridgeStubProtocol.reply = { request in
            guard request.url?.path.hasSuffix("/auth") == true else { return .success((200, [:], #"{"watching":5,"expires":1900000000}"#)) }
            if request.url?.pathComponents.dropLast().last == "t1_q7x" { issued.fulfill(); release.wait() }
            return .success((200, [:], #"{"success":true}"#))
        }
        let done = expectation(description: "sync")
        bridge.sync(reason: "check") { done.fulfill() }
        wait(for: [issued], timeout: 5)
        let state = { (topic: String) in
            self.bridge.topicState(baseUrl: "https://ntfy.sh", topic: topic, set: self.bridge.subscribedSet(), wakes: nil, fcmBound: true)
        }
        XCTAssertEqual(state("t1_q7x"), .held(.checkingAccess))
        XCTAssertEqual(state("t2_q7x"), .held(.waitingToCheck), "planned for this run, not sent yet")
        XCTAssertEqual(state("t6_q7x"), .held(.waitingToCheck), "behind the cap")
        release.signal()
        wait(for: [done], timeout: 10)
        XCTAssertFalse(bridge.isCheckIssued("t1_q7x"))
        XCTAssertEqual(state("t6_q7x"), .held(.waitingToCheck))
    }
}

/// Answers an access check with a 200 and then a byte every 0.3 s until cancelled (a slow check
/// that keeps making progress); accepts every list and keeps its body.
private final class TricklingAuthProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var checks = 0, chunks = 0
    private static var bodies: [[String: Any]] = []
    static var counts: (checks: Int, chunks: Int, lists: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        return (checks, chunks, bodies)
    }
    static func reset() { lock.lock(); checks = 0; chunks = 0; bodies = []; lock.unlock() }

    private let queue = DispatchQueue(label: "trickling-auth")
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.path.hasSuffix("/auth") {
            Self.lock.lock(); Self.checks += 1; Self.lock.unlock()
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"success":true}"#.utf8))
            tick()
            return
        }
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; data.append(buffer, count: n) }
            body = data
        }
        if let body, let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            Self.lock.lock(); Self.bodies.append(json); Self.lock.unlock()
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"watching":1,"expires":1900000000}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func tick() {
        queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, !self.stopped else { return }
            Self.lock.lock(); Self.chunks += 1; Self.lock.unlock()
            self.client?.urlProtocol(self, didLoad: Data("x".utf8))
            self.tick()
        }
    }

    override func stopLoading() { queue.sync { stopped = true } }
}

// MARK: Fix round 5 (review-130e E5): the app's alert within a wake

extension PresentationClaimTests {
    /// Red on 81d8a8b (review-130e E5): the wake was checked before the reservation only, so a
    /// lookup that stalled past the wake's end still scheduled a late banner. Checked again right
    /// before scheduling: nothing is scheduled and the reservation is freed for the extension.
    func testAWakeThatEndsDuringTheReservationLookupSchedulesNothing() {
        let app = AppDelegate()
        app.beginNotificationBackgroundTask = { _ in UIBackgroundTaskIdentifier(rawValue: 51) }
        app.endNotificationBackgroundTask = { _ in }
        var scheduled = 0
        app.notificationScheduler = { _, done in scheduled += 1; done(nil) }
        var uptime: TimeInterval = 1000
        let clockLock = NSLock()
        let wake = WakeContext(deadline: 5, uptime: { clockLock.lock(); defer { clockLock.unlock() }; return uptime })
        Store.shared.reservationLookupForTesting = { clockLock.lock(); uptime += 10; clockLock.unlock() } // stalls past the deadline
        defer { Store.shared.reservationLookupForTesting = nil }
        let message = Message(id: "e5a-\(UUID().uuidString)", time: 1_800_000_000, event: "message", topic: "e5-door", message: "open")
        let finished = expectation(description: "presented or not")
        app.showNotification(baseUrl: "https://e5.example", message, wake: wake) { finished.fulfill() }
        wait(for: [finished], timeout: 5)
        Store.shared.reservationLookupForTesting = nil
        XCTAssertEqual(scheduled, 0, "no banner after the wake ended")
        XCTAssertFalse(wake.isCancelled, "the watchdog hadn't fired: the time left decided")
        XCTAssertEqual(Store.shared.reserveAlert(message: message, baseUrl: "https://e5.example", token: "nse", by: .nse), .reserved,
                       "the app's reservation was released")
    }

    /// Red on 81d8a8b (review-130e E5): without a UIKit background task the app scheduled with no
    /// check, so a message the extension already delivered alerted twice. It still checks, now
    /// from a lock-free read of the claims, and leaves no reservation behind (review-130f F1, F6).
    func testWithoutABackgroundTaskTheAppStillHonoursADeliveredClaim() {
        let app = AppDelegate()
        app.beginNotificationBackgroundTask = { _ in .invalid }
        var scheduled: [String] = []
        app.notificationScheduler = { request, done in scheduled.append(request.identifier); done(nil) }
        let delivered = Message(id: "e5b-\(UUID().uuidString)", time: 1_800_000_000, event: "message", topic: "e5-door", message: "open")
        Store.shared.recordPresentation(message: delivered, baseUrl: "https://e5.example", by: .nse, token: "nse")
        let first = expectation(description: "delivered elsewhere")
        app.showNotification(baseUrl: "https://e5.example", delivered) { first.fulfill() }
        wait(for: [first], timeout: 5)
        XCTAssertEqual(scheduled, [], "already delivered by the extension")
        let fresh = Message(id: "e5c-\(UUID().uuidString)", time: 1_800_000_000, event: "message", topic: "e5-door", message: "new")
        let second = expectation(description: "new message")
        app.showNotification(baseUrl: "https://e5.example", fresh) { second.fulfill() }
        wait(for: [second], timeout: 5)
        XCTAssertEqual(scheduled, [fresh.id])
        XCTAssertEqual(Store.shared.reserveAlert(message: fresh, baseUrl: "https://e5.example", token: "nse", by: .nse), .reserved,
                       "no provisional reservation is left behind")
    }
}

// MARK: - 1.31: ntf-ai.app alias at every own-server decision, and direct server watch

extension NtfyShBridgeTests {
    private static let home = "https://home.example"

    /// Answers the anonymous access checks on the user's server by topic, and the watch POST.
    private func stubDirect(open: Set<String>, status: String? = nil) {
        BridgeStubProtocol.reply = { request in
            let path = request.url?.path ?? ""
            if request.url?.host == "home.example", path.hasSuffix("/auth") {
                let topic = path.dropLast(5).split(separator: "/").last.map(String.init) ?? ""
                return .success((open.contains(topic) ? 200 : 401, [:], open.contains(topic) ? #"{"success":true}"# : "{}"))
            }
            if request.httpMethod == "GET", path == "/v1/ntfai/watch", let status {
                return .success((200, [:], status))
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
    }

    private func optIn(_ servers: [String]) {
        defaults.set(servers, forKey: DirectWatch.settingKey)
    }

    private func posts() -> [[String: Any]] {
        BridgeStubProtocol.sent.filter { $0.request.httpMethod == "POST" }.compactMap {
            $0.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    private func readStatus() {
        let done = expectation(description: "status")
        bridge.fetchStatus { _ in done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    // MARK: Alias

    func testBothHostNamesAreTheAppsOwnServerAtEveryDecision() {
        for own in ["https://ntfy-me.com", "https://ntf-ai.app", "http://ntf-ai.app", "https://www.ntf-ai.app", "https://www.ntfy-me.com"] {
            XCTAssertTrue(HostedServer.isOwnHost(own), own)
            XCTAssertFalse(NotificationStatusView.offersWakeupCheck(baseUrl: own), "no wake-up check on our own server: \(own)")
            XCTAssertEqual(DirectWatch.address(own), .notSelfHosted, own)
        }
        XCTAssertFalse(HostedServer.isOwnHost(Self.home))
        XCTAssertFalse(NotificationStatusView.offersWakeupCheck(baseUrl: "https://www.ntfy.sh"))
        XCTAssertTrue(NotificationStatusView.offersWakeupCheck(baseUrl: Self.home))
        // Push naming, bridge exclusion and dedup: the alias is the same server and topic.
        XCTAssertEqual(firebaseTopic(baseUrl: "https://ntf-ai.app", topic: "own"), firebaseTopic(baseUrl: "https://ntfy-me.com", topic: "own"))
        XCTAssertEqual(normalizeBaseUrl("https://ntf-ai.app/"), "https://ntfy-me.com")
        let set = BridgeWatchSet.compute(subscriptions: rows([("https://ntf-ai.app", "own"), ("https://ntfy-me.com", "own2")]),
                                         appBaseUrl: "https://ntfy-me.com", direct: ["https://ntf-ai.app", "https://ntfy-me.com"])
        XCTAssertTrue(set.isEmpty, "the app's own server is never bridged or watched directly, under either name")
    }

    func testUsersReadNtfAiAppWhereTheAppNamesItsServer() throws {
        XCTAssertEqual(NtfyShBridgeCopy.serverName, "ntf-ai.app")
        let hint = try XCTUnwrap(Config.ntfyShDeliveryHint(baseUrl: "https://ntfy.sh", bridgeOn: true))
        XCTAssertTrue(hint.contains("ntf-ai.app watches"), hint)
        XCTAssertFalse(hint.contains("ntfy-me.com"), hint)
        XCTAssertNotNil(Config.ntfyShDeliveryHint(baseUrl: "https://www.ntfy.sh", bridgeOn: true))
        XCTAssertFalse(NtfyShBridgeCopy.settingFooter.contains("ntfy-me.com"))
        // The setting a self-hosted server copies names ntf-ai.app, as /docs/self-hosting does (ntfy-me.com still works).
        // Red before #100: this line and the Wake-up check's "Server setup" note said https://ntfy-me.com.
        XCTAssertEqual(Config.upstreamConfigLine, "upstream-base-url: https://ntf-ai.app")
    }

    // MARK: Payload

    func testNothingAboutAServerGoesOutUntilTheUserTurnsItOn() throws {
        stubDirect(open: ["door"])
        save(Self.home, "door")
        sync()
        XCTAssertFalse(BridgeStubProtocol.sent.contains { $0.request.url?.host == "home.example" }, "no check before opt-in")
        XCTAssertEqual(Set(try lastBody().keys), ["device", "ntfy_sh_topics", "hashes"], "servers absent: unchanged, the 1.30 body")
    }

    func testOnlyAnonymouslyReadableTopicsAreSentWithoutCredentials() throws {
        stubDirect(open: ["door"])
        save(Self.home, "door")
        save(Self.home, "locked")
        save("https://ntfy-me.com", "own")
        optIn([Self.home])
        sync()
        let checks = BridgeStubProtocol.sent.filter { $0.request.url?.host == "home.example" }
        XCTAssertEqual(Set(checks.compactMap { $0.request.url?.absoluteString }),
                       ["https://home.example/door/auth", "https://home.example/locked/auth"])
        for check in checks {
            XCTAssertEqual(check.request.httpMethod ?? "GET", "GET")
            XCTAssertNil(check.request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(check.request.value(forHTTPHeaderField: "Cookie"))
        }
        let body = try lastBody()
        let servers = try XCTUnwrap(body["servers"] as? [[String: Any]])
        XCTAssertEqual(servers.count, 1)
        XCTAssertEqual(servers[0]["base_url"] as? String, Self.home)
        XCTAssertEqual(servers[0]["topics"] as? [String], ["door"])
        XCTAssertEqual(Set(body["hashes"] as? [String] ?? []), [sha("https://home.example/door"), sha("https://home.example/locked")])
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "locked", wakes: nil, fcmBound: true), .held(.directWatch(.needsLogin)))
    }

    func testTurningOffSendsAnEmptyListOnceThenLeavesTheFieldOut() throws {
        stubDirect(open: ["door"])
        save(Self.home, "door")
        optIn([Self.home])
        sync()
        XCTAssertEqual((try lastBody()["servers"] as? [[String: Any]])?.count, 1)
        optIn([])
        sync()
        XCTAssertEqual((try lastBody()["servers"] as? [Any])?.count, 0, "turned off: [] removes it")
        clock += 2 * 24 * 60 * 60
        sync()
        XCTAssertNil(try lastBody()["servers"], "once removed, absent again")
    }

    func testUnsubscribingRemovesTheServerAndItsOptIn() throws {
        stubDirect(open: ["door"])
        let row = save(Self.home, "door")
        optIn([Self.home])
        sync()
        _ = store.delete(subscription: row)
        sync()
        XCTAssertEqual((try lastBody()["servers"] as? [Any])?.count, 0)
        XCTAssertTrue(bridge.directServers.isEmpty, "adding the server again starts from off")
    }

    func testTurningTheBridgeOffRemovesDirectWatchesToo() throws {
        stubDirect(open: ["door"])
        save(Self.home, "door")
        optIn([Self.home])
        sync()
        bridge.setEnabled(false)
        sync()
        let body = try lastBody()
        XCTAssertEqual((body["servers"] as? [Any])?.count, 0)
        XCTAssertEqual(body["hashes"] as? [String], [])
    }

    func testOnlyASelfHostedInternetServerCanBeTurnedOn() {
        for server in ["https://ntfy.sh", "https://ntf-ai.app", "https://ntfy-me.com", "http://192.168.1.4", "https://nas.local"] {
            bridge.setDirectWatch(server, on: true)
            XCTAssertFalse(bridge.isDirectWatched(server), server)
        }
        XCTAssertEqual(DirectWatch.address("http://192.168.1.4:8080"), .localOnly)
        XCTAssertEqual(DirectWatch.address("https://home.example:8443/ntfy"), .watchable("https://home.example:8443/ntfy"))
    }

    func testDirectEntriesKeepTheOldSignatureAndParseBack() {
        let plain = BridgeWatchSet(ntfyShTopics: ["a"], hashes: ["h1"])
        XCTAssertEqual(plain.signature, "t:a|h:h1", "a 1.30 accepted list doesn't change meaning")
        let direct = BridgeWatchSet(ntfyShTopics: ["a"], hashes: ["h1"],
                                    servers: [.init(baseUrl: Self.home, topics: ["door"])])
        let hash = topicHash(baseUrl: Self.home, topic: "door")
        XCTAssertEqual(BridgeWatchSet.members(signature: direct.signature), ["t:a", "h:h1", "s:" + hash])
        XCTAssertEqual(direct.keeping(["h:h1"]).servers, [])
        XCTAssertEqual(direct.keeping(["s:" + hash]).servers, [.init(baseUrl: Self.home, topics: ["door"])])
    }

    // MARK: Status

    func testStatusSaysConnectedNeedsLoginAndUnreachable() throws {
        stubDirect(open: ["door", "cams"], status: #"""
            {"watching":2,"connected":true,"servers":[{"base_url":"https://home.example","state":"connected",
             "unwatchable":[{"topic":"cams","reason":"needs_login"}]}]}
            """#)
        save(Self.home, "door")
        save(Self.home, "cams")
        optIn([Self.home])
        sync()
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: nil, fcmBound: true), .held(.directWatchConnecting))
        readStatus()
        XCTAssertEqual(bridge.record.directStatus?[Self.home]?.state, "connected")
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: nil, fcmBound: true), .watched)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "cams", wakes: nil, fcmBound: true), .held(.directWatch(.needsLogin)))
        XCTAssertEqual(bridge.directWatchState(Self.home), NtfyShBridgeCopy.directConnected)
        // The refusal leaves the next list until a fresh anonymous 200.
        clock += 60
        sync()
        XCTAssertEqual((try lastBody()["servers"] as? [[String: Any]])?.first?["topics"] as? [String], ["door"])

        stubDirect(open: ["door"], status: #"{"watching":1,"connected":true,"servers":[{"base_url":"https://home.example","state":"unreachable"}]}"#)
        readStatus()
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: nil, fcmBound: true), .held(.directWatchUnreachable))
        XCTAssertTrue(NtfyShBridge.TopicHold.directWatchUnreachable.isServerWide)
    }

    func testAStatusWithoutServersIsAnOlderServer() {
        XCTAssertNil(NtfyShBridge.directStatus(nil))
        let parsed = NtfyShBridge.directStatus([("https://home.example/", "pending", [("a", "refused")])])
        XCTAssertEqual(parsed?[Self.home], DirectWatch.ServerStatus(state: "pending", unwatchable: ["a": "refused"]))
    }

    // MARK: Offer visibility

    func testTheOfferShowsOnlyUnderADiagnosedSelfHostedServer() {
        typealias G = NtfyShBridge.Report.Group
        let missed = [NtfyShBridge.Report.Held(topic: "t", hold: .checkMissed)]
        let weak = [NtfyShBridge.Report.Held(topic: "t", hold: .noForwardingConfirmed)]
        let panel = { (group: G, on: Bool) in NtfyShBridge.directWatchPanel(group: group, optedIn: on, appBaseUrl: "https://ntfy-me.com") }
        XCTAssertEqual(panel(G(server: Self.home, watching: 0, held: missed), false), .offer)
        XCTAssertEqual(panel(G(server: Self.home, watching: 0, held: weak), false), .offer)
        XCTAssertNil(panel(G(server: Self.home, watching: 2, held: []), false), "a working server gets no offer")
        XCTAssertNil(panel(G(server: Self.home, watching: 0, held: [.init(topic: "t", hold: .needsLogin)]), false))
        XCTAssertNil(panel(G(server: "https://ntfy.sh", watching: 0, held: missed), false))
        XCTAssertNil(panel(G(server: "https://ntfy-me.com", watching: 0, held: missed), false))
        XCTAssertNil(panel(G(server: "https://ntf-ai.app", watching: 0, held: missed), false))
        // Diagnosed at an address ntf-ai.app can't watch: the fix and the reason, no switch (review-131 F1).
        XCTAssertEqual(panel(G(server: "http://192.168.1.4", watching: 0, held: missed), false), .unavailable(.localOnly))
        XCTAssertEqual(panel(G(server: "https://my-ntfy.up.railway.app", watching: 0, held: missed), false), .unavailable(.unsupported))
        XCTAssertNil(panel(G(server: "http://192.168.1.4", watching: 2, held: []), false), "nothing under a working local server")
        XCTAssertEqual(panel(G(server: Self.home, watching: 2, held: []), true), .on)
    }

    func testTheOfferSaysWhoConnectsWhatItSeesAndKeeps() {
        let text = NtfyShBridgeCopy.disclosure("home.example")
        for phrase in ["ntf-ai.app connects to home.example", "public topics", "sees each message as it passes", "keeps none", "Off by default"] {
            XCTAssertTrue(text.contains(phrase), phrase)
        }
    }
}


/// 1.31 fix round 2 (device check g2 of build 67, ntfy.envs.net): the status screen's word for a
/// direct watch. Red on 6bd8de9.
extension NtfyShBridgeTests {
    private static let connectedStatus = #"""
        {"watching":1,"connected":true,"servers":[{"base_url":"https://home.example","state":"connected"}]}
        """#

    /// Turning it on reached "Connected" only after a status read nobody asked for: the row said
    /// "Connecting…" for 7 minutes while the watch was already waking the phone.
    func testTurningOnReachesConnectedWithoutTheUserActing() {
        stubDirect(open: ["door"], status: Self.connectedStatus)
        save(Self.home, "door")
        bridge.setDirectWatch(Self.home, on: true)
        waitUntil(5) { self.bridge.directWatchState(Self.home) == NtfyShBridgeCopy.directConnected }
        XCTAssertEqual(bridge.directWatchState(Self.home), NtfyShBridgeCopy.directConnected)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: nil, fcmBound: true), .watched,
                       "the server row counts the topic once the server says it listens")
    }

    /// Turning it off left the server reading "1 topic watched" with no diagnosis: the direct
    /// watch's own wake-ups (same hash) had been counted as the server forwarding.
    func testTurningOffBringsBackTheServersOwnDiagnosisAndTheOffer() throws {
        stubDirect(open: ["door"], status: Self.connectedStatus)
        save(Self.home, "door")
        sync()
        let wakes = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", network: false,
                                        now: { [unowned self] in self.clock }, stateDirectory: stateDirectory)
        let hash = topicHash(baseUrl: Self.home, topic: "door")
        let start = try XCTUnwrap(bridge.watchStart(hash: hash))
        clock += 3600
        let missed = [-300.0, -250, -200].enumerated().map { (id: "m\($0.offset)", time: clock.addingTimeInterval($0.element)) }
        XCTAssertEqual(wakes.messagesFoundByPoll(hash: hash, watchStart: start, messages: missed), 3)
        let before = bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true)
        XCTAssertEqual(before, .held(.noForwardingConfirmed))

        // On: ntf-ai.app's own wake-ups and the messages a poll finds say nothing about the server.
        optIn([Self.home])
        sync()
        wakes.recordWake(hash: hash)
        clock += 300
        wakes.messagesFoundByPoll(hash: hash, watchStart: start, messages: [(id: "d1", time: clock.addingTimeInterval(-200))])
        wakes.recordWake(hash: hash)

        // Off, and the server confirmed the removal: the diagnosis from before, and the offer back.
        optIn([])
        sync()
        XCTAssertEqual((try lastBody()["servers"] as? [Any])?.count, 0)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true), before)
        let group = try XCTUnwrap(bridge.report(wakes: wakes).groups.first { $0.server == Self.home })
        XCTAssertEqual(group.watching, 0, "the server row says no topics watched yet, as before the offer")
        XCTAssertEqual(NtfyShBridge.directWatchPanel(group: group, optedIn: false, appBaseUrl: "https://ntfy-me.com"), .offer)

        // A wake-up now is the server's own forward again, and clears it.
        wakes.recordWake(hash: hash)
        XCTAssertEqual(bridge.topicState(baseUrl: Self.home, topic: "door", wakes: wakes, fcmBound: true), .watched)
    }
}

/// The follow-up reads behind the fix above: how long they go on, and what stops them.
extension NtfyShBridgeTests {
    private func statusReads() -> Int {
        BridgeStubProtocol.sent.filter { $0.request.httpMethod == "GET" && $0.request.url?.path == "/v1/ntfai/watch" }.count
    }

    func testAPendingWatchIsReadAgainUntilTheServerSaysConnected() {
        var answers = ["pending", "pending", "connected"]
        stubDirect(open: ["door"])
        let direct = BridgeStubProtocol.reply
        BridgeStubProtocol.reply = { request in
            guard request.httpMethod == "GET", request.url?.path == "/v1/ntfai/watch" else { return direct(request) }
            let state = answers.count > 1 ? answers.removeFirst() : answers[0]
            return .success((200, [:], #"{"watching":1,"connected":true,"servers":[{"base_url":"https://home.example","state":"\#(state)"}]}"#))
        }
        bridge.directFollowDelays = [0.05, 0.05, 0.05, 0.05, 0.05]
        save(Self.home, "door")
        bridge.setDirectWatch(Self.home, on: true)
        waitUntil(5) { self.bridge.directWatchState(Self.home) == NtfyShBridgeCopy.directConnected }
        XCTAssertEqual(bridge.directWatchState(Self.home), NtfyShBridgeCopy.directConnected)
        XCTAssertFalse(bridge.directStatusUnsettled)
        let reads = statusReads()
        XCTAssertEqual(reads, 3, "two pending answers, then connected")
        waitUntil(0.5) { false }
        XCTAssertEqual(statusReads(), reads, "settled: no more reads")
    }

    func testFollowUpReadsAreBoundedAndStopWhenTheScreenLeaves() {
        stubDirect(open: ["door"], status: #"{"watching":1,"connected":true,"servers":[{"base_url":"https://home.example","state":"pending"}]}"#)
        bridge.directFollowDelays = [0.05, 0.05]
        save(Self.home, "door")
        bridge.setDirectWatch(Self.home, on: true)
        waitUntil(3) { self.statusReads() >= 3 }
        waitUntil(0.5) { false }
        XCTAssertEqual(statusReads(), 3, "one read, then one per delay, then it stops")
        XCTAssertTrue(bridge.directStatusUnsettled)
        XCTAssertEqual(bridge.directWatchState(Self.home), NtfyShBridgeCopy.directConnecting)

        bridge.directFollowDelays = [0.2, 0.2]
        bridge.followDirectStatus()
        waitUntil(2) { self.statusReads() >= 4 }
        bridge.cancelStatus()
        waitUntil(0.8) { false }
        XCTAssertEqual(statusReads(), 4, "cancelled with the screen: no further read")
    }

    func testNothingToFollowWithoutADirectWatch() {
        stubDirect(open: ["door"], status: Self.connectedStatus)
        save(Self.home, "door")
        sync()
        XCTAssertFalse(bridge.directStatusUnsettled, "not opted in")
        optIn([Self.home])
        sync()
        XCTAssertTrue(bridge.directStatusUnsettled, "accepted, no status read for it yet")
        readStatus()
        XCTAssertFalse(bridge.directStatusUnsettled)
        bridge.setEnabled(false)
        XCTAssertFalse(bridge.directStatusUnsettled, "bridge off")
    }

    /// Back in the app with a direct watch the last read doesn't settle: read again.
    func testReturningToTheAppReadsAgainWhenTheDirectWatchIsUnsettled() {
        typealias Rows = NotificationStatusView
        XCTAssertEqual(Rows.onActive(status: .connected(watching: 1), visible: true, enabled: true), .none)
        XCTAssertEqual(Rows.onActive(status: .connected(watching: 1), visible: true, enabled: true, stale: true), .read)
        XCTAssertEqual(Rows.onActive(status: .waiting(until: clock), visible: true, enabled: true, stale: true), .reschedule)
        XCTAssertEqual(Rows.onActive(status: .connected(watching: 1), visible: false, enabled: true, stale: true), .none)
    }
}

extension NtfyShBridgeTests {
    /// The wake-up check tests the upstream route; a server ntf-ai.app watches directly doesn't use it.
    func testDirectlyWatchedServersLeaveTheWakeupCheckList() {
        XCTAssertTrue(NotificationStatusView.offersWakeupCheck(baseUrl: Self.home))
        XCTAssertTrue(NotificationStatusView.offersWakeupCheck(baseUrl: Self.home, directWatched: ["https://other.example.org"]))
        XCTAssertFalse(NotificationStatusView.offersWakeupCheck(baseUrl: Self.home, directWatched: [normalizeBaseUrl(Self.home)]))
        XCTAssertFalse(NotificationStatusView.offersWakeupCheck(baseUrl: Self.home + "/", directWatched: [normalizeBaseUrl(Self.home)]),
                       "the same server however the row stores it")
    }

    /// The server header counts topics; it must not read as "watching nothing" beside "Watched by".
    func testTheServerHeaderSaysWhatItCounts() {
        XCTAssertEqual(NtfyShBridgeCopy.watching(0), "No topics watched yet")
        XCTAssertEqual(NtfyShBridgeCopy.watching(1), "1 topic watched")
        XCTAssertEqual(NtfyShBridgeCopy.watching(3), "3 topics watched")
    }
}

/// Not a test: seeds the installed app's real store and shared bridge state for the 1.31 screen
/// captures (`NavigationPilotUITests.testCaptureDirectWatch131`). Runs only with
/// `TEST_RUNNER_NTFY_131_SEED=1`; skipped in every ordinary run. The seed also writes a server
/// pause, so the captured app makes no request to the app's server or ntfy.sh.
final class DirectWatchCaptureSeed: XCTestCase {
    func testSeedDirectWatchCaptureFixture() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NTFY_131_SEED"] == "1", "capture fixture only")
        let now = Date()
        let start = now.addingTimeInterval(-3 * 60 * 60)
        let offer = "https://home.example.net", on = "https://nas.example.org"
        let lab = "https://lab.example.com", pi = "https://pi.example.io"
        // Fix round 3: a server that works (never listed in Settings > Servers), and one diagnosed
        // at an address the app's server refuses (the fix and "can't connect", no offer).
        let works = "https://works.example.com", railway = "https://my-ntfy.up.railway.app"
        let store = Store()
        for row in store.getSubscriptions() ?? [] { _ = store.delete(subscription: row) }
        for (server, topic) in [("https://ntfy.sh", "news-q7x"), (offer, "alerts"), (offer, "backups"),
                                (on, "door"), (on, "cams"), (lab, "sensors"), (pi, "temp"), ("https://ntfy-me.com", "own-q7x"),
                                (works, "status"), (railway, "jobs")] {
            store.setFcmSubscribed(store.saveSubscription(baseUrl: server, topic: topic), true)
        }
        let defaults = NtfyShBridge.defaults
        defaults.set(true, forKey: NtfyShBridge.enabledKey)
        defaults.set([on, lab, pi], forKey: DirectWatch.settingKey)
        defaults.set("0123456789abcdef0123456789abcdef", forKey: NtfyShBridge.deviceIdKey)
        let bridge = NtfyShBridge(store: store, defaults: defaults, network: false)
        let directory = SharedStateFile<BridgeRecord>.sharedDirectory
        // A server pause far ahead: no registration, renewal or status read goes out.
        _ = NtfyMeHostCooldown.file(.at(directory, NtfyShBridge.lockName)).update { value in
            value = NtfyMeHostCooldown(serverNotBefore: now.addingTimeInterval(7 * 24 * 60 * 60), clientNotBefore: nil, failures: 0)
            return (true, ())
        }
        _ = bridge.accessFile.update { ledger in
            var next = NtfyShAccessLedger()
            next.answers["news-q7x"] = NtfyShAccess(state: .open, checked: now)
            for (server, topic) in [(on, "door"), (on, "cams"), (lab, "sensors"), (pi, "temp")] {
                next.answers[DirectWatch.accessKey(server: server, topic: topic)] = NtfyShAccess(state: .open, checked: now)
            }
            next.probeNotBefore = now.addingTimeInterval(7 * 24 * 60 * 60)
            ledger = next
            return (true, ())
        }
        let set = try XCTUnwrap(bridge.readSubscribedSet())
        XCTAssertEqual(set.servers.map(\.baseUrl), [lab, on, pi])
        var record = BridgeRecord()
        record.device = "0123456789abcdef0123456789abcdef"
        record.lastAttempt = now; record.lastSuccess = now; record.lastOutcome = .ok; record.lastHTTPStatus = 200
        record.acceptedSignature = set.signature
        record.revision = 1; record.acceptedRevision = 1
        record.mayHaveEntries = true
        record.expires = now.addingTimeInterval(30 * 24 * 60 * 60)
        record.watching = set.ntfyShTopics.count + set.hashes.count
        record.watchStarts = Dictionary(uniqueKeysWithValues: set.hashes.map { ("h:" + $0, start) })
        record.statusConnected = true; record.statusAt = now; record.statusRevision = 1
        record.directStatus = [on: .init(state: "connected", unwatchable: ["cams": "needs_login"]),
                               lab: .init(state: "unreachable", unwatchable: [:])]
        _ = bridge.recordFile.update { value in value = record; return (true, ()) }
        // home.example.net: the last "Check again" missed (alerts), weak misses (backups).
        var missed = SelfHostedWakeCheck.Entry(); missed.misses = 1; missed.watchedSince = start
        var weak = SelfHostedWakeCheck.Entry(); weak.weakMisses = 3; weak.watchedSince = start
        _ = SharedStateFile<[String: SelfHostedWakeCheck.Entry]>(name: SelfHostedWakeCheck.fileName).update { value in
            value = [topicHash(baseUrl: offer, topic: "alerts"): missed, topicHash(baseUrl: offer, topic: "backups"): weak,
                     topicHash(baseUrl: railway, topic: "jobs"): weak]
            return (true, ())
        }
        let check = NtfyShBridge(store: store, defaults: defaults, network: false)
        XCTAssertEqual(check.topicState(baseUrl: on, topic: "door", fcmBound: true), .watched)
        XCTAssertEqual(check.topicState(baseUrl: on, topic: "cams", fcmBound: true), .held(.directWatch(.needsLogin)))
        XCTAssertEqual(check.topicState(baseUrl: lab, topic: "sensors", fcmBound: true), .held(.directWatchUnreachable))
        XCTAssertEqual(check.topicState(baseUrl: pi, topic: "temp", fcmBound: true), .held(.directWatchConnecting))
        XCTAssertEqual(check.topicState(baseUrl: offer, topic: "backups", fcmBound: true), .held(.noForwardingConfirmed))
        XCTAssertEqual(check.topicState(baseUrl: works, topic: "status", fcmBound: true), .watched)
        XCTAssertEqual(check.topicState(baseUrl: railway, topic: "jobs", fcmBound: true), .held(.noForwardingConfirmed))
    }
}


/// 1.31 fix round 3 (review-131): the address rule matches the server's, a refusal costs only the
/// direct part, Settings is no advert, and a stale direct topic is rechecked in place.
extension NtfyShBridgeTests {
    private static let home3 = "https://home.example"

    /// F1. Every address in `local` and `refused` is refused by the server's `ntfyMeDirectValidBase`
    /// (checked by running the Go function on this table: app-STATE "1.31 fix round 3"), and most
    /// passed the app's old rule: one in the list made the whole watch POST a 400. `fine` is what it accepts.
    func testTheAppOffersNoAddressTheServerRefuses() {
        let local = ["http://100.101.4.7:8080", "http://100.127.255.1", "http://127.0.0.2", "http://[::1]:8080",
                     "http://[fd7a:115c:a1e0::1]", "http://[fe80::1]", "https://nas.home.arpa", "https://box.internal",
                     "http://printer.localhost"]
        for server in local { XCTAssertEqual(DirectWatch.address(server), .localOnly, server) }
        let refused = [
            // Host suffixes the server blocks.
            "https://my-ntfy.up.railway.app", "https://railway.app", "https://push.ntfy.sh", "https://a.ntfy-me.com",
            "https://b.ntf-ai.app", "https://x.notf.app", "https://getnotf.com", "https://ntfai.app",
            // Special-use IPv4 ranges.
            "http://0.1.2.3", "http://192.0.0.8", "http://192.0.2.10", "http://198.18.0.1", "http://198.19.255.1",
            "http://198.51.100.7", "http://203.0.113.9", "http://240.0.0.1", "http://192.88.99.1", "http://168.63.129.16",
            "http://224.0.0.1",
            // IPv6 outside 2000::/3 or in its special blocks.
            "http://[2001:db8::1]", "http://[2001::1]", "http://[2001:1ff::1]", "http://[2002::1]", "http://[3fff::1]",
            "http://[100::1]", "http://[2001:DB8::1]",
            // Shapes Go's round trip or the server's checks refuse.
            "https://home.example.", "https://h\u{00e9}.example", "https://home.example:08080", "https://home.example:",
            "https://home.example/a/../b", "https://home.example/./b",
            "https://home.example/" + String(repeating: "a", count: 520), "https://1.2.3", "https://01.2.3.4",
            "https://-bad.example", "https://exa_mple.com", "https://home.example:80800", "https://home.example:1023",
        ]
        for server in refused {
            XCTAssertEqual(DirectWatch.address(server), .unsupported, server)
            bridge.setDirectWatch(server, on: true)
            XCTAssertFalse(bridge.isDirectWatched(server), server)
        }
        let fine = ["https://home.example", "http://home.example:8080", "https://home.example:443/ntfy/v1",
                    "http://93.184.216.34", "http://[2606:4700::1111]:8080", "https://my-ntfy.example.app",
                    "https://railway-app.example.com", "http://100.128.0.1", "https://xn--hm-wka.example",
                    "http://[2001:200::1]", "http://[3fff:1000::1]", "http://[::ffff:93.184.216.34]", "https://home.example/a!b"]
        for server in fine { XCTAssertEqual(DirectWatch.address(server), .watchable(server), server) }
        // Stricter than the server on purpose: a percent escape in the path it would take is held as unsupported.
        XCTAssertEqual(DirectWatch.address("https://home.example/a%20b"), .unsupported)
        XCTAssertEqual(DirectWatch.address("https://ntfy.sh"), .notSelfHosted)
    }

    /// F1, defence in depth: a 400 naming the servers cost the device every registration (ntfy.sh
    /// names and hashes too), and every later sync sent the same body. Now only the server it
    /// added loses its direct watch, the rest goes again at once, and the server reads "can't be
    /// watched" instead of offering a switch.
    func testARefusedServerCostsOnlyItsOwnDirectWatch() throws {
        BridgeStubProtocol.reply = { request in
            let path = request.url?.path ?? ""
            if request.url?.host == "home.example", path.hasSuffix("/auth") { return .success((200, [:], #"{"success":true}"#)) }
            if request.httpMethod == "POST", let body = BridgeStubProtocol.sent.last?.body,
               let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any], (json["servers"] as? [Any])?.isEmpty == false {
                return .success((400, [:], #"{"code":40000,"http":400,"error":"set base_url to a public http or https URL with a lowercase host"}"#))
            }
            return .success((200, [:], #"{"watching":2,"expires":1900000000}"#))
        }
        save(Self.home3, "door")
        save("https://ntfy.sh", "alerts")
        optIn3([Self.home3])
        sync()
        waitUntil(5) { self.bridge.record.lastOutcome == .ok }
        let sent = posts3()
        XCTAssertEqual(sent.count, 2, "the refused list, then the same list without the direct part, once")
        XCTAssertNotNil(sent.first?["servers"])
        XCTAssertNil(sent.last?["servers"], "absent: nothing direct was ever installed")
        XCTAssertEqual(sent.last?["ntfy_sh_topics"] as? [String], ["alerts"])
        XCTAssertEqual(bridge.record.lastOutcome, .ok)
        let accepted = BridgeWatchSet.members(signature: bridge.record.acceptedSignature)
        XCTAssertTrue(accepted.contains("t:alerts"))
        XCTAssertTrue(accepted.contains("h:" + topicHash(baseUrl: Self.home3, topic: "door")), "its hash still registers")
        XCTAssertFalse(bridge.isDirectWatched(Self.home3))
        XCTAssertEqual(bridge.directAddress(Self.home3), .unsupported)
        bridge.setDirectWatch(Self.home3, on: true)
        XCTAssertFalse(bridge.isDirectWatched(Self.home3), "no switch for a refused address")
        let group = NtfyShBridge.Report.Group(server: Self.home3, watching: 0, held: [.init(topic: "door", hold: .checkMissed)])
        XCTAssertEqual(NtfyShBridge.directWatchPanel(group: group, optedIn: false, address: bridge.directAddress(Self.home3),
                                                     appBaseUrl: "https://ntfy-me.com"), .unavailable(.unsupported))
        // A later sync sends the good list, not the refused one.
        clock += 2 * 24 * 60 * 60
        sync()
        XCTAssertNil(try lastBody()["servers"])
        XCTAssertEqual(posts3().count, 3)
        // Another build may agree with the server again.
        XCTAssertTrue(DirectWatch.refused(defaults, build: "another build").isEmpty)
    }

    /// F1: a server accepted before stays watched when a newly added one is refused.
    func testOnlyTheNewlyAddedServerIsRefused() {
        let other = "https://other.example"
        let accepted: Set<String> = ["s:" + topicHash(baseUrl: other, topic: "a")]
        optIn3([Self.home3, other])
        let sent = BridgeWatchSet(ntfyShTopics: [], hashes: [], servers: [.init(baseUrl: other, topics: ["a"]),
                                                                           .init(baseUrl: Self.home3, topics: ["door"])])
        XCTAssertTrue(bridge.refuseDirectServers(sent: sent, accepted: accepted))
        XCTAssertEqual(DirectWatch.refused(defaults), [Self.home3])
        XCTAssertEqual(DirectWatch.servers(defaults), [other])
    }

    /// F4. A watched direct topic whose 200 passed 36 hours went out removed, then came back
    /// after its recheck: two lists, and a gap where its wakes were lost.
    func testAStaleDirectTopicIsRecheckedInPlace() throws {
        stubDirect3(open: ["door"])
        save(Self.home3, "door")
        optIn3([Self.home3])
        sync()
        let door = "s:" + topicHash(baseUrl: Self.home3, topic: "door")
        XCTAssertTrue(BridgeWatchSet.members(signature: bridge.record.acceptedSignature).contains(door))
        let before = posts3().count
        clock += 37 * 60 * 60
        sync()
        for body in posts3().dropFirst(before) {
            let topics = (body["servers"] as? [[String: Any]])?.first?["topics"] as? [String]
            XCTAssertEqual(topics, ["door"], "never sent without it while it is rechecked")
        }
        XCTAssertTrue(BridgeWatchSet.members(signature: bridge.record.acceptedSignature).contains(door))
    }

    private func optIn3(_ servers: [String]) { defaults.set(servers, forKey: DirectWatch.settingKey) }

    private func posts3() -> [[String: Any]] {
        BridgeStubProtocol.sent.filter { $0.request.httpMethod == "POST" }.compactMap {
            $0.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    private func stubDirect3(open: Set<String>) {
        BridgeStubProtocol.reply = { request in
            let path = request.url?.path ?? ""
            if request.url?.host == "home.example", path.hasSuffix("/auth") {
                let topic = path.dropLast(5).split(separator: "/").last.map(String.init) ?? ""
                return .success((open.contains(topic) ? 200 : 401, [:], open.contains(topic) ? #"{"success":true}"# : "{}"))
            }
            return .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
    }
}

// MARK: - 1.32 (brief-bridge.md): the ledger, and "Open the app to load it" with the app open

extension NtfyShBridgeTests {
    /// Red on 1661df2 (followups-1301 F4): the check's answer came back, its write failed (the
    /// ledger lock was busy), and the round ended with no state signal, so an open status or
    /// topic-details row kept saying "Checking" until something else changed.
    func testACheckWhoseAnswerCantBeSavedStillSignalsItsEnd() {
        credentialed("t1_q7x")
        let lockPath = bridge.lock.path
        var release: DispatchSemaphore?
        var answering = false
        BridgeStubProtocol.reply = { [unowned self] request in
            guard request.url?.path.hasSuffix("/auth") == true else { return .success((200, [:], #"{"watching":1,"expires":1900000000}"#)) }
            // Another process takes the lock while the GET is out: the answer can't be written.
            release = self.holdLock(lockPath)
            // Signals from before the answer (the mark, the request going out) land first.
            DispatchQueue.main.sync { answering = true }
            return .success((200, [:], #"{"success":true}"#))
        }
        var postsAfterAnswer = 0
        let token = NotificationCenter.default.addObserver(forName: .ntfyShBridgeStateChanged, object: nil, queue: nil) { _ in
            if answering { postsAfterAnswer += 1 }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let done = expectation(description: "sync")
        bridge.sync(reason: "check") { done.fulfill() }
        wait(for: [done], timeout: 10)
        release?.signal()
        spin(0.3)
        XCTAssertNotNil(release, "the check went out")
        XCTAssertFalse(bridge.isCheckIssued("t1_q7x"))
        XCTAssertGreaterThan(postsAfterAnswer, 0, "the end of the check is signalled even when its answer can't be saved")
    }
}

extension NotificationServiceExpiryTests {
    private func pollRequest(_ pollId: String, hash: String) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "ntfy"
        content.body = "New message"
        var wake = Message(id: "wake_q7x", time: Int64(Date().timeIntervalSince1970), event: "poll_request", topic: hash)
        wake.pollId = pollId
        content.userInfo = wake.toUserInfo()
        return UNNotificationRequest(identifier: "wake_q7x", content: content, trigger: nil)
    }

    func testBridgeMarkerChangesOnlyWakeCreditInTheExtension() throws {
        let base = "https://home.example"
        let topic = "door-" + UUID().uuidString
        let hash = topicHash(baseUrl: base, topic: topic)
        let wakes = SelfHostedWakeCheck.shared
        defer { wakes.forget(hash: hash) }
        let store = Store(inMemory: true)
        _ = store.saveSubscription(baseUrl: base, topic: topic)

        for marked in [true, false] {
            let id = marked ? "bridge_q7x" : "server_q7x"
            let request = pollRequest(id, hash: hash)
            let content = try XCTUnwrap(request.content.mutableCopy() as? UNMutableNotificationContent)
            if marked { content.userInfo["bridge"] = "1" }
            let service = NotificationService()
            service.makeStore = { store }
            service.fetchSingleMessage = { _, _, pollID, _, _, done in
                XCTAssertEqual(pollID, id)
                done(nil, URLError(.networkConnectionLost))
                return nil
            }
            let delivered = expectation(description: id)
            service.didReceive(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { output in
                XCTAssertEqual(output.body, DeliveryHealthCopy.fetchFailure(topic: topic))
                delivered.fulfill()
            }
            wait(for: [delivered], timeout: 10)
            let entry = try XCTUnwrap(wakes.entry(hash: hash))
            XCTAssertNotNil(entry.lastWake)
            XCTAssertEqual(entry.lastServerWake, marked ? nil : entry.lastWake)
            withExtendedLifetime(service) {}
        }
    }

    /// Red on 1661df2 (brief-bridge item 3): during setup with the app open, the test message the
    /// app had already saved (its own poll after the publish) still came up as "New message on
    /// <topic>. Open the app to load it." whenever the extension's own read of it failed.
    func testAFailedReadShowsTheMessageTheAppAlreadyHas() {
        let store = Store(inMemory: true)
        let baseUrl = "https://ntfy.sh"
        let sub = store.saveSubscription(baseUrl: baseUrl, topic: "welcome_q7x")
        var saved = Message(id: "test_q7x", time: Int64(Date().timeIntervalSince1970), event: "message", topic: "welcome_q7x",
                            message: "This is a test notification")
        saved.title = "notif test"
        _ = store.save(notificationsFromMessages: [saved], withSubscription: sub)
        let service = NotificationService(); service.makeStore = { store }
        // Every read fails as it did on the device: a network error.
        service.fetchSingleMessage = { _, _, _, _, _, done in done(nil, URLError(.networkConnectionLost)); return nil }
        let delivered = expectation(description: "handoff")
        var output: UNNotificationContent?
        service.didReceive(pollRequest("test_q7x", hash: topicHash(baseUrl: baseUrl, topic: "welcome_q7x"))) { output = $0; delivered.fulfill() }
        wait(for: [delivered], timeout: 10)
        XCTAssertEqual(output?.body, "This is a test notification")
        XCTAssertEqual(output?.title, "notif test")
        XCTAssertNotEqual(output?.body, DeliveryHealthCopy.fetchFailure(topic: "welcome_q7x"))
        withExtendedLifetime(service) {}
    }

    /// ntfy#2275: every server called http://192.168.1.10 with a topic "alerts" shares one wake-up
    /// address, so a stranger's messages rang this phone all night.
    func testAWakeForAMessageTheHomeServerNeverHadIsSilentOnceItIsKnownToKeepMessages() {
        let store = Store(inMemory: true)
        let suite = UserDefaults(suiteName: Store.appGroup) ?? .standard
        defer { suite.removeObject(forKey: StrangersWake.serversKey) }
        suite.removeObject(forKey: StrangersWake.serversKey)
        func wake(_ base: String, _ id: String, _ answer: @escaping (String) -> (Message?, Error?)) -> (UNNotificationContent?, swept: String?) {
            let service = NotificationService(); service.makeStore = { store }
            var swept: String?, output: UNNotificationContent?
            service.sweepStrangersWakes = { topic, _ in swept = topic }
            service.fetchSingleMessage = { _, _, id, _, _, done in let (message, error) = answer(id); done(message, error); return nil }
            let delivered = expectation(description: id)
            service.didReceive(pollRequest(id, hash: topicHash(baseUrl: base, topic: "alerts"))) { output = $0; delivered.fulfill() }
            wait(for: [delivered], timeout: 15)
            withExtendedLifetime(service) {}
            return (output, swept)
        }
        let home = "http://192.168.1.10", named = "https://ntfy.example.com"
        for base in [home, named] { _ = store.saveSubscription(baseUrl: base, topic: "alerts") }
        let absent: (String) -> (Message?, Error?) = { _ in (nil, PollMissingResult()) }

        let first = wake(home, "never_stored_q7x", absent)
        XCTAssertNotNil(first.0?.sound, "a server that keeps no messages: this is the only sign one came")
        XCTAssertNil(first.swept)
        for base in [home, named] {
            XCTAssertEqual(wake(base, "own_q7x", { id in
                (Message(id: id, time: Int64(Date().timeIntervalSince1970), event: "message", topic: "alerts", message: "Mine"), nil)
            }).0?.body, "Mine")
        }
        let stranger = wake(home, "stranger_q7x", absent)
        XCTAssertNil(stranger.0?.sound)
        XCTAssertEqual(stranger.0?.interruptionLevel, .passive)
        XCTAssertEqual(stranger.0?.body, StrangersWake.body(server: "192.168.1.10"))
        XCTAssertEqual(stranger.swept, "alerts")
        XCTAssertNotNil(wake(named, "expired_q7x", absent).0?.sound, "nobody else has a public name, so the message was theirs")
        XCTAssertNotNil(wake(home, "offline_q7x", { _ in (nil, URLError(.timedOut)) }).0?.sound, "no answer says nothing")
    }

    func testOnlyEarlierStrangersWakesOfTheSameTopicAreSwept() {
        func request(_ id: String, topic: String, marked: Bool) -> UNNotificationRequest {
            let content = UNMutableNotificationContent()
            content.userInfo["topic"] = topic
            if marked { StrangersWake.apply(to: content, server: "home") }
            return UNNotificationRequest(identifier: id, content: content, trigger: nil)
        }
        let listed = [request("old", topic: "alerts", marked: true), request("mine", topic: "alerts", marked: false),
                      request("other", topic: "door", marked: true), request("now", topic: "alerts", marked: true)]
        XCTAssertEqual(StrangersWake.identifiers(in: listed, topic: "alerts", keeping: "now"), ["old"])
    }

    /// The fallback stays for a message this device doesn't have.
    func testAFailedReadOfAMessageNobodyHasStillSaysOpenTheApp() {
        let store = Store(inMemory: true)
        let baseUrl = "https://ntfy.sh"
        _ = store.saveSubscription(baseUrl: baseUrl, topic: "welcome_q7x")
        let service = NotificationService(); service.makeStore = { store }
        service.fetchSingleMessage = { _, _, _, _, _, done in done(nil, URLError(.networkConnectionLost)); return nil }
        let delivered = expectation(description: "handoff")
        var output: UNNotificationContent?
        service.didReceive(pollRequest("absent_q7x", hash: topicHash(baseUrl: baseUrl, topic: "welcome_q7x"))) { output = $0; delivered.fulfill() }
        wait(for: [delivered], timeout: 10)
        XCTAssertEqual(output?.body, DeliveryHealthCopy.fetchFailure(topic: "welcome_q7x"))
        withExtendedLifetime(service) {}
    }
}

extension SelfHostedWakeCheckTests {
    /// Red on 1661df2 (followups-1301 F5): a check planned under a tap whose 24 hours ran out, then
    /// tapped again before dispatch, went out under the new tap, and its conclusive answer cleared
    /// only taps from before it was planned, so the new tap stayed armed and the row kept saying so.
    func testARetapBeforeDispatchIsConsumedByTheAnswer() {
        let hash = garageHash
        var retap: (() -> Void)?
        check = SelfHostedWakeCheck(defaults: defaults, relayBaseUrl: "https://ntfy-me.com", read: { [unowned self] request, done in
            self.sent.append(request)
            done(Data(#"{"relayed":true,"relayed_at":1800000000,"window_seconds":120}"#.utf8),
                 HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil), nil)
        }, schedule: { [unowned self] delay, work in
            self.clock = self.clock.addingTimeInterval(delay); retap?(); retap = nil; work()
        }, now: { [unowned self] in self.clock }, stateDirectory: dir)
        check.arm(hash: hash)
        clock += SelfHostedWakeCheck.armLifetime - 3
        retap = { [unowned self] in self.check.arm(hash: hash) }
        var verdict: SelfHostedWakeCheck.Verdict?
        check.messageArrivedByPoll(baseUrl: base, topic: "garage", messageTime: clock.addingTimeInterval(-2),
                                   watch: { .distantPast }, evidence: { true }) { verdict = $0 }
        XCTAssertEqual(sent.count, 1, "the new tap authorizes the request")
        XCTAssertNotNil(verdict)
        XCTAssertFalse(check.isArmed(hash: hash), "the answer consumes the tap it went out under")
    }

    /// Red on 1661df2 (followups-1301 F5): a poll that saw no watch, delayed until a new watch had
    /// recorded evidence, cleared that evidence. (The `observedAt` argument is new; the behaviour
    /// pinned is the old unconditional reset.)
    func testALateNoWatchObserverKeepsANewerWatchsEvidence() {
        let observed = clock
        clock += 3600
        let newWatch = observed.addingTimeInterval(600)
        let three = messages(agedSeconds: [1800, 1200, 600]).map { ($0.id, Date(timeIntervalSince1970: TimeInterval($0.time))) }
        XCTAssertEqual(check.messagesFoundByPoll(hash: garageHash, watchStart: newWatch, messages: three), 3)
        XCTAssertEqual(check.entry(hash: garageHash)?.watchedSince, newWatch)
        check.notWatched(hash: garageHash, observedAt: observed)
        XCTAssertEqual(check.entry(hash: garageHash)?.watchedSince, newWatch, "the late observer saw an older state")
        check.notWatched(hash: garageHash, observedAt: clock)
        XCTAssertNil(check.entry(hash: garageHash)?.watchedSince, "an observer after the watch began still resets it")
    }
}

extension NtfyShBridgeTests {
    /// Red on 1661df2 (followups-1301 E4, second bullet): a registration whose reply was lost could
    /// still be applied by the server after a later list that left its names out, and the later
    /// 200 cleared everything pending, so nothing ever removed them. They stay pending for one
    /// more list, which goes out and then clears them.
    func testALaterListDoesNotForgetWhatALostRegistrationMayStillAdd() throws {
        save("https://ntfy.sh", "a")
        sync()
        let b = save("https://ntfy.sh", "b")
        BridgeStubProtocol.reply = { _ in .success((500, [:], "")) }
        sync()
        XCTAssertEqual(bridge.currentRecord.unconfirmed, ["t:b"])
        XCTAssertTrue(store.delete(subscription: b))
        BridgeStubProtocol.reply = { request in
            request.url?.path.hasSuffix("/auth") == true
                ? .success((200, [:], #"{"success":true}"#))
                : .success((200, [:], #"{"watching":1,"expires":1900000000}"#))
        }
        clock += 3601
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a"])
        XCTAssertEqual(bridge.currentRecord.unconfirmed, ["t:b"], "the lost one may still land after this")
        XCTAssertEqual(bridge.report(wakes: nil).removing, 1)
        clock += 3601
        let before = watchPosts
        sync()
        XCTAssertEqual(watchPosts, before + 1, "one more list goes out")
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["a"])
        XCTAssertNil(bridge.currentRecord.unconfirmed)
        XCTAssertEqual(bridge.report(wakes: nil).removing, 0)
    }
}

private final class BridgeAuditStubProtocol: URLProtocol {
    enum Action {
        case response(Int, [String: String], String)
        case redirect(Int, URL)
    }
    struct Sent { let request: URLRequest; let body: Data? }
    private static let lock = NSLock()
    static var sent: [Sent] = []
    static var handler: (URLRequest) -> Action = { _ in
        .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
    }

    static func reset(_ handler: @escaping (URLRequest) -> Action) {
        lock.lock()
        sent = []
        self.handler = handler
        lock.unlock()
    }

    static func snapshot() -> [Sent] {
        lock.lock(); defer { lock.unlock() }
        return sent
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var stopped = false
    private let stopLock = NSLock()

    override func startLoading() {
        let body = request.httpBody ?? Self.read(request.httpBodyStream)
        Self.lock.lock()
        Self.sent.append(Sent(request: request, body: body))
        let action = Self.handler(request)
        Self.lock.unlock()

        switch action {
        case .response(let status, let headers, let text):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .redirect(let status, let location):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Location": location.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: location), redirectResponse: response)
            // When the session/task delegate refuses the redirect, URLSession does not call stopLoading();
            // deliver the 3xx response and finish so the task completes with the redirect status.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                self.stopLock.lock()
                let isStopped = self.stopped
                self.stopLock.unlock()
                guard !isStopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        stopLock.lock()
        stopped = true
        stopLock.unlock()
    }

    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class NtfyShBridgeProbeAuditTests: XCTestCase {
    private var store: Store!
    private var defaults: UserDefaults!
    private var suite = ""
    private var stateDirectory: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        suite = "NtfyShBridgeProbeAuditTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        stateDirectory = BridgeTestState.directory()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: stateDirectory)
        super.tearDown()
    }

    private func makeBridge() -> NtfyShBridge {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BridgeAuditStubProtocol.self]
        return NtfyShBridge(
            store: store,
            defaults: defaults,
            session: URLSession(configuration: config),
            appBaseUrl: "https://ntfy-me.com",
            now: { [unowned self] in self.clock },
            stateDirectory: stateDirectory
        )
    }

    private func sync(_ bridge: NtfyShBridge, reason: String = "test") {
        let done = expectation(description: reason)
        bridge.sync(reason: reason) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testHtml200OnAuthProbeDoesNotMarkTopicOpenOrLeakTopicName() throws {
        _ = store.saveUser(baseUrl: "https://ntfy.sh", username: "alice", password: "secret")
        let row = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "private-topic")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { request in
            if request.url?.path == "/private-topic/auth" {
                return .response(200, ["Content-Type": "text/html"], "<html><body>Captive Portal Login</body></html>")
            }
            return .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }

        let bridge = makeBridge()
        sync(bridge)

        let watchPosts = BridgeAuditStubProtocol.snapshot().filter { $0.request.url?.path == "/v1/ntfai/watch" }
        for post in watchPosts {
            if let body = post.body, let text = String(data: body, encoding: .utf8) {
                XCTAssertFalse(text.contains("private-topic"), "HTML 200 on /auth must not leak private-topic to bridge: \(text)")
            }
        }
        let ledger = SharedStateFile<NtfyShAccessLedger>(name: NtfyShAccessLedger.fileName, directory: stateDirectory, lock: bridge.lock).read()
        XCTAssertEqual(ledger?.answers["private-topic"]?.state, .unknown, "HTML 200 on /auth must classify as .unknown, not .open")
    }

    func testRedirectToSsoHtmlDoesNotLeakDirectWatchTopic() throws {
        let server = "https://sso.example"
        let row = store.saveSubscription(baseUrl: server, topic: "private-sso")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { request in
            if request.url?.absoluteString == "\(server)/private-sso/auth" {
                return .redirect(302, URL(string: "\(server)/login")!)
            }
            if request.url?.absoluteString == "\(server)/login" {
                return .response(200, ["Content-Type": "text/html"], "<html><body>SSO Login</body></html>")
            }
            return .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }

        let bridge = makeBridge()
        bridge.setDirectWatch(server, on: true)
        sync(bridge)

        let sent = BridgeAuditStubProtocol.snapshot()
        for post in sent where post.request.url?.path == "/v1/ntfai/watch" {
            if let body = post.body, let text = String(data: body, encoding: .utf8) {
                XCTAssertFalse(text.contains("private-sso"), "SSO HTML redirect on /auth must not leak private-sso to bridge: \(text)")
            }
        }
        XCTAssertEqual(bridge.access[DirectWatch.accessKey(server: server, topic: "private-sso")]?.state, .unknown)
    }

    func testHttpToHttpsRedirectReturningJsonSuccessStillWatchesDirectWatchTopic() throws {
        let httpServer = "http://direct-redirect.example"
        let httpsServer = "https://direct-redirect.example"
        let row = store.saveSubscription(baseUrl: httpServer, topic: "alerts")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { request in
            if request.url?.absoluteString == "\(httpServer)/alerts/auth" {
                return .redirect(308, URL(string: "\(httpsServer)/alerts/auth")!)
            }
            if request.url?.absoluteString == "\(httpsServer)/alerts/auth" {
                return .response(200, ["Content-Type": "application/json"], #"{"success":true}"#)
            }
            return .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }

        let bridge = makeBridge()
        bridge.setDirectWatch(httpServer, on: true)
        sync(bridge)

        XCTAssertEqual(bridge.access[DirectWatch.accessKey(server: httpServer, topic: "alerts")]?.state, .open,
                       "http->https redirect returning ntfy JSON success must still classify Direct Watch topic as .open")
    }
}

final class NtfyShBridgeWatchReplyAuditTests: XCTestCase {
    private var store: Store!
    private var defaults: UserDefaults!
    private var suite = ""
    private var stateDirectory: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        suite = "NtfyShBridgeWatchReplyAuditTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        stateDirectory = BridgeTestState.directory()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: stateDirectory)
        super.tearDown()
    }

    private func makeBridge() -> NtfyShBridge {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BridgeAuditStubProtocol.self]
        return NtfyShBridge(
            store: store,
            defaults: defaults,
            session: URLSession(configuration: config),
            appBaseUrl: "https://ntfy-me.com",
            now: { [unowned self] in self.clock },
            stateDirectory: stateDirectory
        )
    }

    private func sync(_ bridge: NtfyShBridge, reason: String = "test") {
        let done = expectation(description: reason)
        bridge.sync(reason: reason) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testHtml200OnWatchPostDoesNotAcceptSignatureOrSilenceRetries() {
        let row = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { _ in
            .response(200, ["Content-Type": "text/html"], "<html><body>Portal</body></html>")
        }

        let bridge = makeBridge()
        sync(bridge, reason: "portal")

        XCTAssertNotEqual(bridge.currentRecord.lastOutcome, .ok, "HTML 200 on POST /v1/ntfai/watch must not be recorded as .ok")
        XCTAssertNil(bridge.currentRecord.acceptedSignature, "HTML 200 must not mark the watch signature accepted")

        // After short backoff (well under the 24h refresh interval), a subsequent sync must retry.
        clock += 3600
        BridgeAuditStubProtocol.reset { _ in
            .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }
        sync(bridge, reason: "retry after portal")

        let retryPosts = BridgeAuditStubProtocol.snapshot().filter { $0.request.url?.path == "/v1/ntfai/watch" }
        XCTAssertEqual(retryPosts.count, 1, "bridge must retry after rejecting a non-JSON 200 reply")
        XCTAssertEqual(bridge.currentRecord.lastOutcome, .ok)
    }

    func testHtml200OnRemovalDoesNotClearPendingRemoval() {
        let row = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { _ in
            .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }
        let bridge = makeBridge()
        sync(bridge, reason: "initial")
        XCTAssertTrue(bridge.currentRecord.mayHaveEntries)

        XCTAssertTrue(store.delete(subscription: row))
        BridgeAuditStubProtocol.reset { _ in
            .response(200, ["Content-Type": "text/html"], "<html><body>Portal</body></html>")
        }
        sync(bridge, reason: "removal hit portal")

        XCTAssertTrue(bridge.currentRecord.mayHaveEntries, "HTML 200 on removal must not clear mayHaveEntries")
        XCTAssertNotEqual(bridge.currentRecord.lastOutcome, .ok)
    }
}

final class NtfyShBridgeDirectWatchLedgerTests: XCTestCase {
    private var store: Store!
    private var defaults: UserDefaults!
    private var suite = ""
    private var stateDirectory: URL!
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        suite = "NtfyShBridgeDirectWatchLedgerTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)
        stateDirectory = BridgeTestState.directory()
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: stateDirectory)
        super.tearDown()
    }

    private func makeBridge() -> NtfyShBridge {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BridgeAuditStubProtocol.self]
        return NtfyShBridge(
            store: store,
            defaults: defaults,
            session: URLSession(configuration: config),
            appBaseUrl: "https://ntfy-me.com",
            now: { [unowned self] in self.clock },
            stateDirectory: stateDirectory
        )
    }

    private func sync(_ bridge: NtfyShBridge, reason: String = "test") {
        let done = expectation(description: reason)
        bridge.sync(reason: reason) { done.fulfill() }
        wait(for: [done], timeout: 5)
    }

    func testUnreadableAccessLedgerDoesNotClearDirectServers() throws {
        let server = "https://home.example"
        let row = store.saveSubscription(baseUrl: server, topic: "door")
        store.setFcmSubscribed(row, true)

        BridgeAuditStubProtocol.reset { request in
            if request.url?.path == "/door/auth" {
                return .response(200, ["Content-Type": "application/json"], #"{"success":true}"#)
            }
            return .response(200, ["Content-Type": "application/json"], #"{"watching":1,"expires":1900000000}"#)
        }

        let bridge = makeBridge()
        // Turn on Direct Watch in defaults directly (same persisted state, without spawning background
        // followDirectStatus() timers that race with test-controlled file corruption).
        defaults.set([server], forKey: DirectWatch.settingKey)
        sync(bridge, reason: "initial direct watch")
        XCTAssertTrue(bridge.currentRecord.mayHold.contains { $0.hasPrefix("s:") }, "sanity: direct watch registered")

        // Corrupt ntfai-bridge-access.json under the bridge lock so loadLedger() returns nil (.unreadable).
        let accessURL = stateDirectory.appendingPathComponent(NtfyShAccessLedger.fileName)
        try bridge.lock.withLock {
            try Data("{corrupted-json".utf8).write(to: accessURL)
        }
        XCTAssertNil(bridge.accessFile.read(), "sanity: access ledger must be unreadable")

        BridgeAuditStubProtocol.reset { _ in
            .response(200, ["Content-Type": "application/json"], #"{"watching":0,"expires":1900000000}"#)
        }
        let relaunched = makeBridge()
        sync(relaunched, reason: "unreadable access ledger")

        let watchPosts = BridgeAuditStubProtocol.snapshot().filter { $0.request.url?.path == "/v1/ntfai/watch" }
        XCTAssertTrue(watchPosts.isEmpty, "unreadable access ledger must not POST servers:[] to wipe Direct Watch")
    }
}

final class WakeMaintenanceAuditTests: XCTestCase {
    func testBackgroundTaskOutlivesCancelledBridgeCallback() {
        let delegate = AppDelegate()
        let lock = NSLock()
        var events: [String] = []
        let taskEnded = expectation(description: "background task ended")
        let bridgeFinished = expectation(description: "bridge maintenance finished")

        delegate.beginMaintenanceBackgroundTask = { _ in
            UIBackgroundTaskIdentifier(rawValue: 99)
        }
        delegate.endMaintenanceBackgroundTask = { _ in
            lock.lock(); events.append("task-ended"); lock.unlock()
            taskEnded.fulfill()
        }
        delegate.bridgeMaintenance = { wake, done in
            wake.onCancel {
                // Simulate URLSessionDataTask cancellation callback running asynchronously and
                // acquiring/releasing SharedFileLock before invoking done().
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                    lock.lock(); events.append("bridge-finished"); lock.unlock()
                    bridgeFinished.fulfill()
                    done()
                }
            }
        }

        let finish = BackgroundWakeCompletion(deadline: 0.05) { _ in }
        delegate.runWakeMaintenance(finish: finish)

        wait(for: [bridgeFinished, taskEnded], timeout: 3)
        lock.lock(); let snapshot = events; lock.unlock()
        XCTAssertEqual(
            snapshot,
            ["bridge-finished", "task-ended"],
            "background task must not end before a cancelled bridge maintenance callback finishes releasing locks"
        )
    }

    func testAttachmentFileAccessDoesNotBlockIndefinitelyWhenLockIsHeld() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-flock-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let lockPath = dir.appendingPathComponent(".attachments.lock").path
        let fd = Darwin.open(lockPath, O_CREAT | O_RDWR, mode_t(0o600))
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        defer {
            flock(fd, LOCK_UN)
            Darwin.close(fd)
        }

        let target = dir.appendingPathComponent("file.png")
        let returned = expectation(description: "withFileAccess times out instead of blocking forever")
        var caughtError: Error?
        DispatchQueue.global().async {
            do {
                try AttachmentFileStore.withFileAccess(at: target) { }
            } catch {
                caughtError = error
            }
            returned.fulfill()
        }

        let waiter = XCTWaiter()
        let result = waiter.wait(for: [returned], timeout: 2.5)
        XCTAssertEqual(result, .completed, "AttachmentFileStore.withFileAccess must time out rather than block indefinitely")
        XCTAssertNotNil(caughtError, "timed-out withFileAccess must throw an error")
    }
}

/// FINDINGS-D1 Ranks 1 and 2 and REVIEW-ROUND2: what the app does at the end of its background time.
/// Spies stand in for UIKit's background tasks and iOS's fetch completion.
final class BackgroundTimeEndTests: XCTestCase {
    /// Red before: at the deadline iOS was told the wake was done before the wake was cancelled,
    /// so a response being saved could still be saving when iOS suspended the app.
    func testTheWakeEndsBeforeIOSIsToldItIsDone() {
        var works: [(TimeInterval, () -> Void)] = []
        var cancelledAtCompletion: Bool?
        var finish: BackgroundWakeCompletion!
        finish = BackgroundWakeCompletion(deadline: 25, schedule: { works.append(($0, $1)) }) { _ in
            cancelledAtCompletion = finish.wake.isCancelled
        }
        works.first { $0.0 == 25 }?.1()
        XCTAssertEqual(cancelledAtCompletion, true, "the wake is cancelled before the completion runs")
    }

    /// Red before: the completion ran while a poll response was still being saved.
    func testTheDeadlineWaitsForASaveInProgress() throws {
        var works: [(TimeInterval, () -> Void)] = []
        let lock = NSLock()
        var completed = 0
        let finish = BackgroundWakeCompletion(deadline: 25, schedule: { delay, work in lock.lock(); works.append((delay, work)); lock.unlock() }) { _ in
            lock.lock(); completed += 1; lock.unlock()
        }
        let saving = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let saved = expectation(description: "save finished")
        let fetch = AppDelegate.wakeFetch(finish.wake) { _, _, completion in
            DispatchQueue.global().async { completion([], nil) }
        }
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let request = try XCTUnwrap(store.pollRequest(for: store.saveSubscription(baseUrl: "https://wake.example", topic: "t")))
        fetch(request) { _, _ in saving.signal(); release.wait(); saved.fulfill() } // the save in progress
        saving.wait()
        lock.lock(); let deadline = works.first { $0.0 == 25 }?.1; lock.unlock()
        deadline?()
        lock.lock(); XCTAssertEqual(completed, 0, "not done while the save runs"); lock.unlock()
        release.signal()
        wait(for: [saved], timeout: 2)
        lock.lock(); XCTAssertEqual(completed, 1, "done as soon as the save finishes"); lock.unlock()
    }

    /// Red before: a response that landed after the deadline was saved anyway.
    func testAPollResponseAfterTheWakeEndedIsNotSaved() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let sub = store.saveSubscription(baseUrl: "https://wake.example", topic: "late")
        let wake = WakeContext(deadline: 25)
        var reply: (([Message]?, Error?) -> Void)?
        var manager = SubscriptionManager(store: store)
        manager.polling = PollCoordinator(defaults: nil)
        manager.fetch = AppDelegate.wakeFetch(wake) { _, _, completion in reply = completion }
        let done = expectation(description: "poll finished")
        manager.pollWithOutcome(sub) { _ in done.fulfill() }
        let late = Message(id: "late-1", time: Int64(Date().timeIntervalSince1970), event: "message", topic: "late", message: "after the deadline")
        wake.cancel()
        reply?([late], nil)
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try store.context.count(for: ntfy.Notification.fetchRequest()), 0, "nothing saved after the wake ended")
        XCTAssertNil(sub.lastNotificationId, "the cursor stays, so the next poll fetches it again")
    }

    /// R3 B-4. Red before: a reconciliation pass answered after the wake ended still ran the
    /// first pass's alert lookup (claims, Core Data) and handed those alerts to the presenting caller.
    func testAReconciliationAnsweredAfterTheWakeEndedAlertsNothingMore() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let baseUrl = "https://late-reconcile.example", topic = "jobs"
        let sub = store.saveSubscription(baseUrl: baseUrl, topic: topic)
        let cursor = Message(id: "cur0", time: 1_700_000_100, event: "message", topic: topic, message: "Earlier")
        XCTAssertNotNil(store.save(notificationsFromMessages: [cursor], polledWith: try XCTUnwrap(store.pollRequest(for: sub))))
        store.recordPresentation(message: cursor, baseUrl: baseUrl)
        _ = store.ingest(pushedMessage: Message(id: "a1", time: 1_700_000_200, event: "message", topic: topic, message: "Initial",
                                                sequenceID: "seq1"), baseUrl: baseUrl, topic: topic)
        let wake = WakeContext(deadline: 25)
        var secondPass: (([Message]?, Error?) -> Void)?
        var manager = SubscriptionManager(store: store, polling: PollCoordinator(defaults: nil))
        manager.fetch = AppDelegate.wakeFetch(wake) { request, _, completion in
            if request.since != nil {
                completion([Message(id: "b1", time: 1_700_000_200, event: "message", topic: topic, message: "Same second", sequenceID: "seq1"),
                            Message(id: "n1", time: 1_700_000_201, event: "message", topic: topic, message: "Important")], nil)
            } else {
                secondPass = completion // since=all, answered after the deadline
            }
        }
        var outcome: PollOutcome?
        manager.pollWithOutcome(sub, manual: true, presenting: true) { outcome = $0 }
        XCTAssertNotNil(secondPass, "premise: the first pass saved and asked for the reconciliation")
        wake.cancel()
        secondPass?(nil, URLError(.timedOut))
        let result = try XCTUnwrap(outcome)
        XCTAssertTrue(result.succeeded, "the first pass's messages are saved")
        XCTAssertEqual(result.newMessages.map(\.id), [], "no alert after the wake ended")
        var reconciling = false
        store.context.performAndWait { reconciling = sub.sequenceReconcile }
        XCTAssertTrue(reconciling, "the next poll reconciles")
    }

    /// R3 S-4. Red before: a response dropped because the wake ended counted as a failed poll:
    /// backoff for the topic and a delivery-health failure.
    func testAPollDroppedAfterTheWakeEndedIsNoFailure() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let sub = store.saveSubscription(baseUrl: "https://late-drop.example", topic: "t")
        let wake = WakeContext(deadline: 25)
        var reply: (([Message]?, Error?) -> Void)?
        let polling = PollCoordinator(defaults: nil)
        var manager = SubscriptionManager(store: store, polling: polling)
        manager.fetch = AppDelegate.wakeFetch(wake) { _, _, completion in reply = completion }
        var outcome: PollOutcome?
        manager.pollWithOutcome(sub) { outcome = $0 }
        wake.cancel()
        reply?([], nil)
        let request = try XCTUnwrap(store.pollRequest(for: sub))
        XCTAssertEqual(outcome?.attempted, false, "no attempt, neither success nor failure")
        XCTAssertNil(outcome?.failure)
        let key = request.subscriptionID.uriRepresentation().absoluteString
        XCTAssertNil(DeliveryHealthMonitor.shared.topics[key], "no delivery-health failure")
        var listPoll: PollOutcome?
        let started = polling.begin(request, manual: false, automaticList: true) { listPoll = $0 }
        XCTAssertTrue(started, "no backoff: the list's next poll runs (\(String(describing: listPoll)))")
        if started { polling.finish(request, outcome: PollOutcome(succeeded: true, newMessages: []), retryAfter: nil) }
    }

    /// Red before: the bridge maintenance task's expiration only dispatched its end to the main
    /// queue, so the handler returned with the task still running.
    func testWakeMaintenanceExpiryEndsTheTaskBeforeTheHandlerReturns() {
        let delegate = AppDelegate()
        var expire: (() -> Void)?
        var ended = 0
        delegate.beginMaintenanceBackgroundTask = { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 81) }
        delegate.endMaintenanceBackgroundTask = { _ in ended += 1 }
        delegate.bridgeMaintenance = { wake, done in wake.onCancel { done() } } // a cancelled sync reports done
        delegate.runWakeMaintenance(finish: BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.budget) { _ in })
        expire?()
        XCTAssertEqual(ended, 1, "ended before the expiration handler returned")
    }

    /// Red before: the same for the quiet-topic scheduler's task.
    func testQuietAlertExpiryEndsTheTaskBeforeTheHandlerReturns() {
        var expire: (() -> Void)?
        var ended = 0
        let execution = AppDelegate.quietAlertExecution(begin: { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 82) },
                                                        end: { _ in ended += 1 })
        var endExecution: (() -> Void)?
        let started = expectation(description: "started")
        // QuietTopicAlerts' cancel finishes the operation, which releases its lock and calls endExecution.
        execution({ endExecution?() }) { endExecution = $0; started.fulfill() }
        wait(for: [started], timeout: 2)
        expire?()
        XCTAssertEqual(ended, 1, "ended before the expiration handler returned")
        endExecution?()
        XCTAssertEqual(ended, 1, "ended once")
    }

    /// R3c-6. Red before: begun off main, the expiry handler could run before the identifier was
    /// stored; it found nothing to end, and the idle task was never ended.
    func testAnExpiryBeforeTheIdentifierIsStoredStillEndsAnIdleTask() {
        var ended: [UIBackgroundTaskIdentifier] = []
        let execution = BackgroundExecution.begin({ expire in
            expire() // iOS's handler, ahead of the return
            return UIBackgroundTaskIdentifier(rawValue: 640)
        }, end: { ended.append($0) }, holds: false, onExpire: {})
        XCTAssertNotNil(execution)
        XCTAssertEqual(ended, [UIBackgroundTaskIdentifier(rawValue: 640)])
        execution?.end()
        XCTAssertEqual(ended.count, 1, "once")
    }

    /// R3b-2. A work outside its sections when the task expires ends it in the handler; one inside
    /// a section ends it when it leaves, and enters none after. Red before: the handler waited
    /// (on main) for the work, and a lock wait in any other task cut every task's wait short.
    func testAnIdleExpiryEndsInTheHandlerAndASectionEndsItOnLeave() {
        var expire: (() -> Void)?
        var ended = 0
        let idle = BackgroundExecution.begin({ expire = $0; return UIBackgroundTaskIdentifier(rawValue: 86) },
                                             end: { _ in ended += 1 }, holds: false, onExpire: {})
        expire?()
        XCTAssertEqual(ended, 1, "idle: ended in the handler")
        XCTAssertEqual(idle?.enter(), false, "nothing starts after the expiry")

        ended = 0
        let busy = BackgroundExecution.begin({ expire = $0; return UIBackgroundTaskIdentifier(rawValue: 87) },
                                             end: { _ in ended += 1 }, holds: false, onExpire: {})
        XCTAssertEqual(busy?.enter(), true)
        let started = Date()
        expire?()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05, "the handler doesn't wait")
        XCTAssertEqual(ended, 0, "inside a section: not cut off in its lock")
        XCTAssertEqual(busy?.enter(), false)
        busy?.leave()
        XCTAssertEqual(ended, 1, "ended as the section left")
        busy?.end()
        XCTAssertEqual(ended, 1, "once")
    }

    /// A work that holds its task and is still running at the expiry (here it never reports)
    /// keeps its task: it is never cut off inside a lock. Its own end ends it.
    func testAnExpiredWorkStillRunningEndsItsTaskWhenItLeaves() {
        var expire: (() -> Void)?
        var ended = 0
        let execution = BackgroundExecution.begin({ expire = $0; return UIBackgroundTaskIdentifier(rawValue: 83) },
                                                  end: { _ in ended += 1 }, onExpire: {})
        expire?()
        XCTAssertEqual(ended, 0)
        execution?.end()
        execution?.end()
        XCTAssertEqual(ended, 1)
    }
}

extension NtfyShBridgeTests {
    /// The expiry cancels the wake's real sync; its cancelled request is recorded on main after the
    /// handler returns, and that ends the task. Nothing is sent after the task ends.
    func testWakeMaintenanceExpiryWithARealSyncEndsTheTaskWhenTheSyncStops() {
        save("https://ntfy.sh", "a")
        save("https://ntfy.sh", "b")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false }
        let delegate = AppDelegate()
        var expire: (() -> Void)?
        var ended = 0, sentAtEnd = 0
        delegate.beginMaintenanceBackgroundTask = { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 84) }
        delegate.endMaintenanceBackgroundTask = { _ in ended += 1; sentAtEnd = BridgeStubProtocol.sent.count }
        delegate.bridgeMaintenance = { [bridge] wake, done in bridge!.sync(reason: "background wake", wake: wake, completion: done) }
        delegate.runWakeMaintenance(finish: BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.budget) { _ in })
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertFalse(BridgeStubProtocol.sent.isEmpty, "premise: a request is in flight")
        let started = Date()
        expire?()
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05, "the handler doesn't wait")
        waitUntil(1) { ended == 1 }
        XCTAssertEqual(ended, 1, "ended as soon as the cancelled request was recorded")
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        XCTAssertEqual(BridgeStubProtocol.sent.count, sentAtEnd, "nothing sent after the task ended")
    }

    /// R3b-1. Red before: the wake's sync ended its task (the completion) and then ran the
    /// foreground sync queued behind it with no background task, so it could be suspended in it.
    func testAForegroundSyncQueuedBehindAnExpiredWakeRunsInItsOwnTask() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false }
        var events: [String] = []
        var sentAt: [String: Int] = [:]
        let note: (String) -> Void = { events.append($0); sentAt[$0] = BridgeStubProtocol.sent.count }
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { _ in note("sync begun"); return UIBackgroundTaskIdentifier(rawValue: 88) },
                                                                   end: { _ in note("sync ended") })
        let delegate = AppDelegate()
        var expire: (() -> Void)?
        delegate.beginMaintenanceBackgroundTask = { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 89) }
        delegate.endMaintenanceBackgroundTask = { _ in note("wake ended") }
        delegate.bridgeMaintenance = { [bridge] wake, done in bridge!.sync(reason: "background wake", wake: wake, completion: done) }
        delegate.runWakeMaintenance(finish: BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.budget) { _ in })
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertFalse(BridgeStubProtocol.sent.isEmpty, "premise: the wake's request is in flight")
        var foregroundDone = false
        bridge.sync(reason: "foreground") { foregroundDone = true } // queued behind the wake's
        expire?()
        waitUntil { events.contains("sync begun") }
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { foregroundDone && events.contains("sync ended") }
        XCTAssertEqual(events, ["wake ended", "sync begun", "sync ended"], "the queued sync ran in a task of its own")
        XCTAssertEqual(sentAt["sync begun"], sentAt["wake ended"], "nothing sent between the wake's end and the new task")
        XCTAssertEqual(sentAt["sync ended"], BridgeStubProtocol.sent.count, "nothing sent after its task ended")
    }

    /// R3b limit 1. Red before: a wake's sync queued behind a foreground sync in flight held the
    /// wake's task until that sync (and its rerun) finished, so the expiry couldn't end it.
    func testAWakeQueuedBehindAForegroundSyncEndsAtItsExpiry() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var foregroundDone = false
        bridge.sync(reason: "foreground") { foregroundDone = true }
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertFalse(BridgeStubProtocol.sent.isEmpty, "premise: the foreground request is in flight")
        let delegate = AppDelegate()
        var expire: (() -> Void)?
        var ended = 0
        delegate.beginMaintenanceBackgroundTask = { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 91) }
        delegate.endMaintenanceBackgroundTask = { _ in ended += 1 }
        delegate.bridgeMaintenance = { [bridge] wake, done in bridge!.sync(reason: "background wake", wake: wake, completion: done) }
        delegate.runWakeMaintenance(finish: BackgroundWakeCompletion(deadline: BackgroundWakeCompletion.budget) { _ in })
        expire?()
        XCTAssertEqual(ended, 1, "ended in the handler: the wake had no work of its own running")
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { foregroundDone }
        XCTAssertTrue(foregroundDone, "the foreground sync is unaffected")
        XCTAssertEqual(ended, 1)
    }

    /// R3c-1. Red before: a foreground sync's `done` ran `finish`, which started the sync queued
    /// behind it, and only then ended its own expired task, so the rerun's reads and lock waits
    /// ran in that task. Its task now ends before the rerun begins one of its own.
    func testAnExpiredForegroundSyncEndsItsTaskBeforeTheRerunStarts() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var events: [String] = []
        var sentAt: [String: Int] = [:]
        var expires: [() -> Void] = []
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { expire in
            expires.append(expire)
            let name = "f\(expires.count)"
            events.append(name + " begun"); sentAt[name + " begun"] = BridgeStubProtocol.sent.count
            return UIBackgroundTaskIdentifier(rawValue: 600 + expires.count)
        }, end: { id in
            let name = "f\(id.rawValue - 600)"
            events.append(name + " ended"); sentAt[name + " ended"] = BridgeStubProtocol.sent.count
        })
        var firstDone = false, secondDone = false
        bridge.sync(reason: "first") { firstDone = true }
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertFalse(BridgeStubProtocol.sent.isEmpty, "premise: the first request is in flight")
        save("https://ntfy.sh", "b")
        bridge.sync(reason: "second") { secondDone = true } // queued behind the first
        XCTAssertEqual(expires.count, 1)
        expires.first?()
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { firstDone && secondDone && events.contains("f2 ended") }
        XCTAssertEqual(events, ["f1 begun", "f1 ended", "f2 begun", "f2 ended"], "the expired task ended before the rerun began")
        XCTAssertEqual(sentAt["f2 begun"], sentAt["f1 ended"], "nothing sent between the two tasks")
    }

    /// R3c-4. Red before: the queued wake with the least time left was kept as the rerun's even
    /// after it ended (an ended wake reports 0 s, so no live one ever replaced it), and the rerun
    /// it was handed synced nothing: the live wake queued with it got no sync.
    func testAWakeThatEndsWhileQueuedDoesntTakeTheRerunFromALiveOne() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var foregroundDone = false
        bridge.sync(reason: "foreground") { foregroundDone = true }
        // No name here needs an access check (no saved login), so the first request is the list,
        // held until the end (R3d-3: releasing it here left the sync in flight only by chance).
        waitUntil { self.watchPosts == 1 }
        XCTAssertEqual(watchPosts, 1, "premise: the foreground list is in flight")
        save("https://ntfy.sh", "b")
        let short = WakeContext(deadline: 10), long = WakeContext(deadline: 25)
        var shortDone = false, longDone = false, postsWhenLongDone = -1
        bridge.sync(reason: "short wake", wake: short) { shortDone = true }
        bridge.sync(reason: "long wake", wake: long) { longDone = true; postsWhenLongDone = self.watchPosts }
        short.cancel()
        XCTAssertTrue(shortDone, "an ended wake waits no longer")
        let postsBefore = watchPosts
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { foregroundDone && longDone }
        XCTAssertTrue(longDone)
        XCTAssertEqual(postsWhenLongDone, postsBefore + 1, "the rerun sent the new list in the live wake, before releasing it")
        XCTAssertEqual((try lastBody()["ntfy_sh_topics"] as? [String])?.sorted(), ["a", "b"])
    }

    /// R3c-3. Red before: an expired foreground sync's stop has no deadline, so the access checks
    /// went on after it: the cancelled check committed "unknown" under the ledger lock and the
    /// next topic was read and marked, each in a task that was ending.
    func testAccessChecksStopAtTheSyncsExpiry() {
        credentialed("t1_q7x", "t2_q7x") // names with a saved login are checked anonymously first
        authReplies { _ in 200 }
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var expire: (() -> Void)?
        var ended = 0
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { expire = $0; return UIBackgroundTaskIdentifier(rawValue: 620) },
                                                                   end: { _ in ended += 1 })
        var marks: [String] = []
        bridge.afterProbeMarkForTesting = { marks.append($0) }
        var done = false
        bridge.sync(reason: "foreground") { done = true }
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertEqual(BridgeStubProtocol.sent.map { $0.request.url?.path.hasSuffix("/auth") }, [true], "premise: the first check is out")
        XCTAssertEqual(marks.count, 1)
        expire?()
        waitUntil { done && ended == 1 }
        XCTAssertTrue(done)
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(marks.count, 1, "no other topic read or marked after the expiry")
        XCTAssertEqual(BridgeStubProtocol.sent.count, 1, "nothing else sent")
        let ledger = SharedStateFile<NtfyShAccessLedger>(name: NtfyShAccessLedger.fileName, directory: stateDirectory, lock: bridge.lock).read()
        XCTAssertEqual(ledger?.answers.isEmpty ?? true, true, "a check our expiry cancelled commits no evidence")
    }

    /// R3c-5a. Red before: turned off, every sync wrote the opt-out under the bridge lock first,
    /// before it had a task, with no time for one, and in a wake that had already ended.
    func testTheOptOutIsRecordedOnlyInsideASyncsTask() {
        save("https://ntfy.sh", "a")
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        let ended = WakeContext(deadline: 25)
        ended.cancel()
        var wakeDone = false
        bridge.sync(reason: "ended wake", wake: ended) { wakeDone = true }
        XCTAssertTrue(wakeDone)
        XCTAssertNotEqual(bridge.currentRecord.optedOut, true, "nothing written for a wake that ended")
        bridge.runForegroundSync = { _ in nil } // no background time
        var deniedDone = false
        bridge.sync(reason: "no time") { deniedDone = true }
        XCTAssertTrue(deniedDone)
        XCTAssertNotEqual(bridge.currentRecord.optedOut, true, "nothing written without a task")
        var optedOutAtBegin: Bool?
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { [unowned self] _ in
            optedOutAtBegin = self.bridge.currentRecord.optedOut
            return UIBackgroundTaskIdentifier(rawValue: 630)
        }, end: { _ in })
        sync()
        XCTAssertNotEqual(optedOutAtBegin, true, "the task began first")
        XCTAssertEqual(bridge.currentRecord.optedOut, true, "recorded in its task")
    }

    /// R3c-5a with review-130e E4: turned off behind a sync in flight, the opt-out is still
    /// recorded at once (so the stale list never goes), inside a task begun for it and ended after.
    /// Red before: it was written with no task.
    func testAnOptOutQueuedBehindASyncIsRecordedAtOnceInItsOwnTask() {
        save("https://ntfy.sh", "a")
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false; BridgeStubProtocol.releaseHeld() }
        var tasks: [(begun: Bool?, ended: Bool?)] = []
        bridge.runForegroundSync = AppDelegate.bridgeSyncExecution(begin: { [unowned self] _ in
            tasks.append((self.bridge.currentRecord.optedOut, nil))
            return UIBackgroundTaskIdentifier(rawValue: 650 + tasks.count)
        }, end: { [unowned self] id in tasks[id.rawValue - 651].ended = self.bridge.currentRecord.optedOut })
        var firstDone = false
        bridge.sync(reason: "first") { firstDone = true }
        waitUntil { !BridgeStubProtocol.sent.isEmpty }
        XCTAssertEqual(tasks.count, 1, "premise: the first sync is in flight in its task")
        defaults.set(false, forKey: NtfyShBridge.enabledKey)
        bridge.sync(reason: "setting turned off", userInitiated: true)
        XCTAssertEqual(bridge.currentRecord.optedOut, true, "recorded at once, not after the sync in flight")
        XCTAssertEqual(tasks.count, 2, "in a task of its own")
        XCTAssertNotEqual(tasks.last?.begun ?? nil, true, "begun before the write")
        XCTAssertEqual(tasks.last?.ended ?? nil, true, "ended after it")
        BridgeStubProtocol.holdRequests = false
        BridgeStubProtocol.releaseHeld()
        waitUntil { firstDone }
    }

    /// FINDINGS-D1 Rank 5. Red before: the extension's renewal reply wrote the bridge record under
    /// its file lock whenever it landed, after the banner's handoff too.
    func testExtensionRenewalReplyIsRecordedOnlyWhileABannerIsBeingPrepared() throws {
        save("https://ntfy.sh", "a")
        sync()
        let nse = extensionBridge()
        let gate = ExtensionHandoffGate()
        clock += 7 * 24 * 3600 + 1
        BridgeStubProtocol.reply = { _ in .success((200, [:], #"{"expires":1950000000}"#)) }
        BridgeStubProtocol.holdRequests = true
        defer { BridgeStubProtocol.holdRequests = false }
        let afterHandoff = expectation(description: "renewal after the handoff")
        gate.requestStarted()
        nse.renewFromExtensionIfStale(gate: gate) { afterHandoff.fulfill() }
        waitUntil { BridgeStubProtocol.sent.last?.request.url?.path == "/v1/ntfai/watch/renew" }
        gate.requestFinished()
        BridgeStubProtocol.releaseHeld()
        wait(for: [afterHandoff], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.last?.request.url?.path, "/v1/ntfai/watch/renew", "premise: it renewed")
        XCTAssertNotEqual(bridge.currentRecord.expires, Date(timeIntervalSince1970: 1_950_000_000), "nothing written after the handoff")

        BridgeStubProtocol.holdRequests = false
        clock += 3601
        gate.requestStarted()
        let preparing = expectation(description: "renewal while preparing")
        nse.renewFromExtensionIfStale(gate: gate) { preparing.fulfill() }
        wait(for: [preparing], timeout: 5)
        gate.requestFinished()
        XCTAssertEqual(bridge.currentRecord.expires, Date(timeIntervalSince1970: 1_950_000_000), "recorded while a banner is prepared")
    }

    /// R3 S-1. Red before: the claim took the bridge lock with no banner being prepared, so it
    /// could hold that lock after the last handoff.
    func testNoRenewalIsClaimedOnceNoBannerIsBeingPrepared() {
        save("https://ntfy.sh", "a")
        sync()
        let nse = extensionBridge()
        clock += 7 * 24 * 3600 + 1
        let sent = BridgeStubProtocol.sent.count
        let done = expectation(description: "renewal skipped")
        nse.renewFromExtensionIfStale(gate: ExtensionHandoffGate()) { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(BridgeStubProtocol.sent.count, sent, "nothing claimed or sent after the handoff")
    }

    /// R3b-5. Red before: the claim (bridge lock, a renewal stamp) ran before the check that the
    /// extension can send a renewal at all.
    func testAnExtensionThatCantSendClaimsNoRenewal() {
        save("https://ntfy.sh", "a")
        sync()
        let before = bridge.currentRecord.lastRenewAttempt
        let nse = NtfyShBridge(store: store, defaults: defaults, network: false, appBaseUrl: "https://ntfy-me.com",
                               now: { [unowned self] in self.clock }, stateDirectory: stateDirectory, isExtension: true)
        clock += 7 * 24 * 3600 + 1
        let gate = ExtensionHandoffGate()
        gate.requestStarted()
        let done = expectation(description: "renewal skipped")
        nse.renewFromExtensionIfStale(gate: gate) { done.fulfill() }
        wait(for: [done], timeout: 5)
        gate.requestFinished()
        XCTAssertEqual(bridge.currentRecord.lastRenewAttempt, before, "no renewal stamped without a way to send it")
    }

    /// R3b-5. Red before: a new banner's start didn't wake the last handoff waiting for gated work,
    /// so that handoff waited out the work although the extension now stays up for the new banner.
    func testANewBannerReleasesAHandoffWaitingForGatedWork() {
        let gate = ExtensionHandoffGate()
        gate.requestStarted()
        let working = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { _ = gate.perform { working.signal(); release.wait() } }
        working.wait()
        defer { release.signal() }
        let handedOff = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { gate.requestFinished(); handedOff.signal() }
        Thread.sleep(forTimeInterval: 0.1) // the handoff waits for the work
        let started = Date()
        gate.requestStarted() // a second banner
        XCTAssertEqual(handedOff.wait(timeout: .now() + 1), .success)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2, "the first banner went at once")
    }

    /// R3 S-1. Red before: the gate held its own lock while a work waited up to 2 s for a shared
    /// lock, so a new banner's start blocked behind it, and the work waited the full 2 s.
    func testAGatedWorkWaitsBrieflyForASharedLockAndNeverBlocksANewBanner() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("gate-\(UUID()).lock").path
        let holder = SharedFileLock(path: path)
        let holding = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { holder.withLock { holding.signal(); release.wait() } }
        holding.wait()
        defer { release.signal() }
        let gate = ExtensionHandoffGate()
        gate.requestStarted()
        let ran = expectation(description: "gated work returned")
        var got: Bool?? = nil
        var took: TimeInterval = 0
        DispatchQueue.global().async {
            let started = Date()
            got = gate.perform { SharedFileLock(path: path).withLock { true } }
            took = Date().timeIntervalSince(started)
            ran.fulfill()
        }
        Thread.sleep(forTimeInterval: 0.05)
        let starting = Date()
        gate.requestStarted()
        XCTAssertLessThan(Date().timeIntervalSince(starting), 0.05, "a new banner never waits for gated work")
        wait(for: [ran], timeout: 3)
        XCTAssertEqual(got, .some(nil), "the busy lock was skipped")
        XCTAssertLessThan(took, 1, "within the gate's short wait, not the 2 s default")
        gate.requestFinished(); gate.requestFinished()
    }
}

// MARK: A topic kept in the app only (from notif 1.45)

extension NtfyShBridgeTests {
    func testAnAppOnlyTopicLeavesEveryWatchListAndComesBackWhenTurnedOff() throws {
        stubDirect(open: ["door", "cams"])
        let news = save("https://ntfy.sh", "news_q7x")
        let door = save(Self.home, "door")
        save(Self.home, "cams")
        optIn([Self.home])
        sync()
        var body = try lastBody()
        XCTAssertEqual(body["ntfy_sh_topics"] as? [String], ["news_q7x"])
        XCTAssertEqual(Set(body["hashes"] as? [String] ?? []), [sha("https://home.example/door"), sha("https://home.example/cams")])
        XCTAssertEqual(Set((body["servers"] as? [[String: Any]])?.first?["topics"] as? [String] ?? []), ["door", "cams"])
        try store.setTopicAppOnly(true, subscription: news)
        try store.setTopicAppOnly(true, subscription: door)
        sync()
        body = try lastBody()
        XCTAssertEqual(body["ntfy_sh_topics"] as? [String], [], "the ntfy.sh bridge stops watching it")
        XCTAssertEqual(body["hashes"] as? [String], [sha("https://home.example/cams")], "and the self-hosted wake-up list")
        XCTAssertEqual((body["servers"] as? [[String: Any]])?.first?["topics"] as? [String], ["cams"], "and the direct watch")
        try store.setTopicAppOnly(false, subscription: news)
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["news_q7x"], "off: watched again")
    }

    func testANameAnotherTopicStillWantsStaysWatched() throws {
        let plain = save("http://ntfy.sh", "news_q7x")
        save("https://ntfy.sh", "news_q7x")
        try store.setTopicAppOnly(true, subscription: plain)
        sync()
        XCTAssertEqual(try lastBody()["ntfy_sh_topics"] as? [String], ["news_q7x"])
    }

    func testNotificationStatusListsNoAppOnlyTopicAsHeldOrWaiting() throws {
        let news = save("https://ntfy.sh", "news_q7x")
        save("https://ntfy.sh", "other_q7x")
        sync()
        try store.setTopicAppOnly(true, subscription: news) // unbound now, as it stays
        sync()
        let report = bridge.report(wakes: nil)
        XCTAssertFalse(report.groups.contains { $0.held.contains { $0.topic == "news_q7x" } }, "\(report.groups)")
        XCTAssertEqual(report.groups.map(\.watching), [1])
    }
}
