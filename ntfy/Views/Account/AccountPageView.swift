// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

/// The account page, from the navigation-bar avatar: who you are and where, private topics, agent keys,
/// password and recovery code, sign out and delete.
struct AccountPageView: View {
    @ObservedObject var flow: AccountFlow

    enum PageSheet: String, Identifiable {
        case newKey, newTopic, recoveryCode, changePassword, deleteAccount, unlock
        var id: String { rawValue }
    }

    @State private var sheet: PageSheet?
    @State private var refreshing = false
    @State private var confirmSignOut = false
    /// A key or device whose swipe or menu asked to revoke it; the dialog anchors to that row.
    @State private var revoking: String?
    /// The key or device whose detail screen is open.
    @State private var detail: String?
    @State private var error: String?
    @State private var busy = false
    private var scrollToBottom = false
    private var pendingDetail: String?

    init(flow: AccountFlow) {
        self.flow = flow
        #if DEBUG
        let parts = (flow.scene ?? "").components(separatedBy: ".")
        if parts.first == "page", parts.count > 1 {
            if let sheet = PageSheet(rawValue: parts[1]) { _sheet = State(initialValue: sheet) }
            switch parts[1] {
            case "signOut": _confirmSignOut = State(initialValue: true); scrollToBottom = true
            case "bottom": scrollToBottom = true
            case "revoke": _revoking = State(initialValue: flow.snapshot.agentKeys.first?.token)
            case "key": _detail = State(initialValue: flow.snapshot.agentKeys.first?.token)
            case "keyRevoke": _detail = State(initialValue: flow.snapshot.agentKeys.first?.token)
            case "expiredKey": _detail = State(initialValue: flow.snapshot.agentKeys.dropFirst(2).first?.token)
            // The device row sits below the fold, where the list hasn't made its link yet: scroll, then push.
            case "device", "deviceSignOut": pendingDetail = flow.snapshot.deviceSignIns.first?.token; scrollToBottom = true
            default: break
            }
        }
        #endif
    }

    private var snapshot: AccountSnapshot { flow.snapshot }
    private var accountName: String { snapshot.username ?? "" }

    var body: some View {
        NavigationView {
            ScrollViewReader { proxy in
                List {
                    Section { header }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    attention
                    privateTopics
                    agentKeys
                    devices
                    security
                    Section {
                        Button { confirmSignOut = true } label: {
                            Text(String(localized: "Sign out")).foregroundColor(InboxColor.ink)
                        }
                        .hoverEffect(.highlight)
                        .accessibilityIdentifier("account-sign-out")
                        .modifier(AnchoredConfirm(
                            title: String(localized: "Sign out of notif?"),
                            message: String(localized: "You're signed in as \(accountName). Your private topics leave this device until you sign in again."),
                            confirmTitle: String(localized: "Sign out"), isPresented: $confirmSignOut, action: signOut))
                    }
                    Section {
                        Button(role: .destructive) { sheet = .deleteAccount } label: {
                            Text(String(localized: "Delete account"))
                        }
                        .hoverEffect(.highlight)
                        .accessibilityIdentifier("account-delete")
                    }
                    .id("account-bottom")
                }
                .listStyle(.insetGrouped)
                .onAppear {
                    if scrollToBottom { DispatchQueue.main.async { proxy.scrollTo("account-bottom", anchor: .bottom) } }
                    if let pendingDetail { DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { detail = pendingDetail } }
                }
            }
            .navigationTitle(String(localized: "Account"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: SheetCloseButton.placement) {
                    SheetCloseButton { flow.route = nil }
                        .accessibilityIdentifier("account-page-done")
                }
            }
            .refreshable { await flow.engine.refresh(); flow.reload() }
        }
        .navigationViewStyle(.stack)
        .task { await flow.engine.refresh(); flow.reload() }
        .sheet(item: $sheet) { which in pageSheet(which) }
        .modifier(SheetChrome(fitsColumn: false))
    }

    // MARK: Header

