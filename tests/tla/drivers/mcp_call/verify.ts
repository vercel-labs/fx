// `bun run verify` from tests/tla/mcp_call/: the one gate for the `fx mcp
// call` bridge design. In order, and every step must pass:
//
//   1. the pinned TLC and the Java that runs it;
//   2. TLC on McpCall.tla: MCMcpCall.cfg (every safety law, every fault),
//      MCQueue.cfg (two requests waiting at once), MCSessions.cfg (commands
//      in two sessions), and MCContext.cfg (context requests in two
//      sessions), which also write their state graphs, and MCDrained.cfg
//      (the liveness law);
//   3. the core's own tests, `zig test src/core/tool_bridge/core.zig`;
//   4. the harness, built from the real src/core/tool_bridge/core.zig;
//   5. spec to code: every distinct transition of the four graphs replayed
//      against the real core;
//   6. code to spec: scripted and random traces with faults, checked by TLC;
//   7. every planted bug in the spec caught by its property;
//   8. every planted bug in the code caught in both directions;
//   9. traceability: DESIGN.md accounts for every question, rule, and law,
//      and rejects designs that drop one.
//
// The binary stage in design/FINISH.md (D1) is still open, so nothing here runs
// the fx binary yet.
//
// With no arguments, runs all nine steps as above. Options run a subset for
// parallel CI jobs or focused local checks:
//
//   --step <list>        comma-separated or repeated: model, core-tests,
//                        spec-to-code, code-to-spec, spec-mutations,
//                        code-mutations, traceability
//   --config <list>      filter model / spec-to-code configs
//   --graphs-dir <dir>   write (model) or read (spec-to-code, code-mutations)
//                        deduplicated graph plans (<dir>/<name>/graph.plan.json.gz)
//   --shard <k>/<n>      1-based shard for spec-mutations or code-mutations
//   --mutations <list>   specific mutation IDs (e.g. S1,S2 or C1,C2)
//
// Settings: FX_MCP_CALL_SEED (default 20261029), FX_MCP_CALL_TRACES (random
// traces, default 300), FX_TLA_OUT (where the report goes).
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { REPO_ROOT, outDir, writeJson } from "../lib/tlc.ts";
import { codeToSpec } from "./code-to-spec.ts";
import { CORE_SOURCE, MODEL_DIR, PINNED_TLC_VERSION, SPEC_DIR, buildHarness, checkTlc, limitsOf, pinnedToolchain, specFiles } from "./lib.ts";
import { codeMutations, specMutations, type Graph, type MutationFilter } from "./mutations.ts";
import { exportGraphPlan, specToCode } from "./spec-to-code.ts";
import { checkTraceability } from "./traceability.ts";

const ALL_STEPS = ["model", "core-tests", "spec-to-code", "code-to-spec", "spec-mutations", "code-mutations", "traceability"] as const;
type StepName = (typeof ALL_STEPS)[number];

type ConfigSpec = { name: string; dir: string; hasGraph: boolean; extraArgs: string[] };
const ALL_CONFIGS: readonly ConfigSpec[] = [
  { name: "MCMcpCall.cfg", dir: "model", hasGraph: true, extraArgs: [] },
  { name: "MCQueue.cfg", dir: "queue", hasGraph: true, extraArgs: [] },
  { name: "MCSessions.cfg", dir: "sessions", hasGraph: true, extraArgs: [] },
  { name: "MCDrained.cfg", dir: "drained", hasGraph: false, extraArgs: ["-lncheck", "final"] },
  { name: "MCContext.cfg", dir: "context", hasGraph: true, extraArgs: [] },
];

type Options = {
  steps: StepName[];
  configs: string[];
  graphsDir: string | null;
  shard: { index: number; total: number } | null;
  mutationIds: string[];
};

