# team-spawn.sh: the single-role spawn path, sourced (not executed) by
# launch-team.sh (initial team) and add-role.sh (B9 mid-run grow), so a role is
# brought up identically however the team grows. start-orchestrator.sh and
# communicator.sh source it for model_for, record_role_model and the daemon set.
#
# Requires team-env.sh already sourced (TEAM_DIR, TEAM_SESSION, INTER_SESSION_PORT,
# the tmux() wrapper). The caller MUST set these globals before calling start_one:
#   repo         absolute path of this clone ($ORCH_HOME)
#   workdir_abs  resolved working tree the role operates on
#   goal_abs     resolved absolute path of the goal file
#   session      tmux session name (== TEAM_SESSION)
#   flags        claude flags string (e.g. --dangerously-skip-permissions)
# Optional, propagated into the spawned session if set in the caller's env:
#   INTER_SESSION_PORT, INTER_SESSION_IDLE_MINUTES, TEAM_RUN_ID

if ! declare -F proc_pid_is_run_daemon proc_pid_is_run_claude >/dev/null 2>&1; then
  # shellcheck source=bin/lib/pid-identity.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pid-identity.sh"
fi
# roster.sh: role_is_live, start_one's no-double-spawn guard. Function definitions only.
if ! declare -F role_is_live >/dev/null 2>&1; then
  # shellcheck source=bin/lib/roster.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/roster.sh"
fi
# role-launch.sh: TEAM_ROLE, the per-role .env and .args files, the role core in the system prompt and the per-role
# MCP set. Function definitions only.
if ! declare -F role_launch_prepare >/dev/null 2>&1; then
  # shellcheck source=bin/lib/role-launch.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/role-launch.sh"
fi
# daemon-scope.sh: _daemon_outside_cap and _daemon_scope_ok, so a daemon started from a role's command leaves that
# role's memory cap. The callers run set -e: a missing lib must reach the fallback, which starts each daemon once, the
# old way.
# shellcheck source=bin/lib/daemon-scope.sh
_ds_lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/daemon-scope.sh"
. "$_ds_lib" 2>/dev/null || true
declare -F _daemon_scope_ok >/dev/null || {
  echo "team-spawn.sh: $_ds_lib: daemon-scope.sh not loaded: daemons start the old way" >&2 2>/dev/null || true
  _daemon_outside_cap() { DAEMON_PRE=(); }; _daemon_scope_ok() { return 0; }; }

# Resolve a goal argument to an absolute path the spawned session can read: try
# it as given (cwd-relative or absolute), then under $repo. Echoes the abs path,
# or returns 1 if not found.
resolve_goal() {
  local g="$1"
  if [ -f "$g" ]; then readlink -f "$g"
  elif [ -f "$repo/$g" ]; then readlink -f "$repo/$g"
  else return 1; fi
}

# Model per role: a tiered policy keyed on judgment density. Cost per token
# spans ~10x across tiers (haiku < sonnet < opus < fable, with fable ~2x opus),
# while an IDLE role costs nothing: the expensive state is a large context
# re-read on every turn. So the top tier is reserved for roles whose judgment
# quality bounds the whole run, and mechanical roles ride cheap models with no
# quality loss. Token-economy rationale and tuning guide: docs/model-policy.md.
#
# Tiers (matched on the full role name, digit suffixes included):
#   top   judgment-dense, mistake-expensive: orchestration, operator liaison,
#         adversarial verification (review/test/fact-check), requirements,
#         architecture. Default: fable.
#   mid   produces the work product: code, prose, research, legal analysis,
#         integration, design. Default: opus. Also the fallback for any role
#         not matched below (a novel role is assumed to do real work).
#   cheap mechanical, rule-following, or relay work: sonnet; pure read-only
#         display/polling: haiku.
#
# Overrides, highest precedence first:
#   TEAM_MODEL_<ROLE>    per-role; role name upcased with '-' -> '_'
#                        (e.g. TEAM_MODEL_REVIEWER2=opus)
#   TEAM_MODEL_TOP       model for the top tier (default fable)
#   TEAM_MODEL_DEFAULT   model for the mid tier / unmatched roles (default opus)
# Values are claude --model aliases (fable/opus/sonnet/haiku) or full model ids.
# An empty value counts as unset: it falls through to the tier default, so model_for
# never prints an empty model and every launch passes --model.
model_for() {
  local role="$1" var
  var="TEAM_MODEL_$(printf '%s' "$role" | tr 'a-z-' 'A-Z_')"
  if [ -n "${!var:-}" ]; then printf '%s\n' "${!var}"; return 0; fi
  case "$role" in
    orchestrator|communicator*|user-communicator*) echo "${TEAM_MODEL_TOP:-fable}" ;;
    reviewer*|peer-reviewer*|tester*|fact-checker*|architect*|analyst*)
      echo "${TEAM_MODEL_TOP:-fable}" ;;
    devops*|copy-editor*|paralegal*|doc-integrator*) echo "sonnet" ;;
    relay*|poller*) echo "haiku" ;;
    *) echo "${TEAM_MODEL_DEFAULT:-opus}" ;;
  esac
}

