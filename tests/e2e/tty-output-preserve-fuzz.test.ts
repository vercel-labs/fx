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
import { waitForPath } from "./fixtures/shared-helpers";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, startDynamicFakeGateway } from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

const BIN = process.env.FX_TEST_BIN ?? FX_BIN;
const TRACE_EVENT = "tty_observe_project_v1";
const FORBIDDEN_CTRL = /[\x00-\x08\x0b-\x1f\x7f]/;
const MAX_POLLS = 25;

type ShellJson = {
  state?: string;
  session_id?: string;
  exit_code?: number;
  output_delta?: string;
  output_truncated?: boolean;
  full_output_handle?: string;
  error?: unknown;
  failure?: unknown;
};

function summarizePolls(polls: readonly ShellJson[]): string {
  return JSON.stringify(
    polls.map((p, i) => {
      const delta = p.output_delta ?? "";
      return {
        i,
        state: p.state,
        exit_code: p.exit_code,
        output_truncated: p.output_truncated,
        error: p.error,
        failure: p.failure,
        output_bytes: Buffer.byteLength(delta, "utf8"),
        tail: delta.slice(-80),
      };
    }),
  );
}

type CaseKind = "preserve_split" | "chaos_split" | "big_burst" | "multi_clear";

type FuzzCase = {
  iter: number;
  seed: number;
  kind: CaseKind;
  payload: string;
  splitOffset: number | null;
  markers: string[];
  lastFrame?: string;
  firstFrame?: string;
};

function parseSeed(): number {
  const raw = process.env.FX_TTY_FUZZ_SEED;
  if (!raw) return 0x7710f001;
  const parsed = Number.parseInt(raw, raw.startsWith("0x") || raw.startsWith("0X") ? 16 : 10);
  return Number.isFinite(parsed) ? parsed >>> 0 : 0x7710f001;
}

function parseCount(): number {
  const raw = process.env.FX_TTY_FUZZ_COUNT;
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

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)]!;
}

const SGR_TOKENS = [
  "\x1b[0m",
  "\x1b[1m",
  "\x1b[31m",
  "\x1b[32m",
  "\x1b[1;34m",
  "\x1b[38;5;196m",
  "\x1b[38;2;10;20;30m",
  "\x1b[m\x1b[K",
] as const;

const TWO_BYTE_ESC = ["\x1b7", "\x1b8", "\x1b=", "\x1b>"] as const;
const C0_DEL = ["\x07", "\x0b", "\x0c", "\x0e", "\x7f"] as const;

function opaqueString(rng: () => number, k: number): string {
  const kind = Math.floor(rng() * 7);
  switch (kind) {
    case 0:
      return `\x1b]0;title_${k}\x07`;
    case 1:
      return `\x1b]0;title_${k}\x1b\\`;
    case 2:
      return `\x1b]8;;https://example.com/${k}\x07`;
    case 3:
      return `\x1b]133;A;k=${k}\x1b\\`;
    case 4:
      return `\x1bPdcs_${k}\x1b\\`;
    case 5:
      return `\x1bXsos_${k}\x1b\\`;
    default:
      return rng() < 0.5 ? `\x1b^pm_${k}\x1b\\` : `\x1b_apc_${k}\x1b\\`;
  }
}

