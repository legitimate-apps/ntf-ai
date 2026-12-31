// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CryptoKit
import Combine

/// Three public hosts, one stored server identity. This deliberately does not rename FCM bindings,
/// Keychain entries, topic encryption salts or existing subscriptions.
enum HostedServer {
    static let canonicalBaseURL = "https://ntfy-me.com"
    static let publicBaseURL = "https://ntf-ai.app"
    static let hosts: Set<String> = ["ntfy-me.com", "ntf-ai.app", "notif.page"]
    /// The names that are stored and called as `canonicalBaseURL`. notif.page since 1.51; before that the app took it for
    /// somebody's own server, so don't show it to people until most have 1.51.
    private static let aliases: Set<String> = ["ntf-ai.app", "notif.page"]

    private static func hostedOrigin(_ parts: URLComponents) -> Bool {
        guard let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host?.lowercased(), hosts.contains(host),
              parts.user == nil, parts.password == nil else { return false }
        return parts.port == nil || parts.port == (scheme == "https" ? 443 : 80)
    }

    /// Only the newer hosts are rewritten at ingress. Previously stored legacy spellings are not moved.
    static func canonicalBaseURL(_ value: String) -> String {
        let candidate = aliases.contains(value.lowercased()) ? "https://" + value : value
        guard let parts = URLComponents(string: candidate), hostedOrigin(parts),
              aliases.contains(parts.host?.lowercased() ?? ""), parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil else { return value }
        return canonicalBaseURL
    }

    /// An agent's HTTP/reply action may include a topic path and query. Preserve those bytes while
    /// routing the new alias through the proven server, without rewriting unrelated origins.
    static func requestURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              hostedOrigin(parts), aliases.contains(parts.host?.lowercased() ?? "") else { return url }
        parts.scheme = "https"; parts.host = "ntfy-me.com"; parts.port = nil
        return parts.url ?? url
    }

    /// The app's own server under any of its names (and their www forms), by any scheme or port: every
    /// "is this our server" decision that reads a host rather than comparing `normalizeBaseUrl`s.
    static func isOwnHost(_ value: String) -> Bool {
        guard let host = URLComponents(string: value)?.host?.lowercased() else { return false }
        return hosts.contains(host) || hosts.contains(where: { "www." + $0 == host })
    }

    /// Presentation and generated links change independently of network/persistence identity.
    static func publicURL(_ value: String) -> String {
        guard var parts = URLComponents(string: value), hostedOrigin(parts) else { return value }
        parts.scheme = "https"; parts.host = "ntf-ai.app"; parts.port = nil
        return parts.string ?? value
    }
}

/// iOS blocks connections to a server on the local network until the user allows Local Network
/// access, and the refused request fails as "The Internet connection appears to be offline."
/// For such a server, say what to do instead of reporting a false offline state.
enum LocalNetworkHint {
    static func isLocalHost(_ baseUrl: String) -> Bool {
        guard let host = URLComponents(string: baseUrl)?.host?.lowercased(), !host.isEmpty else { return false }
        if host == "localhost" { return false }
        if !host.contains(".") && !host.contains(":") { return true }
        for suffix in [".local", ".lan", ".home", ".home.arpa", ".internal"] where host.hasSuffix(suffix) { return true }
        let octets = host.split(separator: ".").compactMap { UInt8($0) }
        if octets.count == 4 && host.split(separator: ".").count == 4 {
            switch (octets[0], octets[1]) {
            case (10, _), (192, 168), (169, 254): return true
            case (172, let b) where (16...31).contains(b): return true
            default: return false
            }
        }
        let v6 = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return v6.contains(":") && (v6.hasPrefix("fe80:") || v6.hasPrefix("fc") || v6.hasPrefix("fd"))
    }

    static func message(for error: Error, baseUrl: String) -> String? {
        guard (error as? URLError)?.code == .notConnectedToInternet, isLocalHost(baseUrl) else { return nil }
        return String(localized: "notif couldn't reach this server on your local network. Allow local network access when asked, or turn on Local Network in Settings > notif, then try again.")
    }
}

func topicUrl(baseUrl: String, topic: String) -> String {
    return "\(normalizeBaseUrl(baseUrl))/\(topic)"
}

func topicShortUrl(baseUrl: String, topic: String) -> String {
    return shortUrl(url: topicUrl(baseUrl: baseUrl, topic: topic))
}

func topicAuthUrl(baseUrl: String, topic: String) -> String {
    return "\(normalizeBaseUrl(baseUrl))/\(topic)/auth"
}

/// Every spelling of ntfy.sh that reaches the same API: http or https, `www.`, any case, the
/// default port, a trailing slash. ntfy.sh names its topics under exactly `https://ntfy.sh`, and
/// that is the address the bridge hashes for a wake-up.
enum NtfyShAddress {
    static let canonical = "https://ntfy.sh"

    /// `https://ntfy.sh` for any spelling of it, nil for anything else (including a path under it).
    static func canonicalize(_ baseUrl: String) -> String? {
        var value = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        if ["ntfy.sh", "www.ntfy.sh"].contains(value.lowercased()) { return canonical }
        guard let parts = URLComponents(string: value), let scheme = parts.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), host == "ntfy.sh" || host == "www.ntfy.sh",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty, parts.port == nil || parts.port == (scheme == "https" ? 443 : 80) else { return nil }
        return canonical
    }

    static func isNtfySh(_ baseUrl: String) -> Bool { canonicalize(baseUrl) != nil }

    /// For new subscriptions (Add sheet, links, managed configuration): store ntfy.sh as
    /// `https://ntfy.sh`, anything else as typed.
    static func ingress(_ baseUrl: String) -> String { canonicalize(baseUrl) ?? baseUrl }

    /// A request URL on any ntfy.sh alias, moved to `https://ntfy.sh` with its path and query kept.
    /// Rows saved as `http://ntfy.sh` or `www.ntfy.sh` keep their stored spelling (and with it
    /// their notifications, read state, cursor, mute, sound and encryption keys); only the
    /// transport changes, as `HostedServer.requestURL` does for the app's own alias.
    static func transportURL(_ url: URL) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host?.lowercased(), host == "ntfy.sh" || host == "www.ntfy.sh",
              parts.user == nil, parts.password == nil,
              parts.port == nil || parts.port == (scheme == "https" ? 443 : 80) else { return url }
        guard scheme != "https" || parts.host != "ntfy.sh" || parts.port != nil else { return url }
        parts.scheme = "https"; parts.host = "ntfy.sh"; parts.port = nil
        return parts.url ?? url
    }
}

