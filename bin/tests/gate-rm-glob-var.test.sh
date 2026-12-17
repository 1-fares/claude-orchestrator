#!/usr/bin/env bash
# gate-rm-glob-var.test.sh: the PreToolUse(Bash) guard refuses rm/unlink/xargs rm/find -delete with a wildcard
# or a variable in the path (operator ruling, 2026-10-17), and leaves literal paths and data alone.
# Pure: feeds JSON payloads to the hook; nothing is ever executed or removed.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
G="$repo/bin/hooks/gate-rm-glob-var.sh"
# Scratch at one literal path, removed at entry and exit (a per-pid name renamed at the end
# left one file in /tmp per run).
rm -rf /tmp/gate-rm-glob-var-test
mkdir -p /tmp/gate-rm-glob-var-test
trap 'rm -rf /tmp/gate-rm-glob-var-test' EXIT
ERR=/tmp/gate-rm-glob-var-test/err
export TEAM_DIR=/tmp/gate-rm-glob-var-test/team   # the fail-open log of section 6
fail=0
run() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$1" | bash "$G" 2>"$ERR"; }
block() { run "$1"; rc=$?; if [ "$rc" = 2 ]; then printf '  ok   BLOCK  %s\n' "$1"; else printf '  FAIL BLOCK  %s (rc=%s)\n' "$1" "$rc"; fail=1; fi; }
allow() { run "$1"; rc=$?; if [ "$rc" = 0 ]; then printf '  ok   allow  %s\n' "$1"; else printf '  FAIL allow  %s (rc=%s: %s)\n' "$1" "$rc" "$(head -c 120 "$ERR")"; fail=1; fi; }

