#!/usr/bin/env python3
"""bus-inbox: one long-lived bus listener per role, and a blocking reader that wakes the role ONLY when
a line arrives, at a heartbeat, or when the listener is dead.

  bus-inbox.py start  <name>           start the listener (idempotent; a second start is a no-op)
  bus-inbox.py wait   <name> [max_s]   block until new inbox lines (print them, exit 0), the heartbeat
                                       (exit 0, one HEARTBEAT line) or a dead listener (exit 2); exit 3 =
                                       another reader is already waiting (this one read nothing); exit 4 =
                                       stdout failed (cursor NOT moved). At-least-once: a crash between the
                                       flush and the cursor write repeats those lines to the next reader.
  bus-inbox.py status <name>           exit 0 alive, 2 dead
  bus-inbox.py follow [<name>]         the bus follower: run as a Claude Code plugin monitor
                                       (plugins/team-bus), prints each message as it arrives; the name
                                       defaults to $TEAM_ROLE. See the BUS FOLLOWER comment below.
  bus-inbox.py follow-stop <name>      stop a stuck follower (the role then arms `wait`)

Why: a Monitor is capped at 30 min, so every idle role woke 48 times a day to re-arm it, and each re-arm
took its name off the bus for a moment (a send in that moment is refused with unknown_peer and lost).
Here the listener is never restarted on a wake; only the reader is. The inbox is a file with a byte
cursor, so a line that lands between two readers is returned by the next one.

Layout under $BUS_INBOX_DIR (default $TEAM_DIR/bus-inbox): <name>.log inbox, <name>.cursor bytes
consumed, <name>.pid "<pump pid> <client pid>", <name>.lock flock shared by writer and reader.
<name>.disconnected marks a deliberate disconnect for bin/hooks/stop-bus-reader.sh; `start` removes it.

Process shape: `start` runs a detached PUMP (this file, `_pump`), which runs client.py with its stdout
on a pipe and appends each line to the inbox under the lock. The client gets PDEATHSIG, so it cannot
outlive the pump. The pump ends on the client's EOF. client.py exits by itself when the role's Claude
Code process dies (its owner watch, 10 s), so nothing outlives the role. Both are keyed to the role's
CC pid (INTER_SESSION_PPID_OVERRIDE / _OWNER_PID, resolved here before the launching shell exits), so
send.py and list.py --self from the role find the listener, and a Monitor still armed for the same
role makes `start` fail loud ("another monitor for this session is already running").

Size: once everything is read (cursor == size) and the inbox is over BUS_INBOX_CAP_BYTES (1 MiB), the
pump rotates it to <name>.log.1 (one generation) before the next append. Unread lines are never
rotated away; an unread inbox grows only while its role is alive and not reading.
"""
import fcntl, os, re, signal, subprocess, sys, time
from pathlib import Path

IS_BIN = Path(os.environ.get("IS_BIN") or Path.home() / ".claude/skills/is/bin")
# A burst becomes one wake: after the first new byte, wait until the inbox has been quiet for SETTLE_S
# (at most SETTLE_MAX_S). A fixed 2 s sleep split a 3-message burst 2+1 (bus-send takes ~1 s per call).
SETTLE_S = float(os.environ.get("BUS_INBOX_SETTLE_S") or 2)
SETTLE_MAX_S = float(os.environ.get("BUS_INBOX_SETTLE_MAX_S") or 15)
CAP = int(os.environ.get("BUS_INBOX_CAP_BYTES") or 1 << 20)
START_WAIT_S = float(os.environ.get("BUS_INBOX_START_WAIT_S") or 3)


def _dir() -> Path:
    base = os.environ.get("BUS_INBOX_DIR") or (
        str(Path(os.environ["TEAM_DIR"]) / "bus-inbox") if os.environ.get("TEAM_DIR") else "")
    if not base:
        sys.exit("bus-inbox: set BUS_INBOX_DIR or TEAM_DIR")
    d = Path(base)
    d.mkdir(parents=True, exist_ok=True)
    return d


class P:
    def __init__(self, name):
        d = _dir()
        self.inbox, self.cursor = d / f"{name}.log", d / f"{name}.cursor"
        self.pid, self.lock, self.err = d / f"{name}.pid", d / f"{name}.lock", d / f"{name}.pump.err"


class Locked:
    def __init__(self, path):
        self.path = path

    def __enter__(self):
        self.fd = os.open(self.path, os.O_WRONLY | os.O_CREAT, 0o600)
        fcntl.flock(self.fd, fcntl.LOCK_EX)

    def __exit__(self, *a):
        os.close(self.fd)


def _is_cc(pid: int) -> bool:
    """pid is a Claude Code process: argv[0] named claude, the native build (its process name, or an executable under
    .../claude/versions/), or node/bun running Claude Code."""
    try:
        argv = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
        stat = Path(f"/proc/{pid}/stat").read_text()
    except OSError:
        return False
    exe = os.path.basename(argv[0].decode(errors="replace")).lower() if argv and argv[0] else ""
    rest = b" ".join(argv[1:]).decode(errors="replace").lower()
    if exe == "claude" or exe.startswith("claude-"):
        return True
    # The native build runs as <dir>/claude/versions/<version>: argv[0] can be the version
    # number, so the process name and the executable path are checked as well.
    comm = stat[stat.find("(") + 1:stat.rfind(")")].lower()
    try:
        target = os.readlink(f"/proc/{pid}/exe")
    except OSError:
        target = ""
    if comm == "claude" or "/claude/versions/" in target \
            or (argv and b"/claude/versions/" in argv[0]):
        return True
    return exe in ("node", "node.exe", "bun") and ("/claude" in rest or "claude-code" in rest or "/.claude/" in rest)


def _ancestors():
    """Parent, grandparent, ... up to (not including) pid 1; stops at the first unreadable one."""
    pid, seen = os.getppid(), set()
    while pid > 1 and pid not in seen:
        seen.add(pid)
        yield pid
        try:
            pid = int(Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[1])
        except (OSError, IndexError, ValueError):
            return


