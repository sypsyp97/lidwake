# lidwake — specification

Keep a MacBook awake with the lid closed while Claude Code work is active; restore normal sleep afterwards.
Swift 6 package, macOS 14+, native APIs only (Foundation, Darwin/libproc, IOKit, os.Logger). No third-party dependencies.
Library target `LidwakeCore` holds all logic (public API below). Executable `lidwake` is a thin CLI over it.
Tests use Swift Testing (`import Testing`) in `Tests/LidwakeCoreTests`. `Package.swift` is fixed; do not edit it.

Background (prior art read before design: jtc268/clamshell, pehqge/coffee, TurboKach/LidAwake, kafeifei/LidAwake, richardlinq/lidawake):
- Only `pmset -a disablesleep 1|0` (root) keeps a Mac awake with the lid closed. Power assertions alone do not.
- `SleepDisabled` is readable without root from the IORegistry entry `IOPMrootDomain`, property `"SleepDisabled"`.
- herdr socket `~/.config/herdr/herdr.sock`: newline-delimited JSON; request `{"id":"s1","method":"session.snapshot","params":{}}\n`; the server answers one line and closes the connection (no reuse possible).
  Response shape: `{"id":"s1","result":{"snapshot":{"agents":[{"pane_id":"w49:p1","agent":"claude","agent_status":"working", ...}, ...], ...}}}`. Status values: idle, working, blocked, done, unknown.
- herdr ≥ 0.9.5 also offers `events.subscribe` (verified 2026-12-07 against herdr 0.9.5): request `{"id":..,"method":"events.subscribe","params":{"subscriptions":[{"type":..}, ...]}}\n`; the server answers `{"id":..,"result":{"type":"subscription_started"}}\n` and then keeps the connection open and writes one JSON line per event: `{"event":"<type>","data":{...}}`. A second request on the same connection makes the server close it. `pane.agent_status_changed` needs a `pane_id` per subscription (`{"type":"pane.agent_status_changed","pane_id":"w6P:p1"}`); its data holds `pane_id` and `agent_status`. `pane.created`, `pane.closed`, `pane.exited`, `pane.agent_detected` take no parameter. Snapshot `result.snapshot.panes` is a list of objects with `pane_id`.
- Claude Code background tasks keep their output file open while they run: `/private/tmp/claude-<uid>/<project>/<session>/tasks/<id>.output`. Claude Code creates a new output file for every task (its shell writes to it on fds 1 and 2).
- FSEvents (`kFSEventStreamCreateFlagFileEvents`, `UseCFTypes`, `WatchRoot`) on a root under `/private/tmp` reports file creation and writes below it, works for a root that does not exist yet, and reports `RootChanged` when the root is deleted or created. Opening a file without writing it produces no event. A write is reported when the writing fd is closed (verified 2026-12-07: no event while the fd stays open, one event after close); creation is reported at once.

Revision 6 (2026-12-07): 100× lower CPU per tick. The task scan becomes event-gated (§4b), herdr is followed through a subscription (§3b), inputs are evaluated lazily (§8b), and an active tick may skip a save that changes only lastActive (§8, heartbeat).

Revision 7 (2026-12-12): three modes and a readable `status`. The force file is replaced by a mode file with three values: `on` (always awake), `auto` (awake while work is active, the default), `off` (never awake) (§9b). A mode change reaches a running agent at once through a Darwin notification (§9). `status` says in plain words what lidwake does now, why, whether the agent runs, and what the flag is (§9c). Revision 7 no longer reads `<stateDir>/force`.

## 1. Decision (pure)
```swift
public struct PowerState: Equatable, Sendable { public var onBattery: Bool; public var chargePercent: Int?; public init(onBattery: Bool, chargePercent: Int?) }
public enum Mode: String, Equatable, Sendable, CaseIterable { case on, auto, off }   // §9b
public struct Inputs: Equatable, Sendable {
    public var mode: Mode            // lidwake on | auto | off
    public var herdrWorking: Bool?   // nil = herdr unreachable
    public var backgroundTask: Bool  // a task output file is open
    public var power: PowerState
    public init(mode: Mode, herdrWorking: Bool?, backgroundTask: Bool, power: PowerState)
}
public enum Reason: String, Equatable, Sendable { case forced, herdrWorking, backgroundTask, settling, idle, batteryLow, off }
public struct Outcome: Equatable, Sendable { public var hold: Bool; public var reason: Reason; public var lastActive: Date?; public init(hold: Bool, reason: Reason, lastActive: Date?) }
public enum Decision {
    public static let defaultSettle: TimeInterval = 300
    public static let lowBatteryPercent = 20
    public static func evaluate(_ inputs: Inputs, now: Date, lastActive: Date?, settle: TimeInterval = defaultSettle) -> Outcome
}
```
Rules, in order:
0. Clock moved back: if `lastActive > now`, the rules below use `now` in its place, and every Outcome returns `now` where a rule says "lastActive unchanged". So a stored time in the future never extends the settle window beyond `settle` seconds after `now`, and the corrected value is what the Controller saves. `lastActive <= now` and nil are used as given.
1. batteryLow = `power.onBattery && (chargePercent == nil || chargePercent! < 20)`. If batteryLow: `hold=false, reason=.batteryLow`; lastActive unchanged. Battery low overrides everything, including mode `on`.
1b. `mode == .off` ⇒ `hold=false, reason=.off`; lastActive unchanged. Off overrides herdr, background tasks and the settle window.
2. active = `mode == .on` || herdrWorking == true || backgroundTask. Reason priority when active: forced (mode on) > herdrWorking > backgroundTask. Active ⇒ `hold=true`, `lastActive=now`.
3. Not active, lastActive != nil and `now - lastActive < settle` ⇒ `hold=true, reason=.settling`, lastActive unchanged.
4. Else `hold=false, reason=.idle`, lastActive unchanged.
On AC power the charge is ignored (AC with 5% still holds when active).

