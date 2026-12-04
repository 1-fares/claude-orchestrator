#!/usr/bin/env python3
"""gate_heavy_run.py: refuse a Bash command that starts a heavy run without bin/heavy-run.sh.
Called by bin/hooks/gate-heavy-run.sh (PreToolUse Bash; stdin = the hook event). Exit 2 refuses (reason on stderr);
exit 0 allows.

The rule: a heavy word counts wherever it stands, not only where a command starts. A command that contains one
ANYWHERE (the `heavy:` lines of the heavy-runs.conf bin/heavy-run.sh reads, matched as words, also inside quotes,
backquotes, $( ), bash -c strings, heredoc bodies, after any wrapper or keyword) is refused, unless every statement
that holds one is
  1. ONE heavy-run.sh invocation: `[VAR=x ...] [path/]heavy-run.sh [opts] -- <command>` (a heredoc body is the
     wrapped command's input, not a second statement); or
  2. one read-only tool (git, grep, rg, cat, less, head, tail, ls, find, sed -n, awk, wc, diff, echo, printf, tee,
     which) with the heavy word only among its arguments, whose output goes only to read-only tools and whose written
     file no later statement runs; their exec forms excluded (find -exec/-delete, awk system()/getline/print |, sed
     without -n or with an e command, rg --pre, git -c/--exec/-x/bisect run/submodule foreach).
A heavy word inside a substitution ($( ), backquotes, <( ), >( )) outside single quotes runs before the outer
command: the substitution's own text must pass the same rule (`git commit -m "$(cat <<'EOF' ...)"` does,
`heavy-run.sh -- echo $(yarn test)` does not). `<heavy> --help` / `--version` reads, it does not run: that match is
skipped. A shell comment is not run.

Words as bash forms them:
- Heavy words are also matched with quotes and backslashes removed (`"yarn" "test"`, `ya''rn test`), ANSI-C quoting
  decoded ($'\x79arn'), substitutions joined into the word as an empty result is, brace lists expanded
  ({yarn,test}).
- A glob in command position is resolved against the event's cwd and judged again; with no cwd, or after a cd in
  the same command, it is refused. A glob that matches a file the command wrote counts as naming it.
- A `bash|sh -c` string, `sg|su -c` string, `env -S` string, `trap` string or `eval` text is judged as a command; a
  function body (`f() {`, `function f {`), a `case` arm and `coproc` are command positions; a wrapper option's value
  (sudo -u x, env -u X, timeout -s SIG) is not the program. `shopt -s expand_aliases` is refused.
- A backslash-newline (an odd run of backslashes, outside single quotes and comments) is removed before judging, as
  bash does; the text is judged in each of its readings.
- A redirection word is never the program, and the statement is also read without its redirections
  (`yarn 2>&1 test`).

Fail closed on the program word: when the word bash runs as the program (past assignments, wrappers and keywords),
or the step word of yarn/npm/pnpm/npx/docker/playwright/cypress (the first word past their options, and the one after
run/exec/dlx/compose/...), still holds a run-time expansion ($var, ${..}, $(..), backquotes, $'..', $"..", a brace
list), the statement is refused unless it is a heavy-run.sh call: the gate cannot see what it runs. A plain $X / ${X}
is resolved first, as a glob is: from a standalone `X=literal` statement earlier in the same command (X assigned
nowhere else in it, read by no loop or `read`), else from the environment when the command never names X; the
resolved statement is judged again. Nothing is resolved when the command sets IFS or writes through a computed name
(printf -v, declare, typeset, eval, let, mapfile, local -n). Cost: `$TOOL args`, `"$lib" args`, `${X:-y}`, a loop
variable as program, a variable set in a branch are refused; write the program path literally.

Command text formed at run time and handed to a shell is refused: `bash -c "$(..)"`, `eval $(..)`,
`bash|source <(..)`, a here-string holding an expansion, a pipe into a shell that reads stdin (`.. | bash`, unless
the text is a `cat` heredoc the gate reads). A heredoc body fed to a shell (directly or down a pipe, whatever follows
the opener) is judged as commands; a $(..) or backquote in any unquoted heredoc body, or a backquote inside double
quotes, is judged as a command. A function whose body uses positional parameters is judged at each call with the
call's arguments in their place. An assignment on the statement that names a heavy command (GH_PAGER=, EDITOR=) is
refused.

A heavy word among the words of a text program is data: send.py/bus-send.py, gh pr|issue comment|create|edit|...,
gh api|search, pgrep, mkdir, npm|yarn|pnpm ls|view|info|why|outdated|show, `bash -n <file>`, sed -i with only
s///[gIiN] and d scripts; also after while/if/until/!.

Limits: a heavy tool started from a script on disk the command runs, or from a file the command writes and a shell
then reads without naming it (`sh < f`, `make` with a Makefile), is not seen. The gate keeps the queue discipline;
the hard memory bound is the limit on the caller's cgroup path or heavy-run.sh's user scope.
Env: HEAVY_RUN_CONF (else $DEPLOY_DIR/heavy-runs.conf in the clone, default local/, when readable, else
config/heavy-runs.conf, as bin/heavy-run.sh resolves it).
"""
import codecs, fnmatch, glob, itertools, json, os, re, shlex, sys

INFO = re.compile(r"\s+(?:--help|-h|--version|-V)(?=\s|$|[;&|)'\"])")
HEREDOC = re.compile(r"<<(-?)[ \t]*(?:(['\"])([A-Za-z_][A-Za-z0-9_]*)\2|\\?([A-Za-z_][A-Za-z0-9_]*))")
ASSIGN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
READONLY = {"git", "grep", "egrep", "fgrep", "rg", "cat", "less", "head", "tail", "ls", "find", "sed", "awk", "gawk",
            "wc", "diff", "echo", "printf", "tee", "which"}
FORM = "$ORCH_HOME/bin/heavy-run.sh --label '<what>' -- <command>"
WRAPPERS = {"exec", "command", "builtin", "env", "nohup", "time", "nice", "sudo", "timeout", "stdbuf", "systemd-run",
            "setsid", "ionice"}
