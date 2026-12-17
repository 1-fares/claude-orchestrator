#!/usr/bin/env bash
# heavy-restore-floor.test.sh: bin/gates/heavy-work-gate.sh refuses a database restore (--restore, or a label naming
# a restore tool) while / has HWG_RESTORE_MIN_FREE_GB (default 15) or less free; other heavy work is not affected by the floor.
# Free space comes from the HWG_ROOT_AVAIL_KB seam (honoured only with DTW_TEST_SEAMS=1); the RAM and disk/tmp bands
# are set to never trip and both markers name missing files. Nothing is written.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
G="$repo/bin/gates/heavy-work-gate.sh"
unset HWG_RESTORE_MIN_FREE_GB HWG_ROOT_AVAIL_KB DTW_TEST_SEAMS
pass=0; fail=0
ok(){ printf '  ok   %s\n' "$1"; pass=$((pass+1)); }
no(){ printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; fail=$((fail+1)); }

GB=$((1024*1024))   # KB per GB
open_bands=(TEAM_DIR=/nonexistent/team HRW_WARN_PCT=101 HRW_FREEZE_PCT=101 HRW_SWAP_HI_PCT=101 HRW_MARKER=/nonexistent/ram.md
  DTW_MARKER=/nonexistent/disk.md DTW_ROOT_WARN_PCT=101 DTW_ROOT_FREEZE_PCT=101 DTW_TMP_WARN_PCT=1001 DTW_TMP_FREEZE_PCT=1001)
gate() { # gate <free KB> [NAME=value...] -- [gate options...]: sets out, rc
  local kb="$1" e=(); shift
  while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
  out="$(env "${open_bands[@]}" DTW_TEST_SEAMS=1 DTW_TMP_QUOTA_CMD="echo 1" HWG_ROOT_AVAIL_KB="$kb" ${e[@]+"${e[@]}"} timeout 20 "$G" "$@" 2>&1)"; rc=$?
}
refused() { if [ "$rc" = 1 ] && grep -q "$2" <<<"$out"; then ok "$1"; else no "$1" "rc=$rc $out"; fi; }
runs() { if [ "$rc" = 0 ] && grep -q '^heavy-work-gate: OK' <<<"$out"; then ok "$1"; else no "$1" "rc=$rc $out"; fi; }

echo "1. a restore named by the flag"
gate $((15*GB)) -- --restore --label "test dump"; refused "15G free: refused" 'REFUSE test dump: a restore needs more than 15G free on /, and / has 15G free'
gate $((15*GB + 1)) -- --restore --label "test dump"; runs "15G and 1K free: runs"
gate $((3*GB)) -- --restore; refused "3G free: refused" 'and / has 3G free'
[ "$(grep -c REFUSE <<<"$out")" = 1 ] && ok "one REFUSE line" || no "one REFUSE line" "$out"
gate $((40*GB)) -- --restore; runs "40G free: runs"

echo "2. a restore named by the label"
for l in "pg_restore of the test dump" "PG_RESTORE -j4" "pgrestore nightly" "pg-restore of the test dump" "/usr/bin/mongorestore --drop" \
    "mongo-restore --drop" "MONGO_RESTORE nightly" "myloader -d dump" mysqlimport "mariadb-import x.txt" impdp; do
  gate $((10*GB)) -- --label "$l"; refused "'$l' at 10G: refused" 'a restore needs more than 15G'
done
gate $((16*GB)) -- --label "pg_restore of the test dump"; runs "a restore label at 16G: runs"

echo "3. other heavy work is not affected"
for l in "jest full suite" "jest restoreMocks run" "prestored fixtures" "dotnet restore" "git restore ." "npm ci (restore cache)" "jest src/restore.test.ts" restore \
    "pgrestored fixtures" "mongo restore notes"; do
  gate $((1*GB)) -- --label "$l"; runs "'$l' at 1G: not refused by the floor"
done
gate $((1*GB)) --; runs "no label at 1G: not refused by the floor"

echo "4. free space that cannot be read"
gate garbage -- --restore; refused "a restore is refused" 'could not be read'
gate 99999999999999999999999 -- --restore; refused "an absurd figure counts as unreadable" 'could not be read'
gate garbage -- --label "unit tests"; runs "other work is not refused"

echo "5. the setting"
gate $((20*GB)) HWG_RESTORE_MIN_FREE_GB=25 -- --restore; refused "25 refuses at 20G" 'more than 25G'
gate $((10*GB)) HWG_RESTORE_MIN_FREE_GB=5 -- --restore; runs "5 lets a restore run at 10G"
gate $((8*GB)) HWG_RESTORE_MIN_FREE_GB=08 -- --restore; refused "08 is 8, not octal" 'more than 8G'
for v in "x;y" 0 -3 99999999999999999999; do
  gate 100 HWG_RESTORE_MIN_FREE_GB="$v" -- --restore; refused "'$v' is the default (15), and no arithmetic error lets a restore through" 'more than 15G'
done

echo "6. the test seam and the options"
out="$(env "${open_bands[@]}" HWG_ROOT_AVAIL_KB=1 timeout 20 "$G" --restore 2>&1)"; rc=$?
! grep -q '(0M)' <<<"$out" && ok "without DTW_TEST_SEAMS=1 the seam value is ignored (df is read)" || no "seam guard" "rc=$rc $out"
gate $((40*GB)) -- --restore --label; [ "$rc" = 2 ] && grep -q -- '--label needs a value' <<<"$out" && ok "a --label without a value is a usage error" || no "--label" "rc=$rc $out"
h="$("$G" --help)"; grep -q -- '--restore --label' <<<"$h" && ! grep -q 'set -uo' <<<"$h" && ok "--help names --restore" || no "--help" "$h"

printf '\nheavy-restore-floor: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
