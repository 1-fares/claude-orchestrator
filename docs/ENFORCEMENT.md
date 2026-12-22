# ENFORCEMENT: which behaviour is held by which mechanism

A rule that lives only in a memory file or a standing-rules card is read, agreed with, and
still not applied under pressure. Every behaviour the team is expected to keep has one row
here naming its mechanism. A behaviour whose only mechanism is a rule is marked
**UNENFORCED** with an owner; the observer reports those rows.

Three layers, in order of strength:

1. **Gate** (a hook or a script exit): the wrong action cannot happen. PreToolUse hooks on
   the tool that would do it (exit 2 = blocked, the reason is handed to the model), git
   hooks, and scripts that refuse. Each gate has a regression test that replays the
   incident that created it.
2. **Check** (a cron or a daemon): the wrong state is found and reported within a bounded
   time (digest, action or page per `docs/OPERATOR-PAGING.md`).
3. **Rule** (card, memory): explains WHY the gate or check exists. Never the only mechanism
   for something that has already gone wrong once.

A rule amendment that changes what counts as compliance updates its row here, and every check the row
names, in the same change. A check left measuring the old rule reports breaches that are not real.

| Behaviour | Layer | Mechanism | Test | On violation |
|---|---|---|---|---|
| A credential, gate URL or value leaves the box only after a live measurement in the same turn | Gate | `bin/hooks/gate-outbound-reply.sh` check 1: every gate value and shared-login password in the body must be in `$TEAM_DIR/health/env-logins.json` (written by the deployment's login probe) and under 15 min old | `bin/tests/gate-outbound-reply.test.sh` 1-3 | send blocked |
| The right connector tool for the id (chat reply tools that never work, channel ids on chat tools) | Gate | same hook, check 0a | test 11 | send refused, right tool named |
| Outbound only to the operator's recipient list | Gate | same hook, check 0b, before any body check (an empty body, or a `mail_forward` with no text of its own, is still checked). The list is `$OUTBOUND_ALLOWLIST`, else `$DEPLOY_DIR/outbound-allowlist.txt` inside the repo (`DEPLOY_DIR` names the deployment's own directory, default `local/`), else `config/outbound-allowlist.txt`; a missing file blocks everything. `gate-outbound.conf` (check 1 patterns) resolves the same way | tests 10, 12, 13 | send blocked |
| Never ask the requester to re-check a step the team can test; no "will follow up" without a clock time | Gate | same hook, check 2 | tests 4-6 | send blocked |
| One reply per request, as one message | Gate | same hook, check 3, on the last SUCCESSFUL send recorded by the PostToolUse hook `bin/hooks/record-outbound-send.sh` (a failed attempt is not a message) | test 7 | send blocked |
| A message longer than a status line has a draft pass by the stronger model | Gate | `bin/hooks/gate-outbound-draft.sh` | `bin/tests/gate-outbound-hookpy.test.sh` 8 | send blocked |
| A push the phone did not get is never reported as delivered | Gate | `bin/notify-operator.sh` says NOT DELIVERED and exits 3 on a demoted action, 1 on a failed push, 4 on a failed `--flush` or `--digest`; a daemon logs the failed push (`notify_report_failed`), and the pages for a dead tmux session and a wedged orchestrator are made again until one is delivered or the episode ends (`notify_page_episode` in `bin/lib/notify.sh`) | `bin/tests/notify-operator-cli.test.sh`, `notify.test.sh` 17, 19, 20, `api-watchdog-wedge-page-retry.test.sh`, `tmux-watchdog-crash-page.test.sh` | the calling command fails; the daemon's log names the push |
| Phone pushes: page = act now, action = today, all else digest; audible actions only from listed senders | Gate | `bin/lib/notify.sh` classes and `NOTIFY_ACTION_SOURCES` | `bin/tests/notify.test.sh` | demoted to the digest, logged |
| A "wedged" page needs the session transcript to agree | Gate | `bin/api-watchdog.sh` transcript veto (`bin/lib/watchdog-detect.sh`) | `bin/tests/watchdog-detect-test.sh`, `watchdog-stuck-integration-test.sh` | no nudge, no page, STUCK-VETO logged |
| Daemons run the code on disk | Gate | `bin/lib/self-reload.sh` | `bin/tests/daemons-self-reload.test.sh` | re-exec |
| No private data in a push | Gate | git hook `bin/hooks/pre-push` (installed per clone, see Hook wiring): `bin/privacy-scan.sh` over every commit the destination does not have yet (content, file names, message, and author and committer name and address) and every annotated tag object it lacks (message, tagger), then a refusal if a pushed ref moved while it ran. "Does not have" is read from the destination itself (`git ls-remote <url>` plus the remote sha git passes), not from remote-tracking refs; a destination that cannot be listed refuses the push. `git show` is forced to a prefixed text diff with the message (`--text`, no textconv or external diff, no color, medium format, UTF-8), so binary files are scanned as text too: an image whose bytes happen to match a pattern blocks the push, and there is no binary exemption. A commit reviewed and accepted is listed by full id in `config/privacy-known-history.txt`, which skips its content scan, not its identity scan. A deny-list line that does not compile stops the scan | `bin/tests/privacy-scan.test.sh` (sections "pre-push", "deny line validation", "allowlist anchoring") | push refused |
| Whole-file reads over 200 lines in the engine tree | Gate | `bin/hooks/gate-read-size.sh`: a read with a `limit` passes; without one the lines from its `offset` (default 1) to the end of the file count | `bin/tests/gate-read-size-binary.test.sh` | read refused |
| No `rm`, `unlink`, `xargs rm` or `find -delete` with a wildcard or a variable in the path | Gate | `bin/hooks/gate-rm-glob-var.sh` (PreToolUse Bash), rule in `bin/lib/gate_rm_glob_var.py`: the path must be literal, through wrappers (with their options and values: `sudo -u x`, `timeout -s KILL 5`, `flock <file>`, `env -u X`, `env -S`, `flock -c`), `bash -c`, `eval`, `$(...)`, a command continued over lines with a backslash, a heredoc a shell reads (its body read as a script of its own, not as part of the command around it), and inline interpreter code. The command is read twice: with quotes starting anew inside a quoted substitution, as in bash, and with a quoted substitution as one quoted string. A removal either reading finds is refused, and where the first reading cannot place a quote the second stands in. So a removal beside a quoted substitution that holds a double-quoted apostrophe (`x="$(grep "it's" f)"; rm -f /tmp/a`) is refused, since the second reading cannot parse it. Known gaps, all requiring the command to be written to evade rather than carelessly: a script written then run, a command name the guard cannot resolve (`$R -f /tmp/*`, `$(which rm)`), substitutions nested more than four deep, code read from a file | `bin/tests/gate-rm-glob-var.test.sh` (117 rows: 85 must be refused, 32 must pass) | command refused, the message names the move-aside alternative |
| No Bash command stops the running team | Gate | `bin/hooks/gate-team-kill.sh` (PreToolUse Bash), rule in `bin/lib/gate_team_kill.py`: `kill` passes only with literal pids outside the process tree of the team's tmux server, `tmux kill-*` only with `-L` or `-S` naming another socket; `pkill`, `killall`, `fuser -k`, a process group, a variable or substitution as the target, and a kill, or beside one a variable, inside text a shell runs later are refused. Limits: "The team kill guard" below | `bin/tests/gate-team-kill.test.sh` (318 checks) | command refused, the message names the form to use; a missing or crashing check refuses too. `TEAM_KILL_ALLOW_OVERRIDE=1` in the session's own environment, set by the operator, turns it off for that session |
| Heavy commands (test suites, headless browsers, image builds) start only through the heavy-run queue, which admits a run when the host has room | Gate | `bin/hooks/gate-heavy-run.sh` (PreToolUse Bash), rule in `bin/lib/gate_heavy_run.py`: a command holding a word of the `heavy:` list of `config/heavy-runs.conf` (`$DEPLOY_DIR/heavy-runs.conf` first) anywhere (quotes, substitutions, `bash -c`, `eval`, heredocs a shell reads, wrappers, functions, continuations) is refused unless each statement holding one is one `bin/heavy-run.sh` call or one read-only tool use; a program word formed at run time is refused. `bin/heavy-run.sh` admits a run when a slot is free (`HEAVY_SLOTS`), no earlier waiter is queued, MemAvailable is above `HEAVY_MIN_AVAIL_MB` plus `HEAVY_RUN_RESERVE_MB` per held slot, the 1-minute load is within `HEAVY_EXTRA_MAX_LOAD` when a slot is held, and `bin/gates/heavy-work-gate.sh` passes; `bin/lib/heavy_run_watch.py` keeps the slot until the command's whole session is gone. `--solo` (timing measurements) waits until every slot is free and holds them all, within the same wait bound. Each run leaves one line in `health/heavy-run.jsonl`: `run-end` (slot, wait, hold, first and last wait reason, rc, CPU time) or `not-started`. Known gaps: a heavy tool started from a script on disk, or from a file the command writes and a shell reads by redirection (`sh < f`, `make`) | `bin/tests/gate-heavy-run.test.sh` (398 checks), `bin/tests/heavy-run.test.sh` (153 checks) | command refused, the message names `$ORCH_HOME/bin/heavy-run.sh --label '<what>' -- <command>`; a run not admitted within `HEAVY_MAX_WAIT_S` exits 75 with one bus line to the orchestrator; a long hold is reported once and never stopped; a missing or crashing lib fails open (one line in `health/heavy-run-gate.log`), a stopped one refuses |
| A hook whose check fails refuses the call, it does not allow it | Gate | `bin/lib/hook-py.sh` `hook_py <hook> <seconds> <lib.py>` runs the python of `gate-read-size.sh`, `fable-call-log.sh`, `gate-outbound-draft.sh` and `gate-outbound-reply.sh` from a file in `bin/lib/`: only exit 0 with `HOOK_PY_ALLOW` as the last output line allows; a crash, a timeout, input it cannot read (not JSON, a lone surrogate), a missing python3 and a missing or cut-short lib refuse. The outbound gate also refuses a recipient it cannot read as an address, and a word beside an address that is no display name or comment (`a@example.com, bob`). `stop-bus-reader.sh` blocks with exit 2 when the python that prints its JSON fails | `bin/tests/hook-py.test.sh`, `bin/tests/gate-outbound-hookpy.test.sh`, cells in `gate-read-size-binary.test.sh`, `standing-rules-hooks.test.sh` (4) and `stop-bus-reader.test.sh` (1b) | call refused with one `BLOCKED (<hook>): ...` line naming the check |
| A check that is meant to allow when it cannot run (fail open) leaves a trace, and someone reads it | Check | `gate-rm-glob-var.sh`, `gate-bus-send.sh` and `record-outbound-send.sh` write one line, `<UTC> <hook>: check <check> not applied (fail open): <why>`, to `$TEAM_DIR/health/gate-failopen-skips.log` (`hook_py_failopen` and `hook_py_skip_log` in `bin/lib/hook-py.sh`), also when their logic file is missing, empty or cut short; `gate-heavy-run.sh` and `stop-bus-reader.sh` write theirs to their own logs. `bin/lib/failopen-skips.sh` counts the last 24 h per log for the observer's audit item (j) | `bin/tests/failopen-skips.test.sh`, `hook-py.test.sh`, `gate-bus-send.test.sh`, `gate-rm-glob-var.test.sh` (6) | call allowed, logged; the observer reports any skip as FAIL |
| A database restore does not start while `/` is short of free space | Gate (script exit) | `bin/gates/heavy-work-gate.sh --restore`, or a `--label` naming a restore tool (`pg_restore`, `pg-restore`, `pgrestore`, `mongorestore`, `mongo-restore`, `mongo_restore`, `myloader`, `mysqlimport`, `mariadb-import`, `impdp`): refused while `/` has `HWG_RESTORE_MIN_FREE_GB` (default 15) GB or less free, or its free space cannot be read. Known gap: a restore started without the gate, or through `psql` or `mysql` without `--restore` | `bin/tests/heavy-restore-floor.test.sh` | exit 1, the floor and the free space named |
| A filling `/tmp` is reported with what can leave it, and a held band becomes a task | Check | `bin/disk-tmp-watchdog.sh`: `/tmp` is measured against this user's quota and `df`; entering WARN or FREEZE starts `bin/tmp-scratch-mover.py --auto`, at most once in `DTW_MOVER_GAP_S` (1 h): by default a dry run whose result goes to the orchestrator, with `TMP_MOVER_APPLY=1` in `config/tmp-scratch.conf` a move of dead sessions' scratch to the archive (nothing deleted); a band held for `DTW_PERSIST_S` (2 h) is one bus task | `bin/tests/disk-tmp-watchdog-mover.test.sh`, `bin/tests/tmp-scratch-mover.test.sh` | one task per episode to `DTW_PERSIST_TO` (default the orchestrator); a failed send is tried again on the next poll, one that timed out is not |
| Archived or set-aside scratch is removed only after its owner was asked and nobody claimed it | Gate | `bin/aside-retention.py --delete` (cron): each entry is checked again just before its removal (asked `ASIDE_RETENTION_GRACE_H` ago or more, no claim and no `.keep` at any depth, unchanged since the ask, still the same directory, no mount, process, open file or docker container in it, strictly inside the archive or the aside dir; in the archive only what the mover marked as its own); roots that would reach the run dir, the clone or the home directory are refused | `bin/tests/aside-retention.test.sh`, `bin/tests/scratch-mounts.test.sh` | entry skipped, the reason in `$TEAM_DIR/reports/aside-retention.md` |
| A team role does not end its turn with its bus reader unarmed or its listener dead | Gate | Stop hook `bin/hooks/stop-bus-reader.sh`; a deliberate disconnect is marked with `<name>.disconnected` in the bus-inbox directory (hook header) | `bin/tests/stop-bus-reader.test.sh` | turn end blocked once per turn, whatever the other Stop hooks did (marker `health/stop-bus-reader.<role>.blocked`), the command to run named |
| The orchestrator decides what the observer's newest pass asks, instead of acting on its headline only | Gate | Stop hook `bin/hooks/stop-observer-disposition.sh`, rule in `bin/lib/observer_disposition_due.py`: the newest answered pass in `observer/history.md` with a VERDICT other than the default or an AUDIT item marked FAIL needs a line in `observer/dispositions.md` whose first field is the pass's stamp. A line covers the same findings in later passes for `OBSERVER_RENUDGE_SEC` (4 h). Only that a line exists is checked, not that it answers every item of the pass. Not judged: passes over 24 h old, and a session whose bus listener is dead (it cannot be named; `stop-bus-reader.sh` blocks that one) | `bin/tests/stop-observer-disposition.test.sh` | turn end blocked once per turn, whatever the other Stop hooks did (marker `health/stop-observer-disposition.blocked`), the line to write named; a check that cannot run blocks too (fail closed) |
| Progress goes to a status file; only done, question, blocked and answer lines, alarms and incoming work wake the orchestrator | Gate | `bin/hooks/gate-bus-send.sh` (PreToolUse Bash, user level; rule in `bin/lib/gate_bus_send.py`): a role other than the orchestrator may not send a bus line to the orchestrator (or `--all`) whose text starts with `status`, `started`, `ack`, `release` or `grant`; `status: <role> ready` and `status: <role> BORN-CORRUPT` pass. The refusal names `bin/status-line.sh`, which writes `$TEAM_DIR/status/<role>.log`; `bin/team-status.sh` shows the newest line per role. An accident guard: a script written then run, `eval` or a text built at run time is not seen | `bin/tests/gate-bus-send.test.sh` | send refused, the helper named |
| The orchestrator hands out units through `bin/dispatch.sh` (clear and re-brief at a unit boundary) | Gate | `bin/hooks/gate-bus-send.sh`, same rule file: an orchestrator bus send whose text starts with `dispatch` is refused and the refusal names `bin/dispatch.sh`. The boundary is decided by `bin/lib/boundary.sh` from durable state (pane, transcript, inbox, ledger and handoff notes, bus log, processes, git), never by a role's memory; a held unit needs a current `$TEAM_DIR/handoff/<unit>.md`, and the bus line asks for a missing one. `bin/compaction-watchdog.sh` clears through the same check a worker that stays idle | `bin/tests/gate-bus-send.test.sh` 2b, `bin/tests/dispatch.test.sh`, `bin/tests/compaction-idle-clear.test.sh` | send refused, the script named |
| One role's runaway command cannot take the host's memory or swap | Gate | `bin/role-cap-exec.sh` starts every role in its own delegated systemd user scope with Claude Code's `CLAUDE_CODE_TOOL_MEMORY_LIMIT` and a swap bound (`config/memory-cap.conf`); the kernel kills a command over the limit inside the role's command cgroup; `bin/hooks/tool-cap-swap.sh` (PreToolUse Bash) restores the swap bound; `bin/hooks/tool-cap-explain.sh` (PreToolUse, PostToolUse and PostToolUseFailure Bash) adds one line to the result when the cap's `oom_kill` and `oom` counters both rose while the command ran (a kill by a limit above the cap moves `oom_kill` only and gets no line; nor does a background command's kill after its launch; a command running in parallel with the stopped one gets the line too); the bus listener and reader leave the cap (`bin/bus-inbox.py`), and a team daemon started from a role's command gets a user scope of its own (`bin/lib/daemon-scope.sh`). Fail-open: a host or user manager that cannot do it starts the role uncapped, recorded in `health/memory-cap/<role>.status` and reported to the orchestrator; a daemon whose scope is refused starts inside the cap, recorded in `health/memory-cap/daemons.log` | `bin/tests/role-cap-exec.test.sh`, `bin/tests/bus-inbox-tool-cap.test.sh`, `bin/tests/memory-cap-daemon-scope.test.sh`, `bin/tests/tool-cap-explain.test.sh` | the command is killed, the role keeps running |
| The internal review covers the required case classes, and the PR body records it | Gate (script exit) | `bin/gates/required-cases.sh` with `bin/lib/required_cases.py`: the body's `## Required cases` block has exactly one line per class of `docs/required-review-cases.md`; a covered line names a changed test file and a test, an n/a line a reason of 12 characters or more. Form only: whether the test exercises the class is for the skeptic and the reviewer. `--pr` reads body, files and createdAt from GitHub in one call; a failed or incomplete read is exit 2, never a pass. Not applied to PRs created before `REQUIRED_CASES_CUTOVER`, promotion PRs (a release or cherry-pick branch into a release branch) and PRs that change only Markdown or lock files (`config/required-cases.conf`) | `bin/tests/required-cases.test.sh` | exit 1 with the missing or malformed lines. **UNENFORCED** as to being run: the implementer runs it before asking for review (`docs/review-ready-pr.md` step 4); nothing in this repository calls it on its own. Owner: the deployment, which calls it from its own pre-PR, ready or merge step |
| Rules with only a reminder (routing to the stronger model, observer cadence, overdue units) | Rule + Check | `bin/hooks/standing-rules.sh` deviations (`bin/hooks/hooks-common.sh`), to the orchestrator when they change; observer audits | `bin/tests/standing-rules-hooks.test.sh`, `bin/tests/standing-rules-output.test.sh` | **UNENFORCED**; owner: orchestrator |

