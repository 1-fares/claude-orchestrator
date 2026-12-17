#!/usr/bin/env bash
# heavy-work-gate.sh — refuse to launch heavy work when host RAM or disk/tmp headroom
# is thin. OOM resilience: a local large jest coverage run (several GB of node) stacked
# on headless Chrome can drive a host OOM that kills role panes; and a /tmp tmpfs quota
# can fill with test scratch and break writes (EDQUOT) while the root fs still has space.
# This gate is what heavy-work launchers (full local test-suite runs, ETL containers,
# builds) consult so they DO NOT launch when the host is already near either band.
#
# It is self-sufficient and lightweight (no jq/tmux; python3 only for this uid's /tmp quota,
# bounded at 5 s): it reads /proc/meminfo, df and the quota LIVE, so it protects even if the
# watchdog daemons are down, AND honors a watchdog's marker if present. Shares the bands
# with the watchdogs via bin/lib/host-ram.sh and bin/lib/disk-tmp.sh, so "blocks" and
# "alerts" use the same thresholds.
#
# Usage:
#   bin/gates/heavy-work-gate.sh [--label "<what>"]    # exit 0 = OK to run; nonzero = REFUSE
#   e.g. before a full local suite:  bin/gates/heavy-work-gate.sh --label "jest full suite" && npm test
#   before a database restore:  bin/gates/heavy-work-gate.sh --restore --label "pg_restore of the test dump"
#   (a restore is also refused while / has HWG_RESTORE_MIN_FREE_GB or less free; see below)
# Exit: 0 OK; 1 REFUSE (WARN/FREEZE band, or the restore floor); 2 usage/unreadable.
set -uo pipefail

LABEL="heavy work"
RESTORE=0
while [ $# -gt 0 ]; do
  case "$1" in
    --label) [ $# -ge 2 ] || { echo "heavy-work-gate: --label needs a value" >&2; exit 2; }
             LABEL="$2"; shift 2 ;;
    --restore) RESTORE=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "heavy-work-gate: unknown arg '$1'" >&2; exit 2 ;;
  esac
done

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=bin/lib/host-ram.sh
. "$repo/bin/lib/host-ram.sh"
# shellcheck source=bin/lib/disk-tmp.sh
. "$repo/bin/lib/disk-tmp.sh"   # fs_used_pct, disk_tmp_band — disk/tmp band, single-sourced with disk-tmp-watchdog

# --- RAM band (OOM guard) ---
[ -r /proc/meminfo ] || { echo "heavy-work-gate: cannot read /proc/meminfo; refusing $LABEL to be safe" >&2; exit 1; }
ram="$(ram_used_pct < /proc/meminfo)"; swap="$(swap_used_pct < /proc/meminfo)"
[ -n "$ram" ] || { echo "heavy-work-gate: could not parse RAM; refusing $LABEL to be safe" >&2; exit 1; }
band="$(host_ram_band "$ram" "$swap")"   # FREEZE | WARN | "" — single-sourced with the watchdog
[ -n "$band" ] || band="OK"
RAM_MARKER="${HRW_MARKER:-${HRW_HEALTH_DIR:-${TEAM_DIR:-.}/health}/host-ram-low.md}"
if [ "$band" = "OK" ] && [ -f "$RAM_MARKER" ]; then band="WARN(marker)"; fi

# --- disk/tmp band (EDQUOT guard) ---
root_pct="$(fs_used_pct /)"; tmp_pct="$(tmp_used_pct /tmp)"   # /tmp: max(df, this uid's quota used%), refuse BEFORE EDQUOT
dt_band="$(disk_tmp_band "${root_pct:-0}" "${tmp_pct:-0}")"   # FREEZE | WARN | "" — single-sourced with the watchdog
[ -n "$dt_band" ] || dt_band="OK"
DT_MARKER="${DTW_MARKER:-${DTW_HEALTH_DIR:-${TEAM_DIR:-.}/health}/host-disk-tmp-low.md}"
if [ "$dt_band" = "OK" ] && [ -f "$DT_MARKER" ]; then dt_band="WARN(marker)"; fi

