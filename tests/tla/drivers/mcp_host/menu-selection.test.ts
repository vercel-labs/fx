// MenuSelection: walks the `/mcp` menu's selection on a server's screen
// (src/core/mcp_host/menu_selection.zig) along its model,
// tests/tla/mcp_host/MenuSelection.tla, with Design = "region".
//
// TLC writes the model's state graph. `byKey` and `fresh` are history the
// code does not keep. The driver walks to each edge the code can tell apart
// along a shortest path from an initial state, then follows seeded random
// paths. Each model step becomes an operation for menu_selection_lab.zig,
// which calls the real module as menu.zig does. After every step the lab's
// selection, and what it says is selected, must match the model's.
//
// Planted defects in the module, each a line of menu_selection.zig changed,
// must each be rejected, and so must an expectation tampered with.
import { expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; inits: string[] };
type Op = Record<string, unknown>;
type Hop = { from: string; to: string; label: string };
type Step = Hop & { op: Op };
type Result = { region: string; index: number; kind: string; at: number; error: string | null };

// The stress config's constants: as many choices as a server offers, and four tools.
const MaxChoices = 3;
const MaxTools = 4;
const WALKS = 400;
const STEPS = 40;
const SEED = 1;

const MODULE = join(REPO_ROOT, "src", "core", "mcp_host", "menu_selection.zig");
const LAB = join(TLA_ROOT, "drivers", "mcp_host", "menu_selection_lab.zig");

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

function buildLab(moduleSource: string, out: string, name: string): string {
  const bin = join(out, name);
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "Debug", "--dep", "menu_selection", `-Mroot=${LAB}`, `-Mmenu_selection=${moduleSource}`,
      "--name", name, `-femit-bin=${bin}`, "--cache-dir", join(REPO_ROOT, ".zig-cache")],
    { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) throw new Error(`building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

async function loadGraph(out: string): Promise<Graph> {
  const dir = join(out, "graph");
  const cfg = ["INIT Init", "NEXT Next", "CONSTANTS", `    MaxChoices = ${MaxChoices}`, `    MaxTools = ${MaxTools}`,
    `    Design = "region"`, ""].join("\n");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), cfg);
  const run = await runTlc(dir, "MenuSelection", "Driver.cfg", ["MenuSelection.tla"], join(TLA_ROOT, "mcp_host"),
    ["-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) throw new Error(`TLC failed on MenuSelection.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  if (inits.length === 0) throw new Error("the graph has no initial state");
  return { states, next, inits };
}

// What the code can see of a model state: everything but the history.
const codeView = (s: Model) => JSON.stringify([s.choices, s.loaded, s.total, s.filter, s.sel]);

// The model's Selected, as MenuSelection.tla defines it for the region design.
function selected(s: Model): { kind: string; at: number } {
  const kept = !s.loaded || s.filter === "zero" ? 0 : s.total;
  if (s.sel.region === "choice" && s.sel.i < s.choices) return { kind: "choice", at: s.sel.i };
  if (s.sel.region === "tool" && s.sel.i < kept) return { kind: "tool", at: s.sel.i };
  return { kind: "none", at: 0 };
}

function opFor(label: string, t: Model): Op {
  switch (label) {
    case "KeyUp": return { op: "up" };
    case "KeyDown": return { op: "down" };
    case "Type": return { op: "type", filter: t.filter };
    case "Load": return { op: "load" };
    case "Tools": return { op: "tools", total: t.total };
    case "Choices": return { op: "choices", choices: t.choices };
    default: throw new Error(`no mapping for model action ${label}`);
  }
}

function stepsFor(graph: Graph, init: string, hops: Hop[]): Step[] {
  const s = graph.states.get(init)!;
  const steps: Step[] = [{ label: "Init", from: init, to: init, op: { op: "open", choices: s.choices, total: s.total } }];
  for (const hop of hops) steps.push({ ...hop, op: opFor(hop.label, graph.states.get(hop.to)!) });
  return steps;
}

