#!/usr/bin/env bash
# watchdog-detect.sh: pure, stdin-based pane detectors used by api-watchdog.sh.
# Factored out so they can be unit-tested without a live tmux session or the
# daemon loop. No side effects, no tmux, no global writes.
#
# Callers must have these globals set before using _classify_text:
#   pattern_regex   ERE of API-stall error patterns (api-watchdog builds it
#                   from bin/api-watchdog.patterns)
#
# Provided:
#   BUSY_RE         markers that a spinner / active turn is on screen
#   AWAIT_RE        markers that an interactive prompt is awaiting human input
#   USAGE_RE        markers of the usage-limit dialog (auto-recoverable stall)
#   NATIVE_USAGE_RE Claude Code's own usage-wait banner (CLAUDE_CODE_RETRY_WATCHDOG=1)
#   VOLATILE_RE     per-second-volatile chrome stripped before fingerprinting
#   _fold_box_text  stdin pane text -> the same with an input box of any height as one
#                   empty row; a caller runs a capture through it before the rest
#   _classify_text  stdin pane text ->
#                   "active" | "stalled-usage" | "stalled-api" | "awaiting-input"
#   _is_busy_text   stdin pane text -> exit 0 iff a spinner is shown
#   _is_awaiting_input_text stdin pane text -> exit 0 iff a prompt awaits a human
#   _is_usage_stall_text stdin pane text -> exit 0 iff the usage dialog is shown
#   _is_native_usage_text stdin pane text -> exit 0 iff the native usage-wait banner is shown
#   _native_retry_in_text stdin pane text -> seconds to the retry the native banner announces
#   _native_send_now_keys_text stdin pane text -> tmux keys of the "send now" chord under a queued prompt
#   _has_modal_dialog_text stdin pane text -> exit 0 iff a modal dialog is open
#   _fingerprint_text stdin pane text -> stable hash of the non-volatile tail

# A spinner / active-turn marker is on screen. Shared by classify (busy => not
# api-stalled) and the stuck detector (busy + frozen => wedged).
#
# Only true active-turn markers belong here. The "N monitor" count in the
# status bar (e.g. "⏵⏵ bypass permissions on · 1 monitor") is persistent chrome
# shown while idle too, so it is NOT a busy marker — including it made an idle
# role that legitimately holds at its prompt past the stuck threshold read as
# busy+frozen and get falsely flagged stuck. It stays in VOLATILE_RE (stripped
# from the fingerprint); a real wedge is still caught by "esc to interrupt"
# (shown for any in-flight tool call) plus a frozen token readout.
#
# 2026-09-11: `· ↓`, `tokens ·` and `Thinking` REMOVED. The first two matched the
# agents panel ("◯ name  Reconnecting…  24m · ↓ 145.5k tokens") and any other
# line that carries a token readout, and an idle orchestrator was paged as
# "wedged" (three false stuck episodes, one priority-5 push, 2026-09-10). The
# spinner line itself always carries "esc to interrupt" while a turn is in
# flight (the fixtures in bin/tests/watchdog-detect-test.sh are taken from real
# panes), so that is the marker. A token readout is a LIVENESS signal
# (_token_readout), never a busy marker.
BUSY_RE='esc to interrupt|Working…'

# The agents panel (shown at the bottom of the pane when ← is toggled) carries
# per-subagent lines like "◯ name  Reconnecting…  24m · ↓ 145.5k tokens" whose
# token readout is frozen once the subagent finished or hung. An idle prompt
# with a stale agents panel must not read as busy, and the panel's readout must
# not be taken for the spinner's. AGENTS_PANEL_RE strips these lines before the
# BUSY_RE check and before _token_readout. The main-agent line (● main) is also
# stripped.
AGENTS_PANEL_RE='^[[:space:]]*(●|◯)'

