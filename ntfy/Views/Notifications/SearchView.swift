// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

/// The Search tab: every topic's messages, matched on title and text. Replaces the per-topic
/// field that floated over the last message (DIRECTIONS 1.7).
struct SearchView: View {
    @StateObject private var results = NotificationsObservable(scope: .search)
    @State private var query = ""
    @State private var opened: OpenedMessage?
    /// Set by Cmd-F: the search field takes focus, so typing searches (iOS 18 and later).
    @Binding var focusRequested: Bool

    init(focusRequested: Binding<Bool> = .constant(false)) {
        _focusRequested = focusRequested
    }

    var body: some View {
        // iOS 26/27 `Tab(role: .search)` does not hoist `.searchable` from legacy `NavigationView`,
        // leaving the empty Search tab with no search field at all. Use `NavigationStack` on iOS 16+
        // and keep the search field visible over the non-scrollable empty state.
        if #available(iOS 16.0, *) {
            NavigationStack {
                list
                    .navigationTitle(String(localized: "Search"))
                    .readableColumnStack()
                    .navigationDestination(isPresented: Binding(get: { opened != nil }, set: { if !$0 { opened = nil } })) {
                        if let opened {
                            MessagePageView(notification: opened.notification, focusReply: opened.focusReply)
                        }
                    }
                    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: NotificationHistoryStrings.search)
                    .modifier(SearchFieldFocusRequest(requested: $focusRequested))
                    .onChange(of: query) { results.scheduleSearch($0) }
            }
        } else {
            NavigationView {
                list
                    .navigationTitle(String(localized: "Search"))
                    .readableColumnStack()
                    .modifier(MessagePageLink(opened: $opened))
                    .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: NotificationHistoryStrings.search)
                    .onChange(of: query) { results.scheduleSearch($0) }
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
    }

    @ViewBuilder private var list: some View {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty {
            InboxEmptyState(symbol: "magnifyingglass",
                            title: NotificationHistoryStrings.search,
                            message: String(localized: "Find a message from any topic by its title or text."))
        } else if results.notifications.isEmpty {
            InboxEmptyState(symbol: "magnifyingglass",
                            title: NotificationHistoryStrings.noMatches,
                            message: String(localized: "Check the spelling or try another word."))
        } else {
            List {
                let days = Notification.groupedByDay(results.notifications, date: { $0.date() })
                ForEach(days, id: \.day) { group in
                    DayHeaderRow(day: group.day)
                    ForEach(group.items, id: \.objectID) { notification in
                        MessageCard(notification: notification, showsTopic: true,
                                    open: { focus in opened = OpenedMessage(notification: notification, focusReply: focus) })
                            .modifier(CardRowInsets())
                            .modifier(MessageRowActions(notification: notification))
                    }
                }
                if results.hasOlder {
                    Button(NotificationHistoryStrings.loadOlder) { results.loadOlder() }
                        .frame(maxWidth: .infinity)
                }
            }
            .listStyle(.plain)
            .modifier(ReadableCardWidth())
        }
    }
}

/// Focuses the search field when asked (Cmd-F), and only then: tapping the tab doesn't raise the keyboard.
struct SearchFieldFocusRequest: ViewModifier {
    @Binding var requested: Bool

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.modifier(Focus(requested: $requested))
        } else {
            content
        }
    }

    @available(iOS 18.0, *)
    private struct Focus: ViewModifier {
        @Binding var requested: Bool
        @FocusState private var focused: Bool

        func body(content: Content) -> some View {
            content
                .searchFocused($focused)
                .onAppear(perform: take)
                .onChange(of: requested) { _ in take() }
        }

        private func take() {
            guard requested else { return }
            requested = false
            DispatchQueue.main.async { focused = true }
        }
    }
}
