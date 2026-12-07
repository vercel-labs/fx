// Exhaustive TLC checks of tests/tla/acp/AcpCatalogLoad.tla plus its planted
// bugs. The design must find no error, with the Gateway's load (Reports TRUE)
// and with the host's fetch (Reports FALSE), and each witness must be violated.
// Today (both locks held through the wait) must violate NoWaitUnderLock. Each
// planted bug is checked alone: it must violate the rule it names, and its
// `-others` run, every other rule, must hold, so that it breaks only that rule.
// A bug that TLC does not catch is reported as SURVIVED, and the run exits
// non-zero.
//
// The planted bugs are the model's `Planted` values, which check.sh also runs,
// and text mutants that edit one step of the design: the text match must hit
// exactly once, or the run throws. Every run here lets the model cancel one
// request (MaxCancel = 1), and lets a load's thread fail to start (SpawnFails).
//
//   bun tests/tla/drivers/acp/catalog_load/check-spec.ts
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { SPEC_DIR, outDir, runTlc, sha256File, tlcToolchain, writeJson } from "./tlc";

const SPEC = "AcpCatalogLoad.tla";

const RULES = ["TypeOK", "NoWaitUnderLock", "NoStaleInstall", "JoinsOwnKey", "NoJoinWhenLoaded", "NoEarlyCold", "NoInheritedCancel", "AtMostOneFetch"];

type Constants = { holds?: "fixed" | "today"; reports: boolean; planted?: string };
type Replacement = { from: string; to: string };
type Bug = { id: string; note: string; constants: Constants; replacements?: Replacement[]; expect: string };

/// A config of the model with these constants, checking `invariants`.
function cfg(constants: Constants, invariants: string[]): string {
  return [
    "SPECIFICATION Spec",
    "CONSTANTS",
    "    Sessions = {s1, s2}",
    "    Keys = {k1, k2}",
    "    MaxProv = 1",
    "    MaxRetry = 1",
    `    Holds = "${constants.holds ?? "fixed"}"`,
    `    Reports = ${constants.reports ? "TRUE" : "FALSE"}`,
    "    MaxCancel = 1",
    "    SpawnFails = TRUE",
    `    Planted = "${constants.planted ?? "none"}"`,
    "CHECK_DEADLOCK FALSE",
    "INVARIANTS",
    ...invariants.map((name) => `    ${name}`),
    "",
  ].join("\n");
}

const DESIGN: { id: string; constants: Constants }[] = [
  { id: "gateway", constants: { reports: true } },
  { id: "host-fetch", constants: { reports: false } },
];

const WITNESSES: { id: string; constants: Constants; invariant: string }[] = [
  { id: "witness-overlap", constants: { reports: true }, invariant: "WitnessOverlap" },
  { id: "witness-joiner", constants: { reports: true }, invariant: "WitnessJoinerWaits" },
  { id: "witness-joins-kept", constants: { reports: true }, invariant: "WitnessJoinsKept" },
  { id: "witness-load-after-cancel", constants: { reports: false }, invariant: "WitnessLoadAfterCancel" },
  { id: "witness-inline-joiner", constants: { reports: true }, invariant: "WitnessInlineJoiner" },
  { id: "witness-shared-end", constants: { reports: true }, invariant: "WitnessSharedEnd" },
  { id: "witness-shared-end-host", constants: { reports: false }, invariant: "WitnessSharedEnd" },
];

// The design's guards that the text mutants below take out: which loads a
// cancel keeps, which cancels end a fetch, and the waiter that leaves a load
// that ended cancelled.
const KEEP = String.raw`LET keep == others # {} \/ ~ends \/ Reports \/ Planted = "keep-cancelled-load"`;
const ENDS = String.raw`EndsFetch(s) == ~Reports \/ (own[s] = s /\ ~load[s].thread)`;
const GUARD = String.raw`LeaveGuard == Planted \notin {"waiter-adopts-cancel", "keep-cancelled-load"}`;

const BUGS: Bug[] = [
  { id: "wait-under-lock", note: "the catalog lock is kept through a request's wait", constants: { reports: true, planted: "wait-under-lock" }, expect: "NoWaitUnderLock" },
  { id: "switch-under-lock", note: "a provider switch keeps its settings lock through its fetch", constants: { reports: true, planted: "switch-under-lock" }, expect: "NoWaitUnderLock" },
  { id: "install-stale", note: "a result installs without the key and generation check", constants: { reports: true, planted: "install-stale" }, expect: "NoStaleInstall" },
  { id: "refresh-waits", note: "a request waits for a refresh of a list it has", constants: { reports: true, planted: "refresh-waits" }, expect: "NoJoinWhenLoaded" },
  { id: "cold-answers-at-once", note: "a request answers at once while a cold load for its key runs", constants: { reports: true, planted: "cold-answers-at-once" }, expect: "NoEarlyCold" },
  {
    id: "keep-cancelled-load",
    note: "6bff1c8c78: the host's aborted load is kept for the next call (the Planted value)",
    constants: { reports: false, planted: "keep-cancelled-load" },
    expect: "NoInheritedCancel",
  },
  {
    id: "any-list-answers",
    note: "X199: a request answers at once from a load in flight when the catalog holds any list, even another key's (the Planted value)",
    constants: { reports: true, planted: "any-list-answers" },
    expect: "NoEarlyCold",
  },
  {
    id: "joiner-fetches-inline",
    note: "X198: a request that joined a load whose thread did not start fetches it too (the Planted value)",
    constants: { reports: true, planted: "joiner-fetches-inline" },
    expect: "AtMostOneFetch",
  },
  {
    id: "waiter-adopts-cancel",
    note: "X204: a request that nobody cancelled adopts the cancellation that its starter's cancel ended a shared fetch with (the Planted value)",
    constants: { reports: true, planted: "waiter-adopts-cancel" },
    expect: "NoInheritedCancel",
  },
  {
    id: "waiter-adopts-cancel-host",
    note: "X204: a request that nobody cancelled adopts the cancellation of the host's fetch that another waiter's turn aborted (the Planted value)",
    constants: { reports: false, planted: "waiter-adopts-cancel" },
    expect: "NoInheritedCancel",
  },
  {
    id: "cancel-keeps-every-load",
    note: "6bff1c8c78 as a text edit: a cancelled request keeps every load for the next call, and a waiter adopts what it ends with",
    constants: { reports: false },
    replacements: [
      { from: KEEP, to: "LET keep == TRUE" },
      { from: GUARD, to: "LeaveGuard == FALSE" },
    ],
    expect: "NoInheritedCancel",
  },
  {
    id: "cancel-aborts-gateway-load",
    note: "every cancel ends its load's fetch, the Gateway's too, and a waiter adopts what it ends with",
    constants: { reports: true },
    replacements: [
      { from: ENDS, to: "EndsFetch(s) == TRUE" },
      { from: GUARD, to: "LeaveGuard == FALSE" },
    ],
    expect: "NoInheritedCancel",
  },
];

