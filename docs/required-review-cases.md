# Required review cases

The internal review of a change (the implementer's skeptic sub-agents, see
`docs/review-ready-pr.md` and `docs/verification-disciplines.md`) covers every
class below, or states why a class does not apply. The list was built from the
findings that external reviewers (people, and AI code reviews that a person asked
for) raised on one deployment's pull requests over three months, grouped by
kind. Before the list existed, a trial showed the team and fresh agents missing
the same cases: a free-form skeptic prompt finds what the sub-agent happens to
think of. A list of classes, each with a trigger and the test it asks for, makes
the review repeatable and lets a script check that it was done.

## The block

Every PR body carries a `## Required cases` section, from that heading to the
next `## ` heading. The skeptic writes it after checking each class against the
diff; the implementer writes the tests it names before pushing. One line per
class, in this form:

```
<n>: covered: <test path>::<test name>
<n>: covered: <test path>::<test name>; <test path>::<test name>
<n>: n/a: <reason of at least 12 characters>
```

- `<n>` is the class number below. Every class 1 to N appears exactly once; an
  unknown or repeated number fails. A leading `- ` is allowed. Other lines in the
  section must not start with a digit.
- **Covered** means: the test is in this PR, fails on the base branch, passes on
  the head, and runs in CI (class 5). The path must be one of the PR's changed
  files and look like a test file (`test`, `spec`, `__tests__` or a `tests/`
  directory in the path, or a `...Test.<ext>` / `...Spec.<ext>` file name). A
  class that an existing, unchanged test already covers is written as `n/a:`
  naming that test.
- **When a class applies:** when its trigger ("When:") matches the diff. When
  unsure, it applies. `n/a:` is for a class whose trigger does not match; the
  reason says why.

Checked by `bin/lib/required_cases.py`, run by `bin/gates/required-cases.sh`
(header: usage, exit codes, configuration). The checker reads the form only:
whether the named test exercises the class is for the skeptic and the reviewer
to judge. It counts the classes from the numbered bold lines below; keep that
form when a class is added or removed, and keep the numbers 1 to N in order.

**When the block is not checked** (`config/required-cases.conf`): a PR created
before the deployment's cut-over time (`REQUIRED_CASES_CUTOVER`; PRs that were
open before the list was adopted); a promotion PR, from a release or cherry-pick
branch (`REQUIRED_CASES_PROMOTION_HEADS`) into a release branch
(`REQUIRED_CASES_PROMOTION_BASES`), whose code was reviewed on its way to the
integration branch; and a PR that changes only Markdown or lock files.

## Classes

Ordered by how many pull requests had external findings in the class, most
first.

1. **Existing data, existing callers, rollout.** When: a migration, a stored column or document shape, a default, an API response or parameter, a queue message, or the meaning of a status changes.
   - Test: run the new code and the migration on rows written under the old rules (nulls in new columns, rows created by an import or another path, values from the previous release); the old consumer with the new message and the new consumer with the old message; the changed endpoint called the way the unchanged client calls it; a rerun after a failed migration; a rollback after new rows exist.
   - Covered: one test per old row shape the code reads and per changed message or endpoint, or the query showing that the old shape does not exist.
2. **Access, tenant scope, data exposure.** When: a route, guard, tenant-scoped query, cross-tenant lookup, download, outbound message or log line carrying record data changes.
   - Test: a role-by-route matrix asserting the status and the persisted effect; the same request for a record of another tenant; a direct-id request for a hidden, superseded or pending object; outbound text and logs scanned for personal data and secrets; HTML-special characters in interpolated values.
   - Covered: per changed route, one allowed and one refused case per role class; per tenant-scoped query, one cross-tenant case.
3. **Every path applies the same rule.** When: a check, gate, normalisation or side effect (an audit row, a change flag) is added on one route, writer or reader.
   - Test: enumerate every writer and reader of the same field (routes, workers, bulk paths, scheduled jobs, client menus) and test the rule on each; give the check and its consumer (validator and persister, gate and exporter, upload filter and renderer, client and server) the same edge value and assert that they agree.
   - Covered: the PR lists the enumerated paths, each with a test or a reason.
4. **Client state after a refused, failed or late request.** When: a form, upload, button, save, filter or any request whose answer updates the screen changes.
   - Test: a component test where the request is refused (4xx), fails (5xx or network), is cancelled, or answers after the user switched record, tenant or account; assert the shown values, the stored state and which actions are enabled.
   - Covered: one test per outcome; no action enabled while a refused item is present; nothing from an earlier record, user or tenant survives; Cancel restores the previous value.