function parseArgs(argv: string[]): Options {
  const steps: StepName[] = [];
  const configs: string[] = [];
  const mutationIds: string[] = [];
  let graphsDir: string | null = null;
  let shard: { index: number; total: number } | null = null;

  const takeValue = (i: number, flag: string): string => {
    const val = argv[i + 1];
    if (val === undefined || val.startsWith("--")) {
      throw new Error(`${flag} requires a value`);
    }
    return val;
  };
  const splitList = (raw: string): string[] => raw.split(",").map((s) => s.trim()).filter(Boolean);

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "--step") {
      for (const name of splitList(takeValue(i, arg))) {
        if (!(ALL_STEPS as readonly string[]).includes(name)) {
          throw new Error(`unknown --step '${name}'; expected one of ${ALL_STEPS.join(", ")}`);
        }
        if (!steps.includes(name as StepName)) steps.push(name as StepName);
      }
      i += 1;
    } else if (arg === "--config") {
      for (const name of splitList(takeValue(i, arg))) {
        if (!ALL_CONFIGS.some((c) => c.name === name)) {
          throw new Error(`unknown --config '${name}'; expected one of ${ALL_CONFIGS.map((c) => c.name).join(", ")}`);
        }
        if (!configs.includes(name)) configs.push(name);
      }
      i += 1;
    } else if (arg === "--graphs-dir") {
      graphsDir = resolve(takeValue(i, arg));
      i += 1;
    } else if (arg === "--shard") {
      const raw = takeValue(i, arg);
      const m = /^(\d+)\/(\d+)$/.exec(raw);
      if (!m) throw new Error(`--shard '${raw}' must look like <k>/<n> (1-based)`);
      const index = Number(m[1]);
      const total = Number(m[2]);
      if (!Number.isInteger(index) || !Number.isInteger(total) || total < 1 || index < 1 || index > total) {
        throw new Error(`--shard '${raw}' out of range`);
      }
      shard = { index, total };
      i += 1;
    } else if (arg === "--mutations") {
      for (const id of splitList(takeValue(i, arg))) {
        if (!mutationIds.includes(id)) mutationIds.push(id);
      }
      i += 1;
    } else {
      throw new Error(`unknown argument '${arg}'`);
    }
  }

  const chosenSteps = steps.length > 0 ? steps : [...ALL_STEPS];
  if (shard && !chosenSteps.includes("spec-mutations") && !chosenSteps.includes("code-mutations")) {
    throw new Error("--shard applies only to --step spec-mutations or --step code-mutations");
  }
  return { steps: chosenSteps, configs, graphsDir, shard, mutationIds };
}

let options: Options;
try {
  options = parseArgs(process.argv.slice(2));
} catch (error) {
  console.error(`verify: ${(error as Error).message}`);
  process.exit(2);
}

const seed = Number(process.env.FX_MCP_CALL_SEED ?? "20261029");
const randomTraces = Number(process.env.FX_MCP_CALL_TRACES ?? "300");
// TLC's distinct-state count does not depend on the worker count.
const workers = ["-workers", "auto"];
const out = outDir("mcp-call");
const report: Record<string, unknown> = { started: new Date().toISOString(), seed, randomTraces, out, options };
const failures: string[] = [];
const started = performance.now();
const elapsed = (from: number) => `${((performance.now() - from) / 1000).toFixed(1)} s`;

function stage(name: string, ok: boolean, summary: string) {
  console.log(`${ok ? "PASS" : "FAIL"} ${name}: ${summary}`);
  if (!ok) failures.push(name);
}

/// TLC's final counts: "N states generated, M distinct states found, 0 states left on queue."
function finalCounts(output: string) {
  const match = /^(\d+) states generated, (\d+) distinct states found, (\d+) states left on queue\.$/m.exec(output);
  return { generated: Number(match?.[1] ?? NaN), distinct: Number(match?.[2] ?? NaN), left: Number(match?.[3] ?? NaN) };
}

const hasStep = (step: StepName) => options.steps.includes(step);

function graphPathFor(cfg: ConfigSpec): string {
  const root = options.graphsDir ?? out;
  const planPath = join(root, cfg.dir, "graph.plan.json.gz");
  if (existsSync(planPath)) return planPath;
  return join(root, cfg.dir, "graph.dot");
}

function graphFor(cfg: ConfigSpec): Graph {
  return {
    name: cfg.name,
    path: graphPathFor(cfg),
    limits: limitsOf(readFileSync(join(SPEC_DIR, cfg.name), "utf8")),
  };
}

