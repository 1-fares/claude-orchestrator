#!/usr/bin/env python3
"""observer_disposition_due.py <team_dir> [--max-age S] [--repeat S] [--now EPOCH]

Is the observer's newest pass still owed a decision? Read by the orchestrator's Stop hook
(bin/hooks/stop-observer-disposition.sh) at every turn end; nothing here writes a file.

  pass     the newest `=== <ISO> ===` block of observer/history.md that holds an answer. A block that says
           MODEL CALL FAILED recommended nothing, so the pass before it is judged.
  asks     its VERDICT tokens differ from the default (team=hold models=keep host=ok flags=none, read as
           _verdict_sig in bin/lib/observer-nudge.sh reads them), or one of its AUDIT-<x> lines says FAIL.
           A pass that asks for nothing is owed nothing.
  decided  observer/dispositions.md has a line whose first field is the pass's stamp:
             <stamp> | ACCEPTED|DECLINED | <recommendation> | <why>
           (to the minute). Or the same decision stands: a pass less than --repeat seconds older (default
           14400, the observer's own re-nudge window) has such a line, with the same verdict, and every audit
           item that fails now failed then. Without this rule the default cadence of 15 minutes would ask for
           the same line again at almost every turn end.

Prints one line, exit 0:
  due <stamp> <age_s> <what it asks>
  ok <stamp> nothing-asked|decided|repeat
  stale <stamp> <age_s>      older than --max-age (default 86400): not judged
  nopass                     no answered pass in observer/history.md
Any other outcome is an error: exit 3 with one line on stderr (the caller decides what that means).
"""
import argparse
import collections
import os
import re
import sys
import time
from datetime import datetime, timezone

# history.md only grows between two runs of bin/dreamer.sh; this much of its end holds days of passes.
TAIL_BYTES = 2 * 1024 * 1024
STAMP = re.compile(r"^=== (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z) ===$")
LINE = re.compile(r"^\s*(?:[-*]\s+)?(\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(?::\d{2})?Z\s*\|\s*(?:ACCEPTED|DECLINED)\s*\|\s*[^|\s][^|]*\|\s*\S")
AUDIT = re.compile(r"^\W*AUDIT-\W*([a-z])\b(.*)$", re.I)
RESULT = re.compile(r"\b(PASS|FAIL|UNKNOWN)\b")
FIELDS = ("team", "models", "host", "flags")
DEFAULT = ("hold", "keep", "ok", "none")
Pass = collections.namedtuple("Pass", "stamp epoch verdict fails")


def parse_pass(stamp, body):
    """The pass, or None when its model call failed."""
    if any(line.startswith("MODEL CALL FAILED:") for line in body[:1]):
        return None
    text = "\n".join(body)
    verdict = []
    for field in FIELDS:
        m = re.search(field + r"=([a-z]+)", text, re.I)
        verdict.append(m.group(1).lower() if m else "?")
    fails = set()
    for line in body:
        m = AUDIT.match(line)
        r = RESULT.search(m.group(2)) if m else None
        if r and r.group(1) == "FAIL":
            fails.add(m.group(1).lower())
    epoch = int(datetime.strptime(stamp, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp())
    return Pass(stamp, epoch, tuple(verdict), frozenset(fails))


def answered_passes(path):
    """The answered passes in the end of history.md, oldest first."""
    with open(path, "rb") as f:
        size = os.fstat(f.fileno()).st_size
        f.seek(max(0, size - TAIL_BYTES))
        lines = f.read().decode("utf-8", "replace").split("\n")
    if size > TAIL_BYTES:
        lines = lines[1:]
    blocks = []
    for line in lines:
        m = STAMP.match(line)
        if m:
            blocks.append((m.group(1), []))
        elif blocks:
            blocks[-1][1].append(line)
    return [p for p in (parse_pass(*b) for b in blocks) if p]


def decided_minutes(path):
    """The passes named by a disposition line, as YYYY-MM-DDTHH:MM."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return {m.group(1) for m in map(LINE.match, f) if m}
    except FileNotFoundError:
        return set()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("team_dir")
    ap.add_argument("--max-age", type=int, default=86400)
    ap.add_argument("--repeat", type=int, default=14400)
    ap.add_argument("--now", type=int, default=None)
    a = ap.parse_args()
    now = int(time.time()) if a.now is None else a.now
    obs = os.path.join(a.team_dir, "observer")
    passes = answered_passes(os.path.join(obs, "history.md"))
    if not passes:
        return "nopass"
    p = passes[-1]
    if p.verdict == DEFAULT and not p.fails:
        return "ok %s nothing-asked" % p.stamp
    decided = decided_minutes(os.path.join(obs, "dispositions.md"))
    if p.stamp[:16] in decided:
        return "ok %s decided" % p.stamp
    for q in passes[:-1]:
        if (p.epoch - q.epoch < a.repeat and q.stamp[:16] in decided
                and p.verdict in (q.verdict, DEFAULT) and p.fails <= q.fails):
            return "ok %s repeat" % p.stamp
    age = now - p.epoch
    if age > a.max_age:
        return "stale %s %d" % (p.stamp, age)
    asks = []
    if p.verdict != DEFAULT:
        asks.append("VERDICT " + " ".join("%s=%s" % fv for fv in zip(FIELDS, p.verdict)))
    if p.fails:
        asks.append("FAIL on " + " ".join("AUDIT-" + x for x in sorted(p.fails)))
    return "due %s %d %s" % (p.stamp, max(age, 0), ", ".join(asks))


if __name__ == "__main__":
    try:
        print(main())
    except Exception as e:
        print("observer_disposition_due: %s: %s" % (type(e).__name__, e), file=sys.stderr)
        sys.exit(3)
