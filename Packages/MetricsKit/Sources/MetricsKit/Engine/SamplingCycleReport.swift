import Foundation

/// Per-metric results from one or more scheduler passes.
///
/// Heavy or inactive providers that were intentionally skipped are absent from both
/// collections. A failed metric is one whose provider was attempted but returned no
/// sample. A coalesced report can contain both the latest valid sample and subsequent
/// failure attempts for one metric, preserving last-known-value semantics. Multiple passes
/// are represented only when main-actor delivery was coalesced.
public struct SamplingCycleReport: Sendable {
    public let samples: [MetricID: MetricSample]
    public let failedMetricIDs: Set<MetricID>
    /// Number of consecutive failed attempts represented for each failed metric.
    /// This can exceed one when UI delivery was coalesced while the main actor was busy.
    public let failedAttemptCounts: [MetricID: Int]
    public let workloadSnapshots: [MetricID: WorkloadSnapshot]

    public init(
        samples: [MetricID: MetricSample],
        failedMetricIDs: Set<MetricID>,
        workloadSnapshots: [MetricID: WorkloadSnapshot] = [:]
    ) {
        self.samples = samples
        self.failedMetricIDs = failedMetricIDs
        self.failedAttemptCounts = Dictionary(
            uniqueKeysWithValues: failedMetricIDs.map { ($0, 1) }
        )
        self.workloadSnapshots = workloadSnapshots
    }

    private init(
        samples: [MetricID: MetricSample],
        failedMetricIDs: Set<MetricID>,
        failedAttemptCounts: [MetricID: Int],
        workloadSnapshots: [MetricID: WorkloadSnapshot]
    ) {
        self.samples = samples
        self.failedMetricIDs = failedMetricIDs
        self.failedAttemptCounts = failedAttemptCounts
        self.workloadSnapshots = workloadSnapshots
    }

    /// Keeps the newest attempt for each metric while preserving failure streaks and
    /// workload snapshots for metrics that were skipped by later scheduler passes.
    func coalescing(with newer: SamplingCycleReport) -> SamplingCycleReport {
        var samples = self.samples
        var failedMetricIDs = self.failedMetricIDs
        var failedAttemptCounts = self.failedAttemptCounts
        var workloadSnapshots = self.workloadSnapshots

        for id in newer.samples.keys {
            samples[id] = newer.samples[id]
            failedMetricIDs.remove(id)
            failedAttemptCounts[id] = nil
        }
        for id in newer.failedMetricIDs {
            failedMetricIDs.insert(id)
            let priorCount = failedAttemptCounts[id] ?? 0
            let additionalCount = newer.failedAttemptCounts[id] ?? 1
            failedAttemptCounts[id] = priorCount > Int.max - additionalCount
                ? Int.max
                : priorCount + additionalCount
        }

        let attemptedMetricIDs = Set(newer.samples.keys)
            .union(newer.failedMetricIDs)
        for id in attemptedMetricIDs where newer.workloadSnapshots[id] == nil {
            workloadSnapshots[id] = nil
        }
        workloadSnapshots.merge(newer.workloadSnapshots) { _, newest in newest }

        return SamplingCycleReport(
            samples: samples,
            failedMetricIDs: failedMetricIDs,
            failedAttemptCounts: failedAttemptCounts,
            workloadSnapshots: workloadSnapshots
        )
    }
}
