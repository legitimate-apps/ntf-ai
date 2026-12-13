// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import SwiftUI
import StoreKit
import SafariServices

/// Every row shows its current value and opens its own page, so the whole of Settings fits one screen.
struct SettingsView: View {
    @EnvironmentObject private var delegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase
    @FetchRequest(sortDescriptors: [], predicate: NSPredicate(format: "fcmSubscribed == NO OR fcmSubscribed == nil"))
    private var withoutPush: FetchedResults<Subscription>
    @State private var quietHours = QuietHours.load()
    @State private var setupStuck = false
    /// Registering takes a moment after a launch or a new topic; only one that stays undone is a problem.
    private static let setupGrace: UInt64 = 10_000_000_000

    var body: some View {
        NavigationView {
            Form {
                NotificationProblemSection(setupStuck: setupStuck)
                Section {
                    AccountSettingsRow()
                    ServersSettingsRow()
                }
                Section {
                    row("settings-notifications", String(localized: "Notifications"), "bell.badge", value: notifications) { NotificationSettingsView() }
                    row("settings-quiet-hours", String(localized: "Quiet hours"), "moon", value: quietHours.summary) { QuietHoursView() }
                }
                Section {
                    row("settings-storage", String(localized: "Storage"), "internaldrive") { StorageSettingsView() }
                    row("settings-display", String(localized: "Display"), "list.bullet") { DisplaySettingsView() }
                }
                Section {
                    row("settings-help", String(localized: "Help and feedback"), "questionmark.circle") { HelpSettingsView() }
                    row("settings-about", String(localized: "About"), "info.circle", value: Config.version) { AboutView() }
                }
            }
            .navigationTitle(String(localized: "Settings"))
            .readableColumnStack()
            .onAppear(perform: refresh)
            .onChange(of: scenePhase) { if $0 == .active { refresh() } }
            .task(id: setupIncomplete) {
                guard setupIncomplete else { setupStuck = false; return }
                try? await Task.sleep(nanoseconds: Self.setupGrace)
                if !Task.isCancelled { setupStuck = true }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .brandSwitchStyle()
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

    private func row<Page: View>(_ id: String, _ title: String, _ symbol: String, value: String = "",
                                 @ViewBuilder page: @escaping () -> Page) -> some View {
        NavigationLink(destination: page) { SettingsRow(title: title, symbol: symbol, value: value) }
            .accessibilityIdentifier(id)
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
        guard let url else { return }
        DispatchQueue.main.async {
            guard controller.view.window != nil, controller.presentedViewController == nil else { return }
            let safari = SFSafariViewController(url: url)
            safari.delegate = context.coordinator
            controller.present(safari, animated: true)
            self.url = nil
        }
    }
}
