// Checks one pull request's import graph against fx's import rules,
// tests/tla/import_rules/ImportRules.tla.
//
// scripts/import_graph.py reads the graph of a base commit and of the head.
// The driver writes the two graphs as the states of ImportRulesTrace.tla, and
// TLC checks the rules in both states and on the step between them: no
// crossing from libfx into the CLI side outside the baseline (NoNewCrossing),
// no baseline line without its crossing (NoStaleLine), a baseline that only
// shrinks (BaselineShrinks), and no edge into a module from outside that ends
// past its front door (FrontDoorOnly).
//
// The repository has no baseline file yet, so the base's baseline is its own
// crossings, and the head's is the base's lines whose crossings the head
// still has: a pull request may cut a crossing and drop its line, but no
// pull request adds a line.
//
// --self-check plants changes in copies of the working tree's src/ and
// requires each verdict: a new crossing is REJECTED by NoNewCrossing, an
// import past each module's front door is REJECTED by FrontDoorOnly, a
// crossing swapped for a new one, which keeps the count, is REJECTED by
// NoNewCrossing, and a removed crossing import and an unchanged tree are
// ACCEPTED. A crossing written over several lines, as zig fmt writes a long
// import, is REJECTED too, and removing it again is ACCEPTED. A rejection
// must be in the head. A trace cut in half must give no verdict, as a TLC
// failure must never pass.
//
// Usage (from the repository root):
//   bun tests/tla/drivers/import_rules/driver.ts                   # base: the merge base of HEAD and origin/main
//   bun tests/tla/drivers/import_rules/driver.ts --base <commit>   # head: the working tree
//   bun tests/tla/drivers/import_rules/driver.ts --base <commit> --head <commit>
//   bun tests/tla/drivers/import_rules/driver.ts --self-check
//
// Exit codes: 0 ACCEPTED, or every self-check verdict as required; 1 REJECTED,
// or a self-check verdict missed; 2 a usage or tool failure.
import { appendFileSync, cpSync, lstatSync, mkdirSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join, posix } from "node:path";
import { REPO_ROOT, TLA_ROOT, outDir, runTlc, writeJson } from "../lib/tlc";

type Edge = [string, string];
type Door = { door: string; files: string[]; violations: Edge[] };
type Graph = {
  files: string[];
  edges: Edge[];
  roots: string[];
  cli_side: string[];
  doors: Record<string, Door>;
  crossings: Edge[];
};
type Side = { label: string; graph: Graph; baseline: Edge[] };
type Verdict = "ACCEPTED" | "REJECTED";
type Result = {
  verdict: Verdict;
  property: string | null;
  state: "base" | "head" | null;
  edges: Edge[];
  baseCrossings: number;
  headCrossings: number;
  tlcMs: number;
};

const SPEC_DIR = join(TLA_ROOT, "import_rules");
const GRAPH_SCRIPT = join(REPO_ROOT, "scripts", "import_graph.py");

class ToolError extends Error {}

function run(argv: string[], stdin?: Uint8Array): Uint8Array {
  const proc = Bun.spawnSync(argv, { cwd: REPO_ROOT, stdin, stdout: "pipe", stderr: "pipe" });
  if (proc.exitCode !== 0) {
    throw new ToolError(`${argv.join(" ")} exited ${proc.exitCode}: ${proc.stderr.toString().trim()}`);
  }
  return proc.stdout;
}

function text(argv: string[]): string {
  return new TextDecoder().decode(run(argv)).trim();
}

function commitOf(ref: string): string {
  return text(["git", "rev-parse", "--verify", `${ref}^{commit}`]);
}

/// Writes the src/ folder of `commit` into `dir`.
function unpack(commit: string, dir: string) {
  mkdirSync(dir, { recursive: true });
  run(["tar", "-x", "-C", dir], run(["git", "archive", "--format=tar", commit, "src"]));
}

function readGraph(tree: string): Graph {
  return JSON.parse(new TextDecoder().decode(run(["python3", GRAPH_SCRIPT, tree])));
}

const key = (edge: Edge) => `${edge[0]} -> ${edge[1]}`;

