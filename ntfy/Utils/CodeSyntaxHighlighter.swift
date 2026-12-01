// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CryptoKit
import Foundation
import Highlightr
import SwiftUI
import UIKit

/// Off-main-thread, cached syntax highlighter for Markdown fenced code blocks (#94).
///
/// Linked into the main app target only — never the Notification Service Extension (banners stay
/// plain text). Uses Highlightr 2.3.0 (highlight.js 11.11.1 in JavaScriptCore) on a dedicated
/// serial background queue, plus a fast pure-Swift highlighter for unified diffs (`diff`/`patch`)
/// so added and removed lines keep high contrast in both light and dark appearances.
final class CodeSyntaxHighlighter: @unchecked Sendable {
    static let shared = CodeSyntaxHighlighter()

    /// Highlightr theme names matched to iOS light and dark `secondarySystemBackground` cards.
    /// Uses `atom-one-dark` (not `github-dark`, whose CSS comment + compound selector causes
    /// Highlightr's CSS parser to drop `.hljs-keyword` rules).
    static let lightThemeName = "xcode"
    static let darkThemeName = "atom-one-dark"

    /// Maximum characters highlighted via highlight.js (matches `MarkdownSafetyLimits.maxCodeCharacters`).
    static let maxHighlightedCharacters = MarkdownSafetyLimits.maxCodeCharacters

    /// Maximum bytes checked with `JSONSerialization` when auto-detecting language-less JSON blocks.
    private static let maxAutoDetectJSONBytes = 16_384

    /// Common fence-tag aliases mapped to highlight.js canonical language identifiers.
    private static let languageAliases: [String: String] = [
        "py": "python",
        "python3": "python",
        "js": "javascript",
        "jsx": "javascript",
        "mjs": "javascript",
        "cjs": "javascript",
        "ts": "typescript",
        "tsx": "typescript",
        "sh": "bash",
        "zsh": "bash",
        "shell": "bash",
        "shellscript": "bash",
        "console": "shell",
        "terminal": "shell",
        "yml": "yaml",
        "html": "xml",
        "htm": "xml",
        "xhtml": "xml",
        "svg": "xml",
        "plist": "xml",
        "rs": "rust",
        "rb": "ruby",
        "golang": "go",
        "c++": "cpp",
        "cc": "cpp",
        "cxx": "cpp",
        "hpp": "cpp",
        "hh": "cpp",
        "h": "c",
        "cs": "csharp",
        "c#": "csharp",
        "objc": "objectivec",
        "objective-c": "objectivec",
        "mm": "objectivec",
        "kt": "kotlin",
        "kts": "kotlin",
        "md": "markdown",
        "mkd": "markdown",
        "docker": "dockerfile",
        "toml": "ini",
        "conf": "ini",
        "cfg": "ini",
        "ps1": "powershell",
        "pwsh": "powershell",
        "patch": "diff",
        "udiff": "diff",
        "jsonc": "json",
        "json5": "json",
        "tf": "hcl",
        "psql": "sql",
        "postgres": "sql",
        "postgresql": "sql",
        "mysql": "sql",
        "sqlite": "sql",
        "graphql": "graphql",
        "gql": "graphql",
        "proto": "protobuf",
        "make": "makefile",
        "mk": "makefile",
        "ex": "elixir",
        "exs": "elixir",
        "erl": "erlang",
        "hs": "haskell",
        "pl": "perl",
        "pm": "perl",
        "fs": "fsharp",
        "f#": "fsharp",
        "jl": "julia",
        "tex": "latex",
    ]

    /// Explicit plain-text fence tags that should never be syntax-coloured.
    private static let plainLanguageTags: Set<String> = [
        "text", "txt", "plain", "plaintext", "none", "raw", "nohighlight", "log", "output",
    ]

    private final class CachedEntry: NSObject {
        let attributed: AttributedString
        init(_ attributed: AttributedString) { self.attributed = attributed }
    }

    private let cache: NSCache<NSString, CachedEntry> = {
        let c = NSCache<NSString, CachedEntry>()
        c.countLimit = 256
        c.totalCostLimit = 8 * 1024 * 1024
        return c
    }()

    /// All JSContext work is serialized on this background queue so scrolling never blocks the main thread.
    private let workerQueue = DispatchQueue(
        label: "app.ntf-ai.code-syntax-highlighter",
        qos: .userInitiated
    )

