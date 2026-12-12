import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
    @Suite struct StatusReportTests {
        static let on = "mode: on — always awake, even with the lid closed (battery below 20 % still sleeps)"
        static let auto = "mode: auto — awake while Claude Code or herdr agents work, then 5 more minutes"
        static let off = "mode: off — lidwake never keeps the Mac awake"
        static let invalid = "mode: auto — the mode file is invalid (bad value 'ON'); run 'lidwake on', 'lidwake auto' or 'lidwake off' to replace it"
        static let stopped = "note: the agent is not running, so nothing changes SleepDisabled; start it with: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.lidwake.agent.plist"
        private let willSet = "note: the agent sets SleepDisabled=1 at its next check (within 30 s)"
        private let willClear = "note: the agent clears SleepDisabled at its next check (within 30 s)"
        private let outside = "note: SleepDisabled=1 was set outside lidwake, and lidwake leaves it as it is; clear it with: sudo pmset -a disablesleep 0"
        private let last = Date(timeIntervalSinceReferenceDate: -113)

        static func expectedModeLine(_ mode: Mode) -> String {
            switch mode {
            case .on: on
            case .auto: auto
            case .off: off
            }
        }

        @Test func modeLinesGiveTheExactExplanationOrRecoveryCommands() {
            #expect(StatusReport.modeLine(.set(.on)) == Self.on)
            #expect(StatusReport.modeLine(.set(.auto)) == Self.auto)
            #expect(StatusReport.modeLine(.set(.off)) == Self.off)
            #expect(StatusReport.modeLine(.invalid("bad value 'ON'")) == Self.invalid)
        }

        @Test(arguments: [
            (0, 299, "2000-12-31 23:58:07", "23:58:07", "00:03:07"),
            (19_800, 299, "2001-01-01 05:28:07", "05:28:07", "05:33:07"),
            // The clock rolled back. Only the settling line uses the corrected time.
            (0, -187, "2000-12-31 23:58:07", "23:55:00", "00:00:00"),
        ])
        func settlingUsesTheCorrectedTimeAndPreservesStoredHistory(
            offset: Int, elapsed: Int, date: String, start: String, end: String
        ) throws {
            let zone = try #require(TimeZone(secondsFromGMT: offset))
            let now = last.addingTimeInterval(TimeInterval(elapsed))
            let journal = Journal(
                owned: true, lastActive: last, pending: ProcessIdentity(pid: 841, startTime: 123))
            let facts = StatusFacts(
                mode: .set(.auto), herdrWorking: false, backgroundTask: false,
                power: PowerState(onBattery: true, chargePercent: 20), sleepDisabled: true,
                journal: .valid(journal), agentRunning: true,
                keptUnreadable: ["journal.json.corrupt-a", "journal.json.corrupt-b"])
            let expected = """
                \(Self.auto)
                lidwake: keeps the Mac awake — work stopped at \(start); awake until \(end)
                lid closed now: stays awake (SleepDisabled=1, set by lidwake)
                agent: running

                signals (auto mode uses these):
                  herdr agents: not working
                  Claude Code background task: none
                  power: battery, 20 %
                  last activity: \(date)

                internal:
                  journal: owned=true lastActive=\(date) pending=pid 841
                  decision: hold=true reason=settling
                  kept unreadable journals: 2 (journal.json.corrupt-a, journal.json.corrupt-b)

                """
            let report = StatusReport.render(facts, now: now, timeZone: zone)
            #expect(report == expected)
            var unowned = facts
            unowned.journal = .valid(Journal(owned: false, lastActive: last))
            let external = StatusReport.render(unowned, now: now, timeZone: zone)
            #expect(external.contains("\n  journal: owned=false lastActive=\(date) pending=none\n"))
            #expect(external.contains("\n  decision: hold=true reason=settling\n"))

            let expired = expected
                .replacingOccurrences(
                    of: "keeps the Mac awake — work stopped at \(start); awake until \(end)",
                    with: "lets the Mac sleep — no Claude Code or herdr work")
                .replacingOccurrences(of: "agent: running\n", with: "agent: running\n\(willClear)\n")
                .replacingOccurrences(of: "hold=true reason=settling", with: "hold=false reason=idle")
            #expect(StatusReport.render(facts, now: last.addingTimeInterval(300), timeZone: zone) == expired)
        }

        @Test func invalidModeUsesAutoAndReportsTheBackgroundTaskWithUnknownSignals() throws {
            let zone = try #require(TimeZone(secondsFromGMT: 0))
            let facts = StatusFacts(
                mode: .invalid("bad value 'ON'"), herdrWorking: nil, backgroundTask: true,
                power: PowerState(onBattery: false, chargePercent: nil), sleepDisabled: nil,
                journal: .unreadable, agentRunning: false, keptUnreadable: [])
            let expected = """
                \(Self.invalid)
                lidwake: keeps the Mac awake — a Claude Code background task is running
                lid closed now: unknown (cannot read SleepDisabled)
                agent: not running
                \(Self.stopped)

                signals (auto mode uses these):
                  herdr agents: unreachable
                  Claude Code background task: running
                  power: AC, charge unknown
                  last activity: unknown (journal unreadable)

                internal:
                  journal: unreadable (the next run or restore keeps a copy and treats SleepDisabled as owned)
                  decision: hold=true reason=backgroundTask

                """
            #expect(StatusReport.render(facts, now: last, timeZone: zone) == expected)
        }

        @Test func workingAgentWinsOverTaskAndLowBatteryWinsOverOn() throws {
            let zone = try #require(TimeZone(secondsFromGMT: 0))
            var facts = StatusFacts(
                mode: .set(.auto), herdrWorking: true, backgroundTask: true,
                power: PowerState(onBattery: false, chargePercent: 7), sleepDisabled: false,
                journal: .missing, agentRunning: true, keptUnreadable: [])
            let working = """
                \(Self.auto)
                lidwake: keeps the Mac awake — a herdr agent is working
                lid closed now: sleeps (SleepDisabled=0)
                agent: running
                \(willSet)

                signals (auto mode uses these):
                  herdr agents: working
                  Claude Code background task: running
                  power: AC, 7 %
                  last activity: none

                internal:
                  journal: owned=false lastActive=none pending=none
                  decision: hold=true reason=herdrWorking

                """
            #expect(StatusReport.render(facts, now: last, timeZone: zone) == working)

            var taskOnly = facts
            taskOnly.herdrWorking = false
            let background = working
                .replacingOccurrences(of: "a herdr agent is working", with: "a Claude Code background task is running")
                .replacingOccurrences(of: "herdr agents: working", with: "herdr agents: not working")
                .replacingOccurrences(of: "reason=herdrWorking", with: "reason=backgroundTask")
            #expect(StatusReport.render(taskOnly, now: last, timeZone: zone) == background)

            facts.mode = .set(.on)
            for charge: Int? in [19, nil] {
                facts.power = PowerState(onBattery: true, chargePercent: charge)
                let power = charge == nil ? "charge unknown" : "19 %"
                let low = """
                    \(Self.on)
                    lidwake: lets the Mac sleep — battery below 20 % (overrides every mode)
                    lid closed now: sleeps (SleepDisabled=0)
                    agent: running

                    signals (auto mode uses these):
                      herdr agents: working
                      Claude Code background task: running
                      power: battery, \(power)
                      last activity: none

                    internal:
                      journal: owned=false lastActive=none pending=none
                      decision: hold=false reason=batteryLow

                    """
                #expect(StatusReport.render(facts, now: last, timeZone: zone) == low)
            }
        }

        @Test(arguments: [JournalState.missing, .valid(Journal()), .valid(Journal(owned: true)), .unreadable])
        func manualModesReportTheActualFlagOwnerAndOnlyApplicableNotes(journal: JournalState) throws {
            let zone = try #require(TimeZone(secondsFromGMT: 0))
            let owner: String
            let journalLine: String
            let lastActivity: String
            let external: Bool
            switch journal {
            case .unreadable:
                owner = "owner unknown: journal unreadable"
                journalLine = "unreadable (the next run or restore keeps a copy and treats SleepDisabled as owned)"
                lastActivity = "unknown (journal unreadable)"
                external = false
            case .missing, .valid:
                external = journal != .valid(Journal(owned: true))
                owner = external ? "set outside lidwake" : "set by lidwake"
                journalLine = "owned=\(!external) lastActive=none pending=none"
                lastActivity = "none"
            }

            for hold in [false, true] {
                for running in [false, true] {
                    for flag: Bool? in [nil, false, true] {
                        let facts = StatusFacts(
                            mode: .set(hold ? .on : .off), herdrWorking: true, backgroundTask: true,
                            power: Fixtures.acPower, sleepDisabled: flag, journal: journal,
                            agentRunning: running, keptUnreadable: [])
                        let lid: String
                        switch flag {
                        case true: lid = "stays awake (SleepDisabled=1, \(owner))"
                        case false: lid = "sleeps (SleepDisabled=0)"
                        case nil: lid = "unknown (cannot read SleepDisabled)"
                        }
                        var lines = [
                            hold ? Self.on : Self.off,
                            hold ? "lidwake: keeps the Mac awake — mode is on" : "lidwake: lets the Mac sleep — mode is off",
                            "lid closed now: \(lid)",
                            running ? "agent: running" : "agent: not running",
                        ]
                        if !running { lines.append(Self.stopped) }
                        if running && hold && flag == false { lines.append(willSet) }
                        if !hold && flag == true {
                            if external { lines.append(outside) }
                            else if running { lines.append(willClear) }
                        }
                        lines += [
                            "", "signals (auto mode uses these):", "  herdr agents: working",
                            "  Claude Code background task: running", "  power: AC, 100 %",
                            "  last activity: \(lastActivity)", "", "internal:", "  journal: \(journalLine)",
                            hold ? "  decision: hold=true reason=forced" : "  decision: hold=false reason=off",
                        ]
                        let report = StatusReport.render(facts, now: last, timeZone: zone)
                        #expect(report == lines.joined(separator: "\n") + "\n", "\(facts)")
                    }
                }
            }
        }
    }
}
