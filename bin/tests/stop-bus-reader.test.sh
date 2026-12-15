#!/usr/bin/env bash
# The Stop hook blocks a team role whose bus reader is unarmed or whose listener is
# dead, once per turn whatever another Stop hook did, and allows everything else (armed reader, non-team session, a
# hanging status call).
# Fixture: a scratch inbox dir with a FAKE pump and client (argv shaped like the real ones, so the real
# bus-inbox.py `status` judges them) and a fake tmux on PATH. No live role's inbox, no live tmux, no bus.
set -u
repo="$(cd "$(dirname "$0")/../.." && pwd)"
HOOK="${STOP_HOOK:-$repo/bin/hooks/stop-bus-reader.sh}"
W="$(mktemp -d)"; export NOTIFY_SINK="$W/notify.sink" WATCH_ALERT_SINK="$W/watch.sink"
pids=""
cleanup() { for p in $pids; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; rm -rf -- "$W"; }
trap cleanup EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "  PASS  $1"; }
no() { fail=$((fail+1)); echo "  FAIL  $1"; }
LIVE_MSGS="$HOME/.claude/data/inter-session/messages.log"; live0="$(wc -l < "$LIVE_MSGS" 2>/dev/null || echo 0)"

export TEAM_DIR="$W/team" BUS_INBOX_DIR="$W/inbox" TEAM_SESSION="orch-test"
mkdir -p "$TEAM_DIR" "$BUS_INBOX_DIR" "$W/fk" "$W/bin"
LOGF="$W/stop.log"; export STOP_BUS_READER_LOG="$LOGF"
printf 'import time\ntime.sleep(600)\n' > "$W/fk/bus-inbox.py"; cp "$W/fk/bus-inbox.py" "$W/fk/client.py"
# every background fixture is off stdout: a survivor holding the pipe would hang `suite | grep`
sleep 600 >/dev/null 2>&1 & CC=$!; pids="$pids $CC"
python3 "$W/fk/bus-inbox.py" _pump rolex "$CC" >/dev/null 2>&1 & PUMP=$!; pids="$pids $PUMP"
python3 "$W/fk/client.py" --name rolex >/dev/null 2>&1 & CLI=$!; pids="$pids $CLI"
echo "$PUMP $CLI" > "$BUS_INBOX_DIR/rolex.pid"; : > "$BUS_INBOX_DIR/rolex.log"
# fake tmux: `display` prints "$FAKE_TMUX_OUT"; `list-panes` prints "$FAKE_TMUX_PANES" (index id; default one pane %1)
cat > "$W/bin/tmux" <<'TMUX'
#!/usr/bin/env bash
case "$1" in
  display) printf '%s\n' "${FAKE_TMUX_OUT:-}" ;;
  list-panes) printf '%b\n' "${FAKE_TMUX_PANES:-0 %1}" ;;
esac
TMUX
chmod +x "$W/bin/tmux"
# DETACHED stand-ins (parent re-assigned, no claude above them): the role's OWN claude for the window fallback.
# A plain `sleep &` here sits under whatever claude runs this suite and would read as NESTED.
detached() { local f="$W/det.$1"; shift
  ( setsid "$@" >/dev/null 2>&1 < /dev/null & echo $! > "$f" ) ; sleep 0.3; cat "$f"; }
DCC="$(detached cc sleep 600)"; pids="$pids $DCC"
# llm-judge.sh / observer.sh shape: `claude -p --model <m>`, detached
printf 'import time\ntime.sleep(600)\n' > "$W/fk/claude-shape.py"
PCC="$(detached p python3 "$W/fk/claude-shape.py" -p --model x)"; pids="$pids $PCC"
# NESTED: a process under a fake claude (argv0 named claude)
# the REAL interpreter: with a python3 shim earlier on PATH (pyenv, a test harness), a claude linked to the shim
# runs as the shim's interpreter, not as claude, and the nested row passes only when a real claude sits above the suite
ln -s "$(python3 -c 'import os, sys; print(os.path.realpath(sys.executable))')" "$W/fk/claude"
"$W/fk/claude" -c 'import os,subprocess,sys,time; p=subprocess.Popen(["sleep","600"]); open(sys.argv[1]+".tmp","w").write(str(p.pid)); os.rename(sys.argv[1]+".tmp",sys.argv[1]); time.sleep(600)' "$W/nested.pid" >/dev/null 2>&1 & FCL=$!; pids="$pids $FCL"
for _ in $(seq 100); do [ -s "$W/nested.pid" ] && break; sleep 0.1; done
NCC="$(cat "$W/nested.pid" 2>/dev/null)"; pids="$pids $NCC"
sleep 0.5

