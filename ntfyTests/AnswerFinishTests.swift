// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import UserNotifications
import SwiftUI
@testable import ntfy

/// notif 1.27 finish round: click URLs, the fallback for a question this build can't render, the
/// typed-answer copy, and the What's New and Licenses entries.
final class AnswerFinishTests: XCTestCase {
    // MARK: click URLs

    func testATappedNotificationOpensOnlyWebAndComposerLinks() {
        for open in ["https://example.com/pr/1", "HTTP://example.com", "mailto:ops@example.com", "tel:+15551234567", "sms:+15551234567",
                     "  https://example.com  "] {
            XCTAssertNotNil(ClickURL.url(from: open), open)
        }
        for refused in ["shortcuts://run-shortcut?name=Wipe", "file:///etc/hosts", "javascript:alert(1)", "prefs:root=General",
                        "itms-services://?action=download-manifest&url=https://x", "https://", "", "   "] {
            XCTAssertNil(ClickURL.url(from: refused), refused)
        }
        XCTAssertNil(ClickURL.url(from: nil))
    }

    /// A `view` button opens with one tap too, so it gets the click URL's allowlist: the executor
    /// refuses the rest, and neither the action bar nor the banner offers a button that won't open.
    func testAViewActionOpensOnlyWhatATappedNotificationWould() {
        func view(_ url: String) -> Action {
            Action(id: "view-\(UUID().uuidString)", action: "view", label: "Open", url: url,
                   method: nil, headers: nil, body: nil, clear: nil)
        }
        let open = ["https://example.com/pr/1", "mailto:ops@example.com", "tel:+15551234567", "sms:+15551234567"]
        let refused = ["shortcuts://run-shortcut?name=Wipe", "file:///etc/hosts", "javascript:alert(1)",
                       "prefs:root=General", "https://", ""]
        for url in open + refused {
            var opened: [URL] = []
            ActionExecutor.execute(view(url), openURL: { opened.append($0) })
            XCTAssertEqual(opened.count, open.contains(url) ? 1 : 0, url)
        }
        let copy = Action(id: "c1", action: "copy", label: "Copy", url: nil, method: nil, headers: nil, body: nil, clear: nil, value: "x")
        let actions = [view("https://example.com"), view("shortcuts://run-shortcut?name=Wipe"), copy, view("file:///etc/hosts")]
        // From 1.45 another app's link (shortcuts://) gets its button and asks when pressed (AppLinkTests).
        XCTAssertEqual(ActionBarItem.items(actions: actions, click: nil, context: .card).map(\.label), ["Open", "Open", "Copy"])
        XCTAssertEqual(UNMutableNotificationContent.bannerActions(actions).map(\.id), [actions[0].id, actions[1].id, "c1"])
    }

    // MARK: a question this build can't render

    func testAQuestionThisBuildCantRenderDropsOnlyItsAnswerInNTFAILink() {
        let carrier = Action(id: "ask", action: "view", label: "Answer in notif",
                             url: "https://ntf-ai.app/docs/agents#ask-v2=eyJ2IjozfQ", method: nil, headers: nil, body: nil, clear: nil)
        let old = Action(id: "h1", action: "http", label: "Canary", url: "https://ntfy-me.com/deploys-answers",
                         method: "POST", headers: nil, body: "reply:q7:canary", clear: nil)
        let pr = Action(id: "v1", action: "view", label: "Open PR", url: "https://github.com/x/y/pull/1",
                        method: nil, headers: nil, body: nil, clear: nil)
        let shown = AskSchema.shownActions([carrier, old, pr], detection: .unsupported(carrier: "ask"),
                                           sequence: "q7", topicURL: "https://ntfy-me.com/deploys")
        XCTAssertEqual(shown.map(\.id), ["h1", "v1"])
        // A message with no ask-v2 link keeps everything.
        XCTAssertEqual(AskSchema.shownActions([old, pr], detection: .none, sequence: "q7", topicURL: nil).map(\.id), ["h1", "v1"])
    }

    // MARK: copy

    func testTheMultipleChoiceHintReadsAsOneRange() {
        XCTAssertEqual(AskMultiChoice.rangeText(min: 1, max: 2), "Choose up to 2")
        XCTAssertEqual(AskMultiChoice.rangeText(min: 0, max: 3), "Choose up to 3")
        XCTAssertEqual(AskMultiChoice.rangeText(min: 2, max: 2), "Choose 2")
        XCTAssertEqual(AskMultiChoice.rangeText(min: 2, max: 3), "Choose 2 to 3")
    }

    func testATimeQuestionIsNotCalledADate() {
        XCTAssertEqual(AskDateRow.modeLabel(.date), "Date")
        XCTAssertEqual(AskDateRow.modeLabel(.time), "Time")
        XCTAssertEqual(AskDateRow.modeLabel(.datetime), "Date and time")
    }
}

