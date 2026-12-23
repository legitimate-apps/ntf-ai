// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CryptoKit
import XCTest
@testable import ntfy

/// An in-process ntfy account server (stock routes plus the notif additions), behind a URLProtocol.
private final class FakeAccountServer {
    static var current = FakeAccountServer()

    var capabilities: String? = #"{"version":1,"auth_kdf":"notif-auth-v1","vault":true,"recovery":true,"private_mint":true,"agent_scope":true}"#
    var capabilitiesStatus = 200
    var vaultSupported = true
    var reservationsAllowed = true
    /// A notif server that couldn't read key scopes leaves "tokens" out of GET /v1/account (fails closed).
    var omitTokens = false
    var passwords: [String: String] = [:]
    var tokens: [String: String] = [:]
    /// Tokens of deleted accounts: ntf-ai.app answers them 401 40190 for 30 days. Stock ntfy doesn't.
    var deletedTokens: Set<String> = []
    var sendsAccountDeleted = true
    var subscriptions: [String: [(topic: String, name: String?)]] = [:]
    /// Saved topics on other servers, kept as the real server keeps them: the base URL exactly as sent.
    var elsewhere: [String: [(base: String, topic: String, name: String?)]] = [:]
    var reservations: [String: [String]] = [:]
    var recoverySecrets: [String: String] = [:]
    var vault: [String: (data: Data, etag: String)] = [:]
    /// Runs before the next vault PUT is applied: lets a test change the vault "from another device".
    var beforeVaultPut: (() -> Void)?
    var requests: [(method: String, path: String, auth: String?, body: [String: Any])] = []
    private var counter = 0

    private func next() -> Int { counter += 1; return counter }

    /// Server ETags are quoted 32-hex strings; the client must send them back byte for byte.
    func setVault(_ data: Data, user: String) {
        vault[user] = (data, "\"" + String(format: "%032x", next()) + "\"")
    }
    var mintLimit = 10
    var recoveryFails = false
    /// 500 leaves the outcome unknown; a 4xx is a definite refusal.
    var recoveryFailStatus = 500
    /// Leave the ETag off vault reads.
    var omitETag = false
    /// The next N vault writes fail with 500.
    var vaultPutFailures = 0
    var onRecoveryPut: (() -> Void)?
    /// Called before a request is handled, outside the state lock.
    var hold: ((URLRequest) -> Void)?
    /// Called after a request is handled and before its answer is delivered, outside the lock.
    var holdAnswer: ((URLRequest) -> Void)?
    /// The next request to this path is carried out, then its answer is lost: the app sees a 503.
    var loseAnswerTo: String?
    var recoverRateLimited = false
    /// Accounts this network may still make; past it every sign-up gets 42906, also for a name that exists.
    var signUpsLeft = Int.max
    /// Set vaultPutFailures to this once a recovery secret is accepted.
    var vaultPutFailuresAfterRecoveryPut = 0
    var tokenScopes: [String: String] = [:]
    /// No connection: every request fails with 503.
    var down = false
    var vaultGetFails = false
    /// GET /v1/account names this account instead of the token's.
    var accountNameOverride: String?
    var mintNeedsTier = false

    func handle(_ request: URLRequest, body: Data) -> (Int, [String: String], Data) {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        let auth = request.value(forHTTPHeaderField: "Authorization")
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        requests.append((method, path, auth, json))
        if down { return (503, [:], Data()) }
        func ok(_ object: Any = ["success": true], status: Int = 200) -> (Int, [String: String], Data) {
            (status, ["Content-Type": "application/json"], try! JSONSerialization.data(withJSONObject: object))
        }
        func fail(_ status: Int, _ code: Int) -> (Int, [String: String], Data) {
            ok(["code": code, "http": status, "error": "e"], status: status)
        }
        var user: String?
        if let auth, auth.hasPrefix("Bearer ") {
            let token = String(auth.dropFirst(7))
            if sendsAccountDeleted, deletedTokens.contains(token) { return fail(401, 40190) }
            user = tokens[token]
        }
        if let auth, auth.hasPrefix("Basic "), let raw = Data(base64Encoded: String(auth.dropFirst(6))),
           let pair = String(data: raw, encoding: .utf8), let colon = pair.firstIndex(of: ":") {
            let name = String(pair[..<colon]), password = String(pair[pair.index(after: colon)...])
            if passwords[name] == password { user = name } else { return fail(401, 40101) }
        }
        let messagingOnly = auth.map { $0.hasPrefix("Bearer ") && tokenScopes[String($0.dropFirst(7))] == "messaging" } ?? false
        let openToMessaging: Set<String> = ["/v1/health", "/v1/config", "/v1/ntf-ai/account-capabilities", "/v1/ntfyme/capabilities"]
        if messagingOnly, path.hasPrefix("/v1/"), !(method == "GET" && path == "/v1/account"), !openToMessaging.contains(path) {
            return fail(403, 40391)
        }
        if recoverRateLimited, method == "POST", path == "/v1/account/recover" { return fail(429, 42909) }
        switch (method, path) {
        case ("GET", "/v1/ntf-ai/account-capabilities"):
            return capabilities.map { (capabilitiesStatus, [:], Data($0.utf8)) } ?? fail(404, 40401)
        case ("POST", "/v1/account"):
            if signUpsLeft <= 0 { return fail(429, 42906) }
            let name = json["username"] as? String ?? ""
            if passwords[name] != nil { return fail(409, 40901) }
            signUpsLeft -= 1
            passwords[name] = json["password"] as? String
            return ok()
        default: break
        }
        if method == "POST", path == "/v1/account/recover" {
            let name = json["username"] as? String ?? ""
            guard let secret = recoverySecrets[name], secret == json["recovery_secret"] as? String else { return fail(401, 40101) }
            passwords[name] = json["new_password"] as? String
            tokens = tokens.filter { $0.value != name }
            return ok()
        }
        guard let user else { return fail(401, 40101) }
        switch (method, path) {
        case ("POST", "/v1/account/token"):
            let token = "tk_\(next())"
            tokens[token] = user
            tokenScopes[token] = json["ntf_ai_scope"] as? String
            return ok(["token": token, "label": json["label"] ?? "", "expires": json["expires"] ?? 0])
        case ("DELETE", "/v1/account/token"):
            let token = request.value(forHTTPHeaderField: "X-Token") ?? String(auth!.dropFirst(7))
            tokens[token] = nil
            return ok()
        case ("GET", "/v1/account"):
            let subs = (subscriptions[user] ?? []).map { ["base_url": "https://acct.invalid", "topic": $0.topic, "display_name": $0.name as Any] }
                + (elsewhere[user] ?? []).map { ["base_url": $0.base, "topic": $0.topic, "display_name": $0.name as Any] }
            let toks = tokens.filter { $0.value == user }.keys.sorted().map { ["token": $0, "label": "x"] }
            return ok(["username": accountNameOverride ?? user, "role": "user", "sync_topic": "st_\(user)", "subscriptions": subs,
                       "reservations": (reservations[user] ?? []).map { ["topic": $0, "everyone": "deny-all"] },
                       "limits": ["reservations": reservationsAllowed ? 5 : 0], "tokens": messagingOnly || omitTokens ? nil : toks as Any?])
        case ("POST", "/v1/account/password"):
            guard passwords[user] == json["password"] as? String else { return fail(400, 40026) }
            passwords[user] = json["new_password"] as? String
            return ok()
        case ("DELETE", "/v1/account"):
            guard passwords[user] == json["password"] as? String else { return fail(400, 40026) }
            passwords[user] = nil
            deletedTokens.formUnion(tokens.filter { $0.value == user }.keys)
            tokens = tokens.filter { $0.value != user }
            return ok()
        case ("POST", "/v1/account/subscription"):
            if let other = json["base_url"] as? String, other != "https://acct.invalid" {
                let topic = json["topic"] as! String
                if elsewhere[user, default: []].contains(where: { $0.base == other && $0.topic == topic }) { return fail(409, 40903) }
                elsewhere[user, default: []].append((other, topic, json["display_name"] as? String))
                return ok()
            }
            subscriptions[user, default: []].append((json["topic"] as! String, json["display_name"] as? String))
            return ok()
        case ("PATCH", "/v1/account/subscription"):
            let topic = json["topic"] as! String
            if let other = json["base_url"] as? String, other != "https://acct.invalid" {
                guard elsewhere[user]?.contains(where: { $0.base == other && $0.topic == topic }) == true else { return fail(404, 40401) }
                elsewhere[user] = elsewhere[user]?.map { $0.base == other && $0.topic == topic ? (other, topic, json["display_name"] as? String) : $0 }
                return ok()
            }
            subscriptions[user] = subscriptions[user]?.map { $0.topic == topic ? (topic, json["display_name"] as? String) : $0 }
            return ok()
        case ("DELETE", "/v1/account/subscription"):
            let topic = request.value(forHTTPHeaderField: "X-Topic")
            if let other = request.value(forHTTPHeaderField: "X-BaseURL"), other != "https://acct.invalid" {
                elsewhere[user]?.removeAll { $0.base == other && $0.topic == topic }
                return ok()
            }
            subscriptions[user]?.removeAll { $0.topic == topic }
            return ok()
        case ("POST", "/v1/account/reservation"):
            guard reservationsAllowed else { return fail(401, 40101) }
            reservations[user, default: []].append(json["topic"] as! String)
            return ok()
        case ("POST", "/v1/ntf-ai/private-topics"):
            if mintNeedsTier { return fail(401, 40101) }
            if (reservations[user]?.count ?? 0) >= mintLimit { return fail(429, 42907) }
            let topic = "p-" + VaultCrypto.randomBytes(16).map { String(format: "%02x", $0) }.joined()
            reservations[user, default: []].append(topic)
            return ok(["topic": topic], status: 201)
        case ("PUT", "/v1/account/recovery"):
            onRecoveryPut?()
            if recoveryFails { return fail(recoveryFailStatus, recoveryFailStatus * 100 + 1) }
            guard let password = json["password"] as? String, password == passwords[user] else { return fail(401, 40101) }
            recoverySecrets[user] = json["recovery_secret"] as? String
            vaultPutFailures = vaultPutFailuresAfterRecoveryPut
            vaultPutFailuresAfterRecoveryPut = 0
            return ok()
        case ("GET", "/v1/account/vault"):
            guard vaultSupported else { return fail(404, 40401) }
            if vaultGetFails { return fail(500, 50001) }
            guard let stored = vault[user] else { return (204, [:], Data()) }
            return (200, omitETag ? [:] : ["ETag": stored.etag], stored.data)
        case ("PUT", "/v1/account/vault"):
            guard vaultSupported else { return fail(404, 40401) }
            beforeVaultPut?()
            beforeVaultPut = nil
            if vaultPutFailures > 0 { vaultPutFailures -= 1; return fail(500, 50001) }
            let create = request.value(forHTTPHeaderField: "If-None-Match") == "*"
            let match = request.value(forHTTPHeaderField: "If-Match")
            if !create && match == nil { return fail(428, 42890) }
            if body.isEmpty { return fail(400, 40001) }
            if body.count > 64 * 1024 { return fail(413, 41390) }
            if create, vault[user] != nil { return fail(412, 41201) }
            if let match, match != "*", match != vault[user]?.etag { return fail(412, 41201) }
            setVault(body, user: user)
            return (create ? 201 : 204, ["ETag": vault[user]!.etag], Data())
        default:
            if method == "DELETE", path.hasPrefix("/v1/account/reservation/") {
                let topic = String(path.dropFirst("/v1/account/reservation/".count))
                reservations[user]?.removeAll { $0 == topic }
                return ok()
            }
            return fail(404, 40401)
        }
    }
}

private final class FakeAccountProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "acct.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                body.append(buffer, count: read)
            }
            stream.close()
        }
        // Answered off the loading thread, so a test can hold one request while others go through.
        let request = self.request
        FakeAccountProtocol.queue.async {
            let server = FakeAccountServer.current
            server.hold?(request)
            FakeAccountProtocol.lock.lock()
            var (status, headers, data) = server.handle(request, body: body)
            if let path = server.loseAnswerTo, path == request.url?.path {
                server.loseAnswerTo = nil
                (status, headers, data) = (503, [:], Data())
            }
            FakeAccountProtocol.lock.unlock()
            server.holdAnswer?(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: data)
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
    /// Requests run concurrently; the lock serializes the fake server's state, and `hold` runs
    /// outside it so a test can park one request while others go through.
    static let queue = DispatchQueue(label: "FakeAccountProtocol", attributes: .concurrent)
    static let lock = NSLock()
}

private final class MemoryKeyStore: AccountKeyStoring {
    var keys: [String: Data] = [:]
    var failWrites = false
    func masterKey(account: String) -> Data? { keys[account] }
    func setMasterKey(_ key: Data, account: String) -> Bool {
        guard !failWrites else { return false }
        keys[account] = key
        return true
    }
    func deleteMasterKey(account: String) -> Bool { keys[account] = nil; return true }
}

final class AccountsCoreTests: XCTestCase {
    private let lowIterations: ClosedRange<UInt32> = 1_000...10_000_000
    private let base = "https://acct.invalid"
    private var server: FakeAccountServer { FakeAccountServer.current }
    private var urlSession: URLSession!
    private let api = ApiService(credentialStore: InMemoryCredentialStore())

