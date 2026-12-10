#!/bin/sh
set -u

export COPYFILE_DISABLE=1

runs_dir="${FX_SANDBOX_RUNS_DIR:-/tmp/fx-sandbox/runs}"
fs_root="${FX_SANDBOX_FS_ROOT:-}"
repos_dir="${HOME:-/tmp}/.local/share/fx-sandbox/repos"
plain_dir="${HOME:-/tmp}/.local/share/fx-sandbox/plain"
op="${1:-}"
shift || true

map_path() {
  if [ -n "$fs_root" ]; then
    printf '%s%s' "$fs_root" "$1"
  else
    printf '%s' "$1"
  fi
}

ensure_dir() {
  d="$1"
  if [ -d "$d" ]; then
    return 0
  fi
  if mkdir -p "$d" 2>/dev/null; then
    return 0
  fi
  if command -v sudo >/dev/null 2>&1; then
    sudo mkdir -p "$d" && sudo chown "$(id -u):$(id -g)" "$d"
    return $?
  fi
  return 1
}

is_worktree() {
  wt="$1"
  [ -d "$wt" ] || return 1
  got=$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$got" ] || return 1
  wt_real=$(CDPATH='' cd -- "$wt" 2>/dev/null && pwd -P) || return 1
  got_real=$(CDPATH='' cd -- "$got" 2>/dev/null && pwd -P) || return 1
  [ "$wt_real" = "$got_real" ]
}

git_abs_dir() {
  git -C "$1" rev-parse --absolute-git-dir 2>/dev/null
}

git_common_dir() {
  wt="$1"
  cd_raw=$(git -C "$wt" rev-parse --git-common-dir 2>/dev/null) || return 1
  case "$cd_raw" in
    /*) printf '%s\n' "$cd_raw" ;;
    *) printf '%s/%s\n' "$wt" "$cd_raw" ;;
  esac
}

marker_read() {
  mf="$1"
  m_gen=0
  m_sha=""
  m_tree=""
  m_cwip=""
  m_applying=1
  [ -f "$mf" ] || return 1
  # shellcheck disable=SC1090
  . "$mf" 2>/dev/null || return 1
  [ -n "$m_sha" ] && [ -n "$m_tree" ]
}

marker_write() {
  mf="$1"
  gen="$2"
  sha="$3"
  tree="$4"
  cwip="$5"
  applying="$6"
  tmp="$mf.tmp.$$"
  printf 'm_gen=%s\nm_sha=%s\nm_tree=%s\nm_cwip=%s\nm_applying=%s\n' \
    "$gen" "$sha" "$tree" "$cwip" "$applying" > "$tmp" && mv "$tmp" "$mf"
}

worktree_tree() {
  wt="$1"
  inc_file="$2"
  gd=$(git_abs_dir "$wt") || return 1
  idx=$(git -C "$wt" rev-parse --git-path index 2>/dev/null) || return 1
  case "$idx" in
    /*) ;;
    *) idx="$wt/$idx" ;;
  esac
  tmp_idx="$gd/fx-sandbox-idx.$$"
  rm -f "$tmp_idx"
  if [ -f "$idx" ]; then
    cp "$idx" "$tmp_idx" || return 1
  fi
  if ! GIT_INDEX_FILE="$tmp_idx" git -C "$wt" add -A -- . >/dev/null 2>&1; then
    rm -f "$tmp_idx"
    return 1
  fi
  if [ -n "$inc_file" ] && [ -s "$inc_file" ]; then
    while IFS= read -r inc_p; do
      [ -n "$inc_p" ] || continue
      if [ -e "$wt/$inc_p" ] || [ -L "$wt/$inc_p" ]; then
        GIT_INDEX_FILE="$tmp_idx" git -C "$wt" add -f -- "$inc_p" >/dev/null 2>&1 || true
      fi
    done < "$inc_file"
  fi
  out_tree=$(GIT_INDEX_FILE="$tmp_idx" git -C "$wt" write-tree 2>/dev/null)
  rc=$?
  rm -f "$tmp_idx"
  [ "$rc" -eq 0 ] || return 1
  printf '%s\n' "$out_tree"
}

save_fast_index() {
  wt="$1"
  gd="$2"
  tree_oid="$3"
  fidx="$gd/fx-sandbox.index"
  tmp_fidx="$fidx.tmp.$$"
  rm -f "$tmp_fidx"
  if GIT_INDEX_FILE="$tmp_fidx" git -C "$wt" read-tree "$tree_oid" >/dev/null 2>&1; then
    GIT_INDEX_FILE="$tmp_fidx" git -C "$wt" update-index -q --refresh >/dev/null 2>&1 || true
    mv "$tmp_fidx" "$fidx" 2>/dev/null || rm -f "$tmp_fidx"
  else
    rm -f "$tmp_fidx"
  fi
}

is_clean_fast() {
  wt="$1"
  gd="$2"
  want_sha="$3"
  fidx="$gd/fx-sandbox.index"
  [ -f "$fidx" ] || return 1
  cur_head=$(git -C "$wt" rev-parse HEAD 2>/dev/null) || return 1
  [ "$cur_head" = "$want_sha" ] || return 1
  GIT_INDEX_FILE="$fidx" git -C "$wt" diff-files --quiet >/dev/null 2>&1 || return 1
  others=$(GIT_INDEX_FILE="$fidx" git -C "$wt" ls-files --others --exclude-standard 2>/dev/null) || return 1
  [ -z "$others" ]
}

emit_dirty() {
  nonce="$1"
  wt="$2"
  base_tree="$3"
  now_tree="$4"
  total=0
  # Use a temp file so the loop runs in the current shell and keeps $total.
  gd=$(git_abs_dir "$wt") || gd="/tmp"
  df="$gd/fx-sandbox-dirty.$$"
  git -C "$wt" diff --name-status --no-renames "$base_tree" "$now_tree" 2>/dev/null > "$df" || : > "$df"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    total=$((total + 1))
    if [ "$total" -le 20 ]; then
      printf 'fxdirty:%s:%s\n' "$nonce" "$line" >&2
    fi
  done < "$df"
  rm -f "$df"
  if [ "$total" -eq 0 ]; then
    printf 'fxdirty:%s:M\tHEAD\n' "$nonce" >&2
    total=1
  fi
  printf 'fxdirtycount:%s:%s\n' "$nonce" "$total" >&2
}

write_exclude_rules() {
  repo="$1"
  exc_src="$2"
  [ -s "$exc_src" ] || return 0
  common=$(git_common_dir "$repo") || return 0
  target="$common/info/exclude"
  mkdir -p "$(dirname -- "$target")" || return 0
  start_m="# >>> fx-sandbox: ignore rules from host"
  end_m="# <<< fx-sandbox"
  tmp="$target.tmp.$$"
  if [ -f "$target" ]; then
    awk -v s="$start_m" -v e="$end_m" '
      $0 == s { skip = 1; next }
      $0 == e { skip = 0; next }
      !skip { print }
    ' "$target" > "$tmp"
  else
    : > "$tmp"
  fi
  {
    printf '\n%s\n' "$start_m"
    cat "$exc_src"
    printf '\n%s\n' "$end_m"
  } >> "$tmp"
  mv "$tmp" "$target"
}

https_origin() {
  u="$1"
  case "$u" in
    git@github.com:*) u="https://github.com/${u#git@github.com:}" ;;
    ssh://git@github.com/*) u="https://github.com/${u#ssh://git@github.com/}" ;;
    http://*@*|https://*@*)
      scheme="${u%%://*}"
      rest="${u#*://}"
      auth="${rest%%/*}"
      path_part=""
      case "$rest" in
        */*) path_part="/${rest#*/}" ;;
      esac
      host="${auth##*@}"
      if [ -n "$host" ]; then
        u="${scheme}://${host}${path_part}"
      else
        u=""
      fi
      ;;
  esac
  printf '%s' "$u"
}

