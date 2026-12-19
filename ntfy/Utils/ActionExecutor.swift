// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import UIKit
import UserNotifications

/// Outcome of an `http` action's network request, split out as a pure value so the
/// status-code classification can be unit-tested without touching the network.
enum HTTPActionResult: Equatable {
    case success
    case failure(String) // human-readable reason (transport error or non-2xx status)
}

extension Action {
    /// A copy action that has text to copy: tapping it puts that text on the clipboard, so the
    /// list confirms it the way "Copy message" does.
    var copiesText: Bool { action == "copy" && value != nil }
}

struct ActionExecutor {
    private static let tag = "ActionExecutor"

    /// Executes a user-tapped action. When the action carries ntfy's `clear`
    /// flag and the id of the delivered notification is known, that notification
    /// is removed from Notification Center so the tap gives visible feedback
    /// (ntfy #1728 — e.g. a remote "Approve" button that otherwise leaves the
    /// banner on screen with no change). Adapted from binwiederhier/ntfy-ios#38
    /// (@abreparentesis) for this fork's ActionExecutor.
    /// Completion follows the final HTTP result notification enqueue, or an immediate refusal.
    /// Cancel the returned progress when background time expires; queued retries then send nothing.
    @discardableResult
    static func execute(
        _ action: Action,
        notificationId: String? = nil,
        baseUrl: String? = nil,
        topic: String? = nil,
        credentialStore: CredentialStoring = KeychainCredentialStore.shared,
        openURL: ((URL) -> Void)? = nil,
        replyText: String? = nil,
        answer: AnswerKey? = nil,
        questionActions: [Action] = [],
        repeatable: Bool = false,
        followsUpUnconfirmed: Bool = false,
        answerLog: AnswerLog = .shared,
        store: Store = .shared,
        onAnswerSuccess: (() -> Void)? = nil,
        completion: @escaping () -> Void = {}
    ) -> Progress {
        let execution = Progress(totalUnitCount: 1)
        var action = action
        var loggedReplyText = replyText
        if let replyText {
            switch prepareReplyAction(for: action, text: replyText, replyToSequence: answer?.sequence,
                                      questionBaseUrl: baseUrl, questionTopic: answer?.topic,
                                      questionActions: questionActions,
                                      store: store, credentialStore: credentialStore) {
            case .success(let prepared):
                action = prepared.action
                loggedReplyText = prepared.loggedText
            case .failure(let error):
                if !error.userMessage.isEmpty {
                    notifyActionResult(action, success: false, detail: error.userMessage, completion: completion)
                } else {
                    completion()
                }
                return execution
            }
        }
        Log.d(tag, "Executing user action", action.id)
        guard registerTap(actionId: action.id) else {
            Log.d(tag, "Ignoring a repeat tap on an action that just ran", action.id)
            completion()
            return execution
        }
        defer {
            if let ids = identifiersToClear(for: action, notificationId: notificationId) {
                Log.d(tag, "Clearing delivered notification(s) for action.clear", ids)
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
        switch action.action {
        case "view":
            // From 1.45 another app's link asks first (AppLinkGate); web and composer links open as before.
            AppLinkGate.shared.handle(action.url, baseUrl: baseUrl, topic: topic ?? answer?.topic) { url in
                if let openURL { openURL(url) } else { open(url: url) }
            }
        case "http":
            // A tapped `http` button or a typed reply is logged, so the button shows sending, its
            // check or its failure on every path, and the message leaves Waiting on you. Only an
            // agent's question then locks to its answer; on any other message (`repeatable`) the
            // buttons come back and can be pressed again, as in ntfy.
            var report: (Bool) -> Void = { _ in }
            if let answer {
                answerLog.begin(answer, actionId: action.id)
                let label = action.label, text = loggedReplyText, tapped = action
                report = { ok in
                    let record = {
                        if ok {
                            onAnswerSuccess?()
                            // The new-topic test approval has no agent behind it; this device acks it.
                            if text == nil { SampleQuestion.answered(answer, action: tapped, store: store) }
                            if !repeatable {
                                store.notificationRemover(SequenceRemoval(baseUrl: answer.baseUrl, topic: answer.topic, sequence: answer.sequence))
                            }
                        }
                        answerLog.record(answer, AnswerEntry(kind: text == nil ? .tap : .reply, label: label, text: text, at: Date(), ok: ok),
                                         repeatable: repeatable)
                    }
                    if Thread.isMainThread { record() } else { DispatchQueue.main.async(execute: record) }
                }
            }
            http(action, baseUrl: baseUrl, credentialStore: credentialStore,
                 repeatable: repeatable, resultTag: resultTag(for: answer), tappedAt: Date(),
                 followUp: followsUpUnconfirmed && answer.map {
                     AnswerConfirmation.expects(baseUrl: $0.baseUrl, topic: $0.topic, locks: !repeatable)
                 } == true,
                 execution: execution, report: report, completion: completion)
            return execution
        case "copy":
            if let value = action.value {
                UIPasteboard.general.string = value
            } else {
                Log.w(tag, "Copy action is missing its value", action)
            }
        default:
            Log.w(tag, "Action \(action.action) not supported", action)
        }

        completion()
        return execution
    }

    /// Pure decision — which delivered-notification identifiers a tap on `action`
    /// should dismiss, or `nil` when nothing should be cleared. The `clear` flag is
    /// honored only when a non-empty notification id is actually known (otherwise
    /// there is nothing to remove). Split out from the side effect above so it is
    /// unit-testable without touching Notification Center (see ntfyTests).
    static func identifiersToClear(for action: Action, notificationId: String?) -> [String]? {
        guard action.clear == true,
              let notificationId, !notificationId.isEmpty else {
            return nil
        }
        return [notificationId]
    }
    
    private enum ReplyPrepareError: Error {
        case invalid
        case tooLong(Int)
        case encryptionUnavailable
        case encryptionFailed
        case authUnavailable

        var userMessage: String {
            switch self {
            case .invalid:
                return ""
            case .tooLong(let maxLength):
                return String(localized: "Answer is longer than the \(maxLength)-character limit. Nothing was sent.")
            case .encryptionUnavailable:
                return String(localized: "The encryption password is unavailable. Unlock your device or set the topic password again. Nothing was sent.")
            case .encryptionFailed:
                return String(localized: "Cannot encrypt the reply. Nothing was sent.")
            case .authUnavailable:
                return String(localized: "The server sign-in is unavailable. Unlock your device or sign in again in Settings. Nothing was sent.")
            }
        }
    }

    /// Prepares a synthesized `reply-v1` HTTP action: for a `.text` ask-v2 question targeting its
    /// own topic, normalizes and length-checks via `AskSchema.body(for: .text)` and attaches `ans`;
    /// encrypts with the topic key on encrypted subscriptions (failing closed if unavailable),
    /// attaches `re-<sequence>`, and scopes saved server `Authorization` strictly to a destination
    /// on the question's own server. The publisher picks the destination, so a question on one
    /// server never carries the login of another server the person follows (REVIEW-ROUND2 S-B).
    /// Publisher-supplied `http` buttons never go through this path and never receive saved login.
    private static func prepareReplyAction(
        for action: Action,
        text: String,
        replyToSequence: String?,
        questionBaseUrl: String?,
        questionTopic: String?,
        questionActions: [Action],
        store: Store,
        credentialStore: CredentialStoring
    ) -> Result<(action: Action, loggedText: String), ReplyPrepareError> {
        guard let url = BannerReply.destination(for: action),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalid)
        }
        let cleanSeq = replyToSequence?.trimmingCharacters(in: .whitespacesAndNewlines)
        let replyTag = cleanSeq.flatMap { !$0.isEmpty && !$0.contains(where: \.isNewline) ? ProtocolTag.reply(to: $0) : nil }

        var bodyText = text
        var structuredAnswer = false
        if let replyTag, let questionBaseUrl, let questionTopic, !questionTopic.isEmpty,
           let schema = AskSchema.detect(in: questionActions).schema,
           case .text(let spec) = schema.input,
           AskSchema.sameTarget(url.absoluteString, topicUrl(baseUrl: questionBaseUrl, topic: questionTopic)) {
            guard let canonical = schema.body(for: .text(text)) else {
                return .failure(.tooLong(spec.max))
            }
            bodyText = canonical
            structuredAnswer = true
        }

        var prepared: Action
        switch store.topicKeyState(forTopicURL: url) {
        case .notEncrypted:
            guard let httpAction = BannerReply.httpAction(for: action, text: bodyText, replyToSequence: cleanSeq,
                                                          structuredAnswer: structuredAnswer) else {
                return .failure(.invalid)
            }
            prepared = httpAction
        case .unavailable:
            Log.w(tag, "Refusing to send banner reply in plaintext while topic encryption key is unavailable")
            return .failure(.encryptionUnavailable)
        case .key(let key):
            let tags = replyTag.map { structuredAnswer ? [$0, ProtocolTag.answer] : [$0] } ?? []
            let payload = TopicEncryption.payload(message: bodyText, title: "", priority: 3, tags: tags)
            guard let body = try? TopicEncryption.encrypt(payload, key: key),
                  body.utf8.count < PublishOptions.maxTextBytes else {
                Log.e(tag, "Cannot encrypt banner reply; refusing to send unencrypted")
                return .failure(.encryptionFailed)
            }
            var headers = [TopicEncryption.encodingHeaderName: TopicEncryption.encodingHeaderValue]
            if !tags.isEmpty {
                headers["Tags"] = PublishOptions.header(tags.joined(separator: ","))
            }
            prepared = Action(id: action.id, action: "http", label: action.label, url: url.absoluteString,
                              method: "POST", headers: headers, body: body, clear: action.clear)
        }

        if let subscribedBase = store.subscribedBaseUrl(forTopicURL: url), let questionBaseUrl,
           normalizeBaseUrl(subscribedBase) == normalizeBaseUrl(questionBaseUrl) {
            let authHeader: String?
            let (storedCred, hasAccount) = store.transportLogin(baseUrl: subscribedBase)
            if let storedCred {
                authHeader = storedCred.toHeader()
            } else if hasAccount {
                return .failure(.authUnavailable)
            } else {
                switch credentialStore.readCredential(baseUrl: subscribedBase, username: "") {
                case .found(let credential):
                    if case .basic(let user, _) = credential, user.isEmpty {
                        authHeader = nil
                    } else {
                        authHeader = credential.toHeader()
                    }
                case .failed:
                    return .failure(.authUnavailable)
                case .notFound:
                    authHeader = nil
                }
            }
            if let authHeader {
                var headers = prepared.headers ?? [:]
                let hasAuth = headers.keys.contains { $0.caseInsensitiveCompare("Authorization") == .orderedSame }
                if !hasAuth {
                    headers["Authorization"] = authHeader
                    prepared.headers = headers
                }
            }
        }
        return .success((prepared, bodyText))
    }

