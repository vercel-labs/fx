#!/usr/bin/env bash
# fx-compactor keeps all compaction logic in src/core/compactor behind one
# front door, compactor.zig. Code outside imports only that file, and the
# compactor imports only fx's shared basics; anything else it needs, such as
# the model caller and the record store, is handed in through its API.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

exec python3 -B -m scripts.check_boundaries compactor
