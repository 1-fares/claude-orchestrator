#!/usr/bin/env bash
# failopen-skips.test.sh: bin/lib/failopen-skips.sh counts the gate checks that let a call through unchecked in the
# last hours, per log, and bin/observer.sh carries that count in its audit evidence. Without a reader a check that
# fails on every call is invisible. Part 2 runs gather_audit_evidence cut from the REAL observer.sh, with a crontab stub.
# Hermetic: a temp team dir; no model call, no tmux, no bus.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/lib/failopen-skips.sh"
S="$(mktemp -d)"; trap 'chmod -R u+rwX "$S" 2>/dev/null; rm -rf -- "$S"' EXIT
export TEAM_DIR="$S/team"; H="$TEAM_DIR/health"
pass=0; fail=0
ok() { printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no() { printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
ago() { date -u -d "@$(( $(date +%s) - $1 ))" +%Y-%m-%dT%H:%M:%SZ; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else no "$1" "got [$2] want [$3]"; fi; }

echo "1. failopen_skips"
eq "no team directory named: nothing, rc 0" "$(failopen_skips ""; echo "rc=$?")" "rc=0"
eq "a team directory without logs: nothing, rc 0" "$(failopen_skips "$TEAM_DIR"; echo "rc=$?")" "rc=0"
mkdir -p "$H" "$TEAM_DIR/audit"
printf '%s other line\n' "$(ago 60)" > "$H/standing-rules.log"
printf '%s send recorder: check 3 not applied (fail open): old\n' "$(ago 90000)" > "$H/gate-failopen-skips.log"
eq "only a 25 h old skip and other lines: nothing" "$(failopen_skips "$TEAM_DIR")" ""
t1="$(ago 300)"; t2="$(ago 120)"
printf '%s rm gate: check a not applied (fail open): one\n%s rm gate: check a not applied (fail open): two\n' "$t1" "$t2" >> "$H/gate-failopen-skips.log"
printf 'rm gate: not applied (fail open): a line without a time\n' >> "$H/gate-failopen-skips.log"
printf '%s heavy-run check not applied (fail open): lib exit 1\n' "$t2" > "$H/heavy-run-gate.log"
printf '%s rolex status timed out after 5s: allowed (fail open)\n' "$t2" > "$TEAM_DIR/audit/stop-bus-reader.log"
printf '%s rolex BLOCK reader=none (x)\n' "$t2" >> "$TEAM_DIR/audit/stop-bus-reader.log"
want="  health/gate-failopen-skips.log: 2 (last: $t2 rm gate: check a not applied (fail open): two)
  health/heavy-run-gate.log: 1 (last: $t2 heavy-run check not applied (fail open): lib exit 1)
  audit/stop-bus-reader.log: 1 (last: $t2 rolex status timed out after 5s: allowed (fail open))"
eq "one line per log: count and last line; old and untimed lines are not counted" "$(failopen_skips "$TEAM_DIR")" "$want"
eq "a window that is not a whole number above 0 is 24 h" "$(failopen_skips "$TEAM_DIR" 0)" "$want"
eq "a window of 26 h holds the old one too" "$(failopen_skips "$TEAM_DIR" 26 | head -1 | cut -d' ' -f1-4)" "  health/gate-failopen-skips.log: 3"
printf '\000junk\n%s x: check b not applied (fail open): after a NUL\n' "$t2" > "$H/nul.log"
grep -q 'health/nul.log: 1 ' <<<"$(failopen_skips "$TEAM_DIR")" && ok "a NUL byte in a log does not hide its skips" || no "NUL" "$(failopen_skips "$TEAM_DIR")"
printf '%s x: check c not applied (fail open): y\n' "$t2" > "$H/locked.log"; chmod 000 "$H/locked.log"
if [ -r "$H/locked.log" ]; then echo "  --   unreadable log: not run (this user reads a mode 000 file)"
else grep -q 'health/locked.log: unreadable' <<<"$(failopen_skips "$TEAM_DIR")" && ok "an unreadable log is reported as unreadable, never as clean" || no "unreadable log" "$(failopen_skips "$TEAM_DIR")"; fi
chmod 600 "$H/locked.log"
mkdir -p "$S/a:b"; cp -r "$TEAM_DIR" "$S/a:b/team"
grep -q 'health/heavy-run-gate.log: 1 ' <<<"$(failopen_skips "$S/a:b/team")" && ok "a colon in the path does not hide the skips" || no "colon path"
# The writers' own lines are found: hook-py.sh, and the two gates and the Stop hook by the phrase they log.
( . "$repo/bin/lib/hook-py.sh"; TEAM_DIR="$S/w" hook_py_skip_log "some gate" 1 "why" )
grep -q 'health/gate-failopen-skips.log: 1 (last: .*some gate: check 1 not applied (fail open): why)' <<<"$(failopen_skips "$S/w")" && ok "a line written by hook_py_skip_log is read back" || no "round trip" "$(failopen_skips "$S/w")"
for f in gate-heavy-run.sh stop-bus-reader.sh; do grep -q '(fail open)' "$repo/bin/hooks/$f" && ok "$f logs the phrase" || no "$f no longer logs '(fail open)'"; done

echo "2. the observer's audit"
mkdir -p "$S/stub"; printf '#!/bin/sh\nexit 1\n' > "$S/stub/crontab"; chmod +x "$S/stub/crontab"
python3 - "$repo/bin/observer.sh" "$S/evidence.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
i = s.index("\ngather_audit_evidence() {") + 1
open(sys.argv[2], "w").write(s[i:s.index("\n}\n", i) + 3])
PY
evidence() { ( set -uo pipefail; repo="$repo"; . "$repo/bin/lib/pid-identity.sh"; . "$S/evidence.sh"; TEAM_DIR="$1" OBSERVER_AUDIT_DAEMONS=none PATH="$S/stub:$PATH" gather_audit_evidence 2>&1 ); }
e="$(evidence "$TEAM_DIR")"
[[ "$e" == *"GATE CHECKS SKIPPED (fail open) IN THE LAST 24 H"*"health/gate-failopen-skips.log: 2 (last: "* ]] && ok "the evidence names each log with skips" || no "evidence" "$(tail -8 <<<"$e")"
mkdir -p "$S/clean/health"; e="$(evidence "$S/clean")"
[[ "$e" == *"GATE CHECKS SKIPPED (fail open) IN THE LAST 24 H"*$'\n  (none)' ]] && ok "no skips: (none)" || no "clean evidence" "$(tail -3 <<<"$e")"
grep -q 'answering items (a)-(j)' "$repo/bin/observer.sh" && grep -q '^(j) GATE SKIPS:' "$repo/bin/observer.sh" && ok "the audit mandate asks for it" || no "audit mandate"

printf '\nfailopen-skips.test.sh: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
