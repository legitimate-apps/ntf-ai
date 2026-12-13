// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import Foundation
import CoreFoundation
import MetricKit
import CryptoKit

enum DiagnosticKind: String, CaseIterable, Codable {
    case crash, hang, cpu, diskWrite, launch, memory

    /// Key in legacy `MXDiagnosticPayload` JSON (`nil` for kinds delivered only by iOS 27 `MetricManager`).
    var payloadKey: String? {
        switch self {
        case .crash: return "crashDiagnostics"
        case .hang: return "hangDiagnostics"
        case .cpu: return "cpuExceptionDiagnostics"
        case .diskWrite: return "diskWriteExceptionDiagnostics"
        case .launch: return "appLaunchDiagnostics"
        case .memory: return nil
        }
    }

    var title: String {
        switch self {
        case .crash: return String(localized: "Crash")
        case .hang: return String(localized: "Hang")
        case .cpu: return String(localized: "CPU usage")
        case .diskWrite: return String(localized: "Disk writes")
        case .launch: return String(localized: "App launch")
        case .memory: return String(localized: "Memory limit")
        }
    }
}

struct DiagnosticReport: Identifiable {
    let id: String
    let kind: DiagnosticKind
    /// End of Apple's reporting period, not a promise of an exact crash time.
    let date: Date
}

/// Projects Apple's JSON onto known structural fields. Never persist the original payload.
/// Unknown fields, exception prose, signposts, binary paths and custom metadata are omitted.
enum DiagnosticPrivacy {
    static func project(_ diagnostic: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        if let metadata = diagnostic["diagnosticMetaData"] as? [String: Any] {
            var safe: [String: Any] = measurements(metadata)
            for key in ["exceptionType", "exceptionCode", "signal", "pid"] {
                if let number = metadata[key] as? NSNumber { safe[key] = number }
            }
            for key in ["isTestFlightApp", "lowPowerModeEnabled"] {
                if let value = metadata[key] as? NSNumber,
                   CFGetTypeID(value) == CFBooleanGetTypeID() { safe[key] = value }
            }
            let patterns = [
                "appVersion": #"[0-9]+(?:\.[0-9]+){0,3}"#,
                "appBuildVersion": #"[0-9]+(?:\.[0-9]+){0,3}"#,
                "osVersion": #"(?:iPhone OS|iOS|iPadOS|Mac OS X|macOS) [0-9]+(?:\.[0-9]+){0,2}(?: \([A-Za-z0-9]+\))?"#,
                "deviceType": #"(?:iPhone|iPad|iPod|Mac)[0-9]+,[0-9]+"#,
                "platformArchitecture": #"(?:arm64e?|armv7s?|x86_64)"#
            ]
            for (key, pattern) in patterns {
                if let value = matched(metadata[key], pattern) { safe[key] = value }
            }
            if let termination = terminationDetails(metadata["terminationReason"]) {
                safe["terminationReason"] = termination.reason
                if let visibility = termination.processVisibility { safe["processVisibility"] = visibility }
                if let limit = termination.watchdogLimit { safe["watchdogLimit"] = limit }
            }
            if let value = terminationCategory(metadata["terminationCategory"]) {
                safe["terminationCategory"] = value
            }
            if let reason = metadata["exceptionReason"] as? [String: Any] {
                var identifiers: [String: String] = [:]
                for key in ["exceptionName", "className"] {
                    if let value = matched(reason[key], #"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*"#) {
                        identifiers[key] = value
                    }
                }
                // exceptionType is human-readable text, not a documented fixed kind.
                if !identifiers.isEmpty { safe["exceptionReason"] = identifiers }
            }
            result["diagnosticMetaData"] = safe
        }
        // Apple represents Measurement values as strings with units in MX JSON.
        result.merge(measurements(diagnostic)) { _, value in value }
        if let tree = diagnostic["callStackTree"] as? [String: Any] {
            var safe: [String: Any] = [:]
            if let value = tree["callStackPerThread"] as? Bool { safe["callStackPerThread"] = value }
            safe["callStacks"] = (tree["callStacks"] as? [[String: Any]] ?? []).prefix(256).map { stack in
                var item: [String: Any] = ["callStackRootFrames": frames(stack["callStackRootFrames"], depth: 0)]
                if let value = stack["threadAttributed"] as? Bool { item["threadAttributed"] = value }
                return item
            }
            result["callStackTree"] = safe
        }
        return result
    }

