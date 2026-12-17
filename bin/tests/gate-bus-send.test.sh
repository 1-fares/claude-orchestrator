#!/usr/bin/env bash
# gate-bus-send.test.sh: bin/hooks/gate-bus-send.sh (bin/lib/gate_bus_send.py) and bin/status-line.sh.
#   Gate: a worker's progress line to the orchestrator (status, started, ack, release, grant) is refused, in the forms
#   a model writes a send in; `status: <role> ready`, BORN-CORRUPT, done:, question:, blocked:, answer:, other
#   recipients, file pointers and run-time texts pass; the orchestrator itself and a session with no role are not
#   gated by that rule; malformed input, a missing lib and a timeout fail open, logged. The orchestrator's raw "dispatch" line is refused (bin/dispatch.sh is
#   the path).
#   status-line.sh: writes "<UTC> <role> <text>" to $TEAM_DIR/status/<role>.log, names the role from TEAM_ROLE or an
#   ancestor in $TEAM_DIR/active, refuses without one, flattens newlines, rotates past the cap; --latest and --tail read.
# Pure: hook payloads on stdin and a scratch TEAM_DIR at one literal path; no tmux, no bus.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
G="$repo/bin/hooks/gate-bus-send.sh"
SL="$repo/bin/status-line.sh"
rm -rf /tmp/gate-bus-send-test
mkdir -p /tmp/gate-bus-send-test/team
trap 'rm -rf /tmp/gate-bus-send-test' EXIT
export TEAM_DIR=/tmp/gate-bus-send-test/team
unset TEAM_ROLE
fail=0; n=0
ok() { n=$((n+1)); printf '  ok   %s\n' "$1"; }
bad() { n=$((n+1)); fail=1; printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
S='python3 ~/.claude/skills/is/bin/send.py'
gate() { # gate <role> <command> -> rc; stderr in $err
  local payload; payload="$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$2")"
  err="$(printf '%s' "$payload" | TEAM_ROLE="$1" bash "$G" 2>&1 >/dev/null)"
}
refused() { gate "$1" "$2"; if [ $? = 2 ]; then ok "refused ($1): $3"; else bad "should be refused ($1): $3" "$2"; fi; }
passes() { gate "$1" "$2"; local rc=$?; if [ $rc = 0 ]; then ok "passes ($1): $3"; else bad "should pass ($1): $3" "rc=$rc $err"; fi; }

echo "1. progress lines to the orchestrator are refused"
refused implementer1 "$S --to orchestrator --text 'status: parser half done'" "status:"
refused implementer1 "$S --to orchestrator --text 'Started U3 at 10:02Z'" "started, any case"
refused tester1 "$S --to orchestrator --text 'ack, on it'" "ack"
refused tester1 "$S --to orchestrator --text 'acknowledged'" "acknowledged"
refused devops "$S --to orchestrator --text 'RELEASE slot 1'" "RELEASE"
refused devops "$S --to orchestrator --text 'granted, go'" "granted"
refused implementer1 "$S --to=orch --text='status: x'" "--opt=value forms, a prefix of the name"
refused implementer1 "$S --all --text 'status: build is green'" "a broadcast includes the orchestrator"
refused implementer1 "cd /x && $S --to orchestrator --text \"  'status: quoted twice'\"" "after && and with leading quotes"
refused implementer1 "M='status: from a variable'; $S --to orchestrator --text \"\$M\"" "a variable assigned in the same command"
refused implementer1 "timeout 30 env -u X $S --to orchestrator --text 'status: wrapped'" "through timeout and env"
refused implementer1 "echo \$($S --to orchestrator --text 'status: in a substitution')" "inside \$(...)"
refused implementer1 "bash -c \"$S --to orchestrator --text 'status: via bash -c'\"" "inside bash -c"
refused implementer1 "cd /x
$S --to orchestrator --text 'status: second line'" "on a line of its own"
refused implementer1 "M='status: x'
$S --to orchestrator --text \"\$M\"" "a variable assigned on the line before"
refused implementer1 "# it's the first step
$S --to orchestrator --text 'status: x'" "after a comment with an apostrophe"
refused implementer1 "a=\"\$(sed 's/\"//g' x)\"; $S --to orchestrator --text 'status: x'; b=\"\$(sed 's/\"//g' y)\"" "between two quoted \$(...) with a quote in them"
refused implementer1 "a=\"\`sed 's/\"//g' x\`\"; $S --to orchestrator --text 'status: x'; b=\"\`sed 's/\"//g' y\`\"" "the same with backticks"
refused implementer1 "bash <<'EOF'
$S --to orchestrator --text 'status: x'
EOF" "a heredoc that a shell reads"
refused implementer1 "python3 -u \$ORCH_HOME/bin/bus-send.py --name x --to orchestrator --text 'status: daemon form'" "bus-send.py"
case "$err" in *"status-line.sh"*"Nothing in this Bash call was run"*) ok "the refusal names status-line.sh and says nothing ran" ;; *) bad "refusal text" "$err" ;; esac

