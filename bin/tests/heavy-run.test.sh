#!/usr/bin/env bash
# heavy-run.test.sh: bin/heavy-run.sh gives heavy runs a few team-wide slots and starts each when the host has room.
#   1-8 (HEAVY_SLOTS=1): two runs started together run one after the other; a killed holder (the command, or the
#   runner itself) frees the slot, and a runner KILL ends its command and its whole session; a wait past the bound
#   does not start the command and is reported once; a short MemAvailable holds a run in the queue until memory
#   returns; the command inherits no lock fd; TERM reaches the command's group; the exit code passes through; a
#   watcher that cannot start, or dies mid-run, ends the run (fail closed); a moved or replaced lock directory.
#   9 (two slots): the reserve and the load bound for a second run, first come first served, the visible queue, a
#   killed waiter, one long-hold report, leftover containers, the user scope only without a memory limit, arguments
#   holding $$ and ${HOME} unchanged through the scope (a stub, and the real systemd-run --user when it works here),
#   malformed config lines.
#   10: the host band gate (bin/gates/heavy-work-gate.sh), asked at admission only, its reason in the queue and in
#   --status, HEAVY_BAND_GATE=0, the real gate forced both ways by its own thresholds.
#   11: the role name in reports. 12: the run dir found without TEAM_DIR, and the config file chosen, in a copy of
#   the clone. 13: the queue file: a lone waiter leaves no line when admitted or when it gives up; a line of the run
#   that holds a slot (pid and start time) does not hold a later run back; an empty queue file means no waiters.
#   14: a waiter ended by TERM or HUP leaves the queue, also when the admission lock is busy or a second TERM comes.
#   15: exactly one end line per run in health/heavy-run.jsonl (run-end or not-started: a normal end, TERM, a KILLed
#   runner, a watcher that dies, is late or is still starting, a wait past the bound), and --solo.
# Host memory, load and bands come from files and a stub (HEAVY_RUN_MEMINFO, HEAVY_RUN_LOADAVG, HEAVY_RUN_BAND_GATE),
# reports go to a file (HEAVY_RUN_REPORT_CMD), so nothing depends on the real host. Scratch in one directory made for
# this run and removed at exit, so two runs do not disturb each other. Every signal goes to a process this test started
# (the final sweep checks each pid's environment for this run's marker). HEAVY_RUN_UNDER_TEST=<file> runs another runner.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# bin/heavy-run.sh sources bin/team-env.sh when TEAM_DIR is unset (section 12): throwaway run ids first.
. "$repo/bin/tests/lib/isolate.sh"
HR="${HEAVY_RUN_UNDER_TEST:-$repo/bin/heavy-run.sh}"
export NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
unset TMUX TMUX_PANE TEAM_ROLE INTER_SESSION_NAME DEPLOY_DIR HEAVY_RUN_SCOPE_CMD HEAVY_RUN_PROC_CGROUP HEAVY_RUN_CGROUP_ROOT
export HRTEST_MARK="hrt-$$-$RANDOM"
T="$(mktemp -d "${TMPDIR:-/tmp}/orch-test-heavy-run.XXXXXX")" || { echo "FAIL mktemp"; exit 1; }   # no space in it: $T is used unquoted in commands
mine=()
ours() { grep -qx "HRTEST_MARK=$HRTEST_MARK" <<<"$({ tr '\0' '\n' < "/proc/$1/environ"; } 2>/dev/null)"; }
_end() {
  local p; for p in "${mine[@]}"; do ours "$p" && kill -KILL "$p" 2>/dev/null; done
  rm -rf "${T:?}"
}
trap _end EXIT; trap 'exit 143' TERM; trap 'exit 130' INT
# Sections 1-8: one slot, no user scope (section 9 tests the scope with a stub).
printf 'HEAVY_SLOTS=1\nHEAVY_MIN_AVAIL_MB=6000\nHEAVY_MAX_WAIT_S=60\nHEAVY_UNCAPPED_MEMORY_MAX=off\n' > "$T/conf"
printf 'MemTotal: 16000000 kB\nMemAvailable: 9000000 kB\n' > "$T/meminfo"
printf '0.50 0.40 0.30 1/100 1\n' > "$T/loadavg"
cat > "$T/report.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$(dirname "$0")/reports"
SH
# The band gate stub: logs its arguments, refuses with the real gate's wording (its dash included) while band.refuse
# exists.
cat > "$T/band.sh" <<'SH'
#!/usr/bin/env bash
d="$(dirname "$0")"; echo "$*" >> "$d/band.calls"
[ -e "$d/band.refuse" ] || exit 0
printf 'heavy-work-gate: REFUSE %s \xe2\x80\x94 host RAM 90%% used / swap 5%% (band WARN).\n' "$2" >&2
exit 1
SH
chmod +x "$T/report.sh" "$T/band.sh"
export HEAVY_RUN_CONF="$T/conf" HEAVY_RUN_LOCK="$T/locks/heavy-run.lock" HEAVY_RUN_MEMINFO="$T/meminfo" \
       HEAVY_RUN_REPORT_CMD="$T/report.sh" HEAVY_RUN_POLL_S=0.2 TEAM_DIR="$T/team" HEAVY_RUN_LOADAVG="$T/loadavg" \
       HEAVY_RUN_HEALTH="$T/health" HEAVY_RUN_DOCKER="$T/no-docker" HEAVY_RUN_BAND_GATE="$T/band.sh"
fail=0; n=0
ck() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "ok   - $1"; else echo "FAIL - $1 (got '$2', want '$3')"; fail=1; fi; }
now() { date +%s.%N; }
job() { # job <tag> <seconds>: a command that records its start and end and its own fds
  printf 'echo start=$(date +%%s.%%N) pid=$$ > %s/%s.t; ls -l /proc/$$/fd > %s/%s.fd 2>/dev/null; sleep %s; echo end=$(date +%%s.%%N) >> %s/%s.t\n' \
    "$T" "$1" "$T" "$1" "$2" "$T" "$1" > "$T/$1.sh"
  echo "bash $T/$1.sh"
}
tget() { tr ' ' '\n' < "$T/$1.t" 2>/dev/null | sed -n "s/^$2=//p" | tail -1; }
alive() { [ -e "/proc/$1" ] && [ "$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d' ' -f1)" != Z ] && echo alive || echo gone; }
waitfor() { local i; for i in $(seq 1 100); do eval "$1" && return 0; sleep 0.1; done; return 1; }
# The last line of --status, read again for up to 5 s until it is $1: a waiting run holds a free slot for the moment it
# checks memory, load and the band gate.
last_line() { local i l; for i in $(seq 1 50); do l="$("$HR" --status | tail -1)"; [ "$l" = "$1" ] && break; sleep 0.1; done; echo "$l"; }

echo "1. two heavy runs started together run one after the other"
"$HR" --label A -- $(job a 2) 2> "$T/a.err" & ra=$!; mine+=("$ra")
sleep 0.3
"$HR" --label B -- $(job b 1) 2> "$T/b.err" & rb=$!; mine+=("$rb")
wait "$ra"; rca=$?; wait "$rb"; rcb=$?
ck "both ran, rc 0" "$rca $rcb" "0 0"
ck "B started after A ended" "$(python3 -c "print(float('$(tget b start)') >= float('$(tget a end)'))")" True
ck "B said it waited for the slot" "$(grep -c 'slot busy' "$T/b.err")" 1
ck "the slot is free afterwards" "$("$HR" --status | tail -1)" "slot: free"

echo "2. a killed holder frees the slot: the command killed"
"$HR" --label C -- $(job c 30) 2>/dev/null & rc_=$!; mine+=("$rc_")
waitfor "[ -s $T/c.t ]"; cpid=$(tget c pid)
"$HR" --label D -- $(job d 0) 2>/dev/null & rd=$!; mine+=("$rd")
sleep 0.5; ck "PRECONDITION: D waits while C holds" "$([ -s "$T/d.t" ] && echo ran || echo waiting)" waiting
kill -KILL "$cpid"; t1=$(now)
wait "$rd"; ck "D ran once C's command was killed" "$([ -s "$T/d.t" ] && echo ran || echo waiting)" ran
ck "...within 3 s" "$(python3 -c "print(float('$(tget d start)') - $t1 < 3)")" True
wait "$rc_" 2>/dev/null

echo "3. a killed holder frees the slot: the runner itself killed; its command ends too"
"$HR" --label E -- $(job e 30) 2>/dev/null & re=$!; mine+=("$re")
waitfor "[ -s $T/e.t ]"; epid=$(tget e pid); mine+=("$epid")
"$HR" --label F -- $(job f 0) 2>/dev/null & rf=$!; mine+=("$rf")
sleep 0.5
kill -KILL "$re"; wait "$re" 2>/dev/null
wait "$rf"; ck "F ran once E's runner was killed" "$([ -s "$T/f.t" ] && echo ran || echo waiting)" ran
waitfor "[ \"\$(alive $epid)\" = gone ]"; ck "E's command ended with its runner (no heavy command left without a slot)" "$(alive "$epid")" gone

