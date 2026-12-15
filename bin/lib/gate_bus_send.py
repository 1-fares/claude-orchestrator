"""PreToolUse(Bash) bus-send gate; called by bin/hooks/gate-bus-send.sh (stdin = hook payload).
Exit 2 blocks (reason on stderr); exit 0 allows. An accident guard, not a sandbox: a script written then run, `eval`,
or a message text built at run time is not seen.

Rule (progress to a file): a team role other than the orchestrator does not send progress to the orchestrator over
the bus. A Bash call is refused when a command in it runs the bus sender (`send.py` or `bus-send.py`, directly, through
python3 and the usual wrappers, after && or ;, inside $(...) or `bash -c '...'`) with `--to` the orchestrator (or a
prefix of that name of 3 or more letters) or `--all`, and a `--text` that starts, after spaces and quotes, with one of
the words status, started, ack (acknowledged too), release or grant, in any case; the word must end there
(`statusline` passes). A prefix the sender chose, not a reading of free text. Allowed: `status: <own role> ready` with
nothing after it (once per start; the orchestrator dispatches on it), `status: <own role> BORN-CORRUPT...` (the launch
self-check, when the bus is the one channel left), every other prefix (done:, question:, blocked:, answer:, ...), any
other recipient, a `--file` pointer, and a text the gate cannot read before it runs (`"$(cat f)"`, a variable not
assigned in the same command). `NAME=...` assigned earlier in the same command is expanded.

Rule (dispatch through bin/dispatch.sh): the orchestrator does not hand out a unit with a raw bus send. A send from
the orchestrator (any recipient) whose text starts with the word `dispatch` is refused and the refusal names
bin/dispatch.sh, which clears and re-briefs a role at a unit boundary and otherwise sends that same line itself. A
rule in a prompt ("dispatch only through the script") is read and not applied under pressure; this makes it the path.

The role is $TEAM_ROLE (the launcher exports it for every role; hooks inherit it), else the first ancestor pid listed
in $TEAM_DIR/active. No role: not a team session, allowed. Fails open on malformed input or an internal error: exit 3 with the reason on
stderr, which the hook allows and writes to the fail-open log.
"""
import json
import os
import re
import shlex
import sys

SENDERS = {"send.py", "bus-send.py"}
TARGET = "orchestrator"
PROGRESS = re.compile(r"(status|started|ack(?:nowledg\w*)?|release[sd]?|grant(?:ed|s)?)(?![A-Za-z0-9_-])", re.I)
ASSIGN = re.compile(r"([A-Za-z_][A-Za-z0-9_]*)=(.*)", re.S)
VAR = re.compile(r"\$(?:\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))")
PYTHON = re.compile(r"python(\d+(\.\d+)?)?$")
PY_OPT_ARG = {"-W", "-X", "-Q"}
WRAP = {"command", "exec", "nohup", "nice", "setsid", "stdbuf", "time", "env", "timeout"}
WRAP_ARG = {"env": {"-u", "-C", "--unset", "--chdir"}, "timeout": {"-s", "-k", "--signal", "--kill-after"},
            "nice": {"-n", "--adjustment"}, "stdbuf": {"-i", "-o", "-e"}, "exec": {"-a"}}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
PUNCT = set(";&|()\n")
MSG_PROGRESS = ("BLOCKED (bus progress to a file): a `{word}` line to the orchestrator is progress, and progress goes "
                "to your status file, not the bus: every bus message wakes the orchestrator for a turn over its whole "
                "context. Record it with: $ORCH_HOME/bin/status-line.sh '<unit>: <what>' (the orchestrator reads it "
                "with bin/team-status.sh or status-line.sh --latest). Over the bus to the orchestrator send only what "
                "it must act on: done:, question:, blocked:, answer:; 'status: {role} ready' once per start and "
                "'status: {role} BORN-CORRUPT' also pass. Nothing in this Bash call was run.")


DISPATCH = re.compile(r"dispatch(?![A-Za-z0-9_-])", re.I)
MSG_DISPATCH = ("BLOCKED (dispatch through bin/dispatch.sh): hand a unit to a role with "
                "$ORCH_HOME/bin/dispatch.sh <role> <brief file> [--unit <UNIT>] [--note '<short text>'], not a raw "
                "bus line. At a unit boundary it clears the role and re-briefs it with its digest and the brief, so "
                "the next unit does not carry the last one's context; otherwise it sends this same dispatch line on "
                "the bus. Nothing in this Bash call was run.")


def role():
    """The team role of this session: $TEAM_ROLE, else the first ancestor pid in $TEAM_DIR/active; None if neither."""
    r = (os.environ.get("TEAM_ROLE") or "").strip()
    if r:
        return r
    td = os.environ.get("TEAM_DIR") or ""
    try:
        rows = {}
        for line in open(os.path.join(td, "active")):
            f = line.rstrip("\n").split("\t")
            if len(f) >= 3:
                rows[f[0]] = f[2]
    except OSError:
        return None
    pid = os.getppid()
    for _ in range(16):
        if str(pid) in rows:
            return rows[str(pid)]
        try:
            pid = int(open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()[1])
        except (OSError, IndexError, ValueError):
            return None
        if pid <= 1:
            return None
    return None


