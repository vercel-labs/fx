# shellcheck shell=bash
# Finds Zig imports for the module boundary checks, which source this file.
# Both functions find them with the reader every repository script uses,
# scripts/zig_imports.py, which reads the source as Zig does: an @import
# inside a comment or a string never counts, space or a line comment may sit
# between @import and its bracket, and a path's escapes are decoded. Both
# print each import on one line as path:line:@import("target"), where line is
# the line of its @import.

# Prints the imports in the given files. The reader takes each name only as a
# path, never as an option or a command, and a file it cannot read stops it
# with an error.
# The checks read source, paths and git output as bytes: in a UTF-8 locale,
# grep and awk skip or stop on a line that is not UTF-8, so a violation on
# that line would pass unseen.
export LC_ALL=C

# This file's folder, found once while it is sourced: a caller may source it by
# a relative path and then change folder, so the functions below must not
# look it up again. CDPATH is cleared for this cd, which would otherwise print
# the folder it enters and add it to the path.
zig_imports_dir="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

zig_imports_in() {
  python3 "$zig_imports_dir/zig_imports.py" -- "$@"
}

# Prints the imports in the files git grep finds with the given options and
# pathspecs, such as --untracked -- src. It fails when git grep fails, other
# than by finding no file, or when a file cannot be read. git grep exits 1,
# as for no match, when it cannot read a file, so an error it prints counts
# as a failure too. A caller saves the output in an assignment, such as
# found="$(zig_imports -- src)", where set -e stops on that failure, and
# reads it back with saved_imports.
zig_imports() {
  local -a files=()
  local file list errors status=0
  list="$(mktemp)"
  errors="$(mktemp)"
  git grep -l -z -e '@import' "$@" > "$list" 2> "$errors" || status=$?
  if ((status > 1)) || [[ -s "$errors" ]]; then
    report < "$errors"
    rm -f "$list" "$errors"
    echo "zig-imports: git grep failed with status $status" >&2
    return 2
  fi
  while IFS= read -r -d '' file; do
    files+=("$file")
  done < "$list"
  rm -f "$list" "$errors"
  if ((${#files[@]} > 0)); then
    zig_imports_in "${files[@]}"
  fi
}

# Prints imports saved from zig_imports or zig_imports_in, one per line, and
# nothing when there are none.
saved_imports() {
  if [[ -n "$1" ]]; then
    printf '%s\n' "$1"
  fi
}

# report prints its input to stderr with each line's control bytes and the
# bytes that are not UTF-8 written as \xNN, the rule of display in
# zig_imports.py, so a file name or a source line cannot drive the terminal.
report() {
  python3 -c '
import sys
sys.path.insert(0, sys.argv[1])
from zig_imports import display
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stderr.buffer.write("\n".join(display(line) for line in text.split("\n")).encode("utf-8"))
' "$zig_imports_dir"
}
