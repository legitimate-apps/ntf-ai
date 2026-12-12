// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import UserNotifications
import XCTest
@testable import ntfy

/// 1.39: an answer an agent doesn't confirm says so, and a banner can't approve by accident.
final class AnswerConfirmationTests: XCTestCase {
    private var store: Store!
    private var log: AnswerLog!
    private var acks: AckLog!
    private var suites: [String] = []
    private let base = "https://ntf-ai.app"

    private func defaults() -> UserDefaults {
        let name = "answer-confirmation-tests-\(UUID().uuidString)"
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

    /// A question on `topic`, sequence `sequence`, with Approve and Deny.
    private func question(topic: String = "agent-topic", sequence: String, tags: [String] = ["agent"]) throws -> ntfy.Notification {
        let approve = Action(id: "approve-\(sequence)", action: "http", label: "Approve", url: "\(base)/\(topic)-answers",
                             method: "POST", headers: nil, body: "reply:\(sequence):approve", clear: nil)
        let deny = Action(id: "deny-\(sequence)", action: "http", label: "Deny", url: "\(base)/\(topic)-answers",
                          method: "POST", headers: nil, body: "reply:\(sequence):deny", clear: nil)
        let subscription = store.saveSubscription(baseUrl: base, topic: topic)
        let message = Message(id: "q-\(sequence)", time: Int64(Date().timeIntervalSince1970), event: "message", topic: topic,
                              message: "Run rm -rf build?", tags: tags, actions: [approve, deny], sequenceID: sequence)
        _ = store.save(notificationsFromMessages: [message], withSubscription: subscription)
        store.context.processPendingChanges()
        let request = ntfy.Notification.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", "q-\(sequence)")
        return try XCTUnwrap(try store.context.fetch(request).first)
    }

    private func ack(topic: String = "agent-topic", sequence: String, withdrawn: Bool? = nil) {
        acks.save(AgentAck.Record(id: "ack-\(sequence)", time: Int64(Date().timeIntervalSince1970), note: nil, answer: "Approve",
                                  version: "q-\(sequence)", withdrawn: withdrawn),
                  forKey: AckLog.key(baseUrl: base, topic: topic, sequence: sequence))
    }

    private func answer(_ row: ntfy.Notification, at: Date) throws {
        let key = try XCTUnwrap(AnswerKey(notification: row))
        log.record(key, AnswerEntry(kind: .tap, label: "Approve", text: nil, at: at, ok: true))
    }

    private func agentStatus(_ row: ntfy.Notification, shows: Bool = true, now: Date) -> AgentReceipt.Agent? {
        AgentReceipt(notification: row, log: log, acks: acks, shows: shows, now: now).agent
    }

    // MARK: Sent, but the agent hasn't confirmed

    func testAnAnswerTheAgentDoesNotConfirmSaysSoAfterAMinute() throws {
        ack(sequence: "earlier")                    // this topic's agent has confirmed before
        let row = try question(sequence: "now")
        let sent = Date()
        try answer(row, at: sent)

        XCTAssertNil(agentStatus(row, now: sent.addingTimeInterval(AnswerConfirmation.timeout - 1)),
                     "inside the minute the answer is only sent")
        XCTAssertEqual(agentStatus(row, now: sent.addingTimeInterval(AnswerConfirmation.timeout)), .unconfirmed(sent))
        let summary = AnswerSummary(receipt: AgentReceipt(notification: row, log: log, acks: acks, shows: true,
                                                          now: sent.addingTimeInterval(120)))
        XCTAssertEqual(summary.statuses, [.sent(sent), .unconfirmed(sent)])
        XCTAssertFalse(AgentReceipt(notification: row, log: log, acks: acks, shows: true, now: sent.addingTimeInterval(120)).resolved,
                       "unconfirmed is not resolved: an ack can still come")

        // The ack comes late: it wins.
        ack(sequence: "now")
        guard case .got = agentStatus(row, now: sent.addingTimeInterval(600)) else {
            return XCTFail("a late ack turns the line to Agent got it")
        }
    }

    func testNoUnconfirmedLineWhereNoAckIsDue() throws {
        let sent = Date(), later = sent.addingTimeInterval(600)

        // An agent that has never confirmed on this topic (a plain script): nothing to miss.
        let silent = try question(topic: "script-topic", sequence: "s1")
        try answer(silent, at: sent)
        XCTAssertNil(agentStatus(silent, now: later))

        // A withdrawal isn't a confirmation habit.
        ack(topic: "script-topic", sequence: "old", withdrawn: true)
        XCTAssertNil(agentStatus(silent, now: later))

        // Confirmations turned off in Settings.
        ack(sequence: "earlier")
        let off = try question(sequence: "q2")
        try answer(off, at: sent)
        XCTAssertNil(agentStatus(off, shows: false, now: later))

        // Not an agent's question: a plain button is pressed again and again, never acked.
        let plain = try question(sequence: "q3", tags: ["bulb"])
        try answer(plain, at: sent)
        XCTAssertNil(agentStatus(plain, now: later))

        // A failed send says it failed, not unconfirmed.
        let failed = try question(sequence: "q4")
        log.record(try XCTUnwrap(AnswerKey(notification: failed)), AnswerEntry(kind: .tap, label: "Approve", text: nil, at: sent, ok: false))
        XCTAssertNil(agentStatus(failed, now: later))
    }

    func testTheBannerFollowUpFiresAfterTheTimeoutAndTheAckCancelsIt() throws {
        let tag = ActionResultTag(baseUrl: base, topic: "agent-topic", sequence: "now")
        let request = AnswerConfirmation.followUp(label: "Approve", tag: tag)
        XCTAssertEqual((request.trigger as? UNTimeIntervalNotificationTrigger)?.timeInterval, AnswerConfirmation.timeout)
        XCTAssertEqual(request.content.title, "Approve sent, but the agent hasn't confirmed")
        XCTAssertNil(request.content.sound, "it says what the ✅ can't; it makes no sound")
        XCTAssertEqual(ActionResultTag(userInfo: request.content.userInfo), tag)
        XCTAssertEqual(request.identifier, AnswerConfirmation.identifier(for: tag))

        // The ack's removal names the same follow-up; the person's own answer doesn't.
        let ack = SequenceRemoval(baseUrl: base + "/", topic: "agent-topic", sequence: "now", clearsActionResult: true)
        XCTAssertEqual(ack.settledTag.map(AnswerConfirmation.identifier(for:)), request.identifier)
        XCTAssertNil(SequenceRemoval(baseUrl: base, topic: "agent-topic", sequence: "now").settledTag)

        XCTAssertTrue(AnswerConfirmation.expects(baseUrl: base, topic: "agent-topic", locks: true, shows: true, acks: acks) == false,
                      "no follow-up before the topic's agent has ever confirmed")
        self.ack(sequence: "earlier")
        XCTAssertTrue(AnswerConfirmation.expects(baseUrl: base, topic: "agent-topic", locks: true, shows: true, acks: acks))
        XCTAssertFalse(AnswerConfirmation.expects(baseUrl: base, topic: "agent-topic", locks: false, shows: true, acks: acks))
    }

    // MARK: Apple Watch Double Tap and the lock

    /// Double Tap invokes a notification's first nondestructive action (Apple, "Adding actions to
    /// notifications on watchOS"). No http button may be one, on any platform or setting.
    func testNoHTTPButtonIsDoubleTapsNondestructiveTarget() {
        let approve = Action(id: "a", action: "http", label: "Approve", url: "\(base)/t-answers", method: "POST",
                             headers: nil, body: nil, clear: nil)
        let deny = Action(id: "d", action: "http", label: "Deny", url: "\(base)/t-answers", method: "POST",
                          headers: nil, body: nil, clear: nil)
        for mac in [false, true] {
            for withoutUnlock in [false, true] {
                let actions = UNMutableNotificationContent.notificationActions(for: [approve, deny], onMac: mac,
                                                                              withoutUnlock: withoutUnlock)
                XCTAssertNil(actions.first { !$0.options.contains(.destructive) },
                             "mac \(mac), withoutUnlock \(withoutUnlock): a pinch must not answer")
            }
        }
    }

    func testButtonsThatAskForFaceIDShowALock() {
        let approve = Action(id: "a", action: "http", label: "Approve", url: "\(base)/t-answers", method: "POST",
                             headers: nil, body: nil, clear: nil)
        let link = Action(id: "v", action: "view", label: "Open PR", url: "https://example.com/pr/1", method: nil,
                          headers: nil, body: nil, clear: nil)
        let locked = UNMutableNotificationContent.notificationActions(for: [approve, link], onMac: false, withoutUnlock: false)
        XCTAssertNotNil(locked[0].icon, "Approve asks for Face ID, so it shows the lock")
        XCTAssertNil(locked[1].icon, "a link opens the app; no lock")
        let unlocked = UNMutableNotificationContent.notificationActions(for: [approve], onMac: false, withoutUnlock: true)
        XCTAssertNil(unlocked[0].icon, "with Use buttons without unlocking on, nothing asks, so no lock")
        XCTAssertNil(UNMutableNotificationContent.notificationActions(for: [approve], onMac: true)[0].icon,
                     "a Mac never asks to unlock")
    }
}