# run_hook <stdin-json> [VAR=val ...]: stdout to $W/out, rc to $rc, duration to $dt
# env options (-u) and assignments in "$@" follow the defaults below, so a case can override or unset them.
export PATH="$W/bin:$PATH" STOP_BUS_READER_CC_PID="$CC"
run_hook() { local in="$1"; shift; local t0=$SECONDS
  printf '%s' "$in" | env -u TMUX_PANE "$@" bash "$HOOK" > "$W/out" 2>"$W/err"; rc=$?; dt=$((SECONDS - t0)); }
blocked() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("decision")=="block" else 1)' "$W/out" 2>/dev/null; }

echo "== 1. live listener, no reader: BLOCK =="
run_hook '{"stop_hook_active":false}'
[ "$rc" = 0 ] && ok "exit 0 (the verdict is the JSON, not the exit code)" || no "rc=$rc"
blocked && ok "decision=block" || no "not blocked: $(cat "$W/out" "$W/err")"
/usr/bin/grep -q 'not armed' "$W/out" && /usr/bin/grep -q 'bus-inbox.py wait rolex 7200' "$W/out" \
  && ok "the reason names the arm command for this role" || no "reason: $(cat "$W/out")"
/usr/bin/grep -q 'rolex BLOCK reader=none' "$LOGF" && ok "logged" || no "no log line"

echo "== 1b. the block holds when the python that prints its JSON fails =="
# fakepy <dir> <rc> <glob>: a python3 that exits <rc> with no output when its arguments match <glob>, else the real one
fakepy() { mkdir -p "$1"; printf '#!/usr/bin/env bash\ncase "$*" in %s) exit %s ;; esac\nexec %q "$@"\n' "$3" "$2" "$(command -v python3)" > "$1/python3"; chmod +x "$1/python3"; }
for k in 1 0; do
  fakepy "$W/fk$k" "$k" '*decision*block*'
  run_hook '{"stop_hook_active":false}' PATH="$W/fk$k:$PATH"
  [ "$rc" = 2 ] && /usr/bin/grep -q 'not armed' "$W/err" && ok "the JSON python exits $k with no output: exit 2, the reason on stderr" \
    || no "JSON python exit $k: rc=$rc out=$(cat "$W/out") err=$(head -c 200 "$W/err")"
done

echo "== 2. reader armed: allow =="
# ONE process holds the reader lock (flock(1) would fork a sleep that outlives a kill of flock)
( exec 9>"$BUS_INBOX_DIR/rolex.lock.reader"; flock 9; exec sleep 600 ) >/dev/null 2>&1 & RD=$!; pids="$pids $RD"; sleep 0.5
run_hook '{}'
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "armed reader: no output, exit 0" || no "rc=$rc out=$(cat "$W/out")"
kill "$RD" 2>/dev/null; wait "$RD" 2>/dev/null; sleep 0.3
run_hook '{}'; blocked && ok "CONTROL: reader released -> blocks again" || no "control did not block"

