// End-to-end scenario runner for the fx black-box network chaos sandbox.
// Always starts fx through `../fx-spawn` (`spawnFx`) or `../tmux-helpers`
// (`TmuxSession`), uses isolated homes via `createIsolatedTestHome()`, and
// passes explicit `timeout` options to `ps`/`lsof`.
import { createHash } from "node:crypto";
import {
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  writeFileSync,
} from "node:fs";
import { dirname, join, resolve, sep } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  fxChildEnv,
} from "../../evals/eval-helpers";
import { spawnFx } from "../fx-spawn";
import { shellQuote, TmuxSession } from "../tmux-helpers";
import { runTrace } from "../trace-report";
import { startControlServer, type ControlServer } from "./control";
import { scaleMs } from "./prng";
import { resolveProfile } from "./profiles";
import { ChaosProxy } from "./proxy";
import { parseSandboxMode } from "./scenarios";
import { makeSandboxCa } from "./tls-ca";
import type {
  CheckResult,
  LinkProfile,
  SandboxEvent,
  SandboxMode,
  SandboxStats,
  Scenario,
  ScenarioExpectations,
  ScenarioReport,
} from "./types";
import { DEFAULT_SANDBOX_MODEL, startFakeUpstream, type FakeUpstream } from "./upstream";

const FAKE_GATEWAY_KEY = "sandbox-fake-key-do-not-leak-0123456789";

export interface RunScenarioOptions {
  mode?: SandboxMode;
  /** Required guard before `mode: "live"` will connect to external hosts. */
  confirmLive?: boolean;
  seed?: number;
  timeScale?: number;
  bin?: string;
  outDir?: string;
  controlPort?: number;
  promptOverride?: string;
  modelOverride?: string;
  onEvent?: (ev: SandboxEvent) => void;
}

export interface RunInteractiveOptions {
  mode?: SandboxMode;
  confirmLive?: boolean;
  profile?: string | LinkProfile;
  scenario?: Scenario;
  seed?: number;
  timeScale?: number;
  bin?: string;
  controlPort?: number;
  fxArgs?: string[];
  /** Reuse the developer's current HOME instead of an isolated temp home (live only). */
  useCurrentHome?: boolean;
}

function sha256File(filePath: string): string {
  const hash = createHash("sha256");
  hash.update(readFileSync(filePath));
  return hash.digest("hex");
}

function sampleProcMemKiB(pid: number): { rss: number; vsz: number } | null {
  const res = Bun.spawnSync(["ps", "-o", "rss=,vsz=", "-p", String(pid)], {
    stdout: "pipe",
    stderr: "pipe",
    timeout: 5_000,
  });
  if (res.exitCode !== 0) return null;
  const parts = res.stdout.toString("utf8").trim().split(/\s+/);
  if (parts.length < 2) return null;
  const rss = Number(parts[0]);
  const vsz = Number(parts[1]);
  return Number.isFinite(rss) && Number.isFinite(vsz) ? { rss, vsz } : null;
}

