#!/usr/bin/env bash
# api-watchdog-native-usage.test.sh: Claude Code's own usage wait on a listed role.
#
# A role on the usage-native list (bin/lib/usage-native.sh) runs with CLAUDE_CODE_RETRY_WATCHDOG=1. At a usage limit
# it shows a banner ("✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300") and retries by itself. It does not
# catch an early end of the limit (an account switch): the banner keeps the old reset, a line typed into it is only
# queued, and the send-now chord (ctrl+x ctrl+s) ends the wait. One scenario per branch:
#   L   the role list: path resolution, comments, first word, missing file, the shipped list names nobody
#   W   usage_wall_state: nothing on record, limit stands, a later real call (also in another session), reset
#       passed, unreadable; a call that was running when the limit was reached; a limit for one model family
#   1   banner on a listed role: stalled-usage, "native": true, no key at all; entry, wall read, page and status
#       hook as for the dialog
#   2   listed role busy and frozen while the account's limit stands: no Escape, no "looks hung" nudge (control: the
#       same pane without the limit gets both)
#   3   listed role on an API-stall error while the limit stands: no "try again" (control: an unlisted role gets one)
#   4   the limit reads clear once: recorded, not yet confirmed, nothing typed
#   5   idle at its prompt (off the banner) after the limit cleared: nothing before NATIVE_USAGE_FALLBACK_SEC, then one
#       release, then the episode closes; a record of the earlier 4-field layout is read
#   6   the old usage dialog on a listed role: Escape and "try again" as before, logged as not native
#   7   the banner on an unlisted role: recorded as native, typed into as before
#   8   the role list missing: a listed name is handled as before
#   9   early end: released on the second clear reading, "try again" then the send-now chord, inside the confirmation
#       window and not after 900 s; the pane leaves the banner and the episode closes
#   10  the limit cleared at its reset: nothing typed during NATIVE_RESET_GRACE_SEC, one release if the banner outlasts it
#   11  a release that does not take: exactly one second release, then GAVE UP (orchestrator told once) and nothing more
#   12  the limit stands: nothing typed, also after a release that did not take when the limit stood again
#   13  team-broadcast reports a line typed into the native wait as QUEUED, not delivered
#   14  usage-wait-check lists every role still in a usage wait (banner, dialog, stalled-usage) and exits 1; --wait polls
#       until the roles are out
#   15  a draft in the role's input box: the send-now chord would send the draft as a turn, so neither release types or
#       presses anything and GAVE UP tells the orchestrator that a draft is in the box; a draft gone by release 2 or
#       before GAVE UP is not named; text that shows in the box after our line went in stops the chord
#   16  a limit seen standing after a release starts a new episode: its own two releases, confirmed again, the first one
#       NATIVE_EPISODE_GAP_SEC after the last release, also when the role worked in between and after GAVE UP
#   17  an answer of another model family, or of a call that was already running, releases nobody
#
# Runs the REAL api-watchdog --once (and team-broadcast, usage-wait-check) against a stand-in tmux (no tmux server,
# bus, ntfy or real status hook is reached). Transcripts are fixtures in the scratch directory, read through USAGE_WALL_PROJECTS_DIR,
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

# Stand-in tmux: one window, named by $S/window-name; a target naming the orchestrator gets $S/pane-orch, a target T
# with a file $S/pane-tgt-T gets that file (a second role for the team scripts), any other $S/pane-role. Typed text
# shows on the last box line ("❯ ") and Enter empties it, which is what tmux_submit reads back. Escape closes a modal
# ("Enter to confirm" on screen) into an empty box, as Claude Code does. The pane pid is $S/pane-pid: 0 resolves no
# transcript, 4242 the session file of scenario 1.
# Claude Code's own usage wait, as measured on 2.1.336: Enter on a pane showing the banner queues the line (it moves
# above the box with "⎿  Queued · ctrl+x ctrl+s to send now" under it, the box empties, the banner stays); C-x C-s
# with a line queued ends the wait and runs the queued lines as a new turn (a busy pane), unless $S/sendnow-mode says
# "stays" (a release that does not take: the pane is left as it was).
# $S/inject-on-read, when not empty: text that shows in the box once a line has been submitted and the daemon reads
# the pane itself (a plain -p capture; tmux-input.sh reads with -e): a person typing in the moment between tmux_submit
# returning and the send-now chord. Used once.
cat > "$S/bin/tmux" <<'FAKE'
#!/usr/bin/env bash
S=/tmp/orch-test-api-watchdog-native-usage
while [ "${1:-}" = "-L" ] || [ "${1:-}" = "-f" ]; do shift 2; done
cmd="${1:-}"; shift || true
tgt=""; prev=""
for a in "$@"; do [ "$prev" = -t ] && tgt="$a"; prev="$a"; done
case "$tgt" in *orchestrator*) pane="$S/pane-orch" ;; *) pane="$S/pane-role"; [ -f "$S/pane-tgt-$tgt" ] && pane="$S/pane-tgt-$tgt" ;; esac
boxset() { python3 -c 'import sys; p, t = sys.argv[1:]; L = open(p).read().split("\n"); i = max(k for k, l in enumerate(L) if l.startswith("❯")); L[i] = "❯ " + t; open(p, "w").write("\n".join(L))' "$pane" "$1"; }
case "$cmd" in
  has-session) exit 0 ;;
  list-windows) printf '%s\t%s\n' '@1' "$(cat "$S/window-name")" ;;
  capture-pane)
    case " $* " in *" -e "*) ;; *)
      if [ -s "$S/inject-on-read" ] && grep -q ' Enter$' "$S/sendlog"; then boxset "$(cat "$S/inject-on-read")"; : > "$S/inject-on-read"; fi ;;
    esac
    cat "$pane" ;;
  display-message) cat "$S/pane-pid" ;;
  send-keys)
    printf '%s\n' "$*" >> "$S/sendlog"
    [ "${1:-}" = -t ] && shift 2
    if [ "${1:-}" = -l ]; then
      boxset "$2"
    elif [ "${1:-}" = Enter ] && grep -q '^ *✻ .* limit reached · retrying' "$pane" && grep -q '^❯ ..*' "$pane"; then
      python3 -c 'import sys
