#!/usr/bin/env bash
# hook-py.test.sh: bin/lib/hook-py.sh. hook_py: only an exit 0 with HOOK_PY_ALLOW as the last line of the lib's stdout
# allows; every other outcome returns 2 with a reason. hook_py_failopen: the same run for a check that lets the call
# through when it cannot run; the skip is one line in the fail-open log. Hermetic: libs are written to a temp dir.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/lib/hook-py.sh"
T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
pass=0; fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
mk() { # mk <name> <python body>: a lib with its end line
  printf '%s\n# end of %s.py\n' "$2" "$1" > "$T/$1.py"; }
run() { # run <lib name> [stdin] -> rc, out, err
  out="$(hook_py test-hook 5 "$T/$1.py" <<<"${2:-}" 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"; }
want() { # want <label> <rc> [stderr substring]
  if [ "$rc" = "$2" ] && { [ -z "${3:-}" ] || [[ "$err" == *"$3"* ]]; }; then ok "$1 (rc $rc)"; else no "$1" "rc=$rc out=[$out] err=[$err]"; fi; }

echo "== allow and refuse"
mk allow 'print("HOOK_PY_ALLOW")'
run allow; want "marker as the only line: allow" 0
[ -z "$out" ] && ok "nothing is printed besides the marker" || no "allow output" "[$out]"
mk fields 'import sys
d = sys.stdin.read().strip()
print("a b " + d)
print("HOOK_PY_ALLOW")'
run fields "x"; want "fields then the marker: allow" 0
[ "$out" = "a b x" ] && ok "the lib's stdout comes back without the marker, stdin reached the lib" || no "fields" "[$out]"
mk refuse 'import sys
print("BLOCKED: the reason", file=sys.stderr)
sys.exit(2)'
run refuse; want "exit 2 with a reason: refused, reason passed through" 2 "BLOCKED: the reason"
[ "$(grep -c . <<<"$err")" = 1 ] && ok "no second line is added to a lib refusal" || no "refusal lines" "$err"
mk args 'import sys
print(" ".join(sys.argv[1:]))
print("HOOK_PY_ALLOW")'
out="$(hook_py test-hook 5 "$T/args.py" one "two words" </dev/null)"; [ "$out" = "one two words" ] && ok "arguments reach the lib" || no "args" "[$out]"

echo "== everything else refuses (fail closed)"
mk crash 'raise RuntimeError("boom")'
run crash; want "a crash (exit 1)" 2 "BLOCKED (test-hook): crash.py failed (exit 1)"
mk syntax 'def f(:
    pass'
run syntax; want "a syntax error" 2 "failed (exit 1)"
mk early 'print("HOOK_PY_ALLOW")
raise RuntimeError("after the marker")'
run early; want "the marker printed early, then a crash" 2 "failed (exit 1)"
mk notlast 'print("HOOK_PY_ALLOW")
print("more")'
run notlast; want "the marker, then more output, exit 0" 2 "without its allow marker"
mk inmsg 'print("refused because HOOK_PY_ALLOW was not earned")'
run inmsg; want "the marker inside a message line" 2 "without its allow marker"
mk spaced 'print("HOOK_PY_ALLOW ")'
run spaced; want "the marker with a trailing space" 2 "without its allow marker"
mk errmarker 'import sys
print("HOOK_PY_ALLOW", file=sys.stderr)'
run errmarker; want "the marker on stderr only" 2 "without its allow marker"
mk silent 'pass'
run silent; want "exit 0 and no output" 2 "without its allow marker"
mk exit3 'import sys
print("HOOK_PY_ALLOW")
sys.exit(3)'
run exit3; want "the marker with exit 3" 2 "failed (exit 3)"
mk slow 'import time
time.sleep(30)
print("HOOK_PY_ALLOW")'
out="$(hook_py test-hook 1 "$T/slow.py" </dev/null 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"; want "a timeout" 2 "did not finish within 1 s"
mk killed 'import os, signal
os.kill(os.getpid(), signal.SIGKILL)'
run killed; want "killed by a signal" 2 "failed (exit 137)"

