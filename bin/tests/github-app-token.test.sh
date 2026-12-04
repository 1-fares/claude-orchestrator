#!/usr/bin/env bash
# github-app-token.test.sh: runs the optional token tool's own test (tools/github-app-token/tests/) as part of
# the suite. That test runs as an ordinary user against a stand-in GitHub API on 127.0.0.1, keeps its scratch in
# ${XDG_CACHE_HOME:-$HOME/.cache}/github-app-token-test and never writes the live git configuration. A missing
# tool it needs is a SKIP line (rc 0), which run-all.sh reports as verifying nothing.
set -uo pipefail
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for c in openssl curl jq git python3 setpriv flock; do
  command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c is not installed"; exit 0; }
done
exec bash "$repo/tools/github-app-token/tests/github-app-token.test.sh"
