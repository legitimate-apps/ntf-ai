// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import Foundation

class ApiService {
    static let shared = ApiService()
    static let userAgent = makeUserAgent(processKind: ProcessKind(bundleURL: Bundle.main.bundleURL))

    enum ProcessKind {
        case app
        case notificationServiceExtension
        case shareExtension

        init(bundleURL: URL) {
            if bundleURL.lastPathComponent == "ntfyShare.appex" { self = .shareExtension }
            else { self = bundleURL.pathExtension == "appex" ? .notificationServiceExtension : .app }
        }
    }

    static func makeUserAgent(processKind: ProcessKind) -> String {
        let marker = processKind == .notificationServiceExtension ? "; NSE" : (processKind == .shareExtension ? "; Share" : "")
        return "ntfy/\(Config.version) (build \(Config.build); iOS \(Config.osVersion)\(marker))"
    }
    
    private let tag = "ApiService"
    private let credentialStore: CredentialStoring

    init(credentialStore: CredentialStoring = KeychainCredentialStore.shared) {
        self.credentialStore = credentialStore
    }
    
    /// Builds the `/json?poll=1&since=...` URL using `URLComponents` so arbitrary cursor strings
    /// are percent-encoded and can never inject query parameters or break `URL(string:)`.
    static func pollURL(topicUrl: String, since: String?) -> URL? {
        guard var components = URLComponents(string: "\(topicUrl)/json") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "poll", value: "1"),
            URLQueryItem(name: "since", value: since ?? "all")
        ]
        return components.url
    }

    /// Polls from `request.since` using only the snapshot's values, never the managed `Subscription`,
    /// so it is safe to call and complete on any queue.
    /// - Parameter wake: in a background wake, the poll starts only with time left and is cancelled when the wake ends.
    func poll(_ request: PollRequest, timeout: TimeInterval = 30, wake: WakeContext? = nil, maxResponseBytes: Int? = nil, completionHandler: @escaping ([Message]?, Error?) -> Void) {
        guard let url = Self.pollURL(topicUrl: request.topicUrl, since: request.since) else {
            completionHandler(nil, URLError(.badURL))
            return
        }
        Log.d(tag, "Polling from \(url.absoluteString) with user \(request.user?.username ?? "anonymous")")
        fetchJsonData(urlString: url.absoluteString, baseUrl: request.baseUrl, user: request.user, timeout: timeout, wake: wake, maxResponseBytes: maxResponseBytes, completionHandler: completionHandler)
    }
    
    func poll(subscription: Subscription, messageId: String, user: ServerCredential?, completionHandler: @escaping (Message?, Error?) -> Void) {
        poll(baseUrl: subscription.baseUrl ?? "?", topic: subscription.topic ?? "?", messageId: messageId, user: user, completionHandler: completionHandler)
    }

    /// Returns a way to cancel the read (the extension's cutoff), nil when none started.
    @discardableResult
    func poll(baseUrl: String, topic: String, messageId: String, user: ServerCredential?, timeout: TimeInterval = 30, completionHandler: @escaping (Message?, Error?) -> Void) -> (() -> Void)? {
        guard messageId.range(of: "^[-_A-Za-z0-9]{1,64}$", options: .regularExpression) != nil,
              let url = URL(string: "\(topicUrl(baseUrl: baseUrl, topic: topic))/json?poll=1&id=\(messageId)") else {
            completionHandler(nil, URLError(.badURL))
            return nil
        }
        let credential = transportCredential(baseUrl: baseUrl, supplied: user)
        Log.d(tag, "Polling single message from \(url) with user \(credential?.username ?? "anonymous")")

        let request = newRequest(url: url, baseUrl: baseUrl, user: credential)
        let session = runOneShot(request, timeout: timeout, baseUrl: baseUrl) { (data, response, error) in
            if let error = error {
                completionHandler(nil, error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
                let http = response as? HTTPURLResponse
                completionHandler(nil, PollHTTPError(status: http?.statusCode ?? 0,
                    retryAfter: http?.value(forHTTPHeaderField: "Retry-After"),
                    retryCondition: http?.value(forHTTPHeaderField: "Retry-After-Condition")))
                return
            }
            guard let data = data else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            do {
                completionHandler(try Self.singleMessage(from: data, id: messageId), nil)
            } catch {
                completionHandler(nil, error)
            }
        }
        return { session.invalidateAndCancel() }
    }

    /// Splits NDJSON strictly on ASCII LF (`0x0A`, accepting `\r\n`) so Unicode line separators
    /// (`U+2028`, `U+2029`, `U+0085`) inside RFC 8259 JSON strings never break a record mid-object.
    static func ndjsonLines(from data: Data) -> [Data] {
        data.split(separator: 0x0A).compactMap { raw in
            var slice = raw
            while let first = slice.first, first == 0x20 || first == 0x09 || first == 0x0D {
                slice = slice.dropFirst()
            }
            while let last = slice.last, last == 0x20 || last == 0x09 || last == 0x0D {
                slice = slice.dropLast()
            }
            return slice.isEmpty ? nil : Data(slice)
        }
    }

    /// The message a `?poll=1&id=` answer holds. A 200 with no line for that id means the server
    /// hasn't stored it yet (ntfy.sh answers this way for up to about 2 s after a publish):
    /// `PollEmptyResult`, so the caller can ask again. Anything else unreadable is a decode error.
    static func singleMessage(from data: Data, id: String) throws -> Message {
        let lines = ndjsonLines(from: data)
        guard !lines.isEmpty else { throw PollEmptyResult() }
        var firstError: Error?
        var sawOther = false
        for line in lines {
            do {
                let message = try JSONDecoder().decode(Message.self, from: line)
                if message.id == id && message.event == "message" { return message }
                sawOther = true
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError, !sawOther { throw firstError }
        throw PollEmptyResult()
    }

    /// Clear endpoints exist on sequence-aware servers; older servers reject this path. There is
    /// no fallback publish or user-facing error (read-only subscriptions remain useful); a failed
    /// clear is retried from `ClearOutbox`, a refused one is dropped.
    func clearRequest(_ clear: ClearRequest) -> URLRequest? {
        guard clear.sequence.range(of: "^[-_A-Za-z0-9]{1,64}$", options: .regularExpression) != nil,
              let url = URL(string: "\(topicUrl(baseUrl: clear.baseUrl, topic: clear.topic))/\(clear.sequence)/clear") else { return nil }
        var request = newRequest(url: url, baseUrl: clear.baseUrl, user: clear.user)
        request.httpMethod = "PUT"
        return request
    }

    func clear(_ clear: ClearRequest, session: URLSession? = nil, completion: (() -> Void)? = nil) {
        action(clear, session: session) { _ in completion?() }
    }

    /// Only a successful response from the real server permits an upstream wake. A 429 carries
    /// the server's Retry-After so the pacer can stop sending until then.
    func action(_ clear: ClearRequest, session: URLSession? = nil, completion: @escaping (ClearOutcome) -> Void) {
        guard let request = clearRequest(clear) else { completion(.rejected(topicWide: false)); return }
        runOneShot(request, timeout: 8, baseUrl: clear.baseUrl, session: session) { _, response, error in
            let http = response as? HTTPURLResponse
            let status = error == nil ? http?.statusCode ?? 0 : 0
            if !(200..<300).contains(status) {
                Log.w(self.tag, "Sequence action failed; keeping local state (HTTP \(status))")
            }
            if status == 429 {
                if let directive = RetryDirective.parse(condition: http?.value(forHTTPHeaderField: "Retry-After-Condition"),
                    retryAfter: http?.value(forHTTPHeaderField: "Retry-After")) {
                    completion(.conditionLimited(directive)); return
                }
                completion(.rateLimited(retryAfter: PollTiming.retryDelay(http?.value(forHTTPHeaderField: "Retry-After"), now: Date()) ?? 60))
            } else if [403, 404, 405].contains(status) {
                completion(.rejected(topicWide: true))
            } else if [400, 410].contains(status) {
                completion(.rejected(topicWide: false))
            } else {
                completion((200..<300).contains(status) ? .sent : .failed)
            }
        }
    }

    /// Stock ntfy clear events use silent APNs even with the poll-only Firebase auther patch.
    /// The fixed sequence is a protocol marker, never an originating message identity. No body,
    /// real-server authorization or custom headers cross this boundary.
    func wakeRequest(topic: String) -> URLRequest? {
        guard topic.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil,
              let url = URL(string: "\(topicUrl(baseUrl: Config.appBaseUrl, topic: topic))/ntfy-sync/clear") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("ntfy", forHTTPHeaderField: "User-Agent")
        return request
    }

    func wake(topic: String, session: URLSession? = nil, completion: @escaping () -> Void) {
        guard let request = wakeRequest(topic: topic) else { completion(); return }
        runOneShot(request, timeout: 8, baseUrl: Config.appBaseUrl, session: session) { _, response, error in
            if error != nil || !(200..<300).contains((response as? HTTPURLResponse)?.statusCode ?? 0) {
                Log.w(self.tag, "Silent wake failed; other devices will reconcile on their next poll")
            }
            completion()
        }
    }

    func publish(
        subscription: Subscription,
        user: ServerCredential?,
        message: String,
        title: String,
        priority: Int = 3,
        tags: [String] = [],
        options: PublishOptions = PublishOptions(),
        encryptionKey: Data? = nil,
        session: URLSession? = nil,
        cooldown: ServerCooldown = .shared,
        completionHandler: (() -> Void)? = nil,
        failureHandler: ((PublishError) -> Void)? = nil
    ) {
        let baseUrl = subscription.baseUrl ?? "", topic = subscription.topic
        let credential = transportCredential(baseUrl: baseUrl, supplied: user)
        let request: URLRequest
        switch buildPublishRequest(
            subscription: subscription,
            user: credential,
            message: message,
            title: title,
            priority: priority,
            tags: tags,
            options: options,
            encryptionKey: encryptionKey,
            streamFile: true
        ) {
        case .success(let built): request = built
        case .failure(let error):
            failureHandler?(error)
            return
        }
        guard let attempt = cooldown.claimAttempt(server: baseUrl, manual: true, kind: .publish) else {
            let seconds = Int(ceil(max(1, cooldown.deadline(for: baseUrl, kind: .publish).timeIntervalSinceNow)))
            failureHandler?(cooldown.hasNonTimeRefusal(server: baseUrl, kind: .publish) ? .publishNeedsChange : .publishWait(seconds))
            return
        }
        Log.d(tag, "Publishing to \(request.url?.absoluteString ?? "?")\(encryptionKey == nil ? "" : " (end-to-end encrypted)")")
        runPublish(request, file: options.fileURL, baseUrl: baseUrl, session: session) { (data, response, error) in
            guard error == nil else {
                Log.e(self.tag, "Error publishing message", error!)
                failureHandler?(.network(error!.localizedDescription))
                return
            }
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode
                if let http = response as? HTTPURLResponse, http.statusCode == 429 {
                    cooldown.limit(server: baseUrl, retryAfter: http.value(forHTTPHeaderField: "Retry-After"),
                        condition: http.value(forHTTPHeaderField: "Retry-After-Condition"), kind: .publish)
                }
                Log.e(self.tag, "Publishing message failed with HTTP status \(status.map { String($0) } ?? "<missing>")")
                if data.flatMap({ try? JSONDecoder().decode(AuthErrorResponse.self, from: $0) })?.isNtfyForbidden == true {
                    TopicSendRefusal.set(true, baseUrl: baseUrl, topic: topic)
                }
                failureHandler?(.http(status))
                return
            }
            struct PublishAck: Decodable {
                let id: String
                let topic: String
            }
            guard let data,
                  let ack = try? JSONDecoder().decode(PublishAck.self, from: data),
                  !ack.id.isEmpty, !ack.topic.isEmpty else {
                Log.e(self.tag, "Publishing message returned a non-ntfy response body (HTTP \(httpResponse.statusCode))")
                failureHandler?(.http(nil))
                return
            }
            Log.d(self.tag, "Publishing message succeeded", response)
            cooldown.succeeded(server: baseUrl, attempt: attempt)
            TopicSendRefusal.set(false, baseUrl: baseUrl, topic: topic)
            completionHandler?()
        }
    }
    
    /// Builds the publish request. With an `encryptionKey` (the topic has a password) everything the
    /// user wrote — message, title, priority, tags — goes inside the encrypted body and none of it in
    /// headers, so the server only learns that something was sent.
    func publishRequest(
        subscription: Subscription,
        user: ServerCredential?,
        message: String,
        title: String,
        priority: Int = 3,
        tags: [String] = [],
        options: PublishOptions = PublishOptions(),
        encryptionKey: Data? = nil
    ) -> URLRequest? {
        try? buildPublishRequest(subscription: subscription, user: user, message: message, title: title,
                                 priority: priority, tags: tags, options: options, encryptionKey: encryptionKey).get()
    }

    func buildPublishRequest(
        subscription: Subscription,
        user: ServerCredential?,
        message: String,
        title: String,
        priority: Int = 3,
        tags: [String] = [],
        options: PublishOptions = PublishOptions(),
        encryptionKey: Data? = nil,
        streamFile: Bool = false
    ) -> Result<URLRequest, PublishError> {
        guard let url = URL(string: subscription.urlString()) else { return .failure(.invalidTopicUrl) }
        var request = newRequest(url: url, baseUrl: subscription.baseUrl ?? "?", user: user)
        request.httpMethod = "POST"
        guard (options.clickURL.isEmpty || PublishOptions.webURL(options.clickURL)),
              (options.attachmentURL.isEmpty || PublishOptions.webURL(options.attachmentURL)),
              !options.delay.contains(where: { $0.isNewline }),
              !(options.fileURL != nil && !options.attachmentURL.isEmpty) else { return .failure(.invalidPublishOptions) }
        if !options.delay.isEmpty { request.setValue(PublishOptions.header(options.delay), forHTTPHeaderField: "Delay") }
        if !options.sequenceID.isEmpty {
            guard options.sequenceID.range(of: "^[-_A-Za-z0-9]{1,64}$", options: .regularExpression) != nil else { return .failure(.invalidPublishOptions) }
            request.setValue(options.sequenceID, forHTTPHeaderField: "X-Sequence-ID")
        }
        if let encryptionKey {
            guard !options.hasAttachment else { return .failure(.encryptedAttachment) }
            var payload = TopicEncryption.payload(message: message, title: title, priority: priority, tags: tags)
            payload.click = options.clickURL.isEmpty ? nil : options.clickURL
            payload.markdown = options.markdown ? true : nil
            payload.actions = options.actions.isEmpty ? nil : options.actions
            let body: String
            do {
                body = try TopicEncryption.encrypt(payload, key: encryptionKey)
            } catch TopicEncryption.Failure.tooLarge(let bytes) {
                Log.e(tag, "Encrypted message is \(bytes) bytes; not sending it unencrypted")
                return .failure(.tooLargeToEncrypt(bytes: bytes))
            } catch {
                Log.e(tag, "Cannot encrypt the message; not sending it unencrypted")
                return .failure(.encryptionFailed)
            }
            // Stock ntfy treats even an exactly 4096-byte body as an attachment.
            guard body.utf8.count < PublishOptions.maxTextBytes else {
                return .failure(.tooLargeToEncrypt(bytes: body.utf8.count))
            }
            request.setValue(TopicEncryption.encodingHeaderValue, forHTTPHeaderField: TopicEncryption.encodingHeaderName)
            // An answer's protocol tags (`re-<seq>`, `ans`) also go outside, so an agent that
            // filters on them server-side still sees its answer (agent protocol v2, SPEC 2). So do a
            // dismissed receipt's (`agent`, `dis`, from 1.33), so an older ntf reading the outer
            // tags never takes it for a written answer. Only the ciphertext's tags are trusted.
            // An ack's `agent,ack` too, as `ntf` sends them, so the extension keeps it silent even
            // before it can decrypt.
            let dismissal = tags.contains(where: ProtocolTag.isDismissed)
            let ack = AgentAck.isAck(tags: tags)
            let outer = tags.filter { ProtocolTag.isReply($0) || ProtocolTag.isAnswer($0)
                || dismissal && (ProtocolTag.isDismissed($0) || $0.lowercased() == "agent")
                || ack && (AgentAck.isAck($0) || $0.lowercased() == "agent") }
            if !outer.isEmpty { request.setValue(PublishOptions.header(outer.joined(separator: ",")), forHTTPHeaderField: "Tags") }
            request.httpBody = Data(body.utf8)
            return .success(request)
        }
        guard message.utf8.count < PublishOptions.maxTextBytes else { return .failure(.textTooLarge) }
        request.setValue(PublishOptions.header(title), forHTTPHeaderField: "Title")
        request.setValue(String(priority), forHTTPHeaderField: "Priority")
        request.setValue(PublishOptions.header(tags.joined(separator: ",")), forHTTPHeaderField: "Tags")
        if !options.clickURL.isEmpty { request.setValue(PublishOptions.header(options.clickURL), forHTTPHeaderField: "Click") }
        if !options.attachmentURL.isEmpty { request.setValue(PublishOptions.header(options.attachmentURL), forHTTPHeaderField: "Attach") }
        if options.markdown { request.setValue("yes", forHTTPHeaderField: "Markdown") }
        if !options.actions.isEmpty {
            guard let json = PublishOptions.asciiJSON(options.actions) else { return .failure(.invalidPublishOptions) }
            request.setValue(json, forHTTPHeaderField: "Actions")
        }
        if let file = options.fileURL {
            guard let limit = options.attachmentLimit, limit > 0,
                  let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, let bytes = values.fileSize, bytes > 0,
                  Int64(bytes) <= limit else { return .failure(.attachmentTooLarge) }
            if !streamFile {
                guard let contents = try? Data(contentsOf: file, options: .mappedIfSafe), Int64(contents.count) <= limit else { return .failure(.attachmentUnreadable) }
                request.httpBody = contents
            }
            request.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
            request.setValue(PublishOptions.header(options.filename.isEmpty ? file.lastPathComponent : options.filename), forHTTPHeaderField: "Filename")
            request.setValue(PublishOptions.header(message.replacingOccurrences(of: "\n", with: "\\n")), forHTTPHeaderField: "Message")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        } else {
            request.httpBody = message.data(using: .utf8)
        }
        return .success(request)
    }

    enum PublishError: Error, Equatable {
        case invalidTopicUrl
        case invalidPublishOptions
        case encryptedAttachment
        case attachmentTooLarge
        case textTooLarge
        case attachmentUnreadable
        case publishWait(Int)
        case publishNeedsChange
        case tooLargeToEncrypt(bytes: Int)
        case encryptionFailed
        case network(String)
        case http(Int?)

        var userMessage: String {
            switch self {
            case .textTooLarge: return String(localized: "Messages must be smaller than 4 KB of text. Shorten this message or attach the text as a file to avoid truncated text or an automatic attachment.")
            case .invalidPublishOptions: return String(localized: "Check the click and attachment URLs. Use http or https, and choose either a URL or a file.")
            case .encryptedAttachment: return String(localized: "Attachments cannot be sent to encrypted topics. Remove the attachment and try again.")
            case .attachmentTooLarge: return String(localized: "This file is empty or larger than the server allows. Choose a smaller one.")
            case .attachmentUnreadable: return String(localized: "The file could not be opened. Choose it again.")
            case .publishWait(let seconds): return String(localized: "The server is pausing publishes. Try again in \(seconds) seconds.")
            case .publishNeedsChange: return String(localized: "The server requires a change before another publish. Check your server quota, account or attachment, then try again.")
            case .invalidTopicUrl: return String(localized: "The topic URL is not valid.")
            case .tooLargeToEncrypt(let bytes): return String(localized: "The encrypted message would be \(bytes) bytes; the limit is \(TopicEncryption.maxMessageBytes). Shorten it. Nothing was sent.")
            case .encryptionFailed: return String(localized: "The message could not be encrypted, so it was not sent.")
            case .network(let description): return String(localized: "Could not reach the server: \(description)") + " " + String(localized: "Check your connection and look for the message in the topic before sending again.")
            case .http(401), .http(403): return String(localized: "The server refused access. Check this server's account and topic write permissions in Settings.")
            case .http(413): return String(localized: "The server says this message or attachment is too large. Shorten the message or choose a smaller file.")
            case .http(429): return String(localized: "The server is limiting publishes. Your draft is saved here.")
            case .http(400): return String(localized: "The server could not accept these fields. Check the URLs, title, tags and delay, then try again.")
            case .http(let status?): return String(localized: "The server refused the message (HTTP \(String(status))).")
            case .http(nil): return String(localized: "The server didn't confirm the message. It may still have been sent, so look for it in the topic and check the server address before sending again.")
            }
        }
    }

    /// `onNetworkError` hears, before the handler, why no answer came.
    func checkAuth(baseUrl: String, topic: String, user: ServerCredential?, session: URLSession? = nil,
                   onNetworkError: ((Error) -> Void)? = nil, completionHandler: @escaping(AuthResult) -> Void) {
        // Every exit from this method must call completionHandler: "Add subscription" clears its
        // loading spinner only from the handler, so dropping it hangs the sheet with no error.
        // A base URL can reach here unparseable — isAddViewValid() only checks `^https?://.+`,
        // which accepts e.g. an internal space ("https://my server.com") that URL(string:) rejects.
        guard let url = URL(string: topicAuthUrl(baseUrl: baseUrl, topic: topic)) else {
            Log.e(tag, "Cannot build auth URL for baseUrl=\(baseUrl), topic=\(topic)")
            completionHandler(.Error(String(localized: "Invalid server URL")))
            return
        }
        let request = newRequest(url: url, baseUrl: baseUrl, user: user)
        Log.d(tag, "Checking auth for \(url) with user \(user?.username ?? "anonymous")")
        runOneShot(request, timeout: 10, baseUrl: baseUrl, session: session) { (data, response, error) in
            if let error = error {
                Log.e(self.tag, "Error checking auth: \(error)")
                onNetworkError?(error)
                completionHandler(.Error(LocalNetworkHint.message(for: error, baseUrl: baseUrl) ?? error.localizedDescription))
            } else if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode != 200 {
                if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                    // ntfy's errHTTP envelope distinguishes its own refusal from an HTML,
                    // empty or unrelated JSON response returned by a proxy/security service.
                    let refusal = data.flatMap { try? JSONDecoder().decode(AuthErrorResponse.self, from: $0) }
                    if httpResponse.statusCode == 403 && !(refusal?.isNtfyForbidden ?? false) {
                        completionHandler(.Error(String(localized: "Access was blocked (HTTP 403), but this is not an ntfy error response. A reverse proxy or security check may be responsible. Check its configuration or, if it needs extra credentials, add them under the server's Custom headers.")))
                    } else {
                        completionHandler(.Unauthorized)
                    }
                } else {
                    completionHandler(.Error(String(localized: "Unexpected response from server: \(httpResponse.statusCode)")))
                }
            } else if let data = data {
                do {
                    let result = try JSONDecoder().decode(AuthCheckResponse.self, from: data)
                    Log.d(self.tag, "Auth result: \(result)")
                    if result.success == true {
                        completionHandler(.Success)
                    } else {
                        completionHandler(.Error(String(localized: "Unexpected response from server")))
                    }
                } catch {
                    Log.e(self.tag, "Error handling auth response: \(error)")
                    completionHandler(.Error(String(localized: "Unexpected response from server. Is this a ntfy server?")))
                }
            } else {
                // Not reached today (URLSession hands back empty Data, not nil, for a bodyless
                // response), but the chain above had no terminal branch — so any future shape
                // that satisfies none of them would silently hang the sheet. Fail loudly instead.
                Log.e(self.tag, "Auth check produced no error, no HTTP status and no data")
                completionHandler(.Error(String(localized: "Unexpected response from server")))
            }
        }
    }

    private struct AuthErrorResponse: Decodable {
        let code: Int
        let http: Int
        let error: String

        var isNtfyForbidden: Bool { http == 403 && code / 100 == 403 && !error.isEmpty }
    }

    private func fetchJsonData<T: Decodable>(urlString: String, baseUrl: String, user: ServerCredential?, timeout: TimeInterval = 30, wake: WakeContext? = nil, maxResponseBytes: Int? = nil, completionHandler: @escaping ([T]?, Error?) -> ()) {
        guard let url = URL(string: urlString) else {
            completionHandler(nil, URLError(.badURL))
            return
        }
        let request = newRequest(url: url, baseUrl: baseUrl, user: user)
        let handleResponse: (Data?, URLResponse?, Error?) -> Void = { (data, response, error) in
            if let error {
                Log.e(self.tag, "Error fetching data", error)
                completionHandler(nil, error)
                return
            }
            guard let httpResponse = response as? HTTPURLResponse, (200..<300).contains(httpResponse.statusCode) else {
                let http = response as? HTTPURLResponse
                completionHandler(nil, PollHTTPError(status: http?.statusCode ?? 0,
                    retryAfter: http?.value(forHTTPHeaderField: "Retry-After"),
                    retryCondition: http?.value(forHTTPHeaderField: "Retry-After-Condition")))
                return
            }
            guard let data = data else {
                completionHandler(nil, URLError(.badServerResponse))
                return
            }
            let lines = Self.ndjsonLines(from: data)
            var notifications: [T] = []
            for jsonLine in lines {
                do {
                    notifications.append(try JSONDecoder().decode(T.self, from: jsonLine))
                } catch {
                    if notifications.isEmpty {
                        Log.e(self.tag, "Error fetching data", error)
                        completionHandler(nil, error)
                        return
                    }
                    // Stop at the first malformed line so the cursor advances only through earlier
                    // valid messages and never skips past an unread message on later polls.
                    Log.w(self.tag, "Stopping NDJSON decode before malformed line", error)
                    break
                }
            }
            completionHandler(notifications, nil)
        }
        if let maxResponseBytes {
            runBoundedOneShot(request, timeout: timeout, baseUrl: baseUrl, wake: wake, maxResponseBytes: maxResponseBytes, completionHandler: handleResponse)
        } else {
            runOneShot(request, timeout: timeout, baseUrl: baseUrl, wake: wake, completionHandler: handleResponse)
        }
    }
    
    func newRequest(url: URL, baseUrl: String, user: ServerCredential?) -> URLRequest {
        // Every ntfy.sh or hosted alias is routed over its canonical HTTPS origin so credentials
        // and custom headers still match `ServerCredentials.apply`'s same-origin check.
        var request = URLRequest(url: HostedServer.requestURL(NtfyShAddress.transportURL(url)))
        request.setValue(ApiService.userAgent, forHTTPHeaderField: "User-Agent")
        // Apply these last: an explicit custom Authorization or User-Agent is an intentional
        // override, while all other requests retain the app's defaults above.
        ServerCredentials.apply(
            to: &request,
            baseUrl: baseUrl,
            authorizationHeader: user?.toHeader(),
            credentialStore: credentialStore
        )
        return request
    }

    /// Single-message reads and publishes can receive a credential from the exact-row
    /// compatibility accessor. Resolve the saved login for the wire here.
    private func transportCredential(baseUrl: String, supplied: ServerCredential?) -> ServerCredential? {
        guard let store = ServerCredentials.sharedStoreForNtfyShTransport(baseUrl: baseUrl, credentialStore: credentialStore) else {
            return supplied
        }
        let login = store.transportLogin(baseUrl: baseUrl)
        return login.hasAccount ? login.credential : supplied
    }
    
    /// Runs one request. A session this creates is invalidated as soon as its task is queued
    /// (`finishTasksAndInvalidate` lets the task finish first), because a URLSession with a delegate
    /// is retained by the system, delegate included, until invalidated. These never were, so every
    /// poll, publish and auth check leaked a session; the open-topic poll made that one every
    /// ten seconds. A caller-supplied session is the caller's to manage and is left alone.
    @discardableResult
    func runOneShot(
        _ request: URLRequest,
        timeout: TimeInterval,
        baseUrl: String,
        session: URLSession? = nil,
        wake: WakeContext? = nil,
        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void
    ) -> URLSession {
        let owned = session == nil
        // Within a wake: no longer than the time left, started only with its cancellation installed.
        let timeout = wake.map { min(timeout, max(1, $0.remaining - 0.5)) } ?? timeout
        let session = session ?? newSession(timeout: timeout, baseUrl: baseUrl)
        let task = session.dataTask(with: request, completionHandler: completionHandler)
        if let wake {
            if !wake.start(task, minimum: 1) {
                Log.d(tag, "Background wake ended; request not started")
                task.cancel()
            }
        } else {
            task.resume()
        }
        if owned {
            session.finishTasksAndInvalidate()
        }
        return session
    }

    @discardableResult
    func runBoundedOneShot(
        _ request: URLRequest,
        timeout: TimeInterval,
        baseUrl: String,
        wake: WakeContext? = nil,
        maxResponseBytes: Int,
        completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void
    ) -> URLSession {
        let timeout = wake.map { min(timeout, max(1, $0.remaining - 0.5)) } ?? timeout
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        let delegate = BoundedOneShotDelegate(
            baseUrl: baseUrl,
            credentialStore: credentialStore,
            maxBytes: maxResponseBytes,
            completion: completionHandler
        )
        let activeSession = URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
        let task = activeSession.dataTask(with: request)
        if let wake {
            if !wake.start(task, minimum: 1) {
                Log.d(tag, "Background wake ended; request not started")
                task.cancel()
            }
        } else {
            task.resume()
        }
        activeSession.finishTasksAndInvalidate()
        return activeSession
    }

    /// URLSession streams the raw file from disk, including when the extension has little memory.
    private func runPublish(_ request: URLRequest, file: URL?, baseUrl: String, session: URLSession?,
                            completionHandler: @escaping (Data?, URLResponse?, Error?) -> Void) {
        guard let file else {
            runOneShot(request, timeout: 10, baseUrl: baseUrl, session: session, completionHandler: completionHandler)
            return
        }
        let owned = session == nil
        let session = session ?? newSession(timeout: 120, baseUrl: baseUrl)
        session.uploadTask(with: request, fromFile: file, completionHandler: completionHandler).resume()
        if owned { session.finishTasksAndInvalidate() }
    }

    private func newSession(timeout: TimeInterval, baseUrl: String) -> URLSession {
        let sessionConfig = URLSessionConfiguration.default
        sessionConfig.timeoutIntervalForRequest = timeout
        sessionConfig.timeoutIntervalForResource = timeout
        let redirectDelegate = ServerCredentialRedirectDelegate(baseUrl: baseUrl, credentialStore: credentialStore)
        return URLSession(configuration: sessionConfig, delegate: redirectDelegate, delegateQueue: nil)
    }
}

