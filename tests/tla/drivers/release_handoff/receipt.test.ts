import { expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts } from "../lib/context";
import { REPO_ROOT, runTlc, TLA_ROOT, type TlcRun } from "../lib/tlc";

const MIN_DISTINCT_STATES = 1000;
const REFUSED_CASES = ["release-mode", "rerun-attempt"];
const RELEASE_REFUSED_CASES = ["dry-run-mode", "rerun-attempt"];
const TARGET_LABELS = ["linux-x86", "mac-arm"];
const SIX_KINDS = ["valid", "partial", "wrong-mode", "untrusted", "wrong-attempt", "wrong-digest"];
const MODEL = join(TLA_ROOT, "release_handoff");

// [target label, delivery kind, accepted, signing_eligible], from observe.py.
type Observation = [string, string, boolean, boolean];
// [target label, refused case, accepted, signing_eligible], from observe.py.
type CliRefusal = [string, string, boolean, boolean];
type ModeRun = { observations: Observation[]; cli_refusals: CliRefusal[]; signer_refusals: Observation[] };
type Output = { "dry-run": ModeRun; release: ModeRun };

function literal(value: string | boolean): string {
  return typeof value === "boolean" ? String(value).toUpperCase() : JSON.stringify(value);
}

// Check the receiver's decisions against every reachable delivery transition of
// the model, without a release key or network access. The staging draft's
// creation and discard are GitHub steps: the model checks them, and this test does
// not reach GitHub.
async function conforms(name: string, config: string, rows: Observation[]): Promise<TlcRun> {
  const dir = join(artifacts, name);
  mkdirSync(dir, { recursive: true });
  const observed = rows.map(row => `<<${row.map(literal).join(", ")}>>`);
  writeFileSync(
    join(dir, "Observed.tla"),
    String.raw`---- MODULE Observed ----
EXTENDS ReleaseHandoff
Observed == {${observed.join(",\n")}}
Matches == \A o \in Observed :
    Deliver(o[1], o[2]) =>
        /\ (got'[o[1]] = "ok") = o[3]
        /\ o[4] = FALSE
Conforms == [][Matches]_vars
====
`,
  );
  writeFileSync(join(dir, "observed.cfg"), `${readFileSync(join(MODEL, config), "utf8")}\nPROPERTY Conforms\n`);
  return runTlc(dir, "Observed", "observed.cfg", ["ReleaseHandoff.tla"], MODEL);
}

test(
  "the dry-run receiver and importer agree with Deliver",
  async () => {
    const run = Bun.spawnSync(["python3", join(import.meta.dir, "observe.py")], {
      cwd: REPO_ROOT,
      env: { PATH: process.env.PATH, PYTHONPATH: REPO_ROOT, FX_SOUND: "0" },
    });
    expect(run.exitCode, run.stderr.toString()).toBe(0);
    const { observations, cli_refusals, signer_refusals } = (JSON.parse(run.stdout.toString()) as Output)["dry-run"];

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

    // The dry-run signer list refuses a bundle signed by the release key, for each target.
    expect(signer_refusals.map(([label, kind]) => `${label} ${kind}`).sort()).toEqual(
      TARGET_LABELS.map(label => `${label} other-signers`).sort(),
    );
    for (const [label, kind, accepted, eligible] of signer_refusals) {
      expect(accepted, `${label} ${kind}`).toBe(false);
      expect(eligible, `${label} ${kind} signing_eligible`).toBe(false);
    }

    const checked = await conforms("dry-run", "design.cfg", [...observations, ...signer_refusals]);
    expect(checked.exitCode, checked.output).toBe(0);
    expect(checked.distinctStates).toBeGreaterThan(MIN_DISTINCT_STATES);
  },
  120_000,
);

