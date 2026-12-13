// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Network
import SwiftUI

/// Add server, one question at a time: the address, then only what that server asks for.
@MainActor
final class AddServerModel: ObservableObject {
    enum Step: Equatable {
        case address
        /// This server wants a login before anyone reads a topic.
        case signIn(String)
        /// The account on the server has topics this device doesn't.
        case topics(String, ServerCredential)
        /// Saved. A self-hosted server needs one line in its settings to wake this device.
        case setup(String)
        case done
    }

    @Published var address = "" {
        // Another address is another server: what the last one answered no longer applies, and its login isn't for this one.
        didSet { if address != oldValue { cancel(); step = .address; login = ServerLoginInput(); error = nil; blocked = nil } }
    }
    @Published var login = ServerLoginInput()
    @Published private(set) var step = Step.address
    @Published private(set) var error: String?
    /// The server whose address answered, but not as ntfy does: often a proxy that wants headers of its own first.
    @Published private(set) var blocked: String?
    @Published private var work: Task<Void, Never>?

    let store: Store
    /// Add topic picks a server that is already saved; the Servers list says it is there.
    private let picksSaved: Bool
    private let session: URLSession?
    private let bridge: NtfyShBridge
    let credentials: CredentialStoring
    private let onAdded: (String) -> Void
    /// Servers given headers here and not added yet. Their headers go with the sheet, since nothing else would list them.
    private var headersOnly: Set<String> = []

    init(store: Store, picksSaved: Bool = false, session: URLSession? = nil, bridge: NtfyShBridge = .shared,
         credentials: CredentialStoring = KeychainCredentialStore.shared, onAdded: @escaping (String) -> Void = { _ in }) {
        self.store = store
        self.picksSaved = picksSaved
        self.session = session
        self.bridge = bridge
        self.credentials = credentials
        self.onAdded = onAdded
    }

    var busy: Bool { work != nil }

