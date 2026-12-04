#!/usr/bin/env bash
# PreToolUse(Bash) gate: a command that matches the heavy list in heavy-runs.conf (test suites, headless browsers,
# image builds) must be started through bin/heavy-run.sh, which holds a team-wide slot and waits for memory, CPU and
# the host bands; otherwise it is refused (exit 2) with the form to use:
#   $ORCH_HOME/bin/heavy-run.sh --label '<what>' -- <command>
# Logic: bin/lib/gate_heavy_run.py (its docstring lists the forms it reads and its limits).
# Fails open on a missing lib or a crash, with one line in $TEAM_DIR/health/heavy-run-gate.log, else
# $HOME/.cache/claude-gates/heavy-run-gate.log. Refuses when the lib is stopped by its timeout or a signal (rc 124,
# or over 128): a check that did not finish is not a pass.
# No text pre-filter: the words bash forms (y"a"rn, ./node_modules/.bin/vi*st, $a) need not appear in the raw text,
# so every Bash command goes to the lib.
# Env: GATE_PY_TIMEOUT (seconds, default 8), HEAVY_RUN_CONF (read by the lib).
input="$(cat)"   # read stdin before any early exit, or the caller gets a broken pipe
lib="$(dirname "$0")/../lib/gate_heavy_run.py"
fail_open() {
  local d="${TEAM_DIR:+$TEAM_DIR/health}"; d="${d:-$HOME/.cache/claude-gates}"
  mkdir -p "$d" 2>/dev/null
  { printf '%s heavy-run check not applied (fail open): %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${1//$'\n'/ | }" >> "$d/heavy-run-gate.log"; } 2>/dev/null
  exit 0
}
[ -f "$lib" ] && [ -r "$lib" ] && [ -s "$lib" ] || fail_open "gate_heavy_run.py missing, unreadable or empty"
err="$(printf '%s' "$input" | timeout -k 1 "${GATE_PY_TIMEOUT:-8}" python3 -I -S -W ignore "$lib" 2>&1 >/dev/null)"; rc=$?
case "$rc" in
  0) exit 0 ;;
  2) case "$err" in *"BLOCKED: heavy run without the slot"*) printf '%s\n' "$err" >&2; exit 2 ;; esac
     fail_open "lib exit 2 without its refusal: ${err:0:300}" ;;
  124|129|13[0-9]|1[4-9][0-9]|2[0-9][0-9]) echo "BLOCKED: heavy-run check stopped (rc $rc, timeout ${GATE_PY_TIMEOUT:-8}s); refused to be safe. Retry, or run it through \$ORCH_HOME/bin/heavy-run.sh --label '<what>' -- <command>." >&2; exit 2 ;;
  *) fail_open "lib exit $rc: ${err:0:300}" ;;
esac
