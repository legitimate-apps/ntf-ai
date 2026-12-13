// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// One row per server, however its address was typed.
final class ServerListTests: XCTestCase {
    private let own = "https://ntfy-me.com"

    private func entries(default preferred: String = "https://ntfy-me.com", topics: [String] = [], logins: [String] = [],
                         added: [String] = []) -> [ServerEntry] {
        ServerList.entries(defaultBaseUrl: preferred, topics: topics, logins: logins, added: added, appBaseUrl: own)
    }

    func testTheAppsOwnServerIsAlwaysThereAndNamedAsPeopleKnowIt() {
        let only = entries()
        XCTAssertEqual(only.map(\.label), ["ntf-ai.app"])
        XCTAssertTrue(only[0].isOwn && only[0].isDefault)
        XCTAssertEqual(entries(topics: ["https://ntf-ai.app", own]).map(\.topicCount), [2], "both names are one server")
    }

    func testEverySpellingOfAServerIsOneRow() {
        let list = entries(topics: ["https://Home.example:443/", "https://home.example"], logins: ["HTTPS://home.example"],
                           added: ["https://home.example/"])
        XCTAssertEqual(list.map(\.label), ["ntf-ai.app", "home.example"])
        XCTAssertEqual(list[1].topicCount, 2)
        XCTAssertEqual(list[1].loginBaseUrl, "HTTPS://home.example")
        XCTAssertEqual(entries(topics: ["http://ntfy.sh", "https://www.ntfy.sh/"]).map(\.baseUrl), [own, "https://ntfy.sh"])
    }

    func testTheDefaultComesSecondAndTheRestByName() {
        let list = entries(default: "https://work.example", topics: ["https://b.example", "https://a.example"])
        XCTAssertEqual(list.map(\.label), ["ntf-ai.app", "work.example", "a.example", "b.example"])
        XCTAssertEqual(list.map(\.isDefault), [false, true, false, false])
    }

    func testHttpAndHttpsOnOneHostShowTheirWholeAddress() {
        XCTAssertEqual(entries(topics: ["http://nas.example", "https://nas.example"]).map(\.label),
                       ["ntf-ai.app", "http://nas.example", "https://nas.example"])
    }

    /// A topic's push name is made from its address as saved, so a new topic keeps the spelling already there.
    func testANewTopicKeepsTheSpellingInUse() {
        XCTAssertEqual(entries(topics: ["https://Home.example"])[1].baseUrl, "https://Home.example")
        XCTAssertEqual(entries(default: "https://Home.example", topics: ["https://home.example"])[1].baseUrl, "https://Home.example")
    }

    func testAddTopicOffersTheSavedServersNtfyShAndTheLinkedOne() {
        let saved = entries(topics: ["https://home.example"])
        XCTAssertEqual(SubscriptionAddServer.options(saved: saved, chosen: nil).map(\.label), ["ntf-ai.app", "home.example", "ntfy.sh"])
        XCTAssertEqual(SubscriptionAddServer.options(saved: saved, chosen: "https://new.example").map(\.label),
                       ["ntf-ai.app", "home.example", "ntfy.sh", "new.example"])
        XCTAssertEqual(SubscriptionAddServer.options(saved: saved, chosen: "https://HOME.example/").count, 3)
    }

    // MARK: Remove

    private func bridge(_ store: Store) -> NtfyShBridge {
        let name = "server-list-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        return NtfyShBridge(store: store, defaults: defaults, network: false, stateDirectory: directory)
    }

    func testRemoveTakesEverySpellingsTopicsLoginHeadersAndDefault() throws {
        let credentials = InMemoryCredentialStore()
        let store = Store(inMemory: true, credentialStore: credentials)
        _ = store.saveSubscription(baseUrl: "https://Home.example", topic: "door")
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "garage")
        let kept = store.saveSubscription(baseUrl: "https://other.example", topic: "door")
        XCTAssertTrue(store.saveUser(baseUrl: "https://home.example", credential: .accessToken("tk_home")))
        XCTAssertTrue(store.saveUser(baseUrl: "https://other.example", credential: .accessToken("tk_other")))
        XCTAssertTrue(credentials.setHTTPHeaders(["X-Key": "1"], baseUrl: "https://Home.example"))
        store.saveDefaultBaseUrl(baseUrl: "https://home.example")
        store.addServer(baseUrl: "https://home.example")

        let entry = try XCTUnwrap(ServerList.entries(store: store).first { $0.label == "home.example" })
        var unsubscribed: [String] = []
        XCTAssertTrue(ServerList.remove(entry, store: store, bridge: bridge(store)) {
            unsubscribed.append($0.topic ?? "")
            store.delete(subscription: $0)
        })

