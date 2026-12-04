#!/usr/bin/env bash
# role-cap-exec.test.sh: bin/role-cap-exec.sh starts a role command in a delegated user scope of its own, in a leaf
# `claude`, with CLAUDE_CODE_TOOL_MEMORY_LIMIT from the one config; the pid never changes (the pane pid stays the role's
# pid); a cap made beside the leaf (as Claude Code makes it) takes a memory.max and already has the swap bound; a
# per-role value; "off", a host without systemd, an unreachable user manager and a refused scope start the command
# uncapped and say so; limits Claude Code would misread are refused; and the role's arguments reach it unchanged
# through systemd-run ($$ and ${NAME} included). Also bin/hooks/tool-cap-swap.sh on a fixture cgroup tree.
# Sections 1-2 and 6-8 need a systemd user manager with the memory controller delegated (a throwaway slice, stopped at
# the end); without one they are reported as SKIP. Nothing reaches the bus: reports go to ROLE_CAP_REPORT_SINK.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
X="${ROLE_CAP_EXEC_UNDER_TEST:-$repo/bin/role-cap-exec.sh}"
H="$repo/bin/hooks/tool-cap-swap.sh"
export NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
unset TMUX DEPLOY_DIR
T=/tmp/role-cap-exec-test
rm -rf /tmp/role-cap-exec-test
mkdir -p /tmp/role-cap-exec-test/team /tmp/role-cap-exec-test/cg
SL="rcet$$"
export TEAM_DIR="$T/team" ROLE_CAP_SLICE="$SL.slice" ROLE_CAP_CONF="$T/conf" ROLE_CAP_REPORT_SINK="$T/report.sink"
fail=0; n=0; skipped=0
ck() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "  ok   $1"; else echo "  FAIL $1 (got '$2', want '$3')"; fail=1; fi; }
_end() {
  XDG_RUNTIME_DIR=/run/user/$(id -u) systemctl --user stop "$SL.slice" >/dev/null 2>&1
  python3 - "$SL" <<'PY'
import os, sys, time
base = f"/sys/fs/cgroup/user.slice/user-{os.getuid()}.slice/user@{os.getuid()}.service/{sys.argv[1]}.slice"
for _ in range(20):
    left = [os.path.join(r, d) for r, ds, _f in os.walk(base, topdown=False) for d in ds]
    for d in left:
        try: os.rmdir(d)
        except OSError: pass
    if not os.path.isdir(base) or not left: break
    time.sleep(0.25)
PY
  rm -rf /tmp/role-cap-exec-test
}
trap _end EXIT; trap 'exit 143' TERM; trap 'exit 130' INT

# probe.sh <tag> <dir> [args...]: what the role command sees. Claude Code's cap is emulated by making claude-code-bash
# beside the leaf.
cat > "$T/probe.sh" <<'SH'
t=$1; o=$2/$t; shift 2
echo "$$" > "$o.pid"; env > "$o.env"; printf '%s\0' "$@" > "$o.argv"
me=$(sed -n 's/^0:://p' /proc/self/cgroup); echo "$me" > "$o.cg"
p=/sys/fs/cgroup${me%/*}
if [ "${me##*/}" = claude ] && mkdir -p "$p/claude-code-bash" 2>/dev/null && echo 256M > "$p/claude-code-bash/memory.max" 2>/dev/null; then
  cat "$p/claude-code-bash/memory.max" > "$o.cap"; else echo none > "$o.cap"; fi
cat "$p/cgroup.subtree_control" > "$o.ctl" 2>/dev/null
cat "$p/claude-code-bash/memory.swap.max" > "$o.swap" 2>/dev/null || echo none > "$o.swap"
SH
launch() { # launch <tag> <role> [VAR=value ...] [-- args...]: start the probe through the launcher from a recorded shell
  local tag=$1 role=$2; shift 2; local envs=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift
  env -u XDG_RUNTIME_DIR ${envs[@]+"${envs[@]}"} bash -c 'echo $$ > "$0/$1.launched"; t=$0; g=$1; x=$2; r=$3; shift 3; exec "$x" "$r" bash "$t/probe.sh" "$g" "$t" "$@"' \
    "$T" "$tag" "$X" "$role" "$@" > "$T/$tag.out" 2>&1
}
val() { sed -n "s/^$2=//p" "$T/$1.env"; }
sink() { cat "$ROLE_CAP_REPORT_SINK" 2>/dev/null || true; }
status_has() { grep -c -- "$2" "$TEAM_DIR/health/memory-cap/$1.status" 2>/dev/null; }

