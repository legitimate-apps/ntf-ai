// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import QuickLook
import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers
import UserNotifications
@testable import ntfy

/// Red→green and fixture-driven tests for full CommonMark + GFM Markdown rendering (#74),
/// Markdown attachment viewing (#92), and syntax-coloured code blocks (#94).
final class MarkdownRendererRedTests: XCTestCase {
    @MainActor
    func testMarkdownAttachmentOpensInAppViewerInsteadOfQuickLook() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-red-\(UUID().uuidString).md")
        try "# Nightly Report\n\nAll **checks** passed.\n".write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let host = UIHostingController(rootView: NotificationRowView.AttachmentPreviewView(url: tmp))
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let win = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
        win.frame = bounds
        win.windowLevel = .alert + 1
        win.rootViewController = host
        win.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.35))
        defer {
            win.isHidden = true
            win.rootViewController = nil
        }

        func containsQuickLook(_ vc: UIViewController) -> Bool {
            if vc is QLPreviewController { return true }
            if let presented = vc.presentedViewController, containsQuickLook(presented) { return true }
            return vc.children.contains(where: containsQuickLook)
        }

        XCTAssertFalse(
            containsQuickLook(host),
            "A .md attachment must open in the in-app Markdown viewer, not QLPreviewController"
        )
    }

    @MainActor
    func testFencedSwiftCodeBlockShowsSyntaxColoursInLightMode() {
        let source = """
        ```swift
        struct Greeter {
            let count = 42
            func greet(_ name: String) -> String {
                // Return greeting
                return "Hello, \\(name)!"
            }
        }
        ```
        """
        let view = MarkdownMessageView(source: source, onOpenURL: { _ in })
            .padding(16)
            .background(Color.white)
        let host = UIHostingController(rootView: view)
        host.overrideUserInterfaceStyle = .light

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 320)
        let win = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
        win.frame = bounds
        win.windowLevel = .alert + 1
        win.overrideUserInterfaceStyle = .light
        win.rootViewController = host
        win.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))
        defer {
            win.isHidden = true
            win.rootViewController = nil
        }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let image = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
            win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
        }
        guard let cg = image.cgImage,
              let data = cg.dataProvider?.data,
              let ptr = CFDataGetBytePtr(data) else {
            return XCTFail("Could not read rendered bitmap")
        }
        let bytesPerPixel = cg.bitsPerPixel / 8
        let totalPixels = cg.width * cg.height
        var chromaticPixels = 0
        for i in 0..<totalPixels {
            let offset = i * bytesPerPixel
            let r = Int(ptr[offset])
            let g = Int(ptr[offset + 1])
            let b = Int(ptr[offset + 2])
            let spread = max(r, g, b) - min(r, g, b)
            if spread >= 40 {
                chromaticPixels += 1
            }
        }
        XCTAssertGreaterThan(
            chromaticPixels,
            25,
            "Fenced Swift code block should render with syntax colours (found \(chromaticPixels) chromatic pixels)"
        )
    }
    /// A tapped link opens with no further question, so Markdown links follow the app's `ClickURL`
    /// policy: `shortcuts:`, `file:` or another app's deep link must not become tappable.
    func testMarkdownLinksOnlyKeepAllowedSchemes() {
        let source = "[run](shortcuts://run-shortcut?name=x) [file](file:///etc/hosts) [web](https://ntf-ai.app) [mail](mailto:a@example.com) [![b](https://ci.example.net/b.png)](myapp://do)"
        let links = MarkdownDocument.cardAttributedString(source).runs.compactMap(\.link).map(\.absoluteString)
        XCTAssertEqual(links, ["https://ntf-ai.app", "mailto:a@example.com"])
        guard case .paragraph(let segments)? = MarkdownDocument.parse(source).blocks.first else {
            return XCTFail("expected a paragraph")
        }
        var pageLinks: [String] = []
        for segment in segments {
            switch segment {
            case .text(let attr): pageLinks += attr.runs.compactMap(\.link).map(\.absoluteString)
            case .image(let info): XCTAssertNil(info.linkURL, "linked image kept a disallowed link")
            default: break
            }
        }
        XCTAssertEqual(pageLinks, ["https://ntf-ai.app", "mailto:a@example.com"])
    }

    func testTitlelessMarkdownTableIsNotSplitIntoHeadline() {
        let md = "| Service | Status |\n| --- | --- |\n| API | OK |"
        let display = MessageDisplay.of(title: nil, body: md, contentType: "text/markdown")
        XCTAssertNil(display.title, "A titleless Markdown table must stay intact in body, not lose its header row to title")
        XCTAssertTrue(display.body.hasPrefix("| Service | Status |"))
    }

    func testCardBodyStripsRawBlockMarkdownSyntax() {
        let md = "## Status\n\n> Quoted alert\n\n---\n\n| A | B |\n|---|---|\n| 1 | 2 |\n\n![CPU chart](https://monitoring.example.com/cpu.png)"
        let display = MessageDisplay.of(title: "Report", body: md, contentType: "text/markdown")
        let rendered = String(display.cardBody.characters)
        XCTAssertFalse(rendered.contains("|---|"), "Card preview must not show raw table delimiter: \(rendered)")
        XCTAssertFalse(rendered.contains("![CPU chart]"), "Card preview must not show raw image syntax: \(rendered)")
        XCTAssertFalse(rendered.contains("> Quoted"), "Card preview must not show raw quote marker: \(rendered)")
    }

    func testNotificationBannerStripsMarkdownToPlainText() {
        let content = UNMutableNotificationContent()
        let msg = Message(
            id: "md-banner-1",
            time: 1_800_000_000,
            event: "message",
            topic: "alerts",
            message: "## Cluster OK\n\nAll **primary** nodes healthy. See [dashboard](https://example.com) and ![chart](https://example.com/c.png).",
            title: "Health",
            contentType: "text/markdown"
        )
        content.modify(message: msg, baseUrl: "https://ntf-ai.app", categoryRegistrationTimeout: 0)
        XCTAssertFalse(content.body.contains("##"), "Banner must strip heading hashes: \(content.body)")
        XCTAssertFalse(content.body.contains("**"), "Banner must strip bold markers: \(content.body)")
        XCTAssertFalse(content.body.contains("](https://"), "Banner must strip link URL syntax: \(content.body)")
        XCTAssertFalse(content.body.contains("!["), "Banner must strip image syntax: \(content.body)")
        XCTAssertTrue(content.body.contains("Cluster OK"))
        XCTAssertTrue(content.body.contains("primary"))
        XCTAssertTrue(content.body.contains("dashboard"))
    }
}

final class MarkdownDocumentFixtureTests: XCTestCase {
    private struct FixtureFile: Decodable {
        struct Fixture: Decodable {
            let id: String
            let title: String
            let markdown: String
        }
        let fixtures: [Fixture]
    }

    private func loadFixtures() throws -> [String: String] {
        let bundle = Bundle(for: Self.self)
        let url = try XCTUnwrap(
            bundle.url(forResource: "markdown-fixtures", withExtension: "json")
                ?? bundle.url(forResource: "markdown-fixtures", withExtension: "json", subdirectory: "Fixtures"),
            "markdown-fixtures.json must be bundled in ntfyTests resources"
        )
        let file = try JSONDecoder().decode(FixtureFile.self, from: Data(contentsOf: url))
        return Dictionary(uniqueKeysWithValues: file.fixtures.map { ($0.id, $0.markdown) })
    }

