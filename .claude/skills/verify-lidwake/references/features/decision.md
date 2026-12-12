# Decision loop

Each tick evaluates inputs and decides hold or release. Dry runs print `tick k: hold=<bool> reason=<reason>`.

## Sub-features
- mode on: `lidwake on` ⇒ reason `forced`.
- mode off: `lidwake off` ⇒ `hold=false reason=off`, even while work is active (SPEC §1 rule 1b).
- mode change wakes a running `run` at once (Darwin notification, SPEC §9): the next tick line appears without waiting for the interval.
- settling: after activity stops, hold for 300 s (`reason=settling`), then `idle`.
- clock moved back (SPEC §1 rule 0): a stored `lastActive` later than now counts as now; the saved value is corrected to now.
- battery low (< 20 % on battery) overrides everything.

## How to reach it
`lidwake run --dry-run --ticks N --interval S`, `lidwake status`, `lidwake on|auto|off`.

## Driving it
```bash
LW on; LW run --dry-run --ticks 1 --interval 0.05      # tick 1: hold=true reason=forced
LW off; LW run --dry-run --ticks 1 --interval 0.05     # tick 1: hold=false reason=off
# notification tick: a long interval, then a mode change from a second shell
LW run --dry-run --ticks 2 --interval 3600 &          # tick 1 at once
sleep 1; LW on; wait                                    # tick 2: hold=true reason=forced at once, exit 0
LW auto
# clock moved back: lastActive one year ahead (Foundation reference-date seconds)
FUT=$(( $(date +%s) + 31536000 - 978307200 ))
mkdir -p "$ISO/state/dry-run"; printf '{"owned":false,"lastActive":%s}' $FUT > "$ISO/state/dry-run/journal.json"
LW run --dry-run --ticks 1 --interval 0.05      # idle inputs: hold=true reason=settling
python3 -c 'import json,sys,time; j=json.load(open(sys.argv[1])); print(j["lastActive"]+978307200-time.time())' "$ISO/state/dry-run/journal.json"
# prints a value <= 0 (corrected to the tick time), not ~31536000
```

## State
| location | lifetime | writers | readers | reset trigger | round-trip check |
|---|---|---|---|---|---|
| `journal.json` `lastActive` | disk | each tick (Decision result) | next tick, `status` | activity sets it to now | `LW status` decision line after the dry run |
| `<state>/mode` | disk, survives reboot by design; absent = auto | `lidwake on/auto/off` (temp `mode.tmp-*` + rename) | every tick (`run`), `status` | `lidwake auto` removes it | `LW status` first line `mode: on —…`; `LW run --dry-run` tick reason |
| notification `dev.lidwake.mode:<state dir>` | none (Darwin notify, not stored) | `lidwake on/auto/off` after a successful write | `run` (dry or not) on the same state dir | — | dry run ticks at once after `LW on` |

## Gotchas
- Any open Claude Code task output file under `/private/tmp/claude-<uid>/` makes inputs active (`backgroundTask`); idle scenarios need none open. The Bash tool of Claude Code itself holds one, so drive idle scenarios from a plain terminal.
- Active inputs set `lastActive` to now on every tick, so they cannot show the clock rule; only idle inputs can.
- On battery below 20 % every tick reads `batteryLow`, in every mode.
- The old `<state>/force` file is ignored since revision 7.
- An invalid `mode` file counts as auto; `status` line 1 says `the mode file is invalid (…)`.
- `status` evaluates with the real time and the stored `lastActive`; `run` corrects and saves it.
