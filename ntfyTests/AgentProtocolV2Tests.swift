// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import UserNotifications
import XCTest
@testable import ntfy

/// Agent protocol v2 (SPEC.md, 2026-11-15), O2-O6: typed questions, answers, hidden old paths and
/// deadlines. Red on 7bb2cca (build 52).
final class AgentProtocolV2Tests: XCTestCase {
    // MARK: fixtures

    private struct Fixture {
        let name: String
        let schema: [String: Any]
        let answers: [[String: Any]]
    }

    private func fixtures() throws -> [String: Fixture] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ask-v2", withExtension: "json"), "fixture bundled")
        let list = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        return Dictionary(uniqueKeysWithValues: list.map { item in
            let fixture = Fixture(name: item["name"] as! String, schema: item["schema"] as! [String: Any],
                                  answers: item["answers"] as? [[String: Any]] ?? [])
            return (fixture.name, fixture)
        })
    }

    private func json(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func carrier(_ schema: [String: Any], id: String = "ask", host: String = "ntf-ai.app") -> Action {
        carrier(data: json(schema), id: id, host: host)
    }

    private func carrier(data: Data, id: String = "ask", host: String = "ntf-ai.app") -> Action {
        Action(id: id, action: "view", label: "Answer in notif",
               url: "https://\(host)/docs/agents#ask-v2=" + TopicEncryption.base64urlEncode(data),
               method: nil, headers: nil, body: nil, clear: nil)
    }

    private func schema(_ object: [String: Any]) -> AskSchema? { AskSchema.decode(json: json(object)) }

    // MARK: schema decoding (SPEC 2)

    func testFixtureSchemasA1ToA6DecodeAndA7A8AreUnknown() throws {
        let all = try fixtures()
        let expected: [String: AskSchema.Kind] = ["A1": .choice, "A2": .choice, "A3": .number, "A4": .date, "A5": .text, "A6": .form]
        for (name, kind) in expected {
            let decoded = try XCTUnwrap(schema(try XCTUnwrap(all[name]).schema), "\(name) decodes")
            XCTAssertEqual(decoded.kind, kind, name)
        }
        XCTAssertNil(schema(try XCTUnwrap(all["A7"]).schema), "v:3 is unknown")
        XCTAssertNil(schema(try XCTUnwrap(all["A8"]).schema), "an unknown kind is unknown")

        let a1 = try XCTUnwrap(schema(all["A1"]!.schema))
        XCTAssertEqual(a1.expires, 1794780000)
        guard case .choice(let choice) = a1.input else { return XCTFail("A1 is a choice") }
        XCTAssertEqual(choice.options.map(\.key), ["staging", "prod", "both"])
        XCTAssertEqual(choice.options.map(\.destructive), [false, true, false])
        XCTAssertFalse(choice.multi)
        let a2 = try XCTUnwrap(schema(all["A2"]!.schema))
        guard case .choice(let multi) = a2.input else { return XCTFail("A2 is a choice") }
        XCTAssertEqual([multi.minCount, multi.maxCount], [1, 2])
        let a3 = try XCTUnwrap(schema(all["A3"]!.schema))
        XCTAssertEqual(a3.hint, "Reply with a number from 1 to 64 (GB).")
        guard case .number(let number) = a3.input else { return XCTFail("A3 is a number") }
        XCTAssertEqual(number.step, Decimal(string: "0.5"))
        XCTAssertEqual(number.unit, "GB")
        let a6 = try XCTUnwrap(schema(all["A6"]!.schema))
        guard case .form(let fields) = a6.input else { return XCTFail("A6 is a form") }
        XCTAssertEqual(fields.map(\.key), ["branch", "replicas", "when"])
        XCTAssertEqual(fields.map(\.optional), [false, false, true])
    }

    func testSchemasBreakingALimitAreUnknown() {
        let options: [[String: Any]] = [["k": "a", "l": "A"], ["k": "b", "l": "B"]]
        XCTAssertNotNil(schema(["v": 2, "kind": "choice", "options": options, "future": ["x": 1]]), "unknown keys are ignored")
        XCTAssertNil(schema(["v": 3, "kind": "choice", "options": options]))
        XCTAssertNil(schema(["v": 2, "kind": "slider"]))
        XCTAssertNil(schema(["v": "2", "kind": "choice", "options": options]), "wrong type")
        XCTAssertNil(schema(["v": 2, "kind": "choice", "options": [["k": "a,b", "l": "A"], ["k": "c", "l": "C"]]]), "bad option key")
        XCTAssertNil(schema(["v": 2, "kind": "choice", "options": [["k": "a", "l": "A"]]]), "one option")
        XCTAssertNil(schema(["v": 2, "kind": "choice", "options": [["k": "a", "l": String(repeating: "x", count: 41)], ["k": "b", "l": "B"]]]))
        XCTAssertNil(schema(["v": 2, "kind": "number", "step": 0]))
        XCTAssertNil(schema(["v": 2, "kind": "text", "max": 1001]))
        XCTAssertNil(schema(["v": 2, "kind": "text", "rem": 4]))
        XCTAssertNil(schema(["v": 2, "kind": "form", "fields": [["k": "a", "l": "A", "kind": "choice", "multi": true,
                                                                 "options": options]]]), "no multi choice in a form")

        // Exactly 1536 bytes decodes; 1537 does not.
        func padded(to size: Int) -> Data {
            let base = json(["v": 2, "kind": "text", "pad": ""])
            return json(["v": 2, "kind": "text", "pad": String(repeating: "p", count: size - base.count)])
        }
        XCTAssertEqual(padded(to: 1536).count, 1536)
        XCTAssertNotNil(AskSchema.decode(json: padded(to: 1536)))
        XCTAssertEqual(padded(to: 1537).count, 1537)
        XCTAssertNil(AskSchema.decode(json: padded(to: 1537)))
    }

    func testOnlyTheGuideLinkOnEitherHostedNameCarriesASchema() throws {
        let object: [String: Any] = ["v": 2, "kind": "text"]
        XCTAssertNotNil(AskSchema.detect(in: [carrier(object)]).schema)
        XCTAssertNotNil(AskSchema.detect(in: [carrier(object, host: "ntfy-me.com")]).schema)
        XCTAssertEqual(AskSchema.detect(in: [carrier(object, host: "evil.example")]), .none)
        XCTAssertEqual(AskSchema.detect(in: [carrier(["v": 3, "kind": "text"])]), .unsupported(carrier: "ask"))
    }

    // MARK: answers (SPEC 2, appendix A)

    /// Free replies are `ntf`'s to read ("3" for the third option, a label, "Branch: main"); the app
    /// never sends them as typed answers, so it doesn't parse them either.
    private let freeReplies: Set<String> = ["A1|3", "A1|Production", "A6|Branch: main\nReplicas: 2"]

    func testFixtureAnswerBodiesMatchTheSchema() throws {
        for (name, fixture) in try fixtures() where !fixture.answers.isEmpty {
            let decoded = try XCTUnwrap(schema(fixture.schema), name)
            for answer in fixture.answers {
                let body = answer["body"] as! String
                guard !freeReplies.contains("\(name)|\(body)") else { continue }
                let parsed = decoded.answer(fromBody: body)
                if answer["valid"] as! Bool {
                    let value = try XCTUnwrap(parsed, "\(name) accepts \(body)")
                    let canonical = try XCTUnwrap(decoded.body(for: value))
                    // The app always writes the canonical form: keys in option order.
                    XCTAssertEqual(decoded.answer(fromBody: canonical), value, "\(name) \(body)")
                    XCTAssertEqual(try answerJSON(value), try normalized(answer["value"]!), "\(name) \(body)")
                } else {
                    XCTAssertNil(parsed, "\(name) rejects \(body)")
                }
            }
        }
    }

    private func answerJSON(_ answer: AskAnswer) throws -> NSObject {
        switch answer {
        case .choice(let keys): return keys.count == 1 ? keys[0] as NSObject : keys as NSObject
        case .number(let n): return NSDecimalNumber(decimal: n)
        case .date(let t), .text(let t): return t as NSObject
        case .form(let values): return try values.mapValues { try answerJSON($0) } as NSObject
        }
    }

    private func normalized(_ value: Any) throws -> NSObject {
        if let number = value as? NSNumber { return NSDecimalNumber(string: number.stringValue) }
        if let object = value as? [String: Any] { return try object.mapValues { try normalized($0) } as NSObject }
        return value as! NSObject
    }

    func testAnswerBodiesAreTheWireFormatInEveryLanguage() throws {
        let all = try fixtures()
        let a1 = try XCTUnwrap(schema(all["A1"]!.schema))
        XCTAssertEqual(a1.body(for: .choice(["prod"])), "prod")
        XCTAssertNil(a1.body(for: .choice(["prod", "both"])), "single choice")
        let a2 = try XCTUnwrap(schema(all["A2"]!.schema))
        XCTAssertEqual(a2.body(for: .choice(["c", "a"])), "a,c", "options order")
        XCTAssertNil(a2.body(for: .choice(["a", "b", "c"])), "over max")

        // A German phone shows and reads 12,5 and still sends 12.5.
        let german = Locale(identifier: "de_DE")
        let a3 = try XCTUnwrap(schema(all["A3"]!.schema))
        let typed = try XCTUnwrap(AskNumbers.parseTyped("12,5", locale: german))
        XCTAssertEqual(a3.body(for: .number(typed)), "12.5")
        XCTAssertEqual(AskNumbers.display(typed, locale: german), "12,5")
        XCTAssertEqual(a3.summary(.number(typed), locale: german), "12,5 GB")
        XCTAssertNil(a3.body(for: .number(Decimal(string: "12.25")!)), "off step")
        XCTAssertNil(a3.body(for: .number(65)), "over max")
        XCTAssertEqual(a3.body(for: .number(64)), "64")

        let a4 = try XCTUnwrap(schema(all["A4"]!.schema))
        let utc = TimeZone(identifier: "UTC")!
        let picked = try XCTUnwrap(AskDates.pickerDate("2026-11-16", mode: .date, timeZone: utc))
        XCTAssertEqual(AskDates.wire(picked, mode: .date, timeZone: utc), "2026-11-16")
        XCTAssertEqual(a4.body(for: .date("2026-11-16")), "2026-11-16")
        XCTAssertNil(a4.body(for: .date("2027-01-01")))
        let berlin = TimeZone(identifier: "Europe/Berlin")!
        let instant = Date(timeIntervalSince1970: 1_794_816_000) // 2026-11-16T08:00:00Z
        XCTAssertEqual(AskDates.wire(instant, mode: .datetime, timeZone: berlin), "2026-11-16T09:00:00+01:00")
        XCTAssertEqual(AskDates.wire(instant, mode: .time, timeZone: berlin), "09:00")

        let a5 = try XCTUnwrap(schema(all["A5"]!.schema))
        XCTAssertEqual(a5.body(for: .text("  release/1.27 \n")), "release/1.27", "trimmed")
        XCTAssertNil(a5.body(for: .text("   ")))

        let a6 = try XCTUnwrap(schema(all["A6"]!.schema))
        XCTAssertEqual(a6.body(for: .form(["branch": .text("main"), "replicas": .number(2)])),
                       #"{"branch":"main","replicas":2}"#, "compact, numbers as numbers, empty optional omitted")
        XCTAssertNil(a6.body(for: .form(["branch": .text("main")])), "a required field is missing")
        XCTAssertEqual(a6.body(for: .form(["branch": .text("a\"b"), "replicas": .number(Decimal(string: "1")!),
                                           "when": .date("2026-11-16T09:30:00-08:00")])),
                       #"{"branch":"a\"b","replicas":1,"when":"2026-11-16T09:30:00-08:00"}"#)
    }

    // MARK: what a 1.27 page hides (SPEC 4, version rules)

    func testANativeQuestionHidesItsOldAnswerPathsButKeepsOtherLinks() throws {
        let topic = "https://ntfy-me.com/deploys"
        let schemaObject = try XCTUnwrap(try fixtures()["A1"]).schema
        let ask = carrier(schemaObject)
        let prod = Action(id: "h1", action: "http", label: "Production", url: "https://ntf-ai.app/deploys-answers",
                          method: "POST", headers: nil, body: "reply:q7:prod", clear: nil)
        let other = Action(id: "h2", action: "http", label: "Other topic", url: "https://ntfy-me.com/elsewhere-answers",
                           method: "POST", headers: nil, body: "reply:q7:prod", clear: nil)
        let reply = Action(id: "r1", action: "view", label: "Reply",
                           url: "https://ntf-ai.app/docs/agents#reply-v1=" + topic.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!,
                           method: nil, headers: nil, body: nil, clear: nil)
        let pr = Action(id: "v1", action: "view", label: "Open PR", url: "https://github.com/x/y/pull/1",
                        method: nil, headers: nil, body: nil, clear: nil)
        let actions = [ask, prod, other, reply, pr]
        guard case .native(_, let carrierID) = AskSchema.detect(in: actions) else { return XCTFail("native") }
        let visible = AskSchema.visibleActions(actions, carrier: carrierID, sequence: "q7", topicURL: topic)
        XCTAssertNotNil(BannerReply.destination(for: reply), "fixture is a real reply link")
        XCTAssertEqual(visible.map(\.id), ["h2", "v1"])
        // The banner keeps every old path; only the ask-v2 link goes.
        XCTAssertEqual(UNMutableNotificationContent.bannerActions(actions).map(\.id), ["h1", "h2", "r1", "v1"])
        // A link this build can't render stays where 1.26 shows it.
        let unknown = carrier(["v": 3, "kind": "choice"], id: "ask3")
        XCTAssertEqual(UNMutableNotificationContent.bannerActions([unknown, prod]).map(\.id), ["ask3", "h1"])
    }

    func testTheHintIsStrippedOnlyFromTheEndOfTheBody() {
        let hint = "Reply with a number from 1 to 64 (GB)."
        XCTAssertEqual(AskSchema.strippingHint("How much memory?\n\n" + hint, hint: hint), "How much memory?")
        XCTAssertEqual(AskSchema.strippingHint("How much memory?\n" + hint, hint: hint), "How much memory?\n" + hint)
        XCTAssertEqual(AskSchema.strippingHint(hint + "\n\nHow much?", hint: hint), hint + "\n\nHow much?")
        XCTAssertEqual(AskSchema.strippingHint("Body", hint: nil), "Body")
    }

    func testProtocolTagsAreHidden() {
        XCTAssertTrue(ProtocolTag.isHidden("ans"))
        XCTAssertTrue(ProtocolTag.isHidden("@Claude Code"))
        XCTAssertTrue(ProtocolTag.isHidden("re-q7"))
        XCTAssertFalse(ProtocolTag.isHidden("@"))
        XCTAssertTrue(ProtocolTag.isHidden("agent"), "every agent message has it, so it says nothing")
        XCTAssertFalse(ProtocolTag.isHidden("agents"), "only the exact tag")
    }

    // MARK: publishing an answer (SPEC 2)

    func testTheAnswerGoesToTheMainTopicTaggedReplyAndAns() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        let subscription = store.saveSubscription(baseUrl: "https://ntfy-me.com", topic: "deploys")
        let key = AnswerKey(baseUrl: "https://ntfy-me.com", topic: "deploys", sequence: "q7")
        XCTAssertEqual(AgentReply.answerTags(for: key), "re-q7,ans")

        let plain = try XCTUnwrap(ApiService.shared.publishRequest(subscription: subscription, user: nil, message: "12.5",
                                                                    title: "", priority: 3, tags: parseAllTags("re-q7,ans")))
        XCTAssertEqual(plain.url?.absoluteString, "https://ntfy-me.com/deploys", "the main topic, not -answers")
        XCTAssertEqual(plain.value(forHTTPHeaderField: "Tags"), "re-q7,ans")
        XCTAssertEqual(plain.value(forHTTPHeaderField: "Priority"), "3")
        XCTAssertEqual(plain.httpBody, Data("12.5".utf8))

        let secret = Data(repeating: 9, count: 32)
        let sealed = try XCTUnwrap(ApiService.shared.publishRequest(subscription: subscription, user: nil, message: "12.5",
                                                                     title: "", priority: 3, tags: ["re-q7", "ans", "phone"],
                                                                     encryptionKey: secret))
        XCTAssertEqual(sealed.value(forHTTPHeaderField: "Tags"), "re-q7,ans", "protocol tags outside, nothing else")
        let payload = try TopicEncryption.decryptPayload(String(decoding: try XCTUnwrap(sealed.httpBody), as: UTF8.self), key: secret)
        XCTAssertEqual(payload.tags, ["re-q7", "ans", "phone"], "and inside")
        XCTAssertEqual(payload.message, "12.5")
    }

    // MARK: deadlines (SPEC 7)

    func testAQuestionPastItsDeadlineStopsWaiting() {
        let exp: Int64 = 1_800_000_000
        let actions = [carrier(["v": 2, "kind": "text", "exp": exp])]
        let asked = Date(timeIntervalSince1970: TimeInterval(exp) - 3600)
        XCTAssertTrue(WaitingRule.isWaiting(actions: actions, time: asked, entry: nil, tags: ["agent"],
                                            now: Date(timeIntervalSince1970: TimeInterval(exp) - 1)))
        XCTAssertFalse(WaitingRule.isWaiting(actions: actions, time: asked, entry: nil, tags: ["agent"],
                                             now: Date(timeIntervalSince1970: TimeInterval(exp))))
    }

    // MARK: fix round (REVIEW-app-independent MINOR 1, 2, 4; interop)

    /// MINOR 2: a picked date and time goes out on the minute.
    func testDatetimeAnswersAreWholeMinutes() {
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let picked = Date(timeIntervalSince1970: 1_794_816_047) // 2026-11-16T00:00:47-08:00
        XCTAssertEqual(AskDates.wire(picked, mode: .datetime, timeZone: la), "2026-11-16T00:00:00-08:00")
    }

    /// MINOR 1: a date row nobody picked sends nothing, so a required one keeps Send off; Choose
    /// opens on now, inside the schema's range.
    func testADateNobodyPickedIsNotSent() {
        let utc = TimeZone(identifier: "UTC")!
        let spec = AskSchema.DateSpec(mode: .date, min: "2026-12-01", max: nil)
        let fields = [AskSchema.Field(key: "when", label: "When", optional: false, input: .date(spec))]
        let empty = AskForm.answer(fields: fields, texts: [:], dates: [:], picks: [:], timeZone: utc)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertNil(AskSchema.validated(.form(empty), input: .form(fields)), "Send stays off")
        let start = AskDates.initial(spec, now: Date(timeIntervalSince1970: 1_794_816_047), timeZone: utc)
        let picked = AskForm.answer(fields: fields, texts: [:], dates: ["when": start], picks: [:], timeZone: utc)
        XCTAssertEqual(picked["when"], .date("2026-12-01"), "now moved up to the minimum")
        XCTAssertNotNil(AskSchema.validated(.form(picked), input: .form(fields)))
    }

    func testAskDatesInitialDatetimeWithNonZeroSecondMinProducesValidWireBody() throws {
        let utc = TimeZone(identifier: "UTC")!
        let json = #"{"v":2,"kind":"date","mode":"datetime","min":"2026-12-06T14:30:45Z"}"#
        let schema = try XCTUnwrap(AskSchema.decode(json: Data(json.utf8)))
        guard case .date(let spec) = schema.input else { return XCTFail("expected date schema") }

        let beforeMin = try XCTUnwrap(AskDates.parse("2026-12-06T14:00:00Z", mode: .datetime))
        let pickedBefore = AskDates.initial(spec, now: beforeMin, timeZone: utc)
        let wireBefore = AskDates.wire(pickedBefore, mode: .datetime, timeZone: utc)
        XCTAssertNotNil(schema.body(for: .date(wireBefore)),
                        "initial picker date when now < min must produce a valid wire body (got \(wireBefore))")

        let sameMinuteAfterMin = try XCTUnwrap(AskDates.parse("2026-12-06T14:30:50Z", mode: .datetime))
        let pickedSame = AskDates.initial(spec, now: sameMinuteAfterMin, timeZone: utc)
        let wireSame = AskDates.wire(pickedSame, mode: .datetime, timeZone: utc)
        XCTAssertNotNil(schema.body(for: .date(wireSame)),
                        "initial picker date in min's own minute must produce a valid wire body (got \(wireSame))")
    }

    /// MINOR 4: a range that allows negatives gets a keyboard with a minus key.
    func testNegativeRangesGetAMinusKey() {
        XCTAssertEqual(AskNumbers.keyboard(for: .init(min: 0, max: 10, step: 1, unit: nil)), .decimalPad)
        XCTAssertEqual(AskNumbers.keyboard(for: .init(min: -5, max: 10, step: 1, unit: nil)), .numbersAndPunctuation)
        XCTAssertEqual(AskNumbers.keyboard(for: .init(min: nil, max: 10, step: 1, unit: nil)), .numbersAndPunctuation)
    }

    /// Interop: an encrypted payload sealed again keeps the action keys and types this build
    /// doesn't know (`scripts/e2e-interop`, "swift raw actions survive").
    func testAResealedPayloadKeepsActionsItDoesNotKnow() throws {
        let sent = #"{"message":"schema","actions":[{"action":"view","label":"Answer","url":"https://ntf-ai.app/docs/agents#ask-v2=e30","future":true},{"action":"broadcast","label":"Future","extras":{"x":"y"}}]}"#
        let payload = try JSONDecoder().decode(EncryptedPayload.self, from: Data(sent.utf8))
        let again = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? [String: Any]
        let expected = try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any]
        XCTAssertEqual(again as NSDictionary?, expected as NSDictionary?)
        let typed = try JSONSerialization.jsonObject(with: JSONEncoder().encode(EncryptedPayload(message: "m", actions: [
            .init(action: "view", label: "Open", url: "https://example.com")]))) as? [String: Any]
        XCTAssertEqual((typed?["actions"] as? [[String: Any]])?.first?["label"] as? String, "Open", "control: typed actions still encode")
    }
}

