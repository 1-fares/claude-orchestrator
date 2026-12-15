#!/usr/bin/env bash
# disk-tmp-watchdog.sh — guard the host against a disk / tmpfs-quota stall.
#
# A host can throw "Disk quota exceeded" on /tmp writes WHILE the root fs still has
# space: a /tmp tmpfs under a per-user quota fills with stale test scratch (headless-
# Chrome/puppeteer profiles, jest temp dirs, mongo-memory-server), which silently
# breaks shell output-capture mid-command. A RAM guard does not catch this. This is the
# disk/tmp resource watchdog: it watches / and /tmp usage and, at a band, raises an ntfy
# alert + writes a marker. A heavy-work gate, if the deployment runs one, can consult
# that marker to refuse launching the big /tmp scratch producers (full jest suites,
# headless Chrome, mongo-memory-server, ETL, builds).
#
# Deliberately LIGHTWEIGHT: pure shell + df, no jq/python/tmux in the hot path. It only
# alerts + marks; it never deletes anything (cheap-and-correct; cleanup stays a
# deliberate operator action — rm on /tmp dirs is often permission-gated anyway).
#
# Bands + thresholds are single-sourced in bin/lib/disk-tmp.sh (disk_tmp_band), shared
# with any heavy-work gate so alerting + blocking never drift. Adds hysteresis (hold the
# band until BOTH filesystems drop below their RESUME floor). A band change goes to the
# operator (bin/lib/notify.sh) and, as one bus message, to the orchestrator. A change for the
# worse goes out at once; one for the better only when that band was not announced in the last
# DTW_REPEAT_S, else when that time is over and it still holds. So usage that moves around a
# threshold costs a few messages an hour, not one per poll, and the last one is never better than
# the truth.
#
# Run-log rotation: each cycle also runs bin/rotate-team-logs.sh. This daemon is that
# script's only caller, so DISK_TMP_WATCHDOG_DISABLED=1 also stops run-log rotation.
#
# /tmp scratch. Claude Code keeps each session's scratch under /tmp/claude-<uid>/ and nothing
# removes it when the session ends, so a WARN on /tmp can hold for days with nobody acting:
#   - /tmp is measured against this uid's quota (tmp_used_pct in the lib), not df alone;
#   - each entry into WARN or FREEZE while /tmp is at or above its WARN band starts
#     bin/tmp-scratch-mover.py --auto --tell <orchestrator>, detached, with fd 204 closed so the
#     mover can never hold this daemon's singleton lock across a re-exec. By default that is a dry
#     run: it moves nothing and tells the orchestrator in one bus message how much could go. With
#     TMP_MOVER_APPLY=1 in config/tmp-scratch.conf it moves dead sessions' scratch to the archive
#     named there (it never deletes any). At most one start in DTW_MOVER_GAP_S: an entry sooner
#     than that waits for it. A band entered because of / alone does not start it (the mover frees
#     /tmp by writing to the archive's filesystem); if /tmp then rises past WARN while the band
#     holds, it starts once;
#   - a band held longer than DTW_PERSIST_S sends ONE bus task per episode to DTW_PERSIST_TO
#     (and, when that is not the orchestrator, a status line to the orchestrator). A failed send
#     is not marked sent and is tried again on the next poll; one that timed out may have arrived
#     and counts as sent. The episode is kept in memory, because a full disk takes no file, and in
#     $HEALTH_DIR/disk-tmp-episode, so a self-reload re-exec continues it (band and clock)
#     instead of starting the clock again; an episode not refreshed for two intervals plus
#     10 minutes belonged to a run of this daemon that ended, and is discarded.
#
# Env: DISK_TMP_WATCHDOG_DISABLED=1 | DTW_*_PCT, DTW_TMP_QUOTA_DF_PCT (see lib) | DTW_INTERVAL
#      (default 120s; disk fills slower than RAM; as sleep(1) takes it, 90, 0.5, 2m, 1h; anything
#      else is the default, and the log says so) | DTW_LOG | DTW_HEALTH_DIR | DTW_MARKER |
#      NTFY_URL | DTW_BUS_SEND (default bin/bus-send.py) | DTW_BUS_TO (default orchestrator) |
#      DTW_BUS_TIMEOUT (default 10s) | DTW_MOVER (default bin/tmp-scratch-mover.py; empty
#      disables it) | DTW_MOVER_LOG (default $TEAM_DIR/reports/tmp-scratch-mover.watchdog.log) |
#      DTW_MOVER_TIMEOUT (default 14400s) | DTW_MOVER_GAP_S (default 3600s) | DTW_REPEAT_S
#      (default 3600s) | DTW_PERSIST_S (default 7200s) | DTW_PERSIST_TO
#      (default DTW_BUS_TO) | DTW_EPISODE (default $HEALTH_DIR/disk-tmp-episode).
set -uo pipefail
# Original invocation args, captured before any parsing, so self-reload can re-exec
# this daemon with the same flags (bin/lib/self-reload.sh).
_SR_ORIG_ARGS=("$@")

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=bin/lib/disk-tmp.sh
. "$repo/bin/lib/disk-tmp.sh"   # fs_used_pct, disk_tmp_band + the band thresholds (single-sourced with the gate)
# Self-reload: re-exec when this file or a lib it sources changes on disk, so a synced
# fix takes effect without a restart. 2026-09-02: this daemon kept running 24 August
# code for nine hours after the fix landed, because only api-watchdog reloaded itself.
# shellcheck source=bin/lib/self-reload.sh
. "$repo/bin/lib/self-reload.sh" "$repo/bin/lib/notify.sh"
self_reload_init "$0" "$repo/bin/lib/disk-tmp.sh" "$repo/bin/lib/self-reload.sh" "$repo/bin/lib/notify.sh"
ROOT_RESUME="$DTW_ROOT_RESUME_PCT"; TMP_RESUME="$DTW_TMP_RESUME_PCT"
INTERVAL="${DTW_INTERVAL:-120}"
LOG="${DTW_LOG:-${TEAM_DIR:-.}/disk-tmp-watchdog.log}"
HEALTH_DIR="${DTW_HEALTH_DIR:-${TEAM_DIR:-.}/health}"
MARKER="${DTW_MARKER:-$HEALTH_DIR/host-disk-tmp-low.md}"
EPISODE="${DTW_EPISODE:-$HEALTH_DIR/disk-tmp-episode}"
# Whole seconds for the arithmetic: sleep(1) also takes 0.5 or 2m, which $(( )) does not.
_interval_bad=""
if [[ "$INTERVAL" =~ ^0*([0-9]{1,7})(\.[0-9]+)?([smhd]?)$ ]] && [[ "$INTERVAL" == *[1-9]* ]]; then
  case "${BASH_REMATCH[3]}" in m) _u=60 ;; h) _u=3600 ;; d) _u=86400 ;; *) _u=1 ;; esac
  EPISODE_STALE_S=$(( 2 * (10#${BASH_REMATCH[1]} + (${#BASH_REMATCH[2]} > 0)) * _u + 600 ))
else
  _interval_bad="$INTERVAL"; INTERVAL=120; EPISODE_STALE_S=840
fi
# seconds <value> <default>: value as a plain number of seconds, or the default.
seconds() { case "$1" in ''|*[!0-9]*|??????????*) echo "$2" ;; *) echo "$(( 10#$1 ))" ;; esac; }
PERSIST_S="$(seconds "${DTW_PERSIST_S:-}" 7200)"
REPEAT_S="$(seconds "${DTW_REPEAT_S:-}" 3600)"
# Under DTW_TEST the mover is OFF unless the test names one: a sourced unit test must never move live /tmp.
if [ "${DTW_TEST:-0}" = 1 ]; then MOVER="${DTW_MOVER:-}"; else MOVER="${DTW_MOVER-$repo/bin/tmp-scratch-mover.py}"; fi
MOVER_LOG="${DTW_MOVER_LOG:-${TEAM_DIR:-.}/reports/tmp-scratch-mover.watchdog.log}"
MOVER_TIMEOUT="$(seconds "${DTW_MOVER_TIMEOUT:-}" 14400)"
MOVER_GAP_S="$(seconds "${DTW_MOVER_GAP_S:-}" 3600)"

[ "${DISK_TMP_WATCHDOG_DISABLED:-0}" = "1" ] && { echo "disk-tmp-watchdog disabled"; exit 0; }

# DTW_TEST=1 sources this file for unit tests: skip the singleton lock, pidfile, traps,
# and main loop, exposing the pure functions (fs_used_pct, disk_tmp_band, band_for) and the
# steps of one poll (poll, on_band_change, band_say, mover_due, episode_tick).
if [ "${DTW_TEST:-0}" != 1 ]; then
mkdir -p "$HEALTH_DIR" 2>/dev/null || true
# Per-team singleton via flock under TEAM_DIR. fd 204 (distinct from the other daemons').
_DTW_LOCK="${DTW_LOCK:-${TEAM_DIR:-.}/disk-tmp-watchdog.lock}"
if command -v flock >/dev/null 2>&1 && exec 204>"$_DTW_LOCK"; then
  if ! flock -n 204; then
    echo "disk-tmp-watchdog already running (lock $_DTW_LOCK held); exiting"; exit 0
  fi
fi
_DTW_PIDF="${DTW_PIDFILE:-${TEAM_DIR:-.}/disk-tmp-watchdog.pid}"
echo $$ > "$_DTW_PIDF" 2>/dev/null || true
# TERM and INT are ignored first: a second one would run the `exit 0` trap inside the cleanup and leave the pidfile.
_dtw_cleanup() { trap '' TERM INT; rm -f "$_DTW_PIDF" 2>/dev/null; pkill -P $$ 2>/dev/null || true; }
trap _dtw_cleanup EXIT
trap 'exit 0' TERM INT
_dtw_sleep() { sleep "$1" 204>&- & wait "$!" 2>/dev/null; }
fi

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG" 2>/dev/null || true; }
# 2026-09-07: the phone is reached only through bin/lib/notify.sh (classes, mute,
# dedupe, digest, audit). The old one-argument form is kept; notify_legacy maps
# 🔴 to action and everything else to info. Declare page/action explicitly for the
# few sites that need a human now: see docs/OPERATOR-PAGING.md.
# shellcheck disable=SC1091
. "$repo/bin/lib/notify.sh"
NOTIFY_SOURCE=disk-tmp-watchdog
notify() { notify_legacy "$@"; }
notify_report_failed() { log "$1"; }   # notify.sh calls this for a push that was due and failed

# band_for <root%> <tmp%> <cur_band> -> FREEZE | WARN | "" (CLEAR). Delegates the raw
# verdict to disk_tmp_band (lib), then layers hysteresis: when the raw verdict clears,
# hold the current band until BOTH filesystems drop below their RESUME floor.
band_for() {
  local r="$1" t="$2" cur="${3:-}" raw
  raw="$(disk_tmp_band "$r" "$t")"
  if [ -n "$raw" ]; then echo "$raw"
  elif [ -n "$cur" ] && { [ "$r" -ge "$ROOT_RESUME" ] || [ "$t" -ge "$TMP_RESUME" ]; }; then echo "$cur"  # dead-band: hold
  else echo ""
  fi
}

write_marker() {  # <band> <root%> <tmp%>
  mkdir -p "$(dirname "$MARKER")" 2>/dev/null || true
  {
    echo "# Host disk/tmp LOW — band ${1} (/ used ${2}%, /tmp used ${3}%)"
    echo
    echo "_$(date -u +%Y-%m-%dT%H:%M:%SZ)_: / used ${2}%, /tmp ${3}% of the binding limit (the larger of tmpfs df and this uid's quota)."
    echo "WARN (/ >=${DTW_ROOT_WARN_PCT}% or /tmp >=${DTW_TMP_WARN_PCT}%): a heavy-work gate, if"
    echo "configured, refuses heavy work (full jest suites, headless-Chrome/puppeteer,"
    echo "mongo-memory-server, ETL, builds) until recovery — those are the big /tmp producers."
    echo "FREEZE (/ >=${DTW_ROOT_FREEZE_PCT}% or /tmp >=${DTW_TMP_FREEZE_PCT}%): writes near failing — stop now."
    echo "Reclaim: docker volume/image prune (unused only); clear stale /tmp scratch after"
    echo "confirming no live test holds it. bin/tmp-scratch-mover.py (a dry run without --apply)"
    echo "lists every Claude Code session scratch dir it would move, and why it keeps the others."
  } > "$MARKER.tmp.$$" 2>/dev/null && mv -f "$MARKER.tmp.$$" "$MARKER" 2>/dev/null || rm -f "$MARKER.tmp.$$" 2>/dev/null || true
}

# A band change must reach the team, not only the phone: WARN is notify class info, which is
# filed into the next working-day digest, so the notification alone tells nobody to reclaim
# space. Each change therefore also goes to the orchestrator as ONE bus message through
# bin/bus-send.py. Bounded by `timeout`: bus-send.py has no connect or receive timeout of its
# own, and a bus that accepts and never answers would otherwise stop the disk polling. stdin
# is /dev/null so nothing can read the loop's stdin; BUS_SEND_RETRY_S=0 because the timeout
# would cut a retry anyway. A failed send is logged and otherwise ignored.
DTW_BUS_SEND="${DTW_BUS_SEND:-$repo/bin/bus-send.py}"
DTW_BUS_TO="${DTW_BUS_TO:-orchestrator}"
DTW_BUS_TIMEOUT="${DTW_BUS_TIMEOUT:-10}"
DTW_PERSIST_TO="${DTW_PERSIST_TO:-$DTW_BUS_TO}"
# bus_send_to <to> <text>: one send; returns its rc (a failure is also logged), 0 for a timeout: the
# message may have arrived, and sending it again and again is worse than losing one. Callers that do
# not care ignore the rc: the loop runs without set -e.
bus_send_to() {
  local to="$1" err rc=0
  err="$(BUS_SEND_RETRY_S=0 timeout "$DTW_BUS_TIMEOUT" "$DTW_BUS_SEND" --name disk-tmp-watchdog \
           --to "$to" --text "$2" </dev/null 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 124 ]; then
    log "bus send to $to (rc=124: timed out after ${DTW_BUS_TIMEOUT}s): may have been delivered, not sent again"
    return 0
  elif [ "$rc" -ne 0 ]; then
    log "bus send to $to failed (rc=$rc${err:+: ${err##*$'\n'}}); not delivered on the bus"
  fi
  return "$rc"
}
bus_send() {  # <text>: to the orchestrator; a failure is logged and ignored
  bus_send_to "$DTW_BUS_TO" "$1"
  return 0
}

# band_change_notify <text>: the two deliveries of one band change, the operator's phone
# (notify.sh policy) and the orchestrator (bus). Called only by band_say, never per poll.
band_change_notify() {
  notify "$1"
  bus_send "status: $1"
}

# band_say <band> <root%> <tmp%> [now]: announce the band unless the last announcement said the same, or the band is a
# better one that was itself announced less than REPEAT_S ago. Called on every poll, so one that had to wait goes out
# when the time is over, if it still holds. A clock set back (now before the last time) holds nothing up.
_said=""   # the band of the last announcement ("" is CLEAR), and when each band was last announced
_said_at_CLEAR="" _said_at_WARN="" _said_at_FREEZE=""
band_say() {
  local b="$1" root="$2" tmp="$3" now="${4:-$(date +%s)}" at="_said_at_${1:-CLEAR}" worse=0
  [ "$b" != "$_said" ] || return 0
  case "$b/$_said" in WARN/|FREEZE/|FREEZE/WARN) worse=1 ;; esac
  if [ "$worse" = 0 ] && [ -n "${!at}" ] && [ "$now" -ge "${!at}" ] && [ $(( now - ${!at} )) -lt "$REPEAT_S" ]; then return 0; fi
  _said="$b"; printf -v "$at" %s "$now"
  case "$b" in
    FREEZE) band_change_notify "🔴 [disk-tmp/${TEAM_RUN_ID:-legacy}] FREEZE: / ${root}% used, /tmp ${tmp}% used. Writes near failing (EDQUOT class); heavy work refused, stop launching now." ;;
    WARN)   band_change_notify "🟠 [disk-tmp/${TEAM_RUN_ID:-legacy}] WARN: / ${root}% used, /tmp ${tmp}% used. Heavy work (test suites/puppeteer/mongo-mem/ETL/builds) refused until reclaimed (docker prune + stale /tmp clear)." ;;
    "")     band_change_notify "🟢 [disk-tmp/${TEAM_RUN_ID:-legacy}] CLEAR: / ${root}% / /tmp ${tmp}%; heavy work allowed again." ;;
  esac
}

