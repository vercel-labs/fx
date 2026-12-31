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
const DEFAULT_SEED = 0x5437d001;
const DEFAULT_COUNT = 6;
const START_DURATION_MS = 4_960;
const STEP_DURATION_MS = 60;
const POLL_YIELD_MS = 5_000;

type ShellJson = {
  state?: string;
  session_id?: string;
  exit_code?: number | null;
  error?: string | null;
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
  durationMs: number;
  chunkKb: number;
  sleepMs: number;
  tailBurstKb: number;
  initialYieldMs: number;
};

function parseSeed(): number {
  const raw = process.env.FX_TTY_DRAIN_SEED;
  if (!raw) return DEFAULT_SEED;
  const parsed = Number.parseInt(raw, raw.startsWith("0x") || raw.startsWith("0X") ? 16 : 10);
  return Number.isFinite(parsed) ? parsed >>> 0 : DEFAULT_SEED;
}

function parseCount(): number {
  const raw = process.env.FX_TTY_DRAIN_COUNT;
  if (!raw) return DEFAULT_COUNT;
  const parsed = Number.parseInt(raw, 10);
  return Number.isFinite(parsed) && parsed > 0 ? parsed : DEFAULT_COUNT;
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
  // Sweep across the 5 s TTY poll boundary while writing enough buffered pages
  // (>64 KiB each) that exit lands inside `observe()`'s read loop, and alternate
  // `run(0)+interact(5000)` with `run(5000)` so both poll paths are covered.
  return {
    iter,
    seed,
    head: `HEAD_${iter}_${seedHex}`,
    tail: `TAIL_${iter}_${seedHex}`,
    withSgr: iter % 2 === 1,
    durationMs: START_DURATION_MS + iter * STEP_DURATION_MS,
    chunkKb: 8 + Math.floor(rng() * 5),
    sleepMs: 5,
    tailBurstKb: 192 + Math.floor(rng() * 193),
    initialYieldMs: iter % 2 === 0 ? 0 : POLL_YIELD_MS,
  };
}

const EMITTER_PY = [
  "import errno, os, sys, time",
  "dur_ms = int(sys.argv[1])",
  "chunk_kb = int(sys.argv[2])",
  "sleep_s = int(sys.argv[3]) / 1000.0",
  "tail_kb = int(sys.argv[4])",
  "with_sgr = sys.argv[5] == '1'",
  "head = sys.argv[6].encode()",
  "tail = sys.argv[7].encode()",
  "",
  "def write_all(buf):",
  "    view = memoryview(buf)",
  "    while view:",
  "        try:",
  "            n = os.write(1, view)",
  "        except BlockingIOError:",
  "            time.sleep(0.0005)",
  "            continue",
  "        except OSError as exc:",
  "            if exc.errno in (errno.EINTR, errno.EAGAIN):",
  "                continue",
  "            raise",
  "        view = view[n:]",
  "",
  "if with_sgr:",
  "    unit = b'\\x1b[32mL0123456789abcdef0123456789abcdef0123456789abcdef0123\\x1b[0m\\n'",
  "    head_line = b'\\x1b[32m' + head + b'\\x1b[0m\\n'",
  "    tail_line = b'\\x1b[36m' + tail + b'\\x1b[0m\\n'",
  "else:",
  "    unit = b'L0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcd\\n'",
  "    head_line = head + b'\\n'",
  "    tail_line = tail + b'\\n'",
  "",
  "chunk = unit * max(1, (chunk_kb * 1024) // len(unit))",
  "tail_pad = unit * max(1, (tail_kb * 1024) // len(unit))",
  "end = time.monotonic() + dur_ms / 1000.0",
  "write_all(head_line)",
  "while time.monotonic() < end:",
  "    write_all(chunk)",
  "    rem = end - time.monotonic()",
  "    if rem > 0 and sleep_s > 0:",
  "        time.sleep(min(sleep_s, rem))",
  "write_all(tail_pad + tail_line)",
  "os._exit(0)",
].join("\n") + "\n";

