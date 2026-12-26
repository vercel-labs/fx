#!/usr/bin/env bash
# libfx (src/wasm_core_main.zig and src/napi_core_main.zig) never imports
# src/ui/, src/core/app/, or src/core/intercom/, even through other files.
# libfx has no terminal or local intercom, and its host draws its own screen. scripts/check_libfx_boundary.py follows
# the imports and names each one that crosses.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_libfx_boundary
