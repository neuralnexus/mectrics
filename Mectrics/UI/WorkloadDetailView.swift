import AppKit
import MetricsKit
import SwiftUI

/// Structured Docker detail surface. Workload names, labels, and local paths stay in
/// memory and never enter widget snapshots, diagnostics, or the Attention Log.
struct WorkloadDetailView: View {
    @Bindable var model: AppModel
    var showsGlobalActions = true
    var honorsEnabledState = false

    private var snapshot: WorkloadSnapshot? { model.workloadSnapshot }
    private var state: MetricDataState {
        model.metricState(
            for: .containers,
            isEnabled: honorsEnabledState ? nil : true
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ExperienceSpacing.small) {
            header
            Divider()
            if state == .disabled {
                MetricEmptyState(
                    state: state,
                    actionTitle: recoveryActionTitle,
                    action: recoveryAction
                )
            } else if let snapshot, snapshot.availability == .available {
                availableContent(snapshot)
            } else {
                unavailableContent
            }
            if showsGlobalActions {
                Divider()
                PopoverActionBar { model.onOpenSettings?() }
            }
        }
        .padding(ExperienceSpacing.medium)
        .frame(width: showsGlobalActions ? 380 : nil)
        .frame(
            minWidth: showsGlobalActions ? nil : 320,
            maxWidth: showsGlobalActions ? nil : .infinity
        )
    }

