#!/usr/bin/env bash
# memory-cap-daemon-scope.test.sh: ensure_team_daemons run from a role's command (inside that role's claude-code-bash
# cap) must start each daemon in its own user scope, outside the cap and outside the role's scope, so the kernel's kill
# at the cap cannot pick it and stopping the role does not stop it. Outside a cap nothing changes. Fail-open paths
# (refused probe, refused real start, slow manager, unusable record, missing lib, unwritable stderr) start each daemon
# exactly once and never end a set -e caller. bin/lib/team-spawn.sh, bin/lib/daemon-scope.sh, daemon-scope-exec.sh.
# HERMETIC: a scratch TEAM_DIR, a fake repo whose daemons are stubs that record pid + cgroup and exit by themselves
# after STUB_LIFE seconds, a throwaway delegated scope (dsct-role-<pid>) as the "role". No tmux, no bus, no live daemon.
# Sections 2, 3, 6, 8 to 10 and 13 need a systemd user manager; without one the test says SKIP for them.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
SPAWN_LIB="${SPAWN_LIB:-$repo/bin/lib/team-spawn.sh}"
# shellcheck disable=SC1091
. "$repo/bin/lib/team-dir-guard.sh"
rm -rf /tmp/orch-test-memory-cap-daemon-scope
mkdir /tmp/orch-test-memory-cap-daemon-scope || { echo "ABORT: cannot create the scratch dir"; exit 2; }
export TEAM_DIR=/tmp/orch-test-memory-cap-daemon-scope
tdg_assert_scratch_team_dir
ROLE_UNITS=""
_end() {
  local u; for u in $ROLE_UNITS; do systemctl --user stop "$u.scope" >/dev/null 2>&1; done
  # sections 14 and 15 make read-only entries; a symlink at the path is removed, never followed
  [ -L /tmp/orch-test-memory-cap-daemon-scope ] || chmod -R u+rwX /tmp/orch-test-memory-cap-daemon-scope 2>/dev/null
  rm -rf /tmp/orch-test-memory-cap-daemon-scope
}
trap _end EXIT; trap 'exit 143' TERM; trap 'exit 130' INT
export NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
unset TMUX API_WATCHDOG_DISABLED COMPACT_WATCHDOG_DISABLED TMUX_WATCHDOG_DISABLED PERMISSION_MODE_WATCHDOG_DISABLED \
      HOST_RAM_WATCHDOG_DISABLED DISK_TMP_WATCHDOG_DISABLED OBSERVER_DISABLED CHROME_SUPERVISOR_DISABLED \
      INTAKE_POLLER_DISABLED DAEMON_CGROUP_FILE DAEMON_SYSTEMD_RUN DAEMON_START_WAIT
fail=0; ok(){ printf '  ok   %s\n' "$1"; }; bad(){ printf '  FAIL %s\n' "$1"; fail=1; }
FR="$TEAM_DIR/fake-repo"; export STUB_OUT="$TEAM_DIR/stub-out" STUB_LIFE=25
mkdir -p "$FR/bin" "$FR/scripts" "$STUB_OUT"
D="api-watchdog compaction-watchdog tmux-watchdog permission-mode-watchdog host-ram-watchdog disk-tmp-watchdog observer chrome-supervisor"
for d in $D; do
  cat > "$FR/bin/$d.sh" <<'SH'
#!/usr/bin/env bash
printf '%s %s\n' "$$" "$(sed -n 's/^0:://p' /proc/self/cgroup)" > "$STUB_OUT/$(basename "$0" .sh).cg"
printf '%s %s\n' "$$" "$(sed -n 's/^0:://p' /proc/self/cgroup)" >> "$STUB_OUT/$(basename "$0" .sh).runs"
sleep "${STUB_LIFE:-25}"
SH
  chmod +x "$FR/bin/$d.sh"
