#!/usr/bin/env python3
"""Retention for the scratch archive and the aside dir: list old dirs, ask each owner once, remove unclaimed ones.

Why: moving scratch aside is not freeing it. bin/tmp-scratch-mover.py moves /tmp load into the archive and never
deletes, and roles set large scratch aside by hand; both grow until the disk fills unless somebody is asked about them.

ROOTS. The archive is --archive, else TMP_ARCHIVE_DIR, else ~/.local/state/claude-orchestrator/tmp-archive; the aside
dir is --aside, else TMP_ASIDE_DIR, else <run dir>/tmp-aside (config/tmp-scratch.conf, deployment copy first; see
bin/lib/tmp_scratch_conf.py). The run dir is --team-dir, else $TEAM_DIR. Everything directly under the aside dir is an
entry, so the script refuses (rc 2) roots where that would reach other things: one root inside the other or the same,
or a root that is or holds the run dir, this clone or the home directory.

ENTRIES (the only paths this script ever lists, claims or removes):
  - <archive>/<YYYY-MM-DD>/<X>/<entry>  when the mover archived it, which the file .tmp-scratch-mover in it says. Any
    other directory of that shape, as a backup or a log tree may have, is not touched; the report counts them;
  - <aside>/<role>/<entry> when <role> is a team role, else <aside>/<entry>.
  An entry is as old as the newest change in it: the larger of mtime and ctime of anything inside, the dir itself
  included. mv, cp -p, tar and touch -d leave old mtimes on a dir set aside a minute ago; ctime says when it came. An
  archived one is also no older than <YYYY-MM-DD>. An entry older than ASIDE_RETENTION_DAYS (7) is a candidate. The
  owner is <X> or <role> when it is a team role (a name whose base, trailing digits removed, has a role file
  roles/<base>.md in this clone, or "orchestrator"); anything else (a Claude Code project key, the s/ scratchpad dir)
  goes to the orchestrator. A symlink is never an entry and is never followed; neither is a non-directory.

ASK ONCE. With --ask, each candidate not asked before goes into ONE bus line per owner (literal paths and sizes; when
the line would pass ASIDE_RETENTION_ASK_MAX_CHARS it names a list file under reports/ instead), and its asked time and
the directory's identity (device:inode:creation time, the last from statx) are recorded in
<run dir>/health/aside-retention-state.json. It is never asked again while it stays a candidate. A different directory
found at an asked path (moved in, re-extracted, deleted and recreated with the same inode, which ext4 hands out
again), or an ask recorded without an identity or with a device:inode identity only, is REPLACED: its ask and grace
start again, and it is never removed on the old ask. An entry in which something changed since the ask (the newest
change is recorded with it) is CHANGED: the same. An entry whose creation time cannot be read is asked about but
never removed.

CLAIM. An entry is kept while it holds a `.keep` (any kind) at any depth, or after `aside-retention.py keep <path>`
(the owner runs it, or the orchestrator for an owner who replied "keep <path>"). `keep` records the claim in the run
dir and creates <path>/.keep: the state of this run dir is not read by the next run, the archive is the same one. Where
the .keep cannot be made it says so (rc 2). `keep` refuses, with rc 2, any path that is not an entry (an owner dir, a
date dir, a file, anything outside the roots), so a claim that would protect nothing is never accepted. A claim on an
entry that is not old yet is kept and still holds once it ages.

DELETE IS OPT-IN. Only --delete removes anything; run without it until the reports of a first period have been
reviewed. With --delete, an entry is removed when, re-checked just before its removal against a state file RE-READ from
disk: it was asked ASIDE_RETENTION_GRACE_H (24) hours ago or more, by the wall clock and by the uptime that the runs
since have added up (a clock that is set forward is no grace period; time while the host is down does not count), it
has no claim and no .keep, it is still older than ASIDE_RETENTION_DAYS by a fresh stat, it is not a symlink, its real
path equals its literal path (no symlinked component) and sits strictly inside one of the two real roots, nothing
inside it is unreadable or unremovable (a dir without read, write and search permission: the entry is skipped whole,
never half removed), nothing is mounted in it, no mount elsewhere shows a part of it, and nobody uses it: no process of
this uid has its path in the command line, environment, cwd or an open file, `lsof +D` lists nothing in it, and no
docker container bind-mounts a path in it. What cannot be asked counts as in use: a process that hides its files (but
for those in TMP_SCRATCH_UNREADABLE_OK), a missing lsof, a docker that does not answer. These are the checks of
bin/tmp-scratch-mover.py (bin/lib/scratch_checks.py). Removal walks from the real root one component at a time with
O_NOFOLLOW, checks that the entry is the same directory (device, inode and creation time) that was checked, checks the
mounts again, and removes it by name under that pinned parent (shutil's fd-based rmtree, which removes symlinks inside
it without following them). A parent swapped for a symlink or another dir after the check is refused. Never a wildcard,
never a glob. Without --delete the same check prints WOULD DELETE.

LOCK. A run and a `keep` take the same exclusive lock (<run dir>/health/aside-retention.lock): a run that finds it held
exits 0 at once; `keep` waits for it (up to 10 minutes), so a claim can never be overwritten by a run in progress.

STATE. A recorded path that is gone while its root exists is forgotten; while its root is missing (unmounted, moved)
nothing is forgotten. A recorded path that still exists but is no longer an entry is said once as SKIP and forgotten,
never removed. An unreadable asked time (also one without a time zone) starts the ask again; a record that is
not an object is reset (BAD RECORD). A state file that exists but cannot be read is never overwritten (it may hold
claims): the run lists, asks and removes nothing, writes a NOTE in the report and, with --ask, tells the
orchestrator once per run; `keep` refuses. Options are never abbreviated (`--del` is an error).

Every run rewrites <run dir>/reports/aside-retention.md (listed, due, skipped with reason) and appends one line per
action to <run dir>/reports/aside-retention.log. Paths with a control character or '|', or that are not UTF-8, are
written JSON-quoted.

Settings (config/tmp-scratch.conf, or the environment): ASIDE_RETENTION_DAYS (1 to 3650, default 7),
ASIDE_RETENTION_GRACE_H (1 to 87600, default 24), ASIDE_RETENTION_ASK_MAX_CHARS (200 to 100000, default 3000); with a
bad value of any setting the run is refused (rc 2). Test seams, honoured only with AR_TEST_SEAMS=1: AR_NOW (the time,
also for the uptime), AR_UPTIME ("<boot id> <seconds>"), AR_NO_BTIME=1 (no creation time); AR_BUS_SEND names the sender
(default bin/bus-send.py).

Usage: aside-retention.py [--ask] [--delete] [--team-dir DIR] [--archive DIR] [--aside DIR]
       aside-retention.py keep <path> [--team-dir DIR] [--archive DIR] [--aside DIR]
Exit: 0 ok (also when another run holds the lock) | 2 bad arguments or settings, no run dir, refused roots, or keep on
      a non-entry or without its .keep | 3 a removal failed (the rest still ran).
"""
import argparse
import datetime
import fcntl
import json
import os
import re
import stat
import subprocess
import sys
import time


HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def _load_lib(name):
    import importlib.util
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, "lib", name + ".py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


conf = _load_lib("tmp_scratch_conf")
checks = _load_lib("scratch_checks")
SETTINGS = conf.load(REPO)
DAYS = conf.number(SETTINGS, "ASIDE_RETENTION_DAYS")   # None when the value is bad: main() then refuses to run
GRACE_H = conf.number(SETTINGS, "ASIDE_RETENTION_GRACE_H")
BUS_TEXT_MAX = conf.number(SETTINGS, "ASIDE_RETENTION_ASK_MAX_CHARS")
DATE_DIR = re.compile(r"^(\d{4}-\d{2}-\d{2})$")
_ROLE_NAME = re.compile(r"^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$")


def role_bases(repo=REPO):
    """Base names of the team's roles: roles/<base>.md of this clone (templates starting with '_' excluded)."""
    try:
        names = os.listdir(os.path.join(repo, "roles"))
    except OSError:
        names = []
    return {n[:-3] for n in names if n.endswith(".md") and not n.startswith("_")} | {"orchestrator"}


ROLE_BASES = role_bases()


def is_role(name):
    """True for a team role name: the bus-name shape, and its base (trailing digits removed) has a role file."""
    if not _ROLE_NAME.match(name):
        return False
    base = name.rstrip("0123456789")
    return bool(base) and base in ROLE_BASES


