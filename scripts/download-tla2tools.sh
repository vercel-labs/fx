#!/usr/bin/env bash
# Downloads the pinned TLA+ tools jar that CI's model checks run, through
# scripts/download-verified.sh, which checks its SHA-256 and retries with
# backoff.
#
# Usage: scripts/download-tla2tools.sh <output>
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <output>" >&2
  exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
exec "$here/download-verified.sh" \
  https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar \
  936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88 \
  "$1"
