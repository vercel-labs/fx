// Exhaustive TLC check of the permission-mode contract plus mutation
// qualification: each planted mutant must violate the named property, which
// shows the properties are strong enough to catch that mistake.
//
//   bun tests/tla/drivers/acp/permission_modes/check-spec.ts
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { outDir } from "../../lib/tlc";
import { SPEC_DIR, runTlc, sha256File, tlcToolchain, utcStamp, writeJson } from "./tlc";

type Mutant = { id: string; note: string; from: string; to: string; expect: string };

const MUTANTS: Mutant[] = [
  {
    id: "new-reports-ask",
    note: "a new session reports Ask whatever fx enforces (an earlier fx)",
    from: `/\\ last = Obs("new", "none", TRUE, TRUE, SessionView(Eff(profile)), "none", profile)`,
    to: `/\\ last = Obs("new", "none", TRUE, TRUE, SessionView("ask"), "none", profile)`,
    expect: "ReportsEnforcedMode",
  },
  {
    id: "lists-code",
    note: "the options still list the old code mode",
    from: `[current |-> m, legacy |-> m, listed |-> ModesCsv,`,
    to: `[current |-> m, legacy |-> m, listed |-> "code,ask",`,
    expect: "ListsExactlyCliModes",
  },
  {
    id: "extra-option-field",
    note: "option values carry a field outside ACP's schema",
    from: `names |-> NamesCsv, schemaOk |-> TRUE]`,
    to: `names |-> NamesCsv, schemaOk |-> FALSE]`,
    expect: "SchemaClean",
  },
  {
    id: "legacy-modes-stale",
    note: "the older modes field shows the default instead of the session's mode",
    from: `[current |-> m, legacy |-> m,`,
    to: `[current |-> m, legacy |-> DefaultMode,`,
    expect: "ReportsEnforcedMode",
  },
  {
    id: "resume-ignores-profile",
    note: "a resumed session starts in the default mode instead of the accepted one",
    from: `LET resumed == Eff(acc') IN`,
    to: `LET resumed == DefaultMode IN`,
    expect: "SessionsStartFromAccepted",
  },
  {
    id: "fresh-ignores-profile",
    note: "a new process starts sessions in the default mode",
    from: `LET started == Eff(acc') IN`,
    to: `LET started == DefaultMode IN`,
    expect: "SessionsStartFromAccepted",
  },
  {
    id: "default-ask",
    note: "an unset profile means Ask instead of Auto",
    from: `Eff(p) == IF p = "unset" THEN DefaultMode ELSE p`,
    to: `Eff(p) == IF p = "unset" THEN "ask" ELSE p`,
    expect: "DefaultIsAuto",
  },
  {
    id: "unknown-accepted",
    note: "set_config_option answers success for an unknown mode (an earlier fx)",
    from: `ELSE /\\ last' = Obs("set", v, FALSE, FALSE, NoView, "none", profile)`,
    to: `ELSE /\\ last' = Obs("set", v, TRUE, FALSE, NoView, "none", profile)`,
    expect: "UnknownRejected",
  },
  {
    id: "config-change-not-saved",
    note: "a set_config_option change is not saved to the profile (an earlier fx)",
    from: `/\\ profile' = v\n         /\\ last' = Obs("set"`,
    to: `/\\ profile' = profile\n         /\\ last' = Obs("set"`,
    expect: "ChangeIsSaved",
  },
  {
    id: "legacy-change-not-saved",
    note: "a session/set_mode change is not saved to the profile (an earlier fx)",
    from: `/\\ profile' = v\n         /\\ last' = Obs("legacy"`,
    to: `/\\ profile' = profile\n         /\\ last' = Obs("legacy"`,
    expect: "ChangeIsSaved",
  },
  {
    id: "stored-misread",
    note: "the profile's saved mode differs from what the session uses",
    from: `PromptEnforce, profile')`,
    to: `PromptEnforce, "unset")`,
    expect: "StoredIsProfile",
  },
  {
    id: "implicit-full-access",
    note: "a prompt leaves the session in full access without the user choosing it",
    from: `/\\ UNCHANGED cur`,
    to: `/\\ cur' = "full-access"`,
    expect: "FullAccessOnlyByChoice",
  },
  {
    id: "status-shows-open-session",
    note: "fx status reports the open session's mode instead of the saved one",
    from: `StatusView(Eff(profile))`,
    to: `StatusView(cur)`,
    expect: "StatusShowsSavedMode",
  },
  {
    id: "new-session-stale",
    note: "session/new keeps the process's mode instead of reading the accepted one (the spare-process bug)",
    from: `LET opened == Eff(acc') IN`,
    to: `LET opened == cur IN`,
    expect: "SessionsStartFromAccepted",
  },
  {
    id: "other-process-leaks",
    note: "another process saving a mode switches the open session at once (the guard is bypassed)",
    from: `/\\ UNCHANGED <<acc, ceil, cur, saved>>`,
    to: `/\\ acc' = v\n    /\\ cur' = v\n    /\\ UNCHANGED <<ceil, saved>>`,
    expect: "OutsideWideningNeverRaises",
  },
  {
    id: "full-access-reviewed",
    note: "full access still sends actions to the automatic reviewer",
    from: `[] m = "full-access" -> "direct/ran"`,
    to: `[] m = "full-access" -> "reviewed/ran"`,
    expect: "PromptEnforcesMode",
  },
  {
    id: "mid-turn-captured",
    note: "a turn's tool steps keep the mode the turn started in (fx before the mid-turn fix)",
    from: `StepEnforce(Capped(next, ceil'))`,
    to: `StepEnforce(Capped(cur, ceil'))`,
    expect: "ToolStepEnforcesMode",
  },
  {
    id: "mid-turn-config-refused",
    note: "set_config_option refuses a mode change while a turn runs (fx before the mid-turn fix)",
    from: `LET ok == v \\in Modes\n        next`,
    to: `LET ok == v \\in Modes /\\ kind # "midset"\n        next`,
    expect: "UnknownRejected",
  },
  {
    id: "mid-turn-choice-keeps-cap",
    note: "a choice during a turn leaves the cap an outside narrowing set",
    from: `ceil' = IF ok /\\ chk.c # "none" THEN Wider(chk.c, v) ELSE chk.c`,
    to: `ceil' = chk.c`,
    expect: "ChoiceTakesEffect",
  },
  {
    id: "mid-turn-not-asked",
    note: "a turn with a change during it skips the question about an outside change",
    from: `IN IF AskNow THEN Asked(Enforce(mode))`,
    to: `IN IF FALSE THEN Asked(Enforce(mode))`,
    expect: "ToolStepEnforcesMode",
  },
  {
    id: "mid-turn-skips-check",
    note: "a turn with a change during it runs no check, so an outside change is neither put back nor capped",
    from: `chk == TurnCheck`,
    to: `chk == [p |-> profile, a |-> acc, c |-> ceil]`,
    expect: "RejectedChangesNothing",
  },
  {
    id: "rejection-changes-mode",
    note: "a rejected change still switches the session",
    from: `ELSE /\\ last' = Obs("set", v, FALSE, FALSE, NoView, "none", profile)\n         /\\ UNCHANGED <<profile, acc, ceil, cur, saved>>`,
    to: `ELSE /\\ last' = Obs("set", v, FALSE, FALSE, NoView, "none", profile)\n         /\\ cur' = "ask"\n         /\\ UNCHANGED <<profile, acc, ceil, saved>>`,
    expect: "RejectedChangesNothing",
  },
  {
    id: "narrowing-not-capped",
    note: "an outside narrowing is accepted but does not cap the open session",
    from: `c |-> Lowered(Eff(profile))]`,
    to: `c |-> ceil]`,
    expect: "NarrowingCapsAtOnce",
  },
  {
    id: "choice-keeps-cap",
    note: "the person's choice after an outside narrowing does not lift the cap (fx before fix a)",
    from: `Lifted(v) == IF ceil = "none" THEN "none" ELSE Wider(ceil, v)`,
    to: `Lifted(v) == ceil`,
    expect: "ChoiceTakesEffect",
  },
  {
    id: "widening-accepted-at-turn",
    note: "the turn's check accepts an outside widening instead of putting it back",
    from: `[] OTHER -> [p |-> acc, a |-> acc, c |-> ceil]`,
    to: `[] OTHER -> [p |-> profile, a |-> profile, c |-> ceil]`,
    expect: "AcceptedRisesOnlyByChoice",
  },
  {
    id: "widening-not-put-back",
    note: "the client declines a widening but the file keeps it",
    from: `[] OTHER -> [p |-> acc,`,
    to: `[] OTHER -> [p |-> profile,`,
    expect: "WideningPutBack",
  },
  {
    id: "widening-not-asked",
    note: "a turn that finds a widening does not ask the client about it",
    from: `IF AskNow THEN Asked(Enforce(TurnMode))`,
    to: `IF FALSE THEN Asked(Enforce(TurnMode))`,
    expect: "PromptEnforcesMode",
  },
  {
    id: "not-now-puts-back",
    note: "after an uncertain start a declined widening is put back, as fx did before Not now",
    from: `[] unsure -> [p |-> profile,`,
    to: `[] unsure -> [p |-> acc,`,
    expect: "NotNowWritesNothing",
  },
  {
    id: "unclean-start-accepts-narrowing",
    note: "a start after an unclean exit takes a changed mode as a narrowing, which the record's fingerprint cannot tell",
    from: `/\\ acc' = acc\n    /\\ unsure' = (profile # acc)`,
    to: `/\\ acc' = IF Narrows(acc, profile) THEN profile ELSE acc\n    /\\ unsure' = (profile # acc /\\ ~Narrows(acc, profile))`,
    expect: "UnattributedChangeHeld",
  },
  {
    id: "uncertain-serves-default",
    note: "an uncertain start serves the default mode for the changed key, wider than ask, as fx did before",
    from: `Served(m) == IF unsure' THEN "ask" ELSE m`,
    to: `Served(m) == IF unsure' THEN DefaultMode ELSE m`,
    expect: "ReportsEnforcedMode",
  },
  {
    id: "widening-accepted-at-start",
    note: "a start after an unclean exit takes the changed saved mode as accepted",
    from: `/\\ acc' = acc\n    /\\ unsure' = (profile # acc)`,
    to: `/\\ acc' = profile\n    /\\ unsure' = FALSE`,
    expect: "AcceptedRisesOnlyByChoice",
  },
];

