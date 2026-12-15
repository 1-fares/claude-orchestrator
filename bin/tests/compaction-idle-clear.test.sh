#!/usr/bin/env bash
# compaction-idle-clear.test.sh: where the compaction watchdog would nudge or compact an idle worker, it clears and
# re-briefs it instead when the worker is at a unit boundary and has been idle COMPACT_CLEAR_IDLE_SEC; before that it
# does neither. Not at a boundary, for the orchestrator or with COMPACT_CLEAR_IDLE=0: as before.
# Part 1 calls idle_clear_try with a stand-in for bin/dispatch.sh that records its arguments and plays an exit code.
# Part 2 runs process_target twice on a fake pane and looks at what was typed. Part 3 is the retry of a re-brief that
# did not go in, from the worker's own marker. bin/tests/dispatch.test.sh part 7 runs the real bin/dispatch.sh --idle.
# No tmux server, no bus: a fake tmux, a bus sink, and a bus sender that records a call as a failure.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T=/tmp/compaction-idle-clear-test
rm -rf /tmp/compaction-idle-clear-test
trap 'rm -rf /tmp/compaction-idle-clear-test' EXIT
mkdir -p "$T/bin" "$T/models" "$T/health" "$T/proj" "$T/home/.claude/sessions"
fail=0; n=0
ok() { n=$((n+1)); echo "  ok   $1"; }
bad() { n=$((n+1)); fail=1; echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; return 0; }

SID=11111111-0000-0000-0000-000000000001; NEW=22222222-0000-0000-0000-000000000002
session() { printf '{"sessionId":"%s","cwd":"%s"}\n' "$1" "$T" > "$T/home/.claude/sessions/4242.json"; }
nosession() { rm -f /tmp/compaction-idle-clear-test/home/.claude/sessions/4242.json; }
echo fable > "$T/models/worker1"; echo fable > "$T/models/orchestrator"
usage() { # usage <session> <tokens>
  printf '{"type":"assistant","message":{"role":"assistant","model":"claude-fable-5","usage":{"input_tokens":%s,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":5}}}\n' "$2" > "$T/proj/$1.jsonl"
}
cat > "$T/bin/tmux" <<'FAKE'
#!/usr/bin/env bash
while [ "${1:-}" = "-L" ] || [ "${1:-}" = "-f" ]; do shift 2; done
cmd="${1:-}"; shift || true
case "$cmd" in
  has-session) exit 0 ;;
  display-message) echo 4242 ;;
  capture-pane) while IFS= read -r l; do [ "$l" = "❯" ] && l="❯ $(cat "$FAKE_T/box" 2>/dev/null)"; printf '%s\n' "$l"; done < "$FAKE_T/pane" ;;
  send-keys)
    printf '%s\n' "$*" >> "$FAKE_T/keys"
    prev=""; for a in "$@"; do [ "$prev" = "-l" ] && printf '%s' "$a" >> "$FAKE_T/box"; prev="$a"; done
    case " $* " in *" Enter "*|*" C-u "*) : > "$FAKE_T/box" ;; esac ;;
esac
exit 0
FAKE
IDLEPANE=$'some output\n────────\n❯\n────────\n  -- INSERT -- ⏵⏵ bypass permissions on'
printf '%s\n' "$IDLEPANE" > "$T/pane"
printf 'import os, sys\nopen(os.environ["FAKE_T"] + "/real-send", "a").write(" ".join(sys.argv[1:]) + "\\n")\n' > "$T/bin/sender.py"
# The stand-in for bin/dispatch.sh: DRY_RC for --dry-run, RC otherwise; NEWSID plays the session that /clear starts.
cat > "$T/bin/dispatch" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$FAKE_T/calls"
echo "$TEAM_DIR $TEAM_TMUX" > "$FAKE_T/callenv"
cat "$FAKE_T/health/clear-rebrief-pending-$1" > "$FAKE_T/marker-during" 2>/dev/null
case " $* " in *" --dry-run "*) rc="${DRY_RC:-0}" ;; *) rc="${RC:-0}" ;; esac
[ -z "${NEWSID:-}" ] || printf '{"sessionId":"%s","cwd":"%s"}\n' "$NEWSID" "$FAKE_T" > "$FAKE_T/home/.claude/sessions/4242.json"
case "$rc" in
  0) echo "a first line"; echo "dispatch: $1: at a unit boundary" ;;
  3) echo "dispatch: $1: not cleared (${WHY:-fail ledger: 1 unit(s) owned and not finished, with no current handoff note: U1 (paused, no note)})" ;;
  *) echo "dispatch: $1: rc $rc" >&2 ;;
