// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UserNotifications

struct SubscriptionAddView: View {
    private let tag = "SubscriptionAddView"
    
    @Binding var isShowing: Bool
    private let topicLink: TopicLink?
    private let checkNotificationStatus: ((@escaping (UNAuthorizationStatus) -> Void) -> Void)?
    
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var delegate: AppDelegate
    @Environment(\.sizeCategory) private var sizeCategory
    @StateObject private var session = SubscriptionAddSession()
    @State private var topic: String = ""
    @State private var useAnother: Bool = false
    @State private var baseUrl: String = ""
    @FocusState private var serverFieldFocused: Bool
    
    @State private var showLogin: Bool = false
    @State private var showAccountTopics = false
    @State private var login = ServerLoginInput()
    
    @State private var loading = false
    @State private var addError: String?
    @State private var loginError: String?
    /// The topic URL just subscribed to, while the notification-permission explanation is showing.
    @State private var primingTopicCount = 1
    @State private var primingTopicUrl: String?
    @State private var primingBaseUrl: String?
    @State private var loginTarget: (baseUrl: String, topic: String)?
    @State private var showScanner = false
    /// The topic address read from a QR code, filling the sheet the same way a Universal Link does.
    @State private var scannedLink: TopicLink?
    @State private var showServerDetails = false
    /// Step 2 (DECISION change 10): the topic just added, shown as "Connect an AI or app".
    @State private var connecting: ConnectStep?

    struct ConnectStep: Equatable {
        let baseUrl: String
        let topic: String
        let url: String
    }

    /// - Parameter newAgentTopic: opened to connect an agent, so a hard-to-guess name on the default
    ///   server is filled in and Subscribe goes straight on to "Connect an AI or app".
    init(isShowing: Binding<Bool>, topicLink: TopicLink? = nil, newAgentTopic: Bool = false,
         checkNotificationStatus: ((@escaping (UNAuthorizationStatus) -> Void) -> Void)? = nil) {
        self.topicLink = topicLink
        self.checkNotificationStatus = checkNotificationStatus
        _isShowing = isShowing
        _topic = State(initialValue: topicLink?.topic ?? (newAgentTopic ? TopicNameGenerator.random() : ""))
        _useAnother = State(initialValue: topicLink != nil)
        _baseUrl = State(initialValue: topicLink.map { HostedServer.publicURL($0.server) } ?? "")
    }

    private var subscriptionManager: SubscriptionManager {
        return SubscriptionManager(store: store)
    }
    
