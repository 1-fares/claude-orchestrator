#!/usr/bin/env bash
# tool-cap-explain.sh pre|post: PreToolUse (pre), PostToolUse and PostToolUseFailure (post) on Bash. When the kernel
# stopped a process at the role's command memory cap while the command ran, the tool result gets one plain line saying
# so. Without it the role sees an exit 137 or a half-finished test run and looks for a fault in the product.
# Every Bash command of a role runs in the cgroup `claude-code-bash` (bin/role-cap-exec.sh); hooks run in claude's own
# cgroup beside it. The kernel counts in that cgroup's memory.events: `oom_kill` every process an OOM killer stopped
# there, whichever limit made it act (a limit above the cap or the host included), `oom` only the cap's own limit being
# reached. pre records both for the tool call, post compares; the line needs both to have risen. An exit 137 from a
# `kill -9` moves neither.
# Never blocks: always exit 0. Cost: bash builtins only, except mkdir on the first call and mv when the record is cut.
# State: $TEAM_DIR/health/memory-cap/<role>.calls, one line "<tool_use_id> <oom_kill> <oom>" per call, cut to its last
# 500 lines past 1000 and never deleted. No TEAM_DIR or TEAM_ROLE (not a role's session): nothing to do.
# Limits (stated): the counters are the cap's, shared by every command of the role, so a command running in parallel
# with the one that was stopped gets the line too; a background command's PostToolUse fires at its launch, so a kill
# after that gets no line; nor does a call whose cap does not exist yet at pre (a role's first command with the swap
# bound off), whose cap was made anew while it ran, or whose record the cut removed.
# Wire it at user level (a role's project dir is its working tree, not this clone), matcher Bash; docs/STANDING-RULES.md.
# Seams (tests): TOOL_CAP_SELF_CGROUP (a file to read instead of /proc/self/cgroup), TOOL_CAP_CGROUP_ROOT.
_skip() { cat >/dev/null 2>&1; exit 0; }   # read the payload, so the caller never gets a broken pipe
mode="${1:-}"
case "$mode" in pre|post) ;; *) _skip ;; esac
[ -n "${TEAM_DIR:-}" ] && [ -n "${TEAM_ROLE:-}" ] || _skip
cg=""
while IFS= read -r line; do case "$line" in 0::*) cg="${line#0::}" ;; esac; done < "${TOOL_CAP_SELF_CGROUP:-/proc/self/cgroup}" 2>/dev/null
[ -n "$cg" ] || _skip
root="${TOOL_CAP_CGROUP_ROOT:-/sys/fs/cgroup}"
# The same lookup as tool-cap-swap.sh: the cap is the sibling of claude's cgroup, or above a nested session's.
case "/$cg/" in
  */claude-code-bash/*) cap="$root${cg%%/claude-code-bash*}/claude-code-bash" ;;
  *) cap="$root${cg%/*}/claude-code-bash" ;;
esac
[ -f "$cap/memory.events" ] || _skip
kills=""; ooms=""
while read -r k v; do case "$k" in oom_kill) kills="$v" ;; oom) ooms="$v" ;; esac; done < "$cap/memory.events" 2>/dev/null
[[ "$kills $ooms" =~ ^[0-9]+\ [0-9]+$ ]] || _skip

ev=""; IFS= read -r -d '' ev
# A quote inside a JSON string value is escaped (\"), so these patterns match only real keys.
[[ "$ev" =~ \"tool_name\":\ *\"Bash\" ]] || exit 0
[[ "$ev" =~ \"tool_use_id\":\ *\"([A-Za-z0-9_-]+)\" ]] || exit 0
id="${BASH_REMATCH[1]}"
f="$TEAM_DIR/health/memory-cap/${TEAM_ROLE//[^A-Za-z0-9._-]/-}.calls"
if [ -e "$f" ] || [ -L "$f" ]; then [ -f "$f" ] && [ ! -L "$f" ] || exit 0; fi   # a fifo would block this hook
calls=(); [ -f "$f" ] && mapfile -t calls < "$f" 2>/dev/null

if [ "$mode" = pre ]; then
  [ -d "${f%/*}" ] || mkdir -p "${f%/*}" 2>/dev/null
  if [ "${#calls[@]}" -gt 1000 ]; then
    printf '%s\n' "${calls[@]: -500}" > "$f.tmp.$$" && mv -f "$f.tmp.$$" "$f"
  fi 2>/dev/null
  { printf '%s %s %s\n' "$id" "$kills" "$ooms" >> "$f"; } 2>/dev/null
  exit 0
fi

n=0
for ((i = ${#calls[@]} - 1; i >= 0; i--)); do
  [[ "${calls[i]}" =~ ^"$id "([0-9]+)" "([0-9]+)$ ]] || continue
  [ "$ooms" -gt "${BASH_REMATCH[2]}" ] && n=$((kills - BASH_REMATCH[1]))
  break
done
[ "$n" -gt 0 ] || exit 0

max=""; read -r max < "$cap/memory.max" 2>/dev/null
limit="memory limit"
if [[ "$max" =~ ^[0-9]+$ ]]; then
  if (( max % (1 << 30) == 0 )); then limit="$((max >> 30)) GB memory limit"; else limit="$((max >> 20)) MB memory limit"; fi
fi
event=PostToolUse; [[ "$ev" =~ \"hook_event_name\":\ *\"PostToolUseFailure\" ]] && event=PostToolUseFailure
what="$n processes"; [ "$n" = 1 ] && what="1 process"
printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":"%s"}}\n' "$event" \
  "[memory cap] while this command ran, the kernel stopped $what at the $limit that all commands of this role share. Not a failure of the code under test: run less in parallel or a smaller selection, or ask the orchestrator for a higher limit (config/memory-cap.conf, read when the role starts)."
exit 0
