// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ntfy

@MainActor
final class ShareTests: XCTestCase {
    private var store: Store!
    override func setUp() { super.setUp(); store = Store(inMemory: true) }
    private func topic(_ name: String = "share-tests", base: String = "https://example.org") -> Subscription {
        store.saveSubscription(baseUrl: base, topic: name)
    }
    func testDiscardOnlyForChangesToSharedContent() {
        let file = URL(fileURLWithPath: "/tmp/photo.jpg")
        let original = ShareItemLoader.Content(message: "https://example.org", files: [file])
        XCTAssertFalse(original.hasEdits(title: "", message: original.message, files: [file]))
        XCTAssertTrue(original.hasEdits(title: "Title", message: original.message, files: [file]))
        XCTAssertTrue(original.hasEdits(title: "", message: "", files: [file]))
        XCTAssertTrue(original.hasEdits(title: "", message: original.message, files: []))
    }

    func testShareOrderUsesPinsVisibleNamesAndActivityWithoutChangingSelection() {
        let early = topic("z"), late = topic("a"), pin = topic("p")
        early.customDisplayName = "Alpha"
        late.customDisplayName = "Zulu"
        pin.pinned = true
        let topics = [late, early, pin]
        XCTAssertEqual(ShareTopicSelection.ordered(topics, store: store), [pin, early, late])
        store.save(notificationsFromMessages: [
            Message(id: "recent", time: 1_800_000_000, event: "message", topic: "a", message: "New")
        ], withSubscription: late)
        store.saveTopicSortOrder(.recentActivity)
        let ordered = ShareTopicSelection.ordered(topics, store: store)
        XCTAssertEqual(ordered, [pin, late, early])
        XCTAssertEqual(ShareTopicSelection.choose(ordered, lastURL: early.urlString()), early)
    }

    func testShareLabelsIdentifyServersOnlyForDuplicateNames() {
        let first = topic(), second = topic(base: "https://other.example"), unique = topic("unique")
        let labels = ShareTopicSelection.labels([first, second, unique])
        XCTAssertEqual(labels[first.urlString()], "share-tests · example.org")
        XCTAssertTrue(labels[second.urlString()]?.contains("other.example") == true)
        XCTAssertEqual(labels[unique.urlString()], "unique")
    }