    var body: some View {
        NavigationView {
            // This is a little weird, but it works. The nagivation link for the login view
            // is rendered in the backgroun (it's hidden), abd we toggle it manually.
            // If anyone has a better way to do a two-page layout let me know.
            
            Group {
                if let connecting {
                    ConnectAgentView(baseUrl: connecting.baseUrl, topic: connecting.topic) {
                        resetAndHide(openingTopicUrl: connecting.url)
                    }
                    .navigationBarHidden(true)
                } else if let primingTopicUrl {
                    permissionPrimingView(topicUrl: primingTopicUrl)
                } else {
                    addView
                        // Cmd-Return subscribes from either field. It's the content's key command: in
                        // this NavigationView a toolbar button's shortcut never fired (OBSERVED 2026-12-07).
                        .background(Button(String(localized: "Subscribe"), action: submitFromKeyboard)
                            .keyboardShortcut(.return, modifiers: .command)
                            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true))
                }
            }
                .background(Group {
                    NavigationLink(
                        destination: loginView,
                        isActive: $showLogin
                    ) {
                        EmptyView()
                    }
                })
        }
        .brandSwitchStyle()
        .onAppear { if isShowing { session.reopen() } }
        .onChange(of: isShowing) { if $0 { session.reopen() } else { session.dismissed() } }
        .onChange(of: showLogin) { if !$0, loginTarget != nil { session.cancelCheck(); loading = false; loginTarget = nil } }
        .onDisappear { session.dismissed() }
        .alert(isPresented: $showServerDetails) {
            Alert(title: Text(shortUrl(url: normalizeBaseUrl(Config.appBaseUrl))),
                  message: Text(Config.subscriptionServerFooter(baseUrl: selectedBaseUrl, useAnother: false)),
                  dismissButton: .default(Text("OK")))
        }
    }
    
    private var topicField: some View {
        TextField(String(localized: "Topic name"), text: $topic)
            .disableAutocapitalization()
            .disableAutocorrection(true)
            .submitLabel(SubscriptionAddReturn.topicField(useAnother: useAnother).label)
            .onSubmit {
                if SubscriptionAddReturn.topicField(useAnother: useAnother) == .nextField { serverFieldFocused = true }
            }
            .onChange(of: topic) { text in
                // Senders share the whole address; it was refused as an invalid topic name.
                guard let link = SubscriptionAddServer.pastedAddress(text) else { return }
                let server = HostedServer.publicURL(link.server)
                let defaultServer = store.getDefaultBaseUrl()
                topic = link.topic
                useAnother = SubscriptionAddServer.selectedBaseUrl(useAnother: true, input: server, defaultBaseUrl: defaultServer)
                    != SubscriptionAddServer.selectedBaseUrl(useAnother: false, input: "", defaultBaseUrl: defaultServer)
                baseUrl = useAnother ? server : ""
            }
    }

    /// Return in the server field, the form's last, and Cmd-Return subscribe as the Subscribe button does.
    private func submitFromKeyboard() {
        guard !loading, isAddViewValid() else { return }
        subscribeOrShowLoginAction()
    }

    // On a public server the topic name is the password, and a newcomer has no idea what makes a
    // good one. One tap fills in an unguessable name.
    private var randomButton: some View {
        Button {
            topic = TopicNameGenerator.random()
        } label: {
            Label(String(localized: "Random"), systemImage: "dice")
                .font(.subheadline)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(String(localized: "Random topic name"))
        .accessibilityHint(String(localized: "Fills in a hard-to-guess topic name"))
    }

    private var addView: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section(
                    // Subscribe is disabled until the input is valid. Saying why beats a greyed
                    // out button the user can't explain — "already subscribed" in particular
                    // looked identical to the app simply not responding.
                    footer: Text(topicFooterText)
                ) {
                    // Beside the field the button squeezed to "R / and…" at the largest text sizes,
                    // so there it gets its own line.
                    if sizeCategory.isAccessibilityCategory {
                        VStack(alignment: .leading) {
                            topicField
                            randomButton
                        }
                    } else {
                        HStack {
                            topicField
                            randomButton
                        }
                    }
                }
                Section(footer: VStack(alignment: .leading, spacing: 4) {
                    ServerFooterText(text: serverFooterText)
                        .fixedSize(horizontal: false, vertical: true)
                    // The short footer leaves who runs the server, and how it relates to ntfy.sh,
                    // one tap away instead of six lines under every new topic.
                    if showsShortServerFooter {
                        Button {
                            showServerDetails = true
                        } label: {
                            Label(String(localized: "About this server"), systemImage: "info.circle")
                                .font(.footnote)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("subscription-server-about")
                    }
                }) {
                    Toggle(String(localized: "Use another server"), isOn: $useAnother)
                    if useAnother {
                        TextField(SubscriptionAddServer.placeholder(defaultBaseUrl: store.getDefaultBaseUrl()), text: $baseUrl)
                            .accessibilityLabel(String(localized: "Server URL"))
                            .accessibilityIdentifier("subscription-server-url")
                            .accessibilityHint(SubscriptionAddServer.placeholder(defaultBaseUrl: store.getDefaultBaseUrl()))
                            .disableAutocapitalization()
                            .disableAutocorrection(true)
                            .focused($serverFieldFocused)
                            .submitLabel(.join)
                            .onSubmit(submitFromKeyboard)
                    }
                }
                if let user = store.getTransportCredential(baseUrl: selectedBaseUrl) {
                    Section {
                        NavigationLink(isActive: $showAccountTopics) {
                            AccountTopicsView(baseURL: selectedBaseUrl, user: user, store: store) { urls in
                                if isShowing, session.isOpen { finishSubscribing(topicURLs: urls) }
                            }
                            .id(selectedBaseUrl)
                        } label: {
                            Label(String(localized: "Topics saved in account"), systemImage: "person.crop.circle")
                        }
                    }
                }
                Section {
                    Button {
                        showScanner = true
                    } label: {
                        Label(String(localized: "Scan QR code"), systemImage: "qrcode.viewfinder")
                    }
                    .accessibilityHint(String(localized: "Fills in a topic and server from a QR code"))
                }
                if loading {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }
            if let error = addError {
                ErrorView(error: error)
            }
        }
        .navigationTitle(String(localized: "Add topic"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showScanner) {
            TopicQRScannerView(isShowing: $showScanner, onCode: handleScannedCode)
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(action: cancelAction) {
                    Text(String(localized: "Cancel"))
                }
            }
            // The label stays while subscribing, so the capsule keeps its width; the form shows progress.
            ToolbarItem(placement: .confirmationAction) {
                Button(action: subscribeOrShowLoginAction) {
                    Text(String(localized: "Subscribe"))
                }
                .accessibilityValue(loading ? String(localized: "In progress") : "")
                .disabled(loading || !isAddViewValid())
            }
        }
    }
    
    private var loginView: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section(
                    footer: Text(String(localized: "Sign in with a password or access token to read this topic. The login is stored securely and used for other topics on this server."))
                ) {
                    ServerLoginFields(input: $login)
                }
                if loading {
                    Section { ProgressView().frame(maxWidth: .infinity) }
                }
            }
            if let notice = UrlSecurityNotice.message(for: loginTarget?.baseUrl ?? selectedBaseUrl, isAccessToken: login.method == .token) {
                Text(notice).font(.footnote).foregroundColor(.secondary).padding()
            }
            if let error = loginError {
                ErrorView(error: error)
            }
        }
        .navigationTitle(String(localized: "Login required"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: subscribeWithUserAction) {
                    Text(String(localized: "Subscribe"))
                }
                .accessibilityValue(loading ? String(localized: "In progress") : "")
                .disabled(loading || !isLoginViewValid())
            }
        }
    }
    
    private var sanitizedTopic: String {
        return topic.trimmingCharacters(in: .whitespaces)
    }

    /// The default guidance, replaced by the reason Subscribe is unavailable once the user has
    /// typed something that can't be subscribed to. Stays quiet while the field is empty —
    /// scolding someone before they've typed anything is worse than saying nothing.
    private var topicFooterText: String {
        let defaultText = String(localized: "Anyone who knows a topic name can read and send its messages, so pick one that's hard to guess, like alerts‑k7m2, or tap Random.")
        guard !sanitizedTopic.isEmpty else { return defaultText }
        if !isValidTopicName(sanitizedTopic) {
            return String(localized: "Topic names can only use letters, numbers, dashes and underscores, up to 64 characters.")
        }
        if useAnother, selectedBaseUrl.range(of: "^https?://.+", options: .regularExpression) == nil {
            return String(localized: "Enter the full server URL, including https://")
        }
        if store.getSubscription(baseUrl: selectedBaseUrl, topic: sanitizedTopic) != nil {
            return String(localized: "You're already subscribed to \(topicShortUrl(baseUrl: selectedBaseUrl, topic: sanitizedTopic)).")
        }
        // Show where messages go before they subscribe, so the URL isn't a surprise afterwards.
        return defaultText + String(localized: "\n\nSend messages to:\n")
            + PublishCommand.publishUrl(baseUrl: selectedBaseUrl, topic: sanitizedTopic)
    }
    
    private func isAddViewValid() -> Bool {
        if sanitizedTopic.isEmpty {
            return false
        } else if !isValidTopicName(sanitizedTopic) {
            return false
        } else if selectedBaseUrl.range(of: "^https?://.+", options: .regularExpression, range: nil, locale: nil) == nil {
            return false
        } else if store.getSubscription(baseUrl: selectedBaseUrl, topic: sanitizedTopic) != nil {
            return false
        }
        return true
    }
    
    private func isLoginViewValid() -> Bool {
        login.isValid && !loading
    }
    
    private func subscribeOrShowLoginAction() {
        guard let ticket = session.beginCheck(baseUrl: selectedBaseUrl, topic: sanitizedTopic) else { return }
        loading = true
        addError = nil
        let user = store.getTransportCredential(baseUrl: ticket.baseUrl)
        // checkAuth's handler runs on a URLSession delegate queue, so everything below — SwiftUI @State
        // writes and Core Data through subscriptionManager/store — has to be hopped onto main.
        ApiService.shared.checkAuth(baseUrl: ticket.baseUrl, topic: ticket.topic, user: user) { result in
            DispatchQueue.main.async {
                guard session.isActive(ticket.generation, isShowing: isShowing) else { return }
                switch result {
                case .Success:
                    subscriptionManager.subscribe(baseUrl: ticket.baseUrl, topic: ticket.topic)
                    finishSubscribing(baseUrl: ticket.baseUrl, topic: ticket.topic, generation: ticket.generation)
                case .Unauthorized:
                    // A saved token may have expired or been revoked. Let the user replace it
                    // here, using the same form as the first sign-in.
                    if let user {
                        login.method = user.isAccessToken ? .token : .password
                        login.username = user.isAccessToken ? "" : user.username
                    }
                    loginTarget = (ticket.baseUrl, ticket.topic)
                    addError = nil
                    showLogin = true
                    loading = false
                case .Error(let err):
                    addError = err
                    loading = false
                }
            }
        }
    }
    
    private func subscribeWithUserAction() {
        let target = loginTarget ?? (selectedBaseUrl, sanitizedTopic)
        guard let ticket = session.beginCheck(baseUrl: target.baseUrl, topic: target.topic) else { return }
        loading = true
        loginError = nil
        let credential = login.credential
        // The derived secret for a notif server is PBKDF2: off the main thread, behind the spinner.
        Task { @MainActor in
            let user: ServerCredential
            do {
                user = try await AccountCredentialGate.prepareOffMain(credential, baseURL: ticket.baseUrl)
            } catch {
                guard session.isActive(ticket.generation, isShowing: isShowing) else { return }
                loginError = AccountCredentialGate.message(for: error)
                loading = false
                return
            }
            guard session.isActive(ticket.generation, isShowing: isShowing) else { return }
            checkAuth(ticket: ticket, user: user)
        }
    }

    private func checkAuth(ticket: SubscriptionAddSession.Ticket, user: ServerCredential) {
        // See subscribeOrShowLoginAction: the handler is off-main, so hop before touching @State or Core Data.
        ApiService.shared.checkAuth(baseUrl: ticket.baseUrl, topic: ticket.topic, user: user) { result in
            DispatchQueue.main.async {
                guard session.isActive(ticket.generation, isShowing: isShowing) else { return }
                switch result {
                case .Success:
                    guard store.saveUser(baseUrl: ticket.baseUrl, credential: user) else {
                        loginError = HardeningCopy.saveLoginFailed
                        loading = false
                        return
                    }
                    loginTarget = nil
                    subscriptionManager.subscribe(baseUrl: ticket.baseUrl, topic: ticket.topic)
                    finishSubscribing(baseUrl: ticket.baseUrl, topic: ticket.topic, generation: ticket.generation)
                case .Unauthorized:
                    loginError = String(localized: "Invalid login or no read access to this topic. Check the password or access token and try again.")
                    loading = false
                case .Error(let err):
                    loginError = err
                    loading = false
                }
            }
        }
    }
    
    private func cancelAction() {
        resetAndHide()
    }

    /// After a successful subscribe: explain notifications first if iOS is about to ask for the
    /// first time, then close the sheet and open the new topic, whose empty state shows the
    /// ready-to-copy publish commands. "loading" is reset by resetAndHide() once the sheet is gone.
    private func finishSubscribing(baseUrl: String? = nil, topic: String? = nil,
                                   topicURLs: [String]? = nil, generation: Int? = nil) {
        let effectiveBaseUrl = baseUrl ?? selectedBaseUrl
        let effectiveTopic = topic ?? sanitizedTopic
        let urls = topicURLs ?? [topicUrl(baseUrl: effectiveBaseUrl, topic: effectiveTopic)]
        guard let url = urls.first, let expectedGeneration = generation ?? session.activeGeneration() else { return }
        // One topic named here, on the app's default server, goes on to "Connect an AI or app". Topics picked
        // from an account, arriving by a shared link or QR code, or named on another server were made
        // elsewhere and already have their senders; their menu still offers Connect an agent. Two people
        // subscribing to an existing ntfy.sh topic read the step as unfinished setup (persona review, 2026-12-07).
        let onDefaultServer = effectiveBaseUrl
            == SubscriptionAddServer.selectedBaseUrl(useAnother: false, input: "", defaultBaseUrl: store.getDefaultBaseUrl())
        let typedHere = topicURLs == nil && topicLink == nil && scannedLink == nil && onDefaultServer
        let step = typedHere ? ConnectStep(baseUrl: effectiveBaseUrl, topic: effectiveTopic, url: url) : nil
        // Pop the account picker before replacing the root with the permission primer.
        showAccountTopics = false
        primingTopicCount = urls.count
        primingBaseUrl = effectiveBaseUrl
        (checkNotificationStatus ?? delegate.notificationAuthorizationStatus) { status in
            guard session.isActive(expectedGeneration, isShowing: isShowing) else { return }
            if NotificationPermissionPolicy.shouldPrime(status: status) {
                NotificationPermissionPolicy.recordPrimerOffered()
                showLogin = false
                primingTopicUrl = url
                pendingConnect = step
            } else {
                proceed(to: step, else: url)
            }
        }
    }

    /// The step-2 target held while the permission primer shows.
    @State private var pendingConnect: ConnectStep?

    private func proceed(to step: ConnectStep?, else url: String) {
        if let step {
            primingTopicUrl = nil
            connecting = step
        } else {
            resetAndHide(openingTopicUrl: url)
        }
    }

    /// A short explanation before the system permission prompt (HIG: explain the benefit in your
    /// own UI, then let the system ask). "Not now" never blocks: the topic is already subscribed and
    /// messages still show in the app. The explanation shows again the next time a topic is added, and the
    /// launch-time request leaves this install alone (`NotificationPermissionPolicy.primerOffered`).
    private func permissionPrimingView(topicUrl url: String) -> some View {
        // The explanation scrolls and the two choices stay pinned below it, so at the largest
        // accessibility text sizes on a small phone (with a long server address) the buttons are
        // always on screen and the text is never cut off.
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "bell.badge")
                    .font(.system(size: 56))
                    .foregroundColor(.accentColor)
                    .accessibilityHidden(true)
                Text(String(localized: "Get notified"))
                    .font(.title2.bold())
                    .multilineTextAlignment(.center)
                Text(SubscriptionPermissionCopy.message(baseUrl: primingBaseUrl ?? selectedBaseUrl, topicURL: url, topicCount: primingTopicCount))
                    .multilineTextAlignment(.center)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 24)
            .padding(.vertical, 32)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) {
                Button {
                    let expectedGeneration = session.activeGeneration()
                    delegate.requestStandardNotificationAuthorization {
                        guard let expectedGeneration, session.isActive(expectedGeneration, isShowing: isShowing) else { return }
                        proceed(to: pendingConnect, else: url)
                    }
                } label: {
                    Text(String(localized: "Continue"))
                        .frame(maxWidth: .infinity)
                }
                .brandProminentButton()
                .accessibilityHint(String(localized: "Shows the system notification permission prompt"))
                Button(String(localized: "Not now")) {
                    proceed(to: pendingConnect, else: url)
                }
                .accessibilityHint(String(localized: "Skips notifications for now. Messages still appear in the app."))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(.bar)
        }
        .navigationTitle(String(localized: "Notifications"))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
    }
    
    private var usesLinkFooter: Bool {
        if let server = (scannedLink ?? topicLink)?.server, selectedBaseUrl == server { return true }
        return false
    }

    private var serverFooterUsesAnother: Bool {
        useAnother && !baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var showsShortServerFooter: Bool {
        !usesLinkFooter && Config.subscriptionServerShortFooter(baseUrl: selectedBaseUrl, useAnother: serverFooterUsesAnother) != nil
    }

    private var serverFooterText: String {
        if let server = (scannedLink ?? topicLink)?.server, selectedBaseUrl == server {
            return String(localized: "This link uses \(shortUrl(url: server)). Review the topic above, then tap Subscribe to add it.")
        }
        if let short = Config.subscriptionServerShortFooter(baseUrl: selectedBaseUrl, useAnother: serverFooterUsesAnother) {
            return short
        }
        return Config.subscriptionServerFooter(baseUrl: selectedBaseUrl, useAnother: useAnother && !baseUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Routes a scanned code exactly as a Universal Link: a topic already subscribed opens, a new one
    /// fills this sheet and still waits for Subscribe. Returns false for a code that isn't a topic address.
    private func handleScannedCode(_ code: String) -> Bool {
        let urls = (store.getSubscriptions() ?? []).map { $0.urlString() }
        guard let route = TopicLinkRoute.resolve(scanned: code, subscriptionURLs: urls) else { return false }
        switch route {
        case .add(let link):
            scannedLink = link
            topic = link.topic
            useAnother = true
            baseUrl = HostedServer.publicURL(link.server)
            addError = nil
        case .open(let url):
            resetAndHide(openingTopicUrl: url)
        }
        return true
    }

    private var selectedBaseUrl: String {
        return SubscriptionAddServer.selectedBaseUrl(useAnother: useAnother, input: baseUrl, defaultBaseUrl: store.getDefaultBaseUrl())
    }
    
    private func resetAndHide(openingTopicUrl url: String? = nil) {
        let openGeneration = url != nil ? session.closeOpeningTopic() : nil
        if url == nil { session.cancel() }
        isShowing = false
        if let url, let openGeneration {
            // Land on the new topic: its empty state is where the copyable publish commands live.
            // Wait for the sheet to finish dismissing, or the navigation push is dropped.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard session.consumeTopicOpen(openGeneration) else { return }
                delegate.selectedBaseUrl = url
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard !session.isOpen else { return }
            // Hide first and then reset, otherwise we'll see the text fields change
            addError = nil
            loginError = nil
            loading = false
            baseUrl = ""
            topic = ""
            useAnother = false
            primingTopicUrl = nil
            primingBaseUrl = nil
            primingTopicCount = 1
            connecting = nil
            pendingConnect = nil
            loginTarget = nil
            scannedLink = nil
            showAccountTopics = false
        }
    }
}

/// UIKit links work on iOS 14 too; reuse the message renderer's wrapping and sizing.
struct ServerFooterText: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> MessageTextView {
        makeTextView()
    }

    func updateUIView(_ textView: MessageTextView, context: Context) {
        updateText(textView)
    }

    func makeTextView() -> MessageTextView {
        let textView = MessageTextView(frame: .zero, textContainer: nil)
        configureMessageTextView(textView, isInteractionEnabled: true)
        updateText(textView)
        return textView
    }

    func updateText(_ textView: MessageTextView) {
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .footnote),
            .foregroundColor: UIColor.secondaryLabel
        ])
        for url in [Config.migrateUrl, Config.selfHostingUrl] {
            let range = (text as NSString).range(of: url)
            if range.location != NSNotFound {
                attributed.addAttribute(.link, value: URL(string: url)!, range: range)
            }
        }
        textView.setMessageText(attributed)
    }
}

