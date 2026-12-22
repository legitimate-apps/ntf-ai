// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import UserNotifications
import CryptoKit

enum NotificationServiceTiming {
    static let processingBudget: TimeInterval = 25
    static let pollTimeout: TimeInterval = 8
    static let categoryRegistrationTimeout: TimeInterval = 2
    static let attachmentTimeout: TimeInterval = 8
    static let reconciliationAttachmentTimeout: TimeInterval = 6
    /// An agent's picture (SPEC 6), after the attachment. A reconciled delivery has already spent a
    /// second poll, so it uses a cached picture or the monogram and makes no request.
    static let avatarTimeout: TimeInterval = 3
    /// The NSE is publisher-triggered and cannot expose progress or cancellation. Five MiB needs
    /// roughly 5.25 Mbps to complete inside the eight-second attachment window, while larger files
    /// remain available for an explicit in-app download.
    static let attachmentSizeCeiling: Int64 = 5 * 1024 * 1024

    static var worstCaseDuration: TimeInterval {
        max(pollTimeout + categoryRegistrationTimeout + attachmentTimeout + avatarTimeout,
            2 * pollTimeout + categoryRegistrationTimeout + reconciliationAttachmentTimeout)
    }
}

/// A single-message poll that answered 200 with no message: not stored on the server yet.
struct PollEmptyResult: Error, Equatable {}

/// Every read answered "no such message" until the retries ran out: the server no longer has it,
/// or never kept it (`Cache: no`, caching off, past its retention).
struct PollMissingResult: Error, Equatable {}

/// Fetches the message a poll_request names, asking again while the server answers "not stored
/// yet". ntfy.sh writes its message cache in batches, so for about 0.6 to 1.9 s after a publish its
/// `?poll=1&id=` answers 200 with an empty body, and the bridge's wake-up often lands inside that
/// window (device repro 2026-11-21: 2 of 11 showed the fallback). Any server with batched cache
/// writes can do the same. "Too many requests" is asked again too: everyone on one network shares
/// that limit, and a place frees up every few seconds (Test iPhone, 2026-12-21: an alert said "Open the
/// app to load it" within 0.3 s). Other errors (network, HTTP status, a timeout) are not retried.
///
/// Everything happens before `deadline`, a point on `clock` (monotonic uptime): a retry that
/// dequeues too late doesn't start, an answer after it is dropped, and at the cutoff the read in
/// flight is cancelled and the completion runs (once) with a timeout.
enum SingleMessagePoll {
    static let emptyRetryDelays: [TimeInterval] = [0.4, 0.8, 1.6, 3.2]
    static let limitedRetryDelays: [TimeInterval] = [2, 4]
    /// A wake-up for a message older than this isn't racing the server's cache write: one read.
    static let oldWakeAge: TimeInterval = 60
    /// This many empty answers in a row settle it when time runs out before the last read: a server
    /// that takes half a second an answer never gets to the fifth, and by then more than four
    /// seconds have passed since the wake-up.
    static let conclusiveEmptyAnswers = 4
    /// Least time worth starting a read with.
    static let minimumRead: TimeInterval = 0.5
    /// Starts a read with the given timeout; returns a way to cancel it.
    typealias Fetch = (_ timeout: TimeInterval, _ completion: @escaping (Message?, Error?) -> Void) -> (() -> Void)?
    typealias Schedule = (TimeInterval, @escaping () -> Void) -> Void

    static func delays(messageAge: TimeInterval?) -> [TimeInterval] {
        guard let messageAge, messageAge > oldWakeAge else { return emptyRetryDelays }
        return []
    }

    /// How long to wait after a 429, or nil to give up: the server's own Retry-After counts when it's longer.
    static func limitedDelay(_ error: Error?, tries: Int, now: Date = Date()) -> TimeInterval? {
        guard tries < limitedRetryDelays.count, let http = error as? PollHTTPError, http.status == 429 else { return nil }
        let own = limitedRetryDelays[tries]
        switch RetryDirective.parse(condition: http.retryCondition, retryAfter: http.retryAfter, now: now) {
        case .time(let delay): return max(own, delay)
        case .stateChange, .requestChange: return nil
        case nil: return max(own, PollTiming.retryDelay(http.retryAfter, now: now) ?? 0)
        }
    }

    static func run(deadline: TimeInterval,
                    delays: [TimeInterval] = emptyRetryDelays,
                    clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                    schedule: @escaping Schedule = { delay, work in DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work) },
                    cutoff: Schedule? = nil,
                    fetch: @escaping Fetch,
                    completion: @escaping (_ message: Message?, _ error: Error?, _ attempts: Int) -> Void) {
        // Recursive: a read starts under the lock (so the cutoff can't fire between the last check
        // and the start, review-130b #5), and a fetch may answer synchronously.
        let lock = NSRecursiveLock()
        var done = false
        var cancel: (() -> Void)?
        var attempts = 0
        var limited = 0
        var empties = 0
        func outOfTime(_ otherwise: Error) -> Error {
            lock.lock(); defer { lock.unlock() }
            return empties >= conclusiveEmptyAnswers ? PollMissingResult() : otherwise
        }
        func complete(_ message: Message?, _ error: Error?) {
            lock.lock()
            guard !done else { lock.unlock(); return }
            done = true
            let pending = message == nil ? cancel : nil
            cancel = nil
            let count = attempts
            lock.unlock()
            pending?()
            completion(message, error, count)
        }
        (cutoff ?? schedule)(max(0, deadline - clock())) { complete(nil, outOfTime(URLError(.timedOut))) }
        func attempt(_ index: Int) {
            let remaining = deadline - clock()
            guard remaining >= minimumRead else { complete(nil, index == 0 ? URLError(.timedOut) : outOfTime(PollEmptyResult())); return }
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return }
            let left = deadline - clock()
            guard left >= minimumRead else { complete(nil, index == 0 ? URLError(.timedOut) : outOfTime(PollEmptyResult())); return }
            attempts += 1
            let handle = fetch(left) { message, error in
                guard clock() <= deadline else { complete(nil, outOfTime(URLError(.timedOut))); return }
                if let message { complete(message, nil); return }
                if let wait = limitedDelay(error, tries: limited), clock() + wait + minimumRead <= deadline {
                    limited += 1
                    schedule(wait) { attempt(index) }
                    return
                }
                guard error is PollEmptyResult else {
                    let ranOut = (error as? URLError)?.code == .timedOut
                    complete(nil, ranOut ? outOfTime(URLError(.timedOut)) : error)
                    return
                }
                lock.lock(); empties += 1; lock.unlock()
                guard index < delays.count else { complete(nil, PollMissingResult()); return }
                // Leave time for the next answer, or give up with an inconclusive empty read.
                guard clock() + delays[index] + minimumRead <= deadline else { complete(nil, outOfTime(PollEmptyResult())); return }
                schedule(delays[index]) { attempt(index + 1) }
            }
            if done { handle?(); return }
            cancel = handle
        }
        attempt(0)
    }
}

