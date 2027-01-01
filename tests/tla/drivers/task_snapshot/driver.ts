// Walks fx's task snapshot board (src/core/task_snapshot/task_snapshot.zig)
// and its publication through live steering
// (src/core/live_steering/live_steering.zig) along their model,
// tests/tla/task_snapshot/TaskSnapshot.tla.
//
// TLC writes the model's state graph. The lab keeps a numbered copy of each
// state of the boards, the published copies, and the Talker's copies it
// reaches, since each is a plain value, and the driver walks the graph
// breadth first: for each state, it loads the copy, takes each step out of
// it on the real code, and saves the copy of a state it reaches first. A
// source's change (`Change`) never reaches the board, so it is walked
// without a lab step. States that differ only in what the board does not
// hold (the sources, the reports on their way, and the last step) have the
// same steps out, so each step from such a state is checked once. After
// every step the outcome, each board's facts, floor, omitted count, and
// revision, and each published and Talker copy must match the model's next
// state.
//
// The lab builds copies of both files with the model's bounds: MaxFacts
// facts on a board, small text caps, and one input in live steering, so a
// copy of the lab's state stays small.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/task_snapshot/driver.ts
//   bun tests/tla/drivers/task_snapshot/driver.ts --self-check
//
// Exit codes: 0 every step matched, 1 a mismatch (or a self-check that was
// not rejected), 2 a toolchain or build failure.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Op = Record<string, unknown>;
type FactOut = { k: string; r: string; at: number };
type ViewOut = { facts: FactOut[]; omitted: number; rev: number };
type BoardOut = ViewOut & { floor: number };
type Result = { error: string | null; boards: BoardOut[]; published: ViewOut[]; held: ViewOut[] };

// TaskSnapshot.tla's constants for the driver's graph.
const MaxFacts = 1;
const MaxAt = 3;
const Convs = ["c1", "c2"];

const selfCheck = process.argv.includes("--self-check");

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

function bounded(source: string, file: string, bounds: [string, string][]): string {
  let result = source;
  for (const [target, planted] of bounds) {
    if (!result.includes(target)) fail(2, `the bound "${target}" is gone from ${file}`);
    result = result.replace(target, planted);
  }
  return result;
}

// Both files with the model's bounds in place of their own.
function boundedSnapshot(source: string): string {
  return bounded(source, "task_snapshot.zig", [
    ["pub const max_facts: usize = 24;", `pub const max_facts: usize = ${MaxFacts};`],
    ["pub const max_text_bytes: usize = 256;", "pub const max_text_bytes: usize = 8;"],
    ["pub const max_output_bytes: usize = 512;", "pub const max_output_bytes: usize = 8;"],
    ["pub const max_request_bytes: usize = 1024;", "pub const max_request_bytes: usize = 8;"],
    ["pub const max_key_bytes: usize = 64;", "pub const max_key_bytes: usize = 8;"],
  ]);
}

function boundedSteering(source: string): string {
  return bounded(source, "live_steering.zig", [["pub const max_inputs: usize = 64;", "pub const max_inputs: usize = 1;"]]);
}

