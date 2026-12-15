# Standing rules that survive compaction

A rule that lives only in a conversation is gone at the next compaction. What survives is
what is re-injected every turn (the project CLAUDE.md), what a hook prints at session
start and after every compaction, and what a tool gate refuses. This mechanism, written
2026-09-07 after a fork lost the same rules three times in one afternoon:

1. **The card.** `RULES-IN-FORCE.md` at the repo root (template: `RULES-IN-FORCE.example.md`),
   at most about twelve one-line rules with a review date. Paste it as the first block of
   the project CLAUDE.md and keep both in step.
2. **The hook.** `bin/hooks/standing-rules.sh` on `SessionStart` (startup, resume, clear,
   compact) prints the card alone, after a one-line bus reminder on a compaction or `/clear`.
   Keep that output under 10 KB: Claude Code keeps a SessionStart output over about 10 KB in
   a file and shows the model only a 2 KB preview of it (measured on 2.1.336), so a card
   grown past the limit never reaches the model; an output over `SR_MAX_BYTES` (9500) is
   logged to `$TEAM_DIR/health/standing-rules.log`. On `UserPromptSubmit` it prints the
   deviations (skipped thinking-model delegations with none real, the daily cap reached,
   overdue units, pushes to the phone today, an active maintenance mute, an oversized
   CLAUDE.md) to the orchestrator only, since the workers cannot act on the ledger, and only
   when the block changed since it was last printed in that context (a hash per role in
   `$TEAM_DIR/health/deviation-<role>.sha`, emptied at every session start). A session that
   is not a team role gets the block on every prompt; all print nothing when clean. The
   role is `TEAM_ROLE`, else an ancestor pid in `$TEAM_DIR/active`. A unit is overdue when its `## unit:` section in
   `state.md` has a `due: YYYY-MM-DD` line before today (UTC) and its status is not `done`;
   a unit without `due:` is never reported. The checks live in `bin/hooks/hooks-common.sh`,
   which the hooks source.
3. **Gates that refuse.** `gate-outbound-reply.sh` (PreToolUse on the connector send tools) refuses an unmeasured credential, the wrong tool for an id, a recipient outside `config/outbound-allowlist.txt`, a deflecting or hollow reply, and a second message to the same chat inside 60 s (the last successful send is recorded by `record-outbound-send.sh`, PostToolUse on the same tools); see `docs/ENFORCEMENT.md`. `gate-rm-glob-var.sh` (PreToolUse Bash) refuses `rm`, `unlink`, `xargs rm` or `find -delete` with a wildcard or a variable in the path, so a cleanup removes only paths written out in full; `gate-team-kill.sh` (PreToolUse Bash) refuses a kill that could stop the running team (`pkill`, `killall`, `tmux kill-*` without another socket named, a pid that is not a literal number or belongs to the team); `gate-bus-send.sh` (PreToolUse Bash) refuses a worker's `status`, `started`, `ack`, `release` or `grant` line to the orchestrator and names `bin/status-line.sh`, which writes it to a file instead; `gate-read-size.sh` (PreToolUse Read) refuses a whole-file read
   over 200 lines in the engine tree; `gate-outbound-draft.sh` (PreToolUse on the outbound
   message tools) refuses a body over 600 characters without a CLASS-4 draft logged in the
   last 30 minutes; `fable-call-log.sh` (PreToolUse and PostToolUse on Agent) refuses a
   thinking-model subagent past the daily cap or without a `CLASS-1..4:` prompt prefix and
   writes the call log itself on return; the cap counts those `subagent-fable` lines only, so
   a line written by hand for the same call does not count twice. A gate whose check fails
   (a crash, a timeout, input it cannot read) refuses the call, except the `rm`, bus-send and
   heavy-run gates, which allow a call when their check crashed or its file is missing, and log the skip
   (`bin/lib/hook-py.sh`; `docs/ENFORCEMENT.md`).
4. **Compaction focus.** `COMPACT_PRESERVE` (compaction watchdog) names the card and the
   unit sections so forced compactions carry them.

Settings example (project `.claude/settings.json`):

```json
{"hooks": {
  "SessionStart": [{"hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/standing-rules.sh\"", "timeout": 10}]}],
  "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/standing-rules.sh\"", "timeout": 10}]}],
  "PreToolUse": [
    {"matcher": "Read", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/gate-read-size.sh\""}]},
    {"matcher": "Agent", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/fable-call-log.sh\""}]},
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/gate-rm-glob-var.sh\""},
                                  {"type": "command", "command": "\"$HOME/<engine>/bin/hooks/tool-cap-swap.sh\"", "timeout": 10},
                                  {"type": "command", "command": "\"$HOME/<engine>/bin/hooks/tool-cap-explain.sh\" pre", "timeout": 10},
                                  {"type": "command", "command": "\"$HOME/<engine>/bin/hooks/gate-bus-send.sh\"", "timeout": 10},
                                  {"type": "command", "command": "\"$HOME/<engine>/bin/hooks/gate-team-kill.sh\"", "timeout": 15}]},
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/gate-heavy-run.sh\""}]},
    {"matcher": "mcp__<connector>__(teams_chat_send|teams_channel_send|mail_send)", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/gate-outbound-draft.sh\""}]},
    {"matcher": "mcp__<connector>__(teams_chat_send|teams_chat_reply|teams_channel_send|teams_channel_reply|mail_send|mail_reply|mail_forward)", "hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/gate-outbound-reply.sh\""}]}
  ],
  "PostToolUse": [
    {"matcher": "Agent", "hooks": [{"type": "command", "command": "\"$CLAUDE_PROJECT_DIR/bin/hooks/fable-call-log.sh\""}]},
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/tool-cap-explain.sh\" post", "timeout": 10}]},
    {"matcher": "mcp__<connector>__(teams_chat_send|teams_chat_reply|teams_channel_send|teams_channel_reply)", "hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/record-outbound-send.sh\""}]}
  ],
  "PostToolUseFailure": [
    {"matcher": "Bash", "hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/tool-cap-explain.sh\" post", "timeout": 10}]}
  ],
  "Stop": [{"hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/stop-bus-reader.sh\"", "timeout": 10},
                      {"type": "command", "command": "\"$HOME/<engine>/bin/hooks/stop-observer-disposition.sh\"", "timeout": 10}]}]
}}
```

`tool-cap-explain.sh` refuses nothing: it adds one line to a Bash result when the kernel
stopped a process at the role's memory cap while the command ran. It needs all three entries:
`pre` records the cap's counters, and a failed command fires PostToolUseFailure, not
PostToolUse.

`stop-bus-reader.sh` (Stop) keeps a role from ending its turn with its bus reader unarmed;
see `docs/BUS-INBOX.md`. `stop-observer-disposition.sh` (Stop) keeps the orchestrator from ending
its turn while the observer's newest pass asks for a decision that `observer/dispositions.md` does
not hold; see `docs/ENFORCEMENT.md`. The connector tool names are those of the ms365 connector the
outbound hooks read (`teams_chat_send`, `mail_forward`, ...); `<connector>` is the MCP server
name. Two files in `bin/hooks/` are not Claude Code hooks: `hooks-common.sh` is sourced by
the hooks above, and `pre-push` is a git hook (install it as its header says).

Hooks are read at session start: a running session picks them up at its next restart.
