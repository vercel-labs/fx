import { afterEach, describe, expect, test } from "bun:test";
import { copyFileSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, REPO_ROOT, runFx } from "../evals/eval-helpers";
import { completion, createConfiguredProviderFixture, toolCompletion } from "./fixtures/chat-completions";
import { childWork, logLines, onlySessionId, savedSessionIds, storeRoot } from "./saved-sessions";
import {
  buildChannel,
  fakeGatewayFinalText,
  fakeGatewaySse,
  fakeGatewayToolCall,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const TEXT_MODEL = "zai/glm-5.2-fast";
const VISION_MODEL = "google/gemini-2.5-flash";
const PNG_FIXTURE = join(REPO_ROOT, "tests/e2e/fixtures/placeholder-logo.png");
const VISION_RESULT_JSON = JSON.stringify({
  images: [
    {
      image_id: 1,
      status: "ok",
      summary: "square logo mark",
      visible_text: ["FX LOGO"],
      details: ["simple geometric shape"],
    },
  ],
});

const SINGLE_AGENT_JSON_KEYS = [
  "exit_code",
  "final_output",
  "model",
  "notices",
  "output",
  "resolved_provider",
  "session_id",
  "steps",
  "tool_calls",
  "usage",
];

const SUBAGENT_JSON_KEYS = [...SINGLE_AGENT_JSON_KEYS, "subagents"].sort();

type UsageSpec = {
  input: number;
  output: number;
  cacheRead?: number;
  cacheWrite?: number;
  reasoning?: number;
  generationId?: string;
  cost?: string;
  gatewayCost?: string;
};

type ModelCallLine = {
  kind: string;
  type?: string;
  data?: {
    purpose?: string;
    outcome?: string;
    model?: string;
    provider?: string;
    generation_id?: string | null;
    failure?: string | null;
    failure_detail?: string | null;
    input_tokens?: number | null;
    output_tokens?: number | null;
    cache_read_tokens?: number | null;
    cache_write_tokens?: number | null;
    reasoning_tokens?: number | null;
    gateway_cost?: string | null;
    served_model?: string | null;
  };
};

type SavedUsage = {
  input_tokens?: number | null;
  output_tokens?: number | null;
  cache_read_tokens?: number | null;
  cache_write_tokens?: number | null;
  reasoning_tokens?: number | null;
  providers?: {
    open?: Array<{
      provider: string;
      id: string;
      price: Record<string, { unit?: string; value?: string }>;
    }>;
  };
};

type GatewayRequestRecord = {
  model: string | null;
  tools: string[];
  toolChoice: { type?: string } | undefined;
  body: string;
};

/** A local proxy that refuses every connection and records its request line. */
class WatchProxy {
  readonly tried: string[] = [];
  private readonly server: Server;

  private constructor(server: Server) {
    this.server = server;
  }

  static async start(): Promise<WatchProxy> {
    const proxy = new WatchProxy(createServer());
    proxy.server.on("connection", (socket) => {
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
    await new Promise<void>((resolve) => proxy.server.listen(0, "127.0.0.1", resolve));
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    this.server.close();
  }
}

const cleanups: Array<() => void> = [];
const activeProxies: WatchProxy[] = [];

afterEach(() => {
  const proxies = activeProxies.splice(0);
  for (const fn of cleanups.splice(0).reverse()) fn();
  const leaked = proxies.flatMap((proxy) => proxy.tried);
  expect(leaked).toEqual([]);
});

function genId(n: number): string {
  return `gen_01JC7P5XQ2M8VZ${String(n).padStart(12, "0")}`;
}

function sseWithUsage(events: Array<Record<string, unknown>>, usage: UsageSpec): Response {
  const hasToolCall = events.some((event) => event.type === "tool-call");
  const gatewayMeta: Record<string, unknown> = {};
  if (usage.generationId) gatewayMeta.generationId = usage.generationId;
  if (usage.cost !== undefined) gatewayMeta.cost = usage.cost;
  if (usage.gatewayCost !== undefined) {
    if (usage.cost === undefined) gatewayMeta.cost = usage.gatewayCost;
    gatewayMeta.gatewayCost = usage.gatewayCost;
  }
  return fakeGatewaySse([
    ...events,
    {
      type: "finish",
      finishReason: { unified: hasToolCall ? "tool-calls" : "stop", raw: hasToolCall ? "tool_calls" : "stop" },
      usage: {
        inputTokens: {
          total: usage.input,
          ...(usage.cacheRead !== undefined ? { cacheRead: usage.cacheRead } : {}),
          ...(usage.cacheWrite !== undefined ? { cacheWrite: usage.cacheWrite } : {}),
        },
        outputTokens: {
          total: usage.output,
          ...(usage.reasoning !== undefined ? { reasoning: usage.reasoning } : {}),
        },
      },
      ...(Object.keys(gatewayMeta).length > 0 ? { providerMetadata: { gateway: gatewayMeta } } : {}),
    },
  ]);
}

function proxyEnv(proxy: WatchProxy): Record<string, string | undefined> {
  return {
    HTTP_PROXY: proxy.url,
    HTTPS_PROXY: proxy.url,
    http_proxy: undefined,
    https_proxy: undefined,
    ALL_PROXY: undefined,
    all_proxy: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
  };
}

async function createGatewayFixture(
  settings: Record<string, unknown>,
  handler: (req: GatewayRequestRecord) => Response,
  options: { model?: string; profiles?: Record<string, Record<string, unknown>> } = {},
) {
  const home = realpathSync(createIsolatedTestHome());
  const fxHome = join(home, ".fx");
  const workspace = join(home, "workspace");
  const imagePath = join(workspace, "logo.png");
  const tracePath = join(home, "trace.log");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true });
  copyFileSync(PNG_FIXTURE, imagePath);
  writeFileSync(join(fxHome, "settings.json"), JSON.stringify(settings), { mode: 0o600 });

  for (const [name, profile] of Object.entries(options.profiles ?? {})) {
    const dir = join(fxHome, "agents", name);
    mkdirSync(dir, { recursive: true });
    writeFileSync(join(dir, "profile.json"), JSON.stringify(profile));
  }

  const proxy = await WatchProxy.start();
  activeProxies.push(proxy);
  const requests: GatewayRequestRecord[] = [];
  const gateway: ReturnType<typeof startDynamicFakeGateway> = startDynamicFakeGateway(
    (body) => {
      const parsed = JSON.parse(body) as {
        tools?: Array<{ name: string }>;
        toolChoice?: { type?: string };
      };
      const record: GatewayRequestRecord = {
        model: gateway.requests.at(-1)?.headers.get("ai-language-model-id") ?? null,
        tools: (parsed.tools ?? []).map((tool) => tool.name),
        toolChoice: parsed.toolChoice,
        body,
      };
      requests.push(record);
      return handler(record);
    },
    {
      models: [
        { id: TEXT_MODEL, type: "language", tags: ["tool-use"], context_window: 128_000 },
        { id: VISION_MODEL, type: "language", tags: ["vision", "file-input", "tool-use"], context_window: 128_000 },
      ],
    },
  );

  cleanups.push(() => {
    gateway.stop();
    proxy.stop();
    cleanupIsolatedTestHome(home);
  });

  const envFor = (extra: Record<string, string | undefined> = {}): Record<string, string | undefined> => ({
    HOME: home,
    FX_HOME: fxHome,
    FX_SOUND: "0",
    FX_AUTO_UPGRADE: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/unexpected-gemini`,
    FX_E2E_DISABLE_DOTENV: "1",
    FX_MODEL: options.model ?? TEXT_MODEL,
    AI_GATEWAY_API_KEY: "synthetic-key",
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    ...proxyEnv(proxy),
    ...extra,
  });

  const writeSettings = (next: Record<string, unknown>) => {
    writeFileSync(join(fxHome, "settings.json"), JSON.stringify(next), { mode: 0o600 });
  };

  return { home, fxHome, workspace, imagePath, tracePath, proxy, gateway, requests, envFor, writeSettings };
}

function modelCallItems(home: string, sessionId: string) {
  return (logLines(home, sessionId) as ModelCallLine[])
    .filter((line) => line.kind === "item" && line.type === "model_call")
    .map((line) => line.data ?? {});
}

function latestSavedUsage(home: string, sessionId: string): SavedUsage | undefined {
  return (logLines(home, sessionId) as Array<{ kind: string; key?: string; value?: SavedUsage }>)
    .filter((line) => line.kind === "set" && line.key === "usage")
    .at(-1)?.value;
}

function toolResultPart(body: string, callId: string): { type?: string; value?: unknown } | undefined {
  const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
  const part = (parsed.prompt ?? [])
    .flatMap((msg) => (Array.isArray(msg.content) ? msg.content : []) as Array<Record<string, unknown>>)
    .find((entry) => entry.type === "tool-result" && entry.toolCallId === callId);
  return part?.output as { type?: string; value?: unknown } | undefined;
}

function toolResultText(body: string, callId: string): string {
  const out = toolResultPart(body, callId);
  if (!out) return "";
  return typeof out.value === "string" ? out.value : JSON.stringify(out.value);
}

function expectDeadEndWithheldText(text: string) {
  expect(text).toMatch(/does not accept inline images|cannot see|cannot inspect/i);
  expect(text).toMatch(/no vision fallback|without.*vision|unavailable/i);
  expect(text).not.toMatch(/ask the user to attach.*directly/i);
  expect(text).not.toMatch(/through the vision tool/i);
  expect(text).not.toMatch(/call vision/i);
}

describe("vision fallback logging, usage, deny rules, and subagent parity", () => {
  test("control: --no-save runs vision fallback cleanly without creating a saved session", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) return fakeGatewayFinalText(VISION_RESULT_JSON);
      return ++mainStep === 1
        ? fakeGatewayToolCall("v_nosave", "vision", { image_ids: [1], focus: "describe" })
        : fakeGatewayFinalText("NOSAVE_OK");
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-save", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(JSON.parse(res.stdout).final_output).toBe("NOSAVE_OK");
    expect(f.requests.map((r) => r.model)).toEqual([TEXT_MODEL, VISION_MODEL, TEXT_MODEL]);
    expect(existsSync(storeRoot(f.home)) ? savedSessionIds(f.home) : []).toEqual([]);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("control: fx ask --json usage and subagents[].usage exclude vision fallback tokens with no new keys", async () => {
    let mainStep = 0;
    const single = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        return sseWithUsage([{ type: "text-delta", id: "v", delta: VISION_RESULT_JSON }], {
          input: 500,
          output: 50,
          cacheRead: 11,
          cacheWrite: 12,
          reasoning: 13,
          generationId: genId(2),
        });
      }
      return ++mainStep === 1
        ? sseWithUsage([{ type: "tool-call", toolCallId: "v1", toolName: "vision", input: { image_ids: [1], focus: "desc" } }], {
            input: 100,
            output: 10,
            cacheRead: 3,
            cacheWrite: 2,
            reasoning: 4,
            generationId: genId(1),
          })
        : sseWithUsage([{ type: "text-delta", id: "a", delta: "SINGLE_OK" }], {
            input: 120,
            output: 15,
            cacheRead: 3,
            cacheWrite: 2,
            reasoning: 4,
            generationId: genId(3),
          });
    });

    const singleRes = await runFx(["ask", "--json", "--auto", "--no-color", "--image", single.imagePath, "Describe it."], {
      cwd: single.workspace,
      env: single.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(singleRes.code, singleRes.stderr).toBe(0);
    expect(single.requests.filter((r) => r.model === VISION_MODEL)).toHaveLength(1);
    const singleJson = JSON.parse(singleRes.stdout);
    expect(Object.keys(singleJson).sort()).toEqual(SINGLE_AGENT_JSON_KEYS);
    expect(singleJson.usage).toEqual({
      input_tokens: 220,
      output_tokens: 25,
      cache_read_tokens: 6,
      cache_write_tokens: 4,
    });
    expect(single.proxy.tried).toEqual([]);

    const sub = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        return sseWithUsage([{ type: "text-delta", id: "sv", delta: VISION_RESULT_JSON }], {
          input: 500,
          output: 50,
          cacheRead: 11,
          cacheWrite: 12,
          reasoning: 13,
          generationId: genId(99),
        });
      }
      if (req.body.includes("You are the subagent")) {
        if (req.body.includes('"toolCallId":"cv1"')) {
          return sseWithUsage([{ type: "text-delta", id: "ca", delta: "CHILD_DONE" }], { input: 80, output: 8 });
        }
        return sseWithUsage([{ type: "tool-call", toolCallId: "cv1", toolName: "vision", input: { paths: ["logo.png"], focus: "desc" } }], {
          input: 70,
          output: 7,
        });
      }
      if (req.body.includes("CHILD_DONE")) {
        return sseWithUsage([{ type: "text-delta", id: "pa", delta: "PARENT_DONE" }], { input: 100, output: 10 });
      }
      if (req.body.includes('"toolCallId":"sp1"')) {
        return sseWithUsage([{ type: "text-delta", id: "pw", delta: "PARENT_WAIT" }], { input: 100, output: 10 });
      }
      return sseWithUsage(
        [{ type: "tool-call", toolCallId: "sp1", toolName: "subagent", input: { request: { action: "message", agent: "worker", message: "Inspect logo.png" } } }],
        { input: 100, output: 10 },
      );
    });

    const subRes = await runFx(["ask", "--json", "--auto", "--no-color", "Delegate image check."], {
      cwd: sub.workspace,
      env: sub.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(subRes.code, subRes.stderr).toBe(0);
    expect(sub.requests.filter((r) => r.model === VISION_MODEL)).toHaveLength(1);
    const subJson = JSON.parse(subRes.stdout);
    expect(Object.keys(subJson).sort()).toEqual(SUBAGENT_JSON_KEYS);
    expect(subJson.usage).toEqual({ input_tokens: 300, output_tokens: 30 });
    expect(subJson.subagents).toHaveLength(1);
    expect(subJson.subagents[0].usage).toEqual({ input_tokens: 150, output_tokens: 15 });
    expect(sub.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("control: vision fallback stays enabled by default without a deny rule", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) return fakeGatewayFinalText(VISION_RESULT_JSON);
      return ++mainStep === 1
        ? fakeGatewayToolCall("v_default", "vision", { image_ids: [1], focus: "describe" })
        : fakeGatewayFinalText("DEFAULT_OK");
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(f.requests[0]?.tools).toContain("vision");
    expect(f.requests.filter((r) => r.model === VISION_MODEL)).toHaveLength(1);
    expect(JSON.parse(res.stdout).final_output).toBe("DEFAULT_OK");
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("control: path-scoped permission.vision deny does not globally hide vision", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({ permission: { vision: { "*.png": "deny" } } }, () =>
      ++mainStep === 1
        ? fakeGatewayToolCall("r_glob", "read_file", { path: "logo.png" })
        : fakeGatewayFinalText("GLOB_OK"),
    );

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "Read logo.png."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(f.requests).toHaveLength(2);
    expect(f.requests[0]?.tools).toContain("vision");
    expect(toolResultText(f.requests[1]!.body, "r_glob")).toContain("through the vision tool");
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("control: --yolo ignores permission.vision deny and still runs vision fallback", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({ permission: { vision: "deny" } }, (req) => {
      if (req.model === VISION_MODEL) return fakeGatewayFinalText(VISION_RESULT_JSON);
      return ++mainStep === 1
        ? fakeGatewayToolCall("v_yolo", "vision", { image_ids: [1], focus: "describe" })
        : fakeGatewayFinalText("YOLO_OK");
    });

    const res = await runFx(["ask", "--json", "--yolo", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(f.requests[0]?.tools).toContain("vision");
    expect(f.requests.filter((r) => r.model === VISION_MODEL)).toHaveLength(1);
    expect(JSON.parse(res.stdout).final_output).toBe("YOLO_OK");
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("Gateway vision fallback logs model_call, omits spurious served-model notice, and matches parent trace ids", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        return sseWithUsage([{ type: "text-delta", id: "v", delta: VISION_RESULT_JSON }], {
          input: 500,
          output: 50,
          cacheRead: 11,
          cacheWrite: 12,
          reasoning: 13,
          generationId: genId(12),
          cost: "0.004",
          gatewayCost: "0.005",
        });
      }
      return ++mainStep === 1
        ? sseWithUsage([{ type: "tool-call", toolCallId: "v1", toolName: "vision", input: { image_ids: [1], focus: "desc" } }], {
            input: 100,
            output: 10,
            generationId: genId(11),
          })
        : sseWithUsage([{ type: "text-delta", id: "a", delta: "LOGGED_OK" }], {
            input: 120,
            output: 15,
            generationId: genId(13),
          });
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor({ FX_TRACE_LOG: f.tracePath, FX_TRACE_SCOPES: "gateway,agent,images,stream,tool" }),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(res.stderr).not.toContain("but the server answered with");
    const json = JSON.parse(res.stdout);
    expect(json.served_model).not.toBe(VISION_MODEL);

    const visionCalls = modelCallItems(f.home, json.session_id).filter((call) => call.purpose === "vision");
    expect(visionCalls).toHaveLength(1);
    expect(visionCalls[0]).toMatchObject({
      purpose: "vision",
      model: VISION_MODEL,
      outcome: "completed",
      input_tokens: 500,
      output_tokens: 50,
      cache_read_tokens: 11,
      cache_write_tokens: 12,
      reasoning_tokens: 13,
      gateway_cost: buildChannel === "dev" ? "0.005" : null,
      generation_id: genId(12),
    });

    const traceLines = readFileSync(f.tracePath, "utf8").split("\n");
    const mainAdmitted = traceLines.find(
      (line) =>
        line.includes("event=provider_admitted") &&
        line.includes(`model=${TEXT_MODEL}`) &&
        !line.includes("subagent_id=") &&
        /\bturn_id=[1-9]\d*\b/.test(line) &&
        /\bstep_id=[1-9]\d*\b/.test(line),
    );
    expect(mainAdmitted, "expected parent main-model provider_admitted trace line").toBeDefined();
    const mainTurn = mainAdmitted!.match(/\bturn_id=(\d+)\b/)![1]!;
    const mainStepId = mainAdmitted!.match(/\bstep_id=(\d+)\b/)![1]!;
    const visionAdmitted = traceLines.find(
      (line) => line.includes("event=provider_admitted") && line.includes(`model=${VISION_MODEL}`),
    );
    expect(visionAdmitted, "expected provider_admitted trace line for vision model").toBeDefined();
    expect(visionAdmitted).toContain(`turn_id=${mainTurn}`);
    expect(visionAdmitted).toContain(`step_id=${mainStepId}`);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("custom provider vision_model logs model_call without leaking or clearing served_model", async () => {
    const runCustom = async (visionReplyModel: string, maxSteps?: number) => {
      const proxy = await WatchProxy.start();
      activeProxies.push(proxy);
      let mainTurns = 0;
      const f = createConfiguredProviderFixture((body) => {
        if (body.model === "vision-model") return completion(visionReplyModel, VISION_RESULT_JSON, 321);
        return ++mainTurns === 1
          ? toolCompletion("local-model-actual", "vision", { image_ids: [1], focus: "describe" }, "call-custom-vision")
          : completion("local-model-actual", "CUSTOM_OK", 42);
      });
      cleanups.push(() => {
        proxy.stop();
        f.close();
      });

      const image = join(f.workspace, "logo.png");
      copyFileSync(PNG_FIXTURE, image);
      const local = f.settings.providers.local as Record<string, any>;
      local.vision_model = "vision-model";
      local.model_metadata["local-model"].supports_vision = false;
      f.save();

      const args = [
        "ask",
        "--json",
        "--auto",
        "--no-color",
        ...(maxSteps !== undefined ? ["--config", `max_agent_steps=${maxSteps}`] : []),
        "--image",
        image,
        "Describe it.",
      ];
      const res = await runFx(args, {
        cwd: f.workspace,
        env: {
          ...f.env,
          FX_HOME: join(f.home, ".fx"),
          FX_DISABLE_KEYCHAIN: "1",
          FX_E2E_DISABLE_DOTENV: "1",
          FX_TEST_GATEWAY_CHAT_URL: f.env.FX_GATEWAY_CHAT_URL,
          FX_TEST_GATEWAY_MODELS_URL: `${f.env.FX_GATEWAY_BASE_URL}/models`,
          FX_TEST_GEMINI_BASE_URL: `${f.env.FX_GATEWAY_BASE_URL}/gemini`,
          VERCEL_TOKEN: undefined,
          ...proxyEnv(proxy),
        },
        timeoutMs: TIMEOUT,
      });
      return { f, proxy, res, json: JSON.parse(res.stdout) };
    };

    const mainNotice = 'requested model "local-model", but the server answered with "local-model-actual"';
    const full = await runCustom("vision-model-actual");
    expect(full.res.code, full.res.stderr).toBe(0);
    expect(full.res.stderr.split(mainNotice)).toHaveLength(2);
    expect(full.res.stderr).not.toContain("vision-model-actual");
    expect(full.json.final_output).toBe("CUSTOM_OK");
    expect(full.json.served_model).toBe("local-model-actual");
    expect(full.f.requests.filter((r) => r.body?.model === "vision-model")).toHaveLength(1);

    const visionCalls = modelCallItems(full.f.home, full.json.session_id).filter((call) => call.purpose === "vision");
    expect(visionCalls).toHaveLength(1);
    expect(visionCalls[0]).toMatchObject({
      purpose: "vision",
      model: "vision-model",
      outcome: "completed",
      input_tokens: 321,
      output_tokens: 3,
    });
    expect(full.proxy.tried).toEqual([]);

    // Ending right after the vision call ensures no later main call can restore served_model.
    for (const visionReply of ["vision-model-actual", "vision-model"] as const) {
      const stopped = await runCustom(visionReply, 1);
      expect(stopped.res.code, `${visionReply}: ${stopped.res.stderr}`).toBe(1);
      expect(stopped.f.requests, visionReply).toHaveLength(2);
      expect(stopped.json.served_model, visionReply).toBe("local-model-actual");
      expect(stopped.res.stderr, visionReply).not.toContain("vision-model-actual");
      expect(stopped.proxy.tried, visionReply).toEqual([]);
    }
  }, TIMEOUT * 2);

  test("failed vision fallback call returning HTTP 500 logs a masked failure_detail", async () => {
    const secretSentinel = "vck_E2eVisionSecret123456";
    let visionAttempts = 0;
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        visionAttempts += 1;
        return new Response(`vision backend unavailable Bearer ${secretSentinel}`, { status: 500 });
      }
      if (req.body.includes('"toolCallId":"v_fail"')) return fakeGatewayFinalText("RECOVERED_AFTER_500");
      return fakeGatewayToolCall("v_fail", "vision", { image_ids: [1], focus: "describe" });
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor({ AI_GATEWAY_API_KEY: secretSentinel }),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    expect(visionAttempts).toBeGreaterThanOrEqual(1);
    const sid = onlySessionId(f.home);
    const visionCalls = modelCallItems(f.home, sid).filter((call) => call.purpose === "vision");
    expect(visionCalls.length).toBeGreaterThanOrEqual(1);
    for (const call of visionCalls) {
      expect(call.model).toBe(VISION_MODEL);
      expect(call.outcome).toBe("failed");
      expect(typeof call.failure_detail === "string" && call.failure_detail.length > 0).toBe(true);
      expect(call.failure_detail).not.toContain(secretSentinel);
      expect(call.failure_detail).not.toContain("vck_");
    }
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("subagent vision fallback logs in child session, traces subagent_id, and counts in child saved usage only", async () => {
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        return sseWithUsage([{ type: "text-delta", id: "sv", delta: VISION_RESULT_JSON }], {
          input: 500,
          output: 50,
          cacheRead: 11,
          cacheWrite: 12,
          reasoning: 13,
          generationId: genId(55),
          cost: "0.006",
          gatewayCost: "0.007",
        });
      }
      if (req.body.includes("You are the subagent")) {
        if (req.body.includes('"toolCallId":"cv1"')) {
          return sseWithUsage([{ type: "text-delta", id: "ca", delta: "SUB_DONE" }], { input: 80, output: 8 });
        }
        return sseWithUsage([{ type: "tool-call", toolCallId: "cv1", toolName: "vision", input: { paths: ["logo.png"], focus: "desc" } }], {
          input: 70,
          output: 7,
        });
      }
      if (req.body.includes("SUB_DONE")) {
        return sseWithUsage([{ type: "text-delta", id: "pa", delta: "TOP_DONE" }], { input: 100, output: 10 });
      }
      if (req.body.includes('"toolCallId":"sp1"')) {
        return sseWithUsage([{ type: "text-delta", id: "pw", delta: "TOP_WAIT" }], { input: 100, output: 10 });
      }
      return sseWithUsage(
        [{ type: "tool-call", toolCallId: "sp1", toolName: "subagent", input: { request: { action: "message", agent: "worker", message: "Inspect logo.png" } } }],
        { input: 100, output: 10 },
      );
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "Delegate image check."], {
      cwd: f.workspace,
      env: f.envFor({ FX_TRACE_LOG: f.tracePath, FX_TRACE_SCOPES: "agent,gateway" }),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    const json = JSON.parse(res.stdout);
    const childId = childWork(f.home, json.session_id).child as string;
    expect(childId).toBeTruthy();

    expect(modelCallItems(f.home, json.session_id).filter((call) => call.purpose === "vision")).toHaveLength(0);
    expect(latestSavedUsage(f.home, json.session_id)).toMatchObject({
      input_tokens: 300,
      output_tokens: 30,
      cache_read_tokens: null,
      cache_write_tokens: null,
      reasoning_tokens: null,
    });
    expect(json.usage).toEqual({ input_tokens: 300, output_tokens: 30 });

    const childVisionCalls = modelCallItems(f.home, childId).filter((call) => call.purpose === "vision");
    expect(childVisionCalls).toHaveLength(1);
    expect(childVisionCalls[0]).toMatchObject({
      purpose: "vision",
      model: VISION_MODEL,
      outcome: "completed",
      input_tokens: 500,
      output_tokens: 50,
      cache_read_tokens: 11,
      cache_write_tokens: 12,
      reasoning_tokens: 13,
      gateway_cost: buildChannel === "dev" ? "0.007" : null,
      generation_id: genId(55),
    });

    expect(latestSavedUsage(f.home, childId)).toMatchObject({
      input_tokens: 650,
      output_tokens: 65,
      cache_read_tokens: 11,
      cache_write_tokens: 12,
      reasoning_tokens: 13,
    });
    expect(json.subagents[0].usage).toEqual({ input_tokens: 150, output_tokens: 15 });

    const traceLines = readFileSync(f.tracePath, "utf8").split("\n");
    const childAdmitted = traceLines.find(
      (line) =>
        line.includes("event=provider_admitted") &&
        line.includes(`model=${TEXT_MODEL}`) &&
        /\bsubagent_id=[1-9]\d*\b/.test(line),
    );
    expect(childAdmitted, "expected child provider_admitted trace line with subagent_id").toBeDefined();
    const childTurn = childAdmitted!.match(/\bturn_id=(\d+)\b/)![1]!;
    const childStep = childAdmitted!.match(/\bstep_id=(\d+)\b/)![1]!;
    const childSubagentId = childAdmitted!.match(/\bsubagent_id=(\d+)\b/)![1]!;
    const visionAdmitted = traceLines.find(
      (line) => line.includes("event=provider_admitted") && line.includes(`model=${VISION_MODEL}`),
    );
    expect(visionAdmitted, "expected vision provider_admitted trace line").toBeDefined();
    expect(visionAdmitted).toContain(`turn_id=${childTurn}`);
    expect(visionAdmitted).toContain(`step_id=${childStep}`);
    expect(visionAdmitted).toContain(`subagent_id=${childSubagentId}`);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("saved set usage includes all vision fallback token fields while fx ask --json remains main-only", async () => {
    let mainStep = 0;
    const f = await createGatewayFixture({}, (req) => {
      if (req.model === VISION_MODEL) {
        return sseWithUsage([{ type: "text-delta", id: "v", delta: VISION_RESULT_JSON }], {
          input: 500,
          output: 50,
          cacheRead: 11,
          cacheWrite: 12,
          reasoning: 13,
          generationId: genId(22),
        });
      }
      return ++mainStep === 1
        ? sseWithUsage([{ type: "tool-call", toolCallId: "v1", toolName: "vision", input: { image_ids: [1], focus: "desc" } }], {
            input: 100,
            output: 10,
            cacheRead: 3,
            cacheWrite: 2,
            reasoning: 4,
            generationId: genId(21),
          })
        : sseWithUsage([{ type: "text-delta", id: "a", delta: "USAGE_OK" }], {
            input: 120,
            output: 15,
            cacheRead: 3,
            cacheWrite: 2,
            reasoning: 4,
            generationId: genId(23),
          });
    });

    const res = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Describe it."], {
      cwd: f.workspace,
      env: f.envFor(),
      timeoutMs: TIMEOUT,
    });
    expect(res.code, res.stderr).toBe(0);
    const json = JSON.parse(res.stdout);
    expect(latestSavedUsage(f.home, json.session_id)).toMatchObject({
      input_tokens: 720,
      output_tokens: 75,
      cache_read_tokens: 17,
      cache_write_tokens: 16,
      reasoning_tokens: 21,
    });
    expect(json.usage).toEqual({
      input_tokens: 220,
      output_tokens: 25,
      cache_read_tokens: 6,
      cache_write_tokens: 4,
    });
    expect(Object.keys(json).sort()).toEqual(SINGLE_AGENT_JSON_KEYS);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test.skipIf(buildChannel !== "dev")(
    "[dev-experiment:provider_usage] saved provider usage ledger records vision fallback generation and gateway cost",
    async () => {
      let mainStep = 0;
      const f = await createGatewayFixture({ experimental: { provider_usage: true } }, (req) => {
        if (req.model === VISION_MODEL) {
          return sseWithUsage([{ type: "text-delta", id: "v", delta: VISION_RESULT_JSON }], {
            input: 500,
            output: 50,
            generationId: genId(32),
            cost: "0.004",
            gatewayCost: "0.005",
          });
        }
        return ++mainStep === 1
          ? sseWithUsage([{ type: "tool-call", toolCallId: "v1", toolName: "vision", input: { image_ids: [1], focus: "desc" } }], {
              input: 100,
              output: 10,
              generationId: genId(31),
              gatewayCost: "0.002",
            })
          : sseWithUsage([{ type: "text-delta", id: "a", delta: "LEDGER_OK" }], {
              input: 120,
              output: 15,
              generationId: genId(33),
              gatewayCost: "0.003",
            });
      });

      const res = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Describe it."], {
        cwd: f.workspace,
        env: f.envFor(),
        timeoutMs: TIMEOUT,
      });
      expect(res.code, res.stderr).toBe(0);
      const saved = latestSavedUsage(f.home, JSON.parse(res.stdout).session_id);
      const open = saved?.providers?.open ?? [];
      expect(open).toHaveLength(3);
      const visionEntry = open.find((entry) => entry.id === genId(32));
      expect(visionEntry?.price?.reported?.value).toBe("0.005");
      expect(f.proxy.tried).toEqual([]);
    },
    TIMEOUT,
  );

  test("global permission.vision deny hides vision and sends dead-end message on read_file PNG", async () => {
    for (const rule of ["deny", { "*": "deny" }] as const) {
      for (const mode of ["--auto", "--ask"] as const) {
        let mainStep = 0;
        const f = await createGatewayFixture({ permission: { vision: rule } }, () =>
          ++mainStep === 1
            ? fakeGatewayToolCall("r_deny", "read_file", { path: "logo.png" })
            : fakeGatewayFinalText("READ_DENY_OK"),
        );

        const res = await runFx(["ask", "--json", mode, "--no-color", "Read logo.png."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        const label = `rule=${JSON.stringify(rule)} mode=${mode}`;
        expect(res.code, `${label}: ${res.stderr}`).toBe(0);
        expect(f.requests.filter((r) => r.model === VISION_MODEL), label).toHaveLength(0);
        expect(f.requests, label).toHaveLength(2);
        for (const req of f.requests) {
          expect(req.tools, label).not.toContain("vision");
          expect(req.toolChoice?.type, label).not.toBe("required");
        }
        expectDeadEndWithheldText(toolResultText(f.requests[1]!.body, "r_deny"));
        expect(f.proxy.tried, label).toEqual([]);
      }
    }
  }, TIMEOUT * 2);

  test("global permission.vision deny withholds earlier-turn image on resume with dead-end message", async () => {
    const f = await createGatewayFixture({}, () => fakeGatewayFinalText("TURN_OK"), { model: VISION_MODEL });
    const first = await runFx(["ask", "--json", "--auto", "--no-color", "--image", f.imagePath, "Remember this image."], {
      cwd: f.workspace,
      env: f.envFor({ FX_MODEL: VISION_MODEL }),
      timeoutMs: TIMEOUT,
    });
    expect(first.code, first.stderr).toBe(0);
    const sessionId = JSON.parse(first.stdout).session_id as string;
    const before = f.requests.length;

    f.writeSettings({ permission: { vision: "deny" } });
    const resumed = await runFx(["ask", "--json", "--auto", "--no-color", "--resume", sessionId, "Continue in text."], {
      cwd: f.workspace,
      env: f.envFor({ FX_MODEL: TEXT_MODEL }),
      timeoutMs: TIMEOUT,
    });
    expect(resumed.code, resumed.stderr).toBe(0);
    const after = f.requests.slice(before);
    expect(after).toHaveLength(1);
    expect(after[0]!.model).toBe(TEXT_MODEL);
    expect(after[0]!.tools).not.toContain("vision");
    expect(after[0]!.toolChoice?.type).not.toBe("required");
    expect(after[0]!.body).not.toContain('"type":"file"');
    expectDeadEndWithheldText(after[0]!.body);
    expect(f.proxy.tried).toEqual([]);
  }, TIMEOUT);

  test("global permission.vision deny fails fast on --image with zero HTTP calls", async () => {
    for (const rule of ["deny", { "*": "deny" }] as const) {
      for (const mode of ["--auto", "--ask"] as const) {
        const f = await createGatewayFixture({ permission: { vision: rule } }, () => fakeGatewayFinalText("UNEXPECTED"));
        const label = `rule=${JSON.stringify(rule)} mode=${mode}`;

        const jsonRes = await runFx(["ask", "--json", mode, "--no-color", "--image", f.imagePath, "Describe it."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        expect(jsonRes.code, label).toBe(1);
        expect(f.requests, `${label} json`).toHaveLength(0);
        expect(JSON.parse(jsonRes.stdout.trim()).error, label).toBe("SubscriptionNativeImageUnavailable");

        const textRes = await runFx(["ask", mode, "--no-color", "--image", f.imagePath, "Describe it."], {
          cwd: f.workspace,
          env: f.envFor(),
          timeoutMs: TIMEOUT,
        });
        expect(textRes.code, label).toBe(1);
        expect(f.requests, `${label} text`).toHaveLength(0);
        expect(textRes.stdout, label).toBe("");
        expect(textRes.stderr, label).toMatch(/image/i);
        expect(textRes.stderr, label).toMatch(/model/i);
        expect(textRes.stderr, label).toMatch(/vision|fallback|inline|cannot|can't|unavailable/i);
        expect(textRes.stderr, label).not.toContain("RequiredVisionToolCallMissing");
        expect(textRes.stderr, label).not.toContain("SubscriptionNativeImageUnavailable");
        expect(textRes.stderr, label).not.toMatch(/subscription/i);
        expect(f.proxy.tried, label).toEqual([]);
      }
    }
  }, TIMEOUT * 2);

  test("restricted subagent profile omitting vision hides vision, emits dead-end, and rejects direct call", async () => {
    for (const mode of ["--auto", "--yolo"] as const) {
      const childRequests: GatewayRequestRecord[] = [];
      let childReadBody = "";
      let childVisionPart: { type?: string; value?: unknown } | undefined;
      const f = await createGatewayFixture(
        {},
        (req) => {
          if (req.model === VISION_MODEL) return fakeGatewayFinalText(VISION_RESULT_JSON);
          if (req.body.includes("You are the subagent")) {
            childRequests.push(req);
            if (req.body.includes('"toolCallId":"cv_direct"')) {
              childVisionPart = toolResultPart(req.body, "cv_direct");
              return fakeGatewayFinalText("CHILD_FINISHED");
            }
            if (req.body.includes('"toolCallId":"cr_img"')) {
              childReadBody = toolResultText(req.body, "cr_img");
              return fakeGatewayToolCall("cv_direct", "vision", { paths: ["logo.png"], focus: "desc" });
            }
            return fakeGatewayToolCall("cr_img", "read_file", { path: "logo.png" });
          }
          if (req.body.includes("CHILD_FINISHED")) return fakeGatewayFinalText("PARENT_FINISHED");
          if (req.body.includes('"toolCallId":"sp_restricted"')) return fakeGatewayFinalText("PARENT_WAIT");
          return fakeGatewayToolCall("sp_restricted", "subagent", {
            request: { action: "message", agent: "worker", profile: "reader", message: "Inspect logo.png" },
          });
        },
        { profiles: { reader: { description: "Read only", tools: ["read_file"] } } },
      );

      const res = await runFx(["ask", "--json", mode, "--no-color", "Delegate to reader."], {
        cwd: f.workspace,
        env: f.envFor(),
        timeoutMs: TIMEOUT,
      });
      expect(res.code, `${mode}: ${res.stderr}`).toBe(0);
      expect(f.requests.filter((r) => r.model === VISION_MODEL), mode).toHaveLength(0);
      expect(childRequests.length, mode).toBeGreaterThanOrEqual(2);
      expect(childRequests[0]!.tools, mode).toContain("read_file");
      for (const req of childRequests) {
        expect(req.tools, mode).not.toContain("vision");
        expect(req.toolChoice?.type, mode).not.toBe("required");
      }
      expectDeadEndWithheldText(childReadBody);
      expect(childVisionPart?.type, mode).toBe("error-text");
      expect(f.proxy.tried, mode).toEqual([]);
    }
  }, TIMEOUT * 2);
});
