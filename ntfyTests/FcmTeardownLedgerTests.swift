// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import XCTest
@testable import ntfy

final class FcmTeardownLedgerTests: XCTestCase {
    /// Remote application and callback delivery are independent. Tests can apply A, bind again,
    /// enqueue B, then deliver A's callback. Subscribe callbacks can also arrive out of order.
    private final class Subscriber: FcmTopicSubscriber {
        struct Failure: Error {}
        struct Call {
            let name: String
            let callback: (Error?) -> Void
        }
        var hasApnsToken = true
        var bindings: Set<String> = []
        var unsubscribes: [Call] = []
        var subscribes: [Call] = []
        var delaySubscribe = false
        func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
            bindings.insert(topic)
            subscribes.append(Call(name: topic, callback: completion))
            if !delaySubscribe { completion(nil) }
        }
        func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
            unsubscribes.append(Call(name: topic, callback: completion))
        }
        func apply(_ index: Int) {
            guard unsubscribes.indices.contains(index) else { XCTFail("Missing teardown request \(index)"); return }
            bindings.remove(unsubscribes[index].name)
        }
        func complete(_ index: Int, error: Error? = nil) {
            guard unsubscribes.indices.contains(index) else { XCTFail("Missing teardown request \(index)"); return }
            unsubscribes[index].callback(error)
        }
    }

    private var store: Store { Store.shared }
    private var defaults: UserDefaults!
    private var suite: String!
    private var time = Date()

    override func setUp() {
        super.setUp()
        store.getSubscriptions()?.forEach { store.delete(subscription: $0) }
        suite = "FcmTeardownTests-\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(Config.appBaseUrl, forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl)
        defaults.set(true, forKey: "pollTopicFcmSubscribed")
    }
    override func tearDown() {
        drain()
        store.getSubscriptions()?.forEach { store.delete(subscription: $0) }
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }
    private func drain() {
        let done = expectation(description: "queued subscribe rounds finish")
        DispatchQueue.main.async { DispatchQueue.main.async { done.fulfill() } }
        // An ordering barrier, not a speed check: the queued blocks run in microseconds, but the hosted app
        // can hold the main thread for seconds on a loaded CI runner (5.3 s on 2026-12-09, run 48337710646),
        // so the timeout only has to catch a real hang.
        wait(for: [done], timeout: 30)
    }
    private func reconciler(_ fake: Subscriber, liveness: (() -> Set<String>?)? = nil) -> FcmSubscriptionReconciler {
        FcmSubscriptionReconciler(store: store, subscriber: fake, defaults: defaults,
                                  now: { self.time }, teardownLiveness: liveness)
    }
    private func ledger(_ report: @escaping (String) -> Void = { _ in }) -> FcmTeardownLedger {
        FcmTeardownLedger(defaults: defaults, now: { self.time }, report: report)
    }
    private func live(_ topic: String = "alerts") -> Subscription {
        store.saveSubscription(baseUrl: Config.appBaseUrl, topic: topic)
    }

    /// Red on b0f4a48: a row saved as http://ntfy.sh stayed bound to the hash of that spelling,
    /// which nothing wakes. 1.30 tears it down once and binds the https://ntfy.sh hash.
    func testRespelledNtfyShRowIsRenamedOnceToTheHashTheBridgeWakes() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts")
        let legacy = legacyTopicHash(baseUrl: "http://ntfy.sh", topic: "alerts")
        let wakes = topicHash(baseUrl: "https://ntfy.sh", topic: "alerts")
        XCTAssertNotEqual(legacy, wakes)
        store.context.performAndWait { row.fcmSubscribed = true; try? store.context.save() }
        fake.bindings.insert(legacy)
        r.reconcile(reason: "launch")
        drain()
        XCTAssertTrue(fake.subscribes.contains { $0.name == wakes }, "\(fake.subscribes.map(\.name))")
        XCTAssertEqual(defaults.integer(forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming), FcmSubscriptionReconciler.pushNamingVersion)
        r.reconcile(reason: "next")
        drain()
        XCTAssertTrue(fake.unsubscribes.contains { $0.name == legacy }, "\(fake.unsubscribes.map(\.name))")
        // Once only: another launch doesn't redo it.
        let subscribed = fake.subscribes.count
        r.reconcile(reason: "again")
        drain()
        XCTAssertEqual(fake.subscribes.count, subscribed)
    }

    /// Red on 0c3563e (review-130 #6): the old name was journalled but torn down only at some later trigger.
    func testRenameTearsDownTheOldNameInTheSamePass() {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        store.context.performAndWait { row.fcmSubscribed = true; try? store.context.save() }
        r.reconcile(reason: "launch")
        drain()
        XCTAssertTrue(fake.unsubscribes.contains { $0.name == legacyTopicHash(baseUrl: "http://ntfy.sh", topic: "alerts_q7x") })
    }

    /// Red on 0c3563e: a store that couldn't be read looked like "no subscriptions", so the rename
    /// was stamped done and never ran.
    func testAnUnreadableStoreDoesNotStampTheRename() {
        let r = FcmSubscriptionReconciler(store: store, subscriber: Subscriber(), defaults: defaults,
                                          now: { self.time }, subscriptionSnapshot: { nil })
        XCTAssertFalse(r.rebindRespelledNtfyShTopicsIfNeeded())
        XCTAssertLessThan(defaults.integer(forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming), FcmSubscriptionReconciler.pushNamingVersion)
    }

    /// Red on 0c3563e: only the first row with a name was marked stale, so a second alias stayed
    /// "confirmed" for a binding that was gone.
    func testEveryAliasRowSharingANameIsMarkedStale() {
        let a = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let b = store.saveSubscription(baseUrl: "https://www.ntfy.sh", topic: "alerts_q7x")
        store.context.performAndWait { a.fcmSubscribed = true; b.fcmSubscribed = true; try? store.context.save() }
        XCTAssertTrue(store.markFcmSubscriptionStale(firebaseTopicName: topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")))
        store.context.performAndWait {
            XCTAssertFalse(a.fcmSubscribed)
            XCTAssertFalse(b.fcmSubscribed)
        }
    }

    /// Red on 0c3563e: a row deleted before the rename ran left its old binding with no teardown.
    func testDeletingBeforeTheRenameAlsoTearsDownTheOldName() {
        let r = reconciler(Subscriber())
        _ = r.prepareUnsubscribe(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let names = Set(r.teardownLedger.entries.map(\.name))
        XCTAssertTrue(names.contains(legacyTopicHash(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")))
        XCTAssertTrue(names.contains(topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")))
    }

    /// The rename changes bindings only: the row, its messages and their read state stay.
    func testTheRenameKeepsTheRowItsMessagesAndReadState() {
        let row = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let id = row.objectID
        _ = store.ingest(pushedMessage: Message(id: "m1_q7x", time: 1_800_000_000, event: "message", topic: "alerts_q7x", message: "x"),
                         baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let before = row.notificationCount()
        let unread = row.unreadCount()
        let r = reconciler(Subscriber())
        r.reconcile(reason: "launch")
        drain()
        let after = store.getSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        XCTAssertEqual(after?.objectID, id)
        XCTAssertEqual(after?.notificationCount(), before)
        XCTAssertEqual(after?.unreadCount(), unread)
        XCTAssertEqual(before, 1)
    }

    func testOldSuccessCannotEraseNewerIntentAfterFreshBinding() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        fake.bindings.insert("alerts")
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let a = try XCTUnwrap(r.teardownLedger.entries.first)
        fake.apply(0) // A applied, callback held.
        let row = live()
        r.reconcile(reason: "subscribe again")
        drain()
        XCTAssertTrue(fake.bindings.contains("alerts"))
        XCTAssertTrue(store.delete(subscription: row))
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let b = try XCTUnwrap(r.teardownLedger.entries.first)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(fake.unsubscribes.count, 1, "A still owns the request slot")
        fake.complete(0)
        drain()
        XCTAssertEqual(r.teardownLedger.entries.first?.id, b.id, "A's callback must preserve B's identity")
        XCTAssertEqual(fake.unsubscribes.count, 2, "B gets its own remote teardown")
        fake.apply(1)
        fake.complete(1)
        drain()
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
    }

    func testStaleLivenessCannotEraseNewerIntent() throws {
        let fake = Subscriber()
        let journal = ledger()
        let a = try XCTUnwrap(journal.record("alerts"))
        let row = live()
        var b: FcmTeardownLedger.Entry?
        let r = reconciler(fake, liveness: {
            // Core Data said live, then main deleted the row and recorded a newer intent.
            XCTAssertTrue(self.store.delete(subscription: row))
            b = journal.record("alerts")
            return ["alerts"]
        })
        r.reconcile(reason: "stale snapshot")
        drain()
        XCTAssertNotEqual(a.id, b?.id)
        XCTAssertEqual(journal.entries.first?.id, b?.id, "liveness may retire A only, never B")
        XCTAssertEqual(journal.entries.first?.attempts, 0)
    }

    func testNewIntentBetweenLiveRepairAndRetirementKeepsItsIdentity() throws {
        let fake = Subscriber()
        let journal = ledger()
        let a = try XCTUnwrap(journal.record("alerts"))
        let row = live()
        store.setFcmSubscribed(row, true)
        var b: FcmTeardownLedger.Entry?
        // This save notification lands after markFcmSubscriptionStale read the live row but
        // before the reconciler can retire A. Mutate once in willSave, without a nested save.
        let observer = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextWillSave,
                                                               object: store.context, queue: nil) { _ in
            guard b == nil else { return }
            b = journal.record("alerts")
            self.store.context.delete(row)
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        let r = reconciler(fake)
        r.reconcile(reason: "live repair races newer unsubscribe")
        drain()
        XCTAssertNotEqual(a.id, b?.id)
        XCTAssertNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertEqual(journal.entries.first?.id, b?.id,
                       "a successful stale write is still not authority to retire a newer intent")
        XCTAssertEqual(journal.entries.first?.attempts, 0)
    }

    func testFailureRetriesOnLaterReconcileAndClearsOnlyAfterSuccess() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let id = try XCTUnwrap(r.teardownLedger.entries.first?.id)
        fake.complete(0, error: Subscriber.Failure())
        drain()
        XCTAssertEqual(r.teardownLedger.entries.first?.id, id)
        XCTAssertEqual(r.teardownLedger.entries.first?.attempts, 1)
        r.reconcile(reason: "foreground before backoff")
        XCTAssertEqual(fake.unsubscribes.count, 1)
        time.addTimeInterval(30)
        r.reconcile(reason: "later foreground")
        XCTAssertEqual(fake.unsubscribes.count, 2)
        XCTAssertEqual(r.teardownLedger.entries.first?.attempts, 2)
        fake.complete(1)
        drain()
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
    }

    func testResubscribeCancelsPendingRetryAndKeepsBinding() {
        let fake = Subscriber()
        let r = reconciler(fake)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        fake.complete(0, error: Subscriber.Failure())
        drain()
        let row = live()
        time.addTimeInterval(60)
        r.reconcile(reason: "resubscribed")
        drain()
        XCTAssertEqual(fake.unsubscribes.count, 1)
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertTrue(row.fcmSubscribed)
        XCTAssertTrue(fake.bindings.contains("alerts"))
    }

    func testLateTeardownRepairsResubscribeForSuccessAndUnknownOutcome() {
        for error in [nil, Subscriber.Failure()] as [Error?] {
            let fake = Subscriber()
            let r = reconciler(fake)
            r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
            let row = live()
            r.reconcile(reason: "resubscribe while teardown held")
            drain()
            XCTAssertTrue(row.fcmSubscribed)
            fake.apply(0) // A late remote teardown destroys the fresh binding.
            fake.complete(0, error: error)
            drain()
            XCTAssertTrue(fake.bindings.contains("alerts"), "even an error can follow a remote teardown")
            XCTAssertTrue(row.fcmSubscribed)
            XCTAssertTrue(store.delete(subscription: row))
        }
    }

    func testRelaunchRebuildsLiveBindingWithUnconfirmedTeardownMarker() throws {
        let oldTransport = Subscriber()
        var oldProcess: FcmSubscriptionReconciler? = reconciler(oldTransport)
        oldProcess!.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let intent = try XCTUnwrap(oldProcess!.teardownLedger.entries.first)
        let row = live()
        oldProcess!.reconcile(reason: "resubscribe before teardown callback")
        drain()
        XCTAssertTrue(row.fcmSubscribed)
        XCTAssertEqual(oldProcess!.teardownLedger.entries.first?.id, intent.id,
                       "an outstanding remote outcome must retain a durable repair marker")
        oldTransport.apply(0) // Applied remotely, but process dies without receiving its callback.
        oldProcess = nil
        let newTransport = Subscriber()
        let next = reconciler(newTransport)
        next.reconcile(reason: "cold launch with live row and unconfirmed teardown")
        drain()
        XCTAssertTrue(newTransport.bindings.contains("alerts"))
        XCTAssertTrue(row.fcmSubscribed)
        XCTAssertTrue(next.teardownLedger.entries.isEmpty)
        XCTAssertTrue(newTransport.unsubscribes.isEmpty)
    }

    func testLateTeardownRejectsSubscribeConfirmationInFlight() {
        let fake = Subscriber()
        let r = reconciler(fake)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let row = live()
        fake.delaySubscribe = true
        r.reconcile(reason: "resubscribe")
        fake.apply(0)
        fake.complete(0)
        fake.delaySubscribe = false
        fake.subscribes[0].callback(nil)
        drain()
        XCTAssertGreaterThanOrEqual(fake.subscribes.filter { $0.name == "alerts" }.count, 2)
        XCTAssertTrue(fake.bindings.contains("alerts"))
        XCTAssertTrue(row.fcmSubscribed)
    }

    func testMissingCallbackReleasesRequestSlotAndLateCallbackKeepsNewIntent() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        time.addTimeInterval(121)
        r.reconcile(reason: "request timed out")
        XCTAssertEqual(fake.unsubscribes.count, 2)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        let b = try XCTUnwrap(r.teardownLedger.entries.first)
        fake.complete(0)
        drain() // the reconcile after a settled teardown runs on main (review-130 #6)
        XCTAssertEqual(r.teardownLedger.entries.first?.id, b.id)
        XCTAssertEqual(fake.unsubscribes.count, 2, "A's late callback cannot release the newer request slot")
        fake.complete(1)
        drain()
        XCTAssertEqual(r.teardownLedger.entries.first?.id, b.id)
        XCTAssertEqual(fake.unsubscribes.count, 3)
    }

    func testBackoffPersistsAcrossLaunchAndGrowsToOneHourCap() throws {
        let journal = ledger()
        let entry = try XCTUnwrap(journal.record("alerts"))
        for delay: TimeInterval in [30, 60, 120, 240, 480, 960, 1920, 3600, 3600] {
            XCTAssertTrue(journal.attempt(try XCTUnwrap(journal.entries.first)))
            let reopened = ledger()
            let current = try XCTUnwrap(reopened.entries.first)
            XCTAssertEqual(current.id, entry.id)
            XCTAssertEqual(current.retryDelay, delay)
            time.addTimeInterval(delay - 1)
            XCTAssertFalse(reopened.attempt(current))
            time.addTimeInterval(1)
            XCTAssertTrue(current.isDue(at: time))
        }
    }

    func testExpiryLogsAndPersistsReleaseDiagnosticWithoutExpiringNewIntent() throws {
        var messages: [String] = []
        let journal = ledger { messages.append($0) }
        let old = try XCTUnwrap(journal.record("alerts"))
        XCTAssertTrue(journal.attempt(old))
        time.addTimeInterval(FcmTeardownLedger.horizon - 1)
        XCTAssertFalse(journal.expire(old))
        time.addTimeInterval(1)
        XCTAssertTrue(journal.expire(try XCTUnwrap(journal.entries.first)))
        XCTAssertTrue(journal.entries.isEmpty)
        XCTAssertEqual(messages.count, 1)
        let message = try XCTUnwrap(messages.first)
        XCTAssertTrue(message.contains(old.id.uuidString))
        XCTAssertTrue(message.contains("1 attempts"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: FcmTeardownLedger.key))) as? [String: Any])
        XCTAssertEqual(json["givenUpCount"] as? Int, 1)
        XCTAssertNotNil(json["lastGiveUp"])
        let newer = try XCTUnwrap(journal.record("alerts"))
        XCTAssertFalse(journal.expire(old))
        XCTAssertEqual(journal.entries.first?.id, newer.id)
    }

    func testExpiredIntentIsNotDispatched() {
        let fake = Subscriber()
        let r = reconciler(fake)
        _ = r.prepareUnsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        time.addTimeInterval(FcmTeardownLedger.horizon)
        r.reconcile(reason: "expired")
        XCTAssertTrue(fake.unsubscribes.isEmpty)
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
    }

    func testKnownLegacyArraysMigrateOnceWithoutReplacingCurrentIdentity() throws {
        defaults.set(["alerts", "alerts"], forKey: "pendingFcmUnsubscribes")
        defaults.set(["old-hash", "alerts"], forKey: "pendingObsoleteFcmTopicNames")
        let journal = ledger()
        let imported = journal.entries
        XCTAssertEqual(Set(imported.map(\.name)), ["alerts", "old-hash"])
        XCTAssertEqual(Set(imported.map(\.id)).count, 2)
        XCTAssertTrue(imported.allSatisfy { $0.created == time && $0.attempts == 0 && $0.lastAttempt == nil })
        XCTAssertNil(defaults.object(forKey: "pendingFcmUnsubscribes"))
        XCTAssertNil(defaults.object(forKey: "pendingObsoleteFcmTopicNames"))
        let current = try XCTUnwrap(journal.record("alerts"))
        defaults.set(["alerts"], forKey: "pendingFcmUnsubscribes")
        XCTAssertEqual(ledger().entries.first { $0.name == "alerts" }?.id, current.id)
    }

    func testUnknownLegacyAndVersionedFormatsArePreservedExactly() throws {
        let unknownLegacy: [String: Any] = ["future": ["intent": 99]]
        defaults.set(unknownLegacy, forKey: "pendingFcmUnsubscribes")
        let unknown = Data("{\"version\":2,\"entries\":{\"alerts\":\"future-intent\"}}".utf8)
        defaults.set(unknown, forKey: FcmTeardownLedger.key)
        let journal = ledger()
        let entry = try XCTUnwrap(journal.record("new-topic"))
        XCTAssertEqual(journal.entries.first?.id, entry.id)
        XCTAssertEqual(defaults.dictionary(forKey: "pendingFcmUnsubscribes") as NSDictionary?, unknownLegacy as NSDictionary)
        let backups = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(FcmTeardownLedger.key + ".preserved.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups.first?.value as? Data, unknown)
    }

    func testObsoleteNamesShareIntentIdentityAndBackoff() throws {
        let fake = Subscriber()
        let a = try XCTUnwrap(FcmSubscriptionReconciler.enqueueObsoleteTopicNames(["old-name"], defaults: defaults).first?.entry)
        let r = reconciler(fake)
        r.reconcile(reason: "obsolete")
        let b = try XCTUnwrap(FcmSubscriptionReconciler.enqueueObsoleteTopicNames(["old-name"], defaults: defaults).first?.entry)
        XCTAssertNotEqual(a.id, b.id)
        fake.complete(0)
        drain()
        XCTAssertEqual(r.teardownLedger.entries.first?.id, b.id)
        fake.complete(1, error: Subscriber.Failure())
        drain()
        r.reconcile(reason: "backoff")
        XCTAssertEqual(fake.unsubscribes.count, 2)
        time.addTimeInterval(30)
        r.reconcile(reason: "retry")
        XCTAssertEqual(fake.unsubscribes.count, 3)
    }

    func testWriteAheadSurvivesRelaunchAfterDeleteBeforeDispatch() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        let intent = try XCTUnwrap(r.prepareUnsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertTrue(store.delete(subscription: row))
        let next = reconciler(fake)
        XCTAssertEqual(next.teardownLedger.entries.first?.id, intent.first?.entry.id)
        next.reconcile(reason: "launch after interrupted removal")
        XCTAssertEqual(fake.unsubscribes.map(\.name), ["alerts"])
        fake.complete(0)
        XCTAssertTrue(next.teardownLedger.entries.isEmpty)
    }

    func testWriteAheadWithoutDeleteIsCancelledByLiveness() {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        _ = r.prepareUnsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        r.reconcile(reason: "launch after interrupted save")
        drain()
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertTrue(fake.unsubscribes.isEmpty)
        XCTAssertTrue(row.fcmSubscribed)
    }

    func testMigrationRollbackRestoresPriorIdentityWithoutOverwritingNewIntent() throws {
        let journal = ledger()
        let a = try XCTUnwrap(journal.record("old-name", obsolete: true))
        let b = try XCTUnwrap(journal.recordChange("old-name", obsolete: true))
        journal.rollback(b)
        XCTAssertEqual(journal.entries.first?.id, a.id)
        let c = try XCTUnwrap(journal.recordChange("old-name", obsolete: true))
        let newer = try XCTUnwrap(journal.record("old-name"))
        journal.rollback(c)
        XCTAssertEqual(journal.entries.first?.id, newer.id)
    }

    func testSubscriptionManagerJournalsDeletionBeforeDispatchAndRetriesFailure() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r
        let row = live()
        manager.unsubscribe(row)
        drain()
        XCTAssertNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertEqual(fake.unsubscribes.count, 1)
        let intent = try XCTUnwrap(r.teardownLedger.entries.first)
        fake.complete(0, error: Subscriber.Failure())
        drain()
        XCTAssertEqual(r.teardownLedger.entries.first?.id, intent.id)
        time.addTimeInterval(30)
        r.reconcile(reason: "foreground retry after actual manager deletion")
        XCTAssertEqual(fake.unsubscribes.count, 2)
    }

    func testFailedSubscriptionDeleteCancelsOnlyItsWriteAheadIntent() {
        let fake = Subscriber()
        let r = reconciler(fake)
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r
        let row = live()
        // Real Core Data save validation failure rolls the deletion back.
        _ = User(context: store.context)
        manager.unsubscribe(row)
        drain()
        XCTAssertNotNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertTrue(fake.unsubscribes.isEmpty)
    }

    func testFailedAliasDeleteRollsBackBothTeardownIntents() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let baseUrl = "https://www.ntfy.sh"
        let row = store.saveSubscription(baseUrl: baseUrl, topic: "alerts")
        let canonical = firebaseTopic(baseUrl: baseUrl, topic: "alerts")
        let previous = try XCTUnwrap(r.teardownLedger.record(canonical))
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r

        _ = User(context: store.context) // Force a Core Data validation failure on delete.
        manager.unsubscribe(row)
        drain()
        XCTAssertNotNil(store.getSubscription(baseUrl: baseUrl, topic: "alerts"))
        XCTAssertEqual(r.teardownLedger.entries, [previous])
        XCTAssertTrue(fake.unsubscribes.isEmpty)
    }

    func testInterruptedAliasDeletePreservesTheOldBindingWhileTheRowRemains() {
        let fake = Subscriber()
        let r = reconciler(fake)
        defaults.set(FcmSubscriptionReconciler.pushNamingVersion, forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming)
        let baseUrl = "http://ntfy.sh"
        let row = store.saveSubscription(baseUrl: baseUrl, topic: "alerts")
        let legacy = legacyTopicHash(baseUrl: baseUrl, topic: "alerts")
        fake.bindings.insert(legacy)
        XCTAssertNotNil(r.prepareUnsubscribe(baseUrl: baseUrl, topic: "alerts"))

        r.reconcile(reason: "interrupted deletion with a surviving alias")
        drain()
        XCTAssertFalse(fake.unsubscribes.contains { $0.name == legacy })
        XCTAssertTrue(store.delete(subscription: row))
        r.reconcile(reason: "the alias has now been removed")
        XCTAssertTrue(fake.unsubscribes.contains { $0.name == legacy })
    }

    func testACompletedBindOnlyConfirmsTheNameThatWasDispatched() throws {
        let fake = Subscriber()
        fake.delaySubscribe = true
        let r = reconciler(fake)
        let row = live()
        r.reconcile(reason: "launch")
        let call = try XCTUnwrap(fake.subscribes.first { $0.name == "alerts" })
        row.topic = "renamed"
        try store.context.save()
        call.callback(nil)
        drain()
        XCTAssertFalse(row.fcmSubscribed)
        r.reconcile(reason: "next round")
        XCTAssertTrue(fake.subscribes.contains { $0.name == "renamed" })
    }

    func testSubscriptionManagerDeletesRowWithMissingTopicWithoutTeardown() {
        assertMissingIdentityRowIsRemoved(missingTopic: true)
    }

    func testSubscriptionManagerDeletesRowWithMissingBaseUrlWithoutTeardown() {
        assertMissingIdentityRowIsRemoved(missingTopic: false)
    }

    private func assertMissingIdentityRowIsRemoved(missingTopic: Bool) {
        let fake = Subscriber()
        let r = reconciler(fake)
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r
        let row = live()
        let id = row.objectID
        XCTAssertFalse(id.isTemporaryID, "the fixture starts with a saved subscription")
        // Current models require both values, so clear one on a saved row without saving the
        // invalid update. Deleting it must still commit, just as it did before journaling.
        if missingTopic { row.topic = nil } else { row.baseUrl = nil }
        manager.unsubscribe(row)
        drain()
        XCTAssertFalse(store.getSubscriptions()?.contains { $0.objectID == id } ?? true,
                       "the malformed subscription must remain removable")
        XCTAssertFalse(store.context.hasChanges, "the deletion must be saved")
        XCTAssertTrue(r.teardownLedger.entries.isEmpty, "no identity means no teardown intent")
        XCTAssertTrue(fake.unsubscribes.isEmpty)
        XCTAssertTrue(fake.subscribes.isEmpty, "missing-identity deletion must not dispatch FCM work")
    }

    func testNoApnsTokenKeepsIntentWithoutSpendingAttempt() {
        let fake = Subscriber()
        fake.hasApnsToken = false
        let r = reconciler(fake)
        r.unsubscribe(baseUrl: Config.appBaseUrl, topic: "alerts")
        XCTAssertEqual(r.teardownLedger.entries.first?.attempts, 0)
        XCTAssertTrue(fake.unsubscribes.isEmpty)
        fake.hasApnsToken = true
        r.reconcile(reason: "APNs token")
        XCTAssertEqual(fake.unsubscribes.count, 1)
    }

    /// Matches the iPad: set/read/relaunch work while app-group synchronize returns false.
    private final class UnsynchronizedDefaults: UserDefaults {
        var dropJournalWrites = false
        var shouldRejectJournal: (Data) -> Bool = { _ in false }
        override func synchronize() -> Bool { false }
        override func set(_ value: Any?, forKey key: String) {
            if key.hasPrefix(FcmTeardownLedger.key),
               dropJournalWrites || (value as? Data).map(shouldRejectJournal) == true { return }
            super.set(value, forKey: key)
        }
    }

    func testFalseSynchronizeDoesNotRejectAnAcceptedJournalWrite() throws {
        defaults = UnsynchronizedDefaults(suiteName: suite)!
        let entry = try XCTUnwrap(ledger().record("device-condition"))
        XCTAssertEqual(ledger().entries.first?.id, entry.id)
        XCTAssertNotNil(UserDefaults(suiteName: suite)?.data(forKey: FcmTeardownLedger.key))
    }

    func testUnsubscribeDeletesBeforeDispatchWhenSynchronizeReportsFalse() {
        defaults = UnsynchronizedDefaults(suiteName: suite)!
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r
        manager.unsubscribe(row)
        drain()
        XCTAssertNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertEqual(fake.unsubscribes.count, 1)
    }

    func testUnknownFormatIsPreservedWhenSynchronizeReportsFalse() throws {
        defaults = UnsynchronizedDefaults(suiteName: suite)!
        let raw = Data("{\"version\":2,\"entries\":{}}".utf8)
        defaults.set(raw, forKey: FcmTeardownLedger.key)
        XCTAssertNotNil(ledger().record("new"))
        let backups = defaults.dictionaryRepresentation().filter { $0.key.hasPrefix(FcmTeardownLedger.key + ".preserved.") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups.first?.value as? Data, raw)
    }

    func testRejectedJournalWriteKeepsSubscriptionAndDoesNotDispatch() {
        let rejected = UnsynchronizedDefaults(suiteName: suite)!
        defaults = rejected
        rejected.dropJournalWrites = true
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r
        manager.unsubscribe(row)
        drain()
        XCTAssertNotNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertTrue(fake.unsubscribes.isEmpty)
    }

    func testRejectingEitherAliasTeardownLeavesNoPartialJournalAndKeepsTheRow() throws {
        let rejecting = UnsynchronizedDefaults(suiteName: suite)!
        defaults = rejecting
        let fake = Subscriber()
        let r = reconciler(fake)
        let baseUrl = "http://ntfy.sh"
        let topic = "alerts"
        let legacy = legacyTopicHash(baseUrl: baseUrl, topic: topic)
        let canonical = firebaseTopic(baseUrl: baseUrl, topic: topic)
        let previous = try XCTUnwrap(r.teardownLedger.record("unrelated"))
        let original = rejecting.data(forKey: FcmTeardownLedger.key)
        var manager = SubscriptionManager(store: store)
        manager.reconciler = r

        for rejected in [legacy, canonical] {
            // Each case simulates a storage rejection involving one name, whether the writer
            // issues individual writes or one write containing both.
            rejecting.shouldRejectJournal = { String(decoding: $0, as: UTF8.self).contains(rejected) }
            let row = store.getSubscription(baseUrl: baseUrl, topic: topic)
                ?? store.saveSubscription(baseUrl: baseUrl, topic: topic)
            manager.unsubscribe(row)
            drain()
            XCTAssertNotNil(store.getSubscription(baseUrl: baseUrl, topic: topic), rejected)
            XCTAssertEqual(r.teardownLedger.entries, [previous], rejected)
            XCTAssertEqual(rejecting.data(forKey: FcmTeardownLedger.key), original, rejected)
            XCTAssertTrue(fake.unsubscribes.isEmpty, rejected)
        }
    }
}

final class FcmReconcilerInvalidationTests: XCTestCase {
    private final class Subscriber: FcmTopicSubscriber {
        var hasApnsToken = true
        var subscribed: [String] = []
        var unsubscribed: [String] = []

        func subscribe(toTopic topic: String, completion: @escaping (Error?) -> Void) {
            subscribed.append(topic)
            completion(nil)
        }

        func unsubscribe(fromTopic topic: String, completion: @escaping (Error?) -> Void) {
            unsubscribed.append(topic)
            completion(nil)
        }
    }

    private func drainMainQueue() {
        let exp = expectation(description: "main")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 5)
    }

    private func makeTempStoreURL() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ntfy-fcm-invalidation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir.appendingPathComponent("ntfy.sqlite")
    }

    private func makeReadOnly(_ store: Store) throws {
        let coordinator = store.container.persistentStoreCoordinator
        let existing = try XCTUnwrap(coordinator.persistentStores.first)
        let url = try XCTUnwrap(existing.url)
        let type = existing.type
        try coordinator.remove(existing)
        try coordinator.addPersistentStore(
            ofType: type,
            configurationName: nil,
            at: url,
            options: [NSReadOnlyPersistentStoreOption: true]
        )
    }

    func testTokenRotationRetriesWhenStoreSaveFails() throws {
        let dbURL = try makeTempStoreURL()
        let suite = "ntfyTests.fcmInvalidation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        defaults.set(normalizeBaseUrl(Config.appBaseUrl), forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl)

        let fake1 = Subscriber()
        let store1 = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let reconciler1 = FcmSubscriptionReconciler(store: store1, subscriber: fake1, defaults: defaults)
        _ = store1.saveSubscription(baseUrl: Config.appBaseUrl, topic: "alerts")
        XCTAssertTrue(reconciler1.noteRegistrationToken("token-one"))
        drainMainQueue()
        XCTAssertTrue(store1.getSubscriptionsPendingFcmSubscribe().isEmpty)

        // Simulate a transient Core Data save failure (e.g., locked/read-only SQLite) on token rotation.
        let fakeRO = Subscriber()
        let storeRO = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        try makeReadOnly(storeRO)
        let reconcilerRO = FcmSubscriptionReconciler(store: storeRO, subscriber: fakeRO, defaults: defaults)
        _ = reconcilerRO.noteRegistrationToken("token-two")
        drainMainQueue()
        XCTAssertTrue(
            fakeRO.subscribed.contains(FcmSubscriptionReconciler.pollTopic),
            "~poll must still rebind to the rotated token even when Core Data save fails"
        )

        // Next launch: Core Data is writable again and Firebase reports the rotated token.
        let fake2 = Subscriber()
        let store2 = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let reconciler2 = FcmSubscriptionReconciler(store: store2, subscriber: fake2, defaults: defaults)
        let invalidated = reconciler2.noteRegistrationToken("token-two")
        reconciler2.reconcile(reason: "next launch")
        drainMainQueue()

        XCTAssertTrue(invalidated, "token rotation must retry after a failed store invalidation")
        XCTAssertTrue(fake2.subscribed.contains("alerts"), "subscription must be re-bound to the rotated token")
        XCTAssertTrue(store2.getSubscriptionsPendingFcmSubscribe().isEmpty)
    }

    func testBaseUrlRebindRetriesWhenStoreSaveFails() throws {
        let dbURL = try makeTempStoreURL()
        let suite = "ntfyTests.fcmRebind.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let homeServer = "https://home.example.com"
        let fake1 = Subscriber()
        let store1 = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let reconciler1 = FcmSubscriptionReconciler(store: store1, subscriber: fake1, defaults: defaults)
        reconciler1.noteRegistrationToken("token-one")
        drainMainQueue()
        let sub = store1.saveSubscription(baseUrl: homeServer, topic: "alerts")
        store1.setFcmSubscribed(sub, true)
        defaults.set("https://ntfy.sh/", forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl)

        let fakeRO = Subscriber()
        let storeRO = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        try makeReadOnly(storeRO)
        let reconcilerRO = FcmSubscriptionReconciler(store: storeRO, subscriber: fakeRO, defaults: defaults)
        reconcilerRO.reconcile(reason: "first launch with read-only store")
        drainMainQueue()

        // Next launch: writable store must still rebind under the current app base URL.
        let fake2 = Subscriber()
        let store2 = Store(storeURL: dbURL, credentialStore: InMemoryCredentialStore(), topicSecrets: InMemoryTopicSecretStore())
        let reconciler2 = FcmSubscriptionReconciler(store: store2, subscriber: fake2, defaults: defaults)
        reconciler2.reconcile(reason: "next launch")
        drainMainQueue()

        XCTAssertTrue(
            fake2.subscribed.contains(topicHash(baseUrl: homeServer, topic: "alerts")),
            "base URL rebind must retry after a failed store invalidation"
        )
        XCTAssertEqual(
            defaults.string(forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl),
            normalizeBaseUrl(Config.appBaseUrl)
        )
    }
}

