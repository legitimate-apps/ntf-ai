// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import UserNotifications
import XCTest
@testable import ntfy

/// Topic invitations (topic-v1, from 1.40): decoding, the answer, the dismissal memory, the sync rules
/// and the banner.
final class TopicInviteTests: XCTestCase {
    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func carrier(_ object: Any, id: String = "invite", host: String = "ntf-ai.app") -> Action {
        carrier(data: json(object), id: id, host: host)
    }

    private func carrier(data: Data, id: String = "invite", host: String = "ntf-ai.app") -> Action {
        Action(id: id, action: "view", label: "Join in notif",
               url: "https://\(host)/docs/agents#topic-v1=" + TopicEncryption.base64urlEncode(data),
               method: nil, headers: nil, body: nil, clear: false)
    }

    private func button(_ answer: String, sequence: String = "abc123") -> Action {
        Action(id: answer, action: "http", label: answer.capitalized, url: "https://ntfy.sh/carrier", method: "POST",
               headers: ["X-Tags": "re-\(sequence),ans", "X-Priority": "1"], body: answer, clear: true)
    }

    private let good: [String: Any] = ["v": 1, "server": "https://ntfy.sh", "topic": "build-alerts",
                                       "name": "Build alerts", "icon": "🔔", "note": "CI results for main"]

    private func invite(server: String = "https://ntfy.sh", topic: String = "build-alerts") -> TopicInvite {
        TopicInvite(server: server, topic: topic)
    }

    // MARK: Decoding

    func testDecodesAGoodInvitation() throws {
        let found = try XCTUnwrap(TopicInvite.detect(in: [carrier(good), button("join"), button("dismiss")]))
        XCTAssertEqual(found.carrier, "invite")
        XCTAssertEqual(found.invite.server, "https://ntfy.sh")
        XCTAssertEqual(found.invite.topic, "build-alerts")
        XCTAssertEqual(found.invite.displayName, "Build alerts")
        XCTAssertEqual(found.invite.icon, "🔔")
        XCTAssertEqual(found.invite.note, "CI results for main")
        // Either hosted name carries it, and unknown keys are ignored.
        var extra = good
        extra["later"] = ["x": 1]
        XCTAssertNotNil(TopicInvite.detect(in: [carrier(extra, host: "ntfy-me.com")]))
        // Only the topic is required; the name falls back to it. The host is lowercased.
        let plain = try XCTUnwrap(TopicInvite.decode(json: json(["v": 1, "server": "https://Example.COM:8443/ntfy/", "topic": "a_b-1"])))
        XCTAssertEqual(plain.server, "https://example.com:8443/ntfy")
        XCTAssertEqual(plain.displayName, "a_b-1")
        XCTAssertEqual(TopicInvite.validServer("http://[::1]:8080"), "http://[::1]:8080")
    }

    func testRefusesOversizedJSON() {
        var big = good
        big["pad"] = String(repeating: "x", count: TopicInvite.maxJSONBytes)
        XCTAssertNil(TopicInvite.decode(json: json(big)))
        XCTAssertNil(TopicInvite.detect(in: [carrier(big)]))
    }

    func testRefusesBadServers() {
        for server in ["ftp://ntfy.sh", "https://user:pass@ntfy.sh", "https://token@ntfy.sh", "https://ntfy.sh?auth=x",
                       "https://ntfy.sh#frag", "https://", "ntfy.sh", " https://ntfy.sh", "https://ntfy.sh/a/../b",
                       "https://ntfy .sh", "javascript:alert(1)", "https://ntfy.sh:0",
                       "https://" + String(repeating: "a", count: 200) + ".com"] {
            var object = good
            object["server"] = server
            XCTAssertNil(TopicInvite.decode(json: json(object)), server)
        }
        var number = good
        number["server"] = 42
        XCTAssertNil(TopicInvite.decode(json: json(number)))
    }

    func testRefusesBadTopics() {
        for topic in ["", "has space", "slash/topic", String(repeating: "a", count: 65), "émoji", "docs", "v1", "account"] {
            var object = good
            object["topic"] = topic
            XCTAssertNil(TopicInvite.decode(json: json(object)), topic)
        }
        XCTAssertEqual(TopicInvite.reservedTopics, TopicLink.reservedNames)
    }