    var canContinue: Bool {
        guard !busy else { return false }
        if case .signIn = step { return login.isValid }
        return !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Where an address may be. Without a scheme, https; a server on the local network may only speak http.
    static func candidates(_ text: String) -> [String] {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = AccountServerID.validated(typed) else { return [] }
        guard !typed.contains("://"), let host = URLComponents(string: first)?.host,
              LocalNetworkHint.isLocalHost(first) || host == "localhost" || IPv4Address(host)?.isLoopback == true,
              let plain = AccountServerID.validated("http://" + typed) else { return [first] }
        return [first, plain]
    }

    /// Whether a failed https request leaves room for a server that only speaks http: nothing secure answered there.
    /// A refused certificate or any reply means a secure server did, and plain http would go around it.
    static func mayOnlySpeakHttp(_ failure: URLError.Code?) -> Bool {
        switch failure {
        case .secureConnectionFailed, .cannotConnectToHost, .networkConnectionLost, .timedOut: return true
        default: return false
        }
    }

    func cancel() {
        work?.cancel()
        work = nil
    }

    func close() {
        cancel()
        for server in headersOnly { _ = credentials.deleteHTTPHeaders(baseUrl: server) }
        headersOnly = []
    }

    func headersSaved(for server: String) { headersOnly.insert(server) }

    func proceed() {
        guard canContinue else { return }
        error = nil
        blocked = nil
        if case .signIn(let server) = step { signIn(to: server) } else { find() }
    }

    func addWithoutSignIn() {
        guard case .signIn(let server) = step, !busy else { return }
        finish(server)
    }

    private func find() {
        let candidates = Self.candidates(address).map { NtfyShAddress.ingress($0) }
        guard !candidates.isEmpty else {
            error = String(localized: "Enter a server address, like ntfy.example.com.")
            return
        }
        if let saved = ServerList.entries(store: store).first(where: { entry in candidates.contains { ServerList.key($0) == entry.id } }) {
            if picksSaved {
                onAdded(saved.baseUrl)
                step = .done
            } else {
                error = String(localized: "\(saved.label) is already in your servers.")
            }
            return
        }
        work = Task {
            var message: String?
            for server in candidates {
                // Any name nobody uses: the answer is about the server, not about a topic.
                let (answer, failure) = await withCheckedContinuation { continuation in
                    var failure: URLError.Code?
                    ApiService.shared.checkAuth(baseUrl: server, topic: TopicNameGenerator.random(), user: nil, session: session,
                                                onNetworkError: { failure = ($0 as? URLError)?.code }) {
                        continuation.resume(returning: ($0, failure))
                    }
                }
                guard !Task.isCancelled else { return }
                switch answer {
                case .Success:
                    work = nil
                    finish(server)
                    return
                case .Unauthorized:
                    work = nil
                    step = .signIn(server)
                    return
                case .Error(let text):
                    message = text
                    blocked = failure == nil ? server : nil
                }
                guard Self.mayOnlySpeakHttp(failure) else { break }
            }
            work = nil
            error = message
        }
    }

    private func signIn(to server: String) {
        work = Task {
            let result = await login.checked(on: server, session: session)
            guard !Task.isCancelled else { return }
            work = nil
            switch result {
            case .failure(let refusal): error = refusal.message
            case .success(let signedIn):
                guard store.saveUser(baseUrl: server, credential: signedIn.credential) else {
                    error = HardeningCopy.saveLoginFailed
                    return
                }
                finish(server, signedIn: signedIn)
            }
        }
    }

    private func finish(_ server: String, signedIn: ServerLoginInput.SignedIn? = nil) {
        store.addServer(baseUrl: server)
        headersOnly.remove(server)
        bridge.sync(reason: "login changed")
        onAdded(server)
        if let signedIn, signedIn.topics.contains(where: { store.getSubscription(baseUrl: server, topic: $0.topic) == nil }) {
            step = .topics(server, signedIn.credential)
        } else {
            topicsChosen(on: server)
        }
    }

    func topicsChosen(on server: String) {
        // ntfy.sh needs nothing set: the app's server watches it.
        step = server == NtfyShAddress.canonical ? .done : .setup(server)
    }
}

struct AddServerView: View {
    @StateObject private var model: AddServerModel
    @Binding var isShowing: Bool
    @EnvironmentObject private var delegate: AppDelegate
    @FocusState private var addressFocused: Bool

    init(store: Store, picksSaved: Bool = false, isShowing: Binding<Bool>, onAdded: @escaping (String) -> Void = { _ in }) {
        _model = StateObject(wrappedValue: AddServerModel(store: store, picksSaved: picksSaved, onAdded: onAdded))
        _isShowing = isShowing
    }

    init(model: AddServerModel, isShowing: Binding<Bool>) {
        _model = StateObject(wrappedValue: model)
        _isShowing = isShowing
    }

    var body: some View {
        NavigationView {
            switch model.step {
            case .address, .signIn, .done: form
            case .topics(let server, let credential):
                AccountTopicsView(baseURL: server, user: credential, store: model.store) { imported in
                    if !imported.isEmpty, delegate.notificationAuthorizationStatus == .notDetermined {
                        delegate.requestStandardNotificationAuthorization()
                    }
                    model.topicsChosen(on: server)
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(String(localized: "Skip")) { model.topicsChosen(on: server) }
                    }
                }
            case .setup(let server): ServerSetupView(server: server) { isShowing = false }
            }
        }
        .navigationViewStyle(.stack)
        .onChange(of: model.step) { if $0 == .done { isShowing = false } }
        // The keyboard would cover Custom headers, which is the way on.
        .onChange(of: model.blocked) { if $0 != nil { addressFocused = false } }
        .onDisappear { model.close() }
    }

