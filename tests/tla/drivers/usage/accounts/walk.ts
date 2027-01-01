// Walks the real connected-accounts reader (src/usage/accounts.zig) along its
// model, tests/tla/usage/ConnectedAccounts.tla.
//
// TLC writes the state graph of two small configs: "accounts", one process
// with AI Gateway and Grok, and "shared", two processes that share one Grok
// account's cache. Every edge whose step or whose two states look different
// to the code is walked once: the driver replays a shortest path to the
// edge's first state and then takes the edge. Seeded random walks follow.
// Each walk starts one lab.zig process per model process, all on one fresh
// home folder, so the processes share the real usage cache, its files and
// its locks. After every step each lab reports what its reader shows: each
// account's status, the fetch time of its report and whose report it is,
// and the fetch each account has in flight. Each must equal the model's.
//
// --self-check builds the lab from copies of src/usage/ with one planted bug
// each, and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/usage/accounts/walk.ts
//   bun tests/tla/drivers/usage/accounts/walk.ts --self-check
//   bun tests/tla/drivers/usage/accounts/walk.ts --walks 100 --steps 30 --seed 7
//
// Exit codes: 0 every walk matched (and, with --self-check, every planted bug
// was rejected), 1 a mismatch or a planted bug the walk missed, 2 a toolchain
// or build failure.
import { copyFileSync, cpSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../../lib/tlc";

type Value = number | boolean | string | Value[] | { [key: string]: Value };
type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string };
type Config = { name: string; procs: string[]; builtIn: string[]; maxt: number; active: string };
type Op = { proc: string | "all"; line: string };
type Step = { op: Op; expect: Record<string, string>; at: string };

const Configs: Config[] = [
  { name: "accounts", procs: ["p1"], builtIn: ["gw", "gk"], maxt: 1, active: "gw" },
  { name: "shared", procs: ["p1", "p2"], builtIn: ["gk"], maxt: 0, active: "gk" },
];
const PerProc = ["open", "ever", "signed", "fetch", "lastStart", "failedAt", "failed", "owed", "entry"];
const UsageDir = join(REPO_ROOT, "src", "usage");
const LabSource = join(TLA_ROOT, "drivers", "usage", "accounts", "lab.zig");
const StepTimeoutMs = 15_000;