## 2. herdr snapshot parsing (pure)
```swift
public enum HerdrError: Error, Equatable { case malformed, timeout, tooLarge, connect(Int32), io(Int32) }
public struct HerdrState: Equatable, Sendable {
    public var panes: Set<String>     // pane_id of every entry in result.snapshot.panes
    public var working: Set<String>   // pane_id of every agent with agent_status == "working"
    public init(panes: Set<String>, working: Set<String>)
}
public enum HerdrEvent: Equatable, Sendable { case status(paneID: String, working: Bool), topology }
public enum HerdrSnapshot {
    public static func workingAgentCount(_ json: Data) throws -> Int
    public static func state(_ json: Data) throws -> HerdrState
    public static func event(_ line: Data) throws -> HerdrEvent
}
```
`workingAgentCount`: counts entries in `result.snapshot.agents` whose `agent_status == "working"`. Missing `agents` key (but valid `result.snapshot`) ⇒ 0. Not JSON, no `result`, or `result.snapshot` missing ⇒ throws `HerdrError.malformed`. An `error` object in the response (`{"id":..,"error":{...}}`) ⇒ `.malformed`.
`state`: same envelope rules as `workingAgentCount` (same inputs throw `.malformed`). `panes` = the `pane_id` strings of `result.snapshot.panes` (missing key ⇒ empty; not a list of objects with a string `pane_id` ⇒ `.malformed`). `working` = the `pane_id` of each `agents` entry whose `agent_status == "working"` (an agent entry without a string `pane_id` ⇒ `.malformed`). For every response with one agent per pane: `!state.working.isEmpty == (workingAgentCount > 0)`.
`event`: one subscription line (without its newline). `{"event":"pane.agent_status_changed","data":{"pane_id":P,"agent_status":S,...}}` ⇒ `.status(paneID: P, working: S == "working")`. `event` equal to `pane.created`, `pane.closed`, `pane.exited` or `pane.agent_detected` ⇒ `.topology` (data ignored). Anything else (not JSON, not an object, other or missing `event`, status event without string `pane_id` or `agent_status`, an `error` object) ⇒ throws `.malformed`.

## 3. herdr client (socket, bounded)
```swift
public struct HerdrClient: Sendable {
    public static let maxResponseBytes = 4 * 1024 * 1024
    public init(socketPath: String, timeout: TimeInterval = 2)
    public func snapshot() throws -> Data   // one connect, one request line, read to newline or EOF, close
}
```
- AF_UNIX stream socket via Darwin calls. Send/receive timeouts = `timeout` (SO_SNDTIMEO/SO_RCVTIMEO). Connect failure ⇒ `.connect(errno)`. No answer within timeout ⇒ `.timeout`. More than `maxResponseBytes` before newline/EOF ⇒ `.tooLarge`. Returned Data excludes the trailing newline.
- The socket fd is closed on every path (success, timeout, error). Repeated calls must not grow the process's open-fd count.
- Request line exactly: `{"id":"lidwake","method":"session.snapshot","params":{}}` + `\n`.

