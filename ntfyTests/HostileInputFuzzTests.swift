// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import Foundation
import UniformTypeIdentifiers
import UserNotifications
import XCTest
@testable import ntfy

/// Runs `work` again, up to three times in all, only while it stays over `budget`, and returns its
/// result with the fastest time. A GitHub runner stall (0.82 s once for a 200-character Markdown
/// message, 0.77 s for one Actions case) passes on the next try; a real blowup is over budget every
/// time. Use it only for work that is safe to repeat and has no cache that would make a retry cheaper:
/// pure parsing, formatting, decoding or scaling of the same input, with asserts kept outside `work`.
func fastestRun<T>(under budget: TimeInterval, _ work: () throws -> T) rethrows -> (T, TimeInterval) {
    var best = TimeInterval.infinity
    var result: T?
    for _ in 0..<3 {
        let start = ProcessInfo.processInfo.systemUptime
        let value = try work()
        best = min(best, ProcessInfo.processInfo.systemUptime - start)
        result = value
        if best < budget { break }
    }
    return (result!, best)
}

/// For loops whose cases can't run twice. A hosted runner that freezes (14 s once) makes a few random
/// cases slow; input the code can't handle is one of a few kinds each loop repeats, so it makes every
/// case of its kind slow. Three slow cases are let through.
struct SlowCases {
    private var found: [String] = []

    mutating func note(_ i: Int, since start: TimeInterval, limit: TimeInterval) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        if elapsed >= limit { found.append("case \(i): \(elapsed)s") }
    }

    func check(_ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(found.count, 3, "\(what) was slow in \(found)", file: file, line: line)
    }
}

// MARK: - 1. Wire Messages, Poll / NDJSON Parsers & Core Data Deduplication

final class HostileMessageAndPollTests: XCTestCase {
    private var store: Store!

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)
    }

    override func tearDown() {
        store = nil
        super.tearDown()
    }

    func testFuzzWireMessageJSONDecodingAndFormatting() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x1001)
        let cases = 300
        let decoder = JSONDecoder()

        for i in 0..<cases {
            let payload = HostileCorpus.hostileMessageJSON(rng: &rng, index: i)
            let (clamped, elapsed) = fastestRun(under: 1.0) { () -> Int16? in
                guard let msg = try? decoder.decode(Message.self, from: payload) else { return nil }
                // Round-trip userInfo and date formatting must never crash or hang.
                let info = msg.toUserInfo()
                _ = Message.from(userInfo: info)
                _ = Message.localizedBody(msg.message, contentType: msg.contentType)
                let date = Date(timeIntervalSince1970: TimeInterval(msg.time))
                _ = ntfy.Notification.shortDateTime(for: date)
                _ = ntfy.Notification.daySectionTitle(for: date)
                _ = ntfy.Notification.topicListTime(for: date)
                _ = msg.attachment?.isImageAttachment()
                _ = msg.attachment?.displayName()
                _ = msg.attachment?.isExpired()
                _ = msg.attachment?.systemImageName()
                return Store.clampPriority(msg.priority)
            }
            if let clamped {
                XCTAssertTrue((1...5).contains(clamped), "case \(i): priority clamp out of range")
            }
            XCTAssertLessThan(elapsed, 1.0, "case \(i): Message JSON decode/format exceeded 1s budget (\(elapsed)s)")
        }
    }

    func testFuzzMessageFromUserInfoAndNormalizedBody() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x1002)
        let cases = 300

        for i in 0..<cases {
            let info = HostileCorpus.hostileUserInfo(rng: &rng, index: i, topic: "fuzz-topic", baseUrl: "https://example.invalid")
            // Also fuzz normalizedBody directly with hostile strings and encodings (drawn before the
            // timed work so a retry re-times the same input).
            let rawBody = HostileCorpus.randomString(rng: &rng, maxLen: 512)
            let enc = rng.pick([nil, "", "base64", "BASE64", "gzip", "jwe", "utf-8", HostileCorpus.randomString(rng: &rng, maxLen: 16)])
            let (ids, elapsed) = fastestRun(under: 0.5) { () -> (String?, String)? in
                var ids: (String?, String)?
                if let msg = Message.from(userInfo: info) {
                    ids = (msg.toUserInfo()["id"] as? String, msg.id)
                    _ = Message.normalizedDisplayBody(msg.message, encoding: info["encoding"] as? String)
                }
                _ = Message.normalizedBody(rawBody, encoding: enc)
                _ = Message.normalizedDisplayBody(rawBody, encoding: enc)
                return ids
            }
            if let (reencodedID, id) = ids {
                XCTAssertEqual(reencodedID, id, "case \(i): id mismatch on toUserInfo")
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): Message.from(userInfo:) exceeded 0.5s budget")
        }
    }

    func testFuzzSingleMessageNDJSONAndPollResponses() throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x1003)
        let cases = 300

        // Part A: ApiService.singleMessage(from:id:) direct fuzzing (250 cases)
        for i in 0..<250 {
            let data: Data
            let targetID = "target-\(i)"
            switch i % 10 {
            case 0:
                data = HostileCorpus.randomBytes(rng: &rng, maxLen: 512)
            case 1:
                // Valid NDJSON with CRLF, leading/trailing blank lines, keepalive + target
                let line1 = #"{"id":"k1","time":1700000000,"event":"keepalive","topic":"t"}"#
                let line2 = #"{"id":"\#(targetID)","time":1700000001,"event":"message","topic":"t","message":"ok"}"#
                data = Data("\r\n  \r\n\(line1)\r\n\(line2)\r\n".utf8)
            case 2:
                // Valid JSON string containing raw UTF-8 U+2028 / U+2029 (legal RFC 8259 JSON!)
                let line = "{\"id\":\"\(targetID)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"t\",\"message\":\"before\u{2028}after\"}\n"
                data = Data(line.utf8)
            case 3:
                // UTF-8 BOM prefix before valid JSON
                var d = Data([0xEF, 0xBB, 0xBF])
                d.append(Data("{\"id\":\"\(targetID)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"t\",\"message\":\"bom\"}\n".utf8))
                data = d
            case 4:
                // Corrupt line followed by valid target line
                data = Data("not json\n{\"id\":\"\(targetID)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"t\",\"message\":\"recovered\"}\n".utf8)
            case 5:
                // Multiple lines with duplicate IDs (first should match, no crash)
                let l = "{\"id\":\"\(targetID)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"t\",\"message\":\"dup\"}\n"
                data = Data((l + l + l).utf8)
            case 6:
                // Target id with non-message event (message_delete)
                data = Data("{\"id\":\"\(targetID)\",\"time\":1700000001,\"event\":\"message_delete\",\"topic\":\"t\"}\n".utf8)
            case 7:
                // Empty / whitespace only -> must throw PollEmptyResult
                data = Data(rng.pick(["", " ", "\n\n\r\n", "\t  \n"]).utf8)
            case 8:
                // Large multi-line NDJSON (200 lines)
                var lines: [String] = []
                for j in 0..<200 {
                    lines.append("{\"id\":\"m-\(j)\",\"time\":\(1_700_000_000 + j),\"event\":\"message\",\"topic\":\"t\",\"message\":\"line \(j)\"}")
                }
                data = Data(lines.joined(separator: "\n").utf8)
            default:
                data = HostileCorpus.hostileMessageJSON(rng: &rng, index: i)
            }

            let (result, elapsed) = fastestRun(under: 0.5) { try? ApiService.singleMessage(from: data, id: targetID) }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): singleMessage exceeded 0.5s")

            if i % 10 == 2 {
                XCTAssertNotNil(result, "case \(i): valid JSON containing U+2028 line separator failed singleMessage decoding")
            }
            if i % 10 == 7 {
                XCTAssertThrowsError(try ApiService.singleMessage(from: data, id: targetID)) { err in
                    XCTAssertTrue(err is PollEmptyResult, "case \(i): whitespace-only 200 should be PollEmptyResult, got \(err)")
                }
            }
        }

        // Part B: Loopback HTTP server for ApiService.poll, checkAuth, accountTopics (50 cases)
        let server = try HostileLoopbackServer()
        let foreignTrap = try HostileLoopbackServer()
        try server.startAndWait()
        try foreignTrap.startAndWait()
        defer { server.stop(); foreignTrap.stop() }

        let creds = InMemoryCredentialStore()
        XCTAssertTrue(creds.setHTTPHeaders(["X-Secret": "top-secret-token"], baseUrl: server.baseURL))
        let api = ApiService(credentialStore: creds)
        let sub = store.saveSubscription(baseUrl: server.baseURL, topic: "poll-fuzz")
        let basePollReq = try XCTUnwrap(store.pollRequest(for: sub))

        for i in 0..<50 {
            server.resetRequests()
            foreignTrap.resetRequests()
            switch i % 10 {
            case 0:
                // 302 redirect to foreign host: credentials and custom headers MUST be stripped!
                server.responder = { _ in
                    HostileLoopbackServer.httpResponse(status: 302, headers: ["Location": "\(foreignTrap.baseURL)/stolen"])
                }
                foreignTrap.responder = { _ in
                    HostileLoopbackServer.httpResponse(status: 200, body: Data())
                }
            case 1:
                // 200 with HTML error page (proxy captive portal)
                server.responder = { _ in
                    HostileLoopbackServer.httpResponse(status: 200, headers: ["Content-Type": "text/html"], body: Data("<html><body>Login</body></html>".utf8))
                }
            case 2:
                // 200 with invalid UTF-8 bytes
                let bytes = HostileCorpus.invalidUTF8Samples[i % HostileCorpus.invalidUTF8Samples.count]
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: bytes) }
            case 3:
                // 200 with NDJSON containing a valid JSON string with U+2028
                let body = Data("{\"id\":\"u2028-\(i)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"poll-fuzz\",\"message\":\"a\u{2028}b\"}\n".utf8)
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: body) }
            case 4:
                // 200 with NDJSON containing a blank / space-only line between messages
                let body = Data("{\"id\":\"sp1-\(i)\",\"time\":1700000001,\"event\":\"message\",\"topic\":\"poll-fuzz\",\"message\":\"a\"}\n   \n{\"id\":\"sp2-\(i)\",\"time\":1700000002,\"event\":\"message\",\"topic\":\"poll-fuzz\",\"message\":\"b\"}\n".utf8)
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: body) }
            case 5:
                // 429 with extreme Retry-After values
                let ra = rng.pick(["99999999999999999999999999", "-5", "NaN", "inf", "not-a-date", "0", "3600"])
                let cond = rng.pick(["time", "state-change", "request-change", "evil-cond", ""])
                server.responder = { _ in
                    HostileLoopbackServer.httpResponse(status: 429, headers: ["Retry-After": ra, "Retry-After-Condition": cond])
                }
            case 6:
                // 403 non-ntfy proxy refusal vs ntfy JSON refusal
                let body = rng.nextBool() ? Data("<html>Forbidden by WAF</html>".utf8) : Data(#"{"code":40301,"http":403,"error":"forbidden"}"#.utf8)
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 403, body: body) }
            case 7:
                // 200 with valid JSON + wrong topic + duplicate IDs
                let body = Data("""
                {"id":"d-\(i)","time":1700000001,"event":"message","topic":"poll-fuzz","message":"first"}
                {"id":"d-\(i)","time":1700000001,"event":"message","topic":"poll-fuzz","message":"second"}
                {"id":"x-\(i)","time":1700000002,"event":"message","topic":"other-topic","message":"cross"}
                """.utf8)
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: body) }
            case 8:
                // 500 with binary garbage
                let bytes = HostileCorpus.randomBytes(rng: &rng, maxLen: 128)
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 500, body: bytes) }
            default:
                // 200 empty body
                server.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: Data()) }
            }

            let done = expectation(description: "poll-\(i)")
            var polledMessages: [Message]?
            var polledError: Error?
            let req = PollRequest(subscriptionID: basePollReq.subscriptionID, baseUrl: server.baseURL,
                                  topicUrl: basePollReq.topicUrl, since: basePollReq.since,
                                  user: .basic(username: "alice", password: "secret"))
            api.poll(req, timeout: 3) { msgs, err in
                polledMessages = msgs
                polledError = err
                done.fulfill()
            }
            wait(for: [done], timeout: 5)

            if i % 10 == 0 {
                // Verify cross-origin redirect stripped BOTH Authorization and custom headers!
                for foreignReq in foreignTrap.requests {
                    XCTAssertNil(foreignReq.headers["authorization"], "case \(i): Authorization leaked on cross-origin redirect!")
                    XCTAssertNil(foreignReq.headers["x-secret"], "case \(i): custom header X-Secret leaked on cross-origin redirect!")
                }
            }
            if i % 10 == 3 {
                XCTAssertNotNil(polledMessages, "case \(i): valid NDJSON with U+2028 in message failed ApiService.poll (\(String(describing: polledError)))")
            }
            if i % 10 == 4 {
                XCTAssertNotNil(polledMessages, "case \(i): NDJSON with whitespace-only separator line failed ApiService.poll (\(String(describing: polledError)))")
            }
        }

        // Part C: checkAuth & accountTopics & ServerCapabilities & RetryDirective & PublishOptions.attachmentLimit
        for i in 0..<50 {
            let raw = HostileCorpus.randomBytes(rng: &rng, maxLen: 256)
            _ = ServerCapabilities.decode(raw)
            _ = PublishOptions.attachmentLimit(from: raw)
            let cond = rng.pick([nil, "time", "state-change", "request-change", "TIME", "bogus", HostileCorpus.randomString(rng: &rng, maxLen: 24)])
            let ra = rng.pick([nil, "", "0", "-1", "60", "999999999999999999999", "1e999", "NaN", "Wed, 21 Oct 2015 07:28:00 GMT", HostileCorpus.randomString(rng: &rng, maxLen: 32)])
            if let d = PollTiming.retryDelay(ra, now: Date()) {
                XCTAssertTrue(d.isFinite && d >= 0 && d <= 3600, "case \(i): retryDelay out of bounds: \(d)")
            }
            if let dir = RetryDirective.parse(condition: cond, retryAfter: ra) {
                if case .time(let secs) = dir {
                    XCTAssertTrue(secs.isFinite && secs >= 0, "case \(i): RetryDirective.time non-finite/negative: \(secs)")
                }
            }
        }
        XCTAssertEqual(cases, 300)
    }

    func testFuzzStoreDeduplicationAndSequenceInvariants() throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x1004)
        let sub = store.saveSubscription(baseUrl: "https://store-fuzz.invalid", topic: "main-topic")
        let cases = 200

        // Track every ID we feed; assert stored rows never contain duplicate IDs or wrong-topic rows.
        for i in 0..<cases {
            var batch: [Message] = []
            let count = 1 + rng.nextInt(5)
            for j in 0..<count {
                let idChoice = rng.pick([
                    "msg-\(i)", "msg-\(max(0, i - 1))", "msg-\(i)-\(j)",
                    "dup-fixed", "comma,id,\(i)", "", HostileCorpus.randomString(rng: &rng, maxLen: 24)
                ])
                let seqChoice: String? = rng.pick([nil, "", "seq-\(i % 15)", "seq,comma", idChoice])
                let topicChoice = rng.nextBool(probability: 0.85) ? "main-topic" : "foreign-topic"
                let eventChoice = rng.pick(["message", "message", "message", "message_clear", "message_delete", "keepalive", "open"])
                let timeChoice = rng.pick([Int64(1_700_000_000 + i), Int64(1_700_000_000 + (i / 3)), Int64(0), Int64(-1), Int64.min, Int64.max])
                let prioChoice: Int16? = rng.pick([nil, Int16.min, -1, 0, 1, 3, 5, 99, Int16.max])
                batch.append(Message(
                    id: idChoice,
                    time: timeChoice,
                    event: eventChoice,
                    topic: topicChoice,
                    message: HostileCorpus.randomString(rng: &rng, maxLen: 120),
                    title: HostileCorpus.randomString(rng: &rng, maxLen: 40),
                    priority: prioChoice,
                    tags: rng.nextBool() ? [HostileCorpus.randomString(rng: &rng, maxLen: 20)] : nil,
                    sequenceID: seqChoice
                ))
            }
            if i % 3 == 0 {
                for m in batch {
                    _ = store.ingest(pushedMessage: m, baseUrl: "https://store-fuzz.invalid", topic: "main-topic")
                }
            } else {
                _ = store.save(notificationsFromMessages: batch, withSubscription: sub)
            }
        }

        // Assert Store invariants across all persisted rows!
        let fetched: [ntfy.Notification] = try store.context.performAndWait {
            let req = ntfy.Notification.fetchRequest()
            req.predicate = NSPredicate(format: "subscription == %@", sub)
            return try store.context.fetch(req)
        }
        var seenIDs = Set<String>()
        var seenSequences = Set<String>()
        for row in fetched {
            let rowID = row.id ?? ""
            XCTAssertTrue(seenIDs.insert(rowID).inserted, "Duplicate notification ID stored in Core Data: \(rowID)")
            let seq = (row.sequenceID?.isEmpty == false ? row.sequenceID! : rowID)
            XCTAssertTrue(seenSequences.insert(seq).inserted, "Duplicate active sequence stored in Core Data: \(seq)")
            XCTAssertTrue((1...5).contains(row.priority), "Out-of-range priority persisted: \(row.priority)")
        }

        // Also explicitly check comma-containing message ID replay / re-save in same second!
        let sub2 = store.saveSubscription(baseUrl: "https://store-fuzz.invalid", topic: "comma-topic")
        let first = Message(id: "a,b", time: 1_700_000_100, event: "message", topic: "comma-topic", message: "v1", sequenceID: "s1")
        let second = Message(id: "c", time: 1_700_000_100, event: "message_delete", topic: "comma-topic", sequenceID: "s1")
        _ = store.save(notificationsFromMessages: [first, second], withSubscription: sub2)
        // Re-delivering old message "a,b" at the same second after delete must NOT revive it!
        let revived = store.save(notificationsFromMessages: [first], withSubscription: sub2)
        XCTAssertTrue(revived.isEmpty, "Comma-containing message ID 'a,b' bypassed SequenceState.seenIDs and revived a deleted sequence!")
    }
}

