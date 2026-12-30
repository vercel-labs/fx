// Optional local HTTP control server so humans (in interactive mode) or
// external drivers can switch link profiles and inject faults live via curl.
import type { ChaosProxy } from "./proxy";
import { listProfiles, resolveProfile } from "./profiles";
import type { HandoffAction } from "./types";

export interface ControlServer {
  port: number;
  url: string;
  stop: () => void;
}

async function parseOptionalJsonObject(req: Request): Promise<Record<string, unknown> | null> {
  const raw = await req.text();
  if (raw.trim() === "") return {};
  try {
    const parsed: unknown = JSON.parse(raw);
    if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) return null;
    return parsed as Record<string, unknown>;
  } catch {
    return null;
  }
}

export function startControlServer(
  proxy: ChaosProxy,
  opts: {
    port?: number;
    onSleepFx?: (durationMs: number) => Promise<void>;
  } = {},
): ControlServer {
  let expectedHost = "";
  let expectedOrigin = "";
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: opts.port ?? 0,
    async fetch(req) {
      // Restrict requests to the advertised loopback Host literal and reject
      // cross-origin / null-Origin browser requests while preserving CLI clients
      // (such as curl) that omit Origin and Fetch Metadata headers.
      if (req.headers.get("host") !== expectedHost) {
        return Response.json({ error: "forbidden host" }, { status: 403 });
      }
      const origin = req.headers.get("origin");
      if (origin !== null && origin !== expectedOrigin) {
        return Response.json({ error: "forbidden origin" }, { status: 403 });
      }
      const secFetchSite = req.headers.get("sec-fetch-site");
      if (secFetchSite !== null && secFetchSite !== "same-origin") {
        return Response.json({ error: "forbidden fetch site" }, { status: 403 });
      }
      if (req.headers.get("sec-fetch-mode") === "no-cors") {
        return Response.json({ error: "forbidden fetch mode" }, { status: 403 });
      }

      const url = new URL(req.url);
      if (req.method === "GET" && url.pathname === "/status") {
        return Response.json({
          profile: proxy.currentProfile.name,
          behavior: proxy.currentProfile.behavior ?? "normal",
          stats: proxy.snapshotStats(),
        });
      }
      if (req.method === "GET" && url.pathname === "/profiles") {
        return Response.json({ profiles: listProfiles() });
      }
      if (req.method === "GET" && url.pathname === "/events") {
        const since = Number(url.searchParams.get("since") ?? "0");
        const events = proxy.events.filter((e) => e.seq > since);
        return Response.json({ events });
      }
      if (req.method === "POST" && url.pathname === "/switch") {
        const parsed = await parseOptionalJsonObject(req);
        if (parsed === null) {
          return Response.json({ error: "invalid JSON body" }, { status: 400 });
        }
        const body = parsed as { profile?: string; onExisting?: HandoffAction };
        if (typeof body.profile !== "string" || body.profile === "") {
          return Response.json({ error: "missing profile" }, { status: 400 });
        }
        try {
          const next = resolveProfile(body.profile);
          proxy.switchProfile(next, body.onExisting ?? "keep");
          return Response.json({ ok: true, profile: next.name, onExisting: body.onExisting ?? "keep" });
        } catch (err) {
          return Response.json({ error: (err as Error).message }, { status: 400 });
        }
      }
      if (req.method === "POST" && url.pathname === "/drop") {
        const parsed = await parseOptionalJsonObject(req);
        if (parsed === null) {
          return Response.json({ error: "invalid JSON body" }, { status: 400 });
        }
        const body = parsed as { how?: "rst" | "fin" };
        if (body.how !== undefined && body.how !== "rst" && body.how !== "fin") {
          return Response.json({ error: "invalid how (expected rst or fin)" }, { status: 400 });
        }
        const count = proxy.dropAll(body.how ?? "rst");
        return Response.json({ ok: true, dropped: count, how: body.how ?? "rst" });
      }
      if (req.method === "POST" && url.pathname === "/blackhole") {
        const parsed = await parseOptionalJsonObject(req);
        if (parsed === null) {
          return Response.json({ error: "invalid JSON body" }, { status: 400 });
        }
        const body = parsed as { durationMs?: number };
        if (body.durationMs !== undefined && (typeof body.durationMs !== "number" || !Number.isFinite(body.durationMs))) {
          return Response.json({ error: "invalid durationMs" }, { status: 400 });
        }
        const count = proxy.blackholeAll(body.durationMs ?? 0);
        return Response.json({ ok: true, blackholed: count, durationMs: body.durationMs ?? 0 });
      }
      if (req.method === "POST" && url.pathname === "/sleep-fx") {
        const parsed = await parseOptionalJsonObject(req);
        if (parsed === null) {
          return Response.json({ error: "invalid JSON body" }, { status: 400 });
        }
        const body = parsed as { durationMs?: number };
        if (body.durationMs !== undefined && (typeof body.durationMs !== "number" || !Number.isFinite(body.durationMs))) {
          return Response.json({ error: "invalid durationMs" }, { status: 400 });
        }
        if (!opts.onSleepFx) {
          return Response.json({ error: "sleep-fx not wired for this session" }, { status: 400 });
        }
        const ms = Math.max(100, Math.min(60_000, body.durationMs ?? 3_000));
        await opts.onSleepFx(ms);
        return Response.json({ ok: true, sleptMs: ms });
      }
      return Response.json({ error: "not found" }, { status: 404 });
    },
  });
  expectedHost = `127.0.0.1:${server.port}`;
  expectedOrigin = `http://${expectedHost}`;
  return {
    port: server.port ?? 0,
    url: expectedOrigin,
    stop: () => server.stop(true),
  };
}