/// Streams a one-shot response up to `maxBytes` while preserving cross-origin redirect sanitization,
/// cancelling before buffering oversized payloads into the NSE's tight Jetsam memory budget.
private final class BoundedOneShotDelegate: NSObject, URLSessionDataDelegate {
    private let redirectDelegate: ServerCredentialRedirectDelegate
    private let maxBytes: Int
    private let lock = NSLock()
    private var response: URLResponse?
    private var data = Data()
    private var exceeded = false
    private var completion: ((Data?, URLResponse?, Error?) -> Void)?

    init(baseUrl: String, credentialStore: CredentialStoring, maxBytes: Int,
         completion: @escaping (Data?, URLResponse?, Error?) -> Void) {
        self.redirectDelegate = ServerCredentialRedirectDelegate(baseUrl: baseUrl, credentialStore: credentialStore)
        self.maxBytes = maxBytes
        self.completion = completion
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        redirectDelegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                    newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock()
        self.response = response
        if response.expectedContentLength > Int64(maxBytes) {
            exceeded = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        lock.lock()
        if exceeded { lock.unlock(); return }
        if data.count + chunk.count > maxBytes {
            exceeded = true
            data.removeAll(keepingCapacity: false)
            lock.unlock()
            dataTask.cancel()
            return
        }
        data.append(chunk)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let finish = completion
        completion = nil
        let res = response
        let body = exceeded ? nil : data
        let err: Error? = exceeded ? URLError(.dataLengthExceedsMaximum) : error
        lock.unlock()
        finish?(err == nil ? body : nil, res, err)
    }
}

/// Everything a poll request needs, copied off the managed `Subscription` on its context's queue.
struct PollRequest {
    let subscriptionID: NSManagedObjectID
    let baseUrl: String
    let topicUrl: String
    /// The cursor the request asks from (`since=`), nil for the first poll.
    let since: String?
    let user: ServerCredential?
}

/// A server has exactly one login, shared by API and attachment requests.
enum ServerCredential: Codable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    case basic(username: String, password: String)
    case accessToken(String)

