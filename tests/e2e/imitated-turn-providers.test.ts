// A model can write past the end of its reply, and a provider's own copy of the
// reply can carry that text back to the model later.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx, type FxRunResult } from "../evals/eval-helpers";
import { expectNoImitation, GOOD_TEXT, IMITATED_MARK, imitatedMessage } from "./fixtures/imitated-turn";
import { completion as chatCompletion, createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { completion as responsesCompletion, path as responsesPath } from "./fixtures/responses";
import { completion as anthropicCompletion, path as anthropicPath } from "./fixtures/anthropic-messages";
import { geminiCall, geminiFinalText, geminiFinishToolCalls, geminiOpening, sseData } from "./fixtures/tool-stream-parity";
import { onlySessionId, savedText } from "./saved-sessions";
import { fakeGatewayFinalText, fakeGatewaySse, FAKE_GATEWAY_MODEL, startDynamicFakeGateway } from "./tmux-helpers";
const ASK_TIMEOUT = 60_000;
const TEST_TIMEOUT = 180_000;
const FIRST_TEXT = "FIRST_TURN_SENTINEL the pull request still waits for its checks.";
const AFTER_TOOL_TEXT = "AFTER_TOOL_SENTINEL done.";
const SECOND_TEXT = "SECOND_PART_SENTINEL the second part stays.";
const IMITATED = imitatedMessage("monitor");
const SHELL_COMMAND = "touch imitated-ran";
const TURN1_REPLAY = "REPLAY_TURN1_SENTINEL";
const TURN2_REPLAY = "REPLAY_TURN2_SENTINEL";
const TURN2B_REPLAY = "REPLAY_TURN2B_SENTINEL";
type Harness = {
  home: string;
  workspace: string;
  ask(args: string[]): Promise<FxRunResult>;
  requests(): string[];
  setFirstReply(reply: ((body: any) => Response) | null): void;
  close(): void;
};
type Row = {
  name: string;
  start: () => Harness;
  firstReply: (body: any) => Response;
  secondReply: (body: any) => Response;
  shell?: boolean;
  replay?: boolean;
  gateway?: boolean;
  goodTexts?: string[];
};
function isolated() {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home"), workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), "{}", { mode: 0o600 });
  return { root, home, workspace };
}

function gatewayReply(parts: Array<{ id: string; text: string; metadata: Record<string, unknown> }>, command?: string): Response {
  const events: object[] = parts.flatMap((part) => [
    { type: "text-start", id: part.id, providerMetadata: part.metadata },
    { type: "text-delta", id: part.id, delta: part.text },
    { type: "text-end", id: part.id },
  ]);
  if (command) events.push({ type: "tool-call", toolCallId: "imitated_call", toolName: "shell", input: { request: { action: "run", command, yield_time_ms: 30_000 } } });
  const reason = command ? "tool-calls" : "stop";
  events.push({ type: "finish", finishReason: { unified: reason, raw: reason }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } });
  return fakeGatewaySse(events);
}

function gatewayTextParts(raw: string): string[] {
  const prompt = JSON.parse(raw).prompt as Array<{ role: string; content: unknown }>;
  return prompt
    .filter((message) => message.role === "assistant" && Array.isArray(message.content))
    .flatMap((message) => (message.content as Array<{ type?: string; text?: string }>)
      .filter((part) => part.type === "text" && typeof part.text === "string")
      .map((part) => part.text!));
}

function geminiReply(model: string, text: string, signature: string, command?: string): Response {
  const events = [
    geminiOpening(model),
    sseData({ event_type: "step.start", index: 0, step: { type: "thought" } }),
    sseData({ event_type: "step.delta", index: 0, delta: { type: "thought_signature", signature } }),
    sseData({ event_type: "step.stop", index: 0 }),
    sseData({ event_type: "step.start", index: 1, step: { type: "model_output" } }),
    sseData({ event_type: "step.delta", index: 1, delta: { type: "text", text } }),
    sseData({ event_type: "step.stop", index: 1 }),
  ];
  if (command) {
    events.push(geminiCall(2, { id: "imitated_call", name: "shell", args: { request: { action: "run", command, yield_time_ms: 30_000 } } }, false), geminiFinishToolCalls());
  } else {
    events.push(sseData({ event_type: "interaction.completed", interaction: { id: "int-held", status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 6 } } }), sseData("[DONE]"));
  }
  return new Response(events.join(""), { headers: { "content-type": "text/event-stream" } });
}

