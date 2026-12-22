// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation

/// Mutual exclusion across the app and its extension for a small read-modify-write of shared
/// defaults. Reentrant within a process; process death releases it.
final class SharedFileLock {
    private static var registry: [String: SharedFileLock] = [:]
    private static let registryLock = NSLock()

    /// The lock for `name` in the app group container (temporary directory without one).
    static func named(_ name: String) -> SharedFileLock {
        let directory = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Store.appGroup)
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return at(directory, name)
    }

    /// The one lock object in this process for `name` in `directory` (the app group in the app,
    /// a scratch directory in tests), so everything keyed on a directory shares its lock.
    static func at(_ directory: URL, _ name: String) -> SharedFileLock {
        let path = directory.appendingPathComponent(name).path
        registryLock.lock(); defer { registryLock.unlock() }
        if let lock = registry[path] { return lock }
        let lock = SharedFileLock(path: path)
        registry[path] = lock
        return lock
    }

    let path: String
    private let local = NSRecursiveLock()
    private var depth = 0
    private var descriptor: Int32 = -1

    /// A separate lock object on `path` contends like another process would (its own descriptor).
    init(path: String) { self.path = path }

    /// Keeps the app running while it holds a lock: iOS kills an app it suspends holding one in the
    /// shared container (0xdead10cc). Called before the file is locked; the result ends it. Nil, and
    /// the lock isn't taken, when there is no time left. The app sets it at launch; an extension has
    /// its own gate (`ExtensionHandoffGate`).
    static var keepRunning: () -> (() -> Void)? = { {} }

    /// How long a caller waits for the lock before skipping its operation: 2 s, or less on a
    /// thread inside `waitingAtMost`.
    static var defaultTimeout: TimeInterval { Thread.current.threadDictionary[waitLimitKey] as? TimeInterval ?? 2 }
    private static let waitLimitKey = "SharedFileLock.waitLimit"

    /// Runs `body` with every lock that doesn't name its own timeout waiting at most `limit`.
    static func waitingAtMost<T>(_ limit: TimeInterval, _ body: () throws -> T) rethrows -> T {
        let thread = Thread.current.threadDictionary
        let prior = thread[waitLimitKey] as? TimeInterval
        thread[waitLimitKey] = min(limit, prior ?? limit)
        defer { thread[waitLimitKey] = prior }
        return try body()
    }

    private static let cutoffKey = "SharedFileLock.cutoff"
    private final class Cutoff { let uptime: () -> TimeInterval; init(_ uptime: @escaping () -> TimeInterval) { self.uptime = uptime } }

    /// Runs `body` with every lock wait on this thread also ending at `cutoff()` (system uptime),
    /// read while it waits, so a cutoff set after a wait began still ends it (R3c-5b).
    static func waitingUntil<T>(_ cutoff: @escaping () -> TimeInterval, _ body: () throws -> T) rethrows -> T {
        let thread = Thread.current.threadDictionary
        let prior = thread[cutoffKey]
        // Nested, the earlier of the two holds (as `waitingAtMost` keeps the smaller limit).
        let outer = (prior as? Cutoff)?.uptime
        thread[cutoffKey] = Cutoff { min(cutoff(), outer?() ?? .infinity) }
        defer { thread[cutoffKey] = prior }
        return try body()
    }

    /// The in-process lock, given up at `end` or, while waiting, at `cutoff()` (R3d-4: another
    /// thread of this process can hold it through its own 2 s file-lock wait).
    private func lockLocal(until end: TimeInterval, cutoff: (() -> TimeInterval)?) -> Bool {
        guard let cutoff else { return local.lock(before: Date().addingTimeInterval(end - ProcessInfo.processInfo.systemUptime)) }
        while true {
            let now = ProcessInfo.processInfo.systemUptime
            let stop = min(end, cutoff())
            guard now < stop else { return local.try() }
            if local.lock(before: Date().addingTimeInterval(min(0.005, stop - now))) { return true }
        }
    }

    /// Runs `body` holding the lock. Acquisition is bounded: when another process holds the lock
    /// past `timeout` (a suspended extension, say) or the lock file can't be opened, `body` doesn't
    /// run and the result is nil. Nothing ever runs unlocked (review-130b #1).
    @discardableResult
    func withLock<T>(timeout: TimeInterval = SharedFileLock.defaultTimeout, _ body: () throws -> T) rethrows -> T? {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        let cutoff = (Thread.current.threadDictionary[Self.cutoffKey] as? Cutoff)?.uptime
        guard lockLocal(until: end, cutoff: cutoff) else {
            Log.w("SharedFileLock", "Lock busy in this process; skipping")
            return nil
        }
        defer { local.unlock() }
        var stopRunning: (() -> Void)?
        defer { stopRunning?() } // after the lock is released below
        if depth == 0 {
            stopRunning = Self.keepRunning()
            guard stopRunning != nil else {
                Log.w("SharedFileLock", "No background time; skipping")
                return nil
            }
            let fd = Darwin.open(path, O_CREAT | O_RDWR, mode_t(0o600))
            guard fd >= 0 else {
                Log.w("SharedFileLock", "Cannot open lock file; skipping")
                return nil
            }
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                if errno == EINTR { continue }
                let now = ProcessInfo.processInfo.systemUptime
                guard errno == EWOULDBLOCK, now < end, now < cutoff?() ?? .infinity else {
                    Darwin.close(fd)
                    Log.w("SharedFileLock", "Lock held elsewhere past \(timeout)s; skipping")
                    return nil
                }
                usleep(5_000)
            }
            descriptor = fd
        }
        depth += 1
        defer {
            depth -= 1
            if depth == 0, descriptor >= 0 { flock(descriptor, LOCK_UN); Darwin.close(descriptor); descriptor = -1 }
        }
        return try body()
    }
}