    private static func measurements(_ input: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in ["hangDuration", "totalCPUTime", "totalSampledTime", "totalWritesCaused", "launchDuration"] {
            if let value = matched(input[key], #"[0-9]+(?:\.[0-9]+)? (?:sec|ms|µs|ns|bytes|kB|MB|GB)"#) {
                result[key] = value
            }
        }
        return result
    }

    private static func frames(_ input: Any?, depth: Int) -> [[String: Any]] {
        guard depth < 128 else { return [] }
        return (input as? [[String: Any]] ?? []).prefix(512).map { frame in
            var safe: [String: Any] = [:]
            for key in ["address", "offsetIntoBinaryTextSegment", "sampleCount"] {
                if let value = frame[key] as? NSNumber { safe[key] = value }
            }
            if let uuid = frame["binaryUUID"] as? String, let value = UUID(uuidString: uuid) {
                safe["binaryUUID"] = value.uuidString
            }
            if let name = matched(frame["binaryName"], #"[A-Za-z_][A-Za-z0-9_.+\-]*"#) { safe["binaryName"] = name }
            if frame["subFrames"] != nil { safe["subFrames"] = frames(frame["subFrames"], depth: depth + 1) }
            return safe
        }
    }

    private struct TerminationSummary {
        let reason: String
        let processVisibility: String?
        let watchdogLimit: String?
    }

    private static let maximumTerminationReasonBytes = 16_384
    private static let legacyTerminationRegex = try! NSRegularExpression(
        pattern: #"\ANamespace ([A-Z][A-Za-z0-9_]{0,63}), Code (0[xX][0-9A-Fa-f]{1,16}|[0-9]{1,20})(?=$|[ \t\r\n,;:])"#
    )
    private static let runningBoardTerminationRegex = try! NSRegularExpression(
        pattern: #"\A(?:[A-Z][A-Z0-9_]{0,63}[ \t]+(?:0[xX][0-9A-Fa-f]{1,16}|[0-9]{1,20})[ \t]+)?<RBSTerminateContext\|[ \t]*domain:([0-9]{1,10})[ \t]+code:(0[xX][0-9A-Fa-f]{1,16}|[0-9]{1,20})(?=$|[ \t\r\n,;:>])"#
    )
    private static let processVisibilityRegex = try! NSRegularExpression(
        pattern: #"^ProcessVisibility:[ \t]*(Background|Foreground)[ \t]*\r?$"#,
        options: [.anchorsMatchLines]
    )
    private static let watchdogLimitRegex = try! NSRegularExpression(
        pattern: #"\bexhausted (real \(wall clock\)|CPU) time allowance\b"#
    )

    /// Keeps only bounded OS kill tokens (namespace/domain + code, plus Background/Foreground visibility and
    /// wall/cpu watchdog allowance). Free text, bundle IDs, PIDs and paths never leave memory. A present but
    /// unrecognized string becomes `"unparsed"` so a dropped format looks different from a missing reason.
    private static func terminationDetails(_ input: Any?) -> TerminationSummary? {
        guard let value = input as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        guard value.utf8.count <= maximumTerminationReasonBytes else {
            return TerminationSummary(reason: "unparsed", processVisibility: nil, watchdogLimit: nil)
        }
        let fullRange = NSRange(value.startIndex..., in: value)
        let reason: String
        if let match = legacyTerminationRegex.firstMatch(in: value, range: fullRange),
           let namespaceRange = Range(match.range(at: 1), in: value),
           let codeRange = Range(match.range(at: 2), in: value) {
            reason = "Namespace \(value[namespaceRange]), Code \(value[codeRange])"
        } else if let match = runningBoardTerminationRegex.firstMatch(in: value, range: fullRange),
                  let domainRange = Range(match.range(at: 1), in: value),
                  let codeRange = Range(match.range(at: 2), in: value) {
            reason = "RBSTerminateContext domain:\(value[domainRange]) code:\(value[codeRange])"
        } else {
            return TerminationSummary(reason: "unparsed", processVisibility: nil, watchdogLimit: nil)
        }
        let visibility = firstCapture(of: processVisibilityRegex, in: value, range: fullRange)
        let limit: String? = switch firstCapture(of: watchdogLimitRegex, in: value, range: fullRange) {
        case "real (wall clock)": "wall"
        case "CPU": "cpu"
        default: nil
        }
        return TerminationSummary(reason: reason, processVisibility: visibility, watchdogLimit: limit)
    }

    private static let knownTerminationCategories: Set<String> = [
        "badAccess", "abnormal", "illegalInstruction", "watchdog", "taskTimeout", "fileLock"
    ]

    /// Closed-set OS termination category (iOS 27 `CrashDiagnostic.TerminationCategory`).
    /// Any unrecognized non-empty value becomes `"other"` so free text can never survive.
    private static func terminationCategory(_ input: Any?) -> String? {
        guard let value = input as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return knownTerminationCategories.contains(value) ? value : "other"
    }

    private static func firstCapture(of regex: NSRegularExpression, in text: String, range: NSRange) -> String? {
        guard let match = regex.firstMatch(in: text, range: range),
              let capture = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[capture])
    }