/// The address a server hashes when it forwards a wake-up for one of its topics. Stored rows keep
/// their spelling; only this identity is canonical, so a row saved as `http://ntfy.sh` binds the
/// same FCM topic the bridge wakes.
func pushIdentityBaseUrl(_ baseUrl: String) -> String {
    NtfyShAddress.canonicalize(baseUrl) ?? normalizeBaseUrl(baseUrl)
}

/// The hash 1.29 and earlier bound, from the stored spelling. Only for tearing those names down.
func legacyTopicHash(baseUrl: String, topic: String) -> String {
    let digest = SHA256.hash(data: Data(topicUrl(baseUrl: normalizeBaseUrl(baseUrl), topic: topic).utf8))
    return digest.compactMap { String(format: "%02x", $0) }.joined()
}

func topicHash(baseUrl: String, topic: String) -> String {
    let data = Data(topicUrl(baseUrl: pushIdentityBaseUrl(baseUrl), topic: topic).utf8)
    let digest = SHA256.hash(data: data)
    return digest.compactMap { String(format: "%02x", $0)}.joined()
}

func firebaseTopic(baseUrl: String, topic: String) -> String {
    return normalizeBaseUrl(baseUrl) == normalizeBaseUrl(Config.appBaseUrl)
        ? topic
        : topicHash(baseUrl: baseUrl, topic: topic)
}

func normalizeBaseUrl(_ baseUrl: String) -> String {
    var normalized = baseUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    while normalized.hasSuffix("/") {
        normalized.removeLast()
    }
    return HostedServer.canonicalBaseURL(normalized)
}

func shortUrl(url: String) -> String {
    return HostedServer.publicURL(url)
        .replacingOccurrences(of: "http://", with: "")
        .replacingOccurrences(of: "https://", with: "")
}

func formatBytes(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    return formatter.string(fromByteCount: bytes)
}

func parseAllTags(_ tags: String?) -> [String] {
    return (tags?.components(separatedBy: ",") ?? [])
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
}

func parseEmojiTags(_ tags: String?) -> [String] {
    return parseEmojiTags(parseAllTags(tags))
}

func parseEmojiTags(_ tags: [String]?) -> [String] {
    guard let tags = tags else { return [] }
    var emojiTags: [String] = []
    for tag in tags where !ProtocolTag.isHidden(tag) {
        if let emoji = EmojiManager.shared.getEmojiByAlias(alias: tag) {
            emojiTags.append(emoji.getUnicode())
        }
    }
    return emojiTags
}

func parseNonEmojiTags(_ tags: String?) -> [String] {
    return parseAllTags(tags)
        .filter { !ProtocolTag.isHidden($0) && EmojiManager.shared.getEmojiByAlias(alias: $0) == nil }
}

/// A link the app opens for a message: its click URL or a `view` action's URL. A tap opens it with
/// no further question, so only the web and the system's mail, phone and message composers qualify;
/// any other scheme (`shortcuts://`, `file:`, another app's deep link) is refused, so a message
/// can't launch an arbitrary app or action by being tapped.
enum ClickURL {
    static let schemes: Set<String> = ["http", "https", "mailto", "tel", "sms"]

    static func url(from click: String?) -> URL? {
        guard let click = click?.trimmingCharacters(in: .whitespacesAndNewlines), !click.isEmpty,
              let url = URL(string: click), let scheme = url.scheme?.lowercased(), schemes.contains(scheme) else { return nil }
        if scheme == "http" || scheme == "https" { return url.host?.isEmpty == false ? url : nil }
        return url
    }

    /// A `view` action whose URL the app would open; any other kind of action passes.
    static func allows(_ action: Action) -> Bool { action.action != "view" || url(from: action.url) != nil }
}

/// From 1.45, a link a person taps on a message's button or row (a `view` action, the click URL):
/// what `ClickURL` allows opens as before; another app's link (`homeassistant://`, `ssh://`) opens
/// only after the person says yes (`AppLinkPrompter`), or at once when they chose "Always" for its
/// scheme on this topic. Links that run code, read files or change settings never open. Markdown
/// links in the message text, and anything that opens without a tap, stay on `ClickURL`.
enum AppLink {
    enum Decision: Equatable {
        case open(URL)
        case ask(URL)
        case refuse
    }

    /// Never opened, asked or not: scripts, local files and data, the Settings app, and links that install an app.
    private static let refusedSchemes: Set<String> = ["file", "javascript", "data", "blob", "about", "vbscript", "app-settings"]
    /// Apple's own links that only open the App Store or TestFlight.
    private static let storeSchemes: Set<String> = ["itms", "itmss", "itms-apps", "itms-appss", "itms-beta"]

    /// The kind of link that never opens (`file`, `itms`, `prefs`), nil for any other. Install links and Settings links
    /// are matched by their family: App Review rejected 1.48 (2.5.2) for naming the install scheme, even to refuse it.
    static func refusedKind(_ scheme: String?) -> String? {
        guard let scheme = scheme?.lowercased() else { return nil }
        if refusedSchemes.contains(scheme) { return scheme }
        if scheme.hasPrefix("itms"), !storeSchemes.contains(scheme) { return "itms" }
        return scheme == "prefs" || scheme.hasSuffix("-prefs") ? "prefs" : nil
    }

    /// These run whatever shortcut the link names, so they are asked every time.
    static let askedEveryTime: Set<String> = ["shortcuts", "workflow"]