    private var header: some View {
        VStack(spacing: 10) {
            AccountAvatar(name: snapshot.username ?? "", side: 72)
            Text(breakableName(snapshot.username ?? ""))
                .font(.system(.title2, design: .rounded).weight(.bold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(snapshot.username ?? "")
                .accessibilityIdentifier("account-username")
            if !snapshot.isDefaultServer {
                // Someone else's server: its address is real information. The app's own server needs no name.
                Label(unbrokenHost(snapshot.serverLabel), systemImage: "server.rack")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .accessibilityLabel(String(localized: "Server: \(snapshot.serverLabel)"))
                    .accessibilityIdentifier("account-server")
            }
            // What the account carries between devices (#195), and what it doesn't.
            Text(String(localized: "Your account keeps the topics you follow on any server, but not your messages or your logins for other servers."))
                .font(.footnote)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .accessibilityIdentifier("account-keeps")
            if let error { AccountErrorBanner(message: error).padding(.horizontal, 4) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    @ViewBuilder private var attention: some View {
        if snapshot.needsSignIn {
            Section {
                attentionRow(symbol: "person.crop.circle.badge.exclamationmark",
                             title: String(localized: "Sign in again"),
                             detail: String(localized: "Signed out by the server"),
                             identifier: "account-sign-in-again") { flow.route = .signIn }
            }
        }
        if snapshot.privateTopicAvailability == .unavailable(.vaultLocked) {
            Section {
                attentionRow(symbol: "lock.trianglebadge.exclamationmark.fill",
                             title: String(localized: "Unlock private topics"),
                             detail: String(localized: "Password changed on another device"),
                             identifier: "account-unlock") { sheet = .unlock }
            }
        }
        if snapshot.recoveryCodePending || snapshot.recoveryCodeNeedsReset {
            Section {
                attentionRow(symbol: "key.fill",
                             title: String(localized: "Make a new recovery code"),
                             detail: String(localized: "Your recovery code needs your password."),
                             identifier: "account-finish-recovery") { sheet = .recoveryCode }
            }
        }
    }

    private func attentionRow(symbol: String, title: String, detail: String, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                AdaptiveRow {
                    Image(systemName: symbol).font(.title3).foregroundColor(Color(uiColor: .systemOrange))
                } text: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.body.weight(.semibold)).foregroundColor(.primary)
                        Text(detail).font(.subheadline).foregroundColor(.secondary)
                    }
                }
                Chevron()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .hoverEffect(.highlight)
        .accessibilityIdentifier(identifier)
    }

    // MARK: Private topics

    private var privateTopics: some View {
        Section {
            ForEach(snapshot.privateTopics) { row in
                Button { flow.open(topicURL: row.url) } label: {
                    HStack(spacing: 8) {
                        AdaptiveRow {
                            Image(systemName: "lock.fill").foregroundColor(InboxColor.ink)
                        } text: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).font(.body).foregroundColor(.primary)
                                Text(Self.lastMessage(row.lastMessage, now: Date())).font(.caption).foregroundColor(.secondary)
                            }
                        }
                        Chevron()
                    }
                    .padding(.vertical, 2)
                    .contentShape(Rectangle())
                }
                .hoverEffect(.highlight)
                .contextMenu {
                    Button { UIPasteboard.general.string = row.url } label: {
                        Label(String(localized: "Copy address"), systemImage: "link")
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button { UIPasteboard.general.string = row.url } label: {
                        Label(String(localized: "Copy address"), systemImage: "link")
                    }
                    .tint(InboxColor.ink)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("account-topic-\(row.title)")
            }
            if case .available = snapshot.privateTopicAvailability {
                Button { sheet = .newTopic } label: {
                    Label(String(localized: "New private topic"), systemImage: "plus.circle.fill").foregroundColor(InboxColor.ink)
                }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("account-new-topic")
            } else if let unavailable = unavailableRow {
                Label(unavailable, systemImage: "nosign").foregroundColor(.secondary)
                    .accessibilityIdentifier("account-topics-unavailable")
            }
        } header: {
            // At accessibility sizes the label goes under the header rather than squeezing beside it.
            AdaptiveStack {
                Text(String(localized: "Private topics"))
            } trailing: {
                Label(String(localized: "Encrypted"), systemImage: "lock.shield.fill")
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(InboxColor.ink)
                    .textCase(nil)
                    .accessibilityIdentifier("account-topics-encrypted")
            }
        }
    }

    /// Why New private topic isn't there, as the row where it would be (the locked case has its own row above).
    private var unavailableRow: String? {
        switch snapshot.privateTopicAvailability {
        case .unavailable(.limitReached): return String(localized: "Private topic limit reached")
        case .unavailable(.noReservations): return String(localized: "Not available on this server")
        default: return nil
        }
    }

    static func lastMessage(_ date: Date?, now: Date) -> String {
        guard let date else { return String(localized: "No messages yet") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return String(localized: "Last message \(formatter.localizedString(for: min(date, now), relativeTo: now))")
    }

    // MARK: Agent keys and devices

    private var agentKeys: some View {
        Section {
            ForEach(snapshot.agentKeys, id: \.token) { token in
                tokenRow(token, isDevice: false)
            }
            if snapshot.tokensListed {
                Button { sheet = .newKey } label: {
                    Label(String(localized: "New agent key"), systemImage: "plus.circle.fill").foregroundColor(InboxColor.ink)
                }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("account-new-key")
            } else {
                keysUnavailable
            }
        } header: {
            // On a server whose keys all reach the whole account, say so once here rather than on every row.
            AdaptiveStack {
                Text(String(localized: "Agent keys"))
            } trailing: {
                if !snapshot.agentKeysAreScoped && !snapshot.agentKeys.isEmpty {
                    FullAccessLabel()
                        .font(.footnote.weight(.semibold))
                        .textCase(nil)
                        .accessibilityIdentifier("account-keys-full-access")
                }
            }
        }
    }

    /// The server left the key list out (it couldn't read key scopes): the keys and devices are unknown, not
    /// none, so no "make your first key" here, just a quiet retry.
    private var keysUnavailable: some View {
        HStack(spacing: 8) {
            Text(String(localized: "Can't list keys and devices right now")).font(.body).foregroundColor(.primary)
            Spacer(minLength: 8)
            if refreshing {
                ProgressView().accessibilityLabel(String(localized: "In progress"))
            } else {
                Button(String(localized: "Try again")) {
                    refreshing = true
                    Task { await flow.engine.refresh(); flow.reload(); refreshing = false }
                }
                .buttonStyle(.borderless)
                .foregroundColor(InboxColor.ink)
                .hoverEffect(.highlight)
                .accessibilityIdentifier("account-keys-retry")
            }
        }
        .padding(.vertical, 4)
    }

    /// Other devices signed in to this account. Signing one out revokes its token; it needs the password to come back.
    @ViewBuilder private var devices: some View {
        if !snapshot.deviceSignIns.isEmpty {
            Section {
                ForEach(snapshot.deviceSignIns, id: \.token) { token in
                    tokenRow(token, isDevice: true)
                }
            } header: {
                Text(String(localized: "Other devices"))
            }
        }
    }

    /// A key or device: tap for its detail (with Revoke or Sign out), swipe or touch and hold for the same action.
    private func tokenRow(_ token: AccountInfo.Token, isDevice: Bool) -> some View {
        let canRevoke = token.provisioned != true
        return NavigationLink(tag: token.token, selection: $detail) {
            AccountTokenDetailView(token: token, isDevice: isDevice, scoped: snapshot.agentKeysAreScoped,
                                   startConfirming: flow.scene?.hasSuffix("Revoke") == true || flow.scene == "page.deviceSignOut") {
                revoke(token)
            }
        } label: {
            AgentKeyRow(token: token, isDevice: isDevice)
        }
        .hoverEffect(.highlight)
        .contextMenu {
            if canRevoke {
                Button(role: .destructive) { revoking = token.token } label: {
                    isDevice ? Label(String(localized: "Sign out this device"), systemImage: "rectangle.portrait.and.arrow.right")
                             : Label(String(localized: "Revoke key"), systemImage: "trash")
                }
            }
        }
        .swipeActions(edge: .trailing) {
            if canRevoke {
                // Only the confirmation removes the row.
                Button { revoking = token.token } label: {
                    isDevice ? Label(String(localized: "Sign out"), systemImage: "rectangle.portrait.and.arrow.right")
                             : Label(String(localized: "Revoke"), systemImage: "trash")
                }
                .tint(.red)
            }
        }
        .modifier(RevokeDialog(token: token, isDevice: isDevice,
                               isPresented: Binding(get: { revoking == token.token },
                                                    set: { if !$0 { revoking = nil } })) { revoke(token) })
    }

    // MARK: Security

    private var security: some View {
        Section {
            Button { sheet = .changePassword } label: { row(String(localized: "Change password"), symbol: "lock.rotation") }
                .hoverEffect(.highlight)
                .accessibilityIdentifier("account-change-password")
            if snapshot.supportsRecovery {
                Button { sheet = .recoveryCode } label: { row(String(localized: "New recovery code"), symbol: "key.fill") }
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("account-new-recovery")
            }
        } header: {
            Text(String(localized: "Security"))
        }
    }

    private func row(_ title: String, symbol: String) -> some View {
        HStack(spacing: 8) {
            AdaptiveRow {
                Image(systemName: symbol).foregroundColor(InboxColor.ink)
            } text: {
                Text(title).foregroundColor(.primary)
            }
            Chevron()
        }
        .contentShape(Rectangle())
    }

    // MARK: Sheets and actions

    @ViewBuilder private func pageSheet(_ which: PageSheet) -> some View {
        let close = { sheet = nil }
        switch which {
        case .newKey: NewAgentKeyView(flow: flow, onClose: close)
        case .newTopic: NewPrivateTopicView(flow: flow, onClose: close)
        case .recoveryCode:
            FinishRecoveryView(flow: flow, mode: snapshot.recoveryCodePending || snapshot.recoveryCodeNeedsReset ? .launch : .accountPage,
                               onClose: close)
        case .changePassword: ChangePasswordView(flow: flow, onClose: close)
        case .deleteAccount: DeleteAccountView(flow: flow, onClose: close)
        case .unlock: UnlockVaultView(flow: flow, onClose: close)
        }
    }

    private func signOut() {
        busy = true
        Task {
            await flow.engine.signOut()
            flow.reload()
            busy = false
            flow.route = nil
        }
    }

    private func revoke(_ token: AccountInfo.Token) {
        error = nil
        Task {
            do {
                try await flow.engine.deleteAccessToken(token.token)
                if detail == token.token { detail = nil }
                flow.reload()
            } catch {
                self.error = AccountErrorText.message(for: error)
            }
        }
    }
}

/// The trailing chevron of a row that opens something.
private struct Chevron: View {
    var body: some View {
        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundColor(Color(uiColor: .tertiaryLabel))
            .accessibilityHidden(true)
    }
}

/// Revoke a key or sign out a device, confirmed in a dialog anchored to the control that asked.
struct RevokeDialog: ViewModifier {
    let token: AccountInfo.Token
    let isDevice: Bool
    @Binding var isPresented: Bool
    let action: () -> Void

    private var name: String { AgentKeyRow.name(token, isDevice: isDevice) }

    func body(content: Content) -> some View {
        content.modifier(AnchoredConfirm(
            title: isDevice ? String(localized: "Sign out \(name)?") : String(localized: "Revoke \(name)?"),
            message: isDevice ? String(localized: "It needs your password to sign in again.")
                              : String(localized: "Anything using this key stops working right away."),
            confirmTitle: isDevice ? String(localized: "Sign out") : String(localized: "Revoke key"),
            isPresented: $isPresented, action: action))
    }
}

/// One key or device in full, from tapping its row: what it is, when it lapses, when it was last used, what it can
/// do, and a red Revoke (or Sign out) in a section of its own.
struct AccountTokenDetailView: View {
    let token: AccountInfo.Token
    let isDevice: Bool
    let scoped: Bool
    var startConfirming = false
    let onRevoke: () -> Void
    @State private var confirming = false

    var body: some View {
        List {
            Section {
                value(String(localized: "Name"), AgentKeyRow.name(token, isDevice: isDevice))
                if !isDevice { value(String(localized: "Expires"), expires, tint: expired ? InboxColor.error : nil) }
                value(String(localized: "Last used"), lastUsed)
                if !isDevice {
                    if scoped {
                        value(String(localized: "Access"), String(localized: "Messages on your topics"))
                    } else {
                        value(String(localized: "Access"), String(localized: "Full access"), symbol: "exclamationmark.triangle.fill",
                              symbolTint: Color(uiColor: .systemOrange))
                    }
                }
            }
            if token.provisioned != true {
                Section {
                    Button(role: .destructive) { confirming = true } label: {
                        Text(isDevice ? String(localized: "Sign out this device") : String(localized: "Revoke key"))
                    }
                    .hoverEffect(.highlight)
                    .accessibilityIdentifier("token-revoke")
                    .modifier(RevokeDialog(token: token, isDevice: isDevice, isPresented: $confirming, action: onRevoke))
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(AgentKeyRow.name(token, isDevice: isDevice))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if startConfirming { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { confirming = true } }
        }
    }

    private var expired: Bool {
        guard let expires = token.expires, expires > 0 else { return false }
        return Date(timeIntervalSince1970: TimeInterval(expires)) < Date()
    }

    private var expires: String {
        guard let expires = token.expires, expires > 0 else { return String(localized: "Never") }
        let date = Date(timeIntervalSince1970: TimeInterval(expires)).formatted(date: .abbreviated, time: .omitted)
        return expired ? String(localized: "Expired \(date)") : date
    }

    private var lastUsed: String {
        guard let used = token.lastAccess, used > 0 else { return String(localized: "Not used yet") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: min(Date(timeIntervalSince1970: TimeInterval(used)), Date()), relativeTo: Date())
    }

    private func value(_ label: String, _ value: String, symbol: String? = nil, tint: Color? = nil,
                       symbolTint: Color? = nil) -> some View {
        AdaptiveValue(label: label, value: value, symbol: symbol, tint: tint, symbolTint: symbolTint)
    }
}

/// A label with its value trailing, which stacks at accessibility sizes so neither is squeezed.
private struct AdaptiveValue: View {
    let label: String
    let value: String
    var symbol: String?
    var tint: Color?
    /// Colours only the symbol; the words keep the readable text colour.
    var symbolTint: Color?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var valueView: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).foregroundColor(symbolTint ?? tint ?? .secondary) }
            Text(value).multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .foregroundColor(tint ?? .secondary)
        }
    }