p = sys.argv[1]; L = open(p).read().split("\n")
i = max(k for k, l in enumerate(L) if l.startswith("❯")); t = L[i][2:]
L[i] = "❯ "; top = i - 1 if i > 0 and L[i - 1].startswith("─") else i
L[top:top] = ["> " + t, "  ⎿  Queued · ctrl+x ctrl+s to send now"]
open(p, "w").write("\n".join(L))' "$pane"
    elif [ "${1:-}" = Enter ]; then
      sed -i 's/^❯ .*/❯ /' "$pane"
    elif [ "${1:-}" = C-x ] && [ "${2:-}" = C-s ]; then
      grep -q 'Queued · ctrl+x ctrl+s to send now' "$pane" && [ "$(cat "$S/sendnow-mode")" != stays ] \
        && printf '> try again\n● Resuming the unit.\n· Working… (2s · esc to interrupt)\n────────\n❯ \n────────\n  -- INSERT --\n' > "$pane"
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
BANNER_5H='✻ Weekly limit reached · retrying in 5h (10am) · attempt 9/15'
BANNER_NOW='✻ 5-hour limit reached · retrying… · attempt 2/300'
box() { printf '────────\n❯ \n────────\n  -- INSERT -- ⏵⏵ bypass permissions on\n'; }
pane_banner() { { printf '● Implementing the date picker.\n%s\n' "${1:-$BANNER}"; box; } > "$S/pane-role"; }
# pane_draft <text>: the 5 h banner with text in the input box that is not the engine's (a person's or the role's).
pane_draft() { { printf '● Implementing the date picker.\n%s\n────────\n❯ %s\n────────\n  -- INSERT -- ⏵⏵ bypass permissions on\n' "$BANNER_5H" "$1"; } > "$S/pane-role"; }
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
  : > "$S/sendlog"; : > "$S/hook-calls"; : > "$S/sink"; : > "$S/sink.log"; : > "$S/inject-on-read"
  printf 'takes\n' > "$S/sendnow-mode"
  printf '%s\n' "$1" > "$S/window-name"
  { printf '● Standing by.\n'; box; } > "$S/pane-orch"
  printf '0\n' > "$S/pane-pid"
  ROLES="$S/native.roles"
}
run_once() {
  env -u NTFY_URL -u NOTIFY_ACTION_SOURCES -u API_WATCHDOG_BUS_SEND -u DEPLOY_DIR -u NATIVE_USAGE_FALLBACK_SEC \
    -u NATIVE_CLEAR_CONFIRM_SEC -u NATIVE_RESET_GRACE_SEC -u NATIVE_RELEASE_CHECK_SEC -u NATIVE_SEND_NOW_KEYS \
    -u STUCK_WATCHDOG_DISABLED -u NATIVE_EPISODE_GAP_SEC \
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
# The limit cleared at its own reset: the newest refusal names a reset that has just passed, and no real call followed.
wall_reset_passed() { wall_on -5; }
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
sendnows() { count ' C-x C-s$' "$S/sendlog"; }
releases() { count 'usage-wait native RELEASE [12]/2: ' "$TD/audit/api-watchdog/$1.log"; }
orch_told() { count "orchestrator -l .*still in Claude Code's usage wait after two releases" "$S/sendlog"; }
orch_draft() { count 'orchestrator -l .*a draft is in its input box' "$S/sendlog"; }
logged_re() { local a; a="$(alog "$1")"; grep -q -- "$2" <<<"$a"; }
# rec <role>: the episode record as r_opened r_walled r_clear r_rel1 r_rel2 r_seen r_wreset r_spent r_draft r_last.
rec() {
  r_opened=""; r_walled=""; r_clear=""; r_rel1=""; r_rel2=""; r_seen=""; r_wreset=""; r_spent=""; r_draft=""; r_last=""
  read -r r_opened r_walled r_clear r_rel1 r_rel2 r_seen r_wreset r_spent r_draft r_last < "$TD/health/$1.usage-native" 2>/dev/null
}
# episode <role> <opened-ago> <walled-ago> <clear-ago> <rel1-ago> <rel2-ago> [draft]: write an open episode whose times
# lie that many seconds back ("-" = not yet), read clear twice, its reset a day ahead. Time moves on without sleeping.
episode() {
  local now f a; now=$(date +%s); f=""
  for a in "$2" "$3" "$4" "$5" "$6"; do [ "$a" = - ] && f="$f 0" || f="$f $((now - a))"; done
  printf '%s 2 %s 0 %s\n' "${f# }" "$((now + 86400))" "${7:-0}" > "$TD/health/$1.usage-native"
}
# later <role> <field: 3 clear, 4 rel1, 5 rel2, 10 last> <seconds>: that time of the open episode lies <seconds> back.
later() { awk -v f="$2" -v v="$(( $(date +%s) - $3 ))" '{ $f = v; print }' "$TD/health/$1.usage-native" > "$TD/health/x" && mv "$TD/health/x" "$TD/health/$1.usage-native"; }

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
# realcall <answered> [model] [begun]: an answered call as Claude Code writes it: the prompt it answers, then two
# records of one message. limit <when> <reset> <type>: a refusal with its rateLimitType.
realcall() {
  printf '{"type":"user","timestamp":"%s","message":{"role":"user","content":"x"}}\n' "$(ts "${3:-$1}")"
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"m%s","model":"%s"}}\n' "$(ts "$1")" "$((++mid))" "${2:-claude-test-model}"
  printf '{"type":"assistant","timestamp":"%s","message":{"id":"m%s","model":"%s"}}\n' "$(ts "$1")" "$mid" "${2:-claude-test-model}"
}
mid=0
limit() { refusal "$1" "$2" | sed "s/seven_day/$3/"; }
# ws [role transcript]
ws() { (
  # shellcheck source=bin/lib/usage-wall.sh
  . "$repo/bin/lib/usage-wall.sh"
  USAGE_WALL_PROJECTS_DIR="$W" usage_wall_state "$(date +%s)" "${1:-}"; echo "rc=$?"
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
# A call that was running when the limit was reached is still answered: that answer ends no limit. The next call does.
W="$S/wall2"; mkdir -p "$W/a" "$W/b"; far=$((now + 86400))
limit '-5 minutes' "$far" five_hour > "$W/a/s1.jsonl"; realcall '-1 minute' claude-opus-5-5 '-6 minutes' > "$W/b/s2.jsonl"
r="$(ws)"; [ "$r" = "walled five_hour $far rc=0 " ] && ok "the answer of a call begun before the refusal: still walled" || bad "running call: $r"
realcall '-1 minute' claude-opus-5-5 '-2 minutes' >> "$W/b/s2.jsonl"
r="$(ws)"; [ "$r" = "clear rc=1 " ] && ok "the same session's next call, begun after the refusal: clear" || bad "next call: $r"
printf '{"type":"assistant","timestamp":"%s","message":{"model":"claude-opus-5-5"}}\n' "$(ts '-1 minute')" > "$W/b/s2.jsonl"
r="$(ws)"; [ "$r" = "walled five_hour $far rc=0 " ] && ok "an answer whose begin is not in the part read: still walled" || bad "unknown begin: $r"
# A limit for one model family.
W="$S/wall3"; mkdir -p "$W/a" "$W/b"
{ realcall '-9 minutes' claude-opus-5-5; limit '-5 minutes' "$far" seven_day_opus; } > "$W/a/opus.jsonl"; realcall '-1 minute' claude-sonnet-5 > "$W/b/sonnet.jsonl"
r="$(ws)"; [ "$r" = "walled seven_day_opus $far rc=0 " ] && ok "an opus limit, a later sonnet answer: still walled" || bad "other family: $r"
r="$(ws "$W/a/opus.jsonl")"; [ "$r" = "walled seven_day_opus $far rc=0 " ] && ok "asked for an opus role: walled" || bad "opus role: $r"
r="$(ws "$W/b/sonnet.jsonl")"; [ "$r" = "clear rc=1 " ] && ok "asked for a sonnet role: no limit for it" || bad "sonnet role: $r"
realcall '-30 seconds' claude-opus-5-5 > "$W/b/opus2.jsonl"
r="$(ws)$(ws "$W/a/opus.jsonl")"; [ "$r" = "clear rc=1 clear rc=1 " ] && ok "a later opus answer: clear" || bad "same family: $r"
# A type that names no family takes that of the refused session; with none in the file, any answer counts.
W="$S/wall4"; mkdir -p "$W/a" "$W/b"
{ realcall '-9 minutes' claude-fable-5-2; limit '-5 minutes' "$far" seven_day_overage_included; } > "$W/a/f.jsonl"; realcall '-1 minute' claude-opus-5-5 > "$W/b/o.jsonl"
r="$(ws)"; [ "$r" = "walled seven_day_overage_included $far rc=0 " ] && ok "a type that names no family: the refused session's own family must answer" || bad "unnamed family: $r"
limit '-5 minutes' "$far" seven_day_overage_included > "$W/a/f.jsonl"
r="$(ws)"; [ "$r" = "clear rc=1 " ] && ok "the family cannot be told: any later answer counts, as before" || bad "family unknown: $r"
# An account-wide limit ends with any family's answer, and an older refusal behind a newer answer is still found.
W="$S/wall5"; mkdir -p "$W/a" "$W/b"
limit '-5 minutes' "$far" seven_day > "$W/a/r.jsonl"; touch -d '-5 minutes' "$W/a/r.jsonl"; realcall '-1 minute' claude-sonnet-5 '-6 minutes' > "$W/b/o.jsonl"
r="$(ws)"; [ "$r" = "walled seven_day $far rc=0 " ] && ok "the refusal is in a file older than a running call's answer: found" || bad "older file: $r"
realcall '-1 minute' claude-sonnet-5 >> "$W/b/o.jsonl"
r="$(ws)$(ws "$W/b/o.jsonl")"; [ "$r" = "clear rc=1 clear rc=1 " ] && ok "an account-wide limit: an answer of any family ends it" || bad "account-wide: $r"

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

echo "4. the limit reads clear once"
scenario implementer; wall_on; seed implementer active; pane_banner
run_once
wall_off; run_once
rec implementer
[ "$(sends)" = 0 ] && [ "${r_walled:-0}" -gt 0 ] && [ "${r_clear:-0}" -gt 0 ] && [ "${r_seen:-0}" = 1 ] && [ "${r_rel1:-1}" = 0 ] \
  && [ "${r_wreset:-0}" -gt "$(date +%s)" ] \
  && ok "4 clear time and the limit's reset recorded, not yet confirmed, nothing typed" \
  || bad "4 record=$(cat "$TD/health/implementer.usage-native") sends=$(sends)" "$(alog implementer | tr '\n' ' ')"

echo "5. idle at its prompt after the limit cleared"
scenario implementer; wall_on; wall_off; seed implementer active; pane_idle; episode implementer 2000 1200 600 - -
run_once
[ "$(sends)" = 0 ] && logged implementer 'usage-wait native, not typed: idle at the prompt and the limit cleared 10m ago; release after 15m' \
  && ok "5a 10 minutes after the clear: nothing typed, the hold names the release time" \
  || bad "5a sends=$(sends)" "$(alog implementer | tr '\n' ' ')"
episode implementer 2000 1200 1000 - -
run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 0 ] && [ "$(escapes)" = 0 ] \
  && logged implementer 'usage-wait native RELEASE 1/2: the limit cleared 16m ago and the role still idles; try again typed; send-now not pressed: the banner is gone after the line' \
  && ok "5b 16 minutes after the clear: release 1/2, try again typed, no send-now chord (no banner), logged" \
  || bad "5b typed=$(typed) sendnow=$(sendnows)" "$(alog implementer | tr '\n' ' ') | $(cat "$S/sendlog")"
run_once
rec implementer
[ "$(typed)" = 1 ] && [ "${r_opened:-1}" = 0 ] \
  && logged implementer 'usage-wait native episode closed (idle at the prompt, off the banner; after release 1/2 at ' \
  && ok "5c the next scan types nothing and closes the episode" \
  || bad "5c typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"
# A record of the earlier layout "<opened> <walled> <clear> <fallback>": its fallback reads as release 1.
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_banner; printf 'stays\n' > "$S/sendnow-mode"
now=$(date +%s)
printf '%s %s %s %s\n' "$((now - 2000))" "$((now - 1200))" "$((now - 1000))" "$((now - 500))" > "$TD/health/implementer.usage-native"
run_once
rec implementer
[ "$(typed)" = 1 ] && [ "$(releases implementer)" = 1 ] && logged_re implementer 'usage-wait native RELEASE 2/2: release 1/2 at .* did not take' \
  && [ "${r_rel1:-0}" = "$((now - 500))" ] && [ "${r_rel2:-0}" -gt 0 ] \
  && ok "5d a 4-field record is read: its fallback counts as release 1, so one more release at most" \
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

echo "9. early end: the limit clears long before the banner's retry"
scenario implementer; wall_on; seed implementer active; pane_banner "$BANNER_5H"
run_once
wall_off; printf '0\n' > "$TD/health/implementer.usage-native-log"; run_once
[ "$(sends)" = 0 ] && logged implementer 'waiting for a second reading' \
  && ok "9a the first clear reading types nothing (not yet confirmed), logged" || bad "9a sends=$(sends)" "$(alog implementer | tr '\n' ' ')"
run_once
rec implementer
_l="$(grep -n -- ' -l .*try again' "$S/sendlog" | head -1 | cut -d: -f1)"; _k="$(grep -n -- ' C-x C-s$' "$S/sendlog" | head -1 | cut -d: -f1)"
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && [ "$(escapes)" = 0 ] && [ -n "$_l" ] && [ -n "$_k" ] && [ "$_l" -lt "$_k" ] \
  && logged_re implementer 'usage-wait native RELEASE 1/2: the limit reads clear since .* (confirmed) while the banner announces its retry in 18000s: the limit ended early; try again typed; send-now C-x C-s pressed (from the queue hint)' \
  && ok "9b the second clear reading releases: try again typed (queued), then C-x C-s from the queue hint, logged RELEASE 1/2" \
  || bad "9b typed=$(typed) sendnow=$(sendnows) esc=$(escapes)" "$(alog implementer | tail -2 | tr '\n' ' ') | $(cat "$S/sendlog")"
[ "${r_rel1:-0}" -gt 0 ] && [ "$((r_rel1 - r_clear))" -le 60 ] \
  && ok "9c released $((r_rel1 - r_clear))s after the first clear reading, not after 900 s" \
  || bad "9c rel1=$r_rel1 clear=$r_clear" "$(cat "$TD/health/implementer.usage-native")"
run_once
rec implementer
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && [ "${r_opened:-1}" = 0 ] \
  && logged implementer 'usage-wait native episode closed (the pane progresses again; after release 1/2 at ' \
  && ok "9d the next scan sees the pane off the banner: episode closed, nothing more typed" \
  || bad "9d typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"

echo "10. the limit cleared at its reset: Claude Code resumes by itself"
scenario implementer; wall_on; seed implementer active; pane_banner "$BANNER_NOW"
run_once
wall_reset_passed; run_once
printf '0\n' > "$TD/health/implementer.usage-native-log"; run_once   # a hold is logged once per USAGE_RETRY_SEC: log this one
rec implementer
[ "$(sends)" = 0 ] && [ "${r_seen:-0}" -ge 2 ] \
  && logged_re implementer 'the limit cleared at its reset [0-9]*s ago; Claude Code resumes by itself, release only if the banner is still up after 120s' \
  && ok "10a banner retrying now: two clear scans, nothing typed during the grace, logged" \
  || bad "10a sends=$(sends) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tr '\n' ' ')"
later implementer 3 130; run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] \
  && logged_re implementer 'usage-wait native RELEASE 1/2: the limit cleared at its reset 1[0-9][0-9]s ago and the banner still shows' \
  && ok "10b the banner still up 130 s after the clear: one release" || bad "10b typed=$(typed) sendnow=$(sendnows)" "$(alog implementer | tail -2 | tr '\n' ' ')"

