#!/usr/bin/env bash
# PreToolUse(Bash) gate, operator ruling, 2026-10-17: no rm, unlink, xargs rm or find -delete with a
# wildcard or a variable in the path, in any Bash tool call (roles and sub-agents; wired at user level).
# 2026-10-17 06:50:45Z a skeptic sub-agent's `rm -rf /tmp/tmp.*` deleted a live push's gate files.
# Bash tool commands only: scripts the command runs are not read. An unparseable command containing a removal is refused.
# Fails open: input the check cannot read, a crash, or a lib that is missing, empty or cut short (no end line) allows
# the command, with one line in the fail-open log (bin/lib/hook-py.sh hook_py_skip_log).
input="$(cat)"   # read stdin before any early exit, or the caller gets a broken pipe
# A backslash-newline (JSON `\\\n`) can split a verb over two lines (`r\` + newline + `m`): always judge it.
case "$input" in *rm*|*unlink*|*-delete*|*remove*|*delete*|*'\\\n'*) ;; *) exit 0 ;; esac
lib="$(dirname "$0")/../lib/gate_rm_glob_var.py"
skip() { . "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null && hook_py_skip_log "rm gate" "no-wildcard-rm" "$1"; exit 0; }
# `python3 <missing file>` exits 2, the block code, and an emptied or cut-short lib exits 0: run neither.
# The end line is the last line that is not blank, without trailing blanks or CR: a whole lib saved with a
# blank line after it or with CRLF line ends still runs.
[ "$(sed 's/[[:space:]]*$//; /^$/d' "$lib" 2>/dev/null | tail -n 1)" = "# end of ${lib##*/}" ] ||
  skip "${lib##*/} is missing, empty or cut short"
err="$(printf '%s' "$input" | python3 "$lib" 2>&1 >/dev/null)"; rc=$?
case "$rc" in
  0) exit 0 ;;
  2) printf '%s\n' "$err" >&2; exit 2 ;;
  *) skip "exit $rc: ${err##*$'\n'}" ;;
esac
