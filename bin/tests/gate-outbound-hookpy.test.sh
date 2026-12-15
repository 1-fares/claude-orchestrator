#!/usr/bin/env bash
# gate-outbound-hookpy.test.sh: the python of the outbound hooks runs through bin/lib/hook-py.sh.
#   gate-outbound-reply.sh: a crash, a timeout or an unreadable input in the parse, the recipient list or the credential
#   check, or a missing or cut-short lib, refuses the send; a recipient that is not a readable address is refused, not
#   dropped. Before, each failure gave empty fields and the send went out unchecked.
#   gate-outbound-draft.sh: the length read refuses on failure; plus the rule itself (600 characters, CLASS-4 log line).
#   record-outbound-send.sh: the send already happened, so a failed record is one line in the fail-open log.
# The rules of the reply gate are in gate-outbound-reply.test.sh. Hermetic: copies of bin/hooks and bin/lib under a temp
# dir, a temp TEAM_DIR, no network, no tmux.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TD="$(mktemp -d)"; trap 'rm -rf -- "$TD"' EXIT
export TEAM_DIR="$TD/team" OUTBOUND_ALLOWLIST="$TD/allowlist.txt"; mkdir -p "$TEAM_DIR/health" "$TEAM_DIR/reports"
export GATE_URL_RE='example-gate\?p=([A-Za-z0-9!._~-]+)' GATE_LOGIN_RE='admin@example\.com\s*/\s*`?([^\s`<]+)'
CHAT='19:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa@thread.v2'
printf '%s\n' "$CHAT" '*@example.com' > "$OUTBOUND_ALLOWLIST"
SKIPS="$TEAM_DIR/health/gate-failopen-skips.log"
fail=0; ok() { printf '  ok   %s\n' "$1"; }; bad() { printf '  FAIL %s\n' "$1"; fail=1; }

# fresh <name>: a copy of bin/hooks and bin/lib under $TD/<name>; sets D (its root)
fresh() { D="$TD/$1"; mkdir -p "$D/bin"; cp -r "$repo/bin/hooks" "$D/bin/hooks"; cp -r "$repo/bin/lib" "$D/bin/lib"; }
# crash <lib file> <function> [line]: put a line (default: a raise) at the start of that function in the copy
crash() {
  python3 - "$D/bin/lib/$1" "$2" "${3:-raise RuntimeError(\"injected for the test\")}" <<'PY'
import sys
path, fn, new = sys.argv[1:4]
lines = open(path).read().split("\n")
hits = [i for i, l in enumerate(lines) if l.startswith("def %s(" % fn)]
if len(hits) != 1:
    sys.exit("crash: def %s not found once" % fn)
lines.insert(hits[0] + 1, "    " + new)
open(path, "w").write("\n".join(lines))
PY
}
raw() { # raw <hook> <stdin> -> rc; stderr in $out
  out="$(printf '%s' "$2" | ORCH_HOME="$D" bash "$D/bin/hooks/$1.sh" 2>&1 >/dev/null)"; }
call() { # call <hook> <tool> <tool_input as JSON>
  raw "$1" "$(python3 -c 'import json,sys; print(json.dumps({"tool_name": sys.argv[1], "tool_input": json.loads(sys.argv[2])}))' "mcp__ms365__$2" "$3")"; }
mail() { # mail <to> <body>: the reply gate on a mail
  call gate-outbound-reply mail_send "$(python3 -c 'import json,sys; print(json.dumps({"to": [sys.argv[1]], "subject": "x", "body": sys.argv[2]}))' "$1" "$2")"; }
chat() { # chat <body_html>: the reply gate on a chat message
  call gate-outbound-reply teams_chat_send "$(python3 -c 'import json,sys; print(json.dumps({"chat_id": sys.argv[1], "body_html": sys.argv[2]}))' "$CHAT" "$1")"; }
refused() { # refused <rc> <stderr substring> <label>
  if [ "$1" = 2 ] && [[ "$out" == *"$2"* ]]; then ok "$3"; else bad "$3 (rc=$1): $out"; fi; }
allowed() { if [ "$1" = 0 ]; then ok "$2"; else bad "$2 (rc=$1): $out"; fi; }

echo "1. controls on an intact copy"
fresh intact
mail manager@example.com "plain text"; allowed $? "a mail to a listed domain"
mail stranger@other.invalid "plain text"; refused $? "RULE 10" "a mail to an unlisted address: refused by the allow-list"
chat "<p>The report is attached.</p>"; allowed $? "a plain chat message"
[ ! -e "$SKIPS" ] && ok "nothing in the fail-open log" || bad "fail-open log: $(cat "$SKIPS")"

