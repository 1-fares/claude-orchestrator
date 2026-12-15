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
# operator (bin/lib/notify.sh) and, as one bus message, to the orchestrator.
#
# Run-log rotation: each cycle also runs bin/rotate-team-logs.sh. This daemon is that
# script's only caller, so DISK_TMP_WATCHDOG_DISABLED=1 also stops run-log rotation.
#
# Env: DISK_TMP_WATCHDOG_DISABLED=1 | DTW_*_PCT (see lib) | DTW_INTERVAL (default 120s —
#      disk fills slower than RAM) | DTW_LOG | DTW_HEALTH_DIR | DTW_MARKER | NTFY_URL |
#      DTW_BUS_SEND (default bin/bus-send.py) | DTW_BUS_TO (default orchestrator) |
#      DTW_BUS_TIMEOUT (default 10s).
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

[ "${DISK_TMP_WATCHDOG_DISABLED:-0}" = "1" ] && { echo "disk-tmp-watchdog disabled"; exit 0; }

# DTW_TEST=1 sources this file for unit tests: skip the singleton lock, pidfile, traps,
# and main loop, exposing the pure functions (fs_used_pct, disk_tmp_band, band_for).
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
    echo "_$(date -u +%Y-%m-%dT%H:%M:%SZ)_ — / used ${2}%, /tmp used ${3}%."
    echo "WARN (/ >=${DTW_ROOT_WARN_PCT}% or /tmp >=${DTW_TMP_WARN_PCT}%): a heavy-work gate, if"
    echo "configured, refuses heavy work (full jest suites, headless-Chrome/puppeteer,"
    echo "mongo-memory-server, ETL, builds) until recovery — those are the big /tmp producers."
    echo "FREEZE (/ >=${DTW_ROOT_FREEZE_PCT}% or /tmp >=${DTW_TMP_FREEZE_PCT}%): writes near failing — stop now."
    echo "Reclaim: docker volume/image prune (unused only); clear stale /tmp scratch after"
    echo "confirming no live test holds it."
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
bus_send() {  # <text>
  local err rc=0
  err="$(BUS_SEND_RETRY_S=0 timeout "$DTW_BUS_TIMEOUT" "$DTW_BUS_SEND" --name disk-tmp-watchdog \
           --to "$DTW_BUS_TO" --text "$1" </dev/null 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -eq 124 ] && err="timed out after ${DTW_BUS_TIMEOUT}s"
    log "bus send to $DTW_BUS_TO failed (rc=$rc${err:+: ${err##*$'\n'}}); band change not delivered on the bus"
  fi
  return 0
}

# band_change_notify <text>: the two deliveries of one band change, the operator's phone
# (notify.sh policy) and the orchestrator (bus). Called only on a change, never per poll.
band_change_notify() {
  notify "$1"
  bus_send "status: $1"
}

if [ "${DTW_TEST:-0}" = 1 ]; then return 0 2>/dev/null || exit 0; fi

log "start: warn />=${DTW_ROOT_WARN_PCT}% or tmp>=${DTW_TMP_WARN_PCT}%; freeze />=${DTW_ROOT_FREEZE_PCT}% or tmp>=${DTW_TMP_FREEZE_PCT}%; interval=${INTERVAL}s marker=${MARKER}"
cur_band=""
while :; do
  self_reload_check "$0" ${_SR_ORIG_ARGS[@]+"${_SR_ORIG_ARGS[@]}"}
  root="$(fs_used_pct /)"; tmp="$(fs_used_pct /tmp)"
  if [ -z "$root" ] && [ -z "$tmp" ]; then log "could not read df for / or /tmp"; _dtw_sleep "$INTERVAL"; continue; fi
  root="${root:-0}"; tmp="${tmp:-0}"
  new_band="$(band_for "$root" "$tmp" "$cur_band")"
  if [ "$new_band" != "$cur_band" ]; then
    case "$new_band" in
      FREEZE) log "BAND -> FREEZE (/ ${root}% / tmp ${tmp}%)"; write_marker FREEZE "$root" "$tmp"
              band_change_notify "🔴 [disk-tmp/${TEAM_RUN_ID:-legacy}] FREEZE: / ${root}% used, /tmp ${tmp}% used. Writes near failing (EDQUOT class); heavy work refused, stop launching now." ;;
      WARN)   log "BAND -> WARN (/ ${root}% / tmp ${tmp}%)"; write_marker WARN "$root" "$tmp"
              band_change_notify "🟠 [disk-tmp/${TEAM_RUN_ID:-legacy}] WARN: / ${root}% used, /tmp ${tmp}% used. Heavy work (test suites/puppeteer/mongo-mem/ETL/builds) refused until reclaimed (docker prune + stale /tmp clear)." ;;
      "")     log "BAND -> CLEAR (/ ${root}% / tmp ${tmp}%); headroom restored"
              rm -f "$MARKER" 2>/dev/null || true
              [ -n "$cur_band" ] && band_change_notify "🟢 [disk-tmp/${TEAM_RUN_ID:-legacy}] CLEAR: / ${root}% / /tmp ${tmp}%; heavy work allowed again." ;;
    esac
    cur_band="$new_band"
  else
    log "/ ${root}% / tmp ${tmp}% band=${cur_band:-clear}"
  fi
  # Keep the run logs bounded (their bloat feeds the very disk pressure this daemon
  # guards). This is the only place rotate-team-logs.sh runs. One find; it acts only on
  # a log past its size cap.
  [ -x "$repo/bin/rotate-team-logs.sh" ] && "$repo/bin/rotate-team-logs.sh" >/dev/null 2>&1 || true
  _dtw_sleep "$INTERVAL"
done
