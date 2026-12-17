#!/usr/bin/env bash
# tmp-scratch-mover.test.sh: bin/tmp-scratch-mover.py moves the scratch of dead Claude Code sessions to the archive,
# keeps everything a live process, session, note or container may still use, and never deletes or overwrites.
#
# Everything runs on a fake scratch root with its own transcripts, session records and archive, made and removed by
# bin/tests/lib/with-scratch.py; the real /tmp/claude-<uid> and ~/.claude are never named. The root and the archive are
# on two file systems, as in production: a cross-device mv copies, which is where a partial copy, nested modes and a
# write during the copy matter. The processes that hold a session are `timeout N sleep N` children of this test, ended
# by their recorded pid at the end.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${1:-}" != --scratch ]; then exec python3 -I "$repo/bin/tests/lib/with-scratch.py" tmp-scratch-mover -- bash "$0"; fi
W="$2"; A="$3"
M="$repo/bin/tmp-scratch-mover.py"; LIB="$repo/bin/lib/scratch_checks.py"
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
[ -n "$W" ] && [ -d "$W" ] || { echo "FATAL: no scratch directory"; exit 2; }
[ -n "$A" ] && [ -d "$A" ] || { echo "  FAIL no second file system (ORCH_TEST_OTHER_FS, /dev/shm, /var/tmp): the cross-device copy cannot be tested"; exit 1; }
command -v lsof >/dev/null || { echo "SKIP: lsof is not installed, and without it the mover moves nothing"; exit 0; }
# Only config/tmp-scratch.conf and the options below decide what a run acts on.
unset TEAM_DIR DEPLOY_DIR TMP_SCRATCH_ROOT TMP_ARCHIVE_DIR TMP_ASIDE_DIR TMP_MOVER_PROJECTS_DIR TMP_MOVER_SESSIONS_DIR \
  TMP_MOVER_NOTES TMP_MOVER_APPLY TMP_MOVER_MIN_AGE_H TMP_MOVER_MAX_ARCHIVE_PCT TSM_TEST_ROOT
export TMP_SCRATCH_CONF="$repo/config/tmp-scratch.conf"
# A docker of the test's own comes first on PATH: the host's containers decide nothing here.
FB="$W/fakebin"; mkdir -p "$FB"; export PATH="$FB:$PATH" TSM_FAKE_DOCKER=""
cat > "$FB/docker" <<'SH'
#!/bin/sh
# fake docker: TSM_FAKE_DOCKER=fail, or the source path of one bind mount
[ "$TSM_FAKE_DOCKER" = fail ] && exit 1
case "$1" in
  ps) echo fake-container-1 ;;
  inspect) printf '/var/lib/elsewhere\n%s\n' "$TSM_FAKE_DOCKER" ;;
esac
SH
chmod +x "$FB/docker"
helpers=()
stop_helpers() { local p; for p in ${helpers[@]+"${helpers[@]}"}; do kill "$p" 2>/dev/null; done; }
trap stop_helpers EXIT

R="$W/root"; P="$W/projects"; S="$W/sessions"; PJ="-home-user-projects-app"; N="$W/notes"
mkdir -p "$R/$PJ" "$P/$PJ" "$S" "$N"
# ctime cannot be set back, so a run on a test root takes one second as the age (--min-age-h below 1 is allowed only
# there): what was made before a `settle` is old, and new is what carries a time one hour ahead.
AGE=0.0003; settle() { sleep 1.5; }
[ "$(stat -c %d "$R")" != "$(stat -c %d "$A")" ] && ok "precondition: root and archive are on different file systems" \
  || no "precondition: two file systems" "root $(stat -c %d "$R") archive $(stat -c %d "$A")"
