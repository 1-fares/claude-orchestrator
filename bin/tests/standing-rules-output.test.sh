#!/usr/bin/env bash
# standing-rules-output.test.sh: what bin/hooks/standing-rules.sh prints, and to whom.
#   SessionStart: the card only, never the deviation block; after a compaction or /clear the bus reminder first, then
#   the card; an output over SR_MAX_BYTES is logged; the role's deviation hash is emptied.
#   UserPromptSubmit: the orchestrator gets the deviation block when it changed since last printed and not again when
#   it did not, and again after a SessionStart; a worker gets nothing; a session with no team role gets the block on
#   every prompt, as before. The role comes from TEAM_ROLE, else an ancestor pid in TEAM_DIR/active.
#   The shipped card template with the reminder stays under the 10 KB above which Claude Code shows only a preview.
# Pure: hook payloads on stdin, a fixture ORCH_HOME (the card) and TEAM_DIR (the ledger) at one literal path.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
H="$repo/bin/hooks/standing-rules.sh"
rm -rf /tmp/standing-rules-output-test
mkdir -p /tmp/standing-rules-output-test/eng /tmp/standing-rules-output-test/team/health
trap 'rm -rf /tmp/standing-rules-output-test' EXIT
S=/tmp/standing-rules-output-test
fail=0; n=0
ok() { n=$((n+1)); printf '  ok   %s\n' "$1"; }
bad() { n=$((n+1)); fail=1; printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
printf 'RULES CARD LINE 1\nRULES CARD LINE 2\n' > "$S/eng/RULES-IN-FORCE.md"
yesterday="$(date -u -d yesterday +%Y-%m-%d)"
cat > "$S/team/state.md" <<EOF
## unit: A1
owner: implementer1
status: in-progress
due: $yesterday

## unit: A2
owner: tester1
status: paused
due: 2099-01-01
EOF
export ORCH_HOME="$S/eng" TEAM_DIR="$S/team"; unset TEAM_ROLE
ss() { printf '{"hook_event_name":"SessionStart","source":"%s"}' "$1" | bash "$H"; }
ups() { printf '{"hook_event_name":"UserPromptSubmit","prompt":"x"}' | bash "$H"; }

echo "1. SessionStart"
o="$(TEAM_ROLE=implementer1 ss startup)"
[ "$o" = "$(printf 'RULES CARD LINE 1\nRULES CARD LINE 2')" ] && ok "startup: the card only, no deviation block" || bad "startup output" "$o"
o="$(TEAM_ROLE=tester1 ss compact)"
[[ "$(head -1 <<<"$o")" == "BUS (team roles): after this compaction or /clear, run python3 $S/eng/bin/bus-inbox.py status"* ]] &&
  grep -q 'RULES CARD LINE 2' <<<"$o" && ! grep -q DEVIATION <<<"$o" && ok "compact: the bus reminder first, then the card, no deviations" || bad "compact output" "$o"
o="$(TEAM_ROLE=orchestrator ss clear)"; grep -q '^BUS (team roles)' <<<"$o" && ! grep -q DEVIATION <<<"$o" && ok "clear: the same for the orchestrator" || bad "clear output" "$o"
o="$(ss startup)"; ! grep -q DEVIATION <<<"$o" && ok "no team role: no deviation block at SessionStart either" || bad "no-role startup" "$o"
TEAM_ROLE=implementer1 SR_MAX_BYTES=10 ss startup >/dev/null
grep -q 'role=implementer1 SessionStart output [0-9]* bytes, over 10' "$S/team/health/standing-rules.log" && ok "an output over SR_MAX_BYTES is logged" || bad "size log"

echo "2. UserPromptSubmit"
o1="$(TEAM_ROLE=orchestrator ups)"
grep -q "DEVIATION rule 9: overdue units in state.md: A1" <<<"$o1" && ok "orchestrator: the block on the first prompt" || bad "first prompt" "$o1"
o2="$(TEAM_ROLE=orchestrator ups)"; [ -z "$o2" ] && ok "orchestrator: nothing on the next prompt (unchanged)" || bad "second prompt" "$o2"
printf '\n## unit: A4\nowner: devops\nstatus: todo\ndue: %s\n' "$yesterday" >> "$S/team/state.md"
o3="$(TEAM_ROLE=orchestrator ups)"; grep -q 'overdue units in state.md: A1 A4' <<<"$o3" && ok "orchestrator: printed again when the ledger changed" || bad "changed" "$o3"
TEAM_ROLE=orchestrator ss compact >/dev/null
o4="$(TEAM_ROLE=orchestrator ups)"; grep -q 'DEVIATION rule 9' <<<"$o4" && ok "orchestrator: printed again after a compaction (SessionStart emptied the hash)" || bad "after compact" "$o4"
o="$(TEAM_ROLE=implementer1 ups)"; [ -z "$o" ] && ok "a worker gets nothing on a prompt" || bad "worker" "$o"
o="$(ups)"; grep -q 'DEVIATION rule 9' <<<"$o" && o="$(ups)" && grep -q 'DEVIATION rule 9' <<<"$o" && ok "no team role: the block on every prompt, as before" || bad "unknown role" "$o"

echo "3. the role from TEAM_DIR/active"
printf '%s\t@1\torchestrator\n' "$$" > "$S/team/active"
: > "$S/team/health/deviation-orchestrator.sha"
o="$(ups)"; grep -q 'DEVIATION rule 9' <<<"$o" && o="$(ups)" && [ -z "$o" ] && ok "an ancestor listed as orchestrator: printed once, then not again" || bad "ancestor orchestrator" "$o"
printf '%s\t@1\ttester1\n' "$$" > "$S/team/active"
o="$(ups)"; [ -z "$o" ] && ok "an ancestor listed as a worker: nothing" || bad "ancestor worker" "$o"

echo "4. size of the shipped card with the reminder"
cp "$repo/RULES-IN-FORCE.example.md" "$S/eng/RULES-IN-FORCE.md"
sz="$(TEAM_ROLE=tester1 ss compact | wc -c)"
[ "$sz" -lt 9500 ] && ok "RULES-IN-FORCE.example.md with the bus reminder: $sz bytes, under 9500" || bad "card size $sz"

echo "standing-rules-output.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
