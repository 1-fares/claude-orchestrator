# A separate GitHub identity for the team

A team that acts on GitHub as a person's account (often the operator's, often
an admin) has three problems: GitHub's records cannot tell the team's actions
from the person's, the token on the host is long-lived and readable by the team,
and admin rights let the team step over branch protection that binds everyone
else. This document describes the alternative one deployment moved to: a GitHub
App without admin rights, with tokens minted on the host by root, approvals given
by instruction instead of on GitHub, and branch protection that lets the App merge
through pull requests only. Measured facts are marked as such; they come from a
throwaway repository and a live deployment.

This repository has no merge gate and nothing keyed on a GitHub login, so the
only code shipped for this is the token tool in `tools/github-app-token/`
(optional, run as root on the host). The login configuration, approval by
instruction and the branch-protection design below are for a deployment that has,
or adds, a gate on `gh pr merge`.

## Why an App, not a machine user

- The long-lived secret, the App's private key, can be readable by root only. The
  team sees installation tokens, which expire after one hour.
- An installation token can hold `Checks: read`. A fine-grained personal access
  token cannot (the permission does not exist for it), so a team on such a token is
  refused by `gh pr checks`, `statusCheckRollup` and the check-runs API.
- An App uses no seat and needs no e-mail address, password, second factor or token
  rotation by a person.
- A private App installs only on the account that owns it. Repositories under a
  second owner (an organisation for the product, another for the team's own
  engine) need a second App; the token tool mints for several.

A machine user is the fallback if an App token breaks something the team needs:
it behaves like a human collaborator, but keeps the check-run blindness, costs a
seat and puts an account and its second factor on a person.

Repository permissions for the App: Actions read and write, Checks read, Commit
statuses read, Contents read and write, Issues read and write, Metadata read, Pull
requests read and write, Workflows read and write, Administration read (to read
branch protection). Organisation: Projects read and write if the team uses
projects. Not: Administration write, Secrets, Environments, organisation
administration.

## What changes when the team acts as an App

- **Logins.** One App bot shows under three spellings, depending on the reader
  (measured): the REST `.user.login` of an issue, PR, comment or review is
  `<slug>[bot]`; `gh ... --json author` gives `app/<slug>`; `gh ... --json reviews`
  or `comments` and a raw GraphQL `author { login }` give `<slug>`. A check that
  compares logins must accept all three.
- **Commit identity.** GitHub attributes a commit to the bot through the address
  `<bot user id>+<slug>[bot]@users.noreply.github.com` with the name
  `<slug>[bot]`. Set it in every clone and worktree the team commits from (and in
  a clone template, if new clones are made from one); otherwise commits keep
  showing the person whose address the clones carry.
- **"Who am I".** `GET /user` (`gh api user`, the account line of `gh auth status`)
  is a user endpoint. Do not use it to find out whether a login is the team's; read
  the configuration file below.
- **Issue attachments.** An installation token gets HTTP 404 on
  `https://github.com/user-attachments/files/...` (measured). The token tool has a
  root-only `attachment` command that downloads with a classic token kept outside
  the team's reach; image attachments in signed `private-user-images` URLs need no
  token.
- **Issue deletion** needs admin rights: the App gets FORBIDDEN on GraphQL
  `deleteIssue` and can close an issue as not planned (measured).
- **Workflows with an actor allow list** (for example an AI review workflow with
  `allowed_bots`) skip the App's PRs and issues until `<slug>[bot]` is listed.
- **Production deploys.** A non-admin identity with `Actions: write` can still
  dispatch a deploy workflow. Environment required reviewers are not available for
  private repositories on every plan; where they are not, the GitHub-side lever is
  a first workflow step that fails when `github.triggering_actor` is the App.

## The team's logins come from one file

Every check that asks "is this login the team?" reads one configuration file; no
script keeps a login of its own, and no gate keys on a person's login. Two lists:

```sh
# Logins the team ACTS as now: it opens PRs and issues, comments, reviews and merges under these.
TEAM_GH_ACTORS="example-team[bot] example-team-engine[bot]"
# Logins that AUTHORED team PRs and issues before the switch: still team authors, never the team acting now.
TEAM_GH_LEGACY_AUTHORS="example-person"
```

List each bot once in its REST form `<slug>[bot]`; the reader expands it to the
three spellings. Until the cut-over the person's login is in both lists; at the
cut-over it leaves `TEAM_GH_ACTORS`, so from then on a review, comment or approval
by that login is the person's own. A merge gate then stops asking "is the author
the operator's login" and asks "is the author in the team's author set".

## Approval by instruction

The people who may approve the team's PRs tell the team that a PR is approved,
instead of approving it on GitHub. The team records the instruction; the merge
gate accepts the record in place of an approving GitHub review.

- **Approvers file**, one line per person: the name used in approval lines, the
  GitHub login (for an approval given as a PR comment), the bus senders whose
  messages carry this person's words, the chat user id the deployment's chat
  poller records. A listed approver with no identity at all is refused.
