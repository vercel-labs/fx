#!/usr/bin/env bash
# No Zig file under src/ keeps a private import that it never uses.
# scripts/check_unused_imports.py reads each file as Zig's tokenizer does and
# names each unused import with its file and line.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_unused_imports