echo "11. a release that does not take"
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_banner "$BANNER_5H"; printf 'stays\n' > "$S/sendnow-mode"
episode implementer 3000 200 90 - -
run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && ok "11a release 1 sent" || bad "11a typed=$(typed) sendnow=$(sendnows)" "$(alog implementer | tr '\n' ' ')"
run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && ok "11b the banner still up, inside the 60 s read-back: nothing typed" || bad "11b typed=$(typed)" "$(cat "$S/sendlog")"
later implementer 4 61; run_once
[ "$(typed)" = 2 ] && [ "$(sendnows)" = 2 ] && [ "$(releases implementer)" = 2 ] \
  && logged_re implementer 'usage-wait native RELEASE 2/2: release 1/2 at .* did not take: the banner still shows [0-9]*s later; try again typed; send-now C-x C-s pressed' \
  && ok "11c the banner still up 60 s after release 1: exactly one second release, logged with the reason" \
  || bad "11c typed=$(typed) sendnow=$(sendnows)" "$(alog implementer | tail -3 | tr '\n' ' ')"
run_once
later implementer 5 61; run_once; run_once; run_once
rec implementer
[ "$(typed)" = 2 ] && [ "$(sendnows)" = 2 ] && [ "$(orch_told)" = 1 ] && [ "${r_spent:-0}" -gt 0 ] \
  && [ "$(count 'usage-wait native GAVE UP: release 2/2 at .* did not take' "$TD/audit/api-watchdog/implementer.log")" = 1 ] \
  && logged implementer 'usage-wait native GAVE UP: orchestrator told in its pane' \
  && ok "11d release 2 did not take: GAVE UP logged once, the orchestrator told once, nothing more typed over four scans" \
  || bad "11d typed=$(typed) sendnow=$(sendnows) told=$(orch_told)" "$(alog implementer | tail -4 | tr '\n' ' ')"