- **Approvals file**, one line per approval, appended by the orchestrator, committed
  and pushed; never edited or removed, and a new head needs a new line:

  ```
  <owner/repo>#<n> <base> <40-hex head sha> approved-by=<name> action=<approve|merge> source=<channel>:<ref> at=<UTC> [ci=override]
  ```

  `action=approve` counts as an approving review on that head; `action=merge` also
  lets the team merge where the deployment reserves merging to people;
  `ci=override` only when the approver said so. `source` names a record the gate
  can look up: a bus message id, a chat message id from the poller's inbound
  record, or the id of a PR comment by the approver's login. An instruction given
  by phone or in person has no record; the approver repeats it in one of these.
- **The gate reads both files from the pushed branch** (`git show
  <remote>/<branch>:<file>`), never from the working tree, so a line the team
  wrote but did not push counts for nothing.
- **The gate accepts a line only when** the PR is open on the base the line
  names; the merge pins the head (`--match-head-commit <sha>`) and the head is the
  line's; CI on that head passed, unless `ci=override`; the cited record exists,
  comes from that approver and names the PR; and, on a production branch, the
  approver is one of the names the deployment allows there (for example only the
  owner). Any other check the gate already makes (a second role's test record, a
  lock-file exemption) still applies.
- **`--admin` only under such a line.** With any ruleset on a branch, GitHub
  reports a PR the App may merge as BLOCKED, and `gh pr merge` refuses on the
  client side before calling GitHub; `gh pr merge --admin` (or REST `PUT
  /repos/{owner}/{repo}/pulls/{n}/merge` with `sha`) makes the call, and GitHub
  accepts it within the App's bypass rights (measured). `--admin` gives the App
  nothing beyond that: it still cannot push directly, force-push or delete a
  protected branch (measured). The gate therefore refuses `--admin` everywhere
  except where a valid approval line covers the merge.

## Branch protection: people unchanged, the App only through pull requests