um=0
if [ "$(systemctl --user is-system-running 2>/dev/null)" = running ] || [ "$(systemctl --user is-system-running 2>/dev/null)" = degraded ]; then
  grep -qw memory "/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.subtree_control" 2>/dev/null && um=1
fi

printf 'ROLE_TOOL_MEMORY_LIMIT=4G\nROLE_TOOL_SWAP_LIMIT=512M\nROLE_CAP_HEAVY_ONE=6G\nROLE_SWAP_HEAVY_ONE=1G\n' > "$T/conf"
if [ "$um" = 1 ]; then
  echo "1. a role starts capped: own delegated scope, leaf claude, limit from the config, same pid"
  launch a impl-x
  cg="$(cat "$T/a.cg")"
  ck "the role runs in a leaf named claude" "${cg##*/}" claude
  ck "the leaf's parent is the role's own scope in the slice" "$(case "$cg" in */$SL.slice/team-role-impl-x-*.scope/claude) echo yes;; *) echo "$cg";; esac)" yes
  ck "the pid is the launching shell's pid (the pane pid stays the role's pid)" "$(cat "$T/a.pid")" "$(cat "$T/a.launched")"
  ck "CLAUDE_CODE_TOOL_MEMORY_LIMIT comes from the config" "$(val a CLAUDE_CODE_TOOL_MEMORY_LIMIT)" 4G
  ck "the memory controller is delegated to the scope's children" "$(grep -cw memory "$T/a.ctl")" 1
  ck "a cap beside the leaf takes a memory.max (as Claude Code makes it)" "$(cat "$T/a.cap")" 268435456
  ck "the cap dir has memory.swap.max before claude starts" "$(cat "$T/a.swap")" 536870912
  ck "XDG_RUNTIME_DIR, unset before, is unset for the role" "$(val a XDG_RUNTIME_DIR)" ""
  ck "no launcher variable leaks into the role" "$(grep -c '^ROLE_CAP_\(XDG\|DBUS\)' "$T/a.env")" 0
  ck "the start is recorded as capped, with the swap bound" "$(status_has impl-x ' capped limit=4G swap=512M ')" 1
  ck "the swap limit reaches the role for tool-cap-swap.sh" "$(val a ROLE_TOOL_SWAP_LIMIT)" 512M

  echo "2. per-role values; arguments reach the role unchanged through systemd-run"
  launch b heavy-one
  ck "ROLE_CAP_HEAVY_ONE applies to heavy-one" "$(val b CLAUDE_CODE_TOOL_MEMORY_LIMIT)" 6G
  ck "ROLE_SWAP_HEAVY_ONE applies to heavy-one" "$(cat "$T/b.swap")" 1073741824
  launch b2 impl.dotted
  ck "a role name with a dot is capped; its scope name has the dot as -" \
    "$(val b2 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(case "$(cat "$T/b2.cg")" in */team-role-impl-dotted-*.scope/claude) echo yes;; *) cat "$T/b2.cg";; esac)" "4G yes"
  arg='[a ${HOME} b $$ c $(id) d ${TEAM_DIR}]'
  launch b3 impl-args -- "$arg" "--append-system-prompt" 'rule: $ORCH_HOME/bin and ${X:-y}'
  ck "\${NAME}, \$\$ and \$(...) in an argument arrive as written" "$(tr '\0' '|' < "$T/b3.argv")" "$arg|--append-system-prompt|rule: \$ORCH_HOME/bin and \${X:-y}|"
  # The reason for --expand-environment=no, measured on this host's systemd-run (systemd 259 rewrote both forms).
  raw="$(XDG_RUNTIME_DIR=/run/user/$(id -u) systemd-run --user --scope --quiet --slice="$SL.slice" -- printf '%s' 'x ${HOME} $$' 2>/dev/null)"
  if [ -n "$raw" ] && [ "$raw" != 'x ${HOME} $$' ]; then
    echo "  note this host's systemd-run without --expand-environment=no turned 'x \${HOME} \$\$' into '$raw'"
  else
    echo "  note this host's systemd-run left 'x \${HOME} \$\$' alone without the option (older or newer systemd)"
  fi
else
  echo "SKIP: sections 1, 2 and 6-8: no systemd user manager with the memory controller delegated"
  skipped=1
fi

echo "3. off: the command starts directly, uncapped, and says so"
printf 'ROLE_TOOL_MEMORY_LIMIT=off\n' > "$T/conf"
launch c impl-y
ck "no limit variable" "$(val c CLAUDE_CODE_TOOL_MEMORY_LIMIT)" ""
ck "no role scope (not in the slice)" "$(case "$(cat "$T/c.cg")" in *$SL.slice*) echo inslice;; *) echo direct;; esac)" direct
ck "same pid" "$(cat "$T/c.pid")" "$(cat "$T/c.launched")"
ck "recorded as uncapped on purpose" "$(status_has impl-y "UNCAPPED: limit 'off' .* (off on purpose)")" 1
ck "a deliberate off is not reported" "$(sink | grep -c 'impl-y')" 0

