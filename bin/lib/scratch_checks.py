"""Checks bin/tmp-scratch-mover.py and bin/aside-retention.py run before they move or remove a directory: what is
mounted in it or from it, which process, open file or container uses it, and whether it still is the directory that
was checked; and the one removal both use.

A check that cannot be made is a reason to leave the directory alone, never a pass. Loaded by file path (both scripts
run under python3 -I, which does not put their directory on sys.path).
"""
import os
import re
import shutil
import stat
import subprocess


def _unescape(field):
    """A /proc/<pid>/mountinfo field with its octal escapes (\\040 for a blank) decoded; bytes."""
    return re.sub(rb"\\([0-7]{3})", lambda m: bytes([int(m.group(1), 8)]), field)


def mount_table(pid="self"):
    """{mount id: (device, root, mount point, source and options)} from /proc/<pid>/mountinfo. `root` is the directory
    of the file system that the mount shows: "/" for a whole one, the source directory for a bind mount."""
    with open("/proc/%s/mountinfo" % pid, "rb") as f:
        lines = f.read().split(b"\n")
    out = {}
    for line in lines:
        if line:
            a, b = line.split(b" - ", 1)
            a = a.split(b" ")
            out[int(a[0])] = (a[2], _unescape(a[3]), _unescape(a[4]), _unescape(b))
    return out


