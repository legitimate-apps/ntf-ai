// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Errors only. Destructive actions confirm with a confirmation dialog.
enum ActiveAlert {
    case encryptionUnavailable, publishFailed
}


struct NotificationListView: View {
    private let tag = "NotificationListView"
    
    @Environment(\.presentationMode) private var presentationMode
    @EnvironmentObject private var store: Store
    @Environment(\.scenePhase) private var scenePhase
    
    @ObservedObject private var deliveryHealth = DeliveryHealthMonitor.shared
    @ObservedObject private var topicLayoutStore = TopicLayoutStore.shared
    @ObservedObject private var topicIconStore = TopicIconStore.shared
    @ObservedObject var subscription: Subscription
    // @StateObject, not @ObservedObject: this view constructs the observable in its own
    // initializer, and @ObservedObject does not own what it is handed. Every rebuild of the view
    // struct, such as each time the topic list behind it is drawn again, would construct a fresh observable and
    // re-run its per-topic fetch, throwing away the live NSFetchedResultsController. Same ownership bug fixed for SubscriptionsObservable
    // in #36; this is its sibling.
    @StateObject var notificationsModel: NotificationsObservable
    
    @AppStorage(TopicServerAddressPolicy.preferenceKey) private var showServerAddresses = TopicServerAddressPolicy.defaultValue
    /// Names shared by topics on different servers, read once on appear for the subtitle rule.
    @State private var ambiguousNames = Set<String>()
    @State private var editMode = EditMode.inactive
    @State private var selection = Set<NSManagedObjectID>()
    @State private var heldUnread = HeldUnreadMarkers<NSManagedObjectID>()
    
    @State private var showAlert = false
    @State private var activeAlert: ActiveAlert = .publishFailed
    @State private var confirmClear = false
    @State private var confirmUnsubscribe = false
    @State private var confirmDeleteSelected = false
    @State private var showCopiedConfirmation = false
    @State private var showSettings = false
    @State private var showMuteOptions = false
    @State private var shareRequest: ShareRequest?
    @State private var showComposeSheet = false
    @State private var showUserEditor = false
    @State private var connecting = false
    @State private var sendingTest = false
    @State private var publishError = ""
    /// The message whose page is pushed on top of this topic.
    @State private var opened: OpenedMessage?
    /// A notification tap's message, opened once on arrival so Back lands on its topic.
    let openMessageSequence: String?
    @State private var didOpenRequested = false
    
    private var subscriptionManager: SubscriptionManager {
        return SubscriptionManager(store: store)
    }

    init(subscription: Subscription, openMessageSequence: String? = nil) {
        self.subscription = subscription
        self.openMessageSequence = openMessageSequence
        // StateObject's wrappedValue is an autoclosure, so this is evaluated once for the view's
        // lifetime rather than on every struct rebuild.
        _notificationsModel = StateObject(wrappedValue: NotificationsObservable(subscriptionID: subscription.objectID))
    }

