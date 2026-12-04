#!/usr/bin/env bash
# gate-heavy-run.test.sh: bin/hooks/gate-heavy-run.sh refuses a command holding a heavy word (the `heavy:` lines of
# config/heavy-runs.conf) unless every statement holding one is one bin/heavy-run.sh call or one read-only tool use.
# Fed the hook JSON the way Claude Code feeds it; nothing is executed. Covers the forms bash builds words from
# (quotes, $'..', brace lists, globs, variables, functions, heredocs, continuations), text programs that take a heavy
# word as data, the config resolution, and the hook's failure modes (fail open on a missing or crashing lib, refuse
# on a stopped one). Scratch at one literal path, removed at entry and exit: do not run two copies at once.
# GATE_UNDER_TEST=<file> runs another hook.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
G="${GATE_UNDER_TEST:-$repo/bin/hooks/gate-heavy-run.sh}"
export NOTIFY_SINK=/dev/null WATCH_ALERT_SINK=/dev/null
unset DEPLOY_DIR
export HEAVY_RUN_CONF="$repo/config/heavy-runs.conf"   # the shipped list, whatever a deployment copy says
# The scratch path holds no heavy word: section 1f feeds it as the event's cwd.
T=/tmp/gate-heavy-run-scratch
rm -rf /tmp/gate-heavy-run-scratch
mkdir -p /tmp/gate-heavy-run-scratch || { echo "FAIL mkdir /tmp/gate-heavy-run-scratch"; exit 1; }
trap 'rm -rf /tmp/gate-heavy-run-scratch' EXIT
export TEAM_DIR="$T/team"
fail=0; n=0
ck() { n=$((n+1)); if [ "$2" = "$3" ]; then echo "ok   - $1"; else echo "FAIL - $1 (got '$2', want '$3')"; fail=1; fi; }
run() { # run <tool> <command> -> the hook's exit code
  python3 -c 'import json,sys; print(json.dumps({"tool_name":sys.argv[1],"tool_input":{"command":sys.argv[2]}}))' "$1" "$2" \
    | bash "$G" 2> "$T/err" > /dev/null; echo $?
}

echo "1. heavy commands without the runner are refused"
for c in 'yarn test' 'cd ~/projects/app-a && yarn test --silent' 'npx jest services/a.test.ts' \
         'npm run test:unit' 'yarn jest --selectProjects auth-service' 'npx vitest run' 'pnpm test' \
         'google-chrome --headless=new --dump-dom http://127.0.0.1:3000/' '/usr/bin/google-chrome --headless' \
         'npx playwright test' 'docker build -t x .' 'docker compose up -d' './node_modules/.bin/jest' \
         'TMPDIR=/x yarn test' 'env A=1 npx playwright test' 'true; yarn test' 'yarn test; bin/heavy-run.sh -- true' \
         'bash -c "npx jest a.test.ts"' "sh -c 'yarn test'" 'timeout 600 yarn test' 'eval "yarn test"' \
         'systemd-run --user --scope -q -p MemoryMax=2G -- yarn test' 'systemd-run --user --scope -p MemoryMax=2G yarn test' \
         'chromium --headless --screenshot u' 'cypress run' 'docker-compose build' 'docker buildx build .'; do
  ck "refused: $c" "$(run Bash "$c")" 2
done
ck "the refusal names the form to use" "$(grep -cF "\$ORCH_HOME/bin/heavy-run.sh --label '<what>' -- <command>" "$T/err")" 1
ck "the refusal names the config it read" "$(grep -cF "($HEAVY_RUN_CONF)" "$T/err")" 1
ck "the refusal says to run it in the background" "$(grep -c 'as a background Bash call' "$T/err")" 1

echo "1b. a heredoc that a shell runs is commands; a real run after --help is still a run"
for c in $'bash <<\'EOF\'\nyarn test\nEOF' $'sh -s <<EOF\ncd x\nnpx jest a.test.ts\nEOF' $'cat <<\'EOF\' | bash\nnpx vitest run\nEOF' \
         $'cd x && bash <<-EOF\n\tdocker build -t y .\n\tEOF' 'npx jest --help | head -5; npx jest a.test.ts'; do
  ck "refused: ${c//$'\n'/\\n}" "$(run Bash "$c")" 2
done

