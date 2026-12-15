#!/usr/bin/env bash
# observer.sh: a periodic AI advisor on team right-sizing and host load.
#
# Unlike the api-watchdog and tmux-watchdog (mechanical: they recover stalls and
# crashes), the observer REASONS about efficiency. On a slow cadence it gathers
# host load, per-role idle/health, the unit pipeline, and bus throughput, asks a
# model for a grow/shrink/server recommendation, writes it where the operator
# and orchestrator can read it, and nudges the orchestrator when the advice
# changes. It RECOMMENDS, never acts: scaling stays the orchestrator's call.
#
# Env:
#   OBSERVER_DISABLED=1     do not run
#   OBSERVER_INTERVAL=900   seconds between observations (default 15 min)
#   OBSERVER_MODEL=sonnet   model for the recommendation (sonnet|haiku|opus|id)
#                           an auditor pass benefits from the strongest model at a low cadence
#   OBSERVER_AUDIT_DAEMONS  space list of daemon names the audit expects alive; each is
#                           checked through this run's $TEAM_DIR/<name>.pid and the
#                           identity test in bin/lib/pid-identity.sh
#   OBSERVER_AUDIT_CRON_RE  ERE selecting the crontab lines the audit expects
#   TEAM_WORKTREES          space list of extra working trees for the git-state audit
#   OBSERVER_IDLE_SEC=1800  a role idle longer than this is shrink-eligible
#   OBSERVER_CALL_TIMEOUT=120  max seconds for one model call
#   OBSERVER_GH_DISABLED=1  do NOT fetch/fold in GitHub ground truth (default on)
#   OBSERVER_RENUDGE_SEC=14400  a verdict already nudged within this window stays
#                           silent even if another verdict came between (anti-flap;
#                           see bin/lib/observer-nudge.sh for the measured case)
#   OBSERVER_FORCE_CALL_EVERY=8  while the decision inputs are unchanged the model call
#                           is skipped, but at least one call is made every N cycles
#                           (1 = call every cycle)
#   OBSERVER_FAIL_ALERT_AFTER=3  after N consecutive failed model calls, one bus
#                           message to the orchestrator
#   OBSERVER_BUS_SEND       bus command (default bin/bus-send.py), called as
#                           <cmd> --name observer --to orchestrator --text <text>
#   OBSERVER_BUS_TIMEOUT=15 seconds allowed for that command
#   OBSERVER_ESCALATE_SINK  tests: append the bus message to this file instead
#
# GitHub ground truth: each cycle the observer runs bin/observer-github-groundtruth.sh
# (self-gated to at most every OBSERVER_GH_MIN_INTERVAL secs), then folds the
# resulting file into the model context and adds a prompt rule forbidding
# unlabelled external-state claims. The fetcher is generic (repo list from CONFIG);
# with no config file it is a no-op, so this stays inert out of the box.
#
# Started once per run by bin/lib/team-spawn.sh (idempotent via a pidfile),
# same shape as the watchdogs.
set -uo pipefail
# Original invocation args, captured before any parsing, so self-reload can re-exec
# this daemon with the same flags (bin/lib/self-reload.sh).
_SR_ORIG_ARGS=("$@")

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck disable=SC1091
. "$repo/bin/team-env.sh"
# shellcheck source=bin/lib/observer-nudge.sh
. "$repo/bin/lib/observer-nudge.sh"
# shellcheck source=bin/lib/host-verdict.sh
. "$repo/bin/lib/host-verdict.sh"
# shellcheck source=bin/lib/pid-identity.sh
. "$repo/bin/lib/pid-identity.sh"
# shellcheck source=bin/lib/failopen-skips.sh
. "$repo/bin/lib/failopen-skips.sh"
# Self-reload: re-exec when this file or a lib it sources changes on disk, so a synced
# fix takes effect without a restart. 2026-09-02: this daemon kept running 24 August
# code for nine hours after the fix landed, because only api-watchdog reloaded itself.
# shellcheck source=bin/lib/self-reload.sh
. "$repo/bin/lib/self-reload.sh"
self_reload_init "$0" "$repo/bin/team-env.sh" "$repo/bin/lib/tmux-submit.sh" "$repo/bin/lib/tmux-input.sh" "$repo/bin/lib/observer-nudge.sh" "$repo/bin/lib/self-reload.sh" \
  "$repo/bin/lib/host-verdict.sh" "$repo/bin/lib/pid-identity.sh" "$repo/bin/lib/failopen-skips.sh"