    func testWebURLProviderBecomesMessageBody() async throws {
        let url = URL(string: "https://example.org/story?q=one#two")!
        let provider = NSItemProvider(object: url as NSURL)
        let result = try await ShareItemLoader.load([provider])
        XCTAssertEqual(result.message, url.absoluteString)
        XCTAssertNil(result.fileURL)
        let request = try ApiService.shared.buildPublishRequest(subscription: topic(), user: nil, message: result.message, title: "Link").get()
        XCTAssertEqual(request.httpBody, Data(url.absoluteString.utf8))
    }
    func testSelectedTextProviderBecomesEditableMessage() async throws {
        let text = "Selected café text\nSecond line"
        let result = try await ShareItemLoader.load([NSItemProvider(object: text as NSString)])
        let model = ComposeModel(); model.message = result.message; model.title = "Edited title"; model.message += " edited"
        let request = try ApiService.shared.buildPublishRequest(subscription: topic(), user: .accessToken("tk_test"), message: model.message, title: model.title).get()
        XCTAssertEqual(result.message, text)
        XCTAssertEqual(request.httpBody, Data((text + " edited").utf8))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tk_test")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Title"), "Edited title")
    }
    func testImageFileRepresentationStagesExactBytesWithoutDecoding() async throws {
        try await checkFile(type: .jpeg, name: "large-photo.jpg", count: 18 * 1024 * 1024)
    }
    func testGenericFileRepresentationStagesExactBytes() async throws {
        try await checkFile(type: .pdf, name: "document.pdf", count: 8192)
    }
    private func checkFile(type: UTType, name: String, count: Int) async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(name)
        let data = Data((0..<count).map { UInt8($0 % 251) })
        try data.write(to: source); defer { try? FileManager.default.removeItem(at: source) }
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { callback in
            callback(source, false, nil); return nil
        }
        let result = try await ShareItemLoader.load([provider])
        let staged = try XCTUnwrap(result.fileURL)
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        XCTAssertNotEqual(source, staged); XCTAssertEqual(try Data(contentsOf: staged), data)
        let options = PublishOptions(fileURL: staged, attachmentLimit: Int64(count))
        let request = try ApiService.shared.buildPublishRequest(subscription: topic(), user: .basic(username: "user", password: "pass"), message: "caption", title: "File", options: options, streamFile: true).get()
        XCTAssertNil(request.httpBody); XCTAssertNil(request.httpBodyStream)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(count))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Message"), "caption")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic dXNlcjpwYXNz")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Filename"))
    }
    func testFileURLProviderUploadsRatherThanSendingLocalPath() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("share-file.txt")
        try Data("a file".utf8).write(to: source); defer { try? FileManager.default.removeItem(at: source) }
        let result = try await ShareItemLoader.load([NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)])
        XCTAssertTrue(result.message.isEmpty)
        let staged = try XCTUnwrap(result.fileURL)
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        XCTAssertEqual(try Data(contentsOf: staged), Data("a file".utf8))
    }
    /// A Mac's Finder hands over a picture as "JPEG image.jpeg" next to its file address.
    func testPictureKeepsTheNameOfItsFileAddress() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let generic = folder.appendingPathComponent("JPEG image.jpeg"), original = folder.appendingPathComponent("Boiler room.jpg")
        for file in [generic, original] { try Data([1, 2, 3]).write(to: file) }
        let provider = NSItemProvider(item: original as NSURL, typeIdentifier: UTType.fileURL.identifier)
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { callback in
            callback(generic, false, nil); return nil
        }
        let staged = try await ShareItemLoader.load([provider]).fileURL
        defer { staged.map { try? FileManager.default.removeItem(at: $0.deletingLastPathComponent()) } }
        XCTAssertEqual(staged?.deletingPathExtension().lastPathComponent, "Boiler room")
        XCTAssertEqual(try staged.map { try Data(contentsOf: $0) }, Data([1, 2, 3]))
    }
    func testUnsupportedAndEmptySharesFailClosed() async throws {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: "org.example.unsupported", visibility: .all) { callback in
            callback(Data([1]), nil); return nil
        }
        do { _ = try await ShareItemLoader.load([provider]); XCTFail("Unsupported share accepted") }
        catch { XCTAssertNotNil(error as? ShareItemLoader.Failure) }
        do { _ = try await ShareItemLoader.load([]); XCTFail("Empty share accepted") }
        catch { XCTAssertNotNil(error as? ShareItemLoader.Failure) }
    }

    func testTenFilesCanShareEvenWhenAnotherProviderFails() async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("duplicate.pdf")
        try Data([1,2,3]).write(to: source); defer { try? FileManager.default.removeItem(at: source) }
        let file = NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let broken = NSItemProvider()
        broken.registerFileRepresentation(forTypeIdentifier: UTType.pdf.identifier, fileOptions: [], visibility: .all) { callback in
            callback(nil, false, CocoaError(.fileReadUnknown))
            return nil
        }
        let content = try await ShareItemLoader.load([file, broken] + Array(repeating: file, count: 9))
        let model = ComposeModel()
        model.accept(content)
        defer { model.close() }
        XCTAssertEqual(Set(content.files).count, 10)
        XCTAssertEqual(content.unreadable, 1)
        XCTAssertFalse(model.warning.isEmpty)
        XCTAssertTrue(model.canSend)
        XCTAssertFalse(content.hasEdits(title: "", message: "", files: model.files))
        model.removeFile(content.files[4])
        XCTAssertTrue(content.hasEdits(title: "", message: "", files: model.files))
        XCTAssertFalse(FileManager.default.fileExists(atPath: content.files[4].path))
        model.close()
        XCTAssertFalse(content.files.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    private func sources() throws -> [URL] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try ["c.pdf", "a.pdf", "b.pdf"].enumerated().map { index, name in
            let url = folder.appendingPathComponent(name)
            try Data(repeating: 1, count: index == 1 ? 8 : 2).write(to: url)
            return url
        }
    }

    func testSendWaitsForAckAndRetryResumesAtFailureWithoutRepeatingCaption() async throws {
        let urls = try sources()
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        let draft = ComposeModel()
        defer { draft.close() }
        let content = try await ShareItemLoader.load(urls.map {
            NSItemProvider(item: $0 as NSURL, typeIdentifier: UTType.fileURL.identifier)
        })
        draft.accept(content)
        XCTAssertEqual(draft.files.map(\.lastPathComponent), urls.map(\.lastPathComponent))
        draft.title = "Review"
        draft.message = "Caption"
        draft.tags = "bell"
        draft.priority = 5
        draft.delay = "1h"
        draft.markdown = true
        draft.clickURL = "https://example.org"
        draft.attachmentLimit = 10
        let destination = topic()
        var posts: [ComposeModel.Post] = []
        var ack: ((Result<Void, TopicPublisher.Failure>) -> Void)?
        var finished = 0
        func send() {
            draft.send(to: destination, publish: { post, reply in
                posts.append(post)
                ack = reply
            }, completion: { finished += 1 })
        }
        send()
        send()
        XCTAssertEqual(posts.count, 1)
        let first = try XCTUnwrap(posts.first)
        XCTAssertEqual(first.title, "Review")
        XCTAssertEqual(first.message, "Caption")
        XCTAssertEqual(first.priority, 5)
        XCTAssertEqual(first.tags, "bell")
        XCTAssertEqual(first.options.clickURL, draft.clickURL)
        XCTAssertTrue(first.options.markdown)
        XCTAssertEqual(first.options.delay, "1h")
        ack?(.success(()))
        XCTAssertEqual(posts.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: content.files[0].path))
        XCTAssertEqual(draft.sendingLabel, String(localized: "Sending \(2) of \(3)…"))
        for failure in [ApiService.PublishError.network("offline"), .http(429)] {
            ack?(.failure(.init(message: failure.userMessage)))
            XCTAssertTrue(draft.error.contains(failure.userMessage))
            XCTAssertTrue(draft.error.contains("a.pdf"))
            XCTAssertEqual(draft.sent, 1)
            XCTAssertEqual(draft.files, Array(content.files.dropFirst()))
            XCTAssertEqual(draft.title + draft.message, "")
            XCTAssertEqual(finished, 0)
            XCTAssertTrue(draft.canSend)
            send()
        }
        ack?(.success(()))
        ack?(.success(()))
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(posts.map { $0.options.filename }, ["c.pdf","a.pdf","a.pdf","a.pdf","b.pdf"])
        for post in posts.dropFirst() {
            XCTAssertEqual(post.message + post.title + post.tags + post.options.clickURL, "")
            XCTAssertFalse(post.options.markdown)
            XCTAssertEqual(post.priority, 2)
            XCTAssertEqual(post.options.delay, "1h")
        }
        XCTAssertFalse(content.files.contains { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testExpiredSendWaitsForCurrentReplyAndResumesOnlyTheRemainder() async throws {
        let urls = try sources()
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        let draft = ComposeModel()
        defer { draft.close() }
        draft.accept(await ShareItemLoader.documents(urls))
        draft.message = "Only once"
        draft.delay = "30m"
        let destination = topic()
        var posts: [ComposeModel.Post] = []
        var reply: ((Result<Void, TopicPublisher.Failure>) -> Void)?
        var completed = 0
        func send(_ activity: SendActivity) {
            draft.send(to: destination, publish: { post, done in
                posts.append(post)
                reply = done
            }, activity: activity, completion: { completed += 1 })
        }

        let first = SendActivity()
        send(first)
        XCTAssertFalse(first.ended)
        reply?(.success(()))
        XCTAssertFalse(first.ended)
        first.end() // iOS expires the assertion with the second request in flight.
        XCTAssertTrue(draft.busy)
        XCTAssertFalse(draft.canSend)
        reply?(.success(()))
        XCTAssertEqual(completed, 0)
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(draft.error, String(localized: "Sent \(2) of \(3)."))
        XCTAssertEqual(draft.files.map(\.lastPathComponent), ["b.pdf"])
        XCTAssertTrue(draft.canSend)

        let retry = SendActivity()
        send(retry)
        first.end() // A late expiry from the previous Send cannot stop this one.
        XCTAssertFalse(retry.ended)
        reply?(.success(()))
        XCTAssertTrue(retry.ended)
        XCTAssertEqual(completed, 1)
        XCTAssertTrue(draft.files.isEmpty)
        XCTAssertEqual(posts.map { $0.options.filename }, ["c.pdf", "a.pdf", "b.pdf"])
        XCTAssertEqual(posts.map(\.message), ["Only once", "", ""])
        XCTAssertEqual(posts.map(\.priority), [3, 2, 2])
        XCTAssertEqual(posts.last?.options.delay, "30m")
    }

    func testFailedSendEndsActivityAndLeavesFileReadyForRetry() async throws {
        let urls = try sources()
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        let draft = ComposeModel()
        defer { draft.close() }
        draft.accept(await ShareItemLoader.documents(urls))
        let activity = SendActivity()
        draft.send(to: topic(), publish: { _, reply in
            reply(.failure(.init(message: "offline")))
        }, activity: activity, completion: { XCTFail("Publish failed") })
        XCTAssertTrue(activity.ended)
        XCTAssertTrue(draft.canSend)
        XCTAssertEqual(draft.fileName, "c.pdf")
        XCTAssertTrue(draft.error.contains("offline"))
    }

    func testDocumentLimitNamesOnlyOffenderAndMinimumPrioritySurvivesRemoval() async throws {
        let urls = try sources()
        defer { try? FileManager.default.removeItem(at: urls[0].deletingLastPathComponent()) }
        let draft = ComposeModel()
        defer { draft.close() }
        draft.attachmentLimit = 3
        draft.priority = 1
        draft.selectFiles(.success(Array(repeating: urls[0], count: 11)))
        XCTAssertFalse(draft.error.isEmpty)
        XCTAssertTrue(draft.files.isEmpty)
        draft.accept(await ShareItemLoader.documents(urls))
        let destination = topic()
        var delivered: [String] = []
        func send() {
            draft.send(to: destination, publish: { post, reply in
                let request = ApiService.shared.buildPublishRequest(subscription: destination, user: nil,
                    message: post.message, title: post.title, priority: post.priority, options: post.options)
                switch request {
                case .success(let built):
                    XCTAssertEqual(built.value(forHTTPHeaderField: "Priority"), "1")
                    delivered.append(post.options.filename)
                    reply(.success(()))
                case .failure(let error): reply(.failure(.init(message: error.userMessage)))
                }
            }, completion: {})
        }
        send()
        XCTAssertEqual(delivered, ["c.pdf"])
        XCTAssertTrue(draft.error.contains("a.pdf"))
        XCTAssertEqual(draft.files.count, 2)
        draft.removeFile(try XCTUnwrap(draft.fileURL))
        send()
        XCTAssertEqual(delivered, ["c.pdf", "b.pdf"])
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })

        let next = ComposeModel()
        defer { next.close() }
        next.accept(await ShareItemLoader.documents(urls))
        next.delay = "30m"
        next.send(to: destination, publish: { post, reply in
            if post.options.filename == "c.pdf" { reply(.success(())) }
            else { reply(.failure(.init(message: "offline"))) }
        }, completion: { XCTFail("Stopped at the second file") })
        XCTAssertEqual(next.sent, 1)
        for file in next.files { next.removeFile(file) }
        XCTAssertFalse(next.dirty)
        XCTAssertEqual(next.priority, 3)
        XCTAssertTrue(next.delay.isEmpty)
    }
    func testTopicSelectionRemembersServerAndFallsBackAfterDeletion() {
        let a = topic("same", base: "https://a.example.org"), b = topic("same", base: "https://b.example.org")
        XCTAssertEqual(ShareTopicSelection.choose([a,b], lastURL: b.urlString()), b)
        XCTAssertEqual(ShareTopicSelection.choose([a], lastURL: b.urlString()), a)
        XCTAssertEqual(ShareTopicSelection.choose([b,a], lastURL: nil), a)
        XCTAssertNil(ShareTopicSelection.choose([], lastURL: b.urlString()))
    }
}

