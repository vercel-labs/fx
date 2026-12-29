import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { Body, Message, Observed, ProviderGatewayOptions } from "./provider-compaction-gateway";
import { compactionRecordPath, logLines, logLinesWithCopies, rebuildLog, rewriteLogLines, saveAsOlderFx, savedText, sessionDir } from "./saved-sessions";

process.env.FX_E2E_DISABLE_DOTENV = "1";
const { FAMILIES, isCompactionRequest, isFxSummaryRequest, lastUserText, leadingSystem, startProviderGateway, withoutCacheMarkers, blockKeyOf } = await import("./provider-compaction-gateway");
const { TmuxSession, nonRepeatingText, shellQuote, tmuxAvailable } = await import("./tmux-helpers");
const { bunSpawnFx, bunSpawnFxSync } = await import("./fx-spawn");
const { FX_BIN, makeSkillFixtureRoot } = await import("../evals/eval-helpers");
type Gateway = ReturnType<typeof startProviderGateway>;

// Claude 4.6 and later, and OpenAI GPT-6 and later, bind each reply's
// reasoning to everything sent before it. fx compacts their conversations with
// the provider's own summary block: the older turns go to the provider exactly
// as they were sent, its block takes their place, and the newest turns follow
// it unchanged. provider-compaction-gateway.ts answers the compaction request
// with frames recorded from AI Gateway, reads that block as the turns it stands
// for, and answers any signed reasoning sent after a changed prefix with the
// provider's 400. When the provider does not give a block, fx writes its own
// summary and keeps no turn after it.

const OLDER_UNIT = "Older turn detail that only the summary keeps. ";
const OLDER_TEXT = nonRepeatingText(OLDER_UNIT.length * 4_200, 0, OLDER_UNIT);

/** A ThreadSanitizer build of fx reads its options from the environment;
 * passing them on lets a race check collect every report. */
function sanitizerOptions(): Record<string, string> {
  return process.env.TSAN_OPTIONS ? { TSAN_OPTIONS: process.env.TSAN_OPTIONS } : {};
}

type Session = {
  root: string;
  home: string;
  cwd: string;
  env: Record<string, string>;
  sessionId: string;
  /** What the sixth turn's request sent from turn 1 on. */
  sixthConversation: Message[];
  /** The kept turns as the sixth turn's request sent them. fx keeps four
   * turns, the one in progress counted (window.zig max_kept_turns), so turns
   * 4 to 6 stay and turn 7 follows them. */
  sixthTurns: Message[];
  /** Requests before the seventh turn. */
  before: number;
};

function fixture(model: string) {
  const root = makeSkillFixtureRoot();
  const home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  return { root, home, cwd };
}

async function ask(env: Record<string, string>, cwd: string, root: string, label: string, args: string[], prompt: string, onChild?: (child: ReturnType<typeof Bun.spawn>) => void) {
  const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
  const child = bunSpawnFx(["ask", "--json", "--full-access", ...args, prompt], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
  onChild?.(child);
  const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
  try {
    const code = await child.exited;
    return { code, json: code === 0 ? JSON.parse(readFileSync(stdout, "utf8")) : null, stderr: readFileSync(stderr, "utf8") };
  } finally {
    clearTimeout(timer);
  }
}

/** Turns 1 and 2 are large, turn 4 runs a shell call, the rest answer. */
function step(request: { body: Body }) {
  const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
  const toolResult = request.body.prompt.at(-1)?.role === "tool";
  if (turn === 4 && !toolResult) return { kind: "tool" as const };
  return { kind: "final" as const, text: turn <= 2 ? `Turn ${turn} done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
}

/**
 * A session of six turns on `model` through the fake gateway, then `body`
 * with it. The gateway's evidence is kept when `body` fails.
 */
async function withSession(model: string, options: Partial<ProviderGatewayOptions>, body: (session: Session, gateway: Gateway) => Promise<void>, turnArgs: (turn: number) => string[] = () => [], beforeStart?: (home: string) => void) {
  const { root, home, cwd } = fixture(model);
  beforeStart?.(home);
  const started = startProviderGateway({
    models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
    defaultModel: model,
    step,
    compaction: () => ({ kind: "block" }),
    ...options,
  });
  const { gateway, edits, observed, counts } = started;
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    ...sanitizerOptions(),
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let passed = false;
  try {
    const first = await ask(env, cwd, root, "t1", turnArgs(1), "TURN 1 Start the work.");
    expect(first.code).toBe(0);
    const sessionId: string = first.json.session_id;
    for (let turn = 2; turn <= 6; turn += 1) {
      const next = await ask(env, cwd, root, `t${turn}`, ["--resume", sessionId, ...turnArgs(turn)], `TURN ${turn} Continue.`);
      expect(next.code).toBe(0);
    }
    const sixth = observed.at(-1)!.body;
    const sixthConversation = sixth.prompt.slice(leadingSystem(sixth.prompt), -1);
    const sixthTurns = sixth.prompt.slice(sixth.prompt.findIndex((message) => message.role === "user" && JSON.stringify(message.content).includes("TURN 4")));
    await body({ root, home, cwd, env, sessionId, sixthConversation, sixthTurns, before: observed.length }, started);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else {
      writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
      console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
    }
  }
}

/** A pane's text as one line: a notice wraps at the pane's width. */
function flat(pane: string): string {
  return pane.replace(/\s+/g, " ");
}

/** How many times the pane shows the note a manual compaction on `model` shows first. */
/** The one question a typed /compact asks on a model whose provider compacts. */
const LOCAL_COMPACTION_QUESTION = "This compaction will happen locally, not server-side, and the model may lose some saved thinking. Continue?";

function noteCount(pane: string, model: string): number {
  return flat(pane).split(`Compaction can drop the saved thinking of ${model}, so the next reply may miss some context. Press Esc to cancel.`).length - 1;
}

/** The first agent request whose newest user message names `turn`. */
function agentRequestFor(observed: { body: Body }[], from: number, turn: number) {
  return observed.slice(from).map((request) => request.body).find((body) => !isCompactionRequest(body) && !isFxSummaryRequest(body) && lastUserText(body).includes(`TURN ${turn}`));
}

function conversationOf(body: Body): Message[] {
  return body.prompt.slice(leadingSystem(body.prompt));
}

function isFxSummary(message: Message): boolean {
  return message.role === "user" && JSON.stringify(message.content).includes("<compacted_conversation>");
}

/**
 * The kinds of the items after fx's summary that are not the user's input:
 * the turns the summary kept raw. Every route's request shape names its
 * user items and kinds its own way.
 */
function keptAfterSummary<T>(items: T[], isUser: (item: T) => boolean, kindOf: (item: T) => string | undefined): (string | undefined)[] {
  const summary = items.findIndex((item) => JSON.stringify(item).includes("<compacted_conversation>"));
  return items.slice(summary + 1).filter((item) => !isUser(item)).map(kindOf);
}

/** `keptAfterSummary` for the conversation of a Gateway agent request. */
function gatewayKeptAfterSummary(body: Body): (string | undefined)[] {
  return keptAfterSummary(conversationOf(body), (message) => message.role === "user", (message) => message.role);
}

/** The `<fx-turn-context>` system message a request sends. */
function turnContextOf(body: Body): string {
  const message = body.prompt.slice(0, leadingSystem(body.prompt)).find((one) => JSON.stringify(one.content).includes("<fx-turn-context>"));
  return JSON.stringify(message?.content ?? null);
}

/** Turn 4 runs a shell call; every turn answers "Turn N done.". */
function terminalStep(request: { body: Body }) {
  const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
  if (turn === 4 && request.body.prompt.at(-1)?.role !== "tool") return { kind: "tool" as const };
  return { kind: "final" as const, text: `Turn ${turn} done.` };
}

/**
 * fx's terminal on `model` through the fake gateway, one terminal for the
 * whole session: the terminal's instructions differ from fx ask's. The
 * gateway's evidence is kept when `body` fails.
 */
/** `setup` runs on the fixture's folders before fx starts. */
async function withTerminal(
  model: string,
  options: Partial<ProviderGatewayOptions>,
  body: (terminal: InstanceType<typeof TmuxSession>, gateway: Gateway) => Promise<void>,
  setup?: (paths: { root: string; home: string; cwd: string }) => void,
) {
  const { root, home, cwd } = fixture(model);
  setup?.({ root, home, cwd });
  const started = startProviderGateway({
    models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
    defaultModel: model,
    step: terminalStep,
    compaction: () => ({ kind: "block" }),
    ...options,
  });
  const { gateway, edits, observed, counts } = started;
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
    FX_TEST_SKIP_ONBOARDING: "1",
    ...sanitizerOptions(),
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  const command = `/usr/bin/env -i ${Object.entries(env).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)} --full-access`;
  const terminal = await TmuxSession.create({ cmd: command, cwd, env: { HOME: home, FX_SOUND: "0" }, isolated: true, stderrPath: join(root, "tui.stderr"), width: 100, height: 32, startupWaitMs: 0 });
  let passed = false;
  try {
    await terminal.waitForStableComposer(20_000);
    await body(terminal, started);
    passed = true;
  } finally {
    await terminal.kill();
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else {
      writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
      console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
    }
  }
}

async function runTurns(terminal: InstanceType<typeof TmuxSession>, from: number, to: number) {
  for (let turn = from; turn <= to; turn += 1) {
    await terminal.sendText(`TURN ${turn} Continue.`);
    await terminal.waitForText(`Turn ${turn} done.`, 30_000);
    await terminal.waitForStableComposer(10_000);
  }
}

async function switchModel(terminal: InstanceType<typeof TmuxSession>, model: string) {
  await terminal.sendText(`/model ${model}`);
  await terminal.waitForText(`Switched to ${model}`, 15_000);
  await terminal.waitForStableComposer(10_000);
}

/** The turn the newest `TURN N` in a request names, or 0. */
function turnOf(raw: string): number {
  return Number([...raw.matchAll(/TURN (\d+)/g)].at(-1)?.[1] ?? 0);
}

/**
 * A fake direct Google Gemini or Grok subscription route: a summary request
 * gets notes, and every other request answers its turn. `env` points
 * fx at it; the Grok login it reads goes in the profile `home` names.
 */
function startDirectRoute(route: "google" | "grok") {
  const requests: string[] = [];
  let replies = 0;
  const reply = (raw: string) => {
    if (raw.includes("You write compaction notes")) return "Turn 1\nIn between: none";
    requests.push(raw);
    return `Turn ${turnOf(raw)} done.`;
  };
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (path === "/v1beta/models") return Response.json({ models: [{ name: "models/gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", inputTokenLimit: 400_000, outputTokenLimit: 8192, supportedGenerationMethods: ["generateContent"], thinking: true }] });
      if (path === "/models") return Response.json({ data: [{ id: "grok-4.20", model: "grok-4.20", api_backend: "responses", context_window: 400_000, supports_reasoning_effort: false, reasoning_efforts: [] }] });
      if (path === "/modalities") return Response.json({ models: [{ id: "grok-4.20", input_modalities: ["text"], output_modalities: ["text"] }] });
      if (path === "/userinfo") return Response.json({ sub: "acct_direct_route" });
      const text = reply(await request.text());
      if (route === "grok") {
        return new Response(
          `data: ${JSON.stringify({ type: "response.output_text.delta", output_index: 0, delta: text })}\n\n` +
            `data: ${JSON.stringify({ type: "response.completed", response: { status: "completed", usage: { input_tokens: 40, output_tokens: 5 } } })}\n\n`,
          { headers: { "content-type": "text/event-stream" } },
        );
      }
      replies += 1;
      const id = `int_${replies}`;
      const events: [string, unknown][] = [
        ["interaction.created", { event_type: "interaction.created", interaction: { id, status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" } }],
        ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
        ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
        ["step.stop", { event_type: "step.stop", index: 0 }],
        ["interaction.completed", { event_type: "interaction.completed", interaction: { id, status: "completed", usage: { total_input_tokens: 40, total_output_tokens: 5 } } }],
        ["done", "[DONE]"],
      ];
      return new Response(events.map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`).join(""), { headers: { "content-type": "text/event-stream" } });
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  const env: Record<string, string> = route === "google"
    ? { GEMINI_API_KEY: "AIza-fake-gemini-key-for-e2e-tests", FX_TEST_GEMINI_BASE_URL: base }
    : {
      FX_TEST_XAI_GROK_RESPONSES_URL: `${base}/responses`,
      FX_TEST_XAI_GROK_MODELS_URL: `${base}/models`,
      FX_TEST_XAI_GROK_MODALITIES_URL: `${base}/modalities`,
      FX_TEST_GROK_TOKEN_URL: `${base}/token`,
      FX_TEST_GROK_USERINFO_URL: `${base}/userinfo`,
    };
  return {
    model: route === "google" ? "gemini-4-hydrogen" : "grok-4.20",
    env,
    /** Whether a turn's request on this route followed fx's summary. */
    sentSummary: () => requests.some((raw) => raw.includes("<compacted_conversation>")),
    /**
     * The items after fx's summary, in the first turn's request on this
     * route that sends it, that are not the user's input: the turns the
     * summary kept raw, by their kind.
     */
    keptAfterSummary: () => {
      const raw = requests.find((one) => one.includes("<compacted_conversation>"));
      if (raw === undefined) return undefined;
      const items = (JSON.parse(raw) as { input: { type?: string; role?: string }[] }).input;
      const user = (item: { type?: string; role?: string }) => (route === "google" ? item.type === "user_input" : item.role === "user");
      return keptAfterSummary(items, user, (item) => item.role ?? item.type);
    },
    stop: () => server.stop(true),
  };
}

/** A Grok subscription login that stays fresh for the whole test. */
function writeGrokLogin(home: string) {
  writeFileSync(join(home, ".fx/grok-auth.json"), JSON.stringify({ version: 1, access_token: "grok-direct-route", refresh_token: "grok-refresh", expires_at_ms: Date.now() + 3_600_000, account_id: "acct_direct_route" }) + "\n", { mode: 0o600 });
}

function trace(root: string): string {
  return existsSync(join(root, "trace.log")) ? readFileSync(join(root, "trace.log"), "utf8") : "";
}

