#!/bin/bash
# github-app-token: GitHub App installation tokens for a team of Claude Code sessions that runs
# as one Unix user (the team user), and the switch of that user's gh and git to those tokens.
# Run as root. Installed as /usr/local/sbin/github-app-token from github-app-token.sh by install.sh.
#
# An App acts with installation tokens that expire after one hour, minted from the App's private
# key. github-app-token.timer runs "github-app-token mint" at boot and every 30 minutes, which
# writes a fresh token per App installation to <out>/<owner>.token (owner in lower case), mode
# 0440, owner root, group of the team user.
#
# Threat model. The private keys are readable by root only, so the team user's processes get
# short-lived tokens and never a key. A team user with passwordless sudo can still read them:
# this keeps the keys out of normal reach, not out of a deliberate sudo.
#
# Commands:
#   mint       mint every App's token (the timer's job). Each App is tried `attempts` times.
#              A token file is replaced atomically and only by a new token; a failure leaves
#              the previous token in place (it stays valid until its expiry). Also writes
#              <out>/owners (the configured owners in lower case, one per line) and
#              <out>/default-owner (the first app line's owner), which the gh wrapper and the
#              credential helper read. On failure: the marker <out>/mint-failed (readable by
#              the team user), a line in <state>/events.log, and a page (see Paging). The first
#              page of a failure goes at any hour, reminders every `remind` seconds inside
#              page-hours only; a resolved notice when minting works again. Exit 1 when any
#              App failed.
#   check      use each token once (GET /installation/repositories) and print what it reaches.
#   status     tokens, expiry, failure marker, timer, paging, cut-over state.
#   cutover    switch the team user's gh and git to the tokens: the gh wrapper first on PATH
#              (symlink <link-dir>/gh -> <libexec>/gh), the credential helper for
#              https://github.com in the team user's global git config (with
#              credential.useHttpPath, so the helper sees the owner), and removal of the
#              repository-local credential.helper entries of the local-repo list (a local
#              helper would answer before the global one).
#              Saves everything it changes under <state>/cutover/<time>/ first; checks the
#              result as the team user (git credential fill returns each owner's token, gh
#              resolves to the wrapper on the team PATH) and rolls back at once when a check
#              fails. Refuses: a missing or stale token file, a missing wrapper or helper,
#              an existing <link-dir>/gh it does not own.
#              With attachments-source configured, cut-over also moves that file (the team
#              user's copy of the attachments token) into the backup directory, so the team
#              user's normal tools hold no classic token; it refuses while attachments-token
#              is missing. Without attachments-source it neither moves nor requires one.
#   rollback   undo the active cut-over: the symlink is moved into the backup directory; a git
#              config file that nobody changed since the cut-over is restored byte for byte,
#              one that changed gets exactly the saved values of the keys cut-over changed
#              (and keeps the other changes); the attachments token goes back to
#              attachments-source unless a file is there again.
#   test-page  one page through the same path.
#   attachment <url> <absolute output path>
#              download one issue attachment for the team user with the classic token in
#              attachments-token (default /etc/github-app-token/attachments.token): a classic
#              personal access token with repo scope of an account that can read the issues,
#              kept root-only. An installation token gets HTTP 404 on github.com/user-attachments
#              URLs, so this command is that token's only user. Run as
#              `sudo -n github-app-token attachment ...`.
#              URL: https://github.com/user-attachments/(files|assets)/<path> with letters,
#              digits, / . _ - only and no empty or dot-leading path segment (sent with the
#              token), or a signed https://private-user-images.githubusercontent.com/...?jwt=
#              image URL (sent without any token). Anything else is refused. Redirects: https
#              only, at most 5; curl sends the token to github.com only, never to the host a
#              redirect leads to.
#              Output: an absolute path whose directory exists and resolves (symlinks followed)
#              inside attach-root (default: the team user's home), not inside a git work tree
#              (attachments may carry personal data); file name of letters, digits, . _ - not
#              starting with a dot; not an existing symlink or non-regular file. The download
#              goes to a root-only staging file first; only a complete download of at most
#              attach-max-bytes (default 100 MiB) within attach-timeout seconds (default 300)
#              is placed, by the team user, mode 0600, so a symlink swapped into the path later
#              reaches nothing the team user could not write anyway. Downloads run one at a
#              time. Every call is logged to <log> (default /var/log/github-app-token.log: URL
#              without its query, output, size, HTTP status, exit). Prints the output path.
#              Exit: 0 downloaded; 2 usage; 3 URL refused; 4 output path refused; 5 no token
#              (github.com URLs only); 6 download failed (HTTP status other than 200, network,
#              timeout); 7 larger than attach-max-bytes; 8 the file could not be placed.
#
# Paging: page-cmd <executable> runs as the team user with the arguments
# page|resolve <subject> <body>; exit 0 means delivered. When page-cmd is unset or fails and
# ntfy-url-file is set, a direct ntfy push: the file's first line, read as the team user, must
# be an https://host/topic URL. Neither: events.log records NOT PAGED and only the marker file
# shows the failure.
#
# Files: the config /etc/github-app-token.conf (keys and defaults in
# github-app-token.conf.example; `user` is required); state in <state> (default
# /var/lib/github-app-token): events.log, state, heartbeat, lock, cutover/, attach/. Nothing
# here prints a token or a JWT, and neither appears on a command line: both reach curl on
# standard input (-H @-), written by the printf builtin.
# GAT_CONF (config path) and GAT_NOW (clock, epoch seconds) exist for the tests.
set -u
umask 077

die() { echo "github-app-token: $*" >&2; exit 1; }
case "${1:-}" in
  mint|check|status|cutover|rollback|test-page|attachment) ;;
  *) echo "usage: github-app-token mint|check|status|cutover|rollback|test-page|attachment <url> <output path>" >&2; exit 2 ;;
