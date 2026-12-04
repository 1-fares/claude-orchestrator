#!/usr/bin/env bash
# usage-wall.sh: does the account's usage limit still stand? Sourced by api-watchdog (native usage wait, section E).
#
# usage_wall_state [now]: prints "walled <rateLimitType> <resetsAt>" and returns 0 while the limit stands; prints
# "clear" and returns 1 otherwise (no refusal on record, a real call after the newest refusal, or its reset has
# passed). Prints "unknown" and returns 2 when the reader failed (no python3, a bad seam value, any error while
# reading); callers then act as they would without this check. A single unreadable file is skipped.
#
# The limit belongs to the account, not to a pane, so every Claude Code transcript of this user counts: a refused
# call is a record with a top-level quotaLimits {status: rejected}, a real call an assistant record whose model is
# not <synthetic>. The reset time alone is not enough: after an operator switched account, every refusal on record
# still named the old reset, hours ahead, while calls were answered again. A waiting role writes no real call of its
# own, so only the other sessions' transcripts can show such an early end; that is why the whole account is read
# and not the role's own transcript (api-watchdog's usage_wall_reset reads that one, for the reset time).
# Files are read newest first (by mtime) and the scan stops at the first file older than the newest record found,
# which cannot change the answer; only the last USAGE_WALL_TAIL_BYTES of each file are read.
# Seams: USAGE_WALL_PROJECTS_DIR (default ~/.claude/projects), USAGE_WALL_LOOKBACK_SEC (default 8 days),
# USAGE_WALL_TAIL_BYTES (default 262144).
usage_wall_state() {
  local now="${1:-$(date +%s)}"
  # Any unexpected error in the reader exits 2 (unknown), never 1: an uncaught exception would otherwise read as
  # "clear".
  USAGE_WALL_NOW="$now" \
  USAGE_WALL_DIR="${USAGE_WALL_PROJECTS_DIR:-$HOME/.claude/projects}" \
  USAGE_WALL_LOOKBACK="${USAGE_WALL_LOOKBACK_SEC:-691200}" \
  USAGE_WALL_TAIL="${USAGE_WALL_TAIL_BYTES:-262144}" \
  python3 -I -c '
import glob, json, os, sys
from datetime import datetime
def ts(s):
    try:
        return datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
    except Exception:
        return None
def main():
    now = int(os.environ["USAGE_WALL_NOW"]); look = int(os.environ["USAGE_WALL_LOOKBACK"]); tail = int(os.environ["USAGE_WALL_TAIL"])
    files = []
    for f in glob.glob(os.path.join(os.environ["USAGE_WALL_DIR"], "*", "*.jsonl")):
        try:
            m = os.path.getmtime(f)
        except OSError:
            continue
        if m >= now - look:
            files.append((m, f))
    files.sort(reverse=True)
    ok = 0.0; rej = 0.0; kind = None; reset = 0
    for m, f in files:
        if m < max(ok, rej):
            break
        try:
            with open(f, "rb") as fh:
                fh.seek(0, 2); size = fh.tell(); fh.seek(max(0, size - tail))
                data = fh.read().decode("utf-8", "replace")
        except OSError:
            continue
        for line in data.splitlines():
            if "\"assistant\"" not in line and "quotaLimits" not in line:
                continue
            try:
                d = json.loads(line)
            except Exception:
                continue
            if not isinstance(d, dict):
                continue
            t = ts(d.get("timestamp") or "")
            if t is None:
                continue
            q = d.get("quotaLimits")
            if isinstance(q, dict) and q.get("status") == "rejected":
                r = q.get("resetsAt")
                if t > rej:
                    rej = t; kind = q.get("rateLimitType") or "unknown"
                    reset = int(r) if isinstance(r, (int, float)) and not isinstance(r, bool) else 0
                continue
            if d.get("type") != "assistant" or d.get("isApiErrorMessage"):
                continue
            msg = d.get("message")
            if isinstance(msg, dict) and msg.get("model") and msg.get("model") != "<synthetic>" and t > ok:
                ok = t
    if rej > ok and reset > now:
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