printf 'orchestrator\n' > "$S/native-orch.roles"
scenario orchestrator; ROLES="$S/native-orch.roles"; wall_on; wall_off; seed orchestrator stalled-usage
pane_banner "$BANNER_5H"; episode orchestrator 3000 200 150 130 61
run_once
[ "$(sends)" = 0 ] && logged orchestrator 'usage-wait native GAVE UP: no pane told (this role is the orchestrator)' \
  && ok "11e the orchestrator itself: GAVE UP logged, nothing typed into its own wait" \
  || bad "11e sends=$(sends)" "$(alog orchestrator | tail -2 | tr '\n' ' ') | $(cat "$S/sendlog")"

echo "12. the limit stands"
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"; episode implementer 30000 60 - - -
run_once; run_once; run_once
[ "$(sends)" = 0 ] && ok "12a the 5h banner while the limit stands: no key at all over three scans" || bad "12a sends=$(sends)" "$(cat "$S/sendlog")"
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"; episode implementer 30000 300 - 200 -
run_once; run_once
[ "$(sends)" = 0 ] && ok "12b release 1 past its read-back time, but the limit stands again: no second release" || bad "12b sends=$(sends)" "$(cat "$S/sendlog")"

echo "13. team-broadcast: a line typed into the native wait is queued, not delivered"
# tool_env <cmd...>: run a team script against the stand-in tmux and the scenario's TEAM_DIR.
tool_env() {
  env PATH="$S/bin:$PATH" TEAM_DIR="$TD" TEAM_DIR_ALLOW_OVERRIDE=1 TI_KEY_PAUSE=0.05 TI_SUBMIT_WAIT=0.1 \
    USAGE_WAIT_CHECK_POLL_SEC=1 timeout 60 "$@" 2>/dev/null
}
second_idle() { { printf '● Waiting for the next unit.\n'; box; } > "$S/pane-tgt-@2"; }
two_roles() { scenario implementer; second_idle; printf '1\t@1\timplementer\n2\t@2\treviewer\n' > "$TD/active"; }
two_roles; pane_banner "$BANNER_5H"
tool_env bash "$repo/bin/team-broadcast.sh" 'resume: account switched' > "$S/bc.out"
grep -qx -- '-> reviewer' "$S/bc.out" \
  && grep -qx -- "-> implementer QUEUED, not delivered: the role is in Claude Code's usage wait; the line runs when api-watchdog releases it or the wait ends" "$S/bc.out" \
  && grep -qx -- "broadcast to 1 role(s); queued behind Claude Code's usage wait, not delivered yet: 1 role(s): implementer (bin/usage-wait-check.sh)" "$S/bc.out" \
  && [ "$(count ' -l resume: account switched' "$S/sendlog")" = 2 ] && grep -q 'Queued · ctrl+x ctrl+s to send now' "$S/pane-role" \
  && ok "13a typed into both roles; reviewer delivered, implementer reported QUEUED and not counted" \
  || bad "13a broadcast output" "$(tr '\n' '|' < "$S/bc.out") sendlog: $(tr '\n' '|' < "$S/sendlog")"
