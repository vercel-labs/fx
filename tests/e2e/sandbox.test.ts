import { afterEach, describe, expect, test } from "bun:test";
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
import { fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx, spawnFxSync } from "./fx-spawn";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText as finalText,
  fakeGatewayToolCall as toolCall,
  startFakeGateway as startGateway,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const FAKE_VERCEL_SCRIPT = resolve(import.meta.dirname, "fixtures", "fake-vercel-cli.ts");

type SandboxEnv = {
  root: string;
  home: string;
  fxHome: string;
  workspace: string;
  fakeBin: string;
  fakeState: string;
  fakeLog: string;
  faultFile: string;
};

const cleanupDirs: string[] = [];
const activeGateways: Array<{ stop(): void }> = [];

afterEach(() => {
  for (const gw of activeGateways.splice(0)) gw.stop();
  for (const dir of cleanupDirs.splice(0)) {
    rmSync(dir, { recursive: true, force: true });
  }
});

function createSandboxEnv(opts: {
  sandboxExecution?: boolean;
  linked?: boolean;
  withEnvLocal?: boolean;
  copyConfig?: unknown;
  extraConfig?: Record<string, unknown>;
  permissionMode?: "ask" | "auto" | "full-access";
} = {}): SandboxEnv {
  const {
    sandboxExecution = true,
    linked = true,
    withEnvLocal = false,
    copyConfig = "all",
    extraConfig = {},
    permissionMode = "full-access",
  } = opts;
  const tempRoot = existsSync("/private/tmp") ? "/private/tmp" : tmpdir();
  const root = realpathSync(mkdtempSync(join(tempRoot, "fx-sandbox-e2e-")));
  cleanupDirs.push(root);

  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  const fakeBin = join(root, "bin");
  const fakeState = join(root, "fake-vercel-state");
  const fakeLog = join(root, "fake-vercel.jsonl");
  const faultFile = join(root, "fake-faults.json");

  mkdirSync(join(fxHome, "sandbox"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(fakeBin, { recursive: true });
  mkdirSync(fakeState, { recursive: true });

  // Wrapper `vercel` script on PATH that invokes fake-vercel-cli.ts through bun.
  const bunPath = process.execPath;
  const wrapperPath = join(fakeBin, "vercel");
  writeFileSync(
    wrapperPath,
    `#!/bin/sh\nexec "${bunPath}" "${FAKE_VERCEL_SCRIPT}" "$@"\n`,
  );
  chmodSync(wrapperPath, 0o755);

  writeFileSync(
    join(fxHome, "settings.json"),
    JSON.stringify({
      permission_mode: permissionMode,
      experimental: { sandbox_execution: sandboxExecution },
    }),
  );

  const sandboxConfig: Record<string, unknown> = { ...extraConfig };
  if (copyConfig !== undefined) sandboxConfig.copy = copyConfig;
  writeFileSync(
    join(fxHome, "sandbox", "config.json"),
    `${JSON.stringify(sandboxConfig, null, 2)}\n`,
  );

  if (linked) {
    const vercelDir = join(fxHome, "sandbox", "vercel");
    mkdirSync(join(vercelDir, ".vercel"), { recursive: true });
    writeFileSync(
      join(vercelDir, ".vercel", "project.json"),
      JSON.stringify({
        projectId: "prj_example_1",
        orgId: "team_example_1",
        projectName: "fx-sandbox",
      }),
    );
    if (withEnvLocal) {
      writeFileSync(join(vercelDir, ".env.local"), 'VERCEL_OIDC_TOKEN="fake-oidc-token"\n');
    }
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

function buildEnv(env: SandboxEnv, overrides: Record<string, string | undefined> = {}) {
  const basePath = process.env.PATH ?? "/usr/bin:/bin";
  return fxChildEnv({
    HOME: env.home,
    FX_HOME: env.fxHome,
    PATH: `${env.fakeBin}:${basePath}`,
    FAKE_VERCEL_STATE: env.fakeState,
    FAKE_VERCEL_LOG: env.fakeLog,
    FAKE_VERCEL_FAULT_FILE: env.faultFile,
    ...overrides,
  });
}

function readCalls(env: SandboxEnv): Array<Record<string, unknown>> {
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
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${path}`);
}

describe("fx sandbox run (PR 3)", () => {
  test("A1: experimental.sandbox_execution off gates fx sandbox run before any CLI call", () => {
    const env = createSandboxEnv({ sandboxExecution: false });
    const res = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(125);
    expect(res.stderr).toContain("experimental.sandbox_execution");
    expect(readCalls(env)).toEqual([]);
  });

  test("A2: unlinked ~/.fx/sandbox/vercel stops before any CLI call and gives link command", () => {
    const env = createSandboxEnv({ linked: false });
    const res = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(125);
    expect(res.stderr).toContain("vercel link");
    expect(res.stderr).toContain(".env.local");
    expect(readCalls(env)).toEqual([]);
  });

  test("A3: deletes .env.local on every fx sandbox command before invoking CLI", () => {
    const env = createSandboxEnv({ linked: true, withEnvLocal: true });
    const envLocal = join(env.fxHome, "sandbox", "vercel", ".env.local");
    expect(existsSync(envLocal)).toBe(true);

    const res = spawnFxSync(["sandbox", "run", "--", "echo ok"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(0);
    expect(res.stdout).toContain("ok");
    expect(existsSync(envLocal)).toBe(false);
    const linkChecks = readCalls(env).filter((c) => c.subcommand === "link_check");
    expect(linkChecks.length).toBeGreaterThan(0);
    for (const check of linkChecks) {
      expect(check.envLocalPresent).toBe(false);
    }
  });

  test("A4: reuses PR 2 copy consent check on every run (headless refuses uncovered folder)", () => {
    const env = createSandboxEnv({ copyConfig: [] });
    const res = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(125);
    expect(res.stderr).toContain(env.workspace);
    expect(res.stderr).toContain("copy");
    expect(readCalls(env)).toEqual([]);
  });

  test("A5 & A6: cold run creates sandbox & streams output; warm run uses at most 1 CLI call", () => {
    const env = createSandboxEnv();
    const cold = spawnFxSync(
      ["sandbox", "run", "--", "echo out-line; echo err-line >&2; exit 7"],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(cold.status).toBe(7);
    expect(cold.stdout).toBe("out-line\n");
    expect(cold.stderr).toContain("err-line");
    expect(cold.stderr).not.toContain("$ setsid");
    expect(cold.stderr).not.toContain("fxstart:");
    expect(cold.stderr).not.toContain("fxexit:");

    // Verify no --scope / --project was passed and --cwd points to ~/.fx/sandbox/vercel.
    const coldCalls = readCalls(env).filter((c) => String(c.subcommand).startsWith("sandbox:"));
    expect(coldCalls.length).toBeGreaterThanOrEqual(2);
    for (const c of coldCalls) {
      expect(c.sawScopeFlag).toBe(false);
      expect(c.sawProjectFlag).toBe(false);
      expect(c.cwd).toBe(join(env.fxHome, "sandbox", "vercel"));
    }

    // Clear log and run warm command: must make AT MOST 1 CLI call!
    rmSync(env.fakeLog, { force: true });
    const warm = spawnFxSync(["sandbox", "run", "--", "true"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);
    const warmCalls = readCalls(env).filter((c) => String(c.subcommand).startsWith("sandbox:"));
    expect(warmCalls.length).toBe(1);
    expect(warmCalls[0]!.subcommand).toBe("sandbox:exec");
  });

  test("A7: command exit 1 returns 1; CLI error exit 1 before start marker returns 125", () => {
    const env = createSandboxEnv();
    const cmdOne = spawnFxSync(["sandbox", "run", "--", "exit 1"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cmdOne.status).toBe(1);

    writeFileSync(env.faultFile, JSON.stringify({ cli_error_before_start: true }));
    const cliErr = spawnFxSync(["sandbox", "run", "--", "echo should-not-run"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cliErr.status).toBe(125);
    expect(cliErr.stderr).toContain("did not run");
  });

  test("A8: SIGTERM stops the remote process group via second exec and exits 143", async () => {
    const env = createSandboxEnv();
    const markerFile = join(env.root, "remote-started.pid");
    const child = spawnFx(
      [
        "sandbox",
        "run",
        "--",
        `sh -c 'echo $$ > "${markerFile}"; sleep 60'`,
      ],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        stdio: ["ignore", "pipe", "pipe"],
      },
    );

    let stderr = "";
    child.stderr?.on("data", (d: Buffer) => {
      stderr += d.toString("utf8");
    });

    await waitForFile(markerFile, 10_000);
    const remotePid = Number(readFileSync(markerFile, "utf8").trim());
    expect(remotePid).toBeGreaterThan(0);

    child.kill("SIGTERM");
    const exitCode: number = await new Promise((resolveExit) => {
      child.on("close", (code) => resolveExit(code ?? -1));
    });
    expect(exitCode).toBe(143);

    // Remote process must be dead (not orphaned after CLI SIGTERM!).
    let stillAlive = true;
    const deadline = Date.now() + 3000;
    while (Date.now() < deadline) {
      try {
        process.kill(remotePid, 0);
        await Bun.sleep(25);
      } catch {
        stillAlive = false;
        break;
      }
    }
    expect(stillAlive).toBe(false);
    // Verify a kill exec was issued.
    const execCalls = readCalls(env).filter((c) => c.subcommand === "sandbox:exec");
    expect(execCalls.some((c) => JSON.stringify(c.argv).includes("kill"))).toBe(true);
    void stderr;
  }, TIMEOUT);

  test("A9: stream drop after start marker kills remote group and exits 255", () => {
    const env = createSandboxEnv();
    // Warm up box first.
    const warm = spawnFxSync(["sandbox", "run", "--", "true"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);

    writeFileSync(env.faultFile, JSON.stringify({ drop_stream_after_start: true }));
    const res = spawnFxSync(["sandbox", "run", "--", "sleep 30"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(255);
    expect(res.stderr).toContain("exit code is unknown");
  });

  test("A10: usage errors exit 2 and --force notes PR 4 copy/block status", () => {
    const env = createSandboxEnv();
    const missingCmd = spawnFxSync(["sandbox", "run"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(missingCmd.status).toBe(2);

    const badFlag = spawnFxSync(["sandbox", "run", "--bogus", "--", "true"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(badFlag.status).toBe(2);

    const forced = spawnFxSync(["sandbox", "run", "--force", "--", "echo ok"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(forced.status).toBe(0);
    expect(forced.stderr).toContain("no copy");
  });

  test("A11: configured env secrets reach remote command without appearing in argv or stderr", () => {
    const secretVal = "fx-e2e-secret-99887766";
    const env = createSandboxEnv({
      extraConfig: { env: ["MY_TEST_SECRET"] },
    });
    const res = spawnFxSync(["sandbox", "run", "--", 'printf "%s" "$MY_TEST_SECRET"'], {
      cwd: env.workspace,
      env: buildEnv(env, { MY_TEST_SECRET: secretVal }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(0);
    expect(res.stdout).toBe(secretVal);
    expect(res.stderr).not.toContain(secretVal);
    const logText = readFileSync(env.fakeLog, "utf8");
    expect(logText).not.toContain(secretVal);
  });

  test("A8b: SIGTERM before start marker writes cancel mark so late exec never runs", async () => {
    const env = createSandboxEnv();
    // Warm up box so exec runs immediately.
    const warm = spawnFxSync(["sandbox", "run", "--", "true"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);

    const ranFile = join(env.root, "late-exec-ran");
    writeFileSync(env.faultFile, JSON.stringify({ delay_before_start_ms: 400 }));
    const child = spawnFx(["sandbox", "run", "--", `sh -c 'touch "${ranFile}"'`], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const execs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec");
      if (execs.length >= 2) break;
      await Bun.sleep(15);
    }
    child.kill("SIGTERM");
    const exitCode: number = await new Promise((r) => child.on("close", (c) => r(c ?? -1)));
    await Bun.sleep(500);
    expect(exitCode).toBe(143);
    expect(existsSync(ranFile)).toBe(false);
  }, TIMEOUT);

  test("A9b: failed remote kill during stop reports M8 and exits 255", async () => {
    const env = createSandboxEnv();
    const pidFile = join(env.root, "killfail.pid");
    writeFileSync(env.faultFile, JSON.stringify({ kill_fail: true }));
    const child = spawnFx(["sandbox", "run", "--", `sh -c 'echo $$ > "${pidFile}"; sleep 10'`], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stderr = "";
    child.stderr?.on("data", (d: Buffer) => {
      stderr += d.toString("utf8");
    });
    await waitForFile(pidFile, 10_000);
    const remotePid = Number(readFileSync(pidFile, "utf8").trim());
    child.kill("SIGTERM");
    const exitCode: number = await new Promise((r) => child.on("close", (c) => r(c ?? -1)));
    try {
      process.kill(-remotePid, "SIGKILL");
    } catch {}
    expect(exitCode).toBe(255);
    expect(stderr).toContain("could not stop the command");
  }, TIMEOUT);

  test("A5b: expired sandbox (404 before start) recreates once and succeeds", () => {
    const env = createSandboxEnv();
    const first = spawnFxSync(["sandbox", "run", "--", "echo first"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(first.status).toBe(0);

    writeFileSync(env.faultFile, JSON.stringify({ not_found_once: true }));
    const recovered = spawnFxSync(["sandbox", "run", "--", "echo recovered"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(recovered.status).toBe(0);
    expect(recovered.stdout).toBe("recovered\n");
  });

  test("A11b (threat): secret env value never leaks to traces, stderr, or CLI argv", () => {
    const secretVal = "fx-threat-canary-secret-424242";
    const traceFile = join(cleanupDirs[0] ?? tmpdir(), "unused");
    void traceFile;
    const env = createSandboxEnv({ extraConfig: { env: ["THREAT_CANARY_TOKEN"] } });
    const tracePath = join(env.root, "fx-trace.log");
    const res = spawnFxSync(["sandbox", "run", "--", 'printf "%s" "$THREAT_CANARY_TOKEN"'], {
      cwd: env.workspace,
      env: buildEnv(env, {
        THREAT_CANARY_TOKEN: secretVal,
        FX_TRACE: "1",
        FX_TRACE_FILE: tracePath,
      }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(0);
    expect(res.stdout).toBe(secretVal);
    expect(res.stderr).not.toContain(secretVal);
    expect(readFileSync(env.fakeLog, "utf8")).not.toContain(secretVal);
    if (existsSync(tracePath)) {
      expect(readFileSync(tracePath, "utf8")).not.toContain(secretVal);
    }
  });

  test("A12: FX_SANDBOX_OWNER isolates sandboxes between agent and shell", () => {
    const env = createSandboxEnv();
    const r1 = spawnFxSync(["sandbox", "run", "--", "echo one"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    const r2 = spawnFxSync(["sandbox", "run", "--", "echo two"], {
      cwd: env.workspace,
      env: buildEnv(env, { FX_SANDBOX_OWNER: "fx:9999@1700000000" }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(r1.status).toBe(0);
    expect(r2.status).toBe(0);
    const creates = readCalls(env).filter((c) => c.subcommand === "sandbox:create");
    expect(creates.length).toBe(2);
    expect(JSON.stringify(creates[0]!.argv)).not.toBe(JSON.stringify(creates[1]!.argv));
  });

  test("A14: shell tool remote runs go through fx sandbox run (replaces PR 1 refusal)", async () => {
    const env = createSandboxEnv({ permissionMode: "full-access" });
    const gw = startGateway([
      toolCall("c1", "shell", {
        action: "run",
        command: "echo hello-from-remote-shell",
        runner: "remote",
      }),
      finalText("done"),
    ]);
    activeGateways.push(gw);

    const basePath = process.env.PATH ?? "/usr/bin:/bin";
    const res = await runFx(["ask", "--no-save", "run echo remotely"], {
      cwd: env.workspace,
      env: {
        HOME: env.home,
        FX_HOME: env.fxHome,
        PATH: `${env.fakeBin}:${basePath}`,
        FAKE_VERCEL_STATE: env.fakeState,
        FAKE_VERCEL_LOG: env.fakeLog,
        FAKE_VERCEL_FAULT_FILE: env.faultFile,
        AI_GATEWAY_API_KEY: "test-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gw.baseUrl,
        FX_GATEWAY_CHAT_URL: gw.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        NO_COLOR: "1",
      },
      timeoutMs: TIMEOUT,
    });
    expect(res.code).toBe(0);
    expect(res.stdout).toContain("done");
    // Check that the model received the remote command's output (not PR 1 refusal).
    const secondReq = JSON.stringify(gw.requests[1]!.body);
    expect(secondReq).toContain("hello-from-remote-shell");
    expect(secondReq).not.toContain("remote runs are not in this build yet");
    // And fake vercel CLI actually ran a sandbox exec!
    const execs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec");
    expect(execs.length).toBeGreaterThanOrEqual(1);
  }, TIMEOUT);

  test("A2 (agent): unlinked remote shell tool call tells agent the vercel link setup flow", async () => {
    const env = createSandboxEnv({ linked: false, permissionMode: "full-access" });
    const gw = startGateway([
      toolCall("c1", "shell", {
        action: "run",
        command: "echo need-setup",
        runner: "remote",
      }),
      finalText("setup needed"),
    ]);
    activeGateways.push(gw);

    const basePath = process.env.PATH ?? "/usr/bin:/bin";
    const res = await runFx(["ask", "--no-save", "run echo remotely"], {
      cwd: env.workspace,
      env: {
        HOME: env.home,
        FX_HOME: env.fxHome,
        PATH: `${env.fakeBin}:${basePath}`,
        FAKE_VERCEL_STATE: env.fakeState,
        FAKE_VERCEL_LOG: env.fakeLog,
        FAKE_VERCEL_FAULT_FILE: env.faultFile,
        AI_GATEWAY_API_KEY: "test-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_GATEWAY_BASE_URL: gw.baseUrl,
        FX_GATEWAY_CHAT_URL: gw.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        NO_COLOR: "1",
      },
      timeoutMs: TIMEOUT,
    });
    expect(res.code).toBe(0);
    const secondReq = JSON.stringify(gw.requests[1]!.body);
    expect(secondReq).toContain("vercel teams ls");
    expect(secondReq).toContain("vercel projects ls");
    expect(secondReq).toContain("fx-sandbox");
    expect(secondReq).toContain("vercel link");
    expect(secondReq).toContain(".env.local");
    expect(readCalls(env)).toEqual([]);
  }, TIMEOUT);

  test("regression: 10 MiB stdout and 1 MiB stderr stream byte-exact without truncation", () => {
    const env = createSandboxEnv();
    const outRes = spawnFxSync(
      [
        "sandbox",
        "run",
        "--",
        "python3 -c 'import sys; u=bytes(range(256))*4096; [sys.stdout.buffer.write(u) for _ in range(10)]'",
      ],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        maxBuffer: 20 * 1024 * 1024,
        timeout: TIMEOUT,
      },
    );
    expect(outRes.status).toBe(0);
    expect(outRes.stdout.length).toBe(10 * 1024 * 1024);

    const errRes = spawnFxSync(
      [
        "sandbox",
        "run",
        "--",
        "python3 -c 'import sys; u=b\"A\"*1023+b\"\\n\"; [sys.stderr.buffer.write(u) for _ in range(1024)]'",
      ],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        maxBuffer: 4 * 1024 * 1024,
        timeout: TIMEOUT,
      },
    );
    expect(errRes.status).toBe(0);
    expect(errRes.stderr.length).toBe(1024 * 1024);
  });

  test("regression: 8 concurrent first runs from empty state create exactly 1 sandbox", async () => {
    const env = createSandboxEnv();
    const runs = Array.from({ length: 8 }, (_, idx) =>
      new Promise<{ code: number; stdout: string; stderr: string }>((resolveRun) => {
        const child = spawnFx(["sandbox", "run", "--", `echo run-${idx}`], {
          cwd: env.workspace,
          env: buildEnv(env),
          stdio: ["ignore", "pipe", "pipe"],
        });
        let stdout = "";
        let stderr = "";
        child.stdout?.on("data", (d: Buffer) => {
          stdout += d.toString("utf8");
        });
        child.stderr?.on("data", (d: Buffer) => {
          stderr += d.toString("utf8");
        });
        child.on("close", (code) => resolveRun({ code: code ?? -1, stdout, stderr }));
      }),
    );
    const results = await Promise.all(runs);
    for (let i = 0; i < results.length; i++) {
      expect(results[i]!.code).toBe(0);
      expect(results[i]!.stdout).toContain(`run-${i}`);
    }
    const creates = readCalls(env).filter((c) => c.subcommand === "sandbox:create");
    expect(creates.length).toBe(1);
  }, TIMEOUT);

  test("security regression (fx/212): relinking after admission refuses run before any CLI call", () => {
    const env = createSandboxEnv();
    // Env was linked to team_test/prj_test; simulate admission pinned to a different destination.
    const res = spawnFxSync(["sandbox", "run", "--", "echo should-not-run"], {
      cwd: env.workspace,
      env: buildEnv(env, { FX_SANDBOX_EXPECTED_DESTINATION: "team_approved/prj_approved" }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(125);
    expect(res.stderr).toContain("destination changed after approval");
    expect(readCalls(env).length).toBe(0);
  }, TIMEOUT);
});