    /// The schemes this app registers (read from the app's Info.plist, also from inside an extension).
    static let ownSchemes: Set<String> = {
        var bundle = Bundle.main
        if bundle.bundleURL.pathExtension == "appex",
           let app = Bundle(url: bundle.bundleURL.deletingLastPathComponent().deletingLastPathComponent()) {
            bundle = app
        }
        let types = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        return Set(types.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }.map { $0.lowercased() })
    }()

    /// - Parameter always: lowercased schemes the person chose to open without asking on this topic.
    static func decide(_ raw: String?, always: Set<String> = []) -> Decision {
        if let url = ClickURL.url(from: raw) { return .open(url) }
        guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
              !text.unicodeScalars.contains(where: isHidden),
              let colon = text.firstIndex(of: ":") else { return .refuse }
        let scheme = text[..<colon].lowercased()
        guard isScheme(scheme), refusedKind(scheme) == nil, !ownSchemes.contains(scheme),
              // A web link ClickURL refused (no host) stays refused.
              scheme != "http", scheme != "https",
              // Something after the scheme: `app:` and `app://` name no place.
              !text[text.index(after: colon)...].drop(while: { $0 == "/" }).isEmpty,
              let url = URL(string: text), url.scheme?.lowercased() == scheme else { return .refuse }
        return always.contains(scheme) && canRemember(url) ? .open(url) : .ask(url)
    }

    /// False for links that run a shortcut: those are asked every time.
    static func canRemember(_ url: URL) -> Bool { !askedEveryTime.contains(url.scheme?.lowercased() ?? "") }

    /// A `view` action gets a button when its link can open, asked or not; any other kind passes.
    static func offers(_ action: Action) -> Bool { action.action != "view" || decide(action.url) != .refuse }

    /// From 1.46: why a link never opens. `scheme`: the kind of link (`file`, `prefs`), from the fixed
    /// lists above, never the sender's own text. `broken`: no link, or one that can't be read.
    enum Refusal: Equatable {
        case scheme(String)
        case broken
    }

    static func refusal(_ raw: String?) -> Refusal? {
        guard decide(raw) == .refuse else { return nil }
        let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let scheme = text.prefix { $0 != ":" }.lowercased()
        guard text.contains(":"), let kind = refusedKind(scheme) ?? (ownSchemes.contains(scheme) ? scheme : nil) else { return .broken }
        return .scheme(kind)
    }

    /// A sender's short text (a button's label) as it can sit inside one of the app's own sentences: on
    /// one line, no control, bidi or invisible characters, no pile of combining marks, at most `limit` characters.
    static func plainLabel(_ raw: String, limit: Int = 40) -> String {
        var kept = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars.prefix(limit * 20) {
            if scalar.properties.isWhitespace {
                if let last = kept.last, last != " " { kept.append(" ") }
            } else if !isHidden(scalar) || (["\u{FE0F}", "\u{200D}"].contains(scalar) && kept.last.map(isEmojiPart) == true) {
                kept.append(scalar)
            }
        }
        let text = String(kept).trimmingCharacters(in: .whitespaces)
        let cut = text.count > limit ? text.prefix(limit - 1).trimmingCharacters(in: .whitespaces) + "…" : text
        return String(cut.map { String(String.UnicodeScalarView($0.unicodeScalars.prefix(8))) }.joined())
    }

    /// Whether the selector or joiner after this scalar is part of an emoji ("⚙️", "🧑‍💻"), not hidden text.
    private static func isEmojiPart(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "\u{FE0F}" || (scalar.properties.isEmoji && !scalar.isASCII)
    }

    /// The link to offer for a message's click URL, asked or not.
    static func target(_ raw: String?) -> URL? {
        switch decide(raw) {
        case .open(let url), .ask(let url): return url
        case .refuse: return nil
        }
    }

    /// The link as the prompt shows it: whole up to `limit` characters, else cut in the middle, so
    /// both the app it opens and where it ends are visible.
    static func displayed(_ link: String, limit: Int = 200) -> String {
        guard link.count > limit, limit > 1 else { return link }
        let head = (limit - 1) / 2 + (limit - 1) % 2, tail = (limit - 1) / 2
        return String(link.prefix(head)) + "…" + String(link.suffix(tail))
    }

    /// RFC 3986: a letter, then letters, digits, `+`, `-` or `.`; ASCII only.
    private static func isScheme(_ s: String) -> Bool {
        guard let first = s.unicodeScalars.first, first.isASCII, first.properties.isAlphabetic else { return false }
        return s.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0) || "+-.".unicodeScalars.contains($0)) }
    }

    /// Control, format (bidi overrides and isolates, zero-width), separator and space characters, which could
    /// make a link read as something else or hide part of it.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .spaceSeparator, .privateUse, .surrogate, .unassigned: return true
        default: return scalar.properties.isWhitespace || scalar.properties.isDefaultIgnorableCodePoint
        }
    }
}

/// From 1.45, the schemes a person chose to open without asking, per topic (server and topic) and on
/// this device only. A topic's entry goes when the topic is removed (`Store.delete(subscription:)`).
final class AppLinkMemory: ObservableObject {
    static let shared = AppLinkMemory()
    static let key = "appLinkAlways.v1"

    let defaults: UserDefaults
    @Published private(set) var revision = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    static func topicKey(baseUrl: String, topic: String) -> String {
        topicUrl(baseUrl: pushIdentityBaseUrl(baseUrl), topic: topic)
    }

    private var all: [String: [String]] { defaults.dictionary(forKey: Self.key) as? [String: [String]] ?? [:] }

    func schemes(baseUrl: String?, topic: String?) -> Set<String> {
        guard let baseUrl, let topic, !topic.isEmpty else { return [] }
        return Set(all[Self.topicKey(baseUrl: baseUrl, topic: topic)] ?? [])
    }

    /// Remembers the link's scheme for this topic; refused for shortcuts and for links that never open.
    @discardableResult
    func remember(_ url: URL, baseUrl: String?, topic: String?) -> Bool {
        guard let baseUrl, let topic, !topic.isEmpty, AppLink.canRemember(url),
              let scheme = url.scheme?.lowercased(), AppLink.decide(url.absoluteString) == .ask(url) else { return false }
        update(baseUrl: baseUrl, topic: topic) { $0.insert(scheme) }
        return true
    }

    func forget(scheme: String, baseUrl: String?, topic: String?) {
        guard let baseUrl, let topic else { return }
        update(baseUrl: baseUrl, topic: topic) { $0.remove(scheme.lowercased()) }
    }

    func forgetTopic(baseUrl: String?, topic: String?) {
        guard let baseUrl, let topic else { return }
        update(baseUrl: baseUrl, topic: topic) { $0.removeAll() }
    }

    private func update(baseUrl: String, topic: String, _ change: (inout Set<String>) -> Void) {
        var entries = all
        let key = Self.topicKey(baseUrl: baseUrl, topic: topic)
        var schemes = Set(entries[key] ?? [])
        let before = schemes
        change(&schemes)
        guard schemes != before else { return }
        entries[key] = schemes.isEmpty ? nil : schemes.sorted()
        if entries.isEmpty { defaults.removeObject(forKey: Self.key) } else { defaults.set(entries, forKey: Self.key) }
        if Thread.isMainThread { revision += 1 } else { DispatchQueue.main.async { self.revision += 1 } }
    }
}

/// Tags the agent protocol passes between `ntf` and the app. They steer behaviour and are never
/// shown, as chips or emoji. `agent` is not one of them: it says who wrote the message, so it shows.
enum ProtocolTag {
    /// On a question: the agent takes no written answer, so the page offers no reply field.
    static let noReply = "no-reply"
    /// On a written answer: `re-<sequence>` names the question it answers, so two open questions
    /// on one topic stay apart. A message carrying it is the person's own reply.
    static let replyPrefix = "re-"

    static func reply(to sequence: String) -> String { replyPrefix + sequence }

    static func isReply(_ tag: String) -> Bool {
        tag.lowercased().hasPrefix(replyPrefix) && tag.count > replyPrefix.count
    }

    static func isNoReply(_ tag: String) -> Bool { tag.lowercased() == noReply }

