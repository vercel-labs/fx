import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { resolve } from "node:path";
import { zigGlobalCacheDir } from "./zig-build";

const ZIG_NAMES = ["ZIG_GLOBAL_CACHE_DIR", "XDG_CACHE_HOME"] as const;

// The global cache folder `zig env` names with `env`, resolved from this
// process's folder, as Zig resolves it.
function zigNames(env: Record<string, string | undefined>): string {
  const childEnv: Record<string, string> = { PATH: process.env.PATH ?? "", HOME: process.env.HOME ?? "" };
  for (const [name, value] of Object.entries(env)) if (value !== undefined) childEnv[name] = value;
  const run = spawnSync("zig", ["env"], { env: childEnv, encoding: "utf8" });
  expect(run.status).toBe(0);
  const named = /^\s*\.global_cache_dir = "((?:[^"\\]|\\.)*)",$/m.exec(run.stdout);
  expect(named).not.toBeNull();
  return resolve(JSON.parse(`"${named![1]}"`));
}

// zigGlobalCacheDir with only `env` of the names Zig reads set.
function helperNames(env: Record<string, string | undefined>): string {
  const saved = ZIG_NAMES.map((name) => [name, process.env[name]] as const);
  try {
    for (const name of ZIG_NAMES) {
      if (env[name] === undefined) delete process.env[name];
      else process.env[name] = env[name];
    }
    return zigGlobalCacheDir();
  } finally {
    for (const [name, value] of saved) {
      if (value === undefined) delete process.env[name];
      else process.env[name] = value;
    }
  }
}

describe("zigGlobalCacheDir", () => {
  // Zig uses ZIG_GLOBAL_CACHE_DIR whenever it is set, even empty, and
  // XDG_CACHE_HOME only when it is not empty.
  for (const env of [
    { ZIG_GLOBAL_CACHE_DIR: "/tmp/fx-zig-global-cache", XDG_CACHE_HOME: "/tmp/fx-xdg" },
    { ZIG_GLOBAL_CACHE_DIR: "", XDG_CACHE_HOME: "/tmp/fx-xdg" },
    { ZIG_GLOBAL_CACHE_DIR: "relative/cache", XDG_CACHE_HOME: "/tmp/fx-xdg" },
    { ZIG_GLOBAL_CACHE_DIR: undefined, XDG_CACHE_HOME: "/tmp/fx-xdg" },
    { ZIG_GLOBAL_CACHE_DIR: undefined, XDG_CACHE_HOME: "" },
  ]) {
    test(`names the folder zig names with ${JSON.stringify(env)}`, () => {
      expect(helperNames(env)).toBe(zigNames(env));
    });
  }
});
