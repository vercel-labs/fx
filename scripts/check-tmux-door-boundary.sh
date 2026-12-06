#!/usr/bin/env bash
# Every tmux command fx runs goes through src/ui/tmux_command.zig. In a test
# build it reaches only a server of the test's own, by a socket in the test's
# tmp folder, and never the default server or the one TMUX names, so a test
# never touches the developer's tmux. No other file under src/, tests
# included, names tmux as a command.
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

exec python3 -B -m scripts.check_boundaries tmux-door
