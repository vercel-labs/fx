import { afterEach, describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import {
  pidWrittenTo,
  processAlive as processExists,
  signalProcess,
} from "./process-alive";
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
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  runFx,
} from "../evals/eval-helpers";
import { bunSpawnFxSync } from "./fx-spawn";
import { SeededRng } from "./net-sandbox/prng";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import { findFooterBlocks, readTrace } from "./tui-render-assertions";
import {
  onlySessionId,
  parseCompleteJsonlLines,
  rootSessionIds,
  savedSession,
  savedSessionIds,
  savedText,
  sessionDir,
  storeRoot,
} from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  fakeShellRun,
  heldFakeGatewayFinalText,
  lastComposerLine,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const SKIP = !tmuxAvailable();
// The persistence fault comes from a library the loader preloads into fx.
const PRELOADS_LIBRARIES = loadsPreloadedLibraries(FX_BIN);
const TIMEOUT = 30_000;
const TRACE_SCOPES = "agent,worker,gateway,history,interrupt,prompt";
const PARTIAL_CHUNKS = [
  "INTERRUPTED_PARTIAL_ONE\n",
  "INTERRUPTED_PARTIAL_TWO\n",
  "INTERRUPTED_PARTIAL_THREE\n",
];
const VISIBLE_PARTIAL_CHUNKS = PARTIAL_CHUNKS.slice(0, 2);
const FOLLOW_UP_RESPONSE = "INTERRUPT_FOLLOW_UP_COMPLETE";
const FOLLOW_UP_MODEL = "google/gemini-3.1-flash-lite";

type GatewayHandle = ReturnType<typeof startFakeGateway>;
type HoldState = {
  started: boolean;
  cancelled: boolean;
  cancelCount: number;
  released: boolean;
  release?: () => void;
};

let session: TmuxSession | null = null;
let gateway: GatewayHandle | null = null;
let root: string | null = null;

afterEach(async () => {
  if (session) {
    await session.kill();
    session = null;
  }
  gateway?.stop();
  gateway = null;
  if (root) {
    rmSync(root, { recursive: true, force: true });
    root = null;
  }
});

