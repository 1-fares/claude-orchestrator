#!/usr/bin/env bash
# api-watchdog-native-usage.test.sh: Claude Code's own usage wait on a listed role.
#
# A role on the usage-native list (bin/lib/usage-native.sh) runs with CLAUDE_CODE_RETRY_WATCHDOG=1. At a usage limit
# it shows a banner ("✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300") and retries by itself; a key
# typed into the pane would disturb that wait. One scenario per branch:
#   L   the role list: path resolution, comments, first word, missing file, the shipped list names nobody
#   W   usage_wall_state: nothing on record, limit stands, a later real call (also in another session), reset
#       passed, unreadable
#   1   banner on a listed role: stalled-usage, "native": true, no key at all; entry, wall read, page and status
#       hook as for the dialog
#   2   listed role busy and frozen while the account's limit stands: no Escape, no "looks hung" nudge (control: the
#       same pane without the limit gets both)
#   3   listed role on an API-stall error while the limit stands: no "try again" (control: an unlisted role gets one)
#   4   the limit cleared less than NATIVE_USAGE_FALLBACK_SEC ago: clear time recorded, nothing typed
#   5   the limit cleared that long ago and the role still waits (banner, or idle at its prompt): exactly one
#       "try again", never a second
#   6   the old usage dialog on a listed role: Escape and "try again" as before, logged as not native
#   7   the banner on an unlisted role: recorded as native, typed into as before
#   8   the role list missing: a listed name is handled as before
#
# Runs the REAL api-watchdog --once against a stand-in tmux (no tmux server, bus, ntfy or real status hook is
# reached). Transcripts are fixtures in the scratch directory, read through USAGE_WALL_PROJECTS_DIR,
# WATCHDOG_SESSIONS_DIR and COMPACT_PROJECT_DIR. Everything lives under one fixed scratch directory, removed on
# exit; a lock on this file serialises two runs.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
exec 8<"${BASH_SOURCE[0]}"
flock -w 600 8 || { echo "FAIL another run of this test holds its lock" >&2; exit 2; }
rm -rf /tmp/orch-test-api-watchdog-native-usage
trap 'rm -rf /tmp/orch-test-api-watchdog-native-usage' EXIT
S=/tmp/orch-test-api-watchdog-native-usage
mkdir -p "$S/bin" "$S/sessions" || exit 1

pass=0; fail=0
ok()  { printf '  ok   %s\n' "$1"; pass=$((pass + 1)); }
bad() { printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; fail=$((fail + 1)); }

# Stand-in tmux: one window, named by $S/window-name; a target naming the orchestrator gets $S/pane-orch, any
# other $S/pane-role. Typed text shows on the last box line ("❯ ") and Enter empties it, which is what tmux_submit
# reads back. Escape closes a modal ("Enter to confirm" on screen) into an empty box, as Claude Code does. The pane
# pid is $S/pane-pid: 0 resolves no transcript, 4242 the session file of scenario 1.
cat > "$S/bin/tmux" <<'FAKE'
#!/usr/bin/env bash
S=/tmp/orch-test-api-watchdog-native-usage
while [ "${1:-}" = "-L" ] || [ "${1:-}" = "-f" ]; do shift 2; done
cmd="${1:-}"; shift || true
tgt=""; prev=""
for a in "$@"; do [ "$prev" = -t ] && tgt="$a"; prev="$a"; done
case "$tgt" in *orchestrator*) pane="$S/pane-orch" ;; *) pane="$S/pane-role" ;; esac
case "$cmd" in
  has-session) exit 0 ;;
  list-windows) printf '%s\t%s\n' '@1' "$(cat "$S/window-name")" ;;
  capture-pane) cat "$pane" ;;
  display-message) cat "$S/pane-pid" ;;
  send-keys)
    printf '%s\n' "$*" >> "$S/sendlog"
    [ "${1:-}" = -t ] && shift 2
    if [ "${1:-}" = -l ]; then
      python3 -c 'import sys; p, t = sys.argv[1:]; L = open(p).read().split("\n"); i = max(k for k, l in enumerate(L) if l.startswith("❯")); L[i] = "❯ " + t; open(p, "w").write("\n".join(L))' "$pane" "$2"
    elif [ "${1:-}" = Enter ]; then
      sed -i 's/^❯ .*/❯ /' "$pane"
    elif [ "${1:-}" = Escape ] && grep -q 'Enter to confirm' "$pane"; then
      printf '● Drafting the next section now.\n────────\n❯ \n────────\n  -- INSERT --\n' > "$pane"
    fi ;;
  *) : ;;
