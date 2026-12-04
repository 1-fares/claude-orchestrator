#!/usr/bin/env bash
# PreToolUse(Bash) hook: put the swap bound of the role's command memory cap back before a command runs.
# bin/role-cap-exec.sh starts a role under Claude Code's command cap (CLAUDE_CODE_TOOL_MEMORY_LIMIT; the cgroup
# `claude-code-bash` beside the role's own) and writes memory.swap.max there before claude starts, because Claude Code
# sets memory.max only. If Claude Code makes that cgroup anew, the swap bound is gone and a runaway spills into the
# host's swap; this hook writes ROLE_TOOL_SWAP_LIMIT again when the value there differs.
# Cost: bash builtins and one read on the common path. Never blocks: always exit 0, prints nothing.
# Wire it at user level (a role's project dir is its working tree, not this clone), on PreToolUse with matcher Bash.
# Seams (tests): TOOL_CAP_SELF_CGROUP (a file to read instead of /proc/self/cgroup), TOOL_CAP_CGROUP_ROOT.
cat >/dev/null 2>&1   # the hook payload is not needed; read it so the caller never gets a broken pipe
[[ "${ROLE_TOOL_SWAP_LIMIT:-}" =~ ^[0-9]+[KMGT]?$ ]] || exit 0
cg=""
while IFS= read -r line; do case "$line" in 0::*) cg="${line#0::}" ;; esac; done < "${TOOL_CAP_SELF_CGROUP:-/proc/self/cgroup}" 2>/dev/null
[ -n "$cg" ] || exit 0
root="${TOOL_CAP_CGROUP_ROOT:-/sys/fs/cgroup}"
# The hook runs in claude's own cgroup (the leaf `claude`); the cap is its sibling. A hook run from inside the cap
# (a nested session) finds the cap above itself.
case "/$cg/" in
  */claude-code-bash/*) cap="$root${cg%%/claude-code-bash*}/claude-code-bash" ;;
  *) cap="$root${cg%/*}/claude-code-bash" ;;
esac
[ -f "$cap/memory.swap.max" ] || exit 0
want="$ROLE_TOOL_SWAP_LIMIT"; n=$((10#${want%[KMGT]}))   # 10#: a leading zero is decimal, not octal
case "$want" in *K) n=$((n<<10)) ;; *M) n=$((n<<20)) ;; *G) n=$((n<<30)) ;; *T) n=$((n<<40)) ;; esac
have=""; read -r have < "$cap/memory.swap.max" 2>/dev/null
[ "$have" = "$n" ] || printf '%s\n' "$n" > "$cap/memory.swap.max" 2>/dev/null
exit 0
