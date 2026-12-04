#!/usr/bin/env bash
# dispatch.sh <role> <brief> [--unit <UNIT>] [--note "<short text>"] [--dry-run] [--rebrief-only]
# The orchestrator's one way to hand a role its next unit. Run it from the orchestrator's Bash tool: the bus line goes
# out through the /is skill's send.py, which sends as the session it runs under.
#
# Why: a worker that has finished a unit still carries that unit's whole context into the next one, and every call of
# the next unit pays for it until a compaction. When the role is at a unit boundary (bin/lib/boundary.sh: listed in
# clear-at-dispatch.roles, idle, input box empty, inbox delivered, no unit it owns in progress or paused, no unanswered
# question, no background job, its git trees committed, no API stall, context of at least CLEAR_MIN_TOKENS), it is
# cleared and re-briefed instead of being sent a bus line: the digest is written (bin/role-digest.sh), /clear is typed
# into its pane, and a one-line re-brief names the digest and the brief. The role's rules are in its system prompt
# (bin/lib/role-launch.sh), which a /clear keeps. Otherwise the brief goes out on the bus at once, as before:
#   dispatch <UNIT>: brief <path>. <note> Start it; record the start with status-line.sh, not a bus ack.
# The orchestrator is never cleared by this path. bin/hooks/gate-bus-send.sh refuses a raw bus send from the
# orchestrator whose text starts with "dispatch", so this script is the path.
#
# The clear is driven here, synchronously (the smallest driver that works): the boundary is checked, /clear is typed
# with bin/lib/tmux-input.sh ti_send (it refuses a menu, a dialog or typed text, and confirms the submit), the pane's
# session is read until it changes (a /clear starts a new session), and the re-brief is typed (three tries). If /clear
# cannot be typed, nothing happened and the bus line goes out. If /clear went in and the re-brief did not, the role is
# idle with an empty context: this script says so and exits 1; retry with --rebrief-only, which types only the
# re-brief.
# Output: one line saying which path was taken, and why. Log: $TEAM_DIR/dispatch.log. Exit 0 sent or cleared and
# re-briefed; 1 failed; 2 usage.
# Env (tests): DISPATCH_SEND (a command; role and text appended; default send.py of the /is skill), DISPATCH_BOUNDARY
# (a command printing a boundary line, exit 0 = at a boundary; default boundary_ok), DISPATCH_DIGEST (default
# bin/role-digest.sh), DISPATCH_WAIT_S (seconds to wait for the new session, default 15), DISPATCH_PAUSE (seconds
# between steps, default 2).
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { echo "usage: bin/dispatch.sh <role> <brief file> [--unit UNIT] [--note TEXT] [--dry-run] [--rebrief-only]" >&2; exit 2; }
role="${1:-}"; brief="${2:-}"
[ -n "$role" ] && [ -n "$brief" ] || usage
shift 2
unit="" note="" dry=0 only=0
while [ $# -gt 0 ]; do
  case "$1" in
    --unit) [ $# -ge 2 ] || usage; unit="$2"; shift 2 ;;
    --note) [ $# -ge 2 ] || usage; note="$2"; shift 2 ;;
    --dry-run) dry=1; shift ;;
    --rebrief-only) only=1; shift ;;
    *) usage ;;
  esac