function minus(edges: Edge[], other: Edge[]): Edge[] {
  const gone = new Set(other.map(key));
  return edges.filter((edge) => !gone.has(key(edge)));
}

function intersect(edges: Edge[], other: Edge[]): Edge[] {
  const kept = new Set(other.map(key));
  return edges.filter((edge) => kept.has(key(edge)));
}

// ------------------------------------------------------------ the trace --

/// The place of each file, as ImportRules.tla's `home` reads it: its module's
/// folder, "cli" for the CLI side, or "engine".
function placesOf(graph: Graph): Map<string, string> {
  const places = new Map<string, string>();
  const cli = new Set(graph.cli_side);
  for (const file of graph.files) places.set(file, cli.has(file) ? "cli" : "engine");
  for (const [module, door] of Object.entries(graph.doors)) {
    for (const file of door.files) places.set(file, module);
  }
  return places;
}

function obsModule(base: Side, head: Side): { module: string; names: string[] } {
  const names = [...new Set([...base.graph.files, ...head.graph.files])].sort();
  const id = new Map(names.map((name, index) => [name, index + 1]));
  const num = (path: string) => {
    const value = id.get(path);
    if (value === undefined) throw new ToolError(`${path} is not a file of either commit`);
    return value;
  };
  const tla = (value: string) => JSON.stringify(value);
  const set = (paths: Iterable<string>) => `{${[...paths].map(num).sort((a, b) => a - b).join(", ")}}`;
  const edgeSet = (edges: Edge[]) => `{${edges.map(([from, to]) => `<<${num(from)}, ${num(to)}>>`).join(", ")}}`;

  const home = new Map<string, string>();
  const cliSide = new Set([...base.graph.cli_side, ...head.graph.cli_side]);
  for (const side of [base, head]) {
    for (const [file, place] of placesOf(side.graph)) {
      const known = home.get(file);
      if (known !== undefined && known !== place) throw new ToolError(`${file} is in ${known} at the base and ${place} at the head`);
      home.set(file, place);
    }
  }

  const doors = new Map<string, string>();
  for (const graph of [base.graph, head.graph]) {
    for (const [module, door] of Object.entries(graph.doors)) {
      if (id.has(door.door)) doors.set(module, door.door);
      else if (door.files.length > 0) throw new ToolError(`${module} has files but no front door ${door.door}`);
    }
  }
  const modules = [...doors.keys()].sort();
  const cliPlaces = ["cli", ...modules.filter((module) => cliSide.has(doors.get(module)!))];
  for (const [file, place] of home) {
    const placeIsCli = cliPlaces.includes(place);
    if (placeIsCli !== cliSide.has(file)) throw new ToolError(`${file} sits in ${place}, which is on the other side`);
  }

  const importsOf = (graph: Graph) => {
    const imports = new Map<string, string[]>(names.map((name) => [name, []]));
    for (const [from, to] of graph.edges) imports.get(from)!.push(to);
    return `<<\n${names.map((name) => `  ${set(imports.get(name)!)}`).join(",\n")}\n>>`;
  };
  const doorCases = modules.map((module) => `m = ${tla(module)} -> ${num(doors.get(module)!)}`);
  const lines = [
    "--------------------------- MODULE ImportRulesObs ---------------------------",
    `(* Generated by tests/tla/drivers/import_rules/driver.ts. Base: ${base.label}. Head: ${head.label}. *)`,
    "EXTENDS Naturals",
    `TName == <<${names.map(tla).join(", ")}>>`,
    `TFiles == 1..${names.length}`,
    `TRoots == ${set(new Set([...base.graph.roots, ...head.graph.roots]))}`,
    `TModules == {${modules.map(tla).join(", ")}}`,
    `TPlaces == {"engine", "cli"} \\cup TModules`,
    `TPlaceSide == [p \\in TPlaces |-> IF p \\in {${cliPlaces.map(tla).join(", ")}} THEN "cli" ELSE "engine"]`,
    `TPlaceModule == [p \\in TPlaces |-> IF p \\in TModules THEN p ELSE "none"]`,
    modules.length > 0
      ? `TDoors == [m \\in TModules |-> CASE ${doorCases.join("\n    [] ")}]`
      : "TDoors == [m \\in TModules |-> 0]",
    `THome == <<${names.map((name) => tla(home.get(name)!)).join(", ")}>>`,
    `BasePresent == ${set(base.graph.files)}`,
    `HeadPresent == ${set(head.graph.files)}`,
    `BaseImports == ${importsOf(base.graph)}`,
    `HeadImports == ${importsOf(head.graph)}`,
    `BaseBaseline == ${edgeSet(base.baseline)}`,
    `HeadBaseline == ${edgeSet(head.baseline)}`,
    "=============================================================================",
    "",
  ];
  return { module: lines.join("\n"), names };
}

