// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Combine
import CoreData
import SwiftUI

/// The first tab (DECISION change 9): the questions agents are blocked on, then everything the
/// agents said, newest first, across every topic that isn't muted.
struct InboxView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var delegate: AppDelegate
    @Environment(\.horizontalSizeClass) private var sizeClass
    @ObservedObject private var waiting = WaitingObservable.shared
    @StateObject private var activity = NotificationsObservable(scope: .activity)
    @State private var confirmDeleteActivity = false
    @StateObject private var subscriptions = TopicsObservable()
    @State private var opened: OpenedMessage?
    @State private var showAllWaiting = false
    @State private var showCopied = false
    /// A row the arrow keys moved to, brought into view.
    @State private var scrollTo: NSManagedObjectID?
    @ObservedObject private var fold = SectionFold.shared
    @ObservedObject private var deliveryHealth = DeliveryHealthMonitor.shared
    @ObservedObject private var tipCard = TipCard.shared
    @State private var tipPageOpen = false

    /// Three questions on iPhone keep Activity in reach; iPad has room for five (DECISION change 3).
    private var waitingCap: Int { sizeClass == .regular ? 5 : 3 }

    private var canMarkAllRead: Bool { delegate.unreadCount > 0 }

    var body: some View {
        PaneStack(two: twoPanes, showing: opened?.paneID) {
            content
                .navigationTitle(String(localized: "Inbox"))
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) { AccountToolbarButton() }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        if canMarkAllRead {
                            InboxToolbarMarkAllReadButton(action: markAllRead)
                        } else if subscriptions.subscriptions.isEmpty {
                            ScanTopicButton()
                        }
                    }
                }
                .modifier(ClearWaitingConfirm())
                .modifier(InboxLinks(enabled: !twoPanes, opened: $opened, showAllWaiting: $showAllWaiting))
        } detail: {
            MessagePane(opened: opened)
        }
        .modifier(PaneKeys(enabled: twoPanes, move: move, delete: deleteOpened))
        .modifier(TipCardHost(pageOpen: $tipPageOpen))
        .onAppear(perform: openFirst)
        .onChange(of: twoPanes) { _ in openFirst() }
        .onChange(of: rows) { [rows] now in
            if let opened, opened.isDeleted {
                show(PaneSelection.replacement(for: opened.notification.objectID, in: rows, now: now), chosen: false)
            }
            openFirst()
        }
    }

    /// With nothing to list, the first-run page or the empty one has the whole window.
    private var twoPanes: Bool {
        PaneLayout.isTwo(sizeClass) && !(waiting.notifications.isEmpty && activity.notifications.isEmpty)
    }

    /// Every message once, in the order the list shows them: a waiting question is in Activity too.
    private var messages: [Notification] {
        waiting.notifications + activity.notifications.filter { !waiting.contains($0) }
    }
    private var rows: [NSManagedObjectID] { twoPanes ? messages.map(\.objectID) : [] }

    /// Two panes are never half empty: the newest question waiting, otherwise the newest message.
    private func openFirst() {
        guard twoPanes, opened == nil || opened?.isDeleted == true else { return }
        show(rows.first, chosen: false)
    }

    private func show(_ id: NSManagedObjectID?, chosen: Bool) {
        opened = messages.first { $0.objectID == id }.map { OpenedMessage(notification: $0, chosen: chosen) }
    }

    private func open(_ notification: Notification, focusReply: Bool) {
        // Opening the open message again keeps its page, with whatever is typed on it.
        if twoPanes, !focusReply, opened?.notification == notification {
            opened?.chosen = true
            if !notification.read { store.setRead(true, forNotification: notification) }
        } else {
            opened = OpenedMessage(notification: notification, focusReply: focusReply)
        }
    }

    private func isOpen(_ notification: Notification) -> Bool {
        twoPanes && opened?.notification == notification
    }

    private func move(_ step: Int) {
        let visible = (fold.isCollapsed(SectionFold.waiting) ? [] : Array(waiting.notifications.prefix(shownWaiting)))
            + (fold.isCollapsed(SectionFold.activity) ? [] : activity.notifications.filter { !waiting.contains($0) })
        guard let next = PaneSelection.moved(from: opened?.notification.objectID, by: step, in: visible.map(\.objectID)) else { return }
        show(next, chosen: true)
        scrollTo = next
    }

    private func deleteOpened() {
        guard let opened, !opened.isDeleted else { return }
        MessageDeleteUndo.shared.delete([opened.notification])
    }

    /// On the iPad's narrow left pane the rest open in place, so the message beside them stays.
    private var shownWaiting: Int { showAllWaiting && twoPanes ? Int.max : waitingCap }

    @ViewBuilder private var content: some View {
        if waiting.notifications.isEmpty && activity.notifications.isEmpty {
            if subscriptions.subscriptions.isEmpty {
                FirstRunView()
            } else if InboxUnreachable.title(subscriptions.subscriptions, health: deliveryHealth.topics) != nil {
                list
            } else {
                emptyInbox
            }
        } else {
            list
        }
    }

    /// Not under a line that says a server can't be reached: that is no moment to ask for anything.
    private var showsTipCard: Bool {
        tipCard.showing && InboxUnreachable.title(subscriptions.subscriptions, health: deliveryHealth.topics) == nil
    }

    private var emptyInbox: InboxEmptyState {
        InboxEmptyState(symbol: "tray", title: String(localized: "No messages yet"),
                        message: String(localized: "Messages to all your topics show up here, newest first."))
    }

    private var list: some View {
        ScrollViewReader { proxy in
            rowsList.onChange(of: scrollTo) { id in
                guard let id else { return }
                withAnimation { proxy.scrollTo(id) }
                scrollTo = nil
            }
        }
    }

    private var rowsList: some View {
        List {
            if let unreachable = InboxUnreachable.title(subscriptions.subscriptions, health: deliveryHealth.topics) {
                InboxUnreachableRow(title: unreachable, refresh: refreshInbox)
                if waiting.notifications.isEmpty && activity.notifications.isEmpty {
                    emptyInbox.contents
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                }
            }
            if !waiting.notifications.isEmpty {
                FoldHeader(fold: fold, id: SectionFold.waiting, title: String(localized: "Waiting on you"),
                           symbol: "hand.raised.fill", count: waiting.notifications.count, identifier: "waiting-header",
                           accessory: AnyView(ClearWaitingMoreButton()))
                    .modifier(ClearWaitingMenu())
                    .modifier(ListHeaderRow())
                if !fold.isCollapsed(SectionFold.waiting) {
                    ForEach(waiting.notifications.prefix(shownWaiting), id: \.objectID) { notification in
                        WaitingRow(notification: notification) { focus in open(notification, focusReply: focus) }
                        .modifier(CardRowInsets())
                        .modifier(NotNeededSwipe(notification: notification))
                        .paneRow(selected: isOpen(notification))
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    if waiting.notifications.count > shownWaiting {
                        Button {
                            showAllWaiting = true
                        } label: {
                            HStack {
                                Text(String(localized: "Show all \(waiting.notifications.count)"))
                                    .foregroundColor(InboxColor.ink)
                                Spacer()
                                RowAccessoryGlyph()
                            }
                        }
                        .accessibilityIdentifier("waiting-show-all")
                    }
                }
            }
            if showsTipCard {
                TipCardRow(leaveTip: {
                    withAnimation { tipCard.answer() }
                    tipPageOpen = true
                }, decline: { withAnimation { tipCard.answer() } })
                    .modifier(CardRowInsets())
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            if !activity.notifications.isEmpty {
                // Activity heads the days; folding it folds every day under it.
                FoldHeader(fold: fold, id: SectionFold.activity, title: String(localized: "Activity"),
                           identifier: "activity-header", accessory: AnyView(activityMore))
                    .contextMenu { activityActions }
                    .environment(\.foldHeaderAction, canMarkAllRead
                                 ? FoldHeaderAction(name: String(localized: "Mark all read"), run: markAllRead)
                                 : nil)
                    .modifier(ListHeaderRow(topSpace: waiting.notifications.isEmpty && !showsTipCard ? 0 : 16))
                if !fold.isCollapsed(SectionFold.activity) {
                    let days = Notification.groupedByDay(activity.notifications, date: { $0.date() })
                    ForEach(days, id: \.day) { group in
                        DayHeaderRow(day: group.day)
                        ForEach(group.items, id: \.objectID) { notification in
                            StableRow(key: MessageRowKey(notification: notification, panes: twoPanes)) {
                                MessageCard(notification: notification, showsTopic: true, defersToWaiting: true,
                                            open: { focus in open(notification, focusReply: focus) },
                                            onCopy: copied)
                                    .modifier(CardRowInsets())
                                    .modifier(MessageRowActions(notification: notification, onCopy: copied))
                            }
                            .equatable()
                            .paneRow(selected: isOpen(notification) && !waiting.contains(notification))
                        }
                    }
                    if activity.hasOlder {
                        Button(NotificationHistoryStrings.loadOlder) { activity.loadOlder() }
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        // One level of inset (operator, 2026-11-17): rows run edge to edge with hairlines between
        // them, as in Mail, instead of cards inside the screen's margins.
        .listStyle(.plain)
        .modifier(ReadableCardWidth())
        .animation(.default, value: waiting.notifications.map(\.objectID))
        .animation(.default, value: showsTipCard)
        .refreshable { await refreshInbox() }
        .overlay(Group {
            if showCopied {
                CopiedToast()
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        })
    }

    private func refreshInbox() async {
        await SubscriptionManager(store: store).pollAll(store.getSubscriptions() ?? [], manual: true)
    }

    private var activityMore: some View {
        Menu { activityActions } label: {
            Image(systemName: "ellipsis.circle")
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(minWidth: 44, minHeight: FoldHeaderAccessibility.minimumHitHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "More for Activity"))
        .accessibilityIdentifier("activity-more")
        .disabled(!canMarkAllRead && activity.notifications.isEmpty)
        .modifier(DeleteActivityConfirmation(isPresented: $confirmDeleteActivity))
    }

    @ViewBuilder private var activityActions: some View {
        markAllReadItem.disabled(!canMarkAllRead)
        if !activity.notifications.isEmpty {
            Button(role: .destructive) { confirmDeleteActivity = true } label: {
                Label(String(localized: "Delete all"), systemImage: AppSymbol.delete())
            }
            .accessibilityIdentifier("inbox-delete-all")
        }
    }

    private var markAllReadItem: some View {
        Button(action: markAllRead) {
            Label(String(localized: "Mark all read"), systemImage: AppSymbol.markRead())
        }
        .accessibilityIdentifier("inbox-mark-all-read")
    }

    private func markAllRead() {
        withAnimation { MarkAllReadUndo.shared.markAllRead() }
    }

    private func copied() {
        withAnimation { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { withAnimation { showCopied = false } }
    }
}

/// One column's pages: the message, and the rest of Waiting on you.
private struct InboxLinks: ViewModifier {
    let enabled: Bool
    @Binding var opened: OpenedMessage?
    @Binding var showAllWaiting: Bool

    func body(content: Content) -> some View {
        if enabled {
            content
                .modifier(MessagePageLink(opened: $opened))
                .background(NavigationLink(isActive: $showAllWaiting) { WaitingAllView() } label: { EmptyView() }.hidden())
        } else {
            content
        }
    }
}

/// The Activity menu anchors this to its ellipsis. The Mac command can also ask from another tab.
struct DeleteActivityConfirmation: ViewModifier {
    @EnvironmentObject private var store: Store
    @Binding var isPresented: Bool

    func body(content: Content) -> some View {
        content.confirmationDialog(String(localized: "Delete all messages?"),
                                   isPresented: $isPresented, titleVisibility: .visible) {
            Button(String(localized: "Delete"), role: .destructive) { store.deleteAllActivity() }
        } message: {
            Text(deletesQuestions
                 ? String(localized: "Every message in Activity is deleted from this device, including the questions waiting for your answer. This can't be undone.")
                 : String(localized: "Every message in Activity is deleted from this device. This can't be undone."))
        }
    }

    /// An unanswered question is a message in Activity too, so it goes with the rest; a muted topic's stays.
    private var deletesQuestions: Bool {
        WaitingObservable.shared.notifications.contains {
            !TopicMute.isQuiet(until: $0.subscription?.mutedUntil, appOnly: $0.subscription?.appOnly ?? false)
        }
    }
}

/// A server the app can't reach, said in the Inbox too (K1, 2026-12-07). Before, only the Topics tab
/// said "Can't reach the server"; the Inbox showed the old messages, or "No messages yet", as if all
/// was well (L1 F4). Muted topics count: their messages are missing from Activity all the same.
enum InboxUnreachable {
    static func title(_ subscriptions: [Subscription], health: [String: TopicDeliveryHealth]) -> String? {
        let hosts = Set(subscriptions.compactMap { subscription -> String? in
            guard health[subscription.objectID.uriRepresentation().absoluteString]?.failure == .unreachable,
                  let baseUrl = subscription.baseUrl.map(HostedServer.publicURL) else { return nil }
            guard let url = URL(string: baseUrl), let host = url.host else { return baseUrl }
            return url.port.map { "\(host):\($0)" } ?? host
        })
        switch hosts.count {
        case 0: return nil
        case 1: return String(localized: "Can't reach \(hosts.first!)", comment: "Inbox notice. The value is a server's host name, such as ntfy.sh.")
        default: return String(localized: "Can't reach \(hosts.count) servers", comment: "Inbox notice when several servers are down.")
        }
    }
}

struct InboxUnreachableRow: View {
    let title: String
    let refresh: () async -> Void
    @Environment(\.dynamicTypeSize) private var size
    @State private var retrying = false

    var body: some View {
        HStack(spacing: 8) {
            if !size.isAccessibilitySize {
                Image(systemName: "wifi.exclamationmark")
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("inbox-unreachable")
            Button {
                guard !retrying else { return }
                retrying = true
                Task {
                    await refresh()
                    retrying = false
                }
            } label: {
                Text("Retry")
                    .opacity(retrying ? 0 : 1)
                    .overlay { if retrying { ProgressView() } }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(retrying)
            .fixedSize()
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// One-tap Mark all read button in the Inbox navigation bar (#87). Uses the app's canonical
/// uncircled `AppSymbol.markRead()` (`envelope.open`) so it matches the Activity menu item and
/// fits inside the native glass toolbar capsule on iOS 26/27, iPadOS, and Mac.
struct InboxToolbarMarkAllReadButton: View {
    static let symbolName = AppSymbol.markRead()
    static let identifier = "inbox-toolbar-mark-all-read"
    static var label: String { String(localized: "Mark all read") }
    static var hint: String { String(localized: "Marks every unread message across all topics as read") }

    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: Self.symbolName)
        }
        .help(Self.label)
        .accessibilityLabel(Self.label)
        .accessibilityHint(Self.hint)
        .accessibilityIdentifier(Self.identifier)
        .hoverEffect(.automatic)
    }
}

/// "Not needed": the person's way to take a question out of Waiting when the agent got its
/// answer some other way (DIRECTIONS 1.6).
///
/// The swipe button hides its SwiftUI accessibility representation so VoiceOver gets only the
/// single `UISwipeActionsConfiguration` rotor entry from UIKit's `UICollectionViewListCell`.
/// Without this, iOS 27 merges SwiftUI's own swipe action with the cell's action and lists
/// "Not needed" twice on every waiting row.
struct NotNeededSwipe: ViewModifier {
    let notification: Notification

    func body(content: Content) -> some View {
        content.swipeActions(edge: .trailing) {
            Button {
                withAnimation { WaitingObservable.shared.dismiss(notification) }
            } label: {
                Label(String(localized: "Not needed"), systemImage: "xmark")
            }
            .tint(.gray)
            .accessibilityHidden(true)
        }
    }
}

/// Every waiting question, past the Inbox's cap.
struct WaitingAllView: View {
    @ObservedObject private var waiting = WaitingObservable.shared
    @State private var opened: OpenedMessage?

    var body: some View {
        List {
            Section(header: WaitingHeader(count: waiting.notifications.count).modifier(ClearWaitingMenu())) {
                ForEach(waiting.notifications, id: \.objectID) { notification in
                    WaitingRow(notification: notification) { focus in
                        opened = OpenedMessage(notification: notification, focusReply: focus)
                    }
                    .modifier(CardRowInsets())
                    .modifier(NotNeededSwipe(notification: notification))
                }
            }
        }
        .listStyle(.plain)
        .modifier(ReadableCardWidth())
        .animation(.default, value: waiting.notifications.map(\.objectID))
        .navigationTitle(String(localized: "Waiting on you"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if !waiting.notifications.isEmpty {
                    ClearWaitingToolbarButton()
                }
            }
        }
        .modifier(ClearWaitingConfirm())
        .modifier(MessagePageLink(opened: $opened))
    }
}

/// "Clear all" on the Waiting on you header (operator, 2026-11-19): touch and hold the header (on a
/// Mac, right-click or click and hold), or the VoiceOver action. Questions approved elsewhere, by
/// code, or past their window pile up with nothing telling the app; this takes them all out at once,
/// after "Are you sure?" (`ClearWaitingAskBar`). Undo follows (`ClearedToast`).
struct ClearWaitingMenu: ViewModifier {
    @Environment(\.askClearWaiting) private var ask
    /// The header takes VoiceOver focus back when the question is cancelled.
    @AccessibilityFocusState private var headerFocused: Bool

    func body(content: Content) -> some View {
        content
            .contextMenu { ClearWaitingMenuItems() }
            .environment(\.foldHeaderAction, FoldHeaderAction(name: String(localized: "Clear all"),
                                                              run: { ask?.ask() }, focus: $headerFocused))
            .onReceive(ask?.$cancelled.dropFirst().eraseToAnyPublisher() ?? Empty<Int, Never>().eraseToAnyPublisher()) { _ in
                headerFocused = true
            }
    }
}

/// The menu's one destructive item. The question it opens says what clearing does.
/// No icon: the app tint would color it green beside the red title.
struct ClearWaitingMenuItems: View {
    @Environment(\.askClearWaiting) private var ask

    var body: some View {
        Button(String(localized: "Clear all"), role: .destructive) { ask?.ask() }
    }
}

/// Show all's "Clear all": a view of its own so it reads the page's `askClearWaiting`.
struct ClearWaitingToolbarButton: View {
    @Environment(\.askClearWaiting) private var ask

    var body: some View {
        Button(String(localized: "Clear all")) { ask?.ask() }
            .accessibilityIdentifier("waiting-clear-all")
    }
}

/// The open "Are you sure?" of one screen. A class handed down the environment, so asking changes no
/// environment value: only the bar that shows the question redraws, never the list under it.
///
/// It used to be a SwiftUI `.alert` on the whole List. On a Mac that becomes an AppKit window-modal
/// sheet: a new window, a modal session, the main window resigning key (which redraws every row) and
/// AppKit's key-view-loop focus search; 0.2 s to open and 0.16 s to close on a fast Mac, and the
/// 2026-11-27 seven-second freeze on a loaded one began right there.
final class ClearWaitingAsk: ObservableObject {
    /// How many were waiting when asked, so the title doesn't change under the person's finger.
    /// Nil while no question is open.
    @Published private(set) var count: Int?
    /// Counts Cancels, so the header can take VoiceOver focus back.
    @Published private(set) var cancelled = 0
    private let waiting: WaitingObservable

    init(waiting: WaitingObservable = .shared) {
        self.waiting = waiting
    }

    /// Opens the question. Nothing happens while one is already open or nothing is waiting.
    func ask() {
        let waitingNow = waiting.notifications.count
        guard count == nil, waitingNow > 0 else { return }
        count = waitingNow
    }

    /// Clear all: every question now waiting leaves, and Undo is offered.
    func confirm() {
        guard count != nil else { return }
        count = nil
        waiting.clearAll()
    }

    func cancel() {
        guard count != nil else { return }
        count = nil
        cancelled += 1
    }

    /// Closes the question without a Cancel, when Waiting empties under it.
    func close() {
        count = nil
    }
}

/// Hands each screen's `ClearWaitingAsk` to its menus and buttons.
private struct AskClearWaitingKey: EnvironmentKey {
    static let defaultValue: ClearWaitingAsk? = nil
}

extension EnvironmentValues {
    var askClearWaiting: ClearWaitingAsk? {
        get { self[AskClearWaitingKey.self] }
        set { self[AskClearWaitingKey.self] = newValue }
    }
}

/// The question every Clear all goes through (operator, 2026-11-24: "a confirmation are you sure you
/// want to clear all"): how many leave, what clearing does, a red Clear all and Cancel. Each screen
/// that offers Clear all (Inbox, Show all) holds its own, so a pushed page never asks twice. The
/// question and the Undo after it share one place at the bottom of the screen, so they never overlap.
struct ClearWaitingConfirm: ViewModifier {
    /// In `@State`, not `@StateObject`: this modifier wraps the whole List and must not redraw with it.
    @State private var ask = ClearWaitingAsk()

    func body(content: Content) -> some View {
        content
            .environment(\.askClearWaiting, ask)
            .overlay(ClearWaitingSlot(ask: ask))
    }
}

/// The bottom of the screen during a Clear all, Mark all read or Delete: the confirmation card while it is
/// open, otherwise the newest Undo toast, never two at once.
private struct ClearWaitingSlot: View {
    @ObservedObject var ask: ClearWaitingAsk
    @ObservedObject private var waiting = WaitingObservable.shared
    @ObservedObject private var markReadUndo = MarkAllReadUndo.shared
    @ObservedObject private var deleteUndo = MessageDeleteUndo.shared

    private enum Toast { case markedRead, cleared, deleted }

    private var toast: Toast? {
        let started: [(toast: Toast, at: Date?)] = [(.cleared, waiting.lastClear?.at), (.markedRead, markReadUndo.activeStarted),
                                                    (.deleted, deleteUndo.last?.at)]
        return started.filter { $0.at != nil }.max { $0.at! < $1.at! }?.toast
    }

    var body: some View {
        Group {
            if let count = ask.count {
                ClearWaitingAskBar(count: count, confirm: { withAnimation { ask.confirm() } },
                                   cancel: { withAnimation { ask.cancel() } })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if toast == .markedRead {
                MarkedAllReadToast { withAnimation { markReadUndo.undo() } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if toast == .cleared {
                ClearedToast { withAnimation { waiting.undoClear() } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if toast == .deleted {
                DeletedToast { withAnimation { deleteUndo.undo() } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 12)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.default, value: ask.count)
        .animation(.default, value: waiting.lastClear)
        .animation(.default, value: markReadUndo.activeBatchID)
        .animation(.default, value: deleteUndo.last?.at)
        .onChange(of: waiting.notifications.isEmpty) { empty in
            if empty { ask.close() }
        }
    }
}

/// "Clear all 9 questions from Waiting on you?" with what clearing does, Cancel and a red Clear all.
/// VoiceOver lands on it when it opens and stays in it; Escape (or the two-finger scrub) cancels.
/// Return does nothing: no default button, since Clear all is the destructive one.
struct ClearWaitingAskBar: View {
    let count: Int
    let confirm: () -> Void
    let cancel: () -> Void
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(ClearWaitingPrompt.title(count: count))
                    .font(.headline)
                Text(String(localized: "They leave Waiting on you on all your devices, and the agent is told. The messages stay in Activity."))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityFocused($focused)
            HStack(spacing: 12) {
                Button(action: cancel) {
                    Text(String(localized: "Cancel")).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .accessibilityIdentifier("waiting-clear-cancel")
                Button(role: .destructive, action: confirm) {
                    Text(String(localized: "Clear all")).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .accessibilityIdentifier("waiting-clear-confirm")
            }
        }
        .padding(16)
        .frame(maxWidth: 440)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
        .modifier(AbsorbsTaps(shape: RoundedRectangle(cornerRadius: 18, style: .continuous)))
        .shadow(color: .black.opacity(0.18), radius: 16, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, cancel)
        .accessibilityIdentifier("waiting-clear-ask")
        .background(EscapeKey(action: cancel).frame(width: 0, height: 0).accessibilityHidden(true))
        .onAppear {
            // After the menu's own focus change settles, or VoiceOver stays on the header.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { focused = true }
        }
    }
}

/// Escape on a hardware keyboard (iPad, Mac). `.keyboardShortcut(.cancelAction)` alone missed it on
/// iPadOS 26/27 when nothing had keyboard focus, as after a menu or a toolbar tap; this view takes first
/// responder while the question is open and answers only Escape, so Return still does nothing.
private struct EscapeKey: UIViewRepresentable {
    let action: () -> Void

    final class KeyView: UIView {
        var action: () -> Void = {}
        override var canBecomeFirstResponder: Bool { true }
        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(escape))
            escape.wantsPriorityOverSystemBehavior = true
            return [escape]
        }
        @objc private func escape() { action() }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
        }
    }

    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) { view.action = action }
}

enum ClearWaitingPrompt {
    static func title(count: Int) -> String {
        String(localized: "Clear all \(count) questions from Waiting on you?",
               comment: "Clear all confirmation title. The number is how many questions leave Waiting on you.")
    }
}

/// The visible way in: a "…" just left of the header's count opens the same menu as touch and hold.
struct ClearWaitingMoreButton: View {
    var body: some View {
        Menu { ClearWaitingMenuItems() } label: {
            Image(systemName: "ellipsis.circle")
                .font(.headline)
                .foregroundColor(.secondary)
                .frame(minWidth: 44, minHeight: FoldHeaderAccessibility.minimumHitHeight)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(String(localized: "More for Waiting on you"))
        .accessibilityIdentifier("waiting-more")
    }
}

/// Shared 6-second Undo capsule for Clear all, Mark all read and Delete, matching "Copied" styling,
/// 44 pt minimum tap target, Dynamic Type wrapping, and Mac pointer hover.
struct UndoToast: View {
    let text: String
    let undoIdentifier: String
    var announceOnAppear = true
    let undo: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(text)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Rectangle().fill(Color("Ink").opacity(0.35)).frame(width: 1, height: 16).accessibilityHidden(true)
            Button(action: undo) {
                Text(String(localized: "Undo")).fontWeight(.bold).foregroundColor(Color("Ink"))
                    .frame(minHeight: 44).contentShape(Rectangle())
            }
            .hoverEffect(.automatic)
            .accessibilityIdentifier(undoIdentifier)
        }
        .foregroundColor(Color("Ink"))
        .font(.subheadline.weight(.semibold))
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .padding(.vertical, 2)
        .background(Capsule().fill(Color("BrandFill")).padding(.vertical, 2))
        .modifier(AbsorbsTaps(shape: Capsule()))
        .accessibilityElement(children: .contain)
        .onAppear {
            if announceOnAppear { UIAccessibility.post(notification: .announcement, argument: text) }
        }
    }
}

/// A bar floating over the message list keeps every tap inside its shape. Without this, a tap on
/// its text or padding (anything but its buttons) went through to the row underneath on iOS 27,
/// so tapping "Marked all read" opened the message behind it (in-app feedback, 2026-12-03).
struct AbsorbsTaps<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        content
            .contentShape(shape)
            .onTapGesture {}
    }
}

/// "Questions cleared | Undo", in the same brand capsule as "Copied", said aloud to VoiceOver.
struct ClearedToast: View {
    let undo: () -> Void

    var body: some View {
        UndoToast(text: String(localized: "Questions cleared"), undoIdentifier: "waiting-undo-clear", undo: undo)
    }
}

/// "Marked all read | Undo", sharing the same brand capsule and bottom slot as `ClearedToast`.
struct MarkedAllReadToast: View {
    let undo: () -> Void

    var body: some View {
        UndoToast(text: String(localized: "Marked all read"),
                  undoIdentifier: "inbox-undo-mark-all-read",
                  announceOnAppear: false,
                  undo: undo)
    }
}

/// "Deleted | Undo", in the same capsule and place.
struct DeletedToast: View {
    let undo: () -> Void

    var body: some View {
        UndoToast(text: String(localized: "Deleted"), undoIdentifier: "message-undo-delete", announceOnAppear: false, undo: undo)
    }
}

/// `DeletedToast` on a screen without Clear all: a topic, Search. Waits while "Copied" has the place.
struct DeleteUndoSlot: View {
    var hidden = false
    @ObservedObject private var deleteUndo = MessageDeleteUndo.shared

    var body: some View {
        Group {
            if !hidden, deleteUndo.last != nil {
                DeletedToast { withAnimation { deleteUndo.undo() } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 12)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.default, value: deleteUndo.last?.at)
    }
}

/// Deletes messages from a list or their page at once, and for six seconds can put the last ones back,
/// from the bar or with Edit > Undo. Leaving the app needs no commit: the rows are already gone.
final class MessageDeleteUndo: ObservableObject {
    static let shared = MessageDeleteUndo()

    @Published private(set) var last: (messages: Store.DeletedMessages, at: Date)?

    private let store: Store
    private let undoManager: () -> UndoManager?
    private let announce: (String) -> Void
    private let schedule: (TimeInterval, DispatchWorkItem) -> Void
    private weak var registeredUndoManager: UndoManager?
    private var expiry: DispatchWorkItem?

    init(store: Store = .shared,
         undoManager: @escaping () -> UndoManager? = MarkAllReadUndo.keyWindowUndoManager,
         announce: @escaping (String) -> Void = { text in
             DispatchQueue.main.async { UIAccessibility.post(notification: .announcement, argument: text) }
         },
         schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         }) {
        self.store = store
        self.undoManager = undoManager
        self.announce = announce
        self.schedule = schedule
    }

    func delete(_ notifications: Set<Notification>) {
        guard let messages = store.deleteForUndo(notifications: notifications) else { return }
        finish()
        last = (messages, Date())
        announce(String(localized: "Deleted"))
        if let manager = undoManager() {
            manager.beginUndoGrouping()
            manager.registerUndo(withTarget: self) { $0.undo() }
            manager.setActionName(String(localized: "Delete"))
            manager.endUndoGrouping()
            registeredUndoManager = manager
        }
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        expiry = work
        schedule(WaitingObservable.undoWindow, work)
    }

    func undo() {
        guard let messages = close() else { return }
        store.restore(messages)
    }

    private func finish() {
        guard let messages = close() else { return }
        store.finishDeleting(messages)
    }

    private func close() -> Store.DeletedMessages? {
        expiry?.cancel()
        expiry = nil
        registeredUndoManager?.removeAllActions(withTarget: self)
        registeredUndoManager = nil
        defer { last = nil }
        return last?.messages
    }
}

/// Leaf overlay so pressing Shift-Command-U (or switching tabs inside the 6 s window) shows the
/// Mark all read Undo bar on Topics without redrawing the topic list.
struct MarkAllReadUndoSlot: View {
    @ObservedObject private var markReadUndo = MarkAllReadUndo.shared

    var body: some View {
        Group {
            if markReadUndo.activeBatchID != nil {
                MarkedAllReadToast { withAnimation { markReadUndo.undo() } }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.bottom, 12)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .animation(.default, value: markReadUndo.activeBatchID)
    }
}

/// Six-second Undo window for Mark all read across every entry point (Inbox toolbar button,
/// Activity header ••• menu / context menu / VoiceOver action, and Shift-Command-U).
///
/// Design for Undo + background/kill consistency:
/// - Core Data `read = true` commits immediately so unread dots, per-topic pills, the Inbox tab
///   badge, and the app icon badge drop to 0 with zero lag.
/// - Irreversible side effects (removing delivered Notification Center banners and sending paced
///   server clears) wait until the 6-second Undo window closes.
/// - A credential-free `MarkAllReadPendingCommit` journal is written to App Group `UserDefaults`
///   at t=0 and removed on Undo or once the commit finishes. Backgrounding/termination commits
///   immediately (with a UIKit background task), and a hard kill (SIGKILL) inside the window is
///   reconciled on the next launch via `flushPendingCommits()` so local, banner, and server state
///   are never left half-committed.
final class MarkAllReadUndo: ObservableObject {
    static let shared = MarkAllReadUndo()
    static let defaultsKey = "markAllRead.pendingCommit.v1"
    static let undoWindow: TimeInterval = WaitingObservable.undoWindow
    static let keepPendingFor: TimeInterval = WaitingRule.maxAge

    @Published private(set) var activeBatchID: UUID?
    private(set) var activeStarted: Date?
    /// Where Edit > Undo (Cmd-Z) finds this batch while the Undo bar shows: the key window's undo
    /// manager. On the Mac, Edit > Undo stayed dimmed after Mark all read before (OBSERVED 2026-12-07);
    /// the menu can't carry a Cmd-Z of the app's own, UIKit drops a command that repeats a system one.
    var undoManager: () -> UndoManager? = MarkAllReadUndo.keyWindowUndoManager
    private weak var registeredUndoManager: UndoManager?

    private var activeBatch: Store.MarkAllReadBatch?
    private var undoTimer: DispatchWorkItem?
    private var inFlightCommitIDs: Set<UUID> = []
    private var lifecycleObservers: [NSObjectProtocol] = []

    private let store: Store
    private let defaults: UserDefaults
    private let center: NotificationCenter
    private let schedule: (TimeInterval, @escaping () -> Void) -> DispatchWorkItem
    private let announce: (String) -> Void
    private let beginBackgroundTask: (@escaping () -> Void) -> UIBackgroundTaskIdentifier
    private let endBackgroundTask: (UIBackgroundTaskIdentifier) -> Void

    init(store: Store = .shared,
         defaults: UserDefaults = UserDefaults(suiteName: Store.appGroup) ?? .standard,
         center: NotificationCenter = .default,
         observeLifecycle: Bool = true,
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> DispatchWorkItem = { delay, work in
             let item = DispatchWorkItem(block: work)
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
             return item
         },
         announce: @escaping (String) -> Void = { text in
             DispatchQueue.main.async { UIAccessibility.post(notification: .announcement, argument: text) }
         },
         beginBackgroundTask: @escaping (@escaping () -> Void) -> UIBackgroundTaskIdentifier = { expiration in
             UIApplication.shared.beginBackgroundTask(withName: "MarkAllReadCommit", expirationHandler: expiration)
         },
         endBackgroundTask: @escaping (UIBackgroundTaskIdentifier) -> Void = { id in
             if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
         }) {
        self.store = store
        self.defaults = defaults
        self.center = center
        self.schedule = schedule
        self.announce = announce
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
        if observeLifecycle {
            lifecycleObservers.append(center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.commitNow(inBackground: true)
            })
            lifecycleObservers.append(center.addObserver(
                forName: UIApplication.willTerminateNotification, object: nil, queue: .main
            ) { [weak self] _ in
                self?.commitNow(inBackground: false)
            })
        }
    }

    deinit {
        undoTimer?.cancel()
        lifecycleObservers.forEach(center.removeObserver)
    }

    var persistedPendingCommits: [Store.MarkAllReadPendingCommit] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([Store.MarkAllReadPendingCommit].self, from: data) else { return [] }
        return decoded
    }

    private func savePersisted(_ items: [Store.MarkAllReadPendingCommit]) {
        if items.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(items) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private func appendPersisted(_ item: Store.MarkAllReadPendingCommit) {
        var items = persistedPendingCommits.filter { $0.id != item.id }
        items.append(item)
        savePersisted(items)
    }

    private func removePersisted(id: UUID) {
        let remaining = persistedPendingCommits.filter { $0.id != id }
        savePersisted(remaining)
    }

    /// Marks every currently unread subscribed notification read and opens the 6-second Undo window.
    func markAllRead(now: Date = Date()) {
        dispatchPrecondition(condition: .onQueue(.main))
        if activeBatch != nil {
            commitNow(inBackground: false)
        }
        guard let batch = store.beginMarkAllRead(now: now) else { return }
        appendPersisted(batch.pendingCommit)
        activeBatch = batch
        activeStarted = batch.started
        activeBatchID = batch.id
        announce(String(localized: "Marked all read"))
        registerSystemUndo()
        undoTimer?.cancel()
        let batchID = batch.id
        undoTimer = schedule(Self.undoWindow) { [weak self] in
            self?.commitIfActive(id: batchID)
        }
    }

    /// Reverses the active Mark all read batch: restores prior unread rows and discards deferred
    /// banner removals and server clears.
    func undo() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let batch = activeBatch else { return }
        undoTimer?.cancel()
        undoTimer = nil
        activeBatch = nil
        activeStarted = nil
        activeBatchID = nil
        clearSystemUndo()
        removePersisted(id: batch.id)
        store.undoMarkAllRead(batch)
    }

    private func registerSystemUndo() {
        clearSystemUndo()
        guard let manager = undoManager() else { return }
        manager.beginUndoGrouping()
        manager.registerUndo(withTarget: self) { $0.undo() }
        manager.setActionName(String(localized: "Mark all read"))
        manager.endUndoGrouping()
        registeredUndoManager = manager
    }

    /// Once the window closes (Undo, commit, a new batch) Edit > Undo has nothing of ours left to undo.
    private func clearSystemUndo() {
        registeredUndoManager?.removeAllActions(withTarget: self)
        registeredUndoManager = nil
    }

    static func keyWindowUndoManager() -> UndoManager? {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)?.undoManager
    }

    private func commitIfActive(id: UUID) {
        guard activeBatch?.id == id else { return }
        commitNow(inBackground: false)
    }

    /// Closes the Undo window and commits the active batch's delivered-banner removal and server clears.
    func commitNow(inBackground: Bool, completion: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let batch = activeBatch else { completion?(); return }
        undoTimer?.cancel()
        undoTimer = nil
        activeBatch = nil
        activeStarted = nil
        activeBatchID = nil
        clearSystemUndo()
        inFlightCommitIDs.insert(batch.id)
        if inBackground {
            var taskID = UIBackgroundTaskIdentifier.invalid
            taskID = beginBackgroundTask { [weak self] in
                let idToEnd = taskID
                taskID = .invalid
                self?.endBackgroundTask(idToEnd)
            }
            store.commitMarkAllRead(batch) { [weak self] in
                self?.inFlightCommitIDs.remove(batch.id)
                self?.removePersisted(id: batch.id)
                let idToEnd = taskID
                taskID = .invalid
                self?.endBackgroundTask(idToEnd)
                completion?()
            }
        } else {
            store.commitMarkAllRead(batch) { [weak self] in
                self?.inFlightCommitIDs.remove(batch.id)
                self?.removePersisted(id: batch.id)
                completion?()
            }
        }
    }

    /// Finishes any pending Mark all read commits left over from a previous process that was
    /// killed or expired in the background inside the Undo window.
    func flushPendingCommits(now: Date = Date(), completion: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(.main))
        let fresh = persistedPendingCommits.filter { now.timeIntervalSince($0.started) < Self.keepPendingFor }
        if fresh.count != persistedPendingCommits.count {
            savePersisted(fresh)
        }
        let due = fresh.filter { $0.id != activeBatch?.id && !inFlightCommitIDs.contains($0.id) }
        guard !due.isEmpty else { completion?(); return }
        let group = DispatchGroup()
        for pending in due {
            inFlightCommitIDs.insert(pending.id)
            group.enter()
            store.commitPendingMarkAllRead(pending) { [weak self] in
                self?.inFlightCommitIDs.remove(pending.id)
                self?.removePersisted(id: pending.id)
                group.leave()
            }
        }
        group.notify(queue: .main) { completion?() }
    }
}
