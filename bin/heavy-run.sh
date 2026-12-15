#!/usr/bin/env bash
# heavy-run.sh: run a heavy command (a test suite, a headless browser, an image build) in one of a few team-wide
# slots, started only when the host has room for it. bin/hooks/gate-heavy-run.sh refuses a heavy command a role
# starts any other way.
#
# Usage:
#   bin/heavy-run.sh [--label '<what>'] [--max-wait <s>] [--solo] -- <command...>
#   bin/heavy-run.sh --status       holders, waiters (each with why it waits), the policy and the host now
# A role starts it as a background Bash call: the wait can exceed a foreground call's timeout.
# Exit: the command's own code; 75 not started within the wait bound; 70 the slot watcher failed; 64 usage;
#       1 no run dir or lock directory.
#
# A run starts when all of these hold; otherwise it waits:
#   - a slot is free. Slot <i> is a kernel flock on the directory $LDIR/heavy-run.slot<i>, so the kernel frees it when
#     the holder ends, killed included; the file `holder` in it only names the holder, so emptying it frees nothing;
#   - no live waiter queued before it (first come, first served; the queue is the file $LDIR/heavy-run.queue). A line
#     whose pid and start time match the holder line of a locked slot is a holder, not a waiter, and is not counted;
#   - MemAvailable > HEAVY_MIN_AVAIL_MB + HEAVY_RUN_RESERVE_MB for every slot already held;
#   - with a slot already held, the 1-minute load average <= HEAVY_EXTRA_MAX_LOAD (a first run never waits for CPU);
#   - with HEAVY_BAND_GATE=1, bin/gates/heavy-work-gate.sh passes (the host RAM and disk/tmp bands). It is asked only
#     when every condition above holds, so a wait for a slot, memory or load costs no call to it.
# Admission and every change to the queue happen under a short exclusive flock ($LDIR/heavy-run.admit), so two runners
# never count the same room twice. The wait is bounded (HEAVY_MAX_WAIT_S): past it the command does NOT start, the
# orchestrator gets one bus line, exit 75. A run that holds its slot past HEAVY_HOLD_WARN_S is reported once (bus
# line, health/heavy-run.jsonl) and never stopped. Containers started during the run and still running at its end are
# named on stderr and in health/heavy-run.jsonl.
# --solo (timing measurements): the run waits until every slot is free and holds them all. It queues like any run, so
# a later run does not overtake it, and it is bounded by the same wait (exit 75). While it is first in the queue,
# later runs wait even when a slot is free, for at most its --max-wait.
#
# Every run whose command started leaves one "run-end" line in health/heavy-run.jsonl: slot ("1", or "1+2" for a solo
# run), solo, start, end, wait_s, hold_s, the first and last wait reason (wait_first, wait_last), rc and cpu_s. cpu_s is
# the CPU time of the command's reaped process tree: a process that left the session or a container is not counted, and
# the runner's own checks meanwhile are (10 to 20 ms per held slot and second, measured on a loaded host). When this
# script ends without writing the line (a KILL), the watcher writes it (rc "runner-killed", no cpu_s). A run whose
# command did not start (exit 75 or 70, or a signal before the start) leaves one "not-started" line with wait_s, the
# wait reasons and a reason; a KILL while it waits leaves none, because no watcher exists yet.
# Bounds and the measurement behind them: config/heavy-runs.conf. The config is the first of $HEAVY_RUN_CONF,
# $DEPLOY_DIR/heavy-runs.conf in this clone (default local/) when readable, config/heavy-runs.conf; the gate reads
# the same one.
#
# Memory: when the caller's cgroup path has a memory limit, the command runs under it. When it has none (a session
# started without one, cron), the command runs in a transient user scope with MemoryMax=HEAVY_UNCAPPED_MEMORY_MAX and
# MemorySwapMax=512M. Never both: `systemd-run --user --scope` moves the command out of the caller's cgroup, so out of
# its limit. --expand-environment=no is required: without it systemd-run rewrites `$$` and `${NAME}` in the
# arguments of the command it runs (measured with systemd 259).
# The command runs in its own session with the lock fds closed, so a process it leaves behind cannot hold the slot by
# an inherited fd; TERM/INT/HUP to this script reach the command's whole process group. bin/lib/heavy_run_watch.py
# holds the slot until the command's whole session is gone and ends that session when this script ends, killed
# included; without the watcher nothing starts, and a watcher that dies mid-run ends the command (fail closed).
#
# Run dir: $TEAM_DIR (every role exports it). Without it (cron, a plain shell) it is found as bin/dreamer.sh finds
# it: $TEAM_RUN_ID, else the most recently modified .team-r* dir of this clone, else the legacy .team/, through
# bin/team-env.sh, which also gives bin/bus-send.py its bus port. No run dir found: exit 1.
# Reports go to the orchestrator with bin/bus-send.py (bounded; a failure is one line on stderr, never fatal). The
# role name in them: $TEAM_ROLE, else $INTER_SESSION_NAME, else the tmux window name when $TMUX is set, else uid<n>.
#
# Env (tests): HEAVY_RUN_CONF, HEAVY_RUN_LOCK (its directory is $LDIR), HEAVY_RUN_REPORT_CMD (called with the
# message instead of bin/bus-send.py), HEAVY_RUN_REPORT_TO (default orchestrator), HEAVY_RUN_MEMINFO (instead of
# /proc/meminfo), HEAVY_RUN_LOADAVG (instead of /proc/loadavg), HEAVY_RUN_BAND_GATE (instead of
# bin/gates/heavy-work-gate.sh), HEAVY_RUN_POLL_S (default 1), HEAVY_RUN_HEALTH (default $TEAM_DIR/health),
# HEAVY_RUN_PROC_CGROUP (instead of /proc/self/cgroup), HEAVY_RUN_CGROUP_ROOT (instead of /sys/fs/cgroup),
# HEAVY_RUN_SCOPE_CMD (instead of systemd-run), HEAVY_RUN_DOCKER (instead of docker), HEAVY_RUN_GRACE_S (TERM to
# KILL, default 5), HEAVY_RUN_WATCH_POLL_S (directory guard and long-hold check, default 1), HEAVY_RUN_WATCH_LOG.
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
case "${1:-}" in -h|--help) sed -n '/^set -u$/q; 2,$p' "$0"; exit 0 ;; esac
CONF="${HEAVY_RUN_CONF:-}"
if [ -z "$CONF" ]; then
  CONF="$repo/${DEPLOY_DIR:-local}/heavy-runs.conf"; [ -r "$CONF" ] || CONF="$repo/config/heavy-runs.conf"
