// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import StoreKit
import SwiftUI

/// The three one-time tips. They unlock nothing, and nothing about them leaves the device except what Apple's
/// purchase itself sends: no server, no feedback report, no log line.
enum TipSize: String, CaseIterable {
    case small, medium, large

    var productID: String { "\(Config.bundleIdBase).tip.\(rawValue)" }

    var title: String {
        switch self {
        case .small: return String(localized: "Small tip")
        case .medium: return String(localized: "Nice tip")
        case .large: return String(localized: "Big tip")
        }
    }
}

struct Tip: Identifiable {
    let size: TipSize
    /// Apple's price, in the person's own currency.
    let price: String
    /// Nil only for the made-up tips of `TipDebug`.
    let product: Product?
    var id: TipSize { size }
}

/// Loads the tips, buys one, and finishes every tip that arrives, on the page or later (Ask to Buy, an app that quit
/// halfway through a purchase).
@MainActor
final class TipStore: ObservableObject {
    static let shared = TipStore()
    static let tippedKey = "tipGiven"

    enum Prices { case loading, loaded([Tip]), unavailable }
    enum Purchase: Equatable { case idle, buying(TipSize), waitingForApproval, thanks, failed }

    @Published private(set) var prices = Prices.loading
    @Published private(set) var purchase = Purchase.idle
    @Published private(set) var paymentsAllowed = AppStore.canMakePayments
    private var updates: Task<Void, Never>?
    private var loading: Task<Void, Never>?

    var isLoaded: Bool {
        if case .loaded = prices { return true } else { return false }
    }

    /// From launch on: a tip approved or interrupted while the app was away is handed over once, right away.
    func start() {
        guard updates == nil else { return }
        updates = Task {
            for await result in StoreKit.Transaction.updates {
                if case .verified(let transaction) = result { await complete(transaction) }
            }
        }
    }

    /// Prices already shown stay up while they are read again, and when that fails.
    func load() async {
        if loading == nil {
            loading = Task {
                await readPrices()
                loading = nil
            }
        }
        await loading?.value
    }

    private func readPrices() async {
        paymentsAllowed = AppStore.canMakePayments
        if !isLoaded { prices = .loading }
        #if DEBUG
        if TipDebug.state != nil { return TipDebug.apply(to: self) }
        #endif
        let products = (try? await Product.products(for: TipSize.allCases.map(\.productID))) ?? []
        let tips = TipSize.allCases.compactMap { size in
            products.first { $0.id == size.productID }.map { Tip(size: size, price: $0.displayPrice, product: $0) }
        }
        if !tips.isEmpty { prices = .loaded(tips) } else if !isLoaded { prices = .unavailable }
    }

    func buy(_ tip: Tip) {
        if case .buying = purchase { return }
        purchase = .buying(tip.size)
        Task {
            guard let product = tip.product else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                purchase = .thanks
                return
            }
            do {
                switch try await confirm(product) {
                case .success(.verified(let transaction)): await complete(transaction)
                case .success(.unverified): purchase = .failed
                case .pending: purchase = .waitingForApproval
                case .userCancelled: purchase = .idle
                @unknown default: purchase = .idle
                }
            } catch StoreKitError.userCancelled {
                purchase = .idle
            } catch {
                purchase = .failed
            }
        }
    }

    /// Back to the buttons: "Leave another tip", or the page closed. A purchase under way keeps its place.
    func reset() {
        if case .buying = purchase { return }
        purchase = .idle
    }

    /// Apple's sheet opens over the window the person is in, which matters with several iPad windows.
    private func confirm(_ product: Product) async throws -> Product.PurchaseResult {
        if #available(iOS 17.0, *),
           let scene = UIApplication.shared.connectedScenes.first(where: { $0.activationState == .foregroundActive }) {
            return try await product.purchase(confirmIn: scene)
        }
        return try await product.purchase()
    }

    private func complete(_ transaction: StoreKit.Transaction) async {
        guard TipSize.allCases.contains(where: { $0.productID == transaction.productID }) else { return }
        await transaction.finish()
        // A refund arrives here too, and is no reason for thanks.
        guard transaction.revocationDate == nil else { return }
        UserDefaults.standard.set(true, forKey: Self.tippedKey)
        TipCard.shared.withdraw()
        purchase = .thanks
    }

    #if DEBUG
    fileprivate func show(_ prices: Prices, _ purchase: Purchase = .idle, paymentsAllowed: Bool = true) {
        self.prices = prices
        self.purchase = purchase
        self.paymentsAllowed = paymentsAllowed
    }
    #endif
}

/// Who sees the Inbox's tip card: someone who has clearly used the app for a while and never said they don't like it.
enum TipCardPolicy {
    static let minimumInstallAge: TimeInterval = 14 * 24 * 60 * 60
    static let minimumNotificationDays = 10
    /// Enough by itself: who keeps messages for a week at most never has ten days of them stored.
    static let minimumLaunches = 20
    /// The card is a question asked once, not a fixture: left alone this long, it goes for good.
    static let shownFor: TimeInterval = 3 * 24 * 60 * 60
    /// A Yes to "Enjoying notif?" just asked them for a review; one thing at a time.
    static let yesQuietPeriod: TimeInterval = 3 * 24 * 60 * 60

    struct Inputs {
        /// They closed the card or opened the tips from it.
        var answered: Bool
        var tipped: Bool
        /// When the card was first on screen.
        var firstShown: Date?
        var firstLaunch: Date?
        var notificationDays: Int
        var launchCount: Int
        /// "Not really" to "Enjoying notif?", ever.
        var lastDislike: Date?
        var lastYes: Date?
        var crashSinceLastLaunch: Bool
        var questionWaiting: Bool
        /// Another question, a sheet or the keyboard is up.
        var screenBusy: Bool
        /// The store returned the tips and this device may pay.
        var tipsLoaded: Bool
        var now: Date
    }

