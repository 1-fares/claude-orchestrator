#!/usr/bin/env bash
# gate-read-size.sh (rule 7) counted newlines in a PNG and refused it as "278 lines".
# Images, PDFs and any file `file` calls binary pass; a text file over 200 lines is still refused. A hook whose python
# cannot read its input refuses. Hermetic: temp dir.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
GATE="$repo/bin/hooks/gate-read-size.sh"
TD="$(mktemp -d)"; trap 'rm -rf -- "$TD"' EXIT
export ORCH_HOME="$TD" TEAM_DIR="$TD" NOTIFY_SINK="$TD/notify.sink" WATCH_ALERT_SINK="$TD/watch.sink"
fail=0; ok() { printf '  ok   %s\n' "$1"; }; bad() { printf '  FAIL %s\n' "$1"; fail=1; }
run() { printf '%s' "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Read","tool_input":{"file_path":sys.argv[1]},"cwd":sys.argv[2]}))' "$1" "$TD")" \
  | bash "$GATE" 2>"$TD/err"; rc=$?; }

# a PNG with 300 newline bytes after its signature
python3 -c 'import sys; open(sys.argv[1],"wb").write(b"\x89PNG\r\n\x1a\n"+b"\x00\n"*300)' "$TD/shot.png"
cp "$TD/shot.png" "$TD/shot-no-extension"
python3 -c 'import sys; open(sys.argv[1],"wb").write(b"%PDF-1.4\n"+b"\x00\xff\n"*300)' "$TD/doc.pdf"
seq 1 300 | sed 's/^/line /' > "$TD/long.md"
seq 1 150 > "$TD/short.md"

run "$TD/shot.png"; [ "$rc" = 0 ] && ok "PNG with 300 newline bytes passes" || bad "PNG refused (rc $rc): $(cat "$TD/err")"
run "$TD/shot-no-extension"; [ "$rc" = 0 ] && ok "binary file without an image extension passes" || bad "binary refused (rc $rc)"
run "$TD/doc.pdf"; [ "$rc" = 0 ] && ok "PDF passes" || bad "PDF refused (rc $rc)"
run "$TD/long.md"; [ "$rc" = 2 ] && grep -q "RULES IN FORCE 7" "$TD/err" && ok "300-line .md still refused" || bad "300-line .md not refused (rc $rc)"
run "$TD/short.md"; [ "$rc" = 0 ] && ok "150-line .md passes" || bad "short .md refused (rc $rc)"
# The path is read last, so a space in it does not split it (it was cut at the space and the file not found).
cp "$TD/long.md" "$TD/with space.md"
run "$TD/with space.md"; [ "$rc" = 2 ] && ok "300-line file with a space in its path refused" || bad "path with a space not judged (rc $rc)"

echo "a range needs a limit: an offset alone reads on to the end of the file"
range() { # range <rc wanted> <more tool_input fields> <label>: a Read of the 300-line file
  printf '{"tool_name":"Read","tool_input":{"file_path":"%s",%s},"cwd":"%s"}' "$TD/long.md" "$2" "$TD" | bash "$GATE" 2>"$TD/err"; rc=$?
  [ "$rc" = "$1" ] && ok "$3" || bad "$3 (rc $rc): $(cat "$TD/err")"; }
range 2 '"offset":1' "offset 1 without a limit: refused"
range 2 '"offset":100' "offset 100 leaves 201 lines: refused"
range 0 '"offset":101' "offset 101 leaves 200 lines: passes"
range 0 '"offset":400' "an offset past the end passes"
range 2 '"offset":1,"limit":null' "a null limit is no limit: refused"
range 0 '"offset":1,"limit":150' "offset and limit pass"
range 0 '"limit":150' "a limit alone passes"

# fakepy <dir> <rc> <glob>: a python3 that exits <rc> with no output when its arguments match <glob>, else the real one
fakepy() { mkdir -p "$1"; printf '#!/usr/bin/env bash\ncase "$*" in %s) exit %s ;; esac\nexec %q "$@"\n' "$3" "$2" "$(command -v python3)" > "$1/python3"; chmod +x "$1/python3"; }
echo "a field read that fails refuses, it never allows (bin/lib/hook-py.sh)"
fakepy "$TD/crash" 1 '*'; fakepy "$TD/silent" 0 '*'
in="$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Read","tool_input":{"file_path":sys.argv[1]},"cwd":sys.argv[2]}))' "$TD/long.md" "$TD")"
printf '%s' "$in" | PATH="$TD/crash:$PATH" bash "$GATE" 2>"$TD/err"; rc=$?
[ "$rc" = 2 ] && grep -q "BLOCKED (read-size gate)" "$TD/err" && ok "python crashes (exit 1): refused, the gate named" || bad "python crash: rc $rc $(cat "$TD/err")"
printf '%s' "$in" | PATH="$TD/silent:$PATH" bash "$GATE" 2>"$TD/err"; rc=$?
[ "$rc" = 2 ] && grep -q "BLOCKED (read-size gate)" "$TD/err" && ok "python prints nothing: refused, the gate named" || bad "silent python: rc $rc $(cat "$TD/err")"
printf '%s' "$in" | bash "$GATE" 2>"$TD/err"; rc=$?; [ "$rc" = 2 ] && grep -q "RULES IN FORCE 7" "$TD/err" && ok "restored: the 300-line read is refused by the rule" || bad "restored: rc $rc"
for j in '[]' 'null' '{"cwd":"x","tool_input":null}'; do printf '%s' "$j" | bash "$GATE" 2>"$TD/err"; rc=$?
  [ "$rc" = 0 ] && ok "input $j: allowed, as before (not the engine tree)" || bad "input $j: rc $rc $(cat "$TD/err")"; done
printf 'not json' | bash "$GATE" 2>"$TD/err"; rc=$?; [ "$rc" = 2 ] && ok "input that is not JSON: refused" || bad "not json: rc $rc"
printf '{"cwd":"%s","tool_input":{"file_path":"/x/\\ud800"}}' "$TD" | bash "$GATE" 2>"$TD/err"; rc=$?; [ "$rc" = 2 ] && ok "a lone surrogate in the path: refused" || bad "lone surrogate: rc $rc"

[ "$fail" = 0 ] && echo "gate-read-size-binary: PASS" || { echo "gate-read-size-binary: FAIL"; exit 1; }
