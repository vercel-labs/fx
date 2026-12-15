#!/usr/bin/env bash
# src/core/tool_bridge owns the bridge that lets a command run by fx's shell
# tools call back into its session (now fx mcp call): the core, the wire
# format, the socket server, and the handler interface. Code outside imports
# only the front door, tool_bridge.zig, and the module imports only std, its own
# files, shared basics, the JSON depth limits, command_runner.zig, and the
# fx mcp call client that bridge.zig's tests drive.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries tool-bridge