    private var header: some View {
        HStack(spacing: ExperienceSpacing.small) {
            Image(systemName: MetricSymbol.name(for: .containers))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(model.accentColor)
            VStack(alignment: .leading, spacing: ExperienceSpacing.tiny) {
                Text(MetricID.containers.localizedName)
                    .font(.headline)
                if let engine = snapshot?.engine {
                    Text(engineDescription(engine))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if let snapshot,
               snapshot.availability == .available,
               state != .disabled {
                VStack(alignment: .trailing, spacing: ExperienceSpacing.tiny) {
                    Text("\(snapshot.runningCount)/\(snapshot.totalCount)")
                        .font(.headline)
                        .monospacedDigit()
                    Text(String(
                        localized: "workload.running",
                        defaultValue: "running"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            } else {
                MetricStatusBadge(state: state)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func availableContent(_ snapshot: WorkloadSnapshot) -> some View {
        if state != .live {
            InlineNotice(
                state: state,
                actionTitle: recoveryActionTitle,
                action: recoveryAction
            )
        }
        if snapshot.detailsArePartial {
            HStack(alignment: .firstTextBaseline, spacing: ExperienceSpacing.small) {
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
                Text(String(
                    localized: "workload.partial",
                    defaultValue: "Safety limits left some per-container details unavailable."
                ))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        if snapshot.totalCount == 0 {
            ContentUnavailableView {
                Label(
                    String(
                        localized: "workload.empty.title",
                        defaultValue: "No containers"
                    ),
                    systemImage: "shippingbox"
                )
            } description: {
                Text(String(
                    localized: "workload.empty.reason",
                    defaultValue: "Docker is available and currently has no containers."
                ))
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        } else if snapshot.workloads.isEmpty {
            ContentUnavailableView {
                Label(
                    String(
                        localized: "workload.detailsUnavailable.title",
                        defaultValue: "Container details unavailable"
                    ),
                    systemImage: "exclamationmark.shield"
                )
            } description: {
                Text(String(
                    localized: "workload.detailsUnavailable.reason",
                    defaultValue: "Docker reported containers, but their metadata exceeded Mectrics’ safety limits."
                ))
            }
            .frame(maxWidth: .infinity, minHeight: 120)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: ExperienceSpacing.small) {
                    ForEach(snapshot.workloads) { workload in
                        WorkloadRow(workload: workload)
                    }
                }
            }
            .frame(maxHeight: 430)
        }
    }

    private var recoveryActionTitle: String? {
        switch state {
        case .collecting, .stale, .error:
            return String(localized: "state.action.refresh", defaultValue: "Refresh")
        case .disabled:
            return String(localized: "state.action.enable", defaultValue: "Enable")
        default:
            return nil
        }
    }

    private var recoveryAction: (() -> Void)? {
        switch state {
        case .collecting, .stale, .error:
            return { model.refreshMetrics() }
        case .disabled:
            return { model.setEnabled(true, for: .containers) }
        default:
            return nil
        }
    }

    private var unavailableContent: some View {
        VStack(spacing: ExperienceSpacing.small) {
            Image(systemName: unavailableSymbol)
                .font(.title2)
                .foregroundStyle(state.tint)
                .accessibilityHidden(true)
            Text(unavailableTitle)
                .font(.headline)
            Text(unavailableReason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button(
                String(localized: "state.action.refresh", defaultValue: "Refresh")
            ) {
                model.refreshMetrics()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 150)
        .padding(.horizontal, ExperienceSpacing.medium)
        .accessibilityElement(children: .contain)
    }

    private var unavailableSymbol: String {
        switch snapshot?.availability {
        case .socketInaccessible:
            return "lock.trianglebadge.exclamationmark"
        case .timedOut:
            return "clock.badge.exclamationmark"
        case .responseTooLarge, .invalidResponse:
            return "exclamationmark.triangle"
        case .engineUnavailable:
            return "shippingbox.and.arrow.backward"
        case .available, nil:
            return "ellipsis"
        }
    }

    private var unavailableTitle: String {
        switch snapshot?.availability {
        case .engineUnavailable:
            return String(
                localized: "workload.unavailable.title",
                defaultValue: "Docker is unavailable"
            )
        case .socketInaccessible:
            return String(
                localized: "workload.inaccessible.title",
                defaultValue: "Docker socket is inaccessible"
            )
        case .timedOut:
            return String(
                localized: "workload.timeout.title",
                defaultValue: "Docker did not respond"
            )
        case .responseTooLarge:
            return String(
                localized: "workload.responseTooLarge.title",
                defaultValue: "Docker response was too large"
            )
        case .invalidResponse:
            return String(
                localized: "workload.invalid.title",
                defaultValue: "Docker returned an invalid response"
            )
        case .available, nil:
            return String(
                localized: "workload.collecting.title",
                defaultValue: "Checking Docker"
            )
        }
    }

    private var unavailableReason: String {
        switch snapshot?.availability {
        case .engineUnavailable:
            return String(
                localized: "workload.unavailable.reason",
                defaultValue: "Start Docker to see local containers. No zero values are assumed while the engine is stopped."
            )
        case .socketInaccessible:
            return String(
                localized: "workload.inaccessible.reason",
                defaultValue: "Mectrics cannot read the local Docker Unix socket. It will not request credentials."
            )
        case .timedOut:
            return String(
                localized: "workload.timeout.reason",
                defaultValue: "The bounded local API request reached its time limit."
            )
        case .responseTooLarge:
            return String(
                localized: "workload.responseTooLarge.reason",
                defaultValue: "The local API response exceeded Mectrics’ safety limit."
            )
        case .invalidResponse:
            return String(
                localized: "workload.invalid.reason",
                defaultValue: "The local socket did not return a supported Docker API response."
            )
        case .available, nil:
            return String(
                localized: "workload.collecting.reason",
                defaultValue: "Waiting for the first bounded local API reading."
            )
        }
    }

    private func engineDescription(_ engine: WorkloadEngineInfo) -> String {
        if let version = engine.version {
            return "\(engine.name) \(version)"
        }
        return engine.name
    }
}

private struct WorkloadRow: View {
    let workload: Workload
    @State private var expanded = false
    @State private var labelsExpanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: ExperienceSpacing.xSmall) {
                ForEach(detailRows, id: \.label) { row in
                    LabeledContent(row.label) {
                        Text(row.value)
                            .font(
                                row.usesMonospacedDigits
                                    ? .caption.monospacedDigit()
                                    : .caption
                            )
                            .multilineTextAlignment(.trailing)
                            .textSelection(.enabled)
                    }
                    .font(.caption)
                }
                if !workload.ports.isEmpty {
                    valueList(
                        label: String(
                            localized: "workload.ports",
                            defaultValue: "Ports"
                        ),
                        values: workload.ports.map(Self.portText)
                    )
                }
                if !workload.volumes.isEmpty {
                    valueList(
                        label: String(
                            localized: "workload.volumes",
                            defaultValue: "Volumes"
                        ),
                        values: workload.volumes.map(Self.volumeText)
                    )
                }
                if !workload.labels.isEmpty {
                    DisclosureGroup(
                        String(
                            localized: "workload.labels",
                            defaultValue: "Labels"
                        ),
                        isExpanded: $labelsExpanded
                    ) {
                        VStack(alignment: .leading, spacing: ExperienceSpacing.tiny) {
                            ForEach(workload.labels.keys.sorted(), id: \.self) { key in
                                Text("\(key)=\(workload.labels[key] ?? "")")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.top, ExperienceSpacing.tiny)
                    }
                    .font(.caption)
                }
                if let route = workload.repositoryRoute {
                    Button {
                        Self.openRepository(route)
                    } label: {
                        Label(
                            String(
                                localized: "workload.openRepository",
                                defaultValue: "Reveal Project Folder"
                            ),
                            systemImage: "folder"
                        )
                    }
                    .controlSize(.small)
                }
            }
            .padding(.top, ExperienceSpacing.small)
        } label: {
            HStack(spacing: ExperienceSpacing.small) {
                Image(systemName: statusSymbol)
                    .foregroundStyle(statusColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: ExperienceSpacing.tiny) {
                    Text(workload.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(workload.image.reference)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: ExperienceSpacing.small)
                Text(workload.state.localizedName)
                    .font(.caption)
                    .foregroundStyle(statusColor)
            }
        }
        .padding(ExperienceSpacing.small)
        .background(
            RoundedRectangle(
                cornerRadius: ExperienceRadius.compact,
                style: .continuous
            )
            .fill(.secondary.opacity(0.07))
        )
    }

    private struct DetailRow {
        let label: String
        let value: String
        var usesMonospacedDigits = false
    }

    private var detailRows: [DetailRow] {
        var rows: [DetailRow] = [
            DetailRow(
                label: String(localized: "workload.image", defaultValue: "Image"),
                value: workload.image.reference
            )
        ]
        if let createdAt = workload.image.createdAt {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.imageAge",
                    defaultValue: "Image created"
                ),
                value: Self.relativeDate(createdAt)
            ))
        }
        if let cpu = workload.cpuPercent {
            rows.append(DetailRow(
                label: String(localized: "workload.cpu", defaultValue: "CPU"),
                value: String(format: "%.1f%%", cpu),
                usesMonospacedDigits: true
            ))
        }
        if let memory = workload.memoryUsageBytes {
            let value = workload.memoryLimitBytes.map {
                "\(MetricFormat.bytes(Double(memory))) / \(MetricFormat.bytes(Double($0)))"
            } ?? MetricFormat.bytes(Double(memory))
            rows.append(DetailRow(
                label: String(
                    localized: "workload.memory",
                    defaultValue: "Memory"
                ),
                value: value,
                usesMonospacedDigits: true
            ))
        }
        if let restartCount = workload.restartCount {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.restarts",
                    defaultValue: "Restarts"
                ),
                value: "\(restartCount)",
                usesMonospacedDigits: true
            ))
        }
        if let recentRestartCount = workload.recentRestartCount,
           recentRestartCount > 0 {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.recentRestarts",
                    defaultValue: "Restarts in 10 minutes"
                ),
                value: "\(recentRestartCount)",
                usesMonospacedDigits: true
            ))
        }
        if let health = workload.health {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.health",
                    defaultValue: "Health"
                ),
                value: health.localizedName
            ))
        }
        if let project = workload.project?.name {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.project",
                    defaultValue: "Project"
                ),
                value: project
            ))
        }
        if let service = workload.project?.service {
            rows.append(DetailRow(
                label: String(
                    localized: "workload.service",
                    defaultValue: "Service"
                ),
                value: service
            ))
        }
        return rows
    }

    private func valueList(label: String, values: [String]) -> some View {
        LabeledContent(label) {
            VStack(alignment: .trailing, spacing: ExperienceSpacing.tiny) {
                ForEach(values, id: \.self) { value in
                    Text(value)
                        .font(.caption.monospacedDigit())
                        .textSelection(.enabled)
                }
            }
        }
        .font(.caption)
    }

    private var statusSymbol: String {
        if workload.health == .unhealthy || workload.state == .dead {
            return "exclamationmark.octagon.fill"
        }
        if workload.state == .restarting || workload.health == .starting
            || (workload.recentRestartCount ?? 0) >= 5 {
            return "arrow.trianglehead.2.clockwise.rotate.90"
        }
        return workload.state == .running
            ? "checkmark.circle.fill"
            : "stop.circle"
    }

    private var statusColor: Color {
        if workload.health == .unhealthy || workload.state == .dead { return .red }
        if workload.state == .restarting || workload.health == .starting
            || (workload.recentRestartCount ?? 0) >= 5 {
            return .orange
        }
        return workload.state == .running ? .green : .secondary
    }

    private static func portText(_ port: WorkloadPort) -> String {
        let privateValue = "\(port.privatePort)/\(port.transport)"
        guard let publicPort = port.publicPort else { return privateValue }
        let host = formattedHost(port.hostAddress)
        return "\(host):\(publicPort) → \(privateValue)"
    }

    private static func formattedHost(_ host: String?) -> String {
        guard let host, !host.isEmpty else { return "*" }
        return host.contains(":") ? "[\(host)]" : host
    }

    private static func openRepository(_ route: WorkloadRepositoryRoute) {
        let url = route.directoryURL.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: url.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            NSSound.beep()
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private static func volumeText(_ volume: WorkloadVolume) -> String {
        var value = volume.name.map {
            "\($0) → \(volume.destination)"
        } ?? volume.destination
        if let size = volume.currentSizeBytes {
            value += " · \(MetricFormat.bytes(Double(size)))"
        }
        if let growth = volume.growthBytesPerSecond {
            value += " · +\(MetricFormat.bytesPerSecond(growth))"
        }
        return value
    }

    private static func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

private extension WorkloadState {
    var localizedName: String {
        switch self {
        case .created:
            return String(localized: "workload.state.created", defaultValue: "Created")
        case .running:
            return String(localized: "workload.state.running", defaultValue: "Running")
        case .paused:
            return String(localized: "workload.state.paused", defaultValue: "Paused")
        case .restarting:
            return String(localized: "workload.state.restarting", defaultValue: "Restarting")
        case .exited:
            return String(localized: "workload.state.exited", defaultValue: "Exited")
        case .removing:
            return String(localized: "workload.state.removing", defaultValue: "Removing")
        case .dead:
            return String(localized: "workload.state.dead", defaultValue: "Dead")
        case .unknown:
            return String(localized: "workload.state.unknown", defaultValue: "Unknown")
        }
    }
}

private extension WorkloadHealthState {
    var localizedName: String {
        switch self {
        case .healthy:
            return String(localized: "workload.health.healthy", defaultValue: "Healthy")
        case .unhealthy:
            return String(localized: "workload.health.unhealthy", defaultValue: "Unhealthy")
        case .starting:
            return String(localized: "workload.health.starting", defaultValue: "Starting")
        case .notConfigured:
            return String(
                localized: "workload.health.notConfigured",
                defaultValue: "No health check"
            )
        case .unknown:
            return String(localized: "workload.health.unknown", defaultValue: "Unknown")
        }
    }
}
