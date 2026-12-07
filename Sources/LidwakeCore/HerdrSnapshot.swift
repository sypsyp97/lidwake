import Foundation

public enum HerdrError: Error, Equatable {
  case malformed, timeout, tooLarge
  case connect(Int32)
  case io(Int32)
}

/// The panes herdr knows and the panes whose agent is working.
public struct HerdrState: Equatable, Sendable {
  /// `pane_id` of every entry in `result.snapshot.panes`.
  public var panes: Set<String>
  /// `pane_id` of every agent with `agent_status == "working"`.
  public var working: Set<String>

  public init(panes: Set<String>, working: Set<String>) {
    self.panes = panes
    self.working = working
  }
}

/// One line of an `events.subscribe` connection.
public enum HerdrEvent: Equatable, Sendable {
  case status(paneID: String, working: Bool)
  /// A pane appeared, ended or got an agent: the set of panes to follow changed.
  case topology
}

public enum HerdrSnapshot {
  private static let topologyEvents: Set<String> = [
    "pane.created", "pane.closed", "pane.exited", "pane.agent_detected",
  ]

  /// Counts `result.snapshot.agents[*]` with `agent_status == "working"`.
  public static func workingAgentCount(_ json: Data) throws -> Int {
    try agents(snapshot(json)).reduce(0) { count, agent in
      count + (isWorking(agent) ? 1 : 0)
    }
  }

  public static func state(_ json: Data) throws -> HerdrState {
    let snapshot = try snapshot(json)
    var panes = Set<String>()
    if let rawPanes = snapshot["panes"] {
      guard let entries = rawPanes as? [[String: Any]] else { throw HerdrError.malformed }
      for entry in entries {
        guard let id = entry["pane_id"] as? String else { throw HerdrError.malformed }
        panes.insert(id)
      }
    }
    var working = Set<String>()
    for agent in try agents(snapshot) {
      guard let id = agent["pane_id"] as? String else { throw HerdrError.malformed }
      if isWorking(agent) { working.insert(id) }
    }
    return HerdrState(panes: panes, working: working)
  }

  /// `line` is one subscription line without its newline.
  public static func event(_ line: Data) throws -> HerdrEvent {
    guard let object = try? JSONSerialization.jsonObject(with: line),
      let message = object as? [String: Any],
      message["error"] == nil,
      let name = message["event"] as? String
    else { throw HerdrError.malformed }
    if topologyEvents.contains(name) { return .topology }
    guard name == "pane.agent_status_changed",
      let data = message["data"] as? [String: Any],
      let paneID = data["pane_id"] as? String,
      let status = data["agent_status"] as? String
    else { throw HerdrError.malformed }
    return .status(paneID: paneID, working: status == "working")
  }

  /// `result.snapshot` of a successful response.
  private static func snapshot(_ json: Data) throws -> [String: Any] {
    guard let object = try? JSONSerialization.jsonObject(with: json),
      let response = object as? [String: Any],
      response["error"] == nil,
      let result = response["result"] as? [String: Any],
      let snapshot = result["snapshot"] as? [String: Any]
    else { throw HerdrError.malformed }
    return snapshot
  }

  /// A missing `agents` key is an empty list.
  private static func agents(_ snapshot: [String: Any]) throws -> [[String: Any]] {
    guard let rawAgents = snapshot["agents"] else { return [] }
    guard let agents = rawAgents as? [[String: Any]] else { throw HerdrError.malformed }
    return agents
  }

  private static func isWorking(_ agent: [String: Any]) -> Bool {
    (agent["agent_status"] as? String) == "working"
  }
}
