#!/usr/bin/env bash
set -euo pipefail; set +x; export LC_ALL=C; umask 077; shopt -s nullglob
emit() { [ -z "${FX_SIGN_TRACE_LOG:-}" ] || printf '{"v":"sign.v1","event":"%s"}\n' "$1" 2>/dev/null >> "$FX_SIGN_TRACE_LOG" || true; }
die() { emit sign.error; printf 'sign-release: %s\n' "$1" >&2; exit 1; }
# Pinned public keys mirror src/core/upgrade/upgrade_helpers.zig (pinned_keys) and fx-web apps/cdn/install.sh (stable).
key_allowed() { case "$1:$2" in stable:88f8d74038441faaebaab7132aa366071b2f4c84d45f544f7a808eccc9910c67|stable:797091e8eb6ae8f498b67c6f6d4c28dd9bd399223a967d4c2d18dac09cf7670b|dev:33f02f548190d425247fb9c305354c724690e6068dc8e754740245678b728f71|dev:b1c5ec4e9d6c3156888e165ceb1450782454deec578a83f98df90787501bb200) return 0 ;; esac; return 1; }
probe=0 work="" out=""
if [ "${1:-}" = "--verify-key-only" ]; then
  [ "$#" -eq 2 ] || die "usage"; probe=1 ch=$2; [ "$ch" = stable ] || die "bad channel"; trap 'rm -rf -- ${work:+"$work"}' EXIT
else
  [ "$#" -eq 6 ] || die "usage"; dir=$1 out=$2 ch=$3 ref=$4 ver=$5 build=$6
  [[ -n "$out" && "$out" != -* && "$out" != */ && ! -L "$out" ]] || die "bad out"; trap 'rm -rf -- ${work:+"$work"} "$out/.SHA256SUMS.$$" "$out/.SHA256SUMS.sig.$$"' EXIT
fi
emit sign.start
if [ "$probe" -eq 0 ]; then
sv='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'; dr='^dev/[0-9a-f]{40}$'
[[ "$dir" != */ && -d "$dir" && ! -L "$dir" && "$ver" =~ $sv ]] || die "bad args"
case "$ch" in
  stable) [[ "$ref" == "v$ver" && "$build" == "0" ]] || die "bad stable args" ;;
  dev) [[ "$ref" =~ $dr && "$build" =~ ^[1-9][0-9]*$ && ${#build} -le 10 && $((10#$build)) -le 4294967295 ]] || die "bad dev args" ;;
  *) die "bad channel" ;; esac
fi
ssl="${FX_SIGNING_OPENSSL_BIN:-openssl}"; case "$("$ssl" pkeyutl -help 2>&1 || true) " in *[[:space:]]-rawin[[:space:]]*) ;; *) die "openssl lacks -rawin" ;; esac
if [ "$probe" -eq 0 ]; then
tars=("$dir"/fx-*.tar.gz); sums=("$dir"/fx-*.tar.gz.sha256); rows=(); (( ${#tars[@]} == 4 && ${#sums[@]} == 4 )) || die "expected 4 tarballs and sidecars"
for p in linux-aarch64 linux-x86_64 macos-aarch64 macos-x86_64; do
  name="fx-$p.tar.gz"; f="$dir/$name"; s="$f.sha256"; re="^([0-9a-f]{64})  ${name//./\\.}$"
  [[ ! -L "$f" && -f "$f" && ! -L "$s" && -f "$s" ]] || die "missing $name"
  (( $(wc -l < "$s") == 1 && $(wc -c < "$s") == 67 + ${#name} )) || die "bad $name.sha256"
  IFS= read -r line < "$s" || die "bad $name.sha256"; [[ "$line" =~ $re ]] || die "bad $name.sha256"
  hex="$("$ssl" dgst -sha256 -r < "$f" | awk '{print $1}')" || die "hash failed"; [[ "$hex" == "${BASH_REMATCH[1]}" ]] || die "checksum mismatch"
  rows+=("$hex  $ref/$name")
done; emit sign.input_verified
fi
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fx-sign.XXXXXX")"
if [ "$probe" -eq 0 ]; then msg="$work/SHA256SUMS"; printf '%s\n' "# fx-checksums-v1 channel=$ch ref=$ref version=$ver build=$build" "${rows[@]}" > "$msg"; emit sign.manifest_written
else msg="$work/probe"; printf 'fx-release-key-probe-v1\n' > "$msg"; fi
[[ -n "${FX_SIGNING_KEY_BASE64:-}" ]] || die "missing key"
printf '%s' "$FX_SIGNING_KEY_BASE64" | tr -d '[:space:]' | "$ssl" base64 -d -A > "$work/k.pem" 2>/dev/null || die "bad key"; unset FX_SIGNING_KEY_BASE64
"$ssl" pkey -in "$work/k.pem" -passin pass: -pubout -out "$work/pub.pem" </dev/null >/dev/null 2>&1 || die "bad key"
der="$("$ssl" pkey -pubin -in "$work/pub.pem" -outform DER 2>/dev/null | od -An -tx1 | tr -d '[:space:]')" || die "bad key"; [[ "$der" =~ ^302a300506032b6570032100([0-9a-f]{64})$ ]] || die "bad key"; key_allowed "$ch" "${BASH_REMATCH[1]}" || die "wrong channel key"; emit sign.key_loaded
if ! "$ssl" pkeyutl -sign -inkey "$work/k.pem" -passin pass: -rawin -in "$msg" -out "$msg.sig" </dev/null >/dev/null 2>&1 || [ "$(wc -c < "$msg.sig")" -ne 64 ]; then die "sign failed"; fi; emit sign.signed
"$ssl" pkeyutl -verify -pubin -inkey "$work/pub.pem" -rawin -in "$msg" -sigfile "$msg.sig" </dev/null >/dev/null 2>&1 || die "verify failed"; emit sign.self_verified
[ "$probe" -eq 0 ] || exit 0
mkdir -p -- "$out" 2>/dev/null || die "bad out"; [[ ! -d "$out/SHA256SUMS" && ! -d "$out/SHA256SUMS.sig" ]] || die "bad out"; install -m 0644 -- "$work/SHA256SUMS" "$out/.SHA256SUMS.$$" 2>/dev/null || die "write failed"; install -m 0644 -- "$work/SHA256SUMS.sig" "$out/.SHA256SUMS.sig.$$" 2>/dev/null || die "write failed"
mv -f -- "$out/.SHA256SUMS.sig.$$" "$out/SHA256SUMS.sig" 2>/dev/null || die "write failed"; mv -f -- "$out/.SHA256SUMS.$$" "$out/SHA256SUMS" 2>/dev/null || die "write failed"
