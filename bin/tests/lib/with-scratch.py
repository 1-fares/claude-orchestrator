#!/usr/bin/env python3
"""Run a command with two throwaway directories on two file systems, and remove both afterwards.

Usage: with-scratch.py <name> -- <command> [args...]
The command gets three more arguments: --scratch <dir> <other>. <dir> is a new directory under $TMPDIR (default /tmp);
<other> is a new one on another file system, the first writable of $ORCH_TEST_OTHER_FS, /dev/shm and /var/tmp that has
a different device number, or "" when there is none.

For tests of code that moves or removes directories across file systems: tempfile.TemporaryDirectory removes exactly
the two directories it made (also when they hold mode-000 ones), whatever the command did to its own variables.
SIGTERM, SIGINT and SIGHUP go on to the command, so that its own EXIT trap runs; it is killed if it has not ended 5 s
later, and the directories are removed either way.
Exit: the command's status, or 128 + the signal that ended it or this script.
"""
import contextlib
import os
import signal
import subprocess
import sys
import tempfile


def other_fs(dev):
    for d in (os.environ.get("ORCH_TEST_OTHER_FS", ""), "/dev/shm", "/var/tmp"):
        if d and os.path.isdir(d) and os.access(d, os.W_OK | os.X_OK) and os.stat(d).st_dev != dev:
            return d
    return None


def main(argv):
    if len(argv) < 3 or argv[1] != "--":
        print(__doc__.split("\n\n")[1], file=sys.stderr)
        return 2
    prefix = "orch-test-%s." % argv[0]
    child, got = None, 0

    def stop(signum, _frame):
        nonlocal got
        if signum == signal.SIGALRM:
            child.kill()
            return
        got = got or signum
        if child:
            child.terminate()
            signal.alarm(5)
    for s in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGALRM):
        signal.signal(s, stop)
    rc = 0
    with tempfile.TemporaryDirectory(prefix=prefix) as d:
        second = other_fs(os.stat(d).st_dev)
        with tempfile.TemporaryDirectory(prefix=prefix, dir=second) if second else contextlib.nullcontext("") as o:
            if not got:
                child = subprocess.Popen(argv[2:] + ["--scratch", d, o])
                if got:   # a signal between the check and the start
                    child.terminate()
                rc = child.wait()
                signal.alarm(0)
    if got:
        return 128 + got
    return rc if rc >= 0 else 128 - rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
