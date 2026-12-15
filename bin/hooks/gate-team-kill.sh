#!/usr/bin/env bash
# PreToolUse(Bash) gate: a Bash command may not stop the running team. Rule in bin/lib/gate_team_kill.py: pkill,
# killall, fuser -k, a process group, a pid that is not a literal number or belongs to the team's process tree, and
# tmux kill-* on the team's socket (or on none named) are refused, as is a kill inside text a shell runs later.
# The refusal names the form to use. What it does not see: docs/ENFORCEMENT.md, "The team kill guard".
# Fails closed: a missing, crashing or stopped check, an empty payload and a missing tool of this script refuse
# (exit 2). Only a command that names no kill at all passes without the check. Wire it at user level too, or a sub-agent's shell is ungated.
# Env: TEAM_KILL_ALLOW_OVERRIDE=1 in the environment of the Claude Code session (set by the human operator before
# starting it) turns the gate off for that session; an assignment inside the command is not read.
# TEAM_TMUX, TEAM_TMUX_BIN and TMUX_TMPDIR name the team's tmux socket, as for bin/team-env.sh.
input="$(cat)" || input=""   # read stdin before any early exit, or the caller gets a broken pipe
[ "${TEAM_KILL_ALLOW_OVERRIDE:-0}" = 1 ] && exit 0
[ -n "$input" ] || { echo "BLOCKED (team kill guard): the hook could not read the command, so it is refused. Report it to the operator." >&2; exit 2; }
# The words, also when quotes or backslashes split them; a backslash-newline (JSON `\\\n`) is always judged.
case "$input" in
  *kill*|*fuser*|*'\\\n'*) ;;
  *) bare="$(printf '%s' "$input" | tr -d "\"'\\\\")" || bare=kill     # no tr: judge it
     case "$bare" in *kill*|*fuser*) ;; *) exit 0 ;; esac ;;
esac
out="$(printf '%s' "$input" | timeout -k 1 8 python3 -I -S "$(dirname "$0")/../lib/gate_team_kill.py" 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$out" = allow ] && exit 0
case "$out" in
  "BLOCKED (team kill guard): "*) ;;
  *) out="BLOCKED (team kill guard): the check itself failed (exit $rc), so a command that names a kill is refused. Report it to the operator. Nothing in this Bash call was run. Last output: ${out##*$'\n'}" ;;
esac
printf '%s\n' "$out" >&2
exit 2