def now_utc():
    if os.environ.get("AR_TEST_SEAMS") == "1" and os.environ.get("AR_NOW"):
        return datetime.datetime.fromisoformat(os.environ["AR_NOW"]).replace(tzinfo=datetime.timezone.utc)
    return datetime.datetime.now(datetime.timezone.utc)


def uptime():
    """(boot id, seconds since that boot, time asleep included): a clock that no correction of the time moves."""
    if os.environ.get("AR_TEST_SEAMS") == "1" and os.environ.get("AR_UPTIME"):
        boot, s = os.environ["AR_UPTIME"].split()
        return boot, float(s)
    if os.environ.get("AR_TEST_SEAMS") == "1" and os.environ.get("AR_NOW"):
        return "test", now_utc().timestamp()
    with open("/proc/sys/kernel/random/boot_id", encoding="ascii") as f:
        return f.read().strip(), time.clock_gettime(time.CLOCK_BOOTTIME)


def waited_s(rec, up):
    """Seconds since the ask by uptime(): what the runs up to the last one added up (rec["uptime"]: boot id, seconds
    then, sum), and what this boot has added since. 0 when the record says nothing."""
    try:
        boot, at, total = rec["uptime"]
        return float(total) + max(0.0, up[1] - (float(at) if boot == up[0] else 0.0))
    except (KeyError, TypeError, ValueError):
        return 0.0


ASK_KEYS = ("asked_at", "ident", "changed", "uptime")   # what a record says about its ask, and what a new ask drops


def unask(rec):
    for k in ASK_KEYS:
        rec.pop(k, None)


def q(path):
    """A path as one safe token for the report, the log and the bus. A name that is not UTF-8 reaches Python with lone
    surrogates, which no file or pipe takes."""
    return json.dumps(path) if re.search("[\x00-\x1f\x7f|\ud800-\udfff]", path) else path


def ident_of(path):
    """'device:inode:btime' of the directory itself (not followed), or None. The ask is about this directory: a
    different one put at the same path later (mv, rsync, re-extract, rm and mkdir) was never asked about. None (no creation
    time) is recorded as no identity, and an entry without one is never removed."""
    t = checks.ident_tuple(path)
    return None if t is None else "%d:%d:%d" % t


def is_real_dir(p):
    return os.path.isdir(p) and not os.path.islink(p)


RWX = os.R_OK | os.W_OK | os.X_OK


def walk_stats(path):
    """(bytes on disk, newest mtime or ctime in ns, problem, first .keep or None) of a tree, never following a symlink.
    problem is None, or names the first part that could not be read (its newer files would be hidden from the age, a
    .keep in it too) or a dir whose contents could not be removed (no read, write and search permission), so a removal
    is skipped whole instead of half done."""
    total, newest, problems, keep = 0, 0, [], None
    try:
        st = os.lstat(path)
        total, newest = st.st_blocks * 512, max(st.st_mtime_ns, st.st_ctime_ns)
    except OSError:
        return 0, 0, "the entry cannot be read", None
    if not os.access(path, RWX):
        problems.append(path)
    for dirpath, dirnames, filenames in os.walk(path, followlinks=False,
                                                onerror=lambda e: problems.append(e.filename or path)):
        for n in dirnames + filenames:
            p = os.path.join(dirpath, n)
            if n == ".keep" and keep is None:
                keep = p
            try:
                st = os.lstat(p)
            except OSError:
                problems.append(p)
                continue
            total += st.st_blocks * 512
            newest = max(newest, st.st_mtime_ns, st.st_ctime_ns)
            if stat.S_ISDIR(st.st_mode) and not os.access(p, RWX, follow_symlinks=False):
                problems.append(p)
    return total, newest, (q(problems[0]) + " cannot be read or emptied" if problems else None), keep


def human(n):
    for unit in ("B", "K", "M", "G"):
        if n < 1024 or unit == "G":
            return ("%d%s" % (n, unit)) if unit == "B" else ("%.1f%s" % (n, unit))
        n /= 1024.0
    return str(n)