echo "4. no systemd on the host: uncapped, recorded, not reported"
printf 'ROLE_TOOL_MEMORY_LIMIT=4G\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"
launch d impl-z ROLE_CAP_SYSTEMD_RUN="$T/no-such-systemd-run"
ck "the command ran, same pid" "$(cat "$T/d.pid" 2>/dev/null)" "$(cat "$T/d.launched")"
ck "no limit variable" "$(val d CLAUDE_CODE_TOOL_MEMORY_LIMIT)" ""
ck "recorded" "$(status_has impl-z 'UNCAPPED: no systemd-run or systemctl')" 1
ck "not reported" "$(sink | grep -c 'impl-z')" 0

echo "5. the user manager cannot be reached, or refuses the scope: uncapped, recorded and reported"
printf '#!/usr/bin/env bash\necho offline\nexit 1\n' > "$T/sctl-off"; chmod +x "$T/sctl-off"
printf '#!/usr/bin/env bash\necho running\n' > "$T/sctl-on"; chmod +x "$T/sctl-on"
printf '#!/usr/bin/env bash\necho "Failed to start transient scope unit: Unit x.scope already exists." >&2\nexit 1\n' > "$T/srun-fail"
chmod +x "$T/srun-fail"
launch e impl-w ROLE_CAP_SYSTEMCTL="$T/sctl-off" ROLE_CAP_SYSTEMD_RUN="$T/srun-fail"
ck "unreachable: the command ran, no limit variable" "$(cat "$T/e.pid") $(val e CLAUDE_CODE_TOOL_MEMORY_LIMIT)" "$(cat "$T/e.launched") "
ck "unreachable: recorded and reported" "$(status_has impl-w 'UNCAPPED: user manager of uid') $(grep -c '^status: role-cap: impl-w started UNCAPPED: user manager' "$ROLE_CAP_REPORT_SINK")" "1 1"
launch f impl-v ROLE_CAP_SYSTEMCTL="$T/sctl-on" ROLE_CAP_SYSTEMD_RUN="$T/srun-fail"
ck "refused scope: the command ran (exec, same pid), no limit variable" "$(cat "$T/f.pid") $(val f CLAUDE_CODE_TOOL_MEMORY_LIMIT)" "$(cat "$T/f.launched") "
ck "refused scope: recorded with systemd-run's reason, reported once" \
  "$(status_has impl-v 'UNCAPPED: systemd-run refused a scope: Failed to start transient scope unit') $(grep -c '^status: role-cap: impl-v started UNCAPPED: systemd-run refused' "$ROLE_CAP_REPORT_SINK")" "1 1"

