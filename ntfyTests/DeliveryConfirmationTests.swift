// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// An agent that asked hears once from each device that its message arrived (`DeliveryConfirmation`,
/// 1.42), and nobody else hears anything.
final class DeliveryConfirmationTests: XCTestCase {
    private let base = "https://agents.example"
    private var suites: [String] = []
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var sent: [URLRequest] = []
    private var statuses: [Int?] = []
    private var defaults: UserDefaults!
    private var store: Store!
    private var subscription: Subscription!

    override func setUp() {
        super.setUp()
        (clock, sent, statuses) = (Date(timeIntervalSince1970: 1_800_000_000), [], [])
        defaults = device()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)
        store.notificationRemover = { _ in }
        store.ingestClock = { [unowned self] in self.clock }
        store.deliveryConfirmer = confirmer(defaults)
        subscription = store.saveSubscription(baseUrl: base, topic: "ops")
    }

    override func tearDown() {
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        store = nil
        super.tearDown()
    }

    private func device() -> UserDefaults {
        suites.append("delivery-confirmation-\(UUID().uuidString)")
        return UserDefaults(suiteName: suites.last!)!
    }

    /// Answers each request at once with the next of `statuses`, or 200.
    private func confirmer(_ defaults: UserDefaults) -> DeliveryConfirmer {
        DeliveryConfirmer(defaults: defaults, now: { [unowned self] in self.clock }, cooldown: ServerCooldown(defaults: nil),
                          transport: { [unowned self] request, _, done in
                              self.sent.append(request)
                              done(self.statuses.isEmpty ? 200 : self.statuses.removeFirst())
                          }, hold: { $0 {} }, retry: { $0() })
    }

    private func message(_ id: String, sequence: String? = nil, age: TimeInterval = 1, tags: [String] = ["agent", "rcpt"]) -> Message {
        Message(id: id, time: Int64(clock.timeIntervalSince1970 - age), event: "message", topic: "ops", message: "Deploy?",
                tags: tags, sequenceID: sequence)
    }

    private func push(_ message: Message) { _ = store.ingest(pushedMessage: message, baseUrl: base, topic: "ops") }
    private func poll(_ messages: Message...) throws {
        _ = store.save(notificationsFromMessages: messages, polledWith: try XCTUnwrap(store.pollRequest(for: subscription)))
    }
    private var bodies: [String] { sent.map { String(decoding: $0.httpBody ?? Data(), as: UTF8.self) } }

    func testAPushedQuestionIsConfirmedOnceOnTheAnswersTopic() throws {
        XCTAssertTrue(store.saveUser(baseUrl: base, username: "phil", password: "pass"))
        push(message("m1", sequence: "ask-1"))

        let request = try XCTUnwrap(sent.first)
        XCTAssertEqual(request.url?.absoluteString, base + "/ops-answers")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNotNil(bodies[0].range(of: "^delivered:ask-1:[0-9a-f]{8}$", options: .regularExpression), bodies[0])
        XCTAssertEqual(request.value(forHTTPHeaderField: "Tags"), "agent,dlv,re-ask-1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Priority"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic " + Data("phil:pass".utf8).base64EncodedString())

        // The same push again, the app's own poll of it, and the agent's reminder on that question.
        push(message("m1", sequence: "ask-1"))
        try poll(message("m1", sequence: "ask-1"), message("m2", sequence: "ask-1", age: 0, tags: ["agent", "rcpt", "rem-1"]))
        XCTAssertEqual(sent.count, 1)
    }

    func testAMessageFoundByAPollIsConfirmedUnlessItIsAlreadySettled() throws {
        try poll(message("m1", sequence: "open"), message("m2", sequence: "done"),
                 message("m3", sequence: "done", age: 0, tags: ["agent", "ack"]))
        XCTAssertEqual(bodies.map { $0.components(separatedBy: ":")[1] }, ["open"])
    }

    /// From 1.45: nobody is told of a message on a topic kept in the app only, so the agent isn't told it arrived.
    func testATopicKeptInTheAppOnlyConfirmsNothing() throws {
        try store.setTopicAppOnly(true, subscription: subscription)
        push(message("m1"))
        try poll(message("m2"))
        XCTAssertEqual(bodies, [])
        try store.setTopicAppOnly(false, subscription: subscription)
        push(message("m3"))
        XCTAssertEqual(sent.count, 1, "back on push")
    }

    func testNothingIsSentWithoutBeingAskedOrWhenItNoLongerMatters() {
        push(message("plain", tags: ["agent"]))
        push(message("not-an-agent", tags: ["rcpt"]))
        push(message("expired", age: 60, tags: ["agent", "rcpt", "exp-\(Int64(clock.timeIntervalSince1970) - 1)"]))
        push(message("old", age: 25 * 3600))
        defaults.set(false, forKey: DeliveryConfirmation.settingKey)
        push(message("switched-off"))
        XCTAssertEqual(bodies, [])
        defaults.set(true, forKey: DeliveryConfirmation.settingKey)
        push(message("on"))
        XCTAssertEqual(sent.count, 1, "control")
    }

    /// The request for a confirmation is inside the encrypted text: a device that can't read the
    /// message must not say it arrived.
    func testAnEncryptedQuestionIsConfirmedOnlyWhereItCanBeRead() throws {
        func sealed(_ id: String) throws -> Message {
            let key = try XCTUnwrap(TopicEncryption.deriveKey(password: "correct horse", topicUrl: topicUrl(baseUrl: base, topic: "ops")))
            let text = try TopicEncryption.encrypt(Data(#"{"message":"Deploy?","tags":["agent","rcpt"]}"#.utf8), key: key)
            return Message(id: id, time: Int64(clock.timeIntervalSince1970), event: "message", topic: "ops", message: text, sequenceID: id)
        }
        push(try sealed("locked"))
        XCTAssertEqual(bodies, [])
        XCTAssertNotNil(store.setEncryptionPassword("correct horse", for: subscription))
        push(try sealed("readable"))
        XCTAssertEqual(bodies.map { $0.components(separatedBy: ":")[1] }, ["readable"])
    }

    func testAFailedSendIsTriedOnceMoreAndARefusalEndsItForTheDay() {
        statuses = [nil, 200]
        push(message("no-network"))
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(bodies[0], bodies[1], "the agent counts one device")
        statuses = [503, 503]
        push(message("server-down"))
        XCTAssertEqual(sent.count, 4)

        statuses = [403]
        push(message("read-only"))
        push(message("read-only-2"))
        XCTAssertEqual(sent.count, 5)
        clock += 25 * 3600
        push(message("next-day"))
        XCTAssertEqual(sent.count, 6)
    }

    /// Anyone who can write to a topic can ask, and each confirmation uses up the allowance the
    /// person's own answers need.
    func testAFloodOfRequestsIsCutOff() {
        for i in 0..<40 { push(message("flood-\(i)")) }
        XCTAssertEqual(sent.count, DeliveryConfirmation.hourlyLimit)
        for hour in 1...5 {
            clock += 3601
            for i in 0..<40 { push(message("flood-\(hour)-\(i)")) }
        }
        XCTAssertEqual(sent.count, DeliveryConfirmation.dailyLimit)
    }

    func testTheMarkTellsDevicesApartButNotAcrossMessages() {
        let phone = device(), question = message("m1")
        // The app and the extension share their defaults; both asked at the same moment send one mark.
        confirmer(phone).confirm([question], baseUrl: base, credential: nil)
        phone.removeObject(forKey: DeliveryConfirmer.logKey)
        confirmer(phone).confirm([question, message("m2")], baseUrl: base, credential: nil)
        confirmer(device()).confirm([question], baseUrl: base, credential: nil)
        let marks = bodies.map { $0.components(separatedBy: ":")[2] }
        XCTAssertEqual(marks.count, 4)
        XCTAssertEqual(marks[0], marks[1])
        XCTAssertEqual(Set(marks).count, 3, "another message and another device each have their own")
    }

    func testItsTagsAreNeverShown() {
        XCTAssertTrue(["rcpt", "dlv"].allSatisfy(ProtocolTag.isHidden))
    }
}
