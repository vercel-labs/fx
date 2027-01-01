#!/usr/bin/env bash
# Checks the `fx mcp call` bridge design: TLC on McpCall.tla, the core's
# tests, both driver directions against the real core, every planted bug,
# and DESIGN.md traceability. `bun run verify` in this folder is the gate;
# this script is the tests/tla/<area>/check.sh entry point that runs it.
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/."
if [ "$#" -gt 0 ]; then
  exec bun run verify -- "$@"
fi
exec bun run verify