esac
exit 0
FAKE
cat > "$S/bin/status-hook" <<'HOOK'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "$1" "$2" "$3" >> /tmp/orch-test-api-watchdog-native-usage/hook-calls
HOOK
chmod +x "$S/bin/tmux" "$S/bin/status-hook"
printf '# test list\nimplementer\n' > "$S/native.roles"
SID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
printf '{"sessionId": "%s", "cwd": "/srv/project"}\n' "$SID" > "$S/sessions/4242.json"

BANNER='✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300'
box() { printf '────────\n❯ \n────────\n  -- INSERT -- ⏵⏵ bypass permissions on\n'; }
pane_banner() { { printf '● Implementing the date picker.\n%s\n' "$BANNER"; box; } > "$S/pane-role"; }
pane_idle() { { printf '● Resuming the unit.\n'; box; } > "$S/pane-role"; }
pane_busy() { { printf '● Calling the build tool…\n· Working… (12m 0s · esc to interrupt)\n'; box; } > "$S/pane-role"; }
pane_apistall() {
  { printf '● Starting the verification run.\n'
    printf "  ⎿  API Error: Request rejected (429) · This request would exceed your account's rate limit. Please try again later.\n"
    box; } > "$S/pane-role"
}
pane_modal() {
  cat > "$S/pane-role" <<'PANE'
● Drafting the next section now.
  You have reached your usage limit.
 ❯ 1. Stop and wait for limit to reset
   2. Add funds to continue with usage credits
   3. Switch to Team plan
 Enter to confirm · Esc to cancel
PANE
}

n=0
# scenario <window-name>: a fresh run dir and transcript dir (a new path each time: nothing is deleted between
# scenarios), an empty send log, the list file, and a pane that resolves no transcript.
scenario() {
  n=$((n + 1)); TD="$S/td$n"; PJ="$S/projects$n"
  mkdir -p "$TD/health" "$PJ/p"
  : > "$S/sendlog"; : > "$S/hook-calls"; : > "$S/sink"; : > "$S/sink.log"
  printf '%s\n' "$1" > "$S/window-name"
  { printf '● Standing by.\n'; box; } > "$S/pane-orch"
  printf '0\n' > "$S/pane-pid"
  ROLES="$S/native.roles"
}
run_once() {
  env -u NTFY_URL -u NOTIFY_ACTION_SOURCES -u API_WATCHDOG_BUS_SEND -u DEPLOY_DIR -u NATIVE_USAGE_FALLBACK_SEC \
    -u STUCK_WATCHDOG_DISABLED \
    PATH="$S/bin:$PATH" TEAM_DIR="$TD" TEAM_DIR_ALLOW_OVERRIDE=1 API_WATCHDOG_BUS_SINK="$S/bus" \
    NOTIFY_SINK="$S/sink" NOTIFY_LOG="$S/sink.log" NOTIFY_STATE_DIR="$S/notify$n" NOTIFY_HOURS=0000-2400 NOTIFY_DAYS=1-7 \
    TEAM_STATUS_HOOK="$S/bin/status-hook" WATCHDOG_SESSIONS_DIR="$S/sessions" COMPACT_PROJECT_DIR="$PJ/p" \
    TI_KEY_PAUSE=0.05 TI_SUBMIT_WAIT=0.1 USAGE_RETRY_SEC=300 USAGE_WALL_READ_WAIT=0 USAGE_WALL_PROJECTS_DIR="$PJ" \
    STUCK_THRESHOLD_SEC=60 USAGE_NATIVE_ROLES_FILE="$ROLES" \
    timeout 120 bash "$repo/bin/api-watchdog.sh" --once >/dev/null 2>&1 || true
}
seed() { # seed <role> <state>
  printf '{"state":"%s","retries":0,"last_retry_at":0,"since":%s,"fp":"x","fp_since":%s,"nudge_fp":"","nudge_count":0,"last_nudge_at":0}\n' \
    "$2" "$(( $(date +%s) - 900 ))" "$(date +%s)" > "$TD/health/$1.json"
}
# The account's limit, as transcript fixtures: wall_on [seconds to the reset, default a day] writes a refusal two
# minutes ago; wall_off adds a real call one minute ago (the account answered again: the limit cleared early, as
# after an account switch).
wall_on() {
  printf '{"type":"assistant","timestamp":"%s","isApiErrorMessage":true,"quotaLimits":{"status":"rejected","resetsAt":%s,"rateLimitType":"seven_day"},"message":{"model":"<synthetic>"}}\n' \
    "$(date -u -d '-2 minutes' +%Y-%m-%dT%H:%M:%S.000Z)" "$(( $(date +%s) + ${1:-86400} ))" > "$PJ/p/$SID.jsonl"
}
wall_off() {
  printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-test-model"}}\n' \
    "$(date -u -d '-1 minute' +%Y-%m-%dT%H:%M:%S.000Z)" >> "$PJ/p/$SID.jsonl"
}
age_fp() { # age_fp <role> <seconds>: the pane has been frozen this long
  jq -c --argjson s "$2" '.fp_since = (now - $s | floor)' "$TD/health/$1.json" > "$TD/health/x" && mv "$TD/health/x" "$TD/health/$1.json"
}
frozen_scan() { run_once; age_fp "$1" 600; run_once; }   # record the fingerprint, then freeze it 10 minutes
hstate() { jq -r '.state' "$TD/health/$1.json" 2>/dev/null; }
hnative() { jq -r '.native // "absent"' "$TD/health/$1.json" 2>/dev/null; }
hretries() { jq -r '.retries' "$TD/health/$1.json" 2>/dev/null; }
alog() { cat "$TD/audit/api-watchdog/$1.log" 2>/dev/null; }
count() { local c; c="$(grep -c -- "$1" "$2" 2>/dev/null)"; echo "${c:-0}"; }
typed() { count ' -l .*try again' "$S/sendlog"; }
hung() { count ' -l .*looks hung' "$S/sendlog"; }
escapes() { count ' Escape$' "$S/sendlog"; }
sends() { count . "$S/sendlog"; }
logged() { local a; a="$(alog "$1")"; grep -qF -- "$2" <<<"$a"; }
seed_episode() { # seed_episode <role> <opened-ago> <walled-ago> <clear-ago>: an open episode, no fallback yet
  local now; now=$(date +%s)
  printf '%s %s %s 0\n' "$((now - $2))" "$((now - $3))" "$((now - $4))" > "$TD/health/$1.usage-native"
}

