// End-to-end tests for AI Gateway provider replay metadata scoping, response-only
// gateway metadata stripping, tool-history flattening when a model drops tools,
// and cross-model / loopback-endpoint replay boundaries.

import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server, type Socket } from "node:net";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  runFx,
  runTeardownSync,
} from "../evals/eval-helpers";
import { createConfiguredProviderFixture } from "./fixtures/chat-completions";
import {
  fakeGatewayFinalText,
  fakeGatewaySse,
  startDynamicFakeGateway,
  TITLE_GENERATION_MARKER,
} from "./tmux-helpers";
import { endedLogLines, rebuildLog, sessionDir } from "./saved-sessions";

const TIMEOUT_MS = 30_000;
const OPENAI_MODEL = "openai/gpt-5.5";
const OPENAI_ALT_MODEL = "openai/gpt-4o";
const OPENAI_ULTRA_MODEL = "openai/gpt-6-astra";
const NON_OPENAI_MODEL = "zai/glm-5.3";

type PromptPart = Record<string, any>;
type PromptMessage = { role: string; content: PromptPart[] | string; providerOptions?: Record<string, any> };
type GatewayRequestBody = {
  prompt: PromptMessage[];
  tools?: unknown[];
  providerOptions?: Record<string, any>;
};

/** Loopback proxy that rejects every request and logs its first line so tests prove zero outside traffic. */
class WatchProxy {
  readonly tried: string[] = [];
  private constructor(private readonly server: Server) {}

  static async start(): Promise<WatchProxy> {
    const server = createServer();
    const proxy = new WatchProxy(server);
    server.on("connection", (socket) => {
      let head = "";
      socket.on("data", (chunk) => {
        head += chunk.toString("latin1");
        const end = head.indexOf("\r\n");
        if (end < 0) return;
        proxy.tried.push(head.slice(0, end).split(" ").slice(0, 2).join(" "));
        socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
      });
      socket.on("error", () => {});
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    this.server.close();
  }
}

type CatalogEntry = {
  id: string;
  type: string;
  owned_by?: string;
  tags: string[];
  supported_parameters?: string[];
  pricing?: Record<string, unknown>;
};

function toolModel(id: string, extra: Partial<CatalogEntry> = {}): CatalogEntry {
  return {
    id,
    type: "language",
    tags: ["tool-use"],
    supported_parameters: ["tools", "max_tokens"],
    ...extra,
  };
}

function ultrafastModel(id: string, extra: Partial<CatalogEntry> = {}): CatalogEntry {
  return toolModel(id, {
    pricing: {
      service_tiers: {
        ultrafast: { input: "0.00006", output: "0.0003", input_cache_read: "0.000006" },
      },
    },
    ...extra,
  });
}

function textItem(id: string, text: string, providerMetadata?: Record<string, unknown>) {
  return [
    { type: "text-start", id, ...(providerMetadata !== undefined ? { providerMetadata } : {}) },
    { type: "text-delta", id, delta: text },
    { type: "text-end", id },
  ];
}

function finishEvent(
  reason: "stop" | "tool-calls" = "stop",
  providerMetadata?: Record<string, unknown>,
) {
  return {
    type: "finish",
    finishReason: { unified: reason, raw: reason },
    usage: { inputTokens: { total: 4 }, outputTokens: { total: 6 } },
    ...(providerMetadata !== undefined ? { providerMetadata } : {}),
  };
}

function parseBody(raw: string): GatewayRequestBody {
  return JSON.parse(raw) as GatewayRequestBody;
}

function assistantMessages(body: GatewayRequestBody): PromptMessage[] {
  return body.prompt.filter((message) => message.role === "assistant");
}

function assistantParts(body: GatewayRequestBody): PromptPart[] {
  return assistantMessages(body).flatMap((message) =>
    Array.isArray(message.content) ? message.content : [{ type: "text", text: message.content }],
  );
}

function assistantLogLines(home: string, sessionId: string): Array<Record<string, any>> {
  return (endedLogLines(home, sessionId) as Array<Record<string, any>>).filter(
    (line) => line.kind === "item" && line.type === "assistant",
  );
}

function hasGatewayKey(value: unknown): boolean {
  if (!value || typeof value !== "object") return false;
  if (Array.isArray(value)) return value.some(hasGatewayKey);
  for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
    if (key === "gateway" || hasGatewayKey(entry)) return true;
  }
  return false;
}

function expectNoEmptyProviderOptions(part: PromptPart) {
  if (Object.prototype.hasOwnProperty.call(part, "providerOptions")) {
    expect(part.providerOptions).toBeDefined();
    expect(Object.keys(part.providerOptions)).not.toHaveLength(0);
    if (Object.prototype.hasOwnProperty.call(part.providerOptions, "openai")) {
      expect(part.providerOptions.openai).toBeDefined();
      expect(Object.keys(part.providerOptions.openai)).not.toHaveLength(0);
    }
  }
}

function expectNoOpenAiTextPhaseOrItemId(part: PromptPart) {
  const openai = part.providerOptions?.openai;
  if (openai !== undefined) {
    expect(Object.prototype.hasOwnProperty.call(openai, "itemId")).toBe(false);
    expect(Object.prototype.hasOwnProperty.call(openai, "phase")).toBe(false);
  }
  expectNoEmptyProviderOptions(part);
}

interface Harness {
  home: string;
  fxHome: string;
  workspace: string;
  settingsPath: string;
  proxy: WatchProxy;
  gateway: ReturnType<typeof startDynamicFakeGateway>;
  setModels: (next: CatalogEntry[]) => void;
  setHandler: (fn: (body: string) => Response | Promise<Response>) => void;
  setReplies: (replies: Response[]) => void;
  writeSettings: (settings: Record<string, unknown>) => void;
  clearCatalogCache: () => void;
  env: (extra?: Record<string, string | undefined>) => Record<string, string | undefined>;
  ask: (
    args: string[],
    extra?: Record<string, string | undefined>,
    opts?: { allowNonZero?: boolean },
  ) => Promise<{ code: number | null; stdout: string; stderr: string; json: any }>;
  close: () => void;
}

const cleanups: Array<() => void> = [];

afterEach(() => {
  const steps = cleanups.splice(0).reverse().map((fn, index) => [`cleanup-${index}`, fn] as const);
  runTeardownSync(steps);
});

async function createHarness(
  initialModels: CatalogEntry[] = [toolModel(OPENAI_MODEL), toolModel(NON_OPENAI_MODEL)],
  initialSettings: Record<string, unknown> = {},
): Promise<Harness> {
  const home = createIsolatedTestHome();
  const fxHome = join(home, ".fx");
  const workspace = join(home, "workspace");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  const settingsPath = join(fxHome, "settings.json");
  writeFileSync(settingsPath, JSON.stringify(initialSettings) + "\n", { mode: 0o600 });

  let models: CatalogEntry[] = initialModels;
  let handler: (body: string) => Response | Promise<Response> = () => fakeGatewayFinalText("OK");

  const proxy = await WatchProxy.start();
  const gateway = startDynamicFakeGateway((body) => handler(body), {
    models: () => models,
    usage: (url) => (url.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: "5.00", token_pass: null }) : null),
  });

  const env = (extra: Record<string, string | undefined> = {}): Record<string, string | undefined> => ({
    HOME: home,
    FX_HOME: fxHome,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
    AI_GATEWAY_API_KEY: "synthetic-gateway-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    HTTP_PROXY: proxy.url,
    HTTPS_PROXY: proxy.url,
    http_proxy: undefined,
    https_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
    ...extra,
  });

  let closed = false;
  const close = () => {
    if (closed) return;
    closed = true;
    runTeardownSync([
      ["gateway.stop", () => gateway.stop()],
      ["proxy.stop", () => proxy.stop()],
      ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
    ]);
  };
  cleanups.push(close);

  return {
    home,
    fxHome,
    workspace,
    settingsPath,
    proxy,
    gateway,
    setModels(next) {
      models = next;
    },
    setHandler(fn) {
      handler = fn;
    },
    setReplies(replies) {
      const queue = [...replies];
      handler = () => queue.shift() ?? new Response("unexpected request", { status: 500 });
    },
    writeSettings(settings) {
      writeFileSync(settingsPath, JSON.stringify(settings) + "\n", { mode: 0o600 });
    },
    clearCatalogCache() {
      const cacheDir = join(fxHome, "model-catalog");
      if (existsSync(cacheDir)) rmSync(cacheDir, { recursive: true, force: true });
    },
    env,
    async ask(args, extra = {}, opts = {}) {
      const result = await runFx(["ask", "--json", "--auto", ...args], {
        cwd: workspace,
        env: env(extra),
        timeoutMs: 20_000,
      });
      expect(proxy.tried).toEqual([]);
      if (!opts.allowNonZero) {
        expect({ code: result.code, stderr: result.stderr, stdout: result.stdout }).toMatchObject({ code: 0 });
      }
      const json = result.stdout.trim() ? JSON.parse(result.stdout) : null;
      return { code: result.code, stdout: result.stdout, stderr: result.stderr, json };
    },
    close,
  };
}

