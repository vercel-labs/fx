import { mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runTeardownSync } from "../../evals/eval-helpers";
import { endPending, untilStopped } from "./held-replies";

/// `cachedTokens` adds the detail a server that caches prompts reports, as
/// `fixtures/custom-endpoint-captures/chat-text.sse` shows it.
export function completion(model: string, text = "local reply", inputTokens = 12, cachedTokens?: number) {
  const details = cachedTokens === undefined ? {} : { prompt_tokens_details: { cached_tokens: cachedTokens } };
  const chunks = [
    { id: "chat-local", model, choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { id: "chat-local", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    { id: "chat-local", model, choices: [], usage: { prompt_tokens: inputTokens, ...details, completion_tokens: 3, total_tokens: inputTokens + 3 } },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

export function toolCompletion(model: string, name: string, args: unknown, callId = "call-local") {
  const chunks = [
    { id: "chat-tool", model, choices: [{ index: 0, delta: { tool_calls: [{ index: 0, id: callId, type: "function", function: { name, arguments: JSON.stringify(args) } }] }, finish_reason: null }] },
    { id: "chat-tool", model, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
  ];
  return new Response(chunks.map(value => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
}

/// A response whose headers never arrive, for a server that accepts a request
/// and then says nothing. The fixture's `close()` ends it.
export function neverAnswers(): Promise<Response> {
  return new Promise(() => {});
}

/// A streamed reply that sends one empty assistant chunk and then stops
/// sending, without closing.
export function stallsAfterFirstChunk(model: string): Response {
  const first = { id: "chat-stall", model, choices: [{ index: 0, delta: { role: "assistant", content: "" }, finish_reason: null }] };
  const body = new ReadableStream({
    start(controller) {
      controller.enqueue(new TextEncoder().encode(`data: ${JSON.stringify(first)}\n\n`));
    },
  });
  return new Response(body, { headers: { "content-type": "text/event-stream" } });
}

type Reply = Response | Promise<Response>;

/// `routes` answers paths other than `/v1/chat/completions`, such as
/// `/v1/models`; a path with no route answers 500, so a request fx should not
/// make fails loudly.
export function createConfiguredProviderFixture(respond?: (body: any) => Reply, routes: Record<string, (body: any) => Reply> = {}) {
  const home = realpathSync(createIsolatedTestHome());
  let server: ReturnType<typeof Bun.serve> | undefined;
  try {
    const workspace = join(home, "workspace");
    mkdirSync(workspace);
    mkdirSync(join(home, ".fx"), { mode: 0o700 });
    const requests: Array<{ path: string; method: string; authorization: string | null; headers: Record<string, string>; at: number; body: any }> = [];
    // The replies still out; `close()` ends them, so a held reply ends with the server.
    const pending = new Set<() => void>();
    const handle = async (request: Request): Promise<Response> => {
      const path = new URL(request.url).pathname;
      const body = request.method === "POST" ? await request.json() : null;
      requests.push({ path, method: request.method, authorization: request.headers.get("authorization"), headers: Object.fromEntries(request.headers), at: performance.now(), body });
      if (routes[path]) return routes[path](body);
      if (path !== "/v1/chat/completions") return new Response("unexpected endpoint", { status: 500 });
      return respond ? respond(body) : completion((body as any).model);
    };
    const activeServer = Bun.serve({
      hostname: "127.0.0.1", port: 0, idleTimeout: 0,
      fetch: (request) => untilStopped(pending, handle(request), "fixture closed"),
    });
    server = activeServer;
    const settingsPath = join(home, ".fx", "settings.json");
    const settings = {
      provider: "local", auto_upgrade: false, permission_mode: "ask",
      providers: {
        local: { protocol: "openai-chat-completions", base_url: `http://127.0.0.1:${activeServer.port}/v1`, auth: { type: "none" }, model_metadata: { "local-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } } },
        remote: { protocol: "openai-chat-completions", base_url: `http://127.0.0.1:${activeServer.port}/v1`, auth: { type: "bearer", env: "FX_TEST_PROVIDER_TOKEN" }, model_metadata: { "remote-model": { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } } },
      },
      models: { local: "local-model", remote: "remote-model" },
    };
    const save = () => writeFileSync(settingsPath, JSON.stringify(settings), { mode: 0o600 });
    save();
    const env = {
      HOME: home, FX_PROVIDER: undefined, FX_MODEL: undefined, FX_AUTH_MODE: undefined,
      AI_GATEWAY_API_KEY: "unrelated-gateway-token", VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_CHAT_URL: `http://127.0.0.1:${activeServer.port}/unexpected-gateway`,
      FX_GATEWAY_BASE_URL: `http://127.0.0.1:${activeServer.port}/unexpected-gateway`,
      FX_TEST_PROVIDER_TOKEN: "own-provider-token", FX_AUTO_UPGRADE: "0", FX_SOUND: "0", NO_COLOR: "1",
    };
    return {
      home,
      workspace,
      requests,
      env,
      settings,
      settingsPath,
      save,
      // How many replies are still out: held by a test, or not sent yet.
      heldReplyCount() {
        return pending.size;
      },
      close() {
        runTeardownSync([
          ["server.stop", () => activeServer.stop(true)],
          ["end held replies", () => endPending(pending)],
          ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
        ]);
      },
    };
  } catch (err) {
    runTeardownSync(
      [
        ["server.stop", () => server?.stop(true)],
        ["cleanupIsolatedTestHome", () => cleanupIsolatedTestHome(home)],
      ],
      true,
    );
    throw err;
  }
}
