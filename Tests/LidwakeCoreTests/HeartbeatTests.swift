import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct HeartbeatTests {
    private let origin = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func defaultHeartbeatIs150AndSavesAtTheBoundaryMeasuredFromTheLastSave() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-default")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let input = FakeInputsProvider(Fixtures.working())
      let sleep = FakeSleepControl(state: true)
      let controller = Controller(
        provider: input, sleep: sleep, assertion: FakeAssertion(), store: store,
        probe: FakeProcessProbe())
      #expect(Controller.defaultHeartbeat == 150)
      controller.start(now: origin)
      #expect(
        controller.tick(now: origin)
          == Outcome(hold: true, reason: .herdrWorking, lastActive: origin))
      #expect(store.inspect() == .valid(Journal(lastActive: origin)))
      var lastWrite = try journalMetadata(in: temp)
      for (seconds, saved) in [(1.0, 0.0), (149, 0), (150, 150), (298, 150), (300, 300)] {
        let now = origin.addingTimeInterval(seconds)
        #expect(
          controller.tick(now: now) == Outcome(hold: true, reason: .herdrWorking, lastActive: now))
        #expect(store.inspect() == .valid(Journal(lastActive: origin.addingTimeInterval(saved))))
        let current = try journalMetadata(in: temp)
        if seconds == saved {
          #expect(current.inode != lastWrite.inode, "expected a replacement at tick \(seconds)")
          lastWrite = current
        } else {
          #expect(current.inode == lastWrite.inode, "inode changed at skipped tick \(seconds)")
          #expect(current.mtime == lastWrite.mtime, "mtime changed at skipped tick \(seconds)")
        }
      }
      #expect(sleep.calls.isEmpty)
    }

    @Test func inactiveTickAndClockRollbackFlushWithACustomHeartbeat() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-rollback")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let input = FakeInputsProvider(Fixtures.working())
      let controller = Controller(
        provider: input, sleep: FakeSleepControl(state: true), assertion: FakeAssertion(),
        store: store,
        probe: FakeProcessProbe(), settle: 20, heartbeat: 6)
      controller.start(now: origin)
      controller.tick(now: origin)
      let skipped = origin.addingTimeInterval(3)
      controller.tick(now: skipped)
      #expect(store.inspect() == .valid(Journal(lastActive: origin)))

      input.current = Fixtures.idle()
      let inactive = controller.tick(now: origin.addingTimeInterval(4))
      #expect(inactive == Outcome(hold: true, reason: .settling, lastActive: skipped))
      #expect(store.inspect() == .valid(Journal(lastActive: skipped)))

      input.current = Fixtures.forced()
      let rollback = origin.addingTimeInterval(-2)
      #expect(controller.tick(now: rollback).lastActive == rollback)
      #expect(store.inspect() == .valid(Journal(lastActive: rollback)))
    }

    @Test func clearlyUnownedStopFlushesSkippedActivityAndRestartUsesThatTime() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-clean-stop")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let input = FakeInputsProvider(Fixtures.working())
      let sleep = FakeSleepControl(state: true)
      let assertion = FakeAssertion()
      let controller = Controller(
        provider: input, sleep: sleep, assertion: assertion, store: store,
        probe: FakeProcessProbe(), settle: 10, heartbeat: 8)
      controller.start(now: origin)
      controller.tick(now: origin)
      let latest = origin.addingTimeInterval(6)
      controller.tick(now: latest)
      #expect(store.inspect() == .valid(Journal(lastActive: origin)))
      let beforeStop = try journalMetadata(in: temp)
      controller.stop()
      let afterStop = try journalMetadata(in: temp)
      #expect(afterStop.inode != beforeStop.inode)
      controller.stop()
      #expect(store.inspect() == .valid(Journal(lastActive: latest)))
      #expect(sleep.calls.isEmpty)
      #expect(!assertion.held)

      input.current = Fixtures.idle()
      let restarted = Controller(
        provider: input, sleep: sleep, assertion: FakeAssertion(), store: store,
        probe: FakeProcessProbe(), settle: 10, heartbeat: 8)
      let now = origin.addingTimeInterval(11)
      restarted.start(now: now)
      #expect(
        restarted.tick(now: now) == Outcome(hold: true, reason: .settling, lastActive: latest))
    }

    @Test func orphanClearWritesPendingAndTheLatestActivityInsideTheHeartbeat() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-orphan")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let orphan = ProcessIdentity(pid: 70_091, startTime: 123_401)
      let probe = FakeProcessProbe(running: [orphan])
      let sleep = FakeSleepControl(state: true)
      let controller = Controller(
        provider: FakeInputsProvider(Fixtures.working()), sleep: sleep, assertion: FakeAssertion(),
        store: store, probe: probe, heartbeat: 10)
      let initial = Journal(lastActive: origin, pending: orphan)
      try store.save(initial)
      controller.start(now: origin)
      let beforeExit = origin.addingTimeInterval(2)
      #expect(controller.tick(now: beforeExit).lastActive == beforeExit)
      #expect(store.inspect() == .valid(initial))
      probe.set(orphan, .gone)
      let afterExit = origin.addingTimeInterval(3)
      #expect(controller.tick(now: afterExit).lastActive == afterExit)
      #expect(store.inspect() == .valid(Journal(lastActive: afterExit)))
      #expect(sleep.calls.isEmpty)
    }

    @Test func restartAfterCrashUsesThePersistedHeartbeatAsTheSettleOrigin() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-crash")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let input = FakeInputsProvider(Fixtures.working())
      let sleep = FakeSleepControl(state: true)
      func makeController() -> Controller {
        Controller(
          provider: input, sleep: sleep, assertion: FakeAssertion(), store: store,
          probe: FakeProcessProbe(), settle: 10, heartbeat: 8)
      }
      var running: Controller? = makeController()
      running?.start(now: origin)
      running?.tick(now: origin)
      let unsaved = origin.addingTimeInterval(7)
      #expect(running?.tick(now: unsaved).lastActive == unsaved)
      running = nil
      #expect(store.inspect() == .valid(Journal(lastActive: origin)))

      input.current = Fixtures.idle()
      let restarted = makeController()
      let restartTime = origin.addingTimeInterval(9)
      restarted.start(now: restartTime)
      #expect(
        restarted.tick(now: restartTime)
          == Outcome(hold: true, reason: .settling, lastActive: origin))
      #expect(
        restarted.tick(now: origin.addingTimeInterval(10))
          == Outcome(hold: false, reason: .idle, lastActive: origin))
    }

    @Test func failedOwnedStopStillFlushesCurrentTimeAndClearsPending() throws {
      let temp = try TempPaths.makeDirectory("heartbeat-failed-stop")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let sleep = FakeSleepControl(state: false)
      let assertion = FakeAssertion()
      let controller = Controller(
        provider: FakeInputsProvider(Fixtures.working()), sleep: sleep, assertion: assertion,
        store: store, probe: FakeProcessProbe(), heartbeat: 10)
      controller.start(now: origin)
      controller.tick(now: origin)
      let latest = origin.addingTimeInterval(2)
      controller.tick(now: latest)
      #expect(store.inspect() == .valid(Journal(owned: true, lastActive: origin)))
      sleep.failNext(1)
      sleep.onSet = { on, id in
        #expect(!on)
        #expect(store.inspect() == .valid(Journal(owned: true, lastActive: latest, pending: id)))
      }
      controller.stop()
      #expect(store.inspect() == .valid(Journal(owned: true, lastActive: latest)))
      #expect(sleep.calls == [true, false])
      #expect(!assertion.held)
    }

    private enum Operation: CaseIterable {
      case forced, herdr, background, idle, batteryLow, stop, crashAndRestart, restart, manualClear
    }

    private struct FlagWrite {
      let value: Bool
      let beforeRecording: Journal?
      let recording: Journal
    }

    /// The spec's observable state. Only differences in the persisted journal matter here.
    private struct Model {
      var memory = Journal()
      var disk = Journal()
      var flag = false

      mutating func tick(_ input: Inputs, now: Date, settle: TimeInterval, heartbeat: TimeInterval)
        -> (Outcome, FlagWrite?)
      {
        let previous = memory.lastActive.map { min(now, $0) }
        let outcome: Outcome
        let active: Bool
        if input.power.onBattery && (input.power.chargePercent ?? -1) < 20 {
          outcome = Outcome(hold: false, reason: .batteryLow, lastActive: previous)
          active = false
        } else if input.mode == .on || input.herdrWorking == true || input.backgroundTask {
          let reason: Reason =
            input.mode == .on ? .forced : (input.herdrWorking == true ? .herdrWorking : .backgroundTask)
          outcome = Outcome(hold: true, reason: reason, lastActive: now)
          active = true
        } else {
          let settling = previous.map { now.timeIntervalSince($0) < settle } ?? false
          outcome = Outcome(
            hold: settling, reason: settling ? .settling : .idle, lastActive: previous)
          active = false
        }
        memory.lastActive = outcome.lastActive
        if !active || !hasOnlyRecentActivityChange(heartbeat: heartbeat) { disk = memory }
        if outcome.hold && !flag {
          if !memory.owned {
            memory.owned = true
            disk = memory
            return (outcome, writeFlag(true, checkWriteAhead: true))
          }
          return (outcome, writeFlag(true))
        }
        if !outcome.hold && memory.owned { return (outcome, writeFlag(false)) }
        return (outcome, nil)
      }

      mutating func stop() -> FlagWrite? {
        if memory.owned { return writeFlag(false) }
        disk = memory
        return nil
      }

      mutating func restart() { memory = disk }

      private func hasOnlyRecentActivityChange(heartbeat: TimeInterval) -> Bool {
        guard memory.owned == disk.owned, memory.pending == disk.pending,
          let current = memory.lastActive, let saved = disk.lastActive
        else { return false }
        return (0..<heartbeat).contains(current.timeIntervalSince(saved))
      }

      private mutating func writeFlag(_ value: Bool, checkWriteAhead: Bool = false) -> FlagWrite {
        let write = FlagWrite(
          value: value, beforeRecording: checkWriteAhead ? disk : nil, recording: memory)
        flag = value
        memory.owned = value
        disk = memory
        return write
      }
    }

    @Test func seededTicksStopsAndCrashesMatchTheJournalModelAfterEveryOperation() throws {
      let seed: UInt64 = 0x6EAB_2026
      var random = RecoveryRandom(seed: seed)
      let temp = try TempPaths.makeDirectory("heartbeat-property")
      defer { TempPaths.remove(temp) }
      let store = JournalStore(directory: temp)
      let sleep = FakeSleepControl(state: false)
      let provider = FakeInputsProvider(Fixtures.idle())
      let probe = FakeProcessProbe()
      let heartbeat: TimeInterval = 8
      let settle: TimeInterval = 11
      var model = Model()
      var now = origin
      func start() -> Controller {
        let controller = Controller(
          provider: provider, sleep: sleep, assertion: FakeAssertion(), store: store, probe: probe,
          settle: settle, heartbeat: heartbeat)
        controller.start(now: now)
        return controller
      }
      try store.save(model.disk)
      var controller: Controller? = start()
      var outcomesSeen: Set<Reason> = []
      var laggedCrash = false
      var laggedStop = false
      var observedSkips = 0
      var observedFlagWrites: Set<Bool> = []
      let choices: [Operation] = [
        .forced, .herdr, .background, .forced, .herdr, .background,
        .idle, .idle, .batteryLow, .stop, .crashAndRestart, .manualClear,
      ]
      let deltas: [TimeInterval] = [-10, -2, 0, 1, 2, 3, 7, 8, 11, 20]
      for step in 1...192 {
        now = now.addingTimeInterval(deltas[random.index(deltas.count)])
        let op = controller == nil ? .restart : choices[random.index(choices.count)]
        let context = "seed \(seed), step \(step), \(op), time \(now.timeIntervalSince(origin))"
        let callsBefore = sleep.calls.count
        var expectedWrite: FlagWrite?

        switch op {
        case .forced, .herdr, .background, .idle, .batteryLow:
          let running = try #require(controller)
          let input = inputs(for: op)
          provider.current = input
          let (expected, write) = model.tick(input, now: now, settle: settle, heartbeat: heartbeat)
          expectedWrite = write
          observe(write, sleep: sleep, store: store, context: context)
          let actual = running.tick(now: now)
          try #require(actual == expected, "\(context)")
          outcomesSeen.insert(actual.reason)
          if model.memory.lastActive != model.disk.lastActive { observedSkips += 1 }
        case .stop:
          let running = try #require(controller)
          laggedStop = laggedStop || model.memory.lastActive != model.disk.lastActive
          expectedWrite = model.stop()
          observe(expectedWrite, sleep: sleep, store: store, context: context)
          running.stop()
          controller = nil
        case .crashAndRestart:
          laggedCrash = laggedCrash || model.memory.lastActive != model.disk.lastActive
          controller = nil
          try #require(store.inspect() == .valid(model.disk), "crash changed disk: \(context)")
          model.restart()
          controller = start()
        case .restart:
          model.restart()
          controller = start()
        case .manualClear:
          sleep.state = false
          model.flag = false
        }

        let calls = Array(sleep.calls.dropFirst(callsBefore))
        if let expectedWrite { observedFlagWrites.insert(expectedWrite.value) }
        #expect(calls == (expectedWrite.map { [$0.value] } ?? []), "\(context)")
        #expect(sleep.state == model.flag, "\(context)")
        let persisted = store.inspect()
        try #require(persisted == .valid(model.disk), "\(context)")
        if case .valid(let saved) = persisted, let latest = model.memory.lastActive,
          let recorded = saved.lastActive
        {
          let lag = latest.timeIntervalSince(recorded)
          #expect(lag >= 0 && lag < heartbeat, "lag \(lag), \(context)")
          if controller == nil { #expect(lag == 0, "stopped with journal lag: \(context)") }
        }
      }
      #expect(
        outcomesSeen == [.forced, .herdrWorking, .backgroundTask, .idle, .settling, .batteryLow])
      #expect(observedFlagWrites == [true, false])
      #expect(observedSkips > 0)
      #expect(laggedCrash)
      #expect(laggedStop)
    }

    private func journalMetadata(in directory: URL) throws -> (inode: UInt64, mtime: Date) {
      let path = directory.appendingPathComponent("journal.json").path
      let attributes = try FileManager.default.attributesOfItem(atPath: path)
      let inode = try #require(attributes[.systemFileNumber] as? NSNumber)
      let mtime = try #require(attributes[.modificationDate] as? Date)
      return (inode.uint64Value, mtime)
    }

    private func observe(
      _ write: FlagWrite?, sleep: FakeSleepControl, store: JournalStore, context: String
    ) {
      sleep.beforeRecorded = {
        if let before = write?.beforeRecording {
          #expect(store.inspect() == .valid(before), "write-ahead: \(context)")
        }
      }
      sleep.onSet = { on, id in
        guard let write else {
          Issue.record("unexpected flag write: \(context)")
          return
        }
        var recorded = write.recording
        recorded.pending = id
        #expect(on == write.value, "\(context)")
        #expect(store.inspect() == .valid(recorded), "pending before child runs: \(context)")
      }
    }

    private func inputs(for op: Operation) -> Inputs {
      switch op {
      case .forced: Fixtures.forced()
      case .herdr: Fixtures.working()
      case .background:
        Inputs(mode: .auto, herdrWorking: nil, backgroundTask: true, power: Fixtures.acPower)
      case .batteryLow: Fixtures.forced(power: Fixtures.lowBattery)
      default: Fixtures.idle()
      }
    }
  }
}
