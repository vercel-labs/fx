#!/usr/bin/env bash
# No Zig file under src/ keeps a private import that it never uses.
# scripts/check_unused_imports.py reads each file as Zig's tokenizer does and
# names each unused import with its file and line.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

exec python3 -B -m scripts.check_unused_imports