    func testFixture01HeadingsH1ThroughH6AnywhereInBody() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["01-headings"]))
        XCTAssertEqual(doc.blocks.count, 8)
        guard case .paragraph = doc.blocks[0] else { return XCTFail("Expected leading paragraph") }
        for level in 1...6 {
            guard case .heading(let parsedLevel, let segments) = doc.blocks[level] else {
                return XCTFail("Expected heading \(level) at index \(level)")
            }
            XCTAssertEqual(parsedLevel, level)
            let text = segments.map(\.plainText).joined()
            XCTAssertTrue(text.contains("Heading \(level)"), "Unexpected heading text: \(text)")
            if level == 2 {
                guard case .text(let attr) = segments.first else { return XCTFail("Expected text run in H2") }
                XCTAssertTrue(attr.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
                XCTAssertTrue(attr.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })
            }
            if level == 3 {
                guard case .text(let attr) = segments.first else { return XCTFail("Expected text run in H3") }
                XCTAssertEqual(attr.runs.compactMap(\.link), [URL(string: "https://ntf-ai.app")!])
            }
        }
        guard case .paragraph = doc.blocks[7] else { return XCTFail("Expected closing paragraph") }
    }

    func testFixture02InlineStylesLinksBareURLsAndLineBreaks() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["02-inline-and-paragraphs"]))
        XCTAssertEqual(doc.blocks.count, 3)

        guard case .paragraph(let p1Segs) = doc.blocks[0], case .text(let p1) = p1Segs.first else {
            return XCTFail("Expected paragraph 1")
        }
        XCTAssertTrue(p1.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        XCTAssertTrue(p1.runs.contains { $0.inlinePresentationIntent?.contains(.emphasized) == true })
        XCTAssertTrue(p1.runs.contains { $0.inlinePresentationIntent?.contains(.strikethrough) == true })
        XCTAssertTrue(p1.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true })

        guard case .paragraph(let p2Segs) = doc.blocks[1], case .text(let p2) = p2Segs.first else {
            return XCTFail("Expected paragraph 2")
        }
        let links = p2.runs.compactMap(\.link).map(\.absoluteString)
        XCTAssertEqual(links, [
            "https://ntf-ai.app/docs/agents",
            "https://ntfy.sh",
            "https://example.com/report?id=42&tab=summary"
        ])
        XCTAssertTrue(String(p2.characters).contains("*literal asterisks*"))

        guard case .paragraph(let p3Segs) = doc.blocks[2], case .text(let p3) = p3Segs.first else {
            return XCTFail("Expected paragraph 3")
        }
        let p3Text = String(p3.characters)
        XCTAssertEqual(p3Text.components(separatedBy: "\n").count, 3, "Expected two hard line breaks in paragraph 3: \(p3Text)")
    }

    func testFixture03NestedBulletedOrderedAndTaskLists() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["03-lists-nested-and-tasks"]))
        XCTAssertEqual(doc.blocks.count, 3)

        // 3-level unordered list
        guard case .unorderedList(let ul) = doc.blocks[0] else { return XCTFail("Expected unordered list") }
        XCTAssertEqual(ul.count, 2)
        guard case .unorderedList(let level2) = ul[0].blocks.last else { return XCTFail("Expected nested UL level 2") }
        XCTAssertEqual(level2.count, 2)
        guard case .unorderedList(let level3) = level2[0].blocks.last else { return XCTFail("Expected nested UL level 3") }
        XCTAssertEqual(level3.count, 1)

        // Ordered list with nested ordered & mixed unordered
        guard case .orderedList(let start, let ol) = doc.blocks[1] else { return XCTFail("Expected ordered list") }
        XCTAssertEqual(start, 1)
        XCTAssertEqual(ol.count, 3)
        guard case .orderedList(_, let subOl) = ol[0].blocks.last else { return XCTFail("Expected nested ordered list") }
        XCTAssertEqual(subOl.count, 2)
        guard case .unorderedList(let mixedUl) = ol[1].blocks.last else { return XCTFail("Expected mixed UL inside OL") }
        XCTAssertEqual(mixedUl.count, 1)

        // GFM task list with nested tasks
        guard case .unorderedList(let tasks) = doc.blocks[2] else { return XCTFail("Expected task list") }
        XCTAssertEqual(tasks.count, 2)
        XCTAssertEqual(tasks[0].checkbox, true)
        XCTAssertEqual(tasks[1].checkbox, false)
        guard case .paragraph(let checkedSegs) = tasks[0].blocks.first else { return XCTFail("Expected task text") }
        XCTAssertEqual(checkedSegs.map(\.plainText).joined(), "Completed check")
        guard case .unorderedList(let subTasks) = tasks[1].blocks.last else { return XCTFail("Expected nested tasks") }
        XCTAssertEqual(subTasks.map(\.checkbox), [true, false])
    }

    func testOrderedListPreservesCustomStartNumber() {
        let doc = MarkdownDocument.parse("5. Fifth\n6. Sixth")
        guard case .orderedList(let start, let items) = doc.blocks.first else {
            return XCTFail("Expected ordered list")
        }
        XCTAssertEqual(start, 5)
        XCTAssertEqual(items.map(\.ordinal), [5, 6])
    }

    func testFixture04NestedBlockQuotesAndQuotedList() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["04-blockquotes-nested"]))
        XCTAssertEqual(doc.blocks.count, 3)
        guard case .blockQuote(let q1) = doc.blocks[0] else { return XCTFail("Expected simple quote") }
        XCTAssertEqual(q1.count, 1)

        guard case .blockQuote(let outer) = doc.blocks[1] else { return XCTFail("Expected nested quote") }
        XCTAssertEqual(outer.count, 3) // paragraph, nested quote, quoted list
        guard case .blockQuote(let mid) = outer[1] else { return XCTFail("Expected level 2 quote") }
        guard case .blockQuote(let deep) = mid.last else { return XCTFail("Expected level 3 quote") }
        XCTAssertEqual(deep.count, 1)
        guard case .unorderedList(let quotedList) = outer[2] else { return XCTFail("Expected list inside quote") }
        XCTAssertEqual(quotedList.count, 2)
    }

    func testFixture05HorizontalRules() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["05-horizontal-rules"]))
        XCTAssertEqual(doc.blocks.count, 7)
        XCTAssertEqual(doc.blocks[1], .thematicBreak)
        XCTAssertEqual(doc.blocks[3], .thematicBreak)
        XCTAssertEqual(doc.blocks[5], .thematicBreak)
    }

    func testFixture06CodeBlocksBacktickTildeNestedAndIndented() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["06-code-blocks"]))
        XCTAssertEqual(doc.blocks.count, 7)

        guard case .codeBlock(let lang1, let code1) = doc.blocks[1] else { return XCTFail("Expected swift code block") }
        XCTAssertEqual(lang1, "swift")
        XCTAssertTrue(code1.contains("*not italic* https://example.com"))

        guard case .codeBlock(let lang2, let code2) = doc.blocks[3] else { return XCTFail("Expected json tilde code block") }
        XCTAssertEqual(lang2, "json")
        XCTAssertTrue(code2.contains("🙂"))

        guard case .codeBlock(let lang3, let code3) = doc.blocks[5] else { return XCTFail("Expected 4-backtick code block") }
        XCTAssertEqual(lang3, "markdown")
        XCTAssertTrue(code3.contains("```"))

        guard case .codeBlock(let lang4, let code4) = doc.blocks[6] else { return XCTFail("Expected indented code block") }
        XCTAssertNil(lang4)
        XCTAssertTrue(code4.contains("indented_code_line_1()"))
    }

    func testFixture07TablesAlignmentEmptyCellEscapedPipeAndWideTable() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["07-tables"]))
        XCTAssertEqual(doc.blocks.count, 3)

        guard case .table(let t1) = doc.blocks[0] else { return XCTFail("Expected first table") }
        XCTAssertEqual(t1.alignments, [.left, .center, .right, .left])
        XCTAssertEqual(t1.headers.map { $0.map(\.plainText).joined() }, ["Service", "Status", "Latency", "Notes"])
        XCTAssertEqual(t1.rows.count, 3)
        XCTAssertEqual(t1.rows[1][3].count, 0, "Empty trailing cell must stay empty without shifting columns")
        XCTAssertEqual(t1.rows[2][1].map(\.plainText).joined(), "a | b", "Escaped pipe must survive inside cell")

        guard case .table(let t2) = doc.blocks[2] else { return XCTFail("Expected wide table") }
        XCTAssertEqual(t2.alignments.count, 8)
        XCTAssertEqual(t2.rows.count, 2)
    }

    func testFixture08ImagesAltHostLinkedAndUnsafeSchemes() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["08-images"]))

        // Standalone image with alt + host
        guard case .image(let standalone) = doc.blocks[1] else { return XCTFail("Expected standalone image") }
        XCTAssertEqual(standalone.alt, "CPU usage chart")
        XCTAssertEqual(standalone.displayHost, "monitoring.example.com")
        XCTAssertTrue(standalone.isLoadableRemoteImage)

        // Empty alt text must strip U+FFFC
        guard case .image(let emptyAlt) = doc.blocks[3] else { return XCTFail("Expected empty-alt image") }
        XCTAssertEqual(emptyAlt.alt, "")
        XCTAssertEqual(emptyAlt.displayHost, "cdn.example.org")
        XCTAssertTrue(emptyAlt.isLoadableRemoteImage)

        // Inline image inside paragraph
        guard case .paragraph(let inlineSegs) = doc.blocks[4] else { return XCTFail("Expected inline image paragraph") }
        XCTAssertTrue(inlineSegs.contains {
            if case .image(let info) = $0 { return info.alt == "status badge" && info.displayHost == "ci.example.net" }
            return false
        })

        // Linked image [![alt](img)](link) preserves both imageURL and linkURL when standalone
        guard case .image(let linked) = doc.blocks[6] else { return XCTFail("Expected linked image") }
        XCTAssertEqual(linked.alt, "Build report")
        XCTAssertEqual(linked.displayHost, "ci.example.net")
        XCTAssertEqual(linked.linkURL?.absoluteString, "https://ci.example.net/runs/42")

        // Inline linked image degrades cleanly to a tappable link with its alt text (never dropped)
        let inlineLinked = MarkdownDocument.parse("See [![CI badge](https://ci.example.net/b.png)](https://ci.example.net/runs/99) now.")
        guard case .paragraph(let inlineLinkedSegs) = inlineLinked.blocks.first,
              case .text(let inlineLinkedAttr) = inlineLinkedSegs.first else {
            return XCTFail("Expected paragraph with degraded inline linked image")
        }
        XCTAssertTrue(String(inlineLinkedAttr.characters).contains("CI badge"))
        XCTAssertEqual(inlineLinkedAttr.runs.compactMap(\.link).map(\.absoluteString), ["https://ci.example.net/runs/99"])

        // Unsafe schemes must be rejected as non-loadable
        guard case .paragraph(let unsafeSegs) = doc.blocks[8] else { return XCTFail("Expected unsafe image paragraph") }
        let unsafeImages = unsafeSegs.compactMap { seg -> MarkdownImageInfo? in
            if case .image(let info) = seg { return info }
            return nil
        }
        XCTAssertEqual(unsafeImages.count, 2)
        XCTAssertTrue(unsafeImages.allSatisfy { !$0.isLoadableRemoteImage })
    }

    func testFixture09Issue74FullReportStructure() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["09-issue74-report"]))
        XCTAssertEqual(doc.blocks.count, 10)
        guard case .heading(2, _) = doc.blocks[0] else { return XCTFail("Expected H2") }
        guard case .paragraph = doc.blocks[1] else { return XCTFail("Expected summary paragraph") }
        guard case .heading(3, _) = doc.blocks[2] else { return XCTFail("Expected H3") }
        guard case .table(let table) = doc.blocks[3] else { return XCTFail("Expected metrics table") }
        XCTAssertEqual(table.rows.count, 3)
        guard case .blockQuote = doc.blocks[4] else { return XCTFail("Expected callout quote") }
        guard case .heading(3, _) = doc.blocks[5] else { return XCTFail("Expected checklist H3") }
        guard case .unorderedList(let tasks) = doc.blocks[6] else { return XCTFail("Expected checklist") }
        XCTAssertEqual(tasks.map(\.checkbox), [true, false])
        XCTAssertEqual(doc.blocks[7], .thematicBreak)
        guard case .codeBlock("bash", _) = doc.blocks[8] else { return XCTFail("Expected bash code block") }
        guard case .image(let img) = doc.blocks[9] else { return XCTFail("Expected latency chart image") }
        XCTAssertEqual(img.alt, "Latency graph")
    }

    func testFixture10EdgeRawHTMLAndUnclosedFence() throws {
        let fixtures = try loadFixtures()
        let doc = MarkdownDocument.parse(try XCTUnwrap(fixtures["10-edge-html-and-escapes"]))
        guard case .paragraph(let segs) = doc.blocks.first else { return XCTFail("Expected raw HTML paragraph") }
        XCTAssertTrue(segs.map(\.plainText).joined().contains("<script>"))
        guard case .codeBlock("python", let code) = doc.blocks.last else { return XCTFail("Expected unclosed python fence") }
        XCTAssertTrue(code.contains("def unclosed():"))
    }

    func testHostileInputsAreBoundedAndFast() {
        // 1. 60-level nested block quotes clamped safely
        let deepQuotes = String(repeating: "> ", count: 60) + "Deeply nested"
        let t0 = CFAbsoluteTimeGetCurrent()
        let quoteDoc = MarkdownDocument.parse(deepQuotes)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - t0, 1.0)
        XCTAssertFalse(quoteDoc.blocks.isEmpty)

        // 2. 2,000-row table capped pre-parse at maxTableRows with accurate truncatedRowCount
        let table2000 = "| A | B | C |\n|---|---|---|\n" +
            (1...2000).map { "| r\($0) | **v** | `\($0)` |" }.joined(separator: "\n")
        let t1 = CFAbsoluteTimeGetCurrent()
        let tableDoc = MarkdownDocument.parse(table2000)
        let tableElapsed = CFAbsoluteTimeGetCurrent() - t1
        XCTAssertLessThan(tableElapsed, 0.5, "Pre-parse table row cap must keep 2,000-row table fast (took \(tableElapsed)s)")
        guard case .table(let parsedTable) = tableDoc.blocks.first else { return XCTFail("Expected capped table") }
        XCTAssertEqual(parsedTable.rows.count, MarkdownSafetyLimits.maxTableRows)
        XCTAssertEqual(parsedTable.truncatedRowCount, 2000 - MarkdownSafetyLimits.maxTableRows)
        XCTAssertEqual(parsedTable.totalRowCount, 2000)

        // 3. 100 KB code block capped cleanly
        let hugeCode = "```swift\n" + (1...2500).map { "let line_\($0) = \"some log payload entry \($0) with extra padding\"" }.joined(separator: "\n") + "\n```"
        let t2 = CFAbsoluteTimeGetCurrent()
        let codeDoc = MarkdownDocument.parse(hugeCode)
        XCTAssertLessThan(CFAbsoluteTimeGetCurrent() - t2, 1.0)
        guard case .codeBlock("swift", let code) = codeDoc.blocks.first else { return XCTFail("Expected code block") }
        XCTAssertLessThanOrEqual(code.count, MarkdownSafetyLimits.maxCodeCharacters + 4)
    }

    func testPlainTextMessagesRemainCompletelyUnchangedInBannerAndDisplay() {
        let raw = "## Not a heading\n**not bold** | a | b |\n![not image](https://example.com/a.png)"
        let content = UNMutableNotificationContent()
        let msg = Message(id: "plain-1", time: 1_800_000_000, event: "message", topic: "plain", message: raw, title: "Plain", contentType: nil)
        content.modify(message: msg, baseUrl: "https://ntf-ai.app", categoryRegistrationTimeout: 0)
        XCTAssertEqual(content.body, raw)

        let display = MessageDisplay.of(title: "Plain", body: raw, contentType: nil)
        XCTAssertFalse(display.markdown)
        XCTAssertEqual(String(display.cardBody.characters), raw)
    }

    func testNonHeadlineBlockGuardLeavesHeadingsAsHeadlines() {
        let heading = MessageDisplay.of(title: nil, body: "## Summary\nAll good.", contentType: "text/markdown")
        XCTAssertEqual(heading.title, "Summary")
        XCTAssertEqual(heading.body, "All good.")

        let quote = MessageDisplay.of(title: nil, body: "> Important quote\nSecond line", contentType: "text/markdown")
        XCTAssertNil(quote.title)

        let list = MessageDisplay.of(title: nil, body: "- Item 1\n- Item 2", contentType: "text/markdown")
        XCTAssertNil(list.title)

        let image = MessageDisplay.of(title: nil, body: "![Chart](https://example.com/c.png)", contentType: "text/markdown")
        XCTAssertNil(image.title)
    }

    @MainActor
    func testMessagePageViewRendersFullMarkdownInLightDarkAndDynamicType() throws {
        let fixtures = try loadFixtures()
        let report = try XCTUnwrap(fixtures["09-issue74-report"])
        let headings = try XCTUnwrap(fixtures["01-headings"])
        let tables = try XCTUnwrap(fixtures["07-tables"])
        let images = try XCTUnwrap(fixtures["08-images"])

        let store = Store.shared
        let sub = store.saveSubscription(baseUrl: "https://md-test.invalid", topic: "markdown-ui-test")
        defer { store.delete(subscription: sub) }

        let note = ntfy.Notification(context: store.context)
        note.id = "md-ui-1"
        note.time = Int64(Date().timeIntervalSince1970)
        note.title = "Nightly Cluster Report"
        note.message = report
        note.contentType = "text/markdown"
        note.tags = "agent,ops"
        note.read = false
        note.subscription = sub
        try store.context.save()

        let captureDir = ProcessInfo.processInfo.environment["NTFY_MD_CAPTURE_DIR"]
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = scene?.screen.bounds ?? CGRect(
            x: 0, y: 0,
            width: UIDevice.current.userInterfaceIdiom == .pad ? 834 : 393,
            height: UIDevice.current.userInterfaceIdiom == .pad ? 1194 : 852
        )

        func renderAndVerify(
            messageBody: String,
            title: String,
            style: UIUserInterfaceStyle,
            sizeCategory: ContentSizeCategory = .large,
            captureName: String?
        ) {
            note.title = title
            note.message = messageBody
            let view = NavigationView {
                MessagePageView(notification: note)
                    .environmentObject(store)
                    .environment(\.sizeCategory, sizeCategory)
            }
            .navigationViewStyle(.stack)
            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = style

            let win: UIWindow
            if let scene {
                win = UIWindow(windowScene: scene)
                win.frame = bounds
            } else {
                win = UIWindow(frame: bounds)
            }
            win.windowLevel = .alert + 1
            win.overrideUserInterfaceStyle = style
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.45))

            let fit = host.sizeThatFits(in: CGSize(width: bounds.width, height: 10_000))
            XCTAssertGreaterThan(fit.height, 200, "Rendered MessagePageView should have real height")

            if let captureDir, let captureName {
                try? FileManager.default.createDirectory(atPath: captureDir, withIntermediateDirectories: true)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2.0
                let renderer = UIGraphicsImageRenderer(size: bounds.size, format: format)
                let img = renderer.image { _ in
                    win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
                }
                let data = img.pngData()
                XCTAssertGreaterThan(data?.count ?? 0, 20_000, "Captured screenshot must contain rendered content, not a blank frame")
                let outURL = URL(fileURLWithPath: captureDir).appendingPathComponent("\(deviceTag)-\(captureName).png")
                try? data?.write(to: outURL)
            }
            win.isHidden = true
            win.rootViewController = nil
        }

        renderAndVerify(messageBody: report, title: "Nightly Cluster Report", style: .light, captureName: "report-light")
        renderAndVerify(messageBody: report, title: "Nightly Cluster Report", style: .dark, captureName: "report-dark")
        renderAndVerify(
            messageBody: headings + "\n\n" + tables + "\n\n" + images,
            title: "Headings, Tables & Images",
            style: .light,
            captureName: "constructs-light"
        )
        renderAndVerify(
            messageBody: report,
            title: "Nightly Cluster Report",
            style: .light,
            sizeCategory: .accessibilityExtraExtraLarge,
            captureName: "report-ax-light"
        )
    }
}