esac
exit "$rc"
EOF
chmod +x "$T/bin/tmux" "$T/bin/dispatch"
envs=( PATH="$T/bin:$PATH" HOME="$T/home" FAKE_T="$T" TEAM_DIR="$T" TEAM_RUN_ID=testrun NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
  COMPACT_SOCKET=no-such-socket COMPACT_SESSION=s COMPACT_LOCK="$T/lock" COMPACT_PIDFILE="$T/pid" COMPACT_LOG="$T/log"
  COMPACT_HEALTH_DIR="$T/health" COMPACT_PROJECT_DIR="$T/proj" COMPACT_SETTINGS_FILE="$T/no-settings.json" COMPACT_IDLE_SEC=0
  COMPACT_BUS_SINK="$T/told" COMPACT_BUS_SEND="$T/bin/sender.py" COMPACT_DISPATCH="$T/bin/dispatch"
  TI_KEY_PAUSE=0.01 TI_SUBMIT_WAIT=0.05 )
run() { # run <code> [VAR=value...]: the code after sourcing the watchdog
  local c="$1"; shift
  env -u COMPACT_PRESERVE -u TEAM_MODEL_TOP "${envs[@]}" "$@" COMPACT_TEST_SOURCE=1 bash -c ". \"\$0\" >/dev/null 2>&1; $c" "$repo/bin/compaction-watchdog.sh"
}
# The worker's marker: empty or absent means nothing pending.
P="$T/health/clear-rebrief-pending-worker1"
reset() { local f; for f in log keys calls callenv box told marker-during health/clear-rebrief-pending-worker1; do : > "$T/$f"; done; session "$SID"; usage "$SID" 150000; usage "$NEW" 100; }
try() { local a="$1"; shift; run "idle_clear_try $a; echo \$?" "$@"; }

echo "1. idle_clear_try"
reset; r="$(try 'orchestrator s:0 5000 85')"
[ "$r" = 1 ] && [ ! -s "$T/calls" ] && ok "the orchestrator: never" || bad "orchestrator r=$r"
reset; r="$(try 'worker1 s:1 5000 85' COMPACT_CLEAR_IDLE=0)"
[ "$r" = 1 ] && [ ! -s "$T/calls" ] && ok "COMPACT_CLEAR_IDLE=0: never" || bad "off r=$r"
reset; r="$(try 'worker1 s:1 300 85')"
[ "$r" = 0 ] && [ "$(cat "$T/calls")" = "worker1 --idle --dry-run" ] && [ ! -s "$P" ] && grep -q 'IDLE-CLEAR wait: at a unit boundary at 85%, idle 300s of 1200s; no nudge or /compact meanwhile' "$T/log" &&
  ok "at a boundary, idle 300 s: only asked (--dry-run), neither nudge nor /compact" || bad "wait r=$r" "$(cat "$T/log" "$T/calls")"
[ "$(cat "$T/callenv")" = "$T no-such-socket" ] && ok "the call carries this team's directory and tmux socket" || bad "call env" "$(cat "$T/callenv")"
reset; r="$(try 'worker1 s:1 1200 85')"
[ "$r" = 0 ] && [ "$(cat "$T/calls")" = "worker1 --idle" ] && [ ! -s "$P" ] && grep -q 'IDLE-CLEAR: context 85%, idle 1200s: cleared and re-briefed instead of compacted (dispatch: worker1: at a unit boundary)' "$T/log" &&
  ok "idle 1200 s: cleared, nothing left pending" || bad "clear r=$r" "$(cat "$T/log")"
grep -qx "from=$SID" "$T/marker-during" && ok "the marker names the session before the /clear while it runs" || bad "marker during" "$(cat "$T/marker-during")"
for i in 300 1300; do
  reset; r="$(try "worker1 s:1 $i 85" DRY_RC=3 RC=3)"
  [ "$r" = 1 ] && [ ! -s "$P" ] && grep -q 'idle-clear: dispatch: worker1: not cleared (fail ledger: .*); nudge or /compact as before' "$T/log" && ok "idle $i s, not at a boundary: as before, the reason logged" || bad "no boundary r=$r" "$(cat "$T/log")"