## 3b. herdr watch (subscription, revision 6)
```swift
public final class HerdrWatch: Sendable {
    public init(socketPath: String, timeout: TimeInterval = 2)
    public func working() -> Bool?   // nil = herdr unreachable
    public func close()              // closes the subscription connection; idempotent; deinit closes
}
```
Purpose: the answer `HerdrClient.snapshot()` + `workingAgentCount > 0` would give, without a snapshot per call. A synced watch answers from memory after one non-blocking read; no thread, timer or dispatch source of its own.
- Sync (when no subscription is open): (1) snapshot S1 through `HerdrClient(socketPath:timeout:)`; any error ⇒ return nil. (2) Open a second AF_UNIX connection (same timeouts and SO_NOSIGPIPE as §3) and send exactly one line: `{"id":"lidwake-sub","method":"events.subscribe","params":{"subscriptions":[{"type":"pane.created"},{"type":"pane.closed"},{"type":"pane.exited"},{"type":"pane.agent_detected"}` followed by `,{"type":"pane.agent_status_changed","pane_id":<P>}` for each pane P of S1 in ascending order (P JSON-encoded), then `]}}` + `\n`. Read until the first newline: it must be a JSON object with `id == "lidwake-sub"` and `result.type == "subscription_started"`. Bytes after that newline are kept as event input. Connect failure, timeout, EOF, error response or any other first line ⇒ close it and return `!state(S1).working.isEmpty` (one polled answer; the next call starts a new sync). (3) Snapshot S2; error ⇒ close the subscription, return nil. (4) If S2's pane set differs from S1's ⇒ close the subscription and repeat (2)–(4) with S1 := S2; after 3 subscription attempts in one call, close and return the polled answer of the last snapshot. (5) Synced: the working set := `state(S2).working`; then apply the kept event input (below); return `!working.isEmpty`.
- Synced call: read everything the subscription connection has (non-blocking; EAGAIN/EWOULDBLOCK ends the read), split it into lines (a partial last line stays buffered for the next call), apply each line in order: `.status(P, true)` inserts P, `.status(P, false)` removes P. A `.topology` line, a line that throws, EOF, a read error other than EAGAIN/EWOULDBLOCK/EINTR, or more than `HerdrClient.maxResponseBytes` buffered without a newline ⇒ close the subscription and run a sync in the same call. Still synced after the read ⇒ return `!working.isEmpty` without any other I/O.
- `close()` and every path that drops a subscription close its fd; repeated syncs, failures and calls never grow the process's open-fd count. Thread-safe (internal lock).

## 3c. Lazy inputs (revision 6)
```swift
public protocol InputSources: Sendable {
    func power() -> PowerState
    func mode() -> Mode
    func herdrWorking() -> Bool?
    func backgroundTask() -> Bool
}
public struct LazyInputs: InputsProvider { public init(sources: InputSources); public func inputs() -> Inputs }
extension Decision { public static func isBatteryLow(_ power: PowerState) -> Bool }   // rule 1; evaluate uses it
```
`inputs()` calls the sources in this order and stops as soon as the outcome no longer depends on the rest: `power()`; battery low ⇒ `Inputs(mode: .auto, herdrWorking: nil, backgroundTask: false, power)`. Else `mode()`; `.on` or `.off` ⇒ `Inputs(mode: <that mode>, herdrWorking: nil, backgroundTask: false, power)`. Else `herdrWorking()`; `true` ⇒ `Inputs(mode: .auto, herdrWorking: true, backgroundTask: false, power)`. Else `backgroundTask()` ⇒ all four values as read. Each called source is called exactly once per `inputs()`; skipped sources are not called. Equivalence: for all source values, `Decision.evaluate(LazyInputs.inputs(), now, lastActive, settle)` equals `Decision.evaluate` of the eagerly read inputs.

## 4. Background-task scan (libproc)
```swift
public struct TaskFileScanner: Sendable {
    public init(root: URL)   // e.g. /private/tmp/claude-501 ; the root may not exist yet at init. It is canonicalised (realpath of the deepest existing ancestor) on EACH scan, so /tmp, /var symlinks work and a root created or recreated later is found
    public func hasOpenTaskOutput() -> Bool
}
```
- True iff some process of the current uid (`proc_listpids(PROC_UID_ONLY, getuid())`, `PROC_PIDLISTFDS`, `PROC_PIDFDVNODEPATHINFO`) has an open vnode whose path is under the canonical root, whose parent directory is named `tasks`, and whose extension is `.output`. Depth between root and `tasks` is free (≥ 0 levels).
- Not matching: file outside root; `.output` not in a `tasks` dir; other extensions; closed files; a path that merely starts with the root string (`/private/tmp/claude-5010/...` for root `/private/tmp/claude-501`).
- Processes that deny access (EPERM, exited mid-scan) are skipped silently. Buffers bounded by the counts libproc reports. Repeated scans must not grow memory or open fds.

```swift
public struct TaskHolder: Equatable, Sendable { public var pid: Int32; public var startTime: UInt64; public var fd: Int32; public init(pid: Int32, startTime: UInt64, fd: Int32) }
public protocol HolderScanner: Sendable {
    func findHolder() -> TaskHolder?          // full scan; the first matching (process, fd)
    func holds(_ holder: TaskHolder) -> Bool  // O(1) re-check of one (process, fd)
}
extension TaskFileScanner: HolderScanner {}
```
- `findHolder()`: the same scan and matching rules as `hasOpenTaskOutput()`; returns the pid, the fd and the process start time (same clock as `ProcessIdentity.startTime`: sysctl `p_starttime` sec*1e6+usec) of a match, nil when there is none. `hasOpenTaskOutput() == (findHolder() != nil)`.
- `holds(h)`: true iff a process with pid `h.pid` exists, its start time equals `h.startTime`, and its fd `h.fd` is an open vnode whose path matches the rules above (canonical root resolved again). A reused pid, a closed or reused fd that now points elsewhere, or a dead process ⇒ false. No process list, no other fd is read.

