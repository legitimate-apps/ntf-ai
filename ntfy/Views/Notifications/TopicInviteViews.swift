// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import SwiftUI

// Topic invitations (topic-v1, from 1.40): the card in the carrying topic, the Invitations section
// atop Topics, Join and Dismiss, and what another device's answer does here (`TopicInviteSync`).

extension Notification {
    /// The invitation this message carries, if this build can read it.
    var topicInvite: TopicInvite? { TopicInvite.detect(in: actionsList())?.invite }
}

/// One invitation held here: the newest message inviting to a server and topic.
struct HeldInvite: Identifiable, Equatable {
    let notification: Notification
    let invite: TopicInvite
    var id: String { invite.memoryKey }

    static func == (lhs: HeldInvite, rhs: HeldInvite) -> Bool {
        lhs.notification.objectID == rhs.notification.objectID && lhs.invite == rhs.invite
    }
}

@MainActor
final class TopicInviteCenter: ObservableObject {
    static let shared = TopicInviteCenter()

    /// Invitations still waiting on the person, newest first, one per server and topic.
    @Published private(set) var pending: [HeldInvite] = []
    /// A screen the main view should show: the new topic, or the Add sheet filled in.
    @Published var route: TopicLinkRoute?
    @Published private(set) var joining: Set<String> = []

    private let store: Store
    private let memory: TopicInviteMemory
    private var observers: [NSObjectProtocol] = []
    private var scheduled = false

