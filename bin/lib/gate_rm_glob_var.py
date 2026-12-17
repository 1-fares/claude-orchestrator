"""PreToolUse(Bash) no-wildcard-rm guard; called by bin/hooks/gate-rm-glob-var.sh (stdin = hook payload).
Exit 2 blocks (reason on stderr); exit 0 allows; exit 3 = the check could not run (why on stderr), which the hook
allows and logs. A seatbelt against accidental cleanup, not a sandbox (gaps: docs/ENFORCEMENT.md)."""
import json, re, shlex, sys

RULING = ("BLOCKED (no-wildcard-rm ruling, operator 2026-10-17): {what}. A wildcard or variable in a removal path "
          "matches whatever is there at run time: on 2026-10-17 a sub-agent's `rm -rf /tmp/tmp.*` deleted two live "
          "pre-push gate files and a push went out unverified. Instead: move it aside (mv <exact path> "
          "<exact path>.moved-aside-$(date +%F)), or leave it and report the leftover. Name exact literal paths.")
WRAP = {"command", "sudo", "doas", "nohup", "time", "exec", "nice", "stdbuf", "builtin", "env", "timeout",
        "ionice", "setsid", "flock", "chrt", "taskset", "unbuffer"}
# Wrapper options whose value is the next word (`sudo -u root rm` runs rm, not `root`), and wrappers
# that take one operand before the command (`flock <file> rm`, `taskset <mask> rm`).
# `--opt=value` is one word and needs no entry.
WRAP_ARG = {"sudo": {"-u", "-g", "-h", "-p", "-C", "-D", "-r", "-t", "-U", "-T", "-R", "--user", "--group", "--host",
                     "--prompt", "--close-from", "--chdir", "--chroot", "--role", "--type", "--other-user",
                     "--command-timeout"},
            "doas": {"-u", "-C"}, "env": {"-u", "-C", "--unset", "--chdir"},
            "timeout": {"-s", "-k", "--signal", "--kill-after"},
            "flock": {"-w", "-E", "--wait", "--timeout", "--conflict-exit-code"},
            "ionice": {"-c", "-n", "-p", "-P", "-u", "--class", "--classdata", "--pid", "--pgid", "--uid"},
            "nice": {"-n", "--adjustment"}, "stdbuf": {"-i", "-o", "-e", "--input", "--output", "--error"},
            "time": {"-f", "-o", "--format", "--output"}, "exec": {"-a"}}
