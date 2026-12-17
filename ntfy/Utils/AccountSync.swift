// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

extension Foundation.Notification.Name {
    /// A topic was subscribed, unsubscribed or renamed on this device. `object` is the base URL.
    /// Every signed-in account pushes the change to its saved-topic list, whichever server the topic is on.
    static let accountTopicsChangedLocally = Foundation.Notification.Name("accountTopicsChangedLocally")
}

enum AccountTopicsChange {
    static func announce(baseUrl: String?) {
        guard let baseUrl else { return }
        let normalized = normalizeBaseUrl(baseUrl)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .accountTopicsChangedLocally, object: normalized)
        }
    }
}

/// The account carries topics on every server (#195), as ntfy's own web app does. A topic is keyed
/// by its server and name: the topic URL, with the base URL spelled the way a subscription on this
/// device stores it (ntfy.sh aliases folded into https://ntfy.sh, the app's own aliases into its
/// canonical URL, no trailing slash).
enum AccountSyncKey {
    /// The server a device may subscribe to for an entry from the account, or nil. Only http(s) with
    /// a host, no login in the URL, no query or fragment: anything else is skipped, never removed.
    static func server(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        return normalizeBaseUrl(NtfyShAddress.ingress(trimmed))
    }

    static func make(server: String, topic: String) -> String { topicUrl(baseUrl: server, topic: topic) }

    /// Snapshots written before #195 are keyed by bare topic name and hold only the account's own
    /// server. Keys with a "/" are already topic URLs (a topic name never has one).
    static func migrate(_ snapshot: [String: String], home: String) -> [String: String] {
        var next: [String: String] = [:]
        for (key, name) in snapshot where !key.contains("/") && isValidTopicName(key) {
            next[make(server: normalizeBaseUrl(home), topic: key)] = name
        }
        for (key, name) in snapshot where key.contains("/") { next[key] = name }
        return next
    }
}

/// One topic in the account's list: where to subscribe, and every spelling of its server the list
/// holds, since the server matches a removal or rename against the spelling exactly.
struct AccountSyncEntry: Equatable {
    let server: String
    let topic: String
    let displayName: String?
    let spellings: [String]

    static func group(_ topics: [AccountTopic]) -> [String: AccountSyncEntry] {
        var entries: [String: AccountSyncEntry] = [:]
        for item in topics {
            guard isValidTopicName(item.topic), let server = AccountSyncKey.server(item.baseURL) else { continue }
            let key = AccountSyncKey.make(server: server, topic: item.topic)
            if let first = entries[key] {
                // The first entry's name wins, as before; every spelling is kept.
                guard !first.spellings.contains(item.baseURL) else { continue }
                entries[key] = AccountSyncEntry(server: server, topic: item.topic, displayName: first.displayName,
                                                spellings: first.spellings + [item.baseURL])
            } else {
                entries[key] = AccountSyncEntry(server: server, topic: item.topic, displayName: item.displayName, spellings: [item.baseURL])
            }
        }
        return entries
    }
}

/// One topic's step in a sync between this device and the account's saved-topic list.
/// Names are display names with "" for none.
enum AccountSyncAction: Equatable {
    case keep(name: String)
    case subscribeLocally(name: String)
    case unsubscribeLocally
    case addRemotely(name: String)
    case removeRemotely
    case renameLocally(name: String)
    case renameRemotely(name: String, remoteName: String)
}

/// The reconcile rule: a three-way merge of the account list (remote), this device's topics
/// (local) and the list both agreed on after the last sync (snapshot), each keyed by
/// `AccountSyncKey` (server and topic).
///
/// - On both: nothing, or a rename. A side whose name still matches the snapshot takes the other
///   side's name. With no snapshot (first sync), a name beats no name, otherwise remote wins.
/// - Only remote: added elsewhere (subscribe here), unless the snapshot had it, which means it was
///   unsubscribed here since (remove it from the list).
/// - Only local: subscribed here (save to the list), unless the snapshot had it, which means it was
///   removed from the list elsewhere (unsubscribe here).
///
/// Unlike the upstream web app, which drops every local topic missing from the list, nothing is
/// removed on the first sync: topics this device had before signing in are added to the account.
enum AccountSyncPlan {
    static func make(remote: [String: String], local: [String: String], snapshot: [String: String]) -> [String: AccountSyncAction] {
        var plan: [String: AccountSyncAction] = [:]
        for topic in Set(remote.keys).union(local.keys) {
            let previous = snapshot[topic]
            switch (remote[topic], local[topic]) {
            case let (r?, l?):
                if r == l {
                    plan[topic] = .keep(name: r)
                } else if let previous, l == previous {
                    plan[topic] = .renameLocally(name: r)
                } else if let previous, r == previous {
                    plan[topic] = .renameRemotely(name: l, remoteName: r)
                } else if previous == nil, r.isEmpty {
                    plan[topic] = .renameRemotely(name: l, remoteName: r)
                } else {
                    plan[topic] = .renameLocally(name: r)
                }
            case let (r?, nil):
                plan[topic] = previous == nil ? .subscribeLocally(name: r) : .removeRemotely
            case let (nil, l?):
                plan[topic] = previous == nil ? .addRemotely(name: l) : .unsubscribeLocally
            case (nil, nil):
                break
            }
        }
        return plan
    }