    func testRefusesUnknownVersionsAndBadFields() {
        for v in [0, 2, 99] as [Any] + [true, "1"] {
            var object = good
            object["v"] = v
            XCTAssertNil(TopicInvite.decode(json: json(object)), "\(v)")
        }
        var noVersion = good
        noVersion["v"] = nil
        XCTAssertNil(TopicInvite.decode(json: json(noVersion)))
        for (key, value) in [("name", String(repeating: "n", count: 41)), ("name", "two\nlines"), ("name", ""),
                             ("icon", "ab"), ("icon", "🔔🔔"), ("note", String(repeating: "n", count: 201))] {
            var object = good
            object[key] = value
            XCTAssertNil(TopicInvite.decode(json: json(object)), "\(key)=\(value)")
        }
        // Not JSON, not an object, or not base64url.
        XCTAssertNil(TopicInvite.decode(json: Data("nope".utf8)))
        XCTAssertNil(TopicInvite.decode(json: json([1, 2])))
        var broken = carrier(good)
        broken.url = "https://ntf-ai.app/docs/agents#topic-v1=***"
        XCTAssertNil(TopicInvite.detect(in: [broken]))
    }

    func testOnlyTheGuideLinkOnOurHostsCarriesIt() {
        XCTAssertNil(TopicInvite.detect(in: [carrier(good, host: "evil.example")]))
        var otherPath = carrier(good)
        otherPath.url = otherPath.url?.replacingOccurrences(of: "/docs/agents", with: "/docs/other")
        XCTAssertNil(TopicInvite.detect(in: [otherPath]))
        var http = carrier(good)
        http.action = "http"
        XCTAssertNil(TopicInvite.detect(in: [http]))
        // An ask-v2 link is not an invitation, and an invitation is not a typed question.
        XCTAssertEqual(AskSchema.detect(in: [carrier(good)]), AskSchema.Detection.none)
    }

    // MARK: The answer

    func testAnswerTagsAndBody() {
        XCTAssertEqual(TopicInviteAnswer.tags(sequence: "abc123"), "re-abc123,ans")
        XCTAssertEqual(TopicInviteAnswer.join.rawValue, "join")
        XCTAssertEqual(TopicInviteAnswer.dismiss.rawValue, "dismiss")
        XCTAssertEqual(TopicInviteAnswer.priority, 1)
        // The intake labels an untyped answer with its readable body; that reads back.
        XCTAssertEqual(TopicInviteAnswer(seenLabel: AnswerMessage.readable("join")), .join)
        XCTAssertEqual(TopicInviteAnswer(seenLabel: " Dismiss\n"), .dismiss)
        XCTAssertNil(TopicInviteAnswer(seenLabel: "approve"))
        // The tags make it an answer the ask intake takes in (`ans` + `re-<seq>`).
        XCTAssertEqual(AnswerMessage.answeredSequence(tags: TopicInviteAnswer.tags(sequence: "abc123").components(separatedBy: ",")), "abc123")
    }

    func testFallbackButtonsAreRecognisedOnlyOnAnInvitation() {
        let actions = [carrier(good), button("join"), button("dismiss")]
        XCTAssertEqual(TopicInvite.answerButton(actions[1], in: actions), .join)
        XCTAssertEqual(TopicInvite.answerButton(actions[2], in: actions), .dismiss)
        XCTAssertNil(TopicInvite.answerButton(actions[0], in: actions))
        // The same button on a message without an invitation is an ordinary http button.
        XCTAssertNil(TopicInvite.answerButton(button("join"), in: [button("join")]))
        var untagged = button("join")
        untagged.headers = nil
        XCTAssertNil(TopicInvite.answerButton(untagged, in: [carrier(good), untagged]))
    }

    func testAnInvitationIsNeverAnAgentQuestion() {
        let actions = [carrier(good), button("join"), button("dismiss")]
        XCTAssertFalse(AgentQuestion.isAgentQuestion(tags: ["agent"], actions: actions))
        XCTAssertFalse(AgentQuestion.locksAfterAnswer(tags: ["agent"], actions: actions))
        XCTAssertFalse(WaitingRule.isWaiting(actions: actions, time: Date(), entry: nil, tags: ["agent"]))
        // Without the invitation link the same buttons still make an agent's question.
        XCTAssertTrue(AgentQuestion.isAgentQuestion(tags: ["agent"], actions: [button("join")]))
    }

    // MARK: Dismissal memory