echo "3b. the runner KILLed while its command has a tree: the whole tree ends before the next run gets the slot"
printf 'sleep 60 & echo $! > %s/tree-gc; trap "" TERM; sleep 60 & echo $! > %s/tree-gc2; wait\n' "$T" "$T" > "$T/tree.sh"
HEAVY_RUN_GRACE_S=1 "$HR" --label TREE -- bash "$T/tree.sh" 2>/dev/null & rt=$!; mine+=("$rt")
waitfor "[ -s $T/tree-gc2 ]"; tg=$(cat "$T/tree-gc"); tg2=$(cat "$T/tree-gc2"); mine+=("$tg" "$tg2")
"$HR" --label AFTER -- bash -c "echo \$(date +%s.%N) > $T/after.t; for p in $tg $tg2; do kill -0 \$p 2>/dev/null && echo alive >> $T/after.seen; done; true" 2>/dev/null & ra=$!; mine+=("$ra")
sleep 0.5
kill -KILL "$rt"; wait "$rt" 2>/dev/null
wait "$ra"
ck "the next run started" "$([ -s "$T/after.t" ] && echo ran || echo no)" ran
ck "when it started, no process of the killed run's tree was alive (one ignores TERM: it got KILL)" "$(cat "$T/after.seen" 2>/dev/null | wc -l)" 0
ck "the tree is gone" "$(alive "$tg") $(alive "$tg2")" "gone gone"
printf 'sleep 60 & echo $! > %s/stray\n' "$T" > "$T/stray.sh"
"$HR" --label STRAY -- bash "$T/stray.sh" 2>/dev/null; sp=$(cat "$T/stray"); mine+=("$sp")
ck "a process the command left behind in its session is ended when the run ends" "$(alive "$sp")" gone
ck "and the slot is free when the runner returns" "$("$HR" --status | tail -1)" "slot: free"

echo "4. a wait past the bound does not start the command and is reported once"
"$HR" --label G -- $(job g 30) 2>/dev/null & rg=$!; mine+=("$rg")
waitfor "[ -s $T/g.t ]"; gpid=$(tget g pid); mine+=("$gpid")
t0=$(now); "$HR" --label H --max-wait 2 -- $(job h 0) 2> "$T/h.err"; rch=$?
ck "H exits 75" "$rch" 75
ck "H's command never ran" "$([ -e "$T/h.t" ] && echo ran || echo never)" never
ck "H gave up within about the bound (2-5 s)" "$(python3 -c "d=$(now)-$t0; print(2 <= d < 5)")" True
ck "one report, naming H, the busy slot and the holder" "$(grep -c "NOT STARTED after 2s: the slot stayed busy (holder pid=$rg .*label=G).*'H'" "$T/reports")" 1
kill -TERM "$rg"; wait "$rg" 2>/dev/null

echo "5. short memory holds the run (queued, no slot held) and it starts when memory returns; past the bound it is reported"
printf 'MemTotal: 16000000 kB\nMemAvailable: 5000000 kB\n' > "$T/meminfo"
"$HR" --label I --max-wait 30 -- $(job i 0) 2>/dev/null & ri=$!; mine+=("$ri")
sleep 1; ck "PRECONDITION: I waits at 4882 MB" "$([ -e "$T/i.t" ] && echo ran || echo waiting)" waiting
ck "the waiting run holds no slot (the queue, not a held slot, keeps the order)" "$(last_line "slot: free")" "slot: free"
ck "...and is in the queue with its reason" "$("$HR" --status | grep -c "pid=$ri .*state=MemAvailable_4882_MB_at_or_below_6000_MB .*label=I$")" 1
printf 'MemTotal: 16000000 kB\nMemAvailable: 7000000 kB\n' > "$T/meminfo"
wait "$ri"; ck "I ran once MemAvailable was over 6000 MB" "$([ -e "$T/i.t" ] && echo ran || echo waiting)" ran
printf 'MemTotal: 16000000 kB\nMemAvailable: 5000000 kB\n' > "$T/meminfo"
"$HR" --label J --max-wait 1 -- $(job j 0) 2>/dev/null; rcj=$?
ck "J exits 75 without running" "$rcj $([ -e "$T/j.t" ] && echo ran || echo never)" "75 never"
ck "the report names the memory" "$(grep -c "MemAvailable 4882 MB stayed at or below 6000 MB.*'J'" "$T/reports")" 1
printf 'MemTotal: 16000000 kB\nMemAvailable: 9000000 kB\n' > "$T/meminfo"

echo "6. the command does not inherit the lock fd; TERM reaches its group; the exit code passes through"
"$HR" -- $(job k 0) 2>/dev/null
ck "no fd of the command points at the lock directory or file" "$(grep -c -- "-> $T/locks" "$T/k.fd")" 0
printf 'sleep 30 & echo $! > %s/grandchild; wait\n' "$T" > "$T/l.sh"
"$HR" --label L -- bash "$T/l.sh" 2>/dev/null & rl=$!; mine+=("$rl")
waitfor "[ -s $T/grandchild ]"; gc=$(cat "$T/grandchild"); mine+=("$gc")
kill -TERM "$rl"; wait "$rl" 2>/dev/null
waitfor "[ \"\$(alive $gc)\" = gone ]"; ck "TERM to the runner reached the command's background child" "$(alive "$gc")" gone
"$HR" -- bash -c 'exit 7' 2>/dev/null; ck "exit code passes through" "$?" 7
ck "the slot is free at the end" "$("$HR" --status | tail -1)" "slot: free"
ck "reports: exactly the two bounded waits" "$(wc -l < "$T/reports")" 2

echo "7. the slot is never free while a run's processes live"
mkdir -p "$T/shimw" "$T/shimk"
printf '#!/usr/bin/env bash\ncase "$*" in *heavy_run_watch.py*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v python3)" > "$T/shimw/python3"
printf '#!/usr/bin/env bash\nkill -KILL "$PPID"\nexec %s "$@"\n' "$(command -v setsid)" > "$T/shimk/setsid"
chmod +x "$T/shimw/python3" "$T/shimk/setsid"
: > "$T/reports"
PATH="$T/shimw:$PATH" "$HR" --label NOWATCH -- $(job nw 0) 2>/dev/null; rcnw=$?
ck "the watcher cannot start: the command does not start (exit 70)" "$rcnw $([ -e "$T/nw.t" ] && echo ran || echo never)" "70 never"
ck "...reported once, naming the watcher" "$(grep -c "slot watcher .* did not start.*'NOWATCH'" "$T/reports")" 1
ck "...and the slot is free" "$("$HR" --status | tail -1)" "slot: free"
printf 'sleep 60 & echo $! > %s/g5a; trap "" TERM; sleep 60 & echo $! > %s/g5b; wait\n' "$T" "$T" > "$T/g5.sh"
HEAVY_RUN_GRACE_S=5s "$HR" --label G5 -- bash "$T/g5.sh" 2>/dev/null & r5=$!; mine+=("$r5")
waitfor "[ -s $T/g5b ]"; g5a=$(cat "$T/g5a"); g5b=$(cat "$T/g5b"); mine+=("$g5a" "$g5b")
"$HR" --label AFTER5 -- bash -c "for p in $g5a $g5b; do kill -0 \$p 2>/dev/null && echo alive >> $T/after5.seen; done; echo ran > $T/after5.t" 2>/dev/null & ra5=$!; mine+=("$ra5")
sleep 0.5; kill -KILL "$r5"; wait "$r5" 2>/dev/null; wait "$ra5"
ck "HEAVY_RUN_GRACE_S=\"5s\": the next run started only when the killed run's tree was gone" "$(cat "$T/after5.t" 2>/dev/null) $(cat "$T/after5.seen" 2>/dev/null | wc -l)" "ran 0"
printf 'set -m\n' > "$T/jc.env"   # job control in a script without a tty (bash -m alone is refused without one)
t0=$(now); BASH_ENV="$T/jc.env" "$HR" --label JC -- bash -c 'sleep 1; exit 3' 2>/dev/null; rcjc=$?
ck "under job control (set -m): the command's exit code, after it ran" "$rcjc $(python3 -c "print($(now) - $t0 >= 1)")" "3 True"
PATH="$T/shimk:$PATH" "$HR" --label K4 -- bash -c "echo \$\$ > $T/k4.pid; exec sleep 60" 2>/dev/null & r4=$!; mine+=("$r4")
wait "$r4" 2>/dev/null
waitfor "[ -s $T/k4.pid ]"; k4=$(cat "$T/k4.pid"); mine+=("$k4")
"$HR" --label AFTER4 -- bash -c "kill -0 $k4 2>/dev/null && echo alive > $T/after4.seen; echo ran > $T/after4.t" 2>/dev/null
# a setsid shim KILLs the runner before the command's first process has run
ck "the runner KILLed before it could note the command: the command is still ended before the next run" "$(cat "$T/after4.t" 2>/dev/null) $(cat "$T/after4.seen" 2>/dev/null)" "ran "
ck "the slot is free at the very end" "$("$HR" --status | tail -1)" "slot: free"

