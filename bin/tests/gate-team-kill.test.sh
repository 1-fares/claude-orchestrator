#!/usr/bin/env bash
# gate-team-kill.test.sh: bin/hooks/gate-team-kill.sh (bin/lib/gate_team_kill.py) refuses a Bash command that could
# stop the running team, and leaves literal pids of other processes, other tmux sockets and plain text alone.
# The team is a throwaway tmux server on its own socket (TEAM_TMUX from isolate.sh), with a pane process and a child of
# it. The hook only reads the commands: nothing in the table is ever run.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
. "$repo/bin/tests/lib/isolate.sh"
. "$repo/bin/tests/lib/tmux-socket.sh"
unset TEAM_TMUX_BIN TEAM_KILL_ALLOW_OVERRIDE
G="$repo/bin/hooks/gate-team-kill.sh"
command -v tmux >/dev/null || { echo "SKIP: tmux not installed"; exit 0; }
# Scratch at one literal path, removed at entry and exit.
T=/tmp/gate-team-kill-test
rm -rf /tmp/gate-team-kill-test
mkdir -p /tmp/gate-team-kill-test/bin /tmp/gate-team-kill-test/r/hooks /tmp/gate-team-kill-test/r/lib || exit 1
OTHER=""
cleanup() {
  [ -n "$OTHER" ] && kill "$OTHER" 2>/dev/null
  tmux_kill_unlink tmux "$TEAM_TMUX"
  rm -rf /tmp/gate-team-kill-test
}
trap cleanup EXIT
fail=0; n=0
ok() { n=$((n+1)); printf '  ok   %s\n' "$1"; }
bad() { n=$((n+1)); fail=1; printf '  FAIL %s\n       %s\n' "$1" "${2:-}"; }
payload() { python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$1"; }
gate() { payload "$1" | bash "${HOOK:-$G}" 2>&1; }
# block <words of the reason> <command>; allow <command>
block() {
  local out rc; out="$(gate "$2")"; rc=$?
  if [ "$rc" = 2 ] && [[ $out == "BLOCKED (team kill guard): "*"$1"* ]]; then ok "BLOCK $2"
  else bad "BLOCK $2" "rc=$rc, expected '$1': $out"; fi
}
allow() {
  local out rc; out="$(gate "$1")"; rc=$?
  if [ "$rc" = 0 ] && [ -z "$out" ]; then ok "allow $1"; else bad "allow $1" "rc=$rc $out"; fi
}

team() { env -u TMUX tmux -L "$TEAM_TMUX" -f /dev/null "$@"; }
team new-session -d -s orch-test -n role1 'sleep 900' || { echo "FAIL: no throwaway tmux server"; exit 1; }
team new-window -d -t orch-test -n role2 "sh -c 'sleep 901; :'"
SERVER="$(team display-message -p '#{pid}')"
PANE="$(team list-panes -t orch-test:role1 -F '#{pane_pid}')"
PANE2="$(team list-panes -t orch-test:role2 -F '#{pane_pid}')"
CHILD=""
for _ in $(seq 1 50); do CHILD="$(ps -o pid= --ppid "$PANE2" | tr -d ' ')"; [ -n "$CHILD" ] && break; sleep 0.1; done
sleep 902 & OTHER=$!
[ -n "$SERVER" ] && [ -n "$PANE" ] && [ -n "$CHILD" ] || { echo "FAIL: fixture: server=$SERVER pane=$PANE child=$CHILD"; exit 1; }

echo "1. kill: literal pids outside the team's process tree pass"
allow "kill $OTHER"
allow "kill -9 $OTHER"
allow "kill -TERM $OTHER 2>/dev/null || true"
allow "kill -s TERM $OTHER"
allow "kill -n 15 -- $OTHER"
allow "kill -0 $OTHER >/dev/null 2>&1 && echo alive"
allow "kill -9 $OTHER 4194303; sleep 1; ps -p $OTHER"
allow "sudo -n kill $OTHER"
allow "timeout 5 /bin/kill -KILL $OTHER"
allow "cd /srv/app && if [ -d /proc/$OTHER ]; then kill $OTHER; fi"
allow "sleep 5 & kill $OTHER"
allow "kill -l"
allow "kill -l 9"
allow "kill $OTHER   # the server's old worker"
echo "2. kill: the team's tree, pid 1, process groups"
block "belongs to the running team" "kill $SERVER"
block "belongs to the running team" "kill -9 $PANE"
block "belongs to the running team" "kill $CHILD"
block "belongs to the running team" "kill $OTHER $CHILD"
block "belongs to the running team" "kill 0$PANE"
block "belongs to the running team" "sudo -u root nice -n 5 timeout -s KILL 5 kill -9 $PANE"
block "belongs to the running team" "ki\"ll\" -9 $PANE"
block "belongs to the running team" $'kil\\\nl -9 '"$PANE"
block "belongs to the running team" "f() { kill -9 $PANE; }; f"
block "pid 1" "kill -9 1"
block "pid 4294967295" "kill -9 4294967295"
block "process group" "kill -9 -1"
block "process group" "kill -- -$PANE"
block "process group" "kill 0"
echo "3. kill: targets that are not literal numbers"
block "not a literal pid" 'kill $PID'
block "not a literal pid" 'server & PID=$!; sleep 5; kill "$PID"'
block "not a literal pid" 'kill $(cat server.pid)'
block "not a literal pid" 'kill -TERM `pgrep -f server`'
block "not a literal pid" 'kill %1'
block "not a literal pid" 'kill -9 12{3,4}'
block "not a literal pid" 'kill -0 ${1-}'
block "not a literal pid" 'kill -s $SIG 123'
block "not a literal pid" 'for p in 11 12; do kill -9 $p; done'
block "not a literal pid" "kill 12 ';' -1"
block "not in the command text" 'pgrep -f server | xargs kill'
block "not in the command text" "echo $PANE | xargs -r -n 1 kill -9"
block "not in the command text" 'kill -9'
echo "4. programs that pick their targets when they run"
block "picks its targets" 'pkill -f claude'
block "picks its targets" 'cd /tmp && sudo pkill -9 -f "node server.js"'
block "picks its targets" 'timeout 5 pkill --signal TERM -x node'
block "picks its targets" 'killall node'
block "picks its targets" 'X=1 env -u FOO /usr/bin/killall -r "^no"'
block "picks its targets" 'fuser -k 8080/tcp'
block "picks its targets" 'fuser -vk 8080/tcp'
block "picks its targets" 'echo start; pkill -P 1'
block "picks its targets" 'nohup setsid ionice -c 3 stdbuf -oL pkill node'
block "picks its targets" 'exec -a x pkill node'
block "picks its targets" 'command -p pkill node'
block "picks its targets" 'ps aux | xargs -I{} pkill {}'
allow 'fuser -v 8080/tcp'
allow 'command -v pkill'
echo "5. tmux kill-*"
allow 'tmux -L mytest kill-server'
allow 'env -u TMUX tmux -L mytest -f /dev/null kill-session -t a'
allow 'tmux -Lmytest killw -t 2'
allow 'tmux -S /tmp/mytest.sock kill-server'
allow 'tmux -L mytest list-sessions \; kill-server'
allow "tmux -L $TEAM_TMUX capture-pane -p -t orch-test:0 | grep -n kill"
allow 'x="$(tmux display-message -p "#{pid}")"; grep -rn kill src'
block "without -L or -S" 'tmux kill-server'
block "without -L or -S" 'tmux kill-session -t orch-test'
block "without -L or -S" 'tmux killp -t 1'
block "without -L or -S" 'tmux kill-w -t role1'
block "without -L or -S" 'tmux ls \; kill-server'
block "without -L or -S" 'tmux ls | xargs -n1 tmux kill-session -t'
block "the team's own socket" "tmux -L $TEAM_TMUX kill-server"
block "the team's own socket" "tmux -L mytest -L$TEAM_TMUX kill-window -t role1"
block "the team's own socket" "tmux -S $(tmux_sock_path "$TEAM_TMUX") kill-server"
ln -s "$(tmux_sock_path "$TEAM_TMUX")" "$T/link"
block "the team's own socket" "tmux -S $T/link kill-server"
block "not literal" 'tmux -L "$SOCK" kill-server'
block "not literal" "tmux -L ../tmux-1/x kill-server"
block "not literal" 'tmux -S sock kill-server'
block "cannot read" 'k=kill-server; tmux $k'
block "given to tmux" "tmux -L mytest new-session -d 'pkill node'"
block "given to tmux" "tmux send-keys -t orch-test:0 'kill $PANE' Enter"
echo "6. text a shell runs later"
block "that \`bash\` runs" "bash -c 'kill $OTHER'"
block "that \`sh\` runs" "sudo sh -ec 'pkill node'"
block "that \`bash\` runs" "bash -lc \"tmux kill-server\""
block "that \`bash\` runs" "bash <<< 'kill $OTHER'"
block "that \`eval\` runs" "eval 'pkill node'"
block "that \`eval\` runs" 'x="pkill node"; eval "$x"'
block "that \`eval\` runs" "env -S 'pkill node'"
block "that \`trap\` runs" "trap 'kill \$PID' EXIT"
block "that \`alias\` runs" "alias k='pkill -f'; k node"
block "that \`watch\` runs" "watch 'pkill node'"
block "that \`ssh\` runs" "ssh localhost 'kill 1; ls'"
block "feeds text to \`bash\`" "echo 'pkill node' | sudo bash"
block "feeds text to \`sh\`" "printf 'kill %s\n' $PANE | sh -s"
block "feeds text to \`sh\`" 'echo "kill 1" | xargs -0 sh -x'
block "substitution" 'echo "$(pkill node)"'
block "substitution" 'x=`kill 123`'
block "substitution" 'cat <(killall node)'
block "substitution" 'echo "$(bash -c "echo $(tmux kill-server)")"'
block "cannot read" 'K=kill; $K -9 123'
block "cannot read" '{,kill} -9 123'
block "cannot read" '${x:-kill} -9 123'
block "that \`bash\` runs" "sudo -s 'kill 123; true'"
block "cannot parse" "echo \$'it\\'s'; pkill node"
block "cannot parse" "echo 'open; pkill node"
block "argument of \`find\`" 'find . -name "*.pid" -exec kill {} +'
block "argument of \`find\`" "find . -exec sh -c 'kill \$1' _ {} \;"
block "argument of \`strace\`" 'strace -f pkill node'
block "argument of \`root\`" 'sudo --user root tmux kill-server'
block "written to a file" 'echo "pkill node" > /tmp/stop.sh && bash /tmp/stop.sh'
echo "6b. a variable in text a shell runs later, when the command names a kill"
block "in text that \`bash\` runs" 'x="pkill -f node"; bash -c "$x"'
block "in text that \`sh\` runs" $'CMD=\'pkill node\'\nsudo sh -ec "$CMD"'
block "in text that \`bash\` runs" 'x="pkill node"; bash <<< "$x"'
block "in text that \`bash\` runs" 'x="pkill node"; sudo -s "$x"'
block "in text that \`bash\` runs" 'bash -c "`cat stop.txt`"; grep kill f'
block "in text that \`trap\` runs" 'cleanup="pkill -f node"; trap "$cleanup" EXIT'
block "in text that \`su\` runs" 'x="tmux kill-server"; su -c "$x"'
block "in text that \`ssh\` runs" 'x="pkill node"; ssh localhost "$x"'
block "in text that \`tmux\` runs" 'x="pkill node"; tmux send-keys -t orch-test:0 "$x" Enter'
block "in text that \`tmux\` runs" 'x="pkill node"; tmux -L mytest list-sessions \; new-window "$x"'
block "in text that \`tmux\` runs" 'x="pkill node"; tmux -c "$x"'
allow 'bash -c "echo hi"; grep -n kill bin/stop.sh'
allow 'bash bin/report.sh "$OUT"; grep -n kill bin/stop.sh'
allow 'tmux -L "$S" capture-pane -p -t "$PANE" | grep -c kill'
allow 'tmux -L mytest kill-session -t "$S"'
echo "6c. shells and programs that run what they read from a pipe or a heredoc"
for sh in 'bash -euo pipefail' 'bash -o pipefail -x' 'bash --rcfile /dev/null -i' 'bash -' 'bash > /tmp/out' 'bash -es' 'sudo -s' 'sudo -nu root -i' 'sudo --login' 'sudo -s > /tmp/out'; do
  block "feeds text to \`bash\`" "echo 'pkill node' | $sh"
done
block "feeds text to \`ssh\`" "echo 'pkill node' | ssh localhost"
block "feeds text to \`ssh\`" "echo 'pkill node' | ssh -p 22 -oBatchMode=no user@localhost -v"
block "feeds text to \`bash\`" "echo 'pkill node' | ssh localhost sudo bash"
block "feeds text to \`bash\`" "echo 'pkill node' | ssh localhost 'cd /srv && bash -s'"
block "feeds text to \`at\`" "echo 'pkill node' | at now + 1 minute"
block "feeds text to \`batch\`" "echo 'pkill node' | batch"
block "feeds text to \`crontab\`" "(crontab -l; echo '* * * * * pkill node') | crontab -"
block "feeds text to \`crontab\`" "echo '* * * * * pkill node' | crontab -u user -"
block "feeds text to \`su\`" "echo 'pkill node' | sudo su - user"
for sh in 'sudo -s' 'sudo -i -u root' 'ssh localhost' 'at now' 'bash -euo pipefail'; do block "a kill in a " "$sh <<'E'"$'\npkill node\nE'; done
allow "git commit -m 'stop script: kill by pid' && ssh localhost 'cd /srv && bash deploy.sh'"
allow "grep kill notes.md | ssh localhost 'cat > /tmp/notes'"
allow 'crontab -l | grep kill'
allow 'bash -euo pipefail bin/report.sh; grep kill log'
allow "bash -o pipefail -c 'ls | wc -l'; grep kill log"
echo "7. heredocs"
block "in a heredoc" $'bash <<\'E\'\nkill 123\nE'
block "in a heredoc" $'cat <<E | sudo bash -s\npkill node\nE'
block "in a heredoc" $'cat <<E |\npkill node\nE\nsh'
block "in a heredoc" $'cat > /tmp/stop.sh <<\'E\'\npkill node\nE\nchmod +x /tmp/stop.sh; /tmp/stop.sh'
block "in a heredoc" $'cat > /tmp/stop <<-E\n\tpkill node\n\tE\n. /tmp/stop'
block "in a heredoc" $'bash -c "$(cat <<\'E\'\npkill node\nE\n)"'
block "in a heredoc" $'alias cat=bash\ncat <<\'E\'\npkill node\nE'
block "substitution in a heredoc" $'cat > /tmp/n.md <<E\n$(pkill node)\nE'
block "substitution in a heredoc" $'cat > /tmp/n.md <<E\n$\\\n(pkill node)\nE'
block "cannot parse" $'cat > /tmp/n.md <<E\npkill node'
block "picks its targets" $'cat > /tmp/n.md <<E\nnotes\nE\npkill node'
block "picks its targets" $'echo "<<E"\npkill node\nE'
allow $'cat > /tmp/n.md <<\'E\'\nkill -9 -1 stops everything: $(pkill node)\nE\nwc -l /tmp/n.md'
allow $'git add . && git commit -m "$(cat <<\'E\'\nstop script: kill the worker by pid\n\npkill is gone.\nE\n)" && bash bin/check.sh'
allow $'python3 - <<\'E\'\nimport os\nos.kill(pid, 15)\nE'
# A marker after a "#" may be in a comment, where bash starts no heredoc and runs the next lines.
block "cannot parse" $'# cat <<E\npkill node\nE'
block "cannot parse" $'ls # see cat <<E\npkill node\nE'
block "cannot parse" $'echo "`cat <<E\nit\'s\nE\n`"; pkill node; echo "it\'s"'
block "cannot parse" $'echo "$( # cat <<E\npkill node\nE\n)"'
allow $'cat > "/tmp/a #1.md" <<E\npkill is gone\nE'
allow $'cat > /tmp/a#1.md <<E\npkill is gone\nE'
echo "7b. quotes inside a substitution inside quotes"
Q='"$(sed '"'s/\"//g'"' a)"'
block "without -L or -S" "v=$Q; tmux kill-server; w=$Q"
block "picks its targets" "v=$Q"$'\npkill node\necho '"$Q"
block "process group" 'echo "n: $(grep -c '"'\"x\"'"' f)"; kill -9 -1; echo "$(awk -F'"'\"'"' "{print}" g)"'
block "picks its targets" 'a="`sed '"'s/\"//g'"' a`"; pkill node; b="`sed '"'s/\"//g'"' b`"'
block "picks its targets" $'a="$(ls # it\'s\n)"; pkill node; b="it\'s"'
block "substitution" 'x="$(echo ")"; pkill node)"'
block "substitution" 'x="$(echo "$(echo ")")"; pkill node)"'
block "cannot parse" 'a="${x//'"'\"'"'/}"; pkill node; b="${y//'"'\"'"'/}"'
block "cannot parse" 'a="$(case $1 in a) echo "it'"'"'s";; esac)"; pkill node; b="it'"'"'s"'
block "cannot parse" 'echo "$(ls"; pkill node'
block "cannot parse" $'a=`echo it\'s`; pkill node; b=`echo it\'s`'
allow "v=$Q; kill $OTHER"
allow "v=$Q; tmux -L mytest kill-server; w=$Q"
allow "v=$Q"$'\ngrep -c kill f'
allow 'echo "$(date +"%F (%T)")"; grep kill "$(ls "a b")"'
allow 'echo "${x:-none} ${y//\"/} it'"'"'s"; grep kill f'
echo "7c. a kill only in quoted text of a substitution: the substitution's command is judged as if it ran on its own"
block "that \`bash\` runs" "echo \"\$(bash -c 'kill $PANE')\""
block "that \`eval\` runs" "echo \"\$(eval 'pkill node')\""
block "that \`sh\` runs" "x=\`sh -c 'pkill node'\`"
block "that \`ssh\` runs" "out=\"\$(ssh localhost 'pkill node')\"; echo \"\$out\""
block "feeds text to \`bash\`" "x=\"\$(echo 'pkill node' | bash)\""
block "that \`bash\` runs" "if [ -n \"\$(bash -c 'fuser -k 3000/tcp')\" ]; then echo y; fi"
block "that \`bash\` runs" "r=\"\$(timeout 5 bash -c 'tmux kill-server' 2>&1)\""
block "that \`bash\` runs" "cat <(bash -c 'killall node')"
block "that \`bash\` runs" "echo \"\$(echo \"\$(bash -c 'pkill node')\")\""
block "that \`bash\` runs" $'cat > /tmp/n.md <<E\n$(bash -c \'pkill node\')\nE'
allow "n=\"\$(grep -c 'pkill' f)\"; echo \"\$n\""
allow "x=\$(git log --oneline --grep='kill')"
allow "echo \"\$(sed -n '/kill/p' f)\""
allow "y=\`grep -n 'tmux kill-server' docs/x.md\`"
allow $'cat > /tmp/n.md <<E\n$(grep -c \'pkill\' f) lines\nE'
echo "8. the words as text"
allow 'echo "do not kill the server"'
allow 'echo kill 1; printf "%s\n" "pkill node"'
allow 'grep -rn "pkill -f" bin/ | head -5'
allow "grep -n 'kill \$(cat' bin/*.sh"
allow 'timeout 60 grep -rnw kill docs'
allow 'git commit -m "kill the flaky test; tmux kill-server is gone"'
allow 'git log --oneline --grep kill'
allow 'python3 tools/report.py --title "why the kill failed"'
allow 'bash bin/tests/gate-team-kill.test.sh'
allow 'cat bin/kill-switch.md bin/kill.sh'
allow 'adb -s emulator-5554 emu kill; adb kill-server; docker kill web'
allow 'ls /tmp/tmux-$(id -u)/ | grep -c kill'
allow $'# pkill node would be wrong here\nls'
allow 'ls -la'
block "picks its targets" $'# a note\\\npkill node'
block "picks its targets" 'echo "x # y"; pkill node'
block "picks its targets" 'echo a#b; pkill node'
block "picks its targets" 'echo a\ #; pkill node'
echo "9. the override is the hook's environment, not the command"
block "picks its targets" 'TEAM_KILL_ALLOW_OVERRIDE=1 pkill node'
block "picks its targets" 'export TEAM_KILL_ALLOW_OVERRIDE=1; pkill node'
block "picks its targets" 'env TEAM_KILL_ALLOW_OVERRIDE=1 pkill node'
if payload 'pkill node' | TEAM_KILL_ALLOW_OVERRIDE=1 bash "$G" 2>/dev/null; then ok "the operator's variable allows the session"
else bad "the operator's variable allows the session"; fi
echo "10. where the team's socket comes from"
real="$TEAM_TMUX"; unset TEAM_TMUX
dflt="$(sed -n 's/^TEAM_TMUX="${TEAM_TMUX:-\(.*\)}"$/\1/p' "$repo/bin/team-env.sh")"
block "the team's own socket ($dflt)" "tmux -L $dflt kill-session -t none"
export TEAM_TMUX="$real-none"
allow "kill $PANE"      # no server on that socket: no team to protect
export TEAM_TMUX="$real"
echo "11. fails closed, and only for a command that names a kill"
cp "$G" "$T/r/hooks/gate-team-kill.sh"; HOOK="$T/r/hooks/gate-team-kill.sh"; lib="$T/r/lib/gate_team_kill.py"
block "the check itself failed" "kill $OTHER"
: > "$lib"; block "the check itself failed" "kill $OTHER"
echo 'raise RuntimeError("broken")' > "$lib"; block "RuntimeError: broken" "k'i'll $OTHER"
allow 'ls -la'
unset HOOK
printf '#!/bin/sh\necho "lost server" >&2; exit 1\n' > "$T/bin/tmux"; chmod +x "$T/bin/tmux"
export TEAM_TMUX_BIN="$T/bin/tmux"; block "lost server" "kill $OTHER"; unset TEAM_TMUX_BIN
out="$(echo '{"tool_name":"Bash", kill' | bash "$G" 2>&1)"
if [ $? = 2 ]; then ok "a payload that is not JSON is refused"; else bad "a payload that is not JSON is refused" "$out"; fi
if out="$(echo '{"tool_name":"Read","tool_input":{"file_path":"/x/kill"}}' | bash "$G" 2>&1)"; then ok "another tool passes"
else bad "another tool passes" "$out"; fi

echo "12. fails closed when the guard's own tools or the team's socket are missing"
out="$(printf '' | bash "$G" 2>&1)"; rc=$?
if [ "$rc" = 2 ] && [[ $out == "BLOCKED (team kill guard): "* ]]; then ok "an empty payload is refused"; else bad "an empty payload is refused" "rc=$rc $out"; fi
# A PATH with every tool of the hook but one.
for miss in cat tr tmux python3 timeout dirname; do
  d="$T/no-$miss"; mkdir -p "$d"
  for tool in cat tr tmux python3 timeout dirname; do [ "$tool" = "$miss" ] || ln -s "$(command -v "$tool")" "$d/$tool"; done
  pl="$(payload "ki\"\"ll $PANE")"; b="$(command -v bash)"
  out="$(PATH="$d" "$b" "$G" <<<"$pl" 2>&1)"; rc=$?
  if [ "$rc" = 2 ]; then ok "without $miss: a kill of a team pid is refused"; else bad "without $miss: a kill of a team pid is refused" "rc=$rc $out"; fi
