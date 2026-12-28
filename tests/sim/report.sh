#!/bin/bash
# report.sh JOBS
# For CI: runs every story on main's fx and on the pull request's, JOBS at a
# time, and turns a problem into a warning.
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/."
code=0
bun run.ts --fx main,pr --against main --jobs "$1" --quiet || code=$?
case "$code" in
  0) ;;
  1) echo "::warning title=Simulator::This pull request has a new problem. See the summary." ;;
  *) echo "::warning title=Simulator::Some runs did not work. See the summary." ;;
esac