## A check reads a machine-written field, never model prose

A check that greps a literal English phrase out of something the model wrote scores the
wording, not the behaviour. The model then writes to satisfy the grep, which is the
opposite of a control: the check passes on a wrong decision phrased correctly and fails on
a right decision phrased differently, and the only way to keep it green is to make the
model repeat a fixed string it cannot see the checker for.

So: a check reads a field with one allowed shape, written by code, at a known place. A
status column set by a ledger-writing helper, an exit status, a state file, a JSON key, a
commit trailer. If the behaviour genuinely lives in prose, the gate goes at the point of
action instead (a PreToolUse hook that refuses) and the prose is left alone.

Measured, 2026-10-11: a relay check decided whether an alarm had been passed on to the
people who own it by searching the orchestrator's log line for `not relayed:`. The
orchestrator declined a recurring alarm correctly and wrote "Not relayed again: nothing new
for <the owning team> or the vendor". Running the check against the log before and after showed the
difference: with that line alone the result was `status=breach unrelayed=1`; the
orchestrator then rewrote its own entry in the checker's exact words and the result became
`DECLINED`. Thirteen further checks in the same deployment required a literal phrase in
model-written text, including five verbs for an outcome and a heading format down to the
date spelling. None of them measured anything a differently-worded correct answer would
have failed to do.