def _cc_pid() -> int:
    """shared.find_cc_ancestor_pid's rule, read from /proc: that one needs psutil, which only the skill
    venv has, and returns -1 SILENTLY under the system python."""
    for pid in _ancestors():
        if _is_cc(pid):
            return pid
    return -1


def _argv(pid: int):
    try:
        if Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] == "Z":
            return None
        return [x.decode(errors="replace") for x in Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")]
    except (OSError, IndexError):
        return None


# Memory cap (bin/role-cap-exec.sh): with CLAUDE_CODE_TOOL_MEMORY_LIMIT set, Claude Code runs every Bash command of a
# role, background ones included, in `claude-code-bash`, a cgroup beside the role's own. The listener and the reader
# are started from Bash, so they would sit under the cap, and a kernel kill at the cap picks the largest process
# there, which can be the reader rather than a runaway spread over many small ones. They move to the role claude's own
# cgroup (no cap; the role's lifetime) first thing; a failed move is logged and changes nothing else. Nested (claude
# itself under a cap): stay. Without a cap this does nothing.
_CAP = "claude-code-bash"


def _cgroup_of(pid) -> str:
    try:
        for line in Path(f"/proc/{pid}/cgroup").read_text().splitlines():
            if line.startswith("0::"):
                return line[3:]
    except (OSError, UnicodeDecodeError):   # a cgroup name is bytes; read_text decodes it as UTF-8
        pass
    return ""


def _leave_tool_cap(pids, cc=None) -> str:
    """Move `pids` from the role's command cap into the cgroup of the claude that owns the cap. Returns what happened.

    Claude Code makes the cap in the parent dir of its own cgroup, so its owner is the process whose cgroup is a SIBLING
    of the cap. Candidates, in order: each ancestor, then `cc` (the pump's recorded claude, for a pump that a
    self-reload finds reparented). The first sibling wins; the first process that looks like Claude Code but is not a
    sibling (claude itself under a cap, a nested session) ends the search: stay. A claude found by name alone is never
    trusted (a session started as the versioned binary is not named claude, and its ancestor is then another role's
    claude)."""
    parts = _cgroup_of(os.getpid()).strip("/").split("/")
    if _CAP not in parts:
        return ""
    cap = "/" + "/".join(parts[:parts.index(_CAP) + 1])
    parent = cap.rsplit("/", 1)[0]
    dest = None
    for pid in list(_ancestors()) + ([cc] if cc and cc > 0 else []):
        g = _cgroup_of(pid)
        if g and g != cap and g.rsplit("/", 1)[0] == parent and _CAP not in g.strip("/").split("/"):
            dest = g
            break
        if _is_cc(pid):
            return f"tool cap: claude {pid} is not beside the cap {cap} (its cgroup {g or '?'}), staying"
    if dest is None:
        return f"tool cap: no process beside the cap {cap} among the ancestors, staying"
    procs = os.path.join(os.environ.get("BUS_INBOX_CGROUP_ROOT") or "/sys/fs/cgroup", dest.strip("/"), "cgroup.procs")
    moved, failed = [], []
    for pid in pids:
        if not pid or _CAP not in _cgroup_of(pid).strip("/").split("/"):
            continue
        try:
            with open(procs, "w") as fh:
                fh.write(str(pid))
            moved.append(str(pid))
        except OSError as exc:
            failed.append(f"{pid} ({exc.strerror or exc})")
    return (f"tool cap: moved {' '.join(moved) or 'nothing'} from {cap} to {dest}"
            + (f"; NOT moved: {', '.join(failed)}" if failed else ""))


def _alive(p: P, name: str):
    """(pump, client) if BOTH are alive and are what the pidfile says (no recycled-pid match), else None."""
    try:
        pump, client = (int(x) for x in p.pid.read_text().split())
    except (OSError, ValueError):
        return None
    a, c = _argv(pump), _argv(client)
    if not a or not c:
        return None
    if not (any(x.endswith("bus-inbox.py") for x in a) and "_pump" in a and name in a):
        return None
    if not (any(x.endswith("client.py") for x in c) and "--name" in c and c[c.index("--name") + 1] == name):
        return None
    return pump, client


def _cursor_reset(p: P, size: int, cur: int, where: str) -> int:
    """Caller holds p.lock. The inbox is SHORTER than the cursor: it was deleted or truncated from outside.
    Left alone, every later line was skipped until the file grew past the old cursor, and then
    read from mid-line. Reset to 0 (the file holds only lines written since) and log it
    in <name>.pump.err, the role's bus-inbox log."""
    p.cursor.write_text("0")
    try:
        with open(p.err, "a") as fh:
            fh.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} {where}[{os.getpid()}] cursor reset: "
                     f"inbox is {size} bytes but the cursor was {cur} (deleted or truncated from outside); "
                     f"reading from 0\n")
    except OSError:
        pass
    return 0


def _append(p: P, data: bytes):
    with Locked(p.lock):
        size = p.inbox.stat().st_size if p.inbox.exists() else 0
        cur = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
        if cur > size:
            cur = _cursor_reset(p, size, cur, "pump")
        if size > CAP and cur >= size:
            os.replace(p.inbox, str(p.inbox) + ".1")
            p.cursor.write_text("0")
        with open(p.inbox, "ab") as f:
            f.write(data)


# SELF-RELOAD. The pump is a long-lived per-role daemon, so a committed bus-inbox.py must reach it
# without a hand restart. The rules of bin/lib/self-reload.sh, in python: debounce on FILE AGE, compile()
# before exec, re-exec with the ORIGINAL argv (inherited-* flags stripped first, so the second reload is
# as clean as the first) and the unchanged environment, carry the client's stdout pipe across the exec
# (PEP 446 would close it), and let the NEW image write the audit line to the same self-reload.log.
# The client is NOT restarted: the name never leaves the bus, so nothing is refused while it happens.
# Nothing is lost in the pipe either: the pump reads the raw fd and execs only with no partial line
# held, so every byte the old image took off the pipe is already in the inbox.
# bus-inbox.py imports nothing from bin/ (stdlib only), so this file is its whole code set.
SELF_RELOAD_MIN_AGE = float(os.environ.get("SELF_RELOAD_MIN_AGE") or 10)
_INH = ("--inherited-listener-fd", "--inherited-listener-pid")


