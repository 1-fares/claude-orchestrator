#!/usr/bin/env bash
# disk-tmp-watchdog-mover.test.sh: /tmp is measured against this uid's quota (bin/lib/tmp_quota.py, bin/lib/disk-tmp.sh,
# bin/gates/heavy-work-gate.sh), bin/disk-tmp-watchdog.sh starts the scratch mover when /tmp trips its band and sends
# one task when a band is held, and bin/rotate-team-logs.sh leaves the archive and the aside dir alone.
#
# The mover is a stub that writes one line; the real one is never started. The bus sender is a stub, the notification
# sinks are files. The daemon part runs a copy of bin/ on a TEAM_DIR of its own and is ended by its pid.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${1:-}" != --scratch ]; then exec python3 -I "$repo/bin/tests/lib/with-scratch.py" disk-tmp-mover -- bash "$0"; fi
W="$2"
[ -n "$W" ] && [ -d "$W" ] || { echo "FATAL: no scratch directory"; exit 2; }
DTW="$repo/bin/disk-tmp-watchdog.sh"; GATE="$repo/bin/gates/heavy-work-gate.sh"
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
export NOTIFY_SINK="$W/notify.sink" WATCH_ALERT_SINK="$W/watch.sink"
unset TEAM_DIR TEAM_ROLE NTFY_URL DTW_ROOT_WARN_PCT DTW_ROOT_FREEZE_PCT DTW_ROOT_RESUME_PCT DTW_TMP_WARN_PCT DTW_TMP_FREEZE_PCT \
  DTW_TMP_RESUME_PCT DTW_TMP_QUOTA_DF_PCT DTW_TMP_QUOTA_CMD DTW_TEST_SEAMS DTW_TEST DTW_MOVER DTW_MOVER_LOG DTW_MOVER_TIMEOUT DTW_MOVER_GAP_S DTW_REPEAT_S \
  DTW_PERSIST_S DTW_PERSIST_TO DTW_EPISODE DTW_BUS_SEND DTW_BUS_TO DTW_BUS_TIMEOUT DTW_INTERVAL DTW_MARKER DTW_HEALTH_DIR

echo "== 1. the quota reader (bin/lib/tmp_quota.py)"
# quota <code>: the reader loaded as m, <code> run on it.
quota() { python3 -I - "$repo/bin/lib/tmp_quota.py" <<PY
import importlib.util, errno, os, struct, sys
spec = importlib.util.spec_from_file_location("tq", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
class Libc:   # stands in for the kernel: fills struct if_dqblk, or fails with an errno
    def __init__(self, hard=0, soft=0, space=0, valid=m.QIF_BLIMITS | m.QIF_SPACE, err=0):
        self.q, self.err = (hard, soft, space, 0, 0, 0, 0, 0, valid), err
    def syscall(self, nr, fd, cmd, uid, buf):
        m.ctypes.set_errno(self.err)
        if self.err:
            return -1
        raw = m.IF_DQBLK.pack(*self.q); buf[:len(raw)] = raw
        return 0
def read(option, **kw):
    libc = Libc(**kw)
    m.ctypes.CDLL = lambda *a, **k: libc
    m.mount_has_user_quota = lambda path: option
    m.main(["/"])
m.platform.machine = lambda: "x86_64"
$1
PY
}
t="$(python3 -I "$repo/bin/lib/tmp_quota.py" /tmp)"; rc=$?
case "$rc:$t" in 0:none|0:[0-9]*) ok "on this host's /tmp it answers (${t%%$'\n'*})" ;; *) no "real /tmp" "rc=$rc '$t' (a mount with a quota option that cannot be read gives nothing: check by hand)" ;; esac
t="$(python3 -I "$repo/bin/lib/tmp_quota.py" "$W/no-such-mount")"; rc=$?
[ "$rc" = 0 ] && [ -z "$t" ] && ok "a missing mount is unreadable: no output, rc 0" || no "missing mount" "rc=$rc '$t'"
t="$(quota 'read(True, hard=1000, space=501 * 1024 + 1)')"
[ "$t" = 51 ] && ok "used percent of the hard limit, rounded up (50.1 -> 51)" || no "percent" "$t"
t="$(quota 'read(True, hard=0, soft=200, space=100 * 1024); read(True, hard=400, soft=200, space=100 * 1024)' | tr '\n' ' ')"
[ "$t" = "50 25 " ] && ok "the soft limit counts only when there is no hard one" || no "soft limit" "$t"
t="$(quota 'read(True); read(True, err=errno.ESRCH); read(False, err=errno.ENOSYS)' | tr '\n' ' ')"
[ "$t" = "none none none " ] && ok "no limit, quotas off (ESRCH), or no quota option on the mount: none" || no "none" "$t"
t="$(quota 'read(True, err=errno.EPERM); read(None, err=errno.EPERM); read(True, hard=10, space=1, valid=0)')"
[ -z "$t" ] && ok "a quota option and a failed call, or an answer without the block fields: unreadable" || no "unreadable" "$t"
t="$(quota 'm.platform.machine = lambda: "unknown-cpu"
read(False, hard=10, space=1024); read(True, hard=10, space=1024)')"
[ "$t" = none ] && ok "an architecture whose call number is not known: none without a quota option, else unreadable" || no "architecture" "$t"

