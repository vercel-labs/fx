// Walks fx's Fast Talker route (src/core/talker/route.zig) and attempts
// (src/core/talker/talker.zig) on the Codex and Grok serializers along their
// model, tests/tla/talker/TalkerConnection.tla.
//
// TLC writes the model's state graph for each driver config. The attempts
// run as real std.Io tasks, so their state cannot be saved and loaded: for
// each step out of each state, the lab starts fresh, replays the shortest
// path to that state from its initial state, takes the step on the real
// code, and prints its state. Every variable must match the model's next
// state: the active provider, each provider's sign-in and catalog, the
// fast_talker entries, the main request, and for each input its attempt,
// cancel, the connection it started on, the request it sent (read back from
// the provider's own body: where it went, whose token, the model, the
// effort, and whether it continues an earlier response), what its transport
// returned, its outcome, and its events.
//
// The lab (connection_lab.zig) runs a staged copy of src/, built by
// `zig build talker-lab`.
//
// --self-check plants defects in staged copies of the real code, one at a
// time, and requires the walk of the first graph to catch each.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/talker/connection.ts
//   bun tests/tla/drivers/talker/connection.ts --self-check
//
// Exit codes: 0 every step matched (and every planted defect was caught), 1
// a mismatch or a defect the walk missed, 2 a toolchain or build failure.
import { copyFileSync, cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; inits: string[]; n: number };
type Patch = { file: string; target: string; planted: string };

// Each config's entry set is defined in TalkerConnection.tla.
const configs = [
  { name: "model", n: 1, maxAccount: 2, entries: "DriverModelEntries", switches: true },
  { name: "effort", n: 1, maxAccount: 2, entries: "DriverEffortEntries", switches: true },
  { name: "gone", n: 1, maxAccount: 2, entries: "DriverGoneEntries", switches: true },
  { name: "two", n: 2, maxAccount: 2, entries: "UnsetEntries", switches: false },
];

const selfCheck = process.argv.includes("--self-check");
const talkerDir = join("core", "talker");
const fastTalker = join("core", "config", "fast_talker.zig");

// Each planted defect, as a patch to the staged real code, with the model
// rule it breaks (TalkerConnection.tla) and the graph that shows it.
const defects: { name: string; rule: string; graph: string; patches: Patch[] }[] = [
  {
    name: "foreign-entry", rule: "ModelRule", graph: "model",
    patches: [{ file: join(talkerDir, "route.zig"), target: "const entry = settings.entryFor(connection.provider_id);", planted: "const entry = settings.entryFor(if (connection.provider_id == .codex) .grok else .codex);" }],
  },
  {
    name: "unlisted-sends", rule: "UnlistedSendsNothing", graph: "gone",
    patches: [{ file: join(talkerDir, "route.zig"), target: ".id => |id| if (catalog.lacks(id)) return .fallback,", planted: ".id => |id| if (catalog.lacks(id) and false) return .fallback," }],
  },
  {
    name: "unlisted-effort", rule: "EffortListed", graph: "model",
    patches: [{ file: fastTalker, target: "if (model_capabilities.listsEffort(listed, named)) return .{ .effort = named };", planted: "if (model_capabilities.listsEffort(listed, named) or true) return .{ .effort = named };" }],
  },
  {
    name: "inherits-main-effort", rule: "DefaultEffortRule", graph: "model",
    patches: [{ file: fastTalker, target: ".lowest => return .{ .effort = lowestEffort(levels) },", planted: ".lowest => return .{ .effort = types.ReasoningEffort.literal(\"high\") }," }],
  },
  {
    name: "held-account", rule: "AccountAtStart", graph: "two",
    patches: [
      { file: join(talkerDir, "talker.zig"), target: ".credential = connection.credential,", planted: ".credential = heldCredential(connection.credential)," },
      {
        file: join(talkerDir, "talker.zig"), target: "fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}",
        planted: [
          "fn ignoreEvent(_: *anyopaque, _: stream_provider.Event) void {}",
          "var held_secret: [64]u8 = undefined;",
          "var held_len: usize = 0;",
          "fn heldCredential(credential: types.CredentialLease) types.CredentialLease {",
          "    var kept = credential;",
          "    if (held_len == 0) {",
          "        held_len = credential.direct.secret_bytes.len;",
          "        @memcpy(held_secret[0..held_len], credential.direct.secret_bytes);",
          "    }",
          "    kept.direct.secret_bytes = held_secret[0..held_len];",
          "    return kept;",
          "}",
        ].join("\n"),
      },
    ],
  },
  {
    name: "chained", rule: "Fresh", graph: "model",
    patches: [
      { file: join(talkerDir, "talker.zig"), target: "const messages = [_]types.ChatMessage{.{ .role = .user, .content = message }};", planted: "const messages = [_]types.ChatMessage{ .{ .role = .user, .content = message }, .{ .role = .assistant, .content = \"Earlier reply.\" }, .{ .role = .user, .content = message } };" },
      // The shared fake names a request by its first message.
      { file: join(talkerDir, "fixtures.zig"), target: "if (request.messages.len != 1) return null;", planted: "if (request.messages.len == 0) return null;" },
    ],
  },
  {
    name: "timeout-unavailable", rule: "TimeoutReported", graph: "model",
    patches: [{ file: join(talkerDir, "talker.zig"), target: ".{ .failed = if (err == error.Timeout or err == error.TimedOut) .timeout else .unavailable }", planted: ".{ .failed = .unavailable }" }],
  },
  {
    name: "cancel-reports", rule: "CancelledSilent", graph: "model",
    patches: [
      { file: join(talkerDir, "talker.zig"), target: "report.outcome = if (cancel_flag.load(.seq_cst))\n                .cancelled\n            else if", planted: "report.outcome = if (false)\n                .cancelled\n            else if" },
      { file: join(talkerDir, "talker.zig"), target: "if (slot.cancel_flag.load(.seq_cst) and report.outcome != .cancelled)", planted: "if (false and report.outcome != .cancelled)" },
    ],
  },
];

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