function buildCase(iter: number, baseSeed: number): FuzzCase {
  const seed = (baseSeed + Math.imul(iter + 1, 0x9e3779b1)) >>> 0;
  const rng = mulberry32(seed);
  const kinds: readonly CaseKind[] = ["preserve_split", "chaos_split", "big_burst", "multi_clear"];
  const kind = kinds[iter % kinds.length]!;

  if (kind === "preserve_split") {
    // 32-48 lines (> 24 rows so viewport truncation would lose earlier markers),
    // no \r, \x08, CSI n A/F, CSI 2K, alt-screen, or >= 2 full home-clears.
    const lineCount = 32 + Math.floor(rng() * 17);
    const parts: string[] = [];
    const markers: string[] = [];
    let usedSingleClear = false;
    for (let k = 0; k < lineCount; k += 1) {
      const marker = `M${iter}_${k}_END`;
      markers.push(marker);
      parts.push(pick(rng, SGR_TOKENS));
      if (rng() < 0.35) parts.push(opaqueString(rng, k));
      if (rng() < 0.3) parts.push(pick(rng, TWO_BYTE_ESC));
      if (rng() < 0.3) parts.push(pick(rng, C0_DEL));
      parts.push(marker);
      if (rng() < 0.25) parts.push("\x1b[m\x1b[K");
      if (!usedSingleClear && k === Math.floor(lineCount / 2) && rng() < 0.7) {
        parts.push("\x1b[2J");
        usedSingleClear = true;
      }
      parts.push("\n");
    }
    parts.push("\x1b[0m");
    const payload = parts.join("");
    const splitOffset = 1 + Math.floor(rng() * Math.max(1, payload.length - 2));
    return { iter, seed, kind, payload, splitOffset, markers };
  }

  if (kind === "chaos_split") {
    const tokenCount = 80 + Math.floor(rng() * 80);
    const parts: string[] = [];
    let inAlt = false;
    for (let k = 0; k < tokenCount; k += 1) {
      const roll = rng();
      if (roll < 0.22) parts.push(`C${iter}_${k}`);
      else if (roll < 0.38) parts.push(pick(rng, SGR_TOKENS));
      else if (roll < 0.5) parts.push(opaqueString(rng, k));
      else if (roll < 0.58) parts.push(pick(rng, TWO_BYTE_ESC));
      else if (roll < 0.66) parts.push(pick(rng, C0_DEL));
      else if (roll < 0.74) parts.push(pick(rng, ["\x1b[K", "\x1b[2K", "\x1b[1A", "\x1b[2A", "\x1b[J", "\x1b[2J", "\x1b[H"]));
      else if (roll < 0.84) parts.push(pick(rng, ["\r", "\r\n", "\n", "\x08"]));
      else {
        inAlt = !inAlt;
        parts.push(inAlt ? "\x1b[?1;1049h" : "\x1b[?1;1049l");
      }
    }
    if (inAlt && rng() < 0.6) parts.push("\x1b[?1;1049l");
    parts.push("\n");
    const payload = parts.join("");
    const splitOffset = 1 + Math.floor(rng() * Math.max(1, payload.length - 2));
    return { iter, seed, kind, payload, splitOffset, markers: [] };
  }

  if (kind === "big_burst") {
    // > 75 KiB cleaned + SGR colors.
    const lineCount = 2_800 + Math.floor(rng() * 400);
    const parts: string[] = [];
    for (let k = 0; k < lineCount; k += 1) {
      const color = pick(rng, SGR_TOKENS);
      parts.push(`${color}B${iter}_${String(k).padStart(4, "0")}_0123456789abcdef\x1b[0m\n`);
    }
    return { iter, seed, kind, payload: parts.join(""), splitOffset: null, markers: [] };
  }

  // multi_clear (vt100-style repeated home-clear burst).
  const frames = 25 + Math.floor(rng() * 35);
  const parts: string[] = [];
  for (let k = 0; k < frames; k += 1) {
    parts.push(`\x1b[H\x1b[J${pick(rng, SGR_TOKENS)}FRAME_${iter}_${k}\x1b[0m\n`);
  }
  return {
    iter,
    seed,
    kind,
    payload: parts.join(""),
    splitOffset: null,
    markers: [],
    firstFrame: `FRAME_${iter}_0`,
    lastFrame: `FRAME_${iter}_${frames - 1}`,
  };
}

