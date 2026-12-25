// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import SwiftUI
import AVFoundation
import UniformTypeIdentifiers
import UserNotifications

final class TopicSoundPreview: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var isPlaying = false
    private var player: AVAudioPlayer?

    func stop() { player?.stop(); player = nil; isPlaying = false }

    /// Saves the choice, then plays it. Without a choice of its own the place plays what it follows.
    func select(_ choice: String?, for identity: String?, _ level: SoundLevel = .messages, library: TopicSoundLibrary) throws {
        library.setChoice(choice, for: identity, level)
        try play(choice == TopicSoundLibrary.system ? nil : choice ?? library.soundName(level, topic: identity), library: library)
    }

    func play(_ filename: String?, library: TopicSoundLibrary) throws {
        stop()
        if let filename {
            guard let url = library.file(filename) else { throw TopicSoundImportError() }
            try AVAudioSession.sharedInstance().setCategory(.ambient, mode: .default)
            let next = try AVAudioPlayer(contentsOf: url)
            next.delegate = self
            guard next.prepareToPlay(), next.play() else { throw TopicSoundImportError() }
            player = next
            isPlaying = true
        } else {
            let content = UNMutableNotificationContent()
            content.sound = .default
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.requestID, content: content, trigger: nil))
        }
    }

    func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        if finished === player { stop() }
    }

    static let requestID = "topic-sound-preview"
}

private enum TopicSoundFailure: String, Identifiable {
    case importing, preview, removal, preparation
    var id: String { rawValue }
    var title: String {
        switch self {
        case .preview: return String(localized: "Couldn't preview this sound")
        case .removal: return String(localized: "Couldn't remove this sound")
        default: return String(localized: "Couldn't use this sound")
        }
    }
    var message: String {
        switch self {
        case .importing: return String(localized: "Choose a readable audio file up to 50 MB. Protected or unsupported audio cannot be imported.")
        case .preview: return String(localized: "Your sound was selected, but the preview couldn't play.")
        case .removal: return String(localized: "Try removing the sound again.")
        case .preparation: return String(localized: "Couldn't prepare the built-in sounds. Try opening this screen again.")
        }
    }
}

extension SoundLevel {
    var title: String {
        switch self {
        case .messages: return String(localized: "Messages")
        case .high: return String(localized: "High priority")
        case .maximum: return String(localized: "Maximum priority")
        }
    }

    /// The choice that is no choice. In Settings a level follows the one below it, a topic follows Settings.
    /// Nil for Settings' own messages, which have nothing to follow.
    func followTitle(inTopic: Bool) -> String? {
        if inTopic { return String(localized: "Same as in Settings") }
        switch self {
        case .messages: return nil
        case .high: return String(localized: "Same as messages")
        case .maximum: return String(localized: "Same as high priority")
        }
    }
}

/// Settings > Notifications > Sounds, and a topic's Notification sound: the same three choices, for all topics or for one.
struct SoundLevelsView: View {
    var subscription: Subscription?
    @State private var values: [SoundLevel: String] = [:]
    private let library = TopicSoundLibrary.shared
    private var identity: String? { subscription?.objectID.uriRepresentation().absoluteString }

    var body: some View {
        Form {
            Section {
                ForEach(SoundLevel.allCases) { level in
                    NavigationLink { SoundListView(level: level, subscription: subscription) } label: {
                        SoundLevelRow(title: level.title, value: values[level] ?? "")
                    }
                    .accessibilityIdentifier("sound-level-\(level.rawValue)")
                }
            } header: {
                if let subscription { Text(subscription.shortDisplayName()) }
            } footer: {
                if subscription == nil {
                    Text(String(localized: "These play for every topic. A topic can have its own under Notification sound in its settings."))
                }
            }
        }
        .navigationTitle(subscription == nil ? String(localized: "Sounds") : String(localized: "Notification sound"))
        .navigationBarTitleDisplayMode(.inline)
        // Also on the way back from a list.
        .onAppear {
            values = Dictionary(uniqueKeysWithValues: SoundLevel.allCases.map { ($0, value($0)) })
        }
        // Made here, so they are there when a list opens. The list tries again and says so if they can't be made.
        .task { _ = try? await Task.detached { [library] in try TopicSoundImporter.installBuiltins(library: library) }.value }
    }

    private func value(_ level: SoundLevel) -> String {
        if let choice = library.resolvedChoice(for: identity, level) { return library.title(choice) }
        return level.followTitle(inTopic: subscription != nil) ?? library.title(nil)
    }
}

