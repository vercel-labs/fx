// Walks fx's live steering module (src/core/live_steering/live_steering.zig)
// along its model, tests/tla/live_steering/LiveSteering.tla.
//
// TLC writes the model's state graph without the worker, whose steps never
// reach the module. The module's state is a plain value, so the lab keeps a
// numbered copy of each state it reaches, and the driver walks the graph
// breadth first: for each state, it loads the copy, takes each step out of
// it on the real module, and saves the copy of a state it reaches first.
// States that differ only in the last step's decision (`act`, `out`, `err`)
// have the same steps out, so each step from such a state is checked once.
// After every step the module's error, its effects in order, and each
// input's stage must match the model's next state.
//
// The lab runs a copy of the module with the model's bounds in place of its
// own: MaxLive inputs held at once and MaxTalker Talker requests.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/live_steering/driver.ts
//   bun tests/tla/drivers/live_steering/driver.ts --self-check
//
// Exit codes: 0 every step matched, 1 a mismatch (or a self-check that was
// not rejected), 2 a toolchain or build failure.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Op = Record<string, unknown>;
type Result = { error: string | null; effects: { e: string; i: number }[]; phases: string[] };
type Check = { from: string; to: string; label: string; at: number; path: string[] };

// LiveSteering.tla's constants for the driver's graph.
const N = 3;
const MaxLive = 2;
const MaxTalker = 1;
const MaxRestarts = 1;
// The model's forgotten stages, which the lab reads as no slot.
const Absent = new Set(["none", "gone"]);

const selfCheck = process.argv.includes("--self-check");

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// The module with the model's bounds in place of its own.
function boundedSource(source: string): string {
  const bounds: [string, string][] = [
    ["pub const max_inputs: usize = 64;", `pub const max_inputs: usize = ${MaxLive};`],
    ["pub const max_talker_requests: usize = 4;", `pub const max_talker_requests: usize = ${MaxTalker};`],
  ];
  let bounded = source;
  for (const [target, planted] of bounds) {
    if (!bounded.includes(target)) fail(2, `the bound "${target}" is gone from live_steering.zig`);
    bounded = bounded.replace(target, planted);
  }
  return bounded;
}

// Debug keeps every safety check and builds in seconds rather than the half
// minute ReleaseSafe takes, which counts once for each planted defect.
function buildLab(source: string, out: string, name: string): string {
  const dir = join(out, name);
  mkdirSync(dir, { recursive: true });
  const module = join(dir, "live_steering.zig");
  writeFileSync(module, boundedSource(source));
  const bin = join(dir, "lab");
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "Debug", "--dep", "live_steering",
      `-Mroot=${join(TLA_ROOT, "drivers", "live_steering", "lab.zig")}`, `-Mlive_steering=${module}`,
      "--name", name, `-femit-bin=${bin}`],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

