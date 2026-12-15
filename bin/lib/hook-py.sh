# shellcheck shell=bash
# bin/lib/hook-py.sh: run a hook's python logic from a lib file, so that nothing short of an explicit allow allows.
# Source it, then:
#
#   hook_py <hook name> <timeout seconds> <lib.py> [args...]      (stdin: what the lib reads, usually the hook input)
#
# The lib file must end with the line "# end of <its file name>": an emptied or cut-short lib is refused.
# The lib allows by exiting 0 with HOOK_PY_ALLOW as the LAST line of its stdout. It refuses by exiting 2 with its
# reason on stderr. hook_py prints the lib's stdout without that last line (the fields a caller reads, or the JSON a
# Stop hook prints), passes its stderr through, and returns 0 for an allow.
# Every other outcome returns 2 with one "BLOCKED (<hook name>): ..." line on stderr:
#   - no lib, or no end line;
#   - no python3;
#   - a crash or a syntax error (exit 1);
#   - a timeout or a signal;
#   - exit 0 without the marker as the last line;
#   - any other exit code.
# Why: a hook that reads its input with `python3 -c '...' 2>/dev/null` and decides on what comes back allows the call
# whenever python fails: the fields are empty and the hook falls through to its exit 0. A python body inside a
# single-quoted shell string is also cut short by two apostrophes in its own text, and then fails on every call.
# Callers: `printf '%s' "$input" | hook_py ...; exit $?`, or `out="$(printf '%s' "$input" | hook_py ...)" || exit 2`.
# python runs with UTF-8 stdio whatever the locale (accented names pass), strict, so a lone surrogate still fails.
#
#   hook_py_failopen <hook name> <check> <timeout seconds> <lib.py> [args...]
#
# For a check that is meant to let the call through when it cannot run. An allow prints the lib's stdout, as hook_py
# does; a fail-open lib reports a verdict on stdout and exits 0. Any other outcome prints nothing, returns 0 and appends
# one line to the fail-open log, so a skipped check is recorded, never silent:
#   <UTC time> <hook name>: check <check> not applied (fail open): <why>
# The log is health/gate-failopen-skips.log under $_td (set by bin/hooks/hooks-common.sh) or $TEAM_DIR, else
# $HOME/.cache/claude-gates/gate-failopen-skips.log; past 1 MB it moves to .1. The observer audit reads it
# (bin/lib/failopen-skips.sh).

HOOK_PY_MARKER="HOOK_PY_ALLOW"

hook_py() {
  local name="${1:-hook}" t="${2:-}" lib="${3:-}" out rc last
  shift 3 2>/dev/null || { printf 'BLOCKED (%s): hook_py called without a lib; refused (fail closed).\n' "$name" >&2; return 2; }
  # Whole or decimal seconds above zero; anything else is 8.
  [[ "$t" =~ ^([0-9]{1,4}|[0-9]{0,4}\.[0-9]{1,3})$ ]] && [[ "$t" =~ [1-9] ]] || t=8
  if ! [ -r "$lib" ] || ! [ -s "$lib" ] || [[ "$(tail -n 1 "$lib" 2>/dev/null)" != "# end of ${lib##*/}" ]]; then
    printf 'BLOCKED (%s): its logic file %s is missing, empty or cut short (no "# end of %s" line); refused until it is restored (fail closed).\n' \
      "$name" "$lib" "${lib##*/}" >&2
    return 2
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    printf 'BLOCKED (%s): python3 is not on PATH, so the check cannot run; refused (fail closed).\n' "$name" >&2
    return 2
  fi
  out="$(PYTHONIOENCODING=utf-8:strict PYTHONUTF8=1 timeout -k 1 "$t" python3 "$lib" "$@")"; rc=$?
  if [ "$rc" = 2 ]; then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 2
  fi
  last="${out##*$'\n'}"
  if [ "$rc" = 0 ] && [ "$last" = "$HOOK_PY_MARKER" ]; then
    if [ "$out" != "$last" ]; then printf '%s\n' "${out%$'\n'*}" 2>/dev/null; fi
    return 0
  fi
  case "$rc" in
    0) printf 'BLOCKED (%s): %s ended without its allow marker as the last line of its output; refused (fail closed). This is a defect in the check, not in your call: report it to the orchestrator.\n' "$name" "${lib##*/}" >&2 ;;
    124) printf 'BLOCKED (%s): %s did not finish within %s s; refused (fail closed).\n' "$name" "${lib##*/}" "$t" >&2 ;;
    *) printf 'BLOCKED (%s): %s failed (exit %s); refused (fail closed). This is a defect in the check, not in your call: report it to the orchestrator.\n' "$name" "${lib##*/}" "$rc" >&2 ;;
  esac
  return 2
}

# hook_py_skip_log <hook name> <check> <why>: one line in the fail-open log (header above). Never fails the caller.
hook_py_skip_log() {
  local td="${_td:-${TEAM_DIR:-}}" d f why="${3:-the check failed}"
  if [ -n "$td" ]; then d="$td/health"; else d="${HOME:-/nonexistent}/.cache/claude-gates"; fi
  f="$d/gate-failopen-skips.log"
  why="${why//$'\n'/ | }"; [ "${#why}" -gt 400 ] && why="${why:0:400}..."
  {
    mkdir -p "$d"
    [ "$(stat -c %s "$f" 2>/dev/null || echo 0)" -ge 1048576 ] && mv -f -- "$f" "$f.1"
    printf '%s %s: check %s not applied (fail open): %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${1:-hook}" "${2:-?}" "$why" >> "$f"
  } 2>/dev/null
  return 0
}

hook_py_failopen() {
  local name="${1:-hook}" check="${2:-?}" t="${3:-}" lib="${4:-}" err="" out="" rc="" why line blocked="" other=""
  shift 4 2>/dev/null || { hook_py_skip_log "$name" "$check" "hook_py_failopen called without a lib"; return 0; }
  # stderr, stdout and the exit code of one hook_py run, without a temp file: hook_py's stderr reaches the pipe first,
  # then printf writes NUL, its stdout, NUL, its exit code, NUL.
  { IFS= read -r -d '' err; IFS= read -r -d '' out; IFS= read -r -d '' rc; } \
    < <( (printf '\0%s\0%s\0' "$(hook_py "$name" "$t" "$lib" "$@")" "$?" 1>&2) 2>&1 )
  if [ "$rc" = 0 ]; then
    [ -n "$out" ] && printf '%s\n' "$out"
    return 0
  fi
  # The reason: hook_py's own BLOCKED line without its prefix and suffix, then the last other stderr line (a
  # traceback's exception line, or the lib's own refusal).
  while IFS= read -r line; do
    case "$line" in
      "BLOCKED ($name): "*) [ -n "$blocked" ] || blocked="${line#"BLOCKED ($name): "}" ;;
      ?*) other="$line" ;;
    esac
  done <<<"$err"
  blocked="${blocked%%"; refused "*}"
  case "$blocked" in *"did not finish within"*) why="timed out after ${blocked##*within }" ;; *) why="$blocked" ;; esac
  if [ -n "$other" ]; then why="${why:+$why: }$other"; fi
  hook_py_skip_log "$name" "$check" "${why:-exit ${rc:-unknown}}"
  return 0
}
