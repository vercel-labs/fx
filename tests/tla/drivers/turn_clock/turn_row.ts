// Walks the activity row's clocks from Enter (PromptClock, turnStartMs, and
// sync in src/core/output/turn_clock.zig) along their model,
// tests/tla/turn_clock/TurnRow.tla, design "a".
//
// TLC writes the model's state graph for a small config. The driver walks to
// every edge the code can tell apart, the same action between the same states
// without the model's ghost variables and the words only fx before showed,
// along a shortest path, and then follows seeded random paths. Each model
// step becomes events for turn_row_lab.zig, which runs the real code at the
// model's time in milliseconds. After every step the waiting prompt's marks,
// the turn's marks, and the row's seconds must match the model's next state,
// and the row must show the seconds counted from Enter while nothing waited
// on the person (ClockCountsFromEnter), or a switch's own seconds with no
// prompt (SwitchShowsWorking).
//
// The driver proves its own coverage: every edge of the graph must have a
// label it reads, the graph must hold every action of the model's Next, and
// the walks must take each action and every edge the code can tell apart.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/turn_clock/turn_row.ts
//   bun tests/tla/drivers/turn_clock/turn_row.ts --self-check
//   bun tests/tla/drivers/turn_clock/turn_row.ts --walks 2000 --steps 40 --seed 7
//
// Exit codes: 0 every walk matched, 1 a mismatch (or a self-check that was
// not rejected), 2 a toolchain or build failure.
import { cpSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string };
type Op = Record<string, unknown>;
type Result = {
  prompt_started_ms: number;
  prompt_waiting_since_ms: number;
  stream_started_ms: number;
  stream_waiting_since_ms: number;
  row_seconds: number | null;
  error: string | null;
};
type Step = { label: string; from: string; to: string; ops: Op[] };
type Walk = { steps: Step[] };

// The driver's model: TurnRow.tla constants for the graph it walks.
const MaxTime = 5;
const MS = 1000;

// Every action of TurnRow.tla's Next. The graph must hold each of them, and
// the walks must take each, so a model change or a label TLC writes another
// way fails here instead of leaving an action unwalked.
const ACTIONS = [
  "StartupRead", "StartupDone", "Enter", "GraceEnds", "NextWait", "WaitDone", "Limited", "SignInNeeded", "SignedIn",
  "HookStart", "HookDone", "RefreshRetryStart", "RefreshRetryDone", "Queue", "Take", "Begin", "Settle",
  "ApprovalOpen", "ApprovalClose", "End", "Tick", "SwitchStart", "SwitchEnd",
];

function option(name: string, fallback: number): number {
  const at = process.argv.indexOf(name);
  if (at < 0) return fallback;
  const value = Number(process.argv[at + 1]);
  if (!Number.isInteger(value) || value < 0) throw new Error(`${name} takes a whole number`);
  return value;
}

