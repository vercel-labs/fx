// Walks the real Gemini reply reader, session record, 429 reading, and
// `/usage` mapping along tests/tla/gemini_usage/GeminiUsage.tla.
//
// TLC writes the model's state graph for two keys and two replies, once with
// experimental.provider_usage on and once with it off. Every edge whose two
// states look different to the code, or whose step differs, is walked once:
// the driver replays a shortest path to the edge's first state and then takes
// the edge on lab.zig, which reads each reply with the real `consume_stream`,
// records it as the orchestrator does, reads each 429, sent as the list that
// Google sends, through `classifyHttpFailure` and `recordKeyTier` as both
// Gemini transports do, resumes by saving and reading back the session's
// record, and asks `SignIns.connections` what `/usage` shows. Seeded random
// walks follow. After every step the free-tier label and the record's Gemini
// key and plan rows (requests, tokens, cost status, and amount) must equal
// the model's. The lab reads the experiment from a profile in a temporary
// home, as fx does.
//
// The lab is built by build.zig's `gemini-usage-lab` step from a staged copy
// of src/. --self-check builds it again from copies with one planted bug
// each, and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/gemini_usage/walk.ts
//   bun tests/tla/drivers/gemini_usage/walk.ts --self-check
//   bun tests/tla/drivers/gemini_usage/walk.ts --walks 500 --steps 30 --seed 7
//
// Exit codes: 0 every walk matched (and, with --self-check, every planted bug
// was rejected), 1 a mismatch or a planted bug the walk missed, 2 a toolchain
// or build failure.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string };
type Row = [number, number, string, number];
type View = { label: boolean; key: Row; plan: Row };
type Step = { op: string; expect: View; at: string };

const Keys = ["k1", "k2"];

// Planted bugs for --self-check: each replaces one piece of a staged file.
const Mutations: Array<{ name: string; file: string; from: string; to: string }> = [
  // Today's code: no 429 marks the key.
  { name: "current", file: "gateway/google_gemini.zig", from: "    gemini_key_tier.note(key, evidence == .free_tier);\n", to: "    _ = key;\n" },
  { name: "no-plan-guard", file: "core/session_usage/session_usage.zig", from: "return if (billing == .subscription) .unavailable else price;", to: "_ = billing;\n    return price;" },
  { name: "skip-unpriced", file: "core/session_usage/session_usage.zig", from: "var tally: Tally = .{ .requests = 1, .usage = usage };", to: "var tally: Tally = .{ .requests = 1, .usage = if (price == .unavailable) .{} else usage };" },
  { name: "any-429", file: "gateway/gemini_errors.zig", from: "return if (named) .not_free_tier else null;", to: "return if (named) .free_tier else null;" },
  { name: "unkeyed", file: "core/auth/gemini_key_tier.zig", from: "return shared.free_tier and shared.key == keyHash(key);", to: "_ = keyHash(key);\n    return shared.free_tier;" },
  { name: "stale-paid", file: "gateway/google_gemini.zig", from: "    gemini_key_tier.note(key, evidence == .free_tier);\n", to: "    if (evidence == .free_tier) gemini_key_tier.note(key, true);\n" },
  { name: "no-gate", file: "gateway/google_gemini.zig", from: "    if (!experiments.on(.provider_usage)) return;\n", to: "" },
  { name: "plan-noted", file: "gateway/google_gemini.zig", from: "    if (route == .api_key) plan.key_tier = gemini_errors.tierEvidence(status_code, body);\n", to: "    plan.key_tier = gemini_errors.tierEvidence(status_code, body);\n" },
  { name: "object-only", file: "gateway/gemini_errors.zig", from: `if (std.mem.startsWith(u8, std.mem.trimStart(u8, body, &std.ascii.whitespace), "[")) {`, to: `if (false) {` },
];

function flag(name: string): boolean {
  return process.argv.includes(name);
}

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  if (at < 0) return fallback;
  const value = Number(process.argv[at + 1]);
  if (!Number.isInteger(value) || value < 0) throw new Error(`${name} takes a whole number`);
  return value;
}

const options = {
  selfCheck: flag("--self-check"),
  walks: option("--walks", 300),
  steps: option("--steps", 30),
  seed: option("--seed", 1),
};

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// mulberry32: small, seedable, and the same in every runtime.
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

