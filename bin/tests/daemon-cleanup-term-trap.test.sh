#!/usr/bin/env bash
# daemon-cleanup-term-trap.test.sh: a daemon's EXIT cleanup is not cut short by a second TERM.
#
# A daemon can get two TERMs in a row: `timeout` signals its child and then its whole process group. With
# `trap cleanup EXIT; trap 'exit 0' TERM INT` the second TERM runs `exit 0` inside the cleanup, and the pidfile stays
# behind. So every cleanup ignores TERM and INT as its first statement.
#
#   1  behaviour: the real cleanup line of each watchdog, with the script's own two trap lines, run in a stand-in
#      daemon. Its `rm` marks the entry into the cleanup and waits 0.5 s, so the second TERM lands inside the cleanup.
#   2  behaviour: the same for the EXIT trap of api-watchdog.sh, whose TERM trap is another one.
#   3  behaviour: tmux-watchdog.sh itself under a real `timeout`, which sends both TERMs at once, 40 times.
#   4  structure: a cleanup function that ignores the signals is called from its EXIT trap only; called in the normal
#      flow it would leave the daemon deaf to TERM.
# Only processes this test starts are signalled; no tmux, no bus, no team directory.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
W="$(mktemp -d "${TMPDIR:-/tmp}/orch-test-cleanup-term.XXXXXX")" || exit 1
trap 'rm -rf "${W:?}"' EXIT
pass=0; fail=0
ck() { if [ "$2" = "$3" ]; then printf '  ok   %s\n' "$1"; pass=$((pass + 1))
       else printf '  FAIL %s (got %s, want %s)\n' "$1" "$2" "$3"; fail=$((fail + 1)); fi; }

# stand_in <name> <pidfile variable> <definition or empty> <EXIT trap line> <TERM trap line>: writes $W/<name>.sh
stand_in() {
  { printf '%s="$1"; M="$2"; _sleep_pid=""\n' "$2"
    printf 'echo $$ > "$%s"\n' "$2"
    printf 'rm() { echo in > "$M"; sleep 0.5; command rm "$@"; }\n'
    [ -n "$3" ] && printf '%s\n' "$3"
    printf '%s\n%s\n' "$4" "$5"
    printf 'while :; do sleep 30 & _sleep_pid=$!; wait "$!" 2>/dev/null; done\n'
  } > "$W/$1.sh"
}
# run <name> <0|1>: one TERM, with 1 a second one inside the cleanup; prints what became of the pidfile
run() {
  local pf="$W/$1.$2.pid" m="$W/$1.$2.mark" p
  bash "$W/$1.sh" "$pf" "$m" >/dev/null & p=$!
  for _ in $(seq 1 100); do [ -s "$pf" ] && break; sleep 0.05; done
  sleep 0.2   # past the trap lines and into the wait
  kill -TERM "$p"
  if [ "$2" = 1 ]; then
    for _ in $(seq 1 200); do [ -e "$m" ] && break; sleep 0.01; done
    [ -e "$m" ] || { echo cleanup-not-entered; wait "$p" 2>/dev/null; return; }
    kill -TERM "$p" 2>/dev/null
  fi
  wait "$p" 2>/dev/null
  [ -e "$pf" ] && echo left || echo removed
}

echo "1. the watchdogs with a cleanup function"
specs="compaction-watchdog:_compact_cleanup:_COMPACT_PIDF disk-tmp-watchdog:_dtw_cleanup:_DTW_PIDF host-ram-watchdog:_hrw_cleanup:_HRW_PIDF tmux-watchdog:_twd_cleanup:pidf"
for spec in $specs; do
  IFS=: read -r f fn var <<<"$spec"
  def="$(grep -E "^$fn\(\) \{.*\}$" "$repo/bin/$f.sh")"
  t1="$(grep -E "^trap $fn EXIT$" "$repo/bin/$f.sh")"; t2="$(grep -E "^trap 'exit 0' TERM INT$" "$repo/bin/$f.sh")"
  ck "$f: its cleanup and trap lines were found" "$(printf '%s\n' "$def" "$t1" "$t2" | grep -c .)" 3
  stand_in "$f" "$var" "$def" "$t1" "$t2"
  ck "$f: one TERM: the pidfile is removed" "$(run "$f" 0)" removed
  ck "$f: a second TERM inside the cleanup: the pidfile is still removed" "$(run "$f" 1)" removed
done

echo "2. api-watchdog.sh"
t1="$(sed -nE "s/^ *(trap '.*watchdog_pidf.*' EXIT).*/\1/p" "$repo/bin/api-watchdog.sh")"
t2="$(grep -E "^trap '.*exit 0' TERM INT$" "$repo/bin/api-watchdog.sh")"
ck "api-watchdog: its two trap lines were found" "$(printf '%s\n' "$t1" "$t2" | grep -c .)" 2
stand_in api-watchdog watchdog_pidf "" "$t1" "$t2"
ck "api-watchdog: one TERM: the pidfile is removed" "$(run api-watchdog 0)" removed
ck "api-watchdog: a second TERM inside the cleanup: the pidfile is still removed" "$(run api-watchdog 1)" removed

echo "3. tmux-watchdog.sh under timeout"
mkdir "$W/bin"; printf '#!/bin/sh\nexit 0\n' > "$W/bin/tmux"; chmod +x "$W/bin/tmux"
# under_timeout <n>: start it on a team directory of its own, one TERM to timeout; prints what became of the pidfile
under_timeout() {
  local td="$W/team.$1" p; mkdir "$td"; : > "$td/active"
  env -u NTFY_URL PATH="$W/bin:$PATH" TEAM_DIR="$td" TEAM_DIR_ALLOW_OVERRIDE=1 NOTIFY_SINK="$td/notify" \
    timeout 60 bash "$repo/bin/tmux-watchdog.sh" >/dev/null 2>&1 & p=$!
  for _ in $(seq 1 300); do [ -s "$td/health/tmux.json" ] && break; sleep 0.05; done
  [ -e "$td/tmux-watchdog.pid" ] || { echo no-pidfile; return; }
  kill -TERM "$p"; wait "$p" 2>/dev/null
  [ -e "$td/tmux-watchdog.pid" ] && echo left || echo removed
}
for i in $(seq 1 40); do under_timeout "$i" > "$W/ut.$i" & [ $((i % 8)) = 0 ] && wait; done; wait
ck "tmux-watchdog: 40 stops by timeout: the pidfile is removed each time" "$(cat "$W"/ut.* | sort | uniq -c | tr -s ' ')" " 40 removed"

echo "4. a cleanup that ignores the signals runs from its EXIT trap only"
for spec in $specs; do
  IFS=: read -r f fn _ <<<"$spec"
  ck "$f: $fn is called from its EXIT trap only" \
     "$(sed 's/#.*//' "$repo/bin/$f.sh" | grep -wF "$fn" | grep -vcE "^$fn\(\) \{|^trap '?$fn'? EXIT")" 0
done

printf '\ndaemon-cleanup-term-trap: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