Corollary: when a check must look at prose because nothing else records the fact, that is a
missing field, not a parsing problem. Add the field.

## How to add a behaviour

1. Write the gate or check first, with a test that replays the incident (the incident IS the
   fixture: the exact message, the exact pane, the exact log line). Point it at a
   machine-written field, per the section above.
2. Wire it where the action happens: a PreToolUse hook on the tool, a git hook, a refusal in
   the script that would do the harm. Hooks are listed in the deployment's
   `.claude/settings.json` (project) and `~/.claude/settings.json` (user); edit both. Claude
   Code loads a changed hook list into running sessions (measured on 2.1.263). Python in a hook
   goes in a `bin/lib/` file run through `hook_py` (`bin/lib/hook-py.sh`), never an inline
   `python3 -c` with its errors discarded: that form allows the call when python fails.
3. Add the row here. Then, and only then, the card line in the standing rules, naming the
   mechanism in parentheses.
4. A rule that cannot be gated or checked is written as UNENFORCED with an owner and a date.

## The team kill guard

`bin/hooks/gate-team-kill.sh` reads the text of a Bash command and refuses a kill that the text does not show to be
harmless. It does not expand variables or predict which processes a pattern matches: what it cannot read, it refuses.
So it also refuses harmless commands: `kill "$PID"` and `kill -0 "$PID"`, a `pkill` that would match nothing, `bash -c`
or `ssh` with a kill in its argument, `trap 'kill ...' EXIT`. Find the pid first, then call `kill` with the number.
Others are refused because the word stands where a program could run it: `cargo test kill`, `n=$(grep -c kill f)`,
`tmux -L own send-keys 'echo kill' Enter`. Search with the Grep tool, or leave the word out of the command.
A substitution whose text names a kill, also only in quotes, is judged as a command of its own:
`echo "$(bash -c 'kill 123')"` is refused as `bash -c 'kill 123'` is, `n="$(grep -c 'kill' f)"` passes as
`grep -c 'kill' f` does.