echo "1c. a body is commands unless the program reading it is plainly not a shell"
H='npx vitest run'
for c in "XDG_RUNTIME_DIR=/run/user/1001 systemd-run --user --scope -q -p MemoryMax=2G bash <<'EOF'"$'\ncd x\n'"$H"$'\nEOF' \
         "systemd-run --user --scope -q -- bash -s <<'EOF'"$'\n'"$H"$'\nEOF' \
         "sudo -u app bash <<'EOF'"$'\n'"$H"$'\nEOF' \
         "cat <<'EOF' | sudo bash"$'\n'"$H"$'\nEOF' \
         "cat <<'EOF' | env -u TMUX bash"$'\n'"$H"$'\nEOF' \
         "docker exec -i c sh <<'EOF'"$'\n'"$H"$'\nEOF' \
         "cat > /tmp/x/run.sh <<'EOF'"$'\n'"$H"$'\nEOF\nbash /tmp/x/run.sh' \
         "cat > run.sh <<'EOF'"$'\n'"$H"$'\nEOF\nchmod +x run.sh && ./run.sh' \
         "tee r.sh <<'EOF' >/dev/null"$'\n'"$H"$'\nEOF\nbash r.sh' \
         "git commit -m 'use <<EOF heredocs'"$'\n'"$H" \
         "echo \"cat <<EOF is data\""$'\n'"$H" \
         "mysql db <<'EOF'"$'\n'"$H"$'\nEOF' \
         "cat > s.sh <<'EOF'"$'\n'"$H"$'\nEOF\nS=1 bash -x s.sh'; do
  ck "refused: ${c//$'\n'/\\n}" "$(run Bash "$c")" 2
done
for c in "git commit -m \"\$(cat <<'EOF'"$'\nfix: the summary\n\n'"$H"$'\nEOF\n)"' \
         "cat > notes.md <<'EOF'"$'\n'"$H"$'\nEOF' \
         "git commit -q -F - <<'MSG'"$'\nran '"$H"$'\nMSG'; do
  ck "allowed: ${c//$'\n'/\\n}" "$(run Bash "$c")" 0
done
# judged statement by statement: read-only statements may chain; a python heredoc stays refused
for c in "git commit -q -F - <<'MSG' 2>&1 | grep -E 'x|y'"$'\nran '"$H"$'\nMSG' \
         "cat > run-one.sh <<'EOF'"$'\n'"$H"$'\nEOF\ncat > run-all.sh <<\'EOF\'\nR=$S/run-one.sh\nbash $R 1\nEOF' \
         "cat <<'EOF' | grep vitest"$'\n'"$H"$'\nEOF' \
         "cat > notes.md <<'EOF'"$'\n'"$H"$'\nEOF\ncat notes.md'; do
  ck "allowed (every heavy statement read-only): ${c//$'\n'/\\n}" "$(run Bash "$c")" 0
done
ck "refused (a python heredoc is not a read-only tool)" "$(run Bash "env -u TMUX python3 - <<'PY'"$'\nprint(1)\n# '"$H"$'\nPY')" 2

echo "1d. a heavy word anywhere; one runner call or one read-only tool"
for c in 'if [ -d fe ]; then npx jest; fi' 'for d in a b; do yarn test; done' '{ yarn test; }' 'bash -lc "yarn test"' \
         'nice -n 10 yarn test' 'timeout -k 5 600 yarn test' 'sudo -u app yarn test' 'yarn --cwd fe test' \
         'yarn workspace fe test' 'npm --prefix fe test' 'npm t' 'npx -y vitest run' 'vitest run' 'jest' 'playwright test' \
         'docker compose build' 'docker-compose up' 'echo `yarn test`' 'xargs yarn test < /dev/null' 'yarn exec jest' \
         '\yarn test' 'bin/heavy-run.sh --label a -- yarn test:unit && yarn test:e2e' 'bin/heavy-run.sh --status; yarn test' \
         'ls bin/heavy-run.sh && yarn test' \
         'pnpm --filter fe test' 'npm run test-ci' 'npx --package x jest' 'npx eslint .' 'npx vite build' \
         'docker buildx build .' 'docker image build .' 'docker compose -f c.yml up -d' \
         'bin/heavy-run.sh -- echo $(yarn test)' 'git log $(yarn test)' 'cat <(yarn test)' 'echo "$(npx jest)"' \
         'yarn test # comment' 'find . -name x -exec yarn test \;' \
         "awk 'BEGIN{system(\"yarn test\")}'" "sed -n '1e yarn test' f" "sed 's/a/b/' yarn-test.md && yarn test" \
         "rg --pre 'yarn test' x" "git -c alias.t='!yarn test' t" "git rebase -x 'yarn test' HEAD~3" 'git bisect run yarn test' \
         'cd x && bin/heavy-run.sh -- yarn test && yarn test:e2e' 'echo yarn test | bash' 'grep jest notes | sh' \
         'git log --oneline | grep jest | xargs echo; npx jest' $'cat <<\'EOF\' | python3\nimport os; os.system("npx jest")\nEOF' \
         $'cat > r.sh <<\'EOF\'\nyarn test\nEOF\nR=./r.sh; $R' $'tee -a r.sh <<\'EOF\'\nyarn test\nEOF\nsource r.sh' \
         $'echo "yarn test" > r.sh && sh r.sh' \
         $'cat > b.sh <<\'EOF\'\nnpx jest\nEOF\nchmod +x b.sh; git bisect start HEAD HEAD~3 && git bisect run ./b.sh'; do
  ck "refused: ${c//$'\n'/\\n}" "$(run Bash "$c")" 2
