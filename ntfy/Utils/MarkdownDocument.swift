// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

// MARK: - Block and inline model

enum MarkdownColumnAlignment: Equatable, Sendable {
    case left
    case center
    case right
}

struct MarkdownImageInfo: Equatable, Sendable {
    var alt: String
    var url: URL?
    var rawURL: String
    var linkURL: URL?

    var isLoadableRemoteImage: Bool {
        guard let scheme = url?.scheme?.lowercased(),
              let host = url?.host, !host.isEmpty else { return false }
        return scheme == "http" || scheme == "https"
    }

    var displayHost: String {
        if let host = url?.host, !host.isEmpty { return host }
        return rawURL
    }
}

enum MarkdownInlineSegment: Equatable {
    case text(AttributedString)
    case image(MarkdownImageInfo)

    var plainText: String {
        switch self {
        case .text(let attr):
            return String(attr.characters)
        case .image(let info):
            if !info.alt.isEmpty { return info.alt }
            return info.isLoadableRemoteImage ? info.displayHost : ""
        }
    }
}

struct MarkdownListItem: Equatable {
    var ordinal: Int
    /// `nil` for ordinary items, `true` for `- [x]`, `false` for `- [ ]`.
    var checkbox: Bool?
    var blocks: [MarkdownBlock]
}

struct MarkdownTableData: Equatable {
    var alignments: [MarkdownColumnAlignment]
    var headers: [[MarkdownInlineSegment]]
    var rows: [[[MarkdownInlineSegment]]]
    /// Number of body rows omitted beyond `MarkdownSafetyLimits.maxTableRows`.
    var truncatedRowCount: Int

    var totalRowCount: Int { rows.count + truncatedRowCount }
}

enum MarkdownBlock: Equatable {
    case heading(level: Int, segments: [MarkdownInlineSegment])
    case paragraph(segments: [MarkdownInlineSegment])
    case unorderedList([MarkdownListItem])
    case orderedList(start: Int, items: [MarkdownListItem])
    case blockQuote([MarkdownBlock])
    case thematicBreak
    case codeBlock(language: String?, code: String)
    case table(MarkdownTableData)
    case image(MarkdownImageInfo)
}

enum MarkdownSafetyLimits {
    /// Maximum UTF-8 bytes parsed in one message body.
    static let maxSourceBytes = 256_000
    /// Maximum visual nesting depth for block quotes and nested lists.
    static let maxNestingDepth = 8
    /// Maximum data rows kept per GFM table (enforced pre-parse to prevent hangs).
    static let maxTableRows = 200
    /// Maximum characters rendered inside a single code block.
    static let maxCodeCharacters = 65_536
    /// Maximum source bytes parsed when flattening a banner to plain text (NSE budget).
    static let maxBannerBytes = 8_192
}

// MARK: - Parser (Apple Foundation AttributedString + PresentationIntent)

struct MarkdownDocument: Equatable {
    var blocks: [MarkdownBlock]

    private final class CachedBox: NSObject {
        let document: MarkdownDocument
        init(_ document: MarkdownDocument) { self.document = document }
    }

    private static let cache: NSCache<NSString, CachedBox> = {
        let c = NSCache<NSString, CachedBox>()
        c.countLimit = 256
        return c
    }()

    /// Feature-detect once whether this OS runtime's Foundation emits `.thematicBreak` runs
    /// (iOS 18+ emits `"⸻"` with `.thematicBreak`; earlier iOS 15–17 builds could drop zero-char rules).
    private static let foundationEmitsThematicBreak: Bool = {
        let probe = "above\n\n---\n\nbelow"
        let opts = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let attr = try? AttributedString(markdown: probe, options: opts) else { return false }
        return attr.runs.contains { run in
            run.presentationIntent?.components.contains(where: { $0.kind == .thematicBreak }) == true
        }
    }()

    /// Cached parse for SwiftUI rendering so scrolling 200+ Markdown rows never re-parses.
    static func cached(_ source: String) -> MarkdownDocument {
        let key = source as NSString
        if let hit = cache.object(forKey: key) {
            return hit.document
        }
        let parsed = parse(source)
        cache.setObject(CachedBox(parsed), forKey: key)
        return parsed
    }

