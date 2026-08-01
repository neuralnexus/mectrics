import Foundation
import MetricsKit
import Security

/// Produces commands the user can explicitly add to Claude Code. Mectrics never reads
/// or rewrites Claude's settings because that file may contain provider credentials.
struct ClaudeCodeIntegration {
    static let managedMarker = "--managed-by-mectrics"
    static let ingestArgument = "--claude-statusline"

    let executableURL: URL
    private let identityCheck: String

    init(
        executableURL: URL = Bundle.main.executableURL!,
        identityCheck: String? = nil
    ) {
        self.executableURL = executableURL
        self.identityCheck = identityCheck
            ?? Self.codeIdentityCheck(for: executableURL)
    }

    /// A complete status-line command. The executable check makes a later uninstall
    /// a silent no-op instead of leaving Claude Code with a failing command.
    var statusLineCommand: String {
        command(quiet: false)
    }

    /// For composition inside an existing status-line script. The script must pipe
    /// the original JSON payload to this command; Mectrics emits no competing output.
    var quietIngestCommand: String {
        command(quiet: true)
    }

    private func command(quiet: Bool) -> String {
        let executable = Self.shellQuote(executableURL.path)
        let arguments = [
            Self.ingestArgument,
            Self.managedMarker,
            quiet ? "--quiet" : nil
        ].compactMap { $0 }.joined(separator: " ")
        return "{ if test -x \(executable) && \(identityCheck); then \(executable) \(arguments); else :; fi; }"
    }

    private static func shellQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    private static func codeIdentityCheck(for executableURL: URL) -> String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(
            executableURL as CFURL,
            [],
            &staticCode
        ) == errSecSuccess,
            let staticCode
        else {
            return "false"
        }
        var requirement: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(
            staticCode,
            [],
            &requirement
        ) == errSecSuccess,
            let requirement
        else {
            return "false"
        }
        var requirementText: CFString?
        guard SecRequirementCopyString(
            requirement,
            [],
            &requirementText
        ) == errSecSuccess,
            let requirementText
        else {
            return "false"
        }
        let text = (requirementText as String)
            .replacingOccurrences(of: "designated => ", with: "")
        return "/usr/bin/codesign --verify --strict -R=\(shellQuote(text)) \(shellQuote(executableURL.path)) >/dev/null 2>&1"
    }
}

@MainActor
final class AssistantUsageMonitor {
    var onUpdate: ((AssistantUsageSnapshot?, Bool) -> Void)?

    private let store: AssistantUsageSnapshotStore
    private var notificationObserver: NSObjectProtocol?
    private var timer: Timer?

    init(store: AssistantUsageSnapshotStore = AssistantUsageSnapshotStore()) {
        self.store = store
    }

    func start(periodicUpdates: Bool) {
        guard notificationObserver == nil else {
            setPeriodicUpdates(periodicUpdates)
            return
        }
        notificationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AssistantUsageSnapshotStore.changeNotification),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        if periodicUpdates {
            setPeriodicUpdates(true)
        } else {
            reload()
        }
    }

    func setPeriodicUpdates(_ enabled: Bool) {
        timer?.invalidate()
        timer = nil
        guard enabled else { return }
        reload()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    func stop() {
        setPeriodicUpdates(false)
        if let notificationObserver {
            DistributedNotificationCenter.default().removeObserver(notificationObserver)
        }
        notificationObserver = nil
    }

    func reload() {
        do {
            onUpdate?(try store.snapshot(), false)
        } catch {
            onUpdate?(nil, true)
        }
    }
}