    private var form: some View {
        Form {
            Section {
                TextField("ntfy.example.com", text: $model.address)
                    .disableAutocapitalization()
                    .disableAutocorrection(true)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .submitLabel(.continue)
                    .focused($addressFocused)
                    .onSubmit(model.proceed)
                    .accessibilityLabel(String(localized: "Server address"))
                    .accessibilityIdentifier("add-server-address")
            } footer: {
                if case .signIn = model.step {} else { error }
            }
            if let server = model.blocked {
                Section {
                    NavigationLink(String(localized: "Custom headers")) {
                        ServerHeadersView(baseUrl: server, credentialStore: model.credentials) {
                            model.headersSaved(for: server)
                            // Once this page is gone: the answer can replace the one underneath.
                            NavigationSettle.after { model.proceed() }
                        }
                        .environmentObject(model.store)
                    }
                    .accessibilityIdentifier("add-server-headers")
                } footer: {
                    Text(String(localized: "For a server behind Cloudflare Access or another proxy that asks for extra headers."))
                }
            }
            if case .signIn(let server) = model.step {
                Section {
                    ServerLoginFields(input: $model.login, startsFocused: true, submit: model.proceed)
                } header: {
                    Text(String(localized: "This server asks you to sign in"))
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        // First, so the keyboard doesn't cover it.
                        error
                        if let notice = UrlSecurityNotice.message(for: server, isAccessToken: model.login.method == .token) { Text(notice) }
                    }
                }
                Section {
                    Button(String(localized: "Add without signing in"), action: model.addWithoutSignIn)
                        .disabled(model.busy)
                        .accessibilityIdentifier("add-server-skip-login")
                }
            }
        }
        .navigationTitle(String(localized: "Add server"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(String(localized: "Cancel")) { isShowing = false }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: model.proceed) {
                    if model.busy {
                        ProgressView().accessibilityLabel(String(localized: "In progress"))
                    } else if case .signIn = model.step {
                        ConfirmLabel(title: String(localized: "Sign in"))
                    } else {
                        ConfirmLabel(title: String(localized: "Continue"))
                    }
                }
                .confirmLook()
                .disabled(!model.canContinue)
                .accessibilityIdentifier("add-server-continue")
            }
        }
        .onAppear { addressFocused = model.address.isEmpty }
    }

    @ViewBuilder private var error: some View {
        if let message = model.error {
            InlineNotice(symbol: "exclamationmark.triangle.fill", tint: .red, text: message)
                .accessibilityIdentifier("add-server-error")
        }
    }
}

/// The one thing a self-hosted server has to know before its messages arrive at once.
struct ServerSetupView: View {
    let server: String
    let done: () -> Void
    @State private var copied = false

    /// ntfy.sh, the usual upstream, while this app watches it; otherwise the app's own server.
    static var line: String { Config.ntfyShBridgeEnabled ? NtfyShBridgeCopy.offerFixSetting : Config.upstreamConfigLine }

    var body: some View {
        Form {
            Section {
                Button {
                    UIPasteboard.general.string = Self.line
                    copied = true
                } label: {
                    HStack {
                        Text(Self.line).font(.system(.footnote, design: .monospaced)).foregroundColor(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Image(systemName: copied ? "checkmark" : AppSymbol.copyText).accessibilityHidden(true)
                    }
                }
                .accessibilityHint(String(localized: "Copies the line"))
                .accessibilityIdentifier("add-server-upstream")
            } header: {
                Text(String(localized: "\(shortUrl(url: server)) is added. For instant notifications, it needs this line in server.yml:"))
                    .font(.body).foregroundColor(.primary).textCase(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
            }
            if let guide = URL(string: Config.selfHostingUrl) {
                Section { Link(String(localized: "Self-hosting guide"), destination: guide) }
            }
        }
        .navigationTitle(String(localized: "Server added"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: done) { ConfirmLabel(title: String(localized: "Done")) }
                    .confirmLook()
                    .accessibilityIdentifier("add-server-done")
            }
        }
    }
}