two_roles; pane_idle
tool_env bash "$repo/bin/team-broadcast.sh" 'resume: continue' > "$S/bc.out"
[ "$(tail -1 "$S/bc.out")" = 'broadcast to 2 role(s)' ] && ! grep -q QUEUED "$S/bc.out" \
  && ok "13b no role in the wait: unchanged output" || bad "13b" "$(tr '\n' '|' < "$S/bc.out")"

echo "14. usage-wait-check"
UWC="$repo/bin/usage-wait-check.sh"
two_roles; pane_banner "$BANNER_5H"
tool_env bash "$repo/bin/team-broadcast.sh" 'resume: account switched' > /dev/null
tool_env bash "$UWC" > "$S/uwc.out"; rc=$?
[ "$rc" = 1 ] && grep -qx "WAIT  implementer: Claude Code's usage wait: $BANNER_5H; 1 line(s) queued behind it" "$S/uwc.out" \
  && grep -qx 'ok    reviewer' "$S/uwc.out" && grep -qx 'usage-wait-check: 1 of 2 role(s) still in a usage wait: implementer' "$S/uwc.out" \
  && ok "14a the banner role is listed with its banner and the queued line, exit 1" || bad "14a rc=$rc" "$(tr '\n' '|' < "$S/uwc.out")"