interval="${OBSERVER_INTERVAL:-900}"
model="${OBSERVER_MODEL:-sonnet}"
idle_sec="${OBSERVER_IDLE_SEC:-1800}"
call_timeout="${OBSERVER_CALL_TIMEOUT:-120}"
force_every="${OBSERVER_FORCE_CALL_EVERY:-8}"
fail_alert_after="${OBSERVER_FAIL_ALERT_AFTER:-3}"
bus_send_cmd="${OBSERVER_BUS_SEND:-$repo/bin/bus-send.py}"
bus_timeout="${OBSERVER_BUS_TIMEOUT:-15}"
obs_dir="$TEAM_DIR/observer"
mkdir -p "$obs_dir"
inputs_state="$obs_dir/.inputs-state"     # "<hash of the last answered inputs> <cycles skipped since>"
fail_streak_f="$obs_dir/.model-fail-streak"
model_err="$obs_dir/.model-call.err"

# GitHub ground-truth file the fetcher writes and we fold into the model context.
# Keep in sync with the fetcher's default (OBSERVER_GH_GROUNDTRUTH).
gh_groundtruth="${OBSERVER_GH_GROUNDTRUTH:-$obs_dir/github-ground-truth.txt}"
export OBSERVER_GH_GROUNDTRUTH="$gh_groundtruth"

iso() { date -u '+%Y-%m-%dT%H:%M:%SZ'; }

# Refresh the GitHub ground-truth file (best-effort, self-gated by the fetcher's
# own min-interval). Never fatal: on any failure the fetcher keeps the last good
# file with its stale fetched_at, which is the visible signal we surface to the
# model below. Skipped entirely if OBSERVER_GH_DISABLED=1.
refresh_gh_groundtruth() {
  [ "${OBSERVER_GH_DISABLED:-0}" = "1" ] && return 0
  [ -x "$repo/bin/observer-github-groundtruth.sh" ] || return 0
  timeout "$(( call_timeout * 2 ))" "$repo/bin/observer-github-groundtruth.sh" >/dev/null 2>&1 || true
}

# Emit the GITHUB GROUND TRUTH block for the observation, with a computed age so
# the model can judge staleness. If the file is missing or its fetched_at is old,
# say so explicitly — an old/absent timestamp means the last fetch failed.
gh_groundtruth_block() {
  [ "${OBSERVER_GH_DISABLED:-0}" = "1" ] && { echo "  (GitHub ground truth disabled)"; return 0; }
  if [ ! -f "$gh_groundtruth" ]; then
    echo "  (no github-ground-truth file yet — fetcher has not produced one; treat ALL external PR/issue state as UNVERIFIED)"
    return 0
  fi
  local fa fa_epoch now age_min age_note
  fa="$(grep -m1 '^fetched_at:' "$gh_groundtruth" 2>/dev/null | sed 's/^fetched_at:[[:space:]]*//')"
  fa_epoch="$(date -u -d "${fa:-}" +%s 2>/dev/null || echo 0)"
  now="$(date -u +%s)"
  if [ "$fa_epoch" -gt 0 ]; then
    age_min=$(( (now - fa_epoch) / 60 ))
    if [ "$age_min" -ge 30 ]; then
      age_note="AGE ${age_min}m — STALE: the last fetch likely FAILED; do not trust these rows as current, treat as UNVERIFIED"
    else
      age_note="AGE ${age_min}m — fresh"
    fi
  else
    age_note="AGE unknown — treat as UNVERIFIED"
  fi
  echo "  [$age_note]"
  sed 's/^/  /' "$gh_groundtruth"
}

# Convert team-status IDLE tokens (3s, 12m, 1h; fmt_age in bin/team-status.sh emits no
# other unit) to seconds.
idle_to_sec() {
  case "$1" in
    *s) echo "${1%s}" ;;
    *m) echo $(( ${1%m} * 60 )) ;;
    *h) echo $(( ${1%h} * 3600 )) ;;
    *) echo 0 ;;
  esac
}

# Deliver a one-line advisory to the orchestrator. The observer has NO /is bus
# identity (it never registers a listener), and send.py has no --from flag, so
# the old `send.py --from observer` call errored out every time and was swallowed
# by `|| true` (observed: zero observer messages were ever delivered in an 8MB bus
# log). Use the same tmux pane nudge the api/compaction watchdogs use -- it needs
# no bus identity and is the proven path to the orchestrator. Best-effort.
post_orch() {
  local text="$1" win target
  [ -n "${TEAM_SESSION:-}" ] || return 0
  command -v tmux >/dev/null 2>&1 || return 0
  # Target the window named 'orchestrator' (fall back to window 0).
  win="$(tmux -L "$TEAM_TMUX" list-windows -t "$TEAM_SESSION" -F '#{window_index} #{window_name}' 2>/dev/null | awk '$2=="orchestrator"{print $1; exit}')"
  [ -n "$win" ] || win=0
  target="$TEAM_SESSION:$win"
  # Verified submit (team-env's tmux_submit): a single Enter left long observer
  # messages collapsed into an unsubmitted [Pasted text] block under load. No C-u
  # first: a box holding someone's draft is refused (logged), never wiped.
  tmux_submit "$target" "$text" || true
}

