#!/usr/bin/env python3
"""required_cases.py: check the `## Required cases` block of a PR body.

The implementer's skeptic sub-agent writes one line per class of docs/required-review-cases.md:
    <n>: covered: <test path>::<test name>[; <test path>::<test name> ...]
    <n>: n/a: <reason of at least 12 characters>
The block runs from the heading `## Required cases` to the next `## ` heading. This checks the FORM only:
every class 1..N appears exactly once (N = the lines of the case list matching `^[0-9]+\\. \\*\\*`), no
unknown or repeated number, each covered path is one of the changed files and looks like a test file, each
n/a reason is long enough. Whether the named test exercises the class, fails on the base and runs in CI is
for the skeptic and the reviewer. Lines of the block that do not start with a digit (after an optional
`- `) are prose and ignored; every class still needs its own valid line, so ignoring them never passes one.

Usage: required_cases.py --body <file> --files <file> [--cases <case list>]
  --files  one changed path per line (git diff --name-only, or the PR's files read from GitHub)
  --cases  default: docs/required-review-cases.md of the clone this file is in
Exit: 0 pass, one summary line on stdout; 1 fail, one reason per line on stdout; 2 usage error, an
      unreadable input, or a case list with no class or numbered other than 1..N. Callers treat 2 as a
      refusal, never as a pass.
Python 3 standard library only. Called by bin/gates/required-cases.sh, which also applies the exemptions.
"""
import argparse
import os
import re
import sys

CLASS_RE = re.compile(r"^([0-9]+)\. \*\*(.*?)(\*\*|$)")
HEADING_RE = re.compile(r"^## Required cases[ \t]*(<!--.*-->[ \t]*)?$", re.I)   # a trailing HTML comment, as in the template
NEXT_HEADING_RE = re.compile(r"^## ")
LINE_RE = re.compile(r"^(?:[-*][ \t]+)?([0-9]+)[ \t]*:[ \t]*(.*)$")
DIGIT_START_RE = re.compile(r"^(?:[-*][ \t]+)?[0-9]")
KIND_RE = re.compile(r"^(covered|n/a)[ \t]*:[ \t]*(.*)$", re.I)
# A test file: a path component or file-name part that is test(s), spec(s) or __tests__, separated by / . _ -
# (src/a.test.ts, tests/x.py, test_x.py, __tests__/x.ts), or a CamelCase stem ending in Test or Spec
# (UserServiceTest.java). Plain substrings do not count: contest.ts, latest.ts, inspector.ts, special.ts.
TEST_PATH_RE = re.compile(r"(^|[/._-])(tests?|specs?|__tests__)([/._-]|$)", re.I)
CAMEL_TEST_RE = re.compile(r"[a-z0-9](Tests?|Specs?)\.[A-Za-z0-9]+$")
MIN_REASON = 12


def refuse(msg):
    print("required_cases: " + msg, file=sys.stderr)
    sys.exit(2)


def read_text(path, what):
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.read()
    except OSError as e:
        refuse("cannot read the %s %s: %s" % (what, path, e.strerror or e))


def looks_like_test(path):
    return bool(TEST_PATH_RE.search(path) or CAMEL_TEST_RE.search(path))


def clean(part):
    return part.strip().strip("`").strip()


def strip_dot_slash(path):
    return path[2:] if path.startswith("./") else path


def main(argv):
    default_cases = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "docs",
                                 "required-review-cases.md")
    ap = argparse.ArgumentParser(prog="required_cases.py", allow_abbrev=False,
                                 description="Check the '## Required cases' block of a PR body.")
    ap.add_argument("--body", required=True, help="the PR body")
    ap.add_argument("--files", required=True, help="one changed path per line")
    ap.add_argument("--cases", default=default_cases, help="the case list (docs/required-review-cases.md)")
    args = ap.parse_args(argv)   # exits 2 on a usage error

    titles = {}
    numbers = []
    for line in read_text(args.cases, "case list").splitlines():
        m = CLASS_RE.match(line)
        if m:
            n = int(m.group(1))
            numbers.append(n)
            titles[n] = m.group(2).strip().rstrip(".")
    if not numbers:
        refuse("the case list %s has no class (no line matching '^[0-9]+\\. \\*\\*')" % args.cases)
    if numbers != list(range(1, len(numbers) + 1)):
        refuse("the case list %s is numbered %s, not 1..%d in order" % (args.cases, numbers, len(numbers)))
    total = len(numbers)

    body = read_text(args.body, "PR body").splitlines()
    changed = {strip_dot_slash(clean(p)) for p in read_text(args.files, "changed-file list").splitlines()}
    changed.discard("")

    starts = [i for i, line in enumerate(body) if HEADING_RE.match(line.rstrip("\r"))]
    if not starts:
        print("no '## Required cases' block in the PR body: one line per class of docs/required-review-cases.md, "
              "'<n>: covered: <test path>::<test name>' or '<n>: n/a: <reason>'")
        return 1
    if len(starts) > 1:
        print("more than one '## Required cases' heading in the PR body (%d): keep one block" % len(starts))
        return 1
    block = []
    for line in body[starts[0] + 1:]:
        if NEXT_HEADING_RE.match(line):
            break
        block.append(line.strip())

    reasons = []
    seen = {}
    n_covered = n_na = 0
    for line in block:
        if not line or not DIGIT_START_RE.match(line):
            continue
        m = LINE_RE.match(line)
        if not m:
            reasons.append("line '%s' is not '<n>: covered: <test path>::<test name>' or '<n>: n/a: <reason>'"
                           % line[:120])
            continue
        n = int(m.group(1))
        if n < 1 or n > total:
            reasons.append("unknown class number %d in '%s' (the case list has 1..%d)" % (n, line[:120], total))
            continue
        seen[n] = seen.get(n, 0) + 1
        if seen[n] == 2:
            reasons.append("class %d has more than one line" % n)
        if seen[n] > 1:
            continue
        k = KIND_RE.match(m.group(2))
        if not k:
            reasons.append("class %d: '%s' is neither 'covered: <test path>::<test name>' nor 'n/a: <reason>'"
                           % (n, m.group(2)[:120]))
            continue
        kind, rest = k.group(1).lower(), k.group(2).strip()
        if kind == "n/a":
            if len(rest) < MIN_REASON:
                reasons.append("class %d: n/a reason '%s' is %d characters, at least %d are needed"
                               % (n, rest, len(rest), MIN_REASON))
            else:
                n_na += 1
            continue
        entries = [e.strip() for e in rest.split(";") if e.strip()]
        if not entries:
            reasons.append("class %d: covered, but no '<test path>::<test name>' given" % n)
            continue
        bad = False
        for entry in entries:
            path, sep, name = entry.partition("::")
            path, name = strip_dot_slash(clean(path)), clean(name)
            if not sep or not path or not name:
                reasons.append("class %d: entry '%s' is not '<test path>::<test name>'" % (n, entry[:120]))
                bad = True
            elif path not in changed:
                reasons.append("class %d: covered path %s is not among the changed files of this PR" % (n, path))
                bad = True
            elif not looks_like_test(path):
                reasons.append("class %d: covered path %s does not look like a test file (test, spec, __tests__ "
                               "or a tests/ directory in the path)" % (n, path))
                bad = True
        if not bad:
            n_covered += 1

    for n in range(1, total + 1):
        if n not in seen:
            reasons.append("class %d (%s): no line" % (n, titles.get(n, "?")))

    if reasons:
        for r in reasons:
            print(r)
        return 1
    print("required cases: %d classes, %d covered, %d n/a" % (total, n_covered, n_na))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
