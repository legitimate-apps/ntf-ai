// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import UIKit
import StoreKit
import UserNotifications
import CoreData

/// When to ask "Enjoying notif?" (operator, 2026-11-19). Yes asks the system for the App Store
/// review sheet, which iOS may silently not show (three times a year at most, never in TestFlight).
/// Not really opens the feedback form instead.
enum ReviewPromptPolicy {
    /// Three days, like `minimumNotificationDays`: someone whose notifications came on three days knows
    /// whether the app works for them. It was a week until 1.48.
    static let minimumInstallAge: TimeInterval = 3 * 24 * 60 * 60
    static let minimumLaunches = 5
    /// Days notifications arrived on, the sign of use for someone who answers from the Lock Screen and seldom
    /// starts the app: either this or the launches is enough.
    static let minimumNotificationDays = 3
    static let dislikeQuietPeriod: TimeInterval = 120 * 24 * 60 * 60
    /// Apple shows its review sheet at most three times in 365 days, so asking again sooner after a Yes only
    /// repeats the question (releases come every few days).
    static let yesQuietPeriod: TimeInterval = 122 * 24 * 60 * 60

    struct Inputs {
        var current: String
        var lastPrompted: String?
        var lastDislike: Date?
        var lastYes: Date?
        var firstLaunch: Date?
        var launchCount: Int
        var notificationDays: Int
        /// A notification arrived or an agent question was answered in this app session.
        var goodMomentThisSession: Bool
        var crashSinceLastLaunch: Bool
        var questionWaiting: Bool
        var notificationsAuthorized: Bool
        var topicsHealthy: Bool
        var now: Date
    }

    static func shouldAsk(_ i: Inputs) -> Bool {
        guard let firstLaunch = i.firstLaunch, i.now.timeIntervalSince(firstLaunch) >= minimumInstallAge else { return false }
        if let lastDislike = i.lastDislike, i.now.timeIntervalSince(lastDislike) < dislikeQuietPeriod { return false }
        if let lastYes = i.lastYes, i.now.timeIntervalSince(lastYes) < yesQuietPeriod { return false }
        let used = i.launchCount >= minimumLaunches || i.notificationDays >= minimumNotificationDays
        return used && i.lastPrompted != i.current && i.goodMomentThisSession
            && !i.crashSinceLastLaunch && !i.questionWaiting && i.notificationsAuthorized && i.topicsHealthy
    }
}

final class ReviewPrompt: ObservableObject {
    static let shared = ReviewPrompt()
    static let launchCountKey = "reviewLaunchCount"
    static let launchStartKey = "reviewLastLaunchStart"
    static let dislikeKey = "reviewLastDislikeDate"
    static let yesKey = "reviewLastYesDate"
    static let leftFrontKey = "reviewLastLeftFront"
    /// Shared with the review request this replaces, so a version that already asked never asks again.
    static let promptedKey = LaunchExperience.reviewKey

    @Published var asking = false
    private(set) var goodMoment = false
    private var previousLaunchStart: Date?
    private var launched = false
    /// Looks left for this good moment while delivery health is still unknown (see `considerAsking`).
    private var healthChecks = 0
    private let defaults: UserDefaults
    private let current: String
    private let store: () -> Store

    init(defaults: UserDefaults = .standard,
         current: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
         store: @escaping () -> Store = { Store.shared }) {
        self.defaults = defaults
        self.current = current
        self.store = store
    }

    /// Once per process.
    func recordLaunch(now: Date = Date()) {
        guard !launched else { return }
        launched = true
        previousLaunchStart = defaults.object(forKey: Self.launchStartKey) as? Date
        defaults.set(now, forKey: Self.launchStartKey)
        defaults.set(defaults.integer(forKey: Self.launchCountKey) + 1, forKey: Self.launchCountKey)
    }

    /// A notification arrived or an agent's question was answered. Ask a moment later, if at all.
    func noteGoodMoment() {
        DispatchQueue.main.async {
            self.goodMoment = true
            self.healthChecks = 0
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { self.considerAsking() }
        }
    }

    /// The app went to the background: notifications stored after this arrived while it was away.
    func noteLeftFront(now: Date = Date()) {
        defaults.set(now, forKey: Self.leftFrontKey)
    }

    /// The app came to the front. A notification that arrived while it was away is a good moment too, so
    /// someone who reads and answers on the Lock Screen can be asked on the occasions they open the app.
    func noteBackInFront() {
        healthChecks = 0
        if !goodMoment, let away = defaults.object(forKey: Self.leftFrontKey) as? Date,
           store().hasNotification(after: away) {
            goodMoment = true
        }
    }

    func crashedSinceLastLaunch(_ crashArrival: Date?) -> Bool {
        crashArrival.map { crash in previousLaunchStart.map { crash >= $0 } ?? true } ?? false
    }