function gatewayHarness(): Harness {
  const { root, home, workspace } = isolated();
  let first: ((body: any) => Response) | null = null;
  const gateway = startDynamicFakeGateway((body) => {
    const next = first;
    first = null;
    return next ? next(JSON.parse(body)) : fakeGatewayFinalText(AFTER_TOOL_TEXT);
  });
  const env = {
    HOME: home, AI_GATEWAY_API_KEY: "imitated-turn-fixture", VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    FX_MODEL: FAKE_GATEWAY_MODEL, FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1",
  };
  return {
    home, workspace,
    ask: (args) => runFx(["ask", "--json", "--full-access", ...args], { cwd: workspace, env, timeoutMs: ASK_TIMEOUT }),
    requests: () => gateway.requests.map((request) => request.body),
    setFirstReply: (reply) => { first = reply; },
    close: () => { gateway.stop(); cleanupIsolatedTestHome(root); },
  };
}

function customHarness(protocol: "openai-chat-completions" | "openai-responses" | "anthropic-messages"): Harness {
  const path = protocol === "openai-responses" ? responsesPath : protocol === "anthropic-messages" ? anthropicPath : "/v1/chat/completions";
  const plain = (model: string, text: string) => protocol === "openai-responses" ? responsesCompletion(model, text) : protocol === "anthropic-messages" ? anthropicCompletion(model, text) : chatCompletion(model, text);
  let first: ((body: any) => Response) | null = null;
  const f = createConfiguredProviderFixture(undefined, {
    [path]: (body) => { const next = first; first = null; return next ? next(body) : plain(body.model, AFTER_TOOL_TEXT); },
  });
  f.settings.providers.local.protocol = protocol;
  f.save();
  return {
    home: f.home, workspace: f.workspace,
    ask: (args) => runFx(["ask", "--json", "--full-access", ...args], { cwd: f.workspace, env: f.env, timeoutMs: ASK_TIMEOUT }),
    requests: () => f.requests.filter((request) => request.path === path).map((request) => JSON.stringify(request.body)),
    setFirstReply: (reply) => { first = reply; },
    close: () => f.close(),
  };
}

