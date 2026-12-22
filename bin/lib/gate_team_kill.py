"""PreToolUse(Bash) team kill guard; called by bin/hooks/gate-team-kill.sh (stdin = hook payload).
Prints "allow" and exits 0, or prints the refusal and exits 2. The caller refuses on any other outcome.

The rule: a command that names a kill is refused unless its text shows that it cannot hit the running team. Nothing is
expanded or predicted. `kill` passes with literal pids outside the team's process tree, and `tmux kill-*` passes with
-L or -S naming another socket. pkill, killall, fuser -k, a process group, a variable, and a kill inside text that a
shell runs later (bash -c, eval, trap, ssh, a substitution, a heredoc or pipe into a shell) are refused, as is a
variable in such text. A program named by a variable is judged as a shell unless the command first sets it to a literal
path. Limits: docs/ENFORCEMENT.md, "The team kill guard".
"""
import getopt
import json
import os
import re
import shlex
import subprocess
import sys

OPS = ";&|()\n"
SHOWN = {0xE000 + ord(c): c for c in OPS + "'\""}  # the private characters of views()
BY_NAME = {"pkill", "killall", "killall5"}
SHELLS = {"bash", "rbash", "sh", "dash", "zsh", "ksh", "ash", "fish"}
# Programs that give an argument to a shell; for ssh the text does not show whether the host is this one.
LATER = {"trap", "alias", "source", ".", "su", "sg", "runuser", "watch", "flock", "parallel", "script", "ssh"}
# Programs that run what they read on stdin, unless an argument matches.
FED = {"at": r"-\w*[lcdrf]", "batch": r"-\w*f", "crontab": r"-\w*[lre]|[^-]", "su": r"-\w*c|--c"}
# tmux commands that run nothing from their arguments.
TMUX_READS = re.compile(r"(display(-message)?|capture-?p(ane)?|list-\w+|ls\w?|has(-session)?|show[\w-]*|kill[\w-]*)$")
# Programs whose arguments are text, or which act inside a container or on a device.
DATA = {"echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "git", "gh", "man", "which", "type", "whereis", "ls",
        "cat", "head", "tail", "wc", "sed", "awk", "jq", "test", "[", "[[", "docker", "podman", "kubectl",
        "adb", "ps", "pgrep", "pidof"}
# Wrappers, each with its one-letter options that take the next word as a value.
WRAP = {"env": "uC", "sudo": "ugpCDhrtTUR", "nohup": "", "setsid": "", "nice": "n", "ionice": "cnpPu", "command": "",
        "exec": "a", "builtin": "", "timeout": "sk", "stdbuf": "ioe", "xargs": "aEIdLnPs", "time": "fo"}
RUNS = BY_NAME | SHELLS | {"kill", "fuser", "tmux", "eval"}
SHELL_OPTS, SSH_OPTS = "oO", "BbcDEeFIiJLlmOopQRSWw"     # the same for a shell and for ssh
LEAD = {"if", "then", "elif", "else", "while", "until", "do", "{", "!", "coproc"}
END = {"}", "fi", "done", "esac"}
ASSIGN = re.compile(r"\w+(\[[^\]]*\])?\+?=")
PLAIN = re.compile(r"[\w./+@%:,-]+")     # a word the shell leaves as it is written
VERB = re.compile(r"kill(-[a-z]+|w|p)\b")   # tmux kill-server, kill-session, kill-window, kill-pane, killw, killp
_PREFIXES = "|".join(sorted({n[:i] for n in ("server", "session", "window", "pane") for i in range(1, len(n) + 1)}))
KILL = re.compile(rf"(?<![\w.])(?<![^:]-)(?:(?:p?kill|killall5?|killw|killp|kill-(?:{_PREFIXES}))(?![\w-]|\.\w)"
                  r"|fuser\b[^;&|\n]*\s(?:-\w*k|--kill))")