In a command that names a kill anywhere, also only as a word in a message or a search, it refuses as well:

- a `$` or a backtick, single-quoted too, in text given to `bash -c` or `<<<`, to `trap`, `alias`, `source`, `su`, `ssh`,
  `watch`, `flock` and the like, or to a tmux command other than one that only reads (`capture-pane`, `list-*`,
  `display-message`) or `kill-*`;
- a shell, `sudo -s` or `sudo -i` that reads its stdin, `ssh` without a command or with one that is such a shell, `su`
  without `-c`, `at`, `batch` and `crontab -`;
- text it cannot read: a quote inside a quoted `${...}`, a `case` inside a substitution, a heredoc inside backticks or on
  a line after a `#` (it may start a comment).

Run the other part as a call of its own.

The team's process tree is the tmux server on the team's socket (`$TEAM_TMUX`, default from `bin/team-env.sh`), its
ancestors and all its descendants; a background task of a role's own session is among them and is stopped with the
TaskStop tool. The socket is looked for in `$TMUX_TMPDIR` and in `/tmp`, and is recognised through a symbolic or a hard link. With no
server on it there is no tree, and any literal pid but 0 and 1 passes. When tmux cannot be run, every `kill` is refused.

What it does not catch:

- a script on disk, and a program whose own job is to stop things (`bin/panic.sh`, `make stop`);
- code in another language (`python3 -c`, or a heredoc that python3 reads), and a command name put together at run time
  or written in escapes, with no kill word in the text (`ki${x}ll`, `/bin/k?ll`, `$'\x6bill'`);
