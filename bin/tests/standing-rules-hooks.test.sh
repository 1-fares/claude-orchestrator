#!/usr/bin/env bash
# standing-rules-hooks.test.sh: the deviation report of bin/hooks/hooks-common.sh (through
# bin/hooks/standing-rules.sh), the daily cap of bin/hooks/fable-call-log.sh, and the settings examples in docs/.
# Pure: hook payloads on stdin and a scratch TEAM_DIR at one literal path; no tmux, no claude.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S=/tmp/standing-rules-hooks-test
rm -rf /tmp/standing-rules-hooks-test
mkdir -p /tmp/standing-rules-hooks-test/td/reports /tmp/standing-rules-hooks-test/td/health
trap 'rm -rf /tmp/standing-rules-hooks-test' EXIT
# ORCH_HOME points at the scratch dir: no RULES-IN-FORCE.md and no CLAUDE.md there.
export TEAM_DIR="$S/td" ORCH_HOME="$S"
RULES="$repo/bin/hooks/standing-rules.sh"
FABLE="$repo/bin/hooks/fable-call-log.sh"
LOG="$S/td/reports/fable-calls.log"
today="$(date -u +%Y-%m-%d)"; yesterday="$(date -u -d yesterday +%Y-%m-%d)"; tomorrow="$(date -u -d tomorrow +%Y-%m-%d)"
fail=0; ok() { printf '  ok   %s\n' "$1"; }; bad() { printf '  FAIL %s\n' "$1"; fail=1; }
dev() { printf '{"hook_event_name":"UserPromptSubmit","prompt":"x"}' | bash "$RULES" 2>&1; }
fable() { # fable <event>: an Agent call with model fable and a CLASS-1 prompt
  printf '{"hook_event_name":"%s","tool_name":"Agent","tool_input":{"model":"fable","prompt":"CLASS-1: why did it stall"}}' "$1" | bash "$FABLE" 2>&1
}
calls() { local i; for i in $(seq 1 "$1"); do printf '%sT08:00:00Z CLASS-1 subagent-fable call %s outcome=returned\n' "$today" "$i"; done; }
manual() { local i; for i in $(seq 1 "$1"); do printf '%sT08:00:01Z CLASS-1 call %s summary by hand returned\n' "$today" "$i"; done; }

echo "1. rule 9: ## unit: sections with an optional due: line"
cat > "$S/td/state.md" <<EOF
# Team state: test

## unit: late-one
owner: implementer
status: in-progress
due: $yesterday

## unit: closed-late
owner: tester
status: Done
due: $yesterday

## unit: no-due
owner: tester
status: todo

## unit: due-later
status: todo
due: $tomorrow

## unit: late-two
status: blocked-on:reviewer
due: ${yesterday}T12:00Z
EOF
out="$(dev)"
[[ "$out" == *"DEVIATION rule 9: overdue units in state.md: late-one late-two"* ]] && ok "overdue units named, closed / undated / future ones not" || bad "rule 9 output: $out"
printf '## unit: a\nstatus: todo\n\n## unit: b\nstatus: done\n' > "$S/td/state.md"
out="$(dev)"; [[ "$out" != *"rule 9"* ]] && ok "no due: lines, no rule 9 line" || bad "rule 9 fired without due lines: $out"

echo "2. rule 3: the mute file holds an epoch or a date string"
printf '%s\n' "$(( $(date +%s) + 3600 ))" > "$S/td/health/maintenance-until"
out="$(dev)"; [[ "$out" == *"NOTE rule 3"* ]] && ok "future epoch mute reported" || bad "epoch mute missed: $out"
printf '%s\n' "$tomorrow 08:00 UTC" > "$S/td/health/maintenance-until"
out="$(dev)"; [[ "$out" == *"NOTE rule 3"* ]] && ok "future date-string mute reported" || bad "date mute missed: $out"
printf '%s\n' "$(( $(date +%s) - 60 ))" > "$S/td/health/maintenance-until"
out="$(dev)"; [[ "$out" != *"rule 3"* ]] && ok "past epoch mute silent" || bad "past mute reported: $out"
printf 'next tuesdai\n' > "$S/td/health/maintenance-until"
out="$(dev)"; [[ "$out" != *"rule 3"* ]] && ok "unparseable mute silent" || bad "garbage mute reported: $out"
# A relative value resolves anew at every read and never ends: no mute for the pages, so no note.
printf '+2 hours\n' > "$S/td/health/maintenance-until"
out="$(dev)"; [[ "$out" != *"rule 3"* ]] && ok "relative mute value silent (the pages read it as no mute)" || bad "relative mute reported: $out"

