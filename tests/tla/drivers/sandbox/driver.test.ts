// Spec-to-code driver for tests/tla/sandbox/ProviderRun.tla (PR 3).
//
// Runs the built `fx` binary with the fake `vercel` CLI along ProviderRun's
// run, link, fault, and stop paths, then has TLC check each observed outcome
// against ProviderRun's invariants (`NoCallWithoutLink`, `ExitTruth`,
// `NoOrphanAfterStop`).
import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync, spawn, spawnSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fxBin, outDir, REPO_ROOT, runTlc, TLA_ROOT } from "../lib/tlc";

const FAKE_VERCEL_SCRIPT = resolve(REPO_ROOT, "tests", "e2e", "fixtures", "fake-vercel-cli.ts");
const SPEC_DIR = join(TLA_ROOT, "sandbox");
const TIMEOUT = 30_000;

const cleanupDirs: string[] = [];

afterEach(() => {
  for (const dir of cleanupDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

type DriverEnv = {
  root: string;
  home: string;
  fxHome: string;
  workspace: string;
  fakeBin: string;
  fakeState: string;
  fakeLog: string;
  faultFile: string;
};

function initGit(dir: string): void {
  const gitEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: "Example",
    GIT_AUTHOR_EMAIL: "example@fx.invalid",
    GIT_COMMITTER_NAME: "Example",
    GIT_COMMITTER_EMAIL: "example@fx.invalid",
  };
  execFileSync("git", ["-C", dir, "init", "-q"], { env: gitEnv });
  writeFileSync(join(dir, "tracked.txt"), "base-line\n");
  execFileSync("git", ["-C", dir, "add", "tracked.txt"], { env: gitEnv });
  execFileSync("git", ["-C", dir, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "init"], { env: gitEnv });
}

function makeEnv(linked = true, withGit = true): DriverEnv {
  const tempRoot = existsSync("/private/tmp") ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, "fx-tla-sandbox-")));
  cleanupDirs.push(root);

  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  const fakeBin = join(root, "bin");
  const fakeState = join(root, "fake-state");
  const fakeLog = join(root, "fake-log.jsonl");
  const faultFile = join(root, "faults.json");

  mkdirSync(join(fxHome, "sandbox"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  if (withGit) initGit(workspace);
  mkdirSync(fakeBin, { recursive: true });
  mkdirSync(fakeState, { recursive: true });

  const wrapper = join(fakeBin, "vercel");
  writeFileSync(wrapper, `#!/bin/sh\nexec "${process.execPath}" "${FAKE_VERCEL_SCRIPT}" "$@"\n`);
  chmodSync(wrapper, 0o755);

  writeFileSync(
    join(fxHome, "settings.json"),
    JSON.stringify({ experimental: { sandbox_execution: true } }),
  );
  writeFileSync(join(fxHome, "sandbox", "config.json"), JSON.stringify({ copy: "all" }));

  if (linked) {
    mkdirSync(join(fxHome, "sandbox", "vercel", ".vercel"), { recursive: true });
    writeFileSync(
      join(fxHome, "sandbox", "vercel", ".vercel", "project.json"),
      JSON.stringify({ projectId: "prj_example_1", orgId: "team_example_1", projectName: "fx-sandbox" }),
    );
  }

  return {
    root,
    home: realpathSync(home),
    fxHome: realpathSync(fxHome),
    workspace: realpathSync(workspace),
    fakeBin: realpathSync(fakeBin),
    fakeState: realpathSync(fakeState),
    fakeLog,
    faultFile,
  };
}

function childEnv(env: DriverEnv): Record<string, string> {
  return {
    HOME: env.home,
    FX_HOME: env.fxHome,
    PATH: `${env.fakeBin}:${process.env.PATH ?? "/usr/bin:/bin"}`,
    FAKE_VERCEL_STATE: env.fakeState,
    FAKE_VERCEL_LOG: env.fakeLog,
    FAKE_VERCEL_FAULT_FILE: env.faultFile,
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

function readCalls(env: DriverEnv): Array<Record<string, unknown>> {
  if (!existsSync(env.fakeLog)) return [];
  return readFileSync(env.fakeLog, "utf8")
    .trim()
    .split("\n")
    .filter(Boolean)
    .map((line) => JSON.parse(line) as Record<string, unknown>);
}

async function waitForFile(path: string, timeoutMs = 10_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (existsSync(path)) return;
    await Bun.sleep(20);
  }
  throw new Error(`timed out waiting for ${path}`);
}

type ObservedOutcome = {
  name: string;
  linked: boolean;
  calledUnlinked: boolean;
  stopReq: boolean;
  sent: boolean;
  wantVer: number;
  remote: "none" | "running" | "exited" | "killed";
  code: number;
  result: "ran" | "125" | "143" | "255";
  repCode: number;
  lostSandbox?: boolean;
  lostLocalEdit?: boolean;
  forceKeptDirty?: boolean;
  plainPulled?: boolean;
};

async function checkObservationsWithTlc(observations: ObservedOutcome[]): Promise<void> {
  const dir = outDir("sandbox-driver");
  cleanupDirs.push(dir);
  const items = observations
    .map(
      (o) =>
        `[name |-> "${o.name}", linked |-> ${o.linked ? "TRUE" : "FALSE"}, ` +
        `calledUnlinked |-> ${o.calledUnlinked ? "TRUE" : "FALSE"}, ` +
        `stopReq |-> ${o.stopReq ? "TRUE" : "FALSE"}, ` +
        `sent |-> ${o.sent ? "TRUE" : "FALSE"}, ` +
        `wantVer |-> ${o.wantVer}, remote |-> "${o.remote}", code |-> ${o.code}, ` +
        `result |-> "${o.result}", repCode |-> ${o.repCode}, ` +
        `lostSandbox |-> ${o.lostSandbox ? "TRUE" : "FALSE"}, ` +
        `lostLocalEdit |-> ${o.lostLocalEdit ? "TRUE" : "FALSE"}, ` +
        `forceKeptDirty |-> ${o.forceKeptDirty ? "TRUE" : "FALSE"}, ` +
        `plainPulled |-> ${o.plainPulled ? "TRUE" : "FALSE"}]`,
    )
    .join(",\n    ");

  const tla = `---- MODULE ObservedCheck ----
EXTENDS Integers, Sequences
Observations == <<
    ${items}
>>
VARIABLE i
Init == i = 1
Next == IF i < Len(Observations) THEN i' = i + 1 ELSE UNCHANGED i
Obs == Observations[i]
NoCallWithoutLink == ~Obs.calledUnlinked
ExitTruth ==
    /\\ Obs.result = "125" => Obs.remote = "none" /\\ ~Obs.sent
    /\\ Obs.result = "ran" => Obs.remote = "exited" /\\ Obs.repCode = Obs.code
    /\\ Obs.result = "143" => Obs.stopReq
    /\\ Obs.result = "255" => Obs.wantVer >= 0
NoOrphanAfterStop ==
    Obs.result \\in {"143", "125"} => Obs.remote # "running"
NoSandboxWorkLost == ~Obs.lostSandbox
NoLostLocalEdit == ~Obs.lostLocalEdit
ForceDiscardsDirty == ~Obs.forceKeptDirty
NoPlainPullWithoutPath == ~Obs.plainPulled
====
`;
  const cfg = `INIT Init
NEXT Next
INVARIANTS
    NoCallWithoutLink
    ExitTruth
    NoOrphanAfterStop
    NoSandboxWorkLost
    NoLostLocalEdit
    ForceDiscardsDirty
    NoPlainPullWithoutPath
`;
  writeFileSync(join(dir, "ObservedCheck.tla"), tla);
  writeFileSync(join(dir, "ObservedCheck.cfg"), cfg);

  const run = await runTlc(dir, "ObservedCheck", "ObservedCheck.cfg", [], SPEC_DIR);
  expect(run.exitCode).toBe(0);
  expect(run.violated).toBeNull();
}

describe("ProviderRun TLA+ driver (PR 3)", () => {
  test("walks built fx through link, exec, fault, stop, and late-exec paths and verifies with TLC", async () => {
    const bin = fxBin();
    const observations: ObservedOutcome[] = [];

    // 1. Unlinked run -> exit 125, zero sandbox CLI calls.
    {
      const env = makeEnv(false);
      const res = spawnSync(bin, ["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      const calls = readCalls(env);
      expect(res.status).toBe(125);
      expect(calls.length).toBe(0);
      observations.push({
        name: "unlinked",
        linked: false,
        calledUnlinked: calls.length > 0,
        stopReq: false,
        sent: false,
        wantVer: -1,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
      });
    }

    // 2. Normal command exit 0 and exit 1 -> ExitTruth.
    {
      const env = makeEnv(true);
      const ok = spawnSync(bin, ["sandbox", "run", "--", "exit 0"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(ok.status).toBe(0);
      observations.push({
        name: "exit_0",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 0,
        remote: "exited",
        code: 0,
        result: "ran",
        repCode: ok.status ?? -1,
      });

      const one = spawnSync(bin, ["sandbox", "run", "--", "exit 1"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(one.status).toBe(1);
      observations.push({
        name: "exit_1",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 0,
        remote: "exited",
        code: 1,
        result: "ran",
        repCode: one.status ?? -1,
      });
    }

    // 3. CLI error exit 1 before start -> exit 125 (never 1).
    {
      const env = makeEnv(true);
      spawnSync(bin, ["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      writeFileSync(env.faultFile, JSON.stringify({ cli_error_before_start: true }));
      const failed = spawnSync(bin, ["sandbox", "run", "--", "echo no"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(failed.status).toBe(125);
      observations.push({
        name: "cli_error_before_start",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: false,
        wantVer: 0,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
      });
    }

    // 4. SIGTERM while running -> remote pgid killed, exit 143.
    {
      const env = makeEnv(true);
      const pidFile = join(env.root, "running.pid");
      const child = spawn(bin, ["sandbox", "run", "--", `sh -c 'echo $$ > "${pidFile}"; sleep 60'`], {
        cwd: env.workspace,
        env: childEnv(env),
        stdio: ["ignore", "pipe", "pipe"],
      });
      await waitForFile(pidFile, 10_000);
      const remotePid = Number(readFileSync(pidFile, "utf8").trim());
      child.kill("SIGTERM");
      const rc: number = await new Promise((r) => child.on("close", (c) => r(c ?? -1)));
      expect(rc).toBe(143);

      let alive = true;
      const deadline = Date.now() + 3000;
      while (Date.now() < deadline) {
        try {
          process.kill(remotePid, 0);
          await Bun.sleep(20);
        } catch {
          alive = false;
          break;
        }
      }
      expect(alive).toBe(false);
      observations.push({
        name: "stop_while_running",
        linked: true,
        calledUnlinked: false,
        stopReq: true,
        sent: true,
        wantVer: 0,
        remote: alive ? "running" : "killed",
        code: 0,
        result: "143",
        repCode: -1,
      });
    }

    // 5. Late exec (Dekker cancel mark before start) -> remote command never runs, exit 143.
    {
      const env = makeEnv(true);
      spawnSync(bin, ["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      const ranFile = join(env.root, "must-not-exist");
      const beforeExecs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec").length;
      writeFileSync(env.faultFile, JSON.stringify({ delay_before_start_ms: 400 }));
      const child = spawn(bin, ["sandbox", "run", "--", `sh -c 'touch "${ranFile}"'`], {
        cwd: env.workspace,
        env: childEnv(env),
        stdio: ["ignore", "pipe", "pipe"],
      });
      // Wait for the exec call to be logged (in flight before start), then SIGTERM.
      const execDeadline = Date.now() + 5000;
      while (Date.now() < execDeadline) {
        const execs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec");
        if (execs.length > beforeExecs) break;
        await Bun.sleep(15);
      }
      child.kill("SIGTERM");
      const rc: number = await new Promise((r) => child.on("close", (c) => r(c ?? -1)));
      await Bun.sleep(500);
      expect(rc).toBe(143);
      expect(existsSync(ranFile)).toBe(false);
      observations.push({
        name: "late_exec_cancelled",
        linked: true,
        calledUnlinked: false,
        stopReq: true,
        sent: true,
        wantVer: 0,
        remote: existsSync(ranFile) ? "running" : "none",
        code: 0,
        result: "143",
        repCode: -1,
      });
    }

    // 6. Stream lost after start -> kills remote group, exits 255.
    {
      const env = makeEnv(true);
      spawnSync(bin, ["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      writeFileSync(env.faultFile, JSON.stringify({ drop_stream_after_start: true }));
      const res = spawnSync(bin, ["sandbox", "run", "--", "sleep 30"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(255);
      observations.push({
        name: "stream_lost",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 0,
        remote: "killed",
        code: 0,
        result: "255",
        repCode: -1,
      });
    }

    // 7. Kill fails during SIGTERM -> exits 255.
    {
      const env = makeEnv(true);
      const pidFile = join(env.root, "killfail.pid");
      writeFileSync(env.faultFile, JSON.stringify({ kill_fail: true }));
      const child = spawn(bin, ["sandbox", "run", "--", `sh -c 'echo $$ > "${pidFile}"; sleep 10'`], {
        cwd: env.workspace,
        env: childEnv(env),
        stdio: ["ignore", "pipe", "pipe"],
      });
      await waitForFile(pidFile, 10_000);
      const remotePid = Number(readFileSync(pidFile, "utf8").trim());
      child.kill("SIGTERM");
      const rc: number = await new Promise((r) => child.on("close", (c) => r(c ?? -1)));
      // Clean up the test's own simulated remote process since kill was faulted.
      try {
        process.kill(-remotePid, "SIGKILL");
      } catch {}
      expect(rc).toBe(255);
      observations.push({
        name: "kill_fails",
        linked: true,
        calledUnlinked: false,
        stopReq: true,
        sent: true,
        wantVer: 0,
        remote: "running",
        code: 0,
        result: "255",
        repCode: -1,
      });
    }

    // 8-11 (PR 4): Dirty block (NoSandboxWorkLost), conflicting pull (NoLostLocalEdit),
    // clean pull unblocks, and --force discards dirty changes (ForceDiscardsDirty).
    {
      const env = makeEnv(true);
      const editSandbox = spawnSync(bin, ["sandbox", "run", "--", "echo sandbox-change > tracked.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(editSandbox.status).toBe(0);

      // 8. Non-force run on dirty copy must block (exit 125) and keep sandbox work.
      const blocked = spawnSync(bin, ["sandbox", "run", "--", "echo should-not-run"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blocked.status).toBe(125);
      expect(blocked.stdout).not.toContain("should-not-run");
      const diffStillThere = spawnSync(bin, ["sandbox", "diff"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(diffStillThere.status).toBe(0);
      expect(diffStillThere.stdout).toContain("+sandbox-change");
      observations.push({
        name: "dirty_block",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: false,
        wantVer: 0,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
        lostSandbox: !diffStillThere.stdout.includes("+sandbox-change"),
      });

      // 9. Conflicting pull must refuse (exit 125) and preserve Mac's edit.
      writeFileSync(join(env.workspace, "tracked.txt"), "mac-conflicting-edit\n");
      const conflictPull = spawnSync(bin, ["sandbox", "pull"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(conflictPull.status).toBe(125);
      const macAfterConflict = readFileSync(join(env.workspace, "tracked.txt"), "utf8");
      expect(macAfterConflict).toBe("mac-conflicting-edit\n");
      observations.push({
        name: "pull_conflict_preserves_mac",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: false,
        wantVer: 1,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
        lostLocalEdit: macAfterConflict !== "mac-conflicting-edit\n",
      });

      // 10. Clean pull applies sandbox edit and unblocks next run.
      writeFileSync(join(env.workspace, "tracked.txt"), "base-line\n");
      const cleanPull = spawnSync(bin, ["sandbox", "pull"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(cleanPull.status).toBe(0);
      expect(readFileSync(join(env.workspace, "tracked.txt"), "utf8")).toBe("sandbox-change\n");
      const afterPullRun = spawnSync(bin, ["sandbox", "run", "--", "cat tracked.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(afterPullRun.status).toBe(0);
      expect(afterPullRun.stdout).toBe("sandbox-change\n");
      observations.push({
        name: "pull_clean_unblocks",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 2,
        remote: "exited",
        code: 0,
        result: "ran",
        repCode: afterPullRun.status ?? -1,
      });

      // 11. `--force` discards dirty sandbox changes cleanly.
      const dirtyAgain = spawnSync(bin, ["sandbox", "run", "--", "echo temp-dirty > extra.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(dirtyAgain.status).toBe(0);
      const forced = spawnSync(bin, ["sandbox", "run", "--force", "--", "test ! -f extra.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(forced.status).toBe(0);
      observations.push({
        name: "force_discards_dirty",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 2,
        remote: "exited",
        code: 0,
        result: "ran",
        repCode: forced.status ?? -1,
        forceKeptDirty: forced.status !== 0,
      });
    }

    // 12-15 (PR 5): Plain-folder one-way copy, disjoint edit preservation,
    // per-file hash conflict block (NoSandboxWorkLost), --force overwrite,
    // and plain pull refusal (NoPlainPullWithoutPath).
    {
      const env = makeEnv(true, false);
      writeFileSync(join(env.workspace, "f1.txt"), "v0-f1\n");
      writeFileSync(join(env.workspace, "f2.txt"), "v0-f2\n");

      // Initial plain copy + sandbox edits f1.txt.
      const initRun = spawnSync(bin, ["sandbox", "run", "--", "cat f1.txt && echo sb-f1 > f1.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(initRun.status).toBe(0);
      expect(initRun.stdout).toBe("v0-f1\n");

      // 12. Disjoint Mac edit to f2.txt copies f2.txt and preserves sandbox's edit to f1.txt.
      writeFileSync(join(env.workspace, "f2.txt"), "v1-f2\n");
      const disjoint = spawnSync(bin, ["sandbox", "run", "--", "cat f1.txt f2.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(disjoint.status).toBe(0);
      expect(disjoint.stdout).toBe("sb-f1\nv1-f2\n");
      observations.push({
        name: "plain_disjoint_edit",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 1,
        remote: "exited",
        code: 0,
        result: "ran",
        repCode: disjoint.status ?? -1,
        lostSandbox: !disjoint.stdout.includes("sb-f1"),
      });

      // 13. Conflicting Mac edit to f1.txt (which sandbox modified) MUST block (125) without overwriting f1.txt.
      writeFileSync(join(env.workspace, "f1.txt"), "mac-f1\n");
      const blocked = spawnSync(bin, ["sandbox", "run", "--", "echo should-not-run"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blocked.status).toBe(125);
      expect(blocked.stdout).not.toContain("should-not-run");
      const checkSb = spawnSync(bin, ["sandbox", "run", "--no-copy", "--", "cat f1.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(checkSb.status).toBe(0);
      expect(checkSb.stdout).toBe("sb-f1\n");
      observations.push({
        name: "plain_conflict_blocks",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: false,
        wantVer: 2,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
        lostSandbox: checkSb.stdout !== "sb-f1\n",
      });

      // 14. Plain `fx sandbox pull` (without paths) MUST refuse (125) on a plain folder.
      const plainPull = spawnSync(bin, ["sandbox", "pull"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(plainPull.status).toBe(125);
      observations.push({
        name: "plain_pull_refused",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: false,
        wantVer: 2,
        remote: "none",
        code: 0,
        result: "125",
        repCode: -1,
        plainPulled: plainPull.status === 0,
      });

      // 15. `--force` overwrites f1.txt in sandbox with Mac's edit.
      const forced = spawnSync(bin, ["sandbox", "run", "--force", "--", "cat f1.txt"], {
        cwd: env.workspace,
        env: childEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(forced.status).toBe(0);
      expect(forced.stdout).toBe("mac-f1\n");
      observations.push({
        name: "plain_force_overwrites",
        linked: true,
        calledUnlinked: false,
        stopReq: false,
        sent: true,
        wantVer: 2,
        remote: "exited",
        code: 0,
        result: "ran",
        repCode: forced.status ?? -1,
        forceKeptDirty: forced.stdout !== "mac-f1\n",
      });
    }

    // Have TLC verify every recorded observation against ProviderRun's laws.
    await checkObservationsWithTlc(observations);
  }, 60_000);
});

describe("SandboxSweep TLA+ driver (PR 6)", () => {
  type SweepObs = {
    name: string;
    removedOtherPrefix: boolean;
    removedLiveBySweep: boolean;
    removedBusy: boolean;
    orphanSnapshotLeft: boolean;
  };

  async function checkSweepWithTlc(observations: SweepObs[]): Promise<void> {
    const dir = outDir("sandbox-sweep-driver");
    cleanupDirs.push(dir);
    const items = observations
      .map(
        (o) =>
          `[name |-> "${o.name}", ` +
          `removedOtherPrefix |-> ${o.removedOtherPrefix ? "TRUE" : "FALSE"}, ` +
          `removedLiveBySweep |-> ${o.removedLiveBySweep ? "TRUE" : "FALSE"}, ` +
          `removedBusy |-> ${o.removedBusy ? "TRUE" : "FALSE"}, ` +
          `orphanSnapshotLeft |-> ${o.orphanSnapshotLeft ? "TRUE" : "FALSE"}]`,
      )
      .join(",\n    ");

    const tla = `---- MODULE ObservedSweepCheck ----
EXTENDS Integers, Sequences
Observations == <<
    ${items}
>>
VARIABLE i
Init == i = 1
Next == IF i < Len(Observations) THEN i' = i + 1 ELSE UNCHANGED i
Obs == Observations[i]
OnlyOwnPrefixRemoved == ~Obs.removedOtherPrefix
LiveWorktreeProtected == ~Obs.removedLiveBySweep
BusyProtected == ~Obs.removedBusy
NoOrphanSnapshots == ~Obs.orphanSnapshotLeft
====
`;
    const cfg = `INIT Init
NEXT Next
INVARIANTS
    OnlyOwnPrefixRemoved
    LiveWorktreeProtected
    BusyProtected
    NoOrphanSnapshots
`;
    writeFileSync(join(dir, "ObservedSweepCheck.tla"), tla);
    writeFileSync(join(dir, "ObservedSweepCheck.cfg"), cfg);
    const run = await runTlc(dir, "ObservedSweepCheck", "ObservedSweepCheck.cfg", [], SPEC_DIR);
    expect(run.exitCode).toBe(0);
    expect(run.violated).toBeNull();
  }

  function seedBox(env: DriverEnv, name: string, status: "running" | "stopped"): void {
    const dir = join(env.fakeState, "boxes", name);
    mkdirSync(join(dir, "fs", "tmp", "fx-sandbox"), { recursive: true });
    mkdirSync(join(dir, "runs"), { recursive: true });
    mkdirSync(join(dir, "home"), { recursive: true });
    writeFileSync(
      join(dir, "meta.json"),
      JSON.stringify({
        name,
        status,
        hasSnapshot: true,
        nonPersistent: true,
        timeout: "30m",
        orgId: "team_example_1",
        projectId: "prj_example_1",
        createdMs: Date.now() - 60_000,
      }),
    );
  }

  function readRemoved(env: DriverEnv): Array<{ name: string; orphanSnapshotLeft: boolean }> {
    const p = join(env.fakeState, "removed.jsonl");
    if (!existsSync(p)) return [];
    return readFileSync(p, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l) as { name: string; orphanSnapshotLeft: boolean });
  }

  test("walks built fx through sweep, remove --gone, busy protection, foreign-prefix refusal, and --all and verifies with TLC", async () => {
    const bin = fxBin();
    const env = makeEnv(true, true);
    const wsGone = join(env.root, "ws-gone");
    const wsNew = join(env.root, "ws-new");
    mkdirSync(wsGone, { recursive: true });
    mkdirSync(wsNew, { recursive: true });
    initGit(wsGone);
    initGit(wsNew);

    const sweepObs: SweepObs[] = [];

    // Create sandboxes for live workspace and wsGone.
    expect(spawnSync(bin, ["sandbox", "run", "--", "true"], { cwd: env.workspace, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT }).status).toBe(0);
    expect(spawnSync(bin, ["sandbox", "run", "--", "true"], { cwd: wsGone, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT }).status).toBe(0);

    const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
    const ownPrefix = `fxs-${hostId.slice(0, 8)}-`;
    const foreign = ["fxa-driver-keep", "fxc-base-driver-keep", "fxs-deadbeef-111122223333"];
    for (const f of foreign) seedBox(env, f, "stopped");
    seedBox(env, `${ownPrefix}aaaaaaaaaaaa`, "stopped");

    // Get live box name.
    const list1 = JSON.parse(
      spawnSync(bin, ["sandbox", "list", "--json"], { cwd: env.workspace, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT }).stdout,
    ) as { sandboxes: Array<{ name: string; root: string }> };
    const liveBox = list1.sandboxes.find((s) => s.root === env.workspace)!.name;

    // Delete wsGone, force CLI to ignore --name-prefix, clear sweep.stamp, and trigger pre-create sweep.
    rmSync(wsGone, { recursive: true, force: true });
    rmSync(join(env.fxHome, "sandbox", "sweep.stamp"), { force: true });
    writeFileSync(env.faultFile, JSON.stringify({ ignore_name_prefix: true }));

    expect(spawnSync(bin, ["sandbox", "run", "--", "true"], { cwd: wsNew, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT }).status).toBe(0);

    const removedAfterSweep = readRemoved(env);
    sweepObs.push({
      name: "pre_create_sweep",
      removedOtherPrefix: foreign.some((f) => !existsSync(join(env.fakeState, "boxes", f))),
      removedLiveBySweep: !existsSync(join(env.fakeState, "boxes", liveBox)),
      removedBusy: false,
      orphanSnapshotLeft: removedAfterSweep.some((r) => r.orphanSnapshotLeft),
    });

    // Explicit remove on foreign prefix must refuse without removing.
    const badRm = spawnSync(bin, ["sandbox", "remove", "fxa-driver-keep"], { cwd: env.workspace, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT });
    expect(badRm.status).toBe(1);
    sweepObs.push({
      name: "refuse_foreign_remove",
      removedOtherPrefix: foreign.some((f) => !existsSync(join(env.fakeState, "boxes", f))),
      removedLiveBySweep: false,
      removedBusy: false,
      orphanSnapshotLeft: readRemoved(env).some((r) => r.orphanSnapshotLeft),
    });

    // Busy protection: hold sandbox lock via running command while `remove --all` runs.
    const busyMarker = join(env.root, "busy-ready");
    const child = spawn(bin, ["sandbox", "run", "--", `echo ok > "${busyMarker}"; sleep 10`], {
      cwd: env.workspace,
      env: childEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
    try {
      await waitForFile(busyMarker);
      const rmAllBusy = spawnSync(bin, ["sandbox", "remove", "--all"], { cwd: env.workspace, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT });
      expect(rmAllBusy.status).toBe(1);
      sweepObs.push({
        name: "busy_protected_during_remove_all",
        removedOtherPrefix: foreign.some((f) => !existsSync(join(env.fakeState, "boxes", f))),
        removedLiveBySweep: false,
        removedBusy: !existsSync(join(env.fakeState, "boxes", liveBox)),
        orphanSnapshotLeft: readRemoved(env).some((r) => r.orphanSnapshotLeft),
      });
    } finally {
      child.kill("SIGTERM");
      await new Promise<void>((r) => child.on("close", () => r()));
    }

    // Final remove --all cleans remaining own sandboxes with snapshots and keeps foreign prefixes.
    const rmAllFinal = spawnSync(bin, ["sandbox", "remove", "--all"], { cwd: env.workspace, env: childEnv(env), encoding: "utf8", timeout: TIMEOUT });
    expect(rmAllFinal.status).toBe(0);
    sweepObs.push({
      name: "remove_all_clean",
      removedOtherPrefix: foreign.some((f) => !existsSync(join(env.fakeState, "boxes", f))),
      removedLiveBySweep: false,
      removedBusy: false,
      orphanSnapshotLeft: readRemoved(env).some((r) => r.orphanSnapshotLeft),
    });

    await checkSweepWithTlc(sweepObs);
  }, 60_000);

  test("PR7 SandboxProtocol: built fx + fake JSON-RPC provider satisfies SandboxProtocol.tla invariants", async () => {
    const bin = fxBin();
    const env = makeEnv(false, true);
    const providerScript = resolve(REPO_ROOT, "tests", "e2e", "fixtures", "fake-sandbox-provider.ts");
    const providerState = join(env.root, "proto-state");
    const providerLog = join(env.root, "proto-log.jsonl");
    const providerFaults = join(env.root, "proto-faults.json");
    mkdirSync(providerState, { recursive: true });

    const wrapper = join(env.fakeBin, "fx-sandbox-tla");
    writeFileSync(wrapper, `#!/bin/sh\nexec "${process.execPath}" "${providerScript}" "$@"\n`);
    chmodSync(wrapper, 0o755);

    writeFileSync(
      join(env.fxHome, "sandbox", "config.json"),
      JSON.stringify({ provider: "tla", copy: "all" }),
    );

    const protoEnv = (extra?: Record<string, string>) => ({
      ...childEnv(env),
      FAKE_PROVIDER_STATE: providerState,
      FAKE_PROVIDER_LOG: providerLog,
      FAKE_PROVIDER_FAULT_FILE: providerFaults,
      FAKE_PROVIDER_NAME: "tla",
      AI_GATEWAY_API_KEY: "tla-secret-gateway-key",
      OPENAI_API_KEY: "tla-secret-openai-key",
      ...extra,
    });

    const readEvents = () =>
      existsSync(providerLog)
        ? readFileSync(providerLog, "utf8")
            .trim()
            .split("\n")
            .filter(Boolean)
            .map((l) => JSON.parse(l) as Record<string, unknown>)
        : [];

    type ProtoObs = {
      name: string;
      leakedModelKey: boolean;
      exitCode: number;
      remoteAliveAfter143: boolean;
      providerBroken: boolean;
      foreignRemoved: boolean;
    };
    const obs: ProtoObs[] = [];

    // 1. Normal exec + secret check
    const okRun = spawnSync(bin, ["sandbox", "run", "--", "echo tla-ok"], {
      cwd: env.workspace,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(okRun.status).toBe(0);
    const startup = readEvents().find((e) => e.event === "startup") as { envKeys: string[] };
    obs.push({
      name: "normal_exec",
      leakedModelKey:
        startup.envKeys.includes("AI_GATEWAY_API_KEY") || startup.envKeys.includes("OPENAI_API_KEY"),
      exitCode: okRun.status ?? -1,
      remoteAliveAfter143: false,
      providerBroken: false,
      foreignRemoved: false,
    });

    // 2. Kill during exec -> 143 and remote process group gone
    const pidFile = join(env.root, "tla-remote.pid");
    const readyFile = join(env.root, "tla-ready");
    const child = spawn(
      bin,
      ["sandbox", "run", "--", `sh -c 'sleep 30 & echo $! > "${pidFile}"; echo r > "${readyFile}"; wait'`],
      { cwd: env.workspace, env: protoEnv(), stdio: ["ignore", "pipe", "pipe"] },
    );
    await waitForFile(readyFile);
    child.kill("SIGTERM");
    const stopCode = await new Promise<number | null>((r) => child.on("close", (c) => r(c)));
    const rPid = Number.parseInt(readFileSync(pidFile, "utf8").trim(), 10);
    let rAlive = true;
    try {
      process.kill(rPid, 0);
    } catch {
      rAlive = false;
    }
    obs.push({
      name: "kill_during_exec",
      leakedModelKey: false,
      exitCode: stopCode ?? -1,
      remoteAliveAfter143: stopCode === 143 && rAlive,
      providerBroken: false,
      foreignRemoved: false,
    });

    // 3. Provider crash mid-exec -> exit 255
    writeFileSync(providerFaults, JSON.stringify({ crash_mid_exec: true }));
    const crashRun = spawnSync(bin, ["sandbox", "run", "--", "echo crash"], {
      cwd: env.workspace,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    obs.push({
      name: "provider_crash",
      leakedModelKey: false,
      exitCode: crashRun.status ?? -1,
      remoteAliveAfter143: false,
      providerBroken: true,
      foreignRemoved: false,
    });

    // 4. Bad JSON frame -> exit 255
    writeFileSync(providerFaults, JSON.stringify({ bad_json_init: true }));
    const badRun = spawnSync(bin, ["sandbox", "run", "--", "echo bad"], {
      cwd: env.workspace,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    obs.push({
      name: "bad_frame",
      leakedModelKey: false,
      exitCode: badRun.status ?? -1,
      remoteAliveAfter143: false,
      providerBroken: true,
      foreignRemoved: false,
    });

    // 5. Sweep with adversarial foreign-prefix leak -> foreign untouched
    writeFileSync(providerFaults, JSON.stringify({ leak_foreign_prefix: true }));
    mkdirSync(join(providerState, "boxes", "fxa-foreign000001"), { recursive: true });
    writeFileSync(
      join(providerState, "boxes", "fxa-foreign000001", "meta.json"),
      JSON.stringify({ name: "fxa-foreign000001", status: "stopped", created_ms: Date.now() }),
    );
    const rmAll = spawnSync(bin, ["sandbox", "remove", "--all"], {
      cwd: env.workspace,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmAll.status).toBe(0);
    obs.push({
      name: "protocol_sweep_prefix",
      leakedModelKey: false,
      exitCode: rmAll.status ?? -1,
      remoteAliveAfter143: false,
      providerBroken: false,
      foreignRemoved: !existsSync(join(providerState, "boxes", "fxa-foreign000001")),
    });

    // Check all observed protocol outcomes with TLC!
    const dir = outDir("sandbox-protocol-driver");
    cleanupDirs.push(dir);
    const items = obs
      .map(
        (o) =>
          `[name |-> "${o.name}", leakedModelKey |-> ${o.leakedModelKey ? "TRUE" : "FALSE"}, ` +
          `exitCode |-> ${o.exitCode}, remoteAliveAfter143 |-> ${o.remoteAliveAfter143 ? "TRUE" : "FALSE"}, ` +
          `providerBroken |-> ${o.providerBroken ? "TRUE" : "FALSE"}, ` +
          `foreignRemoved |-> ${o.foreignRemoved ? "TRUE" : "FALSE"}]`,
      )
      .join(",\n    ");
    const tla = `---- MODULE ObservedProtocolCheck ----
EXTENDS Integers, Sequences
Observations == <<
    ${items}
>>
VARIABLE i
Init == i = 1
Next == IF i < Len(Observations) THEN i' = i + 1 ELSE UNCHANGED i
Obs == Observations[i]
NoModelKeyInProviderEnv == ~Obs.leakedModelKey
NoOrphanOnExit143 == ~Obs.remoteAliveAfter143
CrashOrBadFrameExits255 == Obs.providerBroken => Obs.exitCode = 255
SweepOnlyOwnPrefix == ~Obs.foreignRemoved
====
`;
    const cfg = `INIT Init
NEXT Next
INVARIANTS
    NoModelKeyInProviderEnv
    NoOrphanOnExit143
    CrashOrBadFrameExits255
    SweepOnlyOwnPrefix
`;
    writeFileSync(join(dir, "ObservedProtocolCheck.tla"), tla);
    writeFileSync(join(dir, "ObservedProtocolCheck.cfg"), cfg);
    const res = await runTlc(dir, "ObservedProtocolCheck", "ObservedProtocolCheck.cfg", [], SPEC_DIR);
    expect(res.exitCode).toBe(0);
    expect(res.violated).toBeNull();
  }, 60_000);

  test("PR9 SandboxBase: built fx + fake JSON-RPC provider satisfies SandboxBase.tla invariants", async () => {
    const bin = fxBin();
    const env = makeEnv(false, true);
    const providerScript = resolve(REPO_ROOT, "tests", "e2e", "fixtures", "fake-sandbox-provider.ts");
    const providerState = join(env.root, "base-proto-state");
    const providerLog = join(env.root, "base-proto-log.jsonl");
    const providerFaults = join(env.root, "base-proto-faults.json");
    mkdirSync(providerState, { recursive: true });

    const wrapper = join(env.fakeBin, "fx-sandbox-tla-base");
    writeFileSync(wrapper, `#!/bin/sh\nexec "${process.execPath}" "${providerScript}" "$@"\n`);
    chmodSync(wrapper, 0o755);

    const cfgPath = join(env.fxHome, "sandbox", "config.json");
    writeFileSync(cfgPath, JSON.stringify({ provider: "tla-base", copy: "all" }));

    const protoEnv = (extra?: Record<string, string>) => ({
      ...childEnv(env),
      FAKE_PROVIDER_STATE: providerState,
      FAKE_PROVIDER_LOG: providerLog,
      FAKE_PROVIDER_FAULT_FILE: providerFaults,
      FAKE_PROVIDER_NAME: "tla-base",
      ...extra,
    });

    const readEvents = () =>
      existsSync(providerLog)
        ? readFileSync(providerLog, "utf8")
            .trim()
            .split("\n")
            .filter(Boolean)
            .map((l) => JSON.parse(l) as Record<string, unknown>)
        : [];

    type BaseObs = {
      name: string;
      failedSetupSaved: boolean;
      replacedOldStillAlive: boolean;
      usedForeignSnap: boolean;
      deletedForeignSnap: boolean;
      goneBaseNotRefused: boolean;
      copyUploadedOnGone: boolean;
    };
    const obs: BaseObs[] = [];

    // 1. Setup + save snap1 + create fresh worktree from snap1.
    expect(
      spawnSync(bin, ["sandbox", "run", "--no-copy", "--no-snapshot", "--", "printf v1 > /tmp/b.txt"], {
        cwd: env.workspace,
        env: protoEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    expect(
      spawnSync(bin, ["sandbox", "snapshot", "save"], {
        cwd: env.workspace,
        env: protoEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    const snap1 = (JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot: { id: string } }).snapshot.id;
    expect(existsSync(join(providerState, "snapshots", snap1, "fs"))).toBe(true);

    // 2. Failed snapshot save keeps old base snap1 untouched.
    expect(
      spawnSync(bin, ["sandbox", "run", "--no-copy", "--no-snapshot", "--", "printf v2 > /tmp/b.txt"], {
        cwd: env.workspace,
        env: protoEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    writeFileSync(providerFaults, JSON.stringify({ snapshot_create_fail: true }));
    const failSave = spawnSync(bin, ["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(failSave.status).toBe(125);
    const afterFailId = (JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: { id: string } }).snapshot?.id;
    obs.push({
      name: "failed_save",
      failedSetupSaved: afterFailId !== snap1 || !existsSync(join(providerState, "snapshots", snap1, "fs")),
      replacedOldStillAlive: false,
      usedForeignSnap: false,
      deletedForeignSnap: false,
      goneBaseNotRefused: false,
      copyUploadedOnGone: false,
    });
    writeFileSync(providerFaults, JSON.stringify({}));

    // 3. Replace snap1 with snap2 -> snap1 deleted, snap2 alive.
    expect(
      spawnSync(bin, ["sandbox", "snapshot", "save"], {
        cwd: env.workspace,
        env: protoEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    const snap2 = (JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot: { id: string } }).snapshot.id;
    obs.push({
      name: "replace_own_base",
      failedSetupSaved: false,
      replacedOldStillAlive: existsSync(join(providerState, "snapshots", snap1, "fs")) || !existsSync(join(providerState, "snapshots", snap2, "fs")),
      usedForeignSnap: false,
      deletedForeignSnap: false,
      goneBaseNotRefused: false,
      copyUploadedOnGone: false,
    });

    // 4. Gone base stops with exit 125 BEFORE any fs/upload.
    rmSync(join(providerState, "snapshots", snap2), { recursive: true, force: true });
    const wtGone = join(env.root, "wt-tla-gone");
    mkdirSync(wtGone, { recursive: true });
    writeFileSync(join(wtGone, "f.txt"), "data\n");
    const evBeforeGone = readEvents().length;
    const goneRes = spawnSync(bin, ["sandbox", "run", "--", "echo no"], {
      cwd: wtGone,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    const evGone = readEvents().slice(evBeforeGone);
    obs.push({
      name: "gone_base",
      failedSetupSaved: false,
      replacedOldStillAlive: false,
      usedForeignSnap: false,
      deletedForeignSnap: false,
      goneBaseNotRefused: goneRes.status !== 125,
      copyUploadedOnGone: evGone.some((e) => e.method === "fs/upload"),
    });

    // 5. Foreign host/project snapshot is never used for create and never deleted.
    const foreignId = "snap_tla_foreign";
    mkdirSync(join(providerState, "snapshots", foreignId, "fs"), { recursive: true });
    writeFileSync(join(providerState, "snapshots", foreignId, "fs", "foreign.mark"), "bad\n");
    writeFileSync(
      cfgPath,
      JSON.stringify({
        provider: "tla-base",
        copy: "all",
        snapshot: {
          id: foreignId,
          host_id: "ffffffffffffffff",
          provider: "tla-base",
          destination: "team_other/prj_other",
        },
      }),
    );
    const wtFor = join(env.root, "wt-tla-foreign");
    mkdirSync(wtFor, { recursive: true });
    writeFileSync(join(wtFor, "g.txt"), "g\n");
    const evBeforeFor = readEvents().length;
    const forRun = spawnSync(bin, ["sandbox", "run", "--", "test ! -f /foreign.mark"], {
      cwd: wtFor,
      env: protoEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(forRun.status).toBe(0);
    const evFor = readEvents().slice(evBeforeFor);
    const usedForeign = evFor.some(
      (e) => e.method === "sandbox/create" && (e.params as Record<string, unknown> | undefined)?.snapshot === foreignId,
    );
    expect(
      spawnSync(bin, ["sandbox", "snapshot", "save"], {
        cwd: wtFor,
        env: protoEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    obs.push({
      name: "foreign_snapshot",
      failedSetupSaved: false,
      replacedOldStillAlive: false,
      usedForeignSnap: usedForeign,
      deletedForeignSnap: !existsSync(join(providerState, "snapshots", foreignId, "fs")),
      goneBaseNotRefused: false,
      copyUploadedOnGone: false,
    });

    const dir = outDir("sandbox-base-driver");
    cleanupDirs.push(dir);
    const items = obs
      .map(
        (o) =>
          `[name |-> "${o.name}", failedSetupSaved |-> ${o.failedSetupSaved ? "TRUE" : "FALSE"}, ` +
          `replacedOldStillAlive |-> ${o.replacedOldStillAlive ? "TRUE" : "FALSE"}, ` +
          `usedForeignSnap |-> ${o.usedForeignSnap ? "TRUE" : "FALSE"}, ` +
          `deletedForeignSnap |-> ${o.deletedForeignSnap ? "TRUE" : "FALSE"}, ` +
          `goneBaseNotRefused |-> ${o.goneBaseNotRefused ? "TRUE" : "FALSE"}, ` +
          `copyUploadedOnGone |-> ${o.copyUploadedOnGone ? "TRUE" : "FALSE"}]`,
      )
      .join(",\n    ");
    const tla = `---- MODULE ObservedBaseCheck ----
EXTENDS Integers, Sequences
Observations == <<
    ${items}
>>
VARIABLE i
Init == i = 1
Next == IF i < Len(Observations) THEN i' = i + 1 ELSE UNCHANGED i
Obs == Observations[i]
FailedSetupKeepsOldBase == ~Obs.failedSetupSaved
ReplacedOwnBaseRemoved == ~Obs.replacedOldStillAlive
NoForeignSnapshotCreate == ~Obs.usedForeignSnap /\\ ~Obs.deletedForeignSnap
GoneBaseStopsBeforeCopy == ~Obs.goneBaseNotRefused /\\ ~Obs.copyUploadedOnGone
====
`;
    const cfg = `INIT Init
NEXT Next
INVARIANTS
    FailedSetupKeepsOldBase
    ReplacedOwnBaseRemoved
    NoForeignSnapshotCreate
    GoneBaseStopsBeforeCopy
`;
    writeFileSync(join(dir, "ObservedBaseCheck.tla"), tla);
    writeFileSync(join(dir, "ObservedBaseCheck.cfg"), cfg);
    const res = await runTlc(dir, "ObservedBaseCheck", "ObservedBaseCheck.cfg", [], SPEC_DIR);
    expect(res.exitCode).toBe(0);
    expect(res.violated).toBeNull();
  }, 60_000);
});
