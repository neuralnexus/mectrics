import Foundation
import XCTest
@testable import Mectrics

final class ClaudeCodeIntegrationTests: XCTestCase {
    func testMissingExecutableIsSuccessfulSilentNoOp() throws {
        let integration = ClaudeCodeIntegration(
            executableURL: URL(filePath: "/missing/Mectrics User's Copy.app/Mectrics"),
            identityCheck: "true"
        )

        let result = try runShell(integration.statusLineCommand)
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "")
        XCTAssertTrue(
            integration.statusLineCommand.contains("'\\''")
        )
    }

    func testCommandConsumesPipedStatusPayloadAsOneGroup() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("Mectrics user's helper")
        try "#!/bin/sh\n/usr/bin/wc -c\n".write(
            to: executable,
            atomically: true,
            encoding: .utf8
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o700],
            ofItemAtPath: executable.path
        )
        let integration = ClaudeCodeIntegration(
            executableURL: executable,
            identityCheck: "true"
        )

        let result = try runShell(
            "/usr/bin/printf payload | \(integration.statusLineCommand)"
        )
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "7")
        XCTAssertTrue(integration.quietIngestCommand.contains("--quiet"))
        XCTAssertTrue(integration.quietIngestCommand.hasSuffix("fi; }"))
    }

    private func runShell(_ command: String) throws -> (status: Int32, output: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/bin/sh")
        process.arguments = ["-c", command]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