# Record the model a role was launched on, so the observer and the compaction
# watchdog read ground truth from disk instead of parsing live process args.
record_role_model() {
  local role="$1" model="$2"
  mkdir -p "$TEAM_DIR/models"
  printf '%s\n' "${model:-default}" > "$TEAM_DIR/models/$role"
}

# Any role can be specified on the fly. If a role has no roles/<base>.md, create
# one from roles/_TEMPLATE.md so a novel role never dead-ends the launch. The
# orchestrator is expected to author a tailored role file first for quality; this
# is the safety net.
ensure_role_file() {
  local base="$1" f="$repo/roles/$1.md" tpl="$repo/roles/_TEMPLATE.md"
  [ -f "$f" ] && return 0
  if [ -f "$tpl" ]; then
    sed "s/{{ROLE}}/$base/g" "$tpl" > "$f"
    echo "auto-created roles/$base.md from _TEMPLATE.md (generic role; refine as needed)" >&2
  else
    printf '# Role: %s\n\nYou are the "%s" on an orchestrated Claude Code team. Bring the expertise of a\nprofessional %s to the assigned unit. Read the goal and your task brief first,\ncoordinate over /is (done:/question:/blocked:/answer:; progress goes to\n$ORCH_HOME/bin/status-line.sh, not the bus), stay in your lane, keep\nchanges in scope, and report done: with evidence. Run\n$ORCH_HOME/bin/check-scope.sh <unit> before reporting done.\n' \
      "$base" "$base" "$base" > "$f"
    echo "auto-created roles/$base.md (no _TEMPLATE.md found; minimal prompt)" >&2
  fi
}

# Pre-trust the working tree so interactive roles don't stop at Claude Code's
# workspace-trust prompt (auto-skipped only in -p mode, which roles can't use).
# Idempotent: a no-op if the dir is already trusted. Takes the abs workdir.
pre_trust_workdir() {
  local wd="$1"
  if python3 - "$wd" <<'PY' 2>/dev/null
import json, os, sys
abs = sys.argv[1]
try:
    d = json.load(open(os.path.expanduser("~/.claude.json")))
except Exception:
    sys.exit(1)
sys.exit(0 if d.get("projects", {}).get(abs, {}).get("hasTrustDialogAccepted") else 1)
PY
  then
    return 0
  fi
  if "$repo/bin/trust-workdir.sh" "$wd" >/dev/null 2>&1; then
    echo "pre-trusted workdir: $wd"
  else
    echo "note: could not pre-trust $wd; roles may show a one-time trust prompt"
  fi
}

# Reap dead entries from a previous run so teardown never group-kills a recycled
# pid; keep live entries so a second launch (or add-role) adds rather than
# replaces. Operates on $TEAM_DIR/active in place.
reap_dead_keep_live() {
  [ -f "$TEAM_DIR/active" ] || return 0
  local _tmp="$TEAM_DIR/active.$$"; : > "$_tmp"
  local _pid _wid _role
  # `|| [ -n "$_pid" ]` so a final line without a trailing newline is not dropped.
  # Keep an entry only if its pid is still THIS run's claude (pid-identity.sh
  # proc_pid_is_run_claude: a claude by what it executes, native, npm or versions-path
  # install, with this run's TEAM_RUN_ID/TEAM_DIR in its environ). A recycled pid must be
  # treated as dead, never kept; "args contain claude" kept any process started from a
  # path containing the word, such as this clone's own daemons.
  # Also kept: a live pid whose window id is in this run's session (roster.sh
  # wid_in_session). A pane pid is recorded while it is still the launching shell
  # (bash -lc 'cd ... && exec claude ...'), which fails the claude check until the exec;
  # a reap in that interval dropped a live role. Kills stay gated on the identity check;
  # this changes only what the reap keeps.
  while IFS=$'\t' read -r _pid _wid _role || [ -n "${_pid:-}" ]; do
    [ -n "${_pid:-}" ] || continue
    if proc_pid_is_run_claude "$_pid" || { kill -0 "$_pid" 2>/dev/null && wid_in_session "$_wid"; }; then
      printf '%s\t%s\t%s\n' "$_pid" "$_wid" "$_role" >> "$_tmp"
    fi
  done < "$TEAM_DIR/active"
  mv "$_tmp" "$TEAM_DIR/active"
}

