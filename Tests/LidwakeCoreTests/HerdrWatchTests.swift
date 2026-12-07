import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct HerdrWatchTests {
    @Test func subscribesOnceWithSortedEncodedPanesAndSeedsFromTheSecondSnapshot() throws {
      let panes = ["z\"p", "middle", "a\\p"]
      let first = try StreamingHerdrServer.snapshot(panes: panes, working: ["middle"])
      let second = try StreamingHerdrServer.snapshot(panes: panes, working: [])
      let server = try StreamingHerdrServer(snapshot: second, snapshots: [first, second])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }

      #expect(watch.working() == false)
      #expect(watch.working() == false)
      let subscription =
        #"{"id":"lidwake-sub","method":"events.subscribe","params":{"subscriptions":[{"type":"pane.created"},{"type":"pane.closed"},{"type":"pane.exited"},{"type":"pane.agent_detected"},{"type":"pane.agent_status_changed","pane_id":"a\\p"},{"type":"pane.agent_status_changed","pane_id":"middle"},{"type":"pane.agent_status_changed","pane_id":"z\"p"}]}}"#
      #expect(
        server.requests == [
          StreamingHerdrServer.snapshotRequest, Data((subscription + "\n").utf8),
          StreamingHerdrServer.snapshotRequest,
        ])
      #expect(server.subscriberCount == 1)
    }

    @Test func coalescedAckBytesAreAppliedAfterTheAuthoritativeSnapshot() throws {
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let bytes = try StreamingHerdrServer.status("p", "idle")
      let server = try StreamingHerdrServer(
        snapshot: snapshot, subscriptions: [.accept(firstEventBytes: bytes)])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      #expect(watch.working() == false)
      #expect(server.requests.count == 3)
    }

    @Test func emptyPaneInventoryStillSubscribesAndFindsTheFirstNewPane() throws {
      let empty = try StreamingHerdrServer.snapshot(panes: [], working: [])
      let server = try StreamingHerdrServer(snapshot: empty)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      try #require(watch.working() == false)
      let requests = server.requests
      try #require(requests.count == 3)
      let topologyOnly =
        #"{"id":"lidwake-sub","method":"events.subscribe","params":{"subscriptions":[{"type":"pane.created"},{"type":"pane.closed"},{"type":"pane.exited"},{"type":"pane.agent_detected"}]}}"#
      #expect(requests[1] == Data((topologyOnly + "\n").utf8))
      server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: ["first"], working: ["first"]))
      try #require(server.sendEvents(Data((#"{"event":"pane.created"}"# + "\n").utf8)))
      #expect(watch.working() == true)
      #expect(server.requests.count == 6)
    }

    @Test func eventSequenceEqualsFreshPollingAndAppliesEveryLineInOrder() throws {
      let panes = ["p", "q", "r"]
      let initial = try StreamingHerdrServer.snapshot(panes: panes, working: [])
      let server = try StreamingHerdrServer(snapshot: initial)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      #expect(try watch.working() == freshAnswer(server))

      let steps: [([(String, String)], Set<String>)] = [
        ([("p", "working")], ["p"]),
        ([("r", "working"), ("p", "blocked"), ("p", "done")], ["r"]),
        ([("r", "idle"), ("q", "working"), ("q", "unknown")], []),
        ([("p", "working"), ("p", "idle"), ("p", "working")], ["p"]),
        ([("p", "done")], []),
      ]
      for (index, step) in steps.enumerated() {
        let (events, working) = step
        server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: panes, working: working))
        let batch = try events.reduce(into: Data()) { data, event in
          data.append(try StreamingHerdrServer.status(event.0, event.1))
        }
        try #require(server.sendEvents(batch))
        let requestCount = server.requests.count
        let watched = watch.working()
        #expect(
          server.requests.count == requestCount,
          "step \(index) issued an RPC instead of using events")
        #expect(try watched == freshAnswer(server), "step \(index)")
        #expect(watched == !working.isEmpty, "step \(index)")
      }
    }

    @Test func unfinishedEventIsBufferedAcrossNonblockingReads() throws {
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: [])
      let server = try StreamingHerdrServer(snapshot: snapshot)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      try #require(watch.working() == false)
      let line = try StreamingHerdrServer.status("p", "working")
      try #require(server.sendEvents(Data(line.dropLast(4))))
      #expect(watch.working() == false)
      #expect(watch.working() == false)
      try #require(server.sendEvents(Data(line.suffix(4))))
      #expect(watch.working() == true)
      #expect(server.requests.count == 3)
    }

    @Test func topologyAndMalformedLinesResyncInTheSameCall() throws {
      let initial = try StreamingHerdrServer.snapshot(panes: ["p"], working: [])
      let server = try StreamingHerdrServer(snapshot: initial)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      try #require(watch.working() == false)

      let lines = [
        #"{"event":"pane.created"}"#, #"{"event":"pane.closed"}"#,
        #"{"event":"pane.exited"}"#, #"{"event":"pane.agent_detected"}"#, "{broken",
      ]
      for (index, line) in lines.enumerated() {
        let pane = "new:\(index)"
        let working: Set<String> = index.isMultiple(of: 2) ? [pane] : []
        server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: [pane], working: working))
        try #require(server.sendEvents(Data((line + "\n").utf8)))
        let requestCount = server.requests.count
        let watched = watch.working()
        #expect(server.requests.count == requestCount + 3, "line: \(line)")
        #expect(try watched == freshAnswer(server), "line: \(line)")
        #expect(watched == !working.isEmpty)
      }
    }

    @Test func serverRestartAndEOFUseTheNewServerAndDownReturnsNil() throws {
      let initial = try StreamingHerdrServer.snapshot(panes: ["p"], working: [])
      let original = try StreamingHerdrServer(snapshot: initial)
      defer { original.stop() }
      let watch = HerdrWatch(socketPath: original.path, timeout: 0.5)
      defer { watch.close() }
      try #require(watch.working() == false)
      original.stop()

      let changed = try StreamingHerdrServer.snapshot(panes: ["q"], working: ["q"])
      let replacement = try StreamingHerdrServer(path: original.path, snapshot: changed)
      defer { replacement.stop() }
      let watched = watch.working()
      #expect(watched == true)
      #expect(replacement.requests.count == 3)
      #expect(try watched == freshAnswer(replacement))
      replacement.stop()
      #expect(watch.working() == nil)
      #expect(watch.working() == nil)
    }

    @Test func failedSubscriptionReturnsThePolledAnswerAndTriesAgainNextCall() throws {
      let initial = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let replies: [StreamingHerdrServer.SubscriptionReply] = [
        StreamingHerdrServer.unsupported,
        .line(#"{"id":"wrong","result":{"type":"subscription_started"}}"#),
        .line(#"{"id":"lidwake-sub","result":{"type":"other"}}"#),
        .line("[]"), .eof,
      ]
      for (index, reply) in replies.enumerated() {
        let server = try StreamingHerdrServer(snapshot: initial, subscriptions: [reply])
        defer { server.stop() }
        let watch = HerdrWatch(socketPath: server.path, timeout: 0.25)
        defer { watch.close() }
        #expect(watch.working() == true, "handshake failure \(index)")
        #expect(server.requests.count == 2, "handshake failure \(index) should use S1")
        server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: ["p"], working: []))
        #expect(watch.working() == false, "retry \(index)")
        #expect(server.requests.count == 5)
      }
    }

    @Test func silentSubscriptionReturnsThePolledAnswerAtTheClientTimeout() throws {
      let snapshot = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(
        snapshot: snapshot, subscriptions: [.silent(closeAfter: .seconds(2))])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.25)
      defer { watch.close() }

      let start = ContinuousClock.now
      let answer = watch.working()
      let elapsed = start.duration(to: .now)
      #expect(answer == true)
      #expect(elapsed >= .milliseconds(200) && elapsed <= .milliseconds(750), "elapsed \(elapsed)")
      #expect(server.requests.count == 2)

      server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: ["p"], working: []))
      #expect(watch.working() == false)
      #expect(server.requests.count == 5)
    }

    @Test func malformedFirstSnapshotReturnsNilWithoutSubscribing() throws {
      let malformed = Data(#"{"id":"lidwake","error":{}}"#.utf8)
      let server = try StreamingHerdrServer(snapshot: malformed)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }

      #expect(watch.working() == nil)
      #expect(server.requests == [StreamingHerdrServer.snapshotRequest])
    }

    @Test func failedSubscriptionConnectReturnsThePolledAnswer() throws {
      for working in [false, true] {
        let snapshot = try StreamingHerdrServer.snapshot(
          panes: ["p"], working: working ? ["p"] : [])
        let server = try StreamingHerdrServer(snapshot: snapshot, unlinkOnFirstSnapshot: true)
        defer { server.stop() }
        let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
        defer { watch.close() }

        #expect(watch.working() == working)
        #expect(!FileManager.default.fileExists(atPath: server.path))
        #expect(server.requests == [StreamingHerdrServer.snapshotRequest])
      }
    }

    @Test func aFailedSecondSnapshotClosesTheSubscriptionAndReturnsNil() throws {
      let good = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let malformed = Data(#"{"id":"lidwake","error":{}}"#.utf8)
      let server = try StreamingHerdrServer(snapshot: good, snapshots: [good, malformed])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      #expect(watch.working() == nil)
      #expect(server.requests.count == 3)
      #expect(eventually(timeout: 2) { server.subscriberCount == 0 })
      #expect(watch.working() == true)
      #expect(server.requests.count == 6)
    }

    @Test func changedPaneSetResubscribesUsingTheAlreadyReadSnapshot() throws {
      let first = try StreamingHerdrServer.snapshot(panes: ["old"], working: [])
      let second = try StreamingHerdrServer.snapshot(panes: ["new"], working: ["new"])
      let server = try StreamingHerdrServer(snapshot: second, snapshots: [first, second, second])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      #expect(watch.working() == true)
      let requests = server.requests
      try #require(requests.count == 5)
      #expect(requests[0] == StreamingHerdrServer.snapshotRequest)
      #expect(requests[2] == StreamingHerdrServer.snapshotRequest)
      #expect(requests[4] == StreamingHerdrServer.snapshotRequest)
      #expect(String(decoding: requests[1], as: UTF8.self).contains(#""pane_id":"old""#))
      #expect(String(decoding: requests[3], as: UTF8.self).contains(#""pane_id":"new""#))
      #expect(eventually(timeout: 2) { server.subscriberCount == 1 })
    }

    @Test func changingPaneSetsCapOneCallAtThreeSubscriptionsAndUseLastSnapshot() throws {
      let a = try StreamingHerdrServer.snapshot(panes: ["a"], working: [])
      let b = try StreamingHerdrServer.snapshot(panes: ["b"], working: [])
      let c = try StreamingHerdrServer.snapshot(panes: ["c"], working: [])
      let d = try StreamingHerdrServer.snapshot(panes: ["d"], working: ["d"])
      let server = try StreamingHerdrServer(snapshot: d, snapshots: [a, b, c, d])
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      #expect(watch.working() == true)
      let requests = server.requests
      try #require(requests.count == 7)
      for (request, pane) in zip([requests[1], requests[3], requests[5]], ["a", "b", "c"]) {
        #expect(String(decoding: request, as: UTF8.self).contains("\"pane_id\":\"\(pane)\""))
      }
      #expect(eventually(timeout: 2) { server.subscriberCount == 0 })
      #expect(watch.working() == true)
      #expect(server.requests.count == 10)
    }

    @Test func oversizedUnterminatedEventResyncsWithinTheReadThatCrossesTheLimit() throws {
      let initial = try StreamingHerdrServer.snapshot(panes: ["p"], working: [])
      let server = try StreamingHerdrServer(snapshot: initial)
      defer { server.stop() }
      let watch = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch.close() }
      try #require(watch.working() == false)
      server.updateSnapshot(try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"]))
      try #require(server.queueEvents(Data(repeating: 65, count: HerdrClient.maxResponseBytes)))
      try #require(
        eventually(timeout: 5) {
          #expect(watch.working() == false)
          return !server.hasPendingEventBytes
        })
      #expect(watch.working() == false)
      try #require(server.requests.count == 3)
      try #require(server.sendEvents(Data([65])))
      #expect(watch.working() == true)
      #expect(server.requests.count == 6)
    }

    @Test func repeatedResyncFailuresExplicitCloseAndDeinitReturnToTheFDBaseline() throws {
      let good = try StreamingHerdrServer.snapshot(panes: ["p"], working: ["p"])
      let server = try StreamingHerdrServer(snapshot: good)
      defer { server.stop() }
      let badServer = try StreamingHerdrServer(
        snapshot: good, defaultSubscription: StreamingHerdrServer.unsupported)
      defer { badServer.stop() }
      let polling = HerdrWatch(socketPath: badServer.path, timeout: 0.5)
      defer { polling.close() }
      var watch: HerdrWatch? = HerdrWatch(socketPath: server.path, timeout: 0.5)
      defer { watch?.close() }
      try #require(watch?.working() == true)
      try #require(polling.working() == true)
      watch?.close()
      try #require(eventually(timeout: 2) { server.subscriberCount == 0 })
      let baseline = openFDCount()
      for _ in 0..<12 {
        try #require(watch?.working() == true)
        server.dropSubscribers()
        try #require(watch?.working() == true)
        watch?.close()
        watch?.close()
        try #require(polling.working() == true)
      }
      try #require(eventually(timeout: 2) { server.subscriberCount == 0 })
      #expect(openFDCount() == baseline)
      try #require(watch?.working() == true)
      watch = nil
      try #require(eventually(timeout: 2) { server.subscriberCount == 0 })
      #expect(openFDCount() == baseline)
    }

    private func freshAnswer(_ server: StreamingHerdrServer) throws -> Bool {
      let fresh = try HerdrClient(socketPath: server.path, timeout: 0.5).snapshot()
      return try HerdrSnapshot.workingAgentCount(fresh) > 0
    }
  }
}