echo "L. the role list"
mkdir -p "$S/repo/config" "$S/repo/local" "$S/repo/mydeploy"
printf '# comment\n\n  # indented comment\nalpha  # trailing words do not count\n  beta extra\n' > "$S/listfile"
printf 'from-config\n' > "$S/repo/config/usage-native.roles"
printf 'from-mydeploy\n' > "$S/repo/mydeploy/usage-native.roles"
out="$(
  # shellcheck source=bin/lib/usage-native.sh
  . "$repo/bin/lib/usage-native.sh"
  _USAGE_NATIVE_REPO="$S/repo"
  unset DEPLOY_DIR USAGE_NATIVE_ROLES_FILE
  echo "env: $(USAGE_NATIVE_ROLES_FILE="$S/listfile" usage_native_roles | tr '\n' ' ')"
  echo "deploy: $(DEPLOY_DIR=mydeploy usage_native_roles | tr '\n' ' ')"
  echo "local-missing: $(usage_native_roles | tr '\n' ' ')"
  printf 'from-local\n' > "$S/repo/local/usage-native.roles"
  echo "local: $(usage_native_roles | tr '\n' ' ')"
  echo "missing: [$(USAGE_NATIVE_ROLES_FILE="$S/no-such.roles" usage_native_roles)] rc=$?"
  names="$(USAGE_NATIVE_ROLES_FILE="$S/listfile" usage_native_roles)"
  usage_native_listed alpha "$names" && echo "listed alpha"
  usage_native_listed alph "$names" || echo "not listed alph"
  usage_native_listed gamma "$names" || echo "not listed gamma"
  usage_native_listed alpha "" || echo "not listed in an empty list"
  _USAGE_NATIVE_REPO="$repo"
  echo "shipped: [$(DEPLOY_DIR=no-such-deploy-dir usage_native_roles)]"
)"
grep -qx 'env: alpha beta ' <<<"$out" && ok "USAGE_NATIVE_ROLES_FILE is read: comments and blanks skipped, first word counts" \
  || bad "env list" "$out"