# Spawn one role into the team session, record pid+window in $TEAM_DIR/active.
start_one() {
  local role="$1"
  local base rolefile rolefile_abs model model_flag pf launch
  # Bus names must satisfy the /is regex; reject bad names deterministically
  # rather than letting a bad spawn fail opaquely downstream. No leading or trailing
  # hyphen: `reviewer-` would become roles/reviewer-.md and a bus name nobody types.
  if ! printf '%s' "$role" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$'; then
    echo "invalid bus name '$role' (must match ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?\$)" >&2; return 1
  fi
  base="$(printf '%s' "$role" | sed 's/[0-9]*$//')"
  # An all-digits name (e.g. "123") passes the regex but strips to an empty base,
  # which would write a junk roles/.md and a mis-named role. Reject it.
  if [ -z "$base" ]; then
    echo "invalid role '$role': a name needs a non-digit part (the base maps to roles/<base>.md)" >&2
    return 1
  fi
  # No double spawn. A role already live (this run's claude recorded in active, or a
  # window of that name in the session, which also covers a pane still starting up) is
  # skipped with return 0, so launch-team's `set -e` loop goes on to the next role. A
  # second launch-team naming a running role used to start a second session for it.
  local wins
  wins="$(tmux list-windows -t "$session" -F '#{window_name}' 2>/dev/null)" || wins=""
  if role_is_live "$role" || grep -qxF -- "$role" <<<"$wins"; then
    echo "start_one: '$role' is already live; skipping (no double spawn)" >&2
    return 0
  fi
  rolefile="roles/$base.md"
  ensure_role_file "$base"
  rolefile_abs="$repo/$rolefile"

  model="$(model_for "$role")"   # never empty (see model_for)
  model_flag="--model $model"
  record_role_model "$role" "$model"

  # The role core (the role file) goes into the system prompt (bin/lib/role-launch.sh), where it stays in force after
  # /clear and compaction, so the start prompt only joins the bus, checks tool I/O and names what to read. A role whose
  # working tree is this clone has CLAUDE.md loaded by Claude Code itself; any other reads it once here.
  role_launch_prepare "$role" "$rolefile_abs" "$workdir_abs"
  local engine_read="" bus_step
  [ "$workdir_abs" != "$repo" ] && engine_read="$repo/CLAUDE.md (the team rules), then "
  # A role whose .args load plugins/team-bus gets its bus messages from that plugin's monitor (the bus follower,
  # bin/bus-inbox.py follow), which holds the wait reader's lock: its step 1 checks the follower instead.
  if role_launch_has_follower "$role"; then
    bus_step="1. Bus: your reader is the team-bus plugin monitor (the bus follower). It started with this session and
   delivers each bus message as its own notification, bus msg=<id> from=<peer>: <text>; nothing to arm or re-arm.
   Run python3 \$ORCH_HOME/bin/bus-inbox.py status $role: it must show reader=armed reader_kind=follow. If it shows
   reader=none, or a [bus-follow] not started or STOPPED line arrived, wait 30 s and check again; still reader=none:
   arm the wait reader (Bash run_in_background: python3 \$ORCH_HOME/bin/bus-inbox.py wait $role 7200). Ignore the
   sentence about a PushNotification at the end of each monitor notification."
  else
    bus_step="1. Bus (bus-inbox, never a Monitor on client.py, never /is c): python3 \$ORCH_HOME/bin/bus-inbox.py start $role, then
   arm the reader with Bash run_in_background: python3 \$ORCH_HOME/bin/bus-inbox.py wait $role 7200. Each time it
   completes, in ONE response: Read its output AND run that wait again."
  fi
  # Write the initial prompt to a file; keeps shell quoting simple and the prompt thin.
  pf="$TEAM_DIR/$role.prompt"
  {
    printf 'You are "%s" on an orchestrated Claude Code team. ' "$role"
    role_launch_prompt_note "$rolefile_abs"
    cat <<EOF
Working tree: $workdir_abs. Team scripts: \$ORCH_HOME ($repo). Run state: \$TEAM_DIR ($TEAM_DIR); write every team
artifact under \$TEAM_DIR, never under \$ORCH_HOME/.team.
$bus_step
2. Run: echo ${role}_TOOLIO_$$ . It must print exactly that token. Anything else (a "File does not exist" error, the
   command echoed back, garbled output) means your tool I/O is corrupted: send
   /is s orchestrator 'status: $role BORN-CORRUPT, retire+respawn me' and stop.
3. Read ${engine_read}the goal at $goal_abs.
4. /is s orchestrator 'status: $role ready', then act on bus instructions. To the orchestrator send only done:,
   question:, blocked: and answer: lines (anything longer than a sentence as a file pointer); record progress with
   \$ORCH_HOME/bin/status-line.sh '<unit>: <what>' (a file it reads, not a bus message).
EOF
  } > "$pf"

  launch="cd $(printf %q "$workdir_abs")"
  launch="$launch && export ORCH_HOME=$(printf %q "$repo")"
  # Export this run's state dir so roles write artifacts to the per-run path, not
  # the shared $ORCH_HOME/.team (parallel-run isolation; see BUG-concurrent-runs).
  launch="$launch && export TEAM_DIR=$(printf %q "$TEAM_DIR")"
  [ -n "${INTER_SESSION_PORT:-}" ] && \
    launch="$launch && export INTER_SESSION_PORT=$(printf %q "$INTER_SESSION_PORT")"
  [ -n "${INTER_SESSION_IDLE_MINUTES:-}" ] && \
    launch="$launch && export INTER_SESSION_IDLE_MINUTES=$(printf %q "$INTER_SESSION_IDLE_MINUTES")"
  [ -n "${TEAM_RUN_ID:-}" ] && \
    launch="$launch && export TEAM_RUN_ID=$(printf %q "$TEAM_RUN_ID")"
  # TEAM_ROLE and role-launch/<role>.env for this role only; then the .args lines, the MCP set and the role core, as
  # shell text the pane's bash expands.
  launch="$launch$(role_launch_exports "$role")"
  local flags="${flags:-}$(role_launch_flags "$role")"   # shadows the caller's flags for this role only
  # bin/role-cap-exec.sh puts the role's commands under their own memory cap (config/memory-cap.conf) and execs, so
  # the pane pid stays the claude pid.
  launch="$launch && exec $(printf %q "$repo/bin/role-cap-exec.sh") $(printf %q "$role") ${TEAM_ROLE_CMD:-claude} $flags $model_flag \"\$(cat $(printf %q "$pf"))\""

  # Record pane_pid + window id so teardown can kill exactly what we spawned.
  # claude ignores SIGHUP and survives pty teardown, so killing the tmux window
  # alone does not stop it; teardown signals the pane's process group by pid.
  # tmux setsid's each pane, so pane_pid is the group leader (claude after exec),
  # and its children (MCP servers) share the group.
  # All team tmux runs on the dedicated socket (see team-env.sh). Add a window to
  # the team session if it exists, else create it detached. The -d on new-window
  # keeps the current window (the orchestrator) focused, so spawning roles does
  # not yank an attached operator into each new role window.
  local info pid wid
  if tmux has-session -t "$session" 2>/dev/null; then
    info="$(tmux new-window -d -t "$session" -P -F '#{pane_pid} #{window_id}' -n "$role" "bash -lc $(printf %q "$launch")")"
  else
    # 9>&-: this call can START the tmux server, which keeps every fd it inherits. The
    # callers hold the roster lock on fd 9 (exec 9>.roster.lock); a server holding it
    # would keep the lock for its lifetime and block every later add-role/retire-role.
    info="$(tmux new-session -d -s "$session" -P -F '#{pane_pid} #{window_id}' -n "$role" "bash -lc $(printf %q "$launch")" 9>&-)"
  fi
  pid="${info%% *}"; wid="${info##* }"
  printf '%s\t%s\t%s\n' "$pid" "$wid" "$role" >> "$TEAM_DIR/active"
  echo "launched $role (pid $pid, role: $rolefile, model: $model, workdir: $workdir_abs)"
  echo "  $role: role core ${RL_CORE_STATE:-none}, MCP ${RL_MCP:-default set}"
}

