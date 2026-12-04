#!/usr/bin/env bash
# bus-follow.test.sh: bin/bus-inbox.py follow, the bus follower that the team-bus plugin monitor runs.
#   It refuses a wrong identity on stdout (naming the wait reader); holds the reader lock (a `wait` exits 3, `status`
#   says reader_kind=follow); starts the listener; prints one line per message with continuation lines folded in;
#   cuts a long message at the UTF-16 limit with the place of the whole message; batches a burst (at most 8 lines a
#   notification, a gap between notifications); moves the cursor only past what it printed; exits 5 when its claude
#   is gone, after which `status` says follower=dead and the Stop hook sends the role to the wait reader;
#   follow-stop stops it. Plus the plugin files and the start-prompt and re-brief variants for a follower role.
# Hermetic: a fixture inbox dir, a fake client.py (IS_BIN) that only stays alive, and a `sleep` standing in for the
# role's claude (BUS_INBOX_CC_PID). Messages are appended to the inbox as the listener would write them. No bus.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
IB="$repo/bin/bus-inbox.py"
T=/tmp/bus-follow-test
rm -rf /tmp/bus-follow-test
mkdir -p /tmp/bus-follow-test/inbox /tmp/bus-follow-test/isbin /tmp/bus-follow-test/team
printf 'import time\nwhile True:\n    time.sleep(3600)\n' > "$T/isbin/client.py"
sleep 100000 & CC=$!
FP=""
cleanup() {
  [ -n "$FP" ] && kill "$FP" 2>/dev/null
  for f in /tmp/bus-follow-test/inbox/r1.pid; do [ -f "$f" ] && for p in $(cat "$f"); do kill "$p" 2>/dev/null; done; done
  kill "$CC" 2>/dev/null
  rm -rf /tmp/bus-follow-test
}
trap cleanup EXIT
export BUS_INBOX_DIR="$T/inbox" IS_BIN="$T/isbin" BUS_INBOX_CC_PID="$CC" TEAM_DIR="$T/team"
export BUS_FOLLOW_GAP_S=0.6 BUS_INBOX_SETTLE_S=0.3 BUS_INBOX_START_WAIT_S=2 NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
unset TMUX_PANE TEAM_SESSION
fail=0; n=0
ok() { n=$((n+1)); echo "  ok   $1"; }
bad() { n=$((n+1)); fail=1; echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; return 0; }
until_true() { local i; for i in $(seq 1 "$1"); do eval "$2" && return 0; sleep 0.25; done; return 1; }
msg() { printf '[inter-session msg=%s from="%s" "label"] %s\n' "$1" "$2" "$3" >> "$T/inbox/r1.log"; }

echo "1. identity"
o="$(TEAM_ROLE=r2 python3 "$IB" follow r1 2>/dev/null)"; rc=$?
[ "$rc" = 0 ] && [[ "$o" == "[bus-follow] not started: the role name given (r1) is not TEAM_ROLE (r2). Use the wait reader: python3 "*"wait r1 7200"* ]] &&
  ok "argv and TEAM_ROLE disagree: refused on stdout, rc 0, the wait reader named" || bad "identity" "rc=$rc $o"
o="$(env -u TEAM_ROLE python3 "$IB" follow 2>/dev/null)"
[[ "$o" == "[bus-follow] not started: TEAM_ROLE is not set"* ]] && ok "no name at all: refused" || bad "no name" "$o"

echo "2. a running follower"
TEAM_ROLE=r1 python3 "$IB" follow > "$T/out" 2>/dev/null & FP=$!
until_true 40 'grep -q "following" "$T/out" 2>/dev/null' && ok "greeting line: following the inbox" || bad "greeting" "$(cat "$T/out")"
grep -q 'Ignore the sentence about a PushNotification' "$T/out" && ok "the greeting tells the role to ignore the PushNotification sentence" || bad "push note"
until_true 20 'python3 "$IB" status r1 >/dev/null 2>&1' && ok "the follower started the listener" || bad "listener" "$(python3 "$IB" status r1)"
st="$(python3 "$IB" status r1)"
[[ "$st" == *"reader=armed inbox_bytes="*" reader_kind=follow follower_pid=$FP hb_age="* ]] && ok "status: reader=armed, reader_kind=follow, its pid" || bad "status" "$st"
timeout 10 python3 "$IB" wait r1 5 > "$T/w" 2>&1; rc=$?
[ "$rc" = 3 ] && ok "a wait while the follower runs: exit 3, nothing read" || bad "wait rc=$rc" "$(cat "$T/w")"

echo "3. messages"
before="$(wc -l < "$T/out")"
msg m1 tester1 "done: U3 verified"
printf '[inter-session msg=m2 from="orchestrator" "l"] question: first part\n[inter-session msg=m2 cont] second part\n' >> "$T/inbox/r1.log"
until_true 40 '[ "$(wc -l < "$T/out")" -ge $((before + 2)) ]'
new="$(tail -n +$((before + 1)) "$T/out")"
[ "$(sed -n 1p <<<"$new")" = "bus msg=m1 from=tester1: done: U3 verified" ] && ok "one line per message" || bad "m1" "$new"
[ "$(sed -n 2p <<<"$new")" = "bus msg=m2 from=orchestrator: question: first part second part" ] && ok "continuation folded into its message" || bad "m2" "$new"
until_true 20 '[ "$(cat "$T/inbox/r1.cursor")" = "$(stat -c %s "$T/inbox/r1.log")" ]' && ok "the cursor is past what was printed" || bad "cursor"
long="$(printf 'x%.0s' $(seq 1 700))"
before="$(wc -l < "$T/out")"; msg m3 tester1 "done: $long"
until_true 40 '[ "$(wc -l < "$T/out")" -gt "$before" ]'
l="$(tail -n 1 "$T/out")"
[ "${#l}" -le 480 ] && [[ "$l" == "bus msg=m3 from=tester1: done: xxx"*"[cut; whole message: $T/inbox/r1.log line "*" (bytes "*")]" ]] &&
  ok "a long message is cut at 480 units with the place of the whole one (${#l})" || bad "cut" "${#l} ${l: -120}"

