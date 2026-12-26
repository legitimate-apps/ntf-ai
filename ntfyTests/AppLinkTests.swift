// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
@testable import ntfy

/// 1.45: which links a message's button may open, which ask first and which never open.
final class AppLinkTests: XCTestCase {
    private func url(_ s: String) -> URL { URL(string: s)! }

    func testWebAndComposerLinksOpenAsBefore() {
        for s in ["https://example.com/pr/1", "HTTP://example.com", "mailto:ops@example.com", "tel:+15551234567", "sms:+15551234567"] {
            XCTAssertEqual(AppLink.decide(s), .open(url(s)), s)
        }
        XCTAssertEqual(AppLink.decide("  https://example.com  "), .open(url("https://example.com")))
    }

    func testAnotherAppsLinkAsksUntilItsSchemeIsAllowed() {
        let dashboard = "homeassistant://navigate/lovelace/security"
        XCTAssertEqual(AppLink.decide(dashboard), .ask(url(dashboard)))
        XCTAssertEqual(AppLink.decide("HomeAssistant://navigate/x", always: ["homeassistant"]), .open(url("HomeAssistant://navigate/x")))
        XCTAssertEqual(AppLink.decide(dashboard, always: ["ssh", "spotify"]), .ask(url(dashboard)))
        for s in ["ssh://pi@10.0.0.4", "spotify:track:abc", "geo:40.7,-74.0", "shortcuts://run-shortcut?name=Lights", "maps://?q=cafe"] {
            XCTAssertEqual(AppLink.decide(s), .ask(url(s)), s)
        }
    }

    func testDangerousAndEmptyLinksNeverOpenEvenWhenAllowed() {
        for s in ["file:///etc/hosts", "javascript:alert(1)", "data:text/html,hi", "blob:https://x/1", "about:blank", "vbscript:x",
                  "itms-services://?action=download-manifest&url=https://x", "prefs:root=General", "App-Prefs:root=General",
                  "app-settings:", "https://", "http:///x", "homeassistant:", "homeassistant://", "no-scheme/path", "", "   "] {
            let scheme = s.split(separator: ":").first.map { $0.lowercased() } ?? ""
            XCTAssertEqual(AppLink.decide(s), .refuse, s)
            XCTAssertEqual(AppLink.decide(s, always: [scheme]), .refuse, "allowed: \(s)")
        }
        XCTAssertEqual(AppLink.decide(nil), .refuse)
    }

    func testAnInstallLinkInAMessageIsPlainTextAndAStoreLinkIsNot() {
        func links(_ body: String, _ type: String? = nil) -> [String] {
            renderMessageBody(body, contentType: type).runs.compactMap { $0.link?.absoluteString }
        }
        let install = "Get it: itms-services://?action=download-manifest&url=https://x.example/m.plist now"
        XCTAssertEqual(links(install), [])
        // Foundation's Markdown links the web address inside it, which opens the browser like any other.
        XCTAssertEqual(links(install, "text/markdown"), ["https://x.example/m.plist"])
        XCTAssertEqual(links("Read file:///etc/hosts"), [])
        let written = "[Install](itms-services://?action=download-manifest&url=https://x.example/m.plist) [run](shortcuts://run-shortcut?name=x) [docs](https://ntfy.sh/docs)"
        XCTAssertEqual(links(written, "text/markdown"), ["https://ntfy.sh/docs"])
        // One formatted line is shown as the message's title.
        let title = MessageDisplay(title: written, body: "", markdown: true).titleText
        XCTAssertEqual(title?.runs.compactMap { $0.link?.absoluteString }, ["https://ntfy.sh/docs"])
        XCTAssertEqual(links("See https://ntfy.sh/docs now"), ["https://ntfy.sh/docs"])
        let testFlight = "itms-beta://beta.itunes.apple.com/v1/app/1"
        XCTAssertEqual(AppLink.decide(testFlight), .ask(url(testFlight)))
    }

    /// A message without a title shows its first line as the headline, so a message that is only a link has it there
    /// and nowhere else. Up to 1.49.1 such a link couldn't be tapped.
    func testALinkInTheHeadlineIsALink() {
        func links(title: String? = nil, _ body: String, _ type: String? = nil) -> [String] {
            MessageDisplay.of(title: title, body: body, contentType: type).titleText?.runs.compactMap { $0.link?.absoluteString } ?? []
        }
        for type in [nil, "text/markdown"] {
            XCTAssertEqual(links("https://example.com/a?b=1", type), ["https://example.com/a?b=1"])
            XCTAssertEqual(links("Build 12: https://example.com/12\nAll tests passed", type), ["https://example.com/12"])
            XCTAssertEqual(links(title: "Door: http://192.168.1.10:8123/x", "Open", type), ["http://192.168.1.10:8123/x"])
            XCTAssertEqual(links("Read file:///etc/hosts", type), [])
        }
    }

    func testALinkThatCouldReadAsSomethingElseIsRefused() {
        for s in ["homeassistant://navigate/\u{202E}ytiruces", "homeassistant://navigate/\u{2066}x", "homeassistant://a\nb", "homeassistant://a\u{0000}b",
                  "homeassistant://\u{200B}navigate/x"] {
            XCTAssertEqual(AppLink.decide(s), .refuse, s.debugDescription)
        }
    }

