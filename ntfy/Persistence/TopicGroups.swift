// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import SwiftUI

/// A group of topics the person made, like "Home Assistant".
struct TopicGroup: Codable, Equatable, Identifiable {
    let id: String
    var name: String
}

/// How the Topics screen shows the groups. `none` is the plain list; the groups are kept.
enum TopicGroupDisplay: String, Codable, CaseIterable {
    case none, chips, sections
}

/// The groups in the person's order, which topic is in which, and how they show. A topic is in one group or none.
/// Topics are named by their row's identity, as custom icons and sounds are, so a rename or a move to another server
/// keeps the group.
struct TopicGroupBook: Codable, Equatable {
    private(set) var groups: [TopicGroup] = []
    private(set) var members: [String: String] = [:]
    var display: TopicGroupDisplay = .none

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        groups = try values.decode([TopicGroup].self, forKey: .groups)
        members = try values.decode([String: String].self, forKey: .members)
        // A way of showing groups this version doesn't know must not cost the groups.
        display = (try? values.decode(TopicGroupDisplay.self, forKey: .display)) ?? .sections
    }

    func group(of topic: String) -> TopicGroup? {
        guard let id = members[topic] else { return nil }
        return groups.first { $0.id == id }
    }

    static func cleaned(_ name: String) -> String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Two groups with one name couldn't be told apart in a menu.
    func isTaken(_ name: String, besides id: String? = nil) -> Bool {
        let name = Self.cleaned(name)
        return groups.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    func accepts(_ name: String, for id: String? = nil) -> Bool {
        !Self.cleaned(name).isEmpty && !isTaken(name, besides: id)
    }

    /// The first group made turns sections on; after that the way they show is the person's choice.
    @discardableResult
    mutating func create(_ name: String, topics: Set<String> = [], id: String = UUID().uuidString) -> TopicGroup? {
        guard accepts(name) else { return nil }
        if groups.isEmpty { display = .sections }
        let group = TopicGroup(id: id, name: Self.cleaned(name))
        groups.append(group)
        topics.forEach { members[$0] = id }
        return group
    }

    @discardableResult
    mutating func rename(_ id: String, to name: String) -> Bool {
        guard accepts(name, for: id), let index = groups.firstIndex(where: { $0.id == id }) else { return false }
        groups[index].name = Self.cleaned(name)
        return true
    }

    /// Its topics stay, in no group.
    mutating func delete(_ id: String) {
        groups.removeAll { $0.id == id }
        members = members.filter { $0.value != id }
        if groups.isEmpty { display = .none }
    }

    mutating func move(from offsets: IndexSet, to offset: Int) { groups.move(fromOffsets: offsets, toOffset: offset) }

    /// Whether a group has room to go one place up (-1) or down (1).
    func canMove(_ id: String, by step: Int) -> Bool {
        groups.firstIndex { $0.id == id }.map { groups.indices.contains($0 + step) } ?? false
    }

    mutating func move(_ id: String, by step: Int) {
        guard canMove(id, by: step), let index = groups.firstIndex(where: { $0.id == id }) else { return }
        groups.swapAt(index, index + step)
    }

    mutating func put(_ topic: String, in id: String?) {
        members[topic] = id.flatMap { id in groups.contains { $0.id == id } ? id : nil }
    }

    mutating func forget(topic: String) { members[topic] = nil }

    /// Two rows of one topic became one: the one that stays keeps its own group, or takes the other's.
    mutating func merge(_ gone: String, into kept: String) {
        if members[kept] == nil { members[kept] = members[gone] }
        members[gone] = nil
    }
}

/// What grouping needs to know about a topic.
struct TopicGroupFacts: Identifiable {
    var id: String { identity }
    let identity: String
    var pinned = false
    var muted = false
    var unread = 0
    /// A question is waiting on you in it.
    var waiting = false
}

/// The Topics list for one way of showing groups. Topics come in pinned first and in the chosen sort order, and keep it.
enum TopicListLayout<Topic: Identifiable> {
    struct Section: Identifiable {
        /// Nil for the topics in no group.
        let group: TopicGroup?
        let topics: [Topic]
        let unread: Int
        let waiting: Bool
        /// Names the section where its folded state is remembered.
        var id: String { TopicGroupFold.key(group?.id) }
    }

