// Billed: bun tests/evals/base-prompt-ab.ts [--task <id>] <baseline.md> <model> [model ...]
// Each model gets both prompts on each task. Alternate the order and use a new home and fixture each time.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { BASE_CASES, setupCase, type BaseCase } from "./base-prompt-cases";
import { buildEvalArgs, cleanupEvalHome, cleanupIsolatedTestHome, createEvalHome, createIsolatedTestHome, runFx, type HeadlessResult } from "./eval-helpers";

const args = process.argv.slice(2);
const focus = args[0] === "--task" ? args.splice(0, 2)[1] : undefined;
const tasks = focus ? BASE_CASES.filter(task => task.id === focus) : BASE_CASES;
if (!tasks.length) throw new Error(`Unknown task: ${focus}`);
const [file, ...models] = args;
if (!file || !models.length || new Set(models).size !== models.length) throw new Error("Pass a baseline prompt file and distinct model IDs");
const baseline = readFileSync(file, "utf8");
if (!baseline.trim()) throw new Error("The baseline prompt is empty");
const timeoutSec = 180;

async function trial(model: string, task: BaseCase, variant: "baseline" | "default") {
  const dir = createIsolatedTestHome();
  let home: string | undefined;
  try {
    home = createEvalHome();
    const verify = setupCase(dir, task);
    const args = buildEvalArgs(task.prompt, timeoutSec, variant === "baseline" ? baseline : undefined);
    args.splice(1, 0, "--config", "max_agent_steps=18", "--config", "session_titles=false");
    const start = performance.now();
    const run = await runFx(args, {
      cwd: join(dir, task.cwd ?? "."),
      env: { HOME: home, FX_MODEL: model, FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: (timeoutSec + 5) * 1000,
    });
    const ms = Math.round(performance.now() - start);
    const meta = { model, task: task.id, variant, ms, exit: run.code };
    if (run.timedOut) return { ...meta, status: "timeout" };
    let result: HeadlessResult & { usage?: { input_tokens?: number; output_tokens?: number } };
    try {
      result = JSON.parse(run.stdout);
    } catch {
      return { ...meta, status: "invalid-output" };
    }
    if (result.model !== model || run.code !== 0 || result.exit_code !== 0 || result.error) {
      const message = String(result.error ?? "");
      const reason = /rate limit|429/i.test(message) ? "rate-limit" : /timeout|timed out/i.test(message) ? "timeout"
        : /unavailable|not found|not supported/i.test(message) ? "unavailable" : /step limit/i.test(message) ? "step-limit" : "execution-error";
      return { ...meta, status: result.model && result.model !== model ? "model-mismatch" : reason };
    }
    const { failures, check } = verify(result);
    return {
      ...meta, status: failures.length ? "fail" : "pass", failures, check,
      steps: result.steps, tools: result.tool_calls.length, reply_bytes: Buffer.byteLength(result.output),
      input_tokens: result.usage?.input_tokens, output_tokens: result.usage?.output_tokens,
    };
  } finally {
    if (home) cleanupEvalHome(home);
    cleanupIsolatedTestHome(dir);
  }
}

const queue = models.map((model, index) => ({ model, index }));
async function worker() {
  for (let entry = queue.shift(); entry; entry = queue.shift()) {
    for (const [i, task] of tasks.entries()) {
      const order = (entry.index + i) % 2 ? ["default", "baseline"] as const : ["baseline", "default"] as const;
      for (const variant of order) {
        const row = await trial(entry.model, task, variant);
        console.log(JSON.stringify(row));
        if (row.status !== "pass" && row.status !== "fail") process.exitCode = 1;
      }
    }
  }
}
await Promise.all(Array.from({ length: Math.min(6, models.length) }, worker));