echo "1. the incident and its relatives are refused"
block 'rm -rf /tmp/tmp.* 2>/dev/null; echo ok'
block 'rm -f "$TD"/health/*'
block 'rm -rf "$TD"'
block 'rm -rf ${SCRATCH:?}'
block 'rm -- $(ls -t /tmp | head -1)'
block 'rm -f /tmp/a?.log'
block 'rm -f /tmp/[ab].log'
block 'cd /tmp && rm -rf tmp.*'
block 'unlink "$f"'
block 'ls /tmp/x | xargs rm -f'
block 'find /tmp -name "tmp.*" -delete'
block 'find "$D" -type f -delete'
block 'find /tmp -maxdepth 1 -name "*.log" -exec rm {} +'
echo "2. through wrappers, shells, eval and substitutions"
block 'sudo rm -rf /var/tmp/*'
block 'timeout 10 rm -f /tmp/*.x'
block 'bash -c "rm -rf /tmp/tmp.*"'
block 'eval rm -rf "$X"'
block 'echo $(rm -f /tmp/*.y)'
block 'X=1 rm -f /tmp/*.z'
block 'true && rm -f /tmp/*.w'
echo "2h. quotes start anew inside a quoted substitution"
block "a=\"\$(sed 's/\"//g' x)\"; rm /tmp/foo*; b=\"\$(sed 's/\"//g' y)\""
block "a=\"\`sed 's/\"//g' x\`\"; rm /tmp/foo*; b=\"\`sed 's/\"//g' y\`\""
block 'a="$(cd "$(dirname "$0")" && rm -f /tmp/x*)"'
block 'a="$(cd /tmp && (rm -f x*))"'
block "echo \"\$(echo 'rm -rf /tmp/x')\" | bash"
allow 'a="$(cd "$(dirname "$0")" && rm -f /tmp/x)"'
allow "a=\"\$(sed 's/\"//g' x)\"; echo 'rm /tmp/foo*'; b=\"\$(sed 's/\"//g' y)\""
allow 'a="$(grep "rm -f /tmp/*" x)"'
allow "git commit -m \"\$(cat <<'EOF'
docs: don't say rm * (see \"a\"
EOF
)\""
echo "2i. a here-document body opens no quote in the command around it; either reading of a quoted substitution refuses"
# H is a quoted substitution whose here-document, read by a shell, has an apostrophe in its body. Two of them must
# not pair up and hide the removal between them. The hook passes a command without rm, unlink or delete in its text
# before the check runs, so the r''m rows name a path with "rm" in it.
H="x=\"\$(bash <<'EOF'
echo it's
EOF
)\""
H2="y${H#x}"
HS="x=\"\$(sh <<EOF
echo it's
EOF
)\""
A="x=\"\$(printf %s \$'it\\'s')\""   # ANSI-C quoting, which the nested reading cannot place
RMTREE="python3 -c \"import glob,shutil; [shutil.rmtree(p) for p in glob.glob('/tmp/zz*')]\""
PIPE="echo \"import glob,os; [os.remove(p) for p in glob.glob('/tmp/zz*')]\" | python3"
block "$H; rm -rf /tmp/zz*; $H2"
block "$H; rm -rf \"\$D\"; $H2"
block "$H; find /tmp -name 'zz*' -delete; $H2"
block "$H; $RMTREE; $H2"
block "$H; sh <<EOF
rm -rf /tmp/zz*
EOF
$H2"
block "$H
rm -rf /tmp/zz*
$H2"
block "$HS; rm -rf /tmp/zz*; y${HS#x}"
block "$H; r''m -rf /tmp/rm-old.*"
block "$H; $RMTREE"
block "$H; $PIPE"
block "$A; r''m -rf /tmp/rm-old.*"
block "$A; $RMTREE"
block "$A; $PIPE"
# The nested reading places these quotes without an error and reads the removal as quoted; read as one quoted
# string, it is not.
block "$A; rm -rf /tmp/zz*; y=\"\$(echo it\\'s)\""
# Read as one quoted string, the sed quotes hide the removal; read with nested quotes, it needs the here-document
# body skipped.
block "a=\"\$(sed 's/\"//g' x)\"; r''m -f /tmp/rm-old.*; b=\"\$(sed 's/\"//g' y)\"; $H"
allow "$H; rm -f /tmp/exact.txt; $H2"
allow "$A; rm -f /tmp/exact.txt"
echo "2b. quoting the guard cannot parse, and shells fed removal text"
block "echo \$'it\\'s'; rm -rf /tmp/tmp.*"
block "echo \$'it\\'s'; rm -f /tmp/literal-but-unparseable"
block "echo 'rm -rf /tmp/tmp.*' | bash"
block "printf 'rm -f %s\\n' /tmp/x/* | sh"
block "bash <<< 'rm -rf /tmp/tmp.*'"
block "python3 -c \"import glob,shutil; [shutil.rmtree(p) for p in glob.glob('/tmp/tmp.*')]\""
block "perl -e 'unlink glob \"/tmp/tmp.*\"'"
block "node -e \"require('fs').readdirSync('/tmp').filter(f=>f.startsWith('tmp.')).forEach(f=>require('fs').rmSync('/tmp/'+f,{recursive:true}))\""
allow "python3 -c \"import glob; print(glob.glob('/tmp/tmp.*'))\""
allow "echo \$'a\\tb'"
allow "echo 'hello' | bash"

echo "2d. a wrapper in front of the reader does not hide it"
block "echo 'rm -rf /tmp/tmp.*' | sudo bash"
block "echo 'rm -rf /tmp/tmp.*' | timeout 5 bash"
block "echo \"import os,glob; [os.remove(p) for p in glob.glob('/tmp/x*')]\" | sudo python3"
allow "cat /tmp/notes | sudo bash"

echo "2e. a hash in a path is data; a hash that opens a word is a comment (as bash reads it)"
block 'rm -rf /tmp/a#*'
block 'rm -rf /tmp/build#tmp/*'
block "echo '#' ; rm -rf /tmp/z*"
allow 'echo hi #; rm -rf /tmp/*'
allow 'rm -rf /tmp/x # cleanup'
allow 'rm -f "/tmp/a#b"'

echo "2f. a command wrapped over two lines is one command"
block 'rm -rf \
  /tmp/*'
block 'rm -rf \
  "$D"'
allow 'rm -rf \
  /tmp/literal-dir'
