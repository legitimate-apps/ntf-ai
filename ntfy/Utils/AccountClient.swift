// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

/// GET /v1/account, the fields accounts use (server/types.go `apiAccountResponse` in ntfy v2.38).
struct AccountInfo: Decodable, Equatable {
    struct Reservation: Decodable, Equatable {
        let topic: String
        let everyone: String
    }
    struct Tier: Decodable, Equatable {
        let code: String?
        let name: String?
    }
    struct Limits: Decodable, Equatable {
        let reservations: Int64?
    }
    struct Token: Decodable, Equatable {
        let token: String
        let label: String?
        let lastAccess: Int64?
        let expires: Int64?
        let provisioned: Bool?
        /// "messaging" on a token minted for an agent (ntf-ai.app servers); absent elsewhere.
        let scope: String?
        enum CodingKeys: String, CodingKey {
            case token, label, lastAccess = "last_access", expires, provisioned, scope = "ntf_ai_scope"
        }
        /// An agent key rather than a device sign-in. False until the server sends the scope.
        var isAgentKey: Bool { scope == "messaging" }
    }

    let username: String
    let role: String?
    let syncTopic: String?
    let subscriptions: [AccountTopic?]?
    let reservations: [Reservation]?
    let tier: Tier?
    let limits: Limits?
    let tokens: [Token]?

    enum CodingKeys: String, CodingKey {
        case username, role, syncTopic = "sync_topic", subscriptions, reservations, tier, limits, tokens
    }

    var isSignedIn: Bool { !username.isEmpty && username != "*" && role != "anonymous" }
    /// Admins can always reserve; users need a tier with a reservation limit above zero.
    var canReserveTopics: Bool { role == "admin" || (limits?.reservations ?? 0) > 0 }

    /// Saved topics on `baseURL` only, valid names, first occurrence wins. Same filter as the importer.
    func topics(on baseURL: String) -> [AccountTopic] {
        var seen = Set<String>()
        return (subscriptions ?? []).compactMap { $0 }.filter {
            normalizeBaseUrl($0.baseURL) == normalizeBaseUrl(baseURL)
                && isValidTopicName($0.topic) && seen.insert($0.topic).inserted
        }
    }

    /// Every saved topic a device may subscribe to, on any server (#195), grouped by
    /// `AccountSyncKey`. Entries it can't use are left out here and left alone in the account.
    var syncedTopics: [String: AccountSyncEntry] { AccountSyncEntry.group((subscriptions ?? []).compactMap { $0 }) }
}

/// GET {base}/v1/ntf-ai/account-capabilities (unauthenticated): what a notif server adds on top of
/// ntfy accounts. A stock server answers 404, which reads as `.stock`: the typed password goes to
/// the server as is, there is no vault or recovery, and private topics use stock reservations.
struct AccountCapabilities: Codable, Equatable {
    var version: Int = 0
    var authKdf: String?
    var vault: Bool = false
    var recovery: Bool = false
    var privateMint: Bool = false
    /// Tokens can be limited to messaging (`ntf_ai_scope`).
    var agentScope: Bool = false

    static let stock = AccountCapabilities()
    static let authKdfV1 = "notif-auth-v1"

    var derivesAuthSecret: Bool { authKdf == Self.authKdfV1 }

    enum CodingKeys: String, CodingKey {
        case version, authKdf = "auth_kdf", vault, recovery, privateMint = "private_mint", agentScope = "agent_scope"
    }

    init(version: Int = 0, authKdf: String? = nil, vault: Bool = false, recovery: Bool = false, privateMint: Bool = false) {
        self.version = version; self.authKdf = authKdf; self.vault = vault; self.recovery = recovery; self.privateMint = privateMint
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? c.decode(Int.self, forKey: .version)) ?? 0
        authKdf = try? c.decode(String.self, forKey: .authKdf)
        vault = (try? c.decode(Bool.self, forKey: .vault)) ?? false
        recovery = (try? c.decode(Bool.self, forKey: .recovery)) ?? false
        privateMint = (try? c.decode(Bool.self, forKey: .privateMint)) ?? false
        agentScope = (try? c.decode(Bool.self, forKey: .agentScope)) ?? false
    }
}

