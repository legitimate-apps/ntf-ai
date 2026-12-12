// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CryptoKit
import CommonCrypto
import Security

/// What an account vault holds once opened: private topic URL -> that topic's random password.
/// The password feeds the existing topic encryption (`TopicEncryption.deriveKey`), so a private
/// topic is an ordinary encrypted topic whose password every signed-in device can fetch.
struct VaultContents: Codable, Equatable {
    var v = 1
    var topics: [String: String] = [:]
    /// Goes up with every write, inside the ciphertext, so a server can't hand a device an older
    /// vault than one it has seen (`AccountVault.floor`). A new vault starts at the time in
    /// milliseconds, so one made again after a deletion starts above the old one's count.
    var seq = 0

    init(v: Int = 1, topics: [String: String] = [:], seq: Int = 0) {
        self.v = v; self.topics = topics; self.seq = seq
    }

    enum CodingKeys: String, CodingKey { case v, topics, seq }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        topics = try c.decodeIfPresent([String: String].self, forKey: .topics) ?? [:]
        seq = try c.decodeIfPresent(Int.self, forKey: .seq) ?? 0 // Vaults from before the counter.
    }

    static func firstSeq(after floor: Int = 0) -> Int {
        max(Int(Date().timeIntervalSince1970 * 1000), floor + 1)
    }
}

enum VaultError: Error, Equatable {
    case malformed
    case unsupportedVersion(Int)
    case wrongPassword
    case wrongRecoveryCode
    /// The sealed contents failed authentication: the blob was changed by someone without the key.
    case tampered
    case cryptoFailed
    /// A write would leave more than `VaultCrypto.maxWraps` wraps of one kind, which every device
    /// refuses to read. Thrown before anything is written.
    case tooManyWraps
    /// The server sent an older vault than this device has already seen (its counter went down).
    case rolledBack
}

/// The vault's crypto, client side only; the server keeps the blob as opaque bytes.
///
/// - A random 256-bit master key seals the contents with AES-GCM.
/// - The master key is wrapped (AES-GCM) by a key from PBKDF2-HMAC-SHA256(account password,
///   "notif-vault-v1\0" + 16 random bytes per wrap, `defaultIterations`), and separately by
///   `AccountCrypto.recoveryWrapKey` over the recovery code (128 random bits, shown once).
/// - Changing the password re-wraps only the master key. The contents and the recovery wrap stay.
/// - Each box binds its role in the AES-GCM associated data, so a password box can't be passed off
///   as the recovery box or the contents.
///
/// Wire format (JSON, base64 fields): `{"v":1,"pw":[{"salt","iter","box"}],"rc":{"box"},"data"}`.
/// `pw` normally has one entry; it has two only while a password change is in flight, so a device
/// signing in with either password during that window still opens the vault.
enum VaultCrypto {
    static let version = 1
    /// OWASP's 2023 figure for PBKDF2-HMAC-SHA256. Runs once per sign-in or password change.
    static let defaultIterations: UInt32 = 600_000
    static let saltLength = 16

    struct PasswordWrap: Codable, Equatable {
        let salt: Data
        let iter: UInt32
        let box: Data
    }
    struct RecoveryWrap: Codable, Equatable {
        let box: Data
    }
    struct Blob: Codable, Equatable {
        var v: Int
        var pw: [PasswordWrap]
        /// Usually one wrap; two only while a code is being rotated. Blobs written with a single
        /// `rc` object still decode.
        var rc: [RecoveryWrap]
        var data: Data

        init(v: Int, pw: [PasswordWrap], rc: [RecoveryWrap], data: Data) {
            self.v = v; self.pw = pw; self.rc = rc; self.data = data
        }

