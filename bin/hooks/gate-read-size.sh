#!/usr/bin/env bash
# PreToolUse Read: rule 7. In the orchestrator's tree, a whole-file Read of more than 200
# lines is refused with the alternative. A limit makes a read a range; an offset alone reads on to the end of the file,
# so the lines from there on count. Roles in the product trees are not gated; binary files are never gated.
. "$(dirname "$0")/hooks-common.sh"
input="$(cat)"
# The fields come from bin/lib/gate_read_size.py through hook_py: a read that fails refuses. Before, a python failure
# left them empty and the hook fell through to its exit 0, so every read was allowed.
. "$(dirname "$0")/../lib/hook-py.sh" 2>/dev/null \
  || { echo "BLOCKED (read-size gate): bin/lib/hook-py.sh is missing; refused (fail closed)." >&2; exit 2; }
_rs="$(printf '%s' "$input" | hook_py "read-size gate" 8 "$(dirname "$0")/../lib/gate_read_size.py")" || exit 2
cwd="${_rs%%$'\n'*}"
[ "$cwd" = "$_repo" ] || exit 0
read -r off lim fp <<<"${_rs#*$'\n'}"
[ -n "$fp" ] && [ -f "$fp" ] || exit 0
[[ "$lim" =~ ^[0-9]+$ ]] && exit 0
[[ "$off" =~ ^[1-9][0-9]{0,8}$ ]] || off=1
# Images and PDFs are rendered, not paged: newlines in their bytes are not lines (a small PNG counted as 278).
case "${fp,,}" in *.png|*.jpg|*.jpeg|*.gif|*.webp|*.bmp|*.tif|*.tiff|*.ico|*.pdf) exit 0 ;; esac
case "$(file -b --mime-encoding "$fp" 2>/dev/null)" in binary) exit 0 ;; esac
n=$(wc -l < "$fp" 2>/dev/null || echo 0)
if [ $((n - off + 1)) -gt 200 ]; then
  echo "RULES IN FORCE 7: $fp has $n lines. Read it with offset and limit (an offset alone reads to the end), or grep for what you need; never a whole file over 200 lines (a 200k context filled twice in one day this way)." >&2
  exit 2
fi
exit 0
