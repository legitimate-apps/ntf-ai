// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import CoreData
import FirebaseMessaging
import UserNotifications
import UIKit

struct SubscriptionListView: View {
    let tag = "SubscriptionList"
    var linkRoute: TopicLinkRoute? = nil
    /// With an `.open` route from a banner tap: the message whose page opens on top of the topic.
    var openMessageSequence: String? = nil
    
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var delegate: AppDelegate
    @Environment(\.horizontalSizeClass) private var sizeClass
    // @StateObject, not @ObservedObject: `SubscriptionsObservable()` is constructed here, and
    // @ObservedObject does not own what it is given — SwiftUI is free to rebuild this view's struct
    // and hand it a freshly constructed observable, throwing away the live NSFetchedResultsController
    // (and its delegate registration) mid-flight. @StateObject makes the view the owner, so exactly
    // one controller is created for the view's lifetime.
    @StateObject private var subscriptionsModel = SubscriptionsObservable()
    @ObservedObject private var waiting = WaitingObservable.shared
    @ObservedObject private var groups = TopicGroupStore.shared
    @ObservedObject private var fold = SectionFold.shared
    @State private var editingGroups = false
    /// The topic whose row asked for a sheet. Held here, like the open topic: what a row holds itself closes when the list
    /// moves that row, and a new group, a setting or a message can do that.
    @State private var newGroupTopic: Subscription?
    @State private var settingsTopic: Subscription?
    @State private var muteTopic: Subscription?
    @State private var unsubscribeTopic: Subscription?
    /// The order the rows had when the Unsubscribe question opened. A message that re-sorted the list moved the row the
    /// question hangs on, which closed it or left it pointing at another row; the rows keep their places until it's answered.
    @State private var heldOrder: [NSManagedObjectID]?
    @AppStorage(TopicServerAddressPolicy.preferenceKey) private var showServerAddresses = TopicServerAddressPolicy.defaultValue
    @State private var showingAddDialog = false
    @State private var handledTopicLink = false
    @State private var openedSubscription: Subscription?
    /// The row that is grey in one column: the open topic's, and for a moment after Back the one just left.
    @State private var greyTopic: Subscription?
    /// When the grey began to fade: the person went back. Nil while the topic is open.
    @State private var greyFadeStart: Date?
    /// The topic a link opened was left again, so its message doesn't open a second time.
    @State private var leftLinkedTopic = false
    @State private var columns = ColumnCount()
    
    private var subscriptionManager: SubscriptionManager {
        return SubscriptionManager(store: store)
    }
    
    @ObservedObject private var invites = TopicInviteCenter.shared

    var body: some View {
        let _ = columns.two = twoPanes
        PaneStack(two: twoPanes, showing: openedSubscription?.objectID) {
            subscriptionList
                .refreshable {
                    await pollSubscriptions(manual: true)
                }
        } detail: {
            if let openedSubscription {
                NotificationListView(subscription: openedSubscription, openMessageSequence: linkedMessage(in: openedSubscription))
            } else {
                PanePlaceholder(symbol: "number", text: String(localized: "No topic selected"))
            }
        }
        // On the tab, not on the list: the first topic turns one column into two, and Add topic's second step is
        // still open then.
        .sheet(isPresented: $showingAddDialog) {
            SubscriptionAddView(isShowing: $showingAddDialog, topicLink: addTopicLink)
        }
        .sheet(isPresented: $editingGroups) { TopicGroupsView().asSheet() }
        .sheet(item: $newGroupTopic) { NewTopicGroupView(topic: $0) }
        .sheet(item: $settingsTopic) { TopicSettingsView(subscription: $0).asSheet().environmentObject(store) }
        .sheet(item: $muteTopic) { TopicMuteView(subscription: $0).asSheet() }
        .onChange(of: openedSubscription) {
            if !isLinked($0) { leftLinkedTopic = true }
            tintRow(of: $0)
        }
        .onChange(of: subscriptionsModel.subscriptions) { topics in
            if let openedSubscription, !topics.contains(openedSubscription) { self.openedSubscription = nil }
            if let settingsTopic, !topics.contains(settingsTopic) { self.settingsTopic = nil }
            if let muteTopic, !topics.contains(muteTopic) { self.muteTopic = nil }
            if let unsubscribeTopic, !topics.contains(unsubscribeTopic) { self.unsubscribeTopic = nil; heldOrder = nil }
        }
    }

