# fable_call_log.py: the fields bin/hooks/fable-call-log.sh decides on (hook event, Agent model, class, purpose), run
# through hook_py (bin/lib/hook-py.sh) so that a failed read refuses instead of allowing. Input that is not an object,
# or a tool_input that is not one, reads as no model: the hook allows it, as for any Agent call without a model.
import json
import re
import sys

d = json.load(sys.stdin)
if not isinstance(d, dict):
    d = {}
t = d.get("tool_input", {})
if not isinstance(t, dict):
    t = {}
ev = d.get("hook_event_name", "")
model = str(t.get("model", "") or "").lower()
p = str(t.get("prompt", "") or "")
m = re.match(r"\s*(CLASS-[1-4])", p)
cls = m.group(1) if m else "CLASS-?"
purpose = re.sub(r"\s+", " ", p)[:90].replace("|", " ")
print(str(ev).split()[0] if str(ev).split() else "-", "".join(model.split()) or "-", cls, purpose)
print("HOOK_PY_ALLOW")
# end of fable_call_log.py
