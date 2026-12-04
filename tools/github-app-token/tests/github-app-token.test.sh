#!/bin/bash
# Tests for tools/github-app-token, run as an ordinary user: a fake GitHub API on 127.0.0.1 that
# checks the JWT signatures with throwaway keys, a stand-in page-cmd, a controlled clock
# (GAT_NOW) for the paging decisions, a scratch HOME with a fixture global git config, and
# scratch repositories with repository-local credential helper lines. Nothing here talks to
# GitHub or any other host, pages anyone, or writes the live git config (checked at the end).
# Usage: bash tools/github-app-token/tests/github-app-token.test.sh
# Files: ${XDG_CACHE_HOME:-$HOME/.cache}/github-app-token-test, reused and reset on the next
# run by moving files aside into old/, never by deleting.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
SRC="$(cd "$here/.." && pwd)"
GAT="$SRC/github-app-token.sh"
D="${XDG_CACHE_HOME:-$HOME/.cache}/github-app-token-test"
# Inherited git and gh settings could point the scratch runs at a live config or a live token.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_CONFIG GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM \
  GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GH_TOKEN GITHUB_TOKEN GH_REPO GH_HOST
for c in openssl curl jq git python3 setpriv flock realpath; do
  command -v "$c" >/dev/null || { echo "missing command: $c (the test needs it; nothing was run)"; exit 2; }
done
LIVE=("$HOME/.gitconfig" "${XDG_CONFIG_HOME:-$HOME/.config}/git/config")
live_sum() { sha256sum "${LIVE[@]}" 2>/dev/null; }
LIVE_BEFORE="$(live_sum)"
mkdir -p "$D/api" "$D/keys" "$D/bin" "$D/fakecurl" "$D/libexec" "$D/libexec-broken" "$D/linkbin" "$D/run" "$D/state" \
  "$D/run-notok" "$D/run-orgonly" "$D/run-default" "$D/team-home/.config/git" "$D/repos" "$D/empty" "$D/old" \
  "$D/team-home/secrets" "$D/att" "$D/aroot/dl/adir" "$D/aroot/repo/sub" "$D/outside"
pass=0 fail=0
ok()  { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); echo "FAIL: $*"; }

# --- fixtures -----------------------------------------------------------------------------
for k in a b; do
  [ -s "$D/keys/$k.pem" ] || openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$D/keys/$k.pem" 2>/dev/null
  openssl pkey -in "$D/keys/$k.pem" -pubout -out "$D/keys/$k.pub" 2>/dev/null
done
printf '111 %s\n' "$D/keys/a.pub" > "$D/api/inst.9001"
printf '222 %s\n' "$D/keys/b.pub" > "$D/api/inst.9002"
echo ok > "$D/api/mode.9001"; echo ok > "$D/api/mode.9002"; : > "$D/api/log"
[ -e "$D/api/port" ] && mv -f "$D/api/port" "$D/old/port"
python3 -I "$here/fake-github-api.py" "$D/api" "$$" &
API_PID=$!
trap 'kill "$API_PID" 2>/dev/null' EXIT
trap 'exit 143' TERM INT HUP
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$D/api/port" ] && break; sleep 1; done
PORT="$(cat "$D/api/port" 2>/dev/null)"
[ -n "$PORT" ] || { echo "the fake GitHub API did not start"; exit 2; }

# The stand-in page-cmd records every call; it fails while $D/page-fail exists.
cat > "$D/bin/page" <<EOF
#!/bin/bash
printf '%s|%s|%s\n' "\$1" "\$2" "\$3" >> "$D/pages"
[ ! -e "$D/page-fail" ]
EOF
cat > "$D/bin/fake-gh" <<'EOF'
#!/bin/bash
printf 'GH_TOKEN=%s\n' "${GH_TOKEN:-}"
for a in "$@"; do printf 'ARG=%s\n' "$a"; done
EOF
# Put first on PATH where a push must not happen: records the call, reaches nothing.
cat > "$D/fakecurl/curl" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$D/curl-calls"
exit 7
EOF
# Stand-ins for the credentials the team user had before the cut-over: a global helper (gh's
# stored account) and a repository-local one.
cat > "$D/bin/stored-helper" <<'EOF'
#!/bin/bash
cat > /dev/null
[ "${1:-}" = get ] && printf 'username=stored\npassword=stored-account\n'
exit 0
EOF
cat > "$D/bin/local-helper" <<EOF
#!/bin/bash
cat > /dev/null
[ "\${1:-}" = get ] && printf 'username=x-access-token\npassword=%s\n' "\$(cat "$D/team-home/.config/git/local-credential")"
exit 0
EOF
# The installed wrapper and helper read /run/github-app-token; the test copies point them at $D/run.
cat > "$D/libexec/gh" <<EOF
#!/bin/bash
GITHUB_APP_TOKEN_DIR="$D/run" GITHUB_APP_TOKEN_REAL_GH="$D/bin/fake-gh" exec "$SRC/gh" "\$@"
EOF
cat > "$D/libexec/git-credential-app" <<EOF
#!/bin/bash
GITHUB_APP_TOKEN_DIR="$D/run" exec "$SRC/git-credential-app" "\$@"
EOF
cat > "$D/bin/fake-fetch" <<EOF
#!/bin/bash
# <url> <out> token|none <max bytes>; the token on stdin. Records what it got; prints the HTTP status.
IFS= read -r tok
printf 'auth=%s toklen=%s url=%s\n' "\$3" "\${#tok}" "\$1" >> "$D/fetches"
case "\$1" in
  *e404*) echo 404 ;;
  *big*) head -c 2000 /dev/zero > "\$2"; echo 200 ;;
  *) printf 'content of %s\n' "\$1" > "\$2"; echo 200 ;;