echo "2. a crash in any python part of the reply gate: refused"
fresh crash-parse; crash gate_outbound_reply.py sub_parse
mail manager@example.com "plain text"; refused $? "BLOCKED (outbound gate)" "the parse"
fresh crash-targets; crash gate_outbound_reply.py sub_targets
mail stranger@other.invalid "plain text"; refused $? "BLOCKED (outbound gate)" "the recipient list"
m="Open https://dev.example.com/example-gate?p=GateValue-9 first."
printf '{"dev": {"gate": "GateValue-9", "password": "", "verified_at": "%s"}}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$TEAM_DIR/health/env-logins.json"
fresh crash-cred; crash gate_outbound_reply.py sub_credentials
mail manager@example.com "$m"; refused $? "BLOCKED (outbound gate)" "the credential check"
fresh cred-intact
mail manager@example.com "$m"; allowed $? "control: the same mail, the check intact and the credential fresh"
out="$(printf '{"tool_name":"mcp__ms365__mail_send","tool_input":{"to":["manager@example.com"],"body":"%s"}}' "$m" | GATE_CRED_MAX_AGE_SEC=15m ORCH_HOME="$D" bash "$D/bin/hooks/gate-outbound-reply.sh" 2>&1 >/dev/null)"
refused $? "check credentials" "a maximum age that is not a number"

echo "3. a check past its ceiling: refused, and its python is gone"
fresh slow; crash gate_outbound_reply.py sub_targets 'import os, time; open(os.environ["PIDF"], "w").write(str(os.getpid())); time.sleep(60)'
sed -i 's/hook_py "outbound gate" 10/hook_py "outbound gate" 1/' "$D/bin/hooks/gate-outbound-reply.sh"
export PIDF="$TD/slow.pid"
mail manager@example.com "plain text"; refused $? "did not finish within 1 s" "refused, the ceiling named"
p="$(cat "$PIDF" 2>/dev/null)"; [ -n "$p" ] && [ ! -e "/proc/$p" ] && ok "no python left behind" || bad "python pid '$p' still there or never started"

echo "4. the logic file or the runner missing or cut short: refused"
fresh nolib; mv "$D/bin/lib/gate_outbound_reply.py" "$TD/aside.py"
mail manager@example.com "plain text"; refused $? "missing, empty or cut short" "no lib"
fresh cutlib; head -n 60 "$TD/aside.py" > "$D/bin/lib/gate_outbound_reply.py"
mail manager@example.com "plain text"; refused $? "cut short" "a cut-short lib"
fresh norunner; mv "$D/bin/lib/hook-py.sh" "$TD/aside.sh"
mail manager@example.com "plain text"; refused $? "hook-py.sh is missing" "no runner"
call gate-outbound-draft mail_send '{"body": "x"}'; refused $? "hook-py.sh is missing" "no runner: the draft gate too"

echo "5. input the gate cannot read: one BLOCKED line, no traceback"
fresh unreadable
unread() { # unread <label> <raw stdin>
  raw gate-outbound-reply "$2"; local rc=$?
  [ "$rc" = 2 ] && [ "$(grep -c . <<<"$out")" = 1 ] && [[ "$out" == "BLOCKED (outbound gate): check parse could not read this tool input ("*", at line "[0-9]*"); refused (fail closed)." ]] \
    && ok "$1" || bad "$1 (rc=$rc): $out"; }
unread "not JSON" '{not json'
unread "a JSON list" '[1,2]'
unread "a tool_input that is a string" '{"tool_name": "mcp__ms365__mail_send", "tool_input": "to someone"}'
unread "a body that is an object" '{"tool_name": "mcp__ms365__mail_send", "tool_input": {"to": "manager@example.com", "body": {"a": 1}}}'
unread "a lone surrogate in a mail" '{"tool_name": "mcp__ms365__mail_send", "tool_input": {"to": "manager@example.com", "body": "Did you try the link again? \ud800"}}'
unread "a lone surrogate in a chat message" "{\"tool_name\": \"mcp__ms365__teams_chat_send\", \"tool_input\": {\"chat_id\": \"$CHAT\", \"body_html\": \"I will follow up on it. \\ud800\"}}"
for n in 'null' '5' '["mcp__ms365__mail_send"]'; do
  raw gate-outbound-reply "{\"tool_name\": $n, \"tool_input\": {\"chat_id\": \"$CHAT\", \"body_html\": \"x\"}}"
  refused $? "tool_name" "tool_name $n"