WRAP_OPERAND = {"flock", "taskset"}
KEYWORDS = {"do", "then", "else", "elif", "if", "{", "!", "while", "until", "done", "fi"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh"}
REMOVERS = {"rm", "unlink"}
DYNAMIC = re.compile(r"[*?\[$`]")
INTERP = {"python", "python3", "perl", "ruby", "node"}
INTERP_DEL = re.compile(r"rmtree|os\.remove|os\.unlink|\bunlink\b|rm_rf|fs\.rm|rmSync|unlinkSync|\.unlink\(|remove_dir_all|FileUtils\.rm|File\.delete")
INTERP_DYN = re.compile(r"glob|[*?$]|readdir|listdir|scandir|iterdir|\bwalk|forEach|\bfor\b")
interp_bodies = []   # code fed to an interpreter by heredoc, here-string or pipe
RAW_RM = re.compile(r"(^|[\s;&|(`'\"/\\])(rm|unlink)(\s|$)|-delete\b")
HEREDOC = re.compile(r"(?<!<)<<(-?)[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")
NESTED = "\ue000"   # stands for a `"` inside a "$(...)", which shlex would read as the end of the outer quote

try:
    d = json.loads(sys.stdin.read() or "{}")
    cmd = (d.get("tool_input") or {}).get("command") or ""
    if d.get("tool_name") != "Bash" or not isinstance(cmd, str):
        sys.exit(0)
except Exception as e:
    print(f"{type(e).__name__}: {e}", file=sys.stderr)
    sys.exit(3)
hits = []

def strip_comments(text, nested):
    """Drop shell comments the way bash does: `#` starts one only at the start of a word and
    outside quotes. shlex would cut at ANY unquoted `#`, so `rm -rf /tmp/a#*` lost its glob and
    read as a literal path, while bash removes everything the glob matches.
    Returns (text, subs). With nested, quotes start anew inside a "$(...)" or a "`...`", which shlex
    does not know: a `"` in there becomes NESTED, and subs holds the text of each one, for scan().
    Without it, a quoted substitution is one quoted string and subs is empty."""
    out, subs, stack, i, n = [], [], [], 0, len(text)
    q, end, depth, start = None, "", 0, 0   # the open quote, or None; the quoted substitution around it
    while i < n:
        c, two = text[i], text[i:i + 2]
        if c == "\\" and q != "'" and i + 1 < n:
            out.append(c); out.append(text[i + 1]); i += 2; continue
        if c == "#" and not q and (not out or out[-1] in " \t\n;&|("):
            while i < n and text[i] != "\n": i += 1
            continue
        if stack and c == end and (c == "`" or not (q or depth)):
            if len(stack) == 1: subs.append(text[start:i])   # scan() finds the ones inside it
            q, end, depth, start = stack.pop()
        elif nested and q == '"' and (c == "`" or two == "$("):
            stack.append((q, end, depth, start))
            if c == "$": out.append(c); i += 1; c = "("
            q, end, depth, start = None, "`" if c == "`" else ")", 0, i + 1
        elif c == q: q = None
        elif not q and c in "'\"": q = c
        elif not q: depth += {"(": 1, ")": -1}.get(c, 0)
        out.append(NESTED if c == '"' and stack else c); i += 1
    if stack: raise ValueError("a substitution without its end")
    return "".join(out), subs


def join_continuations(text):
    """Remove backslash-newline, as bash does while it reads a token. Without this a removal
    wrapped over two lines (the backslash ending the first) split into two segments: the first
    carried no path and the second did not open with a remover, so its path was never judged.
    Only the backslash-newline goes: the next line's indentation stays a separator, so `rm\\` + newline +
    `  -rf /tmp/*` reads `rm  -rf /tmp/*`, not the non-command `rm-rf`. A backslash that is itself
    escaped (`x\\\\` + newline) is a literal character, and its newline still ends the command."""
    return re.sub(r"(?<!\\)((?:\\\\)*)\\\n", r"\1", text)


def segments(text):
    # text as strip_comments returns it
    lex = shlex.shlex(text, posix=True, punctuation_chars=";&|()\n")
    lex.whitespace = " \t\r"; lex.whitespace_split = True
    lex.commenters = ""   # comments are already gone; a bare `#` in a path is data
    segs, cur = [], []
    for t in lex:
        if t and set(t) <= set(";&|()\n"):
            if cur: segs.append(cur); cur = []
        else:
            cur.append(t.replace(NESTED, '"'))
    if cur: segs.append(cur)
    return segs

def heredocs(text):
    # A heredoc body is data (a file being written) unless a shell or an interpreter reads it.
    # Returns (text, bodies): the text without heredoc bodies and their end lines, and the body of each
    # heredoc a shell reads, which scan() reads as a script of its own. Left in the text, an apostrophe
    # in a body opened a quote there, and two such bodies hid what stood between them as quoted text.
    out, pending, bodies = [], [], []
    for line in text.split("\n"):
        if pending:
            delim, tabs, body = pending[0]
            if (line.lstrip("\t") if tabs else line) == delim: pending.pop(0)
            elif body is not None: body.append(line)
            continue
        out.append(line)
        for m in HEREDOC.finditer(line):
            words = [w for w in re.split(r"[\s;&|(]+", line[:m.start()]) if w and not w.startswith("-")]
            reader = words[-1].rsplit("/", 1)[-1] if words else ""
            body = None
            if reader in SHELLS:
                body = []; bodies.append(body)
            elif reader in INTERP or re.match(r"^python3?\.[0-9]+$", reader):
                body = []; interp_bodies.append(body)
            pending.append((m.group(3), m.group(1) == "-", body))
    return "\n".join(out), ["\n".join(b) for b in bodies]

def skip_wrapper(s):
    # s[0] is a wrapper: return s from the command it runs (options, their values, VAR=value,
    # durations and the wrapper's operand skipped), or [] when there is none.
    w = s[0].rsplit("/", 1)[-1]; operand = w in WRAP_OPERAND; k = 1
    while k < len(s):
        t = s[k]
        if w == "flock" and t in ("-c", "--command"):
            return ["sh", "-c"] + s[k + 1:k + 2]   # flock runs the string with sh -c
        if w == "env" and (t in ("-S", "--split-string") or t.startswith(("--split-string=", "-S"))):
            # env -S splits its value into words and runs them; re-read them as env's arguments.
            if t in ("-S", "--split-string"):
                if k + 1 >= len(s): return []
                v, rest = s[k + 1], s[k + 2:]
            else:
                v, rest = (t.split("=", 1)[1] if t.startswith("--") else t[2:]), s[k + 1:]
            try: words = shlex.split(v)
            except ValueError: words = v.split()
            return ["env"] + words + rest
        if t in WRAP_ARG.get(w, ()): k += 2; continue
        if t.startswith("-"): k += 1; continue
        if operand: operand = False; k += 1; continue
        if "=" in t or re.match(r"^[0-9.]+[smhd]?$", t): k += 1; continue
        return s[k:]
    return []

def paths(args):
    out, opts = [], True
    for a in args:
        if opts and a == "--": opts = False; continue
        if opts and a.startswith("-") and len(a) > 1: continue
        out.append(a)
    return out

def scan(text, depth=0, nested=True):
    # nested: read quotes inside a quoted substitution as bash does (strip_comments). Where that reading
    # cannot place a quote, the text is read without it, as one quoted string.
    if depth > 4: return
    text, bodies = heredocs(text)
    for b in bodies: scan(b, depth, nested)
    for m in re.finditer(r"`([^`]*)`|\$\(([^()]*)\)", text):
        scan(m.group(1) or m.group(2) or "", depth + 1, nested)
    segs = None
    for mode in ((True, False) if nested else (False,)):
        try:
            flat, subs = strip_comments(join_continuations(text), mode)
            segs = segments(flat)
            break
        except ValueError:
            pass
    if segs is None:
        # Unparseable (e.g. $'...' ANSI-C quoting) but bash may still run it: refuse any removal in it.
        if RAW_RM.search(text): hits.append("a command this guard cannot parse that contains rm, unlink or -delete")
        return
    for s in subs: scan(s, depth + 1, nested)
    def unwrap(sg):
        # Leading keywords, VAR=value assignments and wrappers (`sudo bash`, `timeout 5 bash`)
        # are not the command: strip them before asking what the command IS.
        s2 = list(sg)
        while s2 and s2[0] in KEYWORDS: s2 = s2[1:]
        while s2 and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", s2[0]): s2 = s2[1:]
        while s2 and s2[0].rsplit("/", 1)[-1] in WRAP: s2 = skip_wrapper(s2)
        return s2

    def reader_of(sg, names):
        # The segment is a bare reader (`| bash`, `| sudo bash`, `| python3`) when, after the
        # wrappers, its command is one of `names` and it is given no non-option argument.
        s2 = unwrap(sg)
        if not s2: return ""
        b = s2[0].rsplit("/", 1)[-1]
        ok = b in names or (names is INTERP and re.match(r"^python3?\.[0-9]+$", b))
        return b if ok and not any(not t.startswith("-") for t in s2[1:]) else ""

    if any(reader_of(sg, SHELLS) for sg in segs[1:]):
        # `... | bash`: the shell runs whatever earlier segments print; removal text fed to it is refused.
        fed = " ".join(t for sg in segs if not reader_of(sg, SHELLS) for t in sg)
        if RAW_RM.search(fed): hits.append("removal text piped into a shell")
    for i, sg in enumerate(segs):
        if i and reader_of(sg, INTERP):
            # `... | python3`: the interpreter runs what earlier segments print.
            interp_bodies.append([" ".join(t for x in segs[:i] for t in x)])
    for s in segs:
        while s and s[0] in KEYWORDS: s = s[1:]
        while s and re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", s[0]): s = s[1:]
        while s and s[0].rsplit("/", 1)[-1] in WRAP: s = skip_wrapper(s)
        if not s: continue
        if s[0].rsplit("/", 1)[-1] == "xargs":   # after the wrappers: `sudo xargs rm` is xargs too
            j = next((k for k, t in enumerate(s[1:], 1) if t.rsplit("/", 1)[-1] in REMOVERS), None)
            if j: hits.append(f"`xargs {s[j]}` removes paths read at run time")
            continue
        base = s[0].rsplit("/", 1)[-1]
        if base in SHELLS:
            for k, t in enumerate(s[1:-1], 1):
                if t == "<<<" and RAW_RM.search(s[k + 1]): hits.append("removal text here-stringed into a shell")
                if t == "-c" or (t.startswith("-") and not t.startswith("--") and "c" in t):
                    scan(s[k + 1], depth + 1, nested); break
            continue
        if base in INTERP or re.match(r"^python3?\.[0-9]+$", base):
            for k, t in enumerate(s[1:-1], 1):
                if t == "<<<": interp_bodies.append([s[k + 1]])
                if t in ("-c", "-e", "-E") or (base == "perl" and t.startswith("-") and "e" in t):
                    if INTERP_DEL.search(s[k + 1]) and INTERP_DYN.search(s[k + 1]):
                        hits.append(f"`{base}` inline code deleting a globbed or variable path")
                    break
            continue
        if base == "eval":
            scan(" ".join(s[1:]), depth + 1, nested); continue
        if base in REMOVERS:
            bad = [p for p in paths(s[1:]) if DYNAMIC.search(p)]
            if bad: hits.append(f"`{base}` with {bad[0]!r} in the path")
        elif base == "find":
            deletes = "-delete" in s or any(t in ("-exec", "-execdir", "-ok", "-okdir") and unwrap(s[k + 1:])
                                             and unwrap(s[k + 1:])[0].rsplit("/", 1)[-1] in REMOVERS
                                             for k, t in enumerate(s))
            bad = [t for t in s[1:] if DYNAMIC.search(t) and t not in ("{}", "{}+")]
            if deletes and bad: hits.append(f"`find ... -delete` with {bad[0]!r} in a path or name")

try:
    # Two readings; a removal either one finds is refused. The nested reading can pair quotes that bash
    # does not (`$'it\'s'` in a quoted substitution); the plain one ends a quoted substitution at the first
    # `"` inside it.
    scan(cmd)
    scan(cmd, nested=False)
    for body in interp_bodies:
        text = "\n".join(body)
        if INTERP_DEL.search(text) and INTERP_DYN.search(text):
            hits.append("interpreter code (heredoc, here-string or pipe) deleting a globbed or listed path")
except Exception as e:
    print(f"{type(e).__name__}: {e}", file=sys.stderr)
    sys.exit(3)
if hits:
    print(RULING.format(what=hits[0]), file=sys.stderr)
    sys.exit(2)
sys.exit(0)
# end of gate_rm_glob_var.py
