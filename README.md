# lidwake

lidwake keeps a MacBook awake with the lid closed while Claude Code work is active.
When the work stops, lidwake restores normal sleep.

## How it works

lidwake has three modes:

- `on`: the Mac always stays awake, even with the lid closed.
- `auto`: the Mac stays awake while Claude Code or herdr agents work, then for 5 more minutes. This is the default.
- `off`: lidwake never keeps the Mac awake.

`lidwake on`, `lidwake auto` and `lidwake off` set the mode. The mode is stored in `~/.lidwake/mode`, so it survives restarts.
A running agent applies a new mode within about a second.
An invalid mode file counts as `auto`, and `lidwake status` shows the problem.

Every 30 seconds, lidwake reads these inputs:

- The mode file `~/.lidwake/mode`.
- The herdr socket `~/.config/herdr/herdr.sock`. One or more agents with status `working` count as active.
- Open Claude Code task output files `/private/tmp/claude-<uid>/**/tasks/*.output`. A running background task keeps its file open.
- The internal battery.

In mode `on`, or in mode `auto` when the work is active, lidwake runs `sudo -n /usr/bin/pmset -a disablesleep 1`.
It also holds a `PreventUserIdleSystemSleep` power assertion.
After the work stops, lidwake waits 5 minutes. Then it runs `pmset -a disablesleep 0`.
In mode `off`, lidwake releases the hold at once.
On battery power below 20 % charge, lidwake always releases the hold, also in mode `on`.

lidwake writes `~/.lidwake/journal.json` before it sets the flag.
If lidwake stops unexpectedly, the next run reads the journal and keeps ownership of the flag.
It clears the flag at the next idle check, and it keeps the ownership until `pmset -a disablesleep 0` succeeds.
lidwake records each `pmset` child in the journal before the child runs. While a recorded child is still running, lidwake does not change the flag. A recorded child that is stopped never ran `pmset`, so lidwake kills it.
If the flag was already `1` before lidwake needed it, lidwake does not touch it.
If `journal.json` cannot be read, lidwake keeps a copy (`journal.json.corrupt-*`) and treats the flag as its own, so the idle and low-battery restore still work.
At start, `run` and `restore` delete leftover `journal.json.tmp-*` files from an interrupted save.
If the clock moves back, a last-active time in the future counts as now, so the 5-minute wait does not grow.

## Install

1. Build the binary:

   ```sh
   swift build -c release
   sudo install -m 0755 .build/release/lidwake /usr/local/bin/lidwake
   ```

2. Install the sudoers rule. The rule allows only the two `pmset` commands:

   ```sh
   sed "s/USERNAME/$(id -un)/" support/sudoers-lidwake > /tmp/sudoers-lidwake
   sudo visudo -cf /tmp/sudoers-lidwake
   sudo install -m 0440 -o root -g wheel /tmp/sudoers-lidwake /etc/sudoers.d/lidwake
   rm /tmp/sudoers-lidwake
   ```

3. Test without changes to the system:

   ```sh
   lidwake status
   lidwake run --dry-run --ticks 3 --interval 1
   ```

4. Start the LaunchAgent:

   ```sh
   cp support/com.lidwake.agent.plist ~/Library/LaunchAgents/
   launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.lidwake.agent.plist
   ```

## Commands

| command | action |
|---|---|
| `lidwake run [--dry-run] [--ticks N] [--interval S]` | Run the control loop. `--dry-run` prints the `pmset` commands and does not run them. |
| `lidwake status` | Show the mode, what lidwake does now and why, what happens when you close the lid, and whether the agent runs. Notes say what happens next. The signals and internal sections show the inputs, the journal and the decision. |
| `lidwake on` / `lidwake auto` / `lidwake off` | Set the mode. The command prints the new mode. If the agent does not run, it also prints how to start the agent. If lidwake cannot change the mode file, it prints the path and the reason, for example `lidwake: cannot change /Users/x/.lidwake/mode: Operation not permitted`, and exits with status 1. |
| `lidwake restore` | Run `pmset -a disablesleep 0` if lidwake owns the flag. If the command fails, lidwake keeps the ownership and exits with status 1. `restore` kills a recorded child that is stopped. If the child has not ended yet, `restore` changes nothing and exits with status 75; run it again. |

`lidwake status` never creates, changes or deletes a file.
Set `LIDWAKE_STATE_DIR` to use a state directory other than `~/.lidwake`.
Logs go to the unified log: `log stream --predicate 'subsystem == "dev.lidwake"'`.

## Upgrade from revision 6

Revision 7 no longer reads the file `~/.lidwake/force`.
If you want the old forced behaviour, run `lidwake on`.
Then delete the force file: `rm ~/.lidwake/force`.

## Uninstall

```sh
launchctl bootout gui/$(id -u)/com.lidwake.agent
lidwake restore
rm ~/Library/LaunchAgents/com.lidwake.agent.plist
sudo rm /etc/sudoers.d/lidwake /usr/local/bin/lidwake
rm -rf ~/.lidwake
pmset -g | grep SleepDisabled   # expect 0
```

## Risks

- A closed MacBook in a bag can overheat while it stays awake. Do not put the Mac in a bag while lidwake holds sleep.
- `SleepDisabled` is a system-wide setting, and it persists until a process clears it. If lidwake gets `SIGKILL` or the Mac loses power, the flag can stay set until lidwake starts again. Run `pmset -g | grep SleepDisabled` to check. Run `lidwake restore` to clear it; if the journal is gone, run `sudo pmset -a disablesleep 0`.
- lidwake cannot tell its own `SleepDisabled=1` from a `pmset -a disablesleep 1` that you run while lidwake owns the flag. In that case, lidwake clears the flag when the work stops.
- If `journal.json` becomes unreadable, lidwake treats the flag as its own. A `pmset -a disablesleep 1` that you set yourself can then be cleared once. `lidwake status` shows `journal: unreadable` in that state, and after recovery a `kept unreadable journals:` line that names the kept copies.
- Run one non-dry `lidwake run` per Mac. The lock is per state directory, but `SleepDisabled` is one machine-wide flag.
- The sudoers rule lets every process of your user toggle `SleepDisabled` without a password.
- lidwake reads the battery state only every 30 seconds. The charge can drop below 20 % before the next check.

## Verification

- `swift test`: 185 tests (Swift Testing), written test-first from `docs/SPEC.md` by a separate author from the implementation. They cover the decision rules, the herdr client (timeouts, size cap, no fd leaks), the libproc task scanner, the journal, the controller's crash-recovery rules with fakes, real child processes for the orphan guard, and the CLI as a subprocess. No test calls `sudo` or changes `SleepDisabled`.
- `tla/`: a TLA+ model of the controller protocol, checked with TLC (`tla/check.sh`). Crashes may happen between any two steps; `pmset` may fail; the user may change the flag. Six properties hold (never undo a user setting, no unowned hold after a crash, sleep eventually restored, no unwanted hold in the end, assertion follows hold, type safety), and ten deliberately broken variants are each caught. A second group lets `journal.json` become unreadable: no unowned hold and "no unwanted hold in the end" still hold, and the old rule (load as not owned) is caught. See `tla/README.md`.
- `.claude/skills/verify-lidwake/`: how to drive the built CLI on isolated state (doctor, feature map, journeys) without touching the installed agent.
- `leaks --atExit -- lidwake run --dry-run --ticks 20 --interval 0.05` reports 0 leaks.

## License

MITNC-1.0