- a kill inside a quoted argument of a program that runs commands and is not a shell (`git rebase -x`, `make`, `awk`
  with `system()`, `man -P`, `docker run --pid=host`), and text that bash evaluates late (a subscript in `$((...))`);
- what a program named by a variable does with its arguments, when no plain assignment in the command sets it to a
  literal path before its use (`$X 123`). Such a program is judged as a shell (stdin, a heredoc, `-c`, a file that an
  `echo`, `printf` or heredoc of the command writes) and is refused anywhere after a pipe and under xargs; `$_`, `$1`,
  `BASH_*`, `REPLY` and names bound by `declare -n` are refused as a program name;
- programs that signal by name and hold no kill word (`skill`, `snice`, `start-stop-daemon --stop`);
- a kill written to a file that a later command or shell runs (a heredoc or an `echo` that writes the file and a shell in
  the same command are refused);
- a kill printed into a shell that is itself started inside a quoted `"$(...)"` or in the text of another shell
  (`| bash -c bash`), or that reads it from a `<(...)`, or into a program the guard does not know as a shell (`doas -s`);
- a kill after a heredoc marker in single-quoted text that holds a `$(`, when a later line is the marker's end word;
- ways to end the team other than a kill: stopping its systemd unit or login session, a reboot, `tmux respawn-pane -k`;
- processes outside the tmux server's tree: the watchdogs, and a child of a role that left the tree when its parent
  ended. A literal pid of one passes.

