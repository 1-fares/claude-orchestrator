# gate_read_size.py: the fields bin/hooks/gate-read-size.sh decides on, run through hook_py (bin/lib/hook-py.sh) so
# that a failed read refuses instead of allowing. Prints the cwd, then "offset limit file_path" (the path last, so a
# space in it does not split it). Input that is not an object, or a tool_input that is not one, gives empty fields:
# the hook decides on the cwd first, and an empty cwd is not the engine tree.
import json
import sys

d = json.load(sys.stdin)
if not isinstance(d, dict):
    d = {}
t = d.get("tool_input", {})
if not isinstance(t, dict):
    t = {}
print(d.get("cwd", ""))
print(t.get("offset", "-"), t.get("limit", "-"), t.get("file_path", ""))
print("HOOK_PY_ALLOW")
# end of gate_read_size.py