fi
HEAVY_SLOTS=2; HEAVY_MIN_AVAIL_MB=6000; HEAVY_RUN_RESERVE_MB=2500; HEAVY_EXTRA_MAX_LOAD=2.7
HEAVY_MAX_WAIT_S=1800; HEAVY_HOLD_WARN_S=1200; HEAVY_UNCAPPED_MEMORY_MAX=2G; HEAVY_BAND_GATE=1
# Only well-formed NAME=value lines are taken; a malformed line keeps the default above.
[ -r "$CONF" ] && eval "$(grep -E '^HEAVY_(SLOTS|MIN_AVAIL_MB|RUN_RESERVE_MB|MAX_WAIT_S|HOLD_WARN_S)=[0-9]+$|^HEAVY_EXTRA_MAX_LOAD=[0-9]+(\.[0-9]+)?$|^HEAVY_UNCAPPED_MEMORY_MAX=([0-9]+[KMGT]?|off)$|^HEAVY_BAND_GATE=[01]$' "$CONF")"
[ "$HEAVY_SLOTS" -ge 1 ] 2>/dev/null || HEAVY_SLOTS=1

if [ -z "${HEAVY_RUN_LOCK:-}" ] && [ -z "${TEAM_DIR:-}" ]; then
  if [ -z "${TEAM_RUN_ID:-}" ]; then
    latest="$(ls -1dt "$repo"/.team-r*/ 2>/dev/null | head -1)"; latest="${latest%/}"
    [ -n "$latest" ] && export TEAM_RUN_ID="${latest##*/.team-}"
  fi
  # shellcheck source=bin/team-env.sh
  . "$repo/bin/team-env.sh" >/dev/null || TEAM_DIR=""
  [ -n "${TEAM_DIR:-}" ] && [ -d "$TEAM_DIR" ] ||
    { echo "heavy-run: cannot resolve the run dir (TEAM_DIR unset, no .team-<run-id>/ or .team/ in $repo); not started" >&2; exit 1; }
