// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import UniformTypeIdentifiers

/// Copy and prepare one representation at a time while its provider URL is valid.
enum ShareItemLoader {
    struct Content {
        var message = ""
        var files: [URL] = []
        var unreadable = 0
        var fileURL: URL? { files.first }

        func hasEdits(title: String, message: String, files: [URL], sent: Int = 0) -> Bool {
            !title.isEmpty || message != (sent == 0 ? self.message : "") || !self.files.dropFirst(sent).elementsEqual(files)
        }
    }
    enum Failure: Error {
        case unsupported, unreadable
        var userMessage: String {
            switch self {
            case .unsupported: return String(localized: "Share a link, text or up to 10 photos or files.")
            case .unreadable: return String(localized: "The shared item could not be opened. Share it again from the original app.")
            }
        }
    }

    static func load(_ providers: [NSItemProvider], inExtension: Bool = false) async throws -> Content {
        guard !providers.isEmpty else { throw Failure.unsupported }
        let limitImageMemory = inExtension && providers.count > 1
        var content = Content()
        var lastFailure = Failure.unsupported
        for provider in providers {
            if Task.isCancelled { break }
            do {
                if let type = provider.registeredTypeIdentifiers.first(where: {
                    UTType($0)?.conforms(to: .image) == true
                }) {
                    guard content.files.count < ComposeModel.maxFiles else { throw Failure.unreadable }
                    let staged = try await file(provider, type: type, image: true, batch: limitImageMemory)
                    content.files.append(await named(staged, like: provider))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                    guard content.files.count < ComposeModel.maxFiles else { throw Failure.unreadable }
                    let url = try await fileURL(provider)
                    guard url.isFileURL else { throw Failure.unreadable }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    content.files.append(try ComposeModel.stageImage(url, limit: Int64.max, batch: limitImageMemory))
                } else if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
                    let url = try await url(provider, type: UTType.url.identifier)
                    guard PublishOptions.webURL(url.absoluteString) else { throw Failure.unsupported }
                    append(url.absoluteString, to: &content.message)
                } else if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
                    let value = try await item(provider, type: UTType.plainText.identifier)
                    let text = (value as? String) ?? (value as? NSAttributedString)?.string
                        ?? (value as? Data).flatMap { String(data: $0, encoding: .utf8) }
                        ?? (value as? URL).flatMap { $0.isFileURL ? try? String(contentsOf: $0, encoding: .utf8) : nil }
                    guard let text else { throw Failure.unreadable }
                    append(text, to: &content.message)
                } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) {
                    guard content.files.count < ComposeModel.maxFiles else { throw Failure.unreadable }
                    content.files.append(try await file(provider, type: type))
                } else {
                    // Hosts may include private metadata alongside a perfectly readable link.
                    continue
                }
            } catch {
                content.unreadable += 1
                lastFailure = error as? Failure ?? .unreadable
            }
        }
        guard !content.message.isEmpty || !content.files.isEmpty else { throw lastFailure }
        return content
    }

    /// The document picker hands us security-scoped URLs. Preserve the paperclip's original
    /// format policy and check the upload limit at publish time, including after a retry.
    static func documents(_ urls: [URL]) async -> Content {
        var content = Content()
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do { content.files.append(try ComposeModel.stageFile(url, limit: .max)) }
            catch { content.unreadable += 1 }
        }
        return content
    }

    private static func append(_ text: String, to message: inout String) {
        if !message.isEmpty { message += "\n" }
        message += text
    }
    /// Loads a `public.file-url` item via `loadItem` rather than `loadObject(ofClass: NSURL.self)`,
    /// which reconstructs a plain URL without the XPC security-scoped sandbox token on Files/iCloud shares.
    private static func fileURL(_ provider: NSItemProvider) async throws -> URL {
        let value = try await item(provider, type: UTType.fileURL.identifier)
        if let url = value as? URL { return url }
        if let data = value as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
        if let text = value as? String, let url = URL(string: text) { return url }
        throw Failure.unreadable
    }
    /// A Mac hands over a picture from the Finder as "JPEG image.jpeg"; its file address still has the real name. The
    /// staged copy keeps its own extension when that says something else (a HEIC is sent as JPEG).
    private static func named(_ staged: URL, like provider: NSItemProvider) async -> URL {
        guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier),
              let original = try? await fileURL(provider), original.isFileURL else { return staged }
        let stem = original.deletingPathExtension().lastPathComponent
        let sameKind = UTType(filenameExtension: original.pathExtension) == UTType(filenameExtension: staged.pathExtension)
        let name = sameKind ? original.lastPathComponent : stem + "." + staged.pathExtension
        guard !stem.isEmpty, name != staged.lastPathComponent else { return staged }
        let target = staged.deletingLastPathComponent().appendingPathComponent(name)
        do { try FileManager.default.moveItem(at: staged, to: target); return target } catch { return staged }
    }
    private static func url(_ provider: NSItemProvider, type: String) async throws -> URL {
        if provider.canLoadObject(ofClass: NSURL.self) {
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadObject(ofClass: NSURL.self) { value, error in
                    if let url = value as? URL { continuation.resume(returning: url) }
                    else { continuation.resume(throwing: error ?? Failure.unreadable) }
                }
            }
        }
        let value = try await item(provider, type: type)
        if let url = value as? URL { return url }
        if let text = value as? String, let url = URL(string: text) { return url }
        if let data = value as? Data, let url = URL(dataRepresentation: data, relativeTo: nil) { return url }
        throw Failure.unreadable
    }
    private static func item(_ provider: NSItemProvider, type: String) async throws -> NSSecureCoding {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: type, options: nil) { value, error in
                if let value { continuation.resume(returning: value) }
                else { continuation.resume(throwing: error ?? Failure.unreadable) }
            }
        }
    }
    private static func file(_ provider: NSItemProvider, type: String, image: Bool = false, batch: Bool = false) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else { continuation.resume(throwing: error ?? Failure.unreadable); return }
                do {
                    continuation.resume(returning: image ? try ComposeModel.stageImage(url, limit: Int64.max, batch: batch)
                                                         : try ComposeModel.stageFile(url, limit: Int64.max))
                }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// Stable across Core Data reloads and unambiguous for the same topic on different servers.
enum ShareTopicSelection {
    static let preferenceKey = "lastShareTopic121"
    static func ordered(_ topics: [Subscription], store: Store) -> [Subscription] {
        let activity = store.getTopicSortOrder() == .recentActivity ? store.topicActivityTimes() : [:]
        return Store.orderedTopics(topics, activity: activity)
    }

    /// The name alone, with its server only where two topics share a name.
    static func labels(_ topics: [Subscription]) -> [String: String] {
        let groups = Dictionary(grouping: topics) { $0.shortDisplayName() }
        var labels: [String: String] = [:]
        for (name, matches) in groups {
            let servers = Dictionary(grouping: matches) { $0.serverHost() }
            for topic in matches {
                let server = topic.serverHost()
                let address = servers[server]?.count == 1 ? server : topic.urlString()
                labels[topic.urlString()] = matches.count == 1 ? name : "\(name) · \(address)"
            }
        }
        return labels
    }

    static func choose(_ topics: [Subscription], lastURL: String?) -> Subscription? {
        topics.first { $0.urlString() == lastURL } ?? topics.sorted {
            let left = $0.shortDisplayName(), right = $1.shortDisplayName()
            return left == right ? $0.urlString() < $1.urlString() : left.localizedStandardCompare(right) == .orderedAscending
        }.first
    }
}
