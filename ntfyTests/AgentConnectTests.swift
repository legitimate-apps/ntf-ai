// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// The code `ntf connect` shows and what a scan hands over. cli/ntf-ai/tests/test_connect.py holds the same example.
@MainActor
final class AgentConnectTests: XCTestCase {
    private let secret = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8"

    private func code(_ name: String? = "Claude%20Code") throws -> AgentConnectCode {
        try XCTUnwrap(AgentConnectCode("https://ntf-ai.app/docs/agents#connect-v1=" + secret + (name.map { "&as=" + $0 } ?? "")))
    }

    func testReadsTheCodeTheCommandShows() throws {
        XCTAssertEqual(try code().secret, secret)
        XCTAssertEqual(try code().name, "Claude Code")
        XCTAssertEqual(try code().topic, "pair-ea866a757e4c38babfa8127cbe9a409d")
        XCTAssertEqual(try code().hello, "hello-e766b109f42242923a11342c6508a82d")
        XCTAssertNil(try code(nil).name)
        XCTAssertNil(try code("%F0%9F%94%91%20Bank").name, "a name ntf can't send is left out")
        XCTAssertNil(try code(String(repeating: "a", count: 33)).name)
    }

    func testNothingElseIsACode() {
        for text in ["https://ntf-ai.app/docs/agents", "https://ntf-ai.app/docs/agents#connect-v1=short",
                     "https://evil.example/docs/agents#connect-v1=" + secret, "http://ntf-ai.app/docs/agents#connect-v1=" + secret,
                     "https://ntf-ai.app/other#connect-v1=" + secret, "https://ntf-ai.app/agent-1", ""] {
            XCTAssertNil(AgentConnectCode(text), text)
        }
    }

    func testTheHandoverIsEncryptedAndTheServerKeepsNothing() throws {
        let handover = AgentHandover(server: "https://ntf-ai.app", topic: "p-1", password: "pw", token: "tk_1")
        let request = try handover.request(for: code())
        XCTAssertEqual(request.url?.lastPathComponent, try code().topic)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache"), "no")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Firebase"), "no")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        let key = try XCTUnwrap(TopicEncryption.deriveKey(password: secret, topicUrl: "https://ntfy-me.com/" + code().topic))
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: TopicEncryption.decrypt(body, key: key)) as? [String: AnyHashable])
        XCTAssertEqual(sent, ["v": 1, "server": "https://ntf-ai.app", "topic": "p-1", "password": "pw", "token": "tk_1"])
    }

    private func run(needsKey: Bool = true, helloAfter: Int?, sendFails: Bool = false) async throws -> (AgentConnector.Phase, sends: Int, revoked: [String]) {
        let connector = AgentConnector()
        var sends = 0, asked = 0, revoked = [String]()
        await connector.connect(try code(), server: "https://ntfy-me.com", topic: "p-1", password: "pw", needsKey: needsKey, calls: .init(
            makeKey: { XCTAssertEqual($0, "Claude Code"); return "tk_1" },
            revokeKey: { revoked.append($0) },
            send: { _ in sends += 1; if sendFails { throw URLError(.notConnectedToInternet) } },
            hello: { asked += 1; return asked == helloAfter ? "Claude Code is connected." : nil },
            pause: {}))
        return (connector.phase, sends, revoked)
    }

    func testConnectsWhenTheHelloArrivesAndKeepsTheKey() async throws {
        let first = try await run(helloAfter: 1)
        XCTAssertEqual(first.0, .connected("Claude Code is connected."))
        XCTAssertEqual(first.sends, 1)
        XCTAssertEqual(first.revoked, [])
        let slow = try await run(helloAfter: 7)
        XCTAssertEqual(slow.sends, 3, "a computer that was reconnecting gets a later copy")
    }

    func testAKeyNobodyAnsweredWithIsRevoked() async throws {
        let silent = try await run(helloAfter: nil)
        XCTAssertEqual(silent.0, .failed(AgentConnector.noAnswer))
        XCTAssertEqual(silent.revoked, ["tk_1"])
        let offline = try await run(helloAfter: nil, sendFails: true)
        XCTAssertEqual(offline.sends, 1)
        XCTAssertEqual(offline.revoked, ["tk_1"])
        let plain = try await run(needsKey: false, helloAfter: nil)
        XCTAssertEqual(plain.revoked, [])
    }

    /// Seen 2026-12-21: with a dead code, another agent's message in the same topic read as "You're connected".
    func testOnlyTheScannedComputersHelloCounts() throws {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let topic = try XCTUnwrap(store.saveSubscription(baseUrl: "https://ntfy-me.com", topic: "p-1"))
        let now = Int64(Date().timeIntervalSince1970), code = try code()
        store.save(notificationFromMessage: Message(id: "a", time: now, event: "message", topic: "p-1", message: "48 of 48 passed"), withSubscription: topic)
        XCTAssertNil(ConnectByCodeView.hello(code, in: topic, store: store))
        store.save(notificationFromMessage: Message(id: "b", time: now, event: "message", topic: "p-1", message: "Claude Code is connected.",
                                                    sequenceID: code.hello), withSubscription: topic)
        XCTAssertEqual(ConnectByCodeView.hello(code, in: topic, store: store), "Claude Code is connected.")
    }

    func testTheMessageForAnAICarriesNoAddressOrSecret() {
        XCTAssertTrue(AgentInstructions.connectText.contains("ntf connect --as"))
        XCTAssertFalse(AgentInstructions.connectText.contains("NTF_TOPIC_PASSWORD"))
    }

    // MARK: What leads the first screen, and what follows a sign-up

    private func account(_ fixture: FixtureAccountEngine.Fixture) -> AccountSnapshot { FixtureAccountEngine(fixture).snapshot }

    func testTheAccountLeadsThenAFirstPrivateTopic() {
        XCTAssertEqual(FirstRunView.Lead(accountsOn: true, account: account(.signedOut)), .account)
        XCTAssertEqual(FirstRunView.Lead(accountsOn: true, account: account(.empty)), .privateTopic)
        for fixture in [FixtureAccountEngine.Fixture.locked, .needsSignIn] {
            XCTAssertEqual(FirstRunView.Lead(accountsOn: true, account: account(fixture)), .none, fixture.rawValue)
        }
        XCTAssertEqual(FirstRunView.Lead(accountsOn: false, account: account(.signedOut)), .none)
    }

    func testAFirstPrivateTopicFollowsASignUpOnlyWithoutTopics() {
        XCTAssertTrue(FirstPrivateTopicFlow.follows(signUpWith: account(.empty), topics: 0))
        XCTAssertFalse(FirstPrivateTopicFlow.follows(signUpWith: account(.empty), topics: 1))
        XCTAssertFalse(FirstPrivateTopicFlow.follows(signUpWith: account(.locked), topics: 0))
        XCTAssertFalse(FirstPrivateTopicFlow.follows(signUpWith: account(.signedOut), topics: 0))
    }
}
