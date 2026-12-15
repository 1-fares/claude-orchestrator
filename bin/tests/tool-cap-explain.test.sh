#!/usr/bin/env bash
# tool-cap-explain.test.sh: bin/hooks/tool-cap-explain.sh adds one plain line to a Bash result when the kernel stopped a
# process at the role's command memory cap while the command ran, and nothing for an exit 137 from a kill -9, for a kill
# during an earlier command, for a kill by a limit above the cap, without a cap, for another tool, or outside a role's
# session. The hook always exits 0.
# Part 1 is real: bin/role-cap-exec.sh starts a stand-in role in a throwaway slice (cap 128M, no swap), which runs the
# hook from its own cgroup and 300 MB allocations inside the cap. It needs a systemd user manager with the memory
# controller delegated; without one it is reported as SKIP. Part 2 uses a fixture cgroup tree.
# HOOK_UNDER_TEST=<file> runs another hook (the red run).
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
H="${HOOK_UNDER_TEST:-$repo/bin/hooks/tool-cap-explain.sh}"
export NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
unset TMUX DEPLOY_DIR TOOL_CAP_SELF_CGROUP TOOL_CAP_CGROUP_ROOT
rm -rf /tmp/orch-test-tool-cap-explain
mkdir /tmp/orch-test-tool-cap-explain || { echo "ABORT: cannot create the scratch dir"; exit 2; }
T=/tmp/orch-test-tool-cap-explain
SL="tcxt$$"
export TEAM_DIR="$T/team" TEAM_ROLE=worker1
mkdir -p "$TEAM_DIR"
REC="$TEAM_DIR/health/memory-cap/worker1.calls"
fail=0; n=0; skipped=""
ck() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (got '$2', want '$3')"; fail=1; fi; }
_end() {
  XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" systemctl --user stop "$SL.slice" >/dev/null 2>&1
  rm -rf /tmp/orch-test-tool-cap-explain
}
trap _end EXIT; trap 'exit 143' TERM; trap 'exit 130' INT
# ctx: the hook's answer on stdin -> "<event>|<text>", or "none" when there is no answer, or "bad" when it is not JSON
ctx() { python3 -c 'import json, sys
t = sys.stdin.read().strip()
try: d = json.loads(t)["hookSpecificOutput"] if t else None
except Exception: print("bad"); sys.exit()
print(d["hookEventName"] + "|" + d["additionalContext"] if d else "none")'; }

echo "1. real kills in a real cap"
# role.sh runs as the role's claude, in the leaf cgroup `claude` of its scope: hooks from here, commands in the cap.
cat > "$T/role.sh" <<'SH'
T=$1; H=$2
me=$(sed -n 's/^0:://p' /proc/self/cgroup); scope=/sys/fs/cgroup${me%/*}; cap=$scope/claude-code-bash
[ "${me##*/}" = claude ] && mkdir -p "$cap" && echo 128M > "$cap/memory.max" && echo 0 > "$cap/memory.swap.max" || { echo no > "$T/real"; exit 0; }
echo yes > "$T/real"
hook() {  # <cell> <pre|post> <tool_use_id> <event> [tool]
  printf '{"session_id":"s1","hook_event_name":"%s","tool_name":"%s","tool_input":{"command":"x"},"tool_use_id":"%s"}' "$4" "${5:-Bash}" "$3" |
    bash "$H" "$2" > "$T/$1.$2" 2>"$T/$1.err"; echo "$?" >> "$T/rcs"
}
incap() { bash -c 'echo $$ > "$0/cgroup.procs"; eval "$1"' "$cap" "$2"; echo "$?" > "$T/$1.rc"; }
ALLOC='python3 -c "b = bytearray(b\"x\" * (300 << 20))"'
hook oom pre t1 PreToolUse; incap oom "$ALLOC"; hook oom post t1 PostToolUseFailure
hook kill9 pre t2 PreToolUse; incap kill9 'sleep 30 & kill -9 $!; wait $!'; hook kill9 post t2 PostToolUseFailure
hook ok pre t3 PreToolUse; incap ok "$ALLOC; true"; hook ok post t3 PostToolUse
hook other pre t4 PreToolUse Read; incap other "$ALLOC"; hook other post t4 PostToolUse Read
incap nopre "$ALLOC"; hook nopre post t5 PostToolUseFailure
hook para pre t6 PreToolUse; hook parb pre t7 PreToolUse; incap para "$ALLOC"
hook para post t6 PostToolUseFailure; hook parb post t7 PostToolUseFailure
# a limit above the cap: the scope gets 100M, the cap 1G
echo 1G > "$cap/memory.max"; echo 0 > "$scope/memory.swap.max"; echo 100M > "$scope/memory.max"
hook above pre t8 PreToolUse; grep -E '^oom(_kill)? ' "$cap/memory.events" | tr '\n' ' ' > "$T/above.ev0"
incap above "$ALLOC"; grep -E '^oom(_kill)? ' "$cap/memory.events" | tr '\n' ' ' > "$T/above.ev1"
hook above post t8 PostToolUseFailure
SH
printf 'ROLE_TOOL_MEMORY_LIMIT=128M\nROLE_TOOL_SWAP_LIMIT=0\n' > "$T/conf"
ROLE_CAP_CONF="$T/conf" ROLE_CAP_SLICE="$SL.slice" ROLE_CAP_REPORT_SINK="$T/report.sink" \
  timeout 120 "$repo/bin/role-cap-exec.sh" worker1 bash "$T/role.sh" "$T" "$H" > "$T/role.out" 2>&1
if [ "$(cat "$T/real" 2>/dev/null)" = yes ]; then
  ck "precondition: the allocation is stopped at the cap (exit 137)" "$(cat "$T/oom.rc")" 137
  c="$(ctx < "$T/oom.post")"
  ck "a kill at the cap during the command: the line, as PostToolUseFailure, with the limit and the count" \
    "${c%% that all commands*}" "PostToolUseFailure|[memory cap] while this command ran, the kernel stopped 1 process at the 128 MB memory limit"
  ck "precondition: the kill -9 gives exit 137 too" "$(cat "$T/kill9.rc")" 137
  ck "a kill -9, and a kill at the cap during the command before: no line" "$(ctx < "$T/kill9.post")" none
  ck "a kill inside a command that then succeeds: the line, as PostToolUse" "$(cat "$T/ok.rc") $(ctx < "$T/ok.post" | cut -d'|' -f1)" "0 PostToolUse"
  ck "another tool: no line" "$(ctx < "$T/other.post")" none
  ck "no PreToolUse record: no line" "$(ctx < "$T/nopre.post")" none
  ck "two calls in parallel around one kill: each gets the line" \
    "$(ctx < "$T/para.post" | grep -c 'stopped 1 process ') $(ctx < "$T/parb.post" | grep -c 'stopped 1 process ')" "1 1"
  read -r _ o0 _ k0 < "$T/above.ev0"; read -r _ o1 _ k1 < "$T/above.ev1"
  ck "precondition: a limit above the cap stops the allocation (exit 137), the cap's oom_kill rises, its oom does not" \
    "$(cat "$T/above.rc") $((k1 - k0)) $((o1 - o0))" "137 1 0"
  ck "a kill by a limit above the cap: no line" "$(ctx < "$T/above.post")" none
  ck "every hook call exits 0, prints nothing at pre and nothing on stderr" \
    "$(sort -u "$T/rcs") $(cat "$T"/*.pre "$T"/*.err | wc -c)" "0 0"
else
  skipped=1; echo "  SKIP: no delegated user scope here ($(tail -1 "$TEAM_DIR/health/memory-cap/worker1.status" 2>/dev/null))"
fi

echo "2. fixture cgroup tree"
rm -rf /tmp/orch-test-tool-cap-explain/team
C="$T/cg/s.scope/claude-code-bash"; mkdir -p "$T/cg/s.scope/claude" "$C" "$TEAM_DIR"
printf '0::/s.scope/claude\n' > "$T/self.cg"; echo 4294967296 > "$C/memory.max"
ev() { printf 'low 0\nhigh 0\nmax 9\noom %s\noom_kill %s\noom_group_kill 0\n' "$1" "$2" > "$C/memory.events"; }
P='{"session_id":"s","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"x"},"tool_use_id":"%s"}'
# hk <pre|post> <tool_use_id> [VAR=value...]: one hook call; its output goes to $T/out, rc and stderr size to $T/rc
hk() { local m=$1 id=$2; shift 2
  printf "$P" "$id" | env TOOL_CAP_SELF_CGROUP="$T/self.cg" TOOL_CAP_CGROUP_ROOT="$T/cg" "$@" timeout 5 bash "$H" "$m" > "$T/out" 2>"$T/err"
  echo "$? $(wc -c < "$T/err")" > "$T/rc"; }
out() { ctx < "$T/out"; }

ev 0 0; hk pre a
ck "pre records the call and both counters, prints nothing, exits 0" "$(cat "$REC") $(out) $(cat "$T/rc")" "a 0 0 none 0 0"
hk post a; ck "post without a kill: no line" "$(out) $(cat "$T/rc")" "none 0 0"
hk pre b; ev 1 3; hk post b
ck "three kills at a 4 GB cap: the count and the limit" "$(out | grep -c 'the kernel stopped 3 processes at the 4 GB memory limit')" 1
ck "the line says what to do" "$(out | grep -c 'run less in parallel .*config/memory-cap.conf')" 1
hk pre c; echo max > "$C/memory.max"; ev 2 4; hk post c
ck "a cap without a readable size: the line without a size" "$(out | grep -c 'stopped 1 process at the memory limit')" 1
ev 1 1; hk pre d; ev 1 2; hk post d; ck "oom_kill rose, the cap's own oom did not: no line" "$(out)" none
ev 5 5; hk pre e; ev 0 0; hk post e; ck "the cap was made anew during the command (counters back to 0): no line" "$(out)" none
ev 0 0; hk pre f; printf 'oom_kill 3\n' > "$C/memory.events"; hk post f; ck "no oom counter to read at post: no line" "$(out) $(cat "$T/rc")" "none 0 0"
hk pre g; ck "nor is a call recorded without it" "$(grep -c '^g ' "$REC")" 0
ev 0 0; printf 'h 0\n' >> "$REC"; ev 1 1; hk post h; ck "a cut record line: no line" "$(out) $(cat "$T/rc")" "none 0 0"
ev 0 0; hk pre i; printf 'i2 0 0\nxi 0 0\n' >> "$REC"; ev 1 1; hk post i; ck "the record is found by the whole id, later lines in between" "$(out | cut -d'|' -f1)" PostToolUse
ev 0 0
printf '{"tool_name":"Bash","tool_input":{"command":"echo \\"tool_use_id\\":\\"zz\\""},"tool_use_id":"j"}' |
  env TOOL_CAP_SELF_CGROUP="$T/self.cg" TOOL_CAP_CGROUP_ROOT="$T/cg" bash "$H" pre > "$T/out" 2>&1
ck "a key quoted inside the command text is not read as the key" "$(tail -1 "$REC") $(out)" "j 0 0 none"
printf 'not json' | env TOOL_CAP_SELF_CGROUP="$T/self.cg" TOOL_CAP_CGROUP_ROOT="$T/cg" bash "$H" post > "$T/out" 2>&1; rc=$?
ck "a payload that is not JSON: nothing, exit 0" "$rc $(out)" "0 none"
printf '0::/s.scope/claude-code-bash\n' > "$T/self.cg"; hk pre k; ev 1 1; hk post k
ck "run from inside the cap (a nested session): the same cap is found" "$(out | cut -d'|' -f1)" PostToolUse
printf '0::/s.scope/claude\n' > "$T/self.cg"

n0="$(wc -l < "$REC")"
printf '0::/other.scope/claude\n' > "$T/self.cg"; hk pre l; a="$(out) $(cat "$T/rc")"; printf '0::/s.scope/claude\n' > "$T/self.cg"
hk pre m TEAM_ROLE=; a="$a, $(out) $(cat "$T/rc")"; hk pre o TEAM_DIR=; a="$a, $(out) $(cat "$T/rc")"; hk both p; a="$a, $(out) $(cat "$T/rc")"
ck "no cap beside the hook, no TEAM_ROLE, no TEAM_DIR, an unknown mode: nothing recorded, nothing printed, exit 0" \
  "$a; $(($(wc -l < "$REC") - n0))" "none 0 0, none 0 0, none 0 0, none 0 0; 0"
hk pre q TEAM_ROLE='a/../b c'; ck "a role name cannot leave the directory" "$(cat "$TEAM_DIR/health/memory-cap/a-..-b-c.calls")" "q 1 1"

seq -f 'x%g 0 0' 1 1001 > "$REC"; hk pre r
ck "past 1000 lines the record is cut to its last 500, then the call is added" "$(wc -l < "$REC") $(head -1 "$REC") $(tail -1 "$REC")" "501 x502 0 0 r 1 1"
ck "and no temporary file is left" "$(ls "$TEAM_DIR/health/memory-cap" | grep -c 'tmp')" 0
mkfifo "$TEAM_DIR/health/memory-cap/fifo.calls"; ln -s "$T/outside" "$TEAM_DIR/health/memory-cap/link.calls"
hk pre s TEAM_ROLE=fifo; a="$(cat "$T/rc")"; hk pre s TEAM_ROLE=link; a="$a, $(cat "$T/rc")"
ck "a record that is a fifo or a symlink: no hang, nothing written, exit 0" "$a $([ -e "$T/outside" ] && echo written || echo none)" "0 0, 0 0 none"
mkdir -p "$T/ro"; chmod 555 "$T/ro"; hk pre t TEAM_DIR="$T/ro"
ck "a record that cannot be written: nothing on stderr, exit 0" "$(out) $(cat "$T/rc")" "none 0 0"
chmod 755 "$T/ro"

echo "tool-cap-explain.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)${skipped:+, real-cap section skipped}"
exit "$fail"
