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

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/mods"
files=("$folder/store.zig" "$folder/pins.zig" "$folder/manifest.zig")

allowed='^(std|builtin|store\.zig|pins\.zig|manifest\.zig|fuzz_seed|fuzz_corpus)$'
reaching_out=""
imports="$(zig_imports_in "${files[@]}")"
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  target="${line#*@import(\"}"
  target="${target%\")}"
  if [[ ! "$target" =~ $allowed ]]; then
    reaching_out+="$line"$'\n'
  fi
done <<< "$imports"
if [[ -n "$reaching_out" ]]; then
  printf 'The mod store builds standalone for its TLA+ labs, so store.zig, pins.zig, and manifest.zig may import only std, builtin, and each other:\n%s' "$reaching_out" | report
  exit 1
fi
