import Foundation

public struct DockerWorkloadProviderConfiguration: Equatable, Sendable {
    public var requestTimeout: TimeInterval
    public var cycleTimeout: TimeInterval
    public var maximumResponseBytes: Int
    public var maximumRequestsPerCycle: Int
    public var maximumListedWorkloads: Int
    public var maximumMetadataRequestsPerCycle: Int
    public var maximumStatisticsRequestsPerCycle: Int
    public var metadataRefreshInterval: TimeInterval
    public var metadataMaximumAge: TimeInterval
    public var statisticsMaximumAge: TimeInterval
    public var imageRefreshInterval: TimeInterval

    public init(
        requestTimeout: TimeInterval = 0.35,
        cycleTimeout: TimeInterval = 1.25,
        maximumResponseBytes: Int = 2 * 1_024 * 1_024,
        maximumRequestsPerCycle: Int = 8,
        maximumListedWorkloads: Int = 256,
        maximumMetadataRequestsPerCycle: Int = 2,
        maximumStatisticsRequestsPerCycle: Int = 2,
        metadataRefreshInterval: TimeInterval = 30,
        metadataMaximumAge: TimeInterval = 2 * 60,
        statisticsMaximumAge: TimeInterval = 30,
        imageRefreshInterval: TimeInterval = 5 * 60
    ) {
        self.requestTimeout = min(max(requestTimeout, 0.05), 2)
        self.cycleTimeout = min(max(cycleTimeout, 0.1), 10)
        self.maximumResponseBytes = min(
            max(maximumResponseBytes, 1_024),
            2 * 1_024 * 1_024
        )
        self.maximumRequestsPerCycle = min(max(maximumRequestsPerCycle, 2), 32)
        self.maximumListedWorkloads = min(max(maximumListedWorkloads, 1), 1_024)
        self.maximumMetadataRequestsPerCycle = min(
            max(maximumMetadataRequestsPerCycle, 0),
            16
        )
        self.maximumStatisticsRequestsPerCycle = min(
            max(maximumStatisticsRequestsPerCycle, 0),
            16
        )
        self.metadataRefreshInterval = max(metadataRefreshInterval, 1)
        self.metadataMaximumAge = max(
            metadataMaximumAge,
            self.metadataRefreshInterval
        )
        self.statisticsMaximumAge = max(statisticsMaximumAge, 1)
        self.imageRefreshInterval = max(imageRefreshInterval, 1)
    }

    public static let `default` = DockerWorkloadProviderConfiguration()
}

/// Docker Engine API adapter. Every request stays on a local Unix-domain socket; TCP
/// `DOCKER_HOST` values, contexts, credential helpers, and the Docker CLI are ignored.
public final class DockerWorkloadProvider: WorkloadProvider, @unchecked Sendable {
    public let id: MetricID = .containers
    public let runtime: WorkloadRuntime = .docker
    public let cost: SamplingCost = .heavy
    public let isAvailable = true

    private struct TimedInspect {
        let value: DockerContainerInspect
        let fetchedAt: Date
    }

    private struct CPUCounters {
        let total: UInt64
        let system: UInt64
        let onlineCPUs: UInt64
    }

    private struct TimedCPUCounters {
        let value: CPUCounters
        let observedAt: Date
    }

    private struct TimedStatistics {
        let cpuPercent: Double?
        let memoryUsageBytes: UInt64?
        let memoryLimitBytes: UInt64?
        let fetchedAt: Date
    }

    private struct RestartObservation {
        let count: UInt64
        let observedAt: Date
    }

    private struct RestartEvent {
        let observedAt: Date
        let count: UInt64
    }

    private let configuration: DockerWorkloadProviderConfiguration
    private let injectedTransport: (any DockerAPITransport)?
    private let now: @Sendable () -> Date
    private let fetchLock = NSLock()
    private let snapshotLock = NSLock()
    private var storedSnapshot: WorkloadSnapshot?

    // Mutable sampling state is guarded by fetchLock.
    private var engineInfo: WorkloadEngineInfo?
    private var inspectCache: [String: TimedInspect] = [:]
    private var imageCache: [String: DockerImageSummary] = [:]
    private var imagesAttemptedAt: Date?
    private var imageRefreshFailed = false
    private var metadataCursor = 0
    private var cpuCounters: [String: TimedCPUCounters] = [:]
    private var statisticsCache: [String: TimedStatistics] = [:]
    private var statisticsCursor = 0
    private var restartObservations: [String: RestartObservation] = [:]
    private var restartEvents: [String: [RestartEvent]] = [:]

    private static let maximumVersionResponseBytes = 64 * 1_024
    private static let maximumInspectResponseBytes = 64 * 1_024
    private static let maximumStatisticsResponseBytes = 64 * 1_024
    private static let maximumCachedInspects = 64
    private static let maximumMetadataStringBytes = 4 * 1_024
    private static let maximumMetadataCollectionCount = 256
    private static let maximumImageSummaryCount = 4_096
    private static let maximumCPUCount = 1_024

    public var latestSnapshot: WorkloadSnapshot? {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return storedSnapshot
    }

    public init(
        configuration: DockerWorkloadProviderConfiguration = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.configuration = configuration
        self.injectedTransport = nil
        self.now = now
    }

    /// Injection point for fixture transports. It is public so clients embedding
    /// MetricsKit can test an adapter without creating or changing a machine-wide socket.
    public init(
        transport: any DockerAPITransport,
        configuration: DockerWorkloadProviderConfiguration = .default,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.configuration = configuration
        self.injectedTransport = transport
        self.now = now
    }