echo "4. a burst is batched"
before="$(wc -l < "$T/out")"; b0="$(wc -l < "$T/inbox/r1.follow.log")"
for i in $(seq 1 12); do msg "b$i" impl2 "status: step $i"; done
until_true 60 '[ "$(wc -l < "$T/out")" -ge $((before + 12)) ]'
[ "$(tail -n +$((before + 1)) "$T/out" | grep -c '^bus msg=b')" = 12 ] && ok "all 12 printed, once each" || bad "burst count" "$(tail -n 14 "$T/out")"
nb="$(tail -n +$((b0 + 1)) "$T/inbox/r1.follow.log" | awk '{for (i=1;i<=NF;i++) if ($i=="lines") print $(i+1)}')"
[ "$(sort -n <<<"$nb" | tail -1)" -le 8 ] && [ "$(wc -l <<<"$nb")" -ge 2 ] && ok "in notifications of at most 8 lines ($(tr '\n' ' ' <<<"$nb"))" || bad "batches" "$nb"

echo "5. the role's claude dies: the follower exits 5; status and the Stop hook see a dead follower"
CC2_FP="$FP"
kill "$CC"; wait "$FP" 2>/dev/null; rc=$?; FP=""
[ "$rc" = 5 ] && ok "exit 5 when its claude is gone" || bad "exit rc=$rc"
sleep 100000 & CC=$!; export BUS_INBOX_CC_PID="$CC"
st="$(python3 "$IB" status r1)"
[[ "$st" == *"reader=none"*"reader_kind=none follower=dead follower_pid=$CC2_FP"* ]] && ok "status: reader=none, follower=dead" || bad "dead status" "$st"
for f in /tmp/bus-follow-test/inbox/r1.pid; do [ -f "$f" ] && for p in $(cat "$f"); do kill "$p" 2>/dev/null; done; done
sleep 0.5
python3 - "$IB" "$CC" <<'PY' >/dev/null 2>&1
import os, subprocess, sys
# a pump owned by the new claude, so the Stop hook can name the role (as it does for a real role)
subprocess.Popen([sys.executable, sys.argv[1], "_pump", "r1", sys.argv[2]], stdin=subprocess.DEVNULL,
                 stdout=open("/tmp/bus-follow-test/inbox/r1.pump.err", "ab"), stderr=subprocess.STDOUT, start_new_session=True)
PY
until_true 20 'python3 "$IB" status r1 >/dev/null 2>&1'
h="$(printf '{"hook_event_name":"Stop"}' | STOP_BUS_READER_CC_PID="$CC" STOP_BUS_READER_LOG="$T/stop.log" bash "$repo/bin/hooks/stop-bus-reader.sh")"
[[ "$h" == *'"decision": "block"'*"bus follower (the team-bus plugin monitor) is dead"*"wait r1 7200"* ]] &&
  ok "the Stop hook blocks and names the dead follower and the wait reader" || bad "stop hook" "$h"

echo "6. follow-stop"
TEAM_ROLE=r1 python3 "$IB" follow > "$T/out2" 2>/dev/null & FP=$!
until_true 40 'grep -q following "$T/out2" 2>/dev/null'
o="$(python3 "$IB" follow-stop r1)"
[[ "$o" == "bus-inbox: follower $FP for r1 stopped; arm the wait reader: python3 "* ]] && ! kill -0 "$FP" 2>/dev/null && ok "follow-stop stops it and names the wait reader" || bad "follow-stop" "$o"
wait "$FP" 2>/dev/null; FP=""
timeout 10 python3 "$IB" wait r1 1 > "$T/w2" 2>&1; rc=$?
[ "$rc" = 0 ] && ok "after it, the wait reader can arm again" || bad "wait after stop rc=$rc" "$(cat "$T/w2")"

echo "7. plugin files and the follower-role prompts"
python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); assert m[0]["name"]=="bus" and m[0]["command"].endswith("python3 bin/bus-inbox.py follow"); assert json.load(open(sys.argv[2]))["name"]=="team-bus"' \
  "$repo/plugins/team-bus/monitors/monitors.json" "$repo/plugins/team-bus/.claude-plugin/plugin.json" && ok "plugin manifest and monitor command" || bad "plugin files"
o="$(bash -c '. "$0/bin/lib/role-launch.sh"; RL_LAUNCH_DIR="$1"; printf -- "--plugin-dir\n\$ORCH_HOME/plugins/team-bus\n" > "$1/f1.args"; role_launch_has_follower f1 && echo yes; role_launch_has_follower f2 || echo no' "$repo" "$T" 2>&1)"
[ "$o" = "$(printf 'yes\nno')" ] && ok "role_launch_has_follower: .args with plugins/team-bus" || bad "has_follower" "$o"
o="$(bash -c 'tmux() { return 1; }; . "$0/bin/lib/boundary.sh"; boundary_rebrief_text r1 /d.md /b.md follow' "$repo" 2>&1)"
[[ "$o" == *"must show reader_kind=follow (the bus follower survived the clear)"* ]] && ok "the re-brief of a follower role checks the follower" || bad "rebrief follow" "$o"

echo "bus-follow.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
