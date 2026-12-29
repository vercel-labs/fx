// Shared deterministic outside-fuzz helper for async compaction E2E suites.
// Non-test helper module (not `*.test.ts`), zero sleeps (RULES V6).
import { expect } from "bun:test";
import { existsSync, readFileSync, watch } from "node:fs";
import { createConnection, createServer, type AddressInfo, type Socket } from "node:net";
import { dirname, resolve } from "node:path";
import { crc32c } from "./saved-sessions";

const ENCODER = new TextEncoder();
const BUILD_ZIG_PATH = resolve(import.meta.dir, "../../build.zig");
const RAW_RESET_HEADER = "x-fx-test-raw-reset";
const CRC_MARKER = Buffer.from(',"crc":"');
const HEADER_END = Buffer.from("\r\n\r\n");

// Precomputed 512 KiB SSE payload for `far_too_long` so repeated seeds avoid re-allocating.
const FAR_TOO_LONG_BODY = [
  `data: ${JSON.stringify({ type: "text-start", id: "long_1" })}\n\n`,
  `data: ${JSON.stringify({
    type: "text-delta",
    id: "long_1",
    delta: `Turn 1\nIn between: ${"W".repeat(512 * 1024)}\n`,
  })}\n\n`,
  `data: ${JSON.stringify({ type: "text-end", id: "long_1" })}\n\n`,
  `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\n`,
  "data: [DONE]\n\n",
].join("");

const WRONG_ORDER_BODY = [
  `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop", raw: "stop" } })}\n\n`,
  `data: ${JSON.stringify({ type: "text-end", id: "mismatch_b" })}\n\n`,
  `data: ${JSON.stringify({ type: "text-delta", id: "mismatch_c", delta: "Turn 1\nIn between: out of order" })}\n\n`,
  `data: ${JSON.stringify({ type: "text-start", id: "mismatch_a" })}\n\n`,
  "data: [DONE]\n\n",
].join("");

const CUT_OFF_BODY =
  'data: {"type":"text-start","id":"cut_1"}\n\n' +
  'data: {"type":"text-delta","id":"cut_1","delta":"Turn 1\\nIn between: trunc';

const PARTIAL_RESET_HTTP =
  "HTTP/1.1 200 OK\r\n" +
  "Content-Type: text/event-stream\r\n" +
  "Content-Length: 4096\r\n" +
  "Connection: close\r\n\r\n" +
  'data: {"type":"text-start","id":"rst_1"}\n\n';

/** Reuses the existing GitHub Actions schedule trigger — zero new user env vars. */
export const isNightlyFuzz = process.env.GITHUB_EVENT_NAME === "schedule";

/** Deterministic 32-bit PRNG returning values in [0, 1). */
export function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

export function formatSeed(seed: number): string {
  return `0x${(seed >>> 0).toString(16).padStart(8, "0")}`;
}

const ACP_BASE_SEEDS = [
  0x5eedc0de, 0x1a2b3c4d, 0x2f4e6d8c, 0x3b597795, 0x4c6884a0,
  0x5d7995b1, 0x6e8aa6c2, 0x7f9bb7d3, 0x80acc8e4, 0x91bdd9f5,
  0xa2ceea06, 0xb3dffb17, 0xc4e00c28, 0xd5f11d39, 0xe6022e4a,
  0xf7133f5b, 0x13579bdf, 0x2468ace0, 0x9e3779b9, 0x85ebca6b,
] as const;

const ACP_EXTRA_SEEDS = [
  0x01020304, 0x05060708, 0x090a0b0c, 0x0d0e0f10, 0x11121314,
  0x15161718, 0x191a1b1c, 0x1d1e1f20, 0x21222324, 0x25262728,
  0x292a2b2c, 0x2d2e2f30, 0x31323334, 0x35363738, 0x393a3b3c,
  0x3d3e3f40, 0x41424344, 0x45464748, 0x494a4b4c, 0x4d4e4f50,
  0x51525354, 0x55565758, 0x595a5b5c, 0x5d5e5f60, 0x61626364,
  0x65666768, 0x696a6b6c, 0x6d6e6f70, 0x71727374, 0x75767778,
  0x797a7b7c, 0x7d7e7f80, 0x81828384, 0x85868788, 0x898a8b8c,
  0x8d8e8f90, 0x91929394, 0x95969798, 0x999a9b9c, 0x9d9e9fa0,
] as const;

const KILL9_BASE_SEEDS = [
  0xdead0001, 0xdead0002, 0xdead0003, 0xdead0004, 0xdead0005, 0xdead0006,
  0xbeef1007, 0xbeef1008, 0xbeef1009, 0xbeef100a, 0xbeef100b, 0xbeef100c,
] as const;