final class ShareBudgetTests: XCTestCase {
    func testWarmAppObservesExtensionRefusalAndOlderSuccessCannotEraseIt() throws {
        let name = "share-budget-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let app = ServerCooldown(defaults: defaults)
        let share = ServerCooldown(defaults: defaults)
        let attempt = try XCTUnwrap(app.claimAttempt(server: "https://budget.example.org", manual: true, kind: .publish))
        share.limit(server: "https://budget.example.org", retryAfter: "120", kind: .publish)
        XCTAssertFalse(app.claim(server: "https://budget.example.org", manual: true, kind: .publish))
        app.succeeded(server: "https://budget.example.org", attempt: attempt)
        XCTAssertFalse(ServerCooldown(defaults: defaults).claim(server: "https://budget.example.org", manual: true, kind: .publish))
    }
}

@MainActor
final class ShareNativeTests: XCTestCase {
    func testProviderToStockServerPhotoHasExactBytesAndTextLinkArrive() async throws {
        guard let base = ProcessInfo.processInfo.environment["COMPOSE_STOCK_URL"],
              let path = ProcessInfo.processInfo.environment["COMPOSE_PHOTO_PATH"] else { throw XCTSkip("Opt in with stock loopback URL and JPEG fixture") }
        let source = URL(fileURLWithPath: path)
        let bytes = try Data(contentsOf: source)
        let provider = NSItemProvider()
        provider.registerFileRepresentation(forTypeIdentifier: UTType.jpeg.identifier, fileOptions: [], visibility: .all) { completion in
            completion(source, false, nil);return nil
        }
        let content = try await ShareItemLoader.load([provider])
        let staged = try XCTUnwrap(content.fileURL)
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        let store = Store(inMemory: true)
        let topic = store.saveSubscription(baseUrl: base, topic: "share-native-" + UUID().uuidString)
        let api = ApiService()
        let (account,_) = try await URLSession.shared.data(from: URL(string: base + "/v1/account")!)
        let limit = try XCTUnwrap(PublishOptions.attachmentLimit(from: account))
        let options = PublishOptions(filename: "large-photo.jpg", fileURL: staged, attachmentLimit: limit)
        func publish(_ message: String, _ options: PublishOptions = PublishOptions()) async throws {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void,Error>) in
                api.publish(subscription: topic, user: nil, message: message, title: "From Share", options: options,
                    completionHandler: { continuation.resume() }, failureHandler: { continuation.resume(throwing: $0) })
            }
        }
        try await publish("Photo caption",options)
        let link = try await ShareItemLoader.load([NSItemProvider(object: URL(string:"https://example.org/shared")! as NSURL)])
        try await publish(link.message)
        let text = try await ShareItemLoader.load([NSItemProvider(object: "Selected text" as NSString)])
        try await publish(text.message)
        let (data,_) = try await URLSession.shared.data(from: URL(string:topic.urlString()+"/json?poll=1")!)
        let rows = try String(decoding:data,as:UTF8.self).split(separator:"\n").map { try JSONSerialization.jsonObject(with:Data($0.utf8)) as! [String:Any] }
        XCTAssertEqual(rows.count,3)
        let attachment = try XCTUnwrap(rows[0]["attachment"] as? [String:Any])
        let url = try XCTUnwrap(attachment["url"] as? String)
        let (downloaded,_) = try await URLSession.shared.data(from: URL(string:url)!)
        XCTAssertEqual(downloaded,bytes)
        XCTAssertEqual(rows[0]["message"] as? String,"Photo caption")
        XCTAssertEqual(rows[1]["message"] as? String,"https://example.org/shared")
        XCTAssertEqual(rows[2]["message"] as? String,"Selected text")
        let receipt=XCTAttachment(data:data,uniformTypeIdentifier:"public.json");receipt.name="share-native-receipt";receipt.lifetime = .keepAlways;add(receipt)
    }
}

