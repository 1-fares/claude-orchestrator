"""PreToolUse(Bash) team kill guard; called by bin/hooks/gate-team-kill.sh (stdin = hook payload).
Prints "allow" and exits 0, or prints the refusal and exits 2. The caller refuses on any other outcome.

The rule: a command that names a kill is refused unless its text shows that it cannot hit the running team. Nothing is
expanded or predicted. `kill` passes with literal pids outside the team's process tree, and `tmux kill-*` passes with
-L or -S naming another socket. pkill, killall, fuser -k, a process group, a variable, and a kill inside text that a
shell runs later (bash -c, eval, trap, a substitution, a heredoc or pipe into a shell) are refused. Limits:
docs/ENFORCEMENT.md, "The team kill guard".
"""
import getopt
import json
import os
import re
import shlex
import subprocess
import sys

OPS = ";&|()\n"
BY_NAME = {"pkill", "killall", "killall5"}
SHELLS = {"bash", "rbash", "sh", "dash", "zsh", "ksh", "ash", "fish"}
# Programs that give an argument to a shell; for ssh the text does not show whether the host is this one.
LATER = {"trap", "alias", "source", ".", "su", "sg", "runuser", "watch", "flock", "parallel", "script", "ssh"}
# Programs whose arguments are text, or which act inside a container or on a device.
DATA = {"echo", "printf", "grep", "egrep", "fgrep", "rg", "ag", "git", "gh", "man", "which", "type", "whereis", "ls",
        "cat", "head", "tail", "wc", "sed", "awk", "jq", "test", "[", "[[", "docker", "podman", "kubectl",
        "adb"}
# Wrappers, each with its one-letter options that take the next word as a value.
WRAP = {"env": "uC", "sudo": "ugpCDhrtTUR", "nohup": "", "setsid": "", "nice": "n", "ionice": "cnpPu", "command": "",
        "exec": "a", "builtin": "", "timeout": "sk", "stdbuf": "ioe", "xargs": "aEIdLnPs", "time": "fo"}
LEAD = {"if", "then", "elif", "else", "while", "until", "do", "{", "!", "coproc"}
END = {"}", "fi", "done", "esac"}
ASSIGN = re.compile(r"\w+(\[[^\]]*\])?\+?=")
PLAIN = re.compile(r"[\w./+@%:,-]+")     # a word the shell leaves as it is written
VERB = re.compile(r"kill(-[a-z]+|w|p)\b")   # tmux kill-server, kill-session, kill-window, kill-pane, killw, killp
_PREFIXES = "|".join(sorted({n[:i] for n in ("server", "session", "window", "pane") for i in range(1, len(n) + 1)}))
KILL = re.compile(rf"(?<![\w.])(?<![^:]-)(?:(?:p?kill|killall5?|killw|killp|kill-(?:{_PREFIXES}))(?![\w-]|\.\w)"
                  r"|fuser\b[^;&|\n]*\s(?:-\w*k|--kill))")
HEREDOC = re.compile(r"(?<!<)<<(-?)[ \t]*(\\|['\"])?([\w.-]+)['\"]?")
# In a command that also writes or feeds a kill text: a word that can run that text.
RUNNER = re.compile(r"(?:^|[\s;&|(/=\"'`])(?:(?:r?ba|da|z|k|a|fi)?sh|eval|source|xargs|su|chmod|crontab|busybox|parallel"
                    r"|tmux)(?=$|[\s;&|)<>\"'`])|(?:^|[;&|(\n])\s*\.\s")
# Redirections that cannot change which process a kill hits; dropped, so `2>&1` is no separator and no target.
REDIR = re.compile(r"(?:&>>?|\d*>>?|\d*<)\s*/dev/null(?![\w./-])|\d*[<>]&(?:\d+-?|-)")

BY_PID = "stop your own process by the pid you recorded when you started it, as a number: kill 12345"
ALONE = ("run the kill as a plain command of its own, with a literal pid; if the word is only text, put it in a file "
         "with the Write tool or search for it with the Grep tool")
SOCKET = "name your own tmux server, as it was started: tmux -L <your socket> kill-server"


class Refuse(Exception):
    """what is refused, and the way to do it instead."""


def names_kill(text):
    """True when a kill command is named in text, also one split by quotes, backslashes or a line continuation."""
    return bool(KILL.search(text) or KILL.search(re.sub(r"\\\n|['\"\\]", "", text)))


def odd_quotes(s):
    return s.count('"') % 2 or s.count("'") % 2


