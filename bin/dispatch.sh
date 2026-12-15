#!/usr/bin/env bash
# dispatch.sh <role> <brief> [--unit <UNIT>] [--note "<short text>"] [--dry-run] [--rebrief-only]
# dispatch.sh <role> --idle [--dry-run] [--rebrief-only]
# The orchestrator's one way to hand a role its next unit. Run it from the orchestrator's Bash tool: the bus line goes
# out through the /is skill's send.py, which sends as the session it runs under.
#
# Why: a worker that has finished a unit still carries that unit's whole context into the next one, and every call of
# the next unit pays for it until a compaction. When the role is at a unit boundary (bin/lib/boundary.sh: listed in
# clear-at-dispatch.roles, idle, input box empty, inbox delivered, a current handoff note for every unit it holds, no
# unanswered question, no background job, its git trees committed, no API stall, context of at least
# CLEAR_MIN_TOKENS; the unit being dispatched does not count while the role has not started it), it is cleared and
# re-briefed instead of being sent a bus line: the digest is written (bin/role-digest.sh), /clear is typed into its
# pane, and a one-line re-brief names the digest and the brief. The role's rules are in its system prompt
# (bin/lib/role-launch.sh), which a /clear keeps. Otherwise the brief goes out on the bus, as before:
#   dispatch <UNIT>: brief <path>. <note> Start it; record the start with status-line.sh, not a bus ack.
# The orchestrator is never cleared by this path. bin/hooks/gate-bus-send.sh refuses a raw bus send from the
# orchestrator whose text starts with "dispatch", so this script is the path.
#
# A role that is only not idle YET is waited for, up to DISPATCH_IDLE_WAIT_S (default 60) seconds in total: when the
# check fails on idle ("transcript changed Ns ago (needs Ms)"), the script sleeps M-N seconds and runs the whole check
# again. A wait longer than the budget left is not started: the transcript cannot age faster, so it would end on the
# same failure. A busy pane is not waited for: the end of the turn writes the transcript, so the idle clock starts
# again and cannot be met within the same budget. Any other failure, or the budget spent: the bus line, with the last
# failure as the reason. Measured on a live deployment before the wait: half of the dispatches went to the bus because
# the role's transcript had changed 3 to 47 seconds before. DISPATCH_IDLE_WAIT_S=0 turns the wait off; --dry-run waits
# the same way. dispatch.log records the seconds waited (waited=Ns) on its BUS, CLEAR and FAILED lines.
# When the ledger check fails because units the role holds have no current handoff note, the bus line names them and
# asks for the notes ($TEAM_DIR/handoff/<UNIT>.md), so that the next dispatch can clear.
# A bus line over DISPATCH_LINE_MAX (400) characters is written whole to $TEAM_DIR/dispatch-text/ and the line sent
# names that file, keeping the unit, the brief and the handoff request while they fit. The /is listener hands the role
# the first 400 characters of a message and a pointer into the bus log, so a longer line would lose its end, which is
# the handoff request.
#
# --idle is the idle clear of bin/compaction-watchdog.sh, which calls it: the same boundary check, clear and re-brief
# with no unit handed out (the re-brief says to wait for the next message). It sends nothing on the bus and waits for
# nothing. Exit 0 cleared and re-briefed (with --dry-run: would be); 3 not cleared, nothing typed (the role is not at a
# boundary, or the digest failed); 4 left alone (a dispatch to the role is running, or /clear could not be typed);
# 5 the re-brief was not typed: the role is idle with an empty context, and --idle --rebrief-only types the re-brief.
#
# The clear is driven here, synchronously (the smallest driver that works): the boundary is checked, /clear is typed
# with bin/lib/tmux-input.sh ti_send (it refuses a menu, a dialog or typed text, and confirms the submit), the pane's
# session is read until it changes (a /clear starts a new session), and the re-brief is typed (three tries). If /clear
# cannot be typed, nothing happened and the bus line goes out. If /clear went in and the re-brief did not, the role is
# idle with an empty context: this script says so and exits 1; retry with --rebrief-only, which types only the
# re-brief.
# Output: one line saying which path was taken, and why. Log: $TEAM_DIR/dispatch.log (an idle clear has brief=-).
# Exit 0 sent or cleared and re-briefed; 1 failed; 2 usage; --idle: above.
# Env (tests): DISPATCH_SEND (a command; role and text appended; default send.py of the /is skill), DISPATCH_BOUNDARY
# (a command printing a boundary line, exit 0 = at a boundary; default boundary_ok; gets the role and, with --unit,
# --dispatched-unit <UNIT>), DISPATCH_DIGEST (default bin/role-digest.sh), DISPATCH_WAIT_S (seconds to wait for the new
# session, default 15), DISPATCH_PAUSE (seconds between steps, default 2), DISPATCH_SLEEP (the sleep command of the idle
# wait, default sleep).
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  echo "usage: bin/dispatch.sh <role> <brief file> [--unit UNIT] [--note TEXT] [--dry-run] [--rebrief-only]" >&2
  echo "       bin/dispatch.sh <role> --idle [--dry-run] [--rebrief-only]" >&2; exit 2
}
role="${1:-}"; brief="${2:-}"
[ -n "$role" ] && [ -n "$brief" ] || usage
shift 2
unit="" note="" dry=0 only=0 idle=0
[ "$brief" != --idle ] || { idle=1; brief=-; }
while [ $# -gt 0 ]; do
  case "$1" in
    --unit) [ $# -ge 2 ] || usage; unit="$2"; shift 2 ;;
    --note) [ $# -ge 2 ] || usage; note="$2"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    --rebrief-only) only=1; shift ;;
    *) usage ;;
  esac