done
ck "the refusal names the rule" "$(grep -c 'every statement with a heavy word must be one heavy-run.sh call' "$T/err")" 1
for c in 'bin/heavy-run.sh --label a -- yarn test' 'git log --oneline -- node_modules/.bin/jest' \
         'git diff HEAD -- node_modules/.bin/jest' \
         "grep -rn 'yarn test' docs" 'echo yarn test' "echo 'yarn test'" 'ls # yarn test' 'cat jest.config.js' \
         'yarn add -D ts-jest @jest/globals' 'bin/heavy-run.sh -- yarn test > log 2>&1' \
         $'bin/heavy-run.sh --label s -- bash <<\'EOF\'\ncd x\nyarn test\nyarn test:e2e\nEOF' \
         'bin/heavy-run.sh --label s -- bash -c "cd x && yarn test && yarn test:e2e"' \
         "sed -n '/yarn test/p' notes.md" 'find . -name "*jest*"' 'rg -n "npx vitest" docs' 'git show HEAD:node_modules/.bin/vitest' \
         "printf '%s\n' 'docker compose up'" 'which google-chrome-stable' 'cat <<< "yarn test"' \
         'git add -- scripts/jest && git commit -m x' 'bin/heavy-run.sh -- yarn test &' \
         'cd x && bin/heavy-run.sh -- google-chrome --headless --dump-dom u' 'cd x && grep -rn jest src | wc -l' \
         'bin/heavy-run.sh -- yarn test:unit && bin/heavy-run.sh -- yarn test:e2e' 'bin/heavy-run.sh -- yarn test 2>&1 | tail -5' \
         $'cat > notes.md <<\'EOF\'\nran yarn test\nEOF\ngit add notes.md && git commit -m notes' \
         $'cat > r.sh <<\'EOF\'\nyarn test\nEOF\nchmod +x r.sh; echo ok'; do
  ck "allowed: ${c//$'\n'/\\n}" "$(run Bash "$c")" 0
done

echo "1e. quoted heavy words and globs in command position"
run_cwd() { # run_cwd <cwd> <command>: as run, with the event's cwd
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[2]},"cwd":sys.argv[1]}))' "$1" "$2" \
    | bash "$G" 2> "$T/err" > /dev/null; echo $?
}
mkdir -p "$T/w/node_modules/.bin" "$T/w2"; : > "$T/w/node_modules/.bin/jest"; : > "$T/w/yarn"; : > "$T/w2/notes.md"
for c in '"yarn" "test"' "ya''rn test" 'y\arn test' "npx je''st" "npx 'jest'" 'yarn t\est' '"npx" "jest" a.test.ts' \
         'cd x && "yarn" test' "echo 'npx jest' > r.sh; bash r.s?" "echo 'npx jest' > r.sh; bash r*" \
         "echo 'npx jest' > r.sh; ./r*" 'ya?n test'; do
  ck "refused: $c" "$(run Bash "$c")" 2
done
ck "refused: a glob program that resolves to a heavy tool (./node_modules/.bin/je?t)" "$(run_cwd "$T/w" './node_modules/.bin/je?t')" 2
ck "refused: a glob program that resolves to a heavy word (ya?n test, a file yarn in the directory)" "$(run_cwd "$T/w" 'ya?n test')" 2
ck "refused: a glob program after a cd (directory not known)" "$(run_cwd "$T/w2" 'cd sub && ./no*')" 2
for c in "echo 'npx jest' > r.sh; ls r*" '[ -f x ] && echo y' 'ls *.md' 'for f in *.ts; do echo $f; done' \
         "git commit -m \"fix: run 'yarn test'\"" 'grep -rn "ya"rn docs' 'echo "yarn" "test"' 'bin/heavy-run.sh -- "yarn" "test"'; do
  ck "allowed: $c" "$(run Bash "$c")" 0
done
ck "allowed: a glob program that resolves to a light file (./no* -> notes.md)" "$(run_cwd "$T/w2" './no*')" 0
ck "allowed: a glob program that matches nothing (bash runs the word as written)" "$(run_cwd "$T/w2" './zz*')" 0
# Stated limit: a file written by the command and read back by a shell through a redirection, or implicitly, is not
# followed. These cells pin that the gate lets them through.
for c in "echo 'npx jest' | tee r.sh >/dev/null; bash < r.sh" "echo 'yarn test' > Makefile; make"; do
  ck "limit (not followed, allowed): $c" "$(run Bash "$c")" 0
done
ck "refused (text piped to a shell): cat r.sh | sh" "$(run Bash "echo 'npx jest' > r.sh; cat r.sh | sh")" 2

