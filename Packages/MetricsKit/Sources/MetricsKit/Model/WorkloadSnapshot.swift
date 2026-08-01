import Foundation

/// Runtime families supported by the workload model. An adapter reports the API it is
/// speaking, not the VM or desktop application that happens to expose that API.
public enum WorkloadRuntime: String, Codable, CaseIterable, Sendable {
    case docker
    case podman
    case colima
    case orbStack
}

/// Connection-level state kept separate from workload counts. In particular, a stopped
/// engine and an unreadable socket are not represented as an empty workload list.
public enum WorkloadEngineAvailability: String, Codable, Sendable {
    case available
    case engineUnavailable
    case socketInaccessible
    case timedOut
    case responseTooLarge
    case invalidResponse
}

public struct WorkloadEngineInfo: Codable, Equatable, Sendable {
    public let runtime: WorkloadRuntime
    public let name: String
    public let version: String?
    public let apiVersion: String?

    public init(
        runtime: WorkloadRuntime,
        name: String,
        version: String? = nil,
        apiVersion: String? = nil
    ) {
        self.runtime = runtime
        self.name = name
        self.version = version
        self.apiVersion = apiVersion
    }
}

public enum WorkloadState: String, Codable, Sendable {
    case created
    case running
    case paused
    case restarting
    case exited
    case removing
    case dead
    case unknown
}

/// `nil` means the adapter could not obtain health information. `notConfigured` means
/// the adapter positively established that the workload has no health check.
public enum WorkloadHealthState: String, Codable, Sendable {
    case healthy
    case unhealthy
    case starting
    case notConfigured
    case unknown
}

public struct WorkloadPort: Codable, Equatable, Hashable, Sendable {
    public let privatePort: UInt16
    public let publicPort: UInt16?
    public let hostAddress: String?
    public let transport: String

    public init(
        privatePort: UInt16,
        publicPort: UInt16? = nil,
        hostAddress: String? = nil,
        transport: String
    ) {
        self.privatePort = privatePort
        self.publicPort = publicPort
        self.hostAddress = hostAddress
        self.transport = transport
    }
}

public enum WorkloadVolumeKind: String, Codable, Sendable {
    case volume
    case bind
    case tmpfs
    case other
}

public struct WorkloadVolume: Codable, Equatable, Sendable {
    public let name: String?
    public let destination: String
    public let kind: WorkloadVolumeKind
    /// Present only when an engine can return an accurate figure without walking the
    /// mounted filesystem or issuing an expensive whole-engine disk-usage request.
    public let currentSizeBytes: UInt64?
    /// Present only when two equally accurate, non-invasive size readings are available.
    public let growthBytesPerSecond: Double?

    public init(
        name: String? = nil,
        destination: String,
        kind: WorkloadVolumeKind,
        currentSizeBytes: UInt64? = nil,
        growthBytesPerSecond: Double? = nil
    ) {
        self.name = name
        self.destination = destination
        self.kind = kind
        self.currentSizeBytes = currentSizeBytes
        self.growthBytesPerSecond = growthBytesPerSecond
    }
}

public struct WorkloadProjectMetadata: Codable, Equatable, Sendable {
    public let name: String?
    public let service: String?
    public let workingDirectory: String?
    public let configurationFiles: [String]

    public init(
        name: String? = nil,
        service: String? = nil,
        workingDirectory: String? = nil,
        configurationFiles: [String] = []
    ) {
        self.name = name
        self.service = service
        self.workingDirectory = workingDirectory
        self.configurationFiles = configurationFiles
    }
}

public struct WorkloadRepositoryRoute: Codable, Equatable, Sendable {
    public let directoryURL: URL

    public init(directoryURL: URL) {
        self.directoryURL = directoryURL
    }
}

public struct WorkloadImage: Codable, Equatable, Sendable {
    public let identifier: String?
    public let reference: String
    public let repositoryTags: [String]
    public let createdAt: Date?

    public init(
        identifier: String? = nil,
        reference: String,
        repositoryTags: [String] = [],
        createdAt: Date? = nil
    ) {
        self.identifier = identifier
        self.reference = reference
        self.repositoryTags = repositoryTags
        self.createdAt = createdAt
    }
}