# An interactive prompt is on screen AWAITING a human decision: a selection
# menu (AskUserQuestion, plan/permission prompts) or a yes/no confirmation. The
# session is not "busy" (no spinner) and not a plain idle prompt — it is BLOCKED
# until a human answers, and nothing in the run can proceed. Left unwatched this
# silently stalls the whole team: the orchestrator waiting on an operator
# decision reads as a healthy idle role. Matched on Claude Code's stable
# menu / confirmation chrome. 'Enter to confirm' is the footer of the modal
# dialog family (usage-limit, plan-upgrade, ...); a dialog that is not a usage
# stall (below, checked first) still blocks the session and must not read idle.
AWAIT_RE='Enter to select|Enter to confirm|Do you want to proceed|Would you like to proceed|Do you want to make this edit|Do you want to create'

# The USAGE-LIMIT dialog: the account ran out of usage/credits and Claude Code
# replaced the prompt with a modal ("Stop and wait for limit to reset / Add
# funds ... / Enter to confirm"). Unlike the AWAIT_RE prompts this IS
# auto-recoverable (Escape dismisses the modal; a later "try again" resumes the
# turn once usage returns), and unlike the API-stall patterns it shows no "API
# Error" text and its option line carries a '❯', so before this class existed
# it fell through every net and classified as healthy-idle "active" — three
# roles sat silently parked through a real usage outage (2026-07-10).
# Matched ONLY on the dialog's two verbatim OPTION lines, not on prose about
# usage limits: a role whose ordinary output discusses "usage limit reached"
# (this team maintains this very file) must never trigger the recovery
# injection. Both option lines appear in every observed dialog instance.
# The third alternative is the inline banner shown instead of the dialog,
# "You've hit your weekly limit · resets <when>": without it a role stopped on
# the banner classified as healthy-idle "active" and was never retried. It must
# start the line (after blanks or the "⎿" result marker) and end in "· resets":
# grep tests each line, so prose or a comment that quotes the banner mid-line,
# and bare phrases such as "hit your weekly limit", do not match.
USAGE_RE='wait for limit to reset|Add funds to continue with usage credits|^[[:space:]⎿]*You.ve hit your [a-z]+ limit · resets'

# Claude Code's OWN usage wait. With CLAUDE_CODE_RETRY_WATCHDOG=1 in its environment (a role on the
# usage-native list, bin/lib/usage-native.sh) the session does not open the dialog above: it replaces
# its spinner row with a banner and retries by itself, e.g.
#   ✻ Weekly limit reached · retrying in 3m 0s · attempt 1/300
# Wording taken from the Claude Code 2.1.336 binary (the spinner's retry row): an error glyph U+273B,
# then the limit name with a capital ("5-hour limit", "Weekly limit", "Opus limit", "Sonnet limit",
# "Fable limit", "Usage credit limit"; "Usage limit" when the refusal names no type) and " reached",
# then " · retrying in <time>" (" · retrying…" at zero), then " · attempt N/M". A live 2.1.335 pane
# showed the same text. The glyph and the start of the line are required, so prose that quotes the
# banner (a bus message, a note about this file) does not match. Searched in the last 25 lines, the
# window of the busy check: the banner stands where the spinner stood, above any task list.
NATIVE_USAGE_RE='^[[:space:]]*✻[[:space:]]+[[:alnum:]][[:alnum:] -]* limit reached · retrying( in |…)'

# Per-second-volatile chrome that must be stripped before fingerprinting a pane,
# or the fingerprint changes every tick even when the role is wedged: the
# spinner line, its elapsed timer + token counter, the monitor status, and the
# rotating input-box placeholder.
VOLATILE_RE='esc to interrupt|Working|Thinking|for [0-9]+s|\([0-9]+m|\([0-9]+s|↓|tokens| monitor|-- INSERT --|⏵⏵|bypass permissions|^[[:space:]]*$|^❯'

