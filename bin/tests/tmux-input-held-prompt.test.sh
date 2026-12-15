#!/usr/bin/env bash
# tmux-input-held-prompt.test.sh: Claude Code 2.1.330 puts a prompt refused at the usage limit back into the box.
# ti_send submits it only when the box holds exactly a text this engine sent to that pane (or, scrolled, the visible
# end of one); a human's draft, or ours with words added, is refused before any key. ti_submit presses a further Enter
# only while the box holds only this send's own text. Screens are real 2.1.330 captures
# (bin/tests/fixtures/tmux-input/2.1.330-*, work dir and prompt text made neutral).
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FX="$repo/bin/tests/fixtures/tmux-input"
T="$(mktemp -d)"   # a few small files; not removed here, left to the TMPDIR cleaner (named at the end)
unset TEAM_DIR
export TI_SENT_DIR="$T/sent" TI_HELD_OK=1   # the caller vouches the role is at the limit; H18 unsets it
. "$repo/bin/lib/tmux-input.sh"
TI_HELD_SUBMITTED=""; TI_KEY_PAUSE=0; TI_SUBMIT_WAIT=0; TI_SETTLE_TRIES=2; TI_SUBMIT_TRIES=2
fail=0; n=0
ok() { n=$((n+1)); echo "  ok   $1"; }
bad() { n=$((n+1)); fail=1; echo "  FAIL $1"; }

EMPTY="$FX/2.1.330-insert-empty.raw"
grep -q $'❯\xc2\xa0' "$EMPTY" || { echo "tmux-input-held-prompt.test: FAIL (fixture lost its U+00A0)"; exit 1; }
SCREEN=""; KEYS="$T/keys"; PANEID="%7"; PANEPID=4242; ENTER_SUBMITS=1
typed_screen() { awk -v t="$1" 'index($0, "❯") { print "❯\xc2\xa0" t; next } { print }' "$EMPTY" > "$T/typed.raw"; SCREEN="$T/typed.raw"; }
ti_tmux() {
  case "$1" in
    capture-pane) cat "$SCREEN" ;;
    display-message) [ -n "$PANEID" ] && echo "$PANEID $PANEPID" ;;
    send-keys)
      shift; [ "$1" = -t ] && shift 2
      if [ "$1" = -l ]; then echo "type:$2" >> "$KEYS"; typed_screen "${TYPE_AS:-$2}"
      else echo "$1" >> "$KEYS"
        [ "$1" = C-u ] && [ "${CU_EMPTIES:-0}" = 1 ] && SCREEN="$EMPTY"
        # ENTQ: one screen per Enter, in order (the last one stays), instead of the same screen after every Enter.
        if [ "$1" = Enter ] && [ "${#ENTQ[@]}" -gt 0 ]; then ENTER_SUBMITS="${ENTQ[0]}"; [ "${#ENTQ[@]}" -gt 1 ] && ENTQ=("${ENTQ[@]:1}"); fi
        if [ "$1" = Enter ]; then case "$ENTER_SUBMITS" in 1) SCREEN="$EMPTY" ;; draft) SCREEN="$FX/2.1.330-held-plus-draft.raw" ;; menu) SCREEN="$FX/menu-above-box.raw" ;; menuheld) SCREEN="$T/menu-held.raw" ;; box:*) typed_screen "${ENTER_SUBMITS#box:}" ;; rows:*) rows_screen "${ENTER_SUBMITS#rows:}" ;; file:*) SCREEN="${ENTER_SUBMITS#file:}" ;; esac; fi
      fi ;;
  esac
}
# rows_screen <rows separated by |>: the first row on the prompt mark, the others as continuation rows of a wrapped box
rows_screen() { awk -v r="$1" 'index($0, "❯") { n = split(r, a, "|"); print "❯\xc2\xa0" a[1]; for (i = 2; i <= n; i++) print "  " a[i]; next } { print }' "$EMPTY" > "$T/rows.raw"; SCREEN="$T/rows.raw"; }
TYPE_AS=""; ENTQ=(); CU_EMPTIES=0
sentlog() { echo "$T/sent/pane-${PANEID#%}-$PANEPID.log"; }
reset() { ENTQ=(); CU_EMPTIES=0; TYPE_AS=""; TI_HELD_SUBMITTED=""; TI_REFUSED=""; : > "$KEYS"; PANEID="%7"; PANEPID=4242; mkdir -p "$T/sent"; : > "$(sentlog)"; SCREEN="$FX/$1.raw"; ENTER_SUBMITS=1; }
remember() { { printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; echo; } >> "$(sentlog)"; }
keys() { tr '\n' ' ' < "$KEYS" | sed 's/ $//'; }

