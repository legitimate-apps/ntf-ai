// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CryptoKit
import UIKit

/// Where a private topic's key lives, for the UI to say.
enum PrivateTopicKeyStorage: Equatable {
    /// In the account vault: every device signed in to this account can read the topic.
    case accountVault
    /// Only on this device, as a per-topic password, because the server has no vault (stock ntfy
    /// servers). Other devices need the password typed in, as for any encrypted topic.
    case thisDeviceOnly
}

/// Whether this account can make a private topic now, and if not, why.
enum PrivateTopicAvailability: Equatable {
    case available(PrivateTopicKeyStorage)
    case unavailable(Reason)

    enum Reason: Equatable {
        case notSignedIn
        /// A stock server whose tier gives this account no topic reservations.
        case noReservations
        /// The vault is locked on this device; the recovery code opens it.
        case vaultLocked
        /// The account has as many private topics as its tier allows (notif free tier: 10).
        case limitReached
    }
}

struct PrivateTopic: Equatable {
    let baseURL: String
    let topic: String
    let keyStorage: PrivateTopicKeyStorage
    var url: String { topicUrl(baseUrl: baseURL, topic: topic) }
}

/// One optional account on one ntfy server: sign up, sign in, sign out, password, recovery,
/// deletion, the saved-topic sync and the vault that carries private topic keys between devices.
///
/// The account's token is stored as the server's login (`Store.saveUser`, Keychain), so every
/// existing request path (polls, publishes, attachments, the extension) authenticates with it.
///
/// What the server sees depends on its capabilities (`AccountCapabilities`): a notif server gets a
/// derived auth secret and never the typed password, so it can't open the vault; a stock server
/// (ntfy.sh, self-hosted) gets the typed password, as every ntfy client sends it, and has no vault.
@MainActor
final class AccountSession: ObservableObject {
    enum VaultState: Equatable {
        case unknown
        case ready
        /// The server has no vault: private topics keep their key on this device only.
        case unsupported
        /// The vault exists but this device has neither the master key nor a password that opens it
        /// (the password was changed outside notif). The recovery code opens it.
        case needsRecoveryCode
        case failed(AccountError)
    }

    let baseURL: String
    @Published private(set) var username: String?
    @Published private(set) var vaultState: VaultState = .unknown
    @Published private(set) var lastError: AccountError?
    @Published private(set) var syncing = false
    @Published private(set) var capabilities: AccountCapabilities?
    /// From the last GET /v1/account: whether stock reservations are open to this account.
    @Published private(set) var canReserveTopics = false
    /// The account's access tokens (this device's, agents', the CLI's), from the last GET /v1/account.
    @Published private(set) var tokens: [AccountInfo.Token] = []
    /// False when the last GET /v1/account left "tokens" out (a notif server that couldn't read key scopes
    /// fails closed that way): the list is unknown, not empty.
    @Published private(set) var tokensListed = false
    /// A recovery code exists that the server doesn't know yet (registering it needs the password).
    /// The UI should ask for the password; signing in or changing the password registers it.
    @Published private(set) var recoveryCodePending = false
    /// The last recovery-code rotation (after `recover`) didn't complete: the current code still
    /// works and no new one was issued.
    @Published private(set) var recoveryRotationFailed = false
    /// The server stopped accepting this device's token (revoked, or the password was reset on
    /// another device). Nothing is removed: signing in again as the same account clears it.
    @Published private(set) var needsSignIn = false
    /// The server said this device's account was deleted (40190, on another device). Its private
    /// topics and secrets are gone from here; this names it until the person has seen the notice.
    @Published private(set) var deletedElsewhere: String?
    /// A rotation stopped before the server answered, so which code works is unknown. Both wraps
    /// are kept; the next password entry (sign-in, password change, `resetRecoveryCode`) issues a
    /// fresh code to show once.
    ///
    /// Read from the keychain record, so it can't drift: deleting the record clears it. While this
    /// process is itself waiting on a rotation's server step it is false.
    /// TODO(accounts UI, next PR): on launch, when true, raise "Finish setting up your recovery
    /// code" (asks for the password, calls `resetRecoveryCode(password:)`, shows the code once).
    var recoveryCodeNeedsReset: Bool {
        !rotationInProgress && keyStore.masterKey(account: rotationInFlightID) != nil
    }
    /// This process is between writing the in-flight record and the server's answer.
    private var rotationInProgress = false
    /// Bumped by sign-in and sign-out. Work that awaited across a change drops its results.
    private var generation = 0
    /// Why the server last refused a new private topic, until the account's reservations drop.
    @Published private(set) var privateTopicRefusal: PrivateTopicAvailability.Reason?
    private var reservationsAtRefusal = 0
    private var reservationCount = 0

    var isSignedIn: Bool { username != nil }

    var privateTopicAvailability: PrivateTopicAvailability {
        guard isSignedIn else { return .unavailable(.notSignedIn) }
        if vaultState == .needsRecoveryCode { return .unavailable(.vaultLocked) }
        if let privateTopicRefusal { return .unavailable(privateTopicRefusal) }
        let caps = capabilities ?? .stock
        guard caps.privateMint || canReserveTopics else { return .unavailable(.noReservations) }
        return .available(caps.vault && vaultState != .unsupported ? .accountVault : .thisDeviceOnly)
    }

    private let store: Store
    private let records: AccountRecords
    private let keyStore: AccountKeyStoring
    private let makeClient: (ServerCredential?) -> AccountClient
    /// (server, topic): subscribes this device the way the Add topic screen does.
    private let subscribeLocally: (String, String) -> Void
    private let unsubscribeLocally: (Subscription) -> Void
    private let iterations: UInt32
    private let authIterations: UInt32
    private let deviceLabel: String
    private let watchSyncTopic: Bool
    private var iterationRange: ClosedRange<UInt32> { min(iterations, VaultCrypto.allowedIterations.lowerBound)...VaultCrypto.allowedIterations.upperBound }
    private var resyncRequested = false
    private var stream: AccountSyncStream?
    private var debounce: Task<Void, Never>?

    init(baseURL: String, store: Store = .shared, records: AccountRecords = .shared,
         keyStore: AccountKeyStoring = KeychainAccountKeyStore.shared,
         makeClient: ((String, ServerCredential?) -> AccountClient)? = nil,
         subscribeLocally: ((String, String) -> Void)? = nil,
         unsubscribeLocally: ((Subscription) -> Void)? = nil,
         iterations: UInt32 = VaultCrypto.defaultIterations,
         authIterations: UInt32 = AccountCrypto.authIterations,
         deviceLabel: String = AccountSession.defaultDeviceLabel(isMac: ProcessInfo.processInfo.isiOSAppOnMac,
                                                                 model: UIDevice.current.model),
         watchSyncTopic: Bool = true) {
        let baseURL = normalizeBaseUrl(baseURL)
        self.baseURL = baseURL
        self.store = store
        self.records = records
        self.keyStore = keyStore
        let factory = makeClient ?? { AccountClient(baseURL: $0, credential: $1) }
        self.makeClient = { factory(baseURL, $0) }
        self.subscribeLocally = subscribeLocally ?? { SubscriptionManager(store: store).subscribe(baseUrl: $0, topic: $1) }
        self.unsubscribeLocally = unsubscribeLocally ?? { SubscriptionManager(store: store).unsubscribe($0) }
        self.iterations = iterations
        self.authIterations = authIterations
        self.deviceLabel = deviceLabel
        self.watchSyncTopic = watchSyncTopic
        self.username = records.record(baseURL: baseURL)?.username
        self.capabilities = records.capabilities(baseURL: baseURL)
        self.deletedElsewhere = records.deletedElsewhere(baseURL: baseURL)
    }

    /// The label this device's sign-in carries on the account's device list. The iPad app on a Mac
    /// reports itself as an iPad, so it is named here.
    nonisolated static func defaultDeviceLabel(isMac: Bool, model: String) -> String {
        "notif (\(isMac ? "Mac" : model))"
    }

    private var token: ServerCredential? {
        let credential = store.getBasicUser(baseUrl: baseURL)
        guard case .accessToken = credential else { return nil }
        return credential
    }

