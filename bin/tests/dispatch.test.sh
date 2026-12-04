#!/usr/bin/env bash
# dispatch.test.sh: clear at the next dispatch. bin/lib/boundary.sh (each check passes on a clean fixture and fails on
# its own condition), bin/role-digest.sh (units, git trees, last bus lines, under 3 KB) and bin/dispatch.sh (at a
# boundary: /clear then the re-brief typed into the pane, nothing on the bus; not at a boundary, or /clear refused:
# the dispatch line on the bus, nothing typed; --rebrief-only; --dry-run).
# Real tmux on a private scratch server with bin/tests/lib/fake-cc-pane.py as the role's pane (it draws the input box
# as Claude Code does and logs what is submitted); the transcript, session file, bus status, bus log and ledger are
# fixtures; the bus send is a recording stub. No Claude, no bus, no live team.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FAKE="$repo/bin/tests/lib/fake-cc-pane.py"
command -v tmux >/dev/null || { echo "SKIP: no tmux"; exit 0; }
T=/tmp/dispatch-test
rm -rf /tmp/dispatch-test
mkdir -p /tmp/dispatch-test/team /tmp/dispatch-test/sessions /tmp/dispatch-test/projects /tmp/dispatch-test/wt
SOCK="dpt$$"; SES=d
SOCKPATH="${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCK"
trap 'command tmux -L "$SOCK" kill-server 2>/dev/null; [ -S "$SOCKPATH" ] && unlink "$SOCKPATH"; rm -rf /tmp/dispatch-test' EXIT
command tmux -L "$SOCK" -f /dev/null new-session -d -s "$SES" -x 140 -y 30 -n base "sleep 600" 2>/dev/null \
  || { echo "SKIP: cannot start a scratch tmux server"; exit 0; }
fail=0; n=0
ok() { n=$((n+1)); echo "  ok   $1"; }
bad() { n=$((n+1)); fail=1; echo "  FAIL $1"; [ -n "${2:-}" ] && echo "       $2"; return 0; }

tmux() { command tmux -L "$SOCK" "$@"; }
export -f tmux
export SOCK TEAM_SESSION="$SES" TEAM_DIR="$T/team" ORCH_HOME="$repo"
export TI_KEY_PAUSE=0.25 TI_SUBMIT_WAIT=0.9 DISPATCH_PAUSE=0.5 DISPATCH_WAIT_S=2
export BND_ROLES_FILE="$T/roles" BND_SESSIONS_DIR="$T/sessions" BND_PROJECTS_DIR="$T/projects" BND_MESSAGES="$T/messages.log"
export BND_BUS_STATUS="$T/bus-status" DISPATCH_SEND="$T/send" RD_STATE_ARGS="--messages $T/messages.log"
unset DEPLOY_DIR
printf 'impl1\n# comment\nimpl2\n' > "$T/roles"
printf '#!/usr/bin/env bash\necho "name=$1 listener=pump 1 client 2 reader=armed inbox_bytes=${INBOX:-10} cursor=10"\n' > "$T/bus-status"
printf '#!/usr/bin/env bash\nprintf "%%s|%%s\\n" "$1" "$2" >> /tmp/dispatch-test/bus.log\n' > "$T/send"
chmod +x "$T/bus-status" "$T/send"
git -C "$T/wt" init -q && git -C "$T/wt" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
printf 'x\n' > "$T/wt/f" && git -C "$T/wt" add f && git -C "$T/wt" -c user.name=t -c user.email=t@example.com commit -q -m f
printf '# brief U7\n' > "$T/team/U7.md"
cat > "$T/team/state.md" <<'EOF'
# Team state: test

## unit: U5
owner: impl1
status: done
brief: tasks/U5.md

## unit: U7
owner: impl1
status: todo
brief: tasks/U7.md
due: 2099-01-01
EOF
ts() { date -u -d "$1" +%Y-%m-%dT%H:%M:%S.000000+00:00; }
cat > "$T/messages.log" <<EOF
{"ts": "$(ts '-2 hours')", "from_name": "orchestrator", "to": "impl1", "text": "dispatch U5: brief x"}
{"ts": "$(ts '-1 hours')", "from_name": "impl1", "to": "orchestrator", "text": "done: U5 verified"}
EOF