echo "7b. the watcher dies while the command runs: the command is ended (fail closed)"
: > "$T/reports"
M7="hrt7-$$-$RANDOM"
cat > "$T/w7.sh" <<SH
trap '' TERM; sleep 15 & echo \$! > $T/g7
for p in /proc/[0-9]*; do
  grep -q 'heavy_run_watc[h]\.py' <<<"\$(tr '\0' ' ' < "\$p/cmdline" 2>/dev/null)" || continue
  grep -qx 'HRTEST_W=$M7' <<<"\$(tr '\0' '\n' < "\$p/environ" 2>/dev/null)" || continue
  kill -KILL "\${p#/proc/}"
done
wait
SH
t0=$(now); HRTEST_W="$M7" HEAVY_RUN_GRACE_S=1 "$HR" --label W7 -- bash "$T/w7.sh" 2>/dev/null; rc7=$?
el7=$(python3 -c "print(int($(now) - $t0))")
g7=$(cat "$T/g7" 2>/dev/null); [ -n "$g7" ] && mine+=("$g7")
ck "watcher KILLed mid-run: the runner ends the command and exits 70 (not after the command's 15 s)" "$rc7 $([ "$el7" -lt 10 ] && echo early || echo "late:$el7")" "70 early"
ck "...the TERM-ignoring child is gone too (KILL after the grace)" "${g7:-nopid} $(alive "${g7:-0}")" "$g7 gone"
ck "...reported once, naming the watcher" "$(grep -c "ENDED the command: the slot watcher .* died while it ran.*'W7'" "$T/reports")" 1
ck "...and the slot is free" "$("$HR" --status | tail -1)" "slot: free"

echo "7c. the grace waits for the whole session, not only the direct child"
M8="hrt8-$$-$RANDOM"
cat > "$T/w8.sh" <<SH
bash -c 'trap "sleep 1.5; echo cleaned > $T/c8; exit 0" TERM; sleep 30 & wait' &
sleep 0.3
for p in /proc/[0-9]*; do
  grep -q 'heavy_run_watc[h]\.py' <<<"\$(tr '\0' ' ' < "\$p/cmdline" 2>/dev/null)" || continue
  grep -qx 'HRTEST_W=$M8' <<<"\$(tr '\0' '\n' < "\$p/environ" 2>/dev/null)" || continue
  kill -KILL "\${p#/proc/}"
done
wait
SH
HRTEST_W="$M8" HEAVY_RUN_GRACE_S=4 "$HR" --label W8 -- bash "$T/w8.sh" 2>/dev/null; rc8=$?
ck "watcher KILLed, direct child ends at once on TERM, grandchild cleans for 1.5 s: exit 70" "$rc8" 70
ck "...the grandchild finished its cleanup inside the 4 s grace (not KILLed when the direct child ended)" "$(cat "$T/c8" 2>/dev/null)" cleaned
ck "...and the slot is free" "$("$HR" --status | tail -1)" "slot: free"

echo "8. options without a value; the holder file and the lock directory moved while held; a KILL in the memory wait"
for args in "--label" "--max-wait" "--label x --max-wait"; do
  timeout 5 "$HR" $args 2>/dev/null; ck "'heavy-run.sh $args' (no value) exits 64, does not loop" "$?" 64
done
: > "$T/reports"
L="$T/locks/heavy-run.slot1/holder"   # the holder file lives in the slot directory
for how in renamed moved-out emptied; do
  "$HR" --label HOLD8 -- $(job h8$how 2) 2>/dev/null & r8=$!; mine+=("$r8")
  waitfor "[ -s $T/h8$how.t ]"
  case $how in
    renamed) mv -- "$L" "$L.moved" ;;
    moved-out) mv -- "$L" "$T/holder.moved-out" ;;   # the same as a deletion for the slot: the name is gone
    emptied) : > "$L" ;;
  esac
  "$HR" --label NEXT8 -- $(job n8$how 0) 2>/dev/null; wait "$r8"
  ck "holder file $how while held: the next run started only after the holder ended" "$(python3 -c "print(float('$(tget n8$how start)') >= float('$(tget h8$how end)'))")" True
done
"$HR" --label HOLD8D -- $(job h8d 3) 2>/dev/null & r8=$!; mine+=("$r8")
waitfor "[ -s $T/h8d.t ]"
mv -- "$T/locks" "$T/locks.old8"; sleep 1.5   # the holder's guard ticks every 1 s
ck "lock directory replaced while held: the holder takes the new one" "$("$HR" --status | tail -1)" "slot: HELD"
"$HR" --label NEXT8D -- $(job n8d 0) 2>/dev/null; wait "$r8"
ck "...and the next run started only after the holder ended" "$(python3 -c "print(float('$(tget n8d start)') >= float('$(tget h8d end)'))")" True
ck "...no overlap reported" "$(grep -c OVERLAP "$T/reports")" 0
rm -rf "$T/locks.old8"
HEAVY_RUN_WATCH_POLL_S=3 "$HR" --label HOLD8O -- $(job h8o 4) 2>/dev/null & r8=$!; mine+=("$r8")
waitfor "[ -s $T/h8o.t ]"
mv -- "$T/locks" "$T/locks.old8o"
"$HR" --label RACE8O -- $(job n8o 5) 2>/dev/null & rn=$!; mine+=("$rn")
wait "$r8"; wait "$rn"
ck "lock directory replaced and taken by another run before the holder's guard: one OVERLAP report naming the holder" "$(grep -c "OVERLAP: .*'HOLD8O'" "$T/reports")" 1
rm -rf "$T/locks.old8o"
printf 'MemTotal: 16000000 kB\nMemAvailable: 5000000 kB\n' > "$T/meminfo"
HEAVY_RUN_POLL_S=4 "$HR" --label MEMKILL --max-wait 30 -- $(job mk 0) 2>/dev/null & rm8=$!; mine+=("$rm8")
sleep 1; ck "PRECONDITION: the run waits in the queue for memory" "$("$HR" --status | grep -c "pid=$rm8 .*state=MemAvailable")" 1
kill -KILL "$rm8"; wait "$rm8" 2>/dev/null; sleep 0.5
ck "the runner KILLed in its memory wait: the slot is free at once" "$("$HR" --status | tail -1)" "slot: free"
ck "...and its dead queue line is not listed as waiting" "$("$HR" --status | grep -c '^waiting: 0$')" 1
printf 'MemTotal: 16000000 kB\nMemAvailable: 9000000 kB\n' > "$T/meminfo"
t0=$(now); "$HR" --label AFTERKILL -- $(job ak 0) 2>/dev/null
ck "...and does not hold up the next run (started within 2 s)" "$([ -s "$T/ak.t" ] && python3 -c "print(float('$(tget ak start)') - $t0 < 2)")" True
ck "the slot is free at the end of 8" "$("$HR" --status | tail -1)" "slot: free"

