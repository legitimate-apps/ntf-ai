// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// The account screens' routing and words: the intro's buttons reach the right screen, the avatar follows the
/// engine, the unfinished-recovery prompt opens only when it should, and errors read as the person's problem.
@MainActor
final class AccountFlowTests: XCTestCase {
    private var intro: AccountIntro!
    private var wasAvailable = false

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "AccountFlowTests-\(UUID().uuidString)")!
        intro = AccountIntro(defaults: defaults, topicCount: { 0 }, notificationCount: { 0 })
        wasAvailable = AccountIntro.isAvailable
        AccountIntro.isAvailable = true
    }

    override func tearDown() async throws {
        AccountIntro.isAvailable = wasAvailable
        AccountIntro.createAccount = {}
        AccountIntro.signIn = {}
        AccountIntro.openAccountPage = {}
    }

    private func flow(_ fixture: FixtureAccountEngine.Fixture) -> (AccountFlow, FixtureAccountEngine) {
        let engine = FixtureAccountEngine(fixture)
        engine.delay = 0
        let flow = AccountFlow(engine: engine, intro: intro)
        flow.scene = nil
        return (flow, engine)
    }

    func testIntroButtonsOpenTheirScreens() {
        let (flow, _) = flow(.signedOut)
        flow.install()
        AccountIntro.createAccount()
        XCTAssertEqual(flow.route, .signUp)
        AccountIntro.signIn()
        XCTAssertEqual(flow.route, .signIn)
        AccountIntro.openAccountPage()
        XCTAssertEqual(flow.route, .page)
    }

    func testAvatarFollowsSignInAndOut() async throws {
        let (flow, engine) = flow(.signedOut)
        XCTAssertEqual(intro.badge, .signedOut)
        _ = try await engine.signUp(username: "maya", password: "correct horse")
        flow.reload()
        XCTAssertEqual(intro.badge, .signedIn(name: "maya"))
        await engine.signOut()
        flow.reload()
        XCTAssertEqual(intro.badge, .signedOut)
    }

    /// F2 (device gate 12-12): an account deleted on another device is said once, at launch or as it happens,
    /// and Done clears it.
    func testDeletedElsewhereIsSaidOnceAndDoneClearsIt() {
        let (flow, _) = flow(.deletedElsewhere)
        XCTAssertTrue(flow.checkAtLaunch())
        XCTAssertEqual(flow.route, .deleted)
        XCTAssertEqual(intro.badge, .signedOut)
        flow.acknowledgeDeleted()
        XCTAssertNil(flow.route)
        XCTAssertNil(flow.snapshot.deletedElsewhere)
        flow.reload()
        XCTAssertNil(flow.route)
    }

    func testNeedsSignInReachesTheAccountButton() {
        let (flow, _) = flow(.needsSignIn)
        flow.reload()
        XCTAssertTrue(intro.needsSignIn)
    }

    func testUnfinishedRecoveryCodeAsksOnceAtLaunch() {
        let (flow, engine) = flow(.signedIn)
        engine.setNeedsReset(true)
        XCTAssertTrue(flow.checkAtLaunch())
        XCTAssertEqual(flow.route, .finishRecovery)
        flow.route = nil
        XCTAssertFalse(flow.checkAtLaunch(), "once a launch")

        let (quiet, _) = self.flow(.signedIn)
        XCTAssertFalse(quiet.checkAtLaunch())
        XCTAssertNil(quiet.route)

        AccountIntro.isAvailable = false
        let (off, offEngine) = self.flow(.signedIn)
        offEngine.setNeedsReset(true)
        XCTAssertFalse(off.checkAtLaunch(), "shipping builds keep accounts hidden")
    }

    func testErrorsReadAsThePersonsProblem() {
        XCTAssertEqual(AccountErrorText.message(for: AccountError.server(status: 400, code: 40090, message: nil)),
                       String(localized: "This server needs the latest notif. Update the app, then try again."))
        XCTAssertEqual(AccountErrorText.message(for: AccountError.userExists),
                       String(localized: "That username is taken. Try another."))
        XCTAssertEqual(AccountErrorText.message(for: URLError(.notConnectedToInternet)),
                       AccountErrorText.message(for: AccountError.network("x")))
        XCTAssertEqual(AccountErrorText.message(for: AccountError.unauthorized, passwordOnly: true),
                       String(localized: "That password is wrong."))
        XCTAssertTrue(AccountErrorText.message(for: AccountError.server(status: 500, code: nil, message: nil)).contains("500"))
    }

    func testKeyExpiryAndPasswordRules() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertEqual(AgentKeyExpiry.never.expires(from: now), 0)
        XCTAssertEqual(AgentKeyExpiry.days30.expires(from: now), 1_000_000 + 30 * 86_400)
        XCTAssertFalse(AccountFormRules.newPasswordReady("short", confirm: "short"))
        XCTAssertFalse(AccountFormRules.newPasswordReady("long enough", confirm: "long enougH"))
        XCTAssertTrue(AccountFormRules.newPasswordReady("long enough", confirm: "long enough"))
    }

    /// A password that can still come right is never called wrong while it's being typed.
    func testPasswordNotesWaitUntilTheMistakeIsReal() {
        let short = String(localized: "Use at least 8 characters."), differs = String(localized: "The passwords don't match.")
        func note(_ password: String, _ confirm: String, _ typing: AccountFormRules.PasswordField?) -> AccountFormRules.PasswordNote? {
            AccountFormRules.passwordNote(password, confirm: confirm, typing: typing)
        }
        XCTAssertNil(note("", "", .password))
        XCTAssertEqual(note("short", "", .password), .hint(short))
        XCTAssertEqual(note("short", "", .confirm), .error(short))
        XCTAssertNil(note("long enough", "long", .confirm))
        XCTAssertEqual(note("long enough", "lomg", .confirm), .error(differs))
        XCTAssertEqual(note("long enough", "long", nil), .error(differs))
        XCTAssertNil(note("long enough", "long", .password))
        XCTAssertNil(note("long enough", "long enough", nil))
    }

    /// Another device's sign-in token is listed under Other devices, not as an agent key. Servers that send no
    /// scope are told apart by notif's device label.
    func testDeviceSignInsAreNotAgentKeys() {
        var snapshot = AccountSnapshot(baseURL: "https://example.com")
        snapshot.tokens = [.fixture("tk_a", label: "notif (iPad)"), .fixture("tk_b", label: "Claude Code")]
        XCTAssertEqual(snapshot.deviceSignIns.map(\.token), ["tk_a"])
        XCTAssertEqual(snapshot.agentKeys.map(\.token), ["tk_b"])
    }

    /// GET /v1/account without "tokens" decodes as nil (unknown); an empty list stays empty.
    func testAbsentTokenListDecodesAsUnknown() throws {
        let absent = try JSONDecoder().decode(AccountInfo.self, from: Data(#"{"username":"maya","role":"user"}"#.utf8))
        let empty = try JSONDecoder().decode(AccountInfo.self, from: Data(#"{"username":"maya","role":"user","tokens":[]}"#.utf8))
        XCTAssertNil(absent.tokens)
        XCTAssertEqual(empty.tokens?.count, 0)
    }

    /// The account page offers no new key while the list is unknown; the fixture's retry brings it back.
    func testUnknownKeyListIsNotAnEmptyOne() async {
        let (flow, engine) = flow(.keysUnknown)
        XCTAssertFalse(flow.snapshot.tokensListed)
        XCTAssertTrue(flow.snapshot.agentKeys.isEmpty)
        engine.keysReturnOnRefresh = true
        await engine.refresh()
        flow.reload()
        XCTAssertTrue(flow.snapshot.tokensListed)
    }

    /// Where the server scopes agent keys, the scope decides, whatever a key is called.
    func testScopeDecidesWhenTheServerSendsIt() {
        let named = AccountInfo.Token.fixture("tk_c", label: "notif (my agent)", scope: "messaging")
        var snapshot = AccountSnapshot(baseURL: "https://example.com")
        snapshot.tokens = [named, .fixture("tk_d", label: "Laptop")]
        XCTAssertEqual(snapshot.agentKeys.map(\.token), ["tk_c"])
        XCTAssertEqual(snapshot.deviceSignIns.map(\.token), ["tk_d"])
    }

    /// Sign-up never shows a code the server doesn't have: no code plus needs-reset asks for the password first,
    /// and the code that follows is the one the reset made.
    func testSignUpWithoutAnActiveCodeAsksForThePasswordFirst() async throws {
        let (flow, engine) = flow(.signedOut)
        let code = try await engine.signUp(username: "nocode", password: "correct horse")
        flow.reload()
        XCTAssertNil(code)
        XCTAssertEqual(SignUpView.step(after: code, snapshot: flow.snapshot), .finish)
        let fresh = try await engine.retryRecoveryRegistration(password: "correct horse")
        flow.reload()
        XCTAssertEqual(fresh, FixtureAccountEngine.sampleCode)
        XCTAssertFalse(flow.snapshot.recoveryCodeNeedsReset)

        let (ok, okEngine) = self.flow(.signedOut)
        let issued = try await okEngine.signUp(username: "maya", password: "correct horse")
        ok.reload()
        XCTAssertEqual(SignUpView.step(after: issued, snapshot: ok.snapshot), .code(FixtureAccountEngine.sampleCode))
    }

    /// Codes are 25 characters in five groups of five, typed or pasted in any case and spacing.
    func testRecoveryCodeEntryGroupsInFives() {
        XCTAssertEqual(RecoveryCodeFormat.placeholder, "XXXXX-XXXXX-XXXXX-XXXXX-XXXXX")
        XCTAssertEqual(RecoveryCodeFormat.typed("7k2mq9xd"), "7K2MQ-9XD")
        XCTAssertEqual(RecoveryCodeFormat.typed("7K2MQ 9XD4F-htr8w c2nbj p5vea extra"), "7K2MQ-9XD4F-HTR8W-C2NBJ-P5VEA")
        XCTAssertEqual(RecoveryCodeFormat.groups(FixtureAccountEngine.sampleCode).map(\.count), [5, 5, 5, 5, 5])
        XCTAssertEqual(VaultCrypto.normalizeRecoveryCode(FixtureAccountEngine.sampleCode).count, RecoveryCodeFormat.length)
    }
}