esac
EOF
cp "$D/libexec/gh" "$D/libexec-broken/gh"
printf '#!/bin/bash\ncat > /dev/null\n' > "$D/libexec-broken/git-credential-app"
chmod +x "$D/bin/page" "$D/bin/fake-gh" "$D/fakecurl/curl" "$D/bin/stored-helper" "$D/bin/local-helper" "$D/bin/fake-fetch" \
  "$D/libexec/gh" "$D/libexec/git-credential-app" "$D/libexec-broken/gh" "$D/libexec-broken/git-credential-app"

CONF="$D/conf"
writeconf() { # [libexec dir] [api url] [key for Example-Org]
  printf '%s\n' "app Example-Org 111 9001 ${3:-$D/keys/a.pem}" "app example-tools 222 9002 $D/keys/b.pem" \
    "user $(id -un)" "out $D/run" "state $D/state" "api ${2:-http://127.0.0.1:$PORT}" \
    "attempts 2" "retry-wait 0" "page-tz UTC" "page-hours 0700-2200" "remind 3600" \
    "libexec ${1:-$D/libexec}" "link-dir $D/linkbin" "home $D/team-home" "team-path $D/linkbin:/usr/bin:/bin" \
    "page-cmd $D/bin/page" "attachments-token $D/att/token" "attachments-source $D/team-home/secrets/attachments-token" \
    "attach-root $D/aroot" "attach-max-bytes 1000" "attach-timeout 10" "log $D/attach.log" "attach-fetch-cmd $D/bin/fake-fetch" \
    "local-repo $D/repos/app-a" "local-repo $D/repos/app-b" "local-repo $D/repos/app-a-wt" "local-repo $D/repos/missing" > "$CONF"
}
drop() { grep -v -e "$1" "$CONF" > "$CONF.tmp"; mv -f "$CONF.tmp" "$CONF"; }
add() { printf '%s\n' "$@" >> "$CONF"; }
DAY="$(date -u -d '2030-01-07 00:00' +%s)"
H() { echo $((DAY + $1 * 3600 + ${2:-0} * 60)); }
mint() { GAT_CONF="$CONF" GAT_NOW="$1" "$GAT" mint >/dev/null 2>&1; }
gat() { GAT_CONF="$CONF" "$GAT" "$@"; }
npages() { wc -l < "$D/pages"; }
lastpage() { tail -1 "$D/pages"; }
tok() { cat "$D/run/$1.token" 2>/dev/null; }
apilog() { grep -c "^$1 .* $2\$" "$D/api/log"; }
events() { cat "$D/state/events.log" 2>/dev/null; }
reset_mint() {
  : > "$D/pages"; : > "$D/state/state"; : > "$D/api/log"; echo ok > "$D/api/mode.9001"; echo ok > "$D/api/mode.9002"
  [ -e "$D/run/mint-failed" ] && mv -f "$D/run/mint-failed" "$D/old/mint-failed"
  [ -e "$D/state/events.log" ] && mv -f "$D/state/events.log" "$D/old/events.log"
  [ -e "$D/page-fail" ] && mv -f "$D/page-fail" "$D/old/page-fail"
  writeconf
}

# --- 0. configuration refusals ----------------------------------------------------------------
reset_mint; mint "$(H 9)"; before="$(tok example-org)"; : > "$D/api/log"
drop '^user '
out="$(GAT_CONF="$CONF" GAT_NOW="$(H 10)" "$GAT" mint 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q "no 'user <team user>' line" <<< "$out" && [ "$(tok example-org)" = "$before" ] && [ ! -s "$D/api/log" ] && ok || bad "0a config without user: rc=$rc $out"
out="$(gat status 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q "no 'user" <<< "$out" && ok || bad "0b status without user: rc=$rc $out"
writeconf; drop '^user '; add 'user no-such-user-gat-test'
out="$(gat mint 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q 'no user no-such-user-gat-test' <<< "$out" && ok || bad "0c unknown user: rc=$rc $out"
writeconf; add "app ../x 333 9003 $D/keys/a.pem"
out="$(gat mint 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q 'bad line' <<< "$out" && [ ! -e "$D/x.token" ] && ok || bad "0d bad owner: rc=$rc $out"
writeconf; add "app EXAMPLE-TOOLS 333 9003 $D/keys/a.pem"
out="$(gat mint 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q 'two app lines' <<< "$out" && ok || bad "0e duplicate owner: rc=$rc $out"
out="$(gat 2>&1)"; rc=$?; [ "$rc" = 2 ] && grep -q '^usage:' <<< "$out" && ok || bad "0f usage: rc=$rc $out"
[ ! -s "$D/api/log" ] && ok || bad "0g a refused run called the API: $(cat "$D/api/log")"

# --- 1. mint ------------------------------------------------------------------------------
reset_mint
mint "$(H 10)"; rc=$?
[ "$rc" = 0 ] && [[ $(tok example-org) == ghs_fake9001n* ]] && [[ $(tok example-tools) == ghs_fake9002n* ]] && ok || bad "1a mint rc=$rc org=$(tok example-org | head -c 20) tools=$(tok example-tools | head -c 20)"
[ "$(stat -c %a "$D/run/example-org.token")" = 440 ] && [ "$(stat -c %a "$D/run/example-tools.token")" = 440 ] && [ "$(stat -c %a "$D/run")" = 750 ] && ok || bad "1b modes: $(stat -c %a "$D/run" "$D/run/example-org.token")"
[ "$(stat -c %g "$D/run/example-org.token")" = "$(id -g)" ] && ok || bad "1c token group"
[ "$(apilog 9001 201)" = 1 ] && [ "$(apilog 9002 201)" = 1 ] && ok || bad "1d the fake API did not verify one JWT per App: $(cat "$D/api/log")"
grep -q '^Example-Org ok minted' "$D/run/status" && grep -q '^example-tools ok minted' "$D/run/status" && [ ! -e "$D/run/mint-failed" ] && [ "$(npages)" = 0 ] && ok || bad "1e status/marker/pages: $(cat "$D/run/status")"
before="$(tok example-org)"; mint "$(H 10 30)"
[ "$(tok example-org)" != "$before" ] && [ "$(find "$D/run" -name '.*' -type f | wc -l)" = 0 ] && ok || bad "1f second mint did not replace the token or left a temporary file"
[ "$(stat -c %a "$D/run/status")" = 440 ] && ok || bad "1g status mode"
[ "$(cat "$D/run/owners")" = "$(printf 'example-org\nexample-tools')" ] && [ "$(cat "$D/run/default-owner")" = example-org ] \
  && [ "$(stat -c %a "$D/run/owners")" = 440 ] && [ "$(stat -c %a "$D/run/default-owner")" = 440 ] \
  && [ "$(stat -c %g "$D/run/owners")" = "$(id -g)" ] && ok || bad "1h owners/default-owner: $(cat "$D/run/owners" "$D/run/default-owner" 2>&1)"
