import { afterEach, describe, expect, test } from "bun:test";
import {
  chmodSync,
  copyFileSync,
  existsSync,
  mkdirSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { createHeldSseStream, gatewayStreamedCall, sseData } from "./fixtures/tool-stream-parity";
import { replayGrids } from "./info-panel";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  killLiveTmuxSessions,
  RUNNING_ROW,
  shellQuote,
  startDynamicFakeGateway,
  startUpgradeServer,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
} from "./tmux-helpers";
import { runTrace, type TraceReport } from "./trace-report";

const SKIP = !tmuxAvailable();
const TIMEOUT = 30_000;

type GatewayHandle = ReturnType<typeof startDynamicFakeGateway>;
type UpgradeHandle = ReturnType<typeof startUpgradeServer>;

type Fixture = {
  root: string;
  home: string;
  fxHome: string;
  workspace: string;
  tmpDir: string;
  stderrPath: string;
};

const activeFixtures: Fixture[] = [];
const activeSessions: TmuxSession[] = [];
const activeGateways: GatewayHandle[] = [];
const activeUpgrades: UpgradeHandle[] = [];

afterEach(async () => {
  for (const session of activeSessions.splice(0)) {
    await session.kill();
  }
  await killLiveTmuxSessions();
  for (const gateway of activeGateways.splice(0)) {
    gateway.stop();
  }
  for (const upgrade of activeUpgrades.splice(0)) {
    upgrade.stop();
  }
  for (const fixture of activeFixtures.splice(0)) {
    cleanupIsolatedTestHome(fixture.root);
  }
});