struct ErrorView: View {
    var error: String
    var body: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle.fill")
                .accessibilityHidden(true)
                .foregroundColor(.red)
                .font(.title2)
            Text(error)
                .font(.subheadline)
        }
        .padding([.leading, .trailing], 20)
        .padding([.top, .bottom], 10)
    }
}

struct SubscriptionAddView_Previews: PreviewProvider {
    @State static var isShowing = true
    
    static var previews: some View {
        let store = Store.preview
        SubscriptionAddView(isShowing: $isShowing)
            .environmentObject(store)
            .environmentObject(AppDelegate())
    }
}

/// What Return does in Add topic's topic field. It never subscribes: the server choice sits below
/// it, and on a public server the topic name is the password, so a habitual Return before reaching
/// "Use another server" would subscribe a private name on the public server. With the toggle on,
/// Return moves to the server field, whose Return subscribes; with it off, it puts the keyboard away.
/// Cmd-Return on Subscribe works from either field.
enum SubscriptionAddReturn: Equatable {
    case nextField, done

    static func topicField(useAnother: Bool) -> SubscriptionAddReturn { useAnother ? .nextField : .done }

    var label: SubmitLabel { self == .nextField ? .next : .done }
}

// Resolves the same address for validation, authentication and subscription creation.
enum SubscriptionAddServer {
    static func selectedBaseUrl(useAnother: Bool, input: String, defaultBaseUrl: String) -> String {
        let alternate = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // Any spelling of ntfy.sh is stored as https://ntfy.sh, the address its wake-ups are named under.
        return NtfyShAddress.ingress(normalizeBaseUrl(useAnother && !alternate.isEmpty ? alternate : defaultBaseUrl))
    }