echo "1f. a realistic event, a cwd with no heavy word in its path, no raw heavy word in the command"
real() { # real <cwd> <command>: the hook fed a full PreToolUse event, as Claude Code sends it
  python3 -c 'import json,sys; print(json.dumps({"session_id":"6a0e2b1c-0000-4000-8000-000000000001","transcript_path":"/opt/orch/.claude/s.jsonl","cwd":sys.argv[1],"permission_mode":"default","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":sys.argv[2],"description":"Run it"}}))' "$1" "$2" \
    | bash "$G" 2> "$T/err" > /dev/null; echo $?
}
FE="$T/web-app"; mkdir -p "$FE/node_modules/.bin"; : > "$FE/node_modules/.bin/vitest"
# positive controls: each passes a raw-text pre-filter, so each fails if one decides before the lib
for c in './node_modules/.bin/vi*st run' './node_modules/.bin/vit?st run' 'y"a"rn te"st"' '"ya"rn "te"st'; do
  ck "refused (realistic event, cwd $FE): $c" "$(real "$FE" "$c")" 2
done
ck "allowed (realistic event): git status" "$(real "$FE" 'git status')" 0
ck "allowed (realistic event): a light glob program (./node_modules/.bin/vi*w matches nothing)" "$(real "$FE" './node_modules/.bin/vi*w')" 0

echo "1g. fail closed on a program word formed at run time"
for c in "npx je\$'s't" "\$'\\x79arn' test" 'ya$(true)rn test' 'ya`true`rn test' '{yarn,test}' 'npx je{s,}t' \
         'ya${EMPTY}rn test' 'a=yarn; $a test' 'x=ya; ${x}rn test' "bash -c 'ya\$(true)rn test'" "eval '\$a test'" \
         "echo | xargs ya\$'r'n test" 'echo | xargs {yarn,test}' 'if true; then $x test; fi' '(cd x && $y test)' \
         "yarn \$'test'" "docker bu\$'i'ld ." 'R=/x; R=yarn; $R test' 'if c; then R=/x; else R=yarn; fi; $R test' \
         'R=/x/node_modules/.bin; $R/jest' 'a=$(echo yarn); $a test' 'a=yarn; x=$($a test)'; do
  ck "refused: $c" "$(run Bash "$c")" 2
done
ck "refused: a glob program with a \$-prefixed path, cwd known" "$(run_cwd "$T/w" '$PWD/node_modules/.bin/je?t')" 2
ck "the refusal says the word is formed at run time" "$(run Bash 'a=yarn; $b test' >/dev/null; grep -c 'formed at run time' "$T/err")" 1
ck "the refusal says how to rewrite a run-time program word" "$(run Bash '"$lib" --check' >/dev/null; grep -c 'To rewrite: if it is light, write that word literally' "$T/err")" 1
ck "the refusal says how to rewrite a run-time step word" "$(run Bash 'yarn $s' >/dev/null; grep -c 'To rewrite:' "$T/err")" 1
ck "the refusal says how to rewrite an unresolvable glob program" "$(run Bash './node_modules/.bin/vi*st run' >/dev/null; grep -c 'To rewrite: name the program without a glob' "$T/err")" 1
# resolved exactly as bash would: a standalone literal assignment earlier in the command, or the environment
for c in 'R=/x; $R/bin/y' 'X=/x; Y=$X/bin; $Y/run a' 'R=/a; S=$($R/b/stamp); echo $S' 'Q="psql -tA -c"; $Q "select 1"' \
         'ls "$HOME"' 'echo $PATH' "printf '%s\\n' \"\$x\"" 'python3 "$ORCH_HOME/bin/bus-inbox.py" wait x' \
         '$ORCH_HOME/bin/heavy-run.sh --label x -- yarn test' '"$ORCH_HOME"/bin/heavy-run.sh --status' \
         'docker compose -f "$F" ps' 'yarn --cwd "$D" lint' "bash -c 'cd \"\$1\" && ls' _ x" 'x=$(date); echo $x' \
         "sg docker -c 'docker ps'" 'echo {a,b}' '[ -f "$x" ] && cat "$x"' 't0=1; echo "took $(( ($(date +%s)-t0) ))s"' \
         'cd /tmp; f=$(ls node_modules/.bin/jest* 2>/dev/null); echo "$f"'; do
  ck "allowed: $c" "$(ORCH_HOME=/opt/orch run Bash "$c")" 0