const TRACE_CFG = `CONSTANTS
    Files <- TFiles
    Roots <- TRoots
    Places <- TPlaces
    PlaceSide <- TPlaceSide
    PlaceModule <- TPlaceModule
    Doors <- TDoors
    InitPresent <- BasePresent
    InitImports <- BaseImports
    InitHome <- THome
    Guarded = TRUE
    MaxChanges = 1
SPECIFICATION TraceSpec
INVARIANTS
    NoNewCrossing
    NoStaleLine
    FrontDoorOnly
PROPERTIES
    BaselineShrinks
CHECK_DEADLOCK FALSE
`;

/// The edges that break `property` in `state`, from the graphs TLC checked.
function brokenEdges(property: string, state: "base" | "head", base: Side, head: Side): Edge[] {
  const side = state === "base" ? base : head;
  switch (property) {
    case "NoNewCrossing":
      return minus(side.graph.crossings, side.baseline);
    case "NoStaleLine":
      return minus(side.baseline, side.graph.crossings);
    case "BaselineShrinks":
      return minus(head.baseline, base.baseline);
    case "FrontDoorOnly":
      return Object.values(side.graph.doors).flatMap((door) => door.violations);
    default:
      return [];
  }
}

/// Has TLC check the step from `base` to `head`. Throws ToolError when TLC
/// fails to run, or when TLC and scripts/import_graph.py disagree. Only the
/// self-check passes `damage`, which changes the trace before TLC reads it.
async function check(base: Side, head: Side, dir: string, damage = (trace: string) => trace): Promise<Result> {
  mkdirSync(dir, { recursive: true });
  const { module } = obsModule(base, head);
  writeFileSync(join(dir, "ImportRulesObs.tla"), damage(module));
  writeFileSync(join(dir, "ImportRulesTrace.cfg"), TRACE_CFG);
  const tlc = await runTlc(dir, "ImportRulesTrace.tla", "ImportRulesTrace.cfg", ["ImportRules.tla", "ImportRulesTrace.tla"], SPEC_DIR);
  const counts = { baseCrossings: base.graph.crossings.length, headCrossings: head.graph.crossings.length, tlcMs: tlc.durationMs };
  if (tlc.exitCode === 0 && /No error has been found/.test(tlc.output) && tlc.distinctStates === 2) {
    return { verdict: "ACCEPTED", property: null, state: null, edges: [], ...counts };
  }
  if (!tlc.violated) throw new ToolError(`TLC exited ${tlc.exitCode} without a verdict (see ${join(dir, "tlc.log")})`);
  const state = /violated by the initial state/.test(tlc.output) ? "base" : "head";
  const edges = brokenEdges(tlc.violated, state, base, head);
  if (edges.length === 0) {
    throw new ToolError(`TLC found ${tlc.violated} violated in the ${state}, but scripts/import_graph.py names no edge for it (see ${join(dir, "tlc.log")})`);
  }
  return { verdict: "REJECTED", property: tlc.violated, state, edges, ...counts };
}

function report(result: Result) {
  console.log(`crossings: ${result.baseCrossings} at the base, ${result.headCrossings} at the head; TLC ${result.tlcMs} ms`);
  if (result.verdict === "ACCEPTED") {
    console.log("ACCEPTED");
    return;
  }
  console.log(`REJECTED by ${result.property} in the ${result.state}:`);
  for (const edge of result.edges) console.log(`  ${key(edge)}`);
}

