#!/usr/bin/env bash
# start-orchestrator.sh: start the orchestrator.
#
# Default: the orchestrator and all worker roles live as windows in ONE tmux
# session on the team's dedicated socket. You attach once (bin/attach.sh) and
# switch between the orchestrator and the roles with Ctrl-b <number>. The
# dedicated socket keeps this isolated from your default tmux server and its
# plugins (resurrect/continuum), so old runs do not get auto-restored.
#
# --foreground: instead run the orchestrator in YOUR current terminal (no attach)
#               and put only the roles in tmux. Watch them with bin/team-status.sh
#               or bin/attach.sh from another terminal.
#
# Usage: bin/start-orchestrator.sh [--foreground] [goal-file]

set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo/bin/team-env.sh"
# team-spawn.sh is a pure-function library (start_api_watchdog, start_tmux_watchdog,
# ...). start-orchestrator.sh is ALSO the recovery entry point: relaunch the
# orchestrator while its roles still live (after a tmux crash, or after an
# orchestrator-only restart). On that path launch-team.sh is NOT re-run, so the
# supervisor daemons it normally starts would stay dead. 2026-06-01 incident: the
# api-watchdog was down for a whole day after an orchestrator recovery, so every
# transient API rate-limit stall halted the team until a human nudged it. Ensuring
# the daemons here closes that hole; the start_* guards are idempotent (no-op if a
# live one is already recorded), so a normal cold start is unaffected.
# shellcheck source=bin/lib/team-spawn.sh
. "$repo/bin/lib/team-spawn.sh"
flags="--dangerously-skip-permissions"
# CLAUDE_BIN overrides the claude binary, as in bin/communicator.sh; both launch modes use it.
command -v "${CLAUDE_BIN:-claude}" >/dev/null || { echo "${CLAUDE_BIN:-claude} not on PATH (use CLAUDE_BIN to override)" >&2; exit 1; }

# ensure_team_daemons comes from team-spawn.sh: the one canonical daemon set,
# shared with launch-team.sh and add-role.sh so the recovery path and the
# add-role path leave the same daemons running.

# The orchestrator's model comes from the same tiered policy as every role
# (model_for in team-spawn.sh; override with TEAM_MODEL_ORCHESTRATOR or
# TEAM_MODEL_TOP). Recorded under $TEAM_DIR/models/ so the observer and the
# compaction watchdog (model-aware thresholds) read ground truth from disk.
orch_model="$(model_for orchestrator)"   # never empty (see model_for)
orch_model_flag="--model $orch_model"

mode=tmux
[ "${1:-}" = "--foreground" ] && { mode=foreground; shift; }
goal="${1:-}"

# A previous run's roles still in tmux? Warn before starting another.
if command -v tmux >/dev/null && tmux has-session -t "$TEAM_SESSION" 2>/dev/null; then
  wins="$(tmux list-windows -t "$TEAM_SESSION" -F '#{window_name}' 2>/dev/null | paste -sd, -)"
  echo "Note: a team tmux session '$TEAM_SESSION' already exists (windows: $wins)." >&2
  echo "If that is a previous run, reset first so it does not get confusing:" >&2
  echo "  bin/reset.sh" >&2
  echo "Then re-run this. (Continuing would add to that session.)" >&2
  exit 1
fi

goal_line="No goal file was given. Elicit the goal from me IN THIS SESSION as described in your role rules (roles/orchestrator.md, \"get the goal in-session\"): ask for the working tree, what to build or change, constraints, mode, and team hint (use the user-questions flow plus a free-text goal), echo it back so I can confirm, then create the target if new (bin/new-project.sh) and write the brief (bin/new-goal.sh)."
if [ -n "$goal" ]; then
  if [ -f "$goal" ]; then goal_abs="$(readlink -f "$goal")"
  elif [ -f "$repo/$goal" ]; then goal_abs="$(readlink -f "$repo/$goal")"
  else echo "goal file not found: $goal" >&2; exit 1; fi
  goal_line="Read the goal at $goal_abs."
