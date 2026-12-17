#!/usr/bin/env bash
# dispatch.test.sh: clear at the next dispatch. bin/lib/boundary.sh (each check passes on a clean fixture and fails on
# its own condition), bin/role-digest.sh (units, git trees, last bus lines, under 3 KB) and bin/dispatch.sh (at a
# boundary: /clear then the re-brief typed into the pane, nothing on the bus; not at a boundary, or /clear refused:
# the dispatch line on the bus, nothing typed; --rebrief-only; --dry-run). Handoff notes: a unit the role holds stops
# holding it once a current note exists (a missing note, a note older than the last work on the unit, the calls that
# do not age a note); the bus line then asks for the missing notes. The unit being dispatched does not hold the role
# until the role has started it. The idle wait: an idle failure that clears within DISPATCH_IDLE_WAIT_S leads to the
# clear, one that persists to the bus; a busy pane and any other failure go to the bus without a sleep (a stand-in
# boundary plays a sequence, a stand-in sleep records). A bus line over 400 characters goes whole into a file under
# $TEAM_DIR/dispatch-text/ that a shorter line names. --idle (the idle clear of bin/compaction-watchdog.sh): its exit
# codes, and one pass of the watchdog's idle_clear_try with the real dispatch.sh on the scratch server.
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
transcript() { # transcript <window> <tokens> [tool line...]: the tool lines, then one assistant call with that context;
  # five minutes old
  local f w="$1" tk="$2"; shift 2; f="$T/projects/$(printf '%s' "$T/wt" | sed 's/[^A-Za-z0-9]/-/g')/sess-$w.jsonl"
  { [ $# -gt 0 ] && printf '%s\n' "$@"
    printf '{"type":"assistant","message":{"usage":{"input_tokens":10,"cache_read_input_tokens":%s}}}\n' "$(( tk - 10 ))"; } > "$f"
  touch -d '-5 minutes' "$f"
}
toolat() { # toolat <minutes ago> <tool name> <input json>: a main-thread tool call as a transcript line
  python3 -c 'import json,sys; print(json.dumps({"type":"assistant","timestamp":sys.argv[1],"message":{"usage":{"input_tokens":1},"content":[{"type":"tool_use","name":sys.argv[2],"input":json.loads(sys.argv[3])}]}}))' \
    "$(date -u -d "-$1 minutes" +%FT%T.000Z)" "$2" "$3"
}
bnd() { bash -c '. "$0/bin/lib/boundary.sh"; boundary_ok "$@"' "$repo" "$@" 2>&1; }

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
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: 1 unit(s) owned and not finished, with no current handoff note: U9 (paused, no note)"* ]] && ok "a paused unit fails ledger" || bad "ledger paused" "$o"
sed -i 's/^status: paused for U7$/status: in-progress/' "$T/team/state.md"
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: 1 unit(s) owned and not finished, with no current handoff note: U9 (in-progress, no note)"* ]] && ok "an in-progress unit fails ledger" || bad "ledger in-progress" "$o"
: > "$T/bus.log"
o="$(bash "$repo/bin/dispatch.sh" impl2 U7.md --unit U7 2>&1)"
[ "$(cat "$T/bus.log")" = "impl2|dispatch U7: brief $T/team/U7.md. Start it; record the start with status-line.sh, not a bus ack. Not cleared: no current handoff note for U9. First write $T/team/handoff/<UNIT>.md for each: state, next step, what it waits for, worktree and branch." ] &&
  ok "the bus line asks for the missing handoff note" || bad "handoff request" "$o / $(cat "$T/bus.log")"
mkdir -p "$T/team/handoff"; printf 'state: waits for review\n' > "$T/team/handoff/U9.md"; touch -d '-10 minutes' "$T/team/handoff/U9.md"
o="$(bnd impl2)"; [[ "$o" == "boundary: impl2: ok"* ]] && ok "the same unit with a handoff note: not held" || bad "note lifts ledger" "$o"
d="$(bash "$repo/bin/role-digest.sh" impl2 --stdout 2>&1)"
grep -qF -- "- handoff notes: $T/team/handoff/<unit>.md for U9; read a unit's note before you resume it" <<<"$d" &&
  ok "the digest names the units with a handoff note" || bad "digest handoff line" "$d"
transcript impl2 150000 "$(toolat 6 Edit "{\"file_path\": \"$T/wt/u9-impl.md\", \"old_string\": \"a\", \"new_string\": \"b\"}")"
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: 1 unit(s) owned and not finished, with no current handoff note: U9 (in-progress, note older than your work on it at "* ]] &&
  ok "an Edit naming the unit after the note was written: held again" || bad "stale note" "$o"
transcript impl2 150000 "$(toolat 6 Bash '{"command": "bin/status-line.sh U9: waits for review"}')" \
  "$(toolat 6 Read '{"file_path": "/t/tasks/U9.md"}')" "$(toolat 6 Bash '{"command": "python3 /s/send.py --to orchestrator --text \"done: U9\""}')" \
  "$(toolat 6 Skill '{"skill": "is", "args": "s orchestrator done: U9"}')" "$(toolat 6 Edit '{"file_path": "/x/state.md", "old_string": "U9", "new_string": "U9"}')" \
  "$(toolat 6 Bash "{\"command\": \"cat $T/team/handoff/U9.md\"}")" "$(toolat 6 Bash '{"command": "git commit -m \"U9B: other unit\" && echo AU9"}')"
o="$(bnd impl2)"; [[ "$o" == "boundary: impl2: ok"* ]] &&
  ok "after the note only a status line, a read, bus messages, a ledger edit, the note itself and longer ids: not held" || bad "report calls aged the note" "$o"
# aged <tool> <input json>: what the check says about the note when that call came after it.
aged() {
  toolat 6 "$1" "$2" > "$T/aged.jsonl"
  python3 "$repo/bin/lib/role_state.py" check --role impl2 --team-dir "$T/team" --jsonl "$T/aged.jsonl" --messages "$T/messages.log" 2>&1
}
cmdjson() { python3 -c 'import json,sys; print(json.dumps({"command": sys.argv[1].replace("<NL>", "\n")}))' "$1"; }
while IFS= read -r c; do
  o="$(aged Bash "$(cmdjson "$c")")"
  [[ "$o" == *"U9 (in-progress, note older than your work on it at "* ]] && ok "work beside a report ages the note: $c" || bad "not counted as work: $c" "$o"
done <<'WORK'
cd /w && git commit -am 'U9: other approach' && /e/bin/status-line.sh 'U9: reworked'
/e/bin/status-line.sh 'U9: start'<NL>git commit -am U9
/e/bin/status-line.sh 'U9: start' | tee U9.log
/e/bin/status-line.sh "U9: $(git commit -qam U9 && echo done)"
/e/bin/status-line.sh start # it's begun<NL>git commit -am 'U9'
/e/bin/status-line.sh $'it\'s' && make U9 #'
PATH=/x/bin:$PATH /e/bin/status-line.sh 'U9: pushed'
BASH_ENV=/x/e.sh bash /e/bin/status-line.sh 'U9: pushed'
ENV=/x/e.sh /e/bin/status-line.sh 'U9: pushed'
IFS=/ /e/bin/status-line.sh 'U9: pushed'
LD_PRELOAD=/x/l.so /e/bin/status-line.sh 'U9: pushed'
PYTHONPATH=/x python3 /e/bin/bus-send.py --to orchestrator --text 'done: U9'
export PYTHONSTARTUP=/x/s.py; python3 /e/bin/bus-send.py --to orchestrator --text 'done: U9'
env PATH=/x/bin /e/bin/status-line.sh 'U9: pushed'
env -S 'git commit -am U9' /e/bin/status-line.sh 'U9: pushed'
ORCH_HOME=/x; $ORCH_HOME/bin/status-line.sh 'U9: pushed'
/e/bin/status-line.sh 'U9: pushed'; grep --pre=sh U9 /x/f
/e/bin/status-line.sh 'U9: pushed'; grep '--filter=x' U9 /x/f
/e/bin/status-line.sh 'U9: pushed'; grep $F U9 /x/f
/e/bin/status-line.sh 'U9: pushed'; grep U9 *
/e/bin/status-line.sh 'U9: pushed'; printf -v PATH /x/bin
/e/bin/status-line.sh 'U9: pushed' > /x/U9.out
/e/bin/status-line.sh 'U9: pushed' >> /x/U9.log 2>&1
/e/bin/status-line.sh 'U9: pushed' >/dev/null2
/e/bin/status-line.sh 'U9: pushed' 2>/dev/./null
/e/bin/status-line.sh 'U9: pushed' &>/dev/null.U9
/e/bin/status-line.sh 'U9: pushed' &&<NL>cd /x
/e/bin/status-line.sh 'U9: pushed' ||<NL>true
/e/bin/status-line.sh 'U9: pushed' |<NL>tail -1
/e/bin/status-line.sh 'U9: pushed' &<NL>echo started
(cd /x && /e/bin/status-line.sh 'U9: pushed')
cat <<'END' > /x/U9.md<NL>x<NL>END<NL>/e/bin/status-line.sh 'U9: pushed'
WORK
while IFS= read -r c; do
  o="$(aged Bash "$(cmdjson "$c")")"
  [[ "$o" != *"fail ledger"* ]] && ok "only reports, the note stays current: $c" || bad "counted as work: $c" "$o"
done <<'REPORT'
cd /w && /e/bin/status-line.sh 'U9: pushed; waits for review && CI' 2>&1
$ORCH_HOME/bin/status-line.sh "U9: pushed (2 files)"; python3 /e/bin/bus-send.py --to orchestrator \<NL> --text "done: U9"
cd "${TEAM_DIR}/status" && $ORCH_HOME/bin/status-line.sh 'U9: pushed'
TEAM_ROLE=impl2 $ORCH_HOME/bin/status-line.sh 'U9: pushed'
export TEAM_ROLE=impl2; /e/bin/status-line.sh 'U9: pushed'
env -u TMUX python3 /e/bin/bus-send.py --to orchestrator --text 'done: U9'
env -u TMUX --unset=STATUS_LINE_DIR TEAM_ROLE=impl2 /e/bin/status-line.sh 'U9: pushed'
"${ORCH_HOME}/bin/status-line.sh" 'U9: pushed'
python3 ${ORCH_HOME}/bin/bus-send.py --to orchestrator --text 'done: U9' | tail -n 5
/e/bin/status-line.sh 'U9: pushed' 2>&1 | head -3
/e/bin/status-line.sh 'U9: pushed'; echo "rc=$?"
/e/bin/status-line.sh 'U9: pushed' >/dev/null 2>&1; true
python3 /e/bin/bus-inbox.py status impl2 | grep -c U9
ls $TEAM_DIR/handoff; cat $TEAM_DIR/status/impl2.log | cut -c1-80 | wc -l; /e/bin/status-line.sh 'U9: pushed'
printf '%s\n' 'U9: pushed' && python3 /e/bin/bus-send.py --to orchestrator --text 'done: U9'
REPORT
o="$(aged Write "{\"file_path\": \"$T/team/handoff/U7.md\", \"content\": \"state: waits for U9\"}")"
[[ "$o" != *"fail ledger"* ]] && ok "the note of another unit that names this one does not age its note" || bad "another unit's note counted as work" "$o"
for f in "$T/team/handoff/../U7.md" "$T/wt/handoff/U7.md"; do
  o="$(aged Write "{\"file_path\": \"$f\", \"content\": \"state: waits for U9\"}")"
  [[ "$o" == *"U9 (in-progress, note older than your work on it at "* ]] && ok "a file that is no note of the run ages it: ${f#"$T"/}" || bad "not counted as work: $f" "$o"
done
o="$(python3 "$repo/bin/lib/role_state.py" check --role impl2 --team-dir "$T/team" --jsonl "$T/no-such.jsonl" --messages "$T/messages.log" 2>&1)"
[[ "$o" == *"fail ledger: 1 unit(s) owned and not finished, with no current handoff note: U9 (in-progress, note age unknown, transcript unreadable)"* ]] &&
  ok "a transcript that cannot be read: the note does not count" || bad "unreadable transcript" "$o"
transcript impl2 150000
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

echo "4. the idle wait (a stand-in boundary plays a sequence; the sleep only records)"
cat > "$T/bseq-boundary" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$T/bcalls"
o="\$(head -1 "$T/bseq" 2>/dev/null)"; sed -i 1d "$T/bseq" 2>/dev/null
case "\$o" in
  ok)      echo "boundary: \$1: ok (context 150000 tokens, transcript idle 300s)"; exit 0 ;;
  idle\ *) echo "boundary: \$1: fail idle: transcript changed \${o#idle }s ago (needs 60s)" ;;
  busy)    echo "boundary: \$1: fail pane: a turn is running (busy marker)" ;;
  ledger)  echo "boundary: \$1: fail ledger: 2 unit(s) owned and not finished, with no current handoff note: \${LEDGER_UNITS:-U1 (paused, no note), U3 (review, note older than your work on it at 10:00Z)}" ;;
  nopid)   echo "boundary: \$1: fail idle: no pane pid" ;;
  *)       echo "boundary: \$1: fail test: sequence exhausted" ;;