done
cat > "$FR/scripts/poller.py" <<'PY'
import os, time
cg = [l[3:].strip() for l in open("/proc/self/cgroup") if l.startswith("0::")][0]
out = os.path.join(os.environ["STUB_OUT"], "intake-poller")
open(out + ".cg", "w").write(f"{os.getpid()} {cg}\n")
open(out + ".runs", "a").write(f"{os.getpid()} {cg}\n")
time.sleep(int(os.environ.get("STUB_LIFE", "25")))
PY
export INTAKE_POLLER="$FR/scripts/poller.py"
names() { echo $D intake-poller; }
# started <file>: wait up to 10 s for a daemon's first line (a loaded host starts it late), then 0.3 s for a second start
started() { local i; for ((i = 0; i < 100; i++)); do [ -s "$1" ] && break; sleep 0.1; done; sleep 0.3; }
have_mgr=0; s="$(systemctl --user is-system-running 2>/dev/null)"; case "$s" in running|degraded) have_mgr=1 ;; esac

echo "1. every daemon start in team-spawn.sh goes through _daemon_outside_cap"
n_pre="$(grep -c 'nohup \${DAEMON_PRE\[@\]+"\${DAEMON_PRE\[@\]}"} ' "$SPAWN_LIB")"
n_call="$(grep -cE '^\s*_daemon_outside_cap [a-z-]+$' "$SPAWN_LIB")"
[ "$n_pre" = 9 ] && [ "$n_call" = 9 ] && ok "9 daemon starts, 9 calls" || bad "daemon starts with the prefix: $n_pre, calls: $n_call (want 9/9)"
n_ok="$(grep -cE '_daemon_scope_ok [a-z-]+ "\$!" && break$' "$SPAWN_LIB")"
[ "$n_ok" = 9 ] && ok "and each start is checked (_daemon_scope_ok), with the old start as the second try" || bad "starts checked by _daemon_scope_ok: $n_ok (want 9)"
n_plain="$(grep -cE '(^|[[:space:]])nohup ("|python3 )' "$SPAWN_LIB")"
[ "$n_plain" = 0 ] && ok "no daemon start without the prefix" || bad "plain nohup starts left: $n_plain"

if [ "$have_mgr" = 1 ]; then
echo "2. ensure_team_daemons from inside a role's cap (a throwaway delegated scope with a claude-code-bash child)"
cat > "$TEAM_DIR/inner.sh" <<'SH'
me="$(sed -n 's/^0:://p' /proc/self/cgroup)"
mkdir "/sys/fs/cgroup$me/claude-code-bash" && echo $$ > "/sys/fs/cgroup$me/claude-code-bash/cgroup.procs" || { echo "no cap" > "$TEAM_DIR/inner.err"; exit 1; }
sed -n 's/^0:://p' /proc/self/cgroup > "$TEAM_DIR/inner.cg"
. "$SPAWN_LIB"
repo="$FR"; session=fake; TEAM_TMUX=""; TEAM_SESSION=""
ensure_team_daemons > "$TEAM_DIR/ensure.out" 2>&1
: > "$TEAM_DIR/inner.done"
sleep 60
SH
export SPAWN_LIB FR
unit="dsct-role-$$"; ROLE_UNITS="$ROLE_UNITS $unit"
systemd-run --user --scope --quiet --collect -p Delegate=yes --unit="$unit" \
  env -u XDG_RUNTIME_DIR bash "$TEAM_DIR/inner.sh" >/dev/null 2>&1 &
for i in $(seq 1 40); do [ -f "$TEAM_DIR/inner.done" ] && break; sleep 0.5; done
for i in $(seq 1 20); do [ "$(ls "$STUB_OUT" | grep -c '\.cg$')" -ge 9 ] && break; sleep 0.5; done
grep -q "/$unit.scope/claude-code-bash$" "$TEAM_DIR/inner.cg" 2>/dev/null && ok "the caller runs in <role scope>/claude-code-bash" \
  || bad "caller cgroup: $(cat "$TEAM_DIR/inner.cg" "$TEAM_DIR/inner.err" 2>/dev/null)"