// A staged src/ with the lab at its root and `patches`.
function buildLab(out: string, name: string, patches: Patch[]): string {
  const stage = join(out, `${name}-stage`);
  const src = join(stage, "src");
  rmSync(stage, { recursive: true, force: true });
  mkdirSync(stage, { recursive: true });
  cpSync(join(REPO_ROOT, "src"), src, { recursive: true });
  copyFileSync(join(TLA_ROOT, "drivers", "talker", "connection_lab.zig"), join(src, "talker_connection_lab_root.zig"));
  for (const patch of patches) {
    const path = join(src, patch.file);
    const text = readFileSync(path, "utf8");
    if (!text.includes(patch.target)) fail(2, `${name}: "${patch.target}" is gone from ${patch.file}`);
    writeFileSync(path, text.replaceAll(patch.target, patch.planted));
  }
  const prefix = join(out, `${name}-out`);
  const build = Bun.spawnSync(
    ["zig", "build", "talker-lab", `-Dtalker-lab-root=${join(src, "talker_connection_lab_root.zig")}`, "--prefix", prefix],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr).slice(0, 4000)}`);
  return join(prefix, "bin", "talker_lab");
}

async function loadGraph(out: string, config: typeof configs[number]): Promise<Graph> {
  const dir = join(out, `connection-graph-${config.name}`);
  mkdirSync(dir, { recursive: true });
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    N = ${config.n}`, `    MaxAccount = ${config.maxAccount}`,
    `    Entries <- ${config.entries}`, `    Switches = ${config.switches ? "TRUE" : "FALSE"}`, `    Design = "b"`,
    `    Bug = "none"`, ""].join("\n");
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "TalkerConnection", "Driver.cfg", ["TalkerConnection.tla"], join(TLA_ROOT, "talker"),
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on TalkerConnection.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
  const dot = readFileSync(join(dir, "graph.dot"), "utf8");
  const states = new Map<string, Model>();
  const next = new Map<string, Edge[]>();
  const inits: string[] = [];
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
    if (/style\s*=\s*filled/.test(rest!)) inits.push(id!);
  }
  if (inits.length === 0) fail(2, "the graph has no initial state");
  let edges = 0;
  for (const list of next.values()) edges += list.length;
  console.log(`graph ${config.name}: ${states.size} states, ${edges} steps, ${run.durationMs} ms`);
  return { states, next, inits, n: config.n };
}

function resetOf(state: Model, n: number): string {
  const { codex, grok } = state.settings;
  return `reset ${n} ${codex.model} ${codex.effort} ${grok.model} ${grok.effort}`;
}

// The lab command for one model step.
function commandOf(from: Model, to: Model, label: string, n: number): string {
  const inputs = Array.from({ length: n }, (_, k) => k);
  const one = (pick: (k: number) => boolean) => {
    const found = inputs.filter(pick);
    if (found.length !== 1) fail(2, `${label}: cannot tell which input stepped`);
    return found[0]! + 1;
  };
  const providerOf = (pick: (p: string) => boolean) => {
    const found = ["codex", "grok"].filter(pick);
    if (found.length !== 1) fail(2, `${label}: cannot tell which provider stepped`);
    return found[0]!;
  };
  switch (label) {
    case "Ask":
      return `ask ${one((k) => from.attempt[k] === "idle" && to.attempt[k] !== "idle")}`;
    case "Settle": {
      const i = one((k) => from.attempt[k] === "running" && to.attempt[k] === "ended" && to.settled[k] !== "none");
      return `settle ${i} ${to.settled[i - 1]}`;
    }
    case "Cancel":
      return `cancel ${one((k) => !from.cancelled[k] && to.cancelled[k])}`;
    case "SignIn":
      return `signin ${providerOf((p) => to.account[p] > from.account[p])}`;
    case "Switch":
      return "switch";
    case "Arrive":
      return `arrive ${providerOf((p) => from.catalog[p] === "unread" && to.catalog[p] === "ready")}`;
    case "MainEnds":
      return "mainends";
    default:
      return fail(2, `the design has no step ${label}`);
  }
}