function passed(run: { exitCode: number; output: string }): boolean {
  return run.exitCode === 0 && /No error has been found/.test(run.output);
}

function apply(source: string, bug: Bug): string {
  let text = source;
  for (const { from, to } of bug.replacements ?? []) {
    const count = text.split(from).length - 1;
    if (count !== 1) throw new Error(`bug ${bug.id}: pattern matched ${count} times`);
    text = text.replace(from, () => to);
  }
  return text;
}

async function main() {
  const tool = tlcToolchain();
  const reportDir = outDir("acp-catalog-load-spec");
  const source = readFileSync(join(SPEC_DIR, SPEC), "utf8");
  let ok = true;

  const design = [];
  for (const run of DESIGN) {
    const dir = join(reportDir, "design", run.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "Design.cfg"), cfg(run.constants, RULES));
    const result = await runTlc(dir, SPEC, "Design.cfg", [SPEC]);
    const pass = passed(result);
    ok &&= pass;
    console.log(`design ${run.id}: ${pass ? "PASS" : "FAIL"} (exit ${result.exitCode}, violated ${result.violated ?? "none"}, ${result.distinctStates} distinct states, depth ${result.depth})`);
    design.push({ id: run.id, passed: pass, exitCode: result.exitCode, violated: result.violated, distinctStates: result.distinctStates });
  }

  const todayDir = join(reportDir, "today");
  mkdirSync(todayDir, { recursive: true });
  writeFileSync(join(todayDir, "Today.cfg"), cfg({ holds: "today", reports: true }, ["NoWaitUnderLock"]));
  const today = await runTlc(todayDir, SPEC, "Today.cfg", [SPEC]);
  const todayPassed = today.exitCode !== 0 && today.violated === "NoWaitUnderLock";
  ok &&= todayPassed;
  console.log(`today: ${todayPassed ? "NoWaitUnderLock violated, as required" : "FAIL"} (exit ${today.exitCode}, violated ${today.violated ?? "none"})`);

  const witnesses = [];
  for (const witness of WITNESSES) {
    const dir = join(reportDir, "witnesses", witness.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "Witness.cfg"), cfg(witness.constants, [witness.invariant]));
    const result = await runTlc(dir, SPEC, "Witness.cfg", [SPEC]);
    const reached = result.exitCode !== 0 && result.violated === witness.invariant;
    ok &&= reached;
    console.log(`${witness.id}: ${reached ? `${witness.invariant} violated, as required` : "FAIL"} (exit ${result.exitCode}, violated ${result.violated ?? "none"})`);
    witnesses.push({ id: witness.id, reached, exitCode: result.exitCode, violated: result.violated });
  }

  const bugs = [];
  for (const bug of BUGS) {
    const dir = join(reportDir, "bugs", bug.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, SPEC), apply(source, bug));
    writeFileSync(join(dir, "Target.cfg"), cfg(bug.constants, [bug.expect]));
    writeFileSync(join(dir, "Others.cfg"), cfg(bug.constants, RULES.filter((name) => name !== bug.expect)));
    const target = await runTlc(dir, SPEC, "Target.cfg", []);
    const caught = target.exitCode !== 0 && target.violated === bug.expect;
    const others = await runTlc(dir, SPEC, "Others.cfg", []);
    const othersHold = passed(others);
    const killed = caught && othersHold;
    ok &&= killed;
    console.log(
      `bug ${bug.id}: ${killed ? "KILLED" : "SURVIVED"} (violated ${target.violated ?? "none"}, expected ${bug.expect}; others ${othersHold ? "hold" : `FAIL, violated ${others.violated ?? "none"}`})`,
    );
    bugs.push({ id: bug.id, note: bug.note, expect: bug.expect, exitCode: target.exitCode, violated: target.violated, othersHold, killed });
  }

  writeJson(join(reportDir, "summary.json"), {
    toolchain: tool,
    spec_sha256: sha256File(join(SPEC_DIR, SPEC)),
    design,
    today: { passed: todayPassed, exitCode: today.exitCode, violated: today.violated },
    witnesses,
    bugs,
    allKilled: bugs.every((bug) => bug.killed),
  });
  console.log(`bugs killed: ${bugs.filter((bug) => bug.killed).length}/${bugs.length}`);
  console.log(`report: ${reportDir}`);
  if (!ok) process.exit(1);
}

await main();