    private var twoPanes: Bool { PaneLayout.isTwo(sizeClass) && !subscriptionsModel.subscriptions.isEmpty }

    private func isLinked(_ subscription: Subscription?) -> Bool {
        if case .open(let url) = linkRoute { return subscription?.urlString() == url }
        return false
    }

    /// The message a tapped notification asks for, on its own topic only: another can have one with the same id.
    private func linkedMessage(in subscription: Subscription) -> String? {
        isLinked(subscription) && !leftLinkedTopic ? openMessageSequence : nil
    }

    private func tintRow(of opened: Subscription?) {
        if let opened { greyTopic = opened; greyFadeStart = nil; return }
        guard greyTopic != nil else { return }
        let start = Date()
        greyFadeStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + OpenedRowGrey.fade + 0.05) {
            if greyFadeStart == start { greyTopic = nil; greyFadeStart = nil }
        }
    }

    /// Beside its list a topic stays open, so a tap on its row says "read" for what came in since.
    private func open(_ subscription: Subscription) {
        if openedSubscription == subscription {
            store.setRead(true, forSubscription: subscription)
        } else {
            openedSubscription = subscription
        }
    }
    
    private var subscriptionList: some View {
        VStack(spacing: 0) {
            if NotificationHealth.showsBanner(for: delegate.notificationAuthorizationStatus) {
                NotificationPermissionBanner()
            }
            topicList
        }
    }

    /// The newest waiting question per topic, so a question never hides behind a later message.
    private var waitingByTopic: [NSManagedObjectID: Notification] {
        var result: [NSManagedObjectID: Notification] = [:]
        for notification in waiting.notifications {
            guard let id = notification.subscription?.objectID, result[id] == nil else { continue }
            result[id] = notification
        }
        return result
    }

    private var topicList: some View {
        ScrollViewReader { proxy in
            rowsList
                // The chips are the list's first row: chosen further down, they would appear out of sight.
                .onChange(of: showsChips) { shows in
                    guard shows else { return }
                    DispatchQueue.main.async { withAnimation { proxy.scrollTo(Self.chipsRow, anchor: .top) } }
                }
        }
    }

    private func askToUnsubscribe(_ subscription: Subscription) {
        heldOrder = subscriptionsModel.subscriptions.map(\.objectID)
        unsubscribeTopic = subscription
    }

    private func asking(_ subscription: Subscription) -> Binding<Bool> {
        Binding(get: { unsubscribeTopic == subscription },
                set: { if !$0, unsubscribeTopic == subscription { unsubscribeTopic = nil; heldOrder = nil } })
    }

    /// The topics in the order the list shows them: held while the Unsubscribe question is up, any new one last.
    private var shownSubscriptions: [Subscription] {
        let topics = subscriptionsModel.subscriptions
        guard let heldOrder else { return topics }
        let place = Dictionary(heldOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let rank = { (index: Int, topic: Subscription) in place[topic.objectID] ?? heldOrder.count + index }
        return topics.enumerated().sorted { rank($0.offset, $0.element) < rank($1.offset, $1.element) }.map(\.element)
    }

    private static let chipsRow = "topic-group-chips"
    private static let rowInsets = EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16)
    private var showsChips: Bool { groups.book.display == .chips && !groups.book.groups.isEmpty }

    private var rowsList: some View {
        List {
            // Invitations (topic-v1, 1.40) sit on top while any wait.
            TopicInvitationsSection()
            Section {
                topicRows
            } header: {
                if !invites.pending.isEmpty { Text(String(localized: "Topics")) }
            }
        }
        // This link lives outside the lazy List rows, so a notification can open any topic and a row that moves can't close it.
        .background(Group {
            if !twoPanes {
                NavigationLink(isActive: Binding(
                    get: { openedSubscription != nil },
                    // One column turning into two takes this link away, which is not the person going back.
                    set: { if !$0, !columns.two { openedSubscription = nil } }
                )) {
                    if let subscription = openedSubscription {
                        NotificationListView(subscription: subscription, openMessageSequence: linkedMessage(in: subscription))
                    }
                } label: {
                    EmptyView()
                }
                .hidden()
            }
        })
        .listStyle(PlainListStyle())
        .modifier(ReadableCardWidth())
        .navigationTitle(String(localized: "Topics"))
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) { AccountToolbarButton() }
            ToolbarItem(placement: .navigationBarTrailing) {
                if subscriptionsModel.subscriptions.isEmpty { ScanTopicButton() }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                if !groups.book.groups.isEmpty && !subscriptionsModel.subscriptions.isEmpty {
                    TopicGroupsMenu(groups: groups) { editingGroups = true }
                }
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    self.showingAddDialog = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(String(localized: "Add topic"))
            }
        }
        .overlay(Group {
            if subscriptionsModel.subscriptions.isEmpty {
                FirstRunView()
            }
        })
        .overlay(MarkAllReadUndoSlot())
        .onAppear {
            if let linkRoute, !handledTopicLink {
                handledTopicLink = true
                switch linkRoute {
                case .add: showingAddDialog = true
                case .open(let url):
                    openedSubscription = (store.getSubscriptions() ?? []).first { $0.urlString() == url }
                }
            }
        }
    }

    /// The topics as the person shows their groups (`TopicListLayout`): a plain list, sections that fold, or chips that filter.
    @ViewBuilder
    private var topicRows: some View {
        let ambiguousNames = TopicServerAddressPolicy.ambiguousNames(in: subscriptionsModel.subscriptions)
        let waitingByTopic = waitingByTopic
        let layout = TopicListLayout.make(shownSubscriptions, book: groups.book, filter: groups.filter) {
            TopicGroupFacts(identity: $0.groupIdentity, pinned: $0.pinned, muted: TopicMute.isQuiet(until: $0.mutedUntil, appOnly: $0.appOnly),
                            unread: subscriptionsModel.summaries[$0.objectID]?.unread ?? $0.unreadCount(),
                            waiting: waitingByTopic[$0.objectID] != nil)
        }
        if case .chips(let chips, let selected, _) = layout {
            TopicGroupChips<Subscription>(chips: chips, selected: selected) { group in withAnimation { groups.filter = group } }
                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 8, trailing: 0))
                .listRowSeparator(.hidden)
                .id(Self.chipsRow)
        }
        ForEach(layout.rows(isFolded: fold.isCollapsed)) { row in
            switch row {
            case .header(let section, let folded):
                TopicSectionHeader(id: section.id, title: section.group?.name ?? String(localized: "Other"),
                                   unread: section.unread, waiting: section.waiting, collapsed: folded)
                    .modifier(ListHeaderRow(topSpace: 10))
            case .topic(let subscription, let isFirst):
                SubscriptionItemNavView(subscription: subscription,
                                        summary: subscriptionsModel.summaries[subscription.objectID],
                                        showServerAddress: TopicServerAddressPolicy.showsAddress(
                                            name: subscription.shortDisplayName(), showAddresses: showServerAddresses,
                                            ambiguousNames: ambiguousNames),
                                        waiting: waitingByTopic[subscription.objectID],
                                        open: { open(subscription) },
                                        onNewGroup: { newGroupTopic = subscription },
                                        onSettings: { settingsTopic = subscription },
                                        onMute: { muteTopic = subscription },
                                        onUnsubscribe: { askToUnsubscribe(subscription) },
                                        askingToUnsubscribe: asking(subscription))
                    .openedRow(selected: openedSubscription == subscription, twoPanes: twoPanes,
                               grey: greyTopic == subscription ? OpenedRowGrey(fadeStart: greyFadeStart) : nil, insets: Self.rowInsets)
                    // A rule above the first row read as an underline on the large title, or on a group's header.
                    .listRowSeparator(isFirst ? .hidden : .automatic, edges: .top)
                    .listRowInsets(Self.rowInsets)
            }
        }
    }

    private var addTopicLink: TopicLink? {
        if case .add(let link) = linkRoute { return link }
        return nil
    }

    @MainActor
    private func pollSubscriptions(manual: Bool) async {
        await subscriptionManager.pollAll(store.getSubscriptions() ?? [], manual: manual)
    }
}