# _fold_box_text: stdin = pane text -> the same text, the input box at its foot
# reduced to one empty prompt row. The detectors below read the last 8, 15, 25
# or 40 rows, which fits an empty box: a draft of a few rows pushed the usage
# banner or the spinner out of them, one taller than the box can show also takes
# the '❯' off the screen (its top border then reads "─── ↑ N more ───"), and what
# the draft says was read as output. The box is the one _ti_scan in
# bin/lib/tmux-input.sh finds: a '❯' at column 0 right under a border, or the
# "↑ N more" border; then text up to the closing border, and for the second at
# most three footer rows. Menus and dialogs have none and pass as they are.
_fold_box_text() {
  awk '
    { l[NR] = $0 }
    function border(s) { return s ~ /^[[:space:]]*─/ }
    END {
      for (top = NR - 1; top > 0; top--) {
        scrolled = (l[top] ~ /^(─)+ ↑ [0-9]+ more (─)*[[:space:]]*$/)
        if (scrolled || (border(l[top]) && l[top + 1] ~ /^❯/)) break
      }
      if (top > 0) {
        for (end = top + 1; end <= NR && !border(l[end]); end++) ;
        rows = 0; for (i = end + 1; i <= NR; i++) if (l[i] !~ /^[[:space:]]*$/) rows++
        if (end > NR || (scrolled && rows > 3)) top = 0
      }
      for (i = 1; i <= NR; i++) {
        if (top > 0 && i == top + 1) { print "❯"; i = end }
        print l[i]
      }
    }'
}

# _classify_text: stdin = pane text -> echoes
#   active | stalled-usage | stalled-api | awaiting-input
# Precedence: Claude Code's own usage banner (NATIVE_USAGE_RE) comes first and
# means "stalled-usage": the session is still in its turn while it waits, so a
# busy marker may show with it, and read as busy the frozen wait would go down
# the stuck path (Escape plus a "looks hung" nudge). Then a spinner means
# "busy" (active) and wins. Otherwise the
# usage-limit dialog means "stalled-usage" (auto-recoverable, so it must win
# over the generic awaiting-input class whose only remedy is paging a human).
# Otherwise a menu / confirmation prompt means "awaiting-input" (blocked on a
# human). Otherwise "stalled-api" requires the Claude-TUI input marker '❯'
# rendered plus a configured error pattern in the recent output. Else
# "active". Needs $pattern_regex set by the caller.
_classify_text() {
  local visible tail15 tail25 busy idle hit
  visible="$(cat)"
  # Every `grep -q` reads a here-string, never a pipe. The callers run under
  # `set -o pipefail`, and in `printf | tail | grep -q` grep exits on its first
  # match, tail can then take SIGPIPE, and pipefail turns the MATCH into a
  # NON-MATCH: the usage dialog read as awaiting-input in 3 of 2000 calls.
  tail15="$(printf '%s' "$visible" | tail -15)"
  tail25="$(printf '%s' "$visible" | tail -25)"
  if grep -qE "$NATIVE_USAGE_RE" <<<"$tail25"; then echo "stalled-usage"; return; fi
  busy="$(printf '%s' "$tail25" | grep -avE "$AGENTS_PANEL_RE" | grep -ciE "$BUSY_RE")"
  if [ "$busy" -gt 0 ]; then echo "active"; return; fi
  idle="$(printf '%s' "$visible" | tail -8 | grep -c '❯' || true)"
  # stalled-usage is gated on the '❯' like stalled-api: the real dialog always
  # renders it on the selected option, and requiring it keeps the (injecting)
  # usage recovery off panes that merely scrolled matching text.
  if [ "$idle" -gt 0 ] && grep -qiE "$USAGE_RE" <<<"$tail15"; then echo "stalled-usage"; return; fi
  if grep -qiE "$AWAIT_RE" <<<"$tail15"; then echo "awaiting-input"; return; fi
  if [ "$idle" -eq 0 ]; then echo "active"; return; fi
  hit="$(grep -iE "${pattern_regex:-$^}" <<<"$tail15" | head -1 || true)"
  if [ -n "$hit" ]; then echo "stalled-api"; return; fi
  echo "active"
}