    var body: some View {
        notificationList
            // Search is its own tab now (DECISION change 9), across every topic.
            .modifier(MessagePageLink(opened: $opened))
            .refreshable {
                _ = await pollOnce()
            }
            .onAppear {
                // Opening the topic counts as reading it, so the badge clears immediately rather
                // than lingering behind the user. Anything the live poll below pulls in afterwards
                // stays unread, which is what you want — it hadn't arrived when you opened. The rows
                // that were unread keep their marker until the user leaves, so they can see what was new.
                heldUnread.hold(store.setRead(true, forSubscription: subscription))
                ambiguousNames = TopicServerAddressPolicy.ambiguousNames(in: store.getSubscriptions() ?? [])
                openRequestedMessage()
            }
            .onDisappear {
                heldUnread.clear()
            }
            // While this topic is on screen and the app is active, check for new messages: once right
            // away (opening a topic, or coming back to the app), then every 10 s, each check starting
            // only after the previous one ended, backing off while the server fails. A push normally
            // brings messages in live, but there is none when notifications are off ("Not now" or
            // denied), on a self-hosted server without `upstream-base-url`, or in the simulator; a
            // message sent while the topic was open then stayed invisible until the user left and came
            // back. SwiftUI cancels this task when the view goes away or the scene phase changes.
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                var failures = 0
                while !Task.isCancelled {
                    failures = LivePollSchedule.failures(after: await pollOutcome(skipIfInFlight: true), previous: failures)
                    let delay = LivePollSchedule.delay(afterConsecutiveFailures: failures)
                    do {
                        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    } catch {
                        return
                    }
                }
            }
    }

    /// One poll; true unless it failed. The live loop skips while its previous poll is still out
    /// (see `PollGuard`); pull to refresh always polls.
    private func pollOnce(skipIfInFlight: Bool = false) async -> Bool {
        await pollOutcome(skipIfInFlight: skipIfInFlight).succeeded
    }

    private func pollOutcome(skipIfInFlight: Bool) async -> PollOutcome {
        await withCheckedContinuation { continuation in
            subscriptionManager.pollWithOutcome(subscription, skipIfInFlight: skipIfInFlight, manual: !skipIfInFlight) {
                continuation.resume(returning: $0)
            }
        }
    }
    
    /// A notification tap opens that message's page (DECISION change 7), pushed on this topic so
    /// one Back returns to it. Looked up by sequence, so an updated message opens as it is now.
    private func openRequestedMessage(tries: Int = 10) {
        guard !didOpenRequested, let sequence = openMessageSequence, !sequence.isEmpty else { return }
        didOpenRequested = true
        let request = Notification.fetchRequest() as NSFetchRequest<Notification>
        request.predicate = NSPredicate(format: "subscription == %@ AND (sequenceID == %@ OR id == %@)",
                                        subscription, sequence, sequence)
        request.sortDescriptors = ArrivalClock.newestFirst
        request.fetchLimit = 1
        guard let notification = try? store.context.fetch(request).first else {
            // A tap on a banner can beat the extension's or the poll's save of that message: look
            // again every half second for five seconds before giving up.
            guard tries > 0 else { return }
            didOpenRequested = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { openRequestedMessage(tries: tries - 1) }
            return
        }
        // Only once the topic's own push has finished: a second programmatic push started during
        // that transition shows the page and then SwiftUI pops it again.
        NavigationSettle.after {
            opened = OpenedMessage(notification: notification)
        }
    }

    private var signInFailed: Bool {
        deliveryHealth.topics[subscription.objectID.uriRepresentation().absoluteString]?.failure == .unauthorized
    }

    private var sendRefused: Bool {
        TopicSendRefusal.contains(baseUrl: subscription.baseUrl, topic: subscription.topic)
    }

    private var hasUnencryptedMessages: Bool {
        !subscription.isPrivateInAccount && notificationsModel.notifications.contains { $0.encryptionState == .unencrypted }
    }

    private var showsTopNotice: Bool {
        signInFailed || hasUnencryptedMessages || subscription.appOnly || TopicMute.status(until: subscription.mutedUntil, now: Date()) != nil
    }

    private var notificationList: some View {
        Group {
            if editMode == .active {
                List(selection: $selection) {
                    notificationRows
                }
            } else {
                List {
                    notificationRows
                }
            }
        }
        // Installed only when there is something to say. An always-present opaque inset clipped
        // the list's top edge hard instead of letting the scroll-edge effect fade it.
        .topNoticeBar {
            if showsTopNotice {
                VStack(alignment: .leading, spacing: 6) {
                    if signInFailed {
                        let hasLogin = TopicLoginCopy.hasLogin(baseUrl: subscription.baseUrl, store: store)
                        let server = shortUrl(url: subscription.baseUrl ?? "")
                        InlineNotice(symbol: "exclamationmark.triangle.fill", tint: .orange,
                                     text: TopicLoginCopy.notice(hasLogin: hasLogin, server: server),
                                     actionTitle: TopicLoginCopy.action(hasLogin: hasLogin, server: server),
                                     action: { showUserEditor = true })
                            .accessibilityIdentifier("topic-sign-in-notice")
                    }
                    TopicMuteStatus(subscription: subscription, asNotice: true)
                    if hasUnencryptedMessages {
                        // Said once for the topic; each such row keeps its orange "Not encrypted" label.
                        InlineNotice(symbol: "lock.open", tint: .orange,
                                     text: String(localized: "Messages marked Not encrypted could be from anyone who knows the topic name."))
                            .accessibilityIdentifier("topic-unencrypted-notice")
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .sheet(isPresented: $showUserEditor) {
            ServerSignInSheet(baseUrl: subscription.baseUrl ?? "", isShowing: $showUserEditor) {
                Task { _ = await pollOnce() }
            }
            .environmentObject(store)
        }
        .sheet(isPresented: $showSettings) { TopicSettingsView(subscription: subscription).asSheet().environmentObject(store) }
        // On the list, not on the empty topic's row: that row goes when the AI's hello arrives, and would take the sheet along.
        .sheet(isPresented: $connecting) {
            ConnectAgentSheet(baseUrl: subscription.baseUrl ?? "", topic: subscription.topicName(), isShowing: $connecting)
                .environmentObject(store)
        }
        .sheet(isPresented: $showMuteOptions) { TopicMuteView(subscription: subscription).asSheet() }
        // One level of inset, as in the Inbox (operator, 2026-11-17): rows edge to edge with
        // hairlines between them, not cards inside the screen's margins.
        .listStyle(.plain)
        .modifier(ReadableCardWidth())
        .modifier(CompactDayBreaks())
        .navigationTitle(subscription.shortDisplayName())
        .navigationBarTitleDisplayMode(.inline)
        .modifier(TopicAddressSubtitle(address: showsAddress && !showsCustomHeaderIcon ? TopicSubtitle.address(for: subscription) : nil))
        .modifier(TopicCustomHeader(active: showsCustomHeaderIcon,
                                    subscription: subscription,
                                    address: showsAddress ? TopicSubtitle.address(for: subscription) : nil))
        .navigationBarBackButtonHidden(MessageSelectionChrome.hidesBackButton(editing: editMode == .active))
        .environment(\.editMode, self.$editMode)
        .sheet(isPresented: $showComposeSheet) {
            ComposeSheetView(subscription: subscription).environmentObject(store)
        }
        .toolbar {
            // Fixed items with conditional content: the toolbar builder's if/else needs iOS 16.
            // In select mode the bar holds only Delete and Done; Compose and More step aside.
            ToolbarItem(placement: .cancellationAction) {
                if editMode == .active {
                    Button(role: .destructive) {
                        confirmDeleteSelected = true
                    } label: {
                        Text(String(localized: "Delete"))
                    }
                    .disabled(!MessageSelectionChrome.deleteEnabled(selectionCount: selection.count))
                    // The app-wide tint overrides the destructive role here too; red when enabled.
                    .tint(.red)
                    .accessibilityIdentifier("select-delete")
                    // Anchored to Delete, so the iOS 26 popover points at the button that opened it.
                    .confirmationDialog(String(localized: "Delete"), isPresented: $confirmDeleteSelected,
                                        titleVisibility: .hidden) {
                        Button(String(localized: "Delete \(selection.count) messages"), role: .destructive,
                               action: deleteSelected)
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                if editMode == .active {
                    Button {
                        editMode = .inactive
                        selection = Set<NSManagedObjectID>()
                    } label: {
                        ConfirmLabel(title: String(localized: "Done"))
                    }
                    .confirmLook()
                    .accessibilityIdentifier("select-done")
                }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if MessageSelectionChrome.showsCompose(editing: editMode == .active) {
                    Button { showComposeSheet = true } label: {
                        Image(systemName: AppSymbol.compose)
                    }
                    .accessibilityLabel(String(localized: "New message"))
                    .accessibilityIdentifier("compose-open")
                    topicMenu
                }
            }
        }
        .alert(isPresented: $showAlert) {
            switch activeAlert {
            case .publishFailed:
                return Alert(title: Text(String(localized: "Test notification not sent")), message: Text(publishError))
            case .encryptionUnavailable:
                return Alert(
                    title: Text(String(localized: "Not sent")),
                    message: Text(String(localized: "This topic is end-to-end encrypted, but its password can't be read right now, so the test message would go out unencrypted. Try again after unlocking your device, or set the password again."))
                )
            }
        }
        .overlay(Group {
            if showCopiedConfirmation {
                CopiedToast()
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        })
        .overlay(DeleteUndoSlot(hidden: showCopiedConfirmation))
        .onAppear {
            cancelSubscriptionNotifications()
        }
    }
    
    @ViewBuilder
    private var notificationRows: some View {
        // The empty state is a row of the list, not an overlay on top of it. As an overlay it sat over
        // the (empty) list and swallowed the drag, so pull-to-refresh did nothing on a new topic, and on
        // a small phone its text ran off the screen with no way to scroll to the copy buttons.
        if notificationsModel.notifications.isEmpty && editMode == .inactive && !signInFailed, let baseUrl = subscription.baseUrl {
            TopicPublishHelpView(
                baseUrl: baseUrl,
                topic: subscription.topicName(),
                encrypted: subscription.encrypted,
                auth: .saved(baseUrl: baseUrl, topic: subscription.topicName(), store: store),
                sendRefused: sendRefused,
                quiet: TopicMute.isQuiet(until: subscription.mutedUntil, appOnly: subscription.appOnly)
                    || subscription.notifyFor.silences(3),
                sendingTest: sendingTest,
                onTest: sendTestNotification,
                onConnect: { connecting = true },
                onCopy: showCopyConfirmation
            )
            .listRowSeparator(.hidden)
        }
        let compact = isCompactLayout
        // One header per day, so each row shows only its time.
        ForEach(Notification.groupedByDay(notificationsModel.notifications, date: { $0.date() }), id: \.day) { group in
            // The day is a row, not a pinned section header, so scrolled rows never show through it.
            DayHeaderRow(day: group.day)
            ForEach(group.items, id: \.objectID) { notification in
                let held = heldUnread.ids.contains(notification.objectID)
                StableRow(key: MessageRowKey(notification: notification, heldUnread: held, compact: compact)) {
                    MessageCard(notification: notification, heldUnread: held, compact: compact,
                                open: { focus in opened = OpenedMessage(notification: notification, focusReply: focus) },
                                onCopy: showCopyConfirmation)
                        .modifier(CardRowInsets(compact: compact))
                        .modifier(MessageRowActions(notification: notification, heldUnread: held,
                                                    onReleaseHeldUnread: { heldUnread.release(notification.objectID) },
                                                    onCopy: showCopyConfirmation))
                }
                .equatable()
                    // On iPadOS (and the iPad app on Apple Silicon Macs), List(selection:) fills
                    // selected rows with AccentColor behind Color.primary text (dark green behind
                    // black in light mode, bright mint behind white in dark mode). Supplying the
                    // neutral selection gray for selected rows restores iPhone-level contrast while
                    // leaving unselected rows, action buttons, and the accent checkmark untouched.
                    .listRowBackground(editMode == .active && selection.contains(notification.objectID) ? RowFill(.systemGray4) : nil)
            }
        }
        if notificationsModel.hasOlder {
            Button(NotificationHistoryStrings.loadOlder) { notificationsModel.loadOlder() }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
        }
    }
    
    /// More: what you do with a topic. What you set once is in Topic settings.
    private var topicMenu: some View {
        Menu {
            Section {
                if !sendRefused {
                    Button { sendTestNotification() } label: {
                        Label(String(localized: "Send test"), systemImage: AppSymbol.test)
                    }
                    Button { sendSampleQuestion() } label: {
                        Label(String(localized: "Send a test approval"), systemImage: "checkmark.bubble")
                    }
                    .accessibilityIdentifier("topic-test-approval")
                }
                Button(action: shareTopic) {
                    Label(String(localized: "Share topic"), systemImage: AppSymbol.share)
                }
                .accessibilityIdentifier("topic-share")
                if notificationsModel.notifications.count > 0 {
                    Button {
                        editMode = .active
                        selection = Set<NSManagedObjectID>()
                    } label: {
                        Label(String(localized: "Select messages"), systemImage: AppSymbol.select)
                    }
                }
            }
            Section {
                TopicMuteButton(subscription: subscription) { showMuteOptions = true }
                TopicSettingsButton(subscription: subscription) { showSettings = true }
            }
            Section {
                if notificationsModel.notifications.count > 0 {
                    Button(role: .destructive) { confirmClear = true } label: {
                        Label(String(localized: "Delete all messages"), systemImage: AppSymbol.delete())
                    }
                }
                Button(role: .destructive) { confirmUnsubscribe = true } label: {
                    Label(String(localized: "Unsubscribe"), systemImage: AppSymbol.unsubscribe())
                }
            }
        } label: {
            Image(systemName: AppSymbol.more)
        }
        .accessibilityLabel(String(localized: "Topic actions"))
        .accessibilityIdentifier("topic-actions")
        .shareSheet($shareRequest)
        // Anchored to More, where both were chosen, so the iOS 26 popover points at the ellipsis
        // rather than the title (attached to the list it anchored to the whole screen).
        .confirmationDialog(String(localized: "Delete all messages in \(subscription.shortDisplayName())?"),
                            isPresented: $confirmClear, titleVisibility: .visible) {
            Button(String(localized: "Delete"), role: .destructive, action: deleteAll)
        } message: {
            Text(String(localized: "This can't be undone."))
        }
        .confirmationDialog(String(localized: "Unsubscribe from \(subscription.shortDisplayName())?"),
                            isPresented: $confirmUnsubscribe, titleVisibility: .visible) {
            Button(String(localized: "Unsubscribe"), role: .destructive, action: unsubscribe)
        } message: {
            Text(String(localized: "Its messages are deleted from this device."))
        }
    }

    private var isCompactLayout: Bool {
        _ = topicLayoutStore.revision
        return topicLayoutStore.isCompact(for: subscription)
    }

    private var showsCustomHeaderIcon: Bool {
        _ = topicIconStore.revision
        return editMode != .active && topicIconStore.icon(for: subscription) != nil
    }

    private var showsAddress: Bool {
        TopicServerAddressPolicy.showsAddress(name: subscription.shortDisplayName(),
                                              showAddresses: showServerAddresses,
                                              ambiguousNames: ambiguousNames)
    }

    private func shareTopic() {
        shareRequest = .topic(subscription, store: store, onCopied: showCopyConfirmation)
    }

    /// A test approval with Approve and Decline (`SampleQuestion`).
    private func sendSampleQuestion() {
        guard !sendingTest, subscription.baseUrl != nil else { return }
        sendingTest = true
        let sent = SampleQuestion.send(to: subscription, store: store) { error in
            sendingTest = false
            if let error {
                publishError = error.userMessage
                activeAlert = .publishFailed
                showAlert = true
            } else {
                subscriptionManager.pollWithOutcome(subscription, manual: true) { _ in }
            }
        }
        if sent == nil {
            // Never fall back to plaintext on an encrypted topic whose key can't be read right now.
            sendingTest = false
            activeAlert = .encryptionUnavailable
            showAlert = true
        }
    }

    private func sendTestNotification() {
        guard !sendingTest else { return }
        guard let baseUrl = subscription.baseUrl else {
            Log.w(tag, "Cannot send test notification: subscription base URL is missing")
            return
        }

        // Never fall back to plaintext on an encrypted topic whose key can't be read right now.
        let keyState = store.topicKeyState(for: subscription)
        if keyState == .unavailable {
            activeAlert = .encryptionUnavailable
            showAlert = true
            return
        }
        let user = store.getBasicUser(baseUrl: baseUrl)
        sendingTest = true
        ApiService.shared.publish(
            subscription: subscription,
            user: user,
            message: TopicTestMessage.body,
            title: TopicTestMessage.title,
            // A topic with a password gets an encrypted test message, so this button also proves the
            // password round-trips through the server.
            encryptionKey: keyState.key,
            completionHandler: {
                DispatchQueue.main.async {
                    sendingTest = false
                    subscriptionManager.pollWithOutcome(subscription, manual: true) { _ in }
                }
            },
            failureHandler: { error in
                DispatchQueue.main.async {
                    sendingTest = false
                    publishError = error.userMessage
                    activeAlert = .publishFailed
                    showAlert = true
                }
            }
        )
    }
    
    private func unsubscribe() {
        subscriptionManager.unsubscribe(subscription)
        presentationMode.wrappedValue.dismiss()
    }
    
    private func deleteAll() {
        store.delete(allNotificationsFor: subscription)
    }
    
    private func deleteSelected() {
        let chosen = Set(notificationsModel.notifications.filter { selection.contains($0.objectID) })
        MessageDeleteUndo.shared.delete(chosen)
        selection = Set<NSManagedObjectID>()
        editMode = .inactive
    }
    
    private func cancelSubscriptionNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        // Notification Center calls back off-main. Snapshot values before leaving the view's queue.
        let subscriptionBaseUrl = normalizeBaseUrl(subscription.baseUrl ?? "")
        let subscriptionTopic = subscription.topicName()
        notificationCenter.getDeliveredNotifications { notifications in
            let ids = notifications
                .filter { notification in
                    let userInfo = notification.request.content.userInfo
                    if let baseUrl = userInfo["base_url"] as? String, let topic = userInfo["topic"] as? String {
                        // `matches` normalizes both sides. Comparing the payload's raw base URL
                        // against the normalized stored one meant a self-hosted server configured
                        // with a trailing slash never matched, so opening the topic left its banners
                        // sitting in Notification Center until the user cleared them by hand.
                        return normalizeBaseUrl(baseUrl) == subscriptionBaseUrl && topic == subscriptionTopic
                    }
                    return false
                }
                .map { notification in
                    notification.request.identifier
                }
            if !ids.isEmpty {
                Log.d(tag, "Cancelling \(ids.count) notification(s) from notification center")
                notificationCenter.removeDeliveredNotifications(withIdentifiers: ids)
            }
        }
    }
    
    private func showCopyConfirmation() {
        withAnimation(.easeInOut(duration: 0.25)) {
            showCopiedConfirmation = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeInOut(duration: 0.25)) {
                showCopiedConfirmation = false
            }
        }
    }
    
}

/// The plain test, from an empty topic and from the menu: the same words every time, at the default priority, no tags.
enum TopicTestMessage {
    static var title: String { String(localized: "Test notification") }
    /// Starts with `Store.testMessagePrefix` in every language, so it never counts as a real delivery.
    static var body: String { String(localized: "This is a test notification from notif. Your topic is ready.") }
}

/// What a new, empty topic offers, as equal rows. curl and the plain address can't encrypt, so an encrypted topic gets
/// `ntf` only. A topic whose server refused this device's message has no test.
enum TopicPublishHelp {
    enum Row: Hashable {
        case test
        case address(String)
        case command(String)
        case connect
    }

    static func rows(baseUrl: String, topic: String, encrypted: Bool, auth: PublishCommand.Auth, sendRefused: Bool = false) -> [Row] {
        var rows: [Row] = sendRefused ? [] : [.test]
        if encrypted {
            rows.append(.command(NtfCommand.send(baseUrl: baseUrl, topic: topic, encrypted: true)))
        } else {
            rows.append(.address(PublishCommand.publishUrl(baseUrl: baseUrl, topic: topic)))
            rows.append(.command(PublishCommand.simple(baseUrl: baseUrl, topic: topic, auth: auth)))
        }
        return rows + [.connect]
    }

    /// What the copied command still needs, or nil when it runs as it is.
    static func note(encrypted: Bool, auth: PublishCommand.Auth, sendRefused: Bool = false) -> String? {
        var lines: [String] = []
        if sendRefused {
            lines.append(String(localized: "You can read this topic but not send to it. Whatever sends to it needs a login with write access."))
        }
        if encrypted {
            lines.append(String(localized: "This topic is encrypted, so send with ntf: it encrypts each message with the password in NTF_TOPIC_PASSWORD. To set it up, open Topic settings > End-to-end encryption."))
            if auth.needsLogin { lines.append(String(localized: "This server also needs an access token.")) }
        } else if !auth.isEmpty {
            if let username = auth.username {
                lines.append(String(localized: "This server uses your login (\(username)). curl asks for the password, so it is never in the copied text."))
            }
            if auth.accessToken {
                lines.append(String(localized: "In the command, replace <token> with an access token for this server."))
            }
            if !auth.headerNames.isEmpty {
                lines.append(String(localized: "Replace \(PublishCommand.headerValuePlaceholder) with the value of \(auth.headerNames.joined(separator: ", ")) from Settings."))
            }
            if !sendRefused {
                lines.append(String(localized: "Sending needs write access to this topic; read access alone isn't enough."))
            }
        }
        return lines.isEmpty ? nil : lines.joined(separator: " ")
    }
}

/// What a new, empty topic shows: try it, copy what a sender needs, or connect an AI. People point printers, servers,
/// shops and scripts here as well as agents, so no row outranks another (from 1.45).
struct TopicPublishHelpView: View {
    let baseUrl: String
    let topic: String
    let encrypted: Bool
    var auth: PublishCommand.Auth = .none
    var sendRefused = false
    /// The ordinary priority-3 test will not alert for this topic.
    var quiet = false
    var sendingTest = false
    var onTest: () -> Void = {}
    var onConnect: () -> Void = {}
    let onCopy: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @State private var notificationsOn = true
    private var notifies: Bool { notificationsOn && !quiet }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "No messages yet"))
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Text(notifies ? String(localized: "Anything sent to this topic shows up here and as a notification.")
                          : String(localized: "Anything sent to this topic shows up here."))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
                .padding(.bottom, 20)
            VStack(spacing: 10) {
                ForEach(TopicPublishHelp.rows(baseUrl: baseUrl, topic: topic, encrypted: encrypted, auth: auth, sendRefused: sendRefused),
                        id: \.self, content: row)
            }
            if let note = TopicPublishHelp.note(encrypted: encrypted, auth: auth, sendRefused: sendRefused) {
                Text(note)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 16)
                    .accessibilityIdentifier("topic-start-note")
            }
            if let help = URL(string: Config.helpUrl) {
                Link(String(localized: "Quick start and more examples"), destination: help)
                    .font(.footnote)
                    .buttonStyle(.borderless)
                    .padding(.top, 18)
            }
        }
        .padding(.vertical, 20)
        .task(id: scenePhase) {
            let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
            notificationsOn = status != .denied && status != .notDetermined
        }
    }

    @ViewBuilder private func row(_ row: TopicPublishHelp.Row) -> some View {
        switch row {
        case .test:
            button("paperplane.fill", String(localized: "Send a test"),
                   notifies ? String(localized: "See one arrive") : String(localized: "It shows up in this topic"),
                   trailing: sendingTest ? .busy : .none, id: "topic-start-test", action: onTest)
                .disabled(sendingTest)
        case .address(let address):
            button("link", String(localized: "Copy the address"), shortUrl(url: address), trailing: .copy, id: "topic-start-address", isAddress: true) { copy(address) }
        case .command(let command):
            button("terminal.fill", String(localized: "Copy a command"), String(localized: "For a script, server or terminal"),
                   trailing: .copy, id: "topic-start-command") { copy(command) }
        case .connect:
            button("point.3.connected.trianglepath.dotted", ConnectAgentView.title, String(localized: "Set it up in three steps"),
                   trailing: .disclosure, id: "topic-start-connect", action: onConnect)
        }
    }

    private func button(_ symbol: String, _ title: String, _ detail: String, trailing: WayInRow<Color>.Trailing, id: String, isAddress: Bool = false,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            WayInRow(symbol: symbol, title: title, detail: detail, trailing: trailing, fill: Color("BrandControlFill"), isAddress: isAddress)
        }
        .buttonStyle(WayInRowStyle())
        .accessibilityIdentifier(id)
    }

    private func copy(_ text: String) {
        UIPasteboard.general.string = text
        onCopy()
    }
}