// A shortest path from an initial state to every state, then one walk per
// edge the code can tell apart.
function edgeWalks(graph: Graph): { walks: Step[][]; edges: number } {
  const parent = new Map<string, Hop | null>();
  const queue: string[] = [];
  for (const init of graph.inits) {
    if (parent.has(init)) continue;
    parent.set(init, null);
    queue.push(init);
  }
  for (let i = 0; i < queue.length; i += 1) {
    const id = queue[i]!;
    for (const edge of graph.next.get(id) ?? []) {
      if (parent.has(edge.to)) continue;
      parent.set(edge.to, { from: id, to: edge.to, label: edge.label });
      queue.push(edge.to);
    }
  }
  const walks: Step[][] = [];
  const seen = new Set<string>();
  let edges = 0;
  for (const id of queue) {
    for (const edge of graph.next.get(id) ?? []) {
      edges += 1;
      const key = `${codeView(graph.states.get(id)!)} ${edge.label} ${codeView(graph.states.get(edge.to)!)}`;
      if (seen.has(key)) continue;
      seen.add(key);
      const hops: Hop[] = [{ from: id, to: edge.to, label: edge.label }];
      let at = id;
      for (; parent.get(at); at = parent.get(at)!.from) {
        const link = parent.get(at)!;
        hops.unshift({ from: link.from, to: at, label: link.label });
      }
      walks.push(stepsFor(graph, at, hops));
    }
  }
  return { walks, edges };
}

