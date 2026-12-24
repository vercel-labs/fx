// Built-in fake AI Gateway upstream server for offline sandbox runs.
// Speaks raw HTTP/1.1 over plain TCP (`fake-http`) or TLS 1.3 (`fake-tls`) so
// tests can control keep-alive, chunked streaming, delays, mid-stream RST/FIN,
// idle socket poisoning, `x-vercel-id`, `Retry-After`, and tool calls.
import { createServer as createTcpServer, type Server as TcpServer, type Socket } from "node:net";
import { createServer as createTlsServer, type Server as TlsServer, type TLSSocket } from "node:tls";
import type { PrivatePki } from "./tls-ca";
import type { UpstreamResponseSpec, UpstreamSpec } from "./types";

export const DEFAULT_SANDBOX_MODEL = "openai/gpt-5";

export interface UpstreamRequestRecord {
  index: number;
  connId: number;
  atMs: number;
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
}

export interface FakeUpstream {
  port: number;
  tls: boolean;
  requests: UpstreamRequestRecord[];
  chatRequests: UpstreamRequestRecord[];
  modelRequests: UpstreamRequestRecord[];
  distinctChatConnections: () => number;
  stop: () => Promise<void>;
}

function buildSseBody(spec: UpstreamResponseSpec, model: string, defaultText: string): string {
  if (spec.rawBody !== undefined) return spec.rawBody;
  const events: unknown[] = [
    { type: "response-metadata", id: "gen_sandbox", modelId: model, timestamp: new Date().toISOString() },
  ];
  if (spec.toolCall) {
    events.push({
      type: "tool-call",
      toolCallId: spec.toolCall.id,
      toolName: spec.toolCall.name,
      input: JSON.stringify(spec.toolCall.input),
    });
    events.push({
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
      usage: { inputTokens: { total: 10 }, outputTokens: { total: 5 } },
    });
  } else {
    events.push({ type: "text-start", id: "t1" });
    events.push({ type: "text-delta", id: "t1", delta: spec.text ?? defaultText });
    events.push({ type: "text-end", id: "t1" });
    events.push({
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: { inputTokens: { total: 10 }, outputTokens: { total: 5 } },
    });
  }
  return events.map((e) => `data: ${JSON.stringify(e)}\n\n`).join("") + "data: [DONE]\n\n";
}

function reasonPhrase(status: number): string {
  switch (status) {
    case 200:
      return "OK";
    case 400:
      return "Bad Request";
    case 401:
      return "Unauthorized";
    case 403:
      return "Forbidden";
    case 404:
      return "Not Found";
    case 429:
      return "Too Many Requests";
    case 500:
      return "Internal Server Error";
    case 502:
      return "Bad Gateway";
    case 503:
      return "Service Unavailable";
    case 504:
      return "Gateway Timeout";
    default:
      return "Status";
  }
}

