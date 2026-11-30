// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
import SwiftUI
import UIKit
import ImageIO
import UniformTypeIdentifiers
import UserNotifications
@testable import ntfy

/// Red→green and fixture-driven tests for full CommonMark + GFM Markdown rendering (#74).
final class MarkdownRendererRedTests: XCTestCase {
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
