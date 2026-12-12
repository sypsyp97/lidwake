import Darwin
import Foundation
import LidwakeCore
import Testing
import os

extension LidwakeTests {
    @Suite struct ModeFileTests {
        @Test func missingModeDefaultsToAutoWithoutCreatingAnything() throws {
            let dir = try TempPaths.makeDirectory("mode-missing")
            defer { TempPaths.remove(dir) }
            let missing = dir.appendingPathComponent("absent", isDirectory: true)
            try RecoveryFiles.checkUnchanged(in: dir) {
                for base in [dir, missing] {
                    let file = ModeFile(directory: base)
                    #expect(file.url.path == base.appendingPathComponent("mode").path)
                    let reading = file.read()
                    #expect(reading == .set(.auto))
                    #expect(reading.effective == .auto)
                }
            }
            try ModeFile(directory: missing).write(.auto)
            #expect(!FileManager.default.fileExists(atPath: missing.appendingPathComponent("mode").path))
        }

        @Test(arguments: [("on", Mode.on), ("auto", .auto), ("off", .off)])
        func readsExactLowercaseModesWithOptionalPadding(text: String, mode: Mode) throws {
            let dir = try TempPaths.makeDirectory("mode-valid")
            defer { TempPaths.remove(dir) }
            let file = ModeFile(directory: dir)
            #expect(mode.rawValue == text)
            for value in [text, " \t\r\n\(text) \n\t"] {
                try Data(value.utf8).write(to: dir.appendingPathComponent("mode"))
                try RecoveryFiles.checkUnchanged(in: dir) {
                    let reading = file.read()
                    #expect(reading == .set(mode))
                    #expect(reading.effective == mode)
                }
            }
        }

        @Test(arguments: [
            "", "ON", "maybe", "o ff", "on\noff",
            String(repeating: "X", count: 40) + "◆" + String(repeating: "◇", count: 120),
        ])
        func invalidTextIsReportedWithoutQuotingPastCharacterForty(text: String) throws {
            let dir = try TempPaths.makeDirectory("mode-invalid")
            defer { TempPaths.remove(dir) }
            try Data(text.utf8).write(to: dir.appendingPathComponent("mode"))
            try RecoveryFiles.checkUnchanged(in: dir) {
                let reading = ModeFile(directory: dir).read()
                #expect(reading.effective == .auto)
                guard case .invalid(let why) = reading else {
                    Issue.record("Expected an invalid reading for \(text.debugDescription), got \(reading)")
                    return
                }
                #expect(!why.isEmpty)
                if text.count > 40 {
                    #expect(why.contains("X"))
                    #expect(!why.contains("◆"))
                    #expect(!why.contains("◇"))
                } else if !text.isEmpty && !text.contains("\n") {
                    #expect(why.contains(text))
                }
            }
        }

