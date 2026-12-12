// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import Firebase

@main
struct AppMain: App {
    private let tag = "AppMain"
    
    @UIApplicationDelegateAdaptor(AppDelegate.self) var delegate: AppDelegate
    @StateObject private var store = Store.shared
    @StateObject private var activity = NotificationsObservable(scope: .activity)
    @State private var confirmDeleteActivity = false

    init() {
        NetworkCatchUp.shared.start()
        // Optional accounts: sync saved topics on launch and when active, push local changes.
        AccountCenter.shared.start()
        AccountFlow.shared.install()
        Log.d(tag, "Launching ntfy 🥳. Welcome!")
        Log.d(tag, "Base URL is \(Config.appBaseUrl), user agent is \(ApiService.userAgent)")
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .modifier(DeleteActivityConfirmation(isPresented: $confirmDeleteActivity))
                .environmentObject(activity)
                .environmentObject(store)
                .environmentObject(delegate)
                .environment(\.managedObjectContext, store.context)
                .onReceive(Timer.publish(every: 900, on: .main, in: .common).autoconnect()) { _ in
                    if UIApplication.shared.applicationState == .active { store.pruneNotifications() }
                }
                // Becoming active (and on the Mac, focus and a five-minute catch-up) is handled from
                // launch by `AppActivation`, registered in the app delegate: a view's `.onReceive`
                // subscribes after the Mac's only `didBecomeActive` has gone (OBSERVED 2026-11-28).
        }
        .commands {
            // Refresh (Cmd-R): every topic, now, as pull-to-refresh does. On the Mac it is in the menu
            // bar; on an iPad with a keyboard, in the shortcuts list. Before 1.33 Cmd-R did nothing.
            CommandGroup(after: .toolbar) {
                Button(String(localized: "Refresh")) { AppDelegate.refreshAll() }
                    .keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(after: .pasteboard) {
                MarkAllReadCommands(delegate: delegate, activity: activity, confirmDeleteActivity: $confirmDeleteActivity)
            }
        }
    }
}

/// Edit > Mark all read (Cmd-Shift-U). A view of its own, observing the delegate: `.commands` in the
/// App body is not rebuilt when `delegate.unreadCount` changes, so a `.disabled` there kept the item
/// dimmed (and the shortcut dead) with unread messages on the Mac (OBSERVED 2026-12-07, 10 unread).
/// Cmd-Z after it is Edit > Undo, through `MarkAllReadUndo`'s undo manager registration.
struct MarkAllReadCommands: View {
    @ObservedObject var delegate: AppDelegate
    @ObservedObject var activity: NotificationsObservable
    @Binding var confirmDeleteActivity: Bool

    var body: some View {
        Button(String(localized: "Mark all read")) {
            withAnimation { MarkAllReadUndo.shared.markAllRead() }
        }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(delegate.unreadCount == 0)
        Button(String(localized: "Delete All Messages…"), role: .destructive) {
            confirmDeleteActivity = true
        }
        .disabled(activity.notifications.isEmpty)
    }
}