done
chat "<p>I will follow up on it.</p>"; refused $? "RULE 14" "control: the chat message without the surrogate is refused by its rule"
mail manager@example.com "Did you try the link again?"; refused $? "RULE 13" "control: the mail without the surrogate is refused by its rule"

echo "6. a recipient the gate cannot read as an address: refused, not dropped from the list"
fresh recipients
to() { call gate-outbound-reply mail_send "{\"to\": $1, \"subject\": \"x\", \"body\": \"plain text\"}"; }
for t in '["é@other.invalid"]' '["Stranger <x@other>"]' '"manager@example.com, é@other.invalid"' '["é@other.invalid; manager@example.com"]' \
         '[{"emailAddress": {"address": "x@other.invalid"}}]' '["Somebody"]' '{"address": "x@other.invalid"}' \
         '[{"address": " ", "email": "x@other.invalid"}]' '[{"address": "manager@example.com", "emailAddress": {"address": "x@other.invalid"}}]' \
         '["manager@example.com <x@other.invalid>"]' '["a@other.invalid@example.com"]' '["x@"]' \
         '["manager@example.com <@other.invalid:x@example.com>"]' '["@other.invalid:x@example.com"]' '["other.invalid:x@example.com"]' \
         '["x@other.invalid<manager@example.com>"]' '["Doe<@bob>"]' '5' '[5]'; do
  to "$t"; refused $? "RULE 10" "refused: to=$t"
done
for t in '["Manager <manager@example.com>"]' '["manager@example.com", "boss@example.com"]' '"manager@example.com; boss@example.com"' '[{"address": "manager@example.com"}]' \
         "[\"o'brien@example.com\"]" '["manager@example.com (cc @bob)"]' '["Team @ Work <manager@example.com>"]' '["manager@example.com."]' \
         '["Zoé <é@example.com>"]' '["mailto:manager@example.com"]' '{"address": "manager@example.com"}' '["Doe<manager@example.com>"]' \
         '["\"Doe\"<manager@example.com>"]' '["\"manager\"@example.com"]' '["manager@example.com(c)"]' '["MANAGER@Example.COM"]'; do
  to "$t"; allowed $? "allowed: to=$t"
done

# A word beside an address that is neither an address nor a display name or a comment would be a recipient nobody checked.
for t in '"manager@example.com, bob"' '"bob; manager@example.com"' '"manager@example.com bob"' '["manager@example.com, bob"]' '"manager@example.com, @bob"' \
         '"manager@example.com, Bob <bob>"' '"bob, Manager <manager@example.com>"' '"manager@example.com; x＠other.invalid"' \
         '[{"address": "manager@example.com, bob"}]' '[{"address": "bob", "email": "manager@example.com"}]' '{"to": ["manager@example.com", "bob"]}'; do
  to "$t"; refused $? "RULE 10 (gate): the recipient" "refused: to=$t"
done
for t in '"Manager <manager@example.com>, \"Boss, The\" <boss@example.com>"' '["Boss, The <boss@example.com>"]' '"manager@example.com,"' '"manager@example.com boss@example.com"' \
         '[{"emailAddress": {"address": "manager@example.com", "name": "The Manager"}, "type": "required"}]' '["Boss (The) <boss@example.com> (old)"]'; do
  to "$t"; allowed $? "allowed: to=$t"
done

echo "7. accented text passes, also when python's stdio would be ASCII"
fresh utf8
for e in "LANG=C.UTF-8" "PYTHONIOENCODING=ascii" "LC_ALL=POSIX PYTHONUTF8=0"; do
  # shellcheck disable=SC2086 # $e is one or two assignments
  out="$(printf '{"tool_name": "mcp__ms365__mail_send", "tool_input": {"to": ["manager@example.com"], "subject": "größer", "body": "Zoé, the größer build is on dev."}}' \
    | env $e ORCH_HOME="$D" bash "$D/bin/hooks/gate-outbound-reply.sh" 2>&1 >/dev/null)"
  allowed $? "$e"
done
mail manager@example.com "Zoé, did you try the link again?"; refused $? "RULE 13" "control: accented text still gets its checks"