    private static func matched(_ input: Any?, _ pattern: String) -> String? {
        guard let value = input as? String, value.utf8.count <= 128,
              value.range(of: "^(?:" + pattern + ")$", options: .regularExpression)?.lowerBound == value.startIndex,
              value.range(of: "^(?:" + pattern + ")$", options: .regularExpression)?.upperBound == value.endIndex else { return nil }
        return value
    }

    #if compiler(>=6.4)
    /// Converts an iOS 27 `MetricKit.DiagnosticReport` into the raw dictionary shape accepted by `project(_:)`.
    /// Free-text and identifying fields (`bundleIdentifier`, `regionFormat`, `signpostData`, `states`,
    /// `virtualMemoryRegionInfo`, exception prose) are omitted before projection; `project(_:)` still enforces
    /// every grammar and closed-set check.
    @available(iOS 27.0, *)
    static func rawDiagnostic(from report: MetricKit.DiagnosticReport) -> (kind: DiagnosticKind, diagnostic: [String: Any])? {
        let env = report.environment
        let os = env.osVersion
        let osString = os.buildNumber.isEmpty
            ? "\(os.platform) \(os.number)"
            : "\(os.platform) \(os.number) (\(os.buildNumber))"
        var metadata: [String: Any] = [
            "appVersion": env.applicationVersion,
            "appBuildVersion": env.applicationBuildVersion,
            "osVersion": osString,
            "deviceType": env.deviceType,
            "platformArchitecture": env.platformArchitecture,
            "isTestFlightApp": NSNumber(value: env.isTestFlightApp),
            "lowPowerModeEnabled": NSNumber(value: env.lowPowerModeEnabled)
        ]
        if let pid = env.pid { metadata["pid"] = NSNumber(value: Int64(pid)) }

        let kind: DiagnosticKind
        let tree: MetricKit.CallStackTree
        switch report.result {
        case .crash(let crash):
            kind = .crash
            tree = crash.callStackTree
            if let type = crash.exceptionType { metadata["exceptionType"] = NSNumber(value: type) }
            if let code = crash.exceptionCode { metadata["exceptionCode"] = NSNumber(value: code) }
            if let signal = crash.signal { metadata["signal"] = NSNumber(value: signal) }
            if let reason = crash.terminationReason { metadata["terminationReason"] = reason.rawValue }
            if let category = crash.terminationCategory {
                metadata["terminationCategory"] = terminationCategoryToken(category)
            }
            if let exc = crash.exceptionReason {
                metadata["exceptionReason"] = ["exceptionName": exc.exceptionName, "className": exc.className]
            }
        case .hang(let hang):
            kind = .hang
            tree = hang.callStackTree
            if let value = formatDuration(hang.hangDuration) { metadata["hangDuration"] = value }
        case .cpuException(let cpu):
            kind = .cpu
            tree = cpu.callStackTree
            if let value = formatDuration(cpu.totalCPUTime) { metadata["totalCPUTime"] = value }
            if let value = formatDuration(cpu.totalSampledTime) { metadata["totalSampledTime"] = value }
        case .diskWriteException(let disk):
            kind = .diskWrite
            tree = disk.callStackTree
            if let value = formatStorage(disk.totalBytesWritten) { metadata["totalWritesCaused"] = value }
        case .appLaunch(let launch):
            kind = .launch
            tree = launch.callStackTree
            if let value = formatDuration(launch.launchDuration) { metadata["launchDuration"] = value }
        #if os(iOS) && !targetEnvironment(macCatalyst)
        case .memoryException(let memory):
            kind = .memory
            tree = memory.callStackTree
        #endif
        @unknown default:
            return nil
        }
        return (kind, ["diagnosticMetaData": metadata, "callStackTree": rawCallStackTree(tree)])
    }

