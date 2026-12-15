#!/usr/bin/env bash
# daemon-scope-exec.sh <record file> <unit> <daemon command...>: run by systemd-run inside a new team-daemon scope (see
# daemon-scope.sh). The "<pid> <unit>" line proves this start reached its scope; exec keeps the pid and gives the
# daemon's cmdline. bash, not dash: dash drops environment entries whose names are not shell identifiers. Appends only
# to a regular file: a fifo swapped in after the caller's check would block here and the daemon would never start.
if [ -f "$1" ] && [ ! -L "$1" ]; then { echo "$$ $2" >> "$1"; } 2>/dev/null; fi
shift 2
exec "$@"