done
reset; r="$(try 'worker1 s:1 300 85' DRY_RC=3 WHY='fail config: not listed in x')"
[ "$r" = 1 ] && ! grep -q idle-clear "$T/log" && ok "a role not listed in clear-at-dispatch.roles: as before, no log line on every pass" || bad "config r=$r" "$(cat "$T/log")"
reset; r="$(try 'worker1 s:1 1300 85' RC=4)"
[ "$r" = 0 ] && [ ! -s "$P" ] && grep -q 'left alone this pass' "$T/log" && ok "the pane is in use (rc 4): nothing typed over it this pass" || bad "in use r=$r" "$(cat "$T/log")"
for c in 1 127; do
  reset; r="$(try 'worker1 s:1 1300 85' RC=$c)"
  [ "$r" = 1 ] && [ ! -s "$P" ] && grep -q 'nudge or /compact as before' "$T/log" && ok "dispatch.sh cannot run (rc $c): as before" || bad "rc $c r=$r" "$(cat "$T/log")"
done
reset; nosession; r="$(try 'worker1 s:1 1300 85')"
[ "$r" = 1 ] && [ ! -s "$T/calls" ] && ok "the pane's session cannot be read: not cleared, as before" || bad "no session r=$r" "$(cat "$T/log")"
reset; r="$(try 'worker1 s:1 1300 85' RC=5 NEWSID="$NEW")"
[ "$r" = 0 ] && grep -qx "sid=$NEW" "$P" && grep -q 'cleared but NOT re-briefed' "$T/log" && ok "cleared, re-brief not typed (rc 5): the marker records the new session" || bad "rc 5 r=$r" "$(cat "$T/log" "$P")"
reset; r="$(try 'worker1 s:1 1300 85' RC=143)"
[ "$r" = 0 ] && grep -qx "from=$SID" "$P" && ! grep -q '^sid=' "$P" && ok "dispatch.sh stopped halfway (rc 143): the marker stays for the next pass" || bad "rc 143 r=$r" "$(cat "$T/log")"

echo "2. process_target"
pt='process_target worker1 s:1 0; process_target worker1 s:1 0'
typed() { grep -c -- "$1" "$T/keys"; }
reset; run "$pt" COMPACT_CLEAR_IDLE_SEC=0 >/dev/null 2>&1
grep -q 'IDLE-CLEAR: context 75%' "$T/log" && [ ! -s "$T/keys" ] && ok "75%, the nudge band, at a boundary: cleared, no nudge typed" || bad "nudge band clear" "$(tail -4 "$T/log")"
reset; run "$pt" >/dev/null 2>&1
grep -q 'IDLE-CLEAR wait' "$T/log" && [ ! -s "$T/keys" ] && ok "at a boundary, not idle long enough: no nudge either" || bad "nudge band wait" "$(tail -4 "$T/log")"
reset; run "$pt" DRY_RC=3 >/dev/null 2>&1
grep -q '\[worker1\] NUDGE: context 75%' "$T/log" && [ "$(typed '-l ')" -ge 1 ] && ok "not at a boundary: nudged as before" || bad "nudge band no boundary" "$(tail -4 "$T/log")"
reset; usage "$SID" 180000; run "$pt" COMPACT_CLEAR_IDLE_SEC=0 >/dev/null 2>&1
grep -q 'IDLE-CLEAR: context 90%' "$T/log" && [ ! -s "$T/keys" ] && ok "90%, the force band, at a boundary: cleared, no /compact typed" || bad "force band clear" "$(tail -4 "$T/log")"
reset; usage "$SID" 180000; run "$pt" DRY_RC=3 >/dev/null 2>&1
[ "$(typed '-l /compact')" = 1 ] && ok "not at a boundary: /compact typed as before" || bad "force band no boundary" "$(tail -4 "$T/log")"
reset; usage "$SID" 180000; run "$pt" DRY_RC=3 COMPACT_CLEAR_IDLE=0 >/dev/null 2>&1
[ ! -s "$T/calls" ] && [ "$(typed '-l /compact')" = 1 ] && ok "COMPACT_CLEAR_IDLE=0: not asked, /compact typed" || bad "force band off" "$(tail -4 "$T/log")"
reset; usage "$SID" 80000; run "$pt" COMPACT_CLEAR_IDLE_SEC=0 >/dev/null 2>&1
[ ! -s "$T/calls" ] && grep -q '\[worker1\] ok: context 40%' "$T/log" && ok "40%: left alone" || bad "low context" "$(tail -4 "$T/log")"
reset; printf '✻ Working… (esc to interrupt)\n%s\n' "$IDLEPANE" > "$T/pane"; run "$pt" COMPACT_CLEAR_IDLE_SEC=0 >/dev/null 2>&1; printf '%s\n' "$IDLEPANE" > "$T/pane"
[ ! -s "$T/calls" ] && grep -q 'busy pane' "$T/log" && ok "a busy pane is not asked" || bad "busy" "$(tail -4 "$T/log")"

