// Billed. See prompt-suite/README.md for the offline check and the run budget.
import { accessSync, appendFileSync, constants, readFileSync, statSync } from "node:fs";
import { isAbsolute, join } from "node:path";
import { parseArgs } from "node:util";
import { askedUser, finalReply, setupCase } from "./base-prompt-cases";
import { buildEvalArgs, cleanupEvalHome, cleanupIsolatedTestHome, createEvalHome, createIsolatedTestHome, runFx, type HeadlessResult } from "./eval-helpers";
import { selectCases, type PromptCase } from "./prompt-suite";
import { report, scored, type Row } from "./prompt-suite/report";

const usage = `bun tests/evals/base-prompt-versions.ts --variant name=/abs/fx --variant name=/abs/fx
  [--prompt name=/abs/prompt.md] [--category name] [--task id] [--sample N]
  [--repeat N] [--jobs N] [--out rows.jsonl] <provider/model> [model ...]`;
const timeoutSec = 180;
type Variant = { name: string; bin: string; system?: string };

function positive(flag: string, value: string): number {
  const n = Number(value);
  if (!Number.isSafeInteger(n) || n < 1) throw new Error(`--${flag} takes a positive integer`);
  return n;
}

function assignment(flag: string, arg: string) {
  const [name, path] = arg.split(/=(.*)/s);
  if (!name || !path || !isAbsolute(path)) throw new Error(`--${flag} takes name=/absolute/path`);
  return { name, path };
}

export function options(args: string[]) {
  const { values, positionals: models } = parseArgs({
    args, allowPositionals: true,
    options: {
      variant: { type: "string", multiple: true }, prompt: { type: "string", multiple: true },
      task: { type: "string" }, category: { type: "string" }, sample: { type: "string" },
      repeat: { type: "string", default: "1" }, jobs: { type: "string", default: "12" }, out: { type: "string" },
    },
  });
  const variants: Variant[] = (values.variant ?? []).map(arg => {
    const { name, path: bin } = assignment("variant", arg);
    if (!statSync(bin).isFile()) throw new Error(`Not a binary file: ${bin}`);
    accessSync(bin, constants.X_OK);
    return { name, bin };
  });
  // One variant is enough to add a binary to rows saved by an earlier run.
  if (variants.length < 1 || new Set(variants.map(v => v.name)).size !== variants.length) throw new Error("Pass one or more --variant name=/abs/fx with distinct names");
  for (const arg of values.prompt ?? []) {
    const { name, path } = assignment("prompt", arg);
    const variant = variants.find(item => item.name === name);
    if (!variant || variant.system !== undefined) throw new Error(`Expected one prompt per known variant: ${name}`);
    variant.system = readFileSync(path, "utf8");
    if (!variant.system.trim()) throw new Error(`${path} is empty`);
  }
  if (!models.length || new Set(models).size !== models.length) throw new Error("Pass distinct model IDs");
  for (const model of models) {
    const [provider, id] = model.split("/");
    if (!provider || !id) throw new Error(`Pass models as provider/model: ${model}`);
  }
  const repeat = positive("repeat", values.repeat);
  const jobs = positive("jobs", values.jobs);
  const sample = values.sample === undefined ? undefined : positive("sample", values.sample);
  if (values.task === "" || values.category === "" || values.out === "") throw new Error("Empty task, category or output path");
  const tasks = selectCases({ task: values.task, category: values.category, sample });
  return { models, tasks, variants, repeat, jobs, out: values.out };
}

async function trial(model: string, task: PromptCase, variant: Variant, round: number): Promise<Row> {
  const dir = createIsolatedTestHome();
  let home: string | undefined;
  try {
    home = createEvalHome();
    const verify = setupCase(dir, task);
    const args = buildEvalArgs(task.prompt, timeoutSec, variant.system);
    args.splice(1, 0, "--config", "max_agent_steps=18", "--config", "session_titles=false");
    const start = performance.now();
    const run = await runFx(args, {
      bin: variant.bin,
      cwd: join(dir, task.cwd ?? "."),
      env: { HOME: home, FX_MODEL: model, FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: (timeoutSec + 5) * 1000,
    });
    const meta = { model, category: task.category, task: task.id, variant: variant.name, round, ms: Math.round(performance.now() - start), exit: run.code };
    if (run.timedOut) return { ...meta, status: "timeout" };
    let result: HeadlessResult & { usage?: { input_tokens?: number; output_tokens?: number } };
    try {
      result = JSON.parse(run.stdout);
      if (!Array.isArray(result.tool_calls) || typeof result.output !== "string") throw new Error("invalid result");
    } catch {
      return { ...meta, status: "invalid-output" };
    }
    const stats = {
      steps: result.steps, tools: result.tool_calls.length, asked: askedUser(result),
      input_tokens: result.usage?.input_tokens, output_tokens: result.usage?.output_tokens,
    };
    if (result.model !== model || run.code !== 0 || result.exit_code !== 0 || result.error) {
      const message = String(result.error ?? "");
      const reason = /rate limit|429/i.test(message) ? "rate-limit" : /timeout|timed out/i.test(message) ? "timeout"
        : /unavailable|not found|not supported/i.test(message) ? "unavailable" : /step limit/i.test(message) ? "step-limit" : "execution-error";
      return { ...meta, ...stats, status: result.model && result.model !== model ? "model-mismatch" : reason, failures: [message.slice(0, 200)] };
    }
    const { failures } = verify(result);
    return { ...meta, ...stats, status: failures.length ? "fail" : "pass", failures, ...(failures.length ? { reply: finalReply(result).slice(0, 1200) } : {}) };
  } finally {
    if (home) cleanupEvalHome(home);
    cleanupIsolatedTestHome(dir);
  }
}

export async function run(config: ReturnType<typeof options>) {
  const { models, tasks, variants, repeat, jobs, out } = config;
  if (out) appendFileSync(out, ""); // Check the destination before any billed work.
  const rows: Row[] = [];
  const queue = models.flatMap((model, m) => tasks.flatMap((task, t) => Array.from({ length: repeat }, (_, round) => ({ model, task, round, shift: m + t + round }))));
  console.error(`${tasks.length} cases × ${repeat} repeats × ${models.length} models × ${variants.length} variants = ${queue.length * variants.length} runs`);
  async function worker() {
    for (let item = queue.shift(); item; item = queue.shift()) {
      const order = variants.map((_, i) => variants[(i + item.shift) % variants.length]);
      for (const variant of order) {
        const row = await trial(item.model, item.task, variant, item.round);
        rows.push(row);
        console.log(JSON.stringify(row));
        if (out) appendFileSync(out, JSON.stringify(row) + "\n");
      }
    }
  }
  await Promise.all(Array.from({ length: Math.min(jobs, queue.length) }, worker));
  report(rows, models, variants.map(v => v.name));
  if (rows.some(r => !scored(r))) process.exitCode = 1;
}

if (import.meta.main) {
  const args = process.argv.slice(2);
  if (args.includes("--help")) console.log(usage);
  else {
    let config: ReturnType<typeof options>;
    try {
      config = options(args);
    } catch (error) {
      console.error(String(error), "\n" + usage);
      process.exit(2);
    }
    await run(config);
  }
}