// Debug keeps every safety check and builds in seconds, which counts once
// for each planted defect.
function buildLab(snapshotSource: string, steeringSource: string, out: string, name: string): string {
  const dir = join(out, name);
  mkdirSync(dir, { recursive: true });
  const snapshotModule = join(dir, "task_snapshot.zig");
  const steeringModule = join(dir, "live_steering.zig");
  writeFileSync(snapshotModule, boundedSnapshot(snapshotSource));
  writeFileSync(steeringModule, boundedSteering(steeringSource));
  const bin = join(dir, "lab");
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "Debug", "--dep", "task_snapshot", "--dep", "live_steering",
      `-Mroot=${join(TLA_ROOT, "drivers", "task_snapshot", "lab.zig")}`,
      `-Mtask_snapshot=${snapshotModule}`, `-Mlive_steering=${steeringModule}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

// The model's state graph, kept small: each state as a dense number with
// the last step (`act`, `err`) and the index of what the lab holds in it,
// and each distinct held state once, as the lab reports it.
type Graph = {
  count: number;
  init: number;
  acts: Model[];
  errs: string[];
  held: number[];
  expected: Expected[];
  edgeFrom: number[];
  edgeTo: number[];
};
type Expected = { boards: BoardOut[]; published: ViewOut[]; held: ViewOut[] };

// Each line of a file, read in pieces so a large file never sits in memory.
async function* linesOf(path: string): AsyncGenerator<string> {
  const decoder = new TextDecoder();
  let rest = "";
  for await (const chunk of Bun.file(path).stream()) {
    const lines = (rest + decoder.decode(chunk, { stream: true })).split("\n");
    rest = lines.pop()!;
    yield* lines;
  }
  rest += decoder.decode();
  if (rest.length > 0) yield rest;
}

// A model fact map as the lab lists facts: the present ones, by key.
function factsOf(facts: Model): FactOut[] {
  return Object.entries(facts)
    .filter(([, fact]) => fact.r !== "none")
    .map(([k, fact]) => ({ k, r: fact.r as string, at: fact.at as number }))
    .sort((a, b) => a.k.localeCompare(b.k));
}

function viewOf(view: Model): ViewOut {
  return { facts: factsOf(view.facts), omitted: view.omitted, rev: view.rev };
}

function expectedOf(state: Model): Expected {
  return {
    boards: Convs.map((c) => {
      const view = viewOf(state.board[c]);
      return { facts: view.facts, floor: state.board[c].floor, omitted: view.omitted, rev: view.rev };
    }),
    published: Convs.map((c) => viewOf(state.pub[c])),
    held: Convs.map((c) => viewOf(state.held[c])),
  };
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", "    Keys <- SmallKeys", "    Owner <- OwnerOf",
    "    KindOf <- KindOfKey", `    MaxFacts = ${MaxFacts}`, `    MaxAt = ${MaxAt}`, "    Faults = TRUE",
    `    Bug = "none"`, ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "TaskSnapshot", "Driver.cfg", ["TaskSnapshot.tla"], join(TLA_ROOT, "task_snapshot"),
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on TaskSnapshot.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const graph: Graph = { count: 0, init: -1, acts: [], errs: [], held: [], expected: [], edgeFrom: [], edgeTo: [] };
  const ids = new Map<string, number>();
  const heldIndex = new Map<string, number>();
  const idOf = (name: string) => {
    let id = ids.get(name);
    if (id === undefined) {
      id = graph.count;
      graph.count += 1;
      ids.set(name, id);
    }
    return id;
  };
  const unescape = (label: string) => label.replace(/\\(.)/g, (_, char) => (char === "n" ? "\n" : char));
  for await (const line of linesOf(join(dir, "graph.dot"))) {
    const edge = /^(-?\d+) -> (-?\d+) /.exec(line);
    if (edge) {
      graph.edgeFrom.push(idOf(edge[1]!));
      graph.edgeTo.push(idOf(edge[2]!));
      continue;
    }
    const node = /^(-?\d+) \[label="((?:[^"\\]|\\.)*)"(.*)$/.exec(line);
    if (!node) continue;
    const id = idOf(node[1]!);
    // Each label is parsed once and dropped; collect often so the parse
    // stays within a few hundred megabytes.
    if (id % 20000 === 0) Bun.gc(true);
    const state: Model = {};
    for (const entry of unescape(node[2]!).split(/\n(?=\/\\ )/)) {
      const match = /^\/\\ (\w+) = ([\s\S]*)$/.exec(entry.trim());
      if (!match) continue;
      // The sources and the reports on their way never reach the lab.
      if (["truth", "sent", "clock", "newest", "best"].includes(match[1]!)) continue;
      state[match[1]!] = parseValue(match[2]!.trim());
    }
    const key = JSON.stringify({ board: state.board, pub: state.pub, held: state.held });
    let index = heldIndex.get(key);
    if (index === undefined) {
      index = graph.expected.length;
      heldIndex.set(key, index);
      graph.expected.push(expectedOf(state));
    }
    graph.held[id] = index;
    graph.acts[id] = state.act;
    graph.errs[id] = state.err;
    if (/style\s*=\s*filled/.test(node[3]!)) graph.init = id;
  }
  if (graph.init < 0) fail(2, "the graph has no initial state");
  Bun.gc(true);
  console.log(`graph: ${graph.count} states, ${graph.edgeFrom.length} steps, ${run.durationMs} ms`);
  return graph;
}

const conversation = (c: string) => Convs.indexOf(c) + 1;

// The lab operation each model step becomes, from the step's `act`.
function opFor(act: Model): Op {
  switch (act.name) {
    case "Deliver":
    case "Misroute":
      return { op: "record", c: conversation(act.c), k: act.k, r: act.r, at: act.at };
    case "EndTurn":
      return { op: "end_turn", c: conversation(act.c), at: act.at };
    case "Publish":
      return { op: "publish", c: conversation(act.c) };
    case "Consult":
      return { op: "consult", c: conversation(act.c) };
    case "PublishHeld":
      return { op: "publish_held", c: conversation(act.c) };
    default:
      throw new Error(`no mapping for model action ${act.name}`);
  }
}

type Check = { from: number; to: number };

// Every step out of every state the lab can tell apart, as lab operations:
// load the source's copy, take the step, and save the target's copy when
// the walk reaches it first. A source's change is walked without a step.
// Every step names itself in `act`, since TLC labels a step inside an
// existential with the enclosing action. Each state keeps the state the
// walk reached it from, for the path a mismatch prints.
function plan(graph: Graph): { opsPath: string; checks: Check[]; copies: number; labels: Set<string>; reachedFrom: Int32Array } {
  const starts = new Int32Array(graph.count + 1);
  for (const from of graph.edgeFrom) starts[from + 1]! += 1;
  for (let index = 0; index < graph.count; index += 1) starts[index + 1]! += starts[index]!;
  const targets = new Int32Array(graph.edgeFrom.length);
  const filled = starts.slice(0, graph.count);
  graph.edgeFrom.forEach((from, index) => {
    targets[filled[from]!] = graph.edgeTo[index]!;
    filled[from]! += 1;
  });
  const ops: string[] = [JSON.stringify({ op: "save", slot: 0 })];
  const checks: Check[] = [];
  const labels = new Set<string>();
  const slots = new Map<number, number>([[graph.held[graph.init]!, 0]]);
  const reachedFrom = new Int32Array(graph.count).fill(-2);
  reachedFrom[graph.init] = -1;
  const queue = [graph.init];
  const checked = new Set<string>();
  for (let index = 0; index < queue.length; index += 1) {
    const from = queue[index]!;
    const fromHeld = graph.held[from]!;
    for (let edge = starts[from]!; edge < starts[from + 1]!; edge += 1) {
      const to = targets[edge]!;
      if (reachedFrom[to] === -2) {
        reachedFrom[to] = from;
        queue.push(to);
      }
      const act = graph.acts[to]!;
      labels.add(act.name);
      if (act.name === "Change") continue;
      const op = JSON.stringify(opFor(act));
      const toHeld = graph.held[to]!;
      const stepKey = `${fromHeld}|${op}|${toHeld}|${graph.errs[to]}`;
      if (checked.has(stepKey)) continue;
      checked.add(stepKey);
      ops.push(JSON.stringify({ op: "load", slot: slots.get(fromHeld)! }));
      checks.push({ from, to });
      ops.push(`${op.slice(0, -1)},"check":true}`);
      if (!slots.has(toHeld)) {
        slots.set(toHeld, slots.size);
        ops.push(JSON.stringify({ op: "save", slot: slots.get(toHeld)! }));
      }
    }
  }
  const opsPath = join(out, "ops.jsonl");
  writeFileSync(opsPath, `${ops.join("\n")}\n`);
  console.log(`walk: ${queue.length} states, ${slots.size} the lab can tell apart, ${checks.length} steps`);
  return { opsPath, checks, copies: slots.size, labels, reachedFrom };
}

function pathTo(reachedFrom: Int32Array, graph: Graph, state: number): string[] {
  const steps: string[] = [];
  for (let at = state; reachedFrom[at]! >= 0; at = reachedFrom[at]!) steps.unshift(graph.acts[at]!.name);
  return steps;
}

type Mismatch = { check: Check; field: string; model: unknown; real: unknown };

// Runs the lab and compares each checked step's result with the model's next
// state as it streams the results: the refinement mapping. `tamper` reads a
// confirmed fact as running, to prove the checks can fail. It stops after
// `limit` mismatches. A lab that crashed, as a planted defect can make it,
// counts as one mismatch.
async function runAndCompare(bin: string, opsPath: string, copies: number, checks: Check[], graph: Graph,
  name: string, tamper: boolean, limit: number): Promise<Mismatch[]> {
  const resultsPath = join(out, `${name}.results.jsonl`);
  const run = Bun.spawnSync([bin, String(copies), opsPath, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) {
    return [{ check: checks[0]!, field: "exit", model: 0, real: new TextDecoder().decode(run.stderr).slice(0, 400) }];
  }
  const mismatches: Mismatch[] = [];
  let checkIndex = 0;
  for (const line of readFileSync(resultsPath, "utf8").split("\n")) {
    if (!line.includes('"boards":[{')) continue;
    const check = checks[checkIndex]!;
    checkIndex += 1;
    const real = JSON.parse(line) as Result;
    const expected = graph.expected[graph.held[check.to]!]!;
    const err = graph.errs[check.to]!;
    const expect = (field: string, model: unknown, value: unknown) => {
      if (JSON.stringify(model) !== JSON.stringify(value)) mismatches.push({ check, field, model, real: value });
    };
    expect("error", err === "none" ? null : err, real.error);
    Convs.forEach((c, index) => {
      const board = expected.boards[index]!;
      const facts = tamper ? board.facts.map((fact) => (fact.r === "confirmed" ? { ...fact, r: "running" } : fact)) : board.facts;
      const sorted = (view: ViewOut) => [...view.facts].sort((a, b) => a.k.localeCompare(b.k));
      const realBoard = real.boards[index]!;
      expect(`${c} board`, { ...board, facts }, { ...realBoard, facts: sorted(realBoard) });
      expect(`${c} published`, expected.published[index], { ...real.published[index]!, facts: sorted(real.published[index]!) });
      expect(`${c} held`, expected.held[index], { ...real.held[index]!, facts: sorted(real.held[index]!) });
    });
    if (mismatches.length >= limit) break;
  }
  if (mismatches.length === 0 && checkIndex !== checks.length) {
    fail(2, `${name} answered ${checkIndex} of ${checks.length} checked steps`);
  }
  return mismatches;
}

function report(name: string, graph: Graph, reachedFrom: Int32Array, steps: number, mismatches: Mismatch[]): boolean {
  console.log(`${name}: ${steps} steps, ${mismatches.length} mismatches`);
  for (const m of mismatches) {
    console.log(`  ${graph.acts[m.check.to]!.name}: ${m.field}: model ${JSON.stringify(m.model)}, real ${JSON.stringify(m.real)}`);
    console.log(`    path: ${pathTo(reachedFrom, graph, m.check.to).join(" > ")}`);
  }
  return mismatches.length === 0;
}

const out = outDir("task-snapshot-driver");
const started = performance.now();
const snapshotSource = readFileSync(join(REPO_ROOT, "src", "core", "task_snapshot", "task_snapshot.zig"), "utf8");
const steeringSource = readFileSync(join(REPO_ROOT, "src", "core", "live_steering", "live_steering.zig"), "utf8");
const graph = await loadGraph(out);
const { opsPath, checks, copies, labels, reachedFrom } = plan(graph);
const bin = buildLab(snapshotSource, steeringSource, out, "task_snapshot_lab");
let ok = report("module", graph, reachedFrom, checks.length,
  await runAndCompare(bin, opsPath, copies, checks, graph, "task_snapshot_lab", false, 3));

const actions = ["Change", "Deliver", "Misroute", "EndTurn", "Publish", "Consult", "PublishHeld"];
const untaken = actions.filter((label) => !labels.has(label));
if (untaken.length > 0) {
  console.log(`actions the walk never took: ${untaken.join(", ")}`);
  ok = false;
}
if (selfCheck) {
  // Planted defects, each a line of task_snapshot.zig or live_steering.zig
  // changed.
  const mutants: { name: string; file: "snapshot" | "steering"; target: string; planted: string }[] = [
    {
      name: "marks an open tool call confirmed at a turn's end",
      file: "snapshot",
      target: "            fact.result = .unknown;",
      planted: "            fact.result = .confirmed;",
    },
    {
      name: "takes another conversation's report",
      file: "snapshot",
      target: "        if (report.conversation != self.view.conversation) return .foreign;\n        if (!reportKeepsRules",
      planted: "        if (!reportKeepsRules",
    },
    {
      name: "lets an older report replace a newer fact",
      file: "snapshot",
      target: "            if (!final and report.at <= held.at) return .stale;\n",
      planted: "",
    },
    {
      name: "refuses an older final result after a turn's end",
      file: "snapshot",
      target: "            if (!final and report.at <= held.at) return .stale;",
      planted: "            if (report.at <= held.at) return .stale;",
    },
    {
      name: "lets a late report revive a dropped fact",
      file: "snapshot",
      target: "        if (!final and report.at <= self.floor) {",
      planted: "        if (false) {",
    },
    {
      name: "drops a fact without counting it",
      file: "snapshot",
      target: "        self.view.fact_count -= 1;\n        self.view.omitted += 1;",
      planted: "        self.view.fact_count -= 1;",
    },
    {
      name: "publishes a copy no newer than the last",
      file: "steering",
      target: "        if (facts.revision <= self.revision) return .stale;",
      planted: "        if (facts.revision < self.revision) return .stale;",
    },
  ];
  let mutantsCaught = true;
  for (const [index, mutant] of mutants.entries()) {
    const source = mutant.file === "snapshot" ? snapshotSource : steeringSource;
    if (!source.includes(mutant.target)) fail(2, `self-check: the target line for "${mutant.name}" is gone`);
    const planted = source.replace(mutant.target, mutant.planted);
    const name = `task_snapshot_lab_mutant_${index}`;
    const mutantBin = mutant.file === "snapshot"
      ? buildLab(planted, steeringSource, out, name)
      : buildLab(snapshotSource, planted, out, name);
    const caught = (await runAndCompare(mutantBin, opsPath, copies, checks, graph, name, false, 1)).length > 0;
    console.log(`self-check: code that ${mutant.name} ${caught ? "rejected" : "NOT rejected"}`);
    mutantsCaught &&= caught;
  }
  const tamperCaught = (await runAndCompare(bin, opsPath, copies, checks, graph, "task_snapshot_lab", true, 1)).length > 0;
  console.log(`self-check: tampered expectation ${tamperCaught ? "rejected" : "NOT rejected"}`);
  ok = ok && mutantsCaught && tamperCaught;
}

console.log(`${ok ? "ok" : "FAIL"} in ${Math.round(performance.now() - started)} ms; output in ${out}`);
process.exit(ok ? 0 : 1);
