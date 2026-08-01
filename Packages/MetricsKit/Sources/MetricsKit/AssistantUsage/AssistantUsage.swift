import Darwin
import Foundation

/// Coding subscriptions Mectrics can grow adapters for without coupling the app to
/// one vendor's account model. Only providers with a documented passive local source
/// are enabled; an installed CLI is not treated as permission to use its credentials.
public enum AssistantProviderID: String, CaseIterable, Codable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case geminiCodeAssist = "gemini-code-assist"
    case githubCopilot = "github-copilot"
    case cursor = "cursor"
    case windsurf = "windsurf"
    case kimiCode = "kimi-code"
    case zedAI = "zed-ai"
    case jetBrainsAI = "jetbrains-ai"
    case amazonQDeveloper = "amazon-q-developer"

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "ChatGPT Codex"
        case .geminiCodeAssist: return "Gemini Code Assist"
        case .githubCopilot: return "GitHub Copilot"
        case .cursor: return "Cursor"
        case .windsurf: return "Windsurf"
        case .kimiCode: return "Kimi Code"
        case .zedAI: return "Zed AI"
        case .jetBrainsAI: return "JetBrains AI"
        case .amazonQDeveloper: return "Amazon Q Developer"
        }
    }

    /// Whether the provider currently exposes authoritative limits through a passive,
    /// documented local handoff that requires no token or network access from Mectrics.
    public var supportsPassiveLimits: Bool { self == .claudeCode }
}

public enum AssistantUsageWindowKind: String, CaseIterable, Codable, Sendable {
    case fiveHour = "five-hour"
    case sevenDay = "seven-day"
}

public struct AssistantUsageWindow: Codable, Sendable, Equatable {
    public let kind: AssistantUsageWindowKind
    public let usedFraction: Double
    public let resetsAt: Date

    public init(
        kind: AssistantUsageWindowKind,
        usedFraction: Double,
        resetsAt: Date
    ) {
        self.kind = kind
        self.usedFraction = usedFraction
        self.resetsAt = resetsAt
    }
}

/// Sanitized account-limit data. It deliberately has nowhere to store account IDs,
/// prompts, repositories, transcript paths, model names, tokens, or credentials.
public struct AssistantUsageSnapshot: Codable, Sendable, Equatable {
    public static let schemaVersion = 1

    public let schemaVersion: Int
    public let providerID: AssistantProviderID
    public let observedAt: Date
    public let windows: [AssistantUsageWindow]

    public init(
        providerID: AssistantProviderID,
        observedAt: Date,
        windows: [AssistantUsageWindow]
    ) {
        self.schemaVersion = Self.schemaVersion
        self.providerID = providerID
        self.observedAt = observedAt
        self.windows = windows.sorted { $0.kind.rawValue < $1.kind.rawValue }
    }

    public func window(_ kind: AssistantUsageWindowKind) -> AssistantUsageWindow? {
        windows.first { $0.kind == kind }
    }

    /// A reset is not inferred to mean zero usage. Once a window expires, Mectrics
    /// waits for the provider to report it again.
    public func activeWindows(at date: Date = Date()) -> [AssistantUsageWindow] {
        windows.filter { $0.resetsAt > date }
    }

    public func mostUsedWindow(at date: Date = Date()) -> AssistantUsageWindow? {
        activeWindows(at: date).max { $0.usedFraction < $1.usedFraction }
    }

    public func merging(_ newer: AssistantUsageSnapshot) -> AssistantUsageSnapshot {
        guard providerID == newer.providerID else { return newer }
        var merged: [AssistantUsageWindowKind: AssistantUsageWindow] = [:]
        for window in windows {
            if let current = merged[window.kind],
               current.resetsAt > window.resetsAt
                || (current.resetsAt == window.resetsAt
                    && current.usedFraction >= window.usedFraction) {
                continue
            }
            merged[window.kind] = window
        }
        for candidate in newer.windows {
            guard let current = merged[candidate.kind] else {
                merged[candidate.kind] = candidate
                continue
            }
            if candidate.resetsAt > current.resetsAt {
                merged[candidate.kind] = candidate
            } else if candidate.resetsAt == current.resetsAt,
                      candidate.usedFraction > current.usedFraction {
                // Concurrent sessions can report the same window out of order. Usage
                // cannot decrease before its reset, so retain the high-water mark.
                merged[candidate.kind] = candidate
            }
        }
        return AssistantUsageSnapshot(
            providerID: providerID,
            observedAt: max(observedAt, newer.observedAt),
            windows: merged.values.filter { $0.resetsAt > newer.observedAt }
        )
    }
}

public protocol AssistantUsageProvider: AnyObject, Sendable {
    var id: AssistantProviderID { get }
    func snapshot() throws -> AssistantUsageSnapshot?
}