fi

mkdir -p "$TEAM_DIR"
# Snapshot an existing ledger before the orchestrator session starts. A restart
# against a populated TEAM_DIR must resume from state.md, not re-template it;
# this backup is the recovery path if a session clobbers it anyway.
resume_block=""
if [ -f "$TEAM_DIR/state.md" ]; then
  cp -p "$TEAM_DIR/state.md" "$TEAM_DIR/state.md.bak-$(date +%Y%m%d-%H%M%S)"
  # A populated ledger present at startup means this is a RESUME, not a cold
  # start. The goal file is not rewritten between runs, so it may still describe
  # the original cold start; warn the orchestrator to reconcile the two before
  # acting. "Non-trivial" = more lines than the blank template, i.e. a prior run
  # actually wrote units into it.
  _state_lines="$(wc -l < "$TEAM_DIR/state.md" 2>/dev/null || echo 0)"
  _tmpl_lines="$(wc -l < "$repo/templates/state.md" 2>/dev/null || echo 0)"
  if [ "$_state_lines" -gt "$_tmpl_lines" ]; then
    _state_mtime="$(date -r "$TEAM_DIR/state.md" '+%Y-%m-%d %H:%M' 2>/dev/null || echo unknown)"
    resume_block="*** RESUME: this TEAM_DIR holds a live ledger ($TEAM_DIR/state.md,
last modified $_state_mtime) from a prior run. The goal file below may describe
the ORIGINAL cold start; the ledger is the live truth. Reconcile the ledger
against the goal and flag any contradictions (units already done, dead owners,
changed scope) BEFORE acting. This is NOT a fresh run. ***

"
  fi
fi
# Seed the ledger mechanically. cp -n never clobbers an existing state.md, so a
# resume keeps its live ledger and a cold start gets the blank template. The LLM
# never runs this copy: a near-loss came from the orchestrator copying the blank
# template over a live state.md. The prompt below tells it to FILL the seeded
# ledger, never to copy.
cp -n "$repo/templates/state.md" "$TEAM_DIR/state.md"
record_role_model orchestrator "$orch_model"
# Pre-trust the clone so the orchestrator does not stop at the workspace-trust prompt.
"$repo/bin/trust-workdir.sh" "$repo" >/dev/null 2>&1 || true

pf="$TEAM_DIR/orchestrator.prompt"
# roles/orchestrator.md goes into the system prompt (bin/lib/role-launch.sh), where it stays in force after /clear and
# compaction, and ./CLAUDE.md is loaded by Claude Code itself in this tree: the start prompt reads neither.
role_launch_prepare orchestrator "$repo/roles/orchestrator.md" "$repo"
core_note="$(role_launch_prompt_note "$repo/roles/orchestrator.md")"
# When resuming a live ledger, skip the READY/go handshake and proceed directly
# to reconcile and dispatch. Without this split, a restart against a running team
# parks the orchestrator on the READY handshake while workers are already active,
# leaving inbound work unprocessed.
if [ -n "$resume_block" ]; then
  # RESUME path: live ledger exists, workers may already be running.
  cat >"$pf" <<EOF
${resume_block}You are the orchestrator of a Claude Code dev team RESUMING a live run. $core_note
./CLAUDE.md is loaded already. Do these in order:
1. Join the team bus with bus-inbox (never /is c, never a Monitor on client.py).
   Bash: python3 $repo/bin/bus-inbox.py start orchestrator
   then arm the reader with Bash run_in_background:
   python3 $repo/bin/bus-inbox.py wait orchestrator 7200
   Each time it completes, in ONE response: Read its output AND run that wait
   again (CLAUDE.md "Join the bus first"). Send with the /is skill: /is s <name> '...'
