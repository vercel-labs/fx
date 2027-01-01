#!/usr/bin/env bash
# fx's toolbox tool is one front door for its own name: toolbox.isCall says
# whether a call or a tool is the toolbox, and toolbox.isAdvertised whether a
# request's tools hold it. A build without toolbox answers no to both, while
# a host's own tool may have the name. So production code outside
# src/core/tooling/toolbox.zig never compares a name with toolbox.tool_name
# or with the text "toolbox" itself.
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

exec python3 -B -m scripts.check_boundaries toolbox