    private var keyID: String { baseURL + "|" + (username ?? "") }

    private var masterKey: SymmetricKey? { keyStore.masterKey(account: keyID).map(SymmetricKey.init) }

    /// The most a synced list may hold. A longer one is refused whole: applying part of it would
    /// read the rest as removed.
    static let maxSyncedTopics = 500

    /// Highest vault counter seen for this account. Kept across sign-out, removed with the account.
    private var floorID: String { "vault-seq|" + keyID }
    /// A new master key between the re-keying write and `keep`, so a crash between them can't strand
    /// the vault under a key this device lost.
    private var rekeyID: String { "vault-rekey|" + keyID }

    private func vault(_ client: AccountClient, _ key: SymmetricKey) -> AccountVault {
        let id = floorID, keyStore = keyStore
        let floor = VaultFloor(
            get: { keyStore.masterKey(account: id).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0 },
            set: { keyStore.setMasterKey(Data(String($0).utf8), account: id) })
        return AccountVault(remote: VaultRemote(client: client), masterKey: key, floor: floor)
    }

    /// Signing in is allowed when signed out, or again as the same account after the server stopped
    /// taking this device's token. Server usernames are case-sensitive, so "Phil" is not "phil".
    private func canSignIn(as username: String) -> Bool {
        !isSignedIn || (needsSignIn && self.username == username)
    }

    /// A 401 with our own token. Signed out (revoked, password reset): mark the session, keep
    /// everything. Deleted (40190): do here what deleting it here does.
    private func noteAuthFailure(_ error: Error) {
        guard isSignedIn, let error = error as? AccountError else { return }
        switch error {
        case .notSignedIn:
            needsSignIn = true
            stopWatching()
        case .accountDeleted:
            forgetDeletedAccount()
        default:
            return
        }
    }

    /// The account was deleted on another device: its private topics (rows, notifications, topic
    /// passwords) and every account secret leave this device, as after `deleteAccount`; public topics
    /// stay. The vault can't be read any more, so the private topics are the ones this device noted.
    private func forgetDeletedAccount() {
        guard let name = username else { return }
        let noted = Set(records.record(baseURL: baseURL)?.privateTopics ?? [])
        let rows = localSubscriptions().filter { noted.contains($0.key) }.map(\.value)
        records.setDeletedElsewhere(name, baseURL: baseURL)
        deletedElsewhere = name
        forgetLocally(removing: rows, everything: true)
        lastError = .accountDeleted
    }

    /// The person has seen the deleted-account notice.
    func acknowledgeDeletedElsewhere() {
        records.setDeletedElsewhere(nil, baseURL: baseURL)
        deletedElsewhere = nil
    }

    // MARK: Capabilities and secrets

    /// Asks the server how it wants passwords, before every call that sends one.
    ///
    /// - Only a 404 means stock, and stock is never stored: a server probed before its notif deploy
    ///   is probed again next time.
    /// - A server that once advertised notif-auth-v1 is pinned. It never gets a typed password
    ///   again: if it later answers 404, this throws `.authSchemeChanged` for the UI to show. If it
    ///   can't be reached, the pin stands and the derived secret is used.
    func loadCapabilities() async throws -> AccountCapabilities {
        // Userinfo, a query or a fragment can't be part of an account server's identity.
        guard AccountServerID.validated(baseURL) != nil else { throw AccountError.invalidRequest }
        if case .refuse(let error) = records.coverage(baseURL: baseURL) { throw error }
        let isPinned = records.authPin(baseURL: baseURL) != nil
        // With a pin, the cached capabilities may be gone or unreadable; the pin alone still means
        // notif-auth-v1.
        let pinned = isPinned
            ? (records.capabilities(baseURL: baseURL).flatMap { $0.derivesAuthSecret ? $0 : nil }
               ?? AccountCapabilities(version: 1, authKdf: AccountCapabilities.authKdfV1))
            : nil
        let fetched: AccountCapabilities
        do {
            fetched = try await makeClient(nil).capabilities()
        } catch {
            if let pinned {
                capabilities = pinned
                return pinned
            }
            lastError = error as? AccountError
            throw error
        }
        if let pinned, !fetched.derivesAuthSecret {
            capabilities = pinned
            lastError = .authSchemeChanged
            throw AccountError.authSchemeChanged
        }
        records.setCapabilities(fetched, baseURL: baseURL)
        capabilities = fetched
        return fetched
    }

    /// The password the server gets: the derived auth secret on notif servers, as typed elsewhere.
    /// PBKDF2 runs off the main thread.
    private func serverPassword(_ password: String, username: String, capabilities caps: AccountCapabilities) async throws -> String {
        guard caps.derivesAuthSecret else { return password }
        let baseURL = baseURL, iterations = authIterations
        let secret = await Task.detached(priority: .userInitiated) {
            AccountCrypto.authSecret(password: password, baseURL: baseURL, username: username, iterations: iterations)
        }.value
        guard let secret else { throw VaultError.cryptoFailed }
        return secret
    }

    /// A login already saved for this server that signing in as `username` would replace, so the UI
    /// can warn first. Nil when there is none or it is this same account.
    enum ReplacedLogin: Equatable {
        case user(String)
        /// An access token whose account this device doesn't know.
        case accessToken
    }

    func loginReplaced(bySigningInAs username: String) -> ReplacedLogin? {
        switch store.getBasicUser(baseUrl: baseURL) {
        case .basic(let existing, _)?:
            return existing == username ? nil : .user(existing)
        case .accessToken?:
            guard let known = records.record(baseURL: baseURL)?.username else { return .accessToken }
            return known == username ? nil : .user(known)
        case nil:
            return nil
        }
    }

    // MARK: Sign up, in, out

    /// Creates the account and signs in. Returns the recovery code to show once (notif servers),
    /// or nil when the server has neither recovery nor a vault.
    @discardableResult
    func signUp(username: String, password: String) async throws -> String? {
        guard !isSignedIn else { throw AccountError.alreadySignedIn }
        // New usernames are lowercase, so two accounts never differ only by case (the auth salt
        // already lowercases them). Sign-in sends what was typed, for accounts made elsewhere.
        let username = username.lowercased()
        let secret = try await serverPassword(password, username: username, capabilities: loadCapabilities())
        let earlier = unfinishedSignUp.flatMap { $0.username == username && $0.secret == secret ? $0 : nil }
        // What to say if the account turns out not to be ours after all.
        var refusal = AccountError.userExists
        if earlier?.created != true {
            unfinishedSignUp = (username, secret, false)
            do {
                try await run { try await makeClient(nil).signUp(username: username, password: secret) }
            } catch AccountError.userExists where earlier != nil {
                // Most likely ours, from the try whose answer got lost. Only the right password opens it.
            } catch AccountError.signUpLimit where earlier != nil {
                // The lost try may have been the last one this network had: the server says this before it looks at the name.
                refusal = .signUpLimit
            } catch {
                if AccountError.isDefiniteRefusal(error) { unfinishedSignUp = nil }
                throw error
            }
        }
        unfinishedSignUp = (username, secret, true)
        do {
            let code = try await signIn(username: username, password: password)
            unfinishedSignUp = nil
            return code
        } catch AccountError.wrongPassword {
            unfinishedSignUp = nil
            lastError = refusal
            throw refusal
        }
    }

    /// A sign-up that hasn't got as far as signing in: the connection dropped on the way. The server
    /// may hold the account (`created`: it does), so the same name and password again finish it.
    private var unfinishedSignUp: (username: String, secret: String, created: Bool)?
    /// A password change whose answer got lost, with the wrap it left in the vault.
    private var unfinishedPasswordChange: (secret: String, wrap: VaultCrypto.PasswordWrap?)?

    /// Mints a labeled token, stores it as this server's login and opens (or creates) the vault.
    /// Returns a recovery code only when this sign-in created one.
    @discardableResult
    func signIn(username: String, password: String) async throws -> String? {
        try await signIn(username: username, password: password, recoveryCode: nil).newCode
    }