gather_metrics() {
  # Host
  read -r l1 l5 l15 _ < /proc/loadavg
  local ncpu mem claude_n claude_rss
  ncpu="$(nproc)"
  mem="$(free -m | awk '/^Mem:/{printf "%d/%d MiB (%d%%)", $3, $2, ($3/$2)*100}')"
  # pgrep -c prints 0 and exits 1 on no match, so `|| echo 0` printed a second 0.
  claude_n="$(pgrep -xc claude 2>/dev/null)" || :
  claude_n="${claude_n:-0}"
  claude_rss="$(ps -eo rss,comm 2>/dev/null | awk '$2=="claude"{s+=$1} END{printf "%.1f", s/1024/1024}')"

  # Roster (role, idle, health) via team-status
  local status roster idle_roles=0
  status="$(TEAM_RUN_ID="${TEAM_RUN_ID:-}" "$repo/bin/team-status.sh" 2>/dev/null)"
  roster="$(printf '%s\n' "$status" | awk '$3=="yes"||$3=="no"{print $1"\t"$5"\t"$6}')"
  while IFS=$'\t' read -r role idle health; do
    [ -z "$role" ] && continue
    [ "$(idle_to_sec "$idle")" -ge "$idle_sec" ] && idle_roles=$((idle_roles+1))
  done <<< "$roster"

  # Pipeline from the unit ledger. Parse each status line's FIRST token against
  # the known unit-status enum; count anything else as 'unparseable' instead of
  # mis-counting it as a unit (observed: narrative 'status:' journal lines were
  # inflating fake unit counts -- 8 stale snapshots of one workstream read as 8
  # units -- and triggered a 6h phantom-stall alarm). blocked-on:* collapses to
  # 'blocked-on'.
  local pipe goal
  if [ -f "$TEAM_DIR/state.md" ]; then
    pipe="$(grep -E '^status:' "$TEAM_DIR/state.md" 2>/dev/null \
      | sed -E 's/^status:[[:space:]]*//' \
      | awk '{
          tok=$1
          if (tok ~ /^blocked-on:/) tok="blocked-on"
          if (tok=="todo"||tok=="assigned"||tok=="acked"||tok=="in-progress"||tok=="paused"||tok=="blocked-on"||tok=="review"||tok=="integrating"||tok=="done"||tok=="deferred")
            c[tok]++
          else
            unp++
        }
        END{
          for (k in c) printf "%s=%s ", k, c[k]
          if (unp>0) printf "unparseable=%s", unp
        }')"
    goal="$(grep -A3 -iE '^#* *goal' "$TEAM_DIR/state.md" 2>/dev/null | tail -n +2 | grep -m1 -vE '^[[:space:]]*$' | sed 's/^[[:space:]]*//' | head -c 200)"
  fi

  # Bus throughput over the last interval (rough liveness): records of the host-wide bus
  # log whose "ts" (UTC ISO-8601) falls within the last $interval seconds. The former
  # `tail -n 400 | wc -l` was 400 on every pass once the log held 400 lines. Only the last
  # 5000 records are read, so a count of 5000 means "at least".
  local buslog msgs="?" since
  buslog="$HOME/.claude/data/inter-session/messages.log"
  if [ -f "$buslog" ]; then
    since="$(date -u -d "@$(( $(date +%s) - interval ))" '+%Y-%m-%dT%H:%M:%S')"
    msgs="$(tail -n 5000 "$buslog" 2>/dev/null | awk -v s="$since" '
      match($0, /"ts": *"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]/) {
        if (substr($0, RSTART + RLENGTH - 19, 19) >= s) n++
      }
      END { print n + 0 }')"
  fi

  # Per-role model. Ground truth: the launch records under $TEAM_DIR/models/
  # (written by team-spawn.sh at spawn time). Fallback for runs started before
  # that existed: parse the live claude process args. Lets the observer spot
  # over/under-provisioned roles.
  local role_models="" disp="" f
  if [ -d "$TEAM_DIR/models" ]; then
    role_models="$(for f in "$TEAM_DIR/models"/*; do
      [ -f "$f" ] && printf '  %s: %s\n' "$(basename "$f")" "$(head -1 "$f")"
    done 2>/dev/null)"
  fi
  if [ -z "$role_models" ]; then
    role_models="$(ps -eo args 2>/dev/null \
      | grep -oE -- '--model [A-Za-z0-9._-]+ You are "[a-z0-9-]+"' \
      | sed -E 's/.*--model ([A-Za-z0-9._-]+) You are "([a-z0-9-]+)".*/  \2: \1/' \
      | sort -u)"
  fi
  # Dispositions: recommendations the orchestrator has ALREADY decided
  # ($TEAM_DIR/observer/dispositions.md; it appends one line per decided rec).
  # Surfacing them stops the observer re-raising a DECLINED rec every cycle — incl.
  # an operator model-pin, which is just a DECLINED model-change. Strip comment/
  # blank lines; cap to the recent tail so the prompt stays bounded.
  if [ -f "$TEAM_DIR/observer/dispositions.md" ]; then
    disp="$(grep -vE '^[[:space:]]*(#|$)' "$TEAM_DIR/observer/dispositions.md" 2>/dev/null | tail -n 40 | sed 's/^/  /')"
  fi

  cat <<EOF
