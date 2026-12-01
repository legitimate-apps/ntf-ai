// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import ntfy

final class TopicIconTests: XCTestCase {
    private var root: URL!
    private var suite: String!
    private var defaults: UserDefaults!
    private var iconStore: TopicIconStore!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("topic-icons-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        suite = "TopicIconTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        iconStore = TopicIconStore(defaults: defaults, directory: root)
    }

    override func tearDownWithError() throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Synthetic image helpers

    private func makePNG(width: Int, height: Int, color: UIColor = .systemBlue) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(image.pngData())
    }

    private func makeJPEGWithGPS(width: Int = 200, height: Int = 150) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let uiImage = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let cgImage = try XCTUnwrap(uiImage.cgImage)
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let gps: [CFString: Any] = [
            kCGImagePropertyGPSLatitude: 45.5017,
            kCGImagePropertyGPSLatitudeRef: "N",
            kCGImagePropertyGPSLongitude: 73.5673,
            kCGImagePropertyGPSLongitudeRef: "W"
        ]
        let exif: [CFString: Any] = [
            kCGImagePropertyExifUserComment: "secret-camera-note"
        ]
        let properties: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: gps,
            kCGImagePropertyExifDictionary: exif
        ]
        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func makeAnimatedGIF(width: Int = 64, height: Int = 64) throws -> Data {
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let colors: [UIColor] = [.systemRed, .systemGreen]
        for color in colors {
            let frame = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            }
            let cg = try XCTUnwrap(frame.cgImage)
            CGImageDestinationAddImage(dest, cg, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    private func storedFiles() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    }

    // MARK: - Persistence & lifecycle

    func testSetReplaceRemovePersistsPerTopicAndSurvivesRelaunch() throws {
        let topicA = "x-coredata://store/Subscription/p1"
        let topicB = "x-coredata://store/Subscription/p2"

        XCTAssertNil(iconStore.icon(for: topicA))
        XCTAssertNil(iconStore.icon(for: topicB))

        // Set image on topic A
        let pngA = try makePNG(width: 512, height: 512, color: .systemIndigo)
        try iconStore.setImage(pngA, for: topicA)
        guard case .image(let firstFile)? = iconStore.icon(for: topicA) else {
            return XCTFail("Expected stored image icon for topic A")
        }
        XCTAssertNil(iconStore.icon(for: topicB), "Topic B must remain unaffected")
        XCTAssertNotNil(iconStore.image(for: topicA))
        XCTAssertEqual(try storedFiles().map(\.lastPathComponent), [firstFile])

        // Simulate app relaunch with a fresh TopicIconStore pointing to the same storage
        let relaunched1 = TopicIconStore(defaults: defaults, directory: root)
        XCTAssertEqual(relaunched1.icon(for: topicA), .image(fileName: firstFile))
        XCTAssertNotNil(relaunched1.image(for: topicA))
        XCTAssertNil(relaunched1.icon(for: topicB))

        // Replace topic A image with emoji; previous image file must be removed
        try relaunched1.setEmoji("🏠", for: topicA)
        XCTAssertEqual(relaunched1.icon(for: topicA), .emoji("🏠"))
        XCTAssertNil(relaunched1.image(for: topicA))
        XCTAssertTrue(try storedFiles().isEmpty, "Replacing image with emoji must clean up old file")

        // Survives another relaunch
        let relaunched2 = TopicIconStore(defaults: defaults, directory: root)
        XCTAssertEqual(relaunched2.icon(for: topicA), .emoji("🏠"))

        // Replace emoji with a second image
        let pngA2 = try makePNG(width: 120, height: 120, color: .systemOrange)
        try relaunched2.setImage(pngA2, for: topicA)
        guard case .image(let secondFile)? = relaunched2.icon(for: topicA) else {
            return XCTFail("Expected second stored image icon for topic A")
        }
        XCTAssertEqual(try storedFiles().map(\.lastPathComponent), [secondFile])

        // Remove returns to default and cleans disk
        relaunched2.removeIcon(for: topicA)
        XCTAssertNil(relaunched2.icon(for: topicA))
        XCTAssertNil(relaunched2.image(for: topicA))
        XCTAssertTrue(try storedFiles().isEmpty)

        let relaunched3 = TopicIconStore(defaults: defaults, directory: root)
        XCTAssertNil(relaunched3.icon(for: topicA))
    }

    func testUnsubscribeRemovesCustomTopicIconAndStoredFile() throws {
        let store = Store.shared
        let topicName = "icon-unsub-\(UUID().uuidString.prefix(8))"
        let sub = store.saveSubscription(baseUrl: "https://topic-icon.invalid", topic: topicName)
        addTeardownBlock {
            if let existing = store.getSubscription(baseUrl: "https://topic-icon.invalid", topic: topicName) {
                store.delete(subscription: existing)
            }
        }
        let identity = sub.objectID.uriRepresentation().absoluteString
        try iconStore.setImage(try makePNG(width: 128, height: 128), for: identity)
        XCTAssertNotNil(iconStore.icon(for: identity))
        XCTAssertEqual(try storedFiles().count, 1)

        XCTAssertTrue(store.delete(subscription: sub, iconStore: iconStore))
        XCTAssertNil(iconStore.icon(for: identity), "Unsubscribe must clear the topic's custom icon")
        XCTAssertTrue(try storedFiles().isEmpty, "Unsubscribe must delete the topic icon file from disk")
    }

    // MARK: - Metadata stripping, downscaling, GIF first frame

    func testStoredImageStripsGPSMetadataDownscalesAndHandlesGIFFirstFrame() throws {
        // 1. GPS + EXIF stripping
        let jpegWithGPS = try makeJPEGWithGPS(width: 600, height: 400)
        let inputSource = try XCTUnwrap(CGImageSourceCreateWithData(jpegWithGPS as CFData, nil))
        let inputProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(inputSource, 0, nil) as? [CFString: Any])
        XCTAssertNotNil(inputProps[kCGImagePropertyGPSDictionary], "Precondition: input JPEG must carry GPS metadata")

        let topicGPS = "x-coredata://store/Subscription/gps"
        try iconStore.setImage(jpegWithGPS, for: topicGPS)
        let storedBytes = try XCTUnwrap(iconStore.imageData(for: topicGPS))
        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(storedBytes as CFData, nil))
        let outProps = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(outSource, 0, nil) as? [CFString: Any])
        XCTAssertNil(outProps[kCGImagePropertyGPSDictionary], "Stored topic icon must never contain GPS metadata")
        let outExif = outProps[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertNil(outExif?[kCGImagePropertyExifUserComment], "Stored topic icon must strip source EXIF user metadata")
        let width = try XCTUnwrap(outProps[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(outProps[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertLessThanOrEqual(max(width, height), TopicIconStore.maxPixelSize)
        XCTAssertGreaterThan(width, 0)
        XCTAssertGreaterThan(height, 0)

        // 2. Small image is not upscaled
        let topicSmall = "x-coredata://store/Subscription/small"
        try iconStore.setImage(try makePNG(width: 64, height: 48), for: topicSmall)
        let smallImg = try XCTUnwrap(iconStore.image(for: topicSmall)?.cgImage)
        XCTAssertEqual(smallImg.width, 64)
        XCTAssertEqual(smallImg.height, 48)

        // 3. Animated GIF stored as single first frame
        let topicGIF = "x-coredata://store/Subscription/gif"
        let gifData = try makeAnimatedGIF(width: 80, height: 80)
        let gifIn = try XCTUnwrap(CGImageSourceCreateWithData(gifData as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(gifIn), 2, "Precondition: input GIF has 2 frames")
        try iconStore.setImage(gifData, for: topicGIF)
        let storedGIFBytes = try XCTUnwrap(iconStore.imageData(for: topicGIF))
        let gifOut = try XCTUnwrap(CGImageSourceCreateWithData(storedGIFBytes as CFData, nil))
        XCTAssertEqual(CGImageSourceGetCount(gifOut), 1, "GIF icon should be stored as its first frame")

        // 4. Non-image bytes rejected
        XCTAssertThrowsError(try iconStore.setImage(Data("<html>not an image</html>".utf8), for: "x-coredata://store/Subscription/bad")) { error in
            XCTAssertEqual(error as? TopicIconError, .unsupportedImage)
        }
    }

    // MARK: - URL fetch validation & zero display-time re-fetch

    func testURLFetchRefusesNonHTTPNonImageOversizeAndNeverRefetchesAtDisplayTime() async throws {
        final class StubIconProtocol: URLProtocol, @unchecked Sendable {
            private static let lock = NSLock()
            private static var counts: [String: Int] = [:]
            private static var validPNG: Data = Data()
            private static var oversizeBytes: Int = 2048

            static func reset(validPNG: Data, oversizeBytes: Int) {
                lock.lock()
                counts = [:]
                self.validPNG = validPNG
                self.oversizeBytes = oversizeBytes
                lock.unlock()
            }

            static func requestCount(for urlString: String? = nil) -> Int {
                lock.lock(); defer { lock.unlock() }
                if let urlString { return counts[urlString] ?? 0 }
                return counts.values.reduce(0, +)
            }

            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

            override func startLoading() {
                guard let url = request.url, let client else { return }
                Self.lock.lock()
                Self.counts[url.absoluteString, default: 0] += 1
                let png = Self.validPNG
                let oversize = Self.oversizeBytes
                Self.lock.unlock()

                switch url.path {
                case "/ha.png":
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "image/png", "Content-Length": "\(png.count)"]
                    )!
                    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client.urlProtocol(self, didLoad: png)
                    client.urlProtocolDidFinishLoading(self)

                case "/not-image.html":
                    let html = Data("<html><body>Hello</body></html>".utf8)
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "text/html", "Content-Length": "\(html.count)"]
                    )!
                    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client.urlProtocol(self, didLoad: html)
                    client.urlProtocolDidFinishLoading(self)

                case "/oversize-header.png":
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "image/png", "Content-Length": "\(oversize + 100)"]
                    )!
                    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client.urlProtocolDidFinishLoading(self)

                case "/oversize-stream.png":
                    let response = HTTPURLResponse(
                        url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Type": "image/png"]
                    )!
                    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client.urlProtocol(self, didLoad: Data(repeating: 0x89, count: oversize + 64))
                    client.urlProtocolDidFinishLoading(self)

                default:
                    let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
                    client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client.urlProtocolDidFinishLoading(self)
                }
            }

            override func stopLoading() {}
        }

        let validPNG = try makePNG(width: 96, height: 96, color: .systemCyan)
        let cap = max(validPNG.count + 256, 2048)
        StubIconProtocol.reset(validPNG: validPNG, oversizeBytes: cap)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubIconProtocol.self]
        let topic = "x-coredata://store/Subscription/url-test"

        // 1. Non-http(s) schemes refused before any network request
        for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:image/png;base64,AAAA", "ftp://icons.example/ha.png", "", "https://"] {
            do {
                _ = try await TopicIconFetcher.fetchAndSave(from: bad, for: topic, store: iconStore, configuration: config, maxBytes: cap)
                XCTFail("Expected invalidURL for \(bad)")
            } catch let error as TopicIconError {
                XCTAssertEqual(error, .invalidURL, "Unexpected error for \(bad)")
            }
        }
        XCTAssertEqual(StubIconProtocol.requestCount(), 0, "Non-http(s) schemes must never trigger network requests")

        // 2. Non-image response rejected
        do {
            _ = try await TopicIconFetcher.fetchAndSave(
                from: "https://icons.example/not-image.html",
                for: topic, store: iconStore, configuration: config, maxBytes: cap
            )
            XCTFail("Expected unsupportedImage for HTML response")
        } catch let error as TopicIconError {
            XCTAssertEqual(error, .unsupportedImage)
        }
        XCTAssertNil(iconStore.icon(for: topic))

        // 3. Oversize header & oversize stream rejected
        for path in ["/oversize-header.png", "/oversize-stream.png"] {
            do {
                _ = try await TopicIconFetcher.fetchAndSave(
                    from: "https://icons.example\(path)",
                    for: topic, store: iconStore, configuration: config, maxBytes: cap
                )
                XCTFail("Expected downloadFailedOrTooLarge for \(path)")
            } catch let error as TopicIconError {
                XCTAssertEqual(error, .downloadFailedOrTooLarge)
            }
            XCTAssertNil(iconStore.icon(for: topic))
        }

        // 4. Valid image downloads ONCE and never re-fetches at display time or after relaunch
        let validURL = "https://icons.example/ha.png"
        _ = try await TopicIconFetcher.fetchAndSave(
            from: validURL, for: topic, store: iconStore, configuration: config, maxBytes: cap
        )
        XCTAssertEqual(StubIconProtocol.requestCount(for: validURL), 1)
        XCTAssertNotNil(iconStore.image(for: topic))

        // Repeated display-time reads + fresh store simulating relaunch must make zero extra requests
        for _ in 0..<5 {
            XCTAssertNotNil(iconStore.icon(for: topic))
            XCTAssertNotNil(iconStore.image(for: topic))
        }
        let relaunched = TopicIconStore(defaults: defaults, directory: root)
        XCTAssertNotNil(relaunched.icon(for: topic))
        XCTAssertNotNil(relaunched.image(for: topic))
        XCTAssertEqual(StubIconProtocol.requestCount(for: validURL), 1, "Display time and relaunch must never re-fetch the URL")
    }

    // MARK: - Precedence rules

    func testPrecedenceBetweenSenderXIconChosenTopicIconAndMonogram() throws {
        let senderIcon = try XCTUnwrap(URL(string: "https://ntf-ai.app/file/agent.png"))
        let chosen = TopicIcon.emoji("🏠")

        // Topics list row (topic-level): chosen icon wins over latest message's X-Icon and monogram
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .topicRow, customIcon: chosen, messageIconURL: senderIcon),
            .customIcon(chosen)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .topicRow, customIcon: chosen, messageIconURL: nil),
            .customIcon(chosen)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .topicRow, customIcon: nil, messageIconURL: senderIcon),
            .remoteIcon(senderIcon)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .topicRow, customIcon: nil, messageIconURL: nil),
            .monogram
        )

        // Inbox / Activity / Search card (message-level, non-agent): message X-Icon wins, else chosen icon, else monogram
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .messageCard, customIcon: chosen, messageIconURL: senderIcon),
            .remoteIcon(senderIcon)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .messageCard, customIcon: chosen, messageIconURL: nil),
            .customIcon(chosen)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .messageCard, customIcon: nil, messageIconURL: senderIcon),
            .remoteIcon(senderIcon)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .messageCard, customIcon: nil, messageIconURL: nil),
            .monogram
        )

        // Agent message (@name): agent's loaded X-Icon wins, else chosen topic icon, else agent monogram
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .agentMessage, customIcon: chosen, messageIconURL: senderIcon, agentImageLoaded: true),
            .agentImage
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .agentMessage, customIcon: chosen, messageIconURL: nil, agentImageLoaded: false),
            .customIcon(chosen)
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .agentMessage, customIcon: nil, messageIconURL: senderIcon, agentImageLoaded: true),
            .agentImage
        )
        XCTAssertEqual(
            TopicAvatarResolver.resolve(surface: .agentMessage, customIcon: nil, messageIconURL: nil, agentImageLoaded: false),
            .monogram
        )
    }

    // MARK: - Emoji validation

    func testEmojiValidationAcceptsSingleEmojiAndRejectsPlainText() {
        XCTAssertEqual(TopicIcon.normalizedEmoji("🏠"), "🏠")
        XCTAssertEqual(TopicIcon.normalizedEmoji("  🤖 \n"), "🤖")
        XCTAssertEqual(TopicIcon.normalizedEmoji("🇺🇸"), "🇺🇸")
        XCTAssertEqual(TopicIcon.normalizedEmoji("👨‍💻"), "👨‍💻")
        XCTAssertEqual(TopicIcon.normalizedEmoji("1️⃣"), "1️⃣")
        XCTAssertEqual(TopicIcon.normalizedEmoji("⚙️"), "⚙️")

        XCTAssertNil(TopicIcon.normalizedEmoji(""))
        XCTAssertNil(TopicIcon.normalizedEmoji("   "))
        XCTAssertNil(TopicIcon.normalizedEmoji("A"))
        XCTAssertNil(TopicIcon.normalizedEmoji("1"))
        XCTAssertNil(TopicIcon.normalizedEmoji("#"))
        XCTAssertNil(TopicIcon.normalizedEmoji("hello"))
        XCTAssertNil(TopicIcon.normalizedEmoji("🏠🤖"))
    }

    func testPathTraversalAndMissingFileFallBackSafelyToNil() throws {
        let topic = "x-coredata://store/Subscription/corrupt"
        try iconStore.setImage(try makePNG(width: 64, height: 64), for: topic)
        guard case .image(let fileName)? = iconStore.icon(for: topic) else {
            return XCTFail("Expected stored image")
        }
        // Delete file out from under defaults -> gracefully returns nil
        try FileManager.default.removeItem(at: root.appendingPathComponent(fileName))
        XCTAssertNil(iconStore.icon(for: topic))
        XCTAssertNil(iconStore.image(for: topic))

        // Corrupt path traversal entry in defaults -> rejected
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("topicIcon.v1.") {
            defaults.set("image:../outside.png", forKey: key)
        }
        XCTAssertNil(iconStore.icon(for: topic))
        XCTAssertNil(iconStore.image(for: topic))
    }

    // MARK: - Live simulator rendering across Light, Dark, Dynamic Type AX5, and RTL

    private func makeSyntheticHomeLogoPNG() throws -> Data {
        let size = CGSize(width: 256, height: 256)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            // Home-automation blue background
            UIColor(red: 0.09, green: 0.67, blue: 0.96, alpha: 1.0).setFill()
            cg.fill(CGRect(origin: .zero, size: size))
            // Crisp white house silhouette
            UIColor.white.setFill()
            let roof = UIBezierPath()
            roof.move(to: CGPoint(x: 128, y: 52))
            roof.addLine(to: CGPoint(x: 204, y: 124))
            roof.addLine(to: CGPoint(x: 184, y: 124))
            roof.addLine(to: CGPoint(x: 184, y: 196))
            roof.addLine(to: CGPoint(x: 72, y: 196))
            roof.addLine(to: CGPoint(x: 72, y: 124))
            roof.addLine(to: CGPoint(x: 52, y: 124))
            roof.close()
            roof.fill()
            // Door cutout
            UIColor(red: 0.09, green: 0.67, blue: 0.96, alpha: 1.0).setFill()
            UIBezierPath(roundedRect: CGRect(x: 112, y: 142, width: 32, height: 54), cornerRadius: 6).fill()
        }
        return try XCTUnwrap(image.pngData())
    }

    @MainActor
    func testRenderTopicIconSurfacesLightDarkDynamicTypeAndRTL() throws {
        let store = Store.shared
        let delegate = AppDelegate()
        let sharedIcons = TopicIconStore.shared
        let base = "https://topic-icon-ui.invalid"
        let now = Int64(Date().timeIntervalSince1970)

        let haSub = store.saveSubscription(baseUrl: base, topic: "home-assistant")
        store.updateSubscription(subscription: haSub, displayName: "Home Assistant")
        let deploySub = store.saveSubscription(baseUrl: base, topic: "deploys")
        store.updateSubscription(subscription: deploySub, displayName: "Deploy Agent")
        let alertsSub = store.saveSubscription(baseUrl: base, topic: "server-alerts")
        store.updateSubscription(subscription: alertsSub, displayName: "Server Alerts")

        addTeardownBlock {
            sharedIcons.removeIcon(for: haSub)
            sharedIcons.removeIcon(for: deploySub)
            sharedIcons.removeIcon(for: alertsSub)
            for topic in ["home-assistant", "deploys", "server-alerts"] {
                if let sub = store.getSubscription(baseUrl: base, topic: topic) {
                    store.delete(subscription: sub)
                }
            }
        }

        try sharedIcons.setImage(try makeSyntheticHomeLogoPNG(), for: haSub)
        try sharedIcons.setEmoji("🚀", for: deploySub)

        store.save(notificationsFromMessages: [
            Message(id: "ti-ha-1", time: now - 120, event: "message", topic: "home-assistant",
                    message: "Front door locked automatically after 10 minutes.", title: "Front door locked", priority: 3),
            Message(id: "ti-ha-2", time: now - 30, event: "message", topic: "home-assistant",
                    message: "Living room humidity reached 62%. Dehumidifier started.", title: "Climate update", priority: 4)
        ], withSubscription: haSub)
        store.save(notificationsFromMessages: [
            Message(id: "ti-dep-1", time: now - 60, event: "message", topic: "deploys",
                    message: "Build 1.36.0 passed all checks on main and is ready to review.", title: "Build green",
                    priority: 3, tags: ["agent", "@Codex"])
        ], withSubscription: deploySub)
        store.save(notificationsFromMessages: [
            Message(id: "ti-srv-1", time: now - 180, event: "message", topic: "server-alerts",
                    message: "Nightly backup finished in 42 seconds (1.4 GB).", title: "Backup complete", priority: 3)
        ], withSubscription: alertsSub)

        let captureEnabled = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == nil
        let deviceTag = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let bounds = scene?.screen.bounds ?? CGRect(
            x: 0, y: 0,
            width: UIDevice.current.userInterfaceIdiom == .pad ? 834 : 393,
            height: UIDevice.current.userInterfaceIdiom == .pad ? 1194 : 852
        )

        func hostAndCapture<V: View>(
            _ rootView: V,
            name: String,
            style: UIUserInterfaceStyle,
            sizeCategory: ContentSizeCategory = .large,
            direction: LayoutDirection = .leftToRight
        ) {
            let wrapped = rootView
                .environment(\.managedObjectContext, store.context)
                .environmentObject(store)
                .environmentObject(delegate)
                .environment(\.sizeCategory, sizeCategory)
                .environment(\.layoutDirection, direction)
            let host = UIHostingController(rootView: wrapped)
            host.overrideUserInterfaceStyle = style

            let win: UIWindow
            if let scene {
                win = UIWindow(windowScene: scene)
                win.frame = bounds
            } else {
                win = UIWindow(frame: bounds)
            }
            win.windowLevel = .alert + 1
            win.overrideUserInterfaceStyle = style
            win.rootViewController = host
            win.makeKeyAndVisible()
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))

            XCTAssertGreaterThan(host.view.bounds.width, 0, "\(name) width")
            XCTAssertGreaterThan(host.view.bounds.height, 0, "\(name) height")

            if captureEnabled {
                let renderer = UIGraphicsImageRenderer(bounds: win.bounds)
                let image = renderer.image { _ in
                    win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
                }
                if let jpeg = image.jpegData(compressionQuality: 0.72) {
                    let attachment = XCTAttachment(data: jpeg, uniformTypeIdentifier: UTType.jpeg.identifier)
                    attachment.name = "\(deviceTag)-\(name).jpg"
                    attachment.lifetime = .keepAlways
                    add(attachment)
                }
            }

            win.isHidden = true
            win.rootViewController = nil
        }

        for (suffix, style) in [("light", UIUserInterfaceStyle.light), ("dark", UIUserInterfaceStyle.dark)] {
            hostAndCapture(SubscriptionListView(), name: "topics-\(suffix)", style: style)
            hostAndCapture(TopicIconPickerView(subscription: haSub), name: "picker-\(suffix)", style: style)
            hostAndCapture(
                NavigationView { NotificationListView(subscription: haSub) }.navigationViewStyle(StackNavigationViewStyle()),
                name: "topic-header-\(suffix)", style: style
            )
            hostAndCapture(InboxView(), name: "inbox-\(suffix)", style: style)
        }

        // Dynamic Type AX5 + RTL coverage
        hostAndCapture(SubscriptionListView(), name: "topics-ax5-light", style: .light, sizeCategory: .accessibilityExtraExtraExtraLarge)
        hostAndCapture(SubscriptionListView(), name: "topics-rtl-light", style: .light, direction: .rightToLeft)
        hostAndCapture(
            NavigationView { NotificationListView(subscription: haSub) }.navigationViewStyle(StackNavigationViewStyle()),
            name: "topic-header-rtl-light", style: .light, direction: .rightToLeft
        )
    }
}
