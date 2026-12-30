import { describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  TIMEOUT,
  cleanupFixture,
  createFixture,
  fxEnv,
  gwToolResults,
  parseTrace,
  sseCalls,
  traceTail,
} from "./deferred-shell-helpers";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, startDynamicFakeGateway } from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

const BIN = process.env.FX_TEST_BIN ?? FX_BIN;
const TRACE_EVENT = "tty_observe_project_v1";
const FORBIDDEN_CTRL = /[\x00-\x08\x0b-\x1f\x7f]/;
const MAX_POLLS = 25;

type ShellJson = {
  state?: string;
  session_id?: string;
  output_delta?: string;
  output_truncated?: boolean;
  full_output_handle?: string;
};

type DrainCase = {
  iter: number;
  seed: number;
  head: string;
  tail: string;
  withSgr: boolean;
  payloadBytes: number;
  delayMs: number;
  yieldMs: number;
  payload: string;
};

function parseSeed(): number {
  const raw = process.env.FX_TTY_DRAIN_SEED;
  if (!raw) return 0x5437d001;
  const parsed = Number.parseInt(raw, raw.startsWith("0x") || raw.startsWith("0X") ? 16 : 10);
  return Number.isFinite(parsed) ? parsed >>> 0 : 0x5437d001;
}

