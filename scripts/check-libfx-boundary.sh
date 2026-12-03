#!/usr/bin/env bash
# libfx (src/wasm_core_main.zig and src/napi_core_main.zig) never imports
# src/ui/ or src/core/app/, even through other files. libfx has no terminal,
# and its host draws its own screen. scripts/check_libfx_boundary.py follows
# the imports and names each one that crosses.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

exec python3 -B -m scripts.check_libfx_boundary