    public func sampleWithSnapshot() -> WorkloadSamplingResult {
        let snapshot = fetchSnapshot()
        let sample = snapshot.availability == .available
            ? MetricSample(
                timestamp: snapshot.capturedAt,
                value: Double(snapshot.runningCount),
                unit: .count,
                detail: [
                    "total": Double(snapshot.totalCount),
                    "running": Double(snapshot.runningCount),
                    "issues": Double(snapshot.issueCount)
                ]
            )
            : nil
        return WorkloadSamplingResult(
            sample: sample,
            snapshot: snapshot
        )
    }

    public func fetchSnapshot() -> WorkloadSnapshot {
        fetchLock.lock()
        defer { fetchLock.unlock() }
        return fetchSnapshotLocked()
    }

    private func fetchSnapshotLocked() -> WorkloadSnapshot {
        let capturedAt = now()
        let transport = injectedTransport ?? DockerUnixSocketTransport(
            socketPath: Self.defaultSocketPath()
        )
        let deadline = ProcessInfo.processInfo.systemUptime
            + configuration.cycleTimeout
        var requestCount = 0

        do {
            let engine = try readEngineInfoIfNeeded(
                transport: transport,
                deadline: deadline,
                requestCount: &requestCount
            )
            let listData = try request(
                "/containers/json?all=1",
                transport: transport,
                deadline: deadline,
                requestCount: &requestCount
            )
            let decodedList = try JSONDecoder().decode(
                [DockerContainerSummary].self,
                from: listData
            )
            try ensureWithinDeadline(deadline)
            guard Self.hasValidContainerIDs(decodedList) else {
                throw DockerTransportError.malformedResponse
            }
            let boundedList = decodedList.filter(Self.hasBoundedMetadata)
            let metadataWasOmitted = boundedList.count != decodedList.count
            let listWasTruncated = boundedList.count
                > configuration.maximumListedWorkloads
            let listed = Array(
                boundedList.prefix(configuration.maximumListedWorkloads)
            )
            let listedIDs = Set(listed.map(\.id))
            inspectCache = inspectCache.filter {
                listedIDs.contains($0.key)
                    && Self.age(of: $0.value.fetchedAt, at: capturedAt).map {
                        $0 <= configuration.metadataMaximumAge
                    } == true
            }
            restartObservations = restartObservations.filter {
                listedIDs.contains($0.key)
            }
            restartEvents = restartEvents.filter { listedIDs.contains($0.key) }

            var partial = listWasTruncated || metadataWasOmitted
            refreshImagesIfNeeded(
                listed: listed,
                capturedAt: capturedAt,
                transport: transport,
                deadline: deadline,
                requestCount: &requestCount,
                partial: &partial
            )

            let inspectCandidates = listed.sorted(by: Self.enrichmentOrder).filter {
                guard let cached = inspectCache[$0.id] else { return true }
                return Self.age(of: cached.fetchedAt, at: capturedAt).map {
                    $0 >= configuration.metadataRefreshInterval
                } ?? true
            }
            let selectedInspect = Self.roundRobin(
                inspectCandidates,
                limit: configuration.maximumMetadataRequestsPerCycle,
                cursor: &metadataCursor
            )
            if inspectCandidates.count > selectedInspect.count { partial = true }
            var refreshedInspectIDs: Set<String> = []
            for item in selectedInspect {
                guard canRequest(deadline: deadline, requestCount: requestCount) else {
                    partial = true
                    break
                }
                do {
                    let data = try request(
                        "/containers/\(Self.pathComponent(item.id))/json",
                        transport: transport,
                        deadline: deadline,
                        requestCount: &requestCount,
                        maximumResponseBytes: Self.maximumInspectResponseBytes
                    )
                    let inspect = try JSONDecoder().decode(
                        DockerContainerInspect.self,
                        from: data
                    )
                    guard Self.hasBoundedMetadata(inspect) else {
                        throw DockerTransportError.malformedResponse
                    }
                    inspectCache[item.id] = TimedInspect(
                        value: inspect,
                        fetchedAt: capturedAt
                    )
                    trimInspectCache()
                    refreshedInspectIDs.insert(item.id)
                } catch {
                    // Optional enrichment never turns a valid engine/list response into
                    // a fabricated connection failure. A prior value remains last-known.
                    partial = true
                }
            }
            let inspectValues = Dictionary(uniqueKeysWithValues: listed.compactMap {
                item -> (String, DockerContainerInspect)? in
                guard let cached = inspectCache[item.id],
                      Self.age(of: cached.fetchedAt, at: capturedAt).map({
                          $0 <= configuration.metadataMaximumAge
                      }) == true
                else { return nil }
                return (item.id, cached.value)
            })
            if inspectValues.count < listed.count { partial = true }
            let recentRestarts = updateRestartHistory(
                listedIDs: listedIDs,
                refreshedInspectIDs: refreshedInspectIDs,
                inspectValues: inspectValues,
                capturedAt: capturedAt
            )

            let running = listed.filter {
                Self.workloadState($0.state) == .running
            }.sorted { $0.id < $1.id }
            let runningIDs = Set(running.map(\.id))
            cpuCounters = cpuCounters.filter {
                runningIDs.contains($0.key)
                    && Self.age(of: $0.value.observedAt, at: capturedAt).map {
                        $0 <= configuration.statisticsMaximumAge
                    } == true
            }
            statisticsCache = statisticsCache.filter {
                runningIDs.contains($0.key)
                    && Self.age(of: $0.value.fetchedAt, at: capturedAt).map {
                        $0 <= configuration.statisticsMaximumAge
                    } == true
            }
            let selectedStatistics = Self.roundRobin(
                running,
                limit: configuration.maximumStatisticsRequestsPerCycle,
                cursor: &statisticsCursor
            )
            for item in selectedStatistics {
                guard canRequest(deadline: deadline, requestCount: requestCount) else {
                    partial = true
                    break
                }
                do {
                    let data = try request(
                        "/containers/\(Self.pathComponent(item.id))/stats?stream=false&one-shot=true",
                        transport: transport,
                        deadline: deadline,
                        requestCount: &requestCount,
                        maximumResponseBytes: Self.maximumStatisticsResponseBytes
                    )
                    let stats = try JSONDecoder().decode(
                        DockerContainerStats.self,
                        from: data
                    )
                    guard Self.hasBoundedMetadata(stats) else {
                        throw DockerTransportError.malformedResponse
                    }
                    try ensureWithinDeadline(deadline)
                    let currentCounters = Self.cpuCounters(stats.cpuStats)
                    let responsePrevious = Self.cpuCounters(stats.preCPUStats)
                    let cachedPrevious = cpuCounters[item.id]?.value
                    let priorCounters = responsePrevious ?? cachedPrevious
                    let percent = Self.cpuPercent(
                        current: currentCounters,
                        previous: priorCounters
                    )
                    if let currentCounters {
                        cpuCounters[item.id] = TimedCPUCounters(
                            value: currentCounters,
                            observedAt: capturedAt
                        )
                    }
                    statisticsCache[item.id] = TimedStatistics(
                        cpuPercent: percent,
                        memoryUsageBytes: Self.memoryUsage(stats),
                        memoryLimitBytes: stats.memoryStats?.limit.flatMap {
                            $0 > 0 ? $0 : nil
                        },
                        fetchedAt: capturedAt
                    )
                } catch {
                    partial = true
                }
            }
            let statistics = statisticsCache
            if running.contains(where: { statistics[$0.id] == nil }) {
                partial = true
            }

            try ensureWithinDeadline(deadline)
            let workloads = listed.map { item in
                makeWorkload(
                    item,
                    inspect: inspectValues[item.id],
                    statistics: statistics[item.id],
                    recentRestartCount: recentRestarts[item.id]
                )
            }.sorted(by: Self.presentationOrder)
            let summaryIssueIDs = Set(decodedList.compactMap {
                Self.summaryHasOperationalIssue($0) ? $0.id : nil
            })
            let detailedIssueIDs = Set(workloads.compactMap {
                $0.hasOperationalIssue ? $0.id : nil
            })
            return publish(WorkloadSnapshot(
                capturedAt: capturedAt,
                availability: .available,
                engine: engine,
                workloads: workloads,
                totalCount: decodedList.count,
                runningCount: decodedList.lazy.filter {
                    Self.workloadState($0.state) == .running
                }.count,
                issueCount: summaryIssueIDs.union(detailedIssueIDs).count,
                detailsArePartial: partial
            ))
        } catch {
            resetDynamicCaches()
            return publish(WorkloadSnapshot(
                capturedAt: capturedAt,
                availability: Self.availability(for: error),
                engine: nil
            ))
        }
    }