pane() { # pane <window> [fake args...]: a fake role pane; writes its session file and transcript
  local w="$1"; shift
  command tmux -L "$SOCK" kill-window -t "$SES:$w" 2>/dev/null
  local extra=""; [ $# -gt 0 ] && extra="$(printf '%q ' "$@")"
  command tmux -L "$SOCK" new-window -d -t "$SES" -n "$w" "python3 '$FAKE' --log '$T/$w.log' $extra"
  sleep 0.6
  local pid; pid="$(command tmux -L "$SOCK" display-message -p -t "$SES:$w" '#{pane_pid}')"
  printf '{"sessionId": "sess-%s", "cwd": "%s"}' "$w" "$T/wt" > "$T/sessions/$pid.json"
  mkdir -p "$T/projects/$(printf '%s' "$T/wt" | sed 's/[^A-Za-z0-9]/-/g')"
  transcript "$w" "${TOKENS:-150000}"
  printf '%s\t@0\t%s\n' "$pid" "$w" >> "$T/team/active"
}
transcript() { # transcript <window> <tokens>: one assistant call with that context, five minutes old
  local f; f="$T/projects/$(printf '%s' "$T/wt" | sed 's/[^A-Za-z0-9]/-/g')/sess-$1.jsonl"
  printf '{"type":"assistant","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":%s}}}\n' "$(( $2 - 10 ))" > "$f"
  touch -d '-5 minutes' "$f"
}
bnd() { bash -c '. "$0/bin/lib/boundary.sh"; boundary_ok "$1"' "$repo" "$1" 2>&1; }

echo "1. boundary_ok: a clean fixture passes; each check fails on its own condition"
pane impl1
o="$(bnd impl1)"; [[ "$o" == "boundary: impl1: ok (context 150000 tokens, transcript idle "* ]] && ok "clean: ok" || bad "clean" "$o"
o="$(bnd orchestrator)"; [[ "$o" == *"fail config: the orchestrator is never cleared"* ]] && ok "the orchestrator never passes" || bad "orchestrator" "$o"
o="$(bnd impl3)"; [[ "$o" == *"fail config: not listed in $T/roles"* ]] && ok "a role not listed fails config" || bad "unlisted" "$o"
pane impl2 --box 'a draft'
o="$(bnd impl2)"; [[ "$o" == *"fail pane: text is typed in its input box"* ]] && ok "typed text in the box fails pane" || bad "typed text" "$o"
pane impl2
touch "$T/projects/$(printf '%s' "$T/wt" | sed 's/[^A-Za-z0-9]/-/g')/sess-impl2.jsonl"
o="$(bnd impl2)"; [[ "$o" == *"fail idle: transcript changed "* ]] && ok "a transcript written seconds ago fails idle" || bad "idle" "$o"
transcript impl2 5000
o="$(bnd impl2)"; [[ "$o" == *"fail context: 5000 tokens, under CLEAR_MIN_TOKENS 100000"* ]] && ok "a small context fails" || bad "context" "$o"
transcript impl2 150000
o="$(INBOX=20 bnd impl2)"; [[ "$o" == *"fail bus: 10 bytes of its inbox not delivered yet"* ]] && ok "an undelivered inbox fails bus" || bad "bus" "$o"
mkdir -p "$T/team/health"; printf '{"state":"stalled-usage"}' > "$T/team/health/impl2.json"
o="$(bnd impl2)"; [[ "$o" == *"fail usage-wall: api-watchdog has it in state stalled-usage"* ]] && ok "a usage stall fails" || bad "usage-wall" "$o"
printf '{"state":"active"}' > "$T/team/health/impl2.json"
printf '\n## unit: U9\nowner: impl2\nstatus: paused for U7\n' >> "$T/team/state.md"
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: 1 unit(s) owned and not finished (U9 paused)"* ]] && ok "a paused unit fails ledger" || bad "ledger paused" "$o"
sed -i 's/^status: paused for U7$/status: in-progress/' "$T/team/state.md"
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: 1 unit(s) owned and not finished (U9 in-progress)"* ]] && ok "an in-progress unit fails ledger" || bad "ledger in-progress" "$o"
sed -i 's/^owner: impl2$/owner: tester1/' "$T/team/state.md"
printf '{"ts": "%s", "from_name": "impl2", "to": "architect", "text": "question: which schema?"}\n' "$(ts '-10 minutes')" >> "$T/messages.log"
o="$(bnd impl2)"; [[ "$o" == *"fail question: 1 unanswered question(s); newest to architect"* ]] && ok "an unanswered question fails" || bad "question" "$o"
printf '{"ts": "%s", "from_name": "architect", "to": "impl2", "text": "answer: the new one"}\n' "$(ts '-5 minutes')" >> "$T/messages.log"
printf 'y\n' >> "$T/wt/f"
o="$(bnd impl2)"; [[ "$o" == *"fail worktrees: uncommitted tracked changes: $T/wt (1 tracked changes"* ]] && ok "a dirty working tree fails" || bad "worktrees" "$o"
git -C "$T/wt" checkout -q -- f
o="$(bnd impl2)"; [[ "$o" == "boundary: impl2: ok"* ]] && ok "answered and committed: ok again" || bad "impl2 clean" "$o"

echo "2. role-digest.sh"
d="$(bash "$repo/bin/role-digest.sh" impl1 2>&1)"; rc=$?
if [ "$rc" = 0 ] && [ "$d" = "$T/team/digests/impl1.md" ]; then
  ok "written to \$TEAM_DIR/digests/<role>.md"
  grep -q '^- U7 | todo | due 2099-01-01 | brief tasks/U7.md$' "$d" && ! grep -q '^- U5 |' "$d" && ok "open units listed, done ones not" || bad "units" "$(cat "$d")"
  grep -q "^- $T/wt on [a-z]* at [0-9a-f]*, clean$" "$d" && ok "its working tree, clean" || bad "trees" "$(cat "$d")"
  grep -q -- '-> orchestrator: done: U5 verified' "$d" && ok "last bus lines" || bad "bus lines" "$(cat "$d")"
  [ "$(wc -c < "$d")" -lt 3000 ] && ok "under 3 KB" || bad "size $(wc -c < "$d")"
else bad "role-digest rc=$rc" "$d"; fi

echo "3. dispatch.sh"
: > "$T/bus.log"; : > "$T/impl1.log"
o="$(bash "$repo/bin/dispatch.sh" impl1 U7.md --unit U7 --dry-run 2>&1)"
[[ "$o" == "dispatch: impl1: would clear and re-brief (ok "* ]] && [ ! -s "$T/impl1.log" ] && ok "--dry-run says what it would do, types nothing" || bad "dry-run" "$o"
o="$(bash "$repo/bin/dispatch.sh" impl1 U7.md --unit U7 2>&1)"; rc=$?
sub="$(cat "$T/impl1.log")"
if [ "$rc" = 0 ] && [ "$(head -1 <<<"$sub")" = /clear ]; then ok "at a boundary: /clear submitted first"; else bad "clear" "rc=$rc $o / $sub"; fi
rb="$(sed -n 2p <<<"$sub")"
[[ "$rb" == "You were cleared at a unit boundary by the engine"*"your digest $T/team/digests/impl1.md"*"Read the brief $T/team/U7.md and start"* ]] &&
  ok "then the one-line re-brief naming the digest and the brief" || bad "re-brief" "$rb"
[ "$(wc -l <<<"$sub")" = 2 ] && [ ! -s "$T/bus.log" ] && ok "nothing else typed, nothing on the bus" || bad "extra" "$sub / $(cat "$T/bus.log")"
grep -q ' CLEAR role=impl1 unit=U7 ' "$T/team/dispatch.log" && ok "logged in \$TEAM_DIR/dispatch.log" || bad "log"
pane impl2 --box 'half typed'
: > "$T/bus.log"
o="$(bash "$repo/bin/dispatch.sh" impl2 "$T/team/U7.md" --unit U7 --note 'after U5' 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/bus.log")" = "impl2|dispatch U7: brief $T/team/U7.md. after U5 Start it; record the start with status-line.sh, not a bus ack." ] &&
  [ ! -s "$T/impl2.log" ] && ok "not at a boundary: the dispatch line on the bus, nothing typed" || bad "bus path" "rc=$rc $o / $(cat "$T/bus.log")"