function createFixture(settings: Record<string, unknown> = {}): Fixture {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const workspace = join(root, "workspace");
  const tmpDir = join(root, "tmp");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(fxHome, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(tmpDir, { recursive: true });
  writeFileSync(join(fxHome, "settings.json"), JSON.stringify(settings));
  writeFileSync(stderrPath, "");
  const fixture: Fixture = {
    root,
    home: realpathSync(home),
    fxHome: realpathSync(fxHome),
    workspace: realpathSync(workspace),
    tmpDir: realpathSync(tmpDir),
    stderrPath,
  };
  activeFixtures.push(fixture);
  return fixture;
}

function trackGateway(gateway: GatewayHandle): GatewayHandle {
  activeGateways.push(gateway);
  return gateway;
}

function trackUpgrade(upgrade: UpgradeHandle): UpgradeHandle {
  activeUpgrades.push(upgrade);
  return upgrade;
}

async function launchSession(
  fixture: Fixture,
  gateway: GatewayHandle,
  opts: {
    cmd?: string;
    width?: number;
    height?: number;
    remainOnExit?: boolean;
    env?: Record<string, string | undefined>;
  } = {},
): Promise<TmuxSession> {
  // Pass only explicit keys; never spread process.env or fxChildEnv(...).
  // TmuxSession injects FX_SOUND=0 and clears DEFAULT_UNSET_ENV_KEYS.
  const session = await TmuxSession.create({
    cmd: opts.cmd ?? shellQuote(FX_BIN),
    cwd: fixture.workspace,
    isolated: true,
    remainOnExit: opts.remainOnExit ?? true,
    width: opts.width ?? 120,
    height: opts.height ?? 36,
    stderrPath: fixture.stderrPath,
    env: {
      HOME: fixture.home,
      FX_HOME: fixture.fxHome,
      TMPDIR: fixture.tmpDir,
      AI_GATEWAY_API_KEY: "fake-network-recovery-rsi-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      NO_COLOR: "1",
      ...opts.env,
    },
  });
  activeSessions.push(session);
  return session;
}

function failingClipboardPath(fixture: Fixture): string {
  const bin = join(fixture.root, "clipboard-bin");
  mkdirSync(bin, { recursive: true });
  for (const name of ["pbcopy", "xclip", "osascript"]) {
    const script = join(bin, name);
    writeFileSync(script, "#!/bin/sh\nexit 1\n");
    chmodSync(script, 0o755);
  }
  return `${bin}:/usr/bin:/bin`;
}

describe.skipIf(SKIP)("tui: network recovery", () => {
  test(
    "interactive retry keeps going past 4 failures with exponential backoff",
    async () => {
      // LocalAddressGone cannot be triggered unprivileged from outside without
      // a route or IP change; its immediate-reset behavior is covered in Zig
      // unit tests and dedicated test hooks.
      const fixture = createFixture();
      const attemptTimes: number[] = [];
      const gateway = trackGateway(
        startDynamicFakeGateway(() => {
          attemptTimes.push(Date.now());
          if (attemptTimes.length <= 4) {
            return new Response(`service unavailable attempt ${attemptTimes.length}`, {
              status: 503,
            });
          }
          return fakeGatewayFinalText("KEEP_GOING_OK");
        }),
      );

      const session = await launchSession(fixture, gateway);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Keep retrying until attempt five succeeds.");
      await session.waitForReplyAndTurnEnd("KEEP_GOING_OK", 35_000);

      expect(attemptTimes).toHaveLength(5);
      const gaps = [
        attemptTimes[1]! - attemptTimes[0]!,
        attemptTimes[2]! - attemptTimes[1]!,
        attemptTimes[3]! - attemptTimes[2]!,
        attemptTimes[4]! - attemptTimes[3]!,
      ];
      const totalMs = attemptTimes[4]! - attemptTimes[0]!;

      // backoff_ms = [1_000, 2_000, 4_000, 8_000, ...] with 80..100% jitter.
      expect(gaps[0]!).toBeGreaterThanOrEqual(700);
      expect(gaps[0]!).toBeLessThanOrEqual(3_000);
      expect(gaps[1]!).toBeGreaterThanOrEqual(1_400);
      expect(gaps[1]!).toBeLessThanOrEqual(4_500);
      expect(gaps[2]!).toBeGreaterThanOrEqual(3_000);
      expect(gaps[2]!).toBeLessThanOrEqual(6_500);
      expect(gaps[3]!).toBeGreaterThanOrEqual(6_000);
      expect(gaps[3]!).toBeLessThanOrEqual(11_000);
      expect(totalMs).toBeGreaterThanOrEqual(11_000);
      expect(totalMs).toBeLessThanOrEqual(24_000);
    },
    45_000,
  );

  test(
    "retry status line shows countdown, in-flight stage with elapsed time, and keeps try counter visible when narrow",
    async () => {
      const fixture = createFixture();
      let attempts = 0;
      let attempt2Started = false;
      const held = heldFakeGatewayFinalText();
      const gateway = trackGateway(
        startDynamicFakeGateway(() => {
          attempts += 1;
          if (attempts === 1) {
            return new Response("service unavailable", {
              status: 503,
              headers: { "Retry-After": "2" },
            });
          }
          attempt2Started = true;
          return held.response;
        }),
      );

      try {
        const session = await launchSession(fixture, gateway, { width: 64, height: 24 });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("Inspect retry status line.");

        const waitingPane = await session.waitForPane(
          (pane) => /Gateway error · in \ds \(try 2\)/.test(pane),
          10_000,
        );
        expect(waitingPane).toMatch(/Gateway error · in \ds \(try 2\)/);

        expect(await waitForCondition(() => attempt2Started, 10_000)).toBe(true);
        const inFlightPane = await session.waitForPane(
          (pane) => /Waiting for reply \(\d+s\) · try 2/.test(pane),
          10_000,
        );
        expect(inFlightPane).toMatch(/Waiting for reply \(\d+s\) · try 2/);
        expect(inFlightPane).not.toContain("Gateway error · retrying (try 2)");

        await session.resizeWindow(30, 24);
        const pane30 = (await session.capturePaneGrid()).join("\n");
        expect(pane30).toMatch(/\btry\s+2\b/);
        expect(pane30).not.toContain("Gateway error · retrying (try 2)");

        await session.resizeWindow(28, 24);
        const pane28 = (await session.capturePaneGrid()).join("\n");
        expect(pane28).toMatch(/\btry\s+2\b/);
        expect(pane28).not.toContain("Gateway error · retrying (try 2)");

        held.release("RETRY_STATUS_DONE");
        await session.waitForReplyAndTurnEnd("RETRY_STATUS_DONE", TIMEOUT);
      } finally {
        held.dispose();
      }
    },
    TIMEOUT,
  );

  test(
    "subagent approve and deny tool calls show verb labels instead of generic fallback",
    async () => {
      const fixture = createFixture();
      const profileDir = join(fixture.fxHome, "agents", "worker");
      mkdirSync(profileDir, { recursive: true });
      writeFileSync(
        join(profileDir, "profile.json"),
        JSON.stringify({
          description: "Writes one fixture file",
          tools: ["read_file", "write_file"],
          permission_mode: "ask",
        }),
      );

      let approveStreamStarted = false;
      let toolCallsBeforeApprove = 0;
      let denySent = false;
      let mainSentApprove = false;
      let mainSentDeny = false;
      const tracePath = join(fixture.root, "trace.log");
      const countToolCalls = () =>
        existsSync(tracePath) ? readFileSync(tracePath, "utf8").split("[sse] event type=tool-call").length - 1 : 0;
      const heldApprove = createHeldSseStream();
      const gateway = trackGateway(
        startDynamicFakeGateway(
          (body) => {
            const isMain = body.includes("RSI_APPROVE_USER_PROMPT");
            if (!isMain) {
              if (body.includes("worker-denied.txt")) {
                if (body.includes('"worker_write_deny"')) {
                  return fakeGatewayFinalText("WORKER_DENY_DONE");
                }
                return fakeGatewayToolCall("worker_write_deny", "write_file", {
                  path: "worker-denied.txt",
                  content: "should not be written\n",
                });
              }
              if (body.includes('"worker_write_approve"')) {
                return fakeGatewayFinalText("WORKER_WRITE_DONE");
              }
              return fakeGatewayToolCall("worker_write_approve", "write_file", {
                path: "worker-approved.txt",
                content: "approved\n",
              });
            }
            if (!body.includes('"main_delegate_approve"')) {
              return fakeGatewayToolCall("main_delegate_approve", "subagent", {
                request: {
                  action: "message",
                  agent: "worker",
                  profile: "worker",
                  message: "Write worker-approved.txt.",
                },
              });
            }
            if (body.includes("worker-approved.txt") && body.includes("I wait for your approval to run") && !approveStreamStarted) {
              toolCallsBeforeApprove = countToolCalls();
              approveStreamStarted = true;
              heldApprove.sendRaw(
                gatewayStreamedCall({
                  id: "subagent_approve_1",
                  name: "subagent",
                  args: { request: { action: "approve", agent: "worker" } },
                }),
              );
              return heldApprove.response;
            }
            if (body.includes("WORKER_WRITE_DONE") && !body.includes("RSI_DENY_USER_PROMPT")) {
              return fakeGatewayFinalText("SUBAGENT_APPROVE_DONE");
            }
            if (body.includes('"subagent_approve_1"') && !body.includes("WORKER_WRITE_DONE")) {
              return fakeGatewayFinalText("MAIN_APPROVED_WORKER");
            }
            if (!mainSentApprove) {
              mainSentApprove = true;
              return fakeGatewayFinalText("MAIN_DELEGATED_APPROVE");
            }
            if (body.includes("RSI_DENY_USER_PROMPT") && !body.includes('"main_delegate_deny"')) {
              return fakeGatewayToolCall("main_delegate_deny", "subagent", {
                request: {
                  action: "message",
                  agent: "worker",
                  profile: "worker",
                  message: "Write worker-denied.txt.",
                },
              });
            }
            const afterDenyDelegate = body.includes('"main_delegate_deny"')
              ? body.slice(body.lastIndexOf('"main_delegate_deny"'))
              : "";
            if (afterDenyDelegate.includes("I wait for your approval to run") && !denySent) {
              denySent = true;
              return fakeGatewayToolCall("subagent_deny_1", "subagent", {
                request: { action: "deny", agent: "worker", message: "skip this write" },
              });
            }
            if (body.includes("WORKER_DENY_DONE")) {
              return fakeGatewayFinalText("SUBAGENT_DENY_DONE");
            }
            if (body.includes('"subagent_deny_1"')) {
              return fakeGatewayFinalText("MAIN_DENIED_WORKER");
            }
            if (!mainSentDeny) {
              mainSentDeny = true;
              return fakeGatewayFinalText("MAIN_DELEGATED_DENY");
            }
            return fakeGatewayFinalText("MAIN_TAIL");
          },
          { classifierDecision: "clear" },
        ),
      );

      try {
        const session = await launchSession(fixture, gateway, {
          width: 100,
          height: 28,
          env: { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "sse" },
        });
        await session.waitForComposer(TIMEOUT);
        await session.sendText("RSI_APPROVE_USER_PROMPT: delegate and approve worker.");

        expect(await waitForCondition(() => approveStreamStarted, 15_000)).toBe(true);
        // Pending non-message subagent calls stay hidden until execution starts.
        const heldPane = await session.waitForSteadyPane(
          (pane) => RUNNING_ROW.test(pane) && countToolCalls() > toolCallsBeforeApprove,
          10_000,
          250,
        );
        expect(heldPane).not.toContain("Preparing");
        expect(heldPane).not.toContain("Approving worker");
        expect(heldPane).not.toContain("Approved worker");

        heldApprove.sendRaw(
          sseData({
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "tool-calls" },
          }),
        );
        heldApprove.close();

        await session.waitForReplyAndTurnEnd("SUBAGENT_APPROVE_DONE", TIMEOUT);
        expect(existsSync(join(fixture.workspace, "worker-approved.txt"))).toBe(true);

        await session.sendText("RSI_DENY_USER_PROMPT: delegate and deny worker.");
        await session.waitForReplyAndTurnEnd("SUBAGENT_DENY_DONE", TIMEOUT);
        expect(existsSync(join(fixture.workspace, "worker-denied.txt"))).toBe(false);

        const finalScrollback = await session.captureFullScrollback();
        expect(finalScrollback).toContain("Approved worker");
        expect(finalScrollback).toContain("Denied worker");
        expect(finalScrollback).not.toContain("Managed subagent");
        expect(finalScrollback).not.toContain("Managing subagent");
      } finally {
        heldApprove.close();
      }
    },
    TIMEOUT,
  );

  test(
    "Ctrl+G update reload yields promptly during a Retry-After retry wait",
    async () => {
      const fixture = createFixture();
      const installDir = join(fixture.root, "install");
      mkdirSync(installDir, { recursive: true });
      const installedFx = join(installDir, "fx");
      copyFileSync(FX_BIN, installedFx);
      chmodSync(installedFx, 0o755);

      const argvLogPath = join(fixture.root, "upgrade-argv.log");
      const release = trackUpgrade(startUpgradeServer(fixture.root, argvLogPath));
      let attempts = 0;
      let attemptsBeforeRelaunch = 0;
      const gateway = trackGateway(
        startDynamicFakeGateway(() => {
          attempts += 1;
          if (!existsSync(argvLogPath)) {
            attemptsBeforeRelaunch += 1;
          }
          if (attempts === 1) {
            return new Response("service unavailable", {
              status: 503,
              headers: { "Retry-After": "10" },
            });
          }
          return fakeGatewayFinalText("UPGRADE_RETRY_DONE");
        }),
      );

      const session = await launchSession(fixture, gateway, {
        cmd: shellQuote(installedFx),
        env: {
          FX_AUTO_UPGRADE: "1",
          FX_TEST_UPGRADE_BASE_URL: release.baseUrl,
          FX_TEST_UPGRADE_IDLE_QUIET_MS: "3600000",
        },
      });
      await session.waitForStableComposer(TIMEOUT);
      await session.waitForText("Update ready: ctrl+g to reload", 45_000);

      await session.sendText("Start a prompt that hits a 10s retry wait.");
      await session.waitForText("Gateway error · in", 10_000);

      const ctrlGAt = Date.now();
      await session.sendHexBytes(["07"]);

      const relaunched = await waitForCondition(() => existsSync(argvLogPath), 10_000);
      const elapsedMs = Date.now() - ctrlGAt;
      const argvLines = existsSync(argvLogPath)
        ? readFileSync(argvLogPath, "utf8").trim().split("\n").map((line) => line.split("\t"))
        : [];
      const handed = argvLines.find(
        (args) => args[0] === installedFx && args[1] === "resume" && args[3] === "--upgrade-relaunch",
      );

      expect(relaunched).toBe(true);
      expect(handed).toBeDefined();
      // The old process yields during the retry wait without sending attempt 2;
      // the relaunched process may resume and issue attempt 2 immediately.
      expect(attemptsBeforeRelaunch).toBe(1);
      expect(elapsedMs).toBeLessThan(3_000);
    },
    60_000,
  );

  test(
    "single Esc during retry wait clears the retry line immediately before cancel end finishes",
    async () => {
      const fixture = createFixture();
      const heldPath = join(fixture.root, "cancel-end.held");
      const releasePath = join(fixture.root, "cancel-end.release");
      const tapePath = join(fixture.root, "cancel-retry.fxtape");
      const framesRoot = join(fixture.root, "cancel-retry-frames");
      const gateway = trackGateway(
        startDynamicFakeGateway(() => {
          return new Response("service unavailable", {
            status: 503,
            headers: { "Retry-After": "15" },
          });
        }),
      );

      try {
        const session = await launchSession(fixture, gateway, {
          remainOnExit: false,
          env: {
            FX_TEST_CANCEL_END_HELD: heldPath,
            FX_TEST_CANCEL_END_RELEASE: releasePath,
            FX_TEST_CANCEL_MARK_DEFERRED: "1",
            FX_RECORD: tapePath,
          },
        });
        await session.waitForComposer(TIMEOUT);

        for (let cycle = 1; cycle <= 4; cycle += 1) {
          rmSync(heldPath, { force: true });
          rmSync(releasePath, { force: true });
          await session.sendText(`Cancel cycle ${cycle} while waiting on Retry-After.`);
          await session.waitForText("Gateway error · in", 10_000);

          await session.sendKeys("Escape");

          await waitForPath(heldPath, 10_000);
          const heldPane = (await session.capturePaneGrid()).join("\n");
          expect(heldPane).toContain("Cancelling");
          expect(heldPane).not.toMatch(/· in \d+s/);
          expect(heldPane).not.toContain("retrying in");

          writeFileSync(releasePath, "release");
          await session.waitForPane(
            (pane) =>
              pane.includes("Cancelled") &&
              !pane.includes("Cancelling") &&
              !pane.includes("Gateway error · in") &&
              !pane.includes("retrying in") &&
              turnSettled(pane),
            10_000,
          );
        }
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd()).toBe(true);

        mkdirSync(framesRoot, { recursive: true });
        const grids = [...replayGrids(FX_BIN, tapePath, framesRoot).values()].map((rows) =>
          rows.join("\n"),
        );
        const cancellingFrames = grids.filter((grid) => grid.includes("Cancelling"));
        expect(cancellingFrames.length).toBeGreaterThan(0);
        const staleFrames = cancellingFrames.filter(
          (grid) => /· in \d+s/.test(grid) || grid.includes("retrying in"),
        );
        expect(staleFrames).toHaveLength(0);
      } finally {
        writeFileSync(releasePath, "release");
      }
    },
    TIMEOUT,
  );

  test(
    "/trace emits enriched network call fields, auto_review calls, net_step records, status renderer events, and last_shutdown pid",
    async () => {
      const fixture = createFixture({
        sandbox: "none",
        permission: {},
        status_line: { session: true },
      });
      const marker = join(fixture.workspace, "trace-auto-review-marker");
      let completionCalls = 0;

      const gateway = trackGateway(
        startDynamicFakeGateway(
          () => {
            completionCalls += 1;
            if (completionCalls === 1) {
              return new Response("upstream boom", {
                status: 500,
                headers: { "x-vercel-id": "test-edge-id-123" },
              });
            }
            if (completionCalls === 2) {
              return fakeShellRun("trace_shell_1", `touch ${shellQuote(marker)}`);
            }
            return fakeGatewayFinalText("TRACE_SCHEMA_DONE");
          },
          {
            classifierResponses: [fakeGatewayPermissionDecision("clear", "trace_review_1")],
            titleResponses: [fakeGatewayFinalText("TRACE_SCHEMA_TITLE")],
          },
        ),
      );

      // Run a prior clean exit in the same FX_HOME so last_shutdown is recorded.
      const prior = await launchSession(fixture, gateway, { remainOnExit: false });
      await prior.waitForComposer(TIMEOUT);
      await prior.sendText("/quit");
      expect(await prior.waitForSessionEnd()).toBe(true);
      await prior.kill();

      const session = await launchSession(fixture, gateway, {
        env: {
          FX_PERMISSION_MODE: "auto",
          PATH: failingClipboardPath(fixture),
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run a shell command after one transient failure.");
      await session.waitForReplyAndTurnEnd("TRACE_SCHEMA_DONE", TIMEOUT);
      await session.waitForText("TRACE_SCHEMA_TITLE", TIMEOUT);

      expect(existsSync(marker)).toBe(true);
      expect(gateway.classifierRequests).toHaveLength(1);
      expect(gateway.titleRequests).toHaveLength(1);

      const report: TraceReport = await runTrace(session, fixture.tmpDir, TIMEOUT);
      const network = report.one("network");
      const networkSession = network.session as Record<string, unknown>;
      const calls = report.all("network_call");
      const failedCalls = report.all("failed_network_call");
      const netSteps = report.all("net_step");
      const autoReviews = report.one("auto_reviews");
      const recentReviews = report.all("auto_review");
      const lastShutdown = report.one("last_shutdown");
      const statusRenderEvents = report
        .all("renderer_event")
        .filter((event) => event.kind === "status");
      const reviewCalls = calls.filter((call) => call.kind === "auto_review");
      const gatewayCalls = calls.filter((call) => call.kind === "gateway");

      // 3 turn gateway calls + 1 background title call + 1 auto_review call = 5.
      expect(autoReviews.reviews).toBe(1);
      expect(reviewCalls).toHaveLength(1);
      expect(gatewayCalls).toHaveLength(4);
      expect(calls).toHaveLength(5);
      expect(networkSession.calls).toBe(5);
      expect(failedCalls).toHaveLength(1);

      const failed = failedCalls[0]!;
      expect(typeof failed.host).toBe("string");
      expect((failed.host as string).length).toBeGreaterThan(0);
      expect(Number(failed.request_bytes)).toBeGreaterThan(0);
      expect(failed.x_vercel_id).toBe("test-edge-id-123");
      expect(["definitely_unsent", "possibly_sent"]).toContain(failed.delivery);
      expect(failed.awake_ms).toBeDefined();
      expect(failed.backoff_step).toBeDefined();
      expect(failed.offline_step).toBeDefined();

      expect(Number(network.net_steps)).toBeGreaterThan(0);
      expect(netSteps.length).toBeGreaterThan(0);
      expect(statusRenderEvents.length).toBeGreaterThan(0);

      for (const review of recentReviews) {
        if (Array.isArray(review.attempts) && review.attempts.length > 0) {
          for (const attempt of review.attempts as Array<Record<string, unknown>>) {
            expect(typeof attempt.started_at).toBe("string");
          }
        }
      }

      expect(lastShutdown.status).toBe("recorded");
      expect(Number.isInteger(lastShutdown.pid)).toBe(true);
      expect(Number(lastShutdown.pid)).toBeGreaterThan(0);
      if (lastShutdown.session_id !== undefined) {
        expect(typeof lastShutdown.session_id).toBe("string");
        expect((lastShutdown.session_id as string).length).toBeGreaterThan(0);
      }
    },
    45_000,
  );

  test(
    "/trace retains more than 32 network calls and more than 3 network_call problems",
    async () => {
      const fixture = createFixture();
      const probe = join(fixture.workspace, "probe.txt");
      writeFileSync(probe, "ok\n");

      let phase: "failures" | "reads" = "failures";
      let turnFailures = 0;
      let readSteps = 0;
      let totalResponses = 0;

      const gateway = trackGateway(
        startDynamicFakeGateway(() => {
          totalResponses += 1;
          if (phase === "failures") {
            if (turnFailures === 0) {
              turnFailures += 1;
              return new Response("transient failure", { status: 500 });
            }
            turnFailures = 0;
            return fakeGatewayFinalText(`FAIL_TURN_${totalResponses}_OK`);
          }
          if (readSteps < 27) {
            readSteps += 1;
            return fakeGatewayToolCall(`read_probe_${readSteps}`, "read_file", {
              path: "probe.txt",
            });
          }
          return fakeGatewayFinalText("CAPS_DONE");
        }),
      );

      const session = await launchSession(fixture, gateway, {
        env: {
          PATH: failingClipboardPath(fixture),
        },
      });
      await session.waitForComposer(TIMEOUT);

      // 4 single-failure turns (~1s each) produce 4 failures (8 gateway calls).
      for (let i = 1; i <= 4; i += 1) {
        await session.sendText(`Failure turn ${i}.`);
        await session.waitForReplyAndTurnEnd(`FAIL_TURN_${i * 2}_OK`, TIMEOUT);
      }

      // 27 sequential read_file calls + 1 final answer = 28 calls (36 total > 32).
      phase = "reads";
      await session.sendText("Run 27 probe reads.");
      await session.waitForReplyAndTurnEnd("CAPS_DONE", TIMEOUT);

      const report = await runTrace(session, fixture.tmpDir, TIMEOUT);
      const network = report.one("network");
      const networkSession = network.session as Record<string, unknown>;
      const retainedCalls = report.all("network_call");
      const failedCalls = report.all("failed_network_call");
      const networkProblems = report.problems("network_call");

      // 36 completion calls plus up to gateway.titleRequests.length background
      // title-generation calls (1 in practice, giving 37 total).
      expect(Number(networkSession.calls)).toBeGreaterThanOrEqual(36);
      expect(Number(networkSession.calls)).toBeLessThanOrEqual(
        36 + gateway.titleRequests.length,
      );
      expect(network.complete).toBe(true);
      expect(retainedCalls.length).toBeGreaterThanOrEqual(36);
      expect(retainedCalls).toHaveLength(Number(networkSession.calls));
      expect(failedCalls).toHaveLength(4);
      expect(networkProblems).toHaveLength(4);
    },
    45_000,
  );
});
