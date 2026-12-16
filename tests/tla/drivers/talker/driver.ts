// Walks fx's Fast Talker attempts (src/core/talker/talker.zig) and the live
// steering decisions they feed (src/core/live_steering/live_steering.zig)
// along their model, tests/tla/talker/TalkerAttempts.tla.
//
// TLC writes the model's state graph for each driver config. The attempts
// run as real std.Io tasks, so their state cannot be saved and loaded: for
// each step out of each state, the lab starts fresh, replays the shortest
// path to that state, takes the step on the real code, and prints its
// state. Every variable must match the model's next state: each input's
// live steering stage, its attempt, its route, its cancel, what its
// transport returned, its reports, events, replies, questions, notices,
// posts, and counted usage, and the request it sent.
//
// The lab (lab.zig) runs a staged copy of src/ with live steering's bound
// on Talker requests set to the model's MaxTalker, built by
// `zig build talker-lab`.
//
// --self-check plants defects in staged copies of the real code, one at a
// time, and requires the walk of the small graph to catch each.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/talker/driver.ts
//   bun tests/tla/drivers/talker/driver.ts --self-check
//
// Exit codes: 0 every step matched (and every planted defect was caught), 1
// a mismatch or a defect the walk missed, 2 a toolchain or build failure.
import { copyFileSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; init: string; n: number };
type Patch = { file: string; target: string; planted: string };

const MaxTalker = 2;
const configs = [
  { name: "facts", n: 2, maxRev: 1 },
  { name: "three", n: 3, maxRev: 0 },
];

const selfCheck = process.argv.includes("--self-check");
const talkerDir = join("core", "talker");

// Each planted defect, as a patch to the staged real code, with the model
// rule it breaks (TalkerAttempts.tla).
const defects: { name: string; rule: string; patches: Patch[] }[] = [
  {
    name: "cancel-ignored", rule: "CancelledSilent",
    patches: [
      { file: join(talkerDir, "talker.zig"), target: "report.outcome = if (cancel_flag.load(.seq_cst))\n                .cancelled\n            else if", planted: "report.outcome = if (false)\n                .cancelled\n            else if" },
      { file: join(talkerDir, "talker.zig"), target: "if (slot.cancel_flag.load(.seq_cst) and report.outcome != .cancelled)", planted: "if (false and report.outcome != .cancelled)" },
    ],
  },
  {
    name: "malformed-dropped", rule: "ReportDecides",
    patches: [{ file: join(talkerDir, "talker.zig"), target: "else\n                .{ .failed = .malformed };", planted: "else\n                .cancelled;" }],
  },
  {
    name: "newest-facts", rule: "ReportDecides",
    patches: [{ file: join(talkerDir, "talker.zig"), target: ".reply = reply_id,\n                .revision = self.revision,", planted: ".reply = reply_id,\n                .revision = self.revision + 1," }],
  },
  {
    name: "token-pass-model", rule: "RequestKept",
    patches: [{ file: join(talkerDir, "talker.zig"), target: ".model = ready.model,", planted: ".model = \"openai/gpt-5.6-luna\"," }],
  },
  {
    name: "extra-tool", rule: "RequestKept",
    patches: [{ file: join(talkerDir, "talker.zig"), target: "{tools.ask_user_question.model_schema};", planted: "{ tools.ask_user_question.model_schema, tools.toolbox.model_schema };" }],
  },
  {
    name: "drops-strict", rule: "RequestKept",
    patches: [{ file: join(talkerDir, "talker.zig"), target: "const routing = model_capabilities.GatewayRouting.on(connection.provider_id, connection.provider_order, connection.provider_strict);", planted: "const routing: model_capabilities.GatewayRouting = .{};" }],
  },
  {
    name: "malformed-no-usage", rule: "UsageOnce",
    patches: [{ file: join(talkerDir, "talker.zig"), target: "report.usage = completed.completion.usage;", planted: "report.usage = .{};" }],
  },
];

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// A staged src/ with the model's bound, the lab at its root, and `patches`.
function buildLab(out: string, name: string, patches: Patch[]): string {
  const stage = join(out, `${name}-stage`);
  const src = join(stage, "src");
  rmSync(stage, { recursive: true, force: true });
  mkdirSync(stage, { recursive: true });
  cpSync(join(REPO_ROOT, "src"), src, { recursive: true });
  copyFileSync(join(TLA_ROOT, "drivers", "talker", "lab.zig"), join(src, "talker_lab_root.zig"));
  const bound: Patch = {
    file: join("core", "live_steering", "live_steering.zig"),
    target: "pub const max_talker_requests: usize = 4;",
    planted: `pub const max_talker_requests: usize = ${MaxTalker};`,
  };
  for (const patch of [bound, ...patches]) {
    const path = join(src, patch.file);
    const text = readFileSync(path, "utf8");
    if (!text.includes(patch.target)) fail(2, `${name}: "${patch.target}" is gone from ${patch.file}`);
    writeFileSync(path, text.replaceAll(patch.target, patch.planted));
  }
  const prefix = join(out, `${name}-out`);
  const build = Bun.spawnSync(
    ["zig", "build", "talker-lab", `-Dtalker-lab-root=${join(src, "talker_lab_root.zig")}`, "--prefix", prefix],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr).slice(0, 4000)}`);
  return join(prefix, "bin", "talker_lab");
}

async function loadGraph(out: string, config: typeof configs[number]): Promise<Graph> {
  const dir = join(out, `graph-${config.name}`);
  mkdirSync(dir, { recursive: true });
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    N = ${config.n}`, `    MaxTalker = ${MaxTalker}`,
    `    MaxRev = ${config.maxRev}`, "    Faults = TRUE", "    TokenPass = TRUE", `    Bug = "none"`, ""].join("\n");
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "TalkerAttempts", "Driver.cfg", ["TalkerAttempts.tla"], join(TLA_ROOT, "talker"),
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on TalkerAttempts.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  console.log(`graph ${config.name}: ${states.size} states, ${edges} steps, ${run.durationMs} ms`);
  return { states, next, init, n: config.n };
}