async function loadGraph(out: string): Promise<{ states: Map<string, Model>; next: Map<string, Edge[]>; init: string }> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    N = ${N}`, `    MaxLive = ${MaxLive}`,
    `    MaxTalker = ${MaxTalker}`, `    MaxRestarts = ${MaxRestarts}`, "    Faults = TRUE", `    Bug = "none"`,
    "    WorkerStarts <- NoStep", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "LiveSteering", "Driver.cfg", ["LiveSteering.tla"], join(TLA_ROOT, "live_steering"),
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on LiveSteering.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  console.log(`graph: ${states.size} states, ${run.durationMs} ms`);
  return { states, next, init };
}

// What the module holds in a model state: all but the last step's decision.
function heldKey(state: Model): string {
  const { act: _act, out: _out, err: _err, worker: _worker, ...held } = state;
  return JSON.stringify(held);
}

// The lab operation each model step becomes.
const labOps: Record<string, Op> = {
  Accept: { op: "accept" },
  AcceptFull: { op: "accept" },
  Admit: { op: "admit" },
  Refuse: { op: "refuse" },
  Withdraw: { op: "withdraw" },
  WithdrawHanded: { op: "withdraw" },
  Status: { op: "reviewed", intent: "status" },
  Redirect: { op: "reviewed", intent: "redirect" },
  Clarify: { op: "reviewed", intent: "clarify" },
  Fail: { op: "failed" },
  Answer: { op: "answer" },
  Dismiss: { op: "dismiss" },
  PostFails: { op: "post_failed" },
  Take: { op: "taken" },
  Confirm: { op: "confirmed" },
  LateReply: { op: "late_reply", intent: "redirect" },
  LateAnswer: { op: "answer" },
  Cancel: { op: "cancel" },
  Finish: { op: "finish" },
  Close: { op: "close" },
  Restart: { op: "restart" },
};

function opFor(label: string, input: number): Op {
  const op = labOps[label];
  if (!op) throw new Error(`no mapping for model action ${label}`);
  return { ...op, input };
}

// Every step out of every state the module can tell apart, as lab
// operations: load the source's copy, take the step, and save the target's
// copy when the walk reaches it first.
function plan(graph: Awaited<ReturnType<typeof loadGraph>>): { ops: Op[]; checks: Check[]; copies: number } {
  const ops: Op[] = [{ op: "save", slot: 0 }];
  const checks: Check[] = [];
  const slots = new Map<string, number>([[heldKey(graph.states.get(graph.init)!), 0]]);
  const paths = new Map<string, string[]>([[heldKey(graph.states.get(graph.init)!), []]]);
  const queue = [graph.init];
  const checked = new Set<string>();
  for (let at = 0; at < queue.length; at += 1) {
    const from = queue[at]!;
    const fromKey = heldKey(graph.states.get(from)!);
    for (const edge of graph.next.get(from) ?? []) {
      const target = graph.states.get(edge.to)!;
      const input = target.act.i as number;
      const toKey = heldKey(target);
      const stepKey = `${fromKey}|${edge.label}|${input}|${toKey}`;
      if (checked.has(stepKey)) continue;
      checked.add(stepKey);
      ops.push({ op: "load", slot: slots.get(fromKey)! });
      checks.push({ from, to: edge.to, label: edge.label, at: ops.length, path: [...paths.get(fromKey)!, edge.label] });
      ops.push(opFor(edge.label, input));
      if (!slots.has(toKey)) {
        slots.set(toKey, slots.size);
        paths.set(toKey, [...paths.get(fromKey)!, edge.label]);
        ops.push({ op: "save", slot: slots.get(toKey)! });
        queue.push(edge.to);
      }
    }
  }
  console.log(`walk: ${slots.size} states the module can tell apart, ${checks.length} steps`);
  return { ops, checks, copies: slots.size };
}

// The lab's results, or null when a planted defect made it crash, which
// counts as caught.
function runLab(bin: string, ops: Op[], copies: number, out: string, name: string, mutant = false): Result[] | null {
  const opsPath = join(out, `${name}.ops.jsonl`);
  const resultsPath = join(out, `${name}.results.jsonl`);
  writeFileSync(opsPath, `${ops.map((op) => JSON.stringify(op)).join("\n")}\n`);
  const run = Bun.spawnSync([bin, String(N), String(copies), opsPath, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0 && mutant) return null;
  if (run.exitCode !== 0) fail(2, `${name} exited ${run.exitCode}:\n${new TextDecoder().decode(run.stderr)}`);
  const results = readFileSync(resultsPath, "utf8").trim().split("\n").map((line) => JSON.parse(line) as Result);
  if (results.length !== ops.length) fail(2, `${name} answered ${results.length} of ${ops.length} operations`);
  return results;
}

type Mismatch = Check & { field: string; model: unknown; real: unknown };

// The refinement mapping: what the model's next state says the module's
// decision and stages must be. `tamper` reads a ready input as posted, to
// prove the checks can fail.
function compare(graph: Awaited<ReturnType<typeof loadGraph>>, checks: Check[], results: Result[], tamper: boolean): Mismatch[] {
  const mismatches: Mismatch[] = [];
  for (const check of checks) {
    const t = graph.states.get(check.to)!;
    const real = results[check.at]!;
    const expect = (field: string, model: unknown, value: unknown) => {
      if (JSON.stringify(model) !== JSON.stringify(value)) mismatches.push({ ...check, field, model, real: value });
    };
    expect("error", t.err === "none" ? null : t.err, real.error);
    expect("effects", (t.out as { e: string; i: number }[]).map(({ e, i }) => ({ e, i })), real.effects);
    const phases = (t.phase as string[]).map((phase) =>
      Absent.has(phase) ? "absent" : tamper && phase === "ready" ? "posted" : phase);
    expect("stages", phases, real.phases);
  }
  return mismatches;
}

function report(name: string, checks: Check[], mismatches: Mismatch[]): boolean {
  console.log(`${name}: ${checks.length} steps, ${mismatches.length} mismatches`);
  for (const m of mismatches.slice(0, 3)) {
    console.log(`  ${m.label}: ${m.field}: model ${JSON.stringify(m.model)}, module ${JSON.stringify(m.real)}`);
    console.log(`    path: ${m.path.join(" > ")}`);
  }
  return mismatches.length === 0;
}

const out = outDir("live-steering-driver");
const started = performance.now();
const modulePath = join(REPO_ROOT, "src", "core", "live_steering", "live_steering.zig");
const source = readFileSync(modulePath, "utf8");
const lab = buildLab(source, out, "live_steering_lab");
const graph = await loadGraph(out);
const { ops, checks, copies } = plan(graph);
const results = runLab(lab, ops, copies, out, "live_steering_lab")!;
let ok = report("module", checks, compare(graph, checks, results, false));
const seen = new Map<string, number>();
for (const check of checks) seen.set(check.label, (seen.get(check.label) ?? 0) + 1);
console.log(`steps per action: ${[...seen.entries()].sort((a, b) => b[1] - a[1]).map(([l, c]) => `${l} ${c}`).join(", ")}`);
// A model action the walk never takes is a model that cannot reach it.
const untaken = Object.keys(labOps).filter((label) => !seen.has(label));
if (untaken.length > 0) {
  console.log(`actions the walk never took: ${untaken.join(", ")}`);
  ok = false;
}

if (selfCheck) {
  // Planted defects in the module, each a line of live_steering.zig changed.
  const mutants = [
    {
      name: "posts an input again on a late reply",
      target: "            if (slot.phase == .consulting and slot.attempt == attempt) return slot;",
      planted: "            if (slot.phase != .free and slot.attempt == attempt) return slot;",
    },
    {
      name: "holds later posts behind an open question",
      target: "            if ((slot.phase == .unchecked or slot.phase == .consulting) and slot.order < order) return true;",
      planted: "            if ((slot.phase == .unchecked or slot.phase == .consulting or slot.phase == .asking) and slot.order < order) return true;",
    },
    {
      name: "posts a decided input before an earlier one is decided",
      target: "            if (self.undecidedBefore(slot.order)) return;\n",
      planted: "",
    },
    {
      name: "gives no receipt",
      target: "        emit(decision, .{ .receipt = input });\n",
      planted: "        _ = decision;\n",
    },
    {
      name: "saves inputs the worker already has",
      target: "        .free, .posted, .taken => null,",
      planted: "        .posted, .taken => .checked,\n        .free => null,",
    },
    {
      name: "starts a Talker request past the limit",
      target: "        if (self.countIn(.consulting) >= max_talker_requests) {",
      planted: "        if (false) {",
    },
    {
      name: "posts after a status reply",
      target: "                emit(decision, .{ .show = .{ .input = slot.input, .reply = reply.reply } });\n                slot.* = .{};",
      planted: "                emit(decision, .{ .show = .{ .input = slot.input, .reply = reply.reply } });\n                slot.phase = .ready;",
    },
    {
      name: "keeps an answer in its question's old place",
      target: "        slot.order = self.takeOrder();\n        return null;\n    }\n\n    fn onDismiss",
      planted: "        return null;\n    }\n\n    fn onDismiss",
    },
    {
      name: "lets the person withdraw an input the worker has",
      target: "        if (slot.phase == .posted or slot.phase == .taken) return .already_posted;\n",
      planted: "",
    },
    {
      name: "keeps the inputs of a cancelled turn",
      target: "            if (slot.phase != .free and slot.turn <= turn) slot.* = .{};",
      planted: "            if (slot.phase != .free and slot.turn < turn) slot.* = .{};",
    },
  ];
  let mutantsCaught = true;
  mutants.forEach((mutant, index) => {
    if (!source.includes(mutant.target)) fail(2, `self-check: the target line for "${mutant.name}" is gone from live_steering.zig`);
    const name = `live_steering_lab_mutant_${index}`;
    const bin = buildLab(source.replace(mutant.target, mutant.planted), out, name);
    const mutantResults = runLab(bin, ops, copies, out, name, true);
    const caught = mutantResults === null || compare(graph, checks, mutantResults, false).length > 0;
    console.log(`self-check: module that ${mutant.name} ${caught ? "rejected" : "NOT rejected"}`);
    mutantsCaught &&= caught;
  });
  const tamperCaught = compare(graph, checks, results, true).length > 0;
  console.log(`self-check: tampered expectation ${tamperCaught ? "rejected" : "NOT rejected"}`);
  ok = ok && mutantsCaught && tamperCaught;
}

console.log(`${ok ? "ok" : "FAIL"} in ${Math.round(performance.now() - started)} ms; output in ${out}`);
process.exit(ok ? 0 : 1);
