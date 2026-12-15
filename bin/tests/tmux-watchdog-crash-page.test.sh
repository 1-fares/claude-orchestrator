#!/usr/bin/env bash
# The TEAM CRASH page is made once per crash. When its push fails it is made again while the session
# stays gone, after the retry steps and across a restart of the watchdog, until a push is delivered
# or the session is back. Before, one failed push meant that nobody was told the team was down.
#
# Runs the REAL tmux-watchdog loop for a moment per step, against a stand-in tmux whose session
# exists while $W/session says "up", and a stand-in curl that answers $FAKE_CURL_HTTP and never
# opens a connection. Every daemon the watchdog would restart is disabled by its opt-out variable.
# NOTIFY_NOW moves the notify library's clock, so no step is waited for.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
S="$(mktemp -d)" || exit 1
mkdir "$S/w" || exit 1
trap 'cd "$S" && rm -rf ./w && cd / && rmdir "$S"' EXIT
W="$S/w"; TD="$W/team"; LOG="$W/decisions.log"; AF="$TD/audit/tmux.log"
mkdir -p "$W/bin" "$TD"

fail=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

cat > "$W/bin/tmux" <<FAKE
#!/usr/bin/env bash
while [ "\${1:-}" = "-L" ] || [ "\${1:-}" = "-f" ]; do shift 2; done
[ "\${1:-}" != has-session ] || [ "\$(cat "$W/session")" = up ]
FAKE
cat > "$W/bin/curl" <<'FAKE'
#!/usr/bin/env bash
code="${FAKE_CURL_HTTP:-200}"; printf '%s' "$code"
[ "$code" -lt 400 ] || exit 22
FAKE
chmod +x "$W/bin/tmux" "$W/bin/curl"
printf '1\t-\torchestrator\n' > "$TD/active"

T0="$(date +%s)"
# run <up|gone> <seconds after T0 on the notify clock> <http status>: the loop makes one or two checks.
run() {
  echo "$1" > "$W/session"
  env -u NOTIFY_SINK -u NOTIFY_MUTE_FILE PATH="$W/bin:$PATH" TEAM_DIR="$TD" TEAM_DIR_ALLOW_OVERRIDE=1 \
    TMUX_WATCHDOG_INTERVAL_S=1 TMUX_WATCHDOG_SNAPSHOT_S=3600 \
    API_WATCHDOG_DISABLED=1 COMPACT_WATCHDOG_DISABLED=1 OBSERVER_DISABLED=1 PERMISSION_MODE_WATCHDOG_DISABLED=1 \
    HOST_RAM_WATCHDOG_DISABLED=1 DISK_TMP_WATCHDOG_DISABLED=1 INTAKE_POLLER_DISABLED=1 \
    NOTIFY_LOG="$LOG" NOTIFY_NOW="$((T0 + $2))" NTFY_URL='http://127.0.0.1:9/crash-test' FAKE_CURL_HTTP="$3" \
    timeout 2 bash "$repo/bin/tmux-watchdog.sh" >/dev/null 2>&1
}
sent()     { grep -c 'SENT page 5 TEAM CRASH' "$LOG" 2>/dev/null || true; }
attempts() { grep -cE '(SENT|LOG-ONLY) page .*TEAM CRASH' "$LOG" 2>/dev/null || true; }
retryf()   { [ -e "$TD/health/tmux-crash.page-retry" ]; }

echo "1. the session dies while the push service is down"
run gone 0 500
[ "$(attempts)" = 1 ] && retryf && ok "one attempt, a retry is recorded" || bad "attempts $(attempts): $(cat "$LOG" 2>/dev/null)"
grep -q 'NOTIFY NOT DELIVERED.*page: TEAM CRASH' "$AF" && ok "the watchdog's own log names the lost push" || bad "audit: $(cat "$AF")"
run gone 30 200
[ "$(attempts)" = 1 ] && ok "before the first step: no attempt" || bad "attempts $(attempts)"
run gone 61 200
[ "$(sent)" = 1 ] && ! retryf && ok "after it, the service back: the page is delivered, by a restarted watchdog" || bad "sent $(sent) attempts $(attempts)"
run gone 9000 200
[ "$(attempts)" = 2 ] && ok "after delivery: no further page for this crash" || bad "attempts $(attempts)"

echo "2. the session is back before a push was delivered"
run up 10000 200
run gone 20000 500
[ "$(attempts)" = 3 ] && retryf && ok "fixture: a new crash, its page failed" || bad "attempts $(attempts)"
run up 20030 500
! retryf && ok "the session is back: the retry is dropped" || bad "retry file left"
run up 20400 200
[ "$(attempts)" = 3 ] && ok "no page about a crash that is over" || bad "attempts $(attempts)"

echo
if [ "$fail" = 0 ]; then echo "tmux-watchdog-crash-page.test: PASS"; exit 0
else echo "tmux-watchdog-crash-page.test: FAIL"; exit 1; fi
