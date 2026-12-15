#!/usr/bin/env bash
# usage-wall.sh: does the account's usage limit still stand? Sourced by api-watchdog (native usage wait, section E).
#
# usage_wall_state [now] [role transcript]: prints "walled <rateLimitType> <resetsAt>" and returns 0 while the limit
# stands; prints "clear" and returns 1 otherwise (no refusal on record, a real call answered after the newest refusal,
# or its reset has passed). Prints "unknown" and returns 2 when the reader failed (no python3, a bad seam value, any
# error while reading); callers then act as they would without this check. A single unreadable file is skipped.
#
# The limit belongs to the account, not to a pane, so every Claude Code transcript of this user counts: a refused
# call is a record with a top-level quotaLimits {status: rejected}, a real call an assistant record whose model is
# not <synthetic>. The reset time alone is not enough: after an operator switched account, every refusal on record
# still named the old reset, hours ahead, while calls were answered again. A waiting role writes no real call of its
# own, so only the other sessions' transcripts can show such an early end; that is why the whole account is read
# and not the role's own transcript (api-watchdog's usage_wall_reset reads that one, for the reset time).
#
# Which answers end a refusal. A later answer alone proves nothing in two cases, and each released a waiting role
# into a limit that still stood:
#   - A call already running when the limit was reached is still answered. So the CALL must have begun after the
#     refusal: its begin is the last user, attachment, system, api-request or refusal record before the first record
#     of the answer (one answer is several records with one message id). A begin that is not in the part of the file
#     that was read does not count; the session's next call does.
#   - A limit for one model family (seven_day_opus) leaves the other families working. So the answer must come from
#     that family. A type that names neither the whole account (five_hour, seven_day, overage) nor a family
#     (seven_day_overage_included) is taken to be for the family the refused session used last; when that is not in
#     the part read either, any answer counts.
# With the transcript of a role, a limit for another family than the role's is no limit for it and is left out: the
# role's family is that of its last answer or of its last refusal. Without one, every refusal counts.
#
# Files are read newest first (by mtime). The scan stops at the first file older than the newest refusal found, or than
# the last answered call of the role's own family: nothing in an older file can change the answer. While only calls of
# other families, or no role, are known, older files are searched for refusals. Only the last USAGE_WALL_TAIL_BYTES of
# each file are read.
# Seams: USAGE_WALL_PROJECTS_DIR (default ~/.claude/projects), USAGE_WALL_LOOKBACK_SEC (default 8 days),
# USAGE_WALL_TAIL_BYTES (default 262144).
usage_wall_state() {
  local now="${1:-$(date +%s)}"
  # Any unexpected error in the reader exits 2 (unknown), never 1: an uncaught exception would otherwise read as
  # "clear".
  USAGE_WALL_NOW="$now" USAGE_WALL_ROLE="${2:-}" \
  USAGE_WALL_DIR="${USAGE_WALL_PROJECTS_DIR:-$HOME/.claude/projects}" \
  USAGE_WALL_LOOKBACK="${USAGE_WALL_LOOKBACK_SEC:-691200}" \
  USAGE_WALL_TAIL="${USAGE_WALL_TAIL_BYTES:-262144}" \
  python3 -I -c '
import glob, json, os, re, sys
from datetime import datetime
WHOLE_ACCOUNT = ("five_hour", "seven_day", "overage", "unknown")
BEGINS = ("user", "attachment", "system", "api-request")
tail = int(os.environ["USAGE_WALL_TAIL"])
def ts(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None
def family(model):      # "claude-opus-5-5" and "claude-3-5-opus-..." -> "opus"
    m = re.search(r"claude-(?:[0-9][0-9-]*-)?([a-z]+)", model or "")
    return m.group(1) if m else (model or None)
def limit_family(kind, last):      # None: the limit is for the whole account, or its family cannot be told
    if kind in WHOLE_ACCOUNT:
        return None
    m = re.search(r"(?:^|_)(opus|sonnet|haiku|fable)(?:_|$)", kind)
    return m.group(1) if m else last
def read(path):
    with open(path, "rb") as fh:
        fh.seek(0, 2); size = fh.tell(); fh.seek(max(0, size - tail))
        return fh.read()
def records(data):
    """("refused", time, kind, reset, family) and ("answer", begin or None, family) in file order."""
    begin = last = None; answers = {}
    for line in data.decode("utf-8", "replace").splitlines():
        try:
            d = json.loads(line)
        except Exception:
            continue
        t = ts(d.get("timestamp") or "") if isinstance(d, dict) else None
        if t is None:
            continue
        q = d.get("quotaLimits")
        if isinstance(q, dict) and q.get("status") == "rejected":
            r = q.get("resetsAt"); kind = q.get("rateLimitType") or "unknown"; begin = t
            yield ("refused", t, kind, int(r) if isinstance(r, (int, float)) and not isinstance(r, bool) else 0, limit_family(kind, last))
            continue
        msg = d.get("message")
        if d.get("type") == "assistant":
            model = msg.get("model") if isinstance(msg, dict) and not d.get("isApiErrorMessage") else None
            if not model or model == "<synthetic>":
                continue
            last = family(model); mid = msg.get("id")
            if mid is None or mid not in answers:
                answers[mid] = begin
            yield ("answer", answers[mid], last)
        elif d.get("type") in BEGINS:
            begin = t
def main():
    now = int(os.environ["USAGE_WALL_NOW"]); look = int(os.environ["USAGE_WALL_LOOKBACK"])
    mine = None      # the model family of the role
    if os.environ["USAGE_WALL_ROLE"]:
        try:
            for r in records(read(os.environ["USAGE_WALL_ROLE"])):
                mine = r[-1] or mine
        except OSError:
            pass
    files = []
    for f in glob.glob(os.path.join(os.environ["USAGE_WALL_DIR"], "*", "*.jsonl")):
        try:
            m = os.path.getmtime(f)
        except OSError:
            continue
        if m >= now - look:
            files.append((m, f))
    files.sort(reverse=True)
    rej = 0.0; kind = fam = None; reset = 0; begun = {}      # begun: family -> begin of its last answered call
    for m, f in files:
        if m < max(rej, begun.get(mine, 0.0) if mine else 0.0):
            break
        try:
            data = read(f)
        except OSError:
            continue
        if m < max(begun.values(), default=0.0) and b"quotaLimits" not in data:
            continue
        for r in records(data):
            if r[0] == "answer":
                if r[1] is not None and r[1] > begun.get(r[2], 0.0):
                    begun[r[2]] = r[1]
            elif r[1] > rej and not (mine and r[4] and r[4] != mine):
                rej, kind, reset, fam = r[1:]
    ended = begun.get(fam, 0.0) if fam else max(begun.values(), default=0.0)
    if rej and ended < rej and reset > now:
        print("walled", kind, reset); return 0
    print("clear"); return 1
try:
    rc = main()
except Exception:
    rc = 2
sys.exit(rc)
' 2>/dev/null
  local rc=$?
  [ "$rc" = 0 ] && return 0
  [ "$rc" = 1 ] && return 1
  echo unknown; return 2
}