echo "9. two slots: memory reserve and load bound for the second, first come first served, visible queue"
: > "$T/reports"
mkconf() { printf 'HEAVY_SLOTS=%s\nHEAVY_MIN_AVAIL_MB=6000\nHEAVY_RUN_RESERVE_MB=2500\nHEAVY_EXTRA_MAX_LOAD=2.7\nHEAVY_MAX_WAIT_S=60\nHEAVY_HOLD_WARN_S=%s\nHEAVY_UNCAPPED_MEMORY_MAX=%s\n' "$1" "$2" "$3" > "$T/conf"; }
mem() { printf 'MemTotal: 16000000 kB\nMemAvailable: %s kB\n' "$(( $1 * 1024 ))" > "$T/meminfo"; }
lo() { printf '%s 0.40 0.30 1/100 1\n' "$1" > "$T/loadavg"; }
before() { python3 -c "print(float('$(tget "$1" start)') < float('$(tget "$2" end)'))"; }   # $1 started before $2 ended
mkconf 2 0 off; mem 9000; lo 0.50
"$HR" --label A9 -- $(job a9 2) 2> "$T/a9.err" & r1=$!; mine+=("$r1")
"$HR" --label B9 -- $(job b9 2) 2> "$T/b9.err" & r2=$!; mine+=("$r2")
waitfor "[ -s $T/a9.t ] && [ -s $T/b9.t ]"
"$HR" --label C9 -- $(job c9 0) 2> "$T/c9.err" & r3=$!; mine+=("$r3")
sleep 0.6
ck "9a. the status shows both slots held" "$("$HR" --status | tail -1)" "slot: HELD"
ck "9b. a third run waits for a slot (all 2 slots busy)" "$([ -e "$T/c9.t" ] && echo ran || echo waiting) $(grep -c 'waiting, all 2 slots busy' "$T/c9.err")" "waiting 1"
wait "$r1" "$r2" "$r3"
ck "9a. two slots, MemAvailable 9000 > 6000 + 2500, load 0.5: both runs ran at once" "$(before b9 a9) $(before a9 b9)" "True True"
ck "9b. ...and the third ran once one ended" "$([ -s "$T/c9.t" ] && echo ran)" ran
mem 7000
"$HR" --label A9c -- $(job a9c 2) 2>/dev/null & r1=$!; mine+=("$r1")
waitfor "[ -s $T/a9c.t ]"
"$HR" --label B9c -- $(job b9c 0) 2> "$T/b9c.err" & r2=$!; mine+=("$r2")
sleep 0.8
ck "9c. MemAvailable 7000 MB, one slot held: the second waits for 6000 + 2500 MB" "$([ -e "$T/b9c.t" ] && echo ran || echo waiting) $(grep -c 'waiting, MemAvailable 7000 MB at or below 8500 MB' "$T/b9c.err")" "waiting 1"
ck "...status: one of two held, the waiter listed with its reason" "$(last_line "slot: free (1 of 2 held)") $("$HR" --status | grep -c "pid=$r2 .*state=MemAvailable_7000_MB_at_or_below_8500_MB")" "slot: free (1 of 2 held) 1"
wait "$r1" "$r2"
ck "...it started when the first ended (then 6000 MB is the bound)" "$(python3 -c "print(float('$(tget b9c start)') >= float('$(tget a9c end)'))")" True
mem 9000; lo 3.50
"$HR" --label A9d -- $(job a9d 4) 2>/dev/null & r1=$!; mine+=("$r1")
waitfor "[ -s $T/a9d.t ]"
"$HR" --label B9d -- $(job b9d 0) 2> "$T/b9d.err" & r2=$!; mine+=("$r2")
sleep 0.8
ck "9d. load 3.5 with one slot held: the second waits for the load bound 2.7" "$([ -e "$T/b9d.t" ] && echo ran || echo waiting) $(grep -c 'waiting, load1 3.50 above 2.7 with 1 other slot(s) held' "$T/b9d.err")" "waiting 1"
lo 1.00; wait "$r2" "$r1"
ck "...and started at load 1.0 while the first still ran" "$(before b9d a9d)" True
lo 9.00; t0=$(now)
"$HR" --label A9e -- $(job a9e 0) 2> "$T/a9e.err"
ck "9e. no slot held: a run starts at load 9.0 at once (the first never waits for CPU)" "$(python3 -c "print(float('$(tget a9e start)') - $t0 < 1.5)") $(grep -c waiting "$T/a9e.err")" "True 0"
lo 0.50; mkconf 1 0 off
"$HR" --label H9f -- $(job h9f 2) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h9f.t ]"
"$HR" --label W1 -- $(job w1 0) 2>/dev/null & w1=$!; mine+=("$w1"); sleep 0.3
"$HR" --label W2 -- $(job w2 0) 2>/dev/null & w2=$!; mine+=("$w2"); sleep 0.3
"$HR" --label W3 -- $(job w3 0) 2>/dev/null & w3=$!; mine+=("$w3"); sleep 0.6
st="$("$HR" --status)"
ck "9g. the queue is visible: three waiting, in arrival order, each with its reason" \
   "$(grep -c '^waiting: 3$' <<<"$st") $(grep -o 'label=W[123]' <<<"$st" | paste -sd, -) $(grep -c 'state=slot_busy.*label=W1$' <<<"$st") $(grep -c 'state=queued_behind_1_earlier_waiter(s) label=W2$' <<<"$st") $(grep -c 'state=queued_behind_2_earlier_waiter(s) label=W3$' <<<"$st")" "1 label=W1,label=W2,label=W3 1 1 1"
wait "$rh" "$w1" "$w2" "$w3"
ck "9f. first come, first served: W1, then W2, then W3" \
   "$(python3 -c "s=[float(x) for x in '$(tget w1 start) $(tget w2 start) $(tget w3 start)'.split()]; print(s == sorted(s))")" True
ck "...the queue is empty afterwards" "$("$HR" --status | grep -c '^waiting: 0$')" 1
"$HR" --label H9h -- $(job h9h 30) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h9h.t ]"; hpid=$(tget h9h pid); mine+=("$hpid")
"$HR" --label DEAD -- $(job dead 0) 2>/dev/null & rdead=$!; mine+=("$rdead"); sleep 0.5
"$HR" --label LATER --max-wait 30 -- $(job later 0) 2>/dev/null & rlater=$!; mine+=("$rlater"); sleep 0.5
kill -KILL "$rdead"; wait "$rdead" 2>/dev/null
kill -TERM "$rh"; wait "$rh" 2>/dev/null
wait "$rlater"
ck "9h. a waiter KILLed while first in the queue: the next waiter is not held behind its dead line" "$([ -s "$T/later.t" ] && echo ran || echo blocked) $([ -e "$T/dead.t" ] && echo ran || echo never)" "ran never"
ck "...reports so far: none" "$(wc -l < "$T/reports")" 0
mkconf 1 1 off
"$HR" --label LONG9 -- $(job long9 3) 2>/dev/null; rcl=$?
ck "9i. a run over HEAVY_HOLD_WARN_S=1: not stopped (rc 0, it ended by itself)" "$rcl $([ -n "$(tget long9 end)" ] && echo ended)" "0 ended"
ck "...exactly one LONG HOLD report naming it" "$(grep -c "LONG HOLD: 'LONG9' .*held heavy slot 1 of 1" "$T/reports") $(wc -l < "$T/reports")" "1 1"
ck "...and one long-hold line in health/heavy-run.jsonl" "$(grep -c '"event": "long-hold".*"label": "LONG9"' "$T/health/heavy-run.jsonl")" 1
mkconf 2 0 off
mkdir -p "$T/dk"; printf 'old111 oldbox img/old\n' > "$T/dk/ps"
cat > "$T/dk/docker" <<'SH'
#!/usr/bin/env bash
f="$(dirname "$0")/ps"
case "$*" in "ps -q --no-trunc") cut -d' ' -f1 "$f" ;; "ps --no-trunc --format "*) cat "$f" ;; *) exit 2 ;; esac
SH
chmod +x "$T/dk/docker"
HEAVY_RUN_DOCKER="$T/dk/docker" "$HR" --label DK9 -- bash -c "echo new222 web9 img/postgres >> $T/dk/ps" 2> "$T/dk9.err"
ck "9j. a container started during the run and still running is named on stderr (not the one from before)" \
   "$(grep -c 'containers started during this run and still running: web9 (img/postgres)\.' "$T/dk9.err") $(grep -c oldbox "$T/dk9.err")" "1 0"
ck "...and in health/heavy-run.jsonl" "$(grep -c '"event": "containers-left".*web9' "$T/health/heavy-run.jsonl")" 1
HEAVY_RUN_DOCKER="$T/dk/docker" "$HR" --label DK9b -- true 2> "$T/dk9b.err"
ck "...a run that starts none names none" "$(grep -c containers "$T/dk9b.err")" 0
mkconf 2 0 2G
mkdir -p "$T/cg/a/b"; echo max > "$T/cg/a/memory.max"; echo max > "$T/cg/a/b/memory.max"; echo "0::/a/b" > "$T/cg/self"
cat > "$T/fake-systemd-run" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> $T/scope.args
[ -e $T/scope.fail ] && exit 1
while [ "\$1" != -- ]; do shift; done; shift; exec "\$@"
SH
chmod +x "$T/fake-systemd-run"
export HEAVY_RUN_PROC_CGROUP="$T/cg/self" HEAVY_RUN_CGROUP_ROOT="$T/cg" HEAVY_RUN_SCOPE_CMD="$T/fake-systemd-run"
"$HR" --label SC9 -- bash -c 'exit 5' 2> "$T/sc9.err"; rcs=$?
ck "9k. no memory limit on the cgroup path: the run goes through the user scope (MemoryMax=2G, swap 512M, no \$ expansion), rc passes" \
   "$rcs $(grep -c -- '--user --scope --quiet --collect --expand-environment=no -p MemoryMax=2G -p MemorySwapMax=512M -- bash -c exit 5' "$T/scope.args")" "5 1"
