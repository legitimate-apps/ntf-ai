// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CryptoKit
import Foundation

/// From 1.42: an agent can ask to be told that its message reached this person's devices. `ntf ask`
/// asks for every question and `ntf send --confirm` for one message, with the tag `rcpt` beside
/// `agent`. The first time this device stores such a message it publishes one line to the topic's
/// answers topic, `<topic>-answers`: `delivered:<sequence>:<mark>`, tagged `agent,dlv,re-<sequence>`.
/// It says the message arrived, never that anyone saw it.
///
/// `<topic>-answers` because nothing subscribes to it, so nobody's phone buzzes, and because ntf 0.8
/// and older skip any line there that isn't `reply:<request id>:`.
enum DeliveryConfirmation {
    /// Settings > Notifications. On unless turned off; in the app group, so the extension reads it.
    static let settingKey = "deliveryConfirmations"
    static let answersSuffix = "-answers" // also in ntf (ANSWERS_SUFFIX) and the server's retention
    static let priority = 1
    /// An older message is history, not an arrival. It also bounds the list of what was confirmed.
    static let maxAge: TimeInterval = 24 * 3600
    /// A confirmation counts against the same daily allowance on the server as the person's own
    /// answers (ntfy.sh: 250 a day), and anyone who can write to the topic can ask for one.
    static let hourlyLimit = 30
    static let dailyLimit = 100

    static func isOn(_ defaults: UserDefaults = AgentAck.defaults) -> Bool {
        defaults.object(forKey: settingKey) as? Bool ?? true
    }

    /// Whether `message`, as stored (decrypted on an encrypted topic), asks for a confirmation that
    /// still means something: a device that can't read the message never sees the tag.
    static func isWanted(by message: Message, now: Date = Date()) -> Bool {
        let tags = message.tags ?? []
        guard message.event == "message", tags.contains(where: ProtocolTag.isReceiptRequest),
              tags.contains(where: { $0.lowercased() == ProtocolTag.agent }),
              now.timeIntervalSince1970 - TimeInterval(message.time) < maxAge else { return false }
        return !AgentDeadline(tags: tags, actions: message.actions ?? []).isExpired(now: now)
    }

    static func tags(sequence: String) -> [String] {
        [ProtocolTag.agent, ProtocolTag.delivered, ProtocolTag.reply(to: sequence)]
    }

    static func body(sequence: String, mark: String) -> String { "delivered:\(sequence):\(mark)" }
}

/// Sends the confirmations. One per message and device, whichever of the app and the extension stored
/// it first; tried twice at most and never queued, since one that comes much later tells nobody much.
final class DeliveryConfirmer {
    static let shared = DeliveryConfirmer()
    static let logKey = "deliveryConfirmations.v1"
    static let refusalsKey = "deliveryConfirmationRefusals.v1"
    static let secretKey = "deliveryConfirmationSecret.v1"
    static let retryDelay: TimeInterval = 2
    private static let holdLimit: TimeInterval = 25

    /// Runs one request and reports its HTTP status, or nil when there was no answer.
    typealias Transport = (_ request: URLRequest, _ baseUrl: String, _ done: @escaping (Int?) -> Void) -> Void

    private let defaults: UserDefaults
    private let now: () -> Date
    private let cooldown: ServerCooldown
    private let transport: Transport
    private let hold: (@escaping (@escaping () -> Void) -> Void) -> Void
    private let retry: (@escaping () -> Void) -> Void
    private let lock = NSLock()
    /// Around each round of requests. The extension sets it on a Mac, where it ends its own process
    /// soon after a banner (`NotificationExtensionLifetime`).
    var busy: (started: () -> Void, finished: () -> Void)?

    init(defaults: UserDefaults = AgentAck.defaults, now: @escaping () -> Date = Date.init, cooldown: ServerCooldown = .shared,
         transport: @escaping Transport = DeliveryConfirmer.send,
         hold: @escaping (@escaping (@escaping () -> Void) -> Void) -> Void = DeliveryConfirmer.holdingProcess,
         retry: @escaping (@escaping () -> Void) -> Void = { DispatchQueue.global().asyncAfter(deadline: .now() + DeliveryConfirmer.retryDelay, execute: $0) }) {
        self.defaults = defaults
        self.now = now
        self.cooldown = cooldown
        self.transport = transport
        self.hold = hold
        self.retry = retry
    }

    /// Called right after `messages` were stored. Returns at once: the banner never waits for this.
    func confirm(_ messages: [Message], baseUrl: String, credential: ServerCredential?) {
        guard DeliveryConfirmation.isOn(defaults) else { return }
        let requests = messages.filter { DeliveryConfirmation.isWanted(by: $0, now: now()) }.compactMap { message in
            claim(message, baseUrl: baseUrl).flatMap { request(for: message, mark: $0, baseUrl: baseUrl, credential: credential) }
                .map { (request: $0, topic: message.topic) }
        }
        guard !requests.isEmpty else { return }
        let busy = self.busy
        busy?.started()
        hold { done in
            let group = DispatchGroup()
            for item in requests {
                group.enter()
                self.run(item.request, topicUrl: topicUrl(baseUrl: baseUrl, topic: item.topic), baseUrl: baseUrl, retries: 1) { group.leave() }
            }
            group.notify(queue: .global()) { busy?.finished(); done() }
        }
    }

