#!/usr/bin/env bash
# The orchestrator's Stop hook (bin/hooks/stop-observer-disposition.sh) blocks while the observer's newest pass
# asks for a decision that observer/dispositions.md does not hold, and is quiet once the line it asked for is
# written. It gates the orchestrator's session only, once per turn, and it fails closed: a check that
# cannot run blocks too.
# Fixture: a scratch TEAM_DIR and inbox with stand-in bus listeners (argv shaped `_pump <role> <claude pid>`).
# No live team dir, no bus, no tmux, no model call.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HOOK="$repo/bin/hooks/stop-observer-disposition.sh"
CHECKER="$repo/bin/lib/observer_disposition_due.py"
S="$(mktemp -d)" || exit 1
mkdir "$S/w" || exit 1
pids=()
cleanup() { [ "${#pids[@]}" = 0 ] || kill "${pids[@]}" 2>/dev/null; wait 2>/dev/null; cd "$S" && rm -rf ./w && cd / && rmdir "$S"; }
trap cleanup EXIT
W="$S/w"
pass=0; fail=0
ok() { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
no() { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }

export TEAM_DIR="$W/team" BUS_INBOX_DIR="$W/inbox" STOP_OBSERVER_LOG="$W/gate.log"
unset OBSERVER_RENUDGE_SEC STOP_OBSERVER_MAX_AGE_S STOP_OBSERVER_CHECKER STOP_OBSERVER_TIMEOUT
OBS="$TEAM_DIR/observer"; HIST="$OBS/history.md"; DISP="$OBS/dispositions.md"
mkdir -p "$OBS" "$BUS_INBOX_DIR" "$W/fk"
printf 'import time\ntime.sleep(600)\n' > "$W/fk/bus-inbox.py"
listener() {  # <role> <claude pid>: a stand-in listener, its pid in the inbox
  python3 "$W/fk/bus-inbox.py" _pump "$1" "$2" >/dev/null 2>&1 & pids+=($!)
  echo "$! 0" > "$BUS_INBOX_DIR/$1.pid"
}
sleep 600 >/dev/null 2>&1 & CC=$!; pids+=("$CC"); export STOP_OBSERVER_CC_PID="$CC"
sleep 600 >/dev/null 2>&1 & CC2=$!; pids+=("$CC2")
listener orchestrator "$CC"; listener worker "$CC2"
for _ in $(seq 50); do grep -q _pump <<<"$(tr '\0' ' ' < "/proc/${pids[2]}/cmdline")" && break; sleep 0.1; done

NOW="$(date -u +%s)"
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
HOLD='VERDICT: team=hold models=keep host=ok flags=none'
RETIRE='VERDICT: team=retire models=keep host=ok flags=none'
# hist <age_s> <line>...: append one pass to history.md, as observer.sh writes it
hist() { local at=$((NOW - $1)); shift; { echo "=== $(iso "$at") ==="; printf '%s\n' "$@"; echo; } >> "$HIST"; }
reset() { : > "$HIST"; : > "$DISP"; }
line() { printf '%s | %s | retire the idle worker | %s\n' "$(iso $((NOW - $1)))" "${2:-ACCEPTED}" "${3:-done, handed over}" >> "$DISP"; }

run() { local in="$1"; shift
  printf '%s' "$in" | env "$@" bash "$HOOK" > "$W/out" 2> "$W/err"; rc=$?; }
quiet()   { [ "$rc" = 0 ] && [ ! -s "$W/out" ] && [ ! -s "$W/err" ]; }
# Claude Code does not count exit 2 as a block when stderr holds one of the two phrases (it takes the script for missing).
blocked() { [ "$rc" = 2 ] && [ ! -s "$W/out" ] && grep -qF "${1:-asks for a decision}" "$W/err" && ! grep -qiE "no such file|can't open" "$W/err"; }
said()    { printf 'rc=%s out=%s err=%s' "$rc" "$(head -c 300 "$W/out")" "$(head -c 400 "$W/err")"; }
# expect <blocked|quiet> <what>: run the hook with no flags on the current fixture
expect() { run '{}'; if "$1"; then ok "$2 -> $1"; else no "$2: $(said)"; fi; }

echo "1. an undecided recommendation blocks; the line the block asks for ends it"
reset; hist 5400 "$HOLD"; hist 1800 "$RETIRE" 'AUDIT-a: PASS - all jobs ran' 'AUDIT-e: FAIL - 3 commits not pushed'
stamp="$(iso $((NOW - 1800)))"
run '{"stop_hook_active":false}'
blocked && grep -qF "observer pass $stamp ran 30 min ago" "$W/err" && grep -qF 'VERDICT team=retire models=keep host=ok flags=none, FAIL on AUDIT-e' "$W/err" \
  && ok "blocks (exit 2), names the pass and what it asks" || no "$(said)"
grep -q "BLOCK pass $stamp" "$STOP_OBSERVER_LOG" && ok "the block is logged" || no "log: $(cat "$STOP_OBSERVER_LOG" 2>/dev/null)"
asked="$(grep -F ' | ACCEPTED|DECLINED | ' "$W/err")"
asked="${asked/ACCEPTED|DECLINED/ACCEPTED}"; asked="${asked/<recommendation or audit item>/retire the idle worker}"
printf '%s\n' "${asked/<why>/nothing left for it}" > "$DISP"
expect quiet "the asked line, filled in"

echo "2. what asks for a decision"
reset; hist 1800 "$HOLD" 'AUDIT-a: PASS - no FAIL in the log' 'AUDIT-i: UNKNOWN - no probe file'; expect quiet "default verdict, nothing failed"
reset; hist 1800 "$HOLD" '- **AUDIT-(e) GIT STATE: FAIL** - 3 commits not pushed'; run '{}'
blocked 'asks for a decision (FAIL on AUDIT-e)' && ok "default verdict, one failed audit item -> blocked" || no "failed audit item: $(said)"
reset; hist 1800 'VERDICT: team=hold models=keep host=ok'; expect blocked "a verdict with a field missing"
reset; hist 5400 "$RETIRE"; hist 1800 'MODEL CALL FAILED: timed out after 120s'; run '{}'
blocked "observer pass $(iso $((NOW - 5400)))" && ok "a failed model call does not hide the undecided pass before it" || no "failed call: $(said)"
reset; hist 1800 'MODEL CALL FAILED: rc=1'; expect quiet "only a failed model call"

echo "3. which line decides a pass"
P=1800; s="$(iso $((NOW - P)))"
one() { reset; hist "$P" "$RETIRE"; printf '%s\n' "$2" > "$DISP"; expect "$1" "$3"; }
one quiet   "$s | DECLINED | retire the idle worker | pinned by the operator" "a declined recommendation"
one quiet   "- ${s:0:16}Z | ACCEPTED | retire the idle worker | done" "a list item, the stamp to the minute"
one blocked "${s:0:10} | ACCEPTED | retire the idle worker | done" "a line with a date only"
one blocked "$(iso $((NOW - P - 3600))) | ACCEPTED | retire the idle worker | done" "a line with another time"
one blocked "$s | LATER | retire the idle worker | busy" "a line without ACCEPTED or DECLINED"
one blocked "$s | ACCEPTED | retire the idle worker |" "a line without a reason"
one blocked "# $s | ACCEPTED | retire the idle worker | done" "a commented line"

echo "4. a decision covers the same findings in later passes, for the observer's re-nudge window"
FE='AUDIT-e: FAIL - 3 commits not pushed'; FF='AUDIT-f: FAIL - a marker from last week'
reset; hist 3600 "$RETIRE" "$FE" "$FF"; line 3600; hist 1800 "$RETIRE" "$FE"; expect quiet "the same verdict, one of the two failures left"
hist 900 "$HOLD" "$FF"; expect quiet "the verdict back to the default, one of the old failures"
hist 600 "$RETIRE" 'AUDIT-b: FAIL - the poller is dead'; expect blocked "a failure that is new"
reset; hist 3600 "$RETIRE"; line 3600; hist 1800 'VERDICT: team=add models=keep host=ok flags=none'; expect blocked "another verdict"
reset; hist 16300 "$RETIRE"; line 16300; hist 1800 "$RETIRE"; expect blocked "the same verdict, decided over 4 h earlier"
run '{}' OBSERVER_RENUDGE_SEC=20000; quiet && ok "OBSERVER_RENUDGE_SEC sets that window" || no "window: $(said)"

echo "5. once per turn for its own reason, and only the orchestrator's session"
reset; hist 1800 "$RETIRE"
# stop_hook_active is true after a block by ANY Stop hook; $MK says that this hook blocked in this turn.
MK="$TEAM_DIR/health/stop-observer-disposition.blocked"
run '{"session_id":"x","stop_hook_active": true}'; blocked && [ -e "$MK" ] && ok "another hook blocked before: this one still blocks, once" || no "another hook's block counted as its own: $(said)"
run '{"session_id":"x","stop_hook_active": true}'; quiet && ok "still undecided after its own block -> quiet" || no "blocked again: $(said)"
run '{"stop_hook_active": false}'; blocked && ok "the next turn blocks again" || no "an old marker allowed a new turn: $(said)"
line 1800; run '{"stop_hook_active": true}'; quiet && [ ! -e "$MK" ] && ok "decided -> quiet, the marker is gone" || no "decided: $(said), marker $(ls "$TEAM_DIR/health" 2>&1)"
mkdir -p "$W/t4/observer"; cp "$HIST" "$W/t4/observer/"; : > "$W/t4/health"     # no marker can be written: health/ is a file
run '{}' TEAM_DIR="$W/t4"; blocked && ok "marker not writable, first turn end -> blocked" || no "no marker: $(said)"
run '{"stop_hook_active": true}' TEAM_DIR="$W/t4"; quiet && ok "marker not writable, continued turn -> quiet" || no "no marker held the turn: $(said)"
grep -q 'stop-observer-disposition.blocked cannot be written: allowed (fail open)' "$STOP_OBSERVER_LOG" && ok "logged as a fail-open skip" || no "no fail-open line: $(tail -2 "$STOP_OBSERVER_LOG")"
: > "$DISP"
run '{"stop_hook_active":false,"last_assistant_message":"I set \"stop_hook_active\": true there"}'; blocked && ok "the same words inside the message text do not count" || no "message text read as the flag: $(said)"
run '{}' STOP_OBSERVER_CC_PID="$CC2"; quiet && ok "another role's session -> quiet" || no "gated a worker: $(said)"
run '{}' STOP_OBSERVER_CC_PID="$$"; quiet && ok "a claude with no listener (claude -p) -> quiet" || no "gated an unrelated claude: $(said)"
run '{}' STOP_OBSERVER_CC_PID=-1; quiet && ok "no claude above the hook -> quiet" || no "gated a plain shell: $(said)"
run '{}' BUS_INBOX_DIR="$W/none"; quiet && ok "no inbox -> quiet" || no "no inbox: $(said)"
# No seam: the hook finds the claude above it by itself (a shell whose argv0 is claude), and the listener names it.
mkdir "$W/inbox2"
( exec -a claude bash -c 'echo $$ > "$1/cc"; for _ in $(seq 100); do [ -s "$1/inbox2/orchestrator.pid" ] && break; sleep 0.1; done
    printf "{}" | env -u STOP_OBSERVER_CC_PID BUS_INBOX_DIR="$1/inbox2" bash "$2" 2> "$1/err"; echo $? > "$1/rc"' x "$W" "$HOOK" ) & e2e=$!
for _ in $(seq 50); do [ -s "$W/cc" ] && break; sleep 0.1; done
python3 "$W/fk/bus-inbox.py" _pump orchestrator "$(cat "$W/cc")" >/dev/null 2>&1 & pids+=($!); p=$!
for _ in $(seq 50); do grep -q _pump <<<"$(tr '\0' ' ' < "/proc/$p/cmdline")" && break; sleep 0.1; done
echo "$p 0" > "$W/inbox2/orchestrator.pid"; wait "$e2e"
rc="$(cat "$W/rc" 2>/dev/null)"; : > "$W/out"
blocked && ok "the session is found by its process tree -> blocked" || no "process tree: $(said)"

echo "6. what is not judged"
run '{}' STOP_OBSERVER_MAX_AGE_S=600; quiet && ok "a pass over the maximum age -> quiet" || no "judged a stale pass: $(said)"
reset; hist 90000 "$RETIRE"; expect quiet "a pass over a day old"
: > "$HIST"; expect quiet "no pass yet"
run '{}' TEAM_DIR="$W/none"; quiet && ok "no observer history in this run -> quiet" || no "no history: $(said)"
run '{}' -u TEAM_DIR; quiet && ok "no TEAM_DIR -> quiet" || no "no TEAM_DIR: $(said)"

echo "7. fail closed: a check that cannot run blocks, once, and says what to repair"
closed() { local what="$1"; shift; local t0=$SECONDS; run '{}' "$@"
  if blocked 'could not run' && [ $((SECONDS - t0)) -le 5 ]; then ok "$what -> blocked"; else no "$what: $(said)"; fi
  run '{"stop_hook_active":true}' "$@"; quiet || no "$what: blocked twice in a row: $(said)"; }
reset; hist 1800 "$HOLD"     # a healthy check would allow this one
expect quiet "control: the same fixture with the real checker"
closed "checker missing" STOP_OBSERVER_CHECKER="$W/none.py"
printf 'raise SystemExit(1/0)\n' > "$W/fk/crash.py";   closed "checker crashes" STOP_OBSERVER_CHECKER="$W/fk/crash.py"
grep -q 'the check failed: .*crash.py ended with exit code 1' "$STOP_OBSERVER_LOG" && ok "the crash is logged" || no "crash not logged"
printf 'import time\ntime.sleep(30)\n' > "$W/fk/hang.py"; closed "checker hangs" STOP_OBSERVER_CHECKER="$W/fk/hang.py" STOP_OBSERVER_TIMEOUT=1
printf 'print("maybe")\n' > "$W/fk/odd.py";            closed "unknown verdict" STOP_OBSERVER_CHECKER="$W/fk/odd.py"
printf 'pass\n' > "$W/fk/mute.py";                     closed "empty verdict" STOP_OBSERVER_CHECKER="$W/fk/mute.py"
printf 'print("due 2026-01-31T09:00:00Z soon x")\n' > "$W/fk/badage.py"; closed "a due line that does not parse" STOP_OBSERVER_CHECKER="$W/fk/badage.py"
mkdir "$W/nopy"; printf '#!/usr/bin/env bash\nexit 127\n' > "$W/nopy/python3"; chmod +x "$W/nopy/python3"
closed "no working python3" PATH="$W/nopy:$PATH"
mkdir "$W/bin"; for t in bash cat dirname stat mv date mkdir tr head cut awk timeout; do ln -s "$(command -v "$t")" "$W/bin/$t"; done
closed "no python3 at all" PATH="$W/bin"
grep -qi 'no such file' "$STOP_OBSERVER_LOG" && ok "what the checker's start said is in the log" || no "log: $(tail -3 "$STOP_OBSERVER_LOG")"
printf '%s\n' "print(\"can't open x: No such file\")" > "$W/fk/phrase.py"; closed "an unknown verdict with the two phrases" STOP_OBSERVER_CHECKER="$W/fk/phrase.py"
closed "the log cannot be written" STOP_OBSERVER_LOG=/proc/none/gate.log STOP_OBSERVER_CHECKER="$W/fk/crash.py"
mkdir -p "$W/t2/observer/history.md"; closed "history.md cannot be read" TEAM_DIR="$W/t2"
mkdir -p "$W/t3/observer/dispositions.md"; hist 1800 "$RETIRE"; cp "$HIST" "$W/t3/observer/history.md"
closed "dispositions.md cannot be read" TEAM_DIR="$W/t3"
printf 'import runpy, sys\nprint("DeprecationWarning: x", file=sys.stderr)\nsys.argv[0] = %s\nrunpy.run_path(sys.argv[0], run_name="__main__")\n' "'$CHECKER'" > "$W/fk/warn.py"
run '{}' STOP_OBSERVER_CHECKER="$W/fk/warn.py"; blocked && ok "a warning on stderr does not hide the verdict" || no "warning: $(said)"

echo "8. the checker: the observer's own reading of a verdict, and a long history"
. "$repo/bin/lib/observer-nudge.sh"
for v in 'VERDICT: team=hold models=keep host=ok flags=none' '**verdict: Team=ADD models=up host=grow flags=issue**' 'VERDICT: models=down team=hold' \
         'HEADLINE: team=retire soon' 'no tokens at all'; do
  sig="$(printf '%s\n' "$v" | _verdict_sig)"; reset; hist 1800 "$v"; got="$(python3 "$CHECKER" "$TEAM_DIR")"
  IFS='|' read -r t m h f <<< "$sig"
  if [ "$sig" = 'hold|keep|ok|none' ]; then want="ok $(iso $((NOW - 1800))) nothing-asked"; else want="VERDICT team=$t models=$m host=$h flags=$f"; fi
  [[ "$got" == *"$want" ]] && ok "agrees with observer-nudge.sh on '$v'" || no "'$v': checker '$got', observer '$sig'"
done
reset; hist 5400 "$RETIRE"
python3 -c 'print("\n".join("evidence line %d of an old pass, long enough to fill the file quickly" % i for i in range(60000)))' >> "$HIST"
echo >> "$HIST"; hist 1800 "$RETIRE"
t0=$(date +%s%N); got="$(python3 "$CHECKER" "$TEAM_DIR")"; ms=$(( ($(date +%s%N) - t0) / 1000000 ))
[[ "$got" == "due $(iso $((NOW - 1800))) "* ]] && [ "$ms" -lt 2000 ] && ok "a $(( $(stat -c %s "$HIST") / 1048576 )) MB history: ${ms} ms" || no "long history: '$got' ${ms} ms"

echo
echo "stop-observer-disposition: $pass passed, $fail failed"
[ "$fail" = 0 ]
