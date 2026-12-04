#!/usr/bin/env bash
# required-cases.test.sh: bin/lib/required_cases.py checks the `## Required cases` block of a PR body against
# docs/required-review-cases.md and the changed files; bin/gates/required-cases.sh reads the PR (GitHub or a local
# branch) and applies the exemptions (cut-over, promotion PR, Markdown or lock files only) first. Each rule fails on a
# planted positive and passes on its control; exit 2 (cannot check) is kept apart from exit 1 (block fails).
# HERMETIC: inputs are process substitutions and environment variables; GitHub is an exported shell function; the
# local mode runs against a bare repository built with git plumbing under ~/.cache/orch-tests (fixed dates, so a
# rerun rebuilds the same commits and the directory does not grow). No network, no bus, no tmux.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
C="$repo/bin/lib/required_cases.py"
G="$repo/bin/gates/required-cases.sh"
DOC="$repo/docs/required-review-cases.md"
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
# The gate reads the clone's config; the tests set every key in the environment instead, and point
# REQUIRED_CASES_CONF at an empty file so a local/ override in this clone cannot change the results.
export REQUIRED_CASES_CONF=/dev/null
unset REQUIRED_CASES_FILE REQUIRED_CASES_CUTOVER REQUIRED_CASES_PROMOTION_BASES REQUIRED_CASES_PROMOTION_HEADS \
      REQUIRED_CASES_LOCK_FILES REQUIRED_CASES_GH DEPLOY_DIR

CASES3='# fixture case list

1. **Alpha.** When: a.
   - Test: t.
2. **Beta.** When: b.
3. **Gamma** When: c.
'
FILES='src/a.ts
src/__tests__/a.test.ts
tests/b_check.py
src/contest.ts
src/latest.spec.ts
src/UserServiceTest.java
'
# chk <body> [files] [cases text]: sets RC and OUT (not in a subshell, so both survive).
chk() {
  OUT="$(python3 -I "$C" --body <(printf '%s' "$1") --files <(printf '%s' "${2-$FILES}") \
         --cases <(printf '%s' "${3-$CASES3}") 2>&1)"; RC=$?
}
saw(){ grep -qE -- "$1" <<<"$OUT"; }
blk(){ printf '## Required cases\n'; printf '%s\n' "$@"; }
GOOD1='1: covered: src/__tests__/a.test.ts::refuses an old row'
GOOD2='2: n/a: no stored data or message shape changes'
GOOD3='3: n/a: one route only, no sibling writer exists'

echo "-- checker: pass and its controls --"
chk "$(printf 'Closes #1\n\n'; blk "$GOOD1" "$GOOD2" "$GOOD3"; printf '\n## Test matrix\nx\n')"
[ "$RC" = 0 ] && saw '^required cases: 3 classes, 1 covered, 2 n/a$' && ok "valid block -> exit 0 with the summary" || no "valid block: rc=$RC $OUT"
chk "$(blk "- $GOOD1" "- $GOOD2" "  - $GOOD3")"
[ "$RC" = 0 ] && ok "lines with a leading '- ' are accepted" || no "bulleted lines: rc=$RC $OUT"
chk "$(blk 'Checked against the diff by one skeptic.' "$GOOD1" '' "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && ok "a prose line and a blank line in the block are ignored" || no "prose line: rc=$RC $OUT"
chk "$(blk "$GOOD1" "$GOOD2" "$GOOD3" | sed 's/$/\r/')"
[ "$RC" = 0 ] && ok "CRLF line ends (a body edited on GitHub) pass" || no "CRLF: rc=$RC $OUT"
chk "$(blk '1: covered: `src/__tests__/a.test.ts`::`refuses an old row`' "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && ok "backticks around the path and the test name are accepted" || no "backticks: rc=$RC $OUT"
chk "$(blk '1: covered: ./src/__tests__/a.test.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && ok "a leading ./ on the covered path is accepted" || no "./ path: rc=$RC $OUT"
chk "$(printf '## Required cases  <!-- docs/required-review-cases.md -->\n'; printf '%s\n' "$GOOD1" "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && ok "the heading with a trailing HTML comment (the review-ready template) is the block" || no "template heading: rc=$RC $OUT"
chk "$(printf '## Required cases checked\n'; printf '%s\n' "$GOOD1" "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw "no '## Required cases' block" && ok "a heading with other words after it is not the block" || no "other heading: rc=$RC $OUT"