    static func placeholder(defaultBaseUrl: String) -> String {
        String(localized: "Blank uses \(HostedServer.publicURL(normalizeBaseUrl(defaultBaseUrl)))")
    }

    /// A whole topic address typed or pasted into the topic field (`ntfy.sh/alerts`,
    /// `https://example.com/alerts`), split into server and topic as a scanned QR code is. A plain
    /// topic name is never an address.
    static func pastedAddress(_ text: String) -> TopicLink? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isValidTopicName(text) else { return nil }
        // A subscribe or publish URL copied from a script (`ntfy.sh/alerts/json?poll=1`) ends in an
        // endpoint, not the topic; read on, a self-hosted one would make the topic a path prefix.
        if let endpoint = text.range(of: #"/(json|sse|raw|ws|publish|send|trigger|auth)/?(\?.*)?$"#, options: .regularExpression) {
            let address = text[..<endpoint.lowerBound]
            if address.components(separatedBy: "://").last?.contains("/") == true { text = String(address) }
        }
        if !text.contains("://") {
            // Without a scheme, only a host with a dot or a port reads as a server.
            let host = text.prefix { $0 != "/" }
            guard host.contains(".") || host.contains(":") else { return nil }
        }
        return TopicLink(scanned: text)
    }
}

/// Shared by single-topic subscribe and account imports; server-specific delivery guidance wins.
enum SubscriptionPermissionCopy {
    /// A Mac has no lock screen, so there the copy says where messages show up instead.
    static func message(baseUrl: String, topicURL: String, topicCount: Int,
                        onMac: Bool = ProcessInfo.processInfo.isiOSAppOnMac) -> String {
        // With the bridge on, ntfy.sh topics get lock-screen banners like any other, so ask as usual.
        if !Config.ntfyShBridgeEnabled, let hint = Config.ntfyShDeliveryHint(baseUrl: baseUrl, bridgeOn: false) { return hint }
        if topicCount > 1 {
            if onMac { return String(localized: "Allow notifications so messages sent to the topics you added show up on your Mac, even when the app is closed. You'll be asked for permission next.") }
            return String(localized: "Allow notifications so messages sent to the topics you added show up on your lock screen, even when the app is closed. You'll be asked for permission next.")
        }
        if onMac { return String(localized: "Allow notifications so each message sent to \(shortUrl(url: topicURL)) shows up on your Mac, even when the app is closed. You'll be asked for permission next.") }
        return String(localized: "Allow notifications so each message sent to \(shortUrl(url: topicURL)) shows up on your lock screen, even when the app is closed. You'll be asked for permission next.")
    }
}

