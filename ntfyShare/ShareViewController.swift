// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit

final class ShareViewController: UIViewController {
    private var model: ShareModel?
    override func viewDidLoad() {
        super.viewDidLoad()
        isModalInPresentation = true
        let model = ShareModel(store: Store.shared)
        self.model = model
        let host = UIHostingController(rootView: ShareView(model: model, finish: { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        }))
        addChild(host)
        view.addSubview(host.view)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        host.didMove(toParent: self)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        model.load(providers)
    }
}

@MainActor
final class ShareModel: ObservableObject {
    let store: Store
    let compose = ComposeModel()
    let topics: [Subscription]
    let labels: [String: String]
    private(set) var original = ShareItemLoader.Content()
    @Published var selectedURL = ""
    @Published var loading = true
    @Published var inputError = ""
    private var loadingTask: Task<Void, Never>?
    private var closed = false
    private let defaults = UserDefaults(suiteName: Store.appGroup)!
    init(store: Store) {
        self.store = store
        topics = ShareTopicSelection.ordered(store.getSubscriptions() ?? [], store: store)
        labels = ShareTopicSelection.labels(topics)
        selectedURL = ShareTopicSelection.choose(topics, lastURL: defaults.string(forKey: ShareTopicSelection.preferenceKey))?.urlString() ?? ""
    }
    var selected: Subscription? { topics.first { $0.urlString() == selectedURL } }
    var encrypted: Bool { selected.map { store.topicKeyState(for: $0) != .notEncrypted } ?? false }
    var canSend: Bool {
        !loading && inputError.isEmpty && selected != nil && compose.canSend
            && (compose.fileURL == nil || (!encrypted && compose.attachmentLimit != nil))
    }
    func selectTopic() {
        compose.error = ""
        compose.attachmentLimit = nil
        guard let topic = selected, !encrypted else { return }
        compose.loadLimits(baseURL: topic.baseUrl ?? "", user: store.getBasicUser(baseUrl: topic.baseUrl ?? ""))
    }
    func load(_ providers: [NSItemProvider]) {
        selectTopic()
        loadingTask = Task {
            defer { loadingTask = nil }
            do {
                let content = try await ShareItemLoader.load(providers, inExtension: true)
                compose.accept(content)
                guard !closed else { return }
                original = content
                compose.message = content.message
                loading = false
            } catch {
                guard !closed else { return }
                loading = false
                inputError = (error as? ShareItemLoader.Failure)?.userMessage ?? String(localized: "The shared item could not be opened. Share it again from the original app.")
            }
        }
    }
    func close(finish: @escaping () -> Void) {
        guard !closed else { return }
        closed = true
        compose.close()
        // The host can kill us as soon as we finish. Release copies held by the loader first.
        guard let loadingTask else { return finish() }
        loadingTask.cancel()
        Task {
            await loadingTask.value
            finish()
        }
    }
    func send(finish: @escaping () -> Void) {
        guard canSend, let topic = selected else { return }
        compose.send(subscription: topic, store: store) {
            self.defaults.set(topic.urlString(), forKey: ShareTopicSelection.preferenceKey)
            self.close(finish: finish)
        }
    }
}

/// Send as in the app's own sheets (`ConfirmLabel`, `confirmLook()`): white on dark green from iOS 26, where the system's
/// own is black on mint in dark mode; words on the bar before that. Those two live in files the extension doesn't compile.
private struct ShareSendButton: View {
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        if #available(iOS 26.0, *) {
            button(Color.white).buttonStyle(.glassProminent).tint(Color("BrandControlFill"))
        } else {
            button(Color("AccentColor"))
        }
    }

    private func button(_ color: Color) -> some View {
        Button(action: action) {
            Text(String(localized: "Send")).foregroundColor(enabled ? color : Color("AnswerDisabledLabel"))
        }.disabled(!enabled).accessibilityIdentifier("share-send")
    }
}

