#!/usr/bin/env python3
"""Move dead Claude Code session scratch out of /tmp, into an archive; never delete.

WHY. Claude Code keeps every session's scratchpad and task output under /tmp/claude-<uid>/<project>/<session>/ and
nothing removes it when the session ends. When /tmp is a tmpfs, and more so one with a per-user quota, the scratch of
sessions that ended days ago fills it until writes fail (EDQUOT or ENOSPC) for every role on the host, while the root
filesystem still has room. bin/disk-tmp-watchdog.sh reports the band; this script frees it.

SETTINGS. config/tmp-scratch.conf (deployment copy first; see bin/lib/tmp_scratch_conf.py): TMP_SCRATCH_ROOT (default
/tmp/claude-<uid>, the uid from id -u), TMP_ARCHIVE_DIR (default $TEAM_DIR/tmp-archive), TMP_MOVER_PROJECTS_DIR and
TMP_MOVER_SESSIONS_DIR (default ~/.claude/projects and ~/.claude/sessions), TMP_MOVER_NOTES, TMP_MOVER_MIN_AGE_H (24),
TMP_MOVER_MAX_ARCHIVE_PCT (84). The options below override them.

WHAT. For each directory <root>/<project>/<session>/ (exactly two levels under the root, neither a symlink), move it to
<archive>/<YYYY-MM-DD>/<project>/<session>/ only when ALL of these hold:
  1. the transcript <projects>/<project>/<session>.jsonl exists and is older than --min-age-h hours;
  2. no process of this uid (other than this one) names <session> in its cmdline, its cwd, its environ, or an open fd,
     also through a symlink (environ is what catches a process whose notification sink or log variable points into
     the scratchpad, for example an orphaned throwaway tmux server that can still page);
  3. no live Claude Code session record (<sessions>/<pid>.json of a live pid) names <session>;
  4. `lsof +D <dir>` lists nothing (run as this uid it sees only this uid's processes, like the scan above). An lsof
     that cannot run is a skip, never a pass.
SCRATCHPADS. Claude Code also keeps a per-session scratchpad at <root>/s/<id>/, where <id> is NOT the session id but
scratch_id(session id) = the first 16 hex digits of sha256(session id), as an integer, modulo 10**12, zero-padded to
12 digits. <root>/s is handled when <projects>/s does not exist. An <id> moves only when ALL hold:
  a. exactly one transcript <projects>/<project>/<session>.jsonl maps to <id> (none or several = unknown owner: skip);
  b. that transcript is older than --min-age-h, and <session> has no live Claude Code session record;
  c. no process of this uid names <id> or <session> (as in 2), and lsof +D lists nothing;
  d. no live session's transcript names s/<id> in an entry newer than --min-age-h (a session continued after /clear
     works in an older session's scratchpad and names nothing of it in /proc);
  e. no *.md file in a notes directory (--notes) names s/<id>, whatever its age;
  f. no docker container (running or not) bind-mounts a path under it (a container runs as another uid, so neither
     the /proc scan nor lsof sees it); a docker that cannot be asked stops every s/<id> move;
  g. nothing under <root>/s/<id> changed (the larger of mtime and ctime of any entry, the dir itself included) in the
     last --min-age-h hours: tar, cp -p, rsync -a and touch -d write files with an old mtime, but ctime cannot be set
     back.
The destination is <archive>/<YYYY-MM-DD>/s/<id>/.

Each check runs again immediately before the move. A mode-000 directory inside is set u+rwx first (a cross-filesystem
mv can neither copy nor remove it otherwise); if the session is then skipped, the old modes are put back.

NEVER DELETES. No delete call exists in this file. Before anything is copied: every entry must be owned by this uid
and readable (so the copy cannot fail part-way), and the archive filesystem must stay below --max-archive-pct. Then
the session is renamed on its own filesystem to <project>/.tsm-moving.<session>, so nothing can create a file under
its path during the copy, the holders are checked again on that name, and `mv -T -- <quarantine> <dst>` copies it
(GNU mv clears the source only after the whole copy succeeded). Every rename refuses to replace an existing directory
(renameat2 RENAME_NOREPLACE). Both paths are built from the literal listed names; the source is checked by realpath to
sit directly under the root, the destination parent to be a real archive dir, the destination not to exist. A failed
or interrupted move is put back under its own name, recorded in <archive>/.tmp-scratch-mover.failed and never retried
by itself (the partial copy stays for the owner). Pruning the archive is bin/aside-retention.py's job, not this one's.

LOG. One line per move and per skip (with the referencing pid and what it matched) to --log and to stdout.

Default is a dry run (WOULD MOVE / SKIP). --apply moves. A second --apply run on the same root exits 0 at once (flock
on <root>/.tmp-scratch-mover.lock); a dry run takes no lock and writes nothing under the root.
Callers: bin/disk-tmp-watchdog.sh on each WARN/FREEZE entry caused by /tmp, and cron if the deployment wires it
(README, "/tmp scratch and archive retention").

Usage: tmp-scratch-mover.py [--apply] [--root DIR] [--projects DIR] [--sessions DIR] [--archive DIR] [--notes DIR]...
                            [--log FILE] [--min-age-h N] [--max-archive-pct P]
Exit: 0 ok (moves and skips alike) | 2 bad arguments or unusable root/archive | 3 a move failed (the rest still ran).
"""
import argparse
import json
import datetime
import fcntl
import os
import re
import stat
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)


