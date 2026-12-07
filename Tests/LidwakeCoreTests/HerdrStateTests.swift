import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct HerdrStateTests {
    @Test func snapshotSeparatesPaneInventoryFromWorkingAgents() throws {
      let json = Data(
        """
        {"result":{"snapshot":{
            "panes":[{"pane_id":"w:p1"},{"pane_id":"w:p3"},{"pane_id":"w:p2"},{"pane_id":"w:p1"}],
            "agents":[{"pane_id":"w:p2","agent_status":"working"},
                      {"pane_id":"w:p3","agent_status":"blocked"},
                      {"pane_id":"w:outside","agent_status":"working"}]
        }}}
        """.utf8)
      let state = try HerdrSnapshot.state(json)
      #expect(
        state == HerdrState(panes: ["w:p1", "w:p2", "w:p3"], working: ["w:p2", "w:outside"]))
    }

    @Test func missingPaneAndAgentKeysDefaultIndependently() throws {
      let empty = Data(#"{"result":{"snapshot":{}}}"#.utf8)
      let paneOnly = Data(#"{"result":{"snapshot":{"panes":[{"pane_id":"p"}]}}}"#.utf8)
      let agentOnly = Data(
        #"{"result":{"snapshot":{"agents":[{"pane_id":"p","agent_status":"working"}]}}}"#.utf8)
      #expect(try HerdrSnapshot.state(empty) == HerdrState(panes: [], working: []))
      #expect(try HerdrSnapshot.state(paneOnly) == HerdrState(panes: ["p"], working: []))
      #expect(try HerdrSnapshot.state(agentOnly) == HerdrState(panes: [], working: ["p"]))
    }

    @Test func workingSetAgreesWithWorkingCountForOneAgentPerPane() throws {
      let panes = ["idle", "worker", "another"]
      let cases: [Set<String>] = [[], ["worker"], ["idle", "another"], Set(panes)]
      for working in cases {
        let json = try StreamingHerdrServer.snapshot(panes: panes, working: working)
        let state = try HerdrSnapshot.state(json)
        let count = try HerdrSnapshot.workingAgentCount(json)
        #expect(state.working == working)
        #expect(!state.working.isEmpty == (count > 0))
      }
    }

    @Test func malformedSnapshotEnvelopesThrowTheProtocolError() {
      for document in [
        "{", "[]", "{}", #"{"result":{}}"#, #"{"result":{"snapshot":null}}"#,
        #"{"error":{"code":1},"result":{"snapshot":{}}}"#,
      ] {
        #expect(throws: HerdrError.malformed, "\(document)") {
          try HerdrSnapshot.state(Data(document.utf8))
        }
      }
    }

    @Test func invalidPaneAndAgentListsAreMalformed() {
      let snapshots = [
        #"{"panes":{}}"#, #"{"panes":null}"#, #"{"panes":["p"]}"#,
        #"{"panes":[{}]}"#, #"{"panes":[{"pane_id":7}]}"#,
        #"{"agents":null}"#, #"{"agents":{}}"#, #"{"agents":[1]}"#, #"{"agents":["x"]}"#,
        #"{"agents":[{"agent_status":"working"}]}"#,
        #"{"agents":[{"pane_id":7,"agent_status":"idle"}]}"#,
      ]
      for snapshot in snapshots {
        let json = Data("{\"result\":{\"snapshot\":\(snapshot)}}".utf8)
        #expect(throws: HerdrError.malformed, "\(snapshot)") { try HerdrSnapshot.state(json) }
      }
    }

    @Test func statusEventsPreservePaneAndMatchOnlyTheLiteralWorkingStatus() throws {
      for status in ["working", "idle", "blocked", "done", "unknown", "Working", "other"] {
        let line = try StreamingHerdrServer.status("w6P:p1", status).dropLast()
        #expect(
          try HerdrSnapshot.event(Data(line))
            == .status(paneID: "w6P:p1", working: status == "working"))
      }
    }

    @Test func allFourTopologyEventsIgnoreTheirData() throws {
      for kind in ["pane.created", "pane.closed", "pane.exited", "pane.agent_detected"] {
        let line = Data("{\"event\":\"\(kind)\",\"data\":17}".utf8)
        #expect(try HerdrSnapshot.event(line) == .topology)
      }
      #expect(try HerdrSnapshot.event(Data(#"{"event":"pane.created"}"#.utf8)) == .topology)
    }

    @Test func malformedEventsThrowTheProtocolError() {
      let lines = [
        "{", "[]", "null", "{}", #"{"event":7}"#, #"{"event":"pane.other"}"#,
        #"{"event":"pane.agent_status_changed"}"#,
        #"{"event":"pane.agent_status_changed","data":{"agent_status":"working"}}"#,
        #"{"event":"pane.agent_status_changed","data":{"pane_id":7,"agent_status":"working"}}"#,
        #"{"event":"pane.agent_status_changed","data":{"pane_id":"p"}}"#,
        #"{"event":"pane.agent_status_changed","data":{"pane_id":"p","agent_status":true}}"#,
        #"{"error":{"code":1},"event":"pane.created"}"#,
      ]
      for line in lines {
        #expect(throws: HerdrError.malformed, "\(line)") {
          try HerdrSnapshot.event(Data(line.utf8))
        }
      }
    }
  }
}