describe("tty output preservation fuzz", () => {
  test("preserves invariants across seeded random ANSI/control/split/burst streams", async () => {
    const baseSeed = parseSeed();
    const count = parseCount();
    const f = createFixture("tty-preserve-fuzz");
    writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');

    const splitRunner = join(f.workspace, "emit_split.py");
    writeFileSync(
      splitRunner,
      [
        "import os, pathlib, sys, termios, time",
        "try:",
        "    _a = termios.tcgetattr(0)",
        "    _a[3] &= ~termios.ECHO",
        "    termios.tcsetattr(0, termios.TCSANOW, _a)",
        "except termios.error:",
        "    pass",
        "def write_all(fd, buf):",
        "    view = memoryview(buf)",
        "    while view:",
        "        n = os.write(fd, view)",
        "        view = view[n:]",
        "data = pathlib.Path(sys.argv[1]).read_bytes()",
        "cut = int(sys.argv[2])",
        "write_all(1, data[:cut])",
        "pathlib.Path(sys.argv[3]).write_text('1')",
        "go = pathlib.Path(sys.argv[4])",
        "for _ in range(3000):",
        "    if go.exists():",
        "        break",
        "    time.sleep(0.01)",
        "write_all(1, data[cut:])",
      ].join("\n") + "\n",
    );

    const cases = Array.from({ length: count }, (_, i) => buildCase(i, baseSeed));
    for (const c of cases) {
      writeFileSync(join(f.workspace, `case_${c.iter}.bin`), c.payload, "binary");
    }

    type CaseOutcome = {
      c: FuzzCase;
      polls: ShellJson[];
      combined: string;
      final: ShellJson;
      traceCount: number;
    };
    const outcomes: CaseOutcome[] = [];

    let idx = 0;
    let sub: "start" | "wait_one" | "wait_p1_start" | "wait_p1_poll" | "wait_p2" = "start";
    let seq = 0;
    let pendingId = "";
    let activeSid = "";
    let activePolls: ShellJson[] = [];
    let pollRetries = 0;
    let traceStart = 0;

    const nextId = (prefix: string) => {
      seq += 1;
      pendingId = `${prefix}_${seq}`;
      return pendingId;
    };

    const projectCount = () =>
      parseTrace(f.tracePath).filter((e) => e.scope === "shell" && e.event === TRACE_EVENT).length;

    const finishCase = (c: FuzzCase, final: ShellJson) => {
      outcomes.push({
        c,
        polls: activePolls,
        combined: activePolls.map((p) => p.output_delta ?? "").join(""),
        final,
        traceCount: projectCount() - traceStart,
      });
      activePolls = [];
      activeSid = "";
      idx += 1;
      sub = "start";
    };

    const launchNext = () => {
      if (idx >= cases.length) return fakeGatewayFinalText("FUZZ_DONE");
      const c = cases[idx]!;
      traceStart = projectCount();
      activePolls = [];
      pollRetries = 0;
      const binPath = join(f.workspace, `case_${c.iter}.bin`);
      if (c.splitOffset === null) {
        sub = "wait_one";
        return sseCalls([
          {
            id: nextId(`run_${c.iter}`),
            name: "shell",
            input: { request: { action: "run", command: `cat ${binPath}`, profile: "clean", tty: true, yield_time_ms: 5_000 } },
          },
        ]);
      }
      const p1 = join(f.markers, `c${c.iter}.p1`);
      const go = join(f.markers, `c${c.iter}.go`);
      f.releases.push(go);
      sub = "wait_p1_start";
      return sseCalls([
        {
          id: nextId(`split_${c.iter}`),
          name: "shell",
          input: {
            request: {
              action: "run",
              command: `python3 ${splitRunner} ${binPath} ${c.splitOffset} ${p1} ${go}`,
              profile: "clean",
              tty: true,
              yield_time_ms: 0,
            },
          },
        },
      ]);
    };

    const gw = startDynamicFakeGateway(
      async (rawBody) => {
        if (rawBody.includes("Generate a short title")) return fakeGatewayFinalText("title");
        if (sub === "start") return launchNext();
        const byId = new Map(gwToolResults(rawBody).map((r) => [r.toolCallId, r]));
        const raw = byId.get(pendingId)!;
        const json = parseToolResultJson<ShellJson>(raw.outputText);
        activePolls.push(json);
        const c = cases[idx]!;

        if (sub === "wait_one") {
          activeSid = json.session_id ?? activeSid;
          if (json.state === "running" && pollRetries < MAX_POLLS) {
            pollRetries += 1;
            return sseCalls([
              {
                id: nextId(`one_poll_${c.iter}`),
                name: "shell",
                input: { request: { action: "interact", session_id: activeSid, yield_time_ms: 500 } },
              },
            ]);
          }
          finishCase(c, json);
          return launchNext();
        }

        const p1 = join(f.markers, `c${c.iter}.p1`);
        const go = join(f.markers, `c${c.iter}.go`);

        if (sub === "wait_p1_start") {
          activeSid = json.session_id ?? activeSid;
          await waitForPath(p1, TIMEOUT);
          if (json.state === "running") {
            sub = "wait_p1_poll";
            return sseCalls([
              {
                id: nextId(`p1_${c.iter}`),
                name: "shell",
                input: { request: { action: "interact", session_id: activeSid, chars: "p", yield_time_ms: 0 } },
              },
            ]);
          }
          finishCase(c, json);
          return launchNext();
        }

        if (sub === "wait_p1_poll") {
          writeFileSync(go, "go\n");
          if (json.state === "running") {
            sub = "wait_p2";
            pollRetries = 0;
            return sseCalls([
              {
                id: nextId(`p2_${c.iter}`),
                name: "shell",
                input: { request: { action: "interact", session_id: activeSid, yield_time_ms: 5_000 } },
              },
            ]);
          }
          finishCase(c, json);
          return launchNext();
        }

        // wait_p2
        if (json.state === "running" && pollRetries < MAX_POLLS) {
          pollRetries += 1;
          return sseCalls([
            {
              id: nextId(`p2_poll_${c.iter}`),
              name: "shell",
              input: { request: { action: "interact", session_id: activeSid, yield_time_ms: 5_000 } },
            },
          ]);
        }
        finishCase(c, json);
        return launchNext();
      },
      { classifierDecision: "clear", models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
    );

    try {
      const res = await runFx(["ask", "--json", "--full-access", "run tty fuzz"], {
        cwd: f.workspace,
        env: fxEnv(f, gw, {
          FX_HOME: join(f.home, ".fx"),
          FX_PERMISSION_MODE: "full-access",
          FX_SOUND: "0",
          FX_TRACE: "1",
          FX_TRACE_LOG: f.tracePath,
          FX_TRACE_SCOPES: "shell",
        }),
        timeoutMs: 60_000,
        bin: BIN,
      });
      const diag = `baseSeed=0x${baseSeed.toString(16)} count=${count} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, `fx crashed/failed: ${diag}`).toBe(0);
      expect(res.timedOut, `fx timed out: ${diag}`).toBe(false);
      expect(outcomes.length, `incomplete outcomes: ${diag}`).toBe(count);

      for (const o of outcomes) {
        const ctx = `baseSeed=0x${baseSeed.toString(16)} iter=${o.c.iter} seed=0x${o.c.seed.toString(16)} kind=${o.c.kind} split=${o.c.splitOffset} polls=${summarizePolls(o.polls)}`;

        for (const [pi, p] of o.polls.entries()) {
          expect(p.error, `${ctx} poll=${pi}: unexpected tool error`).toBeUndefined();
          expect(p.failure, `${ctx} poll=${pi}: unexpected tool failure`).toBeUndefined();
          const delta = p.output_delta ?? "";
          const bad = FORBIDDEN_CTRL.exec(delta);
          expect(bad, `${ctx} poll=${pi}: leaked control byte 0x${bad ? bad[0].charCodeAt(0).toString(16) : ""}`).toBeNull();
        }
        expect(o.final.state, `${ctx}: expected completed state`).toBe("completed");

        if (o.final.output_truncated === true) {
          expect(
            typeof o.final.full_output_handle === "string" && o.final.full_output_handle.length > 0,
            `${ctx}: missing full_output_handle on truncated terminal result`,
          ).toBe(true);
        }

        if (o.c.kind === "preserve_split") {
          expect(o.final.output_truncated, `${ctx}: unexpected truncation`).toBeFalsy();
          for (const marker of o.c.markers) {
            expect(o.combined, `${ctx}: lost marker ${marker}`).toContain(marker);
          }
        } else if (o.c.kind === "big_burst") {
          expect(o.final.output_truncated, `${ctx}: expected truncation on >64 KiB burst`).toBe(true);
          expect(o.final.full_output_handle, `${ctx}: expected replay handle`).toBeTruthy();
        } else if (o.c.kind === "multi_clear") {
          expect(o.final.output_truncated, `${ctx}: expected truncation on multi-clear`).toBe(true);
          expect(o.final.full_output_handle, `${ctx}: expected replay handle`).toBeTruthy();
          expect(o.combined, `${ctx}: missing last frame`).toContain(o.c.lastFrame!);
          expect(o.combined, `${ctx}: kept first frame`).not.toMatch(new RegExp(`\\b${o.c.firstFrame!}\\b`));
        }
      }

      const trace = parseTrace(f.tracePath);
      expect(trace.some((e) => e.raw.includes("invalid_context")), `invalid_context: ${diag}`).toBe(false);
      const proj = trace.filter((e) => e.scope === "shell" && e.event === TRACE_EVENT);
      expect(proj.length, `missing ${TRACE_EVENT} events: ${diag}`).toBeGreaterThanOrEqual(count);
      for (const e of proj) {
        expect(["clean", "screen"], `bad mode: ${e.raw}`).toContain(e.fields.mode);
        expect(["true", "false"], `bad trunc: ${e.raw}`).toContain(e.fields.trunc);
        expect(e.fields.raw, `bad raw: ${e.raw}`).toMatch(/^\d+$/);
        expect(e.fields.out, `bad out: ${e.raw}`).toMatch(/^\d+$/);
      }
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, 60_000);
});