final class MarkdownRemoteImageLoaderTests: XCTestCase {
    private static func makePNG(width: Int, height: Int) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            throw NSError(domain: "MarkdownRemoteImageLoaderTests", code: 1)
        }
        ctx.setFillColor(gray: 0.4, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cgImage = try XCTUnwrap(ctx.makeImage())
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    func testRemoteImageDecoderDownsamplesLargeDimensionImageToBoundedPixels() throws {
        // 4096x4096 8-bit grayscale PNG compresses to ~20 KB on the wire but decodes to 64 MB
        // if decoded at full resolution via UIImage(data:). ImageIO must downsample it.
        let pngData = try Self.makePNG(width: 4096, height: 4096)
        let image = try XCTUnwrap(MarkdownRemoteImageLoader.decodeImage(pngData, maxPixelSize: 1024))
        let cg = try XCTUnwrap(image.cgImage)
        XCTAssertLessThanOrEqual(max(cg.width, cg.height), 1024, "Decoded image must be bounded to maxPixelSize (got \(cg.width)x\(cg.height))")
        XCTAssertGreaterThan(cg.width, 0)
        XCTAssertGreaterThan(cg.height, 0)
    }

    func testRemoteImageDecoderDoesNotUpscaleSmallImage() throws {
        let pngData = try Self.makePNG(width: 120, height: 80)
        let image = try XCTUnwrap(MarkdownRemoteImageLoader.decodeImage(pngData, maxPixelSize: 1024))
        let cg = try XCTUnwrap(image.cgImage)
        XCTAssertEqual(cg.width, 120)
        XCTAssertEqual(cg.height, 80)
    }

    func testRemoteImageFetchRejectsOversizedHeaderBeforeBufferingAndCancelsOversizedStreamEarly() async throws {
        final class OversizedMockProtocol: URLProtocol, @unchecked Sendable {
            private static let lock = NSLock()
            private static var bodySentForHeaderReject = false
            private static var chunksSentForStream = 0
            private static var stopped = false
            private static var headerStopSemaphore = DispatchSemaphore(value: 0)

            static func reset() {
                lock.withLock {
                    bodySentForHeaderReject = false
                    chunksSentForStream = 0
                    stopped = false
                    headerStopSemaphore = DispatchSemaphore(value: 0)
                }
            }

            static func readBodySent() -> Bool {
                lock.withLock { bodySentForHeaderReject }
            }

            static func readChunksSent() -> Int {
                lock.withLock { chunksSentForStream }
            }

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                guard let url = request.url else { return }
                let stopSem = Self.lock.withLock { () -> DispatchSemaphore in
                    Self.stopped = false
                    return Self.headerStopSemaphore
                }

                if url.path == "/huge-header" {
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Length": "50000000",
                            "Content-Type": "image/png",
                            "X-Content-Type-Options": "nosniff"
                        ]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    // Wait for cancellation on response headers before sending any body.
                    // Fixed code cancels immediately (stopLoading signals stopSem);
                    // unfixed code never cancels at headers and times out into reading the body.
                    DispatchQueue.global().async {
                        let cancelledBeforeBody = stopSem.wait(timeout: .now() + 2.0) == .success
                        let alreadyStopped = Self.lock.withLock { () -> Bool in
                            let done = cancelledBeforeBody || Self.stopped
                            if !done { Self.bodySentForHeaderReject = true }
                            return done
                        }
                        if !alreadyStopped {
                            self.client?.urlProtocol(self, didLoad: Data(repeating: 0xAA, count: 4096))
                            self.client?.urlProtocolDidFinishLoading(self)
                        }
                    }
                } else if url.path == "/huge-stream" {
                    let resp = HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: "HTTP/1.1",
                        headerFields: [
                            "Content-Type": "image/png",
                            "X-Content-Type-Options": "nosniff"
                        ]
                    )!
                    client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                    DispatchQueue.global().async {
                        let chunk = Data(repeating: 0xBB, count: 512)
                        for _ in 0..<40 {
                            let isStopped = Self.lock.withLock { () -> Bool in
                                if !Self.stopped { Self.chunksSentForStream += 1 }
                                return Self.stopped
                            }
                            if isStopped { return }
                            self.client?.urlProtocol(self, didLoad: chunk)
                            Thread.sleep(forTimeInterval: 0.02)
                        }
                        let isStopped = Self.lock.withLock { Self.stopped }
                        if !isStopped {
                            self.client?.urlProtocolDidFinishLoading(self)
                        }
                    }
                }
            }

            override func stopLoading() {
                let stopSem = Self.lock.withLock { () -> DispatchSemaphore in
                    Self.stopped = true
                    return Self.headerStopSemaphore
                }
                stopSem.signal()
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OversizedMockProtocol.self]

        OversizedMockProtocol.reset()

        // 1. Oversized Content-Length header must cancel immediately before any body arrives.
        let headerResult = await MarkdownRemoteImageLoader.fetchImageData(
            from: URL(string: "https://untrusted.example/huge-header")!,
            configuration: config,
            maxBytes: 1024
        )
        XCTAssertNil(headerResult)
        XCTAssertFalse(
            OversizedMockProtocol.readBodySent(),
            "Download with oversized Content-Length must cancel at response headers before reading body"
        )

        // 2. Chunked stream exceeding maxBytes must cancel early without reading all 40 chunks (20 KB).
        let streamResult = await MarkdownRemoteImageLoader.fetchImageData(
            from: URL(string: "https://untrusted.example/huge-stream")!,
            configuration: config,
            maxBytes: 1024
        )
        XCTAssertNil(streamResult)
        let chunks = OversizedMockProtocol.readChunksSent()
        XCTAssertLessThan(chunks, 20, "Streaming download must stop early past maxBytes instead of buffering all 40 chunks (saw \(chunks))")
    }
}

