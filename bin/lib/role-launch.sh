# shellcheck shell=bash
# role-launch.sh: per-role launch arguments and environment. Sourced by bin/lib/team-spawn.sh (every worker role),
# bin/start-orchestrator.sh and bin/communicator.sh.
#
# For a role R, a launch gets:
#   - TEAM_ROLE=R exported, plus the KEY=VALUE lines of role-launch/R.env (for R only);
#   - the role core (R's role file, copied to $TEAM_DIR/role-core/R.md) as --append-system-prompt. Text given this way
#     stays in force after /clear and after compaction (measured on Claude Code 2.1.336), so a cleared or compacted
#     role keeps its rules without reading a file, and the start prompt only has to join the bus and name the brief;
#   - --mcp-config $TEAM_DIR/mcp/R.json --strict-mcp-config when mcp-roles.conf lists R: only the servers named
#     there, copied from ~/.claude.json at launch (definitions can hold credentials, so they are never committed; the
#     file is 0600 in a 0700 directory). --strict-mcp-config also drops the claude.ai account connectors; plugin MCP
#     servers stay (measured on 2.1.336);
#   - the lines of role-launch/R.args as extra claude arguments, one argument per line, $ORCH_HOME expanded (for
#     example --plugin-dir and $ORCH_HOME/plugins/team-bus on two lines: the bus follower, docs/BUS-INBOX.md).
#
# Where the files are: each name is looked up in the deployment's directory, $ORCH_HOME/${DEPLOY_DIR:-local}/, then in
# $ORCH_HOME/config/ (the way the outbound gates resolve theirs). config/mcp-roles.conf lists no role, so a clone
# without a deployment directory keeps the default MCP set for every role.
#
# A single argument is limited to 131072 bytes by the kernel (MAX_ARG_STRLEN): a core over ROLE_CORE_MAX_BYTES is not
# passed, and role_launch_prompt_note tells the role to read the file instead. The tmux launch string never carries the
# core text itself (tmux limits a command to about 16 KB): it carries "$(cat <file>)", which the pane's shell expands.
# If the MCP file cannot be written for a listed role, the role starts with no MCP server (an empty --mcp-config),
# never with the full default set: an error must not hand a role back the servers it was meant to lose.
# Off switch: ROLE_LAUNCH=off in the launcher's environment (no core, no MCP flags; TEAM_ROLE, .env and .args stay).
# Seams (tests): RL_REPO, RL_CLAUDE_JSON, RL_MCP_CONF, RL_LAUNCH_DIR, ROLE_CORE_MAX_BYTES.

_RL_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RL_REPO="${RL_REPO:-$(cd "$_RL_LIB/../.." && pwd)}"
ROLE_CORE_MAX_BYTES="${ROLE_CORE_MAX_BYTES:-126000}"
RL_EMPTY_MCP='{"mcpServers":{}}'

_rl_log() { printf 'role-launch: %s\n' "$*" >&2; }

# role_launch_conf <name>: the path of a config file, deployment directory first, then config/ (printed even when
# neither exists: the config/ path, so a caller reports a path that means something).
role_launch_conf() {
  local d="$RL_REPO/${DEPLOY_DIR:-local}/$1"
  if [ -e "$d" ]; then printf '%s' "$d"; else printf '%s' "$RL_REPO/config/$1"; fi
}

# _rl_file <role> <ext>: the role's .env or .args file, or "" when there is none.
_rl_file() {
  local f
  if [ -n "${RL_LAUNCH_DIR:-}" ]; then f="$RL_LAUNCH_DIR/$1.$2"
  else f="$(role_launch_conf "role-launch/$1.$2")"; fi
  [ -r "$f" ] && printf '%s' "$f"
  return 0
}

# _rl_expand <text>: $ORCH_HOME and ${ORCH_HOME} replaced by the engine path; nothing else is expanded.
_rl_expand() {
  local s="$1" h="${ORCH_HOME:-$RL_REPO}"
  s="${s//\$\{ORCH_HOME\}/$h}"
  s="${s//\$ORCH_HOME/$h}"
  printf '%s' "$s"
}