/// Stages src/ with `mutation` applied and builds the lab from it.
function buildLab(out: string, name: string, mutation?: { file: string; from: string; to: string }): string {
  const stage = join(out, `${name}-stage`);
  rmSync(stage, { recursive: true, force: true });
  const src = join(stage, "src");
  cpSync(join(REPO_ROOT, "src"), src, { recursive: true });
  cpSync(join(TLA_ROOT, "drivers", "gemini_usage", "lab.zig"), join(src, "gemini_usage_lab_root.zig"));
  if (mutation) {
    const path = join(src, mutation.file);
    const source = readFileSync(path, "utf8");
    if (!source.includes(mutation.from)) fail(2, `planted bug ${name} no longer matches ${mutation.file}`);
    writeFileSync(path, source.replace(mutation.from, mutation.to));
  }
  const prefix = join(out, `${name}-bin`);
  const build = Bun.spawnSync(
    ["zig", "build", "gemini-usage-lab", "-Doptimize=Debug", `-Dgemini-usage-lab-root=${join(src, "gemini_usage_lab_root.zig")}`,
      "--prefix", prefix],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return join(prefix, "bin", "gemini_usage_lab");
}

async function loadGraph(out: string, experiment: boolean): Promise<Graph> {
  const dir = join(out, `graph-${experiment ? "on" : "off"}`);
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    Keys = {"k1", "k2"}`, "    MaxRequests = 2",
    `    Experiment = ${experiment ? "TRUE" : "FALSE"}`, `    Design = "a"`, `    Bug = "none"`, "CHECK_DEADLOCK FALSE",
    "INVARIANTS", "    TypeOK", "    KeyNeverPriced", "    PlanNeverPriced", "    TokensKept", "    NoReprice",
    "    LabelFromGoogle", "    LabelNeedsExperiment", "    LabelUsed", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "GeminiUsage", "Driver.cfg", ["GeminiUsage.tla"], join(TLA_ROOT, "gemini_usage"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on GeminiUsage.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  let init = "";
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
    if (edge) {
      const [, from, to, label] = edge;
      if (!next.has(from!)) next.set(from!, []);
      next.get(from!)!.push({ to: to!, label: label! });
      continue;
    }
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!node) continue;
    const [, id, label, rest] = node;
    const state: Model = {};
    for (const entry of unescape(label!).split(/\n(?=\/\\ )/)) {
      const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (match) state[match[1]!] = parseValue(match[2]!.trim());
    }
    states.set(id!, state);
    if (/style\s*=\s*filled/.test(rest!)) init = id!;
  }
  if (!init) fail(2, "the graph has no initial state");
  console.log(`graph (experiment ${experiment ? "on" : "off"}): ${states.size} states, ${[...next.values()].reduce((sum, edges) => sum + edges.length, 0)} edges, ${run.durationMs} ms`);
  return { states, next, init };
}

/// A row of the record, as `Tally.costStatus` names its cost.
function rowOf(reqs: Model[]): Row {
  if (reqs.length === 0) return [0, 0, "none", 0];
  const priced = reqs.filter((r) => ["reported", "estimated", "partial"].includes(r.price.kind));
  const tokens = reqs.reduce((sum, r) => sum + (r.tokens as number), 0);
  const amount = priced.reduce((sum, r) => sum + (r.price.amount as number), 0);
  let status = "unavailable";
  if (priced.length > 0) {
    if (priced.length < reqs.length || priced.some((r) => r.price.kind === "partial")) status = "partial";
    else if (priced.some((r) => r.price.kind === "estimated")) status = "estimated";
    else status = "reported";
  }
  return [reqs.length, tokens, status, amount];
}

function viewOf(model: Model): View {
  const reqs = model.reqs as Model[];
  return {
    label: Keys.includes(model.cred) && model.mark.key === model.cred && model.mark.free === true,
    key: rowOf(reqs.filter((r) => Keys.includes(r.cred))),
    plan: rowOf(reqs.filter((r) => r.cred === "plan")),
  };
}

/// The lab operation for the model's step from `from` to `to`.
function opFor(label: string, from: Model, to: Model, reply: number): string {
  switch (label) {
    case "Switch": return `switch ${to.cred}`;
    case "ChangeTier": return "tier";
    case "Reply": {
      const added = (to.reqs as Model[])[(to.reqs as Model[]).length - 1]!;
      return `reply ${to.sent - from.sent} ${added.input} ${reply}`;
    }
    case "Refused": {
      // On the plan, the 429 names a free-tier quota, which must still mark
      // nothing. On a key, a 429 that changed nothing may have named no quota
      // or repeated the newest evidence; the code must leave everything as it
      // was either way.
      if (from.cred === "plan") return "refuse free_tier";
      const same = JSON.stringify(from.lastRun) === JSON.stringify(to.lastRun) && JSON.stringify(from.lastEv) === JSON.stringify(to.lastEv);
      return `refuse ${same ? "none" : to.lastRun.ev}`;
    }
    case "Restart": return "restart";
    default: throw new Error(`no mapping for model action ${label}`);
  }
}

function pathsFromInit(graph: Graph): Map<string, Array<{ from: string; to: string; label: string }>> {
  const paths = new Map<string, Array<{ from: string; to: string; label: string }>>([[graph.init, []]]);
  const queue = [graph.init];
  while (queue.length > 0) {
    const at = queue.shift()!;
    for (const edge of graph.next.get(at) ?? []) {
      if (paths.has(edge.to)) continue;
      paths.set(edge.to, [...paths.get(at)!, { from: at, to: edge.to, label: edge.label }]);
      queue.push(edge.to);
    }
  }
  return paths;
}

/// The walks: each distinct edge once along a shortest path, then seeded
/// random walks. Each walk starts with `reset`.
function walksOf(graph: Graph): Step[][] {
  const paths = pathsFromInit(graph);
  let replies = 0;
  const stepOf = (from: string, to: string, label: string): Step => {
    const target = graph.states.get(to)!;
    replies += 1;
    return { op: opFor(label, graph.states.get(from)!, target, replies), expect: viewOf(target), at: to };
  };
  const start = (): Step => ({ op: "reset", expect: viewOf(graph.states.get(graph.init)!), at: graph.init });
  const walks: Step[][] = [];
  const seen = new Set<string>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const source = graph.states.get(from)!;
      const step = stepOf(from, edge.to, edge.label);
      const key = `${source.cred} ${JSON.stringify(source.mark)} ${JSON.stringify(viewOf(source))} ${step.op.replace(/^(reply \S+ \S+) \d+$/, "$1")} ${JSON.stringify(step.expect)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      walks.push([start(), ...paths.get(from)!.map((hop) => stepOf(hop.from, hop.to, hop.label)), step]);
    }
  }
  const random = rng(options.seed);
  for (let walk = 0; walk < options.walks; walk += 1) {
    const steps = [start()];
    let at = graph.init;
    for (let step = 0; step < options.steps; step += 1) {
      const edges = graph.next.get(at) ?? [];
      if (edges.length === 0) break;
      const edge = edges[Math.floor(random() * edges.length)]!;
      steps.push(stepOf(at, edge.to, edge.label));
      at = edge.to;
    }
    walks.push(steps);
  }
  return walks;
}

