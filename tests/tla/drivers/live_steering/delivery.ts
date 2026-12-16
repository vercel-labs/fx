// Walks the worker's side of a live steering correction along its model,
// tests/tla/live_steering/WorkerDelivery.tla: the real worker
// (src/core/agent/worker_runtime.zig and correction_delivery.zig), the real
// framing of what a turn takes (orchestrator.zig append_steering_guidance,
// execution_memory.zig appendCorrection), and the real live steering
// decisions (src/core/live_steering/live_steering.zig) that read the
// worker's reports.
//
// TLC writes the model's state graph for a small config. The worker's state
// holds allocations, so it cannot be saved and loaded: for each step out of
// each state, the lab starts fresh, replays the shortest path to that state,
// takes the step on the real code, and prints its state. Every variable the
// code holds must match the model's next state: what waits in the worker,
// what the model sees in order, which corrections each request carries, the
// latest request, the reports that wait for the host, what live steering
// knows of each correction and which request it heard took it, whether it
// refused a report, which corrections a response confirmed, and how many
// cancels or tool yields a correction caused.
//
// The lab (delivery_lab.zig) runs a staged copy of src/, built by
// `zig build worker-delivery-lab`.
//
// --self-check plants defects in staged copies of the real code, one at a
// time, and requires the walk to catch each.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/live_steering/delivery.ts
//   bun tests/tla/drivers/live_steering/delivery.ts --self-check
//
// Exit codes: 0 every step matched (and every planted defect was caught), 1
// a mismatch or a defect the walk missed, 2 a toolchain or build failure.
import { copyFileSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string };
type Patch = { file: string; target: string; planted: string };

// WorkerDelivery.tla's constants for the driver's graph.
const N = 2;
const MaxRequests = 3;
const MaxTools = 1;
const MaxTurns = 2;

const selfCheck = process.argv.includes("--self-check");
const agentDir = join("core", "agent");

