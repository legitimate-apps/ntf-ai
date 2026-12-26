// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import SwiftUI
import StoreKit
import SafariServices

/// What Settings' rows open.
enum SettingsPage: String {
    case servers, notifications, quietHours = "quiet-hours", storage, display, help, tips, about
    /// Opened from the line above the rows; its own place is under Help and feedback.
    case status

    @ViewBuilder var view: some View {
        switch self {
        case .servers: ServersView()
        case .notifications: NotificationSettingsView()
        case .quietHours: QuietHoursView()
        case .storage: StorageSettingsView()
        case .display: DisplaySettingsView()
        case .help: HelpSettingsView()
        case .tips: TipView()
        case .about: AboutView()
        case .status: NotificationStatusPage()
        }
    }
}

/// Every row shows its current value and opens its own page, so the whole of Settings fits one screen.
struct SettingsView: View {
    @EnvironmentObject private var delegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(sortDescriptors: [], predicate: Subscription.pendingPushPredicate)
    private var withoutPush: FetchedResults<Subscription>
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var servers = SavedServers()
    /// The page on the right of two panes.
    @State private var page = SettingsPage.notifications
    @State private var quietHours = QuietHours.load()
    @State private var setupStuck = false
    /// Registering takes a moment after a launch or a new topic; only one that stays undone is a problem.
    private static let setupGrace: UInt64 = 10_000_000_000

    var body: some View {
        PaneStack(two: twoPanes, showing: page, grouped: true) {
            Form {
                NotificationProblemSection(setupStuck: setupStuck, openStatus: twoPanes ? { page = .status } : nil,
                                           statusOpen: twoPanes && page == .status)
                Section {
                    AccountSettingsRow().modifier(PaneCard())
                    row(.servers, String(localized: "Servers"), "server.rack", value: serversValue)
                }
                Section {
                    row(.notifications, String(localized: "Notifications"), "bell.badge", value: notifications)
                    row(.quietHours, String(localized: "Quiet hours"), "moon", value: quietHours.summary)
                }
                Section {
                    row(.storage, String(localized: "Storage"), "internaldrive")
                    row(.display, String(localized: "Display"), "list.bullet")
                }
                Section {
                    row(.help, String(localized: "Help and feedback"), "questionmark.circle")
                    row(.tips, String(localized: "Support notif"), "heart")
                    row(.about, String(localized: "About"), "info.circle", value: Config.version)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(String(localized: "Settings"))
            .onAppear(perform: refresh)
            .onChange(of: scenePhase) { if $0 == .active { refresh() } }
            // With two panes this list stays up while Quiet hours is changed beside it.
            .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in
                let saved = QuietHours.load()
                if saved != quietHours { quietHours = saved }
            }
            .task(id: setupIncomplete) {
                guard setupIncomplete else { setupStuck = false; return }
                try? await Task.sleep(nanoseconds: Self.setupGrace)
                if !Task.isCancelled { setupStuck = true }
            }
        } detail: {
            page.view
        }
        .brandSwitchStyle()
    }

    private var twoPanes: Bool { PaneLayout.isTwo(sizeClass) }

    /// The one server's name, or how many there are.
    private var serversValue: String {
        let entries = servers.entries
        return entries.count == 1 ? entries[0].label : String(entries.count)
    }

    private var setupIncomplete: Bool {
        !delegate.hasPhoneRegistration || !delegate.hasPushRegistration || !withoutPush.isEmpty
    }

    private var notifications: String {
        switch delegate.notificationAuthorizationStatus {
        case .authorized, .ephemeral: return String(localized: "On")
        case .provisional: return String(localized: "Quiet delivery")
        default: return String(localized: "Off")
        }
    }

    private func refresh() {
        quietHours = QuietHours.load()
        delegate.refreshNotificationSettings()
    }

    private func row(_ target: SettingsPage, _ title: String, _ symbol: String, value: String = "") -> some View {
        let label = SettingsRow(title: title, symbol: symbol, value: value)
        return Group {
            if twoPanes {
                Button { page = target } label: { label }
            } else {
                NavigationLink { target.view } label: { label }
            }
        }
        .modifier(PaneCard(selected: twoPanes && page == target))
        .accessibilityIdentifier("settings-\(target.rawValue)")
    }
}

struct SettingsView_Previews: PreviewProvider {
    static var previews: some View {
        let store = Store.preview // Store.previewEmpty
        SettingsView()
            .environment(\.managedObjectContext, store.context)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}

struct InAppBrowser: UIViewControllerRepresentable {
    static let preferenceKey = "openWebLinksInApp"
    static func shouldOpen(_ url: URL, enabled: Bool) -> Bool {
        enabled && ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }
    @Binding var url: URL?
    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) { controller.dismiss(animated: true) }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIViewController(context: Context) -> UIViewController { UIViewController() }
    func updateUIViewController(_ controller: UIViewController, context: Context) {
        guard url != nil else { return }
        DispatchQueue.main.async {
            // Several updates can carry one tap; the first one takes it.
            guard let url = self.url else { return }
            // Left set, the same link tapped again would change nothing and never open.
            self.url = nil
            guard controller.view.window != nil, controller.presentedViewController == nil else {
                return AppLinkPrompter.shared.launch(url)
            }
            let safari = SFSafariViewController(url: url)
            safari.delegate = context.coordinator
            controller.present(safari, animated: true)
        }
    }
}
