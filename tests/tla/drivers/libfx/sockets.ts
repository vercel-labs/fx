// Runtime driver for libfx's socket rules (the model is tests/tla/libfx/Sockets.tla).
//
// It runs each case on the real artifacts, records what happened as a trace,
// and asks TLC whether each trace is a behavior of the model under the chosen
// config:
//
//   bun tests/tla/drivers/libfx/sockets.ts                       # every case, both configs
//   bun tests/tla/drivers/libfx/sockets.ts --config today         # only the today config
//   bun tests/tla/drivers/libfx/sockets.ts --artifact acp         # only fx acp
//   bun tests/tla/drivers/libfx/sockets.ts --self-check           # planted mutants, design config
//
// Artifacts: native (zig-out/lib/libfx.node through the SDK), wasm
// (zig-out/bin/fx-core.wasm through the SDK), and acp (zig-out/bin/fx acp, the
// full-host control). Build them first:
//
//   zig build && zig build libfx-napi -Dnapi-surface=core && zig build -Dwasm-surface=core
//
// No model calls: each run's model is a fake provider, and the SDK's fetch is
// a fake. FX_SOUND=0 and both AI keys are stripped from every child.
//
// Exit 0 when every verdict matches cases.ts, 1 otherwise, 2 on bad usage.
import { join, resolve } from "node:path";
import { REPO_ROOT, outDir, writeJson } from "../lib/tlc";
import { runAcpCase } from "./acp-run";
import { ACP_CASE_NAMES, EXPECT, MUTANTS, NEEDS, SDK_CASES, missingNeeds } from "./cases";
import { type ConfigName, type Result, type Trace, validate } from "./trace";

type Args = { configs: ConfigName[]; artifacts: string[]; selfCheck: boolean; worktree: string };

function parseArgs(argv: string[]): Args {
  const args: Args = { configs: ["today", "design"], artifacts: ["native", "wasm", "acp"], selfCheck: false, worktree: REPO_ROOT };
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    const value = () => {
      const next = argv[++i];
      if (next === undefined) throw new UsageError(`${arg} needs a value`);
      return next;
    };
    if (arg === "--config") {
      const config = value();
      if (config !== "today" && config !== "design") throw new UsageError("--config is today or design");
      args.configs = [config];
    } else if (arg === "--artifact") {
      const artifact = value();
      if (artifact === "all") args.artifacts = ["native", "wasm", "acp"];
      else if (["native", "wasm", "acp"].includes(artifact)) args.artifacts = [artifact];
      else throw new UsageError("--artifact is native, wasm, acp or all");
    } else if (arg === "--self-check") {
      args.selfCheck = true;
    } else if (arg === "--worktree") {
      args.worktree = resolve(value());
    } else {
      throw new UsageError(`unknown argument ${arg}`);
    }
  }
  return args;
}

class UsageError extends Error {}

// The environment a child gets: the caller's, without either AI key.
function childEnv(): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(process.env)) {
    if (value === undefined || key === "AI_GATEWAY_API_KEY" || key === "AI_GATEWAY_TEST_API_KEY") continue;
    env[key] = value;
  }
  return { ...env, FX_SOUND: "0" };
}