    init(store: Store = .shared, memory: TopicInviteMemory = .shared) {
        self.store = store
        self.memory = memory
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange, object: store.context, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.scheduleRefresh() } })
        observers.append(NotificationCenter.default.addObserver(
            forName: AckLog.didChange, object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor in self?.scheduleRefresh() } })
        refresh()
    }

    private func scheduleRefresh() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            Task { @MainActor in
                self?.scheduled = false
                self?.refresh()
            }
        }
    }

    // MARK: State

    func isSubscribed(_ invite: TopicInvite) -> Bool {
        store.getSubscription(baseUrl: invite.serverKey, topic: invite.topic) != nil
    }

    /// The answer seen on the carrying topic for this message (made here or on another device).
    func seenAnswer(for notification: Notification) -> (answer: TopicInviteAnswer, id: String, authenticated: Bool)? {
        guard let key = AnswerKey(notification: notification),
              let seen = store.ackLog.answer(forKey: AckLog.key(baseUrl: key.baseUrl, topic: key.topic, sequence: key.sequence),
                                             version: key.version),
              let answer = TopicInviteAnswer(seenLabel: seen.label) else { return nil }
        return (answer, seen.id, seen.verified == true)
    }

    func status(of notification: Notification, _ invite: TopicInvite) -> TopicInviteStatus {
        TopicInviteSync.status(answer: seenAnswer(for: notification)?.answer, subscribed: isSubscribed(invite),
                               joining: joining.contains(invite.memoryKey), dismissedHere: memory.isDismissed(invite))
    }

    /// Invitation rows, newest first. The predicate keeps it to messages carrying a topic-v1 link.
    private func invitationRows() -> [Notification] {
        let request = Notification.fetchRequest()
        request.predicate = NSPredicate(format: "actions CONTAINS %@ AND subscription != nil", TopicInvite.fragmentPrefix)
        request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: false)]
        request.fetchLimit = 200
        return ((try? store.context.fetch(request)) ?? []).filter { !$0.isDeleted }
    }

    func refresh() {
        var seen = Set<String>()
        var next: [HeldInvite] = []
        for row in invitationRows() {
            guard let invite = row.topicInvite, let carrier = row.subscription?.baseUrl else { continue }
            applySynced(row, invite: invite, carrierServer: carrier)
            guard seen.insert(invite.memoryKey).inserted else { continue }
            // Joined on another device still waits here: it takes a tap on each device.
            if status(of: row, invite).listed {
                next.append(HeldInvite(notification: row, invite: invite))
            }
        }
        if next != pending { pending = next }
    }

    /// Another device's answer. Only an authenticated Join (from inside the carrying topic's
    /// ciphertext), on that topic's own server, subscribes here without a tap, and only when this
    /// device is already let in. Any other answer only changes the card (`TopicInviteSync`).
    private func applySynced(_ row: Notification, invite: TopicInvite, carrierServer: String) {
        guard let seen = seenAnswer(for: row), !memory.isHandled(answerId: seen.id) else { return }
        memory.markHandled(answerId: seen.id)
        if TopicInviteSync.joinsBySync(answer: seen.answer, authenticated: seen.authenticated, held: true, invite: invite,
                                       carrierServer: carrierServer, subscribed: isSubscribed(invite),
                                       dismissedHere: memory.isDismissed(invite)) {
            join(row, invite, publishes: false, opensTopic: false, asksWhenRefused: false)
        }
    }

    // MARK: Answers

    /// Subscribes through the same check and path as the Add sheet, with this device's own login for
    /// the server (or none). Refused, or the server can't be reached: the Add sheet opens filled in,
    /// where the person can sign in, unless this was a synced join, which then waits for a tap.
    func join(_ notification: Notification?, _ invite: TopicInvite, publishes: Bool = true, opensTopic: Bool = false,
              asksWhenRefused: Bool = true) {
        let key = invite.memoryKey
        guard !joining.contains(key) else { return }
        let baseUrl = SubscriptionAddServer.selectedBaseUrl(useAnother: true, input: invite.server,
                                                            defaultBaseUrl: store.getDefaultBaseUrl())
        let url = topicUrl(baseUrl: baseUrl, topic: invite.topic)
        if isSubscribed(invite) {
            if publishes { publish(.join, for: notification) }
            if opensTopic { route = .open(url) }
            return
        }
        joining.insert(key)
        ApiService.shared.checkAuth(baseUrl: baseUrl, topic: invite.topic, user: store.getTransportCredential(baseUrl: baseUrl)) { result in
            DispatchQueue.main.async {
                Task { @MainActor in
                    self.joining.remove(key)
                    switch result {
                    case .Success:
                        SubscriptionManager(store: self.store).subscribe(baseUrl: baseUrl, topic: invite.topic)
                        if let emoji = invite.icon, let subscription = self.store.getSubscription(baseUrl: baseUrl, topic: invite.topic) {
                            try? TopicIconStore.shared.setEmoji(emoji, for: subscription)
                        }
                        self.memory.forget(invite)
                        if publishes { self.publish(.join, for: notification) }
                        if opensTopic { self.route = .open(url) }
                    case .Unauthorized, .Error:
                        if asksWhenRefused, let link = TopicLink(scanned: url) { self.route = .add(link) }
                    }
                    self.refresh()
                }
            }
        }
    }

    func dismiss(_ notification: Notification?, _ invite: TopicInvite) {
        memory.dismiss(invite)
        publish(.dismiss, for: notification)
        refresh()
        objectWillChange.send()
    }

    /// The answer on the carrying topic, through the same publish path as a typed answer (the topic's
    /// login and password), so the person's other devices and the inviting agent learn of it.
    private func publish(_ answer: TopicInviteAnswer, for notification: Notification?) {
        guard let notification, let subscription = notification.subscription,
              let key = AnswerKey(notification: notification) else { return }
        store.setRead(true, forNotification: notification)
        // A Lock Screen Dismiss runs with the app in the background: keep it alive until the answer is out.
        var task = UIBackgroundTaskIdentifier.invalid
        task = UIApplication.shared.beginBackgroundTask(withName: "topic-invite-answer") {
            UIApplication.shared.endBackgroundTask(task)
            task = .invalid
        }
        TopicPublisher.send(subscription: subscription, store: store, message: answer.rawValue, title: "",
                            priority: TopicInviteAnswer.priority, tags: TopicInviteAnswer.tags(sequence: key.sequence)) { result in
            if case .failure(let failure) = result { Log.w("TopicInviteCenter", "Invitation answer not sent", failure.message) }
            DispatchQueue.main.async {
                if task != .invalid { UIApplication.shared.endBackgroundTask(task); task = .invalid }
            }
        }
    }

    /// A Join or Dismiss pressed on a banner or the Lock Screen (the invitation's own buttons). Returns
    /// false when `actionId` isn't one, so the caller handles it as before.
    func handleBanner(message: Message, baseUrl: String, actionId: String) -> Bool {
        let actions = message.actions ?? []
        guard let invite = TopicInvite.detect(in: actions)?.invite,
              let action = actions.first(where: { $0.id == actionId }),
              let answer = TopicInvite.answerButton(action, in: actions) else { return false }
        // The row is normally stored by now; without it the answer still applies here, unpublished.
        let row = invitationRows().first {
            $0.id == message.id && $0.subscription?.topic == message.topic
                && normalizeBaseUrl($0.subscription?.baseUrl ?? "") == normalizeBaseUrl(baseUrl)
        }
        switch answer {
        case .join: join(row, invite, opensTopic: true)
        case .dismiss: dismiss(row, invite)
        }
        return true
    }
}

// MARK: - Views

