import { homedir } from "node:os";
import { join, resolve } from "node:path";

// Resolves the global cache the way `zig` does for this process, so a test
// that isolates HOME can keep reusing it. Zig uses ZIG_GLOBAL_CACHE_DIR
// whenever it is set, even empty, from the folder it runs in; the result is
// absolute, so a child that runs elsewhere reads the same folder.
export function zigGlobalCacheDir(): string {
  if (process.env.ZIG_GLOBAL_CACHE_DIR !== undefined) return resolve(process.env.ZIG_GLOBAL_CACHE_DIR);
  if (process.env.XDG_CACHE_HOME) return join(process.env.XDG_CACHE_HOME, "zig");
  return join(homedir(), ".cache", "zig");
}
