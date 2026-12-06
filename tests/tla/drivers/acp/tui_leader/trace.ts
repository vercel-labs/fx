// TLC trace validation for the TUI leader driver: turns one observed run of the real fx
// TUI into the generated AcpTuiObs module, and asks TLC whether it is a behavior of
// tests/tla/acp/AcpTuiLeader.tla, through AcpTuiLeaderTrace.tla. ACCEPTED: TLC violates
// NotDone at the last observation, so every observation matched. REJECTED: TLC finds no
// such state, and the first prefix it rejects names the observation that diverged.
import { mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { SPEC_DIR, runTlc, sha256Text, writeJson } from "./tlc";

export type Op =
  | "start" | "listen" | "lock" | "record" | "read" | "connect" | "clear" | "unlock" | "exit" | "crash"
  | "turn_start" | "turn_save" | "ask" | "join_load" | "join_answer";
export type Who = "p1" | "p2" | "reader";
export type Observation = { op: Op; who: Who; found: "none" | "record" | "-" };
export type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";

// The two configs a run is checked against. Today's TUI takes its session lock with no
// socket and no record: that is the model's tui-lock-before-listen behavior with no record.
// The rules config is the model as written, with no planted bug.
export type Config = { name: string; records: boolean; planted: string };
export const TODAY: Config = { name: "today", records: false, planted: "tui-lock-before-listen" };
export const RULES: Config = { name: "rules", records: true, planted: "none" };

const SPECS = ["AcpTuiLeader.tla", "AcpJoin.tla", "AcpTuiLeaderTrace.tla"];
const TRACE_CFG = [
  "CONSTANTS",
  "    p1 = p1",
  "    p2 = p2",
  "    Procs <- TProcs",
  "    Tui <- TProcs",
  "    Records <- TRecords",
  "    Planted <- TPlanted",
  "    MaxTurns = 1",
  "    MaxSends = 2",
  "    Limit = 1",
  "    TuiJoin = TRUE",
  "INIT TraceInit",
  "NEXT TraceNext",
  "INVARIANT NotDone",
  "CHECK_DEADLOCK FALSE",
  "",
].join("\n");

function observed(o: Observation): string {
  const who = o.who === "reader" ? '"reader"' : o.who;
  return `[op |-> "${o.op}", who |-> ${who}, found |-> "${o.found}"]`;
}

/// The generated module: this run's observations, and the constants this config sets.
export function obsModule(observations: Observation[], config: Config): string {
  return [
    "---------------------- MODULE AcpTuiObs ----------------------",
    "(* Generated from one observed run of the real fx TUI. *)",
    "CONSTANTS p1, p2",
    "TProcs == {p1, p2}",
    `TRecords == ${config.records ? "TRUE" : "FALSE"}`,
    `TPlanted == "${config.planted}"`,
    "TraceLog == <<",
    observations.map((o) => `  ${observed(o)}`).join(",\n"),
    ">>",
    "=============================================================================",
    "",
  ].join("\n");
}

async function checkPrefix(prefix: Observation[], dir: string, config: Config): Promise<{ verdict: Verdict; finalIndex: number | null; output: string; exitCode: number; violated: string | null }> {
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "AcpTuiObs.tla"), obsModule(prefix, config));
  writeFileSync(join(dir, "AcpTuiLeaderTrace.cfg"), TRACE_CFG);
  const run = await runTlc(dir, "AcpTuiLeaderTrace.tla", "AcpTuiLeaderTrace.cfg", SPECS, SPEC_DIR, []);
  const finalIndex = [...run.output.matchAll(/\/\\ i = (\d+)/g)].map((match) => Number(match[1])).at(-1) ?? null;
  let verdict: Verdict = "TOOL_ERROR";
  if (run.exitCode === 12 && run.violated === "NotDone" && finalIndex === prefix.length) verdict = "ACCEPTED";
  else if (run.exitCode === 0 && /No error has been found/.test(run.output)) verdict = "REJECTED";
  return { verdict, finalIndex, output: run.output, exitCode: run.exitCode, violated: run.violated };
}

export type Checked = {
  config: string;
  verdict: Verdict;
  length: number;
  matched: number;
  firstDivergence: { step: number; observation: Observation } | null;
  obs_sha256: string;
};

/// Checks one run against the model under `config`, and writes verdict.json in `dir`.
/// Monotone: a prefix of an accepted run is accepted, so the first rejected prefix is the
/// first observation the model does not allow.
export async function validate(observations: Observation[], dir: string, config: Config): Promise<Checked> {
  mkdirSync(dir, { recursive: true });
  const full = await checkPrefix(observations, join(dir, "full"), config);
  const result: Checked = {
    config: config.name,
    verdict: full.verdict,
    length: observations.length,
    matched: observations.length,
    firstDivergence: null,
    obs_sha256: sha256Text(obsModule(observations, config)),
  };
  if (full.verdict === "REJECTED") {
    for (let k = 1; k <= observations.length; k++) {
      const prefix = await checkPrefix(observations.slice(0, k), join(dir, `prefix-${k}`), config);
      if (prefix.verdict !== "ACCEPTED") {
        result.matched = k - 1;
        result.firstDivergence = { step: k, observation: observations[k - 1] };
        break;
      }
    }
  }
  writeJson(join(dir, "verdict.json"), result);
  return result;
}
