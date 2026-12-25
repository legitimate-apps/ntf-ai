// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
#if NTFY_NSE_TEST_HOST
@testable import ntfy
#endif
import UserNotifications
import CoreData
import CryptoKit
import os.log

/// Persists incoming messages in Core Data and fetches notification content from the original
/// server when a "poll_request" wakeup is received.
///
/// Note that the app extension does not run as part of the main app, so log messages are not printed in the main Xcode window. To debug,
/// select Debug -> Attach to Process by PID or Name, and select the extension. Don't forget to set a breakpoint, or you're not gonna have a good time.
class NotificationService: UNNotificationServiceExtension {
    private let tag = "NotificationService"
    /// Opened in `didReceive`, which can still be opening it when the deadline closure reads it on
    /// another queue (Thread Sanitizer, 2026-12-07), so both go through `storeLock`.
    private var store: Store? {
        get { storeLock.lock(); defer { storeLock.unlock() }; return openedStore }
        set { storeLock.lock(); defer { storeLock.unlock() }; openedStore = newValue }
    }
    private var openedStore: Store?
    private let storeLock = NSLock()
    /// Nil while the phone hasn't been unlocked since it restarted. A seam, so the test host can exercise
    /// an NSE-first disk migration.
    var makeStore: () -> Store? = { Store.sharedUnlessLocked }
    /// Re-reads a topic when a push can't be ordered by itself (tests answer it without a server).
    var reread: (PollRequest, TimeInterval, Int, @escaping ([Message]?) -> Void) -> Void = { request, timeout, limit, done in
        ApiService.shared.poll(request, timeout: timeout, maxResponseBytes: limit) { messages, _ in done(messages) }
    }
    
    private let attempt = NotificationBestAttempt(UNMutableNotificationContent())
    var bestAttemptContent: UNMutableNotificationContent? {
        get { attempt.content }
        set { if let newValue { attempt.replace(with: newValue) } }
    }
    private var deliveryGate: NotificationDeliveryGate?
    private let presentationLock = NSLock()
    var soundLibrary: TopicSoundLibrary = .shared
    private var processedMessage: (message: Message, soundName: String?)?
    private var presentationMessage: (message: Message, soundName: String?)? {
        get { presentationLock.lock(); defer { presentationLock.unlock() }; return processedMessage }
        set { presentationLock.lock(); defer { presentationLock.unlock() }; processedMessage = newValue }
    }
    
