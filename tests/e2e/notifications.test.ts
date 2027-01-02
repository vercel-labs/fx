import { expect, test } from "bun:test";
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
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeShellRun,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
} from "./tmux-helpers";

const TIMEOUT = 30_000;
const COMMAND_APPROVAL_PROMPT = "Would you like to run the following command?";

function createNotificationRoot(
  sound = { turn_end: true, attention_required: true },
  settings: object = {},
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-notifications-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const profile = join(home, ".fx");
  mkdirSync(profile, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  chmodSync(profile, 0o700);
  const settingsPath = join(profile, "settings.json");
  writeFileSync(
    settingsPath,
    JSON.stringify({
      permission_mode: "ask",
      sound,
      ...settings,
    }),
    { mode: 0o600 },
  );
  chmodSync(settingsPath, 0o600);
  return { root, home, workspace: realpathSync(workspace) };
}

function notificationEnv(
  home: string,
  gateway: ReturnType<typeof startFakeGateway>,
  tracePath: string,
) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-notification-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    // Sound behavior under test: skip the harness-wide FX_SOUND=0 default so
    // the fixture settings and platform default stay authoritative.
    FX_SOUND: undefined,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "hooks,notifications",
    NO_COLOR: "1",
  };
}

async function waitForTrace(
  path: string,
  predicate: (trace: string) => boolean,
  timeoutMs = TIMEOUT,
) {
  const started = Date.now();
  while (Date.now() - started < timeoutMs) {
    const trace = existsSync(path) ? readFileSync(path, "utf8") : "";
    if (predicate(trace)) return trace;
    await Bun.sleep(50);
  }
  const trace = existsSync(path) ? readFileSync(path, "utf8") : "";
  throw new Error(`Timed out waiting for notification trace.\n${trace}`);
}

function bellCount(path: string) {
  if (!existsSync(path)) return 0;
  return [...readFileSync(path)].filter((byte) => byte === 0x07).length;
}

async function waitForBellCount(path: string, expected: number) {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    if (bellCount(path) === expected) return;
    await Bun.sleep(50);
  }
  throw new Error(
    `Timed out waiting for ${expected} terminal bell(s); received ${bellCount(path)}.`,
  );
}

function handlerStartCount(trace: string, lifecycleEvent: string) {
  return trace
    .split("\n")
    .filter((line) =>
      line.includes("[hooks] event=handler_start") &&
      line.includes(`lifecycle_event=${lifecycleEvent}`)
    )
    .length;
}