day="$(date -u +%Y-%m-%d)"
old() { touch -d '3 days ago' "$1"; }
new() { touch -d '+1 hour' "$1"; }
# load <python code>: run it with the mover loaded as m (functions only, main not called); more arguments in sys.argv[2:].
load() { local code="$1"; shift; python3 -I - "$M" "$@" <<PY
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("tsm", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
$code
PY
}
# The processes of this host that cannot be read (see section 10) are no part of what is tested elsewhere.
TMP_SCRATCH_UNREADABLE_OK="$(load 'names = [p["comm"] for p in m.checks.scan_processes(os.getuid(), os.getpid()) if p["missing"]]
print(",".join([m.conf.DEFAULTS["TMP_SCRATCH_UNREADABLE_OK"]] + names))')"; export TMP_SCRATCH_UNREADABLE_OK

DOMAIN="linux:$(cat /etc/machine-id 2>/dev/null):$(readlink /proc/self/ns/pid)"   # what Claude Code writes as pidDomain
# record <dir> <pid> <session> [pidDomain]: a session record as Claude Code writes it, from this pid namespace by default
record() { printf '{"pid":%s,"sessionId":"%s","pidDomain":"%s"}\n' "$2" "$3" "${4-$DOMAIN}" > "$1/$2.json"; }

# mk <session> [fresh]: a session dir with a file and a transcript (old unless "fresh").
mk() {
  mkdir -p -- "$R/$PJ/$1/scratchpad" && printf 'data %s\n' "$1" > "$R/$PJ/$1/scratchpad/f.txt"
  : > "$P/$PJ/$1.jsonl"; if [ "${2:-}" = fresh ]; then new "$P/$PJ/$1.jsonl"; else old "$P/$PJ/$1.jsonl"; fi
}
mk dead-1                                   # POSITIVE CONTROL: must move
mk live-cmd                                 # named in a live process cmdline
mk live-env                                 # named ONLY in a live process environ (a log or notification path)
mk live-cwd                                 # a live process has its cwd inside
mk live-fd                                  # a live process holds a file open inside, named nowhere else
mk live-rec                                 # a live pid's Claude Code session record names it
mk fresh-1 fresh                            # transcript younger than the age
mkdir -p "$R/$PJ/no-transcript"             # no transcript at all
mk "-dash name"                             # leading dash and a blank, dead: must move
mk mode000; mkdir -p "$R/$PJ/mode000/scratchpad/locked/inner"; echo x > "$R/$PJ/mode000/scratchpad/locked/inner/y"
chmod 000 "$R/$PJ/mode000/scratchpad/locked"
mk dest-exists; mkdir -p "$A/$day/$PJ/dest-exists"; echo keep > "$A/$day/$PJ/dest-exists/k"
mk dead-rec                                 # a session record exists but its pid is dead: must move
mkdir -p "$W/elsewhere/target"; echo t > "$W/elsewhere/target/t"; ln -s "$W/elsewhere/target" "$R/$PJ/a-link"
: > "$P/$PJ/a-link.jsonl"; old "$P/$PJ/a-link.jsonl"
mkdir -p "$R/role.tmpdir/x"                 # top-level dir with no projects/<name>: ignored
mk unreadable; mkdir -p "$R/$PJ/unreadable/scratchpad/sub"; echo s > "$R/$PJ/unreadable/scratchpad/secret"
chmod 000 "$R/$PJ/unreadable/scratchpad/secret"; chmod 000 "$R/$PJ/unreadable/scratchpad/sub"
mk prev-failed; printf '%s\t%s\t%s\t%s\n' "$PJ" prev-failed 2026-01-01 "mv rc 1" > "$A/.tmp-scratch-mover.failed"

# Live helpers (ended at exit; self-expiring if this test is killed).
( exec -a "holder-live-cmd" timeout 300 sleep 300 ) & p_cmd=$!; helpers+=("$p_cmd")
RUN_LOG="$R/$PJ/live-env/scratchpad/run.log" timeout 300 sleep 300 & p_env=$!; helpers+=("$p_env")
( cd "$R/$PJ/live-cwd/scratchpad" && exec timeout 300 sleep 300 ) & helpers+=("$!")
fdfile="$R/$PJ/live-fd/scratchpad/f.txt"
( exec 7<"$fdfile"; unset fdfile; cd /; exec timeout 300 sleep 300 ) & p_fd=$!; helpers+=("$p_fd")
timeout 300 sleep 300 & p_rec=$!; helpers+=("$p_rec")
record "$S" "$p_rec" live-rec; record "$S" 999999999 dead-rec
sleep 0.5
grep -qa live-env "/proc/$p_env/environ" && ! grep -qa live-env "/proc/$p_env/cmdline" \
  && ok "precondition: the environ helper names live-env in its environ only" || no "precondition environ" ""
! grep -qa live-fd "/proc/$p_fd/cmdline" "/proc/$p_fd/environ" && grep -q live-fd <<<"$(ls -l "/proc/$p_fd/fd")" \
  && ok "precondition: the fd helper names live-fd only through an open fd" || no "precondition fd" "$(ls -l "/proc/$p_fd/fd")"

# mover <root> <projects> <archive> <log> [option...]
mover() { local r="$1" p="$2" a="$3" l="$4"; shift 4
  TSM_TEST_ROOT=1 python3 -I "$M" --root "$r" --projects "$p" --sessions "$S" --archive "$a" --notes "$N" --log "$l" --min-age-h "$AGE" "$@"; }
run() { mover "$R" "$P" "$A" "$W/m.log" "$@"; }

echo "== 0. guards and settings"
python3 -I "$M" --root "$R" --projects "$P" --sessions "$S" --archive "$A" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "a --root other than the configured one is refused without TSM_TEST_ROOT=1 (rc 2)" || no "root guard" "rc=$rc"
run --archive "$R/$PJ/arch-in-root" >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && [ ! -e "$R/$PJ/arch-in-root" ] && ok "an archive inside the root is refused (rc 2)" || no "overlap guard" "rc=$rc"
if grep -nE '(^|[^a-z_])(rm|unlink|rmdir|rmtree|removedirs)\(|os\.remove|"rm"|shutil' "$M"; then no "the mover contains a delete call" ""
else ok "the mover has no rm/unlink/rmtree/os.remove/shutil call"; fi
[ "$(grep -c 'remove_entry(' "$M")" = 1 ] && grep -q 'checks\.remove_entry(dst, archive, ident)' "$M" && ok "what it can remove is its own copy in the archive, in one place" || no "remove_entry calls" "$(grep -n 'remove_entry(' "$M")"
d="$(load 'print(m.default_root(m.conf.load(m.REPO)))')"
[ "$d" = "/tmp/claude-$(id -u)" ] && ok "the default root is /tmp/claude-<uid> for the running uid" || no "default root" "$d"
# The settings runs act on a root of their own with one dead session (each run asks lsof once per session it would move).
R0="$W/root0"; P0="$W/projects0"; D0="$PJ/dead-0"
mkdir -p "$R0/$D0/scratchpad" "$P0/$PJ"; echo x > "$R0/$D0/scratchpad/f.txt"; : > "$P0/$D0.jsonl"; old "$P0/$D0.jsonl"
mkdir -p "$W/team0" "$A/home"
settle
out="$(TEAM_DIR="$W/team0" HOME="$A/home" TSM_TEST_ROOT=1 python3 -I "$M" --root "$R0" --projects "$P0" --sessions "$S" --min-age-h "$AGE" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q "archive=$A/home/.local/state/claude-orchestrator/tmp-archive/$day " <<<"$out" && grep -q "WOULD MOVE '$D0'" <<<"$out" \
  && ok "the default archive is in the home directory, not in the run dir, which reset.sh removes" || no "default archive" "rc=$rc $(head -1 <<<"$out")"
cat > "$W/site.conf" <<CONF
# a deployment's copy
TMP_SCRATCH_ROOT=$R0
TMP_ARCHIVE_DIR=$A/conf-archive
TMP_MOVER_PROJECTS_DIR=$P0
TMP_MOVER_SESSIONS_DIR=$S
TMP_MOVER_MIN_AGE_H=100
CONF
out="$(TMP_SCRATCH_CONF="$W/site.conf" python3 -I "$M" 2>&1)"; rc=$?
[ "$rc" = 0 ] && grep -q "start dry-run root=$R0 archive=$A/conf-archive/$day min-age=100h" <<<"$out" && grep -q "SKIP '$D0': transcript 72.0h old" <<<"$out" \
  && ok "root, archive, transcripts, session records and age come from the config file; its root needs no test flag" || no "config file" "rc=$rc $(head -2 <<<"$out")"
out="$(TMP_SCRATCH_CONF="$W/site.conf" TMP_MOVER_MIN_AGE_H=08 TMP_MOVER_MAX_ARCHIVE_PCT=49.5 load 'm.fs_used_pct_after = lambda path, extra: 50.0
m.newest_write_age_h = lambda *a, **k: 100.0
sys.exit(m.main([]))' 2>&1)"
grep -q "min-age=8h" <<<"$out" && grep -q "SKIP '$D0': the archive filesystem would reach 50.0% (limit 49.5%" <<<"$out" \
  && ok "an environment variable overrides the file (08 is 8)" || no "env over file" "$(head -2 <<<"$out")"
# refused <what> <message> [NAME=value...] -- [option...]: the run ends with rc 2, says why and starts nothing.
refused() { local what="$1" want="$2" e=(); shift 2; while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  out="$(env TMP_SCRATCH_CONF="$W/site.conf" ${e[@]+"${e[@]}"} python3 -I "$M" "$@" 2>&1)"; rc=$?
  if [ "$rc" = 2 ] && grep -qF -- "$want" <<<"$out" && ! grep -q ' start ' <<<"$out"; then ok "refused, rc 2: $what"; else no "refused: $what" "rc=$rc $out"; fi; }
for v in 0 24h 8761 -1 1e2; do refused "TMP_MOVER_MIN_AGE_H=$v" "TMP_MOVER_MIN_AGE_H=$v is not a whole number from 1 to 8760" TMP_MOVER_MIN_AGE_H="$v" --; done
refused "an unusable setting of the other script" 'ASIDE_RETENTION_DAYS=30 days is not a whole number' ASIDE_RETENTION_DAYS="30 days" --
refused "a relative path setting" 'TMP_ARCHIVE_DIR=rel/archive is not an absolute path' TMP_ARCHIVE_DIR=rel/archive --
refused "a config file that is missing" "$W/no-such.conf cannot be read" TMP_SCRATCH_CONF="$W/no-such.conf" --
for l in 'TMP_MOVER_MIN_AGE=100' 'TMP_MOVER_MIN_AGE_H = 100' 'export TMP_MOVER_MIN_AGE_H=100'; do
  printf '# a comment\n\n%s\n' "$l" > "$W/bad.conf"; refused "the line '$l'" "bad.conf line 3 is not a setting: $l" TMP_SCRATCH_CONF="$W/bad.conf" --
done
refused "--min-age-h nan (every age compares as old enough)" '--min-age-h below 1 refused' -- --min-age-h nan
refused "--max-archive-pct nan (no limit)" 'is not a percentage' -- --max-archive-pct nan
mkdir -p "$W/clone/local" "$W/clone/site" "$W/clone/config"
d="$(load 'c, r = m.conf, sys.argv[2]
open(r + "/config/tmp-scratch.conf", "w").write("TMP_MOVER_MIN_AGE_H=3\n")
out = [c.load(r, {})["TMP_MOVER_MIN_AGE_H"]]
open(r + "/local/tmp-scratch.conf", "w").write("TMP_MOVER_MIN_AGE_H=4\n")
out.append(c.load(r, {})["TMP_MOVER_MIN_AGE_H"])
open(r + "/site/tmp-scratch.conf", "w").write("TMP_MOVER_MIN_AGE_H=5\nTMP_MOVER_NOTES=~/a:/b\n")
s = c.load(r, {"DEPLOY_DIR": "site"})
out += [s["TMP_MOVER_MIN_AGE_H"], s["TMP_MOVER_NOTES"] == os.path.expanduser("~") + "/a:/b"]
print(*out)' "$W/clone")"
[ "$d" = "3 4 5 True" ] && ok "the config file: config/, else local/ when readable, else \$DEPLOY_DIR/; ~/ is the home directory in each notes entry" || no "config lookup" "$d"
refused "root and archive on one file system" 'are on one file system, so a move frees nothing' TMP_ARCHIVE_DIR="$W/same/archive" --
[ ! -e "$W/same" ] && ok "... before the archive is made" || no "archive made" "$(ls "$W/same")"
refused "the archive in /" 'overlap' TMP_ARCHIVE_DIR=/ --
refused "the home directory as the archive" 'is or holds the home directory' TMP_ARCHIVE_DIR="$A/home" HOME="$A/home" --
refused "an archive that holds the run dir" 'is or holds the run dir' TMP_ARCHIVE_DIR="$A/runs" TEAM_DIR="$A/runs/team" --
d="$(load 'st = os.stat; same = {"/a": 1, "/b": 2, "/c": 3}   # two btrfs subvolumes: two device numbers, one file system
m.checks.os.stat = lambda p: type("S", (), {"st_dev": same[p]})
m.checks.mount_id = lambda p: same[p]
m.checks.mount_table = lambda: {1: (b"0:30", b"/@", b"/a", b""), 2: (b"0:30", b"/@home", b"/b", b""), 3: (b"0:31", b"/", b"/c", b"")}
print(m.checks.same_fs("/a", "/b"), m.checks.same_fs("/a", "/c"))')"
[ "$d" = "True False" ] && ok "one file system under two device numbers is recognised" || no "same_fs" "$d"
[ -z "$(ls -A "$A/conf-archive" 2>/dev/null | grep -v '^tmp-scratch-mover\.log$')" ] && [ -d "$R0/$D0" ] \
  && ok "none of these runs moved anything" || no "a settings run moved something" "$(ls -A "$A/conf-archive")"

echo "== 1. the archive file system limit, and an interrupted move"
IN=c0ffee00-intr-4000-8000-0000000000aa
mkdir -p "$R/$PJ/.tsm-moving.$IN/scratchpad"; echo i > "$R/$PJ/.tsm-moving.$IN/scratchpad/f.txt"
: > "$P/$PJ/$IN.jsonl"; old "$P/$PJ/$IN.jsonl"
settle
out="$(run --apply --max-archive-pct 0)"
[ -d "$R/$PJ/dead-1" ] && grep -q "SKIP '$PJ/dead-1': the archive filesystem would reach" <<<"$out" && grep -q "end apply: moved 0 " <<<"$out" \
  && ok "a move that would take the archive file system past --max-archive-pct is skipped (moved 0)" || no "space limit" "$(grep dead-1 <<<"$out")"
[ -d "$R/$PJ/$IN" ] && [ ! -e "$R/$PJ/.tsm-moving.$IN" ] && grep -q "RECOVERED $PJ/'$IN'" <<<"$out" \
  && ok "an interrupted move (.tsm-moving.<session>) is put back under its own name" || no "recover" "$(grep intr <<<"$out")"
grep -q "^$PJ	$IN	$day	interrupted" "$A/.tmp-scratch-mover.failed" && ok "it is recorded in the failed list" || no "recover record" "$(cat "$A/.tmp-scratch-mover.failed")"

echo "== 2. dry run, then apply"
# The put-back above set the ctime of the recovered session. Settle, so that below it is skipped for the failed
# list and not for its age.
settle
out="$(run)"; rc=$?
[ "$rc" = 0 ] && [ -d "$R/$PJ/dead-1" ] && [ ! -e "$A/$day/$PJ/dead-1" ] && grep -q "WOULD MOVE '$PJ/dead-1'" <<<"$out" \
  && ok "dry run: says WOULD MOVE dead-1 and moves nothing" || no "dry run" "rc=$rc $out"
out="$(run --apply)"; rc=$?
[ "$rc" = 0 ] && ok "apply exits 0" || no "apply rc" "$rc $out"
moved() { [ ! -e "$R/$PJ/$1" ] && [ -f "$A/$day/$PJ/$1/scratchpad/f.txt" ]; }
kept()  { [ -f "$R/$PJ/$1/scratchpad/f.txt" ] && [ ! -e "$A/$day/$PJ/$1" ]; }
moved dead-1 && grep -q 'data dead-1' "$A/$day/$PJ/dead-1/scratchpad/f.txt" && ok "POSITIVE CONTROL: dead-1 moved with its content" || no "dead-1 not moved" "$(grep dead-1 <<<"$out")"
grep -q "^tmp-scratch-mover: moved ....-..-..T..:..:..Z from $R/$PJ/dead-1\$" "$A/$day/$PJ/dead-1/.tmp-scratch-mover" && [ "$(load 'print(m.checks.is_marked(sys.argv[2]), m.checks.is_marked(sys.argv[3]))' "$A/$day/$PJ/dead-1" "$A/$day/$PJ/dest-exists")" = "True False" ] \
  && ok "what it archived holds a file that says so, for the retention; what was there before does not" || no "mark" "$(ls -A "$A/$day/$PJ/dead-1")"
for s in live-cmd live-env live-cwd live-fd live-rec; do
  kept "$s" && grep -q "SKIP '$PJ/$s'" <<<"$out" && ok "$s skipped and left in place" || no "$s" "$(grep "$s" <<<"$out")"
done
grep -q "SKIP '$PJ/live-cmd': referenced by pid $p_cmd" <<<"$out" && ok "the skip names the referencing pid" || no "pid in skip" "$(grep live-cmd <<<"$out")"
grep -q "SKIP '$PJ/live-env': referenced by pid $p_env (timeout, environ)" <<<"$out" && ok "a path held only in an environment variable is seen" || no "environ" "$(grep live-env <<<"$out")"
grep -q "SKIP '$PJ/live-rec': live Claude session pid $p_rec" <<<"$out" && ok "a live Claude Code session record blocks the move" || no "record" "$(grep live-rec <<<"$out")"
kept fresh-1 && grep -q "SKIP '$PJ/fresh-1': transcript -1.0h old" <<<"$out" && ok "a fresh transcript is skipped" || no "fresh" "$(grep fresh-1 <<<"$out")"
[ -d "$R/$PJ/no-transcript" ] && grep -q "SKIP '$PJ/no-transcript': no transcript" <<<"$out" && ok "no transcript: skipped" || no "no transcript" ""
moved "-dash name" && ok "a name with a leading dash and a blank moves intact" || no "dash name" "$(grep dash <<<"$out")"
moved mode000 && [ -f "$A/$day/$PJ/mode000/scratchpad/locked/inner/y" ] && [ -r "$A/$day/$PJ/mode000/scratchpad/locked" ] \
  && grep -q "MOVED '$PJ/mode000'.*modes-opened=1" <<<"$out" && ok "a mode-000 dir is opened u+rwx and moved whole" || no "mode000" "$(grep mode000 <<<"$out")"
[ -f "$R/$PJ/dest-exists/scratchpad/f.txt" ] && grep -q keep "$A/$day/$PJ/dest-exists/k" && [ ! -e "$A/$day/$PJ/dest-exists/scratchpad" ] \
  && ok "an existing destination is never overwritten or merged into" || no "dest-exists" ""
moved dead-rec && ok "a session record whose pid is dead does not block" || no "dead-rec" "$(grep dead-rec <<<"$out")"
[ -L "$R/$PJ/a-link" ] && [ -f "$W/elsewhere/target/t" ] && [ ! -e "$A/$day/$PJ/a-link" ] && ok "a symlinked session is ignored, its target untouched" || no "symlink" ""
[ -d "$R/role.tmpdir/x" ] && grep -q "ignored 1 top-level dir" <<<"$out" && ok "a top-level dir that is no Claude Code project is ignored" || no "non-project" "$(grep ignored <<<"$out")"
grep -q "end apply: moved 4 " <<<"$out" && ok "summary: moved 4 (dead-1, dash name, mode000, dead-rec)" || no "summary" "$(tail -1 <<<"$out")"
kept unreadable && grep -q "SKIP '$PJ/unreadable': cannot be copied whole: .*/secret (unreadable)" <<<"$out" \
  && [ "$(stat -c %a "$R/$PJ/unreadable/scratchpad/sub")" = 0 ] && [ ! -e "$A/$day/$PJ/unreadable" ] \
  && ok "an unreadable file: skipped before any copy, nothing in the archive, the opened dir's mode put back (000)" \
  || no "unreadable" "$(grep unreadable <<<"$out") mode=$(stat -c %a "$R/$PJ/unreadable/scratchpad/sub")"
kept prev-failed && grep -q "SKIP '$PJ/prev-failed': an earlier move failed (2026-01-01" <<<"$out" && ok "a session in the failed list is not retried" || no "failed list" "$(grep prev-failed <<<"$out")"
[ -d "$R/$PJ/$IN" ] && grep -q "SKIP '$PJ/$IN': an earlier move failed" <<<"$out" && ok "the recovered session is not retried either" || no "recover no-retry" "$(grep intr <<<"$out")"
! compgen -G "$R/$PJ/.tsm-moving.*" >/dev/null && ok "no quarantine name is left in the root" || no "quarantine left" "$(ls -a "$R/$PJ")"
[ "$(grep -c . "$W/m.log")" -ge "$(grep -c . <<<"$out")" ] && ok "every line is also in the log file" || no "log file" ""

echo "== 3. refusals for a whole run"
mk dead-2; echo '{not json' > "$S/$p_rec.json"
out="$(run --apply)"
kept dead-2 && grep -q "REFUSED, unreadable session record $S/$p_rec.json" <<<"$out" && ok "an unreadable session record stops the run" || no "unreadable record" "$out"
record "$S" "$p_rec" live-rec
( exec 9>>"$R/.tmp-scratch-mover.lock"; flock -n 9 && run --apply > "$W/second.out" 2>&1 )
grep -q "another run holds the lock" "$W/second.out" && kept dead-2 && ok "a second run on the same root does nothing" || no "lock" "$(cat "$W/second.out")"
( exec 9>>"$R/.tmp-scratch-mover.lock"; flock -n 9 && run --apply --archive "$A/other-archive" > "$W/third.out" 2>&1 )
grep -q "another run holds the lock" "$W/third.out" && kept dead-2 && ok "... even when it names another archive (the lock is under the root)" || no "lock other archive" "$(cat "$W/third.out")"

echo "== 4. a writer creating files while the session is being moved loses none"
R2="$W/root2"; P2="$W/projects2"; RS=f00dfeed-0000-4000-8000-00000000race
mkdir -p "$R2/$PJ/$RS/scratchpad" "$P2/$PJ"; : > "$P2/$PJ/$RS.jsonl"; old "$P2/$PJ/$RS.jsonl"
head -c 40000000 /dev/zero > "$R2/$PJ/$RS/scratchpad/big"
printf '%s' "$R2/$PJ/$RS/scratchpad" > "$W/pf"; : > "$W/created"
# The writer reads the path from a file, so that nothing in /proc names the session; it stops when it is told to.
( cd / || exit; d="$(cat "$W/pf")"; i=0; end=$((SECONDS+120))
  while [ "$SECONDS" -lt "$end" ] && [ ! -e "$W/race-done" ]; do i=$((i+1)); { echo x > "$d/w$i"; } 2>/dev/null && echo "$i" >> "$W/created"; sleep 0.02; done ) &
wp=$!
sleep 0.3
# The write-time check would see this writer, so it is off here: what is tested is the rename before the copy.
out2="$(TSM_TEST_ROOT=1 load 'm.newest_write_age_h = lambda *a, **k: 100.0
sys.exit(m.main(sys.argv[2:]))' --root "$R2" --projects "$P2" --sessions "$S" --archive "$A" --notes "$N" --log "$W/m2.log" --apply)"
: > "$W/race-done"; wait "$wp"
lost=0; nc=0
while read -r i; do nc=$((nc+1)); [ -e "$R2/$PJ/$RS/scratchpad/w$i" ] || [ -e "$A/$day/$PJ/$RS/scratchpad/w$i" ] || lost=$((lost+1)); done < "$W/created"
grep -q "MOVED '$PJ/$RS'" <<<"$out2" && ok "the session really moved while the writer ran" || no "race not exercised" "$out2"
[ "$nc" -gt 0 ] && [ "$lost" = 0 ] && ok "every file the writer created ($nc) is in the source or the archive" || no "race" "lost=$lost of $nc"

echo "== 5. no rename ever replaces a directory that appeared again"
BK=c0ffee00-back-4000-8000-0000000000bb
mkdir -p "$R/$PJ/.tsm-moving.$BK/scratchpad" "$R/$PJ/$BK"; : > "$P/$PJ/$BK.jsonl"; old "$P/$PJ/$BK.jsonl"
ino0="$(stat -c %i "$R/$PJ/$BK")"; settle
out="$(run --apply)"; rc=$?
[ "$(stat -c %i "$R/$PJ/$BK" 2>/dev/null)" = "$ino0" ] && [ -d "$R/$PJ/.tsm-moving.$BK/scratchpad" ] \
  && grep -q "FAIL $PJ/'.tsm-moving.$BK': .*cannot be put back" <<<"$out" && [ "$rc" = 3 ] \
  && ok "a re-created dir is left as it is (same inode); the stranded quarantine is a FAIL and rc 3" \
  || no "put-back no-replace" "rc=$rc $(grep back-4000 <<<"$out")"
moved dead-2 && ok "control: the other dead session moved in that run" || no "dead-2" "$(grep dead-2 <<<"$out")"
rn="$(load 'os.makedirs(sys.argv[2] + "/x"); os.makedirs(sys.argv[3])
try:
    m.rename_noreplace(sys.argv[2], sys.argv[3]); print("REPLACED")
except OSError as e:
    print("refused", e.errno, os.path.isdir(sys.argv[2] + "/x"), os.listdir(sys.argv[3]))' "$W/rn-src" "$W/rn-dst")"
[ "$rn" = "refused 17 True []" ] && ok "rename_noreplace refuses an existing empty dir (EEXIST), both sides intact" || no "rename_noreplace" "$rn"

echo "== 6. a session a live process reaches only through a symlink counts as referenced"
R3="$W/root3"; P3="$W/projects3"; L3="$W/links3"
sA=c0ffee00-lnka-4000-8000-0000000000c1; sE=c0ffee00-lnke-4000-8000-0000000000c2
sR=c0ffee00-lnkr-4000-8000-0000000000c3; sC=c0ffee00-lnkc-4000-8000-0000000000c4
sB=c0ffee00-lnkb-4000-8000-0000000000c5; sS=c0ffee00-lnks-4000-8000-0000000000c6; sV=c0ffee00-lnkv-4000-8000-0000000000c7
mkdir -p "$P3/$PJ" "$L3"
for s in "$sA" "$sE" "$sR" "$sC" "$sB" "$sS" "$sV"; do
  mkdir -p "$R3/$PJ/$s/scratchpad"; echo "data $s" > "$R3/$PJ/$s/scratchpad/f.txt"; : > "$P3/$PJ/$s.jsonl"; old "$P3/$PJ/$s.jsonl"
done
ln -s "$R3/$PJ/$sA/scratchpad" "$L3/abs"; ln -s "$R3/$PJ/$sE/scratchpad" "$L3/env"; ln -s "$R3/$PJ/$sR" "$L3/rel"
ln -s "$R3/$PJ/$sB/scratchpad" "$L3/bare"; ln -s "$R3/$PJ/$sS/scratchpad" "$L3/sp ace"; ln -s "$R3/$PJ/$sV/scratchpad" "$L3/env space"
lh=()
( cd / && exec timeout 300 bash -c 'sleep 300; :' tsm-holder "$L3/abs/out.log" ) & lh+=("$!")
( cd / && TSM_HOLDER_OUT="$L3/env/n.sink" exec timeout 300 sleep 300 ) & lh+=("$!")
( cd "$L3" && exec timeout 300 bash -c 'sleep 300; :' tsm-holder rel/scratchpad/out.log ) & lh+=("$!")
( cd "$L3" && exec timeout 300 bash -c 'sleep 300; :' tsm-holder bare ) & lh+=("$!")
( cd / && exec timeout 300 bash -c 'sleep 300; :' tsm-holder "$L3/sp ace/out.log" ) & lh+=("$!")
( cd / && TSM_HOLDER_OUT="$L3/env space/n.sink" exec timeout 300 sleep 300 ) & lh+=("$!")
helpers+=("${lh[@]}")
settle
lit=0; for pp in "${lh[@]}"; do
  for pc in $(pgrep -P "$pp") "$pp"; do grep -qaE 'c0ffee00-lnk' "/proc/$pc/cmdline" "/proc/$pc/environ" 2>/dev/null && lit=1
    grep -q 'c0ffee00-lnk' <<<"$(ls -l "/proc/$pc/fd" "/proc/$pc/cwd" 2>/dev/null)" && lit=1; done; done
[ "$lit" = 0 ] && ok "precondition: no helper names a link session literally, by cwd or by an open fd" || no "precondition links" ""
out="$(mover "$R3" "$P3" "$A" "$W/m3.log" --apply)"; rc=$?
for s in "$sA:argv, absolute" "$sE:environ" "$sR:argv, relative to the cwd" "$sB:a bare argv name, no slash" \
         "$sS:argv, a name with a blank" "$sV:environ, a name with a blank"; do
  id="${s%%:*}"; how="${s#*:}"
  [ -f "$R3/$PJ/$id/scratchpad/f.txt" ] && [ ! -e "$A/$day/$PJ/$id" ] && grep -q "SKIP '$PJ/$id': referenced by pid .* via link)" <<<"$out" \
    && ok "a session named only through a symlink ($how) is skipped" || no "link $how" "$(grep "$id" <<<"$out")"
done
[ ! -e "$R3/$PJ/$sC" ] && [ -f "$A/$day/$PJ/$sC/scratchpad/f.txt" ] && [ "$rc" = 0 ] \
  && ok "POSITIVE CONTROL: the unreferenced session beside them moves (rc 0)" || no "link control" "rc=$rc $(grep "$sC" <<<"$out")"
cap="$(load 'blob = b"\0".join(b"/x%d/y" % i for i in range(m.checks._MAX_RESOLVE + 5))
print(m.checks.resolved_paths(blob, b"/", "cmdline")[1], m.checks.resolved_paths(b"/a/b\0/c/d", b"/", "cmdline")[1])')"
[ "$cap" = "True False" ] && grep -q 'links past {_MAX_RESOLVE}' "$LIB" \
  && ok "the cap on resolved candidates is reported, and the start line names the process" || no "cap" "$cap"

echo "== 7. names that are not UTF-8, and one entry that raises, never end the run"
R4="$W/root4"; P4="$W/projects4"; A4="$A/archive4"; mkdir -p "$P4/$PJ" "$A4"
bA=$'aaaa0000-b\xff\xfe-4000-8000-0000000000d1'      # the session name itself is not UTF-8: must move
sU=aaaa0001-unrd-4000-8000-0000000000d2             # holds an unreadable file with a non-UTF-8 name: a skip naming it
bF=$'aaaa0002-f\xfa\xfb-4000-8000-0000000000d3'      # a non-UTF-8 name in the failed list: a skip, not retried
for s in "$bA" "$sU" "$bF" zzzz0001-late-4000-8000-0000000000d4 zzzz0002-late-4000-8000-0000000000d5; do
  mkdir -p "$R4/$PJ/$s/scratchpad"; echo "data" > "$R4/$PJ/$s/scratchpad/f.txt"; : > "$P4/$PJ/$s.jsonl"; old "$P4/$PJ/$s.jsonl"
done
echo x > "$R4/$PJ/$sU/scratchpad/"$'bad\xff\xfename'; chmod 000 "$R4/$PJ/$sU/scratchpad/"$'bad\xff\xfename'
printf '%s\t%s\t%s\t%s\n' "$PJ" "$bF" 2026-01-01 "mv rc 1" > "$A4/.tmp-scratch-mover.failed"
settle; out="$(mover "$R4" "$P4" "$A4" "$W/m4.log" --apply 2>"$W/m4.err")"; rc=$?
[ "$rc" = 0 ] && ! grep -q Traceback "$W/m4.err" && grep -q "end apply: moved 3 " <<<"$out" \
  && ok "non-UTF-8 names: rc 0, no traceback, end line reached (moved 3)" || no "utf8 run" "rc=$rc $(head -c 600 "$W/m4.err") $(tail -2 <<<"$out")"
[ ! -e "$R4/$PJ/$bA" ] && [ -f "$A4/$day/$PJ/$bA/scratchpad/f.txt" ] && grep -q 'MOVED .*aaaa0000-b\\udcff\\udcfe' <<<"$out" \
  && ok "a session whose own name is not UTF-8 moves, its bytes shown escaped" || no "utf8 session name" "$(grep aaaa0000 <<<"$out")"
grep -q "SKIP '$PJ/$sU': cannot be copied whole: .*bad\\\\udcff\\\\udcfename (unreadable)" <<<"$out" && [ -f "$R4/$PJ/$sU/scratchpad/f.txt" ] \
  && ok "an unreadable file with a non-UTF-8 name: the skip line names it escaped" || no "utf8 skip line" "$(grep unrd <<<"$out")"
[ -d "$R4/$PJ/$bF" ] && grep -q "SKIP .*aaaa0002-f\\\\udcfa\\\\udcfb.*an earlier move failed" <<<"$out" \
  && ok "a non-UTF-8 name in the failed list matches its session" || no "utf8 failed list" "$(grep aaaa0002 <<<"$out")"
for z in zzzz0001-late-4000-8000-0000000000d4 zzzz0002-late-4000-8000-0000000000d5; do
  [ ! -e "$R4/$PJ/$z" ] && [ -f "$A4/$day/$PJ/$z/scratchpad/f.txt" ] && ok "a session after the odd names still moves ($z)" || no "late $z" "$(grep "$z" <<<"$out")"
done
grep -q 'aaaa0000-b\\udcff' "$W/m4.log" && ok "the log file has the escaped line too" || no "utf8 log file" ""

# inject <root> <projects> <archive> <code> [option...]: the real main() with one function of the mover replaced by <code>.
inject() { local r="$1" p="$2" a="$3" code="$4"; shift 4; TSM_TEST_ROOT=1 load "$code
sys.exit(m.main(sys.argv[2:]))" --root "$r" --projects "$p" --sessions "$S" --archive "$a" --notes "$N" --log "$W/inject.log" --min-age-h "$AGE" "$@"; }
R5="$W/root5"; P5="$W/projects5"; A5="$A/archive5"; mkdir -p "$P5/$PJ" "$A5"
b1=bbbb0001-boom-4000-8000-0000000000e1; b2=bbbb0002-next-4000-8000-0000000000e2
for s in "$b1" "$b2"; do mkdir -p "$R5/$PJ/$s/scratchpad"; echo data > "$R5/$PJ/$s/scratchpad/f.txt"; : > "$P5/$PJ/$s.jsonl"; old "$P5/$PJ/$s.jsonl"; done; settle
out="$(inject "$R5" "$P5" "$A5" 'real = m.transcript_age_h
def boom(projects, project, session):
    if "boom" in session:
        raise RuntimeError("injected")
    return real(projects, project, session)
m.transcript_age_h = boom' --apply)"; rc=$?
[ "$rc" = 3 ] && grep -q "FAIL '$PJ/$b1': RuntimeError: injected; the run goes on" <<<"$out" \
  && [ -d "$R5/$PJ/$b1" ] && [ -f "$A5/$day/$PJ/$b2/scratchpad/f.txt" ] \
  && ok "a session whose check raises is a FAIL (rc 3), left in place, and the next one still moves" || no "containment" "rc=$rc $out"
out="$(inject "$R5" "$P5" "$A5" 'real = m.not_copyable
def gone(top, uid):   # the archive disappears after the checks, as when the run dir it is in is removed
    os.rename(sys.argv[sys.argv.index("--archive") + 1], sys.argv[sys.argv.index("--archive") + 1] + ".away")
    return real(top, uid)
m.not_copyable = gone' --apply)"; rc=$?
[ "$rc" = 3 ] && grep -q "FAIL '$PJ/$b1': the archive '$A5' is gone; nothing moved" <<<"$out" && [ -f "$R5/$PJ/$b1/scratchpad/f.txt" ] && [ ! -e "$A5" ] \
  && ok "an archive that disappears during the run is not created again: FAIL, the session stays" || no "archive gone" "rc=$rc $out"

echo "== 8. a dry run writes nothing under the root; empty sessions; trees past PATH_MAX"
R6="$W/root6"; P6="$W/projects6"; A6="$A/archive6"; mkdir -p "$P6/$PJ" "$A6"
e0=cccc0001-empt-4000-8000-0000000000f1; z0=cccc0002-zero-4000-8000-0000000000f2
dp=cccc0003-deep-4000-8000-0000000000f3; lt=cccc0004-late-4000-8000-0000000000f4
for s in "$e0" "$z0" "$dp" "$lt"; do mkdir -p "$R6/$PJ/$s/scratchpad"; : > "$P6/$PJ/$s.jsonl"; old "$P6/$PJ/$s.jsonl"; done
mkdir -p "$R6/$PJ/$e0/scratchpad/sub/subsub"         # directories only
: > "$R6/$PJ/$z0/scratchpad/empty-file"              # one zero-byte file: content, moves
echo late > "$R6/$PJ/$lt/scratchpad/f.txt"
long=$(printf 'd%.0s' $(seq 120))
( cd "$R6/$PJ/$dp/scratchpad" || exit 1; for i in $(seq 40); do mkdir "$long" && cd "$long" || exit 1; done; echo deep > f ) \
  && ok "precondition: a tree deeper than PATH_MAX was built (40 x 120 characters)" || no "precondition deep" ""
run6() { mover "$R6" "$P6" "$A6" "$W/m6.log" "$@" 2>"$W/m6.err"; }
settle
out="$(run6)"; rc=$?
[ "$rc" = 0 ] && [ "$(ls -A "$R6")" = "$PJ" ] && ok "a dry run creates no lock file (nothing at all) under the root" || no "dry-run lock" "rc=$rc $(ls -A "$R6")"
out="$(run6 --apply)"; rc=$?
[ -e "$R6/.tmp-scratch-mover.lock" ] && ok "control: --apply does take the lock under the root" || no "apply lock" ""
[ -d "$R6/$PJ/$e0/scratchpad/sub/subsub" ] && [ ! -e "$A6/$day/$PJ/$e0" ] && grep -q "SKIP '$PJ/$e0': empty (directories only), nothing to move" <<<"$out" \
  && ok "a session holding only directories is not moved" || no "empty session" "$(grep "$e0" <<<"$out")"
[ ! -e "$R6/$PJ/$z0" ] && [ -f "$A6/$day/$PJ/$z0/scratchpad/empty-file" ] \
  && ok "control: a session with one zero-byte file is content and moves" || no "zero-byte control" "$(grep "$z0" <<<"$out")"
[ -d "$R6/$PJ/$dp/scratchpad" ] && [ ! -e "$A6/$day/$PJ/$dp" ] && grep -q "SKIP '$PJ/$dp': write times cannot be read under it" <<<"$out" \
  && ok "a tree deeper than PATH_MAX is a skip, left in place" || no "deep tree" "$(grep "$dp" <<<"$out" | cut -c1-160)"
[ "$rc" = 0 ] && ! grep -q Traceback "$W/m6.err" && [ -f "$A6/$day/$PJ/$lt/scratchpad/f.txt" ] \
  && ok "... rc 0, no traceback, and the session after it still moves" || no "deep rc" "rc=$rc $(head -c 300 "$W/m6.err")"
nc_err="$(load 'real_walk = os.walk
def walk(top, onerror=None, **kw):   # a listing error os.walk would otherwise swallow
    if onerror:
        e = OSError(36, "File name too long"); e.filename = top + "/x"; onerror(e)
    return real_walk(top, onerror=onerror, **kw)
m.os.walk = walk
print(m.not_copyable(sys.argv[2], os.getuid()) or "None")' "$R6/$PJ/$e0")"
grep -q "cannot be listed: File name too long" <<<"$nc_err" && ok "a directory os.walk could not list is reported by the copy check" || no "walk onerror" "$nc_err"

echo "== 9. the per-session scratchpads <root>/s/<id>/"
# <id> = scratch_id(session id). ctime cannot be set back, so this section runs with --min-age-h 0.00834 (30 s, allowed
# only with a test root): everything made before the 32 s pause is "old", everything after it "new". Session records,
# notes and a fake docker of its own. Only the dead one and the one named in an old entry may move.
R7="$W/root7"; P7="$W/projects7"; S7="$W/sessions7"; mkdir -p "$R7/s" "$P7/$PJ" "$S7"
MA=0.00834
sidof() { load 'print(m.scratch_id(sys.argv[2]))' "$1"; }
# The rule was checked against directories Claude Code made; the ids here are invented and pin the formula.
[ "$(sidof 00000000-0000-4000-8000-000000000001)" = 646178507792 ] && [ "$(sidof 00000000-0000-4000-8000-000000000081)" = 000838037303 ] \
  && ok "scratch_id: first 16 hex digits of sha256(session id), modulo 10**12, zero-padded to 12 digits" \
  || no "scratch_id" "$(sidof 00000000-0000-4000-8000-000000000001) $(sidof 00000000-0000-4000-8000-000000000081)"
ancient() { find "$1" -depth -exec touch -h -d '3 days ago' {} +; }
# mks <session> [fresh]: s/<id>/scratchpad/f.txt (mtime 3 days back) plus the owner's transcript; prints <id>.
mks() {
  local id; id="$(sidof "$1")"
  mkdir -p "$R7/s/$id/scratchpad" && printf 'data %s\n' "$1" > "$R7/s/$id/scratchpad/f.txt"; ancient "$R7/s/$id"
  : > "$P7/$PJ/$1.jsonl"; [ "${2:-}" = fresh ] || old "$P7/$PJ/$1.jsonl"
  printf '%s' "$id"
}
sD=dddd0001-sdea-4000-8000-0000000000d1;   iD="$(mks "$sD")"          # POSITIVE CONTROL: dead, must move
sL=dddd0002-sliv-4000-8000-0000000000d2;   iL="$(mks "$sL")"          # live session record, idle (old everything)
sC=dddd0003-scwd-4000-8000-0000000000d3;   iC="$(mks "$sC")"          # a process has its cwd inside s/<id>
sE=dddd0004-senv-4000-8000-0000000000d4;   iE="$(mks "$sE")"          # a process names only the SESSION id (environ)
sM=dddd0007-smnt-4000-8000-0000000000d7;   iM="$(mks "$sM")"          # a container bind-mounts a file from it
sN=dddd0008-snam-4000-8000-0000000000d8;   iN="$(mks "$sN")"          # the live session's transcript names it now
sO=dddd0009-sold-4000-8000-0000000000d9;   iO="$(mks "$sO")"          # ... named only in an old entry: must move
# The forms a mention takes in a transcript; each names one more dead scratchpad.
forms=(); for n in 1 2 3 4 5; do forms+=("$(mks "dddd00f$n-form-4000-8000-00000000000$n")"); done
sH=dddd000c-shnd-4000-8000-0000000000dc;   iH="$(mks "$sH")"          # named in an (old) note
NT7="$W/notes7"; mkdir -p "$NT7"
printf '# unit note\nState: paused; log in /tmp/claude-x/s/%s/scratchpad/run.log\n' "$iH" > "$NT7/unit-x.md"
printf 'not a note: s/%s\n' "$iD" > "$NT7/unit-y.txt"; old "$NT7/unit-x.md"; old "$NT7/unit-y.txt"
iU=000000000042; mkdir -p "$R7/s/$iU/scratchpad"; echo u > "$R7/s/$iU/scratchpad/f.txt"; ancient "$R7/s/$iU"   # no owner
# The live session sL works in iN's scratchpad now (continued after /clear), and quoted iO's path three days ago.
old_ts="$(date -u -d '3 days ago' +%Y-%m-%dT%H:%M:%S.000Z)"
printf '{"type":"user","timestamp":"%s","text":"cat %s/s/%s/scratchpad/f.txt"}\n' "$old_ts" "$R7" "$iO" >> "$P7/$PJ/$sL.jsonl"
old "$P7/$PJ/$sL.jsonl"
timeout 600 sleep 600 & p7_rec=$!; helpers+=("$p7_rec"); record "$S7" "$p7_rec" "$sL"
( cd "$R7/s/$iC/scratchpad" && exec timeout 600 sleep 600 ) & helpers+=("$!")
TSM_SESSION="$sE" timeout 600 sleep 600 & p7_env=$!; helpers+=("$p7_env")
sleep 32
# Recent entries: stamped an hour ahead, so that they stay recent however long the runs below take.
now_ts="$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%S.000Z)"
{ printf '{"type":"user","timestamp":"%s","text":"ls %s/s/%s/scratchpad/"}\n' "$now_ts" "$R7" "$iN"
  printf '{"type":"assistant","timestamp":"%s","cmd":"ls %s/s/%s"}\n' "$now_ts" "$R7" "${forms[0]}"
  printf '{"type":"assistant","timestamp":"%s","cmd":"cd %s/s/%s && ls"}\n' "$now_ts" "$R7" "${forms[1]}"
  printf '{"type":"assistant","timestamp":"%s","out":"%s/s/%s\\nnext"}\n' "$now_ts" "$R7" "${forms[2]}"
  printf '{"type":"assistant","timestamp":"%s","cmd":"cd %s/s/%s; ls"}\n' "$now_ts" "$R7" "${forms[3]}"
  printf '{"type":"user","timestamp":"%s","text":"see s/%s for the log"}\n' "$now_ts" "${forms[4]}"; } >> "$P7/$PJ/$sL.jsonl"
old "$P7/$PJ/$sL.jsonl"
grep -qa "$sE" "/proc/$p7_env/environ" && ! grep -qa "$iE" "/proc/$p7_env/environ" "/proc/$p7_env/cmdline" \
  && ok "precondition: the environ helper names the session id only, never the scratch id" || no "precondition s env" ""
run7() { TSM_TEST_ROOT=1 python3 -I "$M" --root "$R7" --projects "$P7" --sessions "$S7" --archive "$A" \
  --log "$W/m7.log" --min-age-h "$MA" "$@"; }
out="$(TSM_FAKE_DOCKER=fail run7 --notes "$NT7")"; rc=$?
[ "$rc" = 0 ] && grep -q "SKIP 's/$iD': docker mounts cannot be read" <<<"$out" && ! grep -q "WOULD MOVE 's/" <<<"$out" \
  && ok "a docker that cannot be asked stops every scratchpad move" || no "s docker fail" "rc=$rc $(grep "$iD" <<<"$out")"
out="$(TSM_FAKE_DOCKER="" run7 --notes "$NT7" --notes "$W/no-such-dir")"; rc=$?
[ "$rc" = 0 ] && grep -q "SKIP 's/$iD': notes cannot be read ($NT7:$W/no-such-dir)" <<<"$out" && ! grep -q "WOULD MOVE 's/" <<<"$out" \
  && ok "a notes directory that cannot be read stops every scratchpad move" || no "s notes unreadable" "rc=$rc $(grep "$iD" <<<"$out")"
out="$(TMP_MOVER_NOTES="$NT7" TSM_FAKE_DOCKER="" run7)"; rc=$?
[ "$rc" = 0 ] && grep -q "SKIP 's/$iH': a note in $NT7 names it" <<<"$out" && grep -q "WOULD MOVE 's/$iD'" <<<"$out" \
  && ok "TMP_MOVER_NOTES names the notes directories; only *.md files count" || no "s notes setting" "rc=$rc $(grep -E "$iH|$iD" <<<"$out")"
nd="$(load 'e, r = m.conf.load(m.REPO), []
for t in (None, sys.argv[2], sys.argv[3]):
    os.environ.pop("TEAM_DIR", None)
    if t:
        os.environ["TEAM_DIR"] = t
    r.append(":".join(p.replace(m.REPO, "<clone>").replace(sys.argv[4], "<w>") for p in m.notes_default(e)))
print(*r)' "$W/team0" "$W/team7" "$W")"
mkdir -p "$W/team7/handoff"
nd7="$(TEAM_DIR="$W/team7" load 'print(m.notes_default(m.conf.load(m.REPO))[2:])')"
[ "$nd" = "<clone>/tasks <clone>/tasks:<w>/team0 <clone>/tasks:<w>/team7" ] && [ "$nd7" = "['$W/team7/handoff']" ] \
  && ok "default notes: the clone's tasks/, \$TEAM_DIR and \$TEAM_DIR/handoff when it exists" || no "s notes default" "$nd | $nd7"
# Made just before the dry run that judges them, so that they are inside the 30 s.
sW=dddd0005-swri-4000-8000-0000000000d5;   iW="$(mks "$sW")"          # written just now, its mtime set back (tar, cp -p)
sF=dddd0006-sfre-4000-8000-0000000000d6;   iF="$(mks "$sF" fresh)"    # owner transcript new
mt="$(stat -c %Y "$R7/s/$iW/scratchpad/f.txt")"; ct="$(stat -c %Z "$R7/s/$iW/scratchpad/f.txt")"
[ $((ct - mt)) -gt 86400 ] && ok "precondition: the just-written file has an old mtime and a new ctime" || no "precondition ctime" "mtime=$mt ctime=$ct"
MT="$R7/s/$iM/scratchpad/app.conf"
out="$(TSM_FAKE_DOCKER="$MT" run7 --notes "$NT7")"; rc=$?
[ "$rc" = 0 ] && [ -f "$R7/s/$iD/scratchpad/f.txt" ] && grep -q "WOULD MOVE 's/$iD'.* (owner $PJ/$sD)" <<<"$out" \
  && ok "dry run: WOULD MOVE the dead scratchpad, names its owner, moves nothing" || no "s dry run" "rc=$rc $(grep -E "$iD|ignored" <<<"$out")"
grep -q "SKIP 's/$iW': last write under it 0.0h ago" <<<"$out" && ok "content written with an old mtime (new ctime) blocks the move" || no "s ctime" "$(grep "$iW" <<<"$out")"
grep -q "SKIP 's/$iF': transcript 0.0h old" <<<"$out" && ok "a new owner transcript blocks the move" || no "s fresh" "$(grep "$iF" <<<"$out")"
touch -d '+1 hour' "$R7/s/$iW/scratchpad/f.txt" "$P7/$PJ/$sF.jsonl"   # new for the apply run, however late it gets there
out="$(TSM_FAKE_DOCKER="$MT" run7 --notes "$NT7" --apply)"; rc=$?
skept() { [ -f "$R7/s/$1/scratchpad/f.txt" ] && [ ! -e "$A/$day/s/$1" ]; }
[ "$rc" = 0 ] && [ ! -e "$R7/s/$iD" ] && grep -q "data $sD" "$A/$day/s/$iD/scratchpad/f.txt" \
  && ok "POSITIVE CONTROL: the dead scratchpad moved whole to <archive>/<day>/s/<id>" || no "s dead not moved" "rc=$rc $(grep "$iD" <<<"$out")"
skept "$iL" && grep -q "SKIP 's/$iL': live Claude session pid $p7_rec .*(owner $PJ/$sL)" <<<"$out" \
  && ok "a live but idle session's scratchpad (only its session record shows it) is skipped" || no "s live record" "$(grep "$iL" <<<"$out")"
skept "$iC" && grep -q "SKIP 's/$iC': referenced by pid .*cwd" <<<"$out" && ok "a process with its cwd inside s/<id> blocks the move" || no "s cwd" "$(grep "$iC" <<<"$out")"
skept "$iE" && grep -q "SKIP 's/$iE': referenced by pid $p7_env (timeout, environ)" <<<"$out" \
  && ok "a process naming only the owner's session id blocks the move" || no "s session id ref" "$(grep "$iE" <<<"$out")"
skept "$iM" && grep -q "SKIP 's/$iM': a container bind-mounts '$MT'" <<<"$out" \
  && ok "the source of a container's bind mount under s/<id> blocks the move" || no "s docker mount" "$(grep "$iM" <<<"$out")"
skept "$iN" && grep -q "SKIP 's/$iN': a live session's transcript names it in the last" <<<"$out" \
  && ok "an id a live session's transcript names in a recent entry is skipped" || no "s named" "$(grep "$iN" <<<"$out")"
skept "$iH" && grep -q "SKIP 's/$iH': a note in $NT7 names it" <<<"$out" && ok "an id named in a note is kept, however old both are" || no "s note" "$(grep "$iH" <<<"$out")"
bad=""; for i in "${forms[@]}"; do skept "$i" && grep -q "SKIP 's/$i': a live session's transcript names it" <<<"$out" || bad+=" $i"; done
[ -z "$bad" ] && ok "a recent mention ending at the id (end of string, blank, \\n, ';') or without the root is seen (5 forms)" || no "s named forms" "$bad"
[ ! -e "$R7/s/$iO" ] && [ -f "$A/$day/s/$iO/scratchpad/f.txt" ] \
  && ok "control: an id named only in an entry older than the age moves" || no "s old named" "$(grep "$iO" <<<"$out")"
skept "$iW" && grep -q "SKIP 's/$iW': last write under it " <<<"$out" && ok "a recent write under s/<id> blocks the move" || no "s recent write" "$(grep "$iW" <<<"$out")"
skept "$iF" && ok "the scratchpad of the fresh transcript stayed" || no "s fresh apply" "$(grep "$iF" <<<"$out")"
skept "$iU" && grep -q "SKIP 's/$iU': unknown owner: no transcript" <<<"$out" && ok "an id no transcript maps to has an unknown owner: skipped" || no "s unknown" "$(grep "$iU" <<<"$out")"
grep -q "end apply: moved 2 " <<<"$out" && ok "summary: exactly two scratchpads moved (the dead one, the one named long ago)" || no "s summary" "$(tail -1 <<<"$out")"
sQ=dddd000b-sqar-4000-8000-0000000000db; iQ="$(mks "$sQ")"; mv "$R7/s/$iQ" "$R7/s/.tsm-moving.$iQ"
out="$(TSM_FAKE_DOCKER="" run7 --notes "$NT7" --apply)"; rc=$?
[ "$rc" = 3 ] && [ -f "$R7/s/$iQ/scratchpad/f.txt" ] && [ ! -e "$R7/s/.tsm-moving.$iQ" ] && grep -q "RECOVERED s/'$iQ'" <<<"$out" \
  && grep -q "^s	$iQ	$day	interrupted" "$A/.tmp-scratch-mover.failed" \
  && ok "an interrupted s/<id> move is put back and recorded in the failed list, rc 3" || no "s recover" "rc=$rc $(grep "$iQ" <<<"$out")"
python3 -I "$M" --root "$R7" --projects "$P7" --archive "$A" --min-age-h "$MA" >/dev/null 2>"$W/ma.err"; rc=$?
[ "$rc" = 2 ] && grep -q 'below 1 refused' "$W/ma.err" && ok "--min-age-h below 1 is refused without the test-root flag" || no "min-age guard" "rc=$rc $(cat "$W/ma.err")"
amb="$(load 'os.makedirs(sys.argv[2] + "/p1"); os.makedirs(sys.argv[2] + "/p2")
open(sys.argv[2] + "/p1/a.jsonl", "w").close(); open(sys.argv[2] + "/p2/b.jsonl", "w").close()
m.scratch_id = lambda s: "000000000007"   # force a collision
print(m.scratch_owners(sys.argv[2]))' "$W/amb")"
[ "$amb" = "{'000000000007': None}" ] && ok "two transcripts mapping to one id leave its owner unknown" || no "collision" "$amb"
unr="$(load 'os.makedirs(sys.argv[2] + "/a/locked"); open(sys.argv[2] + "/a/locked/f", "w").close(); os.chmod(sys.argv[2] + "/a/locked", 0)
try:
    print(m.newest_write_age_h(sys.argv[2] + "/a"))
finally:
    os.chmod(sys.argv[2] + "/a/locked", 0o700)' "$W/unr")"
[ "$unr" = None ] && ok "a subtree that cannot be listed gives no write age, never 'old'" || no "unlistable age" "$unr"

echo "== 10. a session's own directory <root>/<project>/<session>/ passes the same checks as a scratchpad"
R8="$W/root8"; P8="$W/projects8"; S8="$W/sessions8"; N8="$W/notes8"; mkdir -p "$P8/$PJ" "$S8" "$N8"
u() { printf 'eeee%04d-aaaa-4000-8000-0000000000e1' "$1"; }
mk8() { mkdir -p "$R8/$PJ/$(u "$1")/scratchpad"; echo "data $1" > "$R8/$PJ/$(u "$1")/scratchpad/f.txt"; : > "$P8/$PJ/$(u "$1").jsonl"; old "$P8/$PJ/$(u "$1").jsonl"; }
run8() { TSM_TEST_ROOT=1 python3 -I "$M" --root "$R8" --projects "$P8" --sessions "$S8" --archive "$A" --notes "$N8" --log "$W/m8.log" --min-age-h "$AGE" "$@" 2>&1; }
gone8() { [ ! -e "$R8/$PJ/$(u "$1")" ] && [ -f "$A/$day/$PJ/$(u "$1")/scratchpad/f.txt" ]; }
kept8() { [ -f "$R8/$PJ/$(u "$1")/scratchpad/f.txt" ] && [ ! -e "$A/$day/$PJ/$(u "$1")" ] && grep -q "SKIP '$PJ/$(u "$1")': $2" <<<"$out"; }
for i in 1 2 3 4 5 6 7; do mk8 "$i"; done                 # 1 is the positive control
new "$R8/$PJ/$(u 2)/scratchpad/f.txt"                      # 2: something in it was written lately
live8=eeee9999-aaaa-4000-8000-0000000000e1                 # a live session; its transcript names 3 now, and 5 only long ago
timeout 600 sleep 600 & p8=$!; helpers+=("$p8"); record "$S8" "$p8" "$live8"
# The entry about 3 also holds an older time, in the result of a tool: the newest time in it counts. 6 is named by this
# script's own output only. The last line is still being written.
{ printf '{"type":"user","sessionId":"%s","toolUseResult":{"timestamp":"%s"},"text":"cd %s","timestamp":"%s"}\n' "$live8" "$old_ts" "$R8/$PJ/$(u 3)" "$now_ts"
  printf '{"type":"user","sessionId":"%s","timestamp":"%s","text":"cat %s/x"}\n' "$live8" "$old_ts" "$(u 5)"
  printf '{"type":"user","timestamp":"%s","out":"2026-01-01T00:00:00Z WOULD MOVE '"'%s'"' (8.0K) -> '"'/a/%s'"'\\n2026-01-01T00:00:00Z end dry-run: would move 1"}\n' "$now_ts" "$PJ/$(u 6)" "$(u 6)"
  printf '{"type":"user","timestamp":"%s","te' "$now_ts"; } > "$P8/$PJ/$live8.jsonl"
printf 'State: paused, resume %s\n' "$(u 4)" > "$N8/unit.md"; old "$N8/unit.md"
MT="$R8/$PJ/$(u 7)/scratchpad"                             # 7: a container bind-mounts a directory in it
settle
out="$(TSM_FAKE_DOCKER=fail run8)"; a="$(grep -c 'docker mounts cannot be read' <<<"$out")"
out="$(run8 --notes "$W/no-such-dir")"; b="$(grep -c 'notes cannot be read' <<<"$out")"
[ "$a" -ge 4 ] && [ "$b" = 7 ] && ! grep -q 'WOULD MOVE' <<<"$out" && ok "a docker that cannot be asked and a notes directory that cannot be read stop every move here too" || no "fail closed" "$a $b $out"
out="$(TSM_FAKE_DOCKER="$MT" run8 --apply)"; rc=$?
[ "$rc" = 0 ] && gone8 1 && ok "POSITIVE CONTROL: the dead session moved" || no "plain session" "rc=$rc $out"
kept8 2 'last write under it' && ok "a write in the session's directory since the age keeps it" || no "recent write" "$(grep "$(u 2)" <<<"$out")"
kept8 3 "a live session's transcript names it" && ok "a live session's transcript naming the directory lately keeps it" || no "named" "$(grep "$(u 3)" <<<"$out")"
kept8 4 'a note in' && ok "a note naming the session id keeps it" || no "noted" "$(grep "$(u 4)" <<<"$out")"
kept8 7 'a container bind-mounts' && ok "a container's bind mount keeps it" || no "container" "$(grep "$(u 7)" <<<"$out")"
gone8 5 && gone8 6 && ok "control: named only long ago, or only by this script's own output: moves" || no "old mention" "$(grep -E "$(u 5)|$(u 6)" <<<"$out")"
ln="$(load '
w = frozenset([sys.argv[2], "odd \"name"]); t = os.path.join(sys.argv[3], "p", "live.jsonl"); os.makedirs(os.path.dirname(t)); seen = {}
def add(text):
    with open(t, "a") as f: f.write(text)
def named(): return sorted(m.live_named({"live": 1}, sys.argv[3], 1, w, seen))
add("no mention\n"); r = [named()]
add("a cut " + sys.argv[2][:20]); r.append(named())
add(sys.argv[2][20:] + "\n"); r.append(named())
add("{\"cwd\":\"/x/odd \\\"name/y\"}\n"); r.append(named())
print(r == [[], [], [sys.argv[2]], sorted(w)])' "$(u 1)" "$W/ln")"
[ "$ln" = True ] && ok "a transcript that grows during the run is read on from where it ended, a half-written line again" || no "transcript tail" "$ln"
# The same checks again after the rename to the quarantine name: here a write arrives in between.
mk8 8; mk8 9; settle
out="$(TSM_TEST_ROOT=1 load 'real = m.rename_noreplace
def rename(a, b):
    real(a, b)
    if b.endswith("/.tsm-moving." + sys.argv[2]):
        os.utime(b + "/scratchpad/f.txt", (2**32, 2**32))
m.rename_noreplace = rename
sys.exit(m.main(sys.argv[3:]))' "$(u 8)" --root "$R8" --projects "$P8" --sessions "$S8" --archive "$A" --notes "$N8" --log "$W/m8.log" --min-age-h "$AGE" --apply 2>&1)"
kept8 8 'last write under it .* (after the rename; put back)' && gone8 9 && ok "a write between the check and the rename: put back; the next one moves" || no "after rename" "$(grep -E "$(u 8)|$(u 9)" <<<"$out")"

echo "== 11. what cannot be looked into keeps everything"
mk8 10
python3 -I -c 'import ctypes, time
c = ctypes.CDLL(None); c.prctl(15, b"tsm-closed-dmn", 0, 0, 0); c.prctl(4, 0, 0, 0, 0); time.sleep(120)' & pb=$!; helpers+=("$pb")
settle
[ "$(cat "/proc/$pb/comm")" = tsm-closed-dmn ] && ! readlink "/proc/$pb/cwd" >/dev/null 2>&1 && ok "precondition: a process of this user hides its cwd" || no "precondition closed process" "$(ls -l "/proc/$pb/cwd" 2>&1)"
out="$(run8 --apply)"
kept8 10 "pid $pb (tsm-closed-dmn) may use it: its environ, cwd, fd, ns/mnt cannot be read" && ok "a process that cannot be read may use any directory: nothing moves" || no "closed process" "$out"
out="$(TMP_SCRATCH_UNREADABLE_OK="$TMP_SCRATCH_UNREADABLE_OK,tsm-closed-dmn" run8)"
grep -q "WOULD MOVE '$PJ/$(u 10)'" <<<"$out" && ok "... unless TMP_SCRATCH_UNREADABLE_OK names it" || no "named closed process" "$out"
d="$(load 'f = m.conf.DEFAULTS["TMP_SCRATCH_UNREADABLE_OK"].split(",")
p = [{"pid": 1, "comm": c, "missing": ["cwd"]} for c in ("systemd", "(sd-pam)", "sshd", "ssh-agent")]
print(m.checks.blind_reason(p, f), bool(m.checks.blind_reason(p, ["none"])))')"
[ "$d" = "None True" ] && ok "the default names the login and key daemons of an ordinary host; \"none\" exempts nobody" || no "default exemptions" "$d"
kill "$pb" 2>/dev/null; wait "$pb" 2>/dev/null
# lsof: rc 1 is its answer for "nothing open" and for an error; only the error prints a text.
LB="$W/lsofbin"; mkdir -p "$LB"
fake_lsof() { printf '#!/bin/sh\n%s\n' "$1" > "$LB/lsof"; chmod +x "$LB/lsof"; out="$(PATH="$LB:$PATH" run8)"; }
fake_lsof 'echo "lsof: no such process table" >&2; exit 1'
kept8 10 'lsof rc 1: lsof: no such process table' && ok "an lsof that fails with rc 1 and an error text is no 'nothing open'" || no "lsof error" "$out"
fake_lsof 'exit 1'; grep -q "WOULD MOVE '$PJ/$(u 10)'" <<<"$out" && ok "control: rc 1 without a text is" || no "lsof control" "$out"
# No docker client: no containers, unless a daemon's socket says otherwise. PATH holds nothing but lsof here.
NB="$W/nodocker"; mkdir -p "$NB"; ln -s "$(command -v lsof)" "$NB/lsof"; : > "$W/docker.sock"
nodocker() { TSM_TEST_ROOT=1 DOCKER_HOST="$2" load 'os.environ["PATH"] = sys.argv[2]; m.checks.DOCKER_SOCKETS = (sys.argv[3],)
sys.exit(m.main(sys.argv[4:]))' "$NB" "$1" --root "$R8" --projects "$P8" --sessions "$S8" --archive "$A" --notes "$N8" --log "$W/m8.log" --min-age-h "$AGE" 2>&1; }
out="$(nodocker "$W/no.sock" "")"; grep -q "WOULD MOVE '$PJ/$(u 10)'" <<<"$out" && ok "a host without docker: no containers, the session may move" || no "no docker" "$out"
out="$(nodocker "$W/docker.sock" "")"; kept8 10 'docker mounts cannot be read' && out="$(nodocker "$W/no.sock" tcp://127.0.0.1:1)" && kept8 10 'docker mounts cannot be read' \
  && ok "a docker socket or DOCKER_HOST without a client on PATH: docker cannot be asked, nothing moves" || no "docker socket" "$out"

echo "== 12. which sessions are live is known, or nothing moves"
S9="$W/sessions9"; mkdir -p "$S9"; for i in 11 12 13 14; do mk8 "$i"; done; settle
run9() { run8 --sessions "$1" "${@:2}"; }
none_moved() { [ "$rc" = 2 ] && grep -q "REFUSED, .*$1.*nothing moved" <<<"$out" && ! grep -q 'MOVE' <<<"$out" && [ -d "$R8/$PJ/$(u 11)" ]; }
out="$(run9 "$W/no-such-sessions" --apply)"; rc=$?
none_moved 'the session records cannot be listed' && ok "a missing record directory refuses the run, rc 2" || no "missing records" "rc=$rc $out"
chmod 000 "$S9"; out="$(run9 "$S9" --apply)"; rc=$?; chmod 700 "$S9"
none_moved 'the session records cannot be listed' && ok "... and so does one that cannot be read" || no "unreadable records" "rc=$rc $out"
record "$S9" 999999998 "$(u 12)" "linux:0123456789abcdef0123456789abcdef:pid:[1]"
out="$(run9 "$S9" --apply)"; rc=$?
none_moved 'is from another pid namespace or host than this process' && ok "records from another pid namespace only: this process cannot see theirs, refused, rc 2" || no "odd one out" "rc=$rc $out"
record "$S9" 999999997 "$(u 11)"; printf '{"pid":999999996,"sessionId":"%s"}\n' "$(u 13)" > "$S9/999999996.json"
out="$(run9 "$S9" --apply)"; rc=$?
[ "$rc" = 0 ] && kept8 12 'its session may be live: .* is from another pid namespace or host' && kept8 13 'its session may be live: .* is from no named pid namespace' \
  && ok "a session whose record is from another pid namespace, or does not say, is kept though no process here has its pid" || no "foreign record" "rc=$rc $out"
gone8 11 && gone8 14 && ok "control: a record from this namespace whose pid is gone, and no record at all: moves" || no "own dead record" "$out"

echo "== 13. a copy that fails: what stays, what goes, and the record of the attempt"
mk8 21; mk8 22; mk8 23; mk8 24; mk8 25; FL="$A/.tmp-scratch-mover.failed"; settle
MB="$W/mvbin"; mkdir -p "$MB"
# fake mv (-T -- <source> <destination>): copies and fails, with what else MV_FAKE says; the failed list as it is then.
cat > "$MB/mv" <<'SH'
#!/bin/sh
cp "$MV_LIST" "$MV_LIST_THEN" 2>/dev/null
cp -a "$3" "$4"
case "$3" in
  *"$MV_TOUCHED") echo more >> "$3/scratchpad/f.txt" ;;
  *"$MV_FOREIGN") echo other > "$4/not-from-here" ;;
esac
echo "mv: no space left on device" >&2; exit 1
SH
chmod +x "$MB/mv"
out="$(PATH="$MB:$PATH" MV_LIST="$FL" MV_LIST_THEN="$W/list-then" MV_TOUCHED="$(u 22)" MV_FOREIGN="$(u 23)" run8 --apply)"; rc=$?
[ "$rc" = 3 ] && [ "$(cat "$R8/$PJ/$(u 21)/scratchpad/f.txt")" = "data 21" ] && [ ! -e "$A/$day/$PJ/$(u 21)" ] && grep -q "FAIL '$PJ/$(u 21)': mv rc 1: .*; its incomplete copy was removed; source put back" <<<"$out" \
  && ok "the incomplete copy of an untouched source is removed, the source is back under its name" || no "partial" "rc=$rc $(grep "$(u 21)" <<<"$out")"
[ -f "$R8/$PJ/$(u 22)/scratchpad/f.txt" ] && [ -f "$A/$day/$PJ/$(u 22)/scratchpad/f.txt" ] && grep -q "FAIL '$PJ/$(u 22)': .*copy kept at .*: the source is not, or may not be, what it was before; source put back" <<<"$out" \
  && ok "a source that is no longer as it was: both stay" || no "touched source" "$(grep "$(u 22)" <<<"$out")"
[ -f "$A/$day/$PJ/$(u 23)/not-from-here" ] && grep -q "FAIL '$PJ/$(u 23)': .*copy kept at .*: it holds something that is not from the source" <<<"$out" \
  && ok "a copy that holds something else stays" || no "foreign file" "$(grep "$(u 23)" <<<"$out")"
grep -q "^$PJ	$(u 25)	$day	copying\$" "$W/list-then" && ok "the attempt is on record before the copy starts" || no "attempt record" "$(tail -3 "$W/list-then")"
settle; out="$(run8 --apply)"   # the put-back set the ctime of each
[ "$(grep -c "SKIP '$PJ/eeee002[1-5]-.*': an earlier move failed ($day" <<<"$out")" = 5 ] && ok "none of them is tried again" || no "retried" "$(grep eeee002 <<<"$out")"
mk8 26; settle; out="$(run8 --apply)"
gone8 26 && grep -q "^$PJ	$(u 26)	$day	done\$" "$FL" && [ "$(load 'r = m.read_failed(sys.argv[2]); print((sys.argv[3], sys.argv[4]) in r, (sys.argv[3], sys.argv[5]) in r)' "$FL" "$PJ" "$(u 26)" "$(u 21)")" = "False True" ] \
  && ok "control: a copy that succeeds closes its record" || no "done record" "$(grep "$(u 26)" "$FL") $(grep "$(u 26)" <<<"$out")"
mk8 27; settle; chmod 400 "$FL"; out="$(run8 --apply)"; chmod 600 "$FL"
if [ "$(id -u)" = 0 ]; then ok "root writes any file: the unwritable record is not tested here"
else kept8 27 "the attempt cannot be recorded in $FL (after the rename; put back)" && ok "an attempt that cannot be recorded is not made" || no "no record no copy" "$(grep "$(u 27)" <<<"$out")"; fi

echo "== 14. --auto and --tell, as the disk/tmp guard starts it"
settle; run8 --apply >/dev/null; mk8 31; mk8 32; settle   # first what the sections above left to move
printf 'import os, sys\nopen(os.environ["TSM_STUB_SENT"], "a").write("|".join(sys.argv[1:]) + "\\n"); sys.exit(int(os.environ.get("TSM_STUB_RC", "0")))\n' > "$W/bus.py"
auto() { : > "$W/sent"; out="$(TSM_BUS_SEND="$W/bus.py" TSM_STUB_SENT="$W/sent" TEAM_RUN_ID=rTEST run8 --auto --tell orchestrator)"; rc=$?; }
grep -q '^TMP_MOVER_APPLY=0$' "$repo/config/tmp-scratch.conf" && [ "$(load 'print(m.conf.DEFAULTS["TMP_MOVER_APPLY"])')" = 0 ] && ok "TMP_MOVER_APPLY is 0 by default" || no "default" ""
auto
[ "$rc" = 0 ] && [ -d "$R8/$PJ/$(u 31)" ] && [ -d "$R8/$PJ/$(u 32)" ] && grep -q "end dry-run: would move 2 ([0-9.]*[BKMG])" <<<"$out" && ok "--auto is then a dry run, whose last line has the size" || no "auto dry run" "rc=$rc $out"
[ "$(grep -c . "$W/sent")" = 1 ] && grep -q "^--name|tmp-scratch-mover|--to|orchestrator|--text|status: \[tmp-scratch-mover/rTEST\] 2 scratch directories of ended sessions ([0-9.]*[BKMG]) can leave $R8; nothing was moved (TMP_MOVER_APPLY=0)" "$W/sent" \
  && ok "... and tells the named role how much could go, in one message" || no "tell" "$(cat "$W/sent")"
TSM_STUB_RC=1 auto; [ "$rc" = 0 ] && grep -q 'WARN could not tell orchestrator: rc 1' <<<"$out" && ok "a message that fails is logged and changes nothing else" || no "tell failed" "rc=$rc $out"
TMP_MOVER_APPLY=yes auto; [ "$rc" = 2 ] && grep -q 'TMP_MOVER_APPLY=yes is not a whole number from 0 to 1' <<<"$out" && ok "any other value is refused" || no "bad value" "rc=$rc $out"
TMP_MOVER_APPLY=1 run8 >/dev/null; [ -d "$R8/$PJ/$(u 31)" ] && ok "the setting alone, without --auto, moves nothing" || no "setting alone" ""
TMP_MOVER_APPLY=1 auto
[ "$rc" = 0 ] && gone8 31 && gone8 32 && [ ! -s "$W/sent" ] && ok "with TMP_MOVER_APPLY=1 --auto moves, and tells nobody" || no "auto apply" "rc=$rc $(cat "$W/sent") $out"
mk8 33; settle; TMP_MOVER_APPLY=0 run8 --apply >/dev/null; gone8 33 && ok "--apply moves whatever the setting says" || no "apply" ""
auto; grep -q 'end dry-run: would move 0 ' <<<"$out" && [ ! -s "$W/sent" ] && ok "a dry run that finds nothing to move tells nobody" || no "nothing to tell" "$(cat "$W/sent") $out"

printf '\ntmp-scratch-mover: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
