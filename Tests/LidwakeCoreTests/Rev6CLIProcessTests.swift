import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct Rev6CLIProcessTests {
    @Test func dryRunUsesOneSubscriptionForFourTicksAndFlushesItsJournalAtExit() throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }
      let dryStore = JournalStore(directory: fixture.state.appendingPathComponent("dry-run"))
      let started = Date()
      var firstSaved: Date?
      let output = try fixture.run(
        ["run", "--dry-run", "--ticks", "4", "--interval", "0.30"]
      ) { process in
        _ = eventually(timeout: 3) {
          firstSaved = dryJournal(dryStore)?.lastActive
          return firstSaved != nil || !process.isRunning
        }
      }

      let reasons = try tickReasons(in: output, count: 4)
      let journal = try #require(dryJournal(dryStore))
      #expect(!journal.owned)
      #expect(journal.pending == nil)
      if reasons.contains("batteryLow") {
        print("\(#function): child reported reason=batteryLow. Active-run checks omitted.")
        if reasons.allSatisfy({ $0 == "batteryLow" }) { #expect(server.requests.isEmpty) }
      } else {
        let requests = server.requests
        try #require(requests.count == 3)
        #expect(requests[0] == StreamingHerdrServer.snapshotRequest)
        #expect(
          String(decoding: requests[1], as: UTF8.self).contains(#""method":"events.subscribe""#))
        #expect(requests[2] == StreamingHerdrServer.snapshotRequest)
        let lastActive = try #require(journal.lastActive)
        let initial = try #require(firstSaved)
        #expect(initial >= started && initial < lastActive && lastActive <= Date())
      }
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
      let output = try fixture.run(["run", "--dry-run", "--ticks", "3", "--interval", "0.10"])
      let reasons = try tickReasons(in: output, count: 3)
      let journal = try #require(
        dryJournal(JournalStore(directory: fixture.state.appendingPathComponent("dry-run"))))
      if reasons.contains("batteryLow") {
        print("\(#function): child reported reason=batteryLow. Active-run checks omitted.")
        if reasons.allSatisfy({ $0 == "batteryLow" }) { #expect(server.requests.isEmpty) }
      } else {
        let requests = server.requests
        try #require(requests.count == 6)
        for i in [0, 2, 4] {
          #expect(requests[i] == StreamingHerdrServer.snapshotRequest)
          #expect(
            String(decoding: requests[i + 1], as: UTF8.self).contains(
              #""method":"events.subscribe""#))
        }
        #expect(journal.lastActive != nil)
      }
    }

    @Test func forceSkipsHerdrInRunButStatusStillPerformsOneEagerSnapshot() throws {
      let fixture = try Fixture()
      defer { fixture.cleanup() }
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(path: fixture.socketPath, snapshot: snapshot)
      defer { server.stop() }
      try fixture.run(["on"])
      try #require(
        FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("force").path))
      let output = try fixture.run(["run", "--dry-run", "--ticks", "3", "--interval", "0.10"])
      let reasons = try tickReasons(in: output, count: 3)
      if reasons.contains("batteryLow") {
        print("\(#function): child reported reason=batteryLow. Force checks omitted for those ticks.")
      }
      for reason in reasons where reason != "batteryLow" {
        #expect(reason == "forced")
      }
      #expect(server.requests.isEmpty)
      try fixture.run(["status"])
      #expect(server.requests == [StreamingHerdrServer.snapshotRequest])
      #expect(server.subscriberCount == 0)
    }

    private func tickReasons(in output: String, count: Int) throws -> [Substring] {
      let ticks = output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("tick ") }
      try #require(ticks.count == count, "child output: \(output)")
      return try ticks.map { tick in
        let fields = tick.split(whereSeparator: \.isWhitespace)
        let reason = try #require(fields.first { $0.hasPrefix("reason=") }, "\(tick)")
        return reason.dropFirst("reason=".count)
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
      func run(_ arguments: [String], observe: ((Process) -> Void)? = nil) throws -> String {
        let process = Process()
        process.executableURL = try CLIProcessTests.executableURL()
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["CFFIXED_USER_HOME"] = home.path
        environment["LIDWAKE_STATE_DIR"] = state.path
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let outputURL = home.appendingPathComponent("command-output")
        try Data().write(to: outputURL)
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        process.standardOutput = output
        process.standardError = output
        try process.run()
        defer {
          if process.isRunning { kill(process.processIdentifier, SIGKILL) }
          process.waitUntilExit()
        }
        observe?(process)
        try #require(eventually(timeout: 8) { !process.isRunning }, "\(arguments) did not finish")
        #expect(
          process.terminationReason == .exit && process.terminationStatus == 0, "\(arguments)")
        return try String(contentsOf: outputURL, encoding: .utf8)
      }
    }
  }
}
