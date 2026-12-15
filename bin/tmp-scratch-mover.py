#!/usr/bin/env python3
"""Move dead Claude Code session scratch out of /tmp, into an archive; never delete any.

WHY. Claude Code keeps every session's scratchpad and task output under /tmp/claude-<uid>/<project>/<session>/ and
nothing removes it when the session ends. When /tmp is a tmpfs, and more so one with a per-user quota, the scratch of
sessions that ended days ago fills it until writes fail (EDQUOT or ENOSPC) for every role on the host, while the root
filesystem still has room. bin/disk-tmp-watchdog.sh reports the band; this script says what can go, or moves it.

SETTINGS. config/tmp-scratch.conf (deployment copy first; see bin/lib/tmp_scratch_conf.py): TMP_SCRATCH_ROOT (default
/tmp/claude-<uid>, the uid from id -u), TMP_ARCHIVE_DIR (default ~/.local/state/claude-orchestrator/tmp-archive),
TMP_MOVER_PROJECTS_DIR and TMP_MOVER_SESSIONS_DIR (default ~/.claude/projects and ~/.claude/sessions), TMP_MOVER_NOTES,
TMP_MOVER_APPLY (0), TMP_MOVER_MIN_AGE_H (24), TMP_MOVER_MAX_ARCHIVE_PCT (84), TMP_SCRATCH_UNREADABLE_OK. The options
below override them.

The run is refused (rc 2) when the root and the archive are on one file system: a move would free nothing there, and
only take the scratch away from where its owner looks for it. It is refused too when one contains the other, or the
archive is or contains the home directory, this clone or the run dir.

WHAT. Two layouts are handled, each exactly two levels under the root, neither level a symlink:
  <root>/<project>/<session>/   a session's scratch; <project> has a directory of that name under <projects>;
  <root>/s/<id>/                a per-session scratchpad, where <id> is NOT the session id but scratch_id(session id) =
                                the first 16 hex digits of sha256(session id), as an integer, modulo 10**12,
                                zero-padded to 12 digits (handled when <projects>/s does not exist). Its session is the
                                one transcript that maps to <id>; none or several = unknown owner: skip.
A directory moves to the same two names under <archive>/<YYYY-MM-DD>/ only when ALL of these hold, in both layouts.
What cannot be read or asked is a skip, never a pass:
  1. the session's transcript <projects>/<project>/<session>.jsonl exists and is older than --min-age-h hours;
  2. no Claude Code session record (<sessions>/<pid>.json) names <session>, except one written in this pid namespace
     for a pid that no process has any more. When <sessions> cannot be listed, a record cannot be read, or all of them
     come from another pid namespace than this process, the whole run is refused (rc 2);
  3. no process of this uid (other than this one) names <session> or <id> in its cmdline, its cwd, its environ, or an
     open fd, also through a symlink (environ is what catches a process whose notification sink or log variable
     points into the scratchpad, for example an orphaned throwaway tmux server that can still page);
  4. every process of this uid could be read for check 3, but for those named in TMP_SCRATCH_UNREADABLE_OK (the login
     and key daemons whose cwd, files and environment the kernel hides from their own user on every host);
  5. nothing is mounted in it, and no mount elsewhere shows a part of it (mv would delete the mounted files, or the
     files that the other mount shows). The mount tables read are this process's own and those of this uid's
     processes in other mount namespaces;
  6. no live session's transcript names it in an entry newer than --min-age-h (a session continued after /clear works
     in an older session's scratchpad and names nothing of it in /proc). A session directory is named by its session
     id, a scratchpad by s/<id>. This script's own output lines in a transcript do not count;
  7. no *.md file in a notes directory (--notes) names it, whatever its age;
  8. no docker container (running or not) bind-mounts a path under it: a container runs as another uid, so neither
     the /proc scan nor lsof sees it. No docker client and no docker socket on the host means no containers;
  9. nothing in it changed (the larger of mtime and ctime of any entry, the dir itself included) in the last
     --min-age-h hours: tar, cp -p, rsync -a and touch -d write files with an old mtime, but ctime cannot be set back;
 10. `lsof +D` lists nothing under it (it sees only this uid's processes, like the scan above).
LIMITS. Processes of other users, a container that mounts a directory above the scratch, and container engines other
than docker are not seen.

Each check runs again immediately before the move and once more after the rename described below, the mounts last.
A mode-000 directory inside is set u+rwx first (a cross-filesystem mv can neither copy nor remove it otherwise); if
the session is then skipped, the old modes are put back.

NEVER DELETES SCRATCH. The one thing it removes is its own incomplete copy, see below. Before anything is copied: every
entry must be owned by this uid and readable (so the copy cannot fail part-way), and the archive filesystem must stay
below --max-archive-pct. Then the session is renamed on its own filesystem to <project>/.tsm-moving.<session>, so
nothing can create a file under its path during the copy, the holders are checked again on that name, and `mv -T --
<quarantine> <dst>` copies it (GNU mv clears the source only after the whole copy succeeded). Every rename refuses to
replace an existing directory (renameat2 RENAME_NOREPLACE). Both paths are built from the literal listed names; the
source is checked by realpath to sit directly under the root, the destination parent to be a real archive dir, the
destination not to exist. The attempt is written to <archive>/.tmp-scratch-mover.failed before the copy starts (no
record, no copy) and closed by a line "done" after it. A failed or interrupted move is put back under its own name and
never retried by itself: the record stands. When mv fails, for example on a disk that fills, the incomplete copy is
removed, so that it does not keep the disk full, provided every entry of the source still has the inode, size, mode and
mtime it had before and the copy holds no name that the source lacks; otherwise both stay for the owner. So does the
copy of a killed run.

An archived directory gets one file more, .tmp-scratch-mover, with the time and the place it came from; the retention
touches nothing in the archive without it. Pruning the archive is bin/aside-retention.py's job, not this one's.

LOG. One line per move and per skip (with the referencing pid and what it matched) to --log and to stdout.

Default is a dry run (WOULD MOVE / SKIP). --apply moves. --auto, for a caller that nobody watches, moves only when the
setting TMP_MOVER_APPLY is 1. A dry run with --tell <name> that finds something to move says so to that role in one bus
message (bin/bus-send.py). A second --apply run on the same root exits 0 at once (flock
on <root>/.tmp-scratch-mover.lock); a dry run takes no lock and writes nothing under the root.
Callers: bin/disk-tmp-watchdog.sh on a WARN/FREEZE entry caused by /tmp (--auto --tell orchestrator), and cron if the
deployment wires it (README, "/tmp scratch and archive retention").

Usage: tmp-scratch-mover.py [--apply | --auto] [--tell NAME] [--root DIR] [--projects DIR] [--sessions DIR]
                            [--archive DIR] [--notes DIR]... [--log FILE] [--min-age-h N] [--max-archive-pct P]
Exit: 0 ok (moves and skips alike) | 2 bad arguments or settings, unusable root, archive or session records; nothing
      moved | 3 a move failed (the rest still ran).
"""
import argparse
import json
import datetime
import fcntl
import functools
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