: > "$TEAM_DIR/pids"; : > "$TEAM_DIR/units"
for n in $(names); do
  read -r pid cg < "$STUB_OUT/$n.cg" 2>/dev/null || { bad "$n: did not start ($(grep -i "$n" "$TEAM_DIR/ensure.out" | head -2))"; continue; }
  case "$cg" in
    */claude-code-bash*|*/"$unit".scope*) bad "$n: started inside the role's cap: $cg" ;;
    */team-daemon-"$n"-*.scope) ok "$n: its own scope ${cg##*/}" ;;
    *) bad "$n: unexpected cgroup $cg" ;;
  esac
  said="$(grep -oE "^$n started \(pid [0-9]+" "$TEAM_DIR/ensure.out" | grep -oE '[0-9]+$')"
  [ -n "$said" ] && [ "$said" = "$pid" ] && ok "$n: the pid ensure printed (\$!) is the daemon's pid" || bad "$n: ensure said pid '$said', the daemon is $pid"
  echo "$pid" >> "$TEAM_DIR/pids"; echo "${cg##*/}" >> "$TEAM_DIR/units"
done
grep -q 'refused\|scoped start failed\|record unavailable' "$TEAM_DIR/ensure.out" && bad "a fail-open line: $(grep 'refused\|failed\|unavailable' "$TEAM_DIR/ensure.out" | head -2)" || ok "no fail-open start"

echo "3. stopping the role's scope leaves the daemons running"
systemctl --user stop "$unit.scope" >/dev/null 2>&1
for i in $(seq 1 10); do systemctl --user is-active --quiet "$unit.scope" || break; sleep 0.5; done
sleep 1
alive=0; total=0
while read -r p; do total=$((total+1)); [ -d "/proc/$p" ] && alive=$((alive+1)); done < "$TEAM_DIR/pids"
[ "$total" = 9 ] && [ "$alive" = 9 ] && ok "all 9 daemons alive after the role's scope stopped" || bad "alive after the role stopped: $alive of $total (want 9)"
else
  echo "2, 3, 6. SKIP: no systemd user manager (state '${s:-none}')"
fi

echo "4. outside a cap: nothing changes (cron, a manual shell)"
( . "$SPAWN_LIB"; printf '0::/system.slice/cron.service\n' > "$TEAM_DIR/cg.cron"
  DAEMON_CGROUP_FILE="$TEAM_DIR/cg.cron" _daemon_outside_cap api-watchdog; echo "${#DAEMON_PRE[@]}" ) > "$TEAM_DIR/c4" 2>&1
[ "$(cat "$TEAM_DIR/c4")" = 0 ] && ok "no prefix outside a cap" || bad "outside a cap: $(cat "$TEAM_DIR/c4")"

echo "5. inside a cap, the user manager refuses: the old start (fail-open), said once"
( . "$SPAWN_LIB"; printf '0::/user.slice/x/team-role-a-20260101T000000Z-1.scope/claude-code-bash\n' > "$TEAM_DIR/cg.cap"
  DAEMON_CGROUP_FILE="$TEAM_DIR/cg.cap" DAEMON_SYSTEMD_RUN=false _daemon_outside_cap observer; echo "n=${#DAEMON_PRE[@]}" ) > "$TEAM_DIR/c5" 2>&1
grep -q '^n=0$' "$TEAM_DIR/c5" && grep -q 'observer: started inside a role.s memory cap' "$TEAM_DIR/c5" && ok "no prefix, one stderr line" || bad "fail-open: $(cat "$TEAM_DIR/c5")"
grep -q 'observer started inside a role memory cap' "$TEAM_DIR/health/memory-cap/daemons.log" 2>/dev/null && ok "and one line in health/memory-cap/daemons.log" || bad "no daemons.log line"

if [ "$have_mgr" = 1 ]; then
echo "6. the stubs end by themselves; no scope of this test is left"
for i in $(seq 1 60); do left=0; while read -r p; do [ -d "/proc/$p" ] && left=$((left+1)); done < "$TEAM_DIR/pids"; [ "$left" = 0 ] && break; sleep 1; done
sleep 1
n_left="$(systemctl --user list-units --type=scope --all --no-legend 2>/dev/null | grep -cFf <(cat "$TEAM_DIR/units"; echo "$unit.scope"))"
[ "${left:-0}" = 0 ] && [ "$n_left" = 0 ] && ok "stubs gone, 0 scopes left" || bad "stubs left $left, scopes left $n_left"
fi

echo "7. the user manager accepts the probe but refuses the real start: the daemon still runs, and says so"
printf '#!/usr/bin/env bash\ncase "$*" in *-probe*) exit 0 ;; *) echo "Failed to start transient scope unit: boom" >&2; exit 1 ;; esac\n' > "$TEAM_DIR/sr-refuse"
chmod +x "$TEAM_DIR/sr-refuse"
mkdir -p "$TEAM_DIR/td7" "$TEAM_DIR/so7"
( TEAM_DIR="$TEAM_DIR/td7"; . "$SPAWN_LIB"; repo="$FR"; TEAM_TMUX=""; TEAM_SESSION=""
  STUB_OUT="$TEAM_DIR/../so7" STUB_LIFE=8 DAEMON_CGROUP_FILE="$TEAM_DIR/../cg.cap" DAEMON_SYSTEMD_RUN="$TEAM_DIR/../sr-refuse" \
    start_chrome_supervisor ) > "$TEAM_DIR/out7" 2>&1
started "$TEAM_DIR/so7/chrome-supervisor.runs"
said="$(grep -oE '^chrome-supervisor started \(pid [0-9]+' "$TEAM_DIR/out7" | grep -oE '[0-9]+$')"
pf="$(cat "$TEAM_DIR/td7/chrome-supervisor.pid" 2>/dev/null)"
read -r spid _ < "$TEAM_DIR/so7/chrome-supervisor.cg" 2>/dev/null || spid=""
[ -n "$said" ] && [ "$said" = "$pf" ] && [ "$said" = "$spid" ] && [ -d "/proc/$said" ] \
  && ok "the printed pid and the pidfile are the running daemon" \
  || bad "printed $said, pidfile $pf, daemon $spid, alive $([ -n "$said" ] && [ -d "/proc/$said" ] && echo yes || echo no): $(cat "$TEAM_DIR/out7")"
grep -q 'chrome-supervisor .*scoped start failed' "$TEAM_DIR/td7/health/memory-cap/daemons.log" 2>/dev/null && grep -q 'chrome-supervisor: .*scoped start failed' "$TEAM_DIR/out7" \
  && ok "one daemons.log line and one stderr line" || bad "no fail-open record: $(cat "$TEAM_DIR/td7/health/memory-cap/daemons.log" 2>/dev/null)"
[ "$(wc -l < "$TEAM_DIR/so7/chrome-supervisor.runs" 2>/dev/null)" = 1 ] && ok "one run" || bad "runs: $(cat "$TEAM_DIR/so7/chrome-supervisor.runs" 2>/dev/null)"

C="$TEAM_DIR/cg.cap"
if [ "$have_mgr" = 1 ]; then
echo "8. a daemon that reaches its scope and exits at once counts as started: one run, no second start"
T8="$TEAM_DIR/t8"; mkdir -p "$T8/td"
printf '#!/usr/bin/env bash\necho "$$ $(sed -n s/^0:://p /proc/self/cgroup)" >> "%s/runs"\nexit 0\n' "$T8" > "$T8/qd.sh"; chmod +x "$T8/qd.sh"
( TEAM_DIR="$T8/td"; . "$repo/bin/lib/daemon-scope.sh"
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap fastexit; echo "unit=${DAEMON_UNIT:-}"
  n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$T8/qd.sh" >/dev/null 2>&1 & p=$!; wait "$p"; _daemon_scope_ok fastexit "$p" && break; done
  echo "tries=$n" ) > "$T8/out" 2>&1
started "$T8/runs"
[ "$(wc -l < "$T8/runs" 2>/dev/null)" = 1 ] && grep -q '^tries=1$' "$T8/out" && ok "one start, one try" || bad "runs: $(cat "$T8/runs" 2>/dev/null | tr '\n' ';') $(tr '\n' ';' < "$T8/out")"
grep -qE ' .*/team-daemon-fastexit-[^/]*\.scope$' "$T8/runs" 2>/dev/null && ok "and it ran in its own scope" || bad "not in its scope: $(cat "$T8/runs" 2>/dev/null)"
grep -q 'scoped start failed' "$T8/out" "$T8/td/health/memory-cap/daemons.log" 2>/dev/null && bad "a false 'scoped start failed' line" || ok "no 'scoped start failed' line"
grep -q 'fastexit exited at once after its scoped start' "$T8/td/health/memory-cap/daemons.log" 2>/dev/null && ok "one daemons.log line: exited at once after its scoped start" || bad "no 'exited at once' line: $(cat "$T8/td/health/memory-cap/daemons.log" 2>/dev/null)"

echo "9. two overlapping starts of one name: the later start's record does not turn the earlier into a refused start"
T9="$TEAM_DIR/t9"; mkdir -p "$T9/td"
printf '#!/usr/bin/env bash\necho "quick $$" >> "%s/runs"\nexit 0\n' "$T9" > "$T9/quick.sh"
printf '#!/usr/bin/env bash\necho "slow $$" >> "%s/runs"\nsleep 4\n' "$T9" > "$T9/slow.sh"; chmod +x "$T9/quick.sh" "$T9/slow.sh"
( TEAM_DIR="$T9/td"; . "$repo/bin/lib/daemon-scope.sh"
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap ovl
  A_PRE=("${DAEMON_PRE[@]}"); A_UNIT="$DAEMON_UNIT"; A_MARK="$DAEMON_MARK"
  nohup "${DAEMON_PRE[@]}" "$T9/quick.sh" >/dev/null 2>&1 & pa=$!
  sleep 0.05
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap ovl
  nohup "${DAEMON_PRE[@]}" "$T9/slow.sh" >/dev/null 2>&1 &
  wait "$pa"; for ((i = 0; i < 100; i++)); do grep -q slow "$T9/runs" 2>/dev/null && break; sleep 0.1; done
  DAEMON_PRE=("${A_PRE[@]}"); DAEMON_UNIT="$A_UNIT"; DAEMON_MARK="$A_MARK"
  _daemon_scope_ok ovl "$pa"; echo "rc=$?" ) > "$T9/out" 2>&1
grep -q '^rc=0$' "$T9/out" && ok "the earlier start is counted as started" || bad "earlier start: $(tr '\n' ';' < "$T9/out")"
grep -q 'scoped start failed' "$T9/out" && bad "a false 'scoped start failed' line" || ok "no 'scoped start failed' line"

echo "10. the daemon gets its environment and arguments unchanged through the scoped start"
T10="$TEAM_DIR/t10"; mkdir -p "$T10/td"
( TEAM_DIR="$T10/td"; . "$repo/bin/lib/daemon-scope.sh"
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap envd
  env 'a.b=dot' 'x-y=dash' nohup "${DAEMON_PRE[@]}" /usr/bin/env > "$T10/env" 2>&1 &
  _daemon_scope_ok envd "$!"; echo "rc=$?"
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap argd
  nohup "${DAEMON_PRE[@]}" printf '[%s]\n' 'a ${HOME} b $$ c' > "$T10/arg" 2>&1 &
  _daemon_scope_ok argd "$!"; echo "rc=$?" ) > "$T10/out" 2>&1
started "$T10/env"; started "$T10/arg"
grep -qx 'a.b=dot' "$T10/env" && grep -qx 'x-y=dash' "$T10/env" && ok "a.b and x-y reach the daemon" || bad "lost: $(grep -c . "$T10/env") vars; a.b=$(grep -c '^a\.b=' "$T10/env") x-y=$(grep -c '^x-y=' "$T10/env")"
grep -qxF '[a ${HOME} b $$ c]' "$T10/arg" && ok "\${HOME} and \$\$ in an argument reach the daemon as written" || bad "argument rewritten: $(cat "$T10/arg")"
sleep 4
else
  echo "8-10. SKIP: no systemd user manager (state '${s:-none}')"
fi

echo "11. a start still alive but not in its scope after the wait counts as started, once, and is logged"
T11="$TEAM_DIR/t11"; mkdir -p "$T11/td"
printf '#!/usr/bin/env bash\ncase "$*" in *-probe*) exit 0 ;; esac\nsleep 3\n' > "$T11/sr-slow"; chmod +x "$T11/sr-slow"
( TEAM_DIR="$T11/td"; . "$repo/bin/lib/daemon-scope.sh"; export DAEMON_START_WAIT=10
  DAEMON_CGROUP_FILE="$C" DAEMON_SYSTEMD_RUN="$T11/sr-slow" _daemon_outside_cap slowd
  n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} true >/dev/null 2>&1 & _daemon_scope_ok slowd "$!" && break; done
  echo "tries=$n" ) > "$T11/out" 2>&1