const SPEC_FILES = ["AcpPermissionModes.tla", "MCAcpPermissionModes.tla", "MCAcpPermissionModes.cfg"];
const ACTION_PROPERTIES = new Set([
  "RejectedChangesNothing", "PromptEnforcesMode", "NarrowingCapsAtOnce", "WideningPutBack",
  "OutsideWideningNeverRaises", "FullAccessOnlyByChoice", "NotNowWritesNothing",
  "AcceptedRisesOnlyByChoice", "UnattributedChangeHeld", "ToolStepEnforcesMode",
]);

/// Checks a mutant against its target property alone, so a kill shows that
/// property catches the mistake regardless of which one TLC checks first.
function targetCfg(target: string): string {
  return [
    "CONSTANTS",
    "    Profiles <- MCProfiles",
    "    Values <- MCValues",
    "INIT Init",
    "NEXT Next",
    `${ACTION_PROPERTIES.has(target) ? "PROPERTY" : "INVARIANT"} ${target}`,
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
}

async function main() {
  const tool = tlcToolchain();
  const reportDir = outDir("acp-permission-modes-spec");
  mkdirSync(reportDir, { recursive: true });

  const base = await runTlc(join(reportDir, "base"), "MCAcpPermissionModes.tla", "MCAcpPermissionModes.cfg", SPEC_FILES);
  const basePassed = base.exitCode === 0 && /No error has been found/.test(base.output);
  console.log(`base spec: ${basePassed ? "PASS" : "FAIL"} (exit ${base.exitCode}, ${base.distinctStates} distinct states, depth ${base.depth})`);

  const source = readFileSync(join(SPEC_DIR, "AcpPermissionModes.tla"), "utf8");
  const mutants = [];
  for (const mutant of MUTANTS) {
    const count = source.split(mutant.from).length - 1;
    if (count !== 1) throw new Error(`mutant ${mutant.id}: pattern matched ${count} times`);
    const dir = join(reportDir, "mutants", mutant.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "AcpPermissionModes.tla"), source.replace(mutant.from, mutant.to));
    writeFileSync(join(dir, "Target.cfg"), targetCfg(mutant.expect));
    const run = await runTlc(dir, "MCAcpPermissionModes.tla", "Target.cfg", ["MCAcpPermissionModes.tla"]);
    const killed = run.exitCode !== 0 && run.violated === mutant.expect;
    console.log(`mutant ${mutant.id}: ${killed ? "KILLED" : "SURVIVED"} (exit ${run.exitCode}, violated ${run.violated ?? "none"}, expected ${mutant.expect})`);
    mutants.push({ ...mutant, exitCode: run.exitCode, violated: run.violated, killed });
  }

  const summary = {
    toolchain: tool,
    spec_sha256: Object.fromEntries(SPEC_FILES.map((name) => [name, sha256File(join(SPEC_DIR, name))])),
    base: { passed: basePassed, exitCode: base.exitCode, distinctStates: base.distinctStates, depth: base.depth, argv: base.argv },
    mutants,
    allKilled: mutants.every((mutant) => mutant.killed),
  };
  writeJson(join(reportDir, "summary.json"), summary);
  console.log(`mutants killed: ${mutants.filter((mutant) => mutant.killed).length}/${mutants.length}`);
  console.log(`report: ${reportDir}`);
  if (!basePassed || !summary.allKilled) process.exit(1);
}

await main();