    init(username: String, password: String) {
        self = .basic(username: username, password: password)
    }

    /// Only a label is exposed for token accounts. The secret never becomes a username.
    var username: String {
        if case .basic(let username, _) = self { return username }
        return String(localized: "Access token")
    }

    var password: String {
        if case .basic(_, let password) = self { return password }
        return ""
    }

    var isAccessToken: Bool {
        if case .accessToken = self { return true }
        return false
    }

    func toHeader() -> String {
        switch self {
        case .basic(let username, let password):
            return "Basic " + Data("\(username):\(password)".utf8).base64EncodedString()
        case .accessToken(let token):
            return "Bearer " + token
        }
    }

    var description: String { isAccessToken ? "Access token (<redacted>)" : "Username and password (<redacted>)" }
    var debugDescription: String { description }
}

// Existing polling and extension callers accept the same value type during this transition.
typealias BasicUser = ServerCredential

enum AuthResult {
    case Success
    case Unauthorized
    case Error(String)
}

struct AuthCheckResponse: Codable {
    let success: Bool?
    let code: Int?
    let http: Int?
    let error: String?

    enum CodingKeys: String, CodingKey {
        case success, code, http, error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.success = try container.decodeIfPresent(Bool.self, forKey: .success)
        self.code = try container.decodeIfPresent(Int.self, forKey: .code)
        self.http = try container.decodeIfPresent(Int.self, forKey: .http)
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

enum ClearOutcome: Equatable {
    /// `rejected`: the server refused this clear for good (bad request, gone, no write access, no
    /// clear route); `topicWide` when every clear to the topic would get the same answer.
    case sent, failed, rejected(topicWide: Bool), rateLimited(retryAfter: TimeInterval), conditionLimited(RetryDirective)
}

/// Read-state clears share the server's per-IP request bucket (ntfy-me.com: 120 burst, one token
/// per 3 s) and its daily message quota with polls and publishes. Opening a topic with hundreds of
/// unread messages used to fire one PUT per message at once; most came back 429 and locked the
/// user's own polls out for minutes. Clears go out one at a time, spaced, and a 429 drops what is
/// queued for that server and pauses it for its Retry-After; other servers keep going.
/// Clears are best effort: local state never waits.
final class ClearPacer {
    /// Newest distinct sequences sent at once per read action; the rest wait in `ClearOutbox`.
    static let perAction = 10
    static let maxPending = 30
    static let spacing: TimeInterval = 1
    typealias Publish = (ClearRequest, @escaping (ClearOutcome) -> Void) -> Void
    var schedule: (TimeInterval, @escaping () -> Void) -> Void = { DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1) }
    var now: () -> Date = Date.init
    private struct Item {
        let request: ClearRequest; let publish: Publish; let first: Bool; let done: (Bool) -> Void
        var server: String { normalizeBaseUrl(request.baseUrl) }
    }
    private let lock = NSLock()
    private var pending: [Item] = []
    private var busy = false
    private var lastStart = Date.distantPast
    private let injectedCooldown: ServerCooldown?
    private lazy var cooldown = injectedCooldown ?? ServerCooldown(defaults: nil, now: { [weak self] in self?.now() ?? Date() })