def default_root(settings):
    """The production root: TMP_SCRATCH_ROOT, else /tmp/claude-<uid> for this process's uid (what id -u prints)."""
    return settings["TMP_SCRATCH_ROOT"] or "/tmp/claude-%d" % os.getuid()


def now_z():
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


class Log:
    def __init__(self, path):
        self.path = path

    def __call__(self, line):
        # A file name that is not UTF-8 reaches Python as lone surrogates, and printing one raised
        # UnicodeEncodeError, which ended the run. Every line is made printable first (bytes shown as \\udcXX).
        line = f"{now_z()} {line}".encode("utf-8", "backslashreplace").decode("utf-8")
        print(line, flush=True)
        if self.path:
            try:
                with open(self.path, "a", encoding="utf-8") as f:
                    f.write(line + "\n")
            except OSError as e:
                print(f"{now_z()} WARN cannot write log {self.path!r}: {e}", file=sys.stderr, flush=True)


def live_sessions(sessions_dir):
    """({sessionId: why it counts as live}, problem) from Claude Code's <sessions>/<pid>.json records.

    An idle live session (stopped at a usage limit, no background task) may name its id nowhere in /proc; this record
    is Claude Code's own pid->session map. Its pid means something only in the pid namespace that it was written in,
    which pidDomain names ("linux:<machine id>:pid:[<inode>]"): a session is dead only when its record is from this
    namespace and no process here has the pid. One from another namespace or host, or one that does not say, keeps its
    session. problem (no answer is safe then, so the caller moves nothing): the directory cannot be listed, a record
    cannot be read, or every record that names a namespace names another one, so that this process is the odd one
    out and sees none of the processes the records are about."""
    try:
        with open("/etc/machine-id", encoding="ascii", errors="replace") as f:
            machine = ":%s:" % f.read().strip()
    except OSError:
        machine = ""
    here = ":" + os.readlink("/proc/self/ns/pid")
    owners, ours, others = {}, 0, 0
    try:
        names = os.listdir(sessions_dir)
    except OSError as e:
        return owners, f"the session records cannot be listed ({sessions_dir}: {e.strerror})"
    for n in names:
        if not n.endswith(".json") or not n[:-5].isdigit():
            continue
        pid, path, rec = int(n[:-5]), os.path.join(sessions_dir, n), None
        for wait in (0.05, 0.2, 0):   # a record being rewritten is read again
            try:
                with open(path, encoding="utf-8") as f:
                    rec = json.load(f)
                break
            except FileNotFoundError:   # the session ended just now
                rec = {}
                break
            except (OSError, ValueError):
                time.sleep(wait)
        if rec == {}:
            continue
        sid, domain = (rec.get("sessionId"), rec.get("pidDomain")) if isinstance(rec, dict) else (None, None)
        if not isinstance(sid, str) or not sid:
            return owners, f"unreadable session record {path}"
        same = isinstance(domain, str) and domain.endswith(here) and machine in domain
        ours, others = ours + same, others + (bool(domain) and not same)
        if os.path.exists(f"/proc/{pid}") and (same or not domain):
            owners[sid] = f"live Claude session pid {pid} ({path})"
        elif not same:
            owners[sid] = f"its session may be live: {path} is " + (
                "from another pid namespace or host" if domain else "from no named pid namespace")
    if others and not ours:
        return owners, f"every session record in {sessions_dir} is from another pid namespace or host than this process"
    return owners, None


def closed_dirs(top):
    """Directories under top (top included) without u+rwx, as (path, mode). Walks with lstat, never follows links."""
    found = []
    stack = [top]
    while stack:
        d = stack.pop()
        try:
            st = os.lstat(d)
        except OSError:
            continue
        if not stat.S_ISDIR(st.st_mode):
            continue
        mode = stat.S_IMODE(st.st_mode)
        if mode & stat.S_IRWXU != stat.S_IRWXU:
            found.append((d, mode))
            try:
                os.chmod(d, mode | stat.S_IRWXU)
            except OSError:
                continue
        try:
            for e in os.scandir(d):
                if e.is_dir(follow_symlinks=False):
                    stack.append(e.path)
        except OSError:
            pass
    return found


def restore_modes(changed):
    for d, mode in reversed(changed):
        try:
            os.chmod(d, mode)
        except OSError:
            pass


QUARANTINE = ".tsm-moving."
_AT_FDCWD = -100
_RENAME_NOREPLACE = 1
_libc = None


