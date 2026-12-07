// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import Network
import XCTest
@testable import ntfy

/// Bugs the 1.39 hunt found and left open (leg K1, 2026-12-07). Each test failed before its fix.
final class KnownBugsTests: XCTestCase {
    private func makeStore() -> Store {
        let store = Store(inMemory: true, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        store.saveNotificationRetention(.forever)
        return store
    }

    private func newestFirst(_ store: Store, _ sub: Subscription) -> [String] {
        var ids: [String] = []
        store.context.performAndWait {
            let request = Notification.fetchRequest()
            request.predicate = NSPredicate(format: "subscription == %@", sub)
            request.sortDescriptors = [NSSortDescriptor(key: "time", ascending: false), NSSortDescriptor(key: "id", ascending: false)]
            ids = ((try? store.context.fetch(request)) ?? []).map { $0.id ?? "" }
        }
        return ids
    }

    // MARK: Item 2, a future-dated message pinned its topic

    /// A server whose clock runs a year ahead stamped its message a year ahead; the message sat on top
    /// of the topic and the Inbox, as the topic's preview, above every newer message (L1 F3). It is now
    /// shown when it arrived.
    func testFutureDatedMessageDoesNotStayOnTop() {
        let store = makeStore()
        let sub = store.saveSubscription(baseUrl: "https://clock.invalid", topic: "t")
        let now = Int64(Date().timeIntervalSince1970)
        store.save(notificationsFromMessages: [Message(id: "old", time: now - 60, event: "message", topic: "t", message: "a minute ago")],
                   withSubscription: sub)
        store.save(notificationsFromMessages: [Message(id: "future", time: now + 365 * 86_400, event: "message", topic: "t", message: "wrong clock")],
                   withSubscription: sub)
        store.save(notificationsFromMessages: [Message(id: "later", time: now + 5, event: "message", topic: "t", message: "arrived after")],
                   withSubscription: sub)
        XCTAssertEqual(newestFirst(store, sub), ["later", "future", "old"])
        let stored = store.context.performAndWaitReturning { sub.lastNotification()?.id }
        XCTAssertEqual(stored, "later", "the topic preview is the message that arrived last")
    }

    /// A poll from that server brings many such messages at once: they keep their order and the newest
    /// lands at the time of the poll. A message a few seconds ahead (ordinary clock skew) is left alone.
    func testFutureDatedPollKeepsItsOrderAndSmallSkewIsUntouched() {
        let now: Int64 = 1_800_000_000
        let year: Int64 = 365 * 86_400
        let batch = [Message(id: "f1", time: now + year, event: "message", topic: "t", message: "1"),
                     Message(id: "f2", time: now + year + 10, event: "message", topic: "t", message: "2"),
                     Message(id: "skew", time: now + 5, event: "message", topic: "t", message: "3")]
        let corrected = Store.correctingFutureTimes(batch, now: now)
        XCTAssertEqual(corrected.map(\.time), [now - 10, now, now + 5])
        XCTAssertEqual(Store.correctingFutureTimes([batch[2]], now: now).map(\.time), [now + 5])
    }

    // MARK: Item 3, a server down at launch left the Inbox stale

    /// The server was down when the app came to the front: the launch poll failed, and when the server
    /// came back nothing polled until the next foreground or pull, because only a network path change
    /// retried (L1 F4). Now, while the app is in front and a topic is unreachable, it retries with a
    /// backoff (30 s doubling to 5 min) without re-registering push, and stops once the server answers.
    func testServerDownAtLaunchIsRetriedWithBackoffUntilItAnswers() {
        var clock: TimeInterval = 100
        var jobs: [(TimeInterval, () -> Void)] = []
        var unreachable = true
        var calls: [String] = []
        var done: [() -> Void] = []
        let policy = NetworkCatchUp(hasUnreachable: { unreachable },
                                    poll: { recovering, finish in calls.append(recovering ? "recover" : "foreground"); done.append(finish) },
                                    retry: { finish in calls.append("retry"); done.append(finish) },
                                    now: { clock }, schedule: { jobs.append((clock + $0, $1)) })
        func finishNext() { if done.isEmpty { XCTFail("no poll to finish") } else { done.removeFirst()() } }
        func advance(_ seconds: TimeInterval) {
            let end = clock + seconds
            while let index = jobs.indices.filter({ jobs[$0].0 <= end }).min(by: { jobs[$0].0 < jobs[$1].0 }) {
                let job = jobs.remove(at: index); clock = job.0; job.1()
            }
            clock = end
        }
        policy.pathChanged("wifi"); policy.activate()
        XCTAssertEqual(calls, ["foreground"]); finishNext()
        advance(29.9); XCTAssertEqual(calls, ["foreground"])
        advance(0.2); XCTAssertEqual(calls, ["foreground", "retry"])
        finishNext()
        advance(59.8); XCTAssertEqual(calls.count, 2)
        advance(0.3); XCTAssertEqual(calls, ["foreground", "retry", "retry"], "backs off to 60 s")
        unreachable = false; finishNext()
        advance(3600); XCTAssertEqual(calls.count, 3, "the server answered: no more retries")
    }

    /// The launch poll can fail before the first network path is known; the retry still starts.
    func testServerDownRetryStartsWhenThePathArrivesAfterTheLaunchPoll() {
        var clock: TimeInterval = 100
        var jobs: [(TimeInterval, () -> Void)] = []
        var calls = 0
        var done: [() -> Void] = []
        let policy = NetworkCatchUp(hasUnreachable: { true }, poll: { _, finish in calls += 1; done.append(finish) },
                                    now: { clock }, schedule: { jobs.append((clock + $0, $1)) })
        policy.activate(); if done.isEmpty { XCTFail("no launch poll") } else { done.removeFirst()() }
        policy.pathChanged("wifi")
        clock += 31
        jobs.filter { $0.0 <= clock }.forEach { $0.1() }
        XCTAssertEqual(calls, 2)
    }
}

private extension NSManagedObjectContext {
    func performAndWaitReturning<T>(_ body: () -> T) -> T {
        var result: T!
        performAndWait { result = body() }
        return result
    }
}
