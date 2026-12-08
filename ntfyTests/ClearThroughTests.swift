// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import CoreData
@testable import ntfy

final class ClearThroughTests: XCTestCase {
    private let base = "https://bulk.example"
    private var coordinator: ClearThroughCoordinator!
    private var store: Store!
    private var api: ApiService!
    // Hosted CI exhausted a two-second wait without a PUT during an 8.6-second test. Keep request/count
    // assertions below; allow scheduler headroom instead of imposing a two-second UI deadline.
    private let completionWatchdog: TimeInterval = 15

    override func setUp() {
        super.setUp()
        let credentials = InMemoryCredentialStore()
        credentials.setHTTPHeaders(["X-Test-Fixture": "isolated"], baseUrl: base)
        api = ApiService(credentialStore: credentials)
        store = Store(inMemory: true, credentialStore: credentials, topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)
        store.clearPublisher = { _, _ in XCTFail("unexpected individual clear") }
        store.wakePublisher = { _, done in done() }
        store.notificationRemover = { _ in }
        store.notificationBatchRemover = { _ in }
        store.topicNotificationRemover = { _, _, _, _ in }
    }

    override func tearDown() {
        store.clearPublisher = { _, done in done(.failed) }
        coordinator = nil
        store = nil
        api = nil
        super.tearDown()
    }

    private func clear(_ id: String = "AbCdEf123456", sequence: String = "opaque-sequence") -> ClearRequest {
        ClearRequest(baseUrl: base, topic: "test-topic", sequence: sequence,
                     user: BasicUser(username: "reader", password: "topic-only"), messageId: id)
    }
    private func intent(_ boundary: ClearRequest? = nil, candidates: [ClearRequest]? = nil) -> ClearThroughIntent {
        let boundary = boundary ?? clear()
        return ClearThroughIntent(boundary: boundary, candidates: candidates ?? [boundary], known: candidates ?? [boundary])
    }
    private func response(_ request: URLRequest, status: Int, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
    }
    private func make(supported: Bool = true, preflight: Bool = true, invalidate: @escaping (String) -> Void = { _ in },
                      cooldown: ServerCooldown = ServerCooldown(defaults: nil),
                      transport: @escaping ClearThroughCoordinator.Transport) -> ClearThroughCoordinator {
        var needsPreflight = preflight
        return ClearThroughCoordinator(api: api, cooldown: cooldown, discover: { _, _, done in done(ServerCapabilities(clearThrough: supported)) },
                                invalidate: invalidate, transport: { request, done in
            if needsPreflight {
                needsPreflight = false
                XCTAssertNotEqual(request.httpMethod, "PUT")
                done(self.event(), self.response(request, status: 200), nil)
            } else { transport(request, done) }
        }, schedule: { _, work in work() })
    }
    private func receipt(_ id: String = "AbCdEf123456") -> Data { Data("{\"cleared\":1,\"through_id\":\"\(id)\"}".utf8) }
    private func event(_ event: String = "message", id: String = "AbCdEf123456", sequence: String = "opaque-sequence") -> Data {
        Data("{\"id\":\"\(id)\",\"time\":100,\"event\":\"\(event)\",\"topic\":\"test-topic\",\"sequence_id\":\"\(sequence)\"}\n".utf8)
    }

