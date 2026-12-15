# shellcheck shell=bash
# tmux-input.sh: type into a Claude Code input box through tmux and OBSERVE each step. The sourcing script defines
# ti_tmux <tmux args...> (its own socket).
#
# Measured on real claude 2.1.312 panes, vim mode (bin/tests/fixtures/tmux-input/*.raw, 2026-11-02):
# - The box is the row that starts at column 0 with `❯` + U+00A0 (NOT a space), directly under a `─` separator.
#   Menu cursor rows (`   ❯ 2. Opus`, ` ❯ Yes, I trust`) and autocomplete rows are indented; scrollback has no separator
#   directly above. A picker such as /model replaces the box entirely.
# - An empty box shows a placeholder in dim (ESC[2m) right after the mark: `Try "..."`, `Press up to edit queued
#   messages`. Typed text carries no SGR.
# - INSERT shows "-- INSERT --" in the footer under the box (also while a turn runs); NORMAL and non-vim show none. In
#   NORMAL, typed text is read as commands: "try again" arrived as "gain", "/usage" as "age".
# - A menu or picker ends with a key-footer row that starts with its key and offers Esc: ` Enter to confirm · Esc to
#   cancel`, `   Enter to set as default · s to use this session only · Esc to cancel`. It sits on the row just above
#   the box separator, under an indented `❯` cursor row, or, when a picker or dialog (/model, /usage, the trust prompt)
#   has replaced the box, among the last rows of the screen (/usage ends in a bare `Esc to cancel`).
# - Dialogs with no box and other footers: /config `Type to filter · ... · Esc to clear`, /permissions `←/→ to switch ·
#   ↓ to select · Esc to cancel`, /resume `Ctrl+A to show all projects · ... · Esc to cancel`. /usage can show for a
#   moment with no footer drawn yet. tmux reports pane_current_command=claude for a claude pane.
TI_KEY_PAUSE="${TI_KEY_PAUSE:-0.3}"
TI_SETTLE_TRIES="${TI_SETTLE_TRIES:-10}"   # polls, TI_KEY_PAUSE apart, for typed text to appear in the box
TI_SUBMIT_TRIES="${TI_SUBMIT_TRIES:-4}"    # Enter presses before giving up
TI_SUBMIT_WAIT="${TI_SUBMIT_WAIT:-1}"      # seconds after each Enter before reading the box

_ti_key() { ti_tmux send-keys -t "$1" "$2" 2>/dev/null; local rc=$?; sleep "$TI_KEY_PAUSE"; return $rc; }