    // Accessed only on `workerQueue`. A single Highlightr/JSContext instance is shared across light
    // and dark themes (switching only the ~2 KB CSS theme on appearance changes) to halve JS heap use.
    private var engine: Highlightr?
    private var activeThemeName: String?
    private var supportedLanguagesCache: Set<String>?
    private var baseRGBByTheme: [String: (CGFloat, CGFloat, CGFloat)] = [:]

    init() {}

    /// Normalizes a Markdown fence info string (e.g. `"python title=foo.py"` -> `"python"`, `"py"` -> `"python"`).
    /// Returns `nil` for empty or explicitly plain tags (`text`, `plain`, `plaintext`, etc.).
    static func normalizedLanguageTag(_ rawLanguage: String?) -> String? {
        guard let rawLanguage else { return nil }
        let trimmed = rawLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // CommonMark info strings may carry trailing metadata after whitespace (e.g. `swift linenos`).
        let token = trimmed
            .split(whereSeparator: { $0.isWhitespace || $0 == "," || $0 == "{" })
            .first
            .map { String($0).lowercased() } ?? ""
        guard !token.isEmpty, !plainLanguageTags.contains(token) else { return nil }
        return languageAliases[token] ?? token
    }

    /// Cheap, high-precision detection for language-less fenced code blocks:
    /// - Unified diffs (`diff --git`, or `---`/`+++` with `@@` hunk headers)
    /// - Shebang lines (`#!/usr/bin/env python3`, `#!/bin/bash`, etc.)
    /// - Valid JSON objects/arrays up to 16 KB
    /// Everything else without a fence language stays plain monospace to avoid slow or wrong guesses.
    static func cheapLanguageGuess(for code: String) -> String? {
        guard !code.isEmpty else { return nil }

        // 1. Unified diff / git patch
        let lines = code.prefix(4096).components(separatedBy: "\n")
        if let first = lines.first {
            if first.hasPrefix("diff --git ") {
                return "diff"
            }
            if first.hasPrefix("#!") {
                let shebang = first.lowercased()
                if shebang.contains("python") { return "python" }
                if shebang.contains("bash") || shebang.contains("/sh") || shebang.contains("zsh") { return "bash" }
                if shebang.contains("node") || shebang.contains("deno") || shebang.contains("bun") { return "javascript" }
                if shebang.contains("swift") { return "swift" }
                if shebang.contains("ruby") { return "ruby" }
                if shebang.contains("perl") { return "perl" }
            }
        }
        var hasFileHeader = false
        var hasHunkHeader = false
        for line in lines.prefix(32) {
            if line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                hasFileHeader = true
            } else if line.hasPrefix("@@ ") && line.contains(" @@") {
                hasHunkHeader = true
            }
            if hasFileHeader && hasHunkHeader {
                return "diff"
            }
        }

        // 2. Valid JSON object or array (bounded size so parsing stays sub-millisecond).
        if code.utf8.count <= maxAutoDetectJSONBytes {
            let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
            if (trimmed.hasPrefix("{") && trimmed.hasSuffix("}"))
                || (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")),
               let data = trimmed.data(using: .utf8),
               (try? JSONSerialization.jsonObject(with: data)) != nil {
                return "json"
            }
        }

        return nil
    }

    /// Synchronous O(1) cache lookup so already-highlighted blocks render with zero flicker on scroll.
    func cachedHighlight(code: String, language: String?, colorScheme: ColorScheme) -> AttributedString? {
        guard !code.isEmpty else { return AttributedString() }
        let key = cacheKey(code: code, language: language, isDark: colorScheme == .dark)
        return cache.object(forKey: key)?.attributed
    }

    /// Highlights `code` off the main thread and caches the result.
    /// Returns `nil` when the language is unknown, explicitly plain, or no reliable detection applies
    /// (callers render plain monospaced text).
    func highlight(code: String, language: String?, colorScheme: ColorScheme) async -> AttributedString? {
        guard !code.isEmpty else { return AttributedString() }
        let isDark = (colorScheme == .dark)
        let key = cacheKey(code: code, language: language, isDark: isDark)
        if let hit = cache.object(forKey: key) {
            return hit.attributed
        }

        // Determine target language: explicit fence tag wins; if an explicit tag is present and
        // unknown, stay plain (never fall back to highlightAuto). Only guess when language is nil.
        let explicitTag = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved: String?
        let isExplicit: Bool
        if let explicitTag, !explicitTag.isEmpty {
            resolved = Self.normalizedLanguageTag(explicitTag)
            isExplicit = true
        } else {
            resolved = Self.cheapLanguageGuess(for: code)
            isExplicit = false
        }

        guard let targetLang = resolved else {
            return nil
        }

        if targetLang == "diff" {
            let diffAttr = await withCheckedContinuation { continuation in
                workerQueue.async {
                    let result = Self.highlightDiff(code, isDark: isDark)
                    continuation.resume(returning: result)
                }
            }
            cache.setObject(CachedEntry(diffAttr), forKey: key, cost: code.utf8.count * 2)
            return diffAttr
        }

        // Guard against excessively large code blocks beyond the Markdown 64 KB limit.
        guard code.count <= Self.maxHighlightedCharacters else {
            return nil
        }

        let highlighted: AttributedString? = await withCheckedContinuation { continuation in
            workerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                let result = self.highlightOnWorker(
                    code: code,
                    language: targetLang,
                    isExplicitLanguage: isExplicit,
                    isDark: isDark
                )
                continuation.resume(returning: result)
            }
        }

