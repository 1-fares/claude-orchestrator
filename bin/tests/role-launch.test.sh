#!/usr/bin/env bash
# role-launch.test.sh: bin/lib/role-launch.sh and bin/lib/mcp_roles.py, and the start_one launch they feed.
#   1. .env and .args parsing: KEY=VALUE validation, quotes, keys the launcher owns, $ORCH_HOME expansion.
#   2. the role core: written under $TEAM_DIR/role-core, oversize and missing files named in the start prompt,
#      ROLE_LAUNCH=off.
#   3. the MCP set: only the listed servers, file 0600 in a 0700 dir, a role alone loads none, an unlisted role keeps
#      the default set, a write failure gives the empty set (never the default), user scope wins over project scope.
#   4. the flags as a shell parses them: argument order, and a core holding $$, ${HOME} and $(...) reaches claude as
#      written.
#   5. start_one end to end with a fake tmux and a stub claude: TEAM_ROLE and the .env value in the environment, the
#      role file as --append-system-prompt, the short start prompt last.
# Hermetic: fixtures under one literal scratch path; no tmux server, no claude, no bus.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
S=/tmp/role-launch-test
rm -rf /tmp/role-launch-test
mkdir -p /tmp/role-launch-test/launch /tmp/role-launch-test/team /tmp/role-launch-test/roles
trap 'rm -rf /tmp/role-launch-test' EXIT
fail=0; n=0
ok() { n=$((n+1)); printf '  ok   %s\n' "$1"; }
bad() { n=$((n+1)); fail=1; printf '  FAIL %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; return 0; }
ck() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "got [$2], want [$3]"; fi; }

export TEAM_DIR="$S/team" ORCH_HOME="/opt/engine"
export RL_LAUNCH_DIR="$S/launch" RL_MCP_CONF="$S/mcp-roles.conf" RL_CLAUDE_JSON="$S/claude.json"
unset ROLE_LAUNCH DEPLOY_DIR
# shellcheck source=bin/lib/role-launch.sh
. "$repo/bin/lib/role-launch.sh"

echo "1. .env and .args"
cat > "$S/launch/impl.env" <<'EOF'
# comment
FOO=bar
export QUOTED="a b"
SINGLE='c d'
WHERE=$ORCH_HOME/x
not a pair
TEAM_ROLE=other
PATH=/nope
EOF
pairs="$(role_launch_env_pairs impl 2>"$S/env.err")"
ck "valid pairs, quotes removed, \$ORCH_HOME expanded" "$pairs" "$(printf 'FOO=bar\nQUOTED=a b\nSINGLE=c d\nWHERE=/opt/engine/x')"
grep -q 'is not KEY=VALUE' "$S/env.err" && grep -q 'sets TEAM_ROLE, which the launcher owns' "$S/env.err" &&
  grep -q 'sets PATH' "$S/env.err" && ok "malformed lines and owned keys are skipped with a line on stderr" || bad "env stderr" "$(cat "$S/env.err")"
printf '  # comment\n\n  --add-dir  \n${ORCH_HOME}/extra\n' > "$S/launch/impl.args"
ck "args: one per line, trimmed, comments skipped, \${ORCH_HOME} expanded" "$(role_launch_args_lines impl)" "$(printf -- '--add-dir\n/opt/engine/extra')"
ck "no files: nothing" "$(role_launch_env_pairs none; role_launch_args_lines none)" ""
ex="$(role_launch_exports impl 2>/dev/null)"
case "$ex" in " && export TEAM_ROLE=impl && export FOO=bar && export QUOTED=a\\ b"*) ok "exports start with TEAM_ROLE, then the .env pairs" ;; *) bad "exports" "$ex" ;; esac

echo "2. the role core"
printf '# Role: impl\nrule one\n' > "$S/roles/impl.md"
printf '' > "$S/mcp-roles.conf"
role_launch_prepare impl "$S/roles/impl.md" 2>/dev/null
ck "state ok, core passed" "$RL_CORE_STATE $RL_CORE" "ok $TEAM_DIR/role-core/impl.md"
ck "the core is the role file under a one-line header" "$(cat "$TEAM_DIR/role-core/impl.md")" "$(printf '<!-- role core for impl: %s -->\n# Role: impl\nrule one' "$S/roles/impl.md")"
ck "the start prompt says the rules are in the system prompt" "$(role_launch_prompt_note "$S/roles/impl.md")" "Your role rules are in your system prompt."
ROLE_CORE_MAX_BYTES=10 role_launch_prepare impl "$S/roles/impl.md" 2>"$S/over.err"
ck "oversize: not passed, file kept" "$RL_CORE_STATE|$RL_CORE|$RL_CORE_FILE" "oversize||$TEAM_DIR/role-core/impl.md"
case "$(role_launch_prompt_note x)" in *"NOT in your system prompt (too large): read $TEAM_DIR/role-core/impl.md"*) ok "oversize: the start prompt names the file" ;; *) bad "oversize note" ;; esac
role_launch_prepare impl "$S/roles/missing.md" 2>/dev/null
ck "missing role file: empty, no core" "$RL_CORE_STATE|$RL_CORE" "empty|"
case "$(role_launch_prompt_note "$S/roles/missing.md")" in *"NOT in your system prompt: read $S/roles/missing.md"*) ok "missing: the start prompt names the role file" ;; *) bad "missing note" ;; esac
printf 'impl srv1\n' > "$S/mcp-roles.conf"
ROLE_LAUNCH=off role_launch_prepare impl "$S/roles/impl.md" 2>/dev/null
ck "ROLE_LAUNCH=off: no core, no MCP" "$RL_CORE_STATE|$RL_CORE|$RL_MCP" "off||"