    init(cooldown: ServerCooldown? = nil) { injectedCooldown = cooldown }

    /// `first` puts these ahead of the backlog: a notification response holds iOS's completion
    /// handler until its clear is sent, so it can't wait behind a topic's worth of clears.
    func send(_ requests: [ClearRequest], via publish: @escaping Publish, first: Bool = false,
              done: @escaping (ClearRequest, Bool) -> Void) {
        lock.lock()
        for request in requests { cooldown.requestChanged(server: request.baseUrl, kind: .clear) }
        let items = requests.map { request in Item(request: request, publish: publish, first: first) { done(request, $0) } }
        if first { pending.insert(contentsOf: items, at: 0) } else { pending += items }
        var overflow: [Item] = []
        var index = 0
        while pending.count > Self.maxPending, index < pending.count {
            if pending[index].first { index += 1 } else { overflow.append(pending.remove(at: index)) }
        }
        lock.unlock()
        overflow.forEach { $0.done(false) }
        pump()
    }

    private func pump() {
        lock.lock()
        let now = now()
        var paused: [Item] = []
        var ready: [Item] = []
        for item in pending {
            if cooldown.claim(server: item.server, manual: cooldown.hasNonTimeRefusal(server: item.server, kind: .clear), kind: .clear, consumingProbe: false) {
                ready.append(item)
            } else {
                paused.append(item)
            }
        }
        pending = ready
        guard !busy, !pending.isEmpty else { lock.unlock(); paused.forEach { $0.done(false) }; return }
        busy = true
        let wait = lastStart.addingTimeInterval(Self.spacing).timeIntervalSince(now)
        if wait > 0 {
            lock.unlock()
            paused.forEach { $0.done(false) }
            schedule(wait) { [self] in lock.lock(); busy = false; lock.unlock(); pump() }
            return
        }
        let item = pending.removeFirst()
        guard let attempt = cooldown.claimAttempt(server: item.server,
            manual: cooldown.hasNonTimeRefusal(server: item.server, kind: .clear), kind: .clear) else {
            busy = false
            lock.unlock()
            paused.forEach { $0.done(false) }
            item.done(false)
            pump()
            return
        }
        lastStart = now
        lock.unlock()
        paused.forEach { $0.done(false) }
        item.publish(item.request) { [self] outcome in
            lock.lock()
            busy = false
            var dropped: [Item] = []
            if outcome == .sent { cooldown.succeeded(server: item.server, attempt: attempt) }
            if case .rateLimited(let retryAfter) = outcome {
                let header = retryAfter.isFinite && retryAfter >= 0 ? String(Int(min(retryAfter, 3600))) : nil
                cooldown.limit(server: item.server, retryAfter: header, kind: .clear)
                dropped = pending.filter { $0.server == item.server }
                pending.removeAll { $0.server == item.server }
            }
            if case .conditionLimited(let directive) = outcome {
                switch directive {
                case .time(let delay): cooldown.limit(server: item.server, retryAfter: String(format: "%.0f", ceil(delay)), condition: "time", kind: .clear)
                case .stateChange: cooldown.limit(server: item.server, retryAfter: nil, condition: "state-change", kind: .clear)
                case .requestChange: cooldown.limit(server: item.server, retryAfter: nil, condition: "request-change", kind: .clear)
                }
                dropped = pending.filter { $0.server == item.server }
                pending.removeAll { $0.server == item.server }
            }
            lock.unlock()
            item.done(outcome == .sent)
            dropped.forEach { $0.done(false) }
            pump()
        }
    }
}

/// Read clears a server still owes us, kept across launches (issue #134). A read sends the newest
/// `ClearPacer.perAction` at once; everything else it read, and anything that failed (offline,
/// 429, app suspended), waits here until a drain sends it. Entries hold no credentials: the drain
/// reads them fresh, like `MarkAllReadPendingCommit`. Bounded per server, newest reads kept.
///
/// Pace: ntfy.sh gives a visitor 60 requests at once, refilled one per 5 s, and 250 messages a day
/// for anonymous use; each clear is a request and counts as a message (server.go `handleClear`
/// → `handleActionMessage` → `MessageAllowed`). Checked 2026-12-08 on docs.ntfy.sh (config,
/// publish "Limitations"), ntfy.sh/v1/tiers and ntfy main. A drain sends at most
/// `ClearPacer.perAction` per server every `drainInterval` (5 a minute, under half the refill, so
/// polls keep the rest), and the backlog stops at `dailyBudget` clears per server a day, so
/// clearing never uses up the day's publishing allowance.
final class ClearOutbox {
    struct Entry: Codable, Equatable {
        let baseUrl: String
        let topic: String
        let sequence: String
        let messageId: String?
        let readAt: Date
        var attempts: Int
        var server: String { normalizeBaseUrl(baseUrl) }
        var key: String { ClearOutbox.key(baseUrl: baseUrl, topic: topic, sequence: sequence) }
    }
    private struct State: Codable {
        var entries: [Entry] = []
        /// When each clear to a server went out, kept for a day: the daily budget.
        var sent: [String: [Date]] = [:]
    }