    private var alertIdentity: (message: Message, baseUrl: String)? {
        get { presentationLock.lock(); defer { presentationLock.unlock() }; return processedIdentity }
        set {
            // Capture evidence before asynchronous I/O. Expiry uses only this snapshot, never a
            // queue, shared file lock, or database fetch. Uncertainty deliberately allows delivery.
            let alerted = newValue.map { store?.wasAlerted(message: $0.message, baseUrl: $0.baseUrl) ?? false } ?? false
            let rule = newValue.flatMap { store?.topicAlertRule(baseUrl: $0.baseUrl, topic: $0.message.topic) }
            presentationLock.lock(); defer { presentationLock.unlock() }
            processedIdentity = newValue
            // Only a delivered claim counts as alerted, and this extension marks its own only
            // immediately before its handoff, so the evidence is never our own (review-130c C5).
            // The two reasons latched here are final: a delivery, or the user's mute.
            expiryRule = rule
            expiryIsQuiet = expiryIsQuiet || alerted || rule?.muted == true
        }
    }
    private var quietHours = QuietHours.load()
    private var expiryIsQuiet = false
    private var expiryRule: TopicAlertRule?
    private var loadedMessage: Message?
    private var processedIdentity: (message: Message, baseUrl: String)?
    /// What the reservation taken before the slow steps of a presentation found (review-130d D4).
    enum AlertDecision: Equatable {
        /// This extension alerts the message (reserved, or the claims couldn't be had).
        case ours
        /// The app or an earlier delivery already delivered it: final, and quiet at expiry too.
        case delivered
        /// Another delivery holds a fresh reservation. Provisional: it may still fail and release
        /// it, so the handoff and the expiry both check the claims again before choosing silence.
        case elsewhere
    }
    /// Settled before the slow steps of a presentation. Nil means not claimed.
    private var alertClaim: AlertDecision? {
        get { presentationLock.lock(); defer { presentationLock.unlock() }; return claimedAlert }
        set {
            presentationLock.lock(); defer { presentationLock.unlock() }
            claimedAlert = newValue
            // Only a delivery is evidence for silence; a reservation elsewhere is not (review-130d D4).
            if newValue == .delivered { expiryIsQuiet = true }
        }
    }
    private var claimedAlert: AlertDecision?
    /// This request's delivery token: its reservation and delivered mark in the claims file.
    private var claimToken = UUID().uuidString
    /// One monotonic deadline from entry, shared by every step (review-130 #5).
    private(set) var deadline = ExtensionDeadline()
    /// Tests shorten the self-imposed cutoff.
    var processingBudget: TimeInterval = NotificationServiceTiming.processingBudget
    /// Removes receipts earlier pushes left in Notification Center, never the request being handled
    /// (its identifier is passed). A seam so tests can see it run.
    var sweepReceipts: (_ keeping: String) -> Void = { AgentAck.removeDeliveredReceiptsIfHidden(keeping: $0) }
    var sweepStrangersWakes: (_ topic: String, _ keeping: String) -> Void = { StrangersWake.removeDelivered(topic: $0, keeping: $1) }

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        // On a Mac this process can outlive the banner and receive its taps; pass them to the app.
        // The deadline, the one-shot gate, the fallback and the watchdog come first, before any store
        // work (review-130b #5): a slow store open can't delay the handoff past the system's limit.
        deadline = ExtensionDeadline(budget: processingBudget)
        let due = DispatchTime.now() + processingBudget
        ExtensionHandoffGate.shared.requestStarted()
        self.deliveryGate = NotificationDeliveryGate { output in
            // After this the extension may be suspended at once: work still holding a shared lock
            // finishes first, and none starts after (FINDINGS-D1 Rank 5).
            ExtensionHandoffGate.shared.requestFinished()
            // Release builds expose only presentation metadata, never message or account content.
            os_log("NSE handoff soundRequested=%{public}d interruptionLevel=%{public}ld",
                   log: OSLog(subsystem: Config.bundleIdBase, category: "NotificationPresentation"), type: .info,
                   output.sound == nil ? 0 : 1, output.interruptionLevel.rawValue)
            contentHandler(output)
        }
        presentationMessage = nil
        presentationLock.lock()
        processedIdentity = nil
        expiryRule = nil
        loadedMessage = nil
        expiryIsQuiet = false
        claimToken = UUID().uuidString
        presentationLock.unlock()
        alertClaim = nil
        self.bestAttemptContent = alertingFallback(request)
        // At the deadline, hand off the best attempt ourselves, before iOS cuts the extension off;
        // anything that lands later finds the one-shot gate closed. Due from entry, but started only
        // once the fallback is in place: a deadline that came first handed iOS the empty placeholder,
        // a silent notification with no text (CI on #130, 2026-12-07).
        let gate = deliveryGate
        DispatchQueue.global().asyncAfter(deadline: due) { [weak self] in
            guard let self, self.deliveryGate === gate, gate?.isPending == true else { return }
            Log.w(self.tag, "Deadline reached; delivering the best attempt")
            if let content = self.bestAttemptContent { self.deliver(content, expiring: true) }
        }
        NotificationResponseRelay.installInExtensionIfNeeded()
        NotificationExtensionLifetime.shared.requestStarted()
        DeliveryConfirmer.shared.busy = (NotificationExtensionLifetime.shared.requestStarted, NotificationExtensionLifetime.shared.requestFinished)
        // Receipts earlier pushes left ("Notification state synchronized", a hidden ack, the person's
        // own answer) go now, not only when the app next opens (from 1.39). After the fallback and the
        // deadline are in place, and fire and forget: Notification Center answers on its own queue,
        // nothing here waits for it, it takes none of our locks, and it never touches this request.
        sweepReceipts(request.identifier)
        if self.store == nil { self.store = makeStore() }
        guard store != nil else {
            // Nothing of the topic can be read, but the push itself still alerts, with its mute and
            // quiet hours. The message is stored when the app next opens; the next push asks again.
            Log.w(tag, "Not unlocked since the restart; delivering the push as received")
            deliver(bestAttemptContent ?? fallbackContent(request))
            return
        }
        // The expiry path reads it under the lock; replacing it unlocked could free its `days` while
        // that read copies them (Thread Sanitizer, 2026-12-07).
        let loadedQuietHours = QuietHours.load()
        presentationLock.lock(); quietHours = loadedQuietHours; presentationLock.unlock()