grep -q '^tries=1$' "$T11/out" && ok "one try" || bad "tries: $(tr '\n' ';' < "$T11/out")"
grep -q 'slowd not in its scope after' "$T11/td/health/memory-cap/daemons.log" 2>/dev/null && ok "one daemons.log line" || bad "no daemons.log line: $(cat "$T11/td/health/memory-cap/daemons.log" 2>/dev/null)"
sleep 3

echo "12. team-spawn.sh with no daemon-scope.sh, sourced under its callers' set -euo pipefail: one stderr line, and it goes on"
T12="$TEAM_DIR/t12"; mkdir -p "$T12/lib"
for f in "$repo"/bin/lib/*.sh; do case "$f" in */daemon-scope.sh) ;; *) cp "$f" "$T12/lib/" ;; esac; done
bash -c 'set -euo pipefail; . "$1/team-spawn.sh"; _daemon_outside_cap x; for _try in 1 2; do echo "start $_try"; _daemon_scope_ok x 1 && break; done; echo survived' _ "$T12/lib" > "$T12/out" 2> "$T12/err"; rc=$?
[ "$rc" = 0 ] && grep -qx survived "$T12/out" && ok "it goes on (rc 0)" || bad "rc $rc, out: $(tr '\n' ';' < "$T12/out") err: $(tr '\n' ';' < "$T12/err")"
[ "$(grep -c '^start ' "$T12/out")" = 1 ] && ok "one start" || bad "starts: $(grep -c '^start ' "$T12/out")"
[ "$(grep -c 'daemon-scope.sh not loaded' "$T12/err")" = 1 ] && ok "one stderr line" || bad "stderr: $(tr '\n' ';' < "$T12/err")"