    /// On a written answer from 1.27 on: the body is a structured answer to a typed question
    /// (agent protocol v2, SPEC 2), sent with `re-<sequence>`.
    static let answer = "ans"

    static func isAnswer(_ tag: String) -> Bool { tag.lowercased() == answer }

    /// `@name` on an agent's message names the agent (SPEC 6); shown as the sender, not a tag.
    /// Only a tag that names an agent is hidden; any other `@` tag stays a chip, as before 1.27.
    static func isIdentity(_ tag: String) -> Bool { AgentIdentity.name(tags: [tag]) != nil }

    /// From 1.33, on an agent's question: `exp-<unix seconds>`, the moment its answers stop counting
    /// (`AgentDeadline`). Plain buttons carry it, so a question with no ask-v2 schema (the vault's
    /// Approve) still expires on every device, even one that missed the agent's follow-up.
    static let deadlinePrefix = "exp-"
    /// From 1.33, on an update of a question on its own sequence: `rem-<n>`, the agent's nth
    /// reminder, which may alert under the reminder rules (SPEC 7).
    static let reminderPrefix = "rem-"
    /// From 1.33, on the receipt the app publishes when the person clears a question from Waiting on
    /// you (`DismissReceipt`), beside `re-<sequence>`.
    static let dismissed = "dis"

    static func isDismissed(_ tag: String) -> Bool { tag.lowercased() == dismissed }

    /// From 1.42, on an agent's message: it wants to know the message reached this person's devices
    /// (`DeliveryConfirmation`), which answer with `dlv` beside `re-<sequence>`.
    static let receiptRequest = "rcpt"
    static let delivered = "dlv"

    static func isReceiptRequest(_ tag: String) -> Bool { tag.lowercased() == receiptRequest }
    static func isDelivered(_ tag: String) -> Bool { tag.lowercased() == delivered }

    /// The whole number after `prefix`, digits only: `exp-1795100300` is 1795100300.
    static func number(_ tag: String, prefix: String) -> Int64? {
        let lowered = tag.lowercased()
        guard lowered.hasPrefix(prefix) else { return nil }
        let digits = lowered.dropFirst(prefix.count)
        guard !digits.isEmpty, digits.count <= 12, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int64(digits)
    }

    static func isDeadline(_ tag: String) -> Bool { number(tag, prefix: deadlinePrefix) != nil }
    static func isReminder(_ tag: String) -> Bool { number(tag, prefix: reminderPrefix) != nil }

    /// On every message an agent sends. As a chip it says nothing the page doesn't, so it isn't shown.
    static let agent = "agent"

    static func isHidden(_ tag: String) -> Bool {
        tag.lowercased() == agent || isNoReply(tag) || isReply(tag) || AgentAck.isAck(tag) || isAnswer(tag) || isIdentity(tag)
            || isDeadline(tag) || isReminder(tag) || isDismissed(tag) || isReceiptRequest(tag) || isDelivered(tag)
    }
}

/// The receipt the app publishes, from 1.33, when the person clears a question from Waiting on you
/// (one at a time or with Clear all): a message on the question's topic tagged `agent,dis,re-<sequence>`,
/// priority 1, body "Dismissed in notif". The agent sees the question was dismissed rather than
/// answered, and every other device of the person's drops it from Waiting too. It is never an answer.
/// `agent` keeps ntf 0.5 and older, which take any untagged or `re-<id>` message as a written answer,
/// from reading it as one. A stock ntfy client shows it as one quiet line.
enum DismissReceipt {
    static let body = "Dismissed in notif"
    static let priority = 1

    static func tags(sequence: String) -> [String] {
        ["agent", ProtocolTag.dismissed, ProtocolTag.reply(to: sequence)]
    }

    /// The question's sequence a dismissal names: its `re-<sequence>` tag, only beside `dis`.
    static func dismissedSequence(tags: [String]?) -> String? {
        guard let tags, tags.contains(where: ProtocolTag.isDismissed) else { return nil }
        return AnswerMessage.replySequence(tags: tags)
    }

    static func isReceipt(_ userInfo: [AnyHashable: Any]) -> Bool {
        dismissedSequence(tags: (userInfo["tags"] as? String ?? "").components(separatedBy: ",")) != nil
    }
}

/// The agent's confirmation that it got the person's answer (ACK-SPEC, build 48): a message on the
/// question's sequence tagged `agent,ack`, its body an optional short note. It never replaces the
/// question: the app keeps the question, records the ack beside it, and shows a receipt. The newest
/// ack on a sequence wins. It never alerts, whatever priority it was sent at.
///
/// An agent that stopped waiting (a timeout) still sends the full settle of ntf 0.1/0.2: the question
/// again, without buttons, with one line appended. Every app version reads that as resolved, so the
/// quieter outcome needs no second tag. `settle(body:tags:hasActions:)` reads those lines.
enum AgentAck {
    static let tag = "ack"
    /// What ntf sends when there is no note; stock ntfy clients show the body as it is.
    static let defaultBody = "\u{2713} Got it"
    /// Settings, "Show agent confirmations". Default on. In the app group, so the extension reads it.
    static let showKey = "showAgentConfirmations"

    static var defaults: UserDefaults { UserDefaults(suiteName: Config.appGroupId) ?? .standard }

    static func isAck(_ tag: String) -> Bool { tag.lowercased() == Self.tag }
    static func isAck(tags: [String]?) -> Bool { tags?.contains(where: isAck) == true }

    static func showsConfirmations(_ defaults: UserDefaults = AgentAck.defaults) -> Bool {
        defaults.object(forKey: showKey) as? Bool ?? true
    }

    /// The body without a leading check, lower-cased: "\u{2713} Got: Lock" is "got: lock".
    private static func bare(_ body: String?) -> String {
        var text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = text.first, "\u{2713}\u{2714}\u{2705}".contains(first) { text.removeFirst() }
        return text.trimmingCharacters(in: .whitespaces)
    }