        enum CodingKeys: String, CodingKey { case v, pw, rc, data }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            v = try c.decode(Int.self, forKey: .v)
            pw = try c.decode([PasswordWrap].self, forKey: .pw)
            if let many = try? c.decode([RecoveryWrap].self, forKey: .rc) {
                rc = many
            } else {
                rc = [try c.decode(RecoveryWrap.self, forKey: .rc)]
            }
            data = try c.decode(Data.self, forKey: .data)
        }
    }

    private static let passwordAAD = Data("notif-vault-v1/password".utf8)
    private static let recoveryAAD = Data("notif-vault-v1/recovery".utf8)
    private static let dataAAD = Data("notif-vault-v1/data".utf8)
    /// The PBKDF2 salt for a password wrap is this label followed by 16 random bytes, so the vault
    /// key can never equal the auth secret (`AccountCrypto.authSecret`), whose salt has another label.
    private static let passwordSaltLabel = Data("notif-vault-v1\0".utf8)

    // MARK: Create and open

    static func create(password: String, recoveryCode: String = newRecoveryCode(), contents: VaultContents = VaultContents(),
                       iterations: UInt32 = defaultIterations) throws -> (blob: Data, masterKey: SymmetricKey, recoveryCode: String) {
        let masterKey = SymmetricKey(size: .bits256)
        var contents = contents
        if contents.seq == 0 { contents.seq = VaultContents.firstSeq() }
        let blob = Blob(v: version,
                        pw: [try passwordWrap(masterKey, password: password, iterations: iterations)],
                        rc: [try recoveryWrap(masterKey, code: recoveryCode)],
                        data: try sealBox(JSONEncoder().encode(contents), key: masterKey, aad: dataAAD))
        return (try encode(blob), masterKey, recoveryCode)
    }

    /// Iteration counts a vault may ask for. Outside this a blob is malformed: too few would be a
    /// weak derivation a tampered blob could ask for, too many would hang the app.
    static let allowedIterations: ClosedRange<UInt32> = 100_000...10_000_000
    /// At most this many password wraps and this many recovery wraps (normally one, two mid-change).
    static let maxWraps = 4

    static func unwrap(_ data: Data, password: String, iterationRange: ClosedRange<UInt32> = allowedIterations) throws -> SymmetricKey {
        let blob = try decode(data)
        guard blob.pw.allSatisfy({ iterationRange.contains($0.iter) }) else { throw VaultError.malformed }
        for wrap in blob.pw {
            guard let key = pbkdf2(password: password, salt: passwordSaltLabel + wrap.salt, iterations: wrap.iter) else { throw VaultError.cryptoFailed }
            if let raw = try? openBox(wrap.box, key: key, aad: passwordAAD), raw.count == 32 {
                return SymmetricKey(data: raw)
            }
        }
        throw VaultError.wrongPassword
    }

    static func unwrap(_ data: Data, recoveryCode: String) throws -> SymmetricKey {
        let blob = try decode(data)
        let key = AccountCrypto.recoveryWrapKey(code: recoveryCode)
        for wrap in blob.rc {
            if let raw = try? openBox(wrap.box, key: key, aad: recoveryAAD), raw.count == 32 { return SymmetricKey(data: raw) }
        }
        throw VaultError.wrongRecoveryCode
    }

    static func open(_ data: Data, masterKey: SymmetricKey) throws -> VaultContents {
        let blob = try decode(data)
        guard let plain = try? openBox(blob.data, key: masterKey, aad: dataAAD) else { throw VaultError.tampered }
        guard let contents = try? JSONDecoder().decode(VaultContents.self, from: plain) else { throw VaultError.malformed }
        return contents
    }

    /// The same contents and wraps under a new master key: the recovery after a forgotten password
    /// leaves nothing an old password, code or cached key still opens. The counter goes up.
    static func rekeyed(_ data: Data, from oldKey: SymmetricKey, to newKey: SymmetricKey,
                        passwordWraps: [PasswordWrap], recoveryWraps: [RecoveryWrap]) throws -> Data {
        var contents = try open(data, masterKey: oldKey)
        contents.seq += 1
        guard !passwordWraps.isEmpty, !recoveryWraps.isEmpty else { throw VaultError.malformed }
        var blob = try decode(data)
        blob.pw = passwordWraps
        blob.rc = recoveryWraps
        blob.data = try sealBox(JSONEncoder().encode(contents), key: newKey, aad: dataAAD)
        return try encode(blob)
    }

    /// New contents, same wraps.
    static func seal(_ contents: VaultContents, into data: Data, masterKey: SymmetricKey) throws -> Data {
        var blob = try decode(data)
        // Refuse to seal under a key that doesn't open the current contents: that would make the
        // vault unreadable by every other device.
        _ = try open(data, masterKey: masterKey)
        blob.data = try sealBox(JSONEncoder().encode(contents), key: masterKey, aad: dataAAD)
        return try encode(blob)
    }

    // MARK: Password wraps

    static func passwordWraps(_ data: Data) throws -> [PasswordWrap] { try decode(data).pw }

    static func passwordWrap(_ masterKey: SymmetricKey, password: String, iterations: UInt32 = defaultIterations) throws -> PasswordWrap {
        let salt = randomBytes(saltLength)
        guard let key = pbkdf2(password: password, salt: passwordSaltLabel + salt, iterations: iterations) else { throw VaultError.cryptoFailed }
        let raw = masterKey.withUnsafeBytes { Data($0) }
        return PasswordWrap(salt: salt, iter: iterations, box: try sealBox(raw, key: key, aad: passwordAAD))
    }

    /// Replaces the password wraps, leaving contents and recovery wrap untouched.
    static func replacingPasswordWraps(_ data: Data, with wraps: [PasswordWrap]) throws -> Data {
        guard !wraps.isEmpty else { throw VaultError.malformed }
        guard wraps.count <= maxWraps else { throw VaultError.tooManyWraps }
        var blob = try decode(data)
        blob.pw = wraps
        return try encode(blob)
    }

    /// The recovery wraps, for a rotation to add one and later keep or drop it.
    static func recoveryWraps(_ data: Data) throws -> [RecoveryWrap] { try decode(data).rc }

    /// A recovery box for `code`, after checking `masterKey` is this vault's key.
    static func recoveryWrap(for code: String, in data: Data, masterKey: SymmetricKey) throws -> RecoveryWrap {
        _ = try open(data, masterKey: masterKey)
        return try recoveryWrap(masterKey, code: code)
    }

    /// The wrap `code` opens, if any.
    static func recoveryWrap(matching code: String, in data: Data) throws -> RecoveryWrap? {
        let key = AccountCrypto.recoveryWrapKey(code: code)
        return try decode(data).rc.first { (try? openBox($0.box, key: key, aad: recoveryAAD))?.count == 32 }
    }

    static func replacingRecoveryWraps(_ data: Data, with wraps: [RecoveryWrap]) throws -> Data {
        guard !wraps.isEmpty else { throw VaultError.malformed }
        guard wraps.count <= maxWraps else { throw VaultError.tooManyWraps }
        var blob = try decode(data)
        blob.rc = wraps
        return try encode(blob)
    }

    // MARK: Recovery code

    static let recoveryCodeLength = 25
    static let recoveryCodeAlphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")

    /// 125 random bits as 25 Crockford base32 characters in five groups of five: `7K2MQ-...-X4P0Z`.
    /// Each character is one uniformly random 5-bit value (the low 5 bits of a random byte).
    static func newRecoveryCode() -> String {
        let out = randomBytes(recoveryCodeLength).map { recoveryCodeAlphabet[Int($0 & 31)] }
        return stride(from: 0, to: out.count, by: 5).map { String(out[$0..<$0 + 5]) }.joined(separator: "-")
    }

    /// The normalized code when it is exactly 25 Crockford characters after normalizing, else nil.
    static func validRecoveryCode(_ code: String) -> String? {
        let normalized = normalizeRecoveryCode(code)
        guard normalized.count == recoveryCodeLength, normalized.allSatisfy({ recoveryCodeAlphabet.contains($0) }) else { return nil }
        return normalized
    }

    /// Case, dashes and spaces don't matter; O reads as 0 and I/L as 1, as Crockford intends.
    static func normalizeRecoveryCode(_ code: String) -> String {
        String(code.uppercased().compactMap { character -> Character? in
            switch character {
            case "O": return "0"
            case "I", "L": return "1"
            case _ where character.isASCII && (character.isLetter || character.isNumber): return character
            default: return nil
            }
        })
    }

    // MARK: Primitives

    static func pbkdf2(password: String, salt: Data, iterations: UInt32) -> SymmetricKey? {
        guard iterations > 0 else { return nil }
        let passwordBytes = Array(password.utf8).map { CChar(bitPattern: $0) }
        var key = Data(count: 32)
        let status = key.withUnsafeMutableBytes { keyBuffer -> Int32 in
            salt.withUnsafeBytes { saltBuffer -> Int32 in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, passwordBytes.count,
                                     saltBuffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                                     keyBuffer.bindMemory(to: UInt8.self).baseAddress, 32)
            }
        }
        return status == kCCSuccess ? SymmetricKey(data: key) : nil
    }

    static func recoveryWrap(_ masterKey: SymmetricKey, code: String) throws -> RecoveryWrap {
        let raw = masterKey.withUnsafeBytes { Data($0) }
        return RecoveryWrap(box: try sealBox(raw, key: AccountCrypto.recoveryWrapKey(code: code), aad: recoveryAAD))
    }

    private static func sealBox(_ plain: Data, key: SymmetricKey, aad: Data) throws -> Data {
        guard let combined = try AES.GCM.seal(plain, using: key, authenticating: aad).combined else { throw VaultError.cryptoFailed }
        return combined
    }

    private static func openBox(_ combined: Data, key: SymmetricKey, aad: Data) throws -> Data {
        try AES.GCM.open(AES.GCM.SealedBox(combined: combined), using: key, authenticating: aad)
    }

    private static func decode(_ data: Data) throws -> Blob {
        struct Version: Decodable { let v: Int }
        guard let version = try? JSONDecoder().decode(Version.self, from: data) else { throw VaultError.malformed }
        guard version.v == Self.version else { throw VaultError.unsupportedVersion(version.v) }
        guard let blob = try? JSONDecoder().decode(Blob.self, from: data), !blob.pw.isEmpty else { throw VaultError.malformed }
        // Each wrap costs a key derivation to try; more than a handful is a hostile or broken blob.
        guard blob.pw.count <= maxWraps, blob.rc.count <= maxWraps else { throw VaultError.malformed }
        return blob
    }

    private static func encode(_ blob: Blob) throws -> Data {
        guard blob.pw.count <= maxWraps, blob.rc.count <= maxWraps else { throw VaultError.tooManyWraps }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(blob)
    }

    static func randomBytes(_ count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(bytes)
    }
}