echo "== 3. blocks once for its own reason; another Stop hook's block is not its own =="
# stop_hook_active is true after a block by ANY Stop hook; $MK says that this hook blocked in this turn.
MK="$TEAM_DIR/health/stop-bus-reader.rolex.blocked"
armed() { ( exec 9>"$BUS_INBOX_DIR/rolex.lock.reader"; flock 9; exec sleep 600 ) >/dev/null 2>&1 & RD=$!; pids="$pids $RD"; sleep 0.5; }
unarmed() { kill "$RD" 2>/dev/null; wait "$RD" 2>/dev/null; sleep 0.3; }
quiet() { [ "$rc" = 0 ] && [ ! -s "$W/out" ] && [ ! -s "$W/err" ]; }
said() { printf 'rc=%s out=%s err=%s' "$rc" "$(cat "$W/out")" "$(cat "$W/err")"; }
armed; run_hook '{"stop_hook_active":false}'
quiet && [ ! -e "$MK" ] && ok "reader armed at the first turn end: allowed, no marker" || no "armed: $(said), marker $(ls "$TEAM_DIR/health" 2>&1)"
unarmed; run_hook '{"stop_hook_active":true}'
blocked && [ -e "$MK" ] && ok "another hook blocked, the reader has returned meanwhile: blocked, marker written" || no "not blocked after another hook's block: $(said)"
run_hook '{"stop_hook_active":true}'; quiet && ok "still not armed after its own block: allowed" || no "blocked twice: $(said)"
/usr/bin/grep -q 'rolex already blocked in this turn: allowed' "$LOGF" && ok "logged" || no "no log line"
run_hook '{"stop_hook_active":false}'; blocked && ok "the next turn blocks again" || no "an old marker allowed a new turn: $(said)"
armed; run_hook '{"stop_hook_active":true}'
quiet && [ ! -e "$MK" ] && ok "armed after the block: allowed, the marker is gone" || no "armed after the block: $(said), marker $(ls "$TEAM_DIR/health" 2>&1)"
unarmed
run_hook '{"stop_hook_active":false,"last_assistant_message":"I set \"stop_hook_active\": true there"}'
run_hook '{"stop_hook_active":false,"last_assistant_message":"I set \"stop_hook_active\": true there"}'
blocked && ok "the same words inside the message text do not count" || no "message text read as the flag: $(said)"
# No marker can be written: health/ is a file. The first turn end blocks, a continued one never does.
mkdir -p "$W/nomark"; : > "$W/nomark/health"
run_hook '{"stop_hook_active":false}' TEAM_DIR="$W/nomark"; blocked && ok "marker not writable, first turn end: blocked" || no "nomark: $(said)"
run_hook '{"stop_hook_active":true}' TEAM_DIR="$W/nomark"; quiet && ok "marker not writable, continued turn: allowed" || no "nomark held the turn: $(said)"
/usr/bin/grep -q 'stop-bus-reader.rolex.blocked cannot be written: allowed (fail open)' "$LOGF" && ok "logged as a fail-open skip" || no "no fail-open line: $(tail -2 "$LOGF")"

echo "== 4. status hangs: fail open within the timeout =="
printf 'import time\ntime.sleep(30)\n' > "$W/fk/hang.py"
run_hook '{}' STOP_BUS_READER_BUS_INBOX="$W/fk/hang.py" STOP_BUS_READER_TIMEOUT=2
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "hanging status: allowed" || no "rc=$rc out=$(cat "$W/out")"
[ "$dt" -le 4 ] && ok "returned in ${dt}s (timeout 2 s)" || no "took ${dt}s"
/usr/bin/grep -q 'status timed out after 2s' "$LOGF" && ok "logged as a timeout" || no "no timeout log line"
printf 'import sys\nsys.exit(7)\n' > "$W/fk/err.py"
run_hook '{}' STOP_BUS_READER_BUS_INBOX="$W/fk/err.py"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "erroring status (rc 7): allowed, fail open" || no "rc=$rc out=$(cat "$W/out")"

echo "== 5. not a team role: allow =="
run_hook '{}' STOP_BUS_READER_CC_PID=999999999
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "no pump for this session, no pane: allowed" || no "rc=$rc out=$(cat "$W/out")"
run_hook '{}' -u TEAM_DIR
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "no TEAM_DIR (a session outside any team run): allowed" || no "rc=$rc out=$(cat "$W/out")"
run_hook '{}' STOP_BUS_READER_CC_PID=999999999 TMUX_PANE=%1 FAKE_TMUX_OUT="other-sess rolex"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "a pane in another tmux session: allowed" || no "rc=$rc out=$(cat "$W/out")"
run_hook '{}' STOP_BUS_READER_CC_PID=999999999 TMUX_PANE=%1 FAKE_TMUX_OUT="orch-test shell"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "a team-session window with no inbox (not a role): allowed" || no "rc=$rc out=$(cat "$W/out")"