esac
exit 1
EOF
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$1" >> "%s/sleeps"\n' "$T" > "$T/rec-sleep"
chmod +x "$T/bseq-boundary" "$T/rec-sleep"
seq_() { printf '%s\n' "$@" > "$T/bseq"; : > "$T/bcalls"; : > "$T/sleeps"; : > "$T/bus.log"; }
sleeps() { tr '\n' ' ' < "$T/sleeps" | sed 's/ $//'; }
calls() { wc -l < "$T/bcalls"; }
W() { DISPATCH_BOUNDARY="$T/bseq-boundary" DISPATCH_SLEEP="$T/rec-sleep" bash "$repo/bin/dispatch.sh" "$@" 2>&1; }
pane impl1; : > "$T/impl1.log"
seq_ "idle 30" ok
o="$(W impl1 U7.md --unit U7)"; rc=$?
[ "$rc" = 0 ] && [[ "$o" == *"at a unit boundary (ok "*") after waiting 30s for it to go idle; cleared and re-briefed"* ]] && [ "$(head -1 "$T/impl1.log")" = /clear ] &&
  [ ! -s "$T/bus.log" ] && ok "idle 30 s ago, then idle: cleared after one wait" || bad "idle then clear" "rc=$rc $o"
[ "$(sleeps)" = 30 ] && [ "$(calls)" = 2 ] && ok "slept 30 s (60 - 30), checked twice" || bad "idle sleeps" "sleeps=$(sleeps) calls=$(calls)"
grep -q ' CLEAR role=impl1 unit=U7 .*waited=30s$' <<<"$(tail -1 "$T/team/dispatch.log")" && ok "the CLEAR line records waited=30s" || bad "clear log" "$(tail -1 "$T/team/dispatch.log")"
seq_ "idle 30" "idle 5"
o="$(W impl1 U7.md --unit U7)"
[[ "$o" == *"sent on the bus (no clear: fail idle: transcript changed 5s ago (needs 60s)) after waiting 30s for it to go idle"* ]] && [ -s "$T/bus.log" ] &&
  [ "$(sleeps)" = 30 ] && [ "$(calls)" = 2 ] && ok "written again during the wait: the bus, no second wait (55 s needed, 30 s left)" || bad "idle persists" "$o sleeps=$(sleeps)"