/// Whether the list shows two panes right now, for a closure made while it showed one.
private final class ColumnCount {
    var two = false
}

struct SubscriptionItemNavView: View {
    @EnvironmentObject private var store: Store
    @ObservedObject var subscription: Subscription
    let summary: Store.SubscriptionSummary?
    var showServerAddress: Bool = false
    /// The topic's newest question waiting on you, shown in the preview instead of the newest message.
    var waiting: Notification? = nil
    let open: () -> Void
    let onNewGroup: () -> Void
    let onSettings: () -> Void
    let onMute: () -> Void
    let onUnsubscribe: () -> Void
    /// The question hangs on the row, so on an iPad or a Mac it points at it; the list holds it open.
    @Binding var askingToUnsubscribe: Bool
    @State private var shareRequest: ShareRequest?
    
    private var subscriptionManager: SubscriptionManager {
        return SubscriptionManager(store: store)
    }
    
    var body: some View {
        if #available(iOS 15.0, *) {
            subscriptionRow
                .shareSheet($shareRequest)
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    // Mirrors Messages: swipe right to toggle read state, and a full swipe commits
                    // it without waiting for a tap.
                    Button {
                        toggleRead()
                    } label: {
                        readLabel(swipe: true)
                    }
                    .tint(Color("BrandControlFill"))

                    Button {
                        togglePinned()
                    } label: {
                        pinLabel(swipe: true)
                    }
                    .tint(PinBadge.tint)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    // Swipes take the filled symbols; indigo is Messages' hide-alerts colour, where
                    // grey read as a disabled action.
                    Button(action: onMute) {
                        Label(TopicMute.actionTitle(subscription), systemImage: AppSymbol.mute(swipe: true))
                    }
                    .tint(.indigo)
                    // Named for what it does: the confirmation is "Unsubscribe", and a swipe that
                    // said "Delete" read as deleting messages, not leaving the topic.
                    Button(role: .destructive, action: onUnsubscribe) {
                        Label(String(localized: "Unsubscribe"), systemImage: AppSymbol.unsubscribe(swipe: true))
                    }
                    // The app-wide tint overrides the destructive role in swipe actions; keep it red.
                    .tint(.red)
                }
                // Long-press offers the same actions for anyone who never tries a swipe. A blind
                // setup test looked for pin here, found nothing and concluded the app had none.
                // Frequent first, then the topic's alert settings, then leaving it.
                .contextMenu {
                    Section {
                        Button {
                            toggleRead()
                        } label: {
                            readLabel(swipe: false)
                        }
                        Button {
                            togglePinned()
                        } label: {
                            pinLabel(swipe: false)
                        }
                        Button {
                            shareRequest = .topic(subscription, store: store)
                        } label: {
                            Label(String(localized: "Share topic"), systemImage: AppSymbol.share)
                        }
                    }
                    Section {
                        TopicMuteButton(subscription: subscription, action: onMute)
                        MoveToGroupMenu(groups: .shared, subscription: subscription, onNewGroup: onNewGroup)
                        TopicSettingsButton(action: onSettings)
                    }
                    Section {
                        Button(role: .destructive, action: onUnsubscribe) {
                            Label(String(localized: "Unsubscribe"), systemImage: AppSymbol.unsubscribe())
                        }
                    }
                }
        } else {
            subscriptionRow
        }
    }

    /// Flip the whole topic's read state, with the same light impact Messages gives when a full
    /// swipe commits. SwiftUI hands us one callback for both the tap and the full swipe, so the
    /// haptic fires for either — there is no API to distinguish them.
    private func toggleRead() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if subscription.hasUnread() {
            store.setRead(true, forSubscription: subscription)
        } else {
            // Only the newest message comes back unread — see Store.markMostRecentUnread.
            store.markMostRecentUnread(subscription: subscription)
        }
    }
    
    private func readLabel(swipe: Bool) -> some View {
        // From the summary, not `subscription.hasUnread()`. SwiftUI builds this label while
        // building the row, not when the user swipes or long-presses, and hasUnread() scans the
        // to-many relationship — which would fault every topic's whole history during list
        // rendering and undo the point of the aggregate. `toggleRead()` still asks the object
        // directly: by then the user has acted and a fresh authoritative read is worth one fault.
        let unread = (summary?.unread ?? subscription.unreadCount()) > 0
        return Label(unread ? String(localized: "Mark read") : String(localized: "Mark unread"),
                     systemImage: unread ? AppSymbol.markRead(swipe: swipe) : AppSymbol.markUnread(swipe: swipe))
    }

    private func pinLabel(swipe: Bool) -> some View {
        Label(subscription.pinned ? String(localized: "Unpin") : String(localized: "Pin"),
              systemImage: subscription.pinned ? AppSymbol.unpin(swipe: swipe) : AppSymbol.pin(swipe: swipe))
    }

    private func togglePinned() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        store.setPinned(!subscription.pinned, forSubscription: subscription)
    }

    private var subscriptionRow: some View {
        SubscriptionItemRowView(subscription: subscription, summary: summary, showServerAddress: showServerAddress,
                                waiting: waiting)
        .modifier(PaneRowTap(open: open))
        .accessibilityElement(children: .combine)
        .confirmationDialog(String(localized: "Unsubscribe from \(subscription.shortDisplayName())?"),
                            isPresented: $askingToUnsubscribe, titleVisibility: .visible) {
            Button(String(localized: "Unsubscribe"), role: .destructive) {
                subscriptionManager.unsubscribe(subscription)
            }
        } message: {
            Text(String(localized: "Its messages are deleted from this device."))
        }
    }
}