    /// A body an agent sends when it has nothing to add: "\u{2713} Got it", "\u{2713} Got your reply" or
    /// "\u{2713} Got: Lock" (what `ntf ask` sends). These are never shown as a note.
    static func isDefaultBody(_ body: String?) -> Bool {
        let text = bare(body).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".!"))
        return text.isEmpty || text == "got it" || text == "got your reply" || text.hasPrefix("got: ")
    }

    /// The note under "Agent got it", or nil for a default body.
    static func note(fromBody body: String?) -> String? {
        isDefaultBody(body) ? nil : body?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The answer an ack names ("\u{2713} Got: Lock" is "Lock"), for a question answered on another device.
    static func answer(fromBody body: String?) -> String? {
        let text = bare(body)
        guard text.lowercased().hasPrefix("got: ") else { return nil }
        let label = text.dropFirst(5).trimmingCharacters(in: .whitespaces)
        return label.isEmpty ? nil : label
    }

    struct Record: Codable, Equatable {
        /// The ack's own message id and time.
        var id: String
        var time: Int64
        var note: String?
        var answer: String?
        /// The id of the question version it confirms: a new question on the sequence waits again.
        var version: String
        /// `ntf withdraw` took the question back (a `message_delete` on its sequence, SPEC 7) rather
        /// than confirm it: kept with the acks so the app and the extension share it.
        var withdrawn: Bool? = nil
    }

    /// A person's answer to a question, seen on its topic (a message tagged `ans` and `re-<sequence>`):
    /// the answer in words, never the raw body, so a form reads "Branch: main · Replicas: 2".
    struct SeenAnswer: Codable, Equatable {
        /// The answer message's own id and time.
        var id: String
        var time: Int64
        /// The answer in words.
        var label: String
        /// Written text or a form: the page says "You replied" and shows `label` under it.
        var written: Bool
        /// The id of the question version it answers.
        var version: String
        /// Read from an end-to-end encrypted message, so it came from someone with the topic's
        /// password. Only such an answer silences the question's banner and reminders: on a plain
        /// topic any writer could have sent it.
        var verified: Bool? = nil
    }

    /// From 1.33: the person cleared the question from Waiting on you, on this device or another one
    /// (a `DismissReceipt` seen on its topic). The question leaves Waiting; its buttons stay.
    struct SeenDismissal: Codable, Equatable {
        /// The receipt's own message id and time.
        var id: String
        var time: Int64
        /// The id of the question version dismissed: a new question on the sequence waits again.
        var version: String
    }

    enum Outcome: Equatable {
        /// The agent got the answer; the label when the line names it.
        case got(String?)
        /// No answer came, or the agent stopped waiting.
        case movedOn
    }

    struct Settle: Equatable {
        /// The question as it was, without the appended line.
        var question: String
        var outcome: Outcome
    }

    /// A full settle (ntf 0.1/0.2): the question's text, a blank line, and one of "\u{2713} Agent got: X",
    /// "\u{2713} Agent got your reply", "No answer in 10 min; the agent moved on" or "The agent stopped
    /// waiting; no answer needed". Only on an agent message without buttons.
    static func settle(body: String?, tags: [String], hasActions: Bool) -> Settle? {
        guard !hasActions, tags.contains(where: { $0.lowercased() == "agent" }) else { return nil }
        let text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let question: String
        let line: String
        if let split = text.range(of: "\n\n", options: .backwards) {
            question = String(text[..<split.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            line = String(text[split.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            question = ""
            line = text
        }
        let outcome: Outcome
        if line.hasPrefix("\u{2713} Agent got: ") {
            let label = line.dropFirst("\u{2713} Agent got: ".count).trimmingCharacters(in: .whitespaces)
            outcome = .got(label.isEmpty ? nil : label)
        } else if line == "\u{2713} Agent got your reply" || line == "\u{2713} Agent got it" {
            outcome = .got(nil)
        } else if line.hasPrefix("No answer in "), line.hasSuffix("; the agent moved on") {
            outcome = .movedOn
        } else if line == "The agent stopped waiting; no answer needed" {
            outcome = .movedOn
        } else {
            return nil
        }
        return Settle(question: question, outcome: outcome)
    }
}

/// The acks received, shared between the app and its extension via an atomic `SharedStateFile`
/// guarded by `SharedFileLock` (migrating once from legacy UserDefaults). Keyed like `AnswerKey.id`:
/// server, topic and sequence. Reads use `SharedStateFile.loadCached()` so main-thread inbox
/// refreshes do not re-read or re-decode the file on every row lookup.
final class AckLog: ObservableObject {
    struct State: Codable {
        var records: [String: AgentAck.Record] = [:]
        var answers: [String: AgentAck.SeenAnswer] = [:]
        var dismissals: [String: AgentAck.SeenDismissal] = [:]

        var isEmpty: Bool { records.isEmpty && answers.isEmpty && dismissals.isEmpty }

        /// One entry per sequence: an entry for another question version replaces it only when it
        /// isn't older, so a late copy for a question the sequence has since moved past (a retry
        /// written by the other process, R3 B-2) never takes a newer question's place.
        static func isStale(_ time: Int64, against current: Int64, sameVersion: Bool) -> Bool {
            !sameVersion && current > time
        }

        /// Puts `value` under `key` and drops the oldest past `AckLog.limit`. A new key that would be
        /// the one dropped is not put at all, and false says nothing changed: another process's kept
        /// list can hold an entry older than the full file for a long time, and folding it in on
        /// every read and write must not re-sort, rewrite the file and post each time (R3b-4).
        static func insert<V>(_ value: V, forKey key: String, into entries: inout [String: V], time: (V) -> Int64) -> Bool {
            if entries[key] == nil, entries.count >= AckLog.limit,
               let oldest = entries.values.lazy.map(time).min(), time(value) <= oldest {
                return false
            }
            entries[key] = value
            if entries.count > AckLog.limit {
                for old in entries.sorted(by: { time($0.value) < time($1.value) }).prefix(entries.count - AckLog.limit) {
                    entries.removeValue(forKey: old.key)
                }
            }
            return true
        }

        /// Keeps the newest ack per question version. False when an ack as new or newer is already there.
        mutating func merge(_ record: AgentAck.Record, forKey key: String) -> Bool {
            if let current = records[key], current.version == record.version,
               current.time > record.time || current.id == record.id {
                return false
            }
            if let current = records[key], Self.isStale(record.time, against: current.time, sameVersion: current.version == record.version) {
                return false
            }
            return Self.insert(record, forKey: key, into: &records, time: \.time)
        }

        /// For one question version an answer read from an encrypted message outranks a plain one,
        /// which any topic writer can publish: a plain answer never replaces it, it always replaces a
        /// plain one. Between answers of the same standing the newest wins.
        mutating func merge(_ answer: AgentAck.SeenAnswer, forKey key: String) -> Bool {
            if let current = answers[key], current.version == answer.version, current.id == answer.id
                || ((current.verified == true) == (answer.verified == true) ? current.time > answer.time
                                                                              : current.verified == true) {
                return false
            }
            if let current = answers[key], Self.isStale(answer.time, against: current.time, sameVersion: current.version == answer.version) {
                return false
            }
            return Self.insert(answer, forKey: key, into: &answers, time: \.time)
        }

        /// Keeps the first dismissal per question version.
        mutating func merge(_ dismissal: AgentAck.SeenDismissal, forKey key: String) -> Bool {
            if let current = dismissals[key], current.version == dismissal.version
                || Self.isStale(dismissal.time, against: current.time, sameVersion: false) {
                return false
            }
            return Self.insert(dismissal, forKey: key, into: &dismissals, time: \.time)
        }

        /// Everything `other` holds, by the same rules. True when anything changed.
        mutating func absorb(_ other: State) -> Bool {
            var changed = false
            for (key, record) in other.records { changed = merge(record, forKey: key) || changed }
            for (key, answer) in other.answers { changed = merge(answer, forKey: key) || changed }
            for (key, dismissal) in other.dismissals { changed = merge(dismissal, forKey: key) || changed }
            return changed
        }
    }

    static let shared = AckLog(directory: SharedStateFile<State>.sharedDirectory,
                               legacyDefaults: AgentAck.defaults,
                               observesOtherProcesses: true)
    static let fileName = "agent-acks.v2.json"
    static let defaultsKey = "agentAcks.v1"
    /// Acks, answers and dismissals whose write to the shared file failed (lock held past its
    /// timeout, an unreadable file, a failed write). The Core Data save that found them has already
    /// committed and moved the poll cursor past them, so they are kept here, in the app group's
    /// defaults where a write doesn't fail, read with the file, and folded into it by the next write
    /// that succeeds (REVIEW-ROUND2 S-C). Dropping one would leave its question waiting for good.
    ///
    /// Each process keeps its own list under its own key (`retryKeyPrefix` + `retryOwner`) and is the
    /// only one to write or clear it: defaults have no cross-process read-modify-write, so a list
    /// the app and the extension both rewrote could lose one's entry to the other's write or clear
    /// (R3 B-3). Every process reads every list, and any successful write folds them all in.
    static let retryKeyPrefix = "agentAcks.retry.v2."
    /// The processes that write acks: the app and its extensions, by bundle id's last part.
    static let retryOwners = ["app", "ntfyNSE", "ntfyShare"]
    static let processRetryOwner: String = {
        guard Bundle.main.bundleURL.pathExtension == "appex" else { return "app" }
        return Bundle.main.bundleIdentifier?.split(separator: ".").last.map(String.init) ?? "extension"
    }()
    static let didChange = Foundation.Notification.Name("ntfy.ackLogDidChange")
    /// Posted across processes after every save. The extension records an ack that arrives by push,
    /// often before the app's own poll sees it (and the app then skips it as already seen), so
    /// without this an open page whose question is already read never learns of the ack.
    static let darwinName = "\(Config.appGroupId).agentAcks"
    /// Old acks drop out past this many; a question is out of Waiting after seven days anyway.
    static let limit = 500
    /// Process-wide lock for `defaults:` test instances so separate handles to the same suite serialize.
    private static let defaultsLock = NSRecursiveLock()

    /// Bumped on the main queue whenever an ack lands here, or the extension may have added one.
    @Published private(set) var revision = 0
    private let defaults: UserDefaults?
    private let file: SharedStateFile<State>?
    /// The retry list when there are no app-group defaults to keep it in (test instances).
    private var memoryRetry = State()
    /// Bumped on every change to `memoryRetry`, so a writer clears only the list it folded in.
    private var memoryRetryGeneration = 0
    private let retryLock = NSLock()
    /// This process's retry list key, and the lists already decoded (by their stored bytes).
    private let retryOwner: String
    private var retryDecoded: [String: (data: Data, state: State)] = [:]

    #if DEBUG
    var cacheDecodeCountForTesting: Int { file?.decodeCount ?? 0 }
    #endif

    init(directory: URL, legacyDefaults: UserDefaults? = nil, observesOtherProcesses: Bool = false,
         retryOwner: String = AckLog.processRetryOwner) {
        self.file = SharedStateFile<State>(name: Self.fileName, directory: directory)
        self.defaults = legacyDefaults
        self.retryOwner = retryOwner
        if observesOtherProcesses {
            installDarwinObserver()
        }
    }

    init(defaults: UserDefaults, observesOtherProcesses: Bool = false) {
        self.defaults = defaults
        self.file = nil
        self.retryOwner = Self.processRetryOwner
        if observesOtherProcesses {
            installDarwinObserver()
        }
    }

    private func installDarwinObserver() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let log = Unmanaged<AckLog>.fromOpaque(observer).takeUnretainedValue()
                log.file?.invalidateCache()
                log.changed()
            },
            Self.darwinName as CFString, nil, .deliverImmediately)
    }

    deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
    }

    /// Redraw what shows acks: one was saved here, or the extension may have saved one meanwhile.
    func changed() {
        DispatchQueue.main.async {
            self.shown = self.version
            self.revision &+= 1
            NotificationCenter.default.post(name: Self.didChange, object: nil)
        }
    }

    /// What the screens last drew from. Main queue only.
    private var shown: [AnyHashable?] = []
    /// The shared file's copy and every process's retry list.
    private var version: [AnyHashable?] {
        [file?.version] + Set(Self.retryOwners + [retryOwner]).sorted().map { AnyHashable(defaults?.data(forKey: Self.retryKeyPrefix + $0)) }
    }

    /// On a return to the app: the extension may have saved an ack whose signal never came. A redraw costs every
    /// card on screen, so only when there is something new to show.
    func refreshIfChanged() {
        DispatchQueue.main.async {
            if self.file == nil || self.shown != self.version { self.changed() }
        }
    }

    static func key(baseUrl: String, topic: String, sequence: String) -> String {
        "\(normalizeBaseUrl(baseUrl))|\(topic)|\(sequence)"
    }

    private func legacyState() -> State {
        guard let defaults else { return State() }
        var state = State()
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: AgentAck.Record].self, from: data) {
            state.records = decoded
        }
        if let data = defaults.data(forKey: Self.answersKey),
           let decoded = try? JSONDecoder().decode([String: AgentAck.SeenAnswer].self, from: data) {
            state.answers = decoded
        }
        if let data = defaults.data(forKey: Self.dismissalsKey),
           let decoded = try? JSONDecoder().decode([String: AgentAck.SeenDismissal].self, from: data) {
            state.dismissals = decoded
        }
        return state
    }

    private func clearLegacyDefaults() {
        defaults?.removeObject(forKey: Self.defaultsKey)
        defaults?.removeObject(forKey: Self.answersKey)
        defaults?.removeObject(forKey: Self.dismissalsKey)
    }

    private var ownRetryKey: String { Self.retryKeyPrefix + retryOwner }

    /// Decodes a stored list once per distinct bytes. Call with `retryLock` held.
    private func decodedRetry(_ key: String, _ data: Data) -> State {
        if let cached = retryDecoded[key], cached.data == data { return cached.state }
        let state = (try? JSONDecoder().decode(State.self, from: data)) ?? State()
        retryDecoded[key] = (data, state)
        return state
    }

    /// Every process's retry list, merged, and this process's own list with a token for it (its
    /// stored bytes, or the in-memory generation), so a writer clears only what it folded in.
    private func retryState() -> (all: State, own: State, token: Data?) {
        retryLock.lock(); defer { retryLock.unlock() }
        guard let defaults else {
            return (memoryRetry, memoryRetry, memoryRetry.isEmpty ? nil : withUnsafeBytes(of: memoryRetryGeneration) { Data($0) })
        }
        var all = State(), own = State(), token: Data?
        for owner in Set(Self.retryOwners + [retryOwner]) {
            let key = Self.retryKeyPrefix + owner
            guard let data = defaults.data(forKey: key) else { continue }
            let state = decodedRetry(key, data)
            _ = all.absorb(state)
            if owner == retryOwner { own = state; token = data }
        }
        return (all, own, token)
    }

    /// Adds to this process's own list; only this process writes it, under `retryLock`.
    private func storeRetry(_ mutate: (inout State) -> Bool) {
        retryLock.lock(); defer { retryLock.unlock() }
        guard let defaults else {
            if mutate(&memoryRetry) { memoryRetryGeneration += 1 }
            return
        }
        var state = defaults.data(forKey: ownRetryKey).map { decodedRetry(ownRetryKey, $0) } ?? State()
        guard mutate(&state), let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: ownRetryKey)
    }

    /// Clears this process's own list if nothing was added since `token` was read.
    private func clearRetry(ifStill token: Data?) {
        guard let token else { return }
        retryLock.lock(); defer { retryLock.unlock() }
        guard let defaults else {
            if withUnsafeBytes(of: memoryRetryGeneration, { Data($0) }) == token { memoryRetry = State() }
            return
        }
        if defaults.data(forKey: ownRetryKey) == token { defaults.removeObject(forKey: ownRetryKey) }
    }

    private func readState() -> State {
        if let file {
            var state: State
            switch file.loadCached() {
            case .value(let stored): state = stored
            case .missing: state = legacyState()
            case .unreadable: state = State()
            }
            let retry = retryState().all
            if !retry.isEmpty { _ = state.absorb(retry) }
            return state
        }
        Self.defaultsLock.lock()
        defer { Self.defaultsLock.unlock() }
        return legacyState()
    }

    /// One locked read-modify-write. True when something was written, false when nothing changed,
    /// nil when the shared file couldn't be written: the change is then kept in the retry list,
    /// so readers here and in the other process still see it.
    @discardableResult
    private func mutateState(_ mutate: (inout State) -> Bool) -> Bool? {
        let saved: Bool
        if let file {
            let retry = retryState()
            let outcome = file.update { stored -> (write: Bool, result: Bool) in
                let migrating = (stored == nil)
                var state = stored ?? self.legacyState()
                // Every process's kept entries; the merge rules keep a stale one out (R3 B-2).
                let folded = !retry.all.isEmpty && state.absorb(retry.all)
                let changed = mutate(&state) || folded
                guard changed else { return (false, false) }
                stored = state
                if migrating { self.clearLegacyDefaults() }
                return (true, true)
            }
            guard let outcome else {
                Log.e("AckLog", "Cannot write \(Self.fileName); keeping the change to retry on the next write")
                var kept = false
                storeRetry { state in
                    kept = mutate(&state)
                    return kept
                }
                if kept { notifyChanged() }
                return nil
            }
            clearRetry(ifStill: retry.token)
            saved = outcome
        } else {
            Self.defaultsLock.lock()
            var state = legacyState()
            let changed = mutate(&state)
            if changed, let defaults {
                if let data = try? JSONEncoder().encode(state.records) { defaults.set(data, forKey: Self.defaultsKey) }
                if let data = try? JSONEncoder().encode(state.answers) { defaults.set(data, forKey: Self.answersKey) }
                if let data = try? JSONEncoder().encode(state.dismissals) { defaults.set(data, forKey: Self.dismissalsKey) }
            }
            Self.defaultsLock.unlock()
            saved = changed
        }
        if saved { notifyChanged() }
        return saved
    }

    private func notifyChanged() {
        changed()
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName(Self.darwinName as CFString), nil, nil, true)
    }

    /// Everything one save found, in one locked write (REVIEW-ROUND2 S-A): true when written, false
    /// when there was nothing new, nil when it is kept in the retry list instead.
    @discardableResult
    func apply(records: [(key: String, record: AgentAck.Record)] = [],
               answers: [(key: String, answer: AgentAck.SeenAnswer)] = [],
               dismissals: [(key: String, dismissal: AgentAck.SeenDismissal)] = []) -> Bool? {
        guard !records.isEmpty || !answers.isEmpty || !dismissals.isEmpty else { return false }
        return mutateState { state in
            var changed = false
            for item in records { changed = state.merge(item.record, forKey: item.key) || changed }
            for item in answers { changed = state.merge(item.answer, forKey: item.key) || changed }
            for item in dismissals { changed = state.merge(item.dismissal, forKey: item.key) || changed }
            return changed
        }
    }

    /// True when an agent on this topic has confirmed an answer before (an ack, not a withdrawal):
    /// the agent there acks, so a missing one means something (`AnswerConfirmation`).
    func hasConfirmed(baseUrl: String, topic: String) -> Bool {
        let prefix = Self.key(baseUrl: baseUrl, topic: topic, sequence: "")
        return readState().records.contains { $0.key.hasPrefix(prefix) && $0.value.withdrawn != true }
    }

    /// The ack on this version of the question, if any.
    func record(forKey key: String, version: String?) -> AgentAck.Record? {
        guard let record = readState().records[key], version == nil || record.version == version else { return nil }
        return record
    }

    /// Keeps the newest ack per question version. False when an ack as new or newer is already there.
    @discardableResult
    func save(_ record: AgentAck.Record, forKey key: String) -> Bool {
        mutateState { $0.merge(record, forKey: key) } ?? false
    }

    /// Answers to a question seen on its topic (agent protocol v2, SPEC 2): a message tagged `ans`
    /// and `re-<sequence>`, sent from this device or another one. The store keeps no row for it;
    /// the question shows it instead. Kept beside the acks, so the app and the extension share it
    /// and the same redraw covers both.
    static let answersKey = "agentAnswers.v1"

    /// The answer seen for this version of the question, if any.
    func answer(forKey key: String, version: String?) -> AgentAck.SeenAnswer? {
        guard let answer = readState().answers[key], version == nil || answer.version == version else { return nil }
        return answer
    }

    /// Keeps the newest answer per question version. False when one as new or newer is already there.
    @discardableResult
    func saveAnswer(_ answer: AgentAck.SeenAnswer, forKey key: String) -> Bool {
        mutateState { $0.merge(answer, forKey: key) } ?? false
    }

    /// Dismissed receipts seen on a question's topic (`DismissReceipt`, from 1.33), from this device
    /// or another one. Like answers, the store keeps no row for them.
    static let dismissalsKey = "agentDismissals.v1"

    /// The dismissal seen for this version of the question, if any.
    func dismissal(forKey key: String, version: String?) -> AgentAck.SeenDismissal? {
        guard let dismissal = readState().dismissals[key], version == nil || dismissal.version == version else { return nil }
        return dismissal
    }

    /// Keeps the first dismissal per question version. False when this version is already dismissed.
    @discardableResult
    func saveDismissal(_ dismissal: AgentAck.SeenDismissal, forKey key: String) -> Bool {
        mutateState { $0.merge(dismissal, forKey: key) } ?? false
    }
}