    func testTheAppsOwnSchemesAreRefused() {
        let own = (Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? [])
            .flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        for scheme in own { XCTAssertEqual(AppLink.decide("\(scheme)://ntfy.sh/topic", always: [scheme.lowercased()]), .refuse, scheme) }
    }

    func testShortcutsAreAskedEveryTime() {
        XCTAssertFalse(AppLink.canRemember(url("shortcuts://run-shortcut?name=Lights")))
        XCTAssertFalse(AppLink.canRemember(url("Workflow://run-workflow?name=Lights")))
        XCTAssertTrue(AppLink.canRemember(url("homeassistant://navigate/x")))
        let run = "shortcuts://run-shortcut?name=Lights"
        XCTAssertEqual(AppLink.decide(run, always: ["shortcuts"]), .ask(url(run)))
    }

    func testAButtonShowsForEveryLinkThatCanOpen() {
        func view(_ s: String?) -> Action {
            Action(id: "v", action: "view", label: "Open", url: s, method: nil, headers: nil, body: nil, clear: nil)
        }
        XCTAssertTrue(AppLink.offers(view("homeassistant://navigate/x")))
        XCTAssertTrue(AppLink.offers(view("https://example.com")))
        XCTAssertFalse(AppLink.offers(view("file:///etc/hosts")))
        XCTAssertFalse(AppLink.offers(view(nil)))
        XCTAssertTrue(AppLink.offers(Action(id: "h", action: "http", label: "Go", url: nil, method: nil, headers: nil, body: nil, clear: nil)))
    }

    func testMarkdownKeepsItsStricterList() {
        XCTAssertNil(ClickURL.url(from: "homeassistant://navigate/x"))
    }

    // MARK: A left-out button says why (1.46)

    private func view(_ label: String, _ link: String?) -> Action {
        Action(id: label, action: "view", label: label, url: link, method: nil, headers: nil, body: nil, clear: nil)
    }

    func testEveryLinkThatGetsNoButtonHasAReasonAndNoOtherDoes() {
        XCTAssertEqual(AppLink.refusal("file:///var/log/x.txt"), .scheme("file"))
        XCTAssertEqual(AppLink.refusal("App-Prefs:root=General"), .scheme("prefs"))
        XCTAssertEqual(AppLink.refusal("itms-services://?action=download-manifest&url=https://x"), .scheme("itms"))
        for s in [nil, "", "dashboard", "https://", "homeassistant://", "homeassistant://a\u{202E}b"] { XCTAssertEqual(AppLink.refusal(s), .broken, s ?? "nil") }
        for s in ["https://example.com", "tel:+15551234567", "homeassistant://navigate/x"] { XCTAssertNil(AppLink.refusal(s), s) }
        let lines = LeftOutButton.list([view("Open log", "file:///x"), view("Docs", "https://example.com"), view("Lights", "homeassistant://"),
                                        Action(id: "h", action: "http", label: "Go", url: nil, method: nil, headers: nil, body: nil, clear: nil)])
        XCTAssertEqual(lines.map { AppLink.plainLabel($0.text, limit: 200) },
                       ["No “Open log” button: notif doesn't open file: links.", "No “Lights” button: its link is missing or not valid."])
        XCTAssertEqual(LeftOutButton.list((0..<50).map { view("b\($0)", "file:///x") }).count, LeftOutButton.maxLines)
    }

    func testTheSendersLabelIsCleanedAndCapped() {
        XCTAssertEqual(AppLink.plainLabel("  Open\n\n the\tlog \u{202E}gnp\u{200B}\u{0007} "), "Open the log gnp")
        XCTAssertEqual(AppLink.plainLabel("\u{2699}\u{FE0F} Setup \u{1F9D1}\u{200D}\u{1F4BB}"), "\u{2699}\u{FE0F} Setup \u{1F9D1}\u{200D}\u{1F4BB}")
        XCTAssertEqual(AppLink.plainLabel(String(repeating: "a", count: 5000)), String(repeating: "a", count: 39) + "…")
        XCTAssertLessThanOrEqual(AppLink.plainLabel("a" + String(repeating: "\u{0301}", count: 5000)).unicodeScalars.count, 8)
        XCTAssertEqual(AppLink.plainLabel("\u{200B}\u{2066}"), "")
    }

    func testAnInvitationAndAQuestionsLinkGetNoLine() {
        let json = Data(#"{"v":1,"server":"https://ntfy.sh","topic":"news"}"#.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let carrier = view("Open in notif", "https://ntf-ai.app/docs/agents#topic-v1=" + json)
        XCTAssertTrue(TopicInvite.isInvitation([carrier]), "premise")
        XCTAssertEqual(LeftOutButton.list([carrier, view("Open log", "file:///x")]), [])
        XCTAssertEqual(LeftOutButton.list([view("Answer in notif", "https://ntf-ai.app/docs/agents#ask-v2=e30")]), [])
    }
}