## 4b. Event-gated task watch (revision 6)
```swift
public final class TaskWatch: Sendable {
    public init(scanner: HolderScanner)   // starts dirty, no witness
    public func markDirty()               // callable from any thread
    public func hasOpenTaskOutput() -> Bool
}
public final class TaskFileEvents: Sendable {
    public init(root: URL, latency: TimeInterval = 1, onChange: @escaping @Sendable () -> Void)
    public func start() -> Bool   // false: the FSEvents stream could not be created or started
    public func stop()            // idempotent; deinit stops
}
```
- `hasOpenTaskOutput()`: (1) with a witness W: `scanner.holds(W)` ⇒ true; otherwise drop W and become dirty. (2) Not dirty ⇒ false, no scanner call. (3) Dirty ⇒ clear dirty BEFORE scanning (a `markDirty` during the scan keeps the next call dirty), W := `scanner.findHolder()`, return W != nil. So after a positive answer only a full scan can make the answer false, and a false answer is reused only until the next `markDirty`.
- Contract change (revision 6): a holder that appears without any `markDirty` since the last full scan is found only after the next `markDirty`. With `TaskFileEvents` wired to `markDirty`, that is a process that opens an already existing task output file and does not write to it. Every Claude Code task creates its output file, so every task start marks the watch dirty.
- `TaskFileEvents`: one FSEvents stream on the canonical root (`TaskFileScanner.canonicalPath`) with flags FileEvents | UseCFTypes | WatchRoot | NoDefer, the given latency, delivered on a private serial queue. `onChange()` is called once per delivered batch that contains at least one of: a path below the canonical root whose relative part satisfies the task-output rule (`[dir/...]tasks/<name>.output`); a directory event with ItemRenamed (a renamed-in directory can hold task files); any event with MustScanSubDirs, UserDropped, KernelDropped, EventIdsWrapped, RootChanged, Mount or Unmount. Other batches call nothing.

## 5. Power source (IOKit)
```swift
public enum PowerSource {
    public static func parse(_ description: [String: Any]) -> PowerState   // pure
    public static func read() -> PowerState                               // IOPSCopyPowerSourcesInfo/List/Description
}
```
`parse`: `"Power Source State"` == `"Battery Power"` ⇒ onBattery true; `"AC Power"` ⇒ false; missing ⇒ false. Charge = `"Current Capacity" * 100 / "Max Capacity"` (Int, rounded down), nil if either missing or max ≤ 0; clamp to 0...100. `read()` on a Mac with no battery ⇒ `PowerState(onBattery: false, chargePercent: nil)`.

## 6. Sleep control + assertion (protocols; real impls not unit-tested)
```swift
public struct ProcessIdentity: Codable, Equatable, Sendable { public var pid: Int32; public var startTime: UInt64; public init(pid: Int32, startTime: UInt64) }  // startTime = sysctl(CTL_KERN, KERN_PROC, KERN_PROC_PID) kp_proc.p_starttime sec*1e6+usec (readable for root-owned sudo children as a normal user; PROC_PIDTBSDINFO is not), guards against pid reuse
public protocol SleepControl: Sendable {
    func isSleepDisabled() -> Bool?
    // Spawns the privileged child SUSPENDED, calls `recorded(identity)`, resumes it only if that returned normally, waits for it.
    // If `recorded` throws: the child is killed (SIGKILL) before it runs, and the error is rethrown. Nonzero child exit ⇒ throws.
    func setSleepDisabled(_ on: Bool, recorded: (ProcessIdentity) throws -> Void) throws
}
public enum ProcessState: Equatable, Sendable { case gone, running, stopped }
public protocol ProcessProbe: Sendable {
    func state(_ id: ProcessIdentity) -> ProcessState   // real (sysctl KERN_PROC_PID): gone unless pid exists AND p_starttime equals id.startTime; stopped iff kp_proc.p_stat == SSTOP
    func kill(_ id: ProcessIdentity)                     // SIGKILL, only if state(id) != .gone (identity re-checked first)
}
public struct LiveProcessProbe: ProcessProbe { public init() }
public protocol AssertionHolder: Sendable { func hold() throws; func release() }
public struct PmsetSleepControl: SleepControl { public init() }      // read: IORegistry IOPMrootDomain "SleepDisabled"; write: posix_spawn(POSIX_SPAWN_START_SUSPENDED) of /usr/bin/sudo -n /usr/bin/pmset -a disablesleep 0|1, then SIGCONT, waitpid; nonzero exit ⇒ throws
public final class PowerAssertion: AssertionHolder { public init(name: String) }  // IOPMAssertionCreateWithName(PreventUserIdleSystemSleep); release idempotent; deinit releases
```