# --- decision: refuse if EITHER constraint trips ---
if [ "$band" != "OK" ]; then
  echo "heavy-work-gate: REFUSE ${LABEL} — host RAM ${ram}% used / swap ${swap}% (band ${band})." >&2
  echo "The host is near the OOM band (precursor: avail~1% + swap~95%). Run heavy work (full test" >&2
  echo "suites, ETL, builds) on CI, not the host; or wait for headroom (the host-ram-watchdog" >&2
  echo "clears its marker below the resume floor). Override only with explicit operator sign-off." >&2
  exit 1
fi
if [ "$dt_band" != "OK" ]; then
  echo "heavy-work-gate: REFUSE ${LABEL} — / ${root_pct:-?}% used, /tmp ${tmp_pct:-?}% of the binding limit (uid quota or tmpfs) (band ${dt_band})." >&2
  echo "The host is near the disk/tmp band (a /tmp tmpfs quota filled by stale puppeteer/jest/mongo-mem" >&2
  echo "scratch breaks writes with EDQUOT while / still has space). Heavy work is the big /tmp-scratch" >&2
  echo "producer. Reclaim first (docker volume/image prune of UNUSED only; clear stale /tmp scratch" >&2
  echo "after confirming no live test holds it), or run on CI. Override only with operator sign-off." >&2
  exit 1
fi
# --- restore free-space floor ---
# A database restore writes several GB to / at once, and a few in a row can fill it while both bands
# still read clear. A restore is recognised by --restore, or by a label holding the name of a tool
# that does nothing else (restore_re below, as a whole word in any case; pg_restore and mongorestore
# with a hyphen, an underscore or nothing between their two parts). The word "restore" alone
# says nothing: dotnet restore, git restore and a restored CI cache write no database. A restore
# through psql or mysql needs the flag. It is refused while / has HWG_RESTORE_MIN_FREE_GB or less
# available (default 15; an integer 1 to 9999, anything else is the default). An unreadable df
# refuses too: a restore is the one job that can fill / by itself. Test seam: HWG_ROOT_AVAIL_KB, honoured only with DTW_TEST_SEAMS=1.
label_lc="$(printf '%s' "$LABEL" | tr '[:upper:]' '[:lower:]')"
restore_re='(^|[^a-z0-9])(pg[-_]?restore|mongo[-_]?restore|myloader|mysqlimport|mariadb-import|impdp)([^a-z0-9]|$)'
if [[ "$label_lc" =~ $restore_re ]]; then RESTORE=1; fi
if [ "$RESTORE" = 1 ]; then
  min_gb="${HWG_RESTORE_MIN_FREE_GB:-15}"
  # Bound the length before any arithmetic: a 20-digit value overflows $(( )) and could pass a restore.
  case "$min_gb" in ''|*[!0-9]*|?????*) min_gb=15 ;; esac
  min_gb=$(( 10#$min_gb ))
  [ "$min_gb" -ge 1 ] || min_gb=15
  if [ "${DTW_TEST_SEAMS:-0}" = 1 ] && [ -n "${HWG_ROOT_AVAIL_KB:-}" ]; then
    avail_kb="$HWG_ROOT_AVAIL_KB"
  else
    avail_kb="$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')"
  fi
  case "$avail_kb" in
    ''|*[!0-9]*|????????????????*)
      echo "heavy-work-gate: REFUSE ${LABEL}: a restore needs more than ${min_gb}G free on /, and the free space on / could not be read." >&2
      exit 1 ;;
  esac
  if [ "$avail_kb" -le $(( min_gb * 1024 * 1024 )) ]; then
    echo "heavy-work-gate: REFUSE ${LABEL}: a restore needs more than ${min_gb}G free on /, and / has $(( avail_kb / 1024 / 1024 ))G free ($(( avail_kb / 1024 ))M)." >&2
    echo "Free space on / first (docker volume/image prune of UNUSED only, old restore dumps). Lower the" >&2
    echo "floor (HWG_RESTORE_MIN_FREE_GB) only with operator sign-off." >&2
    exit 1
  fi
fi
echo "heavy-work-gate: OK — RAM ${ram}% used, swap ${swap}%; / ${root_pct:-?}% , /tmp ${tmp_pct:-?}% (${LABEL} may run)."
exit 0
