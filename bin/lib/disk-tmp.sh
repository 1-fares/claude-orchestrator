#!/usr/bin/env bash
# disk-tmp.sh — shared df parsers + disk/tmp band thresholds.
#
# Single-sourced by bin/disk-tmp-watchdog.sh (the alerting daemon) and, if a
# deployment runs one, a heavy-work gate (the blocking side), so the band the gate
# enforces can never drift from the band the watchdog alerts on.
#
# Why this exists: a host can hit EDQUOT ("Disk quota exceeded") on /tmp writes WHILE
# the root filesystem still has plenty of free space. A per-user quota on a /tmp tmpfs
# fills with stale test scratch (headless-Chrome/puppeteer profiles, jest temp dirs,
# mongo-memory-server data) and silently breaks shell output-capture mid-command. A RAM
# guard does not see this. This adds the missing disk/tmp band.
#
# TWO independent signals (a trip on EITHER is a trip):
#   - / (root fs): a full root blocks all writes (evidence dirs, logs, builds).
#   - /tmp (often tmpfs, sometimes under a per-user quota): fills fast with test
#     scratch; when tmpfs it also feeds host swap. tmp is the more fragile of the two,
#     so its WARN band is lower.
# Bands:
#   FREEZE: root used >= ROOT_FREEZE (92)  OR  tmp used >= TMP_FREEZE (88).
#   WARN:   root used >= ROOT_WARN   (85)  OR  tmp used >= TMP_WARN   (75).
#   CLEAR:  below both. All env-overridable; defaults set only if unset.
: "${DTW_ROOT_WARN_PCT:=85}"     # / used% >= -> WARN
: "${DTW_ROOT_FREEZE_PCT:=92}"   # / used% >= -> FREEZE
: "${DTW_ROOT_RESUME_PCT:=80}"   # / used% <  -> eligible to CLEAR (watchdog hysteresis floor)
: "${DTW_TMP_WARN_PCT:=75}"      # /tmp used% >= -> WARN (tmp is the fragile one)
: "${DTW_TMP_FREEZE_PCT:=88}"    # /tmp used% >= -> FREEZE
: "${DTW_TMP_RESUME_PCT:=65}"    # /tmp used% <  -> eligible to CLEAR
#
# The /tmp figure is measured against the limit that bites. With a per-user quota on the /tmp
# tmpfs, the hard limit can sit below the size of the tmpfs: EDQUOT then arrives while df of the
# tmpfs still reads, say, 80%, so a FREEZE band on df alone is never reached first. tmp_used_pct
# reports the larger of
#   - df used% of the filesystem (a full tmpfs still stops everyone), and
#   - this uid's used% of its own block quota (bin/lib/tmp_quota.py, quotactl_fd, no quota tools).
# When the mount has a user quota that cannot be read, df is scaled to where the quota is expected
# to sit (DTW_TMP_QUOTA_DF_PCT, default 80: df 80% reads as 100%), so an unreadable quota errs
# toward refusing, never toward EDQUOT. Without a user quota on the mount, df alone is used. The
# TMP thresholds are therefore percent of the BINDING limit. Test seam: DTW_TMP_QUOTA_CMD, honoured
# only with DTW_TEST_SEAMS=1 (the gate sources this lib: an environment value alone must not run a
# command).
: "${DTW_TMP_QUOTA_DF_PCT:=80}"   # df% at which the uid quota is expected to bite, used only when it cannot be read
_DT_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# fs_used_pct <mountpoint> -> integer used% from df (POSIX -P), or empty if unreadable.
# Lightweight: df only, no jq/python, so it still runs when the host is tight.
fs_used_pct() {
  df -P "$1" 2>/dev/null | awk 'NR==2 { p=$5; gsub(/%/,"",p); print p }'
}

# tmp_quota_pct [mount] -> this uid's used% of its block quota, "none" (no limit), or empty (unreadable).
tmp_quota_pct() {
  if [ "${DTW_TEST_SEAMS:-0}" = 1 ] && [ -n "${DTW_TMP_QUOTA_CMD:-}" ]; then ${DTW_TMP_QUOTA_CMD} 2>/dev/null | head -1; return 0; fi
  timeout 5 python3 -I "$_DT_LIB_DIR/tmp_quota.py" "${1:-/tmp}" 2>/dev/null | head -1
}

# tmp_used_pct [mount] -> integer: max(df used%, uid quota used%), or df scaled by DTW_TMP_QUOTA_DF_PCT
# when a quota is configured but cannot be read. Empty only when df itself is unreadable.
tmp_used_pct() {
  local m="${1:-/tmp}" df q k="$DTW_TMP_QUOTA_DF_PCT"
  # Anything but an integer 1..100 is the default 80 (0 would divide by zero); 08 and 09 are decimal.
  case "$k" in ''|*[!0-9]*|????*) k=80 ;; esac
  k=$(( 10#$k ))
  { [ "$k" -ge 1 ] && [ "$k" -le 100 ]; } 2>/dev/null || k=80
  df="$(fs_used_pct "$m")"
  q="$(tmp_quota_pct "$m")"
  case "$q" in
    none) printf '%s\n' "$df"; return 0 ;;
    ''|*[!0-9]*)
      [ -n "$df" ] || return 0
      printf '%s\n' $(( (df * 100 + k - 1) / k )); return 0 ;;
  esac
  [ -n "$df" ] || df=0
  if [ "$q" -gt "$df" ]; then printf '%s\n' "$q"; else printf '%s\n' "$df"; fi
}

# disk_tmp_band <root_used%> <tmp_used%> -> FREEZE | WARN | "" (clear).
# A trip on EITHER filesystem trips the band (independent signals). Empty inputs are
# treated as 0 (unreadable df -> do not false-trip; the watchdog logs the read failure).
disk_tmp_band() {
  local r="${1:-0}" t="${2:-0}"
  [ -n "$r" ] || r=0; [ -n "$t" ] || t=0
  if   [ "$r" -ge "$DTW_ROOT_FREEZE_PCT" ] || [ "$t" -ge "$DTW_TMP_FREEZE_PCT" ]; then echo FREEZE
  elif [ "$r" -ge "$DTW_ROOT_WARN_PCT" ]   || [ "$t" -ge "$DTW_TMP_WARN_PCT" ];   then echo WARN
  else echo ""
  fi
}