done
export TEAM_TMUX_BIN="$T/bin/nothing"; block "tmux cannot be run" "kill $OTHER"; unset TEAM_TMUX_BIN
if [ -z "${TMUX_TMPDIR:-}" ]; then
  export TMUX_TMPDIR="$T/elsewhere"; mkdir -p "$TMUX_TMPDIR"
  block "belongs to the running team" "kill $PANE"
  block "the team's own socket" "tmux -S /tmp/tmux-$(id -u)/$TEAM_TMUX kill-server"
  allow "kill $OTHER"
  unset TMUX_TMPDIR
fi
echo "13. the team's socket under another name"
sock="$(team display-message -p '#{socket_path}')"
if ln "$sock" "$T/hard" 2>/dev/null; then block "the team's own socket" "tmux -S $T/hard kill-server"; fi
ln -s "$sock" "$T/soft"; block "the team's own socket" "tmux -S $T/soft kill-session -t x"
block "TMUX_TMPDIR" "TMUX_TMPDIR=$T tmux -L mytest kill-server"
block "TMUX_TMPDIR" "export TMUX_TMPDIR=$T; tmux -L mytest kill-server"
block "TMUX_TMPDIR" "env TMUX_TMPDIR=$T tmux -L mytest kill-session -t a"
allow "TMUX_TMPDIR=$T tmux -S /tmp/mytest.sock kill-server"
allow "TMUX_TMPDIR=$T tmux -L mytest list-sessions; grep -c kill f"
echo "14. harmless commands beside the word"
allow "kill $OTHER > /tmp/x"
allow "kill $OTHER 2>/tmp/err.txt"
allow "kill -9 $OTHER >>/tmp/x 2>/tmp/err.txt; echo done"
block "belongs to the running team" "kill $PANE > /tmp/x"
block "belongs to the running team" "kill $OTHER 2>/tmp/x $PANE"
block "not a literal pid" "kill $OTHER \">\" $PANE"
block "not a literal pid" "kill \$p > /tmp/x"
block "a kill written to a file" "echo kill 5 > /tmp/stop.sh; bash /tmp/stop.sh"
allow 'make test &> /tmp/t.log; grep -c kill /tmp/t.log'
allow 'make test &>> /tmp/t.log; grep -c kill /tmp/t.log'
block "picks its targets" 'make test &> /tmp/t.log; pkill node'
block "picks its targets" 'make test &>/tmp/t.log & pkill node'
allow 'x=$((2*3)); grep kill f'
allow 'n=$((n + 1)); echo "$((n%60))"; grep kill f'
block "picks its targets" 'x=$((2*3)); pkill node'
block "substitution" 'x=$(( $(pkill node) + 1 )); ls'
allow 'pgrep -f kill'
allow 'ps aux | grep kill; pidof kill'
block "picks its targets" 'pgrep -f kill && pkill node'
echo "15. a program name in a variable"
allow '"$ADB" logcat -d | grep kill'
allow 'ADB=/opt/sdk/adb; $ADB logcat -d | grep kill'
allow 'ADB="$HOME/sdk/platform-tools/adb"; "${ADB}" logcat -d | grep -w kill'
block "cannot read" 'x="pkill -f node"; $x'
block "cannot read" 'x=pkill; $x node'
block "cannot read" 'x=/usr/bin/pkill; "$x" node'
block "cannot read" 'x="busybox pkill node"; $x'
block "cannot read" "x='busybox pkill node'; \$x"
block "cannot read" 'x=ssh; $x localhost "kill 5"'
block "cannot read" 'x=$y; $x node; grep kill f'
block "cannot read" 'read x <<< "pkill node"; $x'
block "as an argument of" 'for x in pkill; do $x node; done'
block "cannot read" 'for x in ls /bin/skill; do $x node; done; grep kill f'
block "cannot read" 'printf -v x "pkill"; $x node'
block "cannot read" 'x=ls; x+=" ; pkill node"; $x'
block "cannot read" '$x$y node; grep kill f'
block "cannot read" '$x pkill node'
block "cannot read" '"$TEAM_TMUX_BIN" kill-server'
block "cannot read" 'x=/usr/bin/tmux; $x kill-server'
block "as an argument of" 'ADB=/opt/sdk/adb; "$ADB" shell pkill node'
allow 'ADB=/opt/sdk/adb; "$ADB" kill-server'
echo "16. a program name in a variable that no plain assignment sets before its use: judged as a shell, or unreadable"
# Fed the kill on stdin.
block "cannot read" "echo 'kill $PANE' | \$SH"
block "cannot read" "printf 'kill $PANE' | \"\$X\""
block "cannot read" "\$SH <<'E'"$'\n'"kill $PANE"$'\nE'
block "cannot read" "echo 'kill $PANE' | \$X now"
block "cannot read" "echo 'kill $PANE' | ( \$X now )"
block "cannot read" "echo 'kill $PANE' | \$0"
# Through a file, xargs or -c.
block "cannot read" "printf 'kill $PANE' > /tmp/x; \$SH /tmp/x"
block "cannot read" "printf 'kill $PANE' > /tmp/x; \$SH < /tmp/x"
block "cannot read" "cat > /tmp/x <<'E'"$'\n'"kill $PANE"$'\nE\n$SH /tmp/x'
block "cannot read" "echo 'kill $PANE' | xargs -0 \$SH -c"
block "cannot read" "\$SH -c \"\$C\"; C='kill $PANE'"
# Set, but after the use, in a pipeline or under a condition.
block "cannot read" "echo 'kill $PANE' | \$SH; SH=/opt/sdk/adb"
block "cannot read" "SH=/opt/sdk/adb | true; echo 'kill $PANE' | \$SH"
block "cannot read" "false && SH=/opt/sdk/adb; echo 'kill $PANE' | \$SH"
# Names that the shell sets, or that read, mapfile or declare -n bind.
block "cannot read" "echo kill; \$_ $PANE"
block "cannot read" "set -- \$(cat /tmp/x); \$1 $PANE  # kill"
block "cannot read" "[[ kill =~ k.* ]]; \$BASH_REMATCH $PANE"
block "cannot read" "read < /tmp/x; \$REPLY $PANE  # kill"
block "cannot read" "mapfile < /tmp/x; \${MAPFILE} $PANE  # kill"
block "cannot read" "declare -n X=Y; \$X $PANE  # kill"
# $((...)) glued into a word: bash runs kill <PANE>. No leading 0 inside, which $((...)) reads as octal.
i=1; while [ "${PANE:$i:1}" = 0 ] && [ "$i" -lt $((${#PANE} - 1)) ]; do i=$((i+1)); done
block "not a literal pid" "kill ${PANE:0:$i}\$((${PANE:$i}))"
block "not a literal pid" "kill \$((${PANE:0:1}))${PANE:1}"
allow '"$ADB" devices; kill '"$OTHER"
allow "ADB=/opt/sdk/adb; echo 'kill $OTHER' | \$ADB shell"
allow "sleep \$((1 + 1)); kill $OTHER"

if kill -0 "$PANE" && kill -0 "$CHILD" && kill -0 "$OTHER"; then ok "the fixture processes are still running"
else bad "the fixture processes are still running"; fi
printf 'gate-team-kill.test: %d checks, %s\n' "$n" "$([ "$fail" = 0 ] && echo 'all passed' || echo FAILURES)"
exit "$fail"