def substitutions(text):
    """The inner text of every $(...) and `...` in text (outermost first), so a sender inside one is seen."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith("$(", i) and not text.startswith("$((", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text[j] == "(":
                    depth += 1
                elif text[j] == ")":
                    depth -= 1
                j += 1
            out.append(text[i + 2:j - 1])
            i = j
            continue
        if text[i] == "`":
            j = text.find("`", i + 1)
            if j < 0:
                break
            out.append(text[i + 1:j])
            i = j + 1
            continue
        i += 1
    return out


def commands(text):
    """Simple commands of text as word lists (quotes removed), split at ; && || | & ( ) and newlines."""
    text = re.sub(r"(?<!\\)\\\n", "", text)
    lex = shlex.shlex(text, posix=True, punctuation_chars=";&|()\n")
    lex.whitespace_split = True
    lex.commenters = ""
    cur, out = [], []
    for tok in lex:
        if tok and set(tok) <= PUNCT:
            if cur:
                out.append(cur)
            cur = []
        else:
            cur.append(tok)
    if cur:
        out.append(cur)
    return out


def strip_wrappers(w, env):
    """The words of the command a wrapper chain runs; NAME=value words before it go into env."""
    while w:
        m = ASSIGN.fullmatch(w[0])
        if m:
            env[m.group(1)] = m.group(2)
            w = w[1:]
            continue
        base = os.path.basename(w[0])
        if base == "uv" and len(w) > 1 and w[1] == "run":
            w = w[2:]
            while w and w[0].startswith("-"):
                w = w[1:]
            continue
        if base not in WRAP:
            return w
        args, w = WRAP_ARG.get(base, set()), w[1:]
        while w and (w[0].startswith("-") or (base == "env" and ASSIGN.fullmatch(w[0]))):
            if ASSIGN.fullmatch(w[0]):
                m = ASSIGN.fullmatch(w[0])
                env[m.group(1)] = m.group(2)
            w = w[2:] if w[0] in args else w[1:]
        if base == "timeout" and w:
            w = w[1:]      # the duration
    return w


def sender_args(w):
    """The arguments after the sender script when w runs send.py or bus-send.py, else None."""
    if w and PYTHON.match(os.path.basename(w[0])):
        rest, i = w[1:], 0
        while i < len(rest) and rest[i].startswith("-"):
            i += 2 if rest[i] in PY_OPT_ARG else 1
        w = rest[i:]
    if w and os.path.basename(w[0]) in SENDERS:
        return w[1:]
    return None


def options(args):
    """(to, text, all) from send.py / bus-send.py arguments (`--opt value` and `--opt=value`)."""
    got = {"--to": None, "--text": None}
    every, i = False, 0
    while i < len(args):
        a = args[i]
        if a == "--all":
            every = True
        elif a in got:
            got[a] = args[i + 1] if i + 1 < len(args) else ""
            i += 1
        else:
            k, eq, v = a.partition("=")
            if eq and k in got:
                got[k] = v
        i += 1
    return got["--to"], got["--text"], every


def to_orchestrator(to, every):
    return every or (bool(to) and (to == TARGET or (len(to) >= 3 and TARGET.startswith(to))))


def expand(text, env):
    """$NAME and ${NAME} assigned earlier in the same command replaced by their value; others are left as they are."""
    return VAR.sub(lambda m: env.get(m.group(1) or m.group(2), m.group(0)), text)


def progress_word(text, own):
    """The progress word text starts with, or "" (allowed). Leading spaces and quotes are skipped."""
    t = text.lstrip(" \t\r\n'\"`")
    if t.startswith("$"):
        return ""          # built at run time: cannot be read here
    if own and re.match(r"status\s*:\s*" + re.escape(own) + r"\s+(ready[\s.'\"`]*$|born-corrupt(?![A-Za-z0-9_-]))",
                        t, re.I):
        return ""
    m = PROGRESS.match(t)
    return m.group(1) if m else ""


def sends(text, env=None, depth=0):
    """Every (to, text, all) bus send in a command text, with the variables assigned before it expanded."""
    env = {} if env is None else env
    out = []
    if depth > 4:
        return out
    for inner in substitutions(text):
        out += sends(inner, dict(env), depth + 1)
    try:
        cmds = commands(text)
    except ValueError:      # unbalanced quotes: bash would refuse it too
        return out
    for words in cmds:
        if words and all(ASSIGN.fullmatch(x) for x in words):
            for x in words:
                m = ASSIGN.fullmatch(x)
                env[m.group(1)] = m.group(2)
            continue
        if words[:1] == ["export"]:
            for x in words[1:]:
                m = ASSIGN.fullmatch(x)
                if m:
                    env[m.group(1)] = m.group(2)
            continue
        w = strip_wrappers(list(words), env)
        if w and os.path.basename(w[0]) in SHELLS and "-c" in w[1:]:
            k = w.index("-c")
            if k + 1 < len(w):
                out += sends(w[k + 1], dict(env), depth + 1)
            continue
        args = sender_args(w)
        if args is None:
            continue
        to, txt, every = options(args)
        if txt is not None:
            out.append((to, expand(txt, env), every))
    return out


def check(command, own):
    """The refusal message for command run by role own, or "" when it passes."""
    if own == TARGET:
        for _to, txt, _every in sends(command):
            if DISPATCH.match(txt.lstrip(" \t\r\n'\"`")):
                return MSG_DISPATCH
        return ""
    if own:
        for to, txt, every in sends(command):
            if to_orchestrator(to, every):
                word = progress_word(txt, own)
                if word:
                    return MSG_PROGRESS.format(word=word, role=own)
    return ""


def main():
    d = json.loads(sys.stdin.read() or "{}")
    if d.get("tool_name") != "Bash":
        return 0
    cmd = (d.get("tool_input") or {}).get("command") or ""
    if not isinstance(cmd, str) or "send.py" not in cmd:
        return 0
    msg = check(cmd, role())
    if not msg:
        return 0
    sys.stderr.write(msg + "\n")
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as e:  # noqa: BLE001 -- fail open: an accident guard must not stop the session; the hook logs it
        sys.stderr.write("%s: %s\n" % (type(e).__name__, e))
        sys.exit(3)