/// Topic names ntfy accepts: letters, digits, dash and underscore, at most 64 characters.
func isValidTopicName(_ topic: String) -> Bool {
    topic.range(of: "^[-_A-Za-z0-9]{1,64}$", options: .regularExpression) != nil
}

/// The publish commands the app shows people to copy and run.
///
/// Every one carries the full URL, scheme included. The empty-topic screen used to show
/// `curl -d "hi" ntfy-me.com/<topic>`: without a scheme curl sends plain http, the server answers
/// 301, curl does not follow it for a POST body, and the message never arrives. A first-time user
/// copying the one example the app gives them then concludes the app does not work.
enum PublishCommand {
    /// What the server needs beyond the URL, as far as the copied command can carry it. Secrets are
    /// never put in the command: curl asks for the password, and header values are placeholders.
    struct Auth: Equatable {
        var username: String?
        var accessToken = false
        var headerNames: [String] = []

        static let none = Auth()
        var isEmpty: Bool { username == nil && !accessToken && headerNames.isEmpty }
    }

    /// Stands in for a custom header's value, which stays in the Keychain.
    static let headerValuePlaceholder = "<value>"

    static func publishUrl(baseUrl: String, topic: String) -> String {
        let url = HostedServer.publicURL(topicUrl(baseUrl: baseUrl, topic: topic))
        let lowered = url.lowercased()
        return lowered.hasPrefix("https://") || lowered.hasPrefix("http://") ? url : "https://\(url)"
    }