// MARK: - #92 Markdown attachments & #94 Code syntax highlighting

final class MarkdownAttachmentAndCodeHighlightTests: XCTestCase {
    private func writeTempFile(name: String, content: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-md-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try content.write(to: url, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return url
    }

    // MARK: #92 Routing & size fallback

    func testMarkdownAttachmentRoutesByExtensionAndMimeTypeWhileOthersUseQuickLook() throws {
        let mdURL = try writeTempFile(name: "report.md", content: "# Report\n")
        let markdownURL = try writeTempFile(name: "notes.markdown", content: "# Notes\n")
        let binWithMdMimeURL = try writeTempFile(name: "daily-summary.bin", content: "## Summary\n")
        let txtURL = try writeTempFile(name: "log.txt", content: "plain text\n")
        let pngURL = try writeTempFile(name: "chart.png", content: "fake png")
        let pdfURL = try writeTempFile(name: "spec.pdf", content: "%PDF-1.4")

        // .md extension
        let mdAttach = MessageAttachment(name: "report.md", type: nil, size: 9, expires: nil, url: "https://ntf-ai.app/file/report.md")
        if case .markdownViewer(let title, let url, _) = MarkdownAttachmentPolicy.route(localFileUrl: mdURL, attachment: mdAttach) {
            XCTAssertEqual(title, "report.md")
            XCTAssertEqual(url, mdURL)
        } else {
            XCTFail("Expected .md attachment to route to markdownViewer")
        }

        // .markdown extension
        if case .markdownViewer(let title, _, _) = MarkdownAttachmentPolicy.route(localFileUrl: markdownURL) {
            XCTAssertEqual(title, "notes.markdown")
        } else {
            XCTFail("Expected .markdown attachment to route to markdownViewer")
        }

        // text/markdown (with charset parameter) even without .md filename extension
        let mimeAttach = MessageAttachment(
            name: "daily-summary",
            type: "text/markdown; charset=utf-8",
            size: 11,
            expires: nil,
            url: "https://ntf-ai.app/file/abc123"
        )
        if case .markdownViewer(let title, _, _) = MarkdownAttachmentPolicy.route(localFileUrl: binWithMdMimeURL, attachment: mimeAttach) {
            XCTAssertEqual(title, "daily-summary")
        } else {
            XCTFail("Expected text/markdown attachment to route to markdownViewer")
        }

        // Non-Markdown files stay on Quick Look
        let txtAttach = MessageAttachment(name: "log.txt", type: "text/plain", size: 11, expires: nil, url: "https://ntf-ai.app/file/log.txt")
        XCTAssertEqual(
            MarkdownAttachmentPolicy.route(localFileUrl: txtURL, attachment: txtAttach),
            .quickLook(url: txtURL, reason: .notMarkdown)
        )
        let pngAttach = MessageAttachment(name: "chart.png", type: "image/png", size: 8, expires: nil, url: "https://ntf-ai.app/file/chart.png")
        XCTAssertEqual(
            MarkdownAttachmentPolicy.route(localFileUrl: pngURL, attachment: pngAttach),
            .quickLook(url: pngURL, reason: .notMarkdown)
        )
        let pdfAttach = MessageAttachment(name: "spec.pdf", type: "application/pdf", size: 8, expires: nil, url: "https://ntf-ai.app/file/spec.pdf")
        XCTAssertEqual(
            MarkdownAttachmentPolicy.route(localFileUrl: pdfURL, attachment: pdfAttach),
            .quickLook(url: pdfURL, reason: .notMarkdown)
        )
    }

    func testOversizedMarkdownAttachmentFallsBackToQuickLook() throws {
        let limit = MarkdownAttachmentPolicy.maxFormattedBytes
        XCTAssertEqual(limit, Int64(MarkdownSafetyLimits.maxSourceBytes))

        let exactLimitURL = try writeTempFile(name: "exact.md", content: String(repeating: "a", count: Int(limit)))
        if case .markdownViewer = MarkdownAttachmentPolicy.route(localFileUrl: exactLimitURL) {
            // Expected
        } else {
            XCTFail("Markdown attachment at exact limit (\(limit) B) should open in markdownViewer")
        }

        let overLimitURL = try writeTempFile(name: "huge.md", content: String(repeating: "a", count: Int(limit) + 1))
        XCTAssertEqual(
            MarkdownAttachmentPolicy.route(localFileUrl: overLimitURL),
            .quickLook(url: overLimitURL, reason: .tooLarge(byteCount: limit + 1, limit: limit))
        )
    }

    func testInvalidUTF8MarkdownAttachmentRejectedCleanlyForFallback() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-md-badutf8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("corrupt.md")
        try Data([0xFF, 0xFE, 0x80, 0x81, 0x00]).write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        XCTAssertNil(MarkdownAttachmentPolicy.loadMarkdownSource(from: url))
    }

