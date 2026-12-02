// Trace validation for libfx's socket rules. One observed run becomes the
// generated SocketsObs module, and TLC replays it through SocketsTrace.tla,
// which EXTENDS Sockets.tla. The verdict is one of:
//
//   ACCEPTED  every observation replayed and no property named by the config failed.
//   REJECTED  a property failed (named), or the observations are not a
//             behavior of the model's structure (firstDivergence says where).
//   TOOL_ERROR TLC did not run to a verdict.
//
// Two configs. "design" checks every rule. "today" checks every rule except
// AskWithoutPolicy, which sockets-today.cfg says the code breaks by design; a
// today trace is judged on what else it shows.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { runTlc, sha256Text, writeJson } from "../lib/tlc";

export type Op = {
  op: "register" | "policy" | "provider" | "call" | "ask" | "answer" | "run" | "error" | "poweroff";
  name?: string;
  id?: number;
  ans?: string;
  ekind?: string;
  eby?: string;
  offered?: string[];
};

export type Trace = {
  label: string;
  isSdk: boolean;
  names: string[];
  providers: string[];
  ops: Op[];
};

export type ConfigName = "today" | "design";

const RULES = [
  "TypeOK",
  "EmptyAtStart",
  "OnlyHostTools",
  "AskWithoutPolicy",
  "SdkAnswersYes",
  "ProviderToolsOffUntilOn",
  "NoOwnEffects",
  "PowerOffStops",
  "UnregisteredNeverRuns",
  "UnregisteredEndsInError",
];

// The config's invariants. The design checks all of them. The today config
// leaves out AskWithoutPolicy: sockets-today.cfg says the code breaks it, so
// a today trace is not rejected for that, and the design config names it.
const INVARIANTS: Record<ConfigName, string[]> = {
  design: [...RULES, "NotDone"],
  today: [...RULES.filter((rule) => rule !== "AskWithoutPolicy"), "NotDone"],
};

const tla = (value: string) => JSON.stringify(value);
const set = (values: string[]) => `{${[...new Set(values)].map(tla).join(", ")}}`;
const bool = (value: boolean) => (value ? "TRUE" : "FALSE");

export function obsModule(trace: Trace): string {
  const calls = trace.ops.filter((op) => op.op === "call").length;
  const record = (op: Op) => {
    const offered = set(op.offered ?? []);
    return `[op |-> ${tla(op.op)}, name |-> ${tla(op.name ?? "")}, id |-> ${op.id ?? 0}, ans |-> ${tla(op.ans ?? "")}, ekind |-> ${tla(op.ekind ?? "")}, eby |-> ${tla(op.eby ?? "")}, offered |-> ${offered}]`;
  };
  return [
    "--------------------- MODULE SocketsObs ---------------------",
    `(* Generated from one observed run of ${trace.label.replaceAll("*", "")}. *)`,
    `TIsSdk == ${bool(trace.isSdk)}`,
    `TMaxCalls == ${Math.max(1, calls)}`,
    `TNames == ${set(trace.names)}`,
    `TProviders == ${set(trace.providers)}`,
    "TraceLog == <<",
    trace.ops.map((op) => `  ${record(op)}`).join(",\n"),
    ">>",
    "=============================================================================",
    "",
  ].join("\n");
}

function traceCfg(config: ConfigName): string {
  return [
    "CONSTANTS",
    "    MaxCalls <- TMaxCalls",
    "    Names <- TNames",
    "    Providers <- TProviders",
    "    Mode = \"ask\"",
    "    SdkAnswer = \"yes\"",
    "    Bug = \"none\"",
    "INIT TraceInit",
    "NEXT TraceNext",
    "INVARIANTS",
    ...INVARIANTS[config].map((name) => `    ${name}`),
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
}

export type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";

export type Result = {
  label: string;
  config: ConfigName;
  verdict: Verdict;
  violated: string[];
  matched: number;
  length: number;
  firstDivergence: { step: number; op: Op | null } | null;
  tlc: { exitCode: number; depth: number | null; durationMs: number; distinctStates: number | null };
  obs_sha256: string;
};

export async function validate(trace: Trace, config: ConfigName, dir: string): Promise<Result> {
  mkdirSync(dir, { recursive: true });
  const obs = obsModule(trace);
  // The spec files are copied into dir by runTlc, so the trace's own module
  // and config go in first.
  writeFileSync(join(dir, "SocketsObs.tla"), obs);
  const cfgName = `SocketsTrace-${config}.cfg`;
  writeFileSync(join(dir, cfgName), traceCfg(config));
  const run = await runTlc(dir, "SocketsTrace.tla", cfgName, ["Sockets.tla", "SocketsTrace.tla"], SPEC_DIR, ["-continue"]);
  const violated = [...run.output.matchAll(/Error: Invariant (\w+) is violated/g)].map((m) => m[1]!);
  const named = [...new Set(violated)].filter((name) => name !== "NotDone");
  const finished = violated.includes("NotDone");
  const searched = /states generated/.test(run.output);
  let verdict: Verdict;
  let matched = trace.ops.length;
  if (named.length > 0) verdict = "REJECTED";
  else if (finished) verdict = "ACCEPTED";
  else if (searched) {
    // Every replayed step was a behavior until the first one with no
    // matching step, so the search depth counts the steps that matched.
    verdict = "REJECTED";
    matched = Math.max(0, (run.depth ?? 1) - 1);
  } else {
    verdict = "TOOL_ERROR";
    matched = 0;
  }
  const result: Result = {
    label: trace.label,
    config,
    verdict,
    violated: named,
    matched,
    length: trace.ops.length,
    firstDivergence: verdict === "REJECTED" && named.length === 0
      ? { step: matched + 1, op: trace.ops[matched] ?? null }
      : null,
    tlc: { exitCode: run.exitCode, depth: run.depth, durationMs: run.durationMs, distinctStates: run.distinctStates },
    obs_sha256: sha256Text(obs),
  };
  writeJson(join(dir, "verdict.json"), result);
  return result;
}

const SPEC_DIR = join(import.meta.dirname, "..", "..", "libfx");