// MARK: A topic kept in the app only (from notif 1.45)
//
// The safe side of every doubt is "still bound": these pin both halves. On, the topic's binding
// goes through the teardown ledger and nothing binds it again; off, or for a name another row wants,
// the binding stays or comes back at once.

extension FcmTeardownLedgerTests {
    private func bound(_ fake: Subscriber, _ r: FcmSubscriptionReconciler, _ topic: String = "alerts") -> Subscription {
        let row = live(topic)
        r.reconcile(reason: "bind \(topic)")
        drain()
        XCTAssertTrue(row.fcmSubscribed)
        return row
    }

    func testAppOnlyTearsTheBindingDownAndRetriesUntilFcmConfirms() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = bound(fake, r)
        try r.setAppOnly(true, subscription: row)
        XCTAssertEqual(fake.unsubscribes.map(\.name), ["alerts"])
        XCTAssertFalse(row.fcmSubscribed)
        fake.complete(0, error: Subscriber.Failure())
        drain()
        XCTAssertEqual(r.teardownLedger.entries.map(\.name), ["alerts"], "a failed teardown stays journalled")
        time.addTimeInterval(30)
        r.reconcile(reason: "later foreground")
        XCTAssertEqual(fake.unsubscribes.count, 2, "and is sent again after its backoff")
        fake.apply(1)
        fake.complete(1)
        drain()
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertEqual(fake.subscribes.filter { $0.name == "alerts" }.count, 1, "nothing bound it again")
    }

    func testAppOnlyTearsDownBothNamesAnNtfyShRowCanBeBoundUnder() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        defaults.set(FcmSubscriptionReconciler.pushNamingVersion, forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming)
        let row = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        try r.setAppOnly(true, subscription: row)
        XCTAssertEqual(Set(fake.unsubscribes.map(\.name)), [topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x"),
                                                            legacyTopicHash(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")])
        XCTAssertTrue(fake.subscribes.isEmpty)
    }

    func testNoReconcileTokenRotationOrAppBaseUrlRebindBindsItAgain() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = bound(fake, r)
        let other = bound(fake, r, "other")
        try r.setAppOnly(true, subscription: row)
        fake.apply(0)
        fake.complete(0)
        drain()
        r.reconcile(reason: "foreground")
        drain()
        r.noteRegistrationToken("rotated-\(UUID().uuidString)")
        drain()
        XCTAssertEqual(fake.subscribes.filter { $0.name == "other" }.count, 2, "the rotation rebinds the rest")
        XCTAssertTrue(other.fcmSubscribed)
        defaults.set("https://previous.example", forKey: FcmSubscriptionReconciler.defaultsKeyBindingsAppBaseUrl)
        r.reconcile(reason: "app base URL changed")
        drain()
        XCTAssertEqual(fake.subscribes.filter { $0.name == "other" }.count, 3)
        XCTAssertEqual(fake.subscribes.filter { $0.name == "alerts" }.count, 1, "bound once, before it was kept in the app")
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertFalse(row.fcmSubscribed)
        XCTAssertTrue(r.isPushSetupComplete, "a topic kept in the app waits for no push")
    }

    func testTheNtfyShRenameDoesNotBindAnAppOnlyRow() {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        store.context.performAndWait { row.appOnly = true; try? store.context.save() }
        r.reconcile(reason: "launch after the update")
        drain()
        XCTAssertFalse(fake.subscribes.contains { $0.name == topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x") },
                       "\(fake.subscribes.map(\.name))")
        XCTAssertTrue(fake.unsubscribes.contains { $0.name == legacyTopicHash(baseUrl: "http://ntfy.sh", topic: "alerts_q7x") })
        XCTAssertEqual(defaults.integer(forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming), FcmSubscriptionReconciler.pushNamingVersion,
                       "done once: a row with no name to rebind doesn't keep the rename, and its teardown, coming back")
    }

    func testASharedNameStaysBoundWhileAnotherRowWantsItAndGoesWhenNoneDoes() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        defaults.set(FcmSubscriptionReconciler.pushNamingVersion, forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming)
        let shared = topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        let quiet = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let wanted = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        r.reconcile(reason: "bind")
        drain()
        XCTAssertTrue(fake.bindings.contains(shared))
        try r.setAppOnly(true, subscription: quiet)
        drain()
        XCTAssertFalse(fake.unsubscribes.contains { $0.name == shared }, "the other row still wants it")
        XCTAssertFalse(r.teardownLedger.entries.contains { $0.name == shared })
        XCTAssertTrue(wanted.fcmSubscribed)
        XCTAssertTrue(fake.bindings.contains(shared))
        // The row that wanted it leaves: the one kept in the app doesn't hold the binding up.
        XCTAssertTrue(store.delete(subscription: wanted))
        r.unsubscribe(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        let index = try XCTUnwrap(fake.unsubscribes.lastIndex { $0.name == shared })
        fake.apply(index)
        fake.complete(index)
        drain()
        XCTAssertFalse(r.teardownLedger.entries.contains { $0.name == shared }, "\(r.teardownLedger.entries.map(\.name))")
        XCTAssertFalse(fake.bindings.contains(shared))
        XCTAssertFalse(quiet.fcmSubscribed)
    }

    func testTurningItOffWhileTheTeardownIsInFlightEndsBound() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = bound(fake, r)
        try r.setAppOnly(true, subscription: row)
        XCTAssertEqual(fake.unsubscribes.count, 1, "its callback is held")
        try r.setAppOnly(false, subscription: row)
        drain()
        XCTAssertTrue(row.fcmSubscribed, "bound again at once")
        XCTAssertEqual(r.teardownLedger.entries.map(\.name), ["alerts"], "the marker stays while the teardown's outcome is unknown")
        fake.apply(0) // the late teardown removes the fresh binding
        fake.complete(0)
        drain()
        XCTAssertTrue(fake.bindings.contains("alerts"))
        XCTAssertTrue(row.fcmSubscribed)
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
    }

    func testTurningItOffBindsAtOnceAndReadsPendingUntilConfirmed() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = bound(fake, r)
        try r.setAppOnly(true, subscription: row)
        fake.apply(0)
        fake.complete(0)
        drain()
        fake.delaySubscribe = true
        try r.setAppOnly(false, subscription: row)
        XCTAssertEqual(fake.subscribes.last?.name, "alerts", "bound again at once")
        XCTAssertFalse(row.fcmSubscribed)
        XCTAssertEqual(store.getSubscriptionsPendingFcmSubscribe().map(\.topic), ["alerts"], "waiting, as a topic just added is")
        XCTAssertFalse(r.isPushSetupComplete)
        guard fake.subscribes.count == 2 else { return XCTFail("it was never bound again") }
        fake.subscribes[1].callback(nil)
        drain()
        XCTAssertTrue(row.fcmSubscribed)
        XCTAssertTrue(r.isPushSetupComplete)
    }

    func testABindThatLandsAfterItWasTurnedOnIsTornDownAgain() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        fake.delaySubscribe = true
        r.reconcile(reason: "subscribed")
        try r.setAppOnly(true, subscription: row)
        XCTAssertEqual(fake.unsubscribes.count, 1)
        fake.apply(0)                     // FCM applies the teardown first,
        fake.bindings.insert("alerts")    // then the bind,
        fake.subscribes[0].callback(nil)  // whose confirmation lands before the teardown's.
        drain()
        XCTAssertFalse(row.fcmSubscribed, "never confirmed for a row kept in the app")
        fake.complete(0)
        drain()
        let next = try XCTUnwrap(fake.unsubscribes.indices.last)
        XCTAssertEqual(next, 1, "the late binding gets a teardown of its own")
        fake.apply(next)
        fake.complete(next)
        drain()
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertFalse(row.fcmSubscribed)
    }

    func testABindThatLandsAfterItsTeardownSettledIsTornDownToo() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        let row = live()
        fake.delaySubscribe = true
        r.reconcile(reason: "subscribed")
        try r.setAppOnly(true, subscription: row)
        fake.apply(0)
        fake.complete(0)                  // the teardown settles while the bind is unanswered (it stays
        drain()                           // in the ledger from 1.46, in case the app is killed here),
        XCTAssertEqual(r.teardownLedger.entries.map(\.name), ["alerts"])
        XCTAssertEqual(fake.unsubscribes.count, 1, "kept, not sent again")
        fake.bindings.insert("alerts")    // and only then FCM applies the bind it overtook.
        fake.subscribes[0].callback(nil)
        drain()
        XCTAssertEqual(fake.unsubscribes.map(\.name), ["alerts", "alerts"])
        guard fake.unsubscribes.count == 2 else { return }
        fake.apply(1)
        fake.complete(1)
        drain()
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertFalse(row.fcmSubscribed)
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertEqual(fake.unsubscribes.count, 2, "and it ends there")
    }

    /// Two spellings of one ntfy.sh topic, one of them kept in the app only: a rotation still binds
    /// the name for the other, and confirms only the other.
    func testTokenRotationBindsASharedNameForTheRowThatWantsIt() throws {
        let fake = Subscriber()
        let r = reconciler(fake)
        defaults.set(FcmSubscriptionReconciler.pushNamingVersion, forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming)
        let shared = topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        let quiet = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let wanted = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        try r.setAppOnly(true, subscription: quiet)
        drain()
        let before = fake.subscribes.filter { $0.name == shared }.count
        r.noteRegistrationToken("rotated-\(UUID().uuidString)")
        drain()
        XCTAssertEqual(fake.subscribes.filter { $0.name == shared }.count, before + 1)
        XCTAssertTrue(wanted.fcmSubscribed)
        XCTAssertFalse(quiet.fcmSubscribed)
        XCTAssertFalse(fake.unsubscribes.contains { $0.name == shared })
    }
}

