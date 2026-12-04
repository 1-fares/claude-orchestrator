#!/usr/bin/env bash
# bus-inbox-tool-cap.test.sh: bin/bus-inbox.py _leave_tool_cap. Under the role memory cap (bin/role-cap-exec.sh,
# Claude Code's `claude-code-bash` cgroup) the listener and the reader move to the cgroup of the claude that owns the
# cap, its sibling; a nested claude stops the search; no cap, nothing; a failed move is reported, not raised.
# Unit level: the module is loaded with its /proc readers replaced by a fixture process tree; the move writes into a
# fixture cgroup root (BUS_INBOX_CGROUP_ROOT). No real cgroup is touched.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
rm -rf /tmp/bus-inbox-tool-cap-test
mkdir -p /tmp/bus-inbox-tool-cap-test
trap 'rm -rf /tmp/bus-inbox-tool-cap-test' EXIT
BUS_INBOX_CGROUP_ROOT=/tmp/bus-inbox-tool-cap-test TEAM_DIR=/tmp/bus-inbox-tool-cap-test/team \
  python3 - "$repo/bin/bus-inbox.py" <<'PY'
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("bus_inbox", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
root = os.environ["BUS_INBOX_CGROUP_ROOT"]
fails = n = 0
def ck(what, got, want):
    global fails, n
    n += 1
    if got == want: print(f"  ok   {what}")
    else: print(f"  FAIL {what}: got {got!r}, want {want!r}"); fails += 1

ME = os.getpid()
def world(cgroups, ancestors, cc_pids):
    m._cgroup_of = lambda pid: cgroups.get(pid, "")
    m._ancestors = lambda: iter(ancestors)
    m._is_cc = lambda pid: pid in cc_pids
def procs(dest):
    d = os.path.join(root, dest.strip("/")); os.makedirs(d, exist_ok=True)
    f = os.path.join(d, "cgroup.procs"); open(f, "w").close(); return f

S = "/user.slice/team-roles.slice/team-role-x.scope"
print("1. under the cap: the process moves to the claude beside the cap")
f = procs(S + "/claude")
world({ME: S + "/claude-code-bash", 100: S + "/claude-code-bash", 200: S + "/claude"}, [100, 200], {200})
msg = m._leave_tool_cap([ME])
ck("moved into the claude leaf", open(f).read(), str(ME))
ck("said so", msg, f"tool cap: moved {ME} from {S}/claude-code-bash to {S}/claude")

print("2. a pid that is not under the cap is left alone")
open(f, "w").close()
world({ME: S + "/claude-code-bash", 100: S + "/claude-code-bash", 200: S + "/claude", 300: S + "/claude"}, [100, 200], {200})
m._leave_tool_cap([ME, 300])
ck("only the capped pid is written", open(f).read(), str(ME))

print("3. no cap: nothing")
world({ME: S + "/claude", 200: S + "/claude"}, [200], {200})
ck("no message, nothing written", m._leave_tool_cap([ME]), "")

print("4. a claude that is not beside the cap ends the search (nested session): stay")
world({ME: S + "/claude-code-bash", 150: "/other.scope/x", 200: S + "/claude"}, [150, 200], {150, 200})
ck("stays", m._leave_tool_cap([ME]).startswith("tool cap: claude 150 is not beside the cap"), True)

print("5. no ancestor beside the cap; the pump's recorded claude is the last candidate")
world({ME: S + "/claude-code-bash", 1: "/init.scope"}, [1], set())
ck("no candidate: stay", m._leave_tool_cap([ME]).endswith("among the ancestors, staying"), True)
open(f, "w").close()
world({ME: S + "/claude-code-bash", 1: "/init.scope", 200: S + "/claude"}, [1], {200})
m._leave_tool_cap([ME], cc=200)
ck("the recorded claude (a reparented pump) is used", open(f).read(), str(ME))

print("6. a move the kernel refuses is reported, not raised")
os.chmod(f, 0o400)
world({ME: S + "/claude-code-bash", 200: S + "/claude"}, [200], {200})
try:
    msg = m._leave_tool_cap([ME])
    ck("NOT moved named", "NOT moved" in msg or os.geteuid() == 0, True)
except Exception as e:
    ck("no exception", repr(e), "")
print(f"bus-inbox-tool-cap.test: {n} checks, {'all passed' if not fails else 'FAILURES'}")
sys.exit(1 if fails else 0)
PY
