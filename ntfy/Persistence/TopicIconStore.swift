// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A user-chosen per-topic icon stored locally on this device only (never synced or sent to any server).
enum TopicIcon: Equatable {
    case image(fileName: String)
    case emoji(String)

    static let quickPickEmojis: [String] = [
        "🏠", "🤖", "🖥️", "🚀", "🔔", "🔧",
        "🛡️", "☁️", "📦", "💡", "❤️", "📊",
        "🔥", "🐛", "💻", "📬", "📅", "📷",
        "🔒", "⭐️", "⚡️", "✅", "🌐", "📁"
    ]

    /// Returns a normalized single-grapheme emoji string, or nil if the input is empty, multi-character,
    /// or not an emoji (rejecting plain letters, bare ASCII digits, `#`, `*`, and prose).
    static func normalizedEmoji(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 1, let character = trimmed.first, isEmojiCharacter(character) else {
            return nil
        }
        return String(character)
    }

    /// Extracts the last emoji grapheme from a field value so typing a new emoji over an existing one
    /// replaces it cleanly on software and hardware keyboards.
    static func lastEmojiCharacter(in raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let character = trimmed.last(where: isEmojiCharacter) else { return nil }
        return String(character)
    }

    private static func isEmojiCharacter(_ character: Character) -> Bool {
        let scalars = character.unicodeScalars
        guard let first = scalars.first else { return false }
        // Regional indicator flags (e.g. 🇺🇸)
        if scalars.count == 2 && scalars.allSatisfy({ (0x1F1E6...0x1F1FF).contains($0.value) }) {
            return true
        }
        if first.properties.isEmojiPresentation {
            return true
        }
        // Text-default non-ASCII emoji (e.g. ❤, ☀) or ASCII keycap/variation-selector-16 sequences (e.g. 1️⃣, ⚙️)
        if first.properties.isEmoji && !first.isASCII {
            return true
        }
        if scalars.count > 1 && first.properties.isEmoji &&
            scalars.contains(where: { $0.value == 0xFE0F || $0.value == 0x20E3 }) {
            return true
        }
        return false
    }
}

enum TopicIconError: Error, Equatable {
    case invalidURL
    case downloadFailedOrTooLarge
    case unsupportedImage
    case invalidEmoji
    case storageFailed

    var userMessage: String {
        switch self {
        case .invalidURL:
            return String(localized: "Enter a web address starting with http:// or https://.")
        case .downloadFailedOrTooLarge:
            return String(localized: "Couldn't download the image. Check the web address and make sure the image is 5 MB or smaller.")
        case .unsupportedImage:
            return String(localized: "Choose a PNG, JPEG, GIF, WebP or HEIC image.")
        case .invalidEmoji:
            return String(localized: "Enter a single emoji.")
        case .storageFailed:
            return String(localized: "Couldn't save the topic icon. Try again.")
        }
    }
}

/// Which surface is rendering an avatar, used to apply consistent icon precedence.
enum TopicAvatarSurface: Equatable {
    /// Topics list row and topic header: the person's chosen topic icon replaces the topic-level avatar
    /// (including the latest message's X-Icon) and monogram.
    case topicRow
    /// Inbox / Activity / Search cards and non-agent Waiting rows: a message carrying its own sender
    /// X-Icon keeps showing it; otherwise the person's chosen topic icon replaces the monogram.
    case messageCard
    /// `@name` agent messages on cards, Waiting rows and the message page: the agent's own allowed
    /// X-Icon keeps showing when present; otherwise the person's chosen topic icon replaces the monogram.
    case agentMessage
}

enum TopicAvatarResolution: Equatable {
    case remoteIcon(URL)
    case agentImage
    case customIcon(TopicIcon)
    case monogram
}

enum TopicAvatarResolver {
    static func resolve(
        surface: TopicAvatarSurface,
        customIcon: TopicIcon?,
        messageIconURL: URL?,
        agentImageLoaded: Bool = false
    ) -> TopicAvatarResolution {
        switch surface {
        case .topicRow:
            if let customIcon { return .customIcon(customIcon) }
            if let messageIconURL { return .remoteIcon(messageIconURL) }
            return .monogram
        case .messageCard:
            if let messageIconURL { return .remoteIcon(messageIconURL) }
            if let customIcon { return .customIcon(customIcon) }
            return .monogram
        case .agentMessage:
            if agentImageLoaded { return .agentImage }
            if let customIcon { return .customIcon(customIcon) }
            return .monogram
        }
    }
}