cat > "$T/argv.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$(dirname "$0")/argv.out"
SH
chmod +x "$T/argv.sh"; : > "$T/scope.args"
"$HR" --label SC9d -- "$T/argv.sh" 'a$$b' '${HOME}' 2>/dev/null
ck "9l. arguments holding \$\$ and \${HOME} reach the command unchanged through the scope (stub systemd-run)" \
   "$(paste -sd' ' "$T/argv.out") $(grep -c -- "--expand-environment=no .* -- $T/argv.sh a\\\$\\\$b \\\${HOME}\$" "$T/scope.args")" 'a$$b ${HOME} 1'
echo 4294967296 > "$T/cg/a/memory.max"; : > "$T/scope.args"
"$HR" --label SC9b -- true 2> "$T/sc9b.err"
ck "9m. a memory limit on a parent of the cgroup path: no scope (it would leave that limit)" \
   "$(wc -l < "$T/scope.args") $(grep -c 'runs under the memory limit of its cgroup path (4294967296 bytes at /a)' "$T/sc9b.err")" "0 1"
echo max > "$T/cg/a/memory.max"; touch "$T/scope.fail"
"$HR" --label SC9c -- bash -c 'exit 6' 2> "$T/sc9c.err"; rcs=$?
ck "9n. no limit and the scope cannot start: the run still runs, says so, and is recorded" \
   "$rcs $(grep -c 'failed: runs without a limit' "$T/sc9c.err") $(grep -c '"event": "uncapped".*SC9c' "$T/health/heavy-run.jsonl")" "6 1 1"
# The real systemd-run, with the cgroup files still saying "no limit" so the scope path is taken. The command only
# prints its arguments and its own cgroup.
unset HEAVY_RUN_SCOPE_CMD
if XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" timeout 15 systemd-run --user --scope --quiet --collect true >/dev/null 2>&1; then
  cat > "$T/real.sh" <<'SH'
#!/usr/bin/env bash
p="$(sed -n 's/^0:://p' /proc/self/cgroup)"
{ printf '%s\n' "$@"; echo "$p"; cat "/sys/fs/cgroup$p/memory.max"; } > "$(dirname "$0")/real.out"
SH
  chmod +x "$T/real.sh"
  "$HR" --label REAL9 -- "$T/real.sh" 'a$$b' '${HOME}' 2> "$T/real9.err"
  ck "9o. the real systemd-run --user: run-*.scope, memory.max 2G, \$\$ and \${HOME} unchanged" \
     "$(sed -n 1,2p "$T/real.out" 2>/dev/null | paste -sd' ') $(sed -n 3p "$T/real.out" 2>/dev/null | grep -c '/run-[^/]*\.scope$') $(sed -n 4p "$T/real.out" 2>/dev/null)" 'a$$b ${HOME} 1 2147483648'
else
  echo "note - 9o not run: systemd-run --user --scope does not work here"
fi
unset HEAVY_RUN_PROC_CGROUP HEAVY_RUN_CGROUP_ROOT
printf 'HEAVY_SLOTS=abc\nHEAVY_EXTRA_MAX_LOAD=x\nHEAVY_MIN_AVAIL_MB=-1\nHEAVY_UNCAPPED_MEMORY_MAX=lots\nHEAVY_BAND_GATE=yes\n' > "$T/conf"
st="$("$HR" --status)"
ck "9p. malformed config lines keep the defaults (2 slots, 6000 MB, load 2.7, band gate on)" \
   "$(grep -c 'policy: 2 slots; a run starts when MemAvailable > 6000 MB + 2500 MB per held slot and, with a slot held, load1 <= 2.7;' <<<"$st") $(grep -cx "band gate: passes ($T/band.sh)" <<<"$st")" "1 1"
mkconf 1 0 off
ck "the slot is free at the end of 9" "$("$HR" --status | tail -1)" "slot: free"

echo "10. the host band gate: asked at admission only, its reason in the queue and in --status"
mem 9000; lo 0.50; : > "$T/reports"; : > "$T/band.calls"; touch "$T/band.refuse"
"$HR" --label BG1 --max-wait 30 -- $(job bg1 0) 2> "$T/bg1.err" & rb=$!; mine+=("$rb")
sleep 1
ck "10a. the band gate refuses: the run waits, saying why" \
   "$([ -e "$T/bg1.t" ] && echo ran || echo waiting) $(grep -c 'waiting, host band gate refuses: host RAM 90% used / swap 5% (band WARN); up to 30s' "$T/bg1.err")" "waiting 1"
st="$("$HR" --status)"
ck "10b. --status lists the waiter with the gate's reason" \
   "$(grep -c "pid=$rb .*state=host_band_gate_refuses:_host_RAM_90%_used_/_swap_5%_(band_WARN) label=BG1\$" <<<"$st")" 1
ck "10c. --status shows the gate's verdict now" "$(grep -cx "band gate: refuses: host RAM 90% used / swap 5% (band WARN) ($T/band.sh)" <<<"$st")" 1
ck "10d. the gate is called as heavy-work-gate.sh --label heavy-run" "$(sort -u "$T/band.calls")" "--label heavy-run"
ck "10e. the gate's non-ASCII dash reaches neither the queue nor the messages" \
   "$(LC_ALL=C grep -c '[^ -~]' <<<"$(cat "$T/locks/heavy-run.queue" "$T/bg1.err")")" 0
rm -f "$T/band.refuse"
wait "$rb"; ck "10f. the gate passes again: the run starts" "$([ -s "$T/bg1.t" ] && echo ran)" ran
: > "$T/band.calls"; touch "$T/band.refuse"; mem 5000
"$HR" --label BG2 --max-wait 30 -- $(job bg2 0) 2>/dev/null & rb=$!; mine+=("$rb")
sleep 1.5
ck "10g. while MemAvailable is short the band gate is not asked" "$(wc -l < "$T/band.calls")" 0
mem 9000; sleep 1
ck "10h. memory back: now the gate is asked, and its refusal holds the run" \
   "$([ "$(wc -l < "$T/band.calls")" -ge 1 ] && echo asked) $([ -e "$T/bg2.t" ] && echo ran || echo waiting)" "asked waiting"
rm -f "$T/band.refuse"; wait "$rb"
"$HR" --label HB -- $(job hb 3) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/hb.t ]"
: > "$T/band.calls"; touch "$T/band.refuse"
"$HR" --label BG3 --max-wait 30 -- $(job bg3 0) 2>/dev/null & rb=$!; mine+=("$rb")
sleep 1
ck "10i. while the slot is busy the band gate is not asked" "$(wc -l < "$T/band.calls")" 0
wait "$rh"; sleep 0.6
ck "10j. the slot free: the gate is asked and still holds the run" \
   "$([ "$(wc -l < "$T/band.calls")" -ge 1 ] && echo asked) $([ -e "$T/bg3.t" ] && echo ran || echo waiting)" "asked waiting"
rm -f "$T/band.refuse"; wait "$rb"
ck "...and it ran once the gate passed" "$([ -s "$T/bg3.t" ] && echo ran)" ran
printf 'HEAVY_SLOTS=1\nHEAVY_UNCAPPED_MEMORY_MAX=off\nHEAVY_BAND_GATE=0\n' > "$T/conf"; touch "$T/band.refuse"; : > "$T/band.calls"
"$HR" --label BG4 -- $(job bg4 0) 2>/dev/null; rcb=$?
ck "10k. HEAVY_BAND_GATE=0: a refusing gate does not hold the run and is not asked" "$rcb $([ -s "$T/bg4.t" ] && echo ran) $(wc -l < "$T/band.calls")" "0 ran 0"
ck "...--status says it is off" "$("$HR" --status | grep -cx 'band gate: off (HEAVY_BAND_GATE=0)')" 1
mkconf 1 0 off; : > "$T/reports"
"$HR" --label BG5 --max-wait 1 -- $(job bg5 0) 2>/dev/null; rcb=$?
ck "10l. the gate refusing past the bound: exit 75, not run, one report naming the gate and its reason" \
   "$rcb $([ -e "$T/bg5.t" ] && echo ran || echo never) $(grep -c "NOT STARTED after 1s: bin/gates/heavy-work-gate.sh kept refusing (host RAM 90% used / swap 5% (band WARN)) -- 'BG5'" "$T/reports") $(wc -l < "$T/reports")" "75 never 1 1"
