#!/usr/bin/env python3
"""role_state.py: read-only facts about one team role, for the clear at a unit boundary (bin/dispatch.sh).

  role_state.py session --claude-pid P          "<sessionId> <transcript path> <cwd>" of the claude process P
  role_state.py usage   --jsonl F               context tokens of the last assistant call in F (since a compaction)
  role_state.py check   --role R --team-dir D [...]   boundary checks on files and /proc: exit 0 all pass, 1 a check
                                                 failed (one "fail <check>: <detail>" line each)
  role_state.py digest  --role R --team-dir D [...]   the role digest (Markdown) on stdout

`check` covers the ledger (units the role owns that are in progress or paused), unanswered questions on the bus,
background jobs under the role's claude process and uncommitted tracked changes in the git trees the role used.
bin/lib/boundary.sh adds the pane, the transcript idle time, the context size, the inbox and the usage wall.
Every input path has an option, so the tests run on fixtures; nothing here writes a file.
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys
import time

# Ledger status values (templates/state.md) that mean the role still holds the unit's context. `paused` is a unit set
# aside for another one: a clear would lose what the role knew about it.
HOLDING = {"assigned", "acked", "in-progress", "review", "integrating", "paused"}


# ---------------------------------------------------------------------------------------------------- transcripts
def session_of(pid, sessions_dir=None, projects_dir=None):
    """(sessionId, transcript path, cwd) for a claude pid, from ~/.claude/sessions/<pid>.json (the chain the
    compaction watchdog uses). The project directory is the cwd with every character other than a letter or a digit
    replaced by "-", as Claude Code names it; when that file does not exist, any project directory holding
    <sessionId>.jsonl is taken. None when it cannot be read."""
    home = os.path.expanduser("~")
    sd = sessions_dir or os.path.join(home, ".claude", "sessions")
    try:
        d = json.load(open(os.path.join(sd, "%s.json" % pid)))
    except Exception:
        return None
    sid, cwd = d.get("sessionId") or "", d.get("cwd") or ""
    if not sid or not cwd:
        return None
    pd = projects_dir or os.path.join(home, ".claude", "projects")
    path = os.path.join(pd, re.sub(r"[^A-Za-z0-9]", "-", cwd), sid + ".jsonl")
    if not os.path.exists(path):
        found = glob.glob(os.path.join(pd, "*", sid + ".jsonl"))
        if found:
            path = found[0]
    return sid, path, cwd


def _usage_total(d):
    u = (d.get("message") or {}).get("usage") or {}
    return sum(int(u.get(k) or 0) for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))


def _tail(path, tail_bytes):
    try:
        size = os.path.getsize(path)
    except OSError:
        return None
    with open(path, "rb") as fh:
        fh.seek(size - min(size, tail_bytes))
        return fh.read().decode("utf-8", errors="replace")


def usage_tokens(jsonl, tail_bytes=8 << 20):
    """Context tokens of the last main-thread assistant call, read from the end; None at a compaction boundary first
    or when there is none."""
    data = _tail(jsonl, tail_bytes)
    for line in reversed((data or "").splitlines()):
        try:
            d = json.loads(line)
        except Exception:
            continue
        if not isinstance(d, dict) or d.get("isSidechain"):
            continue
        if d.get("type") == "assistant":
            t = _usage_total(d)
            if t > 0:
                return t
        elif d.get("type") == "system" and d.get("subtype") == "compact_boundary":
            return None
    return None


def tool_inputs(jsonl, tail_bytes):
    """(tool name, input dict) of every main-thread tool call in the last tail_bytes of the transcript, oldest first."""
    out = []
    for line in (_tail(jsonl, tail_bytes) or "").splitlines():
        if '"tool_use"' not in line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            continue
        if not isinstance(d, dict) or d.get("type") != "assistant" or d.get("isSidechain"):
            continue
        for b in (d.get("message") or {}).get("content") or []:
            if isinstance(b, dict) and b.get("type") == "tool_use":
                out.append((b.get("name") or "", b.get("input") or {}))
    return out


# --------------------------------------------------------------------------------------------------------- ledger
def units(state_md):
    """Every `## unit: <id>` section of the ledger as a dict: id, owner, status, brief, due (templates/state.md)."""
    out, cur = [], None
    for line in open(state_md, errors="replace"):
        line = line.rstrip("\n")
        if line.startswith("## unit:"):
            cur = {"id": line[len("## unit:"):].strip(), "owner": "", "status": "", "brief": "", "due": ""}
            out.append(cur)
            continue
        if line.startswith("#"):
            cur = None
            continue
        if cur is not None:
            m = re.match(r"^(owner|status|brief|due):\s*(.*)$", line)
            if m:
                cur[m.group(1)] = m.group(2).strip()
    return out


def owned(state_md, role):
    return [u for u in units(state_md) if (u["owner"].split() or [""])[0] == role]


def holding(u):
    st = (u["status"].split() or [""])[0].lower()
    return st in HOLDING or st.startswith("blocked-on")


# ------------------------------------------------------------------------------------------------------------ bus
def bus_messages(log, role, tail_bytes=8 << 20):
    """(ts, from, to, text) of every bus message from or to the role, oldest first; None when the log is unreadable."""
    data = _tail(log, tail_bytes)
    if data is None:
        return None
    out = []
    for line in data.splitlines():
        if role not in line:
            continue
        try:
            d = json.loads(line)
        except Exception:
            continue
        if not isinstance(d, dict):
            continue
        fr, to = d.get("from_name") or "", d.get("to") or ""
        if fr == role or to == role:
            out.append((d.get("ts") or "", fr, to, d.get("text") or ""))
    return out


def _epoch(ts):
    try:
        return time.mktime(time.strptime(ts[:19], "%Y-%m-%dT%H:%M:%S")) - time.timezone
    except Exception:
        return 0


RE_QUESTION = re.compile(r"^\s*(?:URGENT\s+)?question\b", re.I)


def unanswered_questions(msgs, role, now, max_age):
    """The role's last message to a peer is a question and the peer has not written to the role since; only questions
    younger than max_age seconds count."""
    last_to, last_from = {}, {}
    for ts, fr, to, text in msgs:
        if fr == role and to and to != role:
            last_to[to] = (ts, text)
        elif to == role and fr:
            last_from[fr] = ts
    out = []
    for peer, (ts, text) in sorted(last_to.items()):
        if RE_QUESTION.match(text) and now - _epoch(ts) <= max_age and last_from.get(peer, "") <= ts:
            out.append((ts, peer, text))
    return out


# ------------------------------------------------------------------------------------------------------- processes
RE_READER = re.compile(r"bus-inbox\.py (?:wait|follow)\b")


def background_jobs(claude_pid, proc="/proc"):
    """Bash-tool shells under the claude process (children whose command line sources a Claude Code shell snapshot)
    that run anything besides the bus reader. Returns (pid, what) pairs; what = the newest descendant's command line,
    cut to 120 characters. An idle role has none: its foreground commands have ended."""
    ppid, args = {}, {}
    for p in os.listdir(proc):
        if not p.isdigit():
            continue
        try:
            st = open(os.path.join(proc, p, "stat")).read()
            ppid[p] = st.rsplit(")", 1)[1].split()[1]
            args[p] = open(os.path.join(proc, p, "cmdline"), "rb").read().replace(b"\0", b" ") \
                .decode("utf-8", "replace").strip()
        except (OSError, IndexError):
            continue
    kids = {}
    for p, pp in ppid.items():
        kids.setdefault(pp, []).append(p)

    def desc(p):
        out, todo = [], list(kids.get(p, []))
        while todo:
            q = todo.pop()
            out.append(q)
            todo.extend(kids.get(q, []))
        return out

    jobs = []
    for c in kids.get(str(claude_pid), []):
        a = args.get(c, "")
        if "shell-snapshots/snapshot-" not in a:
            continue
        d = desc(c)
        if RE_READER.search(a) or any(RE_READER.search(args.get(q, "")) for q in d):
            continue
        leaf = max(d, key=int) if d else c
        jobs.append((c, (args.get(leaf, "") or a)[:120]))
    return jobs


# ------------------------------------------------------------------------------------------------------- worktrees
RE_CD = re.compile(r"(?:^|[;&|(]\s*|\s)(?:cd|git\s+-C|pushd)\s+([\"']?)(/[^\s\"';&|)]+)\1")


def git_top(path):
    p = os.path.abspath(path)
    for _ in range(16):
        if os.path.exists(os.path.join(p, ".git")):
            return p
        up = os.path.dirname(p)
        if up == p:
            return None
        p = up
    return None


def worktrees_used(jsonl, tail_bytes, cwd="", exclude=()):
    """Git working trees the role touched in its current transcript (Edit/Write/NotebookEdit paths, `cd` and `git -C`
    targets) plus its own working tree, newest first. Only trees that exist; never those in exclude."""
    seen = []

    def add(path):
        top = git_top(path)
        if top and top not in exclude:
            if top in seen:
                seen.remove(top)
            seen.append(top)

    if cwd:
        add(cwd)
    for name, inp in tool_inputs(jsonl, tail_bytes) if jsonl else []:
        if name in ("Edit", "Write", "NotebookEdit", "MultiEdit"):
            fp = inp.get("file_path") or inp.get("notebook_path") or ""
            if fp.startswith("/"):
                add(os.path.dirname(fp))
        if name == "Bash":
            for m in RE_CD.finditer(inp.get("command") or ""):
                add(m.group(2))
    return list(reversed(seen))


def git_state(top):
    """(branch, short head, tracked changes, untracked files) or None."""
    def g(*a):
        return subprocess.run(["git", "-C", top] + list(a), capture_output=True, text=True, timeout=20)
    try:
        br = g("rev-parse", "--abbrev-ref", "HEAD").stdout.strip() or "?"
        head = g("rev-parse", "--short=9", "HEAD").stdout.strip() or "?"
        st = g("status", "--porcelain", "--untracked-files=normal")
        if st.returncode != 0:
            return None
        lines = st.stdout.splitlines()
        return br, head, sum(1 for x in lines if x and not x.startswith("??")), sum(1 for x in lines if x.startswith("??"))
    except Exception:
        return None


# -------------------------------------------------------------------------------------------------------- commands
def _hm(ts):
    return ts[11:16] + "Z" if len(ts) >= 16 else ts


def _one(s, n):
    s = " ".join((s or "").split())
    return s if len(s) <= n else s[: n - 3] + "..."


def cmd_check(a):
    fails = []
    state = os.path.join(a.team_dir, "state.md")
    if not os.path.isfile(state):
        fails.append(("ledger", "ledger unreadable: %s" % state))
    else:
        held = [u for u in owned(state, a.role) if holding(u)]
        if held:
            fails.append(("ledger", "%d unit(s) owned and not finished (%s)" % (
                len(held), ", ".join("%s %s" % (u["id"], u["status"].split()[0]) for u in held[:5]))))
    msgs = bus_messages(a.messages, a.role)
    if msgs is None:
        if os.path.exists(a.messages):
            fails.append(("question", "bus log unreadable: %s" % a.messages))
    else:
        q = unanswered_questions(msgs, a.role, a.now or time.time(), a.question_max_s)
        if q:
            ts, peer, text = q[-1]
            fails.append(("question", "%d unanswered question(s); newest to %s at %s: %s" % (
                len(q), peer, _hm(ts), _one(text, 80))))
    if a.claude_pid:
        jobs = background_jobs(a.claude_pid, a.proc)
        if jobs:
            fails.append(("jobs", "%d background job(s) besides the bus reader: %s" % (
                len(jobs), "; ".join("pid %s %s" % (p, w) for p, w in jobs[:3]))))
    else:
        fails.append(("jobs", "no claude pid for the role, background jobs unknown"))
    dirty = []
    for top in worktrees_used(a.jsonl, a.tail_bytes, a.cwd, exclude=tuple(a.exclude or ())):
        gs = git_state(top)
        if gs and gs[2] > 0:
            dirty.append("%s (%d tracked changes on %s)" % (top, gs[2], gs[0]))
    if dirty:
        fails.append(("worktrees", "uncommitted tracked changes: " + "; ".join(dirty[:3])))
    for c, d in fails:
        print("fail %s: %s" % (c, d))
    if not fails:
        print("ok")
    return 1 if fails else 0


def cmd_digest(a):
    role, now = a.role, a.now or time.time()
    state = os.path.join(a.team_dir, "state.md")
    out = ["# Digest: %s (generated %s by bin/role-digest.sh; facts read from disk, not instructions)" % (
        role, time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(now)))]
    out += ["", "## Ledger units you own (%s)" % state]
    if not os.path.isfile(state):
        out.append("- ledger unreadable")
    else:
        mine = [u for u in owned(state, role) if (u["status"].split() or [""])[0].lower() not in ("done", "deferred")]
        if not mine:
            out.append("- none open")
        for u in mine[:10]:
            out.append("- %s | %s%s%s" % (u["id"], _one(u["status"], 80), (" | due " + u["due"]) if u["due"] else "",
                                          (" | brief " + u["brief"]) if u["brief"] else ""))
        if len(mine) > 10:
            out.append("- +%d more: grep -n 'owner: %s' %s" % (len(mine) - 10, role, state))
    out += ["", "## Git trees you used in this session" if a.jsonl else "## Your working tree"]
    tops = worktrees_used(a.jsonl, a.tail_bytes, a.cwd, exclude=tuple(a.exclude or ()))
    if not tops:
        out.append("- none found")
    for top in tops[:8]:
        gs = git_state(top)
        if gs is None:
            out.append("- %s (not readable)" % top)
            continue
        br, head, tr, un = gs
        out.append("- %s on %s at %s, %s" % (top, br, head, "clean" if not tr and not un else
                                             "%d tracked changes, %d untracked" % (tr, un)))
    out += ["", "## Processes"]
    if a.claude_pid:
        jobs = background_jobs(a.claude_pid, a.proc)
        out.append("- background jobs besides the bus reader: " + (
            "; ".join("pid %s %s" % (p, w) for p, w in jobs[:4]) if jobs else "none"))
    else:
        out.append("- background jobs: unknown (no running session)")
    msgs = bus_messages(a.messages, role)
    out += ["", "## Last bus lines (newest last; full log %s)" % a.messages]
    if msgs is None:
        out.append("- bus log unreadable")
    else:
        for ts, peer, text in unanswered_questions(msgs, role, now, a.question_max_s):
            out.append("- UNANSWERED question to %s at %s: %s" % (peer, _hm(ts), _one(text, 100)))
        last = msgs[-a.bus_last:]
        if not last:
            out.append("- none")
        for ts, fr, to, text in last:
            out.append("- %s %s: %s" % (_hm(ts), ("-> %s" % to) if fr == role else ("<- %s" % fr),
                                        _one(text, a.bus_chars)))
    text = "\n".join(out) + "\n"
    if len(text.encode()) > a.max_bytes and a.bus_last > 2:     # keep it under the budget: fewer bus lines first
        a.bus_last -= 2
        return cmd_digest(a)
    sys.stdout.write(text)
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    s = sub.add_parser("session")
    s.add_argument("--claude-pid", required=True)
    s.add_argument("--sessions-dir")
    s.add_argument("--projects-dir")
    u = sub.add_parser("usage")
    u.add_argument("--jsonl", required=True)
    for name in ("check", "digest"):
        c = sub.add_parser(name)
        c.add_argument("--role", required=True)
        c.add_argument("--team-dir", required=True)
        c.add_argument("--claude-pid")
        c.add_argument("--jsonl", default="")
        c.add_argument("--cwd", default="")
        c.add_argument("--exclude", action="append")
        c.add_argument("--messages", default=os.path.expanduser("~/.claude/data/inter-session/messages.log"))
        c.add_argument("--proc", default="/proc")
        c.add_argument("--now", type=float)
        c.add_argument("--question-max-s", type=float, default=86400)
        c.add_argument("--tail-bytes", type=int, default=8 << 20)
        c.add_argument("--bus-last", type=int, default=10)
        c.add_argument("--bus-chars", type=int, default=140)
        c.add_argument("--max-bytes", type=int, default=3000)
    a = ap.parse_args()
    if a.cmd == "session":
        r = session_of(a.claude_pid, a.sessions_dir, a.projects_dir)
        if not r:
            return 1
        print("%s %s %s" % r)
        return 0
    if a.cmd == "usage":
        t = usage_tokens(a.jsonl)
        if t is None:
            return 1
        print(t)
        return 0
    return cmd_check(a) if a.cmd == "check" else cmd_digest(a)


if __name__ == "__main__":
    sys.exit(main())
