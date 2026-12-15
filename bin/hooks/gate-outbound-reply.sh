#!/usr/bin/env bash
# PreToolUse on the ms365 send tools (teams_chat_send, teams_chat_reply,
# teams_channel_send, teams_channel_reply, mail_send, mail_reply, mail_forward):
# rules 13 and 14 as a GATE, not a reminder. Exit 2 blocks the send and hands the
# reason to the model. A forward is gated like a send: its to/cc by check 0b, its
# own text by checks 1 and 2.
#
# WHY (2026-09-11 08:19-08:27 CEST, a manager's chat). Four outbound messages in eight
# minutes: a credential quoted from a document (401), "Quick question: did you visit
# the gate URL first?" (she had), a half-verified fix, then "will follow up in a few
# minutes". A rule in a memory file was read that morning and still not applied. A
# gate cannot be skimmed.
#
# Three checks on the outgoing body (HTML tags stripped):
#   1. CREDENTIAL FRESHNESS. Every environment-gate value and every shared-login
#      password in the body (patterns GATE_URL_RE and GATE_LOGIN_RE from
#      $DEPLOY_DIR/gate-outbound.conf (default local/) or config/gate-outbound.conf; no patterns = no
#      check) must appear in $TEAM_DIR/health/env-logins.json, written by the
#      deployment's login probe, with verified_at inside GATE_CRED_MAX_AGE_SEC
#      (default 900). Anything else is a quote from a document, and blocked.
#   2. NO HOLLOW OR DEFLECTING REPLIES. A body that asks the requester to re-check a
#      step the team can test ("did you visit", "have you tried", "make sure you") is
#      blocked outright. A body that promises later work ("will follow up", "in a few
#      minutes", "checking now", "let me check", "I'll get back") is blocked unless it
#      also names a clock time (HH:MM) by which the answer arrives.
#   3. ONE MESSAGE PER REPLY. A second send to the same chat or channel within
#      GATE_SEND_MIN_GAP_SEC (default 60) is blocked: merge it into one message.
#      State: $TEAM_DIR/health/outbound-last-send.<key>. The refusal tells the sender to
#      edit the earlier message only for wording. A correction or an answer goes as a new
#      message: an edit raises no notification, so a reader who has already read the
#      message keeps the old version (measured over a week of corrections: six of fourteen
#      went as edits, and a wrong claim corrected by an edit stood 9 h 53 min).
# FAIL CLOSED. The python parts (the parse, the recipient list, the credential check) run from
# bin/lib/gate_outbound_reply.py through hook_py (bin/lib/hook-py.sh): a crash, a timeout, input
# they cannot read, or a missing or cut-short file refuses the send. Before, each was an inline
# `python3 -c` whose failure gave empty fields, and the send went out unchecked.
# Env: GATE_OUTBOUND_REPLY_DISABLED=1 skips everything (tests of other gates only).
. "$(dirname "$0")/hooks-common.sh"
input="$(cat)"   # read stdin before any early exit, or the caller gets a broken pipe
[ "${GATE_OUTBOUND_REPLY_DISABLED:-0}" = 1 ] && exit 0
. "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null \
  || { echo "BLOCKED (outbound gate): bin/lib/hook-py.sh is missing; refused (fail closed)." >&2; exit 2; }
_ogr_lib="$(dirname "$0")/../lib/gate_outbound_reply.py"
# Deployment patterns (python regexes with one capture group): which strings in a
# body are an environment-gate value and which are a shared-login password.
# The environment wins over the conf (tests set their own patterns).
_env_url="${GATE_URL_RE-}"; _env_login="${GATE_LOGIN_RE-}"
for _c in "$_repo/${DEPLOY_DIR:-local}/gate-outbound.conf" "$_repo/config/gate-outbound.conf"; do
  if [ -r "$_c" ]; then . "$_c"; break; fi