/// A topic in the list: who (avatar and name), when, what it last said, an unread count pill
/// (muted-styled when the topic is muted), and the hand when a question is waiting.
struct SubscriptionItemRowView: View {
    @Environment(\.isListPane) private var isListPane
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject private var deliveryHealth = DeliveryHealthMonitor.shared
    @ObservedObject var subscription: Subscription
    let summary: Store.SubscriptionSummary?
    let showServerAddress: Bool
    var waiting: Notification? = nil

    init(subscription: Subscription, summary: Store.SubscriptionSummary?, showServerAddress: Bool = false,
         waiting: Notification? = nil) {
        self.subscription = subscription
        self.summary = summary
        self.showServerAddress = showServerAddress
        self.waiting = waiting
    }

    var body: some View {
        // From one aggregate for the whole list. The fallbacks keep previews and any caller
        // without a summary working; they are the old per-row faulting path and should stay unused
        // in the list itself.
        let unread = summary?.unread ?? subscription.unreadCount()
        let isMuted = TopicMute.isQuiet(until: subscription.mutedUntil, appOnly: subscription.appOnly)
        let lastNotification = summary.map { $0.lastNotification } ?? subscription.lastNotification()
        // A waiting question leads the preview, so it never hides behind a later "build passed".
        let shown = waiting ?? lastNotification
        let lastTime = summary.map { $0.lastTime } ?? subscription.lastNotification().map { $0.time }
        let lastDateTime = lastTime.map { Notification.topicListTime(for: Date(timeIntervalSince1970: TimeInterval($0))) }
        HStack(alignment: .top, spacing: 12) {
            TopicAvatar(name: subscription.shortDisplayName(), address: subscription.urlString(),
                        subscriptionIdentity: subscription.iconIdentity,
                        iconUrl: lastNotification?.iconUrl(),
                        surface: .topicRow)
            // 4, not 2, between name and preview: at 2 the rows read dense (operator, 2026-11-16).
            VStack(alignment: .leading, spacing: 4) {
                if sizeCategory.isAccessibilityCategory {
                    // At accessibility sizes the name gets its own lines and the time + count pill sit below.
                    nameLine.lineLimit(3)
                    if lastDateTime != nil || unread > 0 {
                        HStack(alignment: .center, spacing: 8) {
                            if let lastDateTime { timeText(lastDateTime, unread: unread > 0, muted: isMuted) }
                            if unread > 0 {
                                UnreadBadge(count: unread, muted: isMuted)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        nameLine.lineLimit(1)
                        Spacer(minLength: 8)
                        if let lastDateTime { timeText(lastDateTime, unread: unread > 0, muted: isMuted) }
                        if !isListPane { RowAccessoryGlyph() }
                    }
                }
                if showServerAddress {
                    // Only when two topics share a name (or the user asked for addresses).
                    Text(subscription.shortUrlString())
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(Text(String(localized: "on \(subscription.serverHost())")))
                }
                if sizeCategory.isAccessibilityCategory {
                    if let shown {
                        preview(shown, waiting: waiting != nil, unread: unread > 0, muted: isMuted)
                            .font(.subheadline)
                            .lineLimit(2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityIdentifier("topic-row-preview")
                    }
                } else if shown != nil || unread > 0 {
                    HStack(alignment: .top, spacing: 8) {
                        if let shown {
                            preview(shown, waiting: waiting != nil, unread: unread > 0, muted: isMuted)
                                .font(.subheadline)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .accessibilityIdentifier("topic-row-preview")
                        } else {
                            Spacer(minLength: 0)
                        }
                        if unread > 0 {
                            UnreadBadge(count: unread, muted: isMuted)
                                .accessibilityHidden(true)
                        }
                    }
                }
                if let health = deliveryHealth.topics[subscription.objectID.uriRepresentation().absoluteString],
                   let label = health.failure == .unauthorized
                    ? TopicLoginCopy.rowLabel(hasLogin: TopicLoginCopy.hasLogin(baseUrl: subscription.baseUrl, store: .shared),
                                              server: shortUrl(url: subscription.baseUrl ?? ""))
                    : health.label {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        if health.needsAttention {
                            Image(systemName: "exclamationmark.triangle")
                                .accessibilityHidden(true)
                        }
                        Text(label).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                }
            }
            .modifier(SeparatorUnderText())
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityValue(unread > 0 ? String(localized: "\(unread) unread") : "")
    }

    private var nameLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text(subscription.shortDisplayName()).font(.headline)
            if subscription.pinned {
                Image(systemName: "pin.fill").font(.footnote).foregroundColor(.secondary)
                    .accessibilityLabel(Text(String(localized: "Pinned")))
            }
            if subscription.appOnly {
                Image(systemName: "bell.slash.fill").font(.footnote).foregroundColor(.secondary)
                    .accessibilityLabel(Text(TopicMute.appOnlyLabel))
                    .accessibilityIdentifier("topic-row-app-only")
            } else if TopicMute.isMuted(until: subscription.mutedUntil) {
                Image(systemName: "bell.slash.fill").font(.footnote).foregroundColor(.secondary)
                    .accessibilityLabel(Text(String(localized: "Muted")))
            }
        }
    }

    private func timeText(_ value: String, unread: Bool, muted: Bool) -> some View {
        Text(value)
            .font(.subheadline)
            .foregroundColor(unread && !muted ? InboxColor.ink : .secondary)
            .lineLimit(1)
            // The timestamp keeps its full width and the topic name yields instead (ntfy#1205): a
            // name reads fine truncated, a clipped clock does not.
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
    }

    /// Title, a dash, then the body, led by the waiting hand, a priority mark, or the orange
    /// "Not encrypted" mark when the message came without the topic's password.
    private func preview(_ notification: Notification, waiting: Bool, unread: Bool, muted: Bool) -> Text {
        var text = Text("")
        if waiting {
            text = text + mark("hand.raised.fill", InboxColor.ink, String(localized: "Waiting on you")) + Text(" ")
        }
        if notification.priority == 5 {
            text = text + mark("exclamationmark.2", .red, String(localized: "Urgent")) + Text(" ")
        } else if notification.priority == 4 {
            text = text + mark("exclamationmark", .orange, String(localized: "High priority")) + Text(" ")
        }
        if notification.previewIsMarkedNotEncrypted {
            text = text + mark("lock.open", InboxColor.warning, "")
                + Text(" " + String(localized: "Not encrypted") + " · ").foregroundColor(InboxColor.warning)
        }
        if notification.encryptionState == .locked {
            return text + Text(notification.formatMessage()).foregroundColor(.secondary)
        }
        let display = notification.display
        let plainBody = String(renderMessageBody(display.body, contentType: display.markdown ? "text/markdown" : nil).characters)
            .components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        let words = [display.title, plainBody.isEmpty ? nil : plainBody].compactMap { $0 }.joined(separator: " – ")
        return text + Text(words).foregroundColor(unread && !muted ? .primary : .secondary)
    }

    /// A symbol inside the preview. VoiceOver would otherwise read its drawing ("Block" for the hand).
    private func mark(_ symbol: String, _ color: Color, _ spoken: String) -> Text {
        Text(Image(systemName: symbol)).foregroundColor(color).accessibilityLabel(Text(spoken))
    }
}

/// The row's separator starts under the name, past the avatar, as in Messages.
private struct SeparatorUnderText: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 16.0, *) {
            content.alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        } else {
            content
        }
    }
}