rm -f "$T/band.refuse"
# The real gate, made deterministic through its own thresholds (bin/lib/host-ram.sh, bin/lib/disk-tmp.sh): a RAM
# WARN bound of 0 % always trips, bounds of 101 % never do. No watchdog marker is read.
(
  unset HEAVY_RUN_BAND_GATE; export HRW_MARKER="$T/no-marker" DTW_MARKER="$T/no-marker"
  HRW_WARN_PCT=0 "$HR" --label RG1 --max-wait 1 -- $(job rg1 0) 2> "$T/rg1.err"; echo "$?" > "$T/rg1.rc"
  HRW_WARN_PCT=101 HRW_FREEZE_PCT=101 HRW_SWAP_AMP_RAM_PCT=101 DTW_ROOT_WARN_PCT=101 DTW_ROOT_FREEZE_PCT=101 \
    DTW_TMP_WARN_PCT=101 DTW_TMP_FREEZE_PCT=101 "$HR" --label RG2 --max-wait 5 -- $(job rg2 0) 2> "$T/rg2.err"; echo "$?" > "$T/rg2.rc"
  "$HR" --status > "$T/rg3.out" 2>&1
)
ck "10m. the real heavy-work-gate.sh made to refuse: the run waits on it and does not start" \
   "$(cat "$T/rg1.rc") $([ -e "$T/rg1.t" ] && echo ran || echo never) $(grep -cE 'waiting, host band gate refuses: host RAM [0-9]+% used / swap [0-9]+% \(band (WARN|FREEZE)\)' "$T/rg1.err")" "75 never 1"
ck "10n. the real gate made to pass: the run starts" "$(cat "$T/rg2.rc") $([ -s "$T/rg2.t" ] && echo ran)" "0 ran"
ck "10o. by default --status asks bin/gates/heavy-work-gate.sh" "$(grep -cE "^band gate: (passes|refuses: .*) \($repo/bin/gates/heavy-work-gate\.sh\)$" "$T/rg3.out")" 1

echo "11. the role name in reports: TEAM_ROLE, else INTER_SESSION_NAME, else the tmux window name, else uid<n>"
mkconf 1 0 off; mem 5000; : > "$T/reports"
mkdir -p "$T/shimt"
printf '#!/usr/bin/env bash\n[ "$1 $2 $3 $4 $5" = "display-message -p -t %%7 #W" ] && echo win-c\n' > "$T/shimt/tmux"; chmod +x "$T/shimt/tmux"
TEAM_ROLE=role-a INTER_SESSION_NAME=bus-b "$HR" --label WHO1 --max-wait 0 -- true 2>/dev/null
INTER_SESSION_NAME=bus-b "$HR" --label WHO2 --max-wait 0 -- true 2>/dev/null
TMUX="$T/no-socket,1,0" TMUX_PANE=%7 PATH="$T/shimt:$PATH" "$HR" --label WHO3 --max-wait 0 -- true 2>/dev/null
"$HR" --label WHO4 --max-wait 0 -- true 2>/dev/null
ck "11a. role-a, bus-b, the window win-c, uid$(id -u)" \
   "$(grep -c "'WHO1' (role-a, pid" "$T/reports") $(grep -c "'WHO2' (bus-b, pid" "$T/reports") $(grep -c "'WHO3' (win-c, pid" "$T/reports") $(grep -c "'WHO4' (uid$(id -u), pid" "$T/reports")" "1 1 1 1"
mem 9000

echo "12. without TEAM_DIR (cron): the run dir is found as bin/dreamer.sh finds it (in a copy of the clone)"
C="$T/clone"; mkdir -p "$C/bin/lib"
cp "$HR" "$C/bin/heavy-run.sh"; cp "$repo/bin/team-env.sh" "$C/bin/"
cp "$repo/bin/lib/tmux-submit.sh" "$repo/bin/lib/tmux-input.sh" "$repo/bin/lib/heavy_run_watch.py" "$C/bin/lib/"
cr() { env -u TEAM_DIR -u TEAM_RUN_ID -u HEAVY_RUN_LOCK -u HEAVY_RUN_HEALTH "$@"; }
cr bash "$C/bin/heavy-run.sh" --label C12 -- $(job c12a 0) 2> "$T/c12a.err"; rcc=$?
ck "12a. no run dir at all: exit 1, says so, does not run" "$rcc $(grep -c 'cannot resolve the run dir' "$T/c12a.err") $([ -e "$T/c12a.t" ] && echo ran || echo never)" "1 1 never"
mkdir -p "$C/.team"
cr bash "$C/bin/heavy-run.sh" --label C12 -- true 2>/dev/null; rcc=$?
ck "12b. only the legacy .team/: its locks are used" "$rcc $([ -d "$C/.team/locks/heavy-run.slot1" ] && echo used)" "0 used"
mkdir -p "$C/.team-r100" "$C/.team-r200"; touch -d '1 hour ago' "$C/.team-r100"; touch "$C/.team-r200"
cr bash "$C/bin/heavy-run.sh" --label C12 -- true 2>/dev/null; rcc=$?
ck "12c. the most recently modified .team-r* dir" "$rcc $([ -d "$C/.team-r200/locks/heavy-run.slot1" ] && echo r200) $([ -d "$C/.team-r100/locks" ] && echo r100)" "0 r200 "
cr TEAM_RUN_ID=r100 bash "$C/bin/heavy-run.sh" --label C12 -- true 2>/dev/null; rcc=$?
cr TEAM_RUN_ID=r100 bash "$C/bin/heavy-run.sh" --status > "$T/c12d.out" 2>&1
ck "12d. TEAM_RUN_ID names the run: its dir" "$rcc $([ -d "$C/.team-r100/locks/heavy-run.slot1" ] && echo r100) $(tail -1 "$T/c12d.out")" "0 r100 slot: free"
cr TEAM_RUN_ID=r999 bash "$C/bin/heavy-run.sh" --label C12 -- true 2> "$T/c12e.err"; rcc=$?
ck "12e. a TEAM_RUN_ID whose dir does not exist: exit 1" "$rcc $(grep -c 'cannot resolve the run dir' "$T/c12e.err")" "1 1"
mkdir -p "$C/config" "$C/local" "$C/site"
printf 'HEAVY_SLOTS=3\n' > "$C/config/heavy-runs.conf"; printf 'HEAVY_SLOTS=4\n' > "$C/local/heavy-runs.conf"
printf 'HEAVY_SLOTS=5\n' > "$C/site/heavy-runs.conf"
slots() { env -u HEAVY_RUN_CONF -u DEPLOY_DIR TEAM_DIR="$C/.team-r100" "$@" bash "$C/bin/heavy-run.sh" --status 2>&1 | sed -n 's/^policy: \([0-9]*\) slots;.*/\1/p'; }
ck "12f. the config: local/ when readable, \$DEPLOY_DIR/, else config/, and HEAVY_RUN_CONF first (as the gate reads it)" \
   "$(slots) $(slots DEPLOY_DIR=site) $(slots DEPLOY_DIR=none) $(slots HEAVY_RUN_CONF="$C/site/heavy-runs.conf" DEPLOY_DIR=none)" "4 5 3 5"

echo "13. the queue: a lone waiter leaves no line when admitted or when it gives up; a holder's line holds nobody back"
mkconf 1 0 off; mem 9000; lo 0.50
pst() { sed 's/.*) //' "/proc/$1/stat" | cut -d' ' -f20; }   # the start time (stat field 22) of a pid
"$HR" --label H13 -- $(job h13 3) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h13.t ]"
"$HR" --label LONE13 -- $(job lone13 3) 2>/dev/null & rl=$!; mine+=("$rl")
sleep 0.4
ck "PRECONDITION: the lone waiter is the only line in the queue" \
   "$(grep -c . "$T/locks/heavy-run.queue") $(grep -c "^key=[0-9]* pid=$rl " "$T/locks/heavy-run.queue")" "1 1"
waitfor "[ -s $T/lone13.t ]"; sleep 0.3
ck "13a. the lone waiter, admitted, has no line of its own in the queue file while it holds the slot" \
   "$(grep -c "^key=[0-9]* pid=$rl " "$T/locks/heavy-run.queue")" 0
wait "$rh" "$rl"
mkconf 2 0 off
"$HR" --label A13 -- $(job a13 4) 2>/dev/null & ra=$!; mine+=("$ra")
waitfor "[ -s $T/a13.t ]"
( flock -w 5 9 && printf 'key=1 pid=%s start=%s who=test since=x state=planted label=A13\n' "$ra" "$(pst "$ra")" > "$T/locks/heavy-run.queue" ) 9>>"$T/locks/heavy-run.admit"
st="$("$HR" --status)"
ck "PRECONDITION: the planted line is live and names the slot holder" \
   "$(grep -c "^  pid=$ra .*label=A13$" <<<"$st") $(grep -c "^slot 1: holder pid=$ra start=$(pst "$ra") " <<<"$st")" "1 1"
"$HR" --label B13 --max-wait 2 -- $(job b13 0) 2> "$T/b13.err"; rcb=$?
ck "13b. a queue line of the run that holds a slot is not counted ahead: the next run takes the free slot at once" \
   "$rcb $([ -s "$T/b13.t" ] && echo ran || echo never) $(grep -c 'queued behind' "$T/b13.err")" "0 ran 0"
wait "$ra"
"$HR" --label A13e -- $(job a13e 4) 2>/dev/null & ra=$!; mine+=("$ra")
waitfor "[ -s $T/a13e.t ]"
sleep 30 & q=$!; mine+=("$q")
stq=$(pst "$q")
printf 'holder pid=%s start=%s who=test since=x since_s=1 slot=1 label=A13e\n' "$q" "$((stq + 1))" > "$T/locks/heavy-run.slot1/holder"
( flock -w 5 9 && printf 'key=1 pid=%s start=%s who=test since=x state=planted label=Q13e\n' "$q" "$stq" > "$T/locks/heavy-run.queue" ) 9>>"$T/locks/heavy-run.admit"
st="$("$HR" --status)"
ck "PRECONDITION: the planted waiter Q is live and the slot-1 holder line names its pid with another start time" \
   "$(grep -c "^  pid=$q .*label=Q13e$" <<<"$st") $(grep -c "^slot 1: holder pid=$q start=$((stq + 1)) " <<<"$st")" "1 1"
"$HR" --label C13e --max-wait 1 -- $(job c13e 0) 2> "$T/c13e.err"; rcc=$?
ck "13c. pid reuse: a holder line with the same pid but another start time does not hide a real earlier waiter" \
   "$rcc $([ -e "$T/c13e.t" ] && echo ran || echo never) $(grep -c 'heavy-run: waiting, queued behind 1 earlier waiter' "$T/c13e.err")" "75 never 1"
kill -TERM "$q"; wait "$q" 2>/dev/null; wait "$ra"
mkconf 1 0 off
"$HR" --label H13d -- $(job h13d 3) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h13d.t ]"
( flock -w 5 9 && : > "$T/locks/heavy-run.queue" ) 9>>"$T/locks/heavy-run.admit"
"$HR" --label GIVEUP13 --max-wait 1 -- $(job giveup13 0) 2>/dev/null; rcg=$?
ck "13d. a lone waiter that gives up (exit 75) leaves no line in the queue file" \
   "$rcg $(grep -c . "$T/locks/heavy-run.queue")" "75 0"
ck "13e. an empty queue file reads as no waiters" \
   "$(wc -c < "$T/locks/heavy-run.queue") $("$HR" --status | grep -c '^waiting: 0$')" "0 1"
wait "$rh"
ck "the slot is free at the end of 13" "$("$HR" --status | tail -1)" "slot: free"

echo "14. a waiter stopped by a signal leaves the queue, also when the admission lock is busy"
mkconf 1 0 off; mem 9000; lo 0.50
qlines() { grep -c " label=$1\$" "$T/locks/heavy-run.queue"; }   # the queue lines of a label
"$HR" --label H14 -- $(job h14 60) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h14.t ]"
HEAVY_RUN_POLL_S=2 "$HR" --label POLL14 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "[ \"\$(qlines POLL14)\" = 1 ]"; sleep 0.4
( flock 9; sleep 3 ) 9>>"$T/locks/heavy-run.admit" & rl=$!; sleep 0.2
kill -TERM "$rq"; sleep 0.5; kill -TERM "$rq"; wait "$rq" 2>/dev/null; rcq=$?; wait "$rl"
ck "14a. two TERMs between two attempts, another run holding the admission lock meanwhile: exit 143, no queue line" \
   "$rcq $(qlines POLL14)" "143 0"
"$HR" --label HUP14 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "[ \"\$(qlines HUP14)\" = 1 ]"; kill -HUP "$rq"; wait "$rq" 2>/dev/null; rcq=$?
ck "14b. HUP: exit 129, no queue line" "$rcq $(qlines HUP14)" "129 0"
kill -TERM "$rh"; wait "$rh" 2>/dev/null
printf '#!/usr/bin/env bash\n: > %s/asked; sleep 0.5; exit 1\n' "$T" > "$T/slowband.sh"; chmod +x "$T/slowband.sh"
HEAVY_RUN_BAND_GATE="$T/slowband.sh" "$HR" --label ADM14 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "[ \"\$(qlines ADM14)\" = 1 ]"; rm -f "$T/asked"; waitfor "[ -e $T/asked ]"
t0=$(now); kill -TERM "$rq"; wait "$rq" 2>/dev/null; rcq=$?
ck "14c. TERM during its own admission (the band gate is asked under the lock): out within 3 s, no queue line" \
   "$rcq $(python3 -c "print($(now) - $t0 < 3)") $(qlines ADM14)" "143 True 0"
ck "the slot is free at the end of 14" "$("$HR" --status | tail -1)" "slot: free"

echo "15. one end line per run in health/heavy-run.jsonl (wait, hold, reasons, rc, CPU), and --solo"
J="$T/health/heavy-run.jsonl"
jget() {   # jget <event> <label> <field>: the field of the last line with that event and label
  python3 - "$J" "$1" "$2" "$3" <<'PY'
import json, sys
v = "none"
for l in open(sys.argv[1]):
    try: d = json.loads(l)
    except ValueError: continue
    if d.get("event") == sys.argv[2] and d.get("label") == sys.argv[3]:
        v = d.get(sys.argv[4], "missing")
print(v)
PY
}
ends() { grep -cE "\"event\": \"(run-end|not-started)\".*\"label\": \"$1\"" "$J"; }   # the end lines of a label
mkconf 1 0 off; mem 9000; lo 0.50
"$HR" --label H15 -- $(job h15 2) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h15.t ]"
"$HR" --label IDLE15 -- bash -c 'sleep 2; exit 4' 2>/dev/null; rci=$?
wait "$rh"
ck "15a. the run's rc passes through, and it has one end line" "$rci $(ends IDLE15)" "4 1"
ck "15a. rc, slot, solo, wait of 1 s or more, hold 2-6 s" \
   "$(jget run-end IDLE15 rc) $(jget run-end IDLE15 slot) $(jget run-end IDLE15 solo) $(python3 -c "print($(jget run-end IDLE15 wait_s) >= 1, 2 <= $(jget run-end IDLE15 hold_s) < 6)")" "4 1 0 True True"
