import Foundation

/// Everything `lidwake status` reads, gathered once.
public struct StatusFacts: Equatable, Sendable {
  public var mode: ModeReading
  /// `nil` means herdr was unreachable.
  public var herdrWorking: Bool?
  public var backgroundTask: Bool
  public var power: PowerState
  /// `nil` means the flag could not be read.
  public var sleepDisabled: Bool?
  public var journal: JournalState
  public var agentRunning: Bool
  /// `journal.json.corrupt-*` names, sorted.
  public var keptUnreadable: [String]

  public init(
    mode: ModeReading, herdrWorking: Bool?, backgroundTask: Bool, power: PowerState,
    sleepDisabled: Bool?, journal: JournalState, agentRunning: Bool, keptUnreadable: [String]
  ) {
    self.mode = mode
    self.herdrWorking = herdrWorking
    self.backgroundTask = backgroundTask
    self.power = power
    self.sleepDisabled = sleepDisabled
    self.journal = journal
    self.agentRunning = agentRunning
    self.keptUnreadable = keptUnreadable
  }
}

/// The text of `lidwake status`: what lidwake does now, why, and what the flag is.
public enum StatusReport {
  /// Also printed by `on`, `auto` and `off` when no agent runs.
  public static let agentNotRunningNote =
    "note: the agent is not running, so nothing changes SleepDisabled; start it with: "
    + "launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.lidwake.agent.plist"

  public static func modeLine(_ mode: ModeReading) -> String {
    switch mode {
    case .set(.on):
      "mode: on — always awake, even with the lid closed (battery below 20 % still sleeps)"
    case .set(.auto):
      "mode: auto — awake while Claude Code or herdr agents work, then 5 more minutes"
    case .set(.off):
      "mode: off — lidwake never keeps the Mac awake"
    case .invalid(let why):
      "mode: auto — the mode file is invalid (\(why)); "
        + "run 'lidwake on', 'lidwake auto' or 'lidwake off' to replace it"
    }
  }

  public static func render(_ facts: StatusFacts, now: Date, timeZone: TimeZone) -> String {
    let journal: Journal? =
      switch facts.journal {
      case .missing: Journal()
      case .valid(let journal): journal
      case .unreadable: nil
      }
    let outcome = Decision.evaluate(
      Inputs(
        mode: facts.mode.effective, herdrWorking: facts.herdrWorking,
        backgroundTask: facts.backgroundTask, power: facts.power),
      now: now, lastActive: journal?.lastActive)
    let time = formatter("HH:mm:ss", timeZone)
    let dateTime = formatter("yyyy-MM-dd HH:mm:ss", timeZone)
    // True when the journal says lidwake set the flag, false when it says lidwake did not
    // (a missing journal included), nil when the journal is unreadable.
    let owned = journal?.owned

    var lines = [modeLine(facts.mode)]
    lines.append(
      (outcome.hold ? "lidwake: keeps the Mac awake — " : "lidwake: lets the Mac sleep — ")
        + why(outcome, time))
    lines.append("lid closed now: " + lid(facts.sleepDisabled, owned: owned))
    lines.append(facts.agentRunning ? "agent: running" : "agent: not running")
    if !facts.agentRunning {
      lines.append(agentNotRunningNote)
    }
    if facts.agentRunning, outcome.hold, facts.sleepDisabled == false {
      lines.append("note: the agent sets SleepDisabled=1 at its next check (within 30 s)")
    }
    if facts.agentRunning, !outcome.hold, facts.sleepDisabled == true, owned != false {
      lines.append("note: the agent clears SleepDisabled at its next check (within 30 s)")
    }
    if !outcome.hold, facts.sleepDisabled == true, owned == false {
      lines.append(
        "note: SleepDisabled=1 was set outside lidwake, and lidwake leaves it as it is; "
          + "clear it with: sudo pmset -a disablesleep 0")
    }

    lines += ["", "signals (auto mode uses these):"]
    lines.append(
      "  herdr agents: "
        + (facts.herdrWorking.map { $0 ? "working" : "not working" } ?? "unreachable"))
    lines.append("  Claude Code background task: " + (facts.backgroundTask ? "running" : "none"))
    lines.append(
      "  power: " + (facts.power.onBattery ? "battery, " : "AC, ")
        + (facts.power.chargePercent.map { "\($0) %" } ?? "charge unknown"))
    lines.append(
      "  last activity: "
        + (journal.map { $0.lastActive.map(dateTime.string) ?? "none" }
          ?? "unknown (journal unreadable)"))

    lines += ["", "internal:"]
    lines.append(
      "  journal: "
        + (journal.map { journal in
          "owned=\(journal.owned) lastActive=\(journal.lastActive.map(dateTime.string) ?? "none")"
            + " pending=\(journal.pending.map { "pid \($0.pid)" } ?? "none")"
        }
          ?? "unreadable (the next run or restore keeps a copy and treats SleepDisabled as owned)"))
    lines.append("  decision: hold=\(outcome.hold) reason=\(outcome.reason.rawValue)")
    if !facts.keptUnreadable.isEmpty {
      lines.append(
        "  kept unreadable journals: \(facts.keptUnreadable.count) "
          + "(\(facts.keptUnreadable.joined(separator: ", ")))")
    }
    return lines.map { $0 + "\n" }.joined()
  }

  private static func why(_ outcome: Outcome, _ time: DateFormatter) -> String {
    switch outcome.reason {
    case .forced: return "mode is on"
    case .herdrWorking: return "a herdr agent is working"
    case .backgroundTask: return "a Claude Code background task is running"
    case .settling:
      // Decision returns settling only with a lastActive (rule 3).
      guard let since = outcome.lastActive else { return "work stopped" }
      return "work stopped at \(time.string(from: since)); "
        + "awake until \(time.string(from: since.addingTimeInterval(Decision.defaultSettle)))"
    case .idle: return "no Claude Code or herdr work"
    case .batteryLow: return "battery below 20 % (overrides every mode)"
    case .off: return "mode is off"
    }
  }

  private static func lid(_ sleepDisabled: Bool?, owned: Bool?) -> String {
    switch sleepDisabled {
    case true?:
      let owner =
        switch owned {
        case true?: "set by lidwake"
        case false?: "set outside lidwake"
        case nil: "owner unknown: journal unreadable"
        }
      return "stays awake (SleepDisabled=1, \(owner))"
    case false?: return "sleeps (SleepDisabled=0)"
    case nil: return "unknown (cannot read SleepDisabled)"
    }
  }

  private static func formatter(_ format: String, _ timeZone: TimeZone) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = timeZone
    formatter.dateFormat = format
    return formatter
  }
}