allow 'echo hi \
  there'
# Only the backslash-newline goes: the indentation after it stays a word separator.
block 'rm\
  -rf /tmp/tmp.*'
block 'rm \
  -rf \
  /tmp/tmp.*'
block "find /tmp -name 'tmp.*' \\
  -delete"
# The hook's pre-filter must pass a verb split over two lines to the matcher.
block 'r\
m -rf /tmp/tmp.*'
# An escaped backslash is a literal character: its newline still ends the command.
block 'echo x\\
rm -rf /tmp/tmp.*'

echo "2g. wrapper options that take a value, a wrapper's operand, env -S and flock -c"
block 'sudo -u nobody rm -rf /tmp/tmp.*'
block 'sudo --user nobody rm -rf /tmp/tmp.*'
block 'sudo --user=nobody rm -rf /tmp/tmp.*'
block 'timeout -s KILL 5 rm -rf /tmp/tmp.*'
block 'timeout --signal KILL 5 rm -rf /tmp/tmp.*'
block 'flock /tmp/l rm -rf /tmp/tmp.*'
block 'flock -w 5 /tmp/l rm -rf /tmp/tmp.*'
block 'env -u FOO rm -rf $DIR'
block 'taskset 0x1 rm -f /tmp/*.x'
block 'nice -n 5 rm -f /tmp/*.x'
block "env -S 'rm -rf /tmp/tmp.*'"
block "flock /tmp/l -c 'rm -rf /tmp/tmp.*'"
block "echo 'rm -rf /tmp/tmp.*' | sudo -u nobody bash"
block "echo 'rm -rf /tmp/tmp.*' | timeout -s KILL 5 bash"
block "echo 'rm -rf /tmp/tmp.*' | env -u X bash"
block "echo 'rm -rf /tmp/tmp.*' | flock /tmp/l bash"
block 'ls /tmp | sudo xargs rm -f'
block "find /tmp -name 'tmp.*' -exec sudo rm -rf {} +"
allow 'sudo -u nobody ls /tmp'
allow 'timeout -s KILL 5 bash /tmp/script.sh'
allow 'flock /tmp/l rm -f /tmp/one-literal-file'
allow "env -S 'ls -l /tmp'"
allow 'sudo apt list | grep rm'

echo "2c. interpreters: heredoc, here-string, pipe, and a directory listing"
block "python3 - <<'EOF'
import glob, os
for p in glob.glob('/tmp/tmp.*'): os.remove(p)
EOF"
block "python3 -c \"import os; [os.remove(os.path.join('/tmp',f)) for f in os.listdir('/tmp')]\""
block "python3 <<< \"import shutil,glob; [shutil.rmtree(p) for p in glob.glob('/tmp/x*')]\""
block "echo \"import os; [os.unlink(f) for f in os.listdir('.')]\" | python3"
block "node - <<'EOF'
const fs=require('fs'); for (const f of fs.readdirSync('/tmp')) fs.rmSync('/tmp/'+f,{recursive:true});
EOF"
allow "python3 - <<'EOF'
import glob; print(glob.glob('/tmp/tmp.*'))
EOF"
allow "python3 -c \"import os; os.remove('/tmp/one-literal-file.txt')\""
allow "python3 - <<'EOF'
import shutil, glob
for p in glob.glob('/tmp/in/*.csv'): shutil.copy(p, '/tmp/out/')
print('copied; nothing to remove')
EOF"

echo "3. literal paths and non-removals are allowed"
allow 'rm -f /tmp/tmp.KUTTl6QGHv/report.txt'
allow 'rm -rf /tmp/claude-1001/scratch/old-dir'
allow 'mv /tmp/tmp.abc /tmp/tmp.abc.moved-aside-2026-10-17'
allow 'ls /tmp/tmp.* | head'
allow 'find /tmp -name "tmp.*" -mmin +60'
allow 'grep -n "rm -rf \$TD" bin/tests/x.test.sh'
allow 'echo "do not rm -rf /tmp/*"'
allow 'git rm --cached path/to/file'
allow 'cat > /tmp/s.sh <<EOS
rm -rf "$TD"
EOS'
echo "4. a heredoc read by a shell IS scanned"
block 'bash <<EOS
rm -rf /tmp/tmp.*
EOS'
echo "5. message names the ruling and the alternative"
run 'rm -rf /tmp/tmp.*'; grep -q 'no-wildcard-rm ruling' "$ERR" && grep -q 'move it aside' "$ERR" \
  && echo "  ok   message names the ruling and mv-aside" || { echo "  FAIL message: $(cat "$ERR")"; fail=1; }