/// The Licenses screen leads with notif's own entry: PolyForm Shield 1.0.0 from 1.33, Legitimate LLC as
/// the copyright holder, with the license's Required Notice line and its full text.
final class ThisAppLicenseTests: XCTestCase {
    func testTheAppsOwnLicenseEntryLeadsTheLicenses() throws {
        let first = try XCTUnwrap(OpenSourceLicenses.components.first)
        XCTAssertTrue(first.isThisApp)
        XCTAssertEqual(first.name, "notif")
        XCTAssertEqual(first.licenseName, "PolyForm Shield License 1.0.0")
        XCTAssertTrue(first.fullText.contains("Copyright \u{00A9} 2026 Legitimate LLC"))
        XCTAssertTrue(first.fullText.contains("Required Notice: Copyright Legitimate LLC (https://ntf-ai.app)"))
        XCTAssertTrue(first.fullText.contains("PolyForm Shield License 1.0.0\n\nhttps://polyformproject.org/licenses/shield/1.0.0"))
        XCTAssertTrue(first.fullText.contains("Any purpose is a permitted purpose, except for providing any product that competes"))
        XCTAssertTrue(first.fullText.contains("Use means anything you do with the software requiring one of your licenses."))
        XCTAssertFalse(first.fullText.contains("GNU GENERAL PUBLIC LICENSE"))
        XCTAssertFalse(first.fullText.contains("](#"), "Markdown link targets are stripped for display")
        XCTAssertEqual(OpenSourceLicenses.components.filter(\.isThisApp).count, 1)
        // The upstream MIT notice stays, as a project the app builds on.
        XCTAssertFalse(try XCTUnwrap(OpenSourceLicenses.components.first { $0.name == "ntfy for iOS" }).isThisApp)
    }
}

/// Found by the 1.27 integration run on ntfy-me.com: a form's Branch field typed as "main" reached
/// the agent as "Main", because the keyboard capitalised it. Typed answers are values the agent acts
/// on, so their fields keep text as typed; the free reply keeps sentence capitals.
@MainActor
final class TypedAnswerKeyboardTests: XCTestCase {
    private struct Traits: Equatable { let caps: UITextAutocapitalizationType; let correction: UITextAutocorrectionType }

    private func traits<V: View>(of view: V) async throws -> [Traits] {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        window.rootViewController = UIHostingController(rootView: view.padding())
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        try await Task.sleep(nanoseconds: 500_000_000)
        window.layoutIfNeeded()
        var found: [Traits] = []
        func walk(_ v: UIView) {
            if let f = v as? UITextField { found.append(Traits(caps: f.autocapitalizationType, correction: f.autocorrectionType)) }
            if let t = v as? UITextView, t.isEditable { found.append(Traits(caps: t.autocapitalizationType, correction: t.autocorrectionType)) }
            v.subviews.forEach(walk)
        }
        walk(window)
        return found
    }

    private func schema(_ json: String) throws -> AskSchema { try XCTUnwrap(AskSchema.decode(json: Data(json.utf8))) }
    private let verbatim = Traits(caps: .none, correction: .no)

    func testATextQuestionAndAFormKeepTheTextAsTyped() async throws {
        guard case .form(let fields) = try schema(#"{"v":2,"kind":"form","fields":[{"k":"branch","kind":"text","l":"Branch","max":60},{"k":"replicas","kind":"number","l":"Replicas","min":1,"max":5}]}"#).input
        else { return XCTFail("A6 form did not decode") }
        let form = try await traits(of: AskForm(fields: fields, entered: .constant(AskDraft.Form())) { _ in })
        XCTAssertEqual(form.first, verbatim, "Branch field: \(form)")

        let text = try await traits(of: ReplyField(placeholder: "Branch name", maxLength: 60, verbatim: true) { _ in })
        XCTAssertEqual(text, [verbatim])
        // The free reply is prose: it keeps the keyboard's sentence capitals.
        let reply = try await traits(of: ReplyField(placeholder: "Reply") { _ in })
        XCTAssertEqual(reply.count, 1)
        XCTAssertNotEqual(reply.first?.caps, UITextAutocapitalizationType.none)
    }

    func testMessagePageShowsAskAnswerViewForNoReplyFormWithoutDeadline() async throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: "forms")
        let formJson = #"{"v":2,"kind":"form","reply":false,"fields":[{"k":"branch","kind":"text","l":"Branch","max":60}]}"#
        let carrier = Action(
            id: "ask-form-carrier",
            action: "view",
            label: "Answer in notif",
            url: "https://ntf-ai.app/docs/agents#ask-v2=" + TopicEncryption.base64urlEncode(Data(formJson.utf8)),
            method: nil, headers: nil, body: nil, clear: false
        )
        _ = store.save(notificationsFromMessages: [
            Message(id: "form-1", time: Int64(Date().timeIntervalSince1970), event: "message", topic: "forms",
                    message: "Fill in deploy details", tags: ["agent", "no-reply"], actions: [carrier], sequenceID: "seq-form")
        ], withSubscription: subscription)
        let fetch = ntfy.Notification.fetchRequest()
        fetch.predicate = NSPredicate(format: "id == %@", "form-1")
        let row = try XCTUnwrap(try store.context.fetch(fetch).first)