// Planted bugs for --self-check: each replaces one piece of the real code.
const Mutations: Array<{ name: string; file: string; from: string; to: string }> = [
  {
    name: "forget-keeps-sign-in", file: "usage.zig",
    from: "        self.dropSessionLocked(.no_gateway_sign_in);\n        if (self.fetch_state.in_flight) self.cancel.store(true, .release);\n",
    to: "        if (self.fetch_state.in_flight) self.cancel.store(true, .release);\n",
  },
  {
    name: "forget-no-cancel", file: "usage.zig",
    from: "        self.dropSessionLocked(.no_gateway_sign_in);\n        if (self.fetch_state.in_flight) self.cancel.store(true, .release);\n",
    to: "        self.dropSessionLocked(.no_gateway_sign_in);\n",
  },
  {
    name: "install-any", file: "usage.zig",
    from: "        const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;\n        if (current) {\n            // This sign-in has had its fetch.",
    to: "        const current = self.session != null;\n        if (current) {\n            // This sign-in has had its fetch.",
  },
  {
    name: "no-floor-reset", file: "usage.zig",
    from: "        self.fetch_state.last_start_ms = null;\n        self.fetch_state.failed_at_ms = null;\n        self.fetch_owed = true;\n",
    to: "        self.fetch_owed = true;\n",
  },
  {
    name: "keep-entry-on-switch", file: "usage.zig",
    from: "        if (self.entry) |*e| e.deinit();\n        self.entry = null;\n        self.reloadEntryLocked();\n    }\n\n    /// A fetch `inline_fetches` queued",
    to: "        self.reloadEntryLocked();\n    }\n\n    /// A fetch `inline_fetches` queued",
  },
  {
    name: "refresh-first-only", file: "accounts.zig",
    from: "        while (it.next()) |provider| _ = self.dashboards.getPtr(provider).refresh();",
    to: "        if (it.next()) |provider| _ = self.dashboards.getPtr(provider).refresh();",
  },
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
  walks: option("--walks", 60),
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

// ---------------------------------------------------------------------------
// TLC's values, as TLC prints them: functions as (k :> v @@ ...), tuples,
// sets, records, numbers, booleans, strings, and model values as names.

function parseValue(text: string): Value {
  let at = 0;
  const space = () => { while (/\s/.test(text[at] ?? "")) at += 1; };
  const take = (token: string) => {
    space();
    if (!text.startsWith(token, at)) throw new Error(`expected ${token} at ${at} in ${text}`);
    at += token.length;
  };
  const value = (): Value => {
    space();
    for (const [open, close] of [["<<", ">>"], ["{", "}"]] as const) {
      if (!text.startsWith(open, at)) continue;
      at += open.length;
      const items: Value[] = [];
      space();
      if (text.startsWith(close, at)) { at += close.length; return items; }
      for (;;) {
        items.push(value());
        space();
        if (text[at] === ",") { at += 1; continue; }
        take(close);
        return items;
      }
    }
    if (text[at] === "(") {
      at += 1;
      const fn: Record<string, Value> = {};
      for (;;) {
        const key = String(value());
        take(":>");
        fn[key] = value();
        space();
        if (text.startsWith("@@", at)) { at += 2; continue; }
        take(")");
        return fn;
      }
    }
    if (text[at] === "[") {
      at += 1;
      const record: Record<string, Value> = {};
      for (;;) {
        space();
        const key = /^[A-Za-z_][A-Za-z0-9_]*/.exec(text.slice(at))?.[0];
        if (!key) throw new Error(`expected a field at ${at} in ${text}`);
        at += key.length;
        take("|->");
        record[key] = value();
        space();
        if (text[at] === ",") { at += 1; continue; }
        take("]");
        return record;
      }
    }
    if (text[at] === "\"") {
      const end = text.indexOf("\"", at + 1);
      const string = text.slice(at + 1, end);
      at = end + 1;
      return string;
    }
    const word = /^(-?\d+|[A-Za-z_][A-Za-z0-9_]*)/.exec(text.slice(at))?.[0];
    if (!word) throw new Error(`cannot read a value at ${at} in ${text}`);
    at += word.length;
    if (word === "TRUE") return true;
    if (word === "FALSE") return false;
    return /^-?\d+$/.test(word) ? Number(word) : word;
  };
  const result = value();
  space();
  if (at !== text.length) throw new Error(`trailing text at ${at} in ${text}`);
  return result;
}

async function loadGraph(out: string, config: Config): Promise<Graph> {
  const dir = join(out, `graph-${config.name}`);
  const set = (names: string[]) => `{${names.join(", ")}}`;
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    Procs = ${set(config.procs)}`, `    BuiltIn = ${set(config.builtIn)}`,
    "    Configured = {c1}", "    Switchable = {gk}", "    N = 2", "    None = None", "    FLOOR = 1", "    TIMER = 2",
    `    MAXT = ${config.maxt}`, `    Active = ${config.active}`, "    Hostile = TRUE", `    Variant = "design"`,
    "CHECK_DEADLOCK FALSE", "INVARIANTS", "    TypeOK", "    OneFetchPerAccount", "    StampOwnIdentity", "    CacheOwned", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "ConnectedAccounts", "Driver.cfg", ["ConnectedAccounts.tla"], join(TLA_ROOT, "usage"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on ConnectedAccounts.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  rmSync(join(dir, "graph.dot"));
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  let init = "";
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
    if (edge) {
      const [, from, to, label] = edge;
      if (from === to) continue;
      if (!next.has(from!)) next.set(from!, []);
      const edges = next.get(from!)!;
      if (!edges.some((e) => e.to === to && e.label === label)) edges.push({ to: to!, label: label! });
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
  if (!init) fail(2, `the ${config.name} graph has no initial state`);
  const edgeCount = [...next.values()].reduce((sum, edges) => sum + edges.length, 0);
  console.log(`graph ${config.name}: ${states.size} states, ${edgeCount} edges, ${run.durationMs} ms`);
  return { states, next, init };
}

// ---------------------------------------------------------------------------
// What the model says each process's reader shows.

function newer(x: any, y: any): any {
  if (x === "None") return y;
  if (y === "None") return x;
  return y.at >= x.at ? y : x;
}

function observed(model: Model, config: Config, p: string): string {
  const open = model.open[p] as boolean;
  const rows: Record<string, unknown> = {};
  if (open) {
    for (const a of config.builtIn) {
      const n = model.signed[p][a] as number;
      if (n === 0) continue;
      const fetching = (model.fetch[p][a] as unknown[]).length > 0;
      const status = fetching ? "fetching" : model.failed[p][a] ? "failed" : "ready";
      const stamp = newer(model.entry[p][a], (model.cache[a] as Value[])[n - 1]);
      rows[a] = { status, stamp: stamp === "None" ? null : { at: stamp.at, owner: stamp.owner } };
    }
    rows.c1 = { status: "unavailable" };
  }
  const fetch: Record<string, unknown> = {};
  for (const a of ["gw", "gk"]) {
    const records = config.builtIn.includes(a) ? (model.fetch[p][a] as any[]) : [];
    fetch[a] = records.map((f) => ({ n: f.n, at: f.at, cancelled: f.cancelled }));
  }
  return JSON.stringify({ open, rows, fetch });
}

/// What a lab printed, in the same shape: rows only while open.
function normalize(line: string): string {
  const real = JSON.parse(line) as { open: boolean; rows: Record<string, unknown>; fetch: Record<string, unknown> };
  const rows: Record<string, unknown> = {};
  if (real.open) for (const key of ["gw", "gk", "c1"]) if (real.rows[key] !== undefined) rows[key] = real.rows[key];
  return JSON.stringify({ open: real.open, rows, fetch: { gw: real.fetch.gw, gk: real.fetch.gk } });
}

function expectAll(model: Model, config: Config): Record<string, string> {
  return Object.fromEntries(config.procs.map((p) => [p, observed(model, config, p)]));
}

/// The lab step for the model's step from `from` to `to`.
function opFor(config: Config, label: string, from: Model, to: Model): Op {
  if (label === "Tick") return { proc: "all", line: `now ${to.now}` };
  const changed = config.procs.filter((p) => PerProc.some((v) => JSON.stringify(from[v][p]) !== JSON.stringify(to[v][p])));
  if (changed.length !== 1) throw new Error(`a ${label} step that changed ${changed.length} processes`);
  const p = changed[0]!;
  const acct = () => {
    const a = config.builtIn.find((name) => JSON.stringify(from.fetch[p][name]) !== JSON.stringify(to.fetch[p][name]));
    if (!a) throw new Error(`a ${label} step that changed no fetch`);
    return a;
  };
  switch (label.replace(/Step$/, "")) {
    case "Open": {
      const signed = (a: string) => (config.builtIn.includes(a) ? to.signed[p][a] : 0);
      return { proc: p, line: `open ${signed("gw")} ${signed("gk")}` };
    }
    case "Close": return { proc: p, line: "close" };
    case "Manual": return { proc: p, line: "manual" };
    case "Poll": return { proc: p, line: "poll" };
    case "Complete": return { proc: p, line: `complete ${acct()}` };
    case "Fail": return { proc: p, line: `fail ${acct()}` };
    default: throw new Error(`no mapping for model action ${label}`);
  }
}

function pathsFromInit(graph: Graph): Map<string, Array<{ from: string; to: string; label: string }>> {
  const paths = new Map<string, Array<{ from: string; to: string; label: string }>>([[graph.init, []]]);
  const queue = [graph.init];
  for (let head = 0; head < queue.length; head += 1) {
    const at = queue[head]!;
    for (const edge of graph.next.get(at) ?? []) {
      if (paths.has(edge.to)) continue;
      paths.set(edge.to, [...paths.get(at)!, { from: at, to: edge.to, label: edge.label }]);
      queue.push(edge.to);
    }
  }
  return paths;
}

/// The walks: each distinct edge once along a shortest path, then seeded
/// random walks.
function walksOf(graph: Graph, config: Config): Step[][] {
  const paths = pathsFromInit(graph);
  const stepOf = (from: string, to: string, label: string): Step => {
    const target = graph.states.get(to)!;
    return { op: opFor(config, label, graph.states.get(from)!, target), expect: expectAll(target, config), at: to };
  };
  const walks: Step[][] = [];
  const seen = new Set<string>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const step = stepOf(from, edge.to, edge.label);
      const key = `${JSON.stringify(expectAll(graph.states.get(from)!, config))} ${step.op.proc} ${step.op.line} ${JSON.stringify(step.expect)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      walks.push([...paths.get(from)!.map((hop) => stepOf(hop.from, hop.to, hop.label)), step]);
    }
  }
  const random = rng(options.seed);
  for (let walk = 0; walk < options.walks; walk += 1) {
    const steps: Step[] = [];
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

// ---------------------------------------------------------------------------
// The real side.

/// Builds lab.zig in a scratch src/ beside a copy of src/usage/ with
/// `mutation` applied and a link to the real src/core/.
function buildLab(out: string, name: string, mutation?: { file: string; from: string; to: string }): string {
  const root = join(out, `${name}-src`);
  cpSync(UsageDir, join(root, "usage"), { recursive: true });
  symlinkSync(join(REPO_ROOT, "src", "core"), join(root, "core"));
  copyFileSync(LabSource, join(root, "accounts_lab.zig"));
  if (mutation) {
    const path = join(root, "usage", mutation.file);
    const source = readFileSync(path, "utf8");
    if (!source.includes(mutation.from)) fail(2, `planted bug ${name} no longer matches ${mutation.file}`);
    writeFileSync(path, source.replace(mutation.from, mutation.to));
  }
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "-lc", `-Mroot=${join(root, "accounts_lab.zig")}`, "--name", name, `-femit-bin=${bin}`],
    { cwd: out, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

class Lab {
  private proc;
  private buffer = "";
  private reader;
  private decoder = new TextDecoder();

  constructor(bin: string, home: string) {
    this.proc = Bun.spawn([bin, home], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
    this.reader = this.proc.stdout.getReader();
  }

  async step(line: string): Promise<string> {
    this.proc.stdin.write(`${line}\n`);
    this.proc.stdin.flush();
    const deadline = Date.now() + StepTimeoutMs;
    for (;;) {
      const newline = this.buffer.indexOf("\n");
      if (newline >= 0) {
        const answer = this.buffer.slice(0, newline);
        this.buffer = this.buffer.slice(newline + 1);
        return answer;
      }
      const left = deadline - Date.now();
      if (left <= 0) throw new Error(`the lab gave no answer to "${line}" in ${StepTimeoutMs} ms`);
      const chunk = await Promise.race([
        this.reader.read(),
        new Promise<{ done: true; value: undefined }>((done) => setTimeout(() => done({ done: true, value: undefined }), left)),
      ]);
      if (chunk.done) {
        if (Date.now() >= deadline) throw new Error(`the lab gave no answer to "${line}" in ${StepTimeoutMs} ms`);
        const stderr = await new Response(this.proc.stderr).text();
        throw new Error(`the lab exited during "${line}": ${stderr.trim()}`);
      }
      this.buffer += this.decoder.decode(chunk.value);
    }
  }

  async finish(): Promise<string | null> {
    this.proc.stdin.end();
    const timer = setTimeout(() => this.proc.kill(), StepTimeoutMs);
    const code = await this.proc.exited;
    clearTimeout(timer);
    if (code === 0) return null;
    return `the lab exited ${code}: ${(await new Response(this.proc.stderr).text()).trim()}`;
  }
}

/// Runs one walk on fresh labs; the first mismatch, or null.
async function walkOn(bin: string, config: Config, steps: Step[], out: string): Promise<string | null> {
  const home = mkdtempSync(join(out, "home-"));
  mkdirSync(join(home, ".fx"), { mode: 0o700 });
  const labs = new Map(config.procs.map((p) => [p, new Lab(bin, home)]));
  try {
    for (const [index, step] of steps.entries()) {
      const actors = step.op.proc === "all" ? config.procs : [step.op.proc];
      // The acting processes first, so the others observe after the step.
      const order = [...actors, ...config.procs.filter((p) => !actors.includes(p))];
      for (const p of order) {
        const line = actors.includes(p) ? step.op.line : "observe";
        const real = normalize(await labs.get(p)!.step(line));
        if (real !== step.expect[p]) {
          return `${config.name} step ${index} (${step.op.proc}: ${step.op.line}) to model state ${step.at}, process ${p}:\n` +
            `  model ${step.expect[p]}\n  real  ${real}`;
        }
      }
    }
  } catch (err) {
    return `${config.name}: ${(err as Error).message}`;
  } finally {
    for (const lab of labs.values()) {
      const exit = await lab.finish();
      if (exit) return `${config.name}: ${exit}`;
    }
    rmSync(home, { recursive: true, force: true });
  }
  return null;
}

async function walkAll(bin: string, plans: Array<{ config: Config; walks: Step[][] }>, out: string): Promise<string | null> {
  for (const { config, walks } of plans) {
    for (const walk of walks) {
      const mismatch = await walkOn(bin, config, walk, out);
      if (mismatch) return mismatch;
    }
  }
  return null;
}

const out = outDir("usage-accounts");
const plans = [];
for (const config of Configs) {
  const graph = await loadGraph(out, config);
  plans.push({ config, walks: walksOf(graph, config) });
}
const lab = buildLab(out, "lab");
const started = Date.now();
const mismatch = await walkAll(lab, plans, out);
if (mismatch) fail(1, `the real reader left the model:\n${mismatch}\noutput: ${out}`);
for (const { config, walks } of plans) {
  const steps = walks.reduce((sum, walk) => sum + walk.length, 0);
  console.log(`ok ${config.name}: ${walks.length} walks, ${steps} steps, every step matched the model`);
}
console.log(`walked in ${Date.now() - started} ms`);

if (options.selfCheck) {
  let missed = 0;
  for (const mutation of Mutations) {
    const caught = await walkAll(buildLab(out, `lab-${mutation.name}`, mutation), plans, out);
    if (caught) console.log(`ok: planted bug ${mutation.name} rejected: ${caught.split("\n")[0]}`);
    else {
      console.log(`FAIL: planted bug ${mutation.name} was not rejected`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted bugs were not rejected; output: ${out}`);
}
