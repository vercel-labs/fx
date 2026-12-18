import { expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts } from "../lib/context";
import { REPO_ROOT, runTlc, TLA_ROOT } from "../lib/tlc";

const MIN_DISTINCT_STATES = 1000;
const REFUSED_CASES = ["release-mode", "rerun-attempt"];
const TARGET_LABELS = ["linux-x86", "mac-arm"];

// [target label, delivery kind, accepted, signing_eligible], from observe.py.
type Observation = [string, string, boolean, boolean];
// [target label, refused case, accepted, signing_eligible], from observe.py.
type CliRefusal = [string, string, boolean, boolean];

function literal(value: string | boolean): string {
  return typeof value === "boolean" ? String(value).toUpperCase() : JSON.stringify(value);
}

// Check the receiver's decisions against every reachable delivery transition of
// the model, without a release key or network access. The staging draft's
// creation and discard are GitHub steps: the model checks them, and this test does
// not reach GitHub.
test(
  "the dry-run receiver and importer agree with Deliver",
  async () => {
    const run = Bun.spawnSync(["python3", join(import.meta.dir, "observe.py")], {
      cwd: REPO_ROOT,
      env: { PATH: process.env.PATH, PYTHONPATH: REPO_ROOT, FX_SOUND: "0" },
    });
    expect(run.exitCode, run.stderr.toString()).toBe(0);
    const { observations, cli_refusals } = JSON.parse(run.stdout.toString()) as {
      observations: Observation[];
      cli_refusals: CliRefusal[];
    };

    // Six delivery kinds for each external target.
    expect(observations).toHaveLength(12);
    for (const [label, kind, accepted, eligible] of observations) {
      expect(accepted, `${label} ${kind}`).toBe(kind === "valid");
      expect(eligible, `${label} ${kind} signing_eligible`).toBe(false);
    }
    // Each target is accepted on its own: the valid bundle is the only accepted delivery.
    const acceptedPairs = observations.filter(([, , accepted]) => accepted).map(([label, kind]) => `${label} ${kind}`);
    expect(acceptedPairs.sort()).toEqual(TARGET_LABELS.map(label => `${label} valid`));

    // The command line refuses a release-mode import and a rerun attempt for each target.
    expect(cli_refusals.map(([label, refused]) => `${label} ${refused}`).sort()).toEqual(
      TARGET_LABELS.flatMap(label => REFUSED_CASES.map(refused => `${label} ${refused}`)).sort(),
    );
    for (const [label, refused, accepted, eligible] of cli_refusals) {
      expect(accepted, `${label} ${refused}`).toBe(false);
      expect(eligible, `${label} ${refused} signing_eligible`).toBe(false);
    }

    const observed = observations.map(row => `<<${row.map(literal).join(", ")}>>`);
    const model = join(TLA_ROOT, "release_handoff");
    writeFileSync(
      join(artifacts, "Observed.tla"),
      String.raw`---- MODULE Observed ----
EXTENDS ReleaseHandoff
Observed == {${observed.join(",\n")}}
Matches == \A o \in Observed :
    Deliver(o[1], o[2]) =>
        /\ (got'[o[1]] = "ok") = o[3]
        /\ released' = o[4]
Conforms == [][Matches]_vars
====
`,
    );
    const config = readFileSync(join(model, "design.cfg"), "utf8");
    writeFileSync(join(artifacts, "observed.cfg"), `${config}\nPROPERTY Conforms\n`);
    const checked = await runTlc(artifacts, "Observed", "observed.cfg", ["ReleaseHandoff.tla"], model);
    expect(checked.exitCode, checked.output).toBe(0);
    expect(checked.distinctStates).toBeGreaterThan(MIN_DISTINCT_STATES);
  },
  120_000,
);