/// Count pill for unread messages. Capsule rather than a strict circle so multi-digit
/// counts stay legible instead of squashing, matching how iOS Mail/Messages counts grow.
/// Caps at 999+ and uses a muted neutral fill when the topic is muted.
struct UnreadBadge: View {
    static let displayCap = 999

    enum Style: Equatable {
        case active
        case muted
    }

    let count: Int
    var muted: Bool = false

    @ScaledMetric(relativeTo: .caption) private var minWidth: CGFloat = 22
    @ScaledMetric(relativeTo: .caption) private var horizontalPadding: CGFloat = 7
    @ScaledMetric(relativeTo: .caption) private var verticalPadding: CGFloat = 2.5

    // White (Ink) count text is 4.68:1 on the top and 5.48:1 on the bottom stop, in either appearance.
    private static let top = Color("UnreadBadgeTop")
    private static let bottom = Color("UnreadBadgeBottom")

    var style: Style { muted ? .muted : .active }

    static func formattedLabel(for count: Int, locale: Locale = .current) -> String {
        guard count > 0 else { return "" }
        if count > displayCap {
            return String(localized: "999+", comment: "Unread badge cap when a topic has more than 999 unread messages")
        }
        return count.formatted(.number.locale(locale))
    }

    private var label: String { Self.formattedLabel(for: count) }

