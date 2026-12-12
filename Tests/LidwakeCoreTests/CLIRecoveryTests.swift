import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
    @Suite struct CLIRecoveryTests {
        static func checkStatus(
            in dir: URL, mode: ModeReading = .set(.auto), lastActivity: String = "none",
            journal: String = "owned=false lastActive=none pending=none", watching parent: URL? = nil
        ) throws {
            try RecoveryFiles.checkUnchanged(in: parent ?? dir) {
                let run = try CLIProcessTests.runToEnd(["status"], stateDir: dir)
                try #require(run.exitedCleanly, "stderr: \(run.stderr)")
                let lines = run.stdout.components(separatedBy: "\n")
                let first = try #require(lines.first)
                switch mode {
                case .set(let value):
                    #expect(first == StatusReportTests.expectedModeLine(value))
                case .invalid(let text):
                    #expect(first.hasPrefix("mode: auto — the mode file is invalid ("))
                    #expect(first.contains(text))
                    #expect(first.hasSuffix("); run 'lidwake on', 'lidwake auto' or 'lidwake off' to replace it"))
                }

                // The home and state directory fix these fields independently of the live inputs.
                let prefixes = [
                    "mode:", "agent:", "note: the agent", "signals", "  herdr agents:",
                    "  last activity:", "internal:", "  journal:", "  kept unreadable journals:",
                ]
                let fields = lines.dropFirst().filter { line in
                    line.isEmpty || prefixes.contains(where: line.hasPrefix)
                }
                #expect(fields == [
                    "agent: not running", StatusReportTests.stopped,
                    "", "signals (auto mode uses these):", "  herdr agents: unreachable",
                    "  last activity: \(lastActivity)", "", "internal:", "  journal: \(journal)", "",
                ])
            }
        }

        @Test func statusReportsUnreadableAndLeavesAllFilesAlone() throws {
            let dir = try TempPaths.makeDirectory("status-corrupt")
            defer { TempPaths.remove(dir) }
            try RecoveryFiles.garbage.write(to: dir.appendingPathComponent(RecoveryFiles.journal))
            try Data("partial".utf8).write(to: dir.appendingPathComponent("journal.json.tmp-x"))
            try Self.checkStatus(
                in: dir, lastActivity: "unknown (journal unreadable)",
                journal: "unreadable (the next run or restore keeps a copy and treats SleepDisabled as owned)")
        }

        @Test(arguments: [false, true])
        func statusDisplaysMissingOrValidJournal(present: Bool) throws {
            let dir = try TempPaths.makeDirectory("status-journal")
            defer { TempPaths.remove(dir) }
            try Data("partial".utf8).write(to: dir.appendingPathComponent("journal.json.tmp-x"))
            guard present else {
                try Self.checkStatus(in: dir)
                return
            }
            let time = Date(timeIntervalSinceReferenceDate: 0)
            let child = ProcessIdentity(pid: 1234, startTime: 9876)
            let saved = Journal(owned: true, lastActive: time, pending: child)
            try JournalStore(directory: dir).save(saved)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let date = formatter.string(from: time)
            try Self.checkStatus(
                in: dir, lastActivity: date, journal: "owned=true lastActive=\(date) pending=pid 1234")
        }

        @Test func dryRunRecoversEvidenceAndRemovesInterruptedSave() throws {
            let dir = try TempPaths.makeDirectory("dry-corrupt")
            defer { TempPaths.remove(dir) }
            let dry = dir.appendingPathComponent("dry-run", isDirectory: true)
            try FileManager.default.createDirectory(at: dry, withIntermediateDirectories: false)
            try RecoveryFiles.garbage.write(to: dry.appendingPathComponent(RecoveryFiles.journal))
            try Data("partial".utf8).write(to: dry.appendingPathComponent("journal.json.tmp-x"))
            let run = try CLIProcessTests.runToEnd(["run", "--dry-run", "--ticks", "1", "--interval", "0.05"], stateDir: dir)
            #expect(run.exitedCleanly, "stderr: \(run.stderr)")
            let files = try RecoveryFiles.image(of: dry)
            #expect(files["journal.json.tmp-x"] == nil)
            let copies = files.filter { $0.key.hasPrefix(RecoveryFiles.copyPrefix) }
            #expect(copies.count == 1)
            #expect(copies.first?.value.bytes == RecoveryFiles.garbage)
            _ = try RecoveryFiles.readJournal(in: dry)
            #expect(try RecoveryFiles.names(in: dir) == ["dry-run"])
        }

        @Test func modeCommandsLeaveUnreadableJournalAndTemporaryFileAlone() throws {
            let dir = try TempPaths.makeDirectory("mode-corrupt")
            defer { TempPaths.remove(dir) }
            try RecoveryFiles.garbage.write(to: dir.appendingPathComponent(RecoveryFiles.journal))
            try Data("partial".utf8).write(to: dir.appendingPathComponent("journal.json.tmp-x"))
            let before = try RecoveryFiles.image(of: dir)
            for name in ["on", "off", "auto"] {
                let run = try CLIProcessTests.runToEnd([name], stateDir: dir)
                #expect(run.exitedCleanly, "stderr: \(run.stderr)")
                var image = try RecoveryFiles.image(of: dir)
                let bytes = image.removeValue(forKey: "mode")?.bytes
                #expect(bytes == (name == "auto" ? nil : Data("\(name)\n".utf8)))
                #expect(image == before)
            }
        }

        @Test func restoreCleansStaleTemporaryFileForValidUnownedJournal() throws {
            let dir = try TempPaths.makeDirectory("restore-stale")
            defer { TempPaths.remove(dir) }
            try Data(#"{"owned":false}"#.utf8).write(to: dir.appendingPathComponent(RecoveryFiles.journal))
            try Data("partial".utf8).write(to: dir.appendingPathComponent("journal.json.tmp-x"))
            try #require(try RecoveryFiles.readJournal(in: dir) == Journal())
            let run = try CLIProcessTests.runToEnd(["restore"], stateDir: dir)
            #expect(run.exitedCleanly, "stderr: \(run.stderr)")
            #expect(try RecoveryFiles.names(in: dir) == [RecoveryFiles.journal, "lock"])
            #expect(try RecoveryFiles.readJournal(in: dir) == Journal())
        }

        @Test(arguments: ["run", "restore"])
        func lockContentionPreservesInterruptedSave(command: String) throws {
            let dir = try TempPaths.makeDirectory("locked-cleanup")
            defer { TempPaths.remove(dir) }
            let target = command == "run" ? dir.appendingPathComponent("dry-run", isDirectory: true) : dir
            let lock = try CLIProcessTests.HeldLock(CLIProcessTests.lockFile(target))
            defer { lock.release() }
            try Data(#"{"owned":false}"#.utf8).write(to: target.appendingPathComponent(RecoveryFiles.journal))
            try #require(try RecoveryFiles.readJournal(in: target) == Journal())
            try Data("partial".utf8).write(to: target.appendingPathComponent("journal.json.tmp-x"))
            let args = command == "run" ? ["run", "--dry-run", "--ticks", "1", "--interval", "0.05"] : ["restore"]
            try RecoveryFiles.checkUnchanged(in: target) {
                let locked = try CLIProcessTests.runToEnd(args, stateDir: dir)
                CLIProcessTests.expectLockedOut(locked, command)
            }
        }
    }
}
