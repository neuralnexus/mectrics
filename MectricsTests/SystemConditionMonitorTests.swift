import Foundation
import MetricsKit
import XCTest
@testable import Mectrics

final class SystemConditionMonitorTests: XCTestCase {
    func testSustainedConditionActivatesOnceAndRecovers() {
        var deliveries = 0
        var updates: [AlertConditionUpdate] = []
        let monitor = SystemConditionMonitor { _, _, _ in deliveries += 1 }
        monitor.onConditionUpdate = { updates.append($0) }
        let start = Date(timeIntervalSince1970: 1_000)
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: 1,
            durationSeconds: 30,
            destinations: [.notification, .attentionLog]
        )

        evaluate(
            monitor,
            .batteryService,
            value: 1,
            rule: rule,
            now: start
        )
        evaluate(
            monitor,
            .batteryService,
            value: 1,
            rule: rule,
            now: start.addingTimeInterval(30)
        )
        evaluate(
            monitor,
            .batteryService,
            value: 1,
            rule: rule,
            now: start.addingTimeInterval(60)
        )

        XCTAssertEqual(monitor.state(for: .batteryService), .active)
        XCTAssertEqual(deliveries, 1)

        evaluate(
            monitor,
            .batteryService,
            value: 0,
            rule: rule,
            now: start.addingTimeInterval(61)
        )
        XCTAssertEqual(monitor.state(for: .batteryService), .normal)
        XCTAssertEqual(
            updates.map(\.transition),
            [.pending, .activated, .recovered]
        )
        XCTAssertTrue(
            updates.allSatisfy {
                $0.conditionKey
                    == SystemAlertSignal.batteryService.conditionKey
            }
        )
    }

    func testDiskCapacityUsesBelowSemanticsAndCooldown() {
        var deliveries = 0
        let monitor = SystemConditionMonitor { _, _, _ in deliveries += 1 }
        let start = Date(timeIntervalSince1970: 2_000)
        let limit = 20.0 * 1_024 * 1_024 * 1_024
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: limit,
            durationSeconds: 0,
            cooldownSeconds: 900,
            destinations: [.notification]
        )

        evaluate(
            monitor,
            .diskAvailableCapacity,
            value: limit + 1,
            rule: rule,
            now: start
        )
        XCTAssertEqual(deliveries, 0)

        evaluate(
            monitor,
            .diskAvailableCapacity,
            value: limit,
            rule: rule,
            now: start.addingTimeInterval(1)
        )
        XCTAssertEqual(deliveries, 1)

        evaluate(
            monitor,
            .diskAvailableCapacity,
            value: limit + 1,
            rule: rule,
            now: start.addingTimeInterval(2)
        )
        evaluate(
            monitor,
            .diskAvailableCapacity,
            value: limit,
            rule: rule,
            now: start.addingTimeInterval(3)
        )
        XCTAssertEqual(deliveries, 1)

        evaluate(
            monitor,
            .diskAvailableCapacity,
            value: limit,
            rule: rule,
            now: start.addingTimeInterval(901)
        )
        XCTAssertEqual(deliveries, 2)
    }

    func testBatteryServiceUsesNativeSignalValues() {
        XCTAssertFalse(SystemConditionMonitor.isViolating(
            SystemConditionReading(.batteryService, value: 0),
            threshold: 1
        ))
        XCTAssertTrue(SystemConditionMonitor.isViolating(
            SystemConditionReading(.batteryService, value: 1),
            threshold: 1
        ))
    }

    func testContainerHealthAlertsOnlyForExplicitOperationalIssues() {
        XCTAssertFalse(SystemConditionMonitor.isViolating(
            SystemConditionReading(.containerHealth, value: 0),
            threshold: 1
        ))
        XCTAssertTrue(SystemConditionMonitor.isViolating(
            SystemConditionReading(.containerHealth, value: 1),
            threshold: 1
        ))
    }

    func testUnavailableReadingDoesNotActivateOrDeliver() {
        var deliveries = 0
        var updates = 0
        let monitor = SystemConditionMonitor { _, _, _ in deliveries += 1 }
        monitor.onConditionUpdate = { _ in updates += 1 }
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: 1,
            durationSeconds: 0,
            destinations: [.notification, .attentionLog]
        )

        monitor.evaluate(
            readings: [:],
            rules: [.batteryService: rule]
        )

        XCTAssertEqual(monitor.state(for: .batteryService), .normal)
        XCTAssertEqual(deliveries, 0)
        XCTAssertEqual(updates, 0)
    }

    func testUnavailableReadingDoesNotFabricateRecovery() {
        var transitions: [AlertConditionTransition] = []
        let monitor = SystemConditionMonitor { _, _, _ in }
        monitor.onConditionUpdate = { transitions.append($0.transition) }
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: 1,
            durationSeconds: 0,
            destinations: [.attentionLog]
        )
        let start = Date(timeIntervalSince1970: 4_000)

        evaluate(
            monitor,
            .containerHealth,
            value: 1,
            rule: rule,
            now: start
        )
        monitor.evaluate(
            readings: [:],
            rules: [.containerHealth: rule],
            now: start.addingTimeInterval(1)
        )
        XCTAssertEqual(monitor.state(for: .containerHealth), .active)
        XCTAssertEqual(transitions, [.pending, .activated])

        evaluate(
            monitor,
            .containerHealth,
            value: 0,
            rule: rule,
            now: start.addingTimeInterval(2)
        )
        XCTAssertEqual(transitions, [.pending, .activated, .recovered])
    }

    func testUnavailableReadingCancelsPendingDuration() {
        var transitions: [AlertConditionTransition] = []
        let monitor = SystemConditionMonitor { _, _, _ in }
        monitor.onConditionUpdate = { transitions.append($0.transition) }
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: 1,
            durationSeconds: 30,
            destinations: [.attentionLog]
        )
        let start = Date(timeIntervalSince1970: 5_000)

        evaluate(
            monitor,
            .containerHealth,
            value: 1,
            rule: rule,
            now: start
        )
        monitor.evaluate(
            readings: [:],
            rules: [.containerHealth: rule],
            now: start.addingTimeInterval(20)
        )
        evaluate(
            monitor,
            .containerHealth,
            value: 1,
            rule: rule,
            now: start.addingTimeInterval(31)
        )

        XCTAssertEqual(monitor.state(for: .containerHealth), .pending)
        XCTAssertEqual(transitions, [.pending, .cancelled, .pending])

        evaluate(
            monitor,
            .containerHealth,
            value: 1,
            rule: rule,
            now: start.addingTimeInterval(61)
        )
        XCTAssertEqual(monitor.state(for: .containerHealth), .active)
        XCTAssertEqual(
            transitions,
            [.pending, .cancelled, .pending, .activated]
        )
    }

    func testDisablingAnActiveRuleCancelsItsIncidentImmediately() {
        var transitions: [AlertConditionTransition] = []
        let monitor = SystemConditionMonitor { _, _, _ in }
        monitor.onConditionUpdate = { transitions.append($0.transition) }
        let activeRule = SystemAlertRule(
            enabled: true,
            thresholdValue: 1,
            durationSeconds: 0,
            destinations: [.attentionLog]
        )
        let start = Date(timeIntervalSince1970: 6_000)

        evaluate(
            monitor,
            .containerHealth,
            value: 1,
            rule: activeRule,
            now: start
        )
        var disabledRule = activeRule
        disabledRule.enabled = false
        monitor.evaluate(
            readings: [:],
            rules: [.containerHealth: disabledRule],
            now: start.addingTimeInterval(1)
        )

        XCTAssertEqual(monitor.state(for: .containerHealth), .normal)
        XCTAssertEqual(transitions, [.pending, .activated, .cancelled])
    }

    func testSystemRuleRoundTripPreservesAllChoices() throws {
        let rule = SystemAlertRule(
            enabled: true,
            thresholdValue: 10 * 1_024 * 1_024 * 1_024,
            durationSeconds: 120,
            cooldownSeconds: 600,
            destinations: [.compactHealth, .attentionLog]
        )
        let encoded = try JSONEncoder().encode(rule)
        XCTAssertEqual(try JSONDecoder().decode(
            SystemAlertRule.self,
            from: encoded
        ), rule)
    }

    private func evaluate(
        _ monitor: SystemConditionMonitor,
        _ signal: SystemAlertSignal,
        value: Double,
        rule: SystemAlertRule,
        now: Date
    ) {
        monitor.evaluate(
            readings: [signal: SystemConditionReading(signal, value: value)],
            rules: [signal: rule],
            now: now
        )
    }
}