# role_launch_env_pairs <role>: the role's .env lines as validated KEY=VALUE, one per line (value unquoted, $ORCH_HOME
# expanded). Malformed lines and the keys the launcher owns are skipped with a line on stderr.
role_launch_env_pairs() {
  local f k v line n=0
  f="$(_rl_file "$1" env)"
  [ -n "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line%$'\r'}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#export }"
    if [[ ! "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
      _rl_log "$1: $f:$n is not KEY=VALUE, skipped"; continue
    fi
    k="${BASH_REMATCH[1]}"; v="${BASH_REMATCH[2]}"
    case "$k" in
      TEAM_ROLE|ORCH_HOME|TEAM_DIR|TEAM_RUN_ID|INTER_SESSION_PORT|PATH|HOME)
        _rl_log "$1: $f:$n sets $k, which the launcher owns; skipped"; continue ;;
    esac
    if [[ "$v" =~ ^\"(.*)\"$ ]] || [[ "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
    printf '%s=%s\n' "$k" "$(_rl_expand "$v")"
  done < "$f"
}

# role_launch_args_lines <role>: the role's .args lines, one argument per line, $ORCH_HOME expanded.
role_launch_args_lines() {
  local f line
  f="$(_rl_file "$1" args)"
  [ -n "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    printf '%s\n' "$(_rl_expand "$line")"
  done < "$f"
}

# role_launch_prepare <role> <role file> [<workdir>]: write the role core and the MCP file under $TEAM_DIR. Sets
#   RL_CORE        the core file to append ("" when none is passed)
#   RL_CORE_FILE   the core file written (also when too large)
#   RL_CORE_STATE  ok | oversize | empty | off
#   RL_MCP         the MCP config: a file, the empty-config JSON text, or "" (role not listed: default MCP set)
# Always returns 0: every failure degrades to a launch the start prompt can still explain.
role_launch_prepare() {
  local role="$1" rolefile="$2" workdir="${3:-}" d f n rc mf
  RL_CORE=""; RL_CORE_FILE=""; RL_CORE_STATE=empty; RL_MCP=""
  if [ "${ROLE_LAUNCH:-on}" = off ]; then
    RL_CORE_STATE=off; _rl_log "$role: ROLE_LAUNCH=off: no role core, no MCP flags"; return 0
  fi
  d="$TEAM_DIR/role-core"
  if [ ! -s "$rolefile" ]; then
    _rl_log "$role: role file $rolefile missing or empty: no role core"
  elif mkdir -p "$d" 2>/dev/null; then
    f="$d/$role.md"
    # Written to a temporary name and renamed, so a role starting at the same moment never reads half a core.
    if { printf '<!-- role core for %s: %s -->\n' "$role" "$rolefile"; cat "$rolefile"; } > "$f.tmp.$$" 2>/dev/null &&
       mv -f "$f.tmp.$$" "$f"; then
      n=$(wc -c < "$f" 2>/dev/null || echo 0)
      if [ "$n" -gt "$ROLE_CORE_MAX_BYTES" ]; then
        RL_CORE_FILE="$f"; RL_CORE_STATE=oversize
        _rl_log "$role: the role core is $n bytes, over $ROLE_CORE_MAX_BYTES (one argument holds at most 131072):" \
                "not passed in the system prompt; the start prompt names the file"
      else
        RL_CORE="$f"; RL_CORE_FILE="$f"; RL_CORE_STATE=ok
      fi
    else
      _rl_log "$role: cannot write $f"
    fi
  else
    _rl_log "$role: cannot create $d"
  fi
  mf="$TEAM_DIR/mcp/$role.json"
  # rc is captured in the same list: the launchers run under set -e, and exit 3 is an answer, not an error.
  python3 "$_RL_LIB/mcp_roles.py" write --role "$role" --out "$mf" \
    --conf "${RL_MCP_CONF:-$(role_launch_conf mcp-roles.conf)}" \
    ${workdir:+--project "$workdir"} ${RL_CLAUDE_JSON:+--claude-json "$RL_CLAUDE_JSON"} && rc=0 || rc=$?
  case "$rc" in
    0) RL_MCP="$mf" ;;
    3) : ;;   # not listed in mcp-roles.conf: the default MCP set
    *) RL_MCP="$RL_EMPTY_MCP"
       _rl_log "$role: the MCP file was not written (rc $rc): the role starts with NO MCP server" ;;
  esac
  return 0
}

# role_launch_flags <role>: the claude arguments as shell text for a tmux launch string (after role_launch_prepare).
role_launch_flags() {
  local out="" a
  # Order: the .args lines first, so a variadic option among them (as --add-dir) is ended by the options that follow.
  # --mcp-config is variadic too: the boolean --strict-mcp-config right after it ends its list, so the positional
  # prompt after the flags is never read as a second MCP config.
  while IFS= read -r a; do
    out="$out $(printf %q "$a")"
  done < <(role_launch_args_lines "$1")
  [ -n "$RL_MCP" ] && out="$out --mcp-config $(printf %q "$RL_MCP") --strict-mcp-config"
  [ -n "$RL_CORE" ] && out="$out --append-system-prompt \"\$(cat $(printf %q "$RL_CORE"))\""
  printf '%s' "$out"
}

# role_launch_argv <role>: the same arguments as an array, RL_ARGV (for an exec with no shell in between).
role_launch_argv() {
  local a
  RL_ARGV=()
  while IFS= read -r a; do RL_ARGV+=("$a"); done < <(role_launch_args_lines "$1")
  [ -n "$RL_MCP" ] && RL_ARGV+=(--mcp-config "$RL_MCP" --strict-mcp-config)
  [ -n "$RL_CORE" ] && RL_ARGV+=(--append-system-prompt "$(cat "$RL_CORE")")
  return 0
}

# role_launch_exports <role>: " && export TEAM_ROLE=<role> && export K=V ..." for a tmux launch string.
role_launch_exports() {
  local out p
  out=" && export TEAM_ROLE=$(printf %q "$1")"
  while IFS= read -r p; do
    out="$out && export ${p%%=*}=$(printf %q "${p#*=}")"
  done < <(role_launch_env_pairs "$1")
  printf '%s' "$out"
}

# role_launch_export_here <role>: export TEAM_ROLE and the .env pairs into the current shell (foreground launch).
role_launch_export_here() {
  local p
  export TEAM_ROLE="$1"
  while IFS= read -r p; do export "${p%%=*}=${p#*=}"; done < <(role_launch_env_pairs "$1")
}

# role_launch_has_follower <role>: 0 when the role's .args load the team-bus plugin, whose monitor is the role's bus
# reader (bin/bus-inbox.py follow; docs/BUS-INBOX.md "Bus follower"): its start prompt and re-brief check the follower
# instead of arming the wait reader.
role_launch_has_follower() {
  case "$(role_launch_args_lines "$1")" in */plugins/team-bus*) return 0 ;; esac
  return 1
}

# role_launch_prompt_note <role file>: the start-prompt line that says where the role's rules are.
role_launch_prompt_note() {
  case "$RL_CORE_STATE" in
    ok) printf 'Your role rules are in your system prompt.\n' ;;
    oversize) printf 'Your role rules are NOT in your system prompt (too large): read %s first, in ranges of at most 200 lines.\n' "$RL_CORE_FILE" ;;
    *) printf 'Your role rules are NOT in your system prompt: read %s first.\n' "$1" ;;
  esac
}