/// Account secrets that are not the vault: what the server sees instead of the typed password, and
/// what the recovery code becomes. Contract agreed with the server leg on 2026-12-11.
enum AccountCrypto {
    static let authIterations: UInt32 = 600_000

    /// On a server advertising `auth_kdf: notif-auth-v1`, the ntfy password is this, never the typed
    /// password: PBKDF2-HMAC-SHA256(password, SHA256("notif-auth-v1\0" + base URL + "\0" + lowercased
    /// username), 600 000, 32 bytes), base64url without padding. Deterministic, so any device can log
    /// in without a round trip; the server can't turn it back into the password the vault key needs.
    static func authSecret(password: String, baseURL: String, username: String, iterations: UInt32 = authIterations) -> String? {
        let saltInput = "notif-auth-v1\0" + AccountServerID.canonical(baseURL) + "\0" + username.lowercased()
        let salt = Data(SHA256.hash(data: Data(saltInput.utf8)))
        guard let key = VaultCrypto.pbkdf2(password: password, salt: salt, iterations: iterations) else { return nil }
        return TopicEncryption.base64urlEncode(key.withUnsafeBytes { Data($0) })
    }

    /// Sent to PUT /v1/account/recovery and POST /v1/account/recover (the server keeps a bcrypt).
    static func recoveryAuth(code: String) -> String {
        TopicEncryption.base64urlEncode(hkdf(code: code, info: "notif-recovery-auth-v1").withUnsafeBytes { Data($0) })
    }