## 7. Journal (state persisted across crashes)
```swift
public struct Journal: Codable, Equatable, Sendable { public var owned: Bool; public var lastActive: Date?; public var pending: ProcessIdentity?; public init(owned: Bool = false, lastActive: Date? = nil, pending: ProcessIdentity? = nil) }
public enum JournalState: Equatable, Sendable { case missing, valid(Journal), unreadable }
public struct JournalStore: Sendable {
    public init(directory: URL)            // creates directory if needed; file "journal.json"
    public func inspect() -> JournalState  // read only: never creates, renames, writes or deletes a file
    public func load() -> Journal          // caller holds the instance lock; rules below
    public func save(_ j: Journal) throws  // atomic: write temp file "journal.json.tmp-<unique>", fsync it, rename over journal.json; a failed save removes its temp file
    public func removeStaleTemporaryFiles() // caller holds the instance lock; rules below
}
```
- `inspect`: no file ⇒ `.missing`; file read and decoded ⇒ `.valid(journal)`; any other read or decode error ⇒ `.unreadable`.
- `load` (revision 5): `.missing` ⇒ `Journal()`. `.valid(j)` ⇒ `j`. `.unreadable` ⇒ (a) copy the exact bytes of journal.json to a new file in the same directory named `journal.json.corrupt-<UTC time of the copy as yyyyMMdd'T'HHmmss'Z'>-<unique part>`, so names sort by time (an existing copy is never overwritten); (b) only if (a) succeeded, save `Journal(owned: true)` (lastActive nil, pending nil) over journal.json; (c) return `Journal(owned: true)`, also when (a) or (b) failed (each failure logged; a failed copy leaves journal.json as it was at this load, and a later save replaces it). Reason: lidwake cannot tell whether it set `SleepDisabled=1`. Loading as owned keeps the idle and low-battery restore working; the cost is that a user's own `disablesleep 1` can be cleared once (TLA+ group `corrupt`).
- A crash (SIGKILL, power loss) between creating the temp file and the rename can leave `journal.json.tmp-*` files. `removeStaleTemporaryFiles` deletes every file in the directory whose name starts with `journal.json.tmp-` and nothing else (journal.json, `journal.json.corrupt-*`, lock, force and unrelated files stay); failures are logged, never thrown. Only a holder of the instance lock may call it, because a lock holder is the only writer: `status`, `on` and `off` never call `load` or `removeStaleTemporaryFiles`.
`owned == true` means lidwake set `SleepDisabled=1` and has not restored it yet. `pending` = the privileged pmset child that may still be running (recorded before it is resumed). A journal written by an older version without `pending` loads with pending=nil.

