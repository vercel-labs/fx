// The fake outside world, inside the box: the model, and the sign-in service.
// It answers from /box/run/answers.json and writes each thing it sees to
// /box/run/seen, one JSON object on each line.
import { appendFileSync, existsSync, readFileSync, watch, writeFileSync } from "node:fs";

// On a Mac the clock of the box is a file (mac/clock.ts).
const clock = process.env.SIM_CLOCK ? new (await import(process.env.SIM_CLOCK_CODE!)).Clock(process.env.SIM_CLOCK) : { now: Date.now, pause: (seconds: number) => Bun.sleep(seconds * 1000), hold: (seconds: number) => Bun.sleep(seconds * 1000) };

type ToolSpec = { tool: string; input: object; id?: string };
type Answer = { say?: string; tool?: string; input?: object; calls?: ToolSpec[]; providerMetadata?: Record<string, unknown>; seconds?: number; after?: string; gate?: string; chat?: string; status?: number; body?: object; finish?: string; inputTokens?: number; encryptedReasoningBytes?: number };
type ModelSpec = string | { id: string; contextWindow?: number; maxTokens?: number; tags?: string[] };
const { answers, pingSeconds, reviewerQuotes, models: listedModels, recordResults, saveRequests }: { answers: Answer[]; pingSeconds: number; reviewerQuotes?: string; models?: ModelSpec[]; recordResults?: boolean; saveRequests?: boolean } = JSON.parse(readFileSync("/box/run/answers.json", "utf8"));
const usage = { inputTokens: { total: 9000, noCache: 0, cacheRead: 4242, cacheWrite: 0 }, outputTokens: { total: 1 } };
const usageOf = (a?: Answer) => a?.inputTokens === undefined ? usage : { inputTokens: { total: a.inputTokens, noCache: a.inputTokens, cacheRead: 0, cacheWrite: 0 }, outputTokens: { total: 1 } };
const seen = (name: string, data: object = {}) => appendFileSync("/box/run/seen", JSON.stringify({ at: clock.now(), room: "model", name, ...data }) + "\n");
const sse = (...events: object[]) => new Response(events.map((e) => `data: ${JSON.stringify(e)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
const end = (raw: string, a?: Answer) => ({ type: "finish", finishReason: { unified: raw, raw }, usage: usageOf(a) });
const reasoningOf = (a: Answer, id: string) => a.encryptedReasoningBytes ? [{ type: "reasoning-start", id }, { type: "reasoning-end", id, providerMetadata: { openai: { reasoningEncryptedContent: "Q".repeat(a.encryptedReasoningBytes) } } }] : [];
const call = (toolCallId: string, toolName: string, input: object, a?: Answer) => sse(...(a ? reasoningOf(a, `r_${toolCallId}`) : []), { type: "tool-call", toolCallId, toolName, input, ...(a?.providerMetadata ? { providerMetadata: a.providerMetadata } : {}) }, end("tool-calls", a));
const defaultModels = ["anthropic/claude-opus-5.5", "anthropic/claude-sonnet-5.5"].map((id) => ({
  id, type: "language", owned_by: "anthropic", tags: ["explicit-caching", "reasoning", "tool-use", "vision", "file-input"], context_window: 1_000_000, max_tokens: 64_000,
  reasoning_options: [{ type: "effort", values: ["low", "medium", "high"] }],
}));
// A story that lists its own models gets plain ones, so picking one needs no
// effort or speed choice after it.
const models = listedModels
  ? listedModels.map((item) => {
      const m = typeof item === "string" ? { id: item } : item;
      return { id: m.id, type: "language", owned_by: m.id.includes("/") ? m.id.split("/")[0] : "anthropic", tags: m.tags ?? ["tool-use"], context_window: m.contextWindow ?? 1_000_000, max_tokens: m.maxTokens ?? 64_000 };
    })
  : defaultModels;

// The answer limit, and a hash of all the other bytes.
const limitOf = (body: string) => {
  const at = body.lastIndexOf('"maxOutputTokens":');
  if (at < 0) return { limit: 0, rest: Bun.hash(body).toString(16) };
  let to = at + 18;
  while (body.charCodeAt(to) >= 48 && body.charCodeAt(to) <= 57) to += 1;
  return { limit: Number(body.slice(at + 18, to)), rest: Bun.hash(body.slice(0, at) + body.slice(to)).toString(16) };
};
// The headers that must stay the same between a request and its ping.
const headersOf = (h: Headers) => Object.fromEntries(["authorization", "x-session-id", "x-session-affinity", "x-ai-trace-kind", "x-vercel-ai-gateway-team", "ai-language-model-id", "content-type"].map((k) => [k, h.get(k) ?? ""]));
const here = "http://127.0.0.1:8080";
const teams = [{ id: "team_alpha", slug: "alpha-team", name: "Alpha Team" }, { id: "team_beta", slug: "beta-team", name: "Beta Team" }];
const signIn = async (req: Request, path: string) => {
  if (path === "/.well-known/openid-configuration") return Response.json({ issuer: here, device_authorization_endpoint: `${here}/oauth/device`, token_endpoint: `${here}/oauth/token`, revocation_endpoint: `${here}/oauth/revoke` });
  if (path === "/v2/teams") return Response.json({ teams });
  if (path === "/oauth/revoke") { seen("revoke", { token: new URLSearchParams(await req.text()).get("token") }); return Response.json({ revoked: true }); }
  if (path === "/oauth/device") {
    seen("device");
    return Response.json({ device_code: "device-code", user_code: "TEST-CODE", verification_uri: `${here}/verify`, verification_uri_complete: `${here}/verify?code=TEST-CODE`, expires_in: 300, interval: 1 });
  }
  if (path === "/oauth/token") {
    const form = new URLSearchParams(await req.text());
    if (form.get("grant_type") === "urn:ietf:params:oauth:grant-type:device_code") {
      seen("device_token");
      return Response.json({ error: "authorization_pending" }, { status: 400 });
    }
    seen("refresh");
    return Response.json({ error: "invalid_grant", error_description: "The refresh token was rejected." }, { status: 400 });
  }
};
const summarizeResults = (body: string) => {
  const toolResults: { callId: string; toolName: string; outputType: string; value: string }[] = [];
  let imageParts = 0;
  for (const m of JSON.parse(body).prompt ?? []) {
    if (!Array.isArray(m?.content)) continue;
    for (const p of m.content) {
      if (p?.type === "image" || p?.type === "input_image" || (p?.type === "file" && String(p.mediaType ?? "").startsWith("image/"))) imageParts += 1;
      if (m.role !== "tool" || p?.type !== "tool-result") continue;
      const o = p.output, outputType = o && typeof o === "object" && typeof o.type === "string" ? o.type : typeof o;
      const raw = typeof o === "string" ? o : typeof o?.value === "string" ? o.value : JSON.stringify(o?.value ?? o ?? "");
      toolResults.push({ callId: String(p.toolCallId ?? ""), toolName: String(p.toolName ?? ""), outputType, value: raw.slice(0, 512) });
    }
  }
  return { toolResults, imageParts };
};
// The tool-result outputs and user-message texts a request carries, bounded per entry so large chats stay small in `seen`.
const promptPartsOf = (body: string): { toolResults?: string[]; userTexts?: string[] } => {
  if (!body.includes('"tool-result"') && !body.includes('"user"')) return {};
  try {
    const prompt = (JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> }).prompt;
    if (!Array.isArray(prompt)) return {};
    const toolResults: string[] = [];
    const userTexts: string[] = [];
    for (const msg of prompt) {
      if (msg.role === "user" && typeof msg.content === "string") {
        userTexts.push(msg.content.slice(0, 4096));
        continue;
      }
      if (!Array.isArray(msg.content)) continue;
      for (const part of msg.content as Array<Record<string, unknown>>) {
        if (part.type === "tool-result") {
          const text = typeof part.output === "string" ? part.output : JSON.stringify(part.output ?? "");
          toolResults.push(text.slice(0, 4096));
        } else if (msg.role === "user" && part.type === "text" && typeof part.text === "string") {
          userTexts.push(part.text.slice(0, 4096));
        }
      }
    }
    return { ...(toolResults.length ? { toolResults } : {}), ...(userTexts.length ? { userTexts } : {}) };
  } catch { return {}; }
};
const requests: { rest: string; headers: Record<string, string> }[] = [];
let calls = 0;

const waitForGate = (gate: string, signal: AbortSignal): Promise<boolean> => {
  const gatePath = `/box/run/gate-${gate}`;
  if (existsSync(gatePath)) return Promise.resolve(true);
  if (signal.aborted) return Promise.resolve(false);
  return new Promise((resolve, reject) => {
    let settled = false;
    let watcher: ReturnType<typeof watch> | undefined;
    const done = (ok: boolean, err?: unknown) => {
      if (settled) return;
      settled = true;
      signal.removeEventListener("abort", onAbort);
      watcher?.close();
      if (err !== undefined) reject(err);
      else resolve(ok);
    };
    const onAbort = () => done(false);
    try {
      watcher = watch("/box/run", () => {
        if (existsSync(gatePath)) done(true);
      });
    } catch (err) {
      done(false, err);
      return;
    }
    watcher.on("error", (err) => done(false, err));
    signal.addEventListener("abort", onAbort, { once: true });
    if (existsSync(gatePath)) done(true);
    else if (signal.aborted) done(false);
  });
};

Bun.serve({
  port: 8080, hostname: "127.0.0.1", idleTimeout: 0, maxRequestBodySize: 512 << 20,
  async fetch(req) {
    const path = new URL(req.url).pathname;
    const signedIn = await signIn(req, path);
    if (signedIn) return signedIn;
    if (path.endsWith("/models")) return Response.json({ data: models });
    if (path.endsWith("/credits")) return Response.json({ balance: "100.00", total_used: "0.00" });
    if (req.method !== "POST") return new Response("not found", { status: 404 });
    const body = await req.text();
    if (body.includes('"permission_decision"')) { seen("review"); return call("review", "permission_decision", reviewerQuotes ? { decision: "caution", category: "system_harm", evidence: reviewerQuotes } : { decision: "clear" }); }
    if (body.includes("Generate a short title")) return sse(end("stop"));
    const { limit, rest } = limitOf(body), headers = headersOf(req.headers), chat = headers["x-ai-trace-kind"] === "subagent" ? "subagent" : "main";
    if (limit === 1) {
      const of = requests.findLastIndex((r) => r.rest === rest) + 1; // 0 when no request had these bytes
      const lost = of ? Object.keys(headers).filter((k) => headers[k] !== requests[of - 1]!.headers[k]) : [];
      seen("ping", { of, chat, lost: lost.join(" "), team: headers["x-vercel-ai-gateway-team"], bytes: body.length });
      if (pingSeconds) await clock.pause(pingSeconds);
      return sse(end("stop"));
    }
    requests.push({ rest, headers });
    if (saveRequests) writeFileSync(`/box/run/req-${requests.length}.json`, body);
    const at = answers.findIndex((a) => (a.chat ?? "main") === chat);
    const answer: Answer = at < 0 ? { say: "NO MORE ANSWERS" } : answers.splice(at, 1)[0]!;
    const resultData = recordResults ? (body.length < (2 << 20) ? summarizeResults(body) : {}) : promptPartsOf(body);
    seen("request", {
      n: requests.length, chat, team: headers["x-vercel-ai-gateway-team"], limit, bytes: body.length, model: headers["ai-language-model-id"],
      compacted: body.includes("<compacted_conversation>"),
      summary: body.includes("You write compaction notes") || body.includes("Write the compaction notes"),
      opaque: body.includes("reasoningEncryptedContent"),
      ...resultData,
    });
    if (answer.after) while (!existsSync(answer.after)) await Bun.sleep(20);
    if (answer.gate && !(await waitForGate(answer.gate, req.signal))) return new Response(null, { status: 499 });
    if (answer.seconds) await clock.hold(answer.seconds);
    if (answer.status) {
      seen("refused", { status: answer.status, chat });
      return Response.json(answer.body ?? {}, { status: answer.status, headers: { "content-type": "application/json" } });
    }
    if (answer.finish === "content_filter") return sse({ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } });
    if (answer.finish === "stop") return sse(end("stop"));
    if (answer.calls) return sse(...answer.calls.map((c) => ({ type: "tool-call", toolCallId: c.id ?? `call_${++calls}`, toolName: c.tool, input: c.input })), end("tool-calls"));
    return answer.tool
      ? call(`call_${++calls}`, answer.tool, answer.input!, answer)
      : sse(...reasoningOf(answer, `r_${requests.length}`), { type: "text-delta", id: "a", delta: answer.say }, end("stop", answer));
  },
});
seen("ready");