/// What went wrong talking to an account server. Server errors carry ntfy's numeric code
/// (server/errors.go) so the UI can say something specific.
enum AccountError: Error, Equatable {
    case invalidRequest
    case network(String)
    case decodeFailed
    /// The server answered as an anonymous visitor: the token is gone or was never valid.
    case notSignedIn
    /// 401 with 40190: the account this device's token belonged to was deleted (on another device).
    /// ntf-ai.app servers send it for 30 days after a deletion; stock ntfy never does.
    case accountDeleted
    case signupDisabled            // 40022
    case userExists                // 40901
    case invalidUsername           // 40046
    case wrongPassword             // 40026, or 401 on a Basic-auth login
    case unauthorized              // 40101
    /// 40391: a messaging-scoped key asked for something only a full token may do. The key still
    /// works for messages, so this never means "signed out".
    case keyNotAllowed
    case topicReserved             // 40902
    case reservationsNotAllowed    // 401 on reservation: no tier with reservations
    case reservationLimit          // 42907
    case rateLimited               // 429
    /// 42906: this network has made as many accounts as the server allows for now. The server checks this before it
    /// looks at the name, so it also answers for an account that already exists.
    case signUpLimit
    case notSupported              // 404: the server has no accounts (or this endpoint)
    case preconditionFailed        // 412
    case wrongRecoveryCode         // 401 on POST /v1/account/recover
    /// An account is signed in on this server already; sign out first.
    case alreadySignedIn
    /// Another spelling of the app's own server (http, a port, a path, userinfo). Only the exact
    /// https origin gets account credentials.
    case useOwnServerURL
    /// The vault came back without an ETag, so a write could overwrite another device's change.
    case missingETag
    /// The vault exists but this device can't open it (needs the password or recovery code).
    case vaultLocked
    /// The server once advertised notif-auth-v1 and now doesn't. Signing in would mean sending it the
    /// typed password, so the app refuses: "This server changed how sign-in works."
    case authSchemeChanged
    case vaultTooLarge             // 413 (41390): the vault is over the server's 64 KiB
    /// The keychain refused a write (the vault key or a recovery marker), so the step stopped.
    case keychainFailed
    /// The account's saved-topic list is longer than `AccountSession.maxSyncedTopics`; nothing in
    /// it was applied.
    case tooManyTopics
    /// The server sent an older vault than this device has seen (`VaultError.rolledBack`).
    case vaultRolledBack
    case server(status: Int, code: Int?, message: String?)

    /// A definite answer that the server refused (a 4xx other than 408 and 429). Timeouts, 5xx,
    /// 408, 429 and network errors leave the outcome unknown: the server may have applied it.
    static func isDefiniteRefusal(_ error: Error) -> Bool {
        guard let error = error as? AccountError else { return false }
        switch error {
        case .network, .rateLimited, .decodeFailed, .missingETag: return false
        case .server(let status, _, _): return (400..<500).contains(status) && status != 408 && status != 429
        default: return true
        }
    }

    static func from(status: Int, body: Data?) -> AccountError {
        struct Wire: Decodable { let code: Int?; let error: String? }
        let wire = body.flatMap { try? JSONDecoder().decode(Wire.self, from: $0) }
        switch (status, wire?.code) {
        case (_, 40022): return .signupDisabled
        case (_, 40901): return .userExists
        case (_, 40046): return .invalidUsername
        case (_, 40026): return .wrongPassword
        case (_, 40902): return .topicReserved
        case (_, 42906): return .signUpLimit
        case (_, 42907): return .reservationLimit
        case (_, 40391): return .keyNotAllowed
        case (401, 40190): return .accountDeleted
        case (413, _): return .vaultTooLarge
        case (401, _), (403, _): return .unauthorized
        case (404, _): return .notSupported
        case (412, _): return .preconditionFailed
        case (429, _): return .rateLimited
        default: return .server(status: status, code: wire?.code, message: wire?.error)
        }
    }

