#!/usr/bin/env bash
# scratch-mounts.test.sh: bin/tmp-scratch-mover.py and bin/aside-retention.py leave a directory alone while something is
# mounted in it or a mount elsewhere shows a part of it (bin/lib/scratch_checks.py, mount_reason). Moving or removing
# it would delete the mounted files themselves. And the mover on an archive disk that fills during a copy.
#
# Every mount is made in a mount and pid namespace of this test's own (unshare), on a throwaway directory of
# bin/tests/lib/with-scratch.py, and ends with it. Root and archive are two tmpfs mounts there.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
if [ "${1:-}" != --scratch ]; then exec python3 -I "$repo/bin/tests/lib/with-scratch.py" scratch-mounts -- bash "$0"; fi
W="$2"
[ -n "$W" ] && [ -d "$W" ] || { echo "FATAL: no scratch directory"; exit 2; }
command -v lsof >/dev/null || { echo "SKIP: lsof is not installed, and without it the mover moves nothing"; exit 0; }
ns=(unshare --user --map-root-user --mount --pid --fork --kill-child --mount-proc)
if [ "${4:-}" != --ns ]; then
  "${ns[@]}" true 2>/dev/null || { echo "SKIP: this host allows no mount namespace to an ordinary user"; exit 0; }
  exec "${ns[@]}" bash "$0" --scratch "$W" "$3" --ns