! grep -q 'ghs_fake' "$D/state/events.log" "$D/run/status" && ok || bad "1i a token reached the event log or the status file"

# --- 2. one App fails: keep its old token, marker, page once, remind in hours, resolve ------
reset_mint; mint "$(H 9)"; tools_old="$(tok example-tools)"; org_old="$(tok example-org)"
echo 500 > "$D/api/mode.9002"
mint "$(H 10)"; rc=$?
[ "$rc" = 1 ] && [ "$(tok example-tools)" = "$tools_old" ] && [ "$(tok example-org)" != "$org_old" ] && ok || bad "2a rc=$rc or tokens wrong"
[ "$(apilog 9002 500)" = 2 ] && ok || bad "2b attempts against 9002: $(apilog 9002 500)"
grep -q 'example-tools' "$D/run/mint-failed" && grep -q 'HTTP 500' "$D/run/mint-failed" && [ "$(stat -c %a "$D/run/mint-failed")" = 440 ] && ok || bad "2c marker: $(cat "$D/run/mint-failed" 2>&1)"
[ "$(npages)" = 1 ] && [[ $(lastpage) == "page|GitHub App token minting failed|"*"example-tools"*"HTTP 500"*"Not cut over"* ]] && ok || bad "2d first page: $(lastpage)"
grep -q '^example-tools FAILED since' "$D/run/status" && grep -q '^Example-Org ok' "$D/run/status" && ok || bad "2e status file: $(cat "$D/run/status")"
mint "$(H 10 30)"; [ "$(npages)" = 1 ] && ok || bad "2f paged again within the reminder interval"
mint "$(H 11 1)"; [ "$(npages)" = 2 ] && ok || bad "2g no reminder in hours after an hour: $(npages)"
mint "$(H 23)"; mint "$(H 23 59)"; [ "$(npages)" = 2 ] && ok || bad "2h reminded outside page-hours"
echo ok > "$D/api/mode.9002"
mint "$(H 24 30)"; rc=$?
[ "$rc" = 0 ] && [[ $(lastpage) == "resolve|GitHub App token minting failed|Minting works again"* ]] && [ ! -e "$D/run/mint-failed" ] && [ -s "$D/state/mint-failed.last" ] && ok || bad "2i recovery: rc=$rc $(lastpage)"
mint "$(H 25)"; [ "$(npages)" = 3 ] && ok || bad "2j pages after recovery"

