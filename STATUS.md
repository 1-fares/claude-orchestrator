# STATUS

What is built. The design is settled; [README.md](./README.md) describes the
system as it runs today. Open, not-yet-built work is in [BACKLOG.md](./BACKLOG.md).

## Locked design decisions

Structure (overrides the design review's "shrink to one-shot roles" advice, on
the operator's lived experience):

- The `/is` bus stays. The orchestrator may also use agent teams or remote
  agents where a task is a natural fit.
- Roles are persistent sessions, not one-shot: they are revisited because they
  retain context and the original reasons for decisions.
- The orchestrator picks the team per goal.

Mechanics:

1. **Shared state:** a markdown ledger (`$TEAM_DIR/state.md`) with per-unit
   sections, a decision-log, and a roster. Complements orchestrator memory;
   survives compaction.
2. **Verify gate:** `bin/verify-unit.sh` (build + test + lint, exit 0). A `done:`
   is accepted only with a fresh green log. The orchestrator may soft-check
   trivial units.
3. **Scope gate:** `bin/check-scope.sh` rejects a diff touching off-limits paths.
   Rejected, partial, or out-of-scope work is filed as a new ledger unit, never
   dropped.
4. **Concurrency:** git worktree/branch per implementer; a dedicated
   **integrator** merges (not the orchestrator), which keeps the orchestrator's
   context on coordination only. The orchestrator decides per goal whether to use
   worktrees or serialise.
5. **Containment:** a destructive-command deny-list (`.claude/settings.json`)
   only. No workdir confinement, no per-role tool scoping.
6. **Handoff:** a structured task brief (`tasks/_TEMPLATE.md`) with fixed
   `verify:` / `scope:` / `off-limits:` fields that feed the gates.
7. **Goal input:** any form, then a definition-of-ready gate. The orchestrator
   converges the goal, proposes acceptance / team / autonomy mode, and waits for
   an explicit "go".
8. **Cadence:** interactive (wake on `/is`) by default; `/goal` (exit-0 condition
   + round budget) or `/loop` (periodic) per role. A `stop:` / `priority:`
   message clears an active goal. Orchestrator interactive by default; autonomous
   (`/goal` to the whole feature) is an explicit opt-in.
9. **Quality artifacts:** tester captures red + green logs; reviewer produces a
   cited checklist. Default-required; waivable for trivial units.
10. **Deploy safety:** `bin/preflight-deploy.sh` (verify remote + branch + human
    token for prod) and `bin/panic.sh` (+ watchdog).

## Built

**Correctness core.** Ledger + task-brief templates, integrator role,
`verify-unit.sh`, `check-scope.sh`, the CLAUDE.md engineering charter.

**Operator tooling.** `team-env.sh` (per-clone bus port + tmux session, with
optional per-run isolation when `TEAM_RUN_ID` is set), `start-orchestrator.sh`,
`launch-team.sh`, `stop-team.sh` (graceful pass, pid-is-claude guard,
port-scoped bus kill, orchestrator window preserved), `team-status.sh`,
`team-watch.sh`, `team-broadcast.sh` (out-of-band via tmux send-keys),
`usage-wait-check.sh` (roles still in a usage wait),
`team-logs.sh` (per-role history from the durable bus log), `reset.sh`,
`cleanup.sh`, `run.sh` (recovery-aware one-command entry).

**Per-run isolation.** Ledger, task briefs, and role artifacts are per-run under
`$TEAM_DIR`; two `bin/run.sh` invocations in one clone no longer collide. Legacy
single-team mode (no `TEAM_RUN_ID`, state in `.team/`) is unchanged. Covered by
`tests/b9/concurrency-test.sh`.

**Safety.** Minimal deny-list (verified enforced under
`--dangerously-skip-permissions`), `preflight-deploy.sh`, `panic.sh`,
`watchdog.sh`, `worktree.sh`, a Claude Code auto-update block (`DISABLE_AUTOUPDATER`
in `team-env.sh`; deliberate upgrades only, [docs/cc-version-pin.md](./docs/cc-version-pin.md)),
`privacy-scan.sh` with the `bin/hooks/pre-push` hook (content and author/committer
identity of every outgoing commit).

**Dynamic team scaling (B9).** `add-role.sh` / `retire-role.sh` (grow or shrink a
live team by one role, operator-chosen soft cap, no double-spawn, decision-log +
roster line, an operator notice of class `info`), shared spawn/teardown in `bin/lib/team-spawn.sh` +
`bin/lib/roster.sh`, the `## roster` ledger section. Scoping mirrors `cleanup.sh`
(this run's session only, pid-is-claude guard, never touch the bus server).

**Supervisor daemons.** Pure-shell, no Claude API call, so none can be
rate-limited. Lifecycle: started at launch, re-ensured on every orchestrator
(re)start and role add; the tmux-watchdog also restarts the api, compaction,
permission-mode, host-RAM and disk/tmp watchdogs, the observer and the intake
poller if one dies.
- `api-watchdog.sh`: recovers API rate-limit / network stalls (exponential
  backoff, episode-scoped retry count so repeated same-error stalls reach
  give-up and escalate to the orchestrator instead of looping), usage-limit
  outages (indefinite auto-retry, plus one orchestrator wake nudge when a role
  recovers so the team re-dispatches after an outage), holds and releases a
  role in Claude Code's own usage wait, detects wedged roles
  (busy but no token/pane liveness), and reports a role blocked on an
  interactive prompt to the orchestrator, then the operator.
- `tmux-watchdog.sh`: detects tmux-server crash, snapshots panes, self-heals the
  daemons named above.
- `compaction-watchdog.sh`: compacts the orchestrator and top-tier roles early at
  idle boundaries; multi-target, probe-blind backstop if `/context` parsing
  breaks; passive ceiling guard on every window, so a worker wedged at the
  terminal "Compaction failed" state is escalated for retire+respawn.
- `permission-mode-watchdog.sh`: holds every pane in its launch permission mode
  and cancels the auto-mode classifier gate; never confirms a prompt.
- `chrome-supervisor.sh`: un-wedges roles hung on a chrome MCP call.
- Resource guards: host-RAM OOM watchdog and disk/tmp guard (which also rotates
  the run logs). `bin/gates/heavy-work-gate.sh` reads their bands; the heavy-run
  queue (`bin/heavy-run.sh`) asks it before each run, and a role or a brief's
  `verify:` line can call it before heavy local work.
  `/tmp` is measured against the user's quota as well as `df`, and
  a database restore needs 15 GB free on `/`.
- `/tmp` scratch: when `/tmp` trips its band the disk/tmp guard starts
  `bin/tmp-scratch-mover.py`. By default that is a dry run, and the orchestrator is
  told how much scratch of dead sessions could go; with `TMP_MOVER_APPLY=1` in
  `config/tmp-scratch.conf` it is moved to an archive, never deleted. A band held two
  hours becomes one task for the orchestrator.
  `bin/aside-retention.py` (cron) asks each owner once about old archived or
  set-aside scratch; removal is opt-in (`--delete`). The mover needs `lsof` and
  Linux's `/proc`; without `lsof`, or with a docker client or socket that does not
  answer, it moves nothing. A host without docker is fine.

**Tiered model policy + token economy.** `model_for()` is a judgment-density tier
table (top tier for orchestrator / communicator / reviewers / testers /
fact-checkers / architect / analyst; `opus` for work-producing roles;
`sonnet` / `haiku` mechanical), overridable per role or per tier. Each launch
records its model under `$TEAM_DIR/models/<role>`; the observer and compaction
watchdog read those records. `llm-judge.sh` pins headless judging to `sonnet`.
Rationale: [docs/model-policy.md](./docs/model-policy.md).

**Operator surfaces.** The `communicator` role (two-way operator liaison, TUI)
and the B4 remote-control escape-hatch helpers (`inbox.sh`, `approve.sh`,
`team-status.sh --mobile`). B11, the read-only visual
dashboard, was built in May 2026 and removed on 2026-10-19: unmaintained,
unread, about 4 MB of sprite art, and a public HTTP surface to keep closed.

**Operator paging.** `bin/lib/notify.sh` and `bin/notify-operator.sh`: three
classes (`page`, `action`, `info`), maintenance mute, one log line per decision,
a failed push reported to its caller, and the team-crash and wedged-orchestrator
pages made again until delivered
([docs/OPERATOR-PAGING.md](./docs/OPERATOR-PAGING.md)).

**Bus for roles and daemons.** `bin/bus-inbox.py` (one listener and a blocking
reader per role, or the bus follower as a plugin monitor, `plugins/team-bus`;
[docs/BUS-INBOX.md](./docs/BUS-INBOX.md)) and `bin/bus-send.py` (bus messages from
daemons and cron jobs). Progress goes to `bin/status-line.sh`, not the bus; a gate
refuses a worker's progress line to the orchestrator.

**Role launch and context.** The role file in the system prompt, per-role `.env`,
`.args` and MCP server set (`bin/lib/role-launch.sh`); each role in its own systemd
user scope under Claude Code's command memory cap (`bin/role-cap-exec.sh`,
`config/memory-cap.conf`), team daemons outside it (`bin/lib/daemon-scope.sh`);
clear and re-brief at the next dispatch, or by the compaction watchdog when a worker
stays idle at a unit boundary
(`bin/dispatch.sh`, `bin/lib/boundary.sh`, `bin/role-digest.sh`). README "Role
launch", "Clear at the next dispatch" and "Safety and unattended running".

**Observer and capability probe.** `bin/observer.sh` (model-backed adviser and run
audit, recommends only; a Stop hook holds the orchestrator's turn end until the
newest findings are decided) and `bin/capability-probe.sh` (privileged-action
check, [docs/CAPABILITY-PROBE.md](./docs/CAPABILITY-PROBE.md)).

**Nightly maintenance.** `bin/dreamer.sh` (quiescence-gated ledger consolidation)
and `bin/night-janitor.sh` (deterministic expiry), both from cron
([docs/dreaming.md](./docs/dreaming.md)).

**Standing rules and tool gates.** The rules card and the hooks in `bin/hooks/`
([docs/STANDING-RULES.md](./docs/STANDING-RULES.md),
[docs/ENFORCEMENT.md](./docs/ENFORCEMENT.md)). A gate whose check fails refuses
(`bin/lib/hook-py.sh`); a check that allows when it cannot run logs the skip, and
the observer's audit reports it.

**Role helpers.** `bin/tools/` (`probe-env.sh`, `impact-scan.sh`, `red-green.sh`,
`diff-summary.sh`) and `bin/gh-attachments.sh` (issue and PR attachments).

**Non-code substrate.** A reference role library (`researcher`, `writer`,
`editor`, `fact-checker`, `copy-editor`, `peer-reviewer`, `doc-integrator`, plus
legal references) and the pluggable gate library at `bin/gates/` (`structure`,
`link-live`, `cite-resolve`, `md-lint`, `office-wellformed`, `llm-judge`,
`rubric-judge`, `cite-support`) that a non-code unit's `verify:` line wires.
