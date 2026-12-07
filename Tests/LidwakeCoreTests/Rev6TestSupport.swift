import Darwin
import Foundation

/// A fake at the herdr socket boundary. Each peer can issue exactly one request.
final class StreamingHerdrServer: @unchecked Sendable {
  enum SubscriptionReply: Sendable {
    case accept(firstEventBytes: Data = Data())
    case line(String)
    case silent(closeAfter: Duration)
    case eof
  }

  static let snapshotRequest = Data(
    "{\"id\":\"lidwake\",\"method\":\"session.snapshot\",\"params\":{}}\n".utf8)
  static let ack = Data(
    "{\"id\":\"lidwake-sub\",\"result\":{\"type\":\"subscription_started\"}}\n".utf8)
  static let unsupported = SubscriptionReply.line(
    "{\"id\":\"lidwake-sub\",\"error\":{\"message\":\"unknown method\"}}")

  static func snapshot(panes: [String], working: Set<String>) throws -> Data {
    let agents = panes.map {
      ["pane_id": $0, "agent_status": working.contains($0) ? "working" : "idle"]
    }
    return try JSONSerialization.data(withJSONObject: [
      "id": "lidwake",
      "result": ["snapshot": ["panes": panes.map { ["pane_id": $0] }, "agents": agents]],
    ])
  }

  static func status(_ pane: String, _ status: String) throws -> Data {
    try JSONSerialization.data(withJSONObject: [
      "event": "pane.agent_status_changed", "data": ["pane_id": pane, "agent_status": status],
    ]) + Data([10])
  }

  private final class Peer {
    let fd: Int32
    var input = Data()
    var output = Data()
    var written = 0
    var receivedRequest = false
    var streaming = false
    var closeAfterWrite = false
    var closeDeadline: ContinuousClock.Instant?

    init(_ fd: Int32) { self.fd = fd }
  }

  let path: String
  private let listener: Int32
  private let lock = NSLock()
  private let finished = DispatchSemaphore(value: 0)
  private var stopped = false
  private var peers: [Int32: Peer] = [:]
  private var received: [Data] = []
  private var currentSnapshot: Data
  private var scriptedSnapshots: [Data]
  private var scriptedSubscriptions: [SubscriptionReply]
  private let defaultSubscription: SubscriptionReply
  private let unlinkOnFirstSnapshot: Bool

  init(
    path: String = TempPaths.shortTmpPath(".sock"), snapshot: Data,
    snapshots: [Data] = [], subscriptions: [SubscriptionReply] = [],
    defaultSubscription: SubscriptionReply = .accept(), unlinkOnFirstSnapshot: Bool = false
  ) throws {
    self.path = path
    self.currentSnapshot = snapshot
    self.scriptedSnapshots = snapshots
    self.scriptedSubscriptions = subscriptions
    self.defaultSubscription = defaultSubscription
    self.unlinkOnFirstSnapshot = unlinkOnFirstSnapshot
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    guard withUnixAddress(path, { bind(fd, $0, $1) }) == 0 else {
      close(fd)
      throw POSIXError(.EADDRINUSE)
    }
    guard listen(fd, 16) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
      fcntl(fd, F_SETFD, FD_CLOEXEC) == 0
    else {
      close(fd)
      unlink(path)
      throw POSIXError(.EIO)
    }
    listener = fd
    Thread { [self] in serve() }.start()
  }

  var requests: [Data] { lock.withLock { received } }
  var subscriberCount: Int { lock.withLock { peers.values.filter(\.streaming).count } }
  var hasPendingEventBytes: Bool {
    lock.withLock { peers.values.contains { $0.streaming && !$0.output.isEmpty } }
  }

  func updateSnapshot(_ data: Data) {
    lock.withLock { currentSnapshot = data }
  }

  /// Small event batches wait until the kernel has accepted all their bytes.
  func sendEvents(_ data: Data) -> Bool {
    guard queueEvents(data) else { return false }
    return eventually(timeout: 2) { !hasPendingEventBytes }
  }