    static let shared = ClearOutbox(directory: SharedStateFile<Int>.sharedDirectory)
    static let perServerLimit = 500
    static let dailyBudget = 100
    static let drainInterval: TimeInterval = 120
    /// Plain failures (network, 5xx) before an entry is given up; 429s don't count.
    static let maxAttempts = 8
    static let fileName = "read-clear-outbox.json"

    var now: () -> Date = Date.init
    private let file: SharedStateFile<State>?
    private var memory = State()
    private let lock = NSLock()
    private var inFlight: Set<String> = []
    private var lastDrain: [String: Date] = [:]

    /// nil keeps the queue in memory only (in-memory stores, tests).
    init(directory: URL?) {
        file = directory.map { SharedStateFile(name: Self.fileName, directory: $0) }
    }

    static func key(baseUrl: String, topic: String, sequence: String) -> String {
        "\(normalizeBaseUrl(baseUrl))|\(topic)|\(sequence)"
    }

    var pending: [Entry] { read().entries }

    /// Owes these clears (newest first) ahead of older ones; an entry already owed keeps its place.
    func add(_ requests: [ClearRequest]) {
        guard !requests.isEmpty else { return }
        let readAt = now()
        change { state in
            let known = Set(state.entries.map(\.key))
            var seen = Set<String>()
            let fresh = requests.compactMap { request -> Entry? in
                let entry = Entry(baseUrl: request.baseUrl, topic: request.topic, sequence: request.sequence,
                                  messageId: request.messageId, readAt: readAt, attempts: 0)
                guard !known.contains(entry.key), seen.insert(entry.key).inserted else { return nil }
                return entry
            }
            guard !fresh.isEmpty else { return false }
            state.entries = fresh + state.entries
            var perServer: [String: Int] = [:]
            state.entries = state.entries.filter { entry in
                perServer[entry.server, default: 0] += 1
                return perServer[entry.server]! <= Self.perServerLimit
            }
            return true
        }
    }

