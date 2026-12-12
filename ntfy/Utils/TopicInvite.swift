// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

/// An invitation to a topic (topic-v1, from notif 1.40). It is an ordinary message on a topic the
/// person already follows (the carrying topic): `ntf topic invite` puts compact JSON, base64url-encoded,
/// in the fragment of a `view` action, `https://ntf-ai.app/docs/agents#topic-v1=<b64url>`, beside a
/// plain body naming the server and topic and two `http` buttons (Join, Dismiss) that publish the
/// answer for older notif builds. Stock servers keep it untouched; stock clients show the text.
/// No credentials ever travel in an invitation: Join uses what this device already holds.
struct TopicInvite: Equatable {
    static let fragmentPrefix = "topic-v1="
    /// Bigger, or not decodable: unknown, and the message shows as any other.
    static let maxJSONBytes = 1024
    static let version = 1
    static let maxServerLength = 200
    static let maxNameLength = 40
    static let maxNoteLength = 200

    /// The invited topic's server as sent (normalized: lowercased host, no trailing slash).
    let server: String
    let topic: String
    var name: String?
    /// One emoji, set as the topic's icon on Join.
    var icon: String?
    var note: String?

    var displayName: String { name ?? topic }

    /// The server as this app stores it: any spelling of ntfy.sh as https://ntfy.sh, ntf-ai.app as its
    /// stored host. Two invitations, or an invitation and a subscription, match on this.
    var serverKey: String { Self.serverKey(server) }
    /// Dismissals are remembered under this, so a re-invite of a dismissed topic arrives quietly.
    var memoryKey: String { serverKey + "|" + topic }

    static func serverKey(_ server: String) -> String {
        normalizeBaseUrl(HostedServer.canonicalBaseURL(NtfyShAddress.ingress(normalizeBaseUrl(server))))
    }

    // MARK: Decoding

    /// The invitation, or nil when it is unknown to this build: `v` other than 1, a server that is
    /// not a plain http(s) origin (credentials, query, fragment), a topic ntfy would refuse, a
    /// violated limit, or more than 1024 bytes. Unknown keys are ignored.
    static func decode(json data: Data) -> TopicInvite? {
        guard data.count <= maxJSONBytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let v = object["v"] as? NSNumber, CFGetTypeID(v) != CFBooleanGetTypeID(),
              v.doubleValue == Double(version),
              let rawServer = object["server"] as? String, let server = validServer(rawServer),
              let topic = object["topic"] as? String, validTopic(topic) else { return nil }
        var invite = TopicInvite(server: server, topic: topic)
        if let value = object["name"] {
            guard let name = value as? String, (1...maxNameLength).contains(name.count),
                  !name.contains(where: \.isNewline), !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            invite.name = name
        }
        if let value = object["icon"] {
            guard let text = value as? String, let emoji = TopicIcon.normalizedEmoji(text) else { return nil }
            invite.icon = emoji
        }
        if let value = object["note"] {
            guard let note = value as? String, (1...maxNoteLength).contains(note.count) else { return nil }
            invite.note = note
        }
        return invite
    }

    /// A plain http(s) server address: scheme, host, an optional port and path prefix. Nothing that
    /// could carry a login (user info) or change what is requested (query, fragment).
    static func validServer(_ raw: String) -> String? {
        guard raw.count <= maxServerLength, raw == raw.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.contains(where: { $0.isWhitespace }),
              let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.port.map({ (1...65535).contains($0) }) ?? true else { return nil }
        let path = parts.percentEncodedPath
        guard path.isEmpty || path.hasPrefix("/"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return nil }
        // URLComponents drops an IPv6 literal's brackets; the address needs them back.
        var normalized = scheme + "://" + (host.contains(":") && !host.hasPrefix("[") ? "[\(host.lowercased())]" : host.lowercased())
        if let port = parts.port { normalized += ":\(port)" }
        normalized += path
        return normalizeBaseUrl(normalized)
    }

    /// ntfy's DefaultDisallowedTopics, as `TopicLink.reservedNames` (app only; this file is also in the
    /// extensions). A test keeps the two equal.
    static let reservedTopics: Set<String> = [
        "docs", "static", "file", "app", "metrics", "account", "settings", "signup", "login", "v1"
    ]

    static func validTopic(_ topic: String) -> Bool {
        isValidTopicName(topic) && !reservedTopics.contains(topic)
    }

    /// The JSON carried by a `topic-v1` link, or nil when `action` is not one. Only the exact guide
    /// link on either hosted name qualifies, whatever server the carrying topic is on, as for ask-v2.
    static func payload(of action: Action) -> Data? {
        guard action.action == "view", let raw = action.url,
              let link = URLComponents(string: raw), link.scheme == "https",
              HostedServer.hosts.contains(link.host?.lowercased() ?? ""), link.port == nil || link.port == 443,
              link.user == nil, link.password == nil, link.query == nil,
              link.percentEncodedPath == AskSchema.guidePath,
              let fragment = link.percentEncodedFragment, fragment.hasPrefix(fragmentPrefix) else { return nil }
        return TopicEncryption.base64urlDecode(fragment.dropFirst(fragmentPrefix.count))
    }

    static func isCarrier(_ action: Action) -> Bool { payload(of: action) != nil }

    /// The first `topic-v1` link decides. Nil when there is none, or this build can't read it.
    static func detect(in actions: [Action]) -> (invite: TopicInvite, carrier: String)? {
        guard let carrier = actions.first(where: isCarrier), let data = payload(of: carrier),
              let invite = decode(json: data) else { return nil }
        return (invite, carrier.id)
    }