def split_heredocs(text):
    """(text without the heredoc bodies, [(text before the operator, text after it, quoted, body lines)])."""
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
            if odd_quotes(before) and odd_quotes(before[before.rfind("$(") + 1:]):
                continue     # `<<` inside a quoted string
            pending.append((m.group(3), m.group(1), []))
            docs.append((before, line[m.end():], bool(m.group(2)), pending[-1][2]))
            out, pos = out + line[pos:m.start()] + " ", m.end()
        rest.append(out + line[pos:])
    if pending:
        raise ValueError("a heredoc without its end")
    return "\n".join(rest), docs


def views(text):
    """(text without comments and line continuations, quoted operators replaced by a private character so that shlex
    does not split there; the same with single-quoted and escaped text blanked, for the substitutions)."""
    clean, live, q, i = [], [], "", 0
    while i < len(text):
        c = text[i]
        if q != "'" and c == "\\" and i + 1 < len(text):
            n = text[i + 1]
            if n != "\n":
                clean.append(chr(0xE000 + ord(n)) if n in OPS else c + n)
                live.append(" ")
            i += 2
            continue
        if c == "#" and not q and (not clean or clean[-1] in list(" \t\n;&|(")):
            i = text.find("\n", i)
            if i < 0:
                break
            continue
        if c == q:
            q = ""
        elif not q and c in "'\"":
            if c == "'" and text[i - 1:i] == "$" and re.match(r"(?:[^'\\]|\\[^'])*\\'", text[i + 1:]):
                raise ValueError("an escaped quote in $'...'")
            q = c
        clean.append(chr(0xE000 + ord(c)) if q and c in OPS else c)
        live.append(" " if q == "'" else c)
        i += 1
    return "".join(clean), "".join(live)


def substitutions(live):
    """The text inside every $(...), <(...), >(...) and `...`; one without its end runs to the end of the text."""
    out = live.split("`")[1::2]
    for m in re.finditer(r"[$<>]\(", live):
        depth, j = 1, m.end()
        while j < len(live) and depth:
            depth += {"(": 1, ")": -1}.get(live[j], 0)
            j += 1
        out.append(live[m.end():j])
    return out


def commands(clean):
    """The simple commands of the text as word lists, split at newlines and ; & | ( )."""
    lex = shlex.shlex(REDIR.sub(" ", clean), posix=True, punctuation_chars=OPS)
    lex.whitespace, lex.whitespace_split, lex.commenters = " \t\r", True, ""
    words = []
    for tok in lex:
        if tok and set(tok) <= set(OPS):
            yield words
            words = []
        else:
            words.append(tok)
    yield words


def unwrap(words):
    """(the words from the command name on, True when xargs adds words to it). An option value that the table does not
    know is read as the command name; a kill after it is then refused as an argument of an unknown program."""
    xargs = False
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
            words = words[2:] if len(opt) == 2 and opt[1] in WRAP[base] else words[1:]
        if base == "timeout":
            words = words[1:]               # the duration
    return words, xargs


def team_socket():
    """The name of the team's tmux socket: $TEAM_TMUX, else the default that bin/team-env.sh gives it."""
    name = os.environ.get("TEAM_TMUX")
    if not name:
        env_sh = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "team-env.sh")
        with open(env_sh) as f:
            name = re.search(r'^TEAM_TMUX="\$\{TEAM_TMUX:-([\w.-]+)\}"', f.read(), re.M).group(1)
    return name


def socket_path(name):
    return os.path.join(os.environ.get("TMUX_TMPDIR") or "/tmp", f"tmux-{os.getuid()}", name)


def team_server():
    """The pid of the team's tmux server, None when there is none. Any other answer of tmux raises (refused)."""
    tmux = os.environ.get("TEAM_TMUX_BIN") or "tmux"
    try:
        r = subprocess.run([tmux, "-L", team_socket(), "display-message", "-p", "#{pid}"],
                           stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=4)
    except FileNotFoundError:
        return None
    if r.returncode and re.search(r"no server running|No such file or directory|Connection refused", r.stderr):
        return None
    if r.returncode:
        raise RuntimeError(f"tmux: {r.stderr.strip()}")
    return int(r.stdout)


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
            raise Refuse(f"`kill` with the target {a!r}, which is not a literal pid",
                         "find the pid first, then call kill with the number in a second command: kill 12345")
        if int(a) == 1 or int(a) > 4194304:     # the kernel's highest pid; 4294967295 wraps to -1, every process
            raise Refuse(f"`kill` of pid {int(a)}", BY_PID)
    server = team_server()
    for a in args if server else ():
        if server in ancestry(int(a)) or int(a) in ancestry(server):
            raise Refuse(f"pid {a} belongs to the running team (its tmux server is pid {server})",
                         "a role is stopped with bin/retire-role.sh, a background task of this session with the "
                         "TaskStop tool")