echo "-- checker: missing block, missing, duplicate and unknown classes --"
chk "$(printf 'Closes #1\n## Adversarial review\n1: covered: src/__tests__/a.test.ts::x\n')"
[ "$RC" = 1 ] && saw "no '## Required cases' block" && ok "no block -> exit 1" || no "no block: rc=$RC $OUT"
chk "$(blk "$GOOD1" "$GOOD3")"
[ "$RC" = 1 ] && saw '^class 2 \(Beta\): no line$' && ok "class 2 missing -> exit 1, names the class" || no "missing class: rc=$RC $OUT"
chk "$(blk "$GOOD1" "$GOOD2" "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw '^class 2 has more than one line$' && ok "class 2 twice -> exit 1" || no "duplicate: rc=$RC $OUT"
chk "$(blk "$GOOD1" "$GOOD2" "$GOOD3" '4: n/a: there is no class four at all')"
[ "$RC" = 1 ] && saw '^unknown class number 4 ' && ok "class 4 of a 3-class list -> exit 1" || no "unknown 4: rc=$RC $OUT"
chk "$(blk '0: n/a: there is no class zero at all' "$GOOD1" "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw '^unknown class number 0 ' && ok "class 0 -> exit 1" || no "unknown 0: rc=$RC $OUT"
chk "$(blk "$GOOD1" "$GOOD2"; printf '## Notes\n%s\n' "$GOOD3")"
[ "$RC" = 1 ] && saw '^class 3 \(Gamma\): no line$' && ok "a line after the next '## ' heading is outside the block" || no "block end: rc=$RC $OUT"
chk "$(blk "$GOOD1"; blk "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'more than one' && ok "two '## Required cases' headings -> exit 1" || no "two headings: rc=$RC $OUT"
chk "$(blk '1. covered: src/__tests__/a.test.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw "^line '1\. covered" && saw '^class 1 \(Alpha\): no line$' && ok "'1.' instead of '1:' -> exit 1, the line is named" || no "malformed: rc=$RC $OUT"
chk "$(blk '1: done: src/__tests__/a.test.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw "^class 1: 'done:" && ok "a kind other than covered or n/a -> exit 1" || no "bad kind: rc=$RC $OUT"

echo "-- checker: covered entries --"
chk "$(blk '1: covered: src/__tests__/other.test.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'covered path src/__tests__/other.test.ts is not among the changed files' \
  && ok "a covered path not in the changed files -> exit 1" || no "path not changed: rc=$RC $OUT"
chk "$(blk '1: covered: src/a.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'covered path src/a.ts does not look like a test file' && ok "a changed path that is not a test file -> exit 1" || no "not a test: rc=$RC $OUT"
chk "$(blk '1: covered: src/contest.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'src/contest.ts does not look like a test file' && ok "'test' inside a word (contest.ts) is not a test file" || no "contest.ts: rc=$RC $OUT"
chk "$(blk '1: covered: src/UserServiceTest.java::rejects null' "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && ok "a CamelCase ...Test.java file is a test file" || no "CamelCase test: rc=$RC $OUT"
chk "$(blk '1: covered: src/__tests__/a.test.ts::refuses an old row; tests/b_check.py::test_old_worker; src/latest.spec.ts::x' "$GOOD2" "$GOOD3")"
[ "$RC" = 0 ] && saw '1 covered, 2 n/a' && ok "three covered entries separated by '; ' -> exit 0" || no "several entries: rc=$RC $OUT"
chk "$(blk '1: covered: src/__tests__/a.test.ts::x; src/a.ts::y' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'covered path src/a.ts does not look like a test file' && ok "one bad entry among several -> exit 1, names it" || no "one bad entry: rc=$RC $OUT"
chk "$(blk '1: covered: src/__tests__/a.test.ts' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw "entry 'src/__tests__/a.test.ts' is not" && ok "an entry without '::<test name>' -> exit 1" || no "no ::: rc=$RC $OUT"
chk "$(blk '1: covered: src/__tests__/a.test.ts::  ' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'is not .<test path>::<test name>' && ok "an empty test name -> exit 1" || no "empty name: rc=$RC $OUT"
chk "$(blk '1: covered:' "$GOOD2" "$GOOD3")"
[ "$RC" = 1 ] && saw 'covered, but no' && ok "'covered:' with nothing after it -> exit 1" || no "empty covered: rc=$RC $OUT"