const options = {
  selfCheck: process.argv.includes("--self-check"),
  walks: option("--walks", 300),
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

// The lab builds turn_clock.zig as its module; the file's own import of
// compaction_activity.zig comes along from the same folder.
function buildLab(moduleSource: string, out: string, name: string): string {
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "ReleaseSafe", "--dep", "turn_clock",
      `-Mroot=${join(TLA_ROOT, "drivers", "turn_clock", "turn_row_lab.zig")}`, `-Mturn_clock=${moduleSource}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

// One line of TLC's dot file: an edge with its action, "unreadable" for an
// edge whose label is not a plain action name, such as `Begin(1)`, or null for
// any other line.
function readEdge(line: string): RegExpExecArray | "unreadable" | null {
  const edge = /^(-?\d+) -> (-?\d+) \[label="(\w+)"/.exec(line);
  if (edge) return edge;
  return /^-?\d+ -> -?\d+/.test(line) ? "unreadable" : null;
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    Design = "a"`, `    Mutant = "none"`, `    Class = "nonideal"`,
    `    MaxTime = ${MaxTime}`, "    Limit = 2", "    MaxTurns = 1", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "TurnRow", "Driver.cfg", ["TurnRow.tla"], join(TLA_ROOT, "turn_clock"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on TurnRow.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  let init = "";
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  let unread = 0;
  for (const line of dot.split("\n")) {
    const edge = readEdge(line);
    if (edge === "unreadable") unread += 1;
    if (edge && edge !== "unreadable") {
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
  // An edge the driver cannot read would never be walked.
  if (unread > 0) fail(2, `${unread} edges of the graph have a label the driver cannot read`);
  const labels = new Set([...next.values()].flat().map((edge) => edge.label));
  const missing = ACTIONS.filter((action) => !labels.has(action));
  const unknown = [...labels].filter((label) => !ACTIONS.includes(label));
  if (missing.length > 0 || unknown.length > 0) {
    fail(2, `the graph's actions differ from the driver's list: missing ${JSON.stringify(missing)}, unknown ${JSON.stringify(unknown)}`);
  }
  console.log(`graph: ${states.size} states, ${labels.size} of ${ACTIONS.length} actions, ${run.durationMs} ms`);
  return { states, next, init };
}

// What the code can see of a model state: the clocks, the stage, and the
// switch, but not the ghost count, the noted wait's words and clock, the
// setup limit, or the turn's settling, which only fx before showed.
const codeView = (s: Model) => JSON.stringify([s.now, s.stage, s.pend, s.stream, s.approval, s.swAt]);

const SETUP = ["pending", "auth", "hook", "refresh_retry", "queued", "taken"];

// TurnRow.tla's Row for design "a", in seconds, or null with no row.
function modelRow(s: Model): number | null {
  const at = (m: number[]) => (m[0] === 0 ? null : (m[1]! > 0 ? m[1]! : s.now) - m[0]!);
  if (s.stage === "idle") return s.swAt > 0 ? s.now - s.swAt : null;
  if (s.stage === "auth" || s.stage === "hook" || s.stage === "refresh_retry" || s.approval) return null;
  if (["pending", "queued", "taken"].includes(s.stage)) return at(s.pend);
  return at(s.stream);
}

// The operations one model step becomes, at the model's time in ms.
function opsFor(label: string, t: Model): Op[] {
  const now = t.now * MS;
  switch (label) {
    case "Enter": return [{ op: "enter", now }];
    case "SignInNeeded": return [{ op: "sign_in", now }];
    case "SignedIn": return [{ op: "signed_in", now }];
    case "HookStart": return [{ op: "hook_start", now }];
    case "HookDone": return [{ op: "hook_done", now }];
    case "RefreshRetryStart": return [{ op: "retry_start", now }];
    case "RefreshRetryDone": return [{ op: "retry_done", now }];
    case "Begin": return [{ op: "begin", now }];
    case "ApprovalOpen": return [{ op: "approval_open", now }];
    case "ApprovalClose": return [{ op: "approval_close", now }];
    case "End": return [{ op: "end", now }];
    case "SwitchStart": return [{ op: "switch_start", now }];
    case "SwitchEnd": return [{ op: "switch_end", now }];
    // Steps that change no clock: the start-up read, the setup waits fx notes,
    // their limits, the queue and the worker's take, the turn's first phase,
    // and time passing.
    case "StartupRead": case "StartupDone": case "GraceEnds": case "NextWait": case "WaitDone": case "Limited":
    case "Queue": case "Take": case "Settle": case "Tick":
      return [{ op: "read", now }];
    default: throw new Error(`no mapping for model action ${label}`);
  }
}

const initStep = (graph: Graph): Step => ({ label: "Init", from: graph.init, to: graph.init, ops: [{ op: "walk", now: MS }] });

function stepsFor(graph: Graph, hops: { from: string; to: string; label: string }[]): Step[] {
  const steps: Step[] = [initStep(graph)];
  for (const hop of hops) steps.push({ ...hop, ops: opsFor(hop.label, graph.states.get(hop.to)!) });
  return steps;
}

// Each walk picks among the next steps in proportion to
// 1 / (1 + how often their action was taken so far), so rare actions such as
// a sign-in or a hook check are exercised as often as a tick.
function randomWalks(graph: Graph, seed: number): Walk[] {
  const random = rng(seed);
  const walks: Walk[] = [];
  const taken = new Map<string, number>();
  for (let w = 0; w < options.walks; w += 1) {
    const hops: { from: string; to: string; label: string }[] = [];
    let at = graph.init;
    for (let i = 0; i < options.steps; i += 1) {
      const edges = (graph.next.get(at) ?? []).filter((edge) => edge.to !== at);
      if (edges.length === 0) break;
      const weights = edges.map((candidate) => 1 / (1 + (taken.get(candidate.label) ?? 0)));
      let pick = random() * weights.reduce((sum, weight) => sum + weight, 0);
      let edge = edges[edges.length - 1]!;
      for (let k = 0; k < edges.length; k += 1) {
        pick -= weights[k]!;
        if (pick < 0) { edge = edges[k]!; break; }
      }
      taken.set(edge.label, (taken.get(edge.label) ?? 0) + 1);
      hops.push({ from: at, to: edge.to, label: edge.label });
      at = edge.to;
    }
    walks.push({ steps: stepsFor(graph, hops) });
  }
  return walks;
}

// One walk per edge the code can tell apart: the shortest path from the
// initial state to the edge's source, then the edge.
function edgeWalks(graph: Graph): { walks: Walk[]; edges: number; distinct: number } {
  const parent = new Map<string, { from: string; label: string } | null>([[graph.init, null]]);
  const queue = [graph.init];
  for (let at = 0; at < queue.length; at += 1) {
    const id = queue[at]!;
    for (const edge of graph.next.get(id) ?? []) {
      if (edge.to === id || parent.has(edge.to)) continue;
      parent.set(edge.to, { from: id, label: edge.label });
      queue.push(edge.to);
    }
  }
  const walks: Walk[] = [];
  const seen = new Set<string>();
  let edges = 0;
  for (const id of queue) {
    for (const edge of graph.next.get(id) ?? []) {
      if (edge.to === id) continue;
      edges += 1;
      const key = `${codeView(graph.states.get(id)!)} ${edge.label} ${codeView(graph.states.get(edge.to)!)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const hops: { from: string; to: string; label: string }[] = [{ from: id, to: edge.to, label: edge.label }];
      for (let at = id; parent.get(at); at = parent.get(at)!.from) {
        const link = parent.get(at)!;
        hops.unshift({ from: link.from, to: at, label: link.label });
      }
      walks.push({ steps: stepsFor(graph, hops) });
    }
  }
  return { walks, edges, distinct: seen.size };
}

function runLab(bin: string, ops: Op[], out: string, name: string): Result[] {
  const opsPath = join(out, `${name}.ops.jsonl`);
  const resultsPath = join(out, `${name}.results.jsonl`);
  writeFileSync(opsPath, `${ops.map((op) => JSON.stringify(op)).join("\n")}\n`);
  const run = Bun.spawnSync([bin, opsPath, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) fail(2, `${name} exited ${run.exitCode}:\n${new TextDecoder().decode(run.stderr)}`);
  const results = readFileSync(resultsPath, "utf8").trim().split("\n").map((line) => JSON.parse(line) as Result);
  if (results.length !== ops.length) fail(2, `${name} answered ${results.length} of ${ops.length} operations`);
  return results;
}

const walkOps = (walks: Walk[]) => walks.flatMap((walk) => walk.steps.flatMap((step) => step.ops));

type Mismatch = { walk: number; step: number; label: string; path: string[]; field: string; model: unknown; real: unknown };

// The refinement mapping: what the model's next state says the code must
// show. `tamper` expects the row a second ahead after a tick, to prove the
// checks can fail.
function check(walks: Walk[], graph: Graph, results: Result[], tamper: boolean): { mismatches: Mismatch[]; seen: Map<string, number> } {
  const mismatches: Mismatch[] = [];
  const seen = new Map<string, number>();
  let r = 0;
  walks.forEach((walk, w) => {
    let failed = false;
    walk.steps.forEach((step, i) => {
      const own = results.slice(r, r + step.ops.length);
      r += step.ops.length;
      if (failed) return;
      seen.set(step.label, (seen.get(step.label) ?? 0) + 1);
      const t = graph.states.get(step.to)!;
      const expect = (field: string, model: unknown, real: unknown) => {
        if (failed || JSON.stringify(model) === JSON.stringify(real)) return;
        failed = true;
        mismatches.push({ walk: w, step: i, label: step.label, path: walk.steps.slice(0, i + 1).map((x) => x.label), field, model, real });
      };
      for (const result of own) if (result.error) expect("lab error", null, result.error);
      const real = own[own.length - 1]!;
      // The waiting prompt leaves at its turn's begin; the model keeps its ghost clock.
      const prompt = SETUP.includes(t.stage) ? t.pend : [0, 0];
      expect("prompt start mark", prompt[0] * MS, real.prompt_started_ms);
      expect("prompt wait mark", prompt[1] * MS, real.prompt_waiting_since_ms);
      expect("turn start mark", t.stream[0] * MS, real.stream_started_ms);
      expect("turn wait mark", t.stream[1] * MS, real.stream_waiting_since_ms);
      const row = modelRow(t);
      expect("row seconds", row === null ? null : row + (tamper && step.label === "Tick" ? 1 : 0), real.row_seconds);
      // ClockCountsFromEnter, on the code: the seconds from Enter while nothing waited on the person.
      if (t.stage !== "idle" && row !== null) expect("seconds from Enter", t.counted, real.row_seconds);
    });
  });
  return { mismatches, seen };
}

function report(name: string, walks: Walk[], outcome: ReturnType<typeof check>): boolean {
  const steps = walks.reduce((sum, walk) => sum + walk.steps.length, 0);
  console.log(`${name}: ${walks.length} walks, ${steps} steps, ${outcome.mismatches.length} mismatching walks`);
  for (const m of outcome.mismatches.slice(0, 3)) {
    console.log(`  walk ${m.walk} step ${m.step} (${m.label}): ${m.field}: model ${JSON.stringify(m.model)}, code ${JSON.stringify(m.real)}`);
    console.log(`    path: ${m.path.join(" > ")}`);
  }
  return outcome.mismatches.length === 0;
}

const out = outDir("turn-row-driver");
const started = performance.now();
const module = join(REPO_ROOT, "src", "core", "output", "turn_clock.zig");
const lab = buildLab(module, out, "turn_row_lab");
const graph = await loadGraph(out);
const edgeSet = edgeWalks(graph);
console.log(`edges: ${edgeSet.edges}, ${edgeSet.distinct} the code can tell apart`);
const walks = [...edgeSet.walks, ...randomWalks(graph, options.seed)];
const results = runLab(lab, walkOps(walks), out, "turn_row_lab");
const outcome = check(walks, graph, results, false);
let ok = report("code", walks, outcome);
const coverage = [...outcome.seen.entries()].sort((a, b) => b[1] - a[1]).map(([label, count]) => `${label} ${count}`).join(", ");
console.log(`steps per action: ${coverage}`);
// The walks must take every action, and one walk per edge the code can tell apart.
const unwalked = ACTIONS.filter((action) => !outcome.seen.has(action));
const edgeWalksTaken = edgeSet.walks.length === edgeSet.distinct;
console.log(`coverage: ${ACTIONS.length - unwalked.length} of ${ACTIONS.length} actions walked, ${edgeSet.walks.length} of ${edgeSet.distinct} edges the code can tell apart walked`);
if (unwalked.length > 0) console.log(`  not walked: ${unwalked.join(", ")}`);
ok = ok && unwalked.length === 0 && edgeWalksTaken;

if (options.selfCheck) {
  // Planted defects in the code, each a line of turn_clock.zig changed.
  const source = readFileSync(module, "utf8");
  const mutants = [
    {
      name: "starts the turn's clock at its begin",
      target: "if (clock.turn_id != turn_id or clock.marks.started_ms <= 0) return now_ms;",
      planted: "if (clock.turn_id != turn_id or clock.marks.started_ms <= 0 or true) return now_ms;",
    },
    {
      name: "counts the person's sign-in",
      target: "return .{ .turn_id = self.turn_id, .marks = sync(self.marks, true, signing_in, now_ms) };",
      planted: "return .{ .turn_id = self.turn_id, .marks = sync(self.marks, true, signing_in and false, now_ms) };",
    },
    {
      name: "starts the prompt's clock a second before Enter",
      target: "return .{ .turn_id = turn_id, .marks = .{ .started_ms = now_ms } };",
      planted: "return .{ .turn_id = turn_id, .marks = .{ .started_ms = now_ms - std.time.ms_per_s } };",
    },
  ];
  let mutantsCaught = true;
  const allOps = walkOps(walks);
  mutants.forEach((mutant, index) => {
    if (!source.includes(mutant.target)) fail(2, `self-check: the target line for "${mutant.name}" is gone from turn_clock.zig`);
    const dir = join(out, `mutant-${index}`);
    mkdirSync(dir, { recursive: true });
    cpSync(join(REPO_ROOT, "src", "core", "output", "compaction_activity.zig"), join(dir, "compaction_activity.zig"));
    cpSync(join(REPO_ROOT, "src", "core", "output", "compaction_progress.zig"), join(dir, "compaction_progress.zig"));
    writeFileSync(join(dir, "turn_clock.zig"), source.replace(mutant.target, mutant.planted));
    const name = `turn_row_lab_mutant_${index}`;
    const bin = buildLab(join(dir, "turn_clock.zig"), out, name);
    const caught = check(walks, graph, runLab(bin, allOps, out, name), false).mismatches.length > 0;
    console.log(`self-check: code that ${mutant.name} ${caught ? "rejected" : "NOT rejected"}`);
    mutantsCaught &&= caught;
  });
  const tamperCaught = check(walks, graph, results, true).mismatches.length > 0;
  console.log(`self-check: tampered expectation ${tamperCaught ? "rejected" : "NOT rejected"}`);
  // The coverage checks themselves: walks that never take one action, and an
  // edge label TLC writes with arguments, must each be refused.
  const skipping = walks.filter((walk) => !walk.steps.some((step) => step.label === "HookDone"));
  const skippingSeen = new Set(skipping.flatMap((walk) => walk.steps.map((step) => step.label)));
  const skipCaught = ACTIONS.some((action) => !skippingSeen.has(action));
  console.log(`self-check: walks that skip an action ${skipCaught ? "rejected" : "NOT rejected"}`);
  const argumentCaught = readEdge('1 -> 2 [label="Begin(1)",color="black"];') === "unreadable";
  console.log(`self-check: an edge label with arguments ${argumentCaught ? "rejected" : "NOT rejected"}`);
  ok = ok && mutantsCaught && tamperCaught && skipCaught && argumentCaught;
}

console.log(`${ok ? "ok" : "FAIL"} in ${Math.round(performance.now() - started)} ms; output in ${out}`);
process.exit(ok ? 0 : 1);