esac

CONF="${GAT_CONF:-/etc/github-app-token.conf}"
TEAM_USER=''
OUT=/run/github-app-token
STATE=/var/lib/github-app-token
API=https://api.github.com
ATTEMPTS=3
RETRY_WAIT=20
HOURS=0700-2200
PAGE_TZ=UTC
REMIND=3600
LIBEXEC=/usr/local/libexec/github-app-token
LINK_DIR=/usr/local/bin
T_HOME_CONF=''
PAGE_CMD=''
NTFY_URL_FILE=''
MAX_AGE=3300     # cutover refuses a token file older than this (seconds)
TEAM_PATH=''     # default derived from the team user's home, below
ATT_TOKEN_FILE=/etc/github-app-token/attachments.token
ATT_SRC=''
ATT_ROOT=''      # default: the team user's home
ATT_MAX=104857600
ATT_TIMEOUT=300
ATT_LOG=/var/log/github-app-token.log
FETCH_CMD=''     # tests: called as "$FETCH_CMD <url> <out> token|none <max bytes>", token on stdin; prints the HTTP status
APPS=()          # "owner app-id installation-id key"
LOCAL_REPOS=()
if [ -r "$CONF" ]; then
  while read -r k v; do
    case "$k" in
      app) APPS+=("$v") ;; local-repo) LOCAL_REPOS+=("$v") ;;
      user) TEAM_USER="$v" ;; out) OUT="$v" ;; state) STATE="$v" ;; api) API="$v" ;;
      attempts) ATTEMPTS="$v" ;; retry-wait) RETRY_WAIT="$v" ;; page-hours) HOURS="$v" ;; page-tz) PAGE_TZ="$v" ;;
      remind) REMIND="$v" ;; libexec) LIBEXEC="$v" ;; link-dir) LINK_DIR="$v" ;; home) T_HOME_CONF="$v" ;;
      page-cmd) PAGE_CMD="$v" ;; ntfy-url-file) NTFY_URL_FILE="$v" ;; max-age) MAX_AGE="$v" ;; team-path) TEAM_PATH="$v" ;;
      attachments-token) ATT_TOKEN_FILE="$v" ;; attachments-source) ATT_SRC="$v" ;; attach-root) ATT_ROOT="$v" ;;
      attach-max-bytes) ATT_MAX="$v" ;; attach-timeout) ATT_TIMEOUT="$v" ;; log) ATT_LOG="$v" ;; attach-fetch-cmd) FETCH_CMD="$v" ;;
    esac
  done < "$CONF"
fi
# No built-in team user: running a root tool against a guessed account is worse than refusing.
[ -n "$TEAM_USER" ] || die "no 'user <team user>' line in $CONF; refusing to run"
T_UID="$(id -u "$TEAM_USER" 2>/dev/null)"; T_GID="$(id -g "$TEAM_USER" 2>/dev/null)"
[ -n "$T_UID" ] || die "no user $TEAM_USER"
T_HOME="${T_HOME_CONF:-$(getent passwd "$TEAM_USER" | cut -d: -f6)}"
[ -n "$T_HOME" ] || die "no home directory for $TEAM_USER"
TEAM_PATH="${TEAM_PATH:-$T_HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
ATT_ROOT="${ATT_ROOT:-$T_HOME}"
# The owner becomes a file name under <out>; ids go into an API path.
seen=' '
for a in "${APPS[@]}"; do
  read -r owner app inst key extra <<< "$a"
  [[ ${owner:-} =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] && [[ ${app:-} =~ ^[0-9]+$ ]] && [[ ${inst:-} =~ ^[0-9]+$ ]] \
    && [ -n "${key:-}" ] && [ -z "${extra:-}" ] || die "bad line in $CONF (app <owner> <app id> <installation id> <key path>): app $a"
  case "$seen" in *" ${owner,,} "*) die "owner $owner is on two app lines in $CONF" ;; esac
  seen="$seen${owner,,} "
done
unset seen a owner app inst key extra
NOW="${GAT_NOW:-$(date +%s)}"
LINK="$LINK_DIR/gh"
CUT="$STATE/cutover"
HKEY='credential.https://github.com.helper'
PKEY='credential.https://github.com.useHttpPath'
mkdir -p "$STATE" || exit 1
chmod 700 "$STATE"

# Run a command as the team user with a clean environment (as root); as that user, as is.
# --init-groups keeps the user's supplementary groups; a plain uid/gid switch drops them.
asuser() {
  if [ "$(id -u)" = 0 ] && [ "$T_UID" != 0 ]; then
    setpriv --reuid="$T_UID" --regid="$T_GID" --init-groups -- \
      env -i HOME="$T_HOME" USER="$TEAM_USER" LOGNAME="$TEAM_USER" PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 "$@"
  else
    "$@"
  fi
}
# git as the team user, with the team user's home (tests point home at a scratch directory).
gitu() { asuser env HOME="$T_HOME" XDG_CONFIG_HOME="$T_HOME/.config" GIT_TERMINAL_PROMPT=0 git "$@"; }