# run_mover <band>: start the scratch mover detached. `( ... & )` reparents it to init, so neither the
# EXIT trap's pkill -P nor a re-exec touches it; 204>&- so it never inherits (and holds) the singleton
# lock; the mover's own lock makes a second --apply while one runs a no-op. Never blocks the loop.
run_mover() {
  [ -n "$MOVER" ] && [ -f "$MOVER" ] || { log "mover: not started (DTW_MOVER='${MOVER}' missing or disabled)"; return 0; }
  mkdir -p "$(dirname "$MOVER_LOG")" 2>/dev/null || true
  ( TSM_BUS_SEND="$DTW_BUS_SEND" timeout "$MOVER_TIMEOUT" python3 -I "$MOVER" --auto --tell "$DTW_BUS_TO" </dev/null >>"$MOVER_LOG" 2>&1 204>&- & ) 204>&-
  log "mover: started in band $1 (output -> $MOVER_LOG)"
}

# mover_due <band> <tmp%> [now]: start the mover once per band entry, when /tmp is at or above its WARN band and the last
# start is MOVER_GAP_S ago. Called on every poll, so an entry that came too soon gets its start later, if the band holds.
_mover_started=0   # 1 once the mover ran for /tmp in the current band; each band change re-arms it
_mover_at=""       # when it was last started
mover_due() {
  local now="${3:-$(date +%s)}"
  if [ -z "$1" ] || [ "$_mover_started" = 1 ] || [ "${2:-0}" -lt "$DTW_TMP_WARN_PCT" ]; then return 0; fi
  if [ -n "$_mover_at" ] && [ "$now" -ge "$_mover_at" ] && [ $(( now - _mover_at )) -lt "$MOVER_GAP_S" ]; then return 0; fi
  _mover_started=1; _mover_at="$now"
  run_mover "$1"
}

