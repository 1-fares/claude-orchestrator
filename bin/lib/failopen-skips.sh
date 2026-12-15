# shellcheck shell=bash
# bin/lib/failopen-skips.sh: which gate checks let a call through unchecked (fail open) recently. Source it, then:
#
#   failopen_skips <team dir> [hours]
#
# Reads every $TEAM_DIR/health/*.log and $TEAM_DIR/audit/stop-bus-reader.log and selects the lines that start with a
# UTC stamp (YYYY-MM-DDTHH:MM:SSZ) inside the last <hours> (default 24) and hold the phrase "(fail open)": the line
# each fail-open check writes when it could not run (bin/lib/hook-py.sh hook_py_failopen, gate-heavy-run.sh,
# stop-bus-reader.sh). The phrase selects the lines, not a list of files, so a new gate's log is covered.
# Prints one line per log with skips, "  <log>: <count> (last: <line>)", and "  <log>: unreadable (grep exit N)" for a
# log it could not read; nothing when there is nothing to report. Returns 0.
# Why: these logs had no reader, so a check that failed on every call was invisible until someone opened the file.
# The observer's audit evidence carries this output (bin/observer.sh).

failopen_skips() {
  local td="${1:-}" h="${2:-24}" cut f g rc rel
  [ -n "$td" ] || return 0
  [[ "$h" =~ ^[1-9][0-9]{0,3}$ ]] || h=24
  cut="$(date -u -d "@$(( $(date +%s) - h * 3600 ))" +%Y-%m-%dT%H:%M:%SZ)"
  for f in "$td"/health/*.log "$td/audit/stop-bus-reader.log"; do
    [ -f "$f" ] || continue
    rel="${f#"$td"/}"
    # -a: a NUL byte must not turn a log into "binary" and hide its lines.
    g="$(LC_ALL=C grep -a -h -F '(fail open)' -- "$f" 2>/dev/null)"; rc=$?
    if [ "$rc" -gt 1 ]; then printf '  %s: unreadable (grep exit %s)\n' "$rel" "$rc"; continue; fi
    [ -n "$g" ] || continue
    printf '%s\n' "$g" | LC_ALL=C awk -v cut="$cut" -v f="$rel" '
      { ts = substr($0, 1, 20)
        if (ts !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]Z$/ || ts < cut) next
        n++; last = $0 }
      END { if (n) printf "  %s: %d (last: %s)\n", f, n, substr(last, 1, 240) }'
  done
  return 0
}