public struct Workload: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let state: WorkloadState
    public let health: WorkloadHealthState?
    /// Docker-compatible CPU percentage may exceed 100 on a multi-core machine.
    public let cpuPercent: Double?
    public let memoryUsageBytes: UInt64?
    public let memoryLimitBytes: UInt64?
    /// When CPU and memory were last read from the runtime.
    public let statisticsCapturedAt: Date?
    public let restartCount: UInt64?
    /// Restart-count increases observed during the preceding ten minutes. The first
    /// observation is a baseline and never fabricates historical restart events.
    public let recentRestartCount: UInt64?
    public let image: WorkloadImage
    public let createdAt: Date?
    public let ports: [WorkloadPort]
    public let labels: [String: String]
    public let project: WorkloadProjectMetadata?
    public let repositoryRoute: WorkloadRepositoryRoute?
    public let volumes: [WorkloadVolume]

    public init(
        id: String,
        name: String,
        state: WorkloadState,
        health: WorkloadHealthState? = nil,
        cpuPercent: Double? = nil,
        memoryUsageBytes: UInt64? = nil,
        memoryLimitBytes: UInt64? = nil,
        statisticsCapturedAt: Date? = nil,
        restartCount: UInt64? = nil,
        recentRestartCount: UInt64? = nil,
        image: WorkloadImage,
        createdAt: Date? = nil,
        ports: [WorkloadPort] = [],
        labels: [String: String] = [:],
        project: WorkloadProjectMetadata? = nil,
        repositoryRoute: WorkloadRepositoryRoute? = nil,
        volumes: [WorkloadVolume] = []
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.health = health
        self.cpuPercent = cpuPercent
        self.memoryUsageBytes = memoryUsageBytes
        self.memoryLimitBytes = memoryLimitBytes
        self.statisticsCapturedAt = statisticsCapturedAt
        self.restartCount = restartCount
        self.recentRestartCount = recentRestartCount
        self.image = image
        self.createdAt = createdAt
        self.ports = ports
        self.labels = labels
        self.project = project
        self.repositoryRoute = repositoryRoute
        self.volumes = volumes
    }

    public var hasOperationalIssue: Bool {
        state == .dead
            || state == .restarting
            || (state == .running && health == .unhealthy)
            || (recentRestartCount ?? 0) >= 5
    }
}

public struct WorkloadSnapshot: Codable, Equatable, Sendable {
    public let capturedAt: Date
    public let availability: WorkloadEngineAvailability
    public let engine: WorkloadEngineInfo?
    public let workloads: [Workload]
    public let totalCount: Int
    public let runningCount: Int
    public let issueCount: Int
    /// True when safety limits or optional request failures left some detail records or
    /// fields unavailable. Total and running counts still cover the full list response.
    public let detailsArePartial: Bool

    public init(
        capturedAt: Date = Date(),
        availability: WorkloadEngineAvailability,
        engine: WorkloadEngineInfo? = nil,
        workloads: [Workload] = [],
        totalCount: Int? = nil,
        runningCount: Int? = nil,
        issueCount: Int? = nil,
        detailsArePartial: Bool = false
    ) {
        self.capturedAt = capturedAt
        self.availability = availability
        self.engine = engine
        self.workloads = workloads
        let detailedRunningCount = workloads.lazy.filter {
            $0.state == .running
        }.count
        let detailedIssueCount = workloads.lazy.filter(\.hasOperationalIssue).count
        self.totalCount = max(totalCount ?? workloads.count, workloads.count)
        self.runningCount = min(
            max(runningCount ?? detailedRunningCount, detailedRunningCount),
            self.totalCount
        )
        self.issueCount = min(
            max(issueCount ?? detailedIssueCount, detailedIssueCount),
            self.totalCount
        )
        self.detailsArePartial = detailsArePartial
    }
}

public struct WorkloadSamplingResult: Sendable {
    public let sample: MetricSample?
    public let snapshot: WorkloadSnapshot

    public init(sample: MetricSample?, snapshot: WorkloadSnapshot) {
        self.sample = sample
        self.snapshot = snapshot
    }
}

/// UI-independent source contract shared by Docker today and future local runtime
/// adapters. Implementations must never turn connection failures into empty snapshots.
public protocol WorkloadProvider: MetricProvider {
    var runtime: WorkloadRuntime { get }
    var latestSnapshot: WorkloadSnapshot? { get }
    func fetchSnapshot() -> WorkloadSnapshot
    func sampleWithSnapshot() -> WorkloadSamplingResult
}

public extension WorkloadProvider {
    func sample() -> MetricSample? {
        sampleWithSnapshot().sample
    }
}