        XCTAssertEqual(unsubscribed.sorted(), ["door", "garage"])
        XCTAssertEqual(store.getSubscriptions(), [kept])
        XCTAssertNil(store.getUser(baseUrl: "https://home.example"))
        XCTAssertNotNil(store.getUser(baseUrl: "https://other.example"))
        guard case .success(let headers) = credentials.readHTTPHeaders(baseUrl: "https://Home.example") else { return XCTFail("unreadable") }
        XCTAssertTrue(headers.isEmpty)
        XCTAssertEqual(normalizeBaseUrl(store.getDefaultBaseUrl()), normalizeBaseUrl(Config.appBaseUrl))
        XCTAssertEqual(ServerList.entries(store: store).map(\.label), ["ntf-ai.app", "other.example"])
    }

    func testAServerStaysWhenItsLoginCannotBeDeleted() throws {
        let credentials = InMemoryCredentialStore()
        let store = Store(inMemory: true, credentialStore: credentials)
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        XCTAssertTrue(store.saveUser(baseUrl: "https://home.example", credential: .accessToken("tk_home")))
        let entry = try XCTUnwrap(ServerList.entries(store: store).first { !$0.isOwn })
        credentials.failDeletes = true
        XCTAssertFalse(ServerList.remove(entry, store: store, bridge: bridge(store)) { _ in XCTFail("topics go last") })
        XCTAssertEqual(ServerList.entries(store: store).count, 2)
        XCTAssertEqual(store.getSubscriptions()?.count, 1)
    }

    func testTheAppsOwnServerCannotBeRemoved() {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
        XCTAssertFalse(ServerList.remove(ServerList.entries(store: store)[0], store: store, bridge: bridge(store)))
    }

    // MARK: What a server says about a login

    func testOnlyNtfysOwnRefusalMeansTheLoginIsWrong() {
        func check(_ status: Int?, _ body: String) -> ServerLoginCheck {
            ServerLoginCheck(status: status, body: Data(body.utf8), baseURL: "https://home.example")
        }
        XCTAssertEqual(check(401, #"{"code":40101,"http":401,"error":"unauthorized"}"#), .refused)
        XCTAssertEqual(check(403, #"{"code":40301,"http":403,"error":"forbidden"}"#), .refused)
        XCTAssertEqual(check(401, "<html>Cloudflare Access</html>"), .unknown, "a proxy's own page says nothing about the ntfy login")
        XCTAssertEqual(check(403, #"{"code":40301,"http":401,"error":"forbidden"}"#), .unknown)
        XCTAssertEqual(check(404, #"{"code":40401,"http":404,"error":"page not found"}"#), .unknown)
        XCTAssertEqual(check(nil, ""), .unknown, "offline")
        XCTAssertEqual(check(200, #"{"username":"*","role":"anonymous"}"#), .unknown, "the server ignored the login")
        guard case .accepted(let topics) = check(200, #"{"username":"phil","role":"user","subscriptions":[{"base_url":"https://home.example","topic":"door"},{"base_url":"https://ntfy.sh","topic":"other"}]}"#)
        else { return XCTFail("a named account accepts the login") }
        XCTAssertEqual(topics.map(\.topic), ["door"], "only topics on this server")
    }
}

/// Add server against a fake server: the address, then only what that server asks for.
@MainActor
final class AddServerModelTests: XCTestCase {
    private let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore())
    private let credentials = InMemoryCredentialStore()
    private var added: [String] = []

    override func tearDown() async throws { FakeServer.reply = { _ in nil }; FakeServer.failure = .cannotConnectToHost }

    private func model(picksSaved: Bool = false, reply: @escaping (URLRequest) -> (Int, String)?) -> AddServerModel {
        FakeServer.reply = reply
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeServer.self]
        let name = "add-server-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: directory) }
        return AddServerModel(store: store, picksSaved: picksSaved, session: URLSession(configuration: config),
                              bridge: NtfyShBridge(store: store, defaults: defaults, network: false, stateDirectory: directory),
                              credentials: credentials) { [weak self] in self?.added.append($0) }
    }

    private func proceed(_ model: AddServerModel, _ address: String? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        if let address { model.address = address }
        model.proceed()
        for _ in 0..<200 where model.busy { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertFalse(model.busy, "still waiting", file: file, line: line)
    }

    private var listed: [String] { ServerList.entries(store: store).map(\.label) }

    func testAnOpenServerIsAddedAfterOneAnswerThenNamesItsOneSetting() async {
        let model = model { _ in (200, #"{"success":true}"#) }
        await proceed(model, " ntfy.example.com/ ")
        XCTAssertEqual(model.step, .setup("https://ntfy.example.com"))
        XCTAssertEqual(added, ["https://ntfy.example.com"])
        XCTAssertEqual(listed, ["ntf-ai.app", "ntfy.example.com"], "listed before it has a topic")
    }

    func testAPrivateServerAsksForALoginAndAWrongOneSavesNothing() async {
        let model = model { request in
            guard let sent = request.value(forHTTPHeaderField: "Authorization") else { return (403, #"{"code":40301,"http":403,"error":"forbidden"}"#) }
            return sent == "Bearer tk_right" ? (200, #"{"username":"phil","role":"user","subscriptions":[{"base_url":"https://home.example","topic":"door"}]}"#)
                : (401, #"{"code":40101,"http":401,"error":"unauthorized"}"#)
        }
        await proceed(model, "home.example")
        XCTAssertEqual(model.step, .signIn("https://home.example"))
        XCTAssertNil(model.error, "being asked to sign in isn't an error")
        XCTAssertFalse(model.canContinue, "nothing typed yet")

        model.login.method = .token
        model.login.secret = "tk_wrong"
        await proceed(model)
        XCTAssertNotNil(model.error)
        XCTAssertEqual(listed, ["ntf-ai.app"])
        XCTAssertNil(store.getUser(baseUrl: "https://home.example"))

        model.login.secret = "tk_right"
        await proceed(model)
        XCTAssertEqual(model.step, .topics("https://home.example", .accessToken("tk_right")), "its saved topics are offered")
        XCTAssertNotNil(store.getUser(baseUrl: "https://home.example"))
        XCTAssertEqual(added, ["https://home.example"])
        model.topicsChosen(on: "https://home.example")
        XCTAssertEqual(model.step, .setup("https://home.example"))
    }

    func testAPrivateServerCanBeAddedWithoutALogin() async {
        let model = model { _ in (403, #"{"code":40301,"http":403,"error":"forbidden"}"#) }
        await proceed(model, "home.example")
        model.addWithoutSignIn()
        XCTAssertEqual(added, ["https://home.example"])
        XCTAssertNil(store.getUser(baseUrl: "https://home.example"))
    }

    func testAnotherAddressStartsOver() async {
        let model = model { _ in (403, #"{"code":40301,"http":403,"error":"forbidden"}"#) }
        await proceed(model, "home.example")
        model.login.username = "phil"
        model.login.secret = "for home.example"
        model.address = "other.example"
        XCTAssertEqual(model.step, .address, "a login typed now would go to the first server")
        await proceed(model)
        XCTAssertEqual(model.step, .signIn("https://other.example"))
        XCTAssertEqual(model.login.secret, "", "one server's password is never offered to another")
        XCTAssertFalse(model.canContinue)
    }

    func testAServerAtHomeIsFoundOnPlainHttp() async {
        XCTAssertEqual(AddServerModel.candidates("192.168.1.4:8080"), ["https://192.168.1.4:8080", "http://192.168.1.4:8080"])
        XCTAssertEqual(AddServerModel.candidates("localhost:8080"), ["https://localhost:8080", "http://localhost:8080"])
        XCTAssertEqual(AddServerModel.candidates("ntfy.example.com"), ["https://ntfy.example.com"], "never plain http on the internet")
        XCTAssertEqual(AddServerModel.candidates("https://192.168.1.4"), ["https://192.168.1.4"], "a typed scheme is kept")
        XCTAssertEqual(AddServerModel.candidates("127.0.0.1:8080"), ["https://127.0.0.1:8080", "http://127.0.0.1:8080"])
        XCTAssertEqual(AddServerModel.candidates("127.example.com"), ["https://127.example.com"], "a name, not this device")
        XCTAssertEqual(AddServerModel.candidates("my server"), [])
        let model = model { $0.url?.scheme == "http" ? (200, #"{"success":true}"#) : nil }
        await proceed(model, "192.168.1.4:8080")
        XCTAssertEqual(added, ["http://192.168.1.4:8080"])
    }

    /// What URLSession reports for a server that only speaks http is secureConnectionFailed (measured 2026-12-13);
    /// a certificate it refuses means a secure server is there.
    func testPlainHttpIsTriedOnlyWhenNoSecureServerAnswers() async {
        for (code, reached) in [(URLError.Code.secureConnectionFailed, true), (.cannotConnectToHost, true), (.timedOut, true),
                                (.serverCertificateUntrusted, false), (.serverCertificateHasBadDate, false),
                                (.serverCertificateHasUnknownRoot, false), (.clientCertificateRequired, false)] {
            added = []
            FakeServer.failure = code
            let model = model { $0.url?.scheme == "http" ? (200, #"{"success":true}"#) : nil }
            await proceed(model, "nas-\(code.rawValue * -1).local")
            XCTAssertEqual(added.isEmpty, !reached, "\(code)")
            XCTAssertEqual(model.error == nil, reached, "\(code)")
        }
        added = []
        let answered = model { $0.url?.scheme == "http" ? (200, #"{"success":true}"#) : (502, "<html>") }
        await proceed(answered, "proxy.local")
        XCTAssertEqual(added, [], "a secure server answered, so its answer stands")
        XCTAssertNotNil(answered.error)
    }

    /// A proxy that wants its own headers answers before ntfy does, so they have to be taken before the server is added.
    func testAServerBehindAProxyTakesItsHeadersFirst() async {
        var lets = false
        let model = model { _ in lets ? (200, #"{"success":true}"#) : (403, "<html>Cloudflare Access</html>") }
        await proceed(model, "home.example")
        XCTAssertEqual(model.blocked, "https://home.example")
        XCTAssertEqual(added, [])
        XCTAssertTrue(credentials.setHTTPHeaders(["X-Key": "wrong"], baseUrl: "https://home.example"))
        model.headersSaved(for: "https://home.example")
        await proceed(model)
        XCTAssertEqual(model.blocked, "https://home.example", "still blocked, so they can be corrected")
        lets = true
        await proceed(model)
        XCTAssertNil(model.blocked)
        XCTAssertEqual(added, ["https://home.example"])
        model.close()
        XCTAssertEqual(credentials.httpHeaders(baseUrl: "https://home.example"), ["X-Key": "wrong"], "an added server keeps its headers")
    }

    func testHeadersForAServerThatWasNeverAddedAreRemoved() async {
        let model = model { _ in (403, "<html>Cloudflare Access</html>") }
        await proceed(model, "home.example")
        XCTAssertTrue(credentials.setHTTPHeaders(["X-Key": "secret"], baseUrl: "https://home.example"))
        model.headersSaved(for: "https://home.example")
        model.close()
        XCTAssertEqual(credentials.httpHeaders(baseUrl: "https://home.example"), [:], "nothing would list them")
        let offline = self.model { _ in nil }
        await proceed(offline, "home.example")
        XCTAssertNil(offline.blocked, "no answer at all isn't a proxy's")
    }

    func testAnUnreachableOrMistypedAddressSaysSoAndSavesNothing() async {
        let model = model { _ in nil }
        await proceed(model, "ntfy.example.com")
        XCTAssertEqual(model.step, .address)
        XCTAssertNotNil(model.error)
        model.address = "ntfy.example.org"
        XCTAssertNil(model.error)
        await proceed(model, "not a server")
        XCTAssertEqual(model.error, String(localized: "Enter a server address, like ntfy.example.com."))
        XCTAssertEqual(added, [])
        XCTAssertEqual(listed, ["ntf-ai.app"])
    }

    func testASavedServerIsNamedInSettingsAndPickedInAddTopic() async {
        _ = store.saveSubscription(baseUrl: "https://home.example", topic: "door")
        let settings = model { _ in XCTFail("no need to ask the server"); return nil }
        await proceed(settings, "HOME.example")
        XCTAssertEqual(settings.error, String(localized: "\("home.example") is already in your servers."))
        XCTAssertEqual(added, [])
        let topic = model(picksSaved: true) { _ in XCTFail("no need to ask the server"); return nil }
        await proceed(topic, "ntf-ai.app")
        XCTAssertEqual(topic.step, .done)
        XCTAssertEqual(added, ["https://ntfy-me.com"])
    }

    func testClosingTheSheetMidCheckSavesNothing() async {
        let model = model { _ in Thread.sleep(forTimeInterval: 0.3); return (200, #"{"success":true}"#) }
        model.address = "home.example"
        model.proceed()
        XCTAssertTrue(model.busy)
        model.cancel()
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertEqual(added, [])
        XCTAssertEqual(listed, ["ntf-ai.app"])
    }

    func testNtfyShNeedsNoSetup() async {
        let model = model { _ in (200, #"{"success":true}"#) }
        await proceed(model, "www.ntfy.sh")
        XCTAssertEqual(model.step, .done)
        XCTAssertEqual(added, ["https://ntfy.sh"])
    }

    private final class FakeServer: URLProtocol {
        /// Status and body, or nil for a server that can't be reached. Runs off the main thread.
        nonisolated(unsafe) static var reply: (URLRequest) -> (Int, String)? = { _ in nil }
        nonisolated(unsafe) static var failure = URLError.Code.cannotConnectToHost
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard let url = request.url, let (status, body) = Self.reply(request) else {
                client?.urlProtocol(self, didFailWithError: URLError(Self.failure))
                return
            }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!,
                                cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
}
