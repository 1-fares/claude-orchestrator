# gate_outbound_draft.py: the length of the outgoing text, for bin/hooks/gate-outbound-draft.sh, run through hook_py
# (bin/lib/hook-py.sh) so that a failed read refuses instead of allowing. Before, a python failure read as length 0
# and a long message went out without its draft pass. Input that is not a JSON object, a tool_input that is not one,
# or a text that is not a string is refused with one line.
import json
import sys


def refuse(why):
    print("BLOCKED (outbound draft gate): %s; refused (fail closed)." % why, file=sys.stderr)
    sys.exit(2)


try:
    d = json.load(sys.stdin)
except ValueError as e:
    refuse("the hook input is not JSON (%s)" % str(e).encode("ascii", "backslashreplace").decode("ascii")[:120])
if not isinstance(d, dict):
    refuse("the hook input is not a JSON object")
t = d.get("tool_input")
if t is None:
    t = {}
if not isinstance(t, dict):
    refuse("tool_input is not a JSON object")
body = t.get("body_html") or t.get("body") or t.get("text") or t.get("message") or ""
if not isinstance(body, str):
    refuse("the message text is a %s, not a string" % type(body).__name__)
print(len(body))
print("HOOK_PY_ALLOW")
# end of gate_outbound_draft.py
