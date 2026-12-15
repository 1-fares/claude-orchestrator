"""Settings of bin/tmp-scratch-mover.py and bin/aside-retention.py (config/tmp-scratch.conf).

The file is the first of: $TMP_SCRATCH_CONF; <clone>/$DEPLOY_DIR/tmp-scratch.conf (DEPLOY_DIR default local) when
readable; <clone>/config/tmp-scratch.conf. Only NAME=value lines whose NAME is listed in DEFAULTS are read; the value
is taken literally (no quotes, no variables; a leading "~/" is the home directory). An environment variable of the
same name overrides the file. An empty value, in the file or in the environment, is the built-in default, which for
the paths is derived at run time (see config/tmp-scratch.conf). A command-line option of either script overrides all
of these. A path must be absolute: cron and the watchdog start the scripts in different directories, so a relative one
would name two places; relative_path() finds it and both scripts then refuse to run.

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
    "TMP_MOVER_MIN_AGE_H": "24",
    "TMP_MOVER_MAX_ARCHIVE_PCT": "84",
    "ASIDE_RETENTION_DAYS": "7",
    "ASIDE_RETENTION_GRACE_H": "24",
    "ASIDE_RETENTION_ASK_MAX_CHARS": "3000",
}
PATHS = ("TMP_SCRATCH_ROOT", "TMP_ARCHIVE_DIR", "TMP_ASIDE_DIR", "TMP_MOVER_PROJECTS_DIR", "TMP_MOVER_SESSIONS_DIR",
         "TMP_MOVER_NOTES")   # TMP_MOVER_NOTES: a ':'-separated list
_LINE = re.compile(r"^([A-Z][A-Z0-9_]*)=(.*)$")


def conf_path(repo, environ=None):
    env = os.environ if environ is None else environ
    if env.get("TMP_SCRATCH_CONF"):
        return env["TMP_SCRATCH_CONF"]
    dep = os.path.join(repo, env.get("DEPLOY_DIR") or "local", "tmp-scratch.conf")
    if os.access(dep, os.R_OK):
        return dep
    return os.path.join(repo, "config", "tmp-scratch.conf")


def load(repo, environ=None):
    """{name: value} for every name in DEFAULTS; the file first, then the environment; empty means the default."""
    env = os.environ if environ is None else environ
    out = dict(DEFAULTS)
    path = conf_path(repo, env)
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                m = _LINE.match(line.rstrip("\n"))
                if m and m.group(1) in DEFAULTS:
                    out[m.group(1)] = m.group(2).strip()
    except OSError:
        pass
    for name in DEFAULTS:
        if name in env:
            out[name] = env[name].strip()
    for name, value in out.items():
        if value == "":
            out[name] = DEFAULTS[name]
        elif name in PATHS:
            out[name] = ":".join(os.path.expanduser(p) if p.startswith("~/") else p
                                 for p in (value.split(":") if name == "TMP_MOVER_NOTES" else [value]))
    out["_file"] = path
    return out


def relative_path(settings):
    """'NAME=value' of the first path setting that is not absolute, or None."""
    for name in PATHS:
        for p in (settings[name].split(":") if name == "TMP_MOVER_NOTES" else [settings[name]]):
            if p and not p.startswith("/"):
                return "%s=%s" % (name, p)
    return None


def number(settings, name, lo, hi, kind=int):
    """The setting as a number in [lo, hi]; anything else (not ASCII digits, out of range) is its default."""
    v = settings.get(name, "")
    pat = r"[0-9]{1,9}" if kind is int else r"[0-9]{1,9}(\.[0-9]{1,6})?"
    if re.fullmatch(pat, v or ""):
        n = kind(v)
        if lo <= n <= hi:
            return n
    return kind(DEFAULTS[name])