    /// A message that is an invitation this build can show: an invitation, never a question.
    static func isInvitation(_ actions: [Action]) -> Bool { detect(in: actions) != nil }

    /// The answer an older build's button publishes: an `http` action on an invitation whose body is
    /// `join` or `dismiss` and that tags its request `ans`.
    static func answerButton(_ action: Action, in actions: [Action]) -> TopicInviteAnswer? {
        guard action.action == "http", isInvitation(actions),
              let answer = TopicInviteAnswer(rawValue: (action.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()),
              let tags = action.headers?.first(where: { $0.key.lowercased() == "x-tags" || $0.key.lowercased() == "tags" })?.value,
              tags.split(separator: ",").contains(where: { $0.trimmingCharacters(in: .whitespaces) == ProtocolTag.answer }) else { return nil }
        return answer
    }
}

/// What the person did with an invitation. Published on the carrying topic as `re-<sequence>,ans`
/// with this as the body (priority 1), the same shape as a typed answer, so every notif build since
/// 1.27 takes it in without a row of its own and the person's other devices learn of it.
enum TopicInviteAnswer: String, Equatable {
    case join, dismiss

    static let priority = 1

    static func tags(sequence: String) -> String { ProtocolTag.reply(to: sequence) + "," + ProtocolTag.answer }

    /// An answer seen on the topic, as the intake labels it (`AnswerMessage.readable`).
    init?(seenLabel: String) {
        self.init(rawValue: seenLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
}

/// Where an invitation stands on this device.
enum TopicInviteStatus: Equatable {
    case pending
    case joining
    /// Subscribed here (by this invitation or before it).
    case joined
    /// Dismissed on this device.
    case dismissed
    /// Another device answered Join; this one joins on a tap.
    case joinedElsewhere
    /// Another device answered Dismiss. The card stays, with Join, and the invitation still counts as
    /// open here: on a plain topic anyone who can publish could have sent that answer.
    case dismissedElsewhere

    /// Join is offered (Join, Join anyway, Join here).
    var joinable: Bool { self != .joined && self != .joining }
    /// Listed under Invitations atop Topics.
    var listed: Bool { self == .pending || self == .joining || self == .joinedElsewhere }
}

/// What another device's answer means here (topic-v1 sync rules). An answer on the carrying topic is
/// only as trustworthy as that topic: on a plain one anyone who knows its name can publish
/// `re-<seq>,ans` with `join`, so an answer subscribes this device on its own only when it is
/// authenticated, read from inside the topic's end-to-end ciphertext (`AgentAck.SeenAnswer.verified`,
/// the check encrypted ask answers get). A signed-in account syncs its topics itself; that is the
/// other way an invitation joins every device. Anything else changes only the card.
enum TopicInviteSync {
    /// - Parameters:
    ///   - answer: the person's answer seen on the carrying topic, if any.
    ///   - authenticated: that answer came from inside the topic's ciphertext.
    ///   - held: this device holds the invitation the answer names (a row on the carrying topic).
    ///   - carrierServer: the carrying topic's server, as stored.
    /// - Returns: true when this device should try to join without a tap (it still needs access).
    static func joinsBySync(answer: TopicInviteAnswer?, authenticated: Bool, held: Bool, invite: TopicInvite,
                            carrierServer: String, subscribed: Bool, dismissedHere: Bool) -> Bool {
        guard held, answer == .join, authenticated, !subscribed, !dismissedHere else { return false }
        // Another server always takes a tap on each device.
        return invite.serverKey == TopicInvite.serverKey(carrierServer)
    }

    static func status(answer: TopicInviteAnswer?, subscribed: Bool, joining: Bool, dismissedHere: Bool) -> TopicInviteStatus {
        if subscribed { return .joined }
        if joining { return .joining }
        if dismissedHere { return .dismissed }
        switch answer {
        case .join: return .joinedElsewhere
        case .dismiss: return .dismissedElsewhere
        case nil: return .pending
        }
    }
}

/// Invitations dismissed on this install, per server and topic, and the synced answers already acted
/// on. In the app group's defaults so the extension can deliver a re-invite of a dismissed topic quietly.
final class TopicInviteMemory {
    static let shared = TopicInviteMemory(defaults: UserDefaults(suiteName: Config.appGroupId) ?? .standard)
    static let defaultsKey = "topicInvites.v1"
    /// Old entries drop out past this many.
    static let limit = 500

    struct State: Codable, Equatable {
        /// `TopicInvite.memoryKey` to when it was dismissed.
        var dismissed: [String: Date] = [:]
        /// Answer message ids already acted on (a synced join tried once, not on every change).
        var handled: [String: Date] = [:]
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) { self.defaults = defaults }

    var state: State {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode(State.self, from: data) else { return State() }
        return decoded
    }

    private func mutate(_ change: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var next = state
        change(&next)
        for keyPath in [\State.dismissed, \State.handled] where next[keyPath: keyPath].count > Self.limit {
            let kept = next[keyPath: keyPath].sorted { $0.value > $1.value }.prefix(Self.limit)
            next[keyPath: keyPath] = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(next) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    func isDismissed(_ invite: TopicInvite) -> Bool { state.dismissed[invite.memoryKey] != nil }

    func dismiss(_ invite: TopicInvite, at date: Date = Date()) { mutate { $0.dismissed[invite.memoryKey] = date } }

    /// Join, or Join anyway on a dismissed one: it no longer counts as dismissed.
    func forget(_ invite: TopicInvite) { mutate { $0.dismissed[invite.memoryKey] = nil } }

    func isHandled(answerId: String) -> Bool { state.handled[answerId] != nil }

    func markHandled(answerId: String, at date: Date = Date()) { mutate { $0.handled[answerId] = date } }
}
