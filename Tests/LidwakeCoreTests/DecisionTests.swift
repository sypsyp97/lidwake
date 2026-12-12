import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
    /// Spec §1: Decision.evaluate rules and their order.
    @Suite struct DecisionTests {
        static let now = Date(timeIntervalSince1970: 1_800_000_000)
        static let ac = PowerState(onBattery: false, chargePercent: 100)

        @Test func constantsMatchSpec() {
            #expect(Decision.defaultSettle == 300)
            #expect(Decision.lowBatteryPercent == 20)
        }

        @Test func noActivityAndNoHistoryIsIdle() {
            let inputs = Inputs(mode: .auto, herdrWorking: false, backgroundTask: false, power: Self.ac)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: nil)
            #expect(out.hold == false)
            #expect(out.reason == .idle)
            #expect(out.lastActive == nil)
        }

        @Test func herdrUnreachableAloneIsNotActive() {
            let inputs = Inputs(mode: .auto, herdrWorking: nil, backgroundTask: false, power: Self.ac)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: nil)
            #expect(out.hold == false)
            #expect(out.reason == .idle)
            #expect(out.lastActive == nil)
        }

        @Test(
            "active sources hold, set lastActive=now, and follow priority forced > herdrWorking > backgroundTask",
            arguments: [
                (.on, false, false, Reason.forced),
                (.on, true, true, Reason.forced),
                (.on, nil, true, Reason.forced),
                (.on, nil, false, Reason.forced),
                (.auto, true, false, Reason.herdrWorking),
                (.auto, true, true, Reason.herdrWorking),
                (.auto, false, true, Reason.backgroundTask),
                (.auto, nil, true, Reason.backgroundTask),
            ] as [(Mode, Bool?, Bool, Reason)]
        )
        func activeReasonPriority(mode: Mode, herdr: Bool?, background: Bool, expected: Reason) {
            let inputs = Inputs(mode: mode, herdrWorking: herdr, backgroundTask: background, power: Self.ac)
            for age: TimeInterval in [10, 1000] {
                let earlier = Self.now.addingTimeInterval(-age)
                let out = Decision.evaluate(inputs, now: Self.now, lastActive: earlier)
                #expect(out == Outcome(hold: true, reason: expected, lastActive: Self.now))
            }
        }

        @Test func offSuppressesWorkAndSettlingWithoutRefreshingHistory() {
            for agent: Bool? in [nil, false, true] {
                for task in [false, true] {
                    let inputs = Inputs(mode: .off, herdrWorking: agent, backgroundTask: task, power: Self.ac)
                    for last in [nil, Self.now.addingTimeInterval(-10), Self.now.addingTimeInterval(-301)] {
                        let outcome = Decision.evaluate(inputs, now: Self.now, lastActive: last)
                        #expect(outcome == Outcome(hold: false, reason: .off, lastActive: last))
                    }
                }
            }
        }

        @Test func lowBatteryOverridesBothManualModesAndPreservesHistory() {
            let last = Self.now.addingTimeInterval(-10)
            for mode in [Mode.off, .on] {
                for charge: Int? in [nil, 19] {
                    let low = PowerState(onBattery: true, chargePercent: charge)
                    let inputs = Inputs(mode: mode, herdrWorking: true, backgroundTask: true, power: low)
                    let result = Decision.evaluate(inputs, now: Self.now, lastActive: last)
                    #expect(result == Outcome(hold: false, reason: .batteryLow, lastActive: last))
                }
            }
        }

        @Test func activeWithoutHistorySetsLastActive() {
            let inputs = Inputs(mode: .auto, herdrWorking: false, backgroundTask: true, power: Self.ac)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: nil)
            #expect(out.hold == true)
            #expect(out.lastActive == Self.now)
        }

        @Test(
            "inactive within the settle window keeps holding as settling",
            arguments: [0.0, 1.0, 299.0, 299.999, -5.0]
        )
        func settlingInsideWindow(elapsed: TimeInterval) {
            let inputs = Inputs(mode: .auto, herdrWorking: false, backgroundTask: false, power: Self.ac)
            let last = Self.now.addingTimeInterval(-elapsed)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: last)
            #expect(out.hold == true)
            #expect(out.reason == .settling)
            #expect(out.lastActive == min(last, Self.now))
        }

        @Test(
            "inactive at or after the settle window is idle (exactly 300 s is not settling)",
            arguments: [300.0, 300.001, 301.0, 10_000.0]
        )
        func idleAtOrAfterWindow(elapsed: TimeInterval) {
            let inputs = Inputs(mode: .auto, herdrWorking: nil, backgroundTask: false, power: Self.ac)
            let last = Self.now.addingTimeInterval(-elapsed)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: last)
            #expect(out.hold == false)
            #expect(out.reason == .idle)
            #expect(out.lastActive == last)
        }

        @Test func customSettleIsHonoured() {
            let inputs = Inputs(mode: .auto, herdrWorking: false, backgroundTask: false, power: Self.ac)
            let inside = Decision.evaluate(
                inputs, now: Self.now, lastActive: Self.now.addingTimeInterval(-9.5), settle: 10)
            #expect(inside.hold == true)
            #expect(inside.reason == .settling)
            let boundary = Decision.evaluate(
                inputs, now: Self.now, lastActive: Self.now.addingTimeInterval(-10), settle: 10)
            #expect(boundary.hold == false)
            #expect(boundary.reason == .idle)
            // Default settle (300 s) would still be settling at 60 s.
            let defaulted = Decision.evaluate(inputs, now: Self.now, lastActive: Self.now.addingTimeInterval(-60))
            #expect(defaulted.reason == .settling)
        }

        struct PowerCase: Sendable, CustomTestStringConvertible {
            var onBattery: Bool
            var charge: Int?
            var mode: Mode
            var herdr: Bool?
            var background: Bool
            var hold: Bool
            var reason: Reason
            var testDescription: String {
                "battery=\(onBattery) charge=\(charge.map(String.init) ?? "nil") mode=\(mode) herdr=\(String(describing: herdr)) bg=\(background) ⇒ \(reason)"
            }
        }

        @Test(
            "battery-low threshold and AC ignoring charge",
            arguments: [
                PowerCase(onBattery: true, charge: nil, mode: .on, herdr: true, background: true, hold: false, reason: .batteryLow),
                PowerCase(onBattery: true, charge: 19, mode: .on, herdr: false, background: false, hold: false, reason: .batteryLow),
                PowerCase(onBattery: true, charge: 0, mode: .auto, herdr: true, background: false, hold: false, reason: .batteryLow),
                PowerCase(onBattery: true, charge: 19, mode: .auto, herdr: false, background: false, hold: false, reason: .batteryLow),
                PowerCase(onBattery: true, charge: 20, mode: .on, herdr: false, background: false, hold: true, reason: .forced),
                PowerCase(onBattery: true, charge: 20, mode: .auto, herdr: false, background: false, hold: false, reason: .idle),
                PowerCase(onBattery: true, charge: 100, mode: .auto, herdr: false, background: true, hold: true, reason: .backgroundTask),
                PowerCase(onBattery: false, charge: 5, mode: .on, herdr: false, background: false, hold: true, reason: .forced),
                PowerCase(onBattery: false, charge: 0, mode: .auto, herdr: false, background: true, hold: true, reason: .backgroundTask),
                PowerCase(onBattery: false, charge: nil, mode: .auto, herdr: true, background: false, hold: true, reason: .herdrWorking),
            ]
        )
        func powerRules(_ c: PowerCase) {
            let inputs = Inputs(
                mode: c.mode, herdrWorking: c.herdr, backgroundTask: c.background,
                power: PowerState(onBattery: c.onBattery, chargePercent: c.charge))
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: nil)
            #expect(out.hold == c.hold)
            #expect(out.reason == c.reason)
        }

        @Test func batteryLowOverridesSettlingAndKeepsLastActive() {
            let inputs = Inputs(
                mode: .auto, herdrWorking: false, backgroundTask: false,
                power: PowerState(onBattery: true, chargePercent: 5))
            let last = Self.now.addingTimeInterval(-10)
            let out = Decision.evaluate(inputs, now: Self.now, lastActive: last)
            #expect(out.hold == false)
            #expect(out.reason == .batteryLow)
            #expect(out.lastActive == last)
        }

        @Test func batteryLowWhileActiveDoesNotUpdateLastActive() {
            let inputs = Inputs(
                mode: .on, herdrWorking: true, backgroundTask: true,
                power: PowerState(onBattery: true, chargePercent: nil))
            let last = Self.now.addingTimeInterval(-1000)
            let withHistory = Decision.evaluate(inputs, now: Self.now, lastActive: last)
            #expect(withHistory.reason == .batteryLow)
            #expect(withHistory.lastActive == last)
            let withoutHistory = Decision.evaluate(inputs, now: Self.now, lastActive: nil)
            #expect(withoutHistory.reason == .batteryLow)
            #expect(withoutHistory.lastActive == nil)
        }

        @Test func lastActiveUpdatesOnlyWhenActive() {
            let last = Self.now.addingTimeInterval(-50)
            let idle = Inputs(mode: .auto, herdrWorking: false, backgroundTask: false, power: Self.ac)
            let active = Inputs(mode: .auto, herdrWorking: true, backgroundTask: false, power: Self.ac)
            #expect(Decision.evaluate(idle, now: Self.now, lastActive: last).lastActive == last)
            #expect(Decision.evaluate(active, now: Self.now, lastActive: last).lastActive == Self.now)
        }
    }
}
