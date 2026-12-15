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
Arguments: <jsonl file> <run-end JSON>. heavy-run.sh writes the run's end line itself and then "done" on stdin; a pipe
that closes without "done" means it was killed, so this appends the line, with rc "runner-killed".
"""
import datetime
import json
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


def end_line(path, base):
    """Append the end line of a run whose heavy-run.sh is gone. Best effort, as heavy-run.sh's own records are."""
    try:
        rec = json.loads(base)
        start = int(rec.pop("start_s"))
        now = datetime.datetime.now(datetime.timezone.utc)
        ts = now.strftime("%Y-%m-%dT%H:%M:%SZ")
        rec = {"ts": ts, **rec, "end": ts, "hold_s": str(max(0, int(now.timestamp()) - start)),
               "rc": "runner-killed", "cpu_s": ""}
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "a") as f:
            f.write(json.dumps(rec) + "\n")
    except Exception as exc:
        sys.stderr.write(f"heavy-run watch: end line not written: {exc!r}\n")


def main():
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGPIPE):
        signal.signal(s, signal.SIG_IGN)
    try:
        os.setsid()
    except OSError:
        pass
    say("ready")
    sid, done = None, False
    try:
        first = sys.stdin.readline().strip()
        done = first == "done"
        if first.isdigit():
            sid = int(first)
            say(f"sid {sid}")
        for line in sys.stdin:      # until heavy-run.sh closes the pipe or is gone
            done = done or line.strip() == "done"
    except Exception as exc:   # whatever went wrong while reading, a known session is still swept
        sys.stderr.write(f"heavy-run watch: {exc!r}\n")
    if sid is not None:
        sweep(sid, os.getpid())
    if not done and len(sys.argv) == 3:
        end_line(sys.argv[1], sys.argv[2])
    return 0


if __name__ == "__main__":
    sys.exit(main())