# Episode state, one line "<since_epoch> <last_seen_epoch> <escalated 0|1> <band>".
episode_read() {  # [now] -> sets ep_since ep_seen ep_esc ep_band (empty since = no episode)
  ep_since=""; ep_seen=""; ep_esc=0; ep_band=""
  [ -f "$EPISODE" ] || return 0
  read -r ep_since ep_seen ep_esc ep_band < "$EPISODE" 2>/dev/null || true
  case "$ep_since$ep_seen" in ''|*[!0-9]*) ep_since=""; ep_seen=""; ep_esc=0; ep_band=""; return 0 ;; esac
  case "$ep_esc" in 1) ;; *) ep_esc=0 ;; esac
  case "$ep_band" in WARN|FREEZE) ;; *) ep_band=WARN ;; esac
  episode_fresh "${1:-$(date +%s)}"
}
episode_fresh() {  # <now>: forget an episode that was not refreshed for EPISODE_STALE_S
  if [ -n "$ep_since" ] && [ $(( $1 - ep_seen )) -gt "$EPISODE_STALE_S" ]; then ep_since=""; ep_seen=""; ep_esc=0; ep_band=""; fi
}
episode_write() { printf '%s %s %s %s\n' "$1" "$2" "$3" "${4:-}" > "$EPISODE.tmp.$$" 2>/dev/null && mv -f "$EPISODE.tmp.$$" "$EPISODE" 2>/dev/null || true; }

