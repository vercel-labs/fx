#!/usr/bin/env bash
# The session manager's format half reaches storage only through its storage
# socket, which the host fills (tests/tla/session_manager/StorageSocket.tla):
# no file under src/libfx/session_manager/ imports the host's storage.zig,
# storage_fault.zig or lock_wait.zig. scripts/check_session_format.py reads
# the imports and names each one that crosses.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

exec python3 -m scripts.check_session_format