pane_modal; seed reviewer stalled-usage
tool_env bash "$UWC" > "$S/uwc.out"; rc=$?
[ "$rc" = 1 ] && grep -qx 'WAIT  implementer: the usage-limit dialog or notice is on screen' "$S/uwc.out" \
  && grep -q '^WAIT  reviewer: api-watchdog records stalled-usage' "$S/uwc.out" \
  && grep -qx 'usage-wait-check: 2 of 2 role(s) still in a usage wait: implementer reviewer' "$S/uwc.out" \
  && ok "14b the old dialog and a stalled-usage health record are listed too" || bad "14b rc=$rc" "$(tr '\n' '|' < "$S/uwc.out")"
pane_idle; seed reviewer active
tool_env bash "$UWC" > "$S/uwc.out"; rc=$?
[ "$rc" = 0 ] && grep -qx 'usage-wait-check: none of 2 role(s) is in a usage wait' "$S/uwc.out" \
  && ok "14c no role waits: exit 0" || bad "14c rc=$rc" "$(tr '\n' '|' < "$S/uwc.out")"
pane_banner "$BANNER_5H"
( sleep 2; pane_idle ) & _bg=$!
_t0=$(date +%s); tool_env bash "$UWC" --wait 20 > "$S/uwc.out"; rc=$?; _dt=$(( $(date +%s) - _t0 )); wait "$_bg"
[ "$rc" = 0 ] && [ "$_dt" -ge 1 ] && [ "$_dt" -lt 20 ] \
  && ok "14d --wait polls until the role left the banner (${_dt}s), exit 0" || bad "14d rc=$rc dt=$_dt" "$(tr '\n' '|' < "$S/uwc.out")"
pane_banner "$BANNER_5H"
_t0=$(date +%s); tool_env bash "$UWC" --wait 3 > "$S/uwc.out"; rc=$?; _dt=$(( $(date +%s) - _t0 ))
[ "$rc" = 1 ] && [ "$_dt" -ge 1 ] && [ "$_dt" -le 15 ] && grep -q '^WAIT  implementer: ' "$S/uwc.out" \
  && ok "14e --wait gives up at its deadline (${_dt}s) and lists the role, exit 1" || bad "14e rc=$rc dt=$_dt" "$(tr '\n' '|' < "$S/uwc.out")"
[ "$(count . "$S/sendlog")" = "$(count 'resume: account switched\|Enter$' "$S/sendlog")" ] \
  && ok "14f usage-wait-check sends no key" || bad "14f keys" "$(cat "$S/sendlog")"
tool_env bash "$UWC" --wait x > /dev/null; rc1=$?
scenario implementer; tool_env bash "$UWC" > /dev/null; rc2=$?
[ "$rc1" = 2 ] && [ "$rc2" = 2 ] && ok "14g a bad argument or no active file: exit 2" || bad "14g rc=$rc1/$rc2" ""

echo "15. a draft in the input box"
DRAFT='half-written note, not to be sent'
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_draft "$DRAFT"; episode implementer 3000 200 90 - -
run_once
rec implementer
[ "$(sends)" = 0 ] && [ "${r_rel1:-0}" -gt 0 ] && [ "${r_draft:-}" = 1 ] \
  && logged_re implementer "usage-wait native RELEASE 1/2: .*try again NOT typed: the box holds typed text: $DRAFT; send-now not pressed: a draft is in the box and the send-now key would send it" \
  && ok "15a release 1: no key at all, logged with the draft named, the record marks the draft" \
  || bad "15a sends=$(sends) rel1=$r_rel1 draft=$r_draft" "$(alog implementer | tail -2 | tr '\n' ' ')"
