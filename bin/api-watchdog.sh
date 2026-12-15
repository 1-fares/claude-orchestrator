#!/usr/bin/env bash
# api-watchdog.sh: detect and auto-recover unhealthy role sessions. Long-lived
# daemon, one per team. Covers two distinct failure modes in one scan loop:
#
#   A. API-STALL  — a role idled at the input prompt because a transient
#      Anthropic API rate-limit / connection error aborted its turn. Recovery:
#      auto-send `try again` with exponential backoff (Tier 2). The retry count
#      is EPISODE-scoped (marker file, API_EPISODE_WINDOW_SEC): each retry makes
#      the pane busy for a scan or two, and without the marker the busy path's
#      counter reset let a role loop the same error forever without escalating.
#      After max-retries in one episode: give-up = ntfy push + a message to the
#      orchestrator with the error line (it owns the recovery ladder — e.g. for
#      content-filter blocks: split, sub-agent, or respawn the owner).
#
#   B. STUCK      — a role is "busy" (a spinner is on screen) but its pane
#      content has not changed for a long time: it is wedged on a hung tool
#      call (the classic case is a chrome-devtools MCP call that never returns
#      after the debug Chrome dies). The api-stall detector CANNOT see this —
#      a spinner reads as "active" — so a wedged role silently stalls the whole
#      run while reporting healthy. Recovery ladder:
#        Tier 1 (gentle, autonomous): send Escape to interrupt the hung call,
#                then a one-line nudge to the role's OWN pane. Preserves the
#                role's context; recovers most wedges with nobody watching.
#        Tier 2 (escalation): after STUCK_MAX_NUDGES failed nudges, mark health
#                state "stuck-giveup" and message the orchestrator to retire+
#                respawn the role (it holds the goal/context to re-brief). This is
#                automated, so it does NOT push the operator.
#        Tier 3 (operator): only when automation is exhausted and a human is the
#                only recourse does an ntfy push fire. Four cases, all of them
#                require the operator to act: the orchestrator itself is wedged
#                (PENDING.md), an API stall exhausts its retries, a worker is STILL
#                wedged past STUCK_OPERATOR_SEC after the auto retire+respawn failed
#                to clear it, or the whole tmux team crashed (tmux-watchdog).
#                Transient wedges, nudges, retries, and recoveries are LOGGED to the
#                audit trail but never pushed: the operator is paged for stuck, not
#                for self-healing.
#
# Health per role is recorded under $TEAM_DIR/health/<role>.json with a single
# `state` field: active | stalled-api | stalled-usage | stuck | stuck-giveup |
# stuck-giveup-esc | give-up | awaiting-input | awaiting-input-esc. The
# orchestrator reads these (pull-based, Tier-3 awareness).
#
#   D. AWAITING-INPUT: a role is blocked on an interactive prompt (a selection
#      menu / confirmation) with no spinner: it cannot proceed without a human.
#      The api-stall and stuck detectors both miss this (no error pattern, no
#      spinner), so a blocked role reads as a healthy idle one and silently
#      stalls the run. The watchdog never answers the prompt. After
#      AWAIT_OPERATOR_SEC it escalates: it writes a marker
#      $TEAM_DIR/health/awaiting-<role>.md (an external watcher can see it even
#      with NTFY unset), tells the orchestrator on the bus (it can often answer or
#      re-route without a human; never told about itself), then notifies the
#      operator (class action). The escalation repeats at the widening gaps of
#      AWAIT_ESC_STEPS while the prompt stays open, with the elapsed time
#      rewritten into the marker each time. Cleared when the prompt clears.
#
#   E. USAGE-STALL — the account ran out of usage/credits and Claude Code
#      parked the session on a modal dialog ("Stop and wait for limit to
#      reset / Add funds ... / Enter to confirm"). Before this class existed
#      the dialog fell through every net (no spinner, no API-error text, no
#      'Enter to select' footer, and a '❯' on its selected option satisfied the
#      idle-prompt check), so stalled roles classified healthy-idle and a real
#      usage outage silently parked most of a team (2026-07-10). Unlike
#      AWAITING-INPUT this IS auto-recoverable: Escape dismisses the modal,
#      then a "try again" nudge resumes the turn once usage returns. If usage
#      is still exhausted the next attempt re-opens the dialog and the next
#      scan retries, so recovery is retried indefinitely on a flat
#      USAGE_RETRY_SEC cadence (default 300s) — a usage window can be gone for
#      hours and giving up would strand the team exactly when it becomes
#      recoverable. The operator is notified ONCE on entry as class info (filed
#      to the daily digest, not pushed) and the recovery is logged.
#      A FAR wall is the exception. When the role's refusal record names a
#      rateLimitType and a resetsAt further out than USAGE_WALL_PAGE_SEC, the
#      cadence drops to USAGE_WALL_PROBE_SEC (see usage_wall_reset). Only a
#      MULTI-DAY wall (reset at least USAGE_WALL_MULTIDAY_SEC away) PAGES the
#      operator; a nearer one is logged and filed as info.
#      NATIVE WAIT. A role named in the usage-native list (bin/lib/usage-native.sh;
#      config/usage-native.roles or the deployment's own) must run with
#      CLAUDE_CODE_RETRY_WATCHDOG=1 in its environment, set by its launch: Claude
#      Code then waits out the limit itself behind a banner ("Weekly limit
#      reached · retrying in 3m 0s · attempt 1/300", NATIVE_USAGE_RE). The banner
#      classifies stalled-usage on any role and the health file says "native":
#      true; entry, wall read, paging, status hook and logging are as above. For a
#      LISTED role the watchdog types nothing (no Escape, no "try again", no
#      "looks hung" nudge, no stuck escalation, no API-stall retry) while the
#      account's limit stands (usage_wall_state, bin/lib/usage-wall.sh); it logs
#      "usage-wait native, not typed".
#      The native wait does not catch an early end of the limit. Measured on a
#      live pane after an account switch: its own recheck retried twice in 16
#      minutes and went back to "retrying in 5h (10am)", the reset of the old
#      account, each time; lines typed into it were only queued ("Queued · ctrl+x
#      ctrl+s to send now"). Ctrl+x ctrl+s ended the wait and sent the queued
#      lines as a new turn. So once the limit reads clear on two scans (or one
#      reading is NATIVE_CLEAR_CONFIRM_SEC old) while the banner announces its
#      retry more than NATIVE_RESET_GRACE_SEC away (an early end), the role is
#      RELEASED: "try again" is typed and the send-now chord the pane shows is
#      pressed. A limit that cleared at its reset is left to Claude Code for the
#      grace and released only if the banner is still up after it. A release is
#      read back NATIVE_RELEASE_CHECK_SEC later; one that did not take (banner
#      still up) is repeated once, then nothing more is typed in the episode and
#      the orchestrator is told once in its pane ("GAVE UP"). A limit that is seen
#      to stand after a release starts a new episode, so a release that came too
#      early does not use up the ones for the real end of the limit; its first
#      release waits NATIVE_EPISODE_GAP_SEC after the last one, so a reading that
#      keeps changing types at most two lines in that time. A listed role idle
#      at its prompt, off the banner, NATIVE_USAGE_FALLBACK_SEC after the limit
#      cleared gets the same release. Every release is logged "RELEASE n/2".
#      Text in the role's input box that is not ours (a draft) gets no key at all:
#      the send-now chord would send it as the new turn (measured on 2.1.337);
#      GAVE UP then says that a draft is in the box. A listed role that shows the
#      old dialog instead is not in the native wait (its environment lacks the
#      variable) and is typed into as above. An unlisted role is handled as
#      before, also when it shows the banner.
#
# Pure shell + curl + jq + tmux. Never makes a Claude API call, so cannot
# itself be rate-limited.
#
# Usage:
#   bin/api-watchdog.sh                       # blocking loop (launch-team starts it)
#   bin/api-watchdog.sh --interval 30         # seconds between scans
#   bin/api-watchdog.sh --max-retries 5
#   bin/api-watchdog.sh --once                # one scan, then exit (for testing)
#   bin/api-watchdog.sh --patterns <file>     # same as API_WATCHDOG_PATTERNS
#
# Env:
#   API_WATCHDOG_DISABLED=1   skip auto-start entirely (in launch-team)
#   STUCK_WATCHDOG_DISABLED=1 keep api-stall recovery, disable stuck detection
#   STUCK_THRESHOLD_SEC=480   pane unchanged while busy this long => stuck (8 min)
#   STUCK_MAX_NUDGES=2        gentle interrupt+nudge attempts before escalation
#   STUCK_OPERATOR_SEC=<STUCK_THRESHOLD_SEC+600>  still frozen this long after
#                             stuck-giveup => page the operator once
#   AWAIT_WATCHDOG_DISABLED=1 disable awaiting-input detection
#   AWAIT_OPERATOR_SEC=300    blocked on an interactive prompt this long => marker
#                             file + orchestrator (bus) + operator notice
#   AWAIT_ESC_STEPS="1200 3600"  gaps between later escalations of one blocked
#                             prompt; the last gap repeats while it stays blocked
#   API_WATCHDOG_BUS_TIMEOUT=15  seconds one bus send to the orchestrator may take
#   API_WATCHDOG_BUS_SEND=<py>   bus client (default bin/bus-send.py)
#   API_WATCHDOG_BUS_SINK=<file> tests: bus lines are appended here instead of sent;
#                             without it a real send also needs $TEAM_DIR/state.md
#   USAGE_RETRY_SEC=300       flat cadence for usage-limit dialog recovery retries
#   NATIVE_CLEAR_CONFIRM_SEC=60  one clear reading of the account's limit this old counts as
#                             confirmed; otherwise a second scan confirms it (E, NATIVE WAIT)
#   NATIVE_RESET_GRACE_SEC=120  a banner announcing its retry within this is not an early end;
#                             also the time Claude Code gets to resume after the reset
#   NATIVE_RELEASE_CHECK_SEC=60  a release did not take when the banner is still up this long after it
#   NATIVE_EPISODE_GAP_SEC=1800  the first release of an episode comes at least this long after the
#                             last release of the one before
#   NATIVE_USAGE_FALLBACK_SEC=900  a listed role idle at its prompt, off the banner, this long
#                             after the account's limit cleared is released
#   NATIVE_SEND_NOW_KEYS="C-x C-s"  tmux keys that end the native wait, used when the pane shows
#                             the banner but no queue hint (the hint's own chord comes first)
#   USAGE_NATIVE_ROLES_FILE   the usage-native role list (default: see bin/lib/usage-native.sh)
#   USAGE_WALL_PROJECTS_DIR   transcripts read for the account's limit (default ~/.claude/projects)
#   USAGE_PUSH_DEDUPE_SEC=3600  min seconds between usage-stall entry notices per role
#   USAGE_WALL_PAGE_SEC=7200  a recorded usage reset further away than this
#                             switches the retry cadence to USAGE_WALL_PROBE_SEC
#   USAGE_WALL_PROBE_SEC=1800 retry cadence while such a reset is pending
#   USAGE_WALL_MULTIDAY_SEC=86400  a reset at least this far away pages the operator
#   USAGE_WAKE_DEDUPE_SEC=3600  min seconds between "usage outage may be over"
#                             wake-up nudges to the orchestrator
#   API_EPISODE_WINDOW_SEC=1800  api-stalls separated by less than this are ONE
#                             episode; the retry count persists across the busy
#                             blips between retries (see the A. path below)
#   API_BACKOFF_SEC="30 60 120 300 600"  space-separated retry backoff schedule
#   NTFY_URL=<url>            push notifications target (e.g. https://ntfy.sh/orch-example)
#   TEAM_STATUS_HOOK=<exe>    project hook told when the team stops being able to work
#                             (usage wall, operator prompt, wedge); see bin/lib/status-hook.sh
#   USAGE_RECOVERED_CONFIRM_SEC=600  a role must stay off the usage dialog this long
#                             before "usage-recovered" is reported (the retry path blips)
#   API_WATCHDOG_PATTERNS     path to a patterns file (default bin/api-watchdog.patterns)

