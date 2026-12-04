#!/usr/bin/env bash
# status-line.sh: progress lines go to a file, not the bus.
#
#   status-line.sh <text...>          append "<UTC> <role> <text>" to $TEAM_DIR/status/<role>.log (one line)
#   status-line.sh --latest           the newest line of every role, with its age (what the orchestrator reads)
#   status-line.sh --tail <role> [N]  the last N lines (default 20) of one role
#
# Why: every bus message to the orchestrator wakes it for a turn that re-reads its whole context, and routine progress
# ("started X", "step 2 of 5 done", "ack", "slot released") was about half of what reached it in a measured week of a
# real run. Most of it needed no action. Only done:, question:, blocked:, answer:, alarms and incoming work go to the
# orchestrator over the bus; progress is written here and read when someone needs it (bin/team-status.sh shows the
# newest line per role). bin/hooks/gate-bus-send.sh refuses a status/started/ack/release/grant line to the orchestrator
# and names this script; `status: <role> ready` once per start still goes on the bus.
# Write a line at each step someone may want to look up later: "<unit>: <what>, <evidence or next step>".
#
# The role is $TEAM_ROLE (exported for every role by the launcher), else the role whose pid in $TEAM_DIR/active is an
# ancestor of this process; neither: refused, rc 2. Newlines and tabs become spaces; a line is cut at 1000 characters.
# Each log moves to <role>.log.1 past 1 MiB. Exit 0 ok, 2 usage or no role, 1 write failed.
# Env: STATUS_LINE_DIR (default $TEAM_DIR/status), STATUS_LINE_CAP_BYTES.
set -uo pipefail
SD="${STATUS_LINE_DIR:-${TEAM_DIR:+$TEAM_DIR/status}}"
[ -n "$SD" ] || { echo "status-line: TEAM_DIR (or STATUS_LINE_DIR) is not set" >&2; exit 2; }
CAP="${STATUS_LINE_CAP_BYTES:-1048576}"

age() {  # epoch -> 45s | 12m | 3h | 2d
  local d=$(( $(date +%s) - $1 ))
  if [ "$d" -lt 60 ]; then echo "${d}s"; elif [ "$d" -lt 3600 ]; then echo "$((d/60))m"
  elif [ "$d" -lt 172800 ]; then echo "$((d/3600))h"; else echo "$((d/86400))d"; fi
}
valid() { [[ "$1" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]]; }
# ancestor_role: the role of the first ancestor pid listed in $TEAM_DIR/active (pid, window, role), or nothing.
ancestor_role() {
  local pid="$PPID" i r stat
  [ -n "${TEAM_DIR:-}" ] && [ -f "$TEAM_DIR/active" ] || return 0
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do
    [ -n "$pid" ] && [ "$pid" -gt 1 ] 2>/dev/null || return 0
    r="$(awk -F'\t' -v p="$pid" '$1 == p { print $3; exit }' "$TEAM_DIR/active" 2>/dev/null)"
    [ -n "$r" ] && { printf '%s' "$r"; return 0; }
    stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 0
    stat="${stat##*) }"; set -- $stat; pid="${2:-}"
  done
}

case "${1:-}" in
  --latest)
    found=0
    for f in "$SD"/*.log; do
      [ -f "$f" ] || continue
      r="$(basename "$f" .log)"
      last="$(tail -n 1 "$f" 2>/dev/null)"; [ -n "$last" ] || continue
      ts="${last%% *}"; rest="${last#* }"; rest="${rest#* }"
      e="$(date -u -d "$ts" +%s 2>/dev/null || echo 0)"
      printf '%-14s %5s ago  %s  %s\n' "$r" "$(age "$e")" "${ts:11:9}" "${rest:0:200}"
      found=1
    done
    [ "$found" = 1 ] || echo "(no status lines yet in $SD)"
    exit 0 ;;
  --tail)
    r="${2:-}"; n="${3:-20}"
    valid "$r" || { echo "usage: status-line.sh --tail <role> [N]" >&2; exit 2; }
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "status-line: N must be a number" >&2; exit 2; }
    [ -f "$SD/$r.log" ] || { echo "(no status lines for $r in $SD)"; exit 0; }
    tail -n "$n" "$SD/$r.log"; exit 0 ;;
  -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
  --) shift ;;
  --*) echo "status-line: unknown option $1 (see --help)" >&2; exit 2 ;;
esac
[ $# -gt 0 ] || { echo "usage: status-line.sh <text...> | --latest | --tail <role> [N]" >&2; exit 2; }
text="$*"
text="${text//$'\r'/ }"; text="${text//$'\n'/ }"; text="${text//$'\t'/ }"
[ -n "${text// /}" ] || { echo "status-line: empty text" >&2; exit 2; }
[ "${#text}" -le 1000 ] || text="${text:0:1000} [cut]"
role="${TEAM_ROLE:-}"
[ -n "$role" ] || role="$(ancestor_role)"
valid "$role" || { echo "status-line: cannot tell which role this is (TEAM_ROLE unset or not a role name, no ancestor in \$TEAM_DIR/active)" >&2; exit 2; }
mkdir -p "$SD" 2>/dev/null || { echo "status-line: cannot create $SD" >&2; exit 1; }
f="$SD/$role.log"
{
  flock -w 5 9 || true
  [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -ge "$CAP" ] && mv -f -- "$f" "$f.1"
  printf '%s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$role" "$text" >> "$f" || exit 1
} 9>>"$SD/.$role.lock"
echo "status-line: recorded for $role in $f"