def rename_noreplace(src, dst):
    """rename(2) that FAILS (EEXIST) when dst exists, instead of replacing an empty directory there.

    os.rename silently replaces an EMPTY directory at dst. A session resumed while its dir sat in
    quarantine re-creates <id>/ and works in it; the put-back then replaced that live directory and the process's
    cwd read "(deleted)". renameat2(RENAME_NOREPLACE) (glibc 2.28+, tmpfs and ext4 support it) makes every rename
    here refuse instead. No fallback to a plain rename: if it is unavailable, the rename is refused."""
    global _libc
    import ctypes
    if _libc is None:
        lib = ctypes.CDLL(None, use_errno=True)
        fn = getattr(lib, "renameat2", None)
        if fn is None:  # stays None, so every call refuses the same way
            raise OSError(38, "renameat2 unavailable; refusing a rename that could replace a directory")
        fn.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint]
        _libc = lib
    if _libc.renameat2(_AT_FDCWD, os.fsencode(src), _AT_FDCWD, os.fsencode(dst), _RENAME_NOREPLACE) != 0:
        e = ctypes.get_errno()
        raise OSError(e, os.strerror(e), src)


def not_copyable(top, uid):
    """First entry that would make the cross-filesystem copy fail part-way, as 'path (why)', or None.

    Checked BEFORE anything is copied (an unreadable file made mv fail after a partial copy, and the next day's run
    copied again): every entry is owned by this uid, every directory is u+rwx (closed_dirs ran first), every
    regular file is readable. os.walk skips a directory it cannot list (deeper than PATH_MAX, for
    one) without a word, so the copy check missed it; such a directory now stops the move."""
    walk_err = []
    for dp, dns, fns in os.walk(top, onerror=walk_err.append):
        if walk_err:
            e = walk_err[0]
            return f"{e.filename} (cannot be listed: {e.strerror})"
        for n in [""] + dns + fns:
            path = os.path.join(dp, n) if n else dp
            try:
                st = os.lstat(path)
            except OSError as e:
                return f"{path} ({e.strerror})"
            if st.st_uid != uid:
                return f"{path} (owned by uid {st.st_uid})"
            if stat.S_ISDIR(st.st_mode) and stat.S_IMODE(st.st_mode) & stat.S_IRWXU != stat.S_IRWXU:
                return f"{path} (directory not u+rwx)"
            if stat.S_ISREG(st.st_mode) and not os.access(path, os.R_OK, follow_symlinks=False):
                return f"{path} (unreadable)"
    if walk_err:
        e = walk_err[0]
        return f"{e.filename} (cannot be listed: {e.strerror})"
    return None


def has_content(top):
    """True when anything but directories lives under top (a session dir holding only directories is not moved)."""
    def _raise(e):
        raise e
    for _dp, _dns, fns in os.walk(top, onerror=_raise):
        if fns:
            return True
    return False


def fs_used_pct_after(path, extra_bytes):
    """df-style used% of the filesystem holding path once extra_bytes more are written."""
    v = os.statvfs(path)
    used = (v.f_blocks - v.f_bfree) * v.f_frsize + extra_bytes
    avail = v.f_bavail * v.f_frsize - extra_bytes
    return 100.0 * used / max(1, used + avail)


def read_failed(path):
    out = {}
    try:
        with open(path, encoding="utf-8", errors="surrogateescape") as f:
            for line in f:
                parts = line.rstrip("\n").split("\t")
                if len(parts) >= 4 and parts[3] == "done":
                    out.pop((parts[0], parts[1]), None)
                elif len(parts) >= 3:
                    out[(parts[0], parts[1])] = parts[2]
    except OSError:
        pass
    return out


def tree_state(top):
    """{relative path: mode, size, mtime, inode and link target} of top and everything in it. Raises OSError."""
    def stop(e):
        raise e
    out = {}
    for dp, dns, fns in os.walk(top, onerror=stop):
        for p in ([dp] if dp == top else []) + [os.path.join(dp, n) for n in dns + fns]:
            st = os.lstat(p)
            out[os.path.relpath(p, top)] = (st.st_mode, st.st_size, st.st_mtime_ns, st.st_ino,
                                            os.readlink(p) if stat.S_ISLNK(st.st_mode) else None)
    return out


def drop_partial(dst, archive, src, before, uid):
    """Remove what a failed mv of src left at dst; returns what to log. dst did not exist when mv started. `before` is
    the tree_state of src from then, None when it could not be read."""
    if not os.path.lexists(dst):
        return "nothing was copied"
    kept = f"copy kept at {dst!r}: "
    try:
        if before is None or tree_state(src) != before:
            return kept + "the source is not, or may not be, what it was before"
        if os.lstat(dst).st_uid != uid or not set(tree_state(dst)) <= set(before):
            return kept + "it holds something that is not from the source"
        ident = checks.ident_tuple(dst)
        if ident is None:
            return kept + "its file system records no creation time to know it by"
        checks.remove_entry(dst, archive, ident)
    except (OSError, checks.Changed) as e:
        return kept + f"it cannot be checked or removed ({e})"
    return "its incomplete copy was removed"


def size_bytes(top):
    total = 0
    for dp, dns, fns in os.walk(top):
        for n in fns + dns:
            try:
                total += os.lstat(os.path.join(dp, n)).st_blocks * 512
            except OSError:
                pass
    return total


def human(n):
    for unit in ("B", "K", "M", "G"):
        if n < 1024 or unit == "G":
            return f"{n:.0f}{unit}" if unit == "B" else f"{n:.1f}{unit}"
        n /= 1024.0


SCRATCH = "s"


def scratch_id(session):
    """Claude Code's scratchpad dir name for a session id (see WHAT in the module doc)."""
    import hashlib
    return "%012d" % (int(hashlib.sha256(session.encode("utf-8", "surrogateescape")).hexdigest()[:16], 16) % 10**12)


