import Darwin
import Foundation
import os

private let log = Logger(subsystem: "dev.lidwake", category: "mode")

public enum ModeReading: Equatable, Sendable {
  /// The file is missing (the default `auto`) or holds a valid mode.
  case set(Mode)
  /// The file exists but cannot be read or holds no valid mode; the text says why.
  case invalid(String)

  /// An invalid file counts as `auto`, the default. `status` shows it, so it is never silent.
  public var effective: Mode {
    switch self {
    case .set(let mode): mode
    case .invalid: .auto
    }
  }
}

/// A failed `on`, `auto` or `off`; the CLI prints it as `lidwake: <description>`.
struct ModeWriteError: Error, CustomStringConvertible {
  let path: String
  let reason: String

  var description: String { "cannot change \(path): \(reason)" }
}

/// `<directory>/mode`: `on` or `off`, or no file for `auto`.
public struct ModeFile: Sendable {
  private static let temporaryPrefix = "mode.tmp-"
  /// How much of an invalid content `read` quotes.
  private static let quotedCharacters = 40

  public let url: URL

  public init(directory: URL) {
    url = directory.appendingPathComponent("mode")
  }

  /// Never throws and never creates or changes a file.
  public func read() -> ModeReading {
    let data: Data
    switch readBytes() {
    case .success(nil): return .set(.auto)
    case .success(let bytes?): data = bytes
    case .failure(let error):
      return .invalid("cannot read \(url.path): \(Self.reason(error))")
    }
    let content = String(decoding: data, as: UTF8.self)
    if let mode = Mode(rawValue: content.trimmingCharacters(in: .whitespacesAndNewlines)) {
      return .set(mode)
    }
    let quoted = String(content.prefix(Self.quotedCharacters)).debugDescription
    return .invalid("content \(quoted) is not on, auto or off")
  }

  /// `auto` removes the file. `on` and `off` replace its content atomically.
  /// Throws `ModeWriteError`, which names the file and the reason in plain words.
  public func write(_ mode: Mode) throws {
    do {
      switch mode {
      case .auto:
        guard unlink(url.path) == 0 || errno == ENOENT else { throw POSIXError.current() }
      case .on, .off:
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700])
        try replaceFile(
          url, temporaryPrefix: Self.temporaryPrefix, with: Data("\(mode.rawValue)\n".utf8))
      }
    } catch {
      throw ModeWriteError(path: url.path, reason: Self.reason(error))
    }
  }

  /// The POSIX message (`strerror`) of `error` or of the POSIX error under a Cocoa error,
  /// so the text never shows an `Error Domain=` dump.
  private static func reason(_ error: Error) -> String {
    var cause = error as NSError
    if cause.domain != NSPOSIXErrorDomain,
      let underlying = cause.userInfo[NSUnderlyingErrorKey] as? NSError
    {
      cause = underlying
    }
    guard cause.domain == NSPOSIXErrorDomain else { return cause.localizedDescription }
    return String(cString: strerror(Int32(cause.code)))
  }

  /// One Darwin notification name per state directory, so an instance with its own
  /// `LIDWAKE_STATE_DIR` never wakes another one.
  public static func notificationName(directory: URL) -> String {
    "dev.lidwake.mode:" + directory.standardizedFileURL.path
  }

  /// The whole file, nil when it does not exist.
  private func readBytes() -> Result<Data?, POSIXError> {
    let fd = open(url.path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else {
      return errno == ENOENT ? .success(nil) : .failure(POSIXError.current())
    }
    defer { close(fd) }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 512)
    while true {
      let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
      if count > 0 {
        data.append(contentsOf: buffer[..<count])
      } else if count == 0 {
        return .success(data)
      } else if errno != EINTR {
        return .failure(POSIXError.current())
      }
    }
  }
}

public enum AgentProbe {
  /// True while a `run` or `restore` holds `<stateDir>/lock`. Never creates a file.
  public static func isRunning(stateDir: URL) -> Bool {
    let path = stateDir.appendingPathComponent("lock").path
    let fd = open(path, O_RDONLY | O_CLOEXEC)
    guard fd >= 0 else {
      if errno != ENOENT {
        log.error(
          "cannot open \(path, privacy: .public): \(POSIXError.current(), privacy: .public)")
      }
      return false
    }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else {
      if errno == EWOULDBLOCK { return true }
      log.error("cannot probe \(path, privacy: .public): \(POSIXError.current(), privacy: .public)")
      return false
    }
    flock(fd, LOCK_UN)
    return false
  }
}
