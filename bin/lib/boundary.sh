#!/usr/bin/env bash
# boundary.sh: is a worker role at a unit boundary, so that a /clear loses nothing it still needs?
#
#   . bin/lib/boundary.sh; boundary_ok <role>      or      bin/lib/boundary.sh <role>
#
# Exit 0 and "boundary: <role>: ok ..." when every check passes; exit 1 and "boundary: <role>: fail <check>: <why>"
# naming the FIRST check that failed; exit 2 on a usage error. Read-only: it writes nothing, types nothing, sends
# nothing. An unknown state fails: a clear that should have happened is cheap, a clear that should not have is not.
# Checks, cheapest first:
#   config      the role is listed in clear-at-dispatch.roles (config/ or the deployment's copy); the orchestrator
#               never passes
#   pane        the role's pane exists, shows no busy marker and no text typed in its input box
#   idle        the role's transcript has not changed for BOUNDARY_IDLE_S (default 60) seconds
#   context     the last call's context is at least CLEAR_MIN_TOKENS (default 100000): below it a clear gains little
#   bus         its inbox is fully delivered (bus-inbox.py status: cursor == inbox_bytes)
#   usage-wall  api-watchdog does not have it on a usage-limit or API stall (health/<role>.json, last 15 minutes):
#               a re-brief typed into that would be lost
#   ledger      no unit it owns is assigned, acked, in-progress, in review, integrating, paused or blocked-on
#   question    its last bus message to a peer is not an unanswered question: (24 h)
#   jobs        no background Bash job besides the bus reader runs under its claude process (a heavy run, a server)
#   worktrees   no git tree it used in this session (its working tree, Edit/Write paths, cd targets) has uncommitted
#               tracked changes; the engine tree ($ORCH_HOME) is not checked, it is shared
# The caller has sourced bin/team-env.sh (tmux reaches the team socket through its tmux() wrapper).
# Seams (tests): BND_ROLES_FILE, BND_NOW, BND_SESSIONS_DIR, BND_PROJECTS_DIR, BND_BUS_STATUS (a command; the role is
# appended), BND_MESSAGES, BND_PROC, BND_HEALTH_DIR.

_bnd_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if ! declare -F ti_input_line >/dev/null 2>&1; then
  # shellcheck source=bin/lib/tmux-input.sh
  . "$_bnd_repo/bin/lib/tmux-input.sh"
fi
declare -F ti_tmux >/dev/null 2>&1 || ti_tmux() { tmux "$@"; }

_bnd_target() { printf '%s:%s' "${TEAM_SESSION:-}" "$1"; }

# boundary_roles_file: the list of roles that may be cleared, the deployment's copy first.
boundary_roles_file() {
  if [ -n "${BND_ROLES_FILE:-}" ]; then printf '%s' "$BND_ROLES_FILE"
  elif [ -e "$_bnd_repo/${DEPLOY_DIR:-local}/clear-at-dispatch.roles" ]; then printf '%s' "$_bnd_repo/${DEPLOY_DIR:-local}/clear-at-dispatch.roles"
  else printf '%s' "$_bnd_repo/config/clear-at-dispatch.roles"; fi
}

# boundary_role_enabled <role>: listed in the roles file, and not the orchestrator.
boundary_role_enabled() {
  local f; f="$(boundary_roles_file)"
  [ "$1" != orchestrator ] || return 1
  [ -r "$f" ] && grep -qxF -- "$1" <<<"$(sed 's/#.*//' "$f" | tr -s ' \t' '\n\n')"
}

# boundary_claude_pid <role>: the pid of the role's pane (claude after exec; bin/role-cap-exec.sh keeps the pid).
boundary_claude_pid() {
  tmux display-message -p -t "$(_bnd_target "$1")" '#{pane_pid}' 2>/dev/null | head -1
}

# boundary_session <claude pid>: "<sessionId> <transcript> <cwd>" of that claude process ("" when it cannot be read).
boundary_session() {
  python3 "$_bnd_repo/bin/lib/role_state.py" session --claude-pid "$1" \
    ${BND_SESSIONS_DIR:+--sessions-dir "$BND_SESSIONS_DIR"} ${BND_PROJECTS_DIR:+--projects-dir "$BND_PROJECTS_DIR"} \
    2>/dev/null
}