    var body: some View {
        Text(label)
            .font(.caption.weight(.bold).monospacedDigit())
            .foregroundColor(muted ? Color(MonogramColor.topicLetter) : Color("Ink"))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(minWidth: minWidth)
            .background(badgeBackground)
            .layoutPriority(1)
            .accessibilityLabel(Text(String(localized: "\(count) unread")))
    }

    @ViewBuilder
    private var badgeBackground: some View {
        if muted {
            Capsule().fill(Color(MonogramColor.topicFill))
        } else {
            Capsule().fill(
                LinearGradient(
                    gradient: Gradient(colors: [Self.top, Self.bottom]),
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
    }
}

/// Marks a pinned topic ahead of its name: a tilted pin in a warm gradient, the colour iOS uses for
/// pins in Messages and Mail, so it reads as "pinned" at a glance alongside the emerald
/// unread badge. Sized from the headline font so it scales with Dynamic Type alongside the name.
struct PinBadge: View {
    static let tint = Color(red: 0.96, green: 0.55, blue: 0.13)
    private static let top = Color(red: 1.0, green: 0.74, blue: 0.25)

    var body: some View {
        Image(systemName: "pin.fill")
            .font(.subheadline.weight(.semibold))
            .rotationEffect(.degrees(45))
            .foregroundColor(Self.tint)
            .overlay(
                LinearGradient(gradient: Gradient(colors: [Self.top, Self.tint]),
                               startPoint: .top, endPoint: .bottom)
                    .mask(
                        Image(systemName: "pin.fill")
                            .font(.subheadline.weight(.semibold))
                            .rotationEffect(.degrees(45))
                    )
            )
            .accessibilityLabel(Text(String(localized: "Pinned")))
    }
}

struct SubscriptionListView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview // Store.previewEmpty
        SubscriptionListView()
            .environment(\.managedObjectContext, store.context)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}

enum TopicServerAddressPolicy {
    static let preferenceKey = "showTopicServerAddresses"
    /// Off: every row carried the same host. Shown only where two topics share a name (A1).
    static let defaultValue = false

    static func ambiguousNames(in subscriptions: [Subscription]) -> Set<String> {
        let groups = Dictionary(grouping: subscriptions) { $0.shortDisplayName().lowercased() }
        return Set(groups.compactMap { name, topics in
            Set(topics.map { $0.urlString() }).count > 1 ? name : nil
        })
    }

    static func showsAddress(name: String, showAddresses: Bool = defaultValue, ambiguousNames: Set<String>) -> Bool {
        showAddresses || ambiguousNames.contains(name.lowercased())
    }
}
