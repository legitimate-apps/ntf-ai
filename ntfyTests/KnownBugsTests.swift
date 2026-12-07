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
}

private extension NSManagedObjectContext {
    func performAndWaitReturning<T>(_ body: () -> T) -> T {
        var result: T!
        performAndWait { result = body() }
        return result
    }
}