    var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text(label)
                    valueView
                }
            } else {
                HStack {
                    Text(label)
                    Spacer(minLength: 12)
                    valueView
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// "Full access": the warning triangle in orange, the words in the readable secondary colour (orange text on white
/// is about 2:1).
struct FullAccessLabel: View {
    var body: some View {
        Label {
            Text(String(localized: "Full access")).foregroundColor(.secondary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(Color(uiColor: .systemOrange))
        }
    }
}

/// The signed-in circle at page size: the avatar's deep emerald and white initial.
struct AccountAvatar: View {
    let name: String
    var side: CGFloat = 72

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(uiColor: AccountBadge.top), Color(uiColor: AccountBadge.bottom)],
                                 startPoint: .top, endPoint: .bottom))
            .frame(width: side, height: side)
            .overlay(
                Text(AccountBadgeState.signedIn(name: name).initial ?? "")
                    .font(.system(size: side * 0.48, weight: .heavy, design: .rounded))
                    .foregroundColor(.white)
            )
            .accessibilityHidden(true)
    }
}

/// One key or device: its name, when it expires and when it was last used. The value itself was shown once and never
/// again. Whether keys reach the whole account is said once, in the Agent keys header.
struct AgentKeyRow: View {
    let token: AccountInfo.Token
    var isDevice = false

