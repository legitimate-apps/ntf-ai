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
}
