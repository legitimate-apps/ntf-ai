// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

/// One row of Settings' top level: a symbol, a name and the current value.
struct SettingsRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: String
    let symbol: String
    var value = ""
    var needsAttention = false
    /// The chevron for a row that opens a sheet; a NavigationLink draws its own.
    var opensSheet = false
    @Environment(\.isListPane) private var isListPane

    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                // Give the label and value the whole row at accessibility sizes.
                stacked
            } else {
                Label {
                    HStack {
                        Text(title)
                        Spacer(minLength: 8)
                        valueText.lineLimit(1)
                        if opensSheet, !isListPane { RowAccessoryGlyph() }
                    }
                } icon: {
                    Image(systemName: symbol).foregroundColor(.accentColor)
                }
            }
        }
        .foregroundColor(.primary)
        .accessibilityElement(children: .combine)
    }

    @ScaledMetric(relativeTo: .body) private var bodySize: CGFloat = 17

    @ViewBuilder private var stackedTitle: some View {
        // Try a modest reduction before breaking a word. Keep the full size for
        // longer translations that need multiple lines either way.
        if #available(iOS 16, *), !title.contains(" ") {
            ViewThatFits(in: .horizontal) {
                Text(title).fixedSize()
                Text(title).font(.system(size: bodySize * 0.82)).fixedSize()
                Text(title)
            }
        } else {
            Text(title)
        }
    }

    private var stacked: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                stackedTitle
                if !value.isEmpty { valueText }
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            if opensSheet, !isListPane { RowAccessoryGlyph() }
        }
    }

    private var valueText: some View {
        Text(value).foregroundColor(needsAttention ? .orange : .secondary)
    }
}

/// The account button's twin in Settings: the intro while signed out, the account page once signed in.
struct AccountSettingsRow: View {
    @ObservedObject private var intro = AccountIntro.shared

    var body: some View {
        if AccountIntro.isAvailable {
            Button(action: intro.accountButtonTapped) {
                SettingsRow(title: String(localized: "Account"), symbol: "person.crop.circle", value: value,
                            needsAttention: intro.needsSignIn, opensSheet: true)
            }
            .accessibilityIdentifier("settings-account")
        }
    }

    private var value: String {
        guard case .signedIn(let name) = intro.badge else { return String(localized: "Not signed in") }
        return intro.needsSignIn ? String(localized: "Sign in again") : name
    }
}

/// Only what keeps alerts from coming at all. A choice someone may have made on purpose (no sound, no Lock Screen)
/// is listed in Notification status instead, so nobody is told off for a preference each time they open Settings.
enum NotificationProblem: Equatable {
    case off, notAsked, hidden, setup

    static func current(_ switches: NotificationSwitches, setupStuck: Bool) -> NotificationProblem? {
        switch switches.authorization {
        case .denied: return .off
        case .notDetermined: return .notAsked
        default: break
        }
        if switches.warnings().contains(.alertsHidden) { return .hidden }
        return setupStuck ? .setup : nil
    }
}

/// The top of Settings while something stops alerts: one line and the one thing that fixes it.
struct NotificationProblemSection: View {
    @EnvironmentObject private var delegate: AppDelegate
    let setupStuck: Bool
    /// Set beside an open page: shows Notification status on the right instead of pushing it.
    var openStatus: (() -> Void)? = nil
    var statusOpen = false

    var body: some View {
        if let problem = NotificationProblem.current(delegate.notificationSwitches, setupStuck: setupStuck) {
            Section { row(problem).modifier(PaneCard(selected: statusOpen)) }
        }
    }

    @ViewBuilder private func row(_ problem: NotificationProblem) -> some View {
        switch problem {
        case .off:
            notice(DeliveryHealthCopy.notificationsOff, DeliveryHealthCopy.openSettings) { delegate.openNotificationSettings() }
        case .notAsked:
            notice(DeliveryHealthCopy.permissionNeeded, DeliveryHealthCopy.allowNotifications) {
                delegate.requestStandardNotificationAuthorization()
            }
        case .hidden:
            notice(NotificationWarning.alertsHidden.title, DeliveryHealthCopy.openSettings) { delegate.openNotificationSettings() }
        case .setup:
            let text = String(localized: "Notifications aren't fully set up")
            Group {
                if let openStatus {
                    Button(action: openStatus) { warning(text).foregroundColor(.primary) }
                } else {
                    NavigationLink { NotificationStatusPage() } label: { warning(text) }
                }
            }
            .accessibilityIdentifier("settings-problem")
        }
    }

    /// The fix is its own row under the line, the way the rest of Settings puts a button.
    @ViewBuilder private func notice(_ text: String, _ button: String, action: @escaping () -> Void) -> some View {
        warning(text).accessibilityIdentifier("settings-problem")
        Button(button, action: action).accessibilityIdentifier("settings-problem-fix")
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text) } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange).accessibilityHidden(true)
        }
    }
}

struct NotificationSettingsView: View {
    @AppStorage(AgentAck.showKey, store: AgentAck.defaults) private var showAgentConfirmations = true
    @AppStorage(AgentReminder.settingKey, store: AgentAck.defaults) private var agentReminders = true
    @AppStorage(DeliveryConfirmation.settingKey, store: AgentAck.defaults) private var confirmsDelivery = true
    @AppStorage(LockScreenButtons.key, store: LockScreenButtons.defaults) private var buttonsWithoutUnlocking = false
    @AppStorage(Config.ntfyShBridgeKey, store: NtfyShBridge.defaults) private var ntfyShBridge = true
    @State private var confirmingUnlocked = false