fi
LOCK="${HEAVY_RUN_LOCK:-$TEAM_DIR/locks/heavy-run.lock}"
LDIR="$(dirname "$LOCK")"
QUEUE="$LDIR/heavy-run.queue"
ADMIT="$LDIR/heavy-run.admit"
HEALTH="${HEAVY_RUN_HEALTH:-${TEAM_DIR:+$TEAM_DIR/health}}"; HEALTH="${HEALTH:-$LDIR}"
POLL="${HEAVY_RUN_POLL_S:-1}"
BANDGATE="${HEAVY_RUN_BAND_GATE:-$repo/bin/gates/heavy-work-gate.sh}"
fd="" afd="" wfd="" apfd=""
HS=() HF=() HD=() HI=()   # the slots this run holds: numbers, lock fds (fd is the first), directories, identities
# The waiting loop polls every HEAVY_RUN_POLL_S, so its helpers use builtins where they can (a fork costs 10-20 ms on
# a loaded host): they set a variable instead of printing into $(...).
sdir() { SD="$LDIR/heavy-run.slot$1"; }
avail_mb() {   # MEM: MemAvailable in MB, empty if unreadable
  local k v _; MEM=""
  while read -r k v _; do [ "$k" = MemAvailable: ] && { MEM=$(( v / 1024 )); break; }; done < "${HEAVY_RUN_MEMINFO:-/proc/meminfo}" 2>/dev/null
}
load1() { local _; LOAD=0; read -r LOAD _ < "${HEAVY_RUN_LOADAVG:-/proc/loadavg}" 2>/dev/null; LOAD="${LOAD:-0}"; }
c100() {   # C100: a decimal such as 2.7 or 3.50 in hundredths (270, 350); anything else counts as 0
  local x="$1" i f
  [[ "$x" =~ ^([0-9]+)(\.([0-9]*))?$ ]] || { C100=0; return; }
  i="${BASH_REMATCH[1]}"; f="${BASH_REMATCH[3]}00"; C100=$(( 10#$i * 100 + 10#${f:0:2} ))
}
pstart() {   # PST: the start time (stat field 22) of a live, non-zombie <pid>; empty otherwise
  local s; local -a f; PST=""
  { read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1
  read -r -a f <<<"${s##*) }"; [ "${f[0]}" != Z ] && PST="${f[19]}"
}
slot_free() {   # slot_free <i>: rc 0 free, 1 held, 2 cannot check
  sdir "$1"; [ -d "$SD" ] || return 0
  flock -n -E 75 "$SD" true 2>/dev/null; case $? in 0) return 0 ;; 75) return 1 ;; *) return 2 ;; esac
}
holder_of() { local h=""; sdir "$1"; { read -r h < "$SD/holder"; } 2>/dev/null; HOLDER="${h:-slot $1: holder unknown}"; }
holders_all() {   # HOLDERS: the holder lines of all slots (call only when every slot was just found held)
  local i; HOLDERS=""
  for ((i = 1; i <= HEAVY_SLOTS; i++)); do holder_of "$i"; HOLDERS="${HOLDERS:+$HOLDERS; }$HOLDER"; done
}
closefds() {   # in a child: close the slot, admission and watcher fds, so a stray child cannot hold a slot
  local v
  for v in "${HF[@]}"; do [ "$v" = "$fd" ] || exec {v}>&-; done
  for v in fd afd wfd apfd; do [ -n "${!v}" ] && eval "exec {$v}>&-"; done
  return 0
}
band_ok() {   # rc 0: the band gate passes; else BAND holds its reason (its first stderr line, printable ASCII only)
  local out rc
  out="$(closefds; timeout 20 "$BANDGATE" --label heavy-run 2>&1 >/dev/null)"; rc=$?
  BAND=""
  [ "$rc" = 0 ] && return 0
  if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then BAND="no answer within 20 s"
  else
    out="${out%%$'\n'*}"; out="${out#heavy-work-gate: }"; out="${out#REFUSE heavy-run}"
    BAND="$(LC_ALL=C tr -cd '\040-\176' <<<"$out")"; BAND="${BAND//  / }"; BAND="${BAND# }"; BAND="${BAND%.}"
  fi
  BAND="${BAND:-no reason given}"; [ "$rc" = 1 ] || BAND="$BAND (rc $rc)"
  return 1
}
# The queue: one line per waiter, "key=<ns> pid=<pid> start=<stat 22> who=<role> since=<iso> state=<why> label=<text>",
# ordered by key (arrival). A line is live while its pid runs with the recorded start time. Read freely; written only
# under the admission lock, whole, through a temporary file renamed into place, so no line is lost to another writer.
q_scan() {   # QL: the live lines in file order; QDEAD: lines dropped; QMINE: our own line is there (1) or not
  local line p st; QL=(); QDEAD=0; QMINE=""
  [ -f "$QUEUE" ] || return 0
  while IFS= read -r line; do
    if [[ "$line" =~ ^key=[0-9]+\ pid=([0-9]+)\ start=([0-9]+)\  ]]; then
      p="${BASH_REMATCH[1]}"; st="${BASH_REMATCH[2]}"
      if [ "$p" = $$ ] && [ "$st" = "$mystart" ]; then QMINE=1; QL+=("$line"); continue; fi
      pstart "$p"; [ "$PST" = "$st" ] && { QL+=("$line"); continue; }
    fi
    QDEAD=$((QDEAD + 1))
  done < "$QUEUE"
}
q_put() {   # q_put <our line or empty>: after q_scan, under the lock: write the live lines with ours replaced
  local mine="$1" line out=()
  for line in "${QL[@]}"; do [[ "$line" == *" pid=$$ start=$mystart "* ]] || out+=("$line"); done
  [ -n "$mine" ] && out+=("$mine")
  # An empty list still writes the file. With `[ -gt 0 ] && printf` the group returned 1 when ours was the only line,
  # so mv never ran: an admitted lone waiter kept its own line, and later waiters counted it as ahead.
  { [ "${#out[@]}" = 0 ] || printf '%s\n' "${out[@]}" | sort -t '=' -k2,2n; } > "$QUEUE.tmp" && mv -f -- "$QUEUE.tmp" "$QUEUE"
}
held_pids() {   # HPIDS: " <pid>:<start> " of every run that holds a slot now (its holder line, and the slot is locked)
  local i h; HPIDS=" "
  for ((i = 1; i <= HEAVY_SLOTS; i++)); do
    slot_free "$i"; [ $? = 1 ] || continue   # held only; a slot that cannot be checked names no holder
    h=""; { read -r h < "$SD/holder"; } 2>/dev/null
    # pid and start time: a killed runner's holder line can outlive it while its slot is still locked (by the
    # watcher), and a new waiter may get the same pid; only the start time tells them apart. A holder line without
    # start= (a runner of an older version) matches nothing, so its run's queue line counts as ahead.
    [[ "$h" =~ ^holder\ pid=([0-9]+)\ start=([0-9]+)\  ]] && HPIDS+="${BASH_REMATCH[1]}:${BASH_REMATCH[2]} "
  done
}

