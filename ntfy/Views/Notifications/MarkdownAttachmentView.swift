// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - Markdown attachment routing policy (#92)

/// Pure routing decision for opening a downloaded attachment.
///
/// Markdown files (`.md`, `.markdown`, or `text/markdown` / `text/x-markdown`) up to
/// `maxFormattedBytes` open in the in-app formatted viewer (`MarkdownAttachmentView`) using the
/// exact same renderer and safety bounds as message bodies (`MarkdownDocument`). Larger files,
/// non-UTF-8 files, and all non-Markdown files keep the existing Quick Look preview.
enum MarkdownAttachmentPolicy {
    /// Maximum file size (256 KB) rendered in the formatted in-app viewer. Matches
    /// `MarkdownSafetyLimits.maxSourceBytes` so formatted files are never silently truncated;
    /// larger Markdown files fall back to Quick Look so the whole file stays readable and the app
    /// stays responsive.
    static let maxFormattedBytes: Int64 = Int64(MarkdownSafetyLimits.maxSourceBytes)

    enum FallbackReason: Equatable {
        case notMarkdown
        case tooLarge(byteCount: Int64, limit: Int64)
        case unreadable
        case invalidUTF8
    }

    enum Route: Equatable {
        case markdownViewer(title: String, url: URL, byteCount: Int64)
        case quickLook(url: URL, reason: FallbackReason)
    }

    private static let markdownExtensions: Set<String> = ["md", "markdown"]
    private static let markdownMimeTypes: Set<String> = ["text/markdown", "text/x-markdown"]

    /// True when the attachment metadata or local URL identifies a Markdown file.
    static func isMarkdownAttachment(attachment: MessageAttachment?, localFileUrl: URL) -> Bool {
        if let rawType = attachment?.type {
            let mime = rawType
                .split(separator: ";", maxSplits: 1)
                .first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines).lowercased() } ?? ""
            if markdownMimeTypes.contains(mime) {
                return true
            }
        }
        if let attachment {
            let nameExt = URL(fileURLWithPath: attachment.name).pathExtension.lowercased()
            if markdownExtensions.contains(nameExt) {
                return true
            }
            if let remoteURL = URL(string: attachment.url) {
                let remoteExt = remoteURL.pathExtension.lowercased()
                if markdownExtensions.contains(remoteExt) {
                    return true
                }
            }
        }
        let localExt = localFileUrl.pathExtension.lowercased()
        return markdownExtensions.contains(localExt)
    }

    /// Decides whether tapping a downloaded local attachment opens the in-app Markdown viewer or
    /// falls back to Quick Look.
    static func route(
        localFileUrl: URL,
        attachment: MessageAttachment? = nil,
        fileSizeOverride: Int64? = nil
    ) -> Route {
        guard isMarkdownAttachment(attachment: attachment, localFileUrl: localFileUrl) else {
            return .quickLook(url: localFileUrl, reason: .notMarkdown)
        }

        let byteCount: Int64
        if let fileSizeOverride {
            byteCount = fileSizeOverride
        } else {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: localFileUrl.path),
                  let sizeNum = attrs[.size] as? NSNumber else {
                return .quickLook(url: localFileUrl, reason: .unreadable)
            }
            byteCount = sizeNum.int64Value
        }

        guard byteCount <= maxFormattedBytes else {
            return .quickLook(url: localFileUrl, reason: .tooLarge(byteCount: byteCount, limit: maxFormattedBytes))
        }

        let title: String
        if let attachment {
            title = attachment.displayName()
        } else {
            title = localFileUrl.lastPathComponent
        }
        return .markdownViewer(title: title, url: localFileUrl, byteCount: byteCount)
    }

    /// Reads and validates a bounded Markdown attachment file as UTF-8 text.
    /// Returns `nil` if the file exceeds `maxFormattedBytes`, cannot be read, or is not valid UTF-8.
    static func loadMarkdownSource(from localFileUrl: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: localFileUrl.path),
              let sizeNum = attrs[.size] as? NSNumber,
              sizeNum.int64Value <= maxFormattedBytes else {
            return nil
        }
        guard let data = try? Data(contentsOf: localFileUrl, options: [.mappedIfSafe]),
              Int64(data.count) <= maxFormattedBytes else {
            return nil
        }
        // Strip UTF-8 BOM if present, and reject invalid byte sequences (e.g. binary mislabeled `.md`).
        var slice = data
        if slice.starts(with: [0xEF, 0xBB, 0xBF]) {
            slice = slice.dropFirst(3)
        }
        guard let text = String(data: slice, encoding: .utf8) else {
            return nil
        }
        return text
    }
}

