import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { onlySessionId, sessionDir, storeRoot } from "./saved-sessions";
import { processAlive } from "./process-alive";
import { createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { stdoutFrames } from "./render-lab/tape";

// The shared tmux helper imports eval helpers; do not load repository dotenv files.
process.env.FX_E2E_DISABLE_DOTENV = "1";
const { FAKE_GATEWAY_MODEL, TmuxSession, shellQuote, fakeGatewaySse, startFakeGateway, tmuxAvailable,
  turnSettled,
  hasEmptyComposer,
} = await import("./tmux-helpers");

const { FX_BIN, cleanupIsolatedTestHome, createIsolatedTestHome, runFx } = await import("../evals/eval-helpers");
const TIMEOUT = 30_000;
// The hint row Ctrl+O shows at the bottom; it also says Ctrl+O is open.
const HINT = "esc close · pgup/pgdn scroll";
// Ctrl+O names a model without its provider: openai/gpt-5 reads gpt-5.
const MODEL = FAKE_GATEWAY_MODEL.slice(FAKE_GATEWAY_MODEL.lastIndexOf("/") + 1);

type Session = Awaited<ReturnType<typeof TmuxSession.create>>;

/// A gen ID in the AI Gateway's form: gen_ and 26 Crockford base-32 characters.
function genId(n: number): string {
  return `gen_01JC7P5XQ2M8VZ${String(n).padStart(12, "0")}`;
}

function finish(reason: "stop" | "tool-calls", input: number, output: number, gen: string) {
  return {
    type: "finish",
    finishReason: { unified: reason, raw: reason },
    usage: { inputTokens: { total: input }, outputTokens: { total: output } },
    providerMetadata: { gateway: { generationId: gen } },
  };
}

function textReply(text: string, input: number, output: number, gen: string): Response {
  return fakeGatewaySse([{ type: "text-delta", id: "answer_1", delta: text }, finish("stop", input, output, gen)]);
}

/// A reply AI Gateway routed to `slug`, as its finish names it.
function routedReply(text: string, slug: string, provider: string, gen: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 7 }, outputTokens: { total: 2 } },
      providerMetadata: { gateway: { generationId: gen, routing: { canonicalSlug: slug, finalProvider: provider } } },
    },
  ]);
}

/// The status line: the last row of the pane that holds text.
function statusLine(pane: string): string {
  return pane.split("\n").filter((row) => row.trim() !== "").at(-1) ?? "";
}

function shellStep(text: string, id: string, command: string, input: number, output: number, gen: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "tool-call", toolCallId: id, toolName: "shell", input: { request: { action: "run", command, yield_time_ms: 30_000 } } },
    finish("tool-calls", input, output, gen),
  ]);
}

/// A step that only calls a tool: no text before the call.
function toolOnlyStep(id: string, command: string, gen: string): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: "shell", input: { request: { action: "run", command } } },
    finish("tool-calls", 50, 6, gen),
  ]);
}

/// A reply whose provider sends no gen ID.
function anonymousReply(text: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 7 }, outputTokens: { total: 2 } } },
  ]);
}