/// The extension's one clock: a monotonic deadline from entry that every step shares.
struct ExtensionDeadline {
    let start: TimeInterval
    let end: TimeInterval
    let clock: () -> TimeInterval

    init(budget: TimeInterval = NotificationServiceTiming.processingBudget,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
        start = clock()
        end = start + budget
    }

    var remaining: TimeInterval { end - clock() }

    /// `preferred`, or less so `reserve` seconds stay for what follows; never below the minimum read.
    func timeout(_ preferred: TimeInterval, reserve: TimeInterval = 1) -> TimeInterval {
        max(SingleMessagePoll.minimumRead, min(preferred, remaining - reserve))
    }
}

final class NotificationDeliveryGate {
    private let handler: (UNNotificationContent) -> Void
    private let lock = NSLock()
    private var hasDelivered = false

    var isPending: Bool { lock.lock(); defer { lock.unlock() }; return !hasDelivered }

    init(handler: @escaping (UNNotificationContent) -> Void) {
        self.handler = handler
    }

    @discardableResult
    func deliver(_ content: UNNotificationContent) -> Bool {
        lock.lock()
        guard !hasDelivered else {
            lock.unlock()
            return false
        }
        hasDelivered = true
        lock.unlock()
        handler(content)
        return true
    }
}

func notificationServiceAttachmentDownloadLimit(configuredMaxSize: Int64?) -> Int64 {
    min(
        configuredMaxSize ?? NotificationServiceTiming.attachmentSizeCeiling,
        NotificationServiceTiming.attachmentSizeCeiling
    )
}

extension UNNotificationContent {
    /// What the extension shows when it exits before processing a push (unknown topic, timeout,
    /// decode failure). If the text is an end-to-end encrypted body, show the plain locked
    /// placeholder and nothing else the server supplied: no ciphertext, and no title, subtitle or
    /// attachment that an outsider could pair with a genuine-looking "Encrypted message".
    /// Encoded transport bodies use the same normalization as JSON and direct push ingestion.
    /// Anything else is shown exactly as received.
    static func encryptionSafeFallback(_ content: UNNotificationContent) -> UNNotificationContent {
        var fallback = content
        if let encoding = content.userInfo["encoding"] as? String, !encoding.isEmpty,
           let safe = content.mutableCopy() as? UNMutableNotificationContent {
            safe.body = Message.normalizedDisplayBody(content.userInfo["message"] as? String ?? content.body,
                                                      encoding: encoding)
            fallback = safe
        }
        guard TopicEncryption.isEncrypted(fallback.body) || TopicEncryption.isEncrypted(fallback.title)
                || TopicEncryption.isEncrypted(fallback.subtitle) else {
            return fallback
        }
        return replayedEncryptedMessage(fallback)
    }

    /// What the extension shows for a replayed encrypted message (already stored, so not stored
    /// again). The app has no notification-filtering entitlement, so handing back empty content would
    /// make iOS show the original alert: whatever title the server sent, with ciphertext as the body.
    /// Instead it shows the neutral placeholder and nothing the server supplied.
    static func replayedEncryptedMessage(_ content: UNNotificationContent) -> UNNotificationContent {
        guard let safe = content.mutableCopy() as? UNMutableNotificationContent else {
            return UNNotificationContent()
        }
        safe.title = ""
        safe.subtitle = ""
        safe.body = TopicEncryption.lockedPlaceholder
        safe.attachments = []
        safe.categoryIdentifier = ""
        return safe
    }
}

extension UNMutableNotificationContent {
    func modify(
        message: Message,
        baseUrl: String,
        displayName: String? = nil,
        soundName: String? = nil,
        categoryRegistrationTimeout: TimeInterval = 3
    ) {
        // Body and title.
        // Always overwrite the body once we've processed the message — even when it
        // has no text (title-only / attachment-only). Otherwise the incoming push
        // placeholder ("New message") leaks through on the success path for any
        // message without a `message` field (ntfy iOS #1080).
        let localizedBody = Message.localizedBody(message.message, contentType: message.contentType)
        self.body = message.contentType == "text/markdown"
            ? MarkdownDocument.plainText(localizedBody)
            : localizedBody
        
        // Set notification title to the subscription's display name (which is its custom name, if the
        // user renamed it) and fall back to the short URL. The title is always set by the server, but
        // it may be empty — and titleless messages are the common case, so without this a renamed
        // subscription's notifications would keep showing the raw topic URL even though the
        // subscription list and notification header show the custom name.
        if let title = message.title, title != "" {
            self.title = title
        } else {
            let customTitle = displayName?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.title = (customTitle?.isEmpty == false)
                ? customTitle!
                : topicShortUrl(baseUrl: baseUrl, topic: message.topic)
        }
        
        // A plaintext message on a topic with an end-to-end password may not come from the sender.
        // Always overwrite `subtitle` so an unauthenticated outer `aps.alert.subtitle` never survives.
        self.subtitle = message.encryption == .unencrypted ? TopicEncryption.unencryptedMarker : ""

        // Emojify title or message
        let emojiTags = parseEmojiTags(message.tags)
        if !emojiTags.isEmpty {
            if let title = message.title, title != "" {
                self.title = emojiTags.joined(separator: "") + " " + self.title
            } else {
                self.body = emojiTags.joined(separator: "") + " " + self.body
            }
        }
        
        // HTTP buttons authenticate without opening the app on iPhone and iPad.
        configureNotificationActions(message: message, timeout: categoryRegistrationTimeout)
        
        // Group by topic, and only elevate priority 5 alerts to critical when the user opted in
        // and iOS has granted critical alert permission.
        self.threadIdentifier = topicUrl(baseUrl: baseUrl, topic: message.topic)
        applyAgentThread(message: message, baseUrl: baseUrl)
        
        configureInterruption(message: message, soundName: soundName)

        self.userInfo = message.toUserInfo()
        self.userInfo["base_url"] = baseUrl

        applyTopicMute(baseUrl: baseUrl, topic: message.topic)

        // Carry the unread total on the badge (ntfy#1462). Both delivery paths — the notification
        // service extension and the app's own background poll — persist the message before calling
        // us, so this count already includes it. Setting it on the content is the only thing that
        // can move the app icon while the app itself never runs; the app corrects the badge back
        // down from `AppDelegate.startBadgeSync` as soon as the user reads anything.
        self.badge = NSNumber(value: Store.shared.totalUnreadCount())

    }