    func testDismissalsAreRememberedPerServerAndTopic() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TopicInviteTests.\(UUID().uuidString)"))
        let memory = TopicInviteMemory(defaults: defaults)
        let a = invite()
        XCTAssertFalse(memory.isDismissed(a))
        memory.dismiss(a)
        XCTAssertTrue(memory.isDismissed(a))
        // Any spelling of the same server matches; another topic or server doesn't.
        XCTAssertTrue(memory.isDismissed(invite(server: "https://ntfy.sh/")))
        XCTAssertFalse(memory.isDismissed(invite(topic: "other")))
        XCTAssertFalse(memory.isDismissed(invite(server: "https://ntfy.example.com")))
        // It survives a new instance (the extension reads the same defaults).
        XCTAssertTrue(TopicInviteMemory(defaults: defaults).isDismissed(a))
        memory.forget(a)
        XCTAssertFalse(memory.isDismissed(a))
        memory.markHandled(answerId: "m1")
        XCTAssertTrue(TopicInviteMemory(defaults: defaults).isHandled(answerId: "m1"))
        XCTAssertFalse(memory.isHandled(answerId: "m2"))
    }

    func testMemoryKeepsTheNewestPastItsLimit() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TopicInviteTests.\(UUID().uuidString)"))
        let memory = TopicInviteMemory(defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_000)
        for n in 0...TopicInviteMemory.limit { memory.dismiss(invite(topic: "t\(n)"), at: start.addingTimeInterval(Double(n))) }
        XCTAssertEqual(memory.state.dismissed.count, TopicInviteMemory.limit)
        XCTAssertFalse(memory.isDismissed(invite(topic: "t0")))
        XCTAssertTrue(memory.isDismissed(invite(topic: "t\(TopicInviteMemory.limit)")))
    }

    // MARK: Sync

    func testAnAnswerForAnInvitationThisDeviceDoesNotHoldIsIgnored() {
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: false, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: nil, authenticated: true, held: true, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
    }

    func testOnlyAnAuthenticatedJoinOnTheSameServerJoinsBySync() {
        // A plain-topic join: anyone who can publish there could have sent it.
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .join, authenticated: false, held: true, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
        XCTAssertTrue(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: true, invite: invite(server: "https://NTFY.sh/"),
                                                  carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
        // ntf-ai.app and its stored host are one server.
        XCTAssertTrue(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: true, invite: invite(server: "https://ntf-ai.app"),
                                                  carrierServer: HostedServer.canonicalBaseURL, subscribed: false, dismissedHere: false))
        // Another server always takes a tap, authenticated or not.
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: true, invite: invite(server: "https://ntfy.example.com"),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
        // Already subscribed, dismissed here, or a dismiss: nothing to do.
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: true, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: true, dismissedHere: false))
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .join, authenticated: true, held: true, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: true))
        XCTAssertFalse(TopicInviteSync.joinsBySync(answer: .dismiss, authenticated: true, held: true, invite: invite(),
                                                   carrierServer: "https://ntfy.sh", subscribed: false, dismissedHere: false))
    }

    func testAnotherDevicesAnswerOnlyChangesTheCard() {
        XCTAssertEqual(TopicInviteSync.status(answer: .join, subscribed: false, joining: false, dismissedHere: false), .joinedElsewhere)
        let dismissed = TopicInviteSync.status(answer: .dismiss, subscribed: false, joining: false, dismissedHere: false)
        XCTAssertEqual(dismissed, .dismissedElsewhere)
        // A dismiss from elsewhere leaves Join on the card.
        XCTAssertTrue(dismissed.joinable)
        XCTAssertEqual(TopicInviteSync.status(answer: nil, subscribed: false, joining: false, dismissedHere: false), .pending)
        XCTAssertEqual(TopicInviteSync.status(answer: .dismiss, subscribed: true, joining: false, dismissedHere: false), .joined)
        XCTAssertEqual(TopicInviteSync.status(answer: .join, subscribed: false, joining: false, dismissedHere: true), .dismissed)
    }

    // MARK: Abuse cases, through the store and the invitation center

    private struct Held {
        let store: Store
        let memory: TopicInviteMemory
        let row: ntfy.Notification
        let invite: TopicInvite
        let key: AnswerKey
        let suite: String
    }

    /// An invitation on a carrying topic, to a topic on the same (unreachable) server.
    private func holdInvitation() throws -> Held {
        let suite = "TopicInviteTests.\(UUID().uuidString)"
        let memory = TopicInviteMemory(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        // The answer log outlives an in-memory store (app group defaults): a fresh server per test.
        let server = "https://invite-\(UUID().uuidString.prefix(8).lowercased()).invalid"
        let subscription = store.saveSubscription(baseUrl: server, topic: "carrier")
        let object: [String: Any] = ["v": 1, "server": server, "topic": "target", "name": "Target"]
        let actions = [carrier(object), button("join", sequence: "seq1"), button("dismiss", sequence: "seq1")]
        _ = store.save(notificationsFromMessages: [
            Message(id: "inv-1", time: 1_800_000_000, event: "message", topic: "carrier", message: "Topic: target",
                    title: "New topic: Target", actions: actions, sequenceID: "seq1")
        ], withSubscription: subscription)
        let fetch = ntfy.Notification.fetchRequest()
        fetch.predicate = NSPredicate(format: "id == %@", "inv-1")
        let row = try XCTUnwrap(try store.context.fetch(fetch).first)
        return Held(store: store, memory: memory, row: row, invite: try XCTUnwrap(row.topicInvite),
                    key: try XCTUnwrap(AnswerKey(notification: row)), suite: suite)
    }

    private func answer(_ held: Held, _ body: String, verified: Bool, id: String = UUID().uuidString) {
        _ = held.store.ackLog.saveAnswer(AgentAck.SeenAnswer(id: id, time: 1_800_000_010, label: AnswerMessage.readable(body),
                                                             written: false, version: "inv-1", verified: verified),
                                         forKey: held.key.id)
    }

    @MainActor
    func testAForgedJoinOnAPlainTopicDoesNotSubscribe() throws {
        let held = try holdInvitation()
        defer { UserDefaults().removePersistentDomain(forName: held.suite) }
        answer(held, "join", verified: false)
        let center = TopicInviteCenter(store: held.store, memory: held.memory)
        XCTAssertTrue(center.joining.isEmpty, "an unauthenticated join must not start a subscribe")
        XCTAssertNil(held.store.getSubscription(baseUrl: held.invite.serverKey, topic: "target"))
        XCTAssertEqual(center.status(of: held.row, held.invite), .joinedElsewhere)
        XCTAssertEqual(center.pending.map(\.id), [held.invite.memoryKey], "it waits for a tap under Invitations")
    }

    @MainActor
    func testAnEncryptedJoinJoinsBySync() throws {
        let held = try holdInvitation()
        defer { UserDefaults().removePersistentDomain(forName: held.suite) }
        answer(held, "join", verified: true, id: "enc-1")
        let center = TopicInviteCenter(store: held.store, memory: held.memory)
        // The subscribe starts (it checks access first; this server can't be reached, so it stops there).
        XCTAssertEqual(center.joining, [held.invite.memoryKey])
        XCTAssertTrue(held.memory.isHandled(answerId: "enc-1"), "tried once, not on every change")
    }

    @MainActor
    func testAForgedDismissLeavesTheInvitationReachable() throws {
        let held = try holdInvitation()
        defer { UserDefaults().removePersistentDomain(forName: held.suite) }
        answer(held, "dismiss", verified: false)
        let center = TopicInviteCenter(store: held.store, memory: held.memory)
        let status = center.status(of: held.row, held.invite)
        XCTAssertEqual(status, .dismissedElsewhere)
        XCTAssertTrue(status.joinable, "the card keeps Join")
        XCTAssertFalse(held.memory.isDismissed(held.invite), "a re-invite still alerts")
        XCTAssertTrue(TopicInvite.isInvitation(held.row.actionsList()), "the card still shows")
    }

    // MARK: Banner

    func testBannerOffersJoinAndDismissButNotTheLink() {
        let actions = [carrier(good), button("join"), button("dismiss")]
        let banner = UNMutableNotificationContent.bannerActions(actions)
        XCTAssertEqual(banner.map(\.id), ["join", "dismiss"])
        let buttons = UNMutableNotificationContent.notificationActions(for: banner, from: actions, onMac: false, withoutUnlock: false)
        // Join opens the app (it may need to sign in); Dismiss runs like any http button.
        XCTAssertEqual(buttons[0].options, [.foreground])
        XCTAssertEqual(buttons[1].options, UNMutableNotificationContent.httpOptions(withoutUnlock: false))
        // The category tells the two apart from the same buttons on an ordinary message.
        XCTAssertNotEqual(UNMutableNotificationContent.actionCategoryIdentifier(for: banner, from: actions, onMac: false, withoutUnlock: false),
                          UNMutableNotificationContent.actionCategoryIdentifier(for: banner, onMac: false, withoutUnlock: false))
    }

    func testAReInviteOfADismissedTopicArrivesQuietly() throws {
        let memory = TopicInviteMemory.shared
        let topic = "invite-quiet-\(UUID().uuidString.prefix(8))"
        var object = good
        object["topic"] = topic
        let decoded = try XCTUnwrap(TopicInvite.decode(json: json(object)))
        defer { memory.forget(decoded) }
        var message = Message(id: "m1", time: 1, event: "message", topic: "carrier")
        message.priority = 4
        message.actions = [carrier(object), button("join"), button("dismiss")]
        let loud = UNMutableNotificationContent()
        loud.configureInterruption(message: message, criticalEnabled: false, criticalAuthorized: false)
        XCTAssertEqual(loud.interruptionLevel, .timeSensitive)
        memory.dismiss(decoded)
        let quiet = UNMutableNotificationContent()
        quiet.configureInterruption(message: message, criticalEnabled: false, criticalAuthorized: false)
        XCTAssertEqual(quiet.interruptionLevel, .passive)
        XCTAssertNil(quiet.sound)
    }
}
