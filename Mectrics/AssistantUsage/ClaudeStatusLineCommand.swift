import Foundation
import MetricsKit

enum ClaudeStatusLineCommand {
    static func runIfRequested(arguments: [String]) -> Bool {
        guard arguments.contains(ClaudeCodeIntegration.ingestArgument) else {
            return false
        }
        let quiet = arguments.contains("--quiet")
        var parsedSnapshot: AssistantUsageSnapshot?
        do {
            let data = try boundedStandardInput()
            parsedSnapshot = try ClaudeStatusLineParser.snapshot(from: data)
            if let parsedSnapshot {
                let update = try AssistantUsageSnapshotStore().mergeAndWrite(
                    parsedSnapshot
                )
                if update.didWrite {
                    DistributedNotificationCenter.default().postNotificationName(
                        Notification.Name(AssistantUsageSnapshotStore.changeNotification),
                        object: nil,
                        userInfo: nil,
                        deliverImmediately: true
                    )
                }
                if !quiet {
                    writeLine(
                        ClaudeStatusLineParser.statusLine(for: update.snapshot)
                    )
                }
            }
        } catch {
            if !quiet { writeLine(ClaudeStatusLineParser.statusLine(for: parsedSnapshot)) }
        }
        return true
    }

    private static func boundedStandardInput() throws -> Data {
        var data = Data()
        while true {
            let remaining = ClaudeStatusLineParser.maximumPayloadSize + 1 - data.count
            guard remaining > 0 else { throw AssistantUsageError.payloadTooLarge }
            guard let chunk = try FileHandle.standardInput.read(
                upToCount: min(4_096, remaining)
            ), !chunk.isEmpty else {
                return data
            }
            data.append(chunk)
        }
    }

    private static func writeLine(_ value: String) {
        FileHandle.standardOutput.write(Data("\(value)\n".utf8))
    }
}