echo "== 6. the window fallback names the role only for the role's own claude =="
fx="$(tr '\0' ' ' < "/proc/$DCC/cmdline")"; ppid_d="$(awk '{print $4}' "/proc/$DCC/stat")"
# detached: it leads its own session and no claude is above it. Its parent is init, or the nearest child
# subreaper (systemd --user, a container init, WSL's per-session /init, this suite's shell), so ppid is not checked.
# "claude" is judged by argv0, the hook's own rule (claude_at_or_above): the stand-ins run as `exec -a claude`.
anc_d=""; a_d="$DCC"; for _ in $(seq 1 64); do a_d="$(awk '/^PPid:/ {print $2}' "/proc/$a_d/status" 2>/dev/null)"
  case "$a_d" in ''|0) break ;; esac; a0="$(tr '\0' '\n' 2>/dev/null < "/proc/$a_d/cmdline" | head -1)"; anc_d="$anc_d $a_d:${a0##*/}"; done
[ "$(ps -o sid= -p "$DCC" | tr -d ' ')" = "$DCC" ] && ! /usr/bin/grep -qE ':claude(-[^ ]*)?( |$)' <<<"$anc_d" \
  && ok "fixture: the detached stand-in is detached (own session, no argv0 claude above it; ppid $ppid_d)" \
  || no "fixture: detached cc not detached (sid $(ps -o sid= -p "$DCC" | tr -d ' '), ancestors pid:argv0:$anc_d)"
W6=(TMUX_PANE=%1 FAKE_TMUX_OUT="orch-test rolex")
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "listener ALIVE for another claude, this one named only by the window: allowed" || no "rc=$rc out=$(cat "$W/out")"
/usr/bin/grep -q 'another claude owns it' "$LOGF" && ok "logged as owned by another claude" || no "no owner log line"
kill "$PUMP" 2>/dev/null; wait "$PUMP" 2>/dev/null; sleep 0.3
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && blocked && ok "listener DEAD, the role's own claude (first pane, not nested, not -p): decision=block" || no "rc=$rc out=$(cat "$W/out") err=$(cat "$W/err")"
/usr/bin/grep -q 'DEAD' "$W/out" && /usr/bin/grep -q 'bus-inbox.py start rolex' "$W/out" && /usr/bin/grep -q 'wait rolex 7200' "$W/out" \
  && ok "the reason gives start, then arm" || no "reason: $(cat "$W/out")"
run_hook '{}' STOP_BUS_READER_CC_PID="$PCC" "${W6[@]}"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "a claude -p --model (llm-judge.sh shape) in the role's pane: allowed" || no "rc=$rc out=$(cat "$W/out")"
fk0="$(tr '\0' '\n' < "/proc/$FCL/cmdline" 2>/dev/null | head -1)"
[ -n "$NCC" ] && [ "${fk0##*/}" = claude ] && ok "fixture: the nested stand-in's parent runs as claude ($fk0)" \
  || no "fixture: nested pid '${NCC}', parent argv0 '$fk0' (not claude: the row below would pass only by a claude above the suite)"
run_hook '{}' STOP_BUS_READER_CC_PID="$NCC" "${W6[@]}"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "a claude nested under another claude: allowed" || no "rc=$rc out=$(cat "$W/out")"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}" FAKE_TMUX_PANES='0 %0\n1 %1'
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "a claude in the window's SECOND pane: allowed" || no "rc=$rc out=$(cat "$W/out")"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "dead listener and no pane: cannot name the role, allowed" || no "rc=$rc out=$(cat "$W/out")"

echo "== 6b. a repo path with a space is quoted in the instruction =="
SP="$W/sp ace"; mkdir -p "$SP/bin/hooks"; cp "$HOOK" "$SP/bin/hooks/"
printf '{}' | env -u TMUX_PANE STOP_BUS_READER_CC_PID="$DCC" STOP_BUS_READER_BUS_INBOX="$repo/bin/bus-inbox.py" "${W6[@]}" bash "$SP/bin/hooks/stop-bus-reader.sh" > "$W/out" 2>&1
/usr/bin/grep -qF 'sp\\ ace/bin/bus-inbox.py start rolex' "$W/out" && ok "the path is shell-quoted" || no "unquoted: $(cat "$W/out")"

echo "== 6c. the audit log is capped =="
head -c 300 /dev/zero | tr '\0' x > "$W/cap.log"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}" STOP_BUS_READER_LOG="$W/cap.log" STOP_BUS_READER_LOG_MAX=200
[ -f "$W/cap.log.1" ] && [ "$(stat -c %s "$W/cap.log.1")" = 300 ] && [ "$(stat -c %s "$W/cap.log")" -lt 200 ] \
  && ok "over the cap: moved to .1, a fresh log started" || no "cap: $(ls -l "$W"/cap.log*)"

