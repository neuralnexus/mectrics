import AppKit
import MetricsKit
import SwiftUI

struct AssistantUsagePopoverView: View {
    @Bindable var model: AppModel

    private var activeWindows: [AssistantUsageWindow] {
        model.assistantUsageSnapshot?.activeWindows(at: model.assistantUsageNow) ?? []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ExperienceSpacing.medium) {
            HStack(spacing: ExperienceSpacing.small) {
                Image(systemName: "sparkles")
                    .foregroundStyle(model.accentColor)
                Text(
                    String(
                        localized: "assistant.title",
                        defaultValue: "AI Limits"
                    )
                )
                .font(.headline)
                Spacer()
                Label(
                    model.assistantUsageDisplayState.localizedName,
                    systemImage: model.assistantUsageDisplayState.symbolName
                )
                .font(.caption)
                .foregroundStyle(model.assistantUsageDisplayState.tint)
            }

            Divider()
            if activeWindows.isEmpty {
                Text(model.assistantUsageDisplayState.explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(AssistantUsageWindowKind.allCases, id: \.self) { kind in
                    if let window = activeWindows.first(where: { $0.kind == kind }) {
                        limitRow(window)
                    }
                }
                if let observedAt = model.assistantUsageSnapshot?.observedAt {
                    LabeledContent(
                        String(
                            localized: "assistant.lastReported",
                            defaultValue: "Last reported"
                        )
                    ) {
                        Text(observedAt, style: .relative)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Divider()
            PopoverPrimaryButton(
                title: String(
                    localized: "assistant.openSettings",
                    defaultValue: "Open AI Limit Settings"
                ),
                symbolName: "gearshape"
            ) {
                model.onOpenAssistantSettings?()
            }
        }
        .padding(ExperienceSpacing.large)
        .frame(width: 320)
    }

    private func limitRow(_ window: AssistantUsageWindow) -> some View {
        VStack(alignment: .leading, spacing: ExperienceSpacing.xSmall) {
            HStack {
                Text(window.kind.localizedName)
                Spacer()
                Text(MetricFormat.percent(window.usedFraction))
                    .monospacedDigit()
            }
            .font(.callout.weight(.medium))
            ProgressView(value: window.usedFraction)
                .tint(model.accentColor)
                .accessibilityLabel(window.kind.localizedName)
                .accessibilityValue(MetricFormat.percent(window.usedFraction))
            LabeledContent(
                String(localized: "assistant.resets", defaultValue: "Resets")
            ) {
                Text(window.resetsAt, style: .relative)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

struct AssistantLimitsSettingsTab: View {
    @Bindable var model: AppModel
    @State private var commandCopied = false
    @State private var resetFailed = false

    var body: some View {
        Form {
            Section {
                providerRow(.claudeCode)
                ForEach(
                    AssistantProviderID.allCases.filter { $0 != .claudeCode },
                    id: \.self
                ) { provider in
                    providerRow(provider)
                }
            } header: {
                Text(
                    String(
                        localized: "assistant.providers",
                        defaultValue: "Coding subscriptions"
                    )
                )
            } footer: {
                Text(
                    String(
                        localized: "assistant.providers.footer",
                        defaultValue: "Mectrics enables a provider only when it publishes authoritative limits through a documented local source. It never reads provider credentials or browser sessions."
                    )
                )
            }

            if model.assistantUsageReadFailed {
                Section {
                    Button(
                        String(
                            localized: "assistant.resetData",
                            defaultValue: "Reset local limit data"
                        ),
                        role: .destructive
                    ) {
                        resetFailed = !model.resetAssistantUsageData()
                    }
                    if resetFailed {
                        Text(
                            String(
                                localized: "assistant.resetData.failed",
                                defaultValue: "The local snapshot could not be removed."
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.red)
                    }
                } footer: {
                    Text(
                        String(
                            localized: "assistant.resetData.footer",
                            defaultValue: "This removes only Mectrics' sanitized local snapshot. Claude Code can create a fresh one after its next response."
                        )
                    )
                }
            }

            Section {
                Button(
                    String(
                        localized: "assistant.copyStatusLineCommand",
                        defaultValue: "Copy Claude status-line command"
                    )
                ) {
                    copy(ClaudeCodeIntegration().statusLineCommand)
                }
                Button(
                    String(
                        localized: "assistant.copySilentCommand",
                        defaultValue: "Copy silent ingest command"
                    )
                ) {
                    copy(ClaudeCodeIntegration().quietIngestCommand)
                }
                if commandCopied {
                    Label(
                        String(
                            localized: "assistant.commandCopied",
                            defaultValue: "Command copied."
                        ),
                        systemImage: "checkmark"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text(
                    String(
                        localized: "assistant.setup",
                        defaultValue: "Claude Code setup"
                    )
                )
            } footer: {
                Text(
                    String(
                        localized: "assistant.setup.footer",
                        defaultValue: "Use the first command as your Claude Code status line. If you already have one, pipe the same status-line JSON to the silent command from that script. Mectrics never reads or rewrites Claude settings."
                    )
                )
            }
        }
        .formStyle(.grouped)
    }

    private func providerRow(_ provider: AssistantProviderID) -> some View {
        LabeledContent {
            if provider == .claudeCode {
                Text(
                    model.assistantUsageSnapshot == nil
                        ? String(
                            localized: "assistant.integration.setupRequired",
                            defaultValue: "Setup required"
                        )
                        : String(
                            localized: "assistant.integration.receiving",
                            defaultValue: "Receiving locally"
                        )
                )
                .foregroundStyle(.secondary)
            } else {
                Text(
                    String(
                        localized: "assistant.provider.noLocalSource",
                        defaultValue: "No safe local source"
                    )
                )
                .foregroundStyle(.secondary)
            }
        } label: {
            Text(provider.displayName)
        }
    }

    private func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
        commandCopied = true
    }
}

private extension AssistantUsageWindowKind {
    var localizedName: String {
        switch self {
        case .fiveHour:
            return String(
                localized: "assistant.window.fiveHour",
                defaultValue: "5-hour usage"
            )
        case .sevenDay:
            return String(
                localized: "assistant.window.sevenDay",
                defaultValue: "7-day usage"
            )
        }
    }
}

private extension AssistantUsageDisplayState {
    var symbolName: String {
        switch self {
        case .live: return "checkmark.circle"
        case .waiting: return "clock"
        case .stale: return "clock.arrow.trianglehead.counterclockwise.rotate.90"
        case .error: return "exclamationmark.triangle"
        case .notConfigured: return "link.badge.plus"
        }
    }

    var tint: Color {
        switch self {
        case .live: return .secondary
        case .waiting, .stale: return .orange
        case .error: return .red
        case .notConfigured: return .secondary
        }
    }

    var explanation: String {
        switch self {
        case .notConfigured:
            return String(
                localized: "assistant.empty.notConfigured",
                defaultValue: "Copy the setup command from AI Limit Settings to receive Claude Code limits without another sign-in."
            )
        case .waiting:
            return String(
                localized: "assistant.empty.waiting",
                defaultValue: "Send a prompt in Claude Code. Limits appear after its next response."
            )
        case .stale:
            return String(
                localized: "assistant.empty.stale",
                defaultValue: "The reported windows have reset. Mectrics will not assume zero usage; use Claude Code to receive current limits."
            )
        case .error:
            return String(
                localized: "assistant.empty.error",
                defaultValue: "The local limit snapshot is invalid or inaccessible. Reset it in AI Limit Settings, then use Claude Code to create a fresh one."
            )
        case .live:
            return ""
        }
    }
}