done
[ -n "$_env_url" ] && GATE_URL_RE="$_env_url"; [ -n "$_env_login" ] && GATE_LOGIN_RE="$_env_login"
export GATE_URL_RE="${GATE_URL_RE:-}" GATE_LOGIN_RE="${GATE_LOGIN_RE:-}"
max_age="${GATE_CRED_MAX_AGE_SEC:-900}"
min_gap="${GATE_SEND_MIN_GAP_SEC:-60}"
logins="$_td/health/env-logins.json"
state_dir="$_td/health"

# --- parse the tool call --------------------------------------------------------
# One parse, read once here where a failure can refuse: six lines (tool name, state key, gate values, passwords,
# the text, an end line). A text python cannot print (a lone surrogate) refuses; it used to read as empty and skip
# checks 2 and 3.
parsed="$(printf '%s' "$input" | hook_py "outbound gate" 10 "$_ogr_lib" parse)" || exit 2
mapfile -t _pf <<<"$parsed"
if [ "${#_pf[@]}" != 6 ] || [ "${_pf[5]}" != "end of fields" ]; then
  echo "BLOCKED (outbound gate): the parse gave ${#_pf[@]} lines, not the six fields; refused (fail closed)." >&2; exit 2
fi
tool="${_pf[0]}"; key="${_pf[1]}"; gates="${_pf[2]}"; pws="${_pf[3]}"; txt="${_pf[4]}"

block() { printf '%s\n' "$1" >&2; printf '%s\n' "$1"; exit 2; }

# --- 0a. the right tool for the id (measured 2026-09-11) -------------------------
# teams_chat_reply returns 404 on every chat here (Graph has no reply-to-message API
# for chats); a channel id (@thread.tacv2) needs the teams_channel_* tools with
# team_id; a chat id (@thread.v2, @unq.gbl.spaces) needs teams_chat_send. A wrong
# tool cost a ten-minute delay (10:06 on 2026-09-11), so it is refused up front.
case "$tool" in
  *teams_chat_reply)
    block "TOOL (gate): teams_chat_reply does not work on chats (Graph has no reply-to-message API for chats; measured 404 on 2026-09-11). Use teams_chat_send for a group chat, or teams_channel_reply (message_id = the thread root) for a channel." ;;
  *teams_chat_send)
    case "$key" in *_thread_tacv2*) block "TOOL (gate): this id is a CHANNEL (@thread.tacv2). Use teams_channel_reply (team_id, channel_id, message_id = the thread root) or teams_channel_send." ;; esac ;;
  *teams_channel_send|*teams_channel_reply)
    case "$key" in *_thread_v2*|*_unq_gbl_spaces*) block "TOOL (gate): this id is a chat, not a channel. Use teams_chat_send with chat_id." ;; esac ;;
esac

# --- 0b. recipient allow-list (rule 10: the operator's recipient list) -------------
# Every chat_id, channel_id and mail address of the call must match a line of the
# allow-list file (exact id, or *@domain for mail). A missing file blocks everything:
# the list is the permission. Path: $OUTBOUND_ALLOWLIST, else the deployment directory ($DEPLOY_DIR, default local/),
# else config/ (the engine default).
allow="${OUTBOUND_ALLOWLIST:-}"
[ -n "$allow" ] || { [ -r "$_repo/${DEPLOY_DIR:-local}/outbound-allowlist.txt" ] && allow="$_repo/${DEPLOY_DIR:-local}/outbound-allowlist.txt" || allow="$_repo/config/outbound-allowlist.txt"; }
# A recipient the lib cannot read as an address is refused there (RULE 10), never dropped from the list.
targets="$(printf '%s' "$input" | hook_py "outbound gate" 10 "$_ogr_lib" targets)" || exit 2
if [ -n "$targets" ]; then
  [ -r "$allow" ] || block "RULE 10 (gate): the recipient allow-list $allow is missing; nothing can be sent until it exists (one id or *@domain per line; creating it is an operator decision)."
  while IFS= read -r tgt; do
    [ -n "$tgt" ] || continue
    ok=0
    while IFS= read -r line; do
      pat="${line%%#*}"; pat="${pat//[[:space:]]/}"; [ -n "$pat" ] || continue
      # A mail target is lowercased by the lib; compare a mail entry the same way. Chat and
      # channel ids (they contain ':') stay exact.
      case "$tgt" in *:*) ;; *) pat="${pat,,}" ;; esac
      case "$pat" in
        \*@*) [[ "$tgt" == *"@${pat#\*@}" ]] && { ok=1; break; } ;;
        *)    [ "$tgt" = "$pat" ] && { ok=1; break; } ;;
      esac
    done < "$allow"
    [ "$ok" = 1 ] || block "RULE 10 (gate): '$tgt' is not in the recipient allow-list ${allow#$_repo/} (the operator decides who the team may write to). If the operator decided otherwise, add the line there with the date and the words; do not send around the list."
  done <<< "$targets"