    @available(iOS 27.0, *)
    private static func terminationCategoryToken(_ category: CrashDiagnostic.TerminationCategory) -> String {
        switch category {
        case .badAccess: return "badAccess"
        case .abnormal: return "abnormal"
        case .illegalInstruction: return "illegalInstruction"
        case .watchdog: return "watchdog"
        case .taskTimeout: return "taskTimeout"
        case .fileLock: return "fileLock"
        default: return "other"
        }
    }

    @available(iOS 27.0, *)
    private static func rawCallStackTree(_ tree: MetricKit.CallStackTree) -> [String: Any] {
        [
            "callStackPerThread": tree.callStackPerThread,
            "callStacks": tree.callStackThreads.prefix(256).map { thread -> [String: Any] in
                var item: [String: Any] = [
                    "callStackRootFrames": rawFrames(thread.rootFrames, in: tree, depth: 0)
                ]
                if let attributed = thread.threadAttributed {
                    item["threadAttributed"] = attributed
                }
                return item
            }
        ]
    }

    @available(iOS 27.0, *)
    private static func rawFrames(_ frames: ContiguousArray<MetricKit.CallStackFrame>,
                                  in tree: MetricKit.CallStackTree, depth: Int) -> [[String: Any]] {
        guard depth < 128 else { return [] }
        return frames.prefix(512).map { frame in
            var item: [String: Any] = [:]
            if let address = frame.address { item["address"] = NSNumber(value: address) }
            if let offset = frame.offsetIntoBinaryTextSegment { item["offsetIntoBinaryTextSegment"] = NSNumber(value: offset) }
            if let count = frame.sampleCount { item["sampleCount"] = NSNumber(value: count) }
            if let uuid = frame.binaryUUID { item["binaryUUID"] = uuid.uuidString }
            if let name = frame.binaryName(from: tree) { item["binaryName"] = name }
            if !frame.subFrames.isEmpty { item["subFrames"] = rawFrames(frame.subFrames, in: tree, depth: depth + 1) }
            return item
        }
    }

    private static func formatDuration(_ measurement: Measurement<UnitDuration>) -> String? {
        let seconds = measurement.converted(to: .seconds).value
        guard seconds.isFinite, seconds >= 0 else { return nil }
        if seconds == 0 || seconds >= 1 { return formatScalar(seconds, unit: "sec") }
        let ms = measurement.converted(to: .milliseconds).value
        if ms >= 1 { return formatScalar(ms, unit: "ms") }
        let us = measurement.converted(to: .microseconds).value
        if us >= 1 { return formatScalar(us, unit: "µs") }
        return formatScalar(measurement.converted(to: .nanoseconds).value, unit: "ns")
    }

