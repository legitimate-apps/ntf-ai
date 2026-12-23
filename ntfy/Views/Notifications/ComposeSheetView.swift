// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

@MainActor
struct ComposeSheetView: View {
    @EnvironmentObject private var store: Store
    @Environment(\.presentationMode) private var presentationMode
    @ObservedObject var subscription: Subscription
    @StateObject var model = ComposeModel()
    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var confirmDiscard = false
    @State private var showOptions = false
    @Environment(\.answerHaptics) private var haptics

    init(subscription: Subscription, model: ComposeModel? = nil) {
        self.subscription = subscription
        _model = StateObject(wrappedValue: model ?? ComposeModel())
    }

    private var encrypted: Bool { store.topicKeyState(for: subscription) != .notEncrypted }

    /// A vertical text field, so "Message" lines up with "Title (optional)" above it; a
    /// TextEditor's own text inset put its placeholder 6 pt to the right.
    @ViewBuilder
    private var messageEditor: some View {
        if #available(iOS 16.0, *) {
            TextField(String(localized: "Message"), text: $model.message, axis: .vertical)
                .lineLimit(5...12)
        } else {
            TextEditor(text: $model.message)
                .frame(minHeight: 120)
                .overlay(alignment: .topLeading) {
                    if model.message.isEmpty {
                        Text(String(localized: "Message"))
                            .foregroundColor(Color(.placeholderText))
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
        }
    }

    var body: some View {
        NavigationView {
            Form {
                if !model.error.isEmpty {
                    Section {
                        Label(model.error, systemImage: "exclamationmark.triangle")
                            .foregroundColor(InboxColor.error).accessibilityIdentifier("compose-error")
                    }
                }
                if !model.warning.isEmpty {
                    Section { Label(model.warning, systemImage: "exclamationmark.triangle") }
                }
                // In the order the message renders: title, then body, then what's attached.
                Section(footer: attachmentFooter) {
                    TextField(String(localized: "Title (optional)"), text: $model.title)
                        .accessibilityIdentifier("compose-title").disabled(model.sent > 0)
                    messageEditor
                        .accessibilityLabel(String(localized: "Message"))
                        .accessibilityIdentifier("compose-message").disabled(model.sent > 0)
                    if !encrypted || !model.files.isEmpty {
                        attachmentRow
                    }
                }
                Section {
                    DisclosureGroup(String(localized: "Options"), isExpanded: $showOptions) { options.disabled(model.sent > 0) }
                }
            }
            .disabled(model.busy || model.preparing)
            .safeAreaInset(edge: .top) {
                if model.busy { ProgressView(model.sendingLabel).padding(8).background(.regularMaterial) }
            }
            .navigationBarTitleDisplayMode(.inline)
            // The topic is the title, its short address the subtitle, in the same format as the
            // topic list (no scheme).
            .modifier(ComposeTitle(title: subscription.shortDisplayName(), subtitle: subscription.shortUrlString()))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel")) {
                        if model.dirty { confirmDiscard = true } else { close() }
                    }.disabled(model.busy)
                    // Esc: closes an empty draft, asks before discarding a written one. Without it Esc did
                    // nothing once something was typed (the sheet refuses an interactive dismiss then).
                    .keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                        haptics.play(.press)
                        model.send(subscription: subscription, store: store) {
                            haptics.play(.success)
                            SubscriptionManager(store: store).pollWithOutcome(subscription, manual: true) { _ in }
                            close()
                        }
                    } label: {
                        ConfirmLabel(title: String(localized: "Send"))
                    }
                        .confirmLook()
                        .disabled(!model.canSend || (encrypted && !model.files.isEmpty)).accessibilityIdentifier("compose-send")
                        // Cmd-Return sends, as in Mail; Return stays a new line in the message.
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            .alert(String(localized: "Discard message?"), isPresented: $confirmDiscard) {
                Button(String(localized: "Discard"), role: .destructive, action: close)
                Button(String(localized: "Keep editing"), role: .cancel) {}
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .brandSwitchStyle()
        .interactiveDismissDisabled(model.busy || model.dirty || model.preparing)
        .onChange(of: model.error) { error in
            guard !error.isEmpty else { return }
            haptics.play(.failure)
            UIAccessibility.post(notification: .announcement, argument: error)
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) {
            model.selectFiles($0)
        }
        .sheet(isPresented: $showPhotos) {
            ComposePhotoPicker { providers in
                showPhotos = false
                model.selectPhotos(providers)
            }
        }
    }

    @ViewBuilder
    private var options: some View {
        Toggle(String(localized: "Markdown"), isOn: $model.markdown)
        option(String(localized: "Tags"), "warning, server", text: $model.tags)
        Picker(String(localized: "Priority"), selection: $model.priority) {
            Text(String(localized: "Minimum")).tag(1)
            Text(String(localized: "Low")).tag(2)
            Text(String(localized: "Default")).tag(3)
            Text(String(localized: "High")).tag(4)
            Text(String(localized: "Maximum")).tag(5)
        }
        option(String(localized: "Click URL"), "https://example.com", text: $model.clickURL, keyboard: .URL)
            .accessibilityIdentifier("compose-click")
        option(String(localized: "Delay"), "30m, 3h", text: $model.delay)
        if !encrypted && model.fileURL == nil {
            option(String(localized: "Attachment URL"), "https://a.test/file", text: $model.attachmentURL, keyboard: .URL)
        }
    }

    /// Photo and file buttons directly under the message; once something is attached, a
    /// thumbnail or file chip with a remove control in their place.
    @ViewBuilder
    private var attachmentRow: some View {
        if !model.files.isEmpty {
            ComposeAttachments(model: model)
        } else {
            HStack(spacing: 4) {
                Button { attach { showPhotos = true } } label: {
                    Image(systemName: "photo").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "Choose photo"))
                .accessibilityIdentifier("compose-photo")
                .disabled(!model.attachmentURL.isEmpty)
                Button { attach { showFiles = true } } label: {
                    Image(systemName: "paperclip").frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(String(localized: "Choose file"))
                .accessibilityIdentifier("compose-file")
                .disabled(!model.attachmentURL.isEmpty)
                Spacer(minLength: 0)
                if model.loadingLimits || model.preparing { ProgressView() }
            }
            .font(.title3)
            .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 16))
        }
    }

    @ViewBuilder
    private var attachmentFooter: some View {
        if encrypted { Text(String(localized: "Encrypted topics can't have attachments.")) }
    }

    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder
    private func option(_ label: String, _ example: String, text: Binding<String>, keyboard: UIKeyboardType = .default) -> some View {
        let name = Text(label).accessibilityHidden(true)
        let field = TextField(example, text: text)
            .keyboardType(keyboard).autocapitalization(.none).disableAutocorrection(true)
            .accessibilityLabel(label)
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading) { name; field }
        } else {
            HStack {
                name.layoutPriority(1)
                field.multilineTextAlignment(.trailing)
            }
        }
    }
    private func attach(_ pick: @escaping () -> Void) {
        let baseURL = subscription.baseUrl ?? ""
        model.prepareAttachment(baseURL: baseURL, user: store.getTransportCredential(baseUrl: baseURL), ready: pick)
    }
    private func close() {
        model.close()
        presentationMode.wrappedValue.dismiss()
    }
}

/// The system photo picker grants just the selected item; no library entitlement is needed.
private struct ComposePhotoPicker: UIViewControllerRepresentable {
    let completion: ([NSItemProvider]) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = ComposeModel.maxFiles
        configuration.selection = .ordered
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: ComposePhotoPicker
        init(_ parent: ComposePhotoPicker) { self.parent = parent }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.completion(results.map(\.itemProvider))
        }
    }
}

private struct ComposeTitle: ViewModifier {
    let title: String
    let subtitle: String

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .navigationTitle(title)
                .navigationSubtitle(subtitle)
        } else {
            content.toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text(title).font(.headline).lineLimit(1)
                        Text(subtitle).font(.caption).foregroundColor(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }
}
