#!/usr/bin/env bash
# role-cap-exec.sh <role> <claude command...>: start a role's Claude Code so that every command it runs sits under a
# kernel memory limit of its own, and nothing else does. The launchers (bin/lib/team-spawn.sh start_one,
# bin/start-orchestrator.sh, bin/communicator.sh) exec it in front of claude.
#
# Why: one runaway command in one role (a test that forks without bound, a build that eats every gigabyte) can take
# the whole host and every other role with it. Claude Code has the cap built in: with CLAUDE_CODE_TOOL_MEMORY_LIMIT set
# it runs every Bash command of the session (background ones and those of its subagents too) in a cgroup called
# `claude-code-bash` with that memory.max. It creates that cgroup in the PARENT directory of its own cgroup and needs
# that directory writable; a session in a root-owned system scope gets EACCES and runs with no limit at all. So each
# role gets a delegated scope of the user manager (team-roles.slice/team-role-<role>-<time>-<pid>.scope, owned by the
# user), and claude moves into a leaf `claude` inside it: the cap is then <scope>/claude-code-bash, one per role.
# claude itself, its hooks, its MCP servers and tmux stay outside the cap: a command that hits it is killed, the role
# keeps running.
# Claude Code sets memory.max only and leaves memory.swap.max at max, so a runaway would spill into the host's swap
# instead of being stopped: the cap directory is made here first with memory.swap.max (ROLE_TOOL_SWAP_LIMIT), and
# bin/hooks/tool-cap-swap.sh puts it back before every Bash command if Claude Code made the cap anew without it.
# The pid does not change (systemd-run --scope and this script both exec), so the pane pid stays the claude pid that
# teardown signals.
#
# systemd-run REWRITES THE COMMAND IT EXECS unless told not to: systemd 259 expanded ${NAME} and $$ in the command line,
# and that command line carries the role's start prompt and its role file (--append-system-prompt), which hold
# $ORCH_HOME, ${TEAM_DIR} and $$ as text. Measured: '[a ${HOME} b $$ c $(id) d]' arrived as '[a /home/<user> b $ c
# $(id) d]'. So both the probe and the real start pass --expand-environment=no; a systemd-run without that option fails
# the probe and the role starts uncapped (recorded), never with its prompt rewritten.
#
# Fail-open: whenever the cap cannot be set up, claude starts uncapped, the reason goes to
# $TEAM_DIR/health/memory-cap/<role>.status and, except for a deliberate "off" or a host with no systemd at all, one
# bus line to the orchestrator.
# Config: memory-cap.conf, the deployment's copy ($ORCH_HOME/${DEPLOY_DIR:-local}/memory-cap.conf) if there is one, else
# config/memory-cap.conf (ROLE_CAP_CONF overrides). The limit must be a size of at least 64M: a bare number is bytes to
# Claude Code, so "4096" would fail every command.
# Seams (tests): ROLE_CAP_CONF, ROLE_CAP_SLICE, ROLE_CAP_SYSTEMD_RUN, ROLE_CAP_SYSTEMCTL, ROLE_CAP_REPORT_SINK,
# ROLE_CAP_MEMINFO, ROLE_CAP_CGROUP_ROOT.
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -n "${ROLE_CAP_CONF:-}" ]; then CONF="$ROLE_CAP_CONF"
elif [ -e "$repo/${DEPLOY_DIR:-local}/memory-cap.conf" ]; then CONF="$repo/${DEPLOY_DIR:-local}/memory-cap.conf"
else CONF="$repo/config/memory-cap.conf"; fi
UID_="$(id -u)"
_status() {  # one line per start, newest last; the file name keeps only [A-Za-z0-9._-] of the role name
  local d="${TEAM_DIR:-}" f; [ -n "$d" ] || return 0
  f="$(printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '-')"
  mkdir -p "$d/health/memory-cap" 2>/dev/null &&
    printf '%s %s\n' "$(date -u +%FT%TZ)" "$2" >> "$d/health/memory-cap/$f.status" 2>/dev/null
  return 0
}
_report() {  # _report <role> <status text> <bus text>: record and report (never blocks the start)
  _status "$1" "$2"
  if [ -n "${ROLE_CAP_REPORT_SINK:-}" ]; then   # tests: the line goes to this file, never the bus
    printf '%s\n' "$3" >> "$ROLE_CAP_REPORT_SINK" 2>/dev/null
  else
    timeout 40 python3 "$repo/bin/bus-send.py" --name role-cap --to orchestrator --text "$3" \
      >/dev/null 2>&1 </dev/null &
    disown 2>/dev/null || true
  fi
  return 0
}
_uncapped() {  # _uncapped <role> <reason>: record and report; the caller then execs uncapped
  _report "$1" "UNCAPPED: $2" \
    "status: role-cap: $1 started UNCAPPED: $2 (bin/role-cap-exec.sh; the role runs, its commands have no memory cap)"
}
_valid_size() { [[ "$1" =~ ^[0-9]+[KMGT]?$ ]]; }
_valid_limit() { [[ "$1" =~ ^[0-9]+(\.[0-9]+)?[kmgtKMGT]?([iI]?[bB])?$ ]]; }   # what Claude Code's own parser takes
_bytes() {  # a valid size in bytes (K/M/G/T as powers of 1024); a bare number is bytes, as Claude Code reads it
  [[ "$1" =~ ^([0-9]+(\.[0-9]+)?)([kmgtKMGT]?) ]] || return 1
  local e=0; case "${BASH_REMATCH[3]}" in [kK]) e=1;; [mM]) e=2;; [gG]) e=3;; [tT]) e=4;; esac
  awk -v n="${BASH_REMATCH[1]}" -v e="$e" 'BEGIN { printf "%.0f\n", n * 1024 ^ e }'
}
_lt() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a + 0 < b + 0) }'; }   # sizes compared as numbers, any length
FLOOR="${ROLE_TOOL_MEMORY_FLOOR:-64M}"   # below this every command fails to start (ENOMEM at spawn): refused
LIMIT_DEFAULT=4G    # a limit above the host's memory (or too long to read) is reported and gets this one
SWAP_DEFAULT=512M   # an empty or unusable swap value is reported and gets this bound; only "off" means none
MEMTOTAL="$(awk '/^MemTotal:/ { printf "%.0f\n", $2 * 1024 }' "${ROLE_CAP_MEMINFO:-/proc/meminfo}" 2>/dev/null)"

