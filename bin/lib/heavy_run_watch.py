#!/usr/bin/env python3
"""heavy_run_watch.py: keep a heavy-run slot held while ANY process of the heavy command's session lives, and end
that session when bin/heavy-run.sh is gone.

Started by heavy-run.sh with the slot's lock fd inherited (the flock stays held while this process has it open).
It says "ready" on stdout once the runner's signals can no longer stop it; heavy-run.sh starts nothing without that.
The command's first process then writes its own session id on stdin before it execs the command, and heavy-run.sh
keeps the pipe open until it is done: EOF means heavy-run.sh finished or was killed (SIGKILL included). The session
id is echoed back ("sid N") for heavy-run.sh's own signal trap. Then every process still in the session gets TERM,
after HEAVY_RUN_GRACE_S (seconds, "5" or "5s"; anything else = 5) KILL, and this exits only when the session is
empty. So the slot is free only when the whole tree (yarn -> node -> jest workers, a test server left behind) is
gone. An error in here still sweeps, with the defaults.
Own session, TERM/INT/HUP ignored: a signal to heavy-run.sh's process group does not reach it.
Limits: a process that makes a session of its own (setsid, a daemon) leaves the command's session and is not
followed; a process that survives 30 s of KILL (uninterruptible sleep) is left and the slot freed, with a line on
stderr.
"""
import os
import re
import signal
import sys
import time


def members(sid, me):
    """The live (non-zombie) pids whose session id is sid, this process excluded."""
    out = []
    for d in os.listdir("/proc"):
        if not d.isdigit() or int(d) == me:
            continue
        try:
            with open(f"/proc/{d}/stat") as f:
                st = f.read()
        except OSError:
            continue
        fields = st[st.rindex(")") + 2:].split()
        if fields[0] != "Z" and int(fields[3]) == sid:
            out.append(int(d))
    return out


def signal_all(pids, sig):
    for p in pids:
        try:
            os.kill(p, sig)
        except OSError:
            pass


def grace_s():
    m = re.match(r"^\s*(\d+(?:\.\d+)?)\s*s?\s*$", os.environ.get("HEAVY_RUN_GRACE_S") or "")
    return float(m.group(1)) if m else 5.0


def say(text):
    try:
        sys.stdout.write(text + "\n")
        sys.stdout.flush()
    except (OSError, ValueError):   # heavy-run.sh already gone: nobody to tell
        pass


def sweep(sid, me):
    left = members(sid, me)
    if not left:
        return
    signal_all(left, signal.SIGTERM)
    try:
        grace = grace_s()
    except Exception:
        grace = 5.0
    end = time.time() + grace
    while time.time() < end and members(sid, me):
        time.sleep(0.2)
    end = time.time() + 30
    while time.time() < end:
        left = members(sid, me)
        if not left:
            return
        signal_all(left, signal.SIGKILL)
        time.sleep(0.2)
    sys.stderr.write(f"heavy-run watch: session {sid} still has {members(sid, me)} after KILL; slot freed\n")


def main():
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGPIPE):
        signal.signal(s, signal.SIG_IGN)
    try:
        os.setsid()
    except OSError:
        pass
    say("ready")
    sid = None
    try:
        first = sys.stdin.readline().strip()
        if first.isdigit():
            sid = int(first)
            say(f"sid {sid}")
        while sys.stdin.read(65536):
            pass
    except Exception as exc:   # whatever went wrong while reading, a known session is still swept
        sys.stderr.write(f"heavy-run watch: {exc!r}\n")
    if sid is not None:
        sweep(sid, os.getpid())
    return 0


if __name__ == "__main__":
    sys.exit(main())