    /// Wraps the vault's master key. Never leaves the device.
    static func recoveryWrapKey(code: String) -> SymmetricKey {
        hkdf(code: code, info: "notif-recovery-vault-v1")
    }

    private static func hkdf(code: String, info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(VaultCrypto.normalizeRecoveryCode(code).utf8)),
                               info: Data(info.utf8), outputByteCount: 32)
    }
}

/// GET/PUT {base}/v1/account/vault: one opaque blob per account.
///
/// Contract (the server leg implements it on our fork; stock ntfy servers answer 404):
/// GET -> 200 + ETag + blob, 204 when the account has no vault yet, 404 when unsupported.
/// PUT -> `If-None-Match: *` creates, `If-Match: <etag>` replaces; 412 when the precondition fails.
struct VaultRemote {
    enum Fetched: Equatable {
        case unsupported
        case empty
        case blob(Data, etag: String)
    }

    let client: AccountClient

    func fetch() async throws -> Fetched {
        let response = try await client.send("GET", "/v1/account/vault")
        switch response.status {
        case 404: return .unsupported
        case 401: throw AccountError.ownTokenRefused(body: response.data)
        case 204: return .empty
        case 200 where response.data.isEmpty: return .empty
        case 200:
            // Without an ETag every write would be unconditional and could drop another device's change.
            guard let etag = response.header("ETag"), !etag.isEmpty else { throw AccountError.missingETag }
            return .blob(response.data, etag: etag)
        default: throw AccountError.from(status: response.status, body: response.data)
        }
    }