@MainActor
final class ShareTopicChangeTests: XCTestCase {
    func testChangingDestinationClearsRequestChangeRefusalEvenWithIdenticalContent() async throws {
        let base = "http://127.0.0.1:1"
        let store = Store(inMemory:true)
        let a = store.saveSubscription(baseUrl:base,topic:"first")
        let b = store.saveSubscription(baseUrl:base,topic:"second")
        let model = ComposeModel();model.message="Same text"
        let budget = ServerCooldown.shared
        budget.limit(server:base,retryAfter:nil,condition:"request-change",kind:.publish)
        XCTAssertTrue(budget.claim(server:base,manual:true,kind:.publish))
        model.send(subscription:a,store:store) {}
        for _ in 0..<100 where model.busy { try await Task.sleep(nanoseconds:1_000_000) }
        XCTAssertFalse(model.busy)
        model.send(subscription:b,store:store) {}
        XCTAssertFalse(budget.hasNonTimeRefusal(server:base,kind:.publish))
        budget.requestChanged(server:base,kind:.publish)
        model.close()
    }
}

final class ShareUserAgentTests: XCTestCase {
    func testShareExtensionDoesNotIdentifyAsNotificationService() {
        let kind=ApiService.ProcessKind(bundleURL:URL(fileURLWithPath:"/App/ntfy.app/PlugIns/ntfyShare.appex"))
        let agent=ApiService.makeUserAgent(processKind:kind)
        XCTAssertFalse(agent.contains("; NSE"))
        XCTAssertTrue(agent.contains("; Share"))
    }
}

