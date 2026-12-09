// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import ImageIO
import SwiftUI
import UIKit

/// Full CommonMark + GFM message body renderer backed by Apple Foundation's `AttributedString`
/// (`PresentationIntent`) via `MarkdownDocument`. Supports iPhone, iPad, Mac (Designed for iPad),
/// light/dark, Dynamic Type, VoiceOver, and tap-to-load privacy-preserving remote images.
struct MarkdownMessageView: View {
    let source: String
    var onOpenURL: (URL) -> Void
    var onCopy: () -> Void = {}

    var body: some View {
        let document = MarkdownDocument.cached(source)
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(document.blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockRow(
                    block: block,
                    isFirst: index == 0,
                    listDepth: 0,
                    onOpenURL: onOpenURL,
                    onCopy: onCopy
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            // Defense in depth: the parser already drops disallowed link schemes.
            if let safe = ClickURL.url(from: url.absoluteString) { onOpenURL(safe) }
            return .handled
        })
    }
}

private struct MarkdownBlockRow: View {
    let block: MarkdownBlock
    let isFirst: Bool
    let listDepth: Int
    let onOpenURL: (URL) -> Void
    let onCopy: () -> Void

    var body: some View {
        switch block {
        case .heading(let level, let segments):
            MarkdownInlineGroupView(segments: segments, font: headingFont(level), onOpenURL: onOpenURL)
                .foregroundColor(level >= 6 ? .secondary : .primary)
                .padding(.top, isFirst ? 0 : headingTopPadding(level))
                .accessibilityAddTraits(.isHeader)

        case .paragraph(let segments):
            MarkdownInlineGroupView(segments: segments, font: .body, onOpenURL: onOpenURL)

        case .thematicBreak:
            Divider()
                .padding(.vertical, 4)
                .accessibilityHidden(true)

        case .codeBlock(let language, let code):
            MarkdownCodeBlockView(language: language, code: code, onCopy: onCopy)

        case .blockQuote(let children):
            MarkdownBlockQuoteView(children: children, listDepth: listDepth, onOpenURL: onOpenURL, onCopy: onCopy)

        case .unorderedList(let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    MarkdownListItemRow(
                        item: item,
                        ordered: false,
                        listDepth: listDepth,
                        onOpenURL: onOpenURL,
                        onCopy: onCopy
                    )
                }
            }

        case .orderedList(_, let items):
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    MarkdownListItemRow(
                        item: item,
                        ordered: true,
                        listDepth: listDepth,
                        onOpenURL: onOpenURL,
                        onCopy: onCopy
                    )
                }
            }

        case .table(let data):
            MarkdownTableBlockView(table: data, onOpenURL: onOpenURL)

        case .image(let info):
            MarkdownRemoteImageView(info: info, onOpenURL: onOpenURL)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .title.weight(.bold)
        case 2: return .title2.weight(.semibold)
        case 3: return .title3.weight(.semibold)
        case 4: return .headline
        case 5: return .subheadline.weight(.semibold)
        default: return .footnote.weight(.semibold)
        }
    }

    private func headingTopPadding(_ level: Int) -> CGFloat {
        switch level {
        case 1: return 8
        case 2: return 6
        case 3: return 4
        default: return 2
        }
    }
}

// MARK: - Block quote

private struct MarkdownBlockQuoteView: View {
    let children: [MarkdownBlock]
    let listDepth: Int
    let onOpenURL: (URL) -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(Color(.separator))
                .frame(width: 3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(children.enumerated()), id: \.offset) { idx, child in
                    MarkdownBlockRow(
                        block: child,
                        isFirst: idx == 0,
                        listDepth: listDepth,
                        onOpenURL: onOpenURL,
                        onCopy: onCopy
                    )
                }
            }
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "Quote"))
    }
}

// MARK: - Lists (unordered, ordered, task)