describe.skipIf(SKIP)("tui: interrupt recovery", () => {
  for (const inject of [false, true]) test.skipIf(inject && !PRELOADS_LIBRARIES)(`quit reports final history persistence failure with fault=${inject}`, async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-shutdown-save-")));
    const home = join(root, "home"), workspace = join(root, "workspace");
    mkdirSync(home); mkdirSync(workspace);
    const library = join(root, process.platform === "darwin" ? "sync-fault.dylib" : "sync-fault.so");
    const source = join(import.meta.dirname, "fixtures", "session-sync-fault.c");
    const flags = process.platform === "darwin" ? ["-dynamiclib"] : ["-shared", "-fPIC"];
    const compiled = Bun.spawnSync(["cc", ...flags, "-O2", "-Wall", "-Wextra", source, "-o", library,
      ...(process.platform === "darwin" ? [] : ["-ldl"])]);
    expect(compiled.exitCode).toBe(0);
    const held = heldFakeGatewayFinalText();
    let requestHeld = false;
    gateway = startFakeGateway([
      fakeGatewayFinalText("SHUTDOWN_SAVED_FACT_281"),
      () => { requestHeld = true; return held.response; },
      fakeGatewayFinalText("SHUTDOWN_RESUMED_281"),
    ]);
    const env = { HOME: home, AI_GATEWAY_API_KEY: "fake-shutdown-save", VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
    try {
      const seeded = await runFx(["ask", "--json", "Save the first fact."], { cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(seeded.code).toBe(0); expect(seeded.stderr).toBe("");
      const id = JSON.parse(seeded.stdout).session_id;
      const eventPath = join(sessionDir(home, id), "log.jsonl");
      const saved = readFileSync(eventPath);
      const stderrPath = join(root, "stderr.log"), tracePath = join(root, "trace.log");
      const arm = join(root, "armed"), receipt = join(root, "injected.txt");
      session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace,
        isolated: true, remainOnExit: true, width: 110, height: 36, stderrPath,
        env: { ...env, [process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD"]: library,
          FX_TEST_SYNC_TARGET: eventPath, FX_TEST_SYNC_ARM: arm, FX_TEST_SYNC_RECORD: receipt,
          FX_TEST_SYNC_MATCH: "SHUTDOWN_PENDING_REQUEST_392", FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "session,worker,input", FX_RECORD: join(root, "shutdown.fxtape") } });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("SHUTDOWN_PENDING_REQUEST_392");
      await waitForCondition(() => requestHeld, "held shutdown request");
      if (inject) writeFileSync(arm, "armed");
      await session.sendText("/quit");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      const output = await session.captureFullScrollback();
      const stderr = readFileSync(stderrPath, "utf8");
      expect(existsSync(receipt)).toBe(inject);
      if (inject) {
        expect(readFileSync(receipt, "utf8")).toContain(`target=${eventPath}`);
        expect(readFileSync(tracePath, "utf8")).toContain("shutdown finished prompt persistence failed");
        expect(session.paneStatus().status).toBe(1);
        expect(output + stderr).toMatch(/save.*fail|fail.*sav|could not.*sav|couldn.t.*sav|unable to.*sav/i);
      } else { expect(session.paneStatus().status).toBe(0); expect(stderr).toBe(""); }
      expect(readFileSync(eventPath).subarray(0, saved.length).equals(saved)).toBe(true);
      const resumed = await runFx(["ask", "--json", "--resume", id, "Continue without repeating work."], {
        cwd: workspace, env, timeoutMs: TIMEOUT });
      expect(resumed.code).toBe(0); expect(resumed.stderr).toBe("");
      expect(JSON.parse(resumed.stdout).session_id).toBe(id);
      expect(gateway.requests.at(-1)!.body).toContain("SHUTDOWN_SAVED_FACT_281");
    } finally { held.dispose(); }
  }, TIMEOUT * 3);

  test.each(["unbound", "bound raw", "bound CSI u"])(
    "Ctrl-C clears the composer before cancelling, and a profile cannot bind it (%s)",
    async (mode) => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-composer-interrupt-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "render.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const shortcuts = mode === "unbound" ? {} : { "ctrl+c": "/version" };
      writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ shortcuts }));

      const held: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      gateway = startFakeGateway([
        () => heldUntilReleasedResponse(held),
        fakeGatewayFinalText("COMPOSER_INTERRUPT_RECOVERED"),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        isolated: true,
        env: {
          HOME: home,
          FX_HOME: join(home, ".fx"),
          AI_GATEWAY_API_KEY: "fake-composer-interrupt-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},input`,
          FX_TRACE_LOG: tracePath,
          FX_RECORD: tapePath,
        },
      });
      await session.waitForComposer(TIMEOUT);
      const shell = session;
      const pressCtrlC = () => mode === "bound CSI u"
        ? shell.sendHexBytes(["1b", "5b", "39", "39", "3b", "35", "75"])
        : shell.sendKeys("C-c");
      await session.sendText("Hold this response.");
      await waitForCondition(() => held.started, "response start");
      await session.sendLiteral("DISCARD_THIS_DRAFT");
      await session.waitForText("DISCARD_THIS_DRAFT", TIMEOUT);

      await pressCtrlC();
      const cleared = (await session.capturePaneGrid()).join("\n");
      expect(cleared).not.toContain("DISCARD_THIS_DRAFT");
      expect(cleared).not.toContain("What can fx do differently?");
      expect(held.cancelCount).toBe(0);
      expect(readTrace(tracePath)).toContain("draft cleared reason=ctrl_c");
      expect(readTrace(tracePath)).not.toContain("event=cancel_requested");
      expect(session.isPaneAlive()).toBe(true);

      await pressCtrlC();
      await waitForCondition(() => held.cancelled, "second Control-C cancellation");
      await session.waitForText("What can fx do differently?", TIMEOUT);
      expect(held.cancelCount).toBe(1);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendText("Continue after cancellation.");
      await session.waitForReplyAndTurnEnd("COMPOSER_INTERRUPT_RECOVERED", TIMEOUT);
      const scrollback = await session.captureFullScrollback();
      expect(countOccurrences(scrollback, "What can fx do differently?")).toBe(1);
      expect(scrollback).not.toContain("DISCARD_THIS_DRAFT");
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).not.toContain("DISCARD_THIS_DRAFT");
      expect(gateway.requests[1]!.body).toContain("<turn_aborted>");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      const replay = bunSpawnFxSync(["replay", tapePath]);
      expect(replay.exitCode).toBe(0);
      expect(replay.stdout.toString()).toContain("COMPOSER_INTERRUPT_RECOVERED");
      if (mode !== "unbound") {
        // Idle again: fx's own Ctrl+C arms its exit warning, and the profile's
        // reserved binding never runs /version.
        await pressCtrlC();
        await session.waitForText("press ctrl+c again to exit", TIMEOUT);
        expect((await session.capturePaneGrid()).join("\n")).not.toContain("» version:");
        expect(session.isPaneAlive()).toBe(true);
      }
    },
    TIMEOUT * 2,
  );

  test(
    "immediate prompt after cancellation keeps thinking visible and remains cancellable",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cancel-next-prompt-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const tapePath = join(root, "render.fxtape");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(join(workspace, "probe.txt"), "CANCEL_FOLLOW_UP_READ\n");

      const held: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      const followUp: HoldState = { started: false, cancelled: false, cancelCount: 0, released: false };
      gateway = startFakeGateway([
        () => heldUntilReleasedResponse(held, ""),
        fakeGatewayToolCall("read-probe", "read_file", { path: "probe.txt" }),
        () => heldUntilReleasedResponse(followUp, ""),
        fakeGatewayFinalText("CANCEL_NEXT_PROMPT_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        stderrPath,
        width: 103,
        height: 29,
        isolated: true,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-cancel-next-prompt-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},input`,
          FX_TRACE_LOG: tracePath,
          FX_RECORD: tapePath,
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Hold this response.");
      await waitForCondition(() => held.started, "first request start");
      await session.waitForText("Working", TIMEOUT);

      session.sendKeysImmediate(["C-c", "o", "k", "Enter"]);
      await waitForCondition(() => followUp.started, "follow-up request after tool completion");
      // The step after the read keeps the row on Running until its model
      // shows what it does, and the row stays live and cancellable.
      const activePane = await session.waitForAllText(["Read probe.txt", "Running ("], TIMEOUT);
      expect(activePane).toContain("Read probe.txt");
      expect(activePane).toContain("Running (");
      expect(gateway.requests[1]!.body).toContain("<turn_aborted>");
      expect(gateway.requests[1]!.body).not.toContain("<user_steering>");
      expect(countOccurrences(readTrace(tracePath), "event=worker_begin")).toBe(2);

      await session.sendKeys("C-o");
      await session.waitForText("esc close · pgup/pgdn scroll", TIMEOUT);
      await session.sendKeys("C-o");
      await session.waitForText("Running (", TIMEOUT);
      await session.sendKeys("C-c");
      await waitForCondition(() => followUp.cancelled, "follow-up cancellation");
      await waitForCondition(
        () => countOccurrences(readTrace(tracePath), "event=interrupt_persisted") === 2,
        "both cancellations persisted",
      );
      await session.sendText("Finish the check.");
      await session.waitForText("CANCEL_NEXT_PROMPT_COMPLETE", TIMEOUT);
      await waitForCondition(
        () => countOccurrences(readTrace(tracePath), "finish processing queued=") === 3,
        "final prompt completion",
      );
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).toContain("Read probe.txt");
      expect(countOccurrences(scrollback, "What can fx do differently?")).toBe(2);
      expect((await session.capturePaneGrid()).join("\n")).not.toContain("Working");
      expect(gateway.requests).toHaveLength(4);
      expect(held.cancelCount).toBe(1);
      expect(followUp.cancelCount).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
      const replay = bunSpawnFxSync(["replay", tapePath]);
      expect(replay.exitCode).toBe(0);
      expect(replay.stdout.toString()).toContain("CANCEL_NEXT_PROMPT_COMPLETE");
      expect(replay.stdout.toString()).not.toContain("Working");
    },
    TIMEOUT * 2,
  );

  test(
    "submitted text interrupts a tool-free response and continues immediately",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-text-steering-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      const steeringText = "What are you doing right now?";
      gateway = startFakeGateway([
        () => heldUntilReleasedResponse(held),
        fakeGatewayFinalText("STEERING_STATUS_PROMPT_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-text-queues-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Hold this response until the test releases it.");
      await waitForCondition(() => held.started, "held response start");
      await session.sendText(steeringText);
      await waitForCondition(() => held.cancelled, "tool-free steering cancellation");
      await session.waitForText("STEERING_STATUS_PROMPT_COMPLETE", TIMEOUT);
      await waitForCondition(
        () => countOccurrences(readTrace(tracePath), "finish processing queued=0") >= 1,
        "steering continuation to finish",
      );

      expect(held.released).toBe(false);
      expect(held.cancelCount).toBe(1);
      expect(gateway.requests).toHaveLength(2);
      const steeringRequest = JSON.parse(gateway.requests[1]!.body) as {
        prompt: unknown;
        tools: unknown[];
      };
      const steeringPrompt = JSON.stringify(steeringRequest.prompt);
      expect(steeringPrompt).toContain(steeringText);
      expect(steeringRequest.tools.length).toBeGreaterThan(0);
      expect(gateway.requests[1]!.body).not.toContain(
        "Treat it as interrupting any previous tool plan.",
      );
      expect(gateway.requests[1]!.body).not.toContain(
        "Continue from the latest meaningful state",
      );
      expect(gateway.requests[1]!.body).toContain("<user_steering>");
      expect(gateway.requests[1]!.body).toContain(
        "Apply this live user update to the current task.",
      );
      expect(gateway.requests[1]!.body).toContain("ACTIVE_RESPONSE_HELD");
      expect(gateway.requests[1]!.body).not.toContain("<turn_aborted>");
      expect(gateway.requests[1]!.body).not.toContain(
        "The previous response ended before completion.",
      );
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);

      let eventsPath: string | undefined;
      await waitForCondition(() => {
        if (!existsSync(storeRoot(home))) return false;
        eventsPath = savedSessionIds(home)
          .map((id) => join(sessionDir(home, id), "log.jsonl"))
          .find((path) => existsSync(path) && readFileSync(path, "utf8").includes(steeringText));
        return eventsPath !== undefined;
      }, "steering history persistence");
      const events = readFileSync(eventsPath!, "utf8");
      expect(events).not.toContain('"kind":"turn_interrupted"');
      expect(events).toContain(steeringText);
      const scrollback = await session.captureFullScrollback();
      expect(countOccurrences(scrollback, steeringText)).toBe(1);
      expect(countOccurrences(scrollback, "ACTIVE_RESPONSE_HELD")).toBe(1);
      expect(scrollback).not.toContain("cancelled");
    },
    TIMEOUT * 2,
  );

  test(
    "up arrow retracts a tool-queued steer into the composer for editing",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-steer-retract-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const startPath = join(workspace, "started");
      const releasePath = join(workspace, "release");
      const finishedPath = join(workspace, "finished");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      writeFileSync(
        join(workspace, "check.sh"),
        "printf started > started\nwhile [ ! -f release ]; do sleep 0.05; done\nprintf done > finished\n",
      );

      const steerText = "change the header tone";
      const editSuffix = " and keep it short";
      gateway = startFakeGateway([
        fakeShellRun("steer_retract_command", "sh check.sh"),
        fakeGatewayFinalText("STEER_RETRACT_COMPLETE"),
      ]);
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-steer-retract-key",
          VERCEL_OIDC_TOKEN: undefined,
          // Holds the steer behind the running command so it can be taken back.
          FX_TEST_STEER_YIELD_GRACE_MS: "600000",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_PERMISSION_MODE: "yolo",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the prepared check.");
      await waitForCondition(() => existsSync(startPath), "held tool start");

      await session.sendText(steerText);
      // The queued steer is only visible as the waiting banner above the composer.
      await session.waitForText(steerText, TIMEOUT);

      await session.sendKeys("Up");
      await waitForTrace(tracePath, "event=prompt_steering_retracted", TIMEOUT);

      await session.sendLiteral(editSuffix);
      await session.sendKeys("Enter");
      await waitForCondition(
        () => countOccurrences(readTrace(tracePath), "event=prompt_enqueue") >= 3,
        "edited steer requeued",
      );

      writeFileSync(releasePath, "go");
      await session.waitForText("STEER_RETRACT_COMPLETE", TIMEOUT);
      await waitForCondition(() => existsSync(finishedPath), "held tool completion");

      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("<user_steering>");
      expect(gateway.requests[1]!.body).toContain(`${steerText}${editSuffix}`);
      const trace = readTrace(tracePath);
      expect(countOccurrences(trace, "event=prompt_steering_retracted")).toBe(1);
      expect(countOccurrences(trace, "event=prompt_steering_consumed")).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "partial output survives cancellation and the next prompt completes",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-interrupt-recovery-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const settingsPath = join(home, ".fx", "settings.json");
      writeFileSync(
        settingsPath,
        JSON.stringify({ model: FAKE_GATEWAY_MODEL }) + "\n",
      );

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      gateway = startFakeGateway([
        () => heldPartialResponse(held),
        () => providerPortableResponse(FOLLOW_UP_RESPONSE),
      ], {
        models: [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: FOLLOW_UP_MODEL, type: "language", tags: ["tool-use"] },
        ],
      });
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-interrupt-recovery-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Stream a response that I will interrupt.");
      await waitForCondition(() => held.started, "held response start");
      await session.waitForText(VISIBLE_PARTIAL_CHUNKS.at(-1)!.trim(), TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      expect(held.cancelled).toBe(false);
      await session.sendKeys("Escape");
      await waitForCondition(() => held.cancelled, "gateway stream cancellation");
      await waitForTrace(tracePath, "event=interrupt_persisted", TIMEOUT);
      const cancelledGrid = (await session.waitForAllText(["What can fx do differently?", "▪ Cancelled"], TIMEOUT))
        .replace(/\n$/, "")
        .split("\n");
      const footer = findFooterBlocks(cancelledGrid).at(-1);
      const cancelledRow = cancelledGrid.findIndex((row) => row.includes("▪ Cancelled"));
      expect(footer).toBeDefined();
      expect(cancelledRow).toBeGreaterThanOrEqual(0);
      expect(cancelledRow).toBeLessThan(footer!.topDivider);
      const gapRows = cancelledGrid.slice(cancelledRow + 1, footer!.topDivider);
      expect(gapRows.length).toBeGreaterThanOrEqual(1);
      expect(gapRows.map((row) => row.trim())).toEqual(
        Array.from({ length: gapRows.length }, () => ""),
      );
      await session.sendText(`/model ${FOLLOW_UP_MODEL}`);
      await waitForCondition(
        () => JSON.parse(readFileSync(settingsPath, "utf8")).models?.gateway === FOLLOW_UP_MODEL,
        "follow-up model persistence",
      );
      await session.sendText("Confirm that the next prompt still works.");
      const interruptedScrollback = await session.captureFullScrollback();
      for (const chunk of VISIBLE_PARTIAL_CHUNKS) {
        expect(interruptedScrollback).toContain(chunk.trim());
      }
      expect(
        countOccurrences(interruptedScrollback, "What can fx do differently?"),
      ).toBe(1);
      expect(interruptedScrollback).not.toContain("⊘ Cancelled");
      expect(interruptedScrollback).not.toContain("Cancelling");

      await session.waitForText(FOLLOW_UP_RESPONSE, TIMEOUT);
      await waitForCondition(
        () => countOccurrences(readTrace(tracePath), "finish processing queued=0") >= 2,
        "both worker turns to finish",
      );

      const finalScrollback = await session.captureFullScrollback();
      for (const chunk of VISIBLE_PARTIAL_CHUNKS) {
        expect(finalScrollback).toContain(chunk.trim());
      }
      expect(finalScrollback).toContain(FOLLOW_UP_RESPONSE);
      expect(
        countOccurrences(finalScrollback, "What can fx do differently?"),
      ).toBe(1);
      expect(finalScrollback).not.toContain("⊘ Cancelled");
      expect(finalScrollback).not.toContain("Cancelling");
      expect(gateway.requests).toHaveLength(2);
      expect(held.cancelCount).toBe(1);
      expect(countOccurrences(readTrace(tracePath), "event=interrupt_persisted")).toBe(1);
      const followUpRequest = JSON.parse(gateway.requests[1]!.body) as {
        prompt: Array<{ role: string }>;
        tools: unknown[];
      };
      const followUpPrompt = JSON.stringify(followUpRequest.prompt);
      expect(gateway.requests[0]!.headers.get("ai-language-model-id")).toBe(
        FAKE_GATEWAY_MODEL,
      );
      expect(gateway.requests[1]!.headers.get("ai-language-model-id")).toBe(
        FOLLOW_UP_MODEL,
      );
      expect(
        followUpRequest.prompt
          .filter((entry) => entry.role !== "system")
          .map((entry) => entry.role),
      ).toEqual([
        "user",
        "assistant",
        "user",
        "user",
      ]);
      expect(followUpPrompt).toContain("<turn_aborted>");
      expect(countOccurrences(followUpPrompt, "<turn_aborted>")).toBe(1);
      expect(followUpPrompt).toContain("Confirm that the next prompt still works.");
      expect(followUpRequest.tools.length).toBeGreaterThan(0);
      expect(gateway.requests[1]!.body).not.toContain(
        "Treat it as interrupting any previous tool plan.",
      );
      expect(gateway.requests[1]!.body).not.toContain(
        "Continue from the latest meaningful state",
      );
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(finalScrollback).not.toContain("HTTP 400");

      const sessionIds = savedSessionIds(home).filter((id) =>
        readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8").includes("Stream a response that I will interrupt.")
      );
      expect(sessionIds).toHaveLength(1);
      const events = readFileSync(join(sessionDir(home, sessionIds[0]!), "log.jsonl"), "utf8");
      const interruptedEvents = parseCompleteJsonlLines<any>(events)
        .filter((line) => line.kind === "turn_interrupted");
      expect(interruptedEvents).toHaveLength(1);
      for (const chunk of PARTIAL_CHUNKS) {
        expect(events).toContain(chunk.trim());
      }
      expect(events).toContain(FOLLOW_UP_RESPONSE);
    },
    TIMEOUT * 2,
  );

  test(
    "workspace mutation waits for cancelled worker unwind",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-workspace-cancel-unwind-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const observed = join(root, "observed");
      const shared = join(root, "shared");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      mkdirSync(observed, { recursive: true });
      mkdirSync(shared, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const observedRoot = realpathSync(observed);
      const sharedRoot = realpathSync(shared);
      writeFileSync(
        join(home, ".fx", "settings.json"),
        JSON.stringify({
          sandbox: "none",
          permission_mode: "auto",
          permission: {},
          workspaces: {
            [workspaceRoot]: { additional_directories: [observedRoot] },
          },
        }),
      );
      const readyPath = join(workspaceRoot, ".workspace-cancel-ready");
      const scriptPath = join(workspaceRoot, "hold-workspace-cancel.sh");
      writeFileSync(
        scriptPath,
        `#!/bin/sh
trap 'sleep 3; exit 130' TERM
: > .workspace-cancel-ready
while :; do sleep 1; done
`,
      );
      chmodSync(scriptPath, 0o755);

      gateway = startFakeGateway([
        fakeShellRun("workspace-cancel-hold", "./hold-workspace-cancel.sh", {
          timeout_ms: 600_000,
        }),
      ]);
      session = await TmuxSession.create({
        cwd: workspaceRoot,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-workspace-cancel-unwind-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},core`,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the prepared workspace cancellation command.");
      await waitForCondition(
        () => existsSync(readyPath),
        "workspace cancellation command readiness",
      );

      rmSync(observedRoot, { recursive: true, force: true });
      const generationStartsBeforeList = countOccurrences(
        readTrace(tracePath),
        "file index generation started",
      );
      await session.sendText("/workspace list");
      await session.waitForText("available=true active=true", TIMEOUT);
      expect(countOccurrences(readTrace(tracePath), "file index generation started")).toBe(
        generationStartsBeforeList,
      );

      const command = `/workspace add ${sharedRoot}`;
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      const cancelStartedAt = Date.now();
      await session.sendKeys("Escape");
      const immediateCancellation = await session.waitForAllText(
        ["What can fx do differently?", "▪ Cancelled"],
        TIMEOUT,
      );
      expect(Date.now() - cancelStartedAt).toBeLessThan(500);
      expect(immediateCancellation).toContain("▪ Cancelled");
      expect(immediateCancellation).not.toContain("⊘ Cancelled");
      expect(immediateCancellation).not.toContain("Cancelling");
      await waitForTrace(
        tracePath,
        "event=cancel_requested source=input_active_stream",
        TIMEOUT,
      );
      expect(readTrace(tracePath)).not.toContain("finish processing queued=0");
      await session.sendText(command);

      await session.waitForText(
        "Workspace changes are unavailable until the active and queued work finishes.",
        TIMEOUT,
      );
      const beforeRetry = JSON.parse(
        readFileSync(join(home, ".fx", "settings.json"), "utf8"),
      );
      expect(beforeRetry.workspaces[workspaceRoot].additional_directories).toEqual([
        observedRoot,
      ]);

      await waitForTrace(tracePath, "finish processing queued=0", TIMEOUT);
      // The command's row names it once its cancellation lands; the notice
      // under the row names no command.
      await session.waitForText("● Cancelled ./hold-workspace-cancel.sh", TIMEOUT);
      await session.sendText("/workspace list");
      await session.waitForText("available=false active=false", TIMEOUT);
      expect(countOccurrences(readTrace(tracePath), "file index generation started")).toBe(
        generationStartsBeforeList + 1,
      );
      await session.sendText(command);
      await session.waitForText("runtime_changed=true", TIMEOUT);

      const stored = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8"));
      expect(stored.workspaces[workspaceRoot].additional_directories).toEqual([
        observedRoot,
        sharedRoot,
      ]);
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isAlive()).toBe(true);
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "double Ctrl-C during a running command exits cleanly and kills the command",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-exit-running-command-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      const workspaceRoot = realpathSync(workspace);
      const pidPath = join(workspaceRoot, "held-command.pid");
      const scriptPath = join(workspaceRoot, "hold-exit.sh");
      // Ignoring TERM keeps a cooperative stop inside its grace window, so
      // exit has to force-kill the command rather than wait it out.
      writeFileSync(
        scriptPath,
        `#!/bin/sh
trap '' TERM
echo $$ > held-command.pid
while :; do sleep 1; done
`,
      );
      chmodSync(scriptPath, 0o755);

      gateway = startFakeGateway([
        fakeShellRun("exit-hold", "./hold-exit.sh", { timeout_ms: 600_000 }),
      ]);
      session = await TmuxSession.create({
        cwd: workspaceRoot,
        stderrPath,
        isolated: true,
        remainOnExit: true,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-exit-running-command-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},core,shutdown`,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the held exit command.");
      await waitForCondition(
        () => existsSync(pidPath) && readFileSync(pidPath, "utf8").trim().length > 0,
        "held command start",
      );
      const commandPid = Number.parseInt(readFileSync(pidPath, "utf8").trim(), 10);

      // One burst, so exit lands while the first press is still cancelling
      // the command and both paths join the same command thread.
      session.sendKeysImmediate(["C-c", "C-c"]);
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);

      expect(session.paneStatus().status).toBe(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(readTrace(tracePath)).toContain("stage name=save_and_stop");
      await waitForCondition(() => !processExists(commandPid), "held command termination");
    },
    TIMEOUT * 2,
  );

  test(
    "a cancelled search row never changes when the search ends after Escape",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-late-tool-success-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const corpus = join(workspace, "corpus");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const releasePath = join(root, "grep-release");
      const pattern = "LATE_SUCCESS_NEEDLE";
      const callId = "late_success_grep";
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(corpus, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      for (let index = 0; index < 3; index += 1) {
        writeFileSync(join(corpus, `candidate-${index}.txt`), "ordinary corpus text\n");
      }

      gateway = startFakeGateway([
        fakeGatewayToolCall(callId, "grep_files", {
          path: "corpus",
          pattern,
          head_limit: 5,
        }),
      ]);
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-late-tool-success-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},tool,ui_activity`,
          FX_TRACE_LOG: tracePath,
          // The search holds its result until this file exists, so it is
          // still running when the turn is cancelled.
          FX_TEST_GREP_RELEASE: releasePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Search the prepared corpus.");
      await session.waitForText(`Searching ${pattern}`, TIMEOUT);
      expect(readTrace(tracePath)).not.toContain(
        `event=after_tool_execution call_id=${callId}`,
      );

      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await Bun.sleep(150);
      const cancelStartedAt = Date.now();
      await session.sendKeys("Escape");
      const cancelledPane = await session.waitForAllText(["What can fx do differently?", `Cancelled ${pattern}`], TIMEOUT);
      expect(Date.now() - cancelStartedAt).toBeLessThan(500);
      expect(readTrace(tracePath)).not.toContain(
        `event=after_tool_execution call_id=${callId}`,
      );
      const shownRows = rowsNaming(cancelledPane, pattern);
      expect(shownRows.join("\n")).toContain(`Cancelled ${pattern}`);
      writeFileSync(releasePath, "");
      await waitForTrace(tracePath, `event=after_tool_execution`, TIMEOUT);
      await waitForTrace(tracePath, "finish processing queued=0", TIMEOUT);
      await expectRowsUnchanged(session, pattern, shownRows);

      const trace = readTrace(tracePath);
      const traceLines = trace.split("\n");
      const completedToolIndex = traceLines.findIndex((line) =>
        line.includes("event=after_tool_execution") &&
        line.includes(`call_id=${callId}`) &&
        line.includes("name=grep_files") &&
        line.includes("result_kind=model_output")
      );
      expect(completedToolIndex).toBeGreaterThanOrEqual(0);
      const cancelIndex = traceLines.findIndex((line) => line.includes("event=cancel_requested"));
      expect(cancelIndex).toBeGreaterThanOrEqual(0);
      expect(cancelIndex).toBeLessThan(completedToolIndex);
      expect(trace).toContain("late terminal kept cancelled row");
      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain(`Searched ${pattern}`);
      expect(countOccurrences(scrollback, "What can fx do differently?")).toBe(1);
      expect(scrollback).not.toContain("Cancelling");
      expect(gateway.requests).toHaveLength(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "a cancelled streamed search row stays cancelled when its start reaches the screen later",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-late-tool-start-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      const grepReleasePath = join(root, "grep-release");
      const startReleasePath = join(root, "authoritative-start-release");
      const pattern = "LATE_START_NEEDLE";
      const callId = "late_start_grep";
      const input = { pattern, head_limit: 5 };
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      // The call's provisional row renders while its authoritative start stays
      // held in the worker queue until after the cancel.
      gateway = startFakeGateway([
        fakeGatewaySse([
          { type: "text-delta", id: "lead", delta: "Searching the workspace.\n\n" },
          { type: "tool-input-start", id: callId, toolName: "grep_files" },
          { type: "tool-input-delta", id: callId, delta: JSON.stringify(input) },
          { type: "tool-input-end", id: callId },
          { type: "tool-call", toolCallId: callId, toolName: "grep_files", input },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
        ]),
      ]);
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-late-tool-start-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},tool,ui_activity,worker`,
          FX_TRACE_LOG: tracePath,
          // The search holds its result and the UI holds authoritative_started
          // until their release files exist.
          FX_TEST_GREP_RELEASE: grepReleasePath,
          FX_TEST_AUTHORITATIVE_START_RELEASE: startReleasePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Search for the needle.");
      await waitForTrace(tracePath, "lifecycle_reduced kind=provisional turn_id=1", TIMEOUT);
      await waitForTrace(tracePath, `event=execution_start turn_id=1 step_id=1 call_id=${callId}`, TIMEOUT);
      await waitForTrace(tracePath, "retained detached worker events reason=test_authoritative_start_held", TIMEOUT);
      expect(readTrace(tracePath)).not.toContain("lifecycle_reduced kind=authoritative_started");

      await session.sendKeys("C-c");
      const scrollback = () => session!.captureFullScrollback();
      const cancelDeadline = Date.now() + TIMEOUT;
      const cancelledRows = ["What can fx do differently?", `● Cancelled ${pattern}`];
      let cancelled = await scrollback();
      while (!cancelledRows.every((text) => cancelled.includes(text))) {
        if (Date.now() > cancelDeadline) throw new Error("Timed out waiting for the cancelled row.");
        await Bun.sleep(50);
        cancelled = await scrollback();
      }
      const shownRows = rowsNaming(cancelled, pattern);
      expect(shownRows.join("\n")).toContain(`Cancelled ${pattern}`);
      expect(readTrace(tracePath)).not.toContain("lifecycle_reduced kind=authoritative_started");

      // Release the running search first, then release the held authoritative start
      // so it reaches the transcript after the cancel.
      writeFileSync(grepReleasePath, "");
      await waitForTrace(tracePath, `event=after_tool_execution`, TIMEOUT);
      expect(readTrace(tracePath)).not.toContain("lifecycle_reduced kind=authoritative_started");
      writeFileSync(startReleasePath, "");
      await waitForTrace(tracePath, "lifecycle_reduced kind=authoritative_started turn_id=1", TIMEOUT);
      await waitForTrace(tracePath, "finish processing queued=0", TIMEOUT);
      await expectRowsUnchanged(session, pattern, shownRows, scrollback);
      expect(await scrollback()).not.toContain("● grep_files");
      const finalTrace = readTrace(tracePath);
      expect(finalTrace).toContain("late lifecycle event ignored turn_id=1 kind=authoritative_started");
      const heldTraceLines = finalTrace
        .split("\n")
        .filter((line) => line.includes("retained detached worker events reason=test_authoritative_start_held"));
      expect(heldTraceLines.length).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "a cancelled shell command row names its command at once and never changes",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cancel-row-shell-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");
      const workspaceRoot = realpathSync(workspace);
      const pidPath = join(workspaceRoot, "hold.pid");
      // Ignoring TERM makes the stop wait out its grace period before the
      // kill, the longest a cancelled command takes to end.
      writeFileSync(
        join(workspaceRoot, "hold.sh"),
        `#!/bin/sh
trap '' TERM
echo $$ > hold.pid
while :; do sleep 1; done
`,
      );
      chmodSync(join(workspaceRoot, "hold.sh"), 0o755);

      gateway = startFakeGateway([
        fakeShellRun("cancel-row-hold", "./hold.sh", { timeout_ms: 600_000 }),
      ]);
      session = await TmuxSession.create({
        cwd: workspaceRoot,
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-cancel-row-shell-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: `${TRACE_SCOPES},tool,ui_activity`,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Run the held command.");
      await waitForCondition(
        () => existsSync(pidPath) && readFileSync(pidPath, "utf8").trim().length > 0,
        "held command start",
      );

      await session.sendKeys("C-c");
      const cancelledPane = await session.waitForAllText(["What can fx do differently?", "Cancelled ./hold.sh"], TIMEOUT);
      const shownRows = rowsNaming(cancelledPane, "hold.sh");
      expect(shownRows.join("\n")).toContain("Cancelled ./hold.sh");
      // The command's own end, after its stop's grace period, reaches the
      // transcript, which keeps the row it showed.
      await waitForTrace(tracePath, "late terminal kept cancelled row", TIMEOUT);
      await waitForTrace(tracePath, "finish processing queued=0", TIMEOUT);
      await expectRowsUnchanged(session, "hold.sh", shownRows);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "follow-up sent while a cancellation finalizes is never rejected",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cancel-send-window-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const tracePath = join(root, "trace.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace, { recursive: true });
      writeFileSync(join(home, ".fx", "settings.json"), "{}");

      const held: HoldState = {
        started: false,
        cancelled: false,
        cancelCount: 0,
        released: false,
      };
      gateway = startFakeGateway([
        () => heldPartialResponse(held),
        fakeGatewayFinalText("SEND_AFTER_CANCEL_ACCEPTED"),
      ]);
      session = await TmuxSession.create({
        cwd: realpathSync(workspace),
        stderrPath,
        width: 120,
        height: 40,
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-cancel-send-window-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          FX_TRACE_LOG: tracePath,
        },
      });
      await session.waitForComposer(TIMEOUT);

      await session.sendText("Start the first response.");
      await waitForCondition(() => held.started, "first response start");
      await session.sendKeys("C-c");
      await waitForCondition(() => held.cancelled, "first response cancellation");
      // Race the finalization window on purpose: the follow-up must be
      // accepted even if the interrupted turn has not finished closing.
      await session.sendText("Send this right after the cancel.");
      await session.waitForReplyAndTurnEnd("SEND_AFTER_CANCEL_ACCEPTED", TIMEOUT);

      const scrollback = await session.captureFullScrollback();
      expect(scrollback).not.toContain("InvalidRecoveryCheckpoint");
      expect(scrollback).not.toContain("Request failed");
      expect(gateway.requests).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(session.isPaneAlive()).toBe(true);
    },
    TIMEOUT * 2,
  );

  // fx itself fails before the request leaves. The turn must not end as a
  // normal one whose prompt, after the relaunch, shows only "Failed" and is
  // never sent. Here a gateway address fx cannot use is the cause, and the
  // relaunch clears it.
  test(
    "a prompt fx could not send stays with its reason, survives a quit, and goes out once after the relaunch",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-unsent-prompt-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      const stderrPath = join(root, "stderr.log");
      gateway = startFakeGateway([fakeGatewayFinalText("UNSENT_PROMPT_REPLY_517")]);
      const env = {
        HOME: home, AI_GATEWAY_API_KEY: "fake-unsent-prompt", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      };
      session = await TmuxSession.create({
        cwd: workspace, isolated: true, width: 110, height: 30, stderrPath,
        env: { ...env, FX_GATEWAY_CHAT_URL: "http://[::1", FX_TEST_GATEWAY_CHAT_URL: "http://[::1" },
      });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("UNSENT_PROMPT_TEXT_517 keep me");
      const failed = await session.waitForText("Not sent: invalid e2e gateway url", TIMEOUT);
      expect(failed).toContain("enter to send again, ↑ to edit, esc to stop");
      expect(failed).toContain("UNSENT_PROMPT_TEXT_517 keep me");
      expect(failed).not.toContain("Request failed");
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
      expect(gateway.requests).toHaveLength(0);
      await session.kill();

      const id = onlySessionId(home);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace, isolated: true, width: 110, height: 30,
        stderrPath, env,
      });
      const resumed = await session.waitForReplyAndTurnEnd("UNSENT_PROMPT_REPLY_517", TIMEOUT);
      expect(gateway.requests).toHaveLength(1);
      expect(gateway.requests[0]!.body).toContain("UNSENT_PROMPT_TEXT_517 keep me");
      expect(resumed).toContain("fx stopped before this turn finished");
      expect(resumed).not.toContain("Cancelled");
      expect(resumed).not.toContain("Failed");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "after a relaunch, ↑ on a prompt fx still could not send brings back the prompt, not /quit",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-unsent-recall-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      const stderrPath = join(root, "stderr.log");
      gateway = startFakeGateway([]);
      const env = {
        HOME: home, AI_GATEWAY_API_KEY: "fake-unsent-recall", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: "http://[::1", FX_TEST_GATEWAY_CHAT_URL: "http://[::1",
      };
      session = await TmuxSession.create({ cwd: workspace, isolated: true, width: 110, height: 30, stderrPath, env });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("UNSENT_RECALL_TEXT_519");
      await session.waitForText("Not sent: invalid e2e gateway url", TIMEOUT);
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      await session.kill();

      const id = onlySessionId(home);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace, isolated: true, width: 110, height: 30,
        stderrPath, env,
      });
      // The relaunch sends it once, fx fails again, and it asks again.
      await session.waitForText("enter to send again, ↑ to edit, esc to stop", TIMEOUT);
      await session.sendKeys("Up");
      const recalled = await session.waitForPane(
        (pane) => (lastComposerLine(pane) ?? "").includes("UNSENT_RECALL_TEXT_519"),
        TIMEOUT,
      );
      expect(lastComposerLine(recalled)).not.toContain("/quit");
      expect(gateway.requests).toHaveLength(0);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  test(
    "a quit while a refused request waits for the person keeps the turn, and the relaunch asks again",
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-refused-quit-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      const stderrPath = join(root, "stderr.log");
      gateway = startFakeGateway([
        Response.json({ error: { message: "refused by the test" } }, { status: 400 }),
        fakeGatewayFinalText("REFUSED_THEN_SENT_518"),
      ]);
      const env = {
        HOME: home, AI_GATEWAY_API_KEY: "fake-refused-quit", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      };
      session = await TmuxSession.create({ cwd: workspace, isolated: true, width: 110, height: 30, stderrPath, env });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("REFUSED_PROMPT_518");
      await session.waitForText("The provider rejected this request", TIMEOUT);
      await session.sendText("/quit");
      await session.waitForSessionEnd(TIMEOUT);
      await session.kill();

      const id = onlySessionId(home);
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace, isolated: true, width: 110, height: 30,
        stderrPath, env,
      });
      // A refusal is not fx's own: the relaunch asks again, and sends nothing first.
      const asked = await session.waitForText("The provider rejected this request", TIMEOUT);
      expect(asked).not.toContain("Cancelled");
      expect(gateway.requests).toHaveLength(1);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("REFUSED_THEN_SENT_518", TIMEOUT);
      expect(gateway.requests).toHaveLength(2);
      expect(gateway.requests[1]!.body).toContain("REFUSED_PROMPT_518");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 3,
  );

  // Text typed in the box but not sent survives a quit, a
  // crash, or a restart. It is kept as typed, as a sent prompt is.
  for (const resumed of [false, true]) test(
    `unsent box text survives a hard stop (${resumed ? "resumed" : "new"} session), privately, until it is sent`,
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-draft-kept-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      gateway = startFakeGateway([
        ...(resumed ? [fakeGatewayFinalText("SEED_REPLY_521")] : []),
        fakeGatewayFinalText("DRAFT_SENT_REPLY_521"),
      ]);
      const env = {
        HOME: home, AI_GATEWAY_API_KEY: "fake-draft", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      };
      let id: string | undefined;
      if (resumed) {
        const seeded = await runFx(["ask", "--json", "Seed the session."], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(seeded.code).toBe(0);
        id = JSON.parse(seeded.stdout).session_id;
      }
      const draftsRoot = join(home, ".fx", "drafts");
      const newDrafts = () => existsSync(draftsRoot) ? readdirSync(draftsRoot).map((name) => join(draftsRoot, name)) : [];
      const draftFolder = () => id ? sessionDir(home, id) : (newDrafts()[0] ?? join(draftsRoot, "none"));
      const draftPath = () => join(draftFolder(), "draft.json");
      const cmd = id ? `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}` : undefined;
      session = await TmuxSession.create({ cmd, cwd: workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendLiteral("UNSENT_DRAFT_521 with sk-test-key-0123456789abcdef");
      await waitForCondition(() => existsSync(draftPath()) && readFileSync(draftPath(), "utf8").includes("0123456789abcdef"), "the saved draft");
      expect(statSync(draftPath()).mode & 0o777).toBe(0o600);
      expect(statSync(draftFolder()).mode & 0o777).toBe(0o700);
      process.kill(session.processPid(), "SIGKILL");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      await session.kill();

      session = await TmuxSession.create({ cmd, cwd: workspace, isolated: true, width: 110, height: 30, env });
      await session.waitForText("UNSENT_DRAFT_521 with sk-test-key-0123456789abcdef", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("DRAFT_SENT_REPLY_521", TIMEOUT);
      expect(gateway.requests.at(-1)!.body).toContain("UNSENT_DRAFT_521");
      // Sent: no draft is left to come back.
      const sessionId = id ?? onlySessionId(home);
      await waitForCondition(() => !existsSync(join(sessionDir(home, sessionId), "draft.json")) &&
        !newDrafts().some((folder) => existsSync(join(folder, "draft.json"))), "the draft's removal");
    },
    TIMEOUT * 3,
  );

  // A draft that came back is kept on
  // disk from the moment it shows, so a hard stop right after a reopen
  // keeps it.
  test("a draft that came back survives a hard stop right after the reopen", async () => {
    const lab = startDraftLab("fx-draft-reopen-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("REOPEN_DRAFT_6410");
    await waitForCondition(() => lab.newDraft().includes("REOPEN_DRAFT_6410"), "the saved draft");
    await killPane(session);

    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("REOPEN_DRAFT_6410", TIMEOUT);
    await waitForTrace(lab.tracePath, "event=restored", TIMEOUT);
    await killPane(session);
    expect(lab.newDraft()).toContain("REOPEN_DRAFT_6410");
    expect(readTrace(lab.tracePath)).not.toContain("event=save_started bytes=0");
  }, TIMEOUT * 3);

  // A menu that borrows the box as its search keeps the person's draft
  // aside: its query is never the draft, and opening it removes nothing.
  test("a menu opened over a draft neither removes the draft nor keeps its query", async () => {
    const lab = startDraftLab("fx-draft-menu-", []);
    writeFileSync(join(lab.home, ".fx", "settings.json"), JSON.stringify({ shortcuts: { F8: "/help" } }));
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("MENU_DRAFT_6410");
    await waitForCondition(() => lab.newDraft().includes("MENU_DRAFT_6410"), "the saved draft");
    await session.sendKeys("F8");
    await session.sendLiteral("HELPQUERY");
    await session.waitForText("HELPQUERY", TIMEOUT);
    await session.sendKeys("Escape");
    await session.waitForText("MENU_DRAFT_6410", TIMEOUT);
    await session.sendLiteral("X");
    await waitForCondition(() => lab.newDraft().includes("MENU_DRAFT_6410X"), "the draft after the menu");
    const writes = [...readTrace(lab.tracePath).matchAll(/event=save_started bytes=(\d+)/g)].map((match) => Number(match[1]));
    expect(writes).toEqual(["MENU_DRAFT_6410".length, "MENU_DRAFT_6410X".length]);
  }, TIMEOUT * 2);

  // The agent list borrows the box as its search, and each agent it shows
  // has its own box: main's draft waits aside the whole time, so its saved
  // copy stays on disk, and a crash there keeps it.
  test("the agent list keeps a saved draft on disk through a search and a preview, and a hard stop there keeps it", async () => {
    const lab = startDraftLab("fx-draft-agents-", []);
    const env = { ...lab.env, FX_TEST_INSTANCES: "2", FX_TRACE_SCOPES: "draft,host,input" };
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("LIST_DRAFT_5116");
    await waitForCondition(() => draftText(lab.newDraft()) === "LIST_DRAFT_5116", "the saved draft");
    await session.sendKeys("C-x");
    await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
    await session.sendLiteral("SRCHQ");
    await waitForTrace(lab.tracePath, "event=agents_menu_search", TIMEOUT);
    expect(draftText(lab.newDraft())).toBe("LIST_DRAFT_5116");
    for (let typed = "SRCHQ".length; typed > 0; typed -= 1) await session.sendKeys("BSpace");
    await session.sendKeys("Down");
    await waitForTrace(lab.tracePath, "event=agent_switched", TIMEOUT);
    expect(draftText(lab.newDraft())).toBe("LIST_DRAFT_5116");
    await session.resizeWindow(90, 24);
    await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
    expect(draftText(lab.newDraft())).toBe("LIST_DRAFT_5116");
    await killPane(session);
    const trace = readTrace(lab.tracePath);
    expect(trace).not.toContain("event=save_started bytes=0");
    expect(trace).not.toContain("LIST_DRAFT_5116");
    expect(trace).not.toContain("SRCHQ");

    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("LIST_DRAFT_5116", TIMEOUT);
    const pane = await session.capturePane();
    expect(countOccurrences(pane, "LIST_DRAFT_5116")).toBe(1);
    expect(pane).not.toContain("SRCHQ");
  }, TIMEOUT * 3);

  // A closed terminal ends fx by a signal, which keeps what the last save
  // wrote (`draft_saver.zig`): with the agent list open, that is the draft.
  test("closing the terminal with the agent list open keeps the saved draft", async () => {
    const lab = startDraftLab("fx-draft-hangup-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: { ...lab.env, FX_TEST_INSTANCES: "2" } });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("HANGUP_DRAFT_5116");
    await waitForCondition(() => draftText(lab.newDraft()) === "HANGUP_DRAFT_5116", "the saved draft");
    await session.sendKeys("C-x");
    await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
    process.kill(session.processPid(), "SIGHUP");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(draftText(lab.newDraft())).toBe("HANGUP_DRAFT_5116");

    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("HANGUP_DRAFT_5116", TIMEOUT);
  }, TIMEOUT * 3);

  // Main's text waits behind another instance's screen. It is saved there,
  // with the last words typed before the switch, and the other instance's
  // text never becomes main's draft.
  test("main's draft typed just before another instance shows is saved while it shows, and never that instance's text", async () => {
    const lab = startDraftLab("fx-draft-hidden-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: { ...lab.env, FX_TEST_INSTANCES: "2" } });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("HIDDEN_DRAFT_5116");
    await waitForCondition(() => draftText(lab.newDraft()) === "HIDDEN_DRAFT_5116", "the saved draft");
    await session.sendLiteral(" EDITED");
    await session.sendKeys("C-x");
    await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => !pane.includes(AGENT_LIST_HINT), TIMEOUT);
    await session.sendLiteral("OTHER_INSTANCE_TEXT");
    await session.waitForText("OTHER_INSTANCE_TEXT", TIMEOUT);
    await waitForCondition(() => draftText(lab.newDraft()) === "HIDDEN_DRAFT_5116 EDITED", "main's latest draft saved");
    process.kill(session.processPid(), "SIGHUP");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(draftText(lab.newDraft())).toBe("HIDDEN_DRAFT_5116 EDITED");

    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("HIDDEN_DRAFT_5116 EDITED", TIMEOUT);
    expect(await session.capturePane()).not.toContain("OTHER_INSTANCE_TEXT");
  }, TIMEOUT * 3);

  // `/exit` on another instance's screen quits fx, and the quit keeps the
  // last words typed in main before the switch.
  test("/exit on another instance's screen keeps main's latest draft", async () => {
    const lab = startDraftLab("fx-draft-exit-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: { ...lab.env, FX_TEST_INSTANCES: "2" } });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("EXIT_DRAFT_5116");
    await waitForCondition(() => draftText(lab.newDraft()) === "EXIT_DRAFT_5116", "the saved draft");
    await session.sendLiteral(" EDITED");
    await session.sendKeys("C-x");
    await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => !pane.includes(AGENT_LIST_HINT), TIMEOUT);
    await session.sendText("/exit");
    expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
    expect(draftText(lab.newDraft())).toBe("EXIT_DRAFT_5116 EDITED");
  }, TIMEOUT * 3);

  // A reopen reads the kept draft in the background. Every reopen shows it
  // once, and no close, even one before the read ends, changes the file.
  test("five reopens, some closed at once, each show the kept draft once and leave its file as it was", async () => {
    const lab = startDraftLab("fx-draft-five-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("FIVE_REOPENS_5117");
    await waitForCondition(() => draftText(lab.newDraft()) === "FIVE_REOPENS_5117", "the saved draft");
    await killPane(session);
    const kept = lab.newDraft();
    for (let run = 1; run <= 5; run += 1) {
      session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
      if (run % 2 === 1) {
        await session.waitForText("FIVE_REOPENS_5117", TIMEOUT);
        expect(countOccurrences(await session.capturePane(), "FIVE_REOPENS_5117")).toBe(1);
      }
      process.kill(session.processPid(), "SIGTERM");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      expect(lab.newDraft()).toBe(kept);
    }
  }, TIMEOUT * 6);

  // Unsent text is the person's alone: a turn that runs while it is typed
  // never carries it, a reopen that puts it back sends nothing, and only
  // Enter sends it, once.
  test("text typed while a turn runs is not sent with it, and the draft that comes back is sent only on Enter", async () => {
    let releaseTurn = () => {};
    const turnHeld = new Promise<void>((resolve) => { releaseTurn = resolve; });
    const lab = startDraftLab("fx-draft-unsent-", [
      async () => {
        await turnHeld;
        return fakeGatewayFinalText("UNSENT_TURN_REPLY");
      },
      fakeGatewayFinalText("UNSENT_SENT_REPLY"),
    ]);
    const carriesDraft = () => gateway!.requests.filter((request) => request.body.includes("UNSENT_WHILE_WORKING")).length;
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("RUN_THE_TURN");
    await waitForCondition(() => gateway!.requests.length === 1, "the turn's request");
    await session.sendLiteral("UNSENT_WHILE_WORKING");
    const id = onlySessionId(lab.home);
    const sessionDraft = () => {
      const path = join(sessionDir(lab.home, id), "draft.json");
      return existsSync(path) ? readFileSync(path, "utf8") : "";
    };
    await waitForCondition(() => draftText(sessionDraft()) === "UNSENT_WHILE_WORKING", "the saved draft");
    releaseTurn();
    await session.waitForReplyAndTurnEnd("UNSENT_TURN_REPLY", TIMEOUT);
    expect(carriesDraft()).toBe(0);
    await killPane(session);

    session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("UNSENT_WHILE_WORKING", TIMEOUT);
    await waitForTrace(lab.tracePath, "event=restored", TIMEOUT);
    expect(carriesDraft()).toBe(0);
    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("UNSENT_SENT_REPLY", TIMEOUT);
    expect(carriesDraft()).toBe(1);
  }, TIMEOUT * 3);

  // `/new` sends its own text: the next new session in the workspace starts
  // with an empty box, not with the command or the old draft.
  test("/new in a new session leaves no draft for the next one", async () => {
    const lab = startDraftLab("fx-draft-new-", []);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("/new");
    await waitForCondition(() => lab.newDraft().includes("/new"), "the typed command saved as a draft");
    await session.sendKeys("Enter");
    await waitForCondition(() => lab.newDraft() === "", "the draft's removal");
    await session.sendLiteral("AFTER_NEW_6410");
    await waitForCondition(() => lab.newDraft().includes("AFTER_NEW_6410"), "the next session's draft");
    expect(JSON.parse(lab.newDraft()).text).toBe("AFTER_NEW_6410");
  }, TIMEOUT * 2);

  // An unsent prompt pulled back with Up and edited is a prompt being
  // written, so it survives a hard stop.
  test("an edited recalled prompt survives a hard stop", async () => {
    const lab = startDraftLab("fx-draft-recall-", [fakeGatewayFinalText("RECALL_REPLY_6410")]);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("FIRST_PROMPT_6410");
    await session.waitForReplyAndTurnEnd("RECALL_REPLY_6410", TIMEOUT);
    const id = onlySessionId(lab.home);
    const draftPath = join(sessionDir(lab.home, id), "draft.json");
    await session.sendKeys("Up");
    await session.waitForText("FIRST_PROMPT_6410", TIMEOUT);
    await session.sendLiteral(" EDITED");
    await waitForCondition(() => existsSync(draftPath) && readFileSync(draftPath, "utf8").includes("FIRST_PROMPT_6410 EDITED"), "the edited prompt saved");
    await killPane(session);

    session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("FIRST_PROMPT_6410 EDITED", TIMEOUT);
  }, TIMEOUT * 3);

  // A profile with no ~/.fx yet keeps a new session's draft as any other.
  test("a fresh profile keeps a new session's draft", async () => {
    const lab = startDraftLab("fx-draft-fresh-", [], { profile: false });
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendLiteral("FRESH_PROFILE_6410");
    await waitForCondition(() => lab.newDraft().includes("FRESH_PROFILE_6410"), "the saved draft");
    expect(statSync(join(lab.home, ".fx")).mode & 0o777).toBe(0o700);
  }, TIMEOUT * 2);

  // A large pasted block in a saved draft reopens collapsed as a placeholder
  // instead of expanded inline, advances the next paste id, and sends its full
  // backing text on submit.
  test("a saved draft with a large paste reopens collapsed and submits the full text", async () => {
    const lab = startDraftLab("fx-draft-paste-", [fakeGatewayFinalText("PASTE_RESTORE_REPLY_5285")]);
    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env: lab.env });
    await session.waitForStableComposer(TIMEOUT);

    const lines = ["PASTE_HEAD_5285"];
    for (let i = 2; i <= 144; i += 1) lines.push(`line_${i}_${"x".repeat(60)}`);
    lines.push("PASTE_TAIL_5285");
    const largePaste = lines.join("\n");

    await session.sendLiteral("check ");
    await session.pasteText(largePaste);
    await session.waitForText("[Pasted text #1, 145 lines]", TIMEOUT);
    await session.sendLiteral(" done");
    await waitForCondition(() => lab.newDraft().includes("PASTE_TAIL_5285") && lab.newDraft().includes(" done"), "the saved paste draft");

    const saved = JSON.parse(lab.newDraft());
    expect(saved.v).toBe(1);
    expect(saved.text).toBe(`check ${largePaste} done`);
    expect(saved.pastes).toEqual([{ start: "check ".length, end: "check ".length + largePaste.length }]);
    await killPane(session);

    session = await TmuxSession.create({ cwd: lab.workspace, isolated: true, width: 110, height: 30, env: lab.env });
    await session.waitForText("check [Pasted text #1, 145 lines] done", TIMEOUT);
    const reopenedPane = await session.capturePane();
    expect(reopenedPane).not.toContain("PASTE_HEAD_5285");
    expect(reopenedPane).not.toContain("PASTE_TAIL_5285");

    // A follow-up large paste gets #2 rather than colliding with the restored #1.
    const secondPaste = `SECOND_PASTE_5285_${"y".repeat(1100)}`;
    await session.sendLiteral(" ");
    await session.pasteText(secondPaste);
    await session.waitForText("[Pasted text #2, 1 line]", TIMEOUT);

    await session.sendKeys("Enter");
    await session.waitForReplyAndTurnEnd("PASTE_RESTORE_REPLY_5285", TIMEOUT);
    const sentBody = gateway!.requests.at(-1)!.body;
    expect(sentBody).toContain("PASTE_HEAD_5285");
    expect(sentBody).toContain("PASTE_TAIL_5285");
    expect(sentBody).toContain("SECOND_PASTE_5285_");
    await waitForCondition(() => lab.newDraft() === "", "the draft's removal after submit");
  }, TIMEOUT * 3);

  // Release QA: the request left fx before the prompt reached the session log,
  // so a hard stop in that gap lost a prompt the model already had. The fake
  // gateway kills fx the moment the request arrives.
  for (const resumed of [false, true]) test(
    `a prompt is saved on disk before its request leaves fx (${resumed ? "resumed" : "new"} session)`,
    async () => {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-save-before-send-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      let killed = false;
      gateway = startFakeGateway([
        ...(resumed ? [fakeGatewayFinalText("EARLIER_TURN_REPLY_519")] : []),
        () => {
          // SIGKILL: no close, no save; only what is on disk now survives.
          process.kill(session!.processPid(), "SIGKILL");
          killed = true;
          return fakeGatewayFinalText("NEVER_SEEN_519");
        },
        fakeGatewayFinalText("AFTER_KILL_REPLY_519"),
      ]);
      const env = {
        HOME: home, AI_GATEWAY_API_KEY: "fake-save-before-send", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      };
      if (resumed) {
        const seeded = await runFx(["ask", "--json", "Seed the session."], { cwd: workspace, env, timeoutMs: TIMEOUT });
        expect(seeded.code).toBe(0);
      }
      const cmd = resumed ? `${shellQuote(FX_BIN)} --resume ${shellQuote(onlySessionId(home))}` : undefined;
      session = await TmuxSession.create({ cmd, cwd: workspace, isolated: true, remainOnExit: true, width: 110, height: 30, env });
      await session.waitForStableComposer(TIMEOUT);
      await session.sendText("SAVED_BEFORE_SEND_519");
      await waitForCondition(() => killed, "the request that kills fx");
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);

      const id = onlySessionId(home);
      const log = readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8");
      expect(log).toContain("SAVED_BEFORE_SEND_519");
      await session.kill();
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace, isolated: true, width: 110, height: 30, env,
      });
      await session.waitForReplyAndTurnEnd("AFTER_KILL_REPLY_519", TIMEOUT);
      expect(gateway.requests.at(-1)!.body).toContain("SAVED_BEFORE_SEND_519");
    },
    TIMEOUT * 3,
  );

  // A SIGKILL keeps written bytes, so only a failed sync shows whether the
  // prompt was synced before its request left: fx must not send a prompt the
  // disk did not take.
  test.skipIf(!PRELOADS_LIBRARIES)("a prompt the disk does not take never leaves fx", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-sync-before-send-")));
    const home = join(root, "home"), workspace = join(root, "workspace");
    mkdirSync(home); mkdirSync(workspace);
    const library = join(root, process.platform === "darwin" ? "sync-fault.dylib" : "sync-fault.so");
    const compiled = Bun.spawnSync(["cc", ...(process.platform === "darwin" ? ["-dynamiclib"] : ["-shared", "-fPIC"]),
      "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "session-sync-fault.c"), "-o", library,
      ...(process.platform === "darwin" ? [] : ["-ldl"])]);
    expect(compiled.exitCode).toBe(0);
    gateway = startFakeGateway([fakeGatewayFinalText("SEED_REPLY_520"), fakeGatewayFinalText("MUST_NOT_BE_ASKED_520")]);
    const env = { HOME: home, AI_GATEWAY_API_KEY: "fake-sync-before-send", VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
    const seeded = await runFx(["ask", "--json", "Seed the session."], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    const eventPath = join(sessionDir(home, id), "log.jsonl");
    const arm = join(root, "armed"), receipt = join(root, "injected.txt");
    writeFileSync(arm, "armed");
    session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace,
      isolated: true, width: 110, height: 30,
      env: { ...env, [process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD"]: library,
        FX_TEST_SYNC_TARGET: eventPath, FX_TEST_SYNC_ARM: arm, FX_TEST_SYNC_RECORD: receipt,
        FX_TEST_SYNC_MATCH: "SYNC_BEFORE_SEND_520" } });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("SYNC_BEFORE_SEND_520");
    // The turn ends on the save's failure, with the prompt on screen and its reason.
    const pane = await session.waitForAllText(["SYNC_BEFORE_SEND_520", "Couldn't save this turn", "Request failed"], TIMEOUT);
    expect(pane).toContain("SYNC_BEFORE_SEND_520");
    expect(existsSync(receipt)).toBe(true);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests.some((request) => request.body.includes("SYNC_BEFORE_SEND_520"))).toBe(false);
  }, TIMEOUT * 3);

  // A machine crash keeps only synced bytes, so a tool may run only once the
  // write that saves its call as running is synced: else the next launch
  // could lose the call and run it again unwarned (D124).
  test.skipIf(!PRELOADS_LIBRARIES)("a tool call the disk does not take never runs", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-sync-before-tools-")));
    const home = join(root, "home"), workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true }); mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "full-access", permission: {} }));
    const library = join(root, process.platform === "darwin" ? "sync-fault.dylib" : "sync-fault.so");
    const compiled = Bun.spawnSync(["cc", ...(process.platform === "darwin" ? ["-dynamiclib"] : ["-shared", "-fPIC"]),
      "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "session-sync-fault.c"), "-o", library,
      ...(process.platform === "darwin" ? [] : ["-ldl"])]);
    expect(compiled.exitCode).toBe(0);
    const effect = join(workspace, "effect.txt");
    gateway = startFakeGateway([
      fakeGatewayFinalText("SEED_REPLY_525"),
      fakeShellRun("call_effect_525", `printf X > ${shellQuote(effect)}`),
      fakeGatewayFinalText("MUST_NOT_BE_ASKED_525"),
    ]);
    const env = { HOME: home, AI_GATEWAY_API_KEY: "fake-sync-before-tools", VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0",
      FX_PERMISSION_MODE: "full-access", FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
    const seeded = await runFx(["ask", "--json", "Seed the session."], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    const arm = join(root, "armed"), receipt = join(root, "injected.txt");
    writeFileSync(arm, "armed");
    session = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${shellQuote(id)}`, cwd: workspace,
      isolated: true, width: 110, height: 30,
      env: { ...env, [process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD"]: library,
        FX_TEST_SYNC_TARGET: join(sessionDir(home, id), "log.jsonl"), FX_TEST_SYNC_ARM: arm, FX_TEST_SYNC_RECORD: receipt,
        FX_TEST_SYNC_MATCH: '"type":"tool_running"' } });
    await session.waitForStableComposer(TIMEOUT);
    await session.sendText("RUN_EFFECT_525");
    await session.waitForAllText(["RUN_EFFECT_525", "Couldn't save this turn"], TIMEOUT);
    expect(existsSync(receipt)).toBe(true);
    expect(existsSync(effect)).toBe(false);
    expect(gateway.requests).toHaveLength(2);
  }, TIMEOUT * 3);

  // The same failed sync under `fx ask`: the turn fails without its request,
  // and the trace names the sync that failed.
  test.skipIf(!PRELOADS_LIBRARIES)("an fx ask prompt the disk does not take never leaves fx, and the trace names the failed sync", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ask-sync-before-send-")));
    const home = join(root, "home"), workspace = join(root, "workspace");
    mkdirSync(home); mkdirSync(workspace);
    const library = join(root, process.platform === "darwin" ? "sync-fault.dylib" : "sync-fault.so");
    const compiled = Bun.spawnSync(["cc", ...(process.platform === "darwin" ? ["-dynamiclib"] : ["-shared", "-fPIC"]),
      "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "session-sync-fault.c"), "-o", library,
      ...(process.platform === "darwin" ? [] : ["-ldl"])]);
    expect(compiled.exitCode).toBe(0);
    gateway = startFakeGateway([fakeGatewayFinalText("SEED_REPLY_521"), fakeGatewayFinalText("MUST_NOT_BE_ASKED_521")]);
    const env = { HOME: home, AI_GATEWAY_API_KEY: "fake-ask-sync-before-send", VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1", FX_TEST_SKIP_ONBOARDING: "1", FX_SOUND: "0", FX_AUTO_UPGRADE: "0",
      FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models` };
    const seeded = await runFx(["ask", "--json", "Seed the session."], { cwd: workspace, env, timeoutMs: TIMEOUT });
    expect(seeded.code).toBe(0);
    const id = JSON.parse(seeded.stdout).session_id;
    const arm = join(root, "armed"), receipt = join(root, "injected.txt"), tracePath = join(root, "trace.log");
    writeFileSync(arm, "armed");
    const asked = await runFx(["ask", "--json", "--resume", id, "SYNC_BEFORE_SEND_521"], { cwd: workspace, timeoutMs: TIMEOUT,
      env: { ...env, [process.platform === "darwin" ? "DYLD_INSERT_LIBRARIES" : "LD_PRELOAD"]: library,
        FX_TEST_SYNC_TARGET: join(sessionDir(home, id), "log.jsonl"), FX_TEST_SYNC_ARM: arm, FX_TEST_SYNC_RECORD: receipt,
        FX_TEST_SYNC_MATCH: "SYNC_BEFORE_SEND_521", FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "session" } });
    expect(asked.code).toBe(1);
    expect(existsSync(receipt)).toBe(true);
    expect(gateway.requests).toHaveLength(1);
    expect(gateway.requests.some((request) => request.body.includes("SYNC_BEFORE_SEND_521"))).toBe(false);
    const trace = readTrace(tracePath);
    expect(trace).toContain("sync_before_send_failed");
    expect(trace).not.toContain("synced_before_send");
  }, TIMEOUT * 3);

  test("Ctrl+D exits immediately after Esc+Esc cancels a slow-exiting tool, while non-empty composer and active stream stay open", async () => {
    // 1. Esc+Esc cancels a 400 ms SIGTERM-trap shell, draws Cancelled on an empty composer,
    //    and a single Ctrl+D exits cleanly without leaking the shell process.
    {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ctrl-d-cancel-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(home); mkdirSync(workspace);
      const ready = join(root, "ready"), pidFile = join(root, "shell.pid"), tracePath = join(root, "trace.log");
      const cmd = `echo $$ > ${shellQuote(pidFile)}; trap 'sleep 0.4; exit 0' TERM; touch ${shellQuote(ready)}; sleep 60`;
      gateway = startFakeGateway([
        fakeGatewayToolCall("c0", "shell", { action: "run", command: cmd, yield_time_ms: 30_000 }),
        fakeGatewayFinalText("AFTER_TOOL"),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        isolated: true,
        remainOnExit: true,
        width: 120,
        height: 36,
        env: {
          HOME: home, AI_GATEWAY_API_KEY: "fake-key", VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: "full-access", FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,interrupt,worker,shutdown",
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run the slow-exit shell.");
      await waitForCondition(() => existsSync(ready), "slow-exit shell ready");
      const shellPid = Number.parseInt(readFileSync(pidFile, "utf8").trim(), 10);
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForPane((p) => p.includes("▪ Cancelled · What can fx do differently?") && !p.includes("Cancelling"), TIMEOUT);
      await session.sendKeys("C-d");
      await session.waitForPane(() => session!.paneStatus().dead, 5_000);
      await waitForCondition(() => !processExists(shellPid), `shell pid ${shellPid} stopped`);
      await session.kill(); session = null;
      gateway.stop(); gateway = null;
      rmSync(root, { recursive: true, force: true }); root = null;
    }

    // 2. Control: Ctrl+D during a normal (non-cancelled) active stream does not exit,
    //    and Ctrl+D with a non-empty composer after Esc+Esc deletes forward instead of exiting.
    {
      root = realpathSync(mkdtempSync(join(tmpdir(), "fx-ctrl-d-controls-")));
      const home = join(root, "home"), workspace = join(root, "workspace");
      mkdirSync(home); mkdirSync(workspace);
      const ready = join(root, "ready"), tracePath = join(root, "trace.log");
      const cmd = `trap 'sleep 0.4; exit 0' TERM; touch ${shellQuote(ready)}; sleep 60`;
      gateway = startFakeGateway([
        fakeGatewayToolCall("c1", "shell", { action: "run", command: cmd, yield_time_ms: 30_000 }),
        fakeGatewayFinalText("AFTER_TOOL"),
      ]);
      session = await TmuxSession.create({
        cwd: workspace,
        isolated: true,
        remainOnExit: true,
        width: 120,
        height: 36,
        env: {
          HOME: home, AI_GATEWAY_API_KEY: "fake-key", VERCEL_OIDC_TOKEN: undefined,
          FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: "full-access", FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,interrupt,worker,shutdown",
        },
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Run active shell.");
      await waitForCondition(() => existsSync(ready), "control shell ready");
      // Ctrl+D during a normal running turn must not exit.
      await session.sendKeys("C-d");
      await session.sendLiteral("abc");
      await session.waitForPane((p) => (lastComposerLine(p) ?? "").includes("abc"), TIMEOUT);
      expect(session.paneStatus().dead).toBe(false);
      // Cancel with Esc+Esc while composer holds "abc"; Ctrl+D at start deletes 'a' and does not exit.
      await session.sendKeys("C-a");
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForPane((p) => p.includes("▪ Cancelled · What can fx do differently?") && !p.includes("Cancelling"), TIMEOUT);
      await session.sendKeys("C-d");
      await session.waitForPane((p) => {
        const line = lastComposerLine(p) ?? "";
        return line.includes("bc") && !line.includes("abc");
      }, TIMEOUT);
      expect(session.paneStatus().dead).toBe(false);
    }
  }, TIMEOUT * 3);

  test("fixed-seed fuzz: Ctrl+D exits cleanly across 20 teardown delays (0-800 ms) after Esc+Esc cancel", async () => {
    const SEED = 0x4c7d_9105;
    const TRIALS = 20;
    let state = SEED >>> 0;
    const nextRand = () => {
      state = (state + 0x6d2b_79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
    };
    const cases = Array.from({ length: TRIALS }, (_, idx) => ({
      idx,
      delayMs: Math.floor(nextRand() * 801),
      mode: nextRand() < 0.5 ? "auto" : "full-access",
    }));

    const runOne = async (c: { idx: number; delayMs: number; mode: string }) => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), `fx-cd-fuzz-${c.idx}-`)));
      const home = join(dir, "home"), workspace = join(dir, "workspace");
      mkdirSync(home); mkdirSync(workspace);
      const ready = join(dir, "ready"), pidFile = join(dir, "sh.pid"), tracePath = join(dir, "trace.log");
      const delaySec = (c.delayMs / 1000).toFixed(3);
      const cmd = `echo $$ > ${shellQuote(pidFile)}; trap 'sleep ${delaySec}; exit 0' TERM; touch ${shellQuote(ready)}; sleep 60`;
      const gw = startFakeGateway([
        fakeGatewayToolCall(`fc_${c.idx}`, "shell", { action: "run", command: cmd, yield_time_ms: 30_000 }),
        fakeGatewayFinalText(`ACK_${c.idx}`),
      ]);
      let s: TmuxSession | undefined;
      try {
        s = await TmuxSession.create({
          cwd: workspace,
          isolated: true,
          remainOnExit: true,
          width: 120,
          height: 36,
          env: {
            HOME: home, AI_GATEWAY_API_KEY: "fake-key", VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0", FX_PERMISSION_MODE: c.mode, FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_GATEWAY_BASE_URL: gw.baseUrl, FX_GATEWAY_CHAT_URL: gw.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl, FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,interrupt,worker,shutdown",
          },
        });
        await s.waitForComposer(TIMEOUT);
        await s.sendText(`Start fuzz ${c.idx}.`);
        await waitForCondition(() => existsSync(ready), `fuzz ${c.idx} ready`);
        const pid = Number.parseInt(readFileSync(pidFile, "utf8").trim(), 10);
        await s.sendInterruptEscapePair(TIMEOUT);
        await s.waitForPane((p) => p.includes("▪ Cancelled · What can fx do differently?") && !p.includes("Cancelling"), TIMEOUT);
        await s.sendKeys("C-d");
        try {
          await s.waitForPane(() => s!.paneStatus().dead, 5_000);
        } catch (err) {
          throw new Error(`seed=0x${SEED.toString(16)} trial=${c.idx} delayMs=${c.delayMs} mode=${c.mode}: ${err}\nTRACE:\n${readTrace(tracePath).slice(-2000)}`);
        }
        await waitForCondition(() => !processExists(pid), `fuzz ${c.idx} pid ${pid} stopped`);
      } finally {
        gw.stop();
        if (s) await s.kill();
        rmSync(dir, { recursive: true, force: true });
      }
    };

    for (let i = 0; i < cases.length; i += 4) {
      await Promise.all(cases.slice(i, i + 4).map(runOne));
    }
  }, TIMEOUT * 4);

  test(
    "fast force exit: Ctrl+C twice with 4 monitors and 1 subagent wrapper ignoring TERM exits under 350 ms",
    async () => {
      const scale = forceExitScale();
      const res = await runForceExitScenario({
        scenario: "4mon_1sub_wrapper_ign",
        ctrlcGapMs: 80,
        preDelayMs: 80,
        checkResumeAsk: true,
      });
      const diag = formatForceExitDiag(res);
      expect(res.exitCode, diag).toBe(0);
      expect(res.survivors, diag).toEqual([]);
      expect(res.taggedSurvivors, diag).toEqual([]);
      expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
      expect(res.reportTotalMs, diag).not.toBeNull();
      expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
      expect(res.childrenStopMs, diag).not.toBeNull();
      expect(res.childrenStopMs!, diag).toBeLessThan(250 * scale);
      expect(res.sessionResumable, diag).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "fast force exit: Ctrl+C twice with 4 subagents ignoring TERM exits under 350 ms",
    async () => {
      const scale = forceExitScale();
      // `sub_4x_ignore_term` already exits under 350 ms on main and guards
      // against O(N) serial-stop regressions; `sub_4x_wrapper_ign` is the
      // 700 ms descendant-grace reproduction.
      for (const scenario of ["sub_4x_ignore_term", "sub_4x_wrapper_ign"] as const) {
        const res = await runForceExitScenario({
          scenario,
          ctrlcGapMs: 80,
          preDelayMs: 80,
          checkResumeAsk: false,
        });
        const diag = formatForceExitDiag(res);
        expect(res.exitCode, diag).toBe(0);
        expect(res.survivors, diag).toEqual([]);
        expect(res.taggedSurvivors, diag).toEqual([]);
        expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
        expect(res.reportTotalMs, diag).not.toBeNull();
        expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
        expect(res.childrenStopMs, diag).not.toBeNull();
        expect(res.childrenStopMs!, diag).toBeLessThan(250 * scale);
        expect(res.sessionResumable, diag).toBe(true);
      }
    },
    TIMEOUT * 3,
  );

  test(
    "fast force exit: Ctrl+C twice 40 ms apart on main wrapper exiting on TERM escalates under 350 ms",
    async () => {
      const scale = forceExitScale();
      const res = await runForceExitScenario({
        scenario: "main_wrapper_ign",
        ctrlcGapMs: 40,
        preDelayMs: 80,
        checkResumeAsk: false,
      });
      const diag = formatForceExitDiag(res);
      expect(res.exitCode, diag).toBe(0);
      expect(res.survivors, diag).toEqual([]);
      expect(res.taggedSurvivors, diag).toEqual([]);
      expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
      expect(res.reportTotalMs, diag).not.toBeNull();
      expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
    },
    TIMEOUT * 2,
  );

  test(
    "fast force exit: queued prompt submitted during active wrapper survives double Ctrl+C",
    async () => {
      const scale = forceExitScale();
      const res = await runForceExitScenario({
        scenario: "main_wrapper_ign",
        ctrlcGapMs: 80,
        preDelayMs: 40,
        checkResumeAsk: false,
        queuedPrompt: "QUEUED_FORCE_EXIT_PROMPT_731",
      });
      const diag = formatForceExitDiag(res);
      expect(res.exitCode, diag).toBe(0);
      expect(res.survivors, diag).toEqual([]);
      expect(res.taggedSurvivors, diag).toEqual([]);
      expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
      expect(res.reportTotalMs, diag).not.toBeNull();
      expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
      expect(res.queuedPromptInHistory || res.queuedPromptInJournal, diag).toBe(true);
    },
    TIMEOUT * 2,
  );

  test(
    "fast force exit: cooperative cancel (Esc-Esc and single Ctrl+C) keeps the 700 ms descendant grace",
    async () => {
      for (const gesture of ["esc_esc", "ctrl_c"] as const) {
        const runTag = `FXE2E_GRACE_${randomBytes(4).toString("hex")}`;
        const tracked: number[] = [];
        let home: string | undefined;
        let gw: ReturnType<typeof startFakeGateway> | undefined;
        let s: TmuxSession | undefined;
        try {
          home = realpathSync(createIsolatedTestHome());
          const workspace = join(home, "ws");
          const stateDir = join(home, "st");
          const tracePath = join(home, "trace.log");
          mkdirSync(join(home, ".fx"), { recursive: true });
          mkdirSync(workspace, { recursive: true });
          mkdirSync(stateDir, { recursive: true });
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false }));
          const pidFile = join(stateDir, "pid");
          const cpidFile = join(stateDir, "cpid");
          const markerFile = join(stateDir, "saved_gracefully");
          const cmd = pythonWrapperCommand(pidFile, cpidFile, runTag, {
            childOnTerm: `time.sleep(0.2); f=open(${JSON.stringify(markerFile)},"w"); f.write("SAVED_GRACEFULLY"); f.flush(); f.close(); os._exit(0)`,
          });
          gw = startFakeGateway([
            fakeGatewayToolCall(`grace_${gesture}`, "shell", { request: { action: "run", command: cmd, yield_time_ms: 30_000 } }),
            fakeGatewayFinalText("AFTER_GRACE"),
          ]);
          s = await TmuxSession.create({
            cwd: workspace,
            isolated: true,
            remainOnExit: true,
            width: 120,
            height: 36,
            env: forceExitEnv(home, gw, tracePath),
          });
          await s.waitForComposer(TIMEOUT);
          await s.sendText(`Run graceful wrapper (${gesture}).`);
          tracked.push(await pidWrittenTo(cpidFile, { timeoutMs: TIMEOUT }));
          tracked.push(await pidWrittenTo(pidFile, { timeoutMs: TIMEOUT }));
          if (gesture === "esc_esc") {
            await s.sendInterruptEscapePair(TIMEOUT);
          } else {
            s.sendKeysImmediate(["C-c"]);
          }
          await s.waitForPane((p) => p.includes("What can fx do differently?") && !p.includes("Cancelling"), TIMEOUT);
          expect(s.isPaneAlive(), `gesture=${gesture} exited unexpectedly`).toBe(true);
          await waitForCondition(() => tracked.every((p) => !processExists(p)), `gesture=${gesture} descendants exited`);
          expect(findTaggedSurvivors(runTag), `gesture=${gesture} tagged survivors`).toEqual([]);
          expect(
            existsSync(markerFile),
            `gesture=${gesture} missing grace marker; trace=${tracePath}\n${readTrace(tracePath).split("\n").slice(-30).join("\n")}`,
          ).toBe(true);
          expect(readFileSync(markerFile, "utf8")).toBe("SAVED_GRACEFULLY");
        } finally {
          gw?.stop();
          if (s) await s.kill();
          killSurvivorsByPidAndTag(tracked, runTag);
          if (home) cleanupIsolatedTestHome(home);
        }
      }
    },
    TIMEOUT * 3,
  );

  test(
    "fast force exit: command with slow TERM file save plus grandchild is cut short under 350 ms with 0 survivors",
    async () => {
      const scale = forceExitScale();
      const res = await runForceExitScenario({
        scenario: "main_term_save",
        ctrlcGapMs: 80,
        preDelayMs: 80,
        checkResumeAsk: false,
      });
      const diag = formatForceExitDiag(res);
      expect(res.exitCode, diag).toBe(0);
      expect(res.survivors, diag).toEqual([]);
      expect(res.taggedSurvivors, diag).toEqual([]);
      expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
      expect(res.reportTotalMs, diag).not.toBeNull();
      expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
      if (scale === 1) expect(res.termSaveWritten, diag).toBe(false);
    },
    TIMEOUT * 2,
  );

  test(
    "fixed-seed fuzz: forced exit stays under 350 ms with 0 survivors across 20 seeds",
    async () => {
      const scale = forceExitScale();
      const SEED = 0x5f4e_3d2c;
      const rng = new SeededRng(SEED);
      const scenarios: ForceExitScenario[] = [
        "4mon_1sub_wrapper_ign",
        "4mon_1sub_child_pipe_ign",
        "main_wrapper_ign",
        "main_term_save",
        "sub_4x_ignore_term",
        "sub_4x_wrapper_ign",
      ];
      for (let i = 0; i < 20; i += 1) {
        const scenario = scenarios[rng.int(0, scenarios.length - 1)]!;
        const preDelayMs = rng.int(0, 120);
        const ctrlcGapMs = rng.int(20, 180);
        const res = await runForceExitScenario({
          scenario,
          preDelayMs,
          ctrlcGapMs,
          checkResumeAsk: i < 2,
        });
        const diag = `seed=0x${SEED.toString(16)} trial=${i} ${formatForceExitDiag(res)}`;
        expect(res.exitCode, diag).toBe(0);
        expect(res.survivors, diag).toEqual([]);
        expect(res.taggedSurvivors, diag).toEqual([]);
        expect(res.elapsedMs, diag).toBeLessThan(350 * scale);
        expect(res.reportTotalMs, diag).not.toBeNull();
        expect(res.reportTotalMs!, diag).toBeLessThan(350 * scale);
        expect(res.sessionResumable, diag).toBe(true);
      }
    },
    300_000,
  );

  test("cancelling streaming subagent calls with a queued prompt and deferred cancel mark shows one Cancelled notice", async () => {
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-cancel-queued-subagent-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    const stderrPath = join(root, "stderr.log");
    const tracePath = join(root, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));

    gateway = startFakeGateway([
      () => heldProvisionalSubagentsResponse(["map-a", "map-b"]),
      fakeGatewayFinalText("FOLLOWUP_AFTER_CANCEL"),
    ]);
    session = await TmuxSession.create({
      cwd: workspace,
      stderrPath,
      isolated: true,
      width: 140,
      height: 40,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-cancel-queued-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_PERMISSION_MODE: "full-access",
        FX_TEST_CANCEL_MARK_DEFERRED: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "agent,input,interrupt,worker,ui_activity",
      },
    });
    await session.waitForComposer(TIMEOUT);
    await session.sendText("Start two subagents.");
    await session.waitForText("map-b", TIMEOUT);

    await session.sendText("Use a smaller model instead.");
    await session.waitForText("Use a smaller model instead.", TIMEOUT);

    await session.sendInterruptEscapePair(TIMEOUT);
    await session.waitForText("FOLLOWUP_AFTER_CANCEL", TIMEOUT);
    await waitForCondition(
      () =>
        countOccurrences(readTrace(tracePath), "event=prompt_finish ") >= 2 &&
        countOccurrences(readTrace(tracePath), "finish processing queued=") >= 2,
      `both turns finished (trace: ${tracePath})`,
    );

    const scrollback = await session.captureFullScrollback();
    const marks = cancelMarkLines(scrollback);
    if (marks.length !== 1 || marks[0] !== "▪ Cancelled · What can fx do differently?" || scrollback.includes("Cancelling")) {
      throw new Error(`expected one Cancelled mark and no Cancelling, got ${JSON.stringify(marks)} (trace: ${tracePath})\n${scrollback}`);
    }
    expect(readTrace(tracePath)).not.toContain("cancel notice settled turn_id=1 reason=closed_by_later_turn");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
    expect(session.isPaneAlive()).toBe(true);
  }, TIMEOUT * 2);

  test("fixed-seed fuzz: cancelling an active tool with a queued prompt shows one Cancelled notice across 20 trials", async () => {
    const SEED = 0x5c3a_719b;
    const TRIALS = 20;
    let state = SEED >>> 0;
    const nextRand = () => {
      state = (state + 0x6d2b_79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
    };
    const cases = Array.from({ length: TRIALS }, (_, idx) => ({
      idx,
      kind: nextRand() < 0.5 ? ("subagent" as const) : ("shell" as const),
      subagentCount: 1 + Math.floor(nextRand() * 3),
      deferred: nextRand() < 0.6,
      mode: nextRand() < 0.5 ? ("auto" as const) : ("full-access" as const),
      jitterMs: Math.floor(nextRand() * 120),
    }));

    const runOne = async (c: (typeof cases)[number]) => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), `fx-cn-fuzz-${c.idx}-`)));
      let gw: ReturnType<typeof startFakeGateway> | undefined;
      let s: TmuxSession | undefined;
      try {
        const home = join(dir, "home");
        const workspace = join(dir, "workspace");
        const tracePath = join(dir, "trace.log");
        const stderrPath = join(dir, "stderr.log");
        const ready = join(dir, "ready");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace, { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));

        const agents = Array.from({ length: c.subagentCount }, (_, k) => `agent-${k}`);
        const shellCmd = `touch ${shellQuote(ready)}; sleep 60 & sp=$!; trap 'kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; exit 143' TERM INT; wait "$sp"`;
        gw = startFakeGateway([
          c.kind === "subagent"
            ? () => heldProvisionalSubagentsResponse(agents)
            : fakeGatewayToolCall(`sh_${c.idx}`, "shell", { action: "run", command: shellCmd, yield_time_ms: 30_000 }),
          fakeGatewayFinalText(`FUZZ_OK_${c.idx}`),
        ]);
        s = await TmuxSession.create({
          cwd: workspace,
          stderrPath,
          isolated: true,
          width: 140,
          height: 40,
          env: {
            HOME: home,
            AI_GATEWAY_API_KEY: "fake-key",
            VERCEL_OIDC_TOKEN: undefined,
            FX_AUTO_UPGRADE: "0",
            FX_SOUND: "0",
            FX_PERMISSION_MODE: c.mode,
            FX_TEST_STEER_YIELD_GRACE_MS: "600000",
            ...(c.deferred ? { FX_TEST_CANCEL_MARK_DEFERRED: "1" } : {}),
            FX_GATEWAY_BASE_URL: gw.baseUrl,
            FX_GATEWAY_CHAT_URL: gw.chatUrl,
            FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
            FX_MODEL: FAKE_GATEWAY_MODEL,
            FX_TRACE_LOG: tracePath,
            FX_TRACE_SCOPES: "agent,interrupt,worker",
          },
        });
        await s.waitForComposer(TIMEOUT);
        await s.sendText(`Start ${c.idx}`);
        if (c.kind === "subagent") {
          await s.waitForText(agents.at(-1)!, TIMEOUT);
        } else {
          await waitForCondition(() => existsSync(ready), `trial ${c.idx} ready`);
          await s.waitForText("Running", TIMEOUT);
        }
        await s.sendText(`Queued ${c.idx}`);
        await s.waitForText(`Queued ${c.idx}`, TIMEOUT);
        if (c.jitterMs > 0) await Bun.sleep(c.jitterMs);
        await s.sendInterruptEscapePair(TIMEOUT);
        await s.waitForText(`FUZZ_OK_${c.idx}`, TIMEOUT);
        await waitForCondition(
          () =>
            countOccurrences(readTrace(tracePath), "event=prompt_finish ") >= 2 &&
            countOccurrences(readTrace(tracePath), "finish processing queued=") >= 2,
          `trial ${c.idx} finished`,
        );
        const scrollback = await s.captureFullScrollback();
        const marks = cancelMarkLines(scrollback);
        const trace = readTrace(tracePath);
        const expectedMark =
          c.kind === "subagent" && c.subagentCount === 1
            ? "▪ Cancelled agent-0 · What can fx do differently?"
            : "▪ Cancelled · What can fx do differently?";
        if (
          marks.length !== 1 ||
          marks[0] !== expectedMark ||
          scrollback.includes("Cancelling") ||
          trace.includes("cancel notice settled turn_id=1 reason=closed_by_later_turn")
        ) {
          throw new Error(
            `seed=0x${SEED.toString(16)} trial=${c.idx} ${JSON.stringify(c)} marks=${JSON.stringify(marks)}\nTRACE:\n${trace}`,
          );
        }
        expect(readFileSync(stderrPath, "utf8")).toBe("");
        expect(s.isPaneAlive()).toBe(true);
      } finally {
        if (s) await s.kill().catch(() => {});
        if (gw) {
          try {
            gw.stop();
          } catch {}
        }
        rmSync(dir, { recursive: true, force: true });
      }
    };

    for (let i = 0; i < cases.length; i += 4) {
      await Promise.all(cases.slice(i, i + 4).map(runOne));
    }
  }, TIMEOUT * 4);

});

function cancelMarkLines(text: string): string[] {
  return text
    .split("\n")
    .map((line) => line.trim())
    .filter((line) => line.startsWith("▪ Cancelled"));
}

function heldProvisionalSubagentsResponse(agents: string[]): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        const send = (obj: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(obj)}\n\n`));
        send({ type: "text-delta", id: "lead", delta: "Starting agents.\n\n" });
        for (let i = 0; i < agents.length - 1; i++) {
          const id = `sub_${i}`;
          send({ type: "tool-input-start", id, toolName: "subagent" });
          send({
            type: "tool-input-delta",
            id,
            delta: JSON.stringify({ action: "message", agent: agents[i], message: "Work" }),
          });
          send({ type: "tool-input-end", id });
        }
        const lastId = `sub_${agents.length - 1}`;
        send({ type: "tool-input-start", id: lastId, toolName: "subagent" });
        send({
          type: "tool-input-delta",
          id: lastId,
          delta: `{"action":"message","agent":"${agents.at(-1)}","message":"Work`,
        });
        timer = setInterval(() => {
          if (closed) return;
          try {
            controller.enqueue(encoder.encode(": hold-provisional-subagent\n\n"));
          } catch {
            closed = true;
            if (timer) clearInterval(timer);
          }
        }, 50);
      },
      cancel() {
        closed = true;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function heldPartialResponse(state: HoldState): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        for (const delta of PARTIAL_CHUNKS) {
          controller.enqueue(encoder.encode(
            `data: ${JSON.stringify({ type: "text-delta", id: "partial", delta })}\n\n`,
          ));
        }
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": hold-interrupted-turn\n\n"));
        }, 50);
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        state.cancelCount += 1;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function providerPortableResponse(text: string): Response {
  const request = gateway?.requests.at(-1);
  if (!request) return new Response("missing captured request", { status: 500 });
  const payload = JSON.parse(request.body) as { prompt: Array<{ role: string }> };
  let sawNonSystem = false;
  for (const entry of payload.prompt) {
    if (entry.role === "system") {
      if (sawNonSystem) {
        return new Response("system role must remain in the leading prefix", {
          status: 400,
        });
      }
    } else {
      sawNonSystem = true;
    }
  }
  return fakeGatewayFinalText(text);
}