def mount_id(path):
    """The id of the mount the directory path is on: the kernel's own answer, also where mounts cover each other."""
    fd = os.open(path, os.O_PATH | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        with open("/proc/self/fdinfo/%d" % fd, encoding="ascii") as f:
            return next(int(line.split()[1]) for line in f if line.startswith("mnt_id:"))
    finally:
        os.close(fd)


def mount_tables(procs):
    """This process's mount table, then one per other mount namespace that a process in procs lives in: a sandbox
    binds its directories in a namespace of its own, where this process's table does not show them."""
    tables, others = [mount_table()], {}
    own = os.readlink("/proc/self/ns/mnt")
    for p in procs:
        if p["mntns"] not in (None, own):
            others.setdefault(p["mntns"], []).append(p["pid"])
    for pids in others.values():
        for pid in pids:
            try:
                tables.append(mount_table(pid))
                break
            except OSError:
                if not _gone(pid):
                    raise
    return tables


def mount_reason(path, procs=()):
    """None when nothing is mounted in the directory path and nothing elsewhere is mounted from it; else why not.

    Moving a directory to another file system, or removing it, empties what is mounted inside: `mv` copies it and then
    deletes the originals through the mount. And a bind mount elsewhere whose source lies inside shows the same files:
    they are gone there too. A device number tells neither (a bind mount from the same file system has the same one),
    so this reads the mount tables: no mount point at or under path, no mount of the same file system whose root lies
    at or under it, and path named in no mount's source or options (an overlay's layers)."""
    def under(p, top):
        return p == top or p.startswith(top.rstrip(b"/") + b"/")
    try:
        real = os.fsencode(os.path.realpath(path))
        tables = mount_tables(procs)
        dev, root, point, _rest = tables[0][mount_id(path)]
        if not under(real, point):
            raise ValueError("mount point and path do not agree")
    except (OSError, ValueError, LookupError, StopIteration) as e:
        return "the mounts cannot be read (%s: %s)" % (e.__class__.__name__, e)
    inner = (root.rstrip(b"/") + real[len(point.rstrip(b"/")):]) or b"/"   # path as its file system names it
    for table in tables:
        for d, r, p, rest in table.values():
            if under(p, real):
                return "something is mounted in it, at %r" % os.fsdecode(p)
            if (d == dev and under(r, inner)) or real in rest:
                return "it is mounted elsewhere, at %r" % os.fsdecode(p)
    return None


def _read(path):
    with open(path, "rb") as f:
        return f.read()


def _gone(pid):
    """True when the process has ended (no /proc/<pid>, or a zombie: it has no cwd, files or mounts any more)."""
    try:
        return _read(f"/proc/{pid}/stat").rpartition(b")")[2].split()[0] in (b"Z", b"X")
    except (OSError, IndexError):
        return True


def scan_processes(uid, self_pid):
    """Snapshot of every process owned by uid: pid, comm, mount namespace, cmdline, cwd, environ, fd targets.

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
            rec["mntns"] = os.readlink(f"{base}/ns/mnt")
        except OSError:
            rec["mntns"] = None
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


_STATX_BTIME = 0x800          # include/uapi/linux/stat.h
_AT_FDCWD = -100
_AT_SYMLINK_NOFOLLOW = 0x100
_statx_fn = None


def btime_ns(name, dir_fd=None):
    """Creation time of `name` (relative to dir_fd when given), symlink not followed, in nanoseconds; None when the
    kernel, libc or file system does not report it. Python's os.stat has no birth time on Linux, so this calls statx(2)
    through libc. ext4 hands a freed inode to the next mkdir, so device:inode alone cannot tell a dir
    deleted and recreated at the same path from the one that was asked about; its creation time can."""
    global _statx_fn
    if os.environ.get("AR_TEST_SEAMS") == "1" and os.environ.get("AR_NO_BTIME") == "1":
        return None
    try:
        import ctypes
        if _statx_fn is None:
            _statx_fn = ctypes.CDLL(None, use_errno=True).statx
            _statx_fn.restype = ctypes.c_int
            _statx_fn.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_uint, ctypes.c_void_p)
        buf = ctypes.create_string_buffer(256)   # struct statx is 256 bytes
        rc = _statx_fn(_AT_FDCWD if dir_fd is None else dir_fd, os.fsencode(name), _AT_SYMLINK_NOFOLLOW,
                       _STATX_BTIME, buf)
    except (OSError, AttributeError, ValueError, TypeError):
        return None
    if rc != 0:
        return None
    mask = int.from_bytes(buf.raw[0:4], "little")
    if not mask & _STATX_BTIME:
        return None
    sec = int.from_bytes(buf.raw[80:88], "little", signed=True)    # stx_btime.tv_sec
    nsec = int.from_bytes(buf.raw[88:92], "little")                 # stx_btime.tv_nsec
    if sec <= 0:
        return None
    return sec * 10**9 + nsec


def ident_tuple(path):
    """(device, inode, creation time ns) of the directory itself (not followed), or None when any part is missing."""
    try:
        st = os.lstat(path)
    except OSError:
        return None
    b = btime_ns(path)
    return None if b is None else (st.st_dev, st.st_ino, b)


class Changed(Exception):
    """The path changed between the check and the removal, or something is mounted there."""


def remove_entry(path, root, ident, procs=()):
    """Remove the entry `path` under `root` (both equal to their real paths when checked). Each component from the
    root down is opened with O_NOFOLLOW, so a parent swapped for a symlink fails (ELOOP); the entry must still be the
    directory with device and inode `ident`, so a parent swapped for another dir fails too; the mounts are checked
    (procs as in mount_reason); the entry is then removed by its name under the pinned parent fd."""
    parts = os.path.relpath(path, root).split(os.sep)
    if any(x in ("", ".", "..") for x in parts):
        raise Changed("not strictly inside %r" % root)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC
    try:
        fd = os.open(root, flags)
    except OSError as e:
        raise Changed("the root could not be opened without following a symlink (%s)" % e.__class__.__name__)
    try:
        for part in parts[:-1]:
            try:
                nfd = os.open(part, flags, dir_fd=fd)
            except OSError as e:
                raise Changed("%r is no longer a real directory (%s)" % (part, e.__class__.__name__))
            os.close(fd)
            fd = nfd
        name = parts[-1]
        try:
            st = os.stat(name, dir_fd=fd, follow_symlinks=False)
        except OSError as e:
            raise Changed("the entry is gone (%s)" % e.__class__.__name__)
        if not stat.S_ISDIR(st.st_mode) or (st.st_dev, st.st_ino, btime_ns(name, dir_fd=fd)) != tuple(ident):
            raise Changed("the entry is not the directory that was checked")
        mounted = mount_reason(path, procs)
        if mounted:
            raise Changed(mounted)
        shutil.rmtree(name, dir_fd=fd)
    finally:
        os.close(fd)
