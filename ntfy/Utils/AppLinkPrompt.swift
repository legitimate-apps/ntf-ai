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

/// The link question's own window. Without its alert it is a clear pane over the whole app that takes every tap, which
/// froze the app from 1.46 on, so then it lets them through.
final class AppLinkWindow: UIWindow {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        rootViewController?.presentedViewController == nil ? nil : super.hitTest(point, with: event)
    }

    /// The app's own window among `windows`: the key one, or the one that was before a link question came up. Its
    /// sheets are the ones to close before another screen opens; the question stays up over it.
    static func appWindow(in windows: [UIWindow]) -> UIWindow? {
        let own = windows.filter { !($0 is AppLinkWindow) }
        return own.first(where: \.isKeyWindow) ?? own.first { !$0.isHidden && $0.windowLevel == .normal }
    }
}

/// Shows the "Open another app?" alert in its own window above the app, so it shows over any
/// sheet, survives the navigation a notification tap starts, and waits on a cold launch until the
/// app is on screen. The window is key only while its alert is up, so a keyboard's Return reaches
/// the alert (1.46); closing hands key back to the window that had it, where the app's own views
/// find their presenter.
final class AppLinkPrompter {
    static let shared = AppLinkPrompter(memory: .shared, presents: NSClassFromString("XCTestCase") == nil)

    enum Choice { case open, always, cancel }

    /// The one link being asked about. The alert covers the app, so a second one can only come from
    /// another notification the person tapped: it takes the first one's place.
    private(set) var current: AppLinkRequest?
    /// Names the prompt that is up, so an answer or a retry of a replaced one does nothing.
    private(set) var ticket = 0
    let memory: AppLinkMemory
    /// Off under tests: the request holds the slot until `respond` is called.
    let presents: Bool
    var opener: (URL, @escaping (Bool) -> Void) -> Void = { url, done in
        UIApplication.shared.open(url, options: [:], completionHandler: done)
    }
    /// Told when nothing on the device opened a link; tests read it.
    var onUnopened: (URL) -> Void = { _ in }
    private var window: UIWindow?
    /// The window that was key before the alert's took over.
    private weak var previousKey: UIWindow?
    /// About 15 seconds of retries for the UI to come up on a cold launch.
    private static let maxAttempts = 60

    init(memory: AppLinkMemory, presents: Bool) {
        self.memory = memory
        self.presents = presents
    }

    /// Asks about this link. A prompt left unanswered (the app was in the background, or its window
    /// was closed) gives way, so the latest tap is always the one asked about.
    /// - Returns: the ticket its answer must carry.
    @discardableResult
    func ask(_ request: AppLinkRequest) -> Int {
        close()
        current = request
        ticket += 1
        if presents { presentWhenReady(ticket, attempt: 0) }
        return ticket
    }

    /// The person's answer to the prompt with this ticket; one for a replaced prompt does nothing.
    func respond(_ choice: Choice, ticket: Int) {
        guard ticket == self.ticket, let request = current else { return }
        current = nil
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

    static func alwaysTitle() -> String { String(localized: "Always for this topic") }

    // MARK: Presenting

    private func presentWhenReady(_ ticket: Int, attempt: Int) {
        guard ticket == self.ticket, let request = current else { return }
        if UIApplication.shared.applicationState == .active, let scene = Self.activeScene() {
            present(request, ticket: ticket, in: scene)
        } else if attempt < Self.maxAttempts {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.presentWhenReady(ticket, attempt: attempt + 1)
            }
        } else {
            Log.w("AppLinkPrompter", "The app never came on screen; dropping the link prompt")
            current = nil
        }
    }

    private func present(_ request: AppLinkRequest, ticket: Int, in scene: UIWindowScene) {
        let alert = UIAlertController(title: Self.title(), message: Self.message(request), preferredStyle: .alert)
        let open = UIAlertAction(title: String(localized: "Open"), style: .default) { [weak self] _ in
            self?.answer(.open, ticket: ticket)
        }
        alert.addAction(open)
        // Return on a keyboard opens: the person tapped the button to open this link.
        alert.prefer(open)
        if AppLink.canRemember(request.url) {
            alert.addAction(UIAlertAction(title: Self.alwaysTitle(), style: .default) { [weak self] _ in
                self?.answer(.always, ticket: ticket)
            })
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel) { [weak self] _ in
            self?.answer(.cancel, ticket: ticket)
        })
        alert.view.accessibilityIdentifier = "app-link-prompt"
        show(alert, in: scene)
    }

    /// A button of a prompt: a replaced prompt's late answer must not close the one now up.
    private func answer(_ choice: Choice, ticket: Int) {
        guard ticket == self.ticket else { return }
        close()
        respond(choice, ticket: ticket)
    }

    private func showUnopened(_ url: URL) {
        guard presents, current == nil, let scene = Self.activeScene() else { return }
        let alert = UIAlertController(
            title: String(localized: "Couldn't open this link"),
            message: String(format: String(localized: "No app on this device opens %@ links."), url.scheme?.lowercased() ?? ""),
            preferredStyle: .alert)
        let ok = UIAlertAction(title: String(localized: "OK"), style: .default) { [weak self] _ in self?.close() }
        alert.addAction(ok)
        alert.prefer(ok)
        show(alert, in: scene)
    }

    private func show(_ alert: UIAlertController, in scene: UIWindowScene) {
        close()
        let host = UIViewController()
        host.view.backgroundColor = .clear
        let window = AppLinkWindow(windowScene: scene)
        window.windowLevel = .alert
        window.backgroundColor = .clear
        window.rootViewController = host
        previousKey = scene.windows.first(where: \.isKeyWindow)
        window.makeKeyAndVisible()
        self.window = window
        host.present(alert, animated: true)
    }

    private func close() {
        guard let window else { return }
        // With no window key before the alert (a cold launch), the app's own window takes key: sharing, Quick Look and
        // sign-in find their presenter there.
        let back = previousKey ?? window.windowScene?.windows.first { $0 !== window && !$0.isHidden && $0.windowLevel == .normal }
        window.isHidden = true
        self.window = nil
        back?.makeKey()
        previousKey = nil
    }

    private static func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive }
        return scenes.first { $0.windows.contains(where: \.isKeyWindow) } ?? scenes.first { !$0.windows.isEmpty }
    }
}
