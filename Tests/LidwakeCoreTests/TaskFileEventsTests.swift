import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct TaskFileEventsTests {
    private final class Changes: @unchecked Sendable {
      private let lock = NSLock()
      private var total = 0
      var count: Int { lock.withLock { total } }
      func record() { lock.withLock { total += 1 } }
    }

    @Test func deliversTaskOutputCreationAndWritesBelowTheCanonicalRoot() throws {
      let root = try makeRoot()
      defer { TempPaths.remove(root) }
      let folder = root.appendingPathComponent("project/session/tasks")
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      let alias = URL(fileURLWithPath: "/tmp").appendingPathComponent(root.lastPathComponent)
      let changes = Changes()
      let watcher = TaskFileEvents(root: alias, latency: 0.05, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())

      let task = folder.appendingPathComponent("a.output")
      try Data("created".utf8).write(to: task)
      try #require(eventually(timeout: 4) { changes.count > 0 })
      try #require(quiet(changes))
      let seen = changes.count
      let handle = try FileHandle(forWritingTo: task)
      try handle.seekToEnd()
      try handle.write(contentsOf: Data(" more output".utf8))
      try handle.close()
      #expect(eventually(timeout: 4) { changes.count > seen })
    }

    @Test func unrelatedFilesDoNotNotifyButALaterMatchingFileDoes() throws {
      let root = try makeRoot()
      defer { TempPaths.remove(root) }
      let tasks = root.appendingPathComponent("tasks")
      try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: false)
      let changes = Changes()
      let watcher = TaskFileEvents(root: root, latency: 0.05, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())
      for path in [
        root.appendingPathComponent("not-in-tasks.output"),
        tasks.appendingPathComponent("notes.txt"),
      ] {
        try Data("unrelated".utf8).write(to: path)
      }
      #expect(!eventually(timeout: 0.7) { changes.count > 0 })
      try Data("task".utf8).write(to: tasks.appendingPathComponent("a.output"))
      #expect(eventually(timeout: 4) { changes.count > 0 })
    }

    @Test func burstNotificationsAreBoundedAndStopSilencesARetainedWatcher() throws {
      let root = try makeRoot()
      defer { TempPaths.remove(root) }
      let tasks = root.appendingPathComponent("tasks")
      try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: false)
      let latency: TimeInterval = 1
      let changes = Changes()
      let watcher = TaskFileEvents(root: root, latency: latency, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())

      let names = ["a.output", "b.output", "c.output"]
      for name in names {
        try Data("task".utf8).write(to: tasks.appendingPathComponent(name))
      }
      try #require(eventually(timeout: 4) { changes.count >= 1 })
      // FSEvents can split the burst into several batches, each of which should notify once.
      #expect(!eventually(timeout: 2 * latency) { changes.count > names.count })

      watcher.stop()
      let countAtStop = changes.count
      try withExtendedLifetime(watcher) {
        try Data("late task".utf8).write(to: tasks.appendingPathComponent("after-stop.output"))
        #expect(!eventually(timeout: 2 * latency) { changes.count != countAtStop })
      }
    }

    @Test func renamingAnEmptyDirectoryIntoTheRootNotifies() throws {
      let container = try makeRoot()
      defer { TempPaths.remove(container) }
      let root = container.appendingPathComponent("watched")
      let source = container.appendingPathComponent("from-outside")
      for directory in [root, source] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
      }
      let changes = Changes()
      let watcher = TaskFileEvents(root: root, latency: 0.05, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())
      try FileManager.default.moveItem(at: source, to: root.appendingPathComponent("renamed-in"))
      #expect(eventually(timeout: 4) { changes.count > 0 })
    }

    @Test func deletingAndRecreatingTheRootNotifiesAndContinuesWatching() throws {
      let container = try makeRoot()
      defer { TempPaths.remove(container) }
      let root = container.appendingPathComponent("watched")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      let changes = Changes()
      let watcher = TaskFileEvents(root: root, latency: 0.05, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())
      try FileManager.default.removeItem(at: root)
      try #require(eventually(timeout: 4) { changes.count > 0 }, "root deletion must notify")
      try #require(quiet(changes))
      let afterDeletion = changes.count
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      try #require(
        eventually(timeout: 4) { changes.count > afterDeletion }, "root recreation must notify")
      try #require(quiet(changes))
      let afterRecreation = changes.count
      let tasks = root.appendingPathComponent("tasks")
      try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: false)
      try Data().write(to: tasks.appendingPathComponent("new.output"))
      #expect(eventually(timeout: 4) { changes.count > afterRecreation })
    }

    @Test func rootThatDoesNotExistAtStartCanAppearAndDeliverTaskEvents() throws {
      let container = try makeRoot()
      defer { TempPaths.remove(container) }
      let root = container.appendingPathComponent("future-root")
      let changes = Changes()
      let watcher = TaskFileEvents(root: root, latency: 0.05, onChange: changes.record)
      defer { watcher.stop() }
      try #require(watcher.start())
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      try #require(eventually(timeout: 4) { changes.count > 0 }, "root creation must notify")
      try #require(quiet(changes))
      let beforeTask = changes.count
      let tasks = root.appendingPathComponent("tasks")
      try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: false)
      try Data().write(to: tasks.appendingPathComponent("new.output"))
      #expect(eventually(timeout: 4) { changes.count > beforeTask })
    }

    @Test func repeatedStartStopAndDeinitReturnToTheFDBaseline() throws {
      let root = try makeRoot()
      defer { TempPaths.remove(root) }
      let tasks = root.appendingPathComponent("tasks")
      try FileManager.default.createDirectory(at: tasks, withIntermediateDirectories: false)
      let changes = Changes()
      let warmup = TaskFileEvents(root: root, latency: 0.05, onChange: changes.record)
      defer { warmup.stop() }
      try #require(warmup.start())
      try Data().write(to: tasks.appendingPathComponent("warmup.output"))
      try #require(eventually(timeout: 4) { changes.count > 0 })
      warmup.stop()
      try #require(quiet(changes))
      let baseline = openFDCount()
      for _ in 0..<12 {
        let watcher = TaskFileEvents(root: root, latency: 0.05, onChange: {})
        try #require(watcher.start())
        watcher.stop()
        watcher.stop()
      }
      #expect(eventually(timeout: 3) { openFDCount() <= baseline })
      var autoStops: TaskFileEvents? = TaskFileEvents(root: root, latency: 0.05, onChange: {})
      try #require(autoStops?.start() == true)
      weak var released = autoStops
      autoStops = nil
      #expect(eventually(timeout: 3) { released == nil && openFDCount() <= baseline })
    }

    private func makeRoot() throws -> URL {
      let shortPath = URL(fileURLWithPath: TempPaths.shortTmpPath())
      let root = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(
        shortPath.lastPathComponent)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      return root
    }

    private func quiet(_ changes: Changes) -> Bool {
      let previous = changes.count
      return !eventually(timeout: 0.35) { changes.count != previous }
    }
  }
}