HOST: load ${l1}/${l5}/${l15} on ${ncpu} vCPU; mem ${mem}; claude procs ${claude_n} (~${claude_rss} GiB RSS)
$(host_verdict /proc "$ncpu")
ROSTER (role, idle, health):
$(printf '%s\n' "$roster" | sed 's/^/  /')
ROLE MODELS (role: model):
${role_models:-  (none discoverable)}
DISPOSITIONS (already decided by the orchestrator; do NOT re-raise a DECLINED rec unless its cited facts changed):
${disp:-  (none)}
SHRINK-ELIGIBLE (idle >= ${idle_sec}s): ${idle_roles}
PIPELINE (unit status counts): ${pipe:-none}
GOAL: ${goal:-unknown}
BUS: ${msgs} messages logged in the last ${interval}s (host-wide bus log, all teams)
GITHUB GROUND TRUTH (authoritative external PR/merge state; the ONLY sanctioned source for such claims):
$(gh_groundtruth_block)
EOF
}


# gather_audit_evidence: primary-source facts for the AUDIT section (2026-09-07). The
# metrics block summarises; this reads the crontab, the run dir, the pings log, the
# ledgers and git, so the model audits evidence instead of restating a summary. Generic: cron,
# daemon and worktree lists come from env (OBSERVER_AUDIT_CRON_RE, OBSERVER_AUDIT_DAEMONS,
# TEAM_WORKTREES).
gather_audit_evidence() {
  local td="${TEAM_DIR:-}" now_s; now_s="$(date +%s)"
  echo "CRONTAB (filtered for expected jobs):"
  crontab -l 2>/dev/null | grep -E "${OBSERVER_AUDIT_CRON_RE:-(dreamer|night-janitor|capability-probe|backup|digest|ensure|tests-run|notify-operator)}" | sed 's/^/  /' || echo "  (none found)"
  # Each daemon through THIS run's pidfile and the identity test team-spawn and cleanup use
  # (bin/lib/pid-identity.sh: the script in program position AND this run's TEAM_RUN_ID or
  # TEAM_DIR in its environment). `pgrep -f bin/<name>` also matched other clones' and
  # other runs' daemons, and "observer" always matched this process.
  echo "DAEMON LIVENESS (this run's pidfiles):"
  local d
  local -a globs
  for d in ${OBSERVER_AUDIT_DAEMONS:-observer api-watchdog tmux-watchdog compaction-watchdog permission-mode-watchdog host-ram-watchdog disk-tmp-watchdog chrome-supervisor}; do
    if [ ! -f "$td/$d.pid" ]; then echo "  $d: NOT RUNNING (no $d.pid)"; continue; fi
    mapfile -t globs < <(proc_run_daemon_globs "$d")
    if proc_pidfile_verdict "$td/$d.pid" "${globs[@]}"; then echo "  $d: alive pid=$PM_PID"
    else echo "  $d: NOT RUNNING (pid ${PM_PID:-?}: $PM_WHY)"; fi
  done
  echo "OPERATOR PHONE (last 10 lines of the pings log):"
  local pf; pf="$(ls "$td"/reports/operator-pings.log "$td"/reports/*-pings.log 2>/dev/null | head -1)"
  [ -n "$pf" ] && tail -10 "$pf" | sed 's/^/  /' || echo "  (no pings log)"
  echo "LEDGER/DECISIONS FRESHNESS:"
  local f mt age_h
  # The live decision files, named as bin/dreamer.sh finds them (DECISIONS*.md); the
  # dreamer's <name>-archive.md files are history, not ledgers.
  for f in "$td"/DECISIONS*.md "$td/state.md"; do
    [ -f "$f" ] || continue
    case "$f" in *-archive.md) continue ;; esac
    mt="$(stat -c '%Y' "$f" 2>/dev/null || echo 0)"; age_h=$(( (now_s - mt) / 3600 ))
    echo "  $(basename "$f"): modified $(date -u -d "@$mt" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null) (${age_h}h ago)"
  done
  echo "GIT STATE PER WORKING TREE:"
  local wt br dirty unpushed
  for wt in "$repo" ${TEAM_WORKTREES:-}; do
    [ -d "$wt/.git" ] || [ -f "$wt/.git" ] || continue
    br="$(git -C "$wt" branch --show-current 2>/dev/null)"
    dirty="$(git -C "$wt" status --porcelain 2>/dev/null | wc -l)"
    unpushed="$(git -C "$wt" log --oneline '@{upstream}..HEAD' 2>/dev/null | wc -l)"
    echo "  $(basename "$wt") ($br): dirty=$dirty unpushed=$unpushed"
  done
  echo "STALE MARKERS/ALARMS (>24h):"
  find "$td/health" "$td" -maxdepth 1 \( -name '*.marker' -o -name '*.alarm' -o -name '*-blind*.md' \) -mtime +1 2>/dev/null | sed 's/^/  /' | grep . || echo "  (none over 24h)"
  echo "UNIT TABLE (state.md open units):"
  # -m1 -A 19 = the first 20 lines from the table header, without a head(1) that can SIGPIPE grep under
  # pipefail. A state.md without the table is reported as such, not as a missing file.
  local ut=""
  if [ -f "$td/state.md" ]; then
    ut="$(grep -m1 -A 19 '^| Unit ' "$td/state.md" 2>/dev/null)"
    if [ -n "$ut" ]; then sed 's/^/  /' <<<"$ut"; else echo "  (state.md has no '| Unit ' table)"; fi
  else echo "  (no state.md)"; fi
  echo "CAPABILITY PROBE (last result, bin/capability-probe.sh):"
  if [ -f "$td/health/capability-probe.json" ]; then sed 's/^/  /' "$td/health/capability-probe.json" | cut -c1-400; else echo "  (never run)"; fi
  echo "THINKING-MODEL CALLS LOG:"
  local fcl="$td/reports/fable-calls.log" cls
  if [ -f "$fcl" ]; then
    echo "  total lines: $(wc -l < "$fcl")"
    for cls in CLASS-1 CLASS-2 CLASS-3 CLASS-4 SKIPPED; do echo "  $cls: $(grep -c "$cls" "$fcl" 2>/dev/null || :)"; done
    echo "  last 5:"; tail -5 "$fcl" | sed 's/^/    /'
  else echo "  (no fable-calls.log)"; fi
  echo "GATE CHECKS SKIPPED (fail open) IN THE LAST 24 H (bin/lib/failopen-skips.sh):"
  local fo; fo="$(failopen_skips "$td" 24)"
  if [ -n "$fo" ]; then printf '%s\n' "$fo"; else echo "  (none)"; fi
}