/// A home whose profile turns experimental.provider_usage on or off.
function homeFor(out: string, experiment: boolean): string {
  const home = join(out, `home-${experiment ? "on" : "off"}`);
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ experimental: { provider_usage: experiment } }));
  return home;
}

/// Runs every walk on the lab at `bin`; the first mismatch, or null.
async function walkOn(bin: string, home: string, walks: Step[][]): Promise<string | null> {
  const steps = walks.flat();
  const proc = Bun.spawn([bin], {
    stdin: new TextEncoder().encode(steps.map((step) => step.op).join("\n") + "\n"),
    stdout: "pipe",
    stderr: "pipe",
    env: { FX_SOUND: "0", HOME: home, PATH: process.env.PATH ?? "" },
  });
  const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  const lines = stdout.split("\n").filter((line) => line.length > 0);
  for (const [index, step] of steps.entries()) {
    const line = lines[index];
    if (line === undefined) return `the lab stopped at step ${index} (${step.op}), exit ${code}: ${stderr.trim().slice(0, 2000)}`;
    const real = JSON.parse(line) as View;
    if (JSON.stringify(real) !== JSON.stringify(step.expect)) {
      return `step ${index} (${step.op}) to model state ${step.at}:\n  model ${JSON.stringify(step.expect)}\n  real  ${JSON.stringify(real)}`;
    }
  }
  if (code !== 0) return `the lab exited ${code}: ${stderr.trim().slice(0, 2000)}`;
  return null;
}

const out = outDir("gemini-usage");
const runs = await Promise.all([true, false].map(async (experiment) => {
  const graph = await loadGraph(out, experiment);
  return { experiment, home: homeFor(out, experiment), walks: walksOf(graph) };
}));

/// The first mismatch of any run on the lab at `bin`, or null.
async function walkAll(bin: string): Promise<string | null> {
  for (const run of runs) {
    const mismatch = await walkOn(bin, run.home, run.walks);
    if (mismatch) return `experiment ${run.experiment ? "on" : "off"}: ${mismatch}`;
  }
  return null;
}

const lab = buildLab(out, "lab");
const mismatch = await walkAll(lab);
if (mismatch) fail(1, `the real code left the model:\n${mismatch}\noutput: ${out}`);
for (const run of runs) {
  const steps = run.walks.reduce((sum, walk) => sum + walk.length, 0);
  console.log(`ok (experiment ${run.experiment ? "on" : "off"}): ${run.walks.length} walks, ${steps} steps, every step matched the model`);
}

if (options.selfCheck) {
  let missed = 0;
  for (const mutation of Mutations) {
    const caught = await walkAll(buildLab(out, `lab-${mutation.name}`, mutation));
    if (caught) console.log(`ok: planted bug ${mutation.name} rejected: ${caught.split("\n")[0]}`);
    else {
      console.log(`FAIL: planted bug ${mutation.name} was not rejected`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted bugs were not rejected; output: ${out}`);
}
