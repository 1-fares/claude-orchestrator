#!/usr/bin/env python3
"""Print this uid's used% of its block quota on a mount.

A /tmp tmpfs mounted with `usrquota` can refuse writes with EDQUOT ("Disk quota exceeded") while df of the whole
tmpfs still shows room: the per-user hard limit is below the size of the tmpfs. The `quota` tools are often not
installed, so this asks the kernel directly: quotactl_fd(2) (Linux 5.14+, the only quotactl form tmpfs answers) with
Q_GETQUOTA for USRQUOTA. Reading your own quota needs no privilege.

Output, one line on stdout:
  <integer used%>   ceil(curspace / (bhardlimit * 1024) * 100); a soft limit is used when there is no hard one
  none              this uid has no block limit there: the kernel answered without one, said quotas are not on for
                    that file system (ESRCH), or could not be asked while the mount carries no user-quota option
  (nothing)         unreadable: the mount is missing, or it has a user-quota option and the kernel could not be asked
                    (the call failed, or this architecture's call number is not known here). Callers must then fall
                    back conservatively (bin/lib/disk-tmp.sh scales df by DTW_TMP_QUOTA_DF_PCT).
Exit is always 0 so a caller under `set -e` never dies on it.

Usage: tmp_quota.py [MOUNT]   (default /tmp)
"""
import ctypes
import errno
import os
import platform
import struct
import sys

SYS_QUOTACTL_FD = {"x86_64": 443, "aarch64": 443}
Q_GETQUOTA = 0x800007
USRQUOTA = 0
IF_DQBLK = struct.Struct("=8QI")  # bhardlimit bsoftlimit curspace ihardlimit isoftlimit curinodes btime itime valid
QIF_BLIMITS, QIF_SPACE = 1, 2  # <linux/quota.h>: QIF_ILIMITS is 4, QIF_INODES 8
USER_QUOTA_OPTS = {"usrquota", "quota", "uquota", "usrjquota", "uqnoenforce", "qnoenforce"}


def _unescape(field):
    """A /proc/self/mounts field with its octal escapes (\\040 for a blank) decoded."""
    out, i = [], 0
    while i < len(field):
        if field[i] == "\\" and i + 3 < len(field) and field[i + 1:i + 4].isdigit():
            out.append(chr(int(field[i + 1:i + 4], 8)))
            i += 4
        else:
            out.append(field[i])
            i += 1
    return "".join(out)


def mount_has_user_quota(path):
    """True/False: the mount holding path names a user-quota option; None when /proc/self/mounts cannot be read."""
    real = os.path.realpath(path)
    best, opts = "", None
    try:
        with open("/proc/self/mounts", encoding="utf-8", errors="replace") as f:
            for line in f:
                parts = line.split()
                if len(parts) < 4:
                    continue
                mp = _unescape(parts[1])
                inside = real == mp or real.startswith(mp.rstrip("/") + "/")
                if inside and len(mp) >= len(best):
                    best, opts = mp, parts[3]
    except OSError:
        return None
    if opts is None:
        return None
    return any(o.split("=", 1)[0] in USER_QUOTA_OPTS for o in opts.split(","))


def main(argv):
    mount = argv[0] if argv else "/tmp"
    nr = SYS_QUOTACTL_FD.get(platform.machine())
    if nr is None:
        if os.path.isdir(mount) and mount_has_user_quota(mount) is False:
            print("none")
        return 0
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        fd = os.open(mount, os.O_RDONLY | os.O_DIRECTORY)
    except OSError:
        return 0
    try:
        buf = ctypes.create_string_buffer(IF_DQBLK.size + 8)
        cmd = (Q_GETQUOTA << 8) | USRQUOTA
        rc = libc.syscall(nr, fd, ctypes.c_uint(cmd), ctypes.c_uint(os.getuid()), buf)
        err = ctypes.get_errno()
    finally:
        os.close(fd)
    if rc != 0:
        # ESRCH: the kernel says quotas are not on for this file system. Any other failure (ENOSYS from a file system
        # without quota support, an old kernel, EPERM) is "none" only when the mount has no user-quota option at all.
        if err == errno.ESRCH or mount_has_user_quota(mount) is False:
            print("none")
        return 0
    bhard, bsoft, curspace, _ih, _is, _ci, _bt, _it, valid = IF_DQBLK.unpack(buf.raw[:IF_DQBLK.size])
    if not (valid & QIF_BLIMITS) or not (valid & QIF_SPACE):
        return 0
    limit_kib = bhard or bsoft
    if limit_kib == 0:
        print("none")
        return 0
    limit = limit_kib * 1024
    print(-(-curspace * 100 // limit))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except Exception:  # never a traceback into a watchdog log line; unreadable is the empty answer
        sys.exit(0)
