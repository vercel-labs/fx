#!/usr/bin/env bash
# fx's bash results module in src/core/bash_results turns a bash program's output
# into the model's header, shape, and preview. Code outside imports only its front
# door, bash_results.zig. The module imports only the standard library, its own
# files, and fuzz_corpus (the saved inputs the build gives its fuzz test).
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

exec python3 -B -m scripts.check_boundaries bash-results
