// Walks the real AI Gateway stream decoder, its stop path, and the session's
// usage record along tests/tla/gateway_charge/GatewayCharge.tla.
//
// TLC writes the model's state graph for two requests. Every edge whose two
// states look different to the code, or whose step differs, is walked once:
// the driver replays a shortest path to the edge's first state and then
// takes the edge on lab.zig, which runs `consumeGatewaySseStream` from
// src/gateway/client.zig on the stream the receipt describes, records the
// request as the orchestrator does, and keeps a stopped request's receipt
// with the transport's own `keepStoppedReceipt`. Seeded random walks follow.
// After every step each request's decoded price, whether its reply arrived
// whole, its entries in the session's record, and the price the record holds
// for it must equal the model's. A malformed receipt takes one of the lab's
// malformed `gatewayCost` values, a different one on each walk.
//
// The lab is built by build.zig's `gateway-charge-lab` step from a staged
// copy of src/. --self-check builds it again from copies with one planted
// bug each, and requires the walk to reject every one.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/gateway_charge/walk.ts
//   bun tests/tla/drivers/gateway_charge/walk.ts --self-check
//   bun tests/tla/drivers/gateway_charge/walk.ts --walks 500 --steps 30 --seed 7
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
type View = { decoded: Array<[string, number]>; reply: boolean[]; entries: number[]; price: Array<[string, number]> };
type Step = { op: string; expect: View; at: string };

const Requests = ["r1", "r2"];