done
# each of these runs yarn test (or docker build) through a form the first reading missed
for c in 'X=yarn; f() { $X test; }; f' 'X=yarn; function f { $X test; }; f' 'X=yarn; case x in x) $X test;; esac' \
         'X=yarn; coproc $X test' 'X=yarn; sudo -u foo $X test' 'X=yarn; env -u FOO $X test' 'X=yarn; env -C /tmp $X test' \
         'X=yarn; timeout -s KILL 5 $X test' 'X=yarn; exec -a n $X test' 'X=yarn; env -i $X test' 'X=yarn-test; IFS=-; $X' \
         "X=ls; n=\$'\\x58'; printf -v \$n yarn; \$X test" 'X=ls; declare "$n=yarn"; $X test' "X=yarn; trap '\$X test' EXIT" \
         'X=yarn; trap "$X test" EXIT' $'shopt -s expand_aliases; alias y=yarn\ny test' 'X=build; docker -l debug $X .' \
         'X=test; yarn --network-timeout 100 $X' 'X=test; yarn --foo bar $X' "env -S 'ya\$(true)rn test'" \
         'yarn --network-timeout 100 test' 'yarn --mutex network test' 'npm --loglevel silent test' 'npm --foo bar run test' \
         'yarn workspaces foreach test' 'yarn workspaces foreach -A run test' 'yarn workspaces run test'; do
  ck "refused: ${c//$'\n'/\\n}" "$(run Bash "$c")" 2
done
for c in 'docker run --rm -e FOO=$BAR alpine echo' 'docker run -d --name $N nginx' 'docker exec -it $C bash' \
         'docker compose exec $S sh' 'env -i ls' 'nice -n 5 ls' 'X=; $X -f x' 'npx prettier --check $f' 'yarn add $PKG' \
         'f() { ls; }; f' 'case $x in a) echo a;; esac' 'shopt expand_aliases'; do
  ck "allowed (no false refusal): $c" "$(run Bash "$c")" 0
done
# Stated cost: a program word that cannot be resolved is refused even when it is light.
for c in '"$lib" --check' '${PYTHON:-python3} x.py' 'bash -c "$cmd"' 'for sh in bash dash; do $sh x.sh; done' \
         'R=/x cmd; $R/y' '$UNSET_TOOL_DIR/run.sh'; do
  ck "cost (refused, light but unresolvable): $c" "$(run Bash "$c")" 2
done

echo "1h. continuations, command text handed to a shell, functions, text programs"
NL=$'\n'
for c in "npx j\\${NL}est" "yarn te\\${NL}st" "\"ya\\${NL}rn\" test" "echo hi; ya\\${NL}rn test" \
         'bash -c "$(echo npx jest)"' 'eval "$(echo npx jest)"' 'eval $(echo npx jest)' 'bash <<< "$(echo npx jest)"' \
         'bash <(echo npx jest)' 'source <(echo npx jest)' '. <(echo npx jest)' \
         "cat <<EOF${NL}\$(npx jest)${NL}EOF" "cat <<EOF${NL}\`npx jest\`${NL}EOF" \
         "bash <<EOF${NL}ya\$'r'n test${NL}EOF" "bash <<'EOF'${NL}ya\$'r'n test${NL}EOF" "cat <<'EOF' | bash${NL}ya\$'r'n test${NL}EOF" \
         't() { "$@"; }; t npx jest' 'X=yarn; t() { "$@"; }; t $X test' "bash -c '\"\$@\"' _ npx jest" \
         "sed -i 's/x/npx jest/' r.sh; bash r.sh" "python3 -c 'import os; os.system(\"npx jest\")'" \
         'gh pr comment 1 --body "$(npx jest)"' 'echo npx jest | bash' 'bash node_modules/.bin/jest -n' \
         "sed -i --expression='1e npx jest' f" 'npm --prefix ls test'; do
  ck "refused: ${c//$NL/\\n}" "$(run Bash "$c")" 2
done
ck "the refusal for text handed to a shell says how to rewrite" "$(run Bash 'eval $(echo npx jest)' >/dev/null; grep -c 'To rewrite: write the command itself' "$T/err")" 1
for c in "L=/tmp/q; LL=\$L bash -c 'exec 9>\"\$LL\"; sleep 0.1'" 't() { "$@" >/dev/null; }; t ls' \
         "python3 bin/bus-send.py --to x --text 'npx jest failed'" "python3 /x/send.py --to o --text 'run yarn test please'" \
         "gh pr comment 1 --body 'please run yarn test'" "gh issue comment 2 --body 'npx jest fails'" \
         "gh pr create --title 'Add jest tests' --body x" "git commit -m 'run npx jest in CI'" 'pgrep -f vitest' \
         'npm ls jest' "sed -i 's/jest/vitest/' package.json" 'mkdir -p tests/vitest' 'bash -n node_modules/.bin/jest' \
         "cat <<'EOF'${NL}\$(npx jest)${NL}EOF" "cat <<EOF${NL}\\\$(npx jest)${NL}EOF" "bash -c 'diff <(ls a) <(ls b)'" \
         "echo x \\${NL}  y" 'q(){ bin/db-query.sh --ro p --sql "$1" --db x | grep -E ERROR; }; q "select 1 from t"' \
         'q(){ bin/db-query.sh --ro $1 --sql "$2"; }; for env in stage prod; do q $env "select 1"; done'; do
  ck "allowed: ${c//$NL/\\n}" "$(run Bash "$c")" 0