final class ShareBudgetNormalizationTests: XCTestCase {
    func testFutureProbeRemainsClampedAcrossWarmRefresh() {
        let name="share-future-"+UUID().uuidString
        let defaults=UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        var now=Date(timeIntervalSince1970:1_700_000_000)
        let server="https://future.example.org", scope="https://future.example.org|118|publish"
        defaults.set([scope:now.timeIntervalSince1970+600],forKey:"deliveryBudgetCooldowns118r2")
        defaults.set([scope:"request-change"],forKey:"deliveryBudgetChanges118r2")
        defaults.set([scope:now.timeIntervalSince1970+31_536_000],forKey:"deliveryBudgetProbes118r2")
        let budget=ServerCooldown(defaults:defaults,now:{now})
        XCTAssertFalse(budget.claim(server:server,manual:true,kind:.publish))
        now=now.addingTimeInterval(61)
        XCTAssertTrue(budget.claim(server:server,manual:true,kind:.publish))
    }
    func testUnknownConditionCannotBypassTimedPauseDuringRefresh() {
        let name="share-condition-"+UUID().uuidString
        let defaults=UserDefaults(suiteName:name)!
        defer { defaults.removePersistentDomain(forName:name) }
        let now=Date(timeIntervalSince1970:1_700_000_000), scope="https://condition.example.org|118|publish"
        defaults.set([scope:now.timeIntervalSince1970+120],forKey:"deliveryBudgetCooldowns118r2")
        defaults.set([scope:"unknown"],forKey:"deliveryBudgetChanges118r2")
        let budget=ServerCooldown(defaults:defaults,now:{now})
        XCTAssertFalse(budget.claim(server:"https://condition.example.org",manual:true,kind:.publish))
    }
}

