// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI

/// Everything about one topic that isn't its messages: name and icon, how it alerts, how it looks and how to send to it.
struct TopicSettingsView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject var subscription: Subscription
    @ObservedObject private var layoutStore = TopicLayoutStore.shared
    @ObservedObject private var bridge = NtfyShBridge.shared
    @ObservedObject private var appLinks = AppLinkMemory.shared
    @ObservedObject private var groups = TopicGroupStore.shared
    @State private var name = ""
    /// What the name field started with, so only a change made here is saved, not one that came from another device.
    @State private var savedName = ""
    @State private var loaded = false
    @State private var sound = ""
    @State private var quietAlert = ""
    @State private var quietHours = QuietHours.load()
    @State private var confirmMove = false
    @State private var movedAddress: String?
    @State private var moveError: String?
    @State private var moving = false
    @State private var connecting = false
    /// Bumped when the bridge, the access cache or a wake check changes in any process.
    @State private var revision = 0

    private var identity: String { subscription.objectID.uriRepresentation().absoluteString }
    private var baseUrl: String { subscription.baseUrl ?? "" }

    var body: some View {
        Form {
            Section {
                nameRow
                NavigationLink(destination: TopicIconPickerView(subscription: subscription)) {
                    HStack {
                        SettingsRow(title: String(localized: "Icon"), symbol: AppSymbol.topicIcon)
                        TopicAvatar(name: subscription.shortDisplayName(), address: subscription.urlString(),
                                    subscriptionIdentity: subscription.iconIdentity, size: 28)
                            .accessibilityHidden(true)
                    }
                }
                .accessibilityIdentifier("topic-icon-action")
                NavigationLink(destination: TopicGroupPickerView(subscription: subscription)) {
                    SettingsRow(title: String(localized: "Group"), symbol: AppSymbol.group,
                                value: groups.book.group(of: subscription.groupIdentity)?.name ?? String(localized: "None"))
                }
                .accessibilityIdentifier("topic-group")
            }
            notifications
            moveSection
            Section(header: Text(String(localized: "Display"))) {
                Toggle(isOn: Binding(get: { subscription.pinned }, set: { store.setPinned($0, forSubscription: subscription) })) {
                    SettingsRow(title: String(localized: "Pinned"), symbol: AppSymbol.pin())
                }
                .accessibilityIdentifier("topic-pinned")
                Toggle(isOn: Binding(
                    get: {
                        _ = layoutStore.revision
                        return layoutStore.isCompact(for: subscription)
                    },
                    set: { layoutStore.setCompact($0, for: subscription) }
                )) {
                    SettingsRow(title: String(localized: "Compact layout"), symbol: "list.bullet.rectangle")
                }
                .accessibilityIdentifier("topic-compact-layout")
            }
            sending
            appLinksSection
            if let date = subscription.subscribedAt {
                Section {
                    NotificationStatusRow(title: String(localized: "Subscribed"),
                                          value: date.formatted(.dateTime.year().month(.abbreviated).day().hour().minute()))
                        .accessibilityIdentifier("topic-subscribed-date")
                }
            }
        }
        .brandSwitchStyle()
        .navigationTitle(String(localized: "Topic settings"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: load)
        .onDisappear(perform: saveName)
        .onReceive(NotificationCenter.default.publisher(for: .ntfyShBridgeStateChanged)) { _ in
            bridge.reload(); revision += 1
        }
        .sheet(isPresented: $connecting) {
            ConnectAgentSheet(baseUrl: baseUrl, topic: subscription.topicName(), isShowing: $connecting)
                .environmentObject(store)
        }
    }

    /// From 1.45: the apps whose links this topic's messages open without asking. Shown only when
    /// the person chose "Always" for one; removing a row brings the question back.
    @ViewBuilder
    private var appLinksSection: some View {
        let schemes = appLinks.schemes(baseUrl: subscription.baseUrl, topic: subscription.topic).sorted()
        if !schemes.isEmpty {
            Section(header: Text(String(localized: "Open without asking")),
                    footer: Text(String(localized: "Links to these apps in this topic's messages open without asking. Remove one to be asked again."))) {
                ForEach(schemes, id: \.self) { scheme in
                    HStack {
                        SettingsRow(title: String(format: String(localized: "%@ links"), scheme), symbol: "arrow.up.forward.app")
                        Button {
                            appLinks.forget(scheme: scheme, baseUrl: subscription.baseUrl, topic: subscription.topic)
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundColor(.red).imageScale(.large)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(String(format: String(localized: "Ask again for %@ links"), scheme))
                        .accessibilityIdentifier("topic-app-link-remove-\(scheme)")
                    }
                }
                .onDelete { offsets in
                    offsets.map { schemes[$0] }.forEach {
                        appLinks.forget(scheme: $0, baseUrl: subscription.baseUrl, topic: subscription.topic)
                    }
                }
            }
        }
    }

    /// The topic itself is the placeholder. Clearing a custom name restores that default.
    private var nameRow: some View {
        let field = TextField(subscription.topicName(), text: $name)
            .autocapitalization(.none)
            .disableAutocorrection(true)
            .submitLabel(.done)
            .onSubmit(saveName)
            .accessibilityLabel(String(localized: "Name"))
            .accessibilityIdentifier("topic-name")
        return Label {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Name")).accessibilityHidden(true)
                    field
                }
            } else {
                HStack {
                    Text(String(localized: "Name")).accessibilityHidden(true)
                    field.multilineTextAlignment(.trailing)
                }
            }
        } icon: {
            Image(systemName: AppSymbol.rename).foregroundColor(.accentColor).accessibilityHidden(true)
        }
    }

    private var notifications: some View {
        Section {
            NavigationLink(destination: TopicMuteView(subscription: subscription)) {
                SettingsRow(title: subscription.notifyFor == .all ? String(localized: "topic.mute.title", defaultValue: "Mute topic")
                                : String(localized: "Mute settings"), symbol: AppSymbol.mute(),
                            value: muteValue)
            }
            NavigationLink(destination: SoundLevelsView(subscription: subscription)) {
                SettingsRow(title: String(localized: "Notification sound"), symbol: AppSymbol.sound, value: sound)
            }
            NavigationLink(destination: QuietTopicView(subscription: subscription)) {
                SettingsRow(title: String(localized: "Alert if quiet"), symbol: AppSymbol.alertIfQuiet, value: quietAlert)
            }
            if quietHours.enabled {
                Toggle(isOn: Binding(get: { quietHours.allows(subscription) }, set: { allowed in
                    quietHours = QuietHours.load()
                    quietHours.setAllowed(allowed, subscription)
                    quietHours.save()
                    QuietTopicAlerts.shared.refreshQuietHours()
                })) {
                    SettingsRow(title: String(localized: "Allow during quiet hours"), symbol: "moon")
                }
                .accessibilityIdentifier("topic-quiet-hours-exception")
            }
            if let state = bannerState {
                NavigationLink {
                    NotificationSettingsView()
                } label: {
                    SettingsRow(title: NtfyShBridgeCopy.instantBanners, symbol: "bolt", value: bannerValue(state),
                                needsAttention: hold(state).map { !$0.isPending } ?? false)
                }
                .accessibilityIdentifier("topic-instant-banners")
                if let hold = hold(state), hold.offersCheckAgain { checkAgain }
            }
        } header: {
            Text(String(localized: "Notifications"))
        } footer: {
            if let state = bannerState, let hold = hold(state) {
                Text(NtfyShBridgeCopy.reason(hold, selfHosted: !NtfyShAddress.isNtfySh(baseUrl)))
            }
        }
    }

    @ViewBuilder
    private var moveSection: some View {
        if let movedAddress {
            Section {
                SendAddressRow(address: movedAddress, showScheme: true)
                    .accessibilityIdentifier("topic-send-address")
            } header: {
                Text(String(localized: "Moved. Now change where your scripts send."))
            }
        } else if NtfyShAddress.isNtfySh(baseUrl) {
            let title = String(localized: "Move to ntf-ai.app")
            let address = HostedServer.publicURL(topicUrl(baseUrl: HostedServer.canonicalBaseURL,
                                                         topic: subscription.topicName()))
            Section {
                if subscription.encrypted {
                    Text(String(localized: "Encrypted topics can’t move because their keys depend on the address."))
                } else {
                    Button { confirmMove = true } label: {
                        HStack {
                            Text(title)
                            if moving { Spacer(); ProgressView() }
                        }
                    }
                        .disabled(moving)
                        .accessibilityIdentifier("topic-move-hosted")
                        .alert(title, isPresented: $confirmMove) {
                            Button(String(localized: "Cancel"), role: .cancel) {}
                            Button(title) { checkThenMove(to: address) }
                        } message: {
                            Text(String(localized: "Messages sent to ntfy.sh will no longer arrive here. Change your scripts and services to send to the new address. Anyone who knows it can read and send messages:") + "\n\n" + address)
                        }
                    if let moveError { Text(moveError).foregroundColor(.red) }
                }
            } footer: {
                if !subscription.encrypted {
                    Text(String(localized: "Alerts keep coming when ntfy.sh restarts. If you already follow this topic on ntf-ai.app, the two become one, with the settings from here."))
                }
            }
        }
    }

    /// The same name can be somebody's private topic on our server. Ask before anything moves.
    private func checkThenMove(to address: String) {
        moving = true
        moveError = nil
        let server = HostedServer.canonicalBaseURL
        ApiService.shared.checkAuth(baseUrl: server, topic: subscription.topicName(),
                                    user: store.getTransportCredential(baseUrl: server)) { result in
            DispatchQueue.main.async {
                moving = false
                switch result {
                case .Success: moveTopic(to: address)
                case .Unauthorized: moveError = String(localized: "This topic name is private on ntf-ai.app, so nothing was moved.")
                case .Error(let reason): moveError = reason
                }
            }
        }
    }

    private func moveTopic(to address: String) {
        saveName()
        do {
            try NtfyShMoveMigration.move(subscription, store: store)
            movedAddress = address
            loaded = false
            load()
            QuietTopicAlerts.shared.refreshQuietHours()
        } catch NtfyShMoveMigration.Failure.encrypted {
            moveError = String(localized: "Encrypted topics can’t move because their keys depend on the address.")
        } catch {
            moveError = String(localized: "Couldn’t move this topic. Try again.")
        }
    }

    private var qrWarning: String {
        let topic = subscription.topicName()
        return TopicQRCode.warning(
            isPrivate: AccountRecords.shared.record(baseURL: baseUrl)?.privateTopics?.contains(topic) == true,
            hold: bannerState.flatMap(hold),
            hasSavedAuth: store.getBasicUser(baseUrl: baseUrl) != nil || !KeychainCredentialStore.shared.httpHeaders(baseUrl: baseUrl).isEmpty
        )
    }

    private var sending: some View {
        Section(header: Text(String(localized: "Sending"))) {
            if movedAddress == nil {
                SendAddressRow(address: PublishCommand.publishUrl(baseUrl: baseUrl, topic: subscription.topicName()))
                    .accessibilityIdentifier("topic-send-address")
            }
            Button { connecting = true } label: {
                SettingsRow(title: ConnectAgentView.title, symbol: "point.3.connected.trianglepath.dotted", opensSheet: true)
            }
            .accessibilityIdentifier("topic-connect-agent")
            NavigationLink(destination: TopicQRCodeView(baseUrl: baseUrl, topic: subscription.topicName(),
                                                        warning: qrWarning,
                                                        topicShare: .topic(subscription, store: store))) {
                SettingsRow(title: String(localized: "QR code"), symbol: AppSymbol.qrCode)
            }
            NavigationLink(destination: TopicEncryptionView(subscription: subscription)) {
                SettingsRow(title: String(localized: "End-to-end encryption"), symbol: AppSymbol.encryption,
                            value: subscription.encrypted ? String(localized: "On") : String(localized: "Off"))
            }
        }
    }

    /// Whether this topic gets instant banners, and why not (NtfyShBridge.topicState).
    /// None for a topic kept in the app only (1.45): it asks for no banners.
    private var bannerState: NtfyShBridge.TopicState? {
        guard !subscription.appOnly, let baseUrl = subscription.baseUrl, let topic = subscription.topic else { return nil }
        _ = revision
        return bridge.topicState(baseUrl: baseUrl, topic: topic, fcmBound: subscription.fcmSubscribed)
    }

    private var muteValue: String {
        if subscription.appOnly { return TopicMute.appOnlyLabel }
        if !TopicMute.isMuted(until: subscription.mutedUntil), subscription.notifyFor != .all {
            return subscription.notifyFor.title
        }
        return TopicMute.value(until: subscription.mutedUntil)
    }

    private func hold(_ state: NtfyShBridge.TopicState) -> NtfyShBridge.TopicHold? {
        if case .held(let hold) = state { return hold }
        return nil
    }

    private func bannerValue(_ state: NtfyShBridge.TopicState) -> String {
        guard let hold = hold(state) else { return NtfyShBridgeCopy.on }
        return hold.isPending ? NtfyShBridgeCopy.pending : NtfyShBridgeCopy.off
    }

    @ViewBuilder private var checkAgain: some View {
        let hash = topicHash(baseUrl: baseUrl, topic: subscription.topicName())
        // Driven by the stored check (review-130b #8): it clears when the check
        // completes, the topic is removed, or the arm times out.
        if SelfHostedWakeCheck.shared.isArmed(hash: hash) {
            Text(NtfyShBridgeCopy.checkArmed).font(.footnote).foregroundColor(.secondary)
        } else {
            Button(NtfyShBridgeCopy.checkAgain) { NtfyShBridgeCheckAgain.run(hash: hash, bridge: bridge) }
                .accessibilityIdentifier("topic-check-again")
        }
    }

    /// Also on the way back from a page, so each row shows what was just chosen there.
    private func load() {
        if !loaded {
            let displayName = subscription.shortDisplayName()
            name = displayName == subscription.topicName() ? "" : displayName
            savedName = name
            loaded = true
        }
        sound = Self.soundSummary(topic: identity, library: .shared)
        let interval = QuietTopicAlerts.shared.interval(for: identity)
        // Held while the topic is kept in the app only (1.45).
        quietAlert = interval == 0 || subscription.appOnly ? String(localized: "Off") : QuietTopicAlerts.intervalTitle(interval)
        quietHours = QuietHours.load()
    }

    /// What its messages play, and how many other sounds the topic has for urgent ones: "Chime +1".
    static func soundSummary(topic identity: String, library: TopicSoundLibrary) -> String {
        let messages = library.soundName(.messages, topic: identity)
        let urgent = Set([SoundLevel.high, .maximum].filter { library.resolvedChoice(for: identity, $0) != nil }
            .map { library.soundName($0, topic: identity) }).subtracting([messages])
        return library.title(messages) + (urgent.isEmpty ? "" : " +\(urgent.count)")
    }

    private func saveName() {
        // The topic can go while its settings are open: unsubscribed on another device.
        guard loaded, name != savedName, !subscription.isDeleted, subscription.managedObjectContext != nil,
              let chosen = subscription.rename(to: name) else { return }
        savedName = name
        store.updateSubscription(subscription: subscription, displayName: chosen)
        AccountTopicsChange.announce(baseUrl: subscription.baseUrl)
    }
}