echo "== 2. the /tmp band against the binding limit"
# shellcheck source=bin/lib/disk-tmp.sh
. "$repo/bin/lib/disk-tmp.sh"
df() { printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\ntmpfs 100 %s 0 %s%% /tmp\n' "$FDF" "$FDF"; }   # this shell only
FDF=40
tq() { DTW_TEST_SEAMS=1 DTW_TMP_QUOTA_CMD="$1" DTW_TMP_QUOTA_DF_PCT="${2-80}" tmp_used_pct /tmp 2>"$W/q.err"; }
t="$(tq 'echo 93')"; [ "$t" = 93 ] && ok "quota above df wins (93)" || no "max" "$t"
t="$(tq 'echo 0')"; [ "$t" = 40 ] && ok "df above quota wins (40)" || no "max df" "$t"
t="$(tq 'echo none')"; [ "$t" = 40 ] && ok "no limit: df only" || no "none" "$t"
t="$(tq false)"; [ "$t" = 50 ] && ok "unreadable quota: df scaled to the quota point (40% of 80 -> 50%)" || no "scaled" "$t"
for k in 0 abc 150 1000 ''; do
  t="$(tq false "$k")"; [ "$t" = 50 ] && [ ! -s "$W/q.err" ] && ok "DTW_TMP_QUOTA_DF_PCT='$k' falls back to 80, no error" || no "df pct $k" "t=$t $(cat "$W/q.err")"
done
t="$(tq false 08)"; [ "$t" = 500 ] && [ ! -s "$W/q.err" ] && ok "DTW_TMP_QUOTA_DF_PCT=08 reads as 8, not octal" || no "df pct 08" "t=$t $(cat "$W/q.err")"
FDF=80; t="$(disk_tmp_band 10 "$(tq false)")"; [ "$t" = FREEZE ] && ok "unreadable quota: df at the point where writes start to fail reads FREEZE" || no "scaled freeze" "$t"
unset -f df
t="$(DTW_TMP_QUOTA_CMD='echo 99' tmp_quota_pct /tmp)"; [ "$t" != 99 ] && ok "without DTW_TEST_SEAMS=1 the quota command is ignored" || no "seam guard" "$t"
# The gate, with the bands that do not matter here opened so that only /tmp decides.
gate() { env TEAM_DIR="$W/gate-team" HRW_WARN_PCT=101 HRW_FREEZE_PCT=101 HRW_SWAP_HI_PCT=101 DTW_ROOT_WARN_PCT=101 DTW_ROOT_FREEZE_PCT=101 \
  DTW_TEST_SEAMS=1 DTW_TMP_QUOTA_CMD="echo $1" DTW_TMP_WARN_PCT="${2:-75}" DTW_TMP_FREEZE_PCT="${2:-88}" "$GATE" --label t 2>&1; }
out="$(gate 99)"; rc=$?
[ "$rc" = 1 ] && grep -q 'REFUSE t .*/tmp 99% of the binding limit' <<<"$out" && ok "the gate refuses on the quota figure" || no "gate quota" "rc=$rc $out"
out="$(gate 1 101)"; rc=$?
[ "$rc" = 0 ] && grep -q '^heavy-work-gate: OK' <<<"$out" && ok "control: it passes when /tmp is below the band" || no "gate control" "rc=$rc $out"

echo "== 3. the mover starts when /tmp trips the band"
cat > "$W/stub-send.py" <<'PY'
#!/usr/bin/env python3
import os, sys, time
with open(os.environ["STUB_SENDS"], "a") as f:
    f.write("\t".join(sys.argv[1:]) + "\n")
time.sleep(float(os.environ.get("STUB_SLEEP", "0")))
sys.exit(int(os.environ.get("STUB_RC", "0")))
PY
cat > "$W/stub-mover.py" <<'PY'
import os, sys
with open(os.environ["STUB_MOVER_OUT"], "a") as f:
    f.write(f"args={' '.join(sys.argv[1:])} fd204={os.path.exists('/proc/self/fd/204')} ppid={os.getppid()}\n")
PY
chmod +x "$W/stub-send.py"
mkdir -p "$W/team/health" "$W/team/reports"
wenv() { env TEAM_DIR="$W/team" TEAM_RUN_ID=rTEST DTW_TEST=1 DTW_BUS_SEND="$W/stub-send.py" STUB_SENDS="$W/sends" \
  DTW_LOG="$W/dtw.log" NOTIFY_LOG="$W/team/reports/notify.log" STUB_MOVER_OUT="$W/mover.out" DTW_INTERVAL=120 "$@"; }
# movers <n>: wait up to 10 s for the stub's n-th line (the mover is detached), then a moment for one too many.
movers() { local i n=0; for i in $(seq 50); do n="$(grep -c . "$W/mover.out")"; [ "$n" -ge "$1" ] && break; sleep 0.2; done; sleep 0.6; n="$(grep -c . "$W/mover.out")"; [ "$n" = "$1" ]; }
: > "$W/sends"; : > "$W/mover.out"
wenv DTW_MOVER="$W/stub-mover.py" DTW_MOVER_GAP_S=0 bash -c 'exec 204>"$2"; . "$1" || exit 9; echo "$$" > "$3"
  on_band_change WARN 10 76; on_band_change FREEZE 10 90; on_band_change "" 10 10' _ "$DTW" "$W/lock204" "$W/shell.pid" >/dev/null 2>&1
movers 2 && ok "it starts on the WARN entry and on the FREEZE entry, not on CLEAR" || no "mover calls" "$(cat "$W/mover.out")"
[ "$(grep -c 'args=--auto --tell orchestrator fd204=False' "$W/mover.out")" = 2 ] && ok "it runs --auto (TMP_MOVER_APPLY decides) --tell, with fd 204 (the singleton lock) closed" || no "fd204" "$(cat "$W/mover.out")"
! grep -q "ppid=$(cat "$W/shell.pid")\$" "$W/mover.out" && ok "it is detached (not a child of the watchdog)" || no "detached" "$(cat "$W/mover.out")"
wenv DTW_MOVER="$W/stub-mover.py" bash -c '. "$1"; on_band_change WARN 86 20' _ "$DTW" >/dev/null 2>&1
movers 2 && grep -q 'mover: not started, /tmp 20% is below WARN' "$W/dtw.log" \
  && ok "a WARN tripped by / alone does not start it (it writes to the archive's file system)" || no "root-tripped mover" "$(tail -2 "$W/dtw.log")"
wenv bash -c '. "$1"; on_band_change WARN 10 76' _ "$DTW" >/dev/null 2>&1
movers 2 && grep -q "mover: not started (DTW_MOVER='' missing or disabled)" "$W/dtw.log" \
  && ok "under DTW_TEST without DTW_MOVER the real mover is never started" || no "test default" "$(tail -2 "$W/dtw.log")"
m="$(env -u DTW_MOVER TEAM_DIR="$W/team" DTW_TEST=1 bash -c 'DTW_TEST=0; eval "$(grep -E "^if \[ .*MOVER=" "$1")"; echo "$MOVER"' _ "$DTW" 2>/dev/null)"
[ "$m" = /bin/tmp-scratch-mover.py ] && [ -f "$repo$m" ] && ok "the daemon's default mover is bin/tmp-scratch-mover.py" || no "daemon default" "$m"

# 30 polls of 120 s each: /tmp goes to and fro between two bands, then stays in one.
polls() { : > "$W/sends"; : > "$W/mover.out"; : > "$W/dtw.log"; wenv DTW_MOVER="$W/stub-mover.py" bash -c '. "$1"; t=1800000000; shift
  while [ $# -gt 0 ]; do for i in $(seq "$1"); do poll 10 "$2" $t; t=$((t+120)); [ "$2" = "$3" ] || { poll 10 "$3" $t; t=$((t+120)); }; done; shift 3; done' _ "$DTW" "$@" >/dev/null 2>&1; }
said() { sed -n 's/.*--text\tstatus: .*\] \([A-Z]*\): .*/\1/p' "$W/sends" | tr '\n' ' '; }
polls 14 87 88; s="$(said)"
movers 1 && [ "$s" = "WARN FREEZE " ] && [ "$(grep -c 'BAND ->' "$W/dtw.log")" = 28 ] \
  && ok "28 polls between WARN and FREEZE within an hour: each band is announced once, the mover starts once" || no "flapping" "said: $s $(cat "$W/mover.out")"
polls 14 87 88 10 87 87; s="$(said)"
movers 2 && [ "$s" = "WARN FREEZE WARN " ] && ok "... then WARN holds: it is announced, and the mover starts again, when the hour is over" || no "pending" "said: $s $(cat "$W/mover.out")"
polls 5 80 10 1 90 90; s="$(said)"
[ "$s" = "WARN CLEAR WARN FREEZE " ] && ok "between WARN and CLEAR: a CLEAR is held back, a band for the worse never is" || no "worse at once" "said: $s"
polls 1 80 80 1 10 10; s="$(said)"; [ "$s" = "WARN CLEAR " ] && ok "control: a WARN that clears is announced with its CLEAR at once" || no "clear" "said: $s"

echo "== 4. a band held for DTW_PERSIST_S sends one task per episode"
t0=1800000000
run4() { wenv "$@"; }
: > "$W/sends"
run4 DTW_PERSIST_S=7200 DTW_PERSIST_TO=devops bash -c '. "$1"; t="$2"
  for d in $(seq 0 120 9000); do episode_tick WARN 10 76 $((t+d)); done   # one tick per poll, as the loop does
  episode_tick FREEZE 10 90 $((t+9120)); episode_tick "" 10 10 $((t+9240))
  t2=$((t+20000)); for d in $(seq 0 120 7080); do episode_tick WARN 10 77 $((t2+d)); done
  episode_tick WARN 10 77 $((t2+7199)); episode_tick WARN 10 77 $((t2+7200))' _ "$DTW" "$t0" >/dev/null 2>&1
nt="$(grep -c $'^--name\tdisk-tmp-watchdog\t--to\tdevops\t--text\ttask: disk-tmp WARN held' "$W/sends")"
ns="$(grep -c $'^--name\tdisk-tmp-watchdog\t--to\torchestrator\t--text\tstatus: \\[disk-tmp/rTEST\\] WARN held .*one task sent to devops' "$W/sends")"
[ "$nt" = 2 ] && [ "$ns" = 2 ] && grep -q 'or report the owner, then reply done to orchestrator\.$' "$W/sends" && ok "a WARN held 2 h: one task to DTW_PERSIST_TO and one status to the orchestrator; a new episode sends again" || no "persist sends" "task=$nt status=$ns $(cat "$W/sends")"
[ "$(grep -c . "$W/sends")" = 4 ] && ok "nothing else was sent (none before 2 h, none repeated, none on the change to FREEZE)" || no "extra sends" "$(cat "$W/sends")"
grep -q 'held 2h0m since 2027-01-15T08:00Z' "$W/sends" && ok "the task says how long and since when" || no "persist text" "$(head -1 "$W/sends")"
tick() { run4 bash -c '. "$1"; shift; for n in "$@"; do episode_tick WARN 10 76 "$n"; done' _ "$DTW" "$@" >/dev/null 2>&1; }
EP="$W/team/health/disk-tmp-episode"
: > "$W/sends"; printf '%s %s 0 WARN\n' "$t0" "$((t0+7100))" > "$EP"; tick "$((t0+7200))"
[ "$(grep -c . "$W/sends")" = 1 ] && grep -q -- $'--to\torchestrator\t--text\ttask: disk-tmp WARN held' "$W/sends" && ! grep -q 'then reply done' "$W/sends" \
  && ok "by default the task goes to the orchestrator, without a second status line; a fresh episode file keeps its clock" || no "default recipient" "$(cat "$W/sends")"
: > "$W/sends"; printf '%s %s 0 WARN\n' "$t0" "$t0" > "$EP"; tick "$((t0+30000))"
[ ! -s "$W/sends" ] && ok "an episode file nobody refreshed (the daemon was down) does not escalate a new WARN at once" || no "stale episode" "$(cat "$W/sends")"
: > "$W/sends"; printf '%s %s 0 WARN\n' "$t0" "$((t0+7100))" > "$EP"
run4 STUB_RC=1 DTW_PERSIST_TO=devops bash -c '. "$1"; episode_tick WARN 10 76 "$2"' _ "$DTW" "$((t0+7200))" >/dev/null 2>&1
read -r _ _ esc _ < "$EP"
[ "$esc" = 0 ] && [ "$(grep -c . "$W/sends")" = 1 ] && grep -q 'PERSIST: not marked sent; tried again on the next poll' "$W/dtw.log" \
  && ok "a failed send is not marked sent, and no status claims it was" || no "failed send" "esc=$esc $(cat "$W/sends")"
: > "$W/sends"; tick "$((t0+7320))" "$((t0+7440))"; read -r _ _ esc _ < "$EP"
[ "$esc" = 1 ] && [ "$(grep -c . "$W/sends")" = 1 ] && ok "the next poll sends it, the one after sends nothing" || no "retry send" "esc=$esc $(cat "$W/sends")"
: > "$W/sends"; printf '%s %s 0 WARN\n' "$t0" "$((t0+7100))" > "$EP"
run4 DTW_INTERVAL=2m DTW_PERSIST_S=x bash -c '. "$1"; episode_tick WARN 10 76 "$2"' _ "$DTW" "$((t0+7200))" >/dev/null 2>"$W/iv.err"
[ "$(grep -c . "$W/sends")" = 1 ] && [ ! -s "$W/iv.err" ] && ok "an interval sleep accepts but arithmetic does not (2m), and a bad DTW_PERSIST_S, do not break the poll" || no "interval form" "$(cat "$W/iv.err")"

# What the full disk does to the episode file here: nothing can be written where it belongs.
long() { run4 "$@" bash -c '. "$1"; t="$2"; for d in $(seq 0 "$3" 18000); do episode_tick WARN 10 99 $((t+d)); done' _ "$DTW" "$t0" "${STEP:-120}" >/dev/null 2>&1; }
: > "$W/sends"; long DTW_EPISODE="$W/no-such-dir/episode"
[ "$(grep -c . "$W/sends")" = 1 ] && grep -q 'held 2h0m since' "$W/sends" && ok "an episode that cannot be saved is kept in memory: one task after 2 h, no more" || no "unsaved episode" "$(cat "$W/sends")"
: > "$W/sends"; printf '%s %s 0 WARN\n' "$t0" "$((t0-60))" > "$EP"; chmod 500 "$W/team/health"; long; chmod 700 "$W/team/health"
[ "$(grep -c . "$W/sends")" = 1 ] && ok "... also when an older state of it is in the file" || no "old episode file" "$(cat "$W/sends")"
: > "$W/sends"; : > "$W/dtw.log"; printf '%s %s 0 WARN\n' "$t0" "$((t0+7100))" > "$EP"
run4 STUB_SLEEP=20 DTW_BUS_TIMEOUT=1 bash -c '. "$1"; for d in 7200 7320 7440; do episode_tick WARN 10 76 $(($2+d)); done' _ "$DTW" "$t0" >/dev/null 2>&1
[ "$(grep -c . "$W/sends")" = 1 ] && [ "$(grep -c 'rc=124: timed out after 1s): may have been delivered, not sent again' "$W/dtw.log")" = 1 ] && ok "a send that timed out counts as sent: it may have arrived" || no "timed out send" "$(cat "$W/sends" "$W/dtw.log")"
: > "$EP"; : > "$W/sends"; STEP=1200 long DTW_INTERVAL=20m
[ "$(grep -c . "$W/sends")" = 1 ] && ok "polls 20 minutes apart (DTW_INTERVAL=20m) are one episode, with its task after 2 h" || no "20m" "$(cat "$W/sends")"
iv="$(for v in 90 2m 0.5 1h 010 0 0m 5x "1 2" inf ''; do wenv DTW_INTERVAL="$v" bash -c '. "$1"; echo "$INTERVAL/$EPISODE_STALE_S${_interval_bad:+!}"' _ "$DTW"; done | tr '\n' ' ')"
[ "$iv" = "90/780 2m/840 0.5/602 1h/7800 010/620 120/840! 120/840! 120/840! 120/840! 120/840! 120/840 " ] && ok "DTW_INTERVAL as sleep takes it; anything else, 0 too, is 120 s" || no "intervals" "$iv"

echo "== 5. the running daemon"
mkdir -p "$W/repo" "$W/team2/audit" "$W/team2/health" "$W/team2/reports"; cp -r "$repo/bin" "$W/repo/bin"
# /tmp at 70% is in the dead band (RESUME 65, WARN 75): only the resumed episode keeps it WARN. Then 80%: the mover.
echo 70 > "$W/quota"; printf '#!/bin/sh\ncat %s\n' "$W/quota" > "$W/quota.sh"; chmod +x "$W/quota.sh"
ep0=$(( $(date +%s) - 3000 )); printf '%s %s 0 WARN\n' "$ep0" "$(( $(date +%s) - 30 ))" > "$W/team2/health/disk-tmp-episode"
: > "$W/mover.out"
D="$W/team2/disk-tmp-watchdog.log"
env -u TMUX TEAM_DIR="$W/team2" TEAM_RUN_ID=rTEST2 DTW_INTERVAL=1 SELF_RELOAD_MIN_AGE=1 DTW_MOVER="$W/stub-mover.py" STUB_MOVER_OUT="$W/mover.out" \
  DTW_BUS_SEND="$W/stub-send.py" STUB_SENDS="$W/sends2" NOTIFY_LOG="$W/team2/reports/notify.log" DTW_ROOT_WARN_PCT=101 DTW_ROOT_FREEZE_PCT=101 \
  DTW_ROOT_RESUME_PCT=101 DTW_TMP_FREEZE_PCT=101 DTW_TEST_SEAMS=1 DTW_TMP_QUOTA_CMD="$W/quota.sh" timeout 120 "$W/repo/bin/disk-tmp-watchdog.sh" >"$W/daemon.out" 2>&1 &
dt=$!
trap 'kill "$dt" 2>/dev/null' EXIT
until_log() { local i; for i in $(seq 150); do [ "$(grep -c -- "$1" "$D" 2>/dev/null)" -ge "$2" ] 2>/dev/null && return 0; sleep 0.2; done; return 1; }
until_log 'band=WARN' 1 || no "the daemon polls" "$(cat "$W/daemon.out")"
p1="$(cat "$W/team2/disk-tmp-watchdog.pid")"
printf '\n# reload probe\n' >> "$W/repo/bin/lib/disk-tmp.sh"
until_log 'start: warn' 2 && ok "a change to a library it sources re-executes it" || no "re-exec" "$(cat "$D")"
until_log 'resumed band WARN' 2
[ -n "$p1" ] && [ "$(cat "$W/team2/disk-tmp-watchdog.pid")" = "$p1" ] && kill -0 "$p1" && ! grep -q 'already running' "$W/daemon.out" "$D" \
  && ok "it keeps its pid and takes over its own lock" || no "adopt" "$p1 $(cat "$W/daemon.out")"
( exec 204>>"$W/team2/disk-tmp-watchdog.lock"; flock -n 204 ) && no "the lock is held by the running daemon" "free" || ok "the lock is held by the running daemon"
grep -q "quota read now: '70'" "$D" && ok "the start line says what the quota reads" || no "start line" "$(head -2 "$D")"
sleep 2; read -r e1 _ _ e4 < "$W/team2/health/disk-tmp-episode"
[ "$(grep -c 'resumed band WARN' "$D")" -ge 2 ] && ! grep -q 'BAND ->' "$D" && [ "$e1" = "$ep0" ] && [ "$e4" = WARN ] \
  && ok "in the dead band the start and the re-exec both resume WARN from the episode, its clock kept, nothing announced again" || no "dead-band resume" "$(grep -E 'resumed|BAND' "$D"; cat "$W/team2/health/disk-tmp-episode")"
[ ! -s "$W/mover.out" ] && ok "/tmp below WARN in a held band: no mover yet" || no "early mover" "$(cat "$W/mover.out")"
echo 80 > "$W/quota"; n="$(grep -c 'tmp 80% band=WARN' "$D")"
movers 1 && until_log 'tmp 80% band=WARN' "$((n+3))" && movers 1 \
  && ok "/tmp rises past WARN while the band is held: the mover starts once, not at every poll" || no "late rise" "$(cat "$W/mover.out"; tail -3 "$D")"
kill "$dt" 2>/dev/null; wait "$dt" 2>/dev/null
for i in $(seq 50); do kill -0 "$p1" 2>/dev/null || break; sleep 0.2; done
! kill -0 "$p1" 2>/dev/null && ok "the daemon ended" || no "daemon still runs" "$p1"

echo "== 6. log rotation leaves moved scratch alone"
T="$W/repo/.team-rTEST3"; mkdir -p "$T/tmp-archive/2026-01-01/p/s" "$T/tmp-aside/tester" "$T/sub"
for f in "$T/daemon.log" "$T/sub/deep.log" "$T/tmp-archive/2026-01-01/p/s/run.log" "$T/tmp-aside/tester/run.log"; do head -c 5000 /dev/zero > "$f"; done
RTL_MAX_BYTES=1000 RTL_KEEP_BYTES=100 "$W/repo/bin/rotate-team-logs.sh" >/dev/null
[ "$(stat -c %s "$T/tmp-archive/2026-01-01/p/s/run.log")" = 5000 ] && [ "$(stat -c %s "$T/tmp-aside/tester/run.log")" = 5000 ] \
  && ok "logs under tmp-archive and tmp-aside keep their size" || no "rotated moved scratch" "$(find "$T" -name '*.log*' -printf '%p %s\n')"
[ "$(stat -c %s "$T/daemon.log")" -lt 5000 ] && [ "$(stat -c %s "$T/sub/deep.log.1")" = 100 ] && ok "control: the run's own logs over the cap are rotated, at any depth" || no "rotation control" "$(find "$T" -name '*.log*' -printf '%p %s\n')"

printf '\ndisk-tmp-watchdog-mover: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
