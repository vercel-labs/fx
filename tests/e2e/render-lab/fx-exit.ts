import { existsSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";

/// The file a launch line writes fx's exit status to. It deletes the file an
/// earlier launch under the same label left, which already holds a status:
/// a wait on it would end at once while this fx still runs.
export function freshFxExitPath(artifactDir: string, label: string): string {
  const exitPath = join(artifactDir, `fx-exit-${label}.txt`);
  rmSync(exitPath, { force: true });
  return exitPath;
}

/// Whether the shell has written the exit status of the fx it launched, which
/// it does only once fx has exited.
export function fxExitWritten(exitPath: string): boolean {
  return existsSync(exitPath) && readFileSync(exitPath, "utf8").trim() !== "";
}