// Each walk picks among the next steps in proportion to 1 / (1 + how often
// their action was taken so far), so a late tool list or a change of the
// choices is exercised as often as a key.
function randomWalks(graph: Graph, seed: number): Step[][] {
  const random = rng(seed);
  const taken = new Map<string, number>();
  const walks: Step[][] = [];
  for (let w = 0; w < WALKS; w += 1) {
    const init = graph.inits[Math.floor(random() * graph.inits.length)]!;
    const hops: Hop[] = [];
    let at = init;
    for (let i = 0; i < STEPS; i += 1) {
      const edges = graph.next.get(at) ?? [];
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
    walks.push(stepsFor(graph, init, hops));
  }
  return walks;
}

function runLab(bin: string, walks: Step[][], out: string, name: string): Result[] {
  const opsPath = join(out, `${name}.ops.jsonl`);
  const resultsPath = join(out, `${name}.results.jsonl`);
  const lines = walks.flatMap((walk) => walk.map((step) => JSON.stringify(step.op)));
  writeFileSync(opsPath, `${lines.join("\n")}\n`);
  const run = Bun.spawnSync([bin, opsPath, resultsPath], { stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) throw new Error(`${name} exited ${run.exitCode}:\n${new TextDecoder().decode(run.stderr)}`);
  const results = readFileSync(resultsPath, "utf8").trim().split("\n").map((line) => JSON.parse(line) as Result);
  if (results.length !== lines.length) throw new Error(`${name} answered ${results.length} of ${lines.length} operations`);
  return results;
}

type Mismatch = { walk: number; step: number; path: string[]; field: string; model: unknown; real: unknown };

// The refinement mapping. `tamper` expects the first choice where the model
// selects nothing, which is fx before the fix, to prove the checks can fail.
function check(walks: Step[][], graph: Graph, results: Result[], tamper: boolean): Mismatch[] {
  const mismatches: Mismatch[] = [];
  let r = 0;
  walks.forEach((walk, w) => {
    let failed = false;
    walk.forEach((step, i) => {
      const real = results[r]!;
      r += 1;
      if (failed) return;
      const t = graph.states.get(step.to)!;
      const expectField = (field: string, model: unknown, value: unknown) => {
        if (failed || JSON.stringify(model) === JSON.stringify(value)) return;
        failed = true;
        mismatches.push({ walk: w, step: i, path: walk.slice(0, i + 1).map((x) => x.label), field, model, real: value });
      };
      expectField("lab error", null, real.error);
      let want = selected(t);
      if (tamper && want.kind === "none" && t.choices > 0) want = { kind: "choice", at: 0 };
      expectField("selected", want, { kind: real.kind, at: real.at });
      if (!tamper) expectField("selection", { region: t.sel.region, index: t.sel.i }, { region: real.region, index: real.index });
    });
  });
  return mismatches;
}

function describe(name: string, walks: Step[][], mismatches: Mismatch[]): string {
  const steps = walks.reduce((sum, walk) => sum + walk.length, 0);
  const lines = [`${name}: ${walks.length} walks, ${steps} steps, ${mismatches.length} mismatching walks`];
  for (const m of mismatches.slice(0, 3)) {
    lines.push(`  walk ${m.walk} step ${m.step}: ${m.field}: model ${JSON.stringify(m.model)}, module ${JSON.stringify(m.real)}`);
    lines.push(`    path: ${m.path.join(" > ")}`);
  }
  return lines.join("\n");
}

// Planted defects, each a line of menu_selection.zig changed.
const mutants = [
  {
    name: "falls back to the last choice when a filter keeps no tool",
    target: "            if (c.filtering) return .{ .region = .tool };\n            if (c.choices > 0) return .{ .region = .choice, .index = c.choices - 1 };",
    planted: "            if (c.choices > 0) return .{ .region = .choice, .index = c.choices - 1 };",
  },
  { name: "selects the first choice for a filter that keeps no tool", target: "    if (c.filtering) return .{ .region = .tool };\n    return opened(c);", planted: "    if (c.filtering and c.tools > 0) return .{ .region = .tool };\n    return opened(c);" },
  { name: "reads a tool's place as a choice once there are that many", target: "    switch (s.region) {\n        .choice => {", planted: "    switch (if (s.index < c.choices) Region.choice else s.region) {\n        .choice => {" },
  { name: "opens on the last choice", target: "    return fit(.{}, .{", planted: "    return fit(.{ .index = c.choices }, .{" },
  { name: "goes past the last tool on Down", target: ".tool => if (s.index + 1 < c.tools) .{ .region = .tool, .index = s.index + 1 } else s,", planted: ".tool => .{ .region = .tool, .index = s.index + 1 }," },
];

test("menu_selection.zig follows MenuSelection.tla on every edge it can tell apart and on seeded random walks, and rejects planted defects", async () => {
  const out = outDir("mcp-menu-selection");
  const lab = buildLab(MODULE, out, "menu_selection_lab");
  const graph = await loadGraph(out);
  const edgeSet = edgeWalks(graph);
  const walks = [...edgeSet.walks, ...randomWalks(graph, SEED)];
  console.log(`graph: ${graph.states.size} states, ${graph.inits.length} initial, ${edgeSet.edges} edges, ${edgeSet.walks.length} the code can tell apart`);
  const results = runLab(lab, walks, out, "menu_selection_lab");
  const mismatches = check(walks, graph, results, false);
  console.log(describe("module", walks, mismatches));
  expect(mismatches).toEqual([]);
  const seen = new Set(walks.flatMap((walk) => walk.map((step) => step.label)));
  expect([...seen].sort()).toEqual(["Choices", "Init", "KeyDown", "KeyUp", "Load", "Tools", "Type"]);

  const source = readFileSync(MODULE, "utf8");
  const missed: string[] = [];
  mutants.forEach((mutant, index) => {
    expect(source.split(mutant.target).length - 1).toBe(1);
    const dir = join(out, `mutant-${index}`);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "menu_selection.zig"), source.replace(mutant.target, mutant.planted));
    const name = `menu_selection_lab_mutant_${index}`;
    const caught = check(walks, graph, runLab(buildLab(join(dir, "menu_selection.zig"), out, name), walks, out, name), false).length > 0;
    console.log(`self-check: module that ${mutant.name} ${caught ? "rejected" : "NOT rejected"}`);
    if (!caught) missed.push(mutant.name);
  });
  expect(missed).toEqual([]);
  expect(check(walks, graph, results, true).length).toBeGreaterThan(0);
}, 600_000);