if [ "$have_mgr" = 1 ]; then
echo "13. the first scoped start of a name prints nothing on stderr"
T13="$TEAM_DIR/t13"; mkdir -p "$T13/td"
( TEAM_DIR="$T13/td"; . "$repo/bin/lib/daemon-scope.sh"
  DAEMON_CGROUP_FILE="$C" _daemon_outside_cap firstd
  for _try in 1 2; do nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} sleep 5 >/dev/null 2>&1 & _daemon_scope_ok firstd "$!" && break; done ) > /dev/null 2> "$T13/err"
[ ! -s "$T13/err" ] && ok "no stderr" || bad "stderr: $(tr '\n' ';' < "$T13/err")"
else
  echo "13. SKIP: no systemd user manager (state '${s:-none}')"
fi

echo "14. a record that cannot be written, or a shim that is not executable: one plain start, logged once, never a retry"
T14="$TEAM_DIR/t14"; mkdir -p "$T14/td/health/memory-cap"
printf '#!/usr/bin/env bash\necho "$$ $(sed -n s/^0:://p /proc/self/cgroup)" >> "%s/runs.$1"\nexit 0\n' "$T14" > "$T14/qd.sh"; chmod +x "$T14/qd.sh"
: > "$T14/td/health/memory-cap/ro.scoped"; chmod 444 "$T14/td/health/memory-cap/ro.scoped"
cp "$repo/bin/lib/daemon-scope-exec.sh" "$T14/noexec.sh"; chmod 644 "$T14/noexec.sh"
printf '#!/usr/bin/env bash\nwhile [ $# -gt 0 ]; do case "$1" in -*) shift ;; *) break ;; esac; done\nexec "$@"\n' > "$TEAM_DIR/sr-exec"
chmod +x "$TEAM_DIR/sr-exec"; SRX="$TEAM_DIR/sr-exec"
for c in ro noexec; do
  ( TEAM_DIR="$T14/td"; . "$repo/bin/lib/daemon-scope.sh"; [ "$c" = noexec ] && _DS_EXEC="$T14/noexec.sh"
    DAEMON_CGROUP_FILE="$C" DAEMON_SYSTEMD_RUN="$SRX" _daemon_outside_cap "$c"
    n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$T14/qd.sh" "$c" >/dev/null 2>&1 & _daemon_scope_ok "$c" "$!" && break; done
    echo "tries=$n"; echo "pre=${#DAEMON_PRE[@]}" ) > "$T14/out.$c" 2>&1
  started "$T14/runs.$c"
  [ "$(wc -l < "$T14/runs.$c" 2>/dev/null)" = 1 ] && grep -q '^tries=1$' "$T14/out.$c" && ok "$c: one start, one try" || bad "$c: runs $(tr '\n' ';' < "$T14/runs.$c" 2>/dev/null) $(tr '\n' ';' < "$T14/out.$c")"
  grep -q '^pre=0$' "$T14/out.$c" && ok "$c: the old start (no scope prefix)" || bad "$c: a scoped start without a usable record: $(tr '\n' ';' < "$T14/out.$c")"
  [ "$(grep -c "$c .*record unavailable" "$T14/td/health/memory-cap/daemons.log" 2>/dev/null)" = 1 ] && ok "$c: one daemons.log line" || bad "$c: daemons.log: $(tr '\n' ';' < "$T14/td/health/memory-cap/daemons.log" 2>/dev/null)"
  grep -q 'scoped start failed' "$T14/out.$c" && bad "$c: a 'scoped start failed' line" || ok "$c: no 'scoped start failed' line"