describe("provider compaction", () => {
  for (const family of Object.values(FAMILIES)) {
    test(`a ${family.name} compaction sends the provider's block, then the newest turns unchanged`, async () => {
      await withSession(family.model, {}, async (session, { observed, counts, edits }) => {
        const { root, home, cwd, env, sessionId, sixthTurns, before } = session;
        const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 What did the first turns cover?");
        expect(seventh.code).toBe(0);
        expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });

        const compactionRequest = observed.slice(before).find((request) => request.kind === "compaction")!;
        const compaction = compactionRequest.body;
        const after = agentRequestFor(observed, before, 7)!;
        // The compaction request keeps the conversation's instructions.
        expect(after.prompt.slice(0, leadingSystem(after.prompt)).map(withoutCacheMarkers)).toEqual(compaction.prompt.slice(0, leadingSystem(compaction.prompt)).map(withoutCacheMarkers));
        // The block comes first, then the kept turns exactly as sent.
        const conversation = conversationOf(after);
        expect(conversation[0]!.role).toBe("assistant");
        expect(blockKeyOf(conversation[0]!)).toBe(compactionRequest.block!);
        expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
        // The compacted turns stay saved word for word.
        expect(existsSync(compactionRecordPath(home, sessionId, "compacted-M1.txt") ?? "")).toBe(true);

        const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
        expect(eighth.code).toBe(0);
        expect(edits).toEqual([]);
      });
    }, 240_000);
  }

  // AI Gateway can send a later request for a Claude or GPT-6 model to
  // another provider, such as Bedrock, that offers no on-demand compaction
  // for it and refuses the block the model's own provider wrote. The block is
  // saved in the session, so every later request carries it.
  for (const family of Object.values(FAMILIES)) {
    test(`a ${family.name} block that a later provider cannot read is dropped for fx's text, and the latest turns go on without their reasoning`, async () => {
      let unreadable = false;
      await withSession(family.model, { refusesBlock: () => unreadable }, async (session, { observed, counts }) => {
        const { root, cwd, env, sessionId } = session;
        const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 What did the first turns cover?");
        expect(seventh.code).toBe(0);
        expect(counts.provider).toBe(1);
        unreadable = true;
        const afterBlock = observed.length;
        const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Continue.");
        const eighthRequests = observed.slice(afterBlock);
        const describe = (requests: typeof observed) => requests.map((request) => `${request.kind}${request.refused ? ":refused" : ""}`).join(",");
        // fx drops the block once and goes on from its own exact text of the
        // same turns, which it saved beside the block: no model call.
        expect(eighth.code, eighth.stderr).toBe(0);
        expect(describe(eighthRequests)).toBe("agent:refused,agent");
        expect(counts.fx).toBe(0);
        expect(trace(root)).toContain("provider block dropped");
        const healed = conversationOf(eighthRequests[1]!.body);
        expect(healed.map(blockKeyOf).filter((key) => key !== null)).toEqual([]);
        expect(isFxSummary(healed[0]!)).toBe(true);
        expect(JSON.stringify(healed[0]!.content)).toContain("TURN 1 Start the work.");
        // The latest turns the block kept stay unchanged after the text,
        // without the reasoning they were written after the block with.
        expect(JSON.stringify(healed.slice(1))).toContain("TURN 7 What did the first turns cover?");
        expect(JSON.stringify(healed.slice(1))).not.toMatch(/SIG_/);
        expect(lastUserText(eighthRequests[1]!.body)).toContain("TURN 8 Continue.");
        // The saved checkpoint says its kept turns go without their reasoning
        // (D125), so a resume sends them the same way: one request, no new
        // summary, and no request sends the block again.
        const afterEighth = observed.length;
        const ninth = await ask(env, cwd, root, "t9", ["--resume", sessionId], "TURN 9 Continue.");
        expect(ninth.code, ninth.stderr).toBe(0);
        const ninthRequests = observed.slice(afterEighth);
        expect(describe(ninthRequests)).toBe("agent");
        expect(counts.fx).toBe(0);
        expect(trace(root)).not.toContain("fx compacts them first");
        const resumed = conversationOf(ninthRequests[0]!.body);
        expect(isFxSummary(resumed[0]!)).toBe(true);
        expect(JSON.stringify(resumed.slice(1))).toContain("TURN 7 What did the first turns cover?");
        // No reasoning signed before the drop follows fx's text.
        const resumedText = JSON.stringify(resumed);
        for (const signature of observed.slice(0, afterBlock).flatMap((request) => request.signatures)) expect(resumedText).not.toContain(`"${signature}"`);
        for (const request of observed.slice(afterBlock + 1)) {
          expect(request.body.prompt.some((message) => blockKeyOf(message) !== null)).toBe(false);
        }
      });
    }, 240_000);
  }

  test("a block refused in the turn that wrote it is dropped there, and that turn goes on after the same kept turns", async () => {
    // Every request that carries a block is refused, so the first one is the
    // request right after the compaction inside turn 7: nothing is older than
    // the turns the block kept.
    await withSession(FAMILIES.anthropic.model, { refusesBlock: () => true }, async (session, { observed, counts }) => {
      const { root, cwd, env, sessionId, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 What did the first turns cover?");
      expect(seventh.code, seventh.stderr).toBe(0);
      expect(counts.provider).toBe(1);
      expect(counts.fx).toBe(0);
      const turn = observed.slice(before);
      const refused = turn.findIndex((request) => request.refused !== undefined);
      expect(turn[refused - 1]!.kind).toBe("compaction");
      expect(turn.filter((request) => request.refused !== undefined).length).toBe(1);
      const blockConversation = conversationOf(turn[refused]!.body);
      const healed = conversationOf(turn[refused + 1]!.body);
      expect(turn[refused + 1]!.kind).toBe("agent");
      expect(isFxSummary(healed[0]!)).toBe(true);
      // The same messages follow fx's text as followed the block, without
      // their reasoning.
      expect(healed.length).toBe(blockConversation.length);
      expect(JSON.stringify(blockConversation.slice(1))).toMatch(/SIG_/);
      expect(JSON.stringify(healed.slice(1))).not.toMatch(/SIG_/);
      expect(lastUserText(turn[refused + 1]!.body)).toContain("TURN 7 What did the first turns cover?");
      for (const request of turn.slice(refused + 1)) expect(request.body.prompt.some((message) => blockKeyOf(message) !== null)).toBe(false);
    });
  }, 240_000);

  test("a GPT-6 request with a block whose effort update the Gateway's fallback refuses goes again without the update first, and keeps its block (D106)", async () => {
    const model = FAMILIES.openai.model;
    const carriesUpdate = (body: Body) => JSON.stringify(body.prompt).includes("reasoningEffortUpdate");
    let outage = false;
    await withSession(model, {
      models: effortModels(() => 400_000),
      step: (request) => (outage && carriesUpdate(request.body) ? { kind: "refuses_updates" } : step(request)),
    }, async (session, { observed, counts }) => {
      const { root, cwd, env, sessionId } = session;
      expect((await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--effort", "low"], "TURN 7 What did the first turns cover?")).code).toBe(0);
      expect(counts.provider).toBe(1);
      outage = true;
      const afterBlock = observed.length;
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--effort", "low"], "TURN 8 Thanks.");
      outage = false;
      expect(eighth.code).toBe(0);
      const agents = observed.slice(afterBlock).filter((request) => request.kind === "agent");
      expect(agents.length).toBe(2);
      expect(carriesUpdate(agents[0]!.body)).toBe(true);
      expect(carriesUpdate(agents[1]!.body)).toBe(false);
      // Both carry the block: the update refusal is not a refused block.
      for (const request of agents) expect(blockKeyOf(conversationOf(request.body)[0]!)).not.toBeNull();
      expect(counts.fx).toBe(0);
      expect(trace(root)).not.toContain("provider refused its compaction block");
    }, (turn) => ["--effort", turn === 1 ? "high" : "low"]);
  }, 240_000);

  // A fallback can also remove the block and answer anyway: AI Gateway's
  // Bedrock fallback drops an `openai.compaction` part, and once the AI SDK
  // says so (vercel/ai#26605) the stream starts with an `unsupported`
  // warning naming it. That reply was written without everything the block
  // stood for, so fx treats it as the refusal above.
  test("a GPT-6 block that the Gateway's fallback removes with a warning is dropped for fx's text before any of that reply shows", async () => {
    let removed = false;
    await withSession(FAMILIES.openai.model, { dropsBlock: () => removed }, async (session, { observed, counts }) => {
      const { root, cwd, env, sessionId } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 What did the first turns cover?");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(1);
      removed = true;
      const afterBlock = observed.length;
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Continue.");
      expect(eighth.code, eighth.stderr).toBe(0);
      const eighthRequests = observed.slice(afterBlock);
      expect(eighthRequests.map((request) => `${request.kind}${request.dropped ? ":dropped" : ""}`).join(",")).toBe("agent:dropped,agent");
      // Nothing of the reply written without the block reaches the person.
      expect(eighth.json).not.toBeNull();
      expect(JSON.stringify(eighth.json)).not.toContain("REPLY WITHOUT ITS BLOCK");
      expect(counts.fx).toBe(0);
      expect(trace(root)).toContain("provider block dropped");
      const healed = conversationOf(eighthRequests[1]!.body);
      expect(healed.map(blockKeyOf).filter((key) => key !== null)).toEqual([]);
      expect(isFxSummary(healed[0]!)).toBe(true);
      expect(JSON.stringify(healed.slice(1))).toContain("TURN 7 What did the first turns cover?");
      expect(JSON.stringify(healed.slice(1))).not.toMatch(/SIG_/);
    });
  }, 240_000);

  test("a request still refused after fx dropped its block ends the turn once, and the next turn sends no block", async () => {
    let unreadable = false;
    const refusingEighth = (request: { body: Body }) => (lastUserText(request.body).includes("TURN 8") ? { kind: "refused" as const } : step(request));
    await withSession(FAMILIES.anthropic.model, { refusesBlock: () => unreadable, step: refusingEighth }, async (session, { observed, counts }) => {
      const { root, cwd, env, sessionId } = session;
      expect((await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 What did the first turns cover?")).code).toBe(0);
      expect(counts.provider).toBe(1);
      unreadable = true;
      const afterBlock = observed.length;
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Continue.");
      // One drop per step: the refused resend ends the turn, with no third
      // request and no model call.
      expect(eighth.code).not.toBe(0);
      expect(observed.slice(afterBlock).map((request) => `${request.kind}${request.refused ? ":refused" : ""}`)).toEqual(["agent:refused", "agent"]);
      expect(counts.fx).toBe(0);
      const afterEighth = observed.length;
      // The dropped block stays dropped, and the saved checkpoint keeps its
      // turns without their reasoning (D125): no new summary.
      const ninth = await ask(env, cwd, root, "t9", ["--resume", sessionId], "TURN 9 Continue.");
      expect(ninth.code, ninth.stderr).toBe(0);
      expect(observed.slice(afterEighth).map((request) => request.kind)).toEqual(["agent"]);
      expect(counts.fx).toBe(0);
      for (const request of observed.slice(afterEighth)) expect(request.body.prompt.some((message) => blockKeyOf(message) !== null)).toBe(false);
    });
  }, 240_000);

  // An fx from before the compaction count saved its requests' estimates
  // without one, so only the count of turns the block keeps says that the
  // kept turns' requests measured the conversation before it. A session that
  // stays open after the compaction counts them as a resume of it does
  // (agent.zig restoreRequestTokenCalibration).
  for (const family of Object.values(FAMILIES)) {
    test(`a ${family.name} block counts the turns it keeps, so an open ACP session whose request after it failed takes no calibration from a kept turn an older fx saved`, async () => {
      let refuseTurn7 = false;
      // A 403: a 400 to a request that carries a block would drop the block.
      const refusing = (request: { body: Body }) => (refuseTurn7 && lastUserText(request.body).includes("TURN 7") ? { kind: "forbidden" as const } : step(request));
      await withSession(family.model, { step: refusing }, async (session, { observed, counts, edits }) => {
        const { root, home, cwd, env, sessionId, before } = session;
        saveAsOlderFx(home, sessionId);
        const acp = bunSpawnFx(["acp", "--full-access"], { cwd, env: { ...env, FX_AUTO_COMPACT_PERCENT: "10" }, stdin: "pipe", stdout: "pipe", stderr: "ignore" });
        const reader = acp.stdout.getReader();
        const decoder = new TextDecoder();
        let buffered = "";
        const send = (message: object) => acp.stdin.write(JSON.stringify(message) + "\n");
        const answerTo = async (id: number) => {
          const deadline = Date.now() + 60_000;
          while (Date.now() < deadline) {
            const end = buffered.indexOf("\n");
            if (end >= 0) {
              const line = buffered.slice(0, end).trim();
              buffered = buffered.slice(end + 1);
              if (!line) continue;
              const message = JSON.parse(line);
              if (message.id === id) return message;
              continue;
            }
            const read = await reader.read();
            if (read.done) break;
            buffered += decoder.decode(read.value, { stream: true });
          }
          throw new Error(`no ACP answer to ${id}`);
        };
        try {
          send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
          await answerTo(1);
          send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd, mcpServers: [] } });
          expect((await answerTo(2)).error).toBeUndefined();
          // Turn 7 compacts with the provider's block, which keeps turns 4
          // to 6, and its request after the block is refused.
          refuseTurn7 = true;
          send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "TURN 7 Continue." }] } });
          await answerTo(3);
          refuseTurn7 = false;
          expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });
          const refused = observed.slice(before).filter((request) => request.kind === "agent" && lastUserText(request.body).includes("TURN 7"));
          expect(refused.length).toBeGreaterThan(0);
          expect(blockKeyOf(conversationOf(refused[0]!.body)[0]!)).not.toBeNull();

          const mark = trace(root).length;
          send({ jsonrpc: "2.0", id: 4, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "TURN 8 Continue." }] } });
          const eighth = await answerTo(4);
          expect(eighth.error).toBeUndefined();
          const sent = agentRequestFor(observed, before, 8)!;
          expect(blockKeyOf(conversationOf(sent)[0]!)).not.toBeNull();
          expect(JSON.stringify(sent.prompt)).toContain("TURN 6");
          // The kept turns measured the conversation before the block, and
          // the request after it failed, so turn 8 starts uncalibrated.
          const decision = trace(root).slice(mark).match(/event=decision .*?prior_input_tokens=(\S+)/)?.[1];
          expect(decision).toBe("null");
          expect(edits).toEqual([]);
        } finally {
          acp.stdin.end();
          acp.kill();
          await acp.exited;
        }
      }, undefined, (home) => {
        const skill = join(home, ".fx", "skills", "menu-first");
        mkdirSync(skill, { recursive: true });
        writeFileSync(join(skill, "SKILL.md"), "---\nname: menu-first\ndescription: The menu-first steps.\n---\n\n# menu-first\n");
      });
    }, 240_000);
  }

  // The compaction saves the toolbox menu with the provider's block, so a
  // resume after it sends the instructions the kept turns' reasoning was
  // written after; a skill added since arrives as a change note
  // (tests/tla/toolbox/Toolbox.tla MenuFixed and Informed).
  test("a resume after a provider compaction sends the toolbox menu the session sent first", async () => {
    await withSession(FAMILIES.anthropic.model, {}, async (session, { observed, counts, edits }) => {
      const { root, home, cwd, env, sessionId, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect({ provider: counts.provider, blocks: counts.blocks, fx: counts.fx }).toEqual({ provider: 1, blocks: 1, fx: 0 });
      const skill = join(home, ".fx", "skills", "menu-added");
      mkdirSync(skill, { recursive: true });
      writeFileSync(join(skill, "SKILL.md"), "---\nname: menu-added\ndescription: The menu-added steps.\n---\n\n# menu-added\n");
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      expect(edits).toEqual([]);
      const instructions = (body: Body) => body.prompt.slice(0, leadingSystem(body.prompt)).map(withoutCacheMarkers);
      const seventhRequest = agentRequestFor(observed, before, 7)!;
      const eighthRequest = agentRequestFor(observed, before, 8)!;
      expect(instructions(eighthRequest)).toEqual(instructions(seventhRequest));
      expect(JSON.stringify(seventhRequest.prompt)).not.toContain("menu-added");
      const noted = JSON.stringify(eighthRequest.prompt.at(-1));
      expect(noted).toContain("The toolbox now holds something other than the toolbox menu above lists.");
      expect(noted).toContain("menu-added");
    }, undefined, (home) => {
      const skill = join(home, ".fx", "skills", "menu-first");
      mkdirSync(skill, { recursive: true });
      writeFileSync(join(skill, "SKILL.md"), "---\nname: menu-first\ndescription: The menu-first steps.\n---\n\n# menu-first\n");
    });
  }, 240_000);

  // Every way the provider can fail to give a block, each family in turn: fx
  // writes its own summary, keeps the latest turns after it without their
  // reasoning, which would follow a summary the model never read, and says
  // why in its trace.
  const failures = [
    { kind: "status", status: 400 },
    { kind: "status", status: 429 },
    { kind: "status", status: 500 },
    { kind: "no_block" },
    { kind: "answer" },
    { kind: "empty" },
    { kind: "cut" },
    { kind: "oversized" },
  ] as const;
  failures.forEach((failure, index) => {
    const family = index % 2 === 0 ? FAMILIES.anthropic : FAMILIES.openai;
    const name = failure.kind === "status" ? `a ${failure.status}` : failure.kind === "answer" ? "an answer" : `a ${failure.kind.replace("_", " ")} reply`;
    test(`${name} from the ${family.name} compaction ends with fx's summary and the kept turns without their reasoning`, async () => {
      await withSession(family.model, { compaction: () => failure }, async (session, { observed, counts, edits }) => {
        const { root, cwd, env, sessionId, before } = session;
        const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
        expect(seventh.code).toBe(0);
        expect(counts.provider).toBeGreaterThanOrEqual(1);
        const conversation = conversationOf(agentRequestFor(observed, before, 7)!);
        expect(isFxSummary(conversation[0]!)).toBe(true);
        expect(conversation.length).toBeGreaterThan(2);
        expect(JSON.stringify(conversation.slice(1))).not.toMatch(/SIG_/);
        expect(JSON.stringify(conversation.at(-1)!.content)).toContain("TURN 7");
        expect(trace(root)).toContain("event=provider_block_failed");
        const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
        expect(eighth.code).toBe(0);
        expect(edits).toEqual([]);
      });
    }, 240_000);
  });

  // A reply shaped like a block that its model cannot read back is not a
  // block: the other family's block, an OpenAI block with no
  // sealed content, or an Anthropic block whose signed text is blank. fx
  // writes its own summary in its place, before anything is saved, and the
  // compacted turns stay saved word for word.
  const malformed = [
    { family: FAMILIES.openai, reply: "other_family" },
    { family: FAMILIES.anthropic, reply: "other_family" },
    { family: FAMILIES.openai, reply: "no_sealed_content" },
    { family: FAMILIES.openai, reply: "empty_sealed_content" },
    { family: FAMILIES.anthropic, reply: "blank_text" },
  ] as const;
  for (const { family, reply } of malformed) {
    test(`a ${family.name} compaction reply with ${reply.replaceAll("_", " ")} ends with fx's summary, and the session goes on`, async () => {
      await withSession(family.model, { compaction: () => ({ kind: reply }) }, async (session, { observed, counts, edits }) => {
        const { root, home, cwd, env, sessionId, before } = session;
        const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
        expect(seventh.code).toBe(0);
        expect(counts.provider).toBe(1);
        const conversation = conversationOf(agentRequestFor(observed, before, 7)!);
        expect(conversation.map(blockKeyOf).filter((key) => key !== null)).toEqual([]);
        expect(isFxSummary(conversation[0]!)).toBe(true);
        expect(JSON.stringify(conversation.slice(1))).not.toMatch(/SIG_/);
        expect(trace(root)).toContain("event=provider_block_failed");
        expect(existsSync(compactionRecordPath(home, sessionId, "compacted-M1.txt") ?? "")).toBe(true);
        const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
        expect(eighth.code).toBe(0);
        expect(conversationOf(agentRequestFor(observed, before, 8)!).map(blockKeyOf).filter((key) => key !== null)).toEqual([]);
        expect(edits).toEqual([]);
      });
    }, 240_000);
  }

  // When the instructions and tools fill most of the model's room, the
  // request passes 80% of it after a turn or two, but compaction can only
  // shrink the conversation, so fx would compact at almost every turn. It
  // starts when the conversation fills 80% of the room they leave.
  test("a model whose instructions and tools fill most of its room compacts once the conversation fills its share, not at every turn", async () => {
    const model = "xai/grok-5";
    const shortStep = (request: { body: Body }) => ({ kind: "final" as const, text: `Turn ${Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0)} done. ${"Some detail of the answer. ".repeat(10)}` });
    // The first request of a fresh session: almost all of it is fixed.
    let first = 0;
    {
      const { root, home, cwd } = fixture(model);
      const probe = startProviderGateway({ models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 400_000, max_tokens: 2048 }], defaultModel: model, step: shortStep, compaction: () => ({ kind: "block" }) });
      try {
        const env: Record<string, string> = {
          PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root, AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
          FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
          FX_GATEWAY_BASE_URL: probe.gateway.baseUrl, FX_GATEWAY_CHAT_URL: probe.gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: probe.gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${probe.gateway.baseUrl}/coding-agent/v1/models`,
        };
        expect((await ask(env, cwd, root, "probe", [], "TURN 1 Start the work.")).code).toBe(0);
        first = Number(trace(root).match(/event=decision .*?estimated_tokens=(\d+)/)?.[1] ?? 0);
      } finally {
        probe.gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    }
    expect(first).toBeGreaterThan(1_000);
    // 80% of the usable room sits 300 tokens above that first request, so
    // the request passes it within two turns.
    const usable = Math.ceil((first + 300) / 0.8);
    await withSession(model, {
      models: [{ id: model, type: "language", tags: ["tool-use"], context_window: usable + 2048, max_tokens: 2048 }],
      step: shortStep,
    }, async (session) => {
      const { root, cwd, env, sessionId } = session;
      for (let turn = 7; turn <= 9; turn += 1) {
        expect((await ask(env, cwd, root, `t${turn}`, ["--resume", sessionId], `TURN ${turn} Continue.`)).code).toBe(0);
      }
      const commits = (trace(root).match(/event=committed/g) ?? []).length;
      expect(commits).toBeLessThanOrEqual(1);
    });
  }, 240_000);

  // After a provider's block, GPT-6 runs at the request's own effort plus
  // the updates sent after the block, not at the effort the replaced turns
  // set (measured live). Each turn saves the update it sent, so the kept
  // turns keep their bytes, and a new turn decides against that (D106).
  const effortModels = (contextWindow: () => number) => (() => [{ id: FAMILIES.openai.model, type: "language", tags: ["tool-use", "reasoning"], context_window: contextWindow(), max_tokens: 8192, reasoning_options: [{ type: "effort", values: ["low", "medium", "high", "xhigh"] }] }]) as any;
  const effortUpdates = (body: Body) => body.prompt.flatMap((message, index) => {
    const value = (message.providerOptions as any)?.openai?.reasoningEffortUpdate;
    return value === undefined ? [] : [`${value} before ${lastUserText({ prompt: [body.prompt[index + 1]!] }).match(/TURN \d+/)?.[0]}`];
  });
  /** The effort the model runs at for the request's last user message: the
   * request's own, then each update in the prompt. */
  const runsAt = (body: Body & { reasoning?: string }) => {
    let effort = body.reasoning ?? "default";
    const last = body.prompt.map((message) => message.role).lastIndexOf("user");
    for (const message of body.prompt.slice(0, last)) {
      const value = (message.providerOptions as any)?.openai?.reasoningEffortUpdate;
      if (value !== undefined) effort = value;
    }
    return effort;
  };

  test("a GPT-6 block keeps the session's first effort, and the turn after its kept turns sets its own (D106)", async () => {
    // Turn 1 asks for high and turns 2 to 6 for low. The block replaces
    // turns 1 to 3 and keeps 4 to 6, which went out with no update.
    const model = FAMILIES.openai.model;
    await withSession(model, { models: effortModels(() => 400_000) }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, sixthTurns, before } = session;
      const sixth = observed.at(-1)!.body as Body & { reasoning?: string };
      expect(sixth.reasoning).toBe("high");
      expect(effortUpdates(sixth)).toEqual(["low before TURN 2"]);
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--effort", "low"], "TURN 7 What did the first turns cover?");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(1);

      const compaction = observed.slice(before).find((request) => request.kind === "compaction")!.body as Body & { reasoning?: string };
      expect(compaction.reasoning).toBe("high");
      expect(effortUpdates(compaction)).toEqual(["low before TURN 2"]);
      // After the block: the anchor, the kept turns exactly as sent, and the
      // new turn's own update, so it runs at low.
      const after = agentRequestFor(observed, before, 7)! as Body & { reasoning?: string };
      expect(after.reasoning).toBe("high");
      expect(conversationOf(after).slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
      expect(effortUpdates(after)).toEqual(["low before TURN 7"]);
      expect(runsAt(after)).toBe("low");

      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--effort", "low"], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      const next = agentRequestFor(observed, before, 8)! as Body & { reasoning?: string };
      expect(next.reasoning).toBe("high");
      expect(next.prompt.slice(0, after.prompt.length)).toEqual(after.prompt);
      expect(effortUpdates(next)).toEqual(["low before TURN 7"]);
      expect(runsAt(next)).toBe("low");
      expect(edits).toEqual([]);
    }, (turn) => ["--effort", turn === 1 ? "high" : "low"]);
  }, 240_000);

  test("a GPT-6 compaction whose effort update the Gateway's fallback refuses goes again once without it and still writes the block (D106)", async () => {
    // As above, but the provider is down and the Gateway's fallback refuses
    // a request with an effort update. The compaction request goes again
    // with the same reasoning and no update, so the block saves the effort
    // that request named and the kept turns follow it unchanged.
    const model = FAMILIES.openai.model;
    const carriesUpdate = (body: Body) => JSON.stringify(body.prompt).includes("reasoningEffortUpdate");
    await withSession(model, {
      models: effortModels(() => 400_000),
      compaction: (request) => (carriesUpdate(request.body) ? { kind: "refuses_updates" } : { kind: "block" }),
    }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, sixthTurns, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--effort", "low"], "TURN 7 What did the first turns cover?");
      expect(seventh.code).toBe(0);
      expect({ provider: counts.provider, blocks: counts.blocks, fx: counts.fx }).toEqual({ provider: 2, blocks: 1, fx: 0 });

      const [refused, resent] = observed.slice(before).filter((request) => request.kind === "compaction").map((request) => request.body as Body & { reasoning?: string });
      expect(refused!.reasoning).toBe("high");
      expect(effortUpdates(refused!)).toEqual(["low before TURN 2"]);
      // The request sent again is the refused one without the update.
      expect(resent!.reasoning).toBe("high");
      expect(effortUpdates(resent!)).toEqual([]);
      expect(resent!.prompt).toEqual(refused!.prompt.filter((message) => (message.providerOptions as any)?.openai?.reasoningEffortUpdate === undefined));
      expect(trace(root)).toContain("effort updates dropped count=1 efforts=low");

      // After the block: the anchor the block saved, which the request that
      // wrote it named, the kept turns exactly as sent, and the new turn's
      // own update right before its message.
      const after = agentRequestFor(observed, before, 7)! as Body & { reasoning?: string };
      expect(after.reasoning).toBe("high");
      const conversation = conversationOf(after);
      expect(blockKeyOf(conversation[0]!)).not.toBeNull();
      expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
      expect(effortUpdates(after)).toEqual(["low before TURN 7"]);
      expect(runsAt(after)).toBe("low");

      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--effort", "low"], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      const next = agentRequestFor(observed, before, 8)! as Body & { reasoning?: string };
      expect(next.prompt.slice(0, after.prompt.length)).toEqual(after.prompt);
      expect(edits).toEqual([]);
    }, (turn) => ["--effort", turn === 1 ? "high" : "low"]);
  }, 240_000);

  test("a GPT-6 agent request whose effort update the Gateway's fallback refuses goes again once without it, and its earlier turns' reasoning still counts (D106)", async () => {
    // Turn 1 asks for high and the rest for low. While the provider is down,
    // the fallback refuses turn 7's request for its update before turn 2.
    // fx sends it again without the update and with the step's own effort;
    // turn 2's signed reasoning, written after that update, still holds,
    // since an update binds no reasoning (measured live, round 12).
    const model = FAMILIES.openai.model;
    const carriesUpdate = (body: Body) => JSON.stringify(body.prompt).includes("reasoningEffortUpdate");
    let outage = false;
    await withSession(model, {
      models: effortModels(() => 400_000),
      step: (request) => (outage && carriesUpdate(request.body) ? { kind: "refuses_updates" } : step(request)),
    }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      outage = true;
      const seventh = await ask(env, cwd, root, "t7", ["--resume", sessionId, "--effort", "low"], "TURN 7 What did the first turns cover?");
      outage = false;
      expect(seventh.code).toBe(0);
      expect(seventh.stderr).toContain("Retrying without the effort change");
      expect(counts.provider).toBe(0);

      const [refused, resent] = observed.slice(before).filter((request) => request.kind === "agent").map((request) => request.body as Body & { reasoning?: string });
      expect(refused!.reasoning).toBe("high");
      expect(effortUpdates(refused!)).toEqual(["low before TURN 2"]);
      expect(resent!.reasoning).toBe("low");
      expect(effortUpdates(resent!)).toEqual([]);
      expect(resent!.prompt).toEqual(refused!.prompt.filter((message) => (message.providerOptions as any)?.openai?.reasoningEffortUpdate === undefined));

      // The next turn sends the anchor and the saved update again.
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--effort", "low"], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      const next = agentRequestFor(observed, before, 8)! as Body & { reasoning?: string };
      expect(next.reasoning).toBe("high");
      expect(effortUpdates(next)).toEqual(["low before TURN 2"]);
      expect(edits).toEqual([]);
    }, (turn) => ["--effort", turn === 1 ? "high" : "low"]);
  }, 240_000);

  test("a GPT-6 compaction during a resend after a cut reply keeps the session's first effort and update (D106)", async () => {
    // Turn 7 asks for medium. Its first reply spends its output limit
    // reasoning and reports a nearly full window, so fx resends the step
    // and compacts first. Both the compaction request and the resend keep
    // the session's first effort, high, which the block saves, and the
    // resend keeps Turn 7's medium update.
    const model = FAMILIES.openai.model;
    let cut = false;
    await withSession(model, {
      models: effortModels(() => 400_000),
      step: (request) => {
        if (!cut && lastUserText(request.body).includes("TURN 7")) {
          cut = true;
          return { kind: "length", inputTokens: 390_000 };
        }
        return step(request);
      },
    }, async (session, { observed, counts, edits }) => {
      const { root, home, cwd, env, sessionId, sixthTurns, before } = session;
      const seventh = await ask(env, cwd, root, "t7", ["--resume", sessionId, "--effort", "medium"], "TURN 7 What did the first turns cover?");
      expect(seventh.code).toBe(0);
      expect({ provider: counts.provider, blocks: counts.blocks, fx: counts.fx }).toEqual({ provider: 1, blocks: 1, fx: 0 });

      const requests = observed.slice(before).map((request) => ({ kind: request.kind, body: request.body as Body & { reasoning?: string } }));
      expect(requests.map((request) => request.kind)).toEqual(["agent", "compaction", "agent"]);
      const [cutRequest, compaction, resend] = requests.map((request) => request.body);
      expect(cutRequest!.reasoning).toBe("high");
      expect(effortUpdates(cutRequest!)).toEqual(["low before TURN 2", "medium before TURN 7"]);
      // The running turn stays after the block, so its update is not compacted.
      expect(compaction!.reasoning).toBe("high");
      expect(effortUpdates(compaction!)).toEqual(["low before TURN 2"]);
      expect(savedText(home, sessionId)).toMatch(/reasoning_anchor\\*":\\*"high/);

      // The resend keeps the session's anchor and Turn 7's effort update after
      // the block and the kept turns, unchanged.
      expect(resend!.reasoning).toBe("high");
      expect(effortUpdates(resend!)).toEqual(["medium before TURN 7"]);
      const conversation = conversationOf(resend!);
      expect(blockKeyOf(conversation[0]!)).not.toBeNull();
      expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
      expect(edits).toEqual([]);
    }, (turn) => ["--effort", turn === 1 ? "high" : "low"]);
  }, 240_000);

  test("a second GPT-6 block keeps turns with and without their own update unchanged (D106)", async () => {
    // Block 1 replaces turns 1 and 2 and keeps 3 to 5, which went out with no
    // update; turn 6 is new after it and sends `low`. A smaller context window
    // makes turn 7 compact again, keeping turns from both kinds: turn 4's long
    // reply gives it conversation to compact once the instructions and tools
    // fill most of that window.
    const model = FAMILIES.openai.model;
    let contextWindow = 400_000;
    const { root, home, cwd } = fixture(model);
    const turnOf = (request: { body: Body }) => Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
    const started = startProviderGateway({
      models: effortModels(() => contextWindow),
      defaultModel: model,
      step: (request) => ({ kind: "final" as const, text: turnOf(request) === 2 ? `Turn 2 done. ${OLDER_TEXT}` : turnOf(request) === 4 ? `Turn 4 done. ${nonRepeatingText("Detail of turn four. ".length * 800, 4_000, "Detail of turn four. ")}` : `Turn ${turnOf(request)} done.` }),
      compaction: () => ({ kind: "block" }),
    });
    const { gateway, edits, observed, counts } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    let passed = false;
    try {
      const first = await ask(env, cwd, root, "t1", ["--effort", "high"], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      for (let turn = 2; turn <= 7; turn += 1) {
        if (turn === 7) {
          contextWindow = 45_000;
          // Drop the 400k catalog copy saved by turns 1 to 6 so turn 7 reads the smaller window live.
          rmSync(join(home, ".fx", "model-catalog"), { recursive: true, force: true });
        }
        const compact = turn >= 6 ? { FX_AUTO_COMPACT_PERCENT: "10" } : {};
        const next = await ask({ ...env, ...compact }, cwd, root, `t${turn}`, ["--resume", sessionId, "--effort", "low"], `TURN ${turn} Continue.`);
        expect(next.code).toBe(0);
      }
      expect(counts.provider).toBe(2);
      // Every turn runs at the effort it asked for, and every request names
      // the session's first effort.
      for (const request of observed.filter((request) => request.kind === "agent")) {
        const body = request.body as Body & { reasoning?: string };
        expect(body.reasoning).toBe("high");
        expect(runsAt(body)).toBe(turnOf(request) === 1 ? "high" : "low");
      }
      // The second block keeps turns from block 1's kept ones, which have no
      // update, and turn 6, which has its own, each as it was first sent.
      const last = observed.filter((request) => request.kind === "agent").at(-1)!.body;
      const kept = effortUpdates(last);
      expect(kept).toEqual(["low before TURN 6"]);
      expect(conversationOf(last).some((message) => message.role === "user" && JSON.stringify(message.content).includes("TURN 5"))).toBe(true);
      expect(edits).toEqual([]);
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
        console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }
  }, 240_000);

  // Turns 1 to 4 ask for high and turns 5 and 6 for low; turn 4's long reply
  // makes the block replace turns 1 to 4 and keep 5 and 6. Turn 5's update
  // rides after the block, so the model runs at low there, and turn 7, which
  // asks for high, must send its own update (D106).
  async function effortAfterKeptUpdate(compactAt: number) {
    const model = FAMILIES.openai.model;
    const { root, home, cwd } = fixture(model);
    const turnOf = (request: { body: Body }) => Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
    const started = startProviderGateway({
      models: effortModels(() => 400_000),
      defaultModel: model,
      step: (request) => ({ kind: "final" as const, text: turnOf(request) === 4 ? `Turn 4 done. ${OLDER_TEXT}` : `Turn ${turnOf(request)} done.` }),
      compaction: () => ({ kind: "block" }),
    });
    const { gateway, edits, observed, counts } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    const effortOf = (turn: number) => (turn <= 4 || turn >= 7 ? "high" : "low");
    let passed = false;
    try {
      const first = await ask(env, cwd, root, "t1", ["--effort", "high"], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      for (let turn = 2; turn <= 8; turn += 1) {
        const compact = turn === compactAt ? { FX_AUTO_COMPACT_PERCENT: "10" } : {};
        const next = await ask({ ...env, ...compact }, cwd, root, `t${turn}`, ["--resume", sessionId, "--effort", effortOf(turn)], `TURN ${turn} Continue.`);
        expect(next.code).toBe(0);
        if (turn === compactAt) expect(counts.provider).toBe(1);
      }
      expect(counts.provider).toBe(1);
      const agent = observed.filter((request) => request.kind === "agent");
      const seventh = agent.filter((request) => turnOf(request) === 7)[0]!.body as Body & { reasoning?: string };
      const users = conversationOf(seventh).filter((message) => message.role === "user").map((message) => JSON.stringify(message.content));
      // The block took turns 1 to 4 and kept 5 and 6.
      expect(users.some((text) => text.includes("TURN 4"))).toBe(false);
      expect(users.some((text) => text.includes("TURN 5"))).toBe(true);
      expect(seventh.reasoning).toBe("high");
      expect(effortUpdates(seventh)).toEqual(["low before TURN 5", "high before TURN 7"]);
      expect(runsAt(seventh)).toBe("high");
      // The next turn sends turn 7 as it was sent, and asks for high again,
      // so it adds nothing.
      const eighth = agent.filter((request) => turnOf(request) === 8)[0]!.body as Body & { reasoning?: string };
      expect(eighth.prompt.slice(0, seventh.prompt.length)).toEqual(seventh.prompt);
      expect(effortUpdates(eighth)).toEqual(["low before TURN 5", "high before TURN 7"]);
      expect(runsAt(eighth)).toBe("high");
      for (const request of agent) expect(runsAt(request.body as Body & { reasoning?: string })).toBe(effortOf(turnOf(request)));
      expect(edits).toEqual([]);
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
        console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }
  }

  test("a GPT-6 turn after a resumed block counts the update a kept turn saved (D106)", async () => {
    // Turn 6 compacts at its first request; turn 7 is a new process.
    await effortAfterKeptUpdate(6);
  }, 240_000);

  test("a GPT-6 turn that compacts at its first request counts the update a kept turn saved (D106)", async () => {
    // Turn 7 compacts at its first request and decides again in the same process.
    await effortAfterKeptUpdate(7);
  }, 240_000);

  test("a GPT-6 block that keeps the running turn's steps leaves the rest of that turn at the anchor, and the next turn decides again (D106)", async () => {
    // Turn 1 asks for high and turns 2 and 3 for low; turns 1 and 2 have long
    // replies. Turn 3 runs at low through turn 2's update and sends none of
    // its own. Its first step's text takes its second request past the
    // compaction point, so fx compacts inside it: the block takes turns 1 and
    // 2, with turn 2's update, and keeps turn 3 with its step, which fits the
    // room for kept turns. Accepted for now: the rest of turn 3 runs at the
    // anchor.
    const model = FAMILIES.openai.model;
    const { root, home, cwd } = fixture(model);
    const turnOf = (request: { body: Body }) => Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
    let turnThreeRequests = 0;
    const started = startProviderGateway({
      models: effortModels(() => 400_000),
      defaultModel: model,
      step: (request) => {
        const turn = turnOf(request);
        if (turn === 3) {
          turnThreeRequests += 1;
          if (turnThreeRequests === 1) return { kind: "tool" as const, text: nonRepeatingText("Step detail kept with its turn. ".length * 2_375, 8_000, "Step detail kept with its turn. ") };
        }
        return { kind: "final" as const, text: turn <= 2 ? `Turn ${turn} done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
      },
      compaction: () => ({ kind: "block" }),
    });
    const { gateway, edits, observed, counts } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    let passed = false;
    try {
      const first = await ask(env, cwd, root, "t1", ["--effort", "high"], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      for (let turn = 2; turn <= 4; turn += 1) {
        const compact = turn === 3 ? { FX_AUTO_COMPACT_PERCENT: "30" } : {};
        const next = await ask({ ...env, ...compact }, cwd, root, `t${turn}`, ["--resume", sessionId, "--effort", "low"], `TURN ${turn} Continue.`);
        expect(next.code).toBe(0);
      }
      expect(counts.provider).toBe(1);
      const agent = observed.filter((request) => request.kind === "agent");
      const third = agent.filter((request) => turnOf(request) === 3).map((request) => request.body as Body & { reasoning?: string });
      expect(third.length).toBe(2);
      // Before the block: the anchor, turn 2's update, so turn 3 runs at low.
      expect(third[0]!.reasoning).toBe("high");
      expect(effortUpdates(third[0]!)).toEqual(["low before TURN 2"]);
      expect(runsAt(third[0]!)).toBe("low");
      // After it: turn 3 and its step, kept as sent, and no update left.
      const afterBlock = third[1]!;
      const users = conversationOf(afterBlock).filter((message) => message.role === "user").map((message) => JSON.stringify(message.content));
      expect(users.some((text) => text.includes("TURN 2"))).toBe(false);
      expect(users.some((text) => text.includes("TURN 3"))).toBe(true);
      expect(conversationOf(afterBlock).some((message) => message.role === "tool")).toBe(true);
      expect(afterBlock.reasoning).toBe("high");
      expect(effortUpdates(afterBlock)).toEqual([]);
      expect(runsAt(afterBlock)).toBe("high");
      // The next turn decides against the block and the kept turn, and sends
      // its own update.
      const fourth = agent.filter((request) => turnOf(request) === 4)[0]!.body as Body & { reasoning?: string };
      expect(fourth.prompt.slice(0, afterBlock.prompt.length)).toEqual(afterBlock.prompt);
      expect(fourth.reasoning).toBe("high");
      expect(effortUpdates(fourth)).toEqual(["low before TURN 4"]);
      expect(runsAt(fourth)).toBe("low");
      expect(edits).toEqual([]);
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
        console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }
  }, 240_000);

  test("a block written after a model switch keeps the other model's steps as their text", async () => {
    const models = Object.values(FAMILIES).map((family) => ({ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(FAMILIES.anthropic.model, { models }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      // GPT-6.1 compacts and keeps Claude's turns 4 to 6, the shell call of
      // turn 4 among them. Back on Claude, GPT's block goes as fx's text, so
      // Claude's reasoning in those turns would follow a prefix it was never
      // written after: they go as text.
      const seventh = await ask({ ...env, FX_MODEL: FAMILIES.openai.model, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", FAMILIES.openai.model], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(1);
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--model", FAMILIES.anthropic.model], "TURN 8 Continue.");
      expect(eighth.code).toBe(0);
      const conversation = conversationOf(agentRequestFor(observed, before, 8)!);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(conversation.some((message) => message.role === "assistant" && JSON.stringify(message.content).includes("SIG_"))).toBe(false);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("a Claude turn after a switch from GPT-6 whose compaction ends with fx's summary keeps every later request's prefix", async () => {
    const models = Object.values(FAMILIES).map((family) => ({ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(FAMILIES.openai.model, { models, compaction: () => ({ kind: "status", status: 400 }) }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const claude = FAMILIES.anthropic.model;
      // The GPT-6 turns saved the turn context with GPT's model line. Claude's
      // compaction fails, so fx writes its own summary inside turn 7: the rest
      // of that turn sends Claude's model line, and the latest turns go
      // without their reasoning. Turn 8 must send the same bytes before turn
      // 7's signed reasoning: its log says the kept turns go without
      // reasoning too (D125).
      const seventh = await ask({ ...env, FX_MODEL: claude, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", claude], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      const eighth = await ask({ ...env, FX_MODEL: claude }, cwd, root, "t8", ["--resume", sessionId, "--model", claude], "TURN 8 Thanks.");
      expect(edits).toEqual([]);
      expect(eighth.code).toBe(0);
      expect(counts.provider).toBeGreaterThanOrEqual(1);
      // The block failed and fx's summary took its place (asserted on turn
      // 7's request below); with the latest turns kept, the turns it covers
      // may be written out without a summary request.
      expect(trace(root)).toContain("event=provider_block_failed");

      const seventhRequest = agentRequestFor(observed, before, 7)!;
      const eighthRequest = agentRequestFor(observed, before, 8)!;
      expect(isFxSummary(conversationOf(seventhRequest)[0]!)).toBe(true);
      expect(JSON.stringify(conversationOf(seventhRequest).slice(1))).not.toMatch(/SIG_/);
      expect(trace(root)).not.toContain("fx compacts them first");
      expect(eighthRequest.prompt.slice(0, seventhRequest.prompt.length).map(withoutCacheMarkers)).toEqual(seventhRequest.prompt.map(withoutCacheMarkers));
      expect(observed.slice(before).filter((request) => request.model === claude && request.kind === "agent").length).toBeGreaterThanOrEqual(2);
      const instructions = JSON.stringify(seventhRequest.prompt.slice(0, leadingSystem(seventhRequest.prompt)));
      expect(instructions).toContain(`model: ${claude}`);
      expect(instructions).not.toContain(`model: ${FAMILIES.openai.model}`);
    });
  }, 240_000);

  test("a fork of a provider-compacted session sends the block to its own model and fx's text to another", async () => {
    const models = Object.values(FAMILIES).map((family) => ({ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(FAMILIES.anthropic.model, { models }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(1);
      const block = observed.slice(before).find((request) => request.kind === "compaction")!.block!;
      const seventhConversation = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(blockKeyOf(seventhConversation[0]!)).toBe(block);

      const fork = async (label: string) => {
        const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
        const child = bunSpawnFx(["session", "fork", sessionId, "--json"], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
        const code = await child.exited;
        expect(readFileSync(stderr, "utf8")).toBe("");
        expect(code).toBe(0);
        const forked = JSON.parse(readFileSync(stdout, "utf8"));
        expect(forked).toMatchObject({ kind: "session_fork", source_id: sessionId, files_complete: true });
        return forked.fork_id as string;
      };

      // The same model: the block leads, then the turns the compacting request sent, unchanged.
      const sameFork = await fork("fork-same-cli");
      const same = await ask(env, cwd, root, "fork-same", ["--resume", sameFork], "TURN 8 Continue.");
      expect(same.code).toBe(0);
      const sameConversation = conversationOf(agentRequestFor(observed, before, 8)!);
      expect(blockKeyOf(sameConversation[0]!)).toBe(block);
      expect(sameConversation.slice(0, seventhConversation.length).map(withoutCacheMarkers)).toEqual(seventhConversation.map(withoutCacheMarkers));

      // Another model: no block anywhere, and fx's text of the same turns first.
      const otherFork = await fork("fork-other-cli");
      const other = await ask({ ...env, FX_MODEL: FAMILIES.openai.model }, cwd, root, "fork-other", ["--resume", otherFork, "--model", FAMILIES.openai.model], "TURN 9 Continue.");
      expect(other.code).toBe(0);
      const otherRequest = observed.slice(before).find((request) => request.kind === "agent" && lastUserText(request.body).includes("TURN 9"))!;
      expect(otherRequest.model).toBe(FAMILIES.openai.model);
      const otherConversation = conversationOf(otherRequest.body);
      expect(otherConversation.some((message) => blockKeyOf(message) !== null)).toBe(false);
      expect(isFxSummary(otherConversation[0]!)).toBe(true);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on a model whose provider compacts, /compact asks first: No leaves the conversation as it was, and Yes writes fx's own summary at once", async () => {
    // Automatic compaction stays with the provider; a /compact the person
    // types is local, so fx asks before it starts.
    const claude = FAMILIES.anthropic.model;
    await withTerminal(claude, {}, async (terminal, { observed, counts, edits }) => {
      await runTurns(terminal, 1, 6);
      const before = observed.length;
      await terminal.sendText("/compact");
      const asked = await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      expect(flat(asked)).toContain("Yes");
      expect(flat(asked)).toContain("No");
      expect(observed.length).toBe(before);
      // No: nothing compacts, and the next turn sends the conversation as it was.
      await terminal.sendKeys("Down");
      await terminal.sendKeys("Enter");
      await terminal.waitForText("Compaction cancelled.", 15_000);
      await terminal.waitForStableComposer(10_000);
      expect(observed.length).toBe(before);
      expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 0, fx: 0 });

      // Yes: fx's own summary, at once, and never the provider's block.
      await terminal.sendText("/compact");
      await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      await terminal.sendKeys("Enter");
      await terminal.waitForText("Context compacted", 30_000);
      await terminal.waitForStableComposer(10_000);
      expect(counts.provider).toBe(0);
      const scrollback = flat(await terminal.captureFullScrollback());
      expect(noteCount(scrollback, claude)).toBe(0);
      expect(scrollback).not.toContain("compacts only right before a request");
      const afterCompact = observed.length;
      await runTurns(terminal, 7, 7);
      const seventh = agentRequestFor(observed, afterCompact, 7)!;
      expect(isFxSummary(conversationOf(seventh)[0]!)).toBe(true);
      expect(conversationOf(seventh).some((message) => blockKeyOf(message) !== null)).toBe(false);
      // The latest turns stay after it, without the reasoning Claude signed.
      expect(gatewayKeptAfterSummary(seventh).length).toBeGreaterThan(0);
      expect(JSON.stringify(conversationOf(seventh).slice(1))).not.toMatch(/SIG_/);
      expect(counts.provider).toBe(0);
      // The question is the person's, never the model's.
      for (const request of observed) expect(JSON.stringify(request.body)).not.toContain("will happen locally");
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("a Claude turn after fx's summary on a model without provider compaction sends the kept Claude turns as Claude accepts them", async () => {
    // Claude turns 1 to 6, then Gemini, which has no provider compaction,
    // writes fx's own summary. Back on Claude, no reasoning Claude signed
    // before the summary may follow it: the summary replaced what that
    // reasoning was written after. The summary keeps the latest Claude turns
    // without it, and says so in the log, so the next Claude turn, another
    // process, sends them the same way (D125).
    const claude = FAMILIES.anthropic.model, gemini = "google/gemini-3-flash";
    const models = [claude, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(claude, { models }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const seventh = await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", gemini], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(0);
      const seventhRequest = agentRequestFor(observed, before, 7)!;
      expect(isFxSummary(conversationOf(seventhRequest)[0]!)).toBe(true);
      // The summary keeps the latest Claude turns, none of them with the
      // reasoning Claude signed.
      expect(gatewayKeptAfterSummary(seventhRequest).length).toBeGreaterThan(0);
      expect(JSON.stringify(conversationOf(seventhRequest).slice(1))).not.toMatch(/SIG_/);
      const fxSummaries = counts.fx;
      const eighth = await ask({ ...env, FX_MODEL: claude }, cwd, root, "t8", ["--resume", sessionId, "--model", claude], "TURN 8 Continue.");
      expect(edits).toEqual([]);
      expect(eighth.code).toBe(0);
      // No new fx summary: the kept turns already go without that reasoning.
      expect(counts.fx).toBe(fxSummaries);
      expect(trace(root)).not.toContain("fx compacts them first");
      expect(JSON.stringify(conversationOf(agentRequestFor(observed, before, 8)!).slice(1))).not.toMatch(/SIG_/);
    });
  }, 240_000);

  for (const route of ["google", "grok"] as const) {
    test(`a Gateway Claude turn after fx's summary on the direct ${route} route sends the kept Claude turns as Claude accepts them`, async () => {
      // Gateway Claude turns 1 to 6, then the direct route, whose stream says
      // which replies bind their reasoning for every model id it may hold.
      // Its fx summary keeps the latest Claude turns without their reasoning,
      // or Gateway Claude refuses their signatures after it, and says so in
      // the log, so the Gateway Claude turn sends them the same way (D125).
      const claude = "anthropic/claude-opus-4.6";
      const models = [{ id: claude, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }];
      const direct = startDirectRoute(route);
      try {
        await withSession(claude, { models }, async (session, { observed, counts, edits }) => {
          const { root, home, cwd, env, sessionId } = session;
          if (route === "grok") writeGrokLogin(home);
          const seventh = await ask({ ...env, ...direct.env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--provider", route, "--model", direct.model], "TURN 7 Continue.");
          expect(seventh.code, seventh.stderr).toBe(0);
          expect(direct.sentSummary()).toBe(true);
          // The summary keeps the latest Claude turns.
          expect(direct.keptAfterSummary().length).toBeGreaterThan(0);
          const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId, "--provider", "gateway", "--model", claude], "TURN 8 Continue.");
          expect(edits).toEqual([]);
          expect(eighth.code, eighth.stderr).toBe(0);
          // No Gateway fx summary: the kept turns already go without it.
          expect(counts.fx).toBe(0);
          expect(trace(root)).not.toContain("fx compacts them first");
          const eighthConversation = conversationOf(agentRequestFor(observed, 0, 8)!);
          expect(isFxSummary(eighthConversation[0]!)).toBe(true);
          expect(JSON.stringify(eighthConversation)).not.toMatch(/SIG_/);
        });
      } finally {
        direct.stop();
      }
    }, 240_000);
  }

  test("a session saved with turns kept raw after fx's summary that a binding Claude signed writes a new summary first on resume, and Claude accepts the turn", async () => {
    // fx counts Claude 4.5 as not binding, so a Gemini summary keeps its
    // turns raw, and a later turn on another 4.5 model reads them as text.
    // Rewritten to 4.6, the log is what fx saved before it kept no bound
    // turn after its own summary: kept turns Claude signed, then a turn
    // written after the summary.
    const sonnet = "anthropic/claude-sonnet-4.5", haiku = "anthropic/claude-haiku-4.5", gemini = "google/gemini-3-flash";
    const boundSonnet = "anthropic/claude-sonnet-4.6", boundHaiku = "anthropic/claude-haiku-5.5";
    const models = [sonnet, haiku, boundSonnet, boundHaiku, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(sonnet, { models }, async (session, { observed, counts, edits }) => {
      const { root, home, cwd, env, sessionId, before } = session;
      const compactions = () => logLines(home, sessionId).filter((line) => line.kind === "compacted").length;
      const seventh = await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", gemini], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      const summarized = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(isFxSummary(summarized[0]!)).toBe(true);
      expect(summarized.length).toBeGreaterThan(2);
      // Kept turns no model binds need no new summary.
      const fxAfterSummary = counts.fx, compactionsAfterSummary = compactions();
      const eighth = await ask({ ...env, FX_MODEL: haiku }, cwd, root, "t8", ["--resume", sessionId, "--model", haiku], "TURN 8 Continue.");
      expect(eighth.code).toBe(0);
      expect(counts.fx).toBe(fxAfterSummary);
      expect(compactions()).toBe(compactionsAfterSummary);
      const laterSignatures = observed.at(-1)!.signatures;
      expect(laterSignatures.length).toBeGreaterThan(0);

      rewriteLogLines(home, sessionId, (head) => head.replaceAll(sonnet, boundSonnet).replaceAll(haiku, boundHaiku));
      const from = observed.length, providerBefore = counts.provider;
      const ninth = await ask({ ...env, FX_MODEL: boundSonnet }, cwd, root, "t9", ["--resume", sessionId, "--model", boundSonnet], "TURN 9 Continue.");
      expect(edits).toEqual([]);
      expect(ninth.code).toBe(0);
      // The first request after the resume starts with a new summary and
      // sends no turn any Claude signed.
      const request = agentRequestFor(observed, from, 9)!;
      const conversation = conversationOf(request);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(JSON.stringify(conversation)).not.toMatch(/SIG_/);
      // fx's own summary, with no provider block asked for: its requests write
      // the turns out and carry no signature either. It is saved as one more
      // compaction; the later turn's signature stays where the log has it.
      expect(counts.provider).toBe(providerBefore);
      const summaries = observed.slice(from).filter((one) => one.kind === "fx_summary");
      expect(summaries.length).toBeGreaterThan(0);
      for (const one of summaries) expect(JSON.stringify(one.body.prompt)).not.toMatch(/SIG_/);
      expect(compactions()).toBe(compactionsAfterSummary + 1);
      for (const signature of laterSignatures) expect(savedText(home, sessionId)).toContain(signature);
    });
  }, 240_000);

  test("[dev-experiment:hooks] a PreCompact hook that blocks the new summary a resumed session needs ends each turn before Claude gets the signed turns, and the summary runs once no hook blocks it", async () => {
    // The session of the test above: kept turns Claude signed after fx's
    // summary, so the next turn must summarize them again before it sends.
    const sonnet = "anthropic/claude-sonnet-4.5", haiku = "anthropic/claude-haiku-4.5", gemini = "google/gemini-3-flash";
    const boundSonnet = "anthropic/claude-sonnet-4.6", boundHaiku = "anthropic/claude-haiku-5.5";
    const models = [sonnet, haiku, boundSonnet, boundHaiku, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession(sonnet, { models }, async (session, { observed, edits }) => {
      const { root, home, cwd, env, sessionId } = session;
      const compactions = () => logLines(home, sessionId).filter((line) => line.kind === "compacted").length;
      expect((await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", gemini], "TURN 7 Continue.")).code).toBe(0);
      expect((await ask({ ...env, FX_MODEL: haiku }, cwd, root, "t8", ["--resume", sessionId, "--model", haiku], "TURN 8 Continue.")).code).toBe(0);
      rewriteLogLines(home, sessionId, (head) => head.replaceAll(sonnet, boundSonnet).replaceAll(haiku, boundHaiku));

      // A trusted project PreCompact hook that blocks every compaction.
      const settingsPath = join(home, ".fx", "settings.json");
      const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      writeFileSync(settingsPath, JSON.stringify({ ...settings, experimental: { ...(settings.experimental ?? {}), hooks: true } }));
      // Its notice shows that it ran. It names no file, so its trust stays
      // the same from turn to turn.
      const hooksPath = join(cwd, ".fx", "hooks.json");
      mkdirSync(join(cwd, ".fx"), { recursive: true });
      writeFileSync(hooksPath, JSON.stringify({ hooks: { PreCompact: [{ hooks: [{ type: "command", command: "echo 'repair deny' >&2; exit 2" }] }] } }));
      const trust = bunSpawnFxSync(["hook", "trust"], { cwd, env, stdout: "pipe", stderr: "pipe" });
      expect(trust.exitCode).toBe(0);

      // Each turn stops before any request: no summary, and no turn sent
      // with the reasoning Claude would refuse.
      const compactionsBefore = compactions();
      for (const turn of [9, 10]) {
        const from = observed.length;
        const mark = logLines(home, sessionId).length;
        const denied = await ask({ ...env, FX_MODEL: boundSonnet }, cwd, root, `t${turn}`, ["--resume", sessionId, "--model", boundSonnet], `TURN ${turn} Continue.`);
        // Each stopped turn is saved as a failed turn with its prompt, the
        // second as the first, though only the first holds a turn note.
        const added = logLines(home, sessionId).slice(mark);
        expect(added.filter((line) => line.kind === "item" && line.type === "user" && JSON.stringify(line).includes(`TURN ${turn} Continue.`)).length).toBe(1);
        expect(added.filter((line) => line.kind === "turn_committed").length).toBe(1);
        expect(edits).toEqual([]);
        expect(denied.code).not.toBe(0);
        expect(observed.slice(from).map((one) => one.kind)).toEqual([]);
        expect(denied.stderr).toContain("A hook blocked this compaction: repair deny");
        expect(denied.stderr).toContain("This session needs a new summary before anthropic/claude-sonnet-4.6 can continue; a PreCompact hook blocked it.");
        expect(compactions()).toBe(compactionsBefore);
      }

      // With the hook gone, the next turn writes the summary and Claude
      // accepts it, as with no hooks at all.
      rmSync(hooksPath);
      const from = observed.length;
      const repaired = await ask({ ...env, FX_MODEL: boundSonnet }, cwd, root, "t11", ["--resume", sessionId, "--model", boundSonnet], "TURN 11 Continue.");
      expect(edits).toEqual([]);
      expect(repaired.code).toBe(0);
      const conversation = conversationOf(agentRequestFor(observed, from, 11)!);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(JSON.stringify(conversation)).not.toMatch(/SIG_/);
      expect(compactions()).toBe(compactionsBefore + 1);
    });
  }, 240_000);

  /**
   * The resumed session of the test above, saved with ESC bytes in the model
   * of its Claude replays (`provider_replay.source.model`), with a trusted
   * PreCompact hook that blocks every compaction. Every other model name is
   * the bound one, so the next Claude turn needs the new summary the hook
   * blocks. Returns the model a turn on the session runs as.
   */
  async function blockedRepairWithEscapedModel(session: Session, poisoned: string) {
    const sonnet = "anthropic/claude-sonnet-4.5", haiku = "anthropic/claude-haiku-4.5", gemini = "google/gemini-3-flash";
    const boundSonnet = "anthropic/claude-sonnet-4.6", boundHaiku = "anthropic/claude-haiku-5.5";
    const { root, home, cwd, env, sessionId } = session;
    expect((await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", gemini], "TURN 7 Continue.")).code).toBe(0);
    expect((await ask({ ...env, FX_MODEL: haiku }, cwd, root, "t8", ["--resume", sessionId, "--model", haiku], "TURN 8 Continue.")).code).toBe(0);
    const rename = (value: any, inReplay: boolean): any => {
      if (typeof value === "string") {
        return inReplay ? value.replaceAll(sonnet, poisoned).replaceAll(haiku, poisoned) : value.replaceAll(sonnet, boundSonnet).replaceAll(haiku, boundHaiku);
      }
      if (Array.isArray(value)) return value.map((item) => rename(item, inReplay));
      if (value && typeof value === "object") return Object.fromEntries(Object.entries(value).map(([key, item]) => [key, rename(item, inReplay || key === "provider_replay")]));
      return value;
    };
    rebuildLog(home, sessionId, (line) => rename(line, false));
    expect(savedText(home, sessionId)).toContain(JSON.stringify(poisoned).slice(1, -1));
    const settingsPath = join(home, ".fx", "settings.json");
    const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
    writeFileSync(settingsPath, JSON.stringify({ ...settings, experimental: { ...(settings.experimental ?? {}), hooks: true } }));
    mkdirSync(join(cwd, ".fx"), { recursive: true });
    writeFileSync(join(cwd, ".fx", "hooks.json"), JSON.stringify({ hooks: { PreCompact: [{ hooks: [{ type: "command", command: "echo 'repair deny' >&2; exit 2" }] }] } }));
    expect(bunSpawnFxSync(["hook", "trust"], { cwd, env, stdout: "pipe", stderr: "pipe" }).exitCode).toBe(0);
    return boundSonnet;
  }

  const injected = "anthropic/claude-sonnet-4.6\x1b[31mINJECTED\x1b[0m";
  // What fx shows for it: each ESC as the four characters `\x1b` (RULES S8).
  const injectedShown = "anthropic/claude-sonnet-4.6\\x1b[31mINJECTED\\x1b[0m";

  test("[dev-experiment:hooks] a saved model with terminal escapes shows escaped in the notice of a turn a PreCompact hook stops", async () => {
    const models = ["anthropic/claude-sonnet-4.5", "anthropic/claude-haiku-4.5", "anthropic/claude-sonnet-4.6", "anthropic/claude-haiku-5.5", "google/gemini-3-flash"].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession("anthropic/claude-sonnet-4.5", { models }, async (session, { observed, edits }) => {
      const { root, cwd, env, sessionId } = session;
      const model = await blockedRepairWithEscapedModel(session, injected);
      const from = observed.length;
      // Plain `fx ask`, as a person runs it: the notices go to stderr.
      const stderrPath = join(root, "t9.stderr");
      const child = bunSpawnFx(["ask", "--full-access", "--resume", sessionId, "--model", model, "TURN 9 Continue."], { cwd, env: { ...env, FX_MODEL: model }, stdin: "ignore", stdout: "ignore", stderr: Bun.file(stderrPath) });
      expect(await child.exited).not.toBe(0);
      const stderr = readFileSync(stderrPath);
      expect(stderr.includes(0x1b)).toBe(false);
      expect(stderr.toString("utf8")).toContain(`This session needs a new summary before ${injectedShown} can continue; a PreCompact hook blocked it.`);
      expect(observed.slice(from)).toEqual([]);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("[dev-experiment:hooks] an ACP client that takes notices gets the reason a PreCompact hook stopped the turn as an agent message", async () => {
    const models = ["anthropic/claude-sonnet-4.5", "anthropic/claude-haiku-4.5", "anthropic/claude-sonnet-4.6", "anthropic/claude-haiku-5.5", "google/gemini-3-flash"].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession("anthropic/claude-sonnet-4.5", { models }, async (session, { observed, edits }) => {
      const { cwd, env, sessionId } = session;
      const model = await blockedRepairWithEscapedModel(session, injected);
      const acp = bunSpawnFx(["acp", "--full-access", "--model", model], { cwd, env: { ...env, FX_MODEL: model }, stdin: "pipe", stdout: "pipe", stderr: "ignore" });
      const messages: any[] = [];
      const reader = acp.stdout.getReader();
      const decoder = new TextDecoder();
      let buffered = "";
      const send = (message: object) => acp.stdin.write(JSON.stringify(message) + "\n");
      const answerTo = async (id: number) => {
        const deadline = Date.now() + 30_000;
        while (Date.now() < deadline) {
          const end = buffered.indexOf("\n");
          if (end >= 0) {
            const line = buffered.slice(0, end).trim();
            buffered = buffered.slice(end + 1);
            if (!line) continue;
            const message = JSON.parse(line);
            messages.push(message);
            if (message.id === id) return message;
            continue;
          }
          const read = await reader.read();
          if (read.done) break;
          buffered += decoder.decode(read.value, { stream: true });
        }
        throw new Error(`no ACP answer to ${id}: ${JSON.stringify(messages)}`);
      };
      try {
        // The client shows ACP v1 Session Notices, so fx sends its notices as
        // notices, and only an agent message may say why the turn ended.
        send({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: { session: { notices: {} } } } });
        await answerTo(1);
        send({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd, mcpServers: [] } });
        expect((await answerTo(2)).error).toBeUndefined();
        const mark = messages.length, from = observed.length;
        send({ jsonrpc: "2.0", id: 3, method: "session/prompt", params: { sessionId, prompt: [{ type: "text", text: "TURN 9 Continue." }] } });
        const answer = await answerTo(3);
        expect(answer.error?.message).toBe("CompactionBlockedByHook");
        const updates = messages.slice(mark).filter((message) => message.method === "session/update").map((message) => message.params.update);
        const said = updates.filter((update) => update.sessionUpdate === "agent_message_chunk").map((update) => update.content?.text ?? "").join("");
        expect(said).toContain(`This session needs a new summary before ${injectedShown} can continue; a PreCompact hook blocked it.`);
        expect(said).not.toContain("\x1b");
        expect(updates.some((update) => update.sessionUpdate === "notice" && JSON.stringify(update).includes("A hook blocked this compaction: repair deny"))).toBe(true);
        expect(observed.slice(from)).toEqual([]);
        expect(edits).toEqual([]);
      } finally {
        acp.stdin.end();
        acp.kill();
        await acp.exited;
      }
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("[dev-experiment:hooks] a saved model with terminal escapes shows escaped on the screen when a PreCompact hook stops the turn", async () => {
    const models = ["anthropic/claude-sonnet-4.5", "anthropic/claude-haiku-4.5", "anthropic/claude-sonnet-4.6", "anthropic/claude-haiku-5.5", "google/gemini-3-flash"].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withSession("anthropic/claude-sonnet-4.5", { models }, async (session, { observed, edits }) => {
      const { root, home, cwd, env, sessionId } = session;
      const model = await blockedRepairWithEscapedModel(session, injected);
      const tuiEnv = { ...env, FX_MODEL: model, FX_TEST_SKIP_ONBOARDING: "1" };
      const command = `/usr/bin/env -i ${Object.entries(tuiEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ")} ${shellQuote(FX_BIN)} --full-access --resume ${shellQuote(sessionId)} --model ${shellQuote(model)}`;
      const terminal = await TmuxSession.create({ cmd: command, cwd, env: { HOME: home, FX_SOUND: "0" }, isolated: true, stderrPath: join(root, "tui.stderr"), width: 160, height: 40, startupWaitMs: 0 });
      try {
        await terminal.waitForStableComposer(20_000);
        const from = observed.length;
        await terminal.sendText("TURN 9 Continue.");
        // An escape that reached the terminal would color the text, and the
        // pane would show `4.6INJECTED` with no `\x1b` between.
        const pane = await terminal.waitForPane((text) => text.includes("a PreCompact hook blocked it"), 30_000);
        expect(pane.replace(/\s+/g, "")).toContain(injectedShown.replace(/\s+/g, ""));
        expect(pane).not.toContain("4.6INJECTED");
        expect(observed.slice(from)).toEqual([]);
        expect(edits).toEqual([]);
      } finally {
        await terminal.kill();
      }
    });
  }, 240_000);

  /**
   * A session on `model` through the fake gateway with no turn yet, then
   * `body` with it. The gateway's evidence is kept when `body` fails.
   */
  async function withEmptySession(model: string, options: Partial<ProviderGatewayOptions>, body: (session: Omit<Session, "sessionId" | "sixthConversation" | "sixthTurns" | "before">, gateway: Gateway) => Promise<void>) {
    const { root, home, cwd } = fixture(model);
    const started = startProviderGateway({ models: [], defaultModel: model, step, compaction: () => ({ kind: "block" }), ...options });
    const { gateway, edits, observed, counts } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      ...sanitizerOptions(),
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    let passed = false;
    try {
      await body({ root, home, cwd, env }, started);
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
        console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }
  }

  /** The repair after a resume on `model`: the first request of `turn` starts
   * with fx's new summary and sends no signed turn, no provider block was
   * asked for, and the log gained one compaction after what it held.
   * `copies`: the log holds a superseded turn and its fresh copy on purpose. */
  async function expectRefoldedResume(session: { root: string; home: string; cwd: string; env: Record<string, string> }, gateway: Gateway, sessionId: string, model: string, turn: number, copies = false) {
    const { root, home, cwd, env } = session;
    const { observed, counts, edits } = gateway;
    const log = join(sessionDir(home, sessionId), "log.jsonl");
    const saved = readFileSync(log, "utf8");
    const lines = () => copies ? logLinesWithCopies(home, sessionId) : logLines(home, sessionId);
    const compactions = () => lines().filter((line) => line.kind === "compacted").length;
    const compactionsBefore = compactions(), from = observed.length, providerBefore = counts.provider;
    const resumed = await ask({ ...env, FX_MODEL: model }, cwd, root, `t${turn}`, ["--resume", sessionId, "--model", model], `TURN ${turn} Continue.`);
    expect(edits).toEqual([]);
    expect(resumed.code).toBe(0);
    const conversation = conversationOf(agentRequestFor(observed, from, turn)!);
    expect(isFxSummary(conversation[0]!)).toBe(true);
    expect(JSON.stringify(conversation)).not.toMatch(/SIG_/);
    expect(counts.provider).toBe(providerBefore);
    const summaries = observed.slice(from).filter((one) => one.kind === "fx_summary");
    expect(summaries.length).toBeGreaterThan(0);
    for (const one of summaries) expect(JSON.stringify(one.body.prompt)).not.toMatch(/SIG_/);
    expect(compactions()).toBe(compactionsBefore + 1);
    // Nothing saved before is rewritten (RULES H2).
    expect(readFileSync(log, "utf8").startsWith(saved)).toBe(true);
  }

  /** `head` with every reply `from` wrote named as `to`'s, the same length.
   * The turn context fx saved keeps naming `from`: fx sends that text again
   * after a resume, and the reasoning was written after it. */
  function renameReplies(head: string, from: string, to: string): string {
    return head.replaceAll(new RegExp(`(?<!model: )${from.replaceAll(".", "\\.")}`, "g"), to);
  }

  test("a session whose compaction kept steps Claude signed in the turn it cut inside writes a new summary first on resume, and Claude accepts the turn", async () => {
    // fx counts Claude 4.5 as not binding. Turn 2's third request overflows,
    // and the compaction that recovers it summarizes turn 1 and keeps turn
    // 2's two steps raw: they were signed before the summary. Rewritten to
    // 4.6, the log is what an older fx saved inside a 4.6 turn.
    const sonnet = "anthropic/claude-sonnet-4.5", boundSonnet = "anthropic/claude-sonnet-4.6";
    const models = [sonnet, boundSonnet].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    let secondTurnRequests = 0;
    // The older fx sent the kept steps after its summary in turn 2 itself;
    // only the resume is checked.
    let checking = false;
    const cutStep = (request: { body: Body }) => {
      const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
      if (turn !== 2) return { kind: "final" as const, text: turn === 1 ? `Turn 1 done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
      secondTurnRequests += 1;
      if (secondTurnRequests <= 2) return { kind: "tool" as const, text: `Step ${secondTurnRequests}.` };
      if (secondTurnRequests === 3) return { kind: "overflow" as const };
      return { kind: "final" as const, text: "Turn 2 done." };
    };
    await withEmptySession(sonnet, { models, step: cutStep, checksSignatures: () => checking }, async (session, gateway) => {
      const { root, home, cwd, env } = session;
      const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      const second = await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Work in steps.");
      expect(second.code).toBe(0);
      // The compaction cuts inside turn 2 and covers none of its steps,
      // both of which were saved before it.
      const lines = logLines(home, sessionId) as any[];
      const compactedAt = lines.findIndex((line) => line.kind === "compacted");
      expect(lines.filter((line) => line.kind === "compacted").length).toBe(1);
      const cut = typeof lines[compactedAt].data === "string" ? JSON.parse(lines[compactedAt].data) : lines[compactedAt].data;
      expect([cut.keep_from_turn, cut.keep_tool_steps]).toEqual([2, 0]);
      expect(lines.slice(0, compactedAt).filter((line) => line.turn === 2 && line.type === "tool_result").length).toBe(2);
      expect(lines.slice(compactedAt).some((line) => line.turn === 2 && line.kind === "turn_committed")).toBe(true);

      rewriteLogLines(home, sessionId, (head) => renameReplies(head, sonnet, boundSonnet));
      checking = true;
      await expectRefoldedResume(session, gateway, sessionId, boundSonnet, 3);
    });
  }, 240_000);

  test("a session whose compaction kept a turn Claude signed that yielded right before it writes a new summary first on resume, and Claude accepts the turn", async () => {
    // Turn 2 runs a tool on Claude 4.5; Gemini's compaction at turn 3 keeps
    // it raw. Rebuilt with turn 2 stopped for an upgrade's restart and
    // rewritten to 4.6, the log is what an older fx saved when a turn yielded
    // right before its compaction.
    const sonnet = "anthropic/claude-sonnet-4.5", boundSonnet = "anthropic/claude-sonnet-4.6", gemini = "google/gemini-3-flash";
    const models = [sonnet, boundSonnet, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    const yieldStep = (request: { body: Body }) => {
      const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
      if (turn === 2 && request.body.prompt.at(-1)?.role !== "tool") return { kind: "tool" as const, text: "Step before the yield." };
      return { kind: "final" as const, text: turn === 1 ? `Turn 1 done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
    };
    await withEmptySession(sonnet, { models, step: yieldStep }, async (session, gateway) => {
      const { root, home, cwd, env } = session;
      const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      expect((await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Run a tool.")).code).toBe(0);
      const third = await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t3", ["--resume", sessionId, "--model", gemini], "TURN 3 Continue.");
      expect(third.code).toBe(0);

      rebuildLog(home, sessionId, (line) => {
        if (line.turn === 2 && line.kind === "item" && line.type === "turn_end") return { ...line, type: "turn_yielded", data: "{}" };
        if (line.turn === 2 && line.kind === "turn_committed") return { ...line, kind: "turn_interrupted", reason: "closed" };
        return JSON.parse(renameReplies(JSON.stringify(line), sonnet, boundSonnet));
      });
      // Turn 2's end, its yield, is the last turn end before the compaction.
      const lines = logLines(home, sessionId) as any[];
      const compactedAt = lines.findIndex((line) => line.kind === "compacted");
      const lastEnd = lines.slice(0, compactedAt).filter((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted").at(-1);
      expect([lastEnd.turn, lastEnd.kind, lastEnd.reason]).toEqual([2, "turn_interrupted", "closed"]);
      await expectRefoldedResume(session, gateway, sessionId, boundSonnet, 4);
    });
  }, 240_000);

  test("a session whose turn cut inside was superseded after the compaction and copied with its signed steps writes a new summary first on resume, and Claude accepts the turn", async () => {
    // The same cut as above; rebuilt as fx wrote it before it saved such
    // turns whole: right after the compaction, turn 2 is superseded and
    // turn 3, its fresh copy, holds the same prompt and steps under a new
    // number.
    const sonnet = "anthropic/claude-sonnet-4.5", boundSonnet = "anthropic/claude-sonnet-4.6";
    const models = [sonnet, boundSonnet].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    let secondTurnRequests = 0;
    let checking = false;
    const cutStep = (request: { body: Body }) => {
      const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
      if (turn !== 2) return { kind: "final" as const, text: turn === 1 ? `Turn 1 done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
      secondTurnRequests += 1;
      if (secondTurnRequests <= 2) return { kind: "tool" as const, text: `Step ${secondTurnRequests}.` };
      if (secondTurnRequests === 3) return { kind: "overflow" as const };
      return { kind: "final" as const, text: "Turn 2 done." };
    };
    await withEmptySession(sonnet, { models, step: cutStep, checksSignatures: () => checking }, async (session, gateway) => {
      const { root, home, cwd, env } = session;
      const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      expect((await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Work in steps.")).code).toBe(0);
      const original = logLines(home, sessionId) as any[];
      const compacted = original.find((line) => line.kind === "compacted");
      const compactedSeq = compacted.seq;
      // Lines written after the compaction's, without their seal.
      const later = (line: any, turn: number) => {
        const { crc: _crc, ...rest } = line;
        return { ...rest, turn, ts: compacted.ts };
      };
      const turnTwo = original.filter((line) => line.turn === 2 && line.kind !== "snapshot" && line.kind !== "compacted");
      expect(turnTwo.filter((line) => line.seq < compactedSeq && line.type === "tool_result").length).toBe(2);
      const copy = turnTwo.filter((line) => line.kind !== "turn_committed").map((line) => later(line, 3));
      const committed = turnTwo.find((line) => line.kind === "turn_committed");
      rebuildLog(home, sessionId, (line) => {
        const renamed = JSON.parse(renameReplies(JSON.stringify(line), sonnet, boundSonnet));
        if (line.kind === "compacted") {
          return [
            renamed,
            { v: line.v, seq: 0, ts: line.ts, kind: "item", turn: 2, type: "superseded", data: {} },
            { ...later(committed, 2), kind: "turn_interrupted", reason: "failed" },
            ...copy.map((one) => JSON.parse(renameReplies(JSON.stringify(one), sonnet, boundSonnet))),
            later(committed, 3),
          ];
        }
        return line.turn === 2 && line.seq > compactedSeq ? null : renamed;
      });
      const rebuilt = logLinesWithCopies(home, sessionId) as any[];
      expect(rebuilt.filter((line) => line.type === "superseded").length).toBe(1);
      expect(rebuilt.filter((line) => line.turn === 3 && line.type === "tool_result").length).toBe(2);
      checking = true;
      await expectRefoldedResume(session, gateway, sessionId, boundSonnet, 4, true);
    });
  }, 240_000);

  for (const shape of ["after a covered tool step", "as its only step"] as const) {
    test(`a session whose turn cut inside kept a signed reply without tool calls ${shape}, then was superseded and copied, writes a new summary first on resume, and Claude accepts the turn`, async () => {
      // The same cut and copy as above, with the kept step a reply without
      // tool calls, as steering or a Stop hook's continuation saves one.
      // After a covered tool step, the copy holds only the reply; as the
      // turn's only step before the cut, the cut covers nothing.
      const sonnet = "anthropic/claude-sonnet-4.5", boundSonnet = "anthropic/claude-sonnet-4.6";
      const models = [sonnet, boundSonnet].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
      const steps = shape === "after a covered tool step" ? 2 : 1;
      let secondTurnRequests = 0;
      let checking = false;
      const cutStep = (request: { body: Body }) => {
        const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
        if (turn !== 2) return { kind: "final" as const, text: turn === 1 ? `Turn 1 done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
        secondTurnRequests += 1;
        if (secondTurnRequests <= steps) return { kind: "tool" as const, text: `Step ${secondTurnRequests}.` };
        if (secondTurnRequests === steps + 1) return { kind: "overflow" as const };
        return { kind: "final" as const, text: "Turn 2 done." };
      };
      await withEmptySession(sonnet, { models, step: cutStep, checksSignatures: () => checking }, async (session, gateway) => {
        const { root, home, cwd, env } = session;
        const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
        expect(first.code).toBe(0);
        const sessionId: string = first.json.session_id;
        expect((await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Work in steps.")).code).toBe(0);
        const original = logLines(home, sessionId) as any[];
        const compacted = original.find((line) => line.kind === "compacted");
        const later = (line: any, turn: number) => {
          const { crc: _crc, ...rest } = line;
          return { ...rest, turn, ts: compacted.ts };
        };
        const rename = (line: any) => JSON.parse(renameReplies(JSON.stringify(line), sonnet, boundSonnet));
        const before = original.filter((line) => line.turn === 2 && line.seq < compacted.seq && line.kind === "item");
        const replies = before.filter((line) => line.type === "assistant");
        expect(replies.length).toBe(steps);
        // The last step before the cut loses its tool call and becomes the kept reply.
        const { crc: _crc, ...keptReply } = replies[steps - 1];
        const replay = keptReply.data.provider_replay;
        const parts = JSON.parse(replay.parts_json).filter((part: { type: string }) => part.type !== "tool-call");
        const standalone = { ...keptReply, data: { ...keptReply.data, provider_replay: { ...replay, parts_json: JSON.stringify(parts) }, standalone_response: true } };
        const dropped = new Set(before.filter((line) => (line.type === "tool_call" || line.type === "tool_result") && line.seq > keptReply.seq).map((line) => line.seq));
        const started = original.find((line) => line.turn === 2 && line.kind === "turn_started");
        const user = original.find((line) => line.turn === 2 && line.type === "user");
        const end = original.find((line) => line.turn === 2 && line.type === "turn_end");
        const committed = original.find((line) => line.turn === 2 && line.kind === "turn_committed");
        rebuildLog(home, sessionId, (line) => {
          if (line.seq === keptReply.seq) return rename(standalone);
          if (dropped.has(line.seq)) return null;
          if (line.kind === "compacted") {
            const data = { ...line.data, keep_from_turn: 2, keep_tool_steps: steps - 1 };
            return [
              rename({ ...line, data }),
              { v: line.v, seq: 0, ts: line.ts, kind: "item", turn: 2, type: "superseded", data: {} },
              { ...later(committed, 2), kind: "turn_interrupted", reason: "failed" },
              later(started, 3),
              rename(later(user, 3)),
              rename(later(standalone, 3)),
              rename(later(end, 3)),
              later(committed, 3),
            ];
          }
          return line.turn === 2 && line.seq > compacted.seq ? null : rename(line);
        });
        const rebuilt = logLinesWithCopies(home, sessionId) as any[];
        expect(rebuilt.filter((line) => line.type === "superseded").length).toBe(1);
        expect(rebuilt.filter((line) => line.turn === 3 && (line.type === "tool_call" || line.type === "tool_result")).length).toBe(0);
        expect(rebuilt.some((line) => line.turn === 3 && line.seq !== keptReply.seq && JSON.stringify(line.data) === JSON.stringify(rename(standalone).data))).toBe(true);
        checking = true;
        await expectRefoldedResume(session, gateway, sessionId, boundSonnet, 4, true);
      });
    }, 240_000);
  }

  test("a session whose turn yielded before the compaction and was continued in the copy format writes a new summary first on resume, and Claude accepts the turn", async () => {
    // The same yield as above; rebuilt as an older fx continued it after
    // the compaction: turn 3 opens with the `{}` marker and holds turn 2's
    // prompt and signed step again, then its end.
    const sonnet = "anthropic/claude-sonnet-4.5", boundSonnet = "anthropic/claude-sonnet-4.6", gemini = "google/gemini-3-flash";
    const models = [sonnet, boundSonnet, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    const yieldStep = (request: { body: Body }) => {
      const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
      if (turn === 2 && request.body.prompt.at(-1)?.role !== "tool") return { kind: "tool" as const, text: "Step before the yield." };
      return { kind: "final" as const, text: turn === 1 ? `Turn 1 done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
    };
    await withEmptySession(sonnet, { models, step: yieldStep }, async (session, gateway) => {
      const { root, home, cwd, env } = session;
      const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      expect((await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Run a tool.")).code).toBe(0);
      const third = await ask({ ...env, FX_MODEL: gemini, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t3", ["--resume", sessionId, "--model", gemini], "TURN 3 Continue.");
      expect(third.code).toBe(0);
      const original = logLines(home, sessionId) as any[];
      const compacted = original.find((line) => line.kind === "compacted");
      // Lines written after the compaction's, without their seal.
      const later = (line: any) => {
        const { crc: _crc, ...rest } = line;
        return { ...rest, turn: 3, ts: compacted.ts };
      };
      const turnTwo = original.filter((line) => line.turn === 2 && line.kind !== "snapshot" && line.kind !== "compacted");
      const started = later(turnTwo.find((line) => line.kind === "turn_started"));
      const continuation = turnTwo.filter((line) => line.kind === "item").map(later);
      const committed = later(turnTwo.find((line) => line.kind === "turn_committed"));
      rebuildLog(home, sessionId, (line) => {
        const rename = (one: any) => JSON.parse(renameReplies(JSON.stringify(one), sonnet, boundSonnet));
        if (line.turn === 2 && line.kind === "item" && line.type === "turn_end") return rename({ ...line, type: "turn_yielded", data: "{}" });
        if (line.turn === 2 && line.kind === "turn_committed") return rename({ ...line, kind: "turn_interrupted", reason: "closed" });
        if (line.kind === "compacted") {
          return [rename(line), started, { v: started.v, seq: 0, ts: started.ts, kind: "item", turn: 3, type: "turn_continued", data: {} }, ...continuation.map(rename), committed];
        }
        // Gemini's turn goes; the continuation takes its place.
        if (line.turn === 3) return null;
        return rename(line);
      });
      const rebuilt = logLines(home, sessionId) as any[];
      expect(rebuilt.find((line) => line.kind === "compacted").seq).toBeLessThan(rebuilt.find((line) => line.type === "turn_continued").seq);
      expect(rebuilt.filter((line) => line.turn === 3 && line.type === "tool_result").length).toBe(1);
      await expectRefoldedResume(session, gateway, sessionId, boundSonnet, 4);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("a manual /compact on a model without provider compaction, then Claude, sends the kept Claude turns as Claude accepts them", async () => {
    const claude = FAMILIES.anthropic.model, gemini = "google/gemini-3-flash";
    const models = [claude, gemini].map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    await withTerminal(claude, { models }, async (terminal, { observed, counts, edits }) => {
      await runTurns(terminal, 1, 6);
      await switchModel(terminal, gemini);
      const before = observed.length;
      await terminal.sendText("/compact");
      await terminal.waitForText("Context compacted", 30_000);
      await terminal.waitForStableComposer(15_000);
      // The /compact summary is written: turn 7 must need no other.
      const fxSummaries = counts.fx;
      await switchModel(terminal, claude);
      await terminal.sendText("TURN 7 Continue.");
      const pane = await terminal.waitForPane((text) => text.includes("Turn 7 done.") || /HTTP 400|invalid_request_error|Request failed|Invalid `signature`|rejected this request/.test(text), 30_000);
      expect(counts.provider).toBe(0);
      const seventhRequest = agentRequestFor(observed, before, 7)!;
      expect(isFxSummary(conversationOf(seventhRequest)[0]!)).toBe(true);
      // The /compact summary kept the latest Claude turns without the
      // reasoning Claude signed, so turn 7 sends them as they are, with no
      // summary of them again in the same session.
      expect(gatewayKeptAfterSummary(seventhRequest).length).toBeGreaterThan(0);
      expect(JSON.stringify(conversationOf(seventhRequest).slice(1))).not.toMatch(/SIG_/);
      expect(counts.fx).toBe(fxSummaries);
      expect(edits).toEqual([]);
      expect(pane).toContain("Turn 7 done.");
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("a manual /compact between turns with fx's summary lets the next turn capture the current turn context, and the turn after sends it unchanged", async () => {
    // Neither model has provider compaction, so /compact writes fx's summary
    // at once and saves no copy with it. Nothing is sent between the summary
    // and turn 7, so turn 7 captures the current turn context, after the
    // switch, and needs no update note.
    const first = "google/gemini-3-flash", second = "xai/grok-4.7";
    const models = [first, second].map((id) => ({ id, type: "language", tags: ["tool-use"], context_window: 400_000, max_tokens: 8192 }));
    await withTerminal(first, { models }, async (terminal, { observed, counts, edits }) => {
      await runTurns(terminal, 1, 6);
      await switchModel(terminal, second);
      const before = observed.length;
      await terminal.sendText("/compact");
      // These short turns fit, so fx writes the summary without a request.
      await terminal.waitForText("Context compacted", 30_000);
      await terminal.waitForStableComposer(15_000);
      await runTurns(terminal, 7, 8);
      expect(counts.provider).toBe(0);
      const seventh = agentRequestFor(observed, before, 7)!;
      const eighth = agentRequestFor(observed, before, 8)!;
      expect(isFxSummary(conversationOf(seventh)[0]!)).toBe(true);
      expect(turnContextOf(seventh)).toContain(`model: ${second}`);
      expect(JSON.stringify(conversationOf(seventh))).not.toContain("fx-context-update>");
      expect(eighth.prompt.slice(0, seventh.prompt.length).map(withoutCacheMarkers)).toEqual(seventh.prompt.map(withoutCacheMarkers));
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("an automatic compaction after a switch from GPT-6 to Claude keeps the turn context the kept turns were sent with", async () => {
    // Claude compacts with the provider inside turn 7: the block keeps the
    // copy turns 4 to 6 were sent with, and the switch rides on turn 7's
    // message.
    const models = Object.values(FAMILIES).map((family) => ({ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }));
    const gpt = FAMILIES.openai.model, claude = FAMILIES.anthropic.model;
    await withSession(gpt, { models }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const sixth = observed[before - 1]!.body;
      const seventh = await ask({ ...env, FX_MODEL: claude, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId, "--model", claude], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      const eighth = await ask({ ...env, FX_MODEL: claude }, cwd, root, "t8", ["--resume", sessionId, "--model", claude], "TURN 8 Continue.");
      expect(eighth.code).toBe(0);
      expect(counts.provider).toBe(1);
      const compaction = observed.slice(before).find((request) => request.kind === "compaction")!;
      expect(compaction.model).toBe(claude);
      const seventhRequest = agentRequestFor(observed, before, 7)!;
      const eighthRequest = agentRequestFor(observed, before, 8)!;
      expect(blockKeyOf(conversationOf(seventhRequest)[0]!)).toBe(compaction.block!);
      expect(turnContextOf(sixth)).toContain(`model: ${gpt}`);
      expect(turnContextOf(seventhRequest)).toBe(turnContextOf(sixth));
      expect(JSON.stringify(conversationOf(seventhRequest))).toContain(`model: ${claude}`);
      expect(eighthRequest.prompt.slice(0, seventhRequest.prompt.length).map(withoutCacheMarkers)).toEqual(seventhRequest.prompt.map(withoutCacheMarkers));
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on a model whose provider compacts, a /compact with too few turns to compact says so and asks nothing", async () => {
    const claude = FAMILIES.anthropic.model;
    await withTerminal(claude, {}, async (terminal, { observed, counts, edits }) => {
      // /compact keeps the newest turn, so a session of one has nothing to compact.
      await runTurns(terminal, 1, 1);
      const before = observed.length;
      await terminal.sendText("/compact");
      await terminal.waitForText("No context to compact.", 15_000);
      await terminal.waitForStableComposer(10_000);
      expect(flat(await terminal.captureFullScrollback())).not.toContain(LOCAL_COMPACTION_QUESTION);
      expect(observed.length).toBe(before);
      expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 0, fx: 0 });
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("[dev-experiment:hooks] on a model whose provider compacts, /compact runs PreCompact only after Yes, and both hooks get the manual trigger", async () => {
    const claude = FAMILIES.anthropic.model;
    let payload = (_name: string) => "";
    const setup = ({ root, home, cwd }: { root: string; home: string; cwd: string }) => {
      payload = (name) => join(root, `${name}.json`);
      const settingsPath = join(home, ".fx", "settings.json");
      const settings = JSON.parse(readFileSync(settingsPath, "utf8"));
      writeFileSync(settingsPath, JSON.stringify({ ...settings, experimental: { ...(settings.experimental ?? {}), hooks: true } }));
      mkdirSync(join(cwd, ".fx"), { recursive: true });
      writeFileSync(join(cwd, ".fx", "hooks.json"), JSON.stringify({ hooks: {
        PreCompact: [{ hooks: [{ type: "command", command: `cat > '${payload("pre-compact")}'` }] }],
        PostCompact: [{ hooks: [{ type: "command", command: `cat > '${payload("post-compact")}'` }] }],
      } }));
      const trusted = bunSpawnFxSync(["hook", "trust"], { cwd, env: { HOME: home, FX_DISABLE_KEYCHAIN: "1" }, stdout: "pipe", stderr: "pipe" });
      expect(trusted.exitCode).toBe(0);
    };
    await withTerminal(claude, {}, async (terminal, { counts, edits }) => {
      await runTurns(terminal, 1, 6);
      // No: the question comes first, so no hook runs.
      await terminal.sendText("/compact");
      await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      await terminal.sendKeys("Down");
      await terminal.sendKeys("Enter");
      await terminal.waitForText("Compaction cancelled.", 15_000);
      await terminal.waitForStableComposer(10_000);
      expect([existsSync(payload("pre-compact")), existsSync(payload("post-compact"))]).toEqual([false, false]);

      await terminal.sendText("/compact");
      await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      await terminal.sendKeys("Enter");
      await terminal.waitForText("Context compacted", 30_000);
      await terminal.waitForStableComposer(10_000);
      expect(counts.provider).toBe(0);
      for (const [name, event] of [["pre-compact", "PreCompact"], ["post-compact", "PostCompact"]] as const) {
        // A hook writes its payload once it has read it all, which can come
        // after the row says the compaction is done.
        let hook: any = null;
        for (const deadline = Date.now() + 10_000; hook === null && Date.now() < deadline; await Bun.sleep(50)) {
          try { hook = JSON.parse(readFileSync(payload(name), "utf8")); } catch { hook = null; }
        }
        expect({ event: hook.hook_event_name, trigger: hook.trigger }).toEqual({ event, trigger: "manual" });
      }
      expect(edits).toEqual([]);
    }, setup);
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on Claude, Esc on the /compact question cancels it, and the next turn sends the conversation as it was", async () => {
    const claude = FAMILIES.anthropic.model;
    await withTerminal(claude, {}, async (terminal, { observed, counts, edits }) => {
      await runTurns(terminal, 1, 6);
      await terminal.sendText("/compact");
      await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      await terminal.sendKeys("Escape");
      await terminal.waitForText("Compaction cancelled.", 10_000);
      await terminal.waitForStableComposer(10_000);
      expect(noteCount(await terminal.captureFullScrollback(), claude)).toBe(0);
      const before = observed.length;
      await runTurns(terminal, 7, 7);
      // Nothing compacted: turn 7 sends the conversation as it was.
      expect(counts.provider).toBe(0);
      expect(counts.fx).toBe(0);
      const seventh = agentRequestFor(observed, before, 7)!;
      expect(JSON.stringify(conversationOf(seventh))).toContain("TURN 1");
      expect(conversationOf(seventh).some(isFxSummary)).toBe(false);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on GPT-6, /compact asks the same one question, and Yes writes fx's own summary, never the provider's block", async () => {
    const gpt = FAMILIES.openai.model;
    await withTerminal(gpt, {}, async (terminal, { observed, counts, edits }) => {
      await runTurns(terminal, 1, 6);
      await terminal.sendText("/compact");
      await terminal.waitForPane((text) => flat(text).includes(LOCAL_COMPACTION_QUESTION), 15_000);
      await terminal.sendKeys("Enter");
      await terminal.waitForText("Context compacted", 30_000);
      await terminal.waitForStableComposer(10_000);
      expect(noteCount(await terminal.captureFullScrollback(), gpt)).toBe(0);
      const before = observed.length;
      await runTurns(terminal, 7, 7);
      expect(counts.provider).toBe(0);
      expect(isFxSummary(conversationOf(agentRequestFor(observed, before, 7)!)[0]!)).toBe(true);
      for (const request of observed) expect(JSON.stringify(request.body)).not.toContain("will happen locally");
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("on GPT-6, a compaction the provider refuses says so before fx writes its own summary", async () => {
    const gpt = FAMILIES.openai.model;
    await withSession(gpt, { compaction: () => ({ kind: "status", status: 500 }) }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId } = session;
      const before = observed.length;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBeGreaterThanOrEqual(1);
      // fx's summary leads turn 7: the latest turns stay after it, so the
      // turns it covers may be written out without a summary request.
      const conversation = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(JSON.stringify(conversation.slice(1))).not.toMatch(/SIG_/);
      expect(JSON.stringify(seventh.json.notices) + seventh.stderr).toContain("The provider wrote no compaction block, so fx is writing its own summary. This can take a few minutes.");
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("on GPT-6, a compaction the provider refuses as too long says the conversation is too long", async () => {
    const gpt = FAMILIES.openai.model;
    await withSession(gpt, { compaction: () => ({ kind: "overflow" }) }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId } = session;
      const before = observed.length;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBeGreaterThanOrEqual(1);
      // fx's summary leads turn 7: the latest turns stay after it, so the
      // turns it covers may be written out without a summary request.
      const conversation = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(JSON.stringify(conversation.slice(1))).not.toMatch(/SIG_/);
      expect(JSON.stringify(seventh.json.notices) + seventh.stderr).toContain("The conversation is too long for the provider to compact, so fx is writing its own summary. This can take a few minutes.");
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on GPT-6, overflow recovery whose provider cannot compact even the part that last fit says the conversation is too long before fx writes its own summary", async () => {
    const gpt = FAMILIES.openai.model;
    let refused = false;
    // The first request of turn 7 is refused as too long; fx asks the
    // provider for a block over the part an earlier request carried, the
    // provider refuses that as too long too, and fx writes its own summary.
    const step = (request: { body: Body }) => {
      if (!refused && lastUserText(request.body).includes("TURN 7")) {
        refused = true;
        return { kind: "overflow" as const };
      }
      return terminalStep(request);
    };
    await withTerminal(gpt, { step, compaction: () => ({ kind: "overflow" }) }, async (terminal, { counts, edits }) => {
      await runTurns(terminal, 1, 6);
      await runTurns(terminal, 7, 7);
      expect(refused).toBe(true);
      expect(counts.provider).toBe(1);
      // fx's own summary follows; with the latest turns kept, the turns it
      // covers may be written out without a summary request.
      expect(flat(await terminal.captureFullScrollback())).toContain("The conversation is too long for the provider to compact, so fx is writing its own summary. This can take a few minutes.");
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on Claude 4.5, a /compact that finds nothing to compact shows no note about saved thinking", async () => {
    const sonnet = "anthropic/claude-sonnet-4.5";
    await withTerminal(sonnet, {}, async (terminal, { counts }) => {
      await runTurns(terminal, 1, 1);
      await terminal.sendText("/compact");
      await terminal.waitForText("No context to compact.", 15_000);
      await terminal.waitForStableComposer(10_000);
      expect(noteCount(await terminal.captureFullScrollback(), sonnet)).toBe(0);
      expect(counts.fx).toBe(0);
    });
  }, 240_000);

  test.skipIf(!tmuxAvailable())("on Gemini, /compact compacts with no note about saved thinking", async () => {
    const gemini = "google/gemini-3-flash";
    await withTerminal(gemini, {}, async (terminal, { counts }) => {
      await runTurns(terminal, 1, 6);
      await terminal.sendText("/compact");
      const compacted = await terminal.waitForText("Context compacted", 30_000);
      expect(flat(compacted)).not.toContain("saved thinking");
      expect(flat(await terminal.captureFullScrollbackEscapes())).not.toContain("saved thinking");
      expect(counts.provider).toBe(0);
    });
  }, 240_000);

  test("a model without provider compaction keeps fx's own compactor, with the newest turns after its summary", async () => {
    await withSession("google/gemini-3-flash", {}, async (session, { observed, counts }) => {
      const { root, cwd, env, sessionId, sixthTurns, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(counts.provider).toBe(0);
      const conversation = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
    });
  }, 240_000);

  test("a compaction stopped while the provider writes its block leaves the conversation as it was", async () => {
    let child: ReturnType<typeof Bun.spawn> | null = null;
    await withSession(FAMILIES.anthropic.model, { compaction: () => ({ kind: "hold" }), onHold: () => child?.kill("SIGINT") }, async (session, { observed, edits }) => {
      const { root, cwd, env, sessionId, sixthConversation, before } = session;
      await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.", (spawned) => { child = spawned; });
      expect(observed.slice(before).some((request) => request.kind === "compaction")).toBe(true);
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Continue.");
      expect(eighth.code).toBe(0);
      const conversation = conversationOf(agentRequestFor(observed, before, 8)!);
      expect(conversation.slice(0, sixthConversation.length).map(withoutCacheMarkers)).toEqual(sixthConversation.map(withoutCacheMarkers));
      expect(conversation.some((message) => blockKeyOf(message) !== null || isFxSummary(message))).toBe(false);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  test("fx killed after the block is saved sends the block and the kept turns on resume", async () => {
    let child: ReturnType<typeof Bun.spawn> | null = null;
    let held = false;
    const options: Partial<ProviderGatewayOptions> = {
      // The first request after the compaction never answers, and fx is killed.
      step: (request) => (!held && lastUserText(request.body).includes("TURN 7") ? ((held = true), { kind: "hold" }) : step(request)),
      onHold: () => child?.kill("SIGKILL"),
    };
    await withSession(FAMILIES.openai.model, options, async (session, { observed, edits }) => {
      const { root, cwd, env, sessionId, sixthTurns, before } = session;
      await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.", (spawned) => { child = spawned; });
      expect(held).toBe(true);
      const block = observed.slice(before).find((request) => request.kind === "compaction")!.block!;
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Continue.");
      expect(eighth.code).toBe(0);
      const conversation = conversationOf(agentRequestFor(observed, before, 8)!);
      expect(blockKeyOf(conversation[0]!)).toBe(block);
      expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
      expect(edits).toEqual([]);
    });
  }, 240_000);

  // A folder's rules reach the model on the tool result that reached the
  // folder, so the request sends that result with the rules joined to it.
  // The provider compacts what the request sent, rules included.
  for (const model of ["openai/gpt-6.3-astra", FAMILIES.anthropic.model]) {
    test(`${model} compacts through its provider after an older turn read a folder with its own AGENTS.md`, async () => {
      const root = mkdtempSync(join(tmpdir(), `fx-provider-compaction-rules-${model.replace(/\W+/g, "-")}-`));
      const home = join(root, "home"), cwd = join(home, "workspace");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      mkdirSync(join(cwd, "sub"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
      writeFileSync(join(cwd, "sub/AGENTS.md"), "# Sub rules\n\nKeep files short.\n");
      writeFileSync(join(cwd, "sub/notes.txt"), "notes\n");
      const { gateway, edits, observed, counts } = startProviderGateway({
        models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
        defaultModel: model,
        step: (request) => {
          const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
          if (turn === 1 && request.body.prompt.at(-1)?.role !== "tool") return { kind: "read", path: "sub/notes.txt" };
          return { kind: "final", text: turn <= 2 ? `Turn ${turn} done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
        },
        compaction: () => ({ kind: "block" }),
      });
      const env: Record<string, string> = {
        PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
        AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
        ...sanitizerOptions(),
        FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      };
      let passed = false;
      try {
        const first = await ask(env, cwd, root, "t1", [], "TURN 1 Read the notes.");
        expect(first.code).toBe(0);
        const sessionId: string = first.json.session_id;
        const rulesSent = observed.find((request) => request.kind === "agent" && JSON.stringify(request.body.prompt).includes("Keep files short."));
        expect(rulesSent).toBeDefined();
        for (let turn = 2; turn <= 3; turn += 1) {
          const next = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, `t${turn}`, ["--resume", sessionId], `TURN ${turn} Continue.`);
          expect(next.code).toBe(0);
        }
        expect(readFileSync(join(root, "trace.log"), "utf8")).not.toContain("provider_block_failed");
        expect(counts.fx).toBe(0);
        const compaction = observed.find((request) => request.kind === "compaction");
        expect(compaction).toBeDefined();
        expect(JSON.stringify(compaction!.body.prompt)).toContain("Keep files short.");
        const after = observed.slice(compaction!.index + 1).find((request) => request.kind === "agent")!;
        expect(blockKeyOf(conversationOf(after.body)[0]!)).toBe(compaction!.block!);
        expect(edits).toEqual([]);
        passed = true;
      } finally {
        gateway.stop();
        if (passed) rmSync(root, { recursive: true, force: true });
        else {
          writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
          console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
        }
      }
    }, 240_000);
  }

  for (const family of Object.values(FAMILIES)) {
    test(`a ${family.name} session of 30 large turns compacts at every turn and never edits what it sent`, async () => {
      const TURNS = 30;
      const { root, home, cwd } = fixture(family.model);
      const { gateway, edits, observed, counts } = startProviderGateway({
        models: [{ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
        defaultModel: family.model,
        // Every reply is larger than the 10 % the turns compact at, so every
        // turn after the first starts with a compaction.
        step: (request) => ({ kind: "final", text: `${lastUserText(request.body).match(/TURN \d+/)?.[0]} done. ${OLDER_TEXT}` }),
        compaction: () => ({ kind: "block" }),
      });
      const env: Record<string, string> = {
        PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
        AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
        ...sanitizerOptions(),
        FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: family.model, FX_AUTO_COMPACT_PERCENT: "10",
        FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      };
      let passed = false;
      try {
        let sessionId: string | null = null;
        for (let turn = 1; turn <= TURNS; turn += 1) {
          const next = await ask(env, cwd, root, `t${turn}`, sessionId ? ["--resume", sessionId] : [], `TURN ${turn} Continue.`);
          expect(next.code).toBe(0);
          sessionId ??= next.json.session_id;
        }
        expect(edits).toEqual([]);
        expect(counts.fx).toBe(0);
        expect(counts.provider).toBe(TURNS - 1);
        const agents = observed.filter((request) => request.kind === "agent");
        let largest = 0;
        for (const request of agents) {
          // A newer block replaces the one before it.
          expect(request.body.prompt.filter((message) => blockKeyOf(message) !== null).length).toBeLessThanOrEqual(1);
          largest = Math.max(largest, JSON.stringify(request.body).length);
        }
        // The block and one large turn at most: the session never grows.
        expect(largest).toBeLessThan(3 * OLDER_TEXT.length);
        passed = true;
      } finally {
        gateway.stop();
        if (passed) rmSync(root, { recursive: true, force: true });
        else console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }, 600_000);
  }

  test("a running turn whose newest step would fit is compacted whole, with only its message after the block", async () => {
    // At 10 % of the room the instructions and tools leave, the second step
    // crosses the threshold, and only that step fits the turns fx keeps. The
    // provider compacts everything the request held, so no step of the turn
    // may follow the block: the first message does.
    const family = FAMILIES.anthropic;
    const { root, home, cwd } = fixture(family.model);
    const sizes = [nonRepeatingText(138 * 1024, 1), nonRepeatingText(18 * 1024, 1_000)];
    const { gateway, edits, observed, counts } = startProviderGateway({
      models: [{ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
      defaultModel: family.model,
      step: (request) => {
        const steps = request.body.prompt.filter((message) => message.role === "tool").length;
        if (!lastUserText(request.body).includes("TURN 1")) return { kind: "final", text: "Turn 2 done." };
        return steps < sizes.length && !request.body.prompt.some((message) => blockKeyOf(message) !== null)
          ? { kind: "tool", text: sizes[steps] }
          : { kind: "final", text: "Turn 1 done." };
      },
      compaction: () => ({ kind: "block" }),
    });
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      ...sanitizerOptions(),
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: family.model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    let passed = false;
    try {
      const first = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t1", [], "TURN 1 Run the commands.");
      expect(first.code).toBe(0);
      expect(counts.provider).toBe(1);
      const compaction = observed.findIndex((request) => request.kind === "compaction");
      const after = observed.slice(compaction + 1).find((request) => request.kind === "agent")!;
      const conversation = conversationOf(after.body);
      expect(blockKeyOf(conversation[0]!)).toBe(observed[compaction]!.block!);
      expect(conversation.length).toBe(2);
      expect(JSON.stringify(conversation[1]!.content)).toContain("TURN 1");
      const second = await ask(env, cwd, root, "t2", ["--resume", first.json.session_id], "TURN 2 Thanks.");
      expect(second.code).toBe(0);
      expect(edits).toEqual([]);
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
        console.error(`provider compaction evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
      }
    }
  }, 240_000);

  // A model whose provider compacts loses its thinking under fx's own
  // summary, so a request the provider refuses for its size first asks the
  // provider for a block over the part an earlier request carried, and keeps
  // the newest turns after it.
  for (const family of Object.values(FAMILIES)) {
    test(`a ${family.name} request the provider refuses for its size compacts with the provider's block over the part that last fit, and is sent again`, async () => {
      let refused = false;
      const options: Partial<ProviderGatewayOptions> = {
        step: (request) => (!refused && lastUserText(request.body).includes("TURN 7") ? ((refused = true), { kind: "overflow" }) : step(request)),
      };
      await withSession(family.model, options, async (session, { observed, counts, edits }) => {
        const { root, cwd, env, sessionId, sixthConversation, sixthTurns, before } = session;
        const seventh = await ask(env, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
        expect(seventh.code).toBe(0);
        expect(refused).toBe(true);
        expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });
        const compaction = observed.slice(before).find((request) => request.kind === "compaction")!;
        // The provider read only a start of what the sixth turn sent.
        const read = conversationOf(compaction.body).map(withoutCacheMarkers);
        expect(read.length).toBeGreaterThan(0);
        expect(read.length).toBeLessThan(sixthConversation.length);
        expect(read).toEqual(sixthConversation.slice(0, read.length).map(withoutCacheMarkers));
        // The resent request: the block, then the newest turns unchanged.
        const resent = agentRequestFor(observed.slice(observed.indexOf(compaction)), 0, 7)!;
        const conversation = conversationOf(resent);
        expect(blockKeyOf(conversation[0]!)).toBe(compaction.block!);
        expect(conversation.slice(1, 1 + sixthTurns.length).map(withoutCacheMarkers)).toEqual(sixthTurns.map(withoutCacheMarkers));
        expect(trace(root)).not.toContain("without their reasoning");
        const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
        expect(eighth.code).toBe(0);
        expect(edits).toEqual([]);
      });
    }, 240_000);
  }

  test("turns fx's summary kept without their reasoning stay that way after a resume, so the next fx ask turn summarizes nothing again", async () => {
    // Claude's block fails at turn 7, so fx's own summary keeps the latest
    // turns without the reasoning Claude signed. Turn 8 is another fx ask
    // process: it reads the session from its log, which says the kept turns
    // go without their reasoning, so it sends them as turn 7 did.
    await withSession(FAMILIES.anthropic.model, { compaction: () => ({ kind: "status", status: 400 }) }, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const seventh = await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      const seventhConversation = conversationOf(agentRequestFor(observed, before, 7)!);
      expect(isFxSummary(seventhConversation[0]!)).toBe(true);
      expect(seventhConversation.length).toBeGreaterThan(2);
      expect(JSON.stringify(seventhConversation.slice(1))).not.toMatch(/SIG_/);
      const summaries = counts.fx;
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      expect(edits).toEqual([]);
      // No summary again: the resumed turn sends the summary and the kept
      // turns exactly as turn 7 did, still without that reasoning.
      expect(trace(root)).not.toContain("fx compacts them first");
      expect(counts.fx).toBe(summaries);
      const eighthConversation = conversationOf(agentRequestFor(observed, before, 8)!);
      expect(eighthConversation.slice(0, seventhConversation.length).map(withoutCacheMarkers)).toEqual(seventhConversation.map(withoutCacheMarkers));
      expect(JSON.stringify(eighthConversation.slice(1, seventhConversation.length))).not.toMatch(/SIG_/);
    });
  }, 240_000);

  test("a request refused for its size whose provider cannot compact even the part that last fit is compacted with fx's summary and sent again", async () => {
    let refused = false;
    const options: Partial<ProviderGatewayOptions> = {
      step: (request) => (!refused && lastUserText(request.body).includes("TURN 7") ? ((refused = true), { kind: "overflow" }) : step(request)),
      compaction: () => ({ kind: "overflow" }),
    };
    await withSession(FAMILIES.anthropic.model, options, async (session, { observed, counts, edits }) => {
      const { root, cwd, env, sessionId, before } = session;
      const seventh = await ask(env, cwd, root, "t7", ["--resume", sessionId], "TURN 7 Continue.");
      expect(seventh.code).toBe(0);
      expect(refused).toBe(true);
      // The provider is asked first; fx's own summary follows its refusal.
      // With the latest turns kept, the turns it covers may be written out
      // without a summary request.
      expect(counts.provider).toBe(1);
      expect(trace(root)).toContain("reason=overflow kind=invalid_request; fx writes its own summary and keeps the latest turns without their reasoning");
      const resent = observed.slice(before).map((request) => request.body).filter((body) => !isCompactionRequest(body) && !isFxSummaryRequest(body) && lastUserText(body).includes("TURN 7")).at(-1)!;
      const conversation = conversationOf(resent);
      expect(isFxSummary(conversation[0]!)).toBe(true);
      // The latest turns stay after it, without the reasoning Claude signed.
      expect(conversation.length).toBeGreaterThan(2);
      expect(JSON.stringify(conversation.slice(1))).not.toMatch(/SIG_/);
      const eighth = await ask(env, cwd, root, "t8", ["--resume", sessionId], "TURN 8 Thanks.");
      expect(eighth.code).toBe(0);
      expect(edits).toEqual([]);
    });
  }, 240_000);

  const paddedMessage = (tag: string, targetBytes: number): string => {
    const head = `BEGIN_${tag}`, tail = ` END_${tag}`;
    const unit = " alpha_beta_gamma_delta_epsilon_0123456789.";
    const reps = Math.max(0, Math.ceil((targetBytes - head.length - tail.length) / unit.length));
    return head + nonRepeatingText(unit.length * reps, 0, unit) + tail;
  };

  const hasOpenAiCompactionBlock = (message: Message | undefined): boolean =>
    message?.role === "assistant" && Array.isArray(message.content) &&
    (message.content as any[]).some((part) => part?.type === "custom" && part?.kind === "openai.compaction");

  const singleCompactedEntry = (home: string, sessionId: string): { removed_turn_count: number; keep_from_turn: number | null } => {
    const entries = (logLines(home, sessionId) as any[]).filter((line) => line.kind === "compacted");
    expect(entries).toHaveLength(1);
    return typeof entries[0].data === "string" ? JSON.parse(entries[0].data) : entries[0].data;
  };

  const runCompactionCase = async (
    config: { model: string; contextWindow: number; maxTokens: number; turnBytes: [number, number][]; overflowOnTurn?: number },
    check: (result: { home: string; sessionId: string; overflowSent: boolean; gateway: Gateway }) => void,
  ) => {
    const { root, home, cwd } = fixture(config.model);
    let overflowSent = false;
    const started = startProviderGateway({
      models: [{ id: config.model, type: "language", tags: ["tool-use", "reasoning"], context_window: config.contextWindow, max_tokens: config.maxTokens }],
      defaultModel: config.model,
      step: (request) => {
        const turn = Number(lastUserText(request.body).match(/BEGIN_TURN_(\d+)_USER/)?.[1] ?? 0);
        if (config.overflowOnTurn === turn && !overflowSent) {
          overflowSent = true;
          return { kind: "overflow" };
        }
        return { kind: "final", text: paddedMessage(`TURN_${turn}_ASST`, config.turnBytes[turn - 1]?.[1] ?? 200) };
      },
      compaction: () => ({ kind: "block" }),
    });
    const { gateway } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      ...sanitizerOptions(),
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: config.model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
      FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/gemini`,
    };
    try {
      let sessionId = "";
      for (let index = 0; index < config.turnBytes.length; index += 1) {
        const turn = index + 1;
        const result = await ask(env, cwd, root, `t${turn}`, sessionId ? ["--resume", sessionId] : [], paddedMessage(`TURN_${turn}_USER`, config.turnBytes[index]![0]));
        expect(result.code).toBe(0);
        sessionId ||= result.json.session_id;
      }
      expect(started.observed.length).toBeGreaterThan(0);
      expect(gateway.requests.length).toBe(started.observed.length);
      expect(gateway.requests.map((request) => request.headers.get("ai-language-model-id"))).toEqual(Array(gateway.requests.length).fill(config.model));
      expect(started.observed.map((request) => request.model)).toEqual(Array(started.observed.length).fill(config.model));
      check({ home, sessionId, overflowSent, gateway: started });
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  };

  const expectWholeCompaction = (home: string, sessionId: string, { observed, counts, edits }: Gateway, priorTurns: number) => {
    expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });
    const compaction = observed.find((request) => request.kind === "compaction")!;
    expect(compaction.body.providerOptions?.openai?.compactionTrigger).toBe(true);
    const older = conversationOf(compaction.body);
    expect(older.length).toBe(priorTurns * 2);
    const olderText = JSON.stringify(older);
    for (let turn = 1; turn <= priorTurns; turn += 1) {
      expect(olderText).toContain(`BEGIN_TURN_${turn}_USER`);
      expect(olderText).toContain(`BEGIN_TURN_${turn}_ASST`);
    }

    const cut = singleCompactedEntry(home, sessionId);
    expect(cut.removed_turn_count).toBe(priorTurns);
    expect(cut.keep_from_turn).toBe(priorTurns + 1);

    const after = observed.slice(compaction.index + 1).find((request) => request.kind === "agent")!;
    const conversation = conversationOf(after.body);
    expect(conversation.length).toBe(2);
    expect(hasOpenAiCompactionBlock(conversation[0])).toBe(true);
    expect(blockKeyOf(conversation[0]!)).toBe(compaction.block!);
    const afterBlock = JSON.stringify(conversation.slice(1));
    for (let turn = 1; turn <= priorTurns; turn += 1) {
      expect(afterBlock).not.toContain(`BEGIN_TURN_${turn}_USER`);
      expect(afterBlock).not.toContain(`BEGIN_TURN_${turn}_ASST`);
    }
    expect(afterBlock).toContain(`BEGIN_TURN_${priorTurns + 1}_USER`);
    expect(edits).toEqual([]);
  };

  // GPT-6.3 Astra drops reasoning after its own compaction block, so its fast
  // variant also compacts every prior turn and keeps none verbatim after it.
  // At 8,600 bytes per message inside a 40,000 token window (8,000 reserved for
  // output), turn 5 stays below the default 80 percent trigger and turn 6 crosses it.
  const astraAutoTurns: [number, number][] = Array.from({ length: 6 }, () => [8_600, 8_600]);

  test("openai/gpt-6.3-astra-fast compacts all prior turns automatically and keeps none after its block", async () => {
    await runCompactionCase(
      { model: "openai/gpt-6.3-astra-fast", contextWindow: 40_000, maxTokens: 8_000, turnBytes: astraAutoTurns },
      ({ home, sessionId, gateway }) => expectWholeCompaction(home, sessionId, gateway, 5),
    );
  }, 240_000);

  test("openai/gpt-6.3-astra-fast compacts all prior turns after a context overflow and keeps none after its block", async () => {
    await runCompactionCase(
      {
        model: "openai/gpt-6.3-astra-fast",
        contextWindow: 200_000,
        maxTokens: 8_000,
        turnBytes: [[60_000, 60_000], [200, 200], [200, 200], [200, 200], [200, 200]],
        overflowOnTurn: 5,
      },
      ({ home, sessionId, overflowSent, gateway }) => {
        expect(overflowSent).toBe(true);
        expectWholeCompaction(home, sessionId, gateway, 4);
      },
    );
  }, 240_000);

  for (const model of ["openai/gpt-6.2-astra-fast", "openai/gpt-6.3-astra-mini"]) {
    test(`${model} keeps recent turns after its automatic provider compaction block`, async () => {
      await runCompactionCase(
        { model, contextWindow: 40_000, maxTokens: 8_000, turnBytes: astraAutoTurns },
        ({ home, sessionId, gateway: { observed, counts, edits } }) => {
          expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });
          const compaction = observed.find((request) => request.kind === "compaction")!;
          expect(compaction.body.providerOptions?.openai?.compactionTrigger).toBe(true);
          const older = conversationOf(compaction.body);
          expect(older.length).toBeGreaterThan(0);
          expect(older.length).toBeLessThan(10);
          const cut = singleCompactedEntry(home, sessionId);
          expect(cut.removed_turn_count).toBeGreaterThan(0);
          expect(cut.removed_turn_count).toBeLessThan(5);
          expect(cut.keep_from_turn).not.toBeNull();
          expect(cut.keep_from_turn!).toBeLessThan(6);

          const after = observed.slice(compaction.index + 1).find((request) => request.kind === "agent")!;
          const conversation = conversationOf(after.body);
          expect(hasOpenAiCompactionBlock(conversation[0])).toBe(true);
          expect(blockKeyOf(conversation[0]!)).toBe(compaction.block!);
          const afterBlock = JSON.stringify(conversation.slice(1));
          expect(afterBlock).toContain("BEGIN_TURN_5_USER");
          expect(afterBlock).toContain("BEGIN_TURN_5_ASST");
          expect(afterBlock).toContain("BEGIN_TURN_6_USER");
          expect(edits).toEqual([]);
        },
      );
    }, 240_000);
  }

  type BlockFitState = {
    root: string;
    home: string;
    cwd: string;
    env: Record<string, string>;
    sessionId: string;
    before: number;
    fifth: Awaited<ReturnType<typeof ask>>;
    refused: boolean;
    gateway: Gateway;
  };

  async function withBlockFitCase(
    options: {
      model: string;
      contextWindow: number;
      maxTokens: number;
      trigger: "overflow" | "automatic";
      turnPad: string;
      fifthPrompt?: string;
      blockContent: string | ((request: Observed, observed: Observed[]) => string);
    },
    body: (state: BlockFitState) => Promise<void>,
  ) {
    const { model, contextWindow, maxTokens, trigger, turnPad, fifthPrompt, blockContent } = options;
    const { root, home, cwd } = fixture(model);
    let refused = false;
    let started!: Gateway;
    started = startProviderGateway({
      models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: contextWindow, max_tokens: maxTokens }],
      defaultModel: model,
      step: (request) => {
        const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
        if (trigger === "overflow" && turn === 5 && !refused) {
          refused = true;
          return { kind: "overflow" };
        }
        if (turn <= 4) return { kind: "final", text: turnPad ? `Turn ${turn} done. ${turnPad}` : `Turn ${turn} done.` };
        if (turn === 5) return { kind: "final", text: "RECOVERED_LOCALLY" };
        return { kind: "final", text: "Turn 6 done." };
      },
      compaction: (request) => ({ kind: "block", content: typeof blockContent === "function" ? blockContent(request, started.observed) : blockContent }),
    });
    const { gateway, observed, counts } = started;
    const env: Record<string, string> = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      ...sanitizerOptions(),
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_TRACE_LOG: join(root, "trace.log"),
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    try {
      const first = await ask(env, cwd, root, "t1", [], turnPad ? `TURN 1 ${turnPad}` : "TURN 1 Start.");
      expect(first.code).toBe(0);
      const sessionId: string = first.json.session_id;
      for (let turn = 2; turn <= 4; turn += 1) {
        const next = await ask(env, cwd, root, `t${turn}`, ["--resume", sessionId], turnPad ? `TURN ${turn} ${turnPad}` : `TURN ${turn} Continue.`);
        expect(next.code).toBe(0);
      }
      expect(counts.provider).toBe(0);
      const before = observed.length;
      const fifthEnv = trigger === "automatic" ? { ...env, FX_AUTO_COMPACT_PERCENT: "10" } : env;
      const fifth = await ask(fifthEnv, cwd, root, "t5", ["--resume", sessionId], fifthPrompt ?? "TURN 5 Continue.");
      await body({ root, home, cwd, env, sessionId, before, fifth, refused, gateway: started });
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }

  async function expectBlockRejected(state: BlockFitState, trigger: "overflow" | "automatic", marker: string) {
    const { root, home, cwd, env, sessionId, before, fifth, refused, gateway: { observed, counts, edits } } = state;
    expect(fifth.code).toBe(0);
    if (trigger === "overflow") expect(refused).toBe(true);
    expect(counts.provider).toBe(1);
    expect(fifth.json.final_output).toContain("RECOVERED_LOCALLY");
    expect(JSON.stringify(fifth.json) + fifth.stderr).not.toContain("ContextCapacityExceeded");

    const compacted = logLines(home, sessionId).filter((line) => line.kind === "compacted");
    expect(compacted.length).toBeGreaterThanOrEqual(1);
    for (const line of compacted) expect(JSON.stringify(line)).not.toContain(marker);
    expect(savedText(home, sessionId)).not.toContain(marker);

    const compaction = observed.slice(before).find((request) => request.kind === "compaction")!;
    expect(compaction).toBeDefined();
    const retried = observed.slice(compaction.index + 1).filter((request) => request.kind === "agent").at(-1)?.body;
    expect(retried).toBeDefined();
    expect(isFxSummary(conversationOf(retried!)[0]!)).toBe(true);
    expect(JSON.stringify(retried)).not.toContain(marker);

    const sixth = await ask(env, cwd, root, "t6", ["--resume", sessionId], "TURN 6 Continue.");
    expect(sixth.code).toBe(0);
    const sixthRequest = agentRequestFor(observed, before, 6)!;
    expect(sixthRequest).toBeDefined();
    expect(JSON.stringify(sixthRequest)).not.toContain(marker);
    expect(edits).toEqual([]);
  }

  /** Mirrors `StreamingEstimator` in `src/core/shared/token_estimate.zig`. */
  function estimateTextTokens(text: string): number {
    let tokens = 0;
    let span = 0;
    for (const byte of new TextEncoder().encode(text)) {
      if (byte === 0x20 || byte === 0x09 || byte === 0x0a || byte === 0x0b || byte === 0x0c || byte === 0x0d) {
        if (span > 0) {
          tokens += Math.ceil(span / 4);
          span = 0;
        }
      } else {
        span += 1;
      }
    }
    return tokens + Math.ceil(span / 4);
  }

  const oversizedBlockCases = [
    {
      name: "an oversized anthropic compaction block on overflow falls back to fx's summary without saving the block",
      model: FAMILIES.anthropic.model,
      trigger: "overflow" as const,
      marker: "BLOAT_120K",
      blockContent: `BLOAT_120K ${"x".repeat(120_000)}`,
    },
    {
      name: "an oversized openai compaction block on overflow falls back to fx's summary without saving the block",
      model: FAMILIES.openai.model,
      trigger: "overflow" as const,
      marker: "BLOAT_OAI_120K_",
      blockContent: `BLOAT_OAI_120K_${"A".repeat(120_000)}`,
    },
    {
      name: "an oversized anthropic compaction block on automatic compaction falls back to fx's summary without saving the block",
      model: FAMILIES.anthropic.model,
      trigger: "automatic" as const,
      marker: "BLOAT_120K",
      blockContent: `BLOAT_120K ${"x".repeat(120_000)}`,
    },
  ];

  for (const entry of oversizedBlockCases) {
    test(entry.name, async () => {
      await withBlockFitCase(
        {
          model: entry.model,
          contextWindow: 32_000,
          maxTokens: 4_096,
          trigger: entry.trigger,
          turnPad: "note ".repeat(800),
          blockContent: entry.blockContent,
        },
        (state) => expectBlockRejected(state, entry.trigger, entry.marker),
      );
    }, 240_000);
  }

  test("an oversized openai compaction block with a large active prompt falls back without saving the block", async () => {
    const marker = "ACTIVE_PROMPT_BLOCK_";
    await withBlockFitCase(
      {
        model: "openai/gpt-6.3-astra",
        contextWindow: 32_000,
        maxTokens: 4_000,
        trigger: "overflow",
        turnPad: "note ".repeat(200),
        fifthPrompt: `TURN 5 ${"x".repeat(40_000)}`,
        blockContent: marker + "A".repeat(72_000 - marker.length),
      },
      (state) => expectBlockRejected(state, "overflow", marker),
    );
  }, 240_000);

  test("a json-escaped anthropic compaction block that exceeds the usable window falls back without saving the block", async () => {
    const marker = "ESC_BLOAT";
    const payloads = [
      `${marker}\n${"\n".repeat(120_000)}`,
      `${marker}${"\"".repeat(70_000)}`,
    ];
    for (const blockContent of payloads) {
      await withBlockFitCase(
        {
          model: FAMILIES.anthropic.model,
          contextWindow: 32_000,
          maxTokens: 4_000,
          trigger: "overflow",
          turnPad: "note ".repeat(200),
          blockContent,
        },
        (state) => expectBlockRejected(state, "overflow", marker),
      );
    }
  }, 240_000);

  test("an anthropic compaction block in the framing boundary above the usable window falls back without saving the block", async () => {
    const contextWindow = 32_000;
    const maxTokens = 4_000;
    const usableTokens = contextWindow - maxTokens;
    const marker = "BOUNDARY_BLOCK_";
    const boundaryMarginTokens = 4;
    await withBlockFitCase(
      {
        model: FAMILIES.anthropic.model,
        contextWindow,
        maxTokens,
        trigger: "overflow",
        turnPad: "note ".repeat(200),
        blockContent: (request, observed) => {
          const prior = observed.slice(0, request.index).filter((entry) => entry.kind === "agent").at(-1)!.body;
          const systemCount = leadingSystem(request.body.prompt);
          const kept = prior.prompt.slice(request.body.prompt.length);
          const skeleton = {
            ...prior,
            prompt: [
              ...prior.prompt.slice(0, systemCount),
              {
                role: "assistant",
                content: [{ type: "text", text: marker, providerOptions: { anthropic: { type: "compaction", signature: "BLK_1_anthropic" } } }],
              },
              ...kept,
            ],
          };
          const padBytes = (usableTokens - estimateTextTokens(JSON.stringify(skeleton)) + boundaryMarginTokens) * 4;
          expect(padBytes).toBeGreaterThan(0);
          return marker + "a".repeat(padBytes);
        },
      },
      (state) => expectBlockRejected(state, "overflow", marker),
    );
  }, 240_000);

  test("a small openai compaction block larger than the compacted turns stays accepted when it fits the usable window", async () => {
    const marker = "SMALLOAI4K";
    const smallBlock = marker + "A".repeat(4_000 - marker.length);
    await withBlockFitCase(
      {
        model: FAMILIES.openai.model,
        contextWindow: 200_000,
        maxTokens: 8_000,
        trigger: "overflow",
        turnPad: "",
        blockContent: smallBlock,
      },
      async ({ root, home, cwd, env, sessionId, before, fifth, refused, gateway: { observed, counts, edits } }) => {
        expect(fifth.code).toBe(0);
        expect(refused).toBe(true);
        expect({ provider: counts.provider, blocks: counts.blocks, fx: counts.fx }).toEqual({ provider: 1, blocks: 1, fx: 0 });
        const compaction = observed.slice(before).find((request) => request.kind === "compaction")!;
        expect(compaction).toBeDefined();
        expect(JSON.stringify(conversationOf(compaction.body)).length).toBeLessThan(2_000);
        expect(savedText(home, sessionId)).toContain(smallBlock);
        const resent = observed.slice(compaction.index + 1).find((request) => request.kind === "agent")!;
        expect(resent).toBeDefined();
        expect(blockKeyOf(conversationOf(resent.body)[0]!)).toBe(compaction.block!);
        expect(JSON.stringify(conversationOf(resent.body)[0]!)).toContain(smallBlock);
        const sixth = await ask(env, cwd, root, "t6", ["--resume", sessionId], "TURN 6 Continue.");
        expect(sixth.code).toBe(0);
        const sixthRequest = agentRequestFor(observed, before, 6)!;
        expect(blockKeyOf(conversationOf(sixthRequest)[0]!)).toBe(compaction.block!);
        expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 1, fx: 0 });
        expect(edits).toEqual([]);
      },
    );
  }, 240_000);

  // With -Dasync-compaction=true, runCompactionCase spawns 6 one-shot `fx ask --resume` processes:
  // Turn 5 lands between 70% and 80%, launches background provider compaction #1, and leaves via
  // leaveBgCompaction on exit; Turn 6 crosses 80% and runs sync compaction #2 (behaviors A12/B8; line 2615 stays provider: 1 off).
  const runAsyncCompaction =
    !existsSync(FX_BIN) ||
    !readFileSync(join(import.meta.dir, "../../build.zig"), "utf8").includes("async-compaction") ||
    readFileSync(FX_BIN).includes("bg_snapshot");
  for (const model of ["openai/gpt-6.2-astra-fast", "openai/gpt-6.3-astra-mini"]) {
    test.skipIf(!runAsyncCompaction)(
      `[dev-experiment:async-compaction] ${model} issues 2 provider compactions across one-shot --resume turns (A12, B8)`,
      async () => {
        await runCompactionCase(
          { model, contextWindow: 40_000, maxTokens: 8_000, turnBytes: astraAutoTurns },
          ({ gateway: { observed, counts, edits } }) => {
            expect({ provider: counts.provider, fx: counts.fx }).toEqual({ provider: 2, fx: 0 });
            const compactions = observed.filter((request) => request.kind === "compaction");
            expect(compactions).toHaveLength(2);
            const second = compactions[1]!;
            const after = observed.slice(second.index + 1).find((request) => request.kind === "agent")!;
            const conversation = conversationOf(after.body);
            expect(hasOpenAiCompactionBlock(conversation[0])).toBe(true);
            expect(blockKeyOf(conversation[0]!)).toBe(second.block!);
            expect(JSON.stringify(conversation.slice(1))).toContain("BEGIN_TURN_6_USER");
            expect(edits).toEqual([]);
          },
        );
      },
      240_000,
    );
  }
});

// A provider block keeps the instructions the conversation was sent with, and
// the next turn sends the project rules it gathers again, so a nested folder
// whose AGENTS.md is byte-identical to the root's gets the short same-as
// reference after the block too. In the turn the block was written in, fx no
// longer holds the rules it sent (the compaction's commit drops them,
// `Agent.dropHistory`), so that turn sends the folder's rules whole; either
// way the reference never names rules the request leaves out.
test("a nested folder with the root's AGENTS.md gets a same-as reference in the turn after a provider block", async () => {
  const model = FAMILIES.anthropic.model;
  const { root, home, cwd } = fixture(model);
  const rules = "# Rules\nROOT_RULE_SENTINEL\n";
  writeFileSync(join(cwd, "AGENTS.md"), rules);
  for (const folder of ["wt-1", "wt-2"]) {
    mkdirSync(join(cwd, "tmp", folder), { recursive: true });
    writeFileSync(join(cwd, "tmp", folder, "AGENTS.md"), rules);
    writeFileSync(join(cwd, "tmp", folder, "file.txt"), `hello from tmp/${folder}\n`);
  }
  const started = startProviderGateway({
    models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
    defaultModel: model,
    step: (request) => {
      const turn = Number(lastUserText(request.body).match(/TURN (\d+)/)?.[1] ?? 0);
      if (turn >= 3 && request.body.prompt.at(-1)?.role !== "tool") return { kind: "read", path: `tmp/wt-${turn - 2}/file.txt` };
      return { kind: "final", text: turn <= 2 ? `Turn ${turn} done. ${OLDER_TEXT}` : `Turn ${turn} done.` };
    },
    compaction: () => ({ kind: "block" }),
  });
  const { gateway, observed, counts, edits } = started;
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    ...sanitizerOptions(),
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  // The newest agent request: its instructions and the result of its tool call.
  const latest = () => {
    const body = observed.filter((request) => request.kind === "agent").at(-1)!.body;
    const parts = body.prompt.flatMap((message) => (Array.isArray(message.content) ? message.content : [])) as any[];
    return {
      body,
      instructions: JSON.stringify(body.prompt.slice(0, leadingSystem(body.prompt))),
      result: JSON.stringify(parts.filter((part) => part.type === "tool-result").at(-1)?.output ?? null),
    };
  };
  let passed = false;
  try {
    const first = await ask(env, cwd, root, "t1", [], "TURN 1 Start the work.");
    expect(first.code).toBe(0);
    const sessionId: string = first.json.session_id;
    expect((await ask(env, cwd, root, "t2", ["--resume", sessionId], "TURN 2 Continue.")).code).toBe(0);
    expect((await ask({ ...env, FX_AUTO_COMPACT_PERCENT: "10" }, cwd, root, "t3", ["--resume", sessionId], "TURN 3 Read the first worktree file.")).code).toBe(0);
    expect({ provider: counts.provider, blocks: counts.blocks, fx: counts.fx }).toEqual({ provider: 1, blocks: 1, fx: 0 });
    const third = latest();
    expect(blockKeyOf(conversationOf(third.body)[0]!)).not.toBeNull();
    expect(third.instructions).toContain("ROOT_RULE_SENTINEL");
    expect(third.result).toContain("hello from tmp/wt-1");
    expect(third.result).toContain('scoped-rules from=\\"tmp/wt-1/AGENTS.md\\" scope=\\"tmp/wt-1\\"');

    expect((await ask(env, cwd, root, "t4", ["--resume", sessionId], "TURN 4 Read the second worktree file.")).code).toBe(0);
    expect(counts.provider).toBe(1);
    const fourth = latest();
    expect(blockKeyOf(conversationOf(fourth.body)[0]!)).not.toBeNull();
    expect(fourth.instructions).toContain("ROOT_RULE_SENTINEL");
    expect(fourth.result).toContain("hello from tmp/wt-2");
    expect(fourth.result).toContain('scoped-rules from=\\"tmp/wt-2/AGENTS.md\\" scope=\\"tmp/wt-2\\" same-as=\\"AGENTS.md\\"');
    expect(fourth.result).not.toContain("ROOT_RULE_SENTINEL");
    expect(edits).toEqual([]);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else {
      writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request) => request.body), null, 1));
      console.error(`rules reuse evidence retained: ${root} edits=${JSON.stringify(edits)} counts=${JSON.stringify(counts)}`);
    }
  }
}, 240_000);

// Tests-first E2E coverage for provider-block async background compaction (E1,
// E2, E3, E4, E11). Uses event-driven Promise gates and fs.watch on
// FX_TRACE_LOG with zero fixed sleeps (RULES V6), and fails immediately on
// b3e6502eb9 because soft-threshold Turn 3 launches no background compaction
// (RULES V4).
{
  const { watch } = await import("node:fs");
  const { resolve } = await import("node:path");
  const { AcpSession } = await import("./acp-helper");

  const asyncFlagInBuildZig = readFileSync(resolve(import.meta.dir, "../../build.zig"), "utf8").includes("async-compaction");
  const shouldRunAsyncCompaction = (bin: string) => !asyncFlagInBuildZig || readFileSync(bin).includes("bg_snapshot");
  const runAsyncCompaction = !existsSync(FX_BIN) || shouldRunAsyncCompaction(FX_BIN);
  let cachedBgSnapshot: boolean | undefined;
  const binaryHasBgSnapshot = () => (cachedBgSnapshot ??= readFileSync(FX_BIN).includes("bg_snapshot"));

  type Deferred<T> = {
    promise: Promise<T>;
    settled: () => boolean;
    resolve: (value: T) => void;
  };

  function deferred<T>(): Deferred<T> {
    let resolveFn!: (value: T) => void;
    let isSettled = false;
    const promise = new Promise<T>((res) => {
      resolveFn = (value: T) => {
        if (isSettled) return;
        isSettled = true;
        res(value);
      };
    });
    return { promise, settled: () => isSettled, resolve: resolveFn };
  }

  /**
   * Local loopback proxy in front of `startProviderGateway` that gives us a
   * releasable hold on provider compaction replies (since the shared helper's
   * `hold` returns a never-settling Promise) while keeping 100% of its
   * signature verification, block tracking, and OpenAI output-limit checks.
   */
  function startHeldCompactionProxy(started: Gateway) {
    const compactionStarted = deferred<Observed>();
    const compactionHold = deferred<void>();
    const compactionFinished = deferred<Observed>();
    const stopped = deferred<void>();
    let compactions = 0;

    const server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 0,
      async fetch(req) {
        const url = new URL(req.url);
        const target = `${started.gateway.baseUrl}${url.pathname}${url.search}`;
        const forwardHeaders = new Headers(req.headers);
        forwardHeaders.delete("host");
        forwardHeaders.delete("content-length");
        if (req.method === "GET" || req.method === "HEAD") {
          const upstream = await fetch(target, { method: req.method, headers: forwardHeaders });
          const outHeaders = new Headers(upstream.headers);
          outHeaders.delete("content-length");
          outHeaders.delete("transfer-encoding");
          return new Response(await upstream.arrayBuffer(), { status: upstream.status, headers: outHeaders });
        }
        const raw = await req.text();
        let parsed: Body | null = null;
        try {
          parsed = JSON.parse(raw) as Body;
        } catch {
          parsed = null;
        }
        const isCompaction = parsed !== null && isCompactionRequest(parsed);
        const upstream = await fetch(target, { method: req.method, headers: forwardHeaders, body: raw });
        const responseBytes = await upstream.arrayBuffer();
        const outHeaders = new Headers(upstream.headers);
        outHeaders.delete("content-length");
        outHeaders.delete("transfer-encoding");
        if (!isCompaction) {
          return new Response(responseBytes, { status: upstream.status, headers: outHeaders });
        }
        compactions += 1;
        const entry = started.observed.filter((item) => item.kind === "compaction").at(-1)!;
        compactionStarted.resolve(entry);
        const aborted = deferred<boolean>();
        const onAbort = () => aborted.resolve(true);
        if (req.signal.aborted) onAbort();
        else req.signal.addEventListener("abort", onAbort, { once: true });
        const wasAborted = await Promise.race([
          compactionHold.promise.then(() => false),
          aborted.promise,
          stopped.promise.then(() => true),
        ]);
        req.signal.removeEventListener("abort", onAbort);
        if (wasAborted) return new Response(null, { status: 499 });
        compactionFinished.resolve(entry);
        return new Response(responseBytes, { status: upstream.status, headers: outHeaders });
      },
    });

    const baseUrl = `http://127.0.0.1:${server.port}`;
    return {
      baseUrl,
      chatUrl: `${baseUrl}/v4/ai/language-model`,
      compactionStarted,
      compactionHold,
      compactionFinished,
      compactionCount: () => compactions,
      stop() {
        stopped.resolve(undefined);
        compactionHold.resolve(undefined);
        server.stop(true);
        started.gateway.stop();
      },
    };
  }

  function waitForTraceMatch(root: string, pattern: RegExp, cleanups: Array<() => void>): Promise<string> {
    const tracePath = join(root, "trace.log");
    const initial = trace(root).match(pattern);
    if (initial) return Promise.resolve(initial[0]);
    return new Promise<string>((resolveMatch) => {
      let done = false;
      let watcher: ReturnType<typeof watch> | undefined;
      const check = () => {
        if (done) return;
        const hit = trace(root).match(pattern);
        if (!hit) return;
        done = true;
        watcher?.close();
        resolveMatch(hit[0]);
      };
      watcher = watch(existsSync(tracePath) ? tracePath : root, { persistent: false }, check);
      cleanups.push(() => {
        if (done) return;
        done = true;
        watcher?.close();
      });
      check();
    });
  }

  // With context_window=400_000, max_tokens=8192, FX_AUTO_COMPACT_PERCENT=10:
  // usable=391_808, compact_at=39_180, fixed≈4_350, duePoint≈43_095.
  // - Turn 1 reply (~17k tokens): total ≈ 21.4k (44% of duePoint - fixed).
  // - Turn 2 reply (~9k tokens):  total ≈ 30.4k (67% of duePoint - fixed),
  //   strictly below the 7/8 soft threshold (~38.25k, and below 7/8*compact_at).
  // - Turn 3 user (~10k tokens):  total ≈ 40.5k (93% of duePoint - fixed),
  //   strictly above the 7/8 soft threshold and strictly below duePoint (~43.1k).
  const ASYNC_TURN1_PAD = nonRepeatingText(68_000, 1, OLDER_UNIT);
  const ASYNC_TURN2_PAD = nonRepeatingText(36_000, 2, OLDER_UNIT);
  const ASYNC_TURN3_PAD = nonRepeatingText(40_000, 3, OLDER_UNIT);
  const ASYNC_BLOCK_CONTENT = "Snapshot preserving ALPHA-11.";

  const cases = [
    { id: "T1", family: FAMILIES.anthropic },
    { id: "T2", family: FAMILIES.openai },
  ] as const;

  for (const { id, family } of cases) {
    test.skipIf(!runAsyncCompaction)(
      `[dev-experiment:async-compaction] ${id} ${family.name} soft threshold launches held bg compaction, unblocks main turn, splices post-snapshot turns (E1, E2, E3, E4, E11)`,
      async () => {
        const { root, home, cwd } = fixture(family.model);
        const started = startProviderGateway({
          models: [{ id: family.model, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 8192 }],
          defaultModel: family.model,
          step: (request) => {
            const latest = lastUserText(request.body);
            if (latest.includes("TURN 4")) {
              const conversation = conversationOf(request.body);
              const hasBlock = conversation.length > 0 && blockKeyOf(conversation[0]!) !== null && JSON.stringify(conversation[0]).includes("ALPHA-11");
              const hasCharlie = conversation.slice(1).some((msg) => msg.role === "user" && JSON.stringify(msg.content).includes("CHARLIE-33"));
              return {
                kind: "final",
                text: hasBlock && hasCharlie
                  ? "Recall ok: ALPHA-11 from snapshot block and CHARLIE-33 from kept turn."
                  : `Missing context: hasBlock=${hasBlock} hasCharlie=${hasCharlie}`,
              };
            }
            if (latest.includes("TURN 3")) return { kind: "final", text: "TURN 3 ACK CHARLIE-33." };
            if (latest.includes("TURN 2")) return { kind: "final", text: `TURN 2 ACK BRAVO-22. ${ASYNC_TURN2_PAD}` };
            return { kind: "final", text: `TURN 1 ACK ALPHA-11. ${ASYNC_TURN1_PAD}` };
          },
          compaction: () => ({ kind: "block", content: ASYNC_BLOCK_CONTENT }),
        });
        const proxy = startHeldCompactionProxy(started);
        const env: Record<string, string> = {
          PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
          AI_GATEWAY_API_KEY: "synthetic-provider-compaction", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
          ...sanitizerOptions(),
          FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: family.model, FX_AUTO_COMPACT_PERCENT: "10",
          FX_TRACE_LOG: join(root, "trace.log"),
          FX_GATEWAY_BASE_URL: proxy.baseUrl, FX_GATEWAY_CHAT_URL: proxy.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: proxy.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${proxy.baseUrl}/coding-agent/v1/models`,
        };
        const acp = new AcpSession({ bin: FX_BIN, cwd, env, args: ["--full-access"], timeoutMs: 12_000 });
        const cleanups: Array<() => void> = [];
        const agentTextSince = (from: number) =>
          acp.notifications
            .slice(from)
            .filter((note) => note.method === "session/update" && (note.params as any)?.update?.sessionUpdate === "agent_message_chunk")
            .map((note) => String((note.params as any)?.update?.content?.text ?? ""))
            .join("");
        const assertNoCompactingUi = (from: number) => {
          for (const note of acp.notifications.slice(from)) {
            const raw = JSON.stringify(note);
            expect(raw.toLowerCase(), `E2: unexpected compacting indicator in ACP notification: ${raw}`).not.toContain("compacting");
            const update = (note.params as any)?.update;
            if (update?.sessionUpdate === "notice") {
              expect(raw.toLowerCase(), `E2: unexpected compaction notice in ACP notification: ${raw}`).not.toContain("compact");
            }
          }
        };

        let passed = false;
        try {
          // Request ACP v1 session notices so E2 would catch any emitted notice;
          // no observer hooks are configured, so bg compaction stays enabled.
          await acp.initialize({ clientCapabilities: { session: { notices: {} } } });
          const { sessionId } = await acp.newSession(cwd);

          await acp.prompt(sessionId, "TURN 1 Record token ALPHA-11.");
          expect(proxy.compactionCount()).toBe(0);

          await acp.prompt(sessionId, "TURN 2 Record token BRAVO-22.");
          expect(proxy.compactionCount()).toBe(0);

          const turn3Mark = acp.notifications.length;
          let turn3FinishedBeforeRelease = false;
          try {
            await acp.prompt(sessionId, `TURN 3 Record token CHARLIE-33. ${ASYNC_TURN3_PAD}`, { timeoutMs: 10_000 });
            turn3FinishedBeforeRelease = !proxy.compactionHold.settled();
          } catch (err) {
            if (proxy.compactionStarted.settled() && !proxy.compactionHold.settled()) {
              throw new Error(`E1 violation: Turn 3 blocked while bg compaction was held (${err instanceof Error ? err.message : String(err)})`);
            }
            throw err;
          }
          expect(turn3FinishedBeforeRelease, "E1: Turn 3 must finish before releasing compactionHold").toBe(true);
          expect(agentTextSince(turn3Mark)).toContain("TURN 3 ACK CHARLIE-33");

          const turn3Decisions = trace(root).match(/event=decision turn_id=3 [^\n]+/g) ?? [];
          expect(turn3Decisions.some((line) => line.includes("decision=compact"))).toBe(false);
          expect(turn3Decisions.some((line) => line.includes("decision=no_op"))).toBe(true);

          // On binaries with bg compaction compiled in (or once bg_launch is
          // traced), wait for the worker's loopback POST so a fast Turn 3 reply
          // cannot race ahead of it; on b3e6502eb9, fail immediately (RULES V4, V6).
          if (proxy.compactionCount() === 0 && (binaryHasBgSnapshot() || /\bbg_launch\b/.test(trace(root)))) {
            await proxy.compactionStarted.promise;
          }
          expect(
            proxy.compactionCount(),
            "E1: expected soft-threshold Turn 3 to launch a background provider compaction request",
          ).toBeGreaterThanOrEqual(1);
          expect(proxy.compactionHold.settled(), "E1: compactionHold must remain unreleased while checking launch").toBe(false);

          const compactionReq = await proxy.compactionStarted.promise;
          expect(isCompactionRequest(compactionReq.body)).toBe(true);
          if (family.name === "anthropic") {
            expect(compactionReq.body.providerOptions?.anthropic?.compaction).toEqual({ type: "summarize" });
          } else {
            expect(compactionReq.body.providerOptions?.openai?.compactionTrigger).toBe(true);
          }
          const compactionPromptText = JSON.stringify(compactionReq.body.prompt);
          expect(compactionPromptText).toContain("ALPHA-11");
          expect(compactionPromptText).not.toContain("CHARLIE-33");
          assertNoCompactingUi(turn3Mark);

          proxy.compactionHold.resolve(undefined);
          const finishedCompaction = await proxy.compactionFinished.promise;
          const blockKey = finishedCompaction.block ?? compactionReq.block;
          expect(blockKey).toBeTruthy();

          const terminalBgEvent = await waitForTraceMatch(root, /\b(bg_done|bg_discard|bg_cancel|bg_unavailable|bg_skip_cap)\b/, cleanups);
          expect(terminalBgEvent).toBe("bg_done");

          const turn4Mark = acp.notifications.length;
          const beforeTurn4 = started.observed.length;
          await acp.prompt(sessionId, "TURN 4 Record token DELTA-44 and recall the Turn 1 and Turn 3 tokens.", { timeoutMs: 10_000 });
          assertNoCompactingUi(turn3Mark);

          const turn4Body = agentRequestFor(started.observed, beforeTurn4, 4)!;
          expect(turn4Body).toBeDefined();
          expect(turn4Body.prompt.slice(0, leadingSystem(turn4Body.prompt)).map(withoutCacheMarkers)).toEqual(
            compactionReq.body.prompt.slice(0, leadingSystem(compactionReq.body.prompt)).map(withoutCacheMarkers),
          );

          const conversation = conversationOf(turn4Body);
          expect(conversation[0]?.role).toBe("assistant");
          expect(blockKeyOf(conversation[0]!)).toBe(blockKey!);
          expect(JSON.stringify(conversation[0])).toContain("ALPHA-11");

          const afterBlock = conversation.slice(1);
          const afterBlockText = JSON.stringify(afterBlock);
          expect(afterBlock.some((msg) => blockKeyOf(msg) !== null)).toBe(false);
          expect(afterBlockText).not.toContain("ALPHA-11");

          const charlieUser = afterBlock.flatMap((msg, i) => (msg.role === "user" && JSON.stringify(msg.content).includes("CHARLIE-33") ? [i] : []));
          const charlieReply = afterBlock.flatMap((msg, i) => (msg.role === "assistant" && JSON.stringify(msg.content).includes("TURN 3 ACK CHARLIE-33") ? [i] : []));
          const deltaUser = afterBlock.flatMap((msg, i) => (msg.role === "user" && JSON.stringify(msg.content).includes("DELTA-44") ? [i] : []));
          expect(charlieUser).toHaveLength(1);
          expect(charlieReply).toHaveLength(1);
          expect(deltaUser).toHaveLength(1);
          expect(charlieUser[0]!).toBeLessThan(charlieReply[0]!);
          expect(charlieReply[0]!).toBeLessThan(deltaUser[0]!);

          if (compactionPromptText.includes("BRAVO-22")) {
            expect(afterBlockText).not.toContain("BRAVO-22");
          } else {
            const bravoUser = afterBlock.findIndex((msg) => msg.role === "user" && JSON.stringify(msg.content).includes("BRAVO-22"));
            expect(bravoUser).toBeGreaterThanOrEqual(0);
            expect(bravoUser).toBeLessThan(charlieUser[0]!);
          }

          const turn4Reply = agentTextSince(turn4Mark);
          expect(turn4Reply).toContain("ALPHA-11");
          expect(turn4Reply).toContain("CHARLIE-33");
          expect(trace(root)).toMatch(/\bbg_splice\b/);
          expect(started.counts).toEqual({ provider: 1, blocks: 1, fx: 0 });
          expect(started.edits).toEqual([]);
          passed = true;
        } finally {
          for (const cleanup of cleanups) cleanup();
          proxy.compactionHold.resolve(undefined);
          await acp.close().catch(() => {});
          proxy.stop();
          if (passed) rmSync(root, { recursive: true, force: true });
          else {
            writeFileSync(join(root, "requests.json"), JSON.stringify(started.observed.map((request) => request.body), null, 1));
            console.error(`async compaction evidence retained: ${root} edits=${JSON.stringify(started.edits)} counts=${JSON.stringify(started.counts)}`);
          }
        }
      },
      15_000,
    );
  }
}