# boundary_has_core <claude pid>: 0 when the process was started with --append-system-prompt (bin/lib/role-launch.sh),
# so its rules survive a /clear; 1 otherwise (ROLE_LAUNCH=off, or a role started before the role core existed).
boundary_has_core() {
  [ -n "$1" ] && grep -qxF -- --append-system-prompt <<<"$(tr '\0' '\n' < "${BND_PROC:-/proc}/$1/cmdline" 2>/dev/null)"
}

# boundary_rebrief_text <role> <digest> <brief> [follow]: the one-line re-brief typed after /clear. Absolute paths only:
# a cleared role's cwd is its working tree, where a relative path names the wrong file. With "follow", the role's
# bus reader is the plugin monitor (docs/BUS-INBOX.md "Bus follower"), which survives a /clear.
boundary_rebrief_text() {
  local role="$1" digest="$2" brief="$3" follow="${4:-}" pid cwd rules engine h bus
  h="${ORCH_HOME:-$_bnd_repo}"
  pid="$(boundary_claude_pid "$role")"
  cwd="$( [ -n "$pid" ] && boundary_session "$pid" | cut -d' ' -f3-)"
  if [ -n "$pid" ] && boundary_has_core "$pid"; then
    rules="Your role rules are in your system prompt."
  else
    rules="Your role rules are NOT in your system prompt: first read ${TEAM_DIR:-}/role-core/$role.md (or $h/roles/<your base role>.md)."
  fi
  engine=""
  [ "$cwd" != "$h" ] && engine="$h/CLAUDE.md (team rules), "
  if [ "$follow" = follow ]; then
    bus="(1) Bus: python3 $h/bin/bus-inbox.py status $role must show reader_kind=follow (the bus follower survived the clear); if it says reader=none, arm the wait reader with Bash run_in_background: python3 $h/bin/bus-inbox.py wait $role 7200."
  else
    bus="(1) Bus: python3 $h/bin/bus-inbox.py status $role; if it says reader=none, arm the reader with Bash run_in_background: python3 $h/bin/bus-inbox.py wait $role 7200 (start the listener first if it is dead)."
  fi
  printf 'You were cleared at a unit boundary by the engine (bin/dispatch.sh). %s %s (2) Read %syour digest %s (units, git trees, processes, last bus lines). (3) Read the brief %s and start; record the start and each step with %s/bin/status-line.sh (a file, not a bus message).' \
    "$rules" "$bus" "$engine" "$digest" "$brief" "$h"
}

_bnd_fail() { printf 'boundary: %s: fail %s: %s\n' "$1" "$2" "$3"; return 1; }