# --- 2b. paging channels ------------------------------------------------------------------------
# A failed page-cmd does not count as paged: the next run pages again, even outside page-hours.
reset_mint; mint "$(H 0)"; echo 500 > "$D/api/mode.9002"; : > "$D/page-fail"
mint "$(H 1)"; mint "$(H 1 30)"
[ "$(npages)" = 2 ] && events | grep -q 'PAGE page-cmd rc=1 ' && events | grep -q 'NOT PAGED (page-cmd failed, no ntfy-url-file)' && ok || bad "2k failed page-cmd: $(npages) pages"
mv -f "$D/page-fail" "$D/old/page-fail"
mint "$(H 2)"; mint "$(H 2 30)"
[ "$(npages)" = 3 ] && ok || bad "2l after page-cmd works again: $(npages) pages (want 3: one delivered, no reminder outside page-hours)"
# Neither page-cmd nor ntfy-url-file: logged as NOT PAGED, the marker stays.
reset_mint; drop '^page-cmd '; echo 500 > "$D/api/mode.9002"
mint "$(H 12)"; rc=$?
[ "$rc" = 1 ] && events | grep -q 'NOT PAGED (no page-cmd or ntfy-url-file) GitHub App token minting failed' && [ -s "$D/run/mint-failed" ] && [ "$(npages)" = 0 ] && ok || bad "2m no paging configured: rc=$rc $(events | tail -2)"
# ntfy-url-file values that are not an https://host/topic URL: refused and logged, no push attempted.
reset_mint; drop '^page-cmd '; add "ntfy-url-file $D/ntfy-url"; : > "$D/curl-calls"
i=0
for u in 'http://127.0.0.1:9/topic' 'https://127.0.0.1:9/topic extra' 'https://host.invalid/a/b' '-K/etc/passwd' \
  'file:///etc/passwd' 'https://host.invalid/topic?x=1' 'https://host.invalid/topic#x' ''; do
  printf '%s\n' "$u" > "$D/ntfy-url"; i=$((i + 1))
  PATH="$D/fakecurl:$PATH" GAT_CONF="$CONF" GAT_NOW="$(H 12 "$i")" "$GAT" mint >/dev/null 2>&1
  [ "$(events | grep -c "DIRECT-PUSH-FAILED (no https://host/topic URL in $D/ntfy-url)")" = "$i" ] && ok || bad "2n ntfy URL $i not refused: $u"
done
! grep -q -- '--data-raw' "$D/curl-calls" && [ -s "$D/run/mint-failed" ] && [ "$(npages)" = 0 ] && ok || bad "2o a push was attempted: $(grep -- '--data-raw' "$D/curl-calls")"
# test-page goes through the same path.
reset_mint
out="$(gat test-page 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'test page accepted (page-cmd)' <<< "$out" && [[ $(lastpage) == "page|github-app-token test page|Test page from github-app-token"* ]] && ok || bad "2p test-page: rc=$rc $out"
drop '^page-cmd '; out="$(gat test-page 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'NOT PAGED (no page-cmd or ntfy-url-file)' <<< "$out" && ok || bad "2q test-page without paging: rc=$rc $out"

# --- 3. a wrong key is refused by the API (the fake checks the signature) ------------------
reset_mint; writeconf "$D/libexec" "http://127.0.0.1:$PORT" "$D/keys/b.pem"
mint "$(H 12)"; rc=$?
[ "$rc" = 1 ] && grep -q 'Example-Org: HTTP 401' "$D/run/mint-failed" && [ "$(apilog 9001 401-signature)" = 2 ] && ok || bad "3 wrong key: rc=$rc $(cat "$D/run/mint-failed" 2>&1) $(cat "$D/api/log")"

# --- 4. API unreachable, key missing --------------------------------------------------------
reset_mint; writeconf "$D/libexec" "http://127.0.0.1:1"
mint "$(H 12)"; rc=$?
[ "$rc" = 1 ] && grep -q 'no answer from http://127.0.0.1:1' "$D/run/mint-failed" && ok || bad "4a unreachable: $(cat "$D/run/mint-failed" 2>&1)"
reset_mint; writeconf "$D/libexec" "http://127.0.0.1:$PORT" "$D/keys/none.pem"
mint "$(H 12)"; rc=$?
[ "$rc" = 1 ] && grep -q 'private key .*none.pem not readable' "$D/run/mint-failed" && [ "$(apilog 9001 201)" = 0 ] && ok || bad "4b missing key: $(cat "$D/run/mint-failed" 2>&1)"

# --- 5. check -------------------------------------------------------------------------------
reset_mint; mint "$(H 13)"
out="$(gat check 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(grep -c 'token works (HTTP 200)' <<< "$out")" = 2 ] && ! grep -q 'ghs_fake' <<< "$out" && ok || bad "5 check: rc=$rc $out"

# --- 6. gh wrapper ---------------------------------------------------------------------------
ORG="$(tok example-org)"; TOOLS="$(tok example-tools)"
w() { env -u GH_TOKEN -u GITHUB_TOKEN -u GH_REPO "$@"; }
picks() { # <expected token> <gh arguments...>: the wrapper exports that token
  local want="$1" out; shift
  out="$(w "$D/libexec/gh" "$@")"
  grep -qx "GH_TOKEN=$want" <<< "$out"
}
out="$(w "$D/libexec/gh" pr list -R Example-Org/app-a)"
grep -qx "GH_TOKEN=$ORG" <<< "$out" && grep -qx 'ARG=Example-Org/app-a' <<< "$out" && ok || bad "6a default token: $(head -c 200 <<< "$out")"
out="$(w GH_TOKEN=caller "$D/libexec/gh" api user)"; grep -qx 'GH_TOKEN=caller' <<< "$out" && ok || bad "6b caller GH_TOKEN replaced"
out="$(w GITHUB_TOKEN=caller "$D/libexec/gh" api user)"; grep -qx 'GH_TOKEN=' <<< "$out" && ok || bad "6c GITHUB_TOKEN caller overridden"
picks "$TOOLS" api repos/example-tools/app-b && ok || bad "6d example-tools argument"
picks "$TOOLS" pr list -R Example-Tools/app-b && ok || bad "6e upper-case owner"
out="$(w GH_REPO=example-tools/app-b "$D/libexec/gh" pr list)"; grep -qx "GH_TOKEN=$TOOLS" <<< "$out" && ok || bad "6f GH_REPO"
out="$(w "$D/libexec/gh" issue create --title 'a b  c' --body '')"; grep -qx 'ARG=a b  c' <<< "$out" && grep -qx 'ARG=' <<< "$out" && ok || bad "6g arguments not passed through: $out"
out="$(w GITHUB_APP_TOKEN_DIR="$D/empty" GITHUB_APP_TOKEN_REAL_GH="$D/bin/fake-gh" "$SRC/gh" pr list 2>&1)"; rc=$?
[ "$rc" = 4 ] && ! grep -q '^GH_TOKEN' <<< "$out" && grep -q 'Not falling back' <<< "$out" && ! grep -q 'No such file' <<< "$out" && ok || bad "6h missing token: rc=$rc $out"
# Each form names example-tools: after "/", "=", ":" or a space, or at the start.
i=0
for form in 'repo clone https://github.com/example-tools/app-b' 'pr list --repo=example-tools/app-b' 'api /repos/example-tools/app-b/pulls' \
  'search issues repo:example-tools/app-b' 'api -f q=example-tools/app-b' 'repo view github.com/EXAMPLE-TOOLS/app-b'; do
  i=$((i + 1)); read -r -a args <<< "$form"
  picks "$TOOLS" "${args[@]}" && ok || bad "6i form $i did not pick example-tools: $form"
done
picks "$TOOLS" issue create --body 'see example-tools/app-b' && ok || bad "6j owner after a space inside an argument"
# A longer name that contains an owner's name is not that owner: the default owner's token.
i=0
for form in 'api repos/my-example-tools/x' 'api repos/example-tools-extra/x' 'pr list -R example-toolsx/y' \
  'pr list --repo=xexample-tools/y' 'api example-tools' 'api repos/example-tools'; do
  i=$((i + 1)); read -r -a args <<< "$form"
  picks "$ORG" "${args[@]}" && ok || bad "6k form $i matched example-tools: $form"
done
out="$(w GH_REPO=example-tools/app-b "$D/libexec/gh" pr view 1 -R Example-Org/app-a)"; grep -qx "GH_TOKEN=$TOOLS" <<< "$out" && ok || bad "6l GH_REPO is checked first"
# The default comes from default-owner, not from the order of owners.
printf 'example-org\nexample-tools\n' > "$D/run-default/owners"; printf 'example-tools\n' > "$D/run-default/default-owner"
cp -f "$D/run/example-org.token" "$D/run/example-tools.token" "$D/run-default/"
out="$(w GITHUB_APP_TOKEN_DIR="$D/run-default" GITHUB_APP_TOKEN_REAL_GH="$D/bin/fake-gh" "$SRC/gh" api user)"
grep -qx "GH_TOKEN=$TOOLS" <<< "$out" && ok || bad "6m default-owner not used"
# A named owner without a token file: exit 4, no other owner's token.
printf 'example-org\nexample-tools\n' > "$D/run-notok/owners"; printf 'example-org\n' > "$D/run-notok/default-owner"
out="$(w GITHUB_APP_TOKEN_DIR="$D/run-notok" GITHUB_APP_TOKEN_REAL_GH="$D/bin/fake-gh" "$SRC/gh" api repos/example-tools/x 2>&1)"; rc=$?
[ "$rc" = 4 ] && grep -q 'example-tools.token' <<< "$out" && ! grep -q '^GH_TOKEN' <<< "$out" && ok || bad "6n named owner without token: rc=$rc $out"

# --- 7. git credential helper ----------------------------------------------------------------
cred() { printf '%b' "$2" | GITHUB_APP_TOKEN_DIR="${3:-$D/run}" "$SRC/git-credential-app" "$1" 2>/dev/null; }
[ "$(cred get 'protocol=https\nhost=github.com\npath=Example-Org/app-a.git\n\n')" = "$(printf 'username=x-access-token\npassword=%s' "$ORG")" ] && ok || bad "7a Example-Org"
[ "$(cred get 'protocol=https\nhost=github.com\npath=example-tools/app-b.git\n\n')" = "$(printf 'username=x-access-token\npassword=%s' "$TOOLS")" ] && ok || bad "7b example-tools"
[ -z "$(cred get 'protocol=https\nhost=github.com\npath=other-owner/app-c.git\n\n')" ] && ok || bad "7c other owner answered"
[ -z "$(cred get 'protocol=https\nhost=gist.github.com\npath=Example-Org/x.git\n\n')" ] && [ -z "$(cred get 'protocol=http\nhost=github.com\npath=Example-Org/x.git\n\n')" ] && ok || bad "7d other host or protocol answered"
[ -z "$(cred get 'protocol=https\nhost=github.com\n\n')" ] && ok || bad "7e no path answered"
[ "$(cred get 'protocol=https\nhost=github.com\npath=Example-Org/x.git\n\n' "$D/run-notok")" = 'quit=1' ] && ok || bad "7f missing token did not stop git"
[ -z "$(cred store 'protocol=https\nhost=github.com\npath=Example-Org/x.git\nusername=u\npassword=p\n\n')" ] && [ -z "$(cred erase 'protocol=https\nhost=github.com\n\n')" ] && ok || bad "7g store/erase"
# An owner not in owners gets no answer, even with a token file beside it.
printf 'example-org\n' > "$D/run-orgonly/owners"; cp -f "$D/run/example-org.token" "$D/run/example-tools.token" "$D/run-orgonly/"
[ -z "$(cred get 'protocol=https\nhost=github.com\npath=example-tools/app-b.git\n\n' "$D/run-orgonly")" ] \
  && [ -n "$(cred get 'protocol=https\nhost=github.com\npath=example-org/app-a.git\n\n' "$D/run-orgonly")" ] && ok || bad "7h owner not in owners answered"
[ -z "$(cred get 'protocol=https\nhost=github.com\npath=example-tools-extra/x.git\n\n')" ] && [ -z "$(cred get 'protocol=https\nhost=github.com\npath=Example-Org/x.git\n\n' "$D/empty")" ] && ok || bad "7i a longer owner name or a missing owners file answered"

# --- 8. cut-over and rollback on a scratch HOME ------------------------------------------------
GBASE="$D/global.base"
printf '%s\n' '[user]' '	name = Example User' '	email = user@example.com' '[credential "https://github.com"]' '	helper = ' \
  "	helper = !$D/bin/stored-helper" '[credential "https://gist.github.com"]' '	helper = ' \
  "	helper = !$D/bin/stored-helper" '[init]' '	templatedir = ~/.config/git/template' > "$GBASE"
LOCAL_HELPER="!$D/bin/local-helper"
G() { HOME="$D/team-home" XDG_CONFIG_HOME="$D/team-home/.config" git "$@"; }
mkrepo() { # <dir>: a repository with one commit
  [ -d "$1/.git" ] || { G init -q --template= "$1" && G -C "$1" -c user.name='Example User' -c user.email=user@example.com \
    -c core.hooksPath=/dev/null -c commit.gpgsign=false commit -q --allow-empty -m init; }
}
reset_git() {
  cp "$GBASE" "$D/team-home/.gitconfig"; chmod 664 "$D/team-home/.gitconfig"
  printf 'old\n' > "$D/team-home/.config/git/local-credential"
  printf 'ghp_fakeclassic\n' > "$D/team-home/secrets/attachments-token"; chmod 600 "$D/team-home/secrets/attachments-token"
  printf 'ghp_fakeclassic\n' > "$D/att/token"; chmod 600 "$D/att/token"
  mkrepo "$D/repos/app-a"; mkrepo "$D/repos/app-b"
  [ -d "$D/repos/app-a-wt" ] || G -C "$D/repos/app-a" worktree add -q --detach "$D/repos/app-a-wt" 2>/dev/null
  for r in app-a app-b; do
    G -C "$D/repos/$r" config --unset-all credential.helper 2>/dev/null
    G -C "$D/repos/$r" config --add credential.helper ''
    G -C "$D/repos/$r" config --add credential.helper "$LOCAL_HELPER"
    G -C "$D/repos/$r" remote remove extra 2>/dev/null
  done
  cp -p "$D/repos/app-a/.git/config" "$D/app-a.pre"; cp -p "$D/repos/app-b/.git/config" "$D/app-b.pre"; cp -p "$D/team-home/.gitconfig" "$D/global.pre"
  [ -L "$D/linkbin/gh" ] || [ -e "$D/linkbin/gh" ] && mv -f "$D/linkbin/gh" "$D/old/gh"
  [ -e "$D/state/cutover/active" ] && mv -f "$D/state/cutover/active" "$D/old/active"
  writeconf
  mint "$(date +%s)"
}
fill() { # <dir> <owner>: password line of git credential fill run in <dir> with the scratch HOME
  printf 'protocol=https\nhost=github.com\npath=%s/r.git\n\n' "$2" | GIT_TERMINAL_PROMPT=0 G -C "$1" credential fill 2>/dev/null | grep '^password='
}
reset_git
ORG="$(tok example-org)"; TOOLS="$(tok example-tools)"
[ "$(fill / Example-Org)" = 'password=stored-account' ] && ok || bad "8a before cut-over the scratch HOME did not use its stored account: $(fill / Example-Org | head -c 40)"
[ "$(fill "$D/repos/app-a" example-tools)" = 'password=old' ] && ok || bad "8b before cut-over app-a did not use its local helper: $(fill "$D/repos/app-a" example-tools | head -c 40)"

touch -d '2 hours ago' "$D/run/example-tools.token"
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'min old' <<< "$out" && cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && [ ! -L "$D/linkbin/gh" ] && ok || bad "8c stale token not refused: rc=$rc $out"
reset_git; printf 'x\n' > "$D/linkbin/gh"
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'it is not ours to replace' <<< "$out" && cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && ok || bad "8d existing gh not refused: rc=$rc $out"
reset_git; writeconf "$D/empty"
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'git-credential-app missing' <<< "$out" && cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && [ ! -L "$D/linkbin/gh" ] && ok || bad "8d2 missing wrapper not refused: rc=$rc $out"

reset_git
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'check: git credential fill for Example-Org' <<< "$out" && grep -q 'check: with the team PATH, gh resolves' <<< "$out" && ok || bad "8e cutover: rc=$rc $out"
[ "$(readlink "$D/linkbin/gh")" = "$D/libexec/gh" ] && ok || bad "8f link: $(readlink "$D/linkbin/gh")"
[ "$(G config --global --get-all credential.https://github.com.helper | paste -sd'|' -)" = "|$D/libexec/git-credential-app" ] \
  && [ "$(G config --global credential.https://github.com.useHttpPath)" = true ] && ok || bad "8g global helper: $(G config --global --get-all credential.https://github.com.helper | paste -sd'|' -)"
[ "$(G config --global --get-all credential.https://gist.github.com.helper | paste -sd'|' -)" = "|!$D/bin/stored-helper" ] && [ "$(G config --global user.email)" = "$(git config --file "$D/global.pre" user.email)" ] && ok || bad "8h unrelated global keys changed"
[ -z "$(G -C "$D/repos/app-a" config --local --get-all credential.helper)" ] && [ -z "$(G -C "$D/repos/app-b" config --local --get-all credential.helper)" ] && ok || bad "8i local helpers not removed"
BK="$(cat "$D/state/cutover/active")"
[ ! -e "$D/team-home/secrets/attachments-token" ] && [ "$(cat "$BK/attachments-source")" = ghp_fakeclassic ] && ok || bad "8i2 the team user's attachments token was not moved into the backup"
grep -q 'CUTOVER start: .* 2 repository config file(s)' "$D/state/events.log" && ok || bad "8j worktree not mapped to its main repository: $(grep CUTOVER "$D/state/events.log" | tail -1)"
ORG="$(tok example-org)"; TOOLS="$(tok example-tools)"
[ "$(fill / Example-Org)" = "password=$ORG" ] && [ "$(fill "$D/repos/app-a" example-tools)" = "password=$TOOLS" ] && [ "$(fill "$D/repos/app-a-wt" example-tools)" = "password=$TOOLS" ] && ok || bad "8k fill after cut-over"
[ "$(cat "$D/team-home/.config/git/local-credential")" = old ] && ok || bad "8l the local helper's credential file was touched"
out="$(gat cutover 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q 'already cut over' <<< "$out" && ok || bad "8m second cutover: $out"
out="$(gat status 2>&1)"; grep -q 'cut-over: ACTIVE' <<< "$out" && grep -q 'owners: example-org example-tools; default owner: example-org' <<< "$out" && ! grep -q 'ghs_fake' <<< "$out" && ok || bad "8n status: $out"

out="$(gat rollback 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ ! -e "$D/linkbin/gh" ] && [ ! -L "$D/linkbin/gh" ] && ok || bad "8o rollback: rc=$rc $out"
cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && cmp -s "$D/repos/app-a/.git/config" "$D/app-a.pre" && cmp -s "$D/repos/app-b/.git/config" "$D/app-b.pre" && ok || bad "8p rollback is not byte-identical"
[ "$(stat -c %a "$D/team-home/.gitconfig")" = "$(stat -c %a "$D/global.pre")" ] && ok || bad "8q mode of the global config changed"
[ "$(fill "$D/repos/app-a" example-tools)" = 'password=old' ] && [ "$(fill / Example-Org)" = 'password=stored-account' ] && ok || bad "8r the previous helpers do not answer again"
[ "$(cat "$D/team-home/secrets/attachments-token")" = ghp_fakeclassic ] && [ "$(stat -c %a "$D/team-home/secrets/attachments-token")" = 600 ] && [ ! -e "$BK/attachments-source" ] && ok || bad "8r2 the attachments token was not put back"
out="$(gat rollback 2>&1)"; rc=$?; [ "$rc" = 1 ] && grep -q 'no active cut-over' <<< "$out" && ok || bad "8s second rollback: $out"

# No root copy of the attachments token: refused, nothing changed.
reset_git; mv -f "$D/att/token" "$D/old/att-token"
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'is missing, and cut-over would move away' <<< "$out" && [ -e "$D/team-home/secrets/attachments-token" ] && cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && ok || bad "8s2 missing root copy not refused: rc=$rc $out"
# A file at the source again at rollback time: kept, the saved token stays in the backup.
reset_git; gat cutover >/dev/null 2>&1; BK="$(cat "$D/state/cutover/active")"
printf 'new\n' > "$D/team-home/secrets/attachments-token"
out="$(gat rollback 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'exists again' <<< "$out" && [ "$(cat "$D/team-home/secrets/attachments-token")" = new ] && [ "$(cat "$BK/attachments-source")" = ghp_fakeclassic ] && ok || bad "8s3 rollback over a new source file: rc=$rc $out"
# No attachments-source configured: cut-over neither requires nor moves an attachments token.
reset_git; mv -f "$D/att/token" "$D/old/att-token"; drop '^attachments-source '
out="$(gat cutover 2>&1)"; rc=$?; BK="$(cat "$D/state/cutover/active" 2>/dev/null)"
[ "$rc" = 0 ] && [ "$(cat "$D/team-home/secrets/attachments-token")" = ghp_fakeclassic ] && [ -n "$BK" ] && [ ! -e "$BK/attachments-source" ] \
  && [ ! -e "$BK/attachments-source.path" ] && ! grep -q 'moved' <<< "$out" && ok || bad "8s4 cut-over without attachments-source: rc=$rc $out"
out="$(gat rollback 2>&1)"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$D/team-home/secrets/attachments-token")" = ghp_fakeclassic ] && cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && ok || bad "8s5 rollback without attachments-source: rc=$rc $out"