echo "-- checker: n/a reason length --"
chk "$(blk "$GOOD1" '2: n/a: no' "$GOOD3")"
[ "$RC" = 1 ] && saw "class 2: n/a reason 'no' is 2 characters" && ok "a 2-character reason -> exit 1" || no "short reason: rc=$RC $OUT"
chk "$(blk "$GOOD1" '2: n/a: 12345678901' "$GOOD3")"
[ "$RC" = 1 ] && saw 'is 11 characters' && ok "an 11-character reason -> exit 1" || no "11 chars: rc=$RC $OUT"
chk "$(blk "$GOOD1" '2: n/a: 123456789012' "$GOOD3")"
[ "$RC" = 0 ] && ok "a 12-character reason -> exit 0 (boundary)" || no "12 chars: rc=$RC $OUT"

echo "-- checker: exit 2, usage and the case list --"
OUT="$(python3 -I "$C" --body <(blk "$GOOD1") --files <(printf '%s' "$FILES") --cases /nonexistent/required-review-cases.md 2>&1)"; RC=$?
[ "$RC" = 2 ] && saw 'cannot read the case list' && ok "case list missing -> exit 2" || no "missing case list: rc=$RC $OUT"
chk "$(blk "$GOOD1")" "$FILES" $'# no classes here\n- 1: not a class\n'
[ "$RC" = 2 ] && saw 'has no class' && ok "a case list with no class -> exit 2 (never a vacuous pass)" || no "empty case list: rc=$RC $OUT"
chk "$(blk "$GOOD1")" "$FILES" $'1. **A** x\n3. **C** y\n'
[ "$RC" = 2 ] && saw 'not 1\.\.2 in order' && ok "a case list numbered 1, 3 -> exit 2" || no "gap in numbering: rc=$RC $OUT"
OUT="$(python3 -I "$C" --body /nonexistent/body.md --files <(printf '%s' "$FILES") --cases "$DOC" 2>&1)"; RC=$?
[ "$RC" = 2 ] && ok "unreadable body -> exit 2" || no "unreadable body: rc=$RC $OUT"
OUT="$(python3 -I "$C" --body <(blk "$GOOD1") 2>&1)"; RC=$?
[ "$RC" = 2 ] && ok "no --files -> exit 2 (usage)" || no "usage: rc=$RC $OUT"
OUT="$(python3 -I "$C" --body <(blk "$GOOD1") --files <(printf '%s' "$FILES") --bogus x 2>&1)"; RC=$?
[ "$RC" = 2 ] && ok "an unknown argument -> exit 2 (usage)" || no "unknown arg: rc=$RC $OUT"

echo "-- checker: the shipped case list --"
n_doc="$(grep -cE '^[0-9]+\. \*\*' "$DOC")"
[ "$n_doc" = 17 ] && ok "docs/required-review-cases.md has 17 classes" || no "docs/required-review-cases.md has $n_doc classes"
body17="$(printf '## Required cases\n'; printf '1: covered: src/__tests__/a.test.ts::old rows\n'; for i in $(seq 2 17); do printf '%d: n/a: trigger does not match this diff\n' "$i"; done)"
OUT="$(python3 -I "$C" --body <(printf '%s\n' "$body17") --files <(printf '%s' "$FILES") 2>&1)"; RC=$?
[ "$RC" = 0 ] && saw '17 classes, 1 covered, 16 n/a' && ok "default --cases is the shipped list: 17 lines pass" || no "shipped list, 17 lines: rc=$RC $OUT"
OUT="$(python3 -I "$C" --body <(printf '%s\n' "$body17" | grep -v '^17:') --files <(printf '%s' "$FILES") 2>&1)"; RC=$?
[ "$RC" = 1 ] && saw '^class 17 \(Uploaded and attached files\): no line$' && ok "shipped list: class 17 missing -> exit 1" || no "shipped list, 16 lines: rc=$RC $OUT"

