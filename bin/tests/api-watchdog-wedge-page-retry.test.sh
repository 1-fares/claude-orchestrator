#!/usr/bin/env bash
# The "ORCHESTRATOR wedged" page is made once per wedge. When its push fails it is made again on a
# later scan that finds the orchestrator still wedged, after the retry steps, until a push is
# delivered or the wedge clears. Before, one failed push lost the page for the whole wedge, and the
# orchestrator is the role nobody else can report.
#
# Runs the REAL api-watchdog --once against a stand-in tmux that serves a fixed pane, and a stand-in
# curl that answers $FAKE_CURL_HTTP and never opens a connection. NOTIFY_NOW moves the notify
# library's clock, so no step is waited for. The steps themselves are covered in notify.test.sh.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
S="$(mktemp -d)" || exit 1
mkdir "$S/w" || exit 1
trap 'cd "$S" && rm -rf ./w && cd / && rmdir "$S"' EXIT
W="$S/w"; mkdir -p "$W/bin" "$W/sessions"

fail=0
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

cat > "$W/bin/tmux" <<FAKE
#!/usr/bin/env bash
while [ "\${1:-}" = "-L" ] || [ "\${1:-}" = "-f" ]; do shift 2; done
case "\${1:-}" in
  list-windows) printf '%s\t%s\n' '@1' orchestrator ;;
  capture-pane) cat "$W/pane" ;;
  display-message) echo 1 ;;
esac
exit 0
FAKE
cat > "$W/bin/curl" <<'FAKE'
#!/usr/bin/env bash
code="${FAKE_CURL_HTTP:-200}"; printf '%s' "$code"
[ "$code" -lt 400 ] || exit 22
FAKE
chmod +x "$W/bin/tmux" "$W/bin/curl"

frozen() { printf '● Calling a browser tool…\n· Working… (12m 0s · esc to interrupt)\n────\n❯ \n' > "$W/pane"; }
moving() { printf '● step %s done, continuing…\n· Working… (12m %ss · esc to interrupt)\n────\n❯ \n' "$1" "$1" > "$W/pane"; }

CASE=0
new_case() { CASE=$((CASE + 1)); TD="$W/team$CASE"; mkdir -p "$TD"; LOG="$TD/notify-decisions.log"; frozen; }
T0="$(date +%s)"
# scan <seconds after T0 on the notify clock> <http status> [VAR=value ...]
scan() {
  local at="$1" code="$2"; shift 2
  env -u NOTIFY_SINK -u NOTIFY_ACTION_SOURCES -u TEAM_STATUS_HOOK -u NOTIFY_MUTE_FILE PATH="$W/bin:$PATH" \
    TEAM_DIR="$TD" TEAM_DIR_ALLOW_OVERRIDE=1 WATCHDOG_SESSIONS_DIR="$W/sessions" \
    API_WATCHDOG_BUS_SINK="$W/bus" STUCK_THRESHOLD_SEC=0 STUCK_MAX_NUDGES=0 STUCK_OPERATOR_SEC=100000 \
    NOTIFY_LOG="$LOG" NOTIFY_NOW="$((T0 + at))" NTFY_URL='http://127.0.0.1:9/wedge-test' FAKE_CURL_HTTP="$code" "$@" \
    timeout 60 bash "$repo/bin/api-watchdog.sh" --once >/dev/null 2>&1 || true
}
sent()     { grep -c 'SENT page 5 ORCHESTRATOR wedged' "$LOG" 2>/dev/null || true; }
attempts() { grep -cE '(SENT|LOG-ONLY) page .*ORCHESTRATOR wedged' "$LOG" 2>/dev/null || true; }
retryf()   { [ -e "$TD/health/orchestrator.wedge-page-retry" ]; }
AF() { cat "$TD/audit/api-watchdog/orchestrator.log" 2>/dev/null; }

echo "1. control: a delivered page is made once"
new_case; scan 0 200; scan 1 200
[ "$(sent)" = 1 ] && ok "the wedge pages" || bad "sent $(sent): $(AF)"
retryf && bad "a delivered page left a retry file" || ok "no retry file"
scan 4000 200
[ "$(attempts)" = 1 ] && ok "no second page while the wedge lasts" || bad "attempts $(attempts)"

echo "2. a failed page is made again until it is delivered"
new_case; scan 0 500; scan 0 500
[ "$(attempts)" = 1 ] && [ "$(sent)" = 0 ] && retryf && ok "the failed page leaves a retry file" || bad "attempts $(attempts) sent $(sent)"
grep -q 'NOTIFY NOT DELIVERED.*page: ORCHESTRATOR wedged' "$TD/audit/api-watchdog/notify.log" 2>/dev/null \
  && ok "the watchdog's own log names the lost push" || bad "no line in notify.log"
scan 30 500
[ "$(attempts)" = 1 ] && ok "before the first step: no attempt" || bad "attempts $(attempts)"
scan 61 500
[ "$(attempts)" = 2 ] && ok "after the first step: attempt 2" || bad "attempts $(attempts)"
scan 200 200
[ "$(attempts)" = 2 ] && ok "before the second step: no attempt" || bad "attempts $(attempts)"
scan 362 200
[ "$(sent)" = 1 ] && ! retryf && ok "the service is back: the page is delivered, the retry ends" || bad "sent $(sent) attempts $(attempts)"
scan 9000 200
[ "$(attempts)" = 3 ] && ok "after delivery: no further page" || bad "attempts $(attempts)"

echo "3. the wedge clears before a push is delivered"
new_case; scan 0 500; scan 0 500
retryf && ok "fixture: a retry is due" || bad "fixture: no retry file"
moving 1; scan 10 500
grep -q RECOVERED-STUCK <<<"$(AF)" && ! retryf && ok "recovery removes the retry" || bad "after recovery: $(AF | tail -2)"
moving 2; scan 400 200
[ "$(attempts)" = 1 ] && ok "no page about a wedge that is over" || bad "attempts $(attempts)"

echo "4. log only by configuration: nothing to retry"
new_case; scan 0 200 NTFY_URL=; scan 0 200 NTFY_URL=
grep -q 'LOG-ONLY page ORCHESTRATOR wedged' "$LOG" && ! retryf && ok "no NTFY_URL: logged, no retry file" || bad "log only: $(cat "$LOG" 2>/dev/null)"

echo
if [ "$fail" = 0 ]; then echo "api-watchdog-wedge-page-retry.test: PASS"; exit 0
else echo "api-watchdog-wedge-page-retry.test: FAIL"; exit 1; fi
