#!/usr/bin/env bash
# usage-wait-check.sh: list the roles still in a usage wait, so that the end of a usage limit (an account switch, a
# reset) is verified role by role instead of assumed.
#
# WHY. After an account switch a resume line was broadcast to every role. One role was in Claude Code's own usage wait
# (the banner "✻ Weekly limit reached · retrying in 5h (10am) · attempt 9/15"), so the line was only queued there, and
# team-status showed the role idle for a few seconds because the banner keeps re-rendering. That read as working, and
# the role stayed in the wait for 18 more minutes. A role is out of the usage wait only when its pane shows neither
# that banner nor the usage-limit dialog or notice, and api-watchdog no longer records it stalled-usage; this script
# reads exactly those three things for every role in $TEAM_DIR/active. It types nothing.
#
# Usage: bin/usage-wait-check.sh [--wait SEC]
#   One line per role: "ok    <role>" or "WAIT  <role>: <what shows>", then a summary line. With --wait, polls every
#   USAGE_WAIT_CHECK_POLL_SEC (10) seconds until no role waits or SEC have passed, and prints the last reading. A role
#   on the usage-native list is released by api-watchdog within about a minute of the account's limit reading clear
#   (section E of bin/api-watchdog.sh), so --wait 180 covers a release and its one repeat. Not covered: a role that was
#   released into a limit still standing less than NATIVE_EPISODE_GAP_SEC (30 minutes) ago is released after that time.
# Exit: 0 no role waits; 1 at least one role still waits or its pane could not be read; 2 nothing to inspect (no
#   $TEAM_DIR/active) or bad usage.
set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { echo "usage: usage-wait-check.sh [--wait SEC]" >&2; exit 2; }
wait_sec=0
case "${1:-}" in
  "") ;;
  --wait) case "${2:-}" in ''|*[!0-9]*) usage ;; esac; wait_sec=$2 ;;
  *) usage ;;
esac
. "$repo/bin/team-env.sh"
# shellcheck source=bin/lib/watchdog-detect.sh
. "$repo/bin/lib/watchdog-detect.sh"
poll="${USAGE_WAIT_CHECK_POLL_SEC:-10}"
active="$TEAM_DIR/active"
[ -f "$active" ] || { echo "usage-wait-check: no roles recorded ($active); nothing to inspect" >&2; exit 2; }

# waits <role> <what shows>: one WAIT line.
waits() { out+="WAIT  $1: $2"$'\n'; nwait=$((nwait + 1)); wroles="$wroles $1"; }

# check_once: fills out (the report lines), nwait, wroles, nroles.
check_once() {
  local _pid wid role pane line q st
  out=""; nwait=0; wroles=""; nroles=0
  while IFS=$'\t' read -r _pid wid role; do
    [ -n "${wid:-}" ] && [ -n "${role:-}" ] || continue
    nroles=$((nroles + 1))
    if ! pane="$(tmux capture-pane -t "$wid" -p 2>/dev/null | _fold_box_text)"; then
      waits "$role" "its pane ($wid) could not be read, so it is not verified"; continue
    fi
    if printf '%s' "$pane" | _is_native_usage_text; then
      line="$(printf '%s\n' "$pane" | tail -25 | grep -E "$NATIVE_USAGE_RE" | tail -1 | sed 's/^[[:space:]]*//')"
      q="$(printf '%s\n' "$pane" | tail -40 | grep -c 'Queued · .* to send now')"
      [ "${q:-0}" -gt 0 ] && line="$line; $q line(s) queued behind it"
      waits "$role" "Claude Code's usage wait: $line"; continue
    fi
    if printf '%s' "$pane" | _is_usage_stall_text; then
      waits "$role" "the usage-limit dialog or notice is on screen"; continue
    fi
    st="$(jq -r '.state // ""' "$TEAM_DIR/health/$role.json" 2>/dev/null)"
    if [ "$st" = stalled-usage ]; then
      waits "$role" "api-watchdog records stalled-usage (see $TEAM_DIR/audit/api-watchdog/$role.log)"; continue
    fi
    out+="ok    $role"$'\n'
  done < "$active"
}

start=$(date +%s)
check_once
while [ "$nwait" -gt 0 ] && [ $(( $(date +%s) - start + poll )) -le "$wait_sec" ]; do
  sleep "$poll"
  check_once
done
printf '%s' "$out"
if [ "$nwait" -gt 0 ]; then
  echo "usage-wait-check: $nwait of $nroles role(s) still in a usage wait:$wroles"
  exit 1
fi
echo "usage-wait-check: none of $nroles role(s) is in a usage wait"
exit 0