# episode_tick <band> <root%> <tmp%> [now]: called on EVERY poll. CLEAR ends the episode; a band held
# past PERSIST_S sends the task once (escalated=1 stays until CLEAR), and only a send that did not fail counts.
# The file is read once; from then on ep_* hold the episode, since on a full disk the file may say something old.
_ep_loaded=0
episode_tick() {
  local b="$1" root="$2" tmp="$3" now="${4:-$(date +%s)}" held
  # CLEAR ends the episode by overwriting it (no rm): a non-numeric since reads as "no episode".
  if [ -z "$b" ]; then
    ep_since=""; ep_esc=0; _ep_loaded=1
    [ -f "$EPISODE" ] && episode_write clear "$now" 0
    return 0
  fi
  if [ "$_ep_loaded" = 1 ]; then episode_fresh "$now"; else episode_read "$now"; _ep_loaded=1; fi
  [ -n "$ep_since" ] || { ep_since="$now"; ep_esc=0; }
  held=$(( now - ep_since ))
  if [ "$ep_esc" != 1 ] && [ "$held" -ge "$PERSIST_S" ]; then
    local h=$(( held / 3600 )) m=$(( held % 3600 / 60 ))
    local since_z; since_z="$(date -u -d "@$ep_since" +%Y-%m-%dT%H:%MZ 2>/dev/null || echo "$ep_since")"
    local back=""; [ "$DTW_PERSIST_TO" = "$DTW_BUS_TO" ] || back=", then reply done to $DTW_BUS_TO"
    log "PERSIST: band $b held ${h}h${m}m since $since_z; bus task to $DTW_PERSIST_TO"
    if bus_send_to "$DTW_PERSIST_TO" "task: disk-tmp $b held from disk-tmp-watchdog [${TEAM_RUN_ID:-legacy}]: band $b held ${h}h${m}m since ${since_z} (/ ${root}%, /tmp ${tmp}% of the binding limit). Heavy work is refused meanwhile. Find what holds /tmp: python3 -I bin/tmp-scratch-mover.py (a dry run) lists every session scratch dir it would move, or cannot and why; --apply moves them; reclaim, or report the owner${back}."; then
      [ "$DTW_PERSIST_TO" = "$DTW_BUS_TO" ] \
        || bus_send "status: [disk-tmp/${TEAM_RUN_ID:-legacy}] $b held ${h}h${m}m since ${since_z}; one task sent to $DTW_PERSIST_TO (once per episode)."
      ep_esc=1
    else
      log "PERSIST: not marked sent; tried again on the next poll"
    fi
  fi
  ep_seen="$now"; ep_band="$b"
  episode_write "$ep_since" "$now" "$ep_esc" "$b"
}