// Each planted defect, as a patch to the staged real code, with the model
// rule it breaks.
const defects: { name: string; rule: string; patches: Patch[] }[] = [
  {
    name: "retake-new-only", rule: "HostAccepts",
    patches: [{ file: join(agentDir, "correction_delivery.zig"), target: "                .in_flight, .unconfirmed => .unconfirmed,\n                .confirmed => continue,", planted: "                .in_flight, .unconfirmed => continue,\n                .confirmed => continue," }],
  },
  {
    name: "confirm-inflight", rule: "Settled",
    patches: [{ file: join(agentDir, "correction_delivery.zig"), target: "                .in_flight, .unconfirmed => {\n                    entry.where = .confirmed;\n                    entry.report_confirmed = true;\n                },", planted: "                .in_flight, .unconfirmed => {\n                    entry.where = .confirmed;\n                    entry.report_confirmed = entry.where == .in_flight;\n                }," }],
  },
  {
    name: "withdraw-drops", rule: "DeliveryTracked",
    patches: [{ file: join(agentDir, "correction_delivery.zig"), target: "            if (entry.where == .in_flight) entry.where = .unsent;", planted: "            if (entry.where == .in_flight) entry.where = .confirmed;" }],
  },
  {
    name: "reports-kept", rule: "HostReads",
    patches: [{ file: join(agentDir, "correction_delivery.zig"), target: "            self.entries[kept].report_taken = false;\n", planted: "" }],
  },
  {
    name: "steers-like-v1", rule: "NeverInterrupts",
    patches: [{ file: join(agentDir, "worker_runtime.zig"), target: "        try self.enqueuePromptLocked(alloc, queued);\n        debug_trace.eventf(\"worker\", \"correction_posted\"", planted: "        try self.enqueuePromptLocked(alloc, queued);\n        if (joins) self.requestToolYieldForLocked(queued);\n        if (joins and !self.hasSteeringWaitBoundaryLocked()) self.interruptForSteeringLocked(null);\n        debug_trace.eventf(\"worker\", \"correction_posted\"" }],
  },
  {
    name: "boundary-untracked", rule: "DeliveryTracked",
    patches: [{ file: join(agentDir, "worker_runtime.zig"), target: "            self.noteCorrectionTakenLocked(prompt);\n            freeQueuedPrompt(alloc, prompt);", planted: "            freeQueuedPrompt(alloc, prompt);" }],
  },
  {
    name: "turn-start-untracked", rule: "DeliveryTracked",
    patches: [{ file: join(agentDir, "worker_runtime.zig"), target: "        self.noteCorrectionTakenLocked(job);\n", planted: "" }],
  },
  {
    name: "no-note", rule: "Noted",
    patches: [{ file: join(agentDir, "runtime", "execution_memory.zig"), target: "    if (note) |content| try messages.append(", planted: "    if (false) if (note) |content| try messages.append(" }],
  },
];

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// A staged src/ with the lab at its root, and `patches`.
function buildLab(out: string, name: string, patches: Patch[]): string {
  const stage = join(out, `${name}-stage`);
  const src = join(stage, "src");
  rmSync(stage, { recursive: true, force: true });
  mkdirSync(stage, { recursive: true });
  cpSync(join(REPO_ROOT, "src"), src, { recursive: true });
  copyFileSync(join(TLA_ROOT, "drivers", "live_steering", "delivery_lab.zig"), join(src, "worker_delivery_lab_root.zig"));
  for (const patch of patches) {
    const path = join(src, patch.file);
    const text = readFileSync(path, "utf8");
    if (!text.includes(patch.target)) fail(2, `${name}: "${patch.target}" is gone from ${patch.file}`);
    writeFileSync(path, text.replaceAll(patch.target, patch.planted));
  }
  const prefix = join(out, `${name}-out`);
  const build = Bun.spawnSync(
    ["zig", "build", "worker-delivery-lab", `-Dworker-delivery-lab-root=${join(src, "worker_delivery_lab_root.zig")}`, "--prefix", prefix],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr).slice(0, 4000)}`);
  return join(prefix, "bin", "worker_delivery_lab");
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  mkdirSync(dir, { recursive: true });
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    N = ${N}`, `    MaxRequests = ${MaxRequests}`,
    `    MaxTools = ${MaxTools}`, `    MaxTurns = ${MaxTurns}`, `    Design = "a"`, "    Faults = TRUE", `    Bug = "none"`, ""].join("\n");
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "WorkerDelivery", "Driver.cfg", ["WorkerDelivery.tla"], join(TLA_ROOT, "live_steering"),
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on WorkerDelivery.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  let edges = 0;
  for (const list of next.values()) edges += list.length;
  console.log(`graph: ${states.size} states, ${edges} steps, ${run.durationMs} ms`);
  return { states, next, init };
}

// The lab command for each model action, which takes no argument.
const commands: Record<string, string> = {
  Post: "post", Mail: "mail", HostReads: "read", StartTurn: "start", Take: "take", Deliver: "deliver",
  Withdraw: "withdraw", Fail: "fail", Confirm: "confirm", ToolCall: "call", ToolEnds: "result", Reply: "reply",
  Finish: "finish",
};

const sorted = (set: number[]) => [...set].sort((a, b) => a - b);

// The model state in the lab's terms.
function expected(state: Model): unknown {
  const pending = [];
  for (let i = 1; i <= N; i++) {
    const kinds = state.pending[i - 1] as string[];
    if (kinds.length > 0) pending.push({ i, r: state.pendReq[i - 1], taken: kinds.includes("taken"), confirmed: kinds.includes("confirmed") });
  }
  return {
    nextPost: state.nextPost, mailed: state.mailed, turn: state.turn, phase: state.phase,
    queue: state.queue, context: state.context,
    unsent: sorted(state.unsent), inflight: sorted(state.inflight), unconfirmed: sorted(state.unconfirmed),
    req: state.req, pending,
    stage: (state.stage as string[]).map((s, k) => ({ s, r: s === "taken" ? state.hostReq[k] : 0 })),
    answered: sorted(state.answered), hostErr: state.hostErr, interrupts: state.interrupts, tools: state.tools,
    turns: state.turns,
  };
}

type Check = { label: string; path: string[]; command: string; want: unknown };