done
[[ "$role" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || { echo "dispatch: bad role name '$role'" >&2; exit 2; }
[ "$role" != orchestrator ] || { echo "dispatch: the orchestrator does not dispatch to itself" >&2; exit 2; }
if [ -z "${TEAM_SESSION:-}" ] || ! declare -F tmux >/dev/null 2>&1; then
  # shellcheck source=bin/team-env.sh
  . "$repo/bin/team-env.sh" >/dev/null 2>&1 || { echo "dispatch: cannot load bin/team-env.sh" >&2; exit 1; }
fi
[ -n "${TEAM_DIR:-}" ] || { echo "dispatch: TEAM_DIR unknown" >&2; exit 1; }
case "$brief" in /*) ;; *) if [ -f "$TEAM_DIR/$brief" ]; then brief="$TEAM_DIR/$brief"; else brief="$(pwd)/$brief"; fi ;; esac
[ -f "$brief" ] || { echo "dispatch: brief not found: $brief" >&2; exit 2; }
[ ${#note} -le 120 ] || { echo "dispatch: --note is ${#note} characters; keep it under 120 and put the rest in the brief" >&2; exit 2; }
case "$unit" in *[!A-Za-z0-9._-]*) echo "dispatch: bad unit id '$unit'" >&2; exit 2 ;; esac
[ -z "$note" ] || note="$(printf '%s' "$note" | tr -d '\r\n') "
text="dispatch${unit:+ $unit}: brief $brief. ${note}Start it; record the start with status-line.sh, not a bus ack."
LOG="$TEAM_DIR/dispatch.log"
log() { printf '%s %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null || true; }
PAUSE="${DISPATCH_PAUSE:-2}"

send_bus() {  # send_bus <why>
  if [ "$dry" = 1 ]; then echo "dispatch: $role: would send on the bus ($1): $text"; return 0; fi
  local rc
  if [ -n "${DISPATCH_SEND:-}" ]; then $DISPATCH_SEND "$role" "$text" >/dev/null 2>&1; rc=$?
  else python3 "${IS_BIN:-$HOME/.claude/skills/is/bin}/send.py" --to "$role" --text "$text" >/dev/null 2>&1; rc=$?; fi
  if [ "$rc" = 0 ]; then
    log "BUS role=$role unit=${unit:--} brief=$brief why=$1"
    echo "dispatch: $role: sent on the bus ($1)"; return 0
  fi
  log "FAILED role=$role unit=${unit:--} brief=$brief: the bus send failed (rc $rc)"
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

# One dispatch at a time per role: two would type into the same pane.
exec 8>>"$TEAM_DIR/.dispatch-$role.lock"
flock -w 60 8 || { echo "dispatch: $role: another dispatch to $role is still running" >&2; exit 1; }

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
  echo "dispatch: $role: the re-brief was NOT typed (${TI_REFUSED:-refused}); type it by hand: $rebrief" >&2; exit 1
fi

if [ -n "${DISPATCH_BOUNDARY:-}" ]; then bline="$($DISPATCH_BOUNDARY "$role")"; brc=$?
else bline="$(boundary_ok "$role")"; brc=$?; fi
why="${bline#boundary: $role: }"
if [ "$brc" != 0 ]; then send_bus "no clear: $why"; exit $?; fi
if [ "$dry" = 1 ]; then echo "dispatch: $role: would clear and re-brief ($why); brief $brief"; exit 0; fi
digest="$("${DISPATCH_DIGEST:-$repo/bin/role-digest.sh}" "$role" 2>/dev/null | tail -1)"
if [ -z "$digest" ] || [ ! -f "$digest" ]; then send_bus "no clear: the digest could not be written"; exit $?; fi
rebrief="$(boundary_rebrief_text "$role" "$digest" "$brief" "$follow")"

sid0="$(pane_sid)"
if ! ti_send "$target" "/clear"; then
  log "NOCLEAR role=$role: /clear not typed: ${TI_REFUSED:-}"
  send_bus "no clear: /clear could not be typed (${TI_REFUSED:-refused})"; exit $?
fi
log "CLEARED role=$role unit=${unit:--} session ${sid0:-?} ($why)"
waited=0; sid1="$sid0"
while [ "$waited" -lt "${DISPATCH_WAIT_S:-15}" ]; do
  sleep 1; waited=$((waited + 1))
  sid1="$(pane_sid)"
  [ -n "$sid1" ] && [ "$sid1" != "$sid0" ] && break
done
[ -n "$sid1" ] && [ "$sid1" != "$sid0" ] || log "NOTE role=$role: the session did not change within ${waited}s after /clear (still ${sid1:-unknown})"
sleep "$PAUSE"
if type_rebrief "$rebrief"; then
  log "CLEAR role=$role unit=${unit:--} brief=$brief digest=$digest new-session=${sid1:-?}"
  echo "dispatch: $role: at a unit boundary ($why); cleared and re-briefed with $brief (digest $digest)"
  exit 0
fi
log "REBRIEF-FAILED role=$role unit=${unit:--} brief=$brief: ${TI_REFUSED:-}"
echo "dispatch: $role: CLEARED but the re-brief was NOT typed (${TI_REFUSED:-refused}); the role is idle with an empty context." \
     "Retry: bin/dispatch.sh $role $brief${unit:+ --unit $unit} --rebrief-only" >&2
exit 1