// MARK: A topic deleted while its bind is in flight (from notif 1.46)
//
// `FcmTopicSubscriber` promises no order between a bind and a teardown, so each of these lets FCM
// apply the bind last. "Bound" is what `Subscriber.bindings` holds at the end.

extension FcmTeardownLedgerTests {
    /// Subscribed, with FCM's answer held, then deleted the way the app deletes a topic.
    private func deletedDuringItsBind(_ fake: Subscriber, _ r: FcmSubscriptionReconciler) {
        let row = live()
        fake.delaySubscribe = true
        r.reconcile(reason: "subscribed")
        XCTAssertEqual(fake.subscribes.map(\.name), ["alerts"])
        SubscriptionManager(store: store, reconciler: r).unsubscribe(row)
        drain()
        XCTAssertNil(store.getSubscription(baseUrl: Config.appBaseUrl, topic: "alerts"))
        XCTAssertEqual(fake.unsubscribes.map(\.name), ["alerts"])
    }

    /// Red on 8265229: only a row kept in the app only got a second teardown; a deleted one stayed bound.
    func testABindThatLandsAfterItsTopicWasDeletedIsTornDownAgain() {
        let fake = Subscriber()
        let r = reconciler(fake)
        deletedDuringItsBind(fake, r)
        fake.apply(0)
        fake.complete(0)                  // the teardown settles first,
        drain()
        fake.bindings.insert("alerts")    // and only then FCM applies the bind it overtook.
        fake.subscribes[0].callback(nil)
        drain()
        XCTAssertEqual(fake.unsubscribes.map(\.name), ["alerts", "alerts"])
        guard fake.unsubscribes.count == 2 else { return }
        fake.apply(1)
        fake.complete(1)
        drain()
        XCTAssertFalse(fake.bindings.contains("alerts"))
        XCTAssertTrue(r.teardownLedger.entries.isEmpty)
        XCTAssertEqual(fake.unsubscribes.count, 2, "and it ends there")
    }