    /// Marks these as being sent; returns the ones nobody else is sending.
    func claim(_ requests: [ClearRequest]) -> [ClearRequest] {
        lock.lock(); defer { lock.unlock() }
        return requests.filter { inFlight.insert(Self.key(baseUrl: $0.baseUrl, topic: $0.topic, sequence: $0.sequence)).inserted }
    }

    func release(_ request: ClearRequest) {
        lock.lock(); defer { lock.unlock() }
        inFlight.remove(Self.key(baseUrl: request.baseUrl, topic: request.topic, sequence: request.sequence))
    }

    /// What the server said: sent and refused clears leave the queue, failures stay for a later drain.
    func settle(_ request: ClearRequest, _ outcome: ClearOutcome) {
        let key = Self.key(baseUrl: request.baseUrl, topic: request.topic, sequence: request.sequence)
        let server = normalizeBaseUrl(request.baseUrl)
        let at = now()
        change { state in
            switch outcome {
            case .sent:
                state.entries.removeAll { $0.key == key }
                state.sent[server, default: []].append(at)
            case .rejected(let topicWide):
                // No write access, or a server without the clear route: every clear to this topic
                // would be refused the same way.
                state.entries.removeAll { topicWide ? ($0.server == server && $0.topic == request.topic) : $0.key == key }
            case .failed:
                guard let index = state.entries.firstIndex(where: { $0.key == key }) else { return false }
                state.entries[index].attempts += 1
                if state.entries[index].attempts >= Self.maxAttempts { state.entries.remove(at: index) }
            case .rateLimited, .conditionLimited:
                return false
            }
            return true
        }
    }

