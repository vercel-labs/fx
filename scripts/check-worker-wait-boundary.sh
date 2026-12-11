#!/usr/bin/env bash
# Every wait on a worker's condition, WorkerRuntime.worker_cond, goes through
# its wait methods in src/core/agent/worker_runtime.zig: waitForChange,
# waitForChangeTimeout, and waitForChangeUntil. A threaded host waits on the
# condition there; a one-thread host, the browser terminal, has no other
# thread to wake it, so those methods run the app's pulse instead. Production
# code, everything outside each file's top-level tests, waits on worker_cond
# nowhere else. scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries worker-wait