repo_slug() {
  key_in="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    printf '%s' "$key_in" | sha256sum | cut -c1-16
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s' "$key_in" | shasum -a 256 | cut -c1-16
  else
    printf '%s' "$key_in" | cksum | awk '{print $1}'
  fi
}

ensure_base_repo() {
  wt="$1"
  origin="$2"
  if is_worktree "$wt"; then
    printf '%s\n' "$wt"
    return 0
  fi
  mkdir -p "$repos_dir" || return 1
  norm_origin=""
  if [ -n "$origin" ] && [ "$origin" != "-" ]; then
    norm_origin=$(https_origin "$origin")
  fi
  slug=$(repo_slug "${norm_origin:-$wt}")
  base="$repos_dir/$slug.git"
  if [ ! -d "$base" ]; then
    git init -q --bare "$base" || return 1
    if [ -n "$norm_origin" ]; then
      git -C "$base" remote add origin "$norm_origin" 2>/dev/null || true
      git -C "$base" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*' 2>/dev/null || true
    fi
  fi
  printf '%s\n' "$base"
}

case "$op" in
  run)
    nonce="${1:-}"
    expected_gen="${2:-0}"
    top_raw="${3:-}"
    cwd_raw="${4:-}"
    want_sha="${5:-}"
    want_tree="${6:-}"
    no_copy="${7:-1}"
    cmd="${8:-}"
    if [ -z "$nonce" ]; then
      exit 125
    fi
    umask 077
    mkdir -p "$runs_dir" || exit 125

    top=$(map_path "$top_raw")
    cwd=$(map_path "$cwd_raw")
    use_flock=0
    gd=""
    mf=""
    inc_file=""

    if [ "$no_copy" = "0" ]; then
      if ! is_worktree "$top"; then
        printf 'fxneedcopy:%s:missing\n' "$nonce" >&2
        exit 125
      fi
      gd=$(git_abs_dir "$top") || {
        printf 'fxneedcopy:%s:missing\n' "$nonce" >&2
        exit 125
      }
      lock_file="$gd/fx-sandbox.lock"
      if command -v flock >/dev/null 2>&1; then
        exec 9>>"$lock_file"
        flock -s 9 || {
          printf 'fxbusy:%s\n' "$nonce" >&2
          exit 125
        }
        use_flock=1
      fi
      mf="$gd/fx-sandbox.marker"
      inc_file="$gd/fx-sandbox.includes"
      if ! marker_read "$mf"; then
        printf 'fxneedcopy:%s:missing\n' "$nonce" >&2
        exit 125
      fi
      if [ "$m_applying" != "0" ]; then
        printf 'fxneedcopy:%s:applying\n' "$nonce" >&2
        exit 125
      fi
      if [ "$expected_gen" != "0" ] && [ "$m_gen" != "$expected_gen" ]; then
        printf 'fxstale:%s\n' "$nonce" >&2
        exit 125
      fi
      if ! is_clean_fast "$top" "$gd" "$m_sha"; then
        cur_head=$(git -C "$top" rev-parse HEAD 2>/dev/null || true)
        cur_tree=$(worktree_tree "$top" "$inc_file" || true)
        if [ "$cur_head" != "$m_sha" ] || [ "$cur_tree" != "$m_tree" ]; then
          emit_dirty "$nonce" "$top" "$m_tree" "${cur_tree:-$m_tree}"
          exit 125
        fi
        save_fast_index "$top" "$gd" "$m_tree"
      fi
      if [ -n "$want_sha" ] && [ "$want_sha" != "-" ] && [ "$m_sha" != "$want_sha" ]; then
        printf 'fxneedcopy:%s:mismatch\n' "$nonce" >&2
        exit 125
      fi
      if [ -n "$want_tree" ] && [ "$want_tree" != "-" ] && [ "$m_tree" != "$want_tree" ]; then
        printf 'fxneedcopy:%s:mismatch\n' "$nonce" >&2
        exit 125
      fi
    fi

    pgid_file="$runs_dir/$nonce.pgid"
    cancel_file="$runs_dir/$nonce.cancel"
    tmp_pgid="$pgid_file.tmp.$$"
    if ! printf '%s\n' "$$" > "$tmp_pgid" || ! mv "$tmp_pgid" "$pgid_file"; then
      rm -f "$tmp_pgid"
      exit 125
    fi
    if [ -f "$cancel_file" ]; then
      rm -f "$pgid_file" "$cancel_file"
      printf 'fxcancelled:%s\n' "$nonce" >&2
      exit 143
    fi

    run_dir="$cwd"
    if [ "$no_copy" = "0" ]; then
      if [ -n "$run_dir" ] && [ ! -d "$run_dir" ]; then
        printf 'fxerr:%s:working directory does not exist in the sandbox copy (it may be gitignored or empty): %s\n' "$nonce" "$cwd_raw" >&2
        exit 125
      fi
    else
      if [ ! -d "$run_dir" ] && [ -n "$top" ] && [ -d "$top" ]; then
        run_dir="$top"
      fi
    fi
    if [ -n "$run_dir" ] && [ -d "$run_dir" ]; then
      CDPATH='' cd -- "$run_dir" 2>/dev/null || true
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
    if [ "$use_flock" -eq 1 ]; then
      sh -c "$cmd" 9>&-
    else
      sh -c "$cmd"
    fi
    rc=$?
    rm -f "$pgid_file"
    if [ -f "$cancel_file" ]; then
      rm -f "$cancel_file"
    fi

    if [ "$no_copy" = "0" ] && [ -n "$gd" ] && [ -n "$m_tree" ]; then
      if ! is_clean_fast "$top" "$gd" "$m_sha"; then
        after_head=$(git -C "$top" rev-parse HEAD 2>/dev/null || true)
        after_tree=$(worktree_tree "$top" "$inc_file" || true)
        if [ "$after_head" != "$m_sha" ] || [ "$after_tree" != "$m_tree" ]; then
          printf 'fxchanged:%s\n' "$nonce" >&2
        fi
      fi
    fi

    printf 'fxexit:%s:%s\n' "$nonce" "$rc" >&2
    exit "$rc"
    ;;

  apply)
    nonce="${1:-}"
    top_raw="${2:-}"
    sha="${3:-}"
    want_tree="${4:-}"
    cwip="${5:-}"
    origin="${6:-}"
    payload_raw="${7:-}"
    force="${8:-0}"
    if [ -z "$nonce" ] || [ -z "$top_raw" ] || [ -z "$sha" ] || [ -z "$cwip" ]; then
      printf 'fxerr:%s:missing apply arguments\n' "$nonce" >&2
      exit 125
    fi
    umask 077
    top=$(map_path "$top_raw")
    payload=$(map_path "$payload_raw")
    unpack_dir="$(dirname -- "$payload")/unpack-$nonce"
    mkdir -p "$unpack_dir" || {
      printf 'fxerr:%s:cannot create unpack dir\n' "$nonce" >&2
      exit 125
    }
    trap 'rm -rf "$unpack_dir" "$payload"' EXIT

    if [ ! -f "$payload" ] || ! tar -xf "$payload" -C "$unpack_dir" 2>/dev/null; then
      printf 'fxerr:%s:failed to unpack copy payload\n' "$nonce" >&2
      exit 125
    fi
    bundle_file="$unpack_dir/bundle"
    exclude_file="$unpack_dir/exclude"
    new_inc_file="$unpack_dir/includes"

    base=$(ensure_base_repo "$top" "$origin") || {
      printf 'fxerr:%s:failed to prepare base repository\n' "$nonce" >&2
      exit 125
    }
    if [ -s "$exclude_file" ]; then
      write_exclude_rules "$base" "$exclude_file"
    fi

    if [ -f "$bundle_file" ]; then
      ref="refs/fx-sandbox/$nonce"
      fetch_err=$(git -C "$base" fetch -q "$bundle_file" "+$ref:$ref" 2>&1)
      fetch_rc=$?
      if [ "$fetch_rc" -ne 0 ] && [ -n "$origin" ] && [ "$origin" != "-" ]; then
        git -C "$base" fetch -q origin >/dev/null 2>&1 || true
        fetch_err=$(git -C "$base" fetch -q "$bundle_file" "+$ref:$ref" 2>&1)
        fetch_rc=$?
      fi
      if [ "$fetch_rc" -ne 0 ]; then
        case "$fetch_err" in
          *prerequisite*|*lacks*|*"does not have"*)
            printf 'fxprereq:%s\n' "$nonce" >&2
            exit 125
            ;;
        esac
        printf 'fxerr:%s:bundle fetch failed: %s\n' "$nonce" "$(printf '%s' "$fetch_err" | tr '\n' ' ' | cut -c1-200)" >&2
        exit 125
      fi
      git -C "$base" update-ref -d "$ref" >/dev/null 2>&1 || true
    fi

    if ! git -C "$base" cat-file -e "${cwip}^{commit}" 2>/dev/null; then
      printf 'fxerr:%s:missing copy commit\n' "$nonce" >&2
      exit 125
    fi

    if ! is_worktree "$top"; then
      if [ -e "$top" ] && [ -n "$(ls -A "$top" 2>/dev/null)" ]; then
        printf 'fxerr:%s:path exists and is not a git worktree\n' "$nonce" >&2
        exit 125
      fi
      ensure_dir "$(dirname -- "$top")" || {
        printf 'fxerr:%s:cannot create worktree parent directory\n' "$nonce" >&2
        exit 125
      }
      git -C "$base" worktree add -q --detach --no-checkout "$top" "$sha" 2>/dev/null || {
        printf 'fxerr:%s:git worktree add failed\n' "$nonce" >&2
        exit 125
      }
    fi

    gd=$(git_abs_dir "$top") || {
      printf 'fxerr:%s:cannot resolve git dir\n' "$nonce" >&2
      exit 125
    }
    lock_file="$gd/fx-sandbox.lock"
    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$lock_file"
      if ! flock -x -n 9; then
        printf 'fxbusy:%s\n' "$nonce" >&2
        exit 125
      fi
    fi

    mf="$gd/fx-sandbox.marker"
    inc_file="$gd/fx-sandbox.includes"
    old_gen=0
    if marker_read "$mf"; then
      old_gen="$m_gen"
      if [ "$force" != "1" ] && [ "$m_applying" = "0" ]; then
        if ! is_clean_fast "$top" "$gd" "$m_sha"; then
          cur_head=$(git -C "$top" rev-parse HEAD 2>/dev/null || true)
          cur_tree=$(worktree_tree "$top" "$inc_file" || true)
          if [ "$cur_head" != "$m_sha" ] || [ "$cur_tree" != "$m_tree" ]; then
            same_as_want=0
            if [ "$cur_head" = "$sha" ]; then
              want_check=$(worktree_tree "$top" "$new_inc_file" || true)
              if [ "$want_check" = "$want_tree" ]; then
                same_as_want=1
              fi
            fi
            if [ "$same_as_want" -eq 0 ]; then
              emit_dirty "$nonce" "$top" "$m_tree" "${cur_tree:-$m_tree}"
              exit 125
            fi
          fi
        fi
      fi
    fi

    marker_write "$mf" "$old_gen" "$sha" "$want_tree" "$cwip" 1 || {
      printf 'fxerr:%s:failed to write applying marker\n' "$nonce" >&2
      exit 125
    }

    git -C "$top" checkout -q --detach --force "$sha" >/dev/null 2>&1 || {
      printf 'fxerr:%s:git checkout failed\n' "$nonce" >&2
      exit 125
    }
    git -C "$top" clean -q -fd >/dev/null 2>&1 || true
    git -C "$top" read-tree -u --reset "$cwip" >/dev/null 2>&1 || {
      printf 'fxerr:%s:git read-tree failed\n' "$nonce" >&2
      exit 125
    }
    git -C "$top" reset -q >/dev/null 2>&1 || true

    if [ -s "$new_inc_file" ]; then
      cp "$new_inc_file" "$inc_file.tmp.$$" && mv "$inc_file.tmp.$$" "$inc_file"
    else
      rm -f "$inc_file"
    fi

    now_tree=$(worktree_tree "$top" "$inc_file") || {
      printf 'fxerr:%s:failed to compute applied tree\n' "$nonce" >&2
      exit 125
    }
    save_fast_index "$top" "$gd" "$now_tree"
    new_gen=$((old_gen + 1))
    marker_write "$mf" "$new_gen" "$sha" "$now_tree" "$cwip" 0 || {
      printf 'fxerr:%s:failed to finalize marker\n' "$nonce" >&2
      exit 125
    }
    match=0
    if [ "$now_tree" = "$want_tree" ]; then
      match=1
    fi
    printf 'fxapplied:%s:%s:%s:%s\n' "$nonce" "$new_gen" "$now_tree" "$match" >&2
    exit 0
    ;;

  patch)
    nonce="${1:-}"
    top_raw="${2:-}"
    top=$(map_path "$top_raw")
    if ! is_worktree "$top"; then
      printf 'fxerr:%s:no copy of this worktree in the sandbox yet\n' "$nonce" >&2
      exit 125
    fi
    gd=$(git_abs_dir "$top") || {
      printf 'fxerr:%s:cannot resolve git dir\n' "$nonce" >&2
      exit 125
    }
    lock_file="$gd/fx-sandbox.lock"
    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$lock_file"
      flock -s 9 || {
        printf 'fxbusy:%s\n' "$nonce" >&2
        exit 125
      }
    fi
    mf="$gd/fx-sandbox.marker"
    inc_file="$gd/fx-sandbox.includes"
    if ! marker_read "$mf" || [ "$m_applying" != "0" ]; then
      printf 'fxerr:%s:no completed copy of this worktree in the sandbox yet\n' "$nonce" >&2
      exit 125
    fi
    now_tree=$(worktree_tree "$top" "$inc_file") || {
      printf 'fxerr:%s:failed to compute sandbox tree\n' "$nonce" >&2
      exit 125
    }
    if [ "$now_tree" != "$m_tree" ]; then
      df="$gd/fx-sandbox-files.$$"
      git -C "$top" diff --name-status --no-renames "$m_tree" "$now_tree" 2>/dev/null > "$df" || : > "$df"
      while IFS= read -r line; do
        [ -n "$line" ] || continue
        printf 'fxfiles:%s:%s\n' "$nonce" "$line" >&2
      done < "$df"
      rm -f "$df"
      git -C "$top" diff --binary --full-index --no-renames "$m_tree" "$now_tree"
    fi
    printf 'fxpatchdone:%s:%s\n' "$nonce" "$now_tree" >&2
    exit 0
    ;;

  mark)
    nonce="${1:-}"
    top_raw="${2:-}"
    expected_tree="${3:-}"
    top=$(map_path "$top_raw")
    if ! is_worktree "$top"; then
      printf 'fxmarked:%s:mismatch\n' "$nonce" >&2
      exit 0
    fi
    gd=$(git_abs_dir "$top") || {
      printf 'fxmarked:%s:mismatch\n' "$nonce" >&2
      exit 0
    }
    lock_file="$gd/fx-sandbox.lock"
    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$lock_file"
      if ! flock -x -n 9; then
        printf 'fxbusy:%s\n' "$nonce" >&2
        exit 125
      fi
    fi
    mf="$gd/fx-sandbox.marker"
    inc_file="$gd/fx-sandbox.includes"
    if ! marker_read "$mf" || [ "$m_applying" != "0" ]; then
      printf 'fxmarked:%s:mismatch\n' "$nonce" >&2
      exit 0
    fi
    cur_tree=$(worktree_tree "$top" "$inc_file" || true)
    if [ "$cur_tree" != "$expected_tree" ]; then
      printf 'fxmarked:%s:mismatch\n' "$nonce" >&2
      exit 0
    fi
    cur_head=$(git -C "$top" rev-parse HEAD 2>/dev/null || printf '%s' "$m_sha")
    save_fast_index "$top" "$gd" "$cur_tree"
    marker_write "$mf" "$m_gen" "$cur_head" "$cur_tree" "$m_cwip" 0 || {
      printf 'fxmarked:%s:mismatch\n' "$nonce" >&2
      exit 0
    }
    printf 'fxmarked:%s:ok\n' "$nonce" >&2
    exit 0
    ;;

  tar)
    nonce="${1:-}"
    base_raw="${2:-}"
    out_raw="${3:-}"
    optional="${4:-0}"
    shift 4 || {
      printf 'fxerr:%s:missing tar arguments\n' "$nonce" >&2
      exit 125
    }
    umask 077
    base_dir=$(map_path "$base_raw")
    out_path=$(map_path "$out_raw")
    if [ ! -d "$base_dir" ]; then
      if [ "$optional" = "1" ]; then
        printf 'fxtardone:%s:\n' "$nonce" >&2
        exit 0
      fi
      printf 'fxerr:%s:sandbox folder does not exist\n' "$nonce" >&2
      exit 125
    fi
    mkdir -p "$(dirname -- "$out_path")" || {
      printf 'fxerr:%s:cannot create archive directory\n' "$nonce" >&2
      exit 125
    }
    # Filter requested paths in positional parameters so filenames with spaces,
    # leading dashes, or literal newlines are passed intact to tar without -T splitting.
    arg_count=$#
    arg_idx=0
    while [ "$arg_idx" -lt "$arg_count" ]; do
      rel="$1"
      shift
      arg_idx=$((arg_idx + 1))
      case "$rel" in
        ''|/*|..|../*|*/..|*/../*)
          printf 'fxerr:%s:unsafe path %s\n' "$nonce" "$(printf '%s' "$rel" | tr '\n\r' '  ')" >&2
          exit 125
          ;;
      esac
      if [ -e "$base_dir/$rel" ] || [ -L "$base_dir/$rel" ]; then
        set -- "$@" "$rel"
      elif [ "$optional" != "1" ]; then
        printf 'fxerr:%s:%s does not exist in the sandbox\n' "$nonce" "$(printf '%s' "$rel" | tr '\n\r' '  ')" >&2
        exit 125
      fi
    done
    if [ "$#" -eq 0 ]; then
      printf 'fxtardone:%s:\n' "$nonce" >&2
      exit 0
    fi
    if ! (CDPATH='' cd -- "$base_dir" && tar -czf "$out_path" -- "$@" 2>/dev/null); then
      rm -f "$out_path"
      printf 'fxerr:%s:failed to create archive\n' "$nonce" >&2
      exit 125
    fi
    printf 'fxtardone:%s:%s\n' "$nonce" "$out_raw" >&2
    exit 0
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
    if ! : > "$tmp_cancel" || ! mv "$tmp_cancel" "$cancel_file"; then
      rm -f "$tmp_cancel"
      exit 1
    fi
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

  rmtmp)
    target_raw="${1:-}"
    case "$target_raw" in
      /tmp/fx-sandbox/out/*|/tmp/fx-sandbox/in/*)
        target=$(map_path "$target_raw")
        rm -f "$target"
        ;;
    esac
    exit 0
    ;;

  apply-plain)
    nonce="${1:-}"
    top_raw="${2:-}"
    want_digest="${3:-}"
    base_digest="${4:-}"
    payload_raw="${5:-}"
    force="${6:-0}"
    if [ -z "$nonce" ] || [ -z "$top_raw" ] || [ -z "$want_digest" ] || [ -z "$payload_raw" ]; then
      printf 'fxerr:%s:missing apply-plain arguments\n' "$nonce" >&2
      exit 125
    fi
    umask 077
    top=$(map_path "$top_raw")
    payload=$(map_path "$payload_raw")
    unpack_dir="$(dirname -- "$payload")/unpack-plain-$nonce"
    mkdir -p "$unpack_dir" || {
      printf 'fxerr:%s:cannot create unpack dir\n' "$nonce" >&2
      exit 125
    }
    trap 'rm -rf "$unpack_dir" "$payload"' EXIT

    if [ ! -f "$payload" ] || ! tar -xf "$payload" -C "$unpack_dir" 2>/dev/null; then
      printf 'fxerr:%s:failed to unpack plain copy payload\n' "$nonce" >&2
      exit 125
    fi

    mkdir -p "$plain_dir" || {
      printf 'fxerr:%s:cannot create plain state dir\n' "$nonce" >&2
      exit 125
    }
    pslug=$(repo_slug "$top_raw")
    plock="$plain_dir/$pslug.lock"
    pmf="$plain_dir/$pslug.marker"
    pman="$plain_dir/$pslug.manifest"

    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$plock"
      if ! flock -x -n 9; then
        printf 'fxbusy:%s\n' "$nonce" >&2
        exit 125
      fi
    fi

    pm_gen=0
    pm_digest=""
    pm_applying=1
    pm_exists=0
    if [ -f "$pmf" ]; then
      pm_exists=1
      while IFS='=' read -r pk pv; do
        case "$pk" in
          pm_gen) pm_gen="$pv" ;;
          pm_digest) pm_digest="$pv" ;;
          pm_applying) pm_applying="$pv" ;;
        esac
      done < "$pmf"
    fi

    if [ "$force" != "1" ] && [ "$base_digest" != "-" ]; then
      if [ "$pm_exists" -eq 0 ] || [ "$pm_applying" != "0" ] || [ "$pm_digest" != "$base_digest" ] || [ ! -d "$top" ]; then
        printf 'fxneedfull:%s\n' "$nonce" >&2
        exit 125
      fi
    fi

    changed_meta="$unpack_dir/meta/changed.txt"
    deleted_meta="$unpack_dir/meta/deleted.txt"
    dirs_meta="$unpack_dir/meta/dirs.txt"
    [ -f "$changed_meta" ] || : > "$changed_meta"
    [ -f "$deleted_meta" ] || : > "$deleted_meta"
    [ -f "$dirs_meta" ] || : > "$dirs_meta"

    # Fast batch path for large plain copies (>200 files) avoids per-file shell forks
    # while enforcing the exact same path validation, symlink guard, and SHA-256 check.
    changed_count=$(wc -l < "$changed_meta" | awk '{print $1}')
    deleted_count=$(wc -l < "$deleted_meta" | awk '{print $1}')
    if [ $((changed_count + deleted_count)) -gt 200 ] && command -v python3 >/dev/null 2>&1; then
      ensure_dir "$top" || {
        printf 'fxerr:%s:cannot create sandbox plain folder\n' "$nonce" >&2
        exit 125
      }
      python3 - "$nonce" "$top" "$unpack_dir" "$pman" "$pmf" "$pm_gen" "$want_digest" "$base_digest" "$force" <<'PYEOF'
import hashlib, os, shutil, stat, sys

nonce, top, unpack_dir, pman, pmf, pm_gen_s, want_digest, base_digest, force_s = sys.argv[1:10]
force = force_s == "1"
pm_gen = int(pm_gen_s)

def decode_helper_path(enc):
    out = bytearray()
    i = 0
    n = len(enc)
    while i < n:
        ch = enc[i]
        if ch == "\\":
            if i + 4 >= n or enc[i + 1] != "0":
                return None
            val = int(enc[i + 2 : i + 5], 8)
            if val == 0:
                return None
            out.append(val)
            i += 5
        else:
            out.append(ord(ch))
            i += 1
    return os.fsdecode(bytes(out))

def is_safe_rel(rel):
    if not rel or rel.startswith("/"):
        return False
    for seg in rel.split("/"):
        if seg in ("", ".", "..", ".git"):
            return False
    return True

def has_symlink_ancestor(base, rel):
    parts = rel.split("/")[:-1]
    cur = base
    for seg in parts:
        cur = os.path.join(cur, seg)
        if os.path.islink(cur):
            return True
    return False

def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(65536)
            if not b:
                break
            h.update(b)
    return h.hexdigest()

manifest = {}
if os.path.isfile(pman):
    with open(pman, "r", encoding="utf-8", errors="surrogateescape") as f:
        for line in f:
            parts = line.rstrip("\n").split(" ")
            if len(parts) >= 2:
                manifest[parts[0]] = parts[1]

changed = []
with open(os.path.join(unpack_dir, "meta", "changed.txt"), "r", encoding="utf-8", errors="surrogateescape") as f:
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        idx, new_sha, exec_bit, enc = line.split(" ", 3)
        rel = decode_helper_path(enc)
        if rel is None or not is_safe_rel(rel):
            sys.stderr.write(f"fxerr:{nonce}:unsafe path in plain copy payload\n")
            sys.exit(125)
        changed.append((idx, new_sha, exec_bit == "1", enc, rel))

deleted = []
with open(os.path.join(unpack_dir, "meta", "deleted.txt"), "r", encoding="utf-8", errors="surrogateescape") as f:
    for line in f:
        enc = line.rstrip("\n")
        if not enc:
            continue
        rel = decode_helper_path(enc)
        if rel is None or not is_safe_rel(rel):
            sys.stderr.write(f"fxerr:{nonce}:unsafe delete path in plain copy payload\n")
            sys.exit(125)
        deleted.append((enc, rel))

dirs = []
with open(os.path.join(unpack_dir, "meta", "dirs.txt"), "r", encoding="utf-8", errors="surrogateescape") as f:
    for line in f:
        enc = line.rstrip("\n")
        if not enc:
            continue
        rel = decode_helper_path(enc)
        if rel is not None and is_safe_rel(rel):
            dirs.append(rel)

if not force:
    dirty = []
    dirty_total = 0
    for _idx, new_sha, _ex, enc, rel in changed:
        old_sha = manifest.get(enc)
        target = os.path.join(top, rel)
        conflict = None
        if has_symlink_ancestor(top, rel):
            conflict = "M"
        else:
            try:
                st = os.lstat(target)
            except FileNotFoundError:
                st = None
            if st is not None:
                mode = st.st_mode
                if stat.S_ISLNK(mode) or stat.S_ISDIR(mode) or not stat.S_ISREG(mode):
                    conflict = "M"
                else:
                    cur_sha = sha256_file(target)
                    if old_sha is not None:
                        if cur_sha != old_sha and cur_sha != new_sha:
                            conflict = "M"
                    elif cur_sha != new_sha:
                        conflict = "A"
        if conflict:
            dirty_total += 1
            if len(dirty) < 20:
                safe = rel.replace("\n", " ").replace("\r", " ").replace("\t", " ")
                dirty.append(f"{conflict}\t{safe}")

    for enc, rel in deleted:
        old_sha = manifest.get(enc)
        target = os.path.join(top, rel)
        conflict = None
        if has_symlink_ancestor(top, rel):
            conflict = "M"
        else:
            try:
                st = os.lstat(target)
            except FileNotFoundError:
                st = None
            if st is not None:
                mode = st.st_mode
                if stat.S_ISLNK(mode) or stat.S_ISDIR(mode) or not stat.S_ISREG(mode):
                    conflict = "M"
                else:
                    cur_sha = sha256_file(target)
                    if old_sha is None or cur_sha != old_sha:
                        conflict = "M"
        if conflict:
            dirty_total += 1
            if len(dirty) < 20:
                safe = rel.replace("\n", " ").replace("\r", " ").replace("\t", " ")
                dirty.append(f"{conflict}\t{safe}")

    if dirty_total > 0:
        for d in dirty:
            sys.stderr.write(f"fxdirty:{nonce}:{d}\n")
        sys.stderr.write(f"fxdirtycount:{nonce}:{dirty_total}\n")
        sys.exit(125)

tmp_pmf = f"{pmf}.tmp.{os.getpid()}"
with open(tmp_pmf, "w", encoding="utf-8") as f:
    f.write(f"pm_gen={pm_gen}\npm_digest={want_digest}\npm_applying=1\n")
os.replace(tmp_pmf, pmf)

for rel in dirs:
    dtarget = os.path.join(top, rel)
    if os.path.islink(dtarget):
        if force:
            os.unlink(dtarget)
        else:
            continue
    os.makedirs(dtarget, exist_ok=True)

created_parents = set()
for idx, _new_sha, is_exec, _enc, rel in changed:
    target = os.path.join(top, rel)
    parent = os.path.dirname(target)
    if parent not in created_parents:
        cur = top
        for seg in rel.split("/")[:-1]:
            cur = os.path.join(cur, seg)
            if os.path.islink(cur):
                os.unlink(cur)
        os.makedirs(parent, exist_ok=True)
        created_parents.add(parent)
    if os.path.islink(target):
        os.unlink(target)
    elif os.path.isdir(target):
        shutil.rmtree(target)
    src = os.path.join(unpack_dir, "files", idx)
    try:
        os.replace(src, target)
    except OSError:
        shutil.move(src, target)
    os.chmod(target, 0o755 if is_exec else 0o644)

for _enc, rel in deleted:
    target = os.path.join(top, rel)
    if os.path.islink(target) or os.path.isfile(target):
        os.unlink(target)

if base_digest == "-" and force:
    new_manifest = {enc: new_sha for _idx, new_sha, _ex, enc, _rel in changed}
else:
    new_manifest = dict(manifest)
    for enc, _rel in deleted:
        new_manifest.pop(enc, None)
    for _idx, new_sha, _ex, enc, _rel in changed:
        new_manifest[enc] = new_sha

tmp_pman = f"{pman}.tmp.{os.getpid()}"
with open(tmp_pman, "w", encoding="utf-8", errors="surrogateescape") as f:
    for k, v in new_manifest.items():
        f.write(f"{k} {v}\n")
os.replace(tmp_pman, pman)

new_gen = pm_gen + 1
with open(tmp_pmf, "w", encoding="utf-8") as f:
    f.write(f"pm_gen={new_gen}\npm_digest={want_digest}\npm_applying=0\n")
os.replace(tmp_pmf, pmf)
sys.stderr.write(f"fxapplied:{nonce}:{new_gen}:{want_digest}:1\n")
PYEOF
      exit $?
    fi

    # Join existing sandbox manifest once with changed and deleted lists.
    check_changed="$unpack_dir/check_changed.txt"
    check_deleted="$unpack_dir/check_deleted.txt"
    if [ -f "$pman" ]; then
      awk 'NR==FNR { m[$1]=$2; next } { old=($4 in m ? m[$4] : "-"); print $1, $2, $3, old, $4 }' "$pman" "$changed_meta" > "$check_changed"
      awk 'NR==FNR { m[$1]=$2; next } { old=($1 in m ? m[$1] : "-"); print old, $1 }' "$pman" "$deleted_meta" > "$check_deleted"
    else
      awk '{ print $1, $2, $3, "-", $4 }' "$changed_meta" > "$check_changed"
      awk '{ print "-", $1 }' "$deleted_meta" > "$check_deleted"
    fi

    # Pre-check every path for safety and (when force=0) per-file hash conflicts
    # BEFORE mutating any file in the sandbox copy.
    dirty_file="$unpack_dir/dirty.txt"
    : > "$dirty_file"
    dirty_total=0

    while IFS=' ' read -r _idx new_sha _exec old_sha enc; do
      [ -n "$enc" ] || continue
      rel=$(printf '%b' "${enc}x")
      rel=${rel%x}
      case "$rel" in
        ''|/*|..|../*|*/..|*/../*|.git|.git/*|*/.git|*/.git/*)
          printf 'fxerr:%s:unsafe path in plain copy payload\n' "$nonce" >&2
          exit 125
          ;;
      esac
      if [ "$force" = "1" ]; then
        continue
      fi
      # Check ancestor symlinks inside $top.
      sym_anc=0
      case "$rel" in
        */*)
          cur="$top"
          rest_p="${rel%/*}"
          while [ -n "$rest_p" ]; do
            case "$rest_p" in
              */*) seg="${rest_p%%/*}"; rest_p="${rest_p#*/}" ;;
              *) seg="$rest_p"; rest_p="" ;;
            esac
            cur="$cur/$seg"
            if [ -L "$cur" ]; then
              sym_anc=1
              break
            fi
          done
          ;;
      esac
      target="$top/$rel"
      conflict=""
      if [ "$sym_anc" -eq 1 ] || [ -L "$target" ] || [ -d "$target" ]; then
        conflict="M"
      elif [ -f "$target" ]; then
        if command -v sha256sum >/dev/null 2>&1; then
          cur_sha=$(sha256sum < "$target" 2>/dev/null | awk '{print $1}')
        else
          cur_sha=$(shasum -a 256 < "$target" 2>/dev/null | awk '{print $1}')
        fi
        if [ "$old_sha" != "-" ]; then
          if [ "$cur_sha" != "$old_sha" ] && [ "$cur_sha" != "$new_sha" ]; then
            conflict="M"
          fi
        else
          if [ "$cur_sha" != "$new_sha" ]; then
            conflict="A"
          fi
        fi
      elif [ -e "$target" ]; then
        conflict="M"
      fi
      if [ -n "$conflict" ]; then
        dirty_total=$((dirty_total + 1))
        if [ "$dirty_total" -le 20 ]; then
          safe_disp=$(printf '%s' "$rel" | tr '\n\r\t' '   ')
          printf '%s\t%s\n' "$conflict" "$safe_disp" >> "$dirty_file"
        fi
      fi
    done < "$check_changed"

    while IFS=' ' read -r old_sha enc; do
      [ -n "$enc" ] || continue
      rel=$(printf '%b' "${enc}x")
      rel=${rel%x}
      case "$rel" in
        ''|/*|..|../*|*/..|*/../*|.git|.git/*|*/.git|*/.git/*)
          printf 'fxerr:%s:unsafe delete path in plain copy payload\n' "$nonce" >&2
          exit 125
          ;;
      esac
      if [ "$force" = "1" ]; then
        continue
      fi
      sym_anc=0
      case "$rel" in
        */*)
          cur="$top"
          rest_p="${rel%/*}"
          while [ -n "$rest_p" ]; do
            case "$rest_p" in
              */*) seg="${rest_p%%/*}"; rest_p="${rest_p#*/}" ;;
              *) seg="$rest_p"; rest_p="" ;;
            esac
            cur="$cur/$seg"
            if [ -L "$cur" ]; then
              sym_anc=1
              break
            fi
          done
          ;;
      esac
      target="$top/$rel"
      conflict=""
      if [ "$sym_anc" -eq 1 ] || [ -L "$target" ] || [ -d "$target" ]; then
        conflict="M"
      elif [ -f "$target" ]; then
        if command -v sha256sum >/dev/null 2>&1; then
          cur_sha=$(sha256sum < "$target" 2>/dev/null | awk '{print $1}')
        else
          cur_sha=$(shasum -a 256 < "$target" 2>/dev/null | awk '{print $1}')
        fi
        if [ "$old_sha" = "-" ] || [ "$cur_sha" != "$old_sha" ]; then
          conflict="M"
        fi
      elif [ -e "$target" ]; then
        conflict="M"
      fi
      if [ -n "$conflict" ]; then
        dirty_total=$((dirty_total + 1))
        if [ "$dirty_total" -le 20 ]; then
          safe_disp=$(printf '%s' "$rel" | tr '\n\r\t' '   ')
          printf '%s\t%s\n' "$conflict" "$safe_disp" >> "$dirty_file"
        fi
      fi
    done < "$check_deleted"

    if [ "$dirty_total" -gt 0 ]; then
      while IFS= read -r dline; do
        [ -n "$dline" ] || continue
        printf 'fxdirty:%s:%s\n' "$nonce" "$dline" >&2
      done < "$dirty_file"
      printf 'fxdirtycount:%s:%s\n' "$nonce" "$dirty_total" >&2
      exit 125
    fi

    # Mark applying=1 before mutating files in $top.
    tmp_pmf="$pmf.tmp.$$"
    if ! printf 'pm_gen=%s\npm_digest=%s\npm_applying=1\n' "$pm_gen" "$want_digest" > "$tmp_pmf" || ! mv "$tmp_pmf" "$pmf"; then
      printf 'fxerr:%s:failed to write plain applying marker\n' "$nonce" >&2
      exit 125
    fi

    ensure_dir "$top" || {
      printf 'fxerr:%s:cannot create sandbox plain folder\n' "$nonce" >&2
      exit 125
    }

    while IFS= read -r enc; do
      [ -n "$enc" ] || continue
      rel=$(printf '%b' "${enc}x")
      rel=${rel%x}
      case "$rel" in
        ''|/*|..|../*|*/..|*/../*|.git|.git/*|*/.git|*/.git/*) continue ;;
      esac
      dtarget="$top/$rel"
      if [ -L "$dtarget" ]; then
        if [ "$force" = "1" ]; then
          rm -f "$dtarget"
        else
          continue
        fi
      fi
      mkdir -p "$dtarget" || {
        printf 'fxerr:%s:cannot create directory in sandbox copy\n' "$nonce" >&2
        exit 125
      }
    done < "$dirs_meta"

    while IFS=' ' read -r idx _new_sha exec_bit enc; do
      [ -n "$enc" ] || continue
      rel=$(printf '%b' "${enc}x")
      rel=${rel%x}
      target="$top/$rel"
      # Guard ancestor symlinks even under --force: unlink symlink ancestors before mkdir.
      case "$rel" in
        */*)
          cur="$top"
          rest_p="${rel%/*}"
          while [ -n "$rest_p" ]; do
            case "$rest_p" in
              */*) seg="${rest_p%%/*}"; rest_p="${rest_p#*/}" ;;
              *) seg="$rest_p"; rest_p="" ;;
            esac
            cur="$cur/$seg"
            if [ -L "$cur" ]; then
              rm -f "$cur"
            fi
          done
          parent="${target%/*}"
          mkdir -p "$parent" || {
            printf 'fxerr:%s:cannot create parent directory in sandbox copy\n' "$nonce" >&2
            exit 125
          }
          ;;
      esac
      if [ -L "$target" ] || [ -d "$target" ]; then
        rm -rf "$target"
      fi
      src_file="$unpack_dir/files/$idx"
      if ! mv -f "$src_file" "$target"; then
        printf 'fxerr:%s:failed to install file in sandbox copy\n' "$nonce" >&2
        exit 125
      fi
      if [ "$exec_bit" = "1" ]; then
        chmod 0755 "$target" || true
      else
        chmod 0644 "$target" || true
      fi
    done < "$changed_meta"

    while IFS= read -r enc; do
      [ -n "$enc" ] || continue
      rel=$(printf '%b' "${enc}x")
      rel=${rel%x}
      target="$top/$rel"
      if [ -L "$target" ] || [ -f "$target" ]; then
        rm -f "$target"
      fi
    done < "$deleted_meta"

    # Atomically update the sandbox per-file manifest using pure POSIX awk.
    tmp_pman="$pman.tmp.$$"
    if [ "$base_digest" = "-" ] && [ "$force" = "1" ]; then
      awk '{ print $4, $2 }' "$changed_meta" > "$tmp_pman"
    elif [ -f "$pman" ]; then
      awk -v dfile="$deleted_meta" -v cfile="$changed_meta" '
        FILENAME==dfile { del_set[$1]=1; next }
        FILENAME==cfile { chg[$4]=$2; next }
        { if (!($1 in del_set) && !($1 in chg)) print $1, $2 }
        END { for (k in chg) print k, chg[k] }
      ' "$deleted_meta" "$changed_meta" "$pman" > "$tmp_pman"
    else
      awk '{ print $4, $2 }' "$changed_meta" > "$tmp_pman"
    fi
    mv "$tmp_pman" "$pman" || {
      printf 'fxerr:%s:failed to update plain manifest\n' "$nonce" >&2
      exit 125
    }

    new_gen=$((pm_gen + 1))
    if ! printf 'pm_gen=%s\npm_digest=%s\npm_applying=0\n' "$new_gen" "$want_digest" > "$tmp_pmf" || ! mv "$tmp_pmf" "$pmf"; then
      printf 'fxerr:%s:failed to finalize plain marker\n' "$nonce" >&2
      exit 125
    fi
    printf 'fxapplied:%s:%s:%s:1\n' "$nonce" "$new_gen" "$want_digest" >&2
    exit 0
    ;;

  run-plain)
    nonce="${1:-}"
    expected_gen="${2:-0}"
    top_raw="${3:-}"
    cwd_raw="${4:-}"
    want_digest="${5:-}"
    cmd="${6:-}"
    if [ -z "$nonce" ]; then
      exit 125
    fi
    umask 077
    mkdir -p "$runs_dir" || exit 125

    top=$(map_path "$top_raw")
    cwd=$(map_path "$cwd_raw")
    use_flock=0

    if [ ! -d "$top" ]; then
      printf 'fxneedcopy:%s:missing\n' "$nonce" >&2
      exit 125
    fi
    mkdir -p "$plain_dir" || exit 125
    pslug=$(repo_slug "$top_raw")
    plock="$plain_dir/$pslug.lock"
    pmf="$plain_dir/$pslug.marker"

    if command -v flock >/dev/null 2>&1; then
      exec 9>>"$plock"
      flock -s 9 || {
        printf 'fxbusy:%s\n' "$nonce" >&2
        exit 125
      }
      use_flock=1
    fi

    pm_gen=0
    pm_digest=""
    pm_applying=1
    if [ ! -f "$pmf" ]; then
      printf 'fxneedcopy:%s:missing\n' "$nonce" >&2
      exit 125
    fi
    while IFS='=' read -r pk pv; do
      case "$pk" in
        pm_gen) pm_gen="$pv" ;;
        pm_digest) pm_digest="$pv" ;;
        pm_applying) pm_applying="$pv" ;;
      esac
    done < "$pmf"

    if [ "$pm_applying" != "0" ]; then
      printf 'fxneedcopy:%s:applying\n' "$nonce" >&2
      exit 125
    fi
    if [ "$expected_gen" != "0" ] && [ "$pm_gen" != "$expected_gen" ]; then
      printf 'fxstale:%s\n' "$nonce" >&2
      exit 125
    fi
    if [ -n "$want_digest" ] && [ "$want_digest" != "-" ] && [ "$pm_digest" != "$want_digest" ]; then
      printf 'fxneedcopy:%s:mismatch\n' "$nonce" >&2
      exit 125
    fi

    pgid_file="$runs_dir/$nonce.pgid"
    cancel_file="$runs_dir/$nonce.cancel"
    tmp_pgid="$pgid_file.tmp.$$"
    if ! printf '%s\n' "$$" > "$tmp_pgid" || ! mv "$tmp_pgid" "$pgid_file"; then
      rm -f "$tmp_pgid"
      exit 125
    fi
    if [ -f "$cancel_file" ]; then
      rm -f "$pgid_file" "$cancel_file"
      printf 'fxcancelled:%s\n' "$nonce" >&2
      exit 143
    fi

    run_dir="$cwd"
    if [ -n "$run_dir" ] && [ ! -d "$run_dir" ]; then
      printf 'fxerr:%s:working directory does not exist in the sandbox copy (it may be skipped or empty): %s\n' "$nonce" "$cwd_raw" >&2
      exit 125
    fi
    if [ -n "$run_dir" ] && [ -d "$run_dir" ]; then
      CDPATH='' cd -- "$run_dir" 2>/dev/null || true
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
    if [ "$use_flock" -eq 1 ]; then
      sh -c "$cmd" 9>&-
    else
      sh -c "$cmd"
    fi
    rc=$?
    rm -f "$pgid_file"
    if [ -f "$cancel_file" ]; then
      rm -f "$cancel_file"
    fi
    printf 'fxexit:%s:%s\n' "$nonce" "$rc" >&2
    exit "$rc"
    ;;

  *)
    exit 2
    ;;
esac