echo "== 6d. a pidfile whose pump has exited: no bash error on stderr =="
sleep 0 & GONE=$!; wait "$GONE" 2>/dev/null
echo "$GONE $GONE" > "$BUS_INBOX_DIR/gone.pid"
[ ! -e "/proc/$GONE" ] && ok "fixture: the pidfile's pump $GONE has exited" || no "fixture: pid $GONE still exists"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ ! -s "$W/err" ] && ok "a vanished pump leaves stderr empty" || no "stderr: $(cat "$W/err")"
rm -f -- "$BUS_INBOX_DIR/gone.pid"

echo "== 6e. a deliberate disconnect (marker file) is not a dead listener =="
: > "$BUS_INBOX_DIR/rolex.disconnected"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && ok "listener dead after a marked disconnect: allowed" || no "rc=$rc out=$(cat "$W/out")"
grep -q 'rolex listener dead after a deliberate disconnect' "$LOGF" && ok "logged as a deliberate disconnect" || no "no disconnect log line"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && [ ! -s "$W/out" ] && [ -f "$BUS_INBOX_DIR/rolex.disconnected" ] \
  && ok "the next turn end is allowed too; the marker stays while the listener is dead" || no "second turn end: rc=$rc out=$(cat "$W/out")"
python3 "$W/fk/bus-inbox.py" _pump rolex "$CC" >/dev/null 2>&1 & PUMP2=$!; pids="$pids $PUMP2"
python3 "$W/fk/client.py" --name rolex >/dev/null 2>&1 & CLI2=$!; pids="$pids $CLI2"
echo "$PUMP2 $CLI2" > "$BUS_INBOX_DIR/rolex.pid"; sleep 0.5
run_hook '{}'
blocked && [ ! -e "$BUS_INBOX_DIR/rolex.disconnected" ] && [ -f "$BUS_INBOX_DIR/rolex.disconnected.cleared" ] \
  && ok "listener back: reader=none blocks, the marker is cleared" || no "after reconnect: out=$(cat "$W/out"), marker $(ls "$BUS_INBOX_DIR" | tr '\n' ' ')"
kill "$PUMP2" 2>/dev/null; wait "$PUMP2" 2>/dev/null; sleep 0.3
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && blocked && ok "a later death with no new marker: decision=block" || no "rc=$rc out=$(cat "$W/out")"

echo "== 6f. bus-inbox.py start removes the marker, so a failed start is blocked again =="
# The real bus-inbox.py, refused before it spawns anything (no Claude Code owner): a reconnect that fails,
# or a new role under a retired role's name, must not inherit the old marker. BUS_INBOX_SRC: red-first runs.
: > "$BUS_INBOX_DIR/rolex.disconnected"
sout="$(BUS_INBOX_CC_PID=-1 python3 "${BUS_INBOX_SRC:-$repo/bin/bus-inbox.py}" start rolex 2>&1)"; src=$?
[ "$src" = 1 ] && [ ! -e "$BUS_INBOX_DIR/rolex.disconnected" ] \
  && ok "a start that fails (rc 1) leaves no marker" || no "start rc=$src, marker $(ls "$BUS_INBOX_DIR" | tr '\n' ' '): $sout"
run_hook '{}' STOP_BUS_READER_CC_PID="$DCC" "${W6[@]}"
[ "$rc" = 0 ] && blocked && grep -q 'bus-inbox.py start rolex' "$W/out" \
  && ok "the dead listener after that start: decision=block" || no "rc=$rc out=$(cat "$W/out")"

echo "== 7. nothing reached a live channel =="
[ ! -s "$NOTIFY_SINK" ] && [ ! -s "$WATCH_ALERT_SINK" ] && ok "sinks empty" || no "a sink was written"
[ "$(wc -l < "$LIVE_MSGS" 2>/dev/null || echo 0)" -ge "$live0" ] && ! tail -n +"$((live0+1))" "$LIVE_MSGS" 2>/dev/null | /usr/bin/grep -q rolex \
  && ok "the live bus holds no rolex line" || no "rolex reached the live bus"

echo
echo "stop-bus-reader: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