done

echo "15. under the callers' set -euo pipefail, a record that is not a usable regular file: one plain start, rc 0, never a hang"
T15="$TEAM_DIR/t15"; mkdir -p "$T15"
printf '#!/usr/bin/env bash\nexit 1\n' > "$T15/sr-no"
printf '#!/usr/bin/env bash\necho "$$" >> "%s/runs.$1"\nexit 0\n' "$T15" > "$T15/qd.sh"; chmod +x "$T15/sr-no" "$T15/qd.sh"
for c in ro-dir fifo devnull logdir noteamdir probe-ro; do
  td="$T15/td $c"; mc="$td/health/memory-cap"; mkdir -p "$mc"; sr="$TEAM_DIR/sr-exec"
  case "$c" in
    ro-dir)    chmod 555 "$mc" ;;
    fifo)      mkfifo "$mc/$c.scoped" ;;
    devnull)   ln -s /dev/null "$mc/$c.scoped" ;;
    logdir)    mkdir "$mc/$c.scoped" "$mc/daemons.log" ;;
    probe-ro)  sr="$T15/sr-no"; chmod 555 "$mc" ;;
  esac
  timeout 10 bash -c 'set -euo pipefail; if [ "$1" = noteamdir ]; then unset TEAM_DIR; else TEAM_DIR="$2"; fi; . "$3"
    DAEMON_CGROUP_FILE="$4" DAEMON_SYSTEMD_RUN="$5" _daemon_outside_cap "$1"
    n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$6" "$1" >/dev/null 2>&1 & _daemon_scope_ok "$1" "$!" && break; done
    echo "tries=$n"; echo survived' _ "$c" "$td" "$repo/bin/lib/daemon-scope.sh" "$C" "$sr" "$T15/qd.sh" > "$T15/out.$c" 2> "$T15/err.$c"; rc=$?
  started "$T15/runs.$c"
  [ "$rc" = 0 ] && grep -qx survived "$T15/out.$c" && grep -qx 'tries=1' "$T15/out.$c" && ok "$c: rc 0, one try" || bad "$c: rc $rc, out $(tr '\n' ';' < "$T15/out.$c") err $(tr '\n' ';' < "$T15/err.$c")"
  n15="$({ wc -l < "$T15/runs.$c"; } 2>/dev/null || echo 0)"
  [ "$n15" = 1 ] && ok "$c: one start" || bad "$c: starts $n15"
  [ "$(wc -l < "$T15/err.$c")" = 1 ] && ok "$c: one stderr line" || bad "$c: stderr $(tr '\n' ';' < "$T15/err.$c")"
  chmod 755 "$mc" 2>/dev/null