def _load_conf_module():
    import importlib.util
    spec = importlib.util.spec_from_file_location("tmp_scratch_conf", os.path.join(HERE, "lib", "tmp_scratch_conf.py"))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


conf = _load_conf_module()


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


def _read(path):
    with open(path, "rb") as f:
        return f.read()


def scan_processes(uid, self_pid):
    """Snapshot of every process owned by uid: (pid, comm, cmdline, cwd, environ, fd targets).

    A process that vanishes mid-read is dropped. Unreadable fields are recorded in `unreadable` so the run can say
    which processes it could not see into (systemd --user and sd-pam are not dumpable)."""
    procs, unreadable = [], []
    real = {}   # realpaths already resolved in this scan: processes share most of their environment
    for name in os.listdir("/proc"):
        if not name.isdigit():
            continue
        pid = int(name)
        if pid == self_pid:
            continue
        base = f"/proc/{name}"
        try:
            if os.stat(base).st_uid != uid:
                continue
        except OSError:
            continue
        rec = {"pid": pid, "comm": "", "blobs": []}
        missing = []
        try:
            rec["comm"] = _read(f"{base}/comm").decode("utf-8", "replace").strip()
        except OSError:
            pass
        for field in ("cmdline", "environ"):
            try:
                rec["blobs"].append((field, _read(f"{base}/{field}")))
            except FileNotFoundError:
                rec = None
                break
            except OSError:
                missing.append(field)
        if rec is None:
            continue
        try:
            rec["blobs"].append(("cwd", os.fsencode(os.readlink(f"{base}/cwd"))))
        except FileNotFoundError:
            continue
        except OSError:
            missing.append("cwd")
        try:
            fds = os.listdir(f"{base}/fd")
            targets = []
            for fd in fds:
                try:
                    targets.append(os.fsencode(os.readlink(f"{base}/fd/{fd}")))
                except OSError:
                    pass
            rec["blobs"].append(("fd", b"\0".join(targets)))
        except FileNotFoundError:
            continue
        except OSError:
            missing.append("fd")
        cwd = next((b for f, b in rec["blobs"] if f == "cwd"), None)
        for field in ("cmdline", "environ"):
            blob = next((b for f, b in rec["blobs"] if f == field), None)
            if blob:
                res, capped = resolved_paths(blob, cwd, field, real)
                if res:
                    rec["blobs"].append((field + " via link", res))
                if capped:
                    missing.append(f"{field} links past {_MAX_RESOLVE}")
        if missing:
            unreadable.append((pid, rec["comm"], missing))
        procs.append(rec)
    return procs, unreadable


