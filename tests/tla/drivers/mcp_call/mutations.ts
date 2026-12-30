// Proves no check is vacuous. Each planted bug in mutations.json breaks one
// guard, in the spec or in the code, and must make its named property fail.
//
// A spec bug is checked twice, on its config (MCMcpCall.cfg unless it names
// MCQueue.cfg, MCDrained.cfg, or MCContext.cfg): TLC on the mutated model with only the named
// property, which must report exactly that property violated, and with the
// whole config, which must fail. A code bug is planted in a copy of
// src/core/tool_bridge/core.zig, the harness is rebuilt from the copy, and
// both directions run: a spec-to-code sweep of the model graphs must find the
// core leaving the model, and the code-to-spec traces must violate the named
// property alone and fail the full trace check.
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { codeToSpec } from "./code-to-spec.ts";
import { CORE_SOURCE, MODEL_DIR, SPEC_DIR, buildHarness, checkTlc, configNames, plant, singleConfig, specFiles, type Limits } from "./lib.ts";
import { specToCode } from "./spec-to-code.ts";

type Mutation = { id: string; breaks: string; find: string; replace: string; expect: string; cfg?: string };
export const mutations = JSON.parse(readFileSync(join(MODEL_DIR, "mutations.json"), "utf8")) as { spec: Mutation[]; code: Mutation[] };

/// A state graph TLC wrote, and the limits of the config that wrote it.
export type Graph = { name: string; path: string; limits: Limits };

export type MutationResult = {
  id: string;
  breaks: string;
  expect: string;
  caught: boolean;
  detail: Record<string, string | number | null>;
};

export type MutationFilter = {
  ids?: string[];
  shard?: { index: number; total: number };
};

function selectMutations(kind: "spec" | "code", list: Mutation[], filter?: MutationFilter): Mutation[] {
  let chosen = list;
  if (filter?.ids && filter.ids.length > 0) {
    const known = new Set(list.map((m) => m.id));
    const unknown = filter.ids.filter((id) => !known.has(id));
    if (unknown.length > 0) {
      throw new Error(`unknown ${kind} mutation id(s): ${unknown.join(", ")}`);
    }
    const wanted = new Set(filter.ids);
    chosen = chosen.filter((m) => wanted.has(m.id));
  }
  if (filter?.shard) {
    const { index, total } = filter.shard;
    chosen = chosen.filter((_, i) => i % total === index - 1);
  }
  if (chosen.length === 0) {
    throw new Error(`no ${kind} mutations selected`);
  }
  return chosen;
}

export async function specMutations(dir: string, workers: string[], filter?: MutationFilter): Promise<MutationResult[]> {
  const spec = readFileSync(join(SPEC_DIR, "McpCall.tla"), "utf8");
  const selected = selectMutations("spec", mutations.spec, filter);
  const results: MutationResult[] = [];
  for (const mutation of selected) {
    const cfgName = mutation.cfg ?? "MCMcpCall.cfg";
    const baseCfg = readFileSync(join(SPEC_DIR, cfgName), "utf8");
    const { invariants } = configNames(baseCfg);
    const mutated = plant(spec, mutation.find, mutation.replace, mutation.id);
    const files = specFiles(mutated);
    const single = await checkTlc(join(dir, mutation.id, "single"), "McpCall", "Single.cfg", {
      ...files,
      "Single.cfg": singleConfig(mutation.expect, "Spec", invariants, baseCfg),
    }, workers);
    const full = await checkTlc(join(dir, mutation.id, "full"), "McpCall", cfgName, files, workers);
    results.push({
      id: mutation.id,
      breaks: mutation.breaks,
      expect: mutation.expect,
      caught: single.verdict === "violated" && single.property === mutation.expect && full.verdict === "violated",
      detail: { cfg: cfgName, alone: single.property ?? single.verdict, full: full.property ?? full.verdict, states: single.distinctStates },
    });
  }
  return results;
}

export async function codeMutations(dir: string, graphs: Graph[], seed: number, randomTraces: number, filter?: MutationFilter): Promise<MutationResult[]> {
  const core = readFileSync(CORE_SOURCE, "utf8");
  const traceCfg = readFileSync(join(SPEC_DIR, "TraceMcpCall.cfg"), "utf8");
  const { invariants } = configNames(traceCfg);
  const selected = selectMutations("code", mutations.code, filter);
  const results: MutationResult[] = [];
  for (const mutation of selected) {
    const work = join(dir, mutation.id);
    mkdirSync(work, { recursive: true });
    const source = join(work, "core.zig");
    writeFileSync(source, plant(core, mutation.find, mutation.replace, mutation.id));
    const bin = buildHarness(work, source);
    // The graphs in order; the first that finds the core leaving the model ends the sweep.
    let found: string | null = null;
    for (const graph of graphs) {
      const sweep = await specToCode(bin, graph.path, graph.limits);
      if (sweep.failure) {
        found = `${graph.name}: left the model after ${sweep.failure.path.slice(-3).join(" > ")}`;
        break;
      }
    }
    const alone = await codeToSpec({
      bin, dir: join(work, "alone"), seed, randomTraces, maxLength: 40,
      cfgName: "Single.cfg", cfgText: singleConfig(mutation.expect, "TraceSpec", invariants, traceCfg),
    });
    const full = await codeToSpec({ bin, dir: join(work, "full"), seed, randomTraces, maxLength: 40 });
    results.push({
      id: mutation.id,
      breaks: mutation.breaks,
      expect: mutation.expect,
      caught: found !== null && alone.tlc.verdict === "violated" && alone.tlc.property === mutation.expect && full.tlc.verdict === "violated",
      detail: {
        specToCode: found ?? "not detected",
        alone: alone.tlc.property ?? alone.tlc.verdict,
        full: full.tlc.property ?? full.tlc.verdict,
      },
    });
  }
  return results;
}