private struct MarkdownListItemRow: View {
    let item: MarkdownListItem
    let ordered: Bool
    let listDepth: Int
    let onOpenURL: (URL) -> Void
    let onCopy: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            marker
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(item.blocks.enumerated()), id: \.offset) { idx, block in
                    MarkdownBlockRow(
                        block: block,
                        isFirst: idx == 0,
                        listDepth: listDepth + 1,
                        onOpenURL: onOpenURL,
                        onCopy: onCopy
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var marker: some View {
        if let checked = item.checkbox {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .font(.body)
                .foregroundColor(checked ? InboxColor.ink : .secondary)
                .frame(minWidth: 20, alignment: .leading)
                .accessibilityLabel(checked ? String(localized: "Completed") : String(localized: "Not completed"))
        } else if ordered {
            Text(verbatim: "\(item.ordinal).")
                .font(.body.monospacedDigit())
                .foregroundColor(.secondary)
                .frame(minWidth: 22, alignment: .trailing)
                .accessibilityLabel(Text(verbatim: "\(item.ordinal)."))
        } else {
            Text(verbatim: bulletGlyph)
                .font(.body)
                .foregroundColor(.secondary)
                .frame(minWidth: 16, alignment: .center)
                .accessibilityHidden(true)
        }
    }

    private var bulletGlyph: String {
        switch listDepth % 3 {
        case 0: return "•"
        case 1: return "◦"
        default: return "▪"
        }
    }
}

// MARK: - Inline styled text + inline images

private struct MarkdownInlineGroupView: View {
    let segments: [MarkdownInlineSegment]
    let font: Font
    let onOpenURL: (URL) -> Void

    var body: some View {
        if segments.count == 1, case .text(let attr) = segments[0] {
            styledText(attr)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    switch segment {
                    case .text(let attr):
                        styledText(attr)
                    case .image(let info):
                        MarkdownRemoteImageView(info: info, onOpenURL: onOpenURL)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func styledText(_ source: AttributedString) -> some View {
        Text(Self.decorateInline(source))
            .font(font)
            .tint(InboxColor.ink)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func decorateInline(_ source: AttributedString) -> AttributedString {
        var result = source
        for run in result.runs {
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    result[run.range].font = .system(.callout, design: .monospaced)
                    result[run.range].backgroundColor = Color(.tertiarySystemFill)
                }
                if intent.contains(.strikethrough) {
                    result[run.range].strikethroughStyle = .single
                }
            }
            if run.link != nil {
                result[run.range].foregroundColor = InboxColor.ink
                result[run.range].underlineStyle = .single
            }
        }
        return result
    }
}

// MARK: - Code blocks

struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let onCopy: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var highlighted: AttributedString?
    @State private var highlightedKey: String?

    private var highlightTaskKey: String {
        let mode = colorScheme == .dark ? "D" : "L"
        let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return "\(mode)|\(lang)|\(code.utf8.count)|\(code.hashValue)"
    }

    /// Copies the exact plain-text source code to the pasteboard (never styled/highlighted text).
    static func copyPlainText(_ code: String, pasteboard: UIPasteboard = .general) {
        pasteboard.string = code
    }

    var body: some View {
        let displayed = displayedAttributedCode
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                if let language, !language.isEmpty {
                    Text(language)
                        .font(.caption.monospaced().weight(.medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    Self.copyPlainText(code)
                    onCopy()
                } label: {
                    Image(systemName: AppSymbol.copyText)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Copy code"))
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 4)

            ScrollView(.horizontal, showsIndicators: true) {
                Group {
                    if let displayed {
                        Text(displayed)
                    } else {
                        Text(verbatim: code)
                    }
                }
                .font(.callout.monospaced())
                .textSelection(.enabled)
                .fixedSize(horizontal: true, vertical: true)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.6), lineWidth: 0.5)
        )
        .task(id: highlightTaskKey) {
            let key = highlightTaskKey
            if let cached = CodeSyntaxHighlighter.shared.cachedHighlight(
                code: code,
                language: language,
                colorScheme: colorScheme
            ) {
                highlighted = cached
                highlightedKey = key
                return
            }
            let result = await CodeSyntaxHighlighter.shared.highlight(
                code: code,
                language: language,
                colorScheme: colorScheme
            )
            guard !Task.isCancelled else { return }
            highlighted = result
            highlightedKey = key
        }
    }

    private var displayedAttributedCode: AttributedString? {
        if highlightedKey == highlightTaskKey, let highlighted {
            return highlighted
        }
        return CodeSyntaxHighlighter.shared.cachedHighlight(
            code: code,
            language: language,
            colorScheme: colorScheme
        )
    }
}

// MARK: - GFM Tables

private struct MarkdownTableBlockView: View {
    let table: MarkdownTableData
    let onOpenURL: (URL) -> Void

    private var headerLabels: [String] {
        (0..<table.alignments.count).map { col in
            guard col < table.headers.count else { return "" }
            return table.headers[col].map(\.plainText).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollView(.horizontal, showsIndicators: true) {
                tableContent
                    .background(Color(.systemBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color(.separator), lineWidth: 0.75)
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .fixedSize(horizontal: false, vertical: true)

            if table.truncatedRowCount > 0 {
                Text(String(localized: "Showing first \(table.rows.count) of \(table.totalRowCount) rows"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder private var tableContent: some View {
        let labels = headerLabels
        if #available(iOS 16.0, *) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(0..<table.alignments.count, id: \.self) { col in
                        cellView(
                            segments: col < table.headers.count ? table.headers[col] : [],
                            alignment: table.alignments[col],
                            isHeader: true,
                            columnHeader: nil
                        )
                        .gridColumnAlignment(horizontalAlignment(table.alignments[col]))
                    }
                }
                .background(Color(.secondarySystemBackground))

                Divider()

                ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(0..<table.alignments.count, id: \.self) { col in
                            cellView(
                                segments: col < row.count ? row[col] : [],
                                alignment: table.alignments[col],
                                isHeader: false,
                                columnHeader: col < labels.count ? labels[col] : nil
                            )
                            .gridColumnAlignment(horizontalAlignment(table.alignments[col]))
                        }
                    }
                    .background(rowIdx.isMultiple(of: 2) ? Color.clear : Color(.secondarySystemBackground).opacity(0.4))
                    if rowIdx < table.rows.count - 1 {
                        Divider()
                    }
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        } else {
            // iOS 15 fallback: aligned column stacks inside the horizontal ScrollView.
            HStack(alignment: .top, spacing: 0) {
                ForEach(0..<table.alignments.count, id: \.self) { col in
                    VStack(alignment: horizontalAlignment(table.alignments[col]), spacing: 0) {
                        cellView(
                            segments: col < table.headers.count ? table.headers[col] : [],
                            alignment: table.alignments[col],
                            isHeader: true,
                            columnHeader: nil
                        )
                        .background(Color(.secondarySystemBackground))

                        Divider()

                        ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIdx, row in
                            cellView(
                                segments: col < row.count ? row[col] : [],
                                alignment: table.alignments[col],
                                isHeader: false,
                                columnHeader: col < labels.count ? labels[col] : nil
                            )
                            if rowIdx < table.rows.count - 1 {
                                Divider()
                            }
                        }
                    }
                }
            }
        }
    }

    private func cellView(
        segments: [MarkdownInlineSegment],
        alignment: MarkdownColumnAlignment,
        isHeader: Bool,
        columnHeader: String?
    ) -> some View {
        let attributed = MarkdownInlineGroupView.decorateInline(tableCellAttributed(segments))
        let plain = segments.map(\.plainText).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        let spoken: String = {
            if let header = columnHeader, !header.isEmpty {
                return plain.isEmpty ? "\(header): —" : "\(header): \(plain)"
            }
            return plain
        }()
        let isLongCell = plain.count > 36

        return Text(attributed)
            .font(isHeader ? .subheadline.weight(.semibold) : .subheadline)
            .tint(InboxColor.ink)
            .multilineTextAlignment(textAlignment(alignment))
            .textSelection(.enabled)
            // Short headers/values keep their full horizontal width inside the horizontal ScrollView
            // (never truncating to "Thresh..."); long prose cells wrap cleanly within 240 pt.
            .fixedSize(horizontal: !isLongCell, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: isLongCell ? 240 : .infinity, alignment: frameAlignment(alignment))
            .accessibilityLabel(spoken)
    }

    private func tableCellAttributed(_ segments: [MarkdownInlineSegment]) -> AttributedString {
        segments.reduce(into: AttributedString()) { acc, seg in
            switch seg {
            case .text(let attr):
                acc.append(attr)
            case .image(let img):
                let label = img.alt.isEmpty ? img.displayHost : img.alt
                acc.append(AttributedString(label))
            }
        }
    }

    private func horizontalAlignment(_ a: MarkdownColumnAlignment) -> HorizontalAlignment {
        switch a {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func textAlignment(_ a: MarkdownColumnAlignment) -> TextAlignment {
        switch a {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func frameAlignment(_ a: MarkdownColumnAlignment) -> Alignment {
        switch a {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }
}

// MARK: - Tap-to-load remote Markdown image (privacy-first)

@MainActor
final class MarkdownRemoteImageLoader: ObservableObject {
    enum Phase {
        case idle
        case loading
        case loaded(UIImage)
        case failed
    }

    @Published private(set) var phase: Phase = .idle
    nonisolated static let maxImageBytes = 15 * 1024 * 1024
    private var loadTask: Task<Void, Never>?

    deinit {
        loadTask?.cancel()
    }

    nonisolated private static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return config
    }

    /// About 2× the screen's long side in points (clamped to 1024...4096 px) so images stay sharp
    /// on Retina screens without ever allocating gigabyte bitmaps from hostile dimensions.
    nonisolated static func defaultMaxPixelSize(screenLongSidePoints: CGFloat) -> Int {
        max(1024, min(4096, Int((screenLongSidePoints * 2).rounded())))
    }

    /// Downsamples image data via ImageIO (`CGImageSourceCreateThumbnailAtIndex`) without ever
    /// decoding the full-resolution bitmap. Preserves EXIF orientation and never upscales.
    nonisolated static func decodeImage(_ data: Data, maxPixelSize: Int) -> UIImage? {
        guard !data.isEmpty, maxPixelSize > 0 else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        var targetMaxPixelSize = maxPixelSize
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int,
           width > 0, height > 0 {
            targetMaxPixelSize = min(max(width, height), maxPixelSize)
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Streams an untrusted remote image with an enforced byte ceiling: rejects oversized
    /// `Content-Length` at response headers and cancels the task immediately if received chunks
    /// would exceed `maxBytes`, so oversized responses are never fully buffered in memory.
    nonisolated static func fetchImageData(
        from url: URL,
        configuration: URLSessionConfiguration? = nil,
        maxBytes: Int = maxImageBytes
    ) async -> Data? {
        guard maxBytes > 0 else { return nil }
        let config = configuration ?? makeSessionConfiguration()
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData

        let delegate = BoundedImageDownloadDelegate(maxBytes: maxBytes)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                delegate.start(task: task, session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel(task: task, session: session)
        }
    }

    func load(url: URL) {
        if case .loading = phase { return }
        if case .loaded = phase { return }
        phase = .loading
        let maxPixelSize = Self.defaultMaxPixelSize(
            screenLongSidePoints: max(UIScreen.main.bounds.width, UIScreen.main.bounds.height)
        )
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            // Run both network streaming and ImageIO downsampling strictly off the main actor.
            let work = Task.detached(priority: .userInitiated) {
                guard let data = await Self.fetchImageData(from: url), !Task.isCancelled else {
                    return nil as UIImage?
                }
                return Self.decodeImage(data, maxPixelSize: maxPixelSize)
            }
            let image: UIImage? = await withTaskCancellationHandler {
                await work.value
            } onCancel: {
                work.cancel()
            }
            guard let self, !Task.isCancelled else { return }
            if let image {
                self.phase = .loaded(image)
            } else {
                self.phase = .failed
            }
        }
    }
}

private final class BoundedImageDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var buffer = Data()
    private var continuation: CheckedContinuation<Data?, Never>?
    private var finished = false
    private var rejected = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func start(
        task: URLSessionDataTask,
        session: URLSession,
        continuation: CheckedContinuation<Data?, Never>
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(returning: nil)
            return
        }
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel(task: URLSessionDataTask, session: URLSession) {
        task.cancel()
        finish(with: nil, session: session, invalidateImmediately: true)
    }

    private func finish(with result: Data?, session: URLSession, invalidateImmediately: Bool) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        if result == nil {
            buffer.removeAll(keepingCapacity: false)
        }
        lock.unlock()

        if invalidateImmediately {
            session.invalidateAndCancel()
        } else {
            session.finishTasksAndInvalidate()
        }
        cont?.resume(returning: result)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let scheme = request.url?.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            lock.lock()
            rejected = true
            lock.unlock()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            rejected = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let headerLength = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0.trimmingCharacters(in: .whitespaces)) }
        let knownLength = max(response.expectedContentLength, headerLength ?? -1)
        guard (200..<300).contains(http.statusCode),
              knownLength <= Int64(maxBytes) else {
            lock.lock()
            rejected = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        if knownLength > 0 {
            let initialReserve = min(Int(knownLength), min(maxBytes, 256 * 1024))
            lock.lock()
            buffer.reserveCapacity(initialReserve)
            lock.unlock()
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !finished, !rejected else {
            lock.unlock()
            return
        }
        if buffer.count + data.count > maxBytes {
            rejected = true
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let result: Data? = (error == nil && !rejected) ? buffer : nil
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        finish(with: result, session: session, invalidateImmediately: error != nil || rejected)
    }
}

struct MarkdownRemoteImageView: View {
    let info: MarkdownImageInfo
    let onOpenURL: (URL) -> Void

    @StateObject private var loader = MarkdownRemoteImageLoader()
    @State private var fullscreenImage: PresentedMarkdownImage?
    @State private var imageCodes: [DetectedImageCode] = []

    private struct PresentedMarkdownImage: Identifiable {
        let id = UUID()
        let image: UIImage
    }

    private var titleText: String {
        info.alt.isEmpty ? String(localized: "Image") : info.alt
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !info.isLoadableRemoteImage {
                blockedPlaceholder
            } else {
                switch loader.phase {
                case .idle:
                    tapPlaceholder(loading: false, failed: false)
                case .loading:
                    tapPlaceholder(loading: true, failed: false)
                case .failed:
                    tapPlaceholder(loading: false, failed: true)
                case .loaded(let image):
                    loadedImageView(image)
                }
            }

            if let linkURL = info.linkURL,
               let scheme = linkURL.scheme?.lowercased(),
               scheme == "http" || scheme == "https" {
                Button {
                    onOpenURL(linkURL)
                } label: {
                    Label(linkURL.host ?? String(localized: "Open link"), systemImage: AppSymbol.externalLink)
                        .font(.caption.weight(.medium))
                        .foregroundColor(InboxColor.ink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Open link"))
            }
        }
        .fullScreenCover(item: $fullscreenImage) { item in
            AttachmentFullscreenImageView(image: item.image)
        }
    }

    private func tapPlaceholder(loading: Bool, failed: Bool) -> some View {
        Button {
            if let url = info.url {
                loader.load(url: url)
            }
        } label: {
            HStack(spacing: 12) {
                Group {
                    if loading {
                        ProgressView()
                    } else {
                        Image(systemName: failed ? "exclamationmark.triangle" : "photo")
                            .font(.title3)
                            .foregroundColor(failed ? .orange : .secondary)
                    }
                }
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(failed ? String(localized: "Couldn't load image") : titleText)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)

                    Text(subtitleText(loading: loading, failed: failed))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 4)

                if !loading {
                    Image(systemName: failed ? "arrow.clockwise" : "arrow.down.circle")
                        .font(.body)
                        .foregroundColor(InboxColor.ink)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("markdown-image-placeholder")
    }

    private func subtitleText(loading: Bool, failed: Bool) -> String {
        if loading {
            return String(localized: "Loading image from \(info.displayHost)")
        }
        if failed {
            return String(localized: "Tap to retry")
        }
        return String(localized: "Tap to load from \(info.displayHost)")
    }

    private var blockedPlaceholder: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.title3)
                .foregroundColor(.secondary)
                .frame(width: 24, height: 24)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                Text(String(localized: "Unsupported image link"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color(.separator).opacity(0.7), lineWidth: 0.5)
        )
        .accessibilityElement(children: .combine)
    }

    private func loadedImageView(_ image: UIImage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                fullscreenImage = PresentedMarkdownImage(image: image)
            } label: {
                AttachmentThumbnail(image: image)
                    .environment(\.attachmentImageMaxHeight, 400)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(info.alt.isEmpty ? String(localized: "Open image") : info.alt)
            .imageCodeContextMenu(imageCodes)
            .task(id: ObjectIdentifier(image)) {
                imageCodes = await ImageCodeDetector.codes(in: image)
            }

            if !info.alt.isEmpty {
                Text(info.alt)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