echo "6. fails open on malformed input and on a crash; each skip is one line in the fail-open log"
SK=/tmp/gate-rm-glob-var-test/team/health/gate-failopen-skips.log
[ ! -e "$SK" ] && echo "  ok   nothing logged by the rows above" || { echo "  FAIL logged: $(cat "$SK")"; fail=1; }
printf 'not json, rm' | bash "$G" >/dev/null 2>&1; [ $? = 0 ] && echo "  ok   malformed payload allowed" || { echo "  FAIL malformed payload blocked"; fail=1; }
grep -q 'rm gate: check no-wildcard-rm not applied (fail open): exit 3: JSONDecodeError' "$SK" && echo "  ok   logged with the reason" || { echo "  FAIL log: $(cat "$SK" 2>&1)"; fail=1; }
mkdir -p /tmp/gate-rm-glob-var-test/c/bin/hooks /tmp/gate-rm-glob-var-test/c/bin/lib
cp "$G" /tmp/gate-rm-glob-var-test/c/bin/hooks/; cp "$repo/bin/lib/hook-py.sh" /tmp/gate-rm-glob-var-test/c/bin/lib/
copy() { printf '{"tool_name":"Bash","tool_input":{"command":"%s"}}' "$1" | bash /tmp/gate-rm-glob-var-test/c/bin/hooks/gate-rm-glob-var.sh >/dev/null 2>&1; }
L=/tmp/gate-rm-glob-var-test/c/bin/lib/gate_rm_glob_var.py
for c in "no lib" "an empty lib" "a cut-short lib"; do
  case "$c" in an*) : > "$L" ;; a*) head -n 60 "$repo/bin/lib/gate_rm_glob_var.py" > "$L" ;; esac
  : > "$SK"; copy 'echo performance'
  [ $? = 0 ] && grep -q '(fail open): gate_rm_glob_var.py is missing, empty or cut short' "$SK" && echo "  ok   $c: allowed and logged" || { echo "  FAIL $c: $(cat "$SK" 2>&1)"; fail=1; }
done
# A complete lib is not cut short because of how its last line ends.
for c in "blank lines after the end line" "CRLF line ends" "spaces and a tab after the end line"; do
  case "$c" in
    b*) { cat "$repo/bin/lib/gate_rm_glob_var.py"; printf '\n \n'; } > "$L" ;;
    C*) sed 's/$/\r/' "$repo/bin/lib/gate_rm_glob_var.py" > "$L" ;;
    s*) sed '$ s/$/ \t /' "$repo/bin/lib/gate_rm_glob_var.py" > "$L" ;;
  esac
  : > "$SK"; copy 'rm -f /tmp/*.x'; rc=$?
  [ "$rc" = 2 ] && [ ! -s "$SK" ] && echo "  ok   a complete lib with $c: refused, nothing logged" || { echo "  FAIL a complete lib with $c: rc=$rc $(cat "$SK" 2>&1)"; fail=1; }
done
printf 'raise RuntimeError("injected")\n# end of gate_rm_glob_var.py\n' > "$L"
copy 'rm -f /tmp/*.x'
[ $? = 0 ] && grep -q 'exit 1: RuntimeError: injected' "$SK" && echo "  ok   a crash: allowed and logged" || { echo "  FAIL crash: $(cat "$SK" 2>&1)"; fail=1; }
[ "$fail" = 0 ] && echo "gate-rm-glob-var.test: PASS" || { echo "gate-rm-glob-var.test: FAIL"; exit 1; }
