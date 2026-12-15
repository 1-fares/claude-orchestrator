# record_outbound_send.py: the PostToolUse logic of bin/hooks/record-outbound-send.sh, run through hook_py_failopen
# (bin/lib/hook-py.sh). It writes the time of a SUCCESSFUL Teams send per chat or channel, for check 3 (one message
# per reply) of bin/hooks/gate-outbound-reply.sh. Success = the tool_response carries a message id or a "sent" status
# and no error. Env: TD, the team dir. A call that is not a Teams send, a failed send, or a call without a chat or
# channel id records nothing and is not a failure. A crash or a timeout is: the send already happened, so nothing can
# be refused, and the hook logs the skipped record instead (before, it vanished in 2>/dev/null and check 3 did not
# hold for the next send). So is a send without a team dir (TD empty): nothing is written to the current directory.
import json
import os
import re
import sys
import time


def main():
    d = json.load(sys.stdin)
    name = d.get("tool_name", "")
    # Any connector name, as the gate matches the tool by its suffix (mcp__<connector>__teams_*).
    if not isinstance(name, str) or not re.match(r"mcp__.+__teams_[a-z_]+_(send|reply)$", name):
        return
    t = d.get("tool_input", {}) or {}
    key = t.get("chat_id") or t.get("channel_id") or ""
    key = re.sub(r"[^A-Za-z0-9]", "_", str(key))[:80]
    if not key:
        return
    resp = d.get("tool_response")
    text = resp if isinstance(resp, str) else json.dumps(resp)
    ok = ("message_id" in text or "\"status\": \"sent\"" in text or "\"status\":\"sent\"" in text) and "\"error\"" not in text
    if not ok:
        return
    if not os.environ["TD"]:
        sys.exit("no team directory, so the time of this send is not recorded")
    state_dir = os.path.join(os.environ["TD"], "health")
    os.makedirs(state_dir, exist_ok=True)
    with open(os.path.join(state_dir, "outbound-last-send." + key), "w") as fh:
        fh.write(str(int(time.time())))


main()
print("HOOK_PY_ALLOW")
# end of record_outbound_send.py
