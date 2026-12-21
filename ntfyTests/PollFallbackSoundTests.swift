// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import Network
import UserNotifications
import CoreData
@testable import ntfy

final class PollFallbackSoundTests: XCTestCase {
    private var server: PollFallbackSoundHTTPServer!
    private var base: String { "http://127.0.0.1:\(server.port)" }
    private var quietBefore: QuietHours!

    override func setUpWithError() throws {
        quietBefore = QuietHours.load()
        QuietHours().save()
        server = try PollFallbackSoundHTTPServer()
        let ready = expectation(description: "sound fixture ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
    }

    override func tearDown() {
        server.stop()
        quietBefore.save()
        super.tearDown()
    }

    private func check(topic: String, priority: Int? = 3, subscribed: Bool = true,
                       expire: Bool = false, muted: Bool = false, duplicate: Bool = false,
                       custom: Bool = false, quiet: Bool = false, direct: Bool = false,
                       rawBody: String? = nil, encoding: String? = nil, expectedBody: String? = nil,
                       deliveryTimeout: TimeInterval = 5, onDelivered: @escaping () -> Void = {}) throws {
        let store = Store.shared
        let sub = subscribed ? store.saveSubscription(baseUrl: base, topic: topic) : nil
        defer { if let sub { _ = store.delete(subscription: sub) } }
        if muted, let sub { try store.setTopicMute(until: .distantFuture, subscription: sub) }
        if duplicate {
            let message = Message(id: "authpoll1234", time: 1_700_000_000, event: "message", topic: topic, message: "Already shown")
            store.save(notificationsFromMessages: [message], withSubscription: sub!)
            store.recordPresentation(message: message, baseUrl: base)
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "PollFallbackSoundTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let library = TopicSoundLibrary(defaults: defaults, container: root)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        if custom, let sub {
            try TopicSoundImporter.installBuiltins(library: library)
            library.setChoice(TopicSound.builtins[0].id, for: sub.objectID.uriRepresentation().absoluteString)
        }
        if quiet { var hours = QuietHours(); hours.enabled = true; hours.start = 0; hours.end = 0; hours.save() }
        let content = UNMutableNotificationContent()
        content.title = "Raw poll probe"
        content.body = rawBody ?? "New message"
        // Exact server presentation shape: mutable alert, no aps.sound or interruption-level.
        content.userInfo = ["id": "authpoll1234", "time": "1700000000", "event": direct ? "message" : "poll_request",
                            "topic": topic, "poll_id": "authpoll1234", "base_url": base, "message": rawBody ?? "Direct probe"]
        if let encoding { content.userInfo["encoding"] = encoding }
        if let priority { content.userInfo["priority"] = String(priority) }
        XCTAssertNil(content.sound)
        let service = NotificationService()
        service.soundLibrary = library
        let delivered = expectation(description: "final NSE sound")
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { output in
            if let expectedBody { XCTAssertEqual(output.body, expectedBody) }
            let silent = muted || duplicate || quiet
            let expected: UNNotificationInterruptionLevel = silent || (priority ?? 3) <= 2 ? .passive : (priority ?? 3) >= 4 ? .timeSensitive : .active
            XCTAssertEqual(output.interruptionLevel, expected)
            if silent { XCTAssertNil(output.sound) }
            else if custom, let sound = output.sound {
                let data = try! NSKeyedArchiver.archivedData(withRootObject: sound, requiringSecureCoding: true)
                let plist = try! PropertyListSerialization.propertyList(from: data, format: nil) as! [String: Any]
                XCTAssertTrue((plist["$objects"] as! [Any]).contains { ($0 as? String) == TopicSound.builtins[0].id })
            } else { XCTAssertEqual(output.sound, .default) }
            print("POLL_SOUND topic=\(topic) priority=\(priority.map(String.init) ?? "nil") direct=\(direct) expiry=\(expire) quiet=\(silent) sound=\(String(describing: output.sound)) level=\(output.interruptionLevel.rawValue) body=\(output.body)")
            delivered.fulfill()
            onDelivered()
        }
        if expire { service.serviceExtensionTimeWillExpire() }
        wait(for: [delivered], timeout: deliveryTimeout)
        withExtendedLifetime(service) {}
    }

    func testIndependentTestStoreCannotStallMutedPollFallback() throws {
        // Each /dev/null Store has its own SQLite database. Hold an unrelated test store's
        // scheduler callback, rather than relying on a slow Notification Center or a sleep.
        let unrelated = Store(inMemory: true)
        let message = Message(id: "held-by-another-test", time: 1_700_000_000,
                              event: "message", topic: "unrelated")
        let entered = expectation(description: "unrelated scheduler is pending")
        let released = expectation(description: "unrelated scheduler cancelled")
        let handoff = expectation(description: "fallback eventually drained")
        let cancel = unrelated.deliverAlert(message: message, baseUrl: "https://unrelated.example",
            delivery: { _ in entered.fulfill() }, completion: { released.fulfill() })
        wait(for: [entered], timeout: 2)
        defer {
            cancel()
            wait(for: [released, handoff], timeout: 3)
        }
        // This is the original muted HTTP-500 flow. Its handoff must complete while the
        // independent scheduler is still held. Cleanup releases it even on the RED version.
        try check(topic: "status500", muted: true, deliveryTimeout: 1,
                  onDelivered: { handoff.fulfill() })
    }

    func testRefusedAndFailedPollsHaveDefaultSound() throws {
        for topic in ["status401", "status403", "status500"] { try check(topic: topic) }
        try check(topic: "status429", deliveryTimeout: 12) // asked again for up to 8 s
    }
    func testExpiryAndUnknownTopicHaveDefaultSound() throws {
        try check(topic: "pending", expire: true)
        try check(topic: "unknown", subscribed: false)
        try check(topic: "unknown-encoded", subscribed: false,
                  rawBody: Data("Decoded fallback".utf8).base64EncodedString(), encoding: "base64", expectedBody: "Decoded fallback")
        let encrypted = try TopicEncryption.encrypt(Data("Secret fallback".utf8), key: Data(repeating: 7, count: 32))
        try check(topic: "unknown-encrypted", subscribed: false,
                  rawBody: encrypted, expectedBody: TopicEncryption.lockedPlaceholder)
    }
    func testFallbackHonorsPriorityIncludingMissingRelayPriority() throws {
        for priority in [nil, 1, 2, 4, 5] { try check(topic: "status500", priority: priority) }
    }
    func testFallbackPreservesTopicSound() throws { try check(topic: "status500", custom: true) }
    func testMuteQuietHoursAndDuplicateStillSilenceFailureAndExpiry() throws {
        for expire in [false, true] {
            try check(topic: expire ? "pending" : "status500", expire: expire, muted: true)
            try check(topic: expire ? "pending" : "status401", expire: expire, duplicate: true)
            try check(topic: expire ? "pending" : "status500", expire: expire, quiet: true)
            QuietHours().save()
        }
    }
    func testPlainMessageAndFetchedMessageKeepSameSound() throws {
        try check(topic: "success", direct: true)
        try check(topic: "success")
    }

    func testPollRequestSaveFailurePreservesTopicPlaceholderAndSound() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        _ = store.saveSubscription(baseUrl: base, topic: "ops")
        // Leave an unsaved invalid row in the context so store.ingest's context.save() throws.
        let invalid = ntfy.Notification(context: store.context)
        invalid.id = "bad-row"
        invalid.priority = 99

        let content = UNMutableNotificationContent()
        content.title = "Raw poll probe"
        content.body = "You have a new message"
        content.userInfo = [
            "id": "poll-savefail-1", "time": "1700000000", "event": "poll_request",
            "topic": "ops", "poll_id": "poll-savefail-1", "base_url": base
        ]
        XCTAssertNil(content.sound)

        let service = NotificationService()
        service.makeStore = { store }
        service.fetchSingleMessage = { _, topic, id, _, _, done in
            done(Message(id: id, time: 1_700_000_000, event: "message", topic: topic, message: "Alert body", priority: 4), nil)
            return nil
        }

        let delivered = expectation(description: "delivered safe alerting fallback")
        var output: UNNotificationContent?
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { result in
            output = result
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
        withExtendedLifetime(service) {}

        let result = try XCTUnwrap(output)
        XCTAssertEqual(result.sound, .default, "save failure must not drop the alerting sound")
        XCTAssertNotEqual(result.title, "Raw poll probe", "save failure must preserve the topic-named placeholder, not raw poll_request content")
        XCTAssertNotEqual(result.body, "You have a new message", "save failure must not deliver the raw poll_request wake body")
        XCTAssertNotEqual(result.interruptionLevel, .passive)
    }
}

private final class PollFallbackSoundHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.auth-http")
    private var connections: [NWConnection] = []
    // Listener callbacks, receive callbacks and stop all serialize on queue.
    private var stopped = false
    private let checkRequestLine: (String, Bool) -> Void
    private let connectionAccepted: () -> Void
    private let receiveCompleted: () -> Void
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(checkRequestLine: @escaping (String, Bool) -> Void = { line, valid in XCTAssertTrue(valid, line) },
         connectionAccepted: @escaping () -> Void = {}, receiveCompleted: @escaping () -> Void = {}) throws {
        self.checkRequestLine = checkRequestLine
        self.connectionAccepted = connectionAccepted
        self.receiveCompleted = receiveCompleted
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start(ready: @escaping () -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            if case .ready = state { ready() }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self, !self.stopped else { connection.cancel(); return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receiveRequest(on: connection)
            self.connectionAccepted()
        }
        listener.start(queue: queue)
    }

    private func receiveRequest(on connection: NWConnection, buffered: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
            guard !self.stopped else { self.receiveCompleted(); return }
            var request = buffered
            request.append(data ?? Data())
            guard let delimiter = request.range(of: Data("\r\n".utf8)) else {
                if !complete, error == nil, let data, !data.isEmpty, request.count < 65536 {
                    self.receiveRequest(on: connection, buffered: request)
                } else {
                    // EOF/cancellation before a request line is not a malformed HTTP request.
                    connection.cancel()
                    self.receiveCompleted()
                }
                return
            }
            defer { self.receiveCompleted() }
            let line = String(decoding: request[..<delimiter.lowerBound], as: UTF8.self)
            self.checkRequestLine(line, line.contains("poll=1&id=authpoll1234"))
            if line.contains("/pending/") { return }
            if line.contains("/success/") {
                let body = Data("{\"id\":\"authpoll1234\",\"time\":1700000000,\"event\":\"message\",\"topic\":\"success\",\"message\":\"Fetched probe\",\"priority\":3}\n".utf8)
                var response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(body)
                connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
                return
            }
            let status = line.contains("status401") ? 401 : line.contains("status403") ? 403 : line.contains("status429") ? 429 : 500
            print("NSE_AUTH_HTTP \(line) response=\(status)")
            let response = Data("HTTP/1.1 \(status) Refused\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
            connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}

private final class ReconcileStubHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.reconcile-http")
    private let body: Data
    private var connections: [NWConnection] = []
    private var stopped = false
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init(ndjson: String) throws {
        self.body = Data(ndjson.utf8)
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start(ready: @escaping () -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            if case .ready = state { ready() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self, !self.stopped else { conn.cancel(); return }
            self.connections.append(conn)
            conn.start(queue: self.queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                var response = Data("HTTP/1.1 200 OK\r\nContent-Type: application/x-ndjson\r\nContent-Length: \(self.body.count)\r\nConnection: close\r\n\r\n".utf8)
                response.append(self.body)
                conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: queue)
    }

    func stop() {
        queue.sync {
            stopped = true
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}

final class NotificationServiceReconcileAuditTests: XCTestCase {
    private var quietBefore: QuietHours!

    override func setUp() {
        super.setUp()
        quietBefore = QuietHours.load()
        QuietHours().save()
    }

    override func tearDown() {
        quietBefore.save()
        super.tearDown()
    }

    func testReconcileClaimsAndMarksLatestEventID() throws {
        let topic = "rec-\(UUID().uuidString.prefix(8).lowercased())"
        let ndjson = """
        {"id":"rec-v0","time":1700000200,"event":"message","topic":"\(topic)","message":"Zero","sequence_id":"rec-seq"}
        {"id":"rec-v1","time":1700000200,"event":"message","topic":"\(topic)","message":"First","sequence_id":"rec-seq"}
        {"id":"rec-v2","time":1700000200,"event":"message","topic":"\(topic)","message":"Second","sequence_id":"rec-seq"}
        """
        let server = try ReconcileStubHTTPServer(ndjson: ndjson)
        let ready = expectation(description: "reconcile server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        defer { server.stop() }

        let base = "http://127.0.0.1:\(server.port)"
        let store = Store.shared
        let sub = store.saveSubscription(baseUrl: base, topic: topic)
        defer { _ = store.delete(subscription: sub) }

        // Seed v0 at the same Unix second so incoming v1 triggers .reconcile(poll).
        let v0 = Message(id: "rec-v0", time: 1_700_000_200, event: "message", topic: topic, message: "Zero", sequenceID: "rec-seq")
        _ = store.ingest(pushedMessage: v0, baseUrl: base, topic: topic)

        let v1 = Message(id: "rec-v1", time: 1_700_000_200, event: "message", topic: topic, message: "First", sequenceID: "rec-seq")
        let v2 = Message(id: "rec-v2", time: 1_700_000_200, event: "message", topic: topic, message: "Second", sequenceID: "rec-seq")

        let content = UNMutableNotificationContent()
        content.title = "New message"
        content.body = "New message"
        content.userInfo = [
            "id": "poll-req-1",
            "time": "1700000200",
            "event": "poll_request",
            "topic": topicHash(baseUrl: base, topic: topic),
            "poll_id": "rec-v1"
        ]

        let service = NotificationService()
        service.fetchSingleMessage = { _, _, _, _, _, done in
            done(v1, nil)
            return nil
        }

        let delivered = expectation(description: "reconciled NSE delivery")
        var deliveredContent: UNNotificationContent?
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { output in
            deliveredContent = output
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
        withExtendedLifetime(service) {}

        XCTAssertEqual(deliveredContent?.body, "Second")
        XCTAssertTrue(
            store.wasAlerted(message: v2, baseUrl: base),
            "reconciled NSE delivery must mark latest event ID (rec-v2) alerted, not stale rec-v1"
        )
    }

    func testPostFetchStoreIngestFailurePreservesResolvedTopicMetadata() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let base = "https://self.example"
        let topic = "routed-topic"
        let sub = store.saveSubscription(baseUrl: base, topic: topic)
        let hashed = topicHash(baseUrl: base, topic: topic)

        let content = UNMutableNotificationContent()
        content.title = "New message"
        content.body = "New message"
        content.userInfo = [
            "id": "poll-req-2",
            "time": "1700000300",
            "event": "poll_request",
            "topic": hashed,
            "poll_id": "msg-2"
        ]

        let service = NotificationService()
        service.makeStore = { store }
        service.fetchSingleMessage = { _, _, _, _, _, done in
            // Make post-fetch store.ingest(...) return nil (simulating store save failure / unavailable row).
            _ = store.delete(subscription: sub)
            let fetched = Message(id: "msg-2", time: 1_700_000_300, event: "message", topic: topic, message: "Fetched body")
            done(fetched, nil)
            return nil
        }

        let delivered = expectation(description: "fallback NSE delivery")
        var output: UNNotificationContent?
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { result in
            output = result
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
        withExtendedLifetime(service) {}

        XCTAssertEqual(output?.userInfo["topic"] as? String, topic, "post-fetch ingest failure must keep resolved topic name for tap routing")
        XCTAssertEqual(output?.userInfo["base_url"] as? String, base, "post-fetch ingest failure must keep resolved base_url for tap routing")
    }
}
private final class DelayedImageHTTPServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "ntfy.tests.delayed-image-http")
    private var connections: [NWConnection] = []
    private var pendingResponses: [() -> Void] = []
    private var released = false
    private var notifiedRequest = false
    private var stopped = false
    let onRequestReceived: () -> Void
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    // Valid 1x1 PNG bytes.
    private static let pngBytes = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+ip1sAAAAASUVORK5CYII=")!

    init(onRequestReceived: @escaping () -> Void) throws {
        self.onRequestReceived = onRequestReceived
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: params)
    }

    func start(ready: @escaping () -> Void) {
        listener.stateUpdateHandler = { [weak self] state in
            guard let self, !self.stopped else { return }
            if case .ready = state { ready() }
        }
        listener.newConnectionHandler = { [weak self] conn in
            guard let self, !self.stopped else { conn.cancel(); return }
            self.connections.append(conn)
            conn.start(queue: self.queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                guard let data, !data.isEmpty else { return }
                let send = {
                    let body = Self.pngBytes
                    var response = Data("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
                    response.append(body)
                    conn.send(content: response, completion: .contentProcessed { _ in conn.cancel() })
                }
                if self.released {
                    send()
                } else {
                    self.pendingResponses.append(send)
                }
                if !self.notifiedRequest {
                    self.notifiedRequest = true
                    self.onRequestReceived()
                }
            }
        }
        listener.start(queue: queue)
    }

    func releaseResponse() {
        queue.async {
            self.released = true
            let responses = self.pendingResponses
            self.pendingResponses.removeAll()
            responses.forEach { $0() }
        }
    }

    func stop() {
        queue.sync {
            stopped = true
            pendingResponses.removeAll()
            listener.cancel()
            connections.forEach { $0.cancel() }
            connections.removeAll()
        }
    }
}

final class NotificationContentAttachmentAuditTests: XCTestCase {
    func testAttachImageCallsCompletionAndPreservesLiveFileWhenStillNeededBecomesFalse() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-attach-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        AttachmentFileStore.attachmentsDirectoryOverride = dir
        defer {
            AttachmentFileStore.attachmentsDirectoryOverride = nil
            try? FileManager.default.removeItem(at: dir)
        }

        let previousAutoDownload = Store.shared.getAttachmentAutoDownloadMaxSize()
        Store.shared.saveAttachmentAutoDownloadMaxSize(Store.autoDownload5MB)
        defer { Store.shared.saveAttachmentAutoDownloadMaxSize(previousAutoDownload) }

        let requestArrived = expectation(description: "image request arrived")
        let server = try DelayedImageHTTPServer { requestArrived.fulfill() }
        let ready = expectation(description: "image server ready")
        server.start { ready.fulfill() }
        wait(for: [ready], timeout: 5)
        defer { server.stop() }

        let base = "http://127.0.0.1:\(server.port)"
        let topic = "img-\(UUID().uuidString.prefix(8).lowercased())"
        let sub = Store.shared.saveSubscription(baseUrl: base, topic: topic)
        Store.shared.context.performAndWait {
            sub.mutedUntil = Date.distantFuture
            try? Store.shared.context.save()
        }
        defer { _ = Store.shared.delete(subscription: sub) }

        let remoteUrl = "\(base)/file/photo.png"
        let attachment = MessageAttachment(name: "photo.png", type: "image/png", size: 68, expires: nil, url: remoteUrl)
        let msg = Message(id: "late-img-1", time: 1_700_000_500, event: "message", topic: topic, message: "Pic", attachment: attachment)
        Store.shared.save(notificationsFromMessages: [msg], withSubscription: sub)

        let lock = NSLock()
        var needed = true
        let content = UNMutableNotificationContent()
        let completionCalled = expectation(description: "attachImageIfNeeded must always invoke completionHandler")
        content.attachImageIfNeeded(
            message: msg,
            baseUrl: base,
            user: nil,
            timeout: 5,
            stillNeeded: {
                lock.lock(); defer { lock.unlock() }
                return needed
            },
            completionHandler: {
                completionCalled.fulfill()
            }
        )

        wait(for: [requestArrived], timeout: 5)

        // Simulate foreground app concurrently recording the downloaded attachment on the Core Data row,
        // and the background wake expiring (stillNeeded -> false) right before our download finishes.
        let expectedLocalPath = dir.appendingPathComponent("late-img-1-photo.png").path
        Store.shared.completeAttachmentDownload(notificationID: msg.id, localPath: expectedLocalPath, resolvedType: "image/png", resolvedSize: 68)
        lock.lock(); needed = false; lock.unlock()
        server.releaseResponse()

        wait(for: [completionCalled], timeout: 3)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: expectedLocalPath),
            "late stillNeeded()==false path must not delete an attachment file referenced by a live Core Data row"
        )
    }
}

/// REVIEW-ROUND2 S-D: an agent's ack that can't be stored (no subscription here, or a failed save)
/// still arrives as a quiet receipt, never a sounding banner, and never as ciphertext.
final class AckFallbackTests: XCTestCase {
    private func deliver(_ content: UNMutableNotificationContent, store: Store) throws -> UNNotificationContent {
        let service = NotificationService()
        service.makeStore = { store }
        let delivered = expectation(description: "delivered")
        var output: UNNotificationContent?
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)) { result in
            output = result
            delivered.fulfill()
        }
        wait(for: [delivered], timeout: 5)
        withExtendedLifetime(service) {}
        return try XCTUnwrap(output)
    }

    private func content(_ body: String, base: String, tags: String) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = "ops"
        content.body = body
        content.sound = .default // what an APNs payload with a sound gives the extension
        content.userInfo = ["id": "m-\(UUID().uuidString.prefix(8))", "time": "1700000000", "event": "message",
                            "topic": "ops", "base_url": base, "message": body, "tags": tags, "sequence_id": "deploy"]
        return content
    }