ck "15a. the first and the last wait reason (slot busy, naming the holder)" \
   "$(grep -c '^slot busy (holder pid=.*label=H15)' <<<"$(jget run-end IDLE15 wait_first)") $(grep -c '^slot busy' <<<"$(jget run-end IDLE15 wait_last)")" "1 1"
ck "15a. start and end are UTC times, end not before start" \
   "$(python3 -c "
import datetime as d; f=lambda x: d.datetime.strptime(x, '%Y-%m-%dT%H:%M:%SZ')
print(f('$(jget run-end IDLE15 end)') >= f('$(jget run-end IDLE15 start)'))")" True
ck "15b. an idle hold shows: sleep 2 used under 0.5 s of CPU" "$(python3 -c "print(0 <= $(jget run-end IDLE15 cpu_s) < 0.5)")" True
"$HR" --label BUSY15 -- python3 -c 'import time
t = time.process_time()
while time.process_time() - t < 1.5: pass' 2>/dev/null
ck "15b. a busy run shows: 1.5 s of CPU recorded as 1.3 s or more" "$(python3 -c "print($(jget run-end BUSY15 cpu_s) >= 1.3)")" True
ck "15b. a run that did not wait: no wait reason" "[$(jget run-end BUSY15 wait_first)] [$(jget run-end BUSY15 wait_last)]" "[] []"
"$HR" --label TERM15 -- $(job term15 30) 2>/dev/null & rt=$!; mine+=("$rt")
waitfor "[ -s $T/term15.t ]"; mine+=("$(tget term15 pid)"); kill -TERM "$rt"; wait "$rt" 2>/dev/null
ck "15c. a run stopped by TERM to the runner: one end line, with the command's rc" "$(ends TERM15) $(jget run-end TERM15 rc)" "1 143"
"$HR" --label KILL15 -- $(job kill15 30) 2>/dev/null & rk=$!; mine+=("$rk")
waitfor "[ -s $T/kill15.t ]"; mine+=("$(tget kill15 pid)"); sleep 1.2
kill -KILL "$rk"; wait "$rk" 2>/dev/null
waitfor "[ \"\$(ends KILL15)\" != 0 ]"
ck "15d. the runner KILLed: the watcher writes the line (rc runner-killed, hold 1 s or more, no cpu_s, no start_s)" \
   "$(ends KILL15) $(jget run-end KILL15 rc) $(python3 -c "print($(jget run-end KILL15 hold_s) >= 1)") [$(jget run-end KILL15 cpu_s)] $(jget run-end KILL15 start_s)" "1 runner-killed True [] missing"
ck "15d. the watcher killed mid-run (section 7b): one end line, rc 70, with the reason" \
   "$(ends W7) $(jget run-end W7 rc) $(jget run-end W7 reason)" "1 70 slot watcher died"