build_prompt() {
  local metrics="$1" audit_evidence="${2:-}"
  cat <<EOF
You are the read-only efficiency observer for a long-running team of Claude Code
agents (an orchestrator plus worker roles, each a separate process ~300-500 MiB).
The work is API-bound: CPU is usually near-idle; the real costs are RAM per live
role and the agents' API usage. You RECOMMEND only; you never act.

Each role also runs on a MODEL (haiku < sonnet < opus < fable, increasing
capability and cost; fable costs ~2x opus per token) and a thinking-EFFORT.
The standing rule: CORE roles whose mistakes are expensive -- orchestrator,
implementors (impl-*), testers (tester*), reviewers, releaser, infra -- stay on
a high model + high effort; NEVER suggest downgrading them below opus. Fable is
reserved for judgment-dense roles (orchestration, adversarial verification,
architecture); a fable role doing mechanical, bulk-read, or relay work is the
single most expensive misallocation here -- flag it for a downgrade to opus or
sonnet. AUXILIARY roles doing ancillary, low-stakes, mechanical or read-only
work (e.g. a scraper, reader, poller, doc-fetcher, simple display) do NOT need
opus: if one is over-provisioned, suggest sonnet or haiku + lower effort; if an
auxiliary role is failing/retrying on too small a model, suggest bumping it up.
The actuation point is model_for() in bin/lib/team-spawn.sh (tiered policy;
per-role override TEAM_MODEL_<ROLE>, tier overrides TEAM_MODEL_TOP /
TEAM_MODEL_DEFAULT), applied by retiring + respawning the role; the
orchestrator decides.

Some recommendations have ALREADY been decided by the orchestrator — see
DISPOSITIONS in the observation (date | ACCEPTED|DECLINED | rec | why). Do NOT
re-raise a DECLINED recommendation UNLESS the specific facts it cited have changed,
and if you do re-raise it, state what changed. This includes operator model-pins: a
DECLINED model change is a pin — never re-suggest it. Treat ACCEPTED dispositions as
done. Re-raising a settled disposition just burns the orchestrator's turn.

Current observation:
${metrics}

GROUND-TRUTH RULE (BINDING): Never assert external PR/issue/GitHub state (a PR is
open/merged/blocked/approved, a review is pending, a merge landed, etc.) that is
not present in the GITHUB GROUND TRUTH block above. That block is the only
sanctioned source for such claims. If you must infer external state that is not in
it — or if the block is missing, disabled, or its AGE marks it STALE — you MUST
label that statement "UNVERIFIED". Do not restate PR claims from the bus log,
dispositions, or the pipeline counts as fact; those are historical and were the
source of repeated DAY-OLD "blocked PR" claims. When the ground truth and an older
note disagree, the ground truth wins.

In <= 17 lines, give a concrete recommendation:
1) First line EXACTLY: "VERDICT: team=<hold|retire|add> models=<keep|up|down> host=<ok|grow|shrink> flags=<none|issue>"
   Use these exact tokens. Set a field to a non-default value ONLY when you recommend
   that change THIS pass; keep the line identical across passes when nothing material
   changed (the default is "team=hold models=keep host=ok flags=none"). This line is
   parsed to decide whether the orchestrator is interrupted, so a condition that was
   already reported and has not changed must NOT flip a field back and forth.
