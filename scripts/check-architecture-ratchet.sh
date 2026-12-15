#!/usr/bin/env bash
# The imports between the terminal screen (src/ui/) and the engine that go
# the wrong way may only go down, file by file, from the counts in
# scripts/architecture_ratchet_baseline.json. scripts/check_architecture_ratchet.py
# counts them and names each import over the baseline.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_architecture_ratchet "$@"
