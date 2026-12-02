// Planted bugs in the import rules model: each mutant changes one line of
// tests/tla/import_rules/ImportRules.tla, a mistake a guard or a pull request
// could make, and TLC must find the rule it names violated. The unchanged
// design config must pass first.
//
//   bun tests/tla/drivers/import_rules/check-spec.ts
//
// Exit codes: 0 the design passed and every mutant was killed, 1 otherwise.
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { TLA_ROOT, outDir, runTlc, sha256File, tlcToolchain, writeJson } from "../lib/tlc";

const SPEC_DIR = join(TLA_ROOT, "import_rules");
const MODEL = "ImportRules.tla";
const SPECS = [MODEL, "MCImportRules.tla"];
const DESIGN_CFG = "import-rules.cfg";
const ACTION_PROPERTIES = new Set(["BaselineShrinks"]);

type Mutant = { id: string; note: string; from: string; to: string; expect: string };

const MUTANTS: Mutant[] = [
  {
    id: "direct-only",
    note: "the guard checks only edges from the roots, with no walk",
    from: "GuardWalk == Reach(Roots \\cap GuardEngine, GuardEngine)",
    to: "GuardWalk == Roots \\cap GuardEngine",
    expect: "NoNewCrossing",
  },
  {
    id: "walk-through-cli",
    note: "the guard's walk goes on through CLI files (the old count of 11 edges)",
    from: "GuardWalk == Reach(Roots \\cap GuardEngine, GuardEngine)",
    to: "GuardWalk == Reach(Roots \\cap present, present)",
    expect: "NoStaleLine",
  },
  {
    id: "keep-stale",
    note: "the guard ignores baseline lines whose edge is gone",
    from: "GuardOK == GuardCrossings = baseline /\\ GuardDoorsOK",
    to: "GuardOK == GuardCrossings \\subseteq baseline /\\ GuardDoorsOK",
    expect: "NoStaleLine",
  },
  {
    id: "line-added",
    note: "a pull request may also write the baseline again from the guard's report, which adds lines",
    from: "DropLines == \\E gone \\in SUBSET baseline : baseline' = baseline \\ gone",
    to: "DropLines == \\E gone \\in SUBSET baseline : baseline' \\in {baseline \\ gone, GuardCrossings'}",
    expect: "BaselineShrinks",
  },
  {
    id: "any-door",
    note: "any file at the module's top level counts as its door",
    from: "GuardDoorsOK == \\A e \\in Edges : Inbound(e) => e[2] = Doors[ModuleOf(e[2])]",
    to: "GuardDoorsOK == \\A e \\in Edges : Inbound(e) => home[e[2]] = ModuleOf(e[2])",
    expect: "FrontDoorOnly",
  },
  {
    id: "move-keeps-side",
    note: "the guard sorts files by the folders they had at the start, so a move to the CLI side keeps the file on the engine side",
    from: "GuardSide(f) == PlaceSide[home[f]]",
    to: "GuardSide(f) == PlaceSide[InitHome[f]]",
    expect: "NoNewCrossing",
  },
];

/// The design config with only `target` checked, so a kill shows that this
/// rule catches the mutant whatever TLC would check first.
function targetCfg(designCfg: string, target: string): string {
  const constants = designCfg.slice(0, designCfg.indexOf("SPECIFICATION"));
  const kind = ACTION_PROPERTIES.has(target) ? "PROPERTY" : "INVARIANT";
  return `${constants}SPECIFICATION Spec\n${kind} ${target}\nCHECK_DEADLOCK FALSE\n`;
}

async function main() {
  const toolchain = tlcToolchain();
  const reportDir = outDir("import-rules-spec");

  const base = await runTlc(join(reportDir, "design"), "MCImportRules.tla", DESIGN_CFG, [...SPECS, DESIGN_CFG], SPEC_DIR);
  const basePassed = base.exitCode === 0 && /No error has been found/.test(base.output);
  const states = [...base.output.matchAll(/([\d,]+) distinct states found/g)].at(-1)?.[1] ?? "?";
  console.log(`design: ${basePassed ? "PASS" : "FAIL"} (exit ${base.exitCode}, ${states} distinct states, ${base.durationMs} ms)`);

  const source = readFileSync(join(SPEC_DIR, MODEL), "utf8");
  const designCfg = readFileSync(join(SPEC_DIR, DESIGN_CFG), "utf8");
  const results = [];
  for (const mutant of MUTANTS) {
    const count = source.split(mutant.from).length - 1;
    if (count !== 1) throw new Error(`mutant ${mutant.id}: its line matched ${count} times in ${MODEL}`);
    const dir = join(reportDir, "mutants", mutant.id);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, MODEL), source.replace(mutant.from, mutant.to));
    writeFileSync(join(dir, "Target.cfg"), targetCfg(designCfg, mutant.expect));
    const run = await runTlc(dir, "MCImportRules.tla", "Target.cfg", ["MCImportRules.tla"], SPEC_DIR);
    const killed = run.exitCode !== 0 && run.violated === mutant.expect;
    console.log(`mutant ${mutant.id}: ${killed ? "KILLED" : "SURVIVED"} (violated ${run.violated ?? "none"}, expected ${mutant.expect}, ${run.durationMs} ms)`);
    results.push({ ...mutant, exitCode: run.exitCode, violated: run.violated, killed });
  }

  const allKilled = results.every((result) => result.killed);
  writeJson(join(reportDir, "summary.json"), {
    toolchain,
    spec_sha256: Object.fromEntries([...SPECS, DESIGN_CFG].map((name) => [name, sha256File(join(SPEC_DIR, name))])),
    design: { passed: basePassed, exitCode: base.exitCode, distinctStates: states, argv: base.argv },
    mutants: results,
    allKilled,
  });
  console.log(`mutants killed: ${results.filter((result) => result.killed).length}/${results.length}`);
  console.log(`report: ${reportDir}`);
  if (!basePassed || !allKilled) process.exit(1);
}

await main();