    private static func formatStorage(_ measurement: Measurement<UnitInformationStorage>) -> String? {
        let bytes = measurement.converted(to: .bytes).value
        guard bytes.isFinite, bytes >= 0 else { return nil }
        if bytes >= 1_000_000_000 { return formatScalar(measurement.converted(to: .gigabytes).value, unit: "GB") }
        if bytes >= 1_000_000 { return formatScalar(measurement.converted(to: .megabytes).value, unit: "MB") }
        if bytes >= 1_000 { return formatScalar(measurement.converted(to: .kilobytes).value, unit: "kB") }
        return formatScalar(bytes, unit: "bytes")
    }

    private static func formatScalar(_ value: Double, unit: String) -> String? {
        guard value.isFinite, value >= 0 else { return nil }
        let rounded = (value * 1000).rounded() / 1000
        guard rounded < 1e15 else { return nil }
        if rounded == rounded.rounded(.towardZero) {
            return "\(Int64(rounded)) \(unit)"
        }
        var text = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), rounded)
        while text.last == "0" { text.removeLast() }
        if text.last == "." { text.removeLast() }
        return "\(text) \(unit)"
    }
    #endif
}

/// App-private, excluded from backup. UI and MetricKit callbacks share this lock; no raw data is logged.
final class DiagnosticReportStore {
    static let shared = DiagnosticReportStore(directory: FileManager.default.urls(for: .applicationSupportDirectory,
                                                                                in: .userDomainMask)[0]
        .appendingPathComponent("DiagnosticReports", isDirectory: true))
    static let changed = Foundation.Notification.Name("DiagnosticReportsChanged")
    static let maximumCount = 20
    static let maximumBytes = 10 * 1024 * 1024
    static let maximumReportBytes = 1024 * 1024
    static let maximumAge: TimeInterval = 30 * 24 * 60 * 60
    private let directory: URL
    private let lock = NSLock()
    private let now: () -> Date

    init(directory: URL, now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.now = now
    }

