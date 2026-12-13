// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

/// One server this device uses: its topics, its sign-in and its headers, however its address was spelled when each
/// was saved.
struct ServerEntry: Identifiable, Equatable {
    /// The address every spelling shares.
    let id: String
    /// What a new topic on this server is saved under.
    let baseUrl: String
    /// Every address rows are saved under. Lookups and Remove act on these, not on `id`.
    let spellings: [String]
    /// The spelling its login is saved under, if there is one.
    let loginBaseUrl: String?
    let topicCount: Int
    /// The app's own server: always listed, never removed, and signed in through the account screens.
    let isOwn: Bool
    /// Where a topic goes when nobody picks a server.
    let isDefault: Bool
    /// The host and path, or the whole address when http and https on one host are both saved.
    var label: String
}

enum ServerList {
    /// One key per server: ntfy.sh under any spelling, scheme and host in any case, default ports, trailing slashes.
    static func key(_ baseUrl: String) -> String {
        AccountServerID.canonical(NtfyShAddress.ingress(normalizeBaseUrl(baseUrl)))
    }

    /// The app's own server, then the default, then the rest by name.
    static func entries(defaultBaseUrl: String, topics: [String], logins: [String], added: [String],
                        appBaseUrl: String = Config.appBaseUrl) -> [ServerEntry] {
        let own = key(appBaseUrl), preferred = key(defaultBaseUrl)
        var spellings: [String: Set<String>] = [own: [normalizeBaseUrl(appBaseUrl)]]
        for address in [defaultBaseUrl] + topics + logins + added where !address.isEmpty {
            spellings[key(address), default: []].insert(normalizeBaseUrl(address))
        }
        let topicCounts = Dictionary(grouping: topics, by: key).mapValues(\.count)
        let loginSpellings = Dictionary(logins.sorted().map { (key($0), $0) }, uniquingKeysWith: { first, _ in first })
        var entries = spellings.map { id, saved -> ServerEntry in
            // A topic's push name comes from its address as saved, so a new topic keeps the spelling already in use.
            let baseUrl = NtfyShAddress.canonicalize(id)
                ?? (id == preferred ? normalizeBaseUrl(defaultBaseUrl) : saved.contains(id) ? id : saved.sorted()[0])
            return ServerEntry(id: id, baseUrl: baseUrl, spellings: saved.sorted(), loginBaseUrl: loginSpellings[id],
                               topicCount: topicCounts[id] ?? 0, isOwn: id == own, isDefault: id == preferred,
                               label: shortUrl(url: id))
        }
        let shared = Set(Dictionary(grouping: entries, by: \.label).filter { $0.value.count > 1 }.keys)
        for index in entries.indices where shared.contains(entries[index].label) {
            entries[index].label = HostedServer.publicURL(entries[index].id)
        }
        return entries.sorted {
            if $0.isOwn != $1.isOwn { return $0.isOwn }
            if $0.isDefault != $1.isDefault { return $0.isDefault }
            return $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    static func entries(store: Store) -> [ServerEntry] {
        entries(defaultBaseUrl: store.getDefaultBaseUrl(), topics: (store.getSubscriptions() ?? []).compactMap(\.baseUrl),
                logins: store.loginBaseUrls(), added: store.getAddedServers())
    }

    /// Takes a server off this device: its sign-in, headers, topics with their messages, and its place as the default.
    /// The secrets go first: if the Keychain refuses, the server stays listed and Remove can be tried again.
    static func remove(_ entry: ServerEntry, store: Store, bridge: NtfyShBridge = .shared,
                       unsubscribe: ((Subscription) -> Void)? = nil) -> Bool {
        guard !entry.isOwn else { return false }
        let addresses = Set(entry.spellings + [entry.baseUrl, entry.id])
        for address in addresses where !store.credentialStore.deleteHTTPHeaders(baseUrl: address) { return false }
        for login in store.loginBaseUrls() where key(login) == entry.id {
            guard let user = store.getUser(baseUrl: login), store.delete(user: user) else { return false }
        }
        if entry.isDefault { store.saveDefaultBaseUrl(baseUrl: nil) }
        store.removeAddedServers { key($0) == entry.id }
        for address in addresses where bridge.isDirectWatched(address) { bridge.setDirectWatch(address, on: false) }
        let unsubscribe = unsubscribe ?? SubscriptionManager(store: store).unsubscribe
        for subscription in store.getSubscriptions() ?? [] where key(subscription.baseUrl ?? "") == entry.id {
            unsubscribe(subscription)
        }
        // After the unsubscribes above, which each wait their turn on the main queue.
        DispatchQueue.main.async { bridge.sync(reason: "server removed") }
        return true
    }
}

/// The server list for a screen, kept up to date as topics, logins, added servers and the default change.
struct SavedServers: DynamicProperty {
    @FetchRequest(sortDescriptors: []) private var subscriptions: FetchedResults<Subscription>
    @FetchRequest(sortDescriptors: []) private var users: FetchedResults<User>
    @FetchRequest(sortDescriptors: []) private var preferences: FetchedResults<Preference>

    var entries: [ServerEntry] {
        ServerList.entries(defaultBaseUrl: value(Store.prefKeyDefaultBaseUrl).map(normalizeBaseUrl) ?? Config.appBaseUrl,
                           topics: subscriptions.compactMap(\.baseUrl), logins: users.compactMap(\.baseUrl),
                           added: Store.decodeServers(value(Store.prefKeyAddedServers)))
    }

    func subscriptions(on entry: ServerEntry) -> [Subscription] {
        subscriptions.filter { ServerList.key($0.baseUrl ?? "") == entry.id }
    }

    private func value(_ key: String) -> String? {
        preferences.first { $0.key == key }?.value.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// How this device signs in to a server, in the words a row shows.
enum ServerSignIn: Equatable {
    case none
    case user(String)
    case token
    /// A login row whose password or token is gone, or an account the server signed out.
    case again

    static func state(of entry: ServerEntry, account: AccountSnapshot, store: Store) -> ServerSignIn {
        if entry.isOwn, ServerList.key(account.baseURL) == entry.id, let name = account.username {
            return account.needsSignIn ? .again : .user(name)
        }
        guard let login = entry.loginBaseUrl else { return .none }
        guard let credential = store.getBasicUser(baseUrl: login) else { return .again }
        return credential.isAccessToken ? .token : .user(credential.username)
    }

    var text: String {
        switch self {
        case .none: return String(localized: "Not signed in")
        case .user(let name): return String(localized: "Signed in as \(name)")
        case .token: return String(localized: "Signed in with an access token")
        case .again: return String(localized: "Sign in again")
        }
    }
}
