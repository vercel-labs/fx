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

export function startControlServer(
  proxy: ChaosProxy,
  opts: {
    port?: number;
    onSleepFx?: (durationMs: number) => Promise<void>;
  } = {},
): ControlServer {
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: opts.port ?? 0,
    async fetch(req) {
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
        let body: { profile?: string; onExisting?: HandoffAction };
        try {
          body = (await req.json()) as { profile?: string; onExisting?: HandoffAction };
        } catch {
          return Response.json({ error: "invalid JSON body" }, { status: 400 });
        }
        if (!body.profile) {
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
        let body: { how?: "rst" | "fin" } = {};
        try {
          body = (await req.json()) as { how?: "rst" | "fin" };
        } catch {}
        const count = proxy.dropAll(body.how ?? "rst");
        return Response.json({ ok: true, dropped: count, how: body.how ?? "rst" });
      }
      if (req.method === "POST" && url.pathname === "/blackhole") {
        let body: { durationMs?: number } = {};
        try {
          body = (await req.json()) as { durationMs?: number };
        } catch {}
        const count = proxy.blackholeAll(body.durationMs ?? 0);
        return Response.json({ ok: true, blackholed: count, durationMs: body.durationMs ?? 0 });
      }
      if (req.method === "POST" && url.pathname === "/sleep-fx") {
        let body: { durationMs?: number } = {};
        try {
          body = (await req.json()) as { durationMs?: number };
        } catch {}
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
  return {
    port: server.port ?? 0,
    url: `http://127.0.0.1:${server.port}`,
    stop: () => server.stop(true),
  };
}