    /// The ntf-ai.app server's code for a token whose account was deleted.
    static let accountDeletedCode = 40190

    /// A 401 on a request signed with the account's own token: deleted (40190) or signed out (anything else).
    static func ownTokenRefused(body: Data?) -> AccountError {
        struct Wire: Decodable { let code: Int? }
        let code = body.flatMap { try? JSONDecoder().decode(Wire.self, from: $0) }?.code
        return code == accountDeletedCode ? .accountDeleted : .notSignedIn
    }
}

/// The ntfy account API (server/server_account.go). Requests go through `ApiService.newRequest`, so
/// custom headers, ntfy.sh/hosted aliasing and the cross-origin redirect guard all apply.
///
/// `credential` is the account's token once signed in. Sign-up and token creation pass their own.
struct AccountClient {
    let baseURL: String
    var credential: ServerCredential?
    var api: ApiService = .shared
    /// Tests inject a session with a stub URLProtocol; production uses a one-shot session.
    var session: URLSession?
    var timeout: TimeInterval = 15

    struct Response {
        let status: Int
        let data: Data
        let headers: [AnyHashable: Any]
        func header(_ name: String) -> String? {
            for (key, value) in headers where (key as? String)?.caseInsensitiveCompare(name) == .orderedSame {
                return value as? String
            }
            return nil
        }
    }

    // MARK: Capabilities

    /// Only a 404 means stock. Anything else that isn't a readable 200 (a challenge page, a captive
    /// portal, a 5xx) throws: guessing "stock" there would send a notif server the typed password.
    func capabilities() async throws -> AccountCapabilities {
        let response = try await send("GET", "/v1/ntf-ai/account-capabilities", credential: .some(nil))
        switch response.status {
        case 404:
            return .stock
        case 200:
            // A server's answer must carry a version >= 1 and, if present, a string auth_kdf. A JSON
            // body without them (a proxy's error page, `{}`) is not a notif server, and not "stock" either.
            // auth_kdf must be one this build knows: missing or unknown is an error, never "stock",
            // since stock would mean sending the typed password.
            struct Wire: Decodable {
                let version: Int
                let auth_kdf: String?
            }
            guard let wire = try? JSONDecoder().decode(Wire.self, from: response.data), wire.version >= 1,
                  wire.auth_kdf == AccountCapabilities.authKdfV1,
                  let capabilities = try? JSONDecoder().decode(AccountCapabilities.self, from: response.data) else {
                throw AccountError.decodeFailed
            }
            return capabilities
        default:
            try expectOK(response)
            throw AccountError.server(status: response.status, code: nil, message: nil)
        }
    }

    // MARK: Account

    /// POST /v1/account. Needs `enable-signup` on the server.
    func signUp(username: String, password: String) async throws {
        try await expectOK(send("POST", "/v1/account", json: ["username": username, "password": password], credential: .some(nil)))
    }

    /// POST /v1/account/token with Basic auth: a labeled token that never expires (`expires: 0`, as
    /// the web app's "never" option), so a phone that sits unused for days keeps receiving. The
    /// label shows in the web app's access token list, where it can be revoked.
    func createToken(username: String, password: String, label: String) async throws -> String {
        struct Wire: Decodable { let token: String }
        let response = try await send("POST", "/v1/account/token", json: ["label": label, "expires": 0],
                                      credential: .basic(username: username, password: password))
        if response.status == 401 { throw AccountError.wrongPassword }
        try expectOK(response)
        guard let token = try? JSONDecoder().decode(Wire.self, from: response.data).token, !token.isEmpty else {
            throw AccountError.decodeFailed
        }
        return token
    }