  /// Leave large payloads queued while the test drives reads on the watch.
  func queueEvents(_ data: Data) -> Bool {
    lock.withLock {
      let subscribers = peers.values.filter(\.streaming)
      for subscriber in subscribers { subscriber.output.append(data) }
      return !subscribers.isEmpty
    }
  }

  func dropSubscribers() {
    lock.withLock {
      for peer in peers.values.filter(\.streaming) { disconnect(peer) }
    }
  }

  func stop() {
    let shouldWait = lock.withLock {
      guard !stopped else { return false }
      stopped = true
      return true
    }
    if shouldWait { _ = finished.wait(timeout: .now() + 2) }
  }

  private func serve() {
    while lock.withLock({ !stopped }) {
      lock.withLock {
        if !stopped {
          acceptPeers()
          for peer in Array(peers.values) { service(peer) }
        }
      }
      usleep(1_000)
    }
    lock.withLock {
      for peer in Array(peers.values) { disconnect(peer) }
      close(listener)
      unlink(path)
    }
    finished.signal()
  }

  private func acceptPeers() {
    for _ in 0..<16 {
      let fd = accept(listener, nil, nil)
      guard fd >= 0 else { return }
      var enabled: Int32 = 1
      guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0
      else {
        close(fd)
        continue
      }
      peers[fd] = Peer(fd)
    }
  }

  private func service(_ peer: Peer) {
    if let deadline = peer.closeDeadline, ContinuousClock.now >= deadline {
      disconnect(peer)
      return
    }
    var buffer = [UInt8](repeating: 0, count: 4096)
    let count = buffer.withUnsafeMutableBytes { recv(peer.fd, $0.baseAddress, $0.count, 0) }
    if count == 0 || (count < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
      disconnect(peer)
      return
    }
    if count > 0 {
      peer.input.append(contentsOf: buffer.prefix(count))
      if !peer.receivedRequest, let newline = peer.input.firstIndex(of: 10) {
        let request = Data(peer.input[...newline])
        peer.input.removeSubrange(...newline)
        peer.receivedRequest = true
        received.append(request)
        respond(to: request, on: peer)
      }
      // In particular, a request sent on the subscription socket closes it.
      if (peer.receivedRequest && peer.input.contains(10)) || peer.input.count > 65_536 {
        disconnect(peer)
        return
      }
    }
    if peer.written < peer.output.count {
      let sent = peer.output.withUnsafeBytes { bytes in
        send(peer.fd, bytes.baseAddress?.advanced(by: peer.written), bytes.count - peer.written, 0)
      }
      if sent < 0 {
        if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR { disconnect(peer) }
        return
      }
      peer.written += sent
    }
    if peer.written == peer.output.count {
      peer.output = Data()
      peer.written = 0
      if peer.closeAfterWrite { disconnect(peer) }
    }
  }

  private func respond(to request: Data, on peer: Peer) {
    let object = (try? JSONSerialization.jsonObject(with: request)) as? [String: Any]
    switch object?["method"] as? String {
    case "session.snapshot":
      if unlinkOnFirstSnapshot && received.count == 1 {
        // The accepted snapshot still succeeds, but the next connect to this path fails.
        unlink(path)
      }
      let snapshot = scriptedSnapshots.isEmpty ? currentSnapshot : scriptedSnapshots.removeFirst()
      peer.output = snapshot + Data([10])
      peer.closeAfterWrite = true
    case "events.subscribe":
      let reply =
        scriptedSubscriptions.isEmpty ? defaultSubscription : scriptedSubscriptions.removeFirst()
      switch reply {
      case .accept(let firstEventBytes):
        peer.streaming = true
        peer.output = Self.ack + firstEventBytes
      case .line(let message):
        peer.output = Data((message + "\n").utf8)
        peer.closeAfterWrite = true
      case .silent(let closeAfter):
        peer.closeDeadline = ContinuousClock.now.advanced(by: closeAfter)
      case .eof:
        peer.closeAfterWrite = true
      }
    default:
      peer.closeAfterWrite = true
    }
  }

  private func disconnect(_ peer: Peer) {
    peers.removeValue(forKey: peer.fd)
    close(peer.fd)
  }
}
