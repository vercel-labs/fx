#!/usr/bin/env bash
# Downloads a file and checks its pinned SHA-256, retrying with backoff.
#
# Usage: scripts/download-verified.sh <url> <sha256> <output>
#
# A file already at <output> with the pinned digest, such as one a cache
# restored, is kept without a download. A failed download or a wrong digest
# counts as a failed attempt. After the last attempt the script exits 1, so
# only an outage longer than the backoff fails the job.
#
# DOWNLOAD_ATTEMPTS (default 5) sets the number of attempts, and
# DOWNLOAD_RETRY_DELAY_SECONDS (default 2) the first wait, which doubles
# after each failed attempt. A cancelled run leaves no partial file.
# It uses sha256sum, or shasum on hosts without it, such as macOS.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <url> <sha256> <output>" >&2
  exit 2
fi
url=$1
digest=$2
output=$3
attempts=${DOWNLOAD_ATTEMPTS:-5}
delay_seconds=${DOWNLOAD_RETRY_DELAY_SECONDS:-2}

digest_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | cut -d ' ' -f 1
  else
    shasum -a 256 "$1" | cut -d ' ' -f 1
  fi
}

if [ -f "$output" ] && [ "$(digest_of "$output")" = "$digest" ]; then
  echo "$output: already present with the pinned digest"
  exit 0
fi

partial="$output.partial"
# A signal exits through the EXIT trap, so a cancelled run removes the
# partial file too.
trap 'rm -f "$partial"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
attempt=1
while :; do
  rm -f "$partial"
  if curl -fsSL --connect-timeout 20 --max-time 300 -o "$partial" "$url"; then
    got=$(digest_of "$partial")
    if [ "$got" = "$digest" ]; then
      mv -f "$partial" "$output"
      echo "$output: downloaded on attempt $attempt"
      exit 0
    fi
    echo "::warning::$url: attempt $attempt got SHA-256 $got, expected $digest"
  else
    echo "::warning::$url: attempt $attempt failed"
  fi
  if [ "$attempt" -ge "$attempts" ]; then
    echo "::error::$url: no verified download after $attempts attempts"
    exit 1
  fi
  sleep "$delay_seconds"
  delay_seconds=$((delay_seconds * 2))
  attempt=$((attempt + 1))
done