/// A reply that streams `text` and then stays open until the client goes.
function stalledReply(text: string): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n`));
        timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
      },
      cancel() {
        clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

/// A reply that streams only reasoning and then stays open until the client
/// goes, so it shows no text.
function stalledReasoning(text: string): Response {
  const encoder = new TextEncoder();
  let timer: ReturnType<typeof setInterval> | undefined;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        for (const event of [
          { type: "reasoning-start", id: "reasoning_1" },
          { type: "reasoning-delta", id: "reasoning_1", delta: text },
        ]) controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
        timer = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
      },
      cancel() {
        clearInterval(timer);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

function serverError(): Response {
  return new Response(JSON.stringify({ error: { message: "upstream broke" } }), {
    status: 500,
    headers: { "content-type": "application/json" },
  });
}

function rateLimited(): Response {
  return new Response(JSON.stringify({ error: { message: "slow down" } }), {
    status: 429,
    headers: { "content-type": "application/json", "retry-after": "1" },
  });
}

function setup(
  responses: (Response | ((body: string) => Response | Promise<Response>))[],
  options: Parameters<typeof startFakeGateway>[1] = {},
) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-full-detail-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(home);
  mkdirSync(workspace);
  const gateway = startFakeGateway(responses, options);
  const env: Record<string, string | undefined> = {
    HOME: home,
    TERM: "xterm-256color",
    NO_COLOR: "1",
    AI_GATEWAY_API_KEY: "fake-full-detail-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_PERMISSION_MODE: "full-access",
    FX_SOUND: "0",
  };
  const cleanup = () => {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  };
  return { home, workspace, gateway, env, cleanup };
}

async function start(cmd: string, workspace: string, env: Record<string, string | undefined>, width = 120, height = 70): Promise<Session> {
  const session = await TmuxSession.create({ cmd, cwd: workspace, env, width, height, isolated: true });
  await session.waitForComposer(TIMEOUT);
  return session;
}

async function ask(session: Session, prompt: string, answer: string) {
  await session.sendText(prompt);
  await session.waitForPane((pane) => pane.includes(answer) && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
}

/// Opens Ctrl+O and returns its rows; the hint is the last one.
async function fullDetail(session: Session): Promise<string[]> {
  await session.sendHexBytes(["0f"]);
  await session.waitForText("esc close", TIMEOUT);
  const pane = await session.capturePane();
  return pane.split("\n").map((row) => row.trimEnd());
}

/// The index of the first row at or after `from` that contains every part.
function rowOf(rows: string[], from: number, ...parts: string[]): number {
  for (let index = from; index < rows.length; index += 1) {
    if (parts.every((part) => rows[index].includes(part))) return index;
  }
  return -1;
}

/// Each part must be on a row below the one before it.
function expectInOrder(rows: string[], steps: string[][]) {
  let at = -1;
  for (const parts of steps) {
    const next = rowOf(rows, at + 1, ...parts);
    if (next < 0) throw new Error(`no row with ${JSON.stringify(parts)} after row ${at}:\n${rows.join("\n")}`);
    at = next;
  }
}

/// The rows of a turn's calls, its kept text, and its end, in order, with
/// their times left out.
function turnEndRows(rows: string[]): string[] {
  return rows
    .filter((row) => / · (retrying \(try|recovered on try)|Error · |KEPT_BLOCKED_PART|▪ Cancelled/.test(row))
    .map((row) => row.replace(/\d\d:\d\d:\d\d/, "T").trim());
}

/// No block headers, rails, tree marks or group lines anywhere. A mark opens
/// only a tool's own line, at the left edge.
function expectNoClutter(rows: string[]) {
  const text = rows.join("\n");
  for (const row of rows) {
    expect(row).not.toMatch(/· (Prompt|Response|Tool|Usage|Notice|Task|Issue)$/);
    expect(row.trimStart()).not.toMatch(/^[│├└]/);
    expect(row).not.toMatch(/^\s*● \d+ tool calls?\b/);
    if (row.trimStart().startsWith("●")) expect(row).toMatch(/^● \S/);
  }
  expect(text).toContain(HINT);
  expect(text).not.toContain("full detail · ctrl+o close");
}

/// The seconds of the day a `[Mon D ]HH:MM:SS` time row shows.
function secondsOf(row: string): number {
  const match = row.match(/(\d{2}):(\d{2}):(\d{2})\s*$/);
  if (!match) throw new Error(`no time in ${JSON.stringify(row)}`);
  return Number(match[1]) * 3600 + Number(match[2]) * 60 + Number(match[3]);
}

/// The time row under each prompt, in order.
function promptTimes(rows: string[]): string[] {
  return rows.flatMap((row, index) => (row.startsWith("┃ ") && index + 1 < rows.length ? [rows[index + 1]!] : []));
}

/// Two prompts, the first with a tool step: everything for each in order.
function expectTwoTurns(rows: string[]) {
  expectNoClutter(rows);
  const first = rowOf(rows, 0, "┃ List the folder");
  expect(first).toBeGreaterThanOrEqual(0);
  // The time the prompt was sent, on the row under it.
  expect(rows[first + 1]).toMatch(/^\s+([A-Z][a-z]{2} \d{1,2} )?\d{2}:\d{2}:\d{2}$/);
  expectInOrder(rows, [
    ["┃ List the folder"],
    ["Checking the folder."],
    [MODEL, "in 120", "out 18", genId(1)],
    ["Ran", "printf 'alpha\\nbeta\\n'"],
    ["alpha"],
    ["beta"],
    ["Done: two lines."],
    [MODEL, "in 210", "out 9", genId(2)],
    ["Turn ·"],
    ["┃ And once more?"],
    ["Second answer."],
    [MODEL, "in 260", "out 5", genId(3)],
    ["Turn ·"],
  ]);
  // No gen ID shows anywhere else, such as pinned at the top.
  for (const n of [1, 2, 3]) expect(rows.filter((row) => row.includes(genId(n)))).toHaveLength(1);
}

describe("Ctrl+O full detail", () => {
  test.skipIf(!tmuxAvailable())("each prompt shows its own tools, responses, tokens, times and gen IDs in order, live and after a resume", async () => {
    const env = setup([
      shellStep("Checking the folder.", "run_1", "printf 'alpha\\nbeta\\n'", 120, 18, genId(1)),
      textReply("Done: two lines.", 210, 9, genId(2)),
      textReply("Second answer.", 260, 5, genId(3)),
    ]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "List the folder", "Done: two lines.");
      await ask(session, "And once more?", "Second answer.");
      const live = await fullDetail(session);
      expectTwoTurns(live);

      // The same details, in the same places, after quitting and resuming,
      // and each prompt keeps the time it was sent.
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      const resumed = await fullDetail(session);
      expectTwoTurns(resumed);
      const [liveTimes, resumedTimes] = [promptTimes(live), promptTimes(resumed)];
      expect(resumedTimes).toHaveLength(liveTimes.length);
      for (const [index, row] of resumedTimes.entries()) {
        expect(Math.abs(secondsOf(row) - secondsOf(liveTimes[index]!))).toBeLessThanOrEqual(2);
      }
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a turn fx was stopped in keeps its prompt's time and its calls after a resume", async () => {
    let opened = false;
    const env = setup([
      shellStep("Checking the folder.", "run_1", "printf 'alpha\\nbeta\\n'", 120, 18, genId(4)),
      () => {
        opened = true;
        return new Promise<Response>(() => {});
      },
    ]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Stop me midway");
      await session.waitForPane(() => opened, TIMEOUT);
      const live = await fullDetail(session);
      await session.kill();
      // The resume comes well after the prompt, so its time can't pass for it.
      await Bun.sleep(3_000);
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      const resumed = await fullDetail(session);
      expectInOrder(resumed, [["┃ Stop me midway"], ["Checking the folder."], [MODEL, "in 120", "out 18", genId(4)], ["Ran", "printf"]]);
      const [sent, shown] = [promptTimes(live)[0]!, promptTimes(resumed)[0]!];
      expect(Math.abs(secondsOf(shown) - secondsOf(sent))).toBeLessThanOrEqual(2);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a failed model call fx sends again shows as retrying in the order it happened, with its details", async () => {
    const env = setup([rateLimited(), textReply("Recovered answer.", 90, 4, genId(7))]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Try the flaky route", "Recovered answer.");
      const rows = await fullDetail(session);
      expectNoClutter(rows);
      // The status row's words, and the failure's kind after the model.
      expectInOrder(rows, [
        ["┃ Try the flaky route"],
        ["Rate limited · retrying (try 2)"],
        ["gateway", MODEL, "rate limited"],
        ["Recovered answer."],
        [MODEL, "in 90", "out 4", "recovered on try 2", genId(7)],
        ["Turn ·"],
      ]);
      // fx sent it again on its own, so the failure is no final error.
      expect(rows.some((row) => row.includes("Error ·"))).toBe(false);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a blocked reply and a cut-off reply show as tries fx sent again, and only the call that answered recovered, live and after a resume", async () => {
    const blocked = fakeGatewaySse([{ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } }]);
    // Some text, then the stream ends without its finish.
    const cutOff = fakeGatewaySse([{ type: "text-delta", id: "answer_1", delta: "CUT_OFF_PART" }]);
    const env = setup([blocked, cutOff, textReply("Recovered answer.", 90, 4, genId(9))]);
    // The rows each call shows: its failure and next try, where it went,
    // or the try that worked.
    const callRows = (rows: string[]) =>
      rows.filter((row) => / · (retrying \(try|recovered on try)|Error · |^ {4}gateway · /.test(row)).map((row) => row.replace(/\d\d:\d\d:\d\d/, "T"));
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Try the blocked route", "Recovered answer.");
      const live = await fullDetail(session);
      expectNoClutter(live);
      expectInOrder(live, [
        ["┃ Try the blocked route"],
        ["Blocked by the content filter · retrying (try 2)"],
        [`    gateway · ${MODEL} · content filter`],
        ["Response ended early · retrying (try 3)"],
        [`    gateway · ${MODEL} · interrupted`],
        ["Recovered answer."],
        [MODEL, "in 90", "out 4", "recovered on try 3", genId(9)],
        ["Turn ·"],
      ]);
      expect(live.filter((row) => row.includes("recovered on try"))).toHaveLength(1);
      // A call with no gen ID leaves it out.
      expect(live.filter((row) => row.includes("gen ID"))).toEqual([]);
      expect(live.some((row) => row.includes("Error ·"))).toBe(false);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      expect(callRows(await fullDetail(session))).toEqual(callRows(live));
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a failed call keeps its retry row after fx is killed with that retry on the wire", async () => {
    let retrySent = false;
    const unavailable = new Response(JSON.stringify({ error: { message: "upstream busy" } }), {
      status: 503,
      headers: { "content-type": "application/json", "retry-after": "1" },
    });
    const env = setup([
      unavailable,
      () => {
        retrySent = true;
        return new Promise<Response>(() => {});
      },
      textReply("Answered after the crash.", 40, 3, genId(10)),
    ]);
    const retryRow = /^  \d\d:\d\d:\d\d · Gateway error · retrying \(try 2\)$/;
    const hintRow = `    gateway · ${MODEL} · unavailable · server asked to wait 1 s`;
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Retry, then die");
      await session.waitForText("retrying (try 2)", TIMEOUT);
      const deadline = Date.now() + TIMEOUT;
      while (!retrySent && Date.now() < deadline) await Bun.sleep(25);
      expect(retrySent).toBe(true);
      // Live, while try 2 is on the wire.
      const live = await fullDetail(session);
      const liveRetry = live.filter((row) => retryRow.test(row));
      expect(liveRetry).toHaveLength(1);
      expect(live.filter((row) => row === hintRow)).toHaveLength(1);
      process.kill(session.processPid(), "SIGKILL");
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      await session.waitForPane((pane) => pane.includes("Answered after the crash.") && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
      const resumed = await fullDetail(session);
      // The same row, at the same time, and the resumed try that answered.
      expect(resumed.filter((row) => retryRow.test(row))).toEqual(liveRetry);
      expect(resumed.filter((row) => row === hintRow)).toHaveLength(1);
      expect(resumed.some((row) => row.includes("Error ·"))).toBe(false);
      expectInOrder(resumed, [["┃ Retry, then die"], ["Gateway error · retrying (try 2)"], ["Answered after the crash."], [MODEL, "recovered on try 3", genId(10)]]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a message sent while a rate-limited request waits goes with that request's next try, after its wait", async () => {
    const limited = new Response(JSON.stringify({ error: { code: "rate_limit_exceeded", message: "slow down" } }), {
      status: 429,
      headers: { "content-type": "application/json", "retry-after": "3" },
    });
    const env = setup([limited, textReply("Answered with the message.", 90, 4, genId(12))]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Try the limited route");
      await session.waitForText("Rate limited · retrying in", TIMEOUT);
      await session.sendText("STEER_DURING_WAIT");
      await session.waitForPane((pane) => pane.includes("Answered with the message.") && hasEmptyComposer(pane) && turnSettled(pane), TIMEOUT);
      // One wait, one resend: the message went with fx's own try 2, after
      // the gateway's wait, not as a new request at once.
      expect(env.gateway.requests).toHaveLength(2);
      expect(env.gateway.requests[0]!.body).not.toContain("STEER_DURING_WAIT");
      expect(env.gateway.requests[1]!.body.split("STEER_DURING_WAIT")).toHaveLength(2);
      const rows = await fullDetail(session);
      expectInOrder(rows, [
        ["┃ Try the limited route"],
        ["Rate limited · retrying (try 2)"],
        ["Answered with the message."],
        [MODEL, "recovered on try 2", genId(12)],
      ]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("Esc in a retry's wait shows the failed call as an error above the turn's end, live and after a resume", async () => {
    const unavailable = new Response(JSON.stringify({ error: { message: "upstream busy" } }), {
      status: 503,
      headers: { "content-type": "application/json", "retry-after": "20" },
    });
    const env = setup([unavailable, textReply("must not send", 1, 1, genId(11))]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Wait, then stop");
      await session.waitForText("retrying in", TIMEOUT);
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText("▪ Cancelled", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      // The person stopped a wait for the gateway, not fx's work, so the
      // turn's end asks nothing.
      const screen = await session.captureFullScrollback();
      expect(screen).not.toContain("What can fx do differently?");
      const live = await fullDetail(session);
      expectInOrder(live, [["┃ Wait, then stop"], ["Error ·", "unavailable"], ["▪ Cancelled"]]);
      expect(live.some((row) => row.includes("retrying (try"))).toBe(false);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      await session.waitForText("▪ Cancelled", TIMEOUT);
      expect(await session.captureFullScrollback()).not.toContain("What can fx do differently?");
      expect(turnEndRows(await fullDetail(session))).toEqual(turnEndRows(live));
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("Esc after a retry started answering asks what fx can do differently, live and after a resume", async () => {
    const limited = new Response(JSON.stringify({ error: { code: "rate_limit_exceeded", message: "slow down" } }), {
      status: 429,
      headers: { "content-type": "application/json", "retry-after": "1" },
    });
    // The resend answers with reasoning only, so it shows no text, and then
    // waits: the model is working when the person stops it.
    const env = setup([limited, () => stalledReasoning("THINKING_ABOUT_IT")]);
    const cancelRows = (screen: string) => screen.split("\n").filter((row) => row.includes("▪ Cancelled")).map((row) => row.trim());
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Retry, then think");
      await session.waitForText("Rate limited · retrying in", TIMEOUT);
      // The resend's first event clears the retry status.
      await session.waitForPane((pane) => env.gateway.requests.length === 2 && !pane.includes("Rate limited"), TIMEOUT);
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText("▪ Cancelled", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const live = cancelRows(await session.captureFullScrollback());
      expect(live).toEqual(["▪ Cancelled · What can fx do differently?"]);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      await session.waitForText("▪ Cancelled", TIMEOUT);
      expect(cancelRows(await session.captureFullScrollback())).toEqual(live);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a blocked reply that kept its text shows under that text and above the turn's end, live and after a resume", async () => {
    const blocked = () =>
      fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: "KEPT_BLOCKED_PART" },
        { type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } },
      ]);
    const env = setup([blocked(), blocked(), blocked(), blocked()]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Block me four times");
      await session.waitForText("press Esc and rephrase", TIMEOUT);
      // At fx's question, one Esc ends the turn.
      await session.sendKeys("Escape");
      await session.waitForText("▪ Cancelled", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      const live = await fullDetail(session);
      expectInOrder(live, [
        ["┃ Block me four times"],
        ["Blocked by the content filter · retrying (try 4)"],
        ["KEPT_BLOCKED_PART"],
        ["Error ·", "content filter"],
        ["▪ Cancelled"],
      ]);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      expect(turnEndRows(await fullDetail(session))).toEqual(turnEndRows(live));
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a warning that a command writes after a stopped turn shows below that turn's end", async () => {
    const unavailable = new Response(JSON.stringify({ error: { message: "upstream busy" } }), {
      status: 503,
      headers: { "content-type": "application/json", "retry-after": "20" },
    });
    const env = setup([unavailable]);
    // A skill with an empty name: `/skills` skips it with a warning that
    // shows only in Ctrl+O.
    const skill = join(env.workspace, ".fx", "skills", "broken-skill");
    mkdirSync(skill, { recursive: true });
    writeFileSync(join(skill, "SKILL.md"), "---\nname: \"\"\n---\nbody\n");
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Wait, then stop");
      await session.waitForText("retrying in", TIMEOUT);
      await session.sendInterruptEscapePair(TIMEOUT);
      await session.waitForText("▪ Cancelled", TIMEOUT);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/skills");
      await session.waitForText(/^skills\s/m, TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
      const live = await fullDetail(session);
      // The stopped turn's failed call stays above its end; the command's
      // warning came after the turn, so it shows after it.
      expectInOrder(live, [["┃ Wait, then stop"], ["Error ·", "unavailable"], ["▪ Cancelled"], ["skill discovery warning"]]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a call with no gen ID leaves it out, and a step with only tools shows its call line alone before them", async () => {
    const env = setup([toolOnlyStep("run_1", "printf quiet", genId(5)), anonymousReply("Answered without an ID.")]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Run it quietly", "Answered without an ID.");
      const rows = await fullDetail(session);
      expectNoClutter(rows);
      expectInOrder(rows, [
        ["┃ Run it quietly"],
        [MODEL, "in 50", "out 6", genId(5)],
        ["Ran", "printf quiet"],
        ["Answered without an ID."],
        [MODEL, "in 7", "out 2"],
        ["Turn ·"],
      ]);
      // The call line ends at its tokens: nothing stands for the missing ID.
      expect(rows.filter((row) => row.includes(MODEL) && row.includes("in 7"))).toHaveLength(1);
      expect(rows.find((row) => row.includes(MODEL) && row.includes("in 7"))).toMatch(/ · out 2$/);
      expect(rows.filter((row) => row.includes("gen ID"))).toEqual([]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a detail row cut before a word too long for any row ends at its last word", async () => {
    const env = setup([textReply("Answered with an ID.", 7, 2, genId(11))]);
    const tapePath = join(env.home, "detail.fxtape");
    let session: Session | undefined;
    try {
      // With color the detail rows are gray, so fx writes their spaces too;
      // without it, a space at a row's end is never written on any build.
      session = await start(shellQuote(FX_BIN), env.workspace, { ...env.env, NO_COLOR: undefined, FX_RECORD: tapePath });
      await ask(session, "Answer with an ID", "Answered with an ID.");
      // At 12 columns a detail row has 8 columns after its 4-column indent.
      // The call line's "out 2 · " fills them, and its gen ID is longer than
      // any row, so the row must end at the "·", not in the space before the
      // long word.
      await session.resizeWindow(12, 70);
      await session.sendHexBytes(["0f"]);
      await session.waitForPane((pane) => pane.includes("out 2 ·") && pane.includes("gen_01JC"), TIMEOUT);
      await session.sendHexBytes(["1b"]);
      await session.resizeWindow(120, 70);
      await session.waitForComposer(TIMEOUT);
      await session.sendText("/quit");
      expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

      // The tape is whole only after fx exits. fx draws the row from its
      // indent, with spaces or a move to column 5, and each time the byte
      // after "out 2 ·" starts an escape, not a space.
      const drawn = Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)).toString();
      const after = [...drawn.matchAll(/(?: {4}|\x1b\[\d+;5H)out 2 ·(.)/gs)].map((match) => match[1]);
      expect(after.length).toBeGreaterThan(0);
      expect(after.filter((next) => next !== "\x1b")).toEqual([]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a server error then a success shows each attempt in order", async () => {
    const env = setup([serverError(), textReply("Second try worked.", 30, 3, genId(8))]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Try the broken route", "Second try worked.");
      const rows = await fullDetail(session);
      expectNoClutter(rows);
      expectInOrder(rows, [["┃ Try the broken route"], ["Gateway error · retrying (try 2)"], ["gateway", MODEL], ["Second try worked."], [MODEL, "in 30", "out 3", "recovered on try 2", genId(8)]]);
      expect(rows.some((row) => row.includes("Error ·"))).toBe(false);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a reply to an AI Gateway alias names the model it was routed to, live and after a resume, and /new forgets it", async () => {
    const env = setup([
      routedReply("Routed to GPT.", "openai/gpt-5", "openai", genId(21)),
      routedReply("Routed to Sonnet.", "anthropic/claude-sonnet-4.5", "anthropic", genId(22)),
      routedReply("Routed again.", "openai/gpt-5", "openai", genId(23)),
    ], { models: [{ id: "router/coding", type: "router", tags: ["tool-use"] }] });
    const routerEnv = { ...env.env, FX_MODEL: "router/coding" };
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, routerEnv);
      expect(statusLine(await session.capturePane())).not.toContain("→");
      await ask(session, "Route the first", "Routed to GPT.");
      await session.waitForPane((pane) => statusLine(pane).includes("coding → gpt-5"), TIMEOUT);
      // The router moves to another model: the status line follows the latest turn.
      await ask(session, "Route the second", "Routed to Sonnet.");
      await session.waitForPane((pane) => statusLine(pane).includes("coding → sonnet 4.5"), TIMEOUT);
      const routed = [["coding → gpt-5 via openai", genId(21)], ["coding → claude-sonnet-4.5 via anthropic", genId(22)]];
      expectInOrder(await fullDetail(session), routed);

      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, routerEnv);
      expectInOrder(await fullDetail(session), routed);
      await session.sendHexBytes(["1b"]);
      await session.waitForComposer(TIMEOUT);
      await ask(session, "Route once more", "Routed again.");
      await session.waitForPane((pane) => statusLine(pane).includes("coding → gpt-5"), TIMEOUT);
      // A new session has no reply yet, so it names no routed model.
      await session.sendText("/new");
      await session.waitForPane((pane) => !pane.includes("Routed again.") && /\bcoding\b/.test(statusLine(pane)) && !statusLine(pane).includes("→"), TIMEOUT);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a switch to a configured provider with the same model id drops AI Gateway's routed model", async () => {
    const env = setup(
      [routedReply("Routed to GPT.", "openai/gpt-5", "openai", genId(24))],
      { models: [{ id: "router/coding", type: "router", tags: ["tool-use"] }] },
    );
    // A configured provider that serves the same model id; the switch sends it no request.
    const proxy = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("unexpected request", { status: 500 }) });
    mkdirSync(join(env.home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(join(env.home, ".fx", "settings.json"), JSON.stringify({
      providers: {
        myproxy: {
          protocol: "openai-chat-completions",
          base_url: `http://127.0.0.1:${proxy.port}/v1`,
          auth: { type: "none" },
          model_metadata: { "router/coding": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
        },
      },
      models: { myproxy: "router/coding" },
    }));
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, { ...env.env, FX_MODEL: "router/coding" });
      await ask(session, "Route it", "Routed to GPT.");
      await session.waitForPane((pane) => statusLine(pane).includes("coding → gpt-5"), TIMEOUT);
      await session.sendText("/provider myproxy");
      await session.waitForPane((pane) => /\bcoding\b/.test(statusLine(pane)) && !statusLine(pane).includes("→"), TIMEOUT);
    } finally {
      await session?.kill();
      proxy.stop(true);
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("Ctrl+O draws no arrow to a routed model that reads as the model itself or as nothing", async () => {
    const env = setup([
      routedReply("Routed to the same name.", "openai/gpt-5", "openai", genId(25)),
      routedReply("Routed to no name.", "openai/", "openai", genId(26)),
    ], { models: [{ id: "vmc/gpt-5", type: "virtual", tags: ["tool-use"] }, { id: "vmc/team-alias", type: "virtual", tags: ["tool-use"] }] });
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, { ...env.env, FX_MODEL: "vmc/gpt-5" });
      await ask(session, "Route to the same name", "Routed to the same name.");
      await session.sendText("/model vmc/team-alias");
      await session.waitForPane((pane) => statusLine(pane).includes("team-alias"), TIMEOUT);
      await ask(session, "Route to no name", "Routed to no name.");
      const rows = await fullDetail(session);
      expectInOrder(rows, [["gpt-5 via openai", genId(25)], ["team-alias via openai", genId(26)]]);
      expect(rows.filter((row) => row.includes("→"))).toEqual([]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a call stopped with Esc shows as cancelled after the text it wrote, live and after a resume", async () => {
    // A whole paragraph, so it shows before the stop.
    const env = setup([stalledReply("PARTIAL_ANSWER_BEFORE_ESC\n\n")]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await session.sendText("Start and stop");
      await session.waitForText("PARTIAL_ANSWER_BEFORE_ESC", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForText("esc again to interrupt", TIMEOUT);
      await session.sendKeys("Escape");
      await session.waitForText("Cancelled", TIMEOUT);
      const order = [["┃ Start and stop"], ["PARTIAL_ANSWER_BEFORE_ESC"], [MODEL, "cancelled"]];
      expectInOrder(await fullDetail(session), order);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      expectInOrder(await fullDetail(session), order);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  for (const width of [48, 200]) {
    test.skipIf(!tmuxAvailable())(`at ${width} columns every line wraps without rails and keeps its gen ID`, async () => {
      const env = setup([
        shellStep("Checking the folder.", "run_1", "printf 'alpha\\nbeta\\n'", 120, 18, genId(1)),
        textReply("Done: two lines.", 210, 9, genId(2)),
      ]);
      let session: Session | undefined;
      try {
        session = await start(shellQuote(FX_BIN), env.workspace, env.env, width);
        await ask(session, "List the folder", "Done: two lines.");
        const rows = await fullDetail(session);
        expectNoClutter(rows);
        for (const row of rows) expect([...row].length).toBeLessThanOrEqual(width);
        expectInOrder(rows, [["┃ List the folder"], ["Checking the folder."], [genId(1)], ["Ran"], ["alpha"], ["Done: two lines."], [genId(2)]]);
      } finally {
        await session?.kill();
        env.cleanup();
      }
    }, 120_000);
  }

  test.skipIf(!tmuxAvailable())("a turn's Ctrl+O rows at 100 columns match the approved layout exactly", async () => {
    const env = setup([
      shellStep("Checking the folder.", "run_1", "printf 'alpha\\nbeta\\n'", 120, 18, genId(1)),
      textReply("Done: two lines.", 210, 9, genId(2)),
    ]);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env, 100);
      await ask(session, "List the folder", "Done: two lines.");
      const rows = await fullDetail(session);
      const first = rows.findIndex((row) => row.startsWith("┃ List the folder"));
      const last = rows.findIndex((row) => row.startsWith("  Turn · "));
      expect(first, rows.join("\n")).toBeGreaterThanOrEqual(0);
      expect(last, rows.join("\n")).toBeGreaterThan(first);
      // Below the turn's totals only blank rows, then the hint.
      const hint = rows.indexOf("  esc close · pgup/pgdn scroll");
      expect(hint, rows.join("\n")).toBeGreaterThan(last);
      expect(rows.slice(last + 1, hint).every((row) => row.trim() === "")).toBe(true);
      // Times and durations change from run to run; everything else is exact.
      const normalized = rows.slice(first, last + 1).map((row) =>
        row
          .replace(/\b[A-Z][a-z]{2} \d{1,2} \d{2}:\d{2}:\d{2}\b/g, "<date>")
          .replace(/\b\d{2}:\d{2}:\d{2}\b/g, "<time>")
          .replace(/\b\d+(?:\.\d)? s\b/g, "<secs>")
          .replace(/\b\d+s \(/g, "<secs> (")
      );
      expect(normalized).toEqual([
        "┃ List the folder",
        "  <date>",
        "",
        "  Checking the folder.",
        `  <time> · gpt-5 · <secs> · in 120 · out 18 · ${genId(1)}`,
        "",
        "● Ran printf 'alpha\\nbeta\\n'",
        "    action: run",
        "    yield_time_ms: 30000",
        "    <time>",
        "    alpha",
        "    beta",
        "",
        "  Done: two lines.",
        `  <time> · gpt-5 · <secs> · in 210 · out 9 · ${genId(2)}`,
        "",
        "  Turn · <time> · <secs> (↑4 ↓27)",
      ]);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a message sent while a configured provider's request waits survives a kill and goes with the resumed request", async () => {
    let sends = 0;
    const reply = (body: any) => {
      sends += 1;
      if (sends === 1) {
        return new Response(JSON.stringify({ error: { code: "rate_limit_exceeded", message: "slow down" } }), {
          status: 429,
          headers: { "content-type": "application/json", "retry-after": "20" },
        });
      }
      const chunks = [
        { id: "chatcmpl-KILL1", model: body.model, choices: [{ index: 0, delta: { role: "assistant", content: "RESUMED_WITH_THE_MESSAGE" }, finish_reason: null }] },
        { id: "chatcmpl-KILL1", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
      ];
      return new Response(chunks.map((value) => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", {
        headers: { "content-type": "text/event-stream" },
      });
    };
    const f = createConfiguredProviderFixture(reply);
    // How many times the session's saved files hold `text`.
    const savedCopies = (text: string) =>
      readdirSync(join(f.home, ".fx", "sessions"), { recursive: true, withFileTypes: true })
        .filter((entry) => entry.isFile())
        .reduce((count, entry) => count + readFileSync(join(entry.parentPath, entry.name), "utf8").split(text).length - 1, 0);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), f.workspace, f.env);
      await session.sendText("Try the limited local route");
      await session.waitForText("Rate limited · retrying in", TIMEOUT);
      await session.sendText("STEER_BEFORE_KILL");
      // The message joins the waiting request, and the turn is saved with it:
      // the queued input is one copy, and the turn's save is another.
      await session.waitForPane(() => savedCopies("STEER_BEFORE_KILL") >= 2, TIMEOUT);
      expect(f.requests).toHaveLength(1);
      const pid = session.processPid();
      process.kill(pid, "SIGKILL");
      await session.waitForPane(() => !processAlive(pid), TIMEOUT);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(f.home)}`, f.workspace, f.env);
      await session.waitForText("RESUMED_WITH_THE_MESSAGE", TIMEOUT);
      const resent = JSON.stringify(f.requests[f.requests.length - 1]!.body);
      expect(resent.split("STEER_BEFORE_KILL")).toHaveLength(2);
      expect(await session.captureFullScrollback()).not.toContain("was not delivered");
    } finally {
      await session?.kill();
      f.close();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a configured chat-completions provider's response id is the call's ID, live and after a resume", async () => {
    // The chunk id a chat-completions provider streams names the response.
    const reply = (body: any) => {
      const chunks = [
        { id: "chatcmpl-FDX42", model: body.model, choices: [{ index: 0, delta: { role: "assistant", content: "LOCAL_PROVIDER_REPLY" }, finish_reason: null }] },
        { id: "chatcmpl-FDX42", model: body.model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
        { id: "chatcmpl-FDX42", model: body.model, choices: [], usage: { prompt_tokens: 12, completion_tokens: 3, total_tokens: 15 } },
      ];
      return new Response(chunks.map((value) => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", {
        headers: { "content-type": "text/event-stream" },
      });
    };
    const f = createConfiguredProviderFixture(reply);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), f.workspace, f.env);
      await ask(session, "Answer from the local provider", "LOCAL_PROVIDER_REPLY");
      const order = [["┃ Answer from the local provider"], ["LOCAL_PROVIDER_REPLY"], ["local-model", "in 12", "out 3", "chatcmpl-FDX42"]];
      expectInOrder(await fullDetail(session), order);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(f.home)}`, f.workspace, f.env);
      expectInOrder(await fullDetail(session), order);
    } finally {
      await session?.kill();
      f.close();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("Ctrl+O opened and closed while calls settle keeps every call line once, in order", async () => {
    const steps = 6;
    const responses: Response[] = [];
    for (let index = 0; index < steps; index += 1) {
      responses.push(shellStep(`Step ${index} text.`, `run_${index}`, `printf 'race ${index}\\n'`, 20 + index, 4, genId(30 + index)));
    }
    responses.push(textReply("RACE_ALL_DONE", 90, 9, genId(40)));
    const env = setup(responses);
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env, 120, 90);
      await session.sendText("Run the six steps");
      // Open and close Ctrl+O over and over while the steps' calls settle.
      for (let round = 0; round < 200; round += 1) {
        await session.sendHexBytes(["0f"]);
        await Bun.sleep(30);
        await session.sendHexBytes(["0f"]);
        await Bun.sleep(30);
        const pane = await session.capturePane();
        if (pane.includes("RACE_ALL_DONE") && !pane.includes("esc close")) break;
      }
      await session.waitForText("RACE_ALL_DONE", TIMEOUT);
      if ((await session.capturePane()).includes("esc close")) await session.sendKeys("Escape");
      await session.waitForComposer(TIMEOUT);
      const rows = await fullDetail(session);
      expectNoClutter(rows);
      const order: string[][] = [["┃ Run the six steps"]];
      for (let index = 0; index < steps; index += 1) order.push([`Step ${index} text.`], [genId(30 + index)], [`race ${index}`]);
      order.push(["RACE_ALL_DONE"], [genId(40)]);
      expectInOrder(rows, order);
      for (let index = 0; index < steps; index += 1) {
        expect(rows.filter((row) => row.includes(genId(30 + index)))).toHaveLength(1);
      }
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 180_000);

  test.skipIf(!tmuxAvailable())("calls whose arguments nest 300 levels deep open in Ctrl+O, live and after a resume, without a crash", async () => {
    // Past the 256 levels std.json can write back. The arguments stream in as
    // text, as a provider sends them, since an event that nests this deep is
    // refused before it is read.
    const nested = `${'{"a":'.repeat(300)}1${"}".repeat(300)}`;
    const calls = [
      { id: "deep_read", name: "read_file", input: `{"path":"a.txt","deep":${nested}}` },
      { id: "deep_run", name: "toolbox", input: `{"run":"edit_file","arguments":${nested}}` },
    ];
    const deepStep = fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: "Calling with deep arguments." },
      ...calls.flatMap((call) => [
        { type: "tool-input-start", id: call.id, toolName: call.name },
        { type: "tool-input-delta", id: call.id, delta: call.input },
        { type: "tool-input-end", id: call.id },
        { type: "tool-call", toolCallId: call.id, toolName: call.name, input: call.input },
      ]),
      finish("tool-calls", 40, 8, genId(50)),
    ]);
    const env = setup([deepStep, textReply("DEEP_ARGUMENTS_DONE", 60, 4, genId(51))]);
    const order = [["┃ Call with deep arguments"], ["Calling with deep arguments."], ["DEEP_ARGUMENTS_DONE"], ["Turn ·"]];
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Call with deep arguments", "DEEP_ARGUMENTS_DONE");
      const live = await fullDetail(session);
      expectNoClutter(live);
      expectInOrder(live, order);
      // Each call's rows keep the text that streamed in, shown as text.
      expectInOrder(live, [
        ["Calling with deep arguments."],
        ["arguments:"],
        ['{"path":"a.txt","deep":{"a":{"a":'],
        ["arguments:"],
        ['{"run":"edit_file","arguments":{"a":{"a":'],
        ["DEEP_ARGUMENTS_DONE"],
      ]);
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      const resumed = await fullDetail(session);
      expectNoClutter(resumed);
      expectInOrder(resumed, order);
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("a toolbox run of web_fetch shows no credential of its URL in Ctrl+O, carried or refused, live and after a resume", async () => {
    // A field toolbox does not take, a URL outside `arguments`, spaces around
    // the run's name, which toolbox keeps, and a run of toolbox that carries
    // the fetch. None of them runs, so nothing reaches the network.
    const httpUrl = "http://alice:hunter2@example.com/a";
    const httpsUrl = "https://alice:hunter2@example.com/p?token=tok_secret_99";
    const runs = [
      { id: "run_refused", input: { run: "web_fetch", arguments: { url: httpUrl }, note: 1 } },
      { id: "run_refused_https", input: { run: "web_fetch", arguments: { url: httpsUrl }, note: 1 } },
      { id: "run_top_url", input: { run: "web_fetch", url: httpUrl } },
      { id: "run_padded", input: { run: " web_fetch ", arguments: { url: httpUrl } } },
      { id: "run_nested_run", input: { run: "toolbox", arguments: { run: "web_fetch", arguments: { url: httpUrl } } } },
    ];
    const runStep = fakeGatewaySse([
      { type: "text-delta", id: "answer_1", delta: "Fetching through toolbox." },
      ...runs.map((call) => ({ type: "tool-call", toolCallId: call.id, toolName: "toolbox", input: call.input })),
      finish("tool-calls", 40, 8, genId(60)),
    ]);
    const env = setup([runStep, textReply("TOOLBOX_FETCH_DONE", 60, 4, genId(61))]);
    const expectHidden = (rows: string[]) => {
      const text = rows.join("\n");
      expect(text).toContain(HINT);
      expect(text).not.toContain("hunter2");
      expect(text).not.toContain("tok_secret_99");
      expect(text).toContain("[redacted]@example.com");
    };
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), env.workspace, env.env);
      await ask(session, "Fetch through toolbox", "TOOLBOX_FETCH_DONE");
      expectHidden(await fullDetail(session));
      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${onlySessionId(env.home)}`, env.workspace, env.env);
      expectHidden(await fullDetail(session));
    } finally {
      await session?.kill();
      env.cleanup();
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("permission reviews stay in log.jsonl sanitized and never appear in Ctrl+O live or resumed, and --no-save writes none", async () => {
    const rationaleCanary = "CANARY_REVIEW_RATIONALE_7067";
    const beforeMarker = "PERM_REVIEW_BEFORE_TEXT";
    const outputMarker = "PERM_REVIEW_OUTPUT_TEXT";
    const afterMarker = "PERM_REVIEW_AFTER_TEXT";
    const command = `sh -c 'printf "${outputMarker}\\n"'`;
    const reviewClear = () => fakeGatewaySse([
      { type: "response-metadata", id: "gen_rev_7067", modelId: "openai/gpt-5.6-luna-served" },
      {
        type: "tool-call",
        toolCallId: "perm_decision_7067",
        toolName: "permission_decision",
        input: { risk: "low", decision: "clear", rationale: rationaleCanary },
      },
      {
        type: "finish",
        finishReason: { unified: "tool-calls", raw: "tool-calls" },
        usage: { inputTokens: { total: 777 }, outputTokens: { total: 33 } },
        providerMetadata: { gateway: { resolvedProvider: "openai-upstream", finalProvider: "openai-upstream" } },
      },
    ]);
    const gateway = startFakeGateway(
      [
        shellStep(beforeMarker, "perm_rev_call_1", command, 120, 18, genId(70)),
        textReply(afterMarker, 210, 9, genId(71)),
        shellStep(beforeMarker, "perm_rev_call_2", command, 120, 18, genId(72)),
        textReply(afterMarker, 210, 9, genId(73)),
      ],
      { classifierResponses: [reviewClear(), reviewClear()] },
    );
    const home = realpathSync(createIsolatedTestHome());
    const noSaveHome = realpathSync(createIsolatedTestHome());
    const workspace = join(home, "workspace");
    mkdirSync(workspace);
    const baseEnv = (targetHome: string): Record<string, string | undefined> => ({
      HOME: targetHome,
      TERM: "xterm-256color",
      NO_COLOR: "1",
      AI_GATEWAY_API_KEY: "fake-perm-review-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_PERMISSION_MODE: "auto",
      FX_SOUND: "0",
    });
    const expectHiddenWithSpacing = (rows: string[]) => {
      const text = rows.join("\n");
      expectNoClutter(rows);
      expect(text).not.toContain("(permission review)");
      expect(text).not.toContain("gpt-5.6-luna");
      expect(text).not.toContain(rationaleCanary);
      const before = rowOf(rows, 0, beforeMarker);
      const tool = rowOf(rows, 0, "Ran ");
      expect(before, text).toBeGreaterThanOrEqual(0);
      expect(rows[before + 1], text).toContain(MODEL);
      expect(rows[before + 2], text).toBe("");
      expect(tool, text).toBe(before + 3);
    };
    let session: Session | undefined;
    try {
      session = await start(shellQuote(FX_BIN), workspace, baseEnv(home), 100, 40);
      await ask(session, "Run the reviewed shell command", afterMarker);
      expect(gateway.classifierRequests.length).toBe(1);

      const live = await fullDetail(session);
      expectHiddenWithSpacing(live);

      const id = onlySessionId(home);
      const rawLog = readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8");
      const lines = rawLog.trim().split("\n").map((line) => JSON.parse(line));
      const modelCalls = lines.filter((line) => line.kind === "item" && line.type === "model_call");
      const reviewCalls = modelCalls.filter((line) => line.data?.purpose === "permission_review");
      expect(reviewCalls.length).toBe(1);
      const review = reviewCalls[0].data;
      expect(review.outcome).toBe("completed");
      expect(review.provider).toBe("gateway");
      expect(review.model).toBe("openai/gpt-5.6-luna");
      for (const field of ["served_by", "served_model", "routed_model", "request_estimate", "failure_detail", "retry_cause", "resent_cause"]) {
        expect(review[field], field).toBeNull();
      }
      for (const line of rawLog.trim().split("\n")) {
        if (line.includes('"type":"model_call"')) expect(line).not.toContain(rationaleCanary);
      }
      const usageSets = lines.filter((line) => line.kind === "set" && line.key === "usage");
      const lastUsage = usageSets.at(-1)?.value;
      expect(lastUsage?.input_tokens).toBe(330);
      expect(lastUsage?.output_tokens).toBe(27);

      await session.kill();
      session = await start(`${shellQuote(FX_BIN)} --resume ${id}`, workspace, baseEnv(home), 100, 40);
      const resumed = await fullDetail(session);
      expectHiddenWithSpacing(resumed);

      const noSave = await runFx(
        ["ask", "--json", "--auto", "--no-save", "Run without saving"],
        { cwd: workspace, env: baseEnv(noSaveHome) },
      );
      expect(noSave.code, noSave.stderr).toBe(0);
      expect(gateway.classifierRequests.length).toBe(2);
      const noSaveJson = JSON.parse(noSave.stdout);
      expect(noSaveJson.usage).toEqual({ input_tokens: 330, output_tokens: 27 });
      expect(existsSync(storeRoot(noSaveHome))).toBe(false);
    } finally {
      await session?.kill();
      gateway.stop();
      cleanupIsolatedTestHome(home);
      cleanupIsolatedTestHome(noSaveHome);
    }
  }, 120_000);
});