grep -q ' BUS role=impl1 unit=U7 .*waited=30s why=no clear: fail idle: transcript changed 5s ago' <<<"$(tail -1 "$T/team/dispatch.log")" &&
  ok "the BUS line records waited=30s and the last reason" || bad "bus log" "$(tail -1 "$T/team/dispatch.log")"
seq_ "idle 30"
o="$(DISPATCH_IDLE_WAIT_S=20 W impl1 U7.md)"
[[ "$o" == *"sent on the bus (no clear: fail idle: transcript changed 30s ago (needs 60s))" ]] && [ -z "$(sleeps)" ] && [ "$(calls)" = 1 ] &&
  ok "a wait longer than the budget (30 s of 20 s) is not started" || bad "budget" "$o sleeps=$(sleeps)"
seq_ "idle 10" "idle 55" ok
o="$(W impl1 U7.md --dry-run)"
[ "$(sleeps)" = "50 5" ] && [[ "$o" == *"would clear and re-brief (ok "*") after waiting 55s for it to go idle"* ]] && [ ! -s "$T/bus.log" ] &&
  ok "two waits (50, then 5) within 60 s; --dry-run waits the same way and sends nothing" || bad "two waits" "$o sleeps=$(sleeps)"
seq_ busy ok
o="$(W impl1 U7.md)"
[[ "$o" == *"sent on the bus (no clear: fail pane: a turn is running (busy marker))" ]] && [ -z "$(sleeps)" ] && [ "$(calls)" = 1 ] &&
  ! grep -q handoff "$T/bus.log" && ok "a busy pane is not waited for: the bus at once, no handoff request" || bad "busy" "$o sleeps=$(sleeps) calls=$(calls)"