/// The menu item that opens it, in the topic's menu and on its row in Topics.
struct TopicSettingsButton: View {
    @ObservedObject var subscription: Subscription
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(String(localized: "Topic settings"), systemImage: "slider.horizontal.3")
        }
        .accessibilityIdentifier("topic-settings")
        if HostedServerOffer.destination(for: subscription.baseUrl ?? "", encrypted: subscription.encrypted) != nil {
            Button(action: action) {
                Label(String(localized: "Move to ntf-ai.app"), systemImage: "arrow.right.circle")
            }
        }
    }
}

/// "Send messages to" and the whole address an app or script posts to. A tap copies it.
struct SendAddressRow: View {
    let address: String
    var showScheme = false
    @State private var copied: String?

    var body: some View {
        Button {
            UIPasteboard.general.string = address
            copied = address
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Send messages to")).font(.subheadline).foregroundColor(.secondary)
                    Text(showScheme ? address : shortUrl(url: address)).foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: copied == address ? "checkmark" : AppSymbol.copyText).accessibilityHidden(true)
            }
        }
        .accessibilityHint(String(localized: "Copies the address"))
    }
}

extension QuietHours {
    private static func identity(_ subscription: Subscription) -> String {
        topicUrl(baseUrl: normalizeBaseUrl(subscription.baseUrl ?? ""), topic: subscription.topicName())
    }

    func allows(_ subscription: Subscription) -> Bool { exceptions.contains(Self.identity(subscription)) }

    mutating func setAllowed(_ allowed: Bool, _ subscription: Subscription) {
        let identity = Self.identity(subscription)
        exceptions.removeAll { $0 == identity }
        if allowed { exceptions.append(identity) }
    }
}

extension TopicMute {
    /// The short form for a row: off, on, or until when.
    static func value(until: Date?, now: Date = Date()) -> String {
        guard let until, isMuted(until: until, now: now) else { return String(localized: "Off") }
        if until == .distantFuture { return String(localized: "On") }
        let time = until.formatted(date: .omitted, time: .shortened)
        let when = Calendar.current.isDate(until, inSameDayAs: now)
            ? time : until.formatted(.dateTime.weekday(.abbreviated)) + " " + time
        return String(localized: "Until \(when)")
    }
}