// MARK: - 2. NSE didReceive & End-to-End Encryption

final class HostileNSEAndEncryptionTests: XCTestCase {
    private var store: Store!
    private var secrets: InMemoryTopicSecretStore!
    private var creds: InMemoryCredentialStore!

    override func setUp() {
        super.setUp()
        secrets = InMemoryTopicSecretStore()
        creds = InMemoryCredentialStore()
        store = Store(inMemory: true, credentialStore: creds, topicSecrets: secrets)
        store.saveNotificationRetention(.forever)
    }

    override func tearDown() {
        store = nil
        secrets = nil
        creds = nil
        super.tearDown()
    }

    func testFuzzTopicEncryptionGarbageAndFailClosedInvariants() throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x2001)
        let baseUrl = "https://e2ee-fuzz.invalid"
        let topic = "secret-topic"
        let tUrl = topicUrl(baseUrl: baseUrl, topic: topic)
        let sub = store.saveSubscription(baseUrl: baseUrl, topic: topic)
        let key = try XCTUnwrap(TopicEncryption.deriveKey(password: "correct horse battery staple", topicUrl: tUrl))
        XCTAssertNotNil(store.setEncryptionPassword("correct horse battery staple", for: sub))

        let cases = 300
        for i in 0..<cases {
            let candidate: String
            switch i % 6 {
            case 0:
                candidate = HostileCorpus.hostileJWE(rng: &rng, index: i)
            case 1:
                candidate = HostileCorpus.randomString(rng: &rng, maxLen: 512)
            case 2:
                // Valid JWE with non-JSON / invalid UTF-8 plaintext encrypted with the REAL key
                let rawPlain = HostileCorpus.randomBytes(rng: &rng, maxLen: 256)
                candidate = (try? TopicEncryption.encrypt(rawPlain, key: key)) ?? ""
            case 3:
                // Valid JWE with wrong-typed JSON fields encrypted with the REAL key
                let rawJSON = HostileCorpus.hostileMessageJSON(rng: &rng, index: i)
                candidate = (try? TopicEncryption.encrypt(rawJSON, key: key)) ?? ""
            case 4:
                // Valid JWE encrypted with a WRONG key
                let wrongKey = Data(repeating: 0x5A, count: 32)
                candidate = (try? TopicEncryption.encrypt(Data("{\"message\":\"secret\"}".utf8), key: wrongKey)) ?? ""
            default:
                // Plaintext attacker injection on an encrypted topic
                candidate = "Plaintext injection \(i): \(HostileCorpus.randomString(rng: &rng, maxLen: 100))"
            }

            let outer = Message(
                id: "e2e-\(i)",
                time: Int64(1_700_000_000 + i),
                event: "message",
                topic: topic,
                message: candidate,
                title: "Outer Spoofed Title",
                priority: 5,
                tags: ["warning", "@spoof"],
                actions: [Action(id: "outer-act", action: "http", label: "Spoof", url: "https://evil.invalid/act", method: "POST", headers: nil, body: nil, clear: nil)],
                click: "https://evil.invalid/click",
                attachment: MessageAttachment(name: "evil.png", type: "image/png", size: 100, expires: nil, url: "https://evil.invalid/a.png"),
                icon: "https://evil.invalid/icon.png"
            )

            let ((ingested, unavailable), elapsed) = fastestRun(under: 0.5) {
                (TopicEncryption.ingest(outer, key: key, topicEncrypted: true),
                 // Key unavailable (e.g., before first unlock) must STILL fail closed: never .none!
                 TopicEncryption.ingest(outer, key: nil, topicEncrypted: true))
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): TopicEncryption.ingest exceeded 0.5s")
            switch ingested.encryption {
            case .none:
                XCTFail("case \(i): message on encrypted topic must NEVER be classified as .none (ordinary plaintext)")
            case .locked:
                // Outer spoofed metadata MUST be stripped on locked messages!
                XCTAssertNil(ingested.message.title, "case \(i): outer title survived on locked E2EE message")
                XCTAssertNil(ingested.message.tags, "case \(i): outer tags survived on locked E2EE message")
                XCTAssertNil(ingested.message.actions, "case \(i): outer actions survived on locked E2EE message")
                XCTAssertNil(ingested.message.click, "case \(i): outer click survived on locked E2EE message")
                XCTAssertNil(ingested.message.icon, "case \(i): outer icon survived on locked E2EE message")
                XCTAssertNil(ingested.message.attachment, "case \(i): outer attachment survived on locked E2EE message")
                XCTAssertEqual(ingested.message.message, TopicEncryption.lockedPlaceholder, "case \(i): locked body leaked ciphertext")
            case .decrypted:
                // Outer attachment MUST never survive decryption.
                XCTAssertNil(ingested.message.attachment, "case \(i): outer unauthenticated attachment survived on decrypted message")
                XCTAssertNotEqual(ingested.message.click, "https://evil.invalid/click", "case \(i): outer click leaked into decrypted message")
                XCTAssertNotEqual(ingested.message.icon, "https://evil.invalid/icon.png", "case \(i): outer icon leaked into decrypted message")
            case .unencrypted:
                // Plaintext on an encrypted topic MUST NOT be a valid JWE and MUST carry .unencrypted marker.
                XCTAssertFalse(TopicEncryption.isEncrypted(candidate), "case \(i): valid-shape JWE fell through as .unencrypted")
            }

            XCTAssertNotEqual(unavailable.encryption, .none, "case \(i): unavailable key fell open to .none")
            if TopicEncryption.isEncrypted(candidate) {
                XCTAssertEqual(unavailable.encryption, .locked, "case \(i): JWE with unavailable key must be locked")
            }
        }

        // Verify replay detection: same valid JWE re-posted under a new message ID must be dropped!
        let validJWE = try TopicEncryption.encrypt(EncryptedPayload(message: "launch codes"), key: key)
        let m1 = Message(id: "orig-1", time: 1_700_010_000, event: "message", topic: topic, message: validJWE)
        let m2 = Message(id: "replay-2", time: 1_700_010_001, event: "message", topic: topic, message: validJWE)
        let r1 = store.ingest(pushedMessage: m1, baseUrl: baseUrl, topic: topic)
        let r2 = store.ingest(pushedMessage: m2, baseUrl: baseUrl, topic: topic)
        XCTAssertNotNil(r1?.message, "original encrypted message should store")
        if case .replay? = r2 { /* expected */ } else { XCTFail("replayed encrypted message under new ID was not dropped as .replay") }

        // Verify publish to encrypted topic NEVER sends plaintext when encryption fails or message is too large!
        let hugePlain = String(repeating: "SECRET_DATA_", count: 500)
        let pubResult = ApiService.shared.buildPublishRequest(subscription: sub, user: nil, message: hugePlain, title: "Secret", encryptionKey: key)
        if case .success(let req) = pubResult {
            let bodyStr = String(decoding: req.httpBody ?? Data(), as: UTF8.self)
            XCTAssertFalse(bodyStr.contains("SECRET_DATA_"), "plaintext leaked in publish body on encrypted topic!")
            XCTFail("oversized encrypted publish should fail closed, not succeed")
        }
        // Invalid key length must fail closed, never fall back to plaintext!
        let badKeyResult = ApiService.shared.buildPublishRequest(subscription: sub, user: nil, message: "TOP_SECRET", title: "T", encryptionKey: Data([1, 2, 3]))
        if case .success = badKeyResult {
            XCTFail("invalid encryption key succeeded instead of failing closed!")
        }
    }

    func testFuzzNSEDidReceiveFallbackForeignHostAndBudget() throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x2002)
        let foreignTrap = try HostileLoopbackServer()
        let topicServer = try HostileLoopbackServer()
        try foreignTrap.startAndWait()
        try topicServer.startAndWait()
        defer { foreignTrap.stop(); topicServer.stop() }

        let topic = "nse-fuzz"
        let sub = store.saveSubscription(baseUrl: topicServer.baseURL, topic: topic)
        let encTopic = "nse-e2ee"
        let encSub = store.saveSubscription(baseUrl: topicServer.baseURL, topic: encTopic)
        let encUrl = topicUrl(baseUrl: topicServer.baseURL, topic: encTopic)
        let encKey = try XCTUnwrap(TopicEncryption.deriveKey(password: "nse-secret-pw", topicUrl: encUrl))
        XCTAssertNotNil(store.setEncryptionPassword("nse-secret-pw", for: encSub))
        _ = sub

        // Part A: encryptionSafeFallback must NEVER leak JWE ciphertext (including base64-encoded JWE!)
        let validJWE = try TopicEncryption.encrypt(EncryptedPayload(message: "private body"), key: encKey)
        for i in 0..<60 {
            let content = UNMutableNotificationContent()
            switch i % 6 {
            case 0:
                content.body = validJWE
                content.title = "Server Spoof Title"
            case 1:
                content.title = validJWE
                content.body = "innocent body"
            case 2:
                content.subtitle = validJWE
                content.body = "innocent body"
            case 3:
                // Base64-encoded JWE in userInfo["message"] with encoding=base64!
                content.body = Data(validJWE.utf8).base64EncodedString()
                content.userInfo = ["encoding": "base64", "message": Data(validJWE.utf8).base64EncodedString()]
            case 4:
                // JWE in userInfo["message"] while alert body is placeholder, encoding absent
                content.body = "New message"
                content.userInfo = ["message": validJWE]
            default:
                let jwe = HostileCorpus.hostileJWE(rng: &rng, index: i)
                content.body = jwe
                content.userInfo = HostileCorpus.hostileUserInfo(rng: &rng, index: i, topic: encTopic, baseUrl: topicServer.baseURL)
            }
            let safe = UNNotificationContent.encryptionSafeFallback(content)
            if i % 6 <= 3 {
                XCTAssertFalse(TopicEncryption.isEncrypted(safe.body), "case \(i): encryptionSafeFallback leaked JWE in body!")
                XCTAssertFalse(TopicEncryption.isEncrypted(safe.title), "case \(i): encryptionSafeFallback leaked JWE in title!")
                XCTAssertFalse(TopicEncryption.isEncrypted(safe.subtitle), "case \(i): encryptionSafeFallback leaked JWE in subtitle!")
                XCTAssertEqual(safe.body, TopicEncryption.lockedPlaceholder, "case \(i): expected locked placeholder")
                XCTAssertEqual(safe.title, "", "case \(i): server title leaked on encrypted fallback")
            }
        }

        // Part B: Drive NotificationService.didReceive directly with 140 hostile pushes
        // Assert: no crash, completes within time budget, contentHandler called exactly once,
        // no plaintext shown as ordinary on E2EE topic, no request to foreignTrap!
        foreignTrap.resetRequests()
        let cases = 140
        var slow = SlowCases()
        for i in 0..<cases {
            let service = NotificationService()
            service.makeStore = { self.store }
            service.processingBudget = 2.0

            // Intercept poll_request single-message fetches to check URL / query injection & avoid live network
            var capturedPollIDs: [String] = []
            service.fetchSingleMessage = { baseUrl, t, id, _, _, done in
                capturedPollIDs.append(id)
                XCTAssertEqual(normalizeBaseUrl(baseUrl), normalizeBaseUrl(topicServer.baseURL),
                               "case \(i): poll_request fetched unauthorized baseUrl \(baseUrl)")
                let msg = Message(id: "polled-\(i)", time: Int64(1_700_020_000 + i), event: "message", topic: t, message: "polled ok")
                done(msg, nil)
                return nil
            }

            let content = UNMutableNotificationContent()
            var info: [AnyHashable: Any]
            if i % 7 == 0 {
                // Plaintext injected onto E2EE topic
                info = [
                    "id": "nse-plain-\(i)", "time": String(1_700_020_000 + i),
                    "event": "message", "topic": encTopic, "base_url": topicServer.baseURL,
                    "message": "forged plaintext \(i)", "title": "Spoof"
                ]
            } else if i % 7 == 1 {
                // Valid JWE with wrong key on E2EE topic + outer spoofed fields
                let wrongKey = Data(repeating: 0x33, count: 32)
                let lockedJWE = try TopicEncryption.encrypt(EncryptedPayload(message: "locked"), key: wrongKey)
                info = [
                    "id": "nse-lock-\(i)", "time": String(1_700_020_000 + i),
                    "event": "message", "topic": encTopic, "base_url": topicServer.baseURL,
                    "message": lockedJWE, "title": "Outer Title",
                    "icon": "\(foreignTrap.baseURL)/avatar.png",
                    "tags": "agent,@evil",
                ]
            } else if i % 7 == 2 {
                // Unencrypted topic with agent @name and foreign icon URL -> MUST NOT contact foreignTrap!
                info = [
                    "id": "nse-ag-\(i)", "time": String(1_700_020_000 + i),
                    "event": "message", "topic": topic, "base_url": topicServer.baseURL,
                    "message": "hello from agent", "tags": "agent,@bot",
                    "icon": "\(foreignTrap.baseURL)/track.png",
                ]
            } else if i % 7 == 3 {
                // Message with foreign attachment_url pointing to foreignTrap -> check if NSE contacts foreign host!
                info = [
                    "id": "nse-att-\(i)", "time": String(1_700_020_000 + i),
                    "event": "message", "topic": topic, "base_url": topicServer.baseURL,
                    "message": "pic",
                    "attachment_name": "pic.png",
                    "attachment_type": "image/png",
                    "attachment_url": "\(foreignTrap.baseURL)/leak-\(i).png",
                ]
            } else {
                info = HostileCorpus.hostileUserInfo(rng: &rng, index: i, topic: topic, baseUrl: topicServer.baseURL)
                // Avoid real external internet calls from hostile oddURLs during random fuzzing by redirecting http(s) attachment URLs to foreignTrap
                if let attUrl = info["attachment_url"] as? String, attUrl.hasPrefix("http") {
                    info["attachment_url"] = "\(foreignTrap.baseURL)/fuzz-\(i).png"
                }
                if let iconUrl = info["icon"] as? String, iconUrl.hasPrefix("http") {
                    info["icon"] = "\(foreignTrap.baseURL)/icon-\(i).png"
                }
            }

            content.userInfo = info
            content.body = (info["message"] as? String) ?? "placeholder"
            let req = UNNotificationRequest(identifier: "req-\(i)", content: content, trigger: nil)

            let exp = expectation(description: "nse-\(i)")
            var deliveries = 0
            var deliveredContent: UNNotificationContent?
            // Timed once, not with fastestRun: didReceive fetches from the loopback servers and the
            // case counts deliveries, so a second run is a different request, not a re-timing.
            let start = ProcessInfo.processInfo.systemUptime
            service.didReceive(req) { output in
                deliveries += 1
                deliveredContent = output
                if deliveries == 1 { exp.fulfill() }
            }
            wait(for: [exp], timeout: 4.0)
            slow.note(i, since: start, limit: 3)
            XCTAssertEqual(deliveries, 1, "case \(i): contentHandler must be called exactly once")

            if i % 7 == 0 {
                XCTAssertEqual(deliveredContent?.subtitle, TopicEncryption.unencryptedMarker,
                               "case \(i): plaintext on E2EE topic missing unencrypted warning subtitle!")
            }
            if i % 7 == 1 {
                XCTAssertEqual(deliveredContent?.body, TopicEncryption.lockedPlaceholder,
                               "case \(i): locked JWE leaked ciphertext on banner!")
                XCTAssertNotEqual(deliveredContent?.title, "Outer Title",
                                  "case \(i): outer spoofed title leaked on locked E2EE banner!")
            }

            // Trigger serviceExtensionTimeWillExpire after delivery: gate MUST suppress a second call!
            service.serviceExtensionTimeWillExpire()
            XCTAssertEqual(deliveries, 1, "case \(i): serviceExtensionTimeWillExpire caused duplicate delivery")
        }
        slow.check("NSE didReceive")

        // Foreign `icon` URLs must never be contacted by the NSE (AgentAvatarStore restricts icons
        // to the topic's own host); foreign `Attach:` image URLs ARE intentionally fetched because
        // Home Assistant and Frigate camera snapshots live on a separate host.
        let foreignIconRequests = foreignTrap.requests.filter {
            $0.target.hasPrefix("/avatar") || $0.target.hasPrefix("/track") || $0.target.hasPrefix("/icon-")
        }
        XCTAssertTrue(foreignIconRequests.isEmpty,
                      "NSE fetched foreign icon URL(s): \(foreignIconRequests.map(\.requestLine))")
        let foreignAttachmentRequests = foreignTrap.requests.filter {
            $0.target.hasPrefix("/leak-") || $0.target.hasPrefix("/fuzz-")
        }
        XCTAssertFalse(foreignAttachmentRequests.isEmpty,
                       "NSE must still fetch foreign-host Attach: images (Home Assistant / Frigate snapshots)")

        // Also test poll_request URL construction with hostile poll_id via real ApiService.poll against topicServer!
        topicServer.resetRequests()
        topicServer.responder = { _ in HostileLoopbackServer.httpResponse(status: 200, body: Data()) }
        let pollDone = expectation(description: "poll-id-injection")
        ApiService.shared.poll(baseUrl: topicServer.baseURL, topic: topic, messageId: "abc&poll=0&since=all", user: nil, timeout: 2) { _, _ in
            pollDone.fulfill()
        }
        wait(for: [pollDone], timeout: 4)
        if let target = topicServer.requests.first?.target {
            XCTAssertFalse(target.contains("&poll=0"), "Hostile poll_id injected '&poll=0' query parameter into poll URL: \(target)")
            XCTAssertFalse(target.contains("&since=all"), "Hostile poll_id injected '&since=all' query parameter into poll URL: \(target)")
        }
    }

    @MainActor
    func testFuzzAppDelegateHandleNotificationResponse() {
        let delegate = AppDelegate()
        var openedURLs: [URL] = []
        delegate.openURL = { openedURLs.append($0) }
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x2003)
        let cases = 100
        var slow = SlowCases()
        for i in 0..<cases {
            var info = HostileCorpus.hostileUserInfo(rng: &rng, index: i, topic: "resp-fuzz", baseUrl: "https://resp.invalid")
            info.removeValue(forKey: "actions") // avoid real outbound HTTP during response fuzz
            // Timed once, not with fastestRun: the response handler opens URLs and draws from the RNG.
            let start = ProcessInfo.processInfo.systemUptime
            let exp = expectation(description: "resp-\(i)")
            delegate.handleNotificationResponse(
                userInfo: info,
                actionIdentifier: rng.pick([UNNotificationDefaultActionIdentifier, UNNotificationDismissActionIdentifier, "unknown-act-\(i)"]),
                notificationId: "nid-\(i)",
                userText: i % 5 == 0 ? HostileCorpus.randomString(rng: &rng, maxLen: 128) : nil
            ) {
                exp.fulfill()
            }
            wait(for: [exp], timeout: 3)
            slow.note(i, since: start, limit: 0.5)
        }
        slow.check("handleNotificationResponse")
        for url in openedURLs {
            let scheme = url.scheme?.lowercased() ?? ""
            XCTAssertTrue(ClickURL.schemes.contains(scheme),
                          "handleNotificationResponse attempted to open disallowed scheme: \(url)")
            if scheme == "http" || scheme == "https" {
                XCTAssertFalse(url.host?.isEmpty ?? true,
                               "handleNotificationResponse attempted to open empty-host URL: \(url)")
            }
        }
    }
}

