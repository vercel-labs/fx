// Walks the real `/usage` reader's Token Pass part (src/usage/usage.zig,
// through src/usage/accounts.zig) along its model,
// tests/tla/usage/TokenPassUsage.tla, design a.
//
// TLC writes the state graph of a small config: one process, two API keys,
// requests that fail, sign-ins that change or end. Every edge whose step or
// whose two states look different to the code is walked once: the driver
// replays a shortest path to the edge's first state from its initial state
// and then takes the edge. Seeded random walks follow. Each walk starts one
// lab.zig process on a fresh home folder. After every step the lab reports
// what the reader shows: the Token Pass answer the block draws from (whose,
// from when, and its window and credit), the report's failure, and the fetch
// in flight with the state of its two parts. Each must equal the model's.
//
// --self-check builds the lab from copies of src/usage/ with one planted bug
// each, and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/usage/tokenpass/walk.ts
//   bun tests/tla/drivers/usage/tokenpass/walk.ts --self-check
//   bun tests/tla/drivers/usage/tokenpass/walk.ts --walks 100 --steps 30 --seed 7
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
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; inits: string[] };
type Step = { line: string; expect: string; at: string };

const N = 2;
const MAXT = 2;
const UsageDir = join(REPO_ROOT, "src", "usage");
const LabSource = join(TLA_ROOT, "drivers", "usage", "tokenpass", "lab.zig");
const StepTimeoutMs = 15_000;
const CreditsLine = "    if (fetchTokenPass(run)) |answer| run.dashboard.publishTokenPass(job, answer) else |_| try run.keepGoingUnlessCancelled();\n";