def scratch_owners(projects):
    """{scratch id: (project, session)} for every transcript; an id two transcripts map to is listed as None."""
    out = {}
    try:
        plist = os.listdir(projects)
    except OSError:
        return out
    for project in plist:
        try:
            names = os.listdir(os.path.join(projects, project))
        except OSError:
            continue
        for n in names:
            if not n.endswith(".jsonl") or len(n) <= 6:
                continue
            session = n[:-6]
            sid = scratch_id(session)
            out[sid] = None if sid in out and out[sid] != (project, session) else (project, session)
    return out


def newest_write_age_h(top, mtime_only=(), closed=False):
    """Hours since the newest change of any entry under top (top included): max(mtime, ctime), walked with lstat,
    links not followed; None when any part cannot be read (an unread subtree is never taken as old). closed=True passes
    over what a directory's mode hides: for the first look only, since the check runs again once closed_dirs opened it.

    tar, cp -p, rsync -a, curl -R and touch -d write files with an OLD mtime, so mtime alone called a
    tree written one second ago 120 h old; ctime cannot be set back. Paths in mtime_only count by mtime alone: the
    directories this run itself opened u+rwx (chmod sets ctime) and the dir it renamed into quarantine."""
    skip_c = {os.path.normpath(p) for p in mtime_only}

    def stamp(path):
        st = os.lstat(path)
        return st.st_mtime if os.path.normpath(path) in skip_c else max(st.st_mtime, st.st_ctime)

    def _raise(e):
        if not (closed and isinstance(e, PermissionError)):
            raise e
    try:
        newest = stamp(top)
        for dp, dns, fns in os.walk(top, onerror=_raise):
            for n in dns + fns:
                try:
                    newest = max(newest, stamp(os.path.join(dp, n)))
                except OSError as e:
                    _raise(e)
    except OSError:
        return None
    return (time.time() - newest) / 3600.0


_TS = re.compile(rb'"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)')
# Any mention counts, with or without the root, followed by anything but a digit ("ls .../s/<id>",
# "cd s/<id>; ls", a JSON quote or \\n). A wider match only adds skips.
_SCRATCH_REF = re.compile(rb"(?<![A-Za-z0-9_])s/(\d{12})(?![0-9])")
_SESSION_ID = re.compile(rb"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}")
# This script's own lines, as a transcript holds them after a session ran it: they name every directory, and would
# keep each one for --min-age-h after any dry run in a session.
_OWN_LINE = re.compile(rb"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ (?:SKIP|WOULD MOVE|WOULD RECOVER|MOVED|RECOVERED|FAIL) .*?(?:\\n|\"|$)")


@functools.lru_cache(maxsize=1)
def _odd_names(wanted):
    return [n for n in wanted if not _SESSION_ID.fullmatch(os.fsencode(n)) and not re.fullmatch(r"\d{12}", n)]


def names_in(data, wanted):
    """Those of the directory names in `wanted` (a frozenset) that a piece of a transcript or a note names: an <id> as
    s/<id>, a session by its id alone, any other name as it is or JSON-escaped."""
    found = {i.decode() for i in _SCRATCH_REF.findall(data)} | {i.decode() for i in _SESSION_ID.findall(data)}
    return (found & wanted) | {n for n in _odd_names(wanted)
                               if os.fsencode(n) in data or json.dumps(n)[1:-1].encode() in data}


def live_named(owners, projects, min_age_h, wanted, seen):
    """Directories of `wanted` that a LIVE session's transcript names in an entry newer than min_age_h (names_in); None
    when a live session's transcript cannot be read.

    After /clear (or in a successor session) a live process works on, and its transcript names, an OLDER
    session's s/<id>/; nothing in /proc carries that id. Only recent entries count, so an id quoted once in a report
    stops blocking a day later; an entry is as new as the newest timestamp in it, and one without a readable timestamp
    counts as recent. seen (kept by the caller for one run) holds how far each transcript was read and the names found
    so far: it is asked again before every move, and only what was appended since is read then."""
    paths = []
    try:
        plist = os.listdir(projects)
    except OSError:
        return None
    for sid in owners:
        for project in plist:
            t = os.path.join(projects, project, sid + ".jsonl")
            if os.path.isfile(t):
                paths.append(t)
    cutoff = datetime.datetime.fromtimestamp(time.time() - min_age_h * 3600.0, datetime.timezone.utc)
    cutoff = cutoff.strftime("%Y-%m-%dT%H:%M:%S").encode()
    names = seen.setdefault("names", set())
    for t in paths:
        try:
            with open(t, "rb") as f:
                st = os.fstat(f.fileno())
                ino, at = seen.get(t, (None, 0))
                if ino != st.st_ino or at > st.st_size:
                    at = 0
                f.seek(at)
                for line in f:
                    stamps = _TS.findall(line)
                    if not stamps or max(stamps) >= cutoff:
                        names |= names_in(_OWN_LINE.sub(b"", line), wanted)
                    if line.endswith(b"\n"):   # a line still being written is read again
                        at += len(line)
                seen[t] = (st.st_ino, at)
        except OSError:
            return None
    return names


def notes_named(dirs, wanted):
    """Directories of `wanted` named (names_in) anywhere in <dir>/*.md for every dir in dirs; None when the list is
    empty or any dir cannot be read.

    A brief or ledger entry of a paused or open unit can point into a scratch dir that a later session will read; such
    a dir stays in /tmp while any note names it, whatever its age."""
    if not dirs:
        return None
    named = set()
    try:
        for d in dirs:
            for n in sorted(os.listdir(d)):
                path = os.path.join(d, n)
                if n.endswith(".md") and os.path.isfile(path):
                    with open(path, "rb") as f:
                        named |= names_in(f.read(), wanted)
    except OSError:
        return None
    return named


def transcript_age_h(projects, project, session):
    t = os.path.join(projects, project, session + ".jsonl")
    try:
        return (time.time() - os.stat(t).st_mtime) / 3600.0
    except OSError:
        return None