done

echo "1i. continuations after comments, heredoc openers, redirects in launchers, function calls, backquotes in"
echo "    double quotes, sed flags, pager variables, text piped to a shell, and their false refusals"
ck "refused: echo a\\\\\\nyarn test" "$(run Bash $'echo a\\\\\nyarn test')" 2
ck "refused: git log \\\\\\n jest" "$(run Bash $'git log \\\\\n jest')" 2
ck "refused: echo ok # note \\\\nyarn test" "$(run Bash $'echo ok # note \\\nyarn test')" 2
ck "refused: echo a # x\\\\nyarn test" "$(run Bash $'echo a # x\\\nyarn test')" 2
ck "refused: bash <<EOF && echo\\nyarn test\\nEOF" "$(run Bash $'bash <<EOF && echo\nyarn test\nEOF')" 2
ck "refused: bash <<EOF; echo done\\nyarn test\\nEOF" "$(run Bash $'bash <<EOF; echo done\nyarn test\nEOF')" 2
ck "refused: bash -x <<EOF 2>&1 | tail\\nyarn test\\nEOF" "$(run Bash $'bash -x <<EOF 2>&1 | tail\nyarn test\nEOF')" 2
ck "refused: cat <<EOF | bash && echo\\nyarn test\\nEOF" "$(run Bash $'cat <<EOF | bash && echo\nyarn test\nEOF')" 2
ck "refused: cat <<EOF | bash | tail\\nya\$'r'n test\\nEOF" "$(run Bash $'cat <<EOF | bash | tail\nya$\'r\'n test\nEOF')" 2
ck "refused: yarn 2>&1 test" "$(run Bash 'yarn 2>&1 test')" 2
ck "refused: yarn >x test" "$(run Bash 'yarn >x test')" 2
ck "refused: npm run >x test" "$(run Bash 'npm run >x test')" 2
ck "refused: docker >o build ." "$(run Bash 'docker >o build .')" 2
ck "refused: time yarn 2>&1 test" "$(run Bash 'time yarn 2>&1 test')" 2
ck "refused: bash -c 'yarn 2>&1 test'" "$(run Bash "bash -c 'yarn 2>&1 test'")" 2
ck "refused: f() { \$1 test; }; f yarn" "$(run Bash 'f() { $1 test; }; f yarn')" 2
ck "refused: f() { \"\$1\" test; }; f yarn" "$(run Bash 'f() { "$1" test; }; f yarn')" 2
ck "refused: f() { \"\$@\" test; }; f yarn" "$(run Bash 'f() { "$@" test; }; f yarn')" 2
ck "refused: f() { \$1 test; }; g() { f yarn; }; g" "$(run Bash 'f() { $1 test; }; g() { f yarn; }; g')" 2
ck "refused: f() { \$2 test; }; f x yarn" "$(run Bash 'f() { $2 test; }; f x yarn')" 2
ck "refused: f() { env \$1 test; }; f yarn" "$(run Bash 'f() { env $1 test; }; f yarn')" 2
ck "refused: gh pr comment 5 --body \"x \`yarn test\` y\"" "$(run Bash 'gh pr comment 5 --body "x `yarn test` y"')" 2
ck "refused: git commit -m \"x \`yarn test\`\"" "$(run Bash 'git commit -m "x `yarn test`"')" 2
ck "refused: echo \"x \`yarn test\`\"" "$(run Bash 'echo "x `yarn test`"')" 2
ck "refused: sed -i 's/.*/yarn test/ge' f" "$(run Bash "sed -i 's/.*/yarn test/ge' f")" 2
ck "refused: sed -i 's|a|yarn test|ge' f" "$(run Bash "sed -i 's|a|yarn test|ge' f")" 2
ck "refused: GH_PAGER='yarn test' gh pr view 1" "$(run Bash "GH_PAGER='yarn test' gh pr view 1")" 2
ck "refused: bash <<< \"\$C\"" "$(run Bash 'bash <<< "$C"')" 2
ck "refused: printf 'ya%s test' rn | bash" "$(run Bash "printf 'ya%s test' rn | bash")" 2
ck "refused: echo \"\$C\" | bash" "$(run Bash 'echo "$C" | bash')" 2
ck "allowed: while pgrep -f jest >/dev/null; do sleep 5; done" "$(run Bash 'while pgrep -f jest >/dev/null; do sleep 5; done')" 0
ck "allowed: if pgrep -f 'yarn test' >/dev/null; then echo busy; fi" "$(run Bash "if pgrep -f 'yarn test' >/dev/null; then echo busy; fi")" 0
ck "allowed: sed -i -e 's/jest//' f" "$(run Bash "sed -i -e 's/jest//' f")" 0
ck "allowed: sed -i 's/e/E/' bin/jest" "$(run Bash "sed -i 's/e/E/' bin/jest")" 0
ck "allowed: sed -i 's/jest/vitest/g' package.json" "$(run Bash "sed -i 's/jest/vitest/g' package.json")" 0
ck "allowed: git commit -m \"\$(cat <<'EOF' ... \`yarn test\` ... EOF )\"" "$(run Bash $'git commit -m "$(cat <<\'EOF\'\nrun `yarn test` now\nEOF\n)"')" 0
ck "allowed: gh pr comment 1 --body-file - <<'EOF' ... \`yarn test\` ... EOF" "$(run Bash $'gh pr comment 1 --body-file - <<\'EOF\'\nrun `yarn test`\nEOF')" 0
ck "allowed: q(){ bin/db-query.sh --ro p --sql \"\$1\" --db x | grep -E ERROR; }; q 'select 1 from t'" "$(run Bash 'q(){ bin/db-query.sh --ro p --sql "$1" --db x | grep -E ERROR; }; q "select 1 from t"')" 0
ck "allowed: q(){ bin/db-query.sh --ro \$1 --sql \"\$2\"; }; for env in stage prod; do q \$env 'select 1'; done" "$(run Bash 'q(){ bin/db-query.sh --ro $1 --sql "$2"; }; for env in stage prod; do q $env "select 1"; done')" 0
ck "allowed: t() { \"\$@\" >/dev/null; }; t ls" "$(run Bash 't() { "$@" >/dev/null; }; t ls')" 0
ck "allowed: echo 'a\\\\\\nb' (a continuation inside single quotes is text)" "$(run Bash $'echo \'a\\\nb\'')" 0
ck "allowed: cat <<'EOF' | bash\\nls\\nEOF" "$(run Bash $'cat <<\'EOF\' | bash\nls\nEOF')" 0
ck "allowed: python3 /x/bus-send.py peer \"npx jest finished\"" "$(run Bash 'python3 /x/bus-send.py peer "npx jest finished"')" 0

