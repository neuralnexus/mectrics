import AppKit
import MetricsKit

/// A stable-width status item for sparse, externally reported subscription limits.
/// It is intentionally separate from the one-second hardware sampling engine.
@MainActor
final class AssistantUsageStatusItem: NSObject {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var onClick: (() -> Void)?

    private let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
    private let reservedTextWidth: CGFloat
    private var lastInputs: Inputs?
    private var lastShowIcon: Bool?

    private struct Inputs: Equatable {
        let text: String
        let state: AssistantUsageDisplayState
        let showIcon: Bool
    }

    override init() {
        reservedTextWidth = ceil(
            ("100%" as NSString).size(withAttributes: [.font: font]).width
        )
        super.init()
        item.autosaveName = "mectrics.assistantUsage"
        item.isVisible = true
        if let button = item.button {
            button.target = self
            button.action = #selector(clicked)
            button.alignment = .right
            button.imagePosition = .imageLeading
        }
    }

    func update(text: String, state: AssistantUsageDisplayState, showIcon: Bool) {
        let inputs = Inputs(text: text, state: state, showIcon: showIcon)
        guard inputs != lastInputs, let button = item.button else { return }
        lastInputs = inputs

        item.length = reservedTextWidth + (showIcon ? 25 : 10)
        if showIcon, lastShowIcon != true {
            let image = NSImage(
                systemSymbolName: "sparkles",
                accessibilityDescription: nil
            )?.withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
            image?.isTemplate = true
            button.image = image
        } else if !showIcon, lastShowIcon != false {
            button.image = nil
        }
        lastShowIcon = showIcon
        button.attributedTitle = NSAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: state.textColor
            ]
        )
        button.setAccessibilityLabel(
            String(localized: "assistant.accessibility.label", defaultValue: "AI limits")
        )
        button.setAccessibilityValue("\(text), \(state.localizedName)")
        button.toolTip = state.localizedName
    }

    func invalidateCachedRender() {
        lastInputs = nil
    }

    func remove() {
        NSStatusBar.system.removeStatusItem(item)
    }

    @objc private func clicked() {
        onClick?()
    }
}

enum AssistantUsageDisplayState: Equatable {
    case notConfigured
    case waiting
    case live
    case stale
    case error

    var localizedName: String {
        switch self {
        case .notConfigured:
            return String(
                localized: "assistant.state.notConfigured",
                defaultValue: "Not connected"
            )
        case .waiting:
            return String(
                localized: "assistant.state.waiting",
                defaultValue: "Waiting for a Claude Code response"
            )
        case .live:
            return String(localized: "assistant.state.live", defaultValue: "Current")
        case .stale:
            return String(
                localized: "assistant.state.stale",
                defaultValue: "Waiting for updated limits"
            )
        case .error:
            return String(
                localized: "assistant.state.error",
                defaultValue: "Local limit data could not be read"
            )
        }
    }

    var textColor: NSColor {
        switch self {
        case .live: return .labelColor
        case .stale, .waiting: return .systemOrange
        case .error: return .systemRed
        case .notConfigured: return .secondaryLabelColor
        }
    }
}