# on_band_change <new_band> <root%> <tmp%> [now]: everything a band TRANSITION does; poll calls it only
# when the band changes.
on_band_change() {
  local nb="$1" root="$2" tmp="$3" now="${4:-$(date +%s)}"
  case "$nb" in
    WARN|FREEZE) log "BAND -> $nb (/ ${root}% / tmp ${tmp}%)"; write_marker "$nb" "$root" "$tmp" ;;
    "")          log "BAND -> CLEAR (/ ${root}% / tmp ${tmp}%); headroom restored"
                 rm -f "$MARKER" 2>/dev/null || true ;;
  esac
  band_say "$nb" "$root" "$tmp" "$now"
  [ "$nb" = "$_said" ] || log "band ${nb:-CLEAR} not announced yet (the last time is less than ${REPEAT_S}s ago)"
  # The mover frees /tmp by writing to the archive's filesystem: start it only when /tmp is what
  # tripped (it also checks the archive filesystem itself before each move).
  _mover_started=0
  mover_due "$nb" "$tmp" "$now"
  if [ -n "$nb" ] && [ "$_mover_started" = 0 ]; then
    if [ "${tmp:-0}" -lt "$DTW_TMP_WARN_PCT" ]; then log "mover: not started, /tmp ${tmp}% is below WARN (/ tripped)"
    else log "mover: not started yet, the last start is less than ${MOVER_GAP_S}s ago"; fi
  fi
  return 0
}