    /// Red on 8265229: the teardown settled, left the ledger, and a launch killed before the bind's
    /// answer had nothing left to say the topic might still be bound.
    func testKilledBeforeTheBindAnswersTheNextLaunchTearsItDown() {
        let fake = Subscriber()
        let r = reconciler(fake)
        deletedDuringItsBind(fake, r)
        fake.apply(0)
        fake.complete(0)
        drain()
        // Killed here: the bind's answer never comes, and FCM applies it.
        time.addTimeInterval(60)
        let next = Subscriber()
        next.bindings = ["alerts"]
        let relaunched = reconciler(next)
        relaunched.reconcile(reason: "next launch")
        drain()
        XCTAssertEqual(next.unsubscribes.map(\.name), ["alerts"])
        guard next.unsubscribes.count == 1 else { return }
        next.apply(0)
        next.complete(0)
        drain()
        XCTAssertFalse(next.bindings.contains("alerts"))
        XCTAssertTrue(relaunched.teardownLedger.entries.isEmpty)
    }

    /// Deleted and added again within seconds: bound at the end, whichever of the first bind and the
    /// teardown FCM answers (and applies) first.
    func testDeletedThenAddedAgainBeforeTheFirstBindAnswersEndsBound() {
        for bindFirst in [true, false] {
            let fake = Subscriber()
            let r = reconciler(fake)
            deletedDuringItsBind(fake, r)
            let again = live()
            r.reconcile(reason: "added again")
            fake.delaySubscribe = false
            let bind = { fake.bindings.insert("alerts"); fake.subscribes[0].callback(nil); self.drain() }
            let teardown = { fake.apply(0); fake.complete(0); self.drain() }
            if bindFirst { bind(); teardown() } else { teardown(); bind() }
            for index in fake.unsubscribes.indices.dropFirst() { fake.apply(index); fake.complete(index); drain() }
            XCTAssertTrue(fake.bindings.contains("alerts"), "bindFirst: \(bindFirst)")
            XCTAssertTrue(again.fcmSubscribed, "bindFirst: \(bindFirst)")
            XCTAssertTrue(r.teardownLedger.entries.isEmpty, "bindFirst: \(bindFirst)")
            XCTAssertTrue(store.delete(subscription: again))
        }
    }

