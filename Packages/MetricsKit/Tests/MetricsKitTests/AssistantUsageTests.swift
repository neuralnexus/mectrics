import Foundation
import XCTest
@testable import MetricsKit

final class AssistantUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testClaudeStatusLineParserKeepsOnlyLimitFields() throws {
        let data = Data(
            """
            {
              "session_id": "secret-session",
              "transcript_path": "/private/transcript.jsonl",
              "workspace": {"current_dir": "/private/repository"},
              "rate_limits": {
                "five_hour": {
                  "used_percentage": 23.5,
                  "resets_at": 2000003600
                },
                "seven_day": {
                  "used_percentage": 41.2,
                  "resets_at": 2000604800
                }
              }
            }
            """.utf8
        )

        let snapshot = try ClaudeStatusLineParser.snapshot(from: data, observedAt: now)
        XCTAssertEqual(snapshot.providerID, .claudeCode)
        XCTAssertEqual(
            try XCTUnwrap(snapshot.window(.fiveHour)?.usedFraction),
            0.235,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            try XCTUnwrap(snapshot.window(.sevenDay)?.usedFraction),
            0.412,
            accuracy: 0.000_001
        )

        let encoded = try JSONEncoder().encode(snapshot)
        let sanitized = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(sanitized.contains("secret-session"))
        XCTAssertFalse(sanitized.contains("transcript"))
        XCTAssertFalse(sanitized.contains("repository"))
    }

    func testClaudeStatusLineParserTreatsMissingAndExpiredLimitsAsAbsent() throws {
        XCTAssertTrue(
            try ClaudeStatusLineParser.snapshot(
                from: Data("{}".utf8), observedAt: now
            ).windows.isEmpty
        )
        let expired = Data(
            """
            {
              "rate_limits": {
                "five_hour": {
                  "used_percentage": 50,
                  "resets_at": 1999999999
                }
              }
            }
            """.utf8
        )
        XCTAssertTrue(
            try ClaudeStatusLineParser.snapshot(
                from: expired, observedAt: now
            ).windows.isEmpty
        )
    }

    func testClaudeStatusLineParserRejectsOutOfRangePercentage() throws {
        let data = Data(
            """
            {
              "rate_limits": {
                "five_hour": {
                  "used_percentage": 101,
                  "resets_at": 2000003600
                }
              }
            }
            """.utf8
        )
        XCTAssertTrue(
            try ClaudeStatusLineParser.snapshot(
                from: data, observedAt: now
            ).windows.isEmpty
        )
    }

    func testParserBoundsInput() {
        let oversized = Data(
            repeating: 0,
            count: ClaudeStatusLineParser.maximumPayloadSize + 1
        )
        XCTAssertThrowsError(
            try ClaudeStatusLineParser.snapshot(from: oversized, observedAt: now)
        ) { error in
            XCTAssertEqual(error as? AssistantUsageError, .payloadTooLarge)
        }
    }

    func testConcurrentSnapshotsKeepHighWaterMarkUntilReset() throws {
        let first = snapshot(used: 0.7, reset: 2_000_003_600, observed: 2_000_000_000)
        let lateOlderSession = snapshot(
            used: 0.4,
            reset: 2_000_003_600,
            observed: 2_000_000_100
        )
        XCTAssertEqual(
            first.merging(lateOlderSession).window(.fiveHour)?.usedFraction,
            0.7
        )

        let nextWindow = snapshot(
            used: 0.1,
            reset: 2_000_007_200,
            observed: 2_000_003_700
        )
        XCTAssertEqual(
            first.merging(nextWindow).window(.fiveHour)?.usedFraction,
            0.1
        )
    }

    func testSecureStoreRoundTripAndOwnerOnlyPermissions() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        let fileURL = directory.appendingPathComponent("usage.json")
        defer { removeIfPresent(directory) }

        let store = AssistantUsageSnapshotStore(fileURL: fileURL)
        let expected = snapshot(
            used: 0.42,
            reset: 2_000_003_600,
            observed: 2_000_000_000
        )
        try store.mergeAndWrite(expected)
        XCTAssertEqual(try store.snapshot(), expected)

        let directoryMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        let fileMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: fileURL.path)[.posixPermissions]
                as? NSNumber
        ).intValue
        XCTAssertEqual(directoryMode & 0o777, 0o700)
        XCTAssertEqual(fileMode & 0o777, 0o600)
    }

    func testStoreSkipsUnchangedSnapshotWrites() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        let fileURL = directory.appendingPathComponent("usage.json")
        defer { removeIfPresent(directory) }
        let store = AssistantUsageSnapshotStore(fileURL: fileURL)

        let first = try store.mergeAndWrite(
            snapshot(used: 0.42, reset: 2_000_003_600, observed: 2_000_000_000)
        )
        let unchanged = try store.mergeAndWrite(
            snapshot(used: 0.42, reset: 2_000_003_600, observed: 2_000_000_100)
        )
        XCTAssertTrue(first.didWrite)
        XCTAssertFalse(unchanged.didWrite)
        XCTAssertEqual(unchanged.snapshot.observedAt, first.snapshot.observedAt)
    }

    func testStoreRejectsSymlinkedDirectoryComponent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        let destination = root.appendingPathComponent("destination", isDirectory: true)
        let link = root.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(
            at: destination,
            withIntermediateDirectories: true
        )
        try FileManager.default.createSymbolicLink(
            at: link,
            withDestinationURL: destination
        )
        defer { removeIfPresent(root) }

        let store = AssistantUsageSnapshotStore(
            fileURL: link.appendingPathComponent("usage.json")
        )
        XCTAssertThrowsError(
            try store.mergeAndWrite(
                snapshot(
                    used: 0.42,
                    reset: 2_000_003_600,
                    observed: 2_000_000_000
                )
            )
        ) { error in
            XCTAssertEqual(error as? AssistantUsageError, .unsafePath)
        }
    }

    func testStoreRejectsInvalidSemanticValues() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .resolvingSymlinksInPath()
        defer { removeIfPresent(directory) }
        let store = AssistantUsageSnapshotStore(
            fileURL: directory.appendingPathComponent("usage.json")
        )
        let invalid = AssistantUsageSnapshot(
            providerID: .claudeCode,
            observedAt: now,
            windows: [
                AssistantUsageWindow(
                    kind: .fiveHour,
                    usedFraction: 9,
                    resetsAt: now.addingTimeInterval(3_600)
                )
            ]
        )
        XCTAssertThrowsError(try store.mergeAndWrite(invalid)) { error in
            XCTAssertEqual(error as? AssistantUsageError, .invalidSnapshot)
        }
    }

    func testStoreReplacesMalformedOwnerFile() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { removeIfPresent(directory) }
        let fileURL = directory.appendingPathComponent("usage.json")
        let store = AssistantUsageSnapshotStore(fileURL: fileURL)
        try store.mergeAndWrite(
            snapshot(used: 0.2, reset: 2_000_003_600, observed: 2_000_000_000)
        )
        try Data("not json".utf8).write(to: fileURL)

        let replacement = snapshot(
            used: 0.3,
            reset: 2_000_007_200,
            observed: 2_000_003_700
        )
        XCTAssertTrue(try store.mergeAndWrite(replacement).didWrite)
        XCTAssertEqual(try store.snapshot(), replacement)
    }

    func testRemoveSnapshotDoesNotDecodeMalformedData() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { removeIfPresent(directory) }
        let fileURL = directory.appendingPathComponent("usage.json")
        let store = AssistantUsageSnapshotStore(fileURL: fileURL)
        try store.mergeAndWrite(
            snapshot(used: 0.2, reset: 2_000_003_600, observed: 2_000_000_000)
        )
        try Data("not json".utf8).write(to: fileURL)

        try store.removeSnapshot()
        XCTAssertNil(try store.snapshot())
    }

    func testMergeDropsWindowsThatExpiredBeforeNewObservation() {
        let old = snapshot(
            used: 0.8,
            reset: 2_000_003_600,
            observed: 2_000_000_000
        )
        let heartbeat = AssistantUsageSnapshot(
            providerID: .claudeCode,
            observedAt: Date(timeIntervalSince1970: 2_000_003_601),
            windows: []
        )
        XCTAssertTrue(old.merging(heartbeat).windows.isEmpty)
    }

    func testStatusLineOmitsExpiredRetainedWindow() {
        let snapshot = AssistantUsageSnapshot(
            providerID: .claudeCode,
            observedAt: now,
            windows: [
                AssistantUsageWindow(
                    kind: .fiveHour,
                    usedFraction: 0.9,
                    resetsAt: now.addingTimeInterval(60)
                ),
                AssistantUsageWindow(
                    kind: .sevenDay,
                    usedFraction: 0.4,
                    resetsAt: now.addingTimeInterval(86_400)
                )
            ]
        )
        XCTAssertEqual(
            ClaudeStatusLineParser.statusLine(
                for: snapshot,
                now: now.addingTimeInterval(120)
            ),
            "Claude | 7d 40%"
        )
    }

    func testProviderRegistryEnablesOnlyDocumentedPassiveSource() {
        XCTAssertEqual(AssistantProviderID.allCases.count, 10)
        XCTAssertEqual(
            AssistantProviderID.allCases.filter(\.supportsPassiveLimits),
            [.claudeCode]
        )
    }

    private func snapshot(
        used: Double,
        reset: TimeInterval,
        observed: TimeInterval
    ) -> AssistantUsageSnapshot {
        AssistantUsageSnapshot(
            providerID: .claudeCode,
            observedAt: Date(timeIntervalSince1970: observed),
            windows: [
                AssistantUsageWindow(
                    kind: .fiveHour,
                    usedFraction: used,
                    resetsAt: Date(timeIntervalSince1970: reset)
                )
            ]
        )
    }

    private func removeIfPresent(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