def entries(archive, aside, unmarked=None):
    """{path: (root, owner, kind, date or None)} for every entry, old or young. kind is 'archive' or 'aside'. Archive
    directories that the mover did not make are appended to the list `unmarked`."""
    out = {}
    if is_real_dir(archive):
        for d in sorted(os.listdir(archive)):
            m = DATE_DIR.match(d)
            dp = os.path.join(archive, d)
            if not m or not is_real_dir(dp):
                continue
            try:
                day = datetime.date.fromisoformat(m.group(1))
            except ValueError:
                continue
            for x in sorted(os.listdir(dp)):
                xp = os.path.join(dp, x)
                if not is_real_dir(xp):
                    continue
                owner = x if is_role(x) else "orchestrator"
                for e in sorted(os.listdir(xp)):
                    ep = os.path.join(xp, e)
                    if is_real_dir(ep) and checks.is_marked(ep):
                        out[ep] = (archive, owner, "archive", day)
                    elif is_real_dir(ep) and unmarked is not None:
                        unmarked.append(ep)
    if is_real_dir(aside):
        for x in sorted(os.listdir(aside)):
            xp = os.path.join(aside, x)
            if not is_real_dir(xp):
                continue
            if is_role(x):
                for e in sorted(os.listdir(xp)):
                    ep = os.path.join(xp, e)
                    if is_real_dir(ep):
                        out[ep] = (aside, x, "aside", None)
            else:
                out[xp] = (aside, "orchestrator", "aside", None)
    return out


def root_conflict(archive, aside, team_dir):
    """Why these two roots may not be used (see ROOTS in the module doc), or None. Compared by real path."""
    if conf.holds(archive, aside) or conf.holds(aside, archive):
        return "the archive %s and the aside dir %s overlap" % (q(os.path.realpath(archive)), q(os.path.realpath(aside)))
    for what, r in (("the archive", archive), ("the aside dir", aside)):
        other = conf.misplaced(r, REPO, team_dir)
        if other:
            return "%s %s is or holds %s" % (what, q(os.path.realpath(r)), other)
    return None