    func testHostileMarkdownAttachmentStillEnforcesAllSafetyBounds() throws {
        let deepQuotes = String(repeating: "> ", count: 60) + "Deep quote"
        let hugeTable = "| ColA | ColB |\n|---|---|\n"
            + (1...600).map { "| row\($0) | value\($0) |" }.joined(separator: "\n")
        let hugeCode = "```swift\n"
            + (1...2200).map { "let entry_\($0) = \"payload line \($0) with padding text\"" }.joined(separator: "\n")
            + "\n```"
        let hostileImagesAndLinks = """
        ![xss](javascript:alert(1))
        ![local](file:///etc/passwd)
        ![remote](https://cdn.example.net/graph.png)
        [shortcut](shortcuts://run-shortcut?name=x)
        [ok](https://ntf-ai.app)
        """
        let combined = [deepQuotes, hugeTable, hugeCode, hostileImagesAndLinks].joined(separator: "\n\n")
        XCTAssertLessThan(combined.utf8.count, Int(MarkdownAttachmentPolicy.maxFormattedBytes))

        let url = try writeTempFile(name: "hostile.md", content: combined)
        let loaded = try XCTUnwrap(MarkdownAttachmentPolicy.loadMarkdownSource(from: url))
        let doc = MarkdownDocument.parse(loaded)

        // 1. Nesting depth capped at 8
        func maxQuoteDepth(_ blocks: [MarkdownBlock]) -> Int {
            blocks.reduce(0) { best, block in
                switch block {
                case .blockQuote(let inner):
                    return max(best, 1 + maxQuoteDepth(inner))
                default:
                    return best
                }
            }
        }
        XCTAssertLessThanOrEqual(maxQuoteDepth(doc.blocks), MarkdownSafetyLimits.maxNestingDepth)

        // 2. Table capped at 200 rows with accurate truncation count
        let table = doc.blocks.compactMap { block -> MarkdownTableData? in
            if case .table(let data) = block { return data }
            return nil
        }.first
        let unwrappedTable = try XCTUnwrap(table)
        XCTAssertEqual(unwrappedTable.rows.count, MarkdownSafetyLimits.maxTableRows)
        XCTAssertEqual(unwrappedTable.truncatedRowCount, 600 - MarkdownSafetyLimits.maxTableRows)

        // 3. Code block capped at 64 KB
        let codeBlock = doc.blocks.compactMap { block -> String? in
            if case .codeBlock(_, let code) = block { return code }
            return nil
        }.first
        XCTAssertLessThanOrEqual(try XCTUnwrap(codeBlock).count, MarkdownSafetyLimits.maxCodeCharacters + 4)

        // 4. Non-http(s) image schemes refused; http(s) stays tap-to-load; disallowed links stripped
        var allImages: [MarkdownImageInfo] = []
        var allLinks: [String] = []
        for block in doc.blocks {
            switch block {
            case .image(let info):
                allImages.append(info)
            case .paragraph(let segs):
                for seg in segs {
                    switch seg {
                    case .image(let info): allImages.append(info)
                    case .text(let attr): allLinks.append(contentsOf: attr.runs.compactMap(\.link).map(\.absoluteString))
                    }
                }
            default:
                break
            }
        }
        XCTAssertTrue(allImages.contains { $0.rawURL.hasPrefix("javascript:") && !$0.isLoadableRemoteImage })
        XCTAssertTrue(allImages.contains { $0.rawURL.hasPrefix("file:") && !$0.isLoadableRemoteImage })
        XCTAssertTrue(allImages.contains { $0.displayHost == "cdn.example.net" && $0.isLoadableRemoteImage })
        XCTAssertEqual(allLinks, ["https://ntf-ai.app"])
    }

