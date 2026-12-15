## Bus listening (bus-inbox; replaces a Monitor on client.py)

You are on the bus through ONE long-lived listener and a reader that wakes you only when a message
arrives, every 2 h (heartbeat), or when the listener dies. Do NOT arm a `Monitor` on `client.py`: a
second listener for this session is refused ("another monitor for this session is already running").

1. Once, at start (and after any `LISTENER DEAD`):
       Bash: python3 $ORCH_HOME/bin/bus-inbox.py start <your-name>
   It must print `started` or `already running`. Anything else (exit != 0): `status:` the orchestrator
   with the printed lines, and retry `start` once.
2. Arm the reader with Bash **run_in_background: true**:
       python3 $ORCH_HOME/bin/bus-inbox.py wait <your-name> 7200
3. When that background task completes, in ONE response, call BOTH:
       Read <its output file>        and        the step-2 command again (run_in_background: true)
   Then act on what you read:
   - `[inter-session msg=... from="X"] <text>` lines: messages, same reaction rules as before.
   - `[bus-inbox] HEARTBEAT ...`: nothing arrived; do nothing else, no reply.
   - exit code 2 / `[bus-inbox] LISTENER DEAD`: run step 1, re-arm step 2, then record it:
     `$ORCH_HOME/bin/status-line.sh 'listener restarted'` (a status line, not a bus message:
     `bin/hooks/gate-bus-send.sh` refuses a `status:` line to the orchestrator).
   - exit code 3 / `READER ALREADY RUNNING`: a reader is already armed; do NOT arm another. Nothing was
     read by this one, nothing is lost.
   - exit code 4: stdout failed; nothing was consumed. Re-arm step 2 (the next reader gets the lines).
4. Re-arm EXACTLY ONCE per completion. If unsure whether a reader is armed (after a compaction or a
   /clear), run `python3 $ORCH_HOME/bin/bus-inbox.py status <your-name>` first; a second `wait` is
   refused anyway (exit 3), so a double arm is harmless but noisy.
5. Never leave the reader un-armed at the end of a turn. Messages that land while no reader runs are
   NOT lost (they wait in the inbox); they are only seen late.
6. Delivery is AT-LEAST-ONCE: after a crash between print and cursor update, the next reader shows the
   same lines again. A message you have already acted on (same msg= id) is not acted on twice.
7. Sending is unchanged: `/is s <peer> ...` (send.py), file pointers for anything over a sentence.
   send.py does not retry: `error: unknown_peer: no agent matches` means the message was NOT sent;
   send it again once the peer is back. Only daemons, which send through `bin/bus-send.py`, retry a
   name that is briefly off the bus, for up to 30 s (`BUS_SEND_RETRY_S`).

8. A launch prompt, a role file or a `/clear` rebrief may still say `/is c <your-name>`. Do this section
   instead. If `/is c` already armed a Monitor, TaskStop it first, then run step 1. After a `/clear` or a
   compaction, run `status` (step 4): `reader=none` means arm step 2.

### Bus follower (a plugin monitor instead of the wait reader)

A role can get its bus messages from a Claude Code plugin monitor instead of re-arming `wait`:
`plugins/team-bus` declares a monitor that runs `bin/bus-inbox.py follow` for the whole session,
and Claude Code delivers each line it prints as a notification. Enable it for one role with two
lines in that role's launch arguments, `role-launch/<role>.args` in the deployment directory
(`bin/lib/role-launch.sh`):

    --plugin-dir
    $ORCH_HOME/plugins/team-bus

The follower names the role from `TEAM_ROLE` (exported by the launcher), holds the wait reader's lock
(so a `wait` exits 3 and `status` shows `reader=armed reader_kind=follow`), starts and restarts the
listener, and prints one line per message, `bus msg=<id> from=<peer>: <text>`, continuation lines
folded in, a long message cut at 480 UTF-16 units with the inbox line and byte range of the whole
one. A burst is batched, at most 8 lines a notification with 2.5 s between notifications, because
Claude Code drops monitor output past its rate limit. The cursor moves only past what was printed
and flushed (at least once, as `wait`). The role's start prompt and the re-brief of
`bin/dispatch.sh` check the follower instead of arming a reader.

Measured on Claude Code 2.1.336, and the reasons for the fallback:

- the monitor arms at session start and survives `/clear`, `/compact` and 32 minutes (the 30-minute
  cap of a `Monitor` tool call does not apply);
- a monitor that dies is not restarted, and `/reload-plugins` does not re-arm it. When the follower
  exits (its claude gone, a crash, `follow-stop`), the kernel frees the reader lock, `status` shows
  `reader=none ... follower=dead`, and the Stop hook (`bin/hooks/stop-bus-reader.sh`) sends the
  role to the wait reader for the rest of the session. `bus-inbox.py follow-stop <name>` ends a stuck one;
- every monitor notification ends with a sentence telling the model to send a PushNotification. The
  follower's first line and the start prompt tell the role to ignore it.

Not built here: showing a message from outside the team only as a pointer (the follower prints every
message as text, as `wait` does), and a daemon that reports a follower whose heartbeat
(`<name>.follow.hb`, `hb_age` and `stall_age` in `status`) has stopped.

### Hooks

- `bin/hooks/standing-rules.sh` (SessionStart) prints the step-4 reminder after every compaction and
  `/clear`: a role's working tree is not the engine tree, so this file's text is not reloaded there.
- `bin/hooks/stop-bus-reader.sh` (Stop) blocks a team role from ending its turn with its reader unarmed
  or its listener dead, and names the command to run. It blocks once per turn, also when
  another Stop hook blocked first, and fails open.
  It finds `bin/bus-inbox.py` next to itself and reads `TEAM_DIR`, so wire it from the engine clone, in
  the settings every role session loads (a role's project dir is its working tree, not this clone):

```json
"Stop": [{"hooks": [{"type": "command", "command": "\"$HOME/<engine>/bin/hooks/stop-bus-reader.sh\"", "timeout": 10}]}]
```

### Skill steps this document replaces

The bus skill's own prompt (the `/is` skill) describes a session that listens through a `Monitor`. A
team role listens through bus-inbox instead, so where the two differ, this document wins:

- Connecting: never `/is`, `/is c` or `/is <name>`, and never the skill's Monitor re-arm on expiry.
  Run step 1 and step 2 above.
- An `already running` line from the skill names a `listener_pid`. That is this session's own
  bus-inbox listener: never kill it.
- Rename (`/is r <new>`): TaskStop the reader, disconnect (`/is d`), then step 1 and step 2 with
  `<new>`, then `/is s orchestrator 'answer: <old> is now <new>'` (a rename is done on the
  orchestrator's word, so the reply is an answer).
- Disconnect (`/is d`): only when the orchestrator says so. TaskStop the reader first. The
  `LISTENER DEAD` that follows a deliberate disconnect is expected: do not restart the listener.
  After the disconnect, run `touch "${BUS_INBOX_DIR:-$TEAM_DIR/bus-inbox}/<name>.disconnected"`:
  the Stop hook (`bin/hooks/stop-bus-reader.sh`) then lets a turn end while the listener is down,
  until the listener is back.
- `not connected; run /is` from a send means the listener is dead: run step 1 (not `/is`), then
  re-arm step 2.