struct NotificationListView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview
        Group {
            let subscriptionWithNotifications = store.makeSubscription(store.context, "stats", Store.sampleMessages["stats"]!)
            let subscriptionWithoutNotifications = store.makeSubscription(store.context, "announcements", Store.sampleMessages["announcements"]!)
            NotificationListView(subscription: subscriptionWithNotifications)
                .environment(\.managedObjectContext, store.context)
                .environmentObject(store)
            NotificationListView(subscription: subscriptionWithoutNotifications)
                .environment(\.managedObjectContext, store.context)
                .environmentObject(store)
        }
    }
}

/// Day headers sit close to the rows around them instead of opening a wide gap at each day.
private struct CompactDayBreaks: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content
                .listSectionSpacing(.compact)
                .environment(\.defaultMinListHeaderHeight, 0)
        } else {
            content
        }
    }
}

/// What goes under a topic's title. The title already names the topic, so the subtitle names only
/// its server; a renamed topic keeps the full address, since its title no longer says the topic.
enum TopicSubtitle {
    static func address(for subscription: Subscription) -> String {
        address(server: subscription.serverHost(), fullAddress: subscription.shortUrlString(),
                renamed: subscription.shortDisplayName() != subscription.topicName())
    }

    static func address(server: String, fullAddress: String, renamed: Bool) -> String {
        renamed ? fullAddress : server
    }
}