set -uo pipefail
# Capture the ORIGINAL invocation args before the arg-parse loop consumes them, so
# self-reload can re-exec this daemon with the same flags (see bin/lib/self-reload.sh).
_SR_ORIG_ARGS=("$@")
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
. "$repo/bin/team-env.sh"

interval=30
max_retries=5
read -r -a backoff <<< "${API_BACKOFF_SEC:-30 60 120 300 600}"
once=0
patterns_file="${API_WATCHDOG_PATTERNS:-$repo/bin/api-watchdog.patterns}"
stuck_disabled="${STUCK_WATCHDOG_DISABLED:-0}"
stuck_threshold="${STUCK_THRESHOLD_SEC:-480}"
stuck_max_nudges="${STUCK_MAX_NUDGES:-2}"
# Total frozen time past which a STILL-wedged worker means the orchestrator's
# auto retire+respawn did NOT clear it, so the operator is the only recourse and
# we push ONCE. Transient wedges that the nudge/respawn clears never reach here.
stuck_operator_sec="${STUCK_OPERATOR_SEC:-$((stuck_threshold + 600))}"
# AWAITING-INPUT: a role blocked on an interactive prompt (selection menu /
# confirmation) cannot proceed until someone answers it, and the watchdog never
# does. After this long it escalates: marker file, the orchestrator on the bus,
# then the operator. Lower than the stuck path: a blocked prompt is dead time
# from the first second, not a maybe-transient wedge.
await_disabled="${AWAIT_WATCHDOG_DISABLED:-0}"
await_operator_sec="${AWAIT_OPERATOR_SEC:-300}"
# Gaps between later escalations of the same blocked prompt. Escalating once and
# then never again made a prompt blocked all night look like one blocked for
# five minutes; widening gaps repeat the news without nagging.
read -r -a await_esc_steps <<< "${AWAIT_ESC_STEPS:-1200 3600}"
# Bus delivery to the orchestrator. BUS_SEND_RETRY_S=0 on the call: the scan loop
# must not wait for an absent listener; the next escalation is the retry.
bus_send="${API_WATCHDOG_BUS_SEND:-$repo/bin/bus-send.py}"
bus_timeout="${API_WATCHDOG_BUS_TIMEOUT:-15}"
bus_sink="${API_WATCHDOG_BUS_SINK:-}"
# USAGE-STALL: flat retry cadence for the usage-limit dialog. No max: a retry
# is cheap and idempotent (Escape + "try again" while the dialog is up just
# re-opens it), and the outage ends on the account's schedule, not ours.
usage_retry_sec="${USAGE_RETRY_SEC:-300}"
# Native usage wait (section E): the release of a listed role whose limit ended.
# Confirmation of the clear reading, the grace for a limit that cleared at its
# reset (the native wait resumes within a second of the announced reset, measured
# on a live pane), the read-back of a release, the time between the releases of two
# episodes (the cadence of USAGE_WALL_PROBE_SEC: a wrong release costs one refused
# call), and the fallback for a listed role idle off the banner.
native_confirm_sec="${NATIVE_CLEAR_CONFIRM_SEC:-60}"
native_grace_sec="${NATIVE_RESET_GRACE_SEC:-120}"
native_check_sec="${NATIVE_RELEASE_CHECK_SEC:-60}"
native_gap_sec="${NATIVE_EPISODE_GAP_SEC:-1800}"
native_fallback_sec="${NATIVE_USAGE_FALLBACK_SEC:-900}"
native_send_now_default="${NATIVE_SEND_NOW_KEYS:-C-x C-s}"

# The flat cadence above was written for the FIVE-HOUR session limit, which
# clears on its own inside a shift. A seven-day limit does not: it clears when
# the account resets, days later, or when the operator switches account.
# Retrying that every 300s only files refused calls. Measured on a live
# deployment 2026-10-17: six roles made 67 retries in 76 minutes, all refused;
# run to its reset the same cadence would have made about 3,700. So when the
# role's own refusal record names a reset further out than USAGE_WALL_PAGE_SEC,
# the cadence drops to USAGE_WALL_PROBE_SEC -- slow enough to cost nothing,
# frequent enough to notice an operator /login. A wall with no record, or one
# resetting soon, keeps the old behaviour exactly.
# The operator is PAGED only for a MULTI-DAY wall, a reset at least
# USAGE_WALL_MULTIDAY_SEC (24h) away. A page means a human must act now; a wall
# that resets within the day clears while the team waits, so it is logged and
# filed as info (on a live deployment, a wall ~12h from its reset paged at night).
usage_wall_probe_sec="${USAGE_WALL_PROBE_SEC:-1800}"
usage_wall_page_sec="${USAGE_WALL_PAGE_SEC:-7200}"
usage_wall_multiday_sec="${USAGE_WALL_MULTIDAY_SEC:-86400}"
# API-STALL episode window: a "try again" makes the pane busy for a scan or
# two, the busy path resets the health-file counters, and without a memory the
# retry count restarted at 0 on every re-entry — a role stalling on the SAME
# error (classically a content-filter block) retried forever and never reached
# give-up (observed: 7h at "retry 1/5" on one blocked document, 2026-07-11).
# Stalls separated by less than this window are ONE episode; the count and
# backoff pacing persist across the blips via a marker file (the same
# treatment the usage path got for its push/nudge pacing).
episode_window="${API_EPISODE_WINDOW_SEC:-1800}"

while [ $# -gt 0 ]; do
  case "$1" in
    --interval) interval="$2"; shift 2 ;;
    --max-retries) max_retries="$2"; shift 2 ;;
    --once) once=1; shift ;;
    --patterns) patterns_file="$2"; shift 2 ;;
    -h|--help) sed -n '2,/^$/p' "$0"; exit 0 ;;
    *) echo "unknown arg: $1" >&2; exit 2 ;;
  esac
done

[ -r "$patterns_file" ] || { echo "patterns file unreadable: $patterns_file" >&2; exit 2; }

health_dir="$TEAM_DIR/health"
audit_dir="$TEAM_DIR/audit/api-watchdog"
mkdir -p "$health_dir" "$audit_dir"

# Singleton guard (daemon mode only). Two live api-watchdogs would double every
# push, so refuse to double-start. Verify the pidfile's pid is actually an
# api-watchdog, not just any live pid: after pid reuse a stale pidfile would
# otherwise either lock us out or be ignored. Mirrors tmux-watchdog's guard.
if [ "$once" = 0 ]; then
  # Hard singleton: an exclusive flock on a dedicated fd. Unlike the pidfile
  # check below, the kernel releases it automatically when this process dies (so
  # it never goes stale) AND it blocks a hand-rolled `nohup api-watchdog.sh &`
  # start that bypassed the pidfile guard -- the duplicate case where a manual
  # restart ran two watchdogs and doubled every nudge. fd 200, NOT fd 9: fd 9 is
  # the roster lock the daemon deliberately drops (9>&-). The pidfile stays below
  # for tmux-watchdog's ensure probe and for pid bookkeeping.
  _lockf="${API_WATCHDOG_LOCK:-$TEAM_DIR/api-watchdog.lock}"
  if command -v flock >/dev/null 2>&1 && exec 200>"$_lockf"; then
    if ! flock -n 200; then
      echo "api-watchdog already running (lock $_lockf held); exiting"; exit 0
    fi
  fi
  watchdog_pidf="$TEAM_DIR/api-watchdog.pid"
  if [ -f "$watchdog_pidf" ]; then
    _prev=$(cat "$watchdog_pidf" 2>/dev/null || echo 0)
    # $_prev == $$ means the launcher (team-spawn start guard) already recorded
    # THIS process in the pidfile before our guard ran; treating it as a live
    # peer makes every launcher-started daemon exit at birth.
    if [ "$_prev" != 0 ] && [ "$_prev" != "$$" ] && kill -0 "$_prev" 2>/dev/null \
         && ps -p "$_prev" -o args= 2>/dev/null | grep -q 'api-watchdog'; then
      echo "api-watchdog already running (pid $_prev)"; exit 0
    fi
  fi
  echo $$ > "$watchdog_pidf"
  trap 'trap "" TERM INT; rm -f "$watchdog_pidf"' EXIT   # a second TERM would cut the cleanup short
fi

# Build a single extended-regex from the patterns file (comments + blank ignored).
pattern_regex="$(grep -vE '^[[:space:]]*(#|$)' "$patterns_file" | paste -sd'|' -)"
[ -n "$pattern_regex" ] || { echo "no patterns loaded from $patterns_file" >&2; exit 2; }

# Pure stdin-based pane detectors (BUSY_RE, VOLATILE_RE, _classify_text,
# _is_busy_text, _fingerprint_text). Factored to bin/lib/ so they unit-test
# without a live tmux / the daemon loop.
. "$repo/bin/lib/watchdog-detect.sh"
# The native usage wait (section E): the role list and the account's limit.
. "$repo/bin/lib/usage-native.sh"
. "$repo/bin/lib/usage-wall.sh"
# Self-reload: re-exec this daemon when its own source or a sourced lib changes on disk,
# so a committed fix takes effect without a manual restart. Track $0 + every lib sourced
# above. Checked once per loop below.
. "$repo/bin/lib/self-reload.sh"
# shellcheck source=bin/lib/status-hook.sh
. "$repo/bin/lib/status-hook.sh"
self_reload_init "$0" \
  "$repo/bin/team-env.sh" \
  "$repo/bin/lib/tmux-submit.sh" "$repo/bin/lib/tmux-input.sh" \
  "$repo/bin/lib/watchdog-detect.sh" \
  "$repo/bin/lib/usage-native.sh" "$repo/bin/lib/usage-wall.sh" \
  "$repo/bin/lib/status-hook.sh" \
  "$repo/bin/lib/self-reload.sh" "$repo/bin/lib/notify.sh"

# 2026-09-07: the phone is reached only through bin/lib/notify.sh (classes, mute,
# dedupe, digest, audit). The old one-argument form is kept; notify_legacy maps
# 🔴 to action and everything else to info. Declare page/action explicitly for the
# few sites that need a human now: see docs/OPERATOR-PAGING.md.
# shellcheck disable=SC1091
. "$repo/bin/lib/notify.sh"
NOTIFY_SOURCE=api-watchdog
notify() { notify_legacy "$@"; }
# notify.sh calls this for a push that was due and failed.
notify_report_failed() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) $1" >> "$audit_dir/notify.log" 2>/dev/null || true; }

now() { date +%s; }
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null; }

# ---- tmux-bound wrappers ----------------------------------------------------