2) Second line EXACTLY: "HEADLINE: <one terse sentence: grow/shrink/hold + host sizing>"
3) TEAM: which roles (if any) to retire now (idle and no in-flight unit) and why;
   whether to add a role (a backlog with no owner). If none, say "hold".
4) HOST: is the instance over/under-sized for this load? Start from the HOST VERDICT line
   (15-minute load per core against its stated thresholds, never the 1-minute figure) and
   state swap use and its top holders from it. (API-bound, so idle CPU is expected; also
   judge RAM headroom and peak role count.)
5) MODELS: for each NON-CORE role only, suggest model/effort up or down with a
   one-line reason; mark core roles "keep high". Do NOT suggest anything carrying a
   DECLINED disposition (incl. model-pins). If every role is core, settled by a
   disposition, or already right-sized, say "no change".
6) FLAGS: anything off (a role wedged, pipeline stalled, runaway memory). Else none.
Be specific and brief. Do not suggest acting yourself; the orchestrator decides.

--- AUDIT MANDATE (binding) ---
After the recommendation block, emit an AUDIT section answering items (a)-(j) with
evidence from the AUDIT EVIDENCE section of this prompt. "Evidence" means a specific
log line, timestamp, file state or value, not a restatement of the metrics summary.
Each item gets one line minimum. "No issues" is valid only with the evidence that
proves it. Format: "AUDIT-x: PASS|FAIL|UNKNOWN - <evidence>"
(a) CRONTAB JOBS: every expected job present and run when due (cross-check timestamps).
(b) WATCHES/DAEMONS: every expected daemon alive with a fresh heartbeat; name anything
    dead or stale with its exit reason if visible.
(c) OPERATOR PHONE: what reached the phone since the last pass, and whether each push
    was a genuine page or action under docs/OPERATOR-PAGING.md.
(d) LEDGER FRESHNESS: are the decisions file and state.md fresher than the newest event
    they should record? Anything parked on the operator that the product owner or the
    team could decide?
(e) GIT STATE: unpushed commits and dirty files in every working tree.
(f) STALE MARKERS: any alarm or marker older than a day that nobody cleared.
(g) ANOMALY RECONSTRUCTION: for any anomaly flagged above, the reconstruction from the
    evidence that proves the CAUSE, not the symptom. "Clean" if none.
(h) UNIT TABLE: for each row of the state.md unit table, done, in progress or overdue
    (past its due date and not done); count the thinking-model calls per class since
    the previous pass; flag any unit overdue by more than a day.
(i) CAPABILITY PROBE: the last probe result must be under 24 h old with zero FAIL;
    name every failed probe (a permission or dependency the team lost) and whether a
    permission change preceded it.