2. $goal_line
3. This is a RESUME, not a cold start. The ledger at $TEAM_DIR/state.md is
   live — reconcile it against the goal, check which roles are on the bus
   (/is list), and pick up where the prior session left off. Do NOT present
   a READY summary and do NOT wait for "go". Proceed directly to dispatch
   and coordination. If the team was already launched (bin/launch-team.sh
   ran in a prior session), do NOT re-run it; reconcile and dispatch work
   to the roles that are already connected. If no roles are on the bus,
   launch them with bin/launch-team.sh.
4. Keep your context for orchestration: delegate code, review, and merging
   to the roles.
EOF
else
  # COLD START path: fresh run, present READY and wait for "go".
  cat >"$pf" <<EOF
You are the orchestrator of a Claude Code dev team. $core_note
./CLAUDE.md is loaded already. Do these in order:
1. Join the team bus with bus-inbox (never /is c, never a Monitor on client.py).
   Bash: python3 $repo/bin/bus-inbox.py start orchestrator
   then arm the reader with Bash run_in_background:
   python3 $repo/bin/bus-inbox.py wait orchestrator 7200
   Each time it completes, in ONE response: Read its output AND run that wait
   again (CLAUDE.md "Join the bus first"). Send with the /is skill: /is s <name> '...'
2. $goal_line
3. Definition of ready: do your setup first (read the goal; the ledger at
   $TEAM_DIR/state.md is already seeded from the template for you — FILL it in,
   never copy or overwrite it. Break the work into units), THEN present a
   single clean READY summary block exactly as specified in your role
   rules (goal, working tree, mode, acceptance, team, approach,
   verify) as your final message and nothing after it. Keep it short and
   scannable so I can say "go" or adjust at a glance. Then wait.
4. On "go", launch the team with bin/launch-team.sh (pass --workdir if the goal's
   working tree is outside this clone) and coordinate. Keep your context for
   orchestration: delegate code, review, and merging to the roles.
EOF
fi

export ORCH_HOME="$repo" INTER_SESSION_PORT="$TEAM_PORT"
[ -n "${TEAM_RUN_ID:-}" ] && export TEAM_RUN_ID

if [ "$mode" = foreground ]; then
  echo "Starting orchestrator here (bus port $TEAM_PORT). It will spawn roles into"
  echo "tmux session '$TEAM_SESSION' (watch with: bin/team-status.sh). Exit with /exit."
  echo
  cd "$repo"
  # M1 (curated-role sanity): record the orchestrator's own active entry BEFORE
  # exec'ing claude, so the post-spawn sanity gates and the roster
  # view see the orchestrator like any other role. exec replaces the shell so
  # the current pid ($$) becomes claude's pid. tmux_window column is '-' for
  # the foreground variant (no team-tmux pane).
  # Under the roster lock (add-role.sh, retire-role.sh and launch-team.sh rewrite active).
  ( if command -v flock >/dev/null 2>&1; then flock -w 30 9 || true; fi; printf '%s\t%s\torchestrator\n' "$$" "-" >> "$TEAM_DIR/active" ) 9>"$TEAM_DIR/.roster.lock"
  # exec replaces this shell; the nohup'd daemons survive it. Start them first.
  ensure_team_daemons
  # TEAM_ROLE and role-launch/orchestrator.env here; the .args, MCP and core arguments as an array, since this exec
  # word-splits $flags and no shell parses the line again.
  role_launch_export_here orchestrator
  role_launch_argv orchestrator
  # bin/role-cap-exec.sh puts the orchestrator's commands under their own memory cap and execs claude (same pid).
  exec "$repo/bin/role-cap-exec.sh" orchestrator ${CLAUDE_BIN:-claude} $flags ${RL_ARGV[@]+"${RL_ARGV[@]}"} $orch_model_flag "$(cat "$pf")"
fi