iso()  { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
hhmm() { TZ="$PAGE_TZ" date -d "@$1" '+%H:%M %Z'; }
when() { TZ="$PAGE_TZ" date -d "@$1" '+%a %Y-%m-%d %H:%M %Z'; }
ev()   { printf '%s %s\n' "$(iso "$NOW")" "$*" >> "$STATE/events.log"; printf '%s\n' "$*"; }
in_hours() {
  local hm; hm="$(TZ="$PAGE_TZ" date -d "@$NOW" +%H%M)"; hm=$((10#$hm))
  [ "$hm" -ge $((10#${HOURS%-*})) ] && [ "$hm" -lt $((10#${HOURS#*-})) ]
}
lc() { printf '%s' "${1,,}"; }

declare -A S
st_load() {
  local k v
  S=()
  [ -r "$STATE/state" ] || return 0
  while IFS='=' read -r k v; do [ -n "$k" ] && S[$k]="$v"; done < "$STATE/state"
}
st_save() {
  local k tmp="$STATE/state.tmp.$$"
  { for k in "${!S[@]}"; do printf '%s=%s\n' "$k" "${S[$k]}"; done; } > "$tmp" && mv -f "$tmp" "$STATE/state"
}
g() { printf '%s' "${S[$1]:-${2:-}}"; }

# --- paging: page-cmd first, a direct ntfy push as the fallback ------------------------------
direct_push() { # <priority> <title> <body>
  # The URL file may belong to the team user and this runs as root: the file is read as the
  # team user, the value must look like an https URL, and curl runs as the team user, ignores
  # .curlrc (-q) and takes the value only as a URL (--url).
  local url
  url="$(asuser head -c 4096 -- "$NTFY_URL_FILE" 2>/dev/null | head -1)"
  url="${url%$'\r'}"; url="${url#"${url%%[![:space:]]*}"}"; url="${url%"${url##*[![:space:]]}"}"
  if ! [[ $url =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9_-]+$ ]]; then
    ev "DIRECT-PUSH-FAILED (no https://host/topic URL in $NTFY_URL_FILE) prio=$1 $2"; return 1
  fi
  if asuser curl -q -fsS -m 15 -H "Title: [github-app-token] $2" -H "Priority: $1" -H "Tags: key" --data-raw "$3" -o /dev/null --url "$url" 2>/dev/null 9>&- 8>&-; then
    ev "DIRECT-PUSH prio=$1 $2 :: $3"; return 0
  fi
  ev "DIRECT-PUSH-FAILED prio=$1 $2"; return 1
}
page() { # <subject> <body>; 0 when page-cmd or the direct push accepted it. Sets PAGED_VIA.
  local out rc
  PAGED_VIA=''
  if [ -n "$PAGE_CMD" ]; then
    out="$(asuser "$PAGE_CMD" page "$1" "$2" 2>&1 9>&- 8>&-)"; rc=$?
    out="${out//$'\n'/ | }"
    ev "PAGE page-cmd rc=$rc $1 :: $2 :: ${out:0:500}"
    if [ "$rc" = 0 ]; then PAGED_VIA=page-cmd; return 0; fi
  fi
  if [ -n "$NTFY_URL_FILE" ]; then
    direct_push 5 "$1" "$2" && { PAGED_VIA=ntfy; return 0; }
    return 1
  fi
  if [ -n "$PAGE_CMD" ]; then ev "NOT PAGED (page-cmd failed, no ntfy-url-file) $1 :: $2"
  else ev "NOT PAGED (no page-cmd or ntfy-url-file) $1 :: $2"; fi
  return 1
}
resolve() { # <subject> <body> <channel the failure was paged through>
  local out rc
  if [ "$3" = page-cmd ] && [ -n "$PAGE_CMD" ]; then
    out="$(asuser "$PAGE_CMD" resolve "$1" "$2" 2>&1 9>&- 8>&-)"; rc=$?
    out="${out//$'\n'/ | }"
    ev "RESOLVE page-cmd rc=$rc $1 :: $2 :: ${out:0:500}"
    [ "$rc" = 0 ] && return 0
  fi
  if [ -n "$NTFY_URL_FILE" ]; then direct_push 3 "resolved: $1" "$2"; return; fi
  ev "RESOLVE NOT SENT (no working page-cmd or ntfy-url-file) $1 :: $2"
  return 1
}

# --- minting ------------------------------------------------------------------------------
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '=\n'; }
jwt_for() { # <app-id> <key file>: the App's JWT on stdout (valid 10 minutes, iat 60 s back for clock skew)
  local h p s t
  t="$(date +%s)"
  h="$(printf '{"alg":"RS256","typ":"JWT"}' | b64url)"
  p="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' $((t - 60)) $((t + 540)) "$1" | b64url)"
  s="$(printf '%s.%s' "$h" "$p" | openssl dgst -sha256 -sign "$2" -binary 2>/dev/null | b64url)"
  [ -n "$s" ] || return 1
  printf '%s.%s.%s' "$h" "$p" "$s"
}
# api <method> <path> <auth-scheme> <credential>: sets CODE and BODY. The credential goes to
# curl on standard input, never on its command line.
api() {
  local out
  out="$(printf 'Authorization: %s %s\n' "$3" "$4" | curl -q -sS -m 30 -X "$1" -H @- \
        -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' -A github-app-token \
        -w '\n%{http_code}' --url "$API$2" 2>&1 9>&-)"
  CODE="${out##*$'\n'}"; BODY="${out%$'\n'*}"
  case "$CODE" in [0-9][0-9][0-9]) ;; *) CODE=000 ;; esac
}
prepare_out() {
  mkdir -p "$OUT" && chgrp "$T_GID" "$OUT" && chmod 750 "$OUT"
}
# put <name> <content> <mode>: atomic replace of <out>/<name>, owner the caller, group the team user.
put() {
  local tmp
  tmp="$(mktemp "$OUT/.$1.XXXXXX")" || return 1
  if printf '%s\n' "$2" > "$tmp" && chgrp "$T_GID" "$tmp" && chmod "$3" "$tmp" && mv -f "$tmp" "$OUT/$1"; then return 0; fi
  mv -f "$tmp" "$STATE/failed-write.$1" 2>/dev/null
  return 1
}
# The owners the wrapper and the helper may answer for, and the wrapper's default.
write_owners() {
  local a owner list=()
  for a in "${APPS[@]}"; do read -r owner _ <<< "$a"; list+=("$(lc "$owner")"); done
  put owners "$(printf '%s\n' "${list[@]}")" 440 && put default-owner "${list[0]}" 440
}
# mint_one <owner> <app-id> <installation-id> <key>: 0 and the token file written, or ERR set.
mint_one() {
  local owner="$1" app="$2" inst="$3" key="$4" n=0 jwt tok exp
  ERR=''
  while [ "$n" -lt "$ATTEMPTS" ]; do
    n=$((n + 1))
    if ! [ -r "$key" ]; then ERR="private key $key not readable"
    elif ! jwt="$(jwt_for "$app" "$key")"; then ERR="could not sign the JWT with $key"
    else
      api POST "/app/installations/$inst/access_tokens" Bearer "$jwt"
      if [ "$CODE" = 201 ]; then
        tok="$(printf '%s' "$BODY" | jq -r '.token // empty' 2>/dev/null)"
        exp="$(printf '%s' "$BODY" | jq -r '.expires_at // empty' 2>/dev/null)"
        # Installation tokens can be several hundred characters long and contain "." and "-".
        if [ -n "$tok" ] && [[ $tok =~ ^[A-Za-z0-9_.-]+$ ]]; then
          if put "$(lc "$owner").token" "$tok" 440; then
            S["exp_$(lc "$owner")"]="$(date -d "$exp" +%s 2>/dev/null || echo $((NOW + 3600)))"
            S["minted_$(lc "$owner")"]="$NOW"
            ev "MINTED $owner (installation $inst, attempt $n, expires ${exp:-unknown})"
            return 0
          fi
          ERR="could not write $OUT/$(lc "$owner").token"
        else
          ERR="HTTP 201 without a usable token"
        fi
      else
        ERR="HTTP $CODE: $(printf '%s' "$BODY" | jq -r '.message // empty' 2>/dev/null | head -c 200)"
        [ "$CODE" = 000 ] && ERR="no answer from $API: $(printf '%s' "$BODY" | head -c 200 | tr '\n' ' ')"
      fi
    fi
    ev "MINT-ATTEMPT-FAILED $owner attempt $n of $ATTEMPTS: $ERR"
    [ "$n" -lt "$ATTEMPTS" ] && sleep "$RETRY_WAIT"
  done
  return 1
}
token_left() { # <owner-lc>: seconds the current token file is still valid (by the recorded expiry), or 0
  local e; e="$(g "exp_$1" 0)"; [ -s "$OUT/$1.token" ] || e=0
  [ "$e" -gt "$NOW" ] && echo $((e - NOW)) || echo 0
}
write_status() {
  local a owner o line lines=()
  lines+=("updated $(iso "$NOW")")
  for a in "${APPS[@]}"; do
    read -r owner _ <<< "$a"; o="$(lc "$owner")"
    if [ "$(g "fail_$o" 0)" = 1 ]; then line="$owner FAILED since $(iso "$(g "fail_since_$o" "$NOW")")"
    else line="$owner ok"; fi
    line="$line minted $(iso "$(g "minted_$o" 0)") expires $(iso "$(g "exp_$o" 0)")"
    lines+=("$line")
  done
  put status "$(printf '%s\n' "${lines[@]}")" 440
}
SUBJ_FAIL="GitHub App token minting failed"
cmd_mint() {
  local a owner app inst key o failed=() detail='' left cut k rc
  exec 9>"$STATE/lock"
  flock -n 9 || { echo "another github-app-token run holds $STATE/lock"; exit 0; }
  [ "${#APPS[@]}" -gt 0 ] || die "no app lines in $CONF"
  st_load
  prepare_out || die "cannot prepare $OUT"
  write_owners || die "cannot write $OUT/owners"
  for a in "${APPS[@]}"; do
    read -r owner app inst key <<< "$a"; o="$(lc "$owner")"
    if mint_one "$owner" "$app" "$inst" "$key"; then
      S["fail_$o"]=0
    else
      [ "$(g "fail_$o" 0)" = 1 ] || S["fail_since_$o"]="$NOW"
      S["fail_$o"]=1
      left="$(token_left "$o")"
      failed+=("$owner")
      if [ "$left" -gt 0 ]; then detail="$detail $owner: $ERR; its current token is valid until $(hhmm $((NOW + left)))."
      else detail="$detail $owner: $ERR; it has no valid token now."; fi
    fi
  done
  if [ -e "$CUT/active" ]; then cut="Cut over: the team user's gh and git use these tokens, and their calls to GitHub fail once a token has expired."
  else cut="Not cut over: the team user's gh and git still use their previous credentials, so nothing depends on these tokens yet."; fi
  if [ "${#failed[@]}" -eq 0 ]; then
    if [ -e "$OUT/mint-failed" ]; then mv -f "$OUT/mint-failed" "$STATE/mint-failed.last"; fi
    if [ "$(g paged 0)" = 1 ]; then
      resolve "$SUBJ_FAIL" "Minting works again at $(hhmm "$NOW"); it failed since $(when "$(g since "$NOW")")." "$(g paged_via page-cmd)"
    fi
    [ "$(g since '')" = '' ] || ev "RECOVERED (failing since $(iso "$(g since)"))"
    for k in since paged paged_via last_page; do unset 'S[$k]'; done
    rc=0
  else
    [ -n "$(g since '')" ] || S[since]="$NOW"
    put mint-failed "$(iso "$NOW") minting failed for ${failed[*]} (since $(iso "$(g since)")).$detail" 440
    ev "FAILED ${failed[*]}:$detail"
    # The first page goes at any hour; reminders only inside page-hours.
    if [ "$(g paged 0)" = 0 ] || { in_hours && [ $((NOW - $(g last_page 0))) -ge "$REMIND" ]; }; then
      if page "$SUBJ_FAIL" "Minting the GitHub App installation token failed on $(uname -n) for ${failed[*]} (since $(when "$(g since)"), $ATTEMPTS attempts each).$detail $cut Check: sudo github-app-token status; journalctl -u github-app-token.service."; then
        S[paged]=1; S[last_page]="$NOW"; [ -n "$(g paged_via '')" ] || S[paged_via]="$PAGED_VIA"
      fi
    fi
    rc=1
  fi
  write_status
  S[last_run]="$NOW"
  st_save
  printf '%s\n' "$NOW" > "$STATE/heartbeat"
  return "$rc"
}

cmd_check() {
  local a owner o tok rc=0 names
  for a in "${APPS[@]}"; do
    read -r owner _ <<< "$a"; o="$(lc "$owner")"
    if ! IFS= read -r tok 2>/dev/null < "$OUT/$o.token" || [ -z "$tok" ]; then echo "$owner: no token in $OUT/$o.token"; rc=1; continue; fi
    api GET "/installation/repositories?per_page=100" token "$tok"
    if [ "$CODE" = 200 ]; then
      names="$(printf '%s' "$BODY" | jq -r '[.repositories[].full_name] | join(" ")' 2>/dev/null)"
      echo "$owner: token works (HTTP 200), $(printf '%s' "$BODY" | jq -r '.total_count' 2>/dev/null) repositories: $names"
    else
      echo "$owner: token refused (HTTP $CODE)"; rc=1
    fi
  done
  return "$rc"
}

# --- cut-over and rollback ------------------------------------------------------------------
global_file() { printf '%s/.gitconfig' "$T_HOME"; }
# The config files of the local-repo list, one line each, worktrees mapped to their main repository.
local_configs() {
  local r d
  for r in "${LOCAL_REPOS[@]}"; do
    [ -d "$r" ] || { echo "github-app-token: local-repo $r does not exist; skipped" >&2; continue; }
    d="$(gitu -C "$r" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || { echo "github-app-token: $r is not a git repository; skipped" >&2; continue; }
    printf '%s/config\n' "$d"
  done | awk '!seen[$0]++'
}
# restore <saved copy> <target>: replace target with the saved bytes and mode, as the team user.
restore() {
  local mode; mode="$(stat -c %a "$1")"
  asuser bash -c 'umask 077; t="$(mktemp "$(dirname "$1")/.github-app-token-restore.XXXXXX")" && cat > "$t" && chmod "$2" "$t" && mv -f "$t" "$1"' _ "$2" "$mode" < "$1"
}
# readd <scope args...> -- <key> <saved values file>: unset the key, then add the saved values in order.
readd() {
  local -a scope=()
  while [ "$1" != -- ]; do scope+=("$1"); shift; done; shift
  local key="$1" vals="$2" v
  gitu config "${scope[@]}" --unset-all "$key" 2>/dev/null
  [ -s "$vals" ] || return 0
  while IFS= read -r v; do gitu config "${scope[@]}" --add "$key" "$v" || return 1; done < "$vals"
}
# verify_fill <owner>: git credential fill as the team user returns that owner's token.
verify_fill() {
  local o out want
  o="$(lc "$1")"
  IFS= read -r want 2>/dev/null < "$OUT/$o.token" || return 1
  out="$(printf 'protocol=https\nhost=github.com\npath=%s/github-app-token-check.git\n\n' "$1" | gitu -C / credential fill 2>/dev/null)" || return 1
  out=$'\n'"$out"$'\n'
  [[ $out == *$'\n'"username=x-access-token"$'\n'* ]] && [[ $out == *$'\n'"password=$want"$'\n'* ]]
}
att_src_present() { [ -n "$ATT_SRC" ] && { [ -e "$ATT_SRC" ] || [ -L "$ATT_SRC" ]; }; }

cmd_cutover() {
  local a owner o f mtime bk i cfg ok=1 cfgs=()
  [ "$(id -u)" = 0 ] || [ -n "$T_HOME_CONF" ] || die "run as root (sudo)"
  exec 9>"$STATE/lock"; flock -w 60 9 || die "another github-app-token run holds $STATE/lock"
  [ -e "$CUT/active" ] && die "already cut over ($(cat "$CUT/active")); run rollback first"
  [ "${#APPS[@]}" -gt 0 ] || die "no app lines in $CONF"
  [ -s "$OUT/owners" ] || die "refusing: no $OUT/owners (is github-app-token.timer running? sudo github-app-token mint)"
  for a in "${APPS[@]}"; do
    read -r owner _ <<< "$a"; o="$(lc "$owner")"; f="$OUT/$o.token"
    [ -s "$f" ] || die "refusing: no token in $f (is github-app-token.timer running? sudo github-app-token mint)"
    mtime="$(stat -c %Y "$f")"
    [ $((NOW - mtime)) -le "$MAX_AGE" ] || die "refusing: $f is $(( (NOW - mtime) / 60 )) min old; minting is not working (sudo github-app-token status)"
  done
  [ -x "$LIBEXEC/gh" ] && [ -x "$LIBEXEC/git-credential-app" ] || die "refusing: $LIBEXEC/gh or $LIBEXEC/git-credential-app missing (install.sh)"
  if [ -e "$LINK" ] || [ -L "$LINK" ]; then die "refusing: $LINK exists ($(readlink "$LINK" 2>/dev/null || echo 'a file')); it is not ours to replace"; fi
  [ -d "$LINK_DIR" ] || die "refusing: $LINK_DIR does not exist"
  if att_src_present && ! [ -s "$ATT_TOKEN_FILE" ]; then
    die "refusing: $ATT_TOKEN_FILE is missing, and cut-over would move away $ATT_SRC, the team user's only copy of the attachments token (install.sh copies it)"
  fi
  mapfile -t cfgs < <(local_configs)
  bk="$CUT/$(date -u -d "@$NOW" +%Y%m%dT%H%M%SZ)"
  [ -e "$bk" ] && bk="$bk-$$"
  mkdir -p "$bk" || die "cannot create $bk"
  # Save.
  f="$(global_file)"
  if [ -f "$f" ]; then cp -p "$f" "$bk/global.pre"; else : > "$bk/global.absent"; fi
  gitu config --global --get-all "$HKEY" > "$bk/global.helper" 2>/dev/null
  gitu config --global --get-all "$PKEY" > "$bk/global.usehttppath" 2>/dev/null
  i=0
  for cfg in "${cfgs[@]}"; do
    i=$((i + 1))
    printf '%s\n' "$cfg" > "$bk/local.$i.path"
    cp -p "$cfg" "$bk/local.$i.pre"
    gitu config --file "$cfg" --get-all credential.helper > "$bk/local.$i.helper" 2>/dev/null
  done
  printf '%s\n' "$bk" > "$CUT/active"
  ev "CUTOVER start: backup in $bk; ${#cfgs[@]} repository config file(s): ${cfgs[*]}"
  # Apply. The empty helper value resets the list, so no earlier helper answers first.
  gitu config --global --unset-all "$HKEY" 2>/dev/null
  gitu config --global --add "$HKEY" '' && gitu config --global --add "$HKEY" "$LIBEXEC/git-credential-app" \
    && gitu config --global --replace-all "$PKEY" true || ok=0
  i=0
  for cfg in "${cfgs[@]}"; do
    i=$((i + 1))
    if [ -s "$bk/local.$i.helper" ]; then
      gitu config --file "$cfg" --unset-all credential.helper || ok=0
    fi
  done
  ln -s "$LIBEXEC/gh" "$LINK_DIR/.gh.github-app-token.$$" && mv -T "$LINK_DIR/.gh.github-app-token.$$" "$LINK" || ok=0
  if att_src_present; then
    printf '%s\n' "$ATT_SRC" > "$bk/attachments-source.path"
    mv -f "$ATT_SRC" "$bk/attachments-source" && echo "cut-over: $ATT_SRC moved to $bk/attachments-source (root only); file attachments: sudo -n github-app-token attachment" || ok=0
  fi
  [ -f "$f" ] && cp -p "$f" "$bk/global.post"
  i=0
  for cfg in "${cfgs[@]}"; do i=$((i + 1)); cp -p "$cfg" "$bk/local.$i.post"; done
  # Check, as the team user.
  if [ "$ok" = 1 ]; then
    for a in "${APPS[@]}"; do
      read -r owner _ <<< "$a"
      if verify_fill "$owner"; then echo "check: git credential fill for $owner returns the $owner installation token"
      else echo "check FAILED: git credential fill for $owner does not return the $owner token"; ok=0; fi
    done
    if [ "$(asuser env PATH="$TEAM_PATH" bash -c 'command -v gh')" = "$LINK" ]; then
      echo "check: with the team PATH, gh resolves to $LINK -> $(readlink "$LINK")"
    else echo "check FAILED: with the team PATH ($TEAM_PATH) gh does not resolve to $LINK"; ok=0; fi
  fi
  if [ "$ok" != 1 ]; then
    ev "CUTOVER FAILED; rolling back"
    cmd_rollback_locked
    die "cut-over failed and was rolled back"
  fi
  ev "CUTOVER done (by ${SUDO_USER:-$(id -un)})"
  echo "cut over. Processes that started before this keep the old gh until they look it up again: a long-running bash keeps its command hash; restart the team's sessions and daemons to be sure. Undo: sudo github-app-token rollback"
}

cmd_rollback() {
  [ "$(id -u)" = 0 ] || [ -n "$T_HOME_CONF" ] || die "run as root (sudo)"
  exec 9>"$STATE/lock"; flock -w 60 9 || die "another github-app-token run holds $STATE/lock"
  cmd_rollback_locked
}
cmd_rollback_locked() {
  local bk f i cfg rc=0
  bk="$(cat "$CUT/active" 2>/dev/null)"
  [ -n "$bk" ] && [ -d "$bk" ] || die "no active cut-over (no $CUT/active)"
  if [ -L "$LINK" ] && [ "$(readlink "$LINK")" = "$LIBEXEC/gh" ]; then
    mv -f "$LINK" "$bk/gh.link" && echo "rollback: $LINK moved to $bk/gh.link"
  elif [ -e "$LINK" ] || [ -L "$LINK" ]; then
    echo "rollback: $LINK is not the github-app-token symlink; left as is"; rc=1
  fi
  f="$(global_file)"
  if [ -f "$bk/global.post" ] && cmp -s "$f" "$bk/global.post"; then
    restore "$bk/global.pre" "$f" && echo "rollback: $f restored byte for byte" || rc=1
  elif [ -e "$bk/global.absent" ] && [ -f "$f" ]; then
    readd --global -- "$HKEY" "$bk/global.helper" && readd --global -- "$PKEY" "$bk/global.usehttppath" || rc=1
    echo "rollback: $f did not exist before the cut-over; the keys were reset to their saved values"
  else
    readd --global -- "$HKEY" "$bk/global.helper" && readd --global -- "$PKEY" "$bk/global.usehttppath" || rc=1
    echo "rollback: $f changed after the cut-over; $HKEY and $PKEY set back to their saved values, the other changes kept"
  fi
  i=1
  while [ -f "$bk/local.$i.path" ]; do
    cfg="$(cat "$bk/local.$i.path")"
    if cmp -s "$cfg" "$bk/local.$i.post"; then
      restore "$bk/local.$i.pre" "$cfg" && echo "rollback: $cfg restored byte for byte" || rc=1
    else
      readd --file "$cfg" -- credential.helper "$bk/local.$i.helper" || rc=1
      echo "rollback: $cfg changed after the cut-over; credential.helper set back to its saved values, the other changes kept"
    fi
    i=$((i + 1))
  done
  if [ -f "$bk/attachments-source.path" ] && { [ -e "$bk/attachments-source" ] || [ -L "$bk/attachments-source" ]; }; then
    f="$(cat "$bk/attachments-source.path")"
    if [ -e "$f" ] || [ -L "$f" ]; then
      echo "rollback: $f exists again; the saved token stays in $bk/attachments-source"; rc=1
    else
      mv "$bk/attachments-source" "$f" && echo "rollback: $f put back" || rc=1
    fi
  fi
  mv -f "$CUT/active" "$bk/rolled-back"
  printf '%s by %s\n' "$(iso "$NOW")" "${SUDO_USER:-$(id -un)}" >> "$bk/rolled-back"
  ev "ROLLBACK of $bk rc=$rc (by ${SUDO_USER:-$(id -un)})"
  return "$rc"
}

cmd_status() {
  local a owner o left src=''
  st_load
  echo "github-app-token ($CONF, team user $TEAM_USER)"
  for a in "${APPS[@]}"; do
    read -r owner _ <<< "$a"; o="$(lc "$owner")"
    left="$(token_left "$o")"
    printf '  %-20s token %s, minted %s, valid %s min more%s\n' "$owner" \
      "$( [ -s "$OUT/$o.token" ] && stat -c '%A %U:%G' "$OUT/$o.token" || echo missing)" \
      "$(iso "$(g "minted_$o" 0)")" $((left / 60)) "$( [ "$(g "fail_$o" 0)" = 1 ] && echo ", FAILING since $(iso "$(g "fail_since_$o")")")"
  done
  echo "  owners: $(paste -sd' ' "$OUT/owners" 2>/dev/null || echo missing); default owner: $(cat "$OUT/default-owner" 2>/dev/null || echo missing)"
  if [ -e "$OUT/mint-failed" ]; then echo "  marker: $(cat "$OUT/mint-failed")"; else echo "  no failure marker"; fi
  printf '  last run %s, heartbeat %ss ago\n' "$(iso "$(g last_run 0)")" $((NOW - $(cat "$STATE/heartbeat" 2>/dev/null || echo 0)))
  command -v systemctl >/dev/null && echo "  timer github-app-token.timer: $(systemctl is-active github-app-token.timer 2>/dev/null)"
  echo "  paging: page-cmd ${PAGE_CMD:-(unset)}; ntfy-url-file ${NTFY_URL_FILE:-(unset)}$( [ -z "$PAGE_CMD$NTFY_URL_FILE" ] && echo '; failures are only logged')"
  if [ -e "$CUT/active" ]; then echo "cut-over: ACTIVE since $(basename "$(cat "$CUT/active")") (backup $(cat "$CUT/active"))"
  else echo "cut-over: not active (the team user's gh and git use their previous credentials)"; fi
  echo "  $LINK: $(readlink "$LINK" 2>/dev/null || { [ -e "$LINK" ] && echo 'a file' || echo absent; })"
  [ -n "$ATT_SRC" ] && src="; the team user's copy $ATT_SRC: $( [ -e "$ATT_SRC" ] && echo present || echo absent)"
  echo "  attachments token $ATT_TOKEN_FILE: $( [ -s "$ATT_TOKEN_FILE" ] && stat -c '%A %U:%G' "$ATT_TOKEN_FILE" || echo missing)$src"
  echo "  global $HKEY: $(gitu config --global --get-all "$HKEY" 2>/dev/null | sed 's/^$/(empty)/' | paste -sd'|' -)"
  echo "  global $PKEY: $(gitu config --global --get-all "$PKEY" 2>/dev/null | paste -sd'|' -)"
  while IFS= read -r cfg; do
    echo "  $cfg credential.helper: $(gitu config --file "$cfg" --get-all credential.helper 2>/dev/null | sed 's/^$/(empty)/' | paste -sd'|' -)"
  done < <(local_configs)
  echo "last events:"; tail -8 "$STATE/events.log" 2>/dev/null | sed 's/^/  /'
}

# --- attachment download (exit codes in the header) -----------------------------------------
attlog() {
  [ -e "$ATT_LOG" ] || install -m 640 /dev/null "$ATT_LOG" 2>/dev/null
  printf '%s attachment by=%s url=%s out=%s size=%s http=%s exit=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${SUDO_USER:-$(id -un)}" \
    "$A_URL" "${A_OUT:--}" "${A_SIZE:--}" "${A_HTTP:--}" "$1" >> "$ATT_LOG" 2>/dev/null
}
afail() { local rc="$1"; shift; echo "github-app-token attachment: $*" >&2; attlog "$rc"; exit "$rc"; }
cmd_attachment() {
  local url="${1:-}" out="${2:-}" auth path base dir root rdir final tok='' code rc ans grc stage
  # The log never gets the query: a signed image URL carries its credential there.
  A_URL="$(printf '%s' "${url%%[?#]*}" | tr -cd '[:graph:]' | head -c 300)"; A_URL="${A_URL:--}"; A_OUT='' A_SIZE='' A_HTTP=''
  [ $# -eq 2 ] && [ -n "$url" ] && [ -n "$out" ] || afail 2 "usage: github-app-token attachment <url> <absolute output path>"
  # The URL.
  if [[ $url =~ ^https://github\.com/user-attachments/(files|assets)/[A-Za-z0-9/._-]+$ ]]; then
    path="${url#https://github.com/}"
    case "/$path/" in *//*|*/.*) afail 3 "URL refused: an empty or dot-leading path segment: $A_URL" ;; esac
    auth=token
  elif [[ $url =~ ^https://private-user-images\.githubusercontent\.com/[0-9]+/[0-9]+-[0-9A-Fa-f-]+\.[A-Za-z0-9]+\?jwt=[A-Za-z0-9._-]+$ ]]; then
    auth=none
  else
    afail 3 "URL refused (only https://github.com/user-attachments/files|assets/... or a signed https://private-user-images.githubusercontent.com/...?jwt=... URL): $A_URL"
  fi
  # The output path.
  case "$out" in /*) ;; *) afail 4 "the output path must be absolute: $out" ;; esac
  base="${out##*/}"; dir="${out%/*}"; [ -n "$dir" ] || dir=/
  [[ $base =~ ^[A-Za-z0-9_-][A-Za-z0-9._-]{0,200}$ ]] || afail 4 "file name refused (letters, digits, . _ - only, not starting with a dot): $base"
  root="$(realpath -e -- "$ATT_ROOT" 2>/dev/null)" || afail 4 "attach-root $ATT_ROOT does not exist"
  rdir="$(realpath -e -- "$dir" 2>/dev/null)" || afail 4 "directory $dir does not exist"
  [ -d "$rdir" ] || afail 4 "$dir is not a directory"
  case "$rdir/" in "$root"/*) ;; *) afail 4 "$dir resolves to $rdir, outside $root" ;; esac
  final="$rdir/$base"; A_OUT="$final"
  [ -L "$final" ] && afail 4 "$final is a symlink"
  if [ -e "$final" ] && [ ! -f "$final" ]; then afail 4 "$final exists and is not a regular file"; fi
  ans="$(asuser env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR -u GIT_CEILING_DIRECTORIES git -C "$rdir" rev-parse --is-inside-work-tree --is-inside-git-dir 2>&1)"; grc=$?
  if [ "$grc" -ne 0 ] && [[ $ans != *"not a git repository"* ]]; then afail 4 "cannot tell whether $rdir is inside a git repository: ${ans%%$'\n'*}"; fi
  [[ $'\n'"$ans"$'\n' == *$'\n'true$'\n'* ]] && afail 4 "$rdir is inside a git repository; attachments may carry personal data and never go inside one"
  # The token (github.com only).
  if [ "$auth" = token ]; then
    IFS= read -r tok 2>/dev/null < "$ATT_TOKEN_FILE"
    tok="${tok//[[:space:]]/}"
    [ -n "$tok" ] || afail 5 "no token in $ATT_TOKEN_FILE"
  fi
  # Download into the root-only staging file; one download at a time, so the staging file
  # has a fixed name and is emptied after every run instead of deleted.
  mkdir -p "$STATE/attach" && chmod 700 "$STATE/attach" || afail 8 "cannot create $STATE/attach"
  exec 8>"$STATE/attach/lock"
  flock -w "$ATT_TIMEOUT" 8 || afail 6 "another download held $STATE/attach/lock for $ATT_TIMEOUT s"
  stage="$STATE/attach/staging"
  : > "$stage"; : > "$STATE/attach/curl.err"
  if [ -n "$FETCH_CMD" ]; then
    code="$(printf '%s\n' "$tok" | "$FETCH_CMD" "$url" "$stage" "$auth" "$ATT_MAX" 2>"$STATE/attach/curl.err")"; rc=$?
  elif [ "$auth" = token ]; then
    code="$(printf 'Authorization: token %s\n' "$tok" | curl -q -sS -L --proto =https --proto-redir =https --max-redirs 5 \
            -m "$ATT_TIMEOUT" --max-filesize "$ATT_MAX" -H @- -A github-app-token -o "$stage" -w '%{http_code}' --url "$url" 2>"$STATE/attach/curl.err" 8>&-)"; rc=$?
  else
    code="$(curl -q -sS -L --proto =https --proto-redir =https --max-redirs 5 \
            -m "$ATT_TIMEOUT" --max-filesize "$ATT_MAX" -A github-app-token -o "$stage" -w '%{http_code}' --url "$url" 2>"$STATE/attach/curl.err" 8>&-)"; rc=$?
  fi
  tok=''
  A_HTTP="${code:-000}"; A_SIZE="$(stat -c %s "$stage")"
  if [ "$rc" = 63 ] || [ "$A_SIZE" -gt "$ATT_MAX" ]; then : > "$stage"; afail 7 "larger than $ATT_MAX bytes; nothing written"; fi
  if [ "$rc" != 0 ] || [ "$A_HTTP" != 200 ]; then
    : > "$stage"; afail 6 "download failed: HTTP $A_HTTP, curl exit $rc $(head -c 200 "$STATE/attach/curl.err" | tr '\n' ' ')"
  fi
  # Place it as the team user: .part beside the target, then one rename.
  if ! asuser bash -c 'umask 077; cat > "$1/$2.part" && chmod 600 "$1/$2.part" && mv -f -T "$1/$2.part" "$1/$2"' _ "$rdir" "$base" < "$stage" 8>&-; then
    : > "$stage"; afail 8 "could not write $final (a partial $final.part may be left)"
  fi
  : > "$stage"
  attlog 0
  printf '%s\n' "$final"
}

cmd_test_page() {
  page "github-app-token test page" "Test page from github-app-token on $(uname -n) at $(hhmm "$NOW"). No action needed." && echo "test page accepted ($PAGED_VIA)"
}

case "$1" in
  mint) cmd_mint ;;
  check) cmd_check ;;
  status) cmd_status ;;
  cutover) cmd_cutover ;;
  rollback) cmd_rollback ;;
  test-page) cmd_test_page ;;
  attachment) shift; cmd_attachment "$@" ;;
esac