const KILL9_EXTRA_SEEDS = [
  0xcafe2001, 0xcafe2002, 0xcafe2003, 0xcafe2004, 0xcafe2005, 0xcafe2006,
  0xcafe2007, 0xcafe2008, 0xcafe2009, 0xcafe200a, 0xcafe200b, 0xcafe200c,
  0xcafe200d, 0xcafe200e, 0xcafe200f, 0xcafe2010, 0xcafe2011, 0xcafe2012,
] as const;

const TUI_BASE_SEEDS = [
  0x71a00001, 0x71a00002, 0x71a00003, 0x71a00004,
  0x71a00005, 0x71a00006, 0x71a00007, 0x71a00008,
] as const;

const TUI_EXTRA_SEEDS = [
  0x71b00001, 0x71b00002, 0x71b00003, 0x71b00004,
  0x71b00005, 0x71b00006, 0x71b00007, 0x71b00008,
  0x71b00009, 0x71b0000a, 0x71b0000b, 0x71b0000c,
  0x71b0000d, 0x71b0000e, 0x71b0000f, 0x71b00010,
] as const;

export const ACP_FUZZ_SEEDS: readonly number[] = isNightlyFuzz
  ? [...ACP_BASE_SEEDS, ...ACP_EXTRA_SEEDS]
  : [...ACP_BASE_SEEDS];

export const KILL9_FUZZ_SEEDS: readonly number[] = isNightlyFuzz
  ? [...KILL9_BASE_SEEDS, ...KILL9_EXTRA_SEEDS]
  : [...KILL9_BASE_SEEDS];

export const TUI_FUZZ_SEEDS: readonly number[] = isNightlyFuzz
  ? [...TUI_BASE_SEEDS, ...TUI_EXTRA_SEEDS]
  : [...TUI_BASE_SEEDS];

export const BROKEN_SUMMARY_KINDS = [
  "empty",
  "cut_off",
  "not_json",
  "far_too_long",
  "wrong_order",
  "401",
  "429",
  "500",
  "connection_closed",
] as const;

export type BrokenSummaryKind = (typeof BROKEN_SUMMARY_KINDS)[number];

/** Picks from unseen broken kinds first (via `next`), then uniformly across all 9. */
export function pickBrokenSummaryKind(
  next: () => number,
  seen: ReadonlySet<BrokenSummaryKind>,
): BrokenSummaryKind {
  const unseen = BROKEN_SUMMARY_KINDS.filter((kind) => !seen.has(kind));
  const pool = unseen.length > 0 ? unseen : BROKEN_SUMMARY_KINDS;
  return pool[Math.floor(next() * pool.length)]!;
}

/**
 * Builds one of the 9 malformed/error summary responses. When `useRawResetProxy`
 * is true (recommended with `startRawResetProxy`), `connection_closed` triggers
 * a real OS-level TCP RST / premature EOF mid-response after partial SSE bytes.
 */
export function buildBrokenSummaryResponse(
  kind: BrokenSummaryKind,
  opts: { useRawResetProxy?: boolean } = {},
): Response {
  switch (kind) {
    case "empty":
      return new Response("", {
        status: 200,
        headers: { "content-type": "text/event-stream" },
      });
    case "cut_off":
      return new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(ENCODER.encode(CUT_OFF_BODY));
            controller.close();
          },
        }),
        { status: 200, headers: { "content-type": "text/event-stream" } },
      );
    case "not_json":
      return new Response("data: {not valid json!!\n\n", {
        status: 200,
        headers: { "content-type": "text/event-stream" },
      });
    case "far_too_long":
      return new Response(FAR_TOO_LONG_BODY, {
        status: 200,
        headers: { "content-type": "text/event-stream" },
      });
    case "wrong_order":
      return new Response(WRONG_ORDER_BODY, {
        status: 200,
        headers: { "content-type": "text/event-stream" },
      });
    case "401":
      return new Response(
        JSON.stringify({ error: { type: "authentication_error", message: "unauthorized" } }),
        { status: 401, headers: { "content-type": "application/json" } },
      );
    case "429":
      return new Response(
        JSON.stringify({ error: { type: "rate_limit_error", message: "rate limited" } }),
        { status: 429, headers: { "content-type": "application/json", "retry-after": "1" } },
      );
    case "500":
      return new Response(
        JSON.stringify({ error: { type: "server_error", message: "internal error" } }),
        { status: 500, headers: { "content-type": "application/json" } },
      );
    case "connection_closed":
      if (opts.useRawResetProxy) {
        return new Response("", {
          status: 200,
          headers: {
            "content-type": "text/event-stream",
            connection: "close",
            [RAW_RESET_HEADER]: "1",
          },
        });
      }
      return new Response(
        new ReadableStream<Uint8Array>({
          start(controller) {
            controller.enqueue(ENCODER.encode('data: {"type":"text-start","id":"rst_1"}\n\n'));
            controller.error(new Error("ECONNRESET"));
          },
        }),
        { status: 200, headers: { "content-type": "text/event-stream", connection: "close" } },
      );
  }
}

