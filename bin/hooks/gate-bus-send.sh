#!/usr/bin/env bash
# PreToolUse(Bash) gate on bus sends (send.py, bus-send.py). Rules in bin/lib/gate_bus_send.py:
#   - progress to a file: a team role other than the orchestrator may not send a status, started, ack, release or
#     grant line to the orchestrator; it writes it with bin/status-line.sh instead. `status: <role> ready` and
#     `status: <role> BORN-CORRUPT` pass, as do done:, question:, blocked: and answer:.
#   - dispatch through bin/dispatch.sh: the orchestrator may not send a raw bus line starting with "dispatch";
#     bin/dispatch.sh clears and re-briefs a role at a unit boundary, else sends that line itself.
# Why: every bus message to the orchestrator is a turn over its whole context, and a prompt rule against routine
# progress ("status is pull, not push") did not hold; the gate makes it a mechanism.
# Wire it at user level (a worker's project dir is its working tree, not this clone), matcher Bash. Fails open: only
# exit 2 from the check blocks; a missing lib or a crash allows the call.
input="$(cat)"   # read stdin before any early exit, or the caller gets a broken pipe
case "$input" in *send.py*) ;; *) exit 0 ;; esac
lib="$(dirname "$0")/../lib/gate_bus_send.py"
[ -r "$lib" ] || exit 0   # `python3 <missing file>` exits 2, the block code: never run it
printf '%s' "$input" | timeout -k 1 8 python3 "$lib"
[ $? = 2 ] && exit 2
exit 0