if [ "${1:-}" = "--inner" ]; then
  # Inside the new scope: move into the leaf `claude`, delegate the memory controller to the scope's children, make
  # the cap directory with its swap bound, then exec the role command (same pid).
  shift; role=$1; shift
  [ "${ROLE_CAP_XDG_WAS_UNSET:-}" = 1 ] && unset XDG_RUNTIME_DIR
  [ "${ROLE_CAP_DBUS_WAS_UNSET:-}" = 1 ] && unset DBUS_SESSION_BUS_ADDRESS
  unset ROLE_CAP_XDG_WAS_UNSET ROLE_CAP_DBUS_WAS_UNSET
  own="$(sed -n 's/^0:://p' /proc/self/cgroup)"; scope="${ROLE_CAP_CGROUP_ROOT:-/sys/fs/cgroup}$own"
  if mkdir -p "$scope/claude" 2>/dev/null && echo $$ > "$scope/claude/cgroup.procs" 2>/dev/null; then
    echo "+memory +pids" > "$scope/cgroup.subtree_control" 2>/dev/null
    if grep -qw memory "$scope/cgroup.subtree_control" 2>/dev/null; then
      cap="$scope/claude-code-bash"; swap="${ROLE_TOOL_SWAP_LIMIT:-}"
      if [ -z "$swap" ]; then sw="swap unbounded (ROLE_TOOL_SWAP_LIMIT=off)"
      elif mkdir -p "$cap" 2>/dev/null && echo "$swap" > "$cap/memory.swap.max" 2>/dev/null; then sw="swap=$swap"
      else sw="swap NOT BOUNDED (cannot write $cap/memory.swap.max; tool-cap-swap.sh retries per command)"; fi
      _status "$role" "capped limit=$CLAUDE_CODE_TOOL_MEMORY_LIMIT $sw cap=$cap claude=$scope/claude"
    else
      unset CLAUDE_CODE_TOOL_MEMORY_LIMIT ROLE_TOOL_SWAP_LIMIT
      _uncapped "$role" "memory controller not delegated in $scope"
    fi
  else
    unset CLAUDE_CODE_TOOL_MEMORY_LIMIT ROLE_TOOL_SWAP_LIMIT
    _uncapped "$role" "cannot make the claude leaf in $scope"
  fi
  exec "$@"
fi

role=${1:?usage: role-cap-exec.sh <role> <command...>}; shift
[ $# -gt 0 ] || { echo "role-cap-exec.sh: no command" >&2; exit 64; }
# A role name as a variable or unit name keeps only [A-Za-z0-9]; the rest becomes _ (variable) or - (unit).
key="$(printf '%s' "$role" | tr 'a-z' 'A-Z' | tr -c 'A-Z0-9' '_')"
urole="$(printf '%s' "$role" | tr -c 'A-Za-z0-9-' '-')"
limit=""; swap=""
if [ -r "$CONF" ]; then
  # One value per line, so a value with a space in it stays whole (and is then refused), never cut at the space.
  # Only the config decides: a value inherited from a capped parent role is never a fallback.
  vals="$(m="ROLE_CAP_$key"; s="ROLE_SWAP_$key"; unset ROLE_TOOL_MEMORY_LIMIT ROLE_TOOL_SWAP_LIMIT "$m" "$s"
          . "$CONF" >/dev/null 2>&1; m="ROLE_CAP_$key"; s="ROLE_SWAP_$key"
          printf '%s\n%s\n' "${!m:-${ROLE_TOOL_MEMORY_LIMIT:-}}" "${!s:-${ROLE_TOOL_SWAP_LIMIT:-}}")"
  { IFS= read -r limit; IFS= read -r swap; } <<< "$vals"
