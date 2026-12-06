// Exhaustive TLC checks of tests/tla/acp/AcpTuiLeader.tla: the base (two TUIs), the
// mixed and fx-acp-only configs, the today config (a TUI with no record), the
// planted bugs with their -others configs, and the witnesses.
// The rows here match the AcpTuiLeader rows in tests/tla/acp/check.sh.
// Each row names a config and its expected verdict:
//   "-"          TLC finds no error (the design, and each -others config)
//   "temporal"   TLC reports a temporal property violated (today, takeover-skipped)
//   an invariant TLC reports that invariant violated (planted bugs and witnesses)
// A row that misses its verdict makes the run exit non-zero. For each row this
// prints the distinct state count, the depth, and the time TLC took.
//
//   bun tests/tla/drivers/acp/tui_leader/check-spec.ts
import { join } from "node:path";
import { SPEC_DIR, outDir, runTlc, tlcToolchain, writeJson } from "./tlc";

const MODULE = "MCAcpTuiLeader.tla";
const SPECS = ["AcpTuiLeader.tla", "AcpJoin.tla", MODULE];

type Row = { config: string; expect: "-" | "temporal" | string };

const ROWS: Row[] = [
  { config: "MCAcpTuiLeader", expect: "-" },
  { config: "AcpTuiLeaderToday", expect: "temporal" },
  { config: "AcpTuiLeaderJoinToday", expect: "-" },
  { config: "AcpTuiLeader-mixed", expect: "-" },
  { config: "AcpTuiLeader-acp-only", expect: "-" },
  { config: "AcpTuiLeader-tui-lock-before-listen", expect: "ListenFirst" },
  { config: "AcpTuiLeader-tui-lock-before-listen-others", expect: "-" },
  { config: "AcpTuiLeader-tui-exit-holding", expect: "NormalExitClears" },
  { config: "AcpTuiLeader-tui-exit-holding-others", expect: "-" },
  { config: "AcpTuiLeader-takeover-skipped", expect: "temporal" },
  { config: "AcpTuiLeader-takeover-skipped-others", expect: "-" },
  { config: "AcpTuiLeader-takeover-own-folder", expect: "LiveFolderKept" },
  { config: "AcpTuiLeader-takeover-own-folder-others", expect: "-" },
  { config: "AcpTuiLeader-joiner-dup", expect: "LoadSeesAll" },
  { config: "AcpTuiLeader-joiner-dup-others", expect: "-" },
  { config: "AcpTuiLeader-copy-outside-lock", expect: "LoadSeesAll" },
  { config: "AcpTuiLeader-copy-outside-lock-others", expect: "-" },
  { config: "AcpTuiLeader-release-before-commit", expect: "CopyHoldsUntilCommit" },
  { config: "AcpTuiLeader-release-before-commit-others", expect: "-" },
  { config: "AcpTuiLeader-release-outside-hold", expect: "CommitAndReleaseTogether" },
  { config: "AcpTuiLeader-release-outside-hold-others", expect: "-" },
  { config: "AcpTuiLeader-delivery-skips-copy", expect: "DropIsNoted" },
  { config: "AcpTuiLeader-delivery-skips-copy-others", expect: "-" },
  { config: "AcpTuiLeader-copy-one-kind", expect: "OwnKind" },
  { config: "AcpTuiLeader-copy-one-kind-others", expect: "-" },
  { config: "AcpTuiLeader-prompt-not-in-copy", expect: "LoadSeesAll" },
  { config: "AcpTuiLeader-prompt-not-in-copy-others", expect: "-" },
  { config: "AcpTuiLeader-command-not-held", expect: "HeldWhileRunning" },
  { config: "AcpTuiLeader-command-not-held-others", expect: "-" },
  { config: "AcpTuiLeader-witness-joined", expect: "WitnessJoined" },
  { config: "AcpTuiLeader-witness-crashed-folder", expect: "WitnessCrashedFolderTaken" },
  { config: "AcpTuiLeader-witness-load-after-drop", expect: "WitnessLoadAfterDrop" },
];

type Result = { config: string; expect: string; ok: boolean; detail: string; states: number | null; depth: number | null; seconds: number };

async function main() {
  tlcToolchain();
  const reportDir = outDir("acp-tui-leader");
  const results: Result[] = [];

  for (const row of ROWS) {
    const cfg = `${row.config}.cfg`;
    const run = await runTlc(join(reportDir, row.config), MODULE, cfg, [...SPECS, cfg], SPEC_DIR, []);
    let ok: boolean;
    let detail: string;
    if (row.expect === "-") {
      ok = run.exitCode === 0 && /No error has been found/.test(run.output);
      detail = ok ? "no error" : `exit ${run.exitCode}`;
    } else if (row.expect === "temporal") {
      ok = run.exitCode !== 0 && /Temporal properties were violated/.test(run.output);
      detail = ok ? "temporal property violated, as required" : `exit ${run.exitCode}`;
    } else {
      ok = run.exitCode !== 0 && run.violated === row.expect;
      detail = ok ? `${row.expect} violated, as required` : `violated ${run.violated ?? "none"}, exit ${run.exitCode}`;
    }
    results.push({
      config: row.config,
      expect: row.expect,
      ok,
      detail,
      states: run.distinctStates,
      depth: run.depth,
      seconds: Math.round(run.durationMs / 100) / 10,
    });
    const tag = ok ? "ok  " : "FAIL";
    console.log(
      `${tag} ${row.config}: ${detail} (distinct states ${run.distinctStates ?? "n/a"}, depth ${run.depth ?? "n/a"}, ${(run.durationMs / 1000).toFixed(1)} s)`,
    );
  }

  writeJson(join(reportDir, "results.json"), results);
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length} of ${results.length} rows as expected; logs and results.json in ${reportDir}`);
  if (failed.length > 0) process.exit(1);
}

await main();