# role_transcript <window-id>: resolve the Claude Code session transcript behind
# a pane. Chain (same as compaction-watchdog's probe_pct_from_jsonl): pane pid
# -> ~/.claude/sessions/<pid>.json -> sessionId + cwd -> ~/.claude/projects/
# <slug>/<sessionId>.jsonl. Sets rt_jsonl (the transcript) and rt_subdir (the
# session's subagent transcript dir, may not exist). Returns 1 when the chain
# breaks (not a Claude Code pane, a test fixture, an older CLI).
role_transcript() {
  local wid="$1" pid sess_file sid proj_dir
  rt_jsonl=""; rt_subdir=""
  pid="$(tmux display-message -t "$wid" -p '#{pane_pid}' 2>/dev/null)" || return 1
  [ -n "$pid" ] || return 1
  sess_file="${WATCHDOG_SESSIONS_DIR:-$HOME/.claude/sessions}/${pid}.json"
  [ -f "$sess_file" ] || return 1
  read -r sid proj_dir < <(python3 -c '
import json, os, re, sys
d = json.load(open(sys.argv[1]))
sid = d.get("sessionId", "")
cwd = d.get("cwd", "")
proj_dir = ""
if cwd:
    # Claude Code names the project dir after the cwd with every character
    # other than [A-Za-z0-9] replaced by "-" ("/x/.cache/a.b" -> "-x--cache-a-b").
    slug = re.sub(r"[^A-Za-z0-9]", "-", cwd)
    proj_dir = os.path.join(os.path.expanduser("~"), ".claude", "projects", slug)
print(sid, proj_dir)
' "$sess_file" 2>/dev/null) || return 1
  [ -n "$sid" ] && [ -n "$proj_dir" ] || return 1
  proj_dir="${COMPACT_PROJECT_DIR:-$proj_dir}"
  [ -f "$proj_dir/$sid.jsonl" ] || return 1
  rt_jsonl="$proj_dir/$sid.jsonl"
  rt_subdir="$proj_dir/$sid/subagents"
  return 0
}

# usage_wall_reset <window-id>: echo "<rateLimitType> <resetsAt-epoch>" from the
# newest rejected quota record in the role's transcript, or nothing. Claude Code
# writes a refused call with a top-level quotaLimits object
# {status: rejected, rateLimitType: seven_day, resetsAt: <epoch>}; resetsAt is
# the only end time we are told, so it is the one we pace against.
usage_wall_reset() {
  role_transcript "$1" || return 1
  tail -c 262144 "$rt_jsonl" 2>/dev/null | python3 -c '
import json, sys
kind = reset = None
for line in sys.stdin:
    if "quotaLimits" not in line:
        continue
    try:
        q = json.loads(line).get("quotaLimits")
    except Exception:
        continue
    if not isinstance(q, dict) or q.get("status") != "rejected":
        continue
    k, r = q.get("rateLimitType"), q.get("resetsAt")
    if k and isinstance(r, (int, float)) and not isinstance(r, bool):
        kind, reset = k, int(r)
if kind:
    print(kind, reset)
' 2>/dev/null
}

# role_wall_state <window-id> <now>: usage_wall_state (bin/lib/usage-wall.sh) for
# the model this role uses: a limit for another model family does not hold it. When
# its transcript cannot be found, every refusal on record counts. In a subshell, so
# rt_jsonl stays what the caller resolved.
role_wall_state() { ( role_transcript "$1"; usage_wall_state "$2" "$rt_jsonl" ); }

# transcript_turn_state <window-id>: open | closed | unknown (see
# _transcript_turn_state_text in bin/lib/watchdog-detect.sh). Reads the last
# 64 KiB of the transcript; a turn-end marker is a short record at the very end.
# Reuses rt_jsonl when the caller already resolved it (one python3 start, not two).
transcript_turn_state() {
  [ -n "${rt_jsonl:-}" ] || role_transcript "$1" || { echo unknown; return 0; }
  tail -c 65536 "$rt_jsonl" 2>/dev/null | _transcript_turn_state_text
}

# subagents_progressing <window-id> <seconds>: exit 0 iff a subagent transcript
# under the session was written within the last <seconds>. A parent turn blocks
# while its Task subagents run and its own pane can sit frozen for as long as
# the subagent's tool call takes; the subagent's transcript keeps moving. That
# is work, not a wedge.
subagents_progressing() {
  local wid="$1" secs="$2"
  [ -n "${rt_subdir:-}" ] || role_transcript "$wid" || return 1
  [ -d "$rt_subdir" ] || return 1
  [ -n "$(find "$rt_subdir" -maxdepth 1 -name '*.jsonl' -newermt "-${secs} seconds" -print -quit 2>/dev/null)" ]
}

# persist <file> + all fields. One writer for both failure modes so neither
# clobbers the other's bookkeeping.
persist() {
  local f="$1" state="$2" retries="$3" last_retry="$4" since="$5" \
        fp="$6" fp_since="$7" nudge_fp="$8" nudge_count="$9" last_nudge="${10}"
  # Numeric fields feed `jq --argjson`, which throws "invalid JSON text" on an empty
  # string (the paneless/retired-role path can leave one or more unset). A missing
  # counter/timestamp means "none yet" -> 0; default before the jq call so persist()
  # never aborts (an unguarded empty here spammed the watchdog log with jq errors).
  retries="${retries:-0}"; last_retry="${last_retry:-0}"; since="${since:-0}"
  fp_since="${fp_since:-0}"; nudge_count="${nudge_count:-0}"; last_nudge="${last_nudge:-0}"
  # native: written only while the pane shows Claude Code's own usage-wait banner
  # (u_native, set per role in scan_once); otherwise the record is as before.
  local nat=""; [ "${u_native:-0}" = 1 ] && nat=1
  jq -nc --arg state "$state" \
         --arg nat "$nat" \
         --argjson retries "$retries" \
         --argjson last_retry "$last_retry" \
         --argjson since "$since" \
         --argjson last_seen "${nowts:-$(now)}" \
         --arg fp "$fp" \
         --argjson fp_since "$fp_since" \
         --arg nudge_fp "$nudge_fp" \
         --argjson nudge_count "$nudge_count" \
         --argjson last_nudge "$last_nudge" \
         --arg tok "${tok:-}" \
         '{state:$state, retries:$retries, last_retry_at:$last_retry, since:$since,
           last_seen:$last_seen, fp:$fp, fp_since:$fp_since, nudge_fp:$nudge_fp,
           nudge_count:$nudge_count, last_nudge_at:$last_nudge, tok:$tok}
         + (if $nat == "" then {} else {native:true} end)' \
    > "$f"
}

# The "ORCHESTRATOR wedged" page is made once per wedge, so its push, if it fails, is made again on
# later scans until one is delivered or the wedge clears (notify_page_episode in bin/lib/notify.sh).
wedge_retry_file="$health_dir/orchestrator.wedge-page-retry"
_wedge_page_text() { printf '%s' "[orchestrator/${TEAM_RUN_ID:-legacy}] ORCHESTRATOR wedged ~$1m; operator intervention needed (see PENDING.md)"; }
# _wedge_page_clear <name>: the orchestrator's wedge is over (the pane progresses, the turn ended or
# it is back at its prompt): no further attempt.
_wedge_page_clear() { [ "$1" != orchestrator ] || notify_page_end "$wedge_retry_file"; }

# send a gentle interrupt + nudge to a wedged role's OWN pane.
nudge_pane() {
  local wid="$1" mins="$2"
  tmux send-keys -t "$wid" Escape 2>/dev/null || true
  sleep 0.4
  tmux_submit "$wid" "[watchdog] your last action produced no output for ~${mins}m and looks hung; an Escape was just sent to interrupt it. Abandon that tool call, try a different approach, or report the blocker on the bus (do not silently retry the same call)."
}

# escalate a wedged role to the orchestrator (it holds the goal/context to
# retire+respawn). Pull-safe: a STUCK role is rarely correlated with the
# orchestrator's own health (unlike an API stall), so a one-shot push is fine.
# Never ping the orchestrator about itself.
escalate_stuck() {
  local name="$1" mins="$2" nudged="${3:-$stuck_max_nudges}"
  if [ "$name" = "orchestrator" ]; then
    {
      echo "# Orchestrator wedged"
      echo
      echo "The orchestrator pane has shown no progress for ~${mins}m while busy"
      echo "(stuck on a hung tool call). The watchdog cannot recover it on its own."
      echo "Recovery: attach (${TEAM_RUN_ID:+TEAM_RUN_ID=$TEAM_RUN_ID }bin/attach.sh), send Escape,"
      echo "and re-prompt; if unrecoverable, reset and relaunch from state.md."
    } > "$TEAM_DIR/PENDING.md.tmp.$$" 2>/dev/null \
      && mv -f "$TEAM_DIR/PENDING.md.tmp.$$" "$TEAM_DIR/PENDING.md" 2>/dev/null \
      || rm -f "$TEAM_DIR/PENDING.md.tmp.$$" 2>/dev/null || true
    notify_page_episode "$wedge_retry_file" "ORCHESTRATOR wedged" "$(_wedge_page_text "$mins")"
    status_hook wedged orchestrator "orchestrator made no progress for ~${mins}m while busy; the operator has been asked to intervene"
    return
  fi
  local msg="[watchdog] role '$name' is wedged: ~${mins}m with no pane progress while busy, and ${nudged} interrupt+nudge attempt(s) did not clear it (likely a hung tool call, e.g. the chrome-devtools MCP). Recommend retire+respawn: bin/retire-role.sh $name --force --reason 'stuck/hung tool call' then bin/add-role.sh <goal-file> $name --reason 'respawn after a hung tool call', then re-brief it on its in-flight unit."
  tmux_submit "$TEAM_SESSION:orchestrator" "$msg"
  # NO operator push here: asking the orchestrator to retire+respawn is automated
  # recovery, not something the operator must act on. If that respawn does not
  # clear the wedge, the scan loop re-escalates to the operator (stuck_operator_sec).
}

# escalate an api-stall whose episode exhausted its retries to the orchestrator.
# A plain retry that failed max_retries times in one episode will not clear on
# its own; the orchestrator owns the recovery ladder. The classic case is a
# content-filter block, where the ladder is: split the unit into smaller
# chunks, delegate the blocked passage to a sub-agent writing straight to the
# file, or retire+respawn the owner if its session context is filter-poisoned.
# Never ping the orchestrator about itself (the give-up ntfy push covers that).
# The raw error line is deliberately NOT quoted into the pane: injected verbatim
# it would itself match the stall patterns on the orchestrator's pane and make
# the next scan classify the ORCHESTRATOR stalled-api. It lives in the audit
# log; the message points there.
escalate_apistall() {
  local name="$1" nretries="$2" errline="$3" hint=""
  [ "$name" = "orchestrator" ] && return 0
  if grep -qi 'content filter' <<<"$errline"; then
    hint=" This looks like a content-filter block; a plain retry rarely clears it. Ladder: split the unit into smaller chunks, delegate the blocked passage to a sub-agent writing directly to the file, or retire+respawn the owner if its context is filter-poisoned."
  fi
  tmux_submit "$TEAM_SESSION:orchestrator" "[watchdog] role '$name' has stalled on the same API error $nretries times within one episode and auto-retry is exhausted (error line in $TEAM_DIR/audit/api-watchdog/$name.log).${hint} Intervene: re-brief it around the error, re-route the unit, or retire+respawn."
}

# await_next_gap <escalations-so-far>: seconds from the last escalation of a
# blocked prompt to the next one (AWAIT_ESC_STEPS; past its end the last gap holds).
await_next_gap() {
  local n="$1" i=0 g last=3600
  for g in "${await_esc_steps[@]}"; do
    case "$g" in ''|*[!0-9]*) continue ;; esac
    i=$((i + 1)); last="$g"
    [ "$i" -ge "$n" ] && { echo "$g"; return 0; }
  done
  echo "$last"
}

# await_tell_orchestrator <role> <mins> <n> <marker> <audit-log>: tell the
# orchestrator on the bus that <role> is blocked on an interactive prompt, and log
# whether it was told. The prompt text is NOT quoted: the bus line is shown in the
# orchestrator's pane, and a quoted menu footer there would classify the
# orchestrator itself as awaiting-input on the next scan. It points at the marker.
# A test sets API_WATCHDOG_BUS_SINK; without a sink a real send also needs
# $TEAM_DIR/state.md (a live team has it), so a fixture TEAM_DIR never reaches a
# live bus.
await_tell_orchestrator() {
  local role="$1" mins="$2" n="$3" marker="$4" log="$5" msg
  msg="status: api-watchdog: role '$role' has been blocked ${mins}m on an interactive prompt (escalation $n); nothing it owns proceeds until the prompt is answered. Its screen is in $marker. Answer it only if the action is safe, or re-route its unit. The operator is notified as well; this repeats at widening intervals while it stays blocked."
  if [ -n "$bus_sink" ]; then
    printf '%s --to orchestrator %s\n' "$(iso "$nowts")" "$msg" >> "$bus_sink" 2>/dev/null || true
    echo "$(iso "$nowts") [$role] AWAIT-BUS #$n: written to the test sink $bus_sink" >> "$log"
    return 0
  fi
  if [ ! -f "$TEAM_DIR/state.md" ]; then
    echo "$(iso "$nowts") [$role] AWAIT-BUS #$n: not sent, $TEAM_DIR has no state.md (not a live team)" >> "$log"
    return 0
  fi
  if BUS_SEND_RETRY_S=0 timeout "$bus_timeout" python3 "$bus_send" --name api-watchdog --to orchestrator \
       --text "$msg" </dev/null >/dev/null 2>&1; then
    echo "$(iso "$nowts") [$role] AWAIT-BUS #$n: orchestrator told on the bus" >> "$log"
  else
    echo "$(iso "$nowts") [$role] AWAIT-BUS #$n: bus-send FAILED, the orchestrator was NOT told" >> "$log"
  fi
}