/// Tracks one Add-topic sheet so slow auth checks and post-subscribe steps cannot subscribe,
/// advance to Connect an agent, or open the topic after the sheet closes or is cancelled.
final class SubscriptionAddSession: ObservableObject {
    struct Ticket: Equatable { let generation: Int; let baseUrl: String; let topic: String }

    private(set) var isOpen = true
    private(set) var generation = 0
    private var pendingOpenGeneration: Int?

    func beginCheck(baseUrl: String, topic: String) -> Ticket? {
        let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isOpen, !trimmed.isEmpty else { return nil }
        generation += 1
        return Ticket(generation: generation, baseUrl: baseUrl, topic: trimmed)
    }

    func activeGeneration() -> Int? { isOpen ? generation : nil }
    func isActive(_ expected: Int, isShowing: Bool) -> Bool { isShowing && isOpen && expected == generation }
    func cancelCheck() { generation += 1 }
    func cancel() { isOpen = false; generation += 1; pendingOpenGeneration = nil }
    func dismissed() { if isOpen { cancel() } }
    func reopen() { isOpen = true; pendingOpenGeneration = nil }

    func closeOpeningTopic() -> Int {
        isOpen = false
        generation += 1
        pendingOpenGeneration = generation
        return generation
    }

    func consumeTopicOpen(_ openGeneration: Int) -> Bool {
        guard pendingOpenGeneration == openGeneration else { return false }
        pendingOpenGeneration = nil
        return true
    }
}