# ---- the gate, --pr mode: GitHub is a shell function fed by FAKE_PR (the JSON) and FAKE_GH_RC ----------------
fake_gh() {
  [ "${FAKE_GH_FD3:-}" = 1 ] && printf '%s\n' "$*" >&3   # the arguments, for the one test that reads them
  [ "${FAKE_GH_RC:-0}" = 0 ] || return "$FAKE_GH_RC"
  printf '%s' "$FAKE_PR"
}
export -f fake_gh
export REQUIRED_CASES_GH=fake_gh
# pr_json <createdAt> <base> <head> <body> <file>...: the gh --json answer
pr_json() {
  python3 -I -c 'import json, sys
c, b, h, body = sys.argv[1:5]
print(json.dumps({"createdAt": c, "baseRefName": b, "headRefName": h, "body": body or None,
                  "files": [{"path": p, "additions": 1, "deletions": 0} for p in sys.argv[5:]]}))' "$@"
}
gate() { OUT="$(bash "$G" "$@" 2>&1)"; RC=$?; }
CODE_FILES=(src/a.ts src/__tests__/a.test.ts)
pass17="$(printf 'Closes #7\n\n%s\n\n## Evidence\nx\n' "$body17")"

echo "-- gate --pr: check, pass and fail --"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "$pass17" "${CODE_FILES[@]}")"; export FAKE_PR
gate --pr example-owner/app-a 7
[ "$RC" = 0 ] && saw '^required-cases: PASS example-owner/app-a#7: required cases: 17 classes' && ok "--pr: a passing block -> exit 0, PASS" || no "--pr pass: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "$(printf '%s\n' "$body17" | grep -v '^5:')" "${CODE_FILES[@]}")"; export FAKE_PR
gate --pr example-owner/app-a 7
[ "$RC" = 1 ] && saw 'FAIL example-owner/app-a#7' && saw 'class 5 \(Tests that prove the change\): no line' && ok "--pr: class 5 missing -> exit 1, names it" || no "--pr fail: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "" "${CODE_FILES[@]}")"; export FAKE_PR
gate --pr example-owner/app-a 7
[ "$RC" = 1 ] && saw "no '## Required cases' block" && ok "--pr: an empty body (null from GitHub) -> exit 1" || no "--pr null body: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "$pass17" "${CODE_FILES[@]}")"; export FAKE_PR
args="$(FAKE_GH_FD3=1 bash "$G" --pr example-owner/app-a 7 3>&1 >/dev/null 2>&1 | head -1)"
[ "$args" = "pr view 7 -R example-owner/app-a --json body,files,createdAt,baseRefName,headRefName" ] \
  && ok "--pr reads body, files, createdAt, base and head in one gh pr view" || no "--pr gh call: '$args'"

echo "-- gate --pr: exemptions --"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_CUTOVER=2026-03-02T12:00:00Z gate --pr example-owner/app-a 7
[ "$RC" = 0 ] && saw 'EXEMPT .*created 2026-03-02T10:00:00Z, before the cut-over 2026-03-02T12:00:00Z' && ok "--pr: created before the cut-over -> exempt" || no "--pr cut-over: rc=$RC $OUT"
REQUIRED_CASES_CUTOVER=2026-03-02T09:00:00Z gate --pr example-owner/app-a 7
[ "$RC" = 1 ] && ok "--pr: created after the cut-over -> checked (exit 1 on the empty body)" || no "--pr after cut-over: rc=$RC $OUT"
REQUIRED_CASES_CUTOVER=not-a-date gate --pr example-owner/app-a 7
[ "$RC" = 2 ] && saw 'is not a date' && ok "--pr: a malformed cut-over -> exit 2" || no "--pr bad cut-over: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z main release/2.4 "" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_PROMOTION_BASES="staging main" gate --pr example-owner/app-a 8
[ "$RC" = 0 ] && saw 'EXEMPT .*promotion PR \(release/2.4 into main' && ok "--pr: release/* into a release branch -> exempt" || no "--pr promotion: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z staging fix/cherry-pick-123 "" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_PROMOTION_BASES="staging main" gate --pr example-owner/app-a 8
[ "$RC" = 0 ] && saw 'promotion PR' && ok "--pr: a cherry-pick branch into a release branch -> exempt" || no "--pr cherry-pick: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev release/2.4 "" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_PROMOTION_BASES="staging main" gate --pr example-owner/app-a 8
[ "$RC" = 1 ] && ok "--pr: release/* into a branch not listed as a release branch -> checked" || no "--pr promotion other base: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z main feature/y "" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_PROMOTION_BASES="staging main" gate --pr example-owner/app-a 8
[ "$RC" = 1 ] && ok "--pr: a feature branch into a release branch -> checked" || no "--pr feature into main: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z main release/2.4 "" "${CODE_FILES[@]}")"; export FAKE_PR
gate --pr example-owner/app-a 8
[ "$RC" = 1 ] && ok "--pr: no release branches configured -> no PR is a promotion" || no "--pr no bases: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev docs/x "" README.md docs/a/b.md package-lock.json sub/yarn.lock)"; export FAKE_PR
gate --pr example-owner/app-a 9
[ "$RC" = 0 ] && saw 'EXEMPT .*changes only Markdown or lock files' && ok "--pr: Markdown and lock files only -> exempt" || no "--pr docs only: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev docs/x "" README.md src/a.ts)"; export FAKE_PR
gate --pr example-owner/app-a 9
[ "$RC" = 1 ] && ok "--pr: Markdown plus one code file -> checked" || no "--pr md plus code: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev x "" package-lock.json)"; export FAKE_PR
REQUIRED_CASES_LOCK_FILES="Cargo.lock" gate --pr example-owner/app-a 9
[ "$RC" = 1 ] && ok "--pr: a lock file not on the configured list -> checked" || no "--pr lock list: rc=$RC $OUT"

