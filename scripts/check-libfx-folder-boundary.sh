#!/usr/bin/env bash
# Files under src/libfx/ import only src/libfx/, named modules, the engine
# folders that plan row L17 has not moved yet (scripts/libfx-folder-pending.txt)
# and the host files of a baseline that only shrinks
# (scripts/libfx-folder-baseline.txt). Only their test code imports fx's tool
# pack, src/builtins/. scripts/check_libfx_folder.py reads the imports and
# names each one that crosses.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exec python3 -m scripts.check_libfx_folder
