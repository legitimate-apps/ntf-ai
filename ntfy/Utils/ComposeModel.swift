// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import Combine
import ImageIO
import UniformTypeIdentifiers
#if !SHARE_EXTENSION
import UIKit
#endif

/// The topic remains fixed while composing. No new subscription or credential is created.
@MainActor
final class ComposeModel: ObservableObject {
    @Published var message = ""
    @Published var title = ""
    @Published var tags = ""
    @Published var priority = 3
    @Published var clickURL = ""
    @Published var attachmentURL = ""
    @Published var delay = ""
    @Published var markdown = false
    nonisolated static let maxFiles = 10
    @Published private(set) var files: [URL] = []
    @Published private(set) var sent = 0
    @Published private(set) var preparing = false
    @Published private(set) var warning = ""
    var fileURL: URL? { files.first }
    var fileName: String { fileURL?.lastPathComponent ?? "" }
    var sendingLabel: String {
        let total = sent + files.count
        return total > 1 ? String(localized: "Sending \(sent + 1) of \(total)…") : String(localized: "Sending…")
    }
    @Published var attachmentLimit: Int64?
    @Published var loadingLimits = false
    @Published var busy = false
    @Published var error = ""
    private var lastAttempt = ""
    private var closed = false
    private var limitGeneration = UUID()

    var options: PublishOptions {
        PublishOptions(clickURL: clickURL.trimmingCharacters(in: .whitespacesAndNewlines),
            attachmentURL: attachmentURL.trimmingCharacters(in: .whitespacesAndNewlines),
            filename: fileName, delay: delay.trimmingCharacters(in: .whitespacesAndNewlines),
            markdown: markdown, fileURL: fileURL, attachmentLimit: attachmentLimit)
    }
    var canSend: Bool { !closed && !preparing && !busy && (!message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || options.hasAttachment) }
    var dirty: Bool { !message.isEmpty || !title.isEmpty || !tags.isEmpty || !clickURL.isEmpty || options.hasAttachment || !delay.isEmpty || markdown || priority != 3 }

    /// What the server said about attachments.
    enum AttachmentAnswer: Equatable {
        case limit(Int64), refused, unreachable

        init(reached: Bool, limit: Int64?) {
            self = !reached ? .unreachable : limit.map { .limit($0) } ?? .refused
        }

        /// Why a file can't be attached; nil when it can.
        var problem: String? {
            switch self {
            case .limit(let size) where size > 0: return nil
            case .limit: return String(localized: "Your storage on this server is full, so you can't attach a file right now.")
            case .refused: return String(localized: "This server doesn't accept attachments.")
            case .unreachable: return String(localized: "Can't reach the server to attach a file. Try again.")
            }
        }
    }

    /// Runs `ready` once the server's size limit is known and a file can go; otherwise says why not. It asks when
    /// someone first reaches for a photo or file, so opening the sheet makes no request.
    func prepareAttachment(baseURL: String, user: ServerCredential?, ready: @escaping () -> Void) {
        guard !loadingLimits else { return }
        error = ""
        if let attachmentLimit, attachmentLimit > 0 { return ready() }
        loadLimits(baseURL: baseURL, user: user) { answer in
            if let problem = answer.problem { self.error = problem } else { ready() }
        }
    }

    func loadLimits(baseURL: String, user: ServerCredential?, completion: ((AttachmentAnswer) -> Void)? = nil) {
        guard let url = URL(string: normalizeBaseUrl(baseURL) + "/v1/account") else { return }
        let generation = UUID()
        limitGeneration = generation
        attachmentLimit = nil
        loadingLimits = true
        let api = ApiService.shared
        let request = api.newRequest(url: url, baseUrl: baseURL, user: user)
        api.runOneShot(request, timeout: 10, baseUrl: baseURL) { data, response, networkError in
            DispatchQueue.main.async {
                guard self.limitGeneration == generation, !self.closed else { return }
                self.loadingLimits = false
                let reached = networkError == nil && (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } == true
                self.attachmentLimit = reached ? data.flatMap(PublishOptions.attachmentLimit) : nil
                completion?(AttachmentAnswer(reached: reached, limit: self.attachmentLimit))
            }
        }
    }