# usage_wake_orchestrator <role> <audit-log>: after a role's recovery from the
# usage dialog is confirmed, wake the orchestrator. Every parked WORKER resumes
# its own aborted turn via the usage path, but an orchestrator that was IDLE when
# usage ran out has no turn to resume, so nothing re-dispatched work and a
# recovered team sat idle until a human noticed (observed: 13h overnight). One
# deduped nudge per USAGE_WAKE_DEDUPE_SEC across the team; skipped while the
# orchestrator is itself usage-stalled (its modal would swallow the typed keys,
# and its own recovery path resumes it anyway), and never about the orchestrator.
usage_wake_orchestrator() {
  local name="$1" log="$2" owf owlast ostate
  [ "$name" != "orchestrator" ] || return 0
  owf="$health_dir/orchestrator.usage-wake"
  owlast=$(cat "$owf" 2>/dev/null || echo 0)
  case "$owlast" in ''|*[!0-9]*) owlast=0;; esac
  ostate="$(jq -r '.state // "unknown"' "$health_dir/orchestrator.json" 2>/dev/null)"
  if [ "$ostate" != "stalled-usage" ] && [ $((nowts - owlast)) -ge "${USAGE_WAKE_DEDUPE_SEC:-3600}" ]; then
    tmux_submit "$TEAM_SESSION:orchestrator" "[watchdog] role '$name' recovered from a usage-limit stall; the usage outage may be over. Check $TEAM_DIR/health/, re-read the ledger, reconcile unit statuses against what is actually committed, and re-dispatch anything in flight. bin/usage-wait-check.sh lists any role still in a usage wait."
    echo "$nowts" > "$owf"
    echo "$(iso "$nowts") [$name] USAGE-WAKE sent to orchestrator" >> "$log"
  fi
}

# ---- Native usage wait (section E, NATIVE WAIT) ------------------------------
# For a role on the usage-native list only. One episode record per role,
# health/<role>.usage-native:
#   "<opened> <walled> <clear> <rel1> <rel2> <seen> <wreset> <spent> <draft> <last>"
# epochs, counts or flags, 0 = not yet; <opened> 0 (or no file) = no episode. A
# record of the earlier 4-field layout reads its fallback epoch as rel1.
#   opened    the scan that opened the episode
#   walled    the last scan at which role_wall_state said the limit stands
#   clear     the first scan at which it said clear after the limit stood (back
#             to 0 when it stands again)
#   rel1 rel2 when release 1 and release 2 were typed (at most two per episode)
#   seen      how many scans in a row read the limit clear since <clear>
#   wreset    the reset the last standing reading named (used when the banner's
#             own retry time cannot be read)
#   spent     when the episode was given up after release 2 did not take
#   draft     1 when the last release found text in the box that is not ours
#   last      the last release of any episode; kept when an episode ends
# Opened by the first decision about a listed role at a usage limit; closed
# (reset in place) by real progress (paths B and C) or at the prompt once nothing
# is left to do (path C). A limit seen standing after a release ends the episode and
# opens the next one. Without a limit on record there is no clear reading to act on,
# so no release: the native wait then ends by itself at the reset.
# THE BOUND on typing: two releases per episode, and the first of an episode at
# least NATIVE_EPISODE_GAP_SEC after <last>, however often the reading flips and
# however many episodes it makes.

# _native_read <role>: the nt_* fields of the record (0 when absent or malformed).
_native_read() {
  local v
  nt_opened=0; nt_walled=0; nt_clear=0; nt_rel1=0; nt_rel2=0; nt_seen=0; nt_wreset=0; nt_spent=0; nt_draft=0; nt_last=0
  [ -r "$health_dir/$1.usage-native" ] \
    && read -r nt_opened nt_walled nt_clear nt_rel1 nt_rel2 nt_seen nt_wreset nt_spent nt_draft nt_last \
         < "$health_dir/$1.usage-native" 2>/dev/null
  for v in nt_opened nt_walled nt_clear nt_rel1 nt_rel2 nt_seen nt_wreset nt_spent nt_draft nt_last; do
    case "${!v:-}" in ''|*[!0-9]*) printf -v "$v" 0 ;; esac
  done
  # A record without <last> (an earlier layout): its releases are in rel1 and rel2.
  for v in "$nt_rel1" "$nt_rel2"; do [ "$v" -le "$nt_last" ] || nt_last=$v; done
  return 0
}
_native_write() {
  printf '%s %s %s %s %s %s %s %s %s %s\n' "$nt_opened" "$nt_walled" "$nt_clear" "$nt_rel1" "$nt_rel2" "$nt_seen" \
    "$nt_wreset" "$nt_spent" "$nt_draft" "$nt_last" > "$health_dir/$1.usage-native" 2>/dev/null || true
}
# _native_new <now>: a fresh episode in the nt_* fields; nt_last stays (now 0: no episode).
_native_new() {
  nt_opened=$1; nt_walled=0; nt_clear=0; nt_rel1=0; nt_rel2=0; nt_seen=0; nt_wreset=0; nt_spent=0; nt_draft=0
}
_native_open() { _native_read "$1"; [ "$nt_opened" -gt 0 ]; }

# _native_end <role> <now> <why>: close an open episode in place, logging it
# (with the release that preceded it).
_native_end() {
  local after=""
  _native_open "$1" || return 0
  if [ "$nt_rel2" -gt 0 ]; then after="; after release 2/2 at $(iso "$nt_rel2")"
  elif [ "$nt_rel1" -gt 0 ]; then after="; after release 1/2 at $(iso "$nt_rel1")"; fi
  _native_new 0; _native_write "$1"
  printf '0\n' > "$health_dir/$1.usage-native-log" 2>/dev/null || true
  echo "$(iso "$2") [$1] usage-wait native episode closed ($3$after)" >> "$audit_dir/$1.log"
}

# _native_decide <role> <window-id> <now> <where> [<retry-in>]: open the episode if
# needed, read the account's limit, update the record, and set nd_act (nd_why says why) to
#   hold      type nothing
#   release   type "try again" and press the send-now chord (_native_release);
#             nd_n is the release number, 1 or 2
#   spent     release 2 did not take: report it once (_native_spent); every later
#             scan holds
# <where> is "banner" (the native banner is on screen; <retry-in> is its announced
# retry in seconds, empty when it cannot be read) or "idle" (at the prompt, off
# the banner).
#   The limit stands, is unknown, or is not on record: hold. Standing after a
#     release: the release was too early or the limit came back, so a new episode.
#   Clear, not confirmed (one reading, younger than NATIVE_CLEAR_CONFIRM_SEC): hold,
#     before either release.
#   Less than NATIVE_EPISODE_GAP_SEC since the last release of an earlier episode:
#     hold.
#   Clear, confirmed, the banner's retry more than NATIVE_RESET_GRACE_SEC away: the
#     limit ended early (an account switch), release now.
#   Clear, confirmed, the banner retrying within the grace: the limit cleared at
#     its reset and Claude Code resumes by itself; release only if the banner is
#     still up NATIVE_RESET_GRACE_SEC after the clear reading.
#   Idle at the prompt: release NATIVE_USAGE_FALLBACK_SEC after the clear reading.
#   The banner still up NATIVE_RELEASE_CHECK_SEC after release 1: release 2. The
#     same after release 2: reported once, then nothing more in the episode.
_native_decide() {
  local name="$1" wid="$2" t="$3" where="$4" rin="${5:-}" ws rc early=0 wr
  _native_read "$name"
  [ "$nt_opened" -gt 0 ] || _native_new "$t"
  ws="$(role_wall_state "$wid" "$t")"; rc=$?
  if [ "$rc" = 0 ]; then
    if [ "$nt_rel1" -gt 0 ] || [ "$nt_rel2" -gt 0 ]; then
      echo "$(iso "$t") [$name] usage-wait native: the limit stands after the release at $(iso "$nt_last"); a new episode, its first release not before $(iso $((nt_last + native_gap_sec)))" >> "$audit_dir/$name.log"
      _native_new "$t"
    fi
    nt_walled=$t; nt_clear=0; nt_seen=0
    read -r _ _ wr <<<"$ws"; case "${wr:-}" in ''|*[!0-9]*) ;; *) nt_wreset=$wr ;; esac
  elif [ "$rc" = 1 ] && [ "$nt_walled" -gt 0 ]; then
    if [ "$nt_clear" -eq 0 ]; then nt_clear=$t; nt_seen=1; else nt_seen=$((nt_seen + 1)); fi
  fi
  nd_act=hold; nd_n=0
  if [ "$rc" = 0 ]; then nd_why="the account's limit stands"
  elif [ "$rc" != 1 ]; then nd_why="the account's limit is unknown (the transcript reader failed)"
  elif [ "$nt_walled" -eq 0 ]; then nd_why="no limit on record in this episode, so no clear reading to act on"
  elif [ "$nt_seen" -lt 2 ] && [ $((t - nt_clear)) -lt "$native_confirm_sec" ]; then
    nd_why="the limit reads clear since $(iso "$nt_clear"); waiting for a second reading"
  elif [ "$nt_rel2" -gt 0 ]; then
    nd_why="both releases of this episode were sent ($(iso "$nt_rel1"), $(iso "$nt_rel2")); nothing more is typed"
    if [ "$where" = banner ] && [ "$nt_spent" -eq 0 ] && [ $((t - nt_rel2)) -ge "$native_check_sec" ]; then
      nt_spent=$t; nd_act=spent
      nd_why="release 2/2 at $(iso "$nt_rel2") did not take: the banner still shows $((t - nt_rel2))s later"
    fi
  elif [ "$nt_rel1" -gt 0 ]; then
    if [ "$where" != banner ]; then nd_why="release 1/2 was sent at $(iso "$nt_rel1")"
    elif [ $((t - nt_rel1)) -lt "$native_check_sec" ]; then
      nd_why="release 1/2 was sent at $(iso "$nt_rel1"); read back after ${native_check_sec}s"
    else
      nd_act=release; nd_n=2
      nd_why="release 1/2 at $(iso "$nt_rel1") did not take: the banner still shows $((t - nt_rel1))s later"
    fi
  elif [ "$nt_last" -gt 0 ] && [ $((t - nt_last)) -lt "$native_gap_sec" ]; then
    nd_why="the limit reads clear since $(iso "$nt_clear"), but the last release of an earlier episode was at $(iso "$nt_last"); the next one not before $(iso $((nt_last + native_gap_sec)))"
  elif [ "$where" = banner ]; then
    if [ -n "$rin" ]; then [ "$rin" -gt "$native_grace_sec" ] && early=1
    elif [ "$nt_wreset" -gt $((t + native_grace_sec)) ]; then early=1; fi
    if [ "$early" = 1 ]; then
      nd_act=release; nd_n=1
      nd_why="the limit reads clear since $(iso "$nt_clear") (confirmed) while"
      if [ -n "$rin" ]; then nd_why="$nd_why the banner announces its retry in ${rin}s: the limit ended early"
      else nd_why="$nd_why the reset on record is $(iso "$nt_wreset"): the limit ended early"; fi
    elif [ $((t - nt_clear)) -lt "$native_grace_sec" ]; then
      nd_why="the limit cleared at its reset $((t - nt_clear))s ago; Claude Code resumes by itself, release only if the banner is still up after ${native_grace_sec}s"
    else
      nd_act=release; nd_n=1
      nd_why="the limit cleared at its reset $((t - nt_clear))s ago and the banner still shows"
    fi
  elif [ $((t - nt_clear)) -lt "$native_fallback_sec" ]; then
    nd_why="the limit cleared $(( (t - nt_clear) / 60 ))m ago; release after $((native_fallback_sec / 60))m"
  else
    nd_act=release; nd_n=1
    nd_why="the limit cleared $(( (t - nt_clear) / 60 ))m ago and the role still idles"
  fi
  _native_write "$name"
}