    struct Chip: Identifiable {
        /// Nil for All.
        let group: TopicGroup?
        let unread: Int
        var id: String { group?.id ?? "" }
    }

    /// The list as one run of rows. A topic's row keeps its identity wherever it moves.
    enum Row: Identifiable {
        enum ID: Hashable { case header(String), topic(Topic.ID) }
        case header(Section, folded: Bool)
        /// `isFirst` opens a block, so it has no hairline above it.
        case topic(Topic, isFirst: Bool)

        var id: ID {
            switch self {
            case .header(let section, _): return .header(section.id)
            case .topic(let topic, _): return .topic(topic.id)
            }
        }
    }

    case plain([Topic])
    case sections(pinned: [Topic], [Section])
    case chips([Chip], selected: String?, [Topic])

    /// With no group to show (none made, or none with a topic in it) every display is the plain list. Muted topics
    /// don't count as unread, and a filter whose group has gone shows everything.
    static func make(_ topics: [Topic], book: TopicGroupBook, filter: String? = nil,
                     facts: (Topic) -> TopicGroupFacts) -> TopicListLayout {
        guard book.display != .none, !book.groups.isEmpty else { return .plain(topics) }
        let known = topics.map { (topic: $0, facts: facts($0)) }
        func unread(_ rows: [(topic: Topic, facts: TopicGroupFacts)]) -> Int {
            rows.reduce(0) { $0 + ($1.facts.muted ? 0 : $1.facts.unread) }
        }
        func rows(in group: TopicGroup, of all: [(topic: Topic, facts: TopicGroupFacts)]) -> [(topic: Topic, facts: TopicGroupFacts)] {
            all.filter { book.members[$0.facts.identity] == group.id }
        }
        switch book.display {
        case .none:
            return .plain(topics)
        case .sections:
            let rest = known.filter { !$0.facts.pinned }
            let others = rest.filter { book.group(of: $0.facts.identity) == nil }
            let grouped = book.groups.map { (group: Optional($0), rows: rows(in: $0, of: rest)) }.filter { !$0.rows.isEmpty }
            guard !grouped.isEmpty else { return .plain(topics) }
            let all = grouped + (others.isEmpty ? [] : [(group: nil, rows: others)])
            return .sections(pinned: known.filter(\.facts.pinned).map(\.topic), all.map {
                Section(group: $0.group, topics: $0.rows.map(\.topic), unread: unread($0.rows),
                        waiting: $0.rows.contains { $0.facts.waiting })
            })
        case .chips:
            let grouped = book.groups.map { (group: $0, rows: rows(in: $0, of: known)) }.filter { !$0.rows.isEmpty }
            guard !grouped.isEmpty else { return .plain(topics) }
            let selected = grouped.first { $0.group.id == filter }
            return .chips([Chip(group: nil, unread: unread(known))] + grouped.map { Chip(group: $0.group, unread: unread($0.rows)) },
                          selected: selected?.group.id, selected?.rows.map(\.topic) ?? topics)
        }
    }

    /// A folded section shows its header alone.
    func rows(isFolded: (String) -> Bool) -> [Row] {
        func block(_ topics: [Topic]) -> [Row] { topics.map { .topic($0, isFirst: $0.id == topics.first?.id) } }
        switch self {
        case .plain(let topics), .chips(_, _, let topics):
            return block(topics)
        case .sections(let pinned, let sections):
            return block(pinned) + sections.flatMap { section -> [Row] in
                let folded = isFolded(section.id)
                return [.header(section, folded: folded)] + (folded ? [] : block(section.topics))
            }
        }
    }
}

enum TopicGroupFold {
    static func key(_ group: String?) -> String { group.map { "topics.group." + $0 } ?? "topics.other" }
}

/// The groups of this device, in UserDefaults beside Core Data like `TopicIconStore`.
final class TopicGroupStore: ObservableObject {
    static let shared = TopicGroupStore()
    static let key = "topicGroups.v1"

    @Published private(set) var book: TopicGroupBook
    /// The chip chosen, for as long as the app runs: a fresh launch shows every topic.
    @Published var filter: String?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        book = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(TopicGroupBook.self, from: $0) } ?? TopicGroupBook()
    }

    func update(_ change: (inout TopicGroupBook) -> Void) {
        var next = book
        change(&next)
        guard next != book else { return }
        book = next
        defaults.set(try? JSONEncoder().encode(next), forKey: Self.key)
    }
}
