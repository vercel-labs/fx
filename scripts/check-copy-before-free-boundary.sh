#!/usr/bin/env bash
# Each allocation is freed once by its owner (RULES.md R3.9). No code in src/,
# tests too, frees a value and then, later in the same block and after a try,
# assigns it: a failed try leaves the freed value in place, and its owner
# frees it again. Make the new value first and free the old one after, as
# text_utils.replaceOwned does.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries copy-before-free