    /// Copy provider-owned files before their security scope or load callback expires.
    nonisolated static func stage(_ source: URL, limit: Int64) throws -> URL {
        let size = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard size.isRegularFile == true, let count = size.fileSize, count > 0, Int64(count) <= limit else {
            throw ApiService.PublishError.attachmentTooLarge
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("compose-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        do { try FileManager.default.copyItem(at: source, to: destination) }
        catch { try? FileManager.default.removeItem(at: folder); throw error }
        return destination
    }

    /// A photo (picked or shared) is staged like any file, then sent in a format every reader
    /// handles; see `OutgoingImage`. The limit applies to what is actually sent.
    nonisolated static func stageImage(_ source: URL, limit: Int64, batch: Bool = false) throws -> URL {
        let staged = try stage(source, limit: Int64.max)
        let prepared = autoreleasepool { OutgoingImage.prepare(staged, batch: batch) }
        let size = (try? prepared.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0, size <= limit else {
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            throw ApiService.PublishError.attachmentTooLarge
        }
        return prepared
    }

    /// A file from the paperclip goes as picked, except that an image loses its location
    /// (`OutgoingImage.withoutLocation`). The limit applies to what is actually sent.
    nonisolated static func stageFile(_ source: URL, limit: Int64) throws -> URL {
        let staged = try stage(source, limit: limit)
        let prepared = autoreleasepool { OutgoingImage.withoutLocation(staged) }
        let size = (try? prepared.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard size > 0, size <= limit else {
            try? FileManager.default.removeItem(at: staged.deletingLastPathComponent())
            throw ApiService.PublishError.attachmentTooLarge
        }
        return prepared
    }

    func selectFiles(_ result: Result<[URL], Error>) {
        error = ""
        warning = ""
        guard case .success(let urls) = result else {
            error = ApiService.PublishError.attachmentUnreadable.userMessage
            return
        }
        guard urls.count <= Self.maxFiles else {
            error = String(localized: "Choose up to 10 files.")
            return
        }
        preparing = true
        Task { accept(await ShareItemLoader.documents(urls)) }
    }

    func selectPhotos(_ providers: [NSItemProvider]) {
        guard !providers.isEmpty else { return }
        error = ""
        warning = ""
        preparing = true
        Task {
            do { accept(try await ShareItemLoader.load(providers)) }
            catch {
                preparing = false
                self.error = ApiService.PublishError.attachmentUnreadable.userMessage
            }
        }
    }

    func accept(_ content: ShareItemLoader.Content) {
        preparing = false
        for file in content.files { acceptFile(file) }
        warning = content.unreadable == 0 ? "" : String(localized: "Couldn’t open: \(content.unreadable)")
    }

    func acceptFile(_ url: URL) {
        guard !closed, files.count < Self.maxFiles else {
            Self.deleteCopy(url)
            return
        }
        files.append(url)
        attachmentURL = ""
        error = ""
    }

    private static func deleteCopy(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func close() {
        closed = true
        for file in files { Self.deleteCopy(file) }
        files.removeAll()
    }

    func removeFile(_ url: URL) {
        guard !busy, let index = files.firstIndex(of: url) else { return }
        Self.deleteCopy(files.remove(at: index))
        error = ""
        if files.isEmpty {
            if sent > 0 {
                // After abandoning the rest, a new message starts at normal priority, now.
                sent = 0
                priority = 3
                delay = ""
            }
            warning = ""
        }
    }

    struct Post {
        let message: String
        let title: String
        let priority: Int
        let tags: String
        let options: PublishOptions
    }
    typealias Publish = (Post, @escaping (Result<Void, TopicPublisher.Failure>) -> Void) -> Void

    func send(subscription: Subscription, store: Store, completion: @escaping () -> Void) {
        send(to: subscription, publish: { post, done in
            TopicPublisher.send(subscription: subscription, store: store, message: post.message,
                                title: post.title, priority: post.priority, tags: post.tags,
                                options: post.options, completion: done)
        }, completion: completion)
    }

    func send(to subscription: Subscription, publish: @escaping Publish,
              activity: SendActivity = SendActivity(), completion: @escaping () -> Void) {
        guard canSend else { return }
        busy = true
        activity.start()
        error = ""
        sendNext(to: subscription, publish: publish, activity: activity, completion: completion)
    }

    private var sentCount: String {
        String(localized: "Sent \(sent) of \(sent + files.count).")
    }

    private func sendNext(to subscription: Subscription, publish: @escaping Publish,
                          activity: SendActivity, completion: @escaping () -> Void) {
        guard !activity.ended else {
            busy = false
            error = sentCount
            return
        }
        let baseURL = subscription.baseUrl ?? ""
        let fingerprint = "\(subscription.urlString())|\(message)|\(title)|\(tags)|\(priority)|\(clickURL)|\(attachmentURL)|\(delay)|\(markdown)|\(fileURL?.absoluteString ?? "")"
        if !lastAttempt.isEmpty && fingerprint != lastAttempt {
            ServerCooldown.shared.requestChanged(server: baseURL, kind: .publish)
        }
        lastAttempt = fingerprint
        let post = Post(message: message, title: title, priority: priority, tags: tags, options: options)
        publish(post) { result in
            switch result {
            case .success:
                if !self.files.isEmpty { Self.deleteCopy(self.files.removeFirst()) }
                guard !self.files.isEmpty else {
                    activity.end()
                    self.busy = false
                    completion()
                    return
                }
                // Advance only on acknowledgment. A retry starts here too, with the original
                // delay but none of the caption or alert settings of the first message.
                self.sent += 1
                self.title = ""
                self.message = ""
                self.tags = ""
                self.markdown = false
                self.clickURL = ""
                self.priority = min(self.priority, 2)
                self.sendNext(to: subscription, publish: publish, activity: activity, completion: completion)
            case .failure(let failure):
                activity.end()
                self.busy = false
                self.error = self.files.isEmpty ? failure.message : "\(self.sentCount) \(self.fileName)\n\(failure.message)"
            }
        }
    }
}

#if SHARE_EXTENSION
/// One assertion per Send. Foundation can call back
/// concurrently on expiry, even before its worker starts waiting for the last reply.
final class SendActivity: @unchecked Sendable {
    private let condition = NSCondition()
    private var granted = false
    private var finished = false

    var ended: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finished
    }

    func start() {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Send message") { expired in
            self.condition.lock()
            defer { self.condition.unlock() }
            if expired {
                // Refused from the start is not running out: the batch goes on, as it would without this.
                guard self.granted else { return }
                self.finished = true
                self.condition.broadcast()
                return
            }
            // Only Foundation's background worker waits. The publisher stays on the main actor.
            self.granted = true
            while !self.finished { self.condition.wait() }
        }
    }

    func end() {
        condition.lock()
        finished = true
        condition.broadcast()
        condition.unlock()
    }
}

#else
/// The app can acquire time synchronously, before a quick switch to Home.
@MainActor
final class SendActivity {
    private var task = UIBackgroundTaskIdentifier.invalid
    private(set) var ended = false

    nonisolated init() {}

    func start() {
        task = UIApplication.shared.beginBackgroundTask(withName: "Send message") { [weak self] in
            self?.end()
        }
    }

    func end() {
        ended = true
        guard task != .invalid else { return }
        let id = task
        task = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }
}
#endif

/// What a photo the person sends goes out as (1.32). The reader is often an AI agent, and agents
/// read PNG, JPEG, GIF and WebP but not HEIC, the iPhone camera's format; other ntfy clients differ
/// too. Those four formats go unchanged, so a screenshot keeps every pixel. Anything else that
/// decodes as an image becomes a JPEG, at most `maxPixelSize` on its longest side, oriented as
/// shown in Photos. Re-encoding also drops the camera's metadata, location included. A photo that
/// goes unchanged loses only its location; its pixels and the rest of its metadata stay as they were.
enum OutgoingImage {
    static let maxPixelSize = 4096
    static let jpegQuality = 0.85
    private static let unchanged: [UTType] = [.png, .jpeg, .gif, .webP]

    /// The file to send: `staged` itself, or a JPEG written in its place (`staged` is then removed).
    /// A JPEG goes as it is unless it is stored sideways (an iPhone set to "Most Compatible" writes
    /// portrait photos that way): a reader that ignores the orientation tag would see it turned.
    /// Anything that fails to convert is sent as it was.
    static func prepare(_ staged: URL, batch: Bool = false) -> URL {
        guard let source = CGImageSourceCreateWithURL(staged as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return staged }
        if unchanged.contains(where: { type.conforms(to: $0) }) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let orientation = (properties?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            if !(type.conforms(to: .jpeg) && orientation != 1) {
                // Nobody expects their home coordinates to ride along to a server and an agent.
                guard properties?[kCGImagePropertyGPSDictionary] != nil else { return staged }
                if removeLocation(staged, source: source, type: type) { return staged }
                // A format ImageIO can't rewrite in place goes as a JPEG, which carries no location.
            }
        }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        // A single full-resolution HEIC decode can exhaust the share extension. Ask the
        // codec to subsample while decoding, before ImageIO applies orientation and scale.
        if batch, type.conforms(to: .heif) || type.conforms(to: .heic) {
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let side = max(properties?[kCGImagePropertyPixelWidth] as? Int ?? 0,
                           properties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
            if side > 3000 {
                options[kCGImageSourceSubsampleFactor] = side > 6000 ? 4 : 2
                options[kCGImageSourceThumbnailMaxPixelSize] = 2048
            }
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return staged }
        let written = staged.deletingLastPathComponent().appendingPathComponent(".upright-\(UUID().uuidString).jpg")
        guard let output = CGImageDestinationCreateWithURL(written as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            return staged
        }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(output) else {
            try? FileManager.default.removeItem(at: written)
            return staged
        }
        let destination = staged.deletingPathExtension().appendingPathExtension("jpg")
        do {
            if destination.standardizedFileURL == staged.standardizedFileURL {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: written)
            } else {
                if FileManager.default.fileExists(atPath: destination.path) {
                    _ = try FileManager.default.replaceItemAt(destination, withItemAt: written)
                } else {
                    try FileManager.default.moveItem(at: written, to: destination)
                }
                try? FileManager.default.removeItem(at: staged)
            }
        } catch {
            try? FileManager.default.removeItem(at: written)
            return staged
        }
        return destination
    }

    /// A file attached with the paperclip (operator, 2026-11-25: "Strip paperclip images too"):
    /// anything that isn't an image with a location goes exactly as picked. An image with one loses
    /// only the location; a format ImageIO can't rewrite in place (HEIC, for one) goes as a JPEG,
    /// which carries none, so no image the person sends takes their location along.
    static func withoutLocation(_ staged: URL) -> URL {
        guard let source = CGImageSourceCreateWithURL(staged as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image),
              (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] != nil
        else { return staged }
        if removeLocation(staged, source: source, type: type) { return staged }
        return prepare(staged)
    }

    /// Rewrites `staged` in place without its GPS position, keeping the pixels exactly. A JPEG's
    /// image data is copied untouched with the rest of its metadata (`CopyImageSource` takes only
    /// its documented metadata options; a GPS key set to null is rejected). PNG and GIF frames are
    /// re-written from the source with GPS removed: both are lossless, so the pixels don't change.
    /// Work happens in a private folder that is always removed, so a failed write leaves nothing.
    private static func removeLocation(_ staged: URL, source: CGImageSource, type: UTType) -> Bool {
        guard let folder = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                         appropriateFor: staged, create: true) else { return false }
        defer { try? FileManager.default.removeItem(at: folder) }
        let written = folder.appendingPathComponent(staged.lastPathComponent)
        let count = CGImageSourceGetCount(source)
        guard count > 0,
              let output = CGImageDestinationCreateWithURL(written as CFURL, type.identifier as CFString, count, nil) else {
            return false
        }
        let copied: Bool
        if type.conforms(to: .jpeg), let metadata = CGImageSourceCopyMetadataAtIndex(source, 0, nil) {
            let options: [CFString: Any] = [kCGImageDestinationMetadata: metadata, kCGImageMetadataShouldExcludeGPS: true]
            copied = CGImageDestinationCopyImageSource(output, source, options as CFDictionary, nil)
        } else if type.conforms(to: .png) || type.conforms(to: .gif) {
            if let container = CGImageSourceCopyProperties(source, nil) { CGImageDestinationSetProperties(output, container) }
            for index in 0..<count {
                CGImageDestinationAddImageFromSource(output, source, index, [kCGImagePropertyGPSDictionary: kCFNull!] as CFDictionary)
            }
            copied = CGImageDestinationFinalize(output)
        } else {
            copied = false
        }
        guard copied,
              let check = CGImageSourceCreateWithURL(written as CFURL, nil),
              (CGImageSourceCopyPropertiesAtIndex(check, 0, nil) as? [CFString: Any])?[kCGImagePropertyGPSDictionary] == nil,
              (try? FileManager.default.replaceItemAt(staged, withItemAt: written)) != nil else { return false }
        return true
    }
}