    private func signIn(username: String, password: String, recoveryCode: String?) async throws -> (newCode: String?, authSecret: String) {
        // Never overwrite a signed-in account: its private topics, keys and list would be left behind
        // or carried into the other account. The UI offers to sign out first. The same account may
        // sign in again once the server stopped taking this device's token (`needsSignIn`).
        guard canSignIn(as: username) else { throw AccountError.alreadySignedIn }
        let secret = try await serverPassword(password, username: username, capabilities: loadCapabilities())
        let token = try await run {
            try await makeClient(nil).createToken(username: username, password: secret, label: deviceLabel)
        }
        let credential = ServerCredential.accessToken(token)
        let info: AccountInfo
        do {
            info = try await run { try await makeClient(credential).account() }
        } catch {
            try? await makeClient(credential).deleteToken()
            throw error
        }
        // Signing in again over a session that needs it: the server must name the same account,
        // exactly, or this sign-in would run over the other account's data here.
        if isSignedIn, info.username != self.username {
            try? await makeClient(credential).deleteToken()
            lastError = .alreadySignedIn
            throw AccountError.alreadySignedIn
        }
        guard store.saveUser(baseUrl: baseURL, credential: credential) else {
            try? await makeClient(credential).deleteToken()
            throw AccountError.invalidRequest
        }
        // Another account on this server, or none: start from an empty snapshot so nothing is removed.
        let previous = records.record(baseURL: baseURL)
        let snapshot = previous?.username == info.username ? previous?.snapshot ?? [:] : [:]
        records.set(AccountRecord(username: info.username, syncTopic: info.syncTopic, snapshot: snapshot), baseURL: baseURL)
        self.username = info.username
        needsSignIn = false
        if deletedElsewhere != nil { acknowledgeDeletedElsewhere() }
        generation += 1
        absorb(info)
        lastError = nil
        // The typed password is here: a code still waiting for the server can be registered now.
        await registerPendingRecoverySecret(client: makeClient(credential), authSecret: secret)
        var newCode = await openVault(password: password, recoveryCode: recoveryCode, authSecret: secret)
        if recoveryCodeNeedsReset, let fresh = await issueFreshRecoveryCode(client: makeClient(credential), authSecret: secret) {
            newCode = fresh
        }
        await sync()
        startWatching()
        return (newCode, secret)
    }

    /// Forgot the password: the recovery code sets a new one (notif servers, `recovery` capability).
    /// The server revokes every token, so other devices sign in again with the new password. The
    /// vault opens with the code and is re-wrapped for the new password.
    ///
    /// The server doesn't retire a used code, so this replaces it: a new code wraps the vault and is
    /// registered with the server. The return value is that new code, to show once ("Your old
    /// recovery code no longer works"). Nil if the rotation failed; the old code then still works.
    @discardableResult
    func recover(username: String, recoveryCode: String, newPassword: String) async throws -> String? {
        guard canSignIn(as: username) else { throw AccountError.alreadySignedIn }
        guard VaultCrypto.validRecoveryCode(recoveryCode) != nil else { throw AccountError.wrongRecoveryCode }
        let caps = try await loadCapabilities()
        guard caps.recovery else { throw AccountError.notSupported }
        let secret = try await serverPassword(newPassword, username: username, capabilities: caps)
        try await run {
            try await makeClient(nil).recover(username: username, recoverySecret: AccountCrypto.recoveryAuth(code: recoveryCode), newPassword: secret)
        }
        let signedIn = try await signIn(username: username, password: newPassword, recoveryCode: recoveryCode)
        return await rotateRecoveryCode(authSecret: signedIn.authSecret, usedCode: recoveryCode, newPassword: newPassword)
    }

    /// All or nothing, like a password change, and the vault is re-keyed on the way: a new master
    /// key seals the same contents, so no old password, old code or key cached on another device
    /// opens what is written from now on. The re-keyed vault holds wraps for the code just used
    /// (the server holds it, it just accepted it) and the new one; the new secret goes to the server
    /// (one immediate retry); then the old wrap is dropped and the new code returned.
    /// - Refused (a definite 4xx): the new wrap goes, the code just used stays, and
    ///   `recoveryRotationFailed` says the current code still works. The new code is never shown.
    /// - Unknown (timeout, 5xx, 408, 429, network): the server may have taken it. The in-flight
    ///   record stays, both wraps stay, and `recoveryCodeNeedsReset` asks for the password, as after
    ///   a crash. The new code is kept (`freshCodeID`) so that step registers it again instead of
    ///   adding another wrap.
    ///
    /// The keychain marker names the wrap whose code the server accepts, and every sync prunes the
    /// vault to it until that write succeeds.
    private func rotateRecoveryCode(authSecret: String, usedCode: String, newPassword: String) async -> String? {
        recoveryRotationFailed = false
        rotationInProgress = true
        defer { rotationInProgress = false; objectWillChange.send() }
        let client = makeClient(token)
        let code = VaultCrypto.newRecoveryCode()
        let secret = AccountCrypto.recoveryAuth(code: code)
        var serverWrap: VaultCrypto.RecoveryWrap?
        var newWrap: VaultCrypto.RecoveryWrap?
        if capabilities?.vault == true {
            guard vaultState == .ready, let masterKey else {
                recoveryRotationFailed = true
                return nil
            }
            // An unresolved rotation (here, or on another device: the vault still holds more than
            // one recovery wrap) is never stacked on. Only the password-entry resolution ends it,
            // so the vault never holds more than the two candidate codes plus the password wrap.
            guard rotationInFlightKeep() == nil else { return nil }
            var unresolved = false
            var earlierWraps: [VaultCrypto.RecoveryWrap] = []
            let newKey = SymmetricKey(size: .bits256)
            do {
                let iterations = iterations
                let wraps = try await CryptoWork.run {
                    (try VaultCrypto.recoveryWrap(newKey, code: usedCode), try VaultCrypto.recoveryWrap(newKey, code: code),
                     try VaultCrypto.passwordWrap(newKey, password: newPassword, iterations: iterations))
                }
                guard keyStore.setMasterKey(newKey.withUnsafeBytes { Data($0) }, account: rekeyID) else { throw AccountError.keychainFailed }
                try await vault(client, masterKey).updateBlob(rekeyingTo: newKey) { blob in
                    earlierWraps = try VaultCrypto.recoveryWraps(blob)
                    guard earlierWraps.count <= 1 else {
                        unresolved = true
                        throw VaultError.tooManyWraps
                    }
                    return try VaultCrypto.rekeyed(blob, from: masterKey, to: newKey, passwordWraps: [wraps.2], recoveryWraps: [wraps.0, wraps.1])
                }
                serverWrap = wraps.0
                newWrap = wraps.1
            } catch _ where unresolved {
                keyStore.deleteMasterKey(account: rekeyID)
                // Treat it as this device's own unresolved rotation: keep every candidate, ask for
                // the password (recoveryCodeNeedsReset).
                writeRotationInFlight(keep: earlierWraps.map(\.box))
                return nil
            } catch {
                keyStore.deleteMasterKey(account: rekeyID)
                lastError = error as? AccountError
                recoveryRotationFailed = true
                return nil
            }
            // The vault is under the new key now. Should the keychain refuse it here, the key stays
            // under `rekeyID` and the next sync picks it up.
            if keep(newKey) { keyStore.deleteMasterKey(account: rekeyID) }
            // Until the server answers, nobody knows which code it holds. Should the app stop here,
            // launch finds this record, keeps these wraps and asks for the password to issue a fresh code.
            if let serverWrap, let newWrap {
                guard writeRotationInFlight(keep: [serverWrap.box, newWrap.box]) else {
                    // Without the record a crash could lose track of the server's code: don't send it.
                    await dropRecoveryWrap(newWrap, client: client)
                    keyStore.setMasterKey(serverWrap.box, account: recoveryKeepID)
                    lastError = .keychainFailed
                    recoveryRotationFailed = true
                    return nil
                }
            }
            keyStore.setMasterKey(Data(code.utf8), account: freshCodeID)
        }
        let outcome = await register(secret, client: client, authSecret: authSecret)
        guard let newWrap, let serverWrap else { return outcome == .accepted ? code : nil }
        switch outcome {
        case .accepted:
            keyStore.setMasterKey(newWrap.box, account: recoveryKeepID)
            keyStore.deleteMasterKey(account: rotationInFlightID)
            keyStore.deleteMasterKey(account: freshCodeID)
        case .refused:
            // The code just used is the one the server still holds.
            keyStore.deleteMasterKey(account: rotationInFlightID)
            keyStore.deleteMasterKey(account: freshCodeID)
            keyStore.setMasterKey(serverWrap.box, account: recoveryKeepID)
            recoveryRotationFailed = true
        case .unknown:
            return nil // The record stays; recoveryCodeNeedsReset turns true when this returns.
        }
        for _ in 0..<2 { if await pruneRecoveryWraps(client: client) { break } }
        return outcome == .accepted ? code : nil
    }