/// The emoji the invitation names, or a generic topic mark.
private struct InviteIcon: View {
    let invite: TopicInvite
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(Color.accentColor.opacity(0.14))
            if let icon = invite.icon {
                Text(icon).font(.system(size: size * 0.5))
            } else {
                Image(systemName: "number").font(.system(size: size * 0.42, weight: .semibold)).foregroundColor(.accentColor)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The invited topic: icon, name and address, and in the Invitations list the topic that carried it.
/// The address is how a person judges an invitation, so it wraps and is never cut.
struct InviteSummary: View {
    let invite: TopicInvite
    var iconSize: CGFloat = 40
    var sender: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    static let spacing: CGFloat = 12

    var body: some View {
        let address = topicShortUrl(baseUrl: HostedServer.publicURL(invite.server), topic: invite.topic)
        HStack(spacing: Self.spacing) {
            InviteIcon(invite: invite, size: iconSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(invite.displayName).font(.body.weight(.semibold))
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                // Breaks anywhere, so a long address wraps without a hyphen that isn't part of it.
                Text(breakableName(address))
                    .font(.footnote).foregroundColor(.secondary)
                    .accessibilityLabel(address)
                if let sender {
                    Text(String(localized: "From \(sender)")).font(.footnote).foregroundColor(.secondary)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Join and Dismiss side by side, or one under the other when their words don't fit on a line: German at
/// the larger text sizes broke "Ablehnen" in two.
private struct InviteButtons<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if #available(iOS 16.0, *) {
            ViewThatFits(in: .horizontal) { row; column }
        } else if typeSize.isAccessibilitySize {
            column
        } else {
            row
        }
    }

    private var row: some View { HStack(spacing: 10, content: content) }
    private var column: some View { VStack(alignment: .leading, spacing: 10, content: content) }
}

/// An invitation in its carrying topic, the Inbox and the message page: what it is, then Join and
/// Dismiss, or where it stands.
struct TopicInviteCard: View {
    @ObservedObject var notification: Notification
    let invite: TopicInvite
    @ObservedObject private var center = TopicInviteCenter.shared
    var disabled = false

    var body: some View {
        let status = center.status(of: notification, invite)
        VStack(alignment: .leading, spacing: 12) {
            InviteSummary(invite: invite)
            if let note = invite.note {
                Text(note).font(.subheadline).foregroundColor(.primary).fixedSize(horizontal: false, vertical: true)
            }
            controls(status)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(.secondarySystemGroupedBackground)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.primary.opacity(0.08)))
        .disabled(disabled)
        .contextMenu { TopicInviteMenu(notification: notification, invite: invite, status: status) }
        .accessibilityIdentifier("topic-invite-card")
    }

    @ViewBuilder
    private func controls(_ status: TopicInviteStatus) -> some View {
        switch status {
        case .pending:
            InviteButtons {
                joinButton(String(localized: "Join"))
                Button(String(localized: "Dismiss")) { center.dismiss(notification, invite) }
                    .answerButtonStyle(.secondary, expands: false)
                    .inviteButtonHover()
                    .accessibilityIdentifier("topic-invite-dismiss")
            }
        case .joining:
            HStack(spacing: 8) {
                ProgressView()
                Text(String(localized: "Joining…")).font(.subheadline).foregroundColor(.secondary)
            }
        case .joined:
            HStack(spacing: 12) {
                Label(String(localized: "Joined"), systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold)).foregroundColor(InboxColor.ink)
                Spacer(minLength: 0)
                Button(String(localized: "Open")) { center.join(notification, invite, publishes: false, opensTopic: true) }
                    .answerButtonStyle(.secondary, expands: false)
                    .inviteButtonHover()
                    .accessibilityIdentifier("topic-invite-open")
            }
        case .dismissed:
            HStack(spacing: 12) {
                Text(String(localized: "Dismissed")).font(.subheadline).foregroundColor(.secondary)
                Spacer(minLength: 0)
                Button(String(localized: "Join anyway")) { center.join(notification, invite) }
                    .buttonStyle(.borderless)
                    .modifier(MacHoverHighlight())
                    .accessibilityIdentifier("topic-invite-join")
            }
        case .joinedElsewhere:
            VStack(alignment: .leading, spacing: 8) {
                Text(String(localized: "Joined on another device")).font(.subheadline).foregroundColor(.secondary)
                joinButton(String(localized: "Join here"))
            }
        case .dismissedElsewhere:
            HStack(spacing: 12) {
                Text(String(localized: "Dismissed on another device")).font(.subheadline).foregroundColor(.secondary)
                Spacer(minLength: 0)
                Button(String(localized: "Join")) { center.join(notification, invite) }
                    .buttonStyle(.borderless)
                    .modifier(MacHoverHighlight())
                    .accessibilityIdentifier("topic-invite-join")
            }
        }
    }

    private func joinButton(_ title: String) -> some View {
        Button(title) { center.join(notification, invite) }
            .answerButtonStyle(.primary, expands: false)
            .inviteButtonHover()
            .accessibilityIdentifier("topic-invite-join")
    }
}

extension View {
    /// The pointer's highlight on an invitation's Join and Dismiss on an iPad, in the buttons' own shape. The Mac
    /// doesn't draw this effect: there the answer button draws its own (`AnswerMetrics.drawsHover`).
    func inviteButtonHover() -> some View {
        contentShape(.hoverEffect, RoundedRectangle(cornerRadius: AnswerMetrics.cornerRadius, style: .continuous))
            .hoverEffect(.highlight)
    }
}

/// The invitation's menu items inside a message row's menu, kept in step with the invitation's state.
struct TopicInviteRowMenu: View {
    let notification: Notification
    let invite: TopicInvite
    @ObservedObject private var center = TopicInviteCenter.shared

    var body: some View {
        TopicInviteMenu(notification: notification, invite: invite, status: center.status(of: notification, invite))
    }
}

/// Right-click on a Mac, touch and hold on iPhone and iPad.
struct TopicInviteMenu: View {
    let notification: Notification
    let invite: TopicInvite
    let status: TopicInviteStatus
    @ObservedObject private var center = TopicInviteCenter.shared

    var body: some View {
        switch status {
        case .joined:
            Button { center.join(notification, invite, publishes: false, opensTopic: true) } label: {
                Label(String(localized: "Open topic"), systemImage: "arrow.right.circle")
            }
        case .joining:
            EmptyView()
        default:
            Button { center.join(notification, invite) } label: {
                Label(String(localized: "Join"), systemImage: "plus.circle")
            }
            if status != .dismissed && status != .dismissedElsewhere {
                Button(role: .destructive) { center.dismiss(notification, invite) } label: {
                    Label(String(localized: "Dismiss"), systemImage: "xmark.circle")
                }
            }
        }
        Button {
            UIPasteboard.general.string = topicUrl(baseUrl: HostedServer.publicURL(invite.server), topic: invite.topic)
        } label: {
            Label(String(localized: "Copy topic address"), systemImage: "doc.on.doc")
        }
    }
}

/// The Invitations section atop Topics, shown while any invitation waits.
struct TopicInvitationsSection: View {
    @ObservedObject private var center = TopicInviteCenter.shared

    var body: some View {
        if !center.pending.isEmpty {
            Section {
                ForEach(center.pending) { held in
                    TopicInvitationRow(held: held)
                }
            } header: {
                Text(String(localized: "Invitations"))
            }
        }
    }
}

struct TopicInvitationRow: View {
    let held: HeldInvite
    @ObservedObject private var center = TopicInviteCenter.shared
    @State private var hovering = false
    @Environment(\.dynamicTypeSize) private var typeSize

    private static let iconSize: CGFloat = 36

    var body: some View {
        let status = center.status(of: held.notification, held.invite)
        VStack(alignment: .leading, spacing: 10) {
            InviteSummary(invite: held.invite, iconSize: Self.iconSize,
                          sender: held.notification.subscription?.shortDisplayName())
            Group {
                if status == .joining {
                    ProgressView()
                } else {
                    InviteButtons {
                        Button(String(localized: "Join")) { center.join(held.notification, held.invite) }
                            .answerButtonStyle(.primary, expands: false)
                            .inviteButtonHover()
                            .accessibilityIdentifier("invitation-row-join")
                        Button(String(localized: "Dismiss")) { center.dismiss(held.notification, held.invite) }
                            .answerButtonStyle(.secondary, expands: false)
                            .inviteButtonHover()
                            .accessibilityIdentifier("invitation-row-dismiss")
                    }
                }
            }
            // Under the name, except at accessibility sizes, where the buttons need the whole width.
            .padding(.leading, typeSize.isAccessibilitySize ? 0 : Self.iconSize + InviteSummary.spacing)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
        .background(hovering ? Color.primary.opacity(0.04) : Color.clear)
        .onHover { hovering = $0 }
        .contextMenu { TopicInviteMenu(notification: held.notification, invite: held.invite, status: status) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { center.dismiss(held.notification, held.invite) } label: {
                Label(String(localized: "Dismiss"), systemImage: "xmark")
            }
        }
        .accessibilityIdentifier("invitation-row")
    }
}