# _is_busy_text: stdin = pane text -> exit 0 if a spinner / active turn is shown
_is_busy_text() { local t; t="$(tail -25 | grep -avE "$AGENTS_PANEL_RE")"; grep -qiE "$BUSY_RE" <<<"$t"; }

# _is_awaiting_input_text: stdin = pane text -> exit 0 iff an interactive prompt
# is awaiting a human decision (selection menu / confirmation).
_is_awaiting_input_text() { local t; t="$(tail -15)"; grep -qiE "$AWAIT_RE" <<<"$t"; }

# _is_usage_stall_text: stdin = pane text -> exit 0 iff the usage-limit dialog
# (or its residue) is on screen.
_is_usage_stall_text() { local t; t="$(tail -15)"; grep -qiE "$USAGE_RE" <<<"$t"; }

# _is_native_usage_text: stdin = pane text -> exit 0 iff Claude Code's own
# usage-wait banner (NATIVE_USAGE_RE) is on screen.
_is_native_usage_text() { local t; t="$(tail -25)"; grep -qE "$NATIVE_USAGE_RE" <<<"$t"; }

# _native_retry_in_text: stdin = pane text -> prints the seconds to the retry
# that the banner announces, or nothing when no banner is on screen or its time
# cannot be read. 2.1.336 renders the wait as " · retrying in <time>", plus
# " (<reset>)" when the refusal names a reset, or " · retrying…" at zero. From 5
# minutes up <time> carries only its most significant unit ("5h" is 5h0m0s to
# 5h59m59s, so the value printed here is a lower bound), below that "3m 0s" or
# "59s". Units d, h, m, s.
#   "✻ Weekly limit reached · retrying in 5h (10am) · attempt 9/15"   -> 18000
#   "✻ 5-hour limit reached · retrying… · attempt 2/300"              -> 0
_native_retry_in_text() {
  local line rest tok secs=0 n=0
  line="$(tail -25 | grep -E "$NATIVE_USAGE_RE" | tail -1)"
  [ -n "$line" ] || return 0
  case "$line" in *' · retrying… '*|*' · retrying…') echo 0; return 0 ;; esac
  rest="${line#* · retrying in }"
  [ "$rest" != "$line" ] || return 0
  rest="${rest%% (*}"; rest="${rest%% ·*}"
  for tok in $rest; do
    [[ "$tok" =~ ^([0-9]+)([dhms])$ ]] || return 0
    case "${BASH_REMATCH[2]}" in
      d) secs=$((secs + 10#${BASH_REMATCH[1]} * 86400)) ;;
      h) secs=$((secs + 10#${BASH_REMATCH[1]} * 3600)) ;;
      m) secs=$((secs + 10#${BASH_REMATCH[1]} * 60)) ;;
      s) secs=$((secs + 10#${BASH_REMATCH[1]})) ;;
    esac
    n=$((n + 1))
  done
  [ "$n" -gt 0 ] && echo "$secs"
  return 0
}

# _native_send_now_keys_text: stdin = pane text -> prints the tmux key names of
# the "send now" chord that Claude Code shows under a prompt it queued, or
# nothing when no such line is on screen or one of its keys has no tmux name
# here. A prompt typed while a turn is held (Claude Code's own usage wait holds
# the turn) is queued, not sent:
#   "  ⎿  Queued · ctrl+x ctrl+s to send now"                         -> "C-x C-s"
# Measured on 2.1.336: typed lines stayed queued behind the banner for ten
# minutes; the chord ended the wait and they ran as a new turn within 2 s.
_native_send_now_keys_text() {
  local line chord k out=""
  line="$(tail -40 | grep -E 'Queued · .+ to send now' | tail -1)"
  [ -n "$line" ] || return 0
  chord="${line##*Queued · }"; chord="${chord%% to send now*}"
  for k in $chord; do
    case "$k" in
      ctrl+[a-z]) out="$out C-${k#ctrl+}" ;;
      alt+[a-z]|meta+[a-z]) out="$out M-${k#*+}" ;;
      *) return 0 ;;
    esac
  done
  [ -n "$out" ] && printf '%s\n' "${out# }"
  return 0
}

# _has_modal_dialog_text: stdin = pane text -> exit 0 iff a modal dialog is
# open (its footer is on screen). Recovery must send Escape to dismiss the
# modal before any typed nudge can reach the input line.
_has_modal_dialog_text() { local t; t="$(tail -15)"; grep -qiE 'Enter to confirm|Esc to cancel' <<<"$t"; }

# _fingerprint_text: stdin = pane text -> stable hash of the non-volatile tail.
# Strips the animated status chrome so the hash only changes on real progress
# (new assistant output, a new/finished tool call). A frozen pane => stable hash.
_fingerprint_text() {
  grep -avE "$VOLATILE_RE" | tail -n 40 | cksum | cut -d' ' -f1
}

# _token_readout: stdin = pane text -> the most recent streaming token readout
# shown in the spinner (e.g. "↓ 34.4k tokens" / "↑ 46.0k tokens"), or empty if
# none is on screen. This advances while the model streams or THINKS but is
# frozen when wedged on a hung tool call, so it is the liveness signal that
# keeps a long legitimate think from being mistaken for a wedge. (The elapsed
# timer is NOT a liveness signal: it ticks even when wedged.)
_token_readout() {
  # The agents panel carries a per-subagent readout that is frozen once the
  # subagent finished or hung; only the spinner's own readout is liveness.
  grep -avE "$AGENTS_PANEL_RE" | grep -oE '[↑↓] ?[0-9.]+[kKmM]? tokens' | tail -1
}

# _transcript_turn_state_text: stdin = the tail of a Claude Code session
# transcript (~/.claude/projects/<slug>/<sessionId>.jsonl) -> echoes
#   closed   the last turn ENDED (last significant record is the turn-end
#            marker `system/turn_duration`, or the stop-hook summary written
#            with it); the session is idle at its prompt whatever the pane says
#   open     a turn is in flight (an assistant/user/progress record, or a
#            system record that is not a turn-end marker, came after the last
#            turn end)
#   unknown  no parseable record (no transcript, empty tail)
# Records that say nothing about the turn are skipped: attachment, queue-
# operation, last-prompt, mode, permission-mode, atis-latch, ai-title,
# file-history-*, summary, and `system/local_command` (a slash command such as
# the compaction watchdog's /context probe, which runs while idle).
#
# WHY: the pane is one signal and it lies -- a stale agents panel, a token
# readout in prose, a rendering change -- and every lie has cost a nudge or a
# page. The transcript is written by the session itself and its turn-end
# marker is unambiguous. The stuck path consults it before any interrupt or
# escalation: a `closed` reading VETOES the wedge. `unknown` and `open` fall
# through to the pane-only logic, so a hung tool call (assistant tool_use
# with no result, pane frozen) is still caught.
_transcript_turn_state_text() {
  python3 -c '
import json, sys
skip = {"attachment", "queue-operation", "last-prompt", "mode", "permission-mode",
        "atis-latch", "ai-title", "file-history-snapshot", "file-history-delta",
        "summary"}
lines = sys.stdin.read().splitlines()
for line in reversed(lines):
    line = line.strip()
    if not line:
        continue
    try:
        d = json.loads(line)
    except Exception:
        continue
    t = d.get("type")
    if t in skip:
        continue
    if t == "system":
        st = d.get("subtype", "")
        if st in ("turn_duration", "stop_hook_summary"):
            print("closed"); sys.exit(0)
        if st == "local_command":
            continue
        print("open"); sys.exit(0)
    if t in ("assistant", "user", "progress"):
        print("open"); sys.exit(0)
    # any other record type: say nothing, keep looking
print("unknown")
' 2>/dev/null || echo unknown
}
