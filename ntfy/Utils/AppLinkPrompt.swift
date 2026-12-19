// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import UIKit

/// A tapped link to another app, waiting for the person's answer.
struct AppLinkRequest: Equatable {
    let url: URL
    let baseUrl: String?
    let topic: String?
    /// The topic as the person knows it: its display name, else its name.
    let topicName: String
}

/// One prompt at a time: while one link waits for an answer, another tap's link is dropped, so a
/// burst of messages can't stack alerts or have one answer open a different link.
struct AppLinkPromptSlot {
    private(set) var current: AppLinkRequest?

    mutating func claim(_ request: AppLinkRequest) -> Bool {
        guard current == nil else { return false }
        current = request
        return true
    }

    mutating func release() { current = nil }
}

/// From 1.45: every tap on a message's link (a `view` button, the click URL, from the list, the
/// message page or the notification) comes here. Web, mail, phone and message links open as before;
/// another app's link asks first with one system alert, over whatever screen is up.
final class AppLinkGate {
    static let shared = AppLinkGate(prompter: .shared, memory: .shared)

    let prompter: AppLinkPrompter
    let memory: AppLinkMemory

    init(prompter: AppLinkPrompter, memory: AppLinkMemory) {
        self.prompter = prompter
        self.memory = memory
    }

    /// - Parameter open: how this surface opens a web or composer link (the in-app browser, the
    ///   system). Another app's link always goes through `UIApplication.open`, so a link nothing on
    ///   the device opens is reported.
    /// - Returns: what was decided, for logging and tests.
    @discardableResult
    func handle(_ raw: String?, baseUrl: String?, topic: String?, open: @escaping (URL) -> Void) -> AppLink.Decision {
        let decision = AppLink.decide(raw, always: memory.schemes(baseUrl: baseUrl, topic: topic))
        switch decision {
        case .open(let url):
            if ClickURL.url(from: raw) != nil { open(url) } else { onMain { self.prompter.launch(url) } }
        case .ask(let url):
            let name = Self.topicName(baseUrl: baseUrl, topic: topic)
            onMain { self.prompter.ask(AppLinkRequest(url: url, baseUrl: baseUrl, topic: topic, topicName: name)) }
        case .refuse:
            Log.w("AppLinkGate", "Refusing a link that never opens", raw ?? "")
        }
        return decision
    }

    private static func topicName(baseUrl: String?, topic: String?) -> String {
        guard let topic, !topic.isEmpty else { return "" }
        if let baseUrl, let name = Store.shared.subscriptionDisplayName(baseUrl: baseUrl, topic: topic), !name.isEmpty { return name }
        return topic
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}

/// Shows the "Open another app?" alert in its own window above the app, so it shows over any
/// sheet, survives the navigation a notification tap starts, and waits on a cold launch until the
/// app is on screen. The window is never made key: the app's own views keep finding their
/// presenter in the key window.
final class AppLinkPrompter {
    static let shared = AppLinkPrompter(memory: .shared, presents: NSClassFromString("XCTestCase") == nil)

    enum Choice { case open, always, cancel }

    private(set) var slot = AppLinkPromptSlot()
    let memory: AppLinkMemory
    /// Off under tests: the request holds the slot until `respond` is called.
    let presents: Bool
    var opener: (URL, @escaping (Bool) -> Void) -> Void = { url, done in
        UIApplication.shared.open(url, options: [:], completionHandler: done)
    }
    /// Told when nothing on the device opened a link; tests read it.
    var onUnopened: (URL) -> Void = { _ in }
    private var window: UIWindow?
    /// About 15 seconds of retries for the UI to come up on a cold launch.
    private static let maxAttempts = 60

    init(memory: AppLinkMemory, presents: Bool) {
        self.memory = memory
        self.presents = presents
    }

    /// - Returns: false when another prompt is already up; this link is then dropped.
    @discardableResult
    func ask(_ request: AppLinkRequest) -> Bool {
        guard slot.claim(request) else {
            Log.d("AppLinkPrompter", "A prompt is already up; dropping this link", request.url.scheme ?? "")
            return false
        }
        if presents { presentWhenReady(request, attempt: 0) }
        return true
    }

    /// The person's answer to the prompt that is up.
    func respond(_ choice: Choice) {
        guard let request = slot.current else { return }
        slot.release()
        switch choice {
        case .cancel: return
        case .always: memory.remember(request.url, baseUrl: request.baseUrl, topic: request.topic)
        case .open: break
        }
        launch(request.url)
    }

    /// Opens another app's link; says so when nothing on the device opens it.
    func launch(_ url: URL) {
        opener(url) { [weak self] opened in
            guard !opened else { return }
            DispatchQueue.main.async {
                Log.w("AppLinkPrompter", "Nothing on this device opened the link", url.scheme ?? "")
                self?.onUnopened(url)
                self?.showUnopened(url)
            }
        }
    }

    // MARK: Text

    static func title() -> String { String(localized: "Open another app?") }

    static func message(_ request: AppLinkRequest) -> String {
        String(format: String(localized: "A message in %1$@ wants to open this link:\n\n%2$@"),
               request.topicName, AppLink.displayed(request.url.absoluteString))
    }

    static func alwaysTitle(_ url: URL) -> String {
        String(format: String(localized: "Always open %@ links from this topic"), url.scheme?.lowercased() ?? "")
    }

    // MARK: Presenting

    private func presentWhenReady(_ request: AppLinkRequest, attempt: Int) {
        guard slot.current == request else { return }
        if UIApplication.shared.applicationState == .active, let scene = Self.activeScene() {
            present(request, in: scene)
        } else if attempt < Self.maxAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.presentWhenReady(request, attempt: attempt + 1)
            }
        } else {
            Log.w("AppLinkPrompter", "The app never came on screen; dropping the link prompt")
            slot.release()
        }
    }

    private func present(_ request: AppLinkRequest, in scene: UIWindowScene) {
        let alert = UIAlertController(title: Self.title(), message: Self.message(request), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "Open"), style: .default) { [weak self] _ in
            self?.close(); self?.respond(.open)
        })
        if AppLink.canRemember(request.url) {
            alert.addAction(UIAlertAction(title: Self.alwaysTitle(request.url), style: .default) { [weak self] _ in
                self?.close(); self?.respond(.always)
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in
            self?.close(); self?.respond(.cancel)
        })
        alert.view.accessibilityIdentifier = "app-link-prompt"
        show(alert, in: scene)
    }

    private func showUnopened(_ url: URL) {
        guard presents, window == nil, let scene = Self.activeScene() else { return }
        let alert = UIAlertController(
            title: String(localized: "Couldn't open this link"),
            message: String(format: String(localized: "No app on this device opens %@ links."), url.scheme?.lowercased() ?? ""),
            preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: String(localized: "OK"), style: .default) { [weak self] _ in self?.close() })
        show(alert, in: scene)
    }

    private func show(_ alert: UIAlertController, in scene: UIWindowScene) {
        let host = UIViewController()
        host.view.backgroundColor = .clear
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        host.present(alert, animated: true)
    }

    private func close() {
        window?.isHidden = true
        window = nil
    }

    private static func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        return scenes.first { $0.windows.contains(where: \.isKeyWindow) } ?? scenes.first { !$0.windows.isEmpty }
    }
}
