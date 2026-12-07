import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
  @Suite struct TaskHolderTests {
    /// The child opens exactly fd 3, then closes and reuses it on command while keeping the same PID.
    private final class HolderChild {
      let process = Process()
      private let commands = Pipe()
      private let markers: URL

      init(task: URL, other: URL, markers: URL) throws {
        self.markers = markers
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
          "-e", "-c",
          """
          exec 3< "$1"
          : > "$3/open"
          IFS= read -r command
          exec 3<&-
          : > "$3/closed"
          IFS= read -r command
          exec 3< "$2"
          : > "$3/reused"
          IFS= read -r command
          """, "holder-child", task.path, other.path, markers.path,
        ]
        process.standardInput = commands
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
      }

      func advance() throws {
        try commands.fileHandleForWriting.write(contentsOf: Data("next\n".utf8))
      }

      func reached(_ phase: String) -> Bool {
        eventually(timeout: 3) {
          FileManager.default.fileExists(atPath: markers.appendingPathComponent(phase).path)
        }
      }

      func stop() {
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
      }
    }

    @Test func findsRealChildPIDStartTimeAndFDAndRejectsSamePIDWithAnotherStartTime() throws {
      let temp = try TempPaths.makeDirectory("holder")
      defer { TempPaths.remove(temp) }
      let root = temp.appendingPathComponent("root")
      let scanner: any HolderScanner = TaskFileScanner(root: root)
      #expect(scanner.findHolder() == nil)
      let child = try makeChild(
        root: root, other: temp.appendingPathComponent("other"), markers: temp)
      defer { child.stop() }
      try #require(child.reached("open"))

      let pid = child.process.processIdentifier
      let startTime = try #require(sysctlProcessStartTime(pid))
      let identity = TaskHolder(pid: pid, startTime: startTime, fd: 3)
      #expect(scanner.findHolder() == identity)
      #expect(scanner.holds(identity))
      #expect(TaskFileScanner(root: root).hasOpenTaskOutput())
      #expect(!scanner.holds(TaskHolder(pid: pid, startTime: startTime + 1, fd: 3)))
      #expect(!scanner.holds(TaskHolder(pid: pid, startTime: startTime, fd: 2)))
    }

    @Test func rejectsClosedReusedAndDeadHoldersAndDoesNotMatchRootPrefixes() throws {
      let temp = try TempPaths.makeDirectory("holder-lifecycle")
      defer { TempPaths.remove(temp) }
      let root = temp.appendingPathComponent("root")
      let other = temp.appendingPathComponent("root-sibling/x/tasks/a.output")
      let scanner = TaskFileScanner(root: root)
      let child = try makeChild(root: root, other: other, markers: temp)
      defer { child.stop() }
      try #require(child.reached("open"))
      let holder = try #require(scanner.findHolder())
      try #require(holder.pid == child.process.processIdentifier)
      #expect(scanner.holds(holder))

      try child.advance()
      try #require(child.reached("closed"))
      #expect(child.process.isRunning)
      #expect(!scanner.holds(holder))
      #expect(scanner.findHolder() == nil)
      #expect(!scanner.hasOpenTaskOutput())

      try child.advance()
      try #require(child.reached("reused"))
      let sibling = TaskFileScanner(root: temp.appendingPathComponent("root-sibling"))
      #expect(sibling.findHolder() == holder)
      #expect(!scanner.holds(holder))
      #expect(scanner.findHolder() == nil)
      #expect(!scanner.hasOpenTaskOutput())

      child.stop()
      #expect(!child.process.isRunning)
      #expect(!sibling.holds(holder))
      #expect(sibling.findHolder() == nil)
    }

    @Test func resolvesTmpAliasAndRecreatedRootOnEachHolderLookup() throws {
      let root = URL(fileURLWithPath: TempPaths.shortTmpPath())
      defer { TempPaths.remove(root) }
      let temp = try TempPaths.makeDirectory("holder-recreate")
      defer { TempPaths.remove(temp) }
      let scanner = TaskFileScanner(root: root)
      #expect(scanner.findHolder() == nil)
      for run in 0..<2 {
        let markers = temp.appendingPathComponent(String(run))
        try FileManager.default.createDirectory(at: markers, withIntermediateDirectories: false)
        let child = try makeChild(
          root: root, other: temp.appendingPathComponent("other"), markers: markers)
        defer { child.stop() }
        try #require(child.reached("open"))
        let holder = try #require(scanner.findHolder())
        #expect(holder.pid == child.process.processIdentifier)
        #expect(scanner.holds(holder))
        child.stop()
        try FileManager.default.removeItem(at: root)
        #expect(!scanner.holds(holder))
        #expect(scanner.findHolder() == nil)
      }
    }

    @Test func bothLookupsFollowARepointedRootSymlink() throws {
      let temp = try TempPaths.makeDirectory("holder-symlink")
      defer { TempPaths.remove(temp) }
      let firstRoot = temp.appendingPathComponent("first")
      let secondRoot = temp.appendingPathComponent("second")
      let other = temp.appendingPathComponent("other")
      let firstChild = try makeChild(root: firstRoot, other: other, markers: firstRoot)
      defer { firstChild.stop() }
      let secondChild = try makeChild(root: secondRoot, other: other, markers: secondRoot)
      defer { secondChild.stop() }
      try #require(firstChild.reached("open"))
      try #require(secondChild.reached("open"))

      let files = FileManager.default
      let alias = temp.appendingPathComponent("alias")
      try files.createSymbolicLink(at: alias, withDestinationURL: firstRoot)
      let scanner = TaskFileScanner(root: alias)
      let first = try #require(scanner.findHolder())
      try #require(first.pid == firstChild.process.processIdentifier)
      #expect(scanner.holds(first))

      try files.removeItem(at: alias)
      try files.createSymbolicLink(at: alias, withDestinationURL: secondRoot)
      #expect(!scanner.holds(first))
      let second = try #require(scanner.findHolder())
      try #require(second.pid == secondChild.process.processIdentifier)
      #expect(scanner.holds(second))

      try files.removeItem(at: alias)
      try files.createSymbolicLink(at: alias, withDestinationURL: firstRoot)
      #expect(scanner.findHolder() == first)
      #expect(scanner.holds(first))
      #expect(!scanner.holds(second))
    }

    private func makeChild(root: URL, other: URL, markers: URL) throws -> HolderChild {
      let task = root.appendingPathComponent("x/tasks/a.output")
      for file in [task, other] {
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: file)
      }
      return try HolderChild(task: task, other: other, markers: markers)
    }
  }
}