/// The base keeps its own crossings as its baseline; the head keeps the
/// base's lines whose crossings it still has.
function sides(baseLabel: string, baseGraph: Graph, headLabel: string, headGraph: Graph): [Side, Side] {
  const base = { label: baseLabel, graph: baseGraph, baseline: baseGraph.crossings };
  const head = { label: headLabel, graph: headGraph, baseline: intersect(baseGraph.crossings, headGraph.crossings) };
  return [base, head];
}

function describe(label: string, graph: Graph): string {
  return `${label}: ${graph.files.length} files, ${graph.edges.length} edges, ${graph.crossings.length} crossings`;
}

// ------------------------------------------------------------- one check --

async function checkPullRequest(baseRef: string | null, headRef: string | null, dir: string): Promise<boolean> {
  const baseCommit = commitOf(baseRef ?? text(["git", "merge-base", "HEAD", "origin/main"]));
  unpack(baseCommit, join(dir, "base"));
  const baseGraph = readGraph(join(dir, "base"));
  let headLabel = `the working tree at ${commitOf("HEAD")}`;
  let headTree = REPO_ROOT;
  if (headRef) {
    const headCommit = commitOf(headRef);
    headLabel = headCommit;
    headTree = join(dir, "head");
    unpack(headCommit, headTree);
  }
  const headGraph = readGraph(headTree);
  console.log(describe(`base ${baseCommit}`, baseGraph));
  console.log(describe(`head ${headLabel}`, headGraph));
  const [base, head] = sides(baseCommit, baseGraph, headLabel, headGraph);
  const result = await check(base, head, join(dir, "trace"));
  writeJson(join(dir, "result.json"), { base: baseCommit, head: headLabel, ...result });
  report(result);
  return result.verdict === "ACCEPTED";
}

// ------------------------------------------------------------ self-check --

type Plant = {
  name: string;
  verdict: Verdict | "NO VERDICT";
  property?: string;
  edge?: Edge;
  /// How the head's crossing count must compare with the base's.
  count?: "fewer" | "same";
  /// The change to a copy of the tree. Without one, the head is the base.
  plant?: (tree: string) => void;
  damage?: (trace: string) => string;
};

const PLANT_LINE = (target: string) => `const import_rules_plant = @import("${target}");\n`;
const PLANT_LINES = (target: string) => `const import_rules_plant = @import(\n    "${target}",\n);\n`;
const PLANT_LINES_WITH_COMMENT = (target: string) =>
  `const import_rules_plant = @import(\n    // the planted import\n    "${target}",\n);\n`;

function firstZigFile(tree: string, folder: string): string {
  const name = readdirSync(join(tree, folder)).filter((entry) => entry.endsWith(".zig")).sort()[0];
  if (!name) throw new ToolError(`no .zig file in ${folder}`);
  return `${folder}/${name}`;
}

// An @import call, also one that zig fmt writes over several lines.
const IMPORT_CALL = /@import\s*\(\s*"([^"\\\n]+\.zig)"\s*,?\s*\)/g;

/// Deletes the lines of `edge[0]` that hold an import of `edge[1]`, every
/// line of a call written over several.
function removeImport(tree: string, edge: Edge) {
  const [from, to] = edge;
  const path = join(tree, from);
  const text = readFileSync(path, "utf8");
  const spans: [number, number][] = [];
  for (const match of text.matchAll(IMPORT_CALL)) {
    if (posix.normalize(posix.join(posix.dirname(from), match[1]!)) !== to) continue;
    const start = text.lastIndexOf("\n", match.index! - 1) + 1;
    const newline = text.indexOf("\n", match.index! + match[0].length);
    const end = newline < 0 ? text.length : newline + 1;
    const last = spans.at(-1);
    if (last && start < last[1]) last[1] = Math.max(last[1], end);
    else spans.push([start, end]);
  }
  if (spans.length === 0) throw new ToolError(`no line of ${from} imports ${to}`);
  let kept = text;
  for (const [start, end] of spans.reverse()) kept = kept.slice(0, start) + kept.slice(end);
  writeFileSync(path, kept);
}