/// One JSON value in its own app-group file, shared by the app and the extension. Every read goes
/// to disk (no per-process cache such as UserDefaults keeps), every write replaces the file
/// atomically, and every change is a read-modify-write under `lock` (review-130b #1, D).
final class SharedStateFile<Value: Codable> {
    let url: URL
    let lock: SharedFileLock

    private struct FileStamp: Hashable {
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private let cacheLock = NSLock()
    private var cachedStamp: FileStamp?
    private var cachedValue: Value?
    #if DEBUG
    private var _decodeCount = 0
    var decodeCount: Int {
        cacheLock.lock(); defer { cacheLock.unlock() }
        return _decodeCount
    }
    #endif

    static var sharedDirectory: URL {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Store.appGroup)
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
    }

    init(name: String, directory: URL = SharedStateFile.sharedDirectory, lock: SharedFileLock? = nil) {
        url = directory.appendingPathComponent(name)
        self.lock = lock ?? SharedFileLock.at(directory, name + ".lock")
    }

    /// What the file holds: nothing yet (eligible for migration from older storage), a value, or
    /// something that can't be read now (protected before first unlock, corrupt). Unreadable is
    /// never treated as empty (review-130c C3).
    enum Load {
        case missing
        case value(Value)
        case unreadable

        var value: Value? { if case .value(let value) = self { return value }; return nil }
    }

    init(url: URL, lock: SharedFileLock) {
        self.url = url
        self.lock = lock
    }

    private func fileStamp() -> FileStamp? {
        var st = stat()
        guard Darwin.lstat(url.path, &st) == 0 else { return nil }
        return FileStamp(inode: st.st_ino, size: st.st_size,
                         mtimeSec: st.st_mtimespec.tv_sec, mtimeNsec: st.st_mtimespec.tv_nsec)
    }

    /// Which copy of the file is on disk now; nil when there is none.
    var version: AnyHashable? { fileStamp().map(AnyHashable.init) }

    func invalidateCache() {
        cacheLock.lock()
        cachedStamp = nil
        cachedValue = nil
        cacheLock.unlock()
    }

    func load() -> Load {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return .missing
        } catch {
            return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
        }
        guard let value = try? JSONDecoder().decode(Value.self, from: data) else { return .unreadable }
        #if DEBUG
        cacheLock.lock()
        _decodeCount += 1
        cacheLock.unlock()
        #endif
        return .value(value)
    }

    /// Cached read keyed by `(inode, size, mtime)`: atomic writes always swap in a new inode, so
    /// repeated main-thread lookups pay one `stat()` instead of reading and JSON-decoding from disk,
    /// while any cross-process update invalidates the cache on the next read.
    func loadCached() -> Load {
        let stamp = fileStamp()
        if let stamp {
            cacheLock.lock()
            if cachedStamp == stamp, let cached = cachedValue {
                cacheLock.unlock()
                return .value(cached)
            }
            cacheLock.unlock()
        } else {
            invalidateCache()
            return .missing
        }
        let loaded = load()
        if case .value(let value) = loaded {
            let afterStamp = fileStamp() ?? stamp
            cacheLock.lock()
            cachedStamp = afterStamp
            cachedValue = value
            cacheLock.unlock()
        } else {
            invalidateCache()
        }
        return loaded
    }

    /// The value on disk now, nil if there is none or it can't be read.
    func read() -> Value? { load().value }

    /// The cached value if unchanged on disk, otherwise decodes and caches it.
    func readCached() -> Value? { loadCached().value }

    /// Read-modify-write under the lock. `change` gets the value on disk (nil if none) and returns
    /// whether to write. Returns `change`'s value only once it is committed: nil when the lock
    /// wasn't had in time, the file can't be read (an unreadable file is never overwritten as if
    /// empty), or the write failed. Then nothing changed on disk.
    func update<R>(timeout: TimeInterval = SharedFileLock.defaultTimeout, _ change: (inout Value?) -> (write: Bool, result: R)) -> R? {
        lock.withLock(timeout: timeout) { () -> R? in
            var value: Value?
            switch load() {
            case .missing: value = nil
            case .value(let stored): value = stored
            case .unreadable:
                Log.w("SharedStateFile", "\(url.lastPathComponent) can't be read; not changing it")
                return nil
            }
            let outcome = change(&value)
            guard outcome.write else { return outcome.result }
            do {
                if let value {
                    try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                    let newStamp = fileStamp()
                    cacheLock.lock()
                    cachedStamp = newStamp
                    cachedValue = value
                    cacheLock.unlock()
                } else {
                    if FileManager.default.fileExists(atPath: url.path) {
                        try FileManager.default.removeItem(at: url)
                    }
                    invalidateCache()
                }
                return outcome.result
            } catch {
                Log.w("SharedStateFile", "Cannot write \(url.lastPathComponent)", error)
                return nil
            }
        } ?? nil
    }

}