echo "1j. bash -n only as \`bash -n <file>\`; a pipe into a shell is excused only after \`cat <<EOF\`"
for c in 'bash -n +n node_modules/.bin/jest' 'bash -n -i node_modules/.bin/jest' 'bash -no posix node_modules/.bin/jest' \
         $'printf \'ya%s test\' rn <<EOF | bash\nx\nEOF' $'cat f <<EOF | bash\nls\nEOF'; do
  ck "refused: ${c//$'\n'/\\n}" "$(run Bash "$c")" 2
done
ck "allowed: cat <<'EOF' | bash with a light body" "$(run Bash $'cat <<\'EOF\' | bash\nls\nEOF')" 0

echo "2b. data heredocs (text in a body that is data) and --help / --version"
fx="$repo/bin/tests/fixtures/gate-heavy-run-data-heredocs.json"
ck "the fixture has the 18 cells" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$fx")" 18
i=0; bad=""
while IFS= read -r -d '' c; do
  i=$((i+1)); [ "$(run Bash "$c")" = 0 ] || bad="$bad $i"
done < <(python3 -c 'import json,sys; sys.stdout.write("".join(c + "\0" for c in json.load(open(sys.argv[1]))))' "$fx")
# 1-14 are read-only statements writing notes or commit messages; 15-18 are python heredoc edit scripts, refused
ck "the 18 data-heredoc cells: 14 allowed, the 4 python heredocs refused (15-18)" "$bad" " 15 16 17 18"
for c in 'npx jest --help' 'npx vitest --help 2>&1 | head -5' 'npx jest --version' 'docker build --help' \
         'npx playwright --version' $'cat > evidence.md <<\'EOF\'\nran npx jest\nEOF' \
         $'tee -a notes.md <<EOF\nyarn test\nEOF' $'git commit -q -F - <<\'MSG\'\nfix: npx jest now passes\nMSG'; do
  ck "allowed: ${c//$'\n'/\\n}" "$(run Bash "$c")" 0
done

echo "2. through the runner, or not heavy: allowed"
for c in '$ORCH_HOME/bin/heavy-run.sh --label "be suite" -- yarn test' \
         '/opt/orch/bin/heavy-run.sh -- npx jest a.test.ts' \
         'bin/heavy-run.sh -- bash -c "cd x && google-chrome --headless --dump-dom u"' \
         'grep -rn jest package.json' 'cat jest.config.ts' 'git log --grep test' 'yarn tsc --noEmit' \
         'bash bin/tests/heavy-run.test.sh' 'echo "run yarn test later"' 'ls node_modules/.bin/jest' \
         'docker ps' 'which google-chrome-stable' 'sed -n 1,5p test/chrome.md' \
         'bin/heavy-run.sh --label x -- bash -c "yarn test"' \
         'bin/heavy-run.sh -- systemd-run --user --scope -p MemoryMax=4G -- yarn test' 'git diff -- test/x.ts' "git commit -m 'run yarn test in CI'"; do
  ck "allowed: $c" "$(run Bash "$c")" 0
