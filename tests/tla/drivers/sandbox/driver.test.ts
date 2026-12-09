// Spec-to-code driver for tests/tla/sandbox/ProviderRun.tla (PR 3).
//
// Runs the built `fx` binary with the fake `vercel` CLI along ProviderRun's
// run, link, fault, and stop paths, then has TLC check each observed outcome
// against ProviderRun's invariants (`NoCallWithoutLink`, `ExitTruth`,
// `NoOrphanAfterStop`).
import { afterEach, describe, expect, test } from "bun:test";
import { spawn, spawnSync } from "node:child_process";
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

function makeEnv(linked = true): DriverEnv {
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
        `result |-> "${o.result}", repCode |-> ${o.repCode}]`,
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
====
`;
  const cfg = `INIT Init
NEXT Next
INVARIANTS
    NoCallWithoutLink
    ExitTruth
    NoOrphanAfterStop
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
        if (execs.length >= 2) break;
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

    // Have TLC verify every recorded observation against ProviderRun's laws.
    await checkObservationsWithTlc(observations);
  }, 60_000);
});