    /// Returns the new ETag when the server sends one. `etag == nil` means create.
    @discardableResult
    func put(_ data: Data, ifMatch etag: String?) async throws -> String? {
        var headers = ["Content-Type": "application/octet-stream"]
        if let etag { headers["If-Match"] = etag } else { headers["If-None-Match"] = "*" }
        let response = try await client.send("PUT", "/v1/account/vault", body: data, headers: headers)
        if response.status == 404 { throw AccountError.notSupported }
        try client.expectOK(response)
        return response.header("ETag")
    }
}

/// Where the vault's master key lives on this device once unlocked, so the password is needed only
/// at sign-in. Keychain, this device only, after first unlock.
protocol AccountKeyStoring: AnyObject {
    func masterKey(account: String) -> Data?
    @discardableResult func setMasterKey(_ key: Data, account: String) -> Bool
    @discardableResult func deleteMasterKey(account: String) -> Bool
}

final class KeychainAccountKeyStore: AccountKeyStoring {
    static let shared = KeychainAccountKeyStore()
    private static let service = Config.bundleIdBase + ".accountVaultKey"
    private static let tag = "AccountKeys"

    /// The app's own access group (its application identifier), which the notification and share
    /// extensions don't have: they never need the vault key, the recovery code or the markers.
    /// Needs no entitlement. Nil only in a build without one (the unsigned test host), which then
    /// uses the default group as before and logs it.
    private static let appOnlyGroup: String? = {
        guard let team = teamPrefix() else {
            Log.w(tag, "Account keys: no team prefix, using the default keychain group")
            return nil
        }
        let group = team + Config.bundleIdBase
        var probe: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "__group_probe__", kSecAttrAccessGroup as String: group,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data("probe".utf8),
        ]
        let status = SecItemAdd(probe as CFDictionary, nil)
        probe.removeValue(forKey: kSecValueData as String)
        probe.removeValue(forKey: kSecAttrAccessible as String)
        SecItemDelete(probe as CFDictionary)
        guard status == errSecSuccess || status == errSecDuplicateItem || status == errSecInteractionNotAllowed else {
            Log.w(tag, "Account keys: app-only keychain group unavailable (OSStatus \(status))")
            return nil
        }
        migrate(into: group, sharedGroup: team + Config.keychainGroup)
        return group
    }()

    /// "TEAMID." read off an item written to the default group, which is the shared group.
    private static func teamPrefix() -> String? {
        let attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "__team_probe__",
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: Data("probe".utf8), kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        var status = SecItemAdd(attributes as CFDictionary, &result)
        if status == errSecDuplicateItem {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: "__team_probe__", kSecReturnAttributes as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            status = SecItemCopyMatching(query as CFDictionary, &result)
        }
        SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                       kSecAttrAccount as String: "__team_probe__"] as CFDictionary)
        guard status == errSecSuccess, let group = (result as? [String: Any])?[kSecAttrAccessGroup as String] as? String,
              group.hasSuffix("." + Config.keychainGroup) else { return nil }
        return String(group.dropLast(Config.keychainGroup.count))
    }

    /// Items written before 1.40 went to the shared group. Each is copied to the app-only group,
    /// read back, and only then deleted from the shared one.
    private static func migrate(into group: String, sharedGroup: String) {
        let list: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccessGroup as String: sharedGroup, kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(list as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String else { continue }
            let legacy: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                kSecAttrAccount as String: account, kSecAttrAccessGroup as String: sharedGroup,
            ]
            guard let data = read(legacy) else { continue }
            let target = query(account, group: group)
            if write(data, query: target), read(target) == data {
                SecItemDelete(legacy as CFDictionary)
            } else {
                Log.w(tag, "Account keys: couldn't move an item to the app-only group; it stays where it was")
            }
        }
    }

    private static func query(_ account: String, group: String?) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let group { q[kSecAttrAccessGroup as String] = group }
        return q
    }

    private static func read(_ query: [String: Any]) -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess else { return nil }
        return item as? Data
    }

    /// Update in place, add when missing. Never delete-then-add: a failed add would lose the item.
    private static func write(_ data: Data, query: [String: Any]) -> Bool {
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query
            attributes.merge(update) { $1 }
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        if status != errSecSuccess { Log.w(tag, "Account keys: keychain write failed (OSStatus \(status))") }
        return status == errSecSuccess
    }

    func masterKey(account: String) -> Data? {
        Self.read(Self.query(account, group: Self.appOnlyGroup))
    }

    func setMasterKey(_ key: Data, account: String) -> Bool {
        Self.write(key, query: Self.query(account, group: Self.appOnlyGroup))
    }

    func deleteMasterKey(account: String) -> Bool {
        let status = SecItemDelete(Self.query(account, group: Self.appOnlyGroup) as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

/// Read-modify-write over `VaultRemote` with optimistic concurrency: on 412 it refetches, re-applies
/// the change to what is there now, and tries again.
///
/// Every write raises the counter inside the sealed contents. With a `floor`, a vault whose counter
/// is below the highest this device has seen is refused (`VaultError.rolledBack`).
struct AccountVault {
    static let maxAttempts = 3
    let remote: VaultRemote
    let masterKey: SymmetricKey
    var floor: VaultFloor?

    init(remote: VaultRemote, masterKey: SymmetricKey, floor: VaultFloor? = nil) {
        self.remote = remote; self.masterKey = masterKey; self.floor = floor
    }

    /// Opens the contents and checks the counter against what this device has seen.
    func checked(_ data: Data, key: SymmetricKey? = nil) throws -> VaultContents {
        let contents = try VaultCrypto.open(data, masterKey: key ?? masterKey)
        if let floor {
            guard contents.seq >= floor.get() else { throw VaultError.rolledBack }
            floor.raise(contents.seq)
        }
        return contents
    }

    func contents() async throws -> VaultContents {
        switch try await remote.fetch() {
        case .unsupported: throw AccountError.notSupported
        case .empty: return VaultContents()
        case .blob(let data, _): return try checked(data)
        }
    }

    @discardableResult
    func update(_ change: (inout VaultContents) -> Void) async throws -> VaultContents {
        for _ in 0..<Self.maxAttempts {
            guard case .blob(let data, let etag) = try await remote.fetch() else {
                throw AccountError.notSupported // No vault to change; creation goes through `create`.
            }
            var contents = try checked(data)
            let seq = contents.seq + 1
            change(&contents)
            contents.seq = seq
            let sealed = try VaultCrypto.seal(contents, into: data, masterKey: masterKey)
            do {
                try await remote.put(sealed, ifMatch: etag)
                floor?.raise(seq)
                return contents
            } catch AccountError.preconditionFailed {
                continue
            }
        }
        throw AccountError.preconditionFailed
    }

    /// Same loop for changes to the wraps (password change). `change` gets the current blob; the
    /// contents are sealed again with the counter raised. A `change` that returns the blob as it
    /// was writes nothing. With `newKey`, `change` re-keys the blob
    /// itself (`VaultCrypto.rekeyed`), and the result must open with `newKey` at a higher counter.
    func updateBlob(rekeyingTo newKey: SymmetricKey? = nil, _ change: (Data) throws -> Data) async throws {
        for _ in 0..<Self.maxAttempts {
            guard case .blob(let data, let etag) = try await remote.fetch() else { throw AccountError.notSupported }
            let current = try checked(data)
            var next = try change(data)
            if newKey == nil, next == data { return } // Nothing to change.
            let seq: Int
            if let newKey {
                seq = try VaultCrypto.open(next, masterKey: newKey).seq
                guard seq > current.seq else { throw VaultError.malformed }
            } else {
                var contents = try VaultCrypto.open(next, masterKey: masterKey)
                seq = current.seq + 1
                contents.seq = seq
                next = try VaultCrypto.seal(contents, into: next, masterKey: masterKey)
            }
            do {
                try await remote.put(next, ifMatch: etag)
                floor?.raise(seq)
                return
            } catch AccountError.preconditionFailed {
                continue
            }
        }
        throw AccountError.preconditionFailed
    }
}

/// The highest vault counter this device has seen for one account, kept in the keychain.
struct VaultFloor {
    let get: () -> Int
    let set: (Int) -> Void

    func raise(_ seq: Int) {
        if seq > get() { set(seq) }
    }
}

/// Key derivation (PBKDF2, HKDF) off the main thread, so a sign-in or a hostile blob can't freeze the UI.
enum CryptoWork {
    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await Task.detached(priority: .userInitiated, operation: body).value
    }
}

/// One spelling per server wherever an account identifies it: auth pins, cached capabilities, the
/// credential gate and the auth-secret salt. Lowercase scheme and host, no trailing dot, no default
/// port; the path stays (minus trailing slashes), since two servers can share a host. Only the app's
/// own origin exactly (https, default port, no path, no userinfo) is the built-in identity.
enum AccountServerID {
    /// nil for anything that can't be an account server: no host, userinfo, a query or a fragment.
    static func validated(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let parts = URLComponents(string: withScheme), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), var host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        var path = parts.percentEncodedPath
        while path.hasSuffix("/") { path.removeLast() }
        let port = parts.port == (scheme == "https" ? 443 : 80) ? nil : parts.port
        if isOwnOrigin(scheme: scheme, host: host, port: port, path: path) { return HostedServer.canonicalBaseURL }
        var out = URLComponents()
        out.scheme = scheme
        out.host = host
        out.port = port
        out.percentEncodedPath = path
        return out.string
    }

    /// The canonical id, or the input as stored if it isn't a valid account server (callers that
    /// send a password check `validated` first).
    static func canonical(_ value: String) -> String { validated(value) ?? normalizeBaseUrl(value) }

    /// The app's own server: https on the default port, no path, under either name or its www form.
    static func isOwnOrigin(_ value: String) -> Bool { validated(value) == HostedServer.canonicalBaseURL }

    /// Scheme, host and port, read leniently (userinfo, query, fragment and path ignored): what a pin
    /// covers. nil when there is no host at all.
    static func origin(_ value: String) -> (scheme: String, host: String, port: Int?)? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let parts = URLComponents(string: withScheme), let scheme = parts.scheme?.lowercased(),
              var host = parts.host?.lowercased() else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return nil }
        let port = parts.port == (scheme == "https" ? 443 : scheme == "http" ? 80 : nil) ? nil : parts.port
        return (scheme, host, port)
    }

    static func isOwnHost(_ value: String) -> Bool {
        guard let host = origin(value)?.host else { return false }
        return HostedServer.isOwnHost("https://" + host)
    }

    private static func isOwnOrigin(scheme: String, host: String, port: Int?, path: String) -> Bool {
        let bare = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        return scheme == "https" && port == nil && path.isEmpty && HostedServer.hosts.contains(bare)
    }
}