/// A level and its sound on one line, or under each other where they don't fit.
private struct SoundLevelRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: String
    let value: String

    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                stacked
            } else if #available(iOS 16, *) {
                ViewThatFits(in: .horizontal) { line.lineLimit(1); stacked }
            } else {
                line
            }
        }
        .foregroundColor(.primary)
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        HStack {
            Text(title)
            Spacer(minLength: 8)
            Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing)
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            Text(value).foregroundColor(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The sounds one level can have. A tap selects a sound and plays it, a tap on the playing one stops it.
struct SoundListView: View {
    let level: SoundLevel
    var subscription: Subscription?
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var preview = TopicSoundPreview()
    @State private var selected: String?
    @State private var imports: [TopicSound] = []
    @State private var importing = false
    @State private var preparing = true
    @State private var busy = false
    @State private var editMode = EditMode.inactive
    @State private var failure: TopicSoundFailure?
    @State private var importTask: Task<Void, Never>?
    private let library = TopicSoundLibrary.shared
    private var identity: String? { subscription?.objectID.uriRepresentation().absoluteString }

    var body: some View {
        List {
            Section {
                if let title = level.followTitle(inTopic: subscription != nil) {
                    soundRow(nil, title: title, detail: library.title(library.soundName(level, topic: identity, following: true)))
                }
                soundRow(TopicSoundLibrary.system, title: library.title(nil))
            } header: {
                if let subscription { Text(subscription.shortDisplayName()) }
            } footer: {
                if level == .maximum, Store.getCriticalAlertsAuthorized(), Store.shared.getCriticalAlertsEnabled() {
                    Text(String(localized: "Critical alerts use the system's own sound."))
                }
            }
            Section(header: Text(String(localized: "sound.group.short", defaultValue: "Short"))) {
                ForEach(TopicSound.short) { sound in soundRow(sound.id, title: sound.title) }
            }
            Section {
                ForEach(TopicSound.alarms) { sound in soundRow(sound.id, title: sound.title) }
            } header: {
                Text(String(localized: "Alarms"))
            } footer: {
                Text(String(localized: "Alarms ring for up to 25 seconds, but not in Silent Mode. During a Focus, high and maximum priority can still ring if you allow Time Sensitive notifications."))
            }
            Section(header: Text(String(localized: "Imported sounds")), footer: Text(String(localized: "The first 29 seconds are used."))) {
                ForEach(imports) { sound in soundRow(sound.id, title: sound.title) }
                    .onDelete(perform: remove)
                    .deleteDisabled(busy)
                Button { importing = true } label: {
                    Label(String(localized: "Import sound from Files"), systemImage: "square.and.arrow.down")
                        .foregroundColor(.primary)
                }
                .accessibilityIdentifier("sound-import")
                .disabled(busy)
                if busy { ProgressView() }
            }
        }
        .listStyle(InsetGroupedListStyle())
        .navigationTitle(level.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !imports.isEmpty { EditButton().disabled(busy).accessibilityIdentifier("sound-edit") }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let source):
                busy = true
                importTask = Task {
                    do {
                        let sound = try await Task.detached { try TopicSoundImporter.importFile(source, library: library) }.value
                        guard !Task.isCancelled else { busy = false; return }
                        imports = library.imports
                        select(sound.id)
                    } catch { failure = .importing }
                    busy = false
                }
            case .failure: failure = .importing
            }
        }
        .alert(item: $failure) { error in
            Alert(title: Text(error.title), message: Text(error.message),
                  dismissButton: .default(Text("OK")))
        }
        .task {
            load()
            do { try await Task.detached { try TopicSoundImporter.installBuiltins(library: library) }.value }
            catch { failure = .preparation }
            load()
            preparing = false
        }
        .onChange(of: scenePhase) { if $0 == .background { preview.stop() } }
        .onDisappear { importTask?.cancel(); preview.stop() }
        .environment(\.editMode, $editMode)
    }

    private func load() {
        imports = library.imports
        // Settings' messages have nothing to follow, so without a choice they play the system's sound.
        selected = library.resolvedChoice(for: identity, level)
            ?? (level.followTitle(inTopic: subscription != nil) == nil ? TopicSoundLibrary.system : nil)
    }

    private func soundRow(_ choice: String?, title: String, detail: String? = nil) -> some View {
        let isSelected = selected == choice, isPlaying = isSelected && preview.isPlaying
        return Button { isPlaying ? preview.stop() : select(choice) } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundColor(.primary)
                    if let detail { Text(detail).font(.subheadline).foregroundColor(.secondary) }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if isPlaying { Image(systemName: "stop.circle").foregroundColor(.accentColor).accessibilityHidden(true) }
                if isSelected { Image(systemName: "checkmark").foregroundColor(.accentColor).accessibilityHidden(true) }
            }
            .contentShape(Rectangle())
        }
        .disabled(busy || preparing)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(isPlaying ? String(localized: "Stops the sound") : "")
        .accessibilityIdentifier("sound-\(choice ?? "follow")")
    }

    private func select(_ choice: String?) {
        selected = choice
        do { try preview.select(choice, for: identity, level, library: library) }
        catch { failure = .preview }
    }

    private func remove(_ offsets: IndexSet) {
        preview.stop()
        for sound in offsets.map({ imports[$0] }) {
            do { try library.removeImport(sound.id) }
            catch { failure = .removal }
        }
        load()
        if imports.isEmpty { editMode = .inactive }
    }
}
