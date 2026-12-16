// Walks the worker event queue (src/core/agent/event_queue.zig) along its
// model, tests/tla/worker_queue/WorkerQueue.tla, held design.
//
// TLC writes the state graph of the held design with four events, which
// the queue moves as design-held.cfg's six do. Each walk follows the model from its
// first state, at each step taking an action whose edge no walk has crossed
// yet when there is one (graph.mjs `walkGraph`), and runs the same actions on
// lab.zig, which runs the real module: a push, a take, or a drain that
// handles `k` events, none too, and gives back the rest. After every step the events
// that wait in the queue, the taken batch, and the handled events, in order,
// must be ones the model reaches, and a give-back must keep the backlog in
// its own buffer when that buffer has room for the newer events
// (BoundedCopy).
//
// Usage (from the repository root):
//   bun tests/tla/drivers/worker_queue/walk.ts
//   bun tests/tla/drivers/worker_queue/walk.ts --self-check
//   bun tests/tla/drivers/worker_queue/walk.ts --walks 1000 --seed 7
//
// --self-check also plants defects in the module, one line each, and fails
// unless the walks catch every one.
//
// Exit codes: 0 every walk matched, 1 a mismatch (or a planted defect that
// was not caught), 2 a toolchain or build failure.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { loadGraph, walkGraph } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Act = { name: string; kind?: string; k?: number };
type Model = Record<string, any>;
type Result = {
  waiting: number[];
  batch: number[];
  done: number[];
  moved_backlog: boolean;
  error: string | null;
};

const SPEC_DIR = join(TLA_ROOT, "worker_queue");
const MaxEvents = 4;
const Budget = 2;
const MaxPushes = 2;
const MODULE = join(REPO_ROOT, "src", "core", "agent", "event_queue.zig");

// Planted defects in the module, each one line of event_queue.zig changed.
const MUTANTS = [
  {
    name: "give-back-drops-head",
    target: "self.* = .{ .list = list, .start = first };",
    planted: "self.* = .{ .list = list, .start = first + 1 };",
  },
  {
    name: "take-forgets-start",
    target: "return .{ .events = self.list, .start = self.start };",
    planted: "return .{ .events = self.list, .start = 0 };",
  },
];

function flag(name: string): boolean {
  return process.argv.includes(name);
}

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  if (at < 0) return fallback;
  const value = Number(process.argv[at + 1]);
  if (!Number.isInteger(value) || value < 1) fail(2, `${name} needs a positive integer`);
  return value;
}

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

function rng(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function buildLab(moduleSource: string, out: string, name: string): string {
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "--dep", "event_queue",
      `-Mroot=${join(TLA_ROOT, "drivers", "worker_queue", "lab.zig")}`, `-Mevent_queue=${moduleSource}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

async function designGraph(out: string) {
  const dir = join(out, "graph");
  mkdirSync(dir, { recursive: true });
  const cfg = ["SPECIFICATION Spec", "CONSTANTS", `  Design = "held"`, `  Mutant = "none"`,
    `  MaxEvents = ${MaxEvents}`, `  Budget = ${Budget}`, `  MaxPushes = ${MaxPushes}`,
    "INVARIANTS", "  InOrder", "  NoLoss", "  BoundedCopy", "  BoundedScan", ""].join("\n");
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "WorkerQueue", "Driver.cfg", ["WorkerQueue.tla"], SPEC_DIR,
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on the driver's config; see ${join(dir, "tlc.log")}`);
  return loadGraph(join(dir, "graph.dot"));
}

function opOf(act: Act): Record<string, unknown> {
  switch (act.name) {
    case "Push": return { op: "push" };
    case "Take": return { op: "take" };
    case "Handle": return { op: "handle", k: act.k };
    default: return fail(2, `the walk took an action the lab cannot run: ${JSON.stringify(act)}`);
  }
}

// The lab runs every operation of the walk so far and answers for each; the
// last answer is the state after this step.
function runLab(bin: string, ops: Record<string, unknown>[], out: string): Result {
  const opsPath = join(out, "walk.ops.jsonl");
  const resultsPath = join(out, "walk.results.jsonl");
  writeFileSync(opsPath, `${ops.map((op) => JSON.stringify(op)).join("\n")}\n`);
  const run = Bun.spawnSync([bin, opsPath, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) fail(2, `the lab exited ${run.exitCode}:\n${new TextDecoder().decode(run.stderr)}`);
  const results = readFileSync(resultsPath, "utf8").trim().split("\n");
  if (results.length !== ops.length) fail(2, `the lab answered ${results.length} of ${ops.length} operations`);
  return JSON.parse(results[results.length - 1]!) as Result;
}

// What the code shows of a model state: the waiting events, the batch, and
// the handled events, by push order.
function view(state: Model): string {
  return JSON.stringify({ waiting: state.queue, batch: state.batch, done: state.done.map((entry: unknown[]) => entry[0]) });
}

// Walks the lab built as `bin`; true when every walk stayed in the model.
async function walkCode(graph: any, bin: string, out: string, walks: number, seed: number): Promise<boolean> {
  process.exitCode = 0;
  const result = await walkGraph({
    graph,
    walks,
    random: rng(seed),
    autoActs: new Set<string>(),
    nameOf: (act: Act) => act.name,
    sameAct: (a: Act, b: Act) => JSON.stringify(a) === JSON.stringify(b),
    label: (act: Act) => (act.name === "Push" ? `Push(${act.kind})` : act.name === "Handle" ? `Handle(${act.k})` : act.name),
    view,
    open: async () => {
      const ops: Record<string, unknown>[] = [];
      const code = {
        problems: [] as string[],
        async perform(act: Act) {
          ops.push(opOf(act));
        },
        async settle() {
          const shown = runLab(bin, ops, out);
          if (shown.error) code.problems.push(shown.error);
          if (shown.moved_backlog) code.problems.push("a give-back moved the backlog though its buffer had room");
          return { waiting: shown.waiting, batch: shown.batch, done: shown.done };
        },
        async close() {},
      };
      return code;
    },
  });
  const matched = process.exitCode === 0;
  process.exitCode = 0;
  if (matched) console.log(`covered ${result.covered} of ${result.totalEdges} edges in ${result.steps} steps`);
  return matched;
}

const walks = option("--walks", 2000);
const seed = option("--seed", 1);
const out = outDir("worker-queue-walk");
mkdirSync(out, { recursive: true });
const graph = await designGraph(out);
const bin = buildLab(MODULE, out, "lab");
if (!(await walkCode(graph, bin, out, walks, seed))) fail(1, "the queue left WorkerQueue.tla's held design");
console.log("ok    the queue matched the held design on every walk");

if (flag("--self-check")) {
  const source = readFileSync(MODULE, "utf8");
  for (const mutant of MUTANTS) {
    if (!source.includes(mutant.target)) fail(2, `self-check: the target line for "${mutant.name}" is gone from event_queue.zig`);
    const dir = join(out, "mutants", mutant.name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "event_queue.zig"), source.replace(mutant.target, mutant.planted));
    const planted = buildLab(join(dir, "event_queue.zig"), dir, mutant.name);
    console.log(`self-check: ${mutant.name}`);
    if (await walkCode(graph, planted, dir, walks, seed)) fail(1, `self-check: the walks did not catch ${mutant.name}`);
    console.log(`ok    the walks caught ${mutant.name}`);
  }
}
