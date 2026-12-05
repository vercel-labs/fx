#!/usr/bin/env bash
# libfx (src/wasm_core_main.zig and src/napi_core_main.zig) never imports
# src/ui/, src/core/app/ or src/core/cli/, even through other files. libfx has
# no terminal and no command line, and its host draws its own screen.
# The roots also import engine files only through src/libfx/lib.zig, the
# front door, except their own JavaScript host transports, src/acp/,
# src/protocol/libfx/ and napi_fetch_state.zig. scripts/check_libfx_boundary.py follows the imports and
# names each one that crosses or bypasses lib.zig.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exec python3 -m scripts.check_libfx_boundary