// Every step out of every state, each after the shortest path to its state.
function checksOf(graph: Graph): Check[] {
  const paths = new Map<string, string[]>([[graph.init, []]]);
  const queue = [graph.init];
  const checks: Check[] = [];
  while (queue.length > 0) {
    const id = queue.shift()!;
    for (const edge of graph.next.get(id) ?? []) {
      const command = commands[edge.label] ?? fail(2, `the design has no step ${edge.label}`);
      checks.push({ label: edge.label, path: paths.get(id)!, command, want: expected(graph.states.get(edge.to)!) });
      if (!paths.has(edge.to)) {
        paths.set(edge.to, [...paths.get(id)!, command]);
        queue.push(edge.to);
      }
    }
  }
  return checks;
}

// Runs every check on the lab; returns the first mismatch, or null.
function walk(lab: string, graph: Graph, checks: Check[], out: string): string | null {
  const script: string[] = [`reset ${N}`, "dump"];
  for (const check of checks) script.push(`reset ${N}`, ...check.path, check.command, "dump");
  const run = Bun.spawnSync([lab], { stdin: new TextEncoder().encode(script.join("\n") + "\n"), stdout: "pipe", stderr: "pipe" });
  const printed = new TextDecoder().decode(run.stdout);
  const lines = printed.trim().split("\n");
  if (run.exitCode !== 0 || lines.length !== checks.length + 1) {
    const saved = join(out, "walk");
    writeFileSync(`${saved}.script`, script.join("\n") + "\n");
    writeFileSync(`${saved}.out`, printed);
    const stderr = new TextDecoder().decode(run.stderr);
    const at = lines.length - 1 < checks.length && lines.length > 0 ? checks[lines.length - 1] : undefined;
    const where = at ? ` at ${at.label} after [${at.path.join("; ")}]` : "";
    return `the lab exited ${run.exitCode} after ${lines.length} of ${checks.length + 1} dumps${where}:\n${stderr.slice(0, 2000)}see ${saved}.script`;
  }
  const initial = JSON.stringify(JSON.parse(lines[0]!));
  const want = JSON.stringify(expected(graph.states.get(graph.init)!));
  if (initial !== want) return `the initial state differs:\n  model ${want}\n  code  ${initial}`;
  for (let k = 0; k < checks.length; k++) {
    const check = checks[k]!;
    const got = JSON.stringify(JSON.parse(lines[k + 1]!));
    const wanted = JSON.stringify(check.want);
    if (got !== wanted) return `${check.label} after [${check.path.join("; ")}]:\n  model ${wanted}\n  code  ${got}`;
  }
  return null;
}

const out = outDir("live-steering-delivery");
const started = performance.now();
const graph = await loadGraph(out);
const checks = checksOf(graph);
const lab = buildLab(out, "lab", []);
const walkStarted = performance.now();
const mismatch = walk(lab, graph, checks, out);
if (mismatch) fail(1, `mismatch: ${mismatch}`);
const seen = new Map<string, number>();
for (const check of checks) seen.set(check.label, (seen.get(check.label) ?? 0) + 1);
console.log(`${checks.length} steps matched on the real code in ${Math.round(performance.now() - walkStarted)} ms`);
console.log(`steps per action: ${[...seen.entries()].sort((a, b) => b[1] - a[1]).map(([l, c]) => `${l} ${c}`).join(", ")}`);
const untaken = Object.keys(commands).filter((label) => !seen.has(label));
if (untaken.length > 0) fail(1, `actions the walk never took: ${untaken.join(", ")}`);

if (selfCheck) {
  let missed = 0;
  for (const defect of defects) {
    const planted = buildLab(out, defect.name, defect.patches);
    const caught = walk(planted, graph, checks, out);
    if (caught) {
      console.log(`ok    ${defect.name} (${defect.rule}): caught at ${caught.split("\n")[0]}`);
    } else {
      console.log(`FAIL  ${defect.name} (${defect.rule}): every step matched`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted defect(s) were not caught`);
}
console.log(`ok in ${Math.round(performance.now() - started)} ms; output in ${out}`);
