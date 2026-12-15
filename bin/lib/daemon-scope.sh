#!/usr/bin/env bash
# daemon-scope.sh: sourced by bin/lib/team-spawn.sh, before each start of a team daemon (ensure_team_daemons and its
# start_* helpers). Function definitions only.
# A daemon started from a role's command (add-role.sh run from the orchestrator's Bash, a recovery start-orchestrator.sh
# run by a role) would otherwise live in that role's command memory cap (`claude-code-bash`, bin/role-cap-exec.sh),
# under the role's limit, where the kernel's kill at the cap can pick it, and inside the role's scope, so stopping the
# role stops it. Inside a cap, each daemon gets its own user scope (team-daemon-<name>-<UTC time>-<pid>-<random>);
# outside one (cron, a manual shell, the operator's terminal) nothing changes. systemd-run --scope execs, so $! is
# still the daemon's pid and every pidfile stays right. --expand-environment=no for the reason given in
# bin/role-cap-exec.sh: systemd-run would otherwise rewrite $ in the daemon's command line.
# Fail-open: if the user manager refuses the probe scope, or the real start (_daemon_scope_ok below), the daemon starts
# the old way, inside the cap, and says so once (stderr and $TEAM_DIR/health/memory-cap/daemons.log).
# Use, at every start site:
#   _daemon_outside_cap <name>
#   for _try in 1 2; do nohup ${DAEMON_PRE[@]+"${DAEMON_PRE[@]}"} <daemon> ... & _daemon_scope_ok <name> "$!" && break; done
# Sets DAEMON_PRE: the words between nohup and the daemon command (empty = the old start).
# Seams (tests): DAEMON_CGROUP_FILE (read instead of /proc/self/cgroup), DAEMON_SYSTEMD_RUN, DAEMON_START_WAIT.
_DS_EXEC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/daemon-scope-exec.sh"
_daemon_outside_cap() {
  DAEMON_PRE=(); DAEMON_UNIT=""; DAEMON_MARK=""
  local cg="" line
  while IFS= read -r line; do case "$line" in 0::*) cg="${line#0::}" ;; esac; done \
    2>/dev/null < "${DAEMON_CGROUP_FILE:-/proc/self/cgroup}" || true
  case "/$cg/" in */claude-code-bash/*) ;; *) return 0 ;; esac
  local sr="${DAEMON_SYSTEMD_RUN:-systemd-run}" xdg unit safe
  xdg="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  safe="$(printf '%s' "$1" | tr -c 'A-Za-z0-9-' '-')"
  unit="team-daemon-$safe-$(date -u +%Y%m%dT%H%M%SZ)-$$-$RANDOM"
  # timeout: a wedged user manager must not hold add-role's roster lock for long per daemon. 9>&-: the probe must not
  # hold that lock (fd 9) either.
  if XDG_RUNTIME_DIR="$xdg" timeout -k 2 10 $sr --user --scope --quiet --collect --expand-environment=no \
       --unit="$unit-probe" -- true >/dev/null 2>&1 9>&-; then
    DAEMON_UNIT="$unit"
    DAEMON_PRE=(env XDG_RUNTIME_DIR="$xdg" $sr --user --scope --quiet --collect --expand-environment=no --unit="$unit" --)
    # the daemon gets the environment it had before (cron starts it without XDG_RUNTIME_DIR)
    [ -n "${XDG_RUNTIME_DIR:-}" ] || DAEMON_PRE+=(env -u XDG_RUNTIME_DIR)
    # The scope's record: systemd-run execs its command only once the scope exists, so the "<pid> <unit>" line
    # daemon-scope-exec.sh appends proves the start reached its scope even if the daemon exits at once. It execs too:
    # the pid and the final cmdline are the daemon's. One file per daemon name, one line per start (an overlapping
    # start of the same name cannot hide an earlier one), cut to its last 20 lines past 50; never deleted. The cut can
    # lose a line appended between tail and mv (needs over 50 starts of one name and that daemon exiting at once).
    # No usable record (shim not executable, record not writable): a dead pid would be indistinguishable from a
    # refused start and could be started twice in the cap, so the scope is not used: one old start, said once.
    # The record must be a regular file, not a symlink (/dev/null passes -w), and is opened only once it is one (a
    # fifo would block the caller, inside add-role's roster lock).
    local rec="${TEAM_DIR:+$TEAM_DIR/health/memory-cap/$safe.scoped}"
    if [ -n "$rec" ] && [ -x "$_DS_EXEC" ] && mkdir -p "${rec%/*}" 2>/dev/null && [ ! -L "$rec" ] &&
       { [ -f "$rec" ] || { [ ! -e "$rec" ] && { : >> "$rec"; } 2>/dev/null; }; } &&
       [ -f "$rec" ] && [ ! -L "$rec" ] && [ -r "$rec" ] && [ -w "$rec" ]; then
      DAEMON_MARK="$rec"
      if [ "$({ wc -l < "$DAEMON_MARK"; } 2>/dev/null || echo 0)" -gt 50 ]; then
        { tail -n 20 "$DAEMON_MARK" > "$DAEMON_MARK.tmp.$$" && mv -f "$DAEMON_MARK.tmp.$$" "$DAEMON_MARK"; } 2>/dev/null || true
      fi
      DAEMON_PRE+=("$_DS_EXEC" "$DAEMON_MARK" "$unit")
    else
      DAEMON_PRE=(); DAEMON_UNIT=""
      _ds_log "$1: started inside a role's memory cap: scope record unavailable (${rec:-no TEAM_DIR}, $_DS_EXEC)" \
              "$1 started inside a role memory cap ($cg): scope record unavailable (${rec:-no TEAM_DIR})"
    fi
  else
    _ds_log "$1: started inside a role's memory cap: the user manager refused a scope (fail-open)" \
            "$1 started inside a role memory cap ($cg): user manager refused a scope"
  fi
  return 0
}

# _ds_reached <pid>: evidence that this start reached its scope: the scope's record has "<pid> <unit>", or the pid's
# cgroup is the unit. Never the pid's state: a daemon that reached its scope and exited at once is a start. The record
# is read only while it is a regular file (one swapped for a fifo after the check would block the caller).
_ds_reached() {
  local cg
  [ -n "$DAEMON_MARK" ] && [ -f "$DAEMON_MARK" ] && [ ! -L "$DAEMON_MARK" ] &&
    grep -qxF "$1 $DAEMON_UNIT" "$DAEMON_MARK" 2>/dev/null && return 0
  cg="$(sed -n 's/^0:://p' "/proc/$1/cgroup" 2>/dev/null)"
  case "$cg" in */"$DAEMON_UNIT".scope) return 0 ;; esac
  return 1
}