boundary_ok() {
  local role="${1:-}" now plain box pid sess jsonl cwd age tokens st cur size hf hage hs line rc
  [ -n "$role" ] || { echo "usage: boundary_ok <role>" >&2; return 2; }
  now="${BND_NOW:-$(date +%s)}"
  # config
  if [ "$role" = orchestrator ]; then _bnd_fail "$role" config "the orchestrator is never cleared by this path"; return 1; fi
  boundary_role_enabled "$role" || { _bnd_fail "$role" config "not listed in $(boundary_roles_file)"; return 1; }
  # pane
  plain="$(tmux capture-pane -p -t "$(_bnd_target "$role")" 2>/dev/null)" ||
    { _bnd_fail "$role" pane "no pane $(_bnd_target "$role")"; return 1; }
  if grep -qiE 'esc to interrupt|working(…|\.\.\.)|thinking(…|\.\.\.)|press up to edit queued' <<<"$(printf '%s' "$plain" | tail -n 8)"; then
    _bnd_fail "$role" pane "a turn is running (busy marker)"; return 1
  fi
  box="$(ti_input_line "$(_bnd_target "$role")")" || { _bnd_fail "$role" pane "no input box on screen (a menu or dialog?)"; return 1; }
  [ -z "$box" ] || { _bnd_fail "$role" pane "text is typed in its input box"; return 1; }
  # idle
  pid="$(boundary_claude_pid "$role")"
  [ -n "$pid" ] || { _bnd_fail "$role" idle "no pane pid"; return 1; }
  sess="$(boundary_session "$pid")"
  jsonl="$(cut -d' ' -f2 <<<"$sess")"; cwd="$(cut -d' ' -f3- <<<"$sess")"
  [ -n "$jsonl" ] && [ -f "$jsonl" ] || { _bnd_fail "$role" idle "transcript of pid $pid not found"; return 1; }
  age=$(( now - $(stat -c %Y "$jsonl" 2>/dev/null || echo "$now") ))
  [ "$age" -ge "${BOUNDARY_IDLE_S:-60}" ] ||
    { _bnd_fail "$role" idle "transcript changed ${age}s ago (needs ${BOUNDARY_IDLE_S:-60}s)"; return 1; }
  # context
  tokens="$(python3 "$_bnd_repo/bin/lib/role_state.py" usage --jsonl "$jsonl" 2>/dev/null)"
  [ -n "$tokens" ] || { _bnd_fail "$role" context "no usage since the last compaction"; return 1; }
  [ "$tokens" -ge "${CLEAR_MIN_TOKENS:-100000}" ] ||
    { _bnd_fail "$role" context "$tokens tokens, under CLEAR_MIN_TOKENS ${CLEAR_MIN_TOKENS:-100000}"; return 1; }
  # bus
  if [ -n "${BND_BUS_STATUS:-}" ]; then st="$($BND_BUS_STATUS "$role" 2>/dev/null)"
  else st="$(timeout 20 python3 "$_bnd_repo/bin/bus-inbox.py" status "$role" 2>/dev/null)"; fi
  [[ "$st" =~ inbox_bytes=([0-9]+)\ cursor=([0-9]+) ]] ||
    { _bnd_fail "$role" bus "inbox state unreadable: ${st:-no output}"; return 1; }
  size="${BASH_REMATCH[1]}"; cur="${BASH_REMATCH[2]}"
  [ "$cur" = "$size" ] || { _bnd_fail "$role" bus "$((size - cur)) bytes of its inbox not delivered yet"; return 1; }
  # usage-wall
  hf="${BND_HEALTH_DIR:-${TEAM_DIR:-/nonexistent}/health}/$role.json"
  if [ -f "$hf" ]; then
    hage=$(( now - $(stat -c %Y "$hf" 2>/dev/null || echo 0) ))
    hs="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("state",""))' "$hf" 2>/dev/null)"
    if [ "$hage" -le 900 ]; then
      case "$hs" in stalled-usage|stalled-api|give-up)
        _bnd_fail "$role" usage-wall "api-watchdog has it in state $hs"; return 1 ;;
      esac
    fi
  fi
  # ledger, question, jobs, worktrees
  line="$(python3 "$_bnd_repo/bin/lib/role_state.py" check --role "$role" --team-dir "${TEAM_DIR:-/nonexistent}" \
            --claude-pid "$pid" --jsonl "$jsonl" --cwd "$cwd" --now "$now" --exclude "${ORCH_HOME:-$_bnd_repo}" \
            ${BND_MESSAGES:+--messages "$BND_MESSAGES"} ${BND_PROC:+--proc "$BND_PROC"} 2>&1)"; rc=$?
  if [ "$rc" != 0 ]; then
    line="$(grep -m1 '^fail ' <<<"$line" || printf 'fail check: role_state.py rc %s: %s' "$rc" "$(head -c 200 <<<"$line")")"
    printf 'boundary: %s: %s\n' "$role" "$line"; return 1
  fi
  printf 'boundary: %s: ok (context %s tokens, transcript idle %ss)\n' "$role" "$tokens" "$age"
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -u
  [ $# -eq 1 ] || { echo "usage: bin/lib/boundary.sh <role>" >&2; exit 2; }
  # shellcheck source=bin/team-env.sh
  . "$_bnd_repo/bin/team-env.sh" >/dev/null 2>&1 || { echo "boundary: cannot load bin/team-env.sh" >&2; exit 2; }
  boundary_ok "$1"; exit $?
fi
