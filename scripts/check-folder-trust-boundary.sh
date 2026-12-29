#!/usr/bin/env bash
# fx's folder trust module in src/core/folder_trust owns the trust file, its
# lock, the folders the person trusted, the folder refusal that `.mcp.json` and
# `/trust` use, and the folder review that `/trust` uses. Code outside imports
# only the front door, folder_trust.zig, and the module imports only std, its
# own files, shared basics, the workspace path helpers, and the file identity
# type. scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries folder-trust
