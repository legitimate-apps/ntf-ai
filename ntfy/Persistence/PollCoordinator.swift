// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import Combine

final class DeliveryHealthMonitor: ObservableObject {
    static let shared = DeliveryHealthMonitor(defaults: UserDefaults(suiteName: Store.appGroup) ?? .standard, observeExternalReceipts: true)
    @Published private(set) var topics: [String: TopicDeliveryHealth] = [:]
    @Published private(set) var known: Set<String> = []
    private let defaults: UserDefaults?
    private var identities: [String: String] = [:]
    private var failedAt: [String: Double] = [:]
    private var observers: [NSObjectProtocol] = []

    init(defaults: UserDefaults? = nil, observeExternalReceipts: Bool = false) {
        self.defaults = defaults
        if observeExternalReceipts {
            // Only the process-lifetime singleton observes Darwin notifications; no object pointer
            // crosses processes, and publication stays on the main thread.
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), nil,
                { _, _, _, _, _ in
                    DispatchQueue.main.async { DeliveryHealthMonitor.shared.refreshReceipts() }
                }, DeliveryReceipt.externalChanged as CFString, nil, .deliverImmediately)
        }
        for name in [Store.didChangeRemotely, DeliveryReceipt.changed] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.refreshReceipts()
            })
        }
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func register(_ request: PollRequest) {
        register(key: request.subscriptionID.uriRepresentation().absoluteString, topicUrl: request.topicUrl)
    }

    func register(key: String, topicUrl: String) {
        let update = { self.identities[key] = topicUrl }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }

    func remove(key: String) {
        let update = {
            if self.topics[key] != nil { self.topics.removeValue(forKey: key) }
            if self.known.contains(key) { self.known.remove(key) }
            self.identities.removeValue(forKey: key)
            self.failedAt.removeValue(forKey: key)
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }

    func healthy(keys: [String]) -> Bool { !keys.isEmpty && keys.allSatisfy { known.contains($0) && topics[$0] == nil } }

    func received(key: String) { record(key: key, failure: nil) }

    func refreshReceipts() {
        let update = {
            self.defaults?.synchronize()
            let receipts = self.defaults?.dictionary(forKey: DeliveryReceipt.key) as? [String: Double] ?? [:]
            for (key, identity) in self.identities where self.topics[key] != nil {
                if (receipts[identity] ?? 0) > (self.failedAt[key] ?? .greatestFiniteMagnitude) { self.received(key: key) }
            }
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }

    func record(key: String, failure: PollFailure?, attempted: Bool = true) {
        let update = {
            // `@Published` announces every write, the same value too, and each one redraws the whole Inbox: with
            // twelve topics a return to the app redrew it twelve times (2026-12-15).
            if attempted, !self.known.contains(key) { self.known.insert(key) }
            if failure == nil {
                if self.topics[key] != nil { self.topics.removeValue(forKey: key) }
                self.failedAt.removeValue(forKey: key)
            } else {
                var state = self.topics[key] ?? TopicDeliveryHealth()
                state.record(failure, attempted: attempted)
                if self.topics[key] != state { self.topics[key] = state }
                self.failedAt[key] = Date().timeIntervalSince1970
            }
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }
}

/// The list alone uses the minimum interval. Live reads, test sends and silent wakes need fresh
/// answers. Every caller joins an existing fetch and respects the shared server rate-limit brake.
final class PollCoordinator {
    static let shared = PollCoordinator(cooldown: .shared)
    private let lock = NSLock()
    private let now: () -> Date
    let cooldown: ServerCooldown
    private var timing: [String: PollTiming] = [:]
    private struct Waiting {
        let presenting: Bool
        let completion: (PollOutcome) -> Void
    }
    private var callbacks: [String: [Waiting]] = [:]
    private var attempts: [String: ServerCooldown.Attempt] = [:]

    init(defaults: UserDefaults?, now: @escaping () -> Date = Date.init) {
        self.now = now
        self.cooldown = ServerCooldown(defaults: defaults, now: now)
    }
    init(cooldown: ServerCooldown, now: @escaping () -> Date = Date.init) {
        self.now = now; self.cooldown = cooldown
    }

    func begin(_ request: PollRequest, manual: Bool, automaticList: Bool = false, presenting: Bool = false, completion: @escaping (PollOutcome) -> Void) -> Bool {
        DeliveryHealthMonitor.shared.register(request)
        lock.lock()
        let key = request.subscriptionID.uriRepresentation().absoluteString
        if callbacks[key] != nil {
            callbacks[key]?.append(Waiting(presenting: presenting, completion: completion))
            lock.unlock()
            return false
        }
        let attempt = cooldown.claimAttempt(server: request.baseUrl, manual: manual)
        let limited = attempt == nil
        if limited || (automaticList && !(timing[key] ?? PollTiming()).allowsPoll(now: now(), manual: manual)) {
            lock.unlock()
            // A skipped request is neither success/new data nor another failed attempt.
            if limited { DeliveryHealthMonitor.shared.record(key: key, failure: .rateLimited, attempted: false) }
            completion(PollOutcome(succeeded: false, newMessages: [], failure: limited ? .rateLimited : nil, attempted: false))
            return false
        }
        attempts[key] = attempt
        callbacks[key] = [Waiting(presenting: presenting, completion: completion)]
        lock.unlock()
        return true
    }

    /// Ends a request whose response came after its background wake ended, touching neither the
    /// store nor a shared file (R3 B-4): no save, no alert candidates, no wake-up check. `saved` is
    /// what a first pass already committed. Without a response this is no attempt (no backoff, no
    /// delivery-health failure, R3 S-4); its messages are fetched again by the next poll.
    func finishAfterWakeEnded(_ request: PollRequest, saved: [Message]?) {
        finish(request, outcome: PollOutcome(succeeded: saved != nil, newMessages: saved ?? [], alertMessages: [],
                                             attempted: saved != nil), retryAfter: nil)
    }

    func finish(_ request: PollRequest, outcome: PollOutcome, retryAfter: String?, retryCondition: String? = nil) {
        lock.lock()
        let key = request.subscriptionID.uriRepresentation().absoluteString
        if outcome.attempted {
            var policy = timing[key] ?? PollTiming()
            // The server brake owns 429 pacing. A second topic timer must not outlive probe recovery.
            // Keep the ordinary list minimum, and keep local backoff for non-429 failures.
            policy.record(failure: outcome.failure == .rateLimited ? nil : outcome.failure, retryAfter: nil, now: now())
            timing[key] = policy
        }
        let attempt = attempts.removeValue(forKey: key)
        if outcome.failure == .rateLimited { cooldown.limit(server: request.baseUrl, retryAfter: retryAfter, condition: retryCondition) }
        else if outcome.succeeded, let attempt { cooldown.succeeded(server: request.baseUrl, attempt: attempt) }
        let waiting = callbacks.removeValue(forKey: key) ?? []
        lock.unlock()
        if outcome.attempted { DeliveryHealthMonitor.shared.record(key: key, failure: outcome.failure) }
        var presentationClaimed = false
        for waiter in waiting {
            var result = outcome
            if waiter.presenting {
                if presentationClaimed { result = PollOutcome(succeeded: outcome.succeeded, newMessages: [], failure: outcome.failure,
                                                              attempted: outcome.attempted) }
                else { result = PollOutcome(succeeded: outcome.succeeded, newMessages: outcome.alertMessages ?? outcome.newMessages,
                                            failure: outcome.failure, attempted: outcome.attempted) }
                presentationClaimed = true
            }
            waiter.completion(result)
        }
    }
}
