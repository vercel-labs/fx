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
# DOWNLOAD_ATTEMPTS (default 5) sets the number of attempts, a whole number
# from 1 to 999, and DOWNLOAD_RETRY_DELAY_SECONDS (default 2) the first wait,
# which doubles after each failed attempt.
set -euo pipefail

if [ "$#" -ne 3 ]; then
  echo "usage: $0 <url> <sha256> <output>" >&2
  exit 2
fi
url=$1
digest=$2
output=$3
if ! [[ "$digest" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::expected SHA-256 digest must be 64 lowercase hex characters (got ${#digest} chars)" >&2
  exit 2
fi
attempts=${DOWNLOAD_ATTEMPTS:-5}
# The loop compares attempts with -ge, which fails on a value that is not a
# whole number or is too large for the shell, and a failed test in an if never
# ends the loop. The cap also bounds the wait, which doubles each attempt.
if ! [[ "$attempts" =~ ^[1-9][0-9]{0,2}$ ]]; then
  echo "::error::DOWNLOAD_ATTEMPTS must be a whole number from 1 to 999, not '$attempts'" >&2
  exit 2
fi
delay_seconds=${DOWNLOAD_RETRY_DELAY_SECONDS:-2}

digest_of() {
  # A redirect, so a file named - is read, not stdin.
  sha256sum < "$1" | cut -d ' ' -f 1
}

if [ -f "$output" ] && [ "$(digest_of "$output")" = "$digest" ]; then
  echo "$output: already present with the pinned digest"
  exit 0
fi

partial="$output.partial"
attempt=1
while :; do
  rm -f -- "$partial"
  if curl -fsSL --connect-timeout 20 --max-time 300 -o "$partial" "$url"; then
    got=$(digest_of "$partial")
    if [ "$got" = "$digest" ]; then
      mv -f -- "$partial" "$output"
      echo "$output: downloaded on attempt $attempt"
      exit 0
    fi
    echo "::warning::$url: attempt $attempt got SHA-256 $got, expected $digest"
  else
    echo "::warning::$url: attempt $attempt failed"
  fi
  if [ "$attempt" -ge "$attempts" ]; then
    rm -f -- "$partial"
    echo "::error::$url: no verified download after $attempts attempts"
    exit 1
  fi
  sleep "$delay_seconds"
  delay_seconds=$((delay_seconds * 2))
  attempt=$((attempt + 1))
done
