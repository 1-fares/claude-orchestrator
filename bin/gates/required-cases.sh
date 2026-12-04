#!/usr/bin/env bash
# required-cases.sh: check the `## Required cases` block of a pull request body against the case list
# (docs/required-review-cases.md) and the PR's changed files, after the exemptions. The block has one line per
# class: `<n>: covered: <test path>::<test name>` (a changed test file) or `<n>: n/a: <reason>`. The form is
# checked by bin/lib/required_cases.py; whether a named test exercises its class is for the skeptic and the
# reviewer. Run it before a PR is put up for human review (docs/review-ready-pr.md), or from a deployment's own
# pre-PR, ready or merge step.
#
# Usage:
#   bin/gates/required-cases.sh --pr <owner/repo> <number>
#       Body, changed files, createdAt, base and head branch read from GitHub in one `gh pr view`.
#   bin/gates/required-cases.sh --body <file> --base <ref> [--head <ref>] [-C <dir>]
#       Before the PR exists: the changed files are `git diff --name-only <base>...<head>` (head default HEAD)
#       in <dir> (default the current directory); the creation time is the author date of the oldest commit
#       in <base>..<head>.
#
# Not checked (exit 0, the reason on stdout), per config/required-cases.conf:
#   - created before REQUIRED_CASES_CUTOVER (--pr: GitHub's createdAt, which the author cannot set; local mode:
#     the oldest commit's author date, which the author can set, so local mode binds an honest build only);
#   - a promotion PR: base in REQUIRED_CASES_PROMOTION_BASES and head matching a pattern of
#     REQUIRED_CASES_PROMOTION_HEADS (release or cherry-pick branches into the release branches);
#   - every changed file is Markdown (*.md) or a lock file named in REQUIRED_CASES_LOCK_FILES.
#
# Exit: 0 the block passes, or the PR is exempt; 1 the block does not pass (one reason per line);
#       2 cannot check (usage, the GitHub read or git failed, an answer without the needed fields, an unreadable
#       or malformed case list or date). Callers treat 2 as a refusal, never as a pass.
# Honest limit: `gh pr view --json files` returns at most the first 100 changed files, so a covered path beyond
# them reads as not changed (a refusal, never a pass).
#
# Env: REQUIRED_CASES_CONF (config file; default $DEPLOY_DIR/required-cases.conf in the clone when readable,
#      DEPLOY_DIR default local, else config/required-cases.conf), any REQUIRED_CASES_* key of that file
#      (overrides the file), REQUIRED_CASES_GH (the gh command; tests).
set -uo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
checker="$repo_root/bin/lib/required_cases.py"
me=required-cases
say() { printf '%s: %s\n' "$me" "$*"; }
cant() { say "CANNOT CHECK: $*" >&2; exit 2; }
usage() { sed -n '9,15p' "$0" >&2; exit 2; }

# --- configuration -----------------------------------------------------------------------------------------
conf="${REQUIRED_CASES_CONF:-}"
if [ -z "$conf" ]; then
  conf="$repo_root/${DEPLOY_DIR:-local}/required-cases.conf"
  [ -r "$conf" ] || conf="$repo_root/config/required-cases.conf"
