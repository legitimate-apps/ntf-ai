// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

struct TopicMuteButton: View {
    @ObservedObject var subscription: Subscription
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(TopicMute.actionTitle(subscription), systemImage: AppSymbol.mute())
        }
    }
}

extension TopicMute {
    /// The topic's mute action, in its menus and on its swipe: what it is now, or what it does.
    static func actionTitle(_ subscription: Subscription) -> String {
        if subscription.appOnly { return appOnlyLabel }
        return subscription.notifyFor != .all || isMuted(until: subscription.mutedUntil) ? String(localized: "Mute settings") : String(localized: "Mute topic")
    }
}

extension TopicMinimum {
    var title: String {
        switch self {
        case .all: return String(localized: "All messages")
        case .high: return String(localized: "High and maximum")
        case .maximum: return String(localized: "Maximum only")
        }
    }
}

struct TopicMuteView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject var subscription: Subscription
    @State private var saveFailed = false
    /// The reconciler that tears the topic's push binding down or binds it again; tests inject theirs.
    var reconciler: FcmSubscriptionReconciler = .shared

    var body: some View {
        let appOnly = subscription.appOnly
        List {
            // Muting isn't what happens while the topic is kept in the app only. The words keep their room, so the switch
            // below doesn't move under a finger.
            Section(header: Text(subscription.shortDisplayName()), footer:
                Text(String(localized: "Messages still arrive, without sound or a banner."))
                    .opacity(appOnly ? 0 : 1)
                    .accessibilityHidden(appOnly)
            ) {
                if TopicMute.isMuted(until: subscription.mutedUntil) {
                    TopicMuteStatus(subscription: subscription, showsAppOnly: false)
                    Button(String(localized: "Unmute")) { save(nil) }
                        .foregroundColor(appOnly ? .secondary : .primary)
                        .disabled(appOnly)
                }
                ForEach(TopicMuteDuration.allCases) { duration in
                    Button(duration.title) { save(duration.deadline()) }
                        .foregroundColor(appOnly ? .secondary : .primary)
                        .disabled(appOnly)
                }
            }
            Section(header: Text(String(localized: "Notify for")), footer:
                Text(String(localized: "Other messages still arrive, without sound or a banner."))
                    .opacity(appOnly ? 0 : 1)
                    .accessibilityHidden(appOnly)
            ) {
                ForEach(TopicMinimum.allCases, id: \.rawValue) { choice in
                    let selected = subscription.notifyFor == choice
                    Button {
                        guard !selected else { return }
                        do { try store.setTopicMinimum(choice, subscription: subscription) }
                        catch { saveFailed = true }
                    } label: {
                        HStack {
                            Text(choice.title)
                                .foregroundColor(appOnly ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark").accessibilityHidden(true)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .disabled(appOnly)
                }
            }
            Section(footer: Text(String(localized: "No notifications at all. Messages show when you open notif."))) {
                Toggle(String(localized: "Keep in the app only"), isOn: Binding(get: { subscription.appOnly }, set: setAppOnly))
                    .accessibilityIdentifier("topic-app-only")
            }
        }
        .listStyle(InsetGroupedListStyle())
        .brandSwitchStyle()
        .navigationTitle(String(localized: "topic.mute.title", defaultValue: "Mute topic"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(isPresented: $saveFailed) {
            Alert(title: Text(String(localized: "Couldn't save mute setting")), message: Text(String(localized: "Please try again.")), dismissButton: .default(Text("OK")))
        }
    }

    private func save(_ until: Date?) {
        do {
            try store.setTopicMute(until: until, subscription: subscription)
            presentationMode.wrappedValue.dismiss()
        } catch { saveFailed = true }
    }

    /// Stays on the screen, so the durations visibly turn off and on with it.
    private func setAppOnly(_ on: Bool) {
        guard on != subscription.appOnly else { return }
        do { try reconciler.setAppOnly(on, subscription: subscription) }
        catch { saveFailed = true }
    }
}

struct TopicMuteStatus: View {
    @ObservedObject var subscription: Subscription
    /// In a topic's notice bar it takes the shared notice style; in rows it stays a quiet line.
    var asNotice = false
    /// A topic kept in the app only says so in place of its mute (1.45).
    var showsAppOnly = true
    var body: some View {
        if showsAppOnly && subscription.appOnly {
            line(TopicMute.appOnlyStatus)
                .accessibilityIdentifier("topic-app-only-notice")
        } else {
            // Refresh at the deadline even if this screen stays open. Delivery does not depend on this.
            TimelineView(MuteExpirySchedule(until: subscription.mutedUntil)) { context in
                if let status = TopicMute.status(until: subscription.mutedUntil, now: context.date) {
                    line(status)
                }
            }
        }
    }

    @ViewBuilder private func line(_ status: String) -> some View {
        if asNotice {
            InlineNotice(symbol: AppSymbol.mute(swipe: true), text: status)
        } else {
            Label(status, systemImage: AppSymbol.mute(swipe: true))
                .font(.subheadline)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Include the initial instant as well as the deadline. There is no recurring timer.
private struct MuteExpirySchedule: TimelineSchedule {
    let until: Date?
    func entries(from startDate: Date, mode: TimelineScheduleMode) -> [Date] {
        guard let until, until != .distantFuture, until > startDate else { return [startDate] }
        return [startDate, until]
    }
}