fi
# A role started from a capped role's command inherits both: no uncapped start below may pass them on.
unset ROLE_TOOL_SWAP_LIMIT CLAUDE_CODE_TOOL_MEMORY_LIMIT
case "$limit" in
  off|none|0) _status "$role" "UNCAPPED: limit '$limit' in $CONF (off on purpose)"; exec "$@" ;;
  "") _uncapped "$role" "no limit set in $CONF"; exec "$@" ;;
esac
_valid_limit "$limit" || { _uncapped "$role" "limit '$limit' in $CONF is not a size like 4G or 4GiB"; exec "$@"; }
if _lt "$(_bytes "$limit")" "$(_bytes "$FLOOR")"; then
  _uncapped "$role" "limit '$limit' in $CONF is below the floor $FLOOR (a bare number is bytes)"; exec "$@"
fi
if [ "${#limit}" -gt 15 ] || { [ -n "$MEMTOTAL" ] && _lt "$MEMTOTAL" "$(_bytes "$limit")"; }; then
  _report "$role" "limit '$limit' in $CONF is above the host's memory ($MEMTOTAL bytes): default limit $LIMIT_DEFAULT used" \
    "status: role-cap: $role limit '$limit' in $CONF is above the host's memory: started capped at the default $LIMIT_DEFAULT (bin/role-cap-exec.sh)"
  limit="$LIMIT_DEFAULT"
fi
case "$swap" in
  off|none) swap="" ;;   # no swap bound, on purpose: what Claude Code does by itself
  *) why=""
     if [ -z "$swap" ]; then why="is not set"
     elif ! _valid_size "$swap"; then why="is not a size like 512M"
     elif [ "${#swap}" -gt 15 ] || { [ -n "$MEMTOTAL" ] && _lt "$MEMTOTAL" "$(_bytes "$swap")"; }; then why="is above the host's memory"
     fi
     if [ -n "$why" ]; then
       _report "$role" "swap limit '$swap' in $CONF $why: default swap $SWAP_DEFAULT used" \
         "status: role-cap: $role swap limit '$swap' in $CONF $why: started capped at $limit with the default swap $SWAP_DEFAULT (bin/role-cap-exec.sh)"
       swap="$SWAP_DEFAULT"
     fi ;;
esac
SYSTEMD_RUN="${ROLE_CAP_SYSTEMD_RUN:-systemd-run}"
SYSTEMCTL="${ROLE_CAP_SYSTEMCTL:-systemctl}"
if ! command -v "$SYSTEMD_RUN" >/dev/null 2>&1 || ! command -v "$SYSTEMCTL" >/dev/null 2>&1; then
  # A host without systemd cannot have the cap; that is not news at every start, so it is recorded, not reported.
  _status "$role" "UNCAPPED: no systemd-run or systemctl on this host"; exec "$@"
fi
export CLAUDE_CODE_TOOL_MEMORY_LIMIT="$limit"
[ -n "$swap" ] && export ROLE_TOOL_SWAP_LIMIT="$swap"
xdg_unset=0; [ -n "${XDG_RUNTIME_DIR:-}" ] || { xdg_unset=1; export XDG_RUNTIME_DIR="/run/user/$UID_"; }
dbus_unset=0; [ -n "${DBUS_SESSION_BUS_ADDRESS:-}" ] || dbus_unset=1
_restore() { [ "$xdg_unset" = 1 ] && unset XDG_RUNTIME_DIR; unset CLAUDE_CODE_TOOL_MEMORY_LIMIT ROLE_TOOL_SWAP_LIMIT; }
state="$("$SYSTEMCTL" --user is-system-running 2>/dev/null)"
if [ "$state" != running ] && [ "$state" != degraded ]; then
  _restore; _uncapped "$role" "user manager of uid $UID_ not reachable (state ${state:-none})"; exec "$@"
fi
slice="${ROLE_CAP_SLICE:-team-roles.slice}"
unit="team-role-$urole-$(date -u +%Y%m%dT%H%M%SZ)-$$"
# systemd-run is exec'd (the pane pid must stay claude's), so a failure there could not fall back afterwards: a probe
# scope with the same properties is started first, and a refusal of it starts the role uncapped instead.
# Limit (stated): a probe that succeeds and a real start that then fails (a race in the user manager) leaves the role
# not started; the pane shows systemd-run's error and the role is restarted as any role that did not start.
if ! perr="$("$SYSTEMD_RUN" --user --scope --quiet --expand-environment=no --unit="$unit-probe" --slice="$slice" \
              -p Delegate=yes -p OOMPolicy=continue -- true 2>&1)"; then
  _restore; _uncapped "$role" "systemd-run refused a scope: $(printf '%s' "$perr" | tr '\n' ' ' | cut -c1-160)"; exec "$@"
fi
export ROLE_CAP_XDG_WAS_UNSET=$xdg_unset ROLE_CAP_DBUS_WAS_UNSET=$dbus_unset
exec "$SYSTEMD_RUN" --user --scope --quiet --expand-environment=no --unit="$unit" --slice="$slice" \
  --description="team role $role (commands capped at $limit)" -p Delegate=yes -p OOMPolicy=continue \
  -- "${BASH_SOURCE[0]}" --inner "$role" "$@"