private struct ShareView: View {
    @Environment(\.sizeCategory) private var sizeCategory
    @ObservedObject var model: ShareModel
    @ObservedObject private var compose: ComposeModel
    let finish: () -> Void
    @State private var discard = false
    init(model: ShareModel, finish: @escaping () -> Void) {
        self.model = model; self.compose = model.compose; self.finish = finish
    }
    var body: some View {
        NavigationView {
            Form {
                if !compose.error.isEmpty { errorLabel(compose.error).accessibilityIdentifier("share-error") }
                if !compose.warning.isEmpty { errorLabel(compose.warning) }
                if model.topics.isEmpty {
                    Section { Text(String(localized: "Open notif and subscribe to a topic first. Then share this item again.")) }
                } else {
                    Section(footer: model.selected.map { Text($0.shortUrlString()) }) {
                        Picker(String(localized: "Topic"), selection: $model.selectedURL) {
                            ForEach(model.topics, id: \.objectID) { topic in
                                Text(model.labels[topic.urlString()] ?? topic.shortDisplayName()).tag(topic.urlString())
                            }
                        }.accessibilityIdentifier("share-topic").disabled(compose.sent > 0)
                        if let topic = model.selected, sizeCategory.isAccessibilityCategory {
                            Text(topic.shortDisplayName()).fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("share-selected-topic")
                        }
                    }
                    // In the order the message renders, as in Compose: title, then body.
                    Section {
                        TextField(String(localized: "Title (optional)"), text: $compose.title)
                            .accessibilityIdentifier("share-title")
                        messageEditor
                            .accessibilityLabel(String(localized: "Message")).accessibilityIdentifier("share-message")
                    }.disabled(compose.sent > 0)
                    if !compose.files.isEmpty {
                        Section(header: Text(compose.files.count == 1 ? String(localized: "Attachment") : String(localized: "Attachments"))) {
                            ComposeAttachments(model: compose)
                            if model.encrypted {
                                if compose.files.count == 1 {
                                    Text(String(localized: "Attachments are unavailable for encrypted topics. Remove the attachment to send text or a link."))
                                } else {
                                    Text(String(localized: "Encrypted topics can't have attachments."))
                                }
                            } else if let limit = compose.attachmentLimit {
                                Text(String(localized: "Available upload size: \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file))"))
                                    .font(.caption).foregroundColor(.secondary)
                            } else {
                                Text(String(localized: "Upload limits are unavailable. Try checking again before sending the attachment."))
                                Button(String(localized: "Check upload limits"), action: model.selectTopic).disabled(compose.loadingLimits)
                            }
                        }
                    }
                }
                if model.loading { ProgressView(String(localized: "Loading shared item…")) }
                if !model.inputError.isEmpty { errorLabel(model.inputError).accessibilityIdentifier("share-input-error") }
            }
            .disabled(compose.busy || model.loading)
            .safeAreaInset(edge: .top) {
                if compose.busy { ProgressView(compose.sendingLabel).padding(8).background(.regularMaterial) }
            }
            .navigationTitle(String(localized: "Share to notif"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) {
                        if model.original.hasEdits(title: compose.title, message: compose.message, files: compose.files, sent: compose.sent) { discard = true } else { close() }
                    }.disabled(compose.busy)
                }
                ToolbarItem(placement: .confirmationAction) {
                    ShareSendButton(enabled: model.canSend) { model.send(finish: finish) }
                }
            }
            .alert(String(localized: "Discard message?"), isPresented: $discard) {
                Button(String(localized: "Discard"), role: .destructive, action: close)
                Button(String(localized: "Keep editing"), role: .cancel) {}
            }
            .onChange(of: model.selectedURL) { _ in model.selectTopic() }
        }.navigationViewStyle(StackNavigationViewStyle())
            .tint(Color("AccentColor"))
            .toggleStyle(SwitchToggleStyle(tint: Color("BrandControlFill")))
    }
    private func close() { model.close(finish: finish) }

    /// Same as Compose's message field: a vertical text field lines up with the title above it,
    /// where a TextEditor's own inset pushed the text 6 pt in.
    @ViewBuilder
    private var messageEditor: some View {
        if #available(iOS 16.0, *) {
            TextField(String(localized: "Message"), text: $compose.message, axis: .vertical)
                .lineLimit(5...12)
        } else {
            TextEditor(text: $compose.message).frame(minHeight: 100)
        }
    }

    private func errorLabel(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle").foregroundColor(.red)
    }
}
