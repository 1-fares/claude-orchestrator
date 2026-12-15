"""Settings of bin/tmp-scratch-mover.py and bin/aside-retention.py (config/tmp-scratch.conf).

The file is the first of: $TMP_SCRATCH_CONF; <clone>/$DEPLOY_DIR/tmp-scratch.conf (DEPLOY_DIR default local) when it
exists; <clone>/config/tmp-scratch.conf. A line is a comment, blank, or NAME=value with a NAME listed in DEFAULTS; the
value is taken literally (no quotes, no variables; a leading "~/" is the home directory). An environment variable of
the same name overrides the file. An empty value, in the file or in the environment, is the built-in default, which for
the paths is derived at run time (see config/tmp-scratch.conf). A command-line option of either script overrides all
of these.

A setting that cannot be used is never replaced by its default: somebody who wrote 30d or 5000 wanted scratch kept
for long, and the default would remove it after a week. problem() names the first one (the file that cannot be read,
a line that is no setting, a number that is none or out of range, a path that is not absolute: cron and the watchdog
start the scripts in different directories, so a relative one would name two places), and both scripts then refuse to
run, rc 2.

Loaded by file path (both scripts run under python3 -I, which does not put their directory on sys.path).
"""
import os
import re

DEFAULTS = {
    "TMP_SCRATCH_ROOT": "",
    "TMP_ARCHIVE_DIR": "",
    "TMP_ASIDE_DIR": "",
    "TMP_MOVER_PROJECTS_DIR": "",
    "TMP_MOVER_SESSIONS_DIR": "",
    "TMP_MOVER_NOTES": "",
    "TMP_MOVER_APPLY": "0",
    "TMP_MOVER_MIN_AGE_H": "24",
    "TMP_MOVER_MAX_ARCHIVE_PCT": "84",
    "TMP_SCRATCH_UNREADABLE_OK": "systemd,(sd-pam),sshd,sshd-session,ssh-agent,gpg-agent,scdaemon,gnome-keyring-d",
    "ASIDE_RETENTION_DAYS": "7",
    "ASIDE_RETENTION_GRACE_H": "24",
    "ASIDE_RETENTION_ASK_MAX_CHARS": "3000",
}
NUMBERS = {   # name: (lowest, highest, type)
    "TMP_MOVER_APPLY": (0, 1, int),
    "TMP_MOVER_MIN_AGE_H": (1, 8760, int),
    "TMP_MOVER_MAX_ARCHIVE_PCT": (1, 100, float),
    "ASIDE_RETENTION_DAYS": (1, 3650, int),
    "ASIDE_RETENTION_GRACE_H": (1, 87600, int),
    "ASIDE_RETENTION_ASK_MAX_CHARS": (200, 100000, int),
}
PATHS = ("TMP_SCRATCH_ROOT", "TMP_ARCHIVE_DIR", "TMP_ASIDE_DIR", "TMP_MOVER_PROJECTS_DIR", "TMP_MOVER_SESSIONS_DIR",
         "TMP_MOVER_NOTES")   # TMP_MOVER_NOTES: a ':'-separated list
_LINE = re.compile(r"^([A-Z][A-Z0-9_]*)=(.*)$")


def conf_path(repo, environ=None):
    env = os.environ if environ is None else environ
    if env.get("TMP_SCRATCH_CONF"):
        return env["TMP_SCRATCH_CONF"]
    dep = os.path.join(repo, env.get("DEPLOY_DIR") or "local", "tmp-scratch.conf")
    if os.path.lexists(dep):
        return dep
    return os.path.join(repo, "config", "tmp-scratch.conf")


def load(repo, environ=None):
    """{name: value} for every name in DEFAULTS; the file first, then the environment; empty means the default.
    "_file" is the file, "_problem" what is wrong with the file itself (else None); ask problem() before using any."""
    env = os.environ if environ is None else environ
    out, bad = dict(DEFAULTS), None
    path = conf_path(repo, env)
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for n, line in enumerate(f, 1):
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                m = _LINE.match(line)
                if m and m.group(1) in DEFAULTS:
                    out[m.group(1)] = m.group(2).strip()
                else:
                    bad = bad or "%s line %d is not a setting: %s" % (path, n, line[:80])
    except OSError as e:
        bad = "%s cannot be read (%s)" % (path, e.strerror)
    for name in DEFAULTS:
        if name in env:
            out[name] = env[name].strip()
    for name, value in out.items():
        if value == "":
            out[name] = DEFAULTS[name]
        elif name in PATHS:
            out[name] = ":".join(os.path.expanduser(p) if p.startswith("~/") else p
                                 for p in (value.split(":") if name == "TMP_MOVER_NOTES" else [value]))
    out["_file"], out["_problem"] = path, bad
    return out


def archive_dir(settings):
    """TMP_ARCHIVE_DIR, else one directory per user outside every run dir: bin/reset.sh removes a run dir with all in it."""
    return settings["TMP_ARCHIVE_DIR"] or os.path.expanduser("~/.local/state/claude-orchestrator/tmp-archive")


def holds(a, b):
    """True when directory a is or contains b, by real path."""
    a, b = os.path.realpath(a), os.path.realpath(b)
    return a == b or b.startswith(a.rstrip("/") + "/")


def misplaced(directory, repo, team_dir):
    """What the archive or the aside dir may not be or contain, and `directory` does; None when it is fine."""
    for what, p in (("the run dir", team_dir), ("this clone", repo), ("the home directory", os.path.expanduser("~"))):
        if p and holds(directory, p):
            return what
    return None


def problem(settings):
    """Why these settings cannot be used, naming the first bad one, or None."""
    if settings["_problem"]:
        return settings["_problem"]
    where = " (%s or the environment)" % settings["_file"]
    for name in PATHS:
        for p in (settings[name].split(":") if name == "TMP_MOVER_NOTES" else [settings[name]]):
            if p and not p.startswith("/"):
                return "%s=%s is not an absolute path" % (name, p) + where
    for name, (lo, hi, kind) in NUMBERS.items():
        if number(settings, name) is None:
            return "%s=%s is not a%s number from %d to %d" % (name, settings[name], " whole" if kind is int else "",
                                                              lo, hi) + where
    return None


def number(settings, name):
    """The setting as a number in its range; None for anything else (not plain ASCII digits, out of range)."""
    lo, hi, kind = NUMBERS[name]
    v = settings[name]
    if re.fullmatch(r"[0-9]{1,9}" if kind is int else r"[0-9]{1,9}(\.[0-9]{1,6})?", v):
        n = kind(v)
        if lo <= n <= hi:
            return n
    return None