/// The topic's address under its title, iOS 26's navigation subtitle, when the topic list shows it too.
private struct TopicAddressSubtitle: ViewModifier {
    let address: String?

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), let address {
            content.navigationSubtitle(address)
        } else {
            content
        }
    }
}

/// Installs a custom `.principal` title bar view only when a custom topic icon is active,
/// leaving `.navigationTitle` and iOS 26's `.navigationSubtitle` untouched otherwise.
private struct TopicCustomHeader: ViewModifier {
    let active: Bool
    @ObservedObject var subscription: Subscription
    let address: String?

    func body(content: Content) -> some View {
        if active {
            content.toolbar {
                ToolbarItem(placement: .principal) {
                    TopicNavigationHeaderView(subscription: subscription, address: address)
                }
            }
        } else {
            content
        }
    }
}

/// Navigation bar title view shown when a topic has a custom icon: avatar beside topic name
/// (and optional server address subtitle), keeping VoiceOver labelled with the topic's name.
private struct TopicNavigationHeaderView: View {
    @ObservedObject var subscription: Subscription
    let address: String?

    var body: some View {
        HStack(spacing: 8) {
            TopicAvatar(
                name: subscription.shortDisplayName(),
                address: subscription.urlString(),
                subscriptionIdentity: subscription.iconIdentity,
                iconUrl: nil,
                size: 26,
                surface: .topicRow
            )
            VStack(alignment: .leading, spacing: 0) {
                Text(subscription.shortDisplayName())
                    .font(.headline)
                    .lineLimit(1)
                if let address {
                    Text(address)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("topic-header-title")
    }

    private var accessibilityLabelText: String {
        if let address {
            return "\(subscription.shortDisplayName()), \(address)"
        }
        return subscription.shortDisplayName()
    }
}

private extension View {
    /// The topic's notices above the list. On iOS 26 a safe-area bar, so the list fades under it
    /// with the scroll-edge effect; earlier versions put the bar material behind it.
    @ViewBuilder
    func topNoticeBar<Notice: View>(@ViewBuilder _ notice: () -> Notice) -> some View {
        if #available(iOS 26.0, *) {
            safeAreaBar(edge: .top, spacing: 0, content: notice)
        } else {
            safeAreaInset(edge: .top, spacing: 0) { notice().background(.bar) }
        }
    }
}

/// "Copied", in a brand capsule with no shadow, and said aloud to VoiceOver.
struct CopiedToast: View {
    var body: some View {
        Text(String(localized: "Copied"))
            .font(.subheadline.weight(.semibold))
            .foregroundColor(Color("Ink"))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(Color("BrandFill")))
            .modifier(AbsorbsTaps(shape: Capsule()))
            .onAppear {
                UIAccessibility.post(notification: .announcement, argument: String(localized: "Copied"))
            }
    }
}

/// How messages are laid out inside a topic: standard full cards (default) or compact rows with a
/// small trailing image thumbnail beside the text (#65).
enum TopicMessageLayout: String, Equatable, CaseIterable {
    case standard
    case compact
}

/// Per-topic message layout preference, persisted in `UserDefaults` under a versioned key per
/// subscription identity (matching `TopicSoundLibrary` — no Core Data migration needed, and an
/// unsubscribed topic's layout is cleaned up rather than inherited if re-added).
final class TopicLayoutStore: ObservableObject {
    static let shared = TopicLayoutStore()

    let defaults: UserDefaults
    @Published private(set) var revision = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private func key(_ identity: String) -> String {
        "topicMessageLayout.v1." + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func layout(for identity: String) -> TopicMessageLayout {
        guard let raw = defaults.string(forKey: key(identity)),
              let parsed = TopicMessageLayout(rawValue: raw) else {
            return .standard
        }
        return parsed
    }

    func setLayout(_ layout: TopicMessageLayout, for identity: String) {
        if layout == .standard {
            defaults.removeObject(forKey: key(identity))
        } else {
            defaults.set(layout.rawValue, forKey: key(identity))
        }
        revision += 1
    }

    func removeLayout(for identity: String) {
        defaults.removeObject(forKey: key(identity))
        revision += 1
    }

    func isCompact(for subscription: Subscription) -> Bool {
        layout(for: subscription.objectID.uriRepresentation().absoluteString) == .compact
    }

    func setCompact(_ compact: Bool, for subscription: Subscription) {
        setLayout(compact ? .compact : .standard, for: subscription.objectID.uriRepresentation().absoluteString)
    }
}
