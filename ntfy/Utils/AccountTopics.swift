// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import SwiftUI

/// GET /v1/account: server/types.go and user/types.go in the ntfy server.
/// Accounts may save subscriptions on other servers; importing here stays on the selected server.
struct AccountTopic: Decodable, Identifiable, Equatable {
    let baseURL: String
    let topic: String
    let displayName: String?
    var id: String { topicUrl(baseUrl: baseURL, topic: topic) }
    var title: String {
        let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? topic : name
    }

    enum CodingKeys: String, CodingKey {
        case baseURL = "base_url", topic, displayName = "display_name"
    }
}

private struct AccountTopicsResponse: Decodable {
    let username: String
    let role: String?
    let subscriptions: [AccountTopic?]?

    /// False for the answer a server gives a visitor who isn't signed in.
    var isNamed: Bool { !username.isEmpty && username != "*" && role != "anonymous" }

    func topics(on baseURL: String) -> [AccountTopic] {
        var seen = Set<String>()
        return (subscriptions ?? []).compactMap { $0 }.filter {
            normalizeBaseUrl($0.baseURL) == normalizeBaseUrl(baseURL) && isValidTopicName($0.topic) && seen.insert($0.id).inserted
        }
    }
}

enum AccountTopicsError: Error {
    case invalidRequest
    case httpStatus(Int)
    case decodeFailed
    case anonymous
    case network(Error)
}

extension ApiService {
    /// Optional discovery: old servers, anonymous responses and network failures all yield no offer.
    /// Use the normal request/redirect path, including custom headers and password/token auth.
    func accountTopics(baseURL: String, user: ServerCredential?, session: URLSession? = nil,
                       completion: @escaping ([AccountTopic]) -> Void) {
        accountTopicsResult(baseURL: baseURL, user: user, session: session) { result in
            completion((try? result.get()) ?? [])
        }
    }

    /// What a server says about a password or token typed for it. ntfy's own refusal is the only "no": a proxy that
    /// asks for a login in front of a server without accounts, an older server and a lost connection can't answer.
    func checkLogin(baseURL: String, user: ServerCredential, session: URLSession? = nil,
                    completion: @escaping (ServerLoginCheck) -> Void) {
        guard let url = URL(string: normalizeBaseUrl(baseURL) + "/v1/account") else { return completion(.unknown) }
        runOneShot(newRequest(url: url, baseUrl: baseURL, user: user), timeout: 10, baseUrl: baseURL, session: session) { data, response, _ in
            completion(ServerLoginCheck(status: (response as? HTTPURLResponse)?.statusCode, body: data, baseURL: baseURL))
        }
    }

    func accountTopicsResult(baseURL: String, user: ServerCredential?, session: URLSession? = nil,
                             completion: @escaping (Result<[AccountTopic], Error>) -> Void) {
        guard let user, let url = URL(string: normalizeBaseUrl(baseURL) + "/v1/account") else {
            completion(.failure(AccountTopicsError.invalidRequest))
            return
        }
        runOneShot(newRequest(url: url, baseUrl: baseURL, user: user), timeout: 10, baseUrl: baseURL, session: session) { data, response, error in
            if let error {
                completion(.failure(AccountTopicsError.network(error)))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                completion(.failure(AccountTopicsError.httpStatus(status)))
                return
            }
            guard let data,
                  let account = try? JSONDecoder().decode(AccountTopicsResponse.self, from: data) else {
                completion(.failure(AccountTopicsError.decodeFailed))
                return
            }
            guard account.isNamed else {
                completion(.failure(AccountTopicsError.anonymous))
                return
            }
            completion(.success(account.topics(on: baseURL)))
        }
    }
}

enum ServerLoginCheck: Equatable {
    /// The topics saved in the account on this server.
    case accepted([AccountTopic])
    case refused
    case unknown

    init(status: Int?, body: Data?, baseURL: String) {
        struct Refusal: Decodable { let code: Int; let http: Int; let error: String }
        self = .unknown
        switch status {
        case 200:
            if let body, let account = try? JSONDecoder().decode(AccountTopicsResponse.self, from: body), account.isNamed {
                self = .accepted(account.topics(on: baseURL))
            }
        case 401, 403:
            if let body, let refusal = try? JSONDecoder().decode(Refusal.self, from: body),
               refusal.http == status, refusal.code / 100 == status { self = .refused }
        default: break
        }
    }
}

@MainActor
final class AccountTopicsModel: ObservableObject {
    @Published private(set) var topics: [AccountTopic] = []
    @Published var selected = Set<String>()
    @Published private(set) var loading = false
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var importedURLs: [String] = []
    var importedURL: String? { importedURLs.first }
    let baseURL: String
    private let store: Store
    private let loadTopics: () async -> Result<[AccountTopic], Error>
    private let authorize: (String) async -> Bool
    private let subscribe: (AccountTopic) -> Void

    init(baseURL: String, user: ServerCredential, store: Store,
         loadTopics: (() async -> [AccountTopic])? = nil,
         authorize: ((String) async -> Bool)? = nil,
         subscribe: ((AccountTopic) -> Void)? = nil) {
        self.baseURL = normalizeBaseUrl(baseURL)
        self.store = store
        if let loadTopics {
            self.loadTopics = { .success(await loadTopics()) }
        } else {
            self.loadTopics = {
                await withCheckedContinuation { continuation in
                    ApiService.shared.accountTopicsResult(baseURL: baseURL, user: user) { continuation.resume(returning: $0) }
                }
            }
        }
        self.authorize = authorize ?? { topic in
            await withCheckedContinuation { continuation in
                ApiService.shared.checkAuth(baseUrl: baseURL, topic: topic, user: user) { result in
                    if case .Success = result { continuation.resume(returning: true) }
                    else { continuation.resume(returning: false) }
                }
            }
        }
        self.subscribe = subscribe ?? { item in
            SubscriptionManager(store: store).subscribe(baseUrl: baseURL, topic: item.topic)
        }
    }

