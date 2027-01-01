#!/bin/bash
# Builds the box: one kernel, one small Ubuntu disk with tmux, git and the fake
# model, and one small disk for each fx in builds/*.gz. With no build there, it
# takes the latest release. Needs Ubuntu 24.04 or later and sudo.
set -euo pipefail
CDPATH='' cd -- "$(dirname -- "$0")/.."
out=${BOX:-$HOME/.cache/fx-sim}
# sudo runs programs from this folder, so no other user may change it.
mkdir -p "$out"
if [ -L "$out" ] || [ ! -O "$out" ]; then
  echo "$out must be a folder of your own" >&2
  exit 1
fi
chmod 700 "$out"
if ! command -v qemu-system-x86_64 >/dev/null; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends qemu-system-x86 qemu-utils >/dev/null
fi
if [ ! -f "$out/kernel" ]; then
  (CDPATH='' cd -- "$out" && apt-get download -qq "$(apt-cache depends linux-image-virtual | awk '/Depends: linux-image-[0-9]/{print $2; exit}')" && dpkg -x linux-image-*.deb k)
  cp "$out"/k/boot/vmlinuz-* "$out/kernel"
fi
root=$out/root
if [ ! -f "$root/ready" ]; then
  # Ubuntu, because the fx that CI builds needs its C library.
  sudo rm -rf "$root"; mkdir -p "$root"
  base=https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release
  sum=$(curl -fsS "$base/SHA256SUMS" | grep 'base-amd64.tar.gz$' | tail -1)
  curl -fsS "$base/${sum##*[ *]}" -o "$out/base.tar.gz"
  echo "${sum%% *}  $out/base.tar.gz" | sha256sum --quiet -c
  sudo tar xzf "$out/base.tar.gz" -C "$root"
  sudo cp --remove-destination /etc/resolv.conf "$root/etc/resolv.conf"
  sudo mount --bind /dev "$root/dev"
  trap 'sudo umount "$root/dev"' EXIT
  sudo chroot "$root" bash -c "apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git tmux procps iproute2 >/dev/null && rm -rf /var/lib/apt/lists/* /var/cache/apt/*"
  sudo umount "$root/dev"
  trap - EXIT
  curl -fsSL "https://github.com/oven-sh/bun/releases/download/bun-v1.3.14/bun-linux-x64-baseline.zip" -o "$out/bun.zip"
  python3 -c "import zipfile; zipfile.ZipFile('$out/bun.zip').extractall('$out')"
  sudo install -m755 "$out/bun-linux-x64-baseline/bun" "$root/usr/bin/bun"
  sudo touch "$root/ready"
fi
new=$(cat image/box/* image/build.sh | sha256sum)
if [ "$new" != "$(cat "$out/version" 2>/dev/null)" ]; then
  sudo mkdir -p "$root/box" "$root/data"
  sudo cp -r image/box/. "$root/box/"
  sudo chmod +x "$root/box/init"
  rm -f "$out"/system.img "$out"/ready-*
  sudo mkfs.ext4 -q -d "$root" "$out/system.img" 700M
  sudo chown "$(id -u)" "$out/system.img"
  echo "$new" >"$out/version"
fi
disk() {
  rm -rf "$out/one"; mkdir "$out/one"; cat >"$out/one/fx"; chmod 755 "$out/one/fx"
  mkfs.ext4 -q -d "$out/one" "$out/fx-$1.img" 64M
}
if ! compgen -G 'builds/*.gz' >/dev/null && [ ! -f "$out/fx-release.img" ]; then
  curl -fsSL https://github.com/vercel-labs/fx/releases/latest/download/fx-linux-x86_64.tar.gz | tar xzO --wildcards '*fx' | disk release
fi
for f in builds/*.gz; do
  name=$(basename -- "$f" .gz)
  [ ! -f "$f" ] || [ "$out/fx-$name.img" -nt "$f" ] || gunzip -c "$f" | disk "$name"
done
echo "fx to test:" "$out"/fx-*.img