// The lab command for one model step.
function commandOf(from: Model, to: Model, label: string, n: number): string {
  const inputs = Array.from({ length: n }, (_, k) => k);
  const one = (pick: (k: number) => boolean) => {
    const found = inputs.filter(pick);
    if (found.length !== 1) fail(2, `${label}: cannot tell which input stepped`);
    return found[0]! + 1;
  };
  switch (label) {
    case "Admit": {
      const i = one((k) => from.stage[k] === "unchecked" && to.stage[k] !== "unchecked");
      return `admit ${i} ${to.fellBack[i - 1] ? "fallback" : "ok"}`;
    }
    case "Settle": {
      const i = one((k) => from.attempt[k] === "running" && to.reports[k] > from.reports[k]);
      return `settle ${i} ${to.settled[i - 1]}`;
    }
    case "Withdraw":
      return `withdraw ${one((k) => !from.cancelled[k] && to.cancelled[k] && from.stage[k] === "consulting")}`;
    case "Observe":
      return "observe";
    case "CancelTurn":
      return "cancelturn";
    default:
      return fail(2, `the design has no step ${label}`);
  }
}

// The model state in the lab's terms.
function expected(state: Model, n: number): unknown {
  const sentOf = (sent: Model) =>
    sent.model === "none" ? null : { model: sent.model, strict: sent.strict, rev: sent.rev, tools: [...sent.tools].sort() };
  return {
    rev: state.rev,
    inputs: Array.from({ length: n }, (_, k) => ({
      stage: state.stage[k], attempt: state.attempt[k], fellBack: state.fellBack[k], cancelled: state.cancelled[k],
      settled: state.settled[k], reports: state.reports[k], events: state.events[k], shows: state.shows[k],
      asks: state.asks[k], notices: state.notices[k], posts: state.posts[k], usage: state.usage[k],
      sent: sentOf(state.sent[k]),
    })),
  };
}