_BETWEEN_PATHS = re.compile(rb"[\0\s'\"=:;,]+")
_MAX_RESOLVE = 4000


def path_candidates(blob, field):
    """Every string in a cmdline/environ blob that may name a path, in order, without repeats.

    - each whole element (argv only: an environ element is NAME=value) and the text after its first '=' (environ
      values, --opt=value): this is what catches a bare link name ("lnk3") and a name with a space ("my link/x"),
      which the token pattern splits or misses;
    - every path-like token inside (a path in a shell -c string, PATH-style lists split at ':')."""
    seen, out = set(), []

    def add(c):
        if c and c not in seen:
            seen.add(c)
            out.append(c)
    for el in blob.split(b"\0"):
        if not el:
            continue
        if field != "environ":
            add(el)
        if b"=" in el:
            add(el.split(b"=", 1)[1])
    for tok in _BETWEEN_PATHS.split(blob):
        if b"/" in tok:
            add(tok)
    return out


def resolved_paths(blob, cwd, field="cmdline", cache=None):
    """(realpaths, capped): the realpath of every path candidate that differs from it as written, NUL-joined.

    A process whose argv names <link>/out.log, a bare <link>, or a <link name with a space>, <link> a symlink into a
    session's scratchpad, does not contain the session id literally. Absolute
    candidates resolve as they are, relative ones against the process's cwd (an unreadable cwd leaves them out). A
    candidate without '/' is resolved only when it exists in the cwd (a plain word is not a path). Non-strict
    realpath: a missing final file still resolves through the links above it. cache ({path: realpath}) holds the
    answers of one scan; a later scan starts with a new one, so a link changed in between is seen.

    LIMIT: at most _MAX_RESOLVE (4000) candidates per blob are resolved; capped=True says more were present, and the
    run's start line names that process (a link named only past the cap is not seen)."""
    out = []
    cache = {} if cache is None else cache
    cands = path_candidates(blob, field)
    capped = len(cands) > _MAX_RESOLVE
    for c in cands[:_MAX_RESOLVE]:
        if not c.startswith(b"/"):
            if cwd is None:
                continue
            p = os.path.join(cwd, c)
            if b"/" not in c and not os.path.lexists(p):
                continue
        else:
            p = c
        if p not in cache:
            try:
                cache[p] = os.path.realpath(p)
            except (OSError, ValueError):
                cache[p] = None
        real = cache[p]
        if real is not None and real != os.path.normpath(p):
            out.append(real)
    return b"\0".join(out), capped


def referencing(procs, session):
    """[(pid, comm, field)] of every process whose cmdline/environ/cwd/fd contains the session name."""
    needle = os.fsencode(session)
    hits = []
    for p in procs:
        for field, blob in p["blobs"]:
            if needle in blob:
                hits.append((p["pid"], p["comm"], field))
                break
    return hits


def live_session_owners(sessions_dir):
    """{sessionId: pid} from Claude Code's <sessions>/<pid>.json for every pid that is still alive.

    An idle live session (stopped at a usage limit, no background task) may name its id nowhere in /proc; this record
    is Claude Code's own pid->session map. A file whose pid is gone is ignored; an unreadable one is not trusted away:
    its pid, if alive, is reported with the session it might hold as '?'."""
    owners, unknown = {}, []
    try:
        names = os.listdir(sessions_dir)
    except OSError:
        return owners, unknown
    for n in names:
        if not n.endswith(".json") or not n[:-5].isdigit():
            continue
        pid = int(n[:-5])
        if not os.path.exists(f"/proc/{pid}"):
            continue
        try:
            with open(os.path.join(sessions_dir, n), encoding="utf-8") as f:
                sid = json.load(f).get("sessionId")
        except (OSError, ValueError, AttributeError):
            unknown.append(pid)
            continue
        if isinstance(sid, str) and sid:
            owners[sid] = pid
        else:
            unknown.append(pid)
    return owners, unknown