echo "8. the draft gate: the rule, and a length read that fails refuses"
fresh draft
long="$(printf 'word %.0s' $(seq 1 140))"   # 700 characters
draft() { call gate-outbound-draft mail_send "$(python3 -c 'import json,sys; print(json.dumps({"to": ["manager@example.com"], "body": sys.argv[1]}))' "$1")"; }
draft "short"; allowed $? "a short message needs no draft"
draft "$long"; refused $? "class 4" "700 characters without a logged draft"
printf '%s CLASS-4 subagent-fable draft outcome=returned\n' "$(date -u -d '40 minutes ago' +%Y-%m-%dT%H:%M:%SZ)" > "$TEAM_DIR/reports/fable-calls.log"
draft "$long"; refused $? "class 4" "a draft logged 40 minutes ago"
printf '%s CLASS-4 subagent-fable draft outcome=returned\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$TEAM_DIR/reports/fable-calls.log"
draft "$long"; allowed $? "a draft logged now"
mv "$TEAM_DIR/reports/fable-calls.log" "$TD/calls.aside"
raw gate-outbound-draft 'not json'; refused $? "BLOCKED (outbound draft gate)" "input that is not JSON"
call gate-outbound-draft mail_send '{"body": {"a": 1}}'; refused $? "not a string" "a body that is an object"
mkdir -p "$TD/nopy"; printf '#!/usr/bin/env bash\nexit 1\n' > "$TD/nopy/python3"; chmod +x "$TD/nopy/python3"
out="$(printf '{"tool_name":"mcp__ms365__mail_send","tool_input":{"body":"%s"}}' "$long" | PATH="$TD/nopy:$PATH" ORCH_HOME="$D" bash "$D/bin/hooks/gate-outbound-draft.sh" 2>&1 >/dev/null)"
refused $? "BLOCKED (outbound draft gate)" "a python that fails"

echo "9. the send recorder: a failure cannot refuse a send that happened, so it is logged"
sent="{\"tool_name\": \"mcp__ms365__teams_chat_send\", \"tool_input\": {\"chat_id\": \"$CHAT\", \"body_html\": \"x\"}, \"tool_response\": {\"status\": \"sent\", \"message_id\": \"1\"}}"
REC="$TEAM_DIR/health/outbound-last-send.${CHAT//[^A-Za-z0-9]/_}"
fresh rec; raw record-outbound-send "$sent"; rc=$?
[ "$rc" = 0 ] && [ -s "$REC" ] && [ ! -e "$SKIPS" ] && ok "control: recorded, nothing logged" || bad "recorder control (rc=$rc): $(ls "$TEAM_DIR/health")"
mv "$REC" "$TD/rec.aside"
fresh rec-crash; crash record_outbound_send.py main; raw record-outbound-send "$sent"; rc=$?
[ "$rc" = 0 ] && [ ! -e "$REC" ] && grep -q 'send recorder: check 3 (send record) not applied (fail open): .*RuntimeError: injected' "$SKIPS" \
  && ok "a crash: exit 0, one line in the fail-open log" || bad "recorder crash (rc=$rc): $(cat "$SKIPS" 2>&1)"
fresh rec-norunner; mv "$D/bin/lib/hook-py.sh" "$TD/aside2.sh"; raw record-outbound-send "$sent"; rc=$?
[ "$rc" = 0 ] && grep -q 'send recorder: .*(fail open): bin/lib/hook-py.sh is missing' "$SKIPS" && ok "no runner: exit 0, logged" || bad "recorder without the runner (rc=$rc): $(cat "$SKIPS" 2>&1)"
fresh rec-noteam; mkdir -p "$TD/cwd" "$TD/home"
(cd "$TD/cwd" && printf '%s' "$sent" | env -u TEAM_DIR HOME="$TD/home" ORCH_HOME="$D" bash "$D/bin/hooks/record-outbound-send.sh" 2>/dev/null); rc=$?
[ "$rc" = 0 ] && [ -z "$(ls -A "$TD/cwd")" ] && grep -q 'send recorder: .*(fail open): .*no team directory' "$TD/home/.cache/claude-gates/gate-failopen-skips.log" 2>/dev/null \
  && ok "no team directory: nothing written to the current directory, logged" || bad "no team directory (rc=$rc): $(ls -R "$TD/cwd" "$TD/home")"

[ "$fail" = 0 ] && echo "gate-outbound-hookpy.test: PASS" || { echo "gate-outbound-hookpy.test: FAIL"; exit 1; }
