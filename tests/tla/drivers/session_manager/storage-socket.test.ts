// The real session manager over its storage socket, judged by the rules of
// tests/tla/session_manager/StorageSocket.tla. storage_socket_lab.zig runs the
// format code (two sessions, a process crash, an open after a torn tail, a
// machine crash) over fx's file system host, then over that host with each
// planted defect, and checks the five rules on the real files as it goes.
// Over the real host every rule must hold. Each defect must break the rule
// that check.sh names for its mutant config and no other, as its -others
// config proves in the model. Linux only: the lab opens /proc/self/fd.
import { expect, test } from "bun:test";
import { mkdtempSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts, testEnvironment, worktree } from "../lib/context";

const TIMEOUT = 600_000;
const RULES = ["AckedSurvive", "RenameWhole", "LockHeldAcrossWrite", "OpenIsClean", "NoLossWithoutCrash"] as const;
type Report = { host: string; runs: number; rules: Record<string, { checks: number; holds: boolean }> };

// Each planted defect and the rule its mutant config must violate, read from
// the model's checker so the driver and the model agree.
function plantedDefects(): Map<string, string> {
  const checker = readFileSync(join(worktree, "tests", "tla", "session_manager", "check.sh"), "utf8");
  const defects = new Map<string, string>();
  for (const match of checker.matchAll(/^StorageSocket StorageSocket-mutant-(\w+) (\w+) -deadlock$/gm)) {
    defects.set(match[1], match[2]);
  }
  return defects;
}

function runLab(lab: string, host: string): Report {
  const folder = mkdtempSync(join(artifacts, `storage-socket-${host}-`));
  const run = Bun.spawnSync([lab, host, folder], { env: testEnvironment({ FX_SOUND: "0" }), stdout: "pipe", stderr: "pipe" });
  const stderr = run.stderr.toString();
  expect(run.exitCode, stderr).toBe(0);
  expect(stderr).toBe("");
  return JSON.parse(run.stdout.toString()) as Report;
}

test.skipIf(process.platform !== "linux")(
  "each planted storage defect breaks only the rule the model names, and the real host keeps every rule",
  () => {
    const build = Bun.spawnSync(["zig", "build", "storage-socket-lab"], { cwd: worktree, stdout: "pipe", stderr: "pipe" });
    expect(build.exitCode, build.stderr.toString()).toBe(0);
    const lab = join(worktree, "zig-out", "bin", "storage-socket-lab");
    const defects = plantedDefects();
    expect([...defects.keys()].sort()).toEqual(
      ["cut_is_noop", "rename_not_atomic", "sync_acks_early", "unlock_before_sync", "write_buffered"],
    );
    for (const host of ["none", ...defects.keys()]) {
      const report = runLab(lab, host);
      expect(report.host).toBe(host);
      for (const rule of RULES) {
        const result = report.rules[rule];
        expect(result.checks, `${host}: ${rule} was never checked`).toBeGreaterThan(0);
        expect(result.holds, `${host}: ${rule}`).toBe(defects.get(host) !== rule);
      }
    }
  },
  TIMEOUT,
);