_ds_log() {  # <stderr text> <daemons.log text>; returns 0 always, even with stderr unwritable: callers run set -e
  echo "$1" >&2 2>/dev/null || true   # not { ...; } 2>/dev/null: that also sends the line itself to /dev/null
  [ -n "${TEAM_DIR:-}" ] && mkdir -p "$TEAM_DIR/health/memory-cap" 2>/dev/null &&
    { printf '%s %s\n' "$(date -u +%FT%TZ)" "$2" >> "$TEAM_DIR/health/memory-cap/daemons.log"; } 2>/dev/null || true
  return 0
}

# _daemon_scope_ok <name> <pid>: after a start with DAEMON_PRE, did it reach its scope? The manager can accept the
# probe and still refuse the real start; systemd-run then exits and $! is a dead pid. Call it right after the start:
#   for _try in 1 2; do <the start> & _daemon_scope_ok <name> "$!" && break; done
# 0 (started): no prefix (nothing to check); the start reached its scope (_ds_reached), logged once if the daemon had
# already exited; or the pid is alive but not in its scope after DAEMON_START_WAIT tenths of a second (default 50,
# a slow manager), logged. 1 (refused): the pid died and never reached its scope: logged, DAEMON_PRE emptied, so the
# second try is the old start inside the cap (fail-open).
_daemon_scope_ok() {
  [ "${#DAEMON_PRE[@]}" -gt 0 ] || return 0
  local name="$1" pid="$2" i st w="${DAEMON_START_WAIT:-50}"
  for ((i = 0; i < w; i++)); do
    _ds_reached "$pid" && break
    st="$(sed -n 's/.*) \([A-Za-z]\).*/\1/p' "/proc/$pid/stat" 2>/dev/null)"   # Z: exited, not yet reaped by this shell
    case "$st" in ''|Z) break ;; esac
    sleep 0.1
  done
  st="$(sed -n 's/.*) \([A-Za-z]\).*/\1/p' "/proc/$pid/stat" 2>/dev/null)"
  if _ds_reached "$pid"; then
    case "$st" in ''|Z) _ds_log "$name: exited at once after its scoped start (pid $pid, unit $DAEMON_UNIT)" \
                               "$name exited at once after its scoped start (pid $pid, unit $DAEMON_UNIT)" ;; esac
    return 0
  fi
  case "$st" in
    ''|Z) ;;
    *) _ds_log "$name: not in its scope after $((w / 10)).$((w % 10)) s (pid $pid): counted as started, it may run inside the role's memory cap" \
               "$name not in its scope after $((w / 10)).$((w % 10)) s (pid $pid, unit $DAEMON_UNIT): counted as started, may be inside a role memory cap"
       return 0 ;;
  esac
  _ds_log "$name: scoped start failed before it reached its scope (pid $pid): starting it the old way, inside the role's memory cap (fail-open)" \
          "$name scoped start failed (pid $pid, unit $DAEMON_UNIT): started again inside a role memory cap"
  DAEMON_PRE=()
  return 1
}
