// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import CoreData
import SwiftUI
import Combine

/// A bounded window, updated from context change IDs (including merged NSE history).
/// Older pages use (time, arrival, id), so a new push never shifts a fetch offset or skips a row.
class NotificationsObservable: NSObject, ObservableObject {
    static let pageSize = 50
    /// One topic's history; every topic but the muted ones (the Inbox's Activity feed); or every
    /// topic, only while a search is typed (the Search tab).
    enum Scope: Equatable {
        case topic(NSManagedObjectID)
        case activity
        case search
    }
    private let scope: Scope
    private let context: NSManagedObjectContext
    private var observers: [NSObjectProtocol] = []
    private var searchSubscription: AnyCancellable?
    private let searchInput = PassthroughSubject<String, Never>()
    /// What `notifications` was searched for.
    private(set) var query = ""
    private var capacity = pageSize
    private var publishedOrder: [(NSManagedObjectID, Int64)] = []
    /// A topic changed in this context and isn't on disk yet. Activity's fetch reads the mute from the
    /// store, so until the save it still sees the old one and the list has to be fetched again after it.
    private var topicsAwaitSave = false
    @Published private(set) var notifications: [Notification] = []
    @Published private(set) var hasOlder = false
    private(set) var fetchCount = 0

    convenience init(subscriptionID: NSManagedObjectID, context: NSManagedObjectContext = Store.shared.context) {
        self.init(scope: .topic(subscriptionID), context: context)
    }