    private static func http(_ action: Action, baseUrl: String?, credentialStore: CredentialStoring,
                             repeatable: Bool, resultTag: ActionResultTag?, tappedAt: Date, followUp: Bool = false,
                             execution: Progress, report: @escaping (Bool) -> Void = { _ in }, completion: @escaping () -> Void) {
        guard let request = makeHTTPRequest(action, baseUrl: baseUrl, credentialStore: credentialStore) else {
            Log.w(tag, "Unable to execute HTTP action, no or invalid URL", action.id)
            report(false)
            completion()
            return
        }
        perform(request, action: action, baseUrl: baseUrl, credentialStore: credentialStore, repeatable: repeatable,
                resultTag: resultTag, tappedAt: tappedAt, followUp: followUp, attempt: 1, execution: execution, report: report, completion: completion)
    }

    private static func perform(_ request: URLRequest, action: Action, baseUrl: String?,
                                credentialStore: CredentialStoring, repeatable: Bool, resultTag: ActionResultTag?, tappedAt: Date,
                                followUp: Bool = false, attempt: Int, execution: Progress,
                                report: @escaping (Bool) -> Void = { _ in }, completion: @escaping () -> Void) {
        guard !execution.isCancelled else { report(false); completion(); return }
        let server = cooldownServer(for: request, baseUrl: baseUrl)
        guard let permit = ServerCooldown.shared.claimAttempt(server: server, manual: attempt == 1, kind: .action) else {
            let seconds = max(1, Int(ceil(ServerCooldown.shared.deadline(for: server, kind: .action).timeIntervalSinceNow)))
            let detail = ServerCooldown.shared.hasNonTimeRefusal(server: server, kind: .action)
                ? String(localized: "The server or action request must change before trying again.")
                : String(format: NSLocalizedString("The server is limiting this action. Try again in %lld seconds.", comment: "Retry interval in seconds"), locale: DeliveryHealthCopy.retryIntervalLocale(), seconds)
            report(false)
            notifyActionResult(action, success: false, detail: detail, completion: completion)
            return
        }
        let method = request.httpMethod ?? "POST"
        Log.d(tag, "Performing HTTP \(method) \(request.url?.absoluteString ?? "?") (attempt \(attempt))")

        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForResource = responseTimeout
        let redirectDelegate = baseUrl.map { ServerCredentialRedirectDelegate(baseUrl: $0, credentialStore: credentialStore) }
        let session = URLSession(configuration: configuration, delegate: redirectDelegate, delegateQueue: nil)
        let task = session.dataTask(with: request) { (data, response, error) in
            execution.cancellationHandler = nil
            if let http = response as? HTTPURLResponse, http.statusCode == 429,
               RetryDirective.parse(condition: http.value(forHTTPHeaderField: "Retry-After-Condition"),
                                    retryAfter: http.value(forHTTPHeaderField: "Retry-After")) != nil {
                ServerCooldown.shared.limit(server: server, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                    condition: http.value(forHTTPHeaderField: "Retry-After-Condition"), kind: .action)
            }
            if let delay = retryDelay(response: response, error: error, attempt: attempt) {
                Log.w(self.tag, "HTTP \(method) action not processed, retrying in \(delay)s")
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                    perform(request, action: action, baseUrl: baseUrl, credentialStore: credentialStore, repeatable: repeatable,
                            resultTag: resultTag, tappedAt: tappedAt, followUp: followUp, attempt: attempt + 1, execution: execution, report: report, completion: completion)
                }
                return
            }
            switch httpActionResult(response: response, error: error) {
            case .success:
                ServerCooldown.shared.succeeded(server: server, attempt: permit)
                Log.d(self.tag, "HTTP \(method) action succeeded", response)
                recordOutcome(actionId: action.id, success: true, repeatable: repeatable)
                report(true)
                notifyActionResult(action, success: true, detail: nil, resultTag: resultTag, tappedAt: tappedAt,
                                   followUp: followUp, completion: completion)
            case .failure(let reason):
                Log.e(self.tag, "HTTP \(method) action failed: \(reason)")
                report(false)
                guard recordOutcome(actionId: action.id, success: false, repeatable: repeatable) else {
                    Log.d(self.tag, "Keeping the earlier success for this action on screen")
                    completion()
                    return
                }
                notifyActionResult(action, success: false, detail: reason, completion: completion)
            }
        }
        execution.cancellationHandler = { task.cancel() }
        if execution.isCancelled { task.cancel() }
        task.resume()
        // A per-action session is retained until invalidated; let the task finish, then free it.
        session.finishTasksAndInvalidate()
    }

    // MARK: Repeat taps and retries

    /// A second tap on the same button within this window is the same intent (a double click, or
    /// the banner and the in-app row both tapped). Running it again sent a duplicate request, and
    /// when the duplicate failed its "⚠️ failed" replaced the first request's ✅.
    static let repeatTapWindow: TimeInterval = 2
    private static var lastTapByActionId: [String: Date] = [:]
    private static let tapLock = NSLock()

    private static func registerTap(actionId: String) -> Bool {
        tapLock.lock()
        defer { tapLock.unlock() }
        return shouldRun(actionId: actionId, at: Date(), lastTaps: &lastTapByActionId)
    }

    /// Pure decision for `registerTap`: records the tap and says whether it should run.
    static func shouldRun(actionId: String, at now: Date, lastTaps: inout [String: Date]) -> Bool {
        lastTaps = lastTaps.filter { now.timeIntervalSince($0.value) < repeatTapWindow }
        guard lastTaps[actionId] == nil else { return false }
        lastTaps[actionId] = now
        return true
    }

    /// Once an action has gone through, a later failure of the same action (a second tap, say) is a
    /// duplicate the server didn't need. Reporting it would replace the ✅ with "⚠️ failed" and tell
    /// the user the thing they asked for didn't happen when it did.
    static let successMemory: TimeInterval = 10 * 60
    private static var lastSuccessByActionId: [String: Date] = [:]

    @discardableResult
    private static func recordOutcome(actionId: String, success: Bool, repeatable: Bool = false) -> Bool {
        tapLock.lock()
        defer { tapLock.unlock() }
        return shouldReport(actionId: actionId, success: success, repeatable: repeatable, at: Date(), lastSuccesses: &lastSuccessByActionId)
    }

    /// Pure decision for `recordOutcome`: records a success and says whether to show this outcome.
    /// Repeatable (non-agent) buttons always report failures rather than hiding them behind an earlier success.
    static func shouldReport(actionId: String, success: Bool, repeatable: Bool = false, at now: Date, lastSuccesses: inout [String: Date]) -> Bool {
        lastSuccesses = lastSuccesses.filter { now.timeIntervalSince($0.value) < successMemory }
        if repeatable {
            return true
        }
        if success {
            lastSuccesses[actionId] = now
            return true
        }
        return lastSuccesses[actionId] == nil
    }

    /// How long one `http` action request may take from start to the last byte. Without it only the
    /// 60 s idle timeout applied, so a server that answers and keeps the connection open (an ntfy
    /// `/json` stream URL, a hung webhook sending keepalives) left the button on "Sending" for good.
    /// 60 s, the old idle limit, so a slow webhook that finished before (a Home Assistant script, a CI
    /// dispatch answering after 35-60 s) still succeeds instead of failing and inviting a second run.
    static var responseTimeout: TimeInterval = 60
    static let maxAttempts = 3
    static let maxRetryDelay: TimeInterval = 10

    /// How long to wait before sending an `http` action again, or nil to report the outcome now.
    /// Only retries what the request can't have done: the server refused it before processing (429
    /// rate limit, 503), or the connection never reached a server. A timeout or a dropped
    /// connection may have delivered a non-idempotent request, so those are reported, not repeated.
    static func retryDelay(response: URLResponse?, error: Error?, attempt: Int) -> TimeInterval? {
        guard attempt < maxAttempts else { return nil }
        let backoff = TimeInterval(1 << (attempt - 1)) // 1s, 2s
        if let error {
            let notSent: Set<URLError.Code> = [.notConnectedToInternet, .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed]
            guard let urlError = error as? URLError, notSent.contains(urlError.code) else { return nil }
            return backoff
        }
        guard let http = response as? HTTPURLResponse, [429, 503].contains(http.statusCode) else { return nil }
        if http.statusCode == 429, let directive = RetryDirective.parse(
            condition: http.value(forHTTPHeaderField: "Retry-After-Condition"),
            retryAfter: http.value(forHTTPHeaderField: "Retry-After")) {
            switch directive {
            case .time(let delay): return delay <= maxRetryDelay ? max(backoff, delay) : nil
            case .stateChange, .requestChange: return nil
            }
        }
        if let header = http.value(forHTTPHeaderField: "Retry-After"), let seconds = TimeInterval(header.trimmingCharacters(in: .whitespaces)) {
            return min(max(seconds, 0), maxRetryDelay)
        }
        return backoff
    }

    /// An action can target a different host than its notification. Charge only its destination.
    static func cooldownServer(for request: URLRequest, baseUrl: String?) -> String {
        guard let url = request.url, var origin = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        if let baseUrl, let base = URLComponents(string: baseUrl),
           base.scheme?.lowercased() == origin.scheme?.lowercased(), base.host?.lowercased() == origin.host?.lowercased(),
           (base.port ?? (base.scheme == "https" ? 443 : 80)) == (origin.port ?? (origin.scheme == "https" ? 443 : 80)) {
            return normalizeBaseUrl(baseUrl)
        }
        origin.path = ""; origin.query = nil; origin.fragment = nil; origin.user = nil; origin.password = nil
        return origin.string ?? ""
    }

    static func makeHTTPRequest(
        _ action: Action,
        baseUrl: String?,
        credentialStore: CredentialStoring = KeychainCredentialStore.shared
    ) -> URLRequest? {
        guard let actionUrl = action.url?.trimmingCharacters(in: .whitespacesAndNewlines),
              !actionUrl.isEmpty,
              let url = URL(string: actionUrl),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else { return nil }
        let rawMethod = (action.method ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let method = rawMethod.isEmpty ? "POST" : rawMethod
        var request = URLRequest(url: HostedServer.requestURL(url))
        request.httpMethod = method
        action.headers?.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        if !["GET", "HEAD"].contains(method) {
            request.httpBody = (action.body ?? "").data(using: .utf8)
        }
        if let baseUrl {
            ServerCredentials.apply(to: &request, baseUrl: baseUrl, credentialStore: credentialStore)
        }
        return request
    }

    /// Classifies an `http` action response. A transport `error`, or an HTTP status
    /// outside 2xx, is a failure — the previous code logged non-2xx (e.g. a 401 on an
    /// "Approve" action) as success, so the user got no signal the action didn't take.
    static func httpActionResult(response: URLResponse?, error: Error?) -> HTTPActionResult {
        if let error = error {
            return .failure(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            return .failure(String(localized: "Unexpected response from server"))
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 429, case .time(let seconds) = RetryDirective.parse(
                condition: http.value(forHTTPHeaderField: "Retry-After-Condition"),
                retryAfter: http.value(forHTTPHeaderField: "Retry-After")) {
                return .failure(String(format: NSLocalizedString("The server is limiting this action. Try again in %lld seconds.", comment: "Retry interval in seconds"), locale: DeliveryHealthCopy.retryIntervalLocale(), Int(ceil(seconds))))
            }
            return .failure("HTTP \(http.statusCode)")
        }
        return .success
    }

    /// Stable identifier for the action-result notification. Re-using one identifier means a
    /// new result *replaces* the previous one instead of stacking: iOS treats a re-added
    /// request id as an update. With a fresh UUID per tap, every action the user ever pressed
    /// would leave a permanent extra row in Notification Center for them to clear by hand.
    private static let resultNotificationId = "ntfyActionResult"

    #if DEBUG
    static var onActionResultForTesting: ((Action, Bool, String?) -> Void)?
    #endif

    /// The message a ✅ belongs to: the tapped message's server, topic and sequence (its id when it
    /// has none). Nil without one, so the ✅ simply stays, as before 1.39.
    static func resultTag(for answer: AnswerKey?) -> ActionResultTag? {
        guard let answer, !answer.topic.isEmpty, !answer.sequence.isEmpty else { return nil }
        return ActionResultTag(baseUrl: answer.baseUrl, topic: answer.topic, sequence: answer.sequence)
    }

    /// Posts a local notification so the user sees whether an action succeeded — the
    /// only feedback channel that works from a banner tap, where there is no in-app UI.
    /// From 1.39 (#137) a ✅ is tagged with its message and removed once the sender acknowledges or
    /// follows up on it (`ActionResultTag`). A "⚠️ failed" is never tagged: an ack can't tell this
    /// device's failed request from an answer sent another way, and the failure is the person's
    /// only sign that this tap did nothing.
    private static func notifyActionResult(_ action: Action, success: Bool, detail: String?,
                                           resultTag: ActionResultTag? = nil, tappedAt: Date = Date(),
                                           followUp: Bool = false,
                                           settled: ActionResultSettled = .shared,
                                           completion: @escaping () -> Void) {
        #if DEBUG
        onActionResultForTesting?(action, success, detail)
        #endif
        let posted = success ? resultTag : nil
        if let posted, settled.isSettled(posted, since: tappedAt) {
            // The sender confirmed before this request's response came back: nothing left to show.
            Log.d(tag, "Not posting the ✅: its message was already acknowledged or followed up")
            completion()
            return
        }
        let content = UNMutableNotificationContent()
        if let posted { content.userInfo = posted.userInfo }
        content.title = success ? "✅ \(action.label)" : String(localized: "⚠️ \(action.label) failed")
        if !success, let detail = detail {
            content.body = detail
        }
        // A result is an acknowledgement, not news: keep it out of the way of real messages.
        content.interruptionLevel = success ? .passive : .active
        content.relevanceScore = 0
        let request = UNNotificationRequest(identifier: resultNotificationId, content: content, trigger: nil /* now */)
        // From 1.39: a banner answer to an agent that acks gets "sent, but the agent hasn't confirmed"
        // a minute later unless the ack takes it back first (`AnswerConfirmation`).
        if followUp, let posted {
            UNUserNotificationCenter.current().add(AnswerConfirmation.followUp(label: action.label, tag: posted)) { error in
                if let error { Log.e(tag, "Unable to schedule the unconfirmed-answer follow-up", error) }
                if settled.isSettled(posted, since: tappedAt) { AnswerConfirmation.cancelPending([posted]) }
            }
        }
        UNUserNotificationCenter.current().add(request) { error in
            defer { completion() }
            if let error = error {
                Log.e(tag, "Unable to post action-result notification", error)
            }
            // A follow-up stored while this was being added found no ✅ to remove: take it now.
            if let posted, settled.isSettled(posted, since: tappedAt) { posted.removeDelivered() }
        }
    }

    private static func open(url: URL) {
        Log.d(tag, "Opening URL \(url)")
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}
