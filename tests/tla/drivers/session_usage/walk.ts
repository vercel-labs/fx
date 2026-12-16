// Walks the real session usage record (src/core/session_usage/session_usage.zig)
// along its model, tests/tla/session_usage/SessionUsage.tla.
//
// TLC writes the model's state graph. Every edge whose two states look
// different to the code, or whose step differs, is walked once: the driver
// replays a shortest path to the edge's first state and then takes the edge,
// on lab.zig, which runs the real module the way the session writer does:
// record a reply into a copy, save it as one `set usage` value, keep it; a
// crash drops the running state; a resume reads the saved value back. Seeded
// random walks follow. After every step the saved and running views must
// equal the model's: how often the providers record counts each request,
// the tokens it and the D92 totals hold of each, and the open requests with
// their evidence, in order.
//
// The lab builds the module from a copy whose `max_open` is the model's
// MaxOpen, 2, so the walk reaches the oldest open request settling. The walk
// takes the counts "none" and "one", which keeps the graph near 90,000
// states; check.sh checks the model with "two" as well. A delivery that
// leaves the known count as it was is sent with no count on each edge, and
// with no count or the known count again on the random walks.
//
// --self-check builds the lab from copies of the module with one planted bug
// each, and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/session_usage/walk.ts
//   bun tests/tla/drivers/session_usage/walk.ts --self-check
//   bun tests/tla/drivers/session_usage/walk.ts --walks 500 --steps 40 --seed 7
//
// Exit codes: 0 every walk matched (and, with --self-check, every planted bug
// was rejected), 1 a mismatch or a planted bug the walk missed, 2 a toolchain
// or build failure.
import { copyFileSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string };
type View = { counted: number[]; tokens: number[]; totals: number[]; open: string[][] };
type Observed = { up: boolean; saved: View; running: View | null };
type Step = { op: string; expect: Observed; at: string };

// The model's constants for the graph the driver walks.
const Named = ["a", "b", "c"];
const Unnamed = ["u"];
const Requests = [...Named, ...Unnamed];
const MaxOpen = 2;
const Counts = ["none", "one"];
const Tokens: Record<string, number> = { none: 0, one: 1, two: 2 };
const ModuleDir = join(REPO_ROOT, "src", "core", "session_usage");