echo "3. the MCP set"
cat > "$S/claude.json" <<'EOF'
{"mcpServers": {"srv1": {"command": "a", "env": {"TOKEN": "x"}}, "srv2": {"type": "http", "url": "http://127.0.0.1:1/"}},
 "projects": {"/w": {"mcpServers": {"srv1": {"command": "project-copy"}, "proj": {"command": "p"}}}}}
EOF
printf '# map\nimpl srv1 srv-missing\nquiet\nwproj srv1 proj\n' > "$S/mcp-roles.conf"
role_launch_prepare impl "$S/roles/impl.md" 2>"$S/mcp.err"
ck "listed role: the file is the MCP config" "$RL_MCP" "$TEAM_DIR/mcp/impl.json"
ck "only the listed servers that exist" "$(python3 "$repo/bin/lib/mcp_roles.py" names --file "$TEAM_DIR/mcp/impl.json")" "srv1"
grep -q 'server srv-missing is not defined' "$S/mcp.err" && ok "a listed server that is not defined is named on stderr" || bad "missing server line"
ck "file mode 0600, dir 0700" "$(stat -c %a "$TEAM_DIR/mcp/impl.json") $(stat -c %a "$TEAM_DIR/mcp")" "600 700"
role_launch_prepare quiet "$S/roles/impl.md" 2>/dev/null
ck "a role alone on its line loads no server" "$(python3 "$repo/bin/lib/mcp_roles.py" names --file "$RL_MCP")" ""
role_launch_prepare unlisted "$S/roles/impl.md" 2>/dev/null
ck "an unlisted role keeps the default set (no MCP flags)" "$RL_MCP" ""
role_launch_prepare wproj "$S/roles/impl.md" /w 2>/dev/null
ck "project servers are found; user scope wins for the same name" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["mcpServers"]; print(sorted(d), d["srv1"]["command"])' "$RL_MCP")" "['proj', 'srv1'] a"
mv "$TEAM_DIR/mcp" "$TEAM_DIR/mcp.moved"; printf 'x' > "$TEAM_DIR/mcp"
role_launch_prepare impl "$S/roles/impl.md" 2>"$S/fail.err"
ck "write failure: the empty set, never the default" "$RL_MCP" "$RL_EMPTY_MCP"
grep -q 'starts with NO MCP server' "$S/fail.err" && ok "write failure is said on stderr" || bad "write failure line"
mv -f /tmp/role-launch-test/team/mcp /tmp/role-launch-test/mcp-file-aside
mv /tmp/role-launch-test/team/mcp.moved /tmp/role-launch-test/team/mcp
printf 'impl srv1\n' > "$S/mcp-roles.conf"; printf '{broken' > "$S/claude.json"
role_launch_prepare impl "$S/roles/impl.md" 2>/dev/null
ck "unreadable ~/.claude.json: the empty set" "$RL_MCP" "$RL_EMPTY_MCP"

echo "4. the flags as a shell reads them"
printf 'core $$ and ${HOME} and $(id -u) and "quotes"\n' > "$S/roles/odd.md"
printf '' > "$S/mcp-roles.conf"; printf 'odd srv1\n' > "$S/mcp-roles.conf"
printf '{"mcpServers": {"srv1": {"command": "a"}}}' > "$S/claude.json"
printf -- '--add-dir\n$ORCH_HOME/x\n' > "$S/launch/odd.args"
role_launch_prepare odd "$S/roles/odd.md" 2>/dev/null
fl="$(role_launch_flags odd)"
mapfile -d '' -t argv < <(bash -c "printf '%s\0' $fl")
ck "order: .args, --mcp-config <file> --strict-mcp-config, --append-system-prompt <core>" \
  "${argv[0]}|${argv[1]}|${argv[2]}|${argv[3]}|${argv[4]}|${argv[5]}" \
  "--add-dir|/opt/engine/x|--mcp-config|$TEAM_DIR/mcp/odd.json|--strict-mcp-config|--append-system-prompt"