def notes_default(settings):
    """TMP_MOVER_NOTES split at ':', else the clone's tasks/ and, when set, $TEAM_DIR and its handoff/ if there is one."""
    if settings["TMP_MOVER_NOTES"]:
        return [d for d in settings["TMP_MOVER_NOTES"].split(":") if d]
    dirs = [os.path.join(REPO, "tasks")]
    team = os.environ.get("TEAM_DIR")
    if team:
        dirs.append(team)
        if os.path.lexists(os.path.join(team, "handoff")):
            dirs.append(os.path.join(team, "handoff"))
    return dirs


def tell(to, text):
    """One bus message; None, or why it was not delivered (a timeout: perhaps not)."""
    bus = os.environ.get("TSM_BUS_SEND") or os.path.join(HERE, "bus-send.py")
    try:
        r = subprocess.run([sys.executable, bus, "--name", "tmp-scratch-mover", "--to", to, "--text", text], timeout=30,
                           env=dict(os.environ, BUS_SEND_RETRY_S="0"), stdin=subprocess.DEVNULL, capture_output=True)
    except (OSError, subprocess.TimeoutExpired) as e:
        return e.__class__.__name__
    err = r.stderr.decode("utf-8", "replace").strip().splitlines()
    return None if r.returncode == 0 else f"rc {r.returncode}" + (f": {err[-1]}" if err else "")