describe("AI Gateway provider replay metadata scope", () => {
  // --- Working-today controls (must pass on main) ---

  test("B1 control: direct allowlisted OpenAI models keep openai itemId and phase on assistant text", async () => {
    const allowed = [
      "openai/gpt-5.5",
      "openai/chatgpt-4o-latest",
      "openai/codex-mini-latest",
      "openai/o3-mini",
      "openai/O4-mini",
    ];
    for (const model of allowed) {
      const h = await createHarness([toolModel(model, { owned_by: "openai" })]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("msg_1", "Checking.", { openai: { itemId: "msg_1", phase: "commentary" } }),
          ...textItem("msg_2", "Done.", { openai: { itemId: "msg_2", phase: "final_answer" } }),
          finishEvent("stop"),
        ]),
        fakeGatewayFinalText("Resumed."),
      ]);
      const first = await h.ask(["Turn 1"], { FX_MODEL: model });
      await h.ask(["--resume", first.json.session_id, "Turn 2"], { FX_MODEL: model });
      expect(h.gateway.requests).toHaveLength(2);
      const parts = assistantParts(parseBody(h.gateway.requests[1]!.body));
      expect(parts).toEqual([
        { type: "text", text: "Checking.", providerOptions: { openai: { itemId: "msg_1", phase: "commentary" } } },
        { type: "text", text: "Done.", providerOptions: { openai: { itemId: "msg_2", phase: "final_answer" } } },
      ]);
      expect(h.proxy.tried).toEqual([]);
      h.close();
    }

    // Ultrafast on an allowlisted OpenAI model emits only: ["openai"] and keeps openai.{itemId,phase}.
    const ultra = await createHarness([ultrafastModel(OPENAI_ULTRA_MODEL, { owned_by: "openai" })]);
    ultra.setReplies([
      fakeGatewaySse([
        ...textItem("msg_u", "Fast.", { openai: { itemId: "msg_u", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const u1 = await ultra.ask(["--ultrafast", "Turn 1"], { FX_MODEL: OPENAI_ULTRA_MODEL });
    await ultra.ask(["--ultrafast", "--resume", u1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_ULTRA_MODEL });
    const req2 = parseBody(ultra.gateway.requests[1]!.body);
    expect(req2.providerOptions?.gateway?.only).toEqual(["openai"]);
    expect(assistantParts(req2)).toEqual([
      { type: "text", text: "Fast.", providerOptions: { openai: { itemId: "msg_u", phase: "final_answer" } } },
    ]);
    expect(ultra.proxy.tried).toEqual([]);
  }, TIMEOUT_MS);

  test("B1 control: non-strict provider_order and empty settings provider_order keep openai itemId and phase on OpenAI", async () => {
    for (const settings of [
      { provider_order: ["azure"], provider_strict: false },
      { provider_order: [], provider_strict: true },
    ]) {
      const h = await createHarness([toolModel(OPENAI_MODEL)], settings);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("msg_k", "Keep.", { openai: { itemId: "msg_k", phase: "final_answer" } }),
          finishEvent("stop"),
        ]),
        fakeGatewayFinalText("Resumed."),
      ]);
      const first = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
      await h.ask(["--resume", first.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
      const req2 = parseBody(h.gateway.requests[1]!.body);
      expect(req2.providerOptions?.gateway?.only).toBeUndefined();
      if (!settings.provider_strict) {
        expect(req2.providerOptions?.gateway?.order).toEqual(["azure"]);
      } else {
        expect(req2.providerOptions?.gateway?.order).toBeUndefined();
      }
      expect(assistantParts(req2)).toEqual([
        { type: "text", text: "Keep.", providerOptions: { openai: { itemId: "msg_k", phase: "final_answer" } } },
      ]);
      h.close();
    }
  }, TIMEOUT_MS);

  test("B1 control: non-text replay metadata stays intact on non-OpenAI Gateway models", async () => {
    const h = await createHarness([toolModel(NON_OPENAI_MODEL)]);
    writeFileSync(join(h.workspace, "info.txt"), "INFO_LINE\n");
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r1" },
        { type: "reasoning-end", id: "r1", providerMetadata: { openai: { reasoningEncryptedContent: "ENC_R1", itemId: "rs_after" } } },
        { type: "reasoning-start", id: "r2" },
        { type: "reasoning-end", id: "r2", providerMetadata: { anthropic: { signature: "SIG_ANTH" } } },
        {
          type: "tool-call",
          toolCallId: "call_1",
          toolName: "read_file",
          input: { path: "info.txt" },
          providerMetadata: { vertex: { thoughtSignature: "THOUGHT_SIG" } },
        },
        finishEvent("tool-calls"),
      ]),
      fakeGatewaySse([
        {
          type: "custom",
          kind: "openai.compaction",
          providerMetadata: { openai: { type: "compaction", itemId: "cmp_keep", encryptedContent: "ENC_CMP_KEEP" } },
        },
        ...textItem("t_done", "Read it."),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const first = await runFx(["ask", "--json", "--yolo", "Read info.txt"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: NON_OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(first.code, first.stderr).toBe(0);
    const sid = JSON.parse(first.stdout).session_id;
    const resumed = await runFx(["ask", "--json", "--yolo", "--resume", sid, "Continue"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: NON_OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(resumed.code, resumed.stderr).toBe(0);
    expect(h.proxy.tried).toEqual([]);
    expect(h.gateway.requests).toHaveLength(3);
    const parts = assistantParts(parseBody(h.gateway.requests[2]!.body));
    expect(parts.find((p) => p.type === "reasoning" && p.providerOptions?.openai?.reasoningEncryptedContent === "ENC_R1")?.providerOptions)
      .toEqual({ openai: { reasoningEncryptedContent: "ENC_R1", itemId: "rs_after" } });
    expect(parts.find((p) => p.type === "reasoning" && p.providerOptions?.anthropic?.signature === "SIG_ANTH")?.providerOptions)
      .toEqual({ anthropic: { signature: "SIG_ANTH" } });
    expect(parts.find((p) => p.type === "tool-call" && p.toolCallId === "call_1")?.providerOptions)
      .toEqual({ vertex: { thoughtSignature: "THOUGHT_SIG" } });
    expect(parts.find((p) => p.type === "custom" && p.kind === "openai.compaction")?.providerOptions)
      .toEqual({ openai: { type: "compaction", itemId: "cmp_keep", encryptedContent: "ENC_CMP_KEEP" } });
  }, TIMEOUT_MS);

  test("B1 control: consecutive text-start items keep paragraph boundary and separate replay parts on non-OpenAI model", async () => {
    // Without other metadata, visible output keeps the "\n\n" boundary.
    const plain = await createHarness([toolModel(NON_OPENAI_MODEL)]);
    plain.setReplies([
      fakeGatewaySse([
        ...textItem("m1", "First.", { openai: { itemId: "m1", phase: "commentary" } }),
        ...textItem("m2", "Second.", { openai: { itemId: "m2", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const p1 = await plain.ask(["Turn 1"], { FX_MODEL: NON_OPENAI_MODEL });
    expect(p1.json.output).toBe("First.\n\nSecond.");
    await plain.ask(["--resume", p1.json.session_id, "Turn 2"], { FX_MODEL: NON_OPENAI_MODEL });
    const pTexts = assistantParts(parseBody(plain.gateway.requests[1]!.body))
      .filter((part) => part.type === "text")
      .map((part) => part.text);
    expect(pTexts.join("\n\n")).toBe("First.\n\nSecond.");
    plain.close();

    // When another part retains provider_replay, consecutive text items stay separate replay parts.
    const withReasoning = await createHarness([toolModel(NON_OPENAI_MODEL)]);
    withReasoning.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r" },
        { type: "reasoning-end", id: "r", providerMetadata: { anthropic: { signature: "SIG_KEEP" } } },
        ...textItem("m1", "First.", { openai: { itemId: "m1", phase: "commentary" } }),
        ...textItem("m2", "Second.", { openai: { itemId: "m2", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const r1 = await withReasoning.ask(["Turn 1"], { FX_MODEL: NON_OPENAI_MODEL });
    expect(r1.json.output).toBe("First.\n\nSecond.");
    await withReasoning.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: NON_OPENAI_MODEL });
    const rTexts = assistantParts(parseBody(withReasoning.gateway.requests[1]!.body))
      .filter((part) => part.type === "text")
      .map((part) => part.text);
    expect(rTexts).toEqual(["First.", "Second."]);
  }, TIMEOUT_MS);

  test("B1 control: alias model rejects --ultrafast before sending a request", async () => {
    const h = await createHarness([ultrafastModel("vmc/team")]);
    for (const [args, extra] of [
      [["--ultrafast", "Hi"], { FX_MODEL: "vmc/team" }],
      [["Hi"], { FX_MODEL: "vmc/team", FX_ULTRAFAST: "1" }],
    ] as const) {
      const res = await h.ask([...args], extra, { allowNonZero: true });
      expect(res.code).toBe(1);
      expect(res.json?.error).toBe("UltrafastUnavailable");
    }
    expect(h.gateway.requests).toHaveLength(0);
  }, TIMEOUT_MS);

  test("B1 control: custom openai-responses provider keeps assistant message phase replay", async () => {
    const proxy = await WatchProxy.start();
    cleanups.push(() => proxy.stop());
    let turn = 0;
    const f = createConfiguredProviderFixture(undefined, {
      "/v1/responses": () => {
        turn += 1;
        const output = turn === 1
          ? [
              { id: "msg_c", type: "message", role: "assistant", status: "completed", phase: "commentary", content: [{ type: "output_text", text: "Thinking.", annotations: [] }] },
              { id: "msg_f", type: "message", role: "assistant", status: "completed", phase: "final_answer", content: [{ type: "output_text", text: "Answer.", annotations: [] }] },
            ]
          : [
              { id: "msg_2", type: "message", role: "assistant", status: "completed", phase: "final_answer", content: [{ type: "output_text", text: "Followup.", annotations: [] }] },
            ];
        return new Response(
          `event: response.completed\ndata: ${JSON.stringify({ type: "response.completed", sequence_number: 0, response: { id: `resp_${turn}`, object: "response", status: "completed", model: "local-model", output } })}\n\n`,
          { headers: { "content-type": "text/event-stream" } },
        );
      },
    });
    cleanups.push(() => f.close());
    f.settings.providers.local.protocol = "openai-responses";
    f.save();
    const env = {
      ...f.env,
      FX_HOME: join(f.home, ".fx"),
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_TEST_GATEWAY_CHAT_URL: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      HTTP_PROXY: proxy.url,
      HTTPS_PROXY: proxy.url,
      http_proxy: undefined,
      https_proxy: undefined,
      ALL_PROXY: undefined,
      all_proxy: undefined,
      NO_PROXY: undefined,
      no_proxy: undefined,
    };
    const r1 = await runFx(["ask", "--json", "--auto", "Turn 1"], { cwd: f.workspace, env, timeoutMs: 20_000 });
    expect(r1.code, r1.stderr).toBe(0);
    const sid = JSON.parse(r1.stdout).session_id;
    const r2 = await runFx(["ask", "--json", "--auto", "--resume", sid, "Turn 2"], { cwd: f.workspace, env, timeoutMs: 20_000 });
    expect(r2.code, r2.stderr).toBe(0);
    expect(proxy.tried).toEqual([]);
    const req2 = f.requests.filter((r) => r.path === "/v1/responses").at(-1)!.body;
    const assistantInputs = (req2.input as any[]).filter((item) => item.type === "message" && item.role === "assistant");
    expect(assistantInputs.map((item) => ({ phase: item.phase, text: item.content?.[0]?.text }))).toEqual([
      { phase: "commentary", text: "Thinking." },
      { phase: "final_answer", text: "Answer." },
    ]);
  }, TIMEOUT_MS);

  test("B3 control: catalog with tools keeps raw tool-call, role tool, and provider replay", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    writeFileSync(join(h.workspace, "keep.txt"), "KEEP_SENTINEL\n");
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r" },
        { type: "reasoning-end", id: "r", providerMetadata: { openai: { reasoningEncryptedContent: "SIG_KEEP_T" } } },
        { type: "tool-call", toolCallId: "c_keep", toolName: "read_file", input: { path: "keep.txt" }, providerMetadata: { openai: { itemId: "fc_keep" } } },
        finishEvent("tool-calls"),
      ]),
      fakeGatewayFinalText("Read."),
      fakeGatewayFinalText("Again."),
    ]);
    const r1 = await runFx(["ask", "--json", "--yolo", "Read keep.txt"], { cwd: h.workspace, env: h.env({ FX_MODEL: OPENAI_MODEL }), timeoutMs: 20_000 });
    expect(r1.code, r1.stderr).toBe(0);
    const sid = JSON.parse(r1.stdout).session_id;
    const r2 = await runFx(["ask", "--json", "--yolo", "--resume", sid, "Follow up"], { cwd: h.workspace, env: h.env({ FX_MODEL: OPENAI_MODEL }), timeoutMs: 20_000 });
    expect(r2.code, r2.stderr).toBe(0);
    expect(h.proxy.tried).toEqual([]);
    expect(h.gateway.requests).toHaveLength(3);
    const req = parseBody(h.gateway.requests[2]!.body);
    expect((req.tools ?? []).length).toBeGreaterThan(0);
    expect(req.prompt.some((m) => m.role === "tool")).toBe(true);
    expect(assistantParts(req).some((p) => p.type === "tool-call" && p.toolCallId === "c_keep")).toBe(true);
    expect(JSON.stringify(req.prompt)).toContain("SIG_KEEP_T");
  }, TIMEOUT_MS);

  test("B3 control: tool-less assistant messages keep reasoning and custom compaction replay when tools are omitted", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r" },
        { type: "reasoning-end", id: "r", providerMetadata: { openai: { reasoningEncryptedContent: "SIG_TL" } } },
        { type: "custom", kind: "openai.compaction", providerMetadata: { openai: { type: "compaction", itemId: "cmp_tl", encryptedContent: "ENC_TL" } } },
        ...textItem("t", "Compacted."),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("After."),
    ]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    h.setModels([toolModel(OPENAI_MODEL, { tags: [], supported_parameters: ["max_tokens"] })]);
    h.clearCatalogCache();
    await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    const req = parseBody(h.gateway.requests.at(-1)!.body);
    expect(req.tools).toEqual([]);
    const parts = assistantParts(req);
    expect(parts.some((p) => p.type === "reasoning" && p.providerOptions?.openai?.reasoningEncryptedContent === "SIG_TL")).toBe(true);
    expect(parts.some((p) => p.type === "custom" && p.kind === "openai.compaction" && p.providerOptions?.openai?.itemId === "cmp_tl")).toBe(true);
    h.close();

    // Empty-text tool-less compaction block stays intact when "tools" is omitted.
    const emptyCmp = await createHarness([toolModel(OPENAI_MODEL)]);
    emptyCmp.setReplies([fakeGatewayFinalText("Seed."), fakeGatewayFinalText("After.")]);
    const e1 = await emptyCmp.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    rebuildLog(emptyCmp.home, e1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "",
          provider_replay: {
            source: { provider: "gateway", model: OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "custom", kind: "openai.compaction", providerOptions: { openai: { type: "compaction", itemId: "cmp_empty", encryptedContent: "ENC_EMPTY" } } },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    emptyCmp.setModels([toolModel(OPENAI_MODEL, { tags: [], supported_parameters: ["max_tokens"] })]);
    emptyCmp.clearCatalogCache();
    await emptyCmp.ask(["--resume", e1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    const eReq = parseBody(emptyCmp.gateway.requests.at(-1)!.body);
    expect(eReq.tools).toEqual([]);
    expect(assistantParts(eReq).some((p) => p.type === "custom" && p.kind === "openai.compaction" && p.providerOptions?.openai?.itemId === "cmp_empty")).toBe(true);
  }, TIMEOUT_MS);

  test("G1 control: switching Gateway model strips provider replay and returning restores it", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL), toolModel(OPENAI_ALT_MODEL)]);
    h.setReplies([
      fakeGatewaySse([
        ...textItem("msg_a", "From A.", { openai: { itemId: "msg_a", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("From B."),
      fakeGatewayFinalText("Back to A."),
    ]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    const sid = r1.json.session_id;
    await h.ask(["--resume", sid, "--model", OPENAI_ALT_MODEL, "Turn 2"], { FX_MODEL: OPENAI_ALT_MODEL });
    expect(h.gateway.requests[1]!.headers.get("ai-language-model-id")).toBe(OPENAI_ALT_MODEL);
    expect(assistantParts(parseBody(h.gateway.requests[1]!.body))).toEqual([{ type: "text", text: "From A." }]);

    await h.ask(["--resume", sid, "--model", OPENAI_MODEL, "Turn 3"], { FX_MODEL: OPENAI_MODEL });
    expect(h.gateway.requests[2]!.headers.get("ai-language-model-id")).toBe(OPENAI_MODEL);
    expect(assistantMessages(parseBody(h.gateway.requests[2]!.body))[0]!.content).toEqual([
      { type: "text", text: "From A.", providerOptions: { openai: { itemId: "msg_a", phase: "final_answer" } } },
    ]);
  }, TIMEOUT_MS);

  test("G1 control: gateway_endpoint resume across ephemeral loopback ports preserves provider replay", async () => {
    const home = createIsolatedTestHome();
    const fxHome = join(home, ".fx");
    const workspace = join(home, "workspace");
    mkdirSync(fxHome, { recursive: true, mode: 0o700 });
    mkdirSync(workspace, { recursive: true, mode: 0o700 });
    const keyPath = join(fxHome, "ep.key");
    writeFileSync(keyPath, "vck_replay_endpoint_key\n", { mode: 0o600 });
    chmodSync(keyPath, 0o600);
    const proxy = await WatchProxy.start();
    const gw1 = startDynamicFakeGateway(
      () => fakeGatewaySse([...textItem("msg_ep", "Port one.", { openai: { itemId: "msg_ep", phase: "final_answer" } }), finishEvent("stop")]),
      { models: [toolModel(OPENAI_MODEL)], usage: (u) => (u.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: "5.00", token_pass: null }) : null) },
    );
    const gw2 = startDynamicFakeGateway(
      () => fakeGatewayFinalText("Port two."),
      { models: [toolModel(OPENAI_MODEL)], usage: (u) => (u.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: "5.00", token_pass: null }) : null) },
    );
    cleanups.push(() => {
      runTeardownSync([
        ["gw1.stop", () => gw1.stop()],
        ["gw2.stop", () => gw2.stop()],
        ["proxy.stop", () => proxy.stop()],
        ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
      ]);
    });
    expect(gw1.baseUrl).not.toBe(gw2.baseUrl);
    const writeEp = (baseUrl: string) =>
      writeFileSync(
        join(fxHome, "settings.json"),
        JSON.stringify({ gateway_endpoint: { base_url: baseUrl, auth: { type: "bearer", file: "ep.key" } }, models: { gateway: OPENAI_MODEL } }),
        { mode: 0o600 },
      );
    const epEnv = {
      HOME: home,
      FX_HOME: fxHome,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_GATEWAY_BASE_URL: undefined,
      FX_GATEWAY_CHAT_URL: undefined,
      FX_TEST_GATEWAY_CHAT_URL: undefined,
      FX_TEST_GATEWAY_MODELS_URL: undefined,
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      AI_GATEWAY_API_KEY: "unused-env-key",
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      HTTP_PROXY: proxy.url,
      HTTPS_PROXY: proxy.url,
      http_proxy: undefined,
      https_proxy: undefined,
      ALL_PROXY: undefined,
      all_proxy: undefined,
      NO_PROXY: undefined,
      no_proxy: undefined,
    };
    writeEp(gw1.baseUrl);
    const r1 = await runFx(["ask", "--json", "--auto", "Turn 1"], { cwd: workspace, env: epEnv, timeoutMs: 20_000 });
    expect(r1.code, r1.stderr).toBe(0);
    const sid = JSON.parse(r1.stdout).session_id;
    writeEp(gw2.baseUrl);
    const r2 = await runFx(["ask", "--json", "--auto", "--resume", sid, "Turn 2"], { cwd: workspace, env: epEnv, timeoutMs: 20_000 });
    expect(r2.code, r2.stderr).toBe(0);
    expect(proxy.tried).toEqual([]);
    expect(gw1.requests).toHaveLength(1);
    expect(gw2.requests).toHaveLength(1);
    expect(assistantParts(parseBody(gw2.requests[0]!.body))).toEqual([
      { type: "text", text: "Port one.", providerOptions: { openai: { itemId: "msg_ep", phase: "final_answer" } } },
    ]);
  }, TIMEOUT_MS);

  // --- Bug-exposing tests (must fail on unfixed main, pass after fix) ---

  test("B1: excluded direct Gateway models strip openai itemId and phase on live tool-loop and resume", async () => {
    const excluded = [
      "zai/glm-5.3",
      "openai/gpt-oss-120b",
      "azure/gpt-6.1-sol",
      "openrouter/openai/gpt-6-luna",
      "openai/text-embedding-3-small",
      "test",
    ];
    for (const model of excluded) {
      const h = await createHarness([toolModel(model)]);
      writeFileSync(join(h.workspace, "doc.txt"), "DOC_VALUE\n");
      h.setReplies([
        fakeGatewaySse([
          ...textItem("msg_step1", "Reading.", { openai: { itemId: "msg_step1", phase: "commentary" } }),
          { type: "tool-call", toolCallId: "c1", toolName: "read_file", input: { path: "doc.txt" } },
          finishEvent("tool-calls"),
        ]),
        fakeGatewaySse([
          ...textItem("msg_step2", "Finished.", { openai: { itemId: "msg_step2", phase: "final_answer" } }),
          finishEvent("stop"),
        ]),
        fakeGatewayFinalText("Resumed."),
      ]);
      const r1 = await runFx(["ask", "--json", "--yolo", "Read doc.txt"], {
        cwd: h.workspace,
        env: h.env({ FX_MODEL: model }),
        timeoutMs: 20_000,
      });
      expect(r1.code, `${model}: ${r1.stderr}`).toBe(0);
      const sid = JSON.parse(r1.stdout).session_id;
      const saved = assistantLogLines(h.home, sid);
      const r2 = await runFx(["ask", "--json", "--yolo", "--resume", sid, "Continue"], {
        cwd: h.workspace,
        env: h.env({ FX_MODEL: model }),
        timeoutMs: 20_000,
      });
      expect(r2.code, `${model} resume: ${r2.stderr}`).toBe(0);
      expect(h.proxy.tried).toEqual([]);
      expect(h.gateway.requests).toHaveLength(3);
      for (const [reqIndex, expectedTexts] of [[1, ["Reading."]], [2, ["Reading.", "Finished."]]] as const) {
        const textParts = assistantParts(parseBody(h.gateway.requests[reqIndex]!.body)).filter((p) => p.type === "text");
        expect(textParts.map((p) => p.text), `${model} req ${reqIndex} texts`).toEqual([...expectedTexts]);
        for (const part of textParts) {
          expect(Object.prototype.hasOwnProperty.call(part, "providerOptions"), `${model} req ${reqIndex}: ${JSON.stringify(part)}`).toBe(false);
        }
      }
      // Recomputed self.needed: turns whose only metadata was stripped openai.{itemId,phase} persist no provider_replay.
      expect(saved, `${model} turn 1 assistant count`).toHaveLength(2);
      expect(saved[0]?.data?.provider_replay, `${model} step 1 replay`).toBeNull();
      expect(saved[1]?.data?.provider_replay, `${model} step 2 replay`).toBeNull();
      h.close();
    }
  }, TIMEOUT_MS);

  test("B1: aliases and routers without finalProvider or only_openai strip openai itemId and phase", async () => {
    for (const model of ["vercel/auto", "vmc/team", "router/coding"]) {
      const h = await createHarness([toolModel(model)]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("msg_a", "Routed.", { openai: { itemId: "msg_a", phase: "final_answer" } }),
          finishEvent("stop"),
        ]),
        fakeGatewayFinalText("Resumed."),
      ]);
      const r1 = await h.ask(["Turn 1"], { FX_MODEL: model });
      await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: model });
      const textParts = assistantParts(parseBody(h.gateway.requests[1]!.body)).filter((p) => p.type === "text");
      expect(textParts).toEqual([{ type: "text", text: "Routed." }]);
      expect(assistantLogLines(h.home, r1.json.session_id)[0]?.data?.provider_replay, `${model} log replay`).toBeNull();
      h.close();
    }
  }, TIMEOUT_MS);

  test("B1: capture routing enforces finalProvider and allowlisted canonicalSlug", async () => {
    // 1. finalProvider (or resolvedProvider alone): "azure" on openai/gpt-5.5 strips at capture.
    for (const routing of [
      { finalProvider: "azure", canonicalSlug: OPENAI_MODEL },
      { resolvedProvider: "azure", canonicalSlug: OPENAI_MODEL },
    ]) {
      const h = await createHarness([toolModel(OPENAI_MODEL)]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("m_az", "Via azure.", { openai: { itemId: "m_az", phase: "final_answer" } }),
          finishEvent("stop", { gateway: { routing } }),
        ]),
        fakeGatewayFinalText("Next."),
      ]);
      const r1 = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
      expect(assistantLogLines(h.home, r1.json.session_id)[0]?.data?.provider_replay, JSON.stringify(routing)).toBeNull();
      await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
      expect(assistantParts(parseBody(h.gateway.requests[1]!.body))).toEqual([{ type: "text", text: "Via azure." }]);
      h.close();
    }

    // 2. finalProvider: "openai" on excluded direct models still strips at capture.
    for (const model of ["openai/gpt-oss-120b", "azure/gpt-6.1-sol"]) {
      const h = await createHarness([toolModel(model)]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("m_oss", "Excluded.", { openai: { itemId: "m_oss", phase: "final_answer" } }),
          finishEvent("stop", { gateway: { routing: { finalProvider: "openai", canonicalSlug: model } } }),
        ]),
        fakeGatewayFinalText("Next."),
      ]);
      const r1 = await h.ask(["Turn 1"], { FX_MODEL: model });
      expect(assistantLogLines(h.home, r1.json.session_id)[0]?.data?.provider_replay, model).toBeNull();
      await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: model });
      expect(assistantParts(parseBody(h.gateway.requests[1]!.body))).toEqual([{ type: "text", text: "Excluded." }]);
      h.close();
    }

    // 3. Alias + finalProvider: "openai" + allowlisted canonicalSlug captures and sends ONLY when only_openai.
    {
      const h = await createHarness([toolModel("vmc/team")]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("m_ok", "Alias ok.", { openai: { itemId: "m_ok", phase: "final_answer" } }),
          finishEvent("stop", { gateway: { routing: { finalProvider: "openai", canonicalSlug: OPENAI_MODEL } } }),
        ]),
        fakeGatewayFinalText("Unrestricted."),
        fakeGatewayFinalText("Strict openai."),
      ]);
      const r1 = await h.ask(["Turn 1"], { FX_MODEL: "vmc/team" });
      const sid = r1.json.session_id;
      expect(assistantLogLines(h.home, sid)[0]?.data?.provider_replay).not.toBeNull();

      await h.ask(["--resume", sid, "Turn 2"], { FX_MODEL: "vmc/team" });
      expect(assistantParts(parseBody(h.gateway.requests[1]!.body))).toEqual([{ type: "text", text: "Alias ok." }]);

      await h.ask(["--resume", sid, "Turn 3"], { FX_MODEL: "vmc/team", FX_PROVIDER_ORDER: "openai", FX_PROVIDER_STRICT: "1" });
      const req3 = parseBody(h.gateway.requests[2]!.body);
      expect(req3.providerOptions?.gateway?.only).toEqual(["openai"]);
      const firstAsst = assistantMessages(req3)[0]!;
      expect(firstAsst.content).toEqual([
        { type: "text", text: "Alias ok.", providerOptions: { openai: { itemId: "m_ok", phase: "final_answer" } } },
      ]);
      h.close();
    }

    // 4. Alias + finalProvider: "openai" with absent, non-allowlisted, malformed, or non-string canonicalSlug strips at capture.
    const invalidRoutings: Array<Record<string, unknown>> = [
      { finalProvider: "openai" },
      { finalProvider: "openai", canonicalSlug: "openai/gpt-oss-120b" },
      { finalProvider: "openai", canonicalSlug: "openai/bad slug/.." },
      { finalProvider: "openai", canonicalSlug: "openai/gpt-5\x1b[2J" },
      { finalProvider: "openai", canonicalSlug: 7 },
    ];
    for (const routing of invalidRoutings) {
      const h = await createHarness([toolModel("vmc/team")]);
      h.setReplies([
        fakeGatewaySse([
          ...textItem("m_bad", "Alias bad.", { openai: { itemId: "m_bad", phase: "final_answer" } }),
          finishEvent("stop", { gateway: { routing } }),
        ]),
        fakeGatewayFinalText("Strict."),
      ]);
      const r1 = await h.ask(["Turn 1"], { FX_MODEL: "vmc/team" });
      expect(assistantLogLines(h.home, r1.json.session_id)[0]?.data?.provider_replay, JSON.stringify(routing)).toBeNull();
      await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: "vmc/team", FX_PROVIDER_ORDER: "openai", FX_PROVIDER_STRICT: "1" });
      const req2 = parseBody(h.gateway.requests[1]!.body);
      expect(req2.providerOptions?.gateway?.only).toEqual(["openai"]);
      expect(assistantParts(req2)).toEqual([{ type: "text", text: "Alias bad." }]);
      h.close();
    }
  }, TIMEOUT_MS);

  test("B1: send routing strips on only_other and never overrides excluded direct models with only_openai", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    h.setReplies([
      fakeGatewaySse([
        ...textItem("m_send", "Saved.", { openai: { itemId: "m_send", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Azure only."),
      fakeGatewayFinalText("Mixed only."),
      fakeGatewayFinalText("OpenAI only."),
    ]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    const sid = r1.json.session_id;

    // provider_strict + ["azure"] -> only_other -> strip
    await h.ask(["--resume", sid, "Turn 2"], { FX_MODEL: OPENAI_MODEL, FX_PROVIDER_ORDER: "azure", FX_PROVIDER_STRICT: "1" });
    const reqAz = parseBody(h.gateway.requests[1]!.body);
    expect(reqAz.providerOptions?.gateway?.only).toEqual(["azure"]);
    expect(assistantMessages(reqAz)[0]!.content).toEqual([{ type: "text", text: "Saved." }]);

    // provider_strict + ["openai", "bedrock"] -> only_other -> strip
    await h.ask(["--resume", sid, "Turn 3"], { FX_MODEL: OPENAI_MODEL, FX_PROVIDER_ORDER: "openai,bedrock", FX_PROVIDER_STRICT: "1" });
    const reqMix = parseBody(h.gateway.requests[2]!.body);
    expect(reqMix.providerOptions?.gateway?.only).toEqual(["openai", "bedrock"]);
    expect(assistantMessages(reqMix)[0]!.content).toEqual([{ type: "text", text: "Saved." }]);

    // provider_strict + ["openai"] -> only_openai -> keep
    await h.ask(["--resume", sid, "Turn 4"], { FX_MODEL: OPENAI_MODEL, FX_PROVIDER_ORDER: "openai", FX_PROVIDER_STRICT: "1" });
    const reqOai = parseBody(h.gateway.requests[3]!.body);
    expect(reqOai.providerOptions?.gateway?.only).toEqual(["openai"]);
    expect(assistantMessages(reqOai)[0]!.content).toEqual([
      { type: "text", text: "Saved.", providerOptions: { openai: { itemId: "m_send", phase: "final_answer" } } },
    ]);
    h.close();

    // Excluded direct model with a pre-existing saved replay still strips under only_openai.
    const excl = await createHarness([toolModel("openai/gpt-oss-120b")]);
    excl.setReplies([fakeGatewayFinalText("Seed."), fakeGatewayFinalText("Resumed.")]);
    const s1 = await excl.ask(["Turn 1"], { FX_MODEL: "openai/gpt-oss-120b" });
    rebuildLog(excl.home, s1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          ...line.data,
          provider_replay: {
            source: { provider: "gateway", model: "openai/gpt-oss-120b" },
            parts_json: JSON.stringify([
              { type: "text", offset: 0, length: line.data.text.length, providerOptions: { openai: { itemId: "old_oss", phase: "final_answer" } } },
            ]),
          },
        },
      };
    });
    await excl.ask(["--resume", s1.json.session_id, "Turn 2"], { FX_MODEL: "openai/gpt-oss-120b", FX_PROVIDER_ORDER: "openai", FX_PROVIDER_STRICT: "1" });
    const reqExcl = parseBody(excl.gateway.requests[1]!.body);
    expect(reqExcl.providerOptions?.gateway?.only).toEqual(["openai"]);
    expect(assistantParts(reqExcl)).toEqual([{ type: "text", text: "Seed." }]);
  }, TIMEOUT_MS);

  test("B1: stripping text openai itemId and phase preserves sibling keys and omits empty objects", async () => {
    const h = await createHarness([toolModel(NON_OPENAI_MODEL)]);
    h.setReplies([
      fakeGatewaySse([
        ...textItem("m1", "One.", { openai: { itemId: "m1", phase: "commentary", customKey: "keep" }, anthropic: { x: 1 } }),
        ...textItem("m2", "Two.", { openai: { itemId: "m2", phase: "final_answer" }, anthropic: { y: 2 } }),
        ...textItem("m3", "Three.", { openai: { itemId: "m3", phase: "final_answer" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: NON_OPENAI_MODEL });
    await h.ask(["--resume", r1.json.session_id, "Turn 2"], { FX_MODEL: NON_OPENAI_MODEL });
    const parts = assistantParts(parseBody(h.gateway.requests[1]!.body));
    expect(parts).toEqual([
      { type: "text", text: "One.", providerOptions: { openai: { customKey: "keep" }, anthropic: { x: 1 } } },
      { type: "text", text: "Two.", providerOptions: { anthropic: { y: 2 } } },
      { type: "text", text: "Three." },
    ]);
    expect(Object.prototype.hasOwnProperty.call(parts[2]!, "providerOptions")).toBe(false);
    expect(Object.prototype.hasOwnProperty.call(parts[1]!.providerOptions, "openai")).toBe(false);
    // Also verify itemId/phase were stripped at capture when sibling keys remain.
    const savedReplay = assistantLogLines(h.home, r1.json.session_id)[0]?.data?.provider_replay;
    expect(savedReplay).not.toBeNull();
    const savedParts = JSON.parse(savedReplay.parts_json) as PromptPart[];
    expect(savedParts.map((p) => p.type)).toEqual(["text", "text", "text"]);
    expect(savedParts[0]?.providerOptions).toEqual({ openai: { customKey: "keep" }, anthropic: { x: 1 } });
    expect(savedParts[1]?.providerOptions).toEqual({ anthropic: { y: 2 } });
    expect(Object.prototype.hasOwnProperty.call(savedParts[2]!, "providerOptions")).toBe(false);
    for (const part of savedParts) expectNoOpenAiTextPhaseOrItemId(part);
  }, TIMEOUT_MS);

  test("B1: pre-fix saved session with openai itemId and phase on non-OpenAI model strips on resume", async () => {
    const h = await createHarness([toolModel(NON_OPENAI_MODEL)]);
    h.setReplies([fakeGatewayFinalText("First.\n\nSecond."), fakeGatewayFinalText("Resumed.")]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: NON_OPENAI_MODEL });
    const sid = r1.json.session_id;
    // Matches the exact on-disk provider_replay layout written by pre-fix builds.
    rebuildLog(h.home, sid, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "First.\n\nSecond.",
          provider_replay: {
            source: { provider: "gateway", model: NON_OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "text", offset: 0, length: 6, providerOptions: { openai: { itemId: "old_1", phase: "commentary", customKey: "sib" } } },
              { type: "text", offset: 8, length: 7, providerOptions: { openai: { itemId: "old_2", phase: "final_answer" } } },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    const r2 = await h.ask(["--resume", sid, "Turn 2"], { FX_MODEL: NON_OPENAI_MODEL });
    expect(r2.code).toBe(0);
    expect(assistantParts(parseBody(h.gateway.requests[1]!.body))).toEqual([
      { type: "text", text: "First.", providerOptions: { openai: { customKey: "sib" } } },
      { type: "text", text: "Second." },
    ]);
  }, TIMEOUT_MS);

  test("B2: response-only gateway metadata is never replayed on any part live or on resume", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    writeFileSync(join(h.workspace, "b2.txt"), "B2_FILE\n");
    const gwMeta = (id: string) => ({ generationId: id, routing: { finalProvider: "openai" } });
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r1" },
        { type: "reasoning-end", id: "r1", providerMetadata: { openai: { reasoningEncryptedContent: "ENC_B2" }, gateway: gwMeta("gen_r1") } },
        ...textItem("t1", "Searching.", { openai: { itemId: "t1", phase: "commentary" }, gateway: gwMeta("gen_t1") }),
        {
          type: "tool-call",
          toolCallId: "ps_1",
          toolName: "exa_search",
          input: { query: "test" },
          providerExecuted: true,
          providerMetadata: { vertex: { thoughtSignature: "VS_PS" }, gateway: gwMeta("gen_ps") },
        },
        { type: "tool-result", toolCallId: "ps_1", result: { results: [{ title: "T", url: "https://example.com" }] }, providerMetadata: { gateway: gwMeta("gen_pr") } },
        ...textItem("t2", "Reading.", { openai: { itemId: "t2", phase: "commentary" }, gateway: gwMeta("gen_t2") }),
        { type: "tool-call", toolCallId: "c_1", toolName: "read_file", input: { path: "b2.txt" }, providerMetadata: { openai: { itemId: "fc_1" }, gateway: gwMeta("gen_c1") } },
        finishEvent("tool-calls"),
      ]),
      fakeGatewaySse([
        {
          type: "custom",
          kind: "openai.compaction",
          providerMetadata: { openai: { type: "compaction", itemId: "cmp_b2", encryptedContent: "ENC_CMP_B2" }, gateway: gwMeta("gen_cmp") },
        },
        ...textItem("t3", "Done.", { openai: { itemId: "t3", phase: "final_answer" }, gateway: gwMeta("gen_t3") }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const r1 = await runFx(["ask", "--json", "--yolo", "Run search and read"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(r1.code, r1.stderr).toBe(0);
    const sid = JSON.parse(r1.stdout).session_id;
    const r2 = await runFx(["ask", "--json", "--yolo", "--resume", sid, "Follow up"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(r2.code, r2.stderr).toBe(0);
    expect(h.proxy.tried).toEqual([]);
    expect(h.gateway.requests).toHaveLength(3);
    for (const idx of [1, 2]) {
      const prompt = parseBody(h.gateway.requests[idx]!.body).prompt;
      for (const msg of prompt) {
        if (msg.role === "assistant" || msg.role === "tool") {
          const content = Array.isArray(msg.content) ? msg.content : [];
          for (const part of content) {
            expect(hasGatewayKey(part.providerOptions), `req ${idx} leaked gateway: ${JSON.stringify(part)}`).toBe(false);
            expectNoEmptyProviderOptions(part);
          }
        }
      }
    }
    // Non-gateway sibling metadata stays intact on resume.
    const parts = assistantParts(parseBody(h.gateway.requests[2]!.body));
    expect(parts.some((p) => p.type === "reasoning" && p.providerOptions?.openai?.reasoningEncryptedContent === "ENC_B2")).toBe(true);
    expect(parts.some((p) => p.type === "tool-call" && p.toolCallId === "ps_1" && p.providerOptions?.vertex?.thoughtSignature === "VS_PS")).toBe(true);
    expect(parts.some((p) => p.type === "tool-call" && p.toolCallId === "c_1" && p.providerOptions?.openai?.itemId === "fc_1")).toBe(true);
    expect(parts.some((p) => p.type === "custom" && p.providerOptions?.openai?.itemId === "cmp_b2")).toBe(true);
    expect(parts.some((p) => p.type === "text" && p.text === "Done." && p.providerOptions?.openai?.itemId === "t3" && p.providerOptions?.openai?.phase === "final_answer")).toBe(true);
    // Saved log omits gateway metadata inside provider_replay, and actually kept non-gateway replay.
    let savedWithReplay = 0;
    for (const line of assistantLogLines(h.home, sid)) {
      if (line.data?.provider_replay?.parts_json) {
        savedWithReplay += 1;
        expect(line.data.provider_replay.parts_json).not.toContain('"gateway"');
      }
    }
    expect(savedWithReplay).toBeGreaterThan(0);
    h.close();

    // Pre-fix saved log containing providerOptions.gateway strips on resume.
    const pre = await createHarness([toolModel(OPENAI_MODEL)]);
    pre.setReplies([fakeGatewayFinalText("Hello."), fakeGatewayFinalText("Resumed.")]);
    const p1 = await pre.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    rebuildLog(pre.home, p1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "Hello.",
          provider_replay: {
            source: { provider: "gateway", model: OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "reasoning", text: "", providerOptions: { openai: { reasoningEncryptedContent: "ENC_OLD" }, gateway: { generationId: "gen_old_r" } } },
              { type: "text", offset: 0, length: 6, providerOptions: { openai: { itemId: "old_t", phase: "final_answer" }, gateway: { generationId: "gen_old_t" } } },
              { type: "custom", kind: "openai.compaction", providerOptions: { openai: { type: "compaction", itemId: "old_c", encryptedContent: "ENC_OLD_C" }, gateway: { generationId: "gen_old_c" } } },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    const p2 = await pre.ask(["--resume", p1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    expect(p2.code).toBe(0);
    const pParts = assistantParts(parseBody(pre.gateway.requests[1]!.body));
    for (const part of pParts) {
      expect(hasGatewayKey(part.providerOptions), `pre-fix leaked gateway: ${JSON.stringify(part)}`).toBe(false);
      expectNoEmptyProviderOptions(part);
    }
    expect(pParts.find((p) => p.type === "reasoning")?.providerOptions).toEqual({ openai: { reasoningEncryptedContent: "ENC_OLD" } });
    expect(pParts.find((p) => p.type === "text")).toEqual({ type: "text", text: "Hello.", providerOptions: { openai: { itemId: "old_t", phase: "final_answer" } } });
    expect(pParts.find((p) => p.type === "custom")?.providerOptions).toEqual({ openai: { type: "compaction", itemId: "old_c", encryptedContent: "ENC_OLD_C" } });
  }, TIMEOUT_MS);

  test("B2: empty providerMetadata and gateway-only custom parts omit providerOptions and redundant replay", async () => {
    // 1. Live empty {} and gateway-only metadata on text and custom parts.
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    h.setReplies([
      fakeGatewaySse([
        { type: "custom", kind: "openai.compaction", providerMetadata: { gateway: { generationId: "gen_only" } } },
        { type: "custom", kind: "openai.compaction", providerMetadata: {} },
        ...textItem("t_empty", "Plain.", {}),
        ...textItem("t_gw", "More.", { gateway: { generationId: "gen_t_only" } }),
        finishEvent("stop"),
      ]),
      fakeGatewayFinalText("Resumed."),
    ]);
    const r1 = await h.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    const sid = r1.json.session_id;
    expect(assistantLogLines(h.home, sid)[0]?.data?.provider_replay).toBeNull();
    await h.ask(["--resume", sid, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    const parts = assistantParts(parseBody(h.gateway.requests[1]!.body));
    expect(parts.filter((p) => p.type === "custom")).toEqual([]);
    expect(parts.filter((p) => p.type === "text").map((p) => p.text).join("")).toBe("Plain.More.");
    for (const part of parts) {
      expect(Object.prototype.hasOwnProperty.call(part, "providerOptions"), JSON.stringify(part)).toBe(false);
    }
    h.close();

    // 2. Pre-fix saved log with empty {} and gateway-only custom/text parts omits them cleanly on resume.
    const pre = await createHarness([toolModel(OPENAI_MODEL)]);
    pre.setReplies([fakeGatewayFinalText("Hi"), fakeGatewayFinalText("Resumed.")]);
    const p1 = await pre.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    rebuildLog(pre.home, p1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "Hi",
          provider_replay: {
            source: { provider: "gateway", model: OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "custom", kind: "openai.compaction", providerOptions: { gateway: { generationId: "gen_only" } } },
              { type: "custom", kind: "openai.compaction", providerOptions: {} },
              { type: "text", offset: 0, length: 2, providerOptions: {} },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    const p2 = await pre.ask(["--resume", p1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    expect(p2.code).toBe(0);
    const pParts = assistantParts(parseBody(pre.gateway.requests[1]!.body));
    expect(pParts.filter((p) => p.type === "custom")).toEqual([]);
    expect(pParts).toEqual([{ type: "text", text: "Hi" }]);
    for (const part of pParts) {
      expect(Object.prototype.hasOwnProperty.call(part, "providerOptions"), JSON.stringify(part)).toBe(false);
    }
    pre.close();

    // 3. Pre-fix saved log with trailing [text, custom(gateway-only)] keeps text and drops custom.
    const trailing = await createHarness([toolModel(OPENAI_MODEL)]);
    trailing.setReplies([fakeGatewayFinalText("Keep."), fakeGatewayFinalText("Resumed.")]);
    const t1 = await trailing.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    rebuildLog(trailing.home, t1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "Keep.",
          provider_replay: {
            source: { provider: "gateway", model: OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "text", offset: 0, length: 5 },
              { type: "custom", kind: "openai.compaction", providerOptions: { gateway: { generationId: "gen_trailing" } } },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    const t2 = await trailing.ask(["--resume", t1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    expect(t2.code).toBe(0);
    const tReq = parseBody(trailing.gateway.requests[1]!.body);
    expect(assistantParts(tReq)).toEqual([{ type: "text", text: "Keep." }]);
    trailing.close();

    // 4. Pre-fix saved log with [custom(gateway-only)]-only and text: "" exits 0 with no custom part and no empty content: [].
    const onlyCustom = await createHarness([toolModel(OPENAI_MODEL)]);
    onlyCustom.setReplies([fakeGatewayFinalText("Seed."), fakeGatewayFinalText("Resumed.")]);
    const o1 = await onlyCustom.ask(["Turn 1"], { FX_MODEL: OPENAI_MODEL });
    rebuildLog(onlyCustom.home, o1.json.session_id, (line) => {
      if (line.kind !== "item" || line.type !== "assistant") return line;
      return {
        ...line,
        data: {
          text: "",
          provider_replay: {
            source: { provider: "gateway", model: OPENAI_MODEL },
            parts_json: JSON.stringify([
              { type: "custom", kind: "openai.compaction", providerOptions: { gateway: { generationId: "gen_sole" } } },
            ]),
          },
          standalone_response: false,
        },
      };
    });
    const o2 = await onlyCustom.ask(["--resume", o1.json.session_id, "Turn 2"], { FX_MODEL: OPENAI_MODEL });
    expect(o2.code).toBe(0);
    const oReq = parseBody(onlyCustom.gateway.requests[1]!.body);
    expect(assistantParts(oReq).filter((p) => p.type === "custom")).toEqual([]);
    for (const part of assistantParts(oReq)) {
      expect(hasGatewayKey(part.providerOptions), JSON.stringify(part)).toBe(false);
      expectNoEmptyProviderOptions(part);
    }
    for (const msg of assistantMessages(oReq)) {
      if (Array.isArray(msg.content)) {
        expect(msg.content.length, `empty assistant content: ${JSON.stringify(msg)}`).toBeGreaterThan(0);
      } else {
        expect(msg.content.length, `empty assistant content: ${JSON.stringify(msg)}`).toBeGreaterThan(0);
      }
    }
  }, TIMEOUT_MS);

  test("B3: dropping tools from supported_parameters flattens prior tool history even with provider replay", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    writeFileSync(join(h.workspace, "secret_note.txt"), "FLATTEN_SENTINEL\n");
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r1" },
        { type: "reasoning-end", id: "r1", providerMetadata: { openai: { reasoningEncryptedContent: "SIG_B3" } } },
        { type: "tool-call", toolCallId: "c_b3", toolName: "read_file", input: { path: "secret_note.txt" }, providerMetadata: { openai: { itemId: "fc_b3" } } },
        finishEvent("tool-calls"),
      ]),
      fakeGatewayFinalText("Read the note."),
      fakeGatewayFinalText("No tools reply."),
    ]);
    const r1 = await runFx(["ask", "--json", "--yolo", "Read secret_note.txt"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(r1.code, r1.stderr).toBe(0);
    const sid = JSON.parse(r1.stdout).session_id;
    expect(assistantLogLines(h.home, sid)[0]?.data?.provider_replay).not.toBeNull();

    // Same model, now without "tools" in supported_parameters.
    h.setModels([toolModel(OPENAI_MODEL, { tags: [], supported_parameters: ["max_tokens"] })]);
    h.clearCatalogCache();
    const r2 = await runFx(["ask", "--json", "--yolo", "--resume", sid, "Summarize"], {
      cwd: h.workspace,
      env: h.env({ FX_MODEL: OPENAI_MODEL }),
      timeoutMs: 20_000,
    });
    expect(r2.code, r2.stderr).toBe(0);
    expect(h.proxy.tried).toEqual([]);
    expect(h.gateway.requests).toHaveLength(3);
    const req = parseBody(h.gateway.requests[2]!.body);
    expect(req.tools).toEqual([]);
    expect(req.prompt.filter((m) => m.role === "tool")).toEqual([]);
    expect(assistantParts(req).filter((p) => p.type === "tool-call")).toEqual([]);
    const roleText = (role: "assistant" | "user") =>
      req.prompt
        .filter((m) => m.role === role)
        .map((m) => (typeof m.content === "string" ? m.content : m.content.filter((p) => p.type === "text").map((p) => p.text).join("\n")))
        .join("\n");
    expect(roleText("assistant")).toContain("read_file");
    expect(roleText("user")).toContain("FLATTEN_SENTINEL");
  }, TIMEOUT_MS);

  test("outside fuzz (fixed seed 0x7477f00d): fake gateway sends random and split providerMetadata SSE and malformed saved replay without crash, hang, lost text, or secret leak", async () => {
    const FUZZ_SEED = 0x7477f00d;
    const FUZZ_TRIAL_COUNT = 10;
    const FUZZ_MIN_CHUNK_BYTES = 1;
    const FUZZ_MAX_CHUNK_BYTES = 13;
    const FUZZ_PER_CALL_TIMEOUT_MS = 15_000;
    const SECRET_API_KEY = "sk-proj-ReplayFuzzSecret9876543210abcdef";
    const SECRET_BEARER_TOKEN = "replay-fuzz-bearer-123456";
    const SECRET_BEARER = `Bearer ${SECRET_BEARER_TOKEN}`;
    const PLANTED_SECRETS = [SECRET_API_KEY, SECRET_BEARER_TOKEN];
    const UTF8_MULTI = "\u00e9\u4e2d\u{1D11E}";
    const ANSI_ESC = "\x1b[31m";

    const MODELS = [
      "zai/glm-5.3",
      "anthropic/claude-sonnet-4",
      "openai/gpt-5.4",
      "openai/gpt-oss-120b",
      "vercel/fast",
      "router/my-team",
      "vmc/team-a",
    ] as const;
    const catalog = MODELS.map((id) =>
      toolModel(id, id === "openai/gpt-5.4" ? { owned_by: "openai" } : {}),
    );
    const catalogJson = JSON.stringify({ data: catalog });

    const mulberry32 = (seed: number) => {
      let state = seed >>> 0;
      return () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    };
    const rng = mulberry32(FUZZ_SEED);
    const randInt = (min: number, max: number) => min + Math.floor(rng() * (max - min + 1));
    const randBool = (prob = 0.5) => rng() < prob;
    const pick = <T,>(items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;
    const shuffle = <T,>(items: readonly T[]): T[] => {
      const out = [...items];
      for (let i = out.length - 1; i > 0; i -= 1) {
        const j = Math.floor(rng() * (i + 1));
        [out[i], out[j]] = [out[j]!, out[i]!];
      }
      return out;
    };

    const sseBytes = (events: unknown[]): Buffer =>
      Buffer.from(
        `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
        "utf8",
      );

    type RawReply =
      | { kind: "sse"; payload: Buffer; chunked: boolean }
      | { kind: "json"; status: number; reason: string; body: string };

    type CapturedRequest = {
      method: string;
      path: string;
      headers: Record<string, string>;
      body: string;
    };

    const decodeChunked = (buf: Buffer): { body: Buffer; complete: boolean } => {
      const chunks: Buffer[] = [];
      let offset = 0;
      while (true) {
        const lineEnd = buf.indexOf("\r\n", offset);
        if (lineEnd < 0) return { body: Buffer.alloc(0), complete: false };
        const sizeText = buf.subarray(offset, lineEnd).toString("ascii").split(";")[0]!.trim();
        const size = Number.parseInt(sizeText, 16);
        if (!Number.isFinite(size) || size < 0) return { body: Buffer.alloc(0), complete: false };
        offset = lineEnd + 2;
        if (size === 0) {
          if (buf.length < offset + 2) return { body: Buffer.alloc(0), complete: false };
          return { body: Buffer.concat(chunks), complete: true };
        }
        if (buf.length < offset + size + 2) return { body: Buffer.alloc(0), complete: false };
        chunks.push(buf.subarray(offset, offset + size));
        offset += size + 2;
      }
    };

    // Raw TCP HTTP server: zero expect()/throw inside callbacks; all sockets and timers cleaned up in stop().
    const sockets = new Set<Socket>();
    const immediates = new Set<ReturnType<typeof setImmediate>>();
    const timers = new Set<ReturnType<typeof setTimeout>>();
    let activePhase = "";
    const serverErrors: string[] = [];
    const requests: CapturedRequest[] = [];
    const replyQueue: RawReply[] = [];
    let stopped = false;

    const writeFragmented = (socket: Socket, bytes: Buffer) => {
      socket.setNoDelay(true);
      let offset = 0;
      const sendNext = () => {
        if (stopped || socket.destroyed) return;
        if (offset >= bytes.length) {
          socket.end();
          return;
        }
        let step = randInt(FUZZ_MIN_CHUNK_BYTES, FUZZ_MAX_CHUNK_BYTES);
        // Frequently split right before a UTF-8 continuation byte so multi-byte characters cross chunk boundaries.
        const limit = Math.min(bytes.length, offset + step);
        for (let i = offset + 1; i < limit; i += 1) {
          const b = bytes[i]!;
          if (b >= 0x80 && b <= 0xbf && randBool(0.6)) {
            step = i - offset;
            break;
          }
        }
        const slice = bytes.subarray(offset, Math.min(bytes.length, offset + step));
        offset += slice.length;
        try {
          socket.write(slice);
        } catch {
          socket.destroy();
          return;
        }
        if (offset >= bytes.length) {
          socket.end();
          return;
        }
        if (randBool(0.05)) {
          const timer = setTimeout(() => {
            timers.delete(timer);
            sendNext();
          }, 1);
          timers.add(timer);
        } else {
          const imm = setImmediate(() => {
            immediates.delete(imm);
            sendNext();
          });
          immediates.add(imm);
        }
      };
      sendNext();
    };

    const encodeChunkedBody = (payload: Buffer): Buffer => {
      const parts: Buffer[] = [];
      let offset = 0;
      while (offset < payload.length) {
        const size = randInt(FUZZ_MIN_CHUNK_BYTES, FUZZ_MAX_CHUNK_BYTES);
        const slice = payload.subarray(offset, Math.min(payload.length, offset + size));
        offset += slice.length;
        parts.push(Buffer.from(`${slice.length.toString(16)}\r\n`, "ascii"), slice, Buffer.from("\r\n", "ascii"));
      }
      parts.push(Buffer.from("0\r\n\r\n", "ascii"));
      return Buffer.concat(parts);
    };

    const dispatchRequest = (socket: Socket, req: CapturedRequest) => {
      if (stopped || socket.destroyed) return;
      const sendJson = (status: number, reason: string, body: string) => {
        const buf = Buffer.from(body, "utf8");
        socket.end(
          `HTTP/1.1 ${status} ${reason}\r\nContent-Type: application/json\r\nContent-Length: ${buf.length}\r\nConnection: close\r\n\r\n${body}`,
        );
      };
      if (req.method === "GET" && req.path === "/coding-agent/v1/models") {
        sendJson(200, "OK", catalogJson);
        return;
      }
      if (req.method === "GET" && req.path === "/coding-agent/v1/credits") {
        sendJson(200, "OK", JSON.stringify({ balance: "5.00", token_pass: null }));
        return;
      }
      if (req.method === "POST" && req.body.includes(TITLE_GENERATION_MARKER)) {
        const body = sseBytes([
          { type: "text-delta", id: "title_1", delta: "Fuzz" },
          finishEvent("stop"),
        ]);
        socket.end(
          Buffer.concat([
            Buffer.from(
              `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${body.length}\r\nConnection: close\r\n\r\n`,
              "ascii",
            ),
            body,
          ]),
        );
        return;
      }
      if (req.method !== "POST") {
        sendJson(404, "Not Found", JSON.stringify({ error: "not found" }));
        return;
      }
      requests.push(req);
      const reply = replyQueue.shift();
      if (!reply) {
        serverErrors.push(`unexpected POST ${req.path} #${requests.length} phase=${activePhase} model=${req.headers["ai-language-model-id"] ?? ""}`);
        sendJson(400, "Bad Request", JSON.stringify({ error: { message: "unexpected request" } }));
        return;
      }
      if (reply.kind === "json") {
        sendJson(reply.status, reply.reason, reply.body);
        return;
      }
      if (reply.chunked) {
        const head = Buffer.from(
          "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n",
          "ascii",
        );
        writeFragmented(socket, Buffer.concat([head, encodeChunkedBody(reply.payload)]));
      } else {
        const head = Buffer.from(
          `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${reply.payload.length}\r\nConnection: close\r\n\r\n`,
          "ascii",
        );
        writeFragmented(socket, Buffer.concat([head, reply.payload]));
      }
    };

    const server = createServer((socket) => {
      if (stopped) {
        socket.destroy();
        return;
      }
      sockets.add(socket);
      socket.once("close", () => sockets.delete(socket));
      socket.on("error", () => {});
      let buf = Buffer.alloc(0);
      let handled = false;
      let sentContinue = false;
      socket.on("data", (chunk) => {
        if (stopped || handled) return;
        try {
          buf = buf.length === 0 ? chunk : Buffer.concat([buf, chunk]);
          const headEnd = buf.indexOf("\r\n\r\n");
          if (headEnd < 0) return;
          const rawHead = buf.subarray(0, headEnd).toString("latin1");
          const lines = rawHead.split("\r\n");
          const [method = "", rawPath = ""] = (lines[0] ?? "").split(" ");
          const path = rawPath.split("?")[0] ?? "";
          const headers: Record<string, string> = {};
          for (const line of lines.slice(1)) {
            const colon = line.indexOf(":");
            if (colon < 0) continue;
            headers[line.slice(0, colon).trim().toLowerCase()] = line.slice(colon + 1).trim();
          }
          if (!sentContinue && headers["expect"]?.toLowerCase() === "100-continue") {
            sentContinue = true;
            socket.write("HTTP/1.1 100 Continue\r\n\r\n");
          }
          const rest = buf.subarray(headEnd + 4);
          const te = headers["transfer-encoding"]?.toLowerCase() ?? "";
          let body = "";
          if (te.includes("chunked")) {
            const decoded = decodeChunked(rest);
            if (!decoded.complete) return;
            body = decoded.body.toString("utf8");
          } else {
            const cl = Number.parseInt(headers["content-length"] ?? "0", 10);
            if (!Number.isFinite(cl) || cl < 0) {
              handled = true;
              socket.destroy();
              return;
            }
            if (rest.length < cl) return;
            body = rest.subarray(0, cl).toString("utf8");
          }
          handled = true;
          dispatchRequest(socket, { method, path, headers, body });
        } catch (err) {
          handled = true;
          serverErrors.push(err instanceof Error ? err.message : String(err));
          socket.destroy();
        }
      });
    });

    await new Promise<void>((resolve, reject) => {
      server.once("error", reject);
      server.listen(0, "127.0.0.1", () => resolve());
    });
    const port = (server.address() as AddressInfo).port;
    const baseUrl = `http://127.0.0.1:${port}`;
    const chatUrl = `${baseUrl}/v4/ai/language-model`;
    const proxy = await WatchProxy.start();
    const homes: string[] = [];

    const stop = () => {
      if (stopped) return;
      stopped = true;
      for (const imm of immediates) clearImmediate(imm);
      immediates.clear();
      for (const timer of timers) clearTimeout(timer);
      timers.clear();
      for (const socket of sockets) socket.destroy();
      sockets.clear();
      server.close();
      proxy.stop();
      for (const home of homes) cleanupIsolatedTestHome(home);
    };
    cleanups.push(stop);

    const newHome = () => {
      const home = createIsolatedTestHome();
      homes.push(home);
      const fxHome = join(home, ".fx");
      const workspace = join(home, "workspace");
      mkdirSync(fxHome, { recursive: true, mode: 0o700 });
      mkdirSync(workspace, { recursive: true, mode: 0o700 });
      writeFileSync(join(fxHome, "settings.json"), "{}\n", { mode: 0o600 });
      return { home, fxHome, workspace };
    };

    const makeEnv = (home: string, fxHome: string, extra: Record<string, string | undefined> = {}) => ({
      HOME: home,
      FX_HOME: fxHome,
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_GATEWAY_BASE_URL: baseUrl,
      FX_GATEWAY_CHAT_URL: chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: "http://127.0.0.1:9",
      AI_GATEWAY_API_KEY: "synthetic-gateway-key",
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      HTTP_PROXY: proxy.url,
      HTTPS_PROXY: proxy.url,
      http_proxy: undefined,
      https_proxy: undefined,
      ALL_PROXY: undefined,
      all_proxy: undefined,
      NO_PROXY: undefined,
      no_proxy: undefined,
      ...extra,
    });

    const assertNoCrashOrSecret = (
      label: string,
      res: { code: number | null; signal: NodeJS.Signals | null; timedOut: boolean; stdout: string; stderr: string },
    ) => {
      expect(res.timedOut, `${label}: timed out`).toBe(false);
      expect(res.signal, `${label}: signal ${res.signal}`).toBeNull();
      const combined = `${res.stdout}\n${res.stderr}`;
      expect(combined, `${label}: panic`).not.toMatch(/panic:|reached unreachable|Segmentation fault|Bus error/i);
      for (const secret of PLANTED_SECRETS) {
        expect(combined, `${label}: leaked secret`).not.toContain(secret);
      }
      expect(proxy.tried, `${label}: proxy hit`).toEqual([]);
    };

    const assertNoEmptyNamespaces = (part: PromptPart, label: string) => {
      expectNoEmptyProviderOptions(part);
      if (part.providerOptions && typeof part.providerOptions === "object") {
        for (const [ns, val] of Object.entries(part.providerOptions)) {
          expect(val && typeof val === "object" && !Array.isArray(val), `${label}: ${ns}`).toBe(true);
          expect(Object.keys(val as Record<string, unknown>).length, `${label}: empty ${ns}`).toBeGreaterThan(0);
        }
      }
    };

    const buildNested = (depth: number): Record<string, unknown> => {
      let node: Record<string, unknown> = { leaf: `v${randInt(1, 99)}${ANSI_ESC}${UTF8_MULTI}` };
      for (let d = 0; d < depth; d += 1) node = { n: node };
      return node;
    };

    const isAllowedOpenAi = (model: string) => model === "openai/gpt-5.4";

    const randomTextMetadata = (tag: string): Record<string, unknown> | undefined => {
      const mode = randInt(0, 5);
      if (mode === 0) return {};
      if (mode === 1) return { openai: {} };
      if (mode === 2) {
        return {
          gateway: {
            generationId: `gen_${tag}`,
            routing: { finalProvider: pick(["openai", "azure", "vertex"]), secret: SECRET_API_KEY },
          },
        };
      }
      const meta: Record<string, unknown> = {};
      if (randBool(0.85)) {
        const openai: Record<string, unknown> = {};
        if (randBool(0.85)) openai.itemId = `msg_${tag}_${randInt(1, 999)}`;
        if (randBool(0.85)) openai.phase = pick(["commentary", "final_answer", `custom_${ANSI_ESC}`]);
        if (randBool(0.4)) openai.customKey = `sib_${tag}_${UTF8_MULTI}`;
        if (randBool(0.25)) openai.nested = buildNested(randInt(8, 16));
        meta.openai = openai;
      }
      if (randBool(0.4)) meta.vendor = { tag, arr: [1, true, null, ANSI_ESC], ...(randBool(0.4) ? { deep: buildNested(6) } : {}) };
      if (randBool(0.7)) meta.gateway = { generationId: `gen_${tag}`, routing: { finalProvider: "openai" } };
      return meta;
    };

    const shuffledModels = shuffle(MODELS);
    // Cover all 7 models deterministically across trials while keeping PRNG ordering and payloads.
    const validTrials = new Set([0, 1, 2, 4, 6, 7]);
    const malformedReplayTrials = new Set([3, 5, 8]);
    let modelCursor = 0;
    const nextModel = () => shuffledModels[modelCursor++ % shuffledModels.length]!;

    for (let trial = 0; trial < FUZZ_TRIAL_COUNT; trial += 1) {
      activePhase = `trial-${trial}`;
      const { home, fxHome, workspace } = newHome();
      const sentinel1 = `REPLAY_FUZZ_T1_${trial}`;
      const sentinel2 = `REPLAY_FUZZ_T2_${trial}`;

      if (validTrials.has(trial)) {
        const m1 = nextModel();
        const sameModel = trial === 0 || trial === 1 || trial === 2 || trial === 4 || randBool(0.6);
        const m2 = sameModel ? m1 : pick(MODELS.filter((m) => m !== m1));
        const useToolCall = trial === 1 || trial === 6;
        const routingChoice = randInt(0, 3);
        const finishRouting =
          routingChoice === 0
            ? undefined
            : routingChoice === 1
              ? { finalProvider: "openai", canonicalSlug: "openai/gpt-5.4" }
              : routingChoice === 2
                ? { finalProvider: "azure", canonicalSlug: m1 }
                : { finalProvider: pick(["vertex", 123, `bad${ANSI_ESC}`]), canonicalSlug: `openai/bad${ANSI_ESC}` };
        const mustStripOpenAiText =
          m2 !== m1 ||
          !isAllowedOpenAi(m1) ||
          (finishRouting !== undefined && finishRouting.finalProvider !== "openai");

        const buildEvents = (includeSentinel: boolean): unknown[] => {
          const events: unknown[] = [];
          if (randBool(0.65)) {
            const rid = `r_${trial}_${randInt(1, 99)}`;
            events.push({ type: "reasoning-start", id: rid });
            if (randBool(0.5)) events.push({ type: "reasoning-delta", id: rid, delta: `think ${UTF8_MULTI} ${ANSI_ESC}` });
            const rMeta: Record<string, unknown> = randBool(0.5)
              ? { openai: { reasoningEncryptedContent: `ENC_${trial}`, itemId: `rs_${trial}` }, gateway: { generationId: `gen_r_${trial}` } }
              : { anthropic: { signature: `SIG_${trial}` }, openai: {} };
            events.push({ type: "reasoning-end", id: rid, providerMetadata: rMeta });
          }
          if (randBool(0.6)) {
            // Gateway-only and empty custom parts must be omitted on capture and replay.
            events.push({
              type: "custom",
              kind: "openai.compaction",
              providerMetadata: randBool(0.7)
                ? { gateway: { generationId: `gen_drop_${trial}`, token: SECRET_API_KEY } }
                : {},
            });
          }
          if (randBool(0.55)) {
            events.push({
              type: "custom",
              kind: "openai.compaction",
              providerMetadata: {
                openai: { type: "compaction", itemId: `cmp_${trial}`, encryptedContent: `ENC_CMP_${trial}` },
                gateway: { generationId: `gen_cmp_${trial}` },
              },
            });
          }
          if (includeSentinel) {
            const tid = `t_${trial}_a`;
            events.push({ type: "text-start", id: tid, providerMetadata: randomTextMetadata(`${trial}_s`) });
            events.push({ type: "text-delta", id: tid, delta: `pre ${UTF8_MULTI} ` });
            events.push({ type: "text-delta", id: tid, delta: sentinel1 });
            events.push({ type: "text-end", id: tid, ...(randBool(0.5) ? { providerMetadata: randomTextMetadata(`${trial}_e`) } : {}) });
            if (randBool(0.5)) {
              const tid2 = `t_${trial}_b`;
              events.push(...textItem(tid2, `tail_${UTF8_MULTI}_${trial}`, randomTextMetadata(`${trial}_b`)));
            }
          }
          return events;
        };

        const finishMeta = finishRouting !== undefined ? { gateway: { generationId: `gen_fin_${trial}`, routing: finishRouting } } : { gateway: { generationId: `gen_fin_${trial}` } };
        if (useToolCall) {
          writeFileSync(join(workspace, "fuzz.txt"), `FILE_${trial}_${UTF8_MULTI}\n`);
          const step1 = [
            ...textItem(`tc_pre_${trial}`, `reading ${UTF8_MULTI}`, randomTextMetadata(`${trial}_tc`)),
            {
              type: "tool-call",
              toolCallId: `call_${trial}`,
              toolName: "read_file",
              input: { path: "fuzz.txt" },
              providerMetadata: { openai: { itemId: `fc_${trial}` }, gateway: { generationId: `gen_fc_${trial}` } },
            },
            finishEvent("tool-calls", finishMeta),
          ];
          const step2 = [...buildEvents(true), finishEvent("stop", finishMeta)];
          replyQueue.push(
            { kind: "sse", payload: sseBytes(step1), chunked: randBool(0.5) },
            { kind: "sse", payload: sseBytes(step2), chunked: randBool(0.5) },
          );
        } else {
          replyQueue.push({
            kind: "sse",
            payload: sseBytes([...buildEvents(true), finishEvent("stop", finishMeta)]),
            chunked: randBool(0.5),
          });
        }
        replyQueue.push({
          kind: "sse",
          payload: sseBytes([...textItem(`t2_${trial}`, `${sentinel2} ${UTF8_MULTI}`), finishEvent("stop")]),
          chunked: randBool(0.5),
        });

        const reqBefore = requests.length;
        const r1 = await runFx(["ask", "--json", "--yolo", `Prompt 1 trial ${trial}`], {
          cwd: workspace,
          env: makeEnv(home, fxHome, { FX_MODEL: m1 }),
          timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
        });
        assertNoCrashOrSecret(`trial ${trial} t1 (${m1})`, r1);
        expect({ code: r1.code, stderr: r1.stderr, stdout: r1.stdout }, `trial ${trial} t1`).toMatchObject({ code: 0 });
        const j1 = JSON.parse(r1.stdout);
        expect(j1.output, `trial ${trial} t1 sentinel`).toContain(sentinel1);

        const sid = j1.session_id as string;
        for (const line of assistantLogLines(home, sid)) {
          const pj = line.data?.provider_replay?.parts_json;
          if (typeof pj === "string") {
            expect(pj, `trial ${trial} saved secret`).not.toContain(SECRET_API_KEY);
            const savedParts = JSON.parse(pj) as PromptPart[];
            for (const part of savedParts) {
              expect(hasGatewayKey(part.providerOptions), `trial ${trial} saved gateway`).toBe(false);
              assertNoEmptyNamespaces(part, `trial ${trial} saved`);
            }
          }
        }

        const r2 = await runFx(["ask", "--json", "--yolo", "--resume", sid, "--model", m2, `Prompt 2 trial ${trial}`], {
          cwd: workspace,
          env: makeEnv(home, fxHome, { FX_MODEL: m2 }),
          timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
        });
        assertNoCrashOrSecret(`trial ${trial} t2 (${m1} -> ${m2})`, r2);
        expect({ code: r2.code, stderr: r2.stderr, stdout: r2.stdout }, `trial ${trial} t2`).toMatchObject({ code: 0 });
        const j2 = JSON.parse(r2.stdout);
        expect(j2.output, `trial ${trial} t2 sentinel`).toContain(sentinel2);

        const sentReqs = requests.slice(reqBefore);
        expect(sentReqs.length, `trial ${trial} request count`).toBe(useToolCall ? 3 : 2);
        const replayReq = sentReqs.at(-1)!;
        for (const secret of PLANTED_SECRETS) {
          expect(replayReq.body, `trial ${trial} req leaked secret`).not.toContain(secret);
        }
        const parsedReq = parseBody(replayReq.body);
        const allAssistantText = assistantParts(parsedReq)
          .filter((p) => p.type === "text")
          .map((p) => String(p.text ?? ""))
          .join("\n");
        expect(allAssistantText, `trial ${trial} lost t1 text`).toContain(sentinel1);

        for (const msg of parsedReq.prompt) {
          if (msg.role !== "assistant" && msg.role !== "tool") continue;
          const content = Array.isArray(msg.content) ? msg.content : [];
          for (const part of content) {
            expect(hasGatewayKey(part.providerOptions), `trial ${trial} leaked gateway: ${JSON.stringify(part)}`).toBe(false);
            assertNoEmptyNamespaces(part, `trial ${trial} replay`);
            if (part.type === "custom") {
              expect(part.providerOptions, `trial ${trial} empty custom`).toBeDefined();
            }
            if (part.type === "text" && mustStripOpenAiText) {
              expectNoOpenAiTextPhaseOrItemId(part);
            }
          }
        }
        continue;
      }

      if (malformedReplayTrials.has(trial)) {
        const m1 = nextModel();
        replyQueue.push({
          kind: "sse",
          payload: sseBytes([...textItem(`m_${trial}`, `${sentinel1} ${UTF8_MULTI}`), finishEvent("stop")]),
          chunked: randBool(0.5),
        });
        replyQueue.push({
          kind: "sse",
          payload: sseBytes([...textItem(`m2_${trial}`, sentinel2), finishEvent("stop")]),
          chunked: randBool(0.5),
        });
        const r1 = await runFx(["ask", "--json", "--auto", `Seed trial ${trial}`], {
          cwd: workspace,
          env: makeEnv(home, fxHome, { FX_MODEL: m1 }),
          timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
        });
        assertNoCrashOrSecret(`trial ${trial} seed`, r1);
        expect(r1.code, r1.stderr).toBe(0);
        const sid = JSON.parse(r1.stdout).session_id as string;

        const corruptParts =
          trial === 3
            ? `[{"type":"text","offset":0,"length":5,"providerOptions":{"openai":"${SECRET_API_KEY}"`
            : trial === 5
              ? JSON.stringify([
                  {
                    type: "text",
                    offset: 0,
                    length: 999_999,
                    providerOptions: { openai: "not-an-object", gateway: { secret: SECRET_BEARER } },
                  },
                ])
              : JSON.stringify({ not: "an-array", token: SECRET_API_KEY, nested: buildNested(20) });

        rebuildLog(home, sid, (line) => {
          if (line.kind !== "item" || line.type !== "assistant") return line;
          return {
            ...line,
            data: {
              ...line.data,
              provider_replay: {
                source: { provider: "gateway", model: m1 },
                parts_json: corruptParts,
              },
            },
          };
        });

        const reqBefore = requests.length;
        const r2 = await runFx(["ask", "--json", "--auto", "--resume", sid, "--model", m1, `Resume trial ${trial}`], {
          cwd: workspace,
          env: makeEnv(home, fxHome, { FX_MODEL: m1 }),
          timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
        });
        assertNoCrashOrSecret(`trial ${trial} malformed resume`, r2);
        expect(r2.code, `trial ${trial} exit code`).not.toBeNull();
        expect(r2.code!, `trial ${trial} non-signal exit`).toBeLessThan(128);
        if (r2.code === 0) {
          const sent = requests.slice(reqBefore);
          expect(sent.length).toBeGreaterThanOrEqual(1);
          const body = parseBody(sent.at(-1)!.body);
          for (const part of assistantParts(body)) {
            expect(hasGatewayKey(part.providerOptions)).toBe(false);
            assertNoEmptyNamespaces(part, `trial ${trial} fallback`);
          }
          expect(sent.at(-1)!.body).not.toContain(SECRET_API_KEY);
          expect(sent.at(-1)!.body).not.toContain(SECRET_BEARER_TOKEN);
        } else {
          // If fx refused before sending, discard the queued reply for turn 2.
          if (requests.length === reqBefore && replyQueue.length > 0) replyQueue.shift();
        }
        continue;
      }

      // Trial 9: adversarial gateway error responses and malformed SSE providerMetadata with planted secrets.
      const errModel = nextModel();
      const errorReplies: RawReply[] = [
        {
          kind: "json",
          status: 400,
          reason: "Bad Request",
          body: JSON.stringify({
            error: {
              code: "invalid_request",
              message: `rejected ${ANSI_ESC} ${SECRET_API_KEY} auth ${SECRET_BEARER}`,
              metadata: { api_key: SECRET_API_KEY, authorization: SECRET_BEARER },
            },
          }),
        },
        {
          kind: "sse",
          payload: sseBytes([
            {
              type: "error",
              error: {
                code: "invalid_request",
                statusCode: 400,
                message: `stream failed ${SECRET_API_KEY} ${SECRET_BEARER}`,
              },
            },
          ]),
          chunked: true,
        },
        {
          kind: "sse",
          payload: sseBytes([
            {
              type: "text-start",
              id: "bad_meta",
              providerMetadata: { openai: `${SECRET_API_KEY} ${SECRET_BEARER}` },
            },
            { type: "text-delta", id: "bad_meta", delta: "should-fail" },
            { type: "text-end", id: "bad_meta" },
            finishEvent("stop"),
          ]),
          chunked: false,
        },
        {
          kind: "sse",
          payload: Buffer.from(
            `data: {"type":"text-start","id":"deep","providerMetadata":${'{"a":'.repeat(2100)}1${"}".repeat(2101)}\n\ndata: [DONE]\n\n`,
            "utf8",
          ),
          chunked: false,
        },
      ];
      for (let i = 0; i < errorReplies.length; i += 1) {
        activePhase = `trial-${trial}-err-${i}`;
        const eh = newHome();
        const errReqBefore = requests.length;
        replyQueue.length = 0;
        replyQueue.push(errorReplies[i]!);
        const res = await runFx(["ask", "--json", "--auto", `Error probe ${i}`], {
          cwd: eh.workspace,
          env: makeEnv(eh.home, eh.fxHome, { FX_MODEL: errModel }),
          timeoutMs: FUZZ_PER_CALL_TIMEOUT_MS,
        });
        assertNoCrashOrSecret(`trial ${trial} error probe ${i}`, res);
        expect(requests.length - errReqBefore, `trial ${trial} error probe ${i} requests`).toBe(1);
        expect(res.code, `trial ${trial} error probe ${i} non-zero`).not.toBe(0);
        expect(res.code!, `trial ${trial} error probe ${i} non-signal`).toBeLessThan(128);
      }
    }

    expect(serverErrors).toEqual([]);
    expect(proxy.tried).toEqual([]);
  }, TIMEOUT_MS * 2);

  test("writeJsonString parity: 24 fixed-seed randomized gateway request payloads match JSON.stringify", async () => {
    const h = await createHarness([toolModel(OPENAI_MODEL)]);
    const tracePath = join(h.fxHome, "json-string-parity.trace.log");
    const base64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/=";
    const jsonHeavy = 'abc012{}[]:,"\\ \n\r\t\x08\x0c\x01\x1f\x7f';
    const utf8Tokens = [
      "a", "Z", " ", '"', "\\", "\n", "\r", "\t", "\x01", "\x1b", "\x1f",
      "\x7f", "é", "Ω", "界", "🚀", "\u2028", "\u2029",
    ];
    let state = 0x9e3779b9 >>> 0;
    const nextU32 = () => {
      state ^= state << 13;
      state ^= state >>> 17;
      state ^= state << 5;
      return state >>> 0;
    };
    const lengths = [
      0, 1, 15, 16, 17, 31, 32, 33, 63, 64, 65, 127,
      128, 129, 255, 257, 511, 513, 1023, 1025, 2048, 3071, 4096, 4097,
    ];
    const payloads: string[] = lengths.map((len, i) => {
      const mode = i % 3;
      let out = "";
      if (mode === 0) {
        for (let k = 0; k < len; k += 1) {
          if (nextU32() % 97 === 0) {
            out += ['"', "\\", "\n", "\x01", "\x1f"][nextU32() % 5]!;
          } else {
            out += base64[nextU32() % base64.length]!;
          }
        }
      } else if (mode === 1) {
        for (let k = 0; k < len; k += 1) {
          out += jsonHeavy[nextU32() % jsonHeavy.length]!;
        }
      } else {
        while (out.length < len) {
          out += utf8Tokens[nextU32() % utf8Tokens.length]!;
        }
      }
      return out;
    });

    writeFileSync(join(h.workspace, "ping.txt"), "ok\n");
    const replies: Response[] = [];
    for (let i = 0; i < payloads.length; i += 1) {
      replies.push(
        fakeGatewaySse([
          { type: "reasoning-start", id: `r_${i}` },
          { type: "reasoning-delta", id: `r_${i}`, delta: payloads[i]! },
          { type: "reasoning-end", id: `r_${i}`, providerMetadata: { openai: { itemId: `rs_${i}` } } },
          {
            type: "tool-call",
            toolCallId: `call_${i}`,
            toolName: "read_file",
            input: { path: "ping.txt" },
          },
          finishEvent("tool-calls"),
        ]),
      );
    }
    replies.push(fakeGatewayFinalText("DONE"));
    h.setReplies(replies);

    await h.ask(["Run JSON string serialization check."], {
      FX_MODEL: OPENAI_MODEL,
      FX_TRACE_LOG: tracePath,
    });

    const chatBodies = h.gateway.requests
      .map((req) => req.body)
      .filter((raw) => !raw.includes(TITLE_GENERATION_MARKER));
    expect(chatBodies.length, `trace: ${tracePath}`).toBe(payloads.length + 1);

    const finalRaw = chatBodies[chatBodies.length - 1]!;
    const finalParsed = parseBody(finalRaw);
    const reasoningTexts = assistantParts(finalParsed)
      .filter((part) => part.type === "reasoning")
      .map((part) => part.text);
    expect(reasoningTexts.length, `trace: ${tracePath}`).toBe(payloads.length);
    for (let i = 0; i < payloads.length; i += 1) {
      expect(reasoningTexts[i], `payload ${i} parsed mismatch (trace: ${tracePath})`).toBe(payloads[i]!);
      expect(finalRaw.includes(JSON.stringify(payloads[i]!)), `payload ${i} wire encoding mismatch (trace: ${tracePath})`).toBe(true);
    }
  }, TIMEOUT_MS);

  test("gateway replay deduplicates identical vertex thoughtSignature on capture and preserves resumed history", async () => {
    const GOOGLE_MODEL = "google/gemini-2.5-flash";
    const googleCatalog = [toolModel(GOOGLE_MODEL, { owned_by: "google", tags: ["tool-use", "reasoning"] })];

    const h = await createHarness(googleCatalog);
    const trace1 = join(h.home, "trace-capture.log");
    const trace2 = join(h.home, "trace-resume.log");
    writeFileSync(join(h.workspace, "note.txt"), "NOTE_BODY\n");
    h.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r_dup" },
        { type: "reasoning-delta", id: "r_dup", delta: "dup" },
        {
          type: "reasoning-end",
          id: "r_dup",
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_IDENTICAL" },
            vertex: { thoughtSignature: "SIG_IDENTICAL" },
          },
        },
        { type: "reasoning-start", id: "r_sib" },
        {
          type: "reasoning-end",
          id: "r_sib",
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_SIB" },
            vertex: { thoughtSignature: "SIG_SIB", serverToolCallId: "srv_1" },
          },
        },
        { type: "reasoning-start", id: "r_diff" },
        {
          type: "reasoning-end",
          id: "r_diff",
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_A" },
            vertex: { thoughtSignature: "SIG_B" },
          },
        },
        {
          type: "tool-call",
          toolCallId: "call_dup",
          toolName: "read_file",
          input: { path: "note.txt" },
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_IDENTICAL" },
            vertex: { thoughtSignature: "SIG_IDENTICAL" },
          },
        },
        finishEvent("tool-calls"),
      ]),
      fakeGatewayFinalText("CAPTURED_OK"),
      fakeGatewayFinalText("RESUMED_OK"),
    ]);

    const first = await h.ask(["Read note.txt"], { FX_MODEL: GOOGLE_MODEL, FX_TRACE_LOG: trace1 });
    const sid = first.json.session_id as string;
    expect(h.gateway.requests, `trace: ${trace1}`).toHaveLength(2);
    const req2Parts = assistantParts(parseBody(h.gateway.requests[1]!.body));
    const reasoningParts = req2Parts.filter((p) => p.type === "reasoning");
    expect(reasoningParts, `trace: ${trace1}`).toHaveLength(3);
    expect(reasoningParts[0]?.providerOptions, `trace: ${trace1}`).toEqual({
      googleVertex: { thoughtSignature: "SIG_IDENTICAL" },
    });
    expect(Object.prototype.hasOwnProperty.call(reasoningParts[0]!.providerOptions, "vertex")).toBe(false);
    expect(reasoningParts[1]?.providerOptions, `trace: ${trace1}`).toEqual({
      googleVertex: { thoughtSignature: "SIG_SIB" },
      vertex: { serverToolCallId: "srv_1" },
    });
    expect(Object.prototype.hasOwnProperty.call(reasoningParts[1]!.providerOptions.vertex, "thoughtSignature")).toBe(false);
    expect(reasoningParts[2]?.providerOptions, `trace: ${trace1}`).toEqual({
      googleVertex: { thoughtSignature: "SIG_A" },
      vertex: { thoughtSignature: "SIG_B" },
    });
    const callPart = req2Parts.find((p) => p.type === "tool-call" && p.toolCallId === "call_dup");
    expect(callPart?.providerOptions, `trace: ${trace1}`).toEqual({
      googleVertex: { thoughtSignature: "SIG_IDENTICAL" },
    });
    expect(Object.prototype.hasOwnProperty.call(callPart!.providerOptions, "vertex")).toBe(false);

    // Check saved v2 session log for the identical-only session has googleVertex and no vertex.
    const hIdentical = await createHarness(googleCatalog);
    const traceIdentical = join(hIdentical.home, "trace-identical.log");
    writeFileSync(join(hIdentical.workspace, "note.txt"), "NOTE_BODY\n");
    hIdentical.setReplies([
      fakeGatewaySse([
        { type: "reasoning-start", id: "r_only" },
        {
          type: "reasoning-end",
          id: "r_only",
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_DISK_ONLY" },
            vertex: { thoughtSignature: "SIG_DISK_ONLY" },
          },
        },
        {
          type: "tool-call",
          toolCallId: "call_only",
          toolName: "read_file",
          input: { path: "note.txt" },
          providerMetadata: {
            googleVertex: { thoughtSignature: "SIG_DISK_ONLY" },
            vertex: { thoughtSignature: "SIG_DISK_ONLY" },
          },
        },
        finishEvent("tool-calls"),
      ]),
      fakeGatewayFinalText("DISK_OK"),
    ]);
    const identicalRun = await hIdentical.ask(["Read note.txt"], {
      FX_MODEL: GOOGLE_MODEL,
      FX_TRACE_LOG: traceIdentical,
    });
    const identicalSid = identicalRun.json.session_id as string;
    const diskLog = readFileSync(join(sessionDir(hIdentical.home, identicalSid), "log.jsonl"), "utf8");
    const savedPartsJson = assistantLogLines(hIdentical.home, identicalSid)[0]!.data.provider_replay.parts_json as string;
    expect(diskLog, `trace: ${traceIdentical}`).toContain("googleVertex");
    expect(diskLog, `trace: ${traceIdentical}`).not.toContain('"vertex"');
    expect(diskLog, `trace: ${traceIdentical}`).not.toContain('\\"vertex\\"');
    expect(savedPartsJson, `trace: ${traceIdentical}`).toContain('"googleVertex"');
    expect(savedPartsJson, `trace: ${traceIdentical}`).not.toContain('"vertex"');
    const savedParts = JSON.parse(savedPartsJson);
    expect(savedParts[0].providerOptions).toEqual({ googleVertex: { thoughtSignature: "SIG_DISK_ONLY" } });
    expect(savedParts[1].providerOptions).toEqual({ googleVertex: { thoughtSignature: "SIG_DISK_ONLY" } });
    hIdentical.close();

    // Resuming a pre-saved v2 session containing both namespaces sends both verbatim.
    const legacyOpts = {
      googleVertex: { thoughtSignature: "SIG_LEGACY_DUP" },
      vertex: { thoughtSignature: "SIG_LEGACY_DUP" },
    };
    const legacyParts = JSON.stringify([
      { type: "reasoning", text: "legacy", providerOptions: legacyOpts },
      { type: "tool-call", toolCallId: "call_dup", providerOptions: legacyOpts },
    ]);
    let patched = false;
    rebuildLog(h.home, sid, (line) => {
      if (!patched && line.kind === "item" && line.type === "assistant") {
        patched = true;
        return {
          ...line,
          data: {
            ...line.data,
            provider_replay: {
              source: { provider: "gateway", model: GOOGLE_MODEL },
              parts_json: legacyParts,
            },
          },
        };
      }
      return line;
    });
    expect(patched).toBe(true);

    await h.ask(["--resume", sid, "Continue"], { FX_MODEL: GOOGLE_MODEL, FX_TRACE_LOG: trace2 });
    expect(h.gateway.requests, `trace: ${trace2}`).toHaveLength(3);
    const req3Parts = assistantParts(parseBody(h.gateway.requests[2]!.body));
    const resumedReasoning = req3Parts.find((p) => p.type === "reasoning" && p.text === "legacy");
    const resumedCall = req3Parts.find((p) => p.type === "tool-call" && p.toolCallId === "call_dup");
    expect(resumedReasoning?.providerOptions, `trace: ${trace2}`).toEqual(legacyOpts);
    expect(resumedCall?.providerOptions, `trace: ${trace2}`).toEqual(legacyOpts);
    expect(h.proxy.tried).toEqual([]);
  }, TIMEOUT_MS);

  test("gateway replay vertex thoughtSignature fuzz with fixed seed", async () => {
    const GOOGLE_MODEL = "google/gemini-2.5-flash";
    const CASES = [
      "identical",
      "identical_with_sibling",
      "differing",
      "vertex_only",
      "googleVertex_only",
      "cross_event_gv_then_v",
      "cross_event_v_then_gv",
      "non_string_null",
    ] as const;
    type CaseKind = (typeof CASES)[number];

    const mulberry32 = (seed: number) => {
      let state = seed >>> 0;
      return () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    };
    const rng = mulberry32(0x20261234);
    const randBool = () => rng() < 0.5;
    const pick = <T,>(items: readonly T[]): T => items[Math.floor(rng() * items.length)]!;
    const shuffle = <T,>(items: readonly T[]): T[] => {
      const out = [...items];
      for (let i = out.length - 1; i > 0; i -= 1) {
        const j = Math.floor(rng() * (i + 1));
        [out[i], out[j]] = [out[j]!, out[i]!];
      }
      return out;
    };

    const orderedObj = (entries: Array<[string, unknown]>, reverse: boolean): Record<string, unknown> => {
      const out: Record<string, unknown> = {};
      for (const [k, v] of reverse ? [...entries].reverse() : entries) out[k] = v;
      return out;
    };

    const buildCase = (kind: CaseKind, tag: string, revNs: boolean, revVertex: boolean) => {
      const sig = `SIG_${tag}`;
      const sigB = `SIG_${tag}_OTHER`;
      const sib = `srv_${tag}`;
      switch (kind) {
        case "identical":
          return {
            events: [orderedObj([["googleVertex", { thoughtSignature: sig }], ["vertex", { thoughtSignature: sig }]], revNs)],
            expected: { googleVertex: { thoughtSignature: sig } },
          };
        case "identical_with_sibling":
          return {
            events: [
              orderedObj(
                [
                  ["googleVertex", { thoughtSignature: sig }],
                  ["vertex", orderedObj([["thoughtSignature", sig], ["serverToolCallId", sib]], revVertex)],
                ],
                revNs,
              ),
            ],
            expected: { googleVertex: { thoughtSignature: sig }, vertex: { serverToolCallId: sib } },
          };
        case "differing":
          return {
            events: [orderedObj([["googleVertex", { thoughtSignature: sig }], ["vertex", { thoughtSignature: sigB }]], revNs)],
            expected: { googleVertex: { thoughtSignature: sig }, vertex: { thoughtSignature: sigB } },
          };
        case "vertex_only":
          return {
            events: [{ vertex: { thoughtSignature: sig } }],
            expected: { vertex: { thoughtSignature: sig } },
          };
        case "googleVertex_only":
          return {
            events: [{ googleVertex: { thoughtSignature: sig } }],
            expected: { googleVertex: { thoughtSignature: sig } },
          };
        case "cross_event_gv_then_v":
          return {
            events: [{ googleVertex: { thoughtSignature: sig } }, { vertex: { thoughtSignature: sig } }],
            expected: { googleVertex: { thoughtSignature: sig } },
          };
        case "cross_event_v_then_gv":
          return {
            events: [{ vertex: { thoughtSignature: sig } }, { googleVertex: { thoughtSignature: sig } }],
            expected: { googleVertex: { thoughtSignature: sig } },
          };
        case "non_string_null":
          return {
            events: [orderedObj([["googleVertex", { thoughtSignature: null }], ["vertex", { thoughtSignature: null }]], revNs)],
            expected: { googleVertex: { thoughtSignature: null }, vertex: { thoughtSignature: null } },
          };
      }
    };

    const guaranteed = shuffle(CASES);
    const trials = Array.from({ length: 20 }, (_, i) => ({
      index: i,
      reasoning: buildCase(i < guaranteed.length ? guaranteed[i]! : pick(CASES), `r_${i}`, randBool(), randBool()),
      toolCall: buildCase(pick(CASES), `c_${i}`, randBool(), randBool()),
      reasoningOnStart: randBool(),
      toolOnStart: randBool(),
    }));

    const runTrial = async (t: (typeof trials)[number]) => {
      const h = await createHarness([toolModel(GOOGLE_MODEL, { owned_by: "google", tags: ["tool-use", "reasoning"] })]);
      try {
        writeFileSync(join(h.workspace, "note.txt"), `trial-${t.index}\n`);
        const sseEvents: unknown[] = [];
        const rId = `r_${t.index}`;
        const cId = `c_${t.index}`;

        if (t.reasoning.events.length === 2) {
          sseEvents.push({ type: "reasoning-start", id: rId, providerMetadata: t.reasoning.events[0] });
          sseEvents.push({ type: "reasoning-delta", id: rId, delta: "plan" });
          sseEvents.push({ type: "reasoning-end", id: rId, providerMetadata: t.reasoning.events[1] });
        } else if (t.reasoningOnStart) {
          sseEvents.push({ type: "reasoning-start", id: rId, providerMetadata: t.reasoning.events[0] });
          sseEvents.push({ type: "reasoning-delta", id: rId, delta: "plan" });
          sseEvents.push({ type: "reasoning-end", id: rId });
        } else {
          sseEvents.push({ type: "reasoning-start", id: rId });
          sseEvents.push({ type: "reasoning-delta", id: rId, delta: "plan" });
          sseEvents.push({ type: "reasoning-end", id: rId, providerMetadata: t.reasoning.events[0] });
        }

        if (t.toolCall.events.length === 2) {
          sseEvents.push({ type: "tool-input-start", id: cId, toolName: "read_file", providerMetadata: t.toolCall.events[0] });
          sseEvents.push({ type: "tool-input-delta", id: cId, delta: '{"path":"note.txt"}' });
          sseEvents.push({
            type: "tool-call",
            toolCallId: cId,
            toolName: "read_file",
            input: { path: "note.txt" },
            providerMetadata: t.toolCall.events[1],
          });
        } else if (t.toolOnStart) {
          sseEvents.push({ type: "tool-input-start", id: cId, toolName: "read_file", providerMetadata: t.toolCall.events[0] });
          sseEvents.push({ type: "tool-input-delta", id: cId, delta: '{"path":"note.txt"}' });
          sseEvents.push({ type: "tool-call", toolCallId: cId, toolName: "read_file", input: { path: "note.txt" } });
        } else {
          sseEvents.push({
            type: "tool-call",
            toolCallId: cId,
            toolName: "read_file",
            input: { path: "note.txt" },
            providerMetadata: t.toolCall.events[0],
          });
        }
        sseEvents.push(finishEvent("tool-calls"));

        h.setReplies([fakeGatewaySse(sseEvents), fakeGatewayFinalText("OK")]);
        await h.ask(["--no-save", "Read note.txt"], { FX_MODEL: GOOGLE_MODEL });
        expect(h.gateway.requests, `trial ${t.index} requests`).toHaveLength(2);
        const parts = assistantParts(parseBody(h.gateway.requests[1]!.body));
        const rPart = parts.find((p) => p.type === "reasoning");
        const cPart = parts.find((p) => p.type === "tool-call" && p.toolCallId === cId);
        expect(rPart?.providerOptions, `trial ${t.index} reasoning`).toEqual(t.reasoning.expected);
        expect(cPart?.providerOptions, `trial ${t.index} tool-call`).toEqual(t.toolCall.expected);
      } finally {
        h.close();
      }
    };

    for (let i = 0; i < trials.length; i += 4) {
      await Promise.all(trials.slice(i, i + 4).map(runTrial));
    }
  }, TIMEOUT_MS * 2);
});
