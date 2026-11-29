// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
            onOpenURL(url)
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

private struct MarkdownCodeBlockView: View {
    let language: String?
    let code: String
    let onCopy: () -> Void

    var body: some View {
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
                    UIPasteboard.general.setValue(code, forPasteboardType: UTType.plainText.identifier)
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
                Text(verbatim: code)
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
private final class MarkdownRemoteImageLoader: ObservableObject {
    enum Phase {
        case idle
        case loading
        case loaded(UIImage)
        case failed
    }

    @Published private(set) var phase: Phase = .idle
    private static let maxImageBytes = 15 * 1024 * 1024
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    func load(url: URL) {
        if case .loading = phase { return }
        if case .loaded = phase { return }
        phase = .loading
        Task {
            do {
                var request = URLRequest(url: url)
                request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                let (data, response) = try await Self.session.data(for: request)
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      data.count <= Self.maxImageBytes,
                      let image = UIImage(data: data) else {
                    phase = .failed
                    return
                }
                phase = .loaded(image)
            } catch {
                phase = .failed
            }
        }
    }
}

struct MarkdownRemoteImageView: View {
    let info: MarkdownImageInfo
    let onOpenURL: (URL) -> Void

    @StateObject private var loader = MarkdownRemoteImageLoader()
    @State private var fullscreenImage: PresentedMarkdownImage?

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

            if !info.alt.isEmpty {
                Text(info.alt)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
    }
}
