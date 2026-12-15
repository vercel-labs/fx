// The path map: which cases a change selects, from each case's `covers`.
import { SHARED_FILES, type Case } from "./case";

function matches(path: string, globs: readonly string[]): boolean {
  return globs.some((glob) => new Bun.Glob(glob).match(path));
}

/// The cases a change selects: every case when it touches a shared file, and
/// otherwise each case that covers a changed file.
export function selectByChange(changed: readonly string[], all: readonly Case[]): Case[] {
  if (changed.some((path) => matches(path, SHARED_FILES))) return [...all];
  return all.filter((entry) => changed.some((path) => matches(path, entry.covers)));
}

/// Each glob of the path map that matches no file in `files`: a file it
/// named moved, and the case would no longer run for it.
export function staleGlobs(files: readonly string[], all: readonly Case[]): string[] {
  const globs = new Set([...SHARED_FILES, ...all.flatMap((entry) => entry.covers)]);
  return [...globs].filter((glob) => !files.some((path) => new Bun.Glob(glob).match(path)));
}