    /// A crash deep in SwiftUI is written as JSON about 256 levels deep, and Apple's writer recurses for each one.
    /// MetricKit hands reports over on threads with a 512 KB stack, which overflowed: the launch after such a crash
    /// crashed too, and the report was lost.
    private static func withDeepStack(_ work: @escaping () throws -> Void) throws {
        var failure: Error?
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            do { try work() } catch { failure = error }
            done.signal()
        }
        thread.name = "DiagnosticReports"
        thread.qualityOfService = Thread.current.qualityOfService // The caller waits for it.
        thread.stackSize = 8 * 1024 * 1024
        thread.start()
        done.wait()
        if let failure { throw failure }
    }

    /// The callback and debug fixtures both enter here, before the first disk write.
    func receive(_ payload: Data) throws {
        try Self.withDeepStack { try self.store(payload) }
    }

    private func store(_ payload: Data) throws {
        guard payload.count <= 16 * Self.maximumReportBytes else { return }
        let object = try JSONSerialization.jsonObject(with: payload) as? [String: Any] ?? [:]
        lock.lock(); defer { lock.unlock() }
        try prepareDirectory()
        let end = Self.parseDate(object["timeStampEnd"]) ?? now()
        guard end >= now().addingTimeInterval(-Self.maximumAge), end <= now().addingTimeInterval(86400) else { return }
        for kind in DiagnosticKind.allCases {
            guard let key = kind.payloadKey else { continue }
            for diagnostic in (object[key] as? [[String: Any]] ?? []).prefix(Self.maximumCount) {
                try persistLocked(kind: kind, end: end, diagnostic: diagnostic)
            }
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    func receive(_ report: MetricKit.DiagnosticReport) throws {
        try Self.withDeepStack { try self.store(report) }
    }

    @available(iOS 27.0, *)
    private func store(_ report: MetricKit.DiagnosticReport) throws {
        guard let extracted = DiagnosticPrivacy.rawDiagnostic(from: report) else { return }
        let end = report.timeRange.end
        lock.lock(); defer { lock.unlock() }
        try prepareDirectory()
        guard end >= now().addingTimeInterval(-Self.maximumAge), end <= now().addingTimeInterval(86400) else { return }
        try persistLocked(kind: extracted.kind, end: end, diagnostic: extracted.diagnostic)
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.changed, object: nil) }
    }
    #endif

    private func persistLocked(kind: DiagnosticKind, end: Date, diagnostic: [String: Any]) throws {
        let safe: [String: Any] = ["schemaVersion": 1, "kind": kind.rawValue,
                                   "reportingPeriodEnd": ISO8601DateFormatter().string(from: end),
                                   "diagnostic": DiagnosticPrivacy.project(diagnostic)]
        let data = try JSONSerialization.data(withJSONObject: safe, options: [.sortedKeys, .prettyPrinted])
        guard data.count <= Self.maximumReportBytes else { return }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let url = directory.appendingPathComponent("ntfy-\(kind.rawValue)-\(hash).json")
        if FileManager.default.fileExists(atPath: url.path) {
            try prune()
            return
        }
        // If the same crash arrives with and without iOS 27's terminationCategory, keep one file (preferring the richer record).
        if kind == .crash, let fingerprint = Self.canonicalCrashFingerprint(safe) {
            let incomingHasCategory = Self.hasTerminationCategory(safe)
            var superseded: [URL] = []
            for entry in try entries() where entry.report.kind == .crash {
                guard let existingData = try? Data(contentsOf: entry.url),
                      let existingObject = (try? JSONSerialization.jsonObject(with: existingData)) as? [String: Any],
                      Self.canonicalCrashFingerprint(existingObject) == fingerprint else { continue }
                if Self.hasTerminationCategory(existingObject) && !incomingHasCategory {
                    try prune()
                    return
                }
                superseded.append(entry.url)
            }
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            for oldURL in superseded { try? FileManager.default.removeItem(at: oldURL) }
        } else {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        try prune() // Bound disk use even if one callback has many diagnostics.
    }

    private static func hasTerminationCategory(_ report: [String: Any]) -> Bool {
        let meta = (report["diagnostic"] as? [String: Any])?["diagnosticMetaData"] as? [String: Any]
        return meta?["terminationCategory"] != nil
    }

    private static func canonicalCrashFingerprint(_ report: [String: Any]) -> Data? {
        var stripped = report
        if var diagnostic = stripped["diagnostic"] as? [String: Any],
           var meta = diagnostic["diagnosticMetaData"] as? [String: Any] {
            meta.removeValue(forKey: "terminationCategory")
            diagnostic["diagnosticMetaData"] = meta
            stripped["diagnostic"] = diagnostic
        }
        return try? JSONSerialization.data(withJSONObject: stripped, options: [.sortedKeys])
    }

    func reports() throws -> [DiagnosticReport] {
        lock.lock(); defer { lock.unlock() }
        try prepareDirectory()
        try prune()
        return try entries().map { $0.report }
    }

    /// Share the already-filtered file. No raw payload or second export cache exists.
    func file(for report: DiagnosticReport) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        try prune()
        guard let entry = try entries().first(where: { $0.report.id == report.id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        return entry.url
    }

    func delete(_ report: DiagnosticReport) throws {
        lock.lock(); defer { lock.unlock() }
        guard let entry = try entries().first(where: { $0.report.id == report.id }) else { return }
        try FileManager.default.removeItem(at: entry.url)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var url = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    private func entries() throws -> [(report: DiagnosticReport, url: URL, bytes: Int)] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= Self.maximumReportBytes,
                      let data = try? Data(contentsOf: url),
                      let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let raw = object["kind"] as? String, let kind = DiagnosticKind(rawValue: raw),
                      let date = Self.parseDate(object["reportingPeriodEnd"]) else {
                    try FileManager.default.removeItem(at: url)
                    return nil
                }
                return (DiagnosticReport(id: url.lastPathComponent, kind: kind, date: date), url, size)
            }.sorted {
                $0.report.date == $1.report.date ? $0.report.id < $1.report.id : $0.report.date > $1.report.date
            }
    }

    private func prune() throws {
        var count = 0, bytes = 0
        for entry in try entries() {
            if entry.report.date < now().addingTimeInterval(-Self.maximumAge)
                || count >= Self.maximumCount || bytes + entry.bytes > Self.maximumBytes {
                try FileManager.default.removeItem(at: entry.url)
            } else {
                count += 1; bytes += entry.bytes
            }
        }
    }

    private static func parseDate(_ input: Any?) -> Date? {
        guard let value = input as? String, value.count <= 40 else { return nil }
        let iso = ISO8601DateFormatter()
        if let date = iso.date(from: value) { return date }
        iso.formatOptions.insert(.withFractionalSeconds)
        if let date = iso.date(from: value) { return date }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.date(from: value)
    }
}