fi
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
M="$repo/bin/tmp-scratch-mover.py"; P="$repo/bin/aside-retention.py"; PJ=-home-user-projects-app
unset TEAM_DIR DEPLOY_DIR TMP_SCRATCH_ROOT TMP_ARCHIVE_DIR TMP_ASIDE_DIR TMP_MOVER_PROJECTS_DIR TMP_MOVER_SESSIONS_DIR TMP_MOVER_NOTES
export TMP_SCRATCH_CONF="$repo/config/tmp-scratch.conf"
mount -t tmpfs none "$W" && mkdir -p "$W"/{t,projects/$PJ,sessions,notes,bin,home,team} || { echo "  FAIL cannot mount a tmpfs in the namespace"; exit 1; }
export HOME="$W/home" NOTIFY_SINK="$W/notify.sink" WATCH_ALERT_SINK="$W/watch.sink"
printf '#!/bin/sh\nexit 0\n' > "$W/bin/docker"; chmod +x "$W/bin/docker"; export PATH="$W/bin:$PATH"   # a docker without containers
mount -t tmpfs none "$W/t"; mkdir -p "$W/t/real-root/$PJ" "$W/t/root"
mount --bind "$W/t/real-root" "$W/t/root"    # the root is itself a bind mount: its file system names the entries otherwise
R="$W/t/root"; A="$W/archive"; mkdir "$A"; day="$(date -u +%Y-%m-%d)"
# run <python code> <script> [option...]: the script's main() after <code> changed the loaded module m.
run() { local code="$1" f="$2"; shift 2; TSM_TEST_ROOT=1 AR_TEST_SEAMS=1 python3 -I - "$f" "$@" <<PY
import importlib.util, os, subprocess, sys
spec = importlib.util.spec_from_file_location("m", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def unreadable(*a):
    raise PermissionError(13, "Permission denied")
def bind(src, dst):
    subprocess.run(["mount", "--bind", src, dst], check=True)
$code
sys.exit(m.main(sys.argv[2:]))
PY
}
# fill <dir> <view dir>: in <dir> four entries that a mount is about and one without; the other side of each mount
# is in <view dir>. Sets nspid, the process in the other mount namespace.
fill() {
  local d="$1" v="$2"; mkdir -p "$v"/{vol,showdir,showns}; echo precious > "$v/vol/p"; : > "$v/showfile"
  for e in mounted-in shown-dir shown-file shown-ns plain-4f1c; do mkdir -p "$d/$e/sp/data"; echo "data $e" > "$d/$e/sp/data/f"; done
  mount --bind "$v/vol" "$d/mounted-in/sp/data"
  mount --bind "$d/shown-dir/sp/data" "$v/showdir"
  mount --bind "$d/shown-file/sp/data/f" "$v/showfile"
  # A sandbox: a process in a mount namespace of its own, with the source named nowhere in /proc but its mount table.
  printf '%s\n%s\n' "$d/shown-ns/sp/data" "$v/showns" > "$v/pair"
  ( cd / && exec unshare --mount --propagation private bash -c '{ read -r a; read -r b; } < "$0"; mount --bind "$a" "$b"; unset a b; : > "$0.done"; exec sleep 120' "$v/pair" ) & nspid=$!
  for _ in $(seq 100); do [ -e "$v/pair.done" ] && break; sleep 0.1; done
}
intact() { # intact <dir> <view dir>: every mounted file is still there, through both names
  [ "$(cat "$2/vol/p" 2>/dev/null)" = precious ] && [ "$(cat "$2/showdir/f" 2>/dev/null)" = "data shown-dir" ] \
    && [ "$(cat "$2/showfile" 2>/dev/null)" = "data shown-file" ] && [ "$(cat "/proc/$nspid/root$2/showns/f" 2>/dev/null)" = "data shown-ns" ] \
    && [ -f "$1/mounted-in/sp/data/p" ] && [ -f "$1/shown-dir/sp/data/f" ] && [ -f "$1/shown-file/sp/data/f" ] && [ -f "$1/shown-ns/sp/data/f" ]; }
skips() { # skips <label prefix>: one SKIP per entry, each with its reason
  grep -q "SKIP .*mounted-in.*: something is mounted in it, at '.*/mounted-in/sp/data'" <<<"$out" && grep -q "SKIP .*shown-dir.*: it is mounted elsewhere, at '.*/showdir'" <<<"$out" \
    && grep -q "SKIP .*shown-file.*: it is mounted elsewhere, at '.*/showfile'" <<<"$out" && grep -q "SKIP .*shown-ns.*: it is mounted elsewhere, at '.*/showns'" <<<"$out"; }

echo "== 1. the mover"
fill "$R/$PJ" "$W/v1"
for e in mounted-in shown-dir shown-file shown-ns plain-4f1c; do : > "$W/projects/$PJ/$e.jsonl"; touch -d '3 days ago' "$W/projects/$PJ/$e.jsonl"; done
mover() { run "$1" "$M" --root "$R" --projects "$W/projects" --sessions "$W/sessions" --archive "$A" --notes "$W/notes" --log "$W/m.log" --min-age-h 0.0003 "${@:2}" 2>&1; }
sleep 1.5
[ "$(stat -c %d "$W/v1/vol")" != "$(stat -c %d "$R")" ] && ! grep -qa shown-ns "/proc/$nspid/cmdline" "/proc/$nspid/environ" && [ "$(cat "/proc/$nspid/root$W/v1/showns/f")" = "data shown-ns" ] \
  && ok "precondition: the mounts are up, the sandbox names its source nowhere" || no "precondition" "$(cat /proc/self/mountinfo)"
out="$(mover 'm.checks.mount_tables = unreadable' --apply)"
[ "$(ls -A "$A" | grep -c '^20')" = 0 ] && [ -f "$R/$PJ/plain-4f1c/sp/data/f" ] && grep -q "SKIP '$PJ/plain-4f1c': the mounts cannot be read (PermissionError" <<<"$out" \
  && ok "a mount table that cannot be read: nothing moves" || no "unreadable mounts" "$out"
out="$(mover '' --apply)"; rc=$?
intact "$R/$PJ" "$W/v1" && ok "every mounted file is still there, in the mount and at its source" || no "mounted files lost" "$out"
skips && [ "$rc" = 0 ] && ok "each of the four is a skip that names the mount, rc 0" || no "mover skips" "rc=$rc $out"
[ ! -e "$R/$PJ/plain-4f1c" ] && [ "$(cat "$A/$day/$PJ/plain-4f1c/sp/data/f")" = "data plain-4f1c" ] && ok "POSITIVE CONTROL: the entry beside them moved" || no "plain" "$(grep plain <<<"$out")"
# This one gets its mount after the rename to the quarantine name, when lsof has run already.
mkdir -p "$R/$PJ/late-4f1c/sp/data"; echo "data late" > "$R/$PJ/late-4f1c/sp/data/f"; : > "$W/projects/$PJ/late-4f1c.jsonl"; touch -d '3 days ago' "$W/projects/$PJ/late-4f1c.jsonl"; sleep 1.5
out="$(mover 'real = m.checks.lsof_holders
def lsof(path):
    r = real(path)
    if path.endswith("/.tsm-moving.late-4f1c"):
        bind("'"$W/v1/vol"'", path + "/sp/data")
    return r
m.checks.lsof_holders = lsof' --apply)"
[ -f "$R/$PJ/late-4f1c/sp/data/p" ] && [ "$(cat "$W/v1/vol/p")" = precious ] && grep -q "SKIP '$PJ/late-4f1c': something is mounted in it, .* (after the rename; put back)" <<<"$out" \
  && ok "a mount made after the first check is seen just before the move" || no "late mount" "$(grep late <<<"$out")"
kill "$nspid" 2>/dev/null

echo "== 2. the retention"
X="$W/archive2"; D="$X/2026-01-01/$PJ"; mkdir -p "$D"
fill "$D" "$W/v2"
[ "$(stat -c %d "$W/v2/vol")" = "$(stat -c %d "$D")" ] && ok "precondition: here the mounted dir has the device number of the entry" || no "precondition device" ""
for e in "$D"/*/; do printf 'tmp-scratch-mover: test fixture\n' > "$e/.tmp-scratch-mover"; done
printf 'import sys\n' > "$W/bus.py"
ret() { local now="$1" code="$2"; shift 2; AR_NOW="$(date -u -d "+$now days" +%Y-%m-%dT%H:%M:%S)" AR_BUS_SEND="$W/bus.py" run "$code" "$P" --team-dir "$W/team" --archive "$X" --aside "$W/aside" "$@" 2>&1; }
out="$(ret 30 '' --ask)"
grep -q ' 5 asked now' <<<"$out" && ok "precondition: all five were asked about" || no "precondition ask" "$out"
out="$(ret 40 'm.checks.mount_tables = unreadable' --delete)"
[ -f "$D/plain-4f1c/sp/data/f" ] && grep -q "SKIP $D/plain-4f1c: the mounts cannot be read" <<<"$out" && ok "a mount table that cannot be read: nothing is removed" || no "unreadable mounts" "$out"
out="$(ret 40 '' --delete)"; rc=$?
intact "$D" "$W/v2" && ok "every mounted file is still there, in the mount and at its source" || no "mounted files lost" "$out"
skips && [ "$rc" = 0 ] && ok "each of the four is a skip that names the mount, rc 0" || no "retention skips" "rc=$rc $out"
[ ! -e "$D/plain-4f1c" ] && ok "POSITIVE CONTROL: the entry beside them was removed" || no "plain" "$(grep plain <<<"$out")"
mkdir -p "$D/late-4f1c/sp/data"; printf 'tmp-scratch-mover: test fixture\n' > "$D/late-4f1c/.tmp-scratch-mover"; ret 41 '' --ask >/dev/null
out="$(ret 50 'real, seen = m.checks.mount_reason, []
def reason(path, procs=()):   # the mount appears between the check and the removal, which checks again
    r = real(path, procs)
    if path.endswith("/late-4f1c") and not seen:
        seen.append(1); bind("'"$W/v2/vol"'", path + "/sp/data")
    return r
m.checks.mount_reason = reason' --delete)"
[ -f "$D/late-4f1c/sp/data/p" ] && [ "$(cat "$W/v2/vol/p")" = precious ] && grep -q "SKIP $D/late-4f1c: changed after the check: something is mounted in it" <<<"$out" \
  && ok "a mount made after the check is seen just before the removal" || no "late mount" "$(grep late <<<"$out")"
kill "$nspid" 2>/dev/null

echo "== 3. an archive that another writer fills during the copy"
A3="$W/small"; mkdir "$A3"; mount -t tmpfs -o size=3m none "$A3"
for e in big-4f1c next-4f1c; do mkdir -p "$R/$PJ/$e/sp"; echo "data $e" > "$R/$PJ/$e/sp/f"; : > "$W/projects/$PJ/$e.jsonl"; touch -d '3 days ago' "$W/projects/$PJ/$e.jsonl"; done
head -c 5000000 /dev/zero > "$R/$PJ/big-4f1c/sp/blob"; sleep 1.5
out="$(A="$A3" mover 'm.fs_used_pct_after = lambda p, n: 1.0' --apply)"; rc=$?
[ "$rc" = 3 ] && [ "$(stat -c %s "$R/$PJ/big-4f1c/sp/blob")" = 5000000 ] && [ ! -e "$A3/$day/$PJ/big-4f1c" ] && grep -q "FAIL '$PJ/big-4f1c': mv rc 1: .*No space left on device.*; its incomplete copy was removed; source put back" <<<"$out" \
  && ok "the source is whole and back, the incomplete copy is gone" || no "disk full" "rc=$rc $out"
[ "$(cat "$A3/$day/$PJ/next-4f1c/sp/f")" = "data next-4f1c" ] && [ "$(df --output=pcent "$A3" | tail -1 | tr -dc 0-9)" -lt 50 ] && ok "so the disk has room again, and the next session moved" || no "after disk full" "$(df "$A3") $out"
grep -q "^$PJ	big-4f1c	$day	mv rc 1\$" "$A3/.tmp-scratch-mover.failed" && ok "the failure is recorded" || no "failure record" "$(cat "$A3/.tmp-scratch-mover.failed")"

printf '\nscratch-mounts: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