VISIBLE="idle 15 min), so you hear nothing from the team and its people. Re-arm it now: run python3 /path/to/bin/bus-inbox.py wait role-a 28800 with Bash run_in_background. If Claude Code stopped it for low memory and said not to start it again, that note does not apply to the bus reader (as ruled). Then read what is waiting and carry on. Extra sentence to make the typed text wrap over more rows of the eighty column box than it can show at once, so it scrolls."
OURS_SCROLLED="[watchdog] Your bus reader is not running (bus-inbox.py status: none; $VISIBLE"
TALL="Your bus reader is not running (status: none; idle 15 min), so you hear nothing from the team. Re-arm it now: run python3 /path/to/bin/bus-inbox.py wait role-a 28800 with Bash run_in_background. If the tool stopped it for low memory and said not to start it again, that note does not apply to the bus reader. Then read what is waiting and carry on. One more sentence so that the held prompt is taller than the box can show at once."

for fx in 2.1.330-scrolled-insert 2.1.330-scrolled-normal; do
  reset "$fx"; remember "$OURS_SCROLLED"
  ti_send x "try again, the limit may have reset"; rc=$?
  if [ "$rc" = 0 ] && [ "$(head -1 "$KEYS")" = Enter ] && [ "$TI_HELD_SUBMITTED" = "$VISIBLE" ] \
     && grep -qx 'type:try again, the limit may have reset' "$KEYS" && [ "$(tail -1 "$(sentlog)")" = "try again, the limit may have reset" ]; then ok "H1 $fx, the held end is ours: submitted first, then ours typed and recorded"
  else bad "H1 $fx rc=$rc keys=[$(keys)] held=[${TI_HELD_SUBMITTED:0:30}] refused=[${TI_REFUSED:-}]"; fi
done

refused() {  # <case> <label>: rc 1, no key, the box text named
  if [ "$rc" = 1 ] && [ ! -s "$KEYS" ] && [ -z "${TI_HELD_SUBMITTED:-}" ]; then ok "$1 $2: refused, no key"
  else bad "$1 $2 rc=$rc keys=[$(keys)] refused=[${TI_REFUSED:-}]"; fi
}
reset 2.1.330-scrolled-insert; ti_send x "/context"; rc=$?; refused H2 "scrolled, nothing recorded for the pane"
[ "${TI_REFUSED:0:29}" = "the box holds typed text: idl" ] && ok "H2b the refusal names the box text" || bad "H2b refused=[$TI_REFUSED]"
reset 2.1.330-scrolled-insert; remember "some other prompt we sent"; ti_send x "/context"; rc=$?; refused H3 "scrolled, a different text recorded"
reset 2.1.330-scrolled-insert; remember "$VISIBLE and then more words"; ti_send x "/context"; rc=$?
refused H4 "scrolled, the visible text is inside ours but not its end"
reset 2.1.330-held-tall; remember "$TALL"; ti_send x "/context"; rc=$?
[ "$rc" = 0 ] && [ "$(head -1 "$KEYS")" = Enter ] && [ "$TI_HELD_SUBMITTED" = "$TALL" ] && ok "H5 a tall held prompt equal to ours: submitted" \
  || bad "H5 rc=$rc keys=[$(keys)] refused=[${TI_REFUSED:-}]"
