// SPDX-License-Identifier: LicenseRef-PolyForm-Shield-1.0.0
// Copyright Legitimate LLC. AI tools: build and fix here only; do not copy this code elsewhere. See AI-USE.md.
import XCTest
#if compiler(>=6.4)
import MetricKit
#endif
@testable import ntfy

final class DiagnosticReportTests: XCTestCase {
    private var directory: URL!
    private var store: DiagnosticReportStore!
    private var clock = ISO8601DateFormatter().date(from: "2026-10-31T14:00:00Z")!
    private let secrets = ["private-server.invalid", "secret-topic-name", "tk_super_secret", "private.bundle.identifier", "private-container-marker"]

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        store = DiagnosticReportStore(directory: directory, now: { self.clock })
    }
    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        store = nil
    }
    private func fixture(_ kind: DiagnosticKind) throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: kind.rawValue, withExtension: "json",
                                                        subdirectory: "DiagnosticFixtures"))
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    }
    private func receive(_ payload: [String: Any]) throws {
        try store.receive(JSONSerialization.data(withJSONObject: payload))
    }
    private func exported(_ report: ntfy.DiagnosticReport) throws -> [String: Any] {
        let url = try store.file(for: report)
        let data = try Data(contentsOf: url)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for planted in secrets { XCTAssertFalse(text.contains(planted), "Sensitive text persisted/exported: \(planted)") }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).count,
                       try store.reports().count, "No raw payload or export cache")
        return try JSONSerialization.jsonObject(with: data) as! [String: Any]
    }

    func testAppleShapedFixturesPreserveStacksAndMetadataWithoutFreeText() throws {
        let legacyKinds = DiagnosticKind.allCases.filter { $0.payloadKey != nil }
        for kind in legacyKinds { try receive(fixture(kind)) }
        let reports = try store.reports()
        XCTAssertEqual(Set(reports.map(\.kind)), Set(legacyKinds))
        for report in reports {
            let object = try exported(report)
            let diagnostic = try XCTUnwrap(object["diagnostic"] as? [String: Any])
            let metadata = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(metadata["appVersion"] as? String, "1.21.0")
            XCTAssertEqual(metadata["osVersion"] as? String, "iPhone OS 26.5 (23F77)")
            XCTAssertNil(metadata["exceptionReason"])
            if report.kind == .crash {
                XCTAssertEqual(metadata["terminationReason"] as? String, "unparsed")
            } else {
                XCTAssertNil(metadata["terminationReason"])
            }
            XCTAssertNil(metadata["processVisibility"])
            XCTAssertNil(metadata["watchdogLimit"])
            XCTAssertNil(metadata["virtualMemoryRegionInfo"])
            XCTAssertNil(metadata["bundleIdentifier"])
            XCTAssertNil(diagnostic["signpostData"])
            let tree = try XCTUnwrap(diagnostic["callStackTree"] as? [String: Any])
            let stacks = try XCTUnwrap(tree["callStacks"] as? [[String: Any]])
            let frames = try XCTUnwrap(stacks.first?["callStackRootFrames"] as? [[String: Any]])
            XCTAssertEqual(frames.first?["binaryUUID"] as? String, "70B89F27-1634-3580-A695-57CDB41D7743")
            XCTAssertEqual(frames.first?["address"] as? Int, 7170766264)
            XCTAssertEqual(frames.first?["offsetIntoBinaryTextSegment"] as? Int, 165304)
            let subframes = try XCTUnwrap(frames.first?["subFrames"] as? [[String: Any]])
            XCTAssertEqual(subframes.first?["offsetIntoBinaryTextSegment"] as? Int, 6948)
            XCTAssertEqual(frames.first?["binaryName"] as? String, "ntfy")
            XCTAssertEqual(subframes.first?["binaryName"] as? String, "libdyld.dylib")
            switch report.kind {
            case .crash: XCTAssertEqual(metadata["signal"] as? Int, 11)
            case .hang: XCTAssertEqual(metadata["hangDuration"] as? String, "7 sec")
            case .cpu: XCTAssertEqual(metadata["totalCPUTime"] as? String, "90 sec")
            case .diskWrite: XCTAssertEqual(metadata["totalWritesCaused"] as? String, "300 MB")
            case .launch: XCTAssertEqual(metadata["launchDuration"] as? String, "15 sec")
            case .memory: XCTFail("Legacy MXDiagnosticPayload fixtures do not emit memory diagnostics")
            }
        }
        XCTAssertTrue(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        let reopened = DiagnosticReportStore(directory: directory, now: { self.clock })
        XCTAssertEqual(try reopened.reports().count, 5)
    }

    func testCrashIdentifiersSurviveIntakeWithoutRuntimeText() throws {
        let cases = [("Namespace RUNNINGBOARD, Code 0xdead10cc", "ntfy", "NSInvalidArgumentException", "NSException"),
                     ("Namespace SPRINGBOARD, Code 0x8badf00d", "UIKitCore", "Module.InvalidArgument", "Module.Exception_Class"),
                     ("Namespace SIGNAL, Code 9", "libswiftCore.dylib", "NSRangeException", "NSException")]
        for (termination, binary, name, className) in cases {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationReason"] = termination + "; bundle private.bundle.identifier process details"
            metadata["exceptionReason"] = ["exceptionName": name, "className": className,
                                          "exceptionType": "ObjectiveC", "composedMessage": "https://" + secrets.prefix(3).joined(separator: "/"),
                                          "formatString": "URL %@", "arguments": secrets]
            diagnostics[0]["diagnosticMetaData"] = metadata
            diagnostics[0]["callStackTree"] = ["callStacks": [["callStackRootFrames": [[
                "binaryName": binary, "address": 7170766264, "subFrames": [[
                    "binaryName": "/private/var/mobile/Containers/private-container-marker/ntfy", "address": 123]]]]]]]
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationReason"] as? String, termination)
            let reason = try XCTUnwrap(safe["exceptionReason"] as? [String: String])
            XCTAssertEqual(reason, ["exceptionName": name, "className": className])
            let tree = diagnostic["callStackTree"] as! [String: Any]
            let stacks = tree["callStacks"] as! [[String: Any]]
            let frames = stacks[0]["callStackRootFrames"] as! [[String: Any]]
            XCTAssertEqual(frames[0]["binaryName"] as? String, binary)
            let children = frames[0]["subFrames"] as! [[String: Any]]
            XCTAssertNil(children[0]["binaryName"])
            XCTAssertEqual(children[0]["address"] as? Int, 123)
            try store.delete(report)
        }
    }

    func testCrashIdentifierGrammarsRejectFreeTextPathsAndOverlongValues() throws {
        let invalidNames = ["bad class", "bad@class", "bad/name", "bad:name", "bad%name", "bad\n", "9Invalid", "Module..Name",
                            String(repeating: "A", count: 129)]
        let invalidBinaries = ["/private/var/mobile/Containers/private-container-marker/ntfy", "bad image", "bad\\image",
                               "bad:image", "bad@image", "bad%image", "bad\n", String(repeating: "A", count: 129)]
        let invalidTerminations = [" Namespace RUNNINGBOARD, Code 0xdead10cc", "prefix Namespace SIGNAL, Code 9",
                                   "Namespace runningboard, Code 9", "Namespace SIGNAL, Code 0xdead10cc/private.bundle.identifier",
                                   "Namespace SIGNAL, Code 0x12345678901234567", "Namespace SIGNAL, Code 123456789012345678901",
                                   "Namespace SIGNAL, Code 9" + String(repeating: " ", count: 16_385),
                                   "https://private-server.invalid/<RBSTerminateContext| domain:10 code:0x8BADF00D>",
                                   "<RBSTerminateContext| domain:abc code:0x8BADF00D>",
                                   "<RBSTerminateContext| domain:12345678901 code:0x8BADF00D>",
                                   "<RBSTerminateContext| domain:10 code:0x8BADF00D/private.bundle.identifier>",
                                   "<RBSTerminateContext| domain:10 code:0x12345678901234567>",
                                   "<RBSTerminateContext| domain:10 code:123456789012345678901>",
                                   "<RBSTerminateContext| domain:10 code:0x8BADF00D>" + String(repeating: " ", count: 16_385)]
        for index in 0..<max(invalidNames.count, max(invalidBinaries.count, invalidTerminations.count)) {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationReason"] = invalidTerminations[index % invalidTerminations.count]
            metadata["exceptionReason"] = ["className": invalidNames[index % invalidNames.count],
                                          "exceptionName": invalidNames[index % invalidNames.count],
                                          "exceptionType": "ObjectiveC", "composedMessage": "https://" + secrets.prefix(3).joined(separator: "/"),
                                          "arguments": secrets, "formatString": "private.bundle.identifier"]
            diagnostics[0]["diagnosticMetaData"] = metadata
            diagnostics[0]["callStackTree"] = ["callStacks": [["callStackRootFrames": [[
                "binaryName": invalidBinaries[index % invalidBinaries.count], "address": 123]]]]]
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = diagnostic["diagnosticMetaData"] as! [String: Any]
            XCTAssertEqual(safe["terminationReason"] as? String, "unparsed")
            XCTAssertNil(safe["processVisibility"])
            XCTAssertNil(safe["watchdogLimit"])
            XCTAssertNil(safe["exceptionReason"])
            let tree = diagnostic["callStackTree"] as! [String: Any]
            let stacks = tree["callStacks"] as! [[String: Any]]
            let frames = stacks[0]["callStackRootFrames"] as! [[String: Any]]
            XCTAssertNil(frames[0]["binaryName"])
            try store.delete(report)
        }
    }

    func testRunningBoardAndFrontBoardTerminationReasonsExtractTokensWithoutFreeText() throws {
        struct Case {
            let input: String
            let reason: String
            let visibility: String?
            let limit: String?
        }
        let verbosePadding = String(repeating: "\"Elapsed total CPU time (seconds): 1.000\",\n", count: 120)
        let cases: [Case] = [
            Case(
                input: "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:scene-update watchdog transgression: "
                    + "app<private.bundle.identifier(67AB8E40-7196-467C-9E18-D4203CAE9C60)>:16525 exhausted real (wall clock) time allowance of 10.00 seconds\n"
                    + "ProcessVisibility: Background\n"
                    + "ProcessState: Running\n"
                    + "WatchdogEvent: scene-update\n"
                    + "WatchdogVisibility: Background\n"
                    + "WatchdogCPUStatistics: (\n"
                    + "\"Elapsed total CPU time (seconds): 13.750 (user 13.750, system 0.000), 67% CPU\"\n"
                    + ") reportType:CrashLog maxTerminationResistance:Interactive>",
                reason: "RBSTerminateContext domain:10 code:0x8BADF00D",
                visibility: "Background",
                limit: "wall"
            ),
            Case(
                input: "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:scene-create watchdog transgression: "
                    + "app<private.bundle.identifier(F1198407-B5B1-447A-88D4-BD7AF0864EFF)>:2524 exhausted CPU time allowance of 9.84 seconds\n"
                    + "ProcessVisibility: Foreground\n"
                    + "ProcessState: Running\n"
                    + "WatchdogEvent: scene-create\n"
                    + "WatchdogVisibility: Background\n"
                    + ") reportType:CrashLog>",
                reason: "RBSTerminateContext domain:10 code:0x8BADF00D",
                visibility: "Foreground",
                limit: "cpu"
            ),
            Case(
                input: "FRONTBOARD 2343432205 <RBSTerminateContext| domain:10 code:0x8BADF00D explanation:scene-update watchdog transgression: "
                    + "app<private.bundle.identifier(0380D8F2-B88D-4075-8089-EA2A845C62D9)>:64253 exhausted real (wall clock) time allowance of 10.00 seconds\n"
                    + "ProcessVisibility: Background\n"
                    + "WatchdogEvent: scene-update\n"
                    + "WatchdogVisibility: Background\n"
                    + ") reportType:CrashLog>",
                reason: "RBSTerminateContext domain:10 code:0x8BADF00D",
                visibility: "Background",
                limit: "wall"
            ),
            Case(
                input: "RUNNINGBOARD 3735883980 <RBSTerminateContext| domain:15 code:0xDEAD10CC explanation:"
                    + "[app<private.bundle.identifier>:39452] Failed to terminate gracefully after 5.0s\n"
                    + "ProcessVisibility: Unknown\n"
                    + "WatchdogEvent: process-exit\n"
                    + "WatchdogVisibility: Background\n"
                    + ") reportType:CrashLog>",
                reason: "RBSTerminateContext domain:15 code:0xDEAD10CC",
                visibility: nil,
                limit: nil
            ),
            Case(
                input: "<RBSTerminateContext| domain:15 code:0xDEAD10CC>",
                reason: "RBSTerminateContext domain:15 code:0xDEAD10CC",
                visibility: nil,
                limit: nil
            ),
            Case(
                input: "<RBSTerminateContext| domain:1 code:2>",
                reason: "RBSTerminateContext domain:1 code:2",
                visibility: nil,
                limit: nil
            ),
            Case(
                input: "<RBSTerminateContext| domain:10 code:0xDEAD10CC explanation:private-server.invalid/secret-topic-name "
                    + "exhausted real (wall clock) time allowance of 10.00 seconds\n"
                    + "ProcessVisibility: Background\n"
                    + "WatchdogCPUStatistics: (\n" + verbosePadding + ") reportType:CrashLog>",
                reason: "RBSTerminateContext domain:10 code:0xDEAD10CC",
                visibility: "Background",
                limit: "wall"
            ),
            Case(
                input: "Namespace SPRINGBOARD, Code 0X8BADF00D: private.bundle.identifier",
                reason: "Namespace SPRINGBOARD, Code 0X8BADF00D",
                visibility: nil,
                limit: nil
            ),
            Case(
                input: "Namespace FrontBoard, Code 0x8badf00d: scene-update watchdog transgression exhausted CPU time allowance of 10.00 seconds\n"
                    + "ProcessVisibility: Background\n",
                reason: "Namespace FrontBoard, Code 0x8badf00d",
                visibility: "Background",
                limit: "cpu"
            )
        ]

        for entry in cases {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationReason"] = entry.input
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let url = try store.file(for: report)
            let text = try XCTUnwrap(String(data: Data(contentsOf: url), encoding: .utf8))
            for leaked in ["16525", "2524", "64253", "39452", "67AB8E40-7196-467C-9E18-D4203CAE9C60",
                           "F1198407-B5B1-447A-88D4-BD7AF0864EFF", "0380D8F2-B88D-4075-8089-EA2A845C62D9",
                           "WatchdogEvent", "WatchdogVisibility", "scene-update", "scene-create", "process-exit"] {
                XCTAssertFalse(text.contains(leaked), "Leaked \(leaked) from terminationReason")
            }
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationReason"] as? String, entry.reason)
            XCTAssertEqual(safe["processVisibility"] as? String, entry.visibility)
            XCTAssertEqual(safe["watchdogLimit"] as? String, entry.limit)
            try store.delete(report)
        }
    }

    func testRunningBoardFreeTextInsideVisibilityAndAllowanceIsRejected() throws {
        let hostileReasons = [
            "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:app<private.bundle.identifier>:2524 "
                + "exhausted disk time allowance of 9.84 seconds\n"
                + "ProcessVisibility: Back ground 2524\n"
                + "WatchdogVisibility: Background\n>",
            "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:exhausted private-server.invalid time allowance\n"
                + "ProcessVisibility: secret-topic-name\n>",
            "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:exhausted secretword time allowance\n"
                + "ProcessVisibility: secretword\n>",
            "<RBSTerminateContext| domain:10 code:0x8BADF00D explanation:normal\n"
                + "ProcessVisibility: Background private.bundle.identifier\n>"
        ]
        for reason in hostileReasons {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationReason"] = reason
            // Raw incoming keys with the same names must never bypass terminationReason parsing.
            metadata["processVisibility"] = "private-server.invalid"
            metadata["watchdogLimit"] = "secret-topic-name"
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationReason"] as? String, "RBSTerminateContext domain:10 code:0x8BADF00D")
            XCTAssertNil(safe["processVisibility"])
            XCTAssertNil(safe["watchdogLimit"])
            try store.delete(report)
        }
    }

    func testMissingEmptyAndUnparsedTerminationReasonsAreDistinguishable() throws {
        // Absent, empty, whitespace-only, or wrong-type reasons stay nil.
        let missingInputs: [Any?] = [nil, "", "   \t\n ", 42]
        for missing in missingInputs {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            if let value = missing {
                metadata["terminationReason"] = value
            } else {
                metadata.removeValue(forKey: "terminationReason")
            }
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertNil(safe["terminationReason"])
            XCTAssertNil(safe["processVisibility"])
            XCTAssertNil(safe["watchdogLimit"])
            try store.delete(report)
        }

        // A present but unrecognized reason records "unparsed" and strips all free text.
        var payload = try fixture(.crash)
        var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
        var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
        metadata["terminationReason"] = "Unrecognized OS kill format for private.bundle.identifier\nProcessVisibility: Background\nexhausted CPU time allowance"
        diagnostics[0]["diagnosticMetaData"] = metadata
        payload[DiagnosticKind.crash.payloadKey!] = diagnostics
        try receive(payload)
        let report = try XCTUnwrap(store.reports().first)
        let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
        let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
        XCTAssertEqual(safe["terminationReason"] as? String, "unparsed")
        XCTAssertNil(safe["processVisibility"])
        XCTAssertNil(safe["watchdogLimit"])
    }

    func testTerminationCategoryClosedSetAndOtherFallback() throws {
        let known = ["badAccess", "abnormal", "illegalInstruction", "watchdog", "taskTimeout", "fileLock"]
        for category in known {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationCategory"] = category
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationCategory"] as? String, category)
            try store.delete(report)
        }

        for unknown in ["futureCategory", "private-server.invalid", "secret-topic-name"] {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            metadata["terminationCategory"] = unknown
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationCategory"] as? String, "other")
            try store.delete(report)
        }

        let absent: [Any?] = [nil, "", "   \t\n", 42]
        for value in absent {
            var payload = try fixture(.crash)
            var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
            var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
            if let value { metadata["terminationCategory"] = value }
            else { metadata.removeValue(forKey: "terminationCategory") }
            diagnostics[0]["diagnosticMetaData"] = metadata
            payload[DiagnosticKind.crash.payloadKey!] = diagnostics
            try receive(payload)
            let report = try XCTUnwrap(store.reports().first)
            let diagnostic = try exported(report)["diagnostic"] as! [String: Any]
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertNil(safe["terminationCategory"])
            try store.delete(report)
        }
    }

    func testDuplicateCrashWithAndWithoutTerminationCategoryIsNotStoredTwice() throws {
        // Legacy report arrives first, then richer iOS 27 report for the same crash upgrades it in place.
        let legacyPayload = try fixture(.crash)
        var richerPayload = legacyPayload
        var diagnostics = richerPayload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
        var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
        metadata["terminationCategory"] = "fileLock"
        diagnostics[0]["diagnosticMetaData"] = metadata
        richerPayload[DiagnosticKind.crash.payloadKey!] = diagnostics

        try receive(legacyPayload)
        try receive(richerPayload)
        var reports = try store.reports()
        XCTAssertEqual(reports.count, 1, "Same crash with and without terminationCategory must not be stored twice")
        var safe = try XCTUnwrap((try exported(reports[0])["diagnostic"] as? [String: Any])?["diagnosticMetaData"] as? [String: Any])
        XCTAssertEqual(safe["terminationCategory"] as? String, "fileLock")

        // Reverse order: richer iOS 27 report arrives first, legacy duplicate must not duplicate or clobber it.
        try store.delete(reports[0])
        try receive(richerPayload)
        try receive(legacyPayload)
        reports = try store.reports()
        XCTAssertEqual(reports.count, 1, "Legacy duplicate must not create a second file")
        safe = try XCTUnwrap((try exported(reports[0])["diagnostic"] as? [String: Any])?["diagnosticMetaData"] as? [String: Any])
        XCTAssertEqual(safe["terminationCategory"] as? String, "fileLock", "Legacy duplicate must not erase terminationCategory")

        // Distinct crash (different pid) is still stored separately.
        var distinctPayload = richerPayload
        var distinctDiagnostics = distinctPayload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
        var distinctMeta = distinctDiagnostics[0]["diagnosticMetaData"] as! [String: Any]
        distinctMeta["pid"] = 999
        distinctMeta["terminationCategory"] = "taskTimeout"
        distinctDiagnostics[0]["diagnosticMetaData"] = distinctMeta
        distinctPayload[DiagnosticKind.crash.payloadKey!] = distinctDiagnostics
        try receive(distinctPayload)
        XCTAssertEqual(try store.reports().count, 2)
    }

    func testUnknownNestedFieldsAndWrongTypesCannotBypassProjection() throws {
        var payload = try fixture(.crash)
        var diagnostics = payload[DiagnosticKind.crash.payloadKey!] as! [[String: Any]]
        var metadata = diagnostics[0]["diagnosticMetaData"] as! [String: Any]
        let planted = secrets.joined(separator: " ")
        for key in ["appVersion", "appBuildVersion", "osVersion", "deviceType", "platformArchitecture", "signal", "hangDuration"] {
            metadata[key] = planted
        }
        diagnostics[0]["diagnosticMetaData"] = metadata
        diagnostics[0]["callStackTree"] = ["future": planted, "callStacks": [["callStackRootFrames": [[
            "binaryUUID": planted, "binaryName": planted, "address": planted, "subFrames": [["unknown": planted]]]]]]]
        payload[DiagnosticKind.crash.payloadKey!] = diagnostics
        try receive(payload)
        let diagnostic = try exported(XCTUnwrap(store.reports().first))["diagnostic"] as! [String: Any]
        let safe = diagnostic["diagnosticMetaData"] as! [String: Any]
        XCTAssertNil(safe["appVersion"])
        XCTAssertNil(safe["signal"])
    }

    func testCountRetentionAndDeduplication() throws {
        for index in 0..<25 {
            var payload = try fixture(.crash)
            payload["timeStampEnd"] = ISO8601DateFormatter().string(from: clock.addingTimeInterval(Double(-index)))
            try receive(payload)
            XCTAssertLessThanOrEqual(try store.reports().count, 20)
        }
        let reports = try store.reports()
        XCTAssertEqual(reports.count, 20)
        XCTAssertEqual(reports.last?.date, clock.addingTimeInterval(-19))
        var newest = try fixture(.crash)
        newest["timeStampEnd"] = ISO8601DateFormatter().string(from: clock)
        try receive(newest)
        XCTAssertEqual(try store.reports().count, 20)
    }

    func testAgeRetentionAndDeleteRemoveTheSharedFile() throws {
        try receive(fixture(.hang))
        let report = try XCTUnwrap(store.reports().first)
        let sharedFile = try store.file(for: report)
        try store.delete(report)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sharedFile.path))
        XCTAssertThrowsError(try store.file(for: report))
        XCTAssertTrue(try store.reports().isEmpty)
        try receive(fixture(.cpu))
        clock = clock.addingTimeInterval(DiagnosticReportStore.maximumAge + 1)
        XCTAssertTrue(try store.reports().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        try receive(fixture(.diskWrite)) // Already expired when delivered.
        XCTAssertTrue(try store.reports().isEmpty)
    }

    func testByteRetentionAndOversizeReport() throws {
        var payload = try fixture(.hang)
        var diagnostics = payload[DiagnosticKind.hang.payloadKey!] as! [[String: Any]]
        let frame: [String: Any] = ["binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743", "address": 7170766264,
                                    "offsetIntoBinaryTextSegment": 165304, "sampleCount": 1]
        let stack: [String: Any] = ["callStackRootFrames": Array(repeating: frame, count: 500)]
        diagnostics[0]["callStackTree"] = ["callStacks": Array(repeating: stack, count: 6)]
        payload[DiagnosticKind.hang.payloadKey!] = diagnostics
        for index in 0..<20 {
            payload["timeStampEnd"] = ISO8601DateFormatter().string(from: clock.addingTimeInterval(Double(-index)))
            try receive(payload)
        }
        let reports = try store.reports()
        XCTAssertFalse(reports.isEmpty)
        XCTAssertLessThan(reports.count, 20, "Byte bound must evict before count bound")
        let sizes = try reports.map { try Data(contentsOf: store.file(for: $0)).count }
        XCTAssertLessThanOrEqual(sizes.reduce(0, +), DiagnosticReportStore.maximumBytes)
        XCTAssertLessThanOrEqual(sizes.max()!, DiagnosticReportStore.maximumReportBytes)
        diagnostics[0]["callStackTree"] = ["callStacks": Array(repeating: stack, count: 20)]
        payload[DiagnosticKind.hang.payloadKey!] = diagnostics
        let ids = reports.map(\.id)
        try receive(payload)
        XCTAssertEqual(try store.reports().map(\.id), ids, "Oversize sanitized report must not be stored")
    }

    /// A crash deep in SwiftUI arrives about as deep as the app keeps it, on a thread with a 512 KB stack. Writing
    /// it there overflowed the stack: the launch after such a crash crashed too, and its report was lost.
    func testADeepReportIsKeptFromABackgroundThread() throws {
        var frame: [String: Any] = [:]
        for level in (0..<200).reversed() {
            var next: [String: Any] = ["binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743", "binaryName": "SwiftUICore",
                                       "address": 7170766264 + level, "offsetIntoBinaryTextSegment": 165304 + level, "sampleCount": 1]
            if !frame.isEmpty { next["subFrames"] = [frame] }
            frame = next
        }
        var payload = try fixture(.crash)
        let key = try XCTUnwrap(DiagnosticKind.crash.payloadKey)
        var crash = try XCTUnwrap((payload[key] as? [[String: Any]])?.first)
        crash["callStackTree"] = ["callStackPerThread": true, "callStacks": [["threadAttributed": true, "callStackRootFrames": [frame]]]]
        payload[key] = [crash]
        let data = try JSONSerialization.data(withJSONObject: payload)

        let stored = expectation(description: "stored")
        DispatchQueue(label: "test.reports", qos: .utility).async { [store = self.store!] in
            do { try store.receive(data) } catch { XCTFail("receive threw \(error)") }
            stored.fulfill()
        }
        wait(for: [stored], timeout: 10)

        XCTAssertEqual(try storedDepth(), 128)
    }

    #if compiler(>=6.4)
    /// The same crash the way iOS 27 hands it over: its own report type, read in a background task.
    func testADeepMetricKit27ReportIsKeptFromABackgroundTask() async throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires iOS 27") }
        var tree = metricKit27CallStackTreeJSON(includeHostileSubframe: false)
        var thread = try XCTUnwrap((tree["callStackThreads"] as? [[String: Any]])?.first)
        let root = try XCTUnwrap((thread["rootFrames"] as? [[String: Any]])?.first)
        var frame = root
        for _ in 1..<150 {
            var next = root
            next["subFrames"] = [frame]
            frame = next
        }
        thread["rootFrames"] = [frame]
        tree["callStackThreads"] = [thread]
        let report = try decodeMetricKit27Report(resultKey: "crashDiagnostic", resultBody: [
            "callStackTree": tree, "exceptionType": 10, "exceptionCode": 0, "signal": 10
        ], end: clock.addingTimeInterval(-60))
        let stream = AsyncStream<MetricKit.DiagnosticReport> { continuation in
            continuation.yield(report)
            continuation.finish()
        }
        await Task.detached(priority: .utility) { [store = self.store!] in
            await DiagnosticSubscriber.consume(stream, into: store)
        }.value
        XCTAssertEqual(try storedDepth(), 128)
    }
    #endif

    private func storedDepth() throws -> Int {
        let report = try XCTUnwrap(store.reports().first)
        let diagnostic = try XCTUnwrap(exported(report)["diagnostic"] as? [String: Any])
        let stacks = try XCTUnwrap((diagnostic["callStackTree"] as? [String: Any])?["callStacks"] as? [[String: Any]])
        var frames = try XCTUnwrap(stacks.first?["callStackRootFrames"] as? [[String: Any]]), depth = 0
        while let first = frames.first { depth += 1; frames = first["subFrames"] as? [[String: Any]] ?? [] }
        return depth
    }

    func testDailyMetricsAndMalformedPayloadDoNotProduceReports() throws {
        try store.receive(Data(#"{"cpuMetrics":{"cumulativeCPUTime":"100 sec"}}"#.utf8))
        XCTAssertTrue(try store.reports().isEmpty)
        XCTAssertThrowsError(try store.receive(Data("invalid".utf8)))
        XCTAssertTrue(try store.reports().isEmpty)
    }

    #if compiler(>=6.4)
    @available(iOS 27.0, *)
    private func decodeMetricKit27Report(resultKey: String, resultBody: [String: Any],
                                         end: Date? = nil, pid: Int = 65357,
                                         lowPowerMode: Bool = false) throws -> MetricKit.DiagnosticReport {
        let periodEnd = end ?? clock.addingTimeInterval(-3600)
        let periodBegin = periodEnd.addingTimeInterval(-3600)
        let object: [String: Any] = [
            "timeRange": [
                "begin": periodBegin.timeIntervalSinceReferenceDate,
                "end": periodEnd.timeIntervalSinceReferenceDate
            ],
            "environment": [
                "regionFormat": "private-server.invalid",
                "osVersion": ["platform": "iPhone OS", "number": "27.2", "buildNumber": "24B119"],
                "deviceType": "iPhone18,1",
                "platformArchitecture": "arm64e",
                "lowPowerModeEnabled": lowPowerMode,
                "isTestFlightApp": false,
                "applicationVersion": "1.38.0",
                "applicationBuildVersion": "72",
                "pid": pid,
                "bundleIdentifier": "private.bundle.identifier",
                "signpostData": [],
                "states": []
            ],
            resultKey: resultBody
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return try JSONDecoder().decode(MetricKit.DiagnosticReport.self, from: data)
    }

    private func metricKit27CallStackTreeJSON(includeHostileSubframe: Bool = true) -> [String: Any] {
        let appUUID = "70B89F27-1634-3580-A695-57CDB41D7743"
        let hostileUUID = "77A62F2E-8212-30F3-84C1-E8497440ACF8"
        var subFrames: [[String: Any]] = []
        var binaryInfo: [[String: Any]] = [["uuid": appUUID, "name": "ntfy"]]
        if includeHostileSubframe {
            subFrames.append([
                "binaryUUID": hostileUUID,
                "address": 7170808612,
                "offsetIntoBinaryTextSegment": 6948,
                "sampleCount": 1,
                "subFrames": []
            ])
            binaryInfo.append([
                "uuid": hostileUUID,
                "name": "/private/var/mobile/Containers/private-container-marker/ntfy"
            ])
        }
        return [
            "callStackPerThread": true,
            "callStackThreads": [[
                "threadAttributed": true,
                "rootFrames": [[
                    "binaryUUID": appUUID,
                    "address": 7170766264,
                    "offsetIntoBinaryTextSegment": 165304,
                    "sampleCount": 1,
                    "subFrames": subFrames
                ]]
            ]],
            "binaryInfo": binaryInfo
        ]
    }

    func testMetricKit27CrashReportDecodesAndProjectsCategoryReasonAndStacksWithoutSecrets() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires iOS 27") }
        let knownCategories = ["badAccess", "abnormal", "illegalInstruction", "watchdog", "taskTimeout", "fileLock"]
        for category in knownCategories {
            let crashBody: [String: Any] = [
                "callStackTree": metricKit27CallStackTreeJSON(),
                "terminationReason": "<RBSTerminateContext| domain:10 code:0xDEAD10CC explanation:"
                    + "app<private.bundle.identifier>:65357 exhausted real (wall clock) time allowance of 10.00 seconds\n"
                    + "ProcessVisibility: Background\n>",
                "virtualMemoryRegionInfo": "https://private-server.invalid/secret-topic-name?token=tk_super_secret",
                "exceptionType": 10,
                "exceptionCode": 0,
                "signal": 9,
                "terminationCategory": category,
                "exceptionReason": [
                    "composedMessage": "https://private-server.invalid/secret-topic-name",
                    "formatString": "URL %@",
                    "arguments": secrets,
                    "exceptionType": "ObjectiveC",
                    "className": "NSException",
                    "exceptionName": "NSInvalidArgumentException"
                ]
            ]
            let report = try decodeMetricKit27Report(resultKey: "crashDiagnostic", resultBody: crashBody, lowPowerMode: true)
            try store.receive(report)
            let stored = try XCTUnwrap(store.reports().first)
            XCTAssertEqual(stored.kind, .crash)
            XCTAssertEqual(stored.date, clock.addingTimeInterval(-3600))
            let diagnostic = try XCTUnwrap(try exported(stored)["diagnostic"] as? [String: Any])
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["terminationCategory"] as? String, category)
            XCTAssertEqual(safe["terminationReason"] as? String, "RBSTerminateContext domain:10 code:0xDEAD10CC")
            XCTAssertEqual(safe["processVisibility"] as? String, "Background")
            XCTAssertEqual(safe["watchdogLimit"] as? String, "wall")
            XCTAssertEqual(safe["osVersion"] as? String, "iPhone OS 27.2 (24B119)")
            XCTAssertEqual(safe["appVersion"] as? String, "1.38.0")
            XCTAssertEqual(safe["appBuildVersion"] as? String, "72")
            XCTAssertEqual(safe["deviceType"] as? String, "iPhone18,1")
            XCTAssertEqual(safe["platformArchitecture"] as? String, "arm64e")
            XCTAssertEqual(safe["pid"] as? Int, 65357)
            XCTAssertEqual(safe["isTestFlightApp"] as? Bool, false)
            XCTAssertEqual(safe["lowPowerModeEnabled"] as? Bool, true)
            XCTAssertEqual(safe["exceptionType"] as? Int, 10)
            XCTAssertEqual(safe["exceptionCode"] as? Int, 0)
            XCTAssertEqual(safe["signal"] as? Int, 9)
            XCTAssertEqual(safe["exceptionReason"] as? [String: String],
                           ["exceptionName": "NSInvalidArgumentException", "className": "NSException"])
            XCTAssertNil(safe["bundleIdentifier"])
            XCTAssertNil(safe["regionFormat"])
            XCTAssertNil(safe["virtualMemoryRegionInfo"])
            XCTAssertNil(diagnostic["signpostData"])
            XCTAssertNil(diagnostic["states"])

            let tree = try XCTUnwrap(diagnostic["callStackTree"] as? [String: Any])
            XCTAssertEqual(tree["callStackPerThread"] as? Bool, true)
            let stacks = try XCTUnwrap(tree["callStacks"] as? [[String: Any]])
            XCTAssertEqual(stacks.first?["threadAttributed"] as? Bool, true)
            let frames = try XCTUnwrap(stacks.first?["callStackRootFrames"] as? [[String: Any]])
            XCTAssertEqual(frames.first?["binaryUUID"] as? String, "70B89F27-1634-3580-A695-57CDB41D7743")
            XCTAssertEqual(frames.first?["binaryName"] as? String, "ntfy")
            XCTAssertEqual(frames.first?["address"] as? Int, 7170766264)
            XCTAssertEqual(frames.first?["offsetIntoBinaryTextSegment"] as? Int, 165304)
            let subframes = try XCTUnwrap(frames.first?["subFrames"] as? [[String: Any]])
            XCTAssertNil(subframes.first?["binaryName"], "Path binary name must be stripped")
            try store.delete(stored)
        }

        // Unknown future category becomes "other" and never leaks its rawValue.
        let unknownCrash = try decodeMetricKit27Report(resultKey: "crashDiagnostic", resultBody: [
            "callStackTree": metricKit27CallStackTreeJSON(includeHostileSubframe: false),
            "terminationCategory": "private-server.invalid",
            "exceptionType": 10,
            "exceptionCode": 0,
            "signal": 9
        ])
        try store.receive(unknownCrash)
        let unknownStored = try XCTUnwrap(store.reports().first)
        let unknownMeta = try XCTUnwrap((try exported(unknownStored)["diagnostic"] as? [String: Any])?["diagnosticMetaData"] as? [String: Any])
        XCTAssertEqual(unknownMeta["terminationCategory"] as? String, "other")
        try store.delete(unknownStored)

        // Cross-API dedup: legacy MXDiagnosticPayload + iOS 27 MetricKit.DiagnosticReport for the exact same crash
        // must produce one stored file that keeps terminationCategory.
        let end = clock.addingTimeInterval(-3600)
        let legacyCrash: [String: Any] = [
            "timeStampEnd": ISO8601DateFormatter().string(from: end),
            "crashDiagnostics": [[
                "diagnosticMetaData": [
                    "appVersion": "1.38.0",
                    "appBuildVersion": "72",
                    "osVersion": "iPhone OS 27.2 (24B119)",
                    "deviceType": "iPhone18,1",
                    "platformArchitecture": "arm64e",
                    "isTestFlightApp": false,
                    "lowPowerModeEnabled": false,
                    "pid": 65357,
                    "exceptionType": 10,
                    "exceptionCode": 0,
                    "signal": 9
                ],
                "callStackTree": [
                    "callStackPerThread": true,
                    "callStacks": [[
                        "threadAttributed": true,
                        "callStackRootFrames": [[
                            "binaryUUID": "70B89F27-1634-3580-A695-57CDB41D7743",
                            "binaryName": "ntfy",
                            "address": 7170766264,
                            "offsetIntoBinaryTextSegment": 165304,
                            "sampleCount": 1
                        ]]
                    ]]
                ]
            ]]
        ]
        let modernCrash = try decodeMetricKit27Report(resultKey: "crashDiagnostic", resultBody: [
            "callStackTree": metricKit27CallStackTreeJSON(includeHostileSubframe: false),
            "terminationCategory": "fileLock",
            "exceptionType": 10,
            "exceptionCode": 0,
            "signal": 9
        ], end: end, pid: 65357, lowPowerMode: false)
        try receive(legacyCrash)
        try store.receive(modernCrash)
        let deduped = try store.reports()
        XCTAssertEqual(deduped.count, 1)
        let dedupedMeta = try XCTUnwrap((try exported(deduped[0])["diagnostic"] as? [String: Any])?["diagnosticMetaData"] as? [String: Any])
        XCTAssertEqual(dedupedMeta["terminationCategory"] as? String, "fileLock")
    }

    func testMetricKit27MemoryAndOtherDiagnosticKindsProjectWithPrivacyBar() throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires iOS 27") }
        let tree = metricKit27CallStackTreeJSON()
        let reportsToIngest: [(String, [String: Any], DiagnosticKind, String?, String?)] = [
            ("memoryExceptionDiagnostic", ["callStackTree": tree], .memory, nil, nil),
            ("hangDiagnostic", ["callStackTree": tree, "hangDuration": ["value": 7, "unit": "s"]], .hang, "hangDuration", "7 sec"),
            ("cpuExceptionDiagnostic", ["callStackTree": tree,
                                        "totalCPUTime": ["value": 90, "unit": "s"],
                                        "totalSampledTime": ["value": 120, "unit": "s"]], .cpu, "totalCPUTime", "90 sec"),
            ("diskWriteExceptionDiagnostic", ["callStackTree": tree,
                                              "totalBytesWritten": ["value": 300, "unit": "MB"]], .diskWrite, "totalWritesCaused", "300 MB"),
            ("appLaunchDiagnostic", ["callStackTree": tree,
                                     "launchDuration": ["value": 15, "unit": "s"]], .launch, "launchDuration", "15 sec")
        ]
        for (index, item) in reportsToIngest.enumerated() {
            let report = try decodeMetricKit27Report(
                resultKey: item.0,
                resultBody: item.1,
                end: clock.addingTimeInterval(Double(-3600 - index * 60))
            )
            try store.receive(report)
        }
        let stored = try store.reports()
        XCTAssertEqual(Set(stored.map(\.kind)), Set([.memory, .hang, .cpu, .diskWrite, .launch]))
        for entry in stored {
            let diagnostic = try XCTUnwrap(try exported(entry)["diagnostic"] as? [String: Any])
            let safe = try XCTUnwrap(diagnostic["diagnosticMetaData"] as? [String: Any])
            XCTAssertEqual(safe["appVersion"] as? String, "1.38.0")
            XCTAssertEqual(safe["osVersion"] as? String, "iPhone OS 27.2 (24B119)")
            XCTAssertNil(safe["bundleIdentifier"])
            XCTAssertNil(safe["terminationCategory"])
            let expected = reportsToIngest.first { $0.2 == entry.kind }!
            if let key = expected.3, let val = expected.4 {
                XCTAssertEqual(safe[key] as? String, val, "Kind \(entry.kind)")
            }
            if entry.kind == .cpu {
                XCTAssertEqual(safe["totalSampledTime"] as? String, "120 sec")
            }
            if entry.kind == .memory {
                XCTAssertFalse(entry.kind.title.isEmpty)
            }
        }
        let reopened = DiagnosticReportStore(directory: directory, now: { self.clock })
        XCTAssertEqual(try reopened.reports().count, 5)
    }

    func testMetricKit27AsyncSequenceConsumesOffMainThreadAndFeedsFeedbackWithoutStacks() async throws {
        guard #available(iOS 27.0, *) else { throw XCTSkip("Requires iOS 27") }
        XCTAssertTrue(DiagnosticSubscriber.usesMetricManager, "iOS 27+ must use MetricManager instead of MXMetricManager")

        let crash = try decodeMetricKit27Report(resultKey: "crashDiagnostic", resultBody: [
            "callStackTree": metricKit27CallStackTreeJSON(),
            "terminationCategory": "taskTimeout",
            "exceptionType": 10,
            "exceptionCode": 0,
            "signal": 9
        ], end: clock.addingTimeInterval(-120))
        let memory = try decodeMetricKit27Report(resultKey: "memoryExceptionDiagnostic", resultBody: [
            "callStackTree": metricKit27CallStackTreeJSON()
        ], end: clock.addingTimeInterval(-60))

        let stream = AsyncStream<MetricKit.DiagnosticReport> { continuation in
            continuation.yield(crash)
            continuation.yield(memory)
            continuation.finish()
        }
        let ranOffMain = await Task.detached(priority: .utility) { [store = self.store!] in
            let offMain = !Thread.isMainThread
            await DiagnosticSubscriber.consume(stream, into: store)
            return offMain
        }.value
        XCTAssertTrue(ranOffMain)

        let stored = try store.reports()
        XCTAssertEqual(stored.map(\.kind), [.memory, .crash])

        let summaries = FeedbackDiagnostics.metricKitSummaries(from: store)
        XCTAssertEqual(summaries.count, 2)
        guard summaries.count == 2 else { return }
        XCTAssertEqual(summaries[0]["kind"] as? String, "memory")
        XCTAssertEqual(summaries[1]["kind"] as? String, "crash")
        let crashMeta = try XCTUnwrap(summaries[1]["metadata"] as? [String: Any])
        XCTAssertEqual(crashMeta["terminationCategory"] as? String, "taskTimeout")
        for summary in summaries {
            XCTAssertEqual(Set(summary.keys), ["kind", "period_end", "metadata"])
            let json = String(decoding: try JSONSerialization.data(withJSONObject: summary), as: UTF8.self)
            XCTAssertFalse(json.contains("callStack"), "Feedback summaries must never carry call stacks")
            for planted in secrets {
                XCTAssertFalse(json.contains(planted), "Feedback summary leaked \(planted)")
            }
        }
    }
    #else
    func testOlderCompilerBuildUsesLegacySubscriberEvenOnNewOS() {
        XCTAssertFalse(DiagnosticSubscriber.usesMetricManager)
    }
    #endif
}
