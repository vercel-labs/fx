// Exhaustive TLC check of tests/tla/acp/AcpSessionState.tla plus its planted
// bugs: each mutant must violate the property it names, checked alone, which
// shows that property catches that mistake, and a mutant marked `others` must
// pass every other property, so that only its own catches it. The model's
// Today configs, in tests/tla/acp/check.sh, show fx before the rules landed,
// and driver.ts runs fx along the rules.
//
//   bun tests/tla/drivers/acp/session_state/check-spec.ts
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { SPEC_DIR, outDir, runTlc, sha256File, tlcToolchain, writeJson } from "./tlc";

/// The two bases: two clients on one session, and one client with two
/// sessions in two folders.
type Base = "clients" | "folders";
/// `others`: the mutant must also pass every other property, on both bases,
/// so it shows a mistake that only its own property catches.
type Mutant = { id: string; note: string; from: string; to: string; expect: string; base: Base; others?: boolean };

const MUTANTS: Mutant[] = [
  {
    id: "open-without-state",
    note: "opening a session doesn't send its current state",
    from: `    /\\ chan' = [chan EXCEPT ![c] = IF Rules THEN Append(@, StateMsg(s, st[s], "none")) ELSE @]`,
    to: `    /\\ chan' = chan`,
    expect: "StateCurrent",
    base: "clients",
  },
  {
    id: "wait-not-reported",
    note: "a turn that waits for a permission answer doesn't report requires_action",
    from: `    /\\ Write(s, "requires_action", "none", FALSE)`,
    to: `    /\\ Write(s, "none", "none", FALSE)`,
    expect: "StateCurrent",
    base: "clients",
  },
  {
    id: "updates-before-running",
    note: "a turn's updates go out before its running state",
    from: `    /\\ Write(s, "running", "none", ~saved[s])`,
    to: `    /\\ UNCHANGED chan`,
    expect: "UpdatesWhileRunning",
    base: "clients",
  },
  {
    id: "stop-on-running",
    note: "the running state carries a stopReason",
    from: `    /\\ Write(s, "running", "none", ~saved[s])`,
    to: `    /\\ Write(s, "running", "end_turn", ~saved[s])`,
    expect: "IdleCarriesStop",
    base: "clients",
  },
  {
    id: "hint-before-save",
    note: "a turn that ends and is saved sends no list-change hint, though its save changes the list",
    from: `    /\\ Write(s, "idle", stop, TRUE)`,
    to: `    /\\ Write(s, "idle", stop, FALSE)`,
    expect: "ListFresh",
    base: "folders",
  },
  {
    id: "retitle-without-hint",
    note: "a new title doesn't send a hint",
    from: `    /\\ Write(s, "none", "none", TRUE)\n    /\\ UNCHANGED <<exists, open, st, owner, saved, deleted,`,
    to: `    /\\ Write(s, "none", "none", FALSE)\n    /\\ UNCHANGED <<exists, open, st, owner, saved, deleted,`,
    expect: "ListFresh",
    base: "folders",
  },
  {
    id: "all-folders-not-hinted",
    note: "a client that listed every folder gets no hints",
    from: `hintOut == IF Rules /\\ Hints /\\ listChanged /\\ Covers(c, FolderOf[s])`,
    to: `hintOut == IF Rules /\\ Hints /\\ listChanged /\\ FolderOf[s] \\in subs[c]`,
    expect: "ListFresh",
    base: "folders",
  },
  {
    id: "list-busy",
    note: "session/list is refused while a turn runs on the connection, as before many sessions",
    from: `RefusesList(c) == FALSE`,
    to: `RefusesList(c) == Busy(c)`,
    expect: "ListAnswered",
    base: "folders",
  },
  {
    id: "status-this-connection",
    note: "session/status says open only when the calling connection has the session open",
    from: `    IF Rules THEN Truth(s)`,
    to: `    IF Rules THEN [Truth(s) EXCEPT !.status = IF @ = "none" THEN @ ELSE IF s \\in open[c] THEN "open" ELSE "saved"]`,
    expect: "StatusTruthful",
    base: "clients",
  },
  {
    id: "status-without-state",
    note: "session/status of an open session leaves out its state",
    from: `    IF Rules THEN Truth(s)`,
    to: `    IF Rules THEN [Truth(s) EXCEPT !.state = "none"]`,
    expect: "StatusTruthful",
    base: "clients",
  },
  {
    id: "truth-no-state",
    note: "the rules' answer for an open session leaves out its state",
    from: `state |-> StateOf(s)]`,
    to: `state |-> "none"]`,
    expect: "StatusTruthful",
    base: "clients",
  },
  {
    id: "first-save-no-hint",
    note: "the first prompt saves a session and changes its folder's list, but sends no list-change hint",
    from: `    /\\ Write(s, "running", "none", ~saved[s])`,
    to: `    /\\ Write(s, "running", "none", FALSE)`,
    expect: "ListFresh",
    base: "folders",
  },
  {
    id: "hint-before-index-write",
    note: "fx sends a turn's list-change hint before it writes the session index, so a session/list the hint starts can return the old list",
    from: `    /\\ Bump(s) /\\ UNCHANGED due \\* the index write, in the step that sends the hint`,
    to: `    /\\ UNCHANGED ver /\\ due' = [due EXCEPT ![FolderOf[s]] = "late"]`,
    expect: "ListFresh",
    base: "folders",
    others: true,
  },
  {
    id: "status-running-after-idle",
    note: "the state session/status reads turns idle only after the turn's idle update went out, so status can say running for a turn that ended",
    from: `    /\\ rep' = [rep EXCEPT ![s] = "idle"]`,
    to: `    /\\ UNCHANGED rep`,
    expect: "StatusTruthful",
    base: "clients",
    others: true,
  },
];

