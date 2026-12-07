public protocol InputSources: Sendable {
  func power() -> PowerState
  func forced() -> Bool
  func herdrWorking() -> Bool?
  func backgroundTask() -> Bool
}

/// Reads the sources in Decision's priority order and stops once the rest cannot change
/// the outcome, so a costly source is read only when it matters.
public struct LazyInputs: InputsProvider {
  private let sources: InputSources

  public init(sources: InputSources) {
    self.sources = sources
  }

  public func inputs() -> Inputs {
    let power = sources.power()
    if Decision.isBatteryLow(power) {
      return Inputs(forced: false, herdrWorking: nil, backgroundTask: false, power: power)
    }
    if sources.forced() {
      return Inputs(forced: true, herdrWorking: nil, backgroundTask: false, power: power)
    }
    let herdrWorking = sources.herdrWorking()
    if herdrWorking == true {
      return Inputs(forced: false, herdrWorking: true, backgroundTask: false, power: power)
    }
    return Inputs(
      forced: false, herdrWorking: herdrWorking, backgroundTask: sources.backgroundTask(),
      power: power)
  }
}
