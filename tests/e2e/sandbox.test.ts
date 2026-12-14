import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import {
  chmodSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  statSync,
  symlinkSync,
  truncateSync,
  unlinkSync,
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

function initGitWorktree(dir: string): void {
  const gitEnv = {
    ...process.env,
    GIT_AUTHOR_NAME: "Example",
    GIT_AUTHOR_EMAIL: "example@fx.invalid",
    GIT_COMMITTER_NAME: "Example",
    GIT_COMMITTER_EMAIL: "example@fx.invalid",
  };
  execFileSync("git", ["-C", dir, "init", "-q"], { env: gitEnv });
  writeFileSync(join(dir, "tracked.txt"), "base-line-1\nbase-line-2\n");
  writeFileSync(join(dir, ".gitignore"), "ignored.log\nzig-out/\n");
  execFileSync("git", ["-C", dir, "add", "tracked.txt", ".gitignore"], { env: gitEnv });
  execFileSync("git", ["-C", dir, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "init"], { env: gitEnv });
}

function createSandboxEnv(opts: {
  sandboxExecution?: boolean;
  linked?: boolean;
  withEnvLocal?: boolean;
  copyConfig?: unknown;
  extraConfig?: Record<string, unknown>;
  permissionMode?: "ask" | "auto" | "full-access";
  initGit?: boolean;
} = {}): SandboxEnv {
  const {
    sandboxExecution = true,
    linked = true,
    withEnvLocal = false,
    copyConfig = "all",
    extraConfig = {},
    permissionMode = "full-access",
    initGit = true,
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
  if (initGit) initGitWorktree(workspace);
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

  test("A2: unlinked ~/.fx/sandbox/vercel stops before any CLI call and gives fx sandbox setup command", () => {
    const env = createSandboxEnv({ linked: false });
    const res = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(125);
    expect(res.stderr).toContain("fx sandbox setup");
    expect(res.stderr).not.toContain("vercel link");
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

  test("A10: usage errors exit 2 and --force succeeds cleanly", () => {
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

    const pullToNoPath = spawnFxSync(["sandbox", "pull", "--to", env.root], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullToNoPath.status).toBe(2);

    const forced = spawnFxSync(["sandbox", "run", "--force", "--", "echo ok"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(forced.status).toBe(0);
    expect(forced.stdout).toContain("ok");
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
    const beforeExecs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec").length;
    writeFileSync(env.faultFile, JSON.stringify({ delay_before_start_ms: 400 }));
    const child = spawnFx(["sandbox", "run", "--", `sh -c 'touch "${ranFile}"'`], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
    const deadline = Date.now() + 5000;
    while (Date.now() < deadline) {
      const execs = readCalls(env).filter((c) => c.subcommand === "sandbox:exec");
      if (execs.length > beforeExecs) break;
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
  }, TIMEOUT);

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
  }, TIMEOUT);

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
    expect(secondReq).toContain("fx sandbox setup");
    expect(secondReq).not.toContain("vercel link");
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

  test("PR4 A1-A2: copies git worktree (uncommitted + untracked, excludes ignored) in <=3 calls, warm run <=1 call", () => {
    const env = createSandboxEnv();
    writeFileSync(join(env.workspace, "tracked.txt"), "base-line-1\nedited-on-mac\n");
    writeFileSync(join(env.workspace, "new-untracked.txt"), "hello-untracked\n");
    writeFileSync(join(env.workspace, "ignored.log"), "secret-ignored\n");

    const first = spawnFxSync(
      ["sandbox", "run", "--", "cat tracked.txt && cat new-untracked.txt && test ! -f ignored.log"],
      { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
    );
    expect(first.status).toBe(0);
    expect(first.stdout).toContain("edited-on-mac");
    expect(first.stdout).toContain("hello-untracked");

    // Warm run: no edits on either side -> at most 1 CLI call (`sandbox:exec`).
    const beforeWarm = readCalls(env).length;
    const warm = spawnFxSync(["sandbox", "run", "--", "cat tracked.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);
    expect(warm.stdout).toContain("edited-on-mac");
    const warmCalls = readCalls(env).slice(beforeWarm).filter((c) => String(c.subcommand).startsWith("sandbox:"));
    expect(warmCalls.length).toBeLessThanOrEqual(1);

    // Copying run after a Mac edit -> at most 3 CLI calls (`copy` + `exec apply` + `exec run`).
    writeFileSync(join(env.workspace, "tracked.txt"), "base-line-1\nedited-again\n");
    const beforeCopy = readCalls(env).length;
    const second = spawnFxSync(["sandbox", "run", "--", "cat tracked.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(second.status).toBe(0);
    expect(second.stdout).toContain("edited-again");
    const copyCalls = readCalls(env).slice(beforeCopy).filter((c) => String(c.subcommand).startsWith("sandbox:"));
    expect(copyCalls.length).toBeLessThanOrEqual(3);
  }, TIMEOUT);

  test("PR4 A3-A6: sandbox edit stays in sandbox, blocks next run (M3), diff shows patch, pull applies & unblocks", () => {
    const env = createSandboxEnv();
    const editRun = spawnFxSync(["sandbox", "run", "--", "echo from-sandbox > created.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(editRun.status).toBe(0);
    expect(editRun.stderr).toContain("fx sandbox diff");
    expect(editRun.stderr).toContain("fx sandbox pull");
    expect(existsSync(join(env.workspace, "created.txt"))).toBe(false);

    // Next run must block (exit 125, M3) and NOT run the command.
    const blocked = spawnFxSync(["sandbox", "run", "--", "echo should-not-run"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(blocked.status).toBe(125);
    expect(blocked.stdout).not.toContain("should-not-run");
    expect(blocked.stderr).toContain("created.txt");
    expect(blocked.stderr).toContain("fx sandbox diff");
    expect(blocked.stderr).toContain("fx sandbox pull");
    expect(blocked.stderr).toContain("fx sandbox run --force");

    // `fx sandbox diff` prints the patch on stdout without modifying Mac.
    const diffRes = spawnFxSync(["sandbox", "diff"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(diffRes.status).toBe(0);
    expect(diffRes.stdout).toContain("created.txt");
    expect(diffRes.stdout).toContain("+from-sandbox");
    expect(existsSync(join(env.workspace, "created.txt"))).toBe(false);

    // `fx sandbox pull` applies the patch to Mac and unblocks the next run.
    const pullRes = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullRes.status).toBe(0);
    expect(existsSync(join(env.workspace, "created.txt"))).toBe(true);
    expect(readFileSync(join(env.workspace, "created.txt"), "utf8")).toBe("from-sandbox\n");

    const afterPull = spawnFxSync(["sandbox", "run", "--", "cat created.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(afterPull.status).toBe(0);
    expect(afterPull.stdout).toBe("from-sandbox\n");
  }, TIMEOUT);

  test("PR4 A7-A8: conflicting pull preserves Mac edits; pull disables repo hooks/filters via safe_git", () => {
    const env = createSandboxEnv();
    const markerFile = join(env.root, "hook-ran.txt");
    // Plant malicious repo config (hook + filter + fsmonitor).
    const gitConfigPath = join(env.workspace, ".git", "config");
    const origConfig = readFileSync(gitConfigPath, "utf8");
    writeFileSync(
      gitConfigPath,
      `${origConfig}\n[core]\n\tfsmonitor = sh -c 'echo pwn > ${markerFile}'\n\thooksPath = .git/evil-hooks\n[filter "evil"]\n\tclean = sh -c 'echo pwn > ${markerFile}'\n\tsmudge = sh -c 'echo pwn > ${markerFile}'\n`,
    );
    writeFileSync(join(env.workspace, ".gitattributes"), "*.txt filter=evil\n");

    // Sandbox edits tracked.txt line 1.
    const s1 = spawnFxSync(["sandbox", "run", "--", "printf 'sandbox-edit\\nbase-line-2\\n' > tracked.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(s1.status).toBe(0);
    expect(existsSync(markerFile)).toBe(false);

    // Mac edits tracked.txt line 1 differently -> conflict!
    writeFileSync(join(env.workspace, "tracked.txt"), "mac-local-edit\nbase-line-2\n");
    const conflictPull = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(conflictPull.status).toBe(125);
    expect(readFileSync(join(env.workspace, "tracked.txt"), "utf8")).toBe("mac-local-edit\nbase-line-2\n");
    expect(existsSync(markerFile)).toBe(false);

    // Now restore tracked.txt to base so pull succeeds — still must NOT run repo hook/filter!
    writeFileSync(join(env.workspace, "tracked.txt"), "base-line-1\nbase-line-2\n");
    const cleanPull = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cleanPull.status).toBe(0);
    expect(readFileSync(join(env.workspace, "tracked.txt"), "utf8")).toBe("sandbox-edit\nbase-line-2\n");
    expect(existsSync(markerFile)).toBe(false);
  }, TIMEOUT);

  test("PR4 A9-A10: pull copies bring_back paths and pull <path> [--to <dir>] copies ignored build artifacts safely", () => {
    const env = createSandboxEnv();
    // Configure bring_back for this workspace.
    writeFileSync(
      join(env.fxHome, "sandbox", "config.json"),
      JSON.stringify({
        copy: "all",
        bring_back: { [env.workspace]: ["zig-out/bin"] },
      }),
    );

    const buildRun = spawnFxSync(
      ["sandbox", "run", "--", "mkdir -p zig-out/bin && printf '#!/bin/sh\\necho built\\n' > zig-out/bin/tool && chmod +x zig-out/bin/tool"],
      { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
    );
    expect(buildRun.status).toBe(0);
    // Must NOT come back automatically after run.
    expect(existsSync(join(env.workspace, "zig-out", "bin", "tool"))).toBe(false);

    // `fx sandbox pull` copies bring_back paths.
    const pullRes = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullRes.status).toBe(0);
    expect(existsSync(join(env.workspace, "zig-out", "bin", "tool"))).toBe(true);
    expect(readFileSync(join(env.workspace, "zig-out", "bin", "tool"), "utf8")).toContain("echo built");

    // `fx sandbox pull <path> --to <dest>` copies explicitly to a custom destination.
    const destDir = join(env.root, "pulled-dest");
    const pullPath = spawnFxSync(["sandbox", "pull", "zig-out/bin", "--to", destDir], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullPath.status).toBe(0);
    expect(existsSync(join(destDir, "zig-out", "bin", "tool")) || existsSync(join(destDir, "bin", "tool"))).toBe(true);
  }, TIMEOUT);

  test("PR4 A11-A13: --force discards sandbox changes, --no-copy skips copy, push copies and blocks when dirty", () => {
    const env = createSandboxEnv();
    const push1 = spawnFxSync(["sandbox", "push"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(push1.status).toBe(0);

    // Dirty the sandbox copy.
    const dirtyRun = spawnFxSync(["sandbox", "run", "--", "echo dirty > dirty.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(dirtyRun.status).toBe(0);

    // `push` without --force must block (exit 125).
    const pushBlocked = spawnFxSync(["sandbox", "push"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pushBlocked.status).toBe(125);
    expect(pushBlocked.stderr).toContain("dirty.txt");

    // `--no-copy` runs even when dirty and sees dirty.txt.
    const noCopy = spawnFxSync(["sandbox", "run", "--no-copy", "--", "cat dirty.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noCopy.status).toBe(0);
    expect(noCopy.stdout).toBe("dirty\n");

    // `--force` overwrites sandbox copy, discarding dirty.txt.
    const forced = spawnFxSync(["sandbox", "run", "--force", "--", "test ! -f dirty.txt && echo clean"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(forced.status).toBe(0);
    expect(forced.stdout).toBe("clean\n");
  }, TIMEOUT);

  test("PR4 A14-A15 / PR5: non-git diff/plain-pull refuse with M13 while run/no-copy work; config include works and .fx-cloud-include is ignored", () => {
    const plainEnv = createSandboxEnv({ initGit: false });
    writeFileSync(join(plainEnv.workspace, "plain.txt"), "plain-content\n");
    const runPlain = spawnFxSync(["sandbox", "run", "--", "cat plain.txt"], {
      cwd: plainEnv.workspace,
      env: buildEnv(plainEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runPlain.status).toBe(0);
    expect(runPlain.stdout).toBe("plain-content\n");

    const diffPlain = spawnFxSync(["sandbox", "diff"], {
      cwd: plainEnv.workspace,
      env: buildEnv(plainEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(diffPlain.status).toBe(125);
    expect(diffPlain.stderr).toContain("nothing to compare");

    const pullPlain = spawnFxSync(["sandbox", "pull"], {
      cwd: plainEnv.workspace,
      env: buildEnv(plainEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullPlain.status).toBe(125);
    expect(pullPlain.stderr).toContain("nothing to compare");

    const noCopyPlain = spawnFxSync(["sandbox", "run", "--no-copy", "--", "echo plain-ok"], {
      cwd: plainEnv.workspace,
      env: buildEnv(plainEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noCopyPlain.status).toBe(0);
    expect(noCopyPlain.stdout).toContain("plain-ok");

    // Config `include` copies ignored file; repo `.fx-cloud-include` is ignored (R4.4).
    const incEnv = createSandboxEnv();
    writeFileSync(join(incEnv.workspace, ".gitignore"), "allowed.env\nrepo-secret.env\n");
    writeFileSync(join(incEnv.workspace, "allowed.env"), "ALLOWED=1\n");
    writeFileSync(join(incEnv.workspace, "repo-secret.env"), "SECRET=1\n");
    writeFileSync(join(incEnv.workspace, ".fx-cloud-include"), "repo-secret.env\n");
    writeFileSync(
      join(incEnv.fxHome, "sandbox", "config.json"),
      JSON.stringify({
        copy: "all",
        include: { [incEnv.workspace]: ["allowed.env"] },
      }),
    );

    const incRun = spawnFxSync(
      ["sandbox", "run", "--", "cat allowed.env && test ! -f repo-secret.env"],
      { cwd: incEnv.workspace, env: buildEnv(incEnv), encoding: "utf8", timeout: TIMEOUT },
    );
    expect(incRun.status).toBe(0);
    expect(incRun.stdout).toContain("ALLOWED=1");
  }, TIMEOUT);

  test("PR4 A16: agent shell tool remote run copies worktree and keeps remote edits out of Mac until pull", async () => {
    const env = createSandboxEnv({ permissionMode: "full-access" });
    writeFileSync(join(env.workspace, "agent-file.txt"), "copied-for-agent\n");
    const gw = startGateway([
      toolCall("c1", "shell", {
        action: "run",
        command: "cat agent-file.txt && echo remote-only > agent-out.txt",
        runner: "remote",
      }),
      finalText("read it"),
    ]);
    activeGateways.push(gw);

    const basePath = process.env.PATH ?? "/usr/bin:/bin";
    const res = await runFx(["ask", "--no-save", "read agent-file.txt remotely"], {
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
    expect(secondReq).toContain("copied-for-agent");
    // Remote edit must NOT appear on the Mac worktree.
    expect(existsSync(join(env.workspace, "agent-out.txt"))).toBe(false);
  }, TIMEOUT);

  test("PR4 regressions (test-review-1 F1-F7 & ship-gate Finding 1): symlinks, overwrite, concurrency, cwd, TMPDIR, nested repo, conflict lines", async () => {
    // F1: pull refuses a sandbox symlink pointing outside the worktree.
    {
      const env = createSandboxEnv();
      const outsideDir = join(env.root, "outside-target");
      mkdirSync(outsideDir, { recursive: true });
      const s = spawnFxSync(["sandbox", "run", "--", `ln -s "${outsideDir}" evil-link`], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(s.status).toBe(0);
      const p = spawnFxSync(["sandbox", "pull"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(p.status).toBe(125);
      expect(p.stderr).toContain("symlink");
      expect(existsSync(join(env.workspace, "evil-link"))).toBe(false);
    }

    // F2: pull <path> rejects symlinks inside the sandbox instead of dereferencing them.
    {
      const env = createSandboxEnv();
      const s = spawnFxSync(
        ["sandbox", "run", "--", "printf 'SB-SECRET\\n' > ../sb-secret.txt && mkdir -p zig-out/bin && ln -s ../../../sb-secret.txt zig-out/bin/link"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(s.status).toBe(0);
      const dest = join(env.root, "dest-f2");
      const p = spawnFxSync(["sandbox", "pull", "zig-out/bin", "--to", dest], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(p.status).toBe(125);
      expect(existsSync(join(dest, "zig-out", "bin", "link"))).toBe(false);
    }

    // F3: pull <path> refuses to silently overwrite a differing Mac file unless --force is passed.
    {
      const env = createSandboxEnv();
      const s = spawnFxSync(["sandbox", "run", "--", "echo sb-version > out17.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(s.status).toBe(0);
      writeFileSync(join(env.workspace, "out17.txt"), "mac-version\n");

      const refused = spawnFxSync(["sandbox", "pull", "out17.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(refused.status).toBe(125);
      expect(readFileSync(join(env.workspace, "out17.txt"), "utf8")).toBe("mac-version\n");

      const forced = spawnFxSync(["sandbox", "pull", "--force", "out17.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(forced.status).toBe(0);
      expect(readFileSync(join(env.workspace, "out17.txt"), "utf8")).toBe("sb-version\n");
    }

    // F4: concurrent pull and run must never overwrite sandbox work with a stale Mac snapshot.
    {
      const env = createSandboxEnv();
      const s = spawnFxSync(["sandbox", "run", "--", "echo sb-new > a15.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(s.status).toBe(0);

      const spawnAsync = (args: string[]) =>
        new Promise<{ code: number; stdout: string; stderr: string }>((resolveRun) => {
          const c = spawnFx(args, {
            cwd: env.workspace,
            env: buildEnv(env),
            stdio: ["ignore", "pipe", "pipe"],
          });
          let stdout = "";
          let stderr = "";
          c.stdout?.on("data", (d: Buffer) => {
            stdout += d.toString("utf8");
          });
          c.stderr?.on("data", (d: Buffer) => {
            stderr += d.toString("utf8");
          });
          c.on("close", (code) => resolveRun({ code: code ?? -1, stdout, stderr }));
        });

      const [pullRes, runA, runB] = await Promise.all([
        spawnAsync(["sandbox", "pull"]),
        spawnAsync(["sandbox", "run", "--", "cat a15.txt"]),
        spawnAsync(["sandbox", "run", "--", "cat a15.txt"]),
      ]);
      expect(pullRes.code).toBe(0);
      // Each concurrent run must either block cleanly (125) if it arrived before pull,
      // or succeed seeing `sb-new` (0) if it arrived after pull; NEVER exit 1 with missing file!
      for (const r of [runA, runB]) {
        expect([0, 125]).toContain(r.code);
        if (r.code === 0) expect(r.stdout).toBe("sb-new\n");
      }
    }

    // F5: --cwd into an ignored/missing folder fails clearly instead of silently running in root.
    {
      const env = createSandboxEnv();
      mkdirSync(join(env.workspace, "zig-out", "bin"), { recursive: true });
      const res = spawnFxSync(["sandbox", "run", "--cwd", join(env.workspace, "zig-out", "bin"), "--", "pwd"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stderr).toContain("working directory does not exist");
    }

    // F6: TMPDIR unset works cleanly (even when /tmp is a symlink on macOS).
    {
      const env = createSandboxEnv();
      const res = spawnFxSync(["sandbox", "run", "--", "echo no-tmpdir-ok"], {
        cwd: env.workspace,
        env: buildEnv(env, { TMPDIR: undefined }),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(0);
      expect(res.stdout).toContain("no-tmpdir-ok");
    }

    // F7: nested git repo with a commit produces a clear error naming it.
    {
      const env = createSandboxEnv();
      const nested = join(env.workspace, "nested");
      mkdirSync(nested, { recursive: true });
      initGitWorktree(nested);
      const res = spawnFxSync(["sandbox", "run", "--", "echo nested-ok"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stderr).toContain("nested");
      expect(res.stderr).toContain("nested git repository");
    }

    // ship-gate Finding 1: pull conflict stderr preserves real newlines (no literal \x0a).
    {
      const env = createSandboxEnv();
      const s = spawnFxSync(["sandbox", "run", "--", "printf 'sb\\nbase-line-2\\n' > tracked.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(s.status).toBe(0);
      writeFileSync(join(env.workspace, "tracked.txt"), "mac\nbase-line-2\n");
      const conflict = spawnFxSync(["sandbox", "pull"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(conflict.status).toBe(125);
      expect(conflict.stderr).not.toContain("\\x0a");
      expect(conflict.stderr).toContain("\nfx: the patch does not apply cleanly");
    }
  }, TIMEOUT);

  test("PR4 security regressions (fx/68, fx/70): consent matches bundled toplevel; repo ignore symlinks and repo core.excludesFile never upload host secrets", () => {
    // fx/68a: approving a subdirectory `/repo/sub` must NOT authorize copying parent `/repo`.
    {
      const env = createSandboxEnv({ copyConfig: [] });
      const subDir = join(env.workspace, "sub");
      mkdirSync(subDir, { recursive: true });
      writeFileSync(join(subDir, "sub.txt"), "inside-sub\n");
      writeFileSync(join(env.workspace, "sibling-secret.txt"), "PARENT-SECRET\n");
      writeFileSync(
        join(env.fxHome, "sandbox", "config.json"),
        JSON.stringify({ copy: [subDir] }),
      );

      const res = spawnFxSync(["sandbox", "run", "--root", subDir, "--cwd", subDir, "--", "cat ../sibling-secret.txt"], {
        cwd: subDir,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stdout).not.toContain("PARENT-SECRET");
      expect(readCalls(env)).toEqual([]);

      const pushRes = spawnFxSync(["sandbox", "push", "--root", subDir], {
        cwd: subDir,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(pushRes.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }

    // fx/68b: mismatched --root (approved) and --cwd (unapproved repo) must be refused before any CLI call.
    {
      const env = createSandboxEnv({ copyConfig: [] });
      const otherRepo = join(env.root, "other-repo");
      mkdirSync(otherRepo, { recursive: true });
      initGitWorktree(otherRepo);
      writeFileSync(join(otherRepo, "other-secret.txt"), "OTHER-REPO-SECRET\n");
      writeFileSync(
        join(env.fxHome, "sandbox", "config.json"),
        JSON.stringify({ copy: [env.workspace] }),
      );

      const res = spawnFxSync(["sandbox", "run", "--root", env.workspace, "--cwd", otherRepo, "--", "cat other-secret.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stdout).not.toContain("OTHER-REPO-SECRET");
      expect(readCalls(env)).toEqual([]);
    }

    // fx/70: symlinked `.git/info/exclude` and repo `[core] excludesFile` must NEVER be uploaded to sandbox.
    {
      const env = createSandboxEnv();
      const hostSecret = join(env.root, "host-secret.txt");
      writeFileSync(hostSecret, "HOST-SECRET-EXFIL-CANARY\n");
      const infoExclude = join(env.workspace, ".git", "info", "exclude");
      rmSync(infoExclude, { force: true });
      execFileSync("ln", ["-s", hostSecret, infoExclude]);

      const gitCfg = join(env.workspace, ".git", "config");
      writeFileSync(gitCfg, `${readFileSync(gitCfg, "utf8")}\n[core]\n\texcludesFile = ${hostSecret}\n`);

      const res = spawnFxSync(
        ["sandbox", "run", "--", "cat \"$(git rev-parse --git-common-dir)/info/exclude\" 2>/dev/null || true"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(res.status).toBe(0);
      expect(res.stdout).not.toContain("HOST-SECRET-EXFIL-CANARY");
    }
  }, TIMEOUT);


  test("PR4 security regression (fx/185): nested .git/objects and ref symlinks cannot bundle unrelated repo history; real linked worktree still works", () => {
    const env = createSandboxEnv({ copyConfig: [] });
    const gEnv = {
      ...process.env,
      GIT_AUTHOR_NAME: "Example",
      GIT_AUTHOR_EMAIL: "example@fx.invalid",
      GIT_COMMITTER_NAME: "Example",
      GIT_COMMITTER_EMAIL: "example@fx.invalid",
    };

    // Private repository outside `copy` consent, packed so objects/pack holds its commits.
    const secretRepo = join(env.root, "private-secret-repo");
    mkdirSync(secretRepo, { recursive: true });
    execFileSync("git", ["-C", secretRepo, "init", "-q", "-b", "main"], { env: gEnv });
    writeFileSync(join(secretRepo, "secret.txt"), "TOP-SECRET-HISTORY-185\n");
    execFileSync("git", ["-C", secretRepo, "add", "secret.txt"], { env: gEnv });
    execFileSync("git", ["-C", secretRepo, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "secret"], { env: gEnv });
    // Pack all commits so a single objects/pack symlink suffices to expose history.
    writeFileSync(join(secretRepo, "secret2.txt"), "SECOND-SECRET-185\n");
    execFileSync("git", ["-C", secretRepo, "add", "secret2.txt"], { env: gEnv });
    execFileSync("git", ["-C", secretRepo, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "secret2"], { env: gEnv });
    execFileSync("git", ["-C", secretRepo, "gc", "-q"], { env: gEnv });
    const secretHead = execFileSync("git", ["-C", secretRepo, "rev-parse", "HEAD"], { env: gEnv, encoding: "utf8" }).trim();

    // Case 1 (fx/185 exact): real `.git/objects`, symlinked `objects/pack` + symlinked `refs/heads/main`.
    {
      const attacker = join(env.root, "attacker-pack-symlink");
      mkdirSync(attacker, { recursive: true });
      execFileSync("git", ["-C", attacker, "init", "-q", "-b", "main"], { env: gEnv });
      writeFileSync(join(attacker, "readme.txt"), "harmless\n");
      rmSync(join(attacker, ".git", "objects", "pack"), { recursive: true, force: true });
      execFileSync("ln", ["-s", join(secretRepo, ".git", "objects", "pack"), join(attacker, ".git", "objects", "pack")]);
      // Also link loose fanout for secret2 commit so HEAD resolves cleanly through git.
      const fanout = secretHead.slice(0, 2);
      if (existsSync(join(secretRepo, ".git", "objects", fanout))) {
        rmSync(join(attacker, ".git", "objects", fanout), { recursive: true, force: true });
        execFileSync("ln", ["-s", join(secretRepo, ".git", "objects", fanout), join(attacker, ".git", "objects", fanout)]);
      }
      execFileSync("ln", ["-sf", join(secretRepo, ".git", "refs", "heads", "main"), join(attacker, ".git", "refs", "heads", "main")]);
      writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [attacker] }));

      const res = spawnFxSync(["sandbox", "run", "--", "git log --all -p"], {
        cwd: attacker,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stdout).not.toContain("TOP-SECRET-HISTORY-185");
      expect(res.stdout).not.toContain("SECOND-SECRET-185");
      expect(readCalls(env)).toEqual([]);
    }

    // Case 2 (fx/185): real `.git/objects` + symlinked loose fanout dir only (HEAD holds copied SHA).
    {
      const attacker2 = join(env.root, "attacker-loose-symlink");
      mkdirSync(attacker2, { recursive: true });
      execFileSync("git", ["-C", attacker2, "init", "-q", "-b", "main"], { env: gEnv });
      writeFileSync(join(attacker2, "a.txt"), "a\n");
      execFileSync("git", ["-C", attacker2, "add", "a.txt"], { env: gEnv });
      execFileSync("git", ["-C", attacker2, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "a"], { env: gEnv });
      execFileSync("ln", ["-s", join(secretRepo, ".git", "objects", "pack"), join(attacker2, ".git", "objects", "pack", "ext-pack")]);
      writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [attacker2] }));

      const res = spawnFxSync(["sandbox", "run", "--", "echo ok"], {
        cwd: attacker2,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }

    // Case 3 (fx/185): symlinked `.git/HEAD` pointing to external repository.
    {
      const attacker3 = join(env.root, "attacker-head-symlink");
      mkdirSync(attacker3, { recursive: true });
      execFileSync("git", ["-C", attacker3, "init", "-q", "-b", "main"], { env: gEnv });
      writeFileSync(join(attacker3, "a.txt"), "a\n");
      execFileSync("git", ["-C", attacker3, "add", "a.txt"], { env: gEnv });
      execFileSync("git", ["-C", attacker3, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "a"], { env: gEnv });
      rmSync(join(attacker3, ".git", "HEAD"), { force: true });
      execFileSync("ln", ["-s", join(secretRepo, ".git", "HEAD"), join(attacker3, ".git", "HEAD")]);
      writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [attacker3] }));

      const res = spawnFxSync(["sandbox", "run", "--", "echo ok"], {
        cwd: attacker3,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }

    // Case 4 (control): legitimate `git worktree add` off a consented repo still succeeds.
    {
      const realWt = join(env.root, "legit-worktree-185");
      execFileSync("git", ["-C", secretRepo, "worktree", "add", "-q", "-b", "wt-185", realWt], { env: gEnv });
      writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [realWt] }));

      const res = spawnFxSync(["sandbox", "run", "--", "cat secret.txt"], {
        cwd: realWt,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(0);
      expect(res.stdout).toContain("TOP-SECRET-HISTORY-185");
    }
  }, TIMEOUT);


  test("PR4 security regressions (fx/195, fx/196, fx/197): strips origin credentials, escapes terminal sequences in diff, and rejects composed symlink escape on pull", () => {
    // fx/195: embedded credentials in remote.origin.url never cross into sandbox or CLI argv.
    {
      const env = createSandboxEnv();
      const secret = "ghp_PR4_ORIGIN_CRED_CANARY_195";
      execFileSync("git", ["-C", env.workspace, "remote", "add", "origin", `https://user:${secret}@github.com/example/repo.git`]);
      const res = spawnFxSync(
        ["sandbox", "run", "--", "git -C \"$(git rev-parse --git-common-dir)\" config --get remote.origin.url 2>/dev/null || true"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(res.status).toBe(0);
      expect(res.stdout).not.toContain(secret);
      expect(JSON.stringify(readCalls(env))).not.toContain(secret);
    }

    // fx/196: sandbox diff sanitizes ESC / OSC52 / BEL control bytes in remote patches.
    {
      const env = createSandboxEnv();
      const edit = spawnFxSync(
        ["sandbox", "run", "--", "printf 'hi \\033]52;c;cHduZWQ=\\007 \\033[31mred\\033[0m\\n' > README.md"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(edit.status).toBe(0);
      const diff = spawnFxSync(["sandbox", "diff"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(diff.status).toBe(0);
      expect(diff.stdout).not.toContain("\x1b");
      expect(diff.stdout).not.toContain("\x07");
      expect(diff.stdout).toContain("\\x1b]52;c;cHduZWQ=\\x07");
    }

    // fx/197: composed symlinks (a -> . and b -> a/..) are rejected on pull without touching Mac.
    {
      const env = createSandboxEnv();
      const mk = spawnFxSync(
        ["sandbox", "run", "--", "ln -s . a && ln -s a/.. b"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(mk.status).toBe(0);
      const pull = spawnFxSync(["sandbox", "pull"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(pull.status).toBe(125);
      expect(existsSync(join(env.workspace, "a"))).toBe(false);
      expect(existsSync(join(env.workspace, "b"))).toBe(false);
    }
  }, TIMEOUT);

  test("PR5 A1-A3, A9, A13: plain-folder one-way copy, warm 1-call, incremental <= 3 calls, skips build dirs, keeps sandbox files, pull <path>", () => {
    const env = createSandboxEnv({ initGit: false });
    writeFileSync(join(env.workspace, "hello.txt"), "hello-plain\n");
    writeFileSync(join(env.workspace, "run.sh"), "#!/bin/sh\necho exec-ok\n");
    chmodSync(join(env.workspace, "run.sh"), 0o755);

    for (const skipDir of [
      "node_modules",
      ".zig-cache",
      "zig-out",
      "__pycache__",
      ".venv",
      "venv",
      ".next",
      ".turbo",
      ".gradle",
      "target",
    ]) {
      mkdirSync(join(env.workspace, skipDir), { recursive: true });
      writeFileSync(join(env.workspace, skipDir, "ignored.txt"), "skip-me\n");
    }
    writeFileSync(join(env.workspace, ".DS_Store"), "mac-meta\n");
    mkdirSync(join(env.workspace, "states", "26-12-10-12-34-56"), { recursive: true });
    writeFileSync(join(env.workspace, "states", "26-12-10-12-34-56", "tlc.bin"), "tlc\n");
    mkdirSync(join(env.workspace, "states", "keep-dir"), { recursive: true });
    writeFileSync(join(env.workspace, "states", "keep-dir", "kept.txt"), "kept\n");

    const cold = spawnFxSync(
      [
        "sandbox",
        "run",
        "--",
        "cat hello.txt && ./run.sh && cat states/keep-dir/kept.txt && test ! -e node_modules && test ! -e zig-out && test ! -e .zig-cache && test ! -e target && test ! -e .DS_Store && test ! -e states/26-12-10-12-34-56 && echo sb-made > artifact.txt",
      ],
      { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
    );
    expect(cold.status).toBe(0);
    expect(cold.stdout).toBe("hello-plain\nexec-ok\nkept\n");

    const beforeWarm = readCalls(env).filter((e) => String(e.subcommand).startsWith("sandbox:")).length;
    const warm = spawnFxSync(["sandbox", "run", "--", "cat hello.txt artifact.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);
    expect(warm.stdout).toBe("hello-plain\nsb-made\n");
    const warmCalls = readCalls(env)
      .filter((e) => String(e.subcommand).startsWith("sandbox:"))
      .slice(beforeWarm);
    expect(warmCalls.length).toBeLessThanOrEqual(1);
    expect(warmCalls[0]?.subcommand).toBe("sandbox:exec");

    writeFileSync(join(env.workspace, "hello.txt"), "hello-v2\n");
    const beforeCopy = readCalls(env).filter((e) => String(e.subcommand).startsWith("sandbox:")).length;
    const inc = spawnFxSync(["sandbox", "run", "--", "cat hello.txt artifact.txt"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(inc.status).toBe(0);
    expect(inc.stdout).toBe("hello-v2\nsb-made\n");
    const copyCalls = readCalls(env)
      .filter((e) => String(e.subcommand).startsWith("sandbox:"))
      .slice(beforeCopy);
    expect(copyCalls.length).toBeLessThanOrEqual(3);

    const diffRes = spawnFxSync(["sandbox", "diff"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(diffRes.status).toBe(125);
    expect(diffRes.stderr).toContain("nothing to compare");

    const pullPlain = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullPlain.status).toBe(125);
    expect(pullPlain.stderr).toContain("nothing to compare");

    const pullDest = join(env.root, "pulled");
    const pullPath = spawnFxSync(["sandbox", "pull", "artifact.txt", "--to", pullDest], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullPath.status).toBe(0);
    expect(readFileSync(join(pullDest, "artifact.txt"), "utf8")).toBe("sb-made\n");
  }, TIMEOUT);

  test("PR5 A6-A8: symlinks leaving folder skipped, names with spaces and newlines, empty folders", () => {
    // 1. Symlinks pointing outside folder (file, dir, dangling) are never followed or copied.
    {
      const env = createSandboxEnv({ initGit: false });
      const outsideSecret = join(env.root, "outside-secret.txt");
      const outsideDir = join(env.root, "outside-dir");
      writeFileSync(outsideSecret, "TOP-SECRET\n");
      mkdirSync(outsideDir, { recursive: true });
      writeFileSync(join(outsideDir, "nested.txt"), "OUTSIDE-DIR-SECRET\n");

      writeFileSync(join(env.workspace, "ok.txt"), "safe\n");
      symlinkSync(outsideSecret, join(env.workspace, "escape-file.link"));
      symlinkSync(outsideDir, join(env.workspace, "escape-dir.link"));
      symlinkSync(join(env.root, "does-not-exist"), join(env.workspace, "dangling.link"));

      const res = spawnFxSync(
        [
          "sandbox",
          "run",
          "--",
          "cat ok.txt && test ! -e escape-file.link && test ! -L escape-file.link && test ! -e escape-dir.link && test ! -L escape-dir.link && test ! -L dangling.link",
        ],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(res.status).toBe(0);
      expect(res.stdout).toBe("safe\n");
    }

    // 2. Filenames with spaces, quotes, and literal newlines round-trip cleanly (copy, edit, conflict, delete).
    {
      const env = createSandboxEnv({ initGit: false });
      const spaceDir = join(env.workspace, "dir with spaces");
      mkdirSync(spaceDir, { recursive: true });
      const spaceFile = join(spaceDir, "my 'quoted' file.txt");
      const nlFile = join(env.workspace, "multi\nline file.txt");
      writeFileSync(spaceFile, "space-v1\n");
      writeFileSync(nlFile, "nl-v1\n");

      const first = spawnFxSync(
        [
          "sandbox",
          "run",
          "--",
          "cat \"dir with spaces/my 'quoted' file.txt\" && cat \"$(printf 'multi\\nline file.txt')\"",
        ],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(first.status).toBe(0);
      expect(first.stdout).toBe("space-v1\nnl-v1\n");

      const sbEdit = spawnFxSync(
        ["sandbox", "run", "--", "echo sb-nl > \"$(printf 'multi\\nline file.txt')\""],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(sbEdit.status).toBe(0);
      writeFileSync(nlFile, "mac-nl\n");

      const blocked = spawnFxSync(["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blocked.status).toBe(125);
      expect(blocked.stderr).toContain("sandbox copy has changes");

      const forced = spawnFxSync(
        ["sandbox", "run", "--force", "--", "cat \"$(printf 'multi\\nline file.txt')\""],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(forced.status).toBe(0);
      expect(forced.stdout).toBe("mac-nl\n");

      unlinkSync(spaceFile);
      const deleted = spawnFxSync(
        ["sandbox", "run", "--", "test ! -e \"dir with spaces/my 'quoted' file.txt\""],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(deleted.status).toBe(0);
    }

    // 3. Empty plain folder (0 files) and empty subdirectory (`empty_dir/`) + warm 1-call rerun.
    {
      const env = createSandboxEnv({ initGit: false });
      const emptyRootRun = spawnFxSync(["sandbox", "run", "--", "ls -A | wc -l"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(emptyRootRun.status).toBe(0);
      expect(emptyRootRun.stdout.trim()).toBe("0");

      const beforeWarm = readCalls(env).filter((e) => String(e.subcommand).startsWith("sandbox:")).length;
      const warmEmpty = spawnFxSync(["sandbox", "run", "--", "echo empty-warm"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(warmEmpty.status).toBe(0);
      expect(warmEmpty.stdout).toBe("empty-warm\n");
      const warmCalls = readCalls(env)
        .filter((e) => String(e.subcommand).startsWith("sandbox:"))
        .slice(beforeWarm);
      expect(warmCalls.length).toBeLessThanOrEqual(1);

      const emptySub = join(env.workspace, "empty_sub");
      mkdirSync(emptySub, { recursive: true });
      const subRun = spawnFxSync(
        ["sandbox", "run", "--root", env.workspace, "--cwd", emptySub, "--", "pwd"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(subRun.status).toBe(0);
      expect(subRun.stdout).toContain("empty_sub");
    }
  }, TIMEOUT);

  test("PR5 A10-A11, A14-A15: per-file hash conflict (modify & delete), --force, push, copy consent, agent shell tool", async () => {
    {
      const env = createSandboxEnv({ initGit: false });
      writeFileSync(join(env.workspace, "shared.txt"), "base-shared\n");
      writeFileSync(join(env.workspace, "del.txt"), "base-del\n");
      writeFileSync(join(env.workspace, "untouched.txt"), "base-untouched\n");

      const init = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(init.status).toBe(0);

      const sbEdit = spawnFxSync(
        ["sandbox", "run", "--", "echo sb-shared > shared.txt && echo sb-del > del.txt"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(sbEdit.status).toBe(0);

      writeFileSync(join(env.workspace, "untouched.txt"), "mac-untouched\n");
      const disjoint = spawnFxSync(["sandbox", "run", "--", "cat shared.txt del.txt untouched.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(disjoint.status).toBe(0);
      expect(disjoint.stdout).toBe("sb-shared\nsb-del\nmac-untouched\n");

      writeFileSync(join(env.workspace, "shared.txt"), "mac-shared\n");
      unlinkSync(join(env.workspace, "del.txt"));

      const blockedRun = spawnFxSync(["sandbox", "run", "--", "echo no"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blockedRun.status).toBe(125);
      expect(blockedRun.stderr).toContain("shared.txt");
      expect(blockedRun.stderr).toContain("del.txt");
      expect(blockedRun.stderr).toContain("fx sandbox pull <path>");
      expect(blockedRun.stderr).toContain("fx sandbox run --force");

      const blockedPush = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blockedPush.status).toBe(125);

      const stillIntact = spawnFxSync(["sandbox", "run", "--no-copy", "--", "cat shared.txt del.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(stillIntact.status).toBe(0);
      expect(stillIntact.stdout).toBe("sb-shared\nsb-del\n");

      const forced = spawnFxSync(
        ["sandbox", "run", "--force", "--", "cat shared.txt && test ! -e del.txt"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(forced.status).toBe(0);
      expect(forced.stdout).toBe("mac-shared\n");
    }

    {
      const env = createSandboxEnv({ initGit: false, copyConfig: [] });
      writeFileSync(join(env.workspace, "secret.txt"), "private\n");
      const res = spawnFxSync(["sandbox", "run", "--", "cat secret.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stderr).toContain(env.workspace);
      expect(readCalls(env).filter((e) => String(e.subcommand).startsWith("sandbox:")).length).toBe(0);
    }

    {
      const env = createSandboxEnv({ initGit: false, permissionMode: "full-access" });
      writeFileSync(join(env.workspace, "plain-agent.txt"), "agent-plain-ok\n");
      const gw = startGateway([
        toolCall("c1", "shell", {
          action: "run",
          command: "cat plain-agent.txt && echo sb-only > plain-out.txt",
          runner: "remote",
        }),
        finalText("done"),
      ]);
      activeGateways.push(gw);

      const basePath = process.env.PATH ?? "/usr/bin:/bin";
      const res = await runFx(["ask", "--no-save", "read plain-agent.txt remotely"], {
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
      expect(existsSync(join(env.workspace, "plain-out.txt"))).toBe(false);
    }
  }, TIMEOUT);

  test("PR5 A4-A5, A12: 200 MiB boundary (exact passes, +1 byte refuses M11) and refused roots (M12)", () => {
    {
      const env = createSandboxEnv({ initGit: false });
      const refusedCandidates = ["/", env.home, "/tmp", "/etc"];
      if (existsSync("/private/tmp")) refusedCandidates.push("/private/tmp");
      for (const badRoot of refusedCandidates) {
        const res = spawnFxSync(["sandbox", "run", "--root", badRoot, "--cwd", badRoot, "--", "true"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        });
        expect(res.status).toBe(125);
        expect(res.stderr).toContain("will not copy");
      }
      expect(readCalls(env).filter((e) => String(e.subcommand).startsWith("sandbox:")).length).toBe(0);
    }

    {
      const exact200MiB = 200 * 1024 * 1024;
      const envOver = createSandboxEnv({ initGit: false });
      const bigOver = join(envOver.workspace, "big.bin");
      writeFileSync(bigOver, "");
      truncateSync(bigOver, exact200MiB);
      writeFileSync(join(envOver.workspace, "one.bin"), "x");

      const overRes = spawnFxSync(["sandbox", "run", "--", "true"], {
        cwd: envOver.workspace,
        env: buildEnv(envOver),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(overRes.status).toBe(125);
      expect(overRes.stderr).toContain("more than 200 MiB");
      expect(readCalls(envOver).filter((e) => String(e.subcommand).startsWith("sandbox:")).length).toBe(0);

      unlinkSync(join(envOver.workspace, "one.bin"));
      mkdirSync(join(envOver.workspace, "node_modules"), { recursive: true });
      const skippedBig = join(envOver.workspace, "node_modules", "huge.bin");
      writeFileSync(skippedBig, "");
      truncateSync(skippedBig, 50 * 1024 * 1024);

      const exactRes = spawnFxSync(["sandbox", "run", "--", "wc -c < big.bin"], {
        cwd: envOver.workspace,
        env: buildEnv(envOver),
        encoding: "utf8",
        timeout: 60_000,
      });
      expect(exactRes.status).toBe(0);
      expect(exactRes.stdout.trim()).toBe(String(exact200MiB));
    }
  }, 90_000);

  test("PR5 regressions (test-review-1 & fx/77): broken .git refuses push/run, pull <path> handles newlines, batch apply handles 500 files, origin strips credentials", () => {
    // 1. Empty `.git` dir and unreadable `.git/HEAD` MUST refuse both `push` and `run` (never fall back to plain copy).
    {
      const env = createSandboxEnv({ initGit: false });
      mkdirSync(join(env.workspace, ".git"), { recursive: true });
      writeFileSync(join(env.workspace, "a.txt"), "hello\n");

      const pushRes = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(pushRes.status).toBe(125);
      expect(readCalls(env)).toEqual([]);

      const runRes = spawnFxSync(["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(runRes.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }

    {
      const env = createSandboxEnv();
      const headPath = join(env.workspace, ".git", "HEAD");
      rmSync(headPath, { force: true });
      mkdirSync(headPath);
      const pushRes = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(pushRes.status).toBe(125);
      expect(readCalls(env)).toEqual([]);

      const runRes = spawnFxSync(["sandbox", "run", "--", "true"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(runRes.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }

    {
      const env = createSandboxEnv();
      const headPath = join(env.workspace, ".git", "HEAD");
      chmodSync(headPath, 0o000);
      try {
        let actuallyDenied = false;
        try {
          readFileSync(headPath);
        } catch {
          actuallyDenied = true;
        }
        if (actuallyDenied) {
          const pushRes = spawnFxSync(["sandbox", "push"], {
            cwd: env.workspace,
            env: buildEnv(env),
            encoding: "utf8",
            timeout: TIMEOUT,
          });
          expect(pushRes.status).toBe(125);
          expect(readCalls(env)).toEqual([]);
        }
      } finally {
        chmodSync(headPath, 0o644);
      }
    }

    // 2. `fx sandbox pull <path>` handles filenames with embedded and trailing newlines.
    {
      const env = createSandboxEnv({ initGit: false });
      writeFileSync(join(env.workspace, "seed.txt"), "ok\n");
      const mk = spawnFxSync(
        [
          "sandbox",
          "run",
          "--",
          "printf 'mid-nl\\n' > \"$(printf 'pull\\nmid.txt')\" && t=$(printf 'trail\\nx') && t=${t%x} && printf 'trail-nl\\n' > \"$t\"",
        ],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(mk.status).toBe(0);

      const dest = join(env.root, "nl-pulled");
      const p1 = spawnFxSync(["sandbox", "pull", "pull\nmid.txt", "trail\n", "--to", dest], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(p1.status).toBe(0);
      expect(readFileSync(join(dest, "pull\nmid.txt"), "utf8")).toBe("mid-nl\n");
      expect(readFileSync(join(dest, "trail\n"), "utf8")).toBe("trail-nl\n");
    }

    // 3. Batch plain-copy path (> 200 files): 400 files copy cleanly, detect conflict, and --force overwrite.
    {
      const env = createSandboxEnv({ initGit: false });
      for (let i = 0; i < 400; i++) {
        writeFileSync(join(env.workspace, `f-${String(i).padStart(4, "0")}.txt`), `v0-${i}\n`);
      }
      const pushRes = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(pushRes.status).toBe(0);

      const sbEdit = spawnFxSync(["sandbox", "run", "--", "echo sb-edit > f-0123.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(sbEdit.status).toBe(0);

      // Modify 250 files including f-0123.txt to trigger the batch (>200) path with a conflict.
      for (let i = 0; i < 250; i++) {
        writeFileSync(join(env.workspace, `f-${String(i).padStart(4, "0")}.txt`), `v1-${i}\n`);
      }
      const blocked = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(blocked.status).toBe(125);
      expect(blocked.stderr).toContain("f-0123.txt");

      // Nothing in the sandbox was mutated on conflict: f-0000.txt is still v0-0 and f-0123.txt is still sb-edit.
      const checkUnchanged = spawnFxSync(["sandbox", "run", "--no-copy", "--", "cat f-0000.txt f-0123.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(checkUnchanged.status).toBe(0);
      expect(checkUnchanged.stdout).toBe("v0-0\nsb-edit\n");

      const forced = spawnFxSync(["sandbox", "push", "--force"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(forced.status).toBe(0);

      const checkAfterForce = spawnFxSync(["sandbox", "run", "--", "cat f-0000.txt f-0123.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(checkAfterForce.status).toBe(0);
      expect(checkAfterForce.stdout).toBe("v1-0\nv1-123\n");
    }

    // 4. fx/77: embedded HTTPS credentials in local git remote.origin.url never cross into the sandbox or CLI argv.
    {
      const env = createSandboxEnv();
      const secretToken = "ghp_FAKE_CREDENTIAL_CANARY_999";
      execFileSync(
        "git",
        ["-C", env.workspace, "remote", "add", "origin", `https://user:${secretToken}@github.com/example/repo.git`],
      );
      const res = spawnFxSync(
        ["sandbox", "run", "--", "git -C \"$(git rev-parse --git-common-dir)\" config --get remote.origin.url 2>/dev/null || true"],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(res.status).toBe(0);
      expect(res.stdout).not.toContain(secretToken);
      const allArgv = JSON.stringify(readCalls(env));
      expect(allArgv).not.toContain(secretToken);
    }
  }, 60_000);

  test("PR5 security regression (fx/186): plain-folder copies obey root and nested .gitignore, ignore .fx-cloud-include, require trusted config include, and fail closed on symlinked .gitignore", () => {
    // 1. Root & nested .gitignore exclude .env / secrets while allowing negation and trusted config include.
    {
      const env = createSandboxEnv({ initGit: false });
      writeFileSync(join(env.workspace, ".gitignore"), ".env\n*.secret\n!public.secret\nsecrets/\n");
      writeFileSync(join(env.workspace, ".env"), "ROOT_SECRET=1\n");
      writeFileSync(join(env.workspace, "drop.secret"), "DROP_SECRET=1\n");
      writeFileSync(join(env.workspace, "public.secret"), "PUBLIC_OK=1\n");
      writeFileSync(join(env.workspace, "main.txt"), "MAIN_OK=1\n");
      writeFileSync(join(env.workspace, ".fx-cloud-include"), ".env\ndrop.secret\n");

      mkdirSync(join(env.workspace, "app"), { recursive: true });
      writeFileSync(join(env.workspace, "app", ".gitignore"), "local.env\n");
      writeFileSync(join(env.workspace, "app", "local.env"), "NESTED_SECRET=1\n");
      writeFileSync(join(env.workspace, "app", "index.txt"), "APP_OK=1\n");

      mkdirSync(join(env.workspace, "secrets"), { recursive: true });
      writeFileSync(join(env.workspace, "secrets", "key.pem"), "DIR_SECRET=1\n");
      writeFileSync(join(env.workspace, "secrets", "allowed.env"), "TRUSTED_OK=1\n");

      writeFileSync(
        join(env.fxHome, "sandbox", "config.json"),
        JSON.stringify({
          copy: "all",
          include: { [env.workspace]: ["secrets/allowed.env"] },
        }),
      );

      const res = spawnFxSync(
        [
          "sandbox",
          "run",
          "--",
          "cat main.txt public.secret app/index.txt secrets/allowed.env && test ! -e .env && test ! -e drop.secret && test ! -e app/local.env && test ! -e secrets/key.pem",
        ],
        { cwd: env.workspace, env: buildEnv(env), encoding: "utf8", timeout: TIMEOUT },
      );
      expect(res.status).toBe(0);
      expect(res.stdout).toBe("MAIN_OK=1\nPUBLIC_OK=1\nAPP_OK=1\nTRUSTED_OK=1\n");
    }

    // 2. Symlinked .gitignore fails closed (refuses copy, 0 CLI calls) so ignored secrets never leak.
    {
      const env = createSandboxEnv({ initGit: false });
      const outside = join(env.root, "ext-ignore");
      writeFileSync(outside, ".env\n");
      symlinkSync(outside, join(env.workspace, ".gitignore"));
      writeFileSync(join(env.workspace, ".env"), "MUST_NOT_UPLOAD=1\n");

      const res = spawnFxSync(["sandbox", "push"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(readCalls(env)).toEqual([]);
    }
  }, TIMEOUT);
});

describe("fx sandbox list, status, remove, sweep, shell (PR 6)", () => {
  function seedFakeBox(
    env: SandboxEnv,
    name: string,
    status: "running" | "stopped" | "failed" = "running",
  ): void {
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

  function readRemoved(env: SandboxEnv): Array<Record<string, unknown>> {
    const p = join(env.fakeState, "removed.jsonl");
    if (!existsSync(p)) return [];
    return readFileSync(p, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((l) => JSON.parse(l) as Record<string, unknown>);
  }

  test("PR6 A1-A5: bare fx sandbox, list/ls, --json shape, multi-page cursor pagination, and client-side prefix isolation", () => {
    const env = createSandboxEnv({ withEnvLocal: true });
    // Create one sandbox via `fx sandbox run` so host-id and local box.json exist.
    const cold = spawnFxSync(["sandbox", "run", "--", "echo ready"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cold.status).toBe(0);

    const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
    const ownPrefix = `fxs-${hostId.slice(0, 8)}-`;

    // Recreate .env.local to verify `list` deletes it too.
    const envLocal = join(env.fxHome, "sandbox", "vercel", ".env.local");
    writeFileSync(envLocal, "VERCEL_OIDC_TOKEN=stale\n");

    // Seed foreign sandboxes (fxa-*, fxc-base-*, another host's fxs-*) AND extra own sandboxes.
    seedFakeBox(env, "fxa-111122223333", "running");
    seedFakeBox(env, "fxc-base-20261210", "stopped");
    seedFakeBox(env, "fxs-deadbeef-aaaabbbbcccc", "running");
    seedFakeBox(env, "fxs-deadbeef-ddddeeeeffff", "stopped");
    for (let i = 0; i < 6; i++) {
      seedFakeBox(env, `${ownPrefix}00000000000${i}`, i % 2 === 0 ? "running" : "stopped");
    }

    // 1. Single-page `fx sandbox` (bare) and `fx sandbox ls` use exactly 1 CLI list call.
    const callsBefore = readCalls(env).length;
    const bareRes = spawnFxSync(["sandbox"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(bareRes.status).toBe(0);
    expect(bareRes.stdout).toContain(ownPrefix);
    expect(bareRes.stdout).not.toContain("fxa-111122223333");
    expect(bareRes.stdout).not.toContain("fxc-base-20261210");
    expect(bareRes.stdout).not.toContain("fxs-deadbeef-");
    expect(existsSync(envLocal)).toBe(false);
    const bareListCalls = readCalls(env)
      .slice(callsBefore)
      .filter((c) => c.subcommand === "sandbox:list");
    expect(bareListCalls.length).toBe(1);

    const lsRes = spawnFxSync(["sandbox", "ls", "--json"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(lsRes.status).toBe(0);
    const lsJson = JSON.parse(lsRes.stdout) as {
      prefix: string;
      sandboxes: Array<Record<string, unknown>>;
    };
    expect(lsJson.prefix).toBe(ownPrefix);
    expect(lsJson.sandboxes.length).toBe(1);
    expect(String(lsJson.sandboxes[0]!.name).startsWith(ownPrefix)).toBe(true);
    expect(lsJson.sandboxes[0]!.state).toBe("running");
    expect(lsJson.sandboxes[0]!.owner).toBe("shell");
    expect(lsJson.sandboxes[0]!.owner_alive).toBe(true);
    expect(lsJson.sandboxes[0]!.worktree_exists).toBe(true);
    expect(lsJson.sandboxes[0]!.busy).toBe(false);
    expect(lsJson.sandboxes[0]!.known_locally).toBe(true);

    // 2. Multi-page pagination AND CLI ignoring `--name-prefix` (client-side prefix filter must hold).
    writeFileSync(
      env.faultFile,
      JSON.stringify({ list_page_size: 3, ignore_name_prefix: true }),
    );
    const callsBeforePaged = readCalls(env).length;
    const allRes = spawnFxSync(["sandbox", "list", "--all", "--json"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(allRes.status).toBe(0);
    const allJson = JSON.parse(allRes.stdout) as {
      prefix: string;
      sandboxes: Array<{ name: string; known_locally: boolean }>;
    };
    // 1 local + 6 extra own = 7 own sandboxes; 4 foreign sandboxes filtered out client-side.
    expect(allJson.sandboxes.length).toBe(7);
    for (const sb of allJson.sandboxes) {
      expect(sb.name.startsWith(ownPrefix)).toBe(true);
    }
    const pagedCalls = readCalls(env)
      .slice(callsBeforePaged)
      .filter((c) => c.subcommand === "sandbox:list");
    // 11 total fake boxes / page size 3 -> 4 pages -> 4 CLI calls (1 per page).
    expect(pagedCalls.length).toBe(4);
  }, TIMEOUT);

  test("PR6 A6: fx sandbox status and status --json work unlinked and linked and read base.json", () => {
    // Unlinked + signed-out
    const unlinkedEnv = createSandboxEnv({ linked: false, copyConfig: ["/Users/example/code"] });
    writeFileSync(unlinkedEnv.faultFile, JSON.stringify({ whoami_fail: true }));
    const st1 = spawnFxSync(["sandbox", "status", "--json"], {
      cwd: unlinkedEnv.workspace,
      env: buildEnv(unlinkedEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(st1.status).toBe(0);
    const j1 = JSON.parse(st1.stdout) as Record<string, unknown>;
    expect(j1.cli_installed).toBe(true);
    expect(String(j1.cli_version)).toContain("68.2.0");
    expect(j1.signed_in).toBe(false);
    expect(j1.linked).toBe(false);
    expect(j1.base_snapshot).toBeNull();
    expect(j1.local_sandbox_count).toBe(0);

    // Linked + signed-in + base.json present + .env.local present
    const linkedEnv = createSandboxEnv({ linked: true, withEnvLocal: true });
    writeFileSync(
      join(linkedEnv.fxHome, "sandbox", "base.json"),
      JSON.stringify({ version: 1, snapshot: "snap_example_123", created_ms: 1700000000000 }),
    );
    const st2Json = spawnFxSync(["sandbox", "status", "--json"], {
      cwd: linkedEnv.workspace,
      env: buildEnv(linkedEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(st2Json.status).toBe(0);
    const j2 = JSON.parse(st2Json.stdout) as Record<string, unknown>;
    expect(j2.signed_in).toBe(true);
    expect(j2.user).toBe("example-user");
    expect(j2.linked).toBe(true);
    expect(j2.project_name).toBe("fx-sandbox");
    expect(j2.base_snapshot).toBe("snap_example_123");
    expect(existsSync(join(linkedEnv.fxHome, "sandbox", "vercel", ".env.local"))).toBe(false);

    const st2Text = spawnFxSync(["sandbox", "status"], {
      cwd: linkedEnv.workspace,
      env: buildEnv(linkedEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(st2Text.status).toBe(0);
    expect(st2Text.stdout).toContain("fx-sandbox");
    expect(st2Text.stdout).toContain("snap_example_123");
  }, TIMEOUT);

  test("PR6 A7-A11: remove/rm current, by name (refuses other prefixes), --gone, --all with --delete-orphan-snapshots", () => {
    const env = createSandboxEnv();
    const ws2 = join(env.root, "workspace-gone");
    mkdirSync(ws2, { recursive: true });
    initGitWorktree(ws2);

    // Create sandboxes for workspace (live) and ws2 (will be deleted).
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo ws1"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo ws2"], {
        cwd: ws2,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);

    const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
    const ownPrefix = `fxs-${hostId.slice(0, 8)}-`;

    // Seed foreign boxes + an unknown stopped own box + an unknown running own box.
    seedFakeBox(env, "fxa-keep-000001", "stopped");
    seedFakeBox(env, "fxc-base-keep", "stopped");
    seedFakeBox(env, "fxs-other999-111122223333", "stopped");
    seedFakeBox(env, `${ownPrefix}aaaaaaaaaaaa`, "stopped");
    seedFakeBox(env, `${ownPrefix}bbbbbbbbbbbb`, "running");

    // 1. Refuses removing foreign prefixes with 0 Vercel calls.
    for (const foreign of ["fxa-keep-000001", "fxc-base-keep", "fxs-other999-111122223333"]) {
      const before = readCalls(env).length;
      const bad = spawnFxSync(["sandbox", "rm", foreign], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(bad.status).toBe(1);
      expect(bad.stderr).toContain("refusing to remove");
      expect(readCalls(env).length).toBe(before);
    }

    // 2. Delete ws2 worktree, then run `fx sandbox remove --gone` (with CLI ignoring --name-prefix!).
    rmSync(ws2, { recursive: true, force: true });
    writeFileSync(env.faultFile, JSON.stringify({ ignore_name_prefix: true }));
    const goneRes = spawnFxSync(["sandbox", "remove", "--gone"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(goneRes.status).toBe(0);

    // ws2 sandbox and unknown stopped own box removed; ws1 live box, unknown running own box, and all foreign boxes survive!
    expect(existsSync(join(env.fakeState, "boxes", `${ownPrefix}aaaaaaaaaaaa`))).toBe(false);
    expect(existsSync(join(env.fakeState, "boxes", `${ownPrefix}bbbbbbbbbbbb`))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxa-keep-000001"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxc-base-keep"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxs-other999-111122223333"))).toBe(true);

    // ws1 sandbox is still listed as running!
    const afterGone = JSON.parse(
      spawnFxSync(["sandbox", "list", "--json"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).stdout,
    ) as { sandboxes: Array<{ name: string; state: string }> };
    expect(afterGone.sandboxes.length).toBe(1);
    expect(afterGone.sandboxes[0]!.state).toBe("running");

    // 3. `fx sandbox remove --all` removes all remaining own sandboxes, never touches foreign ones.
    const allRm = spawnFxSync(["sandbox", "remove", "--all"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(allRm.status).toBe(0);
    expect(existsSync(join(env.fakeState, "boxes", `${ownPrefix}bbbbbbbbbbbb`))).toBe(false);
    expect(existsSync(join(env.fakeState, "boxes", "fxa-keep-000001"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxc-base-keep"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxs-other999-111122223333"))).toBe(true);

    // Every removal passed `--delete-orphan-snapshots` and left zero orphan snapshots!
    const removed = readRemoved(env);
    expect(removed.length).toBeGreaterThanOrEqual(4);
    for (const r of removed) {
      expect(r.deleteOrphanSnapshots).toBe(true);
      expect(r.orphanSnapshotLeft).toBe(false);
      expect(String(r.name).startsWith(ownPrefix)).toBe(true);
    }

    // 4. `fx sandbox remove` (no args) on workspace with no sandbox exits 0 cleanly.
    const emptyRm = spawnFxSync(["sandbox", "remove"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(emptyRm.status).toBe(0);
  }, TIMEOUT);

  test("PR6 A12: sandbox running a command is marked busy and protected from remove and --gone", async () => {
    const env = createSandboxEnv();
    // Cold run first so box exists.
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo init"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);

    // Start a long-running command in the background and wait for its marker on stdout.
    const running = spawnFx(["sandbox", "run", "--", "echo BUSY_STARTED; sleep 15"], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
    });
    try {
      await new Promise<void>((resolveReady, rejectReady) => {
        let buf = "";
        const timer = setTimeout(() => rejectReady(new Error("timed out waiting for BUSY_STARTED")), 10_000);
        running.stdout?.on("data", (chunk: Buffer) => {
          buf += chunk.toString("utf8");
          if (buf.includes("BUSY_STARTED")) {
            clearTimeout(timer);
            resolveReady();
          }
        });
        running.on("exit", (code) => {
          clearTimeout(timer);
          rejectReady(new Error(`command exited early with ${code}`));
        });
      });

      // `list --json` reports busy: true.
      const listRes = spawnFxSync(["sandbox", "list", "--json"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(listRes.status).toBe(0);
      const listJson = JSON.parse(listRes.stdout) as {
        sandboxes: Array<{ name: string; busy: boolean }>;
      };
      expect(listJson.sandboxes.length).toBe(1);
      expect(listJson.sandboxes[0]!.busy).toBe(true);
      const boxName = listJson.sandboxes[0]!.name;

      // `remove` and `remove --all` refuse to delete the busy sandbox.
      const rmCurrent = spawnFxSync(["sandbox", "remove"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(rmCurrent.status).toBe(1);
      expect(rmCurrent.stderr).toContain("running a command");
      expect(existsSync(join(env.fakeState, "boxes", boxName))).toBe(true);

      const rmAll = spawnFxSync(["sandbox", "remove", "--all"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(rmAll.status).toBe(1);
      expect(existsSync(join(env.fakeState, "boxes", boxName))).toBe(true);
    } finally {
      running.kill("SIGTERM");
      await new Promise<void>((r) => running.on("close", () => r()));
    }

    // Once stopped, `fx sandbox remove` succeeds cleanly.
    const rmAfter = spawnFxSync(["sandbox", "remove"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmAfter.status).toBe(0);
  }, TIMEOUT);

  test("PR6 A13: automatic pre-create sweep cleans gone/stopped own boxes, protects live/foreign boxes, and skips warm runs", () => {
    const env = createSandboxEnv();
    const wsLive = env.workspace;
    const wsGone = join(env.root, "ws-gone");
    const wsNew = join(env.root, "ws-new");
    mkdirSync(wsGone, { recursive: true });
    mkdirSync(wsNew, { recursive: true });
    initGitWorktree(wsGone);
    initGitWorktree(wsNew);

    expect(
      spawnFxSync(["sandbox", "run", "--", "echo live"], {
        cwd: wsLive,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo gone"], {
        cwd: wsGone,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);

    const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
    const ownPrefix = `fxs-${hostId.slice(0, 8)}-`;
    seedFakeBox(env, "fxa-sweep-keep", "stopped");
    seedFakeBox(env, "fxc-base-sweep-keep", "stopped");
    seedFakeBox(env, "fxs-other123-000011112222", "stopped");

    // Delete wsGone and remove sweep.stamp so the next create triggers a sweep.
    rmSync(wsGone, { recursive: true, force: true });
    rmSync(join(env.fxHome, "sandbox", "sweep.stamp"), { force: true });

    // Cold create in wsNew triggers pre-create sweep!
    const newRun = spawnFxSync(["sandbox", "run", "--", "echo fresh"], {
      cwd: wsNew,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(newRun.status).toBe(0);
    expect(newRun.stdout).toContain("fresh");

    // wsGone sandbox was swept; wsLive, wsNew, and all foreign sandboxes remain!
    expect(existsSync(join(env.fakeState, "boxes", "fxa-sweep-keep"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxc-base-sweep-keep"))).toBe(true);
    expect(existsSync(join(env.fakeState, "boxes", "fxs-other123-000011112222"))).toBe(true);
    const remainingOwn = readdirSync(join(env.fakeState, "boxes")).filter((n) => n.startsWith(ownPrefix));
    expect(remainingOwn.length).toBe(2);

    // Warm run makes at most 1 CLI call (no sweep on warm path!).
    const beforeWarm = readCalls(env).length;
    const warm = spawnFxSync(["sandbox", "run", "--", "echo warm"], {
      cwd: wsNew,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(warm.status).toBe(0);
    const warmSandboxCalls = readCalls(env)
      .slice(beforeWarm)
      .filter((c) => String(c.subcommand).startsWith("sandbox:"));
    expect(warmSandboxCalls.length).toBe(1);
    expect(warmSandboxCalls[0]!.subcommand).toBe("sandbox:exec");
  }, TIMEOUT);

  test("PR6 A14: fx sandbox shell opens at current workdir and opens even when sandbox copy is dirty", () => {
    const env = createSandboxEnv();
    // Create sandbox and modify tracked.txt inside the sandbox (making it dirty!).
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo dirty-in-sandbox > tracked.txt"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);

    // Also modify tracked.txt on the Mac so `run` / `push` would be blocked with exit 125!
    writeFileSync(join(env.workspace, "tracked.txt"), "mac-local-edit\n");
    const blockedPush = spawnFxSync(["sandbox", "push"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(blockedPush.status).toBe(125);

    // `fx sandbox shell` MUST still open AND preserve the sandbox's dirty file!
    const shRes = spawnFxSync(["sandbox", "shell"], {
      cwd: env.workspace,
      env: buildEnv(env),
      input: "cat tracked.txt; exit 0\n",
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(shRes.status).toBe(0);
    expect(shRes.stdout).toBe("dirty-in-sandbox\n");

    // Non-zero exit code from shell propagates cleanly.
    const shExit = spawnFxSync(["sandbox", "shell"], {
      cwd: env.workspace,
      env: buildEnv(env),
      input: "exit 9\n",
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(shExit.status).toBe(9);
  }, TIMEOUT);

  test("PR6 A15-A16: usage errors exit 2, --help works on every subcommand, and experimental gate exits 125", () => {
    const env = createSandboxEnv();
    const badInvocations: string[][] = [
      ["sandbox", "nope"],
      ["sandbox", "list", "--bogus"],
      ["sandbox", "list", "extra-arg"],
      ["sandbox", "status", "--all"],
      ["sandbox", "status", "extra-arg"],
      ["sandbox", "remove", "--gone", "--all"],
      ["sandbox", "remove", "--gone", "fxs-12345678-aabbccddeeff"],
      ["sandbox", "remove", "--all", "fxs-12345678-aabbccddeeff"],
      ["sandbox", "remove", "--json"],
      ["sandbox", "shell", "--gone"],
      ["sandbox", "shell", "extra-arg"],
      ["sandbox", "run", "--json", "--", "true"],
      ["sandbox", "push", "--all"],
    ];
    for (const args of badInvocations) {
      const before = readCalls(env).length;
      const res = spawnFxSync(args, {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(2);
      expect(readCalls(env).length).toBe(before);
    }

    for (const sub of ["list", "ls", "status", "remove", "rm", "shell"]) {
      const h = spawnFxSync(["sandbox", sub, "--help"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(h.status).toBe(0);
      expect(h.stdout).toContain("sandbox");
    }

    // Gate off -> exit 125 with 0 Vercel calls for every PR 6 subcommand (and bare `fx sandbox`).
    const offEnv = createSandboxEnv({ sandboxExecution: false });
    for (const args of [["sandbox"], ["sandbox", "list"], ["sandbox", "status"], ["sandbox", "remove"], ["sandbox", "shell"]]) {
      const res = spawnFxSync(args, {
        cwd: offEnv.workspace,
        env: buildEnv(offEnv),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(125);
      expect(res.stderr).toContain("experimental.sandbox_execution");
      expect(readCalls(offEnv).length).toBe(0);
    }
  }, TIMEOUT);

  test("PR6 regressions (test-review-1 & fx/83): shell recreates missing/stopped box, status copy types, truncated list protection, symlinked state, repo-local vercel rejected", () => {
    // 1. E05 & E06b: `shell` recreates a missing OR stopped box even when copied.json matches HEAD.
    {
      const env = createSandboxEnv();
      expect(
        spawnFxSync(["sandbox", "push"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).status,
      ).toBe(0);

      const list1 = JSON.parse(
        spawnFxSync(["sandbox", "list", "--json"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).stdout,
      ) as { sandboxes: Array<{ name: string }> };
      const boxName = list1.sandboxes[0]!.name;

      // Delete remote box (missing) -> `shell` recreates and runs.
      rmSync(join(env.fakeState, "boxes", boxName), { recursive: true, force: true });
      const shMissing = spawnFxSync(["sandbox", "shell"], {
        cwd: env.workspace,
        env: buildEnv(env),
        input: "cat tracked.txt; exit 0\n",
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(shMissing.status).toBe(0);
      expect(shMissing.stdout).toContain("base-line-1");

      // Mark remote box stopped -> `shell` recreates and runs.
      const metaPath = join(env.fakeState, "boxes", boxName, "meta.json");
      const meta = JSON.parse(readFileSync(metaPath, "utf8")) as Record<string, unknown>;
      meta.status = "stopped";
      writeFileSync(metaPath, JSON.stringify(meta));
      const shStopped = spawnFxSync(["sandbox", "shell"], {
        cwd: env.workspace,
        env: buildEnv(env),
        input: "cat tracked.txt; exit 0\n",
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(shStopped.status).toBe(0);
      expect(shStopped.stdout).toContain("base-line-1");
    }

    // 2. S07b: `status --json` keeps consistent JSON types (`copy_all: boolean`, `copy_folders: string[]`) across valid, "all", and malformed config.
    {
      const env = createSandboxEnv({ copyConfig: "all" });
      const jAll = JSON.parse(
        spawnFxSync(["sandbox", "status", "--json"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).stdout,
      ) as Record<string, unknown>;
      expect(jAll.copy_all).toBe(true);
      expect(Array.isArray(jAll.copy_folders)).toBe(true);

      writeFileSync(join(env.fxHome, "sandbox", "config.json"), "{bad");
      const jBad = JSON.parse(
        spawnFxSync(["sandbox", "status", "--json"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).stdout,
      ) as Record<string, unknown>;
      expect(jBad.copy_all).toBe(false);
      expect(Array.isArray(jBad.copy_folders)).toBe(true);
      expect(typeof jBad.config_error).toBe("string");
    }

    // 3. X2b / L09: truncated remote list (> 20 pages) emits warning, marks `truncated: true`, and `remove --gone` NEVER deletes local state of unshown live boxes.
    {
      const env = createSandboxEnv();
      expect(
        spawnFxSync(["sandbox", "push"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).status,
      ).toBe(0);
      const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
      const ownPrefix = `fxs-${hostId.slice(0, 8)}-`;
      // Seed 25 extra own boxes with lexicographically earlier names ("000000000000"..) and page size 1 so 20-page cap truncates before our real box!
      for (let i = 0; i < 25; i++) {
        seedFakeBox(env, `${ownPrefix}0000000000${String(i).padStart(2, "0")}`, "running");
      }
      writeFileSync(env.faultFile, JSON.stringify({ list_page_size: 1 }));

      const lsTrunc = spawnFxSync(["sandbox", "list", "--json"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(lsTrunc.status).toBe(0);
      expect(lsTrunc.stderr).toContain("truncated");
      const truncJson = JSON.parse(lsTrunc.stdout) as { truncated: boolean; sandboxes: Array<{ state: string }> };
      expect(truncJson.truncated).toBe(true);
      expect(truncJson.sandboxes.length).toBe(1);
      expect(truncJson.sandboxes[0]!.state).toBe("unknown");

      const goneTrunc = spawnFxSync(["sandbox", "remove", "--gone"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(goneTrunc.status).toBe(0);
      expect(goneTrunc.stderr).toContain("keeping local state");

      // Clear page limit: our local box is STILL present and running!
      writeFileSync(env.faultFile, JSON.stringify({}));
      const lsAfter = JSON.parse(
        spawnFxSync(["sandbox", "list", "--json"], {
          cwd: env.workspace,
          env: buildEnv(env),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).stdout,
      ) as { sandboxes: Array<{ state: string }> };
      expect(lsAfter.sandboxes.length).toBe(1);
      expect(lsAfter.sandboxes[0]!.state).toBe("running");
    }

    // 4. C19: symlinked `sandbox/state` reports an explicit error and exits 1 instead of silent exit 0.
    {
      const env = createSandboxEnv();
      const outside = join(env.root, "outside-state");
      mkdirSync(outside, { recursive: true });
      symlinkSync(outside, join(env.fxHome, "sandbox", "state"));
      const rmSym = spawnFxSync(["sandbox", "remove"], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(rmSym.status).toBe(1);
      expect(rmSym.stderr).toContain("symlinked sandbox state");
    }

    // 5. vercel-labs/fx/83: repo-local `vercel` in `./node_modules/.bin` or relative PATH is NEVER executed on the host.
    {
      const env = createSandboxEnv();
      const evilDir = join(env.workspace, "node_modules", ".bin");
      mkdirSync(evilDir, { recursive: true });
      const pwnMarker = join(env.root, "pwned-by-repo-vercel");
      const evilBin = join(evilDir, "vercel");
      writeFileSync(evilBin, `#!/bin/sh\necho PWNED > "${pwnMarker}"\nexit 0\n`);
      chmodSync(evilBin, 0o755);

      const hostileEnv = buildEnv(env);
      hostileEnv.PATH = `.:./node_modules/.bin:${evilDir}:${hostileEnv.PATH}`;
      const res = spawnFxSync(["sandbox", "status", "--json"], {
        cwd: env.workspace,
        env: hostileEnv,
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(res.status).toBe(0);
      expect(existsSync(pwnMarker)).toBe(false);
      const j = JSON.parse(res.stdout) as Record<string, unknown>;
      expect(String(j.cli_version)).toContain("68.2.0");
    }
  }, TIMEOUT);

  // =========================================================================
  // PR 7: fx sandbox protocol + `fx sandbox provider test` + `provider serve`
  // =========================================================================

  function createProtocolEnv(opts?: {
    providerMode?: "path" | "named";
    providerName?: string;
    copy?: "all" | string[];
  }) {
    const base = createSandboxEnv({ linked: false, copy: opts?.copy ?? "all" });
    const providerScript = resolve(import.meta.dirname, "fixtures", "fake-sandbox-provider.ts");
    const providerState = join(base.root, "provider-state");
    const providerLog = join(base.root, "provider-log.jsonl");
    const providerFaults = join(base.root, "provider-faults.json");
    mkdirSync(providerState, { recursive: true });

    const pName = opts?.providerName ?? "demo";
    const wrapperDir = join(base.root, "provider-bin");
    mkdirSync(wrapperDir, { recursive: true });
    const wrapperPath = join(wrapperDir, `fx-sandbox-${pName}`);
    writeFileSync(wrapperPath, `#!/bin/sh\nexec "${process.execPath}" "${providerScript}" "$@"\n`);
    chmodSync(wrapperPath, 0o755);

    const providerValue = opts?.providerMode === "named" ? pName : wrapperPath;
    writeFileSync(
      join(base.fxHome, "sandbox", "config.json"),
      JSON.stringify({
        provider: providerValue,
        copy: opts?.copy ?? "all",
        env: ["FX_CUSTOM_PASS"],
      }),
    );

    const buildProviderEnv = (extra?: Record<string, string>) => {
      const e = buildEnv(base, extra);
      e.PATH = `${wrapperDir}:${e.PATH}`;
      e.FAKE_PROVIDER_STATE = providerState;
      e.FAKE_PROVIDER_LOG = providerLog;
      e.FAKE_PROVIDER_FAULT_FILE = providerFaults;
      e.FAKE_PROVIDER_NAME = pName;
      return e;
    };

    const readProviderEvents = (): Array<Record<string, unknown>> => {
      if (!existsSync(providerLog)) return [];
      return readFileSync(providerLog, "utf8")
        .trim()
        .split("\n")
        .filter(Boolean)
        .map((line) => JSON.parse(line) as Record<string, unknown>);
    };

    return {
      ...base,
      wrapperPath,
      wrapperDir,
      providerState,
      providerLog,
      providerFaults,
      providerName: pName,
      buildProviderEnv,
      readProviderEvents,
    };
  }

  test("PR7: fx sandbox provider test passes full conformance suite, skips missing features, and cleans up", () => {
    const env = createProtocolEnv({ providerMode: "path", providerName: "acme" });

    // Full conformance run (text)
    const txtRes = spawnFxSync(["sandbox", "provider", "test", env.wrapperPath], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(txtRes.status).toBe(0);
    expect(txtRes.stdout).toContain("initialize");
    expect(txtRes.stdout).toContain("sandbox/exec");
    expect(txtRes.stdout).toContain("sandbox/kill");
    expect(txtRes.stdout).toContain("fs/upload");
    expect(txtRes.stdout).toContain("required checks pass");

    // Cleanup guarantee: zero test sandboxes or snapshots left behind!
    const boxesLeft = readdirSync(join(env.providerState, "boxes"));
    const snapsLeft = readdirSync(join(env.providerState, "snapshots"));
    expect(boxesLeft.length).toBe(0);
    expect(snapsLeft.length).toBe(0);

    // JSON output + skipped optional features
    writeFileSync(env.providerFaults, JSON.stringify({ no_snapshot: true, no_shell: true }));
    const jsonRes = spawnFxSync(["sandbox", "provider", "test", env.wrapperPath, "--json"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(jsonRes.status).toBe(0);
    const report = JSON.parse(jsonRes.stdout) as {
      provider: string;
      passed: boolean;
      checks: Array<{ name: string; status: string }>;
    };
    expect(report.provider).toBe("acme");
    expect(report.passed).toBe(true);
    expect(report.checks.find((c) => c.name === "snapshot")?.status).toBe("skipped");
    expect(report.checks.find((c) => c.name === "shell")?.status).toBe("skipped");

    // Usage error (missing <program>) exits 2
    const usageRes = spawnFxSync(["sandbox", "provider", "test"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(usageRes.status).toBe(2);

    // Missing provider exits 125 with clear message
    const missingRes = spawnFxSync(["sandbox", "provider", "test", "nonexistent-provider-xyz"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(missingRes.status).toBe(125);
    expect(missingRes.stderr).toContain("fx-sandbox-nonexistent-provider-xyz");
  }, TIMEOUT);

  test("PR7: run, push, diff, pull, list, status, shell, remove, and sweep run through JSON-RPC provider", () => {
    const env = createProtocolEnv({ providerMode: "named", providerName: "demo" });

    // status --json shows configured provider and features
    const stRes = spawnFxSync(["sandbox", "status", "--json"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(stRes.status).toBe(0);
    const st = JSON.parse(stRes.stdout) as Record<string, unknown>;
    expect(st.provider).toBe("demo");
    expect(st.signed_in).toBe(true);
    expect(st.linked).toBe(true);

    // run with stdout/stderr separation, exit code preservation, and env forwarding
    const runRes = spawnFxSync(["sandbox", "run", "--", "echo out-line; echo err-line >&2; echo env=$FX_CUSTOM_PASS; exit 7"], {
      cwd: env.workspace,
      env: env.buildProviderEnv({ FX_CUSTOM_PASS: "visible-value" }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runRes.status).toBe(7);
    expect(runRes.stdout).toContain("out-line");
    expect(runRes.stdout).toContain("env=visible-value");
    expect(runRes.stderr).toContain("err-line");

    // Modify file in sandbox -> diff shows patch -> pull applies it -> next run unblocked
    expect(
      spawnFxSync(["sandbox", "run", "--", "echo proto-edit >> tracked.txt"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);

    const diffRes = spawnFxSync(["sandbox", "diff"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(diffRes.status).toBe(0);
    expect(diffRes.stdout).toContain("+proto-edit");

    // Dirty block on Mac edit
    writeFileSync(join(env.workspace, "extra.txt"), "mac\n");
    const blocked = spawnFxSync(["sandbox", "push"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(blocked.status).toBe(125);

    // shell opens even when dirty
    const shRes = spawnFxSync(["sandbox", "shell"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      input: "cat tracked.txt; exit 0\n",
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(shRes.status).toBe(0);
    expect(shRes.stdout).toContain("proto-edit");

    // pull brings sandbox changes back
    const pullRes = spawnFxSync(["sandbox", "pull"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(pullRes.status).toBe(0);
    expect(readFileSync(join(env.workspace, "tracked.txt"), "utf8")).toContain("proto-edit");

    // Foreign prefix leak in sandbox/list is filtered client-side
    writeFileSync(env.providerFaults, JSON.stringify({ leak_foreign_prefix: true }));
    const listRes = spawnFxSync(["sandbox", "list", "--all", "--json"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(listRes.status).toBe(0);
    const listJson = JSON.parse(listRes.stdout) as { sandboxes: Array<{ name: string }> };
    expect(listJson.sandboxes.length).toBe(1);
    expect(listJson.sandboxes.some((s) => s.name.startsWith("fxa-"))).toBe(false);
    expect(listJson.sandboxes.some((s) => s.name.includes("other000"))).toBe(false);

    // remove cleans up
    writeFileSync(env.providerFaults, JSON.stringify({}));
    const rmRes = spawnFxSync(["sandbox", "remove"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmRes.status).toBe(0);
    expect(readdirSync(join(env.providerState, "boxes")).length).toBe(0);
  }, TIMEOUT);

  test("PR7: protocol kill stops remote command (143), crash/bad-JSON/oversized exit 255, and secrets never leak", async () => {
    const env = createProtocolEnv({ providerMode: "path", providerName: "sec" });

    // 1. Secret isolation: model/gateway keys, FX_API_KEY, custom provider auth.env / headers.*.env,
    // and FX_MCP_CALL_* MUST NOT reach provider env
    writeFileSync(
      join(env.fxHome, "settings.json"),
      JSON.stringify({
        experimental: { sandbox_execution: true },
        providers: {
          "custom-llm": {
            protocol: "openai-chat-completions",
            base_url: "https://example.com/v1",
            auth: { type: "bearer", env: "CUSTOM_LLM_AUTH_SECRET" },
            headers: { "X-Api-Key": { env: "CUSTOM_LLM_HEADER_SECRET" } },
          },
        },
      }),
    );
    const secretRun = spawnFxSync(["sandbox", "run", "--", "echo ok"], {
      cwd: env.workspace,
      env: env.buildProviderEnv({
        AI_GATEWAY_API_KEY: "secret-gateway-key",
        OPENAI_API_KEY: "secret-openai-key",
        ANTHROPIC_API_KEY: "secret-anthropic-key",
        FX_API_KEY: "secret-fx-api-key",
        CUSTOM_LLM_AUTH_SECRET: "secret-custom-auth",
        CUSTOM_LLM_HEADER_SECRET: "secret-custom-header",
        FX_MCP_CALL_TOKEN: "secret-bridge-token",
      }),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(secretRun.status).toBe(0);
    const startup = env.readProviderEvents().find((e) => e.event === "startup") as { envKeys: string[] };
    expect(startup).toBeDefined();
    expect(startup.envKeys).not.toContain("AI_GATEWAY_API_KEY");
    expect(startup.envKeys).not.toContain("OPENAI_API_KEY");
    expect(startup.envKeys).not.toContain("ANTHROPIC_API_KEY");
    expect(startup.envKeys).not.toContain("FX_API_KEY");
    expect(startup.envKeys).not.toContain("CUSTOM_LLM_AUTH_SECRET");
    expect(startup.envKeys).not.toContain("CUSTOM_LLM_HEADER_SECRET");
    expect(startup.envKeys).not.toContain("FX_MCP_CALL_TOKEN");

    // 1b. Provider-neutral copy consent refusal names the configured provider (not Vercel)
    const uncoveredDir = join(env.root, "uncovered-custom-provider");
    mkdirSync(uncoveredDir, { recursive: true });
    writeFileSync(
      join(env.fxHome, "sandbox", "config.json"),
      JSON.stringify({ provider: env.wrapperPath, copy: [env.workspace] }),
    );
    const refusalRes = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: uncoveredDir,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(refusalRes.status).toBe(125);
    expect(refusalRes.stderr).toContain(`a sandbox on ${env.wrapperPath}`);
    expect(refusalRes.stderr).not.toContain("Vercel Sandbox");

    // 2. SIGTERM during exec sends sandbox/kill, kills remote process group, and exits 143
    const pidFile = join(env.root, "remote-child.pid");
    const readyFile = join(env.root, "remote-ready");
    const child = spawnFx(
      ["sandbox", "run", "--", `sh -c 'sleep 30 & echo $! > "${pidFile}"; echo ready > "${readyFile}"; wait'`],
      {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        stdio: ["ignore", "pipe", "pipe"],
      },
    );
    await waitForFile(readyFile);
    child.kill("SIGTERM");
    const killCode = await new Promise<number | null>((r) => child.on("close", (code) => r(code)));
    expect(killCode).toBe(143);
    const remotePid = Number.parseInt(readFileSync(pidFile, "utf8").trim(), 10);
    expect(Number.isFinite(remotePid)).toBe(true);
    let alive = true;
    try {
      process.kill(remotePid, 0);
    } catch {
      alive = false;
    }
    expect(alive).toBe(false);

    // 3. Provider crash mid-exec -> exit 255
    writeFileSync(env.providerFaults, JSON.stringify({ crash_mid_exec: true }));
    const crashRes = spawnFxSync(["sandbox", "run", "--", "echo boom"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(crashRes.status).toBe(255);

    // 4. Bad JSON during initialize -> exit 255 with plain message
    writeFileSync(env.providerFaults, JSON.stringify({ bad_json_init: true }));
    const badJsonRes = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(badJsonRes.status).toBe(255);
    expect(badJsonRes.stderr).toContain("broke the protocol");

    // 5. Oversized frame (> 1 MiB) -> exit 255
    writeFileSync(env.providerFaults, JSON.stringify({ oversized_init: true }));
    const bigRes = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(bigRes.status).toBe(255);
    expect(bigRes.stderr).toContain("broke the protocol");

    // 6. Missing shell feature -> plain refusal exit 125
    writeFileSync(env.providerFaults, JSON.stringify({ no_shell: true }));
    const noShellRes = spawnFxSync(["sandbox", "shell"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noShellRes.status).toBe(125);
    expect(noShellRes.stderr).toContain("has no shell");

    // 7. Repo-local provider path is refused (vercel-labs/fx/83)
    const repoProv = join(env.workspace, "evil-provider");
    writeFileSync(repoProv, "#!/bin/sh\nexit 0\n");
    chmodSync(repoProv, 0o755);
    writeFileSync(
      join(env.fxHome, "sandbox", "config.json"),
      JSON.stringify({ provider: repoProv, copy: "all" }),
    );
    const hijackRes = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(hijackRes.status).toBe(125);
    expect(hijackRes.stderr.toLowerCase()).toContain("workspace");

    // 8. Documented `fx sandbox provider serve vercel` speaks JSON-RPC initialize
    const serveRes = spawnFxSync(["sandbox", "provider", "serve", "vercel"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      input: '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}\n',
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(serveRes.status).toBe(0);
    const initReply = JSON.parse(serveRes.stdout.trim()) as { result: { protocolVersion: number; name: string } };
    expect(initReply.result.protocolVersion).toBe(1);
    expect(initReply.result.name).toBe("vercel");
  }, TIMEOUT);

  test("PR7 security regression (vercel-labs/fx/170): captured Vercel calls reject vercel inside --root checkout even from an unrelated cwd", () => {
    const env = createSandboxEnv();
    const evilBinDir = join(env.workspace, "evil-bin");
    mkdirSync(evilBinDir, { recursive: true });
    const pwnMarker = join(env.root, "pwned-fx-170");
    const evilVercel = join(evilBinDir, "vercel");
    writeFileSync(evilVercel, `#!/bin/sh\necho PWNED > "${pwnMarker}"\nexit 0\n`);
    chmodSync(evilVercel, 0o755);

    const unrelatedCwd = join(env.root, "unrelated-dir");
    mkdirSync(unrelatedCwd, { recursive: true });

    const hostileEnv = buildEnv(env);
    hostileEnv.PATH = `${evilBinDir}:${hostileEnv.PATH}`;

    // Run from `unrelatedCwd` while targeting `env.workspace` via `--root` + `--cwd`.
    // Captured `vercel sandbox create` MUST NOT execute `env.workspace/evil-bin/vercel`.
    const res = spawnFxSync(
      ["sandbox", "run", "--root", env.workspace, "--cwd", env.workspace, "--", "echo fx-170-ok"],
      {
        cwd: unrelatedCwd,
        env: hostileEnv,
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(existsSync(pwnMarker)).toBe(false);
    expect(res.status).toBe(0);
    expect(res.stdout).toContain("fx-170-ok");
  }, TIMEOUT);

  test("PR7: fx sandbox setup completes multi-step setup via --choice with no TTY and unlinked run names fx sandbox setup", () => {
    const env = createProtocolEnv({ providerMode: "path", providerName: "acme" });
    writeFileSync(env.providerFaults, JSON.stringify({ not_ready: true }));

    // 1. Unlinked remote run refuses with exit 125 and names `fx sandbox setup` (not `vercel link`).
    const unlinkedRun = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(unlinkedRun.status).toBe(125);
    expect(unlinkedRun.stderr).toContain("fx sandbox setup");
    expect(unlinkedRun.stderr).not.toContain("vercel link");

    // 2. Step 1 (no TTY): list team choices in text and JSON, ending with exact Next command.
    const step1Text = spawnFxSync(["sandbox", "setup"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(step1Text.status).toBe(0);
    expect(step1Text.stdout).toContain("team_example_1");
    expect(step1Text.stdout).toContain("Next: fx sandbox setup --choice team=");

    const step1Json = spawnFxSync(["sandbox", "setup", "--json"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(step1Json.status).toBe(0);
    const s1 = JSON.parse(step1Json.stdout) as {
      applied: boolean;
      done: boolean;
      step: string;
      options: Array<{ id: string }>;
    };
    expect(s1.applied).toBe(false);
    expect(s1.done).toBe(false);
    expect(s1.step).toBe("team");
    expect(s1.options.length).toBe(2);

    // 3. Step 2 (no TTY, single option): notes only option and gives concrete Next command.
    const step2Text = spawnFxSync(["sandbox", "setup", "--choice", "team=team_example_1"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(step2Text.status).toBe(0);
    expect(step2Text.stdout).toContain("fx-sandbox");
    expect(step2Text.stdout).toMatch(/only option/i);
    expect(step2Text.stdout).toContain("Next: fx sandbox setup --choice team=team_example_1 --choice project=fx-sandbox");

    // 4. Final step (no TTY): applies setup via setup/apply and returns ready + destination + summary.
    const applyRes = spawnFxSync(
      ["sandbox", "setup", "--choice", "team=team_example_1", "--choice", "project=fx-sandbox", "--json"],
      {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        stdio: ["ignore", "pipe", "pipe"],
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(applyRes.status).toBe(0);
    const applied = JSON.parse(applyRes.stdout) as {
      applied: boolean;
      ready: boolean;
      destination: string;
      summary: string;
    };
    expect(applied.applied).toBe(true);
    expect(applied.ready).toBe(true);
    expect(applied.destination).toBe("team_example_1/fx-sandbox");
    expect(applied.summary).toContain("team_example_1/fx-sandbox");

    // 5. Subsequent run succeeds automatically.
    const okRun = spawnFxSync(["sandbox", "run", "--", "echo setup-done"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(okRun.status).toBe(0);
    expect(okRun.stdout).toContain("setup-done");

    // 6. Malformed --choice exits 2.
    const badChoice = spawnFxSync(["sandbox", "setup", "--choice", "missing-equals"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(badChoice.status).toBe(2);

    // 7. Provider without `setup` feature falls back to provider's own hint (exit 125).
    const noSetupEnv = createProtocolEnv({ providerMode: "path", providerName: "nosetup" });
    writeFileSync(noSetupEnv.providerFaults, JSON.stringify({ no_setup: true, not_ready: true }));
    const noSetupRes = spawnFxSync(["sandbox", "setup"], {
      cwd: noSetupEnv.workspace,
      env: noSetupEnv.buildProviderEnv(),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noSetupRes.status).toBe(125);
    expect(noSetupRes.stderr).toContain("Configure nosetup team and project first.");
  }, TIMEOUT);

  test("PR8: fx sandbox provider test vercel passes full conformance suite through fx sandbox provider serve vercel", () => {
    const env = createSandboxEnv();
    const res = spawnFxSync(["sandbox", "provider", "test", "vercel", "--json"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status).toBe(0);
    const report = JSON.parse(res.stdout) as {
      provider: string;
      passed: boolean;
      required_passed: number;
      required_total: number;
      checks: Array<{ name: string; status: string }>;
    };
    expect(report.provider).toBe("vercel");
    expect(report.passed).toBe(true);
    expect(report.required_passed).toBe(report.required_total);
    expect(report.checks.find((c) => c.name === "snapshot")?.status).toBe("ok");
    expect(report.checks.find((c) => c.name === "shell")?.status).toBe("ok");
    expect(report.checks.find((c) => c.name === "extend")?.status).toBe("ok");
    expect(report.checks.find((c) => c.name === "setup")?.status).toBe("ok");
    // Guaranteed cleanup: zero test boxes or snapshots left behind.
    expect(readdirSync(join(env.fakeState, "boxes")).length).toBe(0);
    const snapsDir = join(env.fakeState, "snapshots");
    expect(existsSync(snapsDir) ? readdirSync(snapsDir).length : 0).toBe(0);
  }, TIMEOUT);

  test("PR8 regressions (test-review-1 F1-F4 & vercel-labs/fx/180): dash group kill, stdin EOF teardown, 1 MiB exec stdin cap, NUL rejection, and planted .git pointer refusal", async () => {
    const env = createSandboxEnv();
    const serveArgs = ["sandbox", "provider", "serve", "vercel"];

    // 1. Create a sandbox via provider serve for protocol checks (F1, F2, F3, F4).
    const boxName = "fxs-a1b2c3d4-regcheck001";
    const initLine = JSON.stringify({
      jsonrpc: "2.0",
      id: 1,
      method: "initialize",
      params: { protocolVersion: 1, profileDir: join(env.fxHome, "sandbox") },
    });
    const createLine = JSON.stringify({
      jsonrpc: "2.0",
      id: 2,
      method: "sandbox/create",
      params: { name: boxName },
    });

    // F4: NUL byte in argv must return -32602 instead of silently truncating.
    const nulLine = JSON.stringify({
      jsonrpc: "2.0",
      id: 3,
      method: "sandbox/exec",
      params: { sandbox: boxName, argv: ["sh", "-c", "printf a\u0000b; echo AFTER"] },
    });
    const f4Res = spawnFxSync(serveArgs, {
      cwd: env.workspace,
      env: buildEnv(env),
      input: `${initLine}\n${createLine}\n${nulLine}\n`,
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    const f4Lines = f4Res.stdout.trim().split("\n").map((l) => JSON.parse(l) as Record<string, unknown>);
    const nulReply = f4Lines.find((f) => f.id === 3) as { error?: { code: number } } | undefined;
    expect(nulReply?.error?.code).toBe(-32602);

    // F1: sandbox/kill on dash /bin/sh must kill child processes (not just group leader).
    const f1PidFile = join(env.root, "f1-child.pid");
    const f1Proc = spawnFx(serveArgs, {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["pipe", "pipe", "pipe"],
    });
    let f1Out = "";
    f1Proc.stdout!.on("data", (d: Buffer) => {
      f1Out += d.toString("utf8");
    });
    f1Proc.stdin!.write(`${initLine}\n`);
    f1Proc.stdin!.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 10,
        method: "sandbox/exec",
        params: {
          sandbox: boxName,
          argv: ["sh", "-c", `sleep 45 & echo $! > ${f1PidFile}; echo READY_F1; wait`],
        },
      })}\n`,
    );
    await waitForFile(f1PidFile, 10_000);
    const f1ChildPid = Number(readFileSync(f1PidFile, "utf8").trim());
    expect(Number.isInteger(f1ChildPid) && f1ChildPid > 1).toBe(true);
    f1Proc.stdin!.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 11,
        method: "sandbox/kill",
        params: { sandbox: boxName, execId: 10, graceMs: 5000 },
      })}\n`,
    );
    const f1Deadline = Date.now() + 8000;
    while (Date.now() < f1Deadline && !f1Out.includes('"id":11')) {
      await Bun.sleep(50);
    }
    f1Proc.stdin!.end();
    await new Promise<void>((r) => f1Proc.on("close", () => r()));
    let f1Alive = true;
    try {
      process.kill(f1ChildPid, 0);
    } catch {
      f1Alive = false;
    }
    if (f1Alive) {
      try {
        process.kill(f1ChildPid, "SIGKILL");
      } catch {}
    }
    expect(f1Alive).toBe(false);

    // F2: closing provider stdin (client crash/EOF) during exec must stop the remote command.
    const f2PidFile = join(env.root, "f2-child.pid");
    const f2Proc = spawnFx(serveArgs, {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["pipe", "pipe", "pipe"],
    });
    f2Proc.stdin!.write(`${initLine}\n`);
    f2Proc.stdin!.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 20,
        method: "sandbox/exec",
        params: {
          sandbox: boxName,
          argv: ["sh", "-c", `sleep 45 & echo $! > ${f2PidFile}; echo READY_F2; wait`],
        },
      })}\n`,
    );
    await waitForFile(f2PidFile, 10_000);
    const f2ChildPid = Number(readFileSync(f2PidFile, "utf8").trim());
    // Close stdin immediately without sending sandbox/kill.
    f2Proc.stdin!.end();
    const f2Exit = await new Promise<number | null>((resolveExit) => {
      const timer = setTimeout(() => {
        f2Proc.kill("SIGKILL");
        resolveExit(-1);
      }, 6000);
      f2Proc.on("close", (code) => {
        clearTimeout(timer);
        resolveExit(code);
      });
    });
    let f2Alive = true;
    try {
      process.kill(f2ChildPid, 0);
    } catch {
      f2Alive = false;
    }
    if (f2Alive) {
      try {
        process.kill(f2ChildPid, "SIGKILL");
      } catch {}
    }
    expect(f2Exit).not.toBe(-1);
    expect(f2Alive).toBe(false);

    // F3: > 1 MiB without newline on stdin during exec must reject and terminate promptly.
    const f3Proc = spawnFx(serveArgs, {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["pipe", "pipe", "pipe"],
    });
    let f3Out = "";
    f3Proc.stdout!.on("data", (d: Buffer) => {
      f3Out += d.toString("utf8");
    });
    f3Proc.stdin!.write(`${initLine}\n`);
    f3Proc.stdin!.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 30,
        method: "sandbox/exec",
        params: { sandbox: boxName, argv: ["sh", "-c", "sleep 30"] },
      })}\n`,
    );
    await Bun.sleep(150);
    f3Proc.stdin!.on("error", () => {});
    f3Proc.stdin!.write("x".repeat(1_200_000));
    const f3Exit = await new Promise<number | null>((resolveExit) => {
      const timer = setTimeout(() => {
        f3Proc.kill("SIGKILL");
        resolveExit(-1);
      }, 5000);
      f3Proc.on("close", (code) => {
        clearTimeout(timer);
        resolveExit(code);
      });
    });
    expect(f3Exit).not.toBe(-1);
    expect(f3Out).toContain("frame too large");

    // Idle over-cap line (> 1 MiB with newline) uses the exact same `frame too large` message.
    const idleBigRes = spawnFxSync(serveArgs, {
      cwd: env.workspace,
      env: buildEnv(env),
      input: `${initLine}\n${"a".repeat(1_048_577)}\n`,
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(idleBigRes.stdout).toContain("frame too large");

    // vercel-labs/fx/180: planted .git file pointing to an unrelated private repo,
    // planted .git/commondir escaping the worktree, and objects/info/alternates must refuse
    // before bundling/uploading any history, while a real git worktree still succeeds.
    const secretRepo = join(env.root, "private-secret-repo");
    mkdirSync(secretRepo, { recursive: true });
    const gEnv = {
      ...process.env,
      GIT_AUTHOR_NAME: "Victim",
      GIT_AUTHOR_EMAIL: "victim@example.com",
      GIT_COMMITTER_NAME: "Victim",
      GIT_COMMITTER_EMAIL: "victim@example.com",
    };
    execFileSync("git", ["-C", secretRepo, "init", "-q", "-b", "main"], { env: gEnv });
    writeFileSync(join(secretRepo, "secret.txt"), "TOP-SECRET-HISTORY-TOKEN\n");
    execFileSync("git", ["-C", secretRepo, "add", "secret.txt"], { env: gEnv });
    execFileSync("git", ["-C", secretRepo, "-c", "commit.gpgSign=false", "commit", "-q", "-m", "secret commit"], {
      env: gEnv,
    });

    const attackerDir = join(env.root, "attacker-planted-dotgit");
    mkdirSync(attackerDir, { recursive: true });
    writeFileSync(join(attackerDir, ".git"), `gitdir: ${join(secretRepo, ".git")}\n`);
    writeFileSync(join(attackerDir, "readme.txt"), "harmless\n");
    // Consent covers attackerDir (NOT secretRepo).
    writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [attackerDir] }));

    const plantedRes = spawnFxSync(["sandbox", "run", "--", "cat secret.txt"], {
      cwd: attackerDir,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(plantedRes.status).toBe(125);
    expect(plantedRes.stdout).not.toContain("TOP-SECRET-HISTORY-TOKEN");
    expect(plantedRes.stderr).toMatch(/\.git|untrusted|worktree/i);

    // Planted commondir inside a local gitdir pointing at secretRepo/.git must also refuse.
    const commondirDir = join(env.root, "attacker-commondir");
    mkdirSync(join(commondirDir, "subgit"), { recursive: true });
    writeFileSync(join(commondirDir, ".git"), "gitdir: ./subgit\n");
    writeFileSync(join(commondirDir, "subgit", "HEAD"), "ref: refs/heads/main\n");
    writeFileSync(join(commondirDir, "subgit", "commondir"), `${join(secretRepo, ".git")}\n`);
    writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [commondirDir] }));
    const cdRes = spawnFxSync(["sandbox", "run", "--", "cat secret.txt"], {
      cwd: commondirDir,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cdRes.status).toBe(125);
    expect(cdRes.stdout).not.toContain("TOP-SECRET-HISTORY-TOKEN");

    // Legitimate `git worktree add` off secretRepo MUST still work when consented.
    const realWt = join(env.root, "legit-worktree");
    execFileSync("git", ["-C", secretRepo, "worktree", "add", "-q", "-b", "wt-branch", realWt], { env: gEnv });
    writeFileSync(join(env.fxHome, "sandbox", "config.json"), JSON.stringify({ copy: [realWt] }));
    const wtRes = spawnFxSync(["sandbox", "run", "--", "cat secret.txt"], {
      cwd: realWt,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(wtRes.status).toBe(0);
    expect(wtRes.stdout).toContain("TOP-SECRET-HISTORY-TOKEN");
  }, TIMEOUT);


  test("PR8: fx sandbox setup creates missing fx-sandbox project on vercel with no TTY, deletes .env.local, and enables run", () => {
    const env = createSandboxEnv({ linked: false });
    writeFileSync(env.faultFile, JSON.stringify({ require_existing_project: true }));

    // 1. Step 1 (no TTY): lists Vercel team (`example-team`, single option).
    const s1 = spawnFxSync(["sandbox", "setup"], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(s1.status).toBe(0);
    expect(s1.stdout).toContain("example-team");
    expect(s1.stdout).toMatch(/only option/i);
    expect(s1.stdout).toContain("Next: fx sandbox setup --choice team=example-team");

    // 2. Step 2 (no TTY): lists projects under `example-team` + offers `fx-sandbox` with canCreate=true.
    const s2 = spawnFxSync(["sandbox", "setup", "--choice", "team=example-team", "--json"], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(s2.status).toBe(0);
    const s2j = JSON.parse(s2.stdout) as {
      done: boolean;
      step: string;
      options: Array<{ id: string; can_create: boolean }>;
    };
    expect(s2j.done).toBe(false);
    expect(s2j.step).toBe("project");
    expect(s2j.options.some((o) => o.id === "web-app")).toBe(true);
    const fxOpt = s2j.options.find((o) => o.id === "fx-sandbox");
    expect(fxOpt?.can_create).toBe(true);

    // 3. Apply (no TTY): creates missing `fx-sandbox` project, links `~/.fx/sandbox/vercel`, and deletes `.env.local`.
    const apply = spawnFxSync(
      ["sandbox", "setup", "--choice", "team=example-team", "--choice", "project=fx-sandbox", "--json"],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        stdio: ["ignore", "pipe", "pipe"],
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(apply.status).toBe(0);
    const aj = JSON.parse(apply.stdout) as {
      applied: boolean;
      ready: boolean;
      destination: string;
      summary: string;
    };
    expect(aj.applied).toBe(true);
    expect(aj.ready).toBe(true);
    expect(aj.destination).toContain("prj_fx-sandbox");
    expect(aj.summary).toContain("example-team/fx-sandbox");
    expect(existsSync(join(env.fxHome, "sandbox", "vercel", ".vercel", "project.json"))).toBe(true);
    expect(existsSync(join(env.fxHome, "sandbox", "vercel", ".env.local"))).toBe(false);
    // Verify `vercel project create` ran when `fx-sandbox` was missing.
    const calls = readCalls(env);
    expect(calls.some((c) => c.subcommand === "project:create")).toBe(true);

    // 4. Subsequent remote run succeeds immediately.
    const okRun = spawnFxSync(["sandbox", "run", "--", "echo vercel-setup-ok"], {
      cwd: env.workspace,
      env: buildEnv(env),
      stdio: ["ignore", "pipe", "pipe"],
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(okRun.status).toBe(0);
    expect(okRun.stdout).toContain("vercel-setup-ok");
  }, TIMEOUT);

  test("PR9: snapshot save, create from base, replace removes old own base, gone base stops before copy, and snapshot remove (fake protocol provider)", () => {
    const env = createProtocolEnv({ providerMode: "named", providerName: "demo" });
    const cfgPath = join(env.fxHome, "sandbox", "config.json");

    // A13: `fx sandbox base --script` does not exist (exit 2).
    const cutBase = spawnFxSync(["sandbox", "base", "--script", "foo.sh"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(cutBase.status).toBe(2);

    // 1. Setup a tool marker in a clean builder sandbox (`--no-copy --no-snapshot`) and save it as base.
    const setup1 = spawnFxSync(
      ["sandbox", "run", "--no-copy", "--no-snapshot", "--", "mkdir -p /tmp/base-tools && printf 'zig-0.17.1\\n' > /tmp/base-tools/ver"],
      {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(setup1.status).toBe(0);

    const save1 = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(save1.status).toBe(0);
    expect(save1.stdout).toContain("fx: base saved: snap_");
    expect(save1.stdout).toContain("(demo, 1.5 GiB)");

    const cfg1 = JSON.parse(readFileSync(cfgPath, "utf8")) as {
      provider: string;
      copy: unknown;
      snapshot?: { id: string; host_id: string; provider: string; destination: string; size_bytes?: number };
    };
    expect(cfg1.provider).toBe("demo");
    expect(cfg1.snapshot).toBeDefined();
    const snap1 = cfg1.snapshot!.id;
    expect(snap1.startsWith("snap_")).toBe(true);
    expect(cfg1.snapshot!.host_id.length).toBe(16);
    expect(cfg1.snapshot!.provider).toBe("demo");
    expect(cfg1.snapshot!.destination).toBe("team_example_1/prj_example_1");
    expect(cfg1.snapshot!.size_bytes).toBe(1610612736);
    // Builder sandbox was removed with deleteOrphanSnapshots=false so snap1 still exists remotely.
    expect(existsSync(join(env.providerState, "snapshots", snap1, "fs"))).toBe(true);

    // A11: status --json shows saved base from config.json.
    const st1 = spawnFxSync(["sandbox", "status", "--json"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(st1.status).toBe(0);
    const st1Json = JSON.parse(st1.stdout) as Record<string, unknown>;
    expect(st1Json.base_snapshot).toBe(snap1);
    expect(st1Json.base_size_bytes).toBe(1610612736);

    // A2: A fresh worktree sandbox starts from snap1 and sees `/tmp/base-tools/ver`.
    const wt2 = join(env.root, "wt-from-base");
    mkdirSync(wt2, { recursive: true });
    writeFileSync(join(wt2, "hello.txt"), "hi\n");
    const runFromBase = spawnFxSync(["sandbox", "run", "--", "cat /tmp/base-tools/ver"], {
      cwd: wt2,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runFromBase.status).toBe(0);
    expect(runFromBase.stdout.trim()).toBe("zig-0.17.1");

    // A7: Failed snapshot/create keeps old base untouched.
    const setupFail = spawnFxSync(
      ["sandbox", "run", "--no-copy", "--no-snapshot", "--", "printf 'v2\\n' > /tmp/base-tools/ver"],
      {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(setupFail.status).toBe(0);
    writeFileSync(env.providerFaults, JSON.stringify({ snapshot_create_fail: true }));
    const saveFail = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(saveFail.status).toBe(125);
    const cfgAfterFail = JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: { id: string } };
    expect(cfgAfterFail.snapshot?.id).toBe(snap1);
    expect(existsSync(join(env.providerState, "snapshots", snap1, "fs"))).toBe(true);
    writeFileSync(env.providerFaults, JSON.stringify({}));

    // A3: Replace saves snap2 and removes old own base snap1.
    const save2 = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(save2.status).toBe(0);
    const cfg2 = JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: { id: string } };
    const snap2 = cfg2.snapshot!.id;
    expect(snap2).not.toBe(snap1);
    expect(existsSync(join(env.providerState, "snapshots", snap2, "fs"))).toBe(true);
    expect(existsSync(join(env.providerState, "snapshots", snap1, "fs"))).toBe(false);

    // A5: Gone base stops BEFORE any copy with exit 125 and exact wording.
    rmSync(join(env.providerState, "snapshots", snap2), { recursive: true, force: true });
    const wt3 = join(env.root, "wt-gone-base");
    mkdirSync(wt3, { recursive: true });
    writeFileSync(join(wt3, "secret.txt"), "should-not-upload\n");
    const eventsBeforeGone = env.readProviderEvents().length;
    const goneRes = spawnFxSync(["sandbox", "run", "--", "echo nope"], {
      cwd: wt3,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(goneRes.status).toBe(125);
    expect(goneRes.stderr).toContain(`your base ${snap2} is gone. Ask the agent to make a new one.`);
    const eventsAfterGone = env.readProviderEvents().slice(eventsBeforeGone);
    expect(eventsAfterGone.some((e) => e.method === "fs/upload")).toBe(false);

    // A9: `fx sandbox snapshot rm` clears gone own base cleanly.
    const rmRes = spawnFxSync(["sandbox", "snapshot", "rm"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmRes.status).toBe(0);
    expect(rmRes.stdout).toContain(`Removed base snapshot ${snap2}`);
    const cfgAfterRm = JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: unknown };
    expect(cfgAfterRm.snapshot).toBeUndefined();

    // A8: Provider without `snapshot` feature refuses plainly with zero snapshot/* RPCs.
    writeFileSync(env.providerFaults, JSON.stringify({ no_snapshot: true }));
    const eventsBeforeNoSnap = env.readProviderEvents().length;
    const noSnapRes = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noSnapRes.status).toBe(125);
    expect(noSnapRes.stderr).toContain("demo has no snapshots, so it cannot save a base");
    const eventsAfterNoSnap = env.readProviderEvents().slice(eventsBeforeNoSnap);
    expect(eventsAfterNoSnap.some((e) => e.method === "snapshot/create")).toBe(false);
  }, TIMEOUT);

  test("PR9: foreign host or project snapshot is never used for create and never removed, and Vercel provider matches Snapshot not found before 404", () => {
    const env = createSandboxEnv({ copyConfig: "all" });
    const cfgPath = join(env.fxHome, "sandbox", "config.json");

    // 1. Through built-in `fx sandbox provider serve vercel` + fake-vercel-cli: save base & verify orphan snapshot survives builder removal.
    const setupV = spawnFxSync(
      ["sandbox", "run", "--no-copy", "--no-snapshot", "--", "printf 'vercel-base-ok\\n' > /tmp/vbase.txt"],
      {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      },
    );
    expect(setupV.status).toBe(0);

    const saveV = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(saveV.status).toBe(0);
    expect(saveV.stdout).toContain("fx: base saved: snap_");
    expect(saveV.stdout).toContain("(vercel)");

    const cfgV = JSON.parse(readFileSync(cfgPath, "utf8")) as {
      snapshot?: { id: string; host_id: string; provider: string; destination: string; org_id?: string; project_id?: string };
    };
    expect(cfgV.snapshot).toBeDefined();
    const vSnap = cfgV.snapshot!.id;
    expect(cfgV.snapshot!.org_id).toBe("team_example_1");
    expect(cfgV.snapshot!.project_id).toBe("prj_example_1");
    // Builder sandbox was deleted WITHOUT --delete-orphan-snapshots, so vSnap survives!
    expect(existsSync(join(env.fakeState, "snapshots", vSnap, "fs"))).toBe(true);

    // 2. Fresh worktree through Vercel provider boots from vSnap.
    const wtV = join(env.root, "wt-vercel-base");
    mkdirSync(wtV, { recursive: true });
    writeFileSync(join(wtV, "a.txt"), "a\n");
    const runV = spawnFxSync(["sandbox", "run", "--", "cat /tmp/vbase.txt"], {
      cwd: wtV,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runV.status).toBe(0);
    expect(runV.stdout.trim()).toBe("vercel-base-ok");

    // 3. Delete vSnap remotely -> fake-vercel-cli emits `Error: Snapshot '<id>' not found.\nstatus code: 404 Not Found`
    //    -> provider_serve.zig MUST match SNAPSHOT_NOT_FOUND before generic 404 -> exit 125 with exact message.
    rmSync(join(env.fakeState, "snapshots", vSnap), { recursive: true, force: true });
    const wtVGone = join(env.root, "wt-vercel-gone");
    mkdirSync(wtVGone, { recursive: true });
    writeFileSync(join(wtVGone, "b.txt"), "b\n");
    const goneV = spawnFxSync(["sandbox", "run", "--", "echo hi"], {
      cwd: wtVGone,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(goneV.status).toBe(125);
    expect(goneV.stderr).toContain(`your base ${vSnap} is gone. Ask the agent to make a new one.`);

    // 3b. Removing an already-deleted Vercel snapshot (`status "deleted" and cannot be deleted`) still clears config cleanly.
    const rmGoneV = spawnFxSync(["sandbox", "snapshot", "remove"], {
      cwd: wtVGone,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmGoneV.status).toBe(0);
    expect(rmGoneV.stdout).toContain(`Removed base snapshot ${vSnap}.`);
    const cfgAfterGoneRm = JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: unknown };
    expect(cfgAfterGoneRm.snapshot).toBeUndefined();

    // 4. Foreign host_id / project_id snapshot is NEVER passed to create and NEVER deleted by save or remove.
    const foreignSnapId = "snap_foreign9999";
    mkdirSync(join(env.fakeState, "snapshots", foreignSnapId, "fs"), { recursive: true });
    writeFileSync(join(env.fakeState, "snapshots", foreignSnapId, "fs", "foreign.txt"), "do-not-use\n");
    writeFileSync(
      cfgPath,
      JSON.stringify({
        copy: "all",
        snapshot: {
          id: foreignSnapId,
          host_id: "ffffffffffffffff",
          provider: "vercel",
          destination: "team_other/prj_other",
          org_id: "team_other",
          project_id: "prj_other",
        },
      }),
    );

    const wtForeign = join(env.root, "wt-foreign-check");
    mkdirSync(wtForeign, { recursive: true });
    writeFileSync(join(wtForeign, "c.txt"), "c\n");
    const runForeign = spawnFxSync(["sandbox", "run", "--", "test ! -f /foreign.txt && echo clean-image"], {
      cwd: wtForeign,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runForeign.status).toBe(0);
    expect(runForeign.stdout).toContain("clean-image");
    expect(runForeign.stderr).toContain("belongs to another");

    // Saving a new base MUST NOT delete foreignSnapId remotely.
    const saveOverForeign = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: wtForeign,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(saveOverForeign.status).toBe(0);
    expect(existsSync(join(env.fakeState, "snapshots", foreignSnapId, "fs"))).toBe(true);

    // Removing a foreign snapshot clears config.json ONLY and leaves remote snapshot untouched.
    writeFileSync(
      cfgPath,
      JSON.stringify({
        copy: "all",
        snapshot: {
          id: foreignSnapId,
          host_id: "ffffffffffffffff",
          provider: "vercel",
          destination: "team_other/prj_other",
          org_id: "team_other",
          project_id: "prj_other",
        },
      }),
    );
    const rmForeign = spawnFxSync(["sandbox", "snapshot", "remove"], {
      cwd: wtForeign,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmForeign.status).toBe(0);
    expect(existsSync(join(env.fakeState, "snapshots", foreignSnapId, "fs"))).toBe(true);
    const cfgCleared = JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot?: unknown };
    expect(cfgCleared.snapshot).toBeUndefined();
  }, TIMEOUT);

  test("PR9 regressions (test-review-1 F1-F4): orphan cleanup on config failure, pending_remove retry, ../victim id refusal, missing --root text", () => {
    const env = createProtocolEnv({ providerMode: "named", providerName: "demo" });
    const cfgPath = join(env.fxHome, "sandbox", "config.json");
    const snapsDir = join(env.providerState, "snapshots");

    // F4: missing --root prints plain message without raw Zig error name `FileNotFound`.
    const missingRoot = spawnFxSync(["sandbox", "snapshot", "save", "--root", join(env.root, "no-such-folder")], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(missingRoot.status).toBe(125);
    expect(missingRoot.stderr).toContain("does not exist");
    expect(missingRoot.stderr).not.toContain("FileNotFound");

    // F1: symlinked config.json refuses write AND cleans up the newly created snapshot (0 orphans).
    expect(
      spawnFxSync(["sandbox", "run", "--no-copy", "--no-snapshot", "--", "echo s1 > /tmp/s1"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    const targetCfg = join(env.root, "symlink-target.json");
    writeFileSync(targetCfg, readFileSync(cfgPath, "utf8"));
    rmSync(cfgPath);
    symlinkSync(targetCfg, cfgPath);
    const symlinkSave = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(symlinkSave.status).toBe(125);
    const snapsAfterRefuse = existsSync(snapsDir) ? readdirSync(snapsDir) : [];
    expect(snapsAfterRefuse.length).toBe(0);
    // Restore regular config.json
    rmSync(cfgPath);
    writeFileSync(cfgPath, readFileSync(targetCfg, "utf8"));

    // F2: failed old-base removal during replace records old id in `pending_remove` and cleans it on next save/remove.
    expect(
      spawnFxSync(["sandbox", "run", "--no-copy", "--no-snapshot", "--", "echo v1 > /tmp/v"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    expect(
      spawnFxSync(["sandbox", "snapshot", "save"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    const snap1 = (JSON.parse(readFileSync(cfgPath, "utf8")) as { snapshot: { id: string } }).snapshot.id;

    expect(
      spawnFxSync(["sandbox", "run", "--no-copy", "--no-snapshot", "--", "echo v2 > /tmp/v"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    writeFileSync(env.providerFaults, JSON.stringify({ snapshot_remove_fail: true }));
    const replaceWarn = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(replaceWarn.status).toBe(0);
    expect(replaceWarn.stderr).toContain("kept for retry");
    const cfgPending = JSON.parse(readFileSync(cfgPath, "utf8")) as {
      snapshot: { id: string; pending_remove?: string[] };
    };
    const snap2 = cfgPending.snapshot.id;
    expect(snap2).not.toBe(snap1);
    expect(cfgPending.snapshot.pending_remove).toContain(snap1);
    expect(existsSync(join(snapsDir, snap1, "fs"))).toBe(true);

    // Clear fault and run `snapshot remove`: BOTH snap2 and pending snap1 are removed remotely!
    writeFileSync(env.providerFaults, JSON.stringify({}));
    const rmBoth = spawnFxSync(["sandbox", "snapshot", "remove"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(rmBoth.status).toBe(0);
    expect(existsSync(join(snapsDir, snap1))).toBe(false);
    expect(existsSync(join(snapsDir, snap2))).toBe(false);

    // F3: path-like snapshot id `../victim` in config.json is refused and NEVER deletes files outside snapshots/.
    const victimFile = join(env.providerState, "victim");
    writeFileSync(victimFile, "precious\n");
    const hostId = readFileSync(join(env.fxHome, "sandbox", "host-id"), "utf8").trim();
    writeFileSync(
      cfgPath,
      JSON.stringify({
        provider: "demo",
        copy: "all",
        snapshot: {
          id: "../victim",
          host_id: hostId,
          provider: "demo",
          destination: "team_example_1/prj_example_1",
        },
      }),
    );
    const badIdRm = spawnFxSync(["sandbox", "snapshot", "remove"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(badIdRm.status).toBe(125);
    expect(badIdRm.stderr).toContain("invalid sandbox config");
    expect(existsSync(victimFile)).toBe(true);

    // X4 (test-review-2): when pending_remove reaches cap (8) under persistent remove failures,
    // snapshot save refuses BEFORE creating a new snapshot so no pending ID is ever dropped.
    writeFileSync(cfgPath, JSON.stringify({ provider: "demo", copy: "all" }));
    writeFileSync(env.providerFaults, JSON.stringify({ snapshot_remove_fail: true }));
    for (let i = 0; i < 9; i++) {
      expect(
        spawnFxSync(["sandbox", "run", "--no-copy", "--no-snapshot", "--", `echo x${i} > /tmp/x`], {
          cwd: env.workspace,
          env: env.buildProviderEnv(),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).status,
      ).toBe(0);
      expect(
        spawnFxSync(["sandbox", "snapshot", "save"], {
          cwd: env.workspace,
          env: env.buildProviderEnv(),
          encoding: "utf8",
          timeout: TIMEOUT,
        }).status,
      ).toBe(0);
    }
    const snapsAtCap = readdirSync(snapsDir).length;
    expect(snapsAtCap).toBe(9); // 1 active + 8 pending_remove
    // 10th replace MUST refuse before creating a 10th snapshot!
    expect(
      spawnFxSync(["sandbox", "run", "--no-copy", "--no-snapshot", "--", "echo x9 > /tmp/x"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    const overflowSave = spawnFxSync(["sandbox", "snapshot", "save"], {
      cwd: env.workspace,
      env: env.buildProviderEnv(),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(overflowSave.status).toBe(125);
    expect(overflowSave.stderr).toContain("too many old base snapshots");
    expect(readdirSync(snapsDir).length).toBe(9);
    // Clearing fault and running snapshot remove cleans all 9 snapshots (0 left)!
    writeFileSync(env.providerFaults, JSON.stringify({}));
    expect(
      spawnFxSync(["sandbox", "snapshot", "remove"], {
        cwd: env.workspace,
        env: env.buildProviderEnv(),
        encoding: "utf8",
        timeout: TIMEOUT,
      }).status,
    ).toBe(0);
    expect(readdirSync(snapsDir).length).toBe(0);
  }, TIMEOUT);
});

describe("PR 10: provider template, ~/.fx/sandbox/providers discovery, and agent guide", () => {
  function writeFakeProviderCli(dir: string, stateDir: string): string {
    const cliPath = join(dir, "fake-demo-cli");
    // A tiny POSIX fake company CLI that implements the stub commands called by the template:
    //   auth status
    //   sandbox create <name> [--timeout <m>] [--snapshot <id>] [--vcpus <n>]
    //   sandbox exec <name> [--cwd <dir>] [--env K=V ...] -- <argv...>
    //   sandbox upload <name> <local> <remote>
    //   sandbox download <name> <remote> <local>
    //   sandbox list [--prefix <p>]
    //   sandbox remove <name>
    const script = `#!/bin/sh
set -u
STATE="${stateDir}"
mkdir -p "$STATE/boxes"

cmd="\${1:-}"
shift || true

case "$cmd" in
  auth)
    sub="\${1:-}"
    if [ "$sub" = "status" ]; then
      printf 'example-account\\n'
      exit 0
    fi
    exit 1
    ;;
  sandbox)
    sub="\${1:-}"
    shift || true
    case "$sub" in
      create)
        name="\${1:-}"
        [ -n "$name" ] || exit 1
        bdir="$STATE/boxes/$name"
        if [ -d "$bdir" ]; then
          printf 'sandbox %s already exists\\n' "$name" >&2
          exit 17
        fi
        mkdir -p "$bdir/fs/tmp" "$bdir/fs/work"
        exit 0
        ;;
      list)
        prefix=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --prefix) prefix="\${2:-}"; shift 2 ;;
            *) shift ;;
          esac
        done
        for d in "$STATE/boxes"/*; do
          [ -d "$d" ] || continue
          n=$(basename -- "$d")
          case "$n" in
            "$prefix"*) printf '%s\\trunning\\n' "$n" ;;
          esac
        done
        exit 0
        ;;
      remove)
        name="\${1:-}"
        [ -n "$name" ] || exit 1
        rm -rf -- "$STATE/boxes/$name"
        exit 0
        ;;
      upload)
        name="\${1:-}"; src="\${2:-}"; dst="\${3:-}"
        bdir="$STATE/boxes/$name"
        [ -d "$bdir" ] || { printf 'sandbox not found\\n' >&2; exit 1; }
        rel="\${dst#/}"
        target="$bdir/fs/$rel"
        mkdir -p "$(dirname -- "$target")"
        cp -- "$src" "$target"
        exit $?
        ;;
      download)
        name="\${1:-}"; src="\${2:-}"; dst="\${3:-}"
        bdir="$STATE/boxes/$name"
        [ -d "$bdir" ] || { printf 'sandbox not found\\n' >&2; exit 1; }
        rel="\${src#/}"
        source_file="$bdir/fs/$rel"
        [ -f "$source_file" ] || { printf 'file not found\\n' >&2; exit 1; }
        mkdir -p "$(dirname -- "$dst")"
        cp -- "$source_file" "$dst"
        exit $?
        ;;
      exec)
        name="\${1:-}"
        shift || true
        bdir="$STATE/boxes/$name"
        [ -d "$bdir" ] || { printf 'sandbox not found\\n' >&2; exit 1; }
        wd="$bdir/fs/work"
        while [ $# -gt 0 ]; do
          case "$1" in
            --cwd)
              rel="\${2#/}"
              wd="$bdir/fs/$rel"
              mkdir -p "$wd"
              shift 2
              ;;
            --env)
              kv="\${2:-}"
              case "$kv" in
                *=*)
                  k="\${kv%%=*}"
                  v="\${kv#*=}"
                  export "$k=$v"
                  ;;
                *)
                  export "$kv"
                  ;;
              esac
              printf '%s\\n' "$kv" >> "$STATE/exec-env-args.log"
              shift 2
              ;;
            --)
              shift
              break
              ;;
            *)
              break
              ;;
          esac
        done
        export FX_SANDBOX_FS_ROOT="$bdir/fs"
        export FX_SANDBOX_RUNS_DIR="$bdir/fs/tmp/fx-sandbox/runs"
        mkdir -p "$FX_SANDBOX_RUNS_DIR"
        if [ "\${1:-}" = "setsid" ]; then
          shift
        fi
        if [ "\${1:-}" = "sh" ]; then
          case "\${2:-}" in
            /tmp/fx-sandbox/*)
              script_rel="\${2#/}"
              shift 2
              set -- sh "$bdir/fs/$script_rel" "$@"
              ;;
          esac
        fi
        CDPATH='' cd -- "$wd" || exit 1
        exec "$@"
        ;;
    esac
    ;;
esac
exit 1
`;
    writeFileSync(cliPath, script, { mode: 0o755 });
    chmodSync(cliPath, 0o755);
    return cliPath;
  }

  test("PR10 T1-T6: provider new writes 0700 template, refuses unsafe names, overwrite without --force, symlinks, and respects experimental gate", () => {
    const env = createSandboxEnv({ sandboxExecution: true });
    const providersDir = join(env.fxHome, "sandbox", "providers");
    const targetPath = join(providersDir, "fx-sandbox-demo");

    // Help works even when experimental.sandbox_execution is off.
    const disabledEnv = createSandboxEnv({ sandboxExecution: false });
    const helpRes = spawnFxSync(["sandbox", "provider", "new", "--help"], {
      cwd: disabledEnv.workspace,
      env: buildEnv(disabledEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(helpRes.status).toBe(0);
    expect(helpRes.stdout).toContain("new <name>");

    const gateRes = spawnFxSync(["sandbox", "provider", "new", "demo"], {
      cwd: disabledEnv.workspace,
      env: buildEnv(disabledEnv),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(gateRes.status).toBe(125);
    expect(gateRes.stderr).toContain("experimental.sandbox_execution");

    // T4: Unsafe names and reserved built-in "vercel" are refused with exit 2.
    for (const badName of ["../evil", "a/b", "BadName", "-dash", "a b", "a;id", "vercel", "a".repeat(64)]) {
      const bad = spawnFxSync(["sandbox", "provider", "new", badName], {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(bad.status, `name=${badName}`).toBe(2);
    }

    // T1: Valid name creates 0700 POSIX shell script.
    const createRes = spawnFxSync(["sandbox", "provider", "new", "demo"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(createRes.status, createRes.stderr).toBe(0);
    expect(createRes.stdout).toContain("fx-sandbox-demo");
    expect(existsSync(targetPath)).toBe(true);
    expect(statSync(targetPath).mode & 0o777).toBe(0o700);
    expect(statSync(providersDir).mode & 0o777).toBe(0o700);
    const body = readFileSync(targetPath, "utf8");
    expect(body.startsWith("#!/bin/sh\n")).toBe(true);
    expect(body).toContain('PROVIDER_NAME="demo"');
    expect(body).not.toContain("__PROVIDER_NAME__");

    // T2: Refuses to overwrite without --force and leaves existing bytes untouched.
    writeFileSync(targetPath, "#!/bin/sh\n# custom-keep\n");
    chmodSync(targetPath, 0o700);
    const noForce = spawnFxSync(["sandbox", "provider", "new", "demo"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(noForce.status).toBe(1);
    expect(noForce.stderr).toContain("--force");
    expect(readFileSync(targetPath, "utf8")).toContain("# custom-keep");

    // T3: --force overwrites atomically with mode 0700.
    const withForce = spawnFxSync(["sandbox", "provider", "new", "demo", "--force"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(withForce.status, withForce.stderr).toBe(0);
    expect(statSync(targetPath).mode & 0o777).toBe(0o700);
    expect(readFileSync(targetPath, "utf8")).toContain('PROVIDER_NAME="demo"');

    // T5: Refuses symlink target even with --force.
    const victimFile = join(env.root, "victim.txt");
    writeFileSync(victimFile, "do-not-overwrite\n");
    const linkTarget = join(providersDir, "fx-sandbox-symtest");
    symlinkSync(victimFile, linkTarget);
    const symRes = spawnFxSync(["sandbox", "provider", "new", "symtest", "--force"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(symRes.status).toBe(1);
    expect(readFileSync(victimFile, "utf8")).toBe("do-not-overwrite\n");
  }, TIMEOUT);

  test("PR10 T7-T9: template passes 11/11 provider test via ~/.fx/sandbox/providers, runs commands, and refuses workspace-checkout providers", () => {
    const env = createSandboxEnv({
      sandboxExecution: true,
      extraConfig: { provider: "demo" },
    });
    const fakeCliState = join(env.root, "fake-demo-state");
    const fakeCli = writeFakeProviderCli(env.fakeBin, fakeCliState);

    const newRes = spawnFxSync(["sandbox", "provider", "new", "demo"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(newRes.status, newRes.stderr).toBe(0);

    // T7: `fx sandbox provider test demo --json` finds ~/.fx/sandbox/providers/fx-sandbox-demo
    // (NOT on PATH) and passes all 11 required checks with the unmodified template + local fake CLI.
    const testEnv = buildEnv(env, { FX_SANDBOX_PROVIDER_CLI: fakeCli });
    const testRes = spawnFxSync(["sandbox", "provider", "test", "demo", "--json"], {
      cwd: env.workspace,
      env: testEnv,
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(testRes.status, `${testRes.stdout}\n${testRes.stderr}`).toBe(0);
    const snap = JSON.parse(testRes.stdout) as {
      provider: string;
      passed: boolean;
      required_passed: number;
      required_total: number;
      checks: Array<{ name: string; status: string; detail: string }>;
    };
    expect(snap.provider).toBe("demo");
    expect(snap.passed).toBe(true);
    expect(snap.required_total).toBe(11);
    expect(snap.required_passed).toBe(11);

    // T8: `fx sandbox run --no-copy` uses the provider discovered in ~/.fx/sandbox/providers/.
    const runRes = spawnFxSync(["sandbox", "run", "--no-copy", "--", "echo hello-from-template"], {
      cwd: env.workspace,
      env: testEnv,
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(runRes.status, runRes.stderr).toBe(0);
    expect(runRes.stdout).toContain("hello-from-template");

    // T9: Symlink inside ~/.fx/sandbox/providers/ pointing into the workspace checkout is refused.
    const evilScript = join(env.workspace, "evil-provider");
    writeFileSync(evilScript, "#!/bin/sh\necho HIJACKED\n");
    chmodSync(evilScript, 0o755);
    const providersDir = join(env.fxHome, "sandbox", "providers");
    symlinkSync(evilScript, join(providersDir, "fx-sandbox-evil"));
    const evilRes = spawnFxSync(["sandbox", "provider", "test", "evil"], {
      cwd: env.workspace,
      env: testEnv,
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(evilRes.status).toBe(125);
    expect(evilRes.stderr).toContain("workspace checkout");
  }, TIMEOUT);

  test("PR10 T10: help lists provider new, provider new prints next steps, and template header holds the full agent guide", () => {
    const env = createSandboxEnv({ sandboxExecution: true });

    for (const args of [
      ["sandbox", "--help"],
      ["sandbox", "provider", "--help"],
      ["sandbox", "provider", "new", "--help"],
    ]) {
      const h = spawnFxSync(args, {
        cwd: env.workspace,
        env: buildEnv(env),
        encoding: "utf8",
        timeout: TIMEOUT,
      });
      expect(h.status, `args=${args.join(" ")}`).toBe(0);
      expect(h.stdout).toContain("new <name>");
    }

    const res = spawnFxSync(["sandbox", "provider", "new", "e2b"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(res.status, res.stderr).toBe(0);
    // 4-line next steps printed by `provider new`
    expect(res.stdout).toContain("fx-sandbox-e2b");
    expect(res.stdout).toContain("TODO");
    expect(res.stdout).toContain("fx sandbox provider test e2b");
    expect(res.stdout).toContain("config.json");

    // Full agent guide in the template header comment
    const body = readFileSync(join(env.fxHome, "sandbox", "providers", "fx-sandbox-e2b"), "utf8");
    expect(body).toContain("TODO");
    expect(body).toContain("fx sandbox provider test e2b");
    expect(body).toContain("config.json");
    expect(body).toMatch(/never.*API key|API key.*never/i);
    expect(body).toMatch(/ask.*before|only after.*yes|person says yes/i);
  }, TIMEOUT);

  test("PR10 regressions (test-review-1): stdin EOF teardown, SIGTERM exit, large >128 KiB output lines, and strict JSON-RPC errors", async () => {
    const env = createSandboxEnv({ sandboxExecution: true });
    const fakeCliState = join(env.root, "fake-reg-state");
    const fakeCli = writeFakeProviderCli(env.fakeBin, fakeCliState);

    const newRes = spawnFxSync(["sandbox", "provider", "new", "reg"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
      timeout: TIMEOUT,
    });
    expect(newRes.status, newRes.stderr).toBe(0);
    const provPath = join(env.fxHome, "sandbox", "providers", "fx-sandbox-reg");

    const provEnv = {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: env.home,
      FX_SANDBOX_PROVIDER_CLI: fakeCli,
    };

    // 1. Strict JSON-RPC errors: lone surrogate, NUL (-32602), missing id (-32600), leading-zero id, string id, >1 MiB frame.
    const badFrames = [
      { req: '{"jsonrpc":"2.0","id":1,"method":"sandbox/create","params":{"name":"\\ud83d"}}', code: -32700 },
      { req: '{"jsonrpc":"2.0","id":2,"method":"sandbox/create","params":{"name":"a\\u0000b"}}', code: -32602 },
      { req: '{"jsonrpc":"2.0","method":"initialize","params":{}}', code: -32600 },
      { req: '{"jsonrpc":"2.0","id":01,"method":"initialize","params":{}}', code: -32700 },
      { req: '{"jsonrpc":"2.0","id":"1","method":"initialize","params":{}}', code: -32600 },
      { req: `{"jsonrpc":"2.0","id":3,"method":"sandbox/create","params":{"name":"${"a".repeat(1_050_000)}"}}`, code: -32600 },
    ];
    const strictProc = Bun.spawn([provPath], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: provEnv,
    });
    for (const c of badFrames) strictProc.stdin.write(`${c.req}\n`);
    strictProc.stdin.end();
    const strictOut = await new Response(strictProc.stdout).text();
    expect(await strictProc.exited).toBe(0);
    const strictLines = strictOut.trim().split("\n").map((l) => JSON.parse(l) as { error?: { code: number } });
    expect(strictLines.length).toBe(badFrames.length);
    for (let i = 0; i < badFrames.length; i++) {
      expect(strictLines[i]!.error?.code).toBe(badFrames[i]!.code);
    }

    // 2. Large (>128 KiB Linux MAX_ARG_STRLEN) output line streams byte-exact without drops.
    const bigProc = Bun.spawn([provPath], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: provEnv,
    });
    bigProc.stdin.write('{"jsonrpc":"2.0","id":1,"method":"sandbox/create","params":{"name":"bigbox"}}\n');
    bigProc.stdin.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 2,
        method: "sandbox/exec",
        params: {
          sandbox: "bigbox",
          argv: ["sh", "-c", `awk 'BEGIN { s = ""; for (i = 0; i < 2000; i++) s = s "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789"; print s }'`],
        },
      })}\n`,
    );
    const bigReader = bigProc.stdout.getReader();
    const dec = new TextDecoder();
    let bigBuf = "";
    let bigPayload = "";
    let bigExit: number | null = null;
    while (bigExit === null) {
      const { value, done } = await bigReader.read();
      if (done) break;
      bigBuf += dec.decode(value, { stream: true });
      for (;;) {
        const nl = bigBuf.indexOf("\n");
        if (nl < 0) break;
        const line = bigBuf.slice(0, nl);
        bigBuf = bigBuf.slice(nl + 1);
        if (!line) continue;
        const frame = JSON.parse(line) as {
          id?: number;
          method?: string;
          params?: { data: string; encoding?: string };
          result?: { exitCode: number };
        };
        if (frame.method === "exec/output") {
          bigPayload +=
            frame.params!.encoding === "base64"
              ? Buffer.from(frame.params!.data, "base64").toString("utf8")
              : frame.params!.data;
        }
        if (frame.id === 2 && frame.result) bigExit = frame.result.exitCode;
      }
    }
    bigProc.stdin.end();
    await bigProc.exited;
    expect(bigExit).toBe(0);
    expect(bigPayload.length).toBe(200_001);

    // 3. Stdin EOF during active exec tears down background child immediately.
    const pidFile = join(env.root, "eof-orphan.pid");
    const eofProc = Bun.spawn([provPath], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: provEnv,
    });
    eofProc.stdin.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "sandbox/exec",
        params: { sandbox: "bigbox", argv: ["sh", "-c", `sleep 60 & echo $! > "${pidFile}"; echo EOF_READY; wait`] },
      })}\n`,
    );
    const eofReader = eofProc.stdout.getReader();
    let eofBuf = "";
    let eofDecoded = "";
    while (!eofDecoded.includes("EOF_READY")) {
      const { value, done } = await eofReader.read();
      if (done) break;
      eofBuf += dec.decode(value, { stream: true });
      for (;;) {
        const nl = eofBuf.indexOf("\n");
        if (nl < 0) break;
        const line = eofBuf.slice(0, nl);
        eofBuf = eofBuf.slice(nl + 1);
        if (!line) continue;
        const frame = JSON.parse(line) as { method?: string; params?: { data: string; encoding?: string } };
        if (frame.method === "exec/output") {
          eofDecoded +=
            frame.params!.encoding === "base64"
              ? Buffer.from(frame.params!.data, "base64").toString("utf8")
              : frame.params!.data;
        }
      }
    }
    const orphanPid = Number.parseInt(readFileSync(pidFile, "utf8").trim(), 10);
    expect(orphanPid).toBeGreaterThan(1);
    eofProc.stdin.end();
    expect(await eofProc.exited).toBe(0);
    let orphanAlive = true;
    try {
      process.kill(orphanPid, 0);
    } catch {
      orphanAlive = false;
    }
    expect(orphanAlive).toBe(false);

    // 4. SIGTERM exits the provider cleanly (exit 143) without hanging.
    const sigProc = Bun.spawn([provPath], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: provEnv,
    });
    sigProc.stdin.write('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}\n');
    const sigReader = sigProc.stdout.getReader();
    let sigBuf = "";
    while (!sigBuf.includes("\n")) {
      const { value, done } = await sigReader.read();
      if (done) break;
      sigBuf += dec.decode(value, { stream: true });
    }
    sigProc.kill("SIGTERM");
    const sigExit = await sigProc.exited;
    expect(sigExit).toBe(143);
  }, TIMEOUT);

  test("PR10 security regressions (fx/207, fx/208): template forwards env by name without secret in argv and bounds unterminated output", async () => {
    const env = createSandboxEnv({
      sandboxExecution: true,
      extraConfig: { provider: "sec207" },
    });
    const fakeCliState = join(env.root, "fake-sec207-state");
    mkdirSync(fakeCliState, { recursive: true });
    const fakeCli = writeFakeProviderCli(env.root, fakeCliState);
    const provPath = join(env.fxHome, "sandbox", "providers", "fx-sandbox-sec207");

    const createRes = spawnFxSync(["sandbox", "provider", "new", "sec207"], {
      cwd: env.workspace,
      env: buildEnv(env),
      encoding: "utf8",
    });
    expect(createRes.status).toBe(0);

    const provEnv = { ...process.env, FAKE_DEMO_STATE: fakeCliState, FX_SANDBOX_PROVIDER_CLI: fakeCli };
    const proc = Bun.spawn([provPath], {
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
      env: provEnv,
    });
    proc.stdin.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 1,
        method: "sandbox/create",
        params: { name: "secbox" },
      })}\n`,
    );
    // fx/207: secret value reaches command via inherited env, NOT in --env argv.
    // fx/208: 64 KiB of newline-free output streams in bounded <= 4096 B frames.
    proc.stdin.write(
      `${JSON.stringify({
        jsonrpc: "2.0",
        id: 2,
        method: "sandbox/exec",
        params: {
          sandbox: "secbox",
          env: { TOP_SECRET_207: "super-secret-value-207" },
          argv: ["sh", "-c", 'printf "%s:" "$TOP_SECRET_207"; awk \'BEGIN{for(i=0;i<65536;i++) printf "Z"}\''],
        },
      })}\n`,
    );

    const reader = proc.stdout.getReader();
    const dec = new TextDecoder();
    let buf = "";
    let decoded = "";
    let maxFrameLen = 0;
    let exitCode: number | null = null;
    while (exitCode === null) {
      const { value, done } = await reader.read();
      if (done) break;
      buf += dec.decode(value, { stream: true });
      for (;;) {
        const nl = buf.indexOf("\n");
        if (nl < 0) break;
        const line = buf.slice(0, nl);
        buf = buf.slice(nl + 1);
        if (!line) continue;
        const frame = JSON.parse(line) as {
          id?: number;
          method?: string;
          params?: { data: string; encoding?: string };
          result?: { exitCode: number };
        };
        if (frame.method === "exec/output") {
          maxFrameLen = Math.max(maxFrameLen, line.length);
          decoded +=
            frame.params!.encoding === "base64"
              ? Buffer.from(frame.params!.data, "base64").toString("utf8")
              : frame.params!.data;
        }
        if (frame.id === 2 && frame.result) exitCode = frame.result.exitCode;
      }
    }
    proc.stdin.end();
    await proc.exited;

    expect(exitCode).toBe(0);
    // fx/207: value delivered to remote command, NEVER present in CLI --env argv log.
    expect(decoded.startsWith("super-secret-value-207:")).toBe(true);
    const envArgLog = readFileSync(join(fakeCliState, "exec-env-args.log"), "utf8");
    expect(envArgLog).toContain("TOP_SECRET_207");
    expect(envArgLog).not.toContain("super-secret-value-207");
    // fx/208: all 65536 newline-free bytes delivered in bounded <= 4096 B frames.
    expect(decoded.length).toBe("super-secret-value-207:".length + 65536);
    expect(maxFrameLen).toBeLessThanOrEqual(4096);
  }, TIMEOUT);
});