        let fields = try await traits(of: MessagePageView(notification: row).environmentObject(store))
        XCTAssertFalse(fields.isEmpty, "MessagePageView must mount AskAnswerView for a reply:false ask-v2 form without a deadline")
    }
}

/// The operator, 2026-12-26: words typed or dictated under a message went away when its status updated. The agent's
/// confirmation of the last reply moved the field to another branch, which made a new, empty one.
@MainActor
final class ReplyDraftTests: XCTestCase {
    func testWordsBeingTypedOutliveTheAgentsConfirmationAndAnUpdateWithoutAReplyLink() async throws {
        let reply = Action(id: "r", action: "view", label: "Reply",
                           url: "https://ntf-ai.app/docs/agents#reply-v1=https%3A%2F%2Fagents.example%2Fanswers",
                           method: nil, headers: nil, body: nil, clear: false)
        try await checkDraft(sequence: "seq-call", tags: [], actions: [reply])
    }

    func testWordsBeingTypedOnButtonMessageOutliveUpdateAndConfirmation() async throws {
        let buttons = ["Approve", "Reject"].map {
            Action(id: $0, action: "http", label: $0, url: "https://agents.example/\($0)",
                   method: "POST", headers: nil, body: nil, clear: false)
        }
        try await checkDraft(sequence: "seq-btn", tags: ["agent"], actions: buttons)
    }

    private func checkDraft(sequence: String, tags: [String], actions: [Action]) async throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        store.saveNotificationRetention(.forever)
        let topic = "draft-\(UUID().uuidString.prefix(8))"
        let subscription = store.saveSubscription(baseUrl: "https://agents.example", topic: topic)
        let now = Int64(Date().timeIntervalSince1970)
        let suite = UUID().uuidString
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        store.ackLog = AckLog(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        func arrive(_ id: String, _ text: String, tags: [String] = [], actions: [Action]? = nil, sequence: String?, at time: Int64) {
            _ = store.save(notificationsFromMessages: [
                Message(id: id, time: time, event: "message", topic: topic, message: text, tags: tags, actions: actions, sequenceID: sequence)
            ], withSubscription: subscription)
        }
        arrive("call-1", "Calling now", tags: tags, actions: actions, sequence: sequence, at: now - 5)
        let fetch = ntfy.Notification.fetchRequest()
        fetch.predicate = NSPredicate(format: "sequenceID == %@", sequence)
        let row = try XCTUnwrap(try store.context.fetch(fetch).first)
        let key = try XCTUnwrap(AnswerKey(notification: row))

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previous = scene.windows.first(where: { $0.isKeyWindow })
        let window = UIWindow(windowScene: scene)
        window.frame = UIScreen.main.bounds
        let page = MessagePageView(notification: row, acks: store.ackLog, waiting: WaitingObservable(store: store))
        window.rootViewController = UIHostingController(rootView: page.environmentObject(store))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; previous?.makeKey() }
        func field() async throws -> UITextView? {
            try await Task.sleep(nanoseconds: 700_000_000)
            window.layoutIfNeeded()
            func find(_ view: UIView) -> UITextView? {
                if let text = view as? UITextView, text.isEditable { return text }
                return view.subviews.lazy.compactMap(find).first
            }
            return find(window)
        }
        let first = try await field()
        let typing = try XCTUnwrap(first)
        XCTAssertTrue(typing.becomeFirstResponder())
        typing.insertText("Ask them about the")

        store.ackLog.apply(records: [(key.id, AgentAck.Record(id: "ack-1", time: now, note: "Got it", answer: nil, version: "call-1"))])
        let confirmed = try await field()
        XCTAssertNotNil(store.ackLog.record(forKey: key.id, version: key.version))
        XCTAssertTrue(confirmed === typing, "the same field, so the keyboard and dictation go on")
        XCTAssertEqual(confirmed?.text, "Ask them about the")
        XCTAssertTrue(typing.isFirstResponder)
        XCTAssertEqual(ReplyDrafts.shared.words(for: key.id), typing.text)

        arrive("call-2", "The call is over", sequence: sequence, at: now + 1)
        let updated = try await field()
        XCTAssertEqual(row.id, "call-2")
        XCTAssertTrue(updated === typing)
        XCTAssertTrue(typing.isFirstResponder)
        XCTAssertEqual(updated?.text, "Ask them about the")

        // Unsent words come back with the page; sent ones don't.
        XCTAssertEqual(ReplyDrafts.shared.words(for: key.id), "Ask them about the")
        ReplyDrafts.shared.sent("Ask them about the", for: key.id)
        XCTAssertNil(ReplyDrafts.shared.words(for: key.id))
    }
}