// Planted bugs for --self-check: each replaces pieces of the real code, as
// the mutants of check.sh do in the model.
const Mutations: Array<{ name: string; edits: Array<{ file: string; from: string; to: string }> }> = [
  {
    // /usage without the Token Pass part (check.sh's `current`).
    name: "current",
    edits: [{ file: "usage.zig", from: CreditsLine, to: "" }],
  },
  {
    // The credits asked only after the report, so a refusal skips them.
    name: "report-first",
    edits: [
      { file: "usage.zig", from: CreditsLine, to: "" },
      {
        file: "usage.zig",
        from: "        } else |_| try run.keepGoingUnlessCancelled();\n    }\n    return fetched;\n}\n",
        to: "        } else |_| try run.keepGoingUnlessCancelled();\n    }\n" + CreditsLine + "    return fetched;\n}\n",
      },
    ],
  },
  {
    // A Plus answer, with no window, drawn with a 5-hour line.
    name: "null-window",
    edits: [{ file: "token_pass.zig", from: "        return self.window != null and !self.usedUp();", to: "        return !self.usedUp();" }],
  },
  {
    // A failed Token Pass request drops the answer shown.
    name: "fail-clears",
    edits: [{
      file: "usage.zig",
      from: CreditsLine,
      to: "    if (fetchTokenPass(run)) |answer| run.dashboard.publishTokenPass(job, answer) else |_| {\n" +
        "        run.dashboard.mutex.lockUncancelable(run.dashboard.io());\n        run.dashboard.dropTokenPassLocked();\n" +
        "        run.dashboard.mutex.unlock(run.dashboard.io());\n        try run.keepGoingUnlessCancelled();\n    }\n",
    }],
  },
  {
    // A failed Token Pass request marks the report failed.
    name: "fail-hides-report",
    edits: [{
      file: "usage.zig",
      from: CreditsLine,
      to: "    if (fetchTokenPass(run)) |answer| run.dashboard.publishTokenPass(job, answer) else |_| {\n" +
        "        run.dashboard.mutex.lockUncancelable(run.dashboard.io());\n        run.dashboard.failure = .network;\n" +
        "        run.dashboard.mutex.unlock(run.dashboard.io());\n        try run.keepGoingUnlessCancelled();\n    }\n",
    }],
  },
  {
    // An answer kept for whatever sign-in is in use when it arrives.
    name: "install-any",
    edits: [{
      file: "usage.zig",
      from: "        const current = if (self.session) |s| std.mem.eql(u8, &s.identity, &job.identity) else false;\n        const newer = if (self.token_pass)",
      to: "        const current = self.session != null;\n        const newer = if (self.token_pass)",
    }],
  },
  {
    // The last sign-in's answer kept after a switch.
    name: "keep-on-switch",
    edits: [{
      file: "usage.zig",
      from: "        if (self.partial) |*p| p.owned.deinit();\n        self.partial = null;\n        self.dropTokenPassLocked();\n        if (self.entry) |*e| e.deinit();\n        self.entry = null;\n        self.reloadEntryLocked();",
      to: "        if (self.partial) |*p| p.owned.deinit();\n        self.partial = null;\n        if (self.entry) |*e| e.deinit();\n        self.entry = null;\n        self.reloadEntryLocked();",
    }],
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

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    N = ${N}`, "    None = None", "    FLOOR = 1", "    TIMER = 2",
    `    MAXT = ${MAXT}`, "    Hostile = TRUE", `    Variant = "design-a"`,
    "CHECK_DEADLOCK FALSE", "INVARIANTS", "    TypeOK", "    OneFetchPerPart", "    StampOwnIdentity", "    ReportSurvivesCreditsFailure", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "TokenPassUsage", "Driver.cfg", ["TokenPassUsage.tla"], join(TLA_ROOT, "usage"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on TokenPassUsage.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  rmSync(join(dir, "graph.dot"));
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  const inits: string[] = [];
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for (const line of dot.split("\n")) {
    // TLC names an edge by its action, with the action's arguments.
    const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)/.exec(line);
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
    if (/style\s*=\s*filled/.test(rest!)) inits.push(id!);
  }
  if (inits.length === 0) fail(2, "the graph has no initial state");
  const edgeCount = [...next.values()].reduce((sum, edges) => sum + edges.length, 0);
  console.log(`graph: ${states.size} states, ${inits.length} initial, ${edgeCount} edges, ${run.durationMs} ms`);
  return { states, next, inits };
}

// ---------------------------------------------------------------------------
// What the model says the reader shows.

const bit = (value: boolean) => (value ? "1" : "0");

function truthOf(model: Model, n: number): { pass: boolean; window: boolean; left: boolean } {
  // TLC prints a function of 1..N as a tuple.
  const truth = model.truth as any;
  return Array.isArray(truth) ? truth[n - 1] : truth[String(n)];
}

function observed(model: Model): string {
  const s = model.shownTP;
  const tp = s === "None"
    ? null
    : s.ans.pass
    ? { owner: s.owner, at: s.at, pass: true, window: s.ans.window, left: s.ans.left, fiveHour: s.ans.window && s.ans.left }
    : { at: s.at, pass: false };
  const rep = model.shownRep === "refused" ? "not_available" : model.shownRep === "failed" ? "network" : "clear";
  const fetch = (model.fetch as any[]).map((f) => ({ n: f.n, at: f.at, cancelled: f.cancelled, rep: f.rep, cred: f.cred }));
  return JSON.stringify({ open: model.open, signed: model.signed, tp, rep, fetch });
}

/// What a lab printed, in the same shape and key order.
function normalize(line: string): string {
  const real = JSON.parse(line);
  const tp = real.tp === null
    ? null
    : real.tp.pass
    ? { owner: real.tp.owner, at: real.tp.at, pass: true, window: real.tp.window, left: real.tp.left, fiveHour: real.tp.fiveHour }
    : { at: real.tp.at, pass: false };
  const fetch = (real.fetch as any[]).map((f) => ({ n: f.n, at: f.at, cancelled: f.cancelled, rep: f.rep, cred: f.cred }));
  return JSON.stringify({ open: real.open, signed: real.signed, tp, rep: real.rep, fetch });
}

/// The lab step for the model's step from `from` to `to`.
function opFor(label: string, from: Model, to: Model): string {
  switch (label.replace(/Step$/, "")) {
    case "Tick": return `now ${to.now}`;
    case "Open": return `open ${to.signed}`;
    case "CloseReader": return "close";
    case "Manual": return "manual";
    case "Poll": return "poll";
    case "Change": {
      for (let n = 1; n <= N; n += 1) {
        const a = truthOf(from, n);
        const b = truthOf(to, n);
        if (JSON.stringify(a) !== JSON.stringify(b)) return `truth ${n} ${bit(b.pass)} ${bit(b.window)} ${bit(b.left)}`;
      }
      throw new Error("a Change step that changed no answer");
    }
    case "CreditsOk": return "credits ok";
    case "CreditsFail": return "credits fail";
    case "Report": {
      // The outcome shows for the sign-in in use; for another sign-in's or a
      // cancelled fetch, every outcome that reaches `to` looks the same.
      const f = (from.fetch as any[])[0];
      if (f && !f.cancelled && f.n === from.signed) {
        return `report ${to.shownRep === "ok" ? "ok" : to.shownRep === "refused" ? "refused" : "failed"}`;
      }
      return "report ok";
    }
    default: throw new Error(`no mapping for model action ${label}`);
  }
}

/// The steps that make a lab's AI Gateway answer as an initial state says.
function setup(init: Model): Step[] {
  const steps: Step[] = [];
  for (let n = 1; n <= N; n += 1) {
    const t = truthOf(init, n);
    steps.push({ line: `truth ${n} ${bit(t.pass)} ${bit(t.window)} ${bit(t.left)}`, expect: observed(init), at: "init" });
  }
  return steps;
}

function pathsFromInits(graph: Graph): Map<string, { init: string; hops: Array<{ from: string; to: string; label: string }> }> {
  const paths = new Map<string, { init: string; hops: Array<{ from: string; to: string; label: string }> }>();
  const queue: string[] = [];
  for (const init of graph.inits) {
    paths.set(init, { init, hops: [] });
    queue.push(init);
  }
  for (let head = 0; head < queue.length; head += 1) {
    const at = queue[head]!;
    for (const edge of graph.next.get(at) ?? []) {
      if (paths.has(edge.to)) continue;
      const path = paths.get(at)!;
      paths.set(edge.to, { init: path.init, hops: [...path.hops, { from: at, to: edge.to, label: edge.label }] });
      queue.push(edge.to);
    }
  }
  return paths;
}

/// The walks: each distinct edge once along a shortest path, then seeded
/// random walks.
function walksOf(graph: Graph): Step[][] {
  const paths = pathsFromInits(graph);
  const stepOf = (from: string, to: string, label: string): Step => {
    const target = graph.states.get(to)!;
    return { line: opFor(label, graph.states.get(from)!, target), expect: observed(target), at: to };
  };
  const walks: Step[][] = [];
  const seen = new Set<string>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const step = stepOf(from, edge.to, edge.label);
      const key = `${observed(graph.states.get(from)!)} ${step.line} ${step.expect}`;
      if (seen.has(key)) continue;
      seen.add(key);
      // A new answer shows only through a later fetch, which other walks
      // take after it.
      if (edge.label === "Change") continue;
      const path = paths.get(from)!;
      walks.push([...setup(graph.states.get(path.init)!), ...path.hops.map((hop) => stepOf(hop.from, hop.to, hop.label)), step]);
    }
  }
  const random = rng(options.seed);
  for (let walk = 0; walk < options.walks; walk += 1) {
    let at = graph.inits[Math.floor(random() * graph.inits.length)]!;
    const steps: Step[] = setup(graph.states.get(at)!);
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

/// Builds lab.zig in a scratch src/ beside a copy of src/usage/ with the
/// planted edits applied and a link to the real src/core/.
function buildLab(out: string, name: string, edits: Array<{ file: string; from: string; to: string }> = []): string {
  const root = join(out, `${name}-src`);
  cpSync(UsageDir, join(root, "usage"), { recursive: true });
  symlinkSync(join(REPO_ROOT, "src", "core"), join(root, "core"));
  copyFileSync(LabSource, join(root, "tokenpass_lab.zig"));
  for (const edit of edits) {
    const path = join(root, "usage", edit.file);
    const source = readFileSync(path, "utf8");
    if (!source.includes(edit.from)) fail(2, `planted bug ${name} no longer matches ${edit.file}`);
    writeFileSync(path, source.replace(edit.from, edit.to));
  }
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "-lc", `-Mroot=${join(root, "tokenpass_lab.zig")}`, "--name", name, `-femit-bin=${bin}`],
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

/// Runs one walk on a fresh lab; the first mismatch, or null.
async function walkOn(bin: string, steps: Step[], out: string): Promise<string | null> {
  const home = mkdtempSync(join(out, "home-"));
  mkdirSync(join(home, ".fx"), { mode: 0o700 });
  const lab = new Lab(bin, home);
  try {
    for (const [index, step] of steps.entries()) {
      const real = normalize(await lab.step(step.line));
      if (real !== step.expect) {
        return `step ${index} (${step.line}) to model state ${step.at}:\n  model ${step.expect}\n  real  ${real}\n` +
          `  walk: ${steps.slice(0, index + 1).map((s) => s.line).join(" | ")}`;
      }
    }
  } catch (err) {
    return (err as Error).message;
  } finally {
    const exit = await lab.finish();
    rmSync(home, { recursive: true, force: true });
    if (exit) return exit;
  }
  return null;
}

async function walkAll(bin: string, walks: Step[][], out: string): Promise<string | null> {
  for (const walk of walks) {
    const mismatch = await walkOn(bin, walk, out);
    if (mismatch) return mismatch;
  }
  return null;
}

const out = outDir("usage-tokenpass");
const graph = await loadGraph(out);
const walks = walksOf(graph);
console.log(`${walks.length} walks planned`);
const lab = buildLab(out, "lab");
const started = Date.now();
const mismatch = await walkAll(lab, walks, out);
if (mismatch) fail(1, `the real reader left the model:\n${mismatch}\noutput: ${out}`);
const steps = walks.reduce((sum, walk) => sum + walk.length, 0);
console.log(`ok: ${walks.length} walks, ${steps} steps, every step matched the model`);
console.log(`walked in ${Date.now() - started} ms`);

if (options.selfCheck) {
  let missed = 0;
  for (const mutation of Mutations) {
    const caught = await walkAll(buildLab(out, `lab-${mutation.name}`, mutation.edits), walks, out);
    if (caught) console.log(`ok: planted bug ${mutation.name} rejected: ${caught.split("\n")[0]}`);
    else {
      console.log(`FAIL: planted bug ${mutation.name} was not rejected`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted bugs were not rejected; output: ${out}`);
}