done
[ "$idle" = 0 ] || [ -z "$unit$note" ] || usage
[[ "$role" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || { echo "dispatch: bad role name '$role'" >&2; exit 2; }
[ "$role" != orchestrator ] || { echo "dispatch: the orchestrator does not dispatch to itself" >&2; exit 2; }
if [ -z "${TEAM_SESSION:-}" ] || ! declare -F tmux >/dev/null 2>&1; then
  # shellcheck source=bin/team-env.sh
  . "$repo/bin/team-env.sh" >/dev/null 2>&1 || { echo "dispatch: cannot load bin/team-env.sh" >&2; exit 1; }
fi
[ -n "${TEAM_DIR:-}" ] || { echo "dispatch: TEAM_DIR unknown" >&2; exit 1; }
case "$brief" in /*|-) ;; *) if [ -f "$TEAM_DIR/$brief" ]; then brief="$TEAM_DIR/$brief"; else brief="$(pwd)/$brief"; fi ;; esac
[ "$idle" = 1 ] || [ -f "$brief" ] || { echo "dispatch: brief not found: $brief" >&2; exit 2; }
[ ${#note} -le 120 ] || { echo "dispatch: --note is ${#note} characters; keep it under 120 and put the rest in the brief" >&2; exit 2; }
case "$unit" in *[!A-Za-z0-9._-]*) echo "dispatch: bad unit id '$unit'" >&2; exit 2 ;; esac
[ -z "$note" ] || note="$(printf '%s' "$note" | tr -d '\r\n') "
text="dispatch${unit:+ $unit}: brief $brief. ${note}Start it; record the start with status-line.sh, not a bus ack."
LOG="$TEAM_DIR/dispatch.log"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null || true; }
PAUSE="${DISPATCH_PAUSE:-2}"
waited=0
after_wait() { [ "$waited" = 0 ] || printf ' after waiting %ss for it to go idle' "$waited"; }

# fit_text: a line over DISPATCH_LINE_MAX characters is written whole to $TEAM_DIR/dispatch-text/, and text becomes the
# first of the shorter forms below that fits, each naming that file. The file name carries no role or unit, so their
# length cannot push the line back over the limit.
handoff=0
fit_text() {
  local max="${DISPATCH_LINE_MAX:-400}" dir="$TEAM_DIR/dispatch-text" f="" ho="" c
  local start="Start it; record the start with status-line.sh, not a bus ack."
  [ ${#text} -le "$max" ] && return 0
  [ "$handoff" = 0 ] || ho=" Not cleared: write the missing handoff notes first."
  if mkdir -p "$dir" 2>/dev/null && f="$(mktemp "$dir/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX.md" 2>/dev/null)" &&
     printf '%s\n' "$text" > "$f" 2>/dev/null; then
    set -- "dispatch${unit:+ $unit}: brief $brief.$ho Read $f first: the whole dispatch. $start" \
           "dispatch${unit:+ $unit}:$ho Read $f first: the brief, the note and the whole dispatch. $start" \
           "dispatch:$ho Read $f first: the unit, the brief and the whole dispatch. $start" \
           "dispatch: read $f first and act on it."
  else
    # Without the file the note and the unit list are lost, but the brief and the handoff request still go out.
    log "TEXTFILE-FAILED role=$role unit=${unit:--} dir=$dir: the note was left out of the bus line"
    echo "dispatch: $role: could not write $dir; the bus line leaves out the note${ho:+ and the unit list}" >&2
    set -- "dispatch${unit:+ $unit}: brief $brief.$ho $start" "dispatch: brief $brief.$ho $start"
  fi
  for c in "$@"; do [ ${#c} -le "$max" ] && { text="$c"; return 0; }; done
  text="$c"  # still too long (a path of about 300 characters): sent as it is
}

send_bus() {  # send_bus <why>
  if [ "$dry" = 1 ]; then echo "dispatch: $role: would send on the bus ($1)$(after_wait): $text"; return 0; fi
  local rc
  fit_text
  if [ -n "${DISPATCH_SEND:-}" ]; then $DISPATCH_SEND "$role" "$text" >/dev/null 2>&1; rc=$?
  else python3 "${IS_BIN:-$HOME/.claude/skills/is/bin}/send.py" --to "$role" --text "$text" >/dev/null 2>&1; rc=$?; fi
  if [ "$rc" = 0 ]; then
    log "BUS role=$role unit=${unit:--} brief=$brief waited=${waited}s why=$1"
    echo "dispatch: $role: sent on the bus ($1)$(after_wait)"; return 0
  fi
  log "FAILED role=$role unit=${unit:--} brief=$brief waited=${waited}s: the bus send failed (rc $rc)"
  echo "dispatch: $role: the bus send FAILED (rc $rc; run this from the orchestrator's session); the role does not have the brief" >&2
  return 1
}

# shellcheck source=bin/lib/tmux-submit.sh
. "$repo/bin/lib/tmux-submit.sh"     # ti_send, with ti_tmux reaching the team socket through team-env's tmux()
# shellcheck source=bin/lib/boundary.sh
. "$repo/bin/lib/boundary.sh"
target="$TEAM_SESSION:$role"
pane_sid() { local p; p="$(boundary_claude_pid "$role")"; [ -n "$p" ] && boundary_session "$p" | cut -d' ' -f1; }

type_rebrief() {  # type_rebrief <rebrief>: three tries; exit 0 when seen submitted
  local try
  for try in 1 2 3; do
    ti_send "$target" "$1" && return 0
    log "REBRIEF-RETRY role=$role try=$try: ${TI_REFUSED:-}"
    sleep "$PAUSE"
  done
  return 1
}

# no_clear <exit code of an idle clear> <why>: the role is not cleared; a dispatch goes out on the bus.
no_clear() {
  if [ "$idle" = 1 ]; then echo "dispatch: $role: not cleared ($2)"; return "$1"; fi
  send_bus "no clear: $2"
}

# One dispatch at a time per role: two would type into the same pane. The wait covers another dispatch's idle wait; an
# idle clear does not wait.
budget="${DISPATCH_IDLE_WAIT_S:-60}"; [[ "$budget" =~ ^[0-9]+$ ]] || budget=60
budget=$((10#$budget)); lockwait=$((60 + budget))
[ "$idle" = 0 ] || { budget=0; lockwait=0; }
exec 8>>"$TEAM_DIR/.dispatch-$role.lock"
if ! flock -w "$lockwait" 8; then
  echo "dispatch: $role: another dispatch to $role is still running" >&2
  [ "$idle" = 0 ] && exit 1 || exit 4
fi

digest_path="$TEAM_DIR/digests/$role.md"
# A role whose bus reader is the plugin monitor (bin/lib/role-launch.sh) keeps it through /clear: the re-brief says so.
follow=""
if declare -F role_launch_has_follower >/dev/null 2>&1 || . "$repo/bin/lib/role-launch.sh" 2>/dev/null; then
  role_launch_has_follower "$role" && follow=follow
fi
if [ "$only" = 1 ]; then
  rebrief="$(boundary_rebrief_text "$role" "$digest_path" "$brief" "$follow")"
  if [ "$dry" = 1 ]; then echo "dispatch: $role: would type the re-brief: $rebrief"; exit 0; fi
  if type_rebrief "$rebrief"; then
    log "REBRIEF role=$role unit=${unit:--} brief=$brief (re-brief only)"
    echo "dispatch: $role: re-brief typed and submitted"; exit 0
  fi
  log "REBRIEF-FAILED role=$role unit=${unit:--} brief=$brief: ${TI_REFUSED:-}"
  echo "dispatch: $role: the re-brief was NOT typed (${TI_REFUSED:-refused}); type it by hand: $rebrief" >&2
  [ "$idle" = 0 ] && exit 1 || exit 5
fi

check_boundary() {  # sets bline and brc
  if [ -n "${DISPATCH_BOUNDARY:-}" ]; then bline="$($DISPATCH_BOUNDARY "$role" ${unit:+--dispatched-unit "$unit"})"; brc=$?
  else bline="$(boundary_ok "$role" ${unit:+--dispatched-unit "$unit"})"; brc=$?; fi
}
check_boundary
while [ "$brc" != 0 ]; do
  why="${bline#boundary: $role: }"
  [[ "$why" =~ ^fail\ idle:\ transcript\ changed\ (-?[0-9]+)s\ ago\ \(needs\ ([0-9]+)s\)$ ]] || break
  step=$(( BASH_REMATCH[2] - BASH_REMATCH[1] )); [ "$step" -ge 1 ] || step=1
  [ $((waited + step)) -le "$budget" ] || break
  ${DISPATCH_SLEEP:-sleep} "$step"
  waited=$((waited + step))
  check_boundary
done
why="${bline#boundary: $role: }"
if [ "$brc" != 0 ]; then
  # Units held without a current handoff note: the bus line asks for the notes, so that the next dispatch can clear.
  if [[ "$why" == "fail ledger: "*"with no current handoff note: "* ]]; then
    units="$(sed -E 's/ \([^)]*\)//g' <<<"${why##*with no current handoff note: }")"
    text="$text Not cleared: no current handoff note for $units. First write $TEAM_DIR/handoff/<UNIT>.md for each:"
    text="$text state, next step, what it waits for, worktree and branch."
    handoff=1
  fi
  no_clear 3 "$why"; exit $?
fi
[ "$idle" = 1 ] && with="no unit handed out" || with="brief $brief"
if [ "$dry" = 1 ]; then echo "dispatch: $role: would clear and re-brief ($why)$(after_wait); $with"; exit 0; fi
digest="$("${DISPATCH_DIGEST:-$repo/bin/role-digest.sh}" "$role" 2>/dev/null | tail -1)"
if [ -z "$digest" ] || [ ! -f "$digest" ]; then no_clear 3 "the digest could not be written"; exit $?; fi
rebrief="$(boundary_rebrief_text "$role" "$digest" "$brief" "$follow")"

sid0="$(pane_sid)"
if ! ti_send "$target" "/clear"; then
  log "NOCLEAR role=$role: /clear not typed: ${TI_REFUSED:-}"
  no_clear 4 "/clear could not be typed (${TI_REFUSED:-refused})"; exit $?
fi
log "CLEARED role=$role unit=${unit:--} session ${sid0:-?} waited=${waited}s ($why)"
swait=0; sid1="$sid0"     # waited keeps the idle wait, for the log lines below
while [ "$swait" -lt "${DISPATCH_WAIT_S:-15}" ]; do
  sleep 1; swait=$((swait + 1))
  sid1="$(pane_sid)"
  [ -n "$sid1" ] && [ "$sid1" != "$sid0" ] && break
done
[ -n "$sid1" ] && [ "$sid1" != "$sid0" ] || log "NOTE role=$role: the session did not change within ${swait}s after /clear (still ${sid1:-unknown})"
sleep "$PAUSE"
if type_rebrief "$rebrief"; then
  log "CLEAR role=$role unit=${unit:--} brief=$brief digest=$digest new-session=${sid1:-?} waited=${waited}s"
  echo "dispatch: $role: at a unit boundary ($why)$(after_wait); cleared and re-briefed, $with (digest $digest)"
  exit 0
fi
log "REBRIEF-FAILED role=$role unit=${unit:--} brief=$brief waited=${waited}s: ${TI_REFUSED:-}"
echo "dispatch: $role: CLEARED but the re-brief was NOT typed (${TI_REFUSED:-refused}); the role is idle with an empty context." \
     "Retry: bin/dispatch.sh $role $([ "$idle" = 1 ] && echo --idle || echo "$brief${unit:+ --unit $unit}") --rebrief-only" >&2
[ "$idle" = 0 ] && exit 1 || exit 5