BRACED = re.compile(r"""\$\{(?:[^}"'\\]|\\.)*["']""", re.S)     # a ${...} up to a quote in it
CASE = re.compile(r"(?:[;&|(\n]|\b(?:do|then|else)\b)\s*case\s")
COMMENT = re.compile(r"(?<![^\s;&|()])#")
HEREDOC = re.compile(r"(?<!<)<<(-?)[ \t]*(\\|['\"])?([\w.-]+)['\"]?")
# In a command that also writes or feeds a kill text: a word that can run that text.
RUNNER = re.compile(r"(?:^|[\s;&|(/=\"'`])(?:(?:r?ba|da|z|k|a|fi)?sh|eval|source|xargs|su|chmod|crontab|busybox|parallel"
                    r"|tmux)(?=$|[\s;&|)<>\"'`])|(?:^|[;&|(\n])\s*\.\s")
# Redirections that cannot change which process a kill hits; dropped, so `2>&1` is no separator and no target.
REDIR = re.compile(r"(?:&>>?|\d*>>?|\d*<)\s*/dev/null(?![\w./-])|\d*[<>]&(?:\d+-?|-)")
# The output file of a plain kill, also dropped. Group 1 is the command up to it.
KILL_OUT = re.compile(r"((?:^|[;&|(\n])[ \t]*kill[ \t][^;&|()<>\n'\"]*?)\d*>>?[ \t]*[\w./~+-]+")
ARITH = re.compile(r"\$\(\([\w\s$+*/%=!?:,.-]*\)\)")     # $((n + 1)), without < > & | and parentheses
HIDE = {ord(c): 0xE000 + ord(c) for c in "()"}      # parentheses that shlex is not to split at; SHOWN gives them back
# Variables that no plain assignment sets: the shell's own ($_, $1, BASH_REMATCH) and those of read, mapfile, getopts.
NOT_LITERAL = re.compile(r"\d+|_|BASH_\w+|REPLY|MAPFILE|OPTARG")
NAMEREF = re.compile(r"\b(?:declare|typeset|local)\s+(?:[-+]\w+\s+)*-\w*n")     # declare -n X=Y: $X is the value of Y
# Text before an assignment that can keep it from running in this shell: a subshell, group, substitution, a compound
# command, or a pipe, && or || that the line continues.
NOT_SEQ = re.compile(r"[(){}`]|[|&]\s*$|(?<![\w-])(?:if|then|elif|else|while|until|do|case|for|select|function|coproc)"
                     r"(?![\w-])")
# A pipe (not || or >|) anywhere before: what follows may read it, also inside ( ), { } or a loop.
PIPED = r"(?<![|>])\|(?!\|).*"

BY_PID = "stop your own process by the pid you recorded when you started it, as a number: kill 12345"
ALONE = ("run the kill as a plain command of its own, with a literal pid; if the word is only text, put it in a file "
         "with the Write tool or search for it with the Grep tool")
SOCKET = "name your own tmux server, as it was started: tmux -L <your socket> kill-server"


class Refuse(Exception):
    """what is refused, and the way to do it instead."""


def names_kill(text):
    """True when a kill command is named in text, also one split by quotes, backslashes or a line continuation."""
    return bool(KILL.search(text) or KILL.search(re.sub(r"\\\n|['\"\\]", "", text)))


def quoted(before):
    """True when the end of this part of a line is inside a quoted string, also in its last $(...)."""
    return all(s.count('"') % 2 or s.count("'") % 2 for s in (before, before[before.rfind("$(") + 1:]))