    /// Parses CommonMark + GFM using Foundation's `AttributedString(markdown:options:)` `.full`
    /// syntax, preserving block hierarchy from `PresentationIntent` and applying safety limits.
    static func parse(_ source: String) -> MarkdownDocument {
        guard !source.isEmpty else { return MarkdownDocument(blocks: []) }

        let bounded = truncateUTF8IfNeeded(source, maxBytes: MarkdownSafetyLimits.maxSourceBytes)
        let prepared = preprocessSource(bounded)

        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: true,
            interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard var attributed = try? AttributedString(markdown: prepared.text, options: options) else {
            return MarkdownDocument(blocks: [.paragraph(segments: [.text(AttributedString(bounded))])])
        }

        var runs: [RunSlice] = []
        runs.reserveCapacity(attributed.runs.count)
        var linkUpdates: [(Range<AttributedString.Index>, URL?)] = []
        for run in attributed.runs {
            // A tapped link opens with no further question, so only the schemes `ClickURL` allows
            // survive (http, https, mailto, tel, sms): `[x](shortcuts://...)` stays plain text.
            let safeLink = run.link.flatMap { ClickURL.url(from: $0.absoluteString) }
            if safeLink != run.link {
                linkUpdates.append((run.range, safeLink))
            }
            let path = run.presentationIntent.map { Array($0.components.reversed()) } ?? []
            runs.append(RunSlice(
                range: run.range,
                path: path,
                imageURL: run.imageURL,
                link: safeLink
            ))
        }
        attributed.presentationIntent = nil
        for (range, safeLink) in linkUpdates {
            attributed[range].link = safeLink
        }

        let blocks = buildBlocks(
            from: runs,
            source: attributed,
            depth: 0,
            linkedImages: prepared.linkedImages,
            thematicBreakSentinel: prepared.thematicBreakSentinel,
            tableTruncations: prepared.tableTruncations
        )
        return MarkdownDocument(blocks: blocks)
    }

    // MARK: - Title extraction guard

    /// True when the first line of a Markdown body opens a block construct whose first line
    /// must stay in the body (table header, code fence, list, quote, horizontal rule, image)
    /// rather than being split off as a card/page headline.
    static func startsWithNonHeadlineBlock(_ body: String) -> Bool {
        let lines = body.components(separatedBy: "\n")
        guard let firstRaw = lines.first else { return false }
        let first = firstRaw.trimmingCharacters(in: .whitespaces)
        guard !first.isEmpty else { return false }
        if first.hasPrefix("```") || first.hasPrefix("~~~") { return true }
        if first.hasPrefix(">") { return true }
        if first.hasPrefix("![") || first.hasPrefix("[![") { return true }
        if isThematicBreakLine(first) { return true }
        if first.range(of: #"^[-*+]\s+"#, options: .regularExpression) != nil { return true }
        if first.range(of: #"^\d+[.)]\s+"#, options: .regularExpression) != nil { return true }
        if lines.count >= 2, isTableHeaderPair(firstRaw, lines[1]) { return true }
        return false
    }

    // MARK: - Plain text (notification banners, NSE, topic previews)

    /// Strips Markdown block and inline syntax into readable plain text for notification banners
    /// and single-line previews. Bounded in size for NSE memory and time limits.
    static func plainText(_ source: String) -> String {
        guard !source.isEmpty else { return "" }
        let bounded = truncateUTF8IfNeeded(source, maxBytes: MarkdownSafetyLimits.maxBannerBytes)
        let doc = parse(bounded)
        let lines = renderPlainBlocks(doc.blocks)
        let joined = lines.joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? bounded : joined
    }

    /// Compact single-AttributedString representation for list cards (`MessageCard` / `WaitingRow`),
    /// preserving inline emphasis, code, and links while rendering headings, lists, quotes, tables,
    /// and image placeholders cleanly without raw Markdown punctuation.
    static func cardAttributedString(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let doc = cached(source)
        var out = AttributedString()
        appendCardBlocks(doc.blocks, to: &out, quoteDepth: 0)
        return out
    }

    // MARK: - Preprocessing (pre-parse table cap, linked images, iOS 15–17 HR safeguard)

    private struct PreparedSource {
        let text: String
        /// Sentinel token -> linked image metadata (Foundation drops `imageURL` inside links).
        let linkedImages: [String: MarkdownImageInfo]
        /// Per-parse sentinel emitted for horizontal rules on iOS 15–17, or `nil` if none emitted.
        let thematicBreakSentinel: String?
        /// Sentinel token emitted immediately after a pre-truncated table -> omitted row count.
        let tableTruncations: [String: Int]
    }

    private static let sentinelSuffix = "\u{E001}"
    private static let linkedImageRegex = try? NSRegularExpression(
        pattern: #"^\[!\[([^\]]*)\]\(([^)\s]+)\)\]\(([^)\s]+)\)$"#
    )

    private static func makeSentinelPrefix(avoiding text: String) -> String {
        var prefix: String
        repeat {
            prefix = "\u{E000}NTFY_MD_\(UUID().uuidString)_"
        } while text.contains(prefix)
        return prefix
    }

    private static func preprocessSource(_ source: String) -> PreparedSource {
        let normalized = source.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var output: [String] = []
        output.reserveCapacity(min(lines.count, 1024))

        var linkedImages: [String: MarkdownImageInfo] = [:]
        var tableTruncations: [String: Int] = [:]
        var sentinelPrefix: String? = nil
        var thematicBreakSentinel: String? = nil

        func activeSentinelPrefix() -> String {
            if let existing = sentinelPrefix { return existing }
            let created = makeSentinelPrefix(avoiding: normalized)
            sentinelPrefix = created
            return created
        }

        var fenceChar: Character? = nil
        var fenceLen = 0
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let indent = leadingIndentColumns(line)
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })

            // Track fenced code blocks so we never mutate anything inside code.
            if indent <= 3, let first = trimmed.first, first == "`" || first == "~" {
                let runLen = trimmed.prefix(while: { $0 == first }).count
                let rest = trimmed.dropFirst(runLen).trimmingCharacters(in: .whitespaces)
                if runLen >= 3 {
                    if let active = fenceChar {
                        if first == active, runLen >= fenceLen, rest.isEmpty {
                            fenceChar = nil
                            fenceLen = 0
                        }
                        output.append(line)
                        i += 1
                        continue
                    } else if first != "`" || !rest.contains("`") {
                        fenceChar = first
                        fenceLen = runLen
                        output.append(line)
                        i += 1
                        continue
                    }
                }
            }

            if fenceChar != nil {
                output.append(line)
                i += 1
                continue
            }

            // Pre-parse table row cap: prevents cmark-gfm from spending >250ms parsing 2,000+ rows.
            if indent <= 3, i + 1 < lines.count, isTableHeaderPair(line, lines[i + 1]) {
                let tableIndent = String(line.prefix(while: { $0 == " " }))
                output.append(line)
                output.append(lines[i + 1])
                i += 2
                var bodyRows = 0
                var droppedRows = 0
                while i < lines.count {
                    let rowLine = lines[i]
                    let rowTrim = rowLine.trimmingCharacters(in: .whitespaces)
                    if rowTrim.isEmpty || !rowTrim.contains("|") { break }
                    // Stop if a new heading, fence, or thematic break starts.
                    if rowTrim.hasPrefix("#") || rowTrim.hasPrefix("```") || rowTrim.hasPrefix("~~~") { break }
                    if bodyRows < MarkdownSafetyLimits.maxTableRows {
                        output.append(rowLine)
                        bodyRows += 1
                    } else {
                        droppedRows += 1
                    }
                    i += 1
                }
                if droppedRows > 0 {
                    let token = "\(activeSentinelPrefix())TTRUNC_\(tableTruncations.count)\(sentinelSuffix)"
                    tableTruncations[token] = droppedRows
                    output.append("")
                    output.append(tableIndent + token)
                    if i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).isEmpty {
                        output.append("")
                    }
                }
                continue
            }

