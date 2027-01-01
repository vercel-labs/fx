// Billed eval. Use the built-in prompt or set FX_EVAL_SYSTEM_FILE to compare a different base on the same binary.
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { BASE_CASES, setupCase } from "./base-prompt-cases";
import { cleanupWorkDir, createWorkDir, REPO_ROOT, runEval } from "./eval-helpers";

const file = process.env.FX_EVAL_SYSTEM_FILE;
const system = file ? readFileSync(resolve(REPO_ROOT, file), "utf8") : undefined;
if (system !== undefined && !system.trim()) throw new Error("The base prompt file is empty");

describe(`eval: base prompt quality (${file ? "override" : "default"})`, () => {
  for (const task of BASE_CASES) {
    test(task.id, async () => {
      const dir = createWorkDir();
      try {
        const verify = setupCase(dir, task);
        const result = await runEval(task.prompt, { cwd: join(dir, task.cwd ?? "."), timeoutSec: 240, system });
        expect(result.code).toBe(0);
        expect(result.json.exit_code).toBe(0);
        expect(verify(result.json).failures).toEqual([]);
      } finally {
        cleanupWorkDir(dir);
      }
    }, 300_000);
  }
});