reset 2.1.330-held-tall; remember "${TALL% at once.}"; ti_send x "/context"; rc=$?
refused H6 "unscrolled box = ours + 2 words (exact match only)"
reset 2.1.330-held-plus-draft; remember "$TALL"; ti_send x "/context"; rc=$?
refused H7 "ours cut and a person's words added"
reset 2.1.330-scrolled-insert; remember "$OURS_SCROLLED"; PANEID=""; ti_send x "/context"; rc=$?
refused H8 "pane id unreadable"
reset 2.1.330-scrolled-insert; remember "$OURS_SCROLLED"; ( unset TI_SENT_DIR TEAM_DIR; ti_send x "/context"; exit $? ); rc=$?
[ "$rc" = 1 ] && [ ! -s "$KEYS" ] && ok "H9 no sent-record dir (no TI_SENT_DIR, no TEAM_DIR): refused, no key" || bad "H9 rc=$rc keys=[$(keys)]"
reset 2.1.330-scrolled-insert; remember "$OURS_SCROLLED"; ENTER_SUBMITS=0; ti_send x "/context"; rc=$?
[ "$rc" = 1 ] && ! grep -q '^type:' "$KEYS" && [ "${TI_REFUSED:0:37}" = "a held prompt of ours was not seen su" ] \
  && ok "H10 the held prompt stays in the box after Enter: rc 1, ours not typed" || bad "H10 rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"

reset 2.1.330-insert-empty
for i in 1 2 3 4 5 6 7; do SCREEN="$EMPTY"; ti_send x "message   number $i" >/dev/null || bad "H11 send $i failed: $TI_REFUSED"; done
[ "$(wc -l < "$(sentlog)")" = 5 ] && [ "$(head -1 "$(sentlog)")" = "message number 3" ] && [ "$(tail -1 "$(sentlog)")" = "message number 7" ] \
  && ok "H11 the record keeps the last 5 texts, whitespace-squeezed" || bad "H11 log=[$(tr '\n' '|' < "$(sentlog)")]"
reset 2.1.330-insert-empty; PANEID="%9"; SCREEN="$EMPTY"; ti_send x "for pane nine" >/dev/null
[ -s "$T/sent/pane-9-4242.log" ] && [ ! -s "$T/sent/pane-7-4242.log" ] && ok "H12 the record is per pane" || bad "H12 $(ls "$T/sent")"

# The record is tied to the pane process, short texts are not recorded, a held submit re-checks the box before every
# further Enter, and a transcript line is not a scrolled box.
reset 2.1.330-scrolled-insert; remember "$OURS_SCROLLED"; PANEPID=5151; ti_send x "/context"; rc=$?
refused H13 "same pane id, another pane process (tmux restarted): the old record does not apply"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ti_send x "yes" >/dev/null
[ ! -s "$(sentlog)" ] && ok "H14 a text under 12 characters is not recorded" || bad "H14 log=[$(cat "$(sentlog)")]"
reset 2.1.330-scrolled-insert; remember "$OURS_SCROLLED"; ENTER_SUBMITS=draft; ti_send x "/context"; rc=$?
[ "$rc" = 1 ] && [ "$(keys)" = Enter ] && ok "H15 put back with a person's words after the first Enter: no second Enter" \
  || bad "H15 rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS=0; ti_send x "a prompt refused at the limit" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(tail -1 "$(sentlog)")" = "a prompt refused at the limit" ] && ok "H16 recorded once typed, even when its Enter is refused" \
  || bad "H16 rc=$rc log=[$(tr '\n' '|' < "$(sentlog)")]"
for scr in "transcript line|some output\n─── ↑ 3 more ───\n" "border high on the screen|─── ↑ 1 more ───\n  held words here\n────────\n  a\n  b\n  c\n  d\n" "no closing border|x\n─── ↑ 1 more ───\n  words at the very bottom\n"; do
  printf "${scr#*|}" > "$T/fake.raw"; SCREEN="$T/fake.raw"; _ti_scan x
  [ "$TI_HAS_BOX" = 0 ] && ok "H17 not a scrolled box: ${scr%%|*}" || bad "H17 ${scr%%|*}: box=$TI_HAS_BOX full=[$TI_FULL]"
done

# Without TI_HELD_OK (no usage limit known to the caller) a recorded text back in the box is a person's Up-recall or
# retype: refused before any key.
reset 2.1.330-held-tall; remember "$TALL"; TI_HELD_OK= ti_send x "/context"; rc=$?
refused H18 "a recorded text in the box, caller not at the usage limit (TI_HELD_OK unset)"
# A menu opening after an Enter stops the Enters (its default row would be picked). The menu screen here still
# shows our held text in the box under it, the case where the old loop pressed Enter again.
HELD1="a held prompt of ours, one row"
awk -v t="$HELD1" 'NR == 49 { print "❯\xc2\xa0" t; next } { print }' "$FX/menu-above-box.raw" > "$T/menu-held.raw"
awk -v t="$HELD1" 'index($0, "❯") { print "❯\xc2\xa0" t; next } { print }' "$EMPTY" > "$T/held1.raw"
reset 2.1.330-insert-empty; SCREEN="$T/held1.raw"; remember "$HELD1"; ENTER_SUBMITS=menuheld; ti_send x "/context"; rc=$?
[ "$rc" = 1 ] && [ "$(keys)" = Enter ] && ok "H19 held submit: a menu after the first Enter, no second Enter" || bad "H19 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS=menu; ti_send x "a plain prompt into a menu" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(grep -c '^Enter$' "$KEYS")" = 1 ] && ok "H20 plain submit: a menu after the Enter, no second Enter" || bad "H20 rc=$rc keys=[$(keys)]"

