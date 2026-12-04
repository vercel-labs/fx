# shellcheck shell=bash
# Finds Zig imports for the module boundary checks, which source this file.
# Both functions find them with the reader every repository script uses,
# scripts/zig_imports.py, which reads the source as Zig does: an @import
# inside a comment or a string never counts, space or a line comment may sit
# between @import and its bracket, and a path's escapes are decoded. Both
# print each import as the reader's four fields, each ended by a NUL byte,
# which a check reads back with read_import, so no check splits text.

# The checks read source, paths and git output as bytes: in a UTF-8 locale,
# grep and awk skip or stop on a line that is not UTF-8, and bash's patterns
# match no such byte, so a violation on that line or in that name would pass
# unseen.
export LC_ALL=C

# This file's own folder, found once while it is sourced: a caller may source
# it by a relative path and then change folder, so the functions below must
# not look it up again. CDPATH is cleared for this cd, which would otherwise
# print the folder it enters and add it to the path.
zig_imports_home="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")/." && pwd)"

# A folder for the lists of imports a check saves, removed when it exits. A
# list holds NUL bytes, which a shell variable cannot.
zig_imports_dir="$(mktemp -d)"
trap 'rm -rf "$zig_imports_dir"' EXIT

# Prints the imports in the given files. The reader takes each name only as a
# path, never as an option or a command, and a file it cannot read stops it
# with an error.
zig_imports_in() {
  python3 "$zig_imports_home/zig_imports.py" -- "$@"
}

# Prints the imports in the files git grep finds with the given options and
# pathspecs, such as --untracked -- src. It fails when git grep fails, other
# than by finding no file, or when a file cannot be read. git grep exits 1,
# as for no match, when it cannot read a file, so an error it prints counts
# as a failure too. A caller saves the output in a file in zig_imports_dir,
# such as zig_imports -- src > "$zig_imports_dir/src", where set -e stops on
# that failure, and reads it back with read_import.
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

# Reads the next import that zig_imports or zig_imports_in printed, from
# stdin, into four variables: import_file, the name of the file that imports;
# import_line, the line of its @import; import_target, the decoded path; and
# import_shown, the import as one line safe to print. Fails after the last.
# shellcheck disable=SC2034
read_import() {
  IFS= read -r -d '' import_file &&
    IFS= read -r -d '' import_line &&
    IFS= read -r -d '' import_target &&
    IFS= read -r -d '' import_shown
}

# Prints each line of its input, which a scan of the file $1 found, after the
# name of that file, as lines safe to print: the reader's display rule writes
# their control bytes and the bytes that are not UTF-8 as \xNN. The lines come
# on stdin, which has no size limit, as an argument has.
show_found() {
  python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from zig_imports import display
name = display(sys.argv[2])
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stdout.buffer.write("".join(f"{name}:{display(line)}\n" for line in text.split("\n")).encode("utf-8"))
' "$zig_imports_home" "$1"
}

# report prints its input to stderr with each line's control bytes and the
# bytes that are not UTF-8 written as \xNN, the rule of display in
# zig_imports.py, so a file name or a source line cannot drive the terminal.
report() {
  python3 -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from zig_imports import display
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stderr.buffer.write("\n".join(display(line) for line in text.split("\n")).encode("utf-8"))
' "$zig_imports_home"
}