    /// The snapshot after applying `plan`, given which steps succeeded. A failed step leaves the
    /// state that makes the next sync try it again.
    static func snapshot(after plan: [String: AccountSyncAction], succeeded: Set<String>, previous: [String: String]) -> [String: String] {
        var next: [String: String] = [:]
        for (topic, action) in plan {
            let ok = succeeded.contains(topic)
            switch action {
            case .keep(let name):
                next[topic] = name
            case .subscribeLocally(let name), .addRemotely(let name):
                if ok { next[topic] = name }
            case .unsubscribeLocally, .removeRemotely:
                if !ok { next[topic] = previous[topic] }
            case .renameLocally(let name):
                next[topic] = ok ? name : previous[topic]
            case .renameRemotely(let name, let remoteName):
                next[topic] = ok ? name : remoteName
            }
        }
        return next
    }
}

/// What the app remembers about a signed-in account. The token itself lives in the server's
/// login (`Store.saveUser`, Keychain); this is the rest.
struct AccountRecord: Codable, Equatable {
    var username: String
    var syncTopic: String?
    /// Keyed by `AccountSyncKey`; an older build's bare topic names are read by `AccountSyncKey.migrate`.
    var snapshot: [String: String] = [:]
    /// Private topics this device made or got a vault key for. Sign-out removes them from the device.
    var privateTopics: [String]?
}

final class AccountRecords {
    static let shared = AccountRecords(defaults: .standard)
    private let defaults: UserDefaults
    private let key = "accountRecords.v1"

    init(defaults: UserDefaults) { self.defaults = defaults }