fi
# An empty body skips the body checks below, never the recipient check above: a
# forward with no text of its own still delivers the forwarded mail.
[ -n "$txt" ] || exit 0

# --- 1. credential freshness ----------------------------------------------------
if [ -n "$gates$pws" ]; then
  verdict="$(GATES="$gates" PWS="$pws" LOGINS="$logins" MAX_AGE="$max_age" hook_py "outbound gate" 10 "$_ogr_lib" credentials </dev/null)" || exit 2
  if [ -n "$verdict" ]; then
    block "RULE 13 (gate): this message quotes a credential that was not measured in the last $((max_age / 60)) minutes: $verdict. Run bin/checks/env-login-probe.sh <dev|preprod> now and quote ONLY what it prints (it records what it verified in health/env-logins.json). A document is a candidate list, not the answer."
  fi
fi

# --- 2. hollow or deflecting replies --------------------------------------------
low="$(printf '%s' "$txt" | tr '[:upper:]' '[:lower:]')"
if printf '%s' "$low" | grep -qE "did you (visit|open|try|click|use|go|log)|have you (tried|visited|opened|checked)|make sure you|can you (try|check|confirm) (again|the|that|whether|if)|could you (try|check|confirm)"; then
  block "RULE 13 (gate): this message asks the requester to re-check a step you can test yourself (curl the gate for Set-Cookie, POST the login and read the status). Test it, then send the verified answer in one message."
fi
if printf '%s' "$low" | grep -qE "will follow up|follow up in|in a few minutes|checking now|let me check|i'?ll get back|give me a (few|couple|moment)|one moment|checking from|looking into (it|this)|working on it"; then
  if ! printf '%s' "$txt" | grep -qE "\b([01]?[0-9]|2[0-3]):[0-5][0-9]\b"; then
    block "RULE 14 (gate): this message promises later work without a time. Either send the verified answer, or one line that says what is being checked and the clock time (HH:MM) by which the answer arrives, with that check already running."
  fi
fi

# --- 3. one message per reply ---------------------------------------------------
# The timestamp of the last SUCCESSFUL send is written by the PostToolUse hook
# bin/hooks/record-outbound-send.sh, never here: on 2026-09-11 10:06 a reply attempted
# with the wrong tool (teams_chat_reply on a channel, 404) was counted as a send, the
# real reply was blocked twice, and the requester waited nine minutes for the acknowledgement.
case "$tool" in
  *teams_chat_send|*teams_chat_reply|*teams_channel_send|*teams_channel_reply)
    if [ -n "$key" ]; then
      f="$state_dir/outbound-last-send.$key"; now=$(date +%s)
      last=$(cat "$f" 2>/dev/null || echo 0); case "$last" in ''|*[!0-9]*) last=0;; esac
      if [ $((now - last)) -lt "$min_gap" ]; then
        block "RULE 14 (gate): you sent a message to this chat $((now - last)) seconds ago. One reply per request, as one message. If this only fixes wording the reader does not have to act on, edit the earlier message. If it IS the answer, or changes what they must do, wait for the ${min_gap}s gap and send it as a NEW message (an edit raises no notification, so whoever already read the old one never sees the change), then mark the old one Superseded."
      fi
    fi ;;
esac
exit 0