    /// GET /v1/account. Throws `notSignedIn` when the server treats the request as anonymous.
    func account() async throws -> AccountInfo {
        let response = try await send("GET", "/v1/account")
        // Our token is no longer valid: revoked, the password was reset elsewhere, or (40190) the
        // account was deleted.
        if response.status == 401 { throw AccountError.ownTokenRefused(body: response.data) }
        try expectOK(response)
        guard let info = try? JSONDecoder().decode(AccountInfo.self, from: response.data) else { throw AccountError.decodeFailed }
        guard info.isSignedIn else { throw AccountError.notSignedIn }
        return info
    }

    /// DELETE /v1/account/token: revokes `token`, or the token this client signs with when nil.
    func deleteToken(_ token: String? = nil) async throws {
        try await expectOK(send("DELETE", "/v1/account/token", headers: token.map { ["X-Token": $0] } ?? [:]))
    }

    /// What a token created for someone else may do. notif servers with `agent_scope` honour
    /// `.messaging`: publish, subscribe and poll, nothing on the account.
    enum TokenScope: Equatable {
        /// Everything the account can do, as stock ntfy tokens.
        case full
        /// `"ntf_ai_scope":"messaging"`: no tokens, vault, recovery, reservations, password or mint.
        case messaging
    }

    /// POST /v1/account/token as the signed-in account. `expires` is a Unix time; 0 never expires.
    /// Listing is `account().tokens`. The scope has no default, so every caller decides.
    func createAccessToken(label: String, expires: Int64 = 0, scope: TokenScope) async throws -> AccountInfo.Token {
        var json: [String: Any] = ["label": label, "expires": expires]
        if scope == .messaging { json["ntf_ai_scope"] = "messaging" }
        let response = try await send("POST", "/v1/account/token", json: json)
        try expectOK(response)
        guard let token = try? JSONDecoder().decode(AccountInfo.Token.self, from: response.data) else { throw AccountError.decodeFailed }
        return token
    }

    // MARK: Recovery (notif servers, `recovery` capability)

    /// PUT /v1/account/recovery: the server stores a bcrypt of `AccountCrypto.recoveryAuth(code:)`.
    /// It also wants the account's (derived) password, so a stolen token alone can't reset it.
    func setRecoverySecret(_ secret: String, password: String) async throws {
        try await expectOK(send("PUT", "/v1/account/recovery", json: ["recovery_secret": secret, "password": password]))
    }

    /// POST /v1/account/recover, unauthenticated. On 200 the password is changed and every token revoked.
    func recover(username: String, recoverySecret: String, newPassword: String) async throws {
        let response = try await send("POST", "/v1/account/recover",
                                      json: ["username": username, "recovery_secret": recoverySecret, "new_password": newPassword],
                                      credential: .some(nil))
        if response.status == 401 { throw AccountError.wrongRecoveryCode }
        try expectOK(response)
    }

    // MARK: Private topics (notif servers, `private_mint` capability)

    /// POST /v1/ntf-ai/private-topics: the server picks the name and reserves it to this account
    /// with everyone denied. Clients never choose private names there.
    func mintPrivateTopic() async throws -> String {
        struct Wire: Decodable { let topic: String }
        let response = try await send("POST", "/v1/ntf-ai/private-topics")
        // 401 here is "no tier" (the token was just used for the account); 429 42907 is "full".
        if response.status == 401 {
            if AccountError.ownTokenRefused(body: response.data) == .accountDeleted { throw AccountError.accountDeleted }
            throw AccountError.reservationsNotAllowed
        }
        try expectOK(response)
        guard let topic = try? JSONDecoder().decode(Wire.self, from: response.data).topic, isValidTopicName(topic) else {
            throw AccountError.decodeFailed
        }
        return topic
    }

