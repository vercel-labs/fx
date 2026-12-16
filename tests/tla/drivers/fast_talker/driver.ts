// Walks fx's Fast Talker settings for live steering v2 along both models in
// tests/tla/fast_talker/.
//
// The route walk: TLC writes FastTalkerRoute.tla's state graph, and for each
// state where a steer was resolved, lab.zig parses the state's entry with
// `fast_talker.parse` and resolves it with `fast_talker.resolve` against the
// state's known levels. The route fx picks, its kind, model, effort, and
// warning, must be the model's.
//
// The settings walk: TLC writes FastTalkerSettings.tla's graph of the settings
// files (`Steers = FALSE`), and the driver runs the built fx at each step that
// reaches real code. At each launch it writes the state's profile, project
// `.fx.json`, and the profile's workspace entry, and `fx doctor config --json`
// must show the fast_talker check exactly when the launch's view turns the
// switch on, describing the active provider's entry. At each save of another
// setting it runs `fx config set fast_mode true`, and the profile must keep
// the switch and every entry as the model's next state has them.
//
// --self-check plants each defect below in a copy of fast_talker.zig, and the
// route walk must catch every one.
//
// Usage (from the repository root, after zig build):
//   bun tests/tla/drivers/fast_talker/driver.ts
//   bun tests/tla/drivers/fast_talker/driver.ts --self-check
//
// Exit codes: 0 every step matched, 1 a mismatch (or a planted defect that was
// not caught), 2 a toolchain or build failure.
import { mkdirSync, readFileSync, readdirSync, realpathSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { parseValue } from "../graph.mjs";
import { testEnvironment } from "../lib/context";
import { REPO_ROOT, TLA_ROOT, fxBin, outDir, runTlc } from "../lib/tlc";

type Model = Record<string, any>;
type Edge = { to: string; label: string };
type Graph = { states: Map<string, Model>; next: Map<string, Edge[]>; inits: string[] };

const selfCheck = process.argv.includes("--self-check");
const out = outDir("fast-talker");
const SPEC_DIR = join(TLA_ROOT, "fast_talker");
const SOURCE = join(REPO_ROOT, "src", "core", "config", "fast_talker.zig");

function fail(code: number, message: string): never {
  console.error(message);
  process.exit(code);
}

async function loadGraph(name: string, module: string, cfg: string[]): Promise<Graph> {
  const dir = join(out, name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Driver.cfg"), [...cfg, ""].join("\n"));
  const run = await runTlc(dir, module, "Driver.cfg", [`${module}.tla`], SPEC_DIR,
    ["-deadlock", "-dump", "dot,actionlabels", "graph"]);
  if (run.exitCode !== 0) fail(2, `TLC failed on ${module}.tla (exit ${run.exitCode}); see ${join(dir, "tlc.log")}`);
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
  if (inits.length === 0) fail(2, `the ${module} graph has no initial state`);
  console.log(`${module}: ${states.size} states, ${inits.length} initial, ${run.durationMs} ms`);
  return { states, next, inits };
}

// --- The route walk -------------------------------------------------------

// A `src` folder beside the lab: a link to fx's own, or, for a planted
// defect, a tree of links that swaps in one changed fast_talker.zig.
function linkSource(root: string, planted: string | null) {
  const src = join(REPO_ROOT, "src");
  if (planted === null) return symlinkSync(src, join(root, "src"));
  const path = ["src", "core", "config"];
  let from = REPO_ROOT;
  let to = root;
  for (const part of path) {
    from = join(from, part);
    to = join(to, part);
    mkdirSync(to, { recursive: true });
    const nextPart = path[path.indexOf(part) + 1];
    for (const entry of readdirSync(from)) {
      if (entry === nextPart || (part === "config" && entry === "fast_talker.zig")) continue;
      symlinkSync(join(from, entry), join(to, entry));
    }
  }
  writeFileSync(join(to, "fast_talker.zig"), planted);
}

// Debug keeps every safety check and builds in about a second.
function buildLab(name: string, planted: string | null): string {
  const root = join(out, name);
  mkdirSync(root, { recursive: true });
  linkSource(root, planted);
  writeFileSync(join(root, "lab.zig"), readFileSync(join(TLA_ROOT, "drivers", "fast_talker", "lab.zig")));
  const bin = join(root, "lab");
  const build = Bun.spawnSync(
    ["zig", "build-exe", "-O", "Debug", `-Mroot=${join(root, "lab.zig")}`, "--name", name, `-femit-bin=${bin}`],
    { cwd: root, stdout: "pipe", stderr: "pipe" },
  );
  if (build.exitCode !== 0) fail(2, `building ${name} failed:\n${new TextDecoder().decode(build.stderr)}`);
  return bin;
}

function listOf(levels: Model): string[] {
  return Array.isArray(levels.list) ? levels.list : [];
}

// Returns the number of resolved states checked and the mismatches.
function routeWalk(graph: Graph, lab: string, verbose: boolean): { checked: number; mismatches: string[] } {
  const resolved = [...graph.states.values()].filter((state) => state.route.kind !== "none");
  const inputs = resolved.map((state) => JSON.stringify({
    model: state.entry.model,
    effort: state.entry.effort,
    levels: {
      main: { read: state.levelsOf.main.read, list: listOf(state.levelsOf.main) },
      mini: { read: state.levelsOf.mini.read, list: listOf(state.levelsOf.mini) },
    },
  }));
  const run = Bun.spawnSync([lab], { stdin: new TextEncoder().encode(inputs.join("\n") + "\n"), stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) fail(2, `the lab failed:\n${new TextDecoder().decode(run.stderr)}`);
  const lines = new TextDecoder().decode(run.stdout).trim().split("\n");
  if (lines.length !== resolved.length) fail(2, `the lab answered ${lines.length} of ${resolved.length} states`);
  const mismatches: string[] = [];
  resolved.forEach((state, index) => {
    const got = JSON.parse(lines[index]!);
    const want = state.route;
    for (const field of ["kind", "model", "effort", "warning"]) {
      if (got[field] === want[field]) continue;
      mismatches.push(`${inputs[index]} main=${state.main}: ${field} is ${got[field]}, the model has ${want[field]}`);
      break;
    }
  });
  if (verbose) for (const line of mismatches.slice(0, 10)) console.error(`  mismatch: ${line}`);
  return { checked: resolved.length, mismatches };
}

// Each planted defect: a text in fast_talker.zig and what replaces it.
const plantedDefects: { name: string; target: string; planted: string }[] = [
  {
    name: "first-listed",
    target: `const lowest = model_capabilities.effectiveEffortIn(listed, .literal("none"));`,
    planted: `const lowest: types.ReasoningEffort = if (listed.len == 0) .auto else listed[0];`,
  },
  {
    name: "auto-as-lowest",
    target: `if (named.isDefault()) return .{ .effort = null };`,
    planted: `if (named.isDefault()) return .{ .effort = lowestEffort(levels) };`,
  },
  {
    name: "unsupported-silent",
    target: `return .{ .effort = lowestEffort(levels), .warning = .unsupported_effort };`,
    planted: `return .{ .effort = lowestEffort(levels) };`,
  },
  {
    name: "bad-model-uses-main",
    target: `.invalid => return .fallback,`,
    planted: `.invalid => main_model,`,
  },
  {
    name: "unread-omits",
    target: `.unread => return .{ .effort = named },`,
    planted: `.unread => return .{ .effort = null },`,
  },
  {
    name: "effort-before-model",
    target: `const pick = effortFor(entry.effort, levels_of.levels(model));`,
    planted: `const pick = effortFor(entry.effort, levels_of.levels(main_model));`,
  },
];

// --- The settings walk ----------------------------------------------------

// What each opaque entry of FastTalkerSettings.tla is in a settings file.
const ENTRIES: Record<string, { model: string; effort: string }> = {
  A: { model: "talker-a", effort: "low" },
  B: { model: "loud-b", effort: "high" },
};
const MAIN_MODELS: Record<string, string> = { gateway: "main/model", codex: "gpt-5.5" };

function viewJson(view: Model): Record<string, unknown> {
  const result: Record<string, unknown> = {};
  if (view.exp) result.experimental = { live_steering: true };
  const talker: Record<string, unknown> = {};
  for (const [provider, entry] of Object.entries(view.talker as Record<string, string>)) {
    if (entry !== "none") talker[provider] = ENTRIES[entry];
  }
  if (Object.keys(talker).length > 0) result.fast_talker = talker;
  return result;
}

type Place = { home: string; cwd: string; settings: string };

function newPlace(index: number): Place {
  const root = join(out, `place-${index}`);
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { recursive: true });
  return { home, cwd: realpathSync(cwd), settings: join(home, ".fx", "settings.json") };
}

function writeFiles(place: Place, state: Model) {
  writeFileSync(join(place.cwd, ".fx.json"), JSON.stringify(viewJson(state.project)) + "\n");
  if (!state.file.ok) {
    writeFileSync(place.settings, "{not json\n", { mode: 0o600 });
    return;
  }
  const profile: Record<string, unknown> = {
    ...viewJson(state.file.view),
    provider: state.provider,
    models: MAIN_MODELS,
  };
  const workspace = viewJson(state.workspace);
  if (Object.keys(workspace).length > 0) profile.workspaces = { [place.cwd]: workspace };
  writeFileSync(place.settings, JSON.stringify(profile) + "\n", { mode: 0o600 });
}

async function runFx(place: Place, args: string[]): Promise<{ code: number; stdout: string; stderr: string }> {
  const proc = Bun.spawn([fxBin(), ...args], {
    cwd: place.cwd,
    env: testEnvironment({ HOME: place.home, NO_COLOR: "1" }),
    stdout: "pipe",
    stderr: "pipe",
  });
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  return { code, stdout, stderr };
}

function expectedDetail(provider: string, entry: string): string {
  if (entry === "none") return `live steering on ${provider} answers with the main model, ${MAIN_MODELS[provider]}, at the lowest effort it lists`;
  const { model, effort } = ENTRIES[entry]!;
  return `live steering on ${provider} answers with ${model}, from fast_talker.${provider}.model, ` +
    `at effort ${effort} when the model lists it, from fast_talker.${provider}.effort`;
}

// A launch: the doctor check is there exactly when the launch's view turns
// the switch on, and it names the active provider's entry.
async function checkLaunch(place: Place, state: Model): Promise<string | null> {
  writeFiles(place, state);
  const doctor = await runFx(place, ["doctor", "config", "--json"]);
  const checks = JSON.parse(doctor.stdout).checks as { name: string; detail: string }[];
  const check = checks.find((entry) => entry.name === "fast_talker");
  if (!state.loaded.exp) return check ? `the switch is off, but doctor says: ${check.detail}` : null;
  if (!check) return "the switch is on, but doctor shows no fast_talker check";
  const want = expectedDetail(state.provider, state.loaded.talker[state.provider]);
  return check.detail === want ? null : `doctor says "${check.detail}", the model has "${want}"`;
}

// A save of another setting keeps the switch and every entry.
async function checkSave(place: Place, from: Model, to: Model): Promise<string | null> {
  writeFiles(place, from);
  const save = await runFx(place, ["config", "set", "fast_mode", "true"]);
  if (save.code !== 0) return `fx config set failed: ${save.stderr.trim()}`;
  const saved = JSON.parse(readFileSync(place.settings, "utf8"));
  const want = viewJson(to.file.view);
  const got = { experimental: saved.experimental, fast_talker: saved.fast_talker };
  const wantShape = { experimental: want.experimental, fast_talker: want.fast_talker };
  return JSON.stringify(got) === JSON.stringify(wantShape)
    ? null
    : `the saved profile has ${JSON.stringify(got)}, the model has ${JSON.stringify(wantShape)}`;
}

async function settingsWalk(graph: Graph): Promise<{ launches: number; saves: number; mismatches: string[] }> {
  type Job = { key: string; run: (place: Place) => Promise<string | null> };
  const jobs = new Map<string, Job>();
  const launch = (state: Model) => {
    const files = state.file.ok ? state.file.view : "unreadable";
    const key = `launch ${JSON.stringify([files, state.project, state.workspace, state.provider, state.loaded])}`;
    if (!jobs.has(key)) jobs.set(key, { key, run: (place) => checkLaunch(place, state) });
  };
  for (const id of graph.inits) launch(graph.states.get(id)!);
  for (const [from, edges] of graph.next) {
    for (const edge of edges) {
      const source = graph.states.get(from)!;
      const target = graph.states.get(edge.to)!;
      if (edge.label === "Restart") launch(target);
      if (edge.label === "SaveOther") {
        const key = `save ${JSON.stringify([source.file.view, source.workspace, source.provider])}`;
        if (!jobs.has(key)) jobs.set(key, { key, run: (place) => checkSave(place, source, target) });
      }
    }
  }
  const queue = [...jobs.values()];
  const mismatches: string[] = [];
  const workers = Array.from({ length: 8 }, async (_, index) => {
    const place = newPlace(index);
    for (let job = queue.shift(); job; job = queue.shift()) {
      const problem = await job.run(place);
      if (problem) mismatches.push(`${job.key}: ${problem}`);
    }
  });
  await Promise.all(workers);
  const launches = [...jobs.keys()].filter((key) => key.startsWith("launch")).length;
  return { launches, saves: jobs.size - launches, mismatches };
}

// --- Main -------------------------------------------------------------------

const routeGraph = await loadGraph("route", "FastTalkerRoute", [
  "INIT Init", "NEXT Next", "CONSTANTS", `    Bug = "none"`,
]);

if (selfCheck) {
  const source = readFileSync(SOURCE, "utf8");
  let missed = 0;
  for (const defect of plantedDefects) {
    if (!source.includes(defect.target)) fail(2, `the planted defect ${defect.name} no longer matches fast_talker.zig`);
    const lab = buildLab(`lab-${defect.name}`, source.replace(defect.target, defect.planted));
    const { checked, mismatches } = routeWalk(routeGraph, lab, false);
    if (mismatches.length === 0) {
      console.error(`MISSED  ${defect.name}: all ${checked} routes matched`);
      missed += 1;
    } else {
      console.log(`caught  ${defect.name}: ${mismatches.length} of ${checked} routes differ, first: ${mismatches[0]}`);
    }
  }
  process.exit(missed === 0 ? 0 : 1);
}

const lab = buildLab("lab", null);
const route = routeWalk(routeGraph, lab, true);
console.log(`route walk: ${route.checked} resolved states, ${route.mismatches.length} mismatches`);

const settingsGraph = await loadGraph("settings", "FastTalkerSettings", [
  "INIT Init", "NEXT Next", "CONSTANTS",
  `    Providers = {"gateway", "codex"}`, `    Entries = {"none", "A", "B"}`, `    MainEfforts = {"high"}`,
  `    Loud = "B"`, "    Faults = TRUE", "    Steers = FALSE", "    MaxSaves = 1", `    Mode = "design"`,
]);
const settings = await settingsWalk(settingsGraph);
for (const line of settings.mismatches.slice(0, 10)) console.error(`  mismatch: ${line}`);
console.log(`settings walk: ${settings.launches} launches and ${settings.saves} saves on ${fxBin()}, ${settings.mismatches.length} mismatches`);

process.exit(route.mismatches.length === 0 && settings.mismatches.length === 0 ? 0 : 1);
