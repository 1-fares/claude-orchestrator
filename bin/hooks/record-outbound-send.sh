#!/usr/bin/env bash
# PostToolUse on the Teams send tools (ms365 connector shape): record the time of a SUCCESSFUL send per
# chat/channel, for check 3 (one message per reply) of bin/hooks/gate-outbound-reply.sh.
#
# WHY a separate PostToolUse hook: the PreToolUse gate cannot know whether the send
# will succeed. On 2026-09-11 10:06 the orchestrator tried teams_chat_reply on a
# channel (the connector returns 404), the gate had already stamped the send, and the
# correct teams_channel_reply was blocked twice ("16 seconds ago", "32 seconds ago");
# the acknowledgement the requester should have had at 10:06 arrived at 10:16. A failed call
# is not a message anyone received.
#
# Success = the tool_response carries a message id or a "sent" status and no error.
. "$(dirname "$0")/hooks-common.sh"
input="$(cat)"
export TD="$_td"
# The logic is bin/lib/record_outbound_send.py, through hook_py_failopen: a crash or a timeout cannot refuse a send
# that already happened, so it writes one line to health/gate-failopen-skips.log instead of vanishing.
if . "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null; then
  printf '%s' "$input" | hook_py_failopen "send recorder" "3 (send record)" 8 "$(dirname "$0")/../lib/record_outbound_send.py" >/dev/null
elif [ -n "$TD" ] && mkdir -p "$TD/health" 2>/dev/null; then
  printf '%s send recorder: check 3 (send record) not applied (fail open): bin/lib/hook-py.sh is missing\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$TD/health/gate-failopen-skips.log" 2>/dev/null
fi
exit 0