# poll <root%> <tmp%> [now]: what one poll does with the two readings. A function so DTW_TEST can drive it.
cur_band=""
poll() {
  local root="$1" tmp="$2" now="${3:-$(date +%s)}" new_band
  new_band="$(band_for "$root" "$tmp" "$cur_band")"
  if [ "$new_band" != "$cur_band" ]; then
    on_band_change "$new_band" "$root" "$tmp" "$now"
    cur_band="$new_band"
  else
    log "/ ${root}% / tmp ${tmp}% band=${cur_band:-clear}"
    band_say "$cur_band" "$root" "$tmp" "$now"   # an announcement that had to wait
    # A start that had to wait; or / tripped the band first (mover rightly not started), then /tmp rose past WARN.
    mover_due "$cur_band" "$tmp" "$now"
  fi
  episode_tick "$cur_band" "$root" "$tmp" "$now"
}

if [ "${DTW_TEST:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

log "start: warn />=${DTW_ROOT_WARN_PCT}% or tmp>=${DTW_TMP_WARN_PCT}%; freeze />=${DTW_ROOT_FREEZE_PCT}% or tmp>=${DTW_TMP_FREEZE_PCT}% (tmp = max(df, uid quota used%), quota read now: '$(tmp_quota_pct /tmp)'); persist=${PERSIST_S}s to ${DTW_PERSIST_TO}; interval=${INTERVAL}s marker=${MARKER}"
[ -z "$_interval_bad" ] || log "DTW_INTERVAL='$_interval_bad' is not an interval; ${INTERVAL}s is used"
# A re-exec (self-reload) restarts with cur_band empty; in the hysteresis dead band (/tmp between
# RESUME and WARN) the first poll would then read CLEAR and end the episode, so the persistence task
# could never fire. A fresh episode file is this daemon's own state from before the exec: resume its
# band instead of announcing it anew.
episode_read
if [ -n "$ep_since" ]; then cur_band="$ep_band"; _said="$cur_band"; log "resumed band $cur_band from $EPISODE (episode since $ep_since)"; fi
while :; do
  self_reload_check "$0" ${_SR_ORIG_ARGS[@]+"${_SR_ORIG_ARGS[@]}"}
  root="$(fs_used_pct /)"; tmp="$(tmp_used_pct /tmp)"
  if [ -z "$root" ] && [ -z "$tmp" ]; then log "could not read df for / or /tmp"; _dtw_sleep "$INTERVAL"; continue; fi
  root="${root:-0}"; tmp="${tmp:-0}"
  poll "$root" "$tmp"
  # Keep the run logs bounded (their bloat feeds the very disk pressure this daemon
  # guards). This is the only place rotate-team-logs.sh runs. One find; it acts only on
  # a log past its size cap.
  [ -x "$repo/bin/rotate-team-logs.sh" ] && "$repo/bin/rotate-team-logs.sh" >/dev/null 2>&1 || true
  _dtw_sleep "$INTERVAL"
done