    static func shouldAsk(_ i: Inputs) -> Bool {
        guard !i.answered, !i.tipped, i.lastDislike == nil,
              let firstLaunch = i.firstLaunch, i.now.timeIntervalSince(firstLaunch) >= minimumInstallAge else { return false }
        if let firstShown = i.firstShown, i.now.timeIntervalSince(firstShown) >= shownFor { return false }
        if let lastYes = i.lastYes, i.now.timeIntervalSince(lastYes) < yesQuietPeriod { return false }
        let used = i.notificationDays >= minimumNotificationDays || i.launchCount >= minimumLaunches
        return used && !i.crashSinceLastLaunch && !i.questionWaiting
            && !i.screenBusy && i.tipsLoaded
    }
}

/// Whether the Inbox shows the card. Decided a moment after the Inbox comes to the front, never while it draws.
@MainActor
final class TipCard: ObservableObject {
    static let shared = TipCard()
    static let answeredKey = "tipCardAnswered"
    static let firstShownKey = "tipCardFirstShown"

    @Published private(set) var showing = false
    private let defaults = UserDefaults.standard
    /// The count reads the store, so it is kept for the day.
    private var counted: (day: Date, days: Int)?

    func consider() async {
        #if DEBUG
        // Every other state goes through the real policy, with the pretend tips.
        if TipDebug.state == "card" {
            await TipStore.shared.load()
            showing = !defaults.bool(forKey: Self.answeredKey)
            return
        }
        #endif
        // The cheap answers first, then the store, then Apple: most people never get past the first.
        guard TipCardPolicy.shouldAsk(inputs(notificationDays: .max, tipsLoaded: true)) else { return withdraw() }
        let days = notificationDays()
        guard TipCardPolicy.shouldAsk(inputs(notificationDays: days, tipsLoaded: true)) else { return withdraw() }
        await TipStore.shared.load()
        // Loading takes a while; something may have come up meanwhile.
        guard !Task.isCancelled else { return }
        showing = TipCardPolicy.shouldAsk(inputs(
            notificationDays: days, tipsLoaded: TipStore.shared.isLoaded && TipStore.shared.paymentsAllowed))
        if showing, defaults.object(forKey: Self.firstShownKey) == nil { defaults.set(Date(), forKey: Self.firstShownKey) }
    }

    /// Either button: the card never comes back.
    func answer() {
        defaults.set(true, forKey: Self.answeredKey)
        showing = false
    }

    /// Away for now, for something that matters more; `consider` may bring it back another time.
    func withdraw() {
        if showing { showing = false }
    }

    private func inputs(notificationDays: Int, tipsLoaded: Bool) -> TipCardPolicy.Inputs {
        .init(answered: defaults.bool(forKey: Self.answeredKey), tipped: defaults.bool(forKey: TipStore.tippedKey),
              firstShown: defaults.object(forKey: Self.firstShownKey) as? Date,
              firstLaunch: defaults.object(forKey: LaunchExperience.firstLaunchKey) as? Date,
              notificationDays: notificationDays, launchCount: defaults.integer(forKey: ReviewPrompt.launchCountKey),
              lastDislike: defaults.object(forKey: ReviewPrompt.dislikeKey) as? Date,
              lastYes: defaults.object(forKey: ReviewPrompt.yesKey) as? Date,
              crashSinceLastLaunch: ReviewPrompt.shared.crashedSinceLastLaunch(DiagnosticReportStore.shared.latestCrashArrival()),
              questionWaiting: !WaitingObservable.shared.notifications.isEmpty,
              screenBusy: ReviewPrompt.shared.asking || FeedbackCenter.screenBusy() || FeedbackCenter.editingText(),
              tipsLoaded: tipsLoaded, now: Date())
    }

    private func notificationDays() -> Int {
        let today = Calendar.current.startOfDay(for: Date())
        if let counted, counted.day == today { return counted.days }
        guard let firstLaunch = defaults.object(forKey: LaunchExperience.firstLaunchKey) as? Date else { return 0 }
        let days = Store.shared.notificationDays(since: firstLaunch, upTo: TipCardPolicy.minimumNotificationDays)
        counted = (today, days)
        return days
    }
}

#if DEBUG
/// Simulator evidence, without the store:
/// `-ntfyDebugTips loaded|empty|thanks|card|loading|blocked|waiting|failed`. A tip bought here is only pretend.
@MainActor
enum TipDebug {
    static let state: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let i = arguments.firstIndex(of: "-ntfyDebugTips"), i + 1 < arguments.count else { return nil }
        return arguments[i + 1]
    }()
    private static var applied = false

    static func apply(to store: TipStore) {
        // Once, so the page then behaves as it would: Try again loads, "Leave another tip" brings the buttons back.
        guard !applied else {
            if !store.isLoaded { store.show(.loaded(tips)) }
            return
        }
        applied = true
        switch state {
        case "empty": store.show(.unavailable)
        case "loading": store.show(.loading)
        case "blocked": store.show(.loaded(tips), paymentsAllowed: false)
        case "thanks": store.show(.loaded(tips), .thanks)
        case "waiting": store.show(.loaded(tips), .waitingForApproval)
        case "failed": store.show(.loaded(tips), .failed)
        default: store.show(.loaded(tips))
        }
    }

    private static let tips = zip(TipSize.allCases, ["$2.99", "$4.99", "$9.99"]).map { Tip(size: $0, price: $1, product: nil) }
}
#endif
