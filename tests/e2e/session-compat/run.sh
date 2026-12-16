#!/usr/bin/env bash
# Runs the session compatibility corpus (session-compat.test.ts) against
# ./zig-out/bin/fx and the last stable fx release, which it downloads for this
# machine with gh and checks against the release's checksum.
#
# Usage: tests/e2e/session-compat/run.sh [bun test arguments]
#   FX_STABLE_TAG  the release to download instead of the latest one
#   FX_STABLE_BIN  a stable binary already on disk, which skips the download
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/.."

if [ -z "${FX_STABLE_BIN:-}" ]; then
  case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) asset=fx-linux-x86_64 ;;
    Linux-aarch64) asset=fx-linux-aarch64 ;;
    Darwin-arm64) asset=fx-macos-aarch64 ;;
    Darwin-x86_64) asset=fx-macos-x86_64 ;;
    *) echo "error: no fx release for $(uname -s) $(uname -m)" >&2; exit 1 ;;
  esac
  dir="$(mktemp -d)"
  trap 'rm -rf "$dir"' EXIT
  tag="${FX_STABLE_TAG:-$(gh release view --repo vercel-labs/fx --json tagName --jq .tagName)}"
  gh release download "$tag" --repo vercel-labs/fx --dir "$dir" \
    --pattern "$asset.tar.gz" --pattern "$asset.tar.gz.sha256"
  if command -v sha256sum >/dev/null; then
    (CDPATH='' cd -- "$dir" && sha256sum -c "$asset.tar.gz.sha256")
  else
    (CDPATH='' cd -- "$dir" && shasum -a 256 -c "$asset.tar.gz.sha256")
  fi
  tar -xzf "$dir/$asset.tar.gz" -C "$dir" fx
  FX_STABLE_BIN="$dir/fx"
  echo "stable fx: $tag"
fi
export FX_STABLE_BIN
test -x "$FX_STABLE_BIN"
FX_SOUND=0 bun test ./session-compat/ "$@"