// MARK: - 3. Markdown Renderer, Attachment Policy & Code Syntax Highlighter

final class HostileMarkdownAndHighlightTests: XCTestCase {
    private func collectURLs(in blocks: [MarkdownBlock]) -> (links: [URL], loadableImages: [MarkdownImageInfo]) {
        var links: [URL] = []
        var images: [MarkdownImageInfo] = []

        func scanSegments(_ segs: [MarkdownInlineSegment]) {
            for seg in segs {
                switch seg {
                case .text(let attr):
                    for run in attr.runs {
                        if let link = run.link { links.append(link) }
                    }
                case .image(let info):
                    if let link = info.linkURL { links.append(link) }
                    if info.isLoadableRemoteImage { images.append(info) }
                }
            }
        }

        func scanBlocks(_ list: [MarkdownBlock]) {
            for b in list {
                switch b {
                case .heading(_, let segs), .paragraph(let segs):
                    scanSegments(segs)
                case .blockQuote(let inner):
                    scanBlocks(inner)
                case .unorderedList(let items), .orderedList(_, let items):
                    for item in items { scanBlocks(item.blocks) }
                case .table(let t):
                    for h in t.headers { scanSegments(h) }
                    for row in t.rows { for cell in row { scanSegments(cell) } }
                case .image(let info):
                    if let link = info.linkURL { links.append(link) }
                    if info.isLoadableRemoteImage { images.append(info) }
                case .thematicBreak, .codeBlock:
                    break
                }
            }
        }

        scanBlocks(blocks)
        return (links, images)
    }