def check_tmux(args, xargs):
    opts, rest = getopt.getopt(args, "2c:CDdf:hlL:NqS:T:uUvV")
    verbs = [a for a in rest if VERB.match(a)]
    if names_kill(" ".join([v for o, v in opts if o == "-c"] + [a for a in rest if a not in verbs])):
        raise Refuse("a kill inside text given to tmux, which a shell would run", ALONE)
    if (rest and not PLAIN.fullmatch(rest[0])) or (xargs and not rest):
        raise Refuse("a tmux command this guard cannot read", "write the tmux command name out")
    if not verbs:
        return
    sockets = [(o, v) for o, v in opts if o in ("-L", "-S")]
    if not sockets:
        raise Refuse(f"`tmux {verbs[0]}` without -L or -S", SOCKET)
    team = team_socket()
    for o, v in sockets:
        if not PLAIN.fullmatch(v) or (o == "-L" and "/" in v) or (o == "-S" and not v.startswith("/")):
            raise Refuse(f"`tmux {verbs[0]}` on a socket that is not literal ({v})", SOCKET)
        path = socket_path(v) if o == "-L" else v
        if v == team or os.path.realpath(path) == os.path.realpath(socket_path(team)):
            raise Refuse(f"`tmux {verbs[0]}` on the team's own socket ({team})",
                         "the team as a whole is stopped with bin/stop-team.sh, one role with bin/retire-role.sh")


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
        raise Refuse(f"a kill in a command that also runs {words[0]!r}, a name this guard cannot read",
                     "write that command name out, or " + ALONE)
    if base in BY_NAME or (base == "fuser" and any(re.match(r"-\w*k|--k", a) for a in args)):
        raise Refuse(f"`{base}`{' -k' if base == 'fuser' else ''} picks its targets when it runs, and the team's "
                     "processes can be among them", BY_PID)
    if base == "kill":
        return check_kill(args, xargs)
    if base == "tmux":
        return check_tmux(args, xargs)
    if base == "eval" or (base in LATER and names_kill(line)):
        raise Refuse(f"a kill in text that `{base}` runs", ALONE)
    if base in SHELLS:
        script = next((a for a in args if not a.startswith("-")), "/dev/stdin")
        if names_kill(line) and any(re.fullmatch(r"-\w*c\w*|<<<.*", a, re.S) for a in args):
            raise Refuse(f"a kill in text that `{base}` runs", ALONE)
        if xargs or "-s" in args or script.startswith("/dev/"):
            raise Refuse(f"a kill in a command that also feeds text to `{base}`", ALONE)
    if base in ("echo", "printf") and names_kill(line) and any(re.match(r"\d*>", a) for a in args) \
            and RUNNER.search(clean):
        raise Refuse("a kill written to a file in a command that also runs a shell", ALONE)
    if base not in DATA and names_kill(line):
        runs = BY_NAME | SHELLS | {"kill", "fuser", "tmux", "eval"}
        hit = next((a for a in args if os.path.basename(a) in runs), None)
        if hit:
            raise Refuse(f"`{hit}` as an argument of `{base}`, which may run it", ALONE)


def judge(text):
    """Raise Refuse unless every kill named in the command text is shown harmless."""
    rest, docs = split_heredocs(text)
    for before, after, quoted, body in docs:
        body = "\n".join(body)
        if not quoted:
            body = re.sub(r"\\\n", "", body)
        if not names_kill(body):
            continue
        own = re.split(r"[;&|]", before)[-1].split()
        message = own[:1] in (["git"], ["gh"])      # the body is a commit message or a PR text
        if RUNNER.search(" ".join(own) + " " + after) or after.rstrip()[-1:] in ("\\", "|") \
                or (RUNNER.search(rest) and not message):
            raise Refuse("a kill in a heredoc, in a command that also runs a shell", ALONE)
        if not quoted and any(names_kill(s) for s in substitutions(re.sub(r"\\.", "  ", body))):
            raise Refuse("a kill inside a substitution in a heredoc", ALONE)
    clean, live = views(rest)
    if any(names_kill(s) for s in substitutions(live)):
        raise Refuse("a kill inside a command or process substitution", ALONE)
    for words in commands(clean):
        check(words, clean)


def main():
    d = json.loads(sys.stdin.read())
    if d.get("tool_name") == "Bash":
        text = d["tool_input"]["command"]
        try:
            if names_kill(text):
                judge(text)
        except (ValueError, getopt.GetoptError) as e:
            what, instead = f"a kill in shell text this guard cannot parse ({e})", ALONE
        except Refuse as e:
            what, instead = e.args
        else:
            what = ""
        if what:
            print(f"BLOCKED (team kill guard): {what}. Instead: {instead}. Nothing in this Bash call was run.")
            return 2
    print("allow")
    return 0


if __name__ == "__main__":
    sys.exit(main())