function googleHarness(): Harness {
  const { root, home, workspace } = isolated();
  let first: ((body: any) => Response) | null = null;
  const rawBodies: string[] = [];
  const server = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      if (request.method === "GET" && url.pathname === "/v1beta/models") {
        return Response.json({ models: [{ name: "models/gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen", supportedGenerationMethods: ["generateContent"], thinking: true }] });
      }
      const raw = await request.text();
      const body = raw.length > 0 ? JSON.parse(raw) : {};
      if (typeof body.system_instruction === "string" && body.system_instruction.includes("Generate a short title")) return geminiFinalText(body.model, "Saved Gemini Session");
      rawBodies.push(raw);
      const next = first;
      first = null;
      return next ? next(body) : geminiFinalText(body.model, AFTER_TOOL_TEXT);
    },
  });
  const env = {
    HOME: home, GEMINI_API_KEY: "AIza-fake-gemini-key-for-e2e-tests", FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${server.port}`,
    FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_TEST_SKIP_ONBOARDING: "1", FX_E2E_DISABLE_DOTENV: "1",
    AI_GATEWAY_API_KEY: undefined, VERCEL_OIDC_TOKEN: undefined, FX_MODEL: undefined, FX_PROVIDER: undefined,
    FX_GATEWAY_BASE_URL: undefined, FX_GATEWAY_CHAT_URL: undefined,
  };
  return {
    home, workspace,
    ask: (args) => runFx(["ask", "--json", "--full-access", "--provider", "google", ...args], { cwd: workspace, env, timeoutMs: ASK_TIMEOUT }),
    requests: () => rawBodies,
    setFirstReply: (reply) => { first = reply; },
    close: () => { server.stop(true); cleanupIsolatedTestHome(root); },
  };
}

function customRow(name: string, protocol: "openai-chat-completions" | "openai-responses" | "anthropic-messages", completion: (model: string, text: string) => Response): Row {
  return {
    name,
    start: () => customHarness(protocol),
    firstReply: (body) => completion(body.model, FIRST_TEXT),
    secondReply: (body) => completion(body.model, `${GOOD_TEXT}\n\n${IMITATED}`),
  };
}

function gatewayRow(name: string, secondReply: () => Response, goodTexts?: string[]): Row {
  return {
    name, start: gatewayHarness, shell: true, replay: true, gateway: true, goodTexts,
    firstReply: () => gatewayReply([{ id: "answer_1", text: FIRST_TEXT, metadata: { openai: { itemId: TURN1_REPLAY } } }]),
    secondReply,
  };
}

const ROWS: Row[] = [
  {
    name: "Google Gemini", start: googleHarness, shell: true, replay: true,
    firstReply: (body) => geminiReply(body.model, FIRST_TEXT, TURN1_REPLAY),
    secondReply: (body) => geminiReply(body.model, `${GOOD_TEXT}\n\n${IMITATED}`, TURN2_REPLAY, SHELL_COMMAND),
  },
  customRow("custom Chat Completions", "openai-chat-completions", chatCompletion),
  customRow("custom Responses", "openai-responses", responsesCompletion),
  customRow("custom Anthropic Messages", "anthropic-messages", anthropicCompletion),
  gatewayRow("AI Gateway", () => gatewayReply([{
    id: "answer_1", text: `${GOOD_TEXT}\n\n${IMITATED}`, metadata: { openai: { itemId: TURN2_REPLAY } },
  }], SHELL_COMMAND)),
  gatewayRow("AI Gateway two text parts", () => gatewayReply([
    { id: "answer_1", text: GOOD_TEXT, metadata: { openai: { itemId: TURN2_REPLAY } } },
    { id: "answer_2", text: `${SECOND_TEXT}\n\n${IMITATED}`, metadata: { openai: { itemId: TURN2B_REPLAY } } },
  ], SHELL_COMMAND), [GOOD_TEXT, SECOND_TEXT]),
];

test.each(ROWS)("$name: an imitated part is not shown, run, saved or replayed", async (row) => {
  const goodTexts = row.goodTexts ?? [GOOD_TEXT];
  const h = row.start();
  try {
    h.setFirstReply(row.firstReply);
    const turn1 = await h.ask(["First prompt."]);
    expect(turn1.code, turn1.stdout + turn1.stderr).toBe(0);
    const id = onlySessionId(h.home);
    h.setFirstReply(row.secondReply);
    const turn2 = await h.ask(["--resume", id, "Second prompt."]);
    expect(turn2.code, turn2.stdout + turn2.stderr).toBe(0);
    if (row.shell) expect(existsSync(join(h.workspace, "imitated-ran"))).toBe(false);
    const output = JSON.parse(turn2.stdout).output as string;
    for (const text of goodTexts) expect(output.split(text).length - 1).toBe(1);
    expectNoImitation(output);
    const saved = savedText(h.home, id);
    for (const text of goodTexts) expect(saved).toContain(text);
    expect(saved).not.toContain(IMITATED_MARK);
    const beforeTurn3 = h.requests().length;
    h.setFirstReply(null);
    const turn3 = await h.ask(["--resume", id, "Third prompt."]);
    expect(turn3.code, turn3.stdout + turn3.stderr).toBe(0);
    const raw = h.requests()[beforeTurn3] ?? "";
    if (row.gateway) {
      // A fix that cuts only the text breaks fx's saved text-part offsets.
      const turn4 = await h.ask(["--resume", id, "Fourth prompt."]);
      expect(turn4.code, turn4.stdout + turn4.stderr).toBe(0);
      expect(turn4.stderr).not.toMatch(/error/i);
    }
    if (row.replay) expect(raw).toContain(TURN1_REPLAY);
    const parts = row.gateway ? gatewayTextParts(raw) : [];
    for (const text of goodTexts) {
      expect(raw).toContain(text);
      if (row.gateway) expect(parts.some((part) => part.includes(text))).toBe(true);
    }
    for (const body of h.requests()) expect(body).not.toContain(IMITATED_MARK);
  } finally {
    h.close();
  }
}, TEST_TIMEOUT);

test.each([
  { name: "Google Gemini", start: googleHarness, reply: (body: any, text: string) => geminiReply(body.model, text, TURN1_REPLAY, "touch really-ran") },
  { name: "AI Gateway", start: gatewayHarness, reply: (_body: any, text: string) => gatewayReply([{ id: "answer_1", text, metadata: { openai: { itemId: TURN1_REPLAY } } }], "touch really-ran") },
])("$name: a long run of blank lines before a real tool call is kept short, and the call runs", async ({ start, reply }) => {
  const h = start();
  try {
    h.setFirstReply((body) => reply(body, `${GOOD_TEXT}\n${"\n".repeat(200)}${SECOND_TEXT}`));
    const turn = await h.ask(["First prompt."]);
    expect(turn.code, turn.stdout + turn.stderr).toBe(0);
    expect(existsSync(join(h.workspace, "really-ran"))).toBe(true);
    const resumed = await h.ask(["--resume", onlySessionId(h.home), "Second prompt."]);
    expect(resumed.code, resumed.stdout + resumed.stderr).toBe(0);
    for (const raw of h.requests().slice(1)) {
      expect(raw).toContain(SECOND_TEXT);
      expect(raw).not.toContain("\\n".repeat(22));
    }
  } finally {
    h.close();
  }
}, TEST_TIMEOUT);
