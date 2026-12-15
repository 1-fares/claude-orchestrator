#!/usr/bin/env bash
# aside-retention.test.sh: bin/aside-retention.py asks the owner of an old archived or set-aside dir once, keeps what is
# claimed, and with --delete removes only the directories it asked about, strictly inside its two roots.
#
# Fixtures only: both roots, the run dir and every directory outside the roots that must survive are made under one
# throwaway directory (bin/tests/lib/with-scratch.py). The bus is a stub. The time is AR_NOW (honoured only with
# AR_TEST_SEAMS=1), counted in days from the start of this test: a ctime is always the real time, so the fixtures are
# made today, archived under today's date, and "now" is some days ahead. The docker is a stub.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${1:-}" != --scratch ]; then exec python3 -I "$repo/bin/tests/lib/with-scratch.py" aside-retention -- bash "$0"; fi
W="$2"
[ -n "$W" ] && [ -d "$W" ] || { echo "FATAL: no scratch directory"; exit 2; }
P="$repo/bin/aside-retention.py"
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
export NOTIFY_SINK="$W/notify.sink" WATCH_ALERT_SINK="$W/watch.sink"
unset TEAM_DIR DEPLOY_DIR TMP_SCRATCH_ROOT TMP_ARCHIVE_DIR TMP_ASIDE_DIR TMP_MOVER_PROJECTS_DIR TMP_MOVER_SESSIONS_DIR TMP_MOVER_NOTES \
  ASIDE_RETENTION_DAYS ASIDE_RETENTION_GRACE_H ASIDE_RETENTION_ASK_MAX_CHARS AR_NO_BTIME
export TMP_SCRATCH_CONF="$repo/config/tmp-scratch.conf"
helpers=()
stop_helpers() { local p; for p in ${helpers[@]+"${helpers[@]}"}; do kill "$p" 2>/dev/null; done; }
trap stop_helpers EXIT

load() { local code="$1"; shift; python3 -I - "$P" "$@" <<PY
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("ar", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
$code
PY
}
T0="$(date +%s)"
at() { date -u -d "@$((T0 + $1*86400 + ${2:-0}*3600 + 3600))" +%Y-%m-%dT%H:%M:%S; }   # at <days> [hours]: an AR_NOW
day() { date -u -d "@$((T0 + $1*86400))" +%Y-%m-%d; }                                  # day <days>: a date dir
FB="$W/fakebin"; mkdir -p "$FB"; export PATH="$FB:$PATH" AR_FAKE_DOCKER=""
cat > "$FB/docker" <<'SH'
#!/bin/sh
# fake docker: AR_FAKE_DOCKER=fail, or the source path of one bind mount
[ "$AR_FAKE_DOCKER" = fail ] && exit 1
case "$1" in ps) echo c1 ;; inspect) printf '%s\n' "$AR_FAKE_DOCKER" ;; esac
SH
chmod +x "$FB/docker"
# The processes of this host that cannot be read are no part of what is tested but in section 10.
TMP_SCRATCH_UNREADABLE_OK="$(load 'names = [p["comm"] for p in m.checks.scan_processes(os.getuid(), os.getpid()) if p["missing"]]
print(",".join([m.conf.DEFAULTS["TMP_SCRATCH_UNREADABLE_OK"]] + names))')"; export TMP_SCRATCH_UNREADABLE_OK
[ "$(load 'print(m.checks.btime_ns(sys.argv[2]) is not None)' "$W")" = True ] || { echo "  FAIL the file system of $W reports no creation time, so nothing can be removed there: set TMPDIR to one that does"; exit 1; }

buslog="$W/bus.log"; : > "$buslog"
cat > "$W/fakebus.py" <<PY
import os, sys
a = sys.argv[1:]
with open("$buslog", "a") as f:
    f.write("TO=" + a[a.index("--to") + 1] + " NAME=" + os.environ.get("BUS_SEND_NAME", "") + " TEXT=" + a[a.index("--text") + 1] + "\n")
PY
printf 'import sys\nsys.exit(1)\n' > "$W/failbus.py"
# fixture <name>: a fresh pair of roots and a run dir; sets A, S, T, R (report), STATE.
fixture() { A="$W/$1/tmp-archive"; S="$W/$1/tmp-aside"; T="$W/$1/team"; mkdir -p "$T" "$S" "$A"; R="$T/reports/aside-retention.md"; STATE="$T/health/aside-retention-state.json"; }
# marked: what the mover does to a directory it archives; every archived fixture gets it but those under unmarked/.
marked() { [ -d "$A" ] || return 0; find "$A" -mindepth 3 -maxdepth 3 -type d ! -path '*/unmarked/*' ! -exec test -e {}/.tmp-scratch-mover \; \
  -exec sh -c 'echo "tmp-scratch-mover: moved by this test" > "$1/.tmp-scratch-mover"' _ {} \; ; }