            let trimmedFull = line.trimmingCharacters(in: .whitespaces)

            // Preserve standalone linked images [![alt](img)](link) which Foundation drops imageURL for.
            if indent <= 3, trimmedFull.hasPrefix("[!["),
               let regex = linkedImageRegex,
               let match = regex.firstMatch(in: trimmedFull, range: NSRange(trimmedFull.startIndex..., in: trimmedFull)),
               let altRange = Range(match.range(at: 1), in: trimmedFull),
               let imgRange = Range(match.range(at: 2), in: trimmedFull),
               let linkRange = Range(match.range(at: 3), in: trimmedFull) {
                let alt = String(trimmedFull[altRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rawImg = String(trimmedFull[imgRange])
                let rawLink = String(trimmedFull[linkRange])
                let token = "\(activeSentinelPrefix())LIMG_\(linkedImages.count)\(sentinelSuffix)"
                linkedImages[token] = MarkdownImageInfo(
                    alt: alt,
                    url: URL(string: rawImg),
                    rawURL: rawImg,
                    linkURL: ClickURL.url(from: rawLink)
                )
                output.append(token)
                i += 1
                continue
            }

            // Safeguard horizontal rules on older iOS 15–17 Foundation builds where `.thematicBreak` is omitted.
            if !foundationEmitsThematicBreak, indent <= 3, isThematicBreakLine(trimmedFull) {
                // Make sure this isn't a Setext H2 underline right after a paragraph line.
                let prevNonEmpty = output.last.map { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? false
                if !prevNonEmpty || !trimmedFull.allSatisfy({ $0 == "-" || $0 == " " }) {
                    let token = thematicBreakSentinel ?? "\(activeSentinelPrefix())HR\(sentinelSuffix)"
                    thematicBreakSentinel = token
                    output.append(token)
                    i += 1
                    continue
                }
            }

            output.append(line)
            i += 1
        }

        return PreparedSource(
            text: output.joined(separator: "\n"),
            linkedImages: linkedImages,
            thematicBreakSentinel: thematicBreakSentinel,
            tableTruncations: tableTruncations
        )
    }

    private static func isThematicBreakLine(_ trimmed: String) -> Bool {
        let stripped = trimmed.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first else { return false }
        guard first == "-" || first == "*" || first == "_" else { return false }
        return stripped.allSatisfy { $0 == first }
    }

    private static func leadingIndentColumns(_ line: String) -> Int {
        var cols = 0
        for ch in line {
            if ch == " " {
                cols += 1
            } else if ch == "\t" {
                cols += 4 - (cols % 4)
            } else {
                break
            }
        }
        return cols
    }

    private static func tableCellCount(_ trimmedLine: String) -> Int {
        var s = trimmedLine[...]
        if s.first == "|" { s = s.dropFirst() }
        if s.last == "|" {
            let beforeLast = s.dropLast()
            var backslashes = 0
            for ch in beforeLast.reversed() {
                if ch == "\\" { backslashes += 1 } else { break }
            }
            if backslashes % 2 == 0 {
                s = beforeLast
            }
        }
        var count = 1
        var escaped = false
        for ch in s {
            if escaped {
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == "|" {
                count += 1
            }
        }
        return count
    }

    private static func isTableHeaderPair(_ headerLine: String, _ delimiterLine: String) -> Bool {
        // CommonMark indented code blocks (>=4 columns) are never GFM tables.
        guard leadingIndentColumns(headerLine) <= 3, leadingIndentColumns(delimiterLine) <= 3 else {
            return false
        }
        let h = headerLine.trimmingCharacters(in: .whitespaces)
        let d = delimiterLine.trimmingCharacters(in: .whitespaces)
        guard h.contains("|"), d.contains("-") else { return false }
        // Delimiter row consists solely of pipes, colons, hyphens, and whitespace, with valid cells.
        guard d.allSatisfy({ $0 == "|" || $0 == ":" || $0 == "-" || $0 == " " || $0 == "\t" }) else { return false }
        var delimInner = d[...]
        if delimInner.first == "|" { delimInner = delimInner.dropFirst() }
        if delimInner.last == "|" { delimInner = delimInner.dropLast() }
        guard !delimInner.isEmpty else { return false }
        let parts = delimInner.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard !parts.isEmpty, parts.allSatisfy({ cell in
            cell.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil
        }) else { return false }
        return tableCellCount(h) == parts.count
    }

    private static func truncateUTF8IfNeeded(_ source: String, maxBytes: Int) -> String {
        guard source.utf8.count > maxBytes else { return source }
        var byteCount = 0
        var endIndex = source.startIndex
        for idx in source.indices {
            let charBytes = source[idx].utf8.count
            if byteCount + charBytes > maxBytes { break }
            byteCount += charBytes
            endIndex = source.index(after: idx)
        }
        return String(source[..<endIndex])
    }

    // MARK: - PresentationIntent tree builder

    private struct RunSlice {
        let range: Range<AttributedString.Index>
        /// Outermost-to-innermost PresentationIntent components.
        let path: [PresentationIntent.IntentType]
        let imageURL: URL?
        let link: URL?
    }

    private static func buildBlocks(
        from runs: [RunSlice],
        source: AttributedString,
        depth: Int,
        linkedImages: [String: MarkdownImageInfo],
        thematicBreakSentinel: String?,
        tableTruncations: [String: Int]
    ) -> [MarkdownBlock] {
        var result: [MarkdownBlock] = []
        var index = 0

        func appendParagraphOrSentinel(_ segs: [MarkdownInlineSegment]) {
            if !tableTruncations.isEmpty, segs.count == 1, case .text(let attr) = segs[0] {
                let raw = String(attr.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if let dropped = tableTruncations[raw] {
                    if case .table(var table)? = result.last {
                        table.truncatedRowCount += dropped
                        result[result.count - 1] = .table(table)
                    }
                    return
                }
            }
            result.append(paragraphOrSentinel(segs, linkedImages: linkedImages, thematicBreakSentinel: thematicBreakSentinel))
        }

        while index < runs.count {
            let current = runs[index]
            guard depth < current.path.count else {
                var end = index + 1
                while end < runs.count, depth >= runs[end].path.count { end += 1 }
                let segs = inlineSegments(from: Array(runs[index..<end]), source: source)
                if !segs.isEmpty {
                    appendParagraphOrSentinel(segs)
                }
                index = end
                continue
            }

            let component = current.path[depth]
            var end = index + 1
            while end < runs.count,
                  depth < runs[end].path.count,
                  runs[end].path[depth].identity == component.identity {
                end += 1
            }
            let group = Array(runs[index..<end])
            index = end

            switch component.kind {
            case .header(let level):
                let segs = inlineSegments(from: group, source: source)
                if !segs.isEmpty {
                    result.append(.heading(level: max(1, min(6, level)), segments: segs))
                }

            case .paragraph:
                let segs = inlineSegments(from: group, source: source)
                if !segs.isEmpty {
                    appendParagraphOrSentinel(segs)
                }

            case .thematicBreak:
                result.append(.thematicBreak)

            case .codeBlock(let languageHint):
                var raw = group.map { String(source[$0.range].characters) }.joined()
                if raw.hasSuffix("\n") { raw.removeLast() }
                if raw.count > MarkdownSafetyLimits.maxCodeCharacters {
                    raw = String(raw.prefix(MarkdownSafetyLimits.maxCodeCharacters)) + "\n…"
                }
                let lang = languageHint?.trimmingCharacters(in: .whitespacesAndNewlines)
                result.append(.codeBlock(language: (lang?.isEmpty == false) ? lang : nil, code: raw))

            case .blockQuote:
                let inner = buildBlocks(
                    from: group,
                    source: source,
                    depth: depth + 1,
                    linkedImages: linkedImages,
                    thematicBreakSentinel: thematicBreakSentinel,
                    tableTruncations: tableTruncations
                )
                guard !inner.isEmpty else { continue }
                if depth >= MarkdownSafetyLimits.maxNestingDepth {
                    result.append(contentsOf: inner)
                } else {
                    result.append(.blockQuote(inner))
                }

            case .unorderedList:
                let items = buildListItems(
                    from: group,
                    source: source,
                    depth: depth + 1,
                    isUnordered: true,
                    linkedImages: linkedImages,
                    thematicBreakSentinel: thematicBreakSentinel,
                    tableTruncations: tableTruncations
                )
                if !items.isEmpty {
                    if depth >= MarkdownSafetyLimits.maxNestingDepth {
                        result.append(contentsOf: items.flatMap(\.blocks))
                    } else {
                        result.append(.unorderedList(items))
                    }
                }

            case .orderedList:
                let items = buildListItems(
                    from: group,
                    source: source,
                    depth: depth + 1,
                    isUnordered: false,
                    linkedImages: linkedImages,
                    thematicBreakSentinel: thematicBreakSentinel,
                    tableTruncations: tableTruncations
                )
                if !items.isEmpty {
                    if depth >= MarkdownSafetyLimits.maxNestingDepth {
                        result.append(contentsOf: items.flatMap(\.blocks))
                    } else {
                        let start = items.first?.ordinal ?? 1
                        result.append(.orderedList(start: start, items: items))
                    }
                }

            case .table(let columns):
                result.append(.table(buildTable(columns: columns, runs: group, source: source, depth: depth + 1, preDroppedRows: 0)))

            default:
                let maxDepth = group.map(\.path.count).max() ?? 0
                if depth + 1 < maxDepth {
                    result.append(contentsOf: buildBlocks(
                        from: group,
                        source: source,
                        depth: depth + 1,
                        linkedImages: linkedImages,
                        thematicBreakSentinel: thematicBreakSentinel,
                        tableTruncations: tableTruncations
                    ))
                } else {
                    let segs = inlineSegments(from: group, source: source)
                    if !segs.isEmpty {
                        appendParagraphOrSentinel(segs)
                    }
                }
            }
        }
        return result
    }

    private static func buildListItems(
        from runs: [RunSlice],
        source: AttributedString,
        depth: Int,
        isUnordered: Bool,
        linkedImages: [String: MarkdownImageInfo],
        thematicBreakSentinel: String?,
        tableTruncations: [String: Int]
    ) -> [MarkdownListItem] {
        var items: [MarkdownListItem] = []
        var index = 0
        while index < runs.count {
            guard depth < runs[index].path.count else { index += 1; continue }
            let comp = runs[index].path[depth]
            var end = index + 1
            while end < runs.count,
                  depth < runs[end].path.count,
                  runs[end].path[depth].identity == comp.identity {
                end += 1
            }
            let group = Array(runs[index..<end])
            index = end

            let ordinal: Int
            if case .listItem(let ord) = comp.kind {
                ordinal = ord
            } else {
                ordinal = items.count + 1
            }

            var childBlocks = buildBlocks(
                from: group,
                source: source,
                depth: depth + 1,
                linkedImages: linkedImages,
                thematicBreakSentinel: thematicBreakSentinel,
                tableTruncations: tableTruncations
            )
            var checkbox: Bool? = nil
            if isUnordered, let first = childBlocks.first,
               case .paragraph(var segs) = first,
               case .text(var attr) = segs.first {
                let raw = String(attr.characters)
                if raw.hasPrefix("[x] ") || raw.hasPrefix("[X] ") {
                    checkbox = true
                    let dropEnd = attr.index(attr.startIndex, offsetByCharacters: 4)
                    attr.removeSubrange(attr.startIndex..<dropEnd)
                    segs[0] = .text(attr)
                    childBlocks[0] = .paragraph(segments: segs)
                } else if raw.hasPrefix("[ ] ") {
                    checkbox = false
                    let dropEnd = attr.index(attr.startIndex, offsetByCharacters: 4)
                    attr.removeSubrange(attr.startIndex..<dropEnd)
                    segs[0] = .text(attr)
                    childBlocks[0] = .paragraph(segments: segs)
                }
            }
            items.append(MarkdownListItem(ordinal: ordinal, checkbox: checkbox, blocks: childBlocks))
        }
        return items
    }

    private static func buildTable(
        columns: [PresentationIntent.TableColumn],
        runs: [RunSlice],
        source: AttributedString,
        depth: Int,
        preDroppedRows: Int
    ) -> MarkdownTableData {
        let alignments: [MarkdownColumnAlignment] = columns.map { col in
            switch col.alignment {
            case .left: return .left
            case .center: return .center
            case .right: return .right
            @unknown default: return .left
            }
        }
        let colCount = max(1, alignments.count)
        var headers: [[MarkdownInlineSegment]] = Array(repeating: [], count: colCount)
        var rows: [[[MarkdownInlineSegment]]] = []
        var postDropped = 0

        var index = 0
        while index < runs.count {
            guard depth < runs[index].path.count else { index += 1; continue }
            let rowComp = runs[index].path[depth]
            var end = index + 1
            while end < runs.count,
                  depth < runs[end].path.count,
                  runs[end].path[depth].identity == rowComp.identity {
                end += 1
            }
            let rowRuns = Array(runs[index..<end])
            index = end

            let isHeader: Bool
            if case .tableHeaderRow = rowComp.kind {
                isHeader = true
            } else {
                isHeader = false
            }

            if !isHeader && rows.count >= MarkdownSafetyLimits.maxTableRows {
                postDropped += 1
                continue
            }

            var cells: [[MarkdownInlineSegment]] = Array(repeating: [], count: colCount)
            var cIdx = 0
            let cellDepth = depth + 1
            while cIdx < rowRuns.count {
                guard cellDepth < rowRuns[cIdx].path.count else { cIdx += 1; continue }
                let cellComp = rowRuns[cIdx].path[cellDepth]
                var cEnd = cIdx + 1
                while cEnd < rowRuns.count,
                      cellDepth < rowRuns[cEnd].path.count,
                      rowRuns[cEnd].path[cellDepth].identity == cellComp.identity {
                    cEnd += 1
                }
                let cellGroup = Array(rowRuns[cIdx..<cEnd])
                cIdx = cEnd
                if case .tableCell(let columnIndex) = cellComp.kind, columnIndex >= 0, columnIndex < colCount {
                    cells[columnIndex] = inlineSegments(from: cellGroup, source: source)
                }
            }

            if isHeader {
                headers = cells
            } else {
                rows.append(cells)
            }
        }

        return MarkdownTableData(
            alignments: alignments,
            headers: headers,
            rows: rows,
            truncatedRowCount: preDroppedRows + postDropped
        )
    }

    private static func paragraphOrSentinel(
        _ segments: [MarkdownInlineSegment],
        linkedImages: [String: MarkdownImageInfo],
        thematicBreakSentinel: String?
    ) -> MarkdownBlock {
        if segments.count == 1 {
            if case .image(let info) = segments[0] {
                return .image(info)
            }
            if case .text(let attr) = segments[0],
               thematicBreakSentinel != nil || !linkedImages.isEmpty {
                let raw = String(attr.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                if let hr = thematicBreakSentinel, raw == hr {
                    return .thematicBreak
                }
                if let linked = linkedImages[raw] {
                    return .image(linked)
                }
            }
        }
        return .paragraph(segments: segments)
    }

    // MARK: - Inline segments + bare URL detection

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let longHttpRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>"`“”]+"#, options: .caseInsensitive)

    private static func inlineSegments(from runs: [RunSlice], source: AttributedString) -> [MarkdownInlineSegment] {
        var segments: [MarkdownInlineSegment] = []
        var textBuffer = AttributedString()
        var pendingRange: Range<AttributedString.Index>? = nil

        func flushText() {
            if let range = pendingRange {
                if textBuffer.characters.isEmpty {
                    textBuffer = AttributedString(source[range])
                } else {
                    textBuffer.append(source[range])
                }
                pendingRange = nil
            }
            guard !textBuffer.characters.isEmpty else { return }
            linkifyBareURLs(in: &textBuffer)
            segments.append(.text(textBuffer))
            textBuffer = AttributedString()
        }

        for run in runs {
            if let imageURL = run.imageURL {
                flushText()
                let alt = String(source[run.range].characters)
                    .replacingOccurrences(of: "\u{FFFC}", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                segments.append(.image(MarkdownImageInfo(
                    alt: alt,
                    url: imageURL,
                    rawURL: imageURL.absoluteString,
                    linkURL: run.link
                )))
            } else if let current = pendingRange, current.upperBound == run.range.lowerBound {
                pendingRange = current.lowerBound..<run.range.upperBound
            } else {
                if let current = pendingRange {
                    if textBuffer.characters.isEmpty {
                        textBuffer = AttributedString(source[current])
                    } else {
                        textBuffer.append(source[current])
                    }
                }
                pendingRange = run.range
            }
        }
        flushText()
        return segments
    }

    private static func linkifyBareURLs(in attributed: inout AttributedString) {
        guard let detector = linkDetector else { return }
        // Fast skip: if no contiguous unlinked non-code span has >= 4 characters, no ClickURL can match.
        var contiguousUnlinked = 0
        var hasUnlinkedCandidate = false
        for run in attributed.runs {
            if run.link == nil && run.inlinePresentationIntent?.contains(.code) != true {
                for _ in attributed.characters[run.range] {
                    contiguousUnlinked += 1
                    if contiguousUnlinked >= 4 {
                        hasUnlinkedCandidate = true
                        break
                    }
                }
                if hasUnlinkedCandidate { break }
            } else {
                contiguousUnlinked = 0
            }
        }
        guard hasUnlinkedCandidate else { return }

        let text = String(attributed.characters)
        guard !text.isEmpty else { return }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var links = detector.matches(in: text, range: full).compactMap { match in
            match.url.map { (range: match.range, url: $0) }
        }
        guard !links.isEmpty else { return }
        if ns.length > 512 {
            var byLocation: [Int: (range: NSRange, url: URL)]? = nil
            var extensions: [(range: NSRange, url: URL)] = []
            longHttpRegex?.enumerateMatches(in: text, range: full) { match, _, _ in
                guard let match, match.range.length > 512 else { return }
                let lookup = byLocation ?? {
                    var map: [Int: (range: NSRange, url: URL)] = [:]
                    map.reserveCapacity(links.count)
                    for item in links where map[item.range.location] == nil {
                        map[item.range.location] = item
                    }
                    byLocation = map
                    return map
                }()
                guard let prefix = lookup[match.range.location],
                      match.range.length > prefix.range.length else { return }
                var candidate = ns.substring(with: match.range)
                let pairs: [Character: Character] = [")": "(", "]": "[", "}": "{"]
                var counts: [Character: Int] = [:]
                for ch in candidate where "()[]{}".contains(ch) { counts[ch, default: 0] += 1 }
                while let last = candidate.last {
                    if ".,;:!?'’".contains(last) { candidate.removeLast(); continue }
                    guard let opening = pairs[last], counts[last, default: 0] > counts[opening, default: 0] else { break }
                    counts[last, default: 0] -= 1
                    candidate.removeLast()
                }
                let range = NSRange(location: match.range.location, length: candidate.utf16.count)
                guard range.length > prefix.range.length, let url = URL(string: candidate),
                      let host = url.host, !host.isEmpty, host == prefix.url.host else { return }
                extensions.append((range: range, url: url))
            }
            if !extensions.isEmpty {
                var merged: [(range: NSRange, url: URL)] = []
                merged.reserveCapacity(links.count)
                var extIdx = 0
                for item in links {
                    while extIdx < extensions.count,
                          NSMaxRange(extensions[extIdx].range) <= item.range.location {
                        merged.append(extensions[extIdx])
                        extIdx += 1
                    }
                    if extIdx < extensions.count,
                       NSIntersectionRange(item.range, extensions[extIdx].range).length > 0 {
                        continue
                    }
                    merged.append(item)
                }
                while extIdx < extensions.count {
                    merged.append(extensions[extIdx])
                    extIdx += 1
                }
                links = merged
            }
        }

        // Advance UTF-16, Character, and AttributedString cursors monotonically so linkification is linear.
        var utf16Offset = 0
        var utf16Index = text.utf16.startIndex
        var charIndex = text.startIndex
        var attrIndex = attributed.startIndex

        for match in links {
            let deltaStart = match.range.location - utf16Offset
            guard deltaStart >= 0, match.range.length > 0 else { continue }
            let lowerUTF16 = text.utf16.index(utf16Index, offsetBy: deltaStart)
            let upperUTF16 = text.utf16.index(lowerUTF16, offsetBy: match.range.length)
            utf16Offset = match.range.location + match.range.length
            utf16Index = upperUTF16

            guard let lowerStr = lowerUTF16.samePosition(in: text),
                  let upperStr = upperUTF16.samePosition(in: text),
                  lowerStr >= charIndex else { continue }
            let gapChars = text.distance(from: charIndex, to: lowerStr)
            let lowerAttr = attributed.index(attrIndex, offsetByCharacters: gapChars)
            let matchChars = text.distance(from: lowerStr, to: upperStr)
            let upperAttr = attributed.index(lowerAttr, offsetByCharacters: matchChars)
            charIndex = upperStr
            attrIndex = upperAttr

            let attrRange = lowerAttr..<upperAttr
            guard attributed[attrRange].runs.allSatisfy({
                $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true
            }), let safe = ClickURL.url(from: match.url.absoluteString) else { continue }
            attributed[attrRange].link = safe
        }
    }

    // MARK: - Plain-text flattening

    private static func renderPlainBlocks(_ blocks: [MarkdownBlock]) -> [String] {
        var lines: [String] = []
        for block in blocks {
            switch block {
            case .heading(_, let segments), .paragraph(let segments):
                let text = segments.map(\.plainText).joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { lines.append(text) }

            case .thematicBreak:
                break

            case .codeBlock(_, let code):
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { lines.append(trimmed) }

            case .blockQuote(let inner):
                lines.append(contentsOf: renderPlainBlocks(inner))

            case .unorderedList(let items):
                for item in items {
                    let prefix = item.checkbox.map { $0 ? "☑ " : "☐ " } ?? "• "
                    let inner = renderPlainBlocks(item.blocks)
                    if let first = inner.first {
                        lines.append(prefix + first)
                        lines.append(contentsOf: inner.dropFirst())
                    }
                }

            case .orderedList(_, let items):
                for item in items {
                    let inner = renderPlainBlocks(item.blocks)
                    if let first = inner.first {
                        lines.append("\(item.ordinal). \(first)")
                        lines.append(contentsOf: inner.dropFirst())
                    }
                }

            case .table(let table):
                let headerText = table.headers
                    .map { $0.map(\.plainText).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .joined(separator: " · ")
                if !headerText.isEmpty { lines.append(headerText) }
                for row in table.rows.prefix(5) {
                    let rowText = row
                        .map { $0.map(\.plainText).joined().trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: " · ")
                    if !rowText.isEmpty { lines.append(rowText) }
                }

            case .image(let info):
                let text = !info.alt.isEmpty ? info.alt : info.displayHost
                if !text.isEmpty { lines.append(text) }
            }
        }
        return lines
    }

    // MARK: - Compact card AttributedString

    private static func appendCardBlocks(_ blocks: [MarkdownBlock], to out: inout AttributedString, quoteDepth: Int) {
        for block in blocks {
            switch block {
            case .heading(_, let segments):
                appendCardLineBreakIfNeeded(to: &out)
                var line = cardInlineAttributed(segments)
                for run in line.runs {
                    var intent = run.inlinePresentationIntent ?? []
                    intent.insert(.stronglyEmphasized)
                    line[run.range].inlinePresentationIntent = intent
                }
                appendQuotedPrefix(quoteDepth, to: &out)
                out.append(line)

            case .paragraph(let segments):
                appendCardLineBreakIfNeeded(to: &out)
                appendQuotedPrefix(quoteDepth, to: &out)
                out.append(cardInlineAttributed(segments))

            case .thematicBreak:
                break

            case .codeBlock(_, let code):
                let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                appendCardLineBreakIfNeeded(to: &out)
                appendQuotedPrefix(quoteDepth, to: &out)
                var codeAttr = AttributedString(trimmed)
                codeAttr.inlinePresentationIntent = .code
                out.append(codeAttr)

            case .blockQuote(let inner):
                appendCardBlocks(inner, to: &out, quoteDepth: min(quoteDepth + 1, 3))

            case .unorderedList(let items):
                for item in items {
                    let marker = item.checkbox.map { $0 ? "☑ " : "☐ " } ?? "• "
                    appendCardListItem(item, marker: marker, to: &out, quoteDepth: quoteDepth)
                }

            case .orderedList(_, let items):
                for item in items {
                    appendCardListItem(item, marker: "\(item.ordinal). ", to: &out, quoteDepth: quoteDepth)
                }

            case .table(let table):
                for row in ([table.headers] + Array(table.rows.prefix(4))) {
                    let nonEmpty = row.map { cardInlineAttributed($0) }.filter { !$0.characters.isEmpty }
                    guard !nonEmpty.isEmpty else { continue }
                    appendCardLineBreakIfNeeded(to: &out)
                    appendQuotedPrefix(quoteDepth, to: &out)
                    for (idx, cell) in nonEmpty.enumerated() {
                        if idx > 0 { out.append(AttributedString(" · ")) }
                        out.append(cell)
                    }
                }

            case .image(let info):
                appendCardLineBreakIfNeeded(to: &out)
                appendQuotedPrefix(quoteDepth, to: &out)
                out.append(cardImagePlaceholder(info))
            }
        }
    }

    private static func appendCardListItem(
        _ item: MarkdownListItem,
        marker: String,
        to out: inout AttributedString,
        quoteDepth: Int
    ) {
        for (idx, block) in item.blocks.enumerated() {
            if idx == 0, case .paragraph(let segments) = block {
                appendCardLineBreakIfNeeded(to: &out)
                appendQuotedPrefix(quoteDepth, to: &out)
                out.append(AttributedString(marker))
                out.append(cardInlineAttributed(segments))
            } else {
                appendCardBlocks([block], to: &out, quoteDepth: quoteDepth)
            }
        }
    }

    private static func appendCardLineBreakIfNeeded(to out: inout AttributedString) {
        if !out.characters.isEmpty {
            out.append(AttributedString("\n"))
        }
    }

    private static func appendQuotedPrefix(_ depth: Int, to out: inout AttributedString) {
        guard depth > 0 else { return }
        out.append(AttributedString(String(repeating: "│ ", count: depth)))
    }

    private static func cardInlineAttributed(_ segments: [MarkdownInlineSegment]) -> AttributedString {
        var result = AttributedString()
        for seg in segments {
            switch seg {
            case .text(let attr):
                result.append(attr)
            case .image(let info):
                if !result.characters.isEmpty { result.append(AttributedString(" ")) }
                result.append(cardImagePlaceholder(info))
            }
        }
        return result
    }

    private static func cardImagePlaceholder(_ info: MarkdownImageInfo) -> AttributedString {
        let label = !info.alt.isEmpty ? info.alt : info.displayHost
        var attr = AttributedString("[\(label)]")
        attr.inlinePresentationIntent = .emphasized
        return attr
    }
}