# _native_hold_log <role> <now> <text>: an audit line for a hold, at most once
# per USAGE_RETRY_SEC per role.
_native_hold_log() {
  local f="$health_dir/$1.usage-native-log" last
  last=$(cat "$f" 2>/dev/null || echo 0); case "$last" in ''|*[!0-9]*) last=0 ;; esac
  [ $(($2 - last)) -ge "$usage_retry_sec" ] || return 0
  echo "$2" > "$f" 2>/dev/null || true
  echo "$(iso "$2") [$1] $3" >> "$audit_dir/$1.log"
}

# _native_release <role> <window-id> <pane-text> <now> <n> <why>: release n (1 or
# 2) of the episode. A line typed into the native wait is queued, not sent, and
# the wait goes on; the send-now chord ends the wait and sends the queued lines as
# a new turn (section E). So: Escape only for a modal (the banner is not one),
# "try again" typed like the usage retry, then, while the banner still shows, the
# chord the queue hint names (NATIVE_SEND_NOW_KEYS when no hint is on screen).
# The chord sends whatever is in the box, queued line or not (measured on 2.1.337),
# so it is pressed only after our own line went in and the box, read again just
# before it, is empty. A draft in the box gets no "try again" and no chord; the
# record marks it (nt_draft) and GAVE UP names one that is still there.
# Not covered: a person who types within about a second, between that read and the
# chord, or between ti_submit's read of the box and its next Enter.
# Recorded whether or not the pane took it, so an episode never gets more than two.
_native_release() {
  local name="$1" wid="$2" t="$4" n="$5" why="$6" typed ok=0 draft=0 after keys src sent boxnow boxrc
  local -a ka
  if printf '%s' "$3" | _has_modal_dialog_text; then
    tmux send-keys -t "$wid" Escape 2>/dev/null || true
    sleep 0.4 200>&-
  fi
  TI_REFUSED=""; TI_HELD_SUBMITTED=""
  if TI_HELD_OK=1 tmux_submit "$wid" "try again: the usage limit has cleared; resume your current unit where you left off" 2>/dev/null; then
    typed="try again typed"; ok=1
  else
    typed="try again NOT typed: ${TI_REFUSED:-send failed}"
    # Refusals that mean text in the box that is not ours: typed before us, typed
    # during our send (left alone), or added to a held prompt of ours.
    case "${TI_REFUSED:-}" in
      "the box holds typed text"*|*"left alone"|"a held prompt of ours was not seen submitted"*) draft=1 ;;
    esac
  fi
  [ -n "${TI_HELD_SUBMITTED:-}" ] && typed="$typed (held prompt of ours submitted first)"
  if [ "$ok" = 1 ]; then
    after="$(tmux capture-pane -t "$wid" -p 2>/dev/null | _fold_box_text)"
    boxnow="$(ti_input_line "$wid" 2>/dev/null)"; boxrc=$?
    if [ "$boxrc" != 0 ]; then
      sent="send-now not pressed: the input box could not be read after our line"
    elif [ -n "$boxnow" ]; then
      draft=1; sent="send-now not pressed: the box holds text again after our line and the send-now key would send it"
    elif printf '%s' "$after" | _is_native_usage_text; then
      keys="$(printf '%s' "$after" | _native_send_now_keys_text)"; src="from the queue hint"
      [ -n "$keys" ] || { keys="$native_send_now_default"; src="no queue hint on screen, NATIVE_SEND_NOW_KEYS"; }
      read -r -a ka <<<"$keys"
      if [ "${#ka[@]}" -gt 0 ] && tmux send-keys -t "$wid" "${ka[@]}" 2>/dev/null; then sent="send-now $keys pressed ($src)"
      else sent="send-now $keys NOT pressed ($src; send failed)"; fi
    else
      sent="send-now not pressed: the banner is gone after the line"
    fi
  elif [ "$draft" = 1 ]; then
    sent="send-now not pressed: a draft is in the box and the send-now key would send it"
  else
    sent="send-now not pressed: our line was not typed"
  fi
  _native_read "$name"; [ "$nt_opened" -gt 0 ] || nt_opened=$t
  if [ "$n" = 2 ]; then nt_rel2=$t; else nt_rel1=$t; fi
  nt_last=$t; nt_draft=$draft
  _native_write "$name"
  echo "$(iso "$t") [$name] usage-wait native RELEASE $n/2: $why; $typed; $sent; read back after ${native_check_sec}s" >> "$audit_dir/$name.log"
}

# _native_spent <role> <window-id> <now> <why>: release 2 did not take. Logged,
# and the orchestrator told once in its pane (not about itself); nothing more is
# typed into the role in this episode.
_native_spent() {
  local name="$1" wid="$2" t="$3" why="$4" ask="Look at its pane" boxnow draftnow
  _native_read "$name"
  # A draft is named when the box holds text now; when the box cannot be read,
  # what the last release found decides.
  draftnow="$nt_draft"
  if boxnow="$(ti_input_line "$wid" 2>/dev/null)"; then
    if [ -n "$boxnow" ]; then draftnow=1; else draftnow=0; fi
  fi
  if [ "$draftnow" = 1 ]; then
    why="$why; a draft is in its input box; the watchdog does not send it"
    ask="Clear its input box by hand (the send-now key would send the draft), then end the wait"
  fi
  echo "$(iso "$t") [$name] usage-wait native GAVE UP: $why; nothing more is typed in this episode" >> "$audit_dir/$name.log"
  if [ "$name" = "orchestrator" ]; then
    echo "$(iso "$t") [$name] usage-wait native GAVE UP: no pane told (this role is the orchestrator)" >> "$audit_dir/$name.log"
    return 0
  fi
  if tmux_submit "$TEAM_SESSION:orchestrator" "[watchdog] role '$name' is still in Claude Code's usage wait after two releases, while the account's limit reads clear ($why). $ask; send-now sends whatever is in its input box, so check the box first. bin/usage-wait-check.sh lists every role still waiting. Audit: $audit_dir/$name.log" 2>/dev/null; then
    echo "$(iso "$t") [$name] usage-wait native GAVE UP: orchestrator told in its pane" >> "$audit_dir/$name.log"
  else
    echo "$(iso "$t") [$name] usage-wait native GAVE UP: the orchestrator was NOT told (${TI_REFUSED:-its pane refused the message})" >> "$audit_dir/$name.log"
  fi
}

