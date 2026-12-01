#!/usr/bin/env bash
# Install the system packages the E2E files need on a CI runner: tmux, zsh,
# and fish, each only when the runner does not already have it.
#
# Usage: install-e2e-packages.sh <package-dir>
#
# <package-dir> holds the packages' .deb files. CI restores it from the copy
# that runs on main save, and apt installs from those files without reaching
# a package mirror, so a mirror that stalls cannot fail every E2E shard at
# once. When the directory has no .deb files, or apt cannot install the ones
# it has, apt downloads the packages into <package-dir> and installs them, as
# it did before there was a saved copy.
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: install-e2e-packages.sh <package-dir>" >&2
  exit 2
fi
mkdir -p "$1"
# apt reads an argument as a .deb file only when it is a path with a slash.
package_dir="$(cd "$1" && pwd)"

missing=()
command -v tmux >/dev/null 2>&1 || missing+=(tmux)
command -v zsh >/dev/null 2>&1 || missing+=(zsh)
# cli.test.ts runs the fish completion script only where fish is installed.
command -v fish >/dev/null 2>&1 || missing+=(fish)
if [ "${#missing[@]}" -eq 0 ]; then
  exit 0
fi

# Whether apt installs every missing package from the saved .deb files. It
# orders them by their dependencies, which dpkg -i does not, and downloads
# nothing while the files hold every package the runner lacks.
install_saved() {
  local name
  sudo timeout --kill-after=15s 3m apt-get \
    -o Dpkg::Use-Pty=0 \
    install -y "$package_dir"/*.deb || return 1
  for name in "${missing[@]}"; do
    command -v "$name" >/dev/null 2>&1 || return 1
  done
}

retry() {
  local attempt
  for attempt in 1 2; do
    if "$@"; then
      return 0
    fi
    if [ "$attempt" -lt 2 ]; then
      printf 'Dependency install attempt %s failed; retrying in 5s\n' "$attempt" >&2
      sleep 5
    fi
  done
  return 1
}

if compgen -G "$package_dir/*.deb" >/dev/null; then
  if install_saved; then
    printf 'Installed %s from the saved packages\n' "${missing[*]}"
    exit 0
  fi
  printf '::warning title=E2E saved packages did not install::apt could not install %s from the saved .deb files, so it downloads them. Change the cache key in ci.yml to save a new copy.\n' "${missing[*]}"
  rm -f "$package_dir"/*.deb
fi

# The Azure mirror can stall after APT has already fetched release
# metadata from the direct Ubuntu fallback. Prefer that fallback
# for the whole update when the runner's mirror list provides it.
if [ -f /etc/apt/apt-mirrors.txt ] &&
  grep -Eq '^https?://(archive|ports)\.ubuntu\.com/' /etc/apt/apt-mirrors.txt
then
  sudo sed -i '/:\/\/azure\..*ubuntu\.com\//d' /etc/apt/apt-mirrors.txt
fi
retry sudo timeout --kill-after=15s 4m apt-get \
  -o Acquire::Retries=3 \
  -o Acquire::http::Timeout=30 \
  -o Acquire::https::Timeout=30 \
  update
# apt downloads the .deb files into <package-dir> and keeps them there for the
# run on main that saves them.
retry sudo timeout --kill-after=15s 3m apt-get \
  -o Dpkg::Use-Pty=0 \
  -o Dir::Cache::archives="$package_dir" \
  -o APT::Keep-Downloaded-Packages=true \
  install -y "${missing[@]}"
# apt leaves its lock file and partial downloads beside the .deb files, and
# only root can read them, which would fail the cache save.
sudo rm -rf "$package_dir/lock" "$package_dir/partial"
printf 'Downloaded %s with apt\n' "${missing[*]}"