# _ti_scan <target>: read the screen once. Sets TI_HAS_BOX (0/1), TI_TEXT (box text, "" for empty or placeholder),
# TI_INSERT (0/1), TI_MENU (0/1), TI_SCROLLED (1: the box scrolled, TI_TEXT is only its visible end), TI_FULL (every
# visible row of the box text, whitespace-squeezed; TI_TEXT is the prompt row only). Exit 3 when the capture fails.
_ti_scan() {
  local cap out
  TI_HAS_BOX=0; TI_TEXT=""; TI_INSERT=0; TI_MENU=0; TI_SCROLLED=0; TI_FULL=""
  cap="$(ti_tmux capture-pane -e -p -t "$1" 2>/dev/null)" || return 3
  out="$(printf '%s\n' "$cap" | sed $'s/\xc2\xa0/ /g' | awk '
    function footer(s) { return s ~ /^[[:space:]]*(Enter|Esc) to / && s ~ /Esc to cancel/ }
    function plain(s) { gsub(/\033\][^\033]*\033\\/, "", s); gsub(/\033\[[0-9;:?]*[A-Za-z]/, "", s); return s }
    { raw[NR] = $0; p[NR] = plain($0); if (p[NR] !~ /^[[:space:]]*$/) nb[++n] = NR }
    END {
      box = 0
      for (i = NR; i > 1; i--) if (p[i] ~ /^❯( |$)/ && p[i-1] ~ /^[[:space:]]*─/) { box = i; break }
      # Claude Code 2.1.330: text taller than the box scrolls, the top border reads `─── ↑ N more ───` and the `❯` row is
      # off screen. Only the bottom of the text shows, so it is returned whitespace-squeezed and marked scrolled. It
      # counts only as the box at the foot of the screen: text, a closing border, then at most 3 footer rows.
      if (!box) for (i = NR; i > 1; i--) if (p[i] ~ /^─+ ↑ [0-9]+ more ─*[[:space:]]*$/) {
        t = ""
        for (j = i + 1; j <= NR && p[j] !~ /^[[:space:]]*─/; j++) { s = p[j]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); t = t (t == "" ? "" : " ") s }
        gsub(/[[:space:]]+/, " ", t); sub(/^ /, "", t); sub(/ $/, "", t)
        c = 0; for (k = j + 1; k <= NR; k++) if (p[k] !~ /^[[:space:]]*$/) c++
        if (j > NR || c > 3 || t == "") break
        ins = 0; for (k = j + 1; k <= NR; k++) if (p[k] ~ /-- INSERT --/) ins = 1
        menu = 0
        for (k = i - 1; k > 0; k--) if (p[k] !~ /^[[:space:]]*$/) break
        if (k > 0 && footer(p[k]))
          for (m = k - 1; m > 0 && m > k - 15 && p[m] !~ /^[[:space:]]*─/; m--) if (p[m] ~ /^[[:space:]]+❯ /) { menu = 1; break }
        printf "1\n%d\n%d\n1\n%s\n%s\n", ins, menu, t, t
        exit
      }
      if (box) {
        t = p[box]; sub(/^❯ ?/, "", t); sub(/[[:space:]]+$/, "", t)
        r = raw[box]; k = index(r, "❯"); r = substr(r, k + length("❯")); sub(/^ /, "", r)
        if (r ~ /^\033\[2m/) t = ""
        if (t ~ /^Try "/ || t == "Press up to edit queued messages") t = ""
        f = t
        if (t != "") for (j = box + 1; j <= NR && p[j] !~ /^[[:space:]]*─/; j++) { s = p[j]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", s); if (s != "") f = f " " s }
        gsub(/[[:space:]]+/, " ", f)
        ins = 0; for (i = box + 1; i <= NR; i++) if (p[i] ~ /-- INSERT --/) ins = 1
        # With a box on screen, a menu is a footer on the row just above the box separator AND an indented `❯` cursor row
        # above it in the same block: bash output can end in a line shaped like a footer, but has no cursor row.
        menu = 0
        for (i = box - 2; i > 0; i--) if (p[i] !~ /^[[:space:]]*$/) break
        if (i > 0 && footer(p[i]))
          for (j = i - 1; j > 0 && j > i - 15 && p[j] !~ /^[[:space:]]*─/; j--) if (p[j] ~ /^[[:space:]]+❯ /) { menu = 1; break }
        printf "1\n%d\n%d\n0\n%s\n%s\n", ins, menu, f, t
      } else {
        # With no box the bottom rows belong to the dialog, so any key hint offering Esc marks one.
        menu = 0
        for (j = n; j > 0 && j > n - 3; j--) if (p[nb[j]] ~ /Esc to /) menu = 1
        printf "0\n0\n%d\n0\n\n\n", menu
      }
    }')"
  { read -r TI_HAS_BOX; read -r TI_INSERT; read -r TI_MENU; read -r TI_SCROLLED; IFS= read -r TI_FULL; IFS= read -r TI_TEXT; } <<<"$out"
  return 0
}

# Prints the box text (empty for an empty box). Exit 1: no box, so the state is unknown; 3: capture failed.
ti_input_line() {
  _ti_scan "$1" || return 3
  [ "$TI_HAS_BOX" = 1 ] || return 1
  printf '%s' "$TI_TEXT"
}
ti_shows_insert() { _ti_scan "$1" && [ "$TI_INSERT" = 1 ]; }
# A menu or picker takes Enter and digits as answers. Exit 0 when one is on screen.
ti_menu_open() { _ti_scan "$1" && [ "$TI_MENU" = 1 ]; }

# Put the box in INSERT (vim) or leave it as it is (non-vim), its text unchanged. Exit 0 ready to type, 1 not seen
# ready, 2 no box (nothing was sent). `A` appends at the end in NORMAL and is a literal in non-vim, removed again.
ti_force_insert() {
  local t="$1" before after
  _ti_scan "$t" || return 1
  [ "$TI_HAS_BOX" = 1 ] || return 2
  [ "$TI_MENU" = 1 ] && return 1
  [ "$TI_INSERT" = 1 ] && return 0
  before="$TI_TEXT"
  _ti_key "$t" A || return 1
  _ti_scan "$t" || return 1
  [ "$TI_INSERT" = 1 ] && [ "$TI_TEXT" = "$before" ] && return 0
  after="$TI_TEXT"
  if [ "$after" = "${before}A" ]; then
    _ti_key "$t" BSpace || return 1
    after="$(ti_input_line "$t")" || return 1
  fi
  [ "$after" = "$before" ]
}

# Empty the box; call after ti_force_insert. Exit 0 only when seen empty. TI_DISCARDED holds the text that was there,
# so the caller can log what it threw away.
ti_clear() {
  local t="$1" box
  box="$(ti_input_line "$t")" || return 1
  [ -z "$box" ] && return 0
  TI_DISCARDED="$box"
  _ti_key "$t" C-u
  box="$(ti_input_line "$t")" || return 1
  [ -z "$box" ] && return 0
  # `cc` clears the whole line in vim where C-u only kills back to the cursor, and leaves INSERT on.
  if ti_shows_insert "$t"; then
    _ti_key "$t" Escape; _ti_key "$t" c; _ti_key "$t" c
    box="$(ti_input_line "$t")" || return 1
  fi
  [ -z "$box" ]
}

# Type <text> after what the box holds and wait until the box shows exactly that (a pasted block for a long text).
# A stray prefix or a mangled text is a failure.
ti_type() {
  local t="$1" text="$2" before box want i=0
  TI_TYPED_PASTED=0; TI_TYPED_MARK=""; TI_PASTE_MAYBE=0
  before="$(ti_input_line "$t")" || return 1
  # Typed into an empty box, a text with a newline or over 40 characters may become a [Pasted text] marker after ti_type
  # returned (on the prefix branch below), even only after the first Enter.
  if [ -z "$before" ] && { [ "${#text}" -gt 40 ] || [[ "$text" == *$'\n'* ]]; }; then TI_PASTE_MAYBE=1; fi
  ti_tmux send-keys -t "$t" -l "$text" 2>/dev/null || return 1
  want="$before$text"
  while [ "$i" -lt "$TI_SETTLE_TRIES" ]; do
    sleep "$TI_KEY_PAUSE"
    _ti_scan "$t" && [ "$TI_HAS_BOX" = 1 ] || return 1
    box="$TI_TEXT"
    [ "$box" = "$want" ] && return 0
    # A scrolled box (2.1.330) shows only the end of the text. A word longer than the room left on a row (a path)
    # wraps mid-word and the scan puts a space there, so the end is compared without whitespace, as _ti_box_is_text
    # does. Measured on 2.1.337, 80x24: a re-brief of about 800 bytes showed a path as ".../tasks/a-long-na me.md",
    # ti_type matched none of its ten polls and the re-brief was given up with the role cleared and empty.
    if [ "$TI_SCROLLED" = 1 ] && [ "${#box}" -ge 40 ]; then
      case "$(_ti_nows "$want")" in *"$(_ti_nows "$box")") return 0 ;; esac
    fi
    # A text that wraps continues on rows without the prompt mark, so only its start is on the prompt row.
    if [ "${#want}" -gt 40 ]; then case "$box" in "${want:0:40}"*) return 0 ;; esac; fi
    case "$box" in "$before"'[Pasted text'*) TI_TYPED_PASTED=1
      [[ "$box" =~ ^\[Pasted\ text\ \#([0-9]+) ]] && TI_TYPED_MARK="${BASH_REMATCH[1]}"; return 0 ;; esac
    i=$((i + 1))
  done
  return 1
}

_ti_nows() { printf '%s' "$1" | tr -d '[:space:]'; }
# _ti_is_marker <box>: the bare [Pasted text] marker Claude Code shows for a pasted block, accepted only as this send's
# own: the number ti_type saw (TI_TYPED_MARK), so a person's later paste (a higher number) is never ours. When ti_type
# returned before any marker showed and the text could become one (TI_PASTE_MAYBE), the first marker seen after typing
# is taken as ours and its number kept: a person's paste can only come after it. Not covered: ours
# submitted by the first Enter and a person's paste shown before the next scan (one TI_SUBMIT_WAIT), on that branch only.
_ti_is_marker() {
  [[ "$1" =~ ^\[Pasted\ text\ \#([0-9]+)(\ \+[0-9]+\ lines?)?\]$ ]] || return 1
  if [ -n "${TI_TYPED_MARK:-}" ]; then [ "${BASH_REMATCH[1]}" = "$TI_TYPED_MARK" ]; return; fi
  [ "${TI_PASTE_MAYBE:-0}" = 1 ] || return 1
  TI_TYPED_MARK="${BASH_REMATCH[1]}"
}
# _ti_box_is_text <text>: 0 when the box just scanned (every row, TI_FULL) holds only <text>: the same characters
# (whitespace is ignored: a word longer than a row wraps mid-word and the scan adds a space there), the bare
# [Pasted text] marker of this send, or, scrolled, the visible end (40 characters or more) of it. Text a person typed
# into the box, alone or after ours, fails. Not seen: words a person puts above the visible end of a scrolled box.
_ti_box_is_text() {
  local box want; box="$(_ti_squeeze "$TI_FULL")"; want="$(_ti_squeeze "$1")"
  [ -n "$box" ] || return 1
  [ "$(_ti_nows "$box")" = "$(_ti_nows "$want")" ] && return 0
  _ti_is_marker "$box" && return 0
  [ "$TI_SCROLLED" = 1 ] && [ "${#box}" -ge 40 ] && [[ "$(_ti_nows "$want")" == *"$(_ti_nows "$box")" ]] && return 0
  return 1
}

# ti_submit <target> <text>: press Enter until the box is empty or gone (a dialog the text opened replaces it). Exit 1
# if it never is. A box that still holds only <text> (a pasted block's first Enter, an autocomplete that only
# completed) gets another Enter; none follows once the box is empty or gone, so a dialog the text opened never receives
# one, and none follows once the box holds anything else: a person who typed into the box between two Enters is
# never submitted.
ti_submit() {
  local t="$1" text="$2" i=0
  while [ "$i" -lt "$TI_SUBMIT_TRIES" ]; do
    ti_tmux send-keys -t "$t" Enter 2>/dev/null || return 1
    sleep "$TI_SUBMIT_WAIT"
    _ti_scan "$t" || return 1
    [ "$TI_MENU" = 1 ] && return 1   # a menu opened: Enter would pick its default row
    [ "$TI_HAS_BOX" = 0 ] && return 0
    [ -z "$TI_TEXT" ] && return 0
    _ti_box_is_text "$text" || return 1
    i=$((i + 1))
  done
  return 1
}

# A pane with no box is typed into blind only when it is positively a shell: tmux reports a shell as its current
# command and its first process is not claude. Anything else, unreadable included, is refused: a claude dialog whose
# footer is not drawn yet must never get text and Enter (on /resume, Enter resumes another session).
_ti_pane_is_shell() {
  local cmd="" pid=""
  read -r cmd pid < <(ti_tmux display-message -p -t "$1" '#{pane_current_command} #{pane_pid}' 2>/dev/null)
  case "$cmd" in bash|sh|dash|zsh|ksh|mksh|fish|tcsh) ;; *) return 1 ;; esac
  [ -n "$pid" ] && [ "$(cat "/proc/$pid/comm" 2>/dev/null)" = claude ] && return 1
  return 0
}

# _ti_submit_held <target>: like ti_submit, but before every further Enter the box must still hold a text of ours: a
# human who starts typing while the prompt is refused and put back is never submitted.
_ti_submit_held() {
  local t="$1" i=0
  while [ "$i" -lt "$TI_SUBMIT_TRIES" ]; do
    ti_tmux send-keys -t "$t" Enter 2>/dev/null || return 1
    sleep "$TI_SUBMIT_WAIT"
    _ti_scan "$t" || return 1
    [ "$TI_MENU" = 1 ] && return 1
    [ "$TI_HAS_BOX" = 0 ] && return 0
    [ -z "$TI_TEXT" ] && return 0
    _ti_held_is_ours "$t" "$TI_FULL" "$TI_SCROLLED" || return 1
    i=$((i + 1))
  done
  return 1
}

_ti_squeeze() { printf '%s' "$1" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//'; }

# The texts this engine submitted to a pane, newest last (at most 5), kept per tmux pane id. Claude Code 2.1.330 puts a
# prompt refused at the usage limit back into the box; ti_send submits such a held prompt only when it is one of these.
_ti_sent_file() {
  local d="${TI_SENT_DIR:-${TEAM_DIR:+$TEAM_DIR/health/ti-sent}}" id
  [ -n "$d" ] || return 1
  # The pane's process id with its tmux id: a pane id reused after a tmux restart starts an empty record.
  id="$(ti_tmux display-message -p -t "$1" '#{pane_id} #{pane_pid}' 2>/dev/null)"
  [[ "$id" =~ ^%([0-9]+)\ ([0-9]+)$ ]] || return 1
  mkdir -p "$d" 2>/dev/null || return 1
  printf '%s/pane-%s-%s.log' "$d" "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
}
_ti_record_sent() {
  local f; [ "${#2}" -ge 12 ] || return 0   # a short reply ("y", "1") could equal a human's draft
  f="$(_ti_sent_file "$1")" || return 0
  { [ -f "$f" ] && tail -n 4 "$f"; _ti_squeeze "$2"; echo; } > "$f.tmp.$$" 2>/dev/null && mv -f "$f.tmp.$$" "$f" 2>/dev/null
  return 0
}
# _ti_held_is_ours <target> <full box text> <scrolled>: 0 when the box holds exactly a text this engine submitted to the
# pane, or, scrolled, the visible end (40 characters or more) of one. A draft, or ours with a human's words added, fails.
_ti_held_is_ours() {
  local f box line; f="$(_ti_sent_file "$1")" || return 1
  [ -s "$f" ] || return 1
  box="$(_ti_squeeze "$2")"; [ -n "$box" ] || return 1
  # Compared without whitespace: a word wrapped mid-word gets a space from the scan (see ti_type).
  local nbox; nbox="$(_ti_nows "$box")"
  while IFS= read -r line; do
    [ "$(_ti_nows "$line")" = "$nbox" ] && return 0
    [ "$3" = 1 ] && [ "${#box}" -ge 40 ] && [[ "$(_ti_nows "$line")" == *"$nbox" ]] && return 0
  done < "$f"
  return 1
}

# _ti_scrolled_draft <target>: 0 when the box just scanned is scrolled and what it shows is not the end of a text this
# engine sent to the pane (_ti_held_is_ours). Sets TI_REFUSED. A scrolled box shows only its last rows, so a caller that
# clears it cannot even log what it deletes, and only a long text gets there: a person's draft, or a prompt of ours.
_ti_scrolled_draft() {
  [ "$TI_SCROLLED" = 1 ] && ! _ti_held_is_ours "$1" "$TI_FULL" 1 || return 1
  TI_REFUSED="the box holds typed text, more than it shows: $TI_TEXT"
}

# ti_send <target> <text> [clear]: force INSERT, empty the box if asked, type, confirm, submit. Without clear, a box that
# holds text (a human's draft; the dim placeholder does not count) is refused before any key: a daemon never appends to,
# submits or deletes it. With clear, a scrolled box that holds a person's text is refused too (_ti_scrolled_draft).
# TI_REFUSED says why a send was refused; TI_DISCARDED is the text a clear threw away. Exit 0 only when the
# text was seen in the box and then seen gone; 1 failed or refused (a menu or picker open, a mode or text not as
# expected, or no box in a pane that is not positively a shell); 2 no box in a shell pane, nothing sent (the caller
# decides whether to type blind). With clear, a failure
# empties the box again, so a mangled text is not left for the next sender to append to.
ti_send() {
  local t="$1" text="$2" clear="${3:-}" rc
  TI_REFUSED=""; TI_DISCARDED=""
  _ti_scan "$t" || { TI_REFUSED="screen capture failed"; return 1; }
  [ "$TI_MENU" = 1 ] && { TI_REFUSED="a menu or dialog is open"; return 1; }
  if [ "$TI_HAS_BOX" != 1 ]; then
    _ti_pane_is_shell "$t" && return 2
    TI_REFUSED="no input box on a claude pane"; return 1
  fi
  TI_HELD_SUBMITTED=""
  [ -n "$clear" ] && _ti_scrolled_draft "$t" && return 1
  if [ -z "$clear" ] && [ -n "$TI_TEXT" ]; then
    # Only a caller that knows the role is (or just was) at the usage limit sets TI_HELD_OK=1: a recorded text back in
    # the box for any other reason (Up-recall, retyped) is a person's, and was already accepted once.
    { [ "${TI_HELD_OK:-}" = 1 ] && _ti_held_is_ours "$t" "$TI_FULL" "$TI_SCROLLED"; } \
      || { TI_REFUSED="the box holds typed text: $TI_TEXT"; return 1; }
    # Our own prompt, put back by Claude Code (2.1.330 at the usage limit): submit it as it stands, then send ours.
    local held="$TI_FULL"
    _ti_submit_held "$t" || { TI_REFUSED="a held prompt of ours was not seen submitted: $held"; return 1; }
    TI_HELD_SUBMITTED="$held"
  fi
  ti_force_insert "$t"; rc=$?
  [ "$rc" = 0 ] || { TI_REFUSED="INSERT not reached"; return 1; }
  if [ -n "$clear" ]; then
    _ti_scrolled_draft "$t" && return 1   # as scanned by ti_force_insert: a person may have pasted since the first scan
    ti_clear "$t" || { TI_REFUSED="box not seen empty"; return 1; }
  else
    # Read again: a human may have started typing since the first scan.
    TI_TEXT="$(ti_input_line "$t")" || { TI_REFUSED="box unreadable"; return 1; }
    [ -z "$TI_TEXT" ] || { TI_REFUSED="the box holds typed text: $TI_TEXT"; return 1; }
  fi
  # Recorded once seen typed, before the Enter that the usage limit may refuse and put back.
  if ti_type "$t" "$text" && _ti_record_sent "$t" "$text" && ti_submit "$t" "$text"; then return 0; fi
  TI_REFUSED="text not seen typed and submitted"
  # The box was seen empty before typing, so a leftover that can only be this send's own text (a prefix of it, or the
  # bare [Pasted text] marker of it) is removed. Anything else may hold keys a human typed during the send: it is left
  # alone and named in TI_REFUSED for the caller's log. Every row of the box is compared (TI_FULL), not only the prompt
  # row: a person's words on a wrapped row are not ours.
  local left kept="$TI_DISCARDED" nows tnows
  left="$(ti_input_line "$t")" || return 1
  [ -z "$left" ] && return 1
  left="$(_ti_squeeze "$TI_FULL")"; nows="$(_ti_nows "$left")"; tnows="$(_ti_nows "$text")"
  [ -n "$nows" ] || return 1
  if [ "$tnows" != "${tnows#"$nows"}" ] || _ti_is_marker "$left" \
     || { [ "$TI_SCROLLED" = 1 ] && [ "${#left}" -ge 12 ] && [[ "$tnows" == *"$nows" ]]; }; then
    ! ti_menu_open "$t" && ti_force_insert "$t" && ti_clear "$t"
    TI_DISCARDED="$kept"
  else
    TI_REFUSED="$TI_REFUSED; the box now holds [$left], not only this send's text: left alone"
  fi
  return 1
}