const NEW_CROSSING: Edge = ["src/core/agent/worker_runtime.zig", "src/ui/render.zig"];

function addNewCrossing(tree: string) {
  appendFileSync(join(tree, NEW_CROSSING[0]), PLANT_LINE("../../ui/render.zig"));
}

function addNewCrossingOverLines(tree: string) {
  appendFileSync(join(tree, NEW_CROSSING[0]), PLANT_LINES("../../ui/render.zig"));
}

/// A plant that adds `lines` to `edge[0]` and removes the import of `edge[1]`
/// again, which must give back the file byte for byte.
function addedAndRemoved(name: string, edge: Edge, lines: string): Plant {
  return {
    name: `${name}, added and removed again`,
    verdict: "ACCEPTED",
    count: "same",
    plant: (copy) => {
      const path = join(copy, edge[0]);
      const before = readFileSync(path);
      appendFileSync(path, lines);
      removeImport(copy, edge);
      if (!readFileSync(path).equals(before)) throw new ToolError(`removeImport did not give back ${edge[0]} byte for byte`);
    },
  };
}

function plants(tree: string, graph: Graph): Plant[] {
  const appFile = firstZigFile(tree, "src/core/app");
  const list: Plant[] = [
    { name: "an unchanged tree", verdict: "ACCEPTED", plant: () => {} },
    { name: "a new crossing", verdict: "REJECTED", property: "NoNewCrossing", edge: NEW_CROSSING, plant: addNewCrossing },
    {
      name: "a new crossing over several lines",
      verdict: "REJECTED",
      property: "NoNewCrossing",
      edge: NEW_CROSSING,
      plant: addNewCrossingOverLines,
    },
    {
      name: "a new crossing whose path is written with escapes",
      verdict: "REJECTED",
      property: "NoNewCrossing",
      edge: NEW_CROSSING,
      plant: (copy) => appendFileSync(join(copy, NEW_CROSSING[0]), PLANT_LINE("\\x2e\\x2e/../ui/render.zig")),
    },
    { name: "a trace TLC cannot read (cut in half)", verdict: "NO VERDICT", damage: (trace) => trace.slice(0, trace.length / 2) },
  ];
  for (const [module, door] of Object.entries(graph.doors)) {
    if (!door.files.includes(door.door)) {
      console.log(`self-check: ${module} has no front door ${door.door} yet`);
      continue;
    }
    // A module whose door is its only file gets a new file to import.
    const existing = door.files.find((file) => file !== door.door);
    const inner = existing ?? `${module}/import_rules_plant.zig`;
    list.push({
      name: `an import past the ${module} door`,
      verdict: "REJECTED",
      property: "FrontDoorOnly",
      edge: [appFile, inner],
      plant: (copy) => {
        if (!existing) writeFileSync(join(copy, inner), "");
        appendFileSync(join(copy, appFile), PLANT_LINE(posix.relative(posix.dirname(appFile), inner)));
      },
    });
  }
  const cut = graph.crossings[0];
  if (cut) {
    list.push({ name: `a removed crossing import (${key(cut)})`, verdict: "ACCEPTED", count: "fewer", plant: (copy) => removeImport(copy, cut) });
    list.push({
      name: `a crossing swapped for a new one (${key(cut)} for ${key(NEW_CROSSING)})`,
      verdict: "REJECTED",
      property: "NoNewCrossing",
      edge: NEW_CROSSING,
      count: "same",
      plant: (copy) => {
        removeImport(copy, cut);
        addNewCrossing(copy);
      },
    });
  } else {
    console.log("self-check: the tree has no crossing left to remove or swap");
  }
  list.push(
    addedAndRemoved("a crossing over several lines", NEW_CROSSING, PLANT_LINES("../../ui/render.zig")),
    addedAndRemoved("a crossing over several lines with a comment in it", NEW_CROSSING, PLANT_LINES_WITH_COMMENT("../../ui/render.zig")),
    addedAndRemoved(
      "an import of the session_manager module",
      [NEW_CROSSING[0], "src/core/session_manager/api.zig"],
      'const import_rules_plant = @import("session_manager");\n',
    ),
  );
  return list;
}

