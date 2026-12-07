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

    // MARK: Item 1, a busy topic's first poll froze the app

    /// Subscribing to a busy topic (ntfy keeps 12 h; 4320 messages is one every 10 s) froze the app for
    /// about 1.2 s: the poll callback saved the batch, and then looked up its alerts, on the main queue
    /// (L1 F2). Both now run on a context of their own; the main queue only merges the result, and the
    /// result is there when the save returns, as before.
    func testBigPollSaveLeavesTheMainQueueFree() {
        let store = makeStore()
        let sub = store.saveSubscription(baseUrl: "https://busy.invalid", topic: "busy")
        guard let request = store.pollRequest(for: sub) else { return XCTFail("no poll request") }
        let now = Int64(Date().timeIntervalSince1970)
        let messages = (0..<4320).map {
            Message(id: "m\($0)", time: now - 43_200 + Int64($0) * 10, event: "message", topic: "busy", message: "note \($0)")
        }
        var longestGap: TimeInterval = 0
        var last = Date()
        let ticker = Timer(timeInterval: 0.005, repeats: true) { _ in
            let tick = Date(); longestGap = max(longestGap, tick.timeIntervalSince(last)); last = tick
        }
        RunLoop.main.add(ticker, forMode: .common)
        var saved: Int?
        var alerts = 0
        var saveTime: TimeInterval = 0
        var alertTime: TimeInterval = 0
        let done = expectation(description: "poll stored")
        DispatchQueue.global().async {
            let started = Date()
            saved = store.save(notificationsFromMessages: messages, polledWith: request)?.count
            saveTime = Date().timeIntervalSince(started)
            let looked = Date()
            alerts = store.alertCandidates(from: messages, baseUrl: request.baseUrl).count
            alertTime = Date().timeIntervalSince(looked)
            done.fulfill()
        }
        wait(for: [done], timeout: 60)
        ticker.invalidate()
        print("K1-item1 save \(saveTime) s, alert lookup \(alertTime) s, longest main-queue gap \(longestGap) s")
        XCTAssertEqual(saved, 4320)
        XCTAssertEqual(alerts, 4320)
        XCTAssertEqual(sub.lastNotificationId, "m4319", "the view context has the save when it returns")
        XCTAssertLessThan(longestGap, 0.25, "the main queue was held \(longestGap) s of a \(saveTime + alertTime) s poll")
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

    // MARK: Item 4, a trickling download waited 600 s

    /// A tapped download whose server sent a byte now and then showed "Downloading 0%" until the 600 s
    /// resource limit; the 30 s idle timeout never fired (L1 round 2). Now too few bytes in a window
    /// fail it as a timeout, while a slow but steady download longer than the window still finishes.
    /// The window is 1 s here (30 s in the app).
    func testTricklingDownloadFailsAsStalledButASlowSteadyOneFinishes() async throws {
        let trickle = try PacedServer(total: 100_000, chunk: 1, every: 0.2)
        defer { trickle.stop() }
        let started = Date()
        do {
            _ = try await stallCheckedDownload(trickle.url)
            XCTFail("a trickle must not count as a download")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "stopped at the stall window, not the resource limit")

        let steady = try PacedServer(total: 120_000, chunk: 8_000, every: 0.2) // 40 KB/s for 3 s
        defer { steady.stop() }
        let (file, _) = try await stallCheckedDownload(steady.url)
        let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int
        XCTAssertEqual(size, 120_000)
        try? FileManager.default.removeItem(at: file)
    }

    private func stallCheckedDownload(_ url: URL) async throws -> (URL, URLResponse) {
        let delegate = DownloadDelegate(maxSize: nil, onProgress: nil, baseUrl: url.absoluteString, customHeaderNames: [],
                                        stallWindow: 1, stallMinimumBytes: 4_096)
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await delegate.download(using: session, request: URLRequest(url: url))
    }
}


/// Answers every request with `total` bytes, `chunk` bytes every `every` seconds.
private final class PacedServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "PacedServer")
    let url: URL

    init(total: Int, chunk: Int, every: TimeInterval) throws {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        let queue = self.queue
        var accepted: [NWConnection] = []
        listener.newConnectionHandler = { conn in
            accepted.append(conn)
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(head.utf8), completion: .idempotent)
                var sent = 0
                func next() {
                    guard sent < total else { return }
                    let size = min(chunk, total - sent)
                    sent += size
                    conn.send(content: Data(count: size), completion: .contentProcessed { error in
                        guard error == nil else { return }
                        queue.asyncAfter(deadline: .now() + every, execute: next)
                    })
                }
                next()
            }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port?.rawValue else {
            throw URLError(.cannotConnectToHost)
        }
        url = URL(string: "http://127.0.0.1:\(port)/file.bin")!
        connectionsSnapshot = { queue.sync { accepted } }
    }

    private var connectionsSnapshot: () -> [NWConnection] = { [] }

    func stop() {
        listener.cancel()
        connectionsSnapshot().forEach { $0.cancel() }
    }
}

private extension NSManagedObjectContext {
    func performAndWaitReturning<T>(_ body: () -> T) -> T {
        var result: T!
        performAndWait { result = body() }
        return result
    }
}