function resetSocket(sock: Socket | TLSSocket): void {
  if (sock.destroyed) return;
  try {
    if (typeof (sock as Socket).resetAndDestroy === "function") {
      (sock as Socket).resetAndDestroy();
      return;
    }
  } catch {}
  try {
    sock.destroy();
  } catch {}
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

interface ParsedRequest {
  method: string;
  path: string;
  headers: Record<string, string>;
  body: string;
  consumed: number;
}

function tryParseRequest(buf: Buffer): ParsedRequest | null {
  const sep = buf.indexOf("\r\n\r\n");
  if (sep < 0) return null;
  const head = buf.subarray(0, sep).toString("latin1");
  const lines = head.split("\r\n");
  const [method = "", path = ""] = (lines[0] ?? "").split(" ");
  const headers: Record<string, string> = {};
  for (let i = 1; i < lines.length; i++) {
    const colon = lines[i].indexOf(":");
    if (colon <= 0) continue;
    const k = lines[i].slice(0, colon).trim().toLowerCase();
    const v = lines[i].slice(colon + 1).trim();
    headers[k] = v;
  }
  const bodyStart = sep + 4;
  if (headers["transfer-encoding"]?.toLowerCase().includes("chunked")) {
    let pos = bodyStart;
    const pieces: Buffer[] = [];
    while (true) {
      const crlf = buf.indexOf("\r\n", pos);
      if (crlf < 0) return null;
      const sizeStr = buf.subarray(pos, crlf).toString("ascii").split(";", 1)[0].trim();
      const size = Number.parseInt(sizeStr, 16);
      if (!Number.isFinite(size) || size < 0) return null;
      pos = crlf + 2;
      if (size === 0) {
        if (buf.length < pos + 2) return null;
        return { method, path, headers, body: Buffer.concat(pieces).toString("utf8"), consumed: pos + 2 };
      }
      if (buf.length < pos + size + 2) return null;
      pieces.push(buf.subarray(pos, pos + size));
      pos += size + 2;
    }
  }
  const contentLen = Number.parseInt(headers["content-length"] ?? "0", 10) || 0;
  if (buf.length < bodyStart + contentLen) return null;
  const body = buf.subarray(bodyStart, bodyStart + contentLen).toString("utf8");
  return { method, path, headers, body, consumed: bodyStart + contentLen };
}

export async function startFakeUpstream(
  spec: UpstreamSpec = {},
  opts: {
    pki?: PrivatePki;
    onRequest?: (rec: UpstreamRequestRecord, isModels: boolean) => void;
  } = {},
): Promise<FakeUpstream> {
  const model = spec.model ?? DEFAULT_SANDBOX_MODEL;
  const defaultText = spec.replyText ?? "SANDBOX_OK";
  const responses = spec.responses ?? [];
  const requests: UpstreamRequestRecord[] = [];
  const chatRequests: UpstreamRequestRecord[] = [];
  const modelRequests: UpstreamRequestRecord[] = [];
  const sockets = new Set<Socket | TLSSocket>();
  const timers = new Set<ReturnType<typeof setTimeout>>();
  const startedAt = Date.now();
  let nextConnId = 1;
  let stopped = false;

  const handleSocket = (sock: Socket | TLSSocket) => {
    const connId = nextConnId++;
    sockets.add(sock);
    sock.on("error", () => {});
    sock.on("close", () => sockets.delete(sock));

    let buf = Buffer.alloc(0);
    let processing = false;

    const drain = async () => {
      if (processing || stopped || sock.destroyed) return;
      processing = true;
      try {
        while (!stopped && !sock.destroyed) {
          const parsed = tryParseRequest(buf);
          if (!parsed) break;
          buf = buf.subarray(parsed.consumed);
          const isModels = parsed.path.endsWith("/models") || parsed.method === "GET";
          const rec: UpstreamRequestRecord = {
            index: requests.length,
            connId,
            atMs: Date.now() - startedAt,
            method: parsed.method,
            path: parsed.path,
            headers: parsed.headers,
            body: parsed.body,
          };
          requests.push(rec);
          if (isModels) modelRequests.push(rec);
          else chatRequests.push(rec);
          opts.onRequest?.(rec, isModels);

          if (isModels) {
            if (spec.modelsDelayMs && spec.modelsDelayMs > 0) await sleep(spec.modelsDelayMs);
            if (stopped || sock.destroyed) break;
            const status = spec.modelsStatus ?? 200;
            const payload =
              status === 200
                ? JSON.stringify({ data: [{ id: model, type: "language", tags: ["tool-use"] }] })
                : JSON.stringify({ error: { message: "models unavailable" } });
            const resp =
              `HTTP/1.1 ${status} ${reasonPhrase(status)}\r\n` +
              `Content-Type: application/json\r\n` +
              `Content-Length: ${Buffer.byteLength(payload)}\r\n` +
              `Connection: close\r\n\r\n` +
              payload;
            sock.write(resp);
            sock.end();
            break;
          }

          // Ignore background title/helper calls so response indexing stays predictable.
          const reqModel = parsed.headers["ai-language-model-id"];
          const bodyLower = parsed.body.toLowerCase();
          const isTitle =
            (reqModel !== undefined && reqModel !== model) ||
            parsed.headers["x-ai-trace-kind"] === "title" ||
            (bodyLower.includes("title") && parsed.body.length < 2_500);
          if (isTitle) {
            chatRequests.pop();
            const titleBody = buildSseBody({ text: "Sandbox" }, model, "Sandbox");
            sock.write(
              `HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: ${Buffer.byteLength(titleBody)}\r\nConnection: keep-alive\r\n\r\n${titleBody}`,
            );
            continue;
          }

          const chatIdx = chatRequests.length - 1;
          const rSpec: UpstreamResponseSpec =
            chatIdx < responses.length ? responses[chatIdx] : { status: 200, text: defaultText };

          if (rSpec.delayHeadersMs && rSpec.delayHeadersMs > 0) {
            await sleep(rSpec.delayHeadersMs);
          }
          if (stopped || sock.destroyed) break;

          const status = rSpec.status ?? 200;
          const keepAlive = rSpec.keepAlive !== false && parsed.headers.connection?.toLowerCase() !== "close";
          const isSse = status === 200 && rSpec.rawBody === undefined;
          const bodyStr = isSse
            ? buildSseBody(rSpec, model, defaultText)
            : rSpec.rawBody ?? JSON.stringify({ error: { message: `sandbox status ${status}` } });
          const bodyBuf = Buffer.from(bodyStr, "utf8");

          const hdrs: Record<string, string> = {
            "Content-Type": isSse ? "text/event-stream" : "application/json",
            Connection: keepAlive ? "keep-alive" : "close",
            ...(rSpec.xVercelId ? { "x-vercel-id": rSpec.xVercelId } : {}),
            ...(rSpec.retryAfter !== undefined ? { "Retry-After": rSpec.retryAfter } : {}),
            ...(rSpec.headers ?? {}),
          };

          const useChunked = (rSpec.chunkSize && rSpec.chunkSize > 0) || rSpec.dropAfterBytes !== undefined;
          if (useChunked) {
            hdrs["Transfer-Encoding"] = "chunked";
          } else {
            hdrs["Content-Length"] = String(bodyBuf.length);
          }

          const headStr =
            `HTTP/1.1 ${status} ${reasonPhrase(status)}\r\n` +
            Object.entries(hdrs)
              .map(([k, v]) => `${k}: ${v}`)
              .join("\r\n") +
            "\r\n\r\n";
          sock.write(headStr);

          if (!useChunked) {
            sock.write(bodyBuf);
          } else {
            const step = Math.max(1, rSpec.chunkSize ?? 64);
            let sent = 0;
            let dropped = false;
            while (sent < bodyBuf.length && !stopped && !sock.destroyed) {
              const limit = rSpec.dropAfterBytes !== undefined ? Math.min(rSpec.dropAfterBytes, bodyBuf.length) : bodyBuf.length;
              const end = Math.min(sent + step, limit);
              if (end > sent) {
                const slice = bodyBuf.subarray(sent, end);
                sock.write(`${slice.length.toString(16)}\r\n`);
                sock.write(slice);
                sock.write("\r\n");
                sent = end;
              }
              if (rSpec.dropAfterBytes !== undefined && sent >= rSpec.dropAfterBytes) {
                if (rSpec.dropHow === "fin") sock.end();
                else resetSocket(sock);
                dropped = true;
                break;
              }
              if (rSpec.chunkDelayMs && rSpec.chunkDelayMs > 0) await sleep(rSpec.chunkDelayMs);
            }
            if (!dropped && !stopped && !sock.destroyed) {
              sock.write("0\r\n\r\n");
            }
            if (dropped) break;
          }

          if (rSpec.poisonIdleAfterMs !== undefined && rSpec.poisonPayload !== undefined) {
            const t = setTimeout(() => {
              timers.delete(t);
              if (!stopped && !sock.destroyed && sock.writable) {
                try {
                  sock.write(rSpec.poisonPayload!);
                } catch {}
              }
            }, rSpec.poisonIdleAfterMs);
            timers.add(t);
          }

          if (!keepAlive) {
            sock.end();
            break;
          }
        }
      } catch {
        resetSocket(sock);
      } finally {
        processing = false;
      }
    };

    sock.on("data", (chunk: Buffer) => {
      if (stopped) return;
      buf = Buffer.concat([buf, chunk]);
      void drain();
    });
  };

  let server: TcpServer | TlsServer;
  if (opts.pki) {
    server = createTlsServer(
      { cert: opts.pki.cert, key: opts.pki.key, minVersion: "TLSv1.2" },
      (tlsSock) => handleSocket(tlsSock),
    );
  } else {
    server = createTcpServer((tcpSock) => handleSocket(tcpSock));
  }

  let port = 0;
  await new Promise<void>((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const addr = server.address();
      if (addr && typeof addr === "object") port = addr.port;
      resolve();
    });
  });

  return {
    port,
    tls: Boolean(opts.pki),
    requests,
    chatRequests,
    modelRequests,
    distinctChatConnections: () => new Set(chatRequests.map((r) => r.connId)).size,
    stop: async () => {
      stopped = true;
      for (const t of timers) clearTimeout(t);
      timers.clear();
      for (const s of sockets) resetSocket(s);
      sockets.clear();
      await new Promise<void>((resolve) => server.close(() => resolve()));
    },
  };
}