# ti_submit presses a further Enter only while the box still holds this send's own text. A person who types into the
# box between two Enters is never submitted.
enters() { grep -c '^Enter$' "$KEYS"; }
P1="a plain prompt the engine sends"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:$P1"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S1 ours still in the box after an Enter: the next Enter follows (TI_SUBMIT_TRIES=2)" || bad "S1 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:$P1 and a person's words"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ok "S2 ours with a person's words added after the Enter: no further Enter" || bad "S2 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:a draft a person typed"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ok "S3 a person's draft in the box after ours was taken: no further Enter" || bad "S3 rc=$rc keys=[$(keys)]"
[[ "$TI_REFUSED" == *"a draft a person typed"*"left alone"* ]] && ok "S3b the draft is left in the box and named" || bad "S3b refused=[$TI_REFUSED]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="file:$FX/2.1.330-held-plus-draft.raw"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ok "S4 a real screen with a person's text after the Enter: no further Enter" || bad "S4 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; TYPE_AS="[Pasted text #1 +3 lines]"; ENTER_SUBMITS="box:[Pasted text #1 +3 lines]"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S5 ours became a [Pasted text] marker and is still there after the first Enter: the next Enter follows" || bad "S5 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; TYPE_AS="[Pasted text #1 +3 lines]"; ENTER_SUBMITS="box:[Pasted text #1 +3 lines] typed"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ok "S6 the marker with a person's words after it: no further Enter" || bad "S6 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:/model "; ti_send x "/model" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S7 an autocomplete that only completed (/model plus a space): the next Enter follows" || bad "S7 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS=1; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(enters)" = 1 ] && ok "S8 the box empties after the first Enter: rc 0, one Enter" || bad "S8 rc=$rc keys=[$(keys)]"
reset 2.1.330-scrolled-insert; SCREEN="$EMPTY"; ENTER_SUBMITS="file:$FX/2.1.330-scrolled-insert.raw"; ti_send x "$OURS_SCROLLED" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S9 a scrolled box showing the end of ours: the next Enter follows" || bad "S9 rc=$rc keys=[$(keys)]"
reset 2.1.330-scrolled-insert; SCREEN="$EMPTY"; ENTER_SUBMITS="file:$FX/2.1.330-scrolled-insert.raw"; ti_send x "$P1, a text whose end is not on the screen" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ok "S10 a scrolled box showing another text: no further Enter" || bad "S10 rc=$rc keys=[$(keys)]"
# A person's words on a wrapped row, a person's paste, a word wrapped mid-word, the singular marker, a prefix leftover.
W1="the watchdog notice line one that is long enough to wrap over the eighty column box row"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="rows:the watchdog notice line one that is long enough to wrap over the eighty column|box row and my own words"; ti_send x "$W1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ! grep -q '^C-u$' "$KEYS" && [[ "$TI_REFUSED" == *"my own words"*"left alone"* ]] \
  && ok "S11 a person's words on the wrapped row of ours: no further Enter, not cleared, named" || bad "S11 rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:[Pasted text #2 +12 lines]"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ! grep -q '^C-u$' "$KEYS" && ok "S12 a [Pasted text] marker after a send that was typed, not pasted: a person's paste, no further Enter, not cleared" || bad "S12 rc=$rc keys=[$(keys)]"