        if let highlighted {
            cache.setObject(CachedEntry(highlighted), forKey: key, cost: code.utf8.count * 2)
        }
        return highlighted
    }

    /// Clears the in-memory highlight cache (primarily for benchmarks and tests).
    func clearCache() {
        cache.removeAllObjects()
    }

    // MARK: - Worker implementation (runs strictly on `workerQueue`)

    private func ensureEngine(isDark: Bool) -> (Highlightr, (CGFloat, CGFloat, CGFloat)?)? {
        let desiredTheme = isDark ? Self.darkThemeName : Self.lightThemeName
        let instance: Highlightr
        if let existing = engine {
            instance = existing
        } else {
            guard let created = Highlightr() else { return nil }
            created.ignoreIllegals = true
            engine = created
            supportedLanguagesCache = Set(created.supportedLanguages().map { $0.lowercased() })
            instance = created
        }

        if activeThemeName != desiredTheme {
            instance.setTheme(to: desiredTheme)
            activeThemeName = desiredTheme
            if baseRGBByTheme[desiredTheme] == nil,
               let rgb = Self.extractBaseRGB(from: instance) {
                baseRGBByTheme[desiredTheme] = rgb
            }
        }
        return (instance, baseRGBByTheme[desiredTheme])
    }

    private static func extractBaseRGB(from engine: Highlightr) -> (CGFloat, CGFloat, CGFloat)? {
        guard let sample = engine.highlight(" ", as: "plaintext"),
              sample.length > 0,
              let color = sample.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor else {
            return nil
        }
        return rgbComponents(color)
    }

    private static func rgbComponents(_ color: UIColor) -> (CGFloat, CGFloat, CGFloat)? {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getRed(&r, green: &g, blue: &b, alpha: &a) else { return nil }
        return (r, g, b)
    }

    private static func isCloseColor(_ lhs: (CGFloat, CGFloat, CGFloat), _ rhs: (CGFloat, CGFloat, CGFloat)) -> Bool {
        abs(lhs.0 - rhs.0) < 0.02 && abs(lhs.1 - rhs.1) < 0.02 && abs(lhs.2 - rhs.2) < 0.02
    }

    private func highlightOnWorker(
        code: String,
        language: String,
        isExplicitLanguage: Bool,
        isDark: Bool
    ) -> AttributedString? {
        guard let (engine, baseRGB) = ensureEngine(isDark: isDark) else { return nil }
        let supported = supportedLanguagesCache ?? []
        // Crucial: Highlightr.highlight(_, as:) silently falls back to highlightAuto on unknown
        // languages. Gate explicitly against supportedLanguages so unknown tags always stay plain.
        guard supported.contains(language) else {
            return nil
        }
        // Highlightr's `plaintext` grammar emits no token colors.
        if language == "plaintext" {
            return nil
        }

        guard let nsAttr = engine.highlight(code, as: language, fastRender: true) else {
            return nil
        }
        // Invariant: highlighting must never alter, drop, or corrupt a single character of source code.
        guard nsAttr.string == code else {
            return nil
        }

        var output = AttributedString(code)
        var coloredRunCount = 0

        nsAttr.enumerateAttributes(
            in: NSRange(location: 0, length: nsAttr.length),
            options: []
        ) { attrs, nsRange, _ in
            guard let stringRange = Range(nsRange, in: code) else { return }
            guard let attrLower = AttributedString.Index(stringRange.lowerBound, within: output),
                  let attrUpper = AttributedString.Index(stringRange.upperBound, within: output),
                  attrLower < attrUpper else {
                return
            }
            let attrRange = attrLower..<attrUpper

            if let uiColor = attrs[.foregroundColor] as? UIColor {
                if let rgb = Self.rgbComponents(uiColor),
                   let base = baseRGB,
                   Self.isCloseColor(rgb, base) {
                    // Use system adaptive label for unstyled base tokens so contrast matches the app.
                    output[attrRange].foregroundColor = Color(.label)
                } else {
                    output[attrRange].foregroundColor = Color(uiColor)
                    coloredRunCount += 1
                }
            }
            if let font = attrs[.font] as? UIFont {
                let traits = font.fontDescriptor.symbolicTraits
                var intent = InlinePresentationIntent()
                if traits.contains(.traitBold) { intent.insert(.stronglyEmphasized) }
                if traits.contains(.traitItalic) { intent.insert(.emphasized) }
                if !intent.isEmpty {
                    output[attrRange].inlinePresentationIntent = intent
                }
            }
        }

        // If an auto-guessed block produced no colour runs at all, skip caching redundant plain text.
        if !isExplicitLanguage && coloredRunCount == 0 {
            return nil
        }
        return output
    }

    // MARK: - Dedicated Diff / Patch Highlighter (fast, accessible light & dark)

    /// High-contrast diff/patch highlighter that styles added (`+`), removed (`-`), hunk (`@@`),
    /// and file header (`diff --git`, `---`, `+++`, `index`) lines cleanly in light and dark modes.
    static func highlightDiff(_ code: String, isDark: Bool) -> AttributedString {
        let addedFG = isDark
            ? Color(red: 0.494, green: 0.906, blue: 0.529)    // #7EE787
            : Color(red: 0.067, green: 0.388, blue: 0.161)    // #116329
        let addedBG = isDark
            ? Color(red: 0.071, green: 0.227, blue: 0.125)    // #123A20
            : Color(red: 0.855, green: 0.984, blue: 0.882)    // #DAFBE1
        let removedFG = isDark
            ? Color(red: 1.000, green: 0.631, blue: 0.596)    // #FFA198
            : Color(red: 0.643, green: 0.055, blue: 0.149)    // #A40E26
        let removedBG = isDark
            ? Color(red: 0.290, green: 0.090, blue: 0.110)    // #4A171C
            : Color(red: 1.000, green: 0.922, blue: 0.914)    // #FFEBE9
        let hunkFG = isDark
            ? Color(red: 0.824, green: 0.659, blue: 1.000)    // #D2A8FF
            : Color(red: 0.400, green: 0.224, blue: 0.729)    // #6639BA
        let hunkBG = isDark
            ? Color(red: 0.169, green: 0.122, blue: 0.278)    // #2B1F47
            : Color(red: 0.945, green: 0.910, blue: 1.000)    // #F1E8FF
        let headerFG = isDark
            ? Color(red: 0.475, green: 0.753, blue: 1.000)    // #79C0FF
            : Color(red: 0.020, green: 0.314, blue: 0.682)    // #0550AE

        var output = AttributedString(code)
        var lineStart = code.startIndex

        while lineStart < code.endIndex {
            let newline = code[lineStart...].firstIndex(of: "\n")
            let contentEnd = newline ?? code.endIndex
            let line = code[lineStart..<contentEnd]

            if let attrLower = AttributedString.Index(lineStart, within: output),
               let attrUpper = AttributedString.Index(contentEnd, within: output),
               attrLower < attrUpper {
                let range = attrLower..<attrUpper
                if line.hasPrefix("diff --git ") || line.hasPrefix("index ")
                    || line.hasPrefix("--- ") || line.hasPrefix("+++ ")
                    || line.hasPrefix("new file mode") || line.hasPrefix("deleted file mode")
                    || line.hasPrefix("rename from ") || line.hasPrefix("rename to ") {
                    output[range].foregroundColor = headerFG
                    output[range].inlinePresentationIntent = .stronglyEmphasized
                } else if line.hasPrefix("@@") {
                    output[range].foregroundColor = hunkFG
                    output[range].backgroundColor = hunkBG
                } else if line.hasPrefix("+") {
                    output[range].foregroundColor = addedFG
                    output[range].backgroundColor = addedBG
                } else if line.hasPrefix("-") {
                    output[range].foregroundColor = removedFG
                    output[range].backgroundColor = removedBG
                } else {
                    output[range].foregroundColor = Color(.label)
                }
            }

            if let newline {
                lineStart = code.index(after: newline)
            } else {
                break
            }
        }

        return output
    }

    // MARK: - Cache key

    private func cacheKey(code: String, language: String?, isDark: Bool) -> NSString {
        let mode = isDark ? "D" : "L"
        let lang = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let digest = SHA256.hash(data: Data(code.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(mode)|\(lang)|\(code.utf8.count)|\(hex)" as NSString
    }
}