    func all() -> [String: AccountRecord] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: AccountRecord].self, from: data)) ?? [:]
    }

    func record(baseURL: String) -> AccountRecord? { all()[normalizeBaseUrl(baseURL)] }

    func set(_ record: AccountRecord?, baseURL: String) {
        var records = all()
        records[normalizeBaseUrl(baseURL)] = record
        defaults.set(try? JSONEncoder().encode(records), forKey: key)
    }

    private let deletedElsewhereKey = "accountDeletedElsewhere.v1"

    /// The username of an account the server said was deleted (40190) while this device was signed in,
    /// until the person has seen the notice. Outlives the account's record, which goes with it.
    func deletedElsewhere(baseURL: String) -> String? {
        (defaults.dictionary(forKey: deletedElsewhereKey) as? [String: String])?[normalizeBaseUrl(baseURL)]
    }

    func setDeletedElsewhere(_ username: String?, baseURL: String) {
        var all = (defaults.dictionary(forKey: deletedElsewhereKey) as? [String: String]) ?? [:]
        all[normalizeBaseUrl(baseURL)] = username
        defaults.set(all, forKey: deletedElsewhereKey)
    }

    private let capabilitiesKey = "accountCapabilities.v1"
    private let authPinsKey = "accountAuthPins.v1"

    /// Cached capabilities, decoded entry by entry: a bad entry drops only itself, and stock is
    /// never returned (it's never stored; old stock entries are dropped on read).
    func capabilities(baseURL: String) -> AccountCapabilities? {
        storedCapabilities()[AccountServerID.canonical(baseURL)]
    }

    func setCapabilities(_ capabilities: AccountCapabilities, baseURL: String) {
        guard capabilities != .stock else { return }
        var all = storedCapabilities()
        all[AccountServerID.canonical(baseURL)] = capabilities
        defaults.set(try? JSONEncoder().encode(all), forKey: capabilitiesKey)
        if capabilities.derivesAuthSecret { pinAuth(baseURL: baseURL) }
    }

    private func storedCapabilities() -> [String: AccountCapabilities] {
        guard let data = defaults.data(forKey: capabilitiesKey),
              let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [:] }
        var all: [String: AccountCapabilities] = [:]
        for (server, value) in raw {
            guard JSONSerialization.isValidJSONObject(value),
                  let entry = try? JSONSerialization.data(withJSONObject: value),
                  let capabilities = try? JSONDecoder().decode(AccountCapabilities.self, from: entry),
                  capabilities != .stock else { continue }
            all[AccountServerID.canonical(server)] = capabilities
        }
        if all.count != raw.count {
            // Migrate: drop stock and unreadable entries, keeping pins for any notif-auth-v1 ones.
            for (server, capabilities) in all where capabilities.derivesAuthSecret { pinAuth(baseURL: server, at: .distantPast) }
            defaults.set(try? JSONEncoder().encode(all), forKey: capabilitiesKey)
        }
        return all
    }

    /// What a typed password for this URL may become. Fails closed:
    /// - the app's own host in any form: exactly the canonical https origin derives; any other
    ///   spelling (http, a port, a path, userinfo, query) is refused, never passed through;
    /// - another host with a pin on the same scheme, host and port: derives with this URL's own
    ///   canonical salt, or is refused if the URL isn't a valid account server;
    /// - anything else: stock, the typed password as before (self-hosted http on a LAN included).
    enum Coverage: Equatable {
        case derive(server: String)
        case refuse(AccountError)
        case stock
    }

    func coverage(baseURL: String) -> Coverage {
        if AccountServerID.isOwnHost(baseURL) {
            return AccountServerID.isOwnOrigin(baseURL) ? .derive(server: HostedServer.canonicalBaseURL) : .refuse(.useOwnServerURL)
        }
        guard let origin = AccountServerID.origin(baseURL), pinnedOrigins().contains(where: { $0 == origin }) else { return .stock }
        guard let server = AccountServerID.validated(baseURL) else { return .refuse(.invalidRequest) }
        return .derive(server: server)
    }

    /// When this server first advertised notif-auth-v1 (any URL on the same origin counts). Kept
    /// apart from the cached capabilities as a plain date per server, so no change to either format
    /// can erase it. Once set, the origin never gets a typed password again. A cached
    /// notif-auth-v1 entry without a pin (an earlier build) counts as one. The app's own origin is
    /// pinned in code, so a fresh install or reinstall never probes it unpinned.
    func authPin(baseURL: String) -> Date? {
        switch coverage(baseURL: baseURL) {
        case .stock: return nil
        case .refuse, .derive:
            if AccountServerID.isOwnHost(baseURL) { return .distantPast }
            guard let origin = AccountServerID.origin(baseURL) else { return .distantPast }
            let pins = defaults.dictionary(forKey: authPinsKey) ?? [:]
            let dates = pins.compactMap { key, value in AccountServerID.origin(key).flatMap { $0 == origin ? value as? Date : nil } }
            return dates.min() ?? .distantPast
        }
    }

    private func pinnedOrigins() -> [(scheme: String, host: String, port: Int?)] {
        let pins = (defaults.dictionary(forKey: authPinsKey) ?? [:]).keys
        let cached = storedCapabilities().filter { $0.value.derivesAuthSecret }.keys
        return (Array(pins) + Array(cached)).compactMap(AccountServerID.origin)
    }

    func pinAuth(baseURL: String, at date: Date = Date()) {
        var pins = defaults.dictionary(forKey: authPinsKey) ?? [:]
        let key = AccountServerID.canonical(baseURL)
        guard pins[key] == nil else { return } // the first date stays
        pins[key] = date
        defaults.set(pins, forKey: authPinsKey)
    }
}

/// Watches the account's sync topic while the app is in the foreground, as the upstream web app
/// does, and calls `onSync` on `{"event":"sync"}`.
///
/// The sync topic is deliberately not a `Subscription` row. A row would be bound to FCM and the
/// notification service extension would show the sync event as a banner, and every topic list and
/// Inbox fetch would have to filter it out. A foreground stream needs none of that; the app also
/// syncs on launch, on becoming active and after local changes, so nothing is missed while closed.
final class AccountSyncStream: NSObject, URLSessionDataDelegate {
    private let baseURL: String
    private let topic: String
    private let credential: ServerCredential
    private let api: ApiService
    private let onSync: () -> Void
    private let queue = DispatchQueue(label: "notif.account-sync-stream")
    private var session: URLSession?
    private var buffer = Data()
    private var running = false
    private var backoff: TimeInterval = 5
    private let redirect: ServerCredentialRedirectDelegate