5. **Tests that prove the change.** When: every PR.
   - Test: each new test fails on the base branch and passes on the head; it runs in the CI workflow as configured (not skipped for a missing database, service or extension); it asserts the produced artefact (file content, rendered document, message body, a query on the real database engine) and the success response, not only "the error is not X"; it creates its own fixtures and deletes only them.
   - Covered: each acceptance criterion of the issue is named with the test that asserts it, with the fail-before and pass-after runs.
6. **Record lifecycle sequences.** When: replace, delete, archive, publish, unpublish, re-send, reopen or the status derivation of a versioned record changes.
   - Test: each operation after each other operation, in both orders, including archived, soft-deleted and pending versions; after each sequence, assert every reader (list, history, export, report, download).
   - Covered: a state-by-operation table with a test or a reason for each cell the change reaches.
7. **Failure reported as success.** When: a script, workflow step, health or verification check, migration, external call, catch or fallback is added or changed.
   - Test: make the dependency fail (non-zero exit, HTTP 200 with an error body, timeout, missing permission or extension) and assert that the step fails and names the cause.
   - Covered: no catch, fallback or `|| true` without such a test; every verification step has a case where it must fail.
8. **Dates, periods, time.** When: dates, periods, validity ranges, timestamps or ordering by time are read or written.
   - Test: rows covering part of a month; undated and open-ended rows; a selection spanning several months; a period evaluated after the run date; month and year boundaries; years before 1000 and timestamps without an offset; a client time zone west of UTC; two events in the same second; delayed processing ordered by receipt time.
   - Covered: each applicable case has a test; the PR names the timestamp that orders events.
9. **Null, empty, malformed input.** When: input is accepted or a stored value is read.
   - Test: null, the empty string, padded whitespace, another letter case, the string "false", "-1e2" and "-.5", unknown enum values, a missing optional field, an explicit null for a NOT NULL column.
   - Covered: a value table per changed field with the expected response; no 500 for invalid input.
10. **Failure or interruption between steps.** When: two or more writes or external effects run in sequence, or a job runs long or unattended.
    - Test: a failure after each step, then the next run; SIGTERM during each wait (health wait, lock wait, poll); a job cancel; a run without a terminal; a crashing service under its restart policy.
    - Covered: per step boundary, the state left behind and the next run are asserted; every wait has a timeout.
11. **Concurrent requests, check-then-act.** When: code reads, decides, then writes (gate then export, freshness check then enqueue, preview then commit), or takes locks.
    - Test: two real database transactions interleaved at the decision point; the same rows locked by every writer in one order.
    - Covered: one interleaving test per check-then-act pair; the PR states the lock order.
12. **Retries, duplicates, late messages.** When: queue messages, outbox rows, emails, alerts, sweeps, time windows or idempotency keys change.
    - Test: the same message twice; an old message after a newer one; a worker that dies before the outcome is recorded; a retry after the sweep window; a no-op update; a lost response, then a retry.
    - Covered: the final state is asserted per case; no duplicate send, no earlier result over a later one, nothing aged out without a final status.
13. **Identity, duplicates, matching.** When: records are matched by a key, one-to-many tables are joined, rows are deduplicated, or client state is keyed.
    - Test: two rows with the same name, email, code or creation time; several children per parent; a key reassigned between a dry run and the commit; rows keyed by array index after an insert or a delete.
    - Covered: per ambiguous match, a test showing the chosen record or a refusal.
14. **Volume and limits.** When: a list is rendered, logged, posted or queried, or a call is made per item.
    - Test: one item over each limit (page size, message section, scan size, log cap); a list long enough to scroll; the query count for N items.
    - Covered: items over a limit stay deliverable or are reported; no per-item query over unbounded input.
15. **Fields the user cannot see or edit.** When: a form or API hides, disables or omits fields, or a save sends a partial payload.
    - Test: save an untouched form and assert the stored data is unchanged; save as a role that cannot edit a field and assert that the field is neither overwritten nor validated against that role; save again a stored value the user could not have entered.
    - Covered: one test per hidden or disabled field group the change touches.
16. **Money.** When: amounts, rates or currencies are computed, stored, compared or shown.
    - Test: negative amounts and credit notes, partial refunds, zero, sub-cent values, an override beside a computed value, mixed currencies with a missing rate history, a rate stored at the time against the current rate.
    - Covered: each applicable case asserts the final amount on the produced document or export.
17. **Uploaded and attached files.** When: files are accepted, referenced, merged, archived or sent.
    - Test: content that does not match the name or MIME type (a PNG named .pdf); an archive; a file attached by reference; an id and a URL that name different objects; the size after compression and summed across several files; a password-protected document.
    - Covered: the type is decided by content on every path that adds a file; the delivered result is asserted, not only the upload response.