    func remove(_ entries: [Entry]) {
        guard !entries.isEmpty else { return }
        let keys = Set(entries.map(\.key))
        change { state in
            let before = state.entries.count
            state.entries.removeAll { keys.contains($0.key) }
            return state.entries.count != before
        }
    }

    /// The next entries to send, per server: at most `limit` each, only for a server whose last
    /// drain was `drainInterval` ago and that has daily budget left, never one already in flight.
    func due(limit: Int = ClearPacer.perAction) -> [[Entry]] {
        let state = read()
        let now = now()
        let dayAgo = now.addingTimeInterval(-24 * 60 * 60)
        lock.lock(); defer { lock.unlock() }
        var batches: [String: [Entry]] = [:]
        var order: [String] = []
        for entry in state.entries where !inFlight.contains(entry.key) {
            let server = entry.server
            if batches[server] == nil {
                if let last = lastDrain[server], now.timeIntervalSince(last) < Self.drainInterval { continue }
                let budget = Self.dailyBudget - (state.sent[server] ?? []).filter { $0 > dayAgo }.count
                guard budget > 0 else { continue }
                batches[server] = []
                order.append(server)
            }
            let budget = Self.dailyBudget - (state.sent[server] ?? []).filter { $0 > dayAgo }.count
            if batches[server]!.count < min(limit, budget) { batches[server]!.append(entry) }
        }
        for server in order { lastDrain[server] = now }
        return order.compactMap { batches[$0] }.filter { !$0.isEmpty }
    }

    private func read() -> State {
        guard let file else { lock.lock(); defer { lock.unlock() }; return memory }
        return file.read() ?? State()
    }