// MARK: - In-app Markdown attachment viewer (#92)

/// In-app viewer for Markdown file attachments (`.md` / `.markdown` / `text/markdown`).
///
/// Renders with `MarkdownMessageView` (same CommonMark + GFM renderer, syntax-coloured code blocks,
/// and 1.34 safety bounds as message bodies), includes a Formatted / Raw toggle, Share and Save
/// actions, respects the in-app browser setting for links, and supports iPad/Mac window resizing plus
/// Escape / Command-W dismissal and Command-C on selected text.
struct MarkdownAttachmentView: View {
    enum DisplayMode: String, CaseIterable, Identifiable {
        case formatted
        case raw
        var id: String { rawValue }
    }

    let url: URL
    let title: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var mode: DisplayMode
    @State private var loadState: LoadState = .loading
    @State private var browserURL: URL?
    @State private var shareRequest: ShareRequest?
    @State private var showCopied = false

    init(url: URL, title: String, initialMode: DisplayMode = .formatted) {
        self.url = url
        self.title = title
        _mode = State(initialValue: initialMode)
    }

    private enum LoadState {
        case loading
        case loaded(String)
        case fallbackQuickLook
    }

    var body: some View {
        Group {
            switch loadState {
            case .fallbackQuickLook:
                NotificationRowView.QuickLookPreviewView(url: url)
            case .loading, .loaded:
                viewerNavigation
            }
        }
        .task(id: url.path) {
            let targetURL = url
            let source: String? = await Task.detached(priority: .userInitiated) {
                guard let text = MarkdownAttachmentPolicy.loadMarkdownSource(from: targetURL) else {
                    return nil
                }
                // Warm the parsed MarkdownDocument cache off the main thread before presenting.
                _ = MarkdownDocument.cached(text)
                return text
            }.value

            if let source {
                loadState = .loaded(source)
            } else {
                loadState = .fallbackQuickLook
            }
        }
    }

    private var viewerNavigation: some View {
        NavigationView {
            viewerBody
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(HardeningCopy.close) {
                            dismiss()
                        }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("markdown-attachment-close")
                    }

                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        Button {
                            shareRequest = .file(url)
                        } label: {
                            Image(systemName: AppSymbol.share)
                        }
                        .accessibilityLabel(String(localized: "Share"))
                        .accessibilityIdentifier("markdown-attachment-share")

                        Menu {
                            Button {
                                Task { @MainActor in
                                    NotificationRowView.AttachmentExportPresenter.shared.present(url: url)
                                }
                            } label: {
                                Label(String(localized: "Save"), systemImage: "square.and.arrow.down")
                            }

                            if case .loaded(let source) = loadState {
                                Button {
                                    UIPasteboard.general.setValue(source, forPasteboardType: UTType.plainText.identifier)
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                    copied()
                                } label: {
                                    Label(String(localized: "Copy text"), systemImage: AppSymbol.copyText)
                                }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel(String(localized: "More actions"))
                        .accessibilityIdentifier("markdown-attachment-more")
                    }
                }
        }
        .navigationViewStyle(.stack)
        .frame(
            minWidth: horizontalSizeClass == .regular ? 520 : nil,
            idealWidth: horizontalSizeClass == .regular ? 740 : nil,
            minHeight: horizontalSizeClass == .regular ? 480 : nil,
            idealHeight: horizontalSizeClass == .regular ? 740 : nil
        )
        .modifier(LinkOpener(url: $browserURL))
        .shareSheet($shareRequest)
        .background(
            Group {
                // Command-W closes the viewer sheet on Mac and iPad hardware keyboards.
                Button("") { dismiss() }
                    .keyboardShortcut("w", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)

                if mode == .formatted {
                    MarkdownViewerDismissKeys { dismiss() }
                        .frame(width: 0, height: 0)
                }
            }
        )
        .overlay(alignment: .bottom) {
            if showCopied {
                CopiedToast()
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .accessibilityIdentifier("markdown-attachment-viewer")
    }

    @ViewBuilder
    private var viewerBody: some View {
        VStack(spacing: 0) {
            Picker(String(localized: "View mode"), selection: $mode) {
                Text(String(localized: "Formatted")).tag(DisplayMode.formatted)
                Text(String(localized: "Raw")).tag(DisplayMode.raw)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: 680)
            .accessibilityIdentifier("markdown-attachment-mode")

            Divider()

            switch loadState {
            case .loading:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

            case .loaded(let source):
                switch mode {
                case .formatted:
                    ScrollView {
                        MarkdownMessageView(
                            source: source,
                            onOpenURL: { LinkOpener.open($0, browserURL: $browserURL, openURL: openURL) },
                            onCopy: copied
                        )
                        .padding(.horizontal, horizontalSizeClass == .regular ? 24 : 16)
                        .padding(.vertical, 16)
                        .frame(maxWidth: 680, alignment: .leading)
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .accessibilityIdentifier("markdown-attachment-formatted")

                case .raw:
                    RawMarkdownTextView(text: source, onDismiss: { dismiss() })
                        .accessibilityIdentifier("markdown-attachment-raw")
                }

            case .fallbackQuickLook:
                EmptyView()
            }
        }
        .background(Color(.systemBackground))
    }

    private func copied() {
        withAnimation { showCopied = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { showCopied = false }
        }
    }
}

/// Read-only monospaced `UITextView` for Raw Markdown view. Supports arbitrary range selection and
/// Command-C on Mac/iPad while keeping Escape and Command-W closing the viewer sheet.
private struct RawMarkdownTextView: UIViewRepresentable {
    let text: String
    let onDismiss: () -> Void

    final class SelectableRawTextView: UITextView {
        var onDismiss: () -> Void = {}

        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(dismissViewer)
            )
            let closeWindow = UIKeyCommand(
                input: "w",
                modifierFlags: .command,
                action: #selector(dismissViewer)
            )
            return [escape, closeWindow] + (super.keyCommands ?? [])
        }

        @objc private func dismissViewer() {
            onDismiss()
        }
    }