function copySource(dir: string) {
  cpSync(join(REPO_ROOT, "src"), join(dir, "src"), {
    recursive: true,
    filter: (source) => source.endsWith(".zig") || lstatSync(source).isDirectory(),
  });
}

async function selfCheck(dir: string): Promise<boolean> {
  const label = `the working tree at ${commitOf("HEAD")}`;
  const graph = readGraph(REPO_ROOT);
  console.log(describe(`base ${label}`, graph));
  let ok = true;
  for (const [index, plant] of plants(REPO_ROOT, graph).entries()) {
    const caseDir = join(dir, `plant-${index}`);
    let headGraph = graph;
    if (plant.plant) {
      copySource(caseDir);
      plant.plant(caseDir);
      headGraph = readGraph(caseDir);
    }
    const [base, head] = sides(label, graph, `${label} with ${plant.name}`, headGraph);
    let result: Result;
    try {
      result = await check(base, head, join(caseDir, "trace"), plant.damage);
    } catch (error) {
      if (!(error instanceof ToolError) || !error.message.includes("without a verdict")) throw error;
      const passed = plant.verdict === "NO VERDICT";
      console.log(`self-check: ${plant.name}: no verdict (${error.message}) ${passed ? "as required" : "NOT as required"}`);
      writeJson(join(caseDir, "result.json"), { plant: plant.name, required: plant.verdict, noVerdict: error.message, passed });
      ok &&= passed;
      continue;
    }
    const named = !plant.edge || result.edges.some((edge) => key(edge) === key(plant.edge!));
    const counted =
      plant.count === undefined ||
      (plant.count === "fewer" ? result.headCrossings < result.baseCrossings : result.headCrossings === result.baseCrossings);
    const inHead = result.state === (plant.verdict === "REJECTED" ? "head" : null);
    const passed = result.verdict === plant.verdict && result.property === (plant.property ?? null) && inHead && named && counted;
    const verdict = result.verdict === "ACCEPTED" ? "ACCEPTED" : `REJECTED by ${result.property} in the ${result.state}`;
    console.log(`self-check: ${plant.name}: ${verdict} (${result.baseCrossings} -> ${result.headCrossings} crossings, TLC ${result.tlcMs} ms) ${passed ? "as required" : "NOT as required"}`);
    if (result.verdict === "REJECTED") for (const edge of result.edges) console.log(`  ${key(edge)}`);
    writeJson(join(caseDir, "result.json"), { plant: plant.name, required: plant.verdict, ...result, passed });
    ok &&= passed;
  }
  return ok;
}

// ------------------------------------------------------------------ main --

function option(name: string): string | null {
  const at = process.argv.indexOf(name);
  if (at < 0) return null;
  const value = process.argv[at + 1];
  if (!value || value.startsWith("--")) throw new ToolError(`${name} needs a commit`);
  return value;
}

async function main(): Promise<number> {
  const known = new Set(["--base", "--head", "--self-check"]);
  const args = process.argv.slice(2);
  for (const [index, arg] of args.entries()) {
    if (arg.startsWith("--") && !known.has(arg)) throw new ToolError(`unknown option ${arg}`);
    if (!arg.startsWith("--") && !["--base", "--head"].includes(args[index - 1] ?? "")) throw new ToolError(`unexpected argument ${arg}`);
  }
  const dir = outDir("import-rules");
  console.log(`output: ${dir}`);
  if (args.includes("--self-check")) {
    const ok = await selfCheck(dir);
    console.log(ok ? "self-check: every verdict as required" : "self-check: FAILED");
    return ok ? 0 : 1;
  }
  return (await checkPullRequest(option("--base"), option("--head"), dir)) ? 0 : 1;
}

try {
  process.exit(await main());
} catch (error) {
  console.error(`import rules driver: ${error instanceof ToolError ? error.message : error}`);
  process.exit(2);
}