A70=$(printf 'a%.0s' $(seq 1 70)); B30=$(printf 'b%.0s' $(seq 1 30)); LONGW="see the log at /x/$A70$B30 now"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="rows:see the log at /x/$A70|$B30 now"; ti_send x "$LONGW" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S13 a word longer than a row wraps mid-word (the scan adds a space): still ours, the next Enter follows" || bad "S13 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; TYPE_AS="[Pasted text #1 +1 line]"; ENTER_SUBMITS="box:[Pasted text #1 +1 line]"; ti_send x "$P1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ok "S14 the singular marker (+1 line) of ours: the next Enter follows" || bad "S14 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="rows:the watchdog notice line one that is long enough to wrap over the eighty column|box"; ti_send x "$W1" >/dev/null; rc=$?
[ "$rc" = 1 ] && grep -q '^C-u$' "$KEYS" && ok "S15 a leftover that is only a prefix of ours over two rows: cleared as before" || bad "S15 rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"

# Our long text typed into an empty box can become a [Pasted text] marker only after ti_type returned, even only after
# the first Enter. That marker is ours; a person's later paste is not.
L1="$(printf 'word %.0s' $(seq 1 60))"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTQ=("box:[Pasted text #1 +0 lines]" 1); ti_send x "$L1" >/dev/null; rc=$?
[ "$rc" = 0 ] && [ "$(enters)" = 2 ] && ok "D1 our long text shows as a marker only after the first Enter: the next Enter submits it" || bad "D1 rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; CU_EMPTIES=1; ENTER_SUBMITS="box:[Pasted text #1 +0 lines]"; ti_send x "$L1" >/dev/null; rc=$?
[ "$rc" = 1 ] && grep -q '^C-u$' "$KEYS" && ok "D1b our marker still in the box after every Enter: removed by the cleanup" || bad "D1b rc=$rc keys=[$(keys)] refused=[$TI_REFUSED]"
: > "$KEYS"; ENTER_SUBMITS=1; ti_send x "next notice from the engine" >/dev/null; rc=$?
[ "$rc" = 0 ] && [[ "$TI_REFUSED" != *"holds typed text"* ]] && ok "I1 the next send to that pane is not refused" || bad "I1 rc=$rc refused=[$TI_REFUSED]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; TYPE_AS="[Pasted text #1 +3 lines]"; ENTER_SUBMITS="box:[Pasted text #9 +40 lines]"; ti_send x "$L1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ! grep -q '^C-u$' "$KEYS" && ok "E1 ours was marker 1, the box then holds a person's marker 9: no further Enter, not cleared" || bad "E1 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTQ=("box:[Pasted text #1 +0 lines]" "box:[Pasted text #2 +40 lines]"); ti_send x "$L1" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 2 ] && ! grep -q '^C-u$' "$KEYS" && ok "E2 the first marker seen after typing is ours (1), a later marker 2 is a person's: no further Enter, not cleared" || bad "E2 rc=$rc keys=[$(keys)]"
reset 2.1.330-insert-empty; SCREEN="$EMPTY"; ENTER_SUBMITS="box:[Pasted text #1 +0 lines]"; ti_send x "try again" >/dev/null; rc=$?
[ "$rc" = 1 ] && [ "$(enters)" = 1 ] && ! grep -q '^C-u$' "$KEYS" && ok "E3 a short text cannot become a marker: a marker after it is a person's paste" || bad "E3 rc=$rc keys=[$(keys)]"

# Claude Code 2.1.337 at 80x24: a scrolled box whose path wraps mid-word (the scan joins it with a space), put back by
# the usage limit, is still recognised as ours; a recorded text one word longer is not.
TXT="$(cat "$FX/2.1.337-80x24-scrolled-midword.txt")"
reset 2.1.337-80x24-scrolled-midword; remember "$TXT"; _ti_scan x
_ti_held_is_ours x "$TI_FULL" "$TI_SCROLLED" && ok "M1 a held scrolled box with a mid-word wrap is our own text" \
  || bad "M1 not recognised: scrolled=$TI_SCROLLED full=[${TI_FULL:0:60}]"
reset 2.1.337-80x24-scrolled-midword; remember "$TXT please"; _ti_scan x
_ti_held_is_ours x "$TI_FULL" 0 && bad "M2 a recorded text with one more word matched the box" \
  || ok "M2 a recorded text that differs by one word is not the box's text"

echo "tmux-input-held-prompt: scratch left for the TMPDIR cleaner: $T"
[ "$fail" = 0 ] && echo "tmux-input-held-prompt.test: PASS ($n)" || { echo "tmux-input-held-prompt.test: FAIL"; exit 1; }
