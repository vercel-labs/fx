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

/// The cases a run takes, the cases of open bugs it leaves out, and the ids
/// it was asked for that no case has.
export type Choice = { selected: Case[]; open: Case[]; unknown: string[] };

/// The cases a run takes from `all`: those `only` names, or every case, and
/// of those, with `changed`, the ones the change covers. A run for CI leaves
/// out each case of a bug still open on main: it fails until its fix lands.
export function chooseCases(all: readonly Case[], options: { only?: readonly string[]; changed?: readonly string[]; forCi: boolean }): Choice {
  const unknown = (options.only ?? []).filter((id) => !all.some((entry) => entry.id === id));
  let chosen = options.only ? all.filter((entry) => options.only!.includes(entry.id)) : [...all];
  if (options.changed) chosen = selectByChange(options.changed, chosen);
  if (!options.forCi) return { selected: chosen, open: [], unknown };
  return { selected: chosen.filter((entry) => !entry.openBug), open: chosen.filter((entry) => entry.openBug), unknown };
}

/// Why this machine cannot run the cases, or null when it can: the drivers
/// read process state and memory peaks from /proc, which only Linux has.
export function platformProblem(platform: string): string | null {
  if (platform === "linux") return null;
  return `The real-path corpus runs only on Linux: its drivers read process state from /proc. Run it on a Linux machine or in a Linux container.`;
}

/// Each glob of the path map that matches no file in `files`: a file it
/// named moved, and the case would no longer run for it.
export function staleGlobs(files: readonly string[], all: readonly Case[]): string[] {
  const globs = new Set([...SHARED_FILES, ...all.flatMap((entry) => entry.covers)]);
  return [...globs].filter((glob) => !files.some((path) => new Bun.Glob(glob).match(path)));
}