    private func dropRecoveryWrap(_ wrap: VaultCrypto.RecoveryWrap, client: AccountClient) async {
        guard let masterKey else { return }
        try? await vault(client, masterKey).updateBlob { blob in
            try VaultCrypto.replacingRecoveryWraps(blob, with: VaultCrypto.recoveryWraps(blob).filter { $0 != wrap })
        }
    }

    private enum Registration { case accepted, refused, unknown }

    /// PUT /v1/account/recovery, tried twice. Only a definite 4xx is a refusal.
    private func register(_ secret: String, client: AccountClient, authSecret: String) async -> Registration {
        var last: Error?
        for _ in 0..<2 {
            do {
                try await client.setRecoverySecret(secret, password: authSecret)
                return .accepted
            } catch {
                last = error
                if AccountError.isDefiniteRefusal(error) { break }
            }
        }
        lastError = last as? AccountError
        return last.map { AccountError.isDefiniteRefusal($0) } == true ? .refused : .unknown
    }

    private var recoveryKeepID: String { "recovery-keep|" + keyID }
    /// Written before a rotation's server step, cleared when it resolves. Found later, it means the
    /// app stopped mid-step: which code the server holds is unknown.
    private var rotationInFlightID: String { "recovery-rotation|" + keyID }
    /// A code sent to the server whose answer never came. The password-entry step registers this
    /// same code again rather than adding a wrap for yet another one.
    private var freshCodeID: String { "recovery-fresh|" + keyID }

    /// The wraps to keep while a registration's outcome is unknown: every code the server might hold.
    @discardableResult
    private func writeRotationInFlight(keep: [Data]) -> Bool {
        let record = ["keep": keep.map { $0.base64EncodedString() }]
        guard let data = try? JSONEncoder().encode(record) else { return false }
        return keyStore.setMasterKey(data, account: rotationInFlightID)
    }