function heldUntilReleasedResponse(state: HoldState, text = "ACTIVE_RESPONSE_HELD\n"): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        state.started = true;
        if (text) controller.enqueue(encoder.encode(
          `data: ${JSON.stringify({ type: "text-delta", id: "held", delta: text })}\n\n`,
        ));
        timer = setInterval(() => {
          if (!closed) controller.enqueue(encoder.encode(": held-response\n\n"));
        }, 50);
        state.release = () => {
          if (closed) return;
          closed = true;
          state.released = true;
          if (timer) clearInterval(timer);
          controller.enqueue(encoder.encode(
            'data: {"type":"finish","finishReason":{"unified":"stop","raw":"stop"}}\n\n' +
              "data: [DONE]\n\n",
          ));
          controller.close();
        };
      },
      cancel() {
        closed = true;
        state.cancelled = true;
        state.cancelCount += 1;
        if (timer) clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

type DraftLab = {
  home: string;
  workspace: string;
  tracePath: string;
  env: Record<string, string | undefined>;
  /** The text of the one new-session draft file, or "" when there is none. */
  newDraft: () => string;
};

/** A home, a workspace, and a fake gateway for the unsent-text tests, with the draft trace on. */
function startDraftLab(prefix: string, replies: Parameters<typeof startFakeGateway>[0], options = { profile: true }): DraftLab {
  root = realpathSync(mkdtempSync(join(tmpdir(), prefix)));
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(options.profile ? join(home, ".fx") : home, { recursive: true });
  mkdirSync(workspace);
  gateway = startFakeGateway(replies);
  const tracePath = join(root, "trace.log");
  const draftsRoot = join(home, ".fx", "drafts");
  const newDraft = () => {
    if (!existsSync(draftsRoot)) return "";
    for (const name of readdirSync(draftsRoot)) {
      const path = join(draftsRoot, name, "draft.json");
      if (existsSync(path)) return readFileSync(path, "utf8");
    }
    return "";
  };
  const env = {
    HOME: home, AI_GATEWAY_API_KEY: "fake-draft", VERCEL_OIDC_TOKEN: undefined, FX_AUTO_UPGRADE: "0",
    FX_MODEL: FAKE_GATEWAY_MODEL, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TRACE_SCOPES: "draft", FX_TRACE_LOG: tracePath,
  };
  return { home, workspace, tracePath, env, newDraft };
}

/** The agent list's key hint, which shows while the list is open. */
const AGENT_LIST_HINT = "enter switch";

/** The text a draft file holds, or "" when there is none. */
function draftText(file: string): string {
  return file === "" ? "" : JSON.parse(file).text;
}

/** Ends fx with SIGKILL, as a crash does, and closes its pane. */
async function killPane(pane: TmuxSession): Promise<void> {
  process.kill(pane.processPid(), "SIGKILL");
  await pane.waitForPane(() => pane.paneStatus().dead, TIMEOUT);
  await pane.kill();
}

async function waitForTrace(path: string, needle: string, timeoutMs: number): Promise<string> {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    const trace = readTrace(path);
    if (trace.includes(needle)) return trace;
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for trace marker ${needle}.\nTrace contents:\n${readTrace(path)}`);
}

async function waitForCondition(
  predicate: () => boolean,
  description: string,
): Promise<void> {
  const start = Date.now();
  while (Date.now() - start < TIMEOUT) {
    if (predicate()) return;
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for ${description}.`);
}

