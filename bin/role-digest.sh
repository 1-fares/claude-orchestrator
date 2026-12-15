#!/usr/bin/env bash
# role-digest.sh <role> [--stdout]: write $TEAM_DIR/digests/<role>.md, what a role needs to know after a /clear,
# generated from durable state so it does not depend on the role writing a checkpoint: the ledger units it owns
# (status, due, brief) and which of them have a handoff note, the git trees it used in its current session (branch,
# head, clean or dirty), its background jobs, and its last bus lines with any unanswered question. Target under 3 KB.
# bin/dispatch.sh writes it before a clear and names it in the re-brief.
# Read-only except for the digest file. Prints the digest path (or the digest with --stdout). Exit 0 written, 1 error.
# Env (tests): RD_STATE_ARGS (extra role_state.py arguments, word-split); BND_SESSIONS_DIR and BND_PROJECTS_DIR as
# in bin/lib/boundary.sh.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
role="${1:-}"; mode="${2:-}"
[ -n "$role" ] || { echo "usage: bin/role-digest.sh <role> [--stdout]" >&2; exit 1; }
[[ "$role" =~ ^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$ ]] || { echo "role-digest: bad role name '$role'" >&2; exit 1; }
if [ -z "${TEAM_DIR:-}" ]; then
  # shellcheck source=bin/team-env.sh
  . "$repo/bin/team-env.sh" >/dev/null 2>&1 || { echo "role-digest: TEAM_DIR unknown" >&2; exit 1; }
fi
# The claude pid: the newest live entry of the role in $TEAM_DIR/active (the pane pid is claude after exec).
pid=""
if [ -f "$TEAM_DIR/active" ]; then
  while IFS=$'\t' read -r p _w r || [ -n "${p:-}" ]; do
    [ "${r:-}" = "$role" ] && kill -0 "$p" 2>/dev/null && pid="$p"
  done < "$TEAM_DIR/active"
fi
sess=""
[ -n "$pid" ] && sess="$(python3 "$repo/bin/lib/role_state.py" session --claude-pid "$pid" \
  ${BND_SESSIONS_DIR:+--sessions-dir "$BND_SESSIONS_DIR"} ${BND_PROJECTS_DIR:+--projects-dir "$BND_PROJECTS_DIR"} 2>/dev/null)"
jsonl="$(cut -s -d' ' -f2 <<<"$sess")"; cwd="$(cut -s -d' ' -f3- <<<"$sess")"
[ -n "$jsonl" ] && [ ! -f "$jsonl" ] && jsonl=""
args=(digest --role "$role" --team-dir "$TEAM_DIR" --exclude "${ORCH_HOME:-$repo}")
[ -n "$pid" ] && args+=(--claude-pid "$pid")
[ -n "$jsonl" ] && args+=(--jsonl "$jsonl")
[ -n "$cwd" ] && args+=(--cwd "$cwd")
# shellcheck disable=SC2206
[ -n "${RD_STATE_ARGS:-}" ] && args+=($RD_STATE_ARGS)
if [ "$mode" = --stdout ]; then python3 "$repo/bin/lib/role_state.py" "${args[@]}"; exit $?; fi
out="$TEAM_DIR/digests/$role.md"
mkdir -p "$TEAM_DIR/digests" || exit 1
if ! python3 "$repo/bin/lib/role_state.py" "${args[@]}" > "$out.tmp.$$"; then
  mv -f "$out.tmp.$$" "$out.failed" 2>/dev/null; echo "role-digest: failed for $role (partial output: $out.failed)" >&2; exit 1
fi
mv -f "$out.tmp.$$" "$out" || exit 1
echo "$out"