/// Reminders, withdraw and the interruption table (SPEC 7), through the store as the app and the
/// extension use it.
final class AgentReminderTests: XCTestCase {
    private var store: Store!
    private var suites: [String] = []
    private var subscription: Subscription!
    private var clock = Date(timeIntervalSince1970: 1_794_700_000)
    private var shared: UserDefaults!

    private func defaults() -> UserDefaults {
        let name = "v2-tests-\(UUID().uuidString)"
        suites.append(name)
        return UserDefaults(suiteName: name)!
    }

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        shared = defaults()
        store.ackLog = AckLog(defaults: shared)
        store.reminderLog = ReminderLog(defaults: shared)
        store.reminderDefaults = shared
        store.reminderClock = { [unowned self] in self.clock }
        store.notificationRemover = { _ in }
        subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "home")
    }

    override func tearDown() {
        suites.forEach { UserDefaults().removePersistentDomain(forName: $0) }
        store = nil
        super.tearDown()
    }

    private func ask(rem: Int? = nil, exp: Int64? = nil) -> Action {
        var object: [String: Any] = ["v": 2, "kind": "choice", "options": [["k": "y", "l": "Yes"], ["k": "n", "l": "No"]]]
        if let rem { object["rem"] = rem }
        if let exp { object["exp"] = exp }
        let data = try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return Action(id: "ask", action: "view", label: "Answer", url: "https://ntf-ai.app/docs/agents#ask-v2=" +
                      TopicEncryption.base64urlEncode(data), method: nil, headers: nil, body: nil, clear: nil)
    }

    private func question(_ id: String, rem: Int? = nil, offset: TimeInterval = 0, priority: Int16 = 4,
                          tags: [String] = ["agent"]) -> Message {
        Message(id: id, time: Int64(clock.timeIntervalSince1970 + offset), event: "message", topic: "home",
                message: "Lock the door?", priority: priority, tags: tags, actions: [ask(rem: rem)], sequenceID: "door")
    }

    @discardableResult
    private func save(_ message: Message) -> [Message] {
        let presented = store.save(notificationsFromMessages: [message], withSubscription: subscription)
        store.context.processPendingChanges()
        return presented
    }

    private func level(_ message: Message) -> UNNotificationInterruptionLevel {
        let content = UNMutableNotificationContent()
        content.configureInterruption(message: message)
        return content.interruptionLevel
    }

    private var rows: [ntfy.Notification] { (try? store.context.fetch(ntfy.Notification.fetchRequest())) ?? [] }

    func testAReminderOnAWaitingQuestionAlertsAtItsPriority() throws {
        XCTAssertEqual(save(question("q1")).map(\.isUpdate), [false])
        clock += 600
        let reminded = save(question("q2", rem: 1, offset: 600))
        XCTAssertEqual(reminded.map(\.id), ["q2"])
        XCTAssertEqual(reminded.first?.isUpdate, false, "rem 1 > 0 alerts")
        XCTAssertEqual(level(try XCTUnwrap(reminded.first)), .timeSensitive, "priority 4")
        XCTAssertEqual(rows.first?.read, false)
        // The same version arriving again (push then poll) keeps its decision.
        XCTAssertEqual(store.alertCandidates(from: [question("q2", rem: 1, offset: 600)], baseUrl: "https://agents.example")
            .map(\.isUpdate), [false])
    }

    func testAPlainUpdateAndAnUnraisedReminderStaySilent() {
        save(question("q1"))
        clock += 600
        XCTAssertEqual(save(question("q2", offset: 600)).map(\.isUpdate), [true], "a plain update")
        clock += 600
        XCTAssertEqual(save(question("q3", rem: 1, offset: 1200)).map(\.isUpdate), [false])
        clock += 600
        XCTAssertEqual(save(question("q4", rem: 1, offset: 1800)).map(\.isUpdate), [true], "rem not raised")
    }

    func testRemindersArePacedAndCapped() {
        save(question("q1"))
        clock += 60
        XCTAssertEqual(save(question("q2", rem: 1, offset: 60)).map(\.isUpdate), [false])
        clock += 60
        XCTAssertEqual(save(question("q3", rem: 2, offset: 120)).map(\.isUpdate), [true], "under five minutes since the last")
        let now = Date()
        let three = [now.addingTimeInterval(-3600), now.addingTimeInterval(-2400), now.addingTimeInterval(-1200)]
        let next = AskSchema(input: .text(.init(placeholder: nil, max: 200)), reminder: 3)
        XCTAssertFalse(AgentReminder.alerts(next: next, previous: nil, waiting: true, priorAlerts: three, enabled: true, now: now),
                       "a fourth alert never comes")
        XCTAssertTrue(AgentReminder.alerts(next: next, previous: nil, waiting: true, priorAlerts: Array(three.prefix(2)),
                                           enabled: true, now: now), "control: the third does")
    }

    func testNoReminderAlertsOnceAnsweredOrWithTheSettingOff() throws {
        save(question("q1"))
        let key = AckLog.key(baseUrl: "https://agents.example", topic: "home", sequence: "door")
        let entry = AnswerEntry(kind: .reply, label: "", text: "Yes", at: clock, ok: true, messageId: "q1")
        shared.set(try JSONEncoder().encode([key: entry]), forKey: AnswerLog.defaultsKey)
        clock += 600
        XCTAssertEqual(save(question("q2", rem: 1, offset: 600)).map(\.isUpdate), [true], "after an answer")

        shared.removeObject(forKey: AnswerLog.defaultsKey)
        shared.set(false, forKey: AgentReminder.settingKey)
        clock += 600
        XCTAssertEqual(save(question("q3", rem: 2, offset: 1200)).map(\.isUpdate), [true], "Agent reminders off")
    }

    func testAcksAndOwnAnswersNeverAlert() {
        let ack = Message(id: "a", time: 1, event: "message", topic: "home", message: "Got it", priority: 5, tags: ["agent", "ack"])
        XCTAssertEqual(level(ack), .passive)
        let mine = Message(id: "r", time: 1, event: "message", topic: "home", message: "y", priority: 5, tags: ["re-door", "ans"])
        XCTAssertEqual(level(mine), .passive, "my answer, seen on another device")
        let control = Message(id: "c", time: 1, event: "message", topic: "home", message: "y", priority: 5, tags: ["agent"])
        XCTAssertNotEqual(level(control), .passive, "control")
    }

    func testAWithdrawnQuestionStaysInHistoryMarkedWithdrawn() throws {
        save(question("q1"))
        let delete = Message(id: "d1", time: Int64(clock.timeIntervalSince1970 + 60), event: "message_delete", topic: "home",
                             sequenceID: "door")
        save(delete)
        XCTAssertEqual(rows.compactMap(\.id), ["q1"], "kept")
        let key = AckLog.key(baseUrl: "https://agents.example", topic: "home", sequence: "door")
        XCTAssertEqual(store.ackLog.record(forKey: key, version: "q1")?.withdrawn, true)
        XCTAssertEqual(store.waitingNotifications(log: AnswerLog(defaults: shared), now: clock).count, 0)
        let receipt = AgentReceipt(notification: try XCTUnwrap(rows.first), log: AnswerLog(defaults: shared),
                                   acks: store.ackLog, shows: false)
        XCTAssertEqual(receipt.agent, .withdrawn(Date(timeIntervalSince1970: clock.timeIntervalSince1970 + 60)),
                       "marked withdrawn, even with confirmations off")
        XCTAssertTrue(receipt.resolved, "it takes no more answers")

        // Control: an ordinary message deleted by sequence still goes.
        let note = Message(id: "n1", time: Int64(clock.timeIntervalSince1970), event: "message", topic: "home", message: "fyi",
                           sequenceID: "note")
        save(note)
        save(Message(id: "d2", time: Int64(clock.timeIntervalSince1970 + 60), event: "message_delete", topic: "home", sequenceID: "note"))
        XCTAssertEqual(rows.compactMap(\.id), ["q1"])
    }

    /// MINOR 8: an agent that acked the answer and then deleted the question keeps its ack.
    func testADeleteAfterAnAckKeepsTheAck() {
        save(question("q1"))
        let key = AckLog.key(baseUrl: "https://agents.example", topic: "home", sequence: "door")
        store.ackLog.save(AgentAck.Record(id: "a1", time: Int64(clock.timeIntervalSince1970 + 30), note: "Deploying",
                                          version: "q1"), forKey: key)
        save(Message(id: "d1", time: Int64(clock.timeIntervalSince1970 + 60), event: "message_delete", topic: "home",
                     sequenceID: "door"))
        let record = store.ackLog.record(forKey: key, version: "q1")
        XCTAssertEqual(record?.note, "Deploying")
        XCTAssertNil(record?.withdrawn)
    }

    /// MINOR 3: a card or page left open past the deadline sends nothing when tapped.
    @MainActor
    func testAnAnswerPastTheDeadlineIsNotSent() throws {
        let past = Message(id: "q9", time: Int64(clock.timeIntervalSince1970), event: "message", topic: "home",
                           message: "Lock the door?", priority: 4, tags: ["agent"], actions: [ask(exp: 1_700_000_000)],
                           sequenceID: "late")
        save(past)
        let row = try XCTUnwrap(rows.first { $0.id == "q9" })
        XCTAssertNotNil(row.subscription)
        let key = try XCTUnwrap(AnswerKey(notification: row))
        let log = AnswerLog(defaults: defaults())
        AgentReply.sendAnswer("y", summary: "Yes", to: row, store: store, log: log)
        XCTAssertFalse(log.isSending(key), "expired: nothing published")
    }
}