function countOccurrences(text: string, needle: string): number {
  return text.split(needle).length - 1;
}

function rowsNaming(screen: string, needle: string): string[] {
  return screen
    .split("\n")
    .map((row) => row.trimEnd())
    .filter((row) => row.includes(needle));
}

// The reported bug: a cancelled row changed to another text about two
// seconds after it showed. The tool's end and the turn's end have both
// happened when this runs, so the screen has no event left to wait on; it
// samples the rows for three seconds and each sample must match.
async function expectRowsUnchanged(
  session: TmuxSession,
  needle: string,
  shownRows: string[],
  capture: () => Promise<string> = () => session.capturePane(),
): Promise<void> {
  const deadline = Date.now() + 3_000;
  while (Date.now() < deadline) {
    expect(rowsNaming(await capture(), needle)).toEqual(shownRows);
    await Bun.sleep(100);
  }
}

const SLEEP_BIN = existsSync("/bin/sleep") ? "/bin/sleep" : "/usr/bin/sleep";

let forceExitScaleCache: number | undefined;
function forceExitScale(): number {
  forceExitScaleCache ??= readFileSync(FX_BIN).includes("__tsan_init") ? 5 : 1;
  return forceExitScaleCache;
}

type ForceExitScenario =
  | "4mon_1sub_wrapper_ign"
  | "4mon_1sub_child_pipe_ign"
  | "sub_4x_ignore_term"
  | "sub_4x_wrapper_ign"
  | "main_wrapper_ign"
  | "main_term_save";