    /// POST /v1/account/password. The server checks the current password itself.
    func changePassword(current: String, new: String) async throws {
        try await expectOK(send("POST", "/v1/account/password", json: ["password": current, "new_password": new]))
    }

    /// DELETE /v1/account (App Review 5.1.1(v)). The server confirms the password.
    func deleteAccount(password: String) async throws {
        try await expectOK(send("DELETE", "/v1/account", json: ["password": password]))
    }

    // MARK: Saved-topic list

    // An entry is keyed by its server's base URL and topic, and the server matches the base URL
    // exactly as stored. `server` is the entry's server (nil: this account's own), sent as given:
    // a change to an entry another client saved must use that client's spelling.

    func addSubscription(topic: String, displayName: String?, server: String? = nil) async throws {
        var body: [String: Any] = ["base_url": server ?? normalizeBaseUrl(baseURL), "topic": topic]
        if let displayName { body["display_name"] = displayName }
        let response = try await send("POST", "/v1/account/subscription", json: body)
        if response.status == 409 { return } // 40903: already saved, which is what we wanted.
        try expectOK(response)
    }

    func updateSubscription(topic: String, displayName: String?, server: String? = nil) async throws {
        var body: [String: Any] = ["base_url": server ?? normalizeBaseUrl(baseURL), "topic": topic]
        body["display_name"] = displayName ?? NSNull()
        try await expectOK(send("PATCH", "/v1/account/subscription", json: body))
    }

    /// DELETE carries its keys in headers (no body), as the server reads them.
    func deleteSubscription(topic: String, server: String? = nil) async throws {
        try await expectOK(send("DELETE", "/v1/account/subscription",
                                headers: ["X-BaseURL": server ?? normalizeBaseUrl(baseURL), "X-Topic": topic]))
    }

    // MARK: Reservations

    /// POST /v1/account/reservation. `everyone` is a ntfy permission: deny-all, read-only, write-only, read-write.
    func addReservation(topic: String, everyone: String = "deny-all") async throws {
        let response = try await send("POST", "/v1/account/reservation", json: ["topic": topic, "everyone": everyone])
        // 401 here is the server's "no tier, no reservations", not a bad token (unless it says deleted).
        if response.status == 401 {
            if AccountError.ownTokenRefused(body: response.data) == .accountDeleted { throw AccountError.accountDeleted }
            throw AccountError.reservationsNotAllowed
        }
        try expectOK(response)
    }

    func deleteReservation(topic: String, deleteMessages: Bool) async throws {
        try await expectOK(send("DELETE", "/v1/account/reservation/\(topic)",
                                headers: ["X-Delete-Messages": deleteMessages ? "true" : "false"]))
    }

    // MARK: Transport

    @discardableResult
    func expectOK(_ response: Response) throws -> Response {
        guard (200..<300).contains(response.status) else {
            throw AccountError.from(status: response.status, body: response.data)
        }
        return response
    }

    func send(_ method: String, _ path: String, json: [String: Any]? = nil, body: Data? = nil,
              headers: [String: String] = [:], credential override: ServerCredential?? = .none) async throws -> Response {
        guard let url = URL(string: normalizeBaseUrl(baseURL) + path) else { throw AccountError.invalidRequest }
        let credential: ServerCredential? = override ?? self.credential
        var request = api.newRequest(url: url, baseUrl: baseURL, user: credential)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let json {
            request.httpBody = try? JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if let body {
            request.httpBody = body
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return try await withCheckedThrowingContinuation { continuation in
            api.runOneShot(request, timeout: timeout, baseUrl: baseURL, session: session) { data, response, error in
                if let error {
                    continuation.resume(throwing: AccountError.network(error.localizedDescription))
                    return
                }
                guard let http = response as? HTTPURLResponse else {
                    continuation.resume(throwing: AccountError.network("no response"))
                    return
                }
                continuation.resume(returning: Response(status: http.statusCode, data: data ?? Data(), headers: http.allHeaderFields))
            }
        }
    }
}
