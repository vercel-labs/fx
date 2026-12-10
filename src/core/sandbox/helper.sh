#!/bin/sh
set -u

runs_dir="${FX_SANDBOX_RUNS_DIR:-/tmp/fx-sandbox/runs}"
op="${1:-}"
shift || true

case "$op" in
  run)
    nonce="${1:-}"
    cwd="${2:-}"
    cmd="${3:-}"
    if [ -z "$nonce" ]; then
      exit 125
    fi
    umask 077
    mkdir -p "$runs_dir" || exit 125
    pgid_file="$runs_dir/$nonce.pgid"
    cancel_file="$runs_dir/$nonce.cancel"
    tmp_pgid="$pgid_file.tmp.$$"
    printf '%s\n' "$$" > "$tmp_pgid" && mv "$tmp_pgid" "$pgid_file" || {
      rm -f "$tmp_pgid"
      exit 125
    }
    if [ -f "$cancel_file" ]; then
      rm -f "$pgid_file" "$cancel_file"
      printf 'fxcancelled:%s\n' "$nonce" >&2
      exit 143
    fi
    if [ -n "$cwd" ] && [ -d "$cwd" ]; then
      CDPATH='' cd -- "$cwd" 2>/dev/null || true
    fi
    uptime_s=""
    boot_id=""
    if [ -r /proc/uptime ]; then
      IFS=' ' read -r uptime_s _ < /proc/uptime || uptime_s=""
    fi
    if [ -r /proc/sys/kernel/random/boot_id ]; then
      IFS= read -r boot_id < /proc/sys/kernel/random/boot_id || boot_id=""
    fi
    printf 'fxstart:%s:%s:%s:%s\n' "$nonce" "$$" "$uptime_s" "$boot_id" >&2
    sh -c "$cmd"
    rc=$?
    rm -f "$pgid_file"
    if [ -f "$cancel_file" ]; then
      rm -f "$cancel_file"
    fi
    printf 'fxexit:%s:%s\n' "$nonce" "$rc" >&2
    exit "$rc"
    ;;
  kill)
    nonce="${1:-}"
    if [ -z "$nonce" ]; then
      exit 1
    fi
    umask 077
    mkdir -p "$runs_dir" || exit 1
    pgid_file="$runs_dir/$nonce.pgid"
    cancel_file="$runs_dir/$nonce.cancel"
    tmp_cancel="$cancel_file.tmp.$$"
    : > "$tmp_cancel" && mv "$tmp_cancel" "$cancel_file" || {
      rm -f "$tmp_cancel"
      exit 1
    }
    if [ -f "$pgid_file" ]; then
      pgid=""
      IFS= read -r pgid < "$pgid_file" || pgid=""
      case "$pgid" in
        ''|*[!0-9]*) pgid="" ;;
      esac
      if [ -n "$pgid" ] && [ "$pgid" -gt 1 ] 2>/dev/null; then
        kill -TERM "-$pgid" 2>/dev/null || true
        i=0
        while [ "$i" -lt 10 ]; do
          kill -0 "-$pgid" 2>/dev/null || break
          sleep 0.05 2>/dev/null || sleep 1
          i=$((i + 1))
        done
        if kill -0 "-$pgid" 2>/dev/null; then
          kill -KILL "-$pgid" 2>/dev/null || true
        fi
      fi
    fi
    exit 0
    ;;
  *)
    exit 2
    ;;
esac