type ForceExitResult = {
  scenario: ForceExitScenario;
  runTag: string;
  preDelayMs: number;
  ctrlcGapMs: number;
  sendMs: number;
  elapsedMs: number;
  reportTotalMs: number | null;
  childrenStopMs: number | null;
  exitCode: number | null;
  survivors: Array<{ tag: string; pid: number }>;
  taggedSurvivors: string[];
  termSaveWritten: boolean;
  queuedPromptInHistory: boolean;
  queuedPromptInJournal: boolean;
  sessionResumable: boolean;
  tracePath: string;
  traceTail: string;
};

function formatForceExitDiag(r: ForceExitResult): string {
  return (
    `scenario=${r.scenario} tag=${r.runTag} pre=${r.preDelayMs}ms gap=${r.ctrlcGapMs}ms ` +
    `elapsed=${r.elapsedMs.toFixed(1)}ms send=${r.sendMs.toFixed(1)}ms ` +
    `report_total=${r.reportTotalMs}ms children_stop=${r.childrenStopMs}ms ` +
    `exit=${r.exitCode} survivors=${JSON.stringify(r.survivors)} ` +
    `tagged_survivors=${JSON.stringify(r.taggedSurvivors)} ` +
    `term_save=${r.termSaveWritten} queued_hist=${r.queuedPromptInHistory} queued_log=${r.queuedPromptInJournal} ` +
    `resumable=${r.sessionResumable} trace=${r.tracePath}\n${r.traceTail}`
  );
}