// Planted bugs for --self-check: each replaces one piece of a staged file.
const Mutations: Array<{ name: string; file: string; from: string; to: string }> = [
  // Today's code: a Gateway reply carries no price.
  { name: "no-price", file: "gateway/client.zig", from: "    completion.price = gateway_charge.price(finish_debit, completion.generation_id != null, generation_metadata_invalid);\n", to: "    _ = &finish_debit;\n" },
  { name: "base-cost", file: "gateway/gateway_charge.zig", from: `metadata.object.get("gateway") orelse return .absent;\n    if (gateway != .object) return .malformed;\n    const value = gateway.object.get("gatewayCost")`, to: `metadata.object.get("gateway") orelse return .absent;\n    if (gateway != .object) return .malformed;\n    const value = gateway.object.get("cost")` },
  { name: "malformed-zero", file: "gateway/gateway_charge.zig", from: `.{ .confirmed = amount } else |_| .malformed,`, to: `.{ .confirmed = amount } else |_| .{ .confirmed = .{} },` },
  { name: "drop-id", file: "gateway/gateway_charge.zig", from: `.absent, .malformed => if (has_generation_id) .pending else .unavailable,`, to: `.absent, .malformed => if (has_generation_id and false) .pending else .unavailable,` },
  { name: "trust-conflict", file: "gateway/gateway_charge.zig", from: `    if (metadata_conflicts) return .unavailable;\n`, to: `    _ = metadata_conflicts;\n` },
  { name: "last-finish", file: "gateway/client.zig", from: `            traceSseTermination(resolved_model_trace, "valid_finish", finish_reason_holder);\n            break;`, to: `            traceSseTermination(resolved_model_trace, "valid_finish", finish_reason_holder);\n            continue;` },
  { name: "drop-on-stop", file: "gateway/client.zig", from: "    out.* = .init(completion.usage, completion.price, completion.generation_id);\n", to: "    _ = out;\n" },
  { name: "no-dedupe", file: "core/session_usage/session_usage.zig", from: "if (request_id) |id| if (self.findOpen(source.provider, id)) |open| {", to: "if (request_id) |id| if (if (id.len == 0) self.findOpen(source.provider, id) else null) |open| {" },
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
  cpSync(join(TLA_ROOT, "drivers", "gateway_charge", "lab.zig"), join(src, "gateway_charge_lab_root.zig"));
  if (mutation) {
    const path = join(src, mutation.file);
    const source = readFileSync(path, "utf8");
    if (!source.includes(mutation.from)) fail(2, `planted bug ${name} no longer matches ${mutation.file}`);
    writeFileSync(path, source.replace(mutation.from, mutation.to));
  }
  const prefix = join(out, `${name}-bin`);
  const build = Bun.spawnSync(
    ["zig", "build", "gateway-charge-lab", "-Doptimize=Debug", "-Dupdate-channel=dev", `-Dgateway-charge-lab-root=${join(src, "gateway_charge_lab_root.zig")}`,
      "--prefix", prefix],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return join(prefix, "bin", "gateway_charge_lab");
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    Requests = {"r1", "r2"}`,
    `    Debits = {"absent", "malformed", "zero", "amount"}`, "    Conflicts = {FALSE, TRUE}", `    Design = "a"`, `    Bug = "none"`,
    "CHECK_DEADLOCK FALSE", "INVARIANTS", "    TypeOK", "    SoundPrice", "    MalformedNeverPriced", "    ConfirmedUsed",
    "    PendingKeepsId", "    CountedOnce", "    SessionSum", "    StopKeepsConfirmed", "    ReplyKept", ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "GatewayCharge", "Driver.cfg", ["GatewayCharge.tla"], join(TLA_ROOT, "gateway_charge"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on GatewayCharge.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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

function viewOf(model: Model): View {
  const price = (value: { kind: string; amount: number }): [string, number] => [value.kind, value.amount];
  return {
    decoded: Requests.map((r) => price(model.decoded[r])),
    reply: Requests.map((r) => model.reply[r] as boolean),
    entries: Requests.map((r) => model.entries[r] as number),
    price: Requests.map((r) => price(model.price[r])),
  };
}

/// The lab operation for the model's step from `from` to `to`.
function opFor(label: string, from: Model, to: Model, variant: number): string {
  const changed = (field: string) => Requests.findIndex((r) => JSON.stringify(from[field][r]) !== JSON.stringify(to[field][r]));
  const index = label === "SecondFinish" ? changed("finishes") : label === "Replay" ? changed("replays") : changed("phase");
  if (index < 0) throw new Error(`a ${label} step that changed nothing`);
  switch (label) {
    case "Send": {
      const rc = to.receipt[Requests[index]!];
      return `send ${index} ${rc.id} ${rc.conflict ? 1 : 0} ${rc.debit} ${rc.byok ? 1 : 0} ${variant}`;
    }
    case "Finish": return `finish ${index}`;
    case "SecondFinish": return `second ${index}`;
    case "RecordReply": return `record ${index}`;
    case "Stop": return `stop ${index}`;
    case "Replay": return `replay ${index}`;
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
  const stepOf = (from: string, to: string, label: string, variant: number): Step => {
    const target = graph.states.get(to)!;
    return { op: opFor(label, graph.states.get(from)!, target, variant), expect: viewOf(target), at: to };
  };
  const start = (): Step => ({ op: "reset", expect: viewOf(graph.states.get(graph.init)!), at: graph.init });
  const walks: Step[][] = [];
  const seen = new Set<string>();
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const variant = walks.length;
      const step = stepOf(from, edge.to, edge.label, variant);
      const key = `${JSON.stringify(graph.states.get(from)!.receipt)} ${JSON.stringify(viewOf(graph.states.get(from)!))} ${step.op.startsWith("send") ? step.op.replace(/ \d+$/, "") : step.op} ${JSON.stringify(step.expect)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      walks.push([start(), ...paths.get(from)!.map((hop) => stepOf(hop.from, hop.to, hop.label, variant)), step]);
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
      steps.push(stepOf(at, edge.to, edge.label, walk + step));
      at = edge.to;
    }
    walks.push(steps);
  }
  return walks;
}

/// Runs every walk on the lab at `bin`; the first mismatch, or null.
async function walkOn(bin: string, walks: Step[][]): Promise<string | null> {
  const steps = walks.flat();
  const proc = Bun.spawn([bin], { stdin: new TextEncoder().encode(steps.map((step) => step.op).join("\n") + "\n"), stdout: "pipe", stderr: "pipe", env: { FX_SOUND: "0" } });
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

const out = outDir("gateway-charge");
const graph = await loadGraph(out);
const walks = walksOf(graph);
const steps = walks.reduce((sum, walk) => sum + walk.length, 0);
const lab = buildLab(out, "lab");
const mismatch = await walkOn(lab, walks);
if (mismatch) fail(1, `the real code left the model:\n${mismatch}\noutput: ${out}`);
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