    func configureInterruption(message: Message, soundName: String? = nil,
                               criticalEnabled: Bool? = nil, criticalAuthorized: Bool? = nil) {
        // Map priorities to interruption level (light up screen, ...) and relevance (order)
        switch message.priority {
        case 1:
            self.sound = .default
            self.interruptionLevel = .passive
            self.relevanceScore = 0
        case 2:
            self.sound = .default
            self.interruptionLevel = .passive
            self.relevanceScore = 0.25
        case 4:
            self.sound = .default
            self.interruptionLevel = .timeSensitive
            self.relevanceScore = 0.75
        case 5:
            if (criticalEnabled ?? Store.shared.getCriticalAlertsEnabled()) && (criticalAuthorized ?? Store.getCriticalAlertsAuthorized()) {
                self.sound = .defaultCritical
                self.interruptionLevel = .critical
            } else {
                self.sound = .default
                self.interruptionLevel = .timeSensitive
            }
            self.relevanceScore = 1
        default:
            self.sound = .default
            self.interruptionLevel = .active
            self.relevanceScore = 0.5
        }
        
        // Passive priority mapping stays intact. Critical alerts retain the system critical sound.
        if let soundName, self.interruptionLevel != .critical {
            self.sound = UNNotificationSound(named: UNNotificationSoundName(rawValue: soundName))
        }

        if message.isUpdate {
            self.sound = nil
            self.interruptionLevel = .passive
        }
        // An agent's ack never alerts, whatever priority it was sent at (ACK-SPEC), and neither does
        // the person's own answer (`re-<seq>`) arriving on another device (SPEC 7).
        // An invitation (1.40) to a topic dismissed before, or already joined, arrives quietly.
        if let invite = TopicInvite.detect(in: message.actions ?? [])?.invite,
           TopicInviteMemory.shared.isDismissed(invite)
            || Store.shared.getSubscription(baseUrl: invite.serverKey, topic: invite.topic) != nil {
            self.sound = nil
            self.interruptionLevel = .passive
        }
        if AgentAck.isAck(tags: message.tags) || message.tags?.contains(where: ProtocolTag.isReply) == true {
            self.sound = nil
            self.interruptionLevel = .passive
            self.relevanceScore = 0
        }
    }

    func attachImageIfNeeded(
        message: Message,
        baseUrl: String,
        user: BasicUser?,
        credentialStore: CredentialStoring = KeychainCredentialStore.shared,
        session: URLSession? = nil,
        timeout: TimeInterval = 20,
        stillNeeded: @escaping () -> Bool = { true },
        completionHandler: @escaping () -> Void
    ) {
        guard let attachment = message.attachment else {
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }
        guard attachment.isImageAttachment(), let url = URL(string: attachment.url) else {
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }

        if let localFileUrl = AttachmentFileStore.existingLocalFileUrl(
            notificationID: message.id,
            remoteUrl: url,
            attachment: attachment,
            mimeType: attachment.type
        ) {
            DispatchQueue.main.async {
                let didAttachImage = self.attachLocalImage(from: localFileUrl)
                self.completeAttachmentHandling(message: message, didAttachImage: didAttachImage, completionHandler: completionHandler)
            }
            return
        }

        // Honor Settings -> "Download attachments" before touching the network. Reusing an already
        // downloaded file above is deliberately not gated — it costs no traffic, and the setting is
        // about fetching. When we skip, completeAttachmentHandling still appends the name/size summary,
        // so the attachment is announced rather than silently dropped.
        guard Store.shared.shouldAutoDownloadAttachment(attachment) else {
            Log.d("NotificationContent", "Skipping attachment auto-download per user preference", message.id)
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }

        // The delivery (the extension's request, or the app's background wake) already ended: no
        // download starts for it (review-130d D3). The summary still names the attachment.
        guard stillNeeded() else {
            completeAttachmentHandling(message: message, didAttachImage: false, completionHandler: completionHandler)
            return
        }

        // Tests may inject a recording session to prove whether policy starts a request at all.
        // Production uses the shared bounded downloader below, which cancels as bytes arrive and
        // verifies the final file size even when neither the payload nor HTTP response declared it.
        if let session {
            let request = AttachmentFileStore.makeRequest(
                remoteUrl: url,
                baseUrl: baseUrl,
                authorizationHeader: user?.toHeader(),
                credentialStore: credentialStore
            )
            session.downloadTask(with: request) { _, _, _ in
                self.completeAttachmentHandling(
                    message: message,
                    didAttachImage: false,
                    completionHandler: completionHandler
                )
            }.resume()
            return
        }

        let configuredMaxSize = Store.shared.resolvedAttachmentAutoDownloadMaxSize()
        let maxSize = notificationServiceAttachmentDownloadLimit(configuredMaxSize: configuredMaxSize)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout

        Task {
            do {
                let downloaded = try await AttachmentFileStore.download(
                    notificationID: message.id,
                    remoteUrl: url,
                    attachment: attachment,
                    baseUrl: baseUrl,
                    authorizationHeader: user?.toHeader(),
                    credentialStore: credentialStore,
                    maxSize: maxSize,
                    configuration: configuration
                )
                // The extension may have handed off meanwhile: then it writes nothing to the shared
                // store (review-130c C6); the app downloads the attachment again when it needs it.
                // Never unlink the deterministic path here (another process may already reference it),
                // and always invoke completionHandler so callers' DispatchGroups balance cleanly.
                guard stillNeeded() else {
                    Log.d("NotificationContent", "Attachment arrived after the handoff; not recording it")
                    completionHandler()
                    return
                }
                Store.shared.completeAttachmentDownload(
                    notificationID: message.id,
                    localPath: downloaded.localFileUrl.path,
                    resolvedType: downloaded.mimeType,
                    resolvedSize: downloaded.size
                )
                DispatchQueue.main.async {
                    let didAttachImage = self.attachLocalImage(from: downloaded.localFileUrl)
                    self.completeAttachmentHandling(
                        message: message,
                        didAttachImage: didAttachImage,
                        completionHandler: completionHandler
                    )
                }
            } catch {
                Log.w("NotificationContent", "Attachment download failed or exceeded its limit", error)
                self.completeAttachmentHandling(
                    message: message,
                    didAttachImage: false,
                    completionHandler: completionHandler
                )
            }
        }
    }