    init(baseURL: String, topic: String, credential: ServerCredential, api: ApiService = .shared, onSync: @escaping () -> Void) {
        self.baseURL = baseURL
        self.topic = topic
        self.credential = credential
        self.api = api
        self.onSync = onSync
        self.redirect = ServerCredentialRedirectDelegate(baseUrl: baseURL, credentialStore: KeychainCredentialStore.shared)
    }

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            connect()
        }
    }

    func stop() {
        queue.async { [self] in
            running = false
            session?.invalidateAndCancel()
            session = nil
        }
    }

    private func connect() {
        guard running, let url = URL(string: topicUrl(baseUrl: baseURL, topic: topic) + "/json") else { return }
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 120 // Servers send a keepalive every 45 s by default.
        configuration.timeoutIntervalForResource = 24 * 3600
        let operationQueue = OperationQueue()
        operationQueue.underlyingQueue = queue
        operationQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: operationQueue)
        self.session = session
        buffer.removeAll()
        session.dataTask(with: api.newRequest(url: url, baseUrl: baseURL, user: credential)).resume()
    }

    static func isSyncEvent(line: Data) -> Bool {
        struct Message: Decodable { let event: String?; let message: String? }
        struct Inner: Decodable { let event: String? }
        guard let message = try? JSONDecoder().decode(Message.self, from: line),
              message.event == "message", let body = message.message?.data(using: .utf8),
              let inner = try? JSONDecoder().decode(Inner.self, from: body) else { return false }
        return inner.event == "sync"
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
        if ok { backoff = 5 }
        completionHandler(ok ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<newline]
            buffer.removeSubrange(buffer.startIndex...newline)
            if Self.isSyncEvent(line: Data(line)) { onSync() }
        }
        if buffer.count > 256 * 1024 { buffer.removeAll() } // A sync topic never carries big lines.
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        redirect.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        guard running, session === self.session else { return }
        let delay = backoff
        backoff = min(backoff * 2, 300)
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.running else { return }
            self.onSync() // Catch up on anything sent while disconnected.
            self.connect()
        }
    }
}

/// The one gate for user credentials typed into the app's other login screens (a server's sign-in,
/// a protected topic's login). On a server pinned to notif-auth-v1 the account password never goes
/// out: it becomes the derived auth secret before it is checked, stored or sent.
enum AccountCredentialGate {
    /// Throws when the URL is our own server spelled any other way, or a pinned origin's URL that
    /// isn't a valid account server: the typed password must not go out, and there is no salt.
    static func prepare(_ credential: ServerCredential, baseURL: String,
                        records: AccountRecords = AccountRecords(defaults: .standard),
                        iterations: UInt32 = AccountCrypto.authIterations) throws -> ServerCredential {
        guard case .basic(let username, let password) = credential else { return credential }
        switch records.coverage(baseURL: baseURL) {
        case .stock:
            return credential
        case .refuse(let error):
            throw error
        case .derive(let server):
            guard let secret = AccountCrypto.authSecret(password: password, baseURL: server, username: username,
                                                        iterations: iterations) else { throw AccountError.invalidRequest }
            return .basic(username: username, password: secret)
        }
    }

    /// `prepare` with the key derivation (600 000 PBKDF2 rounds) off the main thread. The coverage
    /// check runs on the caller's thread first, so nothing reaches the network before it.
    static func prepareOffMain(_ credential: ServerCredential, baseURL: String,
                               records: AccountRecords = AccountRecords(defaults: .standard),
                               iterations: UInt32 = AccountCrypto.authIterations) async throws -> ServerCredential {
        guard case .basic(let username, let password) = credential else { return credential }
        switch records.coverage(baseURL: baseURL) {
        case .stock:
            return credential
        case .refuse(let error):
            throw error
        case .derive(let server):
            let secret = try await CryptoWork.run {
                AccountCrypto.authSecret(password: password, baseURL: server, username: username, iterations: iterations)
            }
            guard let secret else { throw AccountError.invalidRequest }
            return .basic(username: username, password: secret)
        }
    }

    /// On a server that derives the secret, the username is part of its salt: a stored secret
    /// can't follow a new username, so changing it needs the password typed again.
    static func usernameChangeNeedsPassword(from old: String, to new: String, baseURL: String,
                                            records: AccountRecords = AccountRecords(defaults: .standard)) -> Bool {
        guard old != new else { return false }
        if case .stock = records.coverage(baseURL: baseURL) { return false }
        return true
    }

    static let reenterPasswordMessage = String(localized: "Enter the password again to change the username for this server.")

    static func message(for error: Error) -> String {
        if (error as? AccountError) == .useOwnServerURL {
            return String(localized: "Use https://ntf-ai.app for your notif account.")
        }
        return String(localized: "This server address can't be used with an account. Remove anything after the server name and try again.")
    }
}