final class ShareItemLoaderAuditTests: XCTestCase {
    private func makeJpegWithGPS() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gps-photo-\(UUID().uuidString).jpg")
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmap = CGContext(
            data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        bitmap.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
        bitmap.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        let cgImage = try XCTUnwrap(bitmap.makeImage())
        let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.3349,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.0090,
                kCGImagePropertyGPSLongitudeRef: "W"
            ]
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return url
    }

    func testFileURLImageStripsGPSLocationMetadata() async throws {
        let source = try makeJpegWithGPS()
        defer { try? FileManager.default.removeItem(at: source) }

        // Sanity: source carries GPS coordinates.
        let srcRef = try XCTUnwrap(CGImageSourceCreateWithURL(source as CFURL, nil))
        let srcProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(srcRef, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(srcProps[kCGImagePropertyGPSDictionary], "sanity: source fixture must have GPS metadata")

        let provider = NSItemProvider(item: source as NSURL, typeIdentifier: UTType.fileURL.identifier)
        let content = try await ShareItemLoader.load([provider])
        let staged = try XCTUnwrap(content.fileURL)
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }

        let stagedRef = try XCTUnwrap(CGImageSourceCreateWithURL(staged as CFURL, nil))
        let stagedProps = (CGImageSourceCopyPropertiesAtIndex(stagedRef, 0, nil) as? [CFString: Any]) ?? [:]
        XCTAssertNil(
            stagedProps[kCGImagePropertyGPSDictionary],
            "sharing a photo via fileURL must strip GPS EXIF metadata"
        )
    }

    func testAuxiliaryUnsupportedProviderDoesNotAbortValidShare() async throws {
        let link = NSItemProvider(object: URL(string: "https://example.org/place")! as NSURL)
        let auxiliary = NSItemProvider()
        auxiliary.registerDataRepresentation(forTypeIdentifier: "org.example.auxiliary-metadata", visibility: .all) { cb in
            cb(Data([1, 2, 3]), nil)
            return nil
        }

        let text = NSItemProvider(object: "Hello from app" as NSString)
        let sharedText = try await ShareItemLoader.load([text, auxiliary])
        XCTAssertEqual(sharedText.message, "Hello from app")
        let content = try await ShareItemLoader.load([link, auxiliary])
        XCTAssertEqual(content.message, "https://example.org/place")
        XCTAssertEqual(content.unreadable, 0)
        await MainActor.run {
            let draft = ComposeModel()
            draft.accept(content)
            XCTAssertTrue(draft.warning.isEmpty)
        }
    }
}