    /// R3 N-2. Red before: the fallback installed first kept an ack's sound, so an extension that
    /// expired before the store opened delivered the ack audibly.
    func testAnAckExpiringBeforeTheStoreOpensIsSilent() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let service = NotificationService()
        service.processingBudget = 0.1
        service.makeStore = { Thread.sleep(forTimeInterval: 0.5); return store } // a slow cold open
        let delivered = expectation(description: "delivered at the deadline")
        var output: UNNotificationContent?
        service.didReceive(UNNotificationRequest(identifier: UUID().uuidString,
                                                 content: content("\u{2713} Got: Approve", base: "https://agents.example", tags: "ack"),
                                                 trigger: nil)) { output = $0; delivered.fulfill() }
        wait(for: [delivered], timeout: 5)
        withExtendedLifetime(service) {}
        let result = try XCTUnwrap(output)
        XCTAssertNil(result.sound, "an ack makes no sound, even from the first fallback")
        XCTAssertEqual(result.interruptionLevel, .passive)
    }

    func testAnAckThatCantBeStoredIsSilentAndNeverCiphertext() throws {
        let base = "https://agents.example"
        let key = try XCTUnwrap(TopicEncryption.deriveKey(password: "ack-secret", topicUrl: topicUrl(baseUrl: base, topic: "ops")))
        let jwe = try TopicEncryption.encrypt(TopicEncryption.payload(message: "Got: Approve", title: "", priority: 3, tags: ["ack"]), key: key)

        // No subscription here (unsubscribed while the server still forwards), and a save that fails.
        let unknown = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        unknown.saveNotificationRetention(.forever)
        let failing = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        failing.saveNotificationRetention(.forever)
        _ = failing.saveSubscription(baseUrl: base, topic: "ops")
        // An invalid unsaved row makes the ingest's context.save() throw; its rollback removes the
        // row, so it is put back before every delivery.
        let breakSave = {
            let invalid = ntfy.Notification(context: failing.context)
            invalid.id = "bad-row"
            invalid.priority = 99
        }

        for (name, store) in [("unknown subscription", unknown), ("failed save", failing)] {
            for body in ["\u{2713} Got: Approve", jwe] {
                if store === failing { breakSave() }
                let result = try deliver(content(body, base: base, tags: "ack"), store: store)
                XCTAssertNil(result.sound, "\(name): an ack that can't be stored must make no sound")
                XCTAssertEqual(result.interruptionLevel, .passive, "\(name): an ack that can't be stored must not light the screen")
                XCTAssertFalse(TopicEncryption.isEncrypted(result.body) || result.body.contains(jwe),
                               "\(name): an ack that can't be stored must never show ciphertext")
            }
            // The same path for an ordinary message still alerts: the silence above is the ack's.
            if store === failing { breakSave() }
            let plain = try deliver(content("Build finished", base: base, tags: "agent"), store: store)
            XCTAssertNotNil(plain.sound, "\(name): the same path still alerts an ordinary message")
        }
    }
}