        if let bestAttemptContent = bestAttemptContent {
            let userInfo = bestAttemptContent.userInfo
            guard let message = Message.from(userInfo: userInfo) else {
                Log.w(tag, "Message cannot be parsed from userInfo", userInfo)
                deliver(fallbackContent(request))
                return
            }
            Log.d(
                tag,
                "\(#function) event=\(message.event), topic=\(message.topic), pollId=\(message.pollId ?? "<nil>"), baseUrl=\(userInfo["base_url"] as? String ?? "<nil>")"
            )
            switch message.event {
            case "poll_request":
                handlePollRequest(request, bestAttemptContent, message)
            case "message", "message_clear", "message_delete":
                let baseUrl = userInfo["base_url"]  as? String ?? Config.appBaseUrl // messages only come for the main server
                handleMessage(request, bestAttemptContent, baseUrl, message)
            default:
                Log.w(tag, "Irrelevant message received", message)
                deliver(fallbackContent(request))
            }
        } else {
            deliver(fallbackContent(request))
        }
    }
    
    override func serviceExtensionTimeWillExpire() {
        // Called just before the extension will be terminated by the system.
        // Use this as an opportunity to deliver your "best attempt" at modified content,
        // otherwise the original push payload will be used.

        Log.w(tag, "\(#function): delivering best attempt content")
        if let bestAttemptContent = bestAttemptContent {
            deliver(bestAttemptContent, expiring: true)
        }
    }

    /// The push exactly as received, unless its text is an end-to-end encrypted body: a server that
    /// sends full messages (not poll requests) puts the JWE in the alert, and every early-exit path
    /// would otherwise show that ciphertext on the lock screen.
    /// False once this request was handed to iOS: late callbacks (reconcile, attachment, avatar,
    /// fetch) then stop before any store or presentation work.
    private var isPending: Bool { deliveryGate?.isPending == true }

    private var token: String { presentationLock.lock(); defer { presentationLock.unlock() }; return claimToken }

    /// The best attempt installed at entry, before any store work: the push as received, alerting
    /// by its priority with the default sound (a payload without a sound would otherwise expire
    /// silent). Only evidence downgrades it later: an ack, mute, quiet hours, or a claim showing the
    /// message was already alerted. Critical alerts need a store read, so the entry fallback for a
    /// priority-5 message is time-sensitive until the message is formatted.
    private func alertingFallback(_ request: UNNotificationRequest) -> UNMutableNotificationContent? {
        guard let content = fallbackContent(request).mutableCopy() as? UNMutableNotificationContent else { return nil }
        let message = Message.from(userInfo: content.userInfo)
        if let message, AgentAck.isAck(tags: message.tags) {
            // Silent even if the extension expires before the message is handled (R3 N-2).
            content.sound = nil
            content.interruptionLevel = .passive
            content.relevanceScore = 0
            return content
        }
        var mapped = message ?? Message(id: "", time: 0, event: "message", topic: "")
        // The envelope's priority can be lower than the one sealed inside, so it never quiets the push.
        if TopicEncryption.isEncrypted(mapped.message) { mapped.priority = max(mapped.priority ?? 3, 3) }
        content.configureInterruption(message: mapped, criticalEnabled: false, criticalAuthorized: false)
        // A mute or quiet hours holds even before the store opens: the app keeps a small policy
        // snapshot (hash to topic, mute deadline) for this (review-130c C6). With neither file readable,
        // as after an update from 1.47 or older that hasn't been opened yet, the push alerts.
        let stored = NotificationPolicySnapshot.file.load()
        let quiet: Bool
        if case .unreadable = stored, let locked = LockedPolicy.read() {
            quiet = locked.isQuiet(userInfo: content.userInfo)
        } else {
            quiet = (stored.value ?? NotificationPolicySnapshot()).isQuiet(userInfo: content.userInfo, quietHours: QuietHours.load())
        }
        if quiet {
            content.sound = nil
            content.interruptionLevel = .passive
            content.relevanceScore = 0
        }
        return content
    }

    private func fallbackContent(_ request: UNNotificationRequest) -> UNNotificationContent {
        UNNotificationContent.encryptionSafeFallback(request.content)
    }

    private func deliver(_ content: UNNotificationContent, expiring: Bool = false, quietReady: Bool = false) {
        if !expiring, !quietReady, let store {
            store.quietAlerts.flush { self.deliver(content, quietReady: true) }
            return
        }
        let final = content.mutableCopy() as! UNMutableNotificationContent
        let formatted = presentationMessage
        if let formatted { final.configureInterruption(message: formatted.message, soundName: formatted.soundName) }
        if !expiring, let store { final.applyTopicMute(store: store) }
        let handoff = { (output: UNNotificationContent) -> Bool in
            // iOS gets an immutable snapshot: nothing still running can change what it shows.
            let snapshot = (output.copy() as? UNNotificationContent) ?? output
            guard self.deliveryGate?.deliver(snapshot) == true else {
                Log.w(self.tag, "Ignoring late notification delivery after the content handler already fired")
                return false
            }
            NotificationExtensionLifetime.shared.requestFinished()
            return true
        }
        if expiring {
            store?.quietAlerts.cancelScheduling()
            presentationLock.lock()
            let loaded = loadedMessage
            let rule = expiryRule
            let hours = quietHours
            let alreadyQuiet = expiryIsQuiet
            let identity = processedIdentity
            let token = claimToken
            presentationLock.unlock()
            // The poll placeholder can still be current while we register buttons.
            // Decide on the fetched, decrypted message even in that interval.
            var info = final.userInfo
            if let loaded {
                info = ["event": loaded.event, "priority": Int(loaded.priority ?? 3), "notifLocked": loaded.encryption == .locked]
            }
            if let loaded, formatted == nil {
                final.configureInterruption(message: loaded, criticalEnabled: false, criticalAuthorized: false)
            }
            if let identity {
                info["base_url"] = identity.baseUrl; info["topic"] = identity.message.topic
            }
            var quiet = alreadyQuiet || rule?.isQuiet(info) == true || hours.isQuiet(userInfo: info)
                || AgentAck.isAck(tags: loaded?.tags ?? identity?.message.tags)
            // One ownership protocol with the app (review-130c C5): the claims lock is tried for at
            // most 100 ms. Delivered by another delivery is passive; our reservation, none or a
            // busy lock alerts (marked delivered first when the lock was had). Marked immediately
            // before the handoff below. A reservation seen earlier elsewhere never latched silence,
            // so it is read again here: released or still held, it alerts (review-130d D4).
            if !quiet, let identity, let store,
               store.claimAtExpiry(message: identity.message, baseUrl: identity.baseUrl, token: token) == .alreadyAlerted {
                quiet = true
            }
            if quiet { final.sound = nil; final.interruptionLevel = .passive; final.relevanceScore = 0 }
            _ = handoff(final)
            return
        }
        // Passive content prevents a duplicate banner/sound. Fully removing the Notification Center
        // entry would require Apple's notification-filtering entitlement; empty content is unsafe.
        let passive = {
            let quiet = final.mutableCopy() as! UNMutableNotificationContent
            quiet.sound = nil
            quiet.interruptionLevel = .passive
            quiet.relevanceScore = 0
            _ = handoff(quiet)
        }
        switch alertClaim {
        case .ours?:
            // Ours since the reservation: marked delivered immediately before the handoff, unless
            // another delivery took the reservation over meanwhile; then it alerts, not us (review-130d D4).
            if let identity = alertIdentity, isPending, let store,
               !store.recordPresentation(message: identity.message, baseUrl: identity.baseUrl, by: .nse, token: token,
                                         requireOwnership: true) {
                passive()
                return
            }
            _ = handoff(final)
            return
        case .delivered?:
            passive()
            return
        case .elsewhere?, nil:
            break // Reserve now (waiting briefly for a reservation elsewhere to settle), then hand off.
        }
        guard let identity = alertIdentity, let store else {
            _ = handoff(final)
            return
        }
        let gate = deliveryGate
        store.deliverAlert(message: identity.message, baseUrl: identity.baseUrl, recordBeforeDelivery: true, token: token,
                           stillNeeded: { gate?.isPending == true }, delivery: { finished in
            finished(handoff(final))
        }, suppressed: passive)
    }

    /// Reserves the alert for this request before category registration and the attachment
    /// download (review-130c C5). A reservation is not a delivery: the app's poll sees it as
    /// someone presenting now and stays passive while it is fresh (30 s), and this extension marks
    /// it delivered only immediately before its handoff. Already delivered is passive; reserved by
    /// another delivery is provisional and asked again later (`AlertDecision.elsewhere`). An
    /// unavailable claims file alerts (a rare duplicate beats a lost alert).
    private func claimAlert(then next: @escaping () -> Void) {
        guard let identity = alertIdentity, let store else { next(); return }
        let token = self.token
        DispatchQueue.global(qos: .userInitiated).async {
            guard self.isPending else { return }
            switch store.reserveAlert(message: identity.message, baseUrl: identity.baseUrl, token: token, by: .nse) {
            case .reserved, .unavailable: self.alertClaim = .ours
            case .passive: self.alertClaim = .delivered
            case .reservedElsewhere: self.alertClaim = .elsewhere
            }
            next()
        }
    }
    
    /// The fallback banner when the message can't be stored. Never the raw `content`: for an ack push on an
    /// end-to-end encrypted topic that would be ciphertext.
    private func safeFallback(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent) -> UNNotificationContent {
        if let best = bestAttemptContent, best !== content { return best }
        return fallbackContent(request)
    }

    private func handleMessage(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ baseUrl: String, _ received: Message) {
        if received.event == "message" { alertIdentity = (received, baseUrl) }
        if AgentAck.isAck(tags: received.tags) {
            // Silent from the first moment, so even the expiry fallback makes no sound.
            content.sound = nil
            content.interruptionLevel = .passive
            content.relevanceScore = 0
            bestAttemptContent = content
        }
        // Save notification first so attachment downloads can update persistent state. What comes back
        // is the message as stored: decrypted for an end-to-end encrypted topic (or its "Encrypted
        // message" placeholder), so the banner never shows ciphertext and matches the in-app row.
        guard let result = store?.ingest(pushedMessage: received, baseUrl: baseUrl, topic: received.topic) else {
            Log.w(tag, "Subscription \(topicUrl(baseUrl: baseUrl, topic: received.topic)) unknown")
            deliver(safeFallback(request, content))
            return
        }
        if case .saveFailed = result {
            Log.w(tag, "Store failed to save message for \(topicUrl(baseUrl: baseUrl, topic: received.topic)); delivering safe fallback")
            deliver(safeFallback(request, content))
            return
        }
        if case .reconcile(let poll) = result {
            let placeholder = NotificationHealth.fetchFailureContent(request.content, topic: received.topic, baseUrl: baseUrl, event: received.event)
            bestAttemptContent = placeholder
            // Bound response size inside the NSE's 24 MB Jetsam limit so `?since=all` on a busy
            // cache cannot OOM the extension and fall back to raw APNs ciphertext.
            let nseReconcileMaxBytes = 2 * 1024 * 1024
            reread(poll, deadline.timeout(NotificationServiceTiming.pollTimeout, reserve: 3), nseReconcileMaxBytes) { messages in
                // Handed off already (expiry): no store or presentation work after it.
                guard self.isPending else { return }
                guard let messages else { self.deliver(placeholder); return }
                guard let presentations = (self.store ?? Store.shared).save(notificationsFromMessages: messages, polledWith: poll) else {
                    self.deliver(placeholder)
                    return
                }
                if let latest = presentations.last(where: { $0.sequence == received.sequence }) {
                    if latest.id != received.id {
                        self.alertIdentity = (latest, baseUrl)
                        self.alertClaim = nil
                    }
                    self.handlePresentation(request, content, baseUrl, latest, reconciled: true)
                } else {
                    self.deliverReceipt(request, content, baseUrl, received)
                }
            }
            return
        }
        if case .handled = result {
            deliverReceipt(request, content, baseUrl, received)
            return
        }
        if case .acknowledged(let ack, let questionTitle) = result {
            deliverAcknowledgement(request, content, baseUrl, ack, questionTitle: questionTitle)
            return
        }
        if case .answered = result {
            // The person's own answer, perhaps from their other device: its question already shows
            // it. Dropping the push needs the filtering entitlement, so it is a passive receipt
            // removed right after delivery, and again when the app next runs.
            content.relevanceScore = 0
            deliverSynchronizationReceipt(content, baseUrl, received,
                                          text: AgentAck.answerReceipt(baseUrl: baseUrl, answer: received, log: store?.ackLog ?? .shared))
            let identifier = request.identifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            }
            return
        }
        guard case .stored(let message) = result else {
            // A re-posted copy of an encrypted message this topic already has: it is not stored again.
            // Empty content would NOT hide the banner (that needs the filtering entitlement, which this
            // app doesn't have); iOS would show the server's original alert. Show the neutral
            // "Encrypted message" placeholder instead.
            Log.w(tag, "Replayed encrypted message; not storing it, showing the neutral placeholder")
            deliver(UNNotificationContent.replayedEncryptedMessage(request.content))
            return
        }
        handlePresentation(request, content, baseUrl, message)
    }

    /// A push the store took without a message to show: an agent's ack still says so.
    private func deliverReceipt(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ baseUrl: String, _ received: Message) {
        if case .acknowledged(let ack, let title)? = (store ?? Store.shared).recordedAck(of: received, baseUrl: baseUrl) {
            deliverAcknowledgement(request, content, baseUrl, ack, questionTitle: title)
        } else {
            deliverSynchronizationReceipt(content, baseUrl, received)
        }
    }

    private func deliverSynchronizationReceipt(_ content: UNMutableNotificationContent, _ baseUrl: String, _ received: Message, text: String? = nil) {
        // A custom relay may wrap a control in an alert. Suppressing that alert entirely needs
        // the filtering entitlement; use a passive receipt instead of the original placeholder.
        content.title = AgentAck.receiptTitle
        content.body = text ?? String(localized: "Notification state synchronized")
        content.subtitle = ""
        content.attachments = []
        content.categoryIdentifier = ""
        content.sound = nil
        content.interruptionLevel = .passive
        content.badge = NSNumber(value: Store.shared.totalUnreadCount())
        content.userInfo = received.toUserInfo()
        content.userInfo["base_url"] = baseUrl
        content.userInfo[AgentAck.receiptKey] = AgentAck.synchronizedReceipt
        deliver(content)
    }

    /// An agent's ack (ACK-SPEC). The store already took the question out of Waiting and removed its
    /// banner. This push still has to show something: dropping it needs Apple's filtering
    /// entitlement. So it is a passive, silent receipt with the lowest relevance, whatever priority
    /// the agent sent. With "Show agent confirmations" off it is a neutral receipt that is removed
    /// right after delivery, and again when the app next runs.
    private func deliverAcknowledgement(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ baseUrl: String, _ ack: Message, questionTitle: String?) {
        let shows = AgentAck.showsConfirmations()
        let note = AgentAck.note(fromBody: ack.message)
        let topicName = store?.subscriptionDisplayName(baseUrl: baseUrl, topic: ack.topic) ?? ack.topic
        if shows {
            content.title = questionTitle.flatMap { $0.isEmpty ? nil : $0 } ?? topicName
            content.body = [String(localized: "Agent got it"), note].compactMap { $0 }.joined(separator: "\n")
        } else {
            content.title = AgentAck.receiptTitle
            content.body = String(localized: "Notification state synchronized")
        }
        content.subtitle = ""
        content.attachments = []
        content.categoryIdentifier = ""
        content.sound = nil
        content.interruptionLevel = .passive
        content.relevanceScore = 0
        content.threadIdentifier = topicUrl(baseUrl: baseUrl, topic: ack.topic)
        content.badge = NSNumber(value: Store.shared.totalUnreadCount())
        content.userInfo = ack.toUserInfo()
        content.userInfo["base_url"] = baseUrl
        if !shows { content.userInfo[AgentAck.receiptKey] = AgentAck.synchronizedReceipt }
        deliver(content)
        if !shows {
            // Best effort: the extension may be suspended before this runs. The app sweeps again.
            let identifier = request.identifier
            DispatchQueue.global().asyncAfter(deadline: .now() + 1) {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
            }
        }
    }

    private func handlePresentation(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ baseUrl: String, _ message: Message, reconciled: Bool = false) {
        // The best attempt stays what it is (a poll_request's ready placeholder, or the push as
        // received) until `presentClaimed` has formatted this message (review-130b #5).
        guard isPending else { return }
        presentationLock.lock()
        loadedMessage = message
        presentationLock.unlock()
        // A poll_request claimed its alert before fetching: the row exists now, so mark it. A
        // reservation that was elsewhere then is asked for again.
        if let claim = alertClaim, claim != .elsewhere {
            // Marked delivered at the handoff, not here (review-130c C5).
            DispatchQueue.global(qos: .userInitiated).async { self.presentClaimed(content, baseUrl, message, reconciled: reconciled) }
            return
        }
        claimAlert { self.presentClaimed(content, baseUrl, message, reconciled: reconciled) }
    }

    private func presentClaimed(_ content: UNMutableNotificationContent, _ baseUrl: String, _ message: Message, reconciled: Bool) {
        guard isPending else { return }
        let user = store?.getBasicUser(baseUrl: baseUrl)
        let displayName = store?.subscriptionDisplayName(baseUrl: baseUrl, topic: message.topic)
        let soundName = store?.topicSoundName(baseUrl: baseUrl, topic: message.topic, priority: message.priority, library: soundLibrary)
        content.modify(
            message: message,
            baseUrl: baseUrl,
            displayName: displayName,
            soundName: soundName,
            categoryRegistrationTimeout: NotificationServiceTiming.categoryRegistrationTimeout
        )
        presentationMessage = (message, soundName)
        bestAttemptContent = content
        content.attachImageIfNeeded(
            message: message,
            baseUrl: baseUrl,
            user: user,
            timeout: deadline.timeout(reconciled ? NotificationServiceTiming.reconciliationAttachmentTimeout : NotificationServiceTiming.attachmentTimeout),
            stillNeeded: { [weak self] in self?.isPending == true }
        ) {
            guard self.isPending else { return }
            self.presentAsAgent(content, baseUrl: baseUrl, message: message, reconciled: reconciled)
        }
    }

    /// An agent's message with an `@name` tag shows as a message from that agent (SPEC 6). Its
    /// picture is fetched only where `AgentIdentity.avatarAllowed` says so; any failure, including a
    /// build without the Communication Notifications capability, delivers today's banner.
    private func presentAsAgent(_ content: UNMutableNotificationContent, baseUrl: String, message: Message, reconciled: Bool) {
        guard let name = AgentIdentity.name(tags: message.tags) else { deliver(content); return }
        let conversation = AgentIdentity.conversationIdentifier(topicURL: topicUrl(baseUrl: baseUrl, topic: message.topic), name: name)
        let finish = { (avatar: Data?) in
            guard self.isPending else { return }
            let shown = AgentIdentity.communicationContent(content, name: name, avatar: avatar, conversation: conversation,
                                                           donate: message.encryption != .decrypted,
                                                           hasOwnTitle: message.title?.isEmpty == false)
            self.bestAttemptContent = (shown.mutableCopy() as? UNMutableNotificationContent) ?? content
            self.deliver(shown)
        }
        AgentAvatarStore.shared.avatar(for: message, baseUrl: baseUrl, network: !reconciled) { finish($0) }
    }
    
    private func handlePollRequest(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ pollRequest: Message) {
        // The server's mutable alert omits aps.sound. Every fallback needs an explicit policy.
        content.configureInterruption(message: pollRequest)
        bestAttemptContent = content
        let pollId = pollRequest.pollId ?? pollRequest.id
        let preferredBaseUrl = bestAttemptContent?.userInfo["base_url"] as? String
        guard let subscription = store?.findSubscriptionMatch(
                forPollRequestTopic: pollRequest.topic,
                preferredBaseUrl: preferredBaseUrl
            )
        else {
            Log.w(tag, "Cannot find subscription for poll request topic=\(pollRequest.topic), pollId=\(pollRequest.pollId ?? "<nil>")")
            let fallback = fallbackContent(request).mutableCopy() as! UNMutableNotificationContent
            fallback.configureInterruption(message: pollRequest,
                soundName: soundLibrary.soundName(SoundLevel(priority: pollRequest.priority), topic: nil))
            deliver(fallback)
            return
        }
        
        // Even a failed fetch/expiry must not re-alert a known id. Unknown ids fail open.
        alertIdentity = (Message(id: pollId, time: pollRequest.time, event: "message", topic: subscription.topic), subscription.baseUrl)
        // Install the safe topic-named fallback before anything else, including expiry.
        let placeholder = NotificationHealth.fetchFailureContent(request.content, topic: subscription.topic, baseUrl: subscription.baseUrl)
        placeholder.configureInterruption(message: pollRequest,
            // A server's poll request usually carries no priority; it then sounds like any message.
            soundName: store?.topicSoundName(baseUrl: subscription.baseUrl, topic: subscription.topic,
                                             priority: pollRequest.priority, library: soundLibrary))
        bestAttemptContent = placeholder
        if normalizeBaseUrl(subscription.baseUrl) != normalizeBaseUrl(Config.appBaseUrl) {
            // Maintenance after the fallback is in place and before the claim, which can hand the
            // banner off at once: after a handoff nothing here may take a shared lock (FINDINGS-D1 Rank 5).
            // The original APNs payload carries the bridge marker. The fallback may omit it.
            // Under the gate: the deadline's or the expiry's handoff can come meanwhile (R3 S-1).
            ExtensionHandoffGate.shared.perform {
                SelfHostedWakeCheck.shared.recordWake(hash: pollRequest.topic, userInfo: request.content.userInfo)
            }
            // Someone who lives on banners may never open the app: renew (never replace) the
            // bridge's registration, at most hourly and only when a week old. Its reply is recorded
            // only while a banner is still being prepared.
            NtfyShBridge.shared.renewFromExtensionIfStale(gate: .shared)
        }
        // Claim the alert by message id before fetching: if the fallback is what shows (fetch
        // failure or expiry), a later ~poll that loads the message stays quiet; if the app already
        // alerted it, this push is passive.
        claimAlert {
            self.fetchPolled(request, content, pollRequest, pollId: pollId, subscription: subscription, placeholder: placeholder)
        }
    }

    /// The single-message read behind a poll_request; a seam so tests can answer without a server.
    var fetchSingleMessage: (_ baseUrl: String, _ topic: String, _ id: String, _ user: ServerCredential?, _ timeout: TimeInterval,
                             _ done: @escaping (Message?, Error?) -> Void) -> (() -> Void)? = { baseUrl, topic, id, user, timeout, done in
        ApiService.shared.poll(baseUrl: baseUrl, topic: topic, messageId: id, user: user, timeout: timeout, completionHandler: done)
    }

    private func fetchPolled(_ request: UNNotificationRequest, _ content: UNMutableNotificationContent, _ pollRequest: Message,
                             pollId: String, subscription: (baseUrl: String, topic: String), placeholder: UNMutableNotificationContent) {
        let user = store?.getBasicUser(baseUrl: subscription.baseUrl)
        // A wake-up can beat the server's own cache write, so "not stored yet" is asked again
        // (SingleMessagePoll) unless the wake is old; a real error still fails at once.
        let age = pollRequest.time > 0 ? Date().timeIntervalSince1970 - TimeInterval(pollRequest.time) : nil
        let pollDeadline = min(deadline.clock() + NotificationServiceTiming.pollTimeout, deadline.end - 2)
        SingleMessagePoll.run(deadline: pollDeadline, delays: SingleMessagePoll.delays(messageAge: age), clock: deadline.clock, fetch: { timeout, done in
            self.fetchSingleMessage(subscription.baseUrl, subscription.topic, pollId, user, timeout, done)
        }) { message, error, attempts in
            guard self.isPending else { return }
            guard let message = message else {
                Log.w(self.tag, "Error fetching poll request message topic=\(pollRequest.topic), pollId=\(pollId), attempts=\(attempts), subscription=\(topicUrl(baseUrl: subscription.baseUrl, topic: subscription.topic))", error)
                // The app may already hold it (its own poll after a publish, as in the setup test
                // with the app open): show that rather than "Open the app to load it". A refused
                // sign-in still says so: the user has to fix it for every later message.
                let failure = PollFailure.classify(error)
                if failure != .unauthorized, let stored = self.store?.storedPresentation(baseUrl: subscription.baseUrl, topic: subscription.topic, id: pollId) {
                    self.handlePresentation(request, content, subscription.baseUrl, stored)
                    return
                }
                let missing = error is PollMissingResult ? shortUrl(url: normalizeBaseUrl(subscription.baseUrl)) : nil
                let fallback = NotificationHealth.fetchFailureContent(placeholder, topic: subscription.topic,
                                                                      failure: failure, missingOn: missing)
                if let missing, StrangersWake.isLikely(baseUrl: subscription.baseUrl) {
                    StrangersWake.apply(to: fallback, server: missing)
                    self.sweepStrangersWakes(subscription.topic, request.identifier)
                }
                self.deliver(fallback)
                return
            }
            StrangersWake.noteServerKeepsMessages(subscription.baseUrl)
            self.handleMessage(request, content, subscription.baseUrl, message)
        }
    }
}