public enum ClaudeStatusLineParser {
    public static let maximumPayloadSize = 64 * 1_024

    private struct Payload: Decodable {
        let rateLimits: RateLimits?

        enum CodingKeys: String, CodingKey {
            case rateLimits = "rate_limits"
        }
    }

    private struct RateLimits: Decodable {
        let fiveHour: Limit?
        let sevenDay: Limit?

        enum CodingKeys: String, CodingKey {
            case fiveHour = "five_hour"
            case sevenDay = "seven_day"
        }
    }

    private struct Limit: Decodable {
        let usedPercentage: Double
        let resetsAt: Double

        enum CodingKeys: String, CodingKey {
            case usedPercentage = "used_percentage"
            case resetsAt = "resets_at"
        }
    }

    public static func snapshot(
        from data: Data,
        observedAt: Date = Date()
    ) throws -> AssistantUsageSnapshot {
        guard data.count <= maximumPayloadSize else {
            throw AssistantUsageError.payloadTooLarge
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard let limits = payload.rateLimits else {
            return AssistantUsageSnapshot(
                providerID: .claudeCode,
                observedAt: observedAt,
                windows: []
            )
        }

        var windows: [AssistantUsageWindow] = []
        if let window = validated(
            limits.fiveHour,
            kind: .fiveHour,
            observedAt: observedAt
        ) {
            windows.append(window)
        }
        if let window = validated(
            limits.sevenDay,
            kind: .sevenDay,
            observedAt: observedAt
        ) {
            windows.append(window)
        }
        return AssistantUsageSnapshot(
            providerID: .claudeCode,
            observedAt: observedAt,
            windows: windows
        )
    }

    /// Text returned to Claude Code when Mectrics owns its status line. It contains
    /// only the same numeric limits saved by the app.
    public static func statusLine(
        for snapshot: AssistantUsageSnapshot?,
        now: Date = Date()
    ) -> String {
        guard let snapshot else { return "Claude" }
        let active = snapshot.activeWindows(at: now)
        let parts = AssistantUsageWindowKind.allCases.compactMap { kind -> String? in
            guard let window = active.first(where: { $0.kind == kind }) else {
                return nil
            }
            let label = kind == .fiveHour ? "5h" : "7d"
            return "\(label) \(Int((window.usedFraction * 100).rounded()))%"
        }
        return (["Claude"] + parts).joined(separator: " | ")
    }

    private static func validated(
        _ limit: Limit?,
        kind: AssistantUsageWindowKind,
        observedAt: Date
    ) -> AssistantUsageWindow? {
        guard let limit,
              limit.usedPercentage.isFinite,
              (0...100).contains(limit.usedPercentage),
              limit.resetsAt.isFinite
        else { return nil }
        let reset = Date(timeIntervalSince1970: limit.resetsAt)
        let maximumInterval: TimeInterval = kind == .fiveHour
            ? 6 * 60 * 60
            : 8 * 24 * 60 * 60
        guard reset > observedAt,
              reset <= observedAt.addingTimeInterval(maximumInterval)
        else { return nil }
        return AssistantUsageWindow(
            kind: kind,
            usedFraction: limit.usedPercentage / 100,
            resetsAt: reset
        )
    }
}

public enum AssistantUsageError: Error, Equatable {
    case payloadTooLarge
    case snapshotTooLarge
    case unsafePath
    case unsupportedSchema
    case invalidSnapshot
}

public struct AssistantUsageStoreUpdate: Sendable, Equatable {
    public let snapshot: AssistantUsageSnapshot
    public let didWrite: Bool
}

/// Owner-only, bounded local handoff between a provider's passive hook and Mectrics.
/// All filesystem operations are relative to directory descriptors. User-controlled
/// symlinks in any path component are rejected; root-owned system aliases such as
/// macOS's `/var` are allowed.
public final class AssistantUsageSnapshotStore: AssistantUsageProvider, @unchecked Sendable {
    public static let fileName = "claude-code.json"
    public static let changeNotification = "com.mectrics.app.assistant-usage-changed"
    public static let maximumSnapshotSize = 16 * 1_024

    public let id: AssistantProviderID = .claudeCode
    public let fileURL: URL
    private let directoryURL: URL
    private let snapshotFileName: String

    public init(fileURL: URL? = nil) {
        let resolvedURL: URL
        if let fileURL {
            resolvedURL = fileURL.standardizedFileURL
        } else {
            let applicationSupport = FileManager.default.urls(
                for: .applicationSupportDirectory,
                in: .userDomainMask
            ).first!
            resolvedURL = applicationSupport
                .appendingPathComponent("Mectrics", isDirectory: true)
                .appendingPathComponent("AssistantUsage", isDirectory: true)
                .appendingPathComponent(Self.fileName)
                .standardizedFileURL
        }
        self.fileURL = resolvedURL
        self.directoryURL = resolvedURL.deletingLastPathComponent()
        self.snapshotFileName = resolvedURL.lastPathComponent
    }

