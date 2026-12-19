import { expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { outDir, REPO_ROOT, runTlc, TLA_ROOT } from "../lib/tlc";

type Row = (string | boolean)[];

function tuples(rows: Row[]): string {
  return rows.map(row => `<<${row.map(value => typeof value === "string"
    ? JSON.stringify(value) : String(value).toUpperCase()).join(",")}>>`).join(",\n");
}

test("the runner accepts only complete parts and distinct measurement hosts for the same candidate", async () => {
  const run = Bun.spawnSync(["python3", join(import.meta.dir, "observe.py")], {
    cwd: REPO_ROOT,
    env: { PATH: process.env.PATH, PYTHONPATH: REPO_ROOT, FX_SOUND: "0" },
  });
  expect(run.exitCode, run.stderr.toString()).toBe(0);
  const observations: {parts: Row[]; groups: Row[]} = JSON.parse(run.stdout.toString());
  expect(observations.parts).toHaveLength(50);
  expect(observations.groups).toHaveLength(4);
  const dir = outDir("pgso-parallel");
  const model = join(TLA_ROOT, "pgso_parallel");
  // Project the same two proofs onto the model's acceptance invariants.
  writeFileSync(join(dir, "Observed.tla"), String.raw`---- MODULE Observed ----
EXTENDS PgsoParallel
VARIABLE row
PartRows == {${tuples(observations.parts)}}
GroupRows == {${tuples(observations.groups)}}
PartState(v) == CASE v = "missing" -> "idle" [] v = "failed" -> "failed" [] OTHER -> "done"
Probe ==
    /\ row \in PartRows \cup GroupRows
    /\ build = 1 /\ agg = "done" /\ faults = 0 /\ cancelled = FALSE
    /\ noise = [h \in Hosts |-> FALSE] /\ dirty = [g \in Groups |-> FALSE]
    /\ IF row \in PartRows THEN
           LET part == [p \in Parts |-> IF p = "p1" THEN row[1] ELSE row[2]] IN
           /\ st = [j \in Jobs |-> IF j \in Parts THEN PartState(part[j]) ELSE "done"]
           /\ proofs = [j \in Jobs |-> IF j \in Parts /\ part[j] = "duplicate" THEN 2 ELSE 1]
           /\ pb = [j \in Parts \cup Groups |-> IF j \in Parts /\ part[j] = "stale" THEN 0 ELSE 1]
           /\ host = [g \in Groups |-> IF g = "g1" THEN "h1" ELSE "h2"]
       ELSE
           /\ st = [j \in Jobs |-> IF j \in Groups THEN "running" ELSE "done"]
           /\ proofs = [j \in Jobs |-> 1]
           /\ pb = [j \in Parts \cup Groups |-> IF j = "g2" /\ row[2] THEN 0 ELSE 1]
           /\ host = [g \in Groups |-> IF g = "g1" \/ row[1] THEN "h1" ELSE "h2"]
Matches == IF row \in PartRows
           THEN row[4] = (PartsBeforeAggregate /\ NoDuplicateProof /\ SameCandidate)
           ELSE row[3] = (OneGroupPerHost /\ SameCandidate)
Stay == UNCHANGED <<vars, row>>
====
`);
  const constants = readFileSync(join(model, "design-a.cfg"), "utf8").split("CONSTANTS")[1].split("INVARIANTS")[0];
  writeFileSync(join(dir, "observed.cfg"), `INIT Probe\nNEXT Stay\nCONSTANTS${constants}\nINVARIANT Matches\n`);
  const result = await runTlc(dir, "Observed", "observed.cfg", ["PgsoParallel.tla"], model);
  expect(result.exitCode, result.output).toBe(0);
  expect(result.distinctStates).toBe(54);
}, 60_000);
