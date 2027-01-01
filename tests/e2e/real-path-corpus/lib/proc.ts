// Process state from /proc, which only Linux has; the runner refuses other
// systems (`platformProblem` in select.ts).
import { readFileSync } from "node:fs";

/// The state letter of a /proc/<pid>/stat line. The command name before it
/// is in parentheses and can hold spaces and ")", so the state is the first
/// field after the last ") ".
export function statState(stat: string): string {
  return stat.slice(stat.lastIndexOf(") ") + 2).split(" ")[0] ?? "";
}

/// The state letter of `pid`, or null when the process is gone.
export function processState(pid: number | string): string | null {
  try {
    return statState(readFileSync(`/proc/${pid}/stat`, "utf8"));
  } catch {
    return null;
  }
}