scan_once() {
  if ! tmux has-session -t "$TEAM_SESSION" 2>/dev/null; then return 0; fi
  # The usage-native role list, read once per scan (bin/lib/usage-native.sh;
  # empty when the file is missing).
  u_native_roles="$(usage_native_roles)"
  tmux list-windows -t "$TEAM_SESSION" -F '#{window_id}'$'\t''#{window_name}' 2>/dev/null \
  | while IFS=$'\t' read -r wid name; do
      [ -n "$name" ] || continue
      visible="$(tmux capture-pane -t "$wid" -p 2>/dev/null | _fold_box_text)"
      state="$(printf '%s' "$visible" | _classify_text)"
      busy=0; printf '%s' "$visible" | _is_busy_text && busy=1
      # u_native: Claude Code's own usage-wait banner is on screen. u_listed: the
      # role is on the usage-native list.
      u_native=0; printf '%s' "$visible" | _is_native_usage_text && u_native=1
      u_listed=0; usage_native_listed "$name" "$u_native_roles" && u_listed=1
      fp="$(printf '%s' "$visible" | _fingerprint_text)"
      tok="$(printf '%s' "$visible" | _token_readout)"

      hf="$health_dir/$name.json"
      af="$audit_dir/$name.log"
      [ -f "$hf" ] || echo '{}' > "$hf"
      # One jq per role per scan, not one per field. \037 is not IFS whitespace,
      # so an empty field (fp, tok, nudge_fp) keeps its position; on a jq failure
      # read assigns every name empty and the numeric defaults below apply.
      IFS=$'\037' read -r prev retries last_retry since prev_fp prev_tok fp_since nudge_fp nudge_count last_nudge < <(
        jq -r '[(.state // "unknown"), (.retries // 0), (.last_retry_at // 0), (.since // 0),
                (.fp // ""), (.tok // ""), (.fp_since // 0), (.nudge_fp // ""),
                (.nudge_count // 0), (.last_nudge_at // 0)] | map(tostring) | join("\u001f")' "$hf" 2>/dev/null)
      retries="${retries:-0}"; last_retry="${last_retry:-0}"; since="${since:-0}"
      fp_since="${fp_since:-0}"; nudge_count="${nudge_count:-0}"; last_nudge="${last_nudge:-0}"
      nowts=$(now)

      # Recover from a prior awaiting-input the moment the prompt clears (a human
      # answered, or it moved on to work/idle), whatever state it moved to. Drop
      # the operator marker so the external watcher stops flagging it.
      if [ "$state" != "awaiting-input" ] && { [ "$prev" = "awaiting-input" ] || [ "$prev" = "awaiting-input-esc" ]; }; then
        echo "$(iso "$nowts") [$name] RECOVERED-AWAIT (interactive prompt cleared)" >> "$af"
        rm -f "$health_dir/awaiting-$name.md" 2>/dev/null || true
        # Reset the escalation count (an empty file reads as none), so the next blocked
        # prompt starts at escalation 1 after AWAIT_OPERATOR_SEC.
        [ -f "$health_dir/$name.await-esc" ] && : > "$health_dir/$name.await-esc"
        # Only an ESCALATED wait was announced outside, so only that gets a recovery notice.
        [ "$prev" = "awaiting-input-esc" ] && status_hook operator-answered "$name" "the interactive prompt cleared; work resumes"
      fi

      # USAGE-RECOVERED, confirmed. Leaving stalled-usage is not proof of recovery: each
      # "try again" makes the pane busy for a scan before the dialog re-opens, so one
      # outage leaves and re-enters the state many times. Report recovery only after the
      # role has stayed OFF the dialog for USAGE_RECOVERED_CONFIRM_SEC (marker file), and
      # wake the orchestrator from here. The wake used to fire only when a role went from
      # the dialog straight to an idle prompt; a recovering role is busy on its first scan
      # (it resumes its turn), so with default settings the wake almost never fired.
      _urf="$health_dir/$name.usage-left"
      if [ "$state" = "stalled-usage" ]; then
        rm -f "$_urf" 2>/dev/null || true
      elif [ "$prev" = "stalled-usage" ]; then
        echo "$nowts" > "$_urf" 2>/dev/null || true
        rm -f "$health_dir/$name.usage-wall" 2>/dev/null || true
      elif [ -f "$_urf" ]; then
        _urt=$(cat "$_urf" 2>/dev/null || echo 0); case "$_urt" in ''|*[!0-9]*) _urt=0;; esac
        if [ $((nowts - _urt)) -ge "${USAGE_RECOVERED_CONFIRM_SEC:-600}" ]; then
          rm -f "$_urf" 2>/dev/null || true
          echo "$(iso "$nowts") [$name] USAGE-RECOVERED (off the usage dialog for ${USAGE_RECOVERED_CONFIRM_SEC:-600}s)" >> "$af"
          status_hook usage-recovered "$name" "working again; the usage limit dialog has stayed clear for $(( ${USAGE_RECOVERED_CONFIRM_SEC:-600} / 60 )) minutes"
          usage_wake_orchestrator "$name" "$af"
        fi
      fi

      # --- E. USAGE-STALL path (parked on the usage-limit dialog) ------------
      # Auto-recoverable: Escape dismisses the modal, "try again" resumes the
      # aborted turn once usage returns. Retried indefinitely on a flat cadence
      # (see header); the operator is notified ONCE on entry.
      if [ "$state" = "stalled-usage" ]; then
        if [ "$prev" != "stalled-usage" ]; then
          # A retry attempt makes the pane busy for a scan or two before the
          # dialog re-opens, so one continuous outage re-enters this path many
          # times. Keep last_retry (nudge pacing survives the blip) and dedupe
          # the operator push with a marker file: one push per role per
          # USAGE_PUSH_DEDUPE_SEC (default 3600), not one per oscillation.
          since=$nowts; retries=0
          echo "$(iso "$nowts") [$name] USAGE-STALL (usage-limit dialog; auto-retrying every ${usage_retry_sec}s)" >> "$af"
          _upf="$health_dir/$name.usage-pushed"
          _uplast=$(cat "$_upf" 2>/dev/null || echo 0)
          case "$_uplast" in ''|*[!0-9]*) _uplast=0;; esac  # truncated/garbled marker => treat as never
          _wallf="$health_dir/$name.usage-wall"
          rm -f "$_wallf" 2>/dev/null || true
          _wall="$(usage_wall_reset "$wid" 2>/dev/null)" || _wall=""
          # Claude Code writes the refused call that names the reset a few seconds after the dialog
          # shows (measured on a live run: dialog seen at :23, record written at :26). A single read
          # here came back empty, a two-day wall was taken for a near one, and the role got a typed
          # retry every USAGE_RETRY_SEC for two days instead of one every USAGE_WALL_PROBE_SEC.
          # Read again every 2 s for up to USAGE_WALL_READ_WAIT s before taking the wall as near.
          _wwait=0
          while [ -z "$_wall" ] && [ "$_wwait" -lt "${USAGE_WALL_READ_WAIT:-6}" ]; do
            sleep 2 200>&-; _wwait=$((_wwait + 2))
            _wall="$(usage_wall_reset "$wid" 2>/dev/null)" || _wall=""
          done
          _wkind="${_wall%% *}"; _wreset="${_wall##* }"
          [ -n "$_wall" ] || { _wkind=""; _wreset=0; }
          case "$_wreset" in ''|*[!0-9]*) _wreset=0 ;; esac
          _multiday=0
          if [ "$_wreset" -gt 0 ] && [ $((_wreset - nowts)) -ge "$usage_wall_page_sec" ]; then
            _multiday=1
            printf '%s %s\n' "$_wkind" "$_wreset" > "$_wallf" 2>/dev/null || true
            _whrs=$(( (_wreset - nowts + 1800) / 3600 ))
            echo "$(iso "$nowts") [$name] USAGE-WALL ($_wkind; resets $(iso "$_wreset"), ~${_whrs}h; probing every ${usage_wall_probe_sec}s)" >> "$af"
          fi
          if [ $((nowts - _uplast)) -ge "${USAGE_PUSH_DEDUPE_SEC:-3600}" ]; then
            if [ "$_multiday" = 1 ] && [ $((_wreset - nowts)) -lt "$usage_wall_multiday_sec" ]; then
              # A far wall, but not multi-day: logged and filed as info, never paged.
              echo "$(iso "$nowts") [$name] USAGE-WALL not paged: reset ~${_whrs}h away, under $((usage_wall_multiday_sec / 3600))h (only a multi-day wall pages)" >> "$af"
              notify "🟠 [orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' hit the $_wkind limit; it clears at $(iso "$_wreset") (~${_whrs}h); probing every $((usage_wall_probe_sec / 60))m, not paged (under $((usage_wall_multiday_sec / 3600))h)"
              status_hook usage-wall "$name" "hit the $_wkind limit; resets $(iso "$_wreset") (~${_whrs}h)"
            elif [ "$_multiday" = 1 ]; then
              # ONE PAGE PER WALL. Every role enters this path on its own, at its own
              # time, and the marker above dedupes per role only, so the subject used
              # to be the same "usage wall: seven_day" for all of them and the only
              # cross-role dedupe was the 30-minute page window: one wall paged 4
              # times on a live deployment (2026-11-01, an hour or more apart). The
              # wall is now named by kind AND reset, so later roles hitting the SAME
              # wall are deduped and a NEW wall (another kind or another reset) pages
              # again. The window is not "until the reset, measured from now":
              # notify.sh compares it with now - stamp, so a role entering past the
              # wall's midpoint would page again. Because the subject carries the
              # reset, any stamp under it was written during THIS wall, so the window
              # only has to outlast the longest wall (seven_day; 8 days with margin).
              # A passed reset never reaches here: _multiday needs the reset at least
              # usage_wall_page_sec ahead. The stamp is still written only after a
              # delivered push (notify.sh), so a failed page is retried by the next
              # role that enters.
              # The page names the roles that hit the limit; it does not say that the
              # team is stopped (it once did while a single role was on the dialog and
              # every other role kept working). A role counts when its wall marker
              # holds the same kind and a reset still ahead (this role's was written
              # just above). The page is sent once per wall, so it can only name the
              # roles known when it is sent, and it says so.
              _uw_roles=""; _uw_n=0
              for _uw_f in "$health_dir"/*.usage-wall; do
                [ -f "$_uw_f" ] || continue
                _uw_k=""; _uw_r=0; read -r _uw_k _uw_r < "$_uw_f" 2>/dev/null || true
                [ "$_uw_k" = "$_wkind" ] || continue
                case "$_uw_r" in ''|*[!0-9]*) continue ;; esac
                [ "$_uw_r" -gt "$nowts" ] || continue
                _uw_roles="${_uw_roles:+$_uw_roles, }$(basename "$_uw_f" .usage-wall)"; _uw_n=$((_uw_n + 1))
              done
              [ "$_uw_n" -gt 0 ] || { _uw_roles="$name"; _uw_n=1; }
              if [ "$_uw_n" = 1 ]; then _uw_who="When this page was sent, 1 role had hit this limit: $_uw_roles"
              else _uw_who="When this page was sent, $_uw_n roles had hit this limit: $_uw_roles"; fi
              NOTIFY_PAGE_REPEAT_SEC=$(( 8 * 86400 )) \
              notify_operator page "usage wall: $_wkind, resets $(iso "$_wreset")" "[orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' hit the $_wkind limit; it does not clear until $(iso "$_wreset") (~${_whrs}h). $_uw_who. The roles not listed had not hit it then; a role stops if it hits the limit before the reset time. This page is sent once per limit, so roles that hit it later are not listed here. The limit ends at the reset time, earlier if the account usage is reset, or when you switch account with /login. Probing every $((usage_wall_probe_sec / 60))m in case you do."
              status_hook usage-wall "$name" "hit the $_wkind limit; no reset before $(iso "$_wreset"), operator /login needed"
            else
              notify "🟠 [orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' hit the usage limit; auto-retrying every ${usage_retry_sec}s until usage returns"
              status_hook usage-wall "$name" "usage limit reached; paused until it resets (auto-retry every ${usage_retry_sec}s)"
            fi
            echo "$nowts" > "$_upf"
          fi
        fi
        if [ "$u_native" = 1 ] && [ "$prev" != "stalled-usage" ]; then
          if [ "$u_listed" = 1 ]; then
            echo "$(iso "$nowts") [$name] USAGE-NATIVE: Claude Code's own usage wait is on screen; the role is on the usage-native list, so nothing is typed into it while the account's limit stands, and it is released once the limit reads clear" >> "$af"
          else
            echo "$(iso "$nowts") [$name] USAGE-NATIVE on a role NOT on the usage-native list (its environment carries CLAUDE_CODE_RETRY_WATCHDOG); handled as the usage dialog, typed into as before" >> "$af"
          fi
        fi
        # Pace nudges via a marker file rather than last_retry: the health
        # file's counters are reset by the active/busy paths on every blip
        # between attempts, but one outage is one episode and the cadence
        # must span it.
        _unf="$health_dir/$name.usage-nudged"
        _unlast=$(cat "$_unf" 2>/dev/null || echo 0)
        case "$_unlast" in ''|*[!0-9]*) _unlast=0;; esac  # truncated/garbled marker => treat as never
        # A multi-day wall is paced on its own reset, not the flat cadence; the
        # marker expires by wall clock, and on recovery (below).
        _cadence="$usage_retry_sec"
        _wallf="$health_dir/$name.usage-wall"
        if [ -f "$_wallf" ]; then
          read -r _wkind _wreset < "$_wallf" 2>/dev/null || { _wkind=""; _wreset=0; }
          case "${_wreset:-0}" in ''|*[!0-9]*) _wreset=0 ;; esac
          if [ "$_wreset" -gt "$nowts" ]; then _cadence="$usage_wall_probe_sec"; else rm -f "$_wallf" 2>/dev/null || true; fi
        fi
        # Native usage wait: a listed role is typed into here as before only when
        # the old dialog shows instead of the banner (the native wait is then not
        # in effect); otherwise it is held, released (at most twice per episode, see THE BOUND),
        # or given up on after release 2 did not take.
        _nact=""
        if [ "$u_listed" = 1 ]; then
          if [ "$u_native" = 1 ]; then
            _native_decide "$name" "$wid" "$nowts" banner "$(printf '%s' "$visible" | _native_retry_in_text)"; _nact="$nd_act"
          else _nact=old-dialog; fi
        fi
        if [ "$_nact" = hold ]; then
          _native_hold_log "$name" "$nowts" "usage-wait native, not typed: its usage banner shows and $nd_why"
        elif [ "$_nact" = spent ]; then
          _native_spent "$name" "$wid" "$nowts" "$nd_why"
        elif [ "$_nact" = release ]; then
          _native_release "$name" "$wid" "$visible" "$nowts" "$nd_n" "$nd_why"
          retries=$((retries + 1)); last_retry=$nowts
          echo "$nowts" > "$_unf"
        elif [ $((nowts - _unlast)) -ge "$_cadence" ]; then
          # A modal swallows typed keys, so dismiss it before nudging.
          if printf '%s' "$visible" | _has_modal_dialog_text; then
            tmux send-keys -t "$wid" Escape 2>/dev/null || true
            sleep 0.4
          fi
          # The role is in a usage episode here, so a prompt of ours that Claude Code put back into the box at the
          # limit may be submitted first (TI_HELD_OK, bin/lib/tmux-input.sh).
          TI_REFUSED=""; TI_HELD_SUBMITTED=""
          if TI_HELD_OK=1 tmux_submit "$wid" "try again — the usage limit may have reset; resume your current unit where you left off" 2>/dev/null; then _typed=""
          else _typed=" NOT typed: ${TI_REFUSED:-send failed}"; fi
          [ -n "${TI_HELD_SUBMITTED:-}" ] && _typed="$_typed (held prompt of ours submitted first)"
          retries=$((retries + 1)); last_retry=$nowts
          echo "$nowts" > "$_unf"
          _old=""; [ "$_nact" = old-dialog ] && _old=" (role on the usage-native list, but the old usage dialog shows: the native wait is not in effect, typed as before)"
          echo "$(iso "$nowts") [$name] usage-retry $retries (cadence ${_cadence}s)$_old$_typed" >> "$af"
        fi
        persist "$hf" "stalled-usage" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
        continue
      fi

      # --- A. API-STALL path (idle at prompt with an error pattern) ----------
      if [ "$state" = "stalled-api" ]; then
        errline="$(printf '%s' "$visible" | tail -15 | grep -iE "$pattern_regex" | head -1 | sed 's/^[[:space:]]*//')"
        _aef="$health_dir/$name.api-episode"
        if [ "$prev" != "stalled-api" ] && [ "$prev" != "give-up" ]; then
          # Episode memory (marker file; see episode_window above): if the
          # previous stall/retry was within the window, this is the SAME
          # episode continuing across a busy blip — restore its counters so
          # repeated same-error stalls actually reach give-up and escalate.
          _ep="$(cat "$_aef" 2>/dev/null || echo '')"
          _ep_r="${_ep%% *}"; _ep_t="${_ep##* }"
          case "$_ep_r" in ''|*[!0-9]*) _ep_r=0;; esac
          case "$_ep_t" in ''|*[!0-9]*) _ep_t=0;; esac
          if [ "$_ep_t" -gt 0 ] && [ $((nowts - _ep_t)) -le "$episode_window" ]; then
            retries=$_ep_r; last_retry=$_ep_t
            [ "$since" -eq 0 ] && since=$nowts
            echo "$(iso "$nowts") [$name] STALLED again (episode continues at $retries retries)" >> "$af"
          else
            since=$nowts; retries=0; last_retry=0
            rm -f "$health_dir/$name.api-giveup-sent" 2>/dev/null || true
            echo "$(iso "$nowts") [$name] STALLED (api/network error)" >> "$af"
          fi
          # No operator push: the watchdog auto-retries with backoff. Only the
          # terminal give-up (retries exhausted) below pushes.
        fi
        if [ "$retries" -ge "$max_retries" ]; then
          # Terminal for this episode: push the operator AND hand the error to
          # the orchestrator (it owns the recovery ladder), ONCE per episode.
          # Marker-deduped: give-up re-enters on every busy blip, and before
          # the dedupe each re-entry restarted the retry loop from 0 instead
          # of escalating.
          _gf="$health_dir/$name.api-giveup-sent"
          if [ ! -f "$_gf" ]; then
            echo "$(iso "$nowts") [$name] GIVE-UP after $retries retries (episode window ${episode_window}s; error: ${errline:-unavailable}); asked orchestrator to intervene" >> "$af"
            notify "🔴 [orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' still failing after $retries retries (${errline:-api error}); orchestrator asked to intervene"
            status_hook wedged "$name" "the same API error persisted through $retries retries; the orchestrator has been asked to intervene"
            escalate_apistall "$name" "$retries" "$errline"
            echo "$nowts" > "$_gf"
          fi
          persist "$hf" "give-up" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        idx="$retries"; [ "$idx" -ge "${#backoff[@]}" ] && idx=$((${#backoff[@]} - 1))
        required=${backoff[$idx]}
        elapsed=$((nowts - last_retry))
        # Native usage wait: nothing is typed into a listed role while the
        # account's limit stands; its retries do not advance.
        if [ "$u_listed" = 1 ] && { [ "$last_retry" -eq 0 ] || [ "$elapsed" -ge "$required" ]; } \
             && role_wall_state "$wid" "$nowts" >/dev/null; then
          _native_hold_log "$name" "$nowts" "usage-wait native, not typed: API-stall retry $((retries + 1))/$max_retries held, the account's limit stands"
          persist "$hf" "stalled-api" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        if [ "$last_retry" -eq 0 ] || [ "$elapsed" -ge "$required" ]; then
          tmux_submit "$wid" 'try again'
          retries=$((retries + 1)); last_retry=$nowts
          echo "$retries $last_retry" > "$_aef"
          echo "$(iso "$nowts") [$name] retry $retries/$max_retries (waited ${required}s)" >> "$af"
        fi
        persist "$hf" "stalled-api" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
        continue
      fi

      # --- D. AWAITING-INPUT path (blocked on an interactive operator prompt) -
      # A selection menu / confirmation is on screen: the session is blocked
      # until someone answers and nothing it owns proceeds. The watchdog never
      # answers it. Once it has waited past await_operator_sec we escalate: write
      # a marker file an external watcher can see, tell the orchestrator on the
      # bus, notify the operator; then again at the AWAIT_ESC_STEPS gaps while
      # it stays blocked. Re-armed by the RECOVERED-AWAIT cleanup above.
      if [ "$state" = "awaiting-input" ] && [ "$await_disabled" != 1 ]; then
        # Escalation ladder. A per-role file holds "<escalations> <epoch of the last>";
        # the first escalation is due AWAIT_OPERATOR_SEC after `since`, each later one
        # the next AWAIT_ESC_STEPS gap after the previous one. A new blocked prompt
        # starts from zero whatever an earlier one left behind.
        _escf="$health_dir/$name.await-esc"
        if [ "$prev" != "awaiting-input" ] && [ "$prev" != "awaiting-input-esc" ]; then
          since=$nowts
          [ -s "$_escf" ] && : > "$_escf"
          echo "$(iso "$nowts") [$name] AWAITING-INPUT (blocked on interactive prompt)" >> "$af"
        fi
        [ "$since" -eq 0 ] && since=$nowts
        waited=$((nowts - since))
        _esc_n=0; _esc_last=0
        [ -s "$_escf" ] && read -r _esc_n _esc_last < "$_escf" 2>/dev/null
        case "$_esc_n" in ''|*[!0-9]*) _esc_n=0 ;; esac
        case "$_esc_last" in ''|*[!0-9]*) _esc_last=0 ;; esac
        if [ "$_esc_n" -eq 0 ]; then _due=$((since + await_operator_sec))
        else _due=$((_esc_last + $(await_next_gap "$_esc_n"))); fi
        if [ "$nowts" -ge "$_due" ]; then
          mins=$((waited / 60)); _esc_n=$((_esc_n + 1))
          marker="$health_dir/awaiting-$name.md"
          {
            echo "# Decision needed: role '$name' blocked ${mins}m (escalation $_esc_n)"
            echo
            echo "_$(iso "$nowts")_ — '$name' is waiting on an interactive prompt"
            echo "(selection menu / confirmation). Nothing it owns proceeds until"
            echo "someone answers. Attach: ${TEAM_RUN_ID:+TEAM_RUN_ID=$TEAM_RUN_ID }bin/attach.sh"
            echo
            echo '```'
            printf '%s\n' "$visible" | tail -20
            echo '```'
          } > "$marker" 2>/dev/null || true
          echo "$(iso "$nowts") [$name] AWAITING-INPUT-ESCALATED #$_esc_n (blocked ${mins}m; marker=$marker)" >> "$af"
          # The orchestrator first: it can often answer or re-route without a human.
          # Never told about itself. Then the operator, as before; notify.sh dedupes an
          # action by subject (NOTIFY_ACTION_COOLDOWN_SEC), so repeats reach the phone
          # at most once per cooldown and are logged otherwise.
          [ "$name" != "orchestrator" ] && await_tell_orchestrator "$name" "$mins" "$_esc_n" "$marker" "$af"
          [ "$_esc_n" -eq 1 ] && status_hook awaiting-operator "$name" "blocked ${mins}m on an interactive prompt that only its operator can answer; nothing it owns proceeds until then"
          notify_operator action "role blocked: $name" "[orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' blocked ${mins}m on an interactive prompt (escalation $_esc_n); decision needed (see $marker)"
          printf '%s %s\n' "$_esc_n" "$nowts" > "$_escf" 2>/dev/null || true
          persist "$hf" "awaiting-input-esc" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        # Not yet due: hold state (an -esc stays -esc between escalations).
        newstate="awaiting-input"; [ "$prev" = "awaiting-input-esc" ] && newstate="awaiting-input-esc"
        persist "$hf" "$newstate" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
        continue
      fi

      # --- B. STUCK path (busy spinner, but no liveness) ---------------------
      # Liveness = pane content changed OR the streaming token count advanced.
      # The token readout climbs while the model streams or THINKS but freezes
      # on a hung tool call, so a long legitimate think (static body, climbing
      # tokens) is correctly treated as alive, not wedged.
      alive=0
      [ "$fp" != "$prev_fp" ] && alive=1
      [ -n "$tok" ] && [ "$tok" != "$prev_tok" ] && alive=1
      if [ "$busy" = 1 ] && [ "$stuck_disabled" != 1 ]; then
        # 2026-09-11: the pane is not the only witness. Before the stuck ladder
        # can interrupt or escalate, ask the session's own transcript.
        #   closed  -> the last turn ENDED: the role is idle at its prompt and the
        #              "busy" reading is chrome (a stale agents panel, a token
        #              readout in prose). VETO: no nudge, no page, ladder reset.
        #              Three false stuck episodes and one priority-5 page on
        #              2026-09-10 had exactly this shape.
        #   open    -> a turn is in flight; a subagent transcript still being
        #              written counts as liveness (the parent pane sits frozen
        #              while its Task subagents work). Otherwise fall through to
        #              the pane logic: a hung tool call is still caught.
        #   unknown -> no transcript behind the pane (test fixture, other CLI):
        #              pane-only, as before.
        # Resolve the transcript HERE, not inside the $(...) below: a subshell's
        # rt_subdir is lost, and subagents_progressing would resolve it again.
        rt_jsonl=""; rt_subdir=""
        role_transcript "$wid" && tstate="$(transcript_turn_state "$wid")" || tstate=unknown
        if [ "$tstate" = "closed" ]; then
          # Keep the frozen clock running across the veto so the misread leaves a
          # trail: one STUCK-VETO line per threshold window while it lasts.
          if [ "$fp_since" -eq 0 ] || [ "$fp" != "$prev_fp" ]; then fp_since=$nowts; fi
          frozen=$((nowts - fp_since))
          if [ "$prev" = "stuck" ] || [ "$prev" = "stuck-giveup" ] || [ "$prev" = "stuck-giveup-esc" ]; then
            echo "$(iso "$nowts") [$name] RECOVERED-STUCK (transcript: turn ended; the session answered)" >> "$af"
            _wedge_page_clear "$name"
            status_hook recovered "$name" "turn ended, the session is idle"
            fp_since=$nowts
          elif [ "$frozen" -ge "$stuck_threshold" ]; then
            echo "$(iso "$nowts") [$name] STUCK-VETO (pane read busy+frozen $((frozen / 60))m, transcript says the turn ended; idle, not wedged; no nudge)" >> "$af"
            fp_since=$nowts
          fi
          # Ladder reset: an ended turn means any earlier nudge was answered, so
          # this episode is over. The next real wedge starts at nudge 1/N again
          # instead of inheriting a lifetime count and paging on first sight
          # (the 2026-09-10 page was exactly that: nudge 3 of a max of 2).
          persist "$hf" "active" 0 0 "$nowts" "$fp" "$fp_since" "" 0 "$last_nudge"
          continue
        fi
        if [ "$tstate" = "open" ] && subagents_progressing "$wid" "$stuck_threshold"; then
          alive=1
        fi
        if [ "$alive" = 1 ]; then
          # Real progress (or the model responding to our nudge): reset tracking.
          if [ "$prev" = "stuck" ] || [ "$prev" = "stuck-giveup" ] || [ "$prev" = "stuck-giveup-esc" ]; then
            echo "$(iso "$nowts") [$name] RECOVERED-STUCK (pane progressing again)" >> "$af"
            _wedge_page_clear "$name"
            # No push: a wedge that recovered is not actionable. Logged only.
          fi
          [ "$u_listed" = 1 ] && _native_end "$name" "$nowts" "the pane progresses again"
          persist "$hf" "active" 0 0 "$nowts" "$fp" "$nowts" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        # Content unchanged since fp_since.
        frozen=$((nowts - fp_since))
        if [ "$fp_since" -eq 0 ]; then frozen=0; fp_since=$nowts; fi
        if [ "$frozen" -lt "$stuck_threshold" ]; then
          # busy and tracking, not yet stuck
          persist "$hf" "active" 0 0 "$nowts" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        mins=$((frozen / 60))
        # Native usage wait: a frozen pane on a listed role is waiting, not wedged,
        # while the account's limit stands (a subagent can wait behind a still
        # spinner; the banner itself never reaches here, it is stalled-usage). No
        # Escape, no nudge, no escalation; the stuck clock starts again, so the
        # ladder resumes only after a further STUCK_THRESHOLD_SEC frozen without it.
        if [ "$u_listed" = 1 ] && role_wall_state "$wid" "$nowts" >/dev/null; then
          _native_hold_log "$name" "$nowts" "usage-wait native, not typed: busy and frozen ${mins}m, but the account's limit stands; no interrupt, no nudge, no escalation"
          persist "$hf" "active" 0 0 "$nowts" "$fp" "$nowts" "$nudge_fp" "$nudge_count" "$last_nudge"
          continue
        fi
        if [ "$nudge_fp" = "$fp" ]; then
          # We already nudged for THIS exact frozen content and it is STILL
          # frozen: the gentle interrupt did not take.
          if [ "$prev" != "stuck-giveup" ] && [ "$prev" != "stuck-giveup-esc" ]; then
            # First give-up: log + ask the orchestrator to retire+respawn. This is
            # AUTOMATED recovery, so NO operator push yet.
            echo "$(iso "$nowts") [$name] STUCK-GIVEUP (nudge ineffective, frozen ${mins}m); asked orchestrator to retire+respawn" >> "$af"
            escalate_stuck "$name" "$mins" "$nudge_count"
            persist "$hf" "stuck-giveup" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$nowts"
            continue
          fi
          # The orchestrator's own wedge page, if its push failed, is made again here.
          [ "$name" != orchestrator ] || notify_page_retry "$wedge_retry_file" "ORCHESTRATOR wedged" "$(_wedge_page_text "$mins")"
          # Already gave up and the orchestrator was asked to retire+respawn, but
          # the pane is STILL frozen on the same content (a respawn would change the
          # pane), so the automated recovery did NOT clear it. Once it has stayed
          # frozen past the operator threshold, a human is the only recourse: push
          # ONCE (mark -esc so it never repeats).
          if [ "$prev" = "stuck-giveup" ] && [ "$frozen" -ge "$stuck_operator_sec" ]; then
            echo "$(iso "$nowts") [$name] STUCK-UNRECOVERED (frozen ${mins}m; auto retire+respawn did not clear it)" >> "$af"
            notify_operator page "role stuck past -esc: $name" "[orchestrator/${TEAM_RUN_ID:-legacy}] role '$name' STILL stuck ${mins}m; auto retire+respawn did not clear it, manual intervention needed"
            persist "$hf" "stuck-giveup-esc" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$nowts"
            continue
          fi
          # Still frozen, waiting on auto-recovery (or already escalated): just persist
          # the current giveup state, no repeat push.
          persist "$hf" "$prev" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$nudge_fp" "$nudge_count" "$nowts"
          continue
        fi
        nudge_count=$((nudge_count + 1))
        if [ "$nudge_count" -gt "$stuck_max_nudges" ]; then
          echo "$(iso "$nowts") [$name] STUCK-GIVEUP after $((nudge_count-1)) nudges (frozen ${mins}m)" >> "$af"
          escalate_stuck "$name" "$mins" "$((nudge_count - 1))"
          persist "$hf" "stuck-giveup" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$fp" "$nudge_count" "$nowts"
          continue
        fi
        if [ "$prev" != "stuck" ]; then
          echo "$(iso "$nowts") [$name] STUCK (busy + pane frozen ${mins}m); interrupt+nudge $nudge_count/$stuck_max_nudges" >> "$af"
          # No operator push: the watchdog is auto-nudging. Only a wedge that the
          # nudge AND the orchestrator respawn both fail to clear escalates (above).
        else
          echo "$(iso "$nowts") [$name] STUCK still (frozen ${mins}m); interrupt+nudge $nudge_count/$stuck_max_nudges" >> "$af"
        fi
        nudge_pane "$wid" "$mins"
        # Mark the fp we nudged on; if it is STILL this fp next time => escalate.
        persist "$hf" "stuck" "$retries" "$last_retry" "$since" "$fp" "$fp_since" "$fp" "$nudge_count" "$nowts"
        continue
      fi

      # --- C. ACTIVE / IDLE (not stalled, not busy-frozen) -------------------
      if [ "$prev" = "stalled-usage" ]; then
        echo "$(iso "$nowts") [$name] RECOVERED-USAGE after $retries retries (usage returned)" >> "$af"
        # No push: recovery is not actionable. Logged only. Keep the pacing
        # markers: idle-at-prompt scans occur BETWEEN retry attempts during a
        # still-live outage (this branch cannot tell a real recovery from
        # one), and clearing them here would defeat the dedupe on the next
        # oscillation. Stale markers only delay a brand-new outage's first
        # push/nudge by their window, which is acceptable. The orchestrator
        # wake is sent from the confirmed-recovery check above, not here.
      elif [ "$busy" = 0 ] && { [ "$prev" = "stalled-api" ] || [ "$prev" = "give-up" ]; }; then
        # busy = 0: with STUCK_WATCHDOG_DISABLED=1 the busy blip after a retry
        # lands here instead of the B path; it is not a recovery, and clearing
        # the episode marker on it made give-up unreachable.
        echo "$(iso "$nowts") [$name] RECOVERED after $retries retries" >> "$af"
        # No push: recovery is not actionable. Logged only. A genuine recovery
        # (idle prompt, no error in the tail) ends the api-stall episode; a
        # false positive here (the sub-second gap between a retry submit and
        # the spinner) is rare at the scan cadence and only resets the count once.
        rm -f "$health_dir/$name.api-episode" "$health_dir/$name.api-giveup-sent" 2>/dev/null || true
      elif [ "$prev" = "stuck" ] || [ "$prev" = "stuck-giveup" ] || [ "$prev" = "stuck-giveup-esc" ]; then
        echo "$(iso "$nowts") [$name] RECOVERED-STUCK (back at prompt)" >> "$af"
        _wedge_page_clear "$name"
        # No push: recovery is not actionable. Logged only.
      fi
      # Native usage wait: a listed role back at its prompt with an episode open
      # may have had its turn stopped by the limit (a refused prompt put back in
      # the box, no dialog and no banner). Once the limit has been clear for
      # NATIVE_USAGE_FALLBACK_SEC it is released; until then nothing is typed. With
      # no limit on record there is nothing to act on, and a role idle off the
      # banner after a release has left the wait, unless the limit stands: then that
      # release came too early and the decision opens the next episode. A busy pane
      # reaches here only with STUCK_WATCHDOG_DISABLED=1; its progress closes the
      # episode as path B does.
      if [ "$u_listed" = 1 ] && _native_open "$name"; then
        if [ "$busy" = 1 ]; then
          [ "$alive" = 1 ] && _native_end "$name" "$nowts" "the pane progresses again"
        elif [ "$nt_walled" -eq 0 ]; then
          _native_end "$name" "$nowts" "idle at the prompt; nothing left to do"
        elif [ "$nt_rel1" -gt 0 ] && ! role_wall_state "$wid" "$nowts" >/dev/null; then
          _native_end "$name" "$nowts" "idle at the prompt, off the banner"
        else
          _native_decide "$name" "$wid" "$nowts" idle
          if [ "$nd_act" = release ]; then _native_release "$name" "$wid" "$visible" "$nowts" "$nd_n" "$nd_why"
          else _native_hold_log "$name" "$nowts" "usage-wait native, not typed: idle at the prompt and $nd_why"; fi
        fi
      fi
      # genuinely active/idle: reset both api-stall and stuck bookkeeping.
      persist "$hf" "active" 0 0 "$nowts" "$fp" "$nowts" "" 0 0
    done
}