def _sr_stat():
    try:
        st = os.stat(os.path.abspath(__file__))
        return (st.st_size, st.st_ctime_ns)
    except OSError:
        return None


def _plog(msg: str):
    sys.stderr.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} pump[{os.getpid()}] {msg}\n")
    sys.stderr.flush()


def _write_reload_audit(what="pump"):
    """Written by the NEW image only, so it records a reload that happened. The line contains "re-exec"
    and ENDS with the absolute script path, so a reader can tell which file was reloaded and when."""
    td = os.environ.get("TEAM_DIR")
    if not td:
        _plog("self-reload: TEAM_DIR unset; reload not recorded")
        return
    try:
        d = Path(td) / "audit" / "watchdog"
        d.mkdir(parents=True, exist_ok=True)
        with open(d / "self-reload.log", "a") as fh:
            fh.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} self-reload: bus-inbox {what} "
                     f"pid={os.getpid()} re-exec CONFIRMED by the new image; re-exec {os.path.abspath(__file__)}\n")
    except OSError as exc:
        _plog(f"self-reload: audit write failed ({exc!r})")


def _pump(argv) -> int:
    name, cc = argv[0], int(argv[1])
    inh_fd = int(argv[argv.index("--inherited-listener-fd") + 1]) if "--inherited-listener-fd" in argv else None
    inh_pid = int(argv[argv.index("--inherited-listener-pid") + 1]) if "--inherited-listener-pid" in argv else None
    p = P(name)
    msg = _leave_tool_cap([os.getpid()] + ([inh_pid] if inh_pid else []), cc)
    if msg:
        _plog(msg)
    if inh_fd is not None and inh_pid is not None:
        # ADOPT our own claim: same pid, same client, same pipe. Never "already running" against ourselves.
        fd, cpid = inh_fd, inh_pid
        _write_reload_audit()
        _plog(f"self-reload: adopted client {cpid} on fd {fd}")
    else:
        env = dict(os.environ, INTER_SESSION_PPID_OVERRIDE=str(cc), INTER_SESSION_OWNER_PID=str(cc),
                   PYTHONUNBUFFERED="1")

        def _die_with_pump():
            import ctypes
            ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG

        child = subprocess.Popen([sys.executable, str(IS_BIN / "client.py"), "--name", name],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 env=env, preexec_fn=_die_with_pump)
        fd, cpid = os.dup(child.stdout.fileno()), child.pid
        child.stdout.close()
    p.pid.write_text(f"{os.getpid()} {cpid}\n")
    signal.signal(signal.SIGTERM, lambda *_: os.kill(cpid, signal.SIGTERM))
    import select
    baseline, partial = _sr_stat(), b""
    while True:
        r, _, _ = select.select([fd], [], [], 2.0)
        if r:
            data = os.read(fd, 65536)
            if not data:
                break
            partial += data
            cut = partial.rfind(b"\n")
            if cut >= 0:
                _append(p, partial[:cut + 1])
                partial = partial[cut + 1:]
            continue
        cur = _sr_stat()
        if partial or cur is None or cur == baseline or time.time() - cur[1] / 1e9 < SELF_RELOAD_MIN_AGE:
            continue
        try:
            src = open(os.path.abspath(__file__), "rb").read()
            compile(src, os.path.abspath(__file__), "exec")
        except (OSError, SyntaxError, ValueError) as exc:
            _plog(f"self-reload: new file fails to compile ({exc!r}); staying on old code")
            baseline = cur
            continue
        clean, skip = [], False
        for a in argv:
            if skip:
                skip = False
                continue
            if a in _INH:
                skip = True
                continue
            clean.append(a)
        try:
            os.set_inheritable(fd, True)
            _plog("self-reload: file changed and settled; re-exec")
            os.execv(sys.executable, [sys.executable, os.path.abspath(__file__), "_pump", *clean,
                                      "--inherited-listener-fd", str(fd), "--inherited-listener-pid", str(cpid)])
        except OSError as exc:
            _plog(f"self-reload: exec FAILED ({exc!r}); continuing on the old code")
            baseline = cur
    if partial:
        _append(p, partial + b"\n")
    try:
        _, status = os.waitpid(cpid, 0)
        rc = os.waitstatus_to_exitcode(status)
    except ChildProcessError:
        rc = "unknown"
    _append(p, f"[bus-inbox] listener for {name} exited rc {rc}\n".encode())
    return 0


def _start_failure_lines(new: bytes) -> str:
    """The lines that mean OUR listener did not come up, and only those.

    Only two sources count: the pump's own exit line ("[bus-inbox] listener for <n> exited ...") and a
    notice the CLIENT prints about itself -- "[inter-session] <notice>" (another monitor already running,
    hello rejected, name taken / renamed, identity check failed, owner gone, dependencies missing). A
    MESSAGE is "[inter-session msg=<id> ...] <text>" and its overflow line "[inter-session msg=<id> cont]";
    a message saying "rejected" or "already running" is mail, never a start failure. The first seconds
    after a start are exactly when retrying senders deliver, so matching message text made `start`
    report "did not start" on a healthy listener and left the role unarmed.
    """
    bad = []
    for line in new.split(b"\n"):
        if line.startswith(b"[inter-session msg="):
            continue
        if line.startswith(b"[bus-inbox] listener for ") or line.startswith(b"[inter-session] "):
            bad.append(line.decode(errors="replace"))
    return "\n".join(bad)