// Planted bugs for --self-check: each replaces one piece of the real module.
const Mutations: Array<{ name: string; from: string; to: string }> = [
  { name: "no-dedupe", from: "if (request_id) |id| if (self.findOpen(source.provider, id)) |open| {", to: "if (request_id) |id| if (if (id.len == 0) self.findOpen(source.provider, id) else null) |open| {" },
  { name: "count-replaced", from: "totals.move(recorded.before, recorded.after);", to: "totals.add(reply.usage);" },
  { name: "totals-keep-first", from: "totals.move(recorded.before, recorded.after);", to: "if (recorded.outcome != .replaced) totals.add(reply.usage);" },
  { name: "forget-count", from: "open.usage = before.updatedBy(usage);", to: "open.usage = usage;" },
  { name: "keep-first", from: "            open.price = priceUnder(self.row_buffer[open.row].billing, source.price);\n", to: "" },
  { name: "evict-drops", from: "        self.row_buffer[oldest.row].settled.add(.ofRequest(oldest.usage, oldest.price));\n", to: "        _ = oldest;\n" },
  { name: "resume-drops-open", from: "    for (wire.open) |open| {", to: "    for (wire.open[0..0]) |open| {" },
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
  walks: option("--walks", 200),
  steps: option("--steps", 40),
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

/// Builds lab.zig on a copy of the module with `max_open` set to the
/// model's and `mutation` applied.
function buildLab(out: string, name: string, mutation?: { from: string; to: string }): string {
  const dir = join(out, `${name}-module`);
  mkdirSync(dir, { recursive: true });
  let source = readFileSync(join(ModuleDir, "session_usage.zig"), "utf8");
  const bound = "pub const max_open = 16;";
  if (!source.includes(bound)) fail(2, `the module no longer declares \`${bound}\``);
  source = source.replace(bound, `pub const max_open = ${MaxOpen};`);
  if (mutation) {
    if (!source.includes(mutation.from)) fail(2, `planted bug ${name} no longer matches the module`);
    source = source.replace(mutation.from, mutation.to);
  }
  writeFileSync(join(dir, "session_usage.zig"), source);
  copyFileSync(join(ModuleDir, "decimal.zig"), join(dir, "decimal.zig"));
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "--dep", "session_usage",
      `-Mroot=${join(TLA_ROOT, "drivers", "session_usage", "lab.zig")}`, `-Msession_usage=${join(dir, "session_usage.zig")}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const set = (names: string[]) => `{${names.map((name) => `"${name}"`).join(", ")}}`;
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    Named = ${set(Named)}`, `    Unnamed = ${set(Unnamed)}`,
    `    MaxOpen = ${MaxOpen}`, "    MaxDeliveries = 2", "    MaxCrashes = 2", `    Counts = ${set(Counts)}`, "    LateDuplicates = FALSE",
    `    Bug = "none"`, "CHECK_DEADLOCK FALSE", "INVARIANTS", "    TypeOK", "    CountedOnce", "    TotalsMatch",
    "    NewestEvidence", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "SessionUsage", "Driver.cfg", ["SessionUsage.tla"], join(TLA_ROOT, "session_usage"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on SessionUsage.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  console.log(`graph: ${states.size} states, ${[...next.values()].reduce((sum, edges) => sum + edges.length, 0)} edges, ${run.durationMs} ms`);
  return { states, next, init };
}

const idOf = (request: string) => (Named.includes(request) ? `gen_${request}` : "-");

function viewOf(model: Model, side: "s" | "m"): View {
  const open = model[`${side}open`] as Array<{ req: string; price: string; count: string }>;
  const settled = model[`${side}settled`] as Record<string, number>;
  const settledTokens = model[`${side}stokens`] as Record<string, number>;
  const totals = model[`${side}totals`] as Record<string, number>;
  const entriesOf = (request: string) => open.filter((entry) => entry.req === request);
  return {
    counted: Requests.map((request) => settled[request]! + entriesOf(request).length),
    tokens: Requests.map((request) => settledTokens[request]! + entriesOf(request).reduce((sum, entry) => sum + Tokens[entry.count]!, 0)),
    totals: Requests.map((request) => totals[request]!),
    open: open.map((entry) => [idOf(entry.req), entry.price, entry.count]),
  };
}

function expected(model: Model): Observed {
  return { up: model.up, saved: viewOf(model, "s"), running: model.up ? viewOf(model, "m") : null };
}

/// The lab operation for the model's step from `from` to `to`. A delivery
/// that leaves the known count as it was reported no count, or, with
/// `repeat`, the known count again: both reach the same model state.
function opFor(label: string, from: Model, to: Model, repeat: boolean): string {
  switch (label) {
    case "Deliver": {
      const request = Requests.find((name) => to.delivered[name] === from.delivered[name] + 1);
      if (!request) throw new Error("a Deliver step that delivered nothing");
      const changed = to.known[request] !== from.known[request];
      const count = changed || repeat ? to.known[request] : "none";
      return `deliver ${Requests.indexOf(request)} ${idOf(request)} ${to.newest[request]} ${count}`;
    }
    case "Crash": return "crash";
    case "Resume": return "resume";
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
  const stepOf = (from: string, to: string, label: string, repeat = false): Step => {
    const target = graph.states.get(to)!;
    return { op: opFor(label, graph.states.get(from)!, target, repeat), expect: expected(target), at: to };
  };
  const start = (): Step => ({ op: "reset", expect: expected(graph.states.get(graph.init)!), at: graph.init });
  const walks: Step[][] = [];
  const seen = new Set<string>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const step = stepOf(from, edge.to, edge.label);
      const key = `${JSON.stringify(expected(graph.states.get(from)!))} ${step.op} ${JSON.stringify(step.expect)}`;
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
      steps.push(stepOf(at, edge.to, edge.label, random() < 0.5));
      at = edge.to;
    }
    walks.push(steps);
  }
  return walks;
}

const zero: View = { counted: Requests.map(() => 0), tokens: Requests.map(() => 0), totals: Requests.map(() => 0), open: [] };

/// Runs every walk on the lab at `bin`; the first mismatch, or null.
async function walkOn(bin: string, walks: Step[][]): Promise<string | null> {
  const steps = walks.flat();
  const proc = Bun.spawn([bin], { stdin: new TextEncoder().encode(steps.map((step) => step.op).join("\n") + "\n"), stdout: "pipe", stderr: "pipe" });
  const [stdout, stderr, code] = await Promise.all([new Response(proc.stdout).text(), new Response(proc.stderr).text(), proc.exited]);
  const lines = stdout.split("\n").filter((line) => line.length > 0);
  for (const [index, step] of steps.entries()) {
    const line = lines[index];
    if (line === undefined) return `the lab stopped at step ${index} (${step.op}), exit ${code}: ${stderr.trim()}`;
    const raw = JSON.parse(line) as { up: boolean; saved: View | null; running: View | null };
    const real: Observed = { up: raw.up, saved: raw.saved ?? zero, running: raw.running };
    if (JSON.stringify(real) !== JSON.stringify(step.expect)) {
      return `step ${index} (${step.op}) to model state ${step.at}:\n  model ${JSON.stringify(step.expect)}\n  real  ${JSON.stringify(real)}`;
    }
  }
  if (code !== 0) return `the lab exited ${code}: ${stderr.trim()}`;
  return null;
}

const out = outDir("session-usage");
const graph = await loadGraph(out);
const walks = walksOf(graph);
const steps = walks.reduce((sum, walk) => sum + walk.length, 0);
const lab = buildLab(out, "lab");
const mismatch = await walkOn(lab, walks);
if (mismatch) fail(1, `the real module left the model:\n${mismatch}\noutput: ${out}`);
console.log(`ok: ${walks.length} walks, ${steps} steps, every step matched the model`);

if (options.selfCheck) {
  let missed = 0;
  for (const mutation of Mutations) {
    const caught = await walkOn(buildLab(out, `lab-${mutation.name}`, mutation), walks);
    if (caught) console.log(`ok: planted bug ${mutation.name} rejected: ${caught.split("\n")[0]}`);
    else {
      console.log(`FAIL: planted bug ${mutation.name} was not rejected`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted bugs were not rejected; output: ${out}`);
}