    func attachLocalImage(from localFileUrl: URL) -> Bool {
        // Validation moves the supplied file into the system's attachment store. Keep the
        // message's persisted image and give each delivery its own disposable copy instead.
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("notification-attachments", isDirectory: true)
        let temporaryUrl = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(localFileUrl.pathExtension)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            // Failed/canceled deliveries may leave a copy behind. Our notifications deliver
            // immediately, so a day preserves in-flight validation while bounding old leftovers.
            let cutoff = Date().addingTimeInterval(-86_400)
            for url in (try? files.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? [] {
                if let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                   values.isRegularFile == true, let modified = values.contentModificationDate, modified < cutoff {
                    try? files.removeItem(at: url)
                }
            }
            try files.copyItem(at: localFileUrl, to: temporaryUrl)
            // copyItem preserves an old image's timestamp; age leftovers from this delivery.
            try files.setAttributes([.modificationDate: Date()], ofItemAtPath: temporaryUrl.path)
            let notificationAttachment = try UNNotificationAttachment(identifier: "attachment", url: temporaryUrl)
            attachments = attachments + [notificationAttachment]
            // Leave the copy until system validation, which may happen after the NSE returns.
            return true
        } catch {
            try? files.removeItem(at: temporaryUrl)
            Log.w("NotificationContent", "Failed to attach local image", error)
            return false
        }
    }

    private func configureNotificationActions(message: Message, timeout: TimeInterval) {
        let userActions = Self.bannerActions(message.actions ?? [])
        let actions = Self.notificationActions(for: userActions, from: message.actions ?? [])

        let categoryId = UNMutableNotificationContent.actionCategoryIdentifier(for: userActions, from: message.actions ?? [])
        let identifier = categoryId.isEmpty ? UNMutableNotificationContent.categoryPrefix + "dismiss" : categoryId
        self.categoryIdentifier = identifier

        let category = UNNotificationCategory(identifier: identifier, actions: Array(actions), intentIdentifiers: [], options: [.customDismissAction])
        UNMutableNotificationContent.registerCategorySynchronously(category, timeout: timeout)
    }

    /// A stable, cross-process notification-category identifier for a message's action set.
    ///
    /// The old code hard-coded a single global `"ntfyActions"` category and rewrote it for
    /// *every* notification, so two notifications delivered close together with different
    /// buttons clobbered each other's category — and a message could end up showing the
    /// wrong (or no) banner actions. Deriving the id from the action set instead means
    /// notifications with the same buttons share a category and ones with different buttons
    /// get distinct categories, so they can no longer overwrite each other.
    ///
    /// The hash is SHA-256 (not Swift's `Hasher`, which is seeded per-process) precisely
    /// because the main app and the Notification Service Extension are separate processes
    /// that must agree on the id for an identical action set. Only the fields that shape the
    /// rendered banner buttons: identifier, title and options, in order, capped at the
    /// same 4 iOS renders, feed the hash. Old delivered categories remain until pruned.
    /// Returns `""` when there are no actions.
    /// Namespace for the categories this app registers, so pruning can tell ours apart
    /// from any category registered elsewhere.
    static let categoryPrefix = "ntfyActions."

    /// A typed question's `ask-v2` link is for the app's question page, not a banner button: the
    /// banner keeps the question's other buttons and reply link, which still answer (SPEC 4). A link
    /// this build can't render stays, as older builds show it. A `view` link the app never opens
    /// (`AppLink`) gets no button; another app's link gets one and asks when pressed (1.45).
    static func bannerActions(_ actions: [Action]) -> [Action] {
        let openable = actions.filter(AppLink.offers)
        // An invitation (topic-v1, 1.40): its Join and Dismiss are the banner; the link is for the app.
        if let invite = TopicInvite.detect(in: openable) { return openable.filter { $0.id != invite.carrier } }
        guard case .native(_, let carrier) = AskSchema.detect(in: openable) else { return openable }
        return openable.filter { $0.id != carrier }
    }

    /// - Parameter message: all of the message's actions, when `actions` is the banner's cut of them.
    static func notificationActions(for actions: [Action], from message: [Action]? = nil,
                                    onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
                                    withoutUnlock: Bool = LockScreenButtons.enabled()) -> [UNNotificationAction] {
        actions.prefix(4).map {
            if BannerReply.destination(for: $0) != nil {
                let options: UNNotificationActionOptions = onMac ? [.foreground] : [.authenticationRequired]
                return UNTextInputNotificationAction(identifier: $0.id, title: $0.label, options: options,
                    textInputButtonTitle: NSLocalizedString("Send", comment: "Submit a notification reply"),
                    textInputPlaceholder: $0.label)
            }
            // An invitation's Join (1.40) opens the app: it may need the Add sheet to sign in.
            let opensApp = TopicInvite.answerButton($0, in: message ?? actions) == .join
            let options: UNNotificationActionOptions = $0.action == "http" && !opensApp
                ? httpOptions(onMac: onMac, withoutUnlock: withoutUnlock)
                : [.foreground]
            return UNNotificationAction(identifier: $0.id, title: $0.label, options: options)
        }
    }

    /// An `http` button sends its request the moment it is pressed, and that can't be taken back: an
    /// agent's Approve, a door opener. From 1.39 every one is `.destructive`, Apple's mark for an
    /// action that changes something irrevocably. Apple Watch Double Tap (Series 9, Ultra 2 and later)
    /// invokes a notification's first nondestructive action ("Adding actions to notifications on
    /// watchOS"), and ntf sends Approve first, so before this a pinch could approve. Now it never
    /// fires an http button; a reply box or a link, if the message has one, is what it opens.
    /// On iPhone the button runs in the background and, locked, iOS asks for Face ID or the passcode
    /// first unless the person turned on Settings, "Use buttons without unlocking". A Mac opens the
    /// app to run it, and marks it the same way so it reads the same there.
    static func httpOptions(onMac: Bool = false, withoutUnlock: Bool) -> UNNotificationActionOptions {
        if onMac { return [.foreground, .destructive] }
        return withoutUnlock ? [.destructive] : [.authenticationRequired, .destructive]
    }

