// Model gate for the fx-layer MCP models: each model's smoke config
// (safety and liveness), its stress config, every planted bug, the stated
// properties the code is expected to break (findings), and repair witnesses.
//
// Verdicts, as tests/tla/mcp/run.py gives them:
//   PASS     exit 0, the completed marker, an empty queue
//   CAUGHT   a planted bug: exit 12 naming its invariant, or exit 13 for its property
//   FINDING  a findings config: exit 12 naming the stated invariant (13 for a property)
// Anything else is FAIL. Usage: bun model.ts OUTPUT_DIR [--model NAME | --model -NAME]
// (one model alone, or every model but one).
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { configWith, runTlc, sha256, sha256Text, tlaDir, tools, type TlcRun } from "./tlc";

interface Mutant { description: string; old: string; new: string; invariant?: string; property?: string; config?: string }
interface Entry {
  module: string; smoke: string; stress?: string;
  stressParts?: Record<string, string>;
  findings: { config: string; invariant?: string; property?: string; only?: boolean }[];
  repair: string[];
}
export interface GateResult {
  module: string; label: string; kind: "smoke" | "stress" | "mutant" | "finding" | "repair";
  verdict: "PASS" | "CAUGHT" | "FINDING" | "FAIL"; expected?: string; description?: string;
  exit: number; seconds: number; generated?: number; distinct?: number; queued?: number; log: string;
  modelSha256: string; configSha256: string;
}

const catalog = () => JSON.parse(readFileSync(join(tlaDir, "catalog.json"), "utf8")) as Entry[];

// The longest run, SignIn's stress config, checks the same 27.7M states each
// time but took from 11 to more than 20 minutes on different CI runners.
const TLC_CONFIG_TIMEOUT_MS = 30 * 60_000;

function verdictOf(run: TlcRun, expect?: { invariant?: string; property?: string }): "PASS" | "CAUGHT" | "FAIL" {
  if (!expect) return run.exit === 0 && run.completed && run.queued === 0 ? "PASS" : "FAIL";
  if (expect.invariant) return run.exit === 12 && run.violated === expect.invariant ? "CAUGHT" : "FAIL";
  if (run.action !== undefined) return run.exit === 13 && run.action === expect.property ? "CAUGHT" : "FAIL";
  return run.exit === 13 && run.temporal && run.violated === undefined ? "CAUGHT" : "FAIL";
}