It stops accidents, not intent. It does not replace a wrapper around the tmux binary at the level of the operating
system, or a watchdog that restarts the team after it died.

## Hook wiring (see `docs/STANDING-RULES.md` for the JSON)

- PreToolUse on the connector send tools: `gate-outbound-draft.sh`, then `gate-outbound-reply.sh`
  (its matcher includes `mail_forward`).
- PostToolUse on the Teams send tools: `record-outbound-send.sh`.
- PreToolUse `Read`: `gate-read-size.sh`. PreToolUse/PostToolUse `Agent`: `fable-call-log.sh`.
- PreToolUse `Bash`: `gate-rm-glob-var.sh`. Wire it at user level too, or a sub-agent's shell is ungated.
  `tool-cap-swap.sh` and `gate-bus-send.sh` on the same matcher, at user level.
- `tool-cap-explain.sh`, matcher `Bash`, at user level: `pre` on PreToolUse, `post` on PostToolUse and on
  PostToolUseFailure (a command that exits non-zero fires only that one).
- PreToolUse `Bash`: `gate-heavy-run.sh`, beside `gate-rm-glob-var.sh`. It reads every Bash command (no text
  pre-filter, about 60 ms per call). Wire it at user level too, or a sub-agent's heavy command is ungated.
- PreToolUse `Bash`: `gate-team-kill.sh`, at user level, with a hook timeout above its own limit of 8 s. The script
  refuses when its check fails, but a missing script or a hook timeout lets the command through unless the hook entry
  also has `"onFailure": "block"` (Claude Code 2.1.295 or later), which then blocks every Bash call until it is repaired.
