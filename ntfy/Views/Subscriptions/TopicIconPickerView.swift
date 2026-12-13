// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Downloads a pasted image web address once over an ephemeral no-cookie request (reusing 1.34's
/// bounded streaming fetch from `MarkdownRemoteImageLoader`), validates and downscales the image,
/// strips metadata, and saves it locally so display time never contacts the network again.
enum TopicIconFetcher {
    static func validatedURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty,
              let url = components.url else {
            return nil
        }
        return url
    }

    static func makeEphemeralConfiguration(basedOn base: URLSessionConfiguration? = nil) -> URLSessionConfiguration {
        let config = (base?.copy() as? URLSessionConfiguration) ?? URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        return config
    }

    @discardableResult
    static func fetchAndSave(
        from rawURL: String,
        for identity: String,
        store: TopicIconStore = .shared,
        configuration: URLSessionConfiguration? = nil,
        maxBytes: Int = TopicIconStore.maxRemoteBytes
    ) async throws -> Data {
        guard let url = validatedURL(from: rawURL) else {
            throw TopicIconError.invalidURL
        }
        let sessionConfig = makeEphemeralConfiguration(basedOn: configuration)
        guard let data = await MarkdownRemoteImageLoader.fetchImageData(
            from: url,
            configuration: sessionConfig,
            maxBytes: maxBytes
        ), !data.isEmpty else {
            throw TopicIconError.downloadFailedOrTooLarge
        }
        return try store.setImage(data, for: identity)
    }
}

struct TopicIconButton: View {
    @Binding var showingOptions: Bool

    var body: some View {
        Button {
            showingOptions = true
        } label: {
            Label(String(localized: "Topic icon"), systemImage: AppSymbol.topicIcon)
        }
        .accessibilityIdentifier("topic-icon-action")
    }
}

/// Picker sheet for setting, changing, or removing a topic's custom icon (Photos, Files, pasted
/// image URL, emoji, or drag-and-drop on iPad and Mac). Saves immediately on selection.
struct TopicIconPickerView: View {
    @ObservedObject var subscription: Subscription
    @ObservedObject private var iconStore = TopicIconStore.shared
    @Environment(\.dismiss) private var dismiss

    @State private var showPhotos = false
    @State private var showFiles = false
    @State private var urlInput = ""
    @State private var emojiInput = ""
    @State private var isBusy = false
    @State private var isDropTargeted = false
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?

    private var currentIcon: TopicIcon? {
        _ = iconStore.revision
        return iconStore.icon(for: subscription)
    }

    private var currentEmoji: String? {
        if case .emoji(let value)? = currentIcon { return value }
        return nil
    }

