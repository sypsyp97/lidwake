import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct Rev6CLIProcessTests {
    private let snapshotRequest = StreamingHerdrServer.snapshotRequest
    private let subscribeP = Data((
      #"{"id":"lidwake-sub","method":"events.subscribe","params":{"subscriptions":[{"type":"pane.created"},{"type":"pane.closed"},{"type":"pane.exited"},{"type":"pane.agent_detected"},{"type":"pane.agent_status_changed","pane_id":"p"}]}}"#
        + "\n").utf8)
    private let history = Journal(lastActive: Date(timeIntervalSince1970: 1_000_000_000))

    @Test func dryRunUsesOneSubscriptionForFourTicksAndFlushesItsJournalAtExit() throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }
      let dryStore = JournalStore(directory: fixture.state.appendingPathComponent("dry-run"))
      try dryStore.save(history)
      let output = try fixture.run(
        ["run", "--dry-run", "--ticks", "4", "--interval", "0.30"]
      )

      checkTicks(output, count: 4)
      let journal = try #require(dryJournal(dryStore))
      #expect(!journal.owned)
      #expect(journal.pending == nil)
      let lastActive = try #require(journal.lastActive)
      #expect(lastActive <= Date())
      // Power may suppress any tick's lookup. A successful sync lasts for the run.
      #expect([[], [snapshotRequest, subscribeP, snapshotRequest]].contains(server.requests))
      #expect(eventually(timeout: 2) { server.subscriberCount == 0 })
    }

    @Test func dryRunFallsBackToOneSnapshotPerTickWithAnOldHerdrServer() throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(
        path: fixture.socketPath, snapshot: snapshot,
        defaultSubscription: StreamingHerdrServer.unsupported)
      defer { server.stop() }
      let dryStore = JournalStore(directory: fixture.state.appendingPathComponent("dry-run"))
      try dryStore.save(history)
      let output = try fixture.run(["run", "--dry-run", "--ticks", "3", "--interval", "0.10"])
      checkTicks(output, count: 3)
      let journal = try #require(dryJournal(dryStore))
      #expect(!journal.owned && journal.pending == nil)
      let last = try #require(journal.lastActive)
      #expect(last <= Date())
      let transcripts = (0...3).map { Array(repeating: [snapshotRequest, subscribeP], count: $0).flatMap { $0 } }
      #expect(transcripts.contains(server.requests))
    }

    @Test(arguments: ["on", "off"])
    func manualModesSkipHerdrInRunButStatusStillPerformsOneEagerSnapshot(mode: String) throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }
      try fixture.run([mode])
      let bytes = try Data(contentsOf: fixture.state.appendingPathComponent("mode"))
      try #require(bytes == Data("\(mode)\n".utf8))
      let output = try fixture.run(["run", "--dry-run", "--ticks", "3", "--interval", "0.10"])
      checkTicks(output, count: 3)
      #expect(server.requests.isEmpty)
      let status = try fixture.run(["status"])
      #expect(status.contains("\n  herdr agents: working\n"))
      #expect(server.requests == [StreamingHerdrServer.snapshotRequest])
      #expect(server.subscriberCount == 0)
    }

    @Test(arguments: [true, false])
    func autoStatusReadsExactlyOneHerdrSnapshot(working: Bool) throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: working ? ["p"] : [])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }

      let status = try fixture.run(["status"])
      #expect(server.requests == [snapshotRequest])
      #expect(server.subscriberCount == 0)
      let lines = status.components(separatedBy: "\n")
      #expect(lines.first == StatusReportTests.auto)
      let signal = working ? "  herdr agents: working" : "  herdr agents: not working"
      #expect(lines.filter { $0.hasPrefix("  herdr agents:") } == [signal])
    }

    @Test func invalidModeUsesAutoInTheRunningProvider() throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }
      let invalid = Data("ON\n".utf8)
      let file = fixture.state.appendingPathComponent("mode")
      try invalid.write(to: file)
      let output = try fixture.run(["run", "--dry-run", "--ticks", "1"])
      checkTicks(output, count: 1)
      #expect([[], [snapshotRequest, subscribeP, snapshotRequest]].contains(server.requests))
      #expect(try Data(contentsOf: file) == invalid)
    }

    private func checkTicks(_ output: String, count: Int) {
      let ticks = output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("tick ") }
      #expect(ticks.count == count, "child output: \(output)")
      for (index, tick) in ticks.enumerated() {
        #expect(tick.hasPrefix("tick \(index + 1): hold="))
        #expect(tick.contains(" reason="))
      }
    }

    private func dryJournal(_ store: JournalStore) -> Journal? {
      if case .valid(let journal) = store.inspect() { return journal }
      return nil
    }

    private struct Fixture {
      let home: URL
      let state: URL
      let socketPath: String

      init() throws {
        home = URL(fileURLWithPath: TempPaths.shortTmpPath("-home"))
        state = home.appendingPathComponent("state")
        let socket = home.appendingPathComponent(".config/herdr/herdr.sock")
        socketPath = socket.path
        do {
          for directory in [socket.deletingLastPathComponent(), state] {
            try FileManager.default.createDirectory(
              at: directory, withIntermediateDirectories: true)
          }
        } catch {
          TempPaths.remove(home)
          throw error
        }
      }

      func cleanup() { TempPaths.remove(home) }

      @discardableResult
      func run(_ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = try CLIProcessTests.executableURL()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["CFFIXED_USER_HOME"] = home.path
        environment["LIDWAKE_STATE_DIR"] = state.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let outputURL = home.appendingPathComponent("command-output")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        process.standardOutput = output
        try process.run()
        defer {
          if process.isRunning { kill(process.processIdentifier, SIGKILL) }
          process.waitUntilExit()
        }
        try #require(eventually(timeout: 8) { !process.isRunning }, "\(arguments) did not finish")
        #expect(
          process.terminationReason == .exit && process.terminationStatus == 0, "\(arguments)")
        return try String(contentsOf: outputURL, encoding: .utf8)
      }
    }
  }
}