def _stop_failed_start(p: P, name: str):
    """A `start` that reports failure leaves no listener behind. After a name collision client.py
    renames itself to <name>-2 and stays on the bus, while its argv still says --name <name>; a retried
    `start` then reported it "already running" and every message to <name> went to the other session.
    Stop the pump (its SIGTERM handler stops the client) and wait until it is gone, so its exit line is
    in the inbox before the next `start` takes its mark."""
    live = _alive(p, name)
    if not live:
        return
    try:
        os.kill(live[0], signal.SIGTERM)
    except OSError:
        return
    deadline = time.monotonic() + START_WAIT_S
    while time.monotonic() < deadline and _argv(live[0]) is not None:
        time.sleep(0.1)


def start(name: str) -> int:
    p = P(name)
    # A start ends a deliberate disconnect: the <name>.disconnected marker (bin/hooks/stop-bus-reader.sh)
    # is removed first, so a start that fails, or a new role that takes a retired role's name, is not
    # covered by an old marker and the Stop hook blocks on its dead listener again.
    try:
        p.inbox.with_name(f"{name}.disconnected").unlink(missing_ok=True)
    except OSError as exc:
        print(f"bus-inbox: cannot remove the disconnect marker for {name} ({exc!r}); the Stop hook "
              f"will not report this listener dead", file=sys.stderr)
    with Locked(str(p.lock) + ".start"):          # two concurrent starts give ONE listener
        live = _alive(p, name)
        if live:
            print(f"bus-inbox: listener for {name} already running (pump {live[0]}, client {live[1]})")
            return 0
        cc = int(os.environ.get("BUS_INBOX_CC_PID") or _cc_pid())
        if cc <= 0:
            print("bus-inbox: no Claude Code ancestor; refusing (the listener would have no owner)",
                  file=sys.stderr)
            return 1
        with Locked(p.lock):
            if not p.cursor.exists():   # first start: an old inbox is not replayed as new mail
                p.cursor.write_text(str(p.inbox.stat().st_size if p.inbox.exists() else 0))
            mark = p.inbox.stat().st_size if p.inbox.exists() else 0
        p.pid.unlink(missing_ok=True)
        with open(p.err, "ab") as err:
            subprocess.Popen([sys.executable, os.path.abspath(__file__), "_pump", name, str(cc)],
                             stdin=subprocess.DEVNULL, stdout=err, stderr=err, start_new_session=True)
        deadline = time.monotonic() + START_WAIT_S
        while time.monotonic() < deadline:
            time.sleep(0.25)
            new = b""
            if p.inbox.exists():
                with open(p.inbox, "rb") as f:
                    f.seek(mark)
                    new = f.read()
            bad = _start_failure_lines(new)
            if bad:
                print(f"bus-inbox: listener for {name} did not start:\n{bad}", file=sys.stderr)
                _stop_failed_start(p, name)
                return 1
        live = _alive(p, name)
        if not live:
            print(f"bus-inbox: listener for {name} not alive after {START_WAIT_S:g}s; see {p.err}",
                  file=sys.stderr)
            return 1
        print(f"bus-inbox: listener for {name} started (pump {live[0]}, client {live[1]}, "
              f"owner cc {cc}, inbox {p.inbox})")
        return 0


_READER_FD = None