run() { # run <AR_NOW> [args...]: sets out, rc
  local t="$1"; shift; marked
  out="$(env AR_TEST_SEAMS=1 AR_NOW="$t" AR_BUS_SEND="${BUS:-$W/fakebus.py}" python3 -I "$P" --team-dir "$T" --archive "$A" --aside "$S" "$@" 2>&1)"; rc=$?
}
rec() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["paths"].get(sys.argv[2],{}).get(sys.argv[3]) or "-")' "$STATE" "$1" "$2"; }
edit_state() { local code="$1"; shift; python3 -I -c 'import json,os,sys
p = sys.argv[1]; st = json.load(open(p)); '"$code"'
json.dump(st, open(p, "w"))' "$STATE" "$@"; }
asked() { grep -qF "$2 (" <<<"$(grep "^TO=$1 " "$buslog")"; }   # asked <owner> <path>

echo "== 1. what is listed, and for whom"
fixture a
D="$A/$(day 0)"; V="$W/a/outside"; PK=-home-user-projects-app
mkdir -p "$V/victim" "$V/victim2" "$V/swapped/old-swap"
for v in victim victim2 swapped/old-swap; do echo keep-me > "$V/$v/marker"; done
mkdir -p "$D/implementer/old1" "$D/implementer/claimed" "$D/implementer/inner" "$D/$PK/sess1" "$A/$(day 17)/tester2/young" \
  "$D/devops/old-swap" "$A/not-a-date/implementer/x" "$S/tester2/oldaside" "$S/random-old" "$S/tester2/fresh"
echo data > "$D/implementer/old1/f"; : > "$D/implementer/claimed/.keep"; echo f > "$D/implementer/plain-file"
ln -s "$V/victim2" "$D/implementer/inner/link-out"       # a symlink INSIDE a candidate, pointing out
ln -s "$V/victim" "$D/implementer/link-out"              # a symlink where a candidate would be
ln -s "$V" "$D/reviewer"                                 # a symlink where an owner would be
touch -d "30 days ago" "$S/tester2/oldaside" "$S/random-old"; touch -d "$(at 18)Z" "$S/tester2/fresh"
run "$(at 5)"
[ "$rc" = 0 ] && ! grep -q '^- ' "$R" && ok "a dir set aside today with files of last month in it is young: its ctime counts" || no "ctime" "$(cat "$R")"
run "$(at 19 0)"
listed() { grep -qF -- "- $1 | owner $2 | $3" "$R"; }
[ "$rc" = 0 ] && listed "$D/implementer/old1" implementer "19d" && ok "POSITIVE CONTROL: an old archived dir is listed for its role, aged from its date dir" || no "old1" "rc=$rc $out"
listed "$D/$PK/sess1" orchestrator 19d && ok "a project key is no role: the orchestrator's" || no "project key" "$(cat "$R")"
listed "$S/tester2/oldaside" tester2 19d && listed "$S/random-old" orchestrator 19d && ok "the aside dir: <role>/<entry> for the role (tester2 is a tester), any other dir for the orchestrator" || no "aside" "$(cat "$R")"
! grep -qE 'young|tester2/fresh' "$R" && ok "younger than 7 days: not listed" || no "young" "$(cat "$R")"
! grep -qE 'implementer/link-out|/reviewer/|plain-file|not-a-date' "$R" && ok "symlinks, plain files and other dirs are never entries" || no "non-entries" "$(cat "$R")"
mkdir -p "$D/unmarked/backup" "$D/unmarked/faked"; echo "not the mover's" > "$D/unmarked/faked/.tmp-scratch-mover"; rep0="$(grep -c '^- ' "$R")"
run "$(at 19 0)"
[ "$(grep -c '^- ' "$R")" = "$rep0" ] && grep -qF "NOTE: 2 directories under $A have the shape of an entry but hold no .tmp-scratch-mover file" "$R" \
  && ok "a directory that the mover did not archive is no entry, whatever its place: only counted" || no "unmarked" "$(cat "$R")"
run "$(at 19 0)" keep "$D/unmarked/backup"
[ "$rc" = 2 ] && grep -q 'holds no .tmp-scratch-mover file, so nothing here ever removes it' <<<"$out" && ok "... and keep says that it needs no claim" || no "keep unmarked" "rc=$rc $out"
[ ! -s "$buslog" ] && ok "without --ask nothing is sent" || no "list run sent" "$(cat "$buslog")"
grep -q 'claim .keep file' <<<"$(grep -F "$D/implementer/claimed |" "$R")" && ok "a .keep is a claim" || no ".keep" "$(cat "$R")"
d="$(load 'print(*(m.is_role(n) for n in sys.argv[2:]))' implementer tester12 orchestrator s _TEMPLATE -home 2 Tester nosuchrole)"
[ "$d" = "True True True False False False False False False" ] && ok "a role is a name whose base has a role file in roles/, or the orchestrator" || no "is_role" "$d"

echo "== 2. one ask per owner, then the grace period"
run "$(at 19 0)" --ask
n=0; for o in implementer tester2 orchestrator devops; do [ "$(grep -c "^TO=$o NAME=aside-retention " "$buslog")" = 1 ] && n=$((n+1)); done
[ "$n" = 4 ] && [ "$(grep -c . "$buslog")" = 4 ] && ok "one line to each of the four owners" || no "asks" "$(cat "$buslog")"
asked implementer "$D/implementer/old1" && asked implementer "$D/implementer/inner" && ! grep -q implementer/claimed "$buslog" \
  && ok "the line names each path literally, never the claimed one" || no "ask text" "$(cat "$buslog")"
run "$(at 19 1)" --ask
[ "$(grep -c . "$buslog")" = 4 ] && ok "a second --ask sends nothing" || no "asked twice" "$(cat "$buslog")"
run "$(at 19 6)" --delete
grep -q ' 0 due, 0 deleted' <<<"$out" && [ -d "$D/implementer/old1" ] && ok "6 h after the ask nothing is due, with --delete too" || no "grace" "$out"
run "$(at 20 1)"
left=0; for d in "$D/implementer/old1" "$D/implementer/inner" "$D/$PK/sess1" "$S/tester2/oldaside" "$S/random-old"; do [ -d "$d" ] && left=$((left+1)); done
grep -qF "WOULD DELETE $D/implementer/old1 " <<<"$out" && [ "$left" = 5 ] && ok "after the grace, without --delete: WOULD DELETE, nothing removed" || no "no --delete" "left=$left $out"

echo "== 3. claims, and --delete"
run "$(at 20 1)" keep "$S/random-old"
[ "$rc" = 0 ] && [ "$(rec "$S/random-old" claim)" = "keep command" ] && ok "keep <path> records a claim" || no "keep" "rc=$rc $out"
: > "$D/$PK/sess1/.keep"                                  # a .keep that appears after the ask
run "$(at 20 1)" keep "$V/victim"; a=$rc
run "$(at 20 1)" keep "$D/implementer"; b=$rc
run "$(at 20 1)" keep "$D"
[ "$a$b$rc" = 222 ] && grep -q 'would protect nothing' <<<"$out" && ok "keep on anything but an entry (outside the roots, an owner dir, a date dir) is refused, rc 2" || no "keep refusals" "$a $b $rc"
mv "$D/devops" "$W/a/devops-moved"; ln -s "$V/swapped" "$D/devops"   # an asked path whose parent is now a symlink out of the root
run "$(at 20 1)" --delete
[ "$rc" = 0 ] && [ ! -e "$D/implementer/old1" ] && [ ! -e "$D/implementer/inner" ] && [ ! -e "$S/tester2/oldaside" ] \
  && ok "POSITIVE CONTROL: the three unclaimed dirs are removed" || no "delete" "rc=$rc $out"
[ -d "$D/implementer/claimed" ] && [ -d "$D/$PK/sess1" ] && [ -d "$S/random-old" ] && ok "a .keep at the start, a .keep after the ask and a keep command all hold" || no "claims" "$out"
[ -d "$A/$(day 17)/tester2/young" ] && [ -d "$S/tester2/fresh" ] && ok "young dirs stay" || no "young removed" "$out"
[ -f "$V/victim/marker" ] && [ -f "$V/victim2/marker" ] && [ -L "$D/implementer/link-out" ] && ok "what symlinks point to is untouched, also from inside a removed dir" || no "victims" "$(ls -R "$V")"
[ -f "$V/swapped/old-swap/marker" ] && grep -qF "SKIP $D/devops/old-swap" <<<"$out" && ok "an owner dir that became a symlink out of the root: skipped" || no "swapped parent" "$out"
grep -qF "DELETED $D/implementer/old1 " "$T/reports/aside-retention.log" && ok "each removal is logged with its path" || no "log" "$(cat "$T/reports/aside-retention.log")"
mkdir -p "$A/$(day 1)/tester2/later"
BUS="$W/failbus.py" run "$(at 20 2)" --ask
grep -q 'ASK FAILED tester2' <<<"$out" && [ "$(rec "$A/$(day 1)/tester2/later" asked_at)" = - ] && ok "a failed send is logged and not recorded as an ask" || no "failed send" "$out"
run "$(at 20 3)" --ask
asked tester2 "$A/$(day 1)/tester2/later" && ok "... so the next run asks" || no "ask after failure" "$(cat "$buslog")"

echo "== 4. names, young claims, claims made during a run, the lock"
fixture b; D="$A/$(day 0)"; I="$D/implementer"; : > "$buslog"
weird="$I/we ird | x
- forged"
mkdir -p "$I/c1" "$I/c2" "$weird" "$S/tester2/busy" "$S/tester2/young"
touch -d "30 days ago" "$S/tester2/busy"; touch -d "$(at 18)Z" "$S/tester2/young"
run "$(at 19 0)" --ask
[ "$(grep -c forged "$R")" = 1 ] && grep -qF '"'"$I"'/we ird | x\n- forged"' "$R" && ok "a name with a line break or '|' is JSON-quoted, one line in the report" || no "odd name" "$(cat "$R")"
run "$(at 19 0)" keep "$S/tester2/young"; a=$rc
run "$(at 20 0)" --ask; run "$(at 29 0)" --ask
[ "$a" = 0 ] && grep -q 'claim keep command' <<<"$(grep -F "$S/tester2/young |" "$R")" && ! asked tester2 "$S/tester2/young" \
  && ok "a claim on a young entry holds once it is old" || no "young claim" "$(cat "$R")"
cat > "$W/claimbus.py" <<PY
import json   # a claim written to the state file while the run is sending
p = "$STATE"; st = json.load(open(p))
st["paths"].setdefault("$I/c1", {})["claimed_at"] = "2026-01-01T00:00:00Z"
json.dump(st, open(p, "w"))
PY
mkdir -p "$D/devops/new1"
BUS="$W/claimbus.py" run "$(at 30 1)" --ask --delete
[ -d "$I/c1" ] && grep -qF "SKIP $I/c1: claimed" <<<"$out" && [ ! -e "$I/c2" ] && ok "a claim recorded during the run is seen before the removal; the unclaimed neighbour is removed" || no "claim during run" "$out"
mkdir -p "$S/tester2/busy/deep"; touch -d "$(at 30)Z" "$S/tester2/busy/deep/f"
run "$(at 30 2)" --delete
[ -d "$S/tester2/busy" ] && ok "an aside entry with a new file deep inside is young again" || no "busy" "$out"
mkdir -p "$I/c5"; run "$(at 30 2)" keep "$I/c5"
mv "$A" "$W/b/away"; run "$(at 30 3)" --ask; mv "$W/b/away" "$A"
[ "$(rec "$I/c5" claim)" = "keep command" ] && ok "a root that is missing for a run loses no claim" || no "missing root" "$(cat "$STATE")"
( exec 9>"$T/health/aside-retention.lock"; flock 9; : > "$W/b/locked"; exec sleep 2 ) & helpers+=("$!")
for _ in $(seq 50); do [ -e "$W/b/locked" ] && break; sleep 0.1; done
run "$(at 30 4)" --ask --delete
[ "$rc" = 0 ] && grep -q 'another run holds the lock; nothing done' <<<"$out" && ok "a run that finds the lock held does nothing, rc 0" || no "lock" "rc=$rc $out"
mkdir -p "$I/c4"; run "$(at 30 4)" keep "$I/c4"
[ "$rc" = 0 ] && [ "$(rec "$I/c4" claim)" = "keep command" ] && ok "keep waits for the lock and then records the claim" || no "keep under lock" "rc=$rc $out"
for i in $(seq 60); do mkdir -p "$A/$(day 1)/deployment/entry-with-a-long-name-for-the-bus-line-$i"; done
: > "$buslog"; run "$(at 30 6)" --ask
l="$(grep '^TO=deployment ' "$buslog")"; f="$(grep -o 'the list is in [^ ]*\.txt' <<<"$l" | cut -d' ' -f5)"
[ "${#l}" -lt 3100 ] && [ -f "$f" ] && [ "$(grep -c . "$f")" = 60 ] && ok "an ask over ASIDE_RETENTION_ASK_MAX_CHARS names a file that lists all 60" || no "long ask" "${#l} $f"

echo "== 5. the settings and the refused roots"
mkdir -p "$A/$(day 27)/implementer/three-days" "$A/$(day 29)/implementer/one-day"
cp "$R" "$W/b/report-before"
bad_setting() { env "$1=$2" AR_TEST_SEAMS=1 AR_NOW="$(at 30 6)" AR_BUS_SEND="$W/fakebus.py" python3 -I "$P" --team-dir "$T" --archive "$A" --aside "$S" --ask --delete 2>&1; }
for v in ASIDE_RETENTION_DAYS=5000 ASIDE_RETENTION_DAYS=90d ASIDE_RETENTION_DAYS=0 "ASIDE_RETENTION_DAYS=30 days" ASIDE_RETENTION_GRACE_H=² TMP_MOVER_MIN_AGE_H=x; do
  out="$(bad_setting "${v%%=*}" "${v#*=}")"; rc=$?
  [ "$rc" = 2 ] && grep -qF "$v is not a whole number" <<<"$out" && cmp -s "$R" "$W/b/report-before" && ok "$v: refused and named, never taken as the default" || no "$v" "rc=$rc $out"
done
out="$(TMP_SCRATCH_CONF="$W/no-such.conf" python3 -I "$P" --team-dir "$T" 2>&1)"; rc=$?
[ "$rc" = 2 ] && grep -qF "$W/no-such.conf cannot be read" <<<"$out" && ok "TMP_SCRATCH_CONF naming a missing file: refused" || no "missing conf" "rc=$rc $out"
ASIDE_RETENTION_DAYS=2 run "$(at 30 6)"
grep -q three-days "$R" && ! grep -q one-day "$R" && ok "ASIDE_RETENTION_DAYS=2 lists a 3-day-old dir, not a 1-day-old one" || no "days" "$(cat "$R")"
printf 'TMP_ARCHIVE_DIR=%s\nTMP_ASIDE_DIR=%s\nASIDE_RETENTION_DAYS=2\n' "$A" "$S" > "$W/site.conf"
o1="$(env AR_TEST_SEAMS=1 AR_NOW="$(at 30 6)" TMP_SCRATCH_CONF="$W/site.conf" TEAM_DIR="$T" python3 -I "$P" 2>&1)"; a=$?
grep -q three-days "$R"; b=$?
mkdir -p "$T/tmp-archive/$(day 0)/implementer/in-run-dir" "$T/tmp-aside"
HA="$W/home2/.local/state/claude-orchestrator/tmp-archive"; mkdir -p "$HA/$(day 0)/implementer/in-home"; (A="$HA"; marked); (A="$T/tmp-archive"; marked)
o2="$(env AR_TEST_SEAMS=1 AR_NOW="$(at 30 6)" HOME="$W/home2" TEAM_DIR="$T" python3 -I "$P" 2>&1)"; c=$?
[ "$a$b$c" = 000 ] && listed "$HA/$(day 0)/implementer/in-home" implementer 30d && ! grep -q in-run-dir "$R" && ok "the roots come from the config file; by default the archive is in the home directory, not in the run dir" || no "roots" "$a $b $c $o1 $o2"
refuse() { local what="$1" want="$2"; shift 2; out="$(env HOME="$W/home" python3 -I "$P" --team-dir "$T" "$@" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && grep -q "$want" <<<"$out"; then ok "refused: $what"; else no "refused: $what" "rc=$rc $out"; fi; }
mkdir -p "$W/elsewhere"
refuse "the aside dir inside the archive" overlap --archive "$A" --aside "$A/aside"
refuse "the archive inside the aside dir" overlap --archive "$S/archive" --aside "$S"
refuse "one dir for both" overlap --archive "$A" --aside "$A"
ln -s "$A" "$W/b/same"; refuse "one dir for both, through a symlink" overlap --archive "$A" --aside "$W/b/same"
refuse "the run dir as the aside dir" 'is or holds the run dir' --archive "$A" --aside "$T"
refuse "a dir that holds the run dir" 'is or holds the run dir' --archive "$W/elsewhere" --aside "$W/b"
refuse "the clone" 'is or holds this clone' --archive "$A" --aside "$repo"
refuse "the home directory" 'is or holds the home directory' --archive "$A" --aside "$W/home"
refuse "the root directory" 'overlap\|is or holds' --archive "$W/elsewhere" --aside /
TMP_ASIDE_DIR=rel/aside refuse "a relative path setting" 'TMP_ASIDE_DIR=rel/aside is not an absolute path' --archive "$A"
out="$(python3 -I "$P" 2>&1)"; rc=$?; [ "$rc" = 2 ] && grep -q 'no run dir' <<<"$out" && ok "refused: no run dir" || no "no run dir" "rc=$rc $out"

echo "== 6. changes between the check and the removal; dirs that cannot be removed whole"
fixture c; D="$A/$(day 0)"; I="$D/implementer"; : > "$buslog"
SD="$W/c/outside"; SD2="$W/c/outside2"; mkdir -p "$SD/e2" "$SD2/e3"; echo keep-me > "$SD/e2/precious"; echo keep-me > "$SD2/e3/precious"
mkdir -p "$D/swapper/e2" "$D/swapper/ctl" "$D/swapper2/e3" "$I/abbr" "$I/locked/inner" "$I/rodir/sub"
for f in "$D/swapper/e2" "$D/swapper2/e3" "$I/locked/inner" "$I/rodir/sub"; do echo f > "$f/f"; done
marked; chmod 100 "$I/locked"; chmod 555 "$I/rodir/sub"
run "$(at 19 0)" --ask
run "$(at 20 1)" --del
[ "$rc" = 2 ] && [ -d "$I/abbr" ] && [ -d "$D/swapper/ctl" ] && ok "an abbreviated option (--del) is an error, not --delete" || no "--del" "rc=$rc $out"
# The owner dir is swapped right after the last check passed: swapper/ for a symlink out of the roots, swapper2/ for a
# real dir from outside that has an e3 of its own (only the directory identity tells that one apart).
out="$(AR_TEST_SEAMS=1 AR_NOW="$(at 20 1)" AR_BUS_SEND="$W/fakebus.py" load 'orig = m.used_by
argv = sys.argv[2:]; swaps = [argv[0:4], argv[4:8]]; rest = argv[8:]
def wrapped(path):
    r = orig(path)
    for target, away, to, mode in swaps:
        owner = os.path.dirname(target)
        if r[0] is None and path == target and not os.path.lexists(away):
            os.rename(owner, away)
            os.symlink(to, owner) if mode == "link" else os.rename(to, owner)
    return r
m.used_by = wrapped
sys.exit(m.main(rest))' "$D/swapper/e2" "$W/c/swapper-away" "$SD" link "$D/swapper2/e3" "$W/c/swapper2-away" "$SD2" dir \
  --team-dir "$T" --archive "$A" --aside "$S" --delete 2>&1)"; rc=$?
chmod 700 "$I/locked" "$I/rodir/sub"
[ -f "$SD/e2/precious" ] && [ -f "$W/c/swapper-away/e2/f" ] && grep -qF "SKIP $D/swapper/e2: changed after the check" <<<"$out" && ! grep -qF "DELETED $D/swapper/e2" <<<"$out" \
  && ok "the owner dir became a symlink after the check: nothing removed on either side" || no "swap link" "$out"
[ -f "$D/swapper2/e3/precious" ] && [ -f "$W/c/swapper2-away/e3/f" ] && grep -qF "SKIP $D/swapper2/e3: changed after the check" <<<"$out" \
  && ok "the owner dir became another real dir after the check: its entry of the same name stays" || no "swap dir" "$out"
[ -f "$I/locked/inner/f" ] && grep -qF "SKIP $I/locked: " <<<"$out" && [ -f "$I/rodir/sub/f" ] && grep -qF "SKIP $I/rodir: " <<<"$out" \
  && ok "an unreadable subdir, or one whose files cannot be removed: the entry is skipped whole" || no "half removal" "$out"
[ "$rc" = 0 ] && [ ! -e "$I/abbr" ] && [ ! -e "$W/c/swapper-away/ctl" ] && ok "control: the other two entries are removed in that run, rc 0" || no "swap control" "rc=$rc $out"

echo "== 7. a damaged state file"
mkdir -p "$I/naive" "$I/cx"
edit_state 'st["paths"][sys.argv[2]] = {"asked_at": "2026-01-01T00:00:00"}; st["paths"][sys.argv[3]] = None' "$I/naive" "$I/locked"
: > "$buslog"; run "$(at 21 1)" --ask --delete
[ "$rc" = 0 ] && ! grep -q Traceback <<<"$out" && grep -qF "BAD ASK TIME $I/naive" <<<"$out" && [ -d "$I/naive" ] && asked implementer "$I/naive" \
  && ok "an asked time without a zone starts the ask again" || no "naive time" "rc=$rc $out"
grep -qF "BAD RECORD $I/locked" <<<"$out" && [ -d "$I/locked" ] && ok "a record that is not an object is reset, the entry stays" || no "null record" "$out"
printf '{"paths": {"%s": {"claimed_at": "2026-01-01T00:00:00Z"' "$I/cx" > "$STATE"; cp "$STATE" "$W/c/state-before"
: > "$buslog"; run "$(at 29 1)" --ask --delete
[ "$rc" = 0 ] && ! grep -q Traceback <<<"$out" && [ -d "$I/cx" ] && [ -d "$I/naive" ] && cmp -s "$STATE" "$W/c/state-before" \
  && ok "a truncated state file (it may hold claims): nothing removed, the file left byte for byte" || no "truncated state" "rc=$rc $out"
grep -q '^NOTE: .*state file' "$R" && [ "$(grep -c '^TO=orchestrator .*state file' "$buslog")" = 1 ] && [ "$(grep -c . "$buslog")" = 1 ] && ok "... a NOTE in the report and one line to the orchestrator" || no "state note" "$(cat "$buslog")"
run "$(at 29 1)" keep "$I/cx"
[ "$rc" = 2 ] && grep -q 'Claim NOT recorded' <<<"$out" && cmp -s "$STATE" "$W/c/state-before" && ok "... and keep refuses (rc 2)" || no "keep on a bad state" "rc=$rc $out"
python3 -I -c 'import sys; open(sys.argv[1], "w").write("{\"paths\": " + "[" * 200000 + "]" * 200000 + "}")' "$STATE"; cp "$STATE" "$W/c/state-before"
run "$(at 29 1)" --ask --delete
[ "$rc" = 0 ] && ! grep -q Traceback <<<"$out" && cmp -s "$STATE" "$W/c/state-before" && [ -d "$I/naive" ] && ok "deeply nested JSON is unreadable too, no traceback" || no "nested state" "rc=$rc $(head -c 300 <<<"$out")"
mv "$STATE" "$W/c/state-corrupt"; mv "$S" "$W/c/aside-real"; ln -s "$W/c/aside-real" "$S"
run "$(at 29 2)"
grep -qF "NOTE: $S is a symlink" "$R" && ok "a root that is a symlink is named in the report" || no "symlinked root" "$(head -5 "$R")"

echo "== 8. the ask is about one directory, not about its path"
fixture d; I="$A/$(day 0)/implementer"; : > "$buslog"
mkdir -p "$I/r1" "$I/r2" "$I/r4"; echo old > "$I/r1/f"
run "$(at 19 0)" --ask
id="$(rec "$I/r4" ident)"
[ "$id" = "$(load 'print(m.ident_of(sys.argv[2]))' "$I/r4")" ] && [ "$((${id##*:} / 1000000000))" = "$(stat -c %W "$I/r4")" ] && ok "the ask records device:inode:creation time" || no "identity" "$id"
mv "$I/r1" "$W/d/r1-asked"; mkdir "$I/r1"; echo new > "$I/r1/g"
# r4: as if deleted and recreated with the freed inode handed out again: the recorded ask has this device:inode and an older creation time
edit_state 'i = st["paths"][sys.argv[2]]["ident"].split(":"); st["paths"][sys.argv[2]]["ident"] = "%s:%s:%d" % (i[0], i[1], int(i[2]) - 10**9)' "$I/r4"
: > "$buslog"; run "$(at 20 1)" --ask --delete
[ -f "$I/r1/g" ] && grep -qF "REPLACED $I/r1" <<<"$out" && asked implementer "$I/r1" && ok "another dir put at an asked path is not removed on the old ask: REPLACED, asked again" || no "replaced" "$out"
[ -d "$I/r4" ] && grep -qF "REPLACED $I/r4" <<<"$out" && asked implementer "$I/r4" && ok "... nor one with the same inode and another creation time" || no "same inode" "$out"
[ ! -e "$I/r2" ] && ok "control: the dir that is still the same is removed in that run" || no "replaced control" "$out"
run "$(at 21 2)" --delete
[ ! -e "$I/r1" ] && [ ! -e "$I/r4" ] && ok "the replacements go after a grace period of their own" || no "own grace" "$out"
mkdir -p "$I/r3" "$I/r6" "$I/r7"
edit_state 's = os.lstat(sys.argv[3]); old = "2026-01-01T00:00:00Z"
st["paths"][sys.argv[2]] = {"asked_at": old}; st["paths"][sys.argv[3]] = {"asked_at": old, "ident": "%d:%d" % (s.st_dev, s.st_ino)}' "$I/r3" "$I/r6"
run "$(at 21 3)" --delete
[ -d "$I/r3" ] && [ -d "$I/r6" ] && [ "$(grep -c REPLACED <<<"$out")" = 2 ] && ok "an ask recorded without an identity, or without a creation time, is not enough to remove" || no "old records" "$out"
: > "$buslog"; AR_NO_BTIME=1 run "$(at 21 4)" --ask; AR_NO_BTIME=1 run "$(at 23 1)" --ask --delete
[ -d "$I/r7" ] && asked implementer "$I/r7" && grep -qF "SKIP $I/r7: no creation time" <<<"$out" && ok "no creation time readable: asked about, never removed, and said so" || no "no btime" "$out"
mkdir -p "$I/r8"
d="$(load 'p, root = sys.argv[2:]; d, i, b = m.checks.ident_tuple(p)
try:
    m.checks.remove_entry(p, root, (d, i, b + 1)); print("removed")
except m.checks.Changed:
    print("refused", os.path.isdir(p), end=" ")
m.checks.remove_entry(p, root, (d, i, b)); print(os.path.lexists(p))' "$I/r8" "$A")"
[ "$d" = "refused True False" ] && ok "the removal itself refuses another creation time, and removes the right directory" || no "remove_entry" "$d"

echo "== 9. what happens after the ask: a change, a .keep, another run dir, a clock that is set forward"
fixture e; I="$A/$(day 0)/implementer"; : > "$buslog"
odd="$I/"$'odd\xff\xfename'
mkdir -p "$I"/{written,deep/a/b,kept/a,other-run,plain,clock} "$odd"
for e in written deep kept other-run plain clock; do echo f > "$I/$e/f"; done
AR_UPTIME="b1 1000" run "$(at 19 0)" --ask
asked implementer "$I/written" && asked implementer "$I/deep" && asked implementer "\"$I/odd\\udcff\\udcfename\"" && ok "precondition: asked; a name that is not UTF-8 is written JSON-quoted" || no "precondition ask" "$out $(cat "$buslog")"
echo more >> "$I/written/f"; : > "$I/deep/a/b/.keep"
AR_UPTIME="b1 200000" run "$(at 20 1)" keep "$I/kept"
[ "$rc" = 0 ] && [ -f "$I/kept/.keep" ] && ok "keep also creates <entry>/.keep" || no "keep file" "rc=$rc $(ls -A "$I/kept")"
chmod 500 "$I/other-run"; AR_UPTIME="b1 200000" run "$(at 20 1)" keep "$I/other-run"; chmod 700 "$I/other-run"
if [ "$(id -u)" = 0 ]; then ok "root writes into any dir: a .keep that cannot be created is not tested here"
else [ "$rc" = 2 ] && grep -q 'the claim holds for this run dir only' <<<"$out" && ok "... and says so, rc 2, where it cannot" || no "keep without file" "rc=$rc $out"; fi
AR_UPTIME="b1 4600" run "$(at 30)" --delete
[ -d "$I/plain" ] && grep -qF "WAIT $I/plain: asked $(at 19 0)Z, but the host was up for only 1.0h of that" <<<"$out" && grep -q ' 0 due, 0 deleted' <<<"$out" \
  && ok "the clock was set 11 days forward an hour after the ask: nothing is due" || no "clock jump" "$out"
AR_UPTIME="b2 36000" run "$(at 30 1)" --delete; a="$(grep -c 'only 11.0h of that' <<<"$out")"
AR_UPTIME="b3 46799" run "$(at 30 2)" --delete; b="$(grep -c 'only 24.0h of that' <<<"$out")"
[ "$a" -ge 2 ] && [ "$b" -ge 2 ] && [ -d "$I/plain" ] && ok "after a restart the uptime is added up: 1 h, 10 h, 13 h less a second" || no "uptime" "$a $b $out"
AR_UPTIME="b3 46800" run "$(at 30 3)" --delete
[ "$rc" = 0 ] && [ ! -e "$I/plain" ] && [ ! -e "$odd" ] && grep -qF "DELETED \"$I/odd\\udcff\\udcfename\" (" "$T/reports/aside-retention.log" && ok "POSITIVE CONTROL: 24 h of it, and they go, also the one with the odd name, which the log names" || no "after the grace" "rc=$rc $out"
[ -f "$I/written/f" ] && grep -qF "CHANGED $I/written: " "$T/reports/aside-retention.log" && ok "written to after the ask: the ask starts again" || no "changed" "$out"
[ -d "$I/deep" ] && grep -qF 'claim .keep file a/b/.keep' <<<"$(grep -F "$I/deep |" "$R")" && ok "a .keep two levels down is a claim" || no "deep .keep" "$(cat "$R")"
mkdir -p "$I/late-keep/a"; run "$(at 30 4)" --ask; : > "$buslog"
out="$(AR_TEST_SEAMS=1 AR_NOW="$(at 32)" AR_BUS_SEND="$W/fakebus.py" load 'orig = m.safe_to_remove
def wrapped(path, roots):
    if path == sys.argv[2]:
        open(path + "/a/.keep", "w").close()
    return orig(path, roots)
m.safe_to_remove = wrapped
sys.exit(m.main(sys.argv[3:]))' "$I/late-keep" --team-dir "$T" --archive "$A" --aside "$S" --delete 2>&1)"
[ -d "$I/late-keep" ] && grep -qF "SKIP $I/late-keep: .keep appeared ($I/late-keep/a/.keep)" <<<"$out" && ok "... also one that appears just before the removal" || no "late .keep" "$out"
T="$W/e/team2"; mkdir -p "$T"; R="$T/reports/aside-retention.md"; STATE="$T/health/aside-retention-state.json"   # the next run of the team: the same archive, a state of its own
run "$(at 40)" --ask; run "$(at 42)" --ask --delete
[ -d "$I/kept" ] && [ -d "$I/deep" ] && [ ! -e "$I/clock" ] && [ ! -e "$I/other-run" ] && ok "a claim made with keep holds in the next run dir, over the same archive; the unclaimed ones go" || no "claim lost with the run dir" "$out"

echo "== 10. an entry in use"
fixture f; I="$A/$(day 0)/implementer"; : > "$buslog"; U="$W/f/uses"; mkdir -p "$U" "$I"/{cwd-4f1c,fd-4f1c,arg-4f1c/out,env-4f1c,link-4f1c,box-4f1c/data,free-4f1c}
for e in cwd fd arg env link box free; do echo f > "$I/$e-4f1c/f"; done
ln -s "$I/link-4f1c" "$U/lnk"
run "$(at 19)" --ask
( cd "$I/cwd-4f1c" && exec env -u PWD -u OLDPWD timeout 300 sleep 300 ) & helpers+=("$!")
( cd / && exec timeout 300 sleep 300 9<"$I/fd-4f1c/f" ) & helpers+=("$!")
( cd "$I" && exec timeout 300 bash -c 'sleep 300; :' ar-holder arg-4f1c/out/log ) & helpers+=("$!")
( cd / && AR_HOLDER_OUT="$I/env-4f1c/log" exec timeout 300 sleep 300 ) & helpers+=("$!")
( cd / && exec timeout 300 bash -c 'sleep 300; :' ar-holder "$U/lnk/log" ) & helpers+=("$!")
sleep 0.3
AR_FAKE_DOCKER=fail run "$(at 21)" --delete; a="$(grep -c 'docker mounts cannot be read' <<<"$out")"
printf '#!/bin/sh\necho "lsof: broken" >&2; exit 1\n' > "$FB/lsof"; chmod +x "$FB/lsof"; run "$(at 21)" --delete; b="$(grep -c 'lsof rc 1: lsof: broken' <<<"$out")"
printf '#!/bin/sh\nexec %s "$@"\n' "$(PATH="${PATH#"$FB:"}" command -v lsof)" > "$FB/lsof"
[ "$a" = 2 ] && [ "$b" = 2 ] && [ -d "$I/free-4f1c" ] && ok "a docker or an lsof that gives no answer: nothing is removed" || no "no answer" "$a $b $out"
python3 -I -c 'import ctypes, time
c = ctypes.CDLL(None); c.prctl(15, b"ar-closed-dmn", 0, 0, 0); c.prctl(4, 0, 0, 0, 0); time.sleep(60)' & pb=$!; helpers+=("$pb"); sleep 0.5
run "$(at 21)" --delete; kill "$pb"; wait "$pb" 2>/dev/null
grep -qF "SKIP $I/free-4f1c: pid $pb (ar-closed-dmn) may use it" <<<"$out" && [ -d "$I/free-4f1c" ] && ok "nor with a process that hides what it uses" || no "closed process" "$out"
AR_FAKE_DOCKER="$I/box-4f1c/data" run "$(at 21)" --delete
n=0; for e in "cwd:.*cwd" "fd:.*fd" "arg:.*cmdline via link" "env:.*environ" "link:.*cmdline via link"; do
  [ -d "$I/${e%%:*}-4f1c" ] && grep -q "SKIP .*/${e%%:*}-4f1c: in use: pid [0-9]* (.*${e#*:}" <<<"$out" && n=$((n+1)); done
[ "$n" = 5 ] && ok "a cwd, an open file, a path in an argument (relative, through a link) or in the environment: each keeps its entry" || no "in use" "$n $out"
[ -d "$I/box-4f1c" ] && grep -q "SKIP .*/box-4f1c: a container bind-mounts" <<<"$out" && ok "a container's bind mount keeps it" || no "container" "$out"
[ "$rc" = 0 ] && [ ! -e "$I/free-4f1c" ] && ok "POSITIVE CONTROL: the entry that nobody uses is removed" || no "free" "rc=$rc $out"

echo "== 11. the script as a whole"
LIB="$repo/bin/lib/scratch_checks.py"
[ "$(grep -c 'shutil\.rmtree(name, dir_fd=fd)' "$LIB")" = 1 ] && [ "$(cat "$P" "$LIB" | grep -c 'rmtree(')" = 1 ] && ! grep -qE 'import glob|glob\.[a-z]|os\.remove|os\.unlink|os\.rmdir' "$P" "$LIB" \
  && ok "one rmtree, of the entry's name under its pinned parent; no glob, no other removal" || no "removal calls" ""
[ ! -e "$NOTIFY_SINK" ] && [ ! -e "$WATCH_ALERT_SINK" ] && ok "no notification was sent" || no "notifications" ""

printf '\naside-retention: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