echo "== the lib file itself"
printf 'print("HOOK_PY_ALLOW")\n' > "$T/noend.py"
run noend; want "no end line (cut short)" 2 "missing, empty or cut short"
printf 'print("HOOK_PY_ALLOW")\n# end of other.py\n' > "$T/wrongend.py"
run wrongend; want "an end line naming another file" 2 "cut short"
: > "$T/empty.py"
run empty; want "an empty lib" 2 "cut short"
run nosuch; want "no lib file" 2 "missing"
out="$(hook_py test-hook 5 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"; want "no lib argument" 2 "without a lib"
bad_end=""; n_libs=0
for f in "$repo"/bin/hooks/*.sh; do
  for l in $(grep -oE 'lib/[a-z_]+\.py' "$f" | sort -u); do
    grep -q 'hook_py\(_failopen\)\? ' "$f" || continue
    n_libs=$((n_libs+1))
    [ "$(tail -n 1 "$repo/bin/$l")" = "# end of ${l##*/}" ] || bad_end="$bad_end ${f##*/}:$l"
  done
done
[ "$n_libs" -ge 5 ] && [ -z "$bad_end" ] && ok "every lib a hook runs through hook_py has its end line ($n_libs)" || no "end lines of $n_libs libs" "$bad_end"

echo "== the environment"
mkdir -p "$T/nopy"; for c in timeout tail cat; do ln -s "$(command -v $c)" "$T/nopy/$c"; done
out="$(PATH="$T/nopy" hook_py test-hook 5 "$T/allow.py" </dev/null 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"
want "python3 not on PATH" 2 "python3 is not on PATH"
( exec 1>&-; hook_py test-hook 5 "$T/fields.py" <<<x 2>/dev/null; echo "$?" > "$T/rc-closed" )
[ "$(cat "$T/rc-closed")" = 0 ] && ok "stdout closed: an allow is still an allow" || no "stdout closed allow" "$(cat "$T/rc-closed")"
( exec 1>&-; hook_py test-hook 5 "$T/crash.py" </dev/null 2>/dev/null; echo "$?" > "$T/rc-closed2" )
[ "$(cat "$T/rc-closed2")" = 2 ] && ok "stdout closed: a crash still refuses" || no "stdout closed crash" "$(cat "$T/rc-closed2")"
hook_py test-hook abc "$T/allow.py" </dev/null >/dev/null 2>&1 && ok "a timeout that is not a number falls back to the default" || no "bad timeout"
out="$(hook_py test-hook 0.2 "$T/slow.py" </dev/null 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"; want "a decimal timeout is used" 2 "did not finish within 0.2 s"
hook_py test-hook 0.0 "$T/allow.py" </dev/null >/dev/null 2>&1 && ok "a zero timeout falls back to the default" || no "zero timeout"
hook_py test-hook 1.2345 "$T/allow.py" </dev/null >/dev/null 2>&1 && ok "a timeout with 4 decimals falls back to the default" || no "4-decimal timeout"

# UTF-8 whatever the locale: a lib that reads and prints accented text allows under ASCII stdio settings.
mk utf 'import sys
d = sys.stdin.read()
print(d.strip())
print("HOOK_PY_ALLOW")'
for e in "PYTHONIOENCODING=ascii" "LC_ALL=POSIX PYTHONUTF8=0"; do
  # shellcheck disable=SC2086 # $e is one or two assignments
  out="$(env $e bash -c '. "$1/bin/lib/hook-py.sh"; hook_py test-hook 5 "$2/utf.py"' _ "$repo" "$T" <<<"déjà vu, größer" 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"
  [ "$rc" = 0 ] && [ "$out" = "déjà vu, größer" ] && ok "accented text with $e (rc $rc)" || no "accented text with $e" "rc=$rc out=[$out] err=[$err]"
done
mk lone 'print("x\ud800")
print("HOOK_PY_ALLOW")'
run lone; want "a lone surrogate in the output still fails (strict UTF-8)" 2 "failed (exit 1)"

echo "== hook_py_failopen: a check that cannot run lets the call through, and the skip is logged"
unset _td; export TEAM_DIR="$T/team"; SK="$TEAM_DIR/health/gate-failopen-skips.log"
fo() { # fo <lib name> [stdin] [timeout] -> rc, out, err; the log starts empty
  [ ! -e "$SK" ] || : > "$SK"
  out="$(hook_py_failopen test-hook "7 (example)" "${3:-5}" "$T/$1.py" <<<"${2:-}" 2>"$T/err")"; rc=$?; err="$(cat "$T/err")"; }
skip() { # skip <label> <reason substring>: allowed, nothing printed, one log line of the fixed shape
  local l; l="$(cat "$SK" 2>/dev/null)"
  if [ "$rc" = 0 ] && [ -z "$out$err" ] && [ "$(grep -c . <<<"$l")" = 1 ] &&
     [[ "$l" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z\ test-hook:\ check\ 7\ \(example\)\ not\ applied\ \(fail\ open\):\  ]] &&
     [[ "$l" == *"$2"* ]] && [[ "$l" != *"refused (fail closed)"* ]]; then ok "$1"; else no "$1" "rc=$rc out=[$out] err=[$err] log=[$l]"; fi; }
fo fields x
[ "$rc" = 0 ] && [ "$out" = "a b x" ] && [ ! -s "$SK" ] && ok "a check that ran: its stdout comes back, stdin reached it, nothing is logged" || no "failopen allow" "rc=$rc out=[$out] log=[$(cat "$SK" 2>/dev/null)]"
fo crash; skip "a crash: logged with the exception (the health directory did not exist)" "crash.py failed (exit 1): RuntimeError: boom"
fo slow "" 1; skip "a check past its ceiling: logged as a timeout" "timed out after 1 s"
fo silent; skip "an exit without the allow marker" "without its allow marker"
fo nosuch; skip "a missing lib" "missing, empty or cut short"
fo refuse; skip "an exit 2 is a skip too (a fail-open check gives its verdict on stdout)" "BLOCKED: the reason"
mk long 'raise RuntimeError("x" * 5000)'
fo long; [ "$(wc -c < "$SK")" -lt 600 ] && ok "a long reason is cut" || no "long reason" "$(wc -c < "$SK") bytes"
hook_py_failopen test-hook 7 2>/dev/null; [ $? = 0 ] && grep -q 'called without a lib' "$SK" && ok "no lib argument: allowed and logged" || no "failopen without a lib"
head -c 1048576 /dev/zero | tr '\0' x > "$SK"
hook_py_skip_log test-hook 7 "after the cap"
[ "$(stat -c %s "$SK.1" 2>/dev/null)" = 1048576 ] && [ "$(grep -c 'after the cap' "$SK")" = 1 ] && [ "$(wc -l < "$SK")" = 1 ] \
  && ok "a log of 1 MB moves to .1" || no "rotation" "$(ls -l "$TEAM_DIR/health")"
( unset TEAM_DIR; export HOME="$T/home"; hook_py_skip_log test-hook 7 "no team" )
grep -q 'check 7 not applied (fail open): no team' "$T/home/.cache/claude-gates/gate-failopen-skips.log" 2>/dev/null \
  && ok "no team directory: the log under ~/.cache/claude-gates" || no "log without a team"
: > "$T/file"; ( TEAM_DIR="$T/file" hook_py_skip_log test-hook 7 "nowhere to write" ) 2>"$T/err"; rc=$?
[ "$rc" = 0 ] && [ ! -s "$T/err" ] && ok "a log that cannot be written: silent, returns 0" || no "unwritable log" "rc=$rc $(cat "$T/err")"

printf '\nhook-py.test.sh: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