echo "-- gate --pr: cannot check (exit 2) --"
FAKE_GH_RC=1 gate --pr example-owner/app-a 7
[ "$RC" = 2 ] && saw 'CANNOT CHECK: cannot read body' && ok "--pr: gh fails -> exit 2" || no "--pr gh fails: rc=$RC $OUT"
FAKE_PR='{"body": "x", "files": []}' gate --pr example-owner/app-a 7
[ "$RC" = 2 ] && saw 'lacks body, files or createdAt' && ok "--pr: an answer without createdAt -> exit 2" || no "--pr no createdAt: rc=$RC $OUT"
FAKE_PR='not json' gate --pr example-owner/app-a 7
[ "$RC" = 2 ] && ok "--pr: an answer that is not JSON -> exit 2" || no "--pr not json: rc=$RC $OUT"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z dev feature/x "$pass17" "${CODE_FILES[@]}")"; export FAKE_PR
REQUIRED_CASES_FILE=/nonexistent/cases.md gate --pr example-owner/app-a 7
[ "$RC" = 2 ] && saw 'cannot read the case list' && ok "--pr: a missing case list -> exit 2" || no "--pr no case list: rc=$RC $OUT"
gate --pr 'not a repo' 7
[ "$RC" = 2 ] && ok "--pr: a malformed owner/repo -> exit 2" || no "--pr bad repo: rc=$RC $OUT"
gate
[ "$RC" = 2 ] && ok "no arguments -> exit 2 (usage)" || no "usage: rc=$RC $OUT"

echo "-- gate: configuration file --"
CONF_TEXT="$(printf 'REQUIRED_CASES_PROMOTION_BASES="staging main"\nREQUIRED_CASES_CUTOVER=""\n')"
FAKE_PR="$(pr_json 2026-03-02T10:00:00Z main release/2.4 "" "${CODE_FILES[@]}")"; export FAKE_PR
OUT="$(REQUIRED_CASES_CONF=<(printf '%s\n' "$CONF_TEXT") bash "$G" --pr example-owner/app-a 8 2>&1)"; RC=$?
[ "$RC" = 0 ] && saw 'promotion PR' && ok "the config file's release branches apply" || no "conf bases: rc=$RC $OUT"
OUT="$(REQUIRED_CASES_PROMOTION_BASES=staging REQUIRED_CASES_CONF=<(printf '%s\n' "$CONF_TEXT") bash "$G" --pr example-owner/app-a 8 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "an environment variable overrides the config file" || no "env over conf: rc=$RC $OUT"
OUT="$(REQUIRED_CASES_CONF=<(printf 'REQUIRED_CASES_PROMOTION_BASES=$(echo main)\n') bash "$G" --pr example-owner/app-a 8 2>&1)"; RC=$?
[ "$RC" = 1 ] && ok "a config value is data, never run (no command substitution)" || no "conf injection: rc=$RC $OUT"
unset FAKE_PR

