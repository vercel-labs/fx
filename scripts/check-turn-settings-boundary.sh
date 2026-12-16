#!/usr/bin/env bash
# A worker's next turns' settings, WorkerRuntime.agent_turn_settings, belong
# to src/core/agent/worker_runtime.zig. Its worker thread reads and changes
# them while a turn runs, so only that file's methods touch them, under
# worker_mutex; hosts call fastMode, ultrafastMode, turnSettingsCopy, or a
# syncQueuedPrompt setter. Tests, which run no worker thread, may set them.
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

exec python3 -B -m scripts.check_boundaries turn-settings