    func inputs(now: Date, crashArrival: Date?, questionWaiting: Bool,
                notificationsAuthorized: Bool, topicsHealthy: Bool) -> ReviewPromptPolicy.Inputs {
        let firstLaunch = defaults.object(forKey: LaunchExperience.firstLaunchKey) as? Date
        let launches = defaults.integer(forKey: Self.launchCountKey)
        // Counted only when the launches fall short: it reads the store.
        let days = launches >= ReviewPromptPolicy.minimumLaunches ? 0
            : firstLaunch.map { store().notificationDays(since: $0) } ?? 0
        return .init(current: current, lastPrompted: defaults.string(forKey: Self.promptedKey),
                     lastDislike: defaults.object(forKey: Self.dislikeKey) as? Date,
                     lastYes: defaults.object(forKey: Self.yesKey) as? Date,
                     firstLaunch: firstLaunch, launchCount: launches, notificationDays: days,
                     goodMomentThisSession: goodMoment, crashSinceLastLaunch: crashedSinceLastLaunch(crashArrival),
                     questionWaiting: questionWaiting, notificationsAuthorized: notificationsAuthorized,
                     topicsHealthy: topicsHealthy, now: now)
    }

    /// Asks only while the app is in front with nothing else on screen.
    func considerAsking() {
        guard goodMoment, !asking, UIApplication.shared.applicationState == .active,
              defaults.string(forKey: Self.promptedKey) != current else { return }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            DispatchQueue.main.async {
                let inputs = self.inputs(now: Date(), crashArrival: DiagnosticReportStore.shared.latestCrashArrival(),
                                         questionWaiting: !WaitingObservable.shared.notifications.isEmpty,
                                         notificationsAuthorized: settings.authorizationStatus == .authorized,
                                         topicsHealthy: LaunchExperience.topicsHealthy())
                guard ReviewPromptPolicy.shouldAsk(inputs), !FeedbackCenter.screenBusy(), !FeedbackCenter.editingText() else {
                    // Delivery health is known only once this launch has polled every topic, which can take longer
                    // than the moment's 2.5 s after a tap opens the app; look again for a while rather than let the
                    // moment pass with nothing left to ask again.
                    var polled = inputs
                    polled.topicsHealthy = true
                    if !inputs.topicsHealthy, ReviewPromptPolicy.shouldAsk(polled), self.healthChecks < 6 {
                        self.healthChecks += 1
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.considerAsking() }
                    }
                    return
                }
                self.defaults.set(self.current, forKey: Self.promptedKey)
                Log.d("ReviewPrompt", "Asking whether the app is enjoyed, version \(self.current)")
                self.asking = true
                // One question at a time: the Inbox's tip card steps aside.
                Task { @MainActor in TipCard.shared.withdraw() }
            }
        }
    }

    func answeredYes(now: Date = Date()) {
        defaults.set(now, forKey: Self.yesKey)
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        Task { @MainActor in
            if #available(iOS 16.0, *) { AppStore.requestReview(in: scene) }
            else { SKStoreReviewController.requestReview(in: scene) }
        }
    }

    func answeredNotReally(now: Date = Date()) {
        defaults.set(now, forKey: Self.dislikeKey)
        FeedbackCenter.shared.present(kind: .dislike, source: .reviewPrompt)
    }
}

extension DiagnosticReportStore {
    /// When the newest crash report reached this device (its file's creation), if any is kept.
    func latestCrashArrival() -> Date? {
        guard let reports = try? reports() else { return nil }
        return reports.filter { $0.kind == .crash }.compactMap { report in
            (try? file(for: report)).flatMap { try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate }
        }.max()
    }
}

extension Store {
    /// Whether a notification stored here was sent after `date` (message time, seconds).
    func hasNotification(after date: Date) -> Bool {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "Notification")
        request.predicate = NSPredicate(format: "time > %lld", Int64(date.timeIntervalSince1970))
        request.fetchLimit = 1
        return ((try? context.count(for: request)) ?? 0) > 0
    }

    /// The same count, newest day first and no further than `limit`: one indexed look per day, so a topic with
    /// thousands of messages a day costs no more than a quiet one, and doesn't crowd out the other days.
    func notificationDays(since: Date, upTo limit: Int, now: Date = Date(), calendar: Calendar = .current) -> Int {
        var end = now, days = 0
        while end > since, days < limit {
            let start = calendar.startOfDay(for: end.addingTimeInterval(-1))
            let request = NSFetchRequest<NSFetchRequestResult>(entityName: "Notification")
            request.predicate = NSPredicate(format: "time >= %lld AND time < %lld",
                                            Int64(max(start, since).timeIntervalSince1970), Int64(end.timeIntervalSince1970))
            request.fetchLimit = 1
            if ((try? context.count(for: request)) ?? 0) > 0 { days += 1 }
            end = start
        }
        return days
    }

    /// How many different local days the stored notifications sent since `since` fall on. Read as
    /// dictionaries, one column, so a busy topic never materializes rows.
    func notificationDays(since: Date, calendar: Calendar = .current) -> Int {
        let request = NSFetchRequest<NSDictionary>(entityName: "Notification")
        request.resultType = .dictionaryResultType
        request.propertiesToFetch = ["time"]
        request.predicate = NSPredicate(format: "time >= %lld", Int64(since.timeIntervalSince1970))
        request.fetchLimit = 5000
        let rows = (try? context.fetch(request)) ?? []
        return Set(rows.compactMap { row in
            (row["time"] as? NSNumber).map { calendar.startOfDay(for: Date(timeIntervalSince1970: $0.doubleValue)) }
        }).count
    }
}