done
ck "another tool: allowed" "$(run Read 'yarn test')" 0

echo "3. the config the gate reads: HEAVY_RUN_CONF, else \$DEPLOY_DIR/heavy-runs.conf (default local/), else config/"
mkdir -p "$T/c/bin/hooks" "$T/c/bin/lib" "$T/c/config" "$T/c/local" "$T/c/site"
cp "$G" "$T/c/bin/hooks/gate-heavy-run.sh"; cp "$repo/bin/lib/gate_heavy_run.py" "$T/c/bin/lib/"
printf 'heavy: shipwide\n' > "$T/c/config/heavy-runs.conf"
printf 'heavy: localwide\n' > "$T/c/local/heavy-runs.conf"
printf 'heavy: sitewide\n' > "$T/c/site/heavy-runs.conf"
printf 'heavy: envwide\n' > "$T/c/env.conf"
crun() { # crun <command> [VAR=value ...]: the copied hook, HEAVY_RUN_CONF unset unless given
  local c="$1"; shift
  python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$c" \
    | env -u HEAVY_RUN_CONF -u DEPLOY_DIR "$@" bash "$T/c/bin/hooks/gate-heavy-run.sh" 2> "$T/err" > /dev/null; echo $?
}
ck "local/heavy-runs.conf when readable" "$(crun localwide) $(crun shipwide) $(grep -c "($T/c/local/heavy-runs.conf)" <<<"$(crun localwide >/dev/null; cat "$T/err")")" "2 0 1"
ck "DEPLOY_DIR=site: site/heavy-runs.conf" "$(crun sitewide DEPLOY_DIR=site) $(crun localwide DEPLOY_DIR=site)" "2 0"
ck "DEPLOY_DIR without the file: config/heavy-runs.conf" "$(crun shipwide DEPLOY_DIR=none) $(crun localwide DEPLOY_DIR=none)" "2 0"
ck "HEAVY_RUN_CONF wins" "$(crun envwide HEAVY_RUN_CONF="$T/c/env.conf") $(crun localwide HEAVY_RUN_CONF="$T/c/env.conf")" "2 0"

echo "4. failure modes"
mkdir -p "$T/g/hooks" "$T/g/lib"; cp "$G" "$T/g/hooks/gate-heavy-run.sh"
ev() { python3 -c 'import json; print(json.dumps({"tool_name":"Bash","tool_input":{"command":"yarn test"}}))'; }
ck "missing lib: fail open" "$(ev | bash "$T/g/hooks/gate-heavy-run.sh" 2>/dev/null; echo $?)" 0
ck "missing lib: logged in \$TEAM_DIR/health/heavy-run-gate.log" "$(grep -c 'fail open' "$TEAM_DIR/health/heavy-run-gate.log")" 1
ck "missing lib, no TEAM_DIR: logged in \$HOME/.cache/claude-gates/heavy-run-gate.log" \
   "$(ev | env -u TEAM_DIR HOME="$T/home" bash "$T/g/hooks/gate-heavy-run.sh" 2>/dev/null; echo "$? $(grep -c 'fail open' "$T/home/.cache/claude-gates/heavy-run-gate.log")")" "0 1"
printf 'import time\ntime.sleep(30)\n' > "$T/g/lib/gate_heavy_run.py"
ck "a stopped lib (timeout): refused" "$(ev | GATE_PY_TIMEOUT=1 bash "$T/g/hooks/gate-heavy-run.sh" 2>/dev/null; echo $?)" 2
ck "...naming the form to use" "$(ev | GATE_PY_TIMEOUT=1 bash "$T/g/hooks/gate-heavy-run.sh" 2>&1 >/dev/null | grep -cF "heavy-run.sh --label '<what>' -- <command>")" 1
printf 'raise SystemExit(3)\n' > "$T/g/lib/gate_heavy_run.py"
ck "a crashing lib: fail open" "$(ev | bash "$T/g/hooks/gate-heavy-run.sh" 2>/dev/null; echo $?)" 0
printf 'import sys\nsys.stderr.write("something else\\n"); raise SystemExit(2)\n' > "$T/g/lib/gate_heavy_run.py"
ck "a lib exit 2 without the refusal text: fail open (an exit 2 is a refusal only with its text)" "$(ev | bash "$T/g/hooks/gate-heavy-run.sh" 2>/dev/null; echo $?)" 0
ck "malformed payload: allowed" "$(printf 'not json' | bash "$G" 2>/dev/null; echo $?)" 0

printf '\ngate-heavy-run: %d checks, %s\n' "$n" "$([ "$fail" = 0 ] && echo 'all ok' || echo 'FAILURES above')"
exit "$fail"
