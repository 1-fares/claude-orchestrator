#!/usr/bin/env bash
# Unit test for bin/lib/watchdog-detect.sh — the pane detectors that the
# api-watchdog stuck-detection rests on. No tmux, no daemon; pure functions on
# sample pane captures. Run: bin/tests/watchdog-detect-test.sh
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/lib/watchdog-detect.sh"

# Mirror the daemon's pattern_regex build so _classify_text behaves identically.
pattern_regex="$(grep -vE '^[[:space:]]*(#|$)' "$repo/bin/api-watchdog.patterns" | paste -sd'|' -)"

fail=0
ok()   { printf '  ok   %s\n' "$1"; }
bad()  { printf '  FAIL %s\n' "$1"; fail=1; }
eq()   { [ "$2" = "$3" ] && ok "$1 ($2)" || bad "$1: expected '$3', got '$2'"; }
ne()   { [ "$2" != "$3" ] && ok "$1" || bad "$1: expected != '$3', got '$2'"; }

# --- samples ----------------------------------------------------------------
# A wedged role: a hung tool call, spinner up, only the elapsed timer ticking.
wedged_a() { cat <<'EOF'
● Found it: reqid=8675 POST /chat [202]. Let me get the request payload.
  [2026-05-29 22:45 Europe/Zurich]
  Calling chrome-devtools…
· Working… (39m 12s · ↓ 34.4k tokens · esc to interrupt)
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor
EOF
}
# Same wedge, two minutes later: ONLY the spinner timer changed.
wedged_b() { cat <<'EOF'
● Found it: reqid=8675 POST /chat [202]. Let me get the request payload.
  [2026-05-29 22:45 Europe/Zurich]
  Calling chrome-devtools…
· Working… (41m 03s · ↓ 34.4k tokens · esc to interrupt)
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor
EOF
}
# Real progress: a new output line appeared (and tokens climbed).
progress() { cat <<'EOF'
● Found it: reqid=8675 POST /chat [202]. Let me get the request payload.
  [2026-05-29 22:45 Europe/Zurich]
● Payload confirmed: addressed_to=role:implementer1. Taking screenshot now.
· Working… (41m 03s · ↓ 35.1k tokens · esc to interrupt)
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor
EOF
}
# Idle at the prompt, turn finished, no error.
idle() { cat <<'EOF'
● Done. Reported done: to orchestrator.
  [2026-05-29 22:50 Europe/Zurich]
────────────────────────────────────────────────────────────────────────────
❯ Try "edit <filepath>"
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# API-stalled: idle at the prompt with a retryable error in recent output.
stalled() { cat <<'EOF'
● Starting the verification run.
  API Error: Connection error. (Retrying may help.)
────────────────────────────────────────────────────────────────────────────
❯ Try "edit <filepath>"
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# Idle at the prompt, but with the persistent "· N monitor" chrome in the
# status bar — the real shape of an idle role (the inter-session monitor is
# always running). The monitor count must NOT be read as a busy marker, or a
# role that legitimately holds at its prompt past the threshold is falsely
# flagged stuck. Regression for that false-stuck.
idle_monitor() { cat <<'EOF'
● Standing by — holding for infra to resolve access.
  [2026-05-30 10:18 Etc/UTC]
────────────────────────────────────────────────────────────────────────────
❯ Standing by — holding for infra to resolve access.
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor
EOF
}
# Blocked on an interactive selection menu (AskUserQuestion / plan / permission)
# awaiting a human decision. Not busy (no spinner), not a plain idle prompt:
# the run is BLOCKED until a human answers. Must classify awaiting-input so the
# watchdog escalates instead of reading it as a healthy idle role. This is the
# silent team-wide stall a real run hit (orchestrator parked on a menu 19h).
menu() { cat <<'EOF'
● The resumed ledger carries two workstreams. How should the team proceed?
❯ 1. Hold steady-state only
  2. Resume the parked workstream now
  3. Type something
────────────────────────────────────────────────────────────────────────────
  Enter to select · ↑/↓ to navigate · Esc to cancel
EOF
}
# Blocked on a yes/no confirmation prompt.
confirm() { cat <<'EOF'
● Edit src/templates/invoice.ts?
  Do you want to proceed?
❯ 1. Yes
  2. No, and tell me what to do differently
────────────────────────────────────────────────────────────────────────────
EOF
}
# Parked on the usage-limit dialog: the account ran out of usage and Claude
# Code replaced the prompt with a modal. No spinner, no API-error text, no
# 'Enter to select' footer, and the '❯' on the selected option satisfies the
# idle-prompt check — before the stalled-usage class this classified as
# healthy-idle "active" and a real usage outage silently parked most of a
# team (2026-07-10). Must classify stalled-usage (auto-recoverable).
usage_dialog() { cat <<'EOF'
● Drafting the next section now.
  You've reached your usage limit.
   ❯ 1. Stop and wait for limit to reset
     2. Add funds to continue with usage credits
     3. Switch to Team plan
   Enter to confirm · Esc to cancel
EOF
}
# A non-usage modal dialog with the 'Enter to confirm' footer: not
# auto-recoverable, so it must classify awaiting-input (page a human), not
# slip through as idle.
modal_confirm() { cat <<'EOF'
● Session settings
❯ 1. Keep current configuration
  2. Change model
  Enter to confirm · Esc to cancel
EOF
}
# A healthy idle role whose ORDINARY OUTPUT discusses usage limits (this team
# maintains the watchdog itself, and roles relay operator notes about usage).
# Must NOT classify stalled-usage: the recovery path injects a prompt, so a
# prose false positive would spuriously re-prompt an idle role every cadence.
usage_prose() { cat <<'EOF'
● Noted: the operator says the usage limit was reached earlier and has reset.
  I have finished my unit and reported done.
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor
EOF
}
# The inline usage banner (no dialog): the session stops with this line above an
# idle prompt. Must classify stalled-usage, and needs no Escape (not a modal).
usage_banner() { cat <<'EOF'
● Let me check that file.
  ⎿  You've hit your weekly limit · resets Nov 12, 3pm
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# The banner's words as prose, without the "· resets" part: not a stall.
usage_banner_prose() { cat <<'EOF'
● Noted: the operator said you hit your weekly limit yesterday and it has reset.
  I have finished my unit and reported done.
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# Prose that quotes the whole banner mid-line, and a source comment that does the
# same (a role reading watchdog-detect.sh): neither starts with the banner.
usage_banner_quoted() { cat <<'EOF'
● The session stops with "You've hit your weekly limit · resets Nov 12, 3pm" above the prompt.
# "You've hit your weekly limit · resets <when>": without it a role stopped on
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# Ordinary prose near an idle prompt that the api-stall patterns must not read as
# a retryable error: the watchdog would type "try again" into a healthy role.
prose_rate() { cat <<'EOF'
● Next I iterate over the limited set of fixtures, then report done.
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# Prose that mentions rate limits at an idle prompt: a role whose work is about
# rate limiting must not be read as stalled. $1 is the assistant line.
prose_line() { cat <<EOF
● $1
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# A real rate-limit refusal at an idle prompt (positive control for the pattern).
rate_limit_error() { cat <<'EOF'
● Starting the verification run.
  ⎿  API Error: Request rejected (429) · This request would exceed your account's rate limit. Please try again later.
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# The same refusal as the raw JSON error body.
rate_limit_json() { cat <<'EOF'
● Starting the verification run.
  ⎿  API Error: 429 {"type":"error","error":{"type":"rate_limit_error"}}
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# Matching dialog text but NO '❯' anywhere in the tail (scrolled output, no
# rendered prompt): the idle-prompt gate must keep it out of stalled-usage.
usage_no_prompt() { cat <<'EOF'
  the dialog said: wait for limit to reset
  Add funds to continue with usage credits
  (quoted in a log dump)
────────────────────────────────────────────────────────────────────────────
EOF
}

echo "fingerprint stability (the core stuck discriminator):"
fa="$(wedged_a | _fingerprint_text)"
fb="$(wedged_b | _fingerprint_text)"
fp="$(progress | _fingerprint_text)"
eq "wedge fingerprint stable across timer-only change" "$fa" "$fb"
ne "wedge fingerprint changes on real progress" "$fp" "$fa"

echo "is_busy:"
wedged_a | _is_busy_text && eq "wedged is busy" "busy" "busy" || bad "wedged should be busy"
idle     | _is_busy_text && bad "idle should NOT be busy" || ok "idle not busy"
stalled  | _is_busy_text && bad "stalled should NOT be busy" || ok "stalled not busy"
idle_monitor | _is_busy_text && bad "idle with '· 1 monitor' should NOT be busy" || ok "idle with monitor not busy"
menu     | _is_busy_text && bad "menu should NOT be busy" || ok "menu not busy"

echo "classify:"
eq "wedged classifies active (the blind spot api-stall can't see)" "$(wedged_a | _classify_text)" "active"
eq "idle classifies active"        "$(idle    | _classify_text)" "active"
eq "stalled classifies stalled-api" "$(stalled | _classify_text)" "stalled-api"

echo "awaiting-input (the silent team-wide stall this guard closes):"
menu    | _is_awaiting_input_text && ok "menu is awaiting-input" || bad "menu should be awaiting-input"
confirm | _is_awaiting_input_text && ok "confirm is awaiting-input" || bad "confirm should be awaiting-input"
idle    | _is_awaiting_input_text && bad "idle should NOT be awaiting-input" || ok "idle not awaiting-input"
wedged_a | _is_awaiting_input_text && bad "wedged should NOT be awaiting-input" || ok "wedged not awaiting-input"
eq "menu classifies awaiting-input"    "$(menu    | _classify_text)" "awaiting-input"
eq "confirm classifies awaiting-input" "$(confirm | _classify_text)" "awaiting-input"
eq "idle still classifies active (not awaiting)" "$(idle | _classify_text)" "active"
eq "idle_monitor classifies active (not stuck, not awaiting)" "$(idle_monitor | _classify_text)" "active"

echo "usage-stall (the silent usage-outage park this guard closes):"
eq "usage dialog classifies stalled-usage" "$(usage_dialog | _classify_text)" "stalled-usage"
usage_dialog | _is_usage_stall_text && ok "usage dialog is a usage stall" || bad "usage dialog should be a usage stall"
usage_dialog | _is_busy_text && bad "usage dialog should NOT be busy" || ok "usage dialog not busy"
usage_dialog | _has_modal_dialog_text && ok "usage dialog is a modal (Escape needed)" || bad "usage dialog should read as a modal"
eq "non-usage 'Enter to confirm' modal classifies awaiting-input" "$(modal_confirm | _classify_text)" "awaiting-input"
idle | _is_usage_stall_text && bad "idle should NOT be a usage stall" || ok "idle not a usage stall"
stalled | _is_usage_stall_text && bad "api-stalled should NOT be a usage stall" || ok "api-stalled not a usage stall"
eq "prose ABOUT usage limits classifies active (no injection on healthy roles)" "$(usage_prose | _classify_text)" "active"
eq "dialog text without a rendered prompt classifies active (idle gate)" "$(usage_no_prompt | _classify_text)" "active"
eq "inline usage banner classifies stalled-usage" "$(usage_banner | _classify_text)" "stalled-usage"
usage_banner | _has_modal_dialog_text && bad "inline usage banner should NOT read as a modal" || ok "inline usage banner is not a modal (no Escape)"
eq "banner words without '· resets' classify active" "$(usage_banner_prose | _classify_text)" "active"
eq "banner quoted mid-line in prose classifies active" "$(usage_banner_quoted | _classify_text)" "active"
usage_banner | _is_usage_stall_text && ok "inline usage banner is a usage stall" || bad "inline usage banner should be a usage stall"

# Claude Code's OWN usage wait (CLAUDE_CODE_RETRY_WATCHDOG=1): a banner where the
# spinner stood, the session retries by itself. Wording from the Claude Code
# 2.1.336 binary; see NATIVE_USAGE_RE.
native_banner() { cat <<'EOF'
● Implementing the date picker.
✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# The banner beside a busy marker: the session is still in its turn while it waits.
native_banner_busy() { cat <<'EOF'
● Implementing the date picker.
✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300
  esc to interrupt
────────────────────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on
EOF
}
# The banner scrolled more than 25 lines up: an old wait, not the current state.
native_banner_old() {
  echo '✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300'
  for i in $(seq 1 30); do echo "● line $i"; done
  printf '────\n❯\n'
}
echo "native usage wait (the banner of CLAUDE_CODE_RETRY_WATCHDOG=1):"
eq "native banner classifies stalled-usage" "$(native_banner | _classify_text)" "stalled-usage"
eq "native banner beside a busy marker classifies stalled-usage (the banner wins)" "$(native_banner_busy | _classify_text)" "stalled-usage"
native_banner | _is_native_usage_text && ok "native banner is the native wait" || bad "native banner should be the native wait"
native_banner | _has_modal_dialog_text && bad "native banner should NOT read as a modal" || ok "native banner is not a modal (no Escape)"
native_banner | _is_usage_stall_text && bad "native banner should NOT read as the old dialog" || ok "native banner is not the old usage dialog"
usage_dialog | _is_native_usage_text && bad "the old usage dialog should NOT read as the native wait" || ok "old usage dialog is not the native wait"
native_banner_old | _is_native_usage_text && bad "a banner 30 lines up should NOT be read" || ok "a banner more than 25 lines up is not read"
eq "a banner 30 lines up does not classify stalled-usage" "$(native_banner_old | _classify_text)" "active"
for l in '  ✻ 5-hour limit reached · retrying… · attempt 2/300' \
         '✻ Opus limit reached · retrying in 2d (Dec 10, 9am) · attempt 7/300' \
         '✻ Usage limit reached · retrying in 59s · attempt 1/300' \
         '✻ Usage credit limit reached · retrying in 1h 2m · attempt 3/300'; do
  printf '%s\n' "$l" | _is_native_usage_text && ok "banner rendering matches: $l" || bad "banner rendering should match: $l"
done
for l in 'The pane showed "Weekly limit reached · retrying in 3m 0s · attempt 1/300".' \
         '"✻ Weekly limit reached · retrying in 3m 0s' \
         '  ⎿  ✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300' \
         'Weekly limit reached · retrying in 3m 0s · attempt 1/300' \
         '● Weekly limit reached · retrying in 3m 0s' \
         '✻ Baked for 23s · done 1:03 PM'; do
  printf '%s\n' "$l" | _is_native_usage_text && bad "should NOT match the banner: $l" || ok "not the banner: $l"
done
# The retry time the banner announces, in seconds ("" when there is no banner or its time cannot be read).
while IFS='|' read -r want l; do
  eq "retry-in of: $l" "$(printf '%s\n' "$l" | _native_retry_in_text)" "$want"
done <<'ROWS'
180|✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300
18000|✻ Weekly limit reached · retrying in 5h (10am) · attempt 9/15
0|  ✻ 5-hour limit reached · retrying… · attempt 2/300
172800|✻ Opus limit reached · retrying in 2d (Dec 10, 9am) · attempt 7/300
59|✻ Usage limit reached · retrying in 59s · attempt 1/300
|✻ Usage limit reached · retrying in soon · attempt 1/300
|● no banner here
ROWS
# The send-now chord under a queued prompt, as tmux keys.
queued() { printf '> resume the unit\n  ⎿  Queued · %s to send now\n' "$1"; native_banner; }
eq "queue hint ctrl+x ctrl+s = C-x C-s" "$(queued 'ctrl+x ctrl+s' | _native_send_now_keys_text)" "C-x C-s"
eq "queue hint alt+enter: no tmux name here, nothing" "$(queued 'alt+enter' | _native_send_now_keys_text)" ""
eq "queue hint F5: no tmux name here, nothing" "$(queued 'F5' | _native_send_now_keys_text)" ""
eq "no queue hint: nothing" "$(native_banner | _native_send_now_keys_text)" ""

# A draft taller than one row pushes the output above it out of the rows that the detectors read. The screens are real
# captures (bin/tests/fixtures/tmux-input/, described in tmux-input-real-screens.test.sh), with one line put above the box.
# real_box <fixture> <line>...: the capture as plain text, the lines in place of the notice rows above the box.
real_box() {
  local f="$repo/bin/tests/fixtures/tmux-input/$1.raw"; shift
  sed $'s/\x1b\\[[0-9;:?]*[A-Za-z]//g' "$f" | LINES_IN="$(printf '%s\n' "$@")" awk '
    { l[NR] = $0 } /^(─)+( ↑ [0-9]+ more (─)+)?$/ && !top { top = NR }
    END { for (i = 1; i < top - 1; i++) print l[i]; print ENVIRON["LINES_IN"]; for (i = top; i <= NR; i++) print l[i] }'
}
limit="  ⎿  You've hit your weekly limit · resets Nov 12, 3pm"
refused="  ⎿  API Error: Connection error. (Retrying may help.)"
classify_folded() { _fold_box_text | _classify_text; }
echo "a tall input box:"
for fx in 2.1.330-held-tall 2.1.330-scrolled-insert 2.1.330-scrolled-normal 2.1.337-80x24-scrolled-midword; do
  eq "$fx: a usage banner above the box classifies stalled-usage" "$(real_box "$fx" "$limit" | classify_folded)" "stalled-usage"
  eq "$fx: an API error above the box classifies stalled-api" "$(real_box "$fx" "$refused" | classify_folded)" "stalled-api"
  eq "$fx: the banner quoted in prose above the box classifies active" \
     "$(real_box "$fx" "● The role stopped with \"You've hit your weekly limit · resets Nov 12, 3pm\"." | classify_folded)" "active"
  eq "$fx: a spinner above the box classifies active, also under an old error" \
     "$(real_box "$fx" "$refused" "· Working… (39m 12s · ↓ 34.4k tokens · esc to interrupt)" | classify_folded)" "active"
done
# draft <rows> <first row>: an idle pane whose box holds a draft of that many rows
draft() {
  local i; printf '● Done.\n────────────\n❯ %s\n' "$2"
  for i in $(seq 2 "$1"); do printf '  row %s\n' "$i"; done
  printf '────────────\n  -- INSERT -- ⏵⏵ bypass permissions on\n'
}
eq "a limit message typed into the box classifies active" "$(draft 3 "ask why: wait for limit to reset" | classify_folded)" "active"
eq "a box of 30 rows folds to its first, empty" "$(draft 30 "some text" | _fold_box_text)" "$(printf '● Done.\n────────────\n❯\n────────────\n  -- INSERT -- ⏵⏵ bypass permissions on')"
eq "a draft growing by a row is no progress" "$(draft 4 a | _fold_box_text | _fingerprint_text)" "$(draft 5 a | _fold_box_text | _fingerprint_text)"
for fx in usage_dialog menu confirm modal_confirm usage_banner native_banner wedged_a think_a idle_panel usage_no_prompt; do
  eq "$fx: classified the same when folded" "$("$fx" | classify_folded)" "$("$fx" | _classify_text)"
done
eq "a dialog is left as it is" "$({ usage_dialog; menu; confirm; } | _fold_box_text)" "$(usage_dialog; menu; confirm)"
for f in usage-dialog model-picker trust-menu-down config-dialog permissions-dialog resume-dialog transcript-keys-busy; do
  raw="$(sed $'s/\x1b\\[[0-9;:?]*[A-Za-z]//g' "$repo/bin/tests/fixtures/tmux-input/$f.raw")"
  eq "$f: classified the same when folded" "$(printf '%s\n' "$raw" | classify_folded)" "$(printf '%s\n' "$raw" | _classify_text)"
done
eq "api-watchdog.sh folds the capture its scan reads" "$(grep -cE '^ +visible="\$\(tmux capture-pane .* \| _fold_box_text\)"$' "$repo/bin/api-watchdog.sh")" 1

echo "api-stall patterns vs prose:"
eq "'iterate over the limited set' classifies active" "$(prose_rate | _classify_text)" "active"
eq "'Added rate limiting to the HTTP client' classifies active" "$(prose_line 'Added rate limiting to the HTTP client.' | _classify_text)" "active"
eq "'The rate limit is 50 rpm' classifies active" "$(prose_line 'The rate limit is 50 rpm.' | _classify_text)" "active"
eq "'separate limits per role' classifies active" "$(prose_line 'I will separate limits per role.' | _classify_text)" "active"
eq "a 429 rate-limit refusal classifies stalled-api" "$(rate_limit_error | _classify_text)" "stalled-api"
eq "a 429 rate_limit_error JSON body classifies stalled-api" "$(rate_limit_json | _classify_text)" "stalled-api"

# A long legitimate THINK: body static, but the token counter climbs. The
# daemon must read this as alive (not wedged) via the token readout, even
# though the fingerprint is static.
think_a() { cat <<'EOF'
● Analyzing the integrator node screenshot for the alert-hue check…
· Thinking… (8m 02s · ↓ 34.4k tokens · esc to interrupt)
────────────────────────────────────────────────────────────────────────────
❯
EOF
}
think_b() { cat <<'EOF'
● Analyzing the integrator node screenshot for the alert-hue check…
· Thinking… (12m 40s · ↓ 46.0k tokens · esc to interrupt)
────────────────────────────────────────────────────────────────────────────
❯
EOF
}
echo "token-readout liveness (keeps a long think from reading as a wedge):"
eq "long think fingerprint is static (body unchanged)" "$(think_a | _fingerprint_text)" "$(think_b | _fingerprint_text)"
ne "but token readout advances => alive" "$(think_a | _token_readout)" "$(think_b | _token_readout)"
eq "wedge token readout is frozen => not alive" "$(wedged_a | _token_readout)" "$(wedged_b | _token_readout)"

# --- 2026-09-11: agents panel on an IDLE prompt ---------------------------------
# The orchestrator sat idle at its prompt with the agents panel toggled on; a
# finished subagent's line still carried "· ↓ 145.5k tokens". That line made the
# pane read busy, the frozen readout made it read wedged, and the operator was
# paged at priority 5. Neither the busy check nor the token readout may see the
# panel.
idle_panel() { cat <<'EOF'
● Routine poller — 29 open, unchanged. No action needed.
  [Thu 2026-09-10 23:03 Europe/Zurich]
✻ Brewed for 2m 48s · done 11:03 PM · 1 monitor still running
● main  idle
◯ audit-script  Reconnecting bus monitor task  24m · ↓ 145.5k tokens
────────────────────────────────────────────────────────────
❯
────────────────────────────────────────────────────────────
  -- INSERT -- ⏵⏵ bypass permissions on · 1 monitor · ← for agents
EOF
}
echo "agents panel on an idle prompt:"
idle_panel | _is_busy_text && bad "idle prompt with agents panel should NOT be busy" || ok "idle prompt with agents panel not busy"
eq "idle_panel classifies active (not stuck)" "$(idle_panel | _classify_text)" "active"
eq "token readout ignores the agents panel" "$(idle_panel | _token_readout)" ""
eq "token readout still reads the spinner" "$(wedged_a | _token_readout)" "↓ 34.4k tokens"

# --- 2026-09-11: transcript turn state ------------------------------------------
# The second witness the stuck path consults before any interrupt or page. Records
# are the shapes Claude Code 2.1.x writes to ~/.claude/projects/<slug>/<sid>.jsonl.
echo "transcript turn state:"
t_closed() { cat <<'EOF'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done."}],"stop_reason":"end_turn"},"timestamp":"2026-09-10T21:03:10.100Z"}
{"type":"system","subtype":"stop_hook_summary","timestamp":"2026-09-10T21:03:10.537Z"}
{"type":"system","subtype":"turn_duration","durationMs":168000,"timestamp":"2026-09-10T21:03:10.548Z"}
{"type":"attachment","timestamp":"2026-09-10T21:05:00.000Z"}
{"type":"queue-operation","operation":"enqueue","timestamp":"2026-09-10T21:06:00.000Z"}
{"type":"system","subtype":"local_command","content":"/context","timestamp":"2026-09-10T21:08:00.000Z"}
EOF
}
t_open_tool() { cat <<'EOF'
{"type":"system","subtype":"turn_duration","durationMs":1000,"timestamp":"2026-09-10T19:40:00.000Z"}
{"type":"user","message":{"role":"user","content":"check the entry"},"timestamp":"2026-09-10T19:42:00.000Z"}
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"sleep 900"}}],"stop_reason":"tool_use"},"timestamp":"2026-09-10T19:42:36.000Z"}
{"type":"attachment","timestamp":"2026-09-10T19:50:00.000Z"}
EOF
}
t_open_user() { cat <<'EOF'
{"type":"system","subtype":"turn_duration","durationMs":1000,"timestamp":"2026-09-10T19:40:00.000Z"}
{"type":"user","message":{"role":"user","content":"[watchdog] your last action produced no output"},"timestamp":"2026-09-10T20:01:45.000Z"}
EOF
}
t_open_compact() { cat <<'EOF'
{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"toolu_2","name":"Read","input":{}}]},"timestamp":"2026-09-10T20:53:00.000Z"}
{"type":"system","subtype":"compact_boundary","timestamp":"2026-09-10T20:53:20.000Z"}
EOF
}
eq "turn ended + idle chrome records = closed"      "$(t_closed       | _transcript_turn_state_text)" "closed"
eq "tool_use with no result = open"                 "$(t_open_tool    | _transcript_turn_state_text)" "open"
eq "a user message after the turn end = open"       "$(t_open_user    | _transcript_turn_state_text)" "open"
eq "compact boundary mid-turn = open"               "$(t_open_compact | _transcript_turn_state_text)" "open"
eq "empty transcript = unknown"                     "$(printf ''      | _transcript_turn_state_text)" "unknown"
eq "garbage = unknown"                              "$(printf 'not json\n{\"type\":\"mode\"}\n' | _transcript_turn_state_text)" "unknown"

echo
if [ "$fail" = 0 ]; then echo "PASS: all watchdog-detect assertions"; exit 0
else echo "FAIL: see above"; exit 1; fi