    var body: some View {
        Form {
            // Where people look first when alerts stop. It stays in Help and feedback too.
            Section {
                NavigationLink(DeliveryHealthCopy.status) { NotificationStatusPage() }
                    .accessibilityIdentifier("notifications-status")
            }
            Section {
                NavigationLink(String(localized: "Sounds")) { SoundLevelsView() }
                    .accessibilityIdentifier("notifications-sounds")
            }
            Section(footer: VStack(alignment: .leading, spacing: 4) {
                Text(NtfyShBridgeCopy.settingFooter)
                if let url = URL(string: Config.privacyUrl) {
                    Link(String(localized: "Privacy details"), destination: url)
                        .accessibilityIdentifier("settings-ntfysh-bridge-privacy")
                }
            }) {
                Toggle(NtfyShBridgeCopy.settingTitle, isOn: $ntfyShBridge)
                    .accessibilityIdentifier("settings-ntfysh-bridge")
                    .onChange(of: ntfyShBridge) { on in
                        NtfyShBridge.shared.sync(reason: on ? "setting turned on" : "setting turned off", userInitiated: true)
                    }
            }
            Section(header: Text(String(localized: "Agents")), footer: VStack(alignment: .leading, spacing: 4) {
                Text(String(localized: "Agents can remind you of an unanswered question up to three times. With this off, reminders arrive silently. Confirmations show that an agent got your answer, and are always silent."))
                Text(String(localized: "Only when the agent asks. It learns when its message reached this device, not whether you saw it."))
            }) {
                Toggle(String(localized: "Agent reminders"), isOn: $agentReminders)
                    .accessibilityIdentifier("settings-agent-reminders")
                Toggle(String(localized: "Show agent confirmations"), isOn: $showAgentConfirmations)
                    .accessibilityIdentifier("settings-agent-confirmations")
                Toggle(String(localized: "Tell agents a message arrived"), isOn: $confirmsDelivery)
                    .accessibilityIdentifier("settings-delivery-confirmations")
            }
            // On a Mac every button opens the app, so there is nothing to allow.
            if !ProcessInfo.processInfo.isiOSAppOnMac {
                Section {
                    Toggle(String(localized: "Use buttons without unlocking"), isOn: Binding(
                        get: { buttonsWithoutUnlocking },
                        // Asked once, as it turns on: it lets whoever holds the device answer.
                        set: { on in if on { confirmingUnlocked = true } else { setButtons(false) } }
                    ))
                    .accessibilityIdentifier("settings-buttons-without-unlocking")
                }
            }
        }
        .navigationTitle(String(localized: "Notifications"))
        .navigationBarTitleDisplayMode(.inline)
        .alert(String(localized: "Use buttons without unlocking?"), isPresented: $confirmingUnlocked) {
            Button(String(localized: "Allow")) { setButtons(true) }
            Button(String(localized: "Cancel"), role: .cancel) {}
        } message: {
            Text(String(localized: "Buttons such as Approve work from the Lock Screen without Face ID, Touch ID or your passcode. Anyone holding your device could tap them."))
        }
    }

    private func setButtons(_ on: Bool) {
        buttonsWithoutUnlocking = on
        LockScreenButtons.applyToRegisteredCategories()
    }
}

struct StorageSettingsView: View {
    @EnvironmentObject private var store: Store

    var body: some View {
        Form {
            RetentionSettingsView(store: store)
            Section { AttachmentAutoDownloadView() }
        }
        .navigationTitle(String(localized: "Storage"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DisplaySettingsView: View {
    @AppStorage(TopicServerAddressPolicy.preferenceKey) private var showServerAddresses = TopicServerAddressPolicy.defaultValue
    @AppStorage(InAppBrowser.preferenceKey) private var openWebLinksInApp = false
    @ObservedObject private var groups = TopicGroupStore.shared

    var body: some View {
        Form {
            TopicSortOrderView()
            if !groups.book.groups.isEmpty {
                Picker(String(localized: "Show groups as"), selection: groups.displayBinding) {
                    ForEach(TopicGroupDisplay.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("settings-group-display")
            }
            NavigationLink(String(localized: "Edit groups")) { TopicGroupsView() }
                .accessibilityIdentifier("settings-edit-groups")
            Toggle(String(localized: "Show server addresses"), isOn: $showServerAddresses)
                .accessibilityHint(String(localized: "Topics with matching names always show their addresses."))
            Toggle(String(localized: "Open web links in app"), isOn: $openWebLinksInApp)
        }
        .navigationTitle(String(localized: "Display"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct HelpSettingsView: View {
    var body: some View {
        Form {
            FeedbackSettingsSection()
            Section {
                // Primary help is the default server's quick start: its examples publish to ntf-ai.app.
                LinkRow(title: String(localized: "Getting started"), detail: shortUrl(url: normalizeBaseUrl(Config.helpUrl)),
                        url: Config.helpUrl)
                // The support page explains how to reach us.
                LinkRow(title: String(localized: "Get help or report a bug"), detail: String(localized: "notif support"),
                        url: Config.supportUrl)
            }
            Section {
                NavigationLink(DeliveryHealthCopy.status) { NotificationStatusPage() }
                    .accessibilityIdentifier("settings-notification-status")
                NavigationLink(String(localized: "Diagnostic reports")) { DiagnosticReportsView() }
                    .accessibilityIdentifier("settings-diagnostic-reports")
            }
            #if DEBUG
            Section(header: Text(verbatim: "Developer")) {
                NavigationLink(destination: AccountDevView()) { Text(verbatim: "Account (developer)") }
            }
            #endif
        }
        .navigationTitle(String(localized: "Help and feedback"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// How alerts reach this device, in full: permission, registrations, each server's topics, and Time Sensitive.
struct NotificationStatusPage: View {
    var body: some View {
        NotificationStatusView()
        .navigationTitle(DeliveryHealthCopy.status)
        .navigationBarTitleDisplayMode(.inline)
    }
}