if [ "$um" = 1 ]; then
  echo "6. limits the launcher must not pass to Claude Code (\"4 GB\" would be read as 4 bytes: every command ENOMEM)"
  : > "$ROLE_CAP_REPORT_SINK"
  printf 'ROLE_TOOL_MEMORY_LIMIT="4 GB"\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"; launch h1 impl-sp
  ck "\"4 GB\": uncapped, reported as not a size" "$(val h1 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(grep -c "impl-sp started UNCAPPED: limit '4 GB' .* is not a size" "$ROLE_CAP_REPORT_SINK")" " 1"
  printf 'ROLE_TOOL_MEMORY_LIMIT=4096\n' > "$T/conf"; launch h2 impl-by
  ck "4096 (bytes to Claude Code): below the floor" "$(val h2 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(grep -c "impl-by started UNCAPPED: limit '4096' .* below the floor 64M" "$ROLE_CAP_REPORT_SINK")" " 1"
  printf 'ROLE_TOOL_MEMORY_LIMIT=64M\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"; launch h3 impl-64
  ck "64M: at the floor, capped" "$(val h3 CLAUDE_CODE_TOOL_MEMORY_LIMIT)" 64M
  printf 'ROLE_TOOL_MEMORY_LIMIT=0.5GiB\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"; launch h4 impl-half
  ck "0.5GiB (Claude Code's syntax): capped" "$(val h4 CLAUDE_CODE_TOOL_MEMORY_LIMIT)" 0.5GiB
  printf 'ROLE_TOOL_MEMORY_LIMIT=4G\nROLE_TOOL_SWAP_LIMIT=512MB\n' > "$T/conf"; launch h5 impl-sw
  ck "swap \"512MB\": capped with the default swap bound 512M, reported" \
    "$(val h5 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(cat "$T/h5.swap") $(grep -c "impl-sw swap limit '512MB' .* default swap 512M" "$ROLE_CAP_REPORT_SINK")" "4G 536870912 1"
  printf 'ROLE_TOOL_MEMORY_LIMIT=4G\n' > "$T/conf"; launch h6 impl-ns
  ck "swap not set: the default bound, reported" "$(cat "$T/h6.swap") $(grep -c "impl-ns swap limit '' .* is not set" "$ROLE_CAP_REPORT_SINK")" "536870912 1"
  printf 'ROLE_TOOL_MEMORY_LIMIT=4G\nROLE_TOOL_SWAP_LIMIT=off\n' > "$T/conf"; launch h7 impl-so
  ck "swap off: capped, no swap bound written, not reported" "$(val h7 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(val h7 ROLE_TOOL_SWAP_LIMIT)|$(cat "$T/h7.swap") $(grep -c impl-so "$ROLE_CAP_REPORT_SINK")" "4G |max 0"
  printf 'ROLE_TOOL_MEMORY_LIMIT=900T\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"; launch h8 impl-big
  ck "a limit above the host's memory: the default 4G, reported" "$(val h8 CLAUDE_CODE_TOOL_MEMORY_LIMIT) $(grep -c "impl-big limit '900T' .* above the host's memory" "$ROLE_CAP_REPORT_SINK")" "4G 1"

  echo "7. a capped role's command that starts another role does not hand it its own cap"
  printf 'ROLE_TOOL_MEMORY_LIMIT=off\n' > "$T/conf"
  launch i impl-child CLAUDE_CODE_TOOL_MEMORY_LIMIT=4G ROLE_TOOL_SWAP_LIMIT=512M
  ck "an inherited limit does not survive an off start" "$(val i CLAUDE_CODE_TOOL_MEMORY_LIMIT)|$(val i ROLE_TOOL_SWAP_LIMIT)" "|"

  echo "8. two starts of one role in the same second get two scopes"
  printf 'ROLE_TOOL_MEMORY_LIMIT=4G\nROLE_TOOL_SWAP_LIMIT=512M\n' > "$T/conf"
  launch g1 same-role & launch g2 same-role; wait
  ck "two different scopes" "$([ -s "$T/g1.cg" ] && [ -s "$T/g2.cg" ] && [ "$(cat "$T/g1.cg")" != "$(cat "$T/g2.cg")" ] && echo two || cat "$T/g1.cg" "$T/g2.cg" 2>/dev/null | tr '\n' ' ')" two
fi

echo "9. tool-cap-swap.sh puts the swap bound back on a cap made anew"
mkdir -p "$T/cg/s.scope/claude" "$T/cg/s.scope/claude-code-bash"
printf '0::/s.scope/claude\n' > "$T/self.cg"
echo max > "$T/cg/s.scope/claude-code-bash/memory.swap.max"
hk() { printf '{"tool_name":"Bash"}' | env TOOL_CAP_SELF_CGROUP="$T/self.cg" TOOL_CAP_CGROUP_ROOT="$T/cg" "$@" bash "$H"; echo "rc=$?"; }
ck "a cap with swap max gets the bound; the hook prints nothing and exits 0" "$(hk ROLE_TOOL_SWAP_LIMIT=512M) $(cat "$T/cg/s.scope/claude-code-bash/memory.swap.max")" "rc=0 536870912"
echo 1 > "$T/cg/s.scope/claude-code-bash/memory.swap.max"
ck "no ROLE_TOOL_SWAP_LIMIT (an uncapped or swap-off role): nothing written" "$(hk ROLE_TOOL_SWAP_LIMIT=) $(cat "$T/cg/s.scope/claude-code-bash/memory.swap.max")" "rc=0 1"
ck "an odd value: nothing written" "$(hk ROLE_TOOL_SWAP_LIMIT='5 G') $(cat "$T/cg/s.scope/claude-code-bash/memory.swap.max")" "rc=0 1"
printf '0::/s.scope/claude-code-bash\n' > "$T/self.cg"
ck "run from inside the cap: the same cap is found" "$(hk ROLE_TOOL_SWAP_LIMIT=1G) $(cat "$T/cg/s.scope/claude-code-bash/memory.swap.max")" "rc=0 1073741824"
printf '0::/other.scope/claude\n' > "$T/self.cg"
ck "no cap beside this process: nothing, exit 0" "$(hk ROLE_TOOL_SWAP_LIMIT=512M)" "rc=0"

echo "role-cap-exec.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)$([ "$skipped" = 1 ] && echo ', real-scope sections skipped')"
exit "$fail"