def lsof_holders(path):
    """None if nothing holds a file under path; else a short description. An lsof that cannot run is a holder.
    -n -P: no address or port lookups; they change no answer here and can take tens of seconds."""
    try:
        r = subprocess.run(["lsof", "-n", "-P", "-w", "-F", "pc", "+D", path], stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as e:
        return f"lsof could not run ({e.__class__.__name__})"
    out = r.stdout.decode("utf-8", "replace")
    pids = [l[1:] for l in out.splitlines() if l.startswith("p")]
    if pids:
        return "lsof pid " + ",".join(pids[:5]) + ("..." if len(pids) > 5 else "")
    if r.returncode not in (0, 1):
        return f"lsof rc {r.returncode}"
    return None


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
                if len(parts) >= 3:
                    out[(parts[0], parts[1])] = parts[2]
    except OSError:
        pass
    return out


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
    """Claude Code's scratchpad dir name for a session id (see SCRATCHPADS in the module doc)."""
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


def newest_write_age_h(top, mtime_only=()):
    """Hours since the newest change of any entry under top (top included): max(mtime, ctime), walked with lstat,
    links not followed; None when any part cannot be read (an unread subtree is never taken as old).

    tar, cp -p, rsync -a, curl -R and touch -d write files with an OLD mtime, so mtime alone called a
    tree written one second ago 120 h old; ctime cannot be set back. Paths in mtime_only count by mtime alone: the
    directories this run itself opened u+rwx (chmod sets ctime) and the dir it renamed into quarantine."""
    skip_c = {os.path.normpath(p) for p in mtime_only}

    def stamp(path):
        st = os.lstat(path)
        return st.st_mtime if os.path.normpath(path) in skip_c else max(st.st_mtime, st.st_ctime)

    def _raise(e):
        raise e
    try:
        newest = stamp(top)
        for dp, dns, fns in os.walk(top, onerror=_raise):
            for n in dns + fns:
                newest = max(newest, stamp(os.path.join(dp, n)))
    except OSError:
        return None
    return (time.time() - newest) / 3600.0


_TS = re.compile(rb'"timestamp":"(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)')
# Any mention counts, with or without the root, followed by anything but a digit ("ls .../s/<id>",
# "cd s/<id>; ls", a JSON quote or \\n). A wider match only adds skips.
_SCRATCH_REF = re.compile(rb"(?<![A-Za-z0-9_])s/(\d{12})(?![0-9])")


def live_named_ids(owners, projects, min_age_h):
    """Scratch ids that a LIVE session's transcript names in an entry newer than min_age_h; None when a live session's
    transcript cannot be read.

    After /clear (or in a successor session) a live process works on, and its transcript names, an OLDER
    session's s/<id>/; nothing in /proc carries that id. Only recent entries count, so an id quoted once in a report
    stops blocking a day later. An entry without a readable timestamp counts as recent."""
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
    cutoff = time.time() - min_age_h * 3600.0
    named = set()
    for t in paths:
        try:
            with open(t, "rb") as f:
                for line in f:
                    ids = _SCRATCH_REF.findall(line)
                    if not ids:
                        continue
                    m = _TS.search(line)
                    if m:
                        try:
                            ts = datetime.datetime.strptime(m.group(1).decode(), "%Y-%m-%dT%H:%M:%S").replace(
                                tzinfo=datetime.timezone.utc).timestamp()
                        except ValueError:
                            ts = None
                        if ts is not None and ts < cutoff:
                            continue
                    named.update(i.decode() for i in ids)
        except OSError:
            return None
    return named


def notes_named_ids(dirs):
    """Scratch ids named anywhere in <dir>/*.md for every dir in dirs; None when the list is empty or any dir cannot be
    read.

    A brief or ledger entry of a paused or open unit can point into an s/<id>/ that a later session will read; such a
    dir stays in /tmp while any note names it, whatever its age."""
    if not dirs:
        return None
    named = set()
    try:
        for d in dirs:
            for n in sorted(os.listdir(d)):
                path = os.path.join(d, n)
                if n.endswith(".md") and os.path.isfile(path):
                    with open(path, "rb") as f:
                        named.update(i.decode() for i in _SCRATCH_REF.findall(f.read()))
    except OSError:
        return None
    return named


def docker_mount_sources():
    """Real paths of every bind-mount source of every container (running or not); None when docker cannot be read.

    A container runs as another uid, so neither the /proc scan nor lsof sees it hold a file it bind-mounts
    from a scratchpad; moving the source makes docker re-create it as an empty root-owned dir on the next start."""
    try:
        r = subprocess.run(["docker", "ps", "-aq", "--no-trunc"], stdin=subprocess.DEVNULL, capture_output=True, timeout=60)
        if r.returncode != 0:
            return None
        ids = r.stdout.decode("utf-8", "replace").split()
        if not ids:
            return []
        r = subprocess.run(["docker", "inspect", "-f", "{{range .Mounts}}{{println .Source}}{{end}}"] + ids,
                           stdin=subprocess.DEVNULL, capture_output=True, timeout=120)
        if r.returncode != 0:
            return None
    except (OSError, subprocess.TimeoutExpired):
        return None
    return [os.path.realpath(l) for l in r.stdout.decode("utf-8", "surrogateescape").splitlines() if l.strip()]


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


def main(argv):
    settings = conf.load(REPO)
    bad = conf.problem(settings)
    if bad:
        print(f"tmp-scratch-mover: {bad}; refused, nothing done", file=sys.stderr)
        return 2
    home_claude = os.path.join(os.path.expanduser("~"), ".claude")
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], allow_abbrev=False)
    ap.add_argument("--apply", action="store_true", help="move (default: dry run)")
    ap.add_argument("--root", default=None, help="default TMP_SCRATCH_ROOT, else /tmp/claude-<uid>")
    ap.add_argument("--projects", default=settings["TMP_MOVER_PROJECTS_DIR"] or os.path.join(home_claude, "projects"))
    ap.add_argument("--archive", default=None, help="default TMP_ARCHIVE_DIR, else $TEAM_DIR/tmp-archive")
    ap.add_argument("--sessions", default=settings["TMP_MOVER_SESSIONS_DIR"] or os.path.join(home_claude, "sessions"),
                    help="Claude Code <pid>.json session records")
    ap.add_argument("--log", default=None, help="default <archive>/tmp-scratch-mover.log")
    ap.add_argument("--notes", action="append", default=None,
                    help="a directory whose *.md files may name an s/<id>, which is then never moved (repeatable; "
                         "default TMP_MOVER_NOTES, else the clone's tasks/, $TEAM_DIR and $TEAM_DIR/handoff; an "
                         "unreadable one: no s/<id> moves)")
    ap.add_argument("--min-age-h", type=float, default=float(conf.number(settings, "TMP_MOVER_MIN_AGE_H")))
    ap.add_argument("--max-archive-pct", type=float,
                    default=conf.number(settings, "TMP_MOVER_MAX_ARCHIVE_PCT"),
                    help="skip a move that would take the archive filesystem to this df used%%")
    ap.add_argument("--uid", type=int, default=os.getuid(), help=argparse.SUPPRESS)
    a = ap.parse_args(argv)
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
    if a.archive is None:
        a.archive = settings["TMP_ARCHIVE_DIR"] or (
            os.path.join(os.environ["TEAM_DIR"], "tmp-archive") if os.environ.get("TEAM_DIR") else "")
    if not a.archive:
        print("tmp-scratch-mover: no archive (--archive, TMP_ARCHIVE_DIR in %s, or TEAM_DIR)" % settings["_file"],
              file=sys.stderr)
        return 2
    root = os.path.realpath(a.root)
    archive = os.path.realpath(a.archive)
    if not os.path.isdir(root) or os.path.islink(a.root.rstrip("/") or "/"):
        print(f"tmp-scratch-mover: root {a.root!r} is not a real directory", file=sys.stderr)
        return 2
    if root == "/" or archive == root or archive.startswith(root + "/") or root.startswith(archive + "/"):
        print(f"tmp-scratch-mover: root {root!r} and archive {archive!r} overlap", file=sys.stderr)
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
    procs, unreadable = scan_processes(a.uid, os.getpid())
    owners, unknown_owners = live_session_owners(a.sessions)
    if unknown_owners:
        # A live Claude process whose session record cannot be read could own any session: move nothing.
        log(f"start {mode}: REFUSED, unreadable session record for live pid(s) "
            + ",".join(map(str, unknown_owners)) + f" in {a.sessions}; nothing moved")
        return 0
    log(f"start {mode} root={root} archive={archive}/{day} min-age={a.min_age_h:g}h procs={len(procs)}"
        f" live-sessions={len(owners)}"
        + (" unreadable=" + ";".join(f"{p}:{c}:{'/'.join(m)}" for p, c, m in unreadable) if unreadable else ""))
    not_projects = []
    failed_path = os.path.join(archive, ".tmp-scratch-mover.failed")
    failed_before = read_failed(failed_path)

    def mark_failed(project, session, why):
        failed_before[(project, session)] = day
        try:
            with open(failed_path, "a", encoding="utf-8", errors="surrogateescape") as f:
                f.write(f"{project}\t{session}\t{day}\t{why}\n")
        except OSError as e:
            log(f"WARN cannot record the failure in {failed_path!r}: {e.strerror}")

    moved = skipped = failed = 0
    moved_bytes = 0
    sowners = scratch_owners(a.projects)
    sstate = {}   # scratchpad-only facts, read on first need and again in each pre-move re-check

    def refresh_scratch_state():
        sstate["named"] = live_named_ids(owners, a.projects, a.min_age_h)
        sstate["notes"] = notes_named_ids(a.notes)
        sstate["docker"] = docker_mount_sources()

    for project in sorted(os.listdir(root)):
        pdir = os.path.join(root, project)
        if os.path.islink(pdir) or not os.path.isdir(pdir):
            continue
        # <root>/s/<id>/: the per-session scratchpad layout (SCRATCHPADS in the module doc).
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
                hits = referencing(procs_now, n)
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
                hits = referencing(procs, q) or refs(procs, orig)
                holder = lsof_holders(qp) if not hits else None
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

                def why_not(procs_now, path=src, mtime_only=()):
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
                        return f"live Claude session pid {owners[osession]} ({a.sessions}/{owners[osession]}.json)" + tag
                    hits = refs(procs_now, session)
                    if hits:
                        return "referenced by " + ", ".join(f"pid {p} ({c}, {f})" for p, c, f in hits[:5]) + tag
                    if scratch:
                        if "named" not in sstate:
                            refresh_scratch_state()
                        named, mounts = sstate["named"], sstate["docker"]
                        if named is None:
                            return "a live session's transcript cannot be read" + tag
                        noted = sstate["notes"]
                        if noted is None:
                            return f"notes cannot be read ({':'.join(a.notes) or 'no notes directory'})" + tag
                        if session in noted:
                            return f"a note in {':'.join(a.notes)} names it" + tag
                        if session in named:
                            return f"a live session's transcript names it in the last {a.min_age_h:g}h" + tag
                        if mounts is None:
                            return "docker mounts cannot be read (docker ps/inspect failed)" + tag
                        real = os.path.realpath(path)
                        bound = [m for m in mounts if m == real or m.startswith(real + "/")]
                        if bound:
                            return f"a container bind-mounts {bound[0]!r}" + tag
                        w = newest_write_age_h(path, mtime_only)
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

                reason = why_not(procs)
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
                        nc and "directory not u+rwx" not in nc) else lsof_holders(src)
                    if holder:
                        log(f"SKIP {label!r}: {holder}")
                        skipped += 1
                        continue
                    log(f"WOULD MOVE {label!r} ({human(nbytes)}) -> {dst!r}" + owner_tag(session))
                    moved += 1
                    continue

                changed = closed_dirs(src)
                holder = not_copyable(src, a.uid)
                holder = f"cannot be copied whole: {holder}" if holder else lsof_holders(src)
                if not holder:
                    # Re-check every condition immediately before the move (a session can start in between).
                    procs_now, _ = scan_processes(a.uid, os.getpid())
                    owners_now, unknown_now = live_session_owners(a.sessions)
                    owners.clear()
                    owners.update(owners_now)
                    sowners.clear()
                    sowners.update(scratch_owners(a.projects))
                    if scratch:
                        refresh_scratch_state()
                    # closed_dirs just chmod-ed these dirs, which sets their ctime: they count by mtime only.
                    holder = (f"unreadable session record for live pid(s) {unknown_now}" if unknown_now
                              else why_not(procs_now, mtime_only=[d for d, _m in changed]))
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
                procs_now, _ = scan_processes(a.uid, os.getpid())
                holder = lsof_holders(qp)
                if not holder:
                    hits = refs(procs_now, session)
                    holder = ("referenced by " + ", ".join(f"pid {p} ({c}, {f})" for p, c, f in hits[:5])) if hits else None
                if not holder and scratch:
                    # A session resumed between the re-check and the rename (claude --continue puts no id
                    # in argv) shows up only in the session records, the transcript age or the scratch-state reads:
                    # run every check again on the quarantine name. The rename set the ctime of the dir itself, and
                    # closed_dirs that of the dirs it opened: those count by mtime only.
                    owners_now, unknown_now = live_session_owners(a.sessions)
                    owners.clear()
                    owners.update(owners_now)
                    refresh_scratch_state()
                    holder = (f"unreadable session record for live pid(s) {unknown_now}" if unknown_now else why_not(
                        procs_now, path=qp,
                        mtime_only=[qp] + [qp + d[len(src):] for d, _m in changed if d == src or d.startswith(src + "/")]))
                if holder:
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
                    back = ""
                    if os.path.lexists(qp) and not os.path.lexists(src):
                        try:
                            rename_noreplace(qp, src)
                            restore_modes(changed)
                            back = "; source put back"
                        except OSError as e:
                            back = f"; put-back failed ({e.strerror}), source at {qp!r}"
                    mark_failed(project, session, f"mv rc {r.returncode}")
                    log(f"FAIL {label!r}: mv rc {r.returncode}: {err}{back}; partial copy kept at {dst!r}; "
                        "not retried (recorded in the failed list)")
                    failed += 1
                    continue
                moved += 1
                moved_bytes += nbytes
                log(f"MOVED {label!r} ({human(nbytes)}) -> {dst!r}" + owner_tag(session)
                    + (f" modes-opened={len(changed)}" if changed else ""))
            except Exception as e:  # one bad entry never stops the rest
                log(f"FAIL {project + '/' + session!r}: {e.__class__.__name__}: {e}; the run goes on")
                failed += 1
    if not_projects:
        log(f"ignored {len(not_projects)} top-level dir(s) with no {a.projects}/<name>: "
            + ", ".join(repr(n) for n in not_projects[:8]) + (" ..." if len(not_projects) > 8 else ""))
    verb = "moved" if a.apply else "would move"
    log(f"end {mode}: {verb} {moved} ({human(moved_bytes) if a.apply else '-'}), skipped {skipped}, failed {failed}")
    return 3 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