done

echo "16. stderr unwritable (2>/dev/full) on each logging path, under set -euo pipefail: the caller goes on"
T16="$TEAM_DIR/t16"; mkdir -p "$T16"
for c in ro-dir probe-ro noteamdir refused; do
  td="$T16/td $c"; mc="$td/health/memory-cap"; mkdir -p "$mc"; sr="$TEAM_DIR/sr-exec"
  case "$c" in
    ro-dir)   chmod 555 "$mc" ;;
    probe-ro) sr="$T15/sr-no"; chmod 555 "$mc" ;;
    refused)  sr="$TEAM_DIR/sr-refuse" ;;
  esac
  timeout 10 bash -c 'set -euo pipefail; if [ "$1" = noteamdir ]; then unset TEAM_DIR; else TEAM_DIR="$2"; fi; . "$3"
    DAEMON_CGROUP_FILE="$4" DAEMON_SYSTEMD_RUN="$5" _daemon_outside_cap "$1"
    n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$6" "$1" >/dev/null 2>&1 & _daemon_scope_ok "$1" "$!" && break; done
    echo "tries=$n" >&3; echo survived >&3' _ "$c" "$td" "$repo/bin/lib/daemon-scope.sh" "$C" "$sr" "$T15/qd.sh" 3> "$T16/out.$c" 2>/dev/full; rc=$?
  [ "$rc" = 0 ] && grep -qx survived "$T16/out.$c" && ok "$c: the caller goes on ($(grep tries "$T16/out.$c"))" || bad "$c: rc $rc, out $(tr '\n' ';' < "$T16/out.$c")"
  chmod 755 "$mc" 2>/dev/null