function forceExitEnv(
  home: string,
  gw: { baseUrl: string; chatUrl: string },
  tracePath: string,
): Record<string, string | undefined> {
  return {
    HOME: home,
    FX_HOME: join(home, ".fx"),
    AI_GATEWAY_API_KEY: "fake-force-exit",
    VERCEL_OIDC_TOKEN: undefined,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_HERDR: "0",
    FX_PERMISSION_MODE: "full-access",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_GATEWAY_BASE_URL: gw.baseUrl,
    FX_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gw.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gw.baseUrl}/coding-agent/v1/models`,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "shutdown,core,interrupt",
  };
}

function atomicPidPy(path: string): string {
  return `p=${JSON.stringify(path)}; f=open(p+".t","w"); f.write(f"{os.getpid()}\\n"); f.close(); os.replace(p+".t",p)`;
}

function atomicPidSh(path: string): string {
  return `printf '%s\\n' "$$" > ${shellQuote(`${path}.t`)} && mv ${shellQuote(`${path}.t`)} ${shellQuote(path)}`;
}

function pythonWrapperCommand(
  pidFile: string,
  cpidFile: string,
  runTag: string,
  opts: { childOnTerm?: string; parentOnTerm?: string } = {},
): string {
  const childCode = opts.childOnTerm
    ? `import os,signal,time\ndef h(*a):\n ${opts.childOnTerm.replaceAll("; ", "\n ")}\nsignal.signal(signal.SIGTERM, h)\n${atomicPidPy(cpidFile)}\ntime.sleep(60)\n`
    : `import os,signal,time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\n${atomicPidPy(cpidFile)}\ntime.sleep(60)\n`;
  const parentCode = opts.parentOnTerm
    ? `import os,signal,subprocess,sys,time\ndef h(*a):\n ${opts.parentOnTerm.replaceAll("; ", "\n ")}\nsubprocess.Popen([sys.executable, "-c", ${JSON.stringify(childCode)}, ${JSON.stringify(runTag)}], start_new_session=True)\nwhile not os.path.exists(${JSON.stringify(cpidFile)}): time.sleep(0.005)\nsignal.signal(signal.SIGTERM, h)\n${atomicPidPy(pidFile)}\ntime.sleep(60)\n`
    : `import os,signal,subprocess,sys,time\nsubprocess.Popen([sys.executable, "-c", ${JSON.stringify(childCode)}, ${JSON.stringify(runTag)}], start_new_session=True)\nwhile not os.path.exists(${JSON.stringify(cpidFile)}): time.sleep(0.005)\nsignal.signal(signal.SIGTERM, lambda *a: os._exit(0))\n${atomicPidPy(pidFile)}\ntime.sleep(60)\n`;
  return `exec python3 -c ${shellQuote(parentCode)} ${shellQuote(runTag)}`;
}

function findTaggedSurvivors(runTag: string): string[] {
  const out = execFileSync("ps", ["-eo", "pid=,command="], { encoding: "utf8", timeout: 10_000 });
  const hits: string[] = [];
  for (const raw of out.split("\n")) {
    const line = raw.trim();
    if (!line || !line.includes(runTag)) continue;
    const pid = Number.parseInt(line.split(/\s+/)[0] ?? "", 10);
    if (pid === process.pid) continue;
    hits.push(line);
  }
  return hits;
}

function killSurvivorsByPidAndTag(pids: readonly number[], runTag: string): void {
  const all = new Set<number>(pids);
  try {
    for (const line of findTaggedSurvivors(runTag)) {
      const pid = Number.parseInt(line.split(/\s+/)[0] ?? "", 10);
      if (Number.isSafeInteger(pid) && pid > 0) all.add(pid);
    }
  } catch {}
  for (const pid of all) {
    if (!processExists(pid)) continue;
    try {
      signalProcess(pid, "SIGKILL");
    } catch {}
  }
}

function toolCallsSse(calls: Array<{ id: string; name: string; input: object }>): Response {
  return fakeGatewaySse([
    ...calls.map((c) => ({ type: "tool-call", toolCallId: c.id, toolName: c.name, input: c.input })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function workloadCommand(
  stateDir: string,
  tag: string,
  runTag: string,
  taggedSleep: string,
  kind: "ignore_term" | "child_pipe_ign" | "wrapper_ign" | "term_save",
): string {
  const pf = join(stateDir, `pid_${tag}`);
  const cpf = join(stateDir, `cpid_${tag}`);
  if (kind === "ignore_term") {
    return `trap '' TERM; ${atomicPidSh(pf)}; while true; do ${shellQuote(taggedSleep)} 60; done # ${runTag}`;
  }
  if (kind === "child_pipe_ign") {
    return `sh -c 'trap "" TERM; printf "%s\\n" "$$" > "$1.t" && mv "$1.t" "$1"; while true; do "$2" 60; done' ${shellQuote(runTag)} ${shellQuote(cpf)} ${shellQuote(taggedSleep)} & while [ ! -s ${shellQuote(cpf)} ]; do ${shellQuote(taggedSleep)} 0.01; done; ${atomicPidSh(pf)}; wait # ${runTag}`;
  }
  if (kind === "term_save") {
    const saveFile = join(stateDir, `saved_${tag}`);
    return pythonWrapperCommand(pf, cpf, runTag, {
      parentOnTerm: `time.sleep(0.3); f=open(${JSON.stringify(saveFile)},"w"); f.write("SAVED"); f.flush(); f.close(); os._exit(0)`,
    });
  }
  return pythonWrapperCommand(pf, cpf, runTag);
}