        @Test func deniedReadReportsAnInvalidModeAndPreservesTheFile() throws {
            let dir = try TempPaths.makeDirectory("mode-read-denied")
            defer { TempPaths.remove(dir) }
            let url = dir.appendingPathComponent("mode")
            try Data("on\n".utf8).write(to: url)
            let permissions = try RecoveryFiles.mode(of: url)
            try RecoveryFiles.checkUnchanged(in: dir) {
                try #require(chmod(url.path, 0) == 0)
                defer { #expect(chmod(url.path, mode_t(permissions)) == 0) }
                let result = access(url.path, R_OK)
                let code = errno
                try #require(result == -1 && code == EACCES)
                let reading = ModeFile(directory: dir).read()
                #expect(reading.effective == .auto)
                guard case .invalid(let why) = reading else {
                    Issue.record("Expected a read error for a protected file, got \(reading)")
                    return
                }
                #expect(!why.isEmpty)
            }
        }

        @Test func directoryIsAReadErrorAndFailedReplacementCleansUp() throws {
            let dir = try TempPaths.makeDirectory("mode-directory")
            defer { TempPaths.remove(dir) }
            let target = dir.appendingPathComponent("mode", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let marker = target.appendingPathComponent("marker")
            try Data("keep".utf8).write(to: marker)
            let file = ModeFile(directory: dir)
            let reading = file.read()
            #expect(reading.effective == .auto)
            if case .invalid(let error) = reading {
                #expect(!error.isEmpty)
            } else {
                Issue.record("Expected a read error for a directory, got \(reading)")
            }
            for mode in [Mode.on, .off] {
                #expect(throws: (any Error).self) { try file.write(mode) }
                #expect(try RecoveryFiles.names(in: dir) == ["mode"])
                #expect(try Data(contentsOf: marker) == Data("keep".utf8))
            }
        }

        @Test func manualModesCreateMissingParentsAndReplaceTheOldInode() throws {
            let root = try TempPaths.makeDirectory("mode-create")
            defer { TempPaths.remove(root) }
            for initial in [Mode.on, .off] {
                let dir = root.appendingPathComponent("\(initial.rawValue)/state", isDirectory: true)
                let file = ModeFile(directory: dir)
                try file.write(initial)
                let old = try FileHandle(forReadingFrom: file.url)
                defer { try? old.close() }
                let replacement: Mode = initial == .on ? .off : .on
                try file.write(replacement)
                #expect(try old.readToEnd() == Data("\(initial.rawValue)\n".utf8))
                #expect(try Data(contentsOf: file.url) == Data("\(replacement.rawValue)\n".utf8))
                #expect(try RecoveryFiles.names(in: dir) == ["mode"])
            }
        }

        @Test(arguments: [
            ("auto\n", Mode.auto, [:]),
            (" \ton \n", .on, ["mode": Data("on\n".utf8)]),
            ("\toff \r\n", .off, ["mode": Data("off\n".utf8)]),
        ] as [(String, Mode, [String: Data])])
        func writingTheCurrentModeNormalizesTheFile(text: String, mode: Mode, expected: [String: Data]) throws {
            let dir = try TempPaths.makeDirectory("mode-normalize")
            defer { TempPaths.remove(dir) }
            try Data(text.utf8).write(to: dir.appendingPathComponent("mode"))
            let file = ModeFile(directory: dir)
            try #require(file.read() == .set(mode))
            try file.write(mode)
            #expect(try RecoveryFiles.image(of: dir).mapValues(\.bytes) == expected)
        }

        @Test func repeatedWritesAndEveryPrecedingModeGiveTheSameFinalState() throws {
            #expect(Mode.allCases.map(\.rawValue).sorted() == ["auto", "off", "on"])
            let dir = try TempPaths.makeDirectory("mode-sequences")
            defer { TempPaths.remove(dir) }
            let file = ModeFile(directory: dir)

            func writeAndCheck(_ mode: Mode) throws -> [String: Data] {
                try file.write(mode)
                #expect(file.read() == .set(mode))
                let fresh = ModeFile(directory: dir).read()
                #expect(fresh == .set(mode))
                #expect(fresh.effective == mode)
                let image = try RecoveryFiles.image(of: dir).mapValues(\.bytes)
                let expected = mode == .auto ? [:] : ["mode": Data("\(mode.rawValue)\n".utf8)]
                #expect(image == expected)
                return image
            }

            for last in [Mode.auto, .on, .off] {
                try file.write(.auto)
                let once = try writeAndCheck(last)
                #expect(try writeAndCheck(last) == once)
                for first in [Mode.on, .off, .auto] where first != last {
                    _ = try writeAndCheck(first)
                    #expect(try writeAndCheck(last) == once, "\(first) followed by \(last)")
                }
            }
        }

        @Test func concurrentReadersSeeOnlyCompleteOnOrOffValues() throws {
            let dir = try TempPaths.makeDirectory("mode-atomic")
            defer { TempPaths.remove(dir) }
            let writer = ModeFile(directory: dir)
            let path = dir.appendingPathComponent("mode")
            try writer.write(.on)
            let queue = DispatchQueue(label: "lidwake.tests.mode-reader")
            let samples = OSAllocatedUnfairLock(initialState: [Data?]())
            // Start a read batch beside every replacement. Drain it before starting the next pair.
            for index in 0..<256 {
                defer { queue.sync {} }
                queue.async {
                    // Keep failed opens as nil so a missing file cannot pass as a complete write.
                    let batch = (0..<4).map { _ in try? Data(contentsOf: path) }
                    samples.withLock { $0.append(contentsOf: batch) }
                }
                try writer.write(index.isMultiple(of: 2) ? .off : .on)
            }
            let readings = samples.withLock { $0 }
            #expect(readings.count == 256 * 4)
            let on = Data("on\n".utf8)
            let off = Data("off\n".utf8)
            let unexpected = readings.filter { $0 != on && $0 != off }
            #expect(unexpected.isEmpty, "Unexpected readings: \(unexpected.prefix(5))")
            #expect(try RecoveryFiles.names(in: dir) == ["mode"])
        }

        @Test func notificationNamesUseTheStandardizedStateDirectory() throws {
            let dir = try TempPaths.makeDirectory("mode-name")
            defer { TempPaths.remove(dir) }
            let first = dir.appendingPathComponent("one", isDirectory: true)
            let alias = dir.appendingPathComponent("two/../one", isDirectory: true)
            let other = dir.appendingPathComponent("two", isDirectory: true)
            let name = ModeFile.notificationName(directory: first)
            #expect(name == "dev.lidwake.mode:" + first.standardizedFileURL.path)
            #expect(ModeFile.notificationName(directory: alias) == "dev.lidwake.mode:" + alias.standardizedFileURL.path)
            #expect(ModeFile.notificationName(directory: other) != name)
        }
    }

    @Suite struct AgentProbeTests {
        @Test func missingLockAndMissingParentStayMissing() throws {
            let dir = try TempPaths.makeDirectory("probe-missing")
            defer { TempPaths.remove(dir) }
            try RecoveryFiles.checkUnchanged(in: dir) {
                #expect(!AgentProbe.isRunning(stateDir: dir))
                #expect(!AgentProbe.isRunning(stateDir: dir.appendingPathComponent("absent")))
            }
        }

        @Test func unreadableLockIsNotARunningAgentAndStaysIntact() throws {
            let dir = try TempPaths.makeDirectory("probe-denied")
            defer { TempPaths.remove(dir) }
            let url = CLIProcessTests.lockFile(dir)
            try Data("keep".utf8).write(to: url)
            let permissions = try RecoveryFiles.mode(of: url)
            try RecoveryFiles.checkUnchanged(in: dir) {
                try #require(chmod(url.path, 0) == 0)
                defer { #expect(chmod(url.path, mode_t(permissions)) == 0) }
                let fd = open(url.path, O_RDONLY | O_CLOEXEC)
                let code = errno
                if fd >= 0 { close(fd) }
                try #require(fd == -1 && code == EACCES, "The fixture must deny read access")
                let before = openFDCount()
                for _ in 0..<32 { #expect(!AgentProbe.isRunning(stateDir: dir)) }
                #expect(openFDCount() == before)
                #expect(try RecoveryFiles.mode(of: url) == 0)
            }
        }

        @Test func probeDistinguishesExclusiveFromSharedAndUnlockedWithoutDisturbingTheHolder() throws {
            let dir = try TempPaths.makeDirectory("probe-lock")
            defer { TempPaths.remove(dir) }
            let url = CLIProcessTests.lockFile(dir)
            let holder = try CLIProcessTests.HeldLock(url)
            defer { holder.release() }
            try #require(chmod(url.path, 0o400) == 0)
            let fd = open(url.path, O_RDONLY | O_CLOEXEC)
            try #require(fd >= 0)
            defer { close(fd) }
            let heldCount = openFDCount()
            for _ in 0..<32 { #expect(AgentProbe.isRunning(stateDir: dir)) }
            #expect(openFDCount() == heldCount)
            let result = flock(fd, LOCK_SH | LOCK_NB)
            let code = errno
            try #require(result == -1 && code == EWOULDBLOCK)
            holder.release()
            try #require(flock(fd, LOCK_SH | LOCK_NB) == 0)
            #expect(!AgentProbe.isRunning(stateDir: dir))
            try #require(flock(fd, LOCK_UN) == 0)
            let freeCount = openFDCount()
            for _ in 0..<32 { #expect(!AgentProbe.isRunning(stateDir: dir)) }
            #expect(openFDCount() == freeCount)
            #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
            #expect(try RecoveryFiles.names(in: dir) == ["lock"])
        }
    }
}