const PROPERTIES = ["TypeOK", "StateCurrent", "UpdatesWhileRunning", "IdleCarriesStop", "ListFresh", "ListAnswered", "StatusTruthful"];

const SPEC_FILES = ["AcpSessionState.tla", "MCAcpSessionState.tla", "MCAcpSessionState.cfg", "MCAcpSessionStateLists.cfg"];

const BASES: Record<Base, { conns: string; sessions: string }> = {
  clients: { conns: `{"c1", "c2"}`, sessions: `{"s1"}` },
  folders: { conns: `{"c1"}`, sessions: `{"s1", "s2"}` },
};

/// Checks a mutant against its target property alone, on the base that
/// property needs, so a kill shows that property catches the mistake.
function targetCfg(target: string, base: Base): string {
  return cfgFor([target], base);
}

function cfgFor(invariants: string[], base: Base): string {
  return [
    "CONSTANTS",
    "    Rules = TRUE",
    "    Hints = TRUE",
    `    Conns = ${BASES[base].conns}`,
    `    Sessions = ${BASES[base].sessions}`,
    "    FolderOf <- MCFolderOf",
    "    MaxTurns = 2",
    "    MaxChanges = 1",
    "    AllowApproval = TRUE",
    "INIT Init",
    "NEXT Next",
    "CONSTRAINT ChanBound",
    ...invariants.map((name) => `INVARIANT ${name}`),
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
}

async function main() {
  const tool = tlcToolchain();
  const reportDir = outDir("acp-session-state-spec");

  const bases = [];
  for (const cfg of ["MCAcpSessionState.cfg", "MCAcpSessionStateLists.cfg"]) {
    const run = await runTlc(join(reportDir, "base", cfg), "MCAcpSessionState.tla", cfg, SPEC_FILES);
    const passed = run.exitCode === 0 && /No error has been found/.test(run.output);
    console.log(`base ${cfg}: ${passed ? "PASS" : "FAIL"} (exit ${run.exitCode}, ${run.distinctStates} distinct states, depth ${run.depth})`);
    bases.push({ cfg, passed, exitCode: run.exitCode, distinctStates: run.distinctStates, depth: run.depth });
  }

  const source = readFileSync(join(SPEC_DIR, "AcpSessionState.tla"), "utf8");
  const mutants = [];
  for (const mutant of MUTANTS) {
    const count = source.split(mutant.from).length - 1;
    if (count !== 1) throw new Error(`mutant ${mutant.id}: pattern matched ${count} times`);
    const dir = join(reportDir, "mutants", mutant.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "AcpSessionState.tla"), source.replace(mutant.from, mutant.to));
    writeFileSync(join(dir, "Target.cfg"), targetCfg(mutant.expect, mutant.base));
    const run = await runTlc(dir, "MCAcpSessionState.tla", "Target.cfg", ["MCAcpSessionState.tla"]);
    const killed = run.exitCode !== 0 && run.violated === mutant.expect;
    console.log(`mutant ${mutant.id}: ${killed ? "KILLED" : "SURVIVED"} (exit ${run.exitCode}, violated ${run.violated ?? "none"}, expected ${mutant.expect})`);
    let othersPassed: boolean | null = null;
    if (mutant.others) {
      othersPassed = true;
      for (const base of ["clients", "folders"] as Base[]) {
        const name = `Others-${base}.cfg`;
        writeFileSync(join(dir, name), cfgFor(PROPERTIES.filter((prop) => prop !== mutant.expect), base));
        const others = await runTlc(dir, "MCAcpSessionState.tla", name, ["MCAcpSessionState.tla"]);
        const passed = others.exitCode === 0 && /No error has been found/.test(others.output);
        console.log(`mutant ${mutant.id}-others ${base}: ${passed ? "PASS" : "FAIL"} (exit ${others.exitCode}, violated ${others.violated ?? "none"})`);
        othersPassed &&= passed;
      }
    }
    mutants.push({ ...mutant, exitCode: run.exitCode, violated: run.violated, killed, othersPassed });
  }

  const summary = {
    toolchain: tool,
    spec_sha256: Object.fromEntries(SPEC_FILES.map((name) => [name, sha256File(join(SPEC_DIR, name))])),
    bases,
    mutants,
    allKilled: mutants.every((mutant) => mutant.killed && mutant.othersPassed !== false),
  };
  writeJson(join(reportDir, "summary.json"), summary);
  console.log(`mutants killed: ${mutants.filter((mutant) => mutant.killed).length}/${mutants.length}`);
  console.log(`report: ${reportDir}`);
  if (!bases.every((base) => base.passed) || !summary.allKilled) process.exit(1);
}

await main();