// One SDK case on one artifact. sdk-run.mjs runs under Node, because the
// WebAssembly backend needs JSPI.
async function runSdk(artifact: "native" | "wasm", caseName: string, worktree: string): Promise<{ trace: Trace; evidence: Record<string, unknown> }> {
  const script = join(import.meta.dirname, "sdk-run.mjs");
  const proc = Bun.spawn(["node", "--experimental-wasm-jspi", script, artifact, caseName, worktree], {
    stdout: "pipe",
    stderr: "pipe",
    env: childEnv(),
  });
  const [out, err, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  if (code !== 0) throw new Error(`sdk-run ${artifact} ${caseName} exited ${code}: ${err.slice(-800)}`);
  const parsed = JSON.parse(out.trim().split("\n").pop() ?? "{}");
  return { trace: parsed as Trace, evidence: parsed.evidence };
}

type Run = { artifact: string; name: string; trace: Trace; evidence: Record<string, unknown> };

async function collect(artifacts: string[], worktree: string, names?: string[]): Promise<Run[]> {
  const runs: Run[] = [];
  for (const artifact of artifacts) {
    if (artifact === "acp") {
      for (const name of ACP_CASE_NAMES) {
        if (names && !names.includes(name)) continue;
        const { trace, evidence } = await runAcpCase(name, worktree);
        runs.push({ artifact, name, trace, evidence });
      }
    } else {
      for (const name of SDK_CASES) {
        if (names && !names.includes(name)) continue;
        const { trace, evidence } = await runSdk(artifact as "native" | "wasm", name, worktree);
        runs.push({ artifact, name, trace, evidence });
      }
    }
  }
  return runs;
}

const pad = (value: string, width: number) => value.padEnd(width);

function matches(result: Result, expected: { today: string; design: string; designNames?: string[] }): boolean {
  const want = result.config === "today" ? expected.today : expected.design;
  if (result.verdict !== want) return false;
  if (want === "REJECTED" && result.config === "design") {
    return (expected.designNames ?? []).every((name) => result.violated.includes(name));
  }
  return true;
}

async function main() {
  const args = parseArgs(process.argv.slice(2));
  const root = outDir("libfx-sockets");
  console.log(`output: ${root}`);
  const runs = await collect(args.artifacts, args.worktree);
  for (const run of runs) writeJson(join(root, `${run.artifact}-${run.name}.json`), { trace: run.trace, evidence: run.evidence });
  let failures = 0;
  const rows: string[] = [];
  rows.push(`${pad("artifact", 8)} ${pad("case", 28)} ${pad("config", 7)} ${pad("verdict", 9)} ${pad("violated", 26)} ${pad("expected", 9)} status`);
  const results: Array<Record<string, unknown>> = [];
  for (const run of runs) {
    // A case must make its call, and fx must answer it, before its trace is checked.
    const missing = missingNeeds(run.trace, NEEDS[run.name] ?? []);
    if (missing.length) console.log(`${run.artifact} ${run.name}: the trace lacks ${missing.join(", ")}`);
    for (const config of args.configs) {
      const result = await validate(run.trace, config, join(root, `${run.artifact}-${run.name}-${config}`));
      const expected = EXPECT[run.name]!;
      const ok = missing.length === 0 && matches(result, expected);
      if (!ok) failures += 1;
      const shown = config === "today" ? expected.today : expected.design;
      const status = ok ? "ok" : missing.length ? "FAIL (no call)" : "FAIL";
      rows.push(`${pad(run.artifact, 8)} ${pad(run.name, 28)} ${pad(config, 7)} ${pad(result.verdict, 9)} ${pad(result.violated.join(",") || "-", 26)} ${pad(shown, 9)} ${status}`);
      results.push({ artifact: run.artifact, case: run.name, config, verdict: result.verdict, violated: result.violated, expected: shown, missing, ok, evidence: run.evidence });
    }
  }
  console.log(rows.join("\n"));

  if (args.selfCheck) {
    const bases = [...new Set(MUTANTS.map((mutant) => mutant.base))];
    const baseRuns = await collect(["native", "acp"], args.worktree, bases);
    const mutantRows: string[] = [];
    mutantRows.push(`${pad("mutant", 28)} ${pad("base", 22)} ${pad("verdict", 9)} ${pad("violated", 26)} ${pad("must name", 22)} status`);
    for (const mutant of MUTANTS) {
      const base = baseRuns.find((run) => run.name === mutant.base && (run.artifact === "native" || run.artifact === "acp"));
      if (!base) throw new Error(`no base run for ${mutant.base}`);
      const { ops, trace } = mutant.apply([...base.trace.ops], { ...base.trace, label: `${base.trace.label}+${mutant.id}` });
      const mutated: Trace = { ...trace, ops };
      const result = await validate(mutated, "design", join(root, `mutant-${mutant.id}`));
      const ok = result.verdict === "REJECTED" && mutant.expect.some((name) => result.violated.includes(name));
      if (!ok) failures += 1;
      mutantRows.push(`${pad(mutant.id, 28)} ${pad(mutant.base, 22)} ${pad(result.verdict, 9)} ${pad(result.violated.join(",") || "-", 26)} ${pad(mutant.expect.join("|"), 22)} ${ok ? "ok" : "FAIL"}`);
      results.push({ mutant: mutant.id, base: mutant.base, verdict: result.verdict, violated: result.violated, expected: mutant.expect, ok });
    }
    console.log(mutantRows.join("\n"));
  }

  writeJson(join(root, "summary.json"), { failures, results });
  console.log(failures === 0 ? "ALL MATCH" : `${failures} MISMATCH(ES)`);
  return failures === 0 ? 0 : 1;
}

try {
  process.exitCode = await main();
} catch (error) {
  if (error instanceof UsageError) {
    console.error(error.message);
    process.exitCode = 2;
  } else {
    throw error;
  }
}