def split_heredocs(text):
    """(text without the heredoc bodies, [(text before the operator, text after it, end word quoted, body lines)])."""
    rest, docs, pending = [], [], []
    for line in text.split("\n"):
        if pending:
            word, tabs, body = pending[0]
            if (line.lstrip("\t") if tabs else line) == word:
                pending.pop(0)
            else:
                body.append(line)
            continue
        out, pos = "", 0
        for m in HEREDOC.finditer(line):
            before = line[:m.start()]
            if before.count("`") % 2 or any(not quoted(before[:h.start()]) for h in COMMENT.finditer(before)):
                raise ValueError("a heredoc in `...` or after a #, which may start a comment")
            if quoted(before):
                continue
            pending.append((m.group(3), m.group(1), []))
            docs.append((before, line[m.end():], bool(m.group(2)), pending[-1][2]))
            out, pos = out + line[pos:m.start()] + " ", m.end()
        rest.append(out + line[pos:])
    if pending:
        raise ValueError("a heredoc without its end")
    return "\n".join(rest), docs


def views(text, q=""):
    """(clean, subs, raws). clean: the text for shlex, without comments and line continuations; quoted operators, and
    quotes inside a "$(...)", are replaced by a private character, so that shlex does not read them. subs: the text of
    every $(...), <(...), >(...) and `...`, single-quoted and escaped characters blanked. raws: the command inside each of
    them as written, for judge() to read as a command of its own. Quotes start anew in each, as in bash. q="<<": the text
    is a heredoc body, where quotes count only inside a substitution."""
    clean, live, raw, subs, raws, stack, i = [], [], [], [], [], [], 0
    end, depth, inner, word = "", 0, False, True      # inner: inside a "$(...)"; word: a new word may start here
    while i < len(text):
        c, two, n = text[i], text[i:i + 2], 1
        if q != "'" and c == "\\" and len(two) == 2:
            if two[1] != "\n":
                clean.append(chr(0xE000 + ord(two[1])) if two[1] in OPS else two)
                live.append(" ")
                raw.append(two)
                word = False
            i += 2
            continue
        if c == "#" and word and not q:
            i = text.find("\n", i) % (len(text) + 1)     # no further line: -1 becomes the end
            continue
        if q == '"' and two == "${" and BRACED.match(text, i):
            raise ValueError("a quote in a quoted ${...}")
        if c == end and (c == "`" or not (q or depth)):
            subs.append("".join(live[stack[-1][-1]:]))
            raws.append("".join(raw[stack[-1][-1]:])[1 if c == "`" else 2:])     # without the opening `, $( or <(
            if q or (c == ")" and CASE.search(subs[-1])):
                raise ValueError("an open quote or a case statement in a substitution")
            q, end, depth, inner, word = *stack.pop()[:4], False
        elif q != "'" and (c == "`" or two == "$(" or (not q and two in ("<(", ">("))):
            stack.append((q, end, depth, inner, len(live)))
            q, end, depth, inner, word = "", "`" if c == "`" else ")", 0, inner or bool(q), True
            n = 1 if c == "`" else 2
        elif c == q or (not q and c in "'\""):
            if c == "'" and text[i - 1:i] == "$" and not q and re.match(r"(?:[^'\\]|\\[^'])*\\'", text[i + 1:]):
                raise ValueError("an escaped quote in $'...'")
            q, word = "" if q else c, False
        elif not q:
            depth += {"(": 1, ")": -1}.get(c, 0)
            word = c in " \t" + OPS
        for c in text[i:i + n]:
            clean.append(chr(0xE000 + ord(c)) if c in OPS and (q or inner) or c in "'\"" and inner else c)
            live.append(" " if q == "'" else c)
            raw.append(c)
        i += n
    if stack:
        raise ValueError("a substitution without its end")
    return "".join(clean), subs, raws


def arith(m):
    """$((...)) as a word of its own is read as 0. Glued to other text it leaves the word unreadable: 4$((2)) is 42."""
    edge = ("", " ", "\t", "\r", *OPS)
    if m.string[m.start() - 1:m.start()] in edge and m.string[m.end():m.end() + 1] in edge:
        return "0"
    return re.sub(r"\s", "", m.group(0)).translate(HIDE)