status() {
  local i s n=0 hs now=$EPOCHSECONDS
  for ((i = 1; i <= HEAVY_SLOTS; i++)); do
    slot_free "$i"; s=$?
    case $s in
      0) echo "slot $i: free" ;;
      1) n=$((n + 1)); holder_of "$i"
         [[ "$HOLDER" =~ \ since_s=([0-9]+)\  ]] && hs="${BASH_REMATCH[1]}" || hs=""
         echo "slot $i: $HOLDER${hs:+ (held $(( now - hs ))s)}" ;;
      *) sdir "$i"; echo "slot $i: CANNOT CHECK (flock on $SD)" ;;
    esac
  done
  mystart=""; q_scan
  echo "waiting: ${#QL[@]}"
  for s in "${QL[@]}"; do printf '  %s\n' "${s#key=* }"; done
  avail_mb; load1
  echo "policy: $HEAVY_SLOTS slots; a run starts when MemAvailable > $HEAVY_MIN_AVAIL_MB MB + $HEAVY_RUN_RESERVE_MB MB per held slot and, with a slot held, load1 <= $HEAVY_EXTRA_MAX_LOAD; now MemAvailable ${MEM:-?} MB, load1 $LOAD"
  if [ "$HEAVY_BAND_GATE" != 1 ]; then echo "band gate: off (HEAVY_BAND_GATE=0)"
  elif band_ok; then echo "band gate: passes ($BANDGATE)"
  else echo "band gate: refuses: $BAND ($BANDGATE)"; fi
  if [ "$n" = 0 ]; then echo "slot: free"; elif [ "$n" -ge "$HEAVY_SLOTS" ]; then echo "slot: HELD"; else echo "slot: free ($n of $HEAVY_SLOTS held)"; fi
}

label="" max_wait="$HEAVY_MAX_WAIT_S" solo=""
while [ $# -gt 0 ]; do
  case "$1" in
    --label|--max-wait) [ $# -ge 2 ] || { echo "heavy-run: $1 needs a value" >&2; exit 64; }
              if [ "$1" = --label ]; then label="$2"; else max_wait="$2"; fi; shift 2 ;;
    --solo) solo=1; shift ;;
    --status) status; exit 0 ;;
    --) shift; break ;;
    *) echo "heavy-run: unknown argument '$1' (usage: heavy-run.sh [--label x] [--max-wait s] [--solo] -- cmd...)" >&2; exit 64 ;;
  esac
done
[ $# -gt 0 ] || { echo "heavy-run: no command" >&2; exit 64; }
case "$max_wait" in ''|*[!0-9]*) echo "heavy-run: --max-wait must be seconds" >&2; exit 64 ;; esac
[ -n "$label" ] || label="$*"
label="${label//$'\n'/ }"; [ "${#label}" -gt 160 ] && label="${label:0:160}..."
who="${TEAM_ROLE:-${INTER_SESSION_NAME:-}}"
[ -z "$who" ] && [ -n "${TMUX:-}" ] && who="$(timeout 5 tmux display-message -p ${TMUX_PANE:+-t "$TMUX_PANE"} '#W' 2>/dev/null)"
who="${who//[[:space:]]/_}"; who="${who:0:40}"; who="${who:-uid$(id -u)}"
report() { send "status: heavy-run NOT STARTED after ${max_wait}s: $1 -- '$label' ($who, pid $$). Retry later; heavy-run.sh --status shows the holders and the queue."; }
send() {
  local msg="$1" rc
  if [ -n "${HEAVY_RUN_REPORT_CMD:-}" ]; then (closefds; "$HEAVY_RUN_REPORT_CMD" "$msg")
  else
    (closefds; BUS_SEND_RETRY_S=10 timeout 30 python3 "$repo/bin/bus-send.py" --name heavy-run \
       --to "${HEAVY_RUN_REPORT_TO:-orchestrator}" --text "$msg" >/dev/null 2>&1); rc=$?
    [ "$rc" = 0 ] || echo "heavy-run: the bus report failed (bus-send.py rc $rc)" >&2
  fi
  echo "heavy-run: $msg" >&2
}
record() {   # record <event> <key> <value>...: one JSON line in $HEALTH/heavy-run.jsonl (best effort)
  mkdir -p "$HEALTH" 2>/dev/null
  (closefds; python3 -c 'import json, sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' \
    ts "$(date -u +%FT%TZ)" event "$@" who "$who" pid "$$" label "$label") 2>/dev/null >> "$HEALTH/heavy-run.jsonl" || true
}