    static func actionCategoryIdentifier(for actions: [Action], from message: [Action]? = nil,
                                         onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac,
                                         withoutUnlock: Bool = LockScreenButtons.enabled()) -> String {
        let capped = actions.prefix(4)
        guard !capped.isEmpty else { return "" }
        // Delimit fields/records with control chars that can't appear in button text so
        // e.g. [("a","bc")] and [("ab","c")] hash to different categories.
        let canonical = notificationActions(for: Array(capped), from: message, onMac: onMac, withoutUnlock: withoutUnlock)
            .map { action in
                let base = "\(action.identifier)\u{1f}\(action.title)\u{1f}\(action.options.rawValue)"
                guard let text = action as? UNTextInputNotificationAction else { return base }
                return base + "\u{1f}text\u{1f}\(text.textInputButtonTitle)\u{1f}\(text.textInputPlaceholder)"
            }
            .joined(separator: "\u{1e}")
        let digest = SHA256.hash(data: Data(canonical.utf8))
        let hex = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return categoryPrefix + hex
    }

    /// Registers `category` with the notification center *additively* — preserving every
    /// other already-registered category — and, when called off the main thread, does not
    /// return until the write has been read back. That closes the original race: the NSE
    /// used to call its `contentHandler` (delivering the banner) before the async category
    /// write landed, so the buttons were often missing on first delivery.
    ///
    /// `setNotificationCategories` has no completion handler, so registration is confirmed
    /// with a follow-up `getNotificationCategories` read-back. The wait is bounded by
    /// `timeout` so a wedged notification center can never hang notification delivery, and
    /// it is skipped on the main thread (where blocking could deadlock if the center's
    /// completion also targeted main) — every real caller (`NSE.handleMessage`, the app's
    /// background-poll path) runs this off-main.
    static func registerCategorySynchronously(_ category: UNNotificationCategory,
                                              center: UNUserNotificationCenter = .current(),
                                              timeout: TimeInterval = 3) {
        let sem = DispatchSemaphore(value: 0)
        writeCategories(adding: category, center: center) { sem.signal() }
        guard !Thread.isMainThread else { return }
        _ = sem.wait(timeout: .now() + timeout)
    }

    /// Every category write in this process, one at a time. Settings' lock-screen toggle passes no
    /// category and only rewrites what is registered.
    private static let categoryWrites = DispatchQueue(label: "ntfy.notificationCategoryWrites")
    /// Keep recently registered categories alive long enough for an in-flight delivery (attachment
    /// download, avatar fetch, quiet-alert flush) to hand off to iOS before garbage collection.
    static let inFlightCategoryGrace: TimeInterval = 60
    private static let maxRecentCategories = 32
    private static let recentCategoriesFile = SharedStateFile<[String: Date]>(name: "recent-notification-categories.v1.json")

    private static func recordAndReadRecentCategories(adding identifier: String?, now: Date = Date()) -> Set<String> {
        let cutoff = now.addingTimeInterval(-inFlightCategoryGrace)
        return recentCategoriesFile.update { stored in
            var map = (stored ?? [:]).filter { $0.value >= cutoff }
            if let identifier, identifier.hasPrefix(categoryPrefix) {
                map[identifier] = now
            }
            if map.count > maxRecentCategories {
                let oldest = map.sorted { $0.value < $1.value }.prefix(map.count - maxRecentCategories)
                oldest.forEach { map.removeValue(forKey: $0.key) }
            }
            let changed = map != (stored ?? [:])
            stored = map.isEmpty ? nil : map
            return (changed, Set(map.keys))
        } ?? Set(identifier.map { [$0] } ?? [])
    }

    static func writeCategories(adding category: UNNotificationCategory?, center: UNUserNotificationCenter = .current(),
                                completion: @escaping () -> Void = {}) {
        categoryWrites.async {
            let finished = DispatchSemaphore(value: 0)
            let dismissId = categoryPrefix + "dismiss"
            let recent = recordAndReadRecentCategories(adding: category?.identifier)
            let addedActionIds: [String]? = category.flatMap { $0.actions.isEmpty ? nil : $0.actions.map(\.identifier) }
            var attempts = 0
            func write() {
                attempts += 1
                // Garbage-collect our own stale categories before adding this one. The ntfy server
                // mints a FRESH random `id` for every action of every message (verified against a
                // live server), so `actionCategoryIdentifier` is effectively unique per notification
                // and a purely additive registration would grow without bound — re-serializing an
                // ever-larger set to the notification center on every single delivery, on the NSE's
                // critical path. Keep categories that are already delivered OR still inside the
                // in-flight grace window (unless superseded by a newer registration for the exact
                // same action ids, such as legacy-category migration).
                center.getDeliveredNotifications { delivered in
                    let live = Set(delivered.map { $0.request.content.categoryIdentifier })
                    center.getNotificationCategories { existing in
                        let withoutUnlock = LockScreenButtons.enabled()
                        if category?.identifier == dismissId,
                           existing.contains(where: { $0.identifier == dismissId }),
                           LockScreenButtons.matches(existing, withoutUnlock: withoutUnlock) {
                            finished.signal()
                            return
                        }
                        let kept = existing.filter { existingCategory in
                            guard existingCategory.identifier != category?.identifier else { return false }
                            if let addedActionIds, existingCategory.identifier.hasPrefix(categoryPrefix),
                               existingCategory.actions.map(\.identifier) == addedActionIds {
                                return false
                            }
                            return !existingCategory.identifier.hasPrefix(categoryPrefix)
                                || existingCategory.identifier == dismissId
                                || live.contains(existingCategory.identifier)
                                || recent.contains(existingCategory.identifier)
                        }
                        // Every write carries the saved lock-screen setting into all our categories.
                        let wanted = LockScreenButtons.rewrite(kept.union(category.map { [$0] } ?? []),
                                                               withoutUnlock: withoutUnlock)
                        center.setNotificationCategories(Set(wanted))
                        // Read back: the write landed, and nothing written since by the extension or
                        // the app (a toggle, a delivery) left a category off the current setting.
                        center.getNotificationCategories { now in
                            let settled = LockScreenButtons.matches(now, withoutUnlock: LockScreenButtons.enabled())
                                && category.map { added in now.contains { $0.identifier == added.identifier } } ?? true
                            if settled || attempts >= 3 { finished.signal() } else { write() }
                        }
                    }
                }
            }
            write()
            _ = finished.wait(timeout: .now() + 5)
            completion()
        }
    }