def commands(clean):
    """The simple commands of the text as word lists, split at newlines and ; & | ( )."""
    clean, n = ARITH.sub(arith, REDIR.sub(" ", clean)), 1
    while n:
        clean, n = KILL_OUT.subn(r"\1 ", clean)
    clean = re.sub(r"&(>>?)", r" \1", clean)       # &> is no separator
    lex = shlex.shlex(clean, posix=True, punctuation_chars=OPS)
    lex.whitespace, lex.whitespace_split, lex.commenters = " \t\r", True, ""
    words = []
    for tok in lex:
        if tok and set(tok) <= set(OPS):
            yield words
            words = []
        else:
            words.append(tok)
    yield words


def takes_value(opt, letters):
    """True when the next word is the value of this option: -u root, -nu root, -euo pipefail; not -uroot."""
    return bool(letters and re.fullmatch(rf"[-+][^{letters}-]*[{letters}]", opt))


def options(args, letters):
    """(the one-letter options in one string, the words after the options)."""
    flags = ""
    while args and args[0] != "--" and re.match(r"[-+].", args[0]):
        opt, args = args[0], args[1:]
        flags += "" if opt.startswith("--") else opt[1:]
        if takes_value(opt, letters) or opt in ("--rcfile", "--init-file"):
            args = args[1:]
    return flags, args[args[:1] == ["--"]:]


def from_stdin(words):
    """True when the words after a shell's options name no script, so that it runs its stdin."""
    return not words or words[0] == "-" or bool(re.match(r"/dev/|\d*>", words[0]))


def run_later(base, text):
    """Refuse text that base gives to a shell when it names a kill or holds a variable, which may hold one."""
    if names_kill(text):
        raise Refuse(f"a kill in text that `{base}` runs", ALONE)
    if re.search(r"[$`]", text):
        raise Refuse(f"a variable or substitution in text that `{base}` runs, beside a kill", ALONE)


def unwrap(words):
    """(the words from the command name on, True when xargs adds words to it). An option value that the table does not
    know is read as the command name; a kill after it is then refused as an argument of an unknown program."""
    xargs = shell = False
    while words:
        if words[0] in LEAD or ASSIGN.match(words[0]):
            words = words[1:]
            continue
        base = os.path.basename(words[0])
        if base not in WRAP:
            break
        xargs, words = xargs or base == "xargs", words[1:]
        while words and (words[0].startswith("-") or ASSIGN.match(words[0])):
            opt = words[0]
            if base == "command" and opt in ("-v", "-V"):
                return [], False
            if base == "env" and re.match(r"-\w*S|--s", opt):
                return ["eval"], False      # env -S splits a string into a command
            shell = shell or (base == "sudo" and re.match(rf"-[^{WRAP[base]}-]*[si]|--(shell|login)$", opt))
            words = words[2:] if takes_value(opt, WRAP[base]) else words[1:]
        if base == "timeout":
            words = words[1:]               # the duration
        if shell:                           # sudo -s and -i give their words, or stdin, to a shell
            return ["bash"] + (["-c", " ".join(words)] if not from_stdin(words) else []), xargs
    return words, xargs


def team_socket():
    """The name of the team's tmux socket: $TEAM_TMUX, else the default that bin/team-env.sh gives it."""
    name = os.environ.get("TEAM_TMUX")
    if not name:
        env_sh = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "team-env.sh")
        with open(env_sh) as f:
            name = re.search(r'^TEAM_TMUX="\$\{TEAM_TMUX:-([\w.-]+)\}"', f.read(), re.M).group(1)
    return name


def socket_paths(name):
    """Where tmux keeps a socket of this name: in $TMUX_TMPDIR, and in /tmp when the server runs without it."""
    dirs = dict.fromkeys([os.environ.get("TMUX_TMPDIR") or "/tmp", "/tmp"])
    return [os.path.join(d, f"tmux-{os.getuid()}", name) for d in dirs]


def same_socket(a, b):
    """True when both paths lead to one socket, also through a symbolic or a hard link."""
    try:
        return os.path.realpath(a) == os.path.realpath(b) or os.path.samefile(a, b)
    except FileNotFoundError:
        return False


