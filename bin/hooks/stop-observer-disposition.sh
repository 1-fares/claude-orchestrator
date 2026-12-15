#!/usr/bin/env bash
# Stop hook: the orchestrator may not end its turn while the observer's newest pass asks for a decision that
# observer/dispositions.md does not hold (roles/orchestrator.md, "Record your dispositions").
#
# Seen in a real run: the orchestrator got the observer's headline, acted on that one point and ended the turn.
# The other findings of the pass stayed undecided until the next pass, hours later, raised them again. Only the
# harness sees the turn end, so the check lives here, beside stop-bus-reader.sh.
#
# Verdict (bin/lib/observer_disposition_due.py, which says what a pass "asks" and what counts as decided):
#   due                          -> block, naming the pass, what it asks and the line to write
#   ok / stale / nopass          -> allow
#   not the orchestrator's session, or no observer history in this run -> allow
# A block is exit 2 with the reason on stderr, which Claude Code hands to the model; no JSON is built, so no
# helper can fail between the verdict and the block. Claude Code reads exit 2 as "the hook script is missing", and
# lets the turn end, when stdout is empty and stderr says "No such file" or "can't open" (hooks reference, exit
# code 2). So nothing but the reason goes to stderr: the checker's own stderr and its unknown output go to the log.
# FAIL CLOSED: a checker that is missing, crashes, hangs past STOP_OBSERVER_TIMEOUT (5 s) or prints anything
# unknown blocks too, with that as the reason. This cannot hold a session: this hook blocks once per turn (may_block
# below), so a broken checker costs one extra step per turn and says what to repair.
# Which session is the orchestrator's: the one whose Claude Code pid is in the argv of the bus listener named in
# the inbox, `_pump orchestrator <pid>` (the first rule of stop-bus-reader.sh). With no live listener the session
# cannot be named, and stop-bus-reader.sh blocks that turn end for its own reason. A `claude -p` that the
# orchestrator runs (a judge, the observer) has another pid, so it is not gated.
# Env: STOP_OBSERVER_MAX_AGE_S (86400; an older pass is not judged), OBSERVER_RENUDGE_SEC (14400; how long a
# decision covers the same findings in later passes). Tests only: STOP_OBSERVER_CC_PID, STOP_OBSERVER_CHECKER,
# STOP_OBSERVER_LOG, STOP_OBSERVER_TIMEOUT; BUS_INBOX_DIR as bus-inbox.py honours it.
input="$(cat 2>/dev/null)"
[ -n "${TEAM_DIR:-}" ] && [ -e "$TEAM_DIR/observer/history.md" ] || exit 0
here="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd)"
CHECKER="${STOP_OBSERVER_CHECKER:-$here/bin/lib/observer_disposition_due.py}"
LOG="${STOP_OBSERVER_LOG:-$TEAM_DIR/audit/stop-observer-disposition.log}"
num() { case "$1" in ''|*[!0-9]*|?????????*) echo "$2" ;; *) echo "$1" ;; esac; }
TMO="$(num "${STOP_OBSERVER_TIMEOUT:-}" 5)"; [ "$TMO" -ge 1 ] || TMO=5   # `timeout 0` means no timeout
log() { mkdir -p "$(dirname "$LOG")" 2>/dev/null
  [ "$(stat -c %s "$LOG" 2>/dev/null || echo 0)" -ge 1048576 ] && mv -f -- "$LOG" "$LOG.1" 2>/dev/null
  printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" 2>/dev/null >> "$LOG"; }
block() { may_block || exit 0; log "BLOCK $1"; printf '%s\n' "$2" >&2; exit 2; }
broken() {
  block "the check failed: $1" "the check for an undecided observer pass could not run ($1), so it is not known whether one is open. Read $TEAM_DIR/observer/latest.md and compare it with $TEAM_DIR/observer/dispositions.md yourself, and have $CHECKER repaired (log: $LOG). This hook does not block the same turn twice."
}

# claude_at_or_above <pid>: the nearest claude process at or above <pid> (stop-bus-reader.sh's rule), else -1
claude_at_or_above() {
  local pid=$1 exe rest i=0
  while [ "$pid" -gt 1 ] 2>/dev/null && [ $i -lt 64 ]; do
    i=$((i+1))
    exe="$(tr '\0' '\n' 2>/dev/null < "/proc/$pid/cmdline" | head -1)"; exe="${exe##*/}"; exe="${exe,,}"
    rest="$(tr '\0' ' ' 2>/dev/null < "/proc/$pid/cmdline" | cut -d' ' -f2-)"; rest="${rest,,}"
    case "$exe" in claude|claude-*) echo "$pid"; return ;; esac
    case "$exe" in node|node.exe) case "$rest" in */claude*|*claude-code*|*/.claude/*) echo "$pid"; return ;; esac ;; esac
    pid="$(awk '{print $4}' "/proc/$pid/stat" 2>/dev/null)"; [ -n "$pid" ] || break
  done
  echo -1
}
cc="${STOP_OBSERVER_CC_PID:-$(claude_at_or_above "$PPID")}"
[ "$cc" != -1 ] || exit 0
read -r pump _ 2>/dev/null < "${BUS_INBOX_DIR:-$TEAM_DIR/bus-inbox}/orchestrator.pid" || [ -n "$pump" ] || exit 0
case "$pump" in ''|*[!0-9]*) exit 0 ;; esac
argv=" $(tr '\0' ' ' 2>/dev/null < "/proc/$pump/cmdline") "
case "$argv" in *" _pump orchestrator $cc "*) ;; *) exit 0 ;; esac

# may_block: record a block and return 0, or return 1 when this hook may not block now. stop_hook_active is true after a
# block by any Stop hook, so it says only that the turn goes on; the marker says that this hook blocked in it. cleared()
# moves the marker aside at a turn's first end and when the condition is met, so one turn gets one block, and a second
# only when the condition was met in between and is not any more. When no marker can be written, only a turn's first end
# is blocked.
active=0; own="$TEAM_DIR/health/stop-observer-disposition.blocked"
# A key with unescaped quotes is the hook's own field: inside the message text every quote is escaped.
[[ "$input" =~ \"stop_hook_active\"[[:space:]]*:[[:space:]]*true ]] && active=1
cleared() { [ ! -e "$own" ] || mv -f -- "$own" "$own.cleared" 2>/dev/null; }
may_block() {
  if [ "$active" = 1 ] && [ -e "$own" ]; then log "already blocked in this turn: allowed"; return 1; fi
  if { mkdir -p "$TEAM_DIR/health" && : > "$own"; } 2>/dev/null || [ "$active" = 0 ]; then return 0; fi
  log "$own cannot be written: allowed (fail open)"; return 1
}
[ "$active" = 1 ] || cleared

[ -r "$CHECKER" ] || broken "$CHECKER is missing or not readable"
mkdir -p "$(dirname "$LOG")" 2>/dev/null
errto=/dev/null; { : >> "$LOG"; } 2>/dev/null && errto="$LOG"
out="$(timeout -k 1 "$TMO" python3 -I "$CHECKER" "$TEAM_DIR" --max-age "$(num "${STOP_OBSERVER_MAX_AGE_S:-}" 86400)" \
  --repeat "$(num "${OBSERVER_RENUDGE_SEC:-}" 14400)" 2>> "$errto")"; rc=$?
case "$rc" in
  0) ;;
  124|137) broken "no verdict from $CHECKER within ${TMO}s" ;;
  *) broken "$CHECKER ended with exit code $rc" ;;
esac
re='^due ([0-9TZ:-]+) ([0-9]+) ([^[:cntrl:]]+)$'
case "$out" in
  "ok "*|"stale "*|nopass) cleared; exit 0 ;;
esac
if ! [[ "$out" =~ $re ]]; then
  log "unknown verdict: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"; broken "$CHECKER printed an unknown verdict"
fi
stamp="${BASH_REMATCH[1]}" age="${BASH_REMATCH[2]}" asks="${BASH_REMATCH[3]}"
block "pass $stamp ($((age / 60)) min old) is undecided: $asks" "observer pass $stamp ran $((age / 60)) min ago and asks for a decision ($asks); no line in $TEAM_DIR/observer/dispositions.md answers it. Before ending the turn, read $TEAM_DIR/observer/latest.md (the same text is under '=== $stamp ===' in history.md there), decide every recommendation and every failed audit item, and append one line for each:
$stamp | ACCEPTED|DECLINED | <recommendation or audit item> | <why>
This hook does not block the same turn twice."