# ---- the gate, local mode: a bare repository built with plumbing, fixed dates ------------------------------
echo "-- gate local mode --"
L="${XDG_CACHE_HOME:-$HOME/.cache}/orch-tests/required-cases.git"
mkdir -p "$(dirname "$L")"
git init -q --bare "$L" 2>/dev/null || { no "cannot create the scratch repository $L"; }
lg() { git -C "$L" "$@"; }
blob() { printf '%s\n' "$1" | lg hash-object -w --stdin; }
# commit <parent or -> <date> <path>=<content>...: prints the commit id (tree built in a scratch index file)
commit() {
  local parent="$1" date="$2" pc t pa=(); shift 2
  GIT_INDEX_FILE="$L/test-index" lg read-tree --empty || return 1
  for pc in "$@"; do
    GIT_INDEX_FILE="$L/test-index" lg update-index --add --cacheinfo "100644,$(blob "${pc#*=}"),${pc%%=*}" || return 1
  done
  t="$(GIT_INDEX_FILE="$L/test-index" lg write-tree)" || return 1
  [ "$parent" = - ] || pa=(-p "$parent")
  GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com GIT_AUTHOR_DATE="$date" \
  GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com GIT_COMMITTER_DATE="$date" \
    lg commit-tree "$t" ${pa[@]+"${pa[@]}"} -m "c $date"
}
c0="$(commit - 2026-03-01T08:00:00Z src/a.ts=one)"
c1="$(commit "$c0" 2026-03-02T08:00:00Z src/a.ts=two src/__tests__/a.test.ts=t)"
c2="$(commit "$c0" 2026-03-02T09:00:00Z src/a.ts=one README.md=doc)"
lg update-ref refs/heads/main "$c0"; lg update-ref refs/heads/feature/x "$c1"
lg update-ref refs/heads/release/2.4 "$c1"; lg update-ref refs/heads/docs/y "$c2"
gate --body <(printf '%s\n' "$pass17") --base main --head feature/x -C "$L"
[ "$RC" = 0 ] && saw 'PASS branch feature/x against main' && ok "local: a passing block against git diff base...head -> exit 0" || no "local pass: rc=$RC $OUT"
gate --body <(printf '%s\n' "$body17" | sed 's#src/__tests__/a.test.ts#src/__tests__/b.test.ts#') --base main --head feature/x -C "$L"
[ "$RC" = 1 ] && saw 'src/__tests__/b.test.ts is not among the changed files' && ok "local: a covered path outside the branch diff -> exit 1" || no "local not changed: rc=$RC $OUT"
REQUIRED_CASES_CUTOVER=2026-03-02T12:00:00Z gate --body <(printf 'no block\n') --base main --head feature/x -C "$L"
[ "$RC" = 0 ] && saw 'oldest commit authored 2026-03-02T08:00:00' && ok "local: oldest commit before the cut-over -> exempt" || no "local cut-over: rc=$RC $OUT"
REQUIRED_CASES_PROMOTION_BASES=main gate --body <(printf 'no block\n') --base main --head release/2.4 -C "$L"
[ "$RC" = 0 ] && saw 'promotion PR \(release/2.4 into main' && ok "local: release/* into a release branch -> exempt" || no "local promotion: rc=$RC $OUT"
gate --body <(printf 'no block\n') --base main --head docs/y -C "$L"
[ "$RC" = 0 ] && saw 'only Markdown or lock files' && ok "local: Markdown only -> exempt" || no "local docs: rc=$RC $OUT"
gate --body <(printf 'no block\n') --base nosuchbranch --head feature/x -C "$L"
[ "$RC" = 2 ] && saw "base 'nosuchbranch' is not a commit" && ok "local: an unknown base -> exit 2" || no "local bad base: rc=$RC $OUT"
gate --body /nonexistent/body.md --base main --head feature/x -C "$L"
[ "$RC" = 2 ] && ok "local: an unreadable body file -> exit 2" || no "local bad body: rc=$RC $OUT"

printf '\nrequired-cases: %d pass, %d fail\n' "$pass" "$fail"
[ "$pass" = 0 ] && { echo "  pass=0: asserted nothing."; exit 2; }
[ "$fail" = 0 ] || exit 1