ck "the core reaches claude as written (\$\$, \${HOME}, \$(...) untouched)" "${argv[6]}" "$(cat "$TEAM_DIR/role-core/odd.md")"
ck "the launch text carries \$(cat <file>), not the core" "$(grep -c 'core \$\$' <<<"$fl")" 0
role_launch_argv odd
ck "role_launch_argv gives the same arguments" "$(printf '%s|' "${RL_ARGV[@]}")" "$(printf '%s|' "${argv[@]}")"

echo "5. start_one end to end (fake tmux, stub claude)"
cat > "$S/claude-stub" <<'EOF'
#!/usr/bin/env bash
printf '%s\0' "$@" > /tmp/role-launch-test/argv
printf 'TEAM_ROLE=%s FOO=%s\n' "${TEAM_ROLE:-}" "${FOO:-}" > /tmp/role-launch-test/env
EOF
chmod +x "$S/claude-stub"
mkdir -p "$S/eng/roles" "$S/eng/config/role-launch" "$S/eng/bin/lib"
printf '# Role: implementer\nrule ${HOME} $$\n' > "$S/eng/roles/implementer.md"
printf 'FOO=from-env-file\n' > "$S/eng/config/role-launch/implementer1.env"
printf '' > "$S/eng/config/mcp-roles.conf"
# The launch goes through bin/role-cap-exec.sh (memory cap); off here, so it execs the stub directly.
mkdir -p "$S/eng/bin"; cp "$repo/bin/role-cap-exec.sh" "$S/eng/bin/"
printf 'ROLE_TOOL_MEMORY_LIMIT=off\n' > "$S/eng/config/memory-cap.conf"
(
  unset RL_LAUNCH_DIR RL_MCP_CONF RL_CLAUDE_JSON RL_REPO
  export TEAM_DIR="$S/team5"; mkdir -p "$TEAM_DIR"
  tmux() {
    case "$1" in
      new-window|new-session) local last="${*: -1}"; eval "bash -c ${last#bash -lc }" >/dev/null 2>&1; echo "4242 @9" ;;
      *) return 1 ;;
    esac
  }
  proc_pid_is_run_claude() { return 1; }
  # shellcheck source=bin/lib/team-spawn.sh
  . "$repo/bin/lib/team-spawn.sh"
  RL_REPO="$S/eng"; repo="$S/eng"
  workdir_abs="$S/eng"; goal_abs="$S/goal.md"; session=s; flags="--dangerously-skip-permissions"
  TEAM_ROLE_CMD="$S/claude-stub" start_one implementer1 > "$S/start.out" 2>&1
)
mapfile -d '' -t sa < /tmp/role-launch-test/argv 2>/dev/null
ck "the role's environment holds TEAM_ROLE and its .env value" "$(cat /tmp/role-launch-test/env 2>/dev/null)" "TEAM_ROLE=implementer1 FOO=from-env-file"
i=-1; for k in "${!sa[@]}"; do [ "${sa[$k]}" = --append-system-prompt ] && i=$k; done
if [ "$i" -ge 0 ]; then
  ck "the role file is the appended system prompt, \${HOME} and \$\$ untouched" "${sa[$((i+1))]}" "$(printf '<!-- role core for implementer1: %s -->\n# Role: implementer\nrule ${HOME} $$' "$S/eng/roles/implementer.md")"
else bad "--append-system-prompt missing from argv" "$(printf '%s|' "${sa[@]}")"; fi
last="${sa[$((${#sa[@]}-1))]:-}"
case "$last" in 'You are "implementer1" on an orchestrated Claude Code team. Your role rules are in your system prompt.'*) ok "the start prompt is last and says where the rules are" ;; *) bad "start prompt" "${last:0:200}" ;; esac
[ "${#last}" -lt 1500 ] && ok "the start prompt is short (${#last} bytes)" || bad "start prompt size ${#last}"
grep -q 'implementer1: role core ok, MCP default set' "$S/start.out" && ok "start_one reports the core and MCP state" || bad "start_one output" "$(cat "$S/start.out")"
grep -q "UNCAPPED: limit 'off'" "$S/team5/health/memory-cap/implementer1.status" 2>/dev/null &&
  ok "the launch went through bin/role-cap-exec.sh (its record is there)" || bad "role-cap-exec record missing"

echo "role-launch.test: $n checks, $([ "$fail" = 0 ] && echo all passed || echo FAILURES)"
exit "$fail"