    private var canDownloadURL: Bool {
        !isBusy && !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canApplyEmoji: Bool {
        !isBusy && TopicIcon.normalizedEmoji(emojiInput) != nil
    }

    var body: some View {
        NavigationView {
            Form {
                previewSection
                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle")
                            .foregroundColor(InboxColor.error)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("topic-icon-error")
                    }
                }
                imageSourceSection
                urlSection
                emojiSection
            }
            .navigationTitle(String(localized: "Topic icon"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: SheetCloseButton.placement) {
                    SheetCloseButton { dismiss() }
                }
            }
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                handleDrop(providers: providers)
            }
            .sheet(isPresented: $showPhotos) {
                TopicIconPhotoPicker(
                    cancel: { showPhotos = false },
                    completion: { result in
                        showPhotos = false
                        handleImportedDataResult(result)
                    }
                )
            }
            .fileImporter(
                isPresented: $showFiles,
                allowedContentTypes: [.png, .jpeg, .gif, .webP, .heic, .image]
            ) { result in
                handleFileImporterResult(result)
            }
            .onAppear {
                if let emoji = currentEmoji, emojiInput.isEmpty {
                    emojiInput = emoji
                }
            }
            .onDisappear {
                activeTask?.cancel()
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var previewSection: some View {
        Section {
            VStack(spacing: 12) {
                TopicAvatar(
                    name: subscription.shortDisplayName(),
                    subscriptionIdentity: subscription.iconIdentity,
                    iconUrl: nil,
                    size: 80,
                    surface: .topicRow
                )
                .overlay(
                    Circle()
                        .strokeBorder(
                            isDropTargeted ? Color.accentColor : Color.primary.opacity(0.08),
                            lineWidth: isDropTargeted ? 3 : 0.5
                        )
                )
                .accessibilityHidden(true)

                Text(subscription.shortDisplayName())
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                if currentIcon != nil {
                    Button(role: .destructive) {
                        removeCustomIcon()
                    } label: {
                        Text(String(localized: "Remove custom icon"))
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                    .accessibilityIdentifier("topic-icon-remove")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityElement(children: .contain)
        }
    }

    private var imageSourceSection: some View {
        Section(header: Text(String(localized: "Image"))) {
            Button {
                errorMessage = nil
                showPhotos = true
            } label: {
                Label(String(localized: "Choose from Photos"), systemImage: "photo.on.rectangle")
                    .foregroundColor(.primary)
            }
            .disabled(isBusy)
            .accessibilityIdentifier("topic-icon-photos")

            Button {
                errorMessage = nil
                showFiles = true
            } label: {
                Label(String(localized: "Choose from Files"), systemImage: "folder")
                    .foregroundColor(.primary)
            }
            .disabled(isBusy)
            .accessibilityIdentifier("topic-icon-files")
        }
    }

    private var urlSection: some View {
        Section(
            header: Text(String(localized: "Image web address")),
            footer: Text(String(localized: "Downloaded once and saved on this device. Supports PNG, JPEG, GIF, WebP and HEIC up to 5 MB."))
        ) {
            HStack(spacing: 8) {
                TextField(text: $urlInput, prompt: Text(verbatim: "https://example.com/icon.png")) {
                    Text(String(localized: "Image web address"))
                }
                    .keyboardType(.URL)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .submitLabel(.done)
                    .onSubmit {
                        if canDownloadURL { downloadFromURL() }
                    }
                    .disabled(isBusy)
                    .accessibilityLabel(String(localized: "Image web address"))
                    .accessibilityIdentifier("topic-icon-url-field")

                if !urlInput.isEmpty && !isBusy {
                    Button {
                        urlInput = ""
                        errorMessage = nil
                    } label: {
                        Image(systemName: AppSymbol.fieldClear)
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(String(localized: "Clear"))
                }
            }

            Button {
                downloadFromURL()
            } label: {
                HStack {
                    Text(String(localized: "Download icon"))
                    Spacer()
                    if isBusy {
                        ProgressView()
                    }
                }
            }
            .disabled(!canDownloadURL)
            .accessibilityIdentifier("topic-icon-url-download")
        }
    }

    private var emojiSection: some View {
        Section(
            header: Text(String(localized: "Emoji")),
            footer: Text(String(localized: "Stored on this device only. Messages with their own sender icon still show it."))
        ) {
            HStack(spacing: 8) {
                TextField(String(localized: "Type or paste an emoji"), text: $emojiInput)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
                    .submitLabel(.done)
                    .onChange(of: emojiInput) { newValue in
                        if newValue.count > 1, let last = TopicIcon.lastEmojiCharacter(in: newValue) {
                            emojiInput = last
                        }
                    }
                    .onSubmit {
                        if canApplyEmoji { applyEmoji(emojiInput) }
                    }
                    .disabled(isBusy)
                    .accessibilityLabel(String(localized: "Emoji"))
                    .accessibilityIdentifier("topic-icon-emoji-field")

                Button(String(localized: "Use emoji")) {
                    applyEmoji(emojiInput)
                }
                .buttonStyle(.borderless)
                .disabled(!canApplyEmoji)
                .accessibilityIdentifier("topic-icon-emoji-apply")
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 8)], spacing: 8) {
                ForEach(TopicIcon.quickPickEmojis, id: \.self) { emoji in
                    let isSelected = currentEmoji == emoji
                    Button {
                        emojiInput = emoji
                        applyEmoji(emoji)
                    } label: {
                        Text(emoji)
                            .font(.system(size: 28))
                            .frame(width: 48, height: 48)
                            .background(
                                Circle().fill(isSelected ? Color.accentColor.opacity(0.16) : Color(MonogramColor.topicFill))
                            )
                            .overlay(
                                Circle().strokeBorder(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .hoverEffect(.highlight)
                    .disabled(isBusy)
                    .accessibilityLabel(emoji)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("topic-icon-emoji-\(emoji)")
                }
            }
            .padding(.vertical, 6)
        }
    }

    private func applyEmoji(_ raw: String) {
        errorMessage = nil
        do {
            try iconStore.setEmoji(raw, for: subscription)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch let error as TopicIconError {
            reportError(error.userMessage)
        } catch {
            reportError(TopicIconError.invalidEmoji.userMessage)
        }
    }

    private func removeCustomIcon() {
        errorMessage = nil
        emojiInput = ""
        iconStore.removeIcon(for: subscription)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func downloadFromURL() {
        let raw = urlInput
        let identity = subscription.iconIdentity
        errorMessage = nil
        isBusy = true
        activeTask?.cancel()
        activeTask = Task {
            do {
                _ = try await TopicIconFetcher.fetchAndSave(from: raw, for: identity, store: iconStore)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isBusy = false
                    emojiInput = ""
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            } catch let error as TopicIconError {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isBusy = false
                    reportError(error.userMessage)
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isBusy = false
                    reportError(TopicIconError.downloadFailedOrTooLarge.userMessage)
                }
            }
        }
    }

    private func handleImportedDataResult(_ result: Result<Data, TopicIconError>) {
        switch result {
        case .success(let data):
            saveImageDataAsync(data)
        case .failure(let error):
            reportError(error.userMessage)
        }
    }

    private func handleFileImporterResult(_ result: Result<URL, Error>) {
        switch result {
        case .success(let fileURL):
            errorMessage = nil
            isBusy = true
            let identity = subscription.iconIdentity
            activeTask?.cancel()
            activeTask = Task {
                let outcome: Result<Void, TopicIconError> = await Task.detached(priority: .userInitiated) {
                    let accessed = fileURL.startAccessingSecurityScopedResource()
                    defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                    do {
                        let data = try Self.readBoundedLocalFile(fileURL)
                        _ = try iconStore.setImage(data, for: identity)
                        return .success(())
                    } catch let error as TopicIconError {
                        return .failure(error)
                    } catch {
                        return .failure(.unsupportedImage)
                    }
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    isBusy = false
                    switch outcome {
                    case .success:
                        emojiInput = ""
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    case .failure(let error):
                        reportError(error.userMessage)
                    }
                }
            }
        case .failure:
            reportError(TopicIconError.unsupportedImage.userMessage)
        }
    }

    private func saveImageDataAsync(_ data: Data) {
        errorMessage = nil
        isBusy = true
        let identity = subscription.iconIdentity
        activeTask?.cancel()
        activeTask = Task {
            let outcome: Result<Void, TopicIconError> = await Task.detached(priority: .userInitiated) {
                do {
                    _ = try iconStore.setImage(data, for: identity)
                    return .success(())
                } catch let error as TopicIconError {
                    return .failure(error)
                } catch {
                    return .failure(.storageFailed)
                }
            }.value
            guard !Task.isCancelled else { return }
            await MainActor.run {
                isBusy = false
                switch outcome {
                case .success:
                    emojiInput = ""
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                case .failure(let error):
                    reportError(error.userMessage)
                }
            }
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !isBusy, let provider = providers.first else { return false }
        if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
            provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                DispatchQueue.main.async {
                    if let data, data.count <= TopicIconStore.maxLocalFileBytes {
                        saveImageDataAsync(data)
                    } else {
                        reportError(TopicIconError.unsupportedImage.userMessage)
                    }
                }
            }
            return true
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let droppedURL: URL?
                if let url = item as? URL {
                    droppedURL = url
                } else if let data = item as? Data {
                    droppedURL = URL(dataRepresentation: data, relativeTo: nil)
                } else {
                    droppedURL = nil
                }
                DispatchQueue.main.async {
                    if let droppedURL {
                        handleFileImporterResult(.success(droppedURL))
                    } else {
                        reportError(TopicIconError.unsupportedImage.userMessage)
                    }
                }
            }
            return true
        }
        return false
    }

    private static func readBoundedLocalFile(_ url: URL) throws -> Data {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = (attributes[.size] as? NSNumber)?.intValue, size > TopicIconStore.maxLocalFileBytes {
            throw TopicIconError.unsupportedImage
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= TopicIconStore.maxLocalFileBytes else {
            throw TopicIconError.unsupportedImage
        }
        return data
    }

    private func reportError(_ message: String) {
        errorMessage = message
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

/// System photo picker granting access only to the chosen item (works on iPhone, iPad, and Mac).
private struct TopicIconPhotoPicker: UIViewControllerRepresentable {
    let cancel: () -> Void
    let completion: (Result<Data, TopicIconError>) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration()
        configuration.filter = .images
        configuration.selectionLimit = 1
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: TopicIconPhotoPicker

        init(_ parent: TopicIconPhotoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else {
                parent.cancel()
                return
            }
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, _ in
                let result: Result<Data, TopicIconError>
                if let url,
                   let data = try? Data(contentsOf: url),
                   data.count <= TopicIconStore.maxLocalFileBytes {
                    result = .success(data)
                } else {
                    result = .failure(.unsupportedImage)
                }
                DispatchQueue.main.async {
                    self.parent.completion(result)
                }
            }
        }
    }
}