    private func completeAttachmentHandling(message: Message, didAttachImage: Bool, completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.appendAttachmentSummaryIfNeeded(message: message, didAttachImage: didAttachImage)
            // Re-read the unread total immediately before delivery. `modify` already set it, but an
            // attachment download can hold this notification for up to 20s — long enough for a
            // second push to arrive, be delivered with a higher count, and then have this one step
            // the icon back down when it finally lands. Reading last shrinks that window to the
            // handoff itself; it cannot close it entirely, since iOS applies the badge after us.
            self.badge = NSNumber(value: Store.shared.totalUnreadCount())
            completionHandler()
        }
    }

    private func appendAttachmentSummaryIfNeeded(message: Message, didAttachImage: Bool) {
        guard let attachment = message.attachment else {
            return
        }
        if attachment.isImageAttachment(), didAttachImage {
            return
        }

        let summary = fallbackAttachmentSummary(attachment: attachment)
        guard !summary.isEmpty else {
            return
        }

        if body.isEmpty {
            body = summary
        } else {
            body = body + "\n\n" + summary
        }
    }
}

private func fallbackAttachmentSummary(attachment: MessageAttachment) -> String {
    var parts = [attachment.displayName()]
    if let size = attachment.size, size > 0 {
        parts.append(formatBytes(size))
    }
    if attachment.isExpired() {
        parts.append(String(localized: "expired"))
    }
    return String(localized: "Attachment: \(parts.joined(separator: ", "))")
}

/// Select using server + topic + sequence, never request identifiers alone: APNs identifiers do
/// not equal ntfy ids, and independent servers may mint identical ids.
struct SequenceRemoval {
    let baseUrl: String
    let topic: String
    let sequence: String
    var throughTime: Int64? = nil
    var keepingID: String? = nil
    /// From 1.39 (#137): set when the sender itself moved this sequence on (an ack, an update or a
    /// delete; not a clear, which this app sends itself on read), so the "✅ <label>" an http button
    /// on it posted goes too. Never set for the person's own answer or dismissal, or for local
    /// history deletes.
    var clearsActionResult = false

    func matches(userInfo: [AnyHashable: Any]) -> Bool {
        if let tag = ActionResultTag(userInfo: userInfo) { return clearsActionResult && tag.isSettled(by: self) }
        guard let message = Message.from(userInfo: userInfo), message.event == "message",
              normalizeBaseUrl(userInfo["base_url"] as? String ?? Config.appBaseUrl) == normalizeBaseUrl(baseUrl),
              message.topic == topic, message.sequence == sequence, message.id != keepingID else { return false }
        return throughTime.map { message.time <= $0 } ?? true
    }

    func identifiers(in requests: [UNNotificationRequest]) -> [String] {
        requests.filter { matches(userInfo: $0.content.userInfo) }.map(\.identifier)
    }