    func testFuzzMarkdownParserPlainTextAndCard() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x3001)
        let cases = 300

        for i in 0..<cases {
            let source = HostileCorpus.hostileMarkdown(rng: &rng, index: i)

            // 1. NSE plainText path — tight budget (< 0.5s per message)
            let (plain, dtPlain) = fastestRun(under: 0.5) { MarkdownDocument.plainText(source) }
            XCTAssertLessThan(dtPlain, 0.5, "case \(i): MarkdownDocument.plainText exceeded 0.5s (\(dtPlain)s)")
            if !source.contains("\u{E000}NTFY_MD_") {
                XCTAssertFalse(plain.contains("\u{E000}NTFY_MD_"), "case \(i): internal sentinel leaked into plainText")
            }

            // 2. Full parse path (< 1.0s per message)
            let (doc, dtParse) = fastestRun(under: 1.0) { MarkdownDocument.parse(source) }
            XCTAssertLessThan(dtParse, 1.0, "case \(i): MarkdownDocument.parse exceeded 1.0s (\(dtParse)s)")

            // Security invariant: ONLY ClickURL.schemes may survive as clickable links,
            // and ONLY http(s) with non-empty host may be loadable remote images.
            let found = collectURLs(in: doc.blocks)
            for url in found.links {
                let scheme = url.scheme?.lowercased() ?? ""
                XCTAssertTrue(ClickURL.schemes.contains(scheme), "case \(i): disallowed link scheme survived MarkdownDocument.parse: \(url)")
            }
            for img in found.loadableImages {
                let scheme = img.url?.scheme?.lowercased() ?? ""
                XCTAssertTrue(scheme == "http" || scheme == "https", "case \(i): non-http(s) image marked loadable: \(img.rawURL)")
                XCTAssertFalse(img.url?.host?.isEmpty ?? true, "case \(i): empty-host image marked loadable: \(img.rawURL)")
            }

            // 3. Card preview + headline guard (< 1.0s per message)
            let (card, dtCard) = fastestRun(under: 1.0) { () -> AttributedString in
                let card = MarkdownDocument.cardAttributedString(source)
                _ = MarkdownDocument.startsWithNonHeadlineBlock(source)
                return card
            }
            XCTAssertLessThan(dtCard, 1.0, "case \(i): MarkdownDocument.cardAttributedString exceeded 1.0s (\(dtCard)s)")
            for run in card.runs {
                if let link = run.link {
                    let scheme = link.scheme?.lowercased() ?? ""
                    XCTAssertTrue(ClickURL.schemes.contains(scheme), "case \(i): disallowed link scheme survived cardAttributedString: \(link)")
                }
            }
        }

        // Targeted stress: Sentinel injection must NOT turn literal text into a thematic break or hijack a linked image!
        let sentinelDoc = MarkdownDocument.parse("\u{E000}NTFY_MD_LIMG_0\u{E001}\n\n[![real](https://example.invalid/a.png)](https://example.invalid)")
        let imageBlocks = sentinelDoc.blocks.filter { if case .image = $0 { return true }; return false }
        XCTAssertEqual(imageBlocks.count, 1, "User-supplied sentinel token \\u{E000}NTFY_MD_LIMG_0\\u{E001} hijacked linked-image rendering!")

        // Targeted stress: Deep nesting (800 levels of block quotes) must not stack overflow or hang!
        let deepQuote = String(repeating: "> ", count: 800) + "bottom"
        let (_, dtDeep) = fastestRun(under: 1.0) { MarkdownDocument.parse(deepQuote) }
        XCTAssertLessThan(dtDeep, 1.0, "800-deep nested blockquote exceeded 1s budget (\(dtDeep)s)")

        // Targeted stress: Many bare URLs in a 200 KB body (checks quadratic linkifyBareURLs)
        let manyURLs = (0..<2500).map { "https://example.invalid/path/item/\($0)" }.joined(separator: " ")
        let (_, dtUrls) = fastestRun(under: 1.5) { MarkdownDocument.parse(manyURLs) }
        XCTAssertLessThan(dtUrls, 1.5, "2500 bare URLs exceeded 1.5s budget (\(dtUrls)s)")
    }

    func testFuzzMarkdownAttachmentPolicyAndCodeHighlighter() async throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x3002)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("md-fuzz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        // 100 MarkdownAttachmentPolicy cases
        for i in 0..<100 {
            let fileURL = tmpDir.appendingPathComponent("f-\(i).\(rng.pick(["md", "markdown", "txt", "bin", "png"]))")
            let data: Data
            if i % 5 == 0 {
                data = HostileCorpus.invalidUTF8Samples[i % HostileCorpus.invalidUTF8Samples.count]
            } else if i % 5 == 1 {
                data = Data(repeating: 0x41, count: Int(MarkdownAttachmentPolicy.maxFormattedBytes) + 1)
            } else if i % 5 == 2 {
                var bom = Data([0xEF, 0xBB, 0xBF])
                bom.append(Data("# Title\n\(HostileCorpus.randomString(rng: &rng, maxLen: 64))".utf8))
                data = bom
            } else {
                data = Data(HostileCorpus.hostileMarkdown(rng: &rng, index: i).utf8)
            }
            try data.write(to: fileURL)
            let att = MessageAttachment(
                name: rng.pick(HostileCorpus.attachmentNames),
                type: rng.pick([nil, "text/markdown", "text/x-markdown; charset=utf-8", "application/octet-stream", "image/png"]),
                size: Int64(data.count),
                expires: nil,
                url: rng.pick(HostileCorpus.oddURLs)
            )
            let route = MarkdownAttachmentPolicy.route(localFileUrl: fileURL, attachment: att)
            let loaded = MarkdownAttachmentPolicy.loadMarkdownSource(from: fileURL)
            if i % 5 == 0 {
                XCTAssertNil(loaded, "case \(i): invalid UTF-8 markdown file must return nil")
            }
            if i % 5 == 1 {
                XCTAssertNil(loaded, "case \(i): oversized markdown file must return nil")
                if case .markdownViewer = route {
                    XCTFail("case \(i): oversized markdown file routed to markdownViewer instead of quickLook")
                }
            }
        }

        // 100 CodeSyntaxHighlighter cases (pure Swift paths + Highlightr JS engine)
        let highlighter = CodeSyntaxHighlighter()
        // Boot the Highlightr JS engine before the per-case budget: case 0 otherwise pays the one-time
        // JSContext load (2.65 s on macos-26, run 48954276929 attempt 2). The boot gets its own, looser bound.
        // The warm-up snippet's cache key matches no fuzz case, so no case below reads a cache hit.
        let bootStart = ProcessInfo.processInfo.systemUptime
        _ = await highlighter.highlight(code: "warmup", language: "swift", colorScheme: .light)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - bootStart, 10.0, "CodeSyntaxHighlighter engine boot exceeded 10s")
        let langs = [nil, "", "swift", "python", "json", "diff", "patch", "bash", "javascript", "text", "unknown-lang", "py title=a.py", "Swift\nInjection", String(repeating: "a", count: 500)]
        var slow = SlowCases()
        for i in 0..<100 {
            let lang = rng.pick(langs)
            let code: String
            switch i % 5 {
            case 0: code = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-\(HostileCorpus.randomString(rng: &rng, maxLen: 80))\n+\(HostileCorpus.randomString(rng: &rng, maxLen: 80))"
            case 1: code = HostileCorpus.nestedJSON(depth: rng.pick([10, 64, 200]), objectMode: rng.nextBool())
            case 2: code = "#!/usr/bin/env python3\nprint('\(HostileCorpus.randomString(rng: &rng, maxLen: 100))')"
            case 3: code = String(repeating: "let x = \"🔥\";\n", count: 500)
            default: code = HostileCorpus.randomString(rng: &rng, maxLen: 256)
            }
            // Timed once, not with fastestRun: highlight(code:) caches its result, so a retry would
            // time a cache hit and hide a slow highlight.
            let start = ProcessInfo.processInfo.systemUptime
            _ = CodeSyntaxHighlighter.normalizedLanguageTag(lang)
            _ = CodeSyntaxHighlighter.cheapLanguageGuess(for: code)
            _ = CodeSyntaxHighlighter.highlightDiff(code, isDark: i % 2 == 0)
            if i < 25 {
                let res = await highlighter.highlight(code: code, language: lang, colorScheme: i % 2 == 0 ? .dark : .light)
                if let res {
                    XCTAssertEqual(String(res.characters), code, "case \(i): CodeSyntaxHighlighter altered source code text!")
                }
            }
            slow.note(i, since: start, limit: 2)
        }
        slow.check("CodeSyntaxHighlighter")
    }
}

