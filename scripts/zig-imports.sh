# shellcheck shell=bash
# Finds Zig imports for the module boundary checks, which source this file.
# Zig allows space, a line break, or a line comment between @import and its
# bracket, and zig fmt keeps them, so a grep for @import(" line by line
# misses such an import. Both functions print each import on one line as
# path:line:@import("target"), where line is the line of its @import.

# Prints the imports in the given files. It opens each file itself with a
# three-argument open, which reads the name only as a path: perl -n and <>
# open names with two arguments, which run a name ending in | as a command.
# A file it cannot read stops it with an error.
zig_imports_in() {
  perl -e '
    # A comment runs to the end of its line, so it cannot end early and let
    # a bracket on the next line count.
    my $gap = qr{(?:\s|//[^\n]*(?:\n|\z))*};
    for my $path (@ARGV) {
      open(my $file, "<", $path) or die "zig-imports: cannot read $path: $!\n";
      my $text = do { local $/; <$file> };
      close($file);
      while ($text =~ /\@import(?![A-Za-z0-9_])$gap\($gap"([^"\n]+)"$gap,?$gap\)/g) {
        my $line = 1 + (substr($text, 0, $-[0]) =~ tr/\n//);
        print "$path:$line:\@import(\"$1\")\n";
      }
    }
  ' -- "$@"
}

# Prints the names that the given files take from the named module MODULE:
# zig_module_members_in MODULE FILE... prints path:line:MODULE.name for each
# @import("MODULE").name, and path:line:MODULE.* for an import of MODULE that
# takes no name, so a check that allows only some names can reject it. The
# gaps Zig allows between @import, its bracket and the name count, as above.
zig_module_members_in() {
  local module="$1"
  shift
  perl -e '
    my $module = shift @ARGV;
    my $gap = qr{(?:\s|//[^\n]*(?:\n|\z))*};
    for my $path (@ARGV) {
      open(my $file, "<", $path) or die "zig-imports: cannot read $path: $!\n";
      my $text = do { local $/; <$file> };
      close($file);
      while ($text =~ /\@import(?![A-Za-z0-9_])$gap\($gap"\Q$module\E"$gap,?$gap\)(?:$gap\.$gap([A-Za-z_][A-Za-z0-9_]*))?/g) {
        my $line = 1 + (substr($text, 0, $-[0]) =~ tr/\n//);
        my $name = defined $1 ? $1 : "*";
        print "$path:$line:$module.$name\n";
      }
    }
  ' -- "$module" "$@"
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
    cat "$errors" >&2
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