describe("tty observe drain-on-exit fuzz", () => {
  test("preserves HEAD and TAIL markers when a TTY command exits during a 5s poll read", async () => {
    const baseSeed = parseSeed();
    const count = parseCount();
    const f = createFixture("tty-observe-drain-fuzz");
    writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');

    const emitter = join(f.workspace, "emit_stream.py");
    writeFileSync(emitter, EMITTER_PY);

    const cases = Array.from({ length: count }, (_, i) => buildCase(i, baseSeed));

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
      return sseCalls([
        {
          id: pendingCallId,
          name: "shell",
          input: {
            request: {
              action: "run",
              command: `python3 ${emitter} ${c.durationMs} ${c.chunkKb} ${c.sleepMs} ${c.tailBurstKb} ${c.withSgr ? 1 : 0} ${c.head} ${c.tail}`,
              profile: "clean",
              tty: true,
              yield_time_ms: c.initialYieldMs,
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
              input: { request: { action: "interact", session_id: activeSid, yield_time_ms: POLL_YIELD_MS } },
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
        const finalHandle = json.full_output_handle;
        for (const [hi, handle] of handles.entries()) {
          const hid = nextId(`rh_${c.iter}_${hi}`);
          pendingHeadIds.push(hid);
          calls.push({ id: hid, name: "read_tool_result", input: { request: { handle, query: c.head } } });
          if (!finalHandle || handle === finalHandle) {
            const tid = nextId(`rt_${c.iter}_${hi}`);
            pendingTailIds.push(tid);
            calls.push({ id: tid, name: "read_tool_result", input: { request: { handle, query: c.tail } } });
          }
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
        timeoutMs: Math.max(TIMEOUT, 150_000),
        bin: BIN,
      });
      const diag = `baseSeed=0x${baseSeed.toString(16)} count=${count} trace=${f.tracePath} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, `fx failed: ${diag}`).toBe(0);
      expect(res.timedOut, `fx timed out: ${diag}`).toBe(false);
      expect(outcomes.length, `incomplete outcomes: ${diag}`).toBe(count);

      for (const o of outcomes) {
        const states = o.polls.map((p) => p.state ?? "?").join(",");
        const ctx = `iter=${o.c.iter} seed=0x${o.c.seed.toString(16)} durMs=${o.c.durationMs} chunkKb=${o.c.chunkKb} tailBurstKb=${o.c.tailBurstKb} sgr=${o.c.withSgr} initYieldMs=${o.c.initialYieldMs} polls=${o.polls.length} states=[${states}]`;
        expect(o.final.state, `${ctx}: expected completed\n${diag}`).toBe("completed");
        expect(o.final.error ?? null, `${ctx}: unexpected error=${String(o.final.error)}\n${diag}`).toBeNull();
        expect(o.final.exit_code, `${ctx}: unexpected exit_code=${String(o.final.exit_code)}\n${diag}`).toBe(0);
        let anyTruncated = false;
        for (const [pi, p] of o.polls.entries()) {
          const delta = p.output_delta ?? "";
          const bad = FORBIDDEN_CTRL.exec(delta);
          expect(bad, `${ctx} poll=${pi}: leaked control byte`).toBeNull();
          if (p.output_truncated === true) {
            anyTruncated = true;
            if (p.state !== "running") {
              expect(
                typeof p.full_output_handle === "string" && p.full_output_handle.length > 0,
                `${ctx} poll=${pi}: missing full_output_handle`,
              ).toBe(true);
            }
          }
        }
        if (anyTruncated) {
          expect(
            typeof o.final.full_output_handle === "string" && o.final.full_output_handle.length > 0,
            `${ctx}: missing full_output_handle on final snapshot`,
          ).toBe(true);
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
  }, 180_000);
});