    static func simple(baseUrl: String, topic: String, auth: Auth = .none) -> String {
        command(["-d", "Hello from notif"], baseUrl: baseUrl, topic: topic, auth: auth)
    }

    /// An agent's first message, tagged `agent` as the agent guide teaches, so written replies
    /// (untagged) can be told apart from it.
    static func agentSend(baseUrl: String, topic: String, auth: Auth = .none) -> String {
        command(["-H", "Tags: agent", "-d", "Build finished"], baseUrl: baseUrl, topic: topic, auth: auth)
    }

    /// POSIX single-quoting: everything between single quotes is literal, so `&`, `$`, `;`, spaces
    /// or `!` in a custom server's base path reach curl as one argument. A single quote inside is
    /// closed, escaped and reopened. A self-hosted base URL like `https://example.com/ntfy&prod`
    /// otherwise backgrounds a truncated curl and runs `prod/<topic>` as a command.
    static func shellQuoted(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func command(_ options: [String], baseUrl: String, topic: String, auth: Auth) -> String {
        var parts = ["curl"]
        if let username = auth.username {
            // `--user name` without a password makes curl prompt for it, so it never lands in a
            // clipboard, shell history or a screenshot.
            parts += ["--user", shellQuoted(username)]
        }
        if auth.accessToken {
            parts += ["-H", shellQuoted("Authorization: Bearer <token>")]
        }
        for name in auth.headerNames {
            parts += ["-H", shellQuoted("\(name): \(headerValuePlaceholder)")]
        }
        for (index, option) in options.enumerated() {
            parts.append(index % 2 == 0 ? option : shellQuoted(option))
        }
        parts.append(shellQuoted(publishUrl(baseUrl: baseUrl, topic: topic)))
        return parts.joined(separator: " ")
    }
}

/// Topics whose server refused a message from this device (ntfy's own 403). ntfy has no way to ask about write access
/// without sending, so the app learns it from the first refusal and stops offering a test there. A message that gets
/// through, a new login for the server or removing the topic forgets it.
enum TopicSendRefusal {
    static let key = "topicSendRefused.v1"