// `only` is one module's name, `-NAME` for every module but that one, or
// `NAME:PART` to run one stress partition from `stressParts` (the first key
// also runs that module's smoke, mutants, findings, and repair so every config
// runs once across the partitions). A name or part not in the catalog fails.
export async function runModels(outDir: string, only?: string): Promise<GateResult[]> {
  let targetName: string | undefined;
  let exclude = false;
  let stressPart: string | undefined;
  if (only !== undefined) {
    if (only.startsWith("-")) {
      exclude = true;
      targetName = only.slice(1);
    } else if (only.includes(":")) {
      const [name, part, ...rest] = only.split(":");
      if (!name || !part || rest.length > 0) throw new Error(`Invalid model filter '${only}'`);
      targetName = name;
      stressPart = part;
    } else {
      targetName = only;
    }
    const entries = catalog();
    const matched = entries.find((entry) => entry.module === targetName);
    if (!matched) {
      throw new Error(`No model named '${targetName}' in catalog.json. Models: ${entries.map((entry) => entry.module).join(", ")}`);
    }
    if (stressPart !== undefined) {
      const parts = matched.stressParts ?? {};
      if (!(stressPart in parts)) {
        throw new Error(`No stress part '${stressPart}' for ${targetName} in catalog.json. Parts: ${Object.keys(parts).join(", ") || "(none)"}`);
      }
    }
  }
  mkdirSync(outDir, { recursive: true, mode: 0o700 });
  const { java, jar, jarSha256 } = tools();
  const results: GateResult[] = [];
  const save = () => writeFileSync(join(outDir, "gate.json"), JSON.stringify({ java, jar, jarSha256, results }, null, 2));
  for (const entry of catalog()) {
    if (targetName !== undefined && (exclude ? entry.module === targetName : entry.module !== targetName)) continue;
    const partKeys = Object.keys(entry.stressParts ?? {});
    const stressOnly = stressPart !== undefined && partKeys[0] !== stressPart;
    const model = join(tlaDir, `${entry.module}.tla`);
    const record = (kind: GateResult["kind"], run: TlcRun, verdict: GateResult["verdict"], cfgText: string, extra: Partial<GateResult> = {}) => {
      const r: GateResult = {
        module: entry.module, label: run.label, kind, verdict, exit: run.exit, seconds: run.seconds,
        generated: run.generated, distinct: run.distinct, queued: run.queued, log: run.log,
        modelSha256: sha256(model), configSha256: sha256Text(cfgText), ...extra,
      };
      results.push(r);
      save();
      console.log(`${r.verdict.padEnd(8)} ${entry.module.padEnd(19)} ${r.label.padEnd(44)} exit=${r.exit} distinct=${r.distinct ?? "-"} ${r.expected ?? ""}`);
      return r;
    };
    const stressCfg = stressPart !== undefined ? entry.stressParts![stressPart] : entry.stress;
    const stressLabel = stressPart !== undefined ? `${entry.module}-stress-${stressPart}` : `${entry.module}-stress`;
    const baseConfigs: readonly [kind: "smoke" | "stress", cfg: string | undefined, label: string][] = stressOnly
      ? [["stress", stressCfg, stressLabel]]
      : [["smoke", entry.smoke, `${entry.module}-smoke`], ["stress", stressCfg, stressLabel]];
    for (const [kind, cfg, label] of baseConfigs) {
      if (!cfg) continue;
      const cfgText = readFileSync(join(tlaDir, cfg), "utf8");
      const run = await runTlc({ outDir, label, module: entry.module, cfgText, timeoutMs: TLC_CONFIG_TIMEOUT_MS });
      record(kind, run, verdictOf(run), cfgText);
    }
    if (stressOnly) continue;
    const mutants = JSON.parse(readFileSync(join(tlaDir, `${entry.module}.mutants.json`), "utf8")) as Mutant[];
    const source = readFileSync(model, "utf8");
    for (const [index, m] of mutants.entries()) {
      const count = source.split(m.old).length - 1;
      const label = `${entry.module}-mutant-${index + 1}`;
      if (count !== 1) throw new Error(`${label}: 'old' matches ${count} times, needs exactly 1`);
      const base = readFileSync(join(tlaDir, m.config ?? entry.smoke), "utf8");
      const cfgText = m.property ? configWith(base, { onlyProperty: m.property }) : configWith(base, { onlyProperty: "" });
      const run = await runTlc({ outDir, label, module: entry.module, cfgText, files: { [`${entry.module}.tla`]: source.replace(m.old, m.new) } });
      record("mutant", run, verdictOf(run, m), cfgText, { expected: m.invariant ?? m.property, description: m.description });
    }
    for (const [index, f] of entry.findings.entries()) {
      const base = readFileSync(join(tlaDir, f.config), "utf8");
      const cfgText = f.only && f.invariant ? configWith(base, { invariants: [f.invariant] }) : base;
      const run = await runTlc({ outDir, label: `${entry.module}-finding-${index + 1}`, module: entry.module, cfgText });
      const v = verdictOf(run, f);
      record("finding", run, v === "CAUGHT" ? "FINDING" : "FAIL", cfgText, { expected: f.invariant ?? f.property });
    }
    for (const cfg of entry.repair) {
      const cfgText = readFileSync(join(tlaDir, cfg), "utf8");
      const run = await runTlc({ outDir, label: `${entry.module}-repair-${cfg.split(".")[1]}`, module: entry.module, cfgText });
      record("repair", run, verdictOf(run), cfgText);
    }
  }
  return results;
}

if (import.meta.main) {
  const out = process.argv[2];
  const usage = "Usage: bun model.ts NEW_OUTPUT_DIRECTORY [--model NAME | --model -NAME]";
  if (!out) throw new Error(usage);
  const at = process.argv.indexOf("--model");
  if (at > 0 && !process.argv[at + 1]) throw new Error(usage);
  const results = await runModels(resolve(out), at > 0 ? process.argv[at + 1] : undefined);
  const failed = results.filter((r) => r.verdict === "FAIL");
  console.log(`${results.length} runs, ${failed.length} failed`);
  process.exitCode = failed.length ? 1 : 0;
}