// The model state in the lab's terms, its keys in the lab's order.
function expected(state: Model, n: number): unknown {
  const entry = (e: Model) => ({ model: e.model, effort: e.effort });
  return {
    provider: state.provider,
    account: { codex: state.account.codex, grok: state.account.grok },
    catalog: { codex: state.catalog.codex, grok: state.catalog.grok },
    settings: { codex: entry(state.settings.codex), grok: entry(state.settings.grok) },
    main: state.main,
    inputs: Array.from({ length: n }, (_, k) => {
      const start = state.start[k];
      const sent = state.sent[k];
      return {
        attempt: state.attempt[k], cancelled: state.cancelled[k], settled: state.settled[k],
        reason: state.reason[k], events: state.events[k],
        start: start.provider === "none" ? null : { provider: start.provider, account: start.account, catalog: start.catalog },
        sent: sent.dest === "none" ? null
          : { dest: sent.dest, account: sent.account, model: sent.model, effort: sent.effort, fresh: sent.fresh },
      };
    }),
  };
}

type Check = { label: string; path: string[]; command: string; want: unknown };

// Every step out of every state, each after the shortest path to its state
// from an initial state, whose reset names its fast_talker entries.
function checksOf(graph: Graph): { inits: { reset: string; want: unknown }[]; checks: Check[] } {
  const paths = new Map<string, string[]>();
  const queue: string[] = [];
  const inits = graph.inits.map((id) => {
    const reset = resetOf(graph.states.get(id)!, graph.n);
    paths.set(id, [reset]);
    queue.push(id);
    return { reset, want: expected(graph.states.get(id)!, graph.n) };
  });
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
  return { inits, checks };
}

// Runs every check on the lab; returns the first mismatch, or null. A lab
// that stops early, such as on planted code that left the model's path,
// still has the states it printed compared first.
function walk(lab: string, planned: ReturnType<typeof checksOf>): string | null {
  const script: string[] = [];
  for (const init of planned.inits) script.push(init.reset, "dump");
  for (const check of planned.checks) script.push(...check.path, check.command, "dump");
  const run = Bun.spawnSync([lab], {
    stdin: new TextEncoder().encode(script.join("\n") + "\n"), stdout: "pipe", stderr: "pipe", timeout: 20 * 60 * 1000,
  });
  const stderr = new TextDecoder().decode(run.stderr);
  const printed = new TextDecoder().decode(run.stdout);
  const lines = printed.trim() === "" ? [] : printed.trim().split("\n");
  const wants: { what: string; want: unknown }[] = [
    ...planned.inits.map((init) => ({ what: `the initial state (${init.reset})`, want: init.want })),
    ...planned.checks.map((check) => ({ what: `${check.label} (${check.command}) after [${check.path.join("; ")}]`, want: check.want })),
  ];
  for (const [k, line] of lines.entries()) {
    if (k >= wants.length) break;
    const got = JSON.stringify(JSON.parse(line));
    const wanted = JSON.stringify(wants[k]!.want);
    if (got !== wanted) return `${wants[k]!.what}:\n  model ${wanted}\n  code  ${got}`;
  }
  if (run.exitCode !== 0) return `the lab failed (exit ${run.exitCode}) after ${lines.length} states:\n${stderr.slice(0, 4000)}`;
  if (lines.length !== wants.length) {
    const saved = join(out, "connection-walk");
    writeFileSync(`${saved}.script`, script.join("\n") + "\n");
    writeFileSync(`${saved}.out`, printed);
    return `the lab printed ${lines.length} states for ${wants.length} dumps; see ${saved}.script and ${saved}.out`;
  }
  return null;
}

const out = outDir("talker");
const graphs = await Promise.all(configs.map((config) => loadGraph(out, config)));
const plans = graphs.map(checksOf);
const lab = buildLab(out, "connection-lab", []);
for (const [index, plan] of plans.entries()) {
  const started = performance.now();
  const mismatch = walk(lab, plan);
  if (mismatch) fail(1, `graph ${configs[index]!.name}: mismatch at ${mismatch}`);
  console.log(`graph ${configs[index]!.name}: ${plan.checks.length} steps matched on the real code in ${Math.round(performance.now() - started)} ms`);
}

if (selfCheck) {
  let missed = 0;
  for (const defect of defects) {
    const planted = buildLab(out, `connection-${defect.name}`, defect.patches);
    const index = configs.findIndex((config) => config.name === defect.graph);
    const mismatch = walk(planted, plans[index]!);
    if (mismatch) {
      console.log(`ok    ${defect.name} (${defect.rule}): caught at ${mismatch.split("\n")[0]}`);
    } else {
      console.log(`FAIL  ${defect.name} (${defect.rule}): every step matched`);
      missed += 1;
    }
  }
  if (missed > 0) fail(1, `${missed} planted defect(s) were not caught`);
}
