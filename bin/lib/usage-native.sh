#!/usr/bin/env bash
# usage-native.sh: which roles wait out a usage limit with Claude Code's own wait. Sourced by api-watchdog.
#
# A listed role must run with CLAUDE_CODE_RETRY_WATCHDOG=1 in its environment (optionally also
# CLAUDE_CODE_RETRY_WATCHDOG_USAGE_LIMIT_RECHECK_MS=300000, a recheck every 5 minutes, the cadence of
# api-watchdog's USAGE_RETRY_SEC), set by the launch of that role (KEY=VALUE lines in its role-launch/<role>.env,
# in $DEPLOY_DIR or config/, read by the role launcher); this file does not set it. With it, at a usage
# limit the session shows a banner on its spinner row ("✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300",
# NATIVE_USAGE_RE in bin/lib/watchdog-detect.sh) and retries by itself. A key typed into the pane disturbs that wait,
# so api-watchdog types nothing into a listed role while the banner shows or the account's limit stands (section E).
# Listing a role whose environment lacks the variable changes nothing that matters: the session opens the old usage
# dialog instead of the banner, and the dialog is handled as before.
#
# The list: '#' comment lines, then one role name (the tmux window name) per line; only the first word of a line
# counts. It is read at every scan, so an edit takes effect at the next scan without a restart. A missing or
# unreadable file is an empty list, which is the behaviour from before the list existed. Path, first match wins:
#   $USAGE_NATIVE_ROLES_FILE                             when set (a missing file there is an empty list)
#   <repo>/${DEPLOY_DIR:-local}/usage-native.roles       the deployment's own list, when readable
#   <repo>/config/usage-native.roles                     the engine default (comments only: nobody listed)
#
#   usage_native_roles               prints the listed names, one per line (nothing for an empty list)
#   usage_native_listed <role> [names]
#                                    exit 0 iff <role> is listed; [names] is a list printed by usage_native_roles
#                                    earlier in the same scan, otherwise the file is read now
# Seam: _USAGE_NATIVE_REPO (the repo this file belongs to) may be reassigned after sourcing (tests).
_USAGE_NATIVE_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# _usage_native_file: the path of the list (see the header).
_usage_native_file() {
  if [ -n "${USAGE_NATIVE_ROLES_FILE:-}" ]; then
    printf '%s\n' "$USAGE_NATIVE_ROLES_FILE"
  elif [ -r "$_USAGE_NATIVE_REPO/${DEPLOY_DIR:-local}/usage-native.roles" ]; then
    printf '%s\n' "$_USAGE_NATIVE_REPO/${DEPLOY_DIR:-local}/usage-native.roles"
  else
    printf '%s\n' "$_USAGE_NATIVE_REPO/config/usage-native.roles"
  fi
}

usage_native_roles() {
  local f line name
  f="$(_usage_native_file)"
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    read -r name _ <<<"$line"
    case "$name" in ''|'#'*) continue ;; esac
    printf '%s\n' "$name"
  done 2>/dev/null < "$f"
  return 0
}

usage_native_listed() {
  local role="$1" names n
  [ -n "$role" ] || return 1
  if [ "$#" -ge 2 ]; then names="$2"; else names="$(usage_native_roles)"; fi
  while IFS= read -r n; do
    [ "$n" = "$role" ] && return 0
  done <<<"$names"
  return 1
}
