#!/bin/bash
# Install, update or remove github-app-token. Run as root:
#   sudo bash tools/github-app-token/install.sh [--uninstall]
#
# Places /etc/github-app-token.conf from github-app-token.conf.example when no config exists;
# an existing config is kept and a differing example goes beside it as .new. The team user is
# the config's `user` line: when it is missing or names no user, the script stops there and
# installs nothing else. Then it installs the minter (/usr/local/sbin/github-app-token), the gh
# wrapper and the git credential helper (/usr/local/libexec/github-app-token/), the key
# directory /etc/github-app-token and the state directory (root, 0700), the log (default
# /var/log/github-app-token.log, root:<team group> 0640), the units github-app-token.service
# and .timer, and mints once. When the config names attachments-source, a root-only copy of that
# file is made once as attachments-token; the original stays until cut-over moves it.
# It does NOT cut over: the wrapper is not on PATH and no git config changes until
# `sudo github-app-token cutover`. The private keys are installed separately (root, 0600) at
# the paths of the app lines.
#
# --uninstall refuses while a cut-over is active. It removes the program files and units and
# moves the token directory into the state directory, out of the team user's reach. Keys,
# config, state and log stay.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run as root (sudo)" >&2; exit 1; }
src="$(cd "$(dirname "$0")" && pwd)"
CONF=/etc/github-app-token.conf

# conf_get <key> <default>: the first value of <key> in the installed config.
conf_get() {
  local v
  v="$(awk -v k="$1" '$1 == k { print $2; exit }' "$CONF" 2>/dev/null || true)"
  printf '%s' "${v:-$2}"
}
abs_path() { # <path>: refuse what is not an absolute path below /
  case "$1" in /?*) ;; *) echo "refusing: '$1' is not an absolute path below /" >&2; exit 1 ;; esac
}

if [ "${1:-}" = --uninstall ]; then
  state="$(conf_get state /var/lib/github-app-token)"; out="$(conf_get out /run/github-app-token)"
  abs_path "$state"; abs_path "$out"
  if [ -e "$state/cutover/active" ]; then
    echo "refusing: a cut-over is active; run 'sudo github-app-token rollback' first" >&2; exit 1
  fi
  systemctl disable --now github-app-token.timer 2>/dev/null || true
  rm -f /etc/systemd/system/github-app-token.timer /etc/systemd/system/github-app-token.service /usr/local/sbin/github-app-token
  rm -f /usr/local/libexec/github-app-token/gh /usr/local/libexec/github-app-token/git-credential-app
  rmdir /usr/local/libexec/github-app-token 2>/dev/null || true
  if [ -d "$out" ]; then
    moved="$state/out.uninstalled.$(date -u +%Y%m%dT%H%M%SZ)"
    mv -T "$out" "$moved" && echo "moved $out to $moved (root only); its tokens expire within an hour"
  fi
  systemctl daemon-reload
  echo "uninstalled. Left in place: /etc/github-app-token (keys, attachments token), $CONF, $state (events, cut-over backups), $(conf_get log /var/log/github-app-token.log)"
  exit 0
fi

# --- preflight ----------------------------------------------------------------------------
for f in github-app-token.sh gh git-credential-app; do bash -n "$src/$f"; done
for c in openssl curl jq flock setpriv git mktemp realpath awk; do
  command -v "$c" >/dev/null || { echo "missing command: $c" >&2; exit 1; }
done

# --- config and team user -----------------------------------------------------------------
if [ ! -f "$CONF" ]; then
  install -m 644 "$src/github-app-token.conf.example" "$CONF"; echo "installed $CONF"
elif ! cmp -s "$src/github-app-token.conf.example" "$CONF"; then
  install -m 644 "$src/github-app-token.conf.example" "$CONF.new"; echo "kept $CONF; the shipped example differs and is in $CONF.new"
fi
TEAM_USER="$(conf_get user '')"
if [ -z "$TEAM_USER" ] || ! id "$TEAM_USER" >/dev/null 2>&1; then
  echo "stopped: $CONF has no 'user' line naming an existing user (found '${TEAM_USER}'). Set user and the app lines there, then run install.sh again." >&2
  exit 1
fi
state="$(conf_get state /var/lib/github-app-token)"; abs_path "$state"
log="$(conf_get log /var/log/github-app-token.log)"; abs_path "$log"

# --- install ------------------------------------------------------------------------------
install -m 755 "$src/github-app-token.sh" /usr/local/sbin/github-app-token
install -d -m 700 -o root -g root /etc/github-app-token "$state"
install -d -m 755 /usr/local/libexec/github-app-token
install -m 755 "$src/gh" /usr/local/libexec/github-app-token/gh
install -m 755 "$src/git-credential-app" /usr/local/libexec/github-app-token/git-credential-app
# The classic attachments token: a root-only copy of the team user's, made once.
att_token_file="$(conf_get attachments-token /etc/github-app-token/attachments.token)"
att_src="$(conf_get attachments-source '')"
if [ ! -s "$att_token_file" ]; then
  if [ -n "$att_src" ] && [ -f "$att_src" ] && [ ! -L "$att_src" ]; then
    install -m 600 -o root -g root "$att_src" "$att_token_file"
    echo "copied $att_src to $att_token_file (root, 0600); the original stays until cut-over moves it"
  elif [ -n "$att_src" ]; then
    echo "WARNING: no regular file $att_src to copy; cut-over refuses while it exists and $att_token_file is missing"
  else
    echo "note: no $att_token_file; 'github-app-token attachment' refuses github.com URLs until it exists (root, 0600)"
  fi
fi
[ -e "$log" ] || install -m 640 -o root -g "$(id -gn "$TEAM_USER")" /dev/null "$log"
install -m 644 "$src/github-app-token.service" /etc/systemd/system/github-app-token.service
install -m 644 "$src/github-app-token.timer" /etc/systemd/system/github-app-token.timer
systemctl daemon-reload
n=0
while read -r k _ _ _ key _; do
  [ "$k" = app ] || continue
  n=$((n + 1))
  [ -f "$key" ] || echo "WARNING: private key $key is missing; minting fails until it is installed (root, 0600)"
done < "$CONF"
[ "$n" -gt 0 ] || echo "WARNING: no app lines in $CONF; minting fails until they are added"
systemctl enable --now github-app-token.timer
systemctl start github-app-token.service || echo "WARNING: the first mint failed; see: sudo github-app-token status; journalctl -u github-app-token.service"
echo "github-app-token installed for user $TEAM_USER; timer: $(systemctl is-active github-app-token.timer). Not cut over: see sudo github-app-token status"