KEYWORDS = {"if", "then", "else", "elif", "do", "while", "until", "!", "{", "(", "coproc"}
# per wrapper, the options that take the next word as their value (sudo -u x, env -u X, timeout -s KILL, exec -a n)
WRAPPER_VALUE_OPTS = {
    "sudo": {"-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "--user", "--group", "--chdir"},
    "env": {"-u", "-C", "--unset", "--chdir", "-S", "--split-string"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "exec": {"-a"}, "nice": {"-n", "--adjustment"}, "ionice": {"-c", "-n", "-p", "--class", "--classdata"},
    "stdbuf": {"-i", "-o", "-e"},
    "systemd-run": {"-p", "--property", "-E", "--setenv", "-M", "--machine", "-u", "--unit", "--slice", "--uid",
                    "--gid", "--nice", "--working-directory", "-H", "--host", "--description"},
}
# a launcher's first word that is a known light command: nothing after it is a step (docker exec $C sh, yarn add $P)
LIGHT_STEPS = {"add", "install", "i", "ci", "remove", "rm", "uninstall", "why", "info", "list", "ls", "outdated",
               "audit", "config", "cache", "init", "publish", "pack", "version", "link", "unlink", "upgrade", "up",
               "bin", "set", "view", "whoami", "ps", "logs", "stop", "start", "restart", "kill", "inspect", "cp",
               "pull", "push", "tag", "images", "rmi", "network", "volume", "system", "stats", "top", "port", "wait",
               "attach", "login", "logout", "save", "load", "events", "commit", "diff", "export", "import",
               "history", "search", "update", "rename", "pause", "unpause", "create", "context"}
# text that makes a variable's value unknowable: IFS splitting, a write through a computed name
DYNAMIC_VARS = re.compile(r"(?<![\w$])IFS=|\bprintf\s+-v\b|\b(?:declare|typeset|eval|let|mapfile|readarray)\b|"
                          r"\blocal\s+-n\b")
SHELLS = {"bash", "sh", "dash", "zsh", "ksh", "sg", "su", "runuser"}       # their -c string is a command
LAUNCHERS = {"yarn", "npm", "pnpm", "npx", "pnpx", "bunx", "docker", "docker-compose", "playwright", "cypress"}
STEP_WORDS = {"run", "run-script", "exec", "dlx", "x", "compose", "buildx", "image"}
VALUE_OPTS = {"--cwd", "--prefix", "--dir", "-C", "--filter", "-F", "--workspace", "-w", "--package", "-p", "-f",
              "--file", "--project-name", "-H", "--host", "--context", "--env-file", "--profile", "-c", "--config",
              "--log-level", "-l", "-e", "--env", "--name", "-v", "--volume", "--publish", "--workdir", "--network",
              "--entrypoint", "-u", "--user", "--label", "--mount", "--loglevel", "--network-timeout", "--mutex",
              "--platform", "--build-arg", "-t", "--tag", "--target"}
VARSTART = set("_{@*#?$!-0123456789") | set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
CHDIR = {"cd", "pushd", "popd"}
# a redirection word: `9>"$f"`, `>out`, `2>&1`, `{fd}>f`, `<in`; alone (`9>`, `>`) its target is the next word
REDIR = re.compile(r"^(?:\d+|\{[A-Za-z_]\w*\})?(?:&>>?|>>?\|?|<>|<&|>&|<(?![<(]))")
# a positional parameter as the program word: "$@", $*, "$1", "${@}" (a function forwarding its arguments)
POSITIONAL = re.compile(r'"?\$(?:[@*1-9]|\{[@*1-9]\})"?')
POSITIONAL_ANY = re.compile(r"\$(?:[@*1-9]|\{[@*1-9]\})")
POSITIONAL_REF = re.compile(r'"\$(?:([@*1-9])|\{([@*1-9])\})"|\$(?:([@*1-9])|\{([@*1-9])\})')
FUNC_DEF = re.compile(r"(?:\bfunction\s+([A-Za-z_][\w.:-]*)\s*(?:\(\))?|(?<![\w.:-])([A-Za-z_][\w.:-]*)\s*\(\))\s*\{")
# programs that read their words as text, never as a command: a message body, a search pattern, a directory name
MESSAGE_SCRIPTS = {"send.py", "bus-send.py"}
GH_TEXT = {"pr": {"comment", "create", "edit", "view", "list", "review", "close", "reopen", "diff", "checks", "status"},
           "issue": {"comment", "create", "edit", "view", "list", "close", "reopen", "status"},
           "api": None, "search": None, "release": {"view", "list"}, "run": {"view", "list"}}
TEXT_STEPS = {"ls", "list", "view", "info", "why", "outdated", "show"}       # npm/yarn/pnpm reads
FEEDS = SHELLS | {"source", ".", "eval"}


def _arith_end(cmd, i):
    """The index past the `))` that closes the arithmetic `$((` at cmd[i]."""
    depth, j = 2, i + 3
    while j < len(cmd) and depth:
        depth += {"(": 1, ")": -1}.get(cmd[j], 0)
        j += 1
    return j


def scan(cmd):
    """One pass over the command text. Returns (ops, subs): (start, resume) of each chaining operator outside quotes and
    outside substitutions (heredoc bodies and comments skipped; resume is past a heredoc's bodies), and the (start, end) text spans of substitutions that run
    (outside single quotes), outermost only."""
    ops, subs = [], []
    n, i = len(cmd), 0
    stack = []          # states: 'dq', or ('sub', start, closer)
    pending = []        # heredoc terminators waiting for the next newline: (word, strip_tabs)
    while i < n:
        c = cmd[i]
        top = stack[-1] if stack else None
        if top == "dq":
            if c == "\\":
                i += 2
                continue
            if c == '"':
                stack.pop()
            elif cmd.startswith("$((", i):     # arithmetic: only the substitutions inside it run
                j = _arith_end(cmd, i)
                if not any(isinstance(t, tuple) for t in stack):
                    subs.extend((a + i + 3, b + i + 3) for a, b in scan(cmd[i + 3:max(j - 2, i + 3)])[1])
                i = j
                continue
            elif c == "`" or cmd.startswith("$(", i):
                start = i + (1 if c == "`" else 2)
                stack.append(("sub", start, "`" if c == "`" else ")"))
                i = start
                continue
            i += 1
            continue
        # top level or inside a substitution: shell text
        if c == "\\":
            i += 2
            continue
        if c == "'":
            j = cmd.find("'", i + 1)
            i = n if j < 0 else j + 1
            continue
        if c == '"':
            stack.append("dq")
            i += 1
            continue
        if c == "#" and (i == 0 or cmd[i - 1] in " \t\n;&|()"):
            j = cmd.find("\n", i)
            i = n if j < 0 else j
            continue
        if c == "`" and isinstance(top, tuple) and top[2] == "`":
            stack.pop()
            if not any(isinstance(t, tuple) and t[0] == "sub" for t in stack):
                subs.append((top[1], i))
            i += 1
            continue
        if c == "`" or cmd.startswith("$(", i) or cmd.startswith("<(", i) or cmd.startswith(">(", i):
            if cmd.startswith("$((", i):     # arithmetic: only the substitutions inside it run
                j = _arith_end(cmd, i)
                if not stack:
                    subs.extend((a + i + 3, b + i + 3) for a, b in scan(cmd[i + 3:max(j - 2, i + 3)])[1])
                i = j
                continue
            start = i + (1 if c == "`" else 2)
            stack.append(("sub", start, "`" if c == "`" else ")"))
            i = start
            continue
        if c == "(":
            if isinstance(top, tuple):
                stack.append(("paren", i, ")"))
            i += 1
            continue
        if c == ")" and isinstance(top, tuple):
            stack.pop()
            if top[0] == "sub" and not any(isinstance(s, tuple) and s[0] == "sub" for s in stack):
                subs.append((top[1], i))
            i += 1
            continue
        if cmd.startswith("<<<", i):       # a here-string, not a heredoc
            i += 3
            continue
        m = HEREDOC.match(cmd, i) if c == "<" else None
        if m:
            quoted = bool(m.group(2)) or cmd[m.start(4) - 1:m.start(4)] == "\\" if m.group(4) else True
            pending.append((m.group(3) or m.group(4), m.group(1) == "-", quoted))
            i = m.end()
            continue
        if c == "\n" and pending:
            j = i + 1
            for word, strip, quoted in pending:     # skip each body up to its terminator line
                body = j
                while j < n:
                    e = cmd.find("\n", j)
                    line = cmd[j:] if e < 0 else cmd[j:e]
                    if (line.lstrip("\t") if strip else line) == word:
                        j = n if e < 0 else e + 1
                        break
                    j = n if e < 0 else e + 1
                if not quoted and not stack:      # an unquoted body: bash runs its $(..) and backquotes
                    subs.extend(_body_subs(cmd, body, j))
            pending = []
            if not stack:
                ops.append((i, j))        # what follows the bodies is a next statement
            i = j
            continue
        if not stack:
            if c in ";\n":
                ops.append((i, i + 1))
            elif c == "|":
                w = 2 if cmd.startswith("||", i) or cmd.startswith("|&", i) else 1
                ops.append((i, i + w))
                i += w - 1
            elif c == "&":
                prev = cmd[i - 1] if i else ""
                if prev in "<>" or cmd.startswith("&>", i):   # >&2, <&0, &>file: a redirection
                    i += 1
                    continue
                w = 2 if cmd.startswith("&&", i) else 1
                ops.append((i, i + w))
                i += w - 1
        i += 1
    return ops, subs


def _body_subs(cmd, s, e):
    """The substitutions bash runs inside an unquoted heredoc body cmd[s:e] (quotes there are text)."""
    out, i = [], s
    while i < e:
        c = cmd[i]
        if c == "\\":
            i += 2
            continue
        if cmd.startswith("$((", i):
            j = _arith_end(cmd, i)
            out.extend((a + i + 3, b + i + 3) for a, b in scan(cmd[i + 3:max(j - 2, i + 3)])[1])
            i = j
            continue
        if c == "`" or cmd.startswith("$(", i):
            j = _sub_end(cmd, i)
            out.append((i + (1 if c == "`" else 2), max(j - 1, i + 1)))
            i = j
            continue
        i += 1
    return out


def segments(cmd, ops):
    out, last = [], 0
    for p, resume in ops + [(len(cmd), len(cmd))]:
        seg = cmd[last:p]
        if seg.strip():
            out.append(seg)
        last = resume
    return out


def words_of(text):
    try:
        return shlex.split(text, comments=True, posix=True)
    except ValueError:
        return text.split()


def _sub_end(tok, i):
    """The index past the substitution that starts at tok[i] (a backquote or `$(`)."""
    n = len(tok)
    if tok[i] == "`":
        j = i + 1
        while j < n and tok[j] != "`":
            j += 2 if tok[j] == "\\" else 1
        return min(j + 1, n)
    depth, j, q = 1, i + 2, None
    while j < n and depth:
        c = tok[j]
        if q:
            if c == q:
                q = None
            elif c == "\\" and q == '"':
                j += 1
        elif c in "'\"":
            q = c
        elif c == "\\":
            j += 1
        elif c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
        j += 1
    return j


def raw_words(text):
    """The words as written, quotes and substitutions kept whole (to tell a quoted `*` from a glob, and to read the
    program word as bash forms it). A `(` that opens a subshell is a word of its own; a `#` starting a word ends it."""
    out, cur, i, n = [], "", 0, len(text)
    while i < n:
        c = text[i]
        if c in " \t\n":
            if cur:
                out.append(cur)
                cur = ""
            i += 1
            continue
        if not cur and c == "#":
            break
        if not cur and c == "(" and not text.startswith("((", i):
            out.append("(")
            i += 1
            continue
        if c == "\\":
            cur += text[i:i + 2]
            i += 2
            continue
        if c == "'" or text.startswith("$'", i):
            k = i + (2 if c == "$" else 1)
            while k < n and text[k] != "'":
                k += 2 if (c == "$" and text[k] == "\\") else 1
            cur += text[i:k + 1]
            i = k + 1
            continue
        if c == '"':
            k = i + 1
            while k < n and text[k] != '"':
                if text[k] == "\\":
                    k += 2
                elif text[k] == "`" or text.startswith("$(", k):
                    k = _sub_end(text, k)
                else:
                    k += 1
            cur += text[i:k + 1]
            i = k + 1
            continue
        if c == "`" or text.startswith("$(", i):
            k = _sub_end(text, i)
            cur += text[i:k]
            i = k
            continue
        cur += c
        i += 1
    if cur:
        out.append(cur)
    return out


def _ansi_c(body):
    try:
        return codecs.decode(body, "unicode_escape")
    except Exception:
        return body.replace("\\", "")


def _marked(tok):
    """(chars, kinds): the word as bash forms it, each char paired with whether it was quoted, and the run-time
    expansions it holds. A substitution is dropped (bash joins an empty result into the word); $var and ${..} stay as
    text; $'..' is decoded."""
    out, kinds, i, n = [], [], 0, len(tok)
    while i < n:
        c = tok[i]
        if c == "\\":
            if i + 1 < n:
                out.append((tok[i + 1], True))
            i += 2
            continue
        if tok.startswith("$'", i):
            j, body = i + 2, ""
            while j < n and tok[j] != "'":
                step = 2 if tok[j] == "\\" else 1
                body += tok[j:j + step]
                j += step
            out += [(x, True) for x in _ansi_c(body)]
            kinds.append("$'..' quoting")
            i = j + 1
            continue
        if c == "'":
            j = tok.find("'", i + 1)
            j = n if j < 0 else j
            out += [(x, True) for x in tok[i + 1:j]]
            i = j + 1
            continue
        if c == '"' or tok.startswith('$"', i):
            if c == "$":
                kinds.append('$".." quoting')
                i += 1
            j = i + 1
            while j < n and tok[j] != '"':
                if tok[j] == "\\" and j + 1 < n and tok[j + 1] in '$`"\\\n':
                    out.append((tok[j + 1], True))
                    j += 2
                    continue
                if tok[j] == "`" or tok.startswith("$(", j):
                    kinds.append("a substitution")
                    j = _sub_end(tok, j)
                    continue
                if tok[j] == "$" and j + 1 < n and tok[j + 1] in VARSTART:
                    kinds.append("a variable")
                out.append((tok[j], True))
                j += 1
            i = j + 1
            continue
        if c == "`" or tok.startswith("$(", i):
            kinds.append("a substitution")
            i = _sub_end(tok, i)
            continue
        if c == "$" and i + 1 < n and tok[i + 1] in VARSTART:
            kinds.append("a variable")
        out.append((c, False))
        i += 1
    if _brace(out):
        kinds.append("a brace list")
    return out, kinds


def _brace(chars, start=0):
    """(open, close, [comma positions]) of the first unquoted {a,b} list (not ${..}), or None."""
    i = start
    while i < len(chars):
        c, q = chars[i]
        if c == "{" and not q and not (i and chars[i - 1] == ("$", False)):
            depth, commas = 0, []
            for j in range(i, len(chars)):
                cj, qj = chars[j]
                if qj:
                    continue
                if cj == "{":
                    depth += 1
                elif cj == "}":
                    depth -= 1
                    if depth == 0:
                        if commas:
                            return i, j, commas
                        break
                elif cj == "," and depth == 1:
                    commas.append(j)
        i += 1
    return None


def brace_expand(chars, limit=64):
    """The words bash makes of one word by brace expansion ({yarn,test} -> yarn test), at most `limit`."""
    b = _brace(chars)
    if not b:
        return ["".join(c for c, _ in chars)]
    o, e, commas = b
    out = []
    for lo, hi in zip([o] + commas, commas + [e]):
        out += brace_expand(chars[:o] + chars[lo + 1:hi] + chars[e + 1:], limit)
        if len(out) >= limit:
            break
    return out[:limit]


def expansions(tok):
    return _marked(tok)[1]


def unquoted_glob(tok):
    q, i = None, 0
    while i < len(tok):
        c = tok[i]
        if q:
            if c == q:
                q = None
            elif c == "\\" and q == '"':
                i += 1
        elif c in "'\"":
            q = c
        elif c == "\\":
            i += 1
        elif c in "*?[":
            return True
        i += 1
    return False


def unquote(tok):
    return "".join(c for c, _ in _marked(tok)[0])


def program_index(raw):
    """Index of the word bash runs as the program: past assignments, and past wrappers with their options."""
    if raw and raw[0] == "case":    # `case w in p) cmd`: the arm's command is the program
        j = next((n for n in range(3, len(raw)) if raw[n].endswith(")") and "(" not in raw[n]), None)
        sub = None if j is None else program_index(raw[j + 1:])
        return None if sub is None else j + 1 + sub
    i, wrapped, cur = 0, False, ""
    while i < len(raw):
        t = raw[i]
        r = REDIR.match(t)
        if r and t != "(":
            i += 1 if r.end() < len(t) else 2     # `9>"$f"` / `9> "$f"`: a redirection, not the program
            continue
        if ASSIGN.match(t) or unquote(t) in WRAPPERS:
            if unquote(t) in WRAPPERS:
                wrapped, cur = True, unquote(t)
        elif not wrapped and (t in KEYWORDS or re.fullmatch(r"[A-Za-z_][\w.:-]*\(\)", t)
                              or (i == 0 and t.endswith(")") and "(" not in t)):
            pass                    # `if`, `f()` / `f() {` (a function body), a `case` arm `x)`
        elif not wrapped and t == "function" and i + 1 < len(raw):
            i += 1                  # `function f {`
        elif wrapped and t.startswith("-") and "=" not in t and t in WRAPPER_VALUE_OPTS.get(cur, ()):
            i += 1                  # the option's value is not the program
        elif not (wrapped and (t.startswith("-") or t.isdigit() or re.fullmatch(r"\d+[smhd]?", t))):
            return i
        i += 1
    return None


def step_words(raw, k):
    """The words a launcher (yarn, npx, docker, ...) takes as its step: the first word past its options, and the next
    one after run/exec/dlx/compose/... or after `workspace <name>`."""
    docker = os.path.basename(unquote(raw[k])) in ("docker", "docker-compose")
    steps = {"compose", "buildx", "image", "builder"} if docker else STEP_WORDS | {"workspaces", "foreach"}
    light = LIGHT_STEPS | ({"run", "exec"} if docker else set())
    out, i, unknown_opt = [], k + 1, False
    while i < len(raw):
        u = unquote(raw[i])
        if u.startswith("-") and raw[i][:1] != "$":
            unknown_opt = u not in VALUE_OPTS and "=" not in u
            i += 2 if (u in VALUE_OPTS) else 1
            continue
        out.append(raw[i])
        if u == "workspace":
            i, unknown_opt = i + 2, False
            continue
        if u in steps:
            i, unknown_opt = i + 1, False
            continue
        # an option the list does not know may have taken this word as its value (yarn --foo bar $X): judge the
        # next word too, unless this one is a known light command
        if u in light:
            break
        if unknown_opt:
            nxt = next((t for t in raw[i + 1:] if not unquote(t).startswith("-")), None)
            if nxt is not None:
                out.append(nxt)
        break
    return out


def shell_string(raw, k):
    """The command text a `bash -c` / `sg g -c` / `eval` statement runs, as bash passes it; None when it runs none."""
    prog = os.path.basename(unquote(raw[k]))
    if prog == "eval":
        return " ".join(unquote(t) for t in raw[k + 1:])
    if prog == "trap":              # trap 'cmd' SIGNAL: cmd runs later in the same shell
        args = [unquote(t) for t in raw[k + 1:] if not unquote(t).startswith("-")]
        return args[0] if len(args) >= 2 else None
    if prog == "env":
        for i in range(k + 1, len(raw) - 1):
            if unquote(raw[i]) in ("-S", "--split-string"):
                return unquote(raw[i + 1])
    if prog not in SHELLS:
        return None
    for i in range(k + 1, len(raw) - 1):
        u = unquote(raw[i])
        if u.startswith("-") and not u.startswith("--") and "c" in u[1:]:
            return unquote(raw[i + 1])
    return None


SAFE_VALUE = re.compile(r"[^\n'\"\\$`*?\[\]{}();&|<>#]*")   # spaces allowed: an unquoted $X splits as bash does
VARREF = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)")


def resolve(tok, known):
    """tok with each plain $X / ${X} replaced by its value, when every one is known and the word then holds no
    expansion; None otherwise."""
    if "'" in tok or "`" in tok or "$(" in tok:
        return None
    miss = []
    def val(m):
        name = m.group(1) or m.group(2)
        if known.get(name) is None:
            miss.append(name)
            return ""
        return known[name]
    out = VARREF.sub(val, tok)
    return None if miss or expansions(out) else out


def known_vars(root, sts, upto, cwd, moved, inherited=None):
    """Values bash would give plain variables before statement `upto`: a standalone NAME=literal statement earlier in
    the command (NAME written nowhere else as a word: no second assignment, loop or read), else the environment for a
    name the command never writes."""
    known = {}
    if DYNAMIC_VARS.search(root):
        return known                # IFS or a computed name: no value can be trusted, every variable stays unknown
    base = os.environ if inherited is None else inherited
    for name, v in base.items():
        if v is not None and SAFE_VALUE.fullmatch(v) and not re.search(r"(?<![$\w{])" + re.escape(name) + r"(?!\w)",
                                                                       root):
            known[name] = v
    if inherited is None:
        known.pop("PWD", None)
        known.pop("OLDPWD", None)
    if inherited is None and cwd and not moved and SAFE_VALUE.fullmatch(cwd) and not re.search(r"(?<![$\w{])PWD(?!\w)", root):
        known["PWD"] = cwd
    for head, _a, _b, _op in sts[:upto]:
        raw = raw_words(head.split("<<", 1)[0] if "<<" in head else head)
        if raw and raw[0] in ("export", "local", "declare", "readonly") and len(raw) > 1:
            raw = raw[1:]
        if not raw or not all(ASSIGN.match(t) for t in raw):
            continue
        for t in raw:
            name, value = t.split("=", 1)
            writes = len(re.findall(r"(?<![$\w{])" + re.escape(name) + r"(?!\w)", root))
            v = resolve(value, known) if value else ""
            v = unquote(v) if v is not None else None
            known[name] = v if (writes == 1 and v is not None and SAFE_VALUE.fullmatch(v)) else None
    return known


def program_check(head, depth, cwd, pats, known=None, in_func=False, forwarders=()):
    """Refuse a statement whose program word, or a launcher's step word, is formed at run time (fail closed)."""
    raw = raw_words(head.split("<<", 1)[0] if "<<" in head else head)
    for i in range(1, len(raw) - 1):  # env -S 'string': the string is a command line
        if unquote(raw[i]) in ("-S", "--split-string") and any(unquote(t) == "env" for t in raw[:i]):
            why = verdict(unquote(raw[i + 1]), pats, depth + 1, cwd, known)
            if why:
                return why
    k = program_index(raw)
    if k is None:
        return None
    if os.path.basename(unquote(raw[k])) == "heavy-run.sh":
        return None
    if any(unquote(t) == "expand_aliases" for t in raw) and any(unquote(t) == "-s" for t in raw):
        return "aliases are turned on (expand_aliases), so the gate cannot see what a word runs"
    if in_func and expansions(raw[k]) and POSITIONAL_ANY.search(raw[k]):
        return None                 # a positional parameter in a function body: each call is judged with its arguments
    if unquote(raw[k]) in forwarders:
        return verdict(_call_body(forwarders[unquote(raw[k])], raw[k + 1:]), pats, depth + 1, cwd, known)
    judged = [raw[k]]
    if os.path.basename(unquote(raw[k])) in LAUNCHERS and not expansions(raw[k]):
        judged += step_words(raw, k)
    for t in judged:
        kinds = expansions(t)
        if kinds and known and set(kinds) == {"a variable"}:
            r = resolve(t, known)
            if r is not None:       # judge the statement again as bash would run it
                text = " ".join(w if (rw := resolve(w, known)) is None else rw for w in raw)
                return verdict(text, pats, depth + 1, cwd, known)
        if kinds:
            role = "program word" if t is raw[k] else "step word"
            return (f"the {role} `{t}` is formed at run time ({kinds[0]}), so the gate cannot see what it runs "
                    f"(write it literally)." + REWRITE)
    prog = os.path.basename(unquote(raw[k]))
    if prog in SHELLS:
        for i in range(k + 1, len(raw) - 1):
            u = unquote(raw[i])
            if u.startswith("-") and not u.startswith("--") and "c" in u[1:] and "a substitution" in expansions(raw[i + 1]):
                return FED
    if prog == "eval" and any("a substitution" in expansions(t) for t in raw[k + 1:]):
        return FED
    inner = shell_string(raw, k)
    if inner is not None and inner.strip():
        return verdict(inner, pats, depth + 1, cwd, known)
    return None


FED = ("a command string formed at run time is handed to a shell (`bash -c \"$(..)\"`, `eval $(..)`, `bash <(..)`, "
       "`source <(..)`, `bash <<< \"$(..)\"`), so the gate cannot see what it runs. To rewrite: write the command itself "
       "instead of text that produces it; if it is heavy, run it through heavy-run.sh as below.")


def _cat_heredoc(head):
    """`cat <<EOF` with no file operand: what goes down the pipe is the heredoc body, which the gate judges."""
    pre, _, post = head.partition("<<")
    w = lead(words_of(pre))
    return bool(HEREDOC.match("<<" + post)) and w == ["cat"] and not words_of(HEREDOC.sub("", "<<" + post, 1))


def _reads_stdin(head):
    """A shell that runs what it reads on stdin: `bash`, `sh -s`, `bash -x` (no -c, no script file)."""
    raw = raw_words(head.split("<<", 1)[0] if "<<" in head else head)
    k = program_index(raw)
    if k is None or os.path.basename(unquote(raw[k])) not in SHELLS - {"sg", "su", "runuser"}:
        return False
    rest = [unquote(t) for t in raw[k + 1:] if not REDIR.match(t)]
    opts = list(itertools.takewhile(lambda a: a.startswith("-") or a.startswith("+"), rest))
    if any(not o.startswith("--") and "c" in o[1:] for o in opts) or any(o == "-n" for o in opts):
        return False
    return len(rest) == len(opts) or "-s" in opts or "-" in rest[len(opts):len(opts) + 1]


def _prog(head):
    raw = raw_words(head.split("<<", 1)[0] if "<<" in head else head)
    k = program_index(raw)
    return "" if k is None else os.path.basename(unquote(raw[k]))


def _call_body(body, args):
    """The function body with a call's arguments in place of its positional parameters, as bash runs it ("$@" and
    $* become all the words, $N the Nth; an argument holding an expansion is kept as written so it is judged)."""
    def word(t):
        return t if expansions(t) else shlex.quote(unquote(t))
    def rep(m):
        n = next(g for g in m.groups() if g)
        if n in "@*":
            return " ".join(word(t) for t in args)
        return word(args[int(n) - 1]) if int(n) <= len(args) else "''"
    return POSITIONAL_REF.sub(rep, body)


def _functions(cmd):
    """[(name, body_start, body_end)] of the functions the command defines (body up to its matching brace)."""
    out = []
    for m in FUNC_DEF.finditer(cmd):
        depth, j, q = 1, m.end(), None
        while j < len(cmd) and depth:
            c = cmd[j]
            if q:
                if c == q:
                    q = None
            elif c in "'\"":
                q = c
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
            j += 1
        out.append((m.group(1) or m.group(2), m.end() - 1, j))
    return out


def lead(words):
    """The words after leading VAR=value assignments."""
    i = 0
    while i < len(words) and ASSIGN.match(words[i]):
        i += 1
    return words[i:]


def readonly_ok(words):
    if not words:
        return False
    prog, args = os.path.basename(words[0]), words[1:]
    if prog not in READONLY:
        return False
    joined = " ".join(args)
    if prog == "find" and any(a in ("-exec", "-execdir", "-ok", "-okdir", "-delete", "-fprint", "-fls") for a in args):
        return False
    if prog in ("awk", "gawk") and re.search(r"system\s*\(|getline|print[^;}]*\||printf[^;}]*\||\|&", joined):
        return False
    if prog == "sed" and ("-n" not in args or any(a.startswith("-i") or a == "--in-place" for a in args)
                          or re.search(r"(?<![A-Za-z_])e(?![A-Za-z0-9_])", joined)):
        return False
    if prog == "rg" and any(a.startswith("--pre") for a in args):
        return False
    if prog == "git" and (any(a in ("-c", "--exec", "-x", "run", "foreach") or a.startswith("--exec=")
                              or a.startswith("-c") and len(a) > 2 and not a.startswith("--") for a in args)):
        return False
    return True


def text_ok(words):
    """A program whose words are text it reads or sends, never a command it runs: a message (send.py, bus-send.py,
    gh pr/issue comment|create|edit, gh api), a pattern (pgrep), a name (mkdir), a package lookup (npm ls/view), a
    syntax check (bash -n), a sed -i edit without its e/w commands. A heavy word among them is data."""
    if not words:
        return False
    prog, args = os.path.basename(words[0]), words[1:]
    if prog in ("python3", "python"):
        rest = [a for a in args if a not in ("-I", "-S", "-B", "-u", "-E", "-s")]
        return bool(rest) and not rest[0].startswith("-") and os.path.basename(rest[0]) in MESSAGE_SCRIPTS
    if prog in MESSAGE_SCRIPTS:
        return True
    if prog == "gh" and args:
        sc = GH_TEXT.get(args[0], ())
        return sc is None or (len(args) > 1 and args[1] in sc)
    if prog in ("pgrep", "mkdir"):
        return True
    if prog in ("npm", "yarn", "pnpm"):
        i = 0
        while i < len(args) and args[i].startswith("-"):
            i += 2 if args[i] in VALUE_OPTS else 1
        return i < len(args) and args[i] in TEXT_STEPS
    if prog in ("bash", "sh", "dash"):     # only `bash -n <file>`: another option can undo -n (+n, -i, -s, -c, -o)
        return len(args) == 2 and args[0] == "-n" and not args[1].startswith(("-", "+"))
    if prog == "sed" and any(a.startswith("-i") or a == "--in-place" for a in args):
        scripts = _sed_scripts(args)        # only s/../../ with g/I/i/N flags and d: no e, w, r commands or flags
        return scripts is not None and all(SED_SAFE.fullmatch(part.strip()) for sc in scripts
                                           for part in re.split(r"[;\n]", sc) if part.strip())
    return False


def data_ok(words):
    words = list(itertools.dropwhile(lambda t: t in KEYWORDS or t in ("then", "do", "else"), words))
    return readonly_ok(words) or text_ok(words)


SED_SAFE = re.compile(r"(?:[0-9$,]*|/(?:[^/\\]|\\.)*/)?(?:s(?P<d>[^\w\s\\])(?:(?!(?P=d))[^\\]|\\.)*(?P=d)"
                      r"(?:(?!(?P=d))[^\\]|\\.)*(?P=d)[gIi0-9]*|d)")


def _sed_scripts(args):
    """The scripts of a sed command line (-e/--expression values, else the first operand); None if unreadable."""
    out, i, explicit = [], 0, False
    while i < len(args):
        a = args[i]
        if a in ("-e", "--expression"):
            if i + 1 >= len(args):
                return None
            out.append(args[i + 1])
            explicit = True
            i += 2
            continue
        if a.startswith("--expression="):
            out.append(a.split("=", 1)[1])
            explicit = True
        elif a.startswith("-e") and len(a) > 2:
            out.append(a[2:])
            explicit = True
        elif a in ("-f", "--file") or a.startswith("--file="):
            return None             # a script file the gate does not read
        elif not a.startswith("-") and not explicit:
            out.append(a)
            explicit = True
        i += 1
    return out


def heavy_spans(text, pats):
    spans = []
    for pat in pats:
        for m in pat.finditer(text):
            if INFO.match(text, m.end()):
                continue
            spans.append((m.start(), m.end()))
    return spans


def statements(cmd, ops):
    """[(head, start, end, op)]: each statement's own text up to its operator (heredoc bodies excluded), the span that
    also covers its heredoc bodies, and the operator after it ('' at the end, '\\n' for a line or heredoc end)."""
    out, last = [], 0
    for p, resume in ops + [(len(cmd), len(cmd))]:
        op = cmd[p:p + 2] if cmd.startswith(("&&", "||", "|&"), p) else cmd[p:p + 1]
        if cmd[last:p].strip():
            out.append((cmd[last:p], last, resume if resume > p + 2 else p, op))
        elif out and op.strip():   # `a; ; b` or a trailing operator: keep the operator on the statement before
            h, a, b, _ = out[-1]
            out[-1] = (h, a, b, op)
        last = resume
    return out


def _files_written(words):
    """Files a read-only statement writes: redirect targets, and tee's file arguments."""
    out = [t for t in re.findall(r"(?:^|\s)\d?>>?\s*([^\s;&|<>]+)", " ".join(words)) if not t.startswith("&")
           and t not in ("/dev/null", "/dev/stdout", "/dev/stderr")]
    if words and os.path.basename(words[0]) == "tee":
        out += [a for a in words[1:] if not a.startswith("-")]
    if words and os.path.basename(words[0]) == "sed":
        out += [a for a in words[1:] if not a.startswith("-")][1:]
    return out


def _runs(text, name):
    """True when a statement may run the file `name`: any statement naming it, literally or through a glob that matches
    it, that is not a read-only tool use or a chmod (fails closed: `git bisect run`, wrappers, `$VAR` set to it, the file
    as program)."""
    pat = r"(?<![\w.-])" + re.escape(name) + r"(?![\w.-])"
    head = text.split("<<", 1)[0] if "<<" in text else text
    globbed = any(unquoted_glob(t) and fnmatch.fnmatchcase(name, os.path.basename(unquote(t)))
                  for t in raw_words(head))
    if not (re.search(pat, text) or globbed):
        return False
    rest = lead(words_of(text.split("<<", 1)[0] if "<<" in text else text))
    if not rest:
        return True                     # an assignment naming it: a later `$VAR` may run it
    return not (readonly_ok(rest) or os.path.basename(rest[0]) == "chmod")


def _program_glob(head, pats, cwd, moved):
    """A glob in command position is resolved as bash would (against the command's directory) and the resolved
    statement judged again; when the directory is not known (no cwd, or a cd earlier in the command) it is refused."""
    raw = raw_words(head.split("<<", 1)[0] if "<<" in head else head)
    k = program_index(raw)
    if k is None or raw[k] in ("[", "[[") or not unquoted_glob(raw[k]):
        return None
    tok, pat = raw[k], unquote(raw[k])
    if not cwd or moved:
        return (f"the program `{tok}` is a glob the gate cannot resolve (the command's directory is not known). "
                "To rewrite: name the program without a glob (e.g. `./node_modules/.bin/eslint`), or, if it is "
                "heavy, run it through heavy-run.sh as below.")
    found = sorted(glob.glob(pat if os.path.isabs(pat) else os.path.join(cwd, pat)))
    if not found:
        return None                         # bash runs the word as written: no such program
    prog = found[0] if os.path.isabs(pat) else os.path.relpath(found[0], cwd)
    text = " ".join([prog] + [os.path.relpath(f, cwd) if not os.path.isabs(pat) else f for f in found[1:]]
                    + [unquote(t) for t in raw[k + 1:]])
    if heavy_spans(text, pats):
        return f"the program `{tok}` is a glob that resolves to `{prog}`, which is heavy"
    return None


def _is_cd(head):
    w = lead(words_of(head.split("<<", 1)[0]))
    return bool(w) and os.path.basename(w[0]) in CHDIR


def verdict(cmd, pats, depth=0, cwd=None, inherited=None):
    """None when the command passes, else the reason it does not. Judged statement by statement: every statement
    holding a heavy word must be one read-only tool use or one heavy-run.sh call;
    a read-only statement holding one may pipe only into read-only tools, and a file it writes may not be run later."""
    if depth > 8:
        return "substitutions nested too deep to read"
    ops, subs = scan(cmd)
    sts = statements(cmd, ops)
    for s, e in subs:                       # what a substitution runs is judged on its own, with the variables and
        i = next((j for j, st in enumerate(sts) if st[1] <= s < max(st[2], st[1] + len(st[0]))), len(sts))
        moved_i = any(_is_cd(h) for h, *_ in sts[:i])
        sub_cwd = None if moved_i else cwd  # the directory of the statements before it
        known = known_vars(cmd, sts, i, cwd, moved_i, inherited) if "$" in cmd[s:e] else inherited
        why = verdict(cmd[s:e], pats, depth + 1, sub_cwd, known)
        if why:
            return why
    funcs = _functions(cmd)
    forwarders = {f: cmd[bs + 1:max(be - 1, bs + 1)] for f, bs, be in funcs
                  if POSITIONAL_ANY.search(cmd[bs + 1:max(be - 1, bs + 1)])}
    for head, a, b, op in sts:              # a command string formed at run time fed to a shell
        prog = _prog(head)
        if prog not in FEEDS:
            continue
        for s, e in subs:
            if a <= s < a + len(head) and (cmd[s - 2:s] == "<(" or "<<<" in cmd[a:s] or prog == "eval"):
                return FED
        hs = head.find("<<<")
        if hs >= 0 and prog in SHELLS and expansions((raw_words(head[hs + 3:]) or [""])[0]):
            return FED
    def inside(p):
        return any(s <= p[0] < e for s, e in subs)
    hits = [h for h in heavy_spans(cmd, pats) if not inside(h)]
    def words(head):
        return lead(words_of(head.split("<<", 1)[0] if "<<" in head else head))
    def unquoted_text(head):
        """The statement as bash forms its words: quotes removed, $'..' decoded, substitutions joined as empty,
        brace lists expanded."""
        raw, out, skip = raw_words(head.split("<<", 1)[0]), [], False
        for t in raw:
            r = REDIR.match(t)
            if skip or (r and t != "("):
                skip = bool(r) and not skip and r.end() == len(t)
                continue
            out.append(t)
        return " ".join(x for t in out for x in brace_expand(_marked(t)[0]))
    moved = False
    for i, (head, a, b, op) in enumerate(sts):
        if re.search(r"[*?\[]", head):
            why = _program_glob(head, pats, cwd, moved)
            if why:
                return why
        in_func = any(bs <= a + len(head) and a <= be for _f, bs, be in funcs)
        why = program_check(head, depth, None if moved else cwd, pats,
                            known_vars(cmd, sts, i, cwd, moved, inherited) if re.search(r"\$\{?[A-Za-z_]", head) else None,
                            in_func, forwarders)
        if why:
            return why
        if HEREDOC.search(head.replace("<<<", "")):  # heredoc bodies fed to a shell (directly or down a pipe) are commands
            chain, j = [_prog(head)], i
            while sts[j][3] in ("|", "|&") and j + 1 < len(sts):
                j += 1
                chain.append(_prog(sts[j][0]))
            if any(c in SHELLS or c in ("source", ".") for c in chain):
                eol = cmd.find("\n", a)
                end = next((st[2] for st in sts[i:] if st[1] + len(st[0]) >= eol and st[3] == "\n"), len(cmd))
                if eol >= 0:
                    why = verdict(cmd[eol + 1:end], pats, depth + 1, None, inherited)
                    if why:
                        return why
        if i and sts[i - 1][3] in ("|", "|&") and _reads_stdin(head) and not _cat_heredoc(sts[i - 1][0]):
            return FED
        moved = moved or (bool(words(head)) and os.path.basename(words(head)[0]) in CHDIR)
        mine = [h for h in hits if a <= h[0] < max(b, a + len(head))]
        if mine:
            what = cmd[mine[0][0]:mine[0][1]]
        elif re.search(r"['\"\\$`{<>]", head):     # `"yarn" "test"`, `ya''rn test`, `yarn 2>&1 test` run `yarn test`
            text = unquoted_text(head)
            dq = heavy_spans(text, pats)
            if not dq:
                continue
            what = text[dq[0][0]:dq[0][1]]
        else:
            continue
        w = words(head)
        if w and os.path.basename(w[0]) == "heavy-run.sh":
            continue
        pre = words_of(head.split("<<", 1)[0])
        pre = pre[:len(pre) - len(w)] if w else pre
        if any(heavy_spans(t.split("=", 1)[-1], pats) for t in pre):
            return f"`{what}` is heavy and is set in a variable the program may run (PAGER, EDITOR, ...)"
        if not data_ok(w):
            return (f"`{what}` is heavy and its statement is neither one heavy-run.sh call nor one read-only tool use "
                    "(a message, comment or pattern program, e.g. send.py, gh pr comment, pgrep, takes it as text)")
        j, prev = i, op
        while prev in ("|", "|&") and j + 1 < len(sts):    # where its output goes
            j += 1
            if not data_ok(words(sts[j][0])):
                return f"`{what}` is heavy and is piped into a program that is not a read-only tool"
            prev = sts[j][3]
        for f in _files_written(w):
            name = os.path.basename(f)
            for later in sts[i + 1:]:
                if _runs(later[0], name):
                    return f"`{what}` is heavy and the file it is written to ({f}) is run by the same command"
    return None


def conf_path():
    """The config bin/heavy-run.sh reads: $HEAVY_RUN_CONF, else $DEPLOY_DIR/heavy-runs.conf in the clone (default
    local/) when readable, else config/heavy-runs.conf."""
    if os.environ.get("HEAVY_RUN_CONF"):
        return os.environ["HEAVY_RUN_CONF"]
    repo = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    deploy = os.path.join(repo, os.environ.get("DEPLOY_DIR") or "local", "heavy-runs.conf")
    return deploy if os.access(deploy, os.R_OK) else os.path.join(repo, "config", "heavy-runs.conf")


def patterns(conf):
    """([compiled heavy patterns], HEAVY_MAX_WAIT_S or None) from the config."""
    out, max_wait = [], None
    with open(conf, encoding="utf-8") as f:
        lines = f.readlines()
    for line in lines:
        if line.startswith("heavy:"):
            out.append(re.compile(r"(?<![\w@.-])(?:" + line[len("heavy:"):].strip() + r")(?![\w.-])"))
        elif re.fullmatch(r"HEAVY_MAX_WAIT_S=[0-9]+\n?", line):
            max_wait = int(line.strip().split("=", 1)[1])
    return out, max_wait


REWRITE = (" To rewrite: if it is light, write that word literally (the path or name itself, e.g. `python3 /abs/x.py` for `\"$lib\"`), or set it once earlier in the same command as a plain literal, `X=/abs/path; $X ...` (no `${X:-..}`, no loop or branch variable); if it is heavy, run the statement through heavy-run.sh as below.")


def join_lines(cmd):
    """The command as bash reads it: a backslash-newline (an odd run of backslashes before the newline) is removed,
    except inside single quotes and comments, where it is text."""
    out, i, n, sq = [], 0, len(cmd), False
    while i < n:
        c = cmd[i]
        if sq:
            out.append(c)
            sq = c != "'"
        elif c == "'":
            out.append(c)
            sq = True
        elif c == "\\":
            if cmd[i + 1:i + 2] == "\n":
                i += 2
                continue
            out.append(cmd[i:i + 2])
            i += 2
            continue
        elif c == "#" and (i == 0 or cmd[i - 1] in " \t\n;&|()"):
            j = cmd.find("\n", i)
            j = n if j < 0 else j
            out.append(cmd[i:j])
            i = j
            continue
        else:
            out.append(c)
        i += 1
    return "".join(out)


def main():
    ev = json.loads(sys.stdin.read() or "{}")
    if ev.get("tool_name") != "Bash":
        return 0
    cmd = (ev.get("tool_input") or {}).get("command") or ""
    conf = conf_path()
    pats, max_wait = patterns(conf)
    # bash removes a backslash-newline before reading words (`ya\<newline>rn` is `yarn`); judging the spaced form too
    # keeps every refusal the other readings make
    why = None
    for text in dict.fromkeys((join_lines(cmd), cmd.replace("\\\n", ""), cmd.replace("\\\n", " "))):
        why = why or verdict(text, pats, cwd=ev.get("cwd") or None)
    if why is None:
        return 0
    mw = 1800 if max_wait is None else max_wait      # bin/heavy-run.sh's default
    wait = f"{mw // 60} min" if mw >= 120 else f"{mw} s"
    sys.stderr.write(
        f"BLOCKED: heavy run without the slot (gate-heavy-run.sh): {why} ({conf}). Rule: every statement with a heavy "
        f"word must be one heavy-run.sh call (or one read-only tool use that only mentions it). Heavy runs share a few "
        f"slots team-wide and start when memory, CPU and the host bands allow: run it as\n"
        f"  {FORM}\n"
        f"as a background Bash call (run_in_background: the wait can exceed a foreground call's timeout); several steps "
        f"go inside it: -- bash -c 'cd <dir> && <step 1> && <step 2>'. It starts at once when the host has room, "
        f"otherwise it waits in a first-come queue (at most {wait}, then it reports to the orchestrator and does not "
        f"start). Do not wrap it in systemd-run: heavy-run.sh applies the memory limit (the one on the caller's cgroup "
        f"path, else a user scope). `heavy-run.sh --status` shows the holders and the queue. Nothing was run.\n")
    return 2


if __name__ == "__main__":
    sys.exit(main())
