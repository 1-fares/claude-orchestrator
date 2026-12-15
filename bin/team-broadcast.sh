#!/usr/bin/env bash
# team-broadcast.sh: inject a message to every role from outside any session, by
# typing it into each role's tmux pane (tmux send-keys). This works without bus
# auth, which a standalone script cannot obtain; the orchestrator, being a
# connected session, can instead use /is b for a bus broadcast.
#
# Use it for out-of-band control. Conventions roles honor (see CLAUDE.md):
#   bin/team-broadcast.sh 'pause: stop work and wait'
#   bin/team-broadcast.sh 'resume: continue'
#   bin/team-broadcast.sh 'priority: re-read the goal in $TEAM_DIR/state.md'
#
# A role in Claude Code's own usage wait (the banner "✻ Weekly limit reached · retrying in 5h (10am) · ...", see
# bin/api-watchdog.sh section E) does not take a typed line: Claude Code queues it ("Queued · ctrl+x ctrl+s to send
# now"), the box empties, and the line runs only when the wait ends. Such a role is still typed into (the line then
# goes with api-watchdog's release, or when the wait ends by itself), but it is reported as QUEUED and not counted as
# delivered: a resume line broadcast after an account switch was once printed as sent while the role sat in the wait
# for 18 more minutes. bin/usage-wait-check.sh lists the roles still waiting.
#
# Usage: bin/team-broadcast.sh '<message>'

set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo/bin/team-env.sh"
# shellcheck source=bin/lib/watchdog-detect.sh
. "$repo/bin/lib/watchdog-detect.sh"
active="$TEAM_DIR/active"
msg="${1:?usage: team-broadcast.sh '<message>'}"
command -v tmux >/dev/null || { echo "tmux not installed" >&2; exit 1; }
[ -f "$active" ] || { echo "no roles recorded ($active). Nothing to broadcast to." >&2; exit 1; }

sent=0; queued=0; qroles=""
while IFS=$'\t' read -r pid wid role; do
  [ -n "${wid:-}" ] || continue
  native=0
  tmux capture-pane -t "$wid" -p 2>/dev/null | _is_native_usage_text && native=1
  if tmux_submit "$wid" "$msg"; then
    if [ "$native" = 1 ]; then
      echo "-> $role QUEUED, not delivered: the role is in Claude Code's usage wait; the line runs when api-watchdog releases it or the wait ends"
      queued=$((queued+1)); qroles="$qroles $role"
    else
      echo "-> $role"; sent=$((sent+1))
    fi
  fi
done < "$active"
if [ "$queued" -gt 0 ]; then
  echo "broadcast to $sent role(s); queued behind Claude Code's usage wait, not delivered yet: $queued role(s):$qroles (bin/usage-wait-check.sh)"
else
  echo "broadcast to $sent role(s)"
fi
