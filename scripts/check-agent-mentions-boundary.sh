#!/usr/bin/env bash
# fx's agent mentions module in src/core/agent_mentions holds the reference a
# picked `@` agent row binds, and the note the receiving agent gets when that
# reference is resolved by id. Code outside imports only the front door,
# agent_mentions.zig. The module imports only the standard library and its own
# files, and its production code performs no I/O, reads no clock, starts no
# thread, and keeps no mutable global state; it allocates only from the
# allocator its caller passes. scripts/check_boundaries.py holds the rule and
# runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries agent-mentions