    private func rotationInFlightKeep() -> [Data]? {
        guard let data = keyStore.masterKey(account: rotationInFlightID) else { return nil }
        let record = (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
        return (record["keep"] ?? []).compactMap { Data(base64Encoded: $0) }
    }

    /// After a rotation whose outcome is unknown, or whenever the user asks: issues a fresh code
    /// while the password is in memory. Adds its wrap, registers it, then prunes every other wrap
    /// and clears the in-flight record. Returns the code to show once; nil if the server refused
    /// (both earlier wraps stay, and `recoveryCodeNeedsReset` stays set).
    ///
    /// A code already sent once with no answer (`freshCodeID`) is sent again, with the wrap it
    /// already has, so repeated unknown answers never add wraps.
    private func issueFreshRecoveryCode(client: AccountClient, authSecret: String) async -> String? {
        guard capabilities?.vault == true, vaultState == .ready, let masterKey else { return nil }
        let retried = keyStore.masterKey(account: freshCodeID).flatMap { String(data: $0, encoding: .utf8) }
        let code = retried ?? VaultCrypto.newRecoveryCode()
        let accountVault = vault(client, masterKey)
        let previousRecord = keyStore.masterKey(account: rotationInFlightID)
        let previousKeep = rotationInFlightKeep()
        var earlier: [VaultCrypto.RecoveryWrap] = []
        var existing: VaultCrypto.RecoveryWrap?
        let fresh: VaultCrypto.RecoveryWrap
        do {
            let made = try await CryptoWork.run { try VaultCrypto.recoveryWrap(masterKey, code: code) }
            try await accountVault.updateBlob { blob in
                _ = try VaultCrypto.open(blob, masterKey: masterKey)
                earlier = try VaultCrypto.recoveryWraps(blob)
                existing = retried == nil ? nil : try VaultCrypto.recoveryWrap(matching: code, in: blob)
                if existing != nil { return blob }
                return try VaultCrypto.replacingRecoveryWraps(blob, with: earlier + [made])
            }
            fresh = existing ?? made
        } catch {
            lastError = error as? AccountError
            return nil
        }
        // A crash or lost answer from here on is an unresolved rotation like any other.
        var keep = previousKeep ?? earlier.map(\.box)
        if !keep.contains(fresh.box) { keep.append(fresh.box) }
        guard writeRotationInFlight(keep: keep), retried != nil || keyStore.setMasterKey(Data(code.utf8), account: freshCodeID) else {
            if existing == nil { await dropRecoveryWrap(fresh, client: client) }
            if let previousRecord { keyStore.setMasterKey(previousRecord, account: rotationInFlightID) }
            lastError = .keychainFailed
            return nil
        }
        switch await register(AccountCrypto.recoveryAuth(code: code), client: client, authSecret: authSecret) {
        case .accepted:
            break
        case .refused:
            if retried != nil {
                // Sent before with no answer: the server may still hold it, so it stays a candidate.
                if let previousRecord { keyStore.setMasterKey(previousRecord, account: rotationInFlightID) }
            } else {
                if let previousRecord { keyStore.setMasterKey(previousRecord, account: rotationInFlightID) }
                else { keyStore.deleteMasterKey(account: rotationInFlightID) }
                keyStore.deleteMasterKey(account: freshCodeID)
                await dropRecoveryWrap(fresh, client: client)
            }
            objectWillChange.send()
            return nil
        case .unknown:
            objectWillChange.send()
            return nil
        }
        keyStore.setMasterKey(fresh.box, account: recoveryKeepID)
        keyStore.deleteMasterKey(account: rotationInFlightID)
        keyStore.deleteMasterKey(account: freshCodeID)
        keyStore.deleteMasterKey(account: pendingRecoveryID)
        objectWillChange.send()
        recoveryCodePending = false
        for _ in 0..<2 { if await pruneRecoveryWraps(client: client) { break } }
        return code
    }

    /// Sign-up whose code the server didn't take yet (`signUp` returned nil, `recoveryCodeNeedsReset`):
    /// sends the same code again with the password still in memory and returns it once accepted.
    /// The same as `resetRecoveryCode`, named for the sign-up flow.
    func retryRecoveryRegistration(password: String) async throws -> String? {
        try await resetRecoveryCode(password: password)
    }

    /// The "Set up a new recovery code" prompt: asks for the password, returns the code to show once.
    func resetRecoveryCode(password: String) async throws -> String? {
        guard let username else { throw AccountError.notSignedIn }
        let secret = try await serverPassword(password, username: username, capabilities: loadCapabilities())
        // The server checks the password when the code is registered; on refusal the fresh wrap is
        // dropped again, so a wrong password leaves the vault as it was.
        lastError = nil
        guard let code = await issueFreshRecoveryCode(client: makeClient(token), authSecret: secret) else {
            throw lastError ?? AccountError.unauthorized
        }
        return code
    }

    /// Cuts the vault's recovery wraps down to the one the keychain marker names, then clears the
    /// marker. True when nothing is left to do.
    @discardableResult
    private func pruneRecoveryWraps(client: AccountClient) async -> Bool {
        guard let masterKey else { return false }
        // A rotation with an unknown outcome: either of its two codes may be the server's, so both
        // stay until the password issues a fresh one. Anything else still goes.
        if let inFlight = rotationInFlightKeep() {
            let keep = Set(inFlight)
            guard !keep.isEmpty else { return false }
            try? await vault(client, masterKey).updateBlob { blob in
                let wraps = try VaultCrypto.recoveryWraps(blob)
                let kept = wraps.filter { keep.contains($0.box) }
                return kept.isEmpty || kept.count == wraps.count ? blob : try VaultCrypto.replacingRecoveryWraps(blob, with: kept)
            }
            return false
        }
        guard let keep = keyStore.masterKey(account: recoveryKeepID) else { return true }
        do {
            try await vault(client, masterKey).updateBlob { blob in
                let wraps = try VaultCrypto.recoveryWraps(blob)
                let kept = wraps.filter { $0.box == keep }
                // The marked wrap is gone (another device rotated since): nothing of ours to prune.
                return kept.isEmpty || kept.count == wraps.count ? blob : try VaultCrypto.replacingRecoveryWraps(blob, with: kept)
            }
        } catch {
            return false
        }
        keyStore.deleteMasterKey(account: recoveryKeepID)
        return true
    }

    /// Revokes the token on the server and forgets the account here. Topics stay subscribed;
    /// topics that need the login stop receiving until signed in again. A revoke that can't reach
    /// the server is queued and tried again at the next launch (`retryPendingRevokes`).
    func signOut() async {
        debounce?.cancel()
        generation += 1 // A sync in flight stops writing from here on.
        let privateRows = await privateSubscriptions()
        if let token, case .accessToken(let value) = token {
            do {
                try await makeClient(token).deleteToken()
            } catch where !AccountError.isDefiniteRefusal(error) {
                Self.queueRevoke(PendingRevoke(baseURL: baseURL, token: value), keyStore: keyStore)
            } catch {
                // 401/404: the token is gone already.
            }
        }
        forgetLocally(removing: privateRows)
    }

    struct PendingRevoke: Codable, Equatable {
        let baseURL: String
        let token: String
    }

    private static let pendingRevokesID = "revoke-pending"

    static func pendingRevokes(keyStore: AccountKeyStoring = KeychainAccountKeyStore.shared) -> [PendingRevoke] {
        keyStore.masterKey(account: pendingRevokesID).flatMap { try? JSONDecoder().decode([PendingRevoke].self, from: $0) } ?? []
    }

    private static func queueRevoke(_ revoke: PendingRevoke, keyStore: AccountKeyStoring) {
        var list = pendingRevokes(keyStore: keyStore)
        guard !list.contains(revoke) else { return }
        list.append(revoke)
        if (try? JSONEncoder().encode(list)).map({ keyStore.setMasterKey($0, account: pendingRevokesID) }) != true {
            Log.w("AccountSession", "Couldn't queue a token revoke for the next launch")
        }
    }

    /// At launch: revokes tokens an offline sign-out left valid. A definite refusal (401, 404) means
    /// the token is gone already; anything else stays queued.
    static func retryPendingRevokes(keyStore: AccountKeyStoring = KeychainAccountKeyStore.shared,
                                    makeClient: (String, ServerCredential?) -> AccountClient = { AccountClient(baseURL: $0, credential: $1) }) async {
        var done: [PendingRevoke] = []
        for revoke in pendingRevokes(keyStore: keyStore) {
            do {
                try await makeClient(revoke.baseURL, .accessToken(revoke.token)).deleteToken()
                done.append(revoke)
            } catch where AccountError.isDefiniteRefusal(error) {
                done.append(revoke)
            } catch {}
        }
        guard !done.isEmpty else { return }
        let left = pendingRevokes(keyStore: keyStore).filter { !done.contains($0) }
        if left.isEmpty { keyStore.deleteMasterKey(account: pendingRevokesID) }
        else if let data = try? JSONEncoder().encode(left) { keyStore.setMasterKey(data, account: pendingRevokesID) }
    }

    /// App Review 5.1.1(v). The server checks the password, removes the account, its tokens and
    /// its reserved topics.
    func deleteAccount(password: String) async throws {
        guard let username else { throw AccountError.notSignedIn }
        let secret = try await serverPassword(password, username: username, capabilities: loadCapabilities())
        let privateRows = await privateSubscriptions()
        try await run { try await makeClient(token).deleteAccount(password: secret) }
        forgetLocally(removing: privateRows, everything: true)
    }

    /// This account's private topics on this device: the ones it made or got a key for, plus any the
    /// vault lists. Public topics are not included.
    private func privateSubscriptions() async -> [Subscription] {
        var urls = Set((records.record(baseURL: baseURL)?.privateTopics ?? []).map { topicUrl(baseUrl: baseURL, topic: $0) })
        if capabilities?.vault == true, let token, let masterKey,
           let contents = try? await vault(makeClient(token), masterKey).contents() {
            urls.formUnion(contents.topics.keys)
        }
        return localSubscriptions().filter { urls.contains(topicUrl(baseUrl: baseURL, topic: $0.key)) }.map(\.value)
    }

    private func notePrivateTopics(_ topics: [String]) {
        guard var record = records.record(baseURL: baseURL) else { return }
        let merged = Array(Set((record.privateTopics ?? []) + topics)).sorted()
        guard merged != record.privateTopics else { return }
        record.privateTopics = merged
        records.set(record, baseURL: baseURL)
    }

    /// Signing out on a shared device takes the account's private topics with it (their rows,
    /// notifications and topic passwords). Public topics stay. Signing in brings private topics back
    /// through sync and the vault; one whose key lived only on this device can't come back.
    ///
    /// What stays in the keychain after a sign-out, decided 2026-12-12: everything that opens the
    /// vault or resets the password goes (the master key, a new key mid re-key, any recovery code
    /// not yet registered or re-sent). The rotation markers stay (`recovery-keep`, `recovery-rotation`:
    /// wrap boxes, which open nothing without their code) and so does the vault counter, so the same
    /// account signing in here again still knows which recovery wraps the server may hold and still
    /// refuses an older vault. Deleting the account removes those too.
    private func forgetLocally(removing privateRows: [Subscription] = [], everything: Bool = false) {
        generation += 1
        privateRows.forEach(unsubscribeLocally)
        privateTopicRefusal = nil
        stopWatching()
        keyStore.deleteMasterKey(account: keyID)
        keyStore.deleteMasterKey(account: rekeyID)
        keyStore.deleteMasterKey(account: pendingRecoveryID)
        keyStore.deleteMasterKey(account: freshCodeID)
        if everything {
            keyStore.deleteMasterKey(account: recoveryKeepID)
            keyStore.deleteMasterKey(account: rotationInFlightID)
            keyStore.deleteMasterKey(account: floorID)
        }
        recoveryCodePending = false
        needsSignIn = false
        if let user = store.getUser(baseUrl: baseURL) { store.delete(user: user) }
        records.set(nil, baseURL: baseURL)
        username = nil
        vaultState = .unknown
        tokens = []
        tokensListed = false
        canReserveTopics = false
    }

    private func absorb(_ info: AccountInfo) {
        reservationCount = info.reservations?.count ?? 0
        if privateTopicRefusal == .limitReached, reservationCount < reservationsAtRefusal { privateTopicRefusal = nil }
        if privateTopicRefusal == .noReservations, info.tier != nil { privateTopicRefusal = nil }
        canReserveTopics = info.canReserveTopics
        tokens = info.tokens ?? []
        tokensListed = info.tokens != nil
    }

    // MARK: Access tokens

    /// A token for an agent, the CLI or Home Assistant. On notif servers these are the only way in
    /// for other ntfy clients, since the typed password never reaches the server.
    /// Whether keys made here are limited to messaging. False on stock servers, whose tokens can
    /// do everything the account can (the UI should say so).
    var agentKeysAreScoped: Bool { capabilities?.agentScope == true }

    /// A key for an agent, the CLI or Home Assistant. On a notif server it is always a messaging
    /// key (publish, subscribe, poll; nothing on the account), and a notif server that can't scope
    /// keys gets none. Stock servers only have full tokens.
    func createAgentKey(label: String, expires: Int64 = 0) async throws -> AccountInfo.Token {
        // Never guess: unknown capabilities on a notif server would mean a full token for an agent.
        let caps = try await loadCapabilities()
        let scope: AccountClient.TokenScope
        if caps.agentScope {
            scope = .messaging
        } else if caps.derivesAuthSecret {
            throw AccountError.notSupported
        } else {
            scope = .full
        }
        let created = try await run { try await makeClient(token).createAccessToken(label: label, expires: expires, scope: scope) }
        await sync()
        return created
    }

    func deleteAccessToken(_ value: String) async throws {
        try await run { try await makeClient(token).deleteToken(value) }
        tokens.removeAll { $0.token == value }
    }

    // MARK: Password

    /// Changes the server password and re-wraps the vault's master key, nothing else.
    ///
    /// The vault briefly holds wraps for both passwords, so a device signing in with either during
    /// the change still opens it: add the new wrap, change the password, then drop the old wrap
    /// (or drop the new one if the server refused).
    /// Returns a fresh recovery code to show once when an unresolved rotation was waiting for the password.
    @discardableResult
    func changePassword(current: String, new: String) async throws -> String? {
        guard let username else { throw AccountError.notSignedIn }
        let client = makeClient(token)
        let caps = try await loadCapabilities()
        let currentSecret = try await serverPassword(current, username: username, capabilities: caps)
        let newSecret = try await serverPassword(new, username: username, capabilities: caps)
        // The vault must move with the password, or every other device signing in with the new one
        // finds it locked. Without an open vault, go on only if the server says there is none.
        if caps.vault, masterKey == nil || vaultState != .ready {
            switch try await run({ try await VaultRemote(client: client).fetch() }) {
            case .unsupported, .empty:
                break
            case .blob(let data, _):
                let range = iterationRange
                guard let key = try? await CryptoWork.run({ try VaultCrypto.unwrap(data, password: current, iterationRange: range) }) else {
                    lastError = .vaultLocked
                    throw AccountError.vaultLocked
                }
                keep(key)
            }
        }
        guard let masterKey, vaultState == .ready else {
            try await sendPasswordChange(client, current: currentSecret, new: newSecret, wrap: nil)
            await registerPendingRecoverySecret(client: client, authSecret: newSecret)
            return nil
        }
        let accountVault = vault(client, masterKey)
        let iterations = iterations
        let wrap = try await CryptoWork.run { try VaultCrypto.passwordWrap(masterKey, password: new, iterations: iterations) }
        // The same new password again: its earlier wrap makes room for this one.
        let spare = unfinishedPasswordChange.flatMap { $0.secret == newSecret ? $0.wrap : nil }
        try await run { try await accountVault.updateBlob { try VaultCrypto.replacingPasswordWraps($0, with: [wrap] + VaultCrypto.passwordWraps($0).filter { $0 != spare }) } }
        do {
            try await sendPasswordChange(client, current: currentSecret, new: newSecret, wrap: wrap)
        } catch {
            // No answer: the server may have the new password, so the vault keeps opening with both.
            guard AccountError.isDefiniteRefusal(error) else { throw error }
            try? await accountVault.updateBlob { try VaultCrypto.replacingPasswordWraps($0, with: VaultCrypto.passwordWraps($0).filter { $0 != wrap }) }
            throw error
        }
        try? await accountVault.updateBlob { try VaultCrypto.replacingPasswordWraps($0, with: [wrap]) }
        await registerPendingRecoverySecret(client: client, authSecret: newSecret)
        guard recoveryCodeNeedsReset else { return nil }
        return await issueFreshRecoveryCode(client: client, authSecret: newSecret)
    }

    /// An answer can get lost after the server changed the password. The same change again then finds
    /// the old one wrong, so ask whether the new one already is the password.
    private func sendPasswordChange(_ client: AccountClient, current: String, new: String, wrap: VaultCrypto.PasswordWrap?) async throws {
        let repeated = unfinishedPasswordChange?.secret == new
        do {
            do {
                try await run { try await client.changePassword(current: current, new: new) }
            } catch AccountError.wrongPassword where repeated {
                try await run { try await client.changePassword(current: new, new: new) }
                lastError = nil
            }
            unfinishedPasswordChange = nil
        } catch {
            unfinishedPasswordChange = AccountError.isDefiniteRefusal(error) ? nil : (new, wrap)
            throw error
        }
    }

    // MARK: Vault

    /// Opens the vault with the account password, creating it (and the recovery code) when the
    /// server has none yet. Returns the recovery code when it made one. `recoveryCode` opens a vault
    /// whose password wrap no longer matches (after `recover`).
    private func openVault(password: String, recoveryCode: String?, authSecret: String) async -> String? {
        let caps = capabilities ?? .stock
        guard caps.vault else {
            vaultState = .unsupported
            return nil
        }
        let client = makeClient(token)
        let remote = VaultRemote(client: client)
        do {
            switch try await remote.fetch() {
            case .unsupported:
                vaultState = .unsupported
                return nil
            case .empty:
                if recoveryCode != nil {
                    vaultState = .needsRecoveryCode // The vault we meant to recover is gone.
                    return nil
                }
                let code = VaultCrypto.newRecoveryCode()
                let iterations = iterations
                let created = try await CryptoWork.run { try VaultCrypto.create(password: password, recoveryCode: code, iterations: iterations) }
                // On a server that resets passwords, a code goes to the UI only once the server
                // holds it. Until then it is an unresolved rotation: the vault's only recovery wrap
                // is for a code nobody has seen, and the finish path (issueFreshRecoveryCode) sends
                // this same code again and shows it when the server accepts it.
                if caps.recovery {
                    guard keyStore.setMasterKey(Data(code.utf8), account: freshCodeID),
                          writeRotationInFlight(keep: try VaultCrypto.recoveryWraps(created.blob).map(\.box)) else {
                        keyStore.deleteMasterKey(account: freshCodeID)
                        keyStore.deleteMasterKey(account: rotationInFlightID)
                        throw AccountError.keychainFailed
                    }
                }
                do {
                    try await remote.put(created.blob, ifMatch: nil)
                } catch {
                    if caps.recovery {
                        keyStore.deleteMasterKey(account: freshCodeID)
                        keyStore.deleteMasterKey(account: rotationInFlightID)
                    }
                    // Another device created the vault first and showed its own code; use that vault.
                    guard case AccountError.preconditionFailed = error else { throw error }
                    return await openVault(password: password, recoveryCode: nil, authSecret: authSecret)
                }
                if let seq = try? VaultCrypto.open(created.blob, masterKey: created.masterKey).seq {
                    vault(client, created.masterKey).floor?.raise(seq)
                }
                guard keep(created.masterKey) else { return caps.recovery ? nil : code }
                guard caps.recovery else { return code } // Opens the vault; this server resets nothing.
                return await issueFreshRecoveryCode(client: client, authSecret: authSecret)
            case .blob(let data, _):
                let range = iterationRange, iterations = iterations
                if let key = try? await CryptoWork.run({ try VaultCrypto.unwrap(data, password: password, iterationRange: range) }) {
                    keep(key)
                    return nil
                }
                let key: SymmetricKey?
                if let recoveryCode, let recovered = try? await CryptoWork.run({ try VaultCrypto.unwrap(data, recoveryCode: recoveryCode) }) {
                    key = recovered
                } else if let cached = masterKey, (try? VaultCrypto.open(data, masterKey: cached)) != nil {
                    key = cached // The password changed elsewhere; this device still holds the key.
                } else {
                    key = nil
                }
                guard let key else {
                    vaultState = .needsRecoveryCode
                    return nil
                }
                let wrap = try await CryptoWork.run { try VaultCrypto.passwordWrap(key, password: password, iterations: iterations) }
                try await vault(client, key).updateBlob { try VaultCrypto.replacingPasswordWraps($0, with: [wrap]) }
                keep(key)
                return nil
            }
        } catch let error as AccountError {
            vaultState = .failed(error)
        } catch {
            vaultState = .failed(.decodeFailed)
        }
        return nil
    }

    /// Opens a locked vault with the recovery code and wraps its key for the current password.
    func unlockVault(recoveryCode: String, password: String) async throws {
        guard VaultCrypto.validRecoveryCode(recoveryCode) != nil else { throw VaultError.wrongRecoveryCode }
        let client = makeClient(token)
        let remote = VaultRemote(client: client)
        guard case .blob(let data, _) = try await run({ try await remote.fetch() }) else { throw AccountError.notSupported }
        let iterations = iterations
        let key = try await CryptoWork.run { try VaultCrypto.unwrap(data, recoveryCode: recoveryCode) }
        let wrap = try await CryptoWork.run { try VaultCrypto.passwordWrap(key, password: password, iterations: iterations) }
        try await run { try await vault(client, key).updateBlob { try VaultCrypto.replacingPasswordWraps($0, with: [wrap]) } }
        keep(key)
        await sync()
    }

    private var pendingRecoveryID: String { "recovery-pending|" + keyID }

    /// Registers a recovery code that isn't on the server yet. The server wants the account's
    /// password with it, so this runs only while the user has just typed it (sign-up, sign-in,
    /// recovery, password change), never from a background sync.
    private func registerPendingRecoverySecret(client: AccountClient, authSecret: String) async {
        guard let data = keyStore.masterKey(account: pendingRecoveryID), let code = String(data: data, encoding: .utf8) else {
            recoveryCodePending = false
            return
        }
        var failure: Error?
        for _ in 0..<2 {
            do {
                try await client.setRecoverySecret(AccountCrypto.recoveryAuth(code: code), password: authSecret)
                keyStore.deleteMasterKey(account: pendingRecoveryID)
                recoveryCodePending = false
                return
            } catch {
                failure = error
            }
        }
        // The code is still shown (it also opens the vault), but the UI must say it can't reset
        // the password until this clears.
        recoveryCodePending = true
        lastError = failure as? AccountError
    }

    /// Stores the vault key. If the keychain refuses, the vault isn't ready here: nothing goes on as
    /// if it were (a private topic would quietly keep its key on this device only).
    @discardableResult
    private func keep(_ key: SymmetricKey) -> Bool {
        guard keyStore.setMasterKey(key.withUnsafeBytes { Data($0) }, account: keyID) else {
            vaultState = .failed(.keychainFailed)
            lastError = .keychainFailed
            return false
        }
        vaultState = .ready
        return true
    }

    // MARK: Private topics

    /// A topic only this account can use (reserved, everyone else denied), end-to-end encrypted with
    /// a random password, subscribed here and saved to the account list. On notif servers the server
    /// mints and reserves the name and the password goes into the vault. On stock servers with
    /// reservations the app picks a long random name and the password stays on this device.
    func createPrivateTopic(displayName: String?) async throws -> PrivateTopic {
        guard let token else { throw AccountError.notSignedIn }
        // A past refusal is advice for the UI, not a block: the limit may have freed up since.
        let refusal = privateTopicRefusal
        privateTopicRefusal = nil
        let availability = privateTopicAvailability
        privateTopicRefusal = refusal
        guard case .available(var storage) = availability else {
            if case .unavailable(.vaultLocked) = privateTopicAvailability { throw VaultError.wrongPassword }
            throw AccountError.reservationsNotAllowed
        }
        let client = makeClient(token)
        let topic: String
        do {
            if capabilities?.privateMint == true {
                topic = try await run { try await client.mintPrivateTopic() }
            } else {
                topic = Self.newPrivateTopicName()
                try await run { try await client.addReservation(topic: topic, everyone: "deny-all") }
            }
        } catch AccountError.reservationLimit {
            privateTopicRefusal = .limitReached
            reservationsAtRefusal = reservationCount
            throw AccountError.reservationLimit
        } catch AccountError.reservationsNotAllowed {
            privateTopicRefusal = .noReservations
            reservationsAtRefusal = reservationCount
            throw AccountError.reservationsNotAllowed
        }
        privateTopicRefusal = nil
        let password = TopicEncryption.generatePassword()
        let url = topicUrl(baseUrl: baseURL, topic: topic)
        if storage == .accountVault {
            if let masterKey {
                do {
                    try await vault(client, masterKey).update { $0.topics[url] = password }
                } catch AccountError.notSupported {
                    vaultState = .unsupported
                    storage = .thisDeviceOnly
                } catch {
                    try? await client.deleteReservation(topic: topic, deleteMessages: true)
                    lastError = error as? AccountError
                    throw error
                }
            } else if vaultState == .failed(.keychainFailed) {
                // The vault is there but this device couldn't keep its key: don't quietly make a
                // topic whose key never reaches the account.
                try? await client.deleteReservation(topic: topic, deleteMessages: true)
                throw AccountError.keychainFailed
            } else {
                storage = .thisDeviceOnly
            }
        }
        subscribeLocally(baseURL, topic)
        notePrivateTopics([topic])
        guard let subscription = store.getSubscription(baseUrl: baseURL, topic: topic),
              store.setEncryptionPassword(password, for: subscription) != nil else {
            throw AccountError.invalidRequest
        }
        store.updateSubscription(subscription: subscription, displayName: displayName)
        await sync()
        return PrivateTopic(baseURL: baseURL, topic: topic, keyStorage: storage)
    }

    /// 32 characters of lowercase base32: 160 random bits, within ntfy's 64-character topic limit.
    static func newPrivateTopicName() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
        return String(VaultCrypto.randomBytes(32).map { alphabet[Int($0) & 31] })
    }

