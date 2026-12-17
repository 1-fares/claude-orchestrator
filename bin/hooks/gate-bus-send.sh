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
# exit 2 from the check blocks; a lib that is missing, empty or cut short (no end line), a crash or a check past its 8 s
# allows the call, with one line in the fail-open log (bin/lib/hook-py.sh hook_py_skip_log).
input="$(cat)"   # read stdin before any early exit, or the caller gets a broken pipe
case "$input" in *send.py*) ;; *) exit 0 ;; esac
lib="$(dirname "$0")/../lib/gate_bus_send.py"
skip() { . "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null && hook_py_skip_log "bus send gate" "progress and dispatch lines" "$1"; exit 0; }
# `python3 <missing file>` exits 2, the block code, and an emptied or cut-short lib exits 0: run neither.
# The end line is the last line that is not blank, without trailing blanks or CR: a whole lib saved with a
# blank line after it or with CRLF line ends still runs.
[ "$(sed 's/[[:space:]]*$//; /^$/d' "$lib" 2>/dev/null | tail -n 1)" = "# end of ${lib##*/}" ] ||
  skip "${lib##*/} is missing, empty or cut short"
err="$(printf '%s' "$input" | timeout -k 1 "${GATE_PY_TIMEOUT:-8}" python3 "$lib" 2>&1 >/dev/null)"; rc=$?
case "$rc" in
  0) exit 0 ;;
  2) printf '%s\n' "$err" >&2; exit 2 ;;
  124) skip "timed out after ${GATE_PY_TIMEOUT:-8} s" ;;
  *) skip "exit $rc: ${err##*$'\n'}" ;;
esac