function sampleProcFds(pid: number): number | null {
  const res = Bun.spawnSync(["lsof", "-nP", "-p", String(pid)], {
    stdout: "pipe",
    stderr: "pipe",
    timeout: 5_000,
  });
  if (res.exitCode !== 0) return null;
  const lines = res.stdout.toString("utf8").split("\n").filter((l) => l.trim().length > 0);
  return Math.max(0, lines.length - 1);
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

function buildPrompt(base: string, paddingBytes?: number): string {
  if (!paddingBytes || paddingBytes <= 0) return base;
  const unit = "sandbox-padding-line-0123456789abcdef\n";
  const count = Math.ceil(paddingBytes / unit.length);
  return `${base}\n\n${unit.repeat(count).slice(0, paddingBytes)}`;
}

function countTraceRecords(tracePath: string): { networkCalls: number; netSteps: number } {
  let networkCalls = 0;
  let netSteps = 0;
  const raw = readFileSync(tracePath, "utf8");
  for (const line of raw.split("\n")) {
    if (!line.trim()) continue;
    const obj = JSON.parse(line) as { type?: string };
    if (obj.type === "network_call") networkCalls += 1;
    if (obj.type === "net_step") netSteps += 1;
  }
  return { networkCalls, netSteps };
}

export function evaluateExpectations(
  exp: ScenarioExpectations,
  ctx: {
    exitCode: number | null;
    timedOut: boolean;
    elapsedMs: number;
    stdout: string;
    stderr: string;
    pane?: string;
    stats: SandboxStats;
    leakCorpus: string[];
  },
): CheckResult[] {
  const checks: CheckResult[] = [];
  const add = (name: string, pass: boolean, detail: string) => checks.push({ name, pass, detail });

  add("not_timed_out", !ctx.timedOut, ctx.timedOut ? "fx process timed out" : `finished in ${ctx.elapsedMs}ms`);

  if (exp.exitCode !== undefined) {
    add("exit_code", ctx.exitCode === exp.exitCode, `expected ${exp.exitCode}, got ${ctx.exitCode}`);
  }
  if (exp.expectNonZeroExit) {
    add(
      "non_zero_exit",
      ctx.exitCode !== null && ctx.exitCode !== 0,
      `expected non-zero exit code, got ${ctx.exitCode}`,
    );
  }
  for (const needle of exp.stdoutContains ?? []) {
    add(`stdout_contains:${needle}`, ctx.stdout.includes(needle), ctx.stdout.includes(needle) ? "found" : "missing");
  }
  for (const needle of exp.stdoutNotContains ?? []) {
    add(`stdout_not_contains:${needle}`, !ctx.stdout.includes(needle), ctx.stdout.includes(needle) ? "unexpectedly found" : "absent");
  }
  for (const needle of exp.stderrContains ?? []) {
    add(`stderr_contains:${needle}`, ctx.stderr.includes(needle), ctx.stderr.includes(needle) ? "found" : "missing");
  }
  for (const needle of exp.stderrNotContains ?? []) {
    add(`stderr_not_contains:${needle}`, !ctx.stderr.includes(needle), ctx.stderr.includes(needle) ? "unexpectedly found" : "absent");
  }
  if (ctx.pane !== undefined) {
    for (const needle of exp.paneContains ?? []) {
      add(`pane_contains:${needle}`, ctx.pane.includes(needle), ctx.pane.includes(needle) ? "found" : "missing");
    }
    for (const needle of exp.paneNotContains ?? []) {
      add(`pane_not_contains:${needle}`, !ctx.pane.includes(needle), ctx.pane.includes(needle) ? "unexpectedly found" : "absent");
    }
  }
  if (exp.maxElapsedMs !== undefined) {
    add("max_elapsed_ms", ctx.elapsedMs <= exp.maxElapsedMs, `${ctx.elapsedMs}ms <= ${exp.maxElapsedMs}ms`);
  }
  if (exp.minElapsedMs !== undefined) {
    add("min_elapsed_ms", ctx.elapsedMs >= exp.minElapsedMs, `${ctx.elapsedMs}ms >= ${exp.minElapsedMs}ms`);
  }
  if (exp.minConnections !== undefined) {
    add("min_connections", ctx.stats.connectionsTotal >= exp.minConnections, `${ctx.stats.connectionsTotal} >= ${exp.minConnections}`);
  }
  if (exp.maxConnections !== undefined) {
    add("max_connections", ctx.stats.connectionsTotal <= exp.maxConnections, `${ctx.stats.connectionsTotal} <= ${exp.maxConnections}`);
  }
  if (exp.minUpstreamRequests !== undefined) {
    add("min_upstream_requests", ctx.stats.upstreamRequests >= exp.minUpstreamRequests, `${ctx.stats.upstreamRequests} >= ${exp.minUpstreamRequests}`);
  }
  if (exp.maxUpstreamRequests !== undefined) {
    add("max_upstream_requests", ctx.stats.upstreamRequests <= exp.maxUpstreamRequests, `${ctx.stats.upstreamRequests} <= ${exp.maxUpstreamRequests}`);
  }
  if (exp.minPhaseSwitches !== undefined) {
    add("min_phase_switches", ctx.stats.phaseSwitches >= exp.minPhaseSwitches, `${ctx.stats.phaseSwitches} >= ${exp.minPhaseSwitches}`);
  }
  if (exp.minRstSent !== undefined) {
    add("min_rst_sent", ctx.stats.rstSent >= exp.minRstSent, `${ctx.stats.rstSent} >= ${exp.minRstSent}`);
  }
  if (exp.minConnectStalls !== undefined) {
    add("min_connect_stalls", ctx.stats.connectStalls >= exp.minConnectStalls, `${ctx.stats.connectStalls} >= ${exp.minConnectStalls}`);
  }
  if (exp.maxRssDeltaKiB !== undefined && ctx.stats.rssStartKiB !== null && ctx.stats.rssPeakKiB !== null) {
    const delta = ctx.stats.rssPeakKiB - ctx.stats.rssStartKiB;
    add("max_rss_delta_kib", delta <= exp.maxRssDeltaKiB, `delta ${delta} KiB <= ${exp.maxRssDeltaKiB} KiB`);
  }
  if (exp.maxVszDeltaKiB !== undefined && ctx.stats.vszStartKiB !== null && ctx.stats.vszPeakKiB !== null) {
    const delta = ctx.stats.vszPeakKiB - ctx.stats.vszStartKiB;
    add("max_vsz_delta_kib", delta <= exp.maxVszDeltaKiB, `delta ${delta} KiB <= ${exp.maxVszDeltaKiB} KiB`);
  }
  if (exp.minTraceNetworkCalls !== undefined) {
    const got = ctx.stats.traceNetworkCalls ?? -1;
    add("min_trace_network_calls", got >= exp.minTraceNetworkCalls, `${got} >= ${exp.minTraceNetworkCalls}`);
  }
  if (exp.minTraceNetSteps !== undefined) {
    const got = ctx.stats.traceNetSteps ?? -1;
    add("min_trace_net_steps", got >= exp.minTraceNetSteps, `${got} >= ${exp.minTraceNetSteps}`);
  }
  for (const secret of exp.forbidLeaks ?? []) {
    if (!secret || secret.length < 6) continue;
    const leaked = ctx.leakCorpus.some((text) => text.includes(secret));
    add("no_secret_leak", !leaked, leaked ? "secret substring leaked into output or trace" : "clean");
  }
  return checks;
}

/** A scenario file can come from someone else, so its files stay inside the workspace. */
function workspaceFilePath(workspace: string, rel: string): string {
  const path = resolve(workspace, rel);
  if (!path.startsWith(workspace + sep)) {
    throw new Error(`Workspace file ${JSON.stringify(rel)} is outside the workspace.`);
  }
  return path;
}

export async function runScenario(scenario: Scenario, opts: RunScenarioOptions = {}): Promise<ScenarioReport> {
  const mode = parseSandboxMode(opts.mode ?? scenario.defaultMode, "mode");
  if (mode === "live" && opts.confirmLive !== true) {
    throw new Error("Refusing to run in live mode without explicit confirmLive (--confirm-live).");
  }
  const isLive = mode === "live" && opts.confirmLive === true;
  const bin = resolve(opts.bin ?? FX_BIN);
  if (!existsSync(bin)) {
    throw new Error(`fx binary not found at ${bin}. Build it first with \`zig build\`.`);
  }
  const sha256 = sha256File(bin);
  const seed = opts.seed ?? scenario.seed ?? 42;
  const timeScale = opts.timeScale ?? scenario.timeScale ?? 1;
  const model = opts.modelOverride ?? scenario.upstream?.model ?? DEFAULT_SANDBOX_MODEL;
  const startedAt = new Date().toISOString();
  const wallStart = Date.now();

  const homeDir = createIsolatedTestHome();
  const rootDir = join(homeDir, "_sb");
  const ws = join(rootDir, "ws");
  const pkiDir = join(rootDir, "pki");
  const traceLogPath = join(rootDir, "fx-trace.log");
  mkdirSync(ws, { recursive: true });
  mkdirSync(pkiDir, { recursive: true });

  let upstream: FakeUpstream | null = null;
  let proxy: ChaosProxy | null = null;
  let control: ControlServer | null = null;
  let activePid: number | null = null;
  let pidStopped = false;
  const timelineTimers: ReturnType<typeof setTimeout>[] = [];
  let sampleTimer: ReturnType<typeof setInterval> | null = null;
  let caPath: string | null = null;

  let rssStartKiB: number | null = null;
  let rssPeakKiB: number | null = null;
  let rssEndKiB: number | null = null;
  let vszStartKiB: number | null = null;
  let vszPeakKiB: number | null = null;
  let vszEndKiB: number | null = null;
  let fdStart: number | null = null;
  let fdEnd: number | null = null;

  const sleepFx = async (durationMs: number) => {
    const pid = activePid;
    if (!pid || !proxy) return;
    const scaled = scaleMs(durationMs, timeScale);
    proxy.noteSleep(scaled);
    proxy.record({ type: "sleep_fx_start", detail: `pid=${pid} durationMs=${scaled}` });
    try {
      process.kill(pid, "SIGSTOP");
      pidStopped = true;
    } catch {
      return;
    }
    await sleep(scaled);
    if (pidStopped) {
      try {
        process.kill(pid, "SIGCONT");
      } catch {}
      pidStopped = false;
      proxy.record({ type: "sleep_fx_end", detail: `pid=${pid} durationMs=${scaled}` });
    }
  };

  let exitCode: number | null = null;
  let signal: string | null = null;
  let timedOut = false;
  let stdout = "";
  let stderr = "";
  let pane: string | undefined;
  let savedTraceReport: string | null = null;

  try {
    const workspaceFiles = Object.entries(scenario.client.workspaceFiles ?? {}).map(
      ([rel, content]) => [workspaceFilePath(ws, rel), content] as const,
    );
    for (const [path, content] of workspaceFiles) {
      mkdirSync(dirname(path), { recursive: true });
      writeFileSync(path, content, "utf8");
    }

    if (mode === "fake-tls") {
      const pki = makeSandboxCa(pkiDir, ["ai-gateway.vercel.sh", "*.vercel.sh", "model.test"]);
      caPath = pki.caPath;
      upstream = await startFakeUpstream(
        { ...scenario.upstream, model },
        {
          pki,
          onRequest: (rec, isModels) => {
            proxy?.noteUpstreamRequest(isModels);
            proxy?.record({
              type: "upstream_req",
              connId: rec.connId,
              detail: `${rec.method} ${rec.path} bytes=${Buffer.byteLength(rec.body)}`,
            });
          },
        },
      );
      proxy = new ChaosProxy({
        initialProfile: scenario.initialProfile,
        seed,
        timeScale,
        allowLive: false,
        hostRoutes: {
          "ai-gateway.vercel.sh:443": { host: "127.0.0.1", port: upstream.port },
          "ai-gateway.vercel.sh": { host: "127.0.0.1", port: upstream.port },
        },
        faults: scenario.faults,
        onSleepFx: (ms) => {
          void sleepFx(ms);
        },
        onEvent: opts.onEvent,
      });
    } else if (mode === "fake-http") {
      upstream = await startFakeUpstream(
        { ...scenario.upstream, model },
        {
          onRequest: (rec, isModels) => {
            proxy?.noteUpstreamRequest(isModels);
            proxy?.record({
              type: "upstream_req",
              connId: rec.connId,
              detail: `${rec.method} ${rec.path} bytes=${Buffer.byteLength(rec.body)}`,
            });
          },
        },
      );
      proxy = new ChaosProxy({
        initialProfile: scenario.initialProfile,
        seed,
        timeScale,
        allowLive: false,
        reverseTarget: { host: "127.0.0.1", port: upstream.port },
        faults: scenario.faults,
        onSleepFx: (ms) => {
          void sleepFx(ms);
        },
        onEvent: opts.onEvent,
      });
    } else if (isLive) {
      proxy = new ChaosProxy({
        initialProfile: scenario.initialProfile,
        seed,
        timeScale,
        allowLive: true,
        faults: scenario.faults,
        onSleepFx: (ms) => {
          void sleepFx(ms);
        },
        onEvent: opts.onEvent,
      });
    } else {
      throw new Error(`Refusing unconfirmed or unsupported sandbox mode ${JSON.stringify(mode)}.`);
    }

    await proxy.start();
    if (opts.controlPort !== undefined) {
      control = startControlServer(proxy, { port: opts.controlPort, onSleepFx: sleepFx });
    }

    const baseEnvOverrides: Record<string, string | undefined> = {
      HOME: homeDir,
      FX_HOME: join(homeDir, ".fx"),
      TMPDIR: rootDir,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: scenario.client.yolo ? "yolo" : "auto",
      FX_TRACE_LOG: traceLogPath,
      FX_TRACE_SCOPES: "gateway,core,stream,agent,network",
      ...(scenario.client.env ?? {}),
    };

    if (mode === "fake-tls") {
      // Leave gateway URL overrides unset so fx dials its real production
      // `https://ai-gateway.vercel.sh` URL through `HTTPS_PROXY` + `SSL_CERT_FILE`.
      // Note: startup `/credits` and `/models` GETs consume connIndex 1 and 2,
      // and the first model POST is connIndex 3.
      baseEnvOverrides.FX_MODEL = model;
      baseEnvOverrides.AI_GATEWAY_API_KEY = FAKE_GATEWAY_KEY;
      baseEnvOverrides.HTTPS_PROXY = proxy.url;
      baseEnvOverrides.https_proxy = proxy.url;
      baseEnvOverrides.HTTP_PROXY = undefined;
      baseEnvOverrides.http_proxy = undefined;
      baseEnvOverrides.NO_PROXY = "";
      baseEnvOverrides.no_proxy = "";
      baseEnvOverrides.FX_GATEWAY_BASE_URL = undefined;
      baseEnvOverrides.FX_GATEWAY_CHAT_URL = undefined;
      baseEnvOverrides.FX_TEST_GATEWAY_CHAT_URL = undefined;
      baseEnvOverrides.FX_TEST_GATEWAY_MODELS_URL = undefined;
      baseEnvOverrides.SSL_CERT_FILE = caPath!;
    } else if (mode === "fake-http") {
      const directUrl = `http://127.0.0.1:${upstream!.port}`;
      baseEnvOverrides.FX_MODEL = model;
      baseEnvOverrides.AI_GATEWAY_API_KEY = FAKE_GATEWAY_KEY;
      baseEnvOverrides.FX_GATEWAY_BASE_URL = directUrl;
      baseEnvOverrides.FX_TEST_GATEWAY_MODELS_URL = `${directUrl}/coding-agent/v1/models`;
      baseEnvOverrides.FX_GATEWAY_CHAT_URL = `${proxy.url}/v4/ai/language-model`;
      baseEnvOverrides.FX_TEST_GATEWAY_CHAT_URL = `${proxy.url}/v4/ai/language-model`;
    } else if (isLive) {
      if (opts.modelOverride || scenario.upstream?.model) {
        baseEnvOverrides.FX_MODEL = model;
      }
      baseEnvOverrides.HTTPS_PROXY = proxy.url;
      baseEnvOverrides.https_proxy = proxy.url;
      baseEnvOverrides.HTTP_PROXY = proxy.url;
      baseEnvOverrides.http_proxy = proxy.url;
      baseEnvOverrides.NO_PROXY = "127.0.0.1,localhost";
      baseEnvOverrides.no_proxy = "127.0.0.1,localhost";
      if (process.env.AI_GATEWAY_API_KEY) baseEnvOverrides.AI_GATEWAY_API_KEY = process.env.AI_GATEWAY_API_KEY;
      if (process.env.VERCEL_OIDC_TOKEN) baseEnvOverrides.VERCEL_OIDC_TOKEN = process.env.VERCEL_OIDC_TOKEN;
    } else {
      throw new Error(`Refusing unconfirmed or unsupported sandbox mode ${JSON.stringify(mode)}.`);
    }

    const scheduleTimeline = () => {
      for (const step of scenario.timeline ?? []) {
        const delay = scaleMs(step.atMs, timeScale);
        const t = setTimeout(() => {
          if (!proxy) return;
          switch (step.action) {
            case "switch":
              if (step.profile) proxy.switchProfile(resolveProfile(step.profile), step.onExisting ?? "keep");
              break;
            case "drop-all":
              proxy.dropAll(step.how ?? "rst");
              break;
            case "blackhole-all":
              proxy.blackholeAll(step.durationMs ?? 0);
              break;
            case "sleep-fx":
              void sleepFx(step.durationMs ?? 2_000);
              break;
            case "note":
              proxy.record({ type: "note", detail: step.text ?? "" });
              break;
          }
        }, delay);
        timelineTimers.push(t);
      }
    };

    const startSampling = (pid: number) => {
      const sample = () => {
        const mem = sampleProcMemKiB(pid);
        if (mem) {
          if (rssStartKiB === null) rssStartKiB = mem.rss;
          if (vszStartKiB === null) vszStartKiB = mem.vsz;
          rssPeakKiB = rssPeakKiB === null ? mem.rss : Math.max(rssPeakKiB, mem.rss);
          vszPeakKiB = vszPeakKiB === null ? mem.vsz : Math.max(vszPeakKiB, mem.vsz);
          rssEndKiB = mem.rss;
          vszEndKiB = mem.vsz;
        }
        const fds = sampleProcFds(pid);
        if (fds !== null) {
          if (fdStart === null) fdStart = fds;
          fdEnd = fds;
        }
      };
      sample();
      sampleTimer = setInterval(sample, 400);
    };

    const timeoutMs = scenario.client.timeoutMs ?? 30_000;

    if (scenario.client.kind === "tui") {
      const tuiEnv: Record<string, string | undefined> = { ...baseEnvOverrides };
      const tuiStderrPath = join(rootDir, "tui-stderr.log");
      const extraArgs = [...(scenario.client.args ?? [])];
      if (scenario.client.yolo && !extraArgs.includes("--yolo")) extraArgs.push("--yolo");
      const session = await TmuxSession.create({
        cmd: `${shellQuote(bin)} ${extraArgs.map(shellQuote).join(" ")}`.trim(),
        cwd: ws,
        env: tuiEnv,
        stderrPath: tuiStderrPath,
        width: scenario.client.cols ?? 120,
        height: scenario.client.rows ?? 36,
      });
      try {
        await session.waitForComposer(Math.min(15_000, timeoutMs));
        scheduleTimeline();
        const prompts =
          scenario.client.prompts ??
          [{ send: buildPrompt(scenario.client.prompt ?? "hi", scenario.client.promptPaddingBytes), waitFor: "SANDBOX_OK" }];
        for (let i = 0; i < prompts.length; i++) {
          const p = prompts[i];
          if (i > 0) await sleep(250);
          await session.sendText(p.send);
          await session.waitForReplyAndTurnEnd(p.waitFor, p.timeoutMs ?? timeoutMs);
        }
        pane = await session.captureFullScrollback();
        if (scenario.client.captureTrace) {
          const traceReport = await runTrace(session, rootDir, 15_000);
          savedTraceReport = traceReport.path;
        }
        await session.sendText("/exit");
        await sleep(300);
        exitCode = 0;
      } catch (err) {
        pane = await session.capturePane().catch(() => "");
        stderr = (err as Error).message;
        exitCode = 1;
        if (stderr.toLowerCase().includes("timed out")) timedOut = true;
      } finally {
        await session.kill().catch(() => {});
        if (existsSync(tuiStderrPath)) {
          stderr = `${stderr}\n${readFileSync(tuiStderrPath, "utf8")}`.trim();
        }
      }
    } else {
      const prompt = buildPrompt(opts.promptOverride ?? scenario.client.prompt ?? "hi", scenario.client.promptPaddingBytes);
      const args = ["ask", "--no-save"];
      if (scenario.client.kind === "ask-json") args.push("--json");
      if (scenario.client.kind === "ask-stream") args.push("--stream-events");
      if (scenario.client.yolo) args.push("--yolo");
      args.push(...(scenario.client.args ?? []));
      // Pass large prompts via stdin so Linux MAX_ARG_STRLEN (128 KiB) is never exceeded.
      const promptViaStdin = Buffer.byteLength(prompt, "utf8") > 32 * 1024;
      const loggedArgs = args.join(" ");
      if (!promptViaStdin) args.push(prompt);

      const childEnv = fxChildEnv(baseEnvOverrides, { keepCredentials: isLive });
      const child = spawnFx(args, {
        bin,
        cwd: ws,
        env: childEnv,
        keepCredentials: isLive,
        stdio: [promptViaStdin ? "pipe" : "ignore", "pipe", "pipe"],
      });
      if (promptViaStdin) {
        child.stdin?.on("error", () => {});
        child.stdin?.end(prompt);
      }
      activePid = child.pid ?? null;
      proxy.record({ type: "fx_spawn", detail: `pid=${activePid} args=${loggedArgs}` });
      if (activePid) startSampling(activePid);
      scheduleTimeline();

      const outChunks: Buffer[] = [];
      const errChunks: Buffer[] = [];
      child.stdout?.on("data", (c: Buffer) => outChunks.push(c));
      child.stderr?.on("data", (c: Buffer) => errChunks.push(c));

      await new Promise<void>((resolveExit) => {
        const timer = setTimeout(() => {
          timedOut = true;
          if (pidStopped && activePid) {
            try {
              process.kill(activePid, "SIGCONT");
            } catch {}
            pidStopped = false;
          }
          try {
            child.kill("SIGKILL");
          } catch {}
        }, timeoutMs);
        child.once("close", (code, sig) => {
          clearTimeout(timer);
          exitCode = timedOut ? null : code;
          signal = sig ? String(sig) : null;
          resolveExit();
        });
      });

      stdout = Buffer.concat(outChunks).toString("utf8");
      stderr = Buffer.concat(errChunks).toString("utf8");
      proxy.record({ type: "fx_exit", detail: `code=${exitCode} signal=${signal} timedOut=${timedOut}` });
    }

    if (sampleTimer) clearInterval(sampleTimer);
    for (const t of timelineTimers) clearTimeout(t);
    timelineTimers.length = 0;

    if (pidStopped && activePid) {
      try {
        process.kill(activePid, "SIGCONT");
      } catch {}
      pidStopped = false;
    }

    const elapsedMs = Date.now() - wallStart;
    const stats = proxy.snapshotStats();
    stats.rssStartKiB = rssStartKiB;
    stats.rssPeakKiB = rssPeakKiB;
    stats.rssEndKiB = rssEndKiB;
    stats.vszStartKiB = vszStartKiB;
    stats.vszPeakKiB = vszPeakKiB;
    stats.vszEndKiB = vszEndKiB;
    stats.fdStart = fdStart;
    stats.fdEnd = fdEnd;

    let traceLogText = existsSync(traceLogPath) ? readFileSync(traceLogPath, "utf8") : "";
    let traceReportText = "";
    if (savedTraceReport && existsSync(savedTraceReport)) {
      const counts = countTraceRecords(savedTraceReport);
      stats.traceNetworkCalls = counts.networkCalls;
      stats.traceNetSteps = counts.netSteps;
      traceReportText = readFileSync(savedTraceReport, "utf8");
    }

    const forbidLeaks = [...(scenario.expect?.forbidLeaks ?? [])];
    if (!isLive) forbidLeaks.push(FAKE_GATEWAY_KEY);
    if (isLive) {
      if (process.env.AI_GATEWAY_API_KEY) forbidLeaks.push(process.env.AI_GATEWAY_API_KEY);
      if (process.env.VERCEL_OIDC_TOKEN) forbidLeaks.push(process.env.VERCEL_OIDC_TOKEN);
    }

    const checks = evaluateExpectations(
      { ...(scenario.expect ?? {}), forbidLeaks },
      {
        exitCode,
        timedOut,
        elapsedMs,
        stdout,
        stderr,
        pane,
        stats,
        leakCorpus: [stdout, stderr, pane ?? "", traceLogText, traceReportText],
      },
    );
    const pass = checks.every((c) => c.pass);

    let artifactsDir: string | undefined;
    let outTraceLog: string | undefined;
    let outTraceReport: string | undefined;
    if (opts.outDir) {
      artifactsDir = resolve(opts.outDir);
      mkdirSync(artifactsDir, { recursive: true });
      if (existsSync(traceLogPath)) {
        outTraceLog = join(artifactsDir, "fx-trace.log");
        copyFileSync(traceLogPath, outTraceLog);
      }
      if (savedTraceReport && existsSync(savedTraceReport)) {
        outTraceReport = join(artifactsDir, "trace-report.jsonl");
        copyFileSync(savedTraceReport, outTraceReport);
      }
      writeFileSync(
        join(artifactsDir, "events.jsonl"),
        proxy.events.map((e) => JSON.stringify(e)).join("\n") + "\n",
        "utf8",
      );
    }

    const report: ScenarioReport = {
      pass,
      scenario: scenario.name,
      mode,
      seed,
      timeScale,
      binary: bin,
      sha256,
      startedAt,
      elapsedMs,
      exitCode,
      signal,
      timedOut,
      stdout,
      stderr,
      pane,
      stats,
      checks,
      events: proxy.events,
      traceLogPath: outTraceLog,
      traceReportPath: outTraceReport,
      artifactsDir,
    };

    if (artifactsDir) {
      writeFileSync(join(artifactsDir, "report.json"), JSON.stringify(report, null, 2) + "\n", "utf8");
    }
    return report;
  } finally {
    if (sampleTimer) clearInterval(sampleTimer);
    for (const t of timelineTimers) clearTimeout(t);
    if (pidStopped && activePid) {
      try {
        process.kill(activePid, "SIGCONT");
      } catch {}
    }
    control?.stop();
    await proxy?.stop().catch(() => {});
    await upstream?.stop().catch(() => {});
    cleanupIsolatedTestHome(homeDir);
  }
}

export async function runInteractive(opts: RunInteractiveOptions = {}): Promise<number> {
  const mode = parseSandboxMode(opts.mode ?? opts.scenario?.defaultMode ?? "live", "mode");
  if (mode === "live" && opts.confirmLive !== true) {
    throw new Error("Refusing interactive live mode without --confirm-live.");
  }
  const isLive = mode === "live" && opts.confirmLive === true;
  const bin = resolve(opts.bin ?? FX_BIN);
  if (!existsSync(bin)) {
    throw new Error(`fx binary not found at ${bin}. Build it first with \`zig build\`.`);
  }
  const initialProfile = opts.profile ?? opts.scenario?.initialProfile ?? "wifi-good";
  const seed = opts.seed ?? opts.scenario?.seed ?? 42;
  const timeScale = opts.timeScale ?? opts.scenario?.timeScale ?? 1;

  const homeDir = createIsolatedTestHome();
  const pkiDir = join(homeDir, "_sb_pki");
  mkdirSync(pkiDir, { recursive: true });

  let upstream: FakeUpstream | null = null;
  let proxy: ChaosProxy | null = null;
  let control: ControlServer | null = null;
  let childPid: number | null = null;
  let pidStopped = false;
  const timers: ReturnType<typeof setTimeout>[] = [];

  const sleepFx = async (durationMs: number) => {
    if (!childPid || !proxy) return;
    const scaled = scaleMs(durationMs, timeScale);
    proxy.noteSleep(scaled);
    proxy.record({ type: "sleep_fx_start", detail: `pid=${childPid} durationMs=${scaled}` });
    try {
      process.kill(childPid, "SIGSTOP");
      pidStopped = true;
    } catch {
      return;
    }
    await sleep(scaled);
    if (pidStopped) {
      try {
        process.kill(childPid, "SIGCONT");
      } catch {}
      pidStopped = false;
      proxy.record({ type: "sleep_fx_end", detail: `pid=${childPid} durationMs=${scaled}` });
    }
  };

  try {
    let caPath: string | null = null;
    if (mode === "fake-tls") {
      const pki = makeSandboxCa(pkiDir);
      caPath = pki.caPath;
      upstream = await startFakeUpstream(opts.scenario?.upstream, { pki });
      proxy = new ChaosProxy({
        initialProfile,
        seed,
        timeScale,
        allowLive: false,
        hostRoutes: {
          "ai-gateway.vercel.sh:443": { host: "127.0.0.1", port: upstream.port },
          "ai-gateway.vercel.sh": { host: "127.0.0.1", port: upstream.port },
        },
        faults: opts.scenario?.faults,
        onSleepFx: (ms) => void sleepFx(ms),
      });
    } else if (mode === "fake-http") {
      upstream = await startFakeUpstream(opts.scenario?.upstream);
      proxy = new ChaosProxy({
        initialProfile,
        seed,
        timeScale,
        allowLive: false,
        reverseTarget: { host: "127.0.0.1", port: upstream.port },
        faults: opts.scenario?.faults,
        onSleepFx: (ms) => void sleepFx(ms),
      });
    } else if (isLive) {
      proxy = new ChaosProxy({
        initialProfile,
        seed,
        timeScale,
        allowLive: true,
        faults: opts.scenario?.faults,
        onSleepFx: (ms) => void sleepFx(ms),
      });
    } else {
      throw new Error(`Refusing unconfirmed or unsupported sandbox mode ${JSON.stringify(mode)}.`);
    }
    await proxy.start();
    control = startControlServer(proxy, { port: opts.controlPort ?? 0, onSleepFx: sleepFx });

    console.error(`[net-sandbox] mode=${mode} profile=${proxy.currentProfile.name} proxy=${proxy.url} control=${control.url}`);
    console.error(`[net-sandbox] Switch link from another terminal:`);
    console.error(`  curl -sX POST ${control.url}/switch -d '{"profile":"lte-poor","onExisting":"rst"}'`);
    console.error(`  curl -sX POST ${control.url}/switch -d '{"profile":"starlink-obstructed","onExisting":"blackhole"}'`);
    console.error(`  curl -sX POST ${control.url}/sleep-fx -d '{"durationMs":4000}'`);
    console.error(`  curl -s ${control.url}/status`);

    const envOverrides: Record<string, string | undefined> = {
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
    };
    if (!opts.useCurrentHome || !isLive) {
      envOverrides.HOME = homeDir;
      envOverrides.FX_HOME = join(homeDir, ".fx");
      envOverrides.FX_DISABLE_KEYCHAIN = "1";
    } else if (process.env.HOME) {
      envOverrides.HOME = process.env.HOME;
    }
    if (mode === "fake-tls") {
      envOverrides.FX_MODEL = DEFAULT_SANDBOX_MODEL;
      envOverrides.AI_GATEWAY_API_KEY = FAKE_GATEWAY_KEY;
      envOverrides.HTTPS_PROXY = proxy.url;
      envOverrides.NO_PROXY = "";
      envOverrides.SSL_CERT_FILE = caPath!;
    } else if (mode === "fake-http") {
      envOverrides.FX_MODEL = DEFAULT_SANDBOX_MODEL;
      envOverrides.AI_GATEWAY_API_KEY = FAKE_GATEWAY_KEY;
      envOverrides.FX_GATEWAY_BASE_URL = proxy.url;
      envOverrides.FX_GATEWAY_CHAT_URL = `${proxy.url}/v4/ai/language-model`;
      envOverrides.FX_TEST_GATEWAY_CHAT_URL = `${proxy.url}/v4/ai/language-model`;
      envOverrides.FX_TEST_GATEWAY_MODELS_URL = `${proxy.url}/coding-agent/v1/models`;
    } else if (isLive) {
      envOverrides.HTTPS_PROXY = proxy.url;
      envOverrides.HTTP_PROXY = proxy.url;
      envOverrides.NO_PROXY = "127.0.0.1,localhost";
      if (process.env.AI_GATEWAY_API_KEY) envOverrides.AI_GATEWAY_API_KEY = process.env.AI_GATEWAY_API_KEY;
      if (process.env.VERCEL_OIDC_TOKEN) envOverrides.VERCEL_OIDC_TOKEN = process.env.VERCEL_OIDC_TOKEN;
    } else {
      throw new Error(`Refusing unconfirmed or unsupported sandbox mode ${JSON.stringify(mode)}.`);
    }

    const childEnv = fxChildEnv(envOverrides, { keepCredentials: isLive });
    const child = spawnFx(opts.fxArgs ?? [], {
      bin,
      env: childEnv,
      keepCredentials: isLive,
      stdio: "inherit",
    });
    childPid = child.pid ?? null;

    for (const step of opts.scenario?.timeline ?? []) {
      timers.push(
        setTimeout(() => {
          if (!proxy) return;
          if (step.action === "switch" && step.profile) {
            proxy.switchProfile(resolveProfile(step.profile), step.onExisting ?? "keep");
          } else if (step.action === "drop-all") {
            proxy.dropAll(step.how ?? "rst");
          } else if (step.action === "blackhole-all") {
            proxy.blackholeAll(step.durationMs ?? 0);
          } else if (step.action === "sleep-fx") {
            void sleepFx(step.durationMs ?? 2_000);
          }
        }, scaleMs(step.atMs, timeScale)),
      );
    }

    const code = await new Promise<number>((resolveExit) => {
      child.once("close", (c) => resolveExit(c ?? 1));
    });
    return code;
  } finally {
    for (const t of timers) clearTimeout(t);
    if (pidStopped && childPid) {
      try {
        process.kill(childPid, "SIGCONT");
      } catch {}
    }
    control?.stop();
    await proxy?.stop().catch(() => {});
    await upstream?.stop().catch(() => {});
    cleanupIsolatedTestHome(homeDir);
  }
}