done

echo "17. a record swapped for a fifo after the check: no hang (the shim skips the append, the check skips the read)"
T17="$TEAM_DIR/t17"; td="$T17/td"; mc="$td/health/memory-cap"; mkdir -p "$mc"
timeout 15 bash -c 'set -euo pipefail; TEAM_DIR="$1"; . "$2"
  DAEMON_CGROUP_FILE="$3" DAEMON_SYSTEMD_RUN="$4" _daemon_outside_cap swap
  mv "$DAEMON_MARK" "$DAEMON_MARK.old"; mkfifo "$DAEMON_MARK"
  n=0; for _try in 1 2; do n=$_try; nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$5" swap >/dev/null 2>&1 & _daemon_scope_ok swap "$!" && break; done
  echo "tries=$n"; echo survived' _ "$td" "$repo/bin/lib/daemon-scope.sh" "$C" "$TEAM_DIR/sr-exec" "$T15/qd.sh" > "$T17/out" 2> "$T17/err"; rc=$?
timeout 2 cat "$mc/swap.scoped" > /dev/null 2>&1   # frees a shim blocked on the fifo (red), so nothing is left behind
started "$T15/runs.swap"
n17="$({ wc -l < "$T15/runs.swap"; } 2>/dev/null || echo 0)"
[ "$rc" = 0 ] && grep -qx survived "$T17/out" && ok "no hang, rc 0" || bad "rc $rc (124 = hung), out $(tr '\n' ';' < "$T17/out")"
[ "$n17" -ge 1 ] && [ "$n17" -le 2 ] && ok "the daemon ran ($n17 starts; at most one extra, the accepted check-then-use gap)" || bad "starts: $n17"

printf '\nmemory-cap-daemon-scope: %s\n' "$([ "$fail" = 0 ] && echo 'all ok' || echo 'FAILURES above')"
exit "$fail"