(j) GATE SKIPS: every gate check that let a call through unchecked (fail open) in the
    last 24 h, with its log, count and last reason. Any skip is FAIL: a check that cannot
    run is a defect to fix, not a pass.

AUDIT EVIDENCE (gathered from primary sources by the observer daemon):
${audit_evidence:-  (no audit evidence collected)}
EOF
}

# _decision_inputs: stdin = model + prompt -> the part a recommendation rests on, for the
# skip-unchanged hash. Left out: the HOST line (load, memory, claude RSS), the BUS volume,
# the roster's idle ages, the ground-truth fetch time and age figures, and "(Nh ago)"
# ledger ages; they change every cycle without changing the facts. Kept: the HOST VERDICT
# state word (ok/busy/overloaded), roster roles and health, SHRINK-ELIGIBLE (an idle role
# crossing the threshold changes it), the pipeline, daemon pids, ledger mtimes, git state.
_decision_inputs() {
  awk '
    /^HOST: / || /^BUS: / { next }
    /^HOST VERDICT: / { split($0, a, ": "); print "HOST VERDICT: " a[2]; next }
    /^ROSTER / { roster = 1; print; next }
    /^ROLE MODELS / { roster = 0 }
    roster { n = split($0, f, "\t"); print f[1] "\t" f[n]; next }
    /^  fetched_at:/ { next }
    { gsub(/AGE [0-9]+m/, "AGE"); gsub(/ \([0-9]+h ago\)/, ""); print }
  '
}

# _obs_bus_send <text>: one message to the orchestrator over the bus, bounded by a timeout,
# stdin from /dev/null, no retry; the outcome goes to the observer log, a failure is not fatal.
_obs_bus_send() {
  local err rc=0
  if [ -n "${OBSERVER_ESCALATE_SINK:-}" ]; then
    printf '%s %s\n' "$(iso)" "$1" >> "$OBSERVER_ESCALATE_SINK"
    echo "$(iso) observer: bus message written to OBSERVER_ESCALATE_SINK"; return 0
  fi
  err="$(BUS_SEND_RETRY_S=0 timeout "$bus_timeout" "$bus_send_cmd" --name observer --to orchestrator \
           --text "$1" </dev/null 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then echo "$(iso) observer: told the orchestrator on the bus"
  else echo "$(iso) observer: bus message to the orchestrator failed (rc=$rc${err:+: ${err##*$'\n'}})"; fi
  return 0
}

# model_call_failed <metrics> <raw output> <reason>: a failed call is reported as a failure.
# It used to yield the signature ?|?|?|?, for which observer_nudge_should never nudges, and
# its text was printed under "## Recommendation" as if it were advice. Now latest.md and
# history.md say "model call failed" with the reason, and the failure streak is counted:
# at exactly OBSERVER_FAIL_ALERT_AFTER consecutive failures ONE bus message goes to the
# orchestrator. A failed call does not record the inputs hash, so the next cycle calls again.
model_call_failed() {
  local metrics="$1" out="$2" reason="$3" n=0
  {
    echo "# Observer recommendation"
    echo "_$(iso) - model ${model}, every ${interval}s_"
    echo
    echo '## Metrics'
    echo '```'
    printf '%s\n' "$metrics"
    echo '```'
    echo
    echo '## MODEL CALL FAILED: no recommendation this pass'
    echo
    echo "Reason: $reason"
    echo
    echo "The metrics above are valid; the model call failed. The text below is not advice."
    echo
    echo '### Raw model output'
    echo '```'
    printf '%s\n' "${out:-(none)}"
    echo '```'
  } > "$obs_dir/latest.md"
  { echo "=== $(iso) ==="; echo "MODEL CALL FAILED: $reason"; echo; } >> "$obs_dir/history.md"
  [ -f "$fail_streak_f" ] && read -r n < "$fail_streak_f"
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  printf '%s\n' "$n" > "$fail_streak_f"
  echo "$(iso) observer: MODEL CALL FAILED ($n in a row): $reason"
  if [ "$n" -eq "$fail_alert_after" ]; then
    _obs_bus_send "status: observer: the model call has failed $n passes in a row, so there is no recommendation. Last reason: $reason. Metrics: $obs_dir/latest.md"
  fi
}