test(
  "the release receiver and importer agree with Deliver",
  async () => {
    const run = Bun.spawnSync(["python3", join(import.meta.dir, "observe.py")], {
      cwd: REPO_ROOT,
      env: { PATH: process.env.PATH, PYTHONPATH: REPO_ROOT, FX_SOUND: "0" },
    });
    expect(run.exitCode, run.stderr.toString()).toBe(0);
    const { observations, cli_refusals, signer_refusals } = (JSON.parse(run.stdout.toString()) as Output).release;

    // Six delivery kinds for each external target.
    expect(observations).toHaveLength(12);
    for (const [label, kind, accepted, eligible] of observations) {
      expect(accepted, `${label} ${kind}`).toBe(kind === "valid");
      expect(eligible, `${label} ${kind} signing_eligible`).toBe(false);
    }
    // Each target is accepted on its own with its own release receipt.
    const acceptedPairs = observations.filter(([, , accepted]) => accepted).map(([label, kind]) => `${label} ${kind}`);
    expect(acceptedPairs.sort()).toEqual(TARGET_LABELS.map(label => `${label} valid`));

    // The command line refuses a dry-run import and a rerun attempt for each target.
    expect(cli_refusals.map(([label, refused]) => `${label} ${refused}`).sort()).toEqual(
      TARGET_LABELS.flatMap(label => RELEASE_REFUSED_CASES.map(refused => `${label} ${refused}`)).sort(),
    );
    for (const [label, refused, accepted, eligible] of cli_refusals) {
      expect(accepted, `${label} ${refused}`).toBe(false);
      expect(eligible, `${label} ${refused} signing_eligible`).toBe(false);
    }

    // The release signer list refuses a bundle signed by the dry-run key, for each target.
    expect(signer_refusals.map(([label, kind]) => `${label} ${kind}`).sort()).toEqual(
      TARGET_LABELS.map(label => `${label} other-signers`).sort(),
    );
    for (const [label, kind, accepted, eligible] of signer_refusals) {
      expect(accepted, `${label} ${kind}`).toBe(false);
      expect(eligible, `${label} ${kind} signing_eligible`).toBe(false);
    }

    const checked = await conforms("release", "release-design.cfg", [...observations, ...signer_refusals]);
    expect(checked.exitCode, checked.output).toBe(0);
    expect(checked.distinctStates).toBeGreaterThan(MIN_DISTINCT_STATES);
  },
  120_000,
);

// The model's expected rows: every delivery kind, and the other run's signer list.
// Each receipt is signing_eligible=false, in both modes.
function expectedRows(): Observation[] {
  return TARGET_LABELS.flatMap(label =>
    [...SIX_KINDS, "other-signers"].map((kind): Observation => [label, kind, kind === "valid", false]),
  );
}

function flip(rows: Observation[], label: string, kind: string, accepted?: boolean, eligible?: boolean) {
  const row = rows.find(([l, k]) => l === label && k === kind);
  if (!row) throw new Error(`no row for ${label} ${kind}`);
  if (accepted !== undefined) row[2] = accepted;
  if (eligible !== undefined) row[3] = eligible;
}

test(
  "the model's expected rows conform in both modes",
  async () => {
    for (const config of ["design.cfg", "release-design.cfg"]) {
      const checked = await conforms(`expected-${config}`, config, expectedRows());
      expect(checked.exitCode, checked.output).toBe(0);
    }
  },
  120_000,
);

// Planted receiver bugs. Each one changes one row of the expected table, and the model must reject it.
const RECEIVER_BUGS: [string, string, (rows: Observation[]) => void][] = [
  ["dry-run accepts another signer's bundle", "design.cfg", rows => flip(rows, "mac-arm", "other-signers", true)],
  ["dry-run accepts a release-mode bundle", "design.cfg", rows => flip(rows, "linux-x86", "wrong-mode", true)],
  ["release accepts another signer's bundle", "release-design.cfg", rows => flip(rows, "mac-arm", "other-signers", true)],
  ["release accepts a dry-run bundle", "release-design.cfg", rows => flip(rows, "linux-x86", "wrong-mode", true)],
  ["release receipt claims signing eligibility", "release-design.cfg", rows => flip(rows, "mac-arm", "valid", undefined, true)],
  ["dry-run receipt claims signing eligibility", "design.cfg", rows => flip(rows, "linux-x86", "valid", undefined, true)],
];

for (const [name, config, plant] of RECEIVER_BUGS) {
  test(`the model rejects a planted receiver bug: ${name}`, async () => {
    const rows = expectedRows();
    plant(rows);
    const checked = await conforms(`bug-${config}-${name.replaceAll(/\W+/g, "-")}`, config, rows);
    expect(checked.violated, checked.output).toBe("Conforms");
  }, 120_000);
}
