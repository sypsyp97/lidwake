import Darwin
import Foundation
import LidwakeCore
import Testing
import notify
import os

extension LidwakeTests {
    @Suite struct ModeCLITests {
        private enum ModeSnapshot: Equatable {
            case bytes(Data), absent, failed(String)
        }

        private func observeModePosts(
            in dir: URL, _ body: (_ next: (TimeInterval) -> ModeSnapshot?) throws -> Void
        ) throws {
            let posted = DispatchSemaphore(value: 0)
            let snapshots = OSAllocatedUnfairLock(initialState: [ModeSnapshot]())
            let file = CLIProcessTests.modeFile(dir)
            var token: Int32 = -1
            let name = "dev.lidwake.mode:" + dir.standardizedFileURL.path
            let result = notify_register_dispatch(name, &token, .global()) { _ in
                // Read at delivery, before the waiter can observe a later rename.
                let snapshot: ModeSnapshot
                do { snapshot = .bytes(try Data(contentsOf: file)) }
                catch CocoaError.fileReadNoSuchFile { snapshot = .absent }
                catch { snapshot = .failed(String(describing: error)) }
                snapshots.withLock { $0.append(snapshot) }
                posted.signal()
            }
            try #require(result == 0, "Could not register \(name): \(result)")
            defer { #expect(notify_cancel(token) == 0) }
            try body { timeout in
                guard posted.wait(timeout: .now() + timeout) == .success else { return nil }
                return snapshots.withLock { $0.removeFirst() }
            }
        }

        @Test(arguments: [Mode.on, .auto, .off])
        func modeCommandPostsAndPrintsModeAndStoppedAgentNote(mode: Mode) throws {
            let root = try TempPaths.makeDirectory("mode-notify")
            defer { TempPaths.remove(root) }
            let dir = root.appendingPathComponent("first")
            let other = root.appendingPathComponent("second")
            for path in [dir, other] {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            try Data("maybe".utf8).write(to: CLIProcessTests.modeFile(dir))
            let expected: ModeSnapshot = mode == .auto ? .absent : .bytes(Data("\(mode.rawValue)\n".utf8))
            try observeModePosts(in: other) { unrelated in
                try observeModePosts(in: dir) { next in
                    for _ in 0..<2 {
                        let run = try CLIProcessTests.Run([mode.rawValue], stateDir: dir)
                        #expect(next(3) == expected, "Wrong mode at notification for \(mode)")
                        try #require(run.wait(seconds: 3), "Mode command timed out")
                        try #require(run.exitedCleanly, "stderr: \(run.stderr)")
                        let line = StatusReportTests.expectedModeLine(mode)
                        #expect(run.stdout == "\(line)\n\(StatusReportTests.stopped)\n")
                        if mode != .auto {
                            #expect(try Data(contentsOf: CLIProcessTests.modeFile(dir)) == Data("\(mode.rawValue)\n".utf8))
                        }
                        #expect(try RecoveryFiles.names(in: dir) == (mode == .auto ? [] : ["mode"]))
                    }
                }
                #expect(unrelated(0.3) == nil)
            }
        }

        @Test(arguments: ["auto", "on", "off"])
        func immutableModeInWritableDirectoryFailsWithoutPosting(command: String) throws {
            let dir = try TempPaths.makeDirectory("mode-immutable")
            defer { TempPaths.remove(dir) }
            let file = CLIProcessTests.modeFile(dir)
            let original = Data((command == "on" ? "off\n" : "on\n").utf8)
            try original.write(to: file)
            try #require(access(dir.path, W_OK) == 0)
            var before = stat()
            try #require(stat(file.path, &before) == 0)
            try #require(chflags(file.path, before.st_flags | UInt32(UF_IMMUTABLE)) == 0)
            defer { #expect(chflags(file.path, before.st_flags) == 0) }

            try checkFailedWrite(command, in: dir)
            var after = stat()
            try #require(stat(file.path, &after) == 0)
            #expect(after.st_ino == before.st_ino)
            #expect(try Data(contentsOf: file) == original)
        }

        @Test(arguments: ["on", "auto", "off"])
        func failedWriteExitsOneWithoutPosting(command: String) throws {
            let dir = try TempPaths.makeDirectory("mode-denied")
            defer { TempPaths.remove(dir) }
            let file = CLIProcessTests.modeFile(dir)
            let original = Data("invalid\n".utf8)
            try original.write(to: file)
            let permissions = try RecoveryFiles.mode(of: dir)
            try #require(chmod(dir.path, 0o500) == 0)
            defer { #expect(chmod(dir.path, mode_t(permissions)) == 0) }
            try #require(access(dir.path, W_OK) == -1)
            try checkFailedWrite(command, in: dir)
            #expect(try Data(contentsOf: file) == original)
        }

        @Test(arguments: ["on", "off"])
        func renameOverNonemptyDirectoryFailsWithoutPosting(command: String) throws {
            let dir = try TempPaths.makeDirectory("mode-rename")
            defer { TempPaths.remove(dir) }
            let target = CLIProcessTests.modeFile(dir)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: target.appendingPathComponent("marker"))
            try #require(access(dir.path, W_OK) == 0)
            try RecoveryFiles.checkUnchanged(in: target) {
                try checkFailedWrite(command, in: dir)
            }
        }

        private func checkFailedWrite(_ command: String, in dir: URL) throws {
            try observeModePosts(in: dir) { next in
                let run = try CLIProcessTests.runToEnd([command], stateDir: dir)
                #expect(run.process.terminationReason == .exit)
                #expect(run.process.terminationStatus == 1)
                #expect(!run.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                #expect(next(0.3) == nil)
                #expect(try RecoveryFiles.names(in: dir) == ["mode"])
            }
        }

        @Test func statusInEmptyDirectoryIsReadOnlyAndUsesReportOrder() throws {
            let dir = try TempPaths.makeDirectory("empty-status")
            defer { TempPaths.remove(dir) }
            try CLIRecoveryTests.checkStatus(in: dir)
            #expect(try RecoveryFiles.names(in: dir).isEmpty)
        }

        @Test func statusDoesNotCreateAMissingStateDirectoryOrItsParents() throws {
            let parent = try TempPaths.makeDirectory("missing-status")
            defer { TempPaths.remove(parent) }
            let state = parent.appendingPathComponent("absent/nested/state", isDirectory: true)
            try #require(try RecoveryFiles.names(in: parent).isEmpty)
            try CLIRecoveryTests.checkStatus(in: state, watching: parent)
            #expect(try RecoveryFiles.names(in: parent).isEmpty)
        }

        @Test func statusReportsListingFailureAndOmitsKeptLine() throws {
            let dir = try TempPaths.makeDirectory("status-list")
            defer { TempPaths.remove(dir) }
            let name = RecoveryFiles.copyPrefix + "hidden"
            try RecoveryFiles.garbage.write(to: dir.appendingPathComponent(name))
            let permissions = try RecoveryFiles.mode(of: dir)
            try #require(chmod(dir.path, 0o100) == 0)
            defer { #expect(chmod(dir.path, mode_t(permissions)) == 0) }
            try #require(access(dir.path, R_OK) == -1)
            let run = try CLIProcessTests.runToEnd(["status"], stateDir: dir)
            #expect(run.exitedCleanly)
            #expect(run.stderr.contains("lidwake: cannot list kept unreadable journals: "))
            #expect(run.stdout.hasPrefix(StatusReportTests.auto + "\n"))
            #expect(run.stdout.contains("\n  decision: "))
            #expect(!run.stdout.contains("kept unreadable journals:"))
        }

        @Test func legacyForceFileAloneDoesNotForceStatusOrDryRun() throws {
            let dir = try TempPaths.makeDirectory("legacy")
            defer { TempPaths.remove(dir) }
            try Data().write(to: dir.appendingPathComponent("force"))
            try CLIRecoveryTests.checkStatus(in: dir)
            let run = try CLIProcessTests.runToEnd(["run", "--dry-run", "--ticks", "1"], stateDir: dir)
            try #require(run.exitedCleanly, "stderr: \(run.stderr)")
            try checkTick(run, number: 1, mode: .auto)
        }

        private func startOff(in dir: URL, ticks: Int) throws -> CLIProcessTests.Run {
            let off = try CLIProcessTests.runToEnd(["off"], stateDir: dir)
            try #require(off.exitedCleanly, "stderr: \(off.stderr)")
            let run = try CLIProcessTests.Run(
                ["run", "--dry-run", "--ticks", String(ticks), "--interval", "3600"],
                stateDir: dir, liveTicks: true)
            try checkTick(run, number: 1, mode: .off)
            try #require(run.process.isRunning)
            return run
        }

        private func checkTick(_ run: CLIProcessTests.Run, number: Int, mode: Mode) throws {
            let arrived = eventually(timeout: number == 1 ? 8 : 4) {
                run.ticks.count >= number || !run.process.isRunning
            }
            try #require(arrived, "Missing tick \(number): \(run.stdout) \(run.stderr)")
            let ticks = run.ticks
            try #require(ticks.count == number, "\(run.stdout)")
            let tick = try #require(ticks.last)
            #expect(tick.hasPrefix("tick \(number): hold="))
            #expect(tick.contains(" reason="))
            // A manual override never applies to a different mode, whatever the live inputs.
            if mode != .on { #expect(!tick.contains("reason=forced")) }
            if mode != .off { #expect(!tick.contains("reason=off")) }
            if mode == .off { #expect(tick.contains("hold=false")) }
        }

        @Test func modeNotificationsWakeOnlyTheMatchingDryRunBeforeTheHourTimer() throws {
            let first = try TempPaths.makeDirectory("mode-first")
            defer { TempPaths.remove(first) }
            let second = try TempPaths.makeDirectory("mode-second")
            defer { TempPaths.remove(second) }
            let a = try startOff(in: first, ticks: 2)
            let b = try startOff(in: second, ticks: 2)

            let on = try CLIProcessTests.runToEnd(["on"], stateDir: first, timeout: 3)
            try #require(on.exitedCleanly, "stderr: \(on.stderr)")
            try #require(a.wait(seconds: 4), "First notification did not finish the dry run: \(a.stderr)")
            #expect(a.exitedCleanly)
            try checkTick(a, number: 2, mode: .on)
            let disturbed = eventually(timeout: 0.3) { b.ticks.count != 1 || !b.process.isRunning }
            try #require(!disturbed, "Sibling woke up: \(b.stdout)")

            let auto = try CLIProcessTests.runToEnd(["auto"], stateDir: second, timeout: 3)
            try #require(auto.exitedCleanly, "stderr: \(auto.stderr)")
            try #require(b.wait(seconds: 4), "Second notification did not finish the dry run: \(b.stderr)")
            #expect(b.exitedCleanly)
            try checkTick(b, number: 2, mode: .auto)
        }

        @Test func independentDarwinPostsEachRunExactlyOneTickUntilTheLimit() throws {
            let dir = try TempPaths.makeDirectory("mode-repeat")
            defer { TempPaths.remove(dir) }
            let dry = dir.appendingPathComponent("dry-run")
            let child = try SleepingChild()
            defer { child.stop() }
            try JournalStore(directory: dry).save(Journal(pending: child.identity))
            let run = try startOff(in: dir, ticks: 3)
            try #require(child.process.isRunning)
            try #require(try RecoveryFiles.readJournal(in: dry).pending == child.identity)
            child.stop()
            let name = "dev.lidwake.mode:" + dir.standardizedFileURL.path
            for (index, mode) in [(2, Mode.on), (3, .off)] {
                try Data("\(mode.rawValue)\n".utf8).write(to: CLIProcessTests.modeFile(dir), options: .atomic)
                try #require(run.process.isRunning && run.ticks.count == index - 1)
                try #require(notify_post(name) == 0)
                try checkTick(run, number: index, mode: mode)
                if index == 2 {
                    // Shutdown can also clear a dead child. Inspect the journal before the final post.
                    #expect(try RecoveryFiles.readJournal(in: dry).pending == nil)
                }
            }
            try #require(run.wait(seconds: 4), "Did not exit at the tick limit: \(run.stderr)")
            #expect(run.exitedCleanly)
            #expect(run.ticks.count == 3)
        }
    }
}