    func makeUIView(context: Context) -> SelectableRawTextView {
        let view = SelectableRawTextView()
        view.isEditable = false
        view.isSelectable = true
        let baseFont = UIFont.monospacedSystemFont(ofSize: 16, weight: .regular)
        view.font = UIFontMetrics(forTextStyle: .callout).scaledFont(for: baseFont)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = .label
        view.backgroundColor = .systemBackground
        view.textContainer.lineFragmentPadding = 0
        view.textContainerInset = LicenseTextInsets.insets(width: UIScreen.main.bounds.width)
        view.alwaysBounceVertical = true
        view.onDismiss = onDismiss
        return view
    }

    func updateUIView(_ view: SelectableRawTextView, context: Context) {
        view.onDismiss = onDismiss
        if view.text != text {
            view.text = text
        }
        if view.bounds.width > 0 {
            let insets = LicenseTextInsets.insets(width: view.bounds.width)
            if view.textContainerInset != insets {
                view.textContainerInset = insets
            }
        }
    }
}

/// Hardware-keyboard Escape and Command-W responder for the Formatted mode on iPad and Mac
/// (mirrors `EscapeKey` in `InboxView.swift`, since `.keyboardShortcut(.cancelAction)` alone can
/// miss Escape when no control holds focus).
private struct MarkdownViewerDismissKeys: UIViewRepresentable {
    let action: () -> Void

    final class KeyView: UIView {
        var action: () -> Void = {}
        override var canBecomeFirstResponder: Bool { true }
        override var keyCommands: [UIKeyCommand]? {
            let escape = UIKeyCommand(
                input: UIKeyCommand.inputEscape,
                modifierFlags: [],
                action: #selector(handleClose)
            )
            escape.wantsPriorityOverSystemBehavior = true
            let closeWindow = UIKeyCommand(
                input: "w",
                modifierFlags: .command,
                action: #selector(handleClose)
            )
            closeWindow.wantsPriorityOverSystemBehavior = true
            return [escape, closeWindow]
        }

        @objc private func handleClose() { action() }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.window != nil else { return }
                    self.becomeFirstResponder()
                }
            }
        }
    }

    func makeUIView(context: Context) -> KeyView { KeyView() }
    func updateUIView(_ view: KeyView, context: Context) { view.action = action }
}
