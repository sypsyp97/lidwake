import Darwin
import Foundation
import LidwakeCore
import Testing

extension LidwakeTests {
    @Suite struct HiddenStateTests {
        @Test func deniedDirectorySearchPreservesOwnedJournal() throws {
            try #require(geteuid() != 0)
            let dir = try TempPaths.makeDirectory("journal-search")
            defer { TempPaths.remove(dir) }
            let lock = try CLIProcessTests.HeldLock(CLIProcessTests.lockFile(dir))
            defer { lock.release() }
            let store = JournalStore(directory: dir)
            let file = dir.appendingPathComponent(RecoveryFiles.journal)
            let original = Data(#"{"owned":true}"#.utf8)
            try original.write(to: file)
            let mode = try RecoveryFiles.mode(of: dir)

            do {
                try #require(chmod(dir.path, 0o600) == 0)
                defer { #expect(chmod(dir.path, mode_t(mode)) == 0) }
                let result = access(file.path, F_OK)
                let lookupError = errno
                try #require(result == -1 && lookupError == EACCES)
                #expect(store.inspect() == JournalState.unreadable)
                #expect(store.load() == Journal(owned: true))
            }
            #expect(try Data(contentsOf: file) == original)
        }

        @Test func cleanupPreservesNestedTemporaryFile() throws {
            let dir = try TempPaths.makeDirectory("nested-temp")
            defer { TempPaths.remove(dir) }
            let lock = try CLIProcessTests.HeldLock(CLIProcessTests.lockFile(dir))
            defer { lock.release() }
            let sub = dir.appendingPathComponent("sub", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: false)
            let nested = sub.appendingPathComponent("journal.json.tmp-nested")
            let original = Data("nested contents".utf8)
            try original.write(to: nested)
            try Data("interrupted save".utf8).write(to: dir.appendingPathComponent("journal.json.tmp-top"))

            JournalStore(directory: dir).removeStaleTemporaryFiles()

            #expect(try RecoveryFiles.names(in: dir) == ["lock", "sub"])
            #expect(try Data(contentsOf: nested) == original)
        }

        @Test(arguments: [Mode.on, .auto, .off])
        func statusReportsModeFileOrDefault(mode: Mode) throws {
            let dir = try TempPaths.makeDirectory("status-mode")
            defer { TempPaths.remove(dir) }
            if mode != .auto { try Data(" \t\(mode.rawValue)\n".utf8).write(to: dir.appendingPathComponent("mode")) }
            try CLIRecoveryTests.checkStatus(in: dir, mode: .set(mode))
        }

        @Test func freshStatusProcessSeesEachChangeAndAnInvalidFile() throws {
            let dir = try TempPaths.makeDirectory("mode-restart")
            defer { TempPaths.remove(dir) }
            let file = dir.appendingPathComponent("mode")
            try Data("maybe".utf8).write(to: file)
            try CLIRecoveryTests.checkStatus(in: dir, mode: .invalid("maybe"))
            for mode in [Mode.on, .off, .auto] {
                let write = try CLIProcessTests.runToEnd([mode.rawValue], stateDir: dir)
                try #require(write.exitedCleanly, "stderr: \(write.stderr)")
                try CLIRecoveryTests.checkStatus(in: dir, mode: .set(mode))
            }
        }
    }
}