later implementer 4 61; run_once
rec implementer
[ "$(sends)" = 0 ] && [ "${r_rel2:-0}" -gt 0 ] && [ "$(releases implementer)" = 2 ] \
  && ok "15b release 2 with the draft still there: no key at all" || bad "15b sends=$(sends) rel2=$r_rel2" "$(alog implementer | tail -2 | tr '\n' ' ')"
later implementer 5 61; run_once; run_once; run_once
[ "$(typed)" = 0 ] && [ "$(sendnows)" = 0 ] && [ "$(orch_told)" = 1 ] && [ "$(orch_draft)" = 1 ] \
  && grep -q "orchestrator -l .*role 'implementer' .*a draft is in its input box; the watchdog does not send it" "$S/sendlog" \
  && [ "$(count 'usage-wait native GAVE UP: .*a draft is in its input box' "$TD/audit/api-watchdog/implementer.log")" = 1 ] \
  && ok "15c GAVE UP once: the orchestrator is told that a draft is in the box, which the watchdog does not send" \
  || bad "15c typed=$(typed) sendnow=$(sendnows) told=$(orch_told) draft=$(orch_draft)" "$(grep orchestrator "$S/sendlog" | tail -1)"
grep -qF "❯ $DRAFT" "$S/pane-role" && [ "$(count "orchestrator -l .*$DRAFT" "$S/sendlog")" = 0 ] \
  && ok "15d the draft is still in the role's box, and its text is not typed into the orchestrator's pane" \
  || bad "15d draft lost or copied" "$(grep '^❯' "$S/pane-role")"
# Control: the draft is gone by release 2; release 2 types and presses, and the GAVE UP that follows names no draft.
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_draft "$DRAFT"; printf 'stays\n' > "$S/sendnow-mode"
episode implementer 3000 200 90 - -
run_once
pane_banner "$BANNER_5H"; later implementer 4 61; run_once
rec implementer
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && [ "${r_draft:-}" = 0 ] \
  && ok "15e the draft cleared before release 2: release 2 types and presses, the record no longer marks a draft" \
  || bad "15e typed=$(typed) sendnow=$(sendnows) draft=$r_draft" "$(alog implementer | tail -2 | tr '\n' ' ')"
later implementer 5 61; run_once
[ "$(orch_told)" = 1 ] && [ "$(orch_draft)" = 0 ] \
  && ok "15f its GAVE UP names no draft" || bad "15f told=$(orch_told) draft=$(orch_draft)" "$(grep orchestrator "$S/sendlog" | tail -1)"
# Text shows in the box after our line went in and before the chord: the chord is not pressed and the text stays.
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_banner "$BANNER_5H"; printf '%s\n' "$DRAFT" > "$S/inject-on-read"
episode implementer 3000 200 90 - -
run_once
rec implementer
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 0 ] && [ "${r_draft:-}" = 1 ] && grep -qF "❯ $DRAFT" "$S/pane-role" \
  && logged_re implementer 'usage-wait native RELEASE 1/2: .*try again typed; send-now not pressed: the box holds text again after our line' \
  && ok "15g text in the box after our line: the chord is not pressed, the text stays, the record marks a draft" \
  || bad "15g typed=$(typed) sendnow=$(sendnows) draft=$r_draft" "$(alog implementer | tail -1)"
# The draft is cleared by hand after release 2 and before GAVE UP: GAVE UP reads the box and names no draft.
scenario implementer; wall_on; wall_off; seed implementer stalled-usage; pane_banner "$BANNER_5H"; episode implementer 3000 200 150 130 61 1
run_once
[ "$(orch_told)" = 1 ] && [ "$(orch_draft)" = 0 ] && grep -q 'orchestrator -l .*send-now sends whatever is in its input box, so check the box first' "$S/sendlog" \
  && ok "15h the draft cleared before GAVE UP: no draft named, the send-now warning still given" \
  || bad "15h told=$(orch_told) draft=$(orch_draft)" "$(grep orchestrator "$S/sendlog" | tail -1)"

echo "16. the limit stands again after a release"
# The account reads clear and walled in turn: again writes a refusal now, answered a call begun and answered now.
again() { refusal now "$(( $(date +%s) + 86400 ))" >> "$PJ/p/$SID.jsonl"; sleep 1; }
answered() { realcall now >> "$PJ/p/other-session.jsonl"; }
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"; printf 'stays\n' > "$S/sendnow-mode"
run_once; answered; run_once; run_once
rec implementer; first="$r_rel1"
[ "$(typed)" = 1 ] && [ "${r_rel1:-0}" -gt 0 ] && ok "16a release 1 of the first episode" || bad "16a typed=$(typed)" "$(alog implementer | tail -2 | tr '\n' ' ')"
sleep 1; again; run_once
rec implementer
[ "$(typed)" = 1 ] && [ "${r_opened:-0}" -ge "$first" ] && [ "$r_rel1 $r_rel2 $r_spent $r_clear" = "0 0 0 0" ] && [ "$r_last" = "$first" ] \
  && logged_re implementer 'usage-wait native: the limit stands after the release at .*; a new episode, its first release not before ' \
  && ok "16b it stands again: a new episode, the release fields reset, the last release kept, logged once" \
  || bad "16b typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"