observe_once() {
  local metrics prompt out headline verdict_sig inputs_hash prev_hash="" skipped=0 rc=0 err="" reason=""
  refresh_gh_groundtruth
  metrics="$(gather_metrics)"
  audit_ev="$(gather_audit_evidence 2>/dev/null)" || true
  prompt="$(build_prompt "$metrics" "$audit_ev")"

  # Skip the model call while the decision inputs are what the last ANSWERED call saw: a
  # call every cycle (96 a day) re-asked the same question overnight with the team idle,
  # and duplicate verdicts were filtered only after paying for them. At least one call is
  # made every OBSERVER_FORCE_CALL_EVERY cycles, so drift the hash leaves out is still seen.
  inputs_hash="$(printf '%s\n%s\n' "$model" "$prompt" | _decision_inputs | sha256sum)"
  inputs_hash="${inputs_hash%% *}"
  [ -f "$inputs_state" ] && read -r prev_hash skipped < "$inputs_state"
  case "$skipped" in ''|*[!0-9]*) skipped=0 ;; esac
  if [ -n "$prev_hash" ] && [ "$inputs_hash" = "$prev_hash" ] && [ $((skipped + 1)) -lt "$force_every" ]; then
    printf '%s %s\n' "$inputs_hash" "$((skipped + 1))" > "$inputs_state"
    echo "$(iso) observer: decision inputs unchanged; model call skipped ($((skipped + 1)) of $((force_every - 1)) before a forced call)"
    return 0
  fi

  # The prompt goes on stdin: as one argv string it can hit the 128 KiB per-argument cap (E2BIG,
  # rc=126). A here-string, not a pipe, so pipefail cannot turn a SIGPIPE into the call's rc.
  # stderr is kept: it is the only record of WHY a call failed (rate limit, auth, bad model).
  out="$(timeout "$call_timeout" claude -p --model "$model" <<<"$prompt" 2>"$model_err")" || rc=$?
  err="$("$repo/bin/lib/strip-known-cc-notes.sh" < "$model_err" 2>/dev/null)" || err="$(cat "$model_err" 2>/dev/null)"
  [ -n "$err" ] && printf '%s\n' "$err" | sed "s/^/$(iso) observer: model stderr: /"
  verdict_sig="$(printf '%s\n' "$out" | _verdict_sig)"
  if [ "$rc" -eq 124 ]; then reason="timed out after ${call_timeout}s"
  elif [ "$rc" -ne 0 ]; then reason="rc=$rc"
  elif [ -z "$out" ]; then reason="empty answer"
  elif [ "$verdict_sig" = '?|?|?|?' ]; then reason="the answer has no VERDICT line"
  fi
  if [ -n "$reason" ]; then
    [ -n "$err" ] && reason="$reason; stderr: $(printf '%s\n' "$err" | tail -n 1 | cut -c1-200)"
    model_call_failed "$metrics" "$out" "$reason"
    return 0
  fi
  headline="$(printf '%s\n' "$out" | grep -m1 -E '^HEADLINE:' | sed 's/^HEADLINE:[[:space:]]*//')"

  {
    echo "# Observer recommendation"
    echo "_$(iso) - model ${model}, every ${interval}s_"
    echo
    echo '## Metrics'
    echo '```'
    printf '%s\n' "$metrics"
    echo '```'
    echo
    echo '## Recommendation'
    printf '%s\n' "$out"
  } > "$obs_dir/latest.md"
  { echo "=== $(iso) ==="; printf '%s\n' "$out"; echo; } >> "$obs_dir/history.md"

  # Nudge the orchestrator only for a verdict it has not heard within the re-nudge
  # window. The headline is prose and reworded every pass; the verdict tokens are
  # the key, and the window catches a model flapping one token on unchanged facts
  # (bin/lib/observer-nudge.sh). latest.md is written every pass regardless.
  if observer_nudge_should "$verdict_sig" "$(date +%s)" "$obs_dir/.nudge-ring"; then
    post_orch "observer: ${headline:-recommendation changed} (full advice: ${obs_dir}/latest.md)"
  fi
  # An answered call: these inputs are covered, and the failure streak ends.
  printf '%s 0\n' "$inputs_hash" > "$inputs_state"
  printf '0\n' > "$fail_streak_f"
  echo "$(iso) observer: ${headline:-no headline} [verdict ${verdict_sig}]"
}

# --once: run a single observation and exit (testing / external schedulers).
if [ "${1:-}" = "--once" ]; then
  observe_once
  exit 0
fi

echo "observer: starting team=${TEAM_SESSION:-?} run=${TEAM_RUN_ID:-legacy} interval=${interval}s model=${model} idle>=${idle_sec}s"
while :; do
  self_reload_check "$0" ${_SR_ORIG_ARGS[@]+"${_SR_ORIG_ARGS[@]}"}
  observe_once || echo "$(iso) observer: tick error (continuing)"
  sleep "$interval"
done
