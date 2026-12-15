#!/usr/bin/env bash
# PreToolUse + PostToolUse on the Agent tool: rule 5. Pre: refuse a Fable subagent past the
# daily cap. Post: append the log line automatically so logging cannot be forgotten.
. "$(dirname "$0")/hooks-common.sh"
input="$(cat)"
# The fields come from bin/lib/fable_call_log.py through hook_py: a read that fails refuses. Before, a python failure
# left the model empty and every call was allowed and not logged.
. "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null \
  || { echo "BLOCKED (Fable call log): bin/lib/hook-py.sh is missing; refused (fail closed)." >&2; exit 2; }
_fc="$(printf '%s' "$input" | hook_py "Fable call log" 8 "$(dirname "$0")/../lib/fable_call_log.py")" || exit 2
read -r ev model cls purpose <<<"$_fc"
case "$model" in fable|claude-fable*) ;; *) exit 0 ;; esac
mkdir -p "$(dirname "$_fable_log")" 2>/dev/null
if [ "$ev" = "PreToolUse" ]; then
  # One line per call: the `subagent-fable` line written below. A summary line written by hand
  # for the same call carries CLASS-<N> too, and counting it tripped the cap at half the calls.
  n=$(grep "^$_today" "$_fable_log" 2>/dev/null | grep 'subagent-fable' | grep -vc SKIPPED)
  if [ "${n:-0}" -ge 20 ]; then echo "RULES IN FORCE 5: the Fable cap of 20 calls a day is reached ($n). Queue this to tomorrow and log SKIPPED-CAP in reports/fable-calls.log." >&2; exit 2; fi
  [ "$cls" = "CLASS-?" ] && echo "RULES IN FORCE 5: start the Fable prompt with CLASS-1, CLASS-2, CLASS-3 or CLASS-4 so the call is logged with its class." >&2 && exit 2
  exit 0
fi
printf '%s %s subagent-fable %s outcome=returned\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$cls" "$purpose" >> "$_fable_log"
exit 0
