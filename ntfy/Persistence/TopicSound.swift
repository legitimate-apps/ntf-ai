// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CoreData
import CryptoKit

struct TopicSound: Equatable, Identifiable {
    let id: String
    let title: String

    static var builtins: [TopicSound] { short + alarms }

    static var short: [TopicSound] {
        [TopicSound(id: "ntfy-ping-v1.wav", title: String(localized: "Short ping")),
         TopicSound(id: "ntfy-chime-v1.wav", title: String(localized: "Chime")),
         TopicSound(id: "ntfy-marimba-v1.wav", title: String(localized: "Marimba")),
         TopicSound(id: "ntfy-glass-v1.wav", title: String(localized: "Glass bell")),
         TopicSound(id: "ntfy-doorbell-v1.wav", title: String(localized: "Doorbell")),
         TopicSound(id: "ntfy-wood-v1.wav", title: String(localized: "Wooden tap")),
         TopicSound(id: "ntfy-rise-v1.wav", title: String(localized: "Rising notes")),
         TopicSound(id: "ntfy-alert-v1.wav", title: String(localized: "Insistent alert"))]
    }

    /// 24 or 25 seconds each; iOS plays at most 30.
    static var alarms: [TopicSound] {
        [TopicSound(id: "ntfy-alarm-clock-v1.wav", title: String(localized: "Alarm clock")),
         TopicSound(id: "ntfy-siren-v1.wav", title: String(localized: "Siren")),
         TopicSound(id: "ntfy-rising-alarm-v1.wav", title: String(localized: "Rising alarm")),
         TopicSound(id: "ntfy-alarm-bell-v1.wav", title: String(localized: "Alarm bell"))]
    }
}

/// Which messages a sound is for. Priorities 1 to 3 share one choice.
enum SoundLevel: String, CaseIterable, Identifiable {
    case messages, high, maximum
    var id: String { rawValue }

    init(priority: Int16?) {
        switch priority ?? 3 {
        case 5: self = .maximum
        case 4: self = .high
        default: self = .messages
        }
    }

    /// This level, then the ones it follows while nothing is chosen for it.
    var fallbacks: [SoundLevel] {
        switch self {
        case .messages: return [.messages]
        case .high: return [.high, .messages]
        case .maximum: return [.maximum, .high, .messages]
        }
    }
}

/// Choices use individual versioned keys, so changing one topic cannot overwrite another's choice.
/// The permanent Core Data identity also prevents an interrupted unsubscribe from reviving a choice.
final class TopicSoundLibrary {
    /// The device's own sound, chosen on purpose: a topic can keep it although Settings says Chime.
    static let system = "system"
    static let shared = TopicSoundLibrary(
        defaults: UserDefaults(suiteName: Config.appGroupId)!,
        container: FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Config.appGroupId))
    let defaults: UserDefaults
    let directory: URL?

    init(defaults: UserDefaults, container: URL?) {
        self.defaults = defaults
        directory = container?.appendingPathComponent("Library/Sounds", isDirectory: true)
    }

    /// A topic's messages choice keeps the key it had before there were levels. No identity: Settings.
    private func key(_ identity: String?, _ level: SoundLevel) -> String {
        guard let identity else { return "soundForAll.v1." + level.rawValue }
        let topic = "topicSound.v1." + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return level == .messages ? topic : topic + "." + level.rawValue
    }

    func choice(for identity: String?, _ level: SoundLevel = .messages) -> String? { defaults.string(forKey: key(identity, level)) }

    func setChoice(_ filename: String?, for identity: String?, _ level: SoundLevel = .messages) {
        if let filename { defaults.set(filename, forKey: key(identity, level)) }
        else { defaults.removeObject(forKey: key(identity, level)) }
    }

    func forgetTopic(_ identity: String) {
        SoundLevel.allCases.forEach { setChoice(nil, for: identity, $0) }
    }

    func file(_ name: String) -> URL? {
        guard name == (name as NSString).lastPathComponent, !name.isEmpty,
              let url = directory?.appendingPathComponent(name),
              FileManager.default.isReadableFile(atPath: url.path),
              let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.size] as? NSNumber)?.intValue ?? 0 > 44 else { return nil }
        return url
    }

    /// What is chosen in one place: `system`, a file that is there, or nil. A choice whose file is gone is no choice.
    func resolvedChoice(for identity: String?, _ level: SoundLevel = .messages) -> String? {
        guard let name = choice(for: identity, level), name == Self.system || file(name) != nil else { return nil }
        return name
    }

    /// The file a message of this level plays, or nil for the device's own sound. The message's level goes first, then
    /// the topic before Settings. `following` leaves out the place's own choice: what it would play without one.
    func soundName(_ level: SoundLevel, topic identity: String?, following: Bool = false) -> String? {
        let places: [String?] = identity == nil ? [nil] : [identity, nil]
        for step in level.fallbacks {
            for place in places {
                if following, step == level, place == identity { continue }
                if let name = resolvedChoice(for: place, step) { return name == Self.system ? nil : name }
            }
        }
        return nil
    }

    /// The name of a file `soundName` gave, or of the device's own sound.
    func title(_ filename: String?) -> String {
        (TopicSound.builtins + imports).first { $0.id == filename }?.title ?? String(localized: "System sound")
    }

    var imports: [TopicSound] {
        (defaults.dictionary(forKey: "topicSoundImports.v1") as? [String: String] ?? [:])
            .compactMap { file($0.key) == nil ? nil : TopicSound(id: $0.key, title: $0.value) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func registerImport(filename: String, title: String) {
        var names = defaults.dictionary(forKey: "topicSoundImports.v1") as? [String: String] ?? [:]
        names[filename] = title
        defaults.set(names, forKey: "topicSoundImports.v1")
    }

    func removeImport(_ filename: String) throws {
        var names = defaults.dictionary(forKey: "topicSoundImports.v1") as? [String: String] ?? [:]
        guard names[filename] != nil, filename == (filename as NSString).lastPathComponent,
              filename.hasPrefix("ntfy-import-"), filename.hasSuffix(".wav"),
              let url = directory?.appendingPathComponent(filename) else { return }
        // Keep the catalog entry on an I/O failure so removal can be retried. Already missing is fine.
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        names.removeValue(forKey: filename)
        defaults.set(names, forKey: "topicSoundImports.v1")
        // Every place that chose it falls through to the next choice once the file is gone. UUID names are not reused.
    }
}

extension Store {
    /// App and NSE resolve on a fresh context, never a stale view-context subscription snapshot.
    /// A topic that isn't there gets what Settings says.
    func topicSoundName(baseUrl: String, topic: String, priority: Int16?, library: TopicSoundLibrary = .shared) -> String? {
        let reader = container.newBackgroundContext()
        var identity: String?
        reader.performAndWait {
            let request = NSFetchRequest<NSManagedObject>(entityName: "Subscription")
            request.predicate = NSPredicate(format: "baseUrl == %@ AND topic == %@", normalizeBaseUrl(baseUrl), topic)
            request.fetchLimit = 1
            if let row = try? reader.fetch(request).first {
                identity = row.objectID.uriRepresentation().absoluteString
            }
        }
        return library.soundName(SoundLevel(priority: priority), topic: identity)
    }
}