function normalized(dumped: any): unknown {
  for (const input of dumped.inputs) if (input.sent) input.sent.tools.sort();
  return dumped;
}

type Check = { label: string; path: string[]; command: string; want: unknown };

// Every step out of every state, each after the shortest path to its state.
function checksOf(graph: Graph): Check[] {
  const paths = new Map<string, string[]>([[graph.init, []]]);
  const queue = [graph.init];
  const checks: Check[] = [];
  while (queue.length > 0) {
    const id = queue.shift()!;
    const from = graph.states.get(id)!;
    for (const edge of graph.next.get(id) ?? []) {
      const to = graph.states.get(edge.to)!;
      const command = commandOf(from, to, edge.label, graph.n);
      checks.push({ label: edge.label, path: paths.get(id)!, command, want: expected(to, graph.n) });
      if (!paths.has(edge.to)) {
        paths.set(edge.to, [...paths.get(id)!, command]);
        queue.push(edge.to);
      }
    }
  }
  return checks;
}

// Runs every check on the lab; returns the first mismatch, or null.
function walk(lab: string, graph: Graph, checks: Check[]): string | null {
  const script: string[] = [`reset ${graph.n}`, "dump"];
  for (const check of checks) script.push(`reset ${graph.n}`, ...check.path, check.command, "dump");
  const run = Bun.spawnSync([lab], { stdin: new TextEncoder().encode(script.join("\n") + "\n"), stdout: "pipe", stderr: "pipe" });
  const stderr = new TextDecoder().decode(run.stderr);
  if (run.exitCode !== 0) return `the lab failed (exit ${run.exitCode}):\n${stderr.slice(0, 4000)}`;
  const printed = new TextDecoder().decode(run.stdout);
  const lines = printed.trim().split("\n");
  if (lines.length !== checks.length + 1) {
    const saved = join(out, "walk");
    writeFileSync(`${saved}.script`, script.join("\n") + "\n");
    writeFileSync(`${saved}.out`, printed);
    return `the lab printed ${lines.length} states for ${checks.length + 1} dumps; see ${saved}.script and ${saved}.out`;
  }
  const initial = JSON.stringify(normalized(JSON.parse(lines[0]!)));
  const want = JSON.stringify(expected(graph.states.get(graph.init)!, graph.n));
  if (initial !== want) return `the initial state differs:\n  model ${want}\n  code  ${initial}`;
  for (let k = 0; k < checks.length; k++) {
    const check = checks[k]!;
    const got = JSON.stringify(normalized(JSON.parse(lines[k + 1]!)));
    const wanted = JSON.stringify(check.want);
    if (got !== wanted) {
      return `${check.label} (${check.command}) after [${check.path.join("; ")}]:\n  model ${wanted}\n  code  ${got}`;
    }
  }
  return null;
}

const out = outDir("talker");
const graphs = await Promise.all(configs.map((config) => loadGraph(out, config)));
const checks = graphs.map(checksOf);
const lab = buildLab(out, "lab", []);
for (const [index, graph] of graphs.entries()) {
  const started = performance.now();
  const mismatch = walk(lab, graph, checks[index]!);
  if (mismatch) fail(1, `graph ${configs[index]!.name}: mismatch at ${mismatch}`);
  console.log(`graph ${configs[index]!.name}: ${checks[index]!.length} steps matched on the real code in ${Math.round(performance.now() - started)} ms`);
}

if (selfCheck) {
  let missed = 0;
  for (const defect of defects) {
    const planted = buildLab(out, defect.name, defect.patches);
    const mismatch = walk(planted, graphs[0]!, checks[0]!);
    if (mismatch) {
      console.log(`ok    ${defect.name} (${defect.rule}): caught at ${mismatch.split("\n")[0]}`);
    } else {
      console.log(`FAIL  ${defect.name} (${defect.rule}): every step matched`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted defect(s) were not caught`);
}