    func load() async {
        guard !loading, !busy else { return }
        loading = true
        failed = false
        let result = await loadTopics()
        defer { loading = false }
        guard !Task.isCancelled else { return }
        switch result {
        case .success(let fetched):
            // Defend again at the import boundary, even for injected loaders.
            var seen = Set<String>()
            topics = fetched.filter {
                normalizeBaseUrl($0.baseURL) == baseURL && isValidTopicName($0.topic)
                    && store.getSubscription(baseUrl: baseURL, topic: $0.topic) == nil
                    && seen.insert($0.id).inserted
            }
            selected.formIntersection(Set(topics.map(\.id)))
        case .failure(AccountTopicsError.httpStatus(404)):
            topics = []
            selected.removeAll()
        case .failure:
            topics = []
            selected.removeAll()
            failed = true
        }
    }

    /// Only selected, still-missing topics reach the existing subscribe path. Check again after
    /// auth, since another sheet or managed configuration may subscribe while the request runs.
    /// Failures remain selected for retry; successful imports are removed and never renamed twice.
    func importSelected() async -> String? {
        guard !loading, !busy else { return nil }
        busy = true
        failed = false
        defer { busy = false }
        for item in topics where selected.contains(item.id) {
            guard !Task.isCancelled else { break }
            if store.getSubscription(baseUrl: baseURL, topic: item.topic) != nil {
                selected.remove(item.id)
                continue
            }
            guard await authorize(item.topic), !Task.isCancelled else { failed = true; continue }
            guard store.getSubscription(baseUrl: baseURL, topic: item.topic) == nil else {
                selected.remove(item.id)
                continue
            }
            subscribe(item)
            guard let subscription = store.getSubscription(baseUrl: baseURL, topic: item.topic) else {
                failed = true
                continue
            }
            store.updateSubscription(subscription: subscription, displayName: item.displayName)
            selected.remove(item.id)
            importedURLs.append(item.id)
        }
        topics.removeAll { store.getSubscription(baseUrl: baseURL, topic: $0.topic) != nil }
        return failed || Task.isCancelled ? nil : importedURL
    }
}

struct AccountTopicsView: View {
    @StateObject private var model: AccountTopicsModel
    @State private var importTask: Task<Void, Never>?
    @State private var finished = false
    let onImported: ([String]) -> Void

    init(baseURL: String, user: ServerCredential, store: Store, onImported: @escaping ([String]) -> Void) {
        _model = StateObject(wrappedValue: AccountTopicsModel(baseURL: baseURL, user: user, store: store))
        self.onImported = onImported
    }

    init(model: AccountTopicsModel, onImported: @escaping ([String]) -> Void) {
        _model = StateObject(wrappedValue: model)
        self.onImported = onImported
    }

    var body: some View {
        Form {
            Section(footer: Text(footerText)) {
                Text(shortUrl(url: model.baseURL)).font(.subheadline).foregroundColor(.secondary)
                if model.loading && model.topics.isEmpty {
                    ProgressView().accessibilityLabel(String(localized: "In progress"))
                } else if model.topics.isEmpty && !model.failed {
                    Text(String(localized: "No new saved topics are available for this server account."))
                        .foregroundColor(.secondary)
                } else if !model.topics.isEmpty {
                    ForEach(model.topics) { item in
                        Toggle(isOn: Binding(get: { model.selected.contains(item.id) }, set: { selected in
                            if selected { model.selected.insert(item.id) } else { model.selected.remove(item.id) }
                        })) {
                            VStack(alignment: .leading) {
                                Text(item.title)
                                if !(item.displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(item.topic).font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            .disabled(model.busy || model.loading)
            if model.failed {
                Text(String(localized: "Some topics couldn't be added. Check your server login and connection, then try again. Topics already added are kept."))
                    .foregroundColor(.secondary)
            }
            Button(String(localized: "Refresh")) { Task { await model.load() } }
                .disabled(model.loading || model.busy)
        }
        .navigationTitle(String(localized: "Saved topics"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    importTask = Task { if await model.importSelected() != nil { finish() } }
                } label: {
                    if model.busy { ProgressView() } else { Text(String(localized: "Subscribe")) }
                }
                .accessibilityLabel(String(localized: "Subscribe"))
                .disabled(model.loading || model.busy || model.selected.isEmpty)
            }
        }
        .task { await model.load() }
        // Leaving the picker stops the batch after the current auth request. Already added
        // topics remain subscribed, and no new topic is added after cancellation.
        .onDisappear {
            importTask?.cancel()
            // Back after a partial import still offers notification permission for topics added.
            if !model.importedURLs.isEmpty { finish() }
        }
    }

    private var footerText: String {
        if model.topics.isEmpty && !model.loading {
            return String(localized: "Topics saved in this account in the ntfy web app appear here. Topics already subscribed and topics on other servers are not listed.")
        }
        return String(localized: "Choose topics to subscribe to on this device. Topics already subscribed and topics on other servers are not listed.")
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        onImported(model.importedURLs)
    }
}