    private func resetDynamicCaches() {
        engineInfo = nil
        inspectCache = [:]
        imageCache = [:]
        imagesAttemptedAt = nil
        imageRefreshFailed = false
        metadataCursor = 0
        cpuCounters = [:]
        statisticsCache = [:]
        statisticsCursor = 0
        restartObservations = [:]
        restartEvents = [:]
    }

    private func publish(_ snapshot: WorkloadSnapshot) -> WorkloadSnapshot {
        snapshotLock.lock()
        storedSnapshot = snapshot
        snapshotLock.unlock()
        return snapshot
    }

    private func readEngineInfoIfNeeded(
        transport: any DockerAPITransport,
        deadline: TimeInterval,
        requestCount: inout Int
    ) throws -> WorkloadEngineInfo {
        if let engineInfo { return engineInfo }
        let data = try request(
            "/version",
            transport: transport,
            deadline: deadline,
            requestCount: &requestCount,
            maximumResponseBytes: Self.maximumVersionResponseBytes
        )
        let version = try JSONDecoder().decode(DockerVersion.self, from: data)
        guard Self.hasBoundedMetadata(version) else {
            throw DockerTransportError.malformedResponse
        }
        try ensureWithinDeadline(deadline)
        let info = WorkloadEngineInfo(
            runtime: .docker,
            name: version.platform?.name?.nilIfEmpty ?? "Docker",
            version: version.version?.nilIfEmpty,
            apiVersion: version.apiVersion?.nilIfEmpty
        )
        engineInfo = info
        return info
    }

