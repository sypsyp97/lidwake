import Darwin
import Foundation
import os

private let log = Logger(subsystem: "dev.lidwake", category: "herdr")

/// Answers "is any herdr agent working?" like `HerdrClient.snapshot()` + `workingAgentCount`,
/// but follows an `events.subscribe` connection instead of taking a snapshot per call.
/// It has no thread, timer or dispatch source: each call reads what the connection holds.
public final class HerdrWatch: Sendable {
  private static let maxSubscriptionAttempts = 3
  private static let chunkSize = 64 * 1024

  private struct Subscription: Sendable {
    let fd: Int32
    /// Received bytes after the last complete line.
    var buffer: [UInt8]
    var working: Set<String>
  }

  private let client: HerdrClient
  private let subscription = OSAllocatedUnfairLock<Subscription?>(initialState: nil)

  public init(socketPath: String, timeout: TimeInterval = 2) {
    client = HerdrClient(socketPath: socketPath, timeout: timeout)
  }

  deinit {
    close()
  }

  /// `nil` when herdr is unreachable.
  public func working() -> Bool? {
    subscription.withLock { current in
      if var synced = current {
        current = nil
        if Self.drain(&synced, read: true) {
          current = synced
          return !synced.working.isEmpty
        }
        Darwin.close(synced.fd)
      }
      return sync(&current)
    }
  }

  public func close() {
    subscription.withLock { current in
      if let open = current { Darwin.close(open.fd) }
      current = nil
    }
  }

  /// Snapshot, subscribe for the snapshot's panes, snapshot again. The subscription is kept
  /// only when both snapshots list the same panes, so no pane can change unseen in between.
  private func sync(_ current: inout Subscription?) -> Bool? {
    guard var first = snapshotState() else { return nil }
    for _ in 0..<Self.maxSubscriptionAttempts {
      guard let (fd, rest) = subscribe(panes: first.panes) else {
        return !first.working.isEmpty
      }
      guard let second = snapshotState() else {
        Darwin.close(fd)
        return nil
      }
      var candidate = Subscription(fd: fd, buffer: rest, working: second.working)
      // Kept input with a topology event changed the panes since `second`: resubscribe.
      guard second.panes == first.panes, Self.drain(&candidate, read: false) else {
        Darwin.close(fd)
        first = second
        continue
      }
      current = candidate
      return !candidate.working.isEmpty
    }
    log.debug("herdr panes kept changing; answering from the last snapshot")
    return !first.working.isEmpty
  }

  private func snapshotState() -> HerdrState? {
    do {
      return try HerdrSnapshot.state(client.snapshot())
    } catch {
      log.debug("herdr unreachable: \(String(describing: error), privacy: .public)")
      return nil
    }
  }

  /// An open, non-blocking subscription and the bytes received after its acknowledgement;
  /// nil (nothing left open) when herdr refuses or does not answer.
  private func subscribe(panes: Set<String>) -> (fd: Int32, rest: [UInt8])? {
    let fd: Int32
    do {
      fd = try client.openConnection()
    } catch {
      log.debug("herdr subscribe: \(String(describing: error), privacy: .public)")
      return nil
    }
    do {
      let deadline = Date().addingTimeInterval(client.timeout)
      try client.send(Self.request(panes: panes), to: fd, deadline: deadline)
      let answer = try client.receiveLine(from: fd, deadline: deadline)
      guard answer.terminated, Self.isSubscriptionStarted(answer.line) else {
        throw HerdrError.malformed
      }
      let flags = fcntl(fd, F_GETFL)
      guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
        throw HerdrError.io(errno)
      }
      return (fd, answer.rest)
    } catch {
      log.debug("herdr subscribe: \(String(describing: error), privacy: .public)")
      Darwin.close(fd)
      return nil
    }
  }

  private static func request(panes: Set<String>) throws -> [UInt8] {
    var line =
      #"{"id":"lidwake-sub","method":"events.subscribe","params":{"subscriptions":["#
      + #"{"type":"pane.created"},{"type":"pane.closed"},{"type":"pane.exited"},"#
      + #"{"type":"pane.agent_detected"}"#
    for pane in panes.sorted() {
      let id = try JSONSerialization.data(
        withJSONObject: pane, options: [.fragmentsAllowed, .withoutEscapingSlashes])
      line +=
        #",{"type":"pane.agent_status_changed","pane_id":"#
        + String(decoding: id, as: UTF8.self) + "}"
    }
    line += "]}}\n"
    return Array(line.utf8)
  }

  private static func isSubscriptionStarted(_ line: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: line),
      let response = object as? [String: Any],
      response["id"] as? String == "lidwake-sub",
      let result = response["result"] as? [String: Any]
    else { return false }
    return result["type"] as? String == "subscription_started"
  }

  /// Applies the buffered lines (after reading everything the connection holds, if `read`).
  /// False when the subscription must be dropped: topology change, bad line, EOF, read
  /// error, or an over-long partial line.
  private static func drain(_ subscription: inout Subscription, read: Bool) -> Bool {
    guard apply(&subscription) else { return false }
    guard read else { return true }
    var chunk = [UInt8](repeating: 0, count: chunkSize)
    while true {
      let count = chunk.withUnsafeMutableBytes {
        Darwin.read(subscription.fd, $0.baseAddress, $0.count)
      }
      if count > 0 {
        subscription.buffer.append(contentsOf: chunk[0..<count])
        guard apply(&subscription) else { return false }
        continue
      }
      if count == 0 {
        log.debug("herdr subscription closed by the server")
        return false
      }
      switch errno {
      case EAGAIN, EWOULDBLOCK: return true
      case EINTR: continue
      case let code:
        log.debug("herdr subscription read: errno \(code, privacy: .public)")
        return false
      }
    }
  }

  /// Applies every complete line in the buffer, in order; the partial last line stays.
  private static func apply(_ subscription: inout Subscription) -> Bool {
    var start = subscription.buffer.startIndex
    defer { subscription.buffer.removeSubrange(..<start) }
    while let newline = subscription.buffer[start...].firstIndex(of: 0x0A) {
      let line = Data(subscription.buffer[start..<newline])
      start = newline + 1
      do {
        switch try HerdrSnapshot.event(line) {
        case .status(let pane, true): subscription.working.insert(pane)
        case .status(let pane, false): subscription.working.remove(pane)
        case .topology:
          log.debug("herdr panes changed; resyncing")
          return false
        }
      } catch {
        log.debug("herdr subscription line: \(String(describing: error), privacy: .public)")
        return false
      }
    }
    guard subscription.buffer.count - start <= HerdrClient.maxResponseBytes else {
      log.debug("herdr subscription line longer than the limit")
      return false
    }
    return true
  }
}