export interface RawResetProxy {
  port: number;
  baseUrl: string;
  chatUrl: string;
  stop: () => void;
}

function forceConnectionClose(headBuf: Buffer): Buffer {
  const text = headBuf.toString("latin1");
  if (/^connection:/im.test(text)) {
    return Buffer.from(text.replace(/^connection:[^\r\n]*/im, "Connection: close"), "latin1");
  }
  return Buffer.from(`${text}\r\nConnection: close`, "latin1");
}

function destroyWithReset(socket: Socket): void {
  if (socket.destroyed) return;
  const maybeReset = socket as Socket & { resetAndDestroy?: () => void };
  if (typeof maybeReset.resetAndDestroy === "function") {
    try {
      maybeReset.resetAndDestroy();
      return;
    } catch {
      // Fall through to standard destroy.
    }
  }
  socket.destroy();
}

/**
 * Loopback-only raw TCP proxy that forces single-request HTTP/1.1 connections
 * and destroys the client socket with RST/early EOF mid-response whenever the
 * upstream sends `x-fx-test-raw-reset: 1`.
 */
export async function startRawResetProxy(targetPort: number): Promise<RawResetProxy> {
  const sockets = new Set<Socket>();
  const server = createServer((client) => {
    sockets.add(client);
    client.setNoDelay(true);
    const upstream = createConnection({ host: "127.0.0.1", port: targetPort });
    sockets.add(upstream);
    upstream.setNoDelay(true);

    const dropBoth = () => {
      if (!client.destroyed) client.destroy();
      if (!upstream.destroyed) upstream.destroy();
    };
    client.on("error", dropBoth);
    upstream.on("error", dropBoth);
    client.on("close", () => {
      sockets.delete(client);
      if (!upstream.destroyed) upstream.destroy();
    });
    upstream.on("close", () => {
      sockets.delete(upstream);
      if (!client.destroyed) client.end();
    });

    let reqChunks: Buffer[] = [];
    let reqHeadDone = false;
    client.on("data", (chunk: Buffer) => {
      if (upstream.destroyed) return;
      if (reqHeadDone) {
        upstream.write(chunk);
        return;
      }
      reqChunks.push(chunk);
      const joined = Buffer.concat(reqChunks);
      const endIdx = joined.indexOf(HEADER_END);
      if (endIdx < 0) return;
      reqHeadDone = true;
      reqChunks = [];
      const rewritten = forceConnectionClose(joined.subarray(0, endIdx));
      upstream.write(rewritten);
      upstream.write(joined.subarray(endIdx));
    });
    client.on("end", () => {
      if (!upstream.destroyed) upstream.end();
    });

    let resChunks: Buffer[] = [];
    let resHeadDone = false;
    let resetTriggered = false;
    upstream.on("data", (chunk: Buffer) => {
      if (client.destroyed || resetTriggered) return;
      if (resHeadDone) {
        client.write(chunk);
        return;
      }
      resChunks.push(chunk);
      const joined = Buffer.concat(resChunks);
      const endIdx = joined.indexOf(HEADER_END);
      if (endIdx < 0) return;
      resHeadDone = true;
      resChunks = [];
      const headText = joined.subarray(0, endIdx).toString("latin1");
      if (/^x-fx-test-raw-reset:\s*1\b/im.test(headText)) {
        resetTriggered = true;
        upstream.destroy();
        client.write(PARTIAL_RESET_HTTP, () => destroyWithReset(client));
        return;
      }
      client.write(joined);
    });
    upstream.on("end", () => {
      if (!client.destroyed && !resetTriggered) client.end();
    });
  });

  await new Promise<void>((res, rej) => {
    server.once("error", rej);
    server.listen(0, "127.0.0.1", () => {
      server.off("error", rej);
      res();
    });
  });
  const port = (server.address() as AddressInfo).port;
  const baseUrl = `http://127.0.0.1:${port}`;
  return {
    port,
    baseUrl,
    chatUrl: `${baseUrl}/v4/ai/language-model`,
    stop() {
      for (const s of sockets) s.destroy();
      sockets.clear();
      server.close();
    },
  };
}

/** Ordered step recorder that wraps failures with seed, step history, and repro hint. */
export class FuzzTrace {
  readonly seed: number;
  readonly seedHex: string;
  readonly steps: string[] = [];
  private readonly reproHint: string;

  constructor(seed: number, reproHint: string) {
    this.seed = seed >>> 0;
    this.seedHex = formatSeed(seed);
    this.reproHint = reproHint;
  }

  add(step: string): void {
    this.steps.push(step);
  }