# Start-time canary: confirm the watchdog can actually READ a live role
# pane and recognise Claude Code chrome right now, so a tmux-access break or a CC
# UI-format change is caught at start instead of by silently mis-classifying every
# pane as healthy-idle for hours (the failure class behind the compaction probe
# going blind on the 2.1.170 upgrade). Best-effort, one shot, never blocks start.
canary() {
  # (An empty pattern_regex never reaches here: startup exits 2 on it.)
  tmux has-session -t "$TEAM_SESSION" 2>/dev/null || { echo "api-watchdog canary: no session yet; deferred"; return; }
  # At a cold start the watchdog races the first Claude Code TUI render: the
  # session/window exists but its pane captures empty for a few seconds. A
  # one-shot read here used to declare "recovery blind" on that race even
  # though every later scan read panes fine. Retry briefly before concluding.
  local wid txt attempt
  for attempt in 1 2 3 4 5 6; do
    wid="$(tmux list-windows -t "$TEAM_SESSION" -F '#{window_id}' 2>/dev/null | head -1)"
    if [ -n "$wid" ]; then
      txt="$(tmux capture-pane -t "$wid" -p 2>/dev/null)"
      [ -n "$txt" ] && break
    fi
    # Lock fd closed in the sleep: see the main loop below.
    [ "$attempt" = 6 ] || { sleep 10 200>&- & wait "$!"; }
  done
  if [ -z "${wid:-}" ]; then echo "api-watchdog canary: no windows yet; deferred"; return; fi
  if [ -z "${txt:-}" ]; then
    echo "api-watchdog CANARY-FAIL: empty pane capture after $attempt attempts; cannot read role panes (recovery blind)"
    notify "🔴 [api-watchdog/${TEAM_RUN_ID:-legacy}] CANARY: cannot read role panes (tmux capture empty); recovery blind"
    return
  fi
  # Every live Claude Code pane shows the input prompt glyph or the busy
  # 'esc to interrupt' marker or the permission-mode footer. None of them = the
  # chrome the detectors parse has changed.
  if grep -qE '❯|esc to interrupt|bypass permissions' <<<"$txt"; then
    echo "api-watchdog canary: pane readable, Claude Code chrome recognised (ok)"
  else
    echo "api-watchdog CANARY-WARN: pane readable but no recognised Claude Code chrome (UI format may have changed)"
    notify "🟠 [api-watchdog/${TEAM_RUN_ID:-legacy}] CANARY: role pane shows no recognised Claude Code chrome; busy/stall detection may be blind"
  fi
}