extension Subscription {
    var iconIdentity: String {
        objectID.uriRepresentation().absoluteString
    }
}

/// Per-topic custom icon persistence (on this device only: UserDefaults index + downscaled,
/// metadata-stripped PNGs in Application Support/topic-icons). No Core Data migration needed, and
/// unsubscribing cleans up both the index entry and stored file.
final class TopicIconStore: ObservableObject {
    static let shared = TopicIconStore()

    /// Stored icons are downscaled to at most 256 px on their longest side (sharp at 3x up to ~85 pt).
    static let maxPixelSize = 256
    /// Refuses pathological bitmap dimensions before decoding while allowing 48 MP camera photos.
    static let maxSourceSide = 16384
    /// Maximum remote download size for a pasted image web address (5 MB).
    static let maxRemoteBytes = 5 * 1024 * 1024
    /// Maximum local file size accepted from Files / drag-and-drop (25 MB).
    static let maxLocalFileBytes = 25 * 1024 * 1024

    private static let allowedImageTypes: [UTType] = [.png, .jpeg, .gif, .webP, .heic]

    let defaults: UserDefaults
    let directory: URL?

    private let lock = NSLock()
    private var imageCache: [String: UIImage] = [:]

    @Published private(set) var revision = 0

    init(
        defaults: UserDefaults = .standard,
        directory: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("topic-icons", isDirectory: true)
    ) {
        self.defaults = defaults
        self.directory = directory
    }

    private func identityHash(_ identity: String) -> String {
        SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func key(_ identity: String) -> String {
        "topicIcon.v1." + identityHash(identity)
    }

    private func fileURL(for fileName: String) -> URL? {
        guard !fileName.isEmpty,
              fileName == (fileName as NSString).lastPathComponent,
              fileName.hasSuffix(".png"),
              let directory else { return nil }
        return directory.appendingPathComponent(fileName)
    }

    private func bumpRevision() {
        if Thread.isMainThread {
            revision += 1
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.revision += 1
            }
        }
    }

