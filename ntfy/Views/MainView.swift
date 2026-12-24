// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import SwiftUI
import UIKit

/// The app's four places (DECISION change 9): Inbox, Topics, Settings and Search.
enum MainTab: Hashable {
    case inbox, topics, settings, search
}

struct MainView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var delegate: AppDelegate
    @State private var linkRequest: LinkRequest?
    /// Outside the `.id`-rebuilt tab view, so a link can choose the tab it lands on.
    @State private var tab: MainTab = .inbox
    @State private var searchFocusRequested = false
    @ObservedObject private var launchExperience = LaunchExperience.shared
    @ObservedObject private var accountIntro = AccountIntro.shared
    @ObservedObject private var accountFlow = AccountFlow.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Topics `RetiredDefaultServerMigration` moved to ntf-ai.app that the user hasn't been told about.
    @State private var movedTopicsNotice: [String] = []
    private let appGroupDefaults = UserDefaults(suiteName: Store.appGroup) ?? .standard

    private struct LinkRequest: Identifiable {
        let id = UUID()
        let route: TopicLinkRoute
        /// The tapped message's sequence: its page opens on top of the topic.
        var messageSequence: String? = nil
    }

    var body: some View {
        tabs
            // A new link returns to Topics and discards navigation and sheet state belonging
            // to the previous destination, including sheets presented from Settings or a message.
            .id(linkRequest?.id)
            .modifier(MinimizesTabBarOnScroll())
            // SwiftUI delivers Universal Links as URLs, including on a cold launch.
            .onOpenURL(perform: openTopicLink)
            #if DEBUG
            .onAppear {
                // A simulator build has no Universal Links. This opens one as a tap would, some seconds after launch.
                let environment = ProcessInfo.processInfo.environment
                if let link = environment["NTFY_SIMULATED_LINK"].flatMap(URL.init(string:)) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + (Double(environment["NTFY_SIMULATED_LINK_AFTER"] ?? "") ?? 3)) { openTopicLink(link) }
                }
            }
            #endif
            // An invitation's Join (1.40): the new topic, or the Add sheet filled in to sign in.
            .onReceive(TopicInviteCenter.shared.$route.compactMap { $0 }) { route in
                TopicInviteCenter.shared.route = nil
                present(route)
            }
            .onChange(of: delegate.selectedBaseUrl) { _ in openSelectedTopic() }
            .onAppear(perform: openSelectedTopic)
            // The launch moments live here, not on a tab: Inbox opens first, so the topic list
            // may never appear in a session.
            .sheet(isPresented: $launchExperience.showingWhatsNew,
                   onDismiss: launchExperience.dismissWhatsNew) {
                WhatsNewView(entries: launchExperience.entries) {
                    launchExperience.showingWhatsNew = false
                }
            }
            .sheet(isPresented: $accountIntro.showing, onDismiss: accountIntro.sheetDismissed) {
                AccountIntroSheet(onCreate: { accountIntro.choose(.create) },
                                  onSignIn: { accountIntro.choose(.signIn) },
                                  onNotNow: { accountIntro.choose(.notNow) },
                                  dontShowAgain: accountIntro.source == .automatic ? $accountIntro.dontShowAgain : nil)
            }
            // Sign up, sign in, the recovery code and the account page (the intro's buttons and the avatar).
            .sheet(item: $accountFlow.route, onDismiss: {
                // A private topic tapped on the account page opens once the sheet is gone.
                if let url = accountFlow.takePendingTopic() { delegate.selectedBaseUrl = url }
            }) { route in
                // Handed on for the Mac, as in FirstRunSheet: a first private topic's pages read both.
                AccountFlowSheet(route: route, flow: accountFlow).environmentObject(store).environmentObject(delegate)
            }
            .onAppear {
                if linkRequest == nil, delegate.selectedBaseUrl == nil {
                    movedTopicsNotice = RetiredDefaultServerMigration.pendingNoticeTopics(defaults: appGroupDefaults)
                }
            }
            .alert(isPresented: Binding(
                get: { !movedTopicsNotice.isEmpty },
                set: { if !$0 { dismissMovedTopicsNotice() } }
            )) {
                Alert(
                    title: Text(movedTopicsNotice.count == 1 ? String(localized: "Your topic moved to ntf-ai.app") : String(localized: "Your topics moved to ntf-ai.app")),
                    message: Text(RetiredDefaultServerMigration.noticeMessage(topics: movedTopicsNotice)),
                    dismissButton: .default(Text("OK")) { dismissMovedTopicsNotice() }
                )
            }
            .background(SearchShortcut(tab: $tab, focusRequested: $searchFocusRequested))
            .modifier(FirstRunSheet(store: store, delegate: delegate))
            .task(id: scenePhase) {
                if scenePhase == .background { ReviewPrompt.shared.noteLeftFront() }
                guard scenePhase == .active else { return }
                ReviewPrompt.shared.noteBackInFront()
                guard linkRequest == nil else { return }
                launchExperience.prepare(hasSubscriptions: !(store.getSubscriptions() ?? []).isEmpty)
                do { try await Task.sleep(nanoseconds: 600_000_000) } catch { return }
                guard movedTopicsNotice.isEmpty, !isPresenting else { return }
                if launchExperience.presentWhatsNew() {
                    accountIntro.whatsNewShownThisLaunch = true
                    return
                }
                // The account intro and the review question wait for a quiet moment, never over a sheet.
                do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                guard linkRequest == nil, !isPresenting else { return }
                // An unfinished recovery code asks for the password before anything else is offered.
                if accountFlow.checkAtLaunch() { return }
                // Once after real use (DESIGN-account-sheet.md); it takes this launch's quiet moment.
                if !FeedbackCenter.editingText(),
                   accountIntro.autoShowIfDue(openedForNotification: delegate.selectedBaseUrl != nil) { return }
                guard tab == .inbox else { return }
                ReviewPrompt.shared.considerAsking()
            }
    }

    private var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }

    /// Never the link question's: a tapped banner asks about its link and opens its topic at the same time, and closing
    /// the question here left its empty window over the app (1.46 to 1.49).
    private var rootController: UIViewController? { AppLinkWindow.appWindow(in: windows)?.rootViewController }

    /// A sheet (Add topic, Compose, Connect) or a link question is up.
    private var isPresenting: Bool {
        rootController?.presentedViewController != nil
            || windows.contains { $0 is AppLinkWindow && $0.rootViewController?.presentedViewController != nil }
    }

    private func dismissMovedTopicsNotice() {
        RetiredDefaultServerMigration.dismissNotice(defaults: appGroupDefaults)
        movedTopicsNotice = []
    }

    private var inboxBadgeAccessibilityValue: String {
        let count = delegate.unreadCount
        return count > 0 ? String(localized: "\(count) unread") : ""
    }

    /// iPad's tab bar (and the Mac's) shows the title alone and pins the badge to its pill's
    /// corner, over the last letter of a short title like "Inbox". Trailing space while there is a
    /// badge widens the pill so the badge sits beside the word, more for a wider count (1.39).
    /// iPhone's bar puts the badge on the icon and needs nothing.
    static func inboxTabTitle(_ title: String, unread: Int, regular: Bool) -> String {
        guard regular, unread > 0 else { return title }
        switch unread {
        case ..<10: return title + "\u{2002}"            // en space
        case ..<100: return title + "\u{2003}"           // em space
        default: return title + "\u{2003}\u{2002}"
        }
    }

    @ViewBuilder private var tabs: some View {
        if #available(iOS 18.0, *) {
            TabView(selection: $tab) {
                Tab(Self.inboxTabTitle(String(localized: "Inbox"), unread: delegate.unreadCount, regular: sizeClass == .regular),
                    systemImage: "tray", value: MainTab.inbox) { inbox }
                    .badge(delegate.unreadCount)
                    .accessibilityLabel(String(localized: "Inbox"))
                    .accessibilityValue(inboxBadgeAccessibilityValue)
                Tab(String(localized: "Topics"), systemImage: "number", value: MainTab.topics) { topics }
                Tab(String(localized: "Settings"), systemImage: "gearshape", value: MainTab.settings) { SettingsView() }
                Tab(value: MainTab.search, role: .search) { SearchView(focusRequested: $searchFocusRequested) }
            }
        } else {
            TabView(selection: $tab) {
                inbox
                    .tabItem {
                        Label(String(localized: "Inbox"), systemImage: "tray")
                            .accessibilityValue(inboxBadgeAccessibilityValue)
                    }
                    .badge(delegate.unreadCount)
                    .tag(MainTab.inbox)
                topics
                    .tabItem { Label(String(localized: "Topics"), systemImage: "number") }
                    .tag(MainTab.topics)
                SettingsView()
                    .tabItem { Label(String(localized: "Settings"), systemImage: "gearshape") }
                    .tag(MainTab.settings)
                SearchView(focusRequested: $searchFocusRequested)
                    .tabItem { Label(String(localized: "Search"), systemImage: "magnifyingglass") }
                    .tag(MainTab.search)
            }
        }
    }

    private var inbox: some View { InboxView() }

    private var topics: some View {
        SubscriptionListView(linkRoute: linkRequest?.route, openMessageSequence: linkRequest?.messageSequence)
    }

    private func openTopicLink(_ url: URL) {
        // The link `ntf connect` prints under its code, for someone who reads their AI on this device.
        if let agent = AgentConnectCode(url.absoluteString) {
            AccountIntro.shared.closeForNavigation()
            return afterSheets {
                LaunchExperience.shared.showingWhatsNew = false
                FirstRunCenter.shared.agent = agent
            }
        }
        guard let route = TopicLinkRoute.resolve(url, subscriptionURLs: (store.getSubscriptions() ?? []).map { $0.urlString() }) else { return }
        present(route)
    }

    private func openSelectedTopic() {
        guard let url = delegate.selectedBaseUrl else { return }
        let sequence = delegate.selectedMessageSequence
        // Consume the request even if its subscription was removed. Nothing should fire later
        // when a row appears, and another tap on the same topic must be a new request.
        delegate.selectedBaseUrl = nil
        delegate.selectedMessageSequence = nil
        guard (store.getSubscriptions() ?? []).contains(where: { $0.urlString() == url }) else { return }
        present(.open(url), messageSequence: sequence)
    }

    private func present(_ route: TopicLinkRoute, messageSequence: String? = nil) {
        let request = LinkRequest(route: route, messageSequence: messageSequence)
        // Closed by the link, not answered: the intro may still come back another day.
        AccountIntro.shared.closeForNavigation()
        afterSheets {
            delegate.selectedBaseUrl = nil
            LaunchExperience.shared.showingWhatsNew = false
            tab = .topics
            linkRequest = request
        }
    }

    private func afterSheets(_ present: @escaping () -> Void) {
        // SwiftUI cannot present Add while a previous sheet is still dismissing. Wait for the
        // actual dismissal completion instead of guessing an animation delay, on cold or warm launch.
        if let root = rootController, root.presentedViewController != nil {
            root.dismiss(animated: true, completion: present)
        } else {
            present()
        }
    }
}

/// On iOS 26 the tab bar steps out of the way of long messages while scrolling down.
private struct MinimizesTabBarOnScroll: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}

/// Cmd-F (a Mac or an iPad keyboard) opens the Search tab, ready to type, as Find does elsewhere. It is a view's
/// key command, not a menu command: the iPad app on a Mac has no Edit > Find menu, and a Cmd-F menu
/// command of the app's own never appeared (OBSERVED 2026-12-07).
struct SearchShortcut: View {
    @Binding var tab: MainTab
    @Binding var focusRequested: Bool

    var body: some View {
        Button(String(localized: "Search")) {
            tab = .search
            focusRequested = true
        }
            .keyboardShortcut("f", modifiers: .command)
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
    }
}

struct MainView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview // Store.previewEmpty
        MainView()
            .environment(\.managedObjectContext, store.context)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}