  format(): string {
    return this.steps.map((s, i) => `  [${i}] ${s}`).join("\n");
  }

  wrap(err: unknown, extra?: string): Error {
    const base = err instanceof Error ? err.message : String(err);
    const lines = [
      `[fuzz failure] seed=${this.seedHex} steps=${this.steps.length}`,
      base,
      ...(extra ? [extra] : []),
      "steps:",
      this.format() || "  (none)",
      `repro: ${this.reproHint} (seed=${this.seedHex})`,
    ];
    return new Error(lines.join("\n"), { cause: err });
  }
}

let cachedAsyncFlagInBuildZig: boolean | undefined;

/** Returns true when `bin` should run `[dev-experiment:async-compaction]` tests. */
export function shouldRunAsyncCompaction(bin: string): boolean {
  if (cachedAsyncFlagInBuildZig === undefined) {
    cachedAsyncFlagInBuildZig = readFileSync(BUILD_ZIG_PATH, "utf8").includes("async-compaction");
  }
  return !cachedAsyncFlagInBuildZig || readFileSync(bin).includes("bg_snapshot");
}

/**
 * Validates `log.jsonl` matches `expectWholeLog` in `sessions.test.ts`:
 * trailing newline, valid CRC32C per line, contiguous `seq` starting at 1,
 * and balanced `turn_started` / (`turn_committed` | `turn_interrupted`).
 */
export function assertWholeLog(logPath: string, context = logPath): void {
  expect(existsSync(logPath), `${context}: log.jsonl missing`).toBe(true);
  const bytes = readFileSync(logPath);
  expect(bytes.length, `${context}: log.jsonl empty`).toBeGreaterThan(0);
  expect(bytes.at(-1), `${context}: log.jsonl missing trailing newline`).toBe(0x0a);
  let start = 0;
  let seq = 0;
  let open = false;
  while (start < bytes.length) {
    const end = bytes.indexOf(0x0a, start);
    expect(end, `${context}: unterminated line at byte ${start}`).toBeGreaterThanOrEqual(start);
    const line = bytes.subarray(start, end + 1);
    const at = line.lastIndexOf(CRC_MARKER);
    expect(at, `${context}: line ${seq + 1} missing crc field`).toBeGreaterThan(0);
    const stored = parseInt(line.subarray(at + CRC_MARKER.length, at + CRC_MARKER.length + 8).toString(), 16);
    expect(crc32c(line.subarray(0, at)), `${context}: line ${seq + 1} CRC32C mismatch`).toBe(stored);
    const entry = JSON.parse(line.toString("utf8")) as { seq?: number; kind?: string };
    seq += 1;
    expect(entry.seq, `${context}: line ${seq} seq mismatch`).toBe(seq);
    if (entry.kind === "turn_started") {
      expect(open, `${context}: line ${seq} nested turn_started`).toBe(false);
      open = true;
    } else if (entry.kind === "turn_committed" || entry.kind === "turn_interrupted") {
      expect(open, `${context}: line ${seq} ${entry.kind} without open turn`).toBe(true);
      open = false;
    }
    start = end + 1;
  }
  expect(open, `${context}: unclosed turn_started at EOF`).toBe(false);
}

/** Event-driven file watch helper (zero sleep; `setTimeout` is deadline-only). */
export function waitForFileMatch(
  filePath: string,
  predicate: (text: string) => boolean,
  deadlineMs: number,
): Promise<boolean> {
  const readSafe = () => (existsSync(filePath) ? readFileSync(filePath, "utf8") : "");
  if (predicate(readSafe())) return Promise.resolve(true);
  return new Promise<boolean>((res) => {
    let settled = false;
    let fileWatcher: ReturnType<typeof watch> | undefined;
    const finish = (matched: boolean) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      fileWatcher?.close();
      dirWatcher.close();
      res(matched);
    };
    const check = () => {
      if (settled) return;
      if (!fileWatcher && existsSync(filePath)) {
        try {
          fileWatcher = watch(filePath, check);
          fileWatcher.on("error", () => {
            fileWatcher?.close();
            fileWatcher = undefined;
          });
        } catch (err) {
          if ((err as NodeJS.ErrnoException)?.code !== "ENOENT") throw err;
        }
      }
      if (predicate(readSafe())) finish(true);
    };
    const dirWatcher = watch(dirname(filePath), check);
    const timer = setTimeout(() => finish(predicate(readSafe())), deadlineMs);
    check();
  });
}

/** Event-driven promise race against a deadline (zero sleep). */
export function raceDeadline<T>(promise: Promise<T>, deadlineMs: number): Promise<T | null> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  return Promise.race([
    promise,
    new Promise<null>((res) => {
      timer = setTimeout(() => res(null), deadlineMs);
    }),
  ]).finally(() => {
    if (timer !== undefined) clearTimeout(timer);
  });
}