    private static func id(_ baseUrl: String, _ topic: String) -> String {
        topicUrl(baseUrl: pushIdentityBaseUrl(baseUrl), topic: topic)
    }

    static func contains(baseUrl: String?, topic: String?, defaults: UserDefaults = .standard) -> Bool {
        guard let baseUrl, let topic else { return false }
        return (defaults.stringArray(forKey: key) ?? []).contains(id(baseUrl, topic))
    }

    static func set(_ refused: Bool, baseUrl: String?, topic: String?, defaults: UserDefaults = .standard) {
        guard let baseUrl, let topic, contains(baseUrl: baseUrl, topic: topic, defaults: defaults) != refused else { return }
        var topics = defaults.stringArray(forKey: key) ?? []
        if refused { topics.append(id(baseUrl, topic)) } else { topics.removeAll { $0 == id(baseUrl, topic) } }
        defaults.set(topics, forKey: key)
    }

    /// The server's login changed, and what it may send with it.
    static func forgetServer(_ baseUrl: String, defaults: UserDefaults = .standard) {
        guard let topics = defaults.stringArray(forKey: key), !topics.isEmpty else { return }
        defaults.set(topics.filter { !$0.hasPrefix(id(baseUrl, "")) }, forKey: key)
    }
}

/// Suggests a topic name for someone who has never picked one.
///
/// On a public server the topic name is the only thing keeping a topic private: anyone who knows
/// it can read and send to it. So the suggestion is a short readable word plus 16 random characters
/// (about 79 bits), drawn without look-alike characters (0/O, 1/l/I) because people retype these on
/// other machines. The default random source is the system's cryptographically secure one.
enum TopicNameGenerator {
    static let prefix = "alerts-"
    static let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
    static let randomCharacterCount = 16

    static func random() -> String {
        var generator = SystemRandomNumberGenerator()
        return random(using: &generator)
    }

    static func random<G: RandomNumberGenerator>(using generator: inout G) -> String {
        var characters: [Character] = []
        for index in 0..<randomCharacterCount {
            if index > 0 && index % 4 == 0 { characters.append("-") }
            characters.append(alphabet.randomElement(using: &generator)!)
        }
        return prefix + String(characters)
    }
}