def age_days(path, info, now):
    """(age in whole days, bytes, problem, newest change, .keep) by a fresh look at the disk; the last three as in
    walk_stats."""
    _root, _owner, kind, day = info
    size, newest, problem, keep = walk_stats(path)
    age = int((now.timestamp() - newest / 1e9) // 86400)
    if kind == "archive":
        age = min(age, (now.date() - day).days)
    return age, size, problem, newest, keep


def used_by(path):
    """(reason, processes): why the entry may be in use (see DELETE IS OPT-IN), or None."""
    procs = checks.scan_processes(os.getuid(), os.getpid(), SETTINGS["TMP_SCRATCH_UNREADABLE_OK"].split(","))
    hits = checks.referencing(procs, path)
    if hits:
        return "in use: " + ", ".join("pid %d (%s, %s)" % h for h in hits[:5]), procs
    return (checks.mount_reason(path, procs) or checks.blind_reason(procs, SETTINGS["TMP_SCRATCH_UNREADABLE_OK"].split(","))
            or checks.lsof_holders(path) or checks.container_reason(path, checks.docker_mount_sources())), procs


def safe_to_remove(path, roots_real):
    """None when the literal path may be removed, else the reason it may not."""
    if os.path.islink(path):
        return "is a symlink"
    if not os.path.isdir(path):
        return "not a directory (gone or replaced)"
    real = os.path.realpath(path)
    if real != os.path.abspath(path):
        return "a component of the path is a symlink (real path %s)" % q(real)
    for root in roots_real:
        if real.startswith(root + os.sep):
            return None   # strictly inside a real root; the entry depth is enforced by the fresh scan
    return "not inside the archive or the aside dir"


class StateUnreadable(Exception):
    """The state file exists but is not a readable state: it may hold claims, so it is never overwritten."""


def load_state(p, bad=None):
    """The state; empty when the file does not exist yet. A record that is not an object is reset to {} (it held no
    claim that could be read) and its path appended to `bad`. Raises StateUnreadable for any other file."""
    try:
        with open(p, encoding="utf-8") as f:
            st = json.load(f)
    except FileNotFoundError:
        return {"paths": {}}
    except (OSError, ValueError, RecursionError) as e:   # RecursionError: deeply nested JSON
        raise StateUnreadable("%s: %s" % (q(p), e.__class__.__name__))
    if not isinstance(st, dict) or not isinstance(st.get("paths"), dict):
        raise StateUnreadable("%s: not a state object" % q(p))
    for k in list(st["paths"]):
        if not isinstance(st["paths"][k], dict):
            st["paths"][k] = {}
            if bad is not None:
                bad.append(k)
    return st


def save_state(p, st):
    os.makedirs(os.path.dirname(p), exist_ok=True)
    tmp = p + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(st, f, indent=1, sort_keys=True)
    os.replace(tmp, p)


def merge_save(p, mine, forgotten):
    """Write this run's view without losing a claim written to the file meanwhile: the file on disk is re-read, a claim
    found there is kept, this run's owner, size and ask are applied, and the paths this run forgot are dropped."""
    disk = load_state(p)
    for path in forgotten:
        disk["paths"].pop(path, None)
    for path, rec in mine["paths"].items():
        d = disk["paths"].setdefault(path, {})
        for k in ("owner", "size") + ASK_KEYS:
            if k in rec:
                d[k] = rec[k]
            elif k in ASK_KEYS:
                d.pop(k, None)
        if not d.get("claimed_at") and rec.get("claimed_at"):
            d["claimed_at"], d["claim"] = rec["claimed_at"], rec.get("claim", "?")
    save_state(p, disk)


def parse_ts(s):
    """An aware datetime, or None for anything else (also a time without a zone)."""
    try:
        t = datetime.datetime.fromisoformat(str(s).replace("Z", "+00:00"))
    except (ValueError, TypeError, OverflowError):
        return None
    return t if t.tzinfo is not None else None


def send(to, text):
    bus = os.environ.get("AR_BUS_SEND", os.path.join(HERE, "bus-send.py"))
    env = dict(os.environ, BUS_SEND_NAME="aside-retention", BUS_SEND_RETRY_S="0")
    try:
        p = subprocess.run([sys.executable, bus, "--to", to, "--text", text], env=env, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=30)
        return p.returncode == 0
    except (OSError, subprocess.TimeoutExpired):
        return False


def append(path, text):
    with open(path, "a", encoding="utf-8", errors="backslashreplace") as f:
        f.write(text)


def take_lock(path, wait_s):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
    deadline = time.monotonic() + wait_s
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return fd
        except OSError:
            if time.monotonic() >= deadline:
                os.close(fd)
                return None
            time.sleep(0.5)


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], allow_abbrev=False)   # --del is an error, never --delete
    ap.add_argument("cmd", nargs="?", choices=["keep"], help="keep <path>: record a claim")
    ap.add_argument("path", nargs="?")
    ap.add_argument("--ask", action="store_true", help="ask each owner once about new candidates")
    ap.add_argument("--delete", action="store_true", help="remove due, unclaimed candidates (default: WOULD DELETE only)")
    ap.add_argument("--team-dir", default=os.environ.get("TEAM_DIR", ""))
    ap.add_argument("--archive", default=None, help="default TMP_ARCHIVE_DIR, else ~/.local/state/claude-orchestrator/tmp-archive")
    ap.add_argument("--aside", default=None, help="default TMP_ASIDE_DIR, else <run dir>/tmp-aside")
    a = ap.parse_args(argv)
    if not a.team_dir or not os.path.isdir(a.team_dir):
        print("aside-retention: no run dir (--team-dir or TEAM_DIR); nothing done", file=sys.stderr)
        return 2
    if a.cmd is None and a.path:
        print("aside-retention: unexpected argument %r" % a.path, file=sys.stderr)
        return 2
    bad_setting = conf.problem(SETTINGS)
    if bad_setting:
        print("aside-retention: %s; refused, nothing done" % bad_setting, file=sys.stderr)
        return 2
    archive = os.path.abspath(a.archive or conf.archive_dir(SETTINGS))
    aside = os.path.abspath(a.aside or SETTINGS["TMP_ASIDE_DIR"] or os.path.join(a.team_dir, "tmp-aside"))
    conflict = root_conflict(archive, aside, a.team_dir)
    if conflict:
        print("aside-retention: %s; refused, nothing done" % conflict, file=sys.stderr)
        return 2
    roots = [r for r in (archive, aside) if is_real_dir(r)]
    roots_real = [os.path.realpath(r) for r in roots]
    now, up = now_utc(), uptime()
    stamp = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    health = os.path.join(a.team_dir, "health")
    state_p = os.path.join(health, "aside-retention-state.json")
    report_p = os.path.join(a.team_dir, "reports", "aside-retention.md")
    log_p = os.path.join(a.team_dir, "reports", "aside-retention.log")
    os.makedirs(os.path.dirname(log_p), exist_ok=True)

    for s in (sys.stdout, sys.stderr):
        s.reconfigure(errors="backslashreplace")

    def log(line):
        """To the log and to stdout. A full disk or a closed pipe ends no run between a removal and its record."""
        line = "%s %s\n" % (stamp, line)
        for what, write in ((log_p, lambda: append(log_p, line)), ("stdout", lambda: print(line, end="", flush=True))):
            try:
                write()
            except OSError as e:
                if what == log_p:
                    print("%s cannot write %s: %s" % (stamp, log_p, e.strerror), file=sys.stderr)

    lock = take_lock(os.path.join(health, "aside-retention.lock"), 600 if a.cmd == "keep" else 0)
    if lock is None:
        if a.cmd == "keep":
            print("aside-retention: another run held the lock for 10 minutes; claim NOT recorded, try again", file=sys.stderr)
            return 2
        print("%s aside-retention: another run holds the lock; nothing done" % stamp)
        return 0

    bad = []
    try:
        st = load_state(state_p, bad)
    except StateUnreadable as e:
        msg = ("the state file %s cannot be read, so it is left as it is (it may hold claims); nothing listed, asked "
               "or removed until it is fixed or moved aside" % e)
        if a.cmd == "keep":
            print("aside-retention: %s. Claim NOT recorded; touch <entry>/.keep instead." % msg, file=sys.stderr)
            return 2
        log("STATE UNREADABLE: %s" % msg)
        os.makedirs(os.path.dirname(report_p), exist_ok=True)
        with open(report_p, "w", encoding="utf-8") as f:
            f.write("# aside-retention %s (delete %s)\n\nNOTE: %s\n" % (stamp, "ON" if a.delete else "OFF", msg))
        if a.ask and not send("orchestrator", "status: [aside-retention %s] %s." % (stamp, msg)):
            log("ASK FAILED orchestrator: state file note")
        return 0
    unmarked = []
    ents = entries(archive, aside, unmarked)

    if a.cmd == "keep":
        p = os.path.abspath(a.path or "")
        if p not in ents:
            print("aside-retention: %s is not an entry of <archive>/<date>/<owner>/ or <aside>/; a claim on it would "
                  "protect nothing. Name the entry dir itself.%s" % (q(p), (
                      " It holds no %s file, so nothing here ever removes it." % checks.MARK) if p in unmarked else ""),
                  file=sys.stderr)
            return 2
        rec = st["paths"].setdefault(p, {})
        rec["claimed_at"] = stamp
        rec["claim"] = "keep command"
        save_state(state_p, st)
        log("CLAIM %s (keep command)" % q(p))
        keep = os.path.join(p, ".keep")
        try:
            if not os.path.lexists(keep):
                os.close(os.open(keep, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600))
        except OSError as e:
            print("aside-retention: cannot create %s (%s): the claim holds for this run dir only, not for a later one"
                  % (q(keep), e.strerror), file=sys.stderr)
            return 2
        return 0

    root_notes = ["%s has a symlinked component (real path %s): every removal there will be skipped"
                  % (r, os.path.realpath(r)) for r in roots if os.path.realpath(r) != r]
    root_notes += ["%s is a symlink (to %s): nothing there is listed or removed" % (r, os.path.realpath(r))
                   for r in (archive, aside) if os.path.islink(r)]
    if unmarked:
        root_notes.append("%d directories under %s have the shape of an entry but hold no %s file of the mover's: never "
                          "listed, asked about or removed (the first: %s)" % (len(unmarked), archive, checks.MARK, q(unmarked[0])))
    for p in bad:
        log("BAD RECORD %s: not an object; reset (asked again when due)" % q(p))

    listed, asked_now, due, skipped, forgotten, idents = [], {}, [], [], set(), {}
    for p in list(st["paths"]):
        rec = st["paths"][p]
        if p in ents:
            continue
        under_root = any(p.startswith(r + os.sep) for r in (archive, aside))
        if not os.path.lexists(p):
            if under_root and any(is_real_dir(r) and p.startswith(r + os.sep) for r in (archive, aside)):
                del st["paths"][p]          # gone while its root is there: forget
                forgotten.add(p)
            continue                         # root missing (unmounted, moved): forget nothing
        skipped.append((p, "no longer an entry"))
        log("SKIP %s: no longer an entry (not removed; forgotten)" % q(p))
        del st["paths"][p]
        forgotten.add(p)

    for path, info in sorted(ents.items()):
        _root, owner, _kind, _day = info
        age, size, _problem, changed, keep = age_days(path, info, now)
        rec = st["paths"].get(path)
        if age <= DAYS:
            if rec is not None and rec.get("asked_at"):
                unask(rec)
                log("YOUNG AGAIN %s: ask reset (claim, if any, kept)" % q(path))
            continue
        rec = st["paths"].setdefault(path, {})
        rec["owner"], rec["size"] = owner, size
        listed.append((path, owner, age, size))
        if keep and not rec.get("claimed_at"):
            rec["claimed_at"] = stamp
            rec["claim"] = ".keep file" if keep == os.path.join(path, ".keep") else ".keep file " + q(os.path.relpath(keep, path))
        if rec.get("claimed_at"):
            continue
        cur = ident_of(path)
        idents[path] = cur
        if rec.get("asked_at") and parse_ts(rec["asked_at"]) is None:
            # the owner is asked again: restarting the grace alone would tell nobody
            log("BAD ASK TIME %s (%r): its ask starts again" % (q(path), rec["asked_at"]))
            unask(rec)
        elif rec.get("asked_at") and rec.get("ident") != cur:
            log("REPLACED %s: not the dir that was asked about (asked %s, now %s); its ask starts again"
                % (q(path), rec.get("ident") or "no identity recorded", cur))
            unask(rec)
        elif rec.get("asked_at") and rec.get("changed") != changed:
            log("CHANGED %s: something in it changed after its owner was asked (%s); its ask starts again" % (q(path), rec["asked_at"]))
            unask(rec)
        if not rec.get("asked_at"):
            if a.ask:
                asked_now.setdefault(owner, []).append((path, size, changed))
            continue
        waited = waited_s(rec, up)
        rec["uptime"] = [up[0], up[1], waited]
        asked = parse_ts(rec["asked_at"])
        if asked is None:   # handled above (BAD ASK TIME); kept so an unreadable time can never count as due
            continue
        if now - asked >= datetime.timedelta(hours=GRACE_H):
            if waited >= GRACE_H * 3600:
                due.append((path, owner, size))
            else:
                log("WAIT %s: asked %s, but the host was up for only %.1fh of that" % (q(path), rec["asked_at"], waited / 3600))

    for owner, items in sorted(asked_now.items()):
        total = sum(s for _p, s, _c in items)
        listing = "; ".join("%s (%s)" % (q(p), human(s)) for p, s, _c in items)
        tail = (". Each is deleted after %dh unless claimed: touch <path>/.keep, or run python3 -I bin/aside-retention.py "
                "keep <path>, or reply 'keep <path>' to the orchestrator. This is the only ask." % GRACE_H)
        head = ("status: [aside-retention %s] %d dirs of yours in the scratch archive or aside dir are older than %d days (%s): "
                % (stamp, len(items), DAYS, human(total)))
        text = head + listing + tail
        if len(text) > BUS_TEXT_MAX:
            lf = os.path.join(a.team_dir, "reports", "aside-retention-ask-%s-%s.txt" % (owner, now.strftime("%Y%m%dT%H%M%SZ")))
            with open(lf, "w", encoding="utf-8") as f:
                f.write("".join("%s\t%s\n" % (q(p), human(s)) for p, s, _c in items))
            text = head + "the list is in %s" % lf + tail
        if send(owner, text):
            for p, _s, changed in items:   # the identity and the newest change are those of the scan that built this ask
                st["paths"][p].update(asked_at=stamp, ident=idents.get(p), changed=changed, uptime=[up[0], up[1], 0.0])
            log("ASKED %s: %d dirs, %s" % (owner, len(items), human(total)))
        else:
            log("ASK FAILED %s: %d dirs (will ask on the next run)" % (owner, len(items)))
    try:
        merge_save(state_p, st, forgotten)
    except StateUnreadable as e:   # replaced while this run went on: keep it, and remove nothing
        root_notes.append("the state file %s became unreadable during the run; it was left as it is, nothing removed" % e)
        log("STATE UNREADABLE: %s; not saved, nothing removed" % e)
        due = []

    rc, removed = 0, []
    for path, owner, size in due:
        try:
            fresh = load_state(state_p)["paths"].get(path, {})   # re-read from disk just before the removal
        except StateUnreadable:
            fresh = None
        info = entries(archive, aside).get(path)
        ident = checks.ident_tuple(path)   # the directory every later check is about
        if ident is not None:
            reason = None
        elif os.path.lexists(path):
            reason = "no creation time readable (statx btime), so it cannot be told from a recreated dir; never removed"
        else:
            reason = "gone"
        if reason is None and fresh is None:
            reason = "the state file became unreadable"
        if reason is None:
            reason = safe_to_remove(path, roots_real)
        if reason is None and info is None:
            reason = "no longer an entry"
        if reason is None and fresh.get("claimed_at"):
            reason = "claimed"
        if reason is None and fresh.get("ident") != "%d:%d:%d" % ident:
            reason = "not the dir that was asked about; asked again on the next --ask run"
        if reason is None:
            asked = parse_ts(fresh.get("asked_at", ""))
            if asked is None or now - asked < datetime.timedelta(hours=GRACE_H) or waited_s(fresh, up) < GRACE_H * 3600:
                reason = "not asked %dh ago" % GRACE_H
        if reason is None:
            age_now, _s, problem, changed, keep = age_days(path, info, now)
            if keep:
                reason = ".keep appeared (%s)" % q(keep)
            elif problem:
                reason = "%s: skipped whole, never half removed" % problem
            elif age_now <= DAYS or changed != fresh.get("changed"):
                reason = "changed since its owner was asked; asked again when it is %d days old" % DAYS
        if reason is None:
            reason, procs = used_by(path)
        if reason is not None:
            skipped.append((path, reason))
            log("SKIP %s: %s" % (q(path), reason))
            continue
        if not a.delete:
            log("WOULD DELETE %s (owner %s, %s, asked %s)" % (q(path), owner, human(size), fresh.get("asked_at")))
            continue
        try:
            checks.remove_entry(path, os.path.realpath(info[0]), ident, procs)
            removed.append((path, size))
            log("DELETED %s (owner %s, %s)" % (q(path), owner, human(size)))
        except checks.Changed as e:
            skipped.append((path, "changed after the check: %s; not removed" % e))
            log("SKIP %s: changed after the check: %s; not removed" % (q(path), e))
        except OSError as e:
            rc = 3
            log("DELETE FAILED %s: %s" % (q(path), e.__class__.__name__))
    if removed:
        try:
            st = load_state(state_p)
            for p, _s in removed:
                st["paths"].pop(p, None)
            save_state(state_p, st)
        except StateUnreadable as e:
            log("STATE UNREADABLE: %s; removed paths not forgotten (forgotten on a later run)" % e)

    try:
        st = load_state(state_p)
    except StateUnreadable:
        pass   # report from this run's own view
    with open(report_p, "w", encoding="utf-8", errors="backslashreplace") as f:
        f.write("# aside-retention %s (delete %s)\n\n" % (stamp, "ON" if a.delete else "OFF: WOULD DELETE only"))
        for n in root_notes:
            f.write("NOTE: %s\n\n" % n)
        f.write("## Listed (older than %d days)\n" % DAYS)
        for p, o, age, s in listed:
            rec = st["paths"].get(p, {})
            f.write("- %s | owner %s | %dd | %s | asked %s | claim %s\n"
                    % (q(p), o, age, human(s), rec.get("asked_at", "-"), rec.get("claim", "-")))
        if not listed:
            f.write("none\n")
        f.write("\n## Due (asked %dh+ ago, unclaimed)\n" % GRACE_H)
        f.write("".join("- %s | owner %s | %s\n" % (q(p), o, human(s)) for p, o, s in due) or "none\n")
        f.write("\n## Skipped\n")
        f.write("".join("- %s: %s\n" % (q(p), r) for p, r in skipped) or "none\n")
        if removed:
            f.write("\n## Deleted\n" + "".join("- %s (%s)\n" % (q(p), human(s)) for p, s in removed))
    print("%s aside-retention: %d listed, %d asked now, %d due, %d deleted, report %s"
          % (stamp, len(listed), sum(len(v) for v in asked_now.values()), len(due), len(removed), report_p))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