// MARK: - Approval expiry and dismissed receipts (1.33), regressions on API that 1.32 has

/// The vault's T0 approval (2026-11-28): plain `http` Approve, `agent,no-reply,exp-<deadline>`, a
/// halfway reminder on the same sequence tagged `rem-1`. A device that missed the "Expired" follow-up
/// kept a live Approve in Waiting for days. These hold on any device, with no server contact.
final class ApprovalExpiryRegressionTests: XCTestCase {
    private var store: Store!
    private var suite = ""
    private var shared: UserDefaults!
    private var subscription: Subscription!
    private var clock = Date(timeIntervalSince1970: 1_795_100_000)
    private var deadline: Int64 { Int64(clock.timeIntervalSince1970) + 300 }

    override func setUp() {
        super.setUp()
        suite = "expiry-tests-\(UUID().uuidString)"
        shared = UserDefaults(suiteName: suite)!
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        store.ackLog = AckLog(defaults: shared)
        store.reminderLog = ReminderLog(defaults: shared)
        store.reminderDefaults = shared
        store.reminderClock = { [unowned self] in self.clock }
        store.ingestClock = { [unowned self] in self.clock }
        store.notificationRemover = { _ in }
        subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "approvals")
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        store = nil
        super.tearDown()
    }

    private func approve() -> Action {
        Action(id: "approve", action: "http", label: "Approve", url: "https://agents.example/secret-broker-approve",
               method: "POST", headers: nil, body: "nonce", clear: true)
    }

    private func link() -> Action {
        Action(id: "why", action: "view", label: "Why?", url: "https://agents.example/why", method: nil, headers: nil,
               body: nil, clear: nil)
    }

    private func prompt(_ id: String, offset: TimeInterval = 0, extra: [String] = [], actions: [Action]? = nil) -> Message {
        Message(id: id, time: Int64(clock.timeIntervalSince1970 + offset), event: "message", topic: "approvals",
                message: "Read GITHUB_TOKEN?\nTap Approve by 09:05.", priority: 5,
                tags: ["agent", "no-reply", "exp-\(deadline)"] + extra, actions: actions ?? [approve()], sequenceID: "sb-1")
    }

    @discardableResult
    private func save(_ messages: Message...) -> [Message] {
        let presented = store.save(notificationsFromMessages: messages, withSubscription: subscription)
        store.context.processPendingChanges()
        return presented
    }

    private var rows: [ntfy.Notification] { (try? store.context.fetch(ntfy.Notification.fetchRequest())) ?? [] }
    private func waiting(at date: Date) -> [String] {
        store.waitingNotifications(log: AnswerLog(defaults: shared), now: date).compactMap(\.id)
    }

    /// RED on 1.32: the `exp-` tag was ignored, so a missed follow-up left the Approve waiting.
    func testAPlainApprovalLeavesWaitingAtItsTagDeadline() {
        let tags = ["agent", "no-reply", "exp-\(deadline)"]
        let asked = clock
        XCTAssertTrue(WaitingRule.isWaiting(actions: [approve()], time: asked, entry: nil, tags: tags,
                                            now: Date(timeIntervalSince1970: TimeInterval(deadline - 1))))
        XCTAssertFalse(WaitingRule.isWaiting(actions: [approve()], time: asked, entry: nil, tags: tags,
                                             now: Date(timeIntervalSince1970: TimeInterval(deadline))), "at the deadline")
        // Control: no tag, no deadline.
        XCTAssertTrue(WaitingRule.isWaiting(actions: [approve()], time: asked, entry: nil, tags: ["agent"],
                                            now: Date(timeIntervalSince1970: TimeInterval(deadline + 3600))))
        // Agent clock behind or ahead: the deadline is what the tag says, on this device's clock.
        XCTAssertFalse(WaitingRule.isWaiting(actions: [approve()], time: asked, entry: nil,
                                             tags: ["agent", "exp-\(Int64(asked.timeIntervalSince1970) - 10)"], now: asked),
                       "sent already past its deadline")
        // Not a deadline: words that only look like one.
        XCTAssertTrue(WaitingRule.isWaiting(actions: [approve()], time: asked, entry: nil, tags: ["agent", "exp-soon", "export"],
                                            now: asked.addingTimeInterval(3600)))
    }

    /// RED on 1.32: the stored question kept its Approve after the deadline on every surface.
    func testPastTheDeadlineTheQuestionOffersNoAnswerButKeepsItsLinks() throws {
        save(prompt("p1", actions: [approve(), link()]))
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(waiting(at: clock), ["p1"])
        XCTAssertEqual(waiting(at: Date(timeIntervalSince1970: TimeInterval(deadline))), [], "out of Waiting on the second")
        // The real clock is long past 2026-11-21's deadline: the answers go, the link stays.
        let old = prompt("p2", actions: [approve(), link()])
        var expired = old
        expired.id = "p3"; expired.sequenceID = "sb-old"; expired.tags = ["agent", "no-reply", "exp-1795000000"]
        save(expired)
        let dead = try XCTUnwrap(rows.first { $0.id == "p3" })
        XCTAssertEqual(dead.answerableActions().map(\.id), ["why"], "no live Approve, link kept")
        XCTAssertFalse(AgentReply.offersField(tags: parseAllTags(dead.tags), actions: dead.actionsList()))
        _ = row
    }

    func testTypedAnswerDisappearsAtTheDeadlineAndKeepsTheLink() throws {
        let data = Data(#"{"v":2,"kind":"text","exp":1795100300}"#.utf8)
        let ask = Action(id: "ask", action: "view", label: "Answer",
                         url: "https://ntf-ai.app/docs/agents#ask-v2=" + TopicEncryption.base64urlEncode(data),
                         method: nil, headers: nil, body: nil, clear: nil)
        save(prompt("typed", actions: [ask, link()]))
        let row = try XCTUnwrap(rows.first)
        let expiry = Date(timeIntervalSince1970: TimeInterval(deadline))
        let start = expiry.addingTimeInterval(-1)
        let schedule = AskDeadline.Schedule(expiry: row.questionDeadline?.expires)
        XCTAssertEqual(schedule.entries(from: start, mode: .normal), [start, expiry])
        XCTAssertNotNil(AskDeadline.openSchema(row, now: start))
        XCTAssertNil(AskDeadline.openSchema(row, now: expiry))
        XCTAssertEqual(row.shownActions().map(\.id), ["why"])
    }

    /// A half-filled answer goes with its question: a reminder of the same one keeps it, another one on the same message
    /// starts empty.
    func testAnAnswerBelongsToItsQuestion() throws {
        let store = Store(inMemory: true)
        func identity(_ message: String, _ schema: String) throws -> AskIdentity {
            let row = ntfy.Notification(context: store.context)
            row.title = "Deploy"; row.message = message
            return row.askIdentity(try XCTUnwrap(AskSchema.decode(json: Data(schema.utf8))))
        }
        let first = try identity("How many?", #"{"v":2,"kind":"number","min":1,"max":9}"#)
        XCTAssertEqual(try identity("How many?", #"{"v":2,"kind":"number","min":1,"max":9,"rem":2,"exp":1900000000}"#), first)
        XCTAssertNotEqual(try identity("How many, really?", #"{"v":2,"kind":"number","min":1,"max":9}"#), first)
        XCTAssertNotEqual(try identity("How many?", #"{"v":2,"kind":"number","min":1,"max":3}"#), first)
    }

    /// RED on 1.32: a reminder was only read from an ask-v2 schema, so the vault's halfway
    /// re-alert on the same sequence came in silent.
    func testATaggedReminderOnAPlainApprovalAlertsOnceWhileItWaits() {
        XCTAssertEqual(save(prompt("p1")).map(\.isUpdate), [false])
        clock += 150
        XCTAssertEqual(save(prompt("p2", offset: 150, extra: ["rem-1"])).map(\.isUpdate), [false], "the halfway reminder alerts")
        clock += 30
        XCTAssertEqual(save(prompt("p3", offset: 180, extra: ["rem-1"])).map(\.isUpdate), [true], "rem not raised: silent")
        // The settle (no actions, priority min) stays silent, as before.
        var settle = prompt("p4", offset: 300, actions: [])
        settle.message = "Sent 09:00, not approved by 09:05. Nothing was released."
        settle.priority = 1
        clock += 120
        XCTAssertEqual(save(settle).map(\.isUpdate), [true])
    }

    func testAReminderPastTheDeadlineStaysSilent() {
        save(prompt("p1"))
        clock = Date(timeIntervalSince1970: TimeInterval(deadline + 10))
        XCTAssertEqual(save(prompt("p2", offset: 310, extra: ["rem-1"])).map(\.isUpdate), [true])
    }

    func testDeadlineReminderAndDismissedTagsAreHidden() {
        XCTAssertTrue(ProtocolTag.isHidden("exp-1795100300"))
        XCTAssertTrue(ProtocolTag.isHidden("rem-1"))
        XCTAssertTrue(ProtocolTag.isHidden("dis"))
        XCTAssertFalse(ProtocolTag.isHidden("exp-soon"))
        XCTAssertFalse(ProtocolTag.isHidden("rem-"))
        XCTAssertFalse(ProtocolTag.isHidden("export"))
        XCTAssertFalse(ProtocolTag.isHidden("backup"), "control")
    }

    /// RED on 1.32: a dismissed receipt from the person's other device was stored as a reply and
    /// the question kept waiting here.
    func testADismissalFromAnotherDeviceEndsWaitingWithNoRowAndNoAlert() throws {
        save(prompt("p1"))
        let receipt = Message(id: "d1", time: Int64(clock.timeIntervalSince1970 + 20), event: "message", topic: "approvals",
                              message: "Dismissed in notif", priority: 1, tags: ["agent", "dis", "re-sb-1"])
        XCTAssertEqual(save(receipt).map(\.id), [], "never alerts")
        XCTAssertEqual(rows.compactMap(\.id), ["p1"], "no row of its own")
        XCTAssertEqual(waiting(at: clock.addingTimeInterval(30)), [], "out of Waiting here too")
        XCTAssertEqual(rows.first?.read, true, "and read")
    }

    /// One for another question, or older than this version of it, changes nothing here.
    func testADismissalOfAnotherQuestionOrAnOlderVersionDoesNotEndIt() {
        save(prompt("p1", offset: 60))
        let other = Message(id: "d1", time: Int64(clock.timeIntervalSince1970 + 70), event: "message", topic: "approvals",
                            message: "Dismissed in notif", priority: 1, tags: ["agent", "dis", "re-sb-9"])
        let older = Message(id: "d2", time: Int64(clock.timeIntervalSince1970 + 30), event: "message", topic: "approvals",
                            message: "Dismissed in notif", priority: 1, tags: ["agent", "dis", "re-sb-1"])
        XCTAssertEqual(save(other, older).map(\.id), [], "quiet")
        XCTAssertEqual(waiting(at: clock.addingTimeInterval(90)), ["p1"])
        XCTAssertTrue(rows.filter { $0.id != "p1" }.allSatisfy(\.read), "kept as quiet, read rows")
    }

    /// The receipt agents see: on the question's topic, `agent,dis,re-<seq>`, priority 1. Encrypted,
    /// its protocol tags also go outside so an older ntf never takes it for a written answer.
    func testTheDismissedReceiptOnTheWire() throws {
        let plain = try XCTUnwrap(ApiService.shared.publishRequest(subscription: subscription, user: nil, message: "Dismissed in notif",
                                                                    title: "", priority: 1, tags: ["agent", "dis", "re-sb-1"]))
        XCTAssertEqual(plain.url?.absoluteString, "https://agents.example/approvals")
        XCTAssertEqual(plain.value(forHTTPHeaderField: "Tags"), "agent,dis,re-sb-1")
        XCTAssertEqual(plain.value(forHTTPHeaderField: "Priority"), "1")
        let secret = Data(repeating: 7, count: 32)
        let sealed = try XCTUnwrap(ApiService.shared.publishRequest(subscription: subscription, user: nil, message: "Dismissed in notif",
                                                                     title: "", priority: 1, tags: ["agent", "dis", "re-sb-1"],
                                                                     encryptionKey: secret))
        XCTAssertEqual(sealed.value(forHTTPHeaderField: "Tags"), "agent,dis,re-sb-1", "outside too")
        // Control: an ordinary answer still keeps `agent`-less outer tags.
        let answer = try XCTUnwrap(ApiService.shared.publishRequest(subscription: subscription, user: nil, message: "y", title: "",
                                                                     priority: 3, tags: ["re-sb-1", "ans", "agent"], encryptionKey: secret))
        XCTAssertEqual(answer.value(forHTTPHeaderField: "Tags"), "re-sb-1,ans")
    }
}

// MARK: - Approval expiry and dismissed receipts (1.33), new API

final class ApprovalExpiryTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!
    private var clock = Date(timeIntervalSince1970: 1_795_100_000)
    private var jobs: [(Date, () -> Void)] = []
    private var sent: [DismissReceiptOutbox.Pending] = []
    private var outcomes: [DismissReceiptOutbox.Outcome] = []
    private var deferred: [(DismissReceiptOutbox.Outcome) -> Void] = []
    private var holdSends = false
    private lazy var outbox: DismissReceiptOutbox = {
        let outbox = DismissReceiptOutbox(defaults: defaults)
        outbox.now = { [unowned self] in self.clock }
        outbox.schedule = { [unowned self] delay, work in self.jobs.append((self.clock.addingTimeInterval(delay), work)) }
        outbox.send = { [unowned self] item, done in
            self.sent.append(item)
            if self.holdSends { self.deferred.append(done); return }
            done(self.outcomes.isEmpty ? .sent : self.outcomes.removeFirst())
        }
        return outbox
    }()

    override func setUp() {
        super.setUp()
        suite = "outbox-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func advance(_ seconds: TimeInterval) {
        let end = clock.addingTimeInterval(seconds)
        while let index = jobs.indices.filter({ jobs[$0].0 <= end }).min(by: { jobs[$0].0 < jobs[$1].0 }) {
            let job = jobs.remove(at: index); clock = job.0; job.1()
        }
        clock = end
    }

    private func key(_ sequence: String) -> AnswerKey {
        AnswerKey(baseUrl: "https://agents.example", topic: "approvals", sequence: sequence, version: "v-" + sequence)
    }

    func testTheSchemaDeadlineWinsAndTagsFillIn() {
        let tags = ["agent", "exp-1795100300", "rem-2"]
        XCTAssertEqual(AgentDeadline(tags: tags, actions: []),
                       AgentDeadline(expires: Date(timeIntervalSince1970: 1_795_100_300), reminder: 2))
        let schema = AskSchema(input: .text(.init(placeholder: nil, max: 200)), expires: 1_795_200_000)
        XCTAssertEqual(AgentDeadline(schema: schema).expires, Date(timeIntervalSince1970: 1_795_200_000))
        XCTAssertFalse(AgentDeadline(tags: tags, actions: []).isExpired(now: Date(timeIntervalSince1970: 1_795_100_299)))
        XCTAssertTrue(AgentDeadline(tags: tags, actions: []).isExpired(now: Date(timeIntervalSince1970: 1_795_100_300)))
        XCTAssertNil(AgentDeadline(tags: ["agent", "exp-12345678901234"], actions: []).expires, "too long to be seconds")
    }

    func testTheReceiptNamesItsQuestion() {
        XCTAssertEqual(DismissReceipt.tags(sequence: "sb-1"), ["agent", "dis", "re-sb-1"])
        XCTAssertEqual(DismissReceipt.dismissedSequence(tags: ["agent", "dis", "re-sb-1"]), "sb-1")
        XCTAssertNil(DismissReceipt.dismissedSequence(tags: ["agent", "re-sb-1"]), "a reply, not a dismissal")
        XCTAssertNil(DismissReceipt.dismissedSequence(tags: ["dis"]), "names no question")
        XCTAssertTrue(AgentAck.isAnswerReceipt(["tags": "agent,dis,re-sb-1"]), "its banner is a passive receipt removed")
    }

    func testOneDismissalSendsOneReceiptNow() {
        outbox.enqueue([key("a")])
        XCTAssertEqual(sent.map(\.sequence), ["a"])
        XCTAssertEqual(sent.first?.tags, ["agent", "dis", "re-a"])
        XCTAssertTrue(outbox.pending.isEmpty)
    }

    func testClearAllSendsOnePerQuestionOnlyAfterUndoHasGone() {
        let batch = clock
        outbox.enqueue([key("a"), key("b"), key("c")], notBefore: clock.addingTimeInterval(6), batch: batch)
        advance(5.9)
        XCTAssertEqual(sent.count, 0, "nothing inside the Undo window")
        XCTAssertEqual(outbox.pending.count, 3, "kept, so a quit inside the window still sends them")
        advance(0.3)
        XCTAssertEqual(sent.map(\.sequence), ["a", "b", "c"], "one each, in order")
        XCTAssertTrue(outbox.pending.isEmpty)
    }

    func testUndoSendsNothing() {
        let batch = clock
        outbox.enqueue([key("a"), key("b")], notBefore: clock.addingTimeInterval(6), batch: batch)
        outbox.enqueue([key("solo")])
        outbox.cancel(batch: batch)
        advance(10)
        XCTAssertEqual(sent.map(\.sequence), ["solo"], "only the single dismissal outside the batch")
    }

    func testAFailedReceiptIsKeptRetriedAndStopsTheRound() {
        outcomes = [.failed]
        outbox.enqueue([key("a"), key("b")])
        XCTAssertEqual(sent.map(\.sequence), ["a"], "stops at the first failure")
        XCTAssertEqual(outbox.pending.map(\.sequence), ["a", "b"])
        XCTAssertEqual(outbox.pending.first?.attempts, 1)
        advance(59)
        XCTAssertEqual(sent.count, 1)
        advance(2)
        XCTAssertEqual(sent.map(\.sequence), ["a", "a", "b"], "a minute later both go")
        XCTAssertTrue(outbox.pending.isEmpty)
    }

    func testUnsubscribedAndStaleReceiptsAreDropped() {
        outcomes = [.gone]
        outbox.enqueue([key("gone")])
        XCTAssertTrue(outbox.pending.isEmpty, "no topic left to tell")
        holdSends = true
        outbox.enqueue([key("old")])
        XCTAssertEqual(outbox.pending.count, 1)
        deferred.removeAll() // The app ended mid-send.
        let relaunched = DismissReceiptOutbox(defaults: defaults)
        relaunched.now = { [unowned self] in self.clock.addingTimeInterval(DismissReceiptOutbox.keepFor + 1) }
        var resent = 0
        relaunched.send = { _, done in resent += 1; done(.sent) }
        relaunched.flush()
        XCTAssertEqual(resent, 0, "past seven days it no longer matters")
        XCTAssertTrue(relaunched.pending.isEmpty)
    }

    func testAReceiptCutShortIsSentOnTheNextLaunch() {
        holdSends = true
        outbox.enqueue([key("a")])
        deferred.removeAll()
        let relaunched = DismissReceiptOutbox(defaults: defaults)
        relaunched.now = { [unowned self] in self.clock }
        var resent: [String] = []
        relaunched.send = { item, done in resent.append(item.sequence); done(.sent) }
        relaunched.flush()
        XCTAssertEqual(resent, ["a"])
        XCTAssertTrue(relaunched.pending.isEmpty)
    }

    func testAnExpiredDeliveredBannerIsFound() {
        let info: [AnyHashable: Any] = ["id": "p1", "time": "1795100000", "event": "message", "topic": "approvals",
                                        "message": "Read?", "tags": "agent,no-reply,exp-1795100300",
                                        "actions": #"[{"id":"approve","action":"http","label":"Approve","url":"https://agents.example/a","method":"POST","body":"n"}]"#]
        XCTAssertFalse(AgentDeadline.isExpiredQuestion(info, now: Date(timeIntervalSince1970: 1_795_100_299)))
        XCTAssertTrue(AgentDeadline.isExpiredQuestion(info, now: Date(timeIntervalSince1970: 1_795_100_300)))
        var plain = info
        plain["tags"] = "exp-1795100300"
        XCTAssertFalse(AgentDeadline.isExpiredQuestion(plain, now: Date(timeIntervalSince1970: 1_795_200_000)),
                       "not an agent's question: left alone")
    }
}

final class AckLogPersistenceTests: XCTestCase {
    func testAckLogWritesAreTransactionalOnCoreDataSaveFailure() throws {
        let suite = "ack-tx-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        store.ackLog = AckLog(defaults: defaults)
        store.notificationRemover = { _ in }
        let sub = store.saveSubscription(baseUrl: "https://agents.example", topic: "ops")
        let approve = Action(id: "a1", action: "http", label: "Approve", url: "https://agents.example/answers",
                             method: "POST", headers: nil, body: "reply:q1:approve", clear: true)
        _ = store.save(notificationsFromMessages: [
            Message(id: "q1v1", time: 1_800_000_000, event: "message", topic: "ops", message: "Deploy?",
                    tags: ["agent"], actions: [approve], sequenceID: "q1")
        ], withSubscription: sub)

        // Inject an unsaved invalid Notification row so the poll save throws.
        store.pollContextFaultForTesting = { context in
            let invalid = ntfy.Notification(context: context)
            invalid.id = "invalid-row"
            invalid.priority = 99
        }

        let poll = try XCTUnwrap(store.pollRequest(for: sub))
        let ack = Message(id: "ack-1", time: 1_800_000_005, event: "message", topic: "ops",
                          message: "✓ Got: Approve", tags: ["agent", "ack"], sequenceID: "q1")
        XCTAssertNil(store.save(notificationsFromMessages: [ack], polledWith: poll),
                     "save must return nil when context.save() throws")

        let key = AckLog.key(baseUrl: "https://agents.example", topic: "ops", sequence: "q1")
        XCTAssertNil(store.ackLog.record(forKey: key, version: "q1v1"),
                     "AckLog must not record an ack when Core Data save rolled back")
    }

    func testAckLogConcurrentCrossInstanceWritesDoNotClobber() throws {
        let suite = "ack-rmw-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let writerA = AckLog(defaults: defaults)
        let writerB = AckLog(defaults: defaults)
        let group = DispatchGroup()
        let count = 30
        for i in 0..<count {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                writerA.save(AgentAck.Record(id: "a-\(i)", time: Int64(1_800_000_000 + i), version: "v1"),
                             forKey: "https://agents.example|ops|seq-a-\(i)")
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                writerB.save(AgentAck.Record(id: "b-\(i)", time: Int64(1_800_000_000 + i), version: "v1"),
                             forKey: "https://agents.example|ops|seq-b-\(i)")
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)

        let reader = AckLog(defaults: defaults)
        var missing = 0
        for i in 0..<count {
            if reader.record(forKey: "https://agents.example|ops|seq-a-\(i)", version: "v1") == nil { missing += 1 }
            if reader.record(forKey: "https://agents.example|ops|seq-b-\(i)", version: "v1") == nil { missing += 1 }
        }
        XCTAssertEqual(missing, 0, "concurrent cross-instance AckLog writes must not clobber each other")
    }

    func testAckLogFileBackedCachesReadsAndInvalidatesOnCrossInstanceWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ack-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "ack-legacy-\(UUID().uuidString)"
        let legacy = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        // Seed legacy UserDefaults entry to verify one-time migration clears legacy keys.
        let legacyRec = ["https://agents.example|ops|legacy": AgentAck.Record(id: "leg-1", time: 1_700_000_000, version: "v0")]
        legacy.set(try JSONEncoder().encode(legacyRec), forKey: AckLog.defaultsKey)

        let writer = AckLog(directory: dir, legacyDefaults: legacy)
        for i in 0..<200 {
            writer.save(AgentAck.Record(id: "seed-\(i)", time: Int64(1_800_000_000 + i), version: "v1"),
                        forKey: "https://agents.example|ops|seed-\(i)")
        }
        XCTAssertNil(legacy.data(forKey: AckLog.defaultsKey), "legacy UserDefaults key must be cleared once migrated")

        let reader = AckLog(directory: dir)
        XCTAssertNotNil(reader.record(forKey: "https://agents.example|ops|legacy", version: "v0"))
        let decodesAfterFirstRead = reader.cacheDecodeCountForTesting
        XCTAssertEqual(decodesAfterFirstRead, 1, "first lookup decodes from disk once")

        // 150 repeated lookups (simulating 50 Waiting rows x 3 lookups/row) must hit the stat-keyed cache.
        for i in 0..<50 {
            _ = reader.record(forKey: "https://agents.example|ops|seed-\(i)", version: "v1")
            _ = reader.answer(forKey: "https://agents.example|ops|seed-\(i)", version: "v1")
            _ = reader.dismissal(forKey: "https://agents.example|ops|seed-\(i)", version: "v1")
        }
        XCTAssertEqual(reader.cacheDecodeCountForTesting, 1,
                       "repeated lookups on an unchanged file must not re-read or JSON-decode from disk (S4)")

        // Another instance (simulating the NSE) writes a new ack: reader must detect the new inode/stamp immediately.
        writer.save(AgentAck.Record(id: "fresh-nse", time: 1_900_000_000, version: "v2"),
                    forKey: "https://agents.example|ops|fresh")
        XCTAssertEqual(reader.record(forKey: "https://agents.example|ops|fresh", version: "v2")?.id, "fresh-nse",
                       "cross-instance atomic write must invalidate cached state immediately")
        XCTAssertEqual(reader.cacheDecodeCountForTesting, 2)
    }
}

final class ReminderLogPersistenceTests: XCTestCase {
    func testReminderLogResetsWhenNewQuestionReusesSequenceID() throws {
        let suite = "rem-reuse-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        store.ackLog = AckLog(defaults: defaults)
        store.reminderLog = ReminderLog(defaults: defaults)
        store.reminderDefaults = defaults
        store.reminderClock = { now }
        store.ingestClock = { now }
        store.notificationRemover = { _ in }

        let sub = store.saveSubscription(baseUrl: "https://agents.example", topic: "ops")
        let approve = Action(id: "a1", action: "http", label: "Approve", url: "https://agents.example/answers",
                             method: "POST", headers: nil, body: "reply:deploy:approve", clear: true)
        let key = AckLog.key(baseUrl: "https://agents.example", topic: "ops", sequence: "deploy")

        // Question v1 exhausts all 3 reminder alerts (AgentReminder.maxAlerts == 3, spaced past minInterval).
        _ = store.save(notificationsFromMessages: [
            Message(id: "v1", time: 1_800_000_000, event: "message", topic: "ops", message: "Deploy v1?",
                    tags: ["agent"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)
        now = Date(timeIntervalSince1970: 1_800_000_600)
        _ = store.save(notificationsFromMessages: [
            Message(id: "v1-r1", time: 1_800_000_600, event: "message", topic: "ops", message: "Deploy v1?",
                    tags: ["agent", "rem-1"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)
        now = Date(timeIntervalSince1970: 1_800_001_200)
        _ = store.save(notificationsFromMessages: [
            Message(id: "v1-r2", time: 1_800_001_200, event: "message", topic: "ops", message: "Deploy v1?",
                    tags: ["agent", "rem-2"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)
        now = Date(timeIntervalSince1970: 1_800_001_800)
        _ = store.save(notificationsFromMessages: [
            Message(id: "v1-r3", time: 1_800_001_800, event: "message", topic: "ops", message: "Deploy v1?",
                    tags: ["agent", "rem-3"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)
        XCTAssertEqual(store.reminderLog.record(forKey: key)?.alerts.count, AgentReminder.maxAlerts)

        // New non-reminder question v2 reuses sequence_id "deploy": reminder budget must reset.
        now = Date(timeIntervalSince1970: 1_800_002_400)
        _ = store.save(notificationsFromMessages: [
            Message(id: "v2", time: 1_800_002_400, event: "message", topic: "ops", message: "Deploy v2?",
                    tags: ["agent"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)

        now = Date(timeIntervalSince1970: 1_800_003_000)
        let presented = store.save(notificationsFromMessages: [
            Message(id: "v2-r1", time: 1_800_003_000, event: "message", topic: "ops", message: "Deploy v2?",
                    tags: ["agent", "rem-1"], actions: [approve], sequenceID: "deploy")
        ], withSubscription: sub)
        XCTAssertTrue(store.reminderLog.isAlerting(id: "v2-r1", key: key),
                      "reminder on new question reusing sequence_id must alert")
        XCTAssertEqual(presented.first?.isUpdate, false,
                       "reset reminder must present as an alerting notification, not a silent update")
    }

    func testReminderLogWritesAreTransactionalOnCoreDataSaveFailure() throws {
        let suite = "rem-tx-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        store.ackLog = AckLog(defaults: defaults)
        store.reminderLog = ReminderLog(defaults: defaults)
        store.reminderDefaults = defaults
        store.reminderClock = { now }
        store.ingestClock = { now }
        store.notificationRemover = { _ in }

        let sub = store.saveSubscription(baseUrl: "https://agents.example", topic: "ops")
        let approve = Action(id: "a1", action: "http", label: "Approve", url: "https://agents.example/answers",
                             method: "POST", headers: nil, body: "reply:q1:approve", clear: true)
        _ = store.save(notificationsFromMessages: [
            Message(id: "q1", time: 1_800_000_000, event: "message", topic: "ops", message: "Deploy?",
                    tags: ["agent"], actions: [approve], sequenceID: "q1")
        ], withSubscription: sub)

        store.pollContextFaultForTesting = { context in
            let invalid = ntfy.Notification(context: context)
            invalid.id = "invalid-rem-row"
            invalid.priority = 99
        }

        now = Date(timeIntervalSince1970: 1_800_000_600)
        let poll = try XCTUnwrap(store.pollRequest(for: sub))
        let rem = Message(id: "q1-rem1", time: 1_800_000_600, event: "message", topic: "ops", message: "Deploy?",
                          tags: ["agent", "rem-1"], actions: [approve], sequenceID: "q1")
        XCTAssertNil(store.save(notificationsFromMessages: [rem], polledWith: poll))

        let key = AckLog.key(baseUrl: "https://agents.example", topic: "ops", sequence: "q1")
        XCTAssertFalse(store.reminderLog.isAlerting(id: "q1-rem1", key: key),
                       "ReminderLog must not record an alert when Core Data save rolled back")
    }

    func testReminderLogConcurrentCrossInstanceWritesDoNotClobber() throws {
        let suite = "rem-rmw-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let writerA = ReminderLog(defaults: defaults)
        let writerB = ReminderLog(defaults: defaults)
        let group = DispatchGroup()
        let count = 30
        for i in 0..<count {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                writerA.recordAlert(id: "a-\(i)", key: "https://agents.example|ops|seq-a-\(i)",
                                    at: Date(timeIntervalSince1970: TimeInterval(1_800_000_000 + i)))
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                writerB.recordAlert(id: "b-\(i)", key: "https://agents.example|ops|seq-b-\(i)",
                                    at: Date(timeIntervalSince1970: TimeInterval(1_800_000_000 + i)))
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)

        let reader = ReminderLog(defaults: defaults)
        var missing = 0
        for i in 0..<count {
            if !reader.isAlerting(id: "a-\(i)", key: "https://agents.example|ops|seq-a-\(i)") { missing += 1 }
            if !reader.isAlerting(id: "b-\(i)", key: "https://agents.example|ops|seq-b-\(i)") { missing += 1 }
        }
        XCTAssertEqual(missing, 0, "concurrent cross-instance ReminderLog writes must not clobber each other")
    }

    func testReminderLogFileBackedCachesReadsAndInvalidatesOnCrossInstanceWrite() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rem-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "rem-legacy-\(UUID().uuidString)"
        let legacy = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let legacyRec = ["https://agents.example|ops|leg": ReminderLog.Record(alerts: [Date(timeIntervalSince1970: 1_700_000_000)], ids: ["leg-1"])]
        legacy.set(try JSONEncoder().encode(legacyRec), forKey: ReminderLog.defaultsKey)

        let writer = ReminderLog(directory: dir, legacyDefaults: legacy)
        for i in 0..<100 {
            writer.recordAlert(id: "s-\(i)", key: "https://agents.example|ops|s-\(i)", at: Date(timeIntervalSince1970: TimeInterval(1_800_000_000 + i)))
        }
        XCTAssertNil(legacy.data(forKey: ReminderLog.defaultsKey), "legacy UserDefaults key must be cleared once migrated")

        let reader = ReminderLog(directory: dir)
        XCTAssertTrue(reader.isAlerting(id: "leg-1", key: "https://agents.example|ops|leg"))
        XCTAssertEqual(reader.cacheDecodeCountForTesting, 1)

        for i in 0..<50 {
            _ = reader.isAlerting(id: "s-\(i)", key: "https://agents.example|ops|s-\(i)")
        }
        XCTAssertEqual(reader.cacheDecodeCountForTesting, 1, "repeated ReminderLog lookups must hit stat-keyed cache (S4)")

        writer.recordAlert(id: "fresh-r", key: "https://agents.example|ops|fresh", at: Date(timeIntervalSince1970: 1_900_000_000))
        XCTAssertTrue(reader.isAlerting(id: "fresh-r", key: "https://agents.example|ops|fresh"))
        XCTAssertEqual(reader.cacheDecodeCountForTesting, 2)
    }
}

final class NotificationResponseRelayPersistenceTests: XCTestCase {
    func testNotificationResponseRelayConcurrentCrossInstanceEnqueueDoesNotClobber() throws {
        let suite = "relay-rmw-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let relayA = NotificationResponseRelay(defaults: defaults)
        let relayB = NotificationResponseRelay(defaults: defaults)
        let now = Date()
        let group = DispatchGroup()
        for i in 0..<10 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                relayA.enqueue(RelayedNotificationResponse(notificationId: "a-\(i)", actionIdentifier: "approve",
                                                           userInfo: ["id": "a-\(i)"], receivedAt: now))
                group.leave()
            }
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                relayB.enqueue(RelayedNotificationResponse(notificationId: "b-\(i)", actionIdentifier: "approve",
                                                           userInfo: ["id": "b-\(i)"], receivedAt: now))
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 15), .success)

        let drained = NotificationResponseRelay(defaults: defaults).drain(now: now)
        XCTAssertEqual(drained.count, 20, "concurrent cross-instance relay enqueues must not clobber each other")
    }

    func testMacRelayEnqueuedByExtensionSharedIsDrainedByAppDelegateFactory() throws {
        // 1. Live AppDelegate factory <-> NotificationResponseRelay.shared (exact Mac NSE -> App path, B1).
        _ = NotificationResponseRelay.shared.drain()
        defer { _ = NotificationResponseRelay.shared.drain() }

        let now = Date()
        let tap = RelayedNotificationResponse(notificationId: "mac-banner-1", actionIdentifier: "approve",
                                              userInfo: ["id": "m-mac-1", "topic": "ops"], receivedAt: now,
                                              userText: "Ship it")
        NotificationResponseRelay.shared.enqueue(tap)
        let drainedLive = AppDelegate.makeResponseRelay().drain(now: now)
        XCTAssertEqual(drainedLive, [tap], "AppDelegate's relay must drain taps enqueued by NotificationResponseRelay.shared")

        // 2. Isolated directory-backed extension <-> AppDelegate pair (separate instances on same file).
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-b1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let extensionRelay = NotificationResponseRelay(directory: dir)
        let appRelay = AppDelegate.makeResponseRelay(directory: dir)
        extensionRelay.enqueue(tap)
        XCTAssertEqual(appRelay.drain(now: now), [tap], "AppDelegate relay must read the shared file written by the extension")
        XCTAssertTrue(appRelay.drain(now: now).isEmpty)
    }

    func testLegacyMigrationClearsUserDefaultsAndDoesNotReplayAfterDrain() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-s3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let suite = "relay-legacy-\(UUID().uuidString)"
        let legacy = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        let now = Date()
        let item1 = RelayedNotificationResponse(notificationId: "leg-1", actionIdentifier: "approve",
                                                userInfo: ["id": "m1"], receivedAt: now)
        let item2 = RelayedNotificationResponse(notificationId: "leg-2", actionIdentifier: "deny",
                                                userInfo: ["id": "m2"], receivedAt: now)
        legacy.set(try JSONEncoder().encode([item1, item2]), forKey: NotificationResponseRelay.defaultsKey)

        let relay = NotificationResponseRelay(directory: dir, legacyDefaults: legacy)
        let first = relay.drain(now: now)
        XCTAssertEqual(first, [item1, item2], "first drain must migrate and return both legacy items")
        XCTAssertNil(legacy.data(forKey: NotificationResponseRelay.defaultsKey),
                     "legacy UserDefaults key must be cleared inside the migration lock (S3)")

        let second = relay.drain(now: now)
        XCTAssertTrue(second.isEmpty, "second drain must NOT replay legacy items (S3)")

        // Enqueue a fresh item and drain: only the new item must appear, never the old legacy items.
        let fresh = RelayedNotificationResponse(notificationId: "new-3", actionIdentifier: "approve",
                                                userInfo: ["id": "m3"], receivedAt: now)
        relay.enqueue(fresh)
        XCTAssertEqual(relay.drain(now: now), [fresh])
        XCTAssertTrue(NotificationResponseRelay(directory: dir, legacyDefaults: legacy).drain(now: now).isEmpty)
    }
}

/// REVIEW-ROUND2 S-A and S-C: the ack and reminder logs a poll's save writes after its Core Data
/// commit. One locked write per batch, and a write that fails can't leave a question waiting.
final class DeferredLogWriteTests: XCTestCase {
    private let base = "https://agents.example"
    private let approve = Action(id: "a1", action: "http", label: "Approve", url: "https://agents.example/answers",
                                 method: "POST", headers: nil, body: "reply:deploy:approve", clear: true)
    private var dir: URL!
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("deferred-logs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        suite = "deferred-logs-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func makeStore(now: @escaping () -> Date) -> Store {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        store.ackLog = AckLog(directory: dir, legacyDefaults: defaults)
        store.reminderLog = ReminderLog(directory: dir, legacyDefaults: defaults)
        store.reminderDefaults = defaults
        store.reminderClock = now
        store.ingestClock = now
        store.notificationRemover = { _ in }
        return store
    }

    private func question(_ id: String, _ sequence: String, time: Int64, tags: [String] = ["agent"]) -> Message {
        Message(id: id, time: time, event: "message", topic: "ops", message: "Deploy \(sequence)?",
                tags: tags, actions: [approve], sequenceID: sequence)
    }

    private func ack(_ id: String, _ sequence: String, time: Int64) -> Message {
        Message(id: id, time: time, event: "message", topic: "ops", message: "\u{2713} Got: Approve",
                tags: ["ack"], sequenceID: sequence)
    }

    /// The agent sends its reminder in the seconds before it reads the answer. The question used to
    /// take the reminder's id, lose its answer and come back to Waiting on you with live buttons.
    func testAReminderThatCrossedTheAnswerLeavesTheQuestionAnswered() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { now }
        let answers = AnswerLog(defaults: defaults)
        let sub = store.saveSubscription(baseUrl: base, topic: "ops")
        let sequences = ["tapped", "cleared", "acked", "lost", "open"]
        _ = store.save(notificationsFromMessages: sequences.map { question($0, $0, time: 1_800_000_000) }, withSubscription: sub)
        now = Date(timeIntervalSince1970: 1_800_000_290)
        func key(_ sequence: String) -> AnswerKey { AnswerKey(baseUrl: base, topic: "ops", sequence: sequence, version: sequence) }
        answers.record(key("tapped"), AnswerEntry(kind: .tap, label: "Approve", at: now, ok: true))
        answers.record(key("lost"), AnswerEntry(kind: .tap, label: "Approve", at: now.addingTimeInterval(-200), ok: true))
        answers.dismiss(key("cleared"), now: now.addingTimeInterval(-200))
        _ = store.save(notificationsFromMessages: [ack("a", "acked", time: 1_800_000_100)], withSubscription: sub)
        XCTAssertEqual(store.waitingNotifications(log: answers, now: now).map(\.id), ["open"])

        now = Date(timeIntervalSince1970: 1_800_000_301)
        let shown = store.save(notificationsFromMessages: sequences.map {
            question($0 + "-r1", $0, time: 1_800_000_300, tags: ["agent", "rem-1"])
        }, withSubscription: sub)
        XCTAssertEqual(Set(store.waitingNotifications(log: answers, now: now).compactMap(\.id)), ["open-r1", "lost-r1"],
                       "a reminder minutes after an answer says the agent never got it, so that question waits again")
        XCTAssertEqual(Set(shown.map(\.id)), ["open-r1", "lost-r1"])
        XCTAssertEqual(answers.entry(for: key("tapped"))?.label, "Approve")

        // The question itself, asked anew on the same sequence, waits as before.
        _ = store.save(notificationsFromMessages: [question("again", "tapped", time: 1_800_000_310)], withSubscription: sub)
        XCTAssertTrue(store.waitingNotifications(log: answers, now: now).contains { $0.id == "again" })
    }

    /// S-A: a batch carrying three acks and two reminders reads and writes each shared file once.
    func testAPollBatchWritesEachSharedLogOnce() throws {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { now }
        let sub = store.saveSubscription(baseUrl: base, topic: "ops")
        _ = store.save(notificationsFromMessages: [
            question("q1", "s1", time: 1_800_000_000), question("q2", "s2", time: 1_800_000_000),
            question("q3", "s3", time: 1_800_000_000), question("q4", "s4", time: 1_800_000_000),
            question("q5", "s5", time: 1_800_000_000),
        ], withSubscription: sub)
        // Both files exist (as on any phone that has seen an ack), and both caches are warm, so only
        // the batch's own writes read them.
        store.ackLog.save(AgentAck.Record(id: "seed", time: 1_700_000_000, version: "v0"), forKey: "seed")
        store.reminderLog.recordAlert(id: "seed", key: "seed", at: now)
        _ = store.ackLog.record(forKey: "warm", version: nil)
        _ = store.reminderLog.record(forKey: "warm")
        let ackDecodes = store.ackLog.cacheDecodeCountForTesting
        let reminderDecodes = store.reminderLog.cacheDecodeCountForTesting

        now = Date(timeIntervalSince1970: 1_800_000_600)
        _ = store.save(notificationsFromMessages: [
            ack("a1", "s1", time: 1_800_000_600), ack("a2", "s2", time: 1_800_000_600), ack("a3", "s3", time: 1_800_000_600),
            question("q4-r1", "s4", time: 1_800_000_600, tags: ["agent", "rem-1"]),
            question("q5-r1", "s5", time: 1_800_000_600, tags: ["agent", "rem-1"]),
        ], withSubscription: sub)

        for sequence in ["s1", "s2", "s3"] {
            XCTAssertNotNil(store.ackLog.record(forKey: AckLog.key(baseUrl: base, topic: "ops", sequence: sequence), version: "q" + sequence.dropFirst()))
        }
        XCTAssertTrue(store.reminderLog.isAlerting(id: "q4-r1", key: AckLog.key(baseUrl: base, topic: "ops", sequence: "s4")))
        XCTAssertTrue(store.reminderLog.isAlerting(id: "q5-r1", key: AckLog.key(baseUrl: base, topic: "ops", sequence: "s5")))
        XCTAssertEqual(store.ackLog.cacheDecodeCountForTesting - ackDecodes, 1,
                       "three acks in one poll must cost one locked read-modify-write of the ack log, not three")
        XCTAssertEqual(store.reminderLog.cacheDecodeCountForTesting - reminderDecodes, 1,
                       "two reminders in one poll must cost one locked read-modify-write of the reminder log, not two")
    }

    /// S-C: the ack log can't be written after the save committed (lock timeout, unreadable file).
    /// The question must still leave Waiting, and the ack must reach the file once it can be written.
    func testAnAckWhoseLogWriteFailsStillTakesTheQuestionOutOfWaiting() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let store = makeStore { now }
        let answers = AnswerLog(defaults: defaults)
        let sub = store.saveSubscription(baseUrl: base, topic: "ops")
        _ = store.save(notificationsFromMessages: [question("q1", "deploy", time: 1_800_000_000)], withSubscription: sub)
        XCTAssertEqual(store.waitingNotifications(log: answers, now: now).map(\.id), ["q1"])

        // The shared file is damaged, so the write after the committed save fails.
        let file = dir.appendingPathComponent(AckLog.fileName)
        try Data("not json".utf8).write(to: file)
        _ = store.save(notificationsFromMessages: [ack("a1", "deploy", time: 1_800_000_060)], withSubscription: sub)

        XCTAssertEqual(store.waitingNotifications(log: answers, now: now).map(\.id), [],
                       "an acked question must leave Waiting even when the ack log write fails")
        XCTAssertEqual(AckLog(directory: dir, legacyDefaults: defaults)
                        .record(forKey: AckLog.key(baseUrl: base, topic: "ops", sequence: "deploy"), version: "q1")?.id, "a1",
                       "another process (the extension, a relaunch) must see the kept ack too")

        // Once the file can be written again, the next write carries the kept ack into it.
        try FileManager.default.removeItem(at: file)
        _ = store.save(notificationsFromMessages: [question("q2", "other", time: 1_800_000_120),
                                                    ack("a2", "other", time: 1_800_000_121)], withSubscription: sub)
        let onDisk = try JSONDecoder().decode(AckLog.State.self, from: Data(contentsOf: file))
        XCTAssertEqual(onDisk.records[AckLog.key(baseUrl: base, topic: "ops", sequence: "deploy")]?.id, "a1",
                       "the kept ack must be written into the shared file by the next successful write")
    }
}

/// Defaults that run `beforeSet` just before the next write lands: another process writing the
/// same suite between this one's read and its write.
final class InterleavingDefaults: UserDefaults {
    var beforeSet: ((String) -> Void)?
    override func set(_ value: Any?, forKey defaultName: String) {
        if let hook = beforeSet { beforeSet = nil; hook(defaultName) }
        super.set(value, forKey: defaultName)
    }
}

/// REVIEW-R3-E1 B-2, B-3: the ack log's retry list, across question versions and processes.
extension DeferredLogWriteTests {
    private func ackKey(_ sequence: String) -> String { AckLog.key(baseUrl: base, topic: "ops", sequence: sequence) }

    /// Holds the ack log's file lock as the other process would, so writes here time out.
    private func holdAckLogLock() throws -> Int32 {
        let fd = open(dir.appendingPathComponent(AckLog.fileName + ".lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
        return fd
    }

    private func release(_ fd: Int32) { flock(fd, LOCK_UN); close(fd) }

    private func onDisk() throws -> AckLog.State {
        try JSONDecoder().decode(AckLog.State.self, from: Data(contentsOf: dir.appendingPathComponent(AckLog.fileName)))
    }

    /// B-2. Red before: the kept ack for q1 replaced q2's ack on the same sequence, on read and then
    /// on disk, so the acked q2 went back to Waiting for good.
    func testAKeptAckForAnOlderQuestionNeverReplacesANewerQuestionsAck() throws {
        let log = AckLog(directory: dir, legacyDefaults: defaults)
        let key = ackKey("deploy")
        // q2 reuses the sequence and its ack is in the file.
        XCTAssertEqual(log.apply(records: [(key, AgentAck.Record(id: "a2", time: 2010, version: "q2"))]), true)
        // q1's older ack (and an answer and dismissal for it) couldn't be written: kept to retry.
        let held = try holdAckLogLock()
        XCTAssertNil(log.apply(records: [(key, AgentAck.Record(id: "a1", time: 1010, version: "q1"))],
                               answers: [(key, AgentAck.SeenAnswer(id: "n1", time: 1005, label: "Approve", written: false, version: "q1"))],
                               dismissals: [(key, AgentAck.SeenDismissal(id: "d1", time: 1006, version: "q1"))]))
        release(held)
        XCTAssertEqual(log.apply(answers: [(key, AgentAck.SeenAnswer(id: "n2", time: 2005, label: "Deny", written: false, version: "q2"))],
                                 dismissals: [(key, AgentAck.SeenDismissal(id: "d2", time: 2006, version: "q2"))]), true)

        XCTAssertEqual(log.record(forKey: key, version: "q2")?.id, "a2", "q2 stays acked")
        XCTAssertEqual(log.answer(forKey: key, version: "q2")?.id, "n2")
        XCTAssertEqual(log.dismissal(forKey: key, version: "q2")?.id, "d2")
        let stored = try onDisk()
        XCTAssertEqual(stored.records[key]?.id, "a2", "the next write doesn't put the stale ack on disk")
        XCTAssertEqual(stored.answers[key]?.id, "n2")
        XCTAssertEqual(stored.dismissals[key]?.id, "d2")
        // The rule still lets a newer question's entry replace an older one's.
        XCTAssertEqual(log.apply(records: [(key, AgentAck.Record(id: "a3", time: 3010, version: "q3"))]), true)
        XCTAssertEqual(log.record(forKey: key, version: "q3")?.id, "a3")
    }

    /// R3b-4. Red before: an entry in another process's kept list older than the full file was put
    /// in and dropped again on every write, which reported a change, rewrote the file and posted.
    func testAnOldKeptAckPastTheLimitDoesNotRewriteTheFullLog() throws {
        let shared = try XCTUnwrap(UserDefaults(suiteName: suite))
        let app = AckLog(directory: dir, legacyDefaults: shared, retryOwner: "app")
        let nse = AckLog(directory: dir, legacyDefaults: shared, retryOwner: "ntfyNSE")
        let full = (0..<AckLog.limit).map { (ackKey("q\($0)"), AgentAck.Record(id: "a\($0)", time: 2000 + Int64($0), version: "v")) }
        XCTAssertEqual(app.apply(records: full), true)
        let held = try holdAckLogLock()
        XCTAssertNil(nse.apply(records: [(ackKey("old"), AgentAck.Record(id: "old", time: 1000, version: "v"))]))
        release(held)
        let file = dir.appendingPathComponent(AckLog.fileName)
        let before = try Data(contentsOf: file)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1)) // the seeding's own posts
        // This log's own redraw count. `AckLog.didChange` is posted with no object by every
        // AckLog in the process, so counting those picked up other tests' late writes (CI, #120).
        let revision = app.revision

        XCTAssertEqual(app.apply(records: [full[7]]), false, "nothing changed")
        XCTAssertEqual(try Data(contentsOf: file), before, "the file isn't rewritten")
        RunLoop.main.run(until: Date().addingTimeInterval(0.1)) // `changed()` posts on main
        XCTAssertEqual(app.revision, revision, "nothing redraws")
        XCTAssertNil(app.record(forKey: ackKey("old"), version: "v"), "older than everything kept")
        // A newer entry still takes the oldest one's place.
        XCTAssertEqual(app.apply(records: [(ackKey("new"), AgentAck.Record(id: "new", time: 9000, version: "v"))]), true)
        XCTAssertNil(app.record(forKey: ackKey("q0"), version: "v"))
        XCTAssertEqual(try onDisk().records.count, AckLog.limit)
    }

    /// B-3. Red before: both processes kept their acks in one defaults key, so the extension's kept
    /// ack, written between the app's read and write of that key, was overwritten and lost.
    func testTheAppAndTheExtensionKeepingAcksAtOnceLoseNeither() throws {
        let shared = try XCTUnwrap(InterleavingDefaults(suiteName: suite))
        let app = AckLog(directory: dir, legacyDefaults: shared, retryOwner: "app")
        let nse = AckLog(directory: dir, legacyDefaults: shared, retryOwner: "ntfyNSE")
        let held = try holdAckLogLock()
        shared.beforeSet = { _ in
            XCTAssertNil(nse.apply(records: [(self.ackKey("three"), AgentAck.Record(id: "a3", time: 3, version: "q3"))]))
        }
        XCTAssertNil(app.apply(records: [(ackKey("one"), AgentAck.Record(id: "a1", time: 1, version: "q1"))]))
        release(held)

        let reader = AckLog(directory: dir, legacyDefaults: shared, retryOwner: "ntfyShare")
        XCTAssertEqual(reader.record(forKey: ackKey("one"), version: "q1")?.id, "a1")
        XCTAssertEqual(reader.record(forKey: ackKey("three"), version: "q3")?.id, "a3", "the extension's kept ack survives")

        // The app's next write folds both in and clears only its own list.
        XCTAssertEqual(app.apply(records: [(ackKey("two"), AgentAck.Record(id: "a2", time: 2, version: "q2"))]), true)
        let stored = try onDisk()
        XCTAssertEqual(Set(stored.records.keys), Set([ackKey("one"), ackKey("two"), ackKey("three")]))
        try FileManager.default.removeItem(at: dir.appendingPathComponent(AckLog.fileName))
        XCTAssertEqual(reader.record(forKey: ackKey("three"), version: "q3")?.id, "a3",
                       "only the extension clears the extension's list, on its own next write")
        XCTAssertNil(reader.record(forKey: ackKey("one"), version: "q1"), "the app cleared its own")
    }
}

/// From 1.39 (#137, MoonCaves): the "✅ <label>" an http button posts goes once the sender acknowledges
/// or follows up on that same message, and stays otherwise. Red on 31d6222 (no tag, no clear).
final class ActionResultClearTests: XCTestCase {
    private var store: Store!
    private var subscription: Subscription!
    private var removals: [SequenceRemoval] = []
    private var suite = "action-result-\(UUID().uuidString)"

    override func setUp() {
        super.setUp()
        store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let shared = UserDefaults(suiteName: suite)!
        store.ackLog = AckLog(defaults: shared)
        store.reminderLog = ReminderLog(defaults: shared)
        store.reminderDefaults = shared
        store.notificationRemover = { [unowned self] in self.removals.append($0) }
        subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "home")
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        store = nil
        super.tearDown()
    }

    private let approve = Action(id: "ok", action: "http", label: "Approve", url: "https://agents.example/home",
                                 method: "POST", headers: nil, body: "approve", clear: nil)

    private func save(_ message: Message) {
        _ = store.save(notificationsFromMessages: [message], withSubscription: subscription)
        store.context.processPendingChanges()
    }

    /// The ✅ as `notifyActionResult` tags it after a tap on the message with this sequence.
    private func check(_ sequence: String = "door", topic: String = "home",
                       baseUrl: String = "https://agents.example") -> [AnyHashable: Any] {
        let key = AnswerKey(baseUrl: baseUrl, topic: topic, sequence: sequence, version: "q1")
        return ActionExecutor.resultTag(for: key)?.userInfo ?? [:]
    }

    /// Would any removal the store asked for take this ✅ off the screen?
    private func clears(_ userInfo: [AnyHashable: Any]) -> Bool { removals.contains { $0.matches(userInfo: userInfo) } }

    private func question() {
        save(Message(id: "q1", time: 100, event: "message", topic: "home", message: "Deploy?",
                     tags: ["agent"], actions: [approve], sequenceID: "door"))
        removals = []
    }

    func testTheSendersAckClearsTheCheckForThatQuestionOnly() {
        question()
        save(Message(id: "a1", time: 110, event: "message", topic: "home", message: "Got: Approve",
                     tags: ["agent", "ack"], sequenceID: "door"))
        XCTAssertTrue(clears(check()), "the agent's ack on the same sequence_id removes the ✅")
        XCTAssertTrue(clears(check(baseUrl: "https://agents.example/")), "the same server, written differently")
        XCTAssertFalse(clears(check("other")), "a ✅ for another question stays")
        XCTAssertFalse(clears(check(topic: "work")), "or for another topic")
        XCTAssertFalse(clears(check(baseUrl: "https://other.example")), "or for another server")
    }

    func testAnUpdateAndADeleteClearTheCheckButAReadClearDoesNot() {
        question()
        // The app's own read sync: tapping the button marks the message read and publishes a
        // message_clear, which the next fetch stores. Seen on the simulator taking every ✅ (2026-12-08).
        save(Message(id: "c1", time: 105, event: "message_clear", topic: "home", sequenceID: "door"))
        XCTAssertFalse(clears(check()), "message_clear means read, not the sender's follow-up")

        removals = []
        save(Message(id: "q2", time: 110, event: "message", topic: "home", message: "Deploying…", sequenceID: "door"))
        XCTAssertTrue(clears(check()), "an update on the sequence_id")

        removals = []
        save(Message(id: "d1", time: 130, event: "message_delete", topic: "home", sequenceID: "door"))
        XCTAssertTrue(clears(check()), "message_delete")
    }

    func testNothingButTheSendersFollowUpClearsTheCheck() {
        question()
        save(Message(id: "n1", time: 110, event: "message", topic: "home", message: "Something else", sequenceID: "lights"))
        XCTAssertFalse(clears(check()), "a new message on another sequence")
        // The person's own answer, echoed back, is not the agent confirming it.
        save(Message(id: "r1", time: 111, event: "message", topic: "home", message: "approve", tags: ["re-door", "ans"]))
        XCTAssertFalse(clears(check()), "the person's own answer")
        // Answering removes the question's banner (ActionExecutor), and deleting history removes its banners: never the ✅.
        XCTAssertFalse(SequenceRemoval(baseUrl: "https://agents.example", topic: "home", sequence: "door").matches(userInfo: check()))
        XCTAssertFalse(clears(check()), "no ack: the ✅ stays exactly as before")
    }

    func testOnlyASuccessIsTaggedAndATagNeverReadsAsAMessage() {
        XCTAssertNil(ActionExecutor.resultTag(for: nil), "no message, no tag: the ✅ stays")
        let userInfo = check()
        XCTAssertNil(Message.from(userInfo: userInfo), "the ✅ is never mistaken for a message")
        XCTAssertEqual(ActionResultTag(userInfo: userInfo),
                       ActionResultTag(baseUrl: "https://agents.example", topic: "home", sequence: "door"))
    }

    func testAFollowUpBeforeTheResponseIsRememberedForTheCheck() {
        let settled = ActionResultSettled(defaults: UserDefaults(suiteName: suite)!)
        let tag = ActionResultTag(baseUrl: "https://agents.example", topic: "home", sequence: "door")
        let tapped = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(settled.isSettled(tag, since: tapped))
        SequenceRemoval(baseUrl: "https://agents.example/", topic: "home", sequence: "door",
                        clearsActionResult: true).noteSettled(settled)
        XCTAssertTrue(settled.isSettled(tag, since: tapped), "an ack that beat the response: no ✅ is posted")
        XCTAssertFalse(settled.isSettled(tag, since: Date().addingTimeInterval(60)), "an older ack doesn't stop a newer tap's ✅")
        SequenceRemoval(baseUrl: "https://agents.example", topic: "home", sequence: "lights").noteSettled(settled)
        XCTAssertFalse(settled.isSettled(ActionResultTag(baseUrl: "https://agents.example", topic: "home", sequence: "lights"),
                                         since: tapped), "the person's own actions record nothing")
    }
}