    /// The bridge wakes the same hash a direct bind uses, and two spellings of ntfy.sh share it: one
    /// row deleted during its bind never takes the name from the other.
    func testDeletedDuringItsBindASharedNameStaysBoundForTheOtherRow() {
        let fake = Subscriber()
        let r = reconciler(fake)
        defaults.set(FcmSubscriptionReconciler.pushNamingVersion, forKey: FcmSubscriptionReconciler.defaultsKeyPushNaming)
        let shared = topicHash(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        let removed = store.saveSubscription(baseUrl: "http://ntfy.sh", topic: "alerts_q7x")
        let kept = store.saveSubscription(baseUrl: "https://ntfy.sh", topic: "alerts_q7x")
        fake.delaySubscribe = true
        r.reconcile(reason: "subscribed")
        SubscriptionManager(store: store, reconciler: r).unsubscribe(removed)
        drain()
        fake.delaySubscribe = false
        fake.subscribes.forEach { $0.callback(nil) }
        drain()
        XCTAssertFalse(fake.unsubscribes.contains { $0.name == shared }, "\(fake.unsubscribes.map(\.name))")
        XCTAssertTrue(fake.bindings.contains(shared))
        XCTAssertTrue(kept.fcmSubscribed)
        XCTAssertFalse(r.teardownLedger.entries.contains { $0.name == shared })
    }
}