// MARK: - 4. Actions, BannerReply, AskSchema v2 & Agent Identity

final class HostileActionsAndAgentTests: XCTestCase {
    func testFuzzActionsClickURLBannerReplyAndHTTPRequest() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x4001)
        let creds = InMemoryCredentialStore()
        XCTAssertTrue(creds.setHTTPHeaders(["Authorization": "Bearer secret", "X-Api-Key": "k123"], baseUrl: "https://trusted.invalid"))

        let cases = 300
        for i in 0..<cases {
            // 1. Actions.parse with hostile JSON strings
            let rawActions: String
            switch i % 6 {
            case 0: rawActions = HostileCorpus.nestedJSON(depth: rng.pick([16, 80, 200]), objectMode: false)
            case 1: rawActions = HostileCorpus.randomString(rng: &rng, maxLen: 256)
            case 2:
                let url = rng.pick(HostileCorpus.oddURLs)
                let obj: [[String: Any]] = [
                    ["id": "v\(i)", "action": "view", "label": "View", "url": url],
                    ["id": "h\(i)", "action": "http", "label": "HTTP", "url": url, "method": rng.pick(["POST", "GET", "get", "head", "PUT", "DELETE", "POST\r\nEvil: 1"])],
                    ["id": "c\(i)", "action": "copy", "label": "Copy", "value": HostileCorpus.randomString(rng: &rng, maxLen: 64)],
                ]
                rawActions = String(decoding: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data(), as: UTF8.self)
            case 3:
                let target = rng.pick(HostileCorpus.oddURLs)
                let enc = target.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                let replyURL = "https://ntf-ai.app/docs/agents#reply-v1=\(enc)"
                rawActions = "[{\"id\":\"r\(i)\",\"action\":\"view\",\"label\":\"Reply\",\"url\":\"\(replyURL)\"}]"
            case 4:
                rawActions = String(decoding: HostileCorpus.hostileMessageJSON(rng: &rng, index: i), as: UTF8.self)
            default:
                rawActions = "[]"
            }

            let u = rng.pick(HostileCorpus.oddURLs)
            let ((parsed, safeClick), elapsed) = fastestRun(under: 0.5) {
                (Actions.shared.parse(rawActions), ClickURL.url(from: u))
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): Actions/ClickURL fuzz exceeded 0.5s (\(elapsed)s)")

            if let parsed {
                for action in parsed {
                    XCTAssertTrue(Actions.supportedActions.contains(action.action), "case \(i): unsupported action leaked out of Actions.parse")
                    if let dest = BannerReply.destination(for: action) {
                        let s = dest.scheme?.lowercased() ?? ""
                        XCTAssertTrue(s == "http" || s == "https", "case \(i): BannerReply accepted non-http(s) destination \(dest)")
                        XCTAssertNil(dest.user, "case \(i): BannerReply accepted embedded userinfo")
                        XCTAssertNil(dest.query, "case \(i): BannerReply accepted query string")
                        XCTAssertNil(dest.fragment, "case \(i): BannerReply accepted fragment")
                    }
                    if action.action == "http", let req = ActionExecutor.makeHTTPRequest(action, baseUrl: "https://trusted.invalid", credentialStore: creds) {
                        // Invariant 1: HTTP actions must ONLY allow http/https schemes!
                        let scheme = req.url?.scheme?.lowercased() ?? ""
                        XCTAssertTrue(scheme == "http" || scheme == "https",
                                      "case \(i): ActionExecutor.makeHTTPRequest built request for disallowed scheme '\(scheme)': \(req.url?.absoluteString ?? "")")
                        // Invariant 2: Cross-origin HTTP action must NEVER carry trusted server's credentials/headers!
                        if req.url?.host?.lowercased() != "trusted.invalid" {
                            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "case \(i): Authorization leaked to cross-origin action host")
                            XCTAssertNil(req.value(forHTTPHeaderField: "X-Api-Key"), "case \(i): X-Api-Key leaked to cross-origin action host")
                        }
                        // Invariant 3: GET / HEAD (even lowercase!) must not attach a body!
                        if ["GET", "HEAD"].contains((req.httpMethod ?? "").uppercased()) {
                            XCTAssertNil(req.httpBody, "case \(i): \(req.httpMethod ?? "") request unexpectedly had non-nil httpBody")
                        }
                    }
                }
            }

            // 2. ClickURL invariant
            if let safe = safeClick {
                let s = safe.scheme?.lowercased() ?? ""
                XCTAssertTrue(ClickURL.schemes.contains(s), "case \(i): ClickURL allowed disallowed scheme \(s)")
                if s == "http" || s == "https" {
                    XCTAssertFalse(safe.host?.isEmpty ?? true, "case \(i): ClickURL allowed empty host")
                }
            }
        }
    }

    func testFuzzAskSchemaNumbersDatesAndReadable() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x4002)
        let cases = 300

        for i in 0..<cases {
            let jsonData: Data
            switch i % 10 {
            case 0:
                // Valid number schema with extreme min/max/step values
                let minV = rng.pick(["-1e100", "-1e308", "0", "1e-30", "10"])
                let maxV = rng.pick(["1e100", "1e308", "100", "1e-29"])
                let stepV = rng.pick(["0", "-1", "1e-100", "1e-30", "0.01", "1", "1e100"])
                jsonData = Data(#"{"v":2,"kind":"number","min":\#(minV),"max":\#(maxV),"step":\#(stepV)}"#.utf8)
            case 1:
                // Bool masquerading as number (NSNumber trap!)
                jsonData = Data(#"{"v":true,"kind":"text","max":true,"exp":true,"rem":true,"reply":1}"#.utf8)
            case 2:
                // Date schema with edge dates
                let mode = rng.pick(["date", "time", "datetime", "invalid"])
                let d1 = rng.pick(["2026-02-29", "2026-02-30", "0000-01-01", "9999-12-31", "24:00", "23:59", "2026-11-16T09:30:00+99:99", "2026-11-16T09:30Z"])
                jsonData = Data(#"{"v":2,"kind":"date","mode":"\#(mode)","min":"\#(d1)","max":"\#(d1)"}"#.utf8)
            case 3:
                // Nested form inside form (must be rejected!)
                jsonData = Data(#"{"v":2,"kind":"form","fields":[{"k":"f1","l":"Nested","kind":"form","fields":[{"k":"x","l":"X","kind":"text"}]}]}"#.utf8)
            case 4:
                // Choice with duplicate keys, 0/1/13 options, bad key chars
                jsonData = Data(#"{"v":2,"kind":"choice","options":[{"k":"a,b","l":"A"},{"k":"a,b","l":"B"}]}"#.utf8)
            case 5:
                // Oversized payload (> 1536 bytes -> must be rejected!)
                jsonData = Data(("{\"v\":2,\"kind\":\"text\",\"placeholder\":\"" + String(repeating: "a", count: 1600) + "\"}").utf8)
            case 6:
                // Deeply nested JSON (must reject fast without stack overflow!)
                jsonData = Data(HostileCorpus.nestedJSON(depth: 120, objectMode: true).utf8)
            case 7:
                // Valid text/choice/number schema + hostile answer bodies
                jsonData = Data(#"{"v":2,"kind":"choice","multi":true,"min":1,"max":2,"options":[{"k":"ok","l":"OK"},{"k":"no","l":"No","d":true}]}"#.utf8)
            case 8:
                // Valid form schema + hostile JSON answer bodies
                jsonData = Data(#"{"v":2,"kind":"form","fields":[{"k":"n","l":"Count","kind":"number","min":0,"max":100,"step":1},{"k":"t","l":"Note","kind":"text","max":50}]}"#.utf8)
            default:
                jsonData = HostileCorpus.randomBytes(rng: &rng, maxLen: 512)
            }

            // Draw every random input before the timed work, in the order the corpus always drew them,
            // so a retry re-times the same case.
            let schemaDecodes = AskSchema.decode(json: jsonData) != nil
            let answerNoise = schemaDecodes ? HostileCorpus.randomString(rng: &rng, maxLen: 128) : ""
            let readableInput = i % 5 == 0
                ? HostileCorpus.nestedJSON(depth: 150, objectMode: i % 2 == 0)
                : HostileCorpus.randomString(rng: &rng, maxLen: 256)
            let numStr = rng.pick(["0", "-0", "1e308", "999999999999999999999999999999999999999999", "12.5", "12,5", "NaN", "inf", HostileCorpus.randomString(rng: &rng, maxLen: 32)])
            let dateInputs = (0..<3).map { _ in HostileCorpus.randomString(rng: &rng, maxLen: 40) }
            if schemaDecodes {
                XCTAssertLessThanOrEqual(jsonData.count, AskSchema.maxJSONBytes, "case \(i): oversized AskSchema accepted")
            }

            let (_, elapsed) = fastestRun(under: 0.5) {
                if let schema = AskSchema.decode(json: jsonData) {
                    // Feed hostile answer bodies into schema.answer(fromBody:)
                    let rawAnswers = [
                        "", " ", "ok", "ok,no", "ok,ok", "1e100", "1e-100", "-0.0000000001", "NaN", "Infinity",
                        "{\"n\":true,\"t\":\"x\"}", "{\"n\":1e308,\"t\":\"x\"}", "{\"n\":5,\"t\":123}",
                        answerNoise,
                    ]
                    for body in rawAnswers {
                        if let parsed = schema.answer(fromBody: body) {
                            _ = schema.summary(parsed)
                            _ = schema.body(for: parsed)
                        }
                    }
                }

                // Carrier URL decoding via AskSchema.detect
                let b64 = TopicEncryption.base64urlEncode(jsonData)
                let carrier = Action(id: "c-\(i)", action: "view", label: "Answer",
                                     url: "https://ntf-ai.app/docs/agents#ask-v2=\(b64)",
                                     method: nil, headers: nil, body: nil, clear: nil)
                _ = AskSchema.detect(in: [carrier])

                // Fuzz AnswerMessage.readable (recursive JSON walker!)
                _ = AnswerMessage.readable(readableInput)

                // Fuzz AskNumbers & AskDates directly
                if let dec = AskNumbers.parseWire(numStr) {
                    _ = AskNumbers.wire(dec)
                    _ = AskNumbers.onStep(dec, base: 0, step: Decimal(string: "0.01")!)
                    _ = AskNumbers.onStep(dec, base: 0, step: Decimal(string: "1e-30")!)
                }
                _ = AskNumbers.parseTyped(numStr, locale: Locale(identifier: "de_DE"))
                for (mode, text) in zip([AskSchema.DateMode.date, .time, .datetime], dateInputs) {
                    _ = AskDates.parse(text, mode: mode)
                }
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): AskSchema fuzz exceeded 0.5s (\(elapsed)s)")
        }

        // Targeted check: AskNumbers.onStep with extreme Decimal overflow (value - base) / step -> Decimal.nan
        let huge = Decimal(string: "1e100")!
        let tiny = Decimal(string: "1e-100")!
        _ = AskNumbers.onStep(huge, base: -huge, step: tiny)
    }

    func testFuzzAgentIdentityAndAvatarStore() throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x4003)
        let cases = 200

        // 1. AgentIdentity.name & avatarAllowed invariants
        for i in 0..<cases {
            let tag = rng.pick(["@", "@ ", "@a ", "@ a", "@valid_name-1.2", "@" + String(repeating: "a", count: 33),
                                "@evil\u{202E}name", "@\u{0000}", "@🔥", HostileCorpus.randomString(rng: &rng, maxLen: 48)])
            if let name = AgentIdentity.name(tags: [tag]) {
                XCTAssertTrue((1...AgentIdentity.maxNameLength).contains(name.count), "case \(i): agent name length out of range")
                _ = AgentIdentity.monogram(name)
            }

            let iconURL = rng.pick(HostileCorpus.oddURLs)
            let base = rng.pick(["https://ntfy-me.com", "https://selfhosted.invalid:8443", "http://selfhosted.invalid:8080", "https://ntfy.sh"])
            let allowedPlain = AgentIdentity.avatarAllowed(iconURL: iconURL, topicBaseURL: base, encrypted: false)
            if allowedPlain {
                let parts = try XCTUnwrap(URLComponents(string: iconURL))
                XCTAssertEqual(parts.scheme?.lowercased(), "https", "case \(i): avatarAllowed permitted non-https URL \(iconURL)")
                XCTAssertNil(parts.user, "case \(i): avatarAllowed permitted userinfo in \(iconURL)")
                let baseHost = URLComponents(string: base)?.host?.lowercased() ?? ""
                let iconHost = parts.host?.lowercased() ?? ""
                let validHosts: Set<String> = HostedServer.hosts.contains(baseHost) ? HostedServer.hosts : [baseHost]
                XCTAssertTrue(validHosts.contains(iconHost), "case \(i): avatarAllowed permitted foreign host \(iconHost) for base \(base)")
            }
        }

        // 2. AgentAvatarStore.isAllowedImage & scaled with hostile/corrupt image bytes & PNG dimension bomb!
        // Craft a minimal PNG header claiming 65535 x 65535 pixels (decompression bomb)
        var bombPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) // PNG signature
        bombPNG.append(Data([0x00, 0x00, 0x00, 0x0D])) // IHDR length = 13
        bombPNG.append(Data("IHDR".utf8))
        bombPNG.append(Data([0x00, 0x00, 0xFF, 0xFF])) // width = 65535
        bombPNG.append(Data([0x00, 0x00, 0xFF, 0xFF])) // height = 65535
        bombPNG.append(Data([0x08, 0x02, 0x00, 0x00, 0x00])) // 8-bit RGB
        bombPNG.append(Data([0x00, 0x00, 0x00, 0x00])) // dummy CRC
        XCTAssertNil(AgentAvatarStore.scaled(bombPNG), "65535x65535 PNG bomb must be rejected by AgentAvatarStore.scaled")

        for i in 0..<100 {
            var bytes = HostileCorpus.randomBytes(rng: &rng, maxLen: 256)
            if i % 4 == 0 { bytes = Data([0x89, 0x50, 0x4E, 0x47]) + bytes }
            else if i % 4 == 1 { bytes = Data([0xFF, 0xD8, 0xFF]) + bytes }
            else if i % 4 == 2 { bytes = Data([0x00, 0x00, 0x00, 0x18]) + Data("ftypheic".utf8) + bytes }
            let (_, elapsed) = fastestRun(under: 0.5) { () -> Data? in
                _ = AgentAvatarStore.isAllowedImage(bytes, mimeType: "image/png")
                return AgentAvatarStore.scaled(bytes)
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): AgentAvatarStore.scaled exceeded 0.5s (\(elapsed)s)")
        }
    }
}

// MARK: - 5. Topic Links, QR Codes, Attachments, Share Extension & MDM Config

final class HostileLinksShareAndConfigTests: XCTestCase {
    func testFuzzTopicLinksQRCodesAndURLHelpers() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x5001)
        let cases = 300

        for i in 0..<cases {
            let raw: String
            switch i % 6 {
            case 0: raw = rng.pick(HostileCorpus.oddURLs)
            case 1: raw = "ntfy://" + HostileCorpus.randomString(rng: &rng, maxLen: 64)
            case 2: raw = "https://ntf-ai.app/" + HostileCorpus.randomString(rng: &rng, maxLen: 80)
            case 3: raw = HostileCorpus.randomString(rng: &rng, maxLen: 80) + "/" + HostileCorpus.randomString(rng: &rng, maxLen: 80)
            case 4: raw = "https://example.invalid/" + rng.pick(["docs", "static", "file", "app", "metrics", "account", "settings", "signup", "login", "v1", "DOCS", "V1"]) + "/sub"
            default: raw = HostileCorpus.randomString(rng: &rng, maxLen: 200)
            }

            // QR payload inputs, drawn before the timed work so a retry re-times the same case.
            let base = rng.pick(HostileCorpus.oddURLs)
            let topic = rng.pick(["alerts", "../evil", "a/b", "t?x=1#y", "docs", "", String(repeating: "a", count: 80)])

            let (links, elapsed) = fastestRun(under: 0.5) { () -> (universal: TopicLink?, scanned: TopicLink?, qrPayload: String?, qrRoundTrip: TopicLink?) in
                var universal: TopicLink?
                if let url = URL(string: raw), let link = TopicLink(url: url) {
                    universal = link
                    _ = TopicLinkRoute.resolve(url, subscriptionURLs: ["https://ntfy-me.com/existing"])
                }
                let scanned = TopicLink(scanned: raw)
                if scanned != nil {
                    _ = TopicLinkRoute.resolve(scanned: raw, subscriptionURLs: ["https://ntfy-me.com/existing"])
                }
                // QR payload generation & URL helpers
                let qrPayload = TopicQRCode.payload(baseUrl: base, topic: topic)
                let qrRoundTrip = qrPayload.flatMap { TopicLink(scanned: $0) }
                _ = HostedServer.canonicalBaseURL(raw)
                _ = HostedServer.publicURL(raw)
                _ = HostedServer.isOwnHost(raw)
                _ = NtfyShAddress.canonicalize(raw)
                _ = LocalNetworkHint.isLocalHost(raw)
                _ = PublishCommand.simple(baseUrl: base, topic: topic)
                return (universal, scanned, qrPayload, qrRoundTrip)
            }
            XCTAssertLessThan(elapsed, 0.5, "case \(i): TopicLink/QR fuzz exceeded 0.5s (\(elapsed)s)")

            if let universal = links.universal {
                XCTAssertTrue(isValidTopicName(universal.topic), "case \(i): Universal link produced invalid topic '\(universal.topic)' from \(raw)")
                XCTAssertFalse(TopicLink.reservedNames.contains(universal.topic), "case \(i): Universal link accepted reserved name '\(universal.topic)'")
                XCTAssertTrue(HostedServer.isOwnHost(universal.server), "case \(i): Universal link accepted non-hosted server \(universal.server)")
            }

            if let scanned = links.scanned {
                XCTAssertTrue(isValidTopicName(scanned.topic), "case \(i): Scanned link produced invalid topic '\(scanned.topic)' from \(raw)")
                XCTAssertFalse(TopicLink.reservedNames.contains(scanned.topic), "case \(i): Scanned link accepted reserved name '\(scanned.topic)'")
                XCTAssertTrue(scanned.server.hasPrefix("http://") || scanned.server.hasPrefix("https://"),
                              "case \(i): Scanned link produced non-http(s) server '\(scanned.server)' from \(raw)")
                // Verify port validity if a port is present in scanned.server!
                if let comps = URLComponents(string: scanned.server), let port = comps.port {
                    XCTAssertTrue((1...65535).contains(port), "case \(i): Scanned link accepted out-of-range port \(port) from \(raw)")
                }
            }

            if links.qrPayload != nil {
                XCTAssertTrue(isValidTopicName(topic), "case \(i): TopicQRCode.payload accepted invalid topic '\(topic)'")
                XCTAssertNotNil(links.qrRoundTrip, "case \(i): TopicQRCode.payload did not round-trip through TopicLink")
            }
        }
    }

    func testFuzzAttachmentFilenamesPathsAndDownloads() async throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x5002)
        let server = try HostileLoopbackServer()
        let foreignTrap = try HostileLoopbackServer()
        try server.startAndWait()
        try foreignTrap.startAndWait()
        defer { server.stop(); foreignTrap.stop() }

        let creds = InMemoryCredentialStore()
        XCTAssertTrue(creds.setHTTPHeaders(["X-Custom": "secret-hdr"], baseUrl: server.baseURL))

        // 1. AttachmentFileStore.makeRequest + ServerCredentials origin isolation & validation (100 cases)
        for i in 0..<100 {
            let uStr = rng.pick(HostileCorpus.oddURLs)
            if let u = URL(string: uStr) {
                let req = AttachmentFileStore.makeRequest(remoteUrl: u, baseUrl: server.baseURL,
                                                          authorizationHeader: "Basic c2VjcmV0", credentialStore: creds)
                if req.url?.host != "127.0.0.1" || req.url?.port != Int(server.port) {
                    XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"), "case \(i): attachment request leaked Authorization to \(uStr)")
                    XCTAssertNil(req.value(forHTTPHeaderField: "X-Custom"), "case \(i): attachment request leaked X-Custom to \(uStr)")
                }
            }
            // Header validation with CRLF / invalid token names
            let badName = HostileCorpus.randomString(rng: &rng, maxLen: 24)
            let badVal = HostileCorpus.randomString(rng: &rng, maxLen: 24)
            if badVal.contains("\r") || badVal.contains("\n") {
                XCTAssertNotNil(ServerCredentials.validationError(headers: ["X-Test": badVal]), "case \(i): CRLF header value accepted")
            }
            _ = ServerCredentials.validationError(headers: [badName: badVal])
        }

        // 2. Attachment download with cross-origin 302 redirect -> must strip credentials!
        foreignTrap.resetRequests()
        server.responder = { _ in
            HostileLoopbackServer.httpResponse(status: 302, headers: ["Location": "\(foreignTrap.baseURL)/file.bin"])
        }
        foreignTrap.responder = { _ in
            HostileLoopbackServer.httpResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], body: Data("ok".utf8))
        }
        let att = MessageAttachment(name: "test.bin", type: "application/octet-stream", size: 2, expires: nil, url: "\(server.baseURL)/file/test.bin")
        do {
            _ = try await AttachmentFileStore.download(
                notificationID: "redir-1",
                remoteUrl: try XCTUnwrap(URL(string: att.url)),
                attachment: att,
                baseUrl: server.baseURL,
                authorizationHeader: "Basic c2VjcmV0",
                credentialStore: creds,
                maxSize: 1024
            )
        } catch {
            // containerUnavailable is expected in unsigned test host after download completes
        }
        for foreignReq in foreignTrap.requests {
            XCTAssertNil(foreignReq.headers["authorization"], "AttachmentFileStore redirect leaked Authorization!")
            XCTAssertNil(foreignReq.headers["x-custom"], "AttachmentFileStore redirect leaked X-Custom!")
        }

        // 3. Path traversal & hostile filenames on AttachmentFileStore.storeTemporaryFile & attachmentFileExtension behavior
        // Also test AttachmentFileStore.existingLocalFileUrl with path-separator names & %2F in remoteUrl!
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("att-fuzz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        for i in 0..<50 {
            let name = HostileCorpus.attachmentNames[i % HostileCorpus.attachmentNames.count]
            let remoteStr = i % 3 == 0
                ? "https://example.invalid/file.png%2F..%2F..%2Fescaped"
                : "https://example.invalid/file.\(rng.pick(["png", "jpg", "md", ""]))"
            let remoteURL = URL(string: remoteStr)!
            let mAtt = MessageAttachment(name: name, type: "image/png", size: 10, expires: nil, url: remoteStr)
            let nid = rng.pick(["id-\(i)", "../../evil-\(i)", "a/b/\(i)", ".", "..", ""])
            _ = AttachmentFileStore.existingLocalFileUrl(notificationID: nid, remoteUrl: remoteURL, attachment: mAtt, mimeType: mAtt.type)

            // Test storeTemporaryFile with real temp file
            let src = tmpDir.appendingPathComponent("src-\(i).tmp")
            let dst = tmpDir.appendingPathComponent("dst-\(i).bin")
            try Data("payload-\(i)".utf8).write(to: src)
            let saved = try AttachmentFileStore.storeTemporaryFile(at: src, to: dst, mimeType: "application/octet-stream")
            XCTAssertEqual(saved.localFileUrl.standardizedFileURL.deletingLastPathComponent(), tmpDir.standardizedFileURL)
        }

        // Targeted check: what happens if remoteUrl has encoded path traversal in extension (file.foo%2F..%2F..%2Fbar)?
        let traversalURL = try XCTUnwrap(URL(string: "https://example.invalid/doc.x%2F..%2F..%2Fevil"))
        XCTAssertFalse(traversalURL.pathExtension.contains("/") &&
                       URL(fileURLWithPath: "/tmp/attachments").appendingPathComponent("id-doc").appendingPathExtension(traversalURL.pathExtension).standardizedFileURL.deletingLastPathComponent().path != "/tmp/attachments",
                       "Unsanitized remoteUrl.pathExtension ('\(traversalURL.pathExtension)') escapes attachments directory when passed to appendingPathExtension!")
    }

    @MainActor
    func testFuzzShareItemLoaderAndComposeStaging() async throws {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x5003)
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("share-fuzz-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cases = 150
        var slow = SlowCases()
        for i in 0..<cases {
            // Timed once, not with fastestRun: each case writes files, stages copies and draws from the RNG.
            let start = ProcessInfo.processInfo.systemUptime
            switch i % 8 {
            case 0:
                // Odd URLs shared as UTType.url -> ONLY webURLs (http/https, no userinfo, no whitespace) may pass!
                let uStr = rng.pick(HostileCorpus.oddURLs)
                if let url = URL(string: uStr) {
                    let provider = NSItemProvider(object: url as NSURL)
                    let loaded = try? await ShareItemLoader.load([provider])
                    if let loaded {
                        XCTAssertTrue(PublishOptions.webURL(loaded.message), "case \(i): ShareItemLoader accepted non-web URL: \(loaded.message)")
                    }
                }
            case 1:
                // Non-file URL registered under UTType.fileURL -> MUST fail closed!
                let provider = NSItemProvider(item: URL(string: "https://evil.invalid/a")! as NSURL, typeIdentifier: UTType.fileURL.identifier)
                do {
                    _ = try await ShareItemLoader.load([provider])
                    XCTFail("case \(i): ShareItemLoader accepted https URL under UTType.fileURL")
                } catch { /* expected */ }
            case 2:
                // Empty 0-byte file or directory registered under UTType.fileURL -> MUST fail closed!
                let target: URL
                if rng.nextBool() {
                    target = tmpDir.appendingPathComponent("empty-\(i).txt")
                    try Data().write(to: target)
                } else {
                    target = tmpDir.appendingPathComponent("dir-\(i)", isDirectory: true)
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                }
                let provider = NSItemProvider(item: target as NSURL, typeIdentifier: UTType.fileURL.identifier)
                do {
                    let c = try await ShareItemLoader.load([provider])
                    if let f = c.fileURL { try? FileManager.default.removeItem(at: f.deletingLastPathComponent()) }
                    XCTFail("case \(i): ShareItemLoader accepted 0-byte file or directory")
                } catch { /* expected */ }
            case 3:
                // Invalid UTF-8 bytes registered as UTType.plainText -> MUST fail closed!
                let badBytes = HostileCorpus.invalidUTF8Samples[i % HostileCorpus.invalidUTF8Samples.count]
                let provider = NSItemProvider(item: badBytes as NSData, typeIdentifier: UTType.plainText.identifier)
                do {
                    _ = try await ShareItemLoader.load([provider])
                    XCTFail("case \(i): ShareItemLoader accepted invalid UTF-8 plainText")
                } catch { /* expected */ }
            case 4:
                // Corrupt image bytes staged through ComposeModel.stageImage & OutgoingImage
                let src = tmpDir.appendingPathComponent("corrupt-\(i).\(rng.pick(["jpg", "png", "heic", "gif"]))")
                var bytes = HostileCorpus.randomBytes(rng: &rng, maxLen: 256)
                if bytes.isEmpty { bytes = Data([0xFF, 0xD8, 0xFF, 0x00]) }
                try bytes.write(to: src)
                if let staged = try? ComposeModel.stageImage(src, limit: 1024 * 1024) {
                    try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
                }
                if let staged2 = try? ComposeModel.stageFile(src, limit: 1024 * 1024) {
                    try? FileManager.default.removeItem(at: staged2.deletingLastPathComponent())
                }
            case 5:
                // Plain text with hostile characters (empty text intentionally throws `.unsupported`)
                let text = HostileCorpus.randomString(rng: &rng, maxLen: 256)
                if text.isEmpty {
                    do {
                        _ = try await ShareItemLoader.load([NSItemProvider(object: text as NSString)])
                        XCTFail("case \(i): ShareItemLoader accepted empty plain text")
                    } catch ShareItemLoader.Failure.unsupported { /* expected */ }
                } else {
                    let loaded = try await ShareItemLoader.load([NSItemProvider(object: text as NSString)])
                    XCTAssertEqual(loaded.message, text)
                }
            case 6:
                // PublishOptions.header CRLF / control-char safety
                let val = HostileCorpus.randomString(rng: &rng, maxLen: 128)
                let encoded = PublishOptions.header(val)
                XCTAssertFalse(encoded.contains("\r"), "case \(i): PublishOptions.header left raw CR")
                XCTAssertFalse(encoded.contains("\n"), "case \(i): PublishOptions.header left raw LF")
            default:
                // ApiService.buildPublishRequest with hostile options
                let store = Store(inMemory: true)
                let sub = store.saveSubscription(baseUrl: "https://publish-fuzz.invalid", topic: "pub")
                var opts = PublishOptions()
                opts.clickURL = rng.pick(HostileCorpus.oddURLs)
                opts.attachmentURL = rng.pick(HostileCorpus.oddURLs)
                opts.delay = rng.pick(["", "30s", "10m\r\nEvil: 1", "in 5 min"])
                opts.markdown = rng.nextBool()
                _ = ApiService.shared.buildPublishRequest(
                    subscription: sub, user: nil,
                    message: HostileCorpus.randomString(rng: &rng, maxLen: 256),
                    title: HostileCorpus.randomString(rng: &rng, maxLen: 64),
                    priority: rng.pick([-5, 0, 1, 3, 5, 99]),
                    tags: [HostileCorpus.randomString(rng: &rng, maxLen: 32)],
                    options: opts
                )
            }
            slow.note(i, since: start, limit: 1)
        }
        slow.check("Share/Compose")
    }

    @MainActor
    func testFuzzManagedConfiguration() {
        var rng = SeededRNG(seed: HostileCorpus.baseSeed ^ 0x5004)
        let suite = "mdm-fuzz-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let manager = SubscriptionManager(store: store, fetch: { _, done in done([], nil) })
        let mdm = ManagedConfiguration(manager: manager, defaults: defaults)

        let cases = 150
        var slow = SlowCases()
        for i in 0..<cases {
            // Timed once, not with fastestRun: refresh() subscribes topics in the store, so a second
            // refresh of the same profile takes the cheaper already-applied path.
            let start = ProcessInfo.processInfo.systemUptime
            let secretKey = "SUPER_SECRET_ADMIN_KEY_\(i)"
            let secretVal = "SUPER_SECRET_PASSWORD_\(i)"
            let config: Any
            switch i % 6 {
            case 0:
                // Non-dictionary root
                config = rng.pick(["string-root", 42, ["a", "b"], true] as [Any])
            case 1:
                // Unknown secret keys: feedback MUST NOT echo secretKey or secretVal!
                config = [
                    "defaultServer": "https://mdm.invalid",
                    secretKey: secretVal,
                    "topics": [["server": "https://mdm.invalid", "topic": "ok-\(i)", "password": secretVal]]
                ] as [String: Any]
            case 2:
                // Hostile server URLs (embedded credentials, invalid schemes, ports, query/fragment)
                config = [
                    "defaultServer": rng.pick(HostileCorpus.oddURLs),
                    "topics": [["server": rng.pick(HostileCorpus.oddURLs), "topic": "t\(i)"]]
                ] as [String: Any]
            case 3:
                // Malformed topics array (not an array, or invalid topic names / oversized displayName)
                config = [
                    "topics": rng.nextBool()
                        ? ("not-an-array" as Any)
                        : ([
                            ["server": "https://mdm.invalid", "topic": "../evil"],
                            ["server": "https://mdm.invalid", "topic": String(repeating: "a", count: 65)],
                            ["server": "https://mdm.invalid", "topic": "valid-\(i)", "displayName": String(repeating: "x", count: 300)],
                            ["server": "https://mdm.invalid", "topic": "valid-\(i)", "displayName": 123],
                            "not-a-dict",
                        ] as [Any])
                ] as [String: Any]
            case 4:
                // Duplicate topics in same profile
                config = [
                    "topics": [
                        ["server": "https://mdm.invalid", "topic": "dup-\(i % 5)", "displayName": "One"],
                        ["server": "https://mdm.invalid/", "topic": "dup-\(i % 5)", "displayName": "Two"],
                    ]
                ] as [String: Any]
            default:
                // Valid topic with edge displayName
                config = [
                    "topics": [
                        ["server": "https://mdm.invalid", "topic": "good-\(i % 10)", "displayName": String(HostileCorpus.randomString(rng: &rng, maxLen: 64))]
                    ]
                ] as [String: Any]
            }

            defaults.set(config, forKey: ManagedConfiguration.configurationKey)
            mdm.refresh()

            // Invariant: feedback must NEVER leak unknown keys or values!
            if let fb = defaults.dictionary(forKey: ManagedConfiguration.feedbackKey),
               let errors = fb["errors"] as? [String] {
                for err in errors {
                    XCTAssertFalse(err.contains(secretKey), "case \(i): MDM feedback echoed unknown key")
                    XCTAssertFalse(err.contains(secretVal), "case \(i): MDM feedback echoed unknown secret value")
                }
            }
            // Invariant: ManagedConfiguration.server must only accept http(s) without credentials/query/fragment
            let rawServer = rng.pick(HostileCorpus.oddURLs)
            if let parsed = ManagedConfiguration.server(rawServer) {
                let comps = URLComponents(string: parsed)
                XCTAssertTrue(["http", "https"].contains(comps?.scheme?.lowercased() ?? ""), "case \(i): MDM server accepted non-http(s) \(parsed)")
                XCTAssertNil(comps?.user, "case \(i): MDM server accepted userinfo \(parsed)")
                XCTAssertNil(comps?.query, "case \(i): MDM server accepted query \(parsed)")
                XCTAssertNil(comps?.fragment, "case \(i): MDM server accepted fragment \(parsed)")
            }

            slow.note(i, since: start, limit: 0.5)
        }
        slow.check("MDM refresh")
    }
}