fi
# KEY="value" lines of known keys; an environment variable that is set wins over the file.
if [ -r "$conf" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^(REQUIRED_CASES_(FILE|CUTOVER|PROMOTION_BASES|PROMOTION_HEADS|LOCK_FILES))=(.*)$ ]] || continue
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[3]}"
    v="${v%$'\r'}"
    if [[ "$v" =~ ^\"(.*)\"$ ]] || [[ "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
    [ -n "${!k+x}" ] || printf -v "$k" '%s' "$v"
  done < "$conf"
fi
cases="${REQUIRED_CASES_FILE:-docs/required-review-cases.md}"
case "$cases" in /*) ;; *) cases="$repo_root/$cases" ;; esac
cutover="${REQUIRED_CASES_CUTOVER:-}"
read -r -a promo_bases <<< "${REQUIRED_CASES_PROMOTION_BASES:-}"
read -r -a promo_heads <<< "${REQUIRED_CASES_PROMOTION_HEADS-release/* *cherry-pick* *cherrypick*}"
read -r -a lock_files <<< "${REQUIRED_CASES_LOCK_FILES-package-lock.json yarn.lock pnpm-lock.yaml uv.lock poetry.lock Pipfile.lock Cargo.lock go.sum}"
gh_cmd="${REQUIRED_CASES_GH:-gh}"

# --- arguments ---------------------------------------------------------------------------------------------
mode="" pr_repo="" pr_num="" body_file="" base="" head=HEAD gdir=.
while [ $# -gt 0 ]; do
  case "$1" in
    --pr) [ $# -ge 3 ] || usage; mode=pr; pr_repo="$2"; pr_num="$3"; shift 3 ;;
    --body) [ $# -ge 2 ] || usage; mode="${mode:-local}"; body_file="$2"; shift 2 ;;
    --base) [ $# -ge 2 ] || usage; base="$2"; shift 2 ;;
    --head) [ $# -ge 2 ] || usage; head="$2"; shift 2 ;;
    -C) [ $# -ge 2 ] || usage; gdir="$2"; shift 2 ;;
    -h|--help) sed -n '2,33p' "$0"; exit 0 ;;
    *) say "unknown argument '$1'" >&2; usage ;;
  esac
done
case "$mode" in
  pr) [[ "$pr_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$pr_num" =~ ^[0-9]+$ ]] \
        || cant "--pr needs <owner/repo> <number>, got '$pr_repo' '$pr_num'" ;;
  local) [ -n "$base" ] || cant "--body needs --base <ref>"
         [ -r "$body_file" ] || cant "cannot read the body file '$body_file'" ;;
  *) usage ;;
esac
[ -r "$checker" ] || cant "the checker $checker is missing"
[ -r "$cases" ] || cant "cannot read the case list $cases"

# --- the PR's facts: created (ISO time or empty), base and head branch names, body, changed files --------------
created="" base_name="" head_name="" body="" files="" nfiles=0 what=""
if [ "$mode" = pr ]; then
  what="$pr_repo#$pr_num"
  json="$("$gh_cmd" pr view "$pr_num" -R "$pr_repo" --json body,files,createdAt,baseRefName,headRefName 2>/dev/null)" \
    || cant "cannot read body, files and createdAt of $what from GitHub ($gh_cmd pr view failed)"
  meta="$(printf '%s' "$json" | python3 -I -c '
import json, sys
d = json.load(sys.stdin)
c, b, f = d["createdAt"], d["body"], d["files"]
assert isinstance(c, str) and c and " " not in c and (b is None or isinstance(b, str)) and isinstance(f, list)
assert all(isinstance(x, dict) and isinstance(x.get("path"), str) and x["path"] for x in f)
base, head = d.get("baseRefName") or "", d.get("headRefName") or ""
assert " " not in base and " " not in head
print(c, base or "-", head or "-", len(f))' 2>/dev/null)" || cant "the answer of $gh_cmd for $what lacks body, files or createdAt"
  read -r created base_name head_name nfiles <<< "$meta"
  [ "$base_name" = - ] && base_name=""; [ "$head_name" = - ] && head_name=""
  body="$(printf '%s' "$json" | python3 -I -c 'import json, sys; sys.stdout.write(json.load(sys.stdin)["body"] or "")')" \
    || cant "cannot extract the body of $what"
  files="$(printf '%s' "$json" | python3 -I -c 'import json, sys; [print(x["path"]) for x in json.load(sys.stdin)["files"]]')" \
    || cant "cannot extract the changed files of $what"
else
  g() { git -C "$gdir" "$@"; }
  g rev-parse --verify --quiet "$base^{commit}" >/dev/null || cant "base '$base' is not a commit in $gdir"
  g rev-parse --verify --quiet "$head^{commit}" >/dev/null || cant "head '$head' is not a commit in $gdir"
  files="$(g diff --name-only "$base...$head")" || cant "git diff --name-only $base...$head failed in $gdir"
  nfiles="$(printf '%s\n' "$files" | grep -c .)"
  created="$(g log --reverse --format=%aI "$base..$head" | head -1)"
  # Branch names for the promotion rule: refs/heads/x and <remote>/x name branch x.
  base_name="${base#refs/heads/}"; base_name="${base_name#refs/remotes/}"
  for r in $(g remote 2>/dev/null); do base_name="${base_name#"$r/"}"; done
  head_name="$(g rev-parse --abbrev-ref "$head" 2>/dev/null)"; [ "$head_name" = HEAD ] && head_name=""
  for r in $(g remote 2>/dev/null); do head_name="${head_name#"$r/"}"; done
  body="$(cat "$body_file")"
  what="branch ${head_name:-$head} against $base_name"
fi

# --- exemptions --------------------------------------------------------------------------------------------
if [ -n "$cutover" ] && [ -n "$created" ]; then
  cut_s="$(date -u -d "$cutover" +%s 2>/dev/null)" || cant "REQUIRED_CASES_CUTOVER '$cutover' is not a date"
  created_s="$(date -u -d "$created" +%s 2>/dev/null)" || cant "cannot read the creation time '$created' of $what"
  if [ "$created_s" -lt "$cut_s" ]; then
    src="created"; [ "$mode" = local ] && src="oldest commit authored"
    say "EXEMPT $what: $src $created, before the cut-over $cutover"; exit 0
  fi
fi
if [ -n "$base_name" ] && [ -n "$head_name" ]; then
  for b in "${promo_bases[@]}"; do
    [ "$b" = "$base_name" ] || continue
    for p in "${promo_heads[@]}"; do
      # shellcheck disable=SC2053  # $p is a shell pattern on purpose
      if [[ "$head_name" == $p ]]; then
        say "EXEMPT $what: promotion PR ($head_name into $base_name; code reviewed on its way to the integration branch)"; exit 0
      fi
    done
  done
fi
if [ "$nfiles" -gt 0 ]; then
  docs_only=1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    case "$f" in *.md) continue ;; esac
    lf=0; for l in "${lock_files[@]}"; do [ "${f##*/}" = "$l" ] && { lf=1; break; }; done
    [ "$lf" = 1 ] || { docs_only=0; break; }
  done <<< "$files"
  if [ "$docs_only" = 1 ]; then say "EXEMPT $what: changes only Markdown or lock files"; exit 0; fi
fi

# --- the check ---------------------------------------------------------------------------------------------
out="$(python3 -I "$checker" --body <(printf '%s\n' "$body") --files <(printf '%s\n' "$files") --cases "$cases" 2>&1)"; rc=$?
case "$rc" in
  0) say "PASS $what: $out"; exit 0 ;;
  1) say "FAIL $what: the '## Required cases' block does not pass (one line per class of ${cases#"$repo_root/"}):"
     while IFS= read -r l; do [ -n "$l" ] && printf '  - %s\n' "$l"; done <<< "$out"
     [ "$mode" = pr ] && [ "$nfiles" -ge 100 ] && say "note: GitHub returned $nfiles changed files, the most gh reads; a covered path beyond them reads as not changed."
     exit 1 ;;
  *) cant "bin/lib/required_cases.py could not check $what (exit $rc): $(printf '%s' "$out" | tail -2 | tr '\n' ' ')" ;;
esac