    override func setUp() {
        super.setUp()
        FakeAccountServer.current = FakeAccountServer()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeAccountProtocol.self]
        urlSession = URLSession(configuration: configuration)
    }

    override func tearDown() {
        urlSession.invalidateAndCancel()
        super.tearDown()
    }

    private func client(_ credential: ServerCredential? = nil) -> AccountClient {
        AccountClient(baseURL: base, credential: credential, api: api, session: urlSession)
    }

    private struct Device {
        let store: Store
        let keys: MemoryKeyStore
        let session: AccountSession
    }

    @MainActor
    private func device(keys: MemoryKeyStore = MemoryKeyStore(),
                        defaults: UserDefaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!,
                        store: Store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())) -> Device {
        let api = self.api, urlSession = self.urlSession!
        let session = AccountSession(
            baseURL: base, store: store, records: AccountRecords(defaults: defaults), keyStore: keys,
            makeClient: { AccountClient(baseURL: $0, credential: $1, api: api, session: urlSession) },
            subscribeLocally: { _ = store.saveSubscription(baseUrl: $0, topic: $1) },
            unsubscribeLocally: { _ = store.delete(subscription: $0) },
            iterations: 1_000, authIterations: 1_000, deviceLabel: "test", watchSyncTopic: false)
        return Device(store: store, keys: keys, session: session)
    }

    private func localTopics(_ store: Store) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (store.getSubscriptions() ?? []).compactMap { sub in
            sub.topic.map { ($0, sub.customDisplayName ?? "") }
        })
    }

    // MARK: Reconcile plan

    func testFirstSyncMergesBothSidesAndRemoteNameWins() {
        let plan = AccountSyncPlan.make(remote: ["a": "Alpha", "b": ""], local: ["b": "Bee", "c": ""], snapshot: [:])
        XCTAssertEqual(plan["a"], .subscribeLocally(name: "Alpha"))
        XCTAssertEqual(plan["c"], .addRemotely(name: ""))
        // No snapshot, remote unnamed: the local name goes up rather than being wiped.
        XCTAssertEqual(plan["b"], .renameRemotely(name: "Bee", remoteName: ""))
    }

    func testLaterSyncPropagatesRemovalsAndRenamesFromWhicheverSideChanged() {
        let snapshot = ["gone-remote": "", "gone-local": "", "renamed-here": "Old", "renamed-there": "Old", "same": "S"]
        let plan = AccountSyncPlan.make(
            remote: ["gone-local": "", "renamed-here": "Old", "renamed-there": "New", "same": "S"],
            local: ["gone-remote": "", "renamed-here": "Mine", "renamed-there": "Old", "same": "S"],
            snapshot: snapshot)
        XCTAssertEqual(plan["gone-remote"], .unsubscribeLocally)
        XCTAssertEqual(plan["gone-local"], .removeRemotely)
        XCTAssertEqual(plan["renamed-here"], .renameRemotely(name: "Mine", remoteName: "Old"))
        XCTAssertEqual(plan["renamed-there"], .renameLocally(name: "New"))
        XCTAssertEqual(plan["same"], .keep(name: "S"))
    }

    func testFailedStepsKeepTheOldSnapshotSoTheyRetry() {
        let plan: [String: AccountSyncAction] = ["a": .addRemotely(name: "A"), "b": .removeRemotely, "c": .keep(name: "")]
        let next = AccountSyncPlan.snapshot(after: plan, succeeded: ["c"], previous: ["b": ""])
        XCTAssertNil(next["a"], "an add that failed must not be remembered as agreed, or the next sync would unsubscribe it")
        XCTAssertEqual(next["b"], "", "a removal that failed stays in the snapshot so it is retried")
        XCTAssertEqual(next["c"], "")
    }

    func testOnlySyncEventsOnTheSyncTopicTriggerASync() {
        XCTAssertTrue(AccountSyncStream.isSyncEvent(line: Data(#"{"event":"message","message":"{\"event\":\"sync\"}"}"#.utf8)))
        XCTAssertFalse(AccountSyncStream.isSyncEvent(line: Data(#"{"event":"keepalive"}"#.utf8)))
        XCTAssertFalse(AccountSyncStream.isSyncEvent(line: Data(#"{"event":"message","message":"sync"}"#.utf8)))
    }

    // MARK: Vault crypto

    func testVaultOpensWithPasswordOrRecoveryCodeAndRejectsWrongOnes() throws {
        let created = try VaultCrypto.create(password: "pw", contents: VaultContents(v: 1, topics: ["u": "k"]), iterations: 1_000)
        XCTAssertEqual(try VaultCrypto.unwrap(created.blob, password: "pw", iterationRange: lowIterations), created.masterKey)
        XCTAssertThrowsError(try VaultCrypto.unwrap(created.blob, password: "nope", iterationRange: lowIterations)) { XCTAssertEqual($0 as? VaultError, .wrongPassword) }
        let typed = created.recoveryCode.lowercased().replacingOccurrences(of: "0", with: "o")
        XCTAssertEqual(try VaultCrypto.unwrap(created.blob, recoveryCode: typed), created.masterKey)
        XCTAssertThrowsError(try VaultCrypto.unwrap(created.blob, recoveryCode: VaultCrypto.newRecoveryCode())) {
            XCTAssertEqual($0 as? VaultError, .wrongRecoveryCode)
        }
        XCTAssertEqual(try VaultCrypto.open(created.blob, masterKey: created.masterKey).topics, ["u": "k"])
    }

    func testRecoveryCodeIs125BitsInFiveGroupsOfFiveAndItsTwoKeysDiffer() {
        let code = VaultCrypto.newRecoveryCode()
        XCTAssertEqual(VaultCrypto.normalizeRecoveryCode(code).count, 25)
        XCTAssertEqual(code.components(separatedBy: "-").map(\.count), [5, 5, 5, 5, 5])
        XCTAssertEqual(VaultCrypto.validRecoveryCode(code), code.replacingOccurrences(of: "-", with: ""))
        // Forgiving: case, spaces, dashes, O for 0, I and L for 1. Exactly 25 characters.
        XCTAssertEqual(VaultCrypto.validRecoveryCode("abcde fghij-klmno pqrst  vwxyz"), "ABCDEFGH1JK1MN0PQRSTVWXYZ")
        XCTAssertNil(VaultCrypto.validRecoveryCode(String(repeating: "A", count: 24)))
        XCTAssertNil(VaultCrypto.validRecoveryCode(String(repeating: "A", count: 26)))
        XCTAssertNil(VaultCrypto.validRecoveryCode(String(repeating: "A", count: 24) + "U"), "U is not Crockford")
        let seen = Set((0..<200).flatMap { _ in VaultCrypto.normalizeRecoveryCode(VaultCrypto.newRecoveryCode()) })
        XCTAssertEqual(seen.count, 32, "every symbol turns up")
        let wrap = AccountCrypto.recoveryWrapKey(code: code).withUnsafeBytes { Data($0) }
        XCTAssertNotEqual(TopicEncryption.base64urlEncode(wrap), AccountCrypto.recoveryAuth(code: code))
    }

    func testTamperedVaultIsRejected() throws {
        let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
        var object = try JSONSerialization.jsonObject(with: created.blob) as! [String: Any]
        var data = Data(base64Encoded: object["data"] as! String)!
        data[data.count - 1] ^= 1
        object["data"] = data.base64EncodedString()
        let tampered = try JSONSerialization.data(withJSONObject: object)
        XCTAssertThrowsError(try VaultCrypto.open(tampered, masterKey: created.masterKey)) { XCTAssertEqual($0 as? VaultError, .tampered) }
        XCTAssertThrowsError(try VaultCrypto.seal(VaultContents(), into: created.blob, masterKey: SymmetricKey(size: .bits256)))
    }

    func testAuthSecretIsDeterministicAndBoundToServerAndUsername() {
        let a = AccountCrypto.authSecret(password: "pw", baseURL: "https://acct.invalid/", username: "Alex", iterations: 1_000)
        XCTAssertEqual(a, AccountCrypto.authSecret(password: "pw", baseURL: "https://acct.invalid", username: "alex", iterations: 1_000))
        XCTAssertNotEqual(a, AccountCrypto.authSecret(password: "pw", baseURL: "https://other.invalid", username: "alex", iterations: 1_000))
        XCTAssertNotEqual(a, "pw")
        XCTAssertEqual(a.map { Data(TopicEncryption.base64urlDecode($0) ?? Data()).count }, 32)
    }

    /// Reports how long the real 600 000-iteration PBKDF2 takes here (the contract asks to flag > ~1 s).
    func testMeasureAuthSecretAtContractIterations() {
        let start = Date()
        XCTAssertNotNil(AccountCrypto.authSecret(password: "correct horse", baseURL: base, username: "alex"))
        print("PBKDF2-SHA256 600k: \(String(format: "%.3f", Date().timeIntervalSince(start))) s")
    }

    // MARK: Vault over HTTP

    func testVaultUpdateRetriesAfterAnotherDeviceWrote() async throws {
        server.passwords["alex"] = "x"
        server.tokens["tk"] = "alex"
        let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
        server.setVault(created.blob, user: "alex")
        let vault = AccountVault(remote: VaultRemote(client: client(.accessToken("tk"))), masterKey: created.masterKey)
        server.beforeVaultPut = { [server] in
            let other = try! VaultCrypto.seal(VaultContents(v: 1, topics: ["other": "1"]), into: server.vault["alex"]!.data, masterKey: created.masterKey)
            server.setVault(other, user: "alex")
        }
        try await vault.update { $0.topics["mine"] = "2" }
        XCTAssertEqual(try VaultCrypto.open(server.vault["alex"]!.data, masterKey: created.masterKey).topics, ["other": "1", "mine": "2"])
        XCTAssertEqual(server.requests.filter { $0.method == "PUT" }.count, 2)
    }

    func testStockServerVaultReads404AsUnsupported() async throws {
        server.vaultSupported = false
        server.tokens["tk"] = "alex"
        let fetched = try await VaultRemote(client: client(.accessToken("tk"))).fetch()
        XCTAssertEqual(fetched, .unsupported)
    }

    // MARK: Session flows

    @MainActor
    func testSignUpOnNotifServerNeverSendsTheTypedPasswordAndRegistersRecovery() async throws {
        let phone = device()
        let code = try await phone.session.signUp(username: "alex", password: "typed-password")
        XCTAssertNotNil(code)
        let secret = AccountCrypto.authSecret(password: "typed-password", baseURL: base, username: "alex", iterations: 1_000)
        XCTAssertEqual(server.passwords["alex"], secret)
        for request in server.requests {
            XCTAssertFalse(request.body.values.contains { ($0 as? String) == "typed-password" }, request.path)
            XCTAssertFalse(request.auth?.contains(Data("alex:typed-password".utf8).base64EncodedString()) ?? false)
        }
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code!))
        XCTAssertEqual(phone.session.vaultState, .ready)
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: code!))
    }

    @MainActor
    func testStockServerSendsTypedPasswordAndRunsWithoutVault() async throws {
        server.capabilities = nil
        server.vaultSupported = false
        let phone = device()
        let code = try await phone.session.signUp(username: "alex", password: "typed")
        XCTAssertNil(code)
        XCTAssertEqual(server.passwords["alex"], "typed")
        XCTAssertEqual(phone.session.vaultState, .unsupported)
        XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/vault" })
        // Private topics fall back to a client-chosen name, stock reservation and a per-device key.
        let topic = try await phone.session.createPrivateTopic(displayName: "Secret")
        XCTAssertEqual(topic.keyStorage, .thisDeviceOnly)
        XCTAssertEqual(topic.topic.count, 32)
        XCTAssertEqual(server.reservations["alex"], [topic.topic])
        let row = try XCTUnwrap(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
        guard case .on = phone.store.encryptionPasswordState(for: row) else { return XCTFail("topic not encrypted") }
    }

    @MainActor
    func testStockServerWithoutReservationsSaysWhyPrivateTopicsAreUnavailable() async throws {
        server.capabilities = nil
        server.vaultSupported = false
        server.reservationsAllowed = false
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "typed")
        XCTAssertEqual(phone.session.privateTopicAvailability, .unavailable(.noReservations))
    }

    @MainActor
    func testPrivateTopicOnNotifServerIsServerMintedAndReachesASecondDevice() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: "Bank")
        XCTAssertTrue(topic.topic.hasPrefix("p-"))
        XCTAssertEqual(topic.keyStorage, .accountVault)
        XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/reservation" }, "notif servers mint; the client never reserves a name")
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.topic), [topic.topic])

        let ipad = device()
        try await ipad.session.signIn(username: "alex", password: "pw")
        XCTAssertEqual(localTopics(ipad.store)[topic.topic], "Bank")
        let row = try XCTUnwrap(ipad.store.getSubscription(baseUrl: base, topic: topic.topic))
        let phoneRow = try XCTUnwrap(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
        XCTAssertEqual(ipad.store.encryptionPasswordState(for: row), phone.store.encryptionPasswordState(for: phoneRow))
    }

    @MainActor
    func testNotifServerWithoutVaultKeepsPrivateKeyOnThisDevice() async throws {
        server.vaultSupported = false
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertEqual(phone.session.vaultState, .unsupported)
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        XCTAssertEqual(topic.keyStorage, .thisDeviceOnly)
    }

    @MainActor
    func testPasswordChangeRewrapsOnlyTheMasterKey() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "old")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let before = try XCTUnwrap(server.vault["alex"]?.data)
        try await phone.session.changePassword(current: "old", new: "new")
        let after = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertThrowsError(try VaultCrypto.unwrap(after, password: "old", iterationRange: lowIterations))
        let key = try VaultCrypto.unwrap(after, password: "new", iterationRange: lowIterations)
        XCTAssertEqual(key, try VaultCrypto.unwrap(before, password: "old", iterationRange: lowIterations))
        XCTAssertNotNil(try VaultCrypto.open(after, masterKey: key).topics[topic.url])
        XCTAssertEqual(server.passwords["alex"], AccountCrypto.authSecret(password: "new", baseURL: base, username: "alex", iterations: 1_000))

        let ipad = device()
        try await ipad.session.signIn(username: "alex", password: "new")
        XCTAssertEqual(ipad.session.vaultState, .ready)
    }

    /// The server made the account and the connection dropped before sign-up finished. Trying again
    /// has to finish it, not say the name is taken: nobody else has the name or the password.
    @MainActor
    func testSigningUpAgainAfterALostAnswerFinishesTheAccount() async throws {
        for path in ["/v1/account", "/v1/account/token"] {
            let name = path.hasSuffix("token") ? "maya" : "alex"
            let phone = device()
            server.loseAnswerTo = path
            do {
                _ = try await phone.session.signUp(username: name, password: "generated")
                XCTFail("the first try fails: \(path)")
            } catch {
                XCTAssertFalse(AccountError.isDefiniteRefusal(error), path)
            }
            XCTAssertNotNil(server.passwords[name], path)
            let code = try await phone.session.signUp(username: name, password: "generated")
            XCTAssertNotNil(code, path)
            XCTAssertEqual(phone.session.username, name)
            XCTAssertNil(phone.session.lastError)
        }
        XCTAssertEqual(server.requests.filter { $0.method == "POST" && $0.path == "/v1/account" }.count, 3,
                       "an account known to exist isn't asked for again: that would use up another sign-up")
    }

    /// The lost answer belonged to the last account this network could make: the server now refuses every sign-up
    /// before it looks at the name, so the same try again must still get in. Anyone else hears about the limit.
    @MainActor
    func testTheLastSignUpANetworkAllowsFinishesAfterALostAnswer() async throws {
        server.signUpsLeft = 1
        server.loseAnswerTo = "/v1/account"
        let phone = device()
        _ = try? await phone.session.signUp(username: "alex", password: "generated")
        let code = try await phone.session.signUp(username: "alex", password: "generated")
        XCTAssertNotNil(code)
        XCTAssertEqual(phone.session.username, "alex")

        let other = device()
        server.loseAnswerTo = "/v1/account"
        for _ in 0..<2 {
            do {
                _ = try await other.session.signUp(username: "maya", password: "mine")
                XCTFail("this network has no sign-ups left")
            } catch {
                if AccountError.isDefiniteRefusal(error) { XCTAssertEqual(error as? AccountError, .signUpLimit) }
            }
        }
        XCTAssertEqual(other.session.lastError, .signUpLimit)
        XCTAssertNil(other.session.username)
    }

    /// A name somebody else has stays taken, also when an earlier try ended without an answer.
    @MainActor
    func testSigningUpAgainNeverClaimsSomebodyElsesName() async throws {
        server.passwords["alex"] = "somebody else's"
        let phone = device()
        server.loseAnswerTo = "/v1/account"
        for _ in 0..<3 {
            do {
                _ = try await phone.session.signUp(username: "alex", password: "mine")
                XCTFail("the name is taken")
            } catch {
                if AccountError.isDefiniteRefusal(error) { XCTAssertEqual(error as? AccountError, .userExists) }
            }
        }
        XCTAssertEqual(phone.session.lastError, .userExists)
        XCTAssertNil(phone.session.username)
    }

    /// The server changed the password and its answer got lost: the vault must still open with the
    /// new password, and trying again must succeed instead of calling the old password wrong.
    @MainActor
    func testPasswordChangeSurvivesALostAnswer() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "old")
        server.loseAnswerTo = "/v1/account/password"
        do {
            _ = try await phone.session.changePassword(current: "old", new: "new")
            XCTFail("the first try fails")
        } catch {
            XCTAssertFalse(AccountError.isDefiniteRefusal(error))
        }
        let ipad = device()
        try await ipad.session.signIn(username: "alex", password: "new")
        XCTAssertEqual(ipad.session.vaultState, .ready)

        _ = try await phone.session.changePassword(current: "old", new: "new")
        XCTAssertEqual(try VaultCrypto.passwordWraps(XCTUnwrap(server.vault["alex"]?.data)).count, 1)
        do {
            _ = try await phone.session.changePassword(current: "old", new: "third")
            XCTFail("the old password is wrong now")
        } catch {
            XCTAssertEqual(error as? AccountError, .wrongPassword)
        }
    }

    @MainActor
    func testRecoveryCodeResetsThePasswordAndReopensTheVault() async throws {
        let phone = device()
        let code = try await phone.session.signUp(username: "alex", password: "forgotten")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)

        let newPhone = device()
        do {
            try await newPhone.session.recover(username: "alex", recoveryCode: VaultCrypto.newRecoveryCode(), newPassword: "fresh")
            XCTFail("a wrong code must not recover")
        } catch {
            XCTAssertEqual(error as? AccountError, .wrongRecoveryCode)
        }
        try await newPhone.session.recover(username: "alex", recoveryCode: try XCTUnwrap(code), newPassword: "fresh")
        XCTAssertEqual(newPhone.session.vaultState, .ready)
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        let key = try VaultCrypto.unwrap(blob, password: "fresh", iterationRange: lowIterations)
        XCTAssertNotNil(try VaultCrypto.open(blob, masterKey: key).topics[topic.url])
        XCTAssertTrue(newPhone.store.getSubscription(baseUrl: base, topic: topic.topic) != nil)
    }

    @MainActor
    func testLocalSubscribeAndUnsubscribeReachTheAccountList() async throws {
        let phone = device()
        _ = phone.store.saveSubscription(baseUrl: base, topic: "before-signin")
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.topic), ["before-signin"], "first sync merges, it never deletes")

        _ = phone.store.saveSubscription(baseUrl: base, topic: "added")
        _ = phone.store.saveSubscription(baseUrl: "https://elsewhere.invalid", topic: "foreign")
        await phone.session.sync()
        XCTAssertEqual(Set(server.subscriptions["alex"]?.map(\.topic) ?? []), ["before-signin", "added"])
        XCTAssertEqual(server.elsewhere["alex"]?.map { $0.base + " " + $0.topic }, ["https://elsewhere.invalid foreign"],
                       "a topic on another server is saved to the account too")

        _ = phone.store.delete(subscription: try XCTUnwrap(phone.store.getSubscription(baseUrl: base, topic: "added")))
        await phone.session.sync()
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.topic), ["before-signin"])

        server.subscriptions["alex"] = []
        await phone.session.sync()
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: "before-signin"), "removed on another device")
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: "https://elsewhere.invalid", topic: "foreign"))

        server.elsewhere["alex"] = []
        await phone.session.sync()
        XCTAssertNil(phone.store.getSubscription(baseUrl: "https://elsewhere.invalid", topic: "foreign"), "removed on another device")
    }

    // MARK: Topics on every server (#195)

    /// Issue #195: an iPhone's topics on ntfy.sh and a self-hosted server reach a Mac signed into the
    /// same account, and a rename and an unsubscribe travel both ways.
    @MainActor
    func testTopicsOnEveryServerReachAnotherDeviceBothWays() async throws {
        let selfHosted = "https://home.example:8443/ntfy"
        let phone = device()
        _ = phone.store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "phone-alerts")
        let garage = try XCTUnwrap(phone.store.saveSubscription(baseUrl: selfHosted, topic: "garage"))
        try phone.store.setTopicMinimum(.high, subscription: garage)
        phone.store.updateSubscription(subscription: garage, displayName: "Garage door")
        _ = phone.store.saveSubscription(baseUrl: base, topic: "own")
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.topic), ["own"])
        XCTAssertEqual(Set(server.elsewhere["alex"]?.map { "\($0.base) \($0.topic) \($0.name ?? "-")" } ?? []),
                       ["https://ntfy.sh phone-alerts -", "\(selfHosted) garage Garage door"])

        let mac = device()
        let local = mac.store.saveSubscription(baseUrl: base, topic: "own")
        try mac.store.setTopicMinimum(.maximum, subscription: local)
        try await mac.session.signIn(username: "alex", password: "pw")
        XCTAssertEqual(mac.store.getSubscription(baseUrl: base, topic: "own")?.notifyFor, .maximum)
        XCTAssertEqual(mac.store.getSubscription(baseUrl: selfHosted, topic: "garage")?.notifyFor, .all)
        XCTAssertNotNil(mac.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "phone-alerts"))
        XCTAssertEqual(mac.store.getSubscription(baseUrl: selfHosted, topic: "garage")?.customDisplayName, "Garage door")
        XCTAssertNotNil(mac.store.getSubscription(baseUrl: base, topic: "own"))

        mac.store.updateSubscription(subscription: try XCTUnwrap(mac.store.getSubscription(baseUrl: selfHosted, topic: "garage")),
                                     displayName: "Garage")
        await mac.session.sync()
        await phone.session.sync()
        XCTAssertEqual(phone.store.getSubscription(baseUrl: selfHosted, topic: "garage")?.customDisplayName, "Garage", "rename Mac -> phone")
        XCTAssertEqual(phone.store.getSubscription(baseUrl: selfHosted, topic: "garage")?.notifyFor, .high)

        phone.store.updateSubscription(subscription: try XCTUnwrap(phone.store.getSubscription(baseUrl: selfHosted, topic: "garage")),
                                       displayName: "Door")
        _ = phone.store.delete(subscription: try XCTUnwrap(phone.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "phone-alerts")))
        await phone.session.sync()
        await mac.session.sync()
        XCTAssertEqual(mac.store.getSubscription(baseUrl: selfHosted, topic: "garage")?.customDisplayName, "Door", "rename phone -> Mac")
        XCTAssertNil(mac.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "phone-alerts"), "unsubscribe phone -> Mac")

        _ = mac.store.delete(subscription: try XCTUnwrap(mac.store.getSubscription(baseUrl: selfHosted, topic: "garage")))
        await mac.session.sync()
        await phone.session.sync()
        XCTAssertNil(phone.store.getSubscription(baseUrl: selfHosted, topic: "garage"), "unsubscribe Mac -> phone")
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: "own"))
        XCTAssertEqual(server.elsewhere["alex"]?.count ?? 0, 0)
    }

    /// The first sync after updating from a build that synced only this server's topics: its snapshot
    /// is keyed by bare topic name. Nothing is unsubscribed, removed or renamed on either side; the
    /// other servers' topics are only added (to the account from here, and here from the account).
    @MainActor
    func testFirstSyncAfterUpgradeRemovesNothingAndLeavesHomeTopicsAlone() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let phone = device(defaults: defaults)
        try await phone.session.signUp(username: "alex", password: "pw")
        for (topic, name) in [("a", "Alpha"), ("b", "")] {
            let row = try XCTUnwrap(phone.store.saveSubscription(baseUrl: base, topic: topic))
            phone.store.updateSubscription(subscription: row, displayName: name.isEmpty ? nil : name)
        }
        _ = phone.store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "x")
        server.subscriptions["alex"] = [("a", "Alpha"), ("b", nil)]
        server.elsewhere["alex"] = [("https://self.example/", "y", "Why")]
        let records = AccountRecords(defaults: defaults)
        var old = try XCTUnwrap(records.record(baseURL: base))
        old.snapshot = ["a": "Alpha", "b": ""]
        records.set(old, baseURL: base)
        server.requests = []

        await phone.session.sync()

        let writes = server.requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.body["base_url"] as? String ?? "") \($0.body["topic"] as? String ?? "")" }
        XCTAssertEqual(writes, ["POST https://ntfy.sh x"], "the only write adds this device's ntfy.sh topic")
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.topic), ["a", "b"])
        XCTAssertEqual(server.subscriptions["alex"]?.map(\.name), ["Alpha", nil])
        XCTAssertEqual(localTopics(phone.store)["a"], "Alpha")
        XCTAssertEqual(localTopics(phone.store)["b"], "")
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "x"))
        XCTAssertEqual(phone.store.getSubscription(baseUrl: "https://self.example", topic: "y")?.customDisplayName, "Why")
        XCTAssertEqual(Set(try XCTUnwrap(records.record(baseURL: base)).snapshot.keys),
                       [topicUrl(baseUrl: base, topic: "a"), topicUrl(baseUrl: base, topic: "b"),
                        topicUrl(baseUrl: "https://ntfy.sh", topic: "x"), topicUrl(baseUrl: "https://self.example", topic: "y")],
                       "the snapshot is stored keyed by server and topic from now on")

        server.requests = []
        await phone.session.sync()
        XCTAssertEqual(server.requests.filter { $0.method != "GET" }.count, 0, "a second sync has nothing to do")
    }

    /// A snapshot from an earlier build still carries what changed while the update installed: a topic
    /// removed on another device goes here, one unsubscribed here leaves the account. Without the
    /// migration both would come back.
    @MainActor
    func testOldSnapshotStillCarriesRemovalsBothWays() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let phone = device(defaults: defaults)
        try await phone.session.signUp(username: "alex", password: "pw")
        _ = phone.store.saveSubscription(baseUrl: base, topic: "removed-elsewhere")
        server.subscriptions["alex"] = [("unsubscribed-here", nil)]
        let records = AccountRecords(defaults: defaults)
        var old = try XCTUnwrap(records.record(baseURL: base))
        old.snapshot = ["removed-elsewhere": "", "unsubscribed-here": ""]
        records.set(old, baseURL: base)

        await phone.session.sync()

        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: "removed-elsewhere"))
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: "unsubscribed-here"))
        XCTAssertEqual(server.subscriptions["alex"]?.count ?? 0, 0)
    }

    /// The account answers with whatever spelling a client saved ("https://ntfy.sh/", "http://ntfy.sh").
    /// Changes go back in that spelling, since the server matches it exactly; otherwise a removal
    /// would succeed without removing anything and the topic would come back at the next sync.
    @MainActor
    func testRemovalAndRenameUseTheSpellingTheAccountHas() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.elsewhere["alex"] = [("https://ntfy.sh/", "web", nil), ("http://ntfy.sh", "web", nil), ("https://lan.example/", "lamp", nil)]
        await phone.session.sync()
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "web"))
        XCTAssertEqual((phone.store.getSubscriptions() ?? []).count, 2, "two spellings of one topic make one subscription")

        phone.store.updateSubscription(subscription: try XCTUnwrap(phone.store.getSubscription(baseUrl: "https://lan.example", topic: "lamp")),
                                       displayName: "Lamp")
        _ = phone.store.delete(subscription: try XCTUnwrap(phone.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "web")))
        await phone.session.sync()
        XCTAssertEqual(server.elsewhere["alex"]?.map { "\($0.base) \($0.topic) \($0.name ?? "-")" }, ["https://lan.example/ lamp Lamp"])
        await phone.session.sync()
        XCTAssertNil(phone.store.getSubscription(baseUrl: "https://ntfy.sh", topic: "web"), "not brought back")
    }

    /// A device can hold two rows for one topic: an old `http://ntfy.sh` one and an `https://ntfy.sh`
    /// one. A removal from the account takes both. One left behind would look like a new topic at the
    /// next sync and go back to the account, and from there to every device.
    @MainActor
    func testRemovalElsewhereTakesEveryLocalRowOfTheTopic() async throws {
        let phone = device()
        _ = phone.store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "web")
        _ = phone.store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "web")
        _ = phone.store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "other")
        XCTAssertEqual((phone.store.getSubscriptions() ?? []).count, 3, "two rows for one topic, and another topic")
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertEqual(Set(server.elsewhere["alex"]?.map { "\($0.base) \($0.topic)" } ?? []), ["https://ntfy.sh web", "https://ntfy.sh other"])

        server.elsewhere["alex"]?.removeAll { $0.topic == "web" }
        await phone.session.sync()
        await phone.session.sync()
        XCTAssertEqual((phone.store.getSubscriptions() ?? []).compactMap(\.topic), ["other"], "both rows are gone")
        XCTAssertEqual(server.elsewhere["alex"]?.map(\.topic), ["other"], "the topic doesn't come back to the account")
    }

    /// Entries a device must not subscribe to are skipped, never deleted from the account.
    @MainActor
    func testUnusableEntriesAreLeftInTheAccountAndNotSubscribed() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.elsewhere["alex"] = [("javascript:alert(1)", "x", nil), ("ftp://files.example", "y", nil),
                                    ("https://ok.example", "bad/topic", nil), ("https://user:pw@ok.example", "z", nil),
                                    ("https://ok.example", "fine", nil)]
        await phone.session.sync()
        XCTAssertEqual((phone.store.getSubscriptions() ?? []).compactMap(\.topic), ["fine"])
        XCTAssertEqual(server.elsewhere["alex"]?.count, 5)
    }

    /// A topic the account brought here, on a server that needs a login this device doesn't have:
    /// it says the server needs a login and offers the sign-in for that server, instead of
    /// "sign-in failed". With a login saved, a refusal keeps the refused wording.
    @MainActor
    func testTopicWithoutALoginForItsServerAsksForOne() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let server = "https://home.example:8443"
        XCTAssertEqual(PollFailure.classify(PollHTTPError(status: 403, retryAfter: nil)), .unauthorized)
        XCTAssertFalse(TopicLoginCopy.hasLogin(baseUrl: server, store: store))
        XCTAssertEqual(TopicLoginCopy.rowLabel(hasLogin: false, server: shortUrl(url: server)), "Needs a login for home.example:8443")
        XCTAssertEqual(TopicLoginCopy.notice(hasLogin: false, server: "home.example:8443"), "home.example:8443 needs a login to show this topic.")
        XCTAssertEqual(TopicLoginCopy.action(hasLogin: false, server: "home.example:8443"), "Sign in to home.example:8443")

        XCTAssertTrue(store.saveUser(baseUrl: server + "/", credential: .basic(username: "me", password: "pw")))
        XCTAssertTrue(TopicLoginCopy.hasLogin(baseUrl: server, store: store))
        XCTAssertEqual(TopicLoginCopy.rowLabel(hasLogin: true, server: "home.example:8443"), DeliveryHealthCopy.unauthorized)
        XCTAssertEqual(TopicLoginCopy.notice(hasLogin: true, server: "home.example:8443"), "The server refused the sign-in.")
    }

    /// The cap counts topics on every server.
    @MainActor
    func testSyncCapCountsTopicsOnEveryServer() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.subscriptions["alex"] = (0..<300).map { ("h\($0)", nil) }
        server.elsewhere["alex"] = (0...(AccountSession.maxSyncedTopics - 300)).map { ("https://ntfy.sh", "o\($0)", nil) }
        await phone.session.sync()
        XCTAssertEqual(phone.session.lastError, .tooManyTopics)
        XCTAssertTrue((phone.store.getSubscriptions() ?? []).isEmpty, "nothing from the list is applied")
    }

    @MainActor
    func testSignOutRevokesTokenAndForgetsKeysButKeepsTopics() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        _ = phone.store.saveSubscription(baseUrl: base, topic: "kept")
        await phone.session.signOut()
        XCTAssertTrue(server.tokens.isEmpty)
        XCTAssertEqual(Array(phone.keys.keys.keys), ["vault-seq|" + base + "|alex"], "only the vault counter stays (sign-out rule)")
        XCTAssertNil(phone.store.getBasicUser(baseUrl: base))
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: "kept"))
        XCTAssertFalse(phone.session.isSignedIn)
    }

    @MainActor
    func testAccessTokensCanBeCreatedListedAndDeleted() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let token = try await phone.session.createAgentKey(label: "agent")
        XCTAssertTrue(phone.session.tokens.contains { $0.token == token.token })
        try await phone.session.deleteAccessToken(token.token)
        XCTAssertNil(server.tokens[token.token])
        XCTAssertFalse(phone.session.tokens.contains { $0.token == token.token })
        XCTAssertEqual(server.tokens.count, 1, "this device's own token stays")
    }

    /// A missing "tokens" key means the list couldn't be read, not that there are no keys.
    @MainActor
    func testMissingTokenListIsUnknownNotEmpty() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        await phone.session.sync()
        XCTAssertTrue(phone.session.tokensListed)
        server.omitTokens = true
        await phone.session.sync()
        XCTAssertFalse(phone.session.tokensListed)
        XCTAssertTrue(phone.session.tokens.isEmpty)
        server.omitTokens = false
        await phone.session.sync()
        XCTAssertTrue(phone.session.tokensListed)
    }

    @MainActor
    func testDeleteAccountUsesTheDerivedSecretAndForgetsTheAccount() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        do {
            try await phone.session.deleteAccount(password: "wrong")
            XCTFail("wrong password must not delete")
        } catch {}
        try await phone.session.deleteAccount(password: "pw")
        XCTAssertNil(server.passwords["alex"])
        XCTAssertFalse(phone.session.isSignedIn)
    }

    // MARK: Capability downgrade (review of #156, HIGH)

    private func assertNoRawPassword(_ password: String, file: StaticString = #filePath, line: UInt = #line) {
        for request in server.requests {
            XCTAssertFalse(request.body.values.contains { ($0 as? String) == password }, request.path, file: file, line: line)
            if let auth = request.auth, auth.hasPrefix("Basic "), let raw = Data(base64Encoded: String(auth.dropFirst(6))) {
                XCTAssertFalse(String(decoding: raw, as: UTF8.self).hasSuffix(":" + password), request.path, file: file, line: line)
            }
        }
    }

    /// (a) A challenge page, captive portal or 5xx in front of a notif server must not read as "stock".
    @MainActor
    func testUnreadableCapabilitiesStopSignInInsteadOfDowngrading() async throws {
        for (body, status) in [("<html>Just a moment...</html>", 200), ("{}", 200), (#"{"error":"bad gateway"}"#, 200), ("oops", 503)] {
            FakeAccountServer.current = FakeAccountServer()
            server.capabilities = body
            server.capabilitiesStatus = status
            server.passwords["alex"] = "whatever"
            let phone = device()
            do {
                try await phone.session.signIn(username: "alex", password: "typed-secret")
                XCTFail("status \(status) body \(body) must not sign in")
            } catch {}
            assertNoRawPassword("typed-secret")
            XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/token" }, "status \(status) body \(body)")
        }
    }

    /// (b) A 404 today (before the server deploy) must not mark the server stock for good.
    @MainActor
    func testStockAnswerIsNotRememberedAndIsProbedAgain() async throws {
        server.capabilities = nil
        let phone = device()
        try await phone.session.signUp(username: "early", password: "pw1")
        XCTAssertEqual(server.passwords["early"], "pw1")
        server.capabilities = #"{"version":1,"auth_kdf":"notif-auth-v1","vault":true,"recovery":true,"private_mint":true}"#
        await phone.session.signOut()
        try await phone.session.signUp(username: "later", password: "typed-secret")
        XCTAssertEqual(server.passwords["later"], AccountCrypto.authSecret(password: "typed-secret", baseURL: base, username: "later", iterations: 1_000))
        assertNoRawPassword("typed-secret")
    }

    /// (c) Once a server advertised notif-auth-v1 it never gets a raw password, even if it later 404s.
    @MainActor
    func testPinnedAuthSchemeRefusesRawPasswordAfterServerStopsAdvertisingIt() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "first")
        server.capabilities = nil
        server.requests = []
        do {
            try await phone.session.changePassword(current: "first", new: "typed-secret")
            XCTFail("must refuse")
        } catch {
            XCTAssertEqual(error as? AccountError, .authSchemeChanged)
        }
        await phone.session.signOut()
        do {
            try await phone.session.signIn(username: "alex", password: "typed-secret")
            XCTFail("must refuse")
        } catch {
            XCTAssertEqual(error as? AccountError, .authSchemeChanged)
        }
        assertNoRawPassword("typed-secret")
        assertNoRawPassword("first")
    }

    // MARK: Review of #156: sign-out, iteration bounds, replaced login

    @MainActor
    func testSignOutRemovesThisAccountsPrivateTopicsButKeepsPublicOnes() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let vaultTopic = try await phone.session.createPrivateTopic(displayName: "Bank")
        _ = phone.store.saveSubscription(baseUrl: base, topic: "public")
        _ = phone.store.saveSubscription(baseUrl: "https://elsewhere.invalid", topic: "foreign")
        await phone.session.signOut()
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: vaultTopic.topic))
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: "public"))
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: "https://elsewhere.invalid", topic: "foreign"))

        // Signing in again brings it back, key included.
        try await phone.session.signIn(username: "alex", password: "pw")
        let row = try XCTUnwrap(phone.store.getSubscription(baseUrl: base, topic: vaultTopic.topic))
        guard case .on = phone.store.encryptionPasswordState(for: row) else { return XCTFail("key not restored") }
    }

    @MainActor
    func testSignOutRemovesStockReservedPrivateTopicsMadeHere() async throws {
        server.capabilities = nil
        server.vaultSupported = false
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        _ = phone.store.saveSubscription(baseUrl: base, topic: "public")
        await phone.session.signOut()
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: "public"))
    }

    @MainActor
    func testSecondDevicesVaultTopicsAreRemovedOnSignOutToo() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let ipad = device()
        try await ipad.session.signIn(username: "alex", password: "pw")
        XCTAssertNotNil(ipad.store.getSubscription(baseUrl: base, topic: topic.topic))
        await ipad.session.signOut()
        XCTAssertNil(ipad.store.getSubscription(baseUrl: base, topic: topic.topic))
    }

    func testVaultIterationCountOutsideBoundsIsMalformed() throws {
        for iterations: UInt32 in [99_999, 10_000_001, 0, UInt32.max] {
            let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
            var object = try JSONSerialization.jsonObject(with: created.blob) as! [String: Any]
            var wraps = object["pw"] as! [[String: Any]]
            wraps[0]["iter"] = iterations
            object["pw"] = wraps
            let blob = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(try VaultCrypto.unwrap(blob, password: "pw")) { XCTAssertEqual($0 as? VaultError, .malformed, "\(iterations)") }
        }
        let fine = try VaultCrypto.create(password: "pw", iterations: 100_000)
        XCTAssertNoThrow(try VaultCrypto.unwrap(fine.blob, password: "pw"))
    }

    @MainActor
    func testExistingLoginForAnotherUserIsReportedBeforeReplacing() async throws {
        let phone = device()
        XCTAssertNil(phone.session.loginReplaced(bySigningInAs: "alex"))
        XCTAssertTrue(phone.store.saveUser(baseUrl: base, credential: .basic(username: "phil", password: "x")))
        XCTAssertEqual(phone.session.loginReplaced(bySigningInAs: "alex"), .user("phil"))
        XCTAssertEqual(phone.session.loginReplaced(bySigningInAs: "Phil"), .user("phil"), "usernames are case-sensitive")
        XCTAssertTrue(phone.store.saveUser(baseUrl: base, credential: .accessToken("tk_other")))
        XCTAssertEqual(phone.session.loginReplaced(bySigningInAs: "alex"), .accessToken)
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertNil(phone.session.loginReplaced(bySigningInAs: "alex"))
        XCTAssertEqual(phone.session.loginReplaced(bySigningInAs: "sam"), .user("alex"))
    }

    /// A stored map with a bad entry (version 0 from an earlier build, or junk) must not erase the
    /// other servers' pins: the pinned server still derives and refuses a typed password.
    @MainActor
    func testBadStoredCapabilityEntryDoesNotEraseAnotherServersPin() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let stored: [String: Any] = [
            base: ["version": 1, "auth_kdf": "notif-auth-v1", "vault": true, "recovery": true, "private_mint": true],
            "https://zero.invalid": ["version": 0],
            "https://junk.invalid": "nonsense",
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: stored), forKey: "accountCapabilities.v1")
        let records = AccountRecords(defaults: defaults)
        XCTAssertNotNil(records.authPin(baseURL: base))
        XCTAssertNil(records.capabilities(baseURL: "https://zero.invalid"), "stock entries are dropped, never read as stock")
        XCTAssertNil(records.authPin(baseURL: "https://zero.invalid"))

        server.capabilities = nil
        server.passwords["alex"] = "typed-secret"
        let phone = device(defaults: defaults)
        do {
            try await phone.session.signIn(username: "alex", password: "typed-secret")
            XCTFail("a pinned server must not get the typed password")
        } catch {
            XCTAssertEqual(error as? AccountError, .authSchemeChanged)
        }
        assertNoRawPassword("typed-secret")

        // The pin also survives the capabilities cache being wiped entirely.
        defaults.removeObject(forKey: "accountCapabilities.v1")
        XCTAssertNotNil(AccountRecords(defaults: defaults).authPin(baseURL: base))
    }

    func testCapabilityResponseWithoutAValidVersionIsRejected() async {
        for body in [#"{"version":0,"auth_kdf":"notif-auth-v1"}"#, #"{"auth_kdf":"notif-auth-v1"}"#, #"{"version":1,"auth_kdf":7}"#] {
            server.capabilities = body
            do {
                _ = try await client().capabilities()
                XCTFail(body)
            } catch {
                XCTAssertEqual(error as? AccountError, .decodeFailed, body)
            }
        }
    }

    // MARK: Server contract details (1b135aa2f)

    @MainActor
    func testRecoveryRotatesTheCodeSoTheOldOneStopsWorking() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        let topic = try await phone.session.createPrivateTopic(displayName: nil)

        let newPhone = device()
        let newCodeValue = try await newPhone.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh")
        let newCode = try XCTUnwrap(newCodeValue)
        XCTAssertNotEqual(VaultCrypto.normalizeRecoveryCode(newCode), VaultCrypto.normalizeRecoveryCode(oldCode))
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: newCode))
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1, "the old wrap is dropped once the server accepts")
        let key = try VaultCrypto.unwrap(blob, recoveryCode: newCode)
        XCTAssertNotNil(try VaultCrypto.open(blob, masterKey: key).topics[topic.url])

        let third = device()
        do {
            try await third.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "again")
            XCTFail("the used code must be retired")
        } catch {
            XCTAssertEqual(error as? AccountError, .wrongRecoveryCode)
        }
    }

    @MainActor
    func testFullOrTierlessAccountSaysWhyPrivateTopicsAreUnavailable() async throws {
        server.mintLimit = 1
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        _ = try await phone.session.createPrivateTopic(displayName: nil)
        do {
            _ = try await phone.session.createPrivateTopic(displayName: nil)
            XCTFail("over the limit")
        } catch {
            XCTAssertEqual(error as? AccountError, .reservationLimit)
        }
        XCTAssertEqual(phone.session.privateTopicAvailability, .unavailable(.limitReached))
        // Freeing a slot (a topic deleted elsewhere) clears it on the next sync.
        server.reservations["alex"] = []
        await phone.session.sync()
        XCTAssertEqual(phone.session.privateTopicAvailability, .available(.accountVault))

        server.mintNeedsTier = true
        do {
            _ = try await phone.session.createPrivateTopic(displayName: nil)
            XCTFail("no tier")
        } catch {
            XCTAssertEqual(error as? AccountError, .reservationsNotAllowed)
        }
        XCTAssertEqual(phone.session.privateTopicAvailability, .unavailable(.noReservations))
    }

    func testVaultSendsTheQuotedETagBackExactly() async throws {
        server.tokens["tk"] = "alex"
        let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
        let remote = VaultRemote(client: client(.accessToken("tk")))
        let etagValue = try await remote.put(created.blob, ifMatch: nil)
        let etag = try XCTUnwrap(etagValue)
        XCTAssertTrue(etag.hasPrefix("\"") && etag.count == 34, etag)
        try await AccountVault(remote: remote, masterKey: created.masterKey).update { $0.topics["x"] = "y" }
        let put = try XCTUnwrap(server.requests.last { $0.method == "PUT" })
        XCTAssertEqual(put.path, "/v1/account/vault")
        XCTAssertEqual(server.requests.filter { $0.method == "PUT" }.count, 2)
        XCTAssertEqual(try VaultCrypto.open(server.vault["alex"]!.data, masterKey: created.masterKey).topics, ["x": "y"])
    }

    // MARK: Recovery registration needs the password; agent keys are scoped

    @MainActor
    func testRecoverySecretIsSentWithTheDerivedPassword() async throws {
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "pw")
        let code = try XCTUnwrap(codeValue)
        let put = try XCTUnwrap(server.requests.last { $0.path == "/v1/account/recovery" })
        XCTAssertEqual(put.body["password"] as? String, AccountCrypto.authSecret(password: "pw", baseURL: base, username: "alex", iterations: 1_000))
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code))
        XCTAssertFalse(phone.session.recoveryCodePending)
    }

    /// A code goes to the UI only once the server holds it. A sign-up whose registration fails
    /// shows none and waits, as an unresolved rotation, for the typed password.
    @MainActor
    func testUnregisteredRecoveryCodeIsNeverShownAndWaitsForTheTypedPassword() async throws {
        server.recoveryFails = true
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertNil(codeValue, "the server doesn't hold it: no code to save")
        XCTAssertTrue(phone.session.recoveryCodeNeedsReset)
        XCTAssertNil(server.recoverySecrets["alex"])
        XCTAssertEqual(phone.session.vaultState, .ready)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(try XCTUnwrap(server.vault["alex"]?.data)).count, 1)

        server.recoveryFails = false
        server.requests = []
        await phone.session.sync()
        XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/recovery" }, "sync has no password to send")
        XCTAssertTrue(phone.session.recoveryCodeNeedsReset)

        let shownValue = try await phone.session.changePassword(current: "pw", new: "pw2")
        let shown = try XCTUnwrap(shownValue)
        XCTAssertFalse(phone.session.recoveryCodeNeedsReset)
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: shown))
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: shown))
    }

    @MainActor
    func testSignUpFlowRetriesTheRegistrationWithThePasswordStillInMemory() async throws {
        server.recoveryFails = true
        let phone = device()
        let first = try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertNil(first)
        do {
            _ = try await phone.session.retryRecoveryRegistration(password: "pw")
            XCTFail("still failing")
        } catch {}
        XCTAssertTrue(phone.session.recoveryCodeNeedsReset)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(try XCTUnwrap(server.vault["alex"]?.data)).count, 1, "the same code, no new wrap")
        server.recoveryFails = false
        let codeValue = try await phone.session.retryRecoveryRegistration(password: "pw")
        let code = try XCTUnwrap(codeValue)
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code))
        XCTAssertNoThrow(try VaultCrypto.unwrap(try XCTUnwrap(server.vault["alex"]?.data), recoveryCode: code))
        XCTAssertFalse(phone.session.recoveryCodeNeedsReset)
    }

    @MainActor
    func testRecoveryCodeOfTheWrongLengthIsRefusedBeforeAnythingIsSent() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.requests = []
        let other = device()
        do {
            try await other.session.recover(username: "alex", recoveryCode: String(repeating: "A", count: 26), newPassword: "x")
            XCTFail("26 characters")
        } catch {
            XCTAssertEqual(error as? AccountError, .wrongRecoveryCode)
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    @MainActor
    func testPendingRecoveryCodeIsRegisteredAtTheNextSignIn() async throws {
        server.recoveryFails = true
        let keys = MemoryKeyStore()
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let phone = device(keys: keys, defaults: defaults)
        let firstValue = try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertNil(firstValue)
        server.recoveryFails = false
        // Signed in already counts as signed in (H2), so the next sign-in is after a reinstall:
        // the keychain survives, defaults and the database don't.
        _ = defaults
        let again = device(keys: keys)
        let codeValue = try await again.session.signIn(username: "alex", password: "pw")
        let code = try XCTUnwrap(codeValue, "first shown once the server holds it")
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code))
        XCTAssertNoThrow(try VaultCrypto.unwrap(try XCTUnwrap(server.vault["alex"]?.data), recoveryCode: code))
        XCTAssertFalse(again.session.recoveryCodeNeedsReset)
    }

    @MainActor
    func testAgentKeysAreMessagingScopedOnNotifServersAndRefusedWhereTheyCantBe() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let deviceToken = try XCTUnwrap(server.tokens.keys.first)
        XCTAssertNil(server.tokenScopes[deviceToken], "the device's own token stays full")
        let key = try await phone.session.createAgentKey(label: "claude")
        XCTAssertEqual(server.tokenScopes[key.token], "messaging")
        XCTAssertTrue(phone.session.agentKeysAreScoped)

        FakeAccountServer.current = FakeAccountServer()
        server.capabilities = #"{"version":1,"auth_kdf":"notif-auth-v1","vault":true,"recovery":true,"private_mint":true}"#
        let older = device()
        try await older.session.signUp(username: "sam", password: "pw")
        do {
            _ = try await older.session.createAgentKey(label: "claude")
            XCTFail("a notif server that can't scope keys gets no agent key")
        } catch {
            XCTAssertEqual(error as? AccountError, .notSupported)
        }

        FakeAccountServer.current = FakeAccountServer()
        server.capabilities = nil
        server.vaultSupported = false
        let stock = device()
        try await stock.session.signUp(username: "kim", password: "pw")
        let full = try await stock.session.createAgentKey(label: "ha")
        XCTAssertNil(server.tokenScopes[full.token])
        XCTAssertFalse(stock.session.agentKeysAreScoped)
    }

    // MARK: Rotation is all or nothing

    @MainActor
    func testRefusedRotationKeepsTheOldCodeAndNeverShowsTheNewOne() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let secretBefore = server.recoverySecrets["alex"]

        server.recoveryFails = true
        server.recoveryFailStatus = 400
        let newPhone = device()
        let newCode = try await newPhone.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh")
        XCTAssertNil(newCode)
        XCTAssertTrue(newPhone.session.recoveryRotationFailed)
        XCTAssertFalse(newPhone.session.recoveryCodePending, "a rotation never goes pending")
        XCTAssertEqual(server.recoverySecrets["alex"], secretBefore)
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        let key = try VaultCrypto.unwrap(blob, recoveryCode: oldCode)
        XCTAssertNotNil(try VaultCrypto.open(blob, masterKey: key).topics[topic.url])

        server.recoveryFails = false
        let third = device()
        let rotated = try await third.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "again")
        XCTAssertNotNil(rotated, "the old code still recovers the account")
    }

    func testSingleRecoveryWrapBlobsStillDecode() throws {
        let created = try VaultCrypto.create(password: "pw", iterations: 100_000)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: created.blob) as? [String: Any])
        let wraps = try XCTUnwrap(json["rc"] as? [Any])
        json["rc"] = wraps[0]
        let legacy = try JSONSerialization.data(withJSONObject: json)
        XCTAssertEqual(try VaultCrypto.unwrap(legacy, recoveryCode: created.recoveryCode).withUnsafeBytes { Data($0) },
                       created.masterKey.withUnsafeBytes { Data($0) })
    }

    @MainActor
    func testAFailedPruneIsFinishedByTheNextSync() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)

        server.vaultPutFailuresAfterRecoveryPut = 2   // the prune and its immediate retry
        let newPhone = device()
        let newCodeValue = try await newPhone.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh")
        let newCode = try XCTUnwrap(newCodeValue)
        var blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 2, "prune not written yet")

        await newPhone.session.sync()
        blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: newCode))
    }

    @MainActor
    func testRotationOverAVaultWithTwoCodesWaitsForThePasswordInstead() async throws {
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let code = try XCTUnwrap(codeValue)
        // An owed prune: a stale wrap for some earlier code is still in the vault.
        let stale = VaultCrypto.newRecoveryCode()
        let start = try XCTUnwrap(server.vault["alex"]?.data)
        let key = try VaultCrypto.unwrap(start, recoveryCode: code)
        let extra = try VaultCrypto.recoveryWrap(for: stale, in: start, masterKey: key)
        server.setVault(try VaultCrypto.replacingRecoveryWraps(start, with: VaultCrypto.recoveryWraps(start) + [extra]), user: "alex")

        // Two codes in the vault means a rotation somewhere is unresolved (or a prune is owed):
        // no third wrap is stacked on; this device asks for the password instead.
        server.requests = []
        let newPhone = device()
        let rotated = try await newPhone.session.recover(username: "alex", recoveryCode: code, newPassword: "fresh")
        XCTAssertNil(rotated)
        XCTAssertTrue(newPhone.session.recoveryCodeNeedsReset)
        XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/recovery" })
        XCTAssertEqual(try VaultCrypto.recoveryWraps(XCTUnwrap(server.vault["alex"]?.data)).count, 2)
        await newPhone.session.sync()
        XCTAssertEqual(try VaultCrypto.recoveryWraps(XCTUnwrap(server.vault["alex"]?.data)).count, 2, "both may be the server's")

        let freshValue = try await newPhone.session.resetRecoveryCode(password: "fresh")
        let fresh = try XCTUnwrap(freshValue)
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: fresh))
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: code))
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: stale))
    }

    // MARK: Final server contract (e2947b696)

    func testMessagingKeyRefusalIsKeyNotAllowedNotSignedOut() async throws {
        server.passwords["alex"] = "pw"
        server.tokens["agent"] = "alex"
        server.tokenScopes["agent"] = "messaging"
        let agent = client(.accessToken("agent"))
        let info = try await agent.account()
        XCTAssertEqual(info.username, "alex")
        XCTAssertNil(info.tokens, "a messaging key sees no token list")
        do {
            _ = try await agent.createAccessToken(label: "x", scope: .full)
            XCTFail("a messaging key can't make tokens")
        } catch {
            XCTAssertEqual(error as? AccountError, .keyNotAllowed)
        }
        do {
            _ = try await VaultRemote(client: agent).fetch()
            XCTFail("nor read the vault")
        } catch {
            XCTAssertEqual(error as? AccountError, .keyNotAllowed)
        }
    }

    @MainActor
    func testRecoverRateLimitIsReported() async throws {
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "pw")
        let code = try XCTUnwrap(codeValue)
        server.recoverRateLimited = true
        do {
            try await device().session.recover(username: "alex", recoveryCode: code, newPassword: "fresh-password")
            XCTFail("limited")
        } catch {
            XCTAssertEqual(error as? AccountError, .rateLimited)
        }
    }

    // MARK: A rotation interrupted before the server answered

    @MainActor
    func testRotationCutOffMidStepKeepsBothCodesUntilThePasswordIssuesAFreshOne() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)

        // The app dies while PUT /v1/account/recovery is out: keep the keychain and the vault as
        // they were at that moment, whatever the call did afterwards.
        let keys = MemoryKeyStore(), defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        var keysAtCrash: [String: Data] = [:]
        var vaultAtCrash: Data?
        server.onRecoveryPut = { [server] in
            keysAtCrash = keys.keys
            vaultAtCrash = server.vault["alex"]?.data
        }
        let newPhone = device(keys: keys, defaults: defaults, store: store)
        let shown = try await newPhone.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh-password")
        server.onRecoveryPut = nil
        keys.keys = keysAtCrash
        server.setVault(try XCTUnwrap(vaultAtCrash), user: "alex")
        XCTAssertNotNil(shown, "the dead process never showed it; the relaunch below is what counts")

        let relaunched = device(keys: keys, defaults: defaults, store: store)
        await relaunched.session.sync()
        XCTAssertTrue(relaunched.session.recoveryCodeNeedsReset)
        var blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 2, "outcome unknown: prune neither")
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))

        let freshValue = try await relaunched.session.resetRecoveryCode(password: "fresh-password")
        let fresh = try XCTUnwrap(freshValue)
        XCTAssertFalse(relaunched.session.recoveryCodeNeedsReset)
        blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: fresh))
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: fresh))
    }

    @MainActor
    func testSignInIssuesTheFreshCodeAfterAnUnresolvedRotation() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        let keys = MemoryKeyStore(), defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        var keysAtCrash: [String: Data] = [:]
        var vaultAtCrash: Data?
        server.onRecoveryPut = { [server] in keysAtCrash = keys.keys; vaultAtCrash = server.vault["alex"]?.data }
        _ = try await device(keys: keys, defaults: defaults).session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh-password")
        server.onRecoveryPut = nil
        keys.keys = keysAtCrash
        server.setVault(try XCTUnwrap(vaultAtCrash), user: "alex")

        let again = device(keys: keys) // a reinstall: the keychain survives
        let shownValue = try await again.session.signIn(username: "alex", password: "fresh-password")
        let shown = try XCTUnwrap(shownValue, "sign-in hands back the fresh code")
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: shown))
        XCTAssertFalse(again.session.recoveryCodeNeedsReset)
    }

    @MainActor
    func testSyncDuringAHeldRotationDoesNotLeaveTheResetFlagStuck() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        let newPhone = device()
        let session = newPhone.session
        var flagDuringRotation: Bool?
        // Hold the server step until a sync has run in this process.
        server.hold = { [server] request in
            guard request.httpMethod == "PUT", request.url?.path == "/v1/account/recovery" else { return }
            server.hold = nil
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await session.sync()
                flagDuringRotation = session.recoveryCodeNeedsReset
                done.signal()
            }
            _ = done.wait(timeout: .now() + 10)
        }
        let shown = try await session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh-password")
        XCTAssertNotNil(shown)
        XCTAssertEqual(flagDuringRotation, false, "this process's own rotation isn't an unresolved one")
        XCTAssertFalse(session.recoveryCodeNeedsReset)
        await session.sync()
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1, "pruning still runs")
    }

    @MainActor
    func testUnresolvedRotationStillPrunesUnrelatedWraps() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        let keys = MemoryKeyStore(), defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        var keysAtCrash: [String: Data] = [:]
        var vaultAtCrash: Data?
        server.onRecoveryPut = { [server] in keysAtCrash = keys.keys; vaultAtCrash = server.vault["alex"]?.data }
        _ = try await device(keys: keys, defaults: defaults, store: store).session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh-password")
        server.onRecoveryPut = nil
        keys.keys = keysAtCrash
        let crashed = try XCTUnwrap(vaultAtCrash)
        let pair = try VaultCrypto.recoveryWraps(crashed)
        XCTAssertEqual(pair.count, 2)
        let stale = VaultCrypto.newRecoveryCode()
        let key = try VaultCrypto.unwrap(crashed, recoveryCode: oldCode)
        let third = try VaultCrypto.recoveryWrap(for: stale, in: crashed, masterKey: key)
        server.setVault(try VaultCrypto.replacingRecoveryWraps(crashed, with: pair + [third]), user: "alex")

        let relaunched = device(keys: keys, defaults: defaults, store: store)
        await relaunched.session.sync()
        XCTAssertTrue(relaunched.session.recoveryCodeNeedsReset)
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob), pair, "exactly the old and new wraps")
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: stale))
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))
    }

    // MARK: Independent review of #156 (bbcaecc)

    /// H1: the older login screens (Settings > Users, protected-topic add, in-topic login) never
    /// send a pinned server the typed password, and ntf-ai.app is pinned on a fresh install.
    @MainActor
    func testLegacyLoginScreensSendThePinnedServerTheDerivedSecret() async throws {
        let fresh = AccountRecords(defaults: UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!)
        let typed = ServerCredential.basic(username: "alex", password: "typed-secret")
        for host in ["https://ntf-ai.app", "https://ntf-ai.app/", "https://ntfy-me.com"] {
            XCTAssertNotNil(fresh.authPin(baseURL: host), host)
            let expected = AccountCrypto.authSecret(password: "typed-secret", baseURL: normalizeBaseUrl(host), username: "alex", iterations: 1_000)!
            XCTAssertEqual(try AccountCredentialGate.prepare(typed, baseURL: host, records: fresh, iterations: 1_000),
                           .basic(username: "alex", password: expected), host)
        }
        XCTAssertEqual(try AccountCredentialGate.prepare(typed, baseURL: base, records: fresh, iterations: 1_000), typed, "unpinned stock server")
        XCTAssertEqual(try AccountCredentialGate.prepare(.accessToken("tk_1"), baseURL: "https://ntf-ai.app", records: fresh), .accessToken("tk_1"))

        // A server that pinned itself at sign-up: the gated login is the one the account accepts.
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let phone = device(defaults: defaults)
        try await phone.session.signUp(username: "alex", password: "typed-secret")
        server.requests = []
        let gated = try AccountCredentialGate.prepare(typed, baseURL: base, records: AccountRecords(defaults: defaults), iterations: 1_000)
        let info = try await client(gated).account()
        XCTAssertEqual(info.username, "alex")
        assertNoRawPassword("typed-secret")
    }

    /// H2: signing in over a signed-in account would carry its private topics into the other one.
    @MainActor
    func testSignInWhileSignedInIsRefusedAndKeepsTheSession() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        server.passwords["sam"] = AccountCrypto.authSecret(password: "pw2", baseURL: base, username: "sam", iterations: 1_000)
        server.requests = []
        do {
            try await phone.session.signIn(username: "sam", password: "pw2")
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? AccountError, .alreadySignedIn) }
        do {
            _ = try await phone.session.recover(username: "sam", recoveryCode: VaultCrypto.newRecoveryCode(), newPassword: "x")
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? AccountError, .alreadySignedIn) }
        do {
            _ = try await phone.session.signUp(username: "newbie", password: "pw3")
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? AccountError, .alreadySignedIn) }
        XCTAssertTrue(server.requests.isEmpty, "refused before any request")
        XCTAssertNil(server.passwords["newbie"])
        XCTAssertEqual(phone.session.username, "alex")
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
    }

    /// M1: only a 404 means stock. A 200 without the known scheme is an error.
    func testCapabilitiesWithoutTheKnownAuthSchemeAreAnErrorNotStock() async throws {
        for body in [#"{"version":1}"#, #"{"version":1,"auth_kdf":"notif-auth-v2","vault":true}"#, #"{"version":1,"auth_kdf":null}"#, #"{"version":1,"auth_kdf":""}"#] {
            server.capabilities = body
            do {
                _ = try await client().capabilities()
                XCTFail(body)
            } catch {
                XCTAssertEqual(error as? AccountError, .decodeFailed, body)
            }
        }
        server.capabilities = nil
        let stock = try await client().capabilities()
        XCTAssertEqual(stock, .stock)
    }

    /// M2: a sync that was waiting on the server when the user signed out writes nothing.
    @MainActor
    func testSignOutDuringASyncDoesNotBringTheAccountBack() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let phone = device(defaults: defaults)
        try await phone.session.signUp(username: "alex", password: "pw")
        server.subscriptions["alex"] = [("from-other-device", "Other")]
        let session = phone.session
        // The account answer is computed with a live token, then delivered after sign-out.
        server.holdAnswer = { [server] request in
            guard request.httpMethod == "GET", request.url?.path == "/v1/account" else { return }
            server.holdAnswer = nil
            let done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await session.signOut()
                done.signal()
            }
            _ = done.wait(timeout: .now() + 10)
        }
        let started = Date()
        await session.sync()
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "the hold must not have timed out")
        XCTAssertNil(server.holdAnswer, "the hold ran")
        XCTAssertFalse(session.isSignedIn)
        XCTAssertNil(AccountRecords(defaults: defaults).record(baseURL: base))
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: "from-other-device"))
        XCTAssertNil(phone.store.getBasicUser(baseUrl: base))
    }

    /// M3: a 5xx (or timeout, 408, 429, network) on the server step is not a refusal: the server
    /// may hold the new code, so both stay and the password issues a fresh one.
    @MainActor
    func testRotationWithAnUnknownOutcomeKeepsBothCodesAndAsksForThePassword() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        server.recoveryFails = true // 500
        let newPhone = device()
        let shown = try await newPhone.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh")
        XCTAssertNil(shown)
        XCTAssertFalse(newPhone.session.recoveryRotationFailed, "not a refusal")
        XCTAssertTrue(newPhone.session.recoveryCodeNeedsReset)
        await newPhone.session.sync()
        var blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 2, "both codes the server might hold")
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))

        server.recoveryFails = false
        let freshValue = try await newPhone.session.resetRecoveryCode(password: "fresh")
        let fresh = try XCTUnwrap(freshValue)
        XCTAssertFalse(newPhone.session.recoveryCodeNeedsReset)
        blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: fresh))
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob, recoveryCode: oldCode))
    }

    /// M3: the manual reset writes the in-flight record too. A refusal leaves things as they were;
    /// an unknown outcome keeps the current code and the fresh one.
    @MainActor
    func testManualResetRefusedOrUnknownNeverLosesAWorkingCode() async throws {
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "pw")
        let code = try XCTUnwrap(codeValue)
        server.recoveryFails = true
        server.recoveryFailStatus = 400
        do { _ = try await phone.session.resetRecoveryCode(password: "pw"); XCTFail("refused") } catch {}
        XCTAssertFalse(phone.session.recoveryCodeNeedsReset)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(XCTUnwrap(server.vault["alex"]?.data)).count, 1)

        server.recoveryFailStatus = 503
        do { _ = try await phone.session.resetRecoveryCode(password: "pw"); XCTFail("unknown") } catch {}
        XCTAssertTrue(phone.session.recoveryCodeNeedsReset)
        await phone.session.sync()
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 2)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: code))
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code))
    }

    /// M5: each wrap costs a key derivation to try; a blob with more than four is refused up front.
    func testVaultWithTooManyWrapsIsRejectedBeforeAnyDerivation() throws {
        let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: created.blob) as? [String: Any])
        func blob(_ field: String, copies: Int) throws -> Data {
            var copy = object
            copy[field] = Array(repeating: (object[field] as! [Any])[0], count: copies)
            return try JSONSerialization.data(withJSONObject: copy)
        }
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob("pw", copies: 4), password: "pw", iterationRange: lowIterations))
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob("pw", copies: 5), password: "pw", iterationRange: lowIterations)) {
            XCTAssertEqual($0 as? VaultError, .malformed)
        }
        XCTAssertThrowsError(try VaultCrypto.unwrap(blob("rc", copies: 5), recoveryCode: created.recoveryCode)) {
            XCTAssertEqual($0 as? VaultError, .malformed)
        }
    }

    /// M6: a password change on a device whose vault isn't open would strand the vault.
    @MainActor
    func testPasswordChangeNeedsTheVaultOpenOrNoVault() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let phone = device(defaults: defaults, store: store)
        try await phone.session.signUp(username: "alex", password: "old")
        let serverSecret = server.passwords["alex"]

        // This device lost its key and the vault doesn't open with the password: refuse.
        server.setVault(try VaultCrypto.create(password: "someone-else", iterations: 1_000).blob, user: "alex")
        let locked = device(keys: MemoryKeyStore(), defaults: defaults, store: store)
        do {
            try await locked.session.changePassword(current: "old", new: "new")
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? AccountError, .vaultLocked) }
        XCTAssertEqual(server.passwords["alex"], serverSecret, "password unchanged")

        // A vault the password opens: it is opened, then re-wrapped with the new password.
        let created = try VaultCrypto.create(password: "old", iterations: 1_000)
        server.setVault(created.blob, user: "alex")
        let reopened = device(keys: MemoryKeyStore(), defaults: defaults, store: store)
        try await reopened.session.changePassword(current: "old", new: "new")
        XCTAssertNoThrow(try VaultCrypto.unwrap(XCTUnwrap(server.vault["alex"]?.data), password: "new", iterationRange: lowIterations))

        // No vault at all: the change goes ahead.
        server.vault["alex"] = nil
        try await device(keys: MemoryKeyStore(), defaults: defaults, store: store).session.changePassword(current: "new", new: "newer")
        XCTAssertEqual(server.passwords["alex"], AccountCrypto.authSecret(password: "newer", baseURL: base, username: "alex", iterations: 1_000))
    }

    /// Low: an agent key is never a full token because capabilities weren't loaded yet.
    @MainActor
    func testAgentKeyLoadsCapabilitiesFirst() async throws {
        let defaults = UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!
        let keys = MemoryKeyStore()
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        try await device(keys: keys, defaults: defaults, store: store).session.signUp(username: "alex", password: "pw")
        defaults.removeObject(forKey: "accountCapabilities.v1")
        let relaunched = device(keys: keys, defaults: defaults, store: store)
        XCTAssertNil(relaunched.session.capabilities)
        let key = try await relaunched.session.createAgentKey(label: "claude")
        XCTAssertEqual(server.tokenScopes[key.token], "messaging")
    }

    /// Low: a vault read without an ETag is an error; the client never writes If-Match: *.
    func testVaultReadWithoutAnETagIsAnError() async throws {
        server.tokens["tk"] = "alex"
        server.setVault(Data("{}".utf8), user: "alex")
        server.omitETag = true
        do {
            _ = try await VaultRemote(client: client(.accessToken("tk"))).fetch()
            XCTFail("must refuse")
        } catch { XCTAssertEqual(error as? AccountError, .missingETag) }
    }

    /// Salt identity: the canonical id, path included. Two servers behind one host differ.
    func testServerSaltIdentityKeepsThePath() {
        func salt(_ url: String) -> String? { AccountCrypto.authSecret(password: "pw", baseURL: url, username: "a", iterations: 1_000) }
        XCTAssertEqual(salt("https://NTF-AI.app:443/"), salt("https://ntf-ai.app"))
        XCTAssertNotEqual(salt("https://host.example/a"), salt("https://host.example/b"))
        XCTAssertEqual(salt("https://Host.Example.:443/a/"), salt("https://host.example/a"))
        XCTAssertEqual(AccountServerID.canonical("https://Host.Example:443/A/"), "https://host.example/A", "path case kept")
        XCTAssertEqual(AccountServerID.canonical("https://ntf-ai.app:8080/"), "https://ntf-ai.app:8080", "not collapsed")
        XCTAssertEqual(AccountServerID.canonical("http://NTF-AI.app:80"), "http://ntf-ai.app", "not collapsed")
        for bad in ["https://user:pw@example.org", "https://example.org/?x=1", "https://example.org/#frag", "https://"] {
            XCTAssertNil(AccountServerID.validated(bad), bad)
        }
    }

    /// Pin coverage decides whether a typed password may leave the device. It fails closed.
    func testPinCoverageFailsClosed() throws {
        let records = AccountRecords(defaults: UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!)
        let typed = ServerCredential.basic(username: "alex", password: "typed")
        func derived(_ server: String) -> ServerCredential {
            .basic(username: "alex", password: AccountCrypto.authSecret(password: "typed", baseURL: server, username: "alex", iterations: 1_000)!)
        }
        func prepare(_ url: String) throws -> ServerCredential {
            try AccountCredentialGate.prepare(typed, baseURL: url, records: records, iterations: 1_000)
        }
        // Own host: only the exact https origin derives; every other spelling is refused.
        for url in ["https://NTF-AI.app:443/", "https://ntf-ai.app", "https://www.ntf-ai.app", "https://ntf-ai.app.", "https://ntfy-me.com/"] {
            XCTAssertEqual(try prepare(url), derived("https://ntf-ai.app"), url)
        }
        for url in ["http://ntf-ai.app", "https://www.ntf-ai.app:8443/x", "https://u@ntf-ai.app", "https://ntf-ai.app/?q",
                    "https://ntf-ai.app/prefix", "https://ntf-ai.app:8080", "http://ntfy-me.com"] {
            XCTAssertThrowsError(try prepare(url), url) { XCTAssertEqual($0 as? AccountError, .useOwnServerURL, url) }
            XCTAssertNotNil(records.authPin(baseURL: url), url)
        }
        // Another host: a pin covers its origin, every path and variant.
        records.pinAuth(baseURL: "https://self.example")
        XCTAssertEqual(try prepare("https://self.example/sub"), derived("https://self.example/sub"))
        XCTAssertNotEqual(try prepare("https://self.example/sub"), try prepare("https://self.example"), "its own salt")
        XCTAssertEqual(try prepare("https://SELF.example.:443/"), derived("https://self.example"))
        XCTAssertThrowsError(try prepare("https://u@self.example")) { XCTAssertEqual($0 as? AccountError, .invalidRequest) }
        XCTAssertThrowsError(try prepare("https://self.example/?q=1"))
        XCTAssertEqual(try prepare("https://self.example:8443"), typed, "another port is another origin")
        XCTAssertEqual(try prepare("http://self.example"), typed, "another scheme is another origin")
        // Not own, not pinned: stock, unchanged (self-hosted http on a LAN).
        XCTAssertEqual(try prepare("http://192.168.1.5"), typed)
        XCTAssertNil(records.authPin(baseURL: "http://192.168.1.5"))
        XCTAssertEqual(try AccountCredentialGate.prepare(.accessToken("tk"), baseURL: "http://ntf-ai.app", records: records), .accessToken("tk"))
    }

    /// A write past the wrap limit is refused before it reaches the server; every device would
    /// refuse to read it.
    func testVaultWritesPastTheWrapLimitAreRefused() throws {
        let created = try VaultCrypto.create(password: "pw", iterations: 1_000)
        let rc = try VaultCrypto.recoveryWraps(created.blob)
        XCTAssertThrowsError(try VaultCrypto.replacingRecoveryWraps(created.blob, with: Array(repeating: rc[0], count: 5))) {
            XCTAssertEqual($0 as? VaultError, .tooManyWraps)
        }
        let pw = try VaultCrypto.passwordWrap(created.masterKey, password: "pw", iterations: 1_000)
        XCTAssertThrowsError(try VaultCrypto.replacingPasswordWraps(created.blob, with: Array(repeating: pw, count: 5))) {
            XCTAssertEqual($0 as? VaultError, .tooManyWraps)
        }
        XCTAssertNoThrow(try VaultCrypto.replacingRecoveryWraps(created.blob, with: Array(repeating: rc[0], count: 4)))
    }

    /// An unknown outcome, then a second rotation from another device: refused, and the vault never
    /// holds more than the old code, the new code and the password wrap.
    @MainActor
    func testSecondRotationAfterAnUnknownOutcomeIsRefused() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let oldCode = try XCTUnwrap(oldCodeValue)
        server.recoveryFails = true // 500: outcome unknown
        let first = device()
        let firstShown = try await first.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh")
        XCTAssertNil(firstShown)
        XCTAssertTrue(first.session.recoveryCodeNeedsReset)
        func counts() throws -> (pw: Int, rc: Int) {
            let blob = try XCTUnwrap(server.vault["alex"]?.data)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: blob) as? [String: Any])
            return ((json["pw"] as? [Any])?.count ?? -1, try VaultCrypto.recoveryWraps(blob).count)
        }
        XCTAssertEqual(try counts().rc, 2)

        server.recoveryFails = false
        server.requests = []
        let second = device()
        let secondShown = try await second.session.recover(username: "alex", recoveryCode: oldCode, newPassword: "fresh2")
        XCTAssertNil(secondShown, "refused")
        XCTAssertTrue(second.session.recoveryCodeNeedsReset)
        XCTAssertFalse(server.requests.contains { $0.path == "/v1/account/recovery" })
        await second.session.sync()
        let after = try counts()
        XCTAssertEqual(after.rc, 2)
        XCTAssertEqual(after.pw, 1)
    }

    // MARK: Launch gate (hardening)

    /// M4: recovering re-keys the vault. The old key (cached on other devices, or opened by an old
    /// password or code) opens nothing written since; the contents carry over.
    @MainActor
    func testRecoverReKeysTheVaultAndOtherDevicesSignInAgain() async throws {
        let phone = device()
        let codeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let before = try XCTUnwrap(server.vault["alex"]?.data)
        let oldKey = try VaultCrypto.unwrap(before, password: "forgotten", iterationRange: lowIterations)
        let oldSeq = try VaultCrypto.open(before, masterKey: oldKey).seq

        let newPhone = device()
        try await newPhone.session.recover(username: "alex", recoveryCode: try XCTUnwrap(codeValue), newPassword: "fresh")
        let after = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertThrowsError(try VaultCrypto.open(after, masterKey: oldKey), "the old key opens nothing now")
        let newKey = try VaultCrypto.unwrap(after, password: "fresh", iterationRange: lowIterations)
        let contents = try VaultCrypto.open(after, masterKey: newKey)
        XCTAssertNotNil(contents.topics[topic.url])
        XCTAssertGreaterThan(contents.seq, oldSeq)

        // The first phone's token went with the recovery: it needs to sign in, and keeps its topics.
        await phone.session.sync()
        XCTAssertTrue(phone.session.needsSignIn)
        XCTAssertTrue(phone.session.isSignedIn)
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
        try await phone.session.signIn(username: "alex", password: "fresh")
        XCTAssertFalse(phone.session.needsSignIn)
        XCTAssertEqual(phone.session.vaultState, .ready)
        XCTAssertEqual(phone.store.encryptionPasswordState(for: try XCTUnwrap(phone.store.getSubscription(baseUrl: base, topic: topic.topic))),
                       .on(try XCTUnwrap(contents.topics[topic.url])))
    }

    /// A 401 on the account means "sign in again", never a wipe.
    @MainActor
    func testRevokedTokenAsksToSignInAndRemovesNothing() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let keysBefore = phone.keys.keys
        server.tokens = [:]
        await phone.session.sync()
        XCTAssertTrue(phone.session.needsSignIn)
        XCTAssertTrue(phone.session.isSignedIn)
        XCTAssertEqual(phone.keys.keys, keysBefore)
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
        do {
            try await phone.session.signIn(username: "sam", password: "pw")
            XCTFail("another account still can't sign in over this one")
        } catch {
            XCTAssertEqual(error as? AccountError, .alreadySignedIn)
        }
        try await phone.session.signIn(username: "alex", password: "pw")
        XCTAssertFalse(phone.session.needsSignIn)
    }

    /// F2 (device gate 12-12): an account deleted on another device. A 40190 on refresh does here what
    /// deleting it here does: private topics and every account secret go, public topics stay, and the
    /// device says so once. Without 40190 (stock ntfy, or after 30 days) it stays "sign in again".
    @MainActor
    func testAccountDeletedElsewhereRemovesPrivateTopicsAndSecretsButKeepsPublicTopics() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: "Deploys")
        _ = phone.store.saveSubscription(baseUrl: base, topic: "public-news")
        let mac = device()
        try await mac.session.signIn(username: "alex", password: "pw")
        try await mac.session.deleteAccount(password: "pw")
        XCTAssertFalse(phone.keys.keys.isEmpty)

        await phone.session.sync()
        XCTAssertFalse(phone.session.isSignedIn)
        XCTAssertFalse(phone.session.needsSignIn)
        XCTAssertEqual(phone.session.deletedElsewhere, "alex")
        XCTAssertNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic), "the private topic left this device")
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: "public-news"), "public topics stay")
        XCTAssertTrue(phone.keys.keys.isEmpty, "every account secret left the keychain: \(phone.keys.keys.keys.sorted())")
        XCTAssertNil(phone.store.getUser(baseUrl: base), "the dead token is gone")
        phone.session.acknowledgeDeletedElsewhere()
        XCTAssertNil(phone.session.deletedElsewhere)
    }

    @MainActor
    func testDeletedAccountWithoutTheCodeStillOnlyAsksToSignInAgain() async throws {
        server.sendsAccountDeleted = false
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        let keysBefore = phone.keys.keys
        let mac = device()
        try await mac.session.signIn(username: "alex", password: "pw")
        try await mac.session.deleteAccount(password: "pw")

        await phone.session.sync()
        XCTAssertTrue(phone.session.needsSignIn)
        XCTAssertTrue(phone.session.isSignedIn)
        XCTAssertNil(phone.session.deletedElsewhere)
        XCTAssertEqual(phone.keys.keys, keysBefore)
        XCTAssertNotNil(phone.store.getSubscription(baseUrl: base, topic: topic.topic))
    }

    func testAccountErrorReadsTheDeletedCodeOnlyOnA401() {
        let deleted = Data(#"{"code":40190,"http":401,"error":"unauthorized: this account was deleted"}"#.utf8)
        let revoked = Data(#"{"code":40101,"http":401,"error":"unauthorized"}"#.utf8)
        XCTAssertEqual(AccountError.ownTokenRefused(body: deleted), .accountDeleted)
        XCTAssertEqual(AccountError.ownTokenRefused(body: revoked), .notSignedIn)
        XCTAssertEqual(AccountError.ownTokenRefused(body: nil), .notSignedIn)
        XCTAssertEqual(AccountError.from(status: 401, body: deleted), .accountDeleted)
        XCTAssertEqual(AccountError.from(status: 401, body: revoked), .unauthorized)
    }

    func testMacSignInIsLabelledMac() {
        XCTAssertEqual(AccountSession.defaultDeviceLabel(isMac: true, model: "iPad"), "notif (Mac)")
        XCTAssertEqual(AccountSession.defaultDeviceLabel(isMac: false, model: "iPad"), "notif (iPad)")
        XCTAssertEqual(AccountSession.defaultDeviceLabel(isMac: false, model: "iPhone"), "notif (iPhone)")
    }

    /// The counter inside the ciphertext: an older vault than one this device saw is refused.
    @MainActor
    func testVaultOlderThanOneSeenIsRefused() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        _ = try await phone.session.createPrivateTopic(displayName: nil)
        let older = try XCTUnwrap(server.vault["alex"]?.data)
        let second = try await phone.session.createPrivateTopic(displayName: nil)
        await phone.session.sync()
        XCTAssertEqual(phone.session.vaultState, .ready)

        server.setVault(older, user: "alex")
        await phone.session.sync()
        XCTAssertEqual(phone.session.vaultState, .failed(.vaultRolledBack))
        do {
            _ = try await phone.session.createPrivateTopic(displayName: nil)
            XCTFail("nothing is written over a rolled-back vault")
        } catch {}
        let key = try VaultCrypto.unwrap(try XCTUnwrap(server.vault["alex"]?.data), password: "pw", iterationRange: lowIterations)
        XCTAssertNil(try VaultCrypto.open(try XCTUnwrap(server.vault["alex"]?.data), masterKey: key).topics[second.url])

        // Vaults from before the counter read as 0.
        let legacy = try JSONDecoder().decode(VaultContents.self, from: Data(#"{"v":1,"topics":{}}"#.utf8))
        XCTAssertEqual(legacy.seq, 0)
    }

    @MainActor
    func testOfflineSignOutRevokesTheTokenAtTheNextLaunch() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.down = true
        await phone.session.signOut()
        XCTAssertFalse(phone.session.isSignedIn)
        XCTAssertEqual(server.tokens.count, 1, "still valid on the server")
        XCTAssertEqual(AccountSession.pendingRevokes(keyStore: phone.keys).count, 1)

        let api = self.api, urlSession = self.urlSession!
        let makeClient: (String, ServerCredential?) -> AccountClient = { AccountClient(baseURL: $0, credential: $1, api: api, session: urlSession) }
        await AccountSession.retryPendingRevokes(keyStore: phone.keys, makeClient: makeClient)
        XCTAssertEqual(AccountSession.pendingRevokes(keyStore: phone.keys).count, 1, "still offline: kept")
        server.down = false
        await AccountSession.retryPendingRevokes(keyStore: phone.keys, makeClient: makeClient)
        XCTAssertTrue(server.tokens.isEmpty)
        XCTAssertTrue(AccountSession.pendingRevokes(keyStore: phone.keys).isEmpty)
    }

    /// A private topic another device made, subscribed here before its key arrived, still goes
    /// with an offline sign-out: the account's deny-all reservations mark it private.
    @MainActor
    func testOfflineSignOutRemovesPrivateTopicsThatNeverGotAKey() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let topic = try await phone.session.createPrivateTopic(displayName: nil)
        _ = phone.store.saveSubscription(baseUrl: base, topic: "public-one")
        await phone.session.sync()

        server.vaultGetFails = true
        let other = device()
        try await other.session.signIn(username: "alex", password: "pw")
        let row = try XCTUnwrap(other.store.getSubscription(baseUrl: base, topic: topic.topic))
        XCTAssertEqual(other.store.encryptionPasswordState(for: row), .off, "no key reached this device")
        server.down = true
        await other.session.signOut()
        XCTAssertNil(other.store.getSubscription(baseUrl: base, topic: topic.topic))
        XCTAssertNotNil(other.store.getSubscription(baseUrl: base, topic: "public-one"))
    }

    @MainActor
    func testSyncedListIsCappedAndNamesLoseControlCharacters() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        server.subscriptions["alex"] = [("named", "Bank\u{202E}gnp.exe\u{0007}\u{200B}")]
        await phone.session.sync()
        XCTAssertEqual(localTopics(phone.store)["named"], "Bankgnp.exe")

        server.subscriptions["alex"] = (0...AccountSession.maxSyncedTopics).map { ("t\($0)", nil) }
        await phone.session.sync()
        XCTAssertEqual(phone.session.lastError, .tooManyTopics)
        XCTAssertEqual(Set(localTopics(phone.store).keys), ["named"], "nothing from the list is applied, nothing removed")
    }

    /// A rename made while the sync waits on the server outlives the server's older rename.
    @MainActor
    func testLocalEditDuringASyncIsNotOverwritten() async throws {
        let phone = device()
        try await phone.session.signUp(username: "alex", password: "pw")
        let names = (0..<10).map { "b\($0)" }
        for topic in names {
            let sub = try XCTUnwrap(phone.store.saveSubscription(baseUrl: base, topic: topic))
            phone.store.updateSubscription(subscription: sub, displayName: "Old")
        }
        await phone.session.sync()
        server.subscriptions["alex"] = names.map { ($0, "Theirs") }
        _ = phone.store.saveSubscription(baseUrl: base, topic: "added-here")
        let store = phone.store, base = self.base
        server.hold = { request in
            guard request.httpMethod == "POST", request.url?.path == "/v1/account/subscription" else { return }
            DispatchQueue.main.sync {
                for topic in names {
                    store.updateSubscription(subscription: store.getSubscription(baseUrl: base, topic: topic)!, displayName: "Mine")
                }
            }
        }
        await phone.session.sync()
        server.hold = nil
        for topic in names { XCTAssertEqual(localTopics(phone.store)[topic], "Mine", topic) }
    }

    /// Repeated unknown answers while resolving a rotation send the same code again; the vault never
    /// grows past the two candidates.
    @MainActor
    func testRepeatedUnknownAnswersResendTheSameCode() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        server.recoveryFails = true // 500
        server.requests = []
        let newPhone = device()
        _ = try await newPhone.session.recover(username: "alex", recoveryCode: try XCTUnwrap(oldCodeValue), newPassword: "fresh")
        XCTAssertTrue(newPhone.session.recoveryCodeNeedsReset)
        var sent = Set<String>()
        for _ in 0..<3 {
            _ = try? await newPhone.session.resetRecoveryCode(password: "fresh")
            XCTAssertEqual(try VaultCrypto.recoveryWraps(try XCTUnwrap(server.vault["alex"]?.data)).count, 2)
            sent.formUnion(server.requests.filter { $0.path == "/v1/account/recovery" }.compactMap { $0.body["recovery_secret"] as? String })
        }
        XCTAssertEqual(sent.count, 1, "one code, sent again each time")
        server.recoveryFails = false
        let codeValue = try await newPhone.session.resetRecoveryCode(password: "fresh")
        let code = try XCTUnwrap(codeValue)
        XCTAssertEqual(server.recoverySecrets["alex"], AccountCrypto.recoveryAuth(code: code))
        XCTAssertEqual(sent.first, AccountCrypto.recoveryAuth(code: code))
        XCTAssertEqual(try VaultCrypto.recoveryWraps(try XCTUnwrap(server.vault["alex"]?.data)).count, 1)
        XCTAssertFalse(newPhone.session.recoveryCodeNeedsReset)
    }

    /// The sign-out rule: secrets go, rotation markers stay, so the same account signing in here
    /// again finishes an unresolved rotation.
    @MainActor
    func testSignOutKeepsRotationMarkersSoTheNextSignInFinishesTheRotation() async throws {
        let phone = device()
        let oldCodeValue = try await phone.session.signUp(username: "alex", password: "forgotten")
        server.recoveryFails = true
        let newPhone = device()
        _ = try await newPhone.session.recover(username: "alex", recoveryCode: try XCTUnwrap(oldCodeValue), newPassword: "fresh")
        XCTAssertTrue(newPhone.session.recoveryCodeNeedsReset)
        await newPhone.session.signOut()
        let left = newPhone.keys.keys.keys
        XCTAssertTrue(left.contains { $0.hasPrefix("recovery-rotation|") })
        XCTAssertFalse(left.contains { $0.hasPrefix("recovery-fresh|") || $0.hasPrefix("recovery-pending|") || $0.hasPrefix("vault-rekey|") })
        XCTAssertFalse(left.contains(base + "|alex"), "the vault key goes")

        server.recoveryFails = false
        let shownValue = try await newPhone.session.signIn(username: "alex", password: "fresh")
        let shown = try XCTUnwrap(shownValue, "sign-in finishes the rotation with a fresh code")
        let blob = try XCTUnwrap(server.vault["alex"]?.data)
        XCTAssertEqual(try VaultCrypto.recoveryWraps(blob).count, 1)
        XCTAssertNoThrow(try VaultCrypto.unwrap(blob, recoveryCode: shown))
    }

    /// A keychain that refuses the vault key leaves the vault not ready, so a private topic can't
    /// quietly end up with its key on this device only.
    @MainActor
    func testKeychainRefusingTheVaultKeyStopsInsteadOfFallingBack() async throws {
        let keys = MemoryKeyStore()
        keys.failWrites = true
        let phone = device(keys: keys)
        try await phone.session.signUp(username: "alex", password: "pw")
        XCTAssertEqual(phone.session.vaultState, .failed(.keychainFailed))
        do {
            let made = try await phone.session.createPrivateTopic(displayName: nil)
            XCTFail("made \(made.keyStorage)")
        } catch {}
    }

    /// Merge review of #156: the username is in the derived secret's salt, so a pinned server needs
    /// the password again to change it. The derivation itself runs off the main thread.
    @MainActor
    func testUsernameChangeOnAPinnedServerNeedsThePassword() async throws {
        let records = AccountRecords(defaults: UserDefaults(suiteName: "AccountsCoreTests.\(UUID().uuidString)")!)
        XCTAssertTrue(AccountCredentialGate.usernameChangeNeedsPassword(from: "alex", to: "sam", baseURL: "https://ntf-ai.app", records: records))
        XCTAssertFalse(AccountCredentialGate.usernameChangeNeedsPassword(from: "alex", to: "alex", baseURL: "https://ntf-ai.app", records: records))
        XCTAssertFalse(AccountCredentialGate.usernameChangeNeedsPassword(from: "alex", to: "sam", baseURL: base, records: records), "stock server")
        let typed = ServerCredential.basic(username: "alex", password: "typed")
        let derived = try await AccountCredentialGate.prepareOffMain(typed, baseURL: "https://ntf-ai.app", records: records, iterations: 1_000)
        XCTAssertEqual(derived, try AccountCredentialGate.prepare(typed, baseURL: "https://ntf-ai.app", records: records, iterations: 1_000))
        let onMain = try await CryptoWork.run { Thread.isMainThread }
        XCTAssertFalse(onMain)
    }

    /// Usernames are case-sensitive on the server: a session for "phil" that needs sign-in is never
    /// re-entered as "Phil", and a server that answers with another account than the session's
    /// gets its new token revoked and changes nothing here.
    @MainActor
    func testSignInAgainNeedsExactlyTheSameAccount() async throws {
        let phone = device()
        try await phone.session.signUp(username: "phil", password: "pw")
        server.passwords["Phil"] = AccountCrypto.authSecret(password: "pw", baseURL: base, username: "Phil", iterations: 1_000)
        server.tokens = [:]
        await phone.session.sync()
        XCTAssertTrue(phone.session.needsSignIn)
        server.requests = []
        do {
            try await phone.session.signIn(username: "Phil", password: "pw")
            XCTFail("another account")
        } catch {
            XCTAssertEqual(error as? AccountError, .alreadySignedIn)
        }
        XCTAssertTrue(server.requests.isEmpty, "refused before anything is sent")
        XCTAssertTrue(server.tokens.isEmpty)

        server.accountNameOverride = "Phil"
        let credentialBefore = phone.store.getBasicUser(baseUrl: base)
        do {
            try await phone.session.signIn(username: "phil", password: "pw")
            XCTFail("the server named another account")
        } catch {
            XCTAssertEqual(error as? AccountError, .alreadySignedIn)
        }
        XCTAssertTrue(server.tokens.isEmpty, "the new token is revoked")
        XCTAssertEqual(phone.store.getBasicUser(baseUrl: base), credentialBefore, "nothing saved")
        XCTAssertEqual(phone.session.username, "phil")

        server.accountNameOverride = nil
        try await phone.session.signIn(username: "phil", password: "pw")
        XCTAssertFalse(phone.session.needsSignIn)
    }

    @MainActor
    func testNewUsernamesAreLowercase() async throws {
        let phone = device()
        try await phone.session.signUp(username: "Phil", password: "pw")
        XCTAssertNotNil(server.passwords["phil"])
        XCTAssertNil(server.passwords["Phil"])
        XCTAssertEqual(phone.session.username, "phil")
    }

    func testAgentKeysAreToldApartByTheirScope() throws {
        let json = #"{"username":"alex","tokens":[{"token":"tk_a","label":"Agent","ntf_ai_scope":"messaging"},{"token":"tk_b","label":"iPhone"},{"token":"tk_c","ntf_ai_scope":"other"}]}"#
        let info = try JSONDecoder().decode(AccountInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.tokens?.map(\.isAgentKey), [true, false, false])
        XCTAssertEqual(info.tokens?.first?.label, "Agent")
    }
}
