import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct LazyInputsTests {
    private enum Source: Equatable { case power, mode, herdr, task }

    private final class Sources: InputSources, @unchecked Sendable {
      let values: Inputs
      private let lock = NSLock()
      private var calls: [Source] = []

      init(_ values: Inputs) { self.values = values }
      var trace: [Source] { lock.withLock { calls } }

      func power() -> PowerState {
        lock.withLock { calls.append(.power) }
        return values.power
      }

      func mode() -> Mode {
        lock.withLock { calls.append(.mode) }
        return values.mode
      }

      func herdrWorking() -> Bool? {
        lock.withLock { calls.append(.herdr) }
        return values.herdrWorking
      }

      func backgroundTask() -> Bool {
        lock.withLock { calls.append(.task) }
        return values.backgroundTask
      }
    }

    @Test func batteryPredicateIgnoresACAndUsesAnExclusiveTwentyPercentBoundary() {
      for charge in [nil] + (0...100).map(Optional.some) {
        #expect(!Decision.isBatteryLow(PowerState(onBattery: false, chargePercent: charge)))
        let expected = charge.map { $0 < 20 } ?? true
        #expect(
          Decision.isBatteryLow(PowerState(onBattery: true, chargePercent: charge)) == expected)
      }
    }

    @Test func lazyMatchesEagerAcrossTheSourceMatrixAndPreservesTheExactCallTrace() {
      let now = Date(timeIntervalSince1970: 1_800_000_000)
      let histories: [Date?] = [
        nil, now.addingTimeInterval(-301), now.addingTimeInterval(-300),
        now.addingTimeInterval(-299), now, now.addingTimeInterval(1),
      ]
      for onBattery in [false, true] {
        for charge in [nil] + (0...100).map(Optional.some) {
          let power = PowerState(onBattery: onBattery, chargePercent: charge)
          for mode in [Mode.on, .auto, .off] {
            for herdr: Bool? in [nil, false, true] {
              for task in [false, true] {
                let eager = Inputs(
                  mode: mode, herdrWorking: herdr, backgroundTask: task, power: power)
                let sources = Sources(eager)
                let provider = LazyInputs(sources: sources)
                let (raw, calls) = expectedInputs(eager)
                let lazy = provider.inputs()
                #expect(lazy == raw, "eager inputs: \(eager)")
                #expect(sources.trace == calls, "eager inputs: \(eager)")
                for lastActive in histories {
                  for settle: TimeInterval in [0, 300] {
                    #expect(
                      Decision.evaluate(lazy, now: now, lastActive: lastActive, settle: settle)
                        == Decision.evaluate(
                          eager, now: now, lastActive: lastActive, settle: settle),
                      "inputs: \(eager), lastActive: \(String(describing: lastActive)), settle: \(settle)"
                    )
                  }
                }
                #expect(provider.inputs() == raw)
                #expect(sources.trace == calls + calls, "a second read must evaluate sources again")
              }
            }
          }
        }
      }
    }

    private func expectedInputs(_ eager: Inputs) -> (Inputs, [Source]) {
      let power = eager.power
      if power.onBattery && (power.chargePercent.map { $0 < 20 } ?? true) {
        return (
          Inputs(mode: .auto, herdrWorking: nil, backgroundTask: false, power: power), [.power]
        )
      }
      if eager.mode != .auto {
        return (
          Inputs(mode: eager.mode, herdrWorking: nil, backgroundTask: false, power: power),
          [.power, .mode]
        )
      }
      if eager.herdrWorking == true {
        return (
          Inputs(mode: .auto, herdrWorking: true, backgroundTask: false, power: power),
          [.power, .mode, .herdr]
        )
      }
      return (eager, [.power, .mode, .herdr, .task])
    }
  }
}