[[ "$o" == *"sent on the bus (no clear: fail pane: text is typed in its input box)"* ]] && ok "and says why" || bad "why" "$o"
pane impl2 --menu
: > "$T/bus.log"
o="$(bash "$repo/bin/dispatch.sh" impl2 U7.md 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q '^impl2|dispatch: brief ' "$T/bus.log" && [ ! -s "$T/impl2.log" ] &&
  [[ "$o" == *"/clear could not be typed (a menu or dialog is open)"* ]] && ok "/clear refused (a menu is open): the bus line instead" || bad "menu" "rc=$rc $o"
pane impl1; : > "$T/impl1.log"
o="$(bash "$repo/bin/dispatch.sh" impl1 U7.md --rebrief-only 2>&1)"; rc=$?
[ "$rc" = 0 ] && [[ "$(cat "$T/impl1.log")" == "You were cleared at a unit boundary"* ]] && ok "--rebrief-only types the re-brief alone" || bad "rebrief-only" "rc=$rc $o"
o="$(bash "$repo/bin/dispatch.sh" orchestrator U7.md 2>&1)"; [ $? = 2 ] && ok "dispatch to the orchestrator: refused, rc 2" || bad "orchestrator" "$o"
o="$(bash "$repo/bin/dispatch.sh" impl1 no-such.md 2>&1)"; [ $? = 2 ] && ok "a missing brief: rc 2" || bad "missing brief" "$o"

echo "dispatch.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
