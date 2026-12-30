#!/usr/bin/env bash
# Fails unless each Codex or Grok client version that fx pins exactly matches
# the provider's current stable release (failing on older pins, newer pins or
# rollbacks, and pre-releases). fx sends these versions to ChatGPT and Grok
# and pins them in each release, so it never looks them up at runtime
# (RULES.md H7). The stable release runs this check before it builds.
#
# With --at-publish, a pin that differs from the current release, a
# pre-release, or a release that cannot be read only warns. The release runs
# it after the build, when the pins are compiled in and the start of the run
# found them current: failing then keeps the previous release, whose pins are
# older still.
# scripts/tests/test_check_provider_versions.py pins its behavior.
set -euo pipefail

gap_level=error
case "$#:${1-}" in
  0:) ;;
  1:--at-publish) gap_level=warning ;;
  *)
    echo "usage: scripts/check-provider-versions.sh [--at-publish]" >&2
    exit 2
    ;;
esac

CDPATH='' cd -- "$(dirname -- "$0")/.."
pins_file="src/core/gateway/provider_versions.zig"
version_pattern='^[0-9]+\.[0-9]+\.[0-9]+$'
prerelease_pattern='^[0-9]+\.[0-9]+\.[0-9]+-[A-Za-z0-9.-]+$'
max_shown_bytes=40
status=0

# Prints a gap annotation at gap_level; only an error fails the check.
report_gap() {
  echo "::$gap_level$1::$2"
  if [ "$gap_level" = error ]; then
    status=1
  fi
}

pinned() {
  sed -n "s/^pub const $1 = \"\([0-9.]*\)\";\$/\1/p" "$pins_file"
}

# Upstream text goes into the release log, so show only a short printable part.
printable() {
  printf '%s' "$1" | LC_ALL=C tr -cd '[:print:]' | head -c "$max_shown_bytes"
}

is_version() {
  local LC_ALL=C
  [[ "$1" =~ $version_pattern ]]
}

is_prerelease() {
  local LC_ALL=C
  [[ "$1" =~ $prerelease_pattern ]]
}

# Compares two N.N.N versions numerically without overflow or leading-zero bias.
is_behind() {
  local LC_ALL=C IFS=. i x y
  local -a a b
  read -r -a a <<< "$1"
  read -r -a b <<< "$2"
  for i in 0 1 2; do
    x="${a[i]#"${a[i]%%[!0]*}"}"
    x="${x:-0}"
    y="${b[i]#"${b[i]%%[!0]*}"}"
    y="${y:-0}"
    if [ "${#x}" -ne "${#y}" ]; then
      [ "${#x}" -lt "${#y}" ]
      return
    fi
    if [ "$x" != "$y" ]; then
      [[ "$x" < "$y" ]]
      return
    fi
  done
  return 1
}

check() {
  local label="$1" constant="$2" latest="$3"
  local pin shown
  pin="$(pinned "$constant")"
  shown="$(printable "$latest")"
  if ! is_version "$pin"; then
    echo "::error file=$pins_file::Could not read $constant from $pins_file."
    status=1
  elif is_prerelease "$latest"; then
    report_gap " file=$pins_file" "$label client version $pin does not match the current release '$shown', which is a pre-release."
  elif ! is_version "$latest"; then
    report_gap "" "Could not read the current $label release, got '$shown'."
  elif [ "$pin" = "$latest" ]; then
    echo "$label client version $pin is current."
  else
    local reason advice=""
    if is_behind "$pin" "$latest"; then
      reason="is behind the current release $shown."
    elif is_behind "$latest" "$pin"; then
      reason="is ahead of the current release $shown (pin is newer or the release rolled back)."
    else
      reason="does not match the current release $shown."
    fi
    if [ "${#latest}" -le "$max_shown_bytes" ]; then
      advice=" Set $constant to \"$latest\" in $pins_file."
    fi
    report_gap " file=$pins_file" "$label client version $pin $reason$advice"
  fi
}

codex_latest="$(curl -fsS --max-time 20 https://registry.npmjs.org/@openai/codex/latest |
  python3 -c 'import json, sys; v = json.load(sys.stdin)["version"]; sys.exit(1) if not isinstance(v, str) or "\x00" in v or v.endswith("\n") else sys.stdout.write(v)')" || codex_latest=""
grok_latest="$(curl -fsS --max-time 20 https://x.ai/cli/stable |
  python3 -c 'import sys; d = sys.stdin.read().strip(); sys.exit(1) if "\x00" in d else sys.stdout.write(d)')" || grok_latest=""

check "Codex" codex_client_version "$codex_latest"
check "Grok" grok_client_version "$grok_latest"
exit "$status"