Goal: the App can merge a PR without a GitHub approval and past a failing check
(when the team's own gate allows it), but cannot push directly, force-push, delete
a protected branch or change settings; every person keeps exactly the rights they
had. Classic branch protection cannot express that for an App, so two repository
rulesets are layered on it (rulesets on private repositories of an organisation
need GitHub Team or higher; all applicable rules are enforced, the most
restrictive wins).

| Layer | Content | Bypass |
|---|---|---|
| Classic branch protection | the human rules as they are (reviews, last-push approval, admins); the required checks move out to ruleset A | `bypass_pull_request_allowances.apps`: the App's slug, added |
| Ruleset A, required checks | `required_status_checks` with the checks the classic rule required | admin role and organisation admins `always`; the App (actor type `Integration`, its App id) `pull_request`: it may bypass only when merging a pull request |
| Ruleset B, the App only through pull requests | `deletion`, `non_fast_forward`, `pull_request` with 0 approvals, on every protected branch | the human repository roles (admin, maintain, write) and organisation admins, all `exempt`: the ruleset is never evaluated for a person. The App is not a bypass actor |

Why classic protection alone is not enough (tested on a throwaway repository): an
App in the classic pull-request bypass list **can push directly** to the branch
("Bypassed rule violations") and cannot merge past a failing classic required
check.

Measured with the layered design, App token: merge of an unapproved PR with a
failing check through `gh pr merge --admin`: merged. Direct push, force push,
branch deletion: refused ("Changes must be made through a pull request", "Cannot
force-push to this branch", "Cannot delete this branch"). Changing branch
protection, rulesets, repository settings or collaborators: HTTP 403 "Resource not
accessible by integration". Reading branch protection, branch rules and check
runs: works. For the operator's admin account the outcome of every push, force
push and merge was the same as before the change.

Ruleset B as a payload (`gh api -X POST repos/<owner>/<repo>/rulesets --input
ruleset-b.json`); read the repository role ids on your organisation first
(GraphQL `bypassActors { repositoryRoleName repositoryRoleDatabaseId }` on a
ruleset that lists the roles; on the organisation measured they were admin 5,
maintain 2, write 4):

```json
{
  "name": "team App: changes only through pull requests",
  "target": "branch",
  "enforcement": "active",
  "conditions": {"ref_name": {"include": ["refs/heads/main", "refs/heads/dev"], "exclude": []}},
  "rules": [
    {"type": "deletion"},
    {"type": "non_fast_forward"},
    {"type": "pull_request", "parameters": {
      "required_approving_review_count": 0, "dismiss_stale_reviews_on_push": false,
      "require_code_owner_review": false, "require_last_push_approval": false,
      "required_review_thread_resolution": false, "allowed_merge_methods": ["merge", "squash", "rebase"]}}
  ],
  "bypass_actors": [
    {"actor_type": "RepositoryRole", "actor_id": 5, "bypass_mode": "exempt"},
    {"actor_type": "RepositoryRole", "actor_id": 2, "bypass_mode": "exempt"},
    {"actor_type": "RepositoryRole", "actor_id": 4, "bypass_mode": "exempt"},
    {"actor_type": "OrganizationAdmin", "actor_id": 1, "bypass_mode": "exempt"}
  ]
}
```

Ruleset A has the same shape with one `required_status_checks` rule and the
bypass actors `{"actor_type": "RepositoryRole", "actor_id": 5, "bypass_mode":
"always"}`, `{"actor_type": "OrganizationAdmin", "actor_id": 1, "bypass_mode":
"always"}` and `{"actor_type": "Integration", "actor_id": <App id>,
"bypass_mode": "pull_request"}`. The classic rule is the current one read with
`GET .../branches/<b>/protection`, converted to the `PUT` form, with
`required_status_checks` set to `null` and the App's slug added to
`bypass_pull_request_allowances.apps`.

Apply per repository in this order: ruleset B (it blocks the App's direct pushes
before the App gets the classic bypass), ruleset A, then the classic `PUT`. Keep
the `PUT` form of today's classic rule as the rollback; roll back in the reverse
order: classic first (the checks return to the classic rule and the App leaves
it), then delete ruleset A, then ruleset B. Check afterwards with
`gh api repos/<owner>/<repo>/rulesets/<id> --jq .current_user_can_bypass`: an
admin reads `always` on A and `exempt` on B; an App token reads
`pull_requests_only` on A and `never` on B.

## The token tool

`tools/github-app-token/` (optional; nothing in the orchestrator depends on it).
A root systemd timer mints an installation token per App every 30 minutes from
root-only private keys into files the team user can read; a `gh` wrapper and a git
credential helper pick the token by repository owner; `cutover` switches the team
user's `gh` and `git` to the tokens and `rollback` undoes it. The minter's header
(`github-app-token.sh`) lists every command, file and exit code; its test
(`tests/github-app-token.test.sh`) runs as an ordinary user against a stand-in
GitHub API on 127.0.0.1 and never touches the live git configuration.

**Install.** Create a GitHub App for each owner the team works in and install it
there. Put each private key in `/etc/github-app-token/` (root, 0600; directory
0700). Run `sudo bash tools/github-app-token/install.sh`: the first run places
`/etc/github-app-token.conf` and stops, because no `user` is set. Set
`user <team user>` and one `app <owner> <app id> <installation id> <key path>` line
per installation (the first line's owner is the default for `gh`), optionally
`page-cmd` or `ntfy-url-file`, `local-repo` lines and `attachments-source`, and run
`install.sh` again: it installs the program, the wrapper, the helper, the units and
the log, enables the timer and mints once. `sudo github-app-token status` shows the
tokens, their expiry, the failure marker, paging and the cut-over state;
`sudo github-app-token check` uses each token once and lists the repositories it
reaches. A failed mint keeps the previous token (valid until its expiry), writes a
marker the team user can read, and pages through `page-cmd`.

**Cut-over and rollback.** `sudo github-app-token cutover` links the wrapper as
`/usr/local/bin/gh`, sets the helper for https://github.com in the team user's
global git configuration (with `credential.useHttpPath`, so the helper sees the
owner), and removes the repository-local `credential.helper` entries of the
`local-repo` list. It saves everything it changes first, then checks as the team
user that `git credential fill` returns each owner's token and that `gh` resolves
to the wrapper, and rolls back at once if a check fails. It refuses on stale or
missing tokens, a missing wrapper or helper, or an existing `/usr/local/bin/gh` it
does not own. `sudo github-app-token rollback` removes the link and restores each
configuration file byte for byte when nothing else changed it since; otherwise it
restores only the keys cut-over changed. Sessions started before the switch keep
the old `gh` until restarted. The wrapper never falls back to the account stored
in `gh`'s own configuration: no token file is exit 4.

**Attachments.** `sudo -n github-app-token attachment <url> <absolute path>`
downloads one `github.com/user-attachments` file with a classic personal access
token (repo scope, an account that can read the issues) kept root-only in
`attachments-token`. It accepts only `github.com/user-attachments/files|assets/...`
URLs (sent with the token) and signed `private-user-images.githubusercontent.com`
URLs (sent without one); redirects are https only and never carry the token to
another host. The output must lie in an existing directory under `attach-root`
(default the team user's home), outside any git work tree, with a plain file name;
downloads run one at a time through a root-only staging file within a size and a
time limit, the file is placed by the team user with mode 0600, and every call is
logged without the URL's query. With `attachments-source` set, cut-over moves the
team user's own copy of that token into the backup, so the team's normal tools
hold no classic token.

Commands run as the team user from root go through
`setpriv --reuid --regid --init-groups`, so they keep the user's supplementary
groups (README, "Crash recovery").