# Start the API watchdog for this team, once. Idempotent: if the recorded pid is
# a live api-watchdog process, do nothing (a repeated launch/add must not start a
# second watchdog). Set API_WATCHDOG_DISABLED=1 to skip.
# True (0) if a process holds the api-watchdog flock = one is already running.
# Authoritative and stale-proof (the kernel drops the lock when the daemon dies),
# unlike a pidfile probe. Tests in a subshell that acquires the lock and exits,
# auto-releasing it; if the acquire succeeds the lock was free (not running).
# Falls back to a pidfile probe only when flock is unavailable.
_api_watchdog_running() {
  local lk="$TEAM_DIR/api-watchdog.lock"
  if command -v flock >/dev/null 2>&1; then
    if ( exec 201>"$lk" && flock -n 201 ) 2>/dev/null; then return 1; fi
    return 0
  fi
  local pf="$TEAM_DIR/api-watchdog.pid" p
  [ -f "$pf" ] || return 1
  p="$(cat "$pf" 2>/dev/null)"; [ -n "$p" ] || return 1
  kill -0 "$p" 2>/dev/null && ps -p "$p" -o args= 2>/dev/null | grep -q 'bin/api-watchdog\.sh'
}

start_api_watchdog() {
  [ "${API_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/api-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  # Liveness via the daemon's own flock, not the pidfile: a stale or missing
  # pidfile can no longer cause either a false "already running" lockout or a
  # respawn-storm. The launcher does NOT write the pidfile -- the daemon records
  # its own pid AFTER it wins the flock, so a start that loses the flock race
  # exits without ever clobbering the pidfile with a dead pid (the relaunch churn).
  if _api_watchdog_running; then
    echo "api-watchdog already running"
    return 0
  fi
  # 9>&- closes fd 9 in the daemon. add-role.sh / retire-role.sh hold the roster
  # lock on fd 9 (exec 9>...lock); a long-lived daemon that inherited it would
  # keep the open file description alive and the flock would never release,
  # deadlocking every later add/retire. The watchdog must not inherit that fd.
  _daemon_outside_cap api-watchdog
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/api-watchdog.sh" >>"$TEAM_DIR/api-watchdog.log" 2>&1 9>&- &
    _daemon_scope_ok api-watchdog "$!" && break
  done
  echo "api-watchdog started (pid $!, log: $TEAM_DIR/api-watchdog.log)"
}

# True (0) if a process holds the compaction-watchdog flock (one is running for
# THIS team). Per-TEAM_DIR + atomic, replacing the old global pgrep that could not
# tell two teams apart. Same subshell-acquire-and-release probe as the api one.
# No caller since 2026-07-20: start_compaction_watchdog reaps and restarts instead.
_compaction_watchdog_running() {
  local lk="$TEAM_DIR/compaction-watchdog.lock"
  if command -v flock >/dev/null 2>&1; then
    if ( exec 201>"$lk" && flock -n 201 ) 2>/dev/null; then return 1; fi
    return 0
  fi
  local pf="$TEAM_DIR/compaction-watchdog.pid" p
  [ -f "$pf" ] || return 1
  p="$(cat "$pf" 2>/dev/null)"; [ -n "$p" ] || return 1
  kill -0 "$p" 2>/dev/null && ps -p "$p" -o args= 2>/dev/null | grep -q 'bin/compaction-watchdog\.sh'
}

# Reap-before-spawn: kill any prior instance of a per-TEAM_DIR daemon AND its
# backgrounded `sleep` child (which inherits the flock fd) so a restart / resume
# refreshes the daemon onto the current code instead of leaking a second set
# beside the old one -- the 2026-07-20 duplicate-/compact incident, where an
# older pre-flock-guard watchdog ran alongside the new one and doubled every
# /compact + /context keystroke. Scoped to THIS team via $TEAM_DIR/<name>.pid;
# a no-op on a fresh launch. pkill -P frees the flock at once (a bare kill of the
# parent would orphan the sleep, which holds the lock and blocks the relaunch).
_reap_prior_daemon() {
  local name="$1" pidf="$TEAM_DIR/$1.pid" pid
  [ -f "$pidf" ] || return 0
  pid="$(cat "$pidf" 2>/dev/null || true)"
  if [ -n "$pid" ] && proc_pid_is_run_daemon "$pid" "bin/$name.sh"; then
    kill -TERM "$pid" 2>/dev/null || true
    pkill -TERM -P "$pid" 2>/dev/null || true
    sleep 0.3
    # Re-verify: if it exited on TERM the pid may already belong to something else.
    if proc_pid_is_run_daemon "$pid" "bin/$name.sh"; then
      pkill -KILL -P "$pid" 2>/dev/null || true
      kill -KILL "$pid" 2>/dev/null || true
    fi
    echo "reaped prior $name (pid $pid) before respawn"
  elif [ -n "$pid" ] && [ -d "/proc/$pid" ]; then
    echo "stale $name pidfile: pid $pid is not this run's $name; not signalled, pidfile removed"
  fi
  rm -f "$pidf"
}

# Start the compaction watchdog for this team. It keeps the orchestrator's
# context off the auto-compact ceiling by compacting it early at idle task
# boundaries, so the run spends most of its life in a small, cheap context instead
# of repeatedly re-reading a near-full one (see bin/compaction-watchdog.sh). Set
# COMPACT_WATCHDOG_DISABLED=1 to skip. Not a no-op when one is running: a live
# instance of this team is reaped first and a fresh one started; the daemon's own
# per-TEAM_DIR flock keeps it single-instance.
start_compaction_watchdog() {
  [ "${COMPACT_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/compaction-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  # Reap-before-spawn so a restart never leaks a second watchdog beside the old
  # one. The daemon owns its pidfile after it wins the per-TEAM_DIR flock; the
  # launcher does not pre-write it (mirrors start_api_watchdog).
  _reap_prior_daemon compaction-watchdog
  # 9>&- for the same flock reason as start_api_watchdog. Pass the team's socket,
  # session and log so it targets this team's orchestrator and logs under TEAM_DIR.
  _daemon_outside_cap compaction-watchdog
  for _try in 1 2; do
    COMPACT_SOCKET="$TEAM_TMUX" COMPACT_SESSION="$TEAM_SESSION" \
      COMPACT_LOG="$TEAM_DIR/compaction-watchdog.log" \
      nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/compaction-watchdog.sh" >/dev/null 2>&1 9>&- &
    _daemon_scope_ok compaction-watchdog "$!" && break
  done
  echo "compaction-watchdog started (pid $!, log: $TEAM_DIR/compaction-watchdog.log)"
}

# Start the tmux-watchdog for this team, once. Idempotent same way as the api
# watchdog. Set TMUX_WATCHDOG_DISABLED=1 to skip. This is the May-2026 fix:
# detect a dead tmux server fast, snapshot the team state for forensics, push
# ntfy on transitions, drop a CRASH-DETECTED.md so the operator's side notices.
start_tmux_watchdog() {
  [ "${TMUX_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/tmux-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/tmux-watchdog.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/tmux-watchdog\.sh'; then
      echo "tmux-watchdog already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap tmux-watchdog
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/tmux-watchdog.sh" >>"$TEAM_DIR/tmux-watchdog.log" 2>&1 9>&- &
    _daemon_scope_ok tmux-watchdog "$!" && break
  done
  echo "$!" > "$pidf"
  echo "tmux-watchdog started (pid $!, log: $TEAM_DIR/tmux-watchdog.log)"
}

# Start the host-RAM (OOM) watchdog for this team, once. Idempotent same way as the
# other watchdogs. Set HOST_RAM_WATCHDOG_DISABLED=1 to skip. It watches host free RAM
# (RAM-primary, swap as amplifier) and, at a band, raises an ntfy alert + writes a
# marker the heavy-work gate consults; it never kills anything. A no-op unless
# bin/host-ram-watchdog.sh is present.
start_host_ram_watchdog() {
  [ "${HOST_RAM_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/host-ram-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/host-ram-watchdog.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/host-ram-watchdog\.sh'; then
      echo "host-ram-watchdog already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap host-ram-watchdog
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/host-ram-watchdog.sh" >>"$TEAM_DIR/host-ram-watchdog.log" 2>&1 9>&- &
    _daemon_scope_ok host-ram-watchdog "$!" && break
  done
  echo "$!" > "$pidf"
  echo "host-ram-watchdog started (pid $!, log: $TEAM_DIR/host-ram-watchdog.log)"
}

# Start the disk/tmp resource watchdog for this team, once. Idempotent same way as the
# other watchdogs. Set DISK_TMP_WATCHDOG_DISABLED=1 to skip. It watches / and /tmp usage
# and, at a band, raises an ntfy alert + writes a marker a heavy-work gate can consult;
# it never deletes anything. A no-op unless bin/disk-tmp-watchdog.sh is present.
start_disk_tmp_watchdog() {
  [ "${DISK_TMP_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/disk-tmp-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/disk-tmp-watchdog.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/disk-tmp-watchdog\.sh'; then
      echo "disk-tmp-watchdog already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap disk-tmp-watchdog
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/disk-tmp-watchdog.sh" >>"$TEAM_DIR/disk-tmp-watchdog.log" 2>&1 9>&- &
    _daemon_scope_ok disk-tmp-watchdog "$!" && break
  done
  echo "$!" > "$pidf"
  echo "disk-tmp-watchdog started (pid $!, log: $TEAM_DIR/disk-tmp-watchdog.log)"
}

# Start the efficiency observer for this team, once. Idempotent same way as the
# watchdogs. Set OBSERVER_DISABLED=1 to skip. Unlike the watchdogs (mechanical
# stall/crash recovery), the observer periodically asks a model whether the team
# should grow or shrink and whether the host is right-sized, and nudges the
# orchestrator; it recommends, never acts.
start_observer() {
  [ "${OBSERVER_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/observer.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/observer.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    # 'observer' as a bare substring is especially collision-prone.
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/observer\.sh'; then
      echo "observer already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap observer
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/observer.sh" >>"$TEAM_DIR/observer.log" 2>&1 9>&- &
    _daemon_scope_ok observer "$!" && break
  done
  echo "$!" > "$pidf"
  echo "observer started (pid $!, log: $TEAM_DIR/observer.log)"
}

# Start the permission-mode watchdog for this team, once. Idempotent the same way
# as the tmux watchdog. Set PERMISSION_MODE_WATCHDOG_DISABLED=1 to skip.
#
# 2026-08-25: an orchestrator pane had silently drifted from bypass to auto mode
# despite being spawned with --dangerously-skip-permissions (its roles were still
# in bypass, so it was runtime drift, not the flag), and the auto-mode classifier
# then gated a `gh pr merge` behind a selection menu. It parked the run six times
# in one afternoon, ~158 minutes in total; every escalation reached the ntfy topic
# and none could be answered, because a selection menu needs a laptop. This
# daemon holds the launched mode so that class of prompt does not arise.
start_permission_mode_watchdog() {
  [ "${PERMISSION_MODE_WATCHDOG_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/permission-mode-watchdog.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/permission-mode-watchdog.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/permission-mode-watchdog\.sh'; then
      echo "permission-mode-watchdog already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap permission-mode-watchdog
  for _try in 1 2; do
    PMW_SOCKET="$TEAM_TMUX" PMW_SESSION="$TEAM_SESSION" \
      nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/permission-mode-watchdog.sh" >>"$TEAM_DIR/permission-mode-watchdog.log" 2>&1 9>&- &
    _daemon_scope_ok permission-mode-watchdog "$!" && break
  done
  echo "$!" > "$pidf"
  echo "permission-mode-watchdog started (pid $!, log: $TEAM_DIR/permission-mode-watchdog.log)"
}

# Ensure the team's supervisor daemons are up. Each start_* honors its own
# opt-out env var. This is the ONE canonical set (api-watchdog,
# compaction-watchdog, tmux-watchdog, permission-mode-watchdog, host-ram-watchdog,
# disk-tmp-watchdog, observer, chrome-supervisor, intake-poller), shared by
# launch-team.sh (cold start), start-orchestrator.sh (recovery path) and
# add-role.sh (mid-run grow), so no path leaves a different set running. All are
# no-ops when already running except the compaction watchdog, which
# start_compaction_watchdog reaps and restarts on every call.
ensure_team_daemons() {
  start_api_watchdog || true
  start_compaction_watchdog || true
  start_tmux_watchdog || true
  start_permission_mode_watchdog || true
  start_host_ram_watchdog || true
  start_disk_tmp_watchdog || true
  start_observer || true
  start_chrome_supervisor || true
  start_intake_poller || true
}

# Start the chrome-devtools supervisor for this team, once. Idempotent same way as
# the watchdogs. Set CHROME_SUPERVISOR_DISABLED=1 to skip. It reaps orphaned
# Chrome/MCP debris (dead-owner processes reparented to init) and, when the
# api-watchdog has marked a role stuck on a hung tool call, kills that role's
# Chrome so the MCP's frozen op rejects and the browser relaunches, recovering
# the role in seconds instead of waiting out a full retire+respawn. A no-op unless
# bin/chrome-supervisor.sh is present.
start_chrome_supervisor() {
  [ "${CHROME_SUPERVISOR_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/chrome-supervisor.sh" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/chrome-supervisor.pid" oldpid
  if [ -f "$pidf" ]; then
    oldpid="$(cat "$pidf" 2>/dev/null || true)"
    # pid-reuse guard: match the exec'd script PATH, not a bare name (see start_api_watchdog).
    if [ -n "$oldpid" ] && kill -0 "$oldpid" 2>/dev/null \
       && ps -p "$oldpid" -o args= 2>/dev/null | grep -q 'bin/chrome-supervisor\.sh'; then
      echo "chrome-supervisor already running (pid $oldpid)"
      return 0
    fi
  fi
  _daemon_outside_cap chrome-supervisor
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} "$repo/bin/chrome-supervisor.sh" >>"$TEAM_DIR/chrome-supervisor.log" 2>&1 9>&- &
    _daemon_scope_ok chrome-supervisor "$!" && break
  done
  echo "$!" > "$pidf"
  echo "chrome-supervisor started (pid $!, log: $TEAM_DIR/chrome-supervisor.log)"
}

# Start the project's optional intake poller for this team, once. Idempotent
# same way as the watchdogs; opt-out INTAKE_POLLER_DISABLED=1. An intake poller
# is a small, project-provided daemon that watches an external surface (email,
# chat, a ticket queue, ...) and pings the `orchestrator` bus peer on new
# traffic, so a team can react to the outside world. The engine only binds its
# LIFECYCLE to the team's: the poller needs the per-run /is bus and is useless
# without a live team, so it is team-scoped, never a standalone systemd service.
# Resolve the script from $INTAKE_POLLER, else <working-tree>/scripts/poller.py.
# Most teams ship none; that is fine (the function just returns). The orchestrator
# can suggest the operator add one when a goal needs external intake.
start_intake_poller() {
  [ "${INTAKE_POLLER_DISABLED:-0}" = "1" ] && return 0
  command -v python3 >/dev/null 2>&1 || return 0
  local poller="${INTAKE_POLLER:-}"
  if [ -z "$poller" ] && [ -f "$repo/project.conf" ]; then
    local WORKDIR="" INTAKE_POLLER=""
    # shellcheck disable=SC1091
    . "$repo/project.conf" 2>/dev/null || true
    [ -z "$poller" ] && poller="${INTAKE_POLLER:-}"
    [ -z "$poller" ] && [ -n "$WORKDIR" ] && poller="$WORKDIR/scripts/poller.py"
  fi
  [ -n "$poller" ] && [ -f "$poller" ] || return 0
  mkdir -p "$TEAM_DIR"
  local pidf="$TEAM_DIR/intake-poller.pid"
  # Per-TEAM_DIR flock liveness, the SAME lock the poller daemon holds. The old
  # pgrep check was not atomic: the manual start and the tmux-watchdog ensure
  # could both pass it in the same instant and launch TWO pollers, double-pinging
  # the orchestrator (caught live). A held lock means one is running.
  local lk="$TEAM_DIR/intake-poller.lock"
  if command -v flock >/dev/null 2>&1; then
    if ! ( exec 202>"$lk" && flock -n 202 ) 2>/dev/null; then
      echo "intake-poller already running (lock held)"
      return 0
    fi
  else
    pgrep -f "$poller" >/dev/null 2>&1 && { echo "intake-poller already running"; return 0; }
  fi
  _daemon_outside_cap intake-poller
  for _try in 1 2; do
    nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} python3 "$poller" --peer orchestrator >>"$TEAM_DIR/intake-poller.log" 2>&1 9>&- &
    _daemon_scope_ok intake-poller "$!" && break
  done
  echo "$!" > "$pidf"
  echo "intake-poller started (pid $!, poller: $poller, log: $TEAM_DIR/intake-poller.log)"
}