def team_servers():
    """The pids of the tmux servers on the team's socket, usually one. Any other answer of tmux raises (refused)."""
    tmux, pids = os.environ.get("TEAM_TMUX_BIN") or "tmux", []
    for path in socket_paths(team_socket()):
        try:
            r = subprocess.run([tmux, "-S", path, "display-message", "-p", "#{pid}"],
                               stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=3)
        except OSError as e:
            raise Refuse(f"tmux cannot be run ({e.strerror}), so the team's processes are not known, and `kill`",
                         "put tmux on the PATH of this session, or name it in TEAM_TMUX_BIN, then " + BY_PID)
        if r.returncode == 0:
            pids.append(int(r.stdout))
        elif not re.search(r"no server running|No such file or directory|Connection refused", r.stderr):
            raise RuntimeError(f"tmux: {r.stderr.strip()}")
    return pids


def ancestry(pid):
    """pid and its ancestors, from /proc/<pid>/stat."""
    out = []
    while pid > 0 and pid not in out:
        out.append(pid)
        try:
            with open(f"/proc/{pid}/stat", errors="replace") as f:
                pid = int(f.read().rsplit(")", 1)[1].split()[1])
        except (FileNotFoundError, ProcessLookupError):
            break
    return out


def check_kill(args, xargs):
    if args[:1] in (["-l"], ["-L"]):
        return
    if args[:1] in (["-s"], ["-n"]) and re.fullmatch(r"\w+", "".join(args[1:2])):
        args = args[2:]
    elif args and re.fullmatch(r"-(\d+|[A-Za-z][\w+-]*)", args[0]):
        args = args[1:]
    if args[:1] == ["--"]:
        args = args[1:]
    if xargs or not args:
        raise Refuse("`kill` with targets that are not in the command text", BY_PID)
    for a in args:
        if re.fullmatch(r"-\d+|0+", a):
            raise Refuse(f"`kill` of a process group ({a})", BY_PID)
        if not re.fullmatch(r"[0-9]+", a):
            raise Refuse(f"`kill` with the target {a.translate(SHOWN)!r}, which is not a literal pid",
                         "find the pid first, then call kill with the number in a second command: kill 12345")
        if int(a) == 1 or int(a) > 4194304:     # the kernel's highest pid; 4294967295 wraps to -1, every process
            raise Refuse(f"`kill` of pid {int(a)}", BY_PID)
    for server in team_servers():
        for a in args:
            if server in ancestry(int(a)) or int(a) in ancestry(server):
                raise Refuse(f"pid {a} belongs to the running team (its tmux server is pid {server})",
                             "a role is stopped with bin/retire-role.sh, a background task of this session with the "
                             "TaskStop tool")


def check_tmux(args, xargs, clean):
    opts, rest = getopt.getopt(args, "2c:CDdf:hlL:NqS:T:uUvV")
    verbs = [a for a in rest if VERB.match(a)]
    text = " ".join([v for o, v in opts if o == "-c"] + [a for a in rest if a not in verbs])
    if names_kill(text):
        raise Refuse("a kill inside text given to tmux, which a shell would run", ALONE)
    if (rest and not PLAIN.fullmatch(rest[0])) or (xargs and not rest):
        raise Refuse("a tmux command this guard cannot read", "write the tmux command name out")
    names = rest[:1] + [b for a, b in zip(rest, rest[1:]) if a.translate(SHOWN).endswith(";")]
    if not names or not all(map(TMUX_READS.match, names)):
        run_later("tmux", text)
    if not verbs:
        return
    sockets = [(o, v) for o, v in opts if o in ("-L", "-S")]
    if not sockets:
        raise Refuse(f"`tmux {verbs[0]}` without -L or -S", SOCKET)
    team = team_socket()
    for o, v in sockets:
        if not PLAIN.fullmatch(v) or (o == "-L" and "/" in v) or (o == "-S" and not v.startswith("/")):
            raise Refuse(f"`tmux {verbs[0]}` on a socket that is not literal ({v.translate(SHOWN)})", SOCKET)
        if o == "-L" and "TMUX_TMPDIR" in clean:
            raise Refuse(f"`tmux {verbs[0]}` with -L beside TMUX_TMPDIR, which moves the socket",
                         "name the socket by its path: tmux -S <path> kill-server")
        paths = socket_paths(v) if o == "-L" else [v]
        if v == team or any(same_socket(a, b) for a in paths for b in socket_paths(team)):
            raise Refuse(f"`tmux {verbs[0]}` on the team's own socket ({team})",
                         "the team as a whole is stopped with bin/stop-team.sh, one role with bin/retire-role.sh")


