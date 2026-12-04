#!/usr/bin/env bash
# SessionStart (startup|resume|clear|compact) and UserPromptSubmit hook.
# Why: a rule that lives only in the conversation is gone at the next compaction. This prints the rules card at every
# session start and after every compaction or /clear.
# - SessionStart prints the bus reminder (after a compaction or /clear) and the card, nothing else. Claude Code keeps
#   a SessionStart output over about 10 KB in a file and shows the model only a 2 KB preview of it (measured on
#   2.1.336): with the deviation block added the output grew past that, and the card never reached the model. The
#   reminder comes first, so it is in the preview even if the card grows past the limit; an output over SR_MAX_BYTES
#   (9500) is logged to $TEAM_DIR/health/standing-rules.log. Running deviations() over the ledger in every role at once
#   also cost each start its time.
# - UserPromptSubmit prints the deviation block (hooks-common.sh deviations: overdue units, daily caps, pushes, mutes)
#   to the orchestrator only, since the workers cannot act on the ledger, and only when it changed since it was last
#   printed in this context: its hash is kept in $TEAM_DIR/health/deviation-<role>.sha, which SessionStart empties,
#   because a compaction or /clear drops the block from the context. A session whose role cannot be told (not a team
#   role) gets the block on every prompt, as before. The role is $TEAM_ROLE, else an ancestor in $TEAM_DIR/active.
. "$(dirname "$0")/hooks-common.sh"
input="$(cat)"
role="$(hook_role)"
case "$input" in
  *'"hook_event_name":"SessionStart"'*|*'"hook_event_name": "SessionStart"'*)
    out=""
    # A role's cwd is its working tree, so a compaction or /clear reloads THAT tree's
    # CLAUDE.md, never the engine CLAUDE.md where the bus loop is written down.
    # Say it here, where every session start lands.
    case "$input" in
      *'"source":"compact"'*|*'"source": "compact"'*|*'"source":"clear"'*|*'"source": "clear"'*)
        out="$(printf 'BUS (team roles): after this compaction or /clear, run python3 %s/bin/bus-inbox.py status <your-name>; reader=none means arm it again with Bash run_in_background (python3 %s/bin/bus-inbox.py wait <your-name> 7200), and start it first if the listener is dead (reader_kind=follow: the bus follower is your reader, nothing to arm). Never /is c, never a Monitor on client.py. Full text: %s/docs/BUS-INBOX.md' "$_repo" "$_repo" "$_repo")"$'\n\n' ;;
    esac
    for c in "$_repo/RULES-IN-FORCE.md" "$_repo"/*/RULES-IN-FORCE.md; do [ -f "$c" ] && { out="$out$(cat "$c")"; break; }; done
    [ -n "$out" ] && printf '%s\n' "$out"
    n=$(( $(printf '%s\n' "$out" | wc -c) ))
    if [ -n "$_td" ] && [ -d "$_td" ]; then
      mkdir -p "$_td/health" 2>/dev/null
      [ "$n" -gt "${SR_MAX_BYTES:-9500}" ] &&
        printf '%s role=%s SessionStart output %s bytes, over %s: Claude Code shows the model only a 2 KB preview\n' \
          "$(date -u +%FT%TZ)" "${role:-unknown}" "$n" "${SR_MAX_BYTES:-9500}" >> "$_td/health/standing-rules.log" 2>/dev/null
      # The context no longer holds the deviation block: print it again at the next prompt.
      [ -n "$role" ] && : > "$_td/health/deviation-$role.sha" 2>/dev/null
    fi ;;
  *)
    case "$role" in
      orchestrator) deviations_if_changed "$role" ;;
      '') deviations ;;
      *) : ;;
    esac ;;
esac
exit 0