    static func removeDelivered(_ removals: [SequenceRemoval]) {
        guard !removals.isEmpty else { return }
        removals.forEach { $0.noteSettled() }
        let center = UNUserNotificationCenter.current()
        AnswerConfirmation.cancelPending(removals.compactMap(\.settledTag), center: center)
        center.getDeliveredNotifications { notifications in
            let ids = notifications.filter { banner in removals.contains { $0.matches(userInfo: banner.request.content.userInfo) } }.map { $0.request.identifier }
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    static func topicIdentifiers(in requests: [UNNotificationRequest], baseUrl: String, topic: String, throughTime: Int64) -> [String] {
        requests.filter {
            guard let message = Message.from(userInfo: $0.content.userInfo) else { return false }
            return message.topic == topic && message.time <= throughTime
                && normalizeBaseUrl($0.content.userInfo["base_url"] as? String ?? Config.appBaseUrl) == normalizeBaseUrl(baseUrl)
        }.map(\.identifier)
    }

    static func removeDelivered(baseUrl: String, topic: String, throughTime: Int64, before: Date) {
        let center = UNUserNotificationCenter.current()
        center.getDeliveredNotifications { notifications in
            let ids = topicIdentifiers(in: notifications.filter { $0.date <= before }.map(\.request), baseUrl: baseUrl, topic: topic, throughTime: throughTime)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    func removeDelivered() {
        noteSettled()
        let center = UNUserNotificationCenter.current()
        AnswerConfirmation.cancelPending([settledTag].compactMap { $0 }, center: center)
        center.getDeliveredNotifications { notifications in
            let ids = self.identifiers(in: notifications.map(\.request))
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
    /// Records the settle before the banner sweep, so a ✅ whose request is still in flight finds
    /// it when it lands and is never posted for an already-confirmed answer.
    func noteSettled(_ settled: ActionResultSettled = .shared) {
        guard let tag = settledTag else { return }
        settled.record(tag)
    }

    /// The ✅ (and its pending "hasn't confirmed" follow-up) this removal settles, if it settles one.
    var settledTag: ActionResultTag? {
        clearsActionResult ? ActionResultTag(baseUrl: baseUrl, topic: topic, sequence: sequence) : nil
    }
}

/// From 1.39 (#137, thanks to MoonCaves): which message's http button produced the "✅ <label>"
/// notification. A successful button posts it as the only feedback a banner tap gets; once the
/// sender acknowledges or follows up on that same message (same server, topic and sequence_id,
/// the message id when it has none) the ✅ has done its job and is removed, by the app or by the
/// extension, whichever stores the follow-up. A "⚠️ failed" result carries no tag and stays.
/// Own keys, not `base_url`/`topic`: the ✅ must never parse as a message anywhere.
struct ActionResultTag: Equatable {
    static let baseUrlKey = "action_result_base_url"
    static let topicKey = "action_result_topic"
    static let sequenceKey = "action_result_sequence"

    let baseUrl: String
    let topic: String
    let sequence: String

    init(baseUrl: String, topic: String, sequence: String) {
        self.baseUrl = baseUrl
        self.topic = topic
        self.sequence = sequence
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let baseUrl = userInfo[Self.baseUrlKey] as? String, let topic = userInfo[Self.topicKey] as? String,
              let sequence = userInfo[Self.sequenceKey] as? String, !topic.isEmpty, !sequence.isEmpty else { return nil }
        self.init(baseUrl: baseUrl, topic: topic, sequence: sequence)
    }

    var userInfo: [String: String] { [Self.baseUrlKey: baseUrl, Self.topicKey: topic, Self.sequenceKey: sequence] }

    /// Server-normalized, so `https://ntf-ai.app/` and `https://ntf-ai.app` are one server.
    var key: String { "\(normalizeBaseUrl(baseUrl))|\(topic)|\(sequence)" }

    /// The decision: does this removal take this ✅ away? Only a sender's follow-up on the same
    /// message does; a ✅ for another question, topic or server stays.
    func isSettled(by removal: SequenceRemoval) -> Bool {
        removal.clearsActionResult && removal.topic == topic && removal.sequence == sequence
            && normalizeBaseUrl(removal.baseUrl) == normalizeBaseUrl(baseUrl)
    }

    /// Removes this ✅ if it is still the one on screen (a newer result for another message
    /// replaces it under the same identifier and must stay).
    func removeDelivered(center: UNUserNotificationCenter = .current()) {
        center.removePendingNotificationRequests(withIdentifiers: [AnswerConfirmation.identifier(for: self)])
        center.getDeliveredNotifications { delivered in
            let ids = delivered.filter { ActionResultTag(userInfo: $0.request.content.userInfo) == self }.map(\.request.identifier)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }
}

/// When a sender last settled each message, in the app group so the app and the extension share
/// it. Covers the follow-up that lands before the button's own response does: the removal then
/// found no ✅ to take, so the ✅ checks here before and after it is posted. Small and short-lived.
final class ActionResultSettled {
    static let shared = ActionResultSettled(defaults: UserDefaults(suiteName: Config.appGroupId) ?? .standard)
    static let defaultsKey = "actionResultSettled"
    static let keepFor: TimeInterval = 15 * 60
    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) { self.defaults = defaults }

    func record(_ tag: ActionResultTag, at now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        var entries = (defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double]) ?? [:]
        entries = entries.filter { now.timeIntervalSince1970 - $0.value < Self.keepFor }
        entries[tag.key] = now.timeIntervalSince1970
        defaults.set(entries, forKey: Self.defaultsKey)
    }

    /// True when the sender settled this message at or after `since` (the tap).
    func isSettled(_ tag: ActionResultTag, since: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let at = (defaults.dictionary(forKey: Self.defaultsKey) as? [String: Double])?[tag.key] else { return false }
        return at >= since.timeIntervalSince1970
    }
}

/// Settings, "Use buttons without unlocking". Default off. In the app group, so the extension, which
/// builds most categories, reads what the app saved.
enum LockScreenButtons {
    static let key = "lockScreenButtons"
    static var defaults: UserDefaults { UserDefaults(suiteName: Config.appGroupId) ?? .standard }

    static func enabled(_ defaults: UserDefaults = LockScreenButtons.defaults) -> Bool { defaults.bool(forKey: key) }

    /// A backup to the category options, checked when the tap arrives (iPhone delivers taps to the app
    /// directly; the Mac relay is exempt). With the setting off, iOS unlocks before an http button runs,
    /// so protected data is available; a locked tap here means a category missed the rewrite. Protected
    /// data goes away about 10 s after locking, so a tap inside that window still runs.
    static func mayRun(httpButton: Bool, enabled: Bool, protectedDataAvailable: Bool, onMac: Bool) -> Bool {
        !httpButton || enabled || protectedDataAvailable || onMac
    }

    /// Tells the person why the button did nothing, so they can unlock and tap it again.
    static func notifyRefused(_ label: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "⚠️ \(label) failed")
        content.body = String(localized: "Unlock your device, then tap the button again.")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ntfyActionResult", content: content, trigger: nil))
    }

    /// Tells the person the button did nothing because the question's deadline had passed.
    static func notifyExpired(_ label: String) {
        let content = UNMutableNotificationContent()
        content.title = String(localized: "\(label) wasn't sent")
        content.body = String(localized: "This request expired. Ask the agent to send it again.")
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "ntfyActionResult", content: content, trigger: nil))
    }

    /// Options feed the category id, so notifications that arrive after a change get a new category.
    /// Ones already delivered keep theirs; rewrite those too, so turning the setting off also asks for
    /// Face ID on an approval that arrived while it was on.
    static func applyToRegisteredCategories() {
        UNMutableNotificationContent.writeCategories(adding: nil)
    }

    /// Whether every one of our categories already has the options `withoutUnlock` gives.
    static func matches(_ categories: Set<UNNotificationCategory>, withoutUnlock: Bool) -> Bool {
        Set(rewrite(categories, withoutUnlock: withoutUnlock).map(signature)) == Set(categories.map(signature))
    }

    private static func signature(_ category: UNNotificationCategory) -> String {
        category.identifier + category.actions.map { "\u{1f}\($0.identifier)\u{1e}\($0.options.rawValue)" }.joined()
    }

    /// Only an iPhone `http` button runs in the background: every other button opens the app
    /// (`.foreground`) and a reply keeps its own options.
    static func rewrite(_ categories: Set<UNNotificationCategory>, withoutUnlock: Bool) -> [UNNotificationCategory] {
        categories.map { category in
            guard category.identifier.hasPrefix(UNMutableNotificationContent.categoryPrefix) else { return category }
            let actions = category.actions.map { action -> UNNotificationAction in
                guard !(action is UNTextInputNotificationAction), !action.options.contains(.foreground) else { return action }
                let options = UNMutableNotificationContent.httpOptions(withoutUnlock: withoutUnlock)
                return UNNotificationAction(identifier: action.identifier, title: action.title, options: options)
            }
            return UNNotificationCategory(identifier: category.identifier, actions: actions,
                                          intentIdentifiers: category.intentIdentifiers, options: category.options)
        }
    }
}

/// The passive receipts the extension delivers in place of a push it would rather drop (dropping
/// one needs Apple's filtering entitlement, which the app doesn't have): "Notification state
/// synchronized" for a control, an already-shown version, the person's own dismissal or an ack with
/// "Show agent confirmations" off, and "Your answer: …" or "Answered …" for an answer. They leave
/// Notification Center when the app runs, and from 1.39 also at the start of every extension run, so
/// they don't pile up between app opens.
/// Here, not in AnswerLog.swift, because the extension compiles this file.
extension AgentAck {
    /// What a receipt is titled: the app's name (notif from 1.39; "ntfy" before).
    static let receiptTitle = "notif"
    /// Marks a receipt the extension delivers with nothing to show (from 1.39), so the sweep finds it
    /// whatever the push it stands for looked like.
    static let receiptKey = "ntfy_receipt"
    static let synchronizedReceipt = "synchronized"

    /// What the receipt for an answer says, or nil when the store has no words for it. iOS often
    /// stops the extension before it can remove the receipt, so the person can read it. "Your answer:
    /// X" only for one that was encrypted with the topic's key: on a plain topic anyone could have
    /// sent it, and it says "Answered X", as the question does in the app. `answer` is the answer's
    /// message, tagged `re-<sequence>`. Words the person wrote are never repeated on the Lock Screen.
    static func answerReceipt(baseUrl: String, answer: Message, log: AckLog = .shared) -> String? {
        guard let sequence = AnswerMessage.answeredSequence(tags: answer.tags),
              let seen = log.answer(forKey: AckLog.key(baseUrl: baseUrl, topic: answer.topic, sequence: sequence), version: nil),
              seen.id == answer.id, !seen.label.isEmpty else { return nil }
        if seen.written { return String(localized: "Reply sent") }
        return seen.verified == true ? String(localized: "Your answer: \(seen.label)") : String(localized: "Answered \(seen.label)")
    }

    /// With "Show agent confirmations" off, an ack's receipt goes. So do synchronized receipts and the
    /// receipt for the person's own answer, whatever the setting. `keeping` is the identifier of the
    /// request the extension is handling now: never removed, even when a reused identifier (an APNs
    /// collapse id) would match an older receipt.
    static func removeDeliveredReceiptsIfHidden(center: UNUserNotificationCenter = .current(),
                                                shows: Bool = AgentAck.showsConfirmations(),
                                                keeping: String? = nil) {
        center.getDeliveredNotifications { delivered in
            let ids = staleReceiptIdentifiers(in: delivered.map(\.request), shows: shows, keeping: keeping)
            if !ids.isEmpty { center.removeDeliveredNotifications(withIdentifiers: ids) }
        }
    }

    static func staleReceiptIdentifiers(in requests: [UNNotificationRequest], shows: Bool, keeping: String? = nil) -> [String] {
        requests.filter { $0.identifier != keeping && isStaleReceipt($0.content, shows: shows) }.map(\.identifier)
    }

    static func isStaleReceipt(_ content: UNNotificationContent, shows: Bool) -> Bool {
        let info = content.userInfo
        return (!shows && isReceipt(info)) || isAnswerReceipt(info) || isSynchronizedReceipt(content)
    }

    /// Marked from 1.39. Before that a synchronized receipt carried only the push's own payload, so it
    /// is known by the "ntfy" title over the synchronized line. Not by its control event alone: a
    /// clear or delete the extension could not apply leaves an "Open the app to update notifications"
    /// notice with the same event, and that one stays until the person acts on it.
    static func isSynchronizedReceipt(_ content: UNNotificationContent) -> Bool {
        if content.userInfo[receiptKey] as? String == synchronizedReceipt { return true }
        return content.title == "ntfy" && content.body == String(localized: "Notification state synchronized")
    }

    static func isReceipt(_ userInfo: [AnyHashable: Any]) -> Bool {
        isAck(tags: (userInfo["tags"] as? String ?? "").components(separatedBy: ","))
    }

    /// The passive receipt the extension delivers for the person's own answer (`ans`, `re-<sequence>`),
    /// or, from 1.33, for a question dismissed on one of their devices (`dis`, `re-<sequence>`).
    static func isAnswerReceipt(_ userInfo: [AnyHashable: Any]) -> Bool {
        AnswerMessage.answeredSequence(tags: (userInfo["tags"] as? String ?? "").components(separatedBy: ",")) != nil
            || DismissReceipt.isReceipt(userInfo)
    }
}

/// From 1.39: what the person sees when an agent doesn't confirm an answer they sent. `ntf ask` and
/// the ntf hooks stream the answers topic and send their ack the moment an answer lands (ntf
/// `settle_with`), so a healthy ack reaches the phone within seconds. The slowest healthy path is a
/// dropped stream: ntf reconnects with a backoff that tops out at 30 s, then the ack's push. A
/// minute covers that and still tells the person while they are looking. An ack that comes later
/// still turns the question to "Agent got it" and takes the follow-up away.
enum AnswerConfirmation {
    static let timeout: TimeInterval = 60
    static let pendingPrefix = "ntfyActionUnconfirmed."

    /// An ack is due only where an agent gives one: an agent's question (it locks to one answer),
    /// "Show agent confirmations" on, and an agent on this topic that has confirmed before. An
    /// agent that never acks (a plain curl script) never sets this off.
    static func expects(baseUrl: String, topic: String, locks: Bool, shows: Bool = AgentAck.showsConfirmations(),
                        acks: AckLog = .shared) -> Bool {
        locks && shows && !topic.isEmpty && acks.hasConfirmed(baseUrl: baseUrl, topic: topic)
    }

    /// Sent at `answeredAt` and still no ack at `now`.
    static func isOverdue(answeredAt: Date, now: Date = Date()) -> Bool {
        now.timeIntervalSince(answeredAt) >= timeout
    }

    static func identifier(for tag: ActionResultTag) -> String { pendingPrefix + tag.key }

    /// The follow-up for a button answered from a banner, the Lock Screen or a Watch, where the app
    /// has no screen to say it: scheduled with the ✅, cancelled by the ack (`SequenceRemoval`, in
    /// the app or the extension). It makes no sound; it only says what the ✅ can't.
    static func followUp(label: String, tag: ActionResultTag) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.userInfo = tag.userInfo
        content.title = String(localized: "\(label) sent, but the agent hasn't confirmed")
        content.interruptionLevel = .active
        content.relevanceScore = 0.5
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: timeout, repeats: false)
        return UNNotificationRequest(identifier: identifier(for: tag), content: content, trigger: trigger)
    }

    static func cancelPending(_ tags: [ActionResultTag], center: UNUserNotificationCenter = .current()) {
        guard !tags.isEmpty else { return }
        center.removePendingNotificationRequests(withIdentifiers: tags.map(identifier(for:)))
    }
}