t0=$EPOCHSECONDS; t0us=${EPOCHREALTIME//[!0-9]/}; deadline_us=$(( t0us + max_wait * 1000000 ))
ident() { stat -L -c %d:%i "$1" 2>/dev/null; }
pstart $$; mystart="$PST"; mykey="${t0us}000"; since_w="$(date -u -d "@$t0" +%FT%TZ)"
c100 "$HEAVY_EXTRA_MAX_LOAD"; maxload100=$C100
# Leave the queue on any exit before admission (a KILL leaves a dead line, which the next writer drops).
queued=""
q_leave() {
  [ -n "$queued" ] || return 0
  [ -z "$afd" ] || { exec {afd}>&-; afd=""; }   # ended during its own admission: a second lock would wait for this one
  local x; exec {x}>>"$ADMIT" && flock -w 5 "$x" && { q_scan; q_put ""; }; queued=""
}
wfirst="" wlast=""   # the first and the last wait reason
not_started() {   # not_started <reason>: the line of a run that ends here without having started its command
  trap '' TERM INT HUP   # a signal sent to the whole process group must not stop the record
  record not-started wait_s "$(( EPOCHSECONDS - t0 ))" wait_first "$wfirst" wait_last "$wlast" solo "${solo:-0}" reason "$1"
}
watcher_done() { trap '' PIPE; printf 'done\n' >&"$wfd" 2>/dev/null; trap - PIPE; }   # the watcher writes no end line
trap 'q_leave' EXIT
# Until the command runs, TERM, INT and HUP are only noted, and end this script at the next stop_if_signalled, so a
# second one does not cut the cleanup short. The trap must not exit or do the work itself: bash runs it inside the
# waiting loop's `read -t`, and a command substitution in that trap, or in the EXIT trap after it, jumps back into the
# interrupted read once its timeout has passed (seen with bash 5.3: the script waits on, or crashes).
esig="" ecode=""
trap 'esig=TERM ecode=143' TERM; trap 'esig=INT ecode=130' INT; trap 'esig=HUP ecode=129' HUP
stop_if_signalled() {
  [ -n "$esig" ] || return 0
  not_started "$esig before the command started"; [ -z "$wfd" ] || watcher_done
  exit "$ecode"
}
free_slots() { local x; for x in "${HF[@]}"; do exec {x}<&-; done; HS=() HF=(); fd=""; slot=""; }
write_holder() {   # write_holder <k>: the holder line of our held slot number k (an index of HS)
  printf 'holder pid=%s start=%s who=%s since=%s since_s=%s slot=%s%s label=%s\n' "$$" "$mystart" "$who" "$since" "$since_s" \
    "${HS[$1]}" "${solo:+ solo=1}" "$label" > "${HD[$1]}/holder"
}
mkdir -p "$LDIR" || { echo "heavy-run: cannot create $LDIR" >&2; exit 1; }
exec {zfd}<> <(:)   # a pipe nobody writes: `read -t` on it is a sleep without a fork, ended early by a trapped signal
said="" slot="" MEM="" LOAD="" wstate="" BAND=""
while :; do
  why="" rwhy=""
  exec {afd}>>"$ADMIT" || { echo "heavy-run: cannot open $ADMIT" >&2; exit 1; }
  if ! flock -w 10 "$afd"; then
    why="admission lock busy"; rwhy="the admission lock ($ADMIT) stayed busy"
  else
    q_scan
    ahead=0; HPIDS=""
    for line in "${QL[@]}"; do
      [[ "$line" =~ ^key=([0-9]+)\ pid=([0-9]+)\  ]] || continue
      [ "${BASH_REMATCH[2]}" = $$ ] && continue
      k1="${BASH_REMATCH[1]}"; p1="${BASH_REMATCH[2]}"
      { [ "$k1" -lt "$mykey" ] || { [ "$k1" = "$mykey" ] && [ "$p1" -lt $$ ]; }; } || continue
      # An earlier line whose run holds a slot (same pid and start time as the holder line of a locked slot) is not a
      # waiter: defence in depth for any path that leaves a holder's own queue line. The slots are read only for a
      # line that would count, so a run with nobody ahead pays nothing.
      [[ "$line" =~ \ start=([0-9]+)\  ]] || { ahead=$((ahead + 1)); continue; }
      s1="${BASH_REMATCH[1]}"   # saved: held_pids runs its own regex and overwrites BASH_REMATCH
      [ -n "$HPIDS" ] || held_pids
      [[ "$HPIDS" == *" $p1:$s1 "* ]] || ahead=$((ahead + 1))
    done
    if [ "$ahead" -gt 0 ]; then
      why="queued behind $ahead earlier waiter(s)"; rwhy="it stayed queued behind $ahead earlier waiter(s)"
    else
      HS=() HF=()
      for ((i = 1; i <= HEAVY_SLOTS; i++)); do   # a solo run needs every slot, any other run the first free one
        sdir "$i"
        { [ -d "$SD" ] || mkdir -p "$SD"; } && exec {fd}<"$SD" || { fd=""; [ -n "$solo" ] && break; continue; }
        # The directory may have been removed or replaced since it was opened: the slot is the one at the path now.
        if flock -n "$fd" && [ "$(ident "/proc/$$/fd/$fd")" = "$(ident "$SD")" ]; then
          HS+=("$i"); HF+=("$fd"); fd=""; [ -n "$solo" ] || break
        else
          exec {fd}<&-; fd=""; [ -n "$solo" ] && break
        fi
      done
      if [ -n "$solo" ] && [ "${#HS[@]}" -lt "$HEAVY_SLOTS" ]; then
        free_slots; busy=""
        for ((j = 1; j <= HEAVY_SLOTS; j++)); do slot_free "$j" || { holder_of "$j"; busy="${busy:+$busy; }$HOLDER"; }; done
        why="solo: all $HEAVY_SLOTS slots must be free (${busy:-a slot could not be locked})"
        rwhy="the slots did not all come free for a solo run (${busy:-a slot could not be locked})"
      elif [ "${#HS[@]}" = 0 ]; then
        holders_all
        if [ "$HEAVY_SLOTS" = 1 ]; then why="slot busy ($HOLDERS)"; rwhy="the slot stayed busy ($HOLDERS)"
        else why="all $HEAVY_SLOTS slots busy ($HOLDERS)"; rwhy="all $HEAVY_SLOTS slots stayed busy ($HOLDERS)"; fi
      else
        slot="${HS[0]}"; fd="${HF[0]}"; others=0   # others: the slots other runs hold, so none for a solo run
        [ -n "$solo" ] || for ((j = 1; j <= HEAVY_SLOTS; j++)); do [ "$j" = "$slot" ] || slot_free "$j" || others=$((others + 1)); done
        need=$(( HEAVY_MIN_AVAIL_MB + others * HEAVY_RUN_RESERVE_MB ))
        avail_mb; load1; c100 "$LOAD"
        if [ -z "$MEM" ] || [ "$MEM" -le "$need" ]; then
          why="MemAvailable ${MEM:-?} MB at or below $need MB"
          rwhy="MemAvailable ${MEM:-?} MB stayed at or below $need MB ($HEAVY_MIN_AVAIL_MB MB + $HEAVY_RUN_RESERVE_MB MB for each of $others other held slot(s))"
        elif [ "$others" -gt 0 ] && [ "$C100" -gt "$maxload100" ]; then
          why="load1 $LOAD above $HEAVY_EXTRA_MAX_LOAD with $others other slot(s) held"
          rwhy="the 1-minute load $LOAD stayed above $HEAVY_EXTRA_MAX_LOAD while $others other heavy run(s) held a slot"
        elif [ "$HEAVY_BAND_GATE" = 1 ] && ! band_ok; then   # last, and only here: it forks
          why="host band gate refuses: $BAND"
          rwhy="bin/gates/heavy-work-gate.sh kept refusing ($BAND)"
        fi
        [ -n "$why" ] && free_slots
      fi
    fi
  fi
  [ -n "$why" ] && { wfirst="${wfirst:-$why}"; wlast="$why"; }
  stop_if_signalled
  if [ -z "$why" ]; then   # admitted: the slot is ours; leave the queue while the admission lock is still held
    since=$(date -u +%FT%TZ); since_s=$EPOCHSECONDS
    for k in "${!HS[@]}"; do sdir "${HS[$k]}"; HD[$k]="$SD"; HI[$k]=$(ident "/proc/$$/fd/${HF[$k]}"); write_holder "$k"; done
    printf -v slots '%s+' "${HS[@]}"; slots="${slots%+}"   # "1", or "1+2" for a solo run
    { [ -n "$QMINE" ] || [ "$QDEAD" -gt 0 ]; } && q_put ""
    queued=""
    exec {afd}>&- {zfd}<&-; afd=""
    break
  fi
  if [ "$why" != "admission lock busy" ] && { [ "$why" != "$wstate" ] || [ -z "$QMINE" ] || [ "$QDEAD" -gt 0 ]; }; then
    q_put "$(printf 'key=%s pid=%s start=%s who=%s since=%s state=%s label=%s' "$mykey" "$$" "$mystart" "$who" "$since_w" "${why// /_}" "$label")"
    queued=1; wstate="$why"
  fi
  exec {afd}>&-; afd=""
  cls="${why%% *}"
  [ "$cls" = "$said" ] || { echo "heavy-run: waiting, $why; up to ${max_wait}s" >&2; said="$cls"; }
  [ "${EPOCHREALTIME//[!0-9]/}" -lt "$deadline_us" ] || { report "$rwhy"; not_started "$rwhy"; exit 75; }
  read -r -t "$POLL" -u "$zfd" _
  stop_if_signalled
done
trap - EXIT
# guard: each held slot is a directory. If one was removed or replaced while we hold the old one, the next run would
# lock the new one beside us, so lock the new one too (or, if another run got it first, say so: two runs overlap).
overlap_said=""
guard() {
  local k nfd x
  for k in "${!HS[@]}"; do
    [ "${HI[$k]}" = "$(ident "${HD[$k]}")" ] && continue
    nfd=""
    if mkdir -p "${HD[$k]}" && exec {nfd}<"${HD[$k]}" && flock -n "$nfd" && [ "$(ident "/proc/$$/fd/$nfd")" = "$(ident "${HD[$k]}")" ]; then
      x="${HF[$k]}"; exec {x}<&-; HF[$k]="$nfd"; HI[$k]=$(ident "/proc/$$/fd/$nfd"); write_holder "$k"
      echo "heavy-run: the slot directory ${HD[$k]} was removed or replaced while held; the slot is held on the new one" >&2
      continue
    fi
    [ -n "$nfd" ] && exec {nfd}<&-
    [ -n "$overlap_said" ] || send "status: heavy-run OVERLAP: the slot directory ${HD[$k]} was removed or replaced while '$label' ($who, pid $$) held it, and another run took the new one. Two runs share one slot. Do not remove $LDIR."
    overlap_said=1
  done
  fd="${HF[0]}"
}
echo "heavy-run: slot${solo:+s} $slots of $HEAVY_SLOTS taken${solo:+ (solo)} after $(( EPOCHSECONDS - t0 ))s, MemAvailable ${MEM} MB, load1 ${LOAD}: $label" >&2

# Memory limit of this run: the one on our cgroup path when there is one, else a transient user scope.
scope=()
capped_by() {   # echo "<memory.max> <cgroup path>" of the nearest finite memory.max on our cgroup path
  local root="${HEAVY_RUN_CGROUP_ROOT:-/sys/fs/cgroup}" p m
  p="$(sed -n 's/^0:://p' "${HEAVY_RUN_PROC_CGROUP:-/proc/self/cgroup}" 2>/dev/null | head -1)"
  [ -n "$p" ] || return 1
  while :; do
    m="$(cat "$root$p/memory.max" 2>/dev/null)"
    [ -n "$m" ] && [ "$m" != max ] && { echo "$m $p"; return 0; }
    { [ -z "$p" ] || [ "$p" = / ]; } && return 1
    p="${p%/*}"
  done
}
if cap="$(capped_by)"; then
  echo "heavy-run: runs under the memory limit of its cgroup path (${cap%% *} bytes at ${cap#* })" >&2
elif [ "$HEAVY_UNCAPPED_MEMORY_MAX" = off ]; then
  echo "heavy-run: no memory limit on this cgroup path and HEAVY_UNCAPPED_MEMORY_MAX=off: runs without a limit" >&2
else
  sc="${HEAVY_RUN_SCOPE_CMD:-systemd-run}"; xdg="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  sargs=(--user --scope --quiet --collect --expand-environment=no -p "MemoryMax=$HEAVY_UNCAPPED_MEMORY_MAX" -p MemorySwapMax=512M --)
  if (closefds; XDG_RUNTIME_DIR="$xdg" timeout 15 "$sc" "${sargs[@]}" true </dev/null >/dev/null 2>&1); then
    scope=(env "XDG_RUNTIME_DIR=$xdg" "$sc" "${sargs[@]}")
    echo "heavy-run: no memory limit on this cgroup path: runs in a user scope with MemoryMax=$HEAVY_UNCAPPED_MEMORY_MAX" >&2
  else
    echo "heavy-run: no memory limit on this cgroup path and '$sc --user --scope' failed: runs without a limit" >&2
    record uncapped reason "no memory limit on the cgroup path and $sc --user --scope failed"
  fi
fi

# Containers running before the run, to name the ones it leaves behind (the watcher cannot see them: they are
# children of dockerd).
dk="${HEAVY_RUN_DOCKER:-docker}"; cbefore="" ccheck=""
if command -v "$dk" >/dev/null 2>&1; then cbefore="$(closefds; timeout 10 "$dk" ps -q --no-trunc 2>/dev/null)" && ccheck=1; fi

stop_if_signalled
# The watcher shares the slot fds and keeps them while any process of the command's session lives; when this script
# ends (KILL included: its pipe closes) it ends the session. So a slot is free only when the whole tree is gone.
# It must answer "ready" before the command starts: a watcher that did not start would leave a KILL of this script
# freeing the slot while the tree runs, so without it nothing starts (fail closed).
set +m   # no job control: the command's first process is never a group leader, so setsid never forks
exec {apfd}<> <(:)   # an anonymous pipe, read+write: the watcher's answers ("ready", "sid N")
# It also writes this run's end line when the pipe closes without "done", which this script sends once it has written
# the line itself.
endjson="$(closefds; python3 -c 'import json, sys; print(json.dumps(dict(zip(sys.argv[1::2], sys.argv[2::2]))))' \
  event run-end slot "$slots" solo "${solo:-0}" start "$since" start_s "$since_s" wait_s "$(( since_s - t0 ))" \
  wait_first "$wfirst" wait_last "$wlast" who "$who" pid "$$" label "$label" 2>/dev/null)"
exec {wfd}> >(exec python3 "$repo/bin/lib/heavy_run_watch.py" "$HEALTH/heavy-run.jsonl" "$endjson" >&"$apfd" 2>>"${HEAVY_RUN_WATCH_LOG:-/dev/null}")
wpid=$!
ack=""; read -r -t "${HEAVY_RUN_WATCH_READY_S:-10}" -u "$apfd" ack
stop_if_signalled
if [ "$ack" != ready ]; then
  msg="the slot watcher (bin/lib/heavy_run_watch.py) did not start (got '${ack}'); without it a killed run would free the slot while its processes run"
  watcher_done   # one that only starts late writes no second line
  for k in "${!HD[@]}"; do : > "${HD[$k]}/holder"; done
  max_wait=0; report "$msg"; not_started "$msg"; exit 70
fi
# The command's first process reports its own session id to the watcher before it execs the command, so a KILL of
# this script at any point after the fork still leaves the watcher knowing what to end. Own session: TERM reaches its
# group; PDEATHSIG: a KILL of this script ends the direct command at once. Neither the slot fds nor the watcher pipes
# go to the command: the first slot fd is closed by redirection, the others of a solo run by number in that first
# process ($1). With a user scope, systemd-run --scope execs the command in that same process (measured).
child_cpu() {   # CT: clock ticks of CPU of our reaped children and theirs (stat fields 16 and 17, cutime and cstime)
  local s; local -a f; CT=0
  { read -r s < "/proc/$$/stat"; } 2>/dev/null || return 0
  read -r -a f <<<"${s##*) }"; CT=$(( f[13] + f[14] ))
}
child_cpu; cpu0=$CT
setsid setpriv --pdeathsig TERM -- bash -c 'for x in $1; do [[ $x =~ ^[0-9]+$ ]] && eval "exec $x<&-"; done; shift
printf "%s\n" "$$" >&3 || exit 70; exec 3>&-; exec "$@"' heavy-run "${HF[*]:1}" \
  ${scope[@]+"${scope[@]}"} "$@" 3>&"$wfd" {fd}>&- {wfd}>&- {apfd}<&- &
child=$!
sid=""; read -r -t 10 -u "$apfd" sid   # the watcher echoes "sid N" once it has the session
sid="${sid#sid }"; case "$sid" in ''|*[!0-9]*) sid="$child" ;; esac
trap 'kill -TERM -- -"$sid" 2>/dev/null' TERM INT HUP
[ -z "$esig" ] || kill -TERM -- -"$sid" 2>/dev/null   # one that came while the command was being started
alive() { local s; { read -r s < "/proc/$1/stat"; } 2>/dev/null || return 1; s="${s##*) }"; [ "${s%% *}" != Z ]; }
warned=""
# Liveness every 0.2 s (builtins only: no fork), so the slot is free at most about 0.2 s, and the time to write the end
# line, after the command ends; the directory guard and the long-hold check every HEAVY_RUN_WATCH_POLL_S (default 1 s).
gint_us="$(awk -v s="${HEAVY_RUN_WATCH_POLL_S:-1}" 'BEGIN{v=int(s*1000000); print (v > 0 ? v : 1000000)}')"
gnext=$(( ${EPOCHREALTIME//[!0-9]/} + gint_us ))
# The watcher is what frees the slot safely if this script is KILLed: one that dies while the command runs (an OOM
# kill) leaves that unguarded, so the command is ended then (fail closed: TERM to its session, the grace, KILL).
while alive "$child"; do
  if ! alive "$wpid"; then
    kill -TERM -- -"$sid" 2>/dev/null
    g="${HEAVY_RUN_GRACE_S:-5}"; g="${g%s}"; case "$g" in ''|*[!0-9]*) g=5 ;; esac
    for _ in $(seq 1 $((g * 10))); do kill -0 -- -"$sid" 2>/dev/null || break; read -r -t 0.1 -u "$apfd" _ ; done   # the whole group, not only the direct child
    kill -KILL -- -"$sid" 2>/dev/null
    wait "$child" 2>/dev/null
    for k in "${!HD[@]}"; do : > "${HD[$k]}/holder"; done
    record run-end slot "$slots" solo "${solo:-0}" start "$since" end "$(date -u +%FT%TZ)" wait_s "$(( since_s - t0 ))" \
      hold_s "$(( EPOCHSECONDS - since_s ))" wait_first "$wfirst" wait_last "$wlast" rc 70 cpu_s "" reason "slot watcher died"
    send "status: heavy-run ENDED the command: the slot watcher (bin/lib/heavy_run_watch.py) died while it ran, so a kill of the runner would have freed the slot with the command still running -- '$label' ($who, pid $$). Run it again."
    exit 70
  fi
  read -r -t 0.2 -u "$apfd" _   # a 0.2 s sleep that a trapped signal ends early
  now_us=${EPOCHREALTIME//[!0-9]/}
  [ "$now_us" -ge "$gnext" ] || continue
  gnext=$(( now_us + gint_us ))
  guard
  if [ -z "$warned" ] && [ "$HEAVY_HOLD_WARN_S" -gt 0 ] && [ $(( EPOCHSECONDS - since_s )) -ge "$HEAVY_HOLD_WARN_S" ]; then
    warned=1; q_scan; nw=${#QL[@]}; hs=$(( EPOCHSECONDS - since_s ))
    record long-hold held_s "$hs" bound_s "$HEAVY_HOLD_WARN_S" slot "$slots" waiters "$nw"
    send "status: heavy-run LONG HOLD: '$label' ($who, pid $$) has held heavy slot${solo:+s} $slots of $HEAVY_SLOTS for ${hs}s (HEAVY_HOLD_WARN_S=${HEAVY_HOLD_WARN_S}s); $nw run(s) waiting. Not stopped; check that it is not hung."
  fi
done
wait "$child"; rc=$?
child_cpu; tck="$(getconf CLK_TCK 2>/dev/null)"; [[ "$tck" =~ ^[1-9][0-9]*$ ]] || tck=100
cs=$(( (CT - cpu0) * 100 / tck ))   # CPU in hundredths of a second
# The end line is written before "done", so a KILL of this script up to here still leaves one (the watcher's). hold_s
# ends with the command, not with the watcher's sweep of what the command left behind.
record run-end slot "$slots" solo "${solo:-0}" start "$since" end "$(date -u +%FT%TZ)" wait_s "$(( since_s - t0 ))" \
  hold_s "$(( EPOCHSECONDS - since_s ))" wait_first "$wfirst" wait_last "$wlast" rc "$rc" cpu_s "$(( cs / 100 )).$(( cs % 100 / 10 ))$(( cs % 10 ))"
watcher_done
exec {wfd}>&-; wfd=""
wait "$wpid" 2>/dev/null   # the watcher ends what the command left in its session, then the slot is free
for k in "${!HD[@]}"; do : > "${HD[$k]}/holder"; done   # emptied while still held: never erases the next holder's line
for x in "${HF[@]}"; do exec {x}<&-; done; HF=(); fd=""   # free now: the container check below holds no slot
if [ -n "$ccheck" ]; then
  cafter="$(timeout 10 "$dk" ps --no-trunc --format '{{.ID}} {{.Names}} {{.Image}}' 2>/dev/null)"; leftc=""
  while read -r cid cname cimg; do
    [ -n "$cid" ] || continue
    grep -qxF -- "$cid" <<<"$cbefore" && continue
    leftc="${leftc:+$leftc, }${cname:-$cid} (${cimg:-?})"
  done <<<"$cafter"
  if [ -n "$leftc" ]; then
    co=""; for ((j = 1; j <= HEAVY_SLOTS; j++)); do [[ "+$slots+" == *"+$j+"* ]] || slot_free "$j" || { holder_of "$j"; co="${co:+$co; }$HOLDER"; }; done
    echo "heavy-run: containers started during this run and still running: $leftc. Remove the ones that are yours by name (docker rm -f -v <name>).${co:+ Another heavy run held a slot meanwhile and may own one: $co}" >&2
    record containers-left containers "$leftc" rc "$rc"
  fi
fi
exit "$rc"