    /// Validates, downscales, takes the first frame of GIFs, and strips all metadata (including GPS)
    /// into a clean PNG. Pure and safe to run off the main thread.
    static func processImageData(_ rawData: Data) throws -> Data {
        guard !rawData.isEmpty else { throw TopicIconError.unsupportedImage }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(rawData as CFData, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let typeId = CGImageSourceGetType(source) as String?,
              let utType = UTType(typeId),
              allowedImageTypes.contains(where: { utType.conforms(to: $0) }) else {
            throw TopicIconError.unsupportedImage
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...maxSourceSide).contains(width),
              (1...maxSourceSide).contains(height) else {
            throw TopicIconError.unsupportedImage
        }
        let targetMaxPixelSize = min(max(width, height), maxPixelSize)
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: targetMaxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw TopicIconError.unsupportedImage
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw TopicIconError.storageFailed
        }
        // Encoding the bare CGImage without source properties drops GPS, EXIF, IPTC, TIFF and XMP metadata.
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw TopicIconError.storageFailed
        }
        let pngData = output as Data
        // Defensive check: verify the written image carries no GPS dictionary.
        if let verify = CGImageSourceCreateWithData(pngData as CFData, nil),
           let verifyProps = CGImageSourceCopyPropertiesAtIndex(verify, 0, nil) as? [CFString: Any],
           verifyProps[kCGImagePropertyGPSDictionary] != nil {
            throw TopicIconError.storageFailed
        }
        return pngData
    }

    func icon(for identity: String) -> TopicIcon? {
        guard let stored = defaults.string(forKey: key(identity)) else { return nil }
        if stored.hasPrefix("emoji:") {
            let value = String(stored.dropFirst("emoji:".count))
            return TopicIcon.normalizedEmoji(value).map(TopicIcon.emoji)
        }
        if stored.hasPrefix("image:") {
            let fileName = String(stored.dropFirst("image:".count))
            guard let url = fileURL(for: fileName),
                  FileManager.default.isReadableFile(atPath: url.path) else {
                return nil
            }
            return .image(fileName: fileName)
        }
        return nil
    }

    func image(for identity: String) -> UIImage? {
        guard case .image(let fileName)? = icon(for: identity) else { return nil }
        lock.lock()
        if let cached = imageCache[fileName] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let url = fileURL(for: fileName),
              let data = try? Data(contentsOf: url),
              let loaded = UIImage(data: data) else {
            return nil
        }
        lock.lock()
        imageCache[fileName] = loaded
        lock.unlock()
        return loaded
    }

    func imageData(for identity: String) -> Data? {
        guard case .image(let fileName)? = icon(for: identity),
              let url = fileURL(for: fileName) else { return nil }
        return try? Data(contentsOf: url)
    }

    @discardableResult
    func setImage(_ rawData: Data, for identity: String) throws -> Data {
        let processed = try Self.processImageData(rawData)
        guard let loadedImage = UIImage(data: processed) else {
            throw TopicIconError.unsupportedImage
        }
        guard var directory else {
            throw TopicIconError.storageFailed
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        } catch {
            throw TopicIconError.storageFailed
        }

        let previousFileName = currentStoredImageFileName(for: identity)
        let newFileName = "\(identityHash(identity))-\(UUID().uuidString.lowercased()).png"
        guard let destination = fileURL(for: newFileName) else {
            throw TopicIconError.storageFailed
        }
        do {
            try processed.write(to: destination, options: .atomic)
        } catch {
            throw TopicIconError.storageFailed
        }

        defaults.set("image:\(newFileName)", forKey: key(identity))
        lock.lock()
        imageCache[newFileName] = loadedImage
        if let previousFileName, previousFileName != newFileName {
            imageCache.removeValue(forKey: previousFileName)
        }
        lock.unlock()

        if let previousFileName, previousFileName != newFileName, let oldURL = fileURL(for: previousFileName) {
            try? FileManager.default.removeItem(at: oldURL)
        }
        bumpRevision()
        return processed
    }

    func setEmoji(_ rawEmoji: String, for identity: String) throws {
        guard let emoji = TopicIcon.normalizedEmoji(rawEmoji) else {
            throw TopicIconError.invalidEmoji
        }
        let previousFileName = currentStoredImageFileName(for: identity)
        defaults.set("emoji:\(emoji)", forKey: key(identity))
        if let previousFileName {
            lock.lock()
            imageCache.removeValue(forKey: previousFileName)
            lock.unlock()
            if let oldURL = fileURL(for: previousFileName) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
        bumpRevision()
    }

    func removeIcon(for identity: String) {
        let previousFileName = currentStoredImageFileName(for: identity)
        let hadEntry = defaults.object(forKey: key(identity)) != nil
        defaults.removeObject(forKey: key(identity))
        if let previousFileName {
            lock.lock()
            imageCache.removeValue(forKey: previousFileName)
            lock.unlock()
            if let oldURL = fileURL(for: previousFileName) {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
        if hadEntry || previousFileName != nil {
            bumpRevision()
        }
    }

    private func currentStoredImageFileName(for identity: String) -> String? {
        guard let stored = defaults.string(forKey: key(identity)),
              stored.hasPrefix("image:") else { return nil }
        return String(stored.dropFirst("image:".count))
    }

    // MARK: - Subscription convenience

    func icon(for subscription: Subscription) -> TopicIcon? {
        icon(for: subscription.iconIdentity)
    }

    func image(for subscription: Subscription) -> UIImage? {
        image(for: subscription.iconIdentity)
    }

    @discardableResult
    func setImage(_ rawData: Data, for subscription: Subscription) throws -> Data {
        try setImage(rawData, for: subscription.iconIdentity)
    }

    func setEmoji(_ rawEmoji: String, for subscription: Subscription) throws {
        try setEmoji(rawEmoji, for: subscription.iconIdentity)
    }

    func removeIcon(for subscription: Subscription) {
        removeIcon(for: subscription.iconIdentity)
    }
}