def set_before(name, clean):
    """True when a plain assignment name=value, a command of its own, comes before the first $name and nothing before
    it can keep it from running in this shell (NOT_SEQ)."""
    m = re.search(rf"(?<![^;\n])[ \t]*{name}=[^\s;&|()]*[ \t]*(?=$|[;\n]|&&|\|\|)", clean)
    use = re.search(rf"\$(?:{name}\b|\{{{name}\}})", clean)
    return bool(m and use and m.end() <= use.start() and not NOT_SEQ.search(clean[:m.start()]))


def program_variable(word, line, clean):
    """How the program name $X or ${X} is judged: "path" when a plain assignment sets X before its use (set_before),
    "shell" when none does and its value is not known, None when it cannot be read. None also when a value the text
    gives X is not a literal path of a program that runs or wraps no other, when X stands in the text other than as $X
    and X=, when X is in NOT_LITERAL or a nameref is declared, and for a "shell" whose arguments (line) name a kill."""
    m = re.fullmatch(r"\$(?:(\w+)|\{(\w+)\})", word)
    name = m and (m.group(1) or m.group(2))
    if not name or NOT_LITERAL.fullmatch(name) or NAMEREF.search(clean):
        return None
    rest = re.sub(rf"\$(?:{name}\b|\{{{name}\}})", "", clean)
    for v in re.findall(rf"(?<!\w){name}=(\S*?)(?=[\s;&|)]|$)", rest):
        v = re.sub(r"^\$(HOME\b|\{HOME\})", "", re.sub(r"""^(["'])(.*)\1$""", r"\2", v))
        if not PLAIN.fullmatch(v) or os.path.basename(v) in RUNS | LATER | FED.keys() | WRAP.keys():
            return None
    if re.search(rf"\b{name}\b(?!=)", rest):
        return None
    if set_before(name, clean):
        return "path"
    return None if names_kill(line) else "shell"


def unread(word):
    """The refusal of a program name that this guard cannot read."""
    return Refuse(f"a kill in a command that also runs {word!r}, a name this guard cannot read",
                  "write that command name out, or " + ALONE)


def shell_var(clean):
    """The first program of the text that is a variable judged as a shell (program_variable), else None."""
    for words in commands(clean):
        words = unwrap(words)[0]
        if words and program_variable(words[0], "", clean) == "shell":
            return words[0]
    return None