mkdir -p "$T/dk15"; printf '#!/usr/bin/env bash\nsleep 2\n' > "$T/dk15/docker"; chmod +x "$T/dk15/docker"
HEAVY_RUN_DOCKER="$T/dk15/docker" "$HR" --label PRE15 -- $(job pre15 0) 2> "$T/pre15.err" & rp=$!; mine+=("$rp")
waitfor "grep -q 'taken after' $T/pre15.err"; sleep 0.5; kill -TERM "$rp"; wait "$rp" 2>/dev/null; rcp=$?; sleep 0.5
ck "15e. TERM after admission, before the watcher starts: exit 143, one not-started line, the command never ran" \
   "$rcp $(ends PRE15) $(jget not-started PRE15 reason) $([ -e "$T/pre15.t" ] && echo ran || echo never)" "143 1 TERM before the command started never"
mkdir -p "$T/shims"
printf '#!/usr/bin/env bash\ncase "$*" in *heavy_run_watch.py*) : > %s/slow15; sleep 2 ;; esac\nexec %s "$@"\n' "$T" "$(command -v python3)" > "$T/shims/python3"
chmod +x "$T/shims/python3"
PATH="$T/shims:$PATH" "$HR" --label ACKT15 -- $(job ackt15 0) 2>/dev/null & rp=$!; mine+=("$rp")
waitfor "[ -e $T/slow15 ]"; sleep 0.3; kill -TERM "$rp"; wait "$rp" 2>/dev/null; rcp=$?; sleep 2.5
ck "15e. TERM while the watcher is starting: exit 143, one not-started line, the command never ran" \
   "$rcp $(ends ACKT15) $(jget not-started ACKT15 reason) $([ -e "$T/ackt15.t" ] && echo ran || echo never)" "143 1 TERM before the command started never"
PATH="$T/shims:$PATH" HEAVY_RUN_WATCH_READY_S=0.5 "$HR" --label ACK15 -- true 2>/dev/null; rca=$?; sleep 2.5
ck "15e. the watcher answers too late (exit 70): one not-started line" "$rca $(ends ACK15) $(grep -c 'did not start' <<<"$(jget not-started ACK15 reason)")" "70 1 1"
# a python3 that marks the start of a not-started record and takes 0.5 s over it, longer than one poll of the queue
mkdir -p "$T/shimr"
printf '#!/usr/bin/env bash\ncase "$*" in *" event not-started "*) : > %s/recording; sleep 0.5 ;; esac\nexec %s "$@"\n' "$T" "$(command -v python3)" > "$T/shimr/python3"
chmod +x "$T/shimr/python3"
"$HR" --label H15f -- $(job h15f 4) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h15f.t ]"
"$HR" --label NS15 --max-wait 1 -- true 2>/dev/null; rcn=$?
PATH="$T/shimr:$PATH" "$HR" --label QT15 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "grep -q ' label=QT15$' $T/locks/heavy-run.queue"; sleep 0.3; kill -TERM "$rq"; wait "$rq" 2>/dev/null; rcq=$?
wait "$rh"
ck "15f. a run that never started (exit 75): one not-started line with its wait and the reason" \
   "$rcn $(ends NS15) $(python3 -c "print($(jget not-started NS15 wait_s) >= 1)") $(grep -c '^slot busy' <<<"$(jget not-started NS15 wait_last)") $(grep -c '^the slot stayed busy' <<<"$(jget not-started NS15 reason)")" "75 1 True 1 1"
ck "15f. TERM while it waits, a slow line to write: exit 143, one not-started line, it does not go on waiting" "$rcq $(ends QT15) $(jget not-started QT15 reason)" "143 1 TERM before the command started"
mkconf 2 0 off
"$HR" --label H15g -- $(job h15g 4) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h15g.t ]"
"$HR" --solo --label SOLO15 -- $(job solo15 2) 2> "$T/solo15.err" & rs=$!; mine+=("$rs"); sleep 0.6
"$HR" --label AFTER15 -- $(job after15 0) 2>/dev/null & ra=$!; mine+=("$ra"); sleep 0.6
ck "15g. --solo with one slot held and one free: it waits for all slots" \
   "$([ -e "$T/solo15.t" ] && echo ran || echo waiting) $(grep -c 'waiting, solo: all 2 slots must be free (holder pid=.*label=H15g)' "$T/solo15.err")" "waiting 1"
ck "15g. a later run does not take the free slot ahead of the solo waiter" "$([ -e "$T/after15.t" ] && echo ran || echo waiting)" waiting
waitfor "[ -s $T/solo15.t ]"; sleep 0.3; st="$("$HR" --status)"
ck "15g. the solo run holds both slots" "$(tail -1 <<<"$st") $(grep -c '^slot [12]: holder .* solo=1 label=SOLO15' <<<"$st")" "slot: HELD 2"
wait "$rh" "$rs" "$ra"
ck "15g. it started after the holder ended, and the later run after the solo run ended" \
   "$(python3 -c "print(float('$(tget solo15 start)') >= float('$(tget h15g end)'), float('$(tget after15 start)') >= float('$(tget solo15 end)'))")" "True True"
ck "15g. the solo command holds no fd of either slot" "$([ -s "$T/solo15.fd" ] && echo listed) $(grep -c -- "-> $T/locks" "$T/solo15.fd")" "listed 0"
ck "15g. its end line says solo, slots 1+2" "$(ends SOLO15) $(jget run-end SOLO15 slot) $(jget run-end SOLO15 solo)" "1 1+2 1"
ck "15g. both slots are free afterwards" "$("$HR" --status | tail -1)" "slot: free"
"$HR" --label H15h -- $(job h15h 3) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h15h.t ]"
"$HR" --solo --label SOLO15h --max-wait 1 -- $(job solo15h 0) 2>/dev/null; rcs=$?
wait "$rh"
ck "15h. --solo is bounded by --max-wait like any run (exit 75, not started)" "$rcs $([ -e "$T/solo15h.t" ] && echo ran || echo never)" "75 never"
touch "$T/band.refuse"
"$HR" --solo --label SOLO15i -- $(job solo15i 0) 2> "$T/solo15i.err" & rs=$!; mine+=("$rs"); sleep 1
ck "15i. a solo run waits for the band gate too" \
   "$([ -e "$T/solo15i.t" ] && echo ran || echo waiting) $(grep -c 'waiting, host band gate refuses' "$T/solo15i.err")" "waiting 1"
bothfree() { [ "$("$HR" --status | grep -c '^slot [12]: free$')" = 2 ]; }   # it holds them only while it asks the gate
waitfor bothfree; ck "15i. ...holding no slot between two attempts" "$?" 0
rm -f "$T/band.refuse"; wait "$rs"
ck "15i. ...and runs once the gate passes" "$([ -s "$T/solo15i.t" ] && echo ran)" ran
"$HR" --solo --label SOLO15j -- $(job solo15j 4) 2>/dev/null & rs=$!; mine+=("$rs")
waitfor "[ -s $T/solo15j.t ]"
mv -- "$T/locks" "$T/locks.old15"; sleep 1.5   # the holder's guard ticks every 1 s
ck "15j. the lock directory replaced while a solo run holds it: the run holds both slots on the new one" \
   "$("$HR" --status | tail -1) $("$HR" --status | grep -c '^slot [12]: holder .* solo=1 label=SOLO15j')" "slot: HELD 2"
wait "$rs"; rm -rf "$T/locks.old15"
mkconf 1 0 off
"$HR" --label H15k -- $(job h15k 60) 2>/dev/null & rh=$!; mine+=("$rh")
waitfor "[ -s $T/h15k.t ]"; rm -f "$T/recording"
PATH="$T/shimr:$PATH" "$HR" --label TWO15 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "[ \"\$(qlines TWO15)\" = 1 ]"; kill -TERM "$rq"; waitfor "[ -e $T/recording ]"; kill -TERM "$rq"; wait "$rq" 2>/dev/null; rcq=$?
ck "15k. a second TERM while the line is written: exit 143, one not-started line, no queue line" "$rcq $(ends TWO15) $(qlines TWO15)" "143 1 0"
rm -f "$T/recording"
PATH="$T/shimr:$PATH" "$HR" --label BOUND15 --max-wait 1 -- true 2>/dev/null & rq=$!; mine+=("$rq")
waitfor "[ -e $T/recording ]"; kill -TERM "$rq"; wait "$rq" 2>/dev/null; rcq=$?
ck "15k. TERM while a run gives up at the bound: still exit 75, one not-started line, no queue line" "$rcq $(ends BOUND15) $(qlines BOUND15)" "75 1 0"
kill -TERM "$rh"; wait "$rh" 2>/dev/null
ck "the slot is free at the end of 15" "$("$HR" --status | tail -1)" "slot: free"

printf '\nheavy-run: %d checks, %s\n' "$n" "$([ "$fail" = 0 ] && echo 'all ok' || echo 'FAILURES above')"
exit "$fail"