    private func refreshImagesIfNeeded(
        listed: [DockerContainerSummary],
        capturedAt: Date,
        transport: any DockerAPITransport,
        deadline: TimeInterval,
        requestCount: inout Int,
        partial: inout Bool
    ) {
        let imageIDs = Set(listed.compactMap(\.imageID))
        guard !imageIDs.isEmpty else {
            imageCache = [:]
            imagesAttemptedAt = nil
            imageRefreshFailed = false
            return
        }
        let cacheExpired = imagesAttemptedAt.map {
            Self.age(of: $0, at: capturedAt).map {
                $0 >= configuration.imageRefreshInterval
            } ?? true
        } ?? true
        guard cacheExpired else {
            if imageRefreshFailed
                || !imageIDs.allSatisfy({ imageCache[$0] != nil }) {
                partial = true
            }
            return
        }
        guard canRequest(deadline: deadline, requestCount: requestCount) else {
            partial = true
            return
        }
        imagesAttemptedAt = capturedAt
        imageRefreshFailed = true
        do {
            let data = try request(
                "/images/json?all=0",
                transport: transport,
                deadline: deadline,
                requestCount: &requestCount
            )
            let images = try JSONDecoder().decode(
                [DockerImageSummary].self,
                from: data
            )
            guard images.count <= Self.maximumImageSummaryCount,
                  images.allSatisfy(Self.hasBoundedMetadata)
            else {
                throw DockerTransportError.malformedResponse
            }
            try ensureWithinDeadline(deadline)
            imageCache = Dictionary(
                images.lazy.filter { imageIDs.contains($0.id) }.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            imageRefreshFailed = false
            if !imageIDs.allSatisfy({ imageCache[$0] != nil }) {
                partial = true
            }
        } catch {
            partial = true
        }
    }

    private func request(
        _ path: String,
        transport: any DockerAPITransport,
        deadline: TimeInterval,
        requestCount: inout Int,
        maximumResponseBytes: Int? = nil
    ) throws -> Data {
        guard canRequest(deadline: deadline, requestCount: requestCount) else {
            throw DockerTransportError.timedOut
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        requestCount += 1
        let response = try transport.execute(DockerAPIRequest(
            path: path,
            timeout: min(configuration.requestTimeout, remaining),
            maximumResponseBytes: min(
                maximumResponseBytes ?? configuration.maximumResponseBytes,
                configuration.maximumResponseBytes
            )
        ))
        guard (200..<300).contains(response.statusCode) else {
            if response.statusCode == 401 || response.statusCode == 403 {
                throw DockerTransportError.socketInaccessible
            }
            throw DockerTransportError.httpStatus(response.statusCode)
        }
        try ensureWithinDeadline(deadline)
        return response.body
    }

    private func canRequest(deadline: TimeInterval, requestCount: Int) -> Bool {
        requestCount < configuration.maximumRequestsPerCycle
            && ProcessInfo.processInfo.systemUptime < deadline
    }

    private func ensureWithinDeadline(_ deadline: TimeInterval) throws {
        guard ProcessInfo.processInfo.systemUptime < deadline else {
            throw DockerTransportError.timedOut
        }
    }

    private func trimInspectCache() {
        guard inspectCache.count > Self.maximumCachedInspects else { return }
        let removeCount = inspectCache.count - Self.maximumCachedInspects
        for key in inspectCache.sorted(by: {
            $0.value.fetchedAt < $1.value.fetchedAt
        }).prefix(removeCount).map(\.key) {
            inspectCache[key] = nil
        }
    }

    private static func age(of date: Date, at currentDate: Date) -> TimeInterval? {
        let value = currentDate.timeIntervalSince(date)
        return value >= 0 ? value : nil
    }

    private static func roundRobin<Element>(
        _ values: [Element],
        limit: Int,
        cursor: inout Int
    ) -> [Element] {
        guard !values.isEmpty, limit > 0 else {
            cursor = 0
            return []
        }
        let count = min(limit, values.count)
        let start = cursor % values.count
        let selected = (0..<count).map { values[(start + $0) % values.count] }
        cursor = (start + count) % values.count
        return selected
    }

    private func updateRestartHistory(
        listedIDs: Set<String>,
        refreshedInspectIDs: Set<String>,
        inspectValues: [String: DockerContainerInspect],
        capturedAt: Date
    ) -> [String: UInt64] {
        let window: TimeInterval = 10 * 60
        let cutoff = capturedAt.addingTimeInterval(-window)
        for id in listedIDs {
            guard let observation = restartObservations[id],
                  Self.age(of: observation.observedAt, at: capturedAt).map({
                      $0 <= window
                  }) == true
            else {
                restartObservations[id] = nil
                restartEvents[id] = nil
                continue
            }
            restartEvents[id] = restartEvents[id, default: []].filter {
                $0.observedAt >= cutoff && $0.observedAt <= capturedAt
            }
        }

        for id in refreshedInspectIDs {
            guard let count = inspectValues[id]?.restartCount else {
                restartObservations[id] = nil
                restartEvents[id] = nil
                continue
            }
            if let previous = restartObservations[id] {
                let elapsed = capturedAt.timeIntervalSince(previous.observedAt)
                if elapsed >= 0, elapsed <= window, count >= previous.count {
                    let delta = count - previous.count
                    if delta > 0 {
                        restartEvents[id, default: []].append(RestartEvent(
                            observedAt: capturedAt,
                            count: delta
                        ))
                    }
                } else {
                    restartEvents[id] = []
                }
            }
            restartObservations[id] = RestartObservation(
                count: count,
                observedAt: capturedAt
            )
        }

        return Dictionary(uniqueKeysWithValues: listedIDs.compactMap { id in
            guard restartObservations[id] != nil else { return nil }
            let count = restartEvents[id, default: []].reduce(UInt64(0)) {
                let (sum, overflow) = $0.addingReportingOverflow($1.count)
                return overflow ? .max : sum
            }
            return (id, count)
        })
    }

    private func makeWorkload(
        _ item: DockerContainerSummary,
        inspect: DockerContainerInspect?,
        statistics: TimedStatistics?,
        recentRestartCount: UInt64?
    ) -> Workload {
        let labels = inspect?.config?.labels ?? item.labels ?? [:]
        let imageSummary = item.imageID.flatMap { imageCache[$0] }
        let project = Self.projectMetadata(labels: labels)
        let state = Self.workloadState(item.state)
        return Workload(
            id: item.id,
            name: Self.containerName(item.names.first, fallback: item.id),
            state: state,
            health: Self.healthState(
                inspect: inspect,
                status: item.status,
                workloadState: state
            ),
            cpuPercent: statistics?.cpuPercent,
            memoryUsageBytes: statistics?.memoryUsageBytes,
            memoryLimitBytes: statistics?.memoryLimitBytes,
            statisticsCapturedAt: statistics?.fetchedAt,
            restartCount: inspect?.restartCount,
            recentRestartCount: recentRestartCount,
            image: WorkloadImage(
                identifier: item.imageID,
                reference: item.image,
                repositoryTags: imageSummary?.repoTags ?? [],
                createdAt: imageSummary.flatMap {
                    $0.created > 0
                        ? Date(timeIntervalSince1970: TimeInterval($0.created))
                        : nil
                }
            ),
            createdAt: item.created > 0
                ? Date(timeIntervalSince1970: TimeInterval(item.created))
                : nil,
            ports: Self.ports(summary: item, inspect: inspect),
            labels: labels,
            project: project,
            repositoryRoute: Self.repositoryRoute(labels: labels),
            volumes: Self.volumes(inspect?.mounts ?? [])
        )
    }

    private static func cpuCounters(_ stats: DockerCPUStats?) -> CPUCounters? {
        guard let total = stats?.cpuUsage?.totalUsage,
              let system = stats?.systemCPUUsage
        else { return nil }
        let onlineCPUs = stats?.onlineCPUs
            ?? UInt64(stats?.cpuUsage?.perCPUUsage?.count ?? 0)
        guard onlineCPUs > 0,
              onlineCPUs <= UInt64(maximumCPUCount) else { return nil }
        return CPUCounters(total: total, system: system, onlineCPUs: onlineCPUs)
    }

    private static func cpuPercent(
        current: CPUCounters?,
        previous: CPUCounters?
    ) -> Double? {
        guard let current, let previous,
              previous.total > 0,
              previous.system > 0,
              current.total >= previous.total,
              current.system > previous.system
        else { return nil }
        let cpuDelta = Double(current.total - previous.total)
        let systemDelta = Double(current.system - previous.system)
        let onlineCPUs = max(current.onlineCPUs, previous.onlineCPUs)
        let percent = (cpuDelta / systemDelta) * Double(onlineCPUs) * 100
        guard percent.isFinite else { return nil }
        return min(max(percent, 0), Double(onlineCPUs) * 100)
    }

    private static func memoryUsage(_ stats: DockerContainerStats) -> UInt64? {
        guard let usage = stats.memoryStats?.usage else { return nil }
        let values = stats.memoryStats?.stats ?? [:]
        let cache = values["total_inactive_file"]
            ?? values["inactive_file"]
            ?? values["cache"]
            ?? 0
        return usage >= cache ? usage - cache : usage
    }

    static func projectMetadata(
        labels: [String: String]
    ) -> WorkloadProjectMetadata? {
        let name = labels["com.docker.compose.project"]?.nilIfEmpty
        let service = labels["com.docker.compose.service"]?.nilIfEmpty
        let workingDirectory = labels[
            "com.docker.compose.project.working_dir"
        ]?.nilIfEmpty
        let configurationFiles = labels[
            "com.docker.compose.project.config_files"
        ]?.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty } ?? []
        guard name != nil || service != nil || workingDirectory != nil
                || !configurationFiles.isEmpty else { return nil }
        return WorkloadProjectMetadata(
            name: name,
            service: service,
            workingDirectory: workingDirectory,
            configurationFiles: configurationFiles
        )
    }

    static func repositoryPath(labels: [String: String]) -> String? {
        let candidates = [
            labels["com.docker.compose.project.working_dir"],
            labels["devcontainer.local_folder"],
            labels["com.visualstudio.code.devcontainers.local_folder"]
        ]
        for candidate in candidates.compactMap({ $0?.nilIfEmpty }) {
            guard candidate.hasPrefix("/"),
                  candidate.unicodeScalars.allSatisfy({
                      !CharacterSet.controlCharacters.contains($0)
                  }) else {
                continue
            }
            let standardized = URL(fileURLWithPath: candidate)
                .standardizedFileURL.path
            if standardized != "/" { return standardized }
        }
        return nil
    }

    private static func repositoryRoute(
        labels: [String: String]
    ) -> WorkloadRepositoryRoute? {
        guard let path = repositoryPath(labels: labels) else { return nil }
        return WorkloadRepositoryRoute(directoryURL: URL(
            fileURLWithPath: path,
            isDirectory: true
        ))
    }

    private static func ports(
        summary: DockerContainerSummary,
        inspect: DockerContainerInspect?
    ) -> [WorkloadPort] {
        var result = Set((summary.ports ?? []).compactMap { port -> WorkloadPort? in
            guard let privatePort = UInt16(exactly: port.privatePort) else { return nil }
            return WorkloadPort(
                privatePort: privatePort,
                publicPort: port.publicPort.flatMap(UInt16.init(exactly:)),
                hostAddress: port.ip?.nilIfEmpty,
                transport: port.type
            )
        })
        let exposed = Set(
            inspect?.config?.exposedPorts?.keys.map { $0 } ?? []
        )
        let bindings = inspect?.networkSettings?.ports ?? [:]
        for descriptor in exposed.union(bindings.keys) {
            guard let parsed = parsePortDescriptor(descriptor) else { continue }
            if let optionalBindings = bindings[descriptor],
               let concreteBindings = optionalBindings,
               !concreteBindings.isEmpty {
                for binding in concreteBindings {
                    result.insert(WorkloadPort(
                        privatePort: parsed.port,
                        publicPort: binding.hostPort.flatMap(UInt16.init),
                        hostAddress: binding.hostIP?.nilIfEmpty,
                        transport: parsed.transport
                    ))
                }
            } else {
                result.insert(WorkloadPort(
                    privatePort: parsed.port,
                    transport: parsed.transport
                ))
            }
        }
        return result.sorted {
            if $0.privatePort != $1.privatePort {
                return $0.privatePort < $1.privatePort
            }
            if $0.publicPort != $1.publicPort {
                return ($0.publicPort ?? 0) < ($1.publicPort ?? 0)
            }
            return $0.transport < $1.transport
        }
    }

    private static func parsePortDescriptor(
        _ descriptor: String
    ) -> (port: UInt16, transport: String)? {
        let parts = descriptor.split(separator: "/", maxSplits: 1)
        guard parts.count == 2, let port = UInt16(parts[0]) else { return nil }
        return (port, String(parts[1]))
    }

    private static func volumes(_ mounts: [DockerMount]) -> [WorkloadVolume] {
        mounts.compactMap { mount in
            guard let destination = mount.destination?.nilIfEmpty else { return nil }
            let kind: WorkloadVolumeKind
            switch mount.type {
            case "volume": kind = .volume
            case "bind": kind = .bind
            case "tmpfs": kind = .tmpfs
            default: kind = .other
            }
            // Docker's regular inspect and stats endpoints do not report an accurate
            // volume size. Do not run `system/df` or walk mounts on every sample.
            return WorkloadVolume(
                name: mount.name?.nilIfEmpty,
                destination: destination,
                kind: kind
            )
        }.sorted { $0.destination < $1.destination }
    }

    private static func healthState(
        inspect: DockerContainerInspect?,
        status: String?,
        workloadState: WorkloadState
    ) -> WorkloadHealthState? {
        guard workloadState == .running else { return nil }
        if let status = status?.lowercased() {
            if status.contains("(unhealthy)") { return .unhealthy }
            if status.contains("(health: starting)") { return .starting }
            if status.contains("(healthy)") { return .healthy }
        }
        if let inspect {
            guard let state = inspect.state else { return nil }
            guard let health = state.health else { return .notConfigured }
            return healthState(health.status) ?? .unknown
        }
        return nil
    }

    private static func summaryHasOperationalIssue(
        _ item: DockerContainerSummary
    ) -> Bool {
        let state = workloadState(item.state)
        if state == .restarting || state == .dead { return true }
        return state == .running
            && item.status?.lowercased().contains("(unhealthy)") == true
    }

    private static func healthState(_ value: String?) -> WorkloadHealthState? {
        switch value?.lowercased() {
        case "healthy": return .healthy
        case "unhealthy": return .unhealthy
        case "starting": return .starting
        case .some: return .unknown
        case nil: return nil
        }
    }

    private static func workloadState(_ value: String?) -> WorkloadState {
        switch value?.lowercased() {
        case "created": return .created
        case "running": return .running
        case "paused": return .paused
        case "restarting": return .restarting
        case "exited": return .exited
        case "removing": return .removing
        case "dead": return .dead
        default: return .unknown
        }
    }

    private static func enrichmentOrder(
        _ lhs: DockerContainerSummary,
        _ rhs: DockerContainerSummary
    ) -> Bool {
        let leftRank = stateRank(workloadState(lhs.state))
        let rightRank = stateRank(workloadState(rhs.state))
        if leftRank != rightRank { return leftRank < rightRank }
        return containerName(lhs.names.first, fallback: lhs.id)
            .localizedStandardCompare(
                containerName(rhs.names.first, fallback: rhs.id)
            ) == .orderedAscending
    }

    private static func presentationOrder(_ lhs: Workload, _ rhs: Workload) -> Bool {
        let leftIssue = lhs.hasOperationalIssue
        let rightIssue = rhs.hasOperationalIssue
        if leftIssue != rightIssue { return leftIssue }
        let leftRank = stateRank(lhs.state)
        let rightRank = stateRank(rhs.state)
        if leftRank != rightRank { return leftRank < rightRank }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }

    private static func stateRank(_ state: WorkloadState) -> Int {
        switch state {
        case .restarting, .dead: return 0
        case .running: return 1
        case .paused: return 2
        case .created: return 3
        case .exited, .removing: return 4
        case .unknown: return 5
        }
    }

    private static func containerName(_ name: String?, fallback: String) -> String {
        let cleaned = name?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if let cleaned = cleaned?.nilIfEmpty { return cleaned }
        return String(fallback.prefix(12))
    }

    private static func pathComponent(_ value: String) -> String {
        value.addingPercentEncoding(
            withAllowedCharacters: CharacterSet.alphanumerics.union(
                CharacterSet(charactersIn: "-._~")
            )
        ) ?? ""
    }

    private static func hasValidContainerIDs(
        _ containers: [DockerContainerSummary]
    ) -> Bool {
        var ids: Set<String> = []
        ids.reserveCapacity(containers.count)
        for container in containers {
            let bytes = container.id.utf8
            guard !bytes.isEmpty,
                  bytes.count <= 128,
                  bytes.allSatisfy({ byte in
                      (48...57).contains(byte)
                          || (65...90).contains(byte)
                          || (97...122).contains(byte)
                          || byte == 45 || byte == 46 || byte == 95
                  }),
                  ids.insert(container.id).inserted else {
                return false
            }
        }
        return true
    }

    private static func hasBoundedMetadata(_ version: DockerVersion) -> Bool {
        metadataStringIsBounded(version.platform?.name)
            && metadataStringIsBounded(version.version)
            && metadataStringIsBounded(version.apiVersion)
    }

    private static func hasBoundedMetadata(
        _ summary: DockerContainerSummary
    ) -> Bool {
        guard metadataCollectionIsBounded(summary.names),
              summary.names.allSatisfy(metadataStringIsBounded),
              metadataStringIsBounded(summary.image),
              metadataStringIsBounded(summary.imageID),
              metadataStringIsBounded(summary.state),
              metadataStringIsBounded(summary.status),
              metadataCollectionIsBounded(summary.ports),
              metadataCollectionIsBounded(summary.labels),
              metadataDictionaryIsBounded(summary.labels)
        else { return false }
        return summary.ports?.allSatisfy {
            metadataStringIsBounded($0.ip)
                && metadataStringIsBounded($0.type)
        } ?? true
    }

    private static func hasBoundedMetadata(
        _ inspect: DockerContainerInspect
    ) -> Bool {
        guard metadataStringIsBounded(inspect.state?.status),
              metadataStringIsBounded(inspect.state?.health?.status),
              metadataDictionaryIsBounded(inspect.config?.labels),
              metadataCollectionIsBounded(inspect.config?.exposedPorts),
              inspect.config?.exposedPorts?.keys.allSatisfy(
                  metadataStringIsBounded
              ) ?? true,
              metadataCollectionIsBounded(inspect.networkSettings?.ports),
              metadataCollectionIsBounded(inspect.mounts)
        else { return false }

        if let ports = inspect.networkSettings?.ports {
            var bindingCount = 0
            for (descriptor, bindings) in ports {
                guard metadataStringIsBounded(descriptor) else { return false }
                guard let bindings else { continue }
                guard bindings.count <= maximumMetadataCollectionCount,
                      bindingCount
                        <= maximumMetadataCollectionCount - bindings.count
                else { return false }
                bindingCount += bindings.count
                guard bindings.allSatisfy({
                    metadataStringIsBounded($0.hostIP)
                        && metadataStringIsBounded($0.hostPort)
                }) else { return false }
            }
        }
        return inspect.mounts?.allSatisfy {
            metadataStringIsBounded($0.type)
                && metadataStringIsBounded($0.name)
                && metadataStringIsBounded($0.destination)
        } ?? true
    }

    private static func hasBoundedMetadata(_ image: DockerImageSummary) -> Bool {
        metadataStringIsBounded(image.id)
            && metadataCollectionIsBounded(image.repoTags)
            && (image.repoTags?.allSatisfy(metadataStringIsBounded) ?? true)
    }

    private static func hasBoundedMetadata(_ stats: DockerContainerStats) -> Bool {
        let cpuCollections = [
            stats.cpuStats?.cpuUsage?.perCPUUsage,
            stats.preCPUStats?.cpuUsage?.perCPUUsage
        ]
        let onlineCPUCounts = [
            stats.cpuStats?.onlineCPUs,
            stats.preCPUStats?.onlineCPUs
        ]
        guard cpuCollections.allSatisfy({ ($0?.count ?? 0) <= maximumCPUCount }),
              onlineCPUCounts.allSatisfy({
                  ($0 ?? 0) <= UInt64(maximumCPUCount)
              }),
              metadataCollectionIsBounded(stats.memoryStats?.stats)
        else { return false }
        return stats.memoryStats?.stats?.keys.allSatisfy(
            metadataStringIsBounded
        ) ?? true
    }

    private static func metadataStringIsBounded(_ value: String?) -> Bool {
        (value?.utf8.count ?? 0) <= maximumMetadataStringBytes
    }

    private static func metadataStringIsBounded(_ value: String) -> Bool {
        value.utf8.count <= maximumMetadataStringBytes
    }

    private static func metadataCollectionIsBounded<CollectionValue: Collection>(
        _ value: CollectionValue?
    ) -> Bool {
        (value?.count ?? 0) <= maximumMetadataCollectionCount
    }

    private static func metadataDictionaryIsBounded(
        _ value: [String: String]?
    ) -> Bool {
        guard metadataCollectionIsBounded(value) else { return false }
        guard value?.allSatisfy({
            metadataStringIsBounded($0.key)
                && metadataStringIsBounded($0.value)
        }) ?? true else { return false }
        guard let configurationFiles = value?[
            "com.docker.compose.project.config_files"
        ] else { return true }
        return configurationFiles.utf8.lazy.filter { $0 == 44 }.prefix(
            maximumMetadataCollectionCount
        ).count < maximumMetadataCollectionCount
    }

    static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> String {
        if let host = environment["DOCKER_HOST"],
           host.hasPrefix("unix://") {
            let path = String(host.dropFirst("unix://".count))
            if path.hasPrefix("/") && !path.contains("\0") { return path }
        }
        let candidates = [
            "\(homeDirectory)/.docker/run/docker.sock",
            "/var/run/docker.sock"
        ]
        return candidates.first(where: fileExists) ?? candidates[0]
    }

    private static func availability(for error: Error) -> WorkloadEngineAvailability {
        guard let error = error as? DockerTransportError else {
            return .invalidResponse
        }
        switch error {
        case .socketNotFound, .connectionFailed:
            return .engineUnavailable
        case .socketInaccessible:
            return .socketInaccessible
        case .timedOut:
            return .timedOut
        case .responseTooLarge:
            return .responseTooLarge
        case .malformedResponse, .invalidRequest, .httpStatus:
            return .invalidResponse
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

private struct DockerVersion: Decodable {
    struct Platform: Decodable {
        let name: String?
        enum CodingKeys: String, CodingKey { case name = "Name" }
    }
    let platform: Platform?
    let version: String?
    let apiVersion: String?

    enum CodingKeys: String, CodingKey {
        case platform = "Platform"
        case version = "Version"
        case apiVersion = "ApiVersion"
    }
}

private struct DockerContainerSummary: Decodable {
    let id: String
    let names: [String]
    let image: String
    let imageID: String?
    let created: Int64
    let state: String?
    let status: String?
    let ports: [DockerPortSummary]?
    let labels: [String: String]?

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case names = "Names"
        case image = "Image"
        case imageID = "ImageID"
        case created = "Created"
        case state = "State"
        case status = "Status"
        case ports = "Ports"
        case labels = "Labels"
    }
}

private struct DockerPortSummary: Decodable {
    let ip: String?
    let privatePort: Int
    let publicPort: Int?
    let type: String

    enum CodingKeys: String, CodingKey {
        case ip = "IP"
        case privatePort = "PrivatePort"
        case publicPort = "PublicPort"
        case type = "Type"
    }
}

private struct DockerContainerInspect: Decodable {
    let state: DockerInspectState?
    let restartCount: UInt64?
    let config: DockerInspectConfig?
    let networkSettings: DockerNetworkSettings?
    let mounts: [DockerMount]?

    enum CodingKeys: String, CodingKey {
        case state = "State"
        case restartCount = "RestartCount"
        case config = "Config"
        case networkSettings = "NetworkSettings"
        case mounts = "Mounts"
    }
}

private struct DockerInspectState: Decodable {
    let status: String?
    let health: DockerInspectHealth?

    enum CodingKeys: String, CodingKey {
        case status = "Status"
        case health = "Health"
    }
}

private struct DockerInspectHealth: Decodable {
    let status: String?
    enum CodingKeys: String, CodingKey { case status = "Status" }
}

private struct DockerInspectConfig: Decodable {
    let labels: [String: String]?
    let exposedPorts: [String: DockerEmptyObject]?

    enum CodingKeys: String, CodingKey {
        case labels = "Labels"
        case exposedPorts = "ExposedPorts"
    }
}

private struct DockerEmptyObject: Decodable {}

private struct DockerNetworkSettings: Decodable {
    let ports: [String: [DockerPortBinding]?]?
    enum CodingKeys: String, CodingKey { case ports = "Ports" }
}

private struct DockerPortBinding: Decodable {
    let hostIP: String?
    let hostPort: String?

    enum CodingKeys: String, CodingKey {
        case hostIP = "HostIp"
        case hostPort = "HostPort"
    }
}

private struct DockerMount: Decodable {
    let type: String?
    let name: String?
    let destination: String?

    enum CodingKeys: String, CodingKey {
        case type = "Type"
        case name = "Name"
        case destination = "Destination"
    }
}

private struct DockerImageSummary: Decodable {
    let id: String
    let repoTags: [String]?
    let created: Int64

    enum CodingKeys: String, CodingKey {
        case id = "Id"
        case repoTags = "RepoTags"
        case created = "Created"
    }
}

private struct DockerContainerStats: Decodable {
    let cpuStats: DockerCPUStats?
    let preCPUStats: DockerCPUStats?
    let memoryStats: DockerMemoryStats?

    enum CodingKeys: String, CodingKey {
        case cpuStats = "cpu_stats"
        case preCPUStats = "precpu_stats"
        case memoryStats = "memory_stats"
    }
}

private struct DockerCPUStats: Decodable {
    let cpuUsage: DockerCPUUsage?
    let systemCPUUsage: UInt64?
    let onlineCPUs: UInt64?

    enum CodingKeys: String, CodingKey {
        case cpuUsage = "cpu_usage"
        case systemCPUUsage = "system_cpu_usage"
        case onlineCPUs = "online_cpus"
    }
}

private struct DockerCPUUsage: Decodable {
    let totalUsage: UInt64?
    let perCPUUsage: [UInt64]?

    enum CodingKeys: String, CodingKey {
        case totalUsage = "total_usage"
        case perCPUUsage = "percpu_usage"
    }
}

private struct DockerMemoryStats: Decodable {
    let usage: UInt64?
    let limit: UInt64?
    let stats: [String: UInt64]?
}