def check(words, clean):
    """Raise Refuse unless the simple command is harmless. The command text names a kill somewhere (main checked)."""
    words, xargs = unwrap(words)
    if not words or words[0] in END:
        return
    base, args = os.path.basename(words[0]), words[1:]
    line = " ".join(args)
    if not base:
        return      # no program: the rest of a word after an unquoted $(...), as in a$(b)/ c
    if base not in ("[", "[[") and not PLAIN.fullmatch(base):
        how = program_variable(words[0], line, clean)
        if how == "shell":      # judged as a shell; after a pipe or under xargs it may read the kill as any program
            try:
                check(["sh"] + args, clean)
            except Refuse:
                how = None
            if xargs or re.search(PIPED + re.escape(words[0]) + r"(?!\w)", clean, re.S):
                how = None
        if not how:
            raise unread(words[0])
    if base in BY_NAME or (base == "fuser" and any(re.match(r"-\w*k|--k", a) for a in args)):
        raise Refuse(f"`{base}`{' -k' if base == 'fuser' else ''} picks its targets when it runs, and the team's "
                     "processes can be among them", BY_PID)
    if base == "kill":
        return check_kill(args, xargs)
    if base == "tmux":
        return check_tmux(args, xargs, clean)
    if base == "eval":
        raise Refuse(f"a kill in text that `{base}` runs", ALONE)
    if base in LATER:
        run_later(base, line)
    fed = base in FED and ("-" in args or not any(re.match(FED[base], a) for a in args))
    if base == "ssh":
        remote = options(options(args, SSH_OPTS)[1][1:], SSH_OPTS)[1]
        fed = from_stdin(remote)
        for w in () if fed else commands(views(" ".join(remote).translate(SHOWN))[0]):
            check(w, clean)
    if base in SHELLS:
        flags, rest = options(args, SHELL_OPTS)
        if "c" in flags or any(a.startswith("<<<") for a in args):
            run_later(base, line if names_kill(line) or "c" not in flags else "".join(rest[:1]))
        fed = xargs or "s" in flags or ("c" not in flags and from_stdin(rest))
    if fed:
        raise Refuse(f"a kill in a command that also feeds text to `{base}`", ALONE)
    if base in ("echo", "printf") and names_kill(line) and any(re.match(r"\d*>", a) for a in args):
        if RUNNER.search(clean):
            raise Refuse("a kill written to a file in a command that also runs a shell", ALONE)
        var = shell_var(clean)
        if var:
            raise unread(var)
    if base not in DATA and names_kill(line):
        hit = next((a for a in args if os.path.basename(a) in RUNS), None)
        if hit:
            raise Refuse(f"`{hit}` as an argument of `{base}`, which may run it", ALONE)


def judge_inside(raws):
    """A kill that a substitution names only in quoted text, as in "$(bash -c 'kill 123')": its command is judged as if
    it ran on its own, so the rules for bash -c, eval, ssh and a pipe into a shell apply inside it too."""
    for text in raws:
        if names_kill(text):
            judge(text)


def judge(text):
    """Raise Refuse unless every kill named in the command text is shown harmless."""
    rest, docs = split_heredocs(text)
    for before, after, literal, body in docs:
        body = "\n".join(body)
        if not literal:
            body = re.sub(r"\\\n", "", body)
        if not names_kill(body):
            continue
        own = re.split(r"[;&|]", before)[-1].split()
        message = own[:1] in (["git"], ["gh"])      # the body is a commit message or a PR text
        if RUNNER.search(" ".join(own) + " " + after) or after.rstrip()[-1:] in ("\\", "|") \
                or (RUNNER.search(rest) and not message):
            raise Refuse("a kill in a heredoc, in a command that also runs a shell", ALONE)
        if not literal:
            _, subs, raws = views(body, "<<")
            if any(map(names_kill, subs)):
                raise Refuse("a kill inside a substitution in a heredoc", ALONE)
            judge_inside(raws)
        var = None if message else shell_var(views(rest)[0])
        if var:
            raise unread(var)
    clean, subs, raws = views(rest)
    if any(map(names_kill, subs)):
        raise Refuse("a kill inside a command or process substitution", ALONE)
    judge_inside(raws)
    for words in commands(clean):
        check(words, clean)


def main():
    d = json.loads(sys.stdin.read())
    if d.get("tool_name") == "Bash":
        text, what = d["tool_input"]["command"], ""
        try:
            if names_kill(text):
                judge(text)
        except (ValueError, getopt.GetoptError) as e:
            what, instead = f"a kill in shell text this guard cannot parse ({e})", ALONE
        except Refuse as e:
            what, instead = e.args
        if what:
            print(f"BLOCKED (team kill guard): {what}. Instead: {instead}. Nothing in this Bash call was run.")
            return 2
    print("allow")
    return 0


if __name__ == "__main__":
    sys.exit(main())