- SessionStart, UserPromptSubmit: `standing-rules.sh`.
- Stop: `stop-bus-reader.sh` (`docs/BUS-INBOX.md`) and `stop-observer-disposition.sh`, in the settings the
  orchestrator's session loads (it allows every other session, so the user level is fine).
- `hooks-common.sh` is not a hook: the hooks above source it, as they do `bin/lib/hook-py.sh`.
- Leave `timeout` unset on the hooks that run through `hook_py`, or above their own ceilings (8 s each,
  30 s for `gate-outbound-reply.sh`): Claude Code allows the call when a hook passes its `timeout`.
- git `pre-push`: `bin/hooks/pre-push`, once per clone (git clone copies no hooks). Either
  `ln -sfn ../../bin/hooks/pre-push .git/hooks/pre-push`, which leaves every other hook in
  `.git/hooks` running, or `git config core.hooksPath bin/hooks`, which replaces `.git/hooks`
  as a whole: a hook kept there (a pre-commit, say) silently stops running, so move such hooks
  into `bin/hooks` first. Optional per clone: `.git/privacy-public-identities`, one ERE per line
  for an author or committer name or address that may appear on a public commit
  (`PRIVACY_PUBLIC_IDENTITIES` overrides the path). The hook opens a second connection to the
  destination (`git ls-remote`), so a push needs read access there as well. A first push of this
  history to a new remote scans all of it; the commits listed in `config/privacy-known-history.txt`
  (reviewed hits: prose fixtures, PNG bytes, a vendor noreply address) are why it passes.