    // MARK: Sync

    /// Fetches the account, reconciles its saved-topic list with this device and applies vault keys
    /// to private topics here. Concurrent calls coalesce into one more pass.
    func sync() async {
        guard let token, let record = records.record(baseURL: baseURL) else { return }
        guard !syncing else { resyncRequested = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            resyncRequested = false
            guard isSignedIn, let current = records.record(baseURL: baseURL) else { break }
            await syncOnce(client: makeClient(token), record: current)
        } while resyncRequested
    }

    /// Debounced sync for local changes, so a batch of edits makes one round trip.
    func scheduleSync() {
        guard isSignedIn else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            await self?.sync()
        }
    }

    private func syncOnce(client: AccountClient, record: AccountRecord) async {
        let started = generation
        /// Still the session this pass started in (no sign-out or other sign-in since).
        func current() -> Bool { generation == started && isSignedIn }
        let info: AccountInfo
        do {
            info = try await client.account()
        } catch {
            if current() {
                lastError = error as? AccountError
                noteAuthFailure(error)
            }
            return
        }
        guard current() else { return }
        lastError = nil
        needsSignIn = false
        absorb(info)
        // Topics this account reserved with everyone denied are its private topics, key or not, so
        // a sign-out without a connection still removes them.
        notePrivateTopics((info.reservations ?? []).filter { $0.everyone == "deny-all" && isValidTopicName($0.topic) }.map(\.topic))
        let listed = info.syncedTopics
        if listed.count <= Self.maxSyncedTopics {
            await applyList(listed, client: client, record: record, current: current)
        } else {
            lastError = .tooManyTopics
        }
        guard current(), var next = records.record(baseURL: baseURL) else { return }
        let topicChanged = next.syncTopic != info.syncTopic
        next.syncTopic = info.syncTopic
        records.set(next, baseURL: baseURL)
        if topicChanged, stream != nil { stopWatching(); startWatching() }
        await applyVaultKeys(client: client)
        guard current() else { return }
        if vaultState == .ready, !rotationInProgress { await pruneRecoveryWraps(client: client) }
    }

    /// Reconciles the account's list with this device, topics on every server. Local changes are
    /// applied first, with no suspension between reading the rows and writing them, and each only to
    /// a row that still reads as it did when the plan was made: an edit made meanwhile wins, and the
    /// next sync merges it.
    private func applyList(_ listed: [String: AccountSyncEntry], client: AccountClient, record: AccountRecord, current: () -> Bool) async {
        let remote = listed.mapValues { Self.displayName($0.displayName) }
        let localRows = syncedSubscriptions()
        let local = localRows.mapValues { Self.name($0.row.customDisplayName) }
        let previous = AccountSyncKey.migrate(record.snapshot, home: baseURL)
        let plan = AccountSyncPlan.make(remote: remote, local: local, snapshot: previous)
        var succeeded = Set<String>()
        func unchanged(_ key: String) -> Subscription? {
            guard let found = localRows[key], let row = store.getSubscription(baseUrl: found.storedServer, topic: found.topic),
                  Self.name(row.customDisplayName) == local[key] else { return nil }
            return row
        }
        for (key, action) in plan {
            switch action {
            case .keep:
                succeeded.insert(key)
            case .subscribeLocally(let name):
                guard let entry = listed[key], store.getSubscription(baseUrl: entry.server, topic: entry.topic) == nil else { continue }
                subscribeLocally(entry.server, entry.topic)
                if let subscription = store.getSubscription(baseUrl: entry.server, topic: entry.topic) {
                    store.updateSubscription(subscription: subscription, displayName: name.isEmpty ? nil : name)
                    succeeded.insert(key)
                }
            case .unsubscribeLocally:
                // Every row of the topic, not only the one that speaks for it: a leftover would look new at the next sync.
                if unchanged(key) != nil { syncedRows(under: key).forEach(unsubscribeLocally); succeeded.insert(key) }
            case .renameLocally(let name):
                if let subscription = unchanged(key) {
                    store.updateSubscription(subscription: subscription, displayName: name.isEmpty ? nil : name)
                    succeeded.insert(key)
                }
            case .addRemotely, .removeRemotely, .renameRemotely:
                continue
            }
        }
        for (key, action) in plan {
            guard current() else { return }
            // A change to an entry goes to every spelling of its server the account holds.
            let spellings = listed[key]?.spellings ?? []
            func all(_ step: (String) async throws -> Void) async -> Bool {
                for spelling in spellings { guard (try? await step(spelling)) != nil else { return false } }
                return true
            }
            switch action {
            case .addRemotely(let name):
                guard let found = localRows[key] else { continue }
                let server = found.server == baseURL ? nil : found.server
                if (try? await client.addSubscription(topic: found.topic, displayName: name.isEmpty ? nil : name, server: server)) != nil {
                    succeeded.insert(key)
                }
            case .removeRemotely:
                guard let entry = listed[key] else { continue }
                if await all({ try await client.deleteSubscription(topic: entry.topic, server: $0) }) { succeeded.insert(key) }
            case .renameRemotely(let name, _):
                guard let entry = listed[key] else { continue }
                if await all({ try await client.updateSubscription(topic: entry.topic, displayName: name.isEmpty ? nil : name, server: $0) }) {
                    succeeded.insert(key)
                }
            default:
                continue
            }
        }
        // Never fall back to the captured record: a nil one means signed out meanwhile.
        guard current(), var next = records.record(baseURL: baseURL) else { return }
        next.snapshot = AccountSyncPlan.snapshot(after: plan, succeeded: succeeded, previous: previous)
        records.set(next, baseURL: baseURL)
    }

    /// Gives every private topic subscribed here the password the vault holds for it.
    private func applyVaultKeys(client: AccountClient) async {
        guard capabilities?.vault == true, vaultState == .ready || vaultState == .unknown, let masterKey else { return }
        let started = generation
        let contents: VaultContents
        do {
            do {
                contents = try await vault(client, masterKey).contents()
            } catch VaultError.tampered {
                // A re-key whose `keep` never ran (the app stopped, or the keychain refused it).
                guard let next = keyStore.masterKey(account: rekeyID).map(SymmetricKey.init) else { throw VaultError.tampered }
                contents = try await vault(client, next).contents()
                guard generation == started, isSignedIn, keep(next) else { return }
                keyStore.deleteMasterKey(account: rekeyID)
            }
            guard generation == started, isSignedIn else { return }
            vaultState = .ready
        } catch AccountError.notSupported {
            if generation == started { vaultState = .unsupported }
            return
        } catch VaultError.rolledBack {
            if generation == started { vaultState = .failed(.vaultRolledBack) }
            return
        } catch {
            if generation == started { noteAuthFailure(error) }
            return
        }
        var keyed: [String] = []
        defer { notePrivateTopics(keyed) }
        for (topic, subscription) in localSubscriptions() {
            guard let password = contents.topics[topicUrl(baseUrl: baseURL, topic: topic)] else { continue }
            keyed.append(topic)
            if store.encryptionPasswordState(for: subscription) != .on(password) {
                store.setEncryptionPassword(password, for: subscription)
            }
        }
    }

    /// This device's topics on every server, keyed by `AccountSyncKey`. `storedServer` is the row's
    /// own spelling (an old `http://ntfy.sh` row keeps it), for looking the row up again.
    private func syncedSubscriptions() -> [String: (row: Subscription, server: String, storedServer: String, topic: String)] {
        var rows: [String: (row: Subscription, server: String, storedServer: String, topic: String)] = [:]
        for subscription in store.getSubscriptions() ?? [] {
            guard let stored = subscription.baseUrl, let topic = subscription.topic, isValidTopicName(topic),
                  let server = AccountSyncKey.server(stored) else { continue }
            guard !StatusTestTopics.shared.topics.contains(FirstRunTopic(baseUrl: server, topic: topic)) else { continue }
            let key = AccountSyncKey.make(server: server, topic: topic)
            // Two rows for one topic (http://ntfy.sh and https://ntfy.sh): the canonical one speaks for both.
            if rows[key] != nil, normalizeBaseUrl(stored) != server { continue }
            rows[key] = (subscription, server, stored, topic)
        }
        return rows
    }

    /// Every row here for one topic, whatever spelling of its server each was saved under.
    private func syncedRows(under key: String) -> [Subscription] {
        (store.getSubscriptions() ?? []).filter { row in
            guard let topic = row.topic, let server = row.baseUrl.flatMap(AccountSyncKey.server) else { return false }
            return AccountSyncKey.make(server: server, topic: topic) == key
        }
    }

    private func localSubscriptions() -> [String: Subscription] {
        var rows: [String: Subscription] = [:]
        for subscription in store.getSubscriptions() ?? [] {
            guard let base = subscription.baseUrl, let topic = subscription.topic,
                  normalizeBaseUrl(base) == baseURL, isValidTopicName(topic) else { continue }
            guard !StatusTestTopics.shared.topics.contains(FirstRunTopic(baseUrl: baseURL, topic: topic)) else { continue }
            rows[topic] = subscription
        }
        return rows
    }

    private static func name(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// A display name from the server, without control, format (bidi overrides, zero-width) or
    /// line-separator characters, which could disguise one topic as another.
    static func displayName(_ value: String?) -> String {
        let scalars = (value ?? "").unicodeScalars.filter {
            switch $0.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned: return false
            default: return true
            }
        }
        return name(String(String.UnicodeScalarView(scalars)))
    }

    // MARK: Sync topic

    func startWatching() {
        guard watchSyncTopic, stream == nil, !needsSignIn, let token, let syncTopic = records.record(baseURL: baseURL)?.syncTopic,
              isValidTopicName(syncTopic) else { return }
        let stream = AccountSyncStream(baseURL: baseURL, topic: syncTopic, credential: token) { [weak self] in
            Task { @MainActor in self?.scheduleSync() }
        }
        self.stream = stream
        stream.start()
    }

    func stopWatching() {
        stream?.stop()
        stream = nil
    }

    // MARK: Helpers

    private func run<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as AccountError {
            lastError = error
            noteAuthFailure(error)
            throw error
        }
    }
}