test.skipIf(!tmuxAvailable())(
  "/sound toggles both events immediately and persists the profile",
  async () => {
    const fixture = createNotificationRoot({
      turn_end: false,
      attention_required: false,
    });
    const gateway = startFakeGateway([
      fakeGatewayFinalText("NOTIFICATION_COMMAND_COMPLETE"),
    ]);
    const tracePath = join(fixture.root, "trace.log");
    const stderrPath = join(fixture.root, "stderr.log");
    const settingsPath = join(fixture.home, ".fx", "settings.json");
    writeFileSync(stderrPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway, tracePath),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/sound");
      await session.waitForText("sound: on", TIMEOUT);
      expect(await session.captureFullScrollback()).not.toContain(
        "saved to global settings",
      );

      let settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.sound).toEqual({
        turn_end: true,
        attention_required: true,
        max: false,
      });

      await session.sendText("/sound off");
      await session.waitForText("sound: off", TIMEOUT);
      settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.sound).toEqual({
        turn_end: false,
        attention_required: false,
        max: false,
      });

      // The status line says one value at a time: the new one takes the place of "sound: off".
      await session.sendText("/sound on");
      await session.waitForText("sound: on", TIMEOUT);
      settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      expect(settings.sound).toEqual({
        turn_end: true,
        attention_required: true,
        max: false,
      });

      await session.sendText("Finish this command-enabled notification fixture.");
      await session.waitForText("NOTIFICATION_COMMAND_COMPLETE", TIMEOUT);
      const trace = await waitForTrace(
        tracePath,
        (value) => handlerStartCount(value, "PostTurnEnd") === 1,
      );

      expect(handlerStartCount(trace, "PostTurnEnd")).toBe(1);
      expect(trace).toContain("handler=fx.sound.turn_end");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "notifications sound handler runs after a real interactive turn",
  async () => {
    const fixture = createNotificationRoot();
    const gateway = startFakeGateway([
      fakeGatewayFinalText("NOTIFICATION_TURN_COMPLETE"),
    ]);
    const tracePath = join(fixture.root, "trace.log");
    const stderrPath = join(fixture.root, "stderr.log");
    writeFileSync(stderrPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway, tracePath),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      await session.sendText("Finish this notification fixture.");
      await session.waitForText("NOTIFICATION_TURN_COMPLETE", TIMEOUT);
      const trace = await waitForTrace(
        tracePath,
        (value) => handlerStartCount(value, "PostTurnEnd") === 1,
      );

      expect(handlerStartCount(trace, "PostTurnEnd")).toBe(1);
      expect(trace).toContain("handler=fx.sound.turn_end");
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test(
  "fx ask keeps redirected stdout JSON, stderr, and notifications silent when sound is enabled",
  async () => {
    const fixture = createNotificationRoot();
    const gateway = startFakeGateway([
      fakeGatewayFinalText("NOTIFICATION_ASK_COMPLETE"),
    ]);
    const tracePath = join(fixture.root, "trace.log");
    try {
      const result = await runFx(
        ["ask", "--json", "--no-save", "Finish the ask notification fixture."],
        {
          cwd: fixture.workspace,
          env: {
            ...notificationEnv(fixture.home, gateway, tracePath),
            FX_TRACE_SCOPES: "hooks,notifications,agent",
          },
          timeoutMs: TIMEOUT,
        },
      );

      expect(result.code).toBe(0);
      expect(JSON.parse(result.stdout).output.trim()).toBe("NOTIFICATION_ASK_COMPLETE");
      expect(result.stderr).toBe("");
      expect(existsSync(tracePath)).toBe(true);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("[agent]");
      expect(trace).not.toContain("sound play");
      expect(trace).not.toContain("fx.sound.");
      expect(handlerStartCount(trace, "PostTurnEnd")).toBe(0);
    } finally {
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "fx ask stays silent on permission prompts and turn end even when sound is enabled",
  async () => {
    const fixture = createNotificationRoot();
    const marker = join(fixture.workspace, "ask-permission-marker.txt");
    const gateway = startFakeGateway([
      fakeShellRun("ask_permission_1", "touch ask-permission-marker.txt", {
        timeout_ms: 600_000,
      }),
      fakeGatewayFinalText("NOTIFICATION_ASK_PERMISSION_COMPLETE"),
    ]);
    const tracePath = join(fixture.root, "trace.log");
    const paneOutputPath = join(fixture.root, "pane-output.bin");
    writeFileSync(paneOutputPath, "");
    let session: TmuxSession | null = null;
    try {
      const fxCmd = `${shellQuote(FX_BIN)} ask --no-save "Try the prepared command."`;
      const script = `${fxCmd}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
      session = await TmuxSession.create({
        cmd: `/bin/sh -c ${shellQuote(script)}`,
        cwd: fixture.workspace,
        env: {
          ...notificationEnv(fixture.home, gateway, tracePath),
          FX_TRACE_SCOPES: "hooks,notifications,agent",
        },
        remainOnExit: true,
      });
      session.startPaneOutputCapture(paneOutputPath);
      await session.waitForText("Approve? [y/N]", TIMEOUT);
      expect(existsSync(marker)).toBe(false);
      await session.sendText("n");
      // The reply starts at the screen's top after the prompt,
      // so tmux's dead-pane line can scroll it off the pane.
      await session.waitForScrollbackText("NOTIFICATION_ASK_PERMISSION_COMPLETE", TIMEOUT);
      await session.waitForText("__FX_EXIT_0__", TIMEOUT);

      expect(existsSync(tracePath)).toBe(true);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("[agent]");
      expect(trace).not.toContain("sound play");
      expect(trace).not.toContain("fx.sound.");
      expect(handlerStartCount(trace, "AttentionRequired")).toBe(0);
      expect(handlerStartCount(trace, "PostTurnEnd")).toBe(0);
      expect(bellCount(paneOutputPath)).toBe(0);
      expect(existsSync(marker)).toBe(false);
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

test.skipIf(!tmuxAvailable())(
  "notifications sound handler runs once when a real permission blocks",
  async () => {
    // Keep direct interaction sounds off so the raw pane capture isolates the
    // attention-required transition.
    const fixture = createNotificationRoot({
      turn_end: false,
      attention_required: true,
    });
    const marker = join(fixture.workspace, "permission-marker.txt");
    const gateway = startFakeGateway([
      fakeShellRun("permission_1", "touch permission-marker.txt", {
        timeout_ms: 600_000,
      }),
      fakeGatewayFinalText("NOTIFICATION_PERMISSION_COMPLETE"),
    ]);
    const tracePath = join(fixture.root, "trace.log");
    const stderrPath = join(fixture.root, "stderr.log");
    const paneOutputPath = join(fixture.root, "pane-output.bin");
    writeFileSync(stderrPath, "");
    writeFileSync(paneOutputPath, "");
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: fixture.workspace,
        env: notificationEnv(fixture.home, gateway, tracePath),
        stderrPath,
      });
      await session.waitForComposer(TIMEOUT);
      session.startPaneOutputCapture(paneOutputPath);
      await session.sendText("Try the prepared command.");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      const waitingTrace = await waitForTrace(
        tracePath,
        (value) => handlerStartCount(value, "AttentionRequired") === 1,
      );

      expect(handlerStartCount(waitingTrace, "AttentionRequired")).toBe(1);
      expect(waitingTrace).toContain("handler=fx.sound.attention_required");
      expect(existsSync(marker)).toBe(false);
      await waitForBellCount(paneOutputPath, 1);
      await Bun.sleep(250);
      expect(bellCount(paneOutputPath)).toBe(1);

      await session.sendKeys("3");
      await session.waitForText("NOTIFICATION_PERMISSION_COMPLETE", TIMEOUT);
      expect(existsSync(marker)).toBe(false);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT,
);

// A model step that answers with text, or calls one tool.
function sseText(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function sseToolCalls(calls: Array<{ id: string; tool: string; input: object }>): Response {
  return fakeGatewaySse([
    ...calls.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: call.tool, input: call.input })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function messageSubagent(id: string, agent: string, message: string) {
  return { id, tool: "subagent", input: { request: { action: "message", agent, message } } };
}

function userTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) =>
    typeof message.content === "string"
      ? message.content
      : Array.isArray(message.content) ? message.content.map((part: any) => part?.text ?? "").join("") : "");
}

// Main's requests carry what the test typed, which always holds RUN_USER; a
// subagent's carry only its task.
const isMainRequest = (body: string) => userTexts(body).some((text) => text.includes("RUN_USER"));
const latestUserText = (body: string) => userTexts(body).at(-1) ?? "";

function traceLines(trace: string, needle: string): string[] {
  return trace.split("\n").filter((line) => line.includes(needle));
}

const TURN_END_SOUND = "sound play kind=turn_end";
const STATUS_DONE = "[program_status] report activity=settled settled=done";

async function waitForTraceText(trace: () => string, predicate: (value: string) => boolean) {
  const started = Date.now();
  while (Date.now() - started < TIMEOUT) {
    const value = trace();
    if (predicate(value)) return value;
    await Bun.sleep(50);
  }
  throw new Error(`Timed out waiting for notification trace.\n${trace()}`);
}

const STATUS_WORKING = "[program_status] report activity=working";

// Sends main one more prompt and waits for its turn's own sound: once the
// terminal hears the turn is working, it hears "done" and the sound plays,
// both in the same pass of the loop. Every cue owed before the prompt has
// played by then.
async function endOneMoreTurn(session: TmuxSession, trace: () => string): Promise<string> {
  const offset = trace().length;
  await session.sendText("RUN_USER again");
  await session.waitForReplyAndTurnEnd("MAIN_AGAIN", TIMEOUT);
  return waitForTraceText(trace, (value) => {
    const since = value.slice(offset);
    const working = since.indexOf(STATUS_WORKING);
    if (working < 0) return false;
    const turn = since.slice(working);
    return turn.includes(STATUS_DONE) && turn.includes(TURN_END_SOUND);
  });
}

// A reply the test holds back until it calls `release`.
function heldReply() {
  let release!: () => void;
  const promise = new Promise<void>((done) => (release = done));
  return { promise, release };
}

// Runs fx in the terminal with sound on, main and its subagents answered by
// `respond`, and the notification and program status traces kept.
async function withSubagentRun(
  respond: (body: string) => Response | Promise<Response>,
  run: (session: TmuxSession, trace: () => string, workspace: string) => Promise<void>,
  options: {
    permissionMode?: string;
    gateway?: Parameters<typeof startDynamicFakeGateway>[1];
    settings?: object;
    env?: Record<string, string>;
  } = {},
) {
  const fixture = createNotificationRoot(undefined, options.settings);
  const gateway = startDynamicFakeGateway(respond, options.gateway);
  const tracePath = join(fixture.root, "trace.log");
  const stderrPath = join(fixture.root, "stderr.log");
  writeFileSync(stderrPath, "");
  const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      cwd: fixture.workspace,
      env: {
        ...notificationEnv(fixture.home, gateway, tracePath),
        FX_PERMISSION_MODE: options.permissionMode ?? "full-access",
        FX_TRACE_SCOPES: "notifications,program_status",
        ...options.env,
      },
      stderrPath,
      width: 120,
      height: 40,
    });
    await session.waitForComposer(TIMEOUT);
    await run(session, trace, fixture.workspace);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  } finally {
    if (session) await session.kill();
    gateway.stop();
    rmSync(fixture.root, { recursive: true, force: true });
  }
}

const AGENT_LIST_HINT = "enter switch";

// The agent list's rows, by name, and whether each is the highlighted one.
function agentRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (row) rows.push({ name: (row[1] ?? row[2])!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

// Shows `agent` through the agent list: Ctrl+X opens it, each arrow moves the
// highlight one row, and Enter keeps the highlighted agent.
async function showAgent(session: TmuxSession, agent: string) {
  await session.sendKeys("C-x");
  await session.waitForText(AGENT_LIST_HINT, TIMEOUT);
  for (;;) {
    const before = await session.capturePaneEscapes();
    const rows = agentRows(before);
    const target = rows.findIndex((row) => row.name === agent);
    const selected = rows.findIndex((row) => row.selected);
    if (target === -1 || selected === -1) throw new Error(`the agent list has no row for ${agent}: ${JSON.stringify(rows)}`);
    if (target === selected) break;
    await session.sendKeys(target > selected ? "Down" : "Up");
    await session.waitForEscapes((pane) => pane !== before, TIMEOUT);
  }
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes(AGENT_LIST_HINT), TIMEOUT);
}

test.skipIf(!tmuxAvailable())(
  "viewing an idle subagent while another still works holds the turn-end sound and keeps the terminal working",
  async () => {
    const beta = heldReply();
    await withSubagentRun(async (body) => {
      if (!isMainRequest(body)) {
        if (userTexts(body).some((text) => text.includes("BETA_TASK"))) {
          await beta.promise;
          return sseText("beta_done", "BETA_DONE");
        }
        return sseText("alpha_done", "ALPHA_DONE");
      }
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("BETA_DONE")) return sseText(`main_beta_${body.length}`, "MAIN_SAW_BETA");
      if (latest.includes("ALPHA_DONE")) return sseText(`main_alpha_${body.length}`, "MAIN_SAW_ALPHA");
      if (!body.includes('"main_alpha"')) {
        return sseToolCalls([messageSubagent("main_alpha", "alpha", "ALPHA_TASK"), messageSubagent("main_beta", "beta", "BETA_TASK")]);
      }
      return sseText(`main_wait_${body.length}`, "MAIN_WAITING");
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_ALPHA", TIMEOUT);
      // Alpha is done and beta still works: the person looks at alpha.
      await showAgent(session, "alpha");
      beta.release();
      await session.waitForPane((pane) => !pane.includes("1 subagent working"), TIMEOUT);
      await waitForTraceText(trace, (value) => traceLines(value, TURN_END_SOUND).length >= 1);
      await showAgent(session, "main");
      const final = await endOneMoreTurn(session, trace);
      // One sound for the run with the subagents, one for the turn after it.
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
      // The terminal heard "done" only when beta's run ended, and after the next turn.
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a subagent that sends a message and finishes at once ends the run with one turn-end sound",
  async () => {
    let childSteps = 0;
    await withSubagentRun((body) => {
      if (!isMainRequest(body)) {
        childSteps += 1;
        if (childSteps === 1) return sseToolCalls([messageSubagent("child_note", "parent", "CHILD_NOTE")]);
        return sseText("child_done", "CHILD_DONE");
      }
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (!body.includes('"main_sub"')) return sseToolCalls([messageSubagent("main_sub", "worker", "WORK_TASK")]);
      return sseText(`main_reply_${body.length}`, `MAIN_REPLY_${body.length}`);
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await session.waitForPane((pane) => pane.includes("worker finished"), TIMEOUT);
      await waitForTraceText(trace, (value) => traceLines(value, TURN_END_SOUND).length >= 1);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      // One sound for the run with the subagent, one for the turn after it.
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
      // The terminal heard "done" once for each of them too.
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
    });
  },
  TIMEOUT * 4,
);

const PACER_DEFERRED = "[pacer] finish_deferred";
const PACER_FINISH = "[pacer] finish_fired";
const PACER_REVEAL = "[pacer] reveal";
const STATUS_SETTLED = "[program_status] report activity=settled";
const SUBAGENT_CLEARED = /\[program_status\] subagent report agent=\S+ activity=cleared/;

test.skipIf(!tmuxAvailable())(
  "viewing an idle subagent holds the turn-end sound and the terminal's done until its hidden instance has shown its reply",
  async () => {
    const alpha = heldReply();
    const mainPart1 = heldReply();
    const mainPart2 = heldReply();
    let mainAsked!: () => void;
    const mainAskedAgain = new Promise<void>((done) => (mainAsked = done));
    const longReply = `${"word ".repeat(400)}MAIN_SAW_ALPHA_END`;
    await withSubagentRun(async (body) => {
      if (!isMainRequest(body)) {
        await alpha.promise;
        return sseText("alpha_done", "ALPHA_DONE");
      }
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("ALPHA_DONE")) {
        mainAsked();
        const id = `main_alpha_${body.length}`;
        return new Response(new ReadableStream({
          async start(controller) {
            const enc = new TextEncoder();
            const send = (payload: unknown) =>
              controller.enqueue(enc.encode(`data: ${JSON.stringify(payload)}\n\n`));
            await mainPart1.promise;
            send({ type: "text-delta", id, delta: "MAIN_SAW_ALPHA_PART1 " });
            await mainPart2.promise;
            send({ type: "text-delta", id, delta: longReply });
            send({ type: "finish", finishReason: { unified: "stop", raw: "stop" } });
            controller.enqueue(enc.encode("data: [DONE]\n\n"));
            controller.close();
          },
        }), { headers: { "content-type": "text/event-stream", "cache-control": "no-cache" } });
      }
      if (!body.includes('"main_alpha"')) return sseToolCalls([messageSubagent("main_alpha", "alpha", "ALPHA_TASK")]);
      return sseText(`main_wait_${body.length}`, "MAIN_WAITING");
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await session.waitForReplyAndTurnEnd("MAIN_WAITING", TIMEOUT);
      alpha.release();
      await mainAskedAgain;
      await session.waitForPane((pane) => pane.includes("alpha finished"), TIMEOUT);
      // Alpha is done and main's reply is on its way: the person looks at alpha.
      await showAgent(session, "alpha");
      const offset = trace().length;
      mainPart1.release();
      const midStream = await waitForTraceText(trace, (value) => value.slice(offset).includes(PACER_REVEAL));
      // While the hidden instance is still streaming, neither cue fires.
      expect(midStream.slice(offset)).not.toContain(TURN_END_SOUND);
      expect(midStream.slice(offset)).not.toContain(STATUS_SETTLED);
      mainPart2.release();
      const ended = await waitForTraceText(trace, (value) => {
        const since = value.slice(offset);
        const deferredDone = !since.includes(PACER_DEFERRED) || since.includes(PACER_FINISH);
        return since.includes(TURN_END_SOUND) && since.includes(STATUS_SETTLED) && deferredDone;
      });
      const since = ended.slice(offset);
      // Every revealed chunk of main's reply (and its deferred finish, when the
      // worker's finish arrived before the pacer drained) lands before the run
      // counts as done.
      const lastReveal = since.lastIndexOf(PACER_REVEAL);
      expect(lastReveal).toBeGreaterThanOrEqual(0);
      expect(lastReveal).toBeLessThan(since.indexOf(TURN_END_SOUND));
      expect(lastReveal).toBeLessThan(since.indexOf(STATUS_SETTLED));
      if (since.includes(PACER_DEFERRED)) {
        expect(since.indexOf(PACER_FINISH)).toBeLessThan(since.indexOf(TURN_END_SOUND));
        expect(since.indexOf(PACER_FINISH)).toBeLessThan(since.indexOf(STATUS_SETTLED));
      }
      expect(traceLines(since, STATUS_SETTLED).every((line) => line.includes("settled=done"))).toBe(true);
      await showAgent(session, "main");
      await session.waitForText("MAIN_SAW_ALPHA_END", TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      // One sound for the run with the subagent, one for the turn after it.
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
    }, { env: { FX_TRACE_SCOPES: "notifications,program_status,pacer" } });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an instance that ends its turn while its subagent is on screen reports the turn's result to the terminal",
  async () => {
    const mainStep = heldReply();
    let mainAsked!: () => void;
    const mainWaits = new Promise<void>((done) => (mainAsked = done));
    await withSubagentRun(async (body) => {
      if (!isMainRequest(body)) return sseText("alpha_done", "ALPHA_DONE");
      if (body.includes("ALPHA_DONE")) return sseText(`main_alpha_${body.length}`, "MAIN_SAW_ALPHA");
      if (!body.includes('"main_alpha"')) return sseToolCalls([messageSubagent("main_alpha", "alpha", "ALPHA_TASK")]);
      // Main's turn still runs while the person moves to alpha.
      mainAsked();
      await mainStep.promise;
      return sseText(`main_done_${body.length}`, "MAIN_DONE");
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await mainWaits;
      // Alpha's own record clears once its turn has ended and been applied.
      await waitForTraceText(trace, (value) => SUBAGENT_CLEARED.test(value));
      await showAgent(session, "alpha");
      const offset = trace().length;
      mainStep.release();
      const ended = await waitForTraceText(trace, (value) => {
        const since = value.slice(offset);
        return since.includes(TURN_END_SOUND) && since.includes(STATUS_SETTLED);
      });
      const settled = traceLines(ended.slice(offset), STATUS_SETTLED);
      // Main's turn completed, so the terminal hears "done", not "idle".
      expect(settled).not.toEqual([]);
      expect(settled.every((line) => line.includes("settled=done"))).toBe(true);
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an instance whose turn fails while its subagent is on screen reports the error to the terminal",
  async () => {
    const mainStep = heldReply();
    let mainAsked!: () => void;
    const mainWaits = new Promise<void>((done) => (mainAsked = done));
    await withSubagentRun(async (body) => {
      if (!isMainRequest(body)) return sseText("alpha_done", "ALPHA_DONE");
      if (!body.includes('"main_alpha"')) return sseToolCalls([messageSubagent("main_alpha", "alpha", "ALPHA_TASK")]);
      // Main's turn still runs while the person moves to alpha. It then asks
      // for one more step, past its step limit, so the turn fails.
      mainAsked();
      await mainStep.promise;
      return sseToolCalls([{ id: `main_more_${body.length}`, tool: "shell", input: { request: { action: "run", command: "true" } } }]);
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await mainWaits;
      // Alpha's own record clears once its turn has ended and been applied.
      await waitForTraceText(trace, (value) => SUBAGENT_CLEARED.test(value));
      await showAgent(session, "alpha");
      const offset = trace().length;
      mainStep.release();
      const ended = await waitForTraceText(trace, (value) => value.slice(offset).includes(STATUS_SETTLED));
      const settled = traceLines(ended.slice(offset), STATUS_SETTLED);
      // Main's turn failed, so the terminal hears "error", not "idle".
      expect(settled).not.toEqual([]);
      expect(settled.every((line) => line.includes("settled=error"))).toBe(true);
    }, { env: { FX_MAX_AGENT_STEPS: "2" } });
  },
  TIMEOUT * 4,
);

// The safety reviewer's answer when it refuses the request, so no review completes.
function reviewerRefuses(): Response {
  return new Response(JSON.stringify({ error: { message: "unauthorized" } }), { status: 401, headers: { "content-type": "application/json" } });
}

test.skipIf(!tmuxAvailable())(
  "a subagent's approval that its parent answers plays no attention sound",
  async () => {
    let childAsked = false;
    await withSubagentRun((body) => {
      if (!isMainRequest(body)) {
        if (body.includes('"child_cmd"')) return sseText("child_done", "CHILD_DONE");
        childAsked = true;
        return sseToolCalls([{ id: "child_cmd", tool: "shell", input: { request: { action: "run", command: "curl -s -m 1 http://127.0.0.1:9/ || true" } } }]);
      }
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      // Main answers its subagent's approval itself.
      if (latest.includes("I wait for your approval")) {
        return sseToolCalls([{ id: `main_deny_${body.length}`, tool: "subagent", input: { request: { action: "deny", agent: "worker", message: "Not needed." } } }]);
      }
      if (!body.includes('"main_sub"')) return sseToolCalls([messageSubagent("main_sub", "worker", "WORK_TASK")]);
      return sseText(`main_reply_${body.length}`, `MAIN_REPLY_${body.length}`);
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await session.waitForPane((pane) => pane.includes("worker finished"), TIMEOUT);
      expect(childAsked).toBe(true);
      await waitForTraceText(trace, (value) => traceLines(value, TURN_END_SOUND).length >= 1);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      expect(traceLines(final, "sound play kind=attention_required")).toEqual([]);
      // One sound for the run with the subagent, one for the turn after it.
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
    }, {
      permissionMode: "auto",
      gateway: { classifierResponses: Array.from({ length: 8 }, () => () => reviewerRefuses()) },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a subagent's approval its parent leaves unanswered plays one attention sound once the parent's turn ends",
  async () => {
    await withSubagentRun((body) => {
      if (!isMainRequest(body)) {
        if (body.includes('"child_cmd"')) return sseText("child_done", "CHILD_DONE");
        return sseToolCalls([{ id: "child_cmd", tool: "shell", input: { request: { action: "run", command: "curl -s -m 1 http://127.0.0.1:9/ || true" } } }]);
      }
      // Main reads its subagent's approval request and answers in text only.
      if (latestUserText(body).includes("I wait for your approval")) return sseText(`main_note_${body.length}`, "MAIN_LEFT_IT");
      if (!body.includes('"main_sub"')) return sseToolCalls([messageSubagent("main_sub", "worker", "WORK_TASK")]);
      return sseText(`main_reply_${body.length}`, `MAIN_REPLY_${body.length}`);
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      await session.waitForReplyAndTurnEnd("MAIN_LEFT_IT", TIMEOUT);
      // Only the person can answer the approval now.
      const announced = await waitForTraceText(trace, (value) => traceLines(value, "sound play kind=attention_required").length >= 1);
      expect(traceLines(announced, "sound play kind=attention_required")).toHaveLength(1);
      // The turn took less than a second here, and the question waits that long
      // after the message that was sent.
      await session.waitForText("Subagent worker needs permission", TIMEOUT);
      expect(traceLines(trace(), "sound play kind=attention_required")).toHaveLength(1);
    }, {
      permissionMode: "auto",
      gateway: { classifierResponses: Array.from({ length: 8 }, () => () => reviewerRefuses()) },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a second approval its parent leaves unanswered plays its own attention sound",
  async () => {
    await withSubagentRun((body) => {
      if (!isMainRequest(body)) {
        if (body.includes('"child_second"')) return sseText("child_done", "CHILD_DONE");
        // Asked again at once, as soon as the person denies the first.
        if (body.includes('"child_first"')) {
          return sseToolCalls([{ id: "child_second", tool: "shell", input: { request: { action: "run", command: "curl -s -m 1 http://127.0.0.1:9/second || true" } } }]);
        }
        return sseToolCalls([{ id: "child_first", tool: "shell", input: { request: { action: "run", command: "curl -s -m 1 http://127.0.0.1:9/first || true" } } }]);
      }
      if (latestUserText(body).includes("I wait for your approval")) return sseText(`main_note_${body.length}`, `MAIN_LEFT_IT_${body.length}`);
      if (!body.includes('"main_sub"')) return sseToolCalls([messageSubagent("main_sub", "worker", "WORK_TASK")]);
      return sseText(`main_reply_${body.length}`, `MAIN_REPLY_${body.length}`);
    }, async (session, trace) => {
      const attention = (value: string) => traceLines(value, "sound play kind=attention_required").length;
      await session.sendText("RUN_USER go");
      await waitForTraceText(trace, (value) => attention(value) >= 1);
      // Until the question shows, Ctrl+X opens it instead of the agent list.
      await session.waitForText("Subagent worker needs permission", TIMEOUT);
      // The person denies the first on the subagent's screen.
      await showAgent(session, "worker");
      await session.waitForText(COMMAND_APPROVAL_PROMPT, TIMEOUT);
      await session.sendKeys("3");
      const final = await waitForTraceText(trace, (value) => attention(value) >= 2);
      expect(attention(final)).toBe(2);
    }, {
      permissionMode: "auto",
      gateway: { classifierResponses: Array.from({ length: 8 }, () => () => reviewerRefuses()) },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "confirming /permissions remember on a subagent's screen while its parent's run works plays no attention sound",
  async () => {
    const childEnd = heldReply();
    await withSubagentRun(async (body) => {
      if (!isMainRequest(body)) {
        if (body.includes('"child_cmd"')) {
          await childEnd.promise;
          return sseText("child_done", "CHILD_DONE");
        }
        return sseToolCalls([{ id: "child_cmd", tool: "shell", input: { request: { action: "run", command: "curl -s -m 1 http://127.0.0.1:9/ || true" } } }]);
      }
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("CHILD_DONE")) return sseText(`main_saw_${body.length}`, "MAIN_SAW_DONE");
      if (body.includes('"main_deny"')) return sseText(`main_denied_${body.length}`, "MAIN_DENIED");
      // Main answers its subagent's approval itself.
      if (latest.includes("I wait for your approval")) {
        return sseToolCalls([{ id: "main_deny", tool: "subagent", input: { request: { action: "deny", agent: "worker", message: "Not needed." } } }]);
      }
      if (!body.includes('"main_sub"')) return sseToolCalls([messageSubagent("main_sub", "worker", "WORK_TASK")]);
      return sseText(`main_reply_${body.length}`, `MAIN_REPLY_${body.length}`);
    }, async (session, trace) => {
      await session.sendText("RUN_USER go");
      // Main denied the approval and ended its turn; the run it started still works.
      await session.waitForReplyAndTurnEnd("MAIN_DENIED", TIMEOUT);
      await showAgent(session, "worker");
      await session.sendText('/permissions remember allow shell {"request":{"action":"run","command":"echo hi"}}');
      await session.waitForText("Remember allow for this saved session", TIMEOUT);
      await session.sendKeys("2");
      await session.waitForPane((pane) => !pane.includes("Remember allow for this saved session"), TIMEOUT);
      childEnd.release();
      await showAgent(session, "main");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_DONE", TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      expect(traceLines(final, "sound play kind=attention_required")).toEqual([]);
    }, {
      permissionMode: "auto",
      gateway: { classifierResponses: Array.from({ length: 8 }, () => () => reviewerRefuses()) },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "an active monitor holds turn-end sound across start and intermediate events, plays once when it finishes, and the next turn still plays",
  async () => {
    // Each step of the command waits for a file the test writes, so each
    // event starts a turn of its own once the turn before it has ended.
    const command = "while [ ! -e go1 ]; do sleep 0.1; done; echo tick-1; while [ ! -e go2 ]; do sleep 0.1; done; exit 0";
    await withSubagentRun((body) => {
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("exited with code 0")) return sseText(`main_end_${body.length}`, "MAIN_SAW_END");
      if (latest.includes("tick-1")) return sseText(`main_tick_${body.length}`, "MAIN_SAW_TICK");
      if (!body.includes('"main_watch"')) {
        return sseToolCalls([{ id: "main_watch", tool: "monitor", input: { action: "start", command, label: "steps" } }]);
      }
      return sseText(`main_watching_${body.length}`, "MAIN_WATCHING");
    }, async (session, trace, workspace) => {
      await session.sendText("RUN_USER watch");
      await session.waitForReplyAndTurnEnd("MAIN_WATCHING", TIMEOUT);
      // The active monitor keeps the run working: no early done status or turn-end sound.
      await waitForTraceText(trace, (value) => traceLines(value, STATUS_WORKING).length >= 1);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go1"), "");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_TICK", TIMEOUT);
      // Intermediate monitor event while the monitor still runs stays silent.
      await waitForTraceText(trace, (value) => traceLines(value, MONITOR_CUE_DROPPED).length >= 1);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go2"), "");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_END", TIMEOUT);
      await waitForTraceText(trace, (value) =>
        traceLines(value, STATUS_DONE).length >= 1 && traceLines(value, TURN_END_SOUND).length >= 1);
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toHaveLength(1);
      expect(traceLines(trace(), TURN_END_SOUND)).toHaveLength(1);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      // One cue when the monitor run finishes, plus one for the unrelated next turn.
      expect(traceLines(final, MONITOR_CUE_DROPPED)).toHaveLength(1);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
    }, {
      settings: { experimental: { monitor: true } },
      env: { FX_TEST_MONITOR_GAP_MS: "100" },
    });
  },
  TIMEOUT * 4,
);

const MONITOR_CUE_DROPPED = "turn-end cue dropped reason=monitor_running";

test.skipIf(!tmuxAvailable())(
  "a person's steering message joins a monitor event's turn without playing an early turn-end sound while the monitor runs",
  async () => {
    const command = "while [ ! -e go1 ]; do sleep 0.1; done; echo tick-1; while [ ! -e go2 ]; do sleep 0.1; done; exit 0";
    const tick = heldReply();
    let tickAsked = false;
    let steeredBody = "";
    await withSubagentRun(async (body) => {
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("USER_STEER")) {
        steeredBody = body;
        return sseText(`main_steer_${body.length}`, "MAIN_ANSWERED_STEER");
      }
      if (latest.includes("exited with code 0")) return sseText(`main_end_${body.length}`, "MAIN_SAW_END");
      if (latest.includes("tick-1")) {
        tickAsked = true;
        await tick.promise;
        return sseText(`main_tick_${body.length}`, "MAIN_SAW_TICK");
      }
      if (!body.includes('"main_watch"')) {
        return sseToolCalls([{ id: "main_watch", tool: "monitor", input: { action: "start", command, label: "steps" } }]);
      }
      return sseText(`main_watching_${body.length}`, "MAIN_WATCHING");
    }, async (session, trace, workspace) => {
      await session.sendText("RUN_USER watch");
      await session.waitForReplyAndTurnEnd("MAIN_WATCHING", TIMEOUT);
      await waitForTraceText(trace, (value) => traceLines(value, STATUS_WORKING).length >= 1);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go1"), "");
      await waitForTraceText(trace, () => tickAsked);
      // The person writes while the monitor event's turn waits for its reply.
      await session.sendText("USER_STEER what does the tick mean?");
      await waitForTraceText(trace, (value) =>
        traceLines(value, "event=steering_admission").some((line) => line.includes("targeted=true")));
      tick.release();
      await session.waitForReplyAndTurnEnd("MAIN_ANSWERED_STEER", TIMEOUT);
      // The message joined the monitor event's turn, not a turn of its own.
      expect(steeredBody).toContain("tick-1");
      expect(steeredBody).toContain("<user_steering>");
      // Steering makes the turn non-monitor-only (not dropped), yet the live
      // monitor still holds completion sound and settled status until it stops.
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go2"), "");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_END", TIMEOUT);
      await waitForTraceText(trace, (value) =>
        traceLines(value, STATUS_DONE).length >= 1 && traceLines(value, TURN_END_SOUND).length >= 1);
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toHaveLength(1);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      // One merged cue when the monitor finishes, plus one for the unrelated next turn.
      expect(traceLines(final, MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
    }, {
      settings: { experimental: { monitor: true } },
      env: { FX_TEST_MONITOR_GAP_MS: "100", FX_TRACE_SCOPES: "notifications,program_status,worker" },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a steered monitor event turn resumed after a hard stop holds turn-end sound while its new monitor runs, then plays once when that monitor finishes",
  async () => {
    // Each wait is bounded, since a SIGKILL leaves the first monitor's command running.
    const waitFor = (file: string) => `i=0; while [ ! -e ${file} ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done`;
    const first = `${waitFor("go1")}; echo tick-1; ${waitFor("go2")}; exit 0`;
    const second = `${waitFor("go3")}; exit 0`;
    const fixture = createNotificationRoot(undefined, { experimental: { monitor: true } });
    const tick = heldReply();
    let tickAsked = false;
    let resumed = false;
    let killed = false;
    let resumedBody = "";
    let session: TmuxSession | null = null;
    const gateway = startDynamicFakeGateway(async (body) => {
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("exited with code 0")) return sseText(`main_resumed_end_${body.length}`, "MAIN_RESUMED_WATCH_END");
      if (body.includes('"resumed_watch"')) return sseText(`main_resumed_${body.length}`, "MAIN_RESUMED_DONE");
      if (body.includes("USER_STEER")) {
        if (!resumed) {
          // The person's message joined the monitor event's turn: stop fx
          // before the reply, with no close and no save.
          process.kill(session!.processPid(), "SIGKILL");
          killed = true;
          return sseText(`main_never_${body.length}`, "NEVER_SEEN");
        }
        resumedBody = body;
        return sseToolCalls([{ id: "resumed_watch", tool: "monitor", input: { action: "start", command: second, label: "again" } }]);
      }
      if (latest.includes("tick-1")) {
        tickAsked = true;
        await tick.promise;
        return sseText(`main_tick_${body.length}`, "MAIN_SAW_TICK");
      }
      if (!body.includes('"main_watch"')) {
        return sseToolCalls([{ id: "main_watch", tool: "monitor", input: { action: "start", command: first, label: "steps" } }]);
      }
      return sseText(`main_watching_${body.length}`, "MAIN_WATCHING");
    });
    const firstTracePath = join(fixture.root, "trace-first.log");
    const resumedTracePath = join(fixture.root, "trace-resumed.log");
    const stderrPath = join(fixture.root, "stderr.log");
    const env = (tracePath: string) => ({
      ...notificationEnv(fixture.home, gateway, tracePath),
      FX_PERMISSION_MODE: "full-access",
      FX_TRACE_SCOPES: "notifications,program_status,worker",
      FX_TEST_MONITOR_GAP_MS: "100",
    });
    const readTrace = (path: string) => () => (existsSync(path) ? readFileSync(path, "utf8") : "");
    try {
      session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN), cwd: fixture.workspace, env: env(firstTracePath), remainOnExit: true, width: 120, height: 40,
      });
      await session.waitForComposer(TIMEOUT);
      const firstTrace = readTrace(firstTracePath);
      await session.sendText("RUN_USER watch");
      await session.waitForReplyAndTurnEnd("MAIN_WATCHING", TIMEOUT);
      expect(traceLines(firstTrace(), TURN_END_SOUND)).toEqual([]);
      expect(traceLines(firstTrace(), STATUS_DONE)).toEqual([]);
      writeFileSync(join(fixture.workspace, "go1"), "");
      await waitForTraceText(firstTrace, () => tickAsked);
      await session.sendText("USER_STEER what does the tick mean?");
      await waitForTraceText(firstTrace, (value) =>
        traceLines(value, "event=steering_admission").some((line) => line.includes("targeted=true")));
      tick.release();
      await waitForTraceText(firstTrace, () => killed);
      await session.waitForPane(() => session!.paneStatus().dead, TIMEOUT);
      await session.kill();

      // A reopen restarts saved monitors; this test covers only the monitor
      // the resumed turn starts, so the crashed one's record goes.
      rmSync(join(fixture.home, ".fx", "monitors"), { recursive: true, force: true });
      resumed = true;
      writeFileSync(stderrPath, "");
      session = await TmuxSession.create({
        cmd: `${shellQuote(FX_BIN)} --continue`, cwd: fixture.workspace, env: env(resumedTracePath), stderrPath, width: 120, height: 40,
      });
      const resumedTrace = readTrace(resumedTracePath);
      await session.waitForReplyAndTurnEnd("MAIN_RESUMED_DONE", TIMEOUT);
      // The resumed turn answers the monitor's event and the person's message.
      expect(resumedBody).toContain("tick-1");
      expect(resumedBody).toContain("USER_STEER");
      // The resumed turn started a live monitor, so completion sound and settled
      // status stay held until that monitor finishes.
      await waitForTraceText(resumedTrace, (value) => traceLines(value, STATUS_WORKING).length >= 1);
      expect(traceLines(resumedTrace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(resumedTrace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(resumedTrace(), TURN_END_SOUND)).toEqual([]);

      writeFileSync(join(fixture.workspace, "go3"), "");
      await session.waitForReplyAndTurnEnd("MAIN_RESUMED_WATCH_END", TIMEOUT);
      await waitForTraceText(resumedTrace, (value) =>
        traceLines(value, STATUS_DONE).length >= 1 && traceLines(value, TURN_END_SOUND).length >= 1);
      expect(traceLines(resumedTrace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(resumedTrace(), TURN_END_SOUND)).toHaveLength(1);

      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, resumedTrace);
      // One cue when the resumed run's monitor finishes, then one for the unrelated next turn.
      expect(traceLines(final, MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    } finally {
      for (const file of ["go2", "go3"]) writeFileSync(join(fixture.workspace, file), "");
      if (session) await session.kill();
      gateway.stop();
      rmSync(fixture.root, { recursive: true, force: true });
    }
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a monitor that ends while another runs holds turn-end sound until the last monitor finishes, and the next turn still plays",
  async () => {
    const alpha = "while [ ! -e go-alpha ]; do sleep 0.1; done; exit 3";
    const beta = "while [ ! -e go-beta ]; do sleep 0.1; done; exit 0";
    await withSubagentRun((body) => {
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("exited with code 3")) return sseText(`main_alpha_${body.length}`, "MAIN_SAW_ALPHA_END");
      if (latest.includes("exited with code 0")) return sseText(`main_beta_${body.length}`, "MAIN_SAW_BETA_END");
      if (!body.includes('"main_alpha"')) {
        return sseToolCalls([
          { id: "main_alpha", tool: "monitor", input: { action: "start", command: alpha, label: "alpha" } },
          { id: "main_beta", tool: "monitor", input: { action: "start", command: beta, label: "beta" } },
        ]);
      }
      return sseText(`main_watching_${body.length}`, "MAIN_WATCHING");
    }, async (session, trace, workspace) => {
      await session.sendText("RUN_USER watch");
      await session.waitForReplyAndTurnEnd("MAIN_WATCHING", TIMEOUT);
      await waitForTraceText(trace, (value) => traceLines(value, STATUS_WORKING).length >= 1);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go-alpha"), "");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_ALPHA_END", TIMEOUT);
      // Beta still runs, so alpha's last event ends its turn without a sound or settled status.
      await waitForTraceText(trace, (value) => traceLines(value, MONITOR_CUE_DROPPED).length >= 1);
      expect(traceLines(trace(), STATUS_DONE)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toEqual([]);
      writeFileSync(join(workspace, "go-beta"), "");
      await session.waitForReplyAndTurnEnd("MAIN_SAW_BETA_END", TIMEOUT);
      await waitForTraceText(trace, (value) =>
        traceLines(value, STATUS_DONE).length >= 1 && traceLines(value, TURN_END_SOUND).length >= 1);
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toHaveLength(1);
      expect(traceLines(trace(), TURN_END_SOUND)).toHaveLength(1);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      // One cue when all monitors finish, plus one for the unrelated next turn.
      expect(traceLines(final, MONITOR_CUE_DROPPED)).toHaveLength(1);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(2);
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(2);
    }, {
      settings: { experimental: { monitor: true } },
      env: { FX_TEST_MONITOR_GAP_MS: "100" },
    });
  },
  TIMEOUT * 4,
);

test.skipIf(!tmuxAvailable())(
  "a reminder-only monitor still plays turn-end sound on start, on reminder firing, and on the next turn",
  async () => {
    await withSubagentRun((body) => {
      const latest = latestUserText(body);
      if (latest.includes("RUN_USER again")) return sseText(`main_again_${body.length}`, "MAIN_AGAIN");
      if (latest.includes("REMINDER_PING")) return sseText(`main_ping_${body.length}`, "MAIN_SAW_REMINDER");
      if (!body.includes('"main_reminder"')) {
        return sseToolCalls([{
          id: "main_reminder",
          tool: "monitor",
          input: { action: "start", every: "1d", prompt: "REMINDER_PING", label: "daily" },
        }]);
      }
      return sseText(`main_rem_set_${body.length}`, "MAIN_REMINDER_SET");
    }, async (session, trace) => {
      await session.sendText("RUN_USER remind");
      await session.waitForReplyAndTurnEnd("MAIN_REMINDER_SET", TIMEOUT);
      // Reminder alone never holds turn-end sound or settled status.
      await waitForTraceText(trace, (value) =>
        traceLines(value, STATUS_DONE).length >= 1 && traceLines(value, TURN_END_SOUND).length >= 1);
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toHaveLength(1);

      // A reminder firing while the reminder stays active still plays its turn-end sound.
      await session.waitForReplyAndTurnEnd("MAIN_SAW_REMINDER", TIMEOUT);
      await waitForTraceText(trace, (value) =>
        traceLines(value, STATUS_DONE).length >= 2 && traceLines(value, TURN_END_SOUND).length >= 2);
      expect(traceLines(trace(), MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(trace(), TURN_END_SOUND)).toHaveLength(2);

      await session.sendText("/monitor stop mon-1");
      await session.waitForText("Monitor mon-1 stopped.", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const final = await endOneMoreTurn(session, trace);
      expect(traceLines(final, MONITOR_CUE_DROPPED)).toEqual([]);
      expect(traceLines(final, STATUS_DONE)).toHaveLength(3);
      expect(traceLines(final, TURN_END_SOUND)).toHaveLength(3);
    }, {
      settings: { experimental: { monitor: true } },
      env: { FX_TEST_MONITOR_EVERY_MS: "4000" },
    });
  },
  TIMEOUT * 4,
);
