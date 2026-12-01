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

# Prints the imports in the files git grep finds with the given options and
# pathspecs, such as --untracked -- src.
zig_imports() {
  local -a files=()
  local file
  while IFS= read -r -d '' file; do
    files+=("$file")
  done < <(git grep -l -z -e '@import' "$@" || true)
  if ((${#files[@]} > 0)); then
    zig_imports_in "${files[@]}"
  fi
}