    init(scope: Scope, context: NSManagedObjectContext = Store.shared.context) {
        self.scope = scope
        self.context = context
        super.init()
        refetch()
        searchSubscription = searchInput.debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] in self?.search($0) }
        observers.append(NotificationCenter.default.addObserver(
            forName: .NSManagedObjectContextObjectsDidChange, object: context, queue: nil
        ) { [weak self] in self?.apply($0) })
        if scope == .activity {
            observers.append(NotificationCenter.default.addObserver(
                forName: .NSManagedObjectContextDidSave, object: context, queue: nil
            ) { [weak self] _ in
                guard let self, self.topicsAwaitSave else { return }
                self.topicsAwaitSave = false
                self.refetch()
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: Store.didResetHistory, object: nil, queue: .main
        ) { [weak self] _ in self?.refetch() })
        observers.append(NotificationCenter.default.addObserver(
            forName: Store.didChangeRemotely, object: nil, queue: .main
        ) { [weak self] note in self?.applyRemoteUpdates(note) })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    private func scopePredicate(now: Date = Date()) -> NSPredicate {
        switch scope {
        case .topic(let id):
            return NSPredicate(format: "subscription == %@", id)
        case .activity:
            return Store.activityPredicate(now: now)
        case .search:
            return query.isEmpty ? NSPredicate(value: false) : NSPredicate(format: "subscription != nil")
        }
    }

    private func predicate() -> NSPredicate {
        let scoped = scopePredicate()
        guard !query.isEmpty else { return scoped }
        return NSCompoundPredicate(andPredicateWithSubpredicates: [scoped,
            NSPredicate(format: "message CONTAINS[cd] %@ OR title CONTAINS[cd] %@", query, query)])
    }

    private func fetch(limit: Int, before row: Notification? = nil) throws -> [Notification] {
        let request = Notification.fetchRequest()
        var filters = [predicate()]
        if let row, let id = row.id {
            filters.append(NSPredicate(format: "time < %lld OR (time == %lld AND (arrival < %lld OR (arrival == %lld AND id < %@)))",
                                       row.time, row.time, row.arrival, row.arrival, id))
        }
        request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
        request.sortDescriptors = ArrivalClock.newestFirst
        request.fetchBatchSize = Self.pageSize
        request.fetchLimit = limit
        fetchCount += 1
        return try context.fetch(request)
    }

    /// Explicit refresh resets the window. Pushes use `apply`, without fetching the window again.
    func refetch() {
        do {
            let page = try fetch(limit: Self.pageSize + 1)
            capacity = Self.pageSize
            let nextHasOlder = page.count > Self.pageSize
            if hasOlder != nextHasOlder { hasOlder = nextHasOlder }
            let next = Array(page.prefix(Self.pageSize))
            publishedOrder = next.map { ($0.objectID, $0.time) }
            notifications = next
        } catch { Log.w("NotificationsObservable", "Cannot load notifications", error) }
    }

    func scheduleSearch(_ text: String) { searchInput.send(text) }

    func search(_ text: String) {
        // The keyboard adds a space after a word it completes, and the message may end there.
        let text = text.trimmingCharacters(in: .whitespaces)
        guard query != text else { return }
        query = text
        refetch()
    }

    func loadOlder() {
        guard hasOlder, let last = notifications.last else { return }
        do {
            let page = try fetch(limit: Self.pageSize + 1, before: last)
            capacity += Self.pageSize
            let nextHasOlder = page.count > Self.pageSize
            if hasOlder != nextHasOlder { hasOlder = nextHasOlder }
            let appended = Array(page.prefix(Self.pageSize))
            let next = notifications + appended
            publishedOrder = next.map { ($0.objectID, $0.time) }
            notifications = next
        } catch { Log.w("NotificationsObservable", "Cannot load older notifications", error) }
    }

    private func apply(_ change: Foundation.Notification) {
        guard let info = change.userInfo else { return }
        if info[NSInvalidatedAllObjectsKey] != nil { refetch(); return }
        if scope == .activity {
            // Muting or unmuting a topic, or keeping it in the app only, changes which rows belong in the feed.
            let topics = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey, NSRefreshedObjectsKey]
                .flatMap { (info[$0] as? Set<NSManagedObject> ?? []).compactMap { $0 as? Subscription } }
            if topics.contains(where: {
                let changed = $0.changedValuesForCurrentEvent()
                return changed["mutedUntil"] != nil || changed["appOnly"] != nil || $0.isDeleted || $0.isInserted
            }) {
                if topics.contains(where: \.hasChanges) { topicsAwaitSave = true }
                refetch(); return
            }
        }
        let removed = (info[NSDeletedObjectsKey] as? Set<NSManagedObject> ?? [])
            .union(info[NSInvalidatedObjectsKey] as? Set<NSManagedObject> ?? [])
        let removedIDs = Set(removed.map(\.objectID))
        let loadedIDs = Set(notifications.map(\.objectID))
        var refreshed = info[NSRefreshedObjectsKey] as? Set<NSManagedObject> ?? []
        if case .topic = scope {} else {
            // The cross-topic feeds see every topic's refreshes. A refreshed fault that isn't on
            // screen changed nothing in memory, and reading its topic would load it: a store-wide
            // refresh would otherwise load every registered row (RetentionTests, 10k unread).
            refreshed = refreshed.filter { !$0.isFault || loadedIDs.contains($0.objectID) }
        }
        let changed = (info[NSInsertedObjectsKey] as? Set<NSManagedObject> ?? [])
            .union(info[NSUpdatedObjectsKey] as? Set<NSManagedObject> ?? [])
            .union(refreshed)
        let rows = changed.compactMap { $0 as? Notification }.filter {
            loadedIDs.contains($0.objectID) || (!$0.isDeleted && inScope($0))
        }
        guard !removedIDs.isDisjoint(with: loadedIDs) || !rows.isEmpty else { return }
        mergeWindow(rows: rows, removedIDs: removedIDs)
    }

    private func applyRemoteUpdates(_ note: Foundation.Notification) {
        guard let ids = note.userInfo?[Store.remoteUpdatedNotificationIDsKey] as? Set<NSManagedObjectID>,
              !ids.isEmpty else { return }
        let coordinator = context.persistentStoreCoordinator
        let matchingIDs = ids.filter { $0.persistentStore?.persistentStoreCoordinator === coordinator }
        guard !matchingIDs.isEmpty else { return }
        // Bounded incremental merge: avoid window refetch (preserving RetentionTests no-refetch
        // invariant) while surfacing NSE sequence updates / agent reminders to unloaded rows.
        guard matchingIDs.count <= 200 else { refetch(); return }
        let loadedIDs = Set(notifications.map(\.objectID))
        var rows: [Notification] = []
        for id in matchingIDs {
            guard let row = try? context.existingObject(with: id) as? Notification else { continue }
            if loadedIDs.contains(row.objectID) || (!row.isDeleted && inScope(row)) {
                rows.append(row)
            }
        }
        guard !rows.isEmpty else { return }
        mergeWindow(rows: rows, removedIDs: [])
    }

    private func mergeWindow(rows: [Notification], removedIDs: Set<NSManagedObjectID>) {
        let changedIDs = Set(rows.map(\.objectID))
        var result = notifications.filter { !removedIDs.contains($0.objectID) && !changedIDs.contains($0.objectID) }
        let boundary = notifications.last { !removedIDs.contains($0.objectID) && !$0.isDeleted }
        for row in rows where !row.isDeleted && row.managedObjectContext != nil && matches(row) {
            // Keep a contiguous window. A changed row beyond its bottom belongs to a later page.
            if !hasOlder || boundary.map({ precedes(row, $0) || row.objectID == $0.objectID }) != false {
                result.append(row)
            }
        }
        result.sort(by: precedes)
        var nextHasOlder = hasOlder
        if result.count > capacity {
            nextHasOlder = true
            result = Array(result.prefix(capacity))
        }
        // Fill holes with a bounded keyset fetch; never re-materialize the existing window.
        if nextHasOlder, result.count < capacity {
            do {
                let missing = capacity - result.count
                let page = try fetch(limit: missing + 1, before: result.last)
                nextHasOlder = page.count > missing
                result += page.prefix(missing)
            } catch { Log.w("NotificationsObservable", "Cannot fill notification page", error) }
        }
        if hasOlder != nextHasOlder { hasOlder = nextHasOlder }
        let nextOrder = result.map { ($0.objectID, $0.time) }
        let structureChanged = nextOrder.count != publishedOrder.count
            || zip(nextOrder, publishedOrder).contains { $0.0 != $1.0 || $0.1 != $1.1 }
        // Skip publishing when membership, order, and day-grouping timestamps are unchanged:
        // individual rows already observe their managed objects, and an unnecessary List rebuild
        // discards self-sizing heights and jumps the scroll position (#75).
        if structureChanged {
            publishedOrder = nextOrder
            notifications = result // synchronous: deleted objects must leave before SwiftUI renders
        }
    }

    private func inScope(_ row: Notification) -> Bool {
        guard let subscription = row.subscription else { return false }
        switch scope {
        case .topic(let id): return subscription.objectID == id
        case .activity: return !TopicMute.isQuiet(until: subscription.mutedUntil, appOnly: subscription.appOnly)
        case .search: return !query.isEmpty
        }
    }

    private func matches(_ row: Notification) -> Bool {
        guard inScope(row) else { return false }
        return query.isEmpty || NSPredicate(format: "message CONTAINS[cd] %@ OR title CONTAINS[cd] %@", query, query).evaluate(with: row)
    }

    private func precedes(_ lhs: Notification, _ rhs: Notification) -> Bool {
        ArrivalClock.precedes(time: lhs.time, arrival: lhs.arrival, id: lhs.id, rhs.time, rhs.arrival, rhs.id)
    }
}