function parseCount(): number {
  const raw = process.env.FX_TTY_DRAIN_COUNT;
  if (!raw) return 16;
  const parsed = Number.parseInt(raw, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : 16;
}

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function buildCase(iter: number, baseSeed: number): DrainCase {
  const seed = (baseSeed + Math.imul(iter + 1, 0x9e3779b1)) >>> 0;
  const rng = mulberry32(seed);
  const seedHex = seed.toString(16).padStart(8, "0");
  const head = `HEAD_${iter}_${seedHex}`;
  const tail = `TAIL_${iter}_${seedHex}`;
  const withSgr = iter % 2 === 1;
  const targetCleanBytes = 66 * 1024 + Math.floor(rng() * (234 * 1024 + 1));
  const delayMs = Math.floor(rng() * 16);
  const yieldMs = rng() < 0.25 ? 0 : 5_000;

  const parts: string[] = [withSgr ? `\x1b[32m${head}\x1b[0m\n` : `${head}\n`];
  let cleanLen = head.length + 1 + tail.length + 1;
  let line = 0;
  while (cleanLen < targetCleanBytes) {
    const body = `D${iter}_${String(line).padStart(5, "0")}_0123456789abcdef0123456789abcdef\n`;
    const color = withSgr ? `\x1b[3${1 + (line % 6)}m` : "";
    const reset = withSgr ? "\x1b[0m" : "";
    parts.push(`${color}${body.slice(0, -1)}${reset}\n`);
    cleanLen += body.length;
    line += 1;
  }
  parts.push(withSgr ? `\x1b[36m${tail}\x1b[0m\n` : `${tail}\n`);
  const payload = parts.join("");
  return {
    iter,
    seed,
    head,
    tail,
    withSgr,
    payloadBytes: Buffer.byteLength(payload, "utf8"),
    delayMs,
    yieldMs,
    payload,
  };
}

describe("tty observe drain-on-exit fuzz", () => {
  test("preserves HEAD and TAIL markers across fast exiting >64 KiB randomized bursts", async () => {
    const baseSeed = parseSeed();
    const count = parseCount();
    const f = createFixture("tty-observe-drain-fuzz");
    writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');

    const emitter = join(f.workspace, "emit_burst.py");
    writeFileSync(
      emitter,
      [
        "import os, pathlib, sys, time",
        "data = pathlib.Path(sys.argv[1]).read_bytes()",
        "delay_ms = int(sys.argv[2])",
        "view = memoryview(data)",
        "while view:",
        "    n = os.write(1, view)",
        "    view = view[n:]",
        "if delay_ms > 0:",
        "    time.sleep(delay_ms / 1000.0)",
      ].join("\n") + "\n",
    );

    const cases = Array.from({ length: count }, (_, i) => buildCase(i, baseSeed));
    for (const c of cases) {
      writeFileSync(join(f.workspace, `burst_${c.iter}.bin`), c.payload, "utf8");
    }

    type Outcome = {
      c: DrainCase;
      polls: ShellJson[];
      final: ShellJson;
      headReads: string[];
      tailReads: string[];
    };
    const outcomes: Outcome[] = [];

    let idx = 0;
    let phase: "start" | "poll" | "read_handles" = "start";
    let seq = 0;
    let pendingCallId = "";
    let pendingHeadIds: string[] = [];
    let pendingTailIds: string[] = [];
    let activeSid = "";
    let activePolls: ShellJson[] = [];
    let pollRetries = 0;

    const nextId = (prefix: string) => {
      seq += 1;
      return `${prefix}_${seq}`;
    };

    const launchNext = (): Response => {
      if (idx >= cases.length) return fakeGatewayFinalText("DRAIN_FUZZ_DONE");
      const c = cases[idx]!;
      activePolls = [];
      activeSid = "";
      pollRetries = 0;
      phase = "poll";
      pendingCallId = nextId(`run_${c.iter}`);
      const binPath = join(f.workspace, `burst_${c.iter}.bin`);
      return sseCalls([
        {
          id: pendingCallId,
          name: "shell",
          input: {
            request: {
              action: "run",
              command: `python3 ${emitter} ${binPath} ${c.delayMs}`,
              profile: "clean",
              tty: true,
              yield_time_ms: c.yieldMs,
            },
          },
        },
      ]);
    };

    const finishWithReads = (byId: Map<string, { outputText: string }>): Response => {
      const c = cases[idx]!;
      const final = activePolls[activePolls.length - 1]!;
      outcomes.push({
        c,
        polls: activePolls,
        final,
        headReads: pendingHeadIds.map((id) => byId.get(id)?.outputText ?? ""),
        tailReads: pendingTailIds.map((id) => byId.get(id)?.outputText ?? ""),
      });
      pendingHeadIds = [];
      pendingTailIds = [];
      idx += 1;
      return launchNext();
    };

    const gw = startDynamicFakeGateway(
      (rawBody) => {
        if (rawBody.includes("Generate a short title")) return fakeGatewayFinalText("title");
        if (phase === "start") return launchNext();
        const byId = new Map(gwToolResults(rawBody).map((r) => [r.toolCallId, r]));

        if (phase === "read_handles") return finishWithReads(byId);

        const raw = byId.get(pendingCallId)!;
        const json = parseToolResultJson<ShellJson>(raw.outputText);
        activePolls.push(json);
        activeSid = json.session_id ?? activeSid;
        const c = cases[idx]!;

        if (json.state === "running" && pollRetries < MAX_POLLS) {
          pollRetries += 1;
          pendingCallId = nextId(`poll_${c.iter}`);
          return sseCalls([
            {
              id: pendingCallId,
              name: "shell",
              input: { request: { action: "interact", session_id: activeSid, yield_time_ms: 5_000 } },
            },
          ]);
        }

        const handles = Array.from(
          new Set(
            activePolls
              .map((p) => p.full_output_handle)
              .filter((h): h is string => typeof h === "string" && h.length > 0),
          ),
        );
        if (handles.length === 0) {
          pendingHeadIds = [];
          pendingTailIds = [];
          return finishWithReads(byId);
        }
        phase = "read_handles";
        pendingHeadIds = [];
        pendingTailIds = [];
        const calls = [];
        for (const [hi, handle] of handles.entries()) {
          const hid = nextId(`rh_${c.iter}_${hi}`);
          const tid = nextId(`rt_${c.iter}_${hi}`);
          pendingHeadIds.push(hid);
          pendingTailIds.push(tid);
          calls.push(
            { id: hid, name: "read_tool_result", input: { request: { handle, query: c.head } } },
            { id: tid, name: "read_tool_result", input: { request: { handle, query: c.tail } } },
          );
        }
        return sseCalls(calls);
      },
      { classifierDecision: "clear", models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
    );

    try {
      const res = await runFx(["ask", "--json", "--full-access", "run tty drain fuzz"], {
        cwd: f.workspace,
        env: fxEnv(f, gw, {
          FX_HOME: join(f.home, ".fx"),
          FX_PERMISSION_MODE: "full-access",
          FX_SOUND: "0",
          FX_TRACE: "1",
          FX_TRACE_LOG: f.tracePath,
          FX_TRACE_SCOPES: "shell",
        }),
        timeoutMs: Math.max(TIMEOUT, 90_000),
        bin: BIN,
      });
      const diag = `baseSeed=0x${baseSeed.toString(16)} count=${count} trace=${f.tracePath} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, `fx failed: ${diag}`).toBe(0);
      expect(res.timedOut, `fx timed out: ${diag}`).toBe(false);
      expect(outcomes.length, `incomplete outcomes: ${diag}`).toBe(count);

      for (const o of outcomes) {
        const ctx = `iter=${o.c.iter} seed=0x${o.c.seed.toString(16)} bytes=${o.c.payloadBytes} sgr=${o.c.withSgr} delayMs=${o.c.delayMs} yieldMs=${o.c.yieldMs} polls=${o.polls.length}`;
        expect(o.final.state, `${ctx}: expected completed\n${diag}`).toBe("completed");
        for (const [pi, p] of o.polls.entries()) {
          const delta = p.output_delta ?? "";
          const bad = FORBIDDEN_CTRL.exec(delta);
          expect(bad, `${ctx} poll=${pi}: leaked control byte`).toBeNull();
          if (p.output_truncated === true) {
            expect(
              typeof p.full_output_handle === "string" && p.full_output_handle.length > 0,
              `${ctx} poll=${pi}: missing full_output_handle`,
            ).toBe(true);
          }
        }
        const combined = o.polls.map((p) => p.output_delta ?? "").join("");
        const sawHead = combined.includes(o.c.head) || o.headReads.some((t) => t.includes(o.c.head));
        const sawTail = (o.final.output_delta ?? "").includes(o.c.tail) || o.tailReads.some((t) => t.includes(o.c.tail));
        expect(sawHead, `${ctx}: missing ${o.c.head}\n${diag}`).toBe(true);
        expect(sawTail, `${ctx}: missing ${o.c.tail}\n${diag}`).toBe(true);
      }

      const trace = parseTrace(f.tracePath);
      expect(trace.some((e) => e.raw.includes("invalid_context")), `invalid_context\n${diag}`).toBe(false);
      const proj = trace.filter((e) => e.scope === "shell" && e.event === TRACE_EVENT);
      expect(proj.length, `missing ${TRACE_EVENT} events\n${diag}`).toBeGreaterThanOrEqual(count);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, 90_000);
});