    private func run(_ request: URLRequest, topicUrl: String, baseUrl: String, retries: Int, done: @escaping () -> Void) {
        transport(request, baseUrl) { status in
            switch status {
            case .some(200..<300):
                done()
            case .none where retries > 0, .some(500...) where retries > 0:
                self.retry { self.run(request, topicUrl: topicUrl, baseUrl: baseUrl, retries: retries - 1, done: done) }
            default:
                // No leave to write there: asking again for every message would only fill the server's log.
                if status == 401 || status == 403 { self.update(Self.refusalsKey) { $0[topicUrl] = self.now().timeIntervalSince1970 } }
                Log.w("DeliveryConfirmer", "Confirmation not sent (HTTP \(status.map(String.init) ?? "none"))")
                done()
            }
        }
    }

    private func request(for message: Message, mark: String, baseUrl: String, credential: ServerCredential?) -> URLRequest? {
        guard let url = URL(string: topicUrl(baseUrl: baseUrl, topic: message.topic + DeliveryConfirmation.answersSuffix)) else { return nil }
        var request = ApiService.shared.newRequest(url: url, baseUrl: baseUrl, user: credential)
        request.httpMethod = "POST"
        request.setValue(String(DeliveryConfirmation.priority), forHTTPHeaderField: "Priority")
        request.setValue(DeliveryConfirmation.tags(sequence: message.sequence).joined(separator: ","), forHTTPHeaderField: "Tags")
        request.setValue("no", forHTTPHeaderField: "Firebase") // nobody subscribes: no push to send
        request.httpBody = Data(DeliveryConfirmation.body(sequence: message.sequence, mark: mark).utf8)
        return request
    }

    /// Takes `message` for this device, once, and returns its mark; nil when it was already confirmed
    /// or may not be now. The app and the extension can both get here for one message within
    /// milliseconds. Both would send the same mark then, so the agent still counts one device.
    private func claim(_ message: Message, baseUrl: String) -> String? {
        let topic = topicUrl(baseUrl: baseUrl, topic: message.topic), key = topic + "/" + message.sequence
        let time = now().timeIntervalSince1970, server = normalizeBaseUrl(baseUrl) + "/"
        guard cooldown.deadline(for: baseUrl, kind: .publish) <= now() else { return nil }
        var refused = false
        update(Self.refusalsKey) { refused = $0[topic] != nil }
        guard !refused else { return nil }
        var claimed = false
        update(Self.logKey) { log in
            let sent = log.filter { $0.key.hasPrefix(server) }.values
            guard log[key] == nil, sent.count < DeliveryConfirmation.dailyLimit,
                  sent.filter({ time - $0 < 3600 }).count < DeliveryConfirmation.hourlyLimit else { return }
            log[key] = time
            claimed = true
        }
        return claimed ? mark(for: key) : nil
    }

    /// Tells one device from another for this one message, so a confirmation sent twice counts once.
    /// Keyed with a secret that stays here and different for every message: it can't be used to follow
    /// a device from one message to the next.
    private func mark(for key: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let secret = defaults.data(forKey: Self.secretKey) ?? {
            let new = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
            defaults.set(new, forKey: Self.secretKey)
            return new
        }()
        return HMAC<SHA256>.authenticationCode(for: Data(key.utf8), using: SymmetricKey(data: secret))
            .prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    /// A time by key in the shared defaults, entries older than a day dropped. Defaults rather than a
    /// locked file, as `DeliveryReceipt` does: iOS may suspend the extension at any moment after its banner.
    private func update(_ name: String, _ change: (inout [String: Double]) -> Void) {
        lock.lock(); defer { lock.unlock() }
        defaults.synchronize()
        let stored = defaults.dictionary(forKey: name) as? [String: Double] ?? [:]
        let cutoff = now().timeIntervalSince1970 - DeliveryConfirmation.maxAge
        var entries = stored.filter { $0.value > cutoff }
        change(&entries)
        guard entries != stored else { return }
        defaults.set(entries, forKey: name)
        defaults.synchronize()
    }

    static func send(_ request: URLRequest, baseUrl: String, done: @escaping (Int?) -> Void) {
        ApiService.shared.runOneShot(request, timeout: 10, baseUrl: baseUrl) { _, response, _ in
            done((response as? HTTPURLResponse)?.statusCode)
        }
    }

    /// Keeps iOS from suspending this process, the app in the background or the extension after its
    /// banner, until `work` calls back or the system wants the time back.
    static func holdingProcess(_ work: @escaping (@escaping () -> Void) -> Void) {
        let finished = DispatchSemaphore(value: 0), lock = NSLock()
        var started = false
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Delivery confirmation") { expired in
            lock.lock()
            let first = !started
            started = true
            lock.unlock()
            guard first else { if expired { finished.signal() }; return }
            work { finished.signal() }
            // Called only once, already expired, when there is no time to be had: then nothing to wait for.
            if !expired { _ = finished.wait(timeout: .now() + holdLimit) }
        }
    }
}
