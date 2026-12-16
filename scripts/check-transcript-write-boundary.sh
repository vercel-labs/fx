#!/usr/bin/env bash
# A notebook's entries, tool details, and command output blocks hold the
# content of every byte the transcript shows. Only the transcript store
# (src/ui/transcript/store.zig), the command output runtime, and the detail
# door of src/ui/transcript/runtime.zig, its named setters and list
# functions, change them, so each change passes one place that knows what
# it changed. scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries transcript-write