echo "api-watchdog: starting team=$TEAM_SESSION run=${TEAM_RUN_ID:-legacy} interval=${interval}s max-retries=$max_retries stuck=$([ "$stuck_disabled" = 1 ] && echo off || echo "${stuck_threshold}s/${stuck_max_nudges}nudges") await=$([ "$await_disabled" = 1 ] && echo off || echo "${await_operator_sec}s") ntfy=$([ -n "${NTFY_URL:-}" ] && echo set || echo unset)"
# (The topic URL is a secret: the log says only whether it is set.)
if [ "$once" = 1 ]; then
  scan_once; exit 0
fi
canary
# The loop's sleep runs in the background with the lock fd 200 closed, and the loop
# waits on it. A foreground sleep held off the TERM trap until it ended (bash runs a
# trap only between commands), and it inherited fd 200: after a kill the orphaned
# sleep kept the flock for up to $interval, so a relaunch in that window exited
# "already running". The trap also ends the sleep, so nothing outlives the daemon.
_sleep_pid=""
trap 'echo "api-watchdog: stopping"; [ -n "$_sleep_pid" ] && kill "$_sleep_pid" 2>/dev/null; exit 0' TERM INT
while true; do
  scan_once
  # Reload if this daemon's own source changed on disk (debounced + bash -n gated).
  self_reload_check "$0" ${_SR_ORIG_ARGS[@]+"${_SR_ORIG_ARGS[@]}"}
  sleep "$interval" 200>&- & _sleep_pid=$!
  # Cleared once it returns, so a TERM that arrives during the next scan never
  # signals a finished (and possibly reused) pid.
  wait "$_sleep_pid" 2>/dev/null; _sleep_pid=""
done