echo "3. rule 5: one log line per Fable call"
{ calls 19; manual 19; } > "$LOG"
fable PreToolUse >/dev/null; rc=$?
[ "$rc" = 0 ] && ok "19 calls plus 19 hand-written lines: the 20th call is allowed" || bad "cap counted hand-written lines (rc=$rc)"
out="$(dev)"; [[ "$out" != *"cap reached"* ]] && ok "deviation report agrees: cap not reached" || bad "deviation counted hand-written lines: $out"
fable PostToolUse >/dev/null
[ "$(grep -c 'subagent-fable' "$LOG")" = 20 ] && ok "PostToolUse appends one subagent-fable line" || bad "post line count: $(grep -c 'subagent-fable' "$LOG")"
out="$(fable PreToolUse)"; rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"cap of 20"* ]] && ok "the 21st call is refused" || bad "cap not enforced at 20 (rc=$rc): $out"
out="$(dev)"; [[ "$out" == *"NOTE rule 5: Fable cap reached today (20 calls)"* ]] && ok "deviation report: cap reached at 20" || bad "cap note: $out"
printf '{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"model":"fable","prompt":"no class here"}}' > "$S/noclass.json"
: > "$LOG"
bash "$FABLE" < "$S/noclass.json" >/dev/null 2>&1; [ $? = 2 ] && ok "a Fable prompt without CLASS-<N> is refused" || bad "unclassed prompt allowed"

echo "4. the call log's field read refuses when its python fails (bin/lib/hook-py.sh)"
# fakepy <dir> <rc>: a python3 that exits <rc> with no output
fakepy() { mkdir -p "$1"; printf '#!/usr/bin/env bash\nexit %s\n' "$2" > "$1/python3"; chmod +x "$1/python3"; }
fakepy "$S/crash" 1; fakepy "$S/silent" 0
for k in crash silent; do
  out="$(PATH="$S/$k:$PATH" fable PreToolUse)"; rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"BLOCKED (Fable call log)"* ]] && ok "python $k: the call is refused, the hook named" || bad "python $k allowed the call (rc=$rc): $out"
done
out="$(fable PreToolUse)"; rc=$?
[ "$rc" = 0 ] && ok "restored: the classed call is allowed" || bad "restored (rc=$rc): $out"
for j in '{"hook_event_name":"PreToolUse","tool_input":null}' '[]' 'null' '{"hook_event_name":"PreToolUse","tool_input":{"model":"sonnet","prompt":"x"}}'; do
  out="$(printf '%s' "$j" | bash "$FABLE" 2>&1)"; rc=$?
  [ "$rc" = 0 ] && ok "allowed, as before: $j" || bad "refused (rc=$rc): $j: $out"
done
out="$(printf 'not json' | bash "$FABLE" 2>&1)"; rc=$?
[ "$rc" = 2 ] && ok "input that is not JSON: refused" || bad "not-JSON input (rc=$rc): $out"

echo "5. the settings examples in docs/ are valid JSON, and their commands run from a path with a space"
# A stub under the name of each hook stands in for it; it prints its name and arguments.
mkdir -p "$S/a home/my engine/bin/hooks" "$S/a project/bin"
for h in "$repo"/bin/hooks/*.sh; do
  printf '#!/bin/sh\necho "ran ${0##*/} $*"\n' > "$S/a home/my engine/bin/hooks/${h##*/}"; chmod +x "$S/a home/my engine/bin/hooks/${h##*/}"
done
cp -r "$S/a home/my engine/bin/hooks" "$S/a project/bin/hooks"
for doc in STANDING-RULES BUS-INBOX; do
  # The commands of the ```json block that holds hooks, one per line; a fragment without its braces gets them.
  if ! python3 - "$repo/docs/$doc.md" > "$S/commands" 2>"$S/err" <<'PY'
import json, re, sys
for block in re.findall(r"```json\n(.*?)```", open(sys.argv[1]).read(), re.S):
    if '"type": "command"' in block:
        d = json.loads(block if block.lstrip().startswith("{") else "{" + block + "}")
        for groups in d.get("hooks", d).values():
            for g in groups:
                for h in g["hooks"]:
                    print(h["command"])
PY
  then bad "$doc.md: the example is not valid JSON: $(tail -1 "$S/err")"; continue; fi
  n=0; wrong=""
  while IFS= read -r c; do
    n=$((n + 1)); want="${c##*/}"; want="${want//\"/}"   # the script's name and its arguments
    out="$(HOME="$S/a home" CLAUDE_PROJECT_DIR="$S/a project" sh -c "${c//<engine>/my engine}" 2>&1 </dev/null)"
    [ "${out% }" = "ran $want" ] || wrong="$wrong [$c: $out]"
  done < "$S/commands"
  [ "$n" -gt 0 ] && [ -z "$wrong" ] && ok "$doc.md: valid JSON, all $n commands run" || bad "$doc.md ($n commands):$wrong"
done

[ "$fail" = 0 ] && echo "standing-rules-hooks.test: PASS" || { echo "standing-rules-hooks.test: FAIL"; exit 1; }