later implementer 10 200; answered; run_once
[ "$(typed)" = 1 ] && ok "16c one clear reading 200 s after the release: nothing typed" || bad "16c typed=$(typed)" "$(alog implementer | tail -1)"
printf '0\n' > "$TD/health/implementer.usage-native-log"; run_once; run_once
[ "$(typed)" = 1 ] && logged_re implementer 'but the last release of an earlier episode was at .*; the next one not before ' \
  && ok "16d confirmed, but inside the gap: nothing typed, logged with the time" || bad "16d typed=$(typed)" "$(alog implementer | tail -2 | tr '\n' ' ')"
later implementer 10 1801; run_once
rec implementer
[ "$(typed)" = 2 ] && [ "$(sendnows)" = 2 ] && [ "${r_rel1:-0}" -gt 0 ] && [ "${r_rel2:-1}" = 0 ] \
  && ok "16e the gap over, the limit still clear: release 1 of the second episode" || bad "16e typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"
# Release 1 is past its read-back time when the limit stands again and then reads clear once.
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"; episode implementer 9000 400 390 200 -
run_once; answered; run_once
[ "$(sends)" = 0 ] && [ "$(releases implementer)" = 0 ] && ok "16f one clear reading after the limit stood again: no release 2" \
  || bad "16f sends=$(sends)" "$(alog implementer | tail -1)"
# After GAVE UP: the limit stands, then really ends.
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"; episode implementer 9000 8000 7900 7800 7700
run_once
answered; run_once; run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && ok "16g both releases spent, the limit stood again and then ended: released" \
  || bad "16g typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"
# The role works for a moment after a release that came too early: the closed episode keeps the time of the release.
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"
run_once; answered; run_once; run_once; run_once
rec implementer
[ "$(typed)" = 1 ] && [ "${r_opened:-1}" = 0 ] && [ "${r_last:-0}" -gt 0 ] && ok "16h the episode closed by progress keeps the last release" \
  || bad "16h typed=$(typed) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"
sleep 1; again; pane_banner "$BANNER_5H"; run_once; answered; run_once; run_once; run_once
[ "$(typed)" = 1 ] && ok "16i refused again and clear again within the gap: nothing more typed" || bad "16i typed=$(typed)" "$(alog implementer | tail -2 | tr '\n' ' ')"
# Idle at its prompt after a release that came too early: the episode goes on while the limit stands.
scenario implementer; wall_on; seed implementer active; pane_idle; episode implementer 9000 3000 2900 1900 -
run_once
rec implementer
[ "$(sends)" = 0 ] && [ "${r_opened:-0}" -gt 0 ] && [ "${r_rel1:-1}" = 0 ] && ok "16j idle off the banner, the limit stands after release 1: a new episode, not closed" \
  || bad "16j sends=$(sends) record=$(cat "$TD/health/implementer.usage-native")" "$(alog implementer | tail -2 | tr '\n' ' ')"

echo "17. answers that do not end the limit"
scenario implementer; printf '4242\n' > "$S/pane-pid"; seed implementer stalled-usage; pane_banner '✻ Opus limit reached · retrying in 5h (10am) · attempt 1/300'
{ realcall '-9 minutes' claude-opus-5-5; limit '-5 minutes' "$(( $(date +%s) + 86400 ))" seven_day_opus; } > "$PJ/p/$SID.jsonl"
run_once; realcall '-1 minute' claude-sonnet-5 > "$PJ/p/other-session.jsonl"; run_once; run_once; run_once
[ "$(sends)" = 0 ] && ok "17a an opus role under an opus limit, a sonnet role answered: no key over three scans" || bad "17a sends=$(sends)" "$(alog implementer | tail -1)"
realcall '-30 seconds' claude-opus-5-5 >> "$PJ/p/other-session.jsonl"; run_once; run_once
[ "$(typed)" = 1 ] && [ "$(sendnows)" = 1 ] && ok "17b an opus call answered: released" || bad "17b typed=$(typed)" "$(alog implementer | tail -1)"
scenario implementer; wall_on; seed implementer stalled-usage; pane_banner "$BANNER_5H"
run_once; realcall '-1 minute' claude-test-model '-3 minutes' > "$PJ/p/other-session.jsonl"; run_once; run_once; run_once
[ "$(sends)" = 0 ] && ok "17c the last answer of a call begun before the limit: no key over three scans" || bad "17c sends=$(sends)" "$(alog implementer | tail -1)"
# A sonnet role is not held by an opus limit: its frozen pane gets the interrupt and the nudge as without a limit.
scenario implementer; printf '4242\n' > "$S/pane-pid"; seed implementer active; pane_busy
realcall '-20 minutes' claude-sonnet-5 > "$PJ/p/$SID.jsonl"; limit '-5 minutes' "$(( $(date +%s) + 86400 ))" seven_day_opus > "$PJ/p/other-session.jsonl"
frozen_scan implementer
[ "$(escapes)" = 1 ] && [ "$(hung)" = 1 ] && ok "17d a frozen sonnet role under an opus limit: interrupted and nudged, not held" \
  || bad "17d esc=$(escapes) hung=$(hung)" "$(alog implementer | tr '\n' ' ')"

printf '\napi-watchdog-native-usage.test: pass=%d fail=%d\n' "$pass" "$fail"
[ "$pass" -gt 0 ] || { echo "  FAIL pass=0, asserted nothing"; exit 2; }
[ "$fail" -eq 0 ] || exit 1
exit 0