## 8. Controller (orchestration, injected dependencies)
```swift
public protocol InputsProvider: Sendable { func inputs() -> Inputs }
public final class Controller {
    public static let defaultHeartbeat: TimeInterval = 150
    public init(provider: InputsProvider, sleep: SleepControl, assertion: AssertionHolder, store: JournalStore, probe: ProcessProbe, settle: TimeInterval = Decision.defaultSettle, heartbeat: TimeInterval = Controller.defaultHeartbeat)
    public func start(now: Date)                 // reconcile after crash
    @discardableResult public func tick(now: Date) -> Outcome
    public func stop()                           // clean shutdown
}
```
- Every `setSleepDisabled` call goes through one path: its `recorded` callback saves `pending = identity` (with the owned value the step requires) BEFORE the child runs; after the call returns or throws, `pending = nil` is saved together with the outcome.
- Stopped orphan: a pending child that is `.stopped` was never resumed (crash between record and SIGCONT) and never ran pmset ⇒ the controller calls `probe.kill(pending)` and treats it like a running orphan until the probe reports `.gone`.
- Orphan guard (TLA+ WaitForOrphans): while `journal.pending != nil && probe.state(pending) != .gone`, the controller makes NO `setSleepDisabled` call (start, tick, stop). The assertion still follows hold. When the probe reports it gone, `pending = nil` is saved and normal rules apply from that tick. Reason: a pmset child of a crashed run can land after a later successful clear.
- `start`: `store.removeStaleTemporaryFiles()`, then `store.load()` (§7: an unreadable journal loads as owned). If `owned`: keep owned=true and `lastActive` as they are, whatever `isSleepDisabled()` returns (a crashed run's pmset child may still land; ownership is only dropped after a successful `setSleepDisabled(false)`). If not owned: nothing.
- `tick`: evaluate Decision with journal.lastActive; save new lastActive, subject to the heartbeat rule:
  - Heartbeat (revision 6, TLA+ `HeartbeatSkip`): the save after the Decision is skipped iff the outcome is active (`hold == true` and reason is forced, herdrWorking or backgroundTask), the last saved journal has the same `owned` and `pending`, both lastActive values are non-nil, and `0 <= newLastActive - savedLastActive < heartbeat`. Every other difference is saved as before (inactive ticks, first activity after nil, clock moved back, owned/pending changes). Every other save (write-ahead, pending record, pending clear, clear, stop) writes the whole in-memory journal, including the current lastActive. So while running, the disk lastActive is never more than `heartbeat` behind memory, and a clean stop leaves no lag. Cost (accepted): after a crash during activity the settle window seen by the next start can be up to `heartbeat` shorter.
  - hold && !owned: read `isSleepDisabled()`. `true` (set by the user, not us) ⇒ do not touch it, owned stays false. `nil` (unreadable) ⇒ do not claim; retry next tick. `false` ⇒ write-ahead: save owned=true FIRST, then `setSleepDisabled(true)`; on throw revert to owned=false and save (retry next tick).
  - hold && owned: if `isSleepDisabled() == false` (e.g. crash between write-ahead and pmset) ⇒ `setSleepDisabled(true)` again; throw ⇒ retry next tick. `true` or `nil` ⇒ no call.
  - !hold && owned: `setSleepDisabled(false)` (idempotent, called even if the flag already reads false or nil); on success owned=false and save; on throw owned stays true, retry next tick.
  - !hold && !owned: no call.
  - Never sets SleepDisabled=false unless owned.
- `stop`: if owned ⇒ `setSleepDisabled(false)`; success ⇒ owned=false and save; throw ⇒ owned stays true on disk (next start/tick retries), log. Always release assertion. Idempotent.
- Known limitation (TLA+ `corrupt-limitation-pending`): if journal.json becomes unreadable while it records a pmset child (`pending != nil`), the child's identity is lost with it. The orphan guard then cannot wait for that child, and a late `pmset 1` from it can land after lidwake cleared the flag. The window is the run time of one pmset child.
- Known limitation: if the user manually runs `pmset -a disablesleep 1` while lidwake owns the flag, lidwake cannot tell the two apart and clears it when idle. While lidwake does not own the flag, a user setting is never touched.
- The assertion is held iff the last outcome had hold=true, independent of whether setSleepDisabled succeeded (a failed enable still holds the assertion).

## 9. CLI (`lidwake`)
```swift
public enum Command: Equatable { case run(dryRun: Bool, ticks: Int?, interval: TimeInterval), status, on, auto, off, restore }
public enum CLIParser { public static func parse(_ args: [String]) throws -> Command }  // args exclude argv[0]
public enum CommandError: Error, Equatable { case usage(String) }
```
- `run` (default interval 30 s), options `--dry-run` (no sudo/pmset; logs intended actions), `--ticks N` (stop after N ticks; N ≥ 1), `--interval S` (0 < S ≤ 86400; finite). `status`, `on`, `auto`, `off`, `restore` take no options. Empty args or unknown command/option or bad number ⇒ `.usage(message)`.
- Usage error ⇒ message on stderr, exit status 64 (EX_USAGE). The usage message names every command and says what each mode does:
  ```
  usage: lidwake status                show what lidwake does now and why
         lidwake on | auto | off       set the mode: on = always awake, even with the lid closed;
                                       auto = awake while Claude Code or herdr agents work (default);
                                       off = never keep the Mac awake
         lidwake restore               clear SleepDisabled if lidwake set it
         lidwake run [--dry-run] [--ticks N] [--interval SECONDS]
  ```
- Single instance: `run` and `restore` take an exclusive non-blocking `flock` on `<stateDir>/lock` (fd opened O_CLOEXEC so spawned children never inherit it; file kept, never unlinked; lock held for the process lifetime, released by the kernel on exit/crash). Lock held by another process ⇒ stderr message, exit 75, nothing read or changed. `on`/`auto`/`off`/`status` do not lock. A `run --dry-run` uses its own state (`<stateDir>/dry-run/`) and its own lock there, so it never blocks or is blocked by the real agent.
- `on`, `auto`, `off`: `ModeFile(directory: stateDir).write(<mode>)` (§9b), then `notify_post(ModeFile.notificationName(directory: stateDir))`, then print `StatusReport.modeLine(<mode file read back>)` and, when `AgentProbe.isRunning(stateDir:)` is false, the "agent is not running" note line of §9c. Exit 0. Write failure ⇒ one plain-words line on stderr that names the path and the reason, e.g. `lidwake: cannot change /Users/x/.lidwake/mode: Operation not permitted` (no `Error Domain=` text), exit 1, no notification. Idempotent. State dir `~/.lidwake` (overridable by env `LIDWAKE_STATE_DIR`).
- `run`: Controller loop on a DispatchSourceTimer (leeway 5 s); SIGTERM/SIGINT ⇒ `stop()` then exit 0. `run` (dry or not) registers with `notify_register_dispatch` for `ModeFile.notificationName(directory: stateDir)` (the base state dir, also for `--dry-run`) on the main queue; each notification runs one tick at once, exactly like a timer tick (it counts toward `--ticks`). So a mode change takes effect within about a second, not at the next 30 s check. Provider = `LazyInputs` over the live sources: power = `PowerSource.read()`, mode = `ModeFile(directory: stateDir).read().effective` (an `.invalid` reading is logged at error level, at most once until the reading is valid again), herdr = one `HerdrWatch` on `~/.config/herdr/herdr.sock`, background task = one `TaskWatch` over `TaskFileScanner(root: /private/tmp/claude-<uid>)` with one `TaskFileEvents` on the same root whose `onChange` calls `markDirty`. If `TaskFileEvents.start()` returns false: log an error once and call `markDirty()` before every background-task read (revision 5 behaviour: a full scan whenever the input is needed). No per-tick unbounded allocations.
- `status`: reads every input eagerly (one `ModeFile.read()`, one `HerdrClient` snapshot, one full `TaskFileScanner` scan, `PowerSource.read()`, the flag, `JournalStore.inspect()`, `AgentProbe.isRunning`, `keptUnreadableCopies()`); no watch, no subscription, no FSEvents stream. It prints `StatusReport.render` (§9c) to stdout, exit 0.
- `restore`: after taking the lock, `removeStaleTemporaryFiles()` then `load()` (§7: an unreadable journal is copied aside and loads as owned, so `restore` then clears the flag). If `pending` is `.stopped` ⇒ kill it first, then poll `state` every 10 ms for up to 2 s until `.gone` (SIGKILL and reaping are asynchronous); if `pending` is still not `.gone` ⇒ stderr "pmset still running", exit 75, nothing changed. Else only if journal owned: `setSleepDisabled(false)`; success ⇒ owned=false, exit 0; throw ⇒ owned stays true, message on stderr, exit 1. Not owned ⇒ exit 0, nothing changed.
- `status` never creates, writes or deletes a file (not even `lock` or `mode`). It lists `journal.json.corrupt-*` names only; it never reads, moves or deletes those files. So the event stays visible after a `run` or `restore` has replaced the unreadable journal. If listing them fails, `status` logs the error, writes `lidwake: cannot list kept unreadable journals: <error>` to stderr, and renders with an empty list.
- Logging via `os.Logger(subsystem: "dev.lidwake", category: ...)` on state changes and errors.
- Not supported: two non-dry `run` instances with different state directories (`LIDWAKE_STATE_DIR`). The lock is per state directory, but `SleepDisabled` is one machine-wide flag; two journals would each claim and clear it.

## 9b. Mode file and agent probe (revision 7)
```swift
public enum ModeReading: Equatable, Sendable {
    case set(Mode)          // the file is missing (⇒ .set(.auto)) or holds a valid mode
    case invalid(String)    // the file exists but cannot be read or holds no valid mode; the String says why, for display
    public var effective: Mode { get }   // .set(m) ⇒ m; .invalid ⇒ .auto
}
public struct ModeFile: Sendable {
    public init(directory: URL)            // the file is <directory>/mode
    public var url: URL { get }
    public func read() -> ModeReading      // never throws, never creates or changes a file
    public func write(_ mode: Mode) throws
    public static func notificationName(directory: URL) -> String
}
public enum AgentProbe {
    public static func isRunning(stateDir: URL) -> Bool
}
```
- `read`: file missing ⇒ `.set(.auto)`. Content with leading and trailing whitespace and newlines removed equal to exactly `on`, `auto` or `off` (lowercase) ⇒ `.set` of that mode. Any other content (empty, other text, other case) ⇒ `.invalid`, whose text quotes at most the first 40 characters of the content. A read error other than "missing" (for example `mode` is a directory, or no read permission) ⇒ `.invalid` with the error. An invalid file counts as `auto` because that is the default; `status` shows it (§9c), so it is never silent.
- `write(.auto)` removes the file; a missing file is success. `write(.on)` / `write(.off)` create the directory if missing, then replace the file content with `on\n` / `off\n` atomically: write a temporary file named `mode.tmp-<unique>` in the same directory, then `rename` it over `mode`. A reader at any moment sees the old or the new content, never a partial one. On a failure the temporary file is removed and the error is thrown. After any number of writes no `mode.tmp-*` file remains. Writing the current mode again leaves the same bytes (idempotent). The mode survives restarts of the agent and of the Mac.
- `notificationName(directory:)` = `"dev.lidwake.mode:" + directory.standardizedFileURL.path`. Each state directory has its own name, so test instances with their own `LIDWAKE_STATE_DIR` never wake the real agent and the reverse.
- `AgentProbe.isRunning`: opens `<stateDir>/lock` with `O_RDONLY | O_CLOEXEC` (never `O_CREAT`); open fails ⇒ false. Then `flock(LOCK_SH | LOCK_NB)`: fails with `EWOULDBLOCK` ⇒ true (a `run` or `restore` holds the lock); succeeds ⇒ unlock, false. Closes the fd in every case. It never creates a file. Known limits: a `restore` in progress also reports true; a `run` that tries to take its lock in the same microseconds as the probe exits 75 and launchd starts it again.

## 9c. Status report (pure, revision 7)
```swift
public struct StatusFacts: Equatable, Sendable {
    public var mode: ModeReading
    public var herdrWorking: Bool?      // nil = herdr unreachable
    public var backgroundTask: Bool
    public var power: PowerState
    public var sleepDisabled: Bool?     // nil = cannot read the flag
    public var journal: JournalState    // from JournalStore.inspect()
    public var agentRunning: Bool
    public var keptUnreadable: [String] // journal.json.corrupt-* names, sorted
    public init(mode: ModeReading, herdrWorking: Bool?, backgroundTask: Bool, power: PowerState, sleepDisabled: Bool?, journal: JournalState, agentRunning: Bool, keptUnreadable: [String])
}
public enum StatusReport {
    public static func render(_ facts: StatusFacts, now: Date, timeZone: TimeZone) -> String
    public static func modeLine(_ mode: ModeReading) -> String
}
```
`render` evaluates `Decision.evaluate(Inputs(mode: mode.effective, herdrWorking, backgroundTask, power), now: now, lastActive: L)` with the default settle, where L = the journal's lastActive when `.valid`, else nil. Times print as `HH:mm:ss` (24 h) or `yyyy-MM-dd HH:mm:ss` in `timeZone`. The report is these lines, in this order, each ending in `\n`; `<…>` are values, `|` separates alternatives:

1. `modeLine(mode)`:
   - `.set(.on)`: `mode: on — always awake, even with the lid closed (battery below 20 % still sleeps)`
   - `.set(.auto)`: `mode: auto — awake while Claude Code or herdr agents work, then 5 more minutes`
   - `.set(.off)`: `mode: off — lidwake never keeps the Mac awake`
   - `.invalid(why)`: `mode: auto — the mode file is invalid (<why>); run 'lidwake on', 'lidwake auto' or 'lidwake off' to replace it`
2. `lidwake: keeps the Mac awake — <why>` when the outcome holds, else `lidwake: lets the Mac sleep — <why>`. `<why>` by reason: forced `mode is on`; herdrWorking `a herdr agent is working`; backgroundTask `a Claude Code background task is running`; settling `work stopped at <HH:mm:ss of A>; awake until <HH:mm:ss of A + 300 s>`, where A = the Outcome's lastActive (L after rule 0, so a time in the future prints as now); idle `no Claude Code or herdr work`; batteryLow `battery below 20 % (overrides every mode)`; off `mode is off`.
3. `lid closed now: ` followed by: flag true ⇒ `stays awake (SleepDisabled=1, <owner>)` with owner `set by lidwake` (journal `.valid` and owned), `set outside lidwake` (`.valid` not owned, or `.missing`), `owner unknown: journal unreadable` (`.unreadable`); flag false ⇒ `sleeps (SleepDisabled=0)`; flag nil ⇒ `unknown (cannot read SleepDisabled)`.
4. `agent: running` | `agent: not running`.
5. Zero or more note lines, in this order, each only when its condition holds:
   - agent not running: `note: the agent is not running, so nothing changes SleepDisabled; start it with: launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.lidwake.agent.plist`
   - agent running, outcome holds, flag false: `note: the agent sets SleepDisabled=1 at its next check (within 30 s)`
   - agent running, outcome does not hold, flag true, journal `.valid` owned or `.unreadable`: `note: the agent clears SleepDisabled at its next check (within 30 s)`
   - outcome does not hold, flag true, journal `.valid` not owned or `.missing`: `note: SleepDisabled=1 was set outside lidwake, and lidwake leaves it as it is; clear it with: sudo pmset -a disablesleep 0`
6. An empty line, then `signals (auto mode uses these):`
7. `  herdr agents: working` | `not working` | `unreachable`
8. `  Claude Code background task: running` | `none`
9. `  power: AC, <n> %` | `  power: battery, <n> %`; unknown charge ⇒ `charge unknown` in place of `<n> %`.
10. `  last activity: <yyyy-MM-dd HH:mm:ss>` from a `.valid` journal; `none` when it is nil or the journal is `.missing`; `unknown (journal unreadable)` when `.unreadable`.
11. An empty line, then `internal:`
12. `  journal: owned=<true|false> lastActive=<yyyy-MM-dd HH:mm:ss|none> pending=<pid N|none>` (`.missing` prints as `Journal()`), or for `.unreadable`: `  journal: unreadable (the next run or restore keeps a copy and treats SleepDisabled as owned)`
13. `  decision: hold=<true|false> reason=<Reason rawValue>`
14. Only when `keptUnreadable` is not empty: `  kept unreadable journals: <n> (<names comma-separated, in the given order>)`

## 10. Deliverables outside Swift
- `support/com.lidwake.agent.plist` (LaunchAgent: `lidwake run`, KeepAlive true, RunAtLoad true).
- `support/sudoers-lidwake`: NOPASSWD for exactly `/usr/bin/pmset -a disablesleep 0` and `/usr/bin/pmset -a disablesleep 1` for the installing user.
- `README.md`: install / uninstall / risks.

## Quality bars
- `swift build -Xswiftc -warnings-as-errors` clean; `swift format lint --strict` clean on Sources.
- No force-unwrap / force-try in Sources. Errors are thrown or logged, never swallowed without a log line.
- `leaks --atExit -- .build/debug/lidwake run --dry-run --ticks 20 --interval 0.05` reports 0 leaks.
- Revision 6 cost target (measured by a benchmark outside the test suite, Background QoS, release build): steady-state CPU per tick at least 100× lower than revision 5 in the idle case (no holder, herdr not working) and the herdr-working case.