try {
  const needsTlc = hasStep("model") || hasStep("code-to-spec") || hasStep("spec-mutations") || hasStep("code-mutations");
  if (needsTlc) {
    const toolchain = pinnedToolchain();
    report.toolchain = toolchain;
    stage("toolchain", true, `tla2tools.jar sha256 ${toolchain.jarSha256.slice(0, 12)}, ${toolchain.javaVersion}`);
  }

  let at = performance.now();
  if (hasStep("model")) {
    const selectedConfigs = options.configs.length > 0
      ? ALL_CONFIGS.filter((c) => options.configs.includes(c.name))
      : ALL_CONFIGS;
    const models: Record<string, unknown> = {};
    for (const config of selectedConfigs) {
      const args = config.hasGraph
        ? ["-dump", "dot,actionlabels", join(out, config.dir, "graph")]
        : config.extraArgs;
      const model = await checkTlc(join(out, config.dir), "McpCall", config.name, specFiles(), [...workers, ...args]);
      const counts = finalCounts(model.output);
      models[config.name] = { verdict: model.verdict, property: model.property, ...counts, depth: model.depth, durationMs: model.durationMs, tlcVersion: model.tlcVersion };
      const ok = model.verdict === "pass" && model.tlcVersion === PINNED_TLC_VERSION && counts.left === 0;
      stage(`model check ${config.name}`, ok,
        `${model.verdict}${model.property ? ` (${model.property})` : ""}, ${counts.distinct} distinct of ${counts.generated} generated states, depth ${model.depth}, ${model.durationMs} ms, ${model.tlcVersion}`);
      if (ok && config.hasGraph && options.graphsDir) {
        at = performance.now();
        const dotPath = join(out, config.dir, "graph.dot");
        const planPath = join(options.graphsDir, config.dir, "graph.plan.json.gz");
        const exported = await exportGraphPlan(dotPath, planPath);
        rmSync(dotPath, { force: true });
        stage(`export graph ${config.name}`, true,
          `${exported.transitions} distinct transitions (${exported.coreStates} core states) written to ${planPath} (${(exported.bytes / (1024 * 1024)).toFixed(2)} MiB) in ${elapsed(at)}`);
      }
    }
    report.model = models;
  }

  if (hasStep("core-tests")) {
    at = performance.now();
    const tests = Bun.spawnSync(["zig", "test", CORE_SOURCE, "--cache-dir", join(REPO_ROOT, ".zig-cache")], { cwd: REPO_ROOT, stdout: "pipe", stderr: "pipe" });
    const testOutput = `${tests.stdout.toString()}${tests.stderr.toString()}`;
    const passed = /All (\d+) tests passed\./.exec(testOutput)?.[1];
    report.coreTests = { exitCode: tests.exitCode, passed: passed ? Number(passed) : null };
    stage("core tests", tests.exitCode === 0 && passed !== undefined, tests.exitCode === 0 ? `${passed} tests passed in ${elapsed(at)}` : testOutput.slice(-2000));
  }

  let bin: string | null = null;
  if (hasStep("spec-to-code") || hasStep("code-to-spec")) {
    at = performance.now();
    bin = buildHarness(join(out, "harness"));
    stage("harness", true, `built from src/core/tool_bridge/core.zig in ${elapsed(at)}`);
  }

  if (hasStep("spec-to-code")) {
    const graphConfigs = ALL_CONFIGS.filter((c) => c.hasGraph);
    const selectedConfigs = options.configs.length > 0
      ? options.configs.map((name) => {
          const found = graphConfigs.find((c) => c.name === name);
          if (!found) throw new Error(`config '${name}' has no state graph for spec-to-code`);
          return found;
        })
      : graphConfigs;
    const sweeps: Record<string, unknown> = {};
    for (const cfg of selectedConfigs) {
      const graph = graphFor(cfg);
      at = performance.now();
      const sweep = await specToCode(bin!, graph.path, graph.limits);
      sweeps[graph.name] = sweep;
      stage(`spec to code ${graph.name}`, sweep.failure === null,
        sweep.failure
          ? `the core left the model after ${sweep.failure.path.join(" > ")}: expected ${sweep.failure.expected}, shown ${sweep.failure.shown}`
          : `${sweep.transitions} of ${sweep.transitions} distinct transitions (from ${sweep.edges} graph edges over ${sweep.states} states, ${sweep.coreStates} core states), ${sweep.steps} steps, ${sweep.crashes} crashes, ${elapsed(at)}`);
    }
    report.specToCode = sweeps;
  }

  if (hasStep("code-to-spec")) {
    at = performance.now();
    const traces = await codeToSpec({ bin: bin!, dir: join(out, "code-to-spec"), seed, randomTraces, maxLength: 40 });
    report.codeToSpec = { traces: traces.traces, steps: traces.steps, crashes: traces.crashes, tracesPath: traces.tracesPath, verdict: traces.tlc.verdict, property: traces.tlc.property, ...finalCounts(traces.tlc.output), durationMs: traces.tlc.durationMs };
    stage("code to spec", traces.tlc.verdict === "pass",
      `${traces.traces} traces, ${traces.steps} steps, ${traces.crashes} crashes, TLC ${traces.tlc.verdict}${traces.tlc.property ? ` (${traces.tlc.property})` : ""}, ${finalCounts(traces.tlc.output).distinct} distinct states, ${elapsed(at)}`);
  }

  const mutationFilter: MutationFilter | undefined =
    options.mutationIds.length > 0 || options.shard
      ? { ids: options.mutationIds.length > 0 ? options.mutationIds : undefined, shard: options.shard ?? undefined }
      : undefined;

  if (hasStep("spec-mutations")) {
    at = performance.now();
    const specBugs = await specMutations(join(out, "spec-mutations"), workers, mutationFilter);
    report.specMutations = specBugs;
    for (const bug of specBugs) console.log(`  ${bug.caught ? "caught" : "MISSED"} ${bug.id} by ${bug.expect} on ${bug.detail.cfg}: alone ${bug.detail.alone}, full ${bug.detail.full}`);
    stage("spec mutations", specBugs.every((bug) => bug.caught), `${specBugs.filter((bug) => bug.caught).length} of ${specBugs.length} caught, ${elapsed(at)}`);
  }

  if (hasStep("code-mutations")) {
    at = performance.now();
    // The small graphs first, by size: the queue's, the sessions', then the context requests', so a bug one of them shows is found without a sweep of a larger one.
    const graphOrder = ["MCQueue.cfg", "MCSessions.cfg", "MCContext.cfg", "MCMcpCall.cfg"].map((name) =>
      graphFor(ALL_CONFIGS.find((c) => c.name === name)!),
    );
    const codeBugs = await codeMutations(join(out, "code-mutations"), graphOrder, seed, Math.min(randomTraces, 150), mutationFilter);
    report.codeMutations = codeBugs;
    for (const bug of codeBugs) console.log(`  ${bug.caught ? "caught" : "MISSED"} ${bug.id} by ${bug.expect}: alone ${bug.detail.alone}, full ${bug.detail.full}; spec to code ${bug.detail.specToCode}`);
    stage("code mutations", codeBugs.every((bug) => bug.caught), `${codeBugs.filter((bug) => bug.caught).length} of ${codeBugs.length} caught, ${elapsed(at)}`);
  }

  if (hasStep("traceability")) {
    const trace = checkTraceability();
    report.traceability = trace;
    for (const problem of trace.problems) console.log(`  ${problem}`);
    // The check itself must reject a design that drops a rule, names a check
    // that does not exist, or leaves a question unanswered.
    const design = readFileSync(join(MODEL_DIR, "design", "DESIGN.md"), "utf8");
    const broken = [
      ["a missing rule row", design.replace(/^\| R6 \|.*\n/m, "")],
      ["an invariant that does not exist", design.replace("`inv:LiveWorkHasOwner`", "`inv:LiveWorkHasOwners`")],
      ["an unanswered question", design.replace(/^- Q12:.*\n/m, "")],
      ["a law without a planted bug", design.replace(/^(\| L5 \|.*?), `mutation:S15`, `mutation:C14`/m, "$1")],
    ] as const;
    const rejected = broken.filter(([, text]) => {
      const path = join(out, "traceability", "DESIGN.md");
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, text);
      return text !== design && checkTraceability(path).problems.length > 0;
    });
    report.traceabilitySelfCheck = rejected.map(([name]) => name);
    stage("traceability", trace.problems.length === 0 && rejected.length === broken.length,
      `${trace.questions} questions, ${trace.rules} rules, ${trace.laws} laws, ${trace.entries} enforcement entries, ${trace.problems.length} problems; rejects ${rejected.length} of ${broken.length} broken designs`);
  }
} catch (error) {
  failures.push("verify");
  console.error(`FAIL verify: ${(error as Error).message}`);
  report.error = (error as Error).stack;
}

report.failures = failures;
report.durationMs = Math.round(performance.now() - started);
writeJson(join(out, "report.json"), report);
console.log(`${failures.length === 0 ? "verify passed" : `verify failed: ${failures.join(", ")}`} in ${elapsed(started)}; report ${join(out, "report.json")}`);
process.exitCode = failures.length === 0 ? 0 : 1;
