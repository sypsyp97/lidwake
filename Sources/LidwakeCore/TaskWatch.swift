import CoreServices
import Foundation
import os

private let log = Logger(subsystem: "dev.lidwake", category: "tasks")

/// `TaskFileScanner.hasOpenTaskOutput()` without a full scan per call. A found holder is
/// re-checked in O(1); a full scan runs only after `markDirty()` or when the holder is gone.
/// Contract: a holder that appears without a `markDirty()` since the last full scan is found
/// only after the next `markDirty()`.
public final class TaskWatch: Sendable {
  private struct State: Sendable {
    var dirty = true
    var witness: TaskHolder?
  }

  private let scanner: HolderScanner
  private let state = OSAllocatedUnfairLock(initialState: State())

  public init(scanner: HolderScanner) {
    self.scanner = scanner
  }

  public func markDirty() {
    state.withLock { $0.dirty = true }
  }

  public func hasOpenTaskOutput() -> Bool {
    if let witness = state.withLock({ $0.witness }) {
      if scanner.holds(witness) { return true }
      state.withLock {
        $0.witness = nil
        $0.dirty = true
      }
    }
    // Dirty is cleared before the scan, so a markDirty() during the scan keeps the next
    // call dirty.
    let scan = state.withLock { current in
      defer { current.dirty = false }
      return current.dirty
    }
    guard scan else { return false }
    let found = scanner.findHolder()
    state.withLock { $0.witness = found }
    return found != nil
  }
}

/// One FSEvents stream on the canonical task root. `onChange` runs on a private serial
/// queue for each batch that may start or reveal a task output file.
public final class TaskFileEvents: Sendable {
  /// The stream handle. FSEventStreamRef is a non-Sendable OpaquePointer; it is only used
  /// under `stream`'s lock, and FSEvents allows Stop/Invalidate/Release from any thread.
  private struct Stream: @unchecked Sendable {
    let ref: FSEventStreamRef
    let handler: Handler
  }

  /// What the C callback needs; retained by the stream through its context.
  private final class Handler: Sendable {
    let rootPrefix: String
    let onChange: @Sendable () -> Void
    /// Set by `stop()`; read on the callback queue, so a batch already queued when the
    /// stream stops calls nothing.
    let stopped = OSAllocatedUnfairLock(initialState: false)

    init(rootPrefix: String, onChange: @escaping @Sendable () -> Void) {
      self.rootPrefix = rootPrefix
      self.onChange = onChange
    }
  }

  private static let createFlags = FSEventStreamCreateFlags(
    kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
      | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
  /// Events after which files may have appeared unreported.
  private static let rescanFlags = FSEventStreamEventFlags(
    kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
      | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagEventIdsWrapped
      | kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount
      | kFSEventStreamEventFlagUnmount)
  private static let renamedDirectory = FSEventStreamEventFlags(
    kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)

  private let root: URL
  private let latency: TimeInterval
  private let onChange: @Sendable () -> Void
  private let queue = DispatchQueue(label: "dev.lidwake.task-events")
  private let onQueue = DispatchSpecificKey<Bool>()
  private let stream = OSAllocatedUnfairLock<Stream?>(initialState: nil)

  public init(
    root: URL, latency: TimeInterval = 1, onChange: @escaping @Sendable () -> Void
  ) {
    self.root = root
    self.latency = latency
    self.onChange = onChange
    queue.setSpecific(key: onQueue, value: true)
  }

  deinit {
    stop()
  }

  /// False when the stream cannot be created or started. Starting a started stream is true.
  public func start() -> Bool {
    stream.withLock { current in
      if current != nil { return true }
      let canonical = TaskFileScanner.canonicalPath(root.path)
      let handler = Handler(rootPrefix: canonical + "/", onChange: onChange)
      var context = FSEventStreamContext(
        version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
        retain: { info in
          guard let info else { return nil }
          _ = Unmanaged<Handler>.fromOpaque(info).retain()
          return info
        },
        release: { info in
          guard let info else { return }
          Unmanaged<Handler>.fromOpaque(info).release()
        },
        copyDescription: nil)
      guard
        let ref = FSEventStreamCreate(
          kCFAllocatorDefault, Self.callback, &context, [canonical] as CFArray,
          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, Self.createFlags)
      else {
        log.error("cannot create an FSEvents stream on \(canonical, privacy: .public)")
        return false
      }
      FSEventStreamSetDispatchQueue(ref, queue)
      guard FSEventStreamStart(ref) else {
        log.error("cannot start the FSEvents stream on \(canonical, privacy: .public)")
        FSEventStreamInvalidate(ref)
        FSEventStreamRelease(ref)
        return false
      }
      current = Stream(ref: ref, handler: handler)
      return true
    }
  }

  /// After `stop()` returns, `onChange` is not called again.
  public func stop() {
    let stopped = stream.withLock { current -> Bool in
      guard let open = current else { return false }
      open.handler.stopped.withLock { $0 = true }
      FSEventStreamStop(open.ref)
      FSEventStreamInvalidate(open.ref)
      FSEventStreamRelease(open.ref)
      current = nil
      return true
    }
    // A callback that passed the stopped check before it was set may still be running;
    // wait for it, unless this is that callback.
    if stopped && DispatchQueue.getSpecific(key: onQueue) == nil {
      queue.sync {}
    }
  }

  private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
    guard let info else { return }
    let handler = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue()
    // UseCFTypes: `paths` is a CFArray of CFString, one per event.
    let paths = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
    for index in 0..<count {
      let flag = flags[index]
      if flag & rescanFlags != 0 || flag & renamedDirectory == renamedDirectory
        || isTaskOutput(paths[index] as? String, below: handler.rootPrefix)
      {
        if handler.stopped.withLock({ $0 }) { return }
        handler.onChange()
        return
      }
    }
  }

  private static func isTaskOutput(_ path: String?, below rootPrefix: String) -> Bool {
    guard let path, path.hasPrefix(rootPrefix) else { return false }
    return TaskFileScanner.isTaskOutput(relative: path.dropFirst(rootPrefix.count))
  }
}
