// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit
import CoreData
import UserNotifications

struct NotificationPermissionBanner: View {
    @EnvironmentObject private var delegate: AppDelegate

    var body: some View {
        InlineNotice(symbol: AppSymbol.mute(), text: DeliveryHealthCopy.notificationsOff,
                     actionTitle: DeliveryHealthCopy.openSettings,
                     action: { delegate.openNotificationSettings() })
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(Color(UIColor.secondarySystemBackground))
    }
}

/// Value trailing, as in the rest of Settings.
struct NotificationStatusRow: View {
    let title: String
    let value: String

    var body: some View {
        Group {
            if #available(iOS 16.0, *) {
                LabeledContent(title, value: value)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(title)
                    Spacer(minLength: 8)
                    Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

enum NotificationVerdict: Equatable {
    case checking, off, ask, unreachable, held, warnings, ready

    static func evaluate(permission: UNAuthorizationStatus?, registered: Bool, graceExpired: Bool,
                         readingBridge: Bool, affected: Int, warnings: Bool) -> Self {
        guard let permission else { return .checking }
        if permission == .denied { return .off }
        if permission == .notDetermined { return .ask }
        guard registered else { return graceExpired ? .unreachable : .checking }
        if readingBridge { return .checking }
        if affected > 0 { return .held }
        return warnings ? .warnings : .ready
    }

    var title: String {
        switch self {
        case .checking: return String(localized: "Checking notifications…")
        case .off: return String(localized: "Notifications are off")
        case .ask: return String(localized: "Notifications aren't allowed yet")
        case .unreachable: return String(localized: "This device can't be reached yet")
        case .held: return String(localized: "Some topics can't notify you")
        case .warnings:
            let system = FirstRunDevice.onMac ? "macOS" : UIDevice.current.userInterfaceIdiom == .pad ? "iPadOS" : "iOS"
            return String(localized: "\(system) may hide some notifications")
        case .ready: return String(localized: "Ready for notifications")
        }
    }

    var nextStep: String {
        switch self {
        case .off, .warnings: return DeliveryHealthCopy.openSettings
        case .held: return DeliveryHealthCopy.pendingTopics
        case .checking, .ask, .unreachable, .ready: return DeliveryHealthCopy.repair
        }
    }
}

struct HeldTopic: Identifiable {
    let subscription: Subscription
    let reason: NtfyShBridge.TopicHold
    var id: NSManagedObjectID { subscription.objectID }

    static func list(_ subscriptions: [Subscription], report: NtfyShBridge.Report) -> [Self] {
        var holds: [String: [String: NtfyShBridge.TopicHold]] = [:]
        for group in report.groups {
            for row in group.held { holds[group.server, default: [:]][row.topic] = row.hold }
        }
        return subscriptions.compactMap { row in
            guard !TopicMute.isQuiet(until: row.mutedUntil, appOnly: row.appOnly),
                  let base = row.baseUrl, let name = row.topic else { return nil }
            let server = NtfyShAddress.canonicalize(base) ?? normalizeBaseUrl(base)
            let hold = holds[server]?[name] ?? (row.fcmSubscribed ? nil : .pushNotReady)
            guard let hold, hold != .bridgeOff, hold != .removalPending else { return nil }
            return Self(subscription: row, reason: hold)
        }
    }

    var detail: some View {
        let server = subscription.baseUrl ?? ""
        return VStack(alignment: .leading, spacing: 5) {
            Text(subscription.displayName()).font(.headline)
            Text(shortUrl(url: server)).font(.caption).foregroundColor(.secondary)
            Text(NtfyShBridgeCopy.reason(reason, selfHosted: !NtfyShAddress.isNtfySh(server) && !HostedServer.isOwnHost(server)))
                .font(.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct NotificationStatusView: View {
    @EnvironmentObject private var delegate: AppDelegate
    @StateObject private var subscriptions = SubscriptionsObservable()
    @Environment(\.scenePhase) private var scenePhase
    @State private var repairing = false
    @State private var result: String?
    @State private var repairID = UUID()

    /// A topic kept in the app only (1.45) wants no push: it isn't waiting for one.
    private var pendingCount: Int { subscriptions.subscriptions.filter { !$0.fcmSubscribed && !$0.appOnly }.count }

    @ObservedObject var bridge: NtfyShBridge = .shared
    @AppStorage(Config.ntfyShBridgeKey, store: NtfyShBridge.defaults) private var enabled = true
    @State private var status: NtfyShBridge.Status?
    @State private var checked = false
    /// Bumped when the bridge, the access cache or a wake check changes in any process.
    @State private var revision = 0
    @State private var expanded = Set<String>()
    @State private var visible = false
    /// Start from the summary even when Details is offscreen. A newly enabled direct watch also triggers a read.
    @State private var onScreen = Set<String>()
    /// The read scheduled for when the server's pause ends; cancelled when the screen leaves,
    /// the app goes inactive or the setting changes (review-130c C7).
    @State private var retry: DispatchWorkItem?
    @State private var settingsRead = false
    @State private var graceExpired = false
    @State private var testing = false
    @State private var testVerdict = NotificationVerdict.checking
    @State private var followUp = false
    @State private var showingTopics = false
    @State private var refreshID = UUID()

    private func refresh() {
        let id = UUID()
        refreshID = id
        settingsRead = false
        graceExpired = false
        delegate.refreshNotificationSettings {
            guard refreshID == id else { return }
            settingsRead = true
            RegistrationRepair.wait(isReady: { delegate.hasPhoneRegistration && delegate.hasPushRegistration }) {
                if refreshID == id { graceExpired = true }
            }
        }
    }

    @ViewBuilder private func overview(_ held: [HeldTopic], reading: Bool) -> some View {
        let verdict = NotificationVerdict.evaluate(
            permission: settingsRead ? delegate.notificationAuthorizationStatus : nil,
            registered: delegate.hasPhoneRegistration && delegate.hasPushRegistration,
            graceExpired: graceExpired && !repairing, readingBridge: reading,
            affected: held.count, warnings: !delegate.notificationSwitches.warnings().isEmpty)
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if verdict == .checking {
                    HStack {
                        ProgressView()
                        Text(verdict.title).font(.headline)
                    }
                } else {
                    // Inline so subsequent lines have the full row width at accessibility sizes.
                    let icon = Image(systemName: verdict == .ready ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    (Text(icon).foregroundColor(verdict == .ready ? Color("BrandControlFill") : .orange)
                        + Text(" ") + Text(verdict.title))
                        .font(.headline).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(verdict.title)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("notification-verdict")
                }
                switch verdict {
                case .off, .warnings:
                    Button(DeliveryHealthCopy.openSettings, action: delegate.openNotificationSettings)
                case .ask:
                    Button(DeliveryHealthCopy.allowNotifications) {
                        delegate.requestStandardNotificationAuthorization { refresh() }
                    }
                case .unreachable:
                    Button(String(localized: "Try again"), action: repair)
                case .held:
                    NavigationLink(isActive: $showingTopics) {
                        List(held) { $0.detail }
                            .navigationTitle(DeliveryHealthCopy.pendingTopics)
                            .navigationBarTitleDisplayMode(.inline)
                    } label: {
                        Text(String(localized: "\(held.count) of \(subscriptions.subscriptions.count) topics"))
                            .foregroundColor(.accentColor)
                    }
                case .checking, .ready: EmptyView()
                }
            }
            .padding(.vertical, 5)
            Button {
                testVerdict = verdict
                testing = true
            } label: {
                Label(String(localized: "Send a test"), systemImage: "paperplane")
            }
            .accessibilityIdentifier("status-send-test")
        }
    }

    var body: some View {
        let _ = revision
        let report = bridge.report()
        let needsRead = enabled && report.reliesOnBridge && !bridge.subscribedSet().isEmpty
        Form {
            overview(HeldTopic.list(subscriptions.subscriptions, report: report), reading: needsRead && status == nil)
            details(report)
            UrgentAlertsSettingView()
        }
        .sheet(isPresented: $testing, onDismiss: finishTest) {
            StatusTestSheet(nextStep: testVerdict.nextStep) { followUp = true }
        }
        .onAppear {
            refresh()
            if needsRead { appeared("page") }
        }
        .onDisappear { disappeared("page") }
        .onChange(of: needsRead) { if $0 { appeared("page") } else { disappeared("page") } }
        .onReceive(NotificationCenter.default.publisher(for: .ntfyShBridgeStateChanged)) { _ in
            bridge.reload(); revision += 1
        }
        // Evidence another process wrote while the app was away is read again on return.
        .onChange(of: scenePhase) { phase in
            guard phase == .active else { stopReading(); return }
            refresh()
            result = nil
            bridge.reload(); revision += 1
            // Going inactive cancelled the waiting retry and any read in flight: start them
            // again while the row is still on screen (review-130d D6).
            switch Self.onActive(status: status, visible: visible, enabled: enabled, stale: bridge.directStatusUnsettled) {
            case .reschedule: status.map(show)
            case .read: check()
            case .none: break
            }
        }
        .onChange(of: enabled) { on in
            if !on { stopReading(); status = nil }
        }
        .onChange(of: bridge.record.acceptedRevision) { _ in
            // An automatic retry may replace the empty registration while its 404 is on screen.
            guard visible, enabled, scenePhase == .active, status == .unknownDevice else { return }
            bridge.followDirectStatus { show($0) }
        }
        // Low Power Mode and Background App Refresh can change from Control Center or Settings while this screen is open.
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in delegate.refreshNotificationSettings() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.backgroundRefreshStatusDidChangeNotification)) { _ in delegate.refreshNotificationSettings() }
    }

    // Act after the sheet has removed its topic, so repair never registers the throwaway.
    private func finishTest() {
        guard followUp else { return }
        followUp = false
        switch testVerdict {
        case .held: showingTopics = true
        case .warnings, .off: delegate.openNotificationSettings()
        default: repair()
        }
    }

    @ViewBuilder private func details(_ report: NtfyShBridge.Report) -> some View {
        Section(String(localized: "Details")) {
            NotificationStatusRow(title: DeliveryHealthCopy.permission, value:
                      DeliveryHealthCopy.permissionLabel(delegate.notificationAuthorizationStatus))
            NotificationStatusRow(title: DeliveryHealthCopy.phoneRegistration, value:
                      delegate.hasPhoneRegistration ? DeliveryHealthCopy.registered : DeliveryHealthCopy.waiting)
            NotificationStatusRow(title: DeliveryHealthCopy.pushRegistration, value:
                      delegate.hasPushRegistration ? DeliveryHealthCopy.registered : DeliveryHealthCopy.waiting)
            NotificationStatusRow(title: DeliveryHealthCopy.pendingTopics, value: String(pendingCount))
            bridgeRows(report)
            ForEach(delegate.notificationSwitches.warnings(), id: \.self, content: warningRow)
            if delegate.notificationAuthorizationStatus == .notDetermined {
                Button(DeliveryHealthCopy.allowNotifications) {
                    delegate.requestStandardNotificationAuthorization { result = nil }
                }
            } else {
                Button(DeliveryHealthCopy.openSettings) { delegate.openNotificationSettings() }
            }
            Button(repairing ? DeliveryHealthCopy.repairing : DeliveryHealthCopy.repair, action: repair)
                .disabled(repairing)
            // One row however many self-hosted topics there are (1.39): it opens the topic, or the list of them.
            let checkable = selfHostedSubscriptions
            if checkable.count == 1, let subscription = checkable.first {
                NavigationLink(destination: RelayTopicCheckView(subscription: subscription)) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(Self.wakeupCheckTitle)
                        Text(subscription.displayName()).font(.subheadline).foregroundColor(.secondary)
                    }
                }
                .accessibilityIdentifier("status-wakeup-check")
            } else if !checkable.isEmpty {
                NavigationLink(destination: WakeupCheckTopicsView(subscriptions: checkable)) {
                    NotificationStatusRow(title: Self.wakeupCheckTitle, value: String(checkable.count))
                }
                .accessibilityIdentifier("status-wakeup-check")
            }
            if let result {
                Text(result)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    static var wakeupCheckTitle: String { String(localized: "Check self-hosted wake-ups") }

    /// Servers ntf-ai.app watches directly: their topics don't wake through the upstream route the check tests.
    private var directWatched: Set<String> { Config.ntfyShBridgeEnabled ? NtfyShBridge.shared.directServers : [] }

    private var selfHostedSubscriptions: [Subscription] {
        subscriptions.subscriptions.filter {
            !$0.appOnly && Self.offersWakeupCheck(baseUrl: $0.baseUrl ?? "", directWatched: directWatched)
        }
    }

    static func offersWakeupCheck(baseUrl: String, directWatched: Set<String> = []) -> Bool {
        guard !directWatched.contains(normalizeBaseUrl(baseUrl)), RelayCheck.isSecureBase(baseUrl), let hostname = URL(string: baseUrl)?.host?.lowercased() else { return false }
        let host = hostname.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let appHost = URL(string: Config.appBaseUrl)?.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        // The app's own server under either name (ntfy-me.com, ntf-ai.app) and ntfy.sh, www forms too.
        return host != appHost && !HostedServer.isOwnHost("https://" + host) && host != "ntfy.sh" && host != "www.ntfy.sh"
    }

    private func warningRow(_ warning: NotificationWarning) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(warning.title)
                Text(warning.detail).font(.subheadline).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("status-warning-\(warning.rawValue)")
    }

    private func repair() {
        repairing = true
        result = nil
        let id = UUID()
        repairID = id
        UIApplication.shared.registerForRemoteNotifications()
        RegistrationRepair.wait(isReady: { delegate.hasPhoneRegistration && delegate.hasPushRegistration }) {
            guard repairID == id, repairing else { return }
            FcmSubscriptionReconciler.shared.reconcile(reason: "user requested repair") {
                DispatchQueue.main.async {
                    guard repairID == id else { return }
                    delegate.refreshNotificationSettings {
                        guard repairID == id else { return }
                        repairing = false
                        let registered = delegate.hasPhoneRegistration && delegate.hasPushRegistration
                        result = NotificationHealth.repairResult(permission: delegate.notificationAuthorizationStatus,
                            registered: registered, bindingsComplete: FcmSubscriptionReconciler.shared.isPushSetupComplete)
                    }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            guard repairID == id, repairing else { return }
            repairing = false
            result = DeliveryHealthCopy.repairTimeout
            repairID = UUID() // A late callback must not overwrite the timeout or a later attempt.
        }
    }

    @ViewBuilder private func bridgeRows(_ report: NtfyShBridge.Report) -> some View {
        let set = bridge.subscribedSet()
        NotificationStatusRow(title: NtfyShBridgeCopy.settingTitle, value: enabled ? NtfyShBridgeCopy.on : NtfyShBridgeCopy.off)
        // Removals the server hasn't confirmed, even with no topic left to show them (review-130c C2).
        // Off with topics left, their server rows already say the list is being removed.
        if report.removing > 0 && !report.optOutPending || report.optOutPending && report.groups.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "clock").foregroundColor(.secondary).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    if report.removing > 0 {
                        Text(NtfyShBridgeCopy.removing(report.removing))
                        Text(NtfyShBridgeCopy.removalUnconfirmed).font(.subheadline).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text(NtfyShBridgeCopy.reason(.removalPending)).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bridge-removing")
        }
        // Per server: how many topics are watched, then each topic that won't get banners and why.
        ForEach(report.groups, id: \.server) { group in
            let selfHosted = group.server != NtfyShAddress.canonical
            NotificationStatusRow(title: Self.serverLabel(group.server),
                                  value: enabled ? NtfyShBridgeCopy.watching(group.watching) : NtfyShBridgeCopy.off)
            if let hold = group.serverWide {
                heldRow(server: group.server, topic: nil, hold: hold, selfHosted: selfHosted)
                    .accessibilityIdentifier("bridge-held-server-\(Self.serverLabel(group.server))")
            }
            let held = group.topicHeld
            let shown = expanded.contains(group.server) ? held : Array(held.prefix(Self.maxHeldRows))
            ForEach(shown, id: \.topic) { row in
                heldRow(server: group.server, topic: row.topic, hold: row.hold, selfHosted: selfHosted)
                    .accessibilityIdentifier("bridge-held-\(row.topic)")
            }
            if held.count > shown.count {
                Button(NtfyShBridgeCopy.showMore(held.count - shown.count)) { expanded.insert(group.server) }
                    .accessibilityIdentifier("bridge-show-more-\(Self.serverLabel(group.server))")
            }
            if enabled, let panel = NtfyShBridge.directWatchPanel(group: group, optedIn: bridge.isDirectWatched(group.server),
                                                                 address: bridge.directAddress(group.server)) {
                // A new identity per panel, so "Turn on" turning the offer into `.on` counts the
                // state row as on screen (review-131 F3); only the `.on` panel registers.
                DirectWatchPanelView(bridge: bridge, server: group.server, panel: panel)
                    .id(panel)
                    .onAppear { if panel == .on { appeared("direct " + group.server) } }
                    .onDisappear { if panel == .on { disappeared("direct " + group.server) } }
            }
        }
        // The list's registration and connection matter only while some topic relies on it: a
        // setup whose servers wake the device on their own isn't shown the bridge's state (1.39).
        if enabled, report.reliesOnBridge {
            NotificationStatusRow(title: NtfyShBridgeCopy.lastRegistration, value: NtfyShBridgeCopy.lastRegistration(bridge.record))
            if !set.isEmpty {
                NotificationStatusRow(title: NtfyShBridgeCopy.connection,
                                      value: status.map(NtfyShBridgeCopy.status) ?? NtfyShBridgeCopy.checking)
            }
        }
        // About the topics listed above: nothing listed, no note (device check of build 62).
        if enabled, report.listsTopics {
            Text(NtfyShBridgeCopy.renewalNote).font(.footnote).foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("bridge-renewal-note")
        }
    }

    static let maxHeldRows = 20

    enum Resume: Equatable { case none, reschedule, read }

    /// What returning to the app restarts: a waiting read's retry, or the read that was cancelled
    /// before it answered, or a new one when what is shown is `stale` (a direct watch the last
    /// read doesn't settle). Nothing while the status rows are off screen or the bridge is off.
    static func onActive(status: NtfyShBridge.Status?, visible: Bool, enabled: Bool, stale: Bool = false) -> Resume {
        guard visible, enabled else { return .none }
        guard let status else { return .read }
        if case .waiting = status { return .reschedule }
        return stale ? .read : .none
    }

    static func serverLabel(_ server: String) -> String {
        server.replacingOccurrences(of: "https://", with: "")
    }

    /// A self-hosted topic held only for a reason about this device's list may still get banners
    /// from its own server; with no recent wake-up to prove it either way (a quiet topic), it isn't
    /// shown as a fault (1.39).
    static func heldSymbol(_ hold: NtfyShBridge.TopicHold, selfHosted: Bool) -> String {
        if hold.isPending { return "clock" }
        return selfHosted && hold.isAboutBridgeList ? "info.circle" : "exclamationmark.triangle.fill"
    }

    /// One topic and its reason, or (topic nil) a reason that holds for every topic on the server.
    @ViewBuilder
    private func heldRow(server: String, topic: String?, hold: NtfyShBridge.TopicHold, selfHosted: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: Self.heldSymbol(hold, selfHosted: selfHosted))
                .foregroundColor(Self.heldSymbol(hold, selfHosted: selfHosted).hasPrefix("exclamationmark") ? .orange : .secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                if let topic { Text(topic) }
                Text(NtfyShBridgeCopy.reason(hold, selfHosted: selfHosted)).font(topic == nil ? .body : .subheadline)
                    .foregroundColor(topic == nil ? .primary : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        if let topic, hold.offersCheckAgain {
            let hash = topicHash(baseUrl: server, topic: topic)
            // Driven by the stored check (review-130b #8): it clears when the check completes, the
            // topic is removed, or the arm times out.
            if SelfHostedWakeCheck.shared.isArmed(hash: hash) {
                Text(NtfyShBridgeCopy.checkArmed).font(.footnote).foregroundColor(.secondary)
            } else {
                Button(NtfyShBridgeCopy.checkAgain) {
                    NtfyShBridgeCheckAgain.run(hash: hash, bridge: bridge) { show($0) }
                }
                .accessibilityIdentifier("bridge-check-again-\(topic)")
            }
        }
    }

    private func appeared(_ row: String) {
        onScreen.insert(row)
        visible = true
        check()
    }

    private func disappeared(_ row: String) {
        guard onScreen.remove(row) != nil, onScreen.isEmpty else { return }
        visible = false
        stopReading()
    }

    /// The list first, then its status, read again while a direct watch's word isn't settled.
    private func check() {
        guard !checked else { return }
        checked = true
        status = nil
        bridge.sync(reason: "status screen opened") {
            bridge.followDirectStatus { show($0) }
        }
    }

    /// A read skipped for the server's pause says so and runs again when the pause ends, while
    /// the screen is open (review-130b #7).
    private func show(_ next: NtfyShBridge.Status) {
        status = next
        retry?.cancel()
        retry = nil
        guard case .waiting(let until) = next, visible, enabled else { return }
        let work = DispatchWorkItem {
            guard visible, enabled else { return }
            bridge.fetchStatus { show($0) }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(1, until.timeIntervalSinceNow + 1), execute: work)
    }

    /// Drops the scheduled read and the read in flight.
    private func stopReading() {
        retry?.cancel()
        retry = nil
        bridge.cancelStatus()
        checked = false
    }
}

/// "Check again" on a self-hosted topic: check its next message whatever the throttles say, and
/// refresh the bridge's connection evidence the diagnosis rests on.
enum NtfyShBridgeCheckAgain {
    static func run(hash: String, bridge: NtfyShBridge = .shared, wakes: SelfHostedWakeCheck = .shared,
                    status: ((NtfyShBridge.Status) -> Void)? = nil) {
        wakes.arm(hash: hash)
        bridge.fetchStatus { status?($0) }
    }
}

/// Every self-hosted topic the wake-up check can test, behind the one Notification status row (1.39).
struct WakeupCheckTopicsView: View {
    let subscriptions: [Subscription]

    /// By server, so each row shows only what tells topics apart.
    private var servers: [(server: String, topics: [Subscription])] {
        Dictionary(grouping: subscriptions) { NotificationStatusView.serverLabel(normalizeBaseUrl($0.baseUrl ?? "")) }
            .map { ($0.key, $0.value.sorted { ($0.topic ?? "") < ($1.topic ?? "") }) }
            .sorted { $0.server < $1.server }
    }

    var body: some View {
        List {
            ForEach(servers, id: \.server) { group in
                Section(header: Text(group.server)) {
                    ForEach(group.topics, id: \.objectID) { subscription in
                        NavigationLink(destination: RelayTopicCheckView(subscription: subscription)) {
                            Text(subscription.customDisplayName.flatMap { $0.isEmpty ? nil : $0 } ?? subscription.topic ?? "")
                        }
                    }
                }
            }
        }
        .navigationTitle(NotificationStatusView.wakeupCheckTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Consent is local to a selected topic. The relay API never sees this message or its credentials.
struct RelayTopicCheckView: View {
    @Environment(\.scenePhase) private var scenePhase
    let subscription: Subscription
    @StateObject private var check = RelayCheck()

    var body: some View {
        RelayCheckContentView(topicName: subscription.displayName(), baseUrl: subscription.baseUrl ?? "",
            state: check.state,
            prepare: { check.prepare(baseUrl: subscription.baseUrl ?? "", topic: subscription.topic ?? "") },
            approve: sendTest, cancel: check.cancel)
            .onDisappear { check.cancel() }
            .onChange(of: scenePhase) { if $0 != .active { check.cancel() } }
    }

    private func sendTest() {
        let keyState = Store.shared.topicKeyState(for: subscription)
        check.approve { completion in
            guard keyState != .unavailable else {
                completion(String(localized: "The encryption key is unavailable. Nothing was sent."))
                return
            }
            ApiService.shared.publish(subscription: subscription,
                user: Store.shared.getBasicUser(baseUrl: subscription.baseUrl ?? ""),
                message: String(localized: "This is a test notification from notif (wake-up forwarding check)."), title: String(localized: "Wake-up forwarding test"),
                encryptionKey: keyState.key,
                completionHandler: { completion(nil) }, failureHandler: { completion($0.userMessage) })
        }
    }
}


/// Pure presentation shared by the live flow and the simulator visual checks.
struct RelayCheckContentView: View {
    let topicName: String
    let baseUrl: String
    let state: RelayCheck.State
    let prepare: () -> Void
    let approve: () -> Void
    let cancel: () -> Void

    var body: some View {
        Form {
            Section(header: Text(String(localized: "Self-hosted wake-ups"))) {
                Text(topicName).fixedSize(horizontal: false, vertical: true)
                Text(baseUrl).font(.footnote).foregroundColor(.secondary)
                // The relay is the app's own server (RelayCheck's relayBaseUrl), named as the rest of the UI names it.
                Text(String(localized: "Check whether \(shortUrl(url: normalizeBaseUrl(Config.appBaseUrl))) receives forwarded wake-ups for this topic. This cannot prove delivery to your device."))
                    .fixedSize(horizontal: false, vertical: true)
                if state != .consent {
                    Button(String(localized: "Check relay support")) {
                        prepare()
                    }.disabled(state.isBusy)
                }
            }
            if state == .consent {
                Section(header: Text(String(localized: "Send a visible test?"))) {
                    Text(String(localized: "This sends one ordinary test message to this topic, visible to everyone subscribed. It uses your topic server's credentials and encryption settings. The relay receives only the topic hash, without your message or credentials."))
                        .fixedSize(horizontal: false, vertical: true)
                    Button(String(localized: "Send one test message"), action: approve)
                    Button(String(localized: "Cancel"), action: cancel)
                }
            }
            if let message = state.message {
                Section(header: Text(String(localized: "Check result"))) {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("relay-check-result")
                    if state.isBusy {
                        Button(String(localized: "Cancel check"), action: cancel)
                    }
                }
            }
            Section(header: Text(String(localized: "Server setup"))) {
                Text(String(localized: "Your server's upstream-base-url must be https://ntfy.sh, with instant banners on in Settings, or \(HostedServer.publicURL(normalizeBaseUrl(Config.appBaseUrl))). Its configured base-url must exactly match the server address used for this subscription, including scheme, port, path and spelling. The relay keeps only recent acceptance times (up to 2 minutes); it does not report device delivery."))
                    .font(.footnote).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .navigationTitle(String(localized: "Wake-up check"))
        .navigationBarTitleDisplayMode(.inline)
    }

}

/// Direct server watch (1.31) under a self-hosted server in Notification status: the server-side
/// fix first, then the offer, or (turned on) its state and the way to turn it off.
struct DirectWatchPanelView: View {
    @ObservedObject var bridge: NtfyShBridge
    let server: String
    let panel: NtfyShBridge.DirectWatchPanel
    @State private var copied = false

    private var label: String { shortUrl(url: server) }

    var body: some View {
        switch panel {
        case .unavailable(let why):
            // The same fix, and why ntf-ai.app can't be the second one here: no switch (review-131 F1).
            VStack(alignment: .leading, spacing: 8) {
                fix
                Text(NtfyShBridgeCopy.directReason(why)).font(.subheadline).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
                    .accessibilityIdentifier("direct-watch-unavailable-\(label)")
            }
            .padding(.vertical, 4)
        case .offer:
            VStack(alignment: .leading, spacing: 8) {
                fix
                Text(NtfyShBridgeCopy.offerWatch).font(.subheadline).padding(.top, 4)
                Text(NtfyShBridgeCopy.disclosure(label)).font(.subheadline).foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button(NtfyShBridgeCopy.turnOn) { bridge.setDirectWatch(server, on: true) }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("direct-watch-on-\(label)")
            }
            .padding(.vertical, 4)
            .accessibilityIdentifier("direct-watch-offer-\(label)")
        case .on:
            NotificationStatusRow(title: NtfyShBridgeCopy.directWatchTitle, value: bridge.directWatchState(server))
                .accessibilityIdentifier("direct-watch-state-\(label)")
            Button(NtfyShBridgeCopy.turnOff, role: .destructive) { bridge.setDirectWatch(server, on: false) }
                .accessibilityIdentifier("direct-watch-off-\(label)")
        }
    }

    /// The fix on the server, first wherever the server is diagnosed.
    @ViewBuilder private var fix: some View {
        Text(NtfyShBridgeCopy.offerTitle).font(.headline)
        Text(NtfyShBridgeCopy.offerFix).font(.subheadline)
        Text(NtfyShBridgeCopy.offerFixSetting)
            .font(.system(.footnote, design: .monospaced))
            .textSelection(.enabled)
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // A fill, not a background colour: it reads on the cell in light and dark.
            .background(Color(.tertiarySystemFill))
            .cornerRadius(6)
        Button(copied ? NtfyShBridgeCopy.copied : NtfyShBridgeCopy.copySetting) {
            UIPasteboard.general.string = NtfyShBridgeCopy.offerFixSetting
            copied = true
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("direct-watch-copy-\(label)")
    }
}