/// The app's accounts, one session per server that has one. Syncs on launch and on becoming
/// active, watches sync topics while active, and pushes local topic changes to the account.
@MainActor
final class AccountCenter: ObservableObject {
    static let shared = AccountCenter()
    @Published private(set) var sessions: [String: AccountSession] = [:]
    private var observers: [NSObjectProtocol] = []

    func session(for baseURL: String) -> AccountSession {
        let key = normalizeBaseUrl(baseURL)
        if let session = sessions[key] { return session }
        let session = AccountSession(baseURL: key)
        sessions[key] = session
        return session
    }

    func start() {
        guard observers.isEmpty else { return }
        for baseURL in AccountRecords.shared.all().keys { _ = session(for: baseURL) }
        Task { await AccountSession.retryPendingRevokes() }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AccountCenter.shared.becameActive() }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in AccountCenter.shared.sessions.values.forEach { $0.stopWatching() } }
        })
        // Accounts carry topics on every server (#195): any topic change is every account's change.
        observers.append(center.addObserver(forName: .accountTopicsChangedLocally, object: nil, queue: .main) { _ in
            Task { @MainActor in AccountCenter.shared.sessions.values.forEach { $0.scheduleSync() } }
        })
    }

    private func becameActive() {
        for session in sessions.values where session.isSignedIn {
            session.startWatching()
            Task { await session.sync() }
        }
    }
}