async function runForceExitScenario(opts: {
  scenario: ForceExitScenario;
  preDelayMs: number;
  ctrlcGapMs: number;
  checkResumeAsk: boolean;
  queuedPrompt?: string;
}): Promise<ForceExitResult> {
  const runTag = `FXE2E_${randomBytes(4).toString("hex")}`;
  const tracked: Array<{ tag: string; pid: number }> = [];
  let home: string | undefined;
  let tracePath = "";
  let gw: ReturnType<typeof startDynamicFakeGateway> | undefined;
  let s: TmuxSession | undefined;
  let keepTraceOnFailure = false;
  try {
    home = realpathSync(createIsolatedTestHome());
    const workspace = join(home, "ws");
    const stateDir = join(home, "st");
    tracePath = join(home, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace, { recursive: true });
    mkdirSync(stateDir, { recursive: true });
    const taggedSleep = join(stateDir, `sleep_${runTag}`);
    symlinkSync(SLEEP_BIN, taggedSleep);
    writeFileSync(
      join(home, ".fx", "settings.json"),
      JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false, experimental: { monitor: true } }),
    );

    let exited = false;
    gw = startDynamicFakeGateway((body) => {
      const req = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
      const sysText = (req.prompt ?? [])
        .filter((m) => m.role === "system")
        .map((m) => (typeof m.content === "string" ? m.content : Array.isArray(m.content) ? m.content.map((p: any) => p?.text ?? "").join("") : ""))
        .join("\n");
      const doneIds = new Set<string>();
      for (const m of req.prompt ?? []) {
        if (m.role !== "tool" || !Array.isArray(m.content)) continue;
        for (const p of m.content as Array<{ type?: string; toolCallId?: string }>) {
          if (p?.type === "tool-result" && p.toolCallId) doneIds.add(p.toolCallId);
        }
      }
      if (exited) return fakeGatewayFinalText("RESUMED_OK");

      const sub = (["w1", "w2", "w3", "w4"] as const).find((n) => sysText.includes(`You are the subagent "${n}"`));
      if (sub) {
        const cid = `sh_${sub}`;
        if (doneIds.has(cid)) return fakeGatewayFinalText("sub done");
        const kind = opts.scenario === "4mon_1sub_child_pipe_ign"
          ? "child_pipe_ign"
          : opts.scenario === "sub_4x_ignore_term"
            ? "ignore_term"
            : "wrapper_ign";
        return toolCallsSse([{ id: cid, name: "shell", input: { request: { action: "run", command: workloadCommand(stateDir, sub, runTag, taggedSleep, kind), yield_time_ms: 30_000 } } }]);
      }

      if (opts.scenario === "main_wrapper_ign" || opts.scenario === "main_term_save") {
        if (doneIds.has("msh")) return fakeGatewayFinalText("DONE");
        const kind = opts.scenario === "main_term_save" ? "term_save" : "wrapper_ign";
        return toolCallsSse([{ id: "msh", name: "shell", input: { request: { action: "run", command: workloadCommand(stateDir, "main", runTag, taggedSleep, kind), yield_time_ms: 30_000 } } }]);
      }

      if (opts.scenario.startsWith("4mon_1sub_")) {
        const missingMons = [1, 2, 3, 4].filter((i) => !doneIds.has(`mon${i}`));
        if (missingMons.length > 0) {
          return toolCallsSse(missingMons.map((i) => ({
            id: `mon${i}`,
            name: "toolbox",
            input: { run: "monitor", arguments: { action: "start", command: `${atomicPidSh(join(stateDir, `mpid_${i}`))}; exec ${shellQuote(taggedSleep)} 600`, label: `m${i}` } },
          })));
        }
        if (!doneIds.has("sub1")) {
          return toolCallsSse([{ id: "sub1", name: "subagent", input: { request: { action: "message", agent: "w1", message: "work" } } }]);
        }
        return fakeGatewayFinalText("MAIN_IDLE");
      }

      const missingSubs = [1, 2, 3, 4].filter((i) => !doneIds.has(`sub${i}`));
      if (missingSubs.length > 0) {
        return toolCallsSse(missingSubs.map((i) => ({
          id: `sub${i}`,
          name: "subagent",
          input: { request: { action: "message", agent: `w${i}`, message: "work" } },
        })));
      }
      return fakeGatewayFinalText("MAIN_IDLE");
    });

    const env = forceExitEnv(home, gw, tracePath);
    s = await TmuxSession.create({
      cwd: workspace,
      isolated: true,
      remainOnExit: true,
      width: 120,
      height: 36,
      env,
    });
    await s.waitForComposer(TIMEOUT);
    const fxPid = s.processPid();
    await s.sendText("go");

    if (opts.scenario.startsWith("4mon_")) {
      for (let i = 1; i <= 4; i += 1) tracked.push({ tag: `m${i}`, pid: await pidWrittenTo(join(stateDir, `mpid_${i}`), { timeoutMs: TIMEOUT }) });
      tracked.push({ tag: "w1_c", pid: await pidWrittenTo(join(stateDir, "cpid_w1"), { timeoutMs: TIMEOUT }) });
      tracked.push({ tag: "w1", pid: await pidWrittenTo(join(stateDir, "pid_w1"), { timeoutMs: TIMEOUT }) });
      await s.waitForReplyAndTurnEnd("MAIN_IDLE", TIMEOUT);
    } else if (opts.scenario.startsWith("sub_4x_")) {
      for (let i = 1; i <= 4; i += 1) {
        if (opts.scenario === "sub_4x_wrapper_ign") tracked.push({ tag: `w${i}_c`, pid: await pidWrittenTo(join(stateDir, `cpid_w${i}`), { timeoutMs: TIMEOUT }) });
        tracked.push({ tag: `w${i}`, pid: await pidWrittenTo(join(stateDir, `pid_w${i}`), { timeoutMs: TIMEOUT }) });
      }
      await s.waitForReplyAndTurnEnd("MAIN_IDLE", TIMEOUT);
    } else {
      tracked.push({ tag: "main_c", pid: await pidWrittenTo(join(stateDir, "cpid_main"), { timeoutMs: TIMEOUT }) });
      tracked.push({ tag: "main", pid: await pidWrittenTo(join(stateDir, "pid_main"), { timeoutMs: TIMEOUT }) });
    }

    if (opts.queuedPrompt) {
      await s.sendText(opts.queuedPrompt);
      await s.waitForText(opts.queuedPrompt, TIMEOUT);
    }

    if (opts.preDelayMs > 0) await Bun.sleep(opts.preDelayMs);
    s.sendKeysImmediate(["C-c"]);
    await Bun.sleep(opts.ctrlcGapMs);
    const t0 = performance.now();
    s.sendKeysImmediate(["C-c"]);
    const sendMs = performance.now() - t0;
    const exitDeadline = performance.now() + 10_000;
    while (processExists(fxPid)) {
      if (performance.now() >= exitDeadline) {
        throw new Error(`fx pid ${fxPid} did not exit within 10s for ${opts.scenario}`);
      }
      await Bun.sleep(2);
    }
    const elapsedMs = performance.now() - t0;
    exited = true;

    await s.waitForPane(() => s!.paneStatus().dead, 5_000);
    const exitCode = s.paneStatus().status;
    await Bun.sleep(50);
    const survivors = tracked.filter((t) => processExists(t.pid));
    const taggedSurvivors = findTaggedSurvivors(runTag);
    const termSaveWritten = existsSync(join(stateDir, "saved_main"));

    const rptPath = join(home, ".fx", "diagnostics", "last-shutdown.json");
    let reportTotalMs: number | null = null;
    let childrenStopMs: number | null = null;
    if (existsSync(rptPath)) {
      const rpt = JSON.parse(readFileSync(rptPath, "utf8")) as {
        total_ms?: number;
        stages?: Array<{ name: string; step_ms: number }>;
      };
      reportTotalMs = typeof rpt.total_ms === "number" ? rpt.total_ms : null;
      const cs = rpt.stages?.find((st) => st.name === "children_stop");
      childrenStopMs = typeof cs?.step_ms === "number" ? cs.step_ms : null;
    }

    let queuedPromptInHistory = false;
    let queuedPromptInJournal = false;
    let sessionResumable = false;
    try {
      const roots = rootSessionIds(home);
      if (opts.queuedPrompt) {
        const histPath = join(home, ".fx", "history.jsonl");
        if (existsSync(histPath)) queuedPromptInHistory = readFileSync(histPath, "utf8").includes(opts.queuedPrompt);
        if (roots.length >= 1) queuedPromptInJournal = savedText(home, roots[0]!).includes(opts.queuedPrompt);
      }
      if (roots.length >= 1) {
        const detail = await savedSession(home, roots[0]!);
        if (detail.id === roots[0]!) {
          if (opts.checkResumeAsk) {
            const resumed = await runFx(["ask", "--json", "--resume", roots[0]!, "continue"], {
              cwd: workspace,
              env,
              timeoutMs: TIMEOUT,
            });
            sessionResumable = resumed.code === 0 && JSON.parse(resumed.stdout).session_id === roots[0]!;
          } else {
            sessionResumable = true;
          }
        }
      }
    } catch {
      sessionResumable = false;
    }

    const traceTail = readTrace(tracePath).split("\n").slice(-20).join("\n");
    return {
      scenario: opts.scenario,
      runTag,
      preDelayMs: opts.preDelayMs,
      ctrlcGapMs: opts.ctrlcGapMs,
      sendMs,
      elapsedMs,
      reportTotalMs,
      childrenStopMs,
      exitCode,
      survivors,
      taggedSurvivors,
      termSaveWritten,
      queuedPromptInHistory,
      queuedPromptInJournal,
      sessionResumable,
      tracePath,
      traceTail,
    };
  } catch (err) {
    keepTraceOnFailure = true;
    throw new Error(`${String(err)} (trace kept at ${tracePath})`);
  } finally {
    gw?.stop();
    if (s) await s.kill();
    killSurvivorsByPidAndTag(tracked.map((t) => t.pid), runTag);
    if (home && !keepTraceOnFailure) cleanupIsolatedTestHome(home);
  }
}