echo "2. what passes"
passes implementer1 "$S --to orchestrator --text 'status: implementer1 ready'" "own ready line"
passes implementer1 "$S --to orchestrator --text 'status: implementer1 BORN-CORRUPT, retire+respawn me'" "own BORN-CORRUPT line"
refused implementer1 "$S --to orchestrator --text 'status: implementer1 ready, starting U4 now'" "a ready line with more after it"
refused implementer1 "$S --to orchestrator --text 'status: tester1 ready'" "another role's ready line"
passes implementer1 "$S --to orchestrator --text 'done: U3 verified, log at x'" "done:"
passes implementer1 "$S --to orchestrator --text 'question: drop the column?'" "question:"
passes implementer1 "$S --to orchestrator --text 'blocked: no test database'" "blocked:"
passes implementer1 "$S --to orchestrator --text 'answer: yes'" "answer:"
passes implementer1 "$S --to orchestrator --text 'statusline helper merged'" "the word must end (statusline)"
passes implementer1 "$S --to tester1 --text 'status: ready for you'" "another recipient"
passes implementer1 "$S --to orchestrator --file /tmp/report.md" "a file pointer"
passes implementer1 "$S --to orchestrator --text \"\$(cat /tmp/msg)\"" "a text built at run time"
passes implementer1 "echo send.py --to orchestrator --text status" "send.py only as an echo argument"
passes implementer1 "cat > /tmp/run.sh <<'EOF'
$S --to orchestrator --text 'status: x'
EOF" "a heredoc written to a file"
passes implementer1 "$S --to orchestrator --text \"done: U3
status: is in the log\"" "a message of two lines"
passes implementer1 "a=\"\$(echo \"$S --to orchestrator --text status\")\"" "a send quoted inside a quoted \$(...)"
passes orchestrator "$S --to implementer1 --text 'status: anyone?'" "the orchestrator is not gated by this rule"
passes "" "$S --to orchestrator --text 'status: x'" "no team role"
r="$(printf '{not json' | TEAM_ROLE=implementer1 bash "$G" 2>/dev/null; echo "rc=$?")"; [ "$r" = rc=0 ] && ok "malformed input fails open" || bad "malformed input" "$r"
gate implementer1 "$S --to orchestrator --text 'status: unbalanced"; [ $? = 0 ] && ok "unbalanced quotes fail open" || bad "unbalanced quotes"
SK="$TEAM_DIR/health/gate-failopen-skips.log"
[ ! -e "$SK" ] && ok "nothing in the fail-open log so far" || bad "fail-open log" "$(cat "$SK")"
r="$(printf '{not json, send.py' | TEAM_ROLE=implementer1 bash "$G" 2>/dev/null; echo "rc=$?")"
[ "$r" = rc=0 ] && grep -q 'bus send gate: check progress and dispatch lines not applied (fail open): exit 3: JSONDecodeError' "$SK" 2>/dev/null &&
  ok "input the check cannot read: allowed, one line in the fail-open log" || bad "unreadable input" "$r $(cat "$SK" 2>&1)"
C=/tmp/gate-bus-send-test/c/bin; mkdir -p "$C/hooks" "$C/lib"; cp "$G" "$C/hooks/"; cp "$repo/bin/lib/hook-py.sh" "$C/lib/"
copy() { printf '{"tool_name":"Bash","tool_input":{"command":"send.py"}}' | TEAM_ROLE=implementer1 GATE_PY_TIMEOUT=1 bash "$C/hooks/gate-bus-send.sh" >/dev/null 2>&1; }
copy; [ $? = 0 ] && grep -q 'gate_bus_send.py is missing' "$SK" && ok "no lib: allowed and logged" || bad "no lib" "$(tail -1 "$SK")"
: > "$C/lib/gate_bus_send.py"; : > "$SK"
copy; [ $? = 0 ] && grep -q 'gate_bus_send.py is missing, empty or cut short' "$SK" && ok "an empty lib: allowed and logged" || bad "empty lib" "$(tail -1 "$SK")"
head -n 60 "$repo/bin/lib/gate_bus_send.py" > "$C/lib/gate_bus_send.py"; : > "$SK"
copy; [ $? = 0 ] && grep -q 'gate_bus_send.py is missing, empty or cut short' "$SK" && ok "a cut-short lib: allowed and logged" || bad "cut-short lib" "$(tail -1 "$SK")"
# A complete lib is not cut short because of how its last line ends.
progress="$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$S --to orchestrator --text 'status: x'")"
for c in "blank lines after the end line" "CRLF line ends" "spaces and a tab after the end line"; do
  case "$c" in
    b*) { cat "$repo/bin/lib/gate_bus_send.py"; printf '\n \n'; } > "$C/lib/gate_bus_send.py" ;;
    C*) sed 's/$/\r/' "$repo/bin/lib/gate_bus_send.py" > "$C/lib/gate_bus_send.py" ;;
    s*) sed '$ s/$/ \t /' "$repo/bin/lib/gate_bus_send.py" > "$C/lib/gate_bus_send.py" ;;
  esac
  : > "$SK"; printf '%s' "$progress" | TEAM_ROLE=implementer1 bash "$C/hooks/gate-bus-send.sh" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] && [ ! -s "$SK" ] && ok "a complete lib with $c: the progress line is refused, nothing logged" || bad "a complete lib with $c" "rc=$rc $(cat "$SK")"