    private func change(_ body: (inout State) -> Bool) {
        let dayAgo = now().addingTimeInterval(-24 * 60 * 60)
        let prune: (inout State) -> Void = { state in
            for (server, times) in state.sent {
                let recent = times.filter { $0 > dayAgo }
                state.sent[server] = recent.isEmpty ? nil : recent
            }
        }
        guard let file else {
            lock.lock(); defer { lock.unlock() }
            if body(&memory) { prune(&memory) }
            return
        }
        let committed: Bool? = file.update { stored in
            var state = stored ?? State()
            guard body(&state) else { return (false, true) }
            prune(&state)
            stored = state
            return (true, true)
        }
        if committed == nil { Log.w("ClearOutbox", "Cannot update the read-clear queue; some clears may not be retried") }
    }
}

/// Snapshot captured on the store queue. Safe to use after the row is changed or deleted.
struct ClearRequest {
    let baseUrl: String
    let topic: String
    let sequence: String
    let user: ServerCredential?
    let messageId: String?
    init(baseUrl: String, topic: String, sequence: String, user: ServerCredential?, messageId: String? = nil) {
        self.baseUrl = baseUrl; self.topic = topic; self.sequence = sequence; self.user = user; self.messageId = messageId
    }
}

/// Optional ntfy publish metadata. File contents are raw request bytes, never multipart.
struct PublishOptions {
    // Stock ntfy's message limit is not advertised by /v1/account. Refuse larger text
    // explicitly instead of silently turning it into a file or truncating an attachment caption.
    static let maxTextBytes = 4096
    var clickURL = ""
    var attachmentURL = ""
    var filename = ""
    var delay = ""
    var markdown = false
    var fileURL: URL?
    var attachmentLimit: Int64?
    /// ntfy's `sequence_id` (sent as `X-Sequence-ID`): a question's request id, or the question an
    /// ack confirms. Empty sends none.
    var sequenceID = ""
    /// Action buttons. Inside the ciphertext on an encrypted topic, else an `Actions` header.
    var actions: [EncryptedPayload.ActionPayload] = []

    var hasAttachment: Bool { fileURL != nil || !attachmentURL.isEmpty }

    static func webURL(_ value: String) -> Bool {
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host != nil,
              url.user == nil, url.password == nil else { return false }
        return !value.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    /// /v1/account includes the logged-in tier's limit and the visitor's remaining storage.
    static func attachmentLimit(from data: Data) -> Int64? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let limits = object["limits"] as? [String: Any],
              let size = (limits["attachment_file_size"] as? NSNumber)?.int64Value, size > 0 else { return nil }
        if let stats = object["stats"] as? [String: Any],
           let remaining = (stats["attachment_total_size_remaining"] as? NSNumber)?.int64Value {
            return min(size, max(0, remaining))
        }
        return size
    }

    /// JSON with every non-ASCII character escaped (`\u00e9`), so a translated button label fits
    /// in an HTTP header as it is. ntfy reads an `Actions` header that starts with `[` as JSON.
    static func asciiJSON<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return nil }
        var out = ""
        for unit in text.utf16 {
            if unit < 0x20 || unit > 0x7E { out += String(format: "\\u%04x", unit) } else { out.unicodeScalars.append(Unicode.Scalar(unit)!) }
        }
        return out
    }

    static func header(_ value: String) -> String {
        // ntfy accepts RFC 2047 for Unicode headers and multiline attachment captions.
        if value.unicodeScalars.contains(where: { $0.value < 32 || $0.value > 126 }) {
            return "=?UTF-8?B?\(Data(value.utf8).base64EncodedString())?="
        }
        return value
    }
}

/// Lets exactly one of several racing callbacks through (a reply and the wake's cancellation, say).
final class Once {
    private let lock = NSLock()
    private var claimed = false

    /// True for the first caller only.
    @discardableResult
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !claimed else { return false }
        claimed = true
        return true
    }

    var isClaimed: Bool { lock.lock(); defer { lock.unlock() }; return claimed }
}

/// One background wake's budget: a monotonic deadline and a cancellation token, passed to every
/// request the wake starts (content polls, the bridge, its access checks). A request is started
/// only through `start`, which installs its cancellation before checking the time left, so none
/// can start after the wake ended or outlive it (review-130c C4).
final class WakeContext {
    private let deadlineUptime: TimeInterval
    private let uptime: () -> TimeInterval
    private let lock = NSLock()
    private var cancelled = false
    private var handlers: [UUID: () -> Void] = [:]
    /// Work running through `perform`, and what waits for it to end (`whenIdle`).
    private var active = 0
    private var idleWaiters: [() -> Void] = []

    init(deadline: TimeInterval, uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.uptime = uptime
        self.deadlineUptime = uptime() + deadline
    }

    /// Seconds left (0 once cancelled).
    var remaining: TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return cancelled ? 0 : max(0, deadlineUptime - uptime())
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    /// Ends the wake: every request started through it is cancelled, and none starts after.
    func cancel() {
        lock.lock()
        guard !cancelled else { lock.unlock(); return }
        cancelled = true
        let pending = handlers.values
        handlers = [:]
        lock.unlock()
        pending.forEach { $0() }
    }

    /// Runs `handler` when the wake ends (at once if it already has). Returns a token for `remove`.
    @discardableResult
    func onCancel(_ handler: @escaping () -> Void) -> UUID? {
        lock.lock()
        guard !cancelled else { lock.unlock(); handler(); return nil }
        let id = UUID()
        handlers[id] = handler
        lock.unlock()
        return id
    }

    func remove(_ id: UUID?) {
        guard let id else { return }
        lock.lock(); handlers[id] = nil; lock.unlock()
    }

    /// Runs `work` only while the wake is alive, and the wake's end waits for it (`whenIdle`): a
    /// response that lands after the deadline isn't saved, and one being saved at the deadline is
    /// finished before iOS is told the wake is done (FINDINGS-D1 Rank 1). Nil when the wake ended.
    func perform<T>(_ work: () -> T) -> T? {
        lock.lock()
        guard !cancelled else { lock.unlock(); return nil }
        active += 1
        lock.unlock()
        defer {
            lock.lock()
            active -= 1
            let waiters = active == 0 && cancelled ? idleWaiters : []
            if !waiters.isEmpty { idleWaiters = [] }
            lock.unlock()
            waiters.forEach { $0() }
        }
        return work()
    }

    /// Runs `then` once the wake has ended and no `perform` is running (at once if so already).
    func whenIdle(_ then: @escaping () -> Void) {
        lock.lock()
        guard cancelled, active > 0 else { lock.unlock(); then(); return }
        idleWaiters.append(then)
        lock.unlock()
    }

    /// Resumes `task` only if at least `minimum` seconds are left, with its cancellation already
    /// installed; a task resumed is cancelled when the wake ends. False when it wasn't started.
    func start(_ task: URLSessionTask, minimum: TimeInterval) -> Bool {
        let id = onCancel { [weak task] in task?.cancel() }
        guard id != nil, remaining >= minimum else { remove(id); return false }
        task.resume()
        return true
    }
}