    static func name(_ token: AccountInfo.Token, isDevice: Bool) -> String {
        if let label = token.label, !label.isEmpty { return label }
        return isDevice ? String(localized: "Unnamed device") : String(localized: "Unnamed key")
    }

    var body: some View {
        HStack(spacing: 8) {
            AdaptiveRow {
                Image(systemName: isDevice ? "laptopcomputer.and.iphone" : "key.fill").foregroundColor(InboxColor.ink)
            } text: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.name(token, isDevice: isDevice)).font(.body).foregroundColor(.primary)
                    Text(Self.detail(token, now: Date(), showsExpiry: !isDevice)).font(.caption).foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    static func detail(_ token: AccountInfo.Token, now: Date, showsExpiry: Bool = true) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        var parts: [String] = []
        if !showsExpiry {
            // A device's sign-in: only when it was last used matters.
        } else if let expires = token.expires, expires > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(expires))
            parts.append(date < now ? String(localized: "Expired")
                         : String(localized: "Expires \(formatter.localizedString(for: date, relativeTo: now))"))
        } else {
            parts.append(String(localized: "Never expires"))
        }
        if let used = token.lastAccess, used > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(used))
            parts.append(String(localized: "Used \(formatter.localizedString(for: min(date, now), relativeTo: now))"))
        } else {
            parts.append(String(localized: "Not used yet"))
        }
        return parts.joined(separator: " · ")
    }
}

/// An HStack that becomes a leading VStack at accessibility text sizes.
private struct AdaptiveStack<Leading: View, Trailing: View>: View {
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) { leading(); trailing() }
        } else {
            HStack { leading(); Spacer(); trailing() }
        }
    }
}