seq_ "idle 30" ledger
o="$(W impl1 U7.md)"
[[ "$o" == *"sent on the bus (no clear: fail ledger: "*") after waiting 30s"* ]] && [ "$(sleeps)" = 30 ] && [ "$(calls)" = 2 ] &&
  grep -q 'Not cleared: no current handoff note for U1, U3\. First write' "$T/bus.log" &&
  ok "idle, then a ledger failure: the bus at once, asking for the notes of U1 and U3" || bad "idle then ledger" "$o / $(cat "$T/bus.log")"
seq_ nopid
o="$(W impl1 U7.md)"
[[ "$o" == *"sent on the bus (no clear: fail idle: no pane pid)" ]] && [ -z "$(sleeps)" ] && ok "another idle failure: the bus at once" || bad "nopid" "$o"
seq_ "idle 30" ok
o="$(DISPATCH_IDLE_WAIT_S=0 W impl1 U7.md)"
[[ "$o" == *"sent on the bus (no clear: fail idle: transcript changed 30s ago (needs 60s))" ]] && [ -z "$(sleeps)" ] &&
  ok "DISPATCH_IDLE_WAIT_S=0 turns the wait off" || bad "wait off" "$o"

echo "5. a long dispatch: the bus line stays within the 400 characters the /is listener shows, the whole text goes in a file"
LU="LONG-UNIT-$(printf 'A%.0s' $(seq 1 180))"; LN="$(printf 'n%.0s' $(seq 1 119))Z"; LB="$T/team/$LU.md"; : > "$LB"
U4="$LU-1 (paused, no note), $LU-2 (review, no note), $LU-3 (paused, note older than your work on it at 10:00Z), $LU-4 (acked, no note)"
textfile() { grep -oE "$T/team/dispatch-text/[^ ]+\.md" <<<"$1" | head -1; }
seq_ ledger
o="$(LEDGER_UNITS="$U4" W impl1 "$LB" --unit "$LU" --note "$LN")"; rc=$?
line="$(sed -n 's/^impl1|//p' "$T/bus.log")"; f="$(textfile "$line")"
[ "$rc" = 0 ] && [ -n "$line" ] && [ ${#line} -le 400 ] && [[ "$line" == dispatch* ]] && grep -q 'not a bus ack' <<<"$line" && grep -q handoff <<<"$line" &&
  ok "4 units without notes, a 190-character unit id, a long note: the bus line is ${#line} characters, start and handoff request kept" || bad "long line" "rc=$rc len=${#line}: $line"
[ -n "$f" ] && grep -qF "$LN" "$f" && grep -qF "brief $LB." "$f" && grep -qF "$T/team/handoff/<UNIT>.md" "$f" && [ "$(grep -oF "$LU-" "$f" | wc -l)" = 4 ] &&
  ok "the file it names holds the note, the brief, the handoff request and all 4 units" || bad "text file" "f=$f: $(cat "$f" 2>/dev/null)"
seq_ busy
o="$(W impl1 "$LB" --unit U7 --note "$LN")"
line="$(sed -n 's/^impl1|//p' "$T/bus.log")"; f="$(textfile "$line")"
[ ${#line} -le 400 ] && [[ "$line" == "dispatch U7: "*"Read $f first: "* ]] && ! grep -q handoff <<<"$line" && grep -qF "$LN" "$f" && grep -qF "brief $LB." "$f" &&
  ok "no handoff request (busy pane), long brief and note: the line is ${#line} characters, the brief and the note in the file" || bad "plain long line" "len=${#line}: $line"
mkdir -p "$T/team2"; : > "$T/team2/dispatch-text"; cp "$T/team/U7.md" "$T/team2/U7.md"
seq_ ledger
o="$(TEAM_DIR="$T/team2" LEDGER_UNITS="$U4" W impl1 U7.md --unit U7 --note "$LN")"
line="$(sed -n 's/^impl1|//p' "$T/bus.log")"
[ "$line" = "dispatch U7: brief $T/team2/U7.md. Not cleared: write the missing handoff notes first. Start it; record the start with status-line.sh, not a bus ack." ] &&
  grep -q 'could not write' <<<"$o" && grep -q 'TEXTFILE-FAILED' "$T/team2/dispatch.log" &&
  ok "the file cannot be written: the line keeps the unit, the brief and the handoff request, and says so" || bad "unwritable" "$o / $line"
n0="$(ls "$T/team/dispatch-text" | wc -l)"; seq_ ledger
o="$(LEDGER_UNITS="$U4" W impl1 "$LB" --unit "$LU" --note "$LN" --dry-run)"
[ "$(ls "$T/team/dispatch-text" | wc -l)" = "$n0" ] && grep -qF "$LN" <<<"$o" && [ ! -s "$T/bus.log" ] &&
  ok "--dry-run writes no file and prints the whole text" || bad "long dry run" "$o"
whole="dispatch U7: brief $T/team/U7.md. $LN Start it; record the start with status-line.sh, not a bus ack."
seq_ busy; DISPATCH_LINE_MAX=${#whole} W impl1 U7.md --unit U7 --note "$LN" >/dev/null
[ "$(sed -n 's/^impl1|//p' "$T/bus.log")" = "$whole" ] && ok "a line of exactly the limit goes out unchanged" || bad "at the limit" "$(cat "$T/bus.log")"
seq_ busy; DISPATCH_LINE_MAX=$(( ${#whole} - 1 )) W impl1 U7.md --unit U7 --note "$LN" >/dev/null
line="$(sed -n 's/^impl1|//p' "$T/bus.log")"
[ ${#line} -lt ${#whole} ] && [ "$(cat "$(textfile "$line")")" = "$whole" ] && ok "one character over: a shorter line names the file with the whole text" || bad "over the limit" "$line"

echo "6. the ledger entry of the unit being dispatched"
[ "$(sort -u "$T/bcalls")" = "impl1 --dispatched-unit U7" ] && ok "--unit U7: the boundary check gets --dispatched-unit U7" || bad "unit passed" "$(cat "$T/bcalls")"
seq_ "idle 30" ok; W impl1 U7.md --unit U7 --dry-run >/dev/null
[ "$(sort -u "$T/bcalls")" = "impl1 --dispatched-unit U7" ] && [ "$(calls)" = 2 ] && ok "and again after an idle wait" || bad "unit after wait" "$(cat "$T/bcalls")"
seq_ busy; W impl1 U7.md --dry-run >/dev/null
[ "$(cat "$T/bcalls")" = impl1 ] && ok "no --unit: the check gets the role only" || bad "no unit" "$(cat "$T/bcalls")"
# U1: assigned to impl2 by the orchestrator right before the dispatch, no handoff note.
cp "$T/team/state.md" "$T/state.before"
D1() { cp "$T/state.before" "$T/team/state.md"; printf '\n## unit: U1\nowner: impl2\nstatus: assigned\nbrief: tasks/U1.md\n' >> "$T/team/state.md"; transcript impl2 150000 "$@"; }
pane impl2
D1
o="$(bnd impl2 --dispatched-unit U1)"
[[ "$o" == "boundary: impl2: ok "*"; ledger: U1 exempt: dispatched, not started)" ]] && ok "assigned, no note, never named by the role: does not hold it, and the line says so" || bad "U1 exempt" "$o"
o="$(bnd impl2)"; [[ "$o" == *"fail ledger: "*"U1 (assigned, no note)"* ]] && ok "without --dispatched-unit it holds the role" || bad "U1 without the option" "$o"
o="$(bnd impl2 --dispatched-unit U2)"; [[ "$o" == *"fail ledger: "*"U1 (assigned, no note)"* && "$o" != *exempt* ]] && ok "another unit dispatched: U1 holds the role" || bad "U2 dispatched" "$o"
while IFS='|' read -r tn ti label; do
  D1 "$(toolat 6 "$tn" "$ti")"
  o="$(bnd impl2 --dispatched-unit U1)"
  [[ "$o" == *"fail ledger: "*"U1 (assigned, "* && "$o" != *exempt* ]] && ok "started: $label" || bad "started: $label" "$o"
done <<'CASES'
Edit|{"file_path": "/x/u1-notes.md", "old_string": "a", "new_string": "b"}|an Edit
Bash|{"command": "bin/status-line.sh 'U1: started, reading the brief'"}|a status line
Read|{"file_path": "/t/tasks/U1.md"}|its brief read, no other call
Read|{"file_path": "/t/tasks/u1.md"}|its brief read under a lower-case name
Bash|{"command": "python3 /s/send.py --to orchestrator --text 'question: U1 scope?'"}|a question on the bus
Write|{"file_path": "/t/handoff/U1.md", "content": "x"}|its handoff note written
Bash|{"command": "cat > /x/n.md <<'E'\nU1 started\nE"}|the id after a line break
Write|{"file_path": "/x/n.md", "content": "a\tU1 plan"}|the id after a tab
CASES
D1 "$(toolat 6 Bash '{"command": "git commit -m \"U1B: other unit\" && echo XU1"}')" '{"type":"user","message":{"role":"user","content":"dispatch U1: brief x"}}'
o="$(bnd impl2 --dispatched-unit U1)"; [[ "$o" == *"U1 exempt: dispatched, not started"* ]] && ok "only longer ids in its calls, and the bus line as a user message: not started" || bad "longer ids" "$o"
D1 "$(toolat 6 Bash '{"command": "grep U1 x"}' | sed 's/"type": "assistant"/"type": "assistant", "isSidechain": true/')"
o="$(bnd impl2 --dispatched-unit U1)"; [[ "$o" == *"fail ledger: "* && "$o" != *exempt* ]] && ok "started: a call of a subagent in the same transcript" || bad "side chain" "$o"
D1; sub="$T/projects/$(printf '%s' "$T/wt" | sed 's/[^A-Za-z0-9]/-/g')/sess-impl2/subagents"; mkdir -p "$sub"
toolat 6 Agent '{"prompt": "look at U1"}' > "$sub/agent-a1.jsonl"
o="$(bnd impl2 --dispatched-unit U1)"; [[ "$o" == *"fail ledger: "* && "$o" != *exempt* ]] && ok "started: a call in a subagent's own transcript" || bad "subagent file" "$o"
: > "$sub/agent-a1.jsonl"
RS() { python3 "$repo/bin/lib/role_state.py" check --role impl2 --team-dir "$T/team" --messages "$T/messages.log" --dispatched-unit U1 "$@" 2>&1; }
D1 "$(toolat 6 Edit '{"file_path": "/x/U1.md", "old_string": "a", "new_string": "b"}')" "$(printf '{"type":"user","message":{"content":"%s"}}' "$(head -c 40000 /dev/zero | tr '\0' x)")"
J2="${sub%/subagents}.jsonl"
o="$(RS --jsonl "$J2" --tail-bytes 1000)"; [[ "$o" == *"fail ledger: "* && "$o" != *exempt* ]] && ok "started: the whole transcript is read, not only its tail" || bad "tail" "$o"
D1; o="$(RS --jsonl "$T/no-such.jsonl")"; [[ "$o" == *"fail ledger: "* && "$o" != *exempt* ]] && ok "a transcript that cannot be read: the unit holds the role" || bad "unreadable" "$o"
o="$(RS)"; [[ "$o" == *"fail ledger: "* && "$o" != *exempt* ]] && ok "no transcript: the unit holds the role" || bad "no transcript" "$o"
D1; printf '\n## unit: U3\nowner: impl2\nstatus: review\n' >> "$T/team/state.md"
o="$(bnd impl2 --dispatched-unit U1)"; [[ "$o" == *"fail ledger: 1 unit(s)"*"U3 (review, no note)"* && "$o" != *"U1 ("* ]] && ok "another unit without a note holds the role, U1 is not named" || bad "U3" "$o"
D1; printf 'y\n' >> "$T/wt/f"
o="$(bnd impl2 --dispatched-unit U1)"; [[ "$o" == *"fail worktrees: "* ]] && ok "the other checks still apply (a dirty working tree)" || bad "dirty tree" "$o"
git -C "$T/wt" checkout -q -- f
o="$(bnd impl2 --dispatched-unit)"; r1=$?; o="$(bnd impl2 --other U1)"; r2=$?; [ "$r1$r2" = 22 ] && ok "an option without a value, an unknown option: exit 2" || bad "usage" "$r1 $r2"
cp "$T/state.before" "$T/team/state.md"

echo "7. --idle: the idle clear of the compaction watchdog"
I() { bash "$repo/bin/dispatch.sh" impl1 --idle "$@" 2>&1; }
newpane() { pane impl1 "$@"; : > "$T/impl1.log"; : > "$T/bus.log"; }
newpane
o="$(I --dry-run)"; rc=$?
[ "$rc" = 0 ] && [[ "$o" == "dispatch: impl1: would clear and re-brief (ok "*"; no unit handed out" ]] && [ ! -s "$T/impl1.log" ] && ok "--dry-run at a boundary: rc 0, nothing typed" || bad "idle dry run" "rc=$rc $o"
o="$(I)"; rc=$?
rb="$(sed -n 2p "$T/impl1.log")"
[ "$rc" = 0 ] && [ "$(head -1 "$T/impl1.log")" = /clear ] && [ "$(wc -l < "$T/impl1.log")" = 2 ] && [ ! -s "$T/bus.log" ] &&
  [[ "$rb" == "You were cleared at a unit boundary by the engine (bin/compaction-watchdog.sh: idle at a unit boundary, cleared instead of compacted)."*"your digest $T/team/digests/impl1.md"*"(3) No unit is handed out here: wait for the next message on the bus."* ]] &&
  ok "at a boundary: rc 0, /clear, then a re-brief that hands out no unit; nothing on the bus" || bad "idle clear" "rc=$rc $o / $(cat "$T/impl1.log")"
grep -q ' CLEAR role=impl1 unit=- brief=- ' "$T/team/dispatch.log" && ok "logged in dispatch.log with brief=-" || bad "idle log"
newpane; o="$(DISPATCH_DIGEST=false I)"; rc=$?
[ "$rc" = 3 ] && [ ! -s "$T/impl1.log" ] && [ ! -s "$T/bus.log" ] && ok "the digest fails: rc 3, nothing typed" || bad "idle digest" "rc=$rc $o"
newpane --box 'half typed'; o="$(I)"; rc=$?
[ "$rc" = 3 ] && [[ "$o" == "dispatch: impl1: not cleared (fail pane: text is typed in its input box)" ]] && [ ! -s "$T/impl1.log" ] && [ ! -s "$T/bus.log" ] &&
  ok "not at a boundary: rc 3, nothing typed, nothing on the bus" || bad "idle no boundary" "rc=$rc $o"
newpane --menu; o="$(I)"; rc=$?
[ "$rc" = 4 ] && [[ "$o" == *"not cleared (/clear could not be typed (a menu or dialog is open))" ]] && [ ! -s "$T/bus.log" ] && ok "/clear refused: rc 4, nothing on the bus" || bad "idle menu" "rc=$rc $o"
o="$(I --rebrief-only)"; rc=$?; [ "$rc" = 5 ] && ok "--rebrief-only that cannot be typed: rc 5" || bad "idle rebrief-only refused" "rc=$rc $o"
newpane; o="$(flock "$T/team/.dispatch-impl1.lock" bash "$repo/bin/dispatch.sh" impl1 --idle 2>&1)"; rc=$?
[ "$rc" = 4 ] && [ ! -s "$T/impl1.log" ] && ok "a dispatch to the role is running: rc 4 at once, nothing typed" || bad "idle lock" "rc=$rc $o"
( for _ in $(seq 1 100); do grep -q '^/clear' "$T/impl1.log" 2>/dev/null && break; sleep 0.1; done; sleep 1.5; command tmux -L "$SOCK" send-keys -t "$SES:impl1" -l draft ) &
o="$(I)"; rc=$?; wait "$!"
[ "$rc" = 5 ] && [ "$(cat "$T/impl1.log")" = /clear ] && [[ "$o" == *"CLEARED but the re-brief was NOT typed"*"bin/dispatch.sh impl1 --idle --rebrief-only" ]] &&
  ok "text typed into the box after the /clear: rc 5, and the retry command is named" || bad "idle re-brief refused" "rc=$rc $o / $(cat "$T/impl1.log")"
newpane; o="$(I --rebrief-only)"; rc=$?
[ "$rc" = 0 ] && [ "$(wc -l < "$T/impl1.log")" = 1 ] && grep -q '^You were cleared .*No unit is handed out here' "$T/impl1.log" && ok "--rebrief-only: the re-brief alone" || bad "idle rebrief-only" "rc=$rc $o"
o="$(I --unit U7)"; r1=$?; o="$(bash "$repo/bin/dispatch.sh" impl1 - 2>&1)"; r2=$?; [ "$r1$r2" = 22 ] && ok "--idle with a unit, or - as a brief: rc 2" || bad "idle usage" "$r1 $r2"
newpane; mkdir -p "$T/home/.claude"; ln -sfn "$T/sessions" "$T/home/.claude/sessions"; ln -sfn "$T/projects" "$T/home/.claude/projects"
wd() { env HOME="$T/home" COMPACT_TEST_SOURCE=1 COMPACT_SOCKET="$SOCK" COMPACT_SESSION="$SES" COMPACT_LOG="$T/wd.log" COMPACT_BUS_SINK="$T/wd.bus" NOTIFY_SINK=/dev/null \
  WATCH_ALERT_SINK=/dev/null bash -c '. "$0/bin/compaction-watchdog.sh" >/dev/null; idle_clear_try "$@"' "$repo" "$@" 2>&1; }
o="$(wd impl1 "$SES:impl1" 300 85)"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/impl1.log" ] && grep -q 'IDLE-CLEAR wait: at a unit boundary at 85%, idle 300s of 1200s' "$T/wd.log" && ok "the watchdog with the real dispatch.sh, idle 300 s: waits, nothing typed" || bad "wd wait" "rc=$rc $o $(cat "$T/wd.log")"
o="$(wd impl1 "$SES:impl1" 1300 85)"; rc=$?
[ "$rc" = 0 ] && [ "$(head -1 "$T/impl1.log")" = /clear ] && [ "$(wc -l < "$T/impl1.log")" = 2 ] && grep -q 'IDLE-CLEAR: context 85%, idle 1300s: cleared and re-briefed instead of compacted' "$T/wd.log" &&
  [ ! -s "$T/team/health/clear-rebrief-pending-impl1" ] && ok "idle 1300 s: /clear and the re-brief typed, no marker left" || bad "wd clear" "rc=$rc $o $(cat "$T/wd.log")"

echo "dispatch.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