grep -qx 'deploy: from-mydeploy ' <<<"$out" && ok "DEPLOY_DIR/usage-native.roles wins over config/" || bad "deploy list" "$out"
grep -qx 'local-missing: from-config ' <<<"$out" && ok "no deployment list: config/usage-native.roles" || bad "config fallback" "$out"
grep -qx 'local: from-local ' <<<"$out" && ok "DEPLOY_DIR defaults to local/" || bad "local default" "$out"
grep -qx 'missing: \[\] rc=0' <<<"$out" && ok "a missing file is an empty list, exit 0" || bad "missing file" "$out"
grep -qx 'listed alpha' <<<"$out" && grep -qx 'not listed alph' <<<"$out" && grep -qx 'not listed gamma' <<<"$out" \
  && grep -qx 'not listed in an empty list' <<<"$out" && ok "usage_native_listed: exact names only" || bad "listed" "$out"
grep -qx 'shipped: \[\]' <<<"$out" && ok "the shipped config/usage-native.roles lists nobody" || bad "shipped list" "$out"

echo "W. usage_wall_state (the account's limit)"
W="$S/wall"; mkdir -p "$W/a" "$W/b"
ts() { date -u -d "$1" +%Y-%m-%dT%H:%M:%S.000Z; }
refusal() { printf '{"type":"assistant","timestamp":"%s","isApiErrorMessage":true,"quotaLimits":{"status":"rejected","resetsAt":%s,"rateLimitType":"seven_day"},"message":{"model":"<synthetic>"}}\n' "$(ts "$1")" "$2"; }
realcall() { printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-test-model"}}\n' "$(ts "$1")"; }
ws() { (
  # shellcheck source=bin/lib/usage-wall.sh
  . "$repo/bin/lib/usage-wall.sh"
  USAGE_WALL_PROJECTS_DIR="$W" usage_wall_state; echo "rc=$?"
) | tr '\n' ' '; }
now=$(date +%s)
r="$(ws)"; [ "$r" = "clear rc=1 " ] && ok "nothing on record: clear" || bad "empty: $r"
refusal '-5 minutes' $((now + 7200)) > "$W/a/s1.jsonl"
r="$(ws)"; [ "$r" = "walled seven_day $((now + 7200)) rc=0 " ] && ok "a refusal with its reset ahead: walled, kind and reset printed" || bad "walled: $r"
realcall '-1 minute' > "$W/b/s2.jsonl"
r="$(ws)"; [ "$r" = "clear rc=1 " ] && ok "a real call in ANOTHER session after the refusal: clear (the limit belongs to the account)" || bad "cleared: $r"
refusal '-5 minutes' $((now - 60)) > "$W/a/s1.jsonl"; realcall '-1 day' > "$W/b/s2.jsonl"
r="$(ws)"; [ "$r" = "clear rc=1 " ] && ok "a refusal whose reset has passed: clear" || bad "passed: $r"
r="$( ( . "$repo/bin/lib/usage-wall.sh"; USAGE_WALL_PROJECTS_DIR="$W" USAGE_WALL_LOOKBACK_SEC=x usage_wall_state; echo "rc=$?" ) | tr '\n' ' ')"
[ "$r" = "unknown rc=2 " ] && ok "transcripts unreadable: unknown, exit 2" || bad "unknown: $r"

echo "1. banner on a listed role"
scenario implementer; printf '4242\n' > "$S/pane-pid"; wall_on 172800; seed implementer active; pane_banner
run_once
[ "$(hstate implementer)" = stalled-usage ] && [ "$(hnative implementer)" = true ] \
  && ok "1a stalled-usage, health file native: true" \
  || bad "1a state=$(hstate implementer) native=$(hnative implementer)" "$(alog implementer | tail -3 | tr '\n' ' ')"
[ "$(sends)" = 0 ] && ok "1b no key at all sent to it" || bad "1b keys sent" "$(cat "$S/sendlog")"
logged implementer 'USAGE-NATIVE: Claude Code' && logged implementer 'usage-wait native, not typed: its usage banner shows and the account'"'"'s limit stands' \
  && ok "1c USAGE-NATIVE and 'usage-wait native, not typed' logged" || bad "1c audit lines" "$(alog implementer | tr '\n' ' ')"
logged implementer 'USAGE-STALL (usage-limit dialog' && logged implementer 'USAGE-WALL (seven_day;' \
  && ok "1d entry and wall read as for the dialog (USAGE-STALL, USAGE-WALL from the role's own transcript)" \
  || bad "1d entry lines" "$(alog implementer | tr '\n' ' ')"
[ "$(count login "$S/sink")" -ge 1 ] && [ "$(count 'FIRE usage-wall implementer:' "$TD/reports/status-hook.log")" = 1 ] \
  && ok "1e paging unchanged: the multi-day page reached the phone sink, the status hook fired usage-wall" \
  || bad "1e page/hook" "sink: $(cat "$S/sink") hook: $(cat "$TD/reports/status-hook.log" 2>/dev/null)"
printf '0\n' > "$TD/health/implementer.usage-nudged"; printf '0\n' > "$TD/health/implementer.usage-native-log"
run_once
[ "$(sends)" = 0 ] && [ "$(hstate implementer)" = stalled-usage ] && [ "$(hretries implementer)" = 0 ] \
  && [ "$(count 'usage-wait native, not typed' "$TD/audit/api-watchdog/implementer.log")" = 2 ] \
  && ok "1f a second scan past every retry cadence types nothing (retries 0), the hold is logged again" \
  || bad "1f second scan: retries=$(hretries implementer)" "$(cat "$S/sendlog")"
pane_idle; printf '0\n' > "$TD/health/implementer.usage-native-log"; run_once
[ "$(hnative implementer)" = absent ] && [ "$(sends)" = 0 ] \
  && logged implementer 'usage-wait native, not typed: idle at the prompt and the account'"'"'s limit stands' \
  && ok "1g off the banner: no native field; idle at its prompt while the limit stands, nothing typed" \
  || bad "1g native=$(hnative implementer) sends=$(sends)" "$(alog implementer | tail -2 | tr '\n' ' ')"

echo "2. busy and frozen while the limit stands"
scenario implementer; wall_on; seed implementer active; pane_busy
frozen_scan implementer
[ "$(escapes)" = 0 ] && [ "$(hung)" = 0 ] && [ "$(sends)" = 0 ] && [ "$(hstate implementer)" = active ] \
  && logged implementer 'usage-wait native, not typed: busy and frozen 10m, but the account'"'"'s limit stands' \
  && ok "2a listed: no Escape, no looks-hung nudge, logged" \
  || bad "2a state=$(hstate implementer) esc=$(escapes) hung=$(hung)" "$(alog implementer | tr '\n' ' ')"
scenario implementer; seed implementer active; pane_busy
frozen_scan implementer
[ "$(escapes)" = 1 ] && [ "$(hung)" = 1 ] && [ "$(hstate implementer)" = stuck ] \
  && ok "2b control: the same frozen pane with no limit on record gets Escape and the looks-hung nudge" \
  || bad "2b state=$(hstate implementer) esc=$(escapes) hung=$(hung)" "$(cat "$S/sendlog")"

echo "3. API-stall error while the limit stands"
scenario implementer; wall_on; seed implementer active; pane_apistall
run_once
[ "$(hstate implementer)" = stalled-api ] && [ "$(sends)" = 0 ] && [ "$(hretries implementer)" = 0 ] \
  && logged implementer 'usage-wait native, not typed: API-stall retry 1/5 held' \
  && ok "3a listed: no try again, retries do not advance, logged" \
  || bad "3a state=$(hstate implementer) retries=$(hretries implementer)" "$(alog implementer | tr '\n' ' ') | $(cat "$S/sendlog")"
scenario reviewer; wall_on; seed reviewer active; pane_apistall
run_once
[ "$(count ' -l try again$' "$S/sendlog")" = 1 ] && ok "3b control: an unlisted role gets the API-stall try again" \
  || bad "3b unlisted" "$(cat "$S/sendlog")"

echo "4. the limit cleared less than NATIVE_USAGE_FALLBACK_SEC ago"
scenario implementer; wall_on; seed implementer active; pane_banner
run_once
wall_off; printf '0\n' > "$TD/health/implementer.usage-native-log"; run_once
read -r _o _w _c _f < "$TD/health/implementer.usage-native"
[ "$(sends)" = 0 ] && [ "${_w:-0}" -gt 0 ] && [ "${_c:-0}" -gt 0 ] && [ "${_f:-1}" = 0 ] \
  && logged implementer 'not typed: its usage banner shows and the limit cleared 0m ago; fallback after 15m' \
  && ok "4 clear time recorded, nothing typed, the hold names the fallback time" \
  || bad "4 record=$(cat "$TD/health/implementer.usage-native") sends=$(sends)" "$(alog implementer | tr '\n' ' ')"

echo "5. the limit cleared NATIVE_USAGE_FALLBACK_SEC ago and the role still waits"
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_banner; seed_episode implementer 2000 1200 1000
run_once
[ "$(typed)" = 1 ] && [ "$(escapes)" = 0 ] \
  && logged implementer 'usage-wait native FALLBACK: the limit cleared 16m ago and the role still waits; one try again typed' \
  && ok "5a on the banner: exactly one try again (no Escape into the banner), logged" \
  || bad "5a typed=$(typed) esc=$(escapes)" "$(alog implementer | tr '\n' ' ') | $(cat "$S/sendlog")"
run_once; run_once
[ "$(typed)" = 1 ] && ok "5b the next scans type no second one" || bad "5b typed=$(typed)" "$(cat "$S/sendlog")"
scenario implementer; wall_on; wall_off; seed implementer active; pane_idle; seed_episode implementer 2000 1200 1000
run_once
[ "$(typed)" = 1 ] && ok "5c idle at its prompt: exactly one try again" || bad "5c typed=$(typed)" "$(alog implementer | tr '\n' ' ')"
run_once
read -r _o _w _c _f < "$TD/health/implementer.usage-native"
[ "$(typed)" = 1 ] && [ "${_o:-1}" = 0 ] && logged implementer 'usage-wait native episode closed (idle at the prompt; nothing left to do)' \
  && ok "5d the next scan types nothing and closes the episode" \
  || bad "5d typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tr '\n' ' ')"

echo "6. the old usage dialog on a listed role"
scenario implementer; wall_on; seed implementer active; pane_modal
run_once
[ "$(escapes)" = 1 ] && [ "$(typed)" = 1 ] && [ "$(hstate implementer)" = stalled-usage ] && [ "$(hnative implementer)" = absent ] \
  && logged implementer 'usage-retry 1 (cadence 300s) (role on the usage-native list, but the old usage dialog shows' \
  && ok "6 Escape and try again as before, no native field, logged as not native" \
  || bad "6 esc=$(escapes) typed=$(typed) state=$(hstate implementer)" "$(alog implementer | tr '\n' ' ')"

echo "7. the banner on an unlisted role"
scenario reviewer; wall_on; seed reviewer active; pane_banner
run_once
[ "$(hstate reviewer)" = stalled-usage ] && [ "$(hnative reviewer)" = true ] && [ "$(typed)" = 1 ] && [ "$(escapes)" = 0 ] \
  && logged reviewer 'USAGE-NATIVE on a role NOT on the usage-native list' && logged reviewer 'usage-retry 1 (cadence 300s)' \
  && ok "7 stalled-usage, native: true, logged, typed into as before (no Escape: the banner is not a modal)" \
  || bad "7 state=$(hstate reviewer) native=$(hnative reviewer) typed=$(typed) esc=$(escapes)" "$(alog reviewer | tr '\n' ' ')"

echo "8. the role list missing"
scenario implementer; ROLES="$S/no-such.roles"; wall_on; seed implementer active; pane_banner
run_once
[ "$(typed)" = 1 ] && ! logged implementer 'usage-wait native' && ok "8a a banner on the unlisted name is typed into, as before" \
  || bad "8a typed=$(typed)" "$(alog implementer | tr '\n' ' ')"
scenario implementer; ROLES="$S/no-such.roles"; wall_on; seed implementer active; pane_busy
frozen_scan implementer
[ "$(escapes)" = 1 ] && [ "$(hung)" = 1 ] && ok "8b a frozen pane under the limit gets Escape and the nudge, as before" \
  || bad "8b esc=$(escapes) hung=$(hung)" "$(cat "$S/sendlog")"
[ ! -e "$TD/health/implementer.usage-native" ] && ok "8c no episode record is written" || bad "8c record written" ""

printf '\napi-watchdog-native-usage.test: pass=%d fail=%d\n' "$pass" "$fail"
[ "$pass" -gt 0 ] || { echo "  FAIL pass=0, asserted nothing"; exit 2; }
[ "$fail" -eq 0 ] || exit 1
exit 0
