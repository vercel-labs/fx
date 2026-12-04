#!/usr/bin/env bash
# The mod store, src/core/mods/store.zig, and the two files it imports,
# pins.zig and manifest.zig, build standalone: the TLA+ mod store driver,
# tests/tla/drivers/mods/driver.ts, compiles its labs with
# -Mstore=src/core/mods/store.zig, and builds each planted bug from a folder
# that holds only copies of these three files. An import of any other file,
# such as ../shared/io.zig, stops that build with "import of file outside
# module path". So these files import only std, builtin, and each other.
# manifest.zig's fuzz test also imports the fuzz_seed and fuzz_corpus build
# modules, which only the fuzz build analyzes.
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

exec python3 -B -m scripts.check_boundaries mods-store