# Changes after the cut-over are kept; the keys cut-over changed get their saved values back.
reset_git; gat cutover >/dev/null 2>&1
G config --global user.email changed@example.invalid
G -C "$D/repos/app-a" remote add extra https://example.invalid/x.git
out="$(gat rollback 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q 'changed after the cut-over' <<< "$out" && ok || bad "8t keywise rollback: rc=$rc $out"
[ "$(G config --global --get-all credential.https://github.com.helper | paste -sd'|' -)" = "$(git config --file "$D/global.pre" --get-all credential.https://github.com.helper | paste -sd'|' -)" ] \
  && [ -z "$(G config --global --get-all credential.https://github.com.useHttpPath)" ] && [ "$(G config --global user.email)" = changed@example.invalid ] && ok || bad "8u global keys after keywise rollback"
[ "$(G -C "$D/repos/app-a" config --get-all credential.helper | paste -sd'|' -)" = "|$LOCAL_HELPER" ] && [ "$(G -C "$D/repos/app-a" remote get-url extra)" = https://example.invalid/x.git ] && ok || bad "8v local keys after keywise rollback"

# A cut-over whose check fails rolls itself back.
reset_git; writeconf "$D/libexec-broken"
out="$(gat cutover 2>&1)"; rc=$?
[ "$rc" = 1 ] && grep -q 'check FAILED: git credential fill' <<< "$out" && grep -q 'was rolled back' <<< "$out" && ok || bad "8w failed check: rc=$rc $out"
cmp -s "$D/team-home/.gitconfig" "$D/global.pre" && cmp -s "$D/repos/app-a/.git/config" "$D/app-a.pre" && [ ! -L "$D/linkbin/gh" ] && [ ! -e "$D/state/cutover/active" ] \
  && [ "$(cat "$D/team-home/secrets/attachments-token")" = ghp_fakeclassic ] && ok || bad "8x failed cut-over left changes"

# --- 10. attachment ---------------------------------------------------------------------------
writeconf; printf 'ghp_fakeclassic\n' > "$D/att/token"; chmod 600 "$D/att/token"
: > "$D/fetches"; : > "$D/attach.log"
ln -sfn "$D/outside" "$D/aroot/escape"; ln -sfn "$D/outside/x.csv" "$D/aroot/dl/link"
[ -d "$D/aroot/repo/.git" ] || G init -q --template= "$D/aroot/repo"
att() { GAT_CONF="$CONF" "$GAT" attachment "$@"; }
nf() { wc -l < "$D/fetches"; }
F='https://github.com/user-attachments/files/23456789/report.csv'
A='https://github.com/user-attachments/assets/0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b'
S='https://private-user-images.githubusercontent.com/1234567/987654321-0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b.png?jwt=eyJhbGciOiJIUzI1NiJ9.eyJ4Ijoxfq.abc-DEF_123'
out="$(att "$F" "$D/aroot/dl/a.csv")"; rc=$?
[ "$rc" = 0 ] && [ "$out" = "$D/aroot/dl/a.csv" ] && [ "$(cat "$D/aroot/dl/a.csv")" = "content of $F" ] && [ "$(stat -c %a "$D/aroot/dl/a.csv")" = 600 ] && ok || bad "10a files URL: rc=$rc out=$out"
[ "$(tail -1 "$D/fetches")" = "auth=token toklen=15 url=$F" ] && ok || bad "10b the token did not reach the files download: $(tail -1 "$D/fetches")"
att "$A" "$D/aroot/dl/img" >/dev/null; rc=$?; [ "$rc" = 0 ] && [ -s "$D/aroot/dl/img" ] && ok || bad "10c assets URL: rc=$rc"
att "$S" "$D/aroot/dl/signed.png" >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(tail -1 "$D/fetches")" = "auth=none toklen=0 url=$S" ] && ok || bad "10d signed URL: rc=$rc, $(tail -1 "$D/fetches")"
[ "$(grep -c ' exit=0$' "$D/attach.log")" = 3 ] && ! grep -q 'jwt' "$D/attach.log" && grep -q "url=$F out=$D/aroot/dl/a.csv size=[0-9]* http=200 exit=0" "$D/attach.log" && ok || bad "10e log: $(cat "$D/attach.log")"
mv -f "$D/att/token" "$D/old/att-token"; n="$(nf)"
att "$F" "$D/aroot/dl/b.csv" >/dev/null 2>&1; rc=$?; [ "$rc" = 5 ] && [ "$(nf)" = "$n" ] && [ ! -e "$D/aroot/dl/b.csv" ] && ok || bad "10f token missing: rc=$rc"
att "$S" "$D/aroot/dl/signed2.png" >/dev/null 2>&1; rc=$?; [ "$rc" = 0 ] && ok || bad "10g signed URL needs no token: rc=$rc"
printf 'ghp_fakeclassic\n' > "$D/att/token"; chmod 600 "$D/att/token"
n="$(nf)"; i=0
for u in 'http://github.com/user-attachments/files/1/a.csv' 'https://github.com/Example-Org/app-a/releases/download/v1/app.zip' \
  'https://github.com/user-attachments/files/1/../../../Example-Org/app-a' 'https://github.com/user-attachments/files/./1/a.csv' \
  'https://github.com/user-attachments/files//a.csv' 'https://github.com/user-attachments/files/1/a.csv/' 'https://github.com/user-attachments/files/1/.hidden' \
  'https://github.com/user-attachments/files/1/a.csv?x=1' 'https://github.com/user-attachments/files/1/a.csv#x' 'https://github.com/user-attachments/files/1/a%2e%2e' \
  'https://github.com.evil.example/user-attachments/files/1/a.csv' 'https://evil.example/https://github.com/user-attachments/files/1/a.csv' \
  'https://x-access-token:@github.com/user-attachments/files/1/a.csv' 'https://github.com@evil.example/user-attachments/files/1/a.csv' 'https://github.com:443/user-attachments/files/1/a.csv' 'https://GITHUB.com/user-attachments/files/1/a.csv' \
  'https://github.com/user-attachments/other/1/a.csv' 'https://github.com/user-attachments/assets/' $'https://github.com/user-attachments/files/1/a\nb' "https://github.com/user-attachments/files/1/a\\b" \
  'https://private-user-images.githubusercontent.com/1/2-ab.png' 'https://private-user-images.githubusercontent.com.evil.example/1/2-ab.png?jwt=x' \
  'https://private-user-images.githubusercontent.com/1/2-ab.png?jwt=x&y=1' 'https://objects.githubusercontent.com/github-production-repository-file/1/a.csv' ''; do
  att "$u" "$D/aroot/dl/r.csv" >/dev/null 2>&1; rc=$?; i=$((i + 1))
  { [ "$rc" = 3 ] || { [ -z "$u" ] && [ "$rc" = 2 ]; }; } && ok || bad "10h URL $i not refused (rc=$rc): $u"
done
[ "$(nf)" = "$n" ] && [ ! -e "$D/aroot/dl/r.csv" ] && ok || bad "10i a refused URL was fetched"
n="$(nf)"; i=0
for o in 'dl/x.csv' "$D/outside/x.csv" "$D/aroot/../outside/x.csv" "$D/aroot/escape/x.csv" "$D/aroot/dl/link" "$D/aroot/nodir/x.csv" \
  "$D/aroot/dl/.hidden" "$D/aroot/dl/a b.csv" "$D/aroot/dl/adir" "$D/aroot/repo/x.csv" "$D/aroot/repo/sub/x.csv" "$D/aroot/dl/" '/etc/x.csv'; do
  att "$F" "$o" >/dev/null 2>&1; rc=$?; i=$((i + 1))
  [ "$rc" = 4 ] && ok || bad "10j output path $i not refused (rc=$rc): $o"
done
[ "$(nf)" = "$n" ] && [ ! -e "$D/outside/x.csv" ] && [ ! -e "$D/aroot/repo/x.csv" ] && ok || bad "10k a refused output path was fetched or written"
att 'https://github.com/user-attachments/files/1/big.bin' "$D/aroot/dl/big.bin" >/dev/null 2>&1; rc=$?
[ "$rc" = 7 ] && [ ! -e "$D/aroot/dl/big.bin" ] && [ ! -s "$D/state/attach/staging" ] && ok || bad "10l oversize: rc=$rc"
att 'https://github.com/user-attachments/files/1/e404.csv' "$D/aroot/dl/e404.csv" >/dev/null 2>&1; rc=$?
[ "$rc" = 6 ] && [ ! -e "$D/aroot/dl/e404.csv" ] && ok || bad "10m HTTP 404: rc=$rc"
printf 'old\n' > "$D/aroot/dl/a.csv"; att "$F" "$D/aroot/dl/a.csv" >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$D/aroot/dl/a.csv")" = "content of $F" ] && ok || bad "10n replacing an existing file: rc=$rc"
att "$F" >/dev/null 2>&1; rc=$?; [ "$rc" = 2 ] && ok || bad "10o usage: rc=$rc"
[ ! -s "$D/state/attach/staging" ] && [ "$(grep -c ' exit=3$' "$D/attach.log")" -ge 20 ] && grep -q ' exit=7$' "$D/attach.log" && ok || bad "10p staging not emptied or refusals not logged"
# attach-root defaults to the team user's home ($D/team-home here): a path below it is accepted.
drop '^attach-root '; mkdir -p "$D/team-home/dl"
out="$(att "$F" "$D/team-home/dl/c.csv")"; rc=$?; [ "$rc" = 0 ] && [ "$out" = "$D/team-home/dl/c.csv" ] && ok || bad "10q default attach-root: rc=$rc $out"
att "$F" "$D/aroot/dl/d.csv" >/dev/null 2>&1; rc=$?; [ "$rc" = 4 ] && ok || bad "10r outside the default attach-root accepted: rc=$rc"

# --- 9. the live global git config was not touched ------------------------------------------
[ "$(live_sum)" = "$LIVE_BEFORE" ] && ok || bad "9 the live git config changed during the test"

echo "github-app-token tests: $pass passed, $fail failed"
[ "$fail" = 0 ]