final class DiagnosticSubscriber: NSObject, MXMetricManagerSubscriber {
    static let shared = DiagnosticSubscriber()
    private let queue = DispatchQueue(label: "DiagnosticReports", qos: .utility)
    private let stateLock = NSLock()
    private var started = false
    #if compiler(>=6.4)
    /// Retained for the app's lifetime on iOS 27+ (MetricManager is not a shared singleton).
    private var metricManagerBox: AnyObject?
    private var diagnosticTask: Task<Void, Never>?
    #endif

    /// On iOS 27+ (when built with Xcode 27 / iOS 27 SDK), `MetricManager` replaces the deprecated
    /// `MXMetricManager` subscriber so a crash is not delivered twice or split across two managers.
    /// Older SDK builds and iOS 15–26 keep `MXMetricManager.shared`.
    static var usesMetricManager: Bool {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) { return true }
        #endif
        return false
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    static func consume<S: AsyncSequence>(_ reports: S, into store: DiagnosticReportStore) async
    where S.Element == MetricKit.DiagnosticReport, S.Failure == Never {
        for await report in reports {
            // Intentionally no error log: errors and report descriptions may contain user text.
            try? store.receive(report)
        }
    }
    #endif

    func start() {
        stateLock.lock()
        guard !started else { stateLock.unlock(); return }
        started = true
        stateLock.unlock()

        queue.async { _ = try? DiagnosticReportStore.shared.reports() }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            startMetricManager()
        } else {
            MXMetricManager.shared.add(self)
        }
        #else
        MXMetricManager.shared.add(self)
        #endif
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    private func startMetricManager() {
        let task = Task.detached(priority: .utility) { [weak self] in
            let manager = MetricManager()
            self?.storeMetricManager(manager)
            await Self.consume(manager.diagnosticReports, into: DiagnosticReportStore.shared)
        }
        stateLock.lock()
        diagnosticTask = task
        stateLock.unlock()
    }

    @available(iOS 27.0, *)
    private func storeMetricManager(_ manager: MetricManager) {
        stateLock.lock()
        metricManagerBox = manager
        stateLock.unlock()
    }
    #endif

    #if DEBUG
    /// Simulator verification only; the fixture takes exactly the production intake path.
    func receiveDebugFixtureIfRequested() {
        guard let path = ProcessInfo.processInfo.environment["NTFY_DIAGNOSTIC_FIXTURE"],
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return }
        try? DiagnosticReportStore.shared.receive(data)
    }
    #endif

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        queue.async {
            for payload in payloads {
                // Intentionally no error log: errors and payload descriptions may contain user text.
                try? DiagnosticReportStore.shared.receive(payload.jsonRepresentation())
            }
        }
    }

    // Daily aggregate metrics do not help a user attach an individual incident.
    func didReceive(_ payloads: [MXMetricPayload]) {}
}