    @MainActor
    func testNonMarkdownAndOversizedAttachmentsStillPresentQuickLook() throws {
        let txtURL = try writeTempFile(name: "notes.txt", content: "Plain text log")
        let hugeMdURL = try writeTempFile(
            name: "huge.md",
            content: String(repeating: "x", count: Int(MarkdownAttachmentPolicy.maxFormattedBytes) + 10)
        )

        func containsQuickLook(_ vc: UIViewController) -> Bool {
            if vc is QLPreviewController { return true }
            if let presented = vc.presentedViewController, containsQuickLook(presented) { return true }
            return vc.children.contains(where: containsQuickLook)
        }

        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = CGRect(x: 0, y: 0, width: 393, height: 852)

        for url in [txtURL, hugeMdURL] {
            let host = UIHostingController(rootView: NotificationRowView.AttachmentPreviewView(url: url))
            let win = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
            win.frame = bounds
            win.windowLevel = .alert + 1
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            XCTAssertTrue(containsQuickLook(host), "Expected Quick Look for \(url.lastPathComponent)")
            win.isHidden = true
            win.rootViewController = nil
        }
    }

    // MARK: #94 Syntax highlighting & Copy

    func testHighlightingProducesColouredRunsForKnownLanguagesAndPreservesExactText() async throws {
        let samples: [(lang: String, code: String)] = [
            ("swift", "struct User {\n    let id: Int = 42\n    // comment\n    func greet() -> String { return \"hi\" }\n}"),
            ("py", "def compute(x: int) -> int:\n    # double\n    return x * 2 if x > 0 else 0"),
            ("ts", "export async function fetchItem(id: string): Promise<number> {\n  const res = await fetch(`/items/${id}`);\n  return res.status;\n}"),
            ("json", "{\n  \"status\": \"ok\",\n  \"count\": 12,\n  \"active\": true\n}"),
            ("sh", "#!/bin/bash\nfor f in *.md; do\n  echo \"Processing $f\"\ndone"),
            ("go", "package main\nfunc main() {\n\tprintln(\"hello\", 123)\n}"),
            ("yml", "service: api\nreplicas: 3\nenabled: true"),
            ("sql", "SELECT id, name FROM jobs WHERE status = 'failed' ORDER BY created_at DESC LIMIT 10;"),
            ("html", "<div class=\"card\"><h1>Report</h1><p>OK</p></div>"),
        ]

        let highlighter = CodeSyntaxHighlighter.shared
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for sample in samples {
                let result = await highlighter.highlight(code: sample.code, language: sample.lang, colorScheme: scheme)
                let attr = try XCTUnwrap(result, "Expected syntax highlight for \(sample.lang) (\(scheme))")
                XCTAssertEqual(String(attr.characters), sample.code, "Source text must be unchanged for \(sample.lang)")
                let distinctColors = Set(attr.runs.compactMap { $0.foregroundColor?.description })
                XCTAssertGreaterThanOrEqual(
                    distinctColors.count,
                    2,
                    "Expected multiple syntax colours for \(sample.lang) in \(scheme), got \(distinctColors)"
                )
            }
            // Pin that keywords (`func`/`return` in Swift, `def`/`return` in Python) actually get
            // a syntax colour different from unstyled identifiers in both light and dark themes.
            let rawSwift = await highlighter.highlight(code: samples[0].code, language: "swift", colorScheme: scheme)
            let swiftAttr = try XCTUnwrap(rawSwift)
            let funcRange = try XCTUnwrap(swiftAttr.range(of: "func"))
            let greetRange = try XCTUnwrap(swiftAttr.range(of: "User"))
            let strRange = try XCTUnwrap(swiftAttr.range(of: "\"hi\""))
            let funcColor = swiftAttr[funcRange].runs.first?.foregroundColor
            let strColor = swiftAttr[strRange].runs.first?.foregroundColor
            XCTAssertNotNil(funcColor, "Swift 'func' keyword must be coloured in \(scheme)")
            XCTAssertNotEqual(funcColor, Color(.label), "Swift 'func' keyword must not fall back to plain label colour in \(scheme)")
            XCTAssertNotEqual(funcColor, strColor, "Swift keyword and string colours must be distinct in \(scheme)")
            XCTAssertNotNil(swiftAttr[greetRange].runs.first)
        }
    }

    func testUnknownAndPlainLanguagesStayPlain() async {
        let highlighter = CodeSyntaxHighlighter.shared
        let code = "func alpha() { return 42 }"
        for unknown in ["notareallang", "foobar123", "plaintext", "text", "txt", "none"] {
            let light = await highlighter.highlight(code: code, language: unknown, colorScheme: .light)
            let dark = await highlighter.highlight(code: code, language: unknown, colorScheme: .dark)
            XCTAssertNil(light, "Language '\(unknown)' must stay plain in light mode")
            XCTAssertNil(dark, "Language '\(unknown)' must stay plain in dark mode")
        }
    }

    func testDiffAndPatchHighlightAddedAndRemovedLinesDistinctlyInLightAndDark() async throws {
        let patch = """
        diff --git a/main.swift b/main.swift
        --- a/main.swift
        +++ b/main.swift
        @@ -1,3 +1,3 @@
         let unchanged = true
        -let oldValue = 1
        +let newValue = 2
        """
        let highlighter = CodeSyntaxHighlighter.shared
        for lang in ["diff", "patch", nil] as [String?] {
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let rawResult = await highlighter.highlight(code: patch, language: lang, colorScheme: scheme)
                let attr = try XCTUnwrap(
                    rawResult,
                    "Expected diff highlight for lang=\(lang ?? "nil") scheme=\(scheme)"
                )
                XCTAssertEqual(String(attr.characters), patch)

                let removedRange = try XCTUnwrap(attr.range(of: "-let oldValue = 1"))
                let addedRange = try XCTUnwrap(attr.range(of: "+let newValue = 2"))
                let removedFG = attr[removedRange].runs.first?.foregroundColor
                let addedFG = attr[addedRange].runs.first?.foregroundColor
                let removedBG = attr[removedRange].runs.first?.backgroundColor
                let addedBG = attr[addedRange].runs.first?.backgroundColor

                XCTAssertNotNil(removedFG)
                XCTAssertNotNil(addedFG)
                XCTAssertNotNil(removedBG)
                XCTAssertNotNil(addedBG)
                XCTAssertNotEqual(removedFG, addedFG, "Added and removed diff lines must have distinct foreground colours")
                XCTAssertNotEqual(removedBG, addedBG, "Added and removed diff lines must have distinct background tints")
            }
        }
    }

    func testHighlightingPreservesSpecialCharactersAndEntitiesVerbatim() async throws {
        let samples: [(String, String)] = [
            ("swift", "let ok = a < b && c > d ? \"don't &amp; &#x27; 🚀\" : \"<tag>\""),
            ("html", "<a href=\"https://example.com?a=1&b=2\" title='it&#x27;s'>&lt;raw&gt; 🚀</a>"),
            ("js", "const s = `a < b && c > d ? 'x' : \"y\"`; // &quot;literal&quot;"),
        ]
        for (lang, code) in samples {
            let res = await CodeSyntaxHighlighter.shared.highlight(code: code, language: lang, colorScheme: .light)
            let attr = try XCTUnwrap(res, "Expected highlight for \(lang)")
            XCTAssertEqual(String(attr.characters), code, "Must preserve special characters verbatim for \(lang)")
        }
    }

    func testCopyCodeWritesExactPlainTextSource() {
        let source = "func greet(_ name: String) -> String {\n    return \"Hello, \\(name) & <world>\"\n}"
        let pasteboard = UIPasteboard.withUniqueName()
        MarkdownCodeBlockView.copyPlainText(source, pasteboard: pasteboard)
        XCTAssertEqual(pasteboard.string, source)
    }

    func testHighlightrPerformanceAndMemoryBenchmark() async throws {
        // Fresh instance so first highlight measures cold Highlightr/JSContext init + highlight.min.js load,
        // and memory delta reflects the single shared engine footprint.
        let highlighter = CodeSyntaxHighlighter()

        let swift40 = (1...40).map { i in
            "func step\(i)(input value: Int) -> String { /* line \(i) */ return \"item-\\(value + \(i))\" }"
        }.joined(separator: "\n")

        let python40 = (1...40).map { i in
            "def compute_\(i)(x: int) -> str:\n    # step \(i)\n    return f\"val={x + \(i)}\""
        }.joined(separator: "\n")

        // ~64 KB Swift block and ~64 KB Python block
        let swift64KB = String((1...900).map { i in
            "public func processItem\(i)(_ data: [String: Int]) -> Int { let total = data.values.reduce(\(i), +); return total * 2 }\n"
        }.joined().prefix(64_000))

        let python64KB = String((1...900).map { i in
            "def process_record_\(i)(items: list[int]) -> dict[str, int]:\n    total = sum(items) + \(i)\n    return {'id': \(i), 'total': total}\n"
        }.joined().prefix(64_000))

        func physFootprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kerr = withUnsafeMutablePointer(to: &info) { ptr in
                ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
                }
            }
            guard kerr == KERN_SUCCESS else { return -1 }
            return Double(info.phys_footprint) / (1024.0 * 1024.0)
        }

        let memBefore = physFootprintMB()

        let tCold = CFAbsoluteTimeGetCurrent()
        let first40 = await highlighter.highlight(code: swift40, language: "swift", colorScheme: .light)
        let coldFirst40Ms = (CFAbsoluteTimeGetCurrent() - tCold) * 1000.0
        XCTAssertNotNil(first40)

        let t1 = CFAbsoluteTimeGetCurrent()
        let warmPy40 = await highlighter.highlight(code: python40, language: "python", colorScheme: .light)
        let warmPy40Ms = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0
        XCTAssertNotNil(warmPy40)

        let t2 = CFAbsoluteTimeGetCurrent()
        let first64Swift = await highlighter.highlight(code: swift64KB, language: "swift", colorScheme: .light)
        let first64SwiftMs = (CFAbsoluteTimeGetCurrent() - t2) * 1000.0
        XCTAssertNotNil(first64Swift)
        XCTAssertEqual(first64Swift.map { String($0.characters) }, swift64KB)

        let t3 = CFAbsoluteTimeGetCurrent()
        let first64Python = await highlighter.highlight(code: python64KB, language: "python", colorScheme: .dark)
        let first64PythonMs = (CFAbsoluteTimeGetCurrent() - t3) * 1000.0
        XCTAssertNotNil(first64Python)
        XCTAssertEqual(first64Python.map { String($0.characters) }, python64KB)

        let tCache = CFAbsoluteTimeGetCurrent()
        let cachedHit = highlighter.cachedHighlight(code: swift64KB, language: "swift", colorScheme: .light)
        let cacheHitMs = (CFAbsoluteTimeGetCurrent() - tCache) * 1000.0
        XCTAssertNotNil(cachedHit)

        // Simulate 20 distinct code-heavy messages being highlighted off-main
        let t20 = CFAbsoluteTimeGetCurrent()
        for i in 0..<20 {
            let lang = i.isMultiple(of: 2) ? "swift" : "python"
            let block = "// message \(i)\n" + (i.isMultiple(of: 2) ? swift40 : python40)
            let res = await highlighter.highlight(code: block, language: lang, colorScheme: i.isMultiple(of: 3) ? .dark : .light)
            XCTAssertNotNil(res)
        }
        let batch20Ms = (CFAbsoluteTimeGetCurrent() - t20) * 1000.0

        let memAfter = physFootprintMB()
        print(String(
            format: "HIGHLIGHTR_BENCHMARK coldFirst40Swift=%.1fms warm40Python=%.1fms first64KBSwift=%.1fms first64KBPython=%.1fms cacheHit=%.3fms batch20x40=%.1fms memBefore=%.1fMB memAfter=%.1fMB memDelta=%.1fMB",
            coldFirst40Ms, warmPy40Ms, first64SwiftMs, first64PythonMs, cacheHitMs, batch20Ms, memBefore, memAfter, memAfter - memBefore
        ))
    }

    func testNotificationServiceExtensionDoesNotBundleHighlightr() throws {
        let plugIns = try XCTUnwrap(Bundle.main.builtInPlugInsURL)
        let extensionURL = try XCTUnwrap(
            FileManager.default.contentsOfDirectory(at: plugIns, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent == "ntfyNSE.appex" }
        )
        let nseContents = try FileManager.default.contentsOfDirectory(atPath: extensionURL.path)
        XCTAssertFalse(
            nseContents.contains { $0.localizedCaseInsensitiveContains("highlight") },
            "ntfyNSE.appex must never bundle Highlightr (found: \(nseContents))"
        )
    }

    @MainActor
    func testMarkdownAttachmentAndCodeHighlightRenderLightAndDark() throws {
        let sampleMarkdown = """
        # Release 1.36 Verification Report

        Summary of automated checks from **build-agent**:

        | Check | Result | Duration |
        | --- | :---: | ---: |
        | Swift unit suite | Passed | 14.2 s |
        | NSE target isolation | Passed | 2.1 s |

        ### Patch Applied

        ```diff
        diff --git a/Sources/Router.swift b/Sources/Router.swift
        --- a/Sources/Router.swift
        +++ b/Sources/Router.swift
        @@ -12,4 +12,5 @@
         func open(_ file: URL) {
        -    presentQuickLook(file)
        +    if isMarkdown(file) { presentMarkdownViewer(file) }
        +    else { presentQuickLook(file) }
         }
        ```

        ### Swift Sample

        ```swift
        struct Deployment {
            let version = "1.36.0"
            func summary(ok: Bool) -> String {
                // Status line for operators
                return ok ? "Shipped \\(version)" : "Blocked"
            }
        }
        ```

        ### Python Worker

        ```python
        def notify(topic: str, count: int) -> dict:
            # Post structured status
            return {"topic": topic, "passed": count, "ok": True}
        ```

        ![Latency chart](https://monitoring.example.com/latency-136.png)
        """

        let mdURL = try writeTempFile(name: "release-136-report.md", content: sampleMarkdown)

        let store = Store.shared
        let sub = store.saveSubscription(baseUrl: "https://md-code-test.invalid", topic: "release-agent")
        defer { store.delete(subscription: sub) }

        let note = ntfy.Notification(context: store.context)
        note.id = "md-code-ui-1"
        note.time = Int64(Date().timeIntervalSince1970)
        note.title = "Build & Patch Summary"
        note.message = sampleMarkdown
        note.contentType = "text/markdown"
        note.tags = "agent,ci"
        note.read = false
        note.subscription = sub
        try store.context.save()

        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = scene?.screen.bounds ?? CGRect(
            x: 0, y: 0,
            width: UIDevice.current.userInterfaceIdiom == .pad ? 834 : 393,
            height: UIDevice.current.userInterfaceIdiom == .pad ? 1194 : 852
        )

        func renderAndCapture<V: View>(_ view: V, style: UIUserInterfaceStyle, name: String) {
            let host = UIHostingController(rootView: view)
            host.overrideUserInterfaceStyle = style
            let win = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: bounds)
            win.frame = bounds
            win.windowLevel = .alert + 1
            win.overrideUserInterfaceStyle = style
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.9))

            let format = UIGraphicsImageRendererFormat()
            format.scale = 2.0
            let img = UIGraphicsImageRenderer(size: bounds.size, format: format).image { _ in
                win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
            }
            let pngBytes = img.pngData()?.count ?? 0
            XCTAssertGreaterThan(pngBytes, 20_000, "Rendered \(name) must not be blank")

            if let jpeg = img.jpegData(compressionQuality: 0.72) {
                let attachment = XCTAttachment(data: jpeg, uniformTypeIdentifier: UTType.jpeg.identifier)
                attachment.name = "\(deviceTag)-\(name).jpg"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            win.isHidden = true
            win.rootViewController = nil
        }

        // 1. MessagePageView with syntax-coloured Swift, Python, and diff blocks (Light & Dark)
        let msgView = NavigationView {
            MessagePageView(notification: note).environmentObject(store)
        }.navigationViewStyle(.stack)
        renderAndCapture(msgView, style: .light, name: "message-code-light")
        renderAndCapture(msgView, style: .dark, name: "message-code-dark")

        // 2. MarkdownAttachmentView Formatted mode (Light & Dark)
        let viewerFormatted = MarkdownAttachmentView(url: mdURL, title: "release-136-report.md", initialMode: .formatted)
        renderAndCapture(viewerFormatted, style: .light, name: "attachment-formatted-light")
        renderAndCapture(viewerFormatted, style: .dark, name: "attachment-formatted-dark")

        // 3. MarkdownAttachmentView Raw mode (Light & Dark)
        let viewerRaw = MarkdownAttachmentView(url: mdURL, title: "release-136-report.md", initialMode: .raw)
        renderAndCapture(viewerRaw, style: .light, name: "attachment-raw-light")
        renderAndCapture(viewerRaw, style: .dark, name: "attachment-raw-dark")
    }
}