def main(argv):
    settings = conf.load(REPO)
    bad = conf.problem(settings)
    if bad:
        print(f"tmp-scratch-mover: {bad}; refused, nothing done", file=sys.stderr)
        return 2
    home_claude = os.path.join(os.path.expanduser("~"), ".claude")
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], allow_abbrev=False)
    ap.add_argument("--apply", action="store_true", help="move (default: dry run)")
    ap.add_argument("--auto", action="store_true", help="move if TMP_MOVER_APPLY is 1, else a dry run")
    ap.add_argument("--tell", default="", metavar="NAME", help="bus name that a dry run with something to move tells")
    ap.add_argument("--root", default=None, help="default TMP_SCRATCH_ROOT, else /tmp/claude-<uid>")
    ap.add_argument("--projects", default=settings["TMP_MOVER_PROJECTS_DIR"] or os.path.join(home_claude, "projects"))
    ap.add_argument("--archive", default=None, help="default TMP_ARCHIVE_DIR, else ~/.local/state/claude-orchestrator/tmp-archive")
    ap.add_argument("--sessions", default=settings["TMP_MOVER_SESSIONS_DIR"] or os.path.join(home_claude, "sessions"),
                    help="Claude Code <pid>.json session records")
    ap.add_argument("--log", default=None, help="default <archive>/tmp-scratch-mover.log")
    ap.add_argument("--notes", action="append", default=None,
                    help="a directory whose *.md files may name a session or an s/<id>, which is then never moved "
                         "(repeatable; default TMP_MOVER_NOTES, else the clone's tasks/, $TEAM_DIR and "
                         "$TEAM_DIR/handoff; an unreadable one: nothing moves)")
    ap.add_argument("--min-age-h", type=float, default=float(conf.number(settings, "TMP_MOVER_MIN_AGE_H")))
    ap.add_argument("--max-archive-pct", type=float,
                    default=conf.number(settings, "TMP_MOVER_MAX_ARCHIVE_PCT"),
                    help="skip a move that would take the archive filesystem to this df used%%")
    ap.add_argument("--uid", type=int, default=os.getuid(), help=argparse.SUPPRESS)
    a = ap.parse_args(argv)
    a.apply = a.apply or (a.auto and conf.number(settings, "TMP_MOVER_APPLY") == 1)
    if a.notes is None:
        a.notes = notes_default(settings)
    prod_root = default_root(settings)
    if a.root is None:
        a.root = prod_root
    # A test fixture cannot set ctime back, so a test root (and only a test root) may use an age in seconds.
    test_root = os.environ.get("TSM_TEST_ROOT") == "1" and a.root != prod_root
    if not a.min_age_h >= 1 and not (test_root and a.min_age_h > 0):   # "not >=": nan compares false and is refused
        print("tmp-scratch-mover: --min-age-h below 1 refused", file=sys.stderr)
        return 2
    if not 0 <= a.max_archive_pct <= 100:
        print("tmp-scratch-mover: --max-archive-pct is not a percentage", file=sys.stderr)
        return 2

    # The configured root is the only production target; any other root is a test fixture and must say so.
    if a.root != prod_root and os.environ.get("TSM_TEST_ROOT") != "1":
        print(f"tmp-scratch-mover: --root other than {prod_root} needs TSM_TEST_ROOT=1 (tests only)", file=sys.stderr)
        return 2
    root = os.path.realpath(a.root)
    archive = os.path.realpath(a.archive or conf.archive_dir(settings))
    if not os.path.isdir(root) or os.path.islink(a.root.rstrip("/") or "/"):
        print(f"tmp-scratch-mover: root {a.root!r} is not a real directory", file=sys.stderr)
        return 2
    if conf.holds(root, archive) or conf.holds(archive, root):
        print(f"tmp-scratch-mover: root {root!r} and archive {archive!r} overlap", file=sys.stderr)
        return 2
    holds = conf.misplaced(archive, REPO, os.environ.get("TEAM_DIR"))
    if holds:
        print(f"tmp-scratch-mover: the archive {archive!r} is or holds {holds}; refused", file=sys.stderr)
        return 2
    there = archive   # the archive, or the directory that it will be made in
    while not os.path.isdir(there):
        there = os.path.dirname(there)
    try:
        same = checks.same_fs(root, there)
    except (OSError, ValueError, LookupError) as e:
        print(f"tmp-scratch-mover: cannot tell the file systems of {root!r} and {archive!r} apart ({e}); refused", file=sys.stderr)
        return 2
    if same:
        print(f"tmp-scratch-mover: root {root!r} and archive {archive!r} are on one file system, so a move frees nothing; "
              "refused (set TMP_ARCHIVE_DIR to a directory on another one)", file=sys.stderr)
        return 2
    try:
        os.makedirs(archive, exist_ok=True)
    except OSError as e:
        print(f"tmp-scratch-mover: cannot create archive {archive!r}: {e}", file=sys.stderr)
        return 2
    log = Log(a.log if a.log is not None else os.path.join(archive, "tmp-scratch-mover.log"))

    # The lock lives under the ROOT, so two runs on the same root exclude each other whatever
    # --archive each was given (one run's recovery must never rename back a quarantine the other is copying).
    # A dry run changes nothing, so it takes no lock and creates no file under the root.
    lockf = None
    if a.apply:
        try:
            lockf = open(os.path.join(root, ".tmp-scratch-mover.lock"), "a")
        except OSError as e:
            print(f"tmp-scratch-mover: cannot open the lock under {root!r}: {e.strerror}", file=sys.stderr)
            return 2
        try:
            fcntl.flock(lockf, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            print(f"{now_z()} tmp-scratch-mover: another run holds the lock; exiting", flush=True)
            return 0
    if lockf is not None:
        os.set_inheritable(lockf.fileno(), False)

    mode = "apply" if a.apply else "dry-run"
    day = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
    fine = settings["TMP_SCRATCH_UNREADABLE_OK"].split(",")
    procs = checks.scan_processes(a.uid, os.getpid(), fine)
    unreadable = [(p["pid"], p["comm"], p["missing"]) for p in procs if p["missing"]]
    owners, problem = live_sessions(a.sessions)
    if problem:
        log(f"start {mode}: REFUSED, {problem}: any session may be live; nothing moved")
        return 2
    log(f"start {mode} root={root} archive={archive}/{day} min-age={a.min_age_h:g}h procs={len(procs)}"
        f" live-sessions={len(owners)}"
        + (" unreadable=" + ";".join(f"{p}:{c}:{'/'.join(m)}" for p, c, m in unreadable) if unreadable else ""))
    not_projects = []
    failed_path = os.path.join(archive, ".tmp-scratch-mover.failed")
    failed_before = read_failed(failed_path)

    def mark_failed(project, session, why):
        """One line in the failed list, on the disk when this returns True. "done" takes the session off it again."""
        failed_before[(project, session)] = day
        if why == "done":
            del failed_before[(project, session)]
        try:
            with open(failed_path, "a", encoding="utf-8", errors="surrogateescape") as f:
                f.write(f"{project}\t{session}\t{day}\t{why}\n")
                f.flush()
                os.fsync(f.fileno())
        except OSError as e:
            log(f"WARN cannot record {why!r} for {project + '/' + session!r} in {failed_path!r}: {e.strerror}")
            return False
        return True

    moved = skipped = failed = 0
    moved_bytes = 0
    sowners = scratch_owners(a.projects)
    # Every directory this run may judge. One that appears later was just written, and is refused by name below.
    wanted = frozenset(n for _dp, _dns, _f in [next(os.walk(e.path), ("", [], [])) for e in os.scandir(root)
                                               if e.is_dir(follow_symlinks=False)] for n in _dns)
    state, seen = {}, {}   # what transcripts, notes and docker say: read on first need and again in each pre-move check

    def refresh_state():
        state["named"] = live_named(owners, a.projects, a.min_age_h, wanted, seen)
        state["notes"] = notes_named(a.notes, wanted)
        state["docker"] = checks.docker_mount_sources()

    for project in sorted(os.listdir(root)):
        pdir = os.path.join(root, project)
        if os.path.islink(pdir) or not os.path.isdir(pdir):
            continue
        # <root>/s/<id>/: the per-session scratchpad layout (WHAT in the module doc).
        scratch = project == SCRATCH and not os.path.isdir(os.path.join(a.projects, project))

        def needles(name):
            """Strings whose presence in a process means it may use this dir: the dir name, and for a scratchpad
            also its owner's session id."""
            own = sowners.get(name) if scratch else None
            return [name] + ([own[1]] if own else [])

        def owner_tag(name):
            own = sowners.get(name) if scratch else None
            return f" (owner {own[0]}/{own[1]})" if own else ""

        def refs(procs_now, name):
            for n in needles(name):
                hits = checks.referencing(procs_now, n)
                if hits:
                    return hits
            return []
        if not scratch and not os.path.isdir(os.path.join(a.projects, project)):
            not_projects.append(project)  # a role's own temp dir, not a Claude project: out of scope
            continue
        try:
            sessions = sorted(os.listdir(pdir))
        except OSError as e:
            log(f"SKIP project {project!r}: cannot list ({e.strerror})")
            continue
        # A move interrupted mid-copy (killed, host down) leaves <project>/.tsm-moving.<session>: put it back under its
        # own name (same filesystem, a rename), never retry it automatically; the partial archive copy is kept.
        for q in [n for n in sessions if n.startswith(QUARANTINE)]:
            try:
                orig = q[len(QUARANTINE):]
                qp = os.path.join(pdir, q)
                if not orig or os.path.lexists(os.path.join(pdir, orig)) or os.path.islink(qp):
                    # This is the old content stranded under a hidden name; it is a failure, not a note.
                    log(f"FAIL {project}/{q!r}: an interrupted or refused move left this behind and it cannot be put "
                        f"back ({orig!r} exists again); owner must look (merge or archive by hand)")
                    failed += 1
                    continue
                hits = checks.referencing(procs, q) or refs(procs, orig)
                holder = checks.lsof_holders(qp) if not hits else None
                if hits or holder:
                    # A mover killed with SIGKILL can leave its mv child running: never pull the tree
                    # out from under a copy that is still going.
                    log(f"SKIP recovery of {project}/{q!r}: " + (holder or "referenced by " + ", ".join(
                        f"pid {p} ({c}, {f})" for p, c, f in hits[:5])))
                    failed += 1
                    continue
                if a.apply:
                    try:
                        rename_noreplace(qp, os.path.join(pdir, orig))
                    except OSError as e:
                        log(f"FAIL {project}/{q!r}: cannot put back ({e.strerror}); owner must look")
                        failed += 1
                        continue
                    mark_failed(project, orig, "interrupted")
                    log(f"RECOVERED {project}/{orig!r}: an interrupted move was put back; not retried "
                        f"(partial copy, if any, under {archive}/<date>/{project}/{orig})")
                else:
                    log(f"WOULD RECOVER {project}/{orig!r} (an interrupted move)")
                failed += 1
            except Exception as e:  # one bad entry never stops the rest
                log(f"FAIL {project + '/' + q!r}: {e.__class__.__name__}: {e}; the run goes on")
                failed += 1
        for session in [n for n in sessions if not n.startswith(QUARANTINE)]:
            try:
                src = os.path.join(pdir, session)
                label = f"{project}/{session}"
                if os.path.islink(src) or not os.path.isdir(src):
                    continue
                if os.path.realpath(src) != os.path.join(root, project, session):
                    log(f"SKIP {label!r}: realpath is not directly under the root")
                    skipped += 1
                    continue

                def why_not(procs_now, path=src, mtime_only=(), first=False):
                    if scratch:
                        own = sowners.get(session)
                        if own is None:
                            return ("unknown owner: several transcripts map to this id" if session in sowners
                                    else f"unknown owner: no transcript in {a.projects} maps to this id")
                        oproject, osession = own
                        tag = f" (owner {oproject}/{osession})"
                    else:
                        oproject, osession, tag = project, session, ""
                    age = transcript_age_h(a.projects, oproject, osession)
                    if age is None:
                        return "no transcript" + tag
                    if age < a.min_age_h:
                        return f"transcript {age:.1f}h old" + tag
                    if osession in owners:
                        return owners[osession] + tag
                    hits = refs(procs_now, session)
                    if hits:
                        return "referenced by " + ", ".join(f"pid {p} ({c}, {f})" for p, c, f in hits[:5]) + tag
                    mounted = checks.mount_reason(path, procs_now)
                    if mounted:
                        return mounted + tag
                    blind = checks.blind_reason(procs_now, fine)
                    if blind:
                        return blind + tag
                    if "named" not in state:
                        refresh_state()
                    if state["named"] is None:
                        return "a live session's transcript cannot be read" + tag
                    if state["notes"] is None:
                        return f"notes cannot be read ({':'.join(a.notes) or 'no notes directory'})" + tag
                    if session not in wanted:
                        return "it appeared during this run" + tag
                    if session in state["notes"]:
                        return f"a note in {':'.join(a.notes)} names it" + tag
                    if session in state["named"]:
                        return f"a live session's transcript names it in the last {a.min_age_h:g}h" + tag
                    bound = checks.container_reason(path, state["docker"])
                    if bound:
                        return bound + tag
                    w = newest_write_age_h(path, mtime_only, closed=first)
                    if w is None:
                        return "write times cannot be read under it" + tag
                    if w < a.min_age_h:
                        return f"last write under it {w:.1f}h ago" + tag
                    try:
                        if not has_content(path):
                            return "empty (directories only), nothing to move"
                    except OSError:
                        pass  # not listable: not_copyable names it below
                    return None

                reason = why_not(procs, first=True)
                if reason:
                    log(f"SKIP {label!r}: {reason}")
                    skipped += 1
                    continue
                if (project, session) in failed_before:
                    log(f"SKIP {label!r}: an earlier move failed ({failed_before[(project, session)]}, "
                        f"{failed_path}); not retried, owner must look")
                    skipped += 1
                    continue
                dst = os.path.join(archive, day, project, session)
                if os.path.lexists(dst):
                    log(f"SKIP {label!r}: destination exists {dst!r}")
                    skipped += 1
                    continue
                nbytes = size_bytes(src)
                after = fs_used_pct_after(archive, nbytes)
                if after >= a.max_archive_pct:
                    log(f"SKIP {label!r}: the archive filesystem would reach {after:.1f}% "
                        f"(limit {a.max_archive_pct:g}%; prune {archive} or raise --max-archive-pct)")
                    skipped += 1
                    continue
                if not a.apply:
                    nc = not_copyable(src, a.uid)
                    holder = f"cannot be copied whole: {nc} (a mode-000 dir is opened first on --apply)" if (
                        nc and "directory not u+rwx" not in nc) else checks.lsof_holders(src)
                    if holder:
                        log(f"SKIP {label!r}: {holder}")
                        skipped += 1
                        continue
                    log(f"WOULD MOVE {label!r} ({human(nbytes)}) -> {dst!r}" + owner_tag(session))
                    moved += 1
                    moved_bytes += nbytes
                    continue

                changed = closed_dirs(src)
                holder = not_copyable(src, a.uid)
                holder = f"cannot be copied whole: {holder}" if holder else checks.lsof_holders(src)
                if not holder:
                    # Re-check every condition immediately before the move (a session can start in between).
                    procs_now = checks.scan_processes(a.uid, os.getpid(), fine)
                    owners_now, problem = live_sessions(a.sessions)
                    owners.clear()
                    owners.update(owners_now)
                    sowners.clear()
                    sowners.update(scratch_owners(a.projects))
                    refresh_state()
                    # closed_dirs just chmod-ed these dirs, which sets their ctime: they count by mtime only.
                    holder = problem or why_not(procs_now, mtime_only=[d for d, _m in changed])
                if holder:
                    restore_modes(changed)
                    log(f"SKIP {label!r}: {holder}")
                    skipped += 1
                    continue
                if not os.path.isdir(archive):
                    # Removed while this run went on (bin/reset.sh removes a run dir with the archive in it): creating
                    # it again would leave the scratch in a run dir nobody looks at.
                    restore_modes(changed)
                    log(f"FAIL {label!r}: the archive {archive!r} is gone; nothing moved")
                    failed += 1
                    continue
                try:
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                except OSError as e:
                    restore_modes(changed)
                    log(f"FAIL {label!r}: cannot create {os.path.dirname(dst)!r}: {e.strerror}")
                    failed += 1
                    continue
                if os.path.realpath(os.path.dirname(dst)) != os.path.join(archive, day, project) or os.path.lexists(dst):
                    restore_modes(changed)
                    log(f"SKIP {label!r}: destination {dst!r} exists or its parent is not a real archive dir")
                    skipped += 1
                    continue
                # A cross-filesystem mv copies, then clears the source tree, and a file created in the
                # source DURING the copy goes with it. So the session is first renamed, on its own filesystem
                # (atomic), to <project>/.tsm-moving.<session>: from that instant nothing can create a file under the
                # session's path, and the holders are checked once more on the new name before the copy starts.
                qp = os.path.join(pdir, QUARANTINE + session)
                if os.path.lexists(qp):
                    restore_modes(changed)
                    log(f"SKIP {label!r}: {qp!r} already exists")
                    skipped += 1
                    continue
                try:
                    rename_noreplace(src, qp)
                except OSError as e:
                    restore_modes(changed)
                    log(f"FAIL {label!r}: rename to {qp!r}: {e.strerror}")
                    failed += 1
                    continue
                # A session resumed between the re-check and the rename (claude --continue puts no id in argv) shows up
                # only in the session records, the transcript age or the write times: run every check again on the
                # quarantine name. The rename set the ctime of the dir itself, and closed_dirs that of the dirs it
                # opened: those count by mtime only.
                procs_now = checks.scan_processes(a.uid, os.getpid(), fine)
                holder = checks.lsof_holders(qp)
                if not holder:
                    owners_now, problem = live_sessions(a.sessions)
                    owners.clear()
                    owners.update(owners_now)
                    refresh_state()
                    holder = problem or why_not(
                        procs_now, path=qp,
                        mtime_only=[qp] + [qp + d[len(src):] for d, _m in changed if d == src or d.startswith(src + "/")])
                before, recorded = None, False
                if not holder and os.path.lexists(dst):
                    holder = f"destination exists {dst!r}"
                if not holder:
                    try:
                        before = tree_state(qp)
                    except OSError:
                        pass   # then the copy stays if mv fails
                    recorded = mark_failed(project, session, "copying")
                    holder = (checks.mount_reason(qp, procs_now) if recorded
                              else f"the attempt cannot be recorded in {failed_path}")
                if holder:
                    if recorded:
                        mark_failed(project, session, "done")
                    try:
                        rename_noreplace(qp, src)
                        restore_modes(changed)
                        log(f"SKIP {label!r}: {holder} (after the rename; put back)")
                    except OSError as e:
                        mark_failed(project, session, "put-back")
                        log(f"FAIL {label!r}: {holder}, and the put-back failed ({e.strerror}); it is at {qp!r}")
                        failed += 1
                        continue
                    skipped += 1
                    continue
                r = subprocess.run(["mv", "-T", "--", qp, dst], stdin=subprocess.DEVNULL, capture_output=True)
                if r.returncode != 0:
                    err = r.stderr.decode("utf-8", "replace").strip().replace("\n", " | ")[:300]
                    back = "; " + drop_partial(dst, archive, qp, before, a.uid)
                    if os.path.lexists(qp) and not os.path.lexists(src):
                        try:
                            rename_noreplace(qp, src)
                            restore_modes(changed)
                            back += "; source put back"
                        except OSError as e:
                            back += f"; put-back failed ({e.strerror}), source at {qp!r}"
                    mark_failed(project, session, f"mv rc {r.returncode}")
                    log(f"FAIL {label!r}: mv rc {r.returncode}: {err}{back}; not retried (recorded in the failed list)")
                    failed += 1
                    continue
                moved += 1
                moved_bytes += nbytes
                mark_failed(project, session, "done")
                try:
                    checks.mark(dst, f"moved {now_z()} from {src}")
                except OSError as e:
                    log(f"WARN {label!r}: cannot write {checks.MARK} in {dst!r} ({e.strerror}); the retention will never touch it")
                log(f"MOVED {label!r} ({human(nbytes)}) -> {dst!r}" + owner_tag(session)
                    + (f" modes-opened={len(changed)}" if changed else ""))
            except Exception as e:  # one bad entry never stops the rest
                log(f"FAIL {project + '/' + session!r}: {e.__class__.__name__}: {e}; the run goes on")
                failed += 1
    if not_projects:
        log(f"ignored {len(not_projects)} top-level dir(s) with no {a.projects}/<name>: "
            + ", ".join(repr(n) for n in not_projects[:8]) + (" ..." if len(not_projects) > 8 else ""))
    verb = "moved" if a.apply else "would move"
    log(f"end {mode}: {verb} {moved} ({human(moved_bytes)}), skipped {skipped}, failed {failed}")
    if a.tell and moved and not a.apply:
        problem = tell(a.tell, f"status: [tmp-scratch-mover/{os.environ.get('TEAM_RUN_ID', 'legacy')}] {moved} scratch directories of "
                       f"ended sessions ({human(moved_bytes)}) can leave {root}; nothing was moved (TMP_MOVER_APPLY=0). The list: "
                       "python3 -I bin/tmp-scratch-mover.py; to move them to the archive add --apply. TMP_MOVER_APPLY=1 in "
                       "tmp-scratch.conf lets the disk/tmp guard do it.")
        log(f"told {a.tell}" if problem is None else f"WARN could not tell {a.tell}: {problem}")
    return 3 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