def wait(name: str, max_s: float) -> int:
    """Block for new lines; AT-LEAST-ONCE: the cursor moves only after the lines were written AND flushed.

    The cursor used to move BEFORE the print, so a failed write (closed pipe,
    full disk, a locale that cannot encode the text, a kill between the two) consumed lines nobody saw.
    Now the bytes go to stdout's buffer unencoded, are flushed, and only then is the cursor advanced; a
    crash between flush and cursor write shows those lines AGAIN to the next reader (a duplicate, never a
    loss). And ONE reader per name: a second `wait` (an accidental double arm) exits at once, rc 3, having
    read nothing -- two readers used to split the inbox between two outputs.
    """
    global _READER_FD
    p = P(name)
    _READER_FD = os.open(str(p.lock) + ".reader", os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(_READER_FD, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print(f"[bus-inbox] READER ALREADY RUNNING for {name}: another `wait` holds it; this one read "
              f"nothing. Do not re-arm until that one completes (`bus-inbox.py status {name}`).")
        return 3
    # Only the reader leaves the cap: its shell stays (the shell's whole command may be more than this wait).
    msg = _leave_tool_cap([os.getpid()])
    if msg:
        try:
            with open(p.err, "a") as fh:
                fh.write(f"{time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())} reader[{os.getpid()}] {msg}\n")
        except OSError:
            pass
    t0 = time.monotonic()
    while True:
        out = None
        with Locked(p.lock):
            cur = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
            size = p.inbox.stat().st_size if p.inbox.exists() else 0
            if cur > size:
                cur = _cursor_reset(p, size, cur, "reader")
            pending = size > cur
        if pending:
            t_first, last_size, t_last = time.monotonic(), size, time.monotonic()
            while time.monotonic() - t_last < SETTLE_S and time.monotonic() - t_first < SETTLE_MAX_S:
                time.sleep(0.25)
                now_size = p.inbox.stat().st_size if p.inbox.exists() else 0
                if now_size != last_size:
                    last_size, t_last = now_size, time.monotonic()
            with Locked(p.lock):
                cur = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
                with open(p.inbox, "rb") as f:
                    f.seek(cur)
                    chunk = f.read()
                end = chunk.rfind(b"\n")
                if end >= 0:             # whole lines only
                    out = chunk[:end + 1]
        if out:
            try:
                sys.stdout.buffer.write(out)
                sys.stdout.buffer.flush()
            except (OSError, ValueError) as exc:
                sys.stderr.write(f"[bus-inbox] could not deliver {len(out)} bytes ({exc!r}); cursor NOT "
                                 f"moved, the next reader gets them\n")
                sys.stderr.flush()
                os._exit(4)   # not `return`: the interpreter's exit flush would fail on the same stdout -> rc 120
            with Locked(p.lock):          # the pump never rotates while cur < size, so cur is still valid
                p.cursor.write_text(str(cur + len(out)))
            if not _alive(p, name):   # the lines may include the pump's own exit line: say DEAD, rc 2
                print(f"[bus-inbox] LISTENER DEAD for {name}: run `bus-inbox.py start {name}`, re-arm "
                      f"wait, and record it with bin/status-line.sh (not a bus status: line)")
                sys.stdout.flush()
                return 2
            return 0
        if not _alive(p, name):
            print(f"[bus-inbox] LISTENER DEAD for {name}: run `bus-inbox.py start {name}`, re-arm wait, "
                  f"and record it with bin/status-line.sh (not a bus status: line)")
            return 2
        if time.monotonic() - t0 >= max_s:
            print(f"[bus-inbox] HEARTBEAT {name}: no message in {max_s:g}s, listener alive")
            return 0
        time.sleep(1)


def status(name: str) -> int:
    p = P(name)
    live = _alive(p, name)
    size = p.inbox.stat().st_size if p.inbox.exists() else 0
    cur = p.cursor.read_text().strip() if p.cursor.exists() else "-"
    reader = "none"
    fd = os.open(str(p.lock) + ".reader", os.O_WRONLY | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        reader = "armed"            # a `wait` holds the reader lock
    finally:
        os.close(fd)
    print(f"name={name} listener={'pump %d client %d' % live if live else 'DEAD'} reader={reader} "
          f"inbox_bytes={size} cursor={cur}{_follow_status(p, name, reader)}")
    return 0 if live else 2


# BUS FOLLOWER (docs/BUS-INBOX.md "Bus follower"): the reader as a Claude Code plugin monitor. Claude Code runs a
# plugin's monitor command for the session's whole life and delivers each stdout write as a notification, so a role
# whose .args load plugins/team-bus gets every bus message as it arrives, with nothing to arm, re-arm or read back.
#   - Identity: the name is argv, else $TEAM_ROLE (the monitor command names no role); both given must agree; in a
#     tmux window of $TEAM_SESSION the window name must agree too. Refused on stdout (one line naming the wait reader),
#     exit 0, so Claude Code shows why.
#   - It holds the wait reader's lock (<name>.lock.reader), so `wait` exits 3 while it runs and `status` says
#     reader=armed; a `wait` already running is waited for, then taken over.
#   - It starts the listener when it is not running, and restarts it (at most every FOLLOW_RESTART_EVERY_S) when it
#     dies or its exit line appears.
#   - Output, one line per message: "bus msg=<id> from=<peer>: <text>", continuation lines folded in. A line is cut at
#     FOLLOW_LINE_MAX UTF-16 units (Claude Code counts JS string length) with the inbox line and byte range of the
#     whole message. At most FOLLOW_BATCH_LINES lines and FOLLOW_BATCH_MAX units per notification, and FOLLOW_GAP_S
#     between notifications: Claude Code drops monitor output past its rate limit, and one notification every 2.5 s
#     stays under it.
#   - Byte offsets: the cursor moves past a message only after its notification is written and flushed (at least
#     once, as `wait`). A follower killed between the two repeats those lines to the next reader.
#   - Heartbeat: <name>.follow.hb, its mtime every second and stall_since while lines wait undelivered; `status`
#     prints reader_kind=follow, follower_pid, hb_age and stall_age, or follower=dead.
#   - It exits 5, silently, when its parent or its claude is gone; the kernel frees the lock. Claude Code does not
#     restart a monitor that died (and /reload-plugins does not re-arm it; measured on 2.1.336), so the Stop hook
#     (bin/hooks/stop-bus-reader.sh) then sees reader=none and sends the role to the wait reader until its next start.
#   - Self-reload as the pump does, keeping stdout and the reader lock fd across the exec.
#   - stdout is the model's channel: warnings and tracebacks go to <name>.follow.err.
FOLLOW_LINE_MAX = int(os.environ.get("BUS_FOLLOW_LINE_MAX") or 480)
FOLLOW_BATCH_MAX = int(os.environ.get("BUS_FOLLOW_BATCH_MAX") or 2400)
FOLLOW_BATCH_LINES = int(os.environ.get("BUS_FOLLOW_BATCH_LINES") or 8)
FOLLOW_GAP_S = float(os.environ.get("BUS_FOLLOW_GAP_S") or 2.5)
FOLLOW_RESTART_EVERY_S = float(os.environ.get("BUS_FOLLOW_RESTART_EVERY_S") or 60)
_FINH = "--inherited-reader-fd"
_NAME_RE = r"[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?"
_HEAD_RE = re.compile(rb'^\[inter-session msg=([0-9A-Za-z_-]+) from="([^"\]\[]*)"(?: "[^"\]\[]*")*(?: truncated=\d+)?\] ?(.*)$')
_CONT_RE = re.compile(rb'^\[inter-session msg=([0-9A-Za-z_-]+) cont\] ?(.*)$')
_EXIT_RE = re.compile(rb'^\[bus-inbox\] listener for (\S+) exited rc (\S+)$')


def _utc() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _fpaths(p: P, name: str):
    d = p.inbox.parent
    return d / f"{name}.reader.kind", d / f"{name}.follow.hb", d / f"{name}.follow.err", d / f"{name}.follow.log"


def _fallback_cmd(name: str) -> str:
    return f"python3 {os.path.abspath(__file__)} wait {name} 7200 (Bash, run_in_background)"


def _u16(s: str) -> int:
    return len(s.encode("utf-16-le", "surrogatepass")) // 2


def _cut16(s: str, n: int) -> str:
    """The longest prefix of s that is at most n UTF-16 units."""
    out, k = [], 0
    for ch in s:
        w = 2 if ord(ch) > 0xFFFF else 1
        if k + w > n:
            break
        out.append(ch)
        k += w
    return "".join(out)


def _env_role(pid: int) -> str:
    try:
        with open(f"/proc/{pid}/environ", "rb") as fh:
            for x in fh.read().split(b"\0"):
                if x.startswith(b"TEAM_ROLE="):
                    return x[10:].decode(errors="replace")
    except OSError:
        pass
    return ""


def _is_follower(pid, name: str) -> bool:
    """pid runs `bus-inbox.py follow` for this role: the name is in its argv, or its argv names no role and its
    TEAM_ROLE is this role (the plugin monitor's command)."""
    a = _argv(pid) if isinstance(pid, int) and pid > 0 else None
    if not a or not any(x.endswith("bus-inbox.py") for x in a) or "follow" not in a:
        return False
    if name in a:
        return True
    tail = [x for x in a[a.index("follow") + 1:] if x]
    return (not tail or tail[0].startswith("--")) and _env_role(pid) == name


def _kind_read(kind: Path) -> dict:
    try:
        f = kind.read_text().split()
    except OSError:
        return {}
    d = {"kind": f[0]} if f else {}
    for x in f[1:]:
        k, _, v = x.partition("=")
        d[k] = int(v) if v.isdigit() else v
    return d


def _follow_status(p: P, name: str, reader: str) -> str:
    """The follower part of a `status` line; empty for a role that never had a follower."""
    kind, hb, _e, _l = _fpaths(p, name)
    k = _kind_read(kind)
    if k.get("kind") != "follow":
        return ""
    pid = k.get("pid")
    if _is_follower(pid, name):
        try:
            age = max(0, int(time.time() - hb.stat().st_mtime))
            stall = hb.read_text().split("stall_since=")[1].split()[0]
            stall_age = int(time.time() - float(stall)) if stall != "-" else 0
        except (OSError, IndexError, ValueError):
            age, stall_age = -1, 0
        return f" reader_kind=follow follower_pid={pid} hb_age={age} stall_age={stall_age}"
    return f" reader_kind={'wait' if reader == 'armed' else 'none'} follower=dead follower_pid={pid}"


def _identity(arg_name: str):
    """(name, '') or (None, why)."""
    env_name = (os.environ.get("TEAM_ROLE") or "").strip()
    name = arg_name or env_name
    if not name:
        return None, "TEAM_ROLE is not set in this session and no role name was given"
    if arg_name and env_name and arg_name != env_name:
        return None, f"the role name given ({arg_name}) is not TEAM_ROLE ({env_name})"
    if not re.fullmatch(_NAME_RE, name):
        return None, f"{name[:40]!r} is not a bus name"
    pane, ses = os.environ.get("TMUX_PANE"), os.environ.get("TEAM_SESSION")
    if pane and ses:
        try:
            r = subprocess.run(["tmux", "display", "-p", "-t", pane, "#{session_name}\t#{window_name}"],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=3)
            sw = r.stdout.strip().split("\t")
        except (OSError, subprocess.SubprocessError):
            sw = []
        if len(sw) == 2 and sw[0] == ses and sw[1] != name:
            return None, f"TEAM_ROLE is {name} but this pane is window {sw[1]} of {ses}"
    return name, ""


def _pump_conflict(p: P, name: str, cc: int) -> str:
    """'' when the role's listener is missing or belongs to this session; else why the follower must not start (the
    listener of this name belongs to another live Claude Code session)."""
    try:
        pump = int(p.pid.read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return ""
    a = _argv(pump)
    if not a or "_pump" not in a:
        return ""
    i = a.index("_pump")
    if len(a) < i + 3 or not a[i + 2].isdigit():
        return ""
    owner = int(a[i + 2])
    if owner != cc and _argv(owner) is not None and _is_cc(owner):
        return f"the listener for {name} (pump {pump}) belongs to another Claude Code session (pid {owner})"
    return ""


class _Follower:
    def __init__(self, name: str, p: P, cc: int):
        self.name, self.p, self.cc = name, p, cc
        self.kind, self.hb, self.ferr, self.flog = _fpaths(p, name)
        self.ppid0 = os.getppid()
        self.last_emit = 0.0
        self.stall_since = None
        self.listener_bad = False
        self.restart_at = 0.0
        self.next_alive_check = 0.0

    def log(self, msg: str):
        try:
            with open(self.ferr, "a") as fh:
                fh.write(f"{_utc()} follow[{os.getpid()}] {msg}\n")
        except OSError:
            pass

    def emit(self, lines):
        """Write lines as ONE notification, FOLLOW_GAP_S after the previous one. Exit 4 on a write error."""
        wait_s = self.last_emit + FOLLOW_GAP_S - time.monotonic()
        if wait_s > 0:
            time.sleep(wait_s)
        text = "\n".join(x.replace("\r", " ") for x in lines) + "\n"
        try:
            sys.stdout.buffer.write(text.encode("utf-8", "replace"))
            sys.stdout.buffer.flush()
        except (OSError, ValueError) as exc:
            self.log(f"stdout failed ({exc!r}); cursor unchanged, exiting 4")
            os._exit(4)
        self.last_emit = time.monotonic()

    def heartbeat(self):
        try:
            tmp = Path(str(self.hb) + ".tmp")
            tmp.write_text(f"pid={os.getpid()} stall_since={int(self.stall_since) if self.stall_since else '-'}\n")
            os.replace(tmp, self.hb)
        except OSError:
            pass

    def start_listener(self, why: str):
        import contextlib
        import io
        out, err = io.StringIO(), io.StringIO()
        try:
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
                rc = start(self.name)
        except Exception as exc:   # noqa: BLE001
            rc, err = 1, io.StringIO(repr(exc))
        said = " ".join((out.getvalue() + " " + err.getvalue()).split())
        self.log(f"start ({why}): rc {rc}: {said[:300]}")
        if rc == 0:
            if self.listener_bad:
                self.emit([f"[bus-follow] the bus listener for {self.name} runs again; messages reach you."])
            self.listener_bad = False
        else:
            if not self.listener_bad:
                self.emit([f"[bus-follow] the bus listener for {self.name} could not be started ({said[:160]}); "
                           f"sends to {self.name} fail until it runs. The follower retries every "
                           f"{FOLLOW_RESTART_EVERY_S:g} s; see {self.ferr}."])
            self.listener_bad = True
            self.restart_at = time.monotonic() + FOLLOW_RESTART_EVERY_S

    def check_listener(self, force=False):
        now = time.monotonic()
        if not force and now < self.next_alive_check:
            return
        self.next_alive_check = now + 10
        if not _alive(self.p, self.name) and (force or now >= self.restart_at):
            self.start_listener("listener exit line" if force else "listener found dead")

    def where(self, a: int, b: int) -> str:
        try:
            with open(self.p.inbox, "rb") as f:
                line = f.read(a).count(b"\n") + 1
        except OSError:
            line = "?"
        return f"{self.p.inbox} line {line} (bytes {a}-{b})"

    def groups(self, out: bytes, cur: int):
        """[start, end, kind, data] per message: a head line and the cont lines of the same msg id after it."""
        g, off = [], cur
        for raw in out.splitlines(keepends=True):
            a, b, off = off, off + len(raw), off + len(raw)
            line = raw.rstrip(b"\r\n")
            m = _HEAD_RE.match(line)
            if m:
                g.append([a, b, "msg", {"id": m[1].decode(), "from": m[2].decode(errors="replace"),
                                        "text": m[3].decode(errors="replace"), "cont": []}])
                continue
            m = _CONT_RE.match(line)
            if m:
                if g and g[-1][2] == "msg" and g[-1][3]["id"] == m[1].decode():
                    g[-1][1] = b
                    g[-1][3]["cont"].append(m[2].decode(errors="replace"))
                else:
                    g.append([a, b, "cont", {"id": m[1].decode(), "text": m[2].decode(errors="replace")}])
                continue
            m = _EXIT_RE.match(line)
            if m:
                g.append([a, b, "exit", {"rc": m[2].decode(errors="replace")}])
                continue
            g.append([a, b, "other", {"text": line.decode(errors="replace")}])
        return g

    def render(self, grp) -> str:
        a, b, kind, d = grp
        if kind == "msg":
            head = f"bus msg={d['id']} from={d['from']}: "
            body = d["text"] + "".join(f" {c}" for c in d["cont"])
            if _u16(head + body) <= FOLLOW_LINE_MAX:
                return head + body
            tail = f" [cut; whole message: {self.where(a, b)}]"
            return _cut16(head + body, max(_u16(head) + 40, FOLLOW_LINE_MAX - _u16(tail))) + tail
        if kind == "cont":
            return _cut16(f"bus msg={d['id']} cont: {d['text']}", FOLLOW_LINE_MAX)
        if kind == "exit":
            return f"[bus-follow] the bus listener for {self.name} exited (rc {d['rc']}); the follower restarts it."
        text = d["text"]
        if text.startswith("[inter-session] "):
            text = "listener notice: " + text[len("[inter-session] "):]
        return _cut16(f"[bus-follow] {text}", FOLLOW_LINE_MAX)

    def orphaned(self) -> bool:
        if os.getppid() != self.ppid0 or _argv(self.cc) is None:
            self.log(f"orphaned: parent {self.ppid0} (now {os.getppid()}) or claude {self.cc} gone; exiting 5")
            return True
        return False

    def run(self, baseline, fd: int) -> int:
        p = self.p
        while True:
            if self.orphaned():
                return 5
            self.heartbeat()
            self.check_listener()
            with Locked(p.lock):
                cur = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
                size = p.inbox.stat().st_size if p.inbox.exists() else 0
                if cur > size:
                    cur = _cursor_reset(p, size, cur, "follower")
            if size <= cur:
                self.stall_since = None
                st = _sr_stat()
                if st is not None and st != baseline and time.time() - st[1] / 1e9 >= SELF_RELOAD_MIN_AGE:
                    baseline = self.reload(st, fd) or st
                time.sleep(1)
                continue
            if self.stall_since is None:
                self.stall_since = time.time()
            t_first, last_size, t_last = time.monotonic(), size, time.monotonic()
            while time.monotonic() - t_last < SETTLE_S and time.monotonic() - t_first < SETTLE_MAX_S:
                time.sleep(0.25)
                now_size = p.inbox.stat().st_size if p.inbox.exists() else 0
                if now_size != last_size:
                    last_size, t_last = now_size, time.monotonic()
            with Locked(p.lock):
                cur = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
                ino = p.inbox.stat().st_ino if p.inbox.exists() else 0
                with open(p.inbox, "rb") as f:
                    f.seek(cur)
                    chunk = f.read()
            end = chunk.rfind(b"\n")
            if end < 0:
                time.sleep(1)
                continue
            self.deliver(chunk[:end + 1], cur, ino)

    def deliver(self, out: bytes, cur: int, ino: int):
        p = self.p
        lines, end, ids, exit_seen, used = [], cur, [], False, 0
        for grp in self.groups(out, cur):
            r = self.render(grp)
            add = _u16(r) + (1 if lines else 0)
            if lines and (len(lines) >= FOLLOW_BATCH_LINES or used + add > FOLLOW_BATCH_MAX):
                break
            lines.append(r)
            used += add
            end = grp[1]
            exit_seen |= grp[2] == "exit"
            if grp[2] in ("msg", "cont"):
                ids.append(grp[3]["id"])
        self.emit(lines)
        with Locked(p.lock):           # the pump never rotates while cur < size, so the offsets are still this file's
            c2 = int(p.cursor.read_text() or 0) if p.cursor.exists() else 0
            if p.inbox.exists() and p.inbox.stat().st_ino == ino and end > c2:
                p.cursor.write_text(str(end))
        self.stall_since = time.time()   # progress: the stall clock restarts while more is pending
        try:
            with open(self.flog, "a") as fh:
                fh.write(f"{_utc()} bytes {cur}-{end} lines {len(lines)} chars {used} ids {','.join(ids) or '-'}\n")
        except OSError:
            pass
        if exit_seen:
            self.check_listener(force=True)

    def reload(self, st, fd: int):
        """Exec the file on disk with the same name, keeping stdout and the reader lock fd."""
        try:
            compile(open(os.path.abspath(__file__), "rb").read(), os.path.abspath(__file__), "exec")
        except (OSError, SyntaxError, ValueError) as exc:
            self.log(f"self-reload: new file fails to compile ({exc!r}); staying on old code")
            return st
        try:
            os.set_inheritable(fd, True)
            sys.stdout.flush()
            self.log("self-reload: file changed and settled; re-exec")
            os.execv(sys.executable, [sys.executable, os.path.abspath(__file__), "follow", self.name, _FINH, str(fd)])
        except OSError as exc:
            self.log(f"self-reload: exec FAILED ({exc!r}); continuing on the old code")
        return st


def follow(arg_name: str, rest) -> int:
    global _READER_FD
    baseline = _sr_stat()
    inh = None
    if _FINH in rest:
        try:
            inh = int(rest[rest.index(_FINH) + 1])
        except (IndexError, ValueError):
            inh = None
    name, why = _identity(arg_name)
    if name and not (os.environ.get("BUS_INBOX_DIR") or os.environ.get("TEAM_DIR")):
        name, why = None, "TEAM_DIR is not set in this session"
    if not name:
        sys.stdout.write(f"[bus-follow] not started: {why}. Use the wait reader: "
                         f"{_fallback_cmd(arg_name or os.environ.get('TEAM_ROLE') or '<your role>')}\n")
        sys.stdout.flush()
        return 0
    p = P(name)
    kind, _hb, ferr, _fl = _fpaths(p, name)
    try:                                   # stdout is the model's channel; diagnostics go to <name>.follow.err
        efd = os.open(ferr, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
        os.dup2(efd, 2)
        os.close(efd)
    except OSError:
        pass
    cc = int(os.environ.get("BUS_INBOX_CC_PID") or _cc_pid())
    f = _Follower(name, p, cc)
    if cc <= 0:
        f.log("no Claude Code ancestor: nobody reads this output; exiting")
        return 0
    if inh is None:
        c = _pump_conflict(p, name, cc)
        if c:
            sys.stdout.write(f"[bus-follow] not started: {c}. Use the wait reader: {_fallback_cmd(name)}\n")
            sys.stdout.flush()
            f.log(f"refused: {c}")
            return 0
        fd = os.open(str(p.lock) + ".reader", os.O_WRONLY | os.O_CREAT, 0o600)
        said = False
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except OSError:
                pass
            if f.orphaned():
                return 5
            if not said:
                f.log("the reader lock is held (a `wait`); taking over when it ends")
                said = True
            time.sleep(0.5)
    else:
        fd = inh
        _write_reload_audit("follower")
        f.log(f"self-reload: adopted the reader lock on fd {fd}")
    _READER_FD = fd
    try:
        kind.write_text(f"follow pid={os.getpid()} cc={cc} since={_utc()}\n")
    except OSError as exc:
        f.log(f"could not write {kind}: {exc!r}")
    msg = _leave_tool_cap([os.getpid()]) if inh is None else ""
    if msg:
        f.log(msg)
    f.heartbeat()
    if inh is None:
        with Locked(p.lock):
            cur = p.cursor.read_text().strip() if p.cursor.exists() else "0"
        f.emit([f"[bus-follow] {name}: following {p.inbox} from byte {cur}. Each line below is one bus message "
                f"(bus msg=<id> from=<peer>: <text>); act on it as on any bus message. Nothing to arm, re-arm or "
                f"read back. Ignore the sentence about a PushNotification that ends each of these notifications."])
        if not _alive(p, name):
            f.start_listener("not running at follower start")
    try:
        return f.run(baseline, fd)
    except Exception as exc:   # noqa: BLE001 -- say it once, on the model's channel, then free the lock by exiting
        import traceback
        traceback.print_exc()
        f.emit([f"[bus-follow] STOPPED: {exc!r:.200}. Use the wait reader now: {_fallback_cmd(name)}"])
        return 1


def follow_stop(name: str) -> int:
    p = P(name)
    k = _kind_read(_fpaths(p, name)[0])
    pid = k.get("pid") if k.get("kind") == "follow" else None
    if not isinstance(pid, int) or not _is_follower(pid, name):
        print(f"bus-inbox: no follower running for {name}" + (f" (recorded pid {pid} is gone)" if pid else ""))
        return 0
    os.kill(pid, signal.SIGTERM)
    for i in range(70):
        if not _is_follower(pid, name):
            print(f"bus-inbox: follower {pid} for {name} stopped; arm the wait reader: {_fallback_cmd(name)}")
            return 0
        if i == 50:
            os.kill(pid, signal.SIGKILL)
        time.sleep(0.1)
    print(f"bus-inbox: follower {pid} for {name} did not stop", file=sys.stderr)
    return 1


def main() -> int:
    a = sys.argv[1:]
    if len(a) >= 3 and a[0] == "_pump":
        return _pump(a[1:])
    if a[:1] == ["follow"]:         # the name may be absent ($TEAM_ROLE): follow() refuses on stdout, rc 0
        rest = a[1:]
        return follow(rest[0] if rest and not rest[0].startswith("--") else "", rest)
    if len(a) < 2 or a[0] not in ("start", "wait", "status", "follow-stop"):
        print(__doc__, file=sys.stderr)
        return 64
    # A name is a role name the launch scripts accept, nothing else: `bus-inbox.py start --help`
    # once wrote state files for a role called "--help". The bus itself also takes a trailing
    # hyphen; a role name may not end in one (a typo such as "impl-" would start a real listener).
    if not re.fullmatch(r"[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?", a[1]):
        print(f"[bus-inbox] invalid name {a[1]!r}: must match ^[a-z0-9]([a-z0-9-]{{0,38}}[a-z0-9])?$", file=sys.stderr)
        print(__doc__, file=sys.stderr)
        return 64
    if a[0] == "start":
        return start(a[1])
    if a[0] == "wait":
        return wait(a[1], float(a[2]) if len(a) > 2 else 7200)
    if a[0] == "follow-stop":
        return follow_stop(a[1])
    return status(a[1])


if __name__ == "__main__":
    sys.exit(main())