    func testOneRequestUsesBoundaryMessageIDAndOnlyTopicCredentials() throws {
        let finished = expectation(description: "bulk sent")
        coordinator = make { request, done in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.absoluteString, "https://bulk.example/test-topic/opaque-sequence/clear-through")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-NtfyMe-Through-ID"), "AbCdEf123456")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), self.clear().user?.toHeader())
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Test-Fixture"), "isolated", "request construction uses fixture credentials too")
            XCTAssertEqual(request.httpBody?.count, 0)
            done(self.receipt(), self.response(request, status: 200), nil)
        }
        coordinator.send(intent()) { result in
            guard case .sent = result else { return XCTFail("bulk should succeed") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testUnsupportedDiscoveryRetainsLegacyFallbackWithoutBulkRequest() {
        let finished = expectation(description: "stock fallback")
        coordinator = make(supported: false) { _, _ in XCTFail("stock does not receive extension requests") }
        coordinator.send(intent()) { result in
            guard case .fallback = result else { return XCTFail("stock should use individual clears") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func test404405InvalidateAnd413FallbackWithoutRetry() {
        for status in [404, 405, 413] {
            let finished = expectation(description: "fallback \(status)")
            var sends = 0; var invalidated = 0
            coordinator = make(invalidate: { server in XCTAssertEqual(server, self.base); invalidated += 1 }) { request, done in
                sends += 1; done(Data(), self.response(request, status: status), nil)
            }
            coordinator.send(intent()) { result in
                guard case .fallback = result else { return XCTFail("expected safe fallback") }
                XCTAssertEqual(sends, 1); XCTAssertEqual(invalidated, status == 413 ? 0 : 1)
                finished.fulfill()
            }
            wait(for: [finished], timeout: completionWatchdog)
        }
    }

    func test400AuthAnd429NeverFanOutToIndividualClears() {
        for status in [400, 401, 403, 429] {
            let finished = expectation(description: "deferred \(status)")
            let cooldown = ServerCooldown(defaults: nil)
            var sends = 0
            coordinator = make(cooldown: cooldown) { request, done in
                sends += 1
                done(Data(), self.response(request, status: status, headers: ["Retry-After-Condition": "request-change"]), nil)
            }
            coordinator.send(intent()) { result in
                guard case .deferred = result else { return XCTFail("failure must not fan out") }
                XCTAssertEqual(sends, 1)
                if status == 429 { XCTAssertFalse(cooldown.claim(server: self.base, manual: false, kind: .clearThrough)) }
                finished.fulfill()
            }
            wait(for: [finished], timeout: completionWatchdog)
        }
    }

    func test409PollsThenRetriesOnlyTwiceBeforePacedFallback() {
        let finished = expectation(description: "bounded boundary retry")
        var methods: [String] = []
        coordinator = make { request, done in
            methods.append(request.httpMethod ?? "GET")
            done(request.httpMethod == "PUT" ? Data() : self.event(),
                 self.response(request, status: request.httpMethod == "PUT" ? 409 : 200), nil)
        }
        coordinator.send(intent()) { result in
            guard case .fallback = result else { return XCTFail("unavailable boundary should fall back") }
            XCTAssertEqual(methods, ["PUT", "GET", "PUT", "GET", "PUT", "GET"])
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testLostResponsePollSeesCommittedControlAndDoesNotPublishAgain() {
        for status in [0, 500, 503] {
            let finished = expectation(description: "reconcile lost response \(status)")
            var methods: [String] = []
            coordinator = make { request, done in
                methods.append(request.httpMethod ?? "GET")
                if request.httpMethod == "PUT" {
                    done(nil, status == 0 ? nil : self.response(request, status: status), status == 0 ? URLError(.timedOut) : nil)
                } else { done(self.event("message_clear", id: "ClrAbC123456"), self.response(request, status: 200), nil) }
            }
            coordinator.send(intent()) { result in
                guard case .sent = result else { return XCTFail("poll proved clear committed") }
                XCTAssertEqual(methods, ["PUT", "GET"])
                finished.fulfill()
            }
            wait(for: [finished], timeout: completionWatchdog)
        }
    }

    func testLostResponseWithNoControlsPollsBeforeEachBoundedRetryAndNeverFallbacks() {
        let finished = expectation(description: "bounded uncertain transaction")
        var methods: [String] = []
        coordinator = make { request, done in
            methods.append(request.httpMethod ?? "GET")
            done(request.httpMethod == "PUT" ? Data() : self.event(),
                 self.response(request, status: request.httpMethod == "PUT" ? 500 : 200), nil)
        }
        coordinator.send(intent()) { result in
            guard case .deferred = result else { return XCTFail("uncertain transaction cannot fan out") }
            XCTAssertEqual(methods, ["PUT", "GET", "PUT", "GET", "PUT", "GET"])
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testReconciliationPoll429StopsWithoutResending() {
        let finished = expectation(description: "poll honors quota")
        var sends = 0
        coordinator = make { request, done in
            sends += 1
            done(nil, self.response(request, status: sends == 1 ? 500 : 429,
                                   headers: ["Retry-After-Condition": "state-change"]), nil)
        }
        coordinator.send(intent()) { result in
            guard case .deferred = result else { return XCTFail("poll quota cannot cause fallback") }
            XCTAssertEqual(sends, 2); finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testEqualSecondBoundaryUsesLastKnownMessageInServerOrder() {
        let first = clear("ZzzzzZ123456", sequence: "larger-lexical-id")
        let last = clear("AaaaaA123456", sequence: "smaller-lexical-id")
        let finished = expectation(description: "server order boundary")
        var methods: [String] = []
        coordinator = make(preflight: false) { request, done in
            methods.append(request.httpMethod ?? "GET")
            if request.httpMethod == "PUT" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-NtfyMe-Through-ID"), last.messageId)
                XCTAssertTrue(request.url!.path.contains(last.sequence))
                done(self.receipt(last.messageId!), self.response(request, status: 200), nil)
            } else {
                done(self.event(id: first.messageId!, sequence: first.sequence) + self.event(id: last.messageId!, sequence: last.sequence),
                     self.response(request, status: 200), nil)
            }
        }
        coordinator.send(intent(first, candidates: [first, last])) { result in
            guard case .sent = result else { return XCTFail("tie should resolve") }
            XCTAssertEqual(methods, ["GET", "PUT"]); finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testAbsentTieCandidatesFallbackInsteadOfGuessing() {
        let finished = expectation(description: "missing boundary")
        coordinator = make(preflight: false) { request, done in
            XCTAssertNotEqual(request.httpMethod, "PUT")
            done(Data(), self.response(request, status: 200), nil)
        }
        coordinator.send(intent(candidates: [clear(), clear("OtherA123456", sequence: "other")])) { result in
            guard case .fallback = result else { return XCTFail("missing candidates are not ordered") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testLatePollReconciliationRetainsSuccessCallbackAndReportsItOnlyOnce() {
        let deferred = expectation(description: "uncertain response deferred")
        let reconciled = expectation(description: "later poll proves success")
        let duplicate = expectation(description: "no duplicate success or deferred callback")
        duplicate.isInverted = true
        var sends = 0; var successes = 0; var deferrals = 0
        coordinator = make { _, done in
            sends += 1
            done(nil, nil, URLError(.timedOut))
        }
        let controls = [Message(id: "ClrAbC123456", time: 101, event: "message_clear", topic: "test-topic", sequenceID: "opaque-sequence")]
        coordinator.send(intent()) { result in
            switch result {
            case .deferred:
                deferrals += 1
                if deferrals == 1 { deferred.fulfill() } else { duplicate.fulfill() }
                self.coordinator.reconcile(baseUrl: self.base, topic: "test-topic", messages: controls)
                self.coordinator.reconcile(baseUrl: self.base, topic: "test-topic", messages: controls)
            case .sent:
                successes += 1
                if successes == 1 { reconciled.fulfill() } else { duplicate.fulfill() }
            case .fallback: XCTFail("lost-response intent must not fan out")
            }
        }
        wait(for: [deferred, reconciled], timeout: completionWatchdog)
        wait(for: [duplicate], timeout: 0.1)
        XCTAssertEqual(sends, 2)
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(deferrals, 1)
    }

    func testTopicReadCommitsLocallyWhileDiscoveryWaitsAndUsesOneBulkRequest() throws {
        let store = self.store!
        let sub = store.saveSubscription(baseUrl: base, topic: "test-topic")
        defer { store.delete(subscription: sub); store.clearThrough = nil }
        store.clearPublisher = { _, _ in XCTFail("advertised support uses one bulk request") }
        store.topicNotificationRemover = { _, _, _, _ in }
        store.wakePublisher = { _, done in done() }
        store.save(notificationsFromMessages: [Message(id: "OldMsg123456", time: 90, event: "message", topic: "test-topic"),
            Message(id: "AbCdEf123456", time: 100, event: "message", topic: "test-topic")], withSubscription: sub)
        let discovering = expectation(description: "discover started")
        let finished = expectation(description: "one bulk completed")
        var discovery: ((ServerCapabilities) -> Void)?
        var sends = 0
        coordinator = ClearThroughCoordinator(api: api, cooldown: ServerCooldown(defaults: nil), discover: { _, _, done in
            discovery = done; discovering.fulfill()
        }, transport: { request, done in
            if request.httpMethod != "PUT" {
                done(self.event(id: "OldMsg123456", sequence: "OldMsg123456") + self.event(sequence: "AbCdEf123456"), self.response(request, status: 200), nil)
                return
            }
            sends += 1
            XCTAssertTrue(request.url!.path.hasSuffix("/AbCdEf123456/clear-through"))
            done(self.receipt(), self.response(request, status: 200), nil)
            finished.fulfill()
        })
        store.clearThrough = coordinator
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(store.unreadCount(baseUrl: base, topic: "test-topic"), 0)
        wait(for: [discovering], timeout: completionWatchdog)
        XCTAssertEqual(sends, 0)
        discovery?(ServerCapabilities(clearThrough: true))
        wait(for: [finished], timeout: completionWatchdog)
        XCTAssertEqual(sends, 1)
    }
    func testTopicIntentOverTenRowsDoesNotReconcileFromOnlyTenClearControls() throws {
        let store = self.store!
        let sub = store.saveSubscription(baseUrl: base, topic: "test-topic")
        defer { store.delete(subscription: sub); store.clearThrough = nil }
        store.clearPublisher = { _, _ in XCTFail("bulk retry cannot fan out") }
        store.topicNotificationRemover = { _, _, _, _ in }
        let finished = expectation(description: "all read intent retained")
        store.wakePublisher = { _, done in done(); finished.fulfill() }
        let messages = (0..<12).map { index in
            Message(id: String(format: "Read%08d", index), time: Int64(100 + index), event: "message", topic: "test-topic")
        }
        store.save(notificationsFromMessages: messages, withSubscription: sub)
        var methods: [String] = []
        var preflight = true
        coordinator = make(preflight: false) { request, done in
            if preflight {
                preflight = false
                let originals = messages.map { "{\"id\":\"\($0.id)\",\"time\":\($0.time),\"event\":\"message\",\"topic\":\"test-topic\"}\n" }.joined()
                done(Data(originals.utf8), self.response(request, status: 200), nil)
                return
            }
            methods.append(request.httpMethod ?? "GET")
            if methods.count == 1 { done(nil, nil, URLError(.timedOut)) }
            else if request.httpMethod != "PUT" {
                // A previous action cleared the newest ten, while two older read rows remain.
                // A capped reconciliation snapshot would falsely declare this topic fully clear.
                let originals = messages.map { "{\"id\":\"\($0.id)\",\"time\":\($0.time),\"event\":\"message\",\"topic\":\"test-topic\"}\n" }.joined()
                let controls = messages.suffix(10).enumerated().map { index, message in
                    "{\"id\":\"Ctrl\(String(format: "%08d", index))\",\"time\":200,\"event\":\"message_clear\",\"topic\":\"test-topic\",\"sequence_id\":\"\(message.id)\"}\n"
                }.joined()
                done(Data((originals + controls).utf8), self.response(request, status: 200), nil)
            } else {
                XCTAssertEqual(methods, ["PUT", "GET", "PUT"])
                done(self.receipt(messages.last!.id), self.response(request, status: 200), nil)
            }
        }
        store.clearThrough = coordinator
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(store.unreadCount(baseUrl: base, topic: "test-topic"), 0)
        wait(for: [finished], timeout: completionWatchdog)
        XCTAssertEqual(methods, ["PUT", "GET", "PUT"])
    }

    func testTopicReadStoresPreflightBeforeClearAndKeepsEarlierMissingMessageUnread() {
        let timestamp = Int64(Date().timeIntervalSince1970)
        let store = self.store!
        let sub = store.saveSubscription(baseUrl: base, topic: "test-topic")
        defer { store.delete(subscription: sub); store.clearThrough = nil }
        let fallback = expectation(description: "only known read row is cleared")
        store.clearPacer = ClearPacer(cooldown: ServerCooldown(defaults: nil))
        store.clearPublisher = { request, done in
            XCTAssertEqual(request.messageId, "AbCdEf123456")
            XCTAssertEqual(store.unreadCount(baseUrl: self.base, topic: "test-topic"), 1)
            fallback.fulfill(); done(.sent)
        }
        store.topicNotificationRemover = { _, _, _, _ in }
        store.wakePublisher = { _, done in done() }
        store.save(notificationsFromMessages: [Message(id: "AbCdEf123456", time: timestamp, event: "message", topic: "test-topic")], withSubscription: sub)
        let polled = expectation(description: "full poll after immediate local read")
        var preflightDone: ((Data?, URLResponse?, Error?) -> Void)?
        var preflightRequest: URLRequest?
        coordinator = make(preflight: false) { request, done in
            XCTAssertNotEqual(request.httpMethod, "PUT", "newly discovered unread row must never be included in bulk")
            guard request.httpMethod != "PUT" else { done(self.receipt(), self.response(request, status: 200), nil); return }
            XCTAssertTrue(request.url!.absoluteString.contains("since=all"))
            preflightRequest = request; preflightDone = done; polled.fulfill()
        }
        store.clearThrough = coordinator
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(store.unreadCount(baseUrl: base, topic: "test-topic"), 0)
        wait(for: [polled], timeout: completionWatchdog)
        guard let preflightRequest, let preflightDone else { wait(for: [fallback], timeout: 0.1); return }
        let earlier = Data(String(decoding: event(id: "Missed123456", sequence: "Missed123456"), as: UTF8.self).replacingOccurrences(of: "\"time\":100", with: "\"time\":\(timestamp - 10)").utf8)
        let boundary = Data(String(decoding: event(sequence: "AbCdEf123456"), as: UTF8.self)
            .replacingOccurrences(of: "\"time\":100", with: "\"time\":\(timestamp)").utf8)
        preflightDone(earlier + boundary, response(preflightRequest, status: 200), nil)
        wait(for: [fallback], timeout: completionWatchdog)
        XCTAssertEqual(store.unreadCount(baseUrl: base, topic: "test-topic"), 1)
    }

    func testPreflightMustStoreSuccessfullyBeforeAnyClear() {
        let finished = expectation(description: "failed save defers bulk")
        coordinator = make(preflight: false) { request, done in
            XCTAssertNotEqual(request.httpMethod, "PUT")
            done(self.event(), self.response(request, status: 200), nil)
        }
        coordinator.send(intent(), storeMessages: { _ in false }) { result in
            guard case .deferred = result else { return XCTFail("failed local save cannot authorize a clear") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func testReplacingIntentDuringDiscoveryRetainsBothLegacyFallbacks() {
        let discovering = expectation(description: "first discovery")
        let finished = expectation(description: "both fallback callbacks")
        finished.expectedFulfillmentCount = 2
        var discoveries: [(ServerCapabilities) -> Void] = []
        coordinator = ClearThroughCoordinator(api: api, cooldown: ServerCooldown(defaults: nil), discover: { _, _, done in
            discoveries.append(done)
            if discoveries.count == 1 { discovering.fulfill() }
            else { done(.unsupported) }
        }, transport: { _, _ in XCTFail("stock has no extension requests") })
        coordinator.send(intent()) { result in
            guard case .fallback = result else { return XCTFail("unsent read intent needs legacy fallback") }
            finished.fulfill()
        }
        wait(for: [discovering], timeout: completionWatchdog)
        coordinator.send(intent(clear("OtherA123456", sequence: "other"))) { result in
            guard case .fallback = result else { return XCTFail("stock needs legacy fallback") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
        discoveries.first?(.unsupported)
    }

    func testOversizePreflightFallsBackWithoutClear() {
        let finished = expectation(description: "oversize full poll uses known individual clears")
        coordinator = make(preflight: false) { request, done in
            XCTAssertNotEqual(request.httpMethod, "PUT")
            done(Data(repeating: 32, count: 4_000_001), self.response(request, status: 200), nil)
        }
        coordinator.send(intent()) { result in
            guard case .fallback = result else { return XCTFail("oversize selection must retain legacy fallback") }
            finished.fulfill()
        }
        wait(for: [finished], timeout: completionWatchdog)
    }

    func test413RemembersTopicForFiveMinutesWithoutMoreDiscoveryOrRequests() {
        let first = expectation(description: "first oversized boundary")
        let second = expectation(description: "remembered oversized topic")
        var sends = 0
        coordinator = make { request, done in
            sends += 1
            done(nil, self.response(request, status: 413), nil)
        }
        coordinator.send(intent()) { result in
            guard case .fallback = result else { return XCTFail("413 needs legacy fallback") }
            first.fulfill()
        }
        wait(for: [first], timeout: completionWatchdog)
        coordinator.send(intent(clear("OtherA123456", sequence: "other"))) { result in
            guard case .fallback = result else { return XCTFail("oversized topic should remain on paced clears") }
            second.fulfill()
        }
        wait(for: [second], timeout: completionWatchdog)
        XCTAssertEqual(sends, 1)
    }

}

extension ClearThroughTests {
    /// A server that advertises clear-through still gets one request for a whole topic read: no
    /// individual clears now, nothing left in the durable outbox, nothing for a later drain to send.
    func testClearThroughServerSendsOneBulkRequestAndQueuesNoIndividualClears() {
        let store = self.store!
        let sub = store.saveSubscription(baseUrl: base, topic: "test-topic")
        defer { store.delete(subscription: sub); store.clearThrough = nil }
        store.clearOutbox = ClearOutbox(directory: nil)
        store.clearPublisher = { _, _ in XCTFail("a clear-through server gets no individual clears") }
        store.topicNotificationRemover = { _, _, _, _ in }
        let finished = expectation(description: "bulk sent and topic woken")
        store.wakePublisher = { _, done in done(); finished.fulfill() }
        let messages = (0..<25).map { Message(id: String(format: "Read%08d", $0), time: Int64(100 + $0), event: "message", topic: "test-topic") }
        store.save(notificationsFromMessages: messages, withSubscription: sub)
        var puts: [String] = []
        coordinator = make(preflight: false) { request, done in
            guard request.httpMethod == "PUT" else {
                let originals = messages.map { "{\"id\":\"\($0.id)\",\"time\":\($0.time),\"event\":\"message\",\"topic\":\"test-topic\"}\n" }.joined()
                done(Data(originals.utf8), self.response(request, status: 200), nil)
                return
            }
            puts.append(request.url!.path)
            done(self.receipt("Read00000024"), self.response(request, status: 200), nil)
        }
        store.clearThrough = coordinator
        store.setRead(true, forSubscription: sub)
        wait(for: [finished], timeout: completionWatchdog)
        XCTAssertEqual(puts, ["/test-topic/Read00000024/clear-through"])
        XCTAssertEqual(store.unreadCount(baseUrl: base, topic: "test-topic"), 0)
        XCTAssertTrue(store.clearOutbox.pending.isEmpty, "a sent clear-through owes no individual clears")
        store.drainClearOutbox()
    }
}

/// Read sync on servers without clear-through (ntfy.sh, stock self-hosted): every read row's clear
/// is owed until the server takes it, survives a relaunch, and is dropped if the row stops being read.
final class DurableReadClearTests: XCTestCase {
    private let base = "https://stock.invalid"
    private var store: Store!
    private var directory: URL!
    private var clock = Date(timeIntervalSince1970: 1_000_000)
    private var sent: [ClearRequest] = []
    private var outcome: (ClearRequest) -> ClearOutcome = { _ in .sent }

    override func setUp() {
        super.setUp()
        directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("clear-outbox-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)
        // Setting the publisher drops the clear-through coordinator: a stock server.
        store.clearPublisher = { [unowned self] request, done in sent.append(request); done(outcome(request)) }
        store.wakePublisher = { _, done in done() }
        store.notificationRemover = { _ in }
        store.notificationBatchRemover = { _ in }
        store.topicNotificationRemover = { _, _, _, _ in }
        relaunch()
    }

    override func tearDown() {
        store = nil
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    /// What a new process has: a fresh pacer and an outbox read back from the same file.
    private func relaunch() {
        let outbox = ClearOutbox(directory: directory)
        outbox.now = { [unowned self] in clock }
        store.clearOutbox = outbox
        let pacer = ClearPacer(cooldown: ServerCooldown(defaults: nil, now: { [unowned self] in clock }))
        pacer.now = { [unowned self] in clock }
        pacer.schedule = { [unowned self] delay, work in clock += delay; work() }
        store.clearPacer = pacer
    }

    private func unread(_ count: Int, topic: String = "stock-topic") -> Subscription {
        let sub = store.saveSubscription(baseUrl: base, topic: topic)
        let messages = (0..<count).map {
            Message(id: String(format: "Msg%08d", $0), time: Int64(1_000 + $0), event: "message", topic: topic,
                    message: "fixture", sequenceID: "seq\($0)")
        }
        store.save(notificationsFromMessages: messages, withSubscription: sub)
        return sub
    }

    private func row(_ sub: Subscription, _ index: Int) -> ntfy.Notification {
        let request = ntfy.Notification.fetchRequest()
        request.predicate = NSPredicate(format: "subscription == %@ AND id == %@", sub, String(format: "Msg%08d", index))
        return try! store.context.fetch(request).first!
    }

    /// Drains until the outbox is empty or `limit` drains have run, each one pace interval apart.
    private func drainAll(limit: Int = 20) {
        for _ in 0..<limit {
            clock += ClearOutbox.drainInterval + 1
            store.drainClearOutbox()
        }
    }

    func testTwentyFiveUnreadOnAStockServerAllGetClearedAcrossDrains() {
        let sub = unread(25)
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(sent.count, ClearPacer.perAction, "the read itself sends the newest few at once")
        XCTAssertEqual(sent.map(\.sequence), (15..<25).reversed().map { "seq\($0)" })
        drainAll()
        XCTAssertEqual(sent.count, 25, "every read row is cleared once: \(sent.map(\.sequence))")
        XCTAssertEqual(Set(sent.map(\.sequence)), Set((0..<25).map { "seq\($0)" }))
        XCTAssertTrue(store.clearOutbox.pending.isEmpty)
    }

    func testAFailedClearSurvivesARelaunchWithoutStoringCredentials() throws {
        XCTAssertTrue(store.saveUser(baseUrl: base, username: "reader", password: "fixture-secret-pw"))
        let sub = unread(2)
        outcome = { _ in .failed }
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(sent.count, 2)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let persisted = files.compactMap { try? Data(contentsOf: $0) }.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertFalse(persisted.isEmpty, "the owed clears are on disk")
        XCTAssertFalse(persisted.contains("fixture-secret-pw"), "no credential is persisted")
        XCTAssertFalse(persisted.contains("reader"), "no username is persisted")
        relaunch()
        sent = []
        outcome = { _ in .sent }
        drainAll()
        XCTAssertEqual(Set(sent.map(\.sequence)), ["seq0", "seq1"], "the relaunched app sends what failed")
        XCTAssertTrue(sent.allSatisfy { $0.user?.username == "reader" }, "credentials are read fresh when sending")
        XCTAssertTrue(store.clearOutbox.pending.isEmpty)
    }

    func testAReadMarkedUnreadAgainOrDeletedBeforeSendIsNeverCleared() {
        let sub = unread(25)
        store.setRead(true, forSubscription: sub)
        XCTAssertEqual(sent.count, ClearPacer.perAction)
        store.setRead(false, forNotification: row(sub, 10))
        store.delete(notification: row(sub, 9))
        drainAll()
        let sequences = sent.map(\.sequence)
        XCTAssertFalse(sequences.contains("seq10"), "unread again before its clear went out")
        XCTAssertFalse(sequences.contains("seq9"), "deleted before its clear went out")
        XCTAssertEqual(Set(sequences), Set((0..<25).filter { $0 != 9 && $0 != 10 }.map { "seq\($0)" }))
        XCTAssertEqual(sequences.count, 23)
        XCTAssertTrue(store.clearOutbox.pending.isEmpty)
    }
}