done
printf 'import time\ntime.sleep(30)\n# end of gate_bus_send.py\n' > "$C/lib/gate_bus_send.py"
copy; [ $? = 0 ] && grep -q 'timed out after 1 s' "$SK" && ok "a check past its ceiling: allowed and logged" || bad "timeout" "$(tail -1 "$SK")"

echo "2b. the orchestrator dispatches only through bin/dispatch.sh"
refused orchestrator "$S --to implementer1 --text 'dispatch U7: brief /x/U7.md'" "a raw dispatch line"
case "$err" in *"bin/dispatch.sh <role> <brief file>"*"Nothing in this Bash call was run"*) ok "the refusal names bin/dispatch.sh" ;; *) bad "dispatch refusal text" "$err" ;; esac
refused orchestrator "$S --to=tester1 --text='  Dispatch: run the suite'" "any case, leading spaces, --opt=value"
passes orchestrator "$S --to implementer1 --text 'dispatched units are in the ledger'" "the word must end (dispatched)"
passes orchestrator "$S --to implementer1 --text 'answer: yes, go ahead'" "other orchestrator lines"
passes implementer1 "$S --to tester1 --text 'dispatch note for you'" "a worker is not held to the dispatch rule"

echo "3. the role from \$TEAM_DIR/active when TEAM_ROLE is unset"
printf '%s\t@1\ttester2\n' "$$" > "$TEAM_DIR/active"
payload="$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$S --to orchestrator --text 'status: x'")"
printf '%s' "$payload" | env -u TEAM_ROLE bash "$G" >/dev/null 2>&1; [ $? = 2 ] && ok "an ancestor listed as a worker is gated" || bad "ancestor worker not gated"
printf '%s\t@1\torchestrator\n' "$$" > "$TEAM_DIR/active"
printf '%s' "$payload" | env -u TEAM_ROLE bash "$G" >/dev/null 2>&1; [ $? = 0 ] && ok "an ancestor listed as the orchestrator is not" || bad "ancestor orchestrator gated"
: > "$TEAM_DIR/active"

echo "4. status-line.sh"
o="$(TEAM_ROLE=implementer1 bash "$SL" 'U3: parser' $'done,\nnext tests' 2>&1)"; rc=$?
line="$(cat "$TEAM_DIR/status/implementer1.log" 2>/dev/null)"
[ "$rc" = 0 ] && [[ "$line" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ implementer1\ U3:\ parser\ done,\ next\ tests$ ]] &&
  ok "one line: UTC time, role, text with the newline flattened" || bad "write" "rc=$rc $o / $line"
printf '%s\t@1\ttester1\n' "$$" > "$TEAM_DIR/active"
env -u TEAM_ROLE bash "$SL" 'T1: red captured' >/dev/null 2>&1 && grep -q ' tester1 T1: red captured$' "$TEAM_DIR/status/tester1.log" &&
  ok "the role from an ancestor in \$TEAM_DIR/active" || bad "ancestor role"
: > "$TEAM_DIR/active"
env -u TEAM_ROLE bash "$SL" 'x' >/dev/null 2>&1; [ $? = 2 ] && ok "no role: refused, rc 2" || bad "no role"
TEAM_ROLE=implementer1 bash "$SL" '   ' >/dev/null 2>&1; [ $? = 2 ] && ok "empty text: refused, rc 2" || bad "empty text"
o="$(bash "$SL" --latest)"
grep -q '^implementer1 .* ago .*U3: parser done' <<<"$o" && grep -q '^tester1 .* ago .*T1: red captured' <<<"$o" &&
  ok "--latest: the newest line of every role" || bad "--latest" "$o"
[ "$(bash "$SL" --tail tester1 5 | wc -l)" = 1 ] && ok "--tail <role> N" || bad "--tail"
STATUS_LINE_CAP_BYTES=10 TEAM_ROLE=implementer1 bash "$SL" 'past the cap' >/dev/null
[ -f "$TEAM_DIR/status/implementer1.log.1" ] && [ "$(wc -l < "$TEAM_DIR/status/implementer1.log")" = 1 ] &&
  ok "a log past the cap moves to .1" || bad "rotation"

echo "gate-bus-send.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
