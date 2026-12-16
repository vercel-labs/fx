#!/usr/bin/env bash
# fx's image_fit module in src/core/images/image_fit makes a copy of a PNG
# that a model takes. Code outside imports only the front door, image_fit.zig,
# and the module imports only the standard library and its own files; its
# tests may also use the shared fuzz seeds, fuzz corpus, and test allocator.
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

exec python3 -B -m scripts.check_boundaries image-fit