# Default (tmux) mode: orchestrator as window 0 of the team session; roles join
# as windows 1, 2, ... so Ctrl-b <number> switches between them in one session.
command -v tmux >/dev/null || { echo "tmux not installed (use --foreground)" >&2; exit 1; }
# TEAM_DIR is exported explicitly, as start_one does for roles: a new session on
# a tmux server that another run started inherits THAT run's environment
# (TEAM_DIR included), and team-env.sh then refuses the mismatch on every call.
launch="cd $(printf %q "$repo") && export ORCH_HOME=$(printf %q "$repo") INTER_SESSION_PORT=$(printf %q "$TEAM_PORT") TEAM_DIR=$(printf %q "$TEAM_DIR")"
[ -n "${TEAM_RUN_ID:-}" ] && launch="$launch TEAM_RUN_ID=$(printf %q "$TEAM_RUN_ID")"
# TEAM_ROLE, role-launch/orchestrator.env, and the .args, MCP and core arguments (bin/lib/role-launch.sh).
launch="$launch$(role_launch_exports orchestrator)"
flags="$flags$(role_launch_flags orchestrator)"
# bin/role-cap-exec.sh: the orchestrator's commands get their own memory cap too (it execs; the pane pid stays claude's).
launch="$launch && exec $(printf %q "$repo/bin/role-cap-exec.sh") orchestrator $(printf %q "${CLAUDE_BIN:-claude}") $flags $orch_model_flag \"\$(cat $(printf %q "$pf"))\""
# Detach the tmux server from this shell's systemd user-session scope. May 2026
# incident: every transient `tmux-spawn-*.scope` got cleaned up simultaneously
# by the user manager, taking the whole team down. setsid puts the new tmux
# server in a new session/process group with no controlling terminal, so a
# session-cleanup event in this shell can't sweep it. systemd-run --user would
# work too but requires DBus inside WSL and is brittler.
#
# Important: setsid invokes the binary directly, so it skips the `tmux()`
# shell-function wrapper defined in team-env.sh that adds `-L $TEAM_TMUX` and
# `-f $TEAM_TMUX_CONF`. We must pass both here explicitly via the real tmux
# binary, or the new session lands on the default socket, or a server started
# here loads ~/.tmux.conf (and its plugins) instead of the team config.
# `TEAM_TMUX_BIN` is exported by team-env.sh.
if command -v setsid >/dev/null 2>&1; then
  setsid "$TEAM_TMUX_BIN" -L "$TEAM_TMUX" -f "$TEAM_TMUX_CONF" new-session -d -s "$TEAM_SESSION" \
    -n orchestrator "bash -lc $(printf %q "$launch")" </dev/null >/dev/null 2>&1
else
  tmux new-session -d -s "$TEAM_SESSION" -n orchestrator "bash -lc $(printf %q "$launch")"
fi
# M1 (curated-role sanity): record the orchestrator's pane in $TEAM_DIR/active
# so the post-spawn sanity gates and the roster view see it the
# same way as any worker role. setsid swallowed -P -F output above, so we
# query tmux directly once the session is up.
o_info="$("$TEAM_TMUX_BIN" -L "$TEAM_TMUX" display-message \
            -t "$TEAM_SESSION:orchestrator" -p '#{pane_pid} #{window_id}' 2>/dev/null \
          || true)"
if [ -n "$o_info" ]; then
  o_pid="${o_info%% *}"
  o_wid="${o_info##* }"
  ( if command -v flock >/dev/null 2>&1; then flock -w 30 9 || true; fi; printf '%s\t%s\torchestrator\n' "$o_pid" "$o_wid" >> "$TEAM_DIR/active" ) 9>"$TEAM_DIR/.roster.lock"
fi
# Ensure the supervisor daemons are up (covers the recovery path where launch-team
# is not re-run). Idempotent.
ensure_team_daemons
echo "Orchestrator + roles will share tmux session '$TEAM_SESSION' (bus port $TEAM_PORT)."
echo "Attach now and talk to the orchestrator (Ctrl-b <number> switches to roles):"
echo "  bin/attach.sh"