    public func snapshot() throws -> AssistantUsageSnapshot? {
        guard let directoryDescriptor = try openDirectory(create: false) else {
            return nil
        }
        defer { Darwin.close(directoryDescriptor) }
        return try snapshot(in: directoryDescriptor)
    }

    @discardableResult
    public func mergeAndWrite(
        _ incoming: AssistantUsageSnapshot
    ) throws -> AssistantUsageStoreUpdate {
        try validate(incoming)
        guard let directoryDescriptor = try openDirectory(create: true) else {
            throw AssistantUsageError.unsafePath
        }
        defer { Darwin.close(directoryDescriptor) }
        guard fchmod(directoryDescriptor, S_IRWXU) == 0 else {
            throw AssistantUsageError.unsafePath
        }

        let lockDescriptor = openat(
            directoryDescriptor,
            ".lock",
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard lockDescriptor >= 0 else { throw AssistantUsageError.unsafePath }
        defer { Darwin.close(lockDescriptor) }
        guard fchmod(lockDescriptor, S_IRUSR | S_IWUSR) == 0,
              flock(lockDescriptor, LOCK_EX) == 0
        else {
            throw AssistantUsageError.unsafePath
        }
        defer { flock(lockDescriptor, LOCK_UN) }

        let existing: AssistantUsageSnapshot?
        do {
            existing = try snapshot(in: directoryDescriptor)
        } catch is DecodingError {
            try removeRegularSnapshot(in: directoryDescriptor)
            existing = nil
        } catch let error as AssistantUsageError where error == .invalidSnapshot {
            try removeRegularSnapshot(in: directoryDescriptor)
            existing = nil
        }
        let merged = existing?.merging(incoming) ?? incoming
        try validate(merged)
        if let existing,
           existing.providerID == merged.providerID,
           existing.windows == merged.windows {
            return AssistantUsageStoreUpdate(snapshot: existing, didWrite: false)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(merged)
        guard data.count <= Self.maximumSnapshotSize else {
            throw AssistantUsageError.snapshotTooLarge
        }
        try secureAtomicWrite(data, in: directoryDescriptor)
        return AssistantUsageStoreUpdate(snapshot: merged, didWrite: true)
    }

    public func removeSnapshot() throws {
        guard let directoryDescriptor = try openDirectory(create: false) else {
            return
        }
        defer { Darwin.close(directoryDescriptor) }
        let lockDescriptor = openat(
            directoryDescriptor,
            ".lock",
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard lockDescriptor >= 0 else { throw AssistantUsageError.unsafePath }
        defer { Darwin.close(lockDescriptor) }
        guard flock(lockDescriptor, LOCK_EX) == 0 else {
            throw AssistantUsageError.unsafePath
        }
        defer { flock(lockDescriptor, LOCK_UN) }

        try removeRegularSnapshot(in: directoryDescriptor)
    }

    private func snapshot(in directoryDescriptor: Int32) throws -> AssistantUsageSnapshot? {
        let descriptor = openat(
            directoryDescriptor,
            snapshotFileName,
            O_RDONLY | O_CLOEXEC | O_NOFOLLOW
        )
        if descriptor < 0, errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw AssistantUsageError.unsafePath }
        defer { Darwin.close(descriptor) }

        var metadata = Darwin.stat()
        guard fstat(descriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid(),
              metadata.st_mode & 0o077 == 0
        else {
            throw AssistantUsageError.unsafePath
        }
        guard metadata.st_size <= Self.maximumSnapshotSize else {
            throw AssistantUsageError.snapshotTooLarge
        }
        let data = try boundedRead(
            descriptor: descriptor,
            maximumSize: Self.maximumSnapshotSize
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(AssistantUsageSnapshot.self, from: data)
        try validate(decoded)
        return decoded
    }

    private func removeRegularSnapshot(in directoryDescriptor: Int32) throws {
        var metadata = Darwin.stat()
        if fstatat(
            directoryDescriptor,
            snapshotFileName,
            &metadata,
            AT_SYMLINK_NOFOLLOW
        ) != 0 {
            if errno == ENOENT { return }
            throw AssistantUsageError.unsafePath
        }
        guard metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_uid == getuid()
        else {
            throw AssistantUsageError.unsafePath
        }
        guard unlinkat(directoryDescriptor, snapshotFileName, 0) == 0 else {
            throw AssistantUsageError.unsafePath
        }
    }

    private func validate(_ snapshot: AssistantUsageSnapshot) throws {
        guard snapshot.schemaVersion == AssistantUsageSnapshot.schemaVersion else {
            throw AssistantUsageError.unsupportedSchema
        }
        guard snapshot.providerID == id,
              snapshot.observedAt.timeIntervalSince1970.isFinite,
              snapshot.windows.count <= AssistantUsageWindowKind.allCases.count
        else {
            throw AssistantUsageError.invalidSnapshot
        }
        var kinds: Set<AssistantUsageWindowKind> = []
        for window in snapshot.windows {
            let interval = window.resetsAt.timeIntervalSince(snapshot.observedAt)
            let maximumInterval: TimeInterval = window.kind == .fiveHour
                ? 6 * 60 * 60
                : 8 * 24 * 60 * 60
            guard kinds.insert(window.kind).inserted,
                  window.usedFraction.isFinite,
                  (0...1).contains(window.usedFraction),
                  interval.isFinite,
                  interval > 0,
                  interval <= maximumInterval
            else {
                throw AssistantUsageError.invalidSnapshot
            }
        }
    }

    private func openDirectory(create: Bool) throws -> Int32? {
        guard directoryURL.isFileURL,
              !snapshotFileName.isEmpty,
              snapshotFileName != ".",
              snapshotFileName != ".."
        else {
            throw AssistantUsageError.unsafePath
        }
        var currentDescriptor = Darwin.open(
            "/",
            O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        )
        guard currentDescriptor >= 0 else { throw AssistantUsageError.unsafePath }

        let components = directoryURL.path.split(separator: "/").map(String.init)
        for component in components {
            var nextDescriptor = openat(
                currentDescriptor,
                component,
                O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
            )
            var openError = nextDescriptor < 0 ? errno : 0
            if nextDescriptor < 0 {
                var linkMetadata = Darwin.stat()
                let isRootOwnedSymlink = fstatat(
                    currentDescriptor,
                    component,
                    &linkMetadata,
                    AT_SYMLINK_NOFOLLOW
                ) == 0
                    && linkMetadata.st_mode & S_IFMT == S_IFLNK
                if isRootOwnedSymlink {
                    guard linkMetadata.st_uid == 0 else {
                        Darwin.close(currentDescriptor)
                        throw AssistantUsageError.unsafePath
                    }
                    nextDescriptor = openat(
                        currentDescriptor,
                        component,
                        O_RDONLY | O_DIRECTORY | O_CLOEXEC
                    )
                    openError = nextDescriptor < 0 ? errno : 0
                }
            }
            if nextDescriptor < 0, openError == ENOENT, create {
                guard mkdirat(currentDescriptor, component, S_IRWXU) == 0
                    || errno == EEXIST
                else {
                    Darwin.close(currentDescriptor)
                    throw AssistantUsageError.unsafePath
                }
                nextDescriptor = openat(
                    currentDescriptor,
                    component,
                    O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
                )
            }
            if nextDescriptor < 0, openError == ENOENT, !create {
                Darwin.close(currentDescriptor)
                return nil
            }
            guard nextDescriptor >= 0 else {
                Darwin.close(currentDescriptor)
                throw AssistantUsageError.unsafePath
            }
            Darwin.close(currentDescriptor)
            currentDescriptor = nextDescriptor
        }

        var metadata = Darwin.stat()
        guard fstat(currentDescriptor, &metadata) == 0,
              metadata.st_mode & S_IFMT == S_IFDIR,
              metadata.st_uid == getuid()
        else {
            Darwin.close(currentDescriptor)
            throw AssistantUsageError.unsafePath
        }
        return currentDescriptor
    }

    private func secureAtomicWrite(_ data: Data, in directoryDescriptor: Int32) throws {
        let temporaryName = ".\(UUID().uuidString).tmp"
        let descriptor = openat(
            directoryDescriptor,
            temporaryName,
            O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW,
            S_IRUSR | S_IWUSR
        )
        guard descriptor >= 0 else { throw AssistantUsageError.unsafePath }
        var shouldRemoveTemporaryFile = true
        defer {
            Darwin.close(descriptor)
            if shouldRemoveTemporaryFile {
                _ = unlinkat(directoryDescriptor, temporaryName, 0)
            }
        }

        try data.withUnsafeBytes { bytes in
            guard let baseAddress = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(
                    descriptor,
                    baseAddress.advanced(by: offset),
                    bytes.count - offset
                )
                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                offset += written
            }
        }
        guard fsync(descriptor) == 0,
              renameat(
                  directoryDescriptor,
                  temporaryName,
                  directoryDescriptor,
                  snapshotFileName
              ) == 0,
              fsync(directoryDescriptor) == 0
        else {
            throw CocoaError(.fileWriteUnknown)
        }
        shouldRemoveTemporaryFile = false
    }

    private func boundedRead(descriptor: Int32, maximumSize: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
            if count == 0 { return data }
            guard data.count + count <= maximumSize else {
                throw AssistantUsageError.snapshotTooLarge
            }
            data.append(buffer, count: count)
        }
    }
}