echo "3. a re-brief that did not go in: pending_rebrief for a worker"
pend() { printf 'from=%s\nat=%s\n' "$SID" "$(( $(date +%s) - ${1:-60} ))" > "$P"; }
PR='pending_rebrief s:1 worker1'
reset; session "$NEW"; pend; run "$PR"
[ ! -s "$P" ] && [ "$(cat "$T/calls")" = "worker1 --idle --rebrief-only" ] && [ ! -s "$T/told" ] && ok "the pane is in a new session: only the re-brief is typed, nothing left pending" || bad "retry" "$(cat "$T/calls" "$T/log")"
reset; pend; run "$PR"
[ ! -s "$P" ] && [ ! -s "$T/calls" ] && grep -q 'the worker1 pane was not cleared (still in session' "$T/log" && ok "the pane is still in the old session (the /clear never went in): dropped, nothing typed" || bad "not cleared" "$(cat "$T/log")"
reset; session "$NEW"; pend; printf 'sid=%s\n' "$SID" >> "$P"; run "$PR"
[ ! -s "$P" ] && [ ! -s "$T/calls" ] && [ ! -s "$T/told" ] && ok "another session than the one the /clear started: dropped" || bad "other session" "$(cat "$T/log")"
reset; session "$NEW"; printf '{"type":"user","message":{"role":"user","content":"dispatch U2: brief x"}}\n' > "$T/proj/$NEW.jsonl"; pend; run "$PR"
[ ! -s "$P" ] && [ ! -s "$T/calls" ] && grep -q "digests/worker1.md" "$T/told" && ok "a message woke it since the /clear: dropped, the orchestrator is told where the digest is" || bad "message first" "$(cat "$T/log" "$T/told")"
reset; session "$NEW"; pend 700; run "$PR; $PR" RC=5
[ -s "$P" ] && [ "$(wc -l < "$T/told")" = 1 ] && grep -q 'the worker1 pane was /cleared over 10 minutes ago' "$T/told" && ok "not typed for 10 minutes: told once over two passes, still pending" || bad "long wait" "$(cat "$T/told")"
reset; session "$NEW"; pend 7200; run "$PR"
[ ! -s "$P" ] && [ ! -s "$T/calls" ] && grep -q 'bin/dispatch.sh worker1 --idle --rebrief-only' "$T/told" && ok "an hour old: dropped, the orchestrator is told the command" || bad "hour" "$(cat "$T/told")"
reset; nosession; pend; run "$PR"
[ -s "$P" ] && [ ! -s "$T/calls" ] && ok "the pane's session cannot be read: waits" || bad "unreadable" "$(cat "$T/log")"
reset; session "$NEW"; pend; printf '✻ Working… (esc to interrupt)\n%s\n' "$IDLEPANE" > "$T/pane"; run "$PR"; printf '%s\n' "$IDLEPANE" > "$T/pane"
[ -s "$P" ] && [ ! -s "$T/calls" ] && ok "a busy pane: waits" || bad "busy retry" "$(cat "$T/log")"
hook="$(grep -A1 'if \[ "$orchflag" != 1 \] && \[ -s "$CLEAR_PENDING-$role" \]; then' "$repo/bin/compaction-watchdog.sh")"
grep -q 'pending_rebrief "$target" "$role"' <<<"$hook" && ok "the main loop calls it for a worker with a marker" || bad "main loop"
[ ! -e "$T/real-send" ] && ok "nothing reached a bus" || bad "bus" "$(cat "$T/real-send")"

echo "compaction-idle-clear.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
