set -u
own=$1
n=$2
m=$3
shift 3
for ((i = 0; i < m; i++)); do
  rm -f -- ".git/$1"
  shift
done
work=$(mktemp -d) || exit 1
trap 'rm -rf "$work"' EXIT
main=""
root=""
: > "$work/covered"
for ((i = 0; i < n; i++)); do
  arg=$1
  shift
  kind=${arg:0:1}
  name=${arg:1}
  if [ -e ".git/$name" ]; then
    [ -n "$main" ] || main=$name
    if [ "$kind" = b ] && [ -z "$root" ]; then root=$name; fi
    printf '%s\0' "$name" >> "$work/covered"
  else
    printf 'missing %s\n' "$name" >&2
  fi
done
[ -n "$main" ] || main=$own
[ -n "$root" ] || root=$own
printf 'root %s\n' "$root" >&2
roots=()
if [ -s .git/fx-bring-back ]; then mapfile -t -d '' roots < .git/fx-bring-back; fi
under_root() {
  local r
  for r in "${roots[@]}"; do
    case "$1" in "$r"|"$r"/*) return 0 ;; esac
  done
  return 1
}
declare -A ignored=() pushed=() seen=() sent=()
sent_file=".git/fx-sent-${own#fx-stamp-}"
if [ -s "$sent_file" ]; then
  mapfile -d '' -t sent_list < "$sent_file"
  for p in "${sent_list[@]}"; do sent[${p#./}]=1; done
fi
newer_own=( \( -newer ".git/$own" -o -cnewer ".git/$own" \) )
newer_main=( \( -newer ".git/$main" -o -cnewer ".git/$main" \) )
newer_root=( \( -newer ".git/$root" -o -cnewer ".git/$root" \) )
files=( \( -type f -o -type l \) )
find . "${newer_own[@]}" "${files[@]}" ! -path '*/.git/*' -printf '%s\t%T@\t%p\0' > "$work/own_main" 2> /dev/null
find . "${newer_main[@]}" ! "${newer_own[@]}" "${files[@]}" ! -path '*/.git/*' -printf '%s\t%T@\t%p\0' > "$work/range_main" 2> /dev/null
: > "$work/own_root"
: > "$work/range_root"
if [ -s .git/fx-bring-back ]; then
  xargs -0 -I{} find ./{} "${newer_own[@]}" "${files[@]}" -printf '%s\t%T@\t%p\0' < .git/fx-bring-back > "$work/own_root" 2> /dev/null || true
  xargs -0 -I{} find ./{} "${newer_root[@]}" ! "${newer_own[@]}" "${files[@]}" -printf '%s\t%T@\t%p\0' < .git/fx-bring-back > "$work/range_root" 2> /dev/null || true
fi
: > "$work/args"
if [ -s .git/fx-pending-back ]; then
  physroot=$(pwd -P)
  : > "$work/pkept"
  xargs -0 -r dirname -z -- < .git/fx-pending-back > "$work/pdirs" 2> /dev/null || true
  xargs -0 -r realpath -m -z --relative-to="$physroot" -- < "$work/pdirs" > "$work/prel" 2> /dev/null || true
  if cmp -s "$work/pdirs" "$work/prel"; then
    cp .git/fx-pending-back "$work/pkept"
  else
    mapfile -d '' -t pending < .git/fx-pending-back
    mapfile -d '' -t pdir_list < "$work/pdirs"
    mapfile -d '' -t prel_list < "$work/prel"
    kept=()
    if [ "${#prel_list[@]}" -eq "${#pdir_list[@]}" ] && [ "${#pdir_list[@]}" -eq "${#pending[@]}" ]; then
      for i in "${!pending[@]}"; do
        if [ "${prel_list[$i]}" = "${pdir_list[$i]}" ]; then kept+=("${pending[$i]}"); fi
      done
    fi
    if [ "${#kept[@]}" -gt 0 ]; then printf '%s\0' "${kept[@]}" > "$work/pkept"; fi
    linked=$(( ${#pending[@]} - ${#kept[@]} ))
    if [ "$linked" -gt 0 ]; then printf 'linked %s\n' "$linked" >&2; fi
  fi
  if [ -s "$work/pkept" ]; then
    find -files0-from "$work/pkept" -maxdepth 0 "${files[@]}" -printf '%s\t%T@\t%p\0' > "$work/args" 2> /dev/null || true
  fi
fi
check_list=()
check_group() {
  local rec rest path
  local -a recs
  mapfile -d '' -t recs < "$2"
  for rec in "${recs[@]}"; do
    rest=${rec#*$'\t'}
    path=${rest#*$'\t'}
    check_list+=("${path#./}")
  done
}
check_group o "$work/own_main"
check_group m "$work/range_main"
check_group a "$work/args"
: > "$work/check"
if [ "${#check_list[@]}" -gt 0 ]; then printf '%s\0' "${check_list[@]}" > "$work/check"; fi
git check-ignore --no-index --stdin -z < "$work/check" > "$work/ignored" 2> /dev/null || true
mapfile -d '' -t ignored_list < "$work/ignored"
for p in "${ignored_list[@]}"; do ignored[${p#./}]=1; done
if [ -s .git/fx-pushed ]; then
  mapfile -d '' -t pushed_list < .git/fx-pushed
  for p in "${pushed_list[@]}"; do pushed[$p]=1; done
fi
keep=()
count=0
bytes=0
full=0
dropped=0
take_group() {
  local origin=$1 rec rest size mtime path key esc
  local -a recs
  mapfile -d '' -t recs < "$2"
  for rec in "${recs[@]}"; do
    size=${rec%%$'\t'*}
    rest=${rec#*$'\t'}
    mtime=${rest%%$'\t'*}
    path=${rest#*$'\t'}
    key=${path#./}
    if [ "$origin" = o ] || [ "$origin" = m ]; then
      if [ "${#roots[@]}" -gt 0 ] && under_root "$key"; then continue; fi
    fi
    if [ "$origin" = m ] || [ "$origin" = r ] || [ "$origin" = a ]; then
      if [ -n "${sent[$key]:-}" ]; then continue; fi
    fi
    if [ -n "${seen[$key]:-}" ]; then continue; fi
    seen[$key]=1
    if [ -n "${ignored[$key]:-}" ] && [ -z "${pushed[$key]:-}" ] && { [ "${#roots[@]}" -eq 0 ] || ! under_root "$key"; }; then
      dropped=$((dropped + 1))
      continue
    fi
    if [ "$size" -gt @@MAX_FILE_BYTES@@ ]; then printf 'skipped %s %s\n' "$size" "$mtime" >&2; continue; fi
    if [ "$full" -eq 0 ] && [ $((count + 1)) -le @@MAX_FILES@@ ] && [ $((bytes + size)) -le @@MAX_BYTES@@ ]; then
      keep+=("$path")
      count=$((count + 1))
      bytes=$((bytes + size))
    else
      full=1
      esc=${key//'\'/'\\'}
      esc=${esc//$'\n'/'\n'}
      esc=${esc//$'\r'/'\r'}
      printf 'deferred %s\n' "$esc" >&2
    fi
  done
}
take_group o "$work/own_main"
take_group R "$work/own_root"
take_group m "$work/range_main"
take_group r "$work/range_root"
take_group a "$work/args"
: > "$work/keep"
if [ "${#keep[@]}" -gt 0 ]; then printf '%s\0' "${keep[@]}" > "$work/keep"; fi
      for p in "${pushed_list[@]}"; do
        if [ ! -e "$p" ] && [ ! -L "$p" ]; then
      esc=${p//'\'/'\\'}
      esc=${esc//$'\n'/'\n'}
      esc=${esc//$'\r'/'\r'}
      printf 'gone %s\n' "$esc" >&2
        fi
      done
printf 'dropped %s\n' "$dropped" >&2
tar -cz --no-recursion --null -T - < "$work/keep" | base64
status=$?
rm -f -- "$sent_file"
while IFS= read -r -d '' name; do printf 'covered %s\n' "$name" >&2; done < "$work/covered"
exit $status