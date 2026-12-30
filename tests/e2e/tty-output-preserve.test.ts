import { describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import {
  type Fixture,
  type GwResult,
  TIMEOUT,
  type TraceEvent,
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
const MAX_POLLS = 25;
// Silence PTY echo so non-empty poll chars bypass the 5 s empty-interact floor
// without injecting bytes into the child's output stream.
const DISABLE_ECHO_PY =
  "import termios\ntry:\n    _a = termios.tcgetattr(0)\n    _a[3] &= ~termios.ECHO\n    termios.tcsetattr(0, termios.TCSANOW, _a)\nexcept termios.error:\n    pass";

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

function assertNoPollErrors(polls: readonly ShellJson[], label: string): void {
  const summary = summarizePolls(polls);
  for (const [i, p] of polls.entries()) {
    expect(p.error, `${label} poll=${i}: unexpected tool error polls=${summary}`).toBeUndefined();
    expect(p.failure, `${label} poll=${i}: unexpected tool failure polls=${summary}`).toBeUndefined();
  }
}

type CallRecord = {
  id: string;
  raw: GwResult;
  json: ShellJson;
  events: TraceEvent[];
};

function makeFixture(tag: string): Fixture {
  const f = createFixture(tag);
  writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');
  return f;
}

function shellEnv(f: Fixture): Record<string, string> {
  return {
    FX_HOME: join(f.home, ".fx"),
    FX_PERMISSION_MODE: "full-access",
    FX_SOUND: "0",
    FX_TRACE: "1",
    FX_TRACE_LOG: f.tracePath,
    FX_TRACE_SCOPES: "shell",
  };
}

function projectEvents(tracePath: string): TraceEvent[] {
  return parseTrace(tracePath).filter((e) => e.scope === "shell" && e.event === TRACE_EVENT);
}

function assertValidTraceEvents(tracePath: string, label: string): TraceEvent[] {
  const all = parseTrace(tracePath);
  const diag = traceTail(tracePath, 40);
  expect(all.some((e) => e.raw.includes("invalid_context")), `${label}: invalid_context\n${diag}`).toBe(false);
  const events = all.filter((e) => e.scope === "shell" && e.event === TRACE_EVENT);
  for (const e of events) {
    expect(["clean", "screen"], `${label}: bad mode in ${e.raw}`).toContain(e.fields.mode);
    expect(["true", "false"], `${label}: bad trunc in ${e.raw}`).toContain(e.fields.trunc);
    expect(e.fields.raw, `${label}: bad raw in ${e.raw}`).toMatch(/^\d+$/);
    expect(e.fields.out, `${label}: bad out in ${e.raw}`).toMatch(/^\d+$/);
  }
  return events;
}

function assertTraceEvent(
  events: TraceEvent[],
  expected: { mode: "clean" | "screen"; trunc: "true" | "false" },
  label: string,
  tracePath: string,
): void {
  const diag = traceTail(tracePath, 30);
  const nonEmpty = events.filter((e) => Number(e.fields.raw) > 0);
  expect(nonEmpty.length, `${label}: expected ${TRACE_EVENT} with raw>0, got ${JSON.stringify(events)}\n${diag}`).toBe(
    1,
  );
  expect(nonEmpty[0]!.fields.mode, `${label}: trace mode\n${diag}`).toBe(expected.mode);
  expect(nonEmpty[0]!.fields.trunc, `${label}: trace trunc\n${diag}`).toBe(expected.trunc);
}

function ttyRunCall(id: string, command: string, yieldMs = 5_000) {
  return {
    id,
    name: "shell",
    input: { request: { action: "run", command, profile: "clean", tty: true, yield_time_ms: yieldMs } },
  };
}

function ttyInteractCall(id: string, sessionId: string, opts: { chars?: string; yieldMs?: number } = {}) {
  const request: Record<string, unknown> = { action: "interact", session_id: sessionId };
  if (opts.chars !== undefined) request.chars = opts.chars;
  if (opts.yieldMs !== undefined) request.yield_time_ms = opts.yieldMs;
  return { id, name: "shell", input: { request } };
}

function ttyStopCall(id: string, sessionId: string, force = false) {
  return { id, name: "shell", input: { request: { action: "stop", session_id: sessionId, force } } };
}

function readHandleCall(id: string, handle: string, query: string) {
  return { id, name: "read_tool_result", input: { request: { handle, query } } };
}

async function runAskSession(
  f: Fixture,
  onRequest: (byId: Map<string, GwResult>) => Promise<Response> | Response,
  label: string,
): Promise<void> {
  const gw = startDynamicFakeGateway(
    async (rawBody) => {
      if (rawBody.includes("Generate a short title")) return fakeGatewayFinalText("title");
      const byId = new Map(gwToolResults(rawBody).map((r) => [r.toolCallId, r]));
      return onRequest(byId);
    },
    { classifierDecision: "clear", models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
  );
  try {
    const res = await runFx(["ask", "--json", "--full-access", "run tty checks"], {
      cwd: f.workspace,
      env: fxEnv(f, gw, shellEnv(f)),
      timeoutMs: TIMEOUT,
      bin: BIN,
    });
    expect(res.code, `${label}: exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
    expect(res.timedOut, `${label}: timed out\n${traceTail(f.tracePath)}`).toBe(false);
  } finally {
    gw.stop();
  }
}

describe("tty output preservation", () => {
  test("preserves normal-screen output, folding, truncation, replay handles, clears, and alt-screen enter+exit", async () => {
    const f = makeFixture("tty-preserve-batch");
    try {
      // 1. 200 colored lines.
      const colored200 = Array.from(
        { length: 200 },
        (_, i) => `\x1b[32mline-${String(i + 1).padStart(3, "0")}\x1b[0m\n`,
      ).join("");
      writeFileSync(join(f.workspace, "s1_200.txt"), colored200);

      // 2. 5,000 colored lines (both raw and cleaned exceed 64 KiB).
      const colored5000 = Array.from(
        { length: 5_000 },
        (_, i) => `\x1b[32mline-${String(i + 1).padStart(4, "0")}-payload-0123456789\x1b[0m\n`,
      ).join("");
      writeFileSync(join(f.workspace, "s2_5000.txt"), colored5000);

      // 3. Exact 4,553 bytes + CSI 2J + CSI H (single clear kept).
      const head = "CLEAR_HEAD\n";
      const tail = "CLEAR_TAIL";
      const fillerParts: string[] = [head];
      let bodyLen = head.length;
      let row = 1;
      while (bodyLen + tail.length < 4_553) {
        const chunk = `row-${String(row).padStart(3, "0")}-abcdefghijklmnopqrstuvwxyz\n`;
        const remaining = 4_553 - bodyLen - tail.length;
        if (chunk.length <= remaining) {
          fillerParts.push(chunk);
          bodyLen += chunk.length;
        } else {
          fillerParts.push("x".repeat(remaining));
          bodyLen += remaining;
        }
        row += 1;
      }
      fillerParts.push(tail);
      const clearBody = fillerParts.join("");
      expect(Buffer.byteLength(clearBody, "utf8")).toBe(4_553);
      writeFileSync(join(f.workspace, "s3_clear.txt"), `${clearBody}\x1b[2J\x1b[H`);

      // 4. grep-style \x1b[m\x1b[K without \r.
      const grepPayload =
        "src/foo.zig:12:\x1b[01;31m\x1b[Kmatch_alpha\x1b[m\x1b[K:rest\n" +
        "src/bar.zig:34:\x1b[01;31m\x1b[Kmatch_beta\x1b[m\x1b[K\n";
      writeFileSync(join(f.workspace, "s4_grep.txt"), grepPayload);

      // 5. Single-line progress bars (\r and \r\x1b[K).
      const progCr = `${Array.from({ length: 500 }, (_, i) => `\rprogress ${i + 1}%`).join("")}\ndone\n`;
      const progCrEl = `${Array.from({ length: 500 }, (_, i) => `\r\x1b[Kprogress ${i + 1}%`).join("")}\ndone\n`;
      writeFileSync(join(f.workspace, "s5a_prog.txt"), progCr);
      writeFileSync(join(f.workspace, "s5b_prog.txt"), progCrEl);

      // 6. Multi-line progress bars (CSI 2K and CSI J).
      writeFileSync(join(f.workspace, "s6_multi.txt"), "header\nold1\nold2\n\x1b[2A\x1b[2Knew1\nnew2\n");
      writeFileSync(join(f.workspace, "s6b_csi_j.txt"), "line1\nline2\x1b[1A\r\x1b[Jnew1\nnew2\n");

      // 8. Old top (200 home-clears) vs single home-clear.
      const vt100Top = Array.from({ length: 200 }, (_, i) => `\x1b[H\x1b[Jframe ${i + 1}\n`).join("");
      writeFileSync(join(f.workspace, "s8a_top.txt"), vt100Top);
      writeFileSync(join(f.workspace, "s8b_single.txt"), "single_before\n\x1b[H\x1b[Jsingle_after\n");

      // 9. Alt-screen enter+exit in one poll.
      writeFileSync(join(f.workspace, "s9_alt_both.txt"), "before\r\n\x1b[?1049hALT_BODY\x1b[?1049lafter\r\n");

      const queue: Array<{ id: string; file: string }> = [
        { id: "s1_200", file: "s1_200.txt" },
        { id: "s2_5000", file: "s2_5000.txt" },
        { id: "s3_clear", file: "s3_clear.txt" },
        { id: "s4_grep", file: "s4_grep.txt" },
        { id: "s5a_prog", file: "s5a_prog.txt" },
        { id: "s5b_prog", file: "s5b_prog.txt" },
        { id: "s6_multi", file: "s6_multi.txt" },
        { id: "s6b_csi_j", file: "s6b_csi_j.txt" },
        { id: "s8a_top", file: "s8a_top.txt" },
        { id: "s8b_single", file: "s8b_single.txt" },
        { id: "s9_alt_both", file: "s9_alt_both.txt" },
      ];

      const records = new Map<string, CallRecord>();
      let readHead: GwResult | undefined;
      let readTail: GwResult | undefined;
      let traceCursor = 0;
      let lastId: string | null = null;
      let nextIdx = 0;
      let readPhase: "idle" | "head" | "tail" | "done" = "idle";

      await runAskSession(
        f,
        (byId) => {
          if (lastId && byId.has(lastId) && !records.has(lastId)) {
            const raw = byId.get(lastId)!;
            const all = projectEvents(f.tracePath);
            const events = all.slice(traceCursor);
            traceCursor = all.length;
            records.set(lastId, { id: lastId, raw, json: parseToolResultJson<ShellJson>(raw.outputText), events });
          }

          if (readPhase === "head" && byId.has("s2_read_head")) {
            readHead = byId.get("s2_read_head");
            const handle = records.get("s2_5000")!.json.full_output_handle!;
            readPhase = "tail";
            return sseCalls([readHandleCall("s2_read_tail", handle, "line-5000")]);
          }
          if (readPhase === "tail" && byId.has("s2_read_tail")) {
            readTail = byId.get("s2_read_tail");
            readPhase = "done";
          }

          if (nextIdx < queue.length) {
            const item = queue[nextIdx++]!;
            lastId = item.id;
            return sseCalls([ttyRunCall(item.id, `cat ${item.file}`, 5_000)]);
          }

          if (readPhase === "idle") {
            const handle = records.get("s2_5000")?.json.full_output_handle;
            if (handle) {
              readPhase = "head";
              return sseCalls([readHandleCall("s2_read_head", handle, "line-0001")]);
            }
            readPhase = "done";
          }

          return fakeGatewayFinalText("BATCH_DONE");
        },
        "batch",
      );

      // Scenario 1: 200 colored lines.
      const r1 = records.get("s1_200")!;
      expect(r1.json.state).toBe("completed");
      expect(r1.json.output_delta ?? "").not.toContain("\x1b");
      expect(r1.json.output_truncated).toBeFalsy();
      for (let i = 1; i <= 200; i += 1) {
        expect(r1.json.output_delta ?? "", `s1 missing line-${i}`).toContain(`line-${String(i).padStart(3, "0")}`);
      }
      assertTraceEvent(r1.events, { mode: "clean", trunc: "false" }, "s1_200", f.tracePath);

      // Scenario 2: 5,000 colored lines.
      const r2 = records.get("s2_5000")!;
      expect(r2.json.state).toBe("completed");
      expect(r2.json.output_delta ?? "").not.toContain("\x1b");
      expect(r2.json.output_truncated).toBe(true);
      expect(typeof r2.json.full_output_handle === "string" && r2.json.full_output_handle.length > 0).toBe(true);
      expect(readHead?.outputText ?? "").toContain("line-0001");
      expect(readTail?.outputText ?? "").toContain("line-5000");

      // Scenario 3: 4,553 B + CSI 2J + CSI H.
      const r3 = records.get("s3_clear")!;
      expect(r3.json.state).toBe("completed");
      const r3Out = r3.json.output_delta ?? "";
      expect(r3Out).not.toContain("\x1b");
      expect(r3Out.replace(/\n+$/, "")).toBe(clearBody);
      assertTraceEvent(r3.events, { mode: "clean", trunc: "false" }, "s3_clear", f.tracePath);

      // Scenario 4: grep-style \x1b[m\x1b[K.
      const r4 = records.get("s4_grep")!;
      expect(r4.json.state).toBe("completed");
      expect(r4.json.output_delta ?? "").not.toContain("\x1b");
      expect(r4.json.output_delta ?? "").toContain("src/foo.zig:12:match_alpha:rest");
      expect(r4.json.output_delta ?? "").toContain("src/bar.zig:34:match_beta");
      assertTraceEvent(r4.events, { mode: "clean", trunc: "false" }, "s4_grep", f.tracePath);

      // Scenario 5: single-line progress bars.
      for (const id of ["s5a_prog", "s5b_prog"] as const) {
        const r = records.get(id)!;
        const out = r.json.output_delta ?? "";
        expect(r.json.state, id).toBe("completed");
        expect(out, id).not.toContain("\x1b");
        expect(out, id).not.toContain("\r");
        expect(out, id).toContain("progress 500%");
        expect(out, id).toContain("done");
        expect(out, id).not.toContain("progress 1%");
        expect(out, id).not.toContain("progress 250%");
        expect(out, id).not.toContain("progress 499%");
        expect(out.split("\n").filter(Boolean).length, `${id}: ${JSON.stringify(out)}`).toBeLessThanOrEqual(2);
      }

      // Scenario 6: multi-line progress bar.
      const r6 = records.get("s6_multi")!;
      const r6Out = r6.json.output_delta ?? "";
      expect(r6.json.state).toBe("completed");
      expect(r6Out).not.toContain("\x1b");
      expect(r6Out).toContain("header");
      expect(r6Out).toContain("new1");
      expect(r6Out).toContain("new2");
      expect(r6Out).not.toContain("old1");
      expect(r6Out).not.toContain("old2");

      // Scenario 6b: CSI J progress bar.
      const r6b = records.get("s6b_csi_j")!;
      const r6bOut = r6b.json.output_delta ?? "";
      expect(r6b.json.state).toBe("completed");
      expect(r6bOut).not.toContain("\x1b");
      expect(r6bOut).toContain("new1\nnew2");
      expect(r6bOut).not.toContain("line1");
      expect(r6bOut).not.toContain("line2");
      assertTraceEvent(r6b.events, { mode: "clean", trunc: "false" }, "s6b_csi_j", f.tracePath);

      // Scenario 8a: old top (200 home-clears).
      const r8a = records.get("s8a_top")!;
      const r8aOut = r8a.json.output_delta ?? "";
      expect(r8a.json.state).toBe("completed");
      expect(r8aOut).not.toContain("\x1b");
      expect(r8aOut).toContain("frame 200");
      expect(r8aOut).not.toMatch(/\bframe 1\b/);
      expect(r8a.json.output_truncated).toBe(true);
      expect(typeof r8a.json.full_output_handle === "string" && r8a.json.full_output_handle.length > 0).toBe(true);
      assertTraceEvent(r8a.events, { mode: "screen", trunc: "true" }, "s8a_top", f.tracePath);

      // Scenario 8b: single home-clear stays clean.
      const r8b = records.get("s8b_single")!;
      const r8bOut = r8b.json.output_delta ?? "";
      expect(r8b.json.state).toBe("completed");
      expect(r8bOut).not.toContain("\x1b");
      expect(r8bOut).toContain("single_before");
      expect(r8bOut).toContain("single_after");
      expect(r8b.json.output_truncated).toBeFalsy();
      assertTraceEvent(r8b.events, { mode: "clean", trunc: "false" }, "s8b_single", f.tracePath);

      // Scenario 9: alt-screen enter+exit in one poll.
      const r9 = records.get("s9_alt_both")!;
      const r9Out = r9.json.output_delta ?? "";
      expect(r9.json.state).toBe("completed");
      expect(r9Out).not.toContain("\x1b");
      expect(r9Out).toContain("before");
      expect(r9Out).toContain("after");
      expect(r9Out).not.toContain("ALT_BODY");
      expect(r9.json.output_truncated).toBe(true);
      expect(typeof r9.json.full_output_handle === "string" && r9.json.full_output_handle.length > 0).toBe(true);
      assertTraceEvent(r9.events, { mode: "clean", trunc: "true" }, "s9_alt_both", f.tracePath);

      // Scenario 12: trace event integrity across all calls.
      const allEvents = assertValidTraceEvents(f.tracePath, "batch");
      expect(allEvents.filter((e) => Number(e.fields.raw) > 0).length).toBe(queue.length);
    } finally {
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("handles multi-poll less navigation and sticky alt-screen without ESC", async () => {
    const f = makeFixture("tty-preserve-less");
    try {
      const lines = Array.from({ length: 100 }, (_, i) => `L${String(i + 1).padStart(3, "0")}\n`).join("");
      writeFileSync(join(f.workspace, "lines.txt"), lines);

      const altScript = join(f.workspace, "alt_plain.py");
      const altReady1 = join(f.markers, "alt1.ready");
      const altReady2 = join(f.markers, "alt2.ready");
      writeFileSync(
        altScript,
        [
          "import os, pathlib, sys",
          DISABLE_ECHO_PY,
          "os.write(1, b'\\x1b[?1049h\\x1b[HALT_READY\\n')",
          "pathlib.Path(sys.argv[1]).write_text('1')",
          "sys.stdin.readline()",
          "os.write(1, b'PLAIN_KEY_OK\\n')",
          "pathlib.Path(sys.argv[2]).write_text('1')",
          "sys.stdin.readline()",
        ].join("\n") + "\n",
      );

      const altExitScript = join(f.workspace, "alt_exit.py");
      const altExitReady = join(f.markers, "alt_exit.ready");
      writeFileSync(
        altExitScript,
        [
          "import os, pathlib, sys",
          DISABLE_ECHO_PY,
          "os.write(1, b'\\x1b[?1049h\\x1b[HALT_ENTER\\n')",
          "pathlib.Path(sys.argv[1]).write_text('1')",
          "sys.stdin.readline()",
          "os.write(1, b'ROW1\\x1b[2J\\x1b[HF1\\x1b[2J\\x1b[HF2\\x1b[?1049lAFTER_EXIT\\n')",
        ].join("\n") + "\n",
      );

      let phase:
        | "less_start"
        | "less_wait_init"
        | "less_wait_50"
        | "less_wait_top"
        | "less_wait_quit"
        | "alt_wait_start"
        | "alt_wait_ready"
        | "alt_wait_idle"
        | "alt_wait_plain"
        | "alt_wait_quit"
        | "altx_wait_start"
        | "altx_wait_ready"
        | "altx_wait_exit"
        | "done" = "less_start";

      let seq = 0;
      let polls = 0;
      let pendingId = "";
      let traceCursor = 0;
      let lessSid = "";
      let altSid = "";
      let altExitSid = "";

      let lessInit: { json: ShellJson; events: TraceEvent[] } | undefined;
      let less50: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altIdle: { json: ShellJson; events: TraceEvent[] } | undefined;
      let lessTop: { json: ShellJson; events: TraceEvent[] } | undefined;
      let lessQuit: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altInit: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altPlain: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altQuit: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altExitInit: { json: ShellJson; events: TraceEvent[] } | undefined;
      let altExitDone: { json: ShellJson; events: TraceEvent[] } | undefined;
      const allPolls: ShellJson[] = [];

      const nextId = (prefix: string) => {
        seq += 1;
        pendingId = `${prefix}_${seq}`;
        return pendingId;
      };

      const takeResult = (byId: Map<string, GwResult>) => {
        const raw = byId.get(pendingId)!;
        const all = projectEvents(f.tracePath);
        const events = all.slice(traceCursor);
        traceCursor = all.length;
        const json = parseToolResultJson<ShellJson>(raw.outputText);
        allPolls.push(json);
        return { json, events };
      };

      await runAskSession(
        f,
        async (byId) => {
          if (phase === "less_start") {
            phase = "less_wait_init";
            polls = 0;
            return sseCalls([ttyRunCall(nextId("less_run"), "TERM=xterm-256color LESS= less -N lines.txt", 1_000)]);
          }

          if (phase === "less_wait_init") {
            const res = takeResult(byId);
            lessSid = res.json.session_id ?? lessSid;
            if ((res.json.output_delta ?? "").length === 0 && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("less_init_poll"), lessSid, { chars: "g", yieldMs: 200 })]);
            }
            lessInit = res;
            phase = "less_wait_50";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("less_50g"), lessSid, { chars: "50g", yieldMs: 300 })]);
          }

          if (phase === "less_wait_50") {
            const res = takeResult(byId);
            if (!(res.json.output_delta ?? "").includes("L050") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("less_50_poll"), lessSid, { chars: "50g", yieldMs: 200 })]);
            }
            less50 = res;
            phase = "less_wait_top";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("less_top"), lessSid, { chars: "g", yieldMs: 300 })]);
          }

          if (phase === "less_wait_top") {
            const res = takeResult(byId);
            if (!(res.json.output_delta ?? "").includes("L001") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("less_top_poll"), lessSid, { chars: "g", yieldMs: 200 })]);
            }
            lessTop = res;
            phase = "less_wait_quit";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("less_quit"), lessSid, { chars: "q", yieldMs: 2_000 })]);
          }

          if (phase === "less_wait_quit") {
            const res = takeResult(byId);
            if (res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("less_quit_poll"), lessSid, { yieldMs: 5_000 })]);
            }
            lessQuit = res;
            phase = "alt_wait_start";
            return sseCalls([ttyRunCall(nextId("alt_run"), `python3 ${altScript} ${altReady1} ${altReady2}`, 150)]);
          }

          if (phase === "alt_wait_start") {
            const res = takeResult(byId);
            altSid = res.json.session_id ?? altSid;
            await waitForPath(altReady1, TIMEOUT);
            if ((res.json.output_delta ?? "").includes("ALT_READY")) {
              altInit = res;
              phase = "alt_wait_idle";
              return sseCalls([ttyInteractCall(nextId("alt_idle"), altSid, { chars: "p", yieldMs: 0 })]);
            }
            phase = "alt_wait_ready";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("alt_poll1"), altSid, { chars: "p", yieldMs: 0 })]);
          }

          if (phase === "alt_wait_ready") {
            const res = takeResult(byId);
            if (!(res.json.output_delta ?? "").includes("ALT_READY") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("alt_poll1"), altSid, { chars: "p", yieldMs: 0 })]);
            }
            altInit = res;
            phase = "alt_wait_idle";
            return sseCalls([ttyInteractCall(nextId("alt_idle"), altSid, { chars: "p", yieldMs: 0 })]);
          }

          if (phase === "alt_wait_idle") {
            altIdle = takeResult(byId);
            phase = "alt_wait_plain";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("alt_key"), altSid, { chars: "k\n", yieldMs: 200 })]);
          }

          if (phase === "alt_wait_plain") {
            const res = takeResult(byId);
            await waitForPath(altReady2, TIMEOUT);
            if (
              !(res.json.output_delta ?? "").includes("PLAIN_KEY_OK") &&
              res.json.state === "running" &&
              polls < MAX_POLLS
            ) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("alt_poll2"), altSid, { chars: "p", yieldMs: 0 })]);
            }
            altPlain = res;
            phase = "alt_wait_quit";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("alt_quit"), altSid, { chars: "q\n", yieldMs: 2_000 })]);
          }

          if (phase === "alt_wait_quit") {
            const res = takeResult(byId);
            if (res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("alt_quit_poll"), altSid, { yieldMs: 5_000 })]);
            }
            altQuit = res;
            phase = "altx_wait_start";
            return sseCalls([ttyRunCall(nextId("altx_run"), `python3 ${altExitScript} ${altExitReady}`, 150)]);
          }

          if (phase === "altx_wait_start") {
            const res = takeResult(byId);
            altExitSid = res.json.session_id ?? altExitSid;
            await waitForPath(altExitReady, TIMEOUT);
            if ((res.json.output_delta ?? "").includes("ALT_ENTER")) {
              altExitInit = res;
              phase = "altx_wait_exit";
              polls = 0;
              return sseCalls([ttyInteractCall(nextId("altx_go"), altExitSid, { chars: "k\n", yieldMs: 2_000 })]);
            }
            phase = "altx_wait_ready";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("altx_poll1"), altExitSid, { chars: "p", yieldMs: 0 })]);
          }

          if (phase === "altx_wait_ready") {
            const res = takeResult(byId);
            if (!(res.json.output_delta ?? "").includes("ALT_ENTER") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("altx_poll1"), altExitSid, { chars: "p", yieldMs: 0 })]);
            }
            altExitInit = res;
            phase = "altx_wait_exit";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("altx_go"), altExitSid, { chars: "k\n", yieldMs: 2_000 })]);
          }

          if (phase === "altx_wait_exit") {
            const res = takeResult(byId);
            if (res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("altx_poll2"), altExitSid, { yieldMs: 5_000 })]);
            }
            altExitDone = res;
            phase = "done";
          }

          return fakeGatewayFinalText("LESS_DONE");
        },
        "less",
      );

      assertNoPollErrors(allPolls, "less");

      // Multi-poll less assertions.
      expect(lessInit?.json.state).toBe("running");
      expect(lessInit?.json.output_delta ?? "").toContain("L001");
      expect(lessInit?.json.output_delta ?? "").not.toContain("L080");
      expect(lessInit?.json.output_truncated).toBe(true);
      assertTraceEvent(lessInit!.events, { mode: "screen", trunc: "true" }, "less_init", f.tracePath);

      expect(less50?.json.state).toBe("running");
      expect(less50?.json.output_delta ?? "").toContain("L050");
      expect(less50?.json.output_delta ?? "").not.toContain("L001");
      assertTraceEvent(less50!.events, { mode: "screen", trunc: "true" }, "less_50g", f.tracePath);

      expect(lessTop?.json.state).toBe("running");
      expect(lessTop?.json.output_delta ?? "").toContain("L001");
      assertTraceEvent(lessTop!.events, { mode: "screen", trunc: "true" }, "less_top", f.tracePath);

      expect(lessQuit?.json.state).toBe("completed");
      expect(
        typeof lessQuit?.json.full_output_handle === "string" && lessQuit.json.full_output_handle.length > 0,
      ).toBe(true);

      // Sticky alt-screen without ESC on second poll (plus idle poll check).
      expect(altInit?.json.state).toBe("running");
      expect(altInit?.json.output_delta ?? "").toContain("ALT_READY");
      assertTraceEvent(altInit!.events, { mode: "screen", trunc: "true" }, "alt_init", f.tracePath);

      expect(altIdle?.json.state).toBe("running");
      expect(altIdle?.json.output_delta ?? "").toBe("");
      expect(altIdle?.json.output_truncated).toBeUndefined();

      expect(altPlain?.json.state).toBe("running");
      expect(altPlain?.json.output_delta ?? "").toContain("PLAIN_KEY_OK");
      expect(altPlain?.json.output_delta ?? "").toContain("ALT_READY");
      expect(altPlain?.json.output_truncated).toBe(true);
      assertTraceEvent(altPlain!.events, { mode: "screen", trunc: "true" }, "alt_plain", f.tracePath);
      expect(altQuit?.json.state).toBe("completed");

      // Cross-poll alt-screen exit drops pre-exit alt frames and clears.
      expect(altExitInit?.json.state).toBe("running");
      expect(altExitInit?.json.output_delta ?? "").toContain("ALT_ENTER");
      assertTraceEvent(altExitInit!.events, { mode: "screen", trunc: "true" }, "altx_init", f.tracePath);

      expect(altExitDone?.json.state).toBe("completed");
      const altExitOut = altExitDone?.json.output_delta ?? "";
      expect(altExitOut).toContain("AFTER_EXIT");
      expect(altExitOut).not.toContain("ROW1");
      expect(altExitOut).not.toContain("F1");
      expect(altExitOut).not.toContain("F2");
      expect(altExitDone?.json.output_truncated).toBe(true);
      expect(
        typeof altExitDone?.json.full_output_handle === "string" && altExitDone.json.full_output_handle.length > 0,
      ).toBe(true);
      assertTraceEvent(altExitDone!.events, { mode: "clean", trunc: "true" }, "altx_done", f.tracePath);

      assertValidTraceEvents(f.tracePath, "less");
    } finally {
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("omits duplicate viewport on stop and rewinds split ANSI escapes across polls", async () => {
    const f = makeFixture("tty-preserve-stop-split");
    try {
      // 10. Trap printing BYE after HELLO on stop.
      const stopScript = join(f.workspace, "trap_stop.py");
      const stopReady = join(f.markers, "stop.ready");
      writeFileSync(
        stopScript,
        [
          "import os, pathlib, signal, sys, time",
          DISABLE_ECHO_PY,
          "def on_sig(_sig, _frame):",
          "    os.write(1, b'\\x1b[31mBYE\\x1b[0m\\n')",
          "    os._exit(0)",
          "for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):",
          "    signal.signal(sig, on_sig)",
          "os.write(1, b'\\x1b[32mHELLO\\x1b[0m\\n')",
          "pathlib.Path(sys.argv[1]).write_text('1')",
          "for _ in range(300):",
          "    time.sleep(0.05)",
        ].join("\n") + "\n",
      );

      // 11. Split ANSI escape across two polls.
      const splitScript = join(f.workspace, "split_esc.py");
      const splitPart1 = join(f.markers, "part1");
      const splitGo = join(f.markers, "go");
      f.releases.push(splitGo);
      writeFileSync(
        splitScript,
        [
          "import os, pathlib, sys, time",
          DISABLE_ECHO_PY,
          "os.write(1, b'PRE1_\\x1b[3')",
          "pathlib.Path(sys.argv[1]).write_text('1')",
          "go = pathlib.Path(sys.argv[2])",
          "for _ in range(3000):",
          "    if go.exists():",
          "        break",
          "    time.sleep(0.01)",
          "os.write(1, b'2mSPLIT_OK\\x1b[0m\\n')",
        ].join("\n") + "\n",
      );

      let phase:
        | "stop_start"
        | "stop_wait_start"
        | "stop_wait_hello"
        | "stop_wait_done"
        | "split_wait_start"
        | "split_wait_part1"
        | "split_wait_part2"
        | "done" = "stop_start";

      let seq = 0;
      let polls = 0;
      let pendingId = "";
      let traceCursor = 0;
      let stopSid = "";
      let splitSid = "";
      let stopHelloBuf = "";
      let splitPart1Buf = "";
      let splitPart2Buf = "";

      let stopResult: { json: ShellJson; events: TraceEvent[] } | undefined;
      let splitFinal: ShellJson | undefined;
      const allPolls: ShellJson[] = [];

      const nextId = (prefix: string) => {
        seq += 1;
        pendingId = `${prefix}_${seq}`;
        return pendingId;
      };

      const takeResult = (byId: Map<string, GwResult>) => {
        const raw = byId.get(pendingId)!;
        const all = projectEvents(f.tracePath);
        const events = all.slice(traceCursor);
        traceCursor = all.length;
        const json = parseToolResultJson<ShellJson>(raw.outputText);
        allPolls.push(json);
        return { json, events };
      };

      await runAskSession(
        f,
        async (byId) => {
          if (phase === "stop_start") {
            phase = "stop_wait_start";
            return sseCalls([ttyRunCall(nextId("stop_run"), `python3 ${stopScript} ${stopReady}`, 150)]);
          }

          if (phase === "stop_wait_start") {
            const res = takeResult(byId);
            stopSid = res.json.session_id ?? stopSid;
            stopHelloBuf += res.json.output_delta ?? "";
            await waitForPath(stopReady, TIMEOUT);
            if (stopHelloBuf.includes("HELLO")) {
              phase = "stop_wait_done";
              return sseCalls([ttyStopCall(nextId("stop_call"), stopSid, false)]);
            }
            phase = "stop_wait_hello";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("stop_poll"), stopSid, { chars: "p", yieldMs: 0 })]);
          }

          if (phase === "stop_wait_hello") {
            const res = takeResult(byId);
            stopHelloBuf += res.json.output_delta ?? "";
            if (!stopHelloBuf.includes("HELLO") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("stop_poll"), stopSid, { chars: "p", yieldMs: 0 })]);
            }
            phase = "stop_wait_done";
            return sseCalls([ttyStopCall(nextId("stop_call"), stopSid, false)]);
          }

          if (phase === "stop_wait_done") {
            stopResult = takeResult(byId);
            phase = "split_wait_start";
            return sseCalls([ttyRunCall(nextId("split_run"), `python3 ${splitScript} ${splitPart1} ${splitGo}`, 0)]);
          }

          if (phase === "split_wait_start") {
            const res = takeResult(byId);
            splitSid = res.json.session_id ?? splitSid;
            splitPart1Buf += res.json.output_delta ?? "";
            await waitForPath(splitPart1, TIMEOUT);
            phase = "split_wait_part1";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("split_p1"), splitSid, { chars: "p", yieldMs: 0 })]);
          }

          if (phase === "split_wait_part1") {
            const res = takeResult(byId);
            splitPart1Buf += res.json.output_delta ?? "";
            if (!splitPart1Buf.includes("PRE1_") && res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("split_p1"), splitSid, { chars: "p", yieldMs: 0 })]);
            }
            writeFileSync(splitGo, "go\n");
            phase = "split_wait_part2";
            polls = 0;
            return sseCalls([ttyInteractCall(nextId("split_p2"), splitSid, { yieldMs: 5_000 })]);
          }

          if (phase === "split_wait_part2") {
            const res = takeResult(byId);
            splitPart2Buf += res.json.output_delta ?? "";
            if (res.json.state === "running" && polls < MAX_POLLS) {
              polls += 1;
              return sseCalls([ttyInteractCall(nextId("split_p2"), splitSid, { yieldMs: 5_000 })]);
            }
            splitFinal = res.json;
            phase = "done";
          }

          return fakeGatewayFinalText("STOP_SPLIT_DONE");
        },
        "stop-split",
      );

      assertNoPollErrors(allPolls, "stop-split");

      // Scenario 10 assertions.
      expect(stopHelloBuf).toContain("HELLO");
      expect(stopResult?.json.state, JSON.stringify(stopResult?.json)).toBe("stopped");
      const stopOut = stopResult?.json.output_delta ?? "";
      expect(stopOut).not.toContain("\x1b");
      expect(stopOut).toContain("BYE");
      expect(stopOut).not.toContain("HELLO");
      assertTraceEvent(stopResult!.events, { mode: "clean", trunc: "false" }, "stop_call", f.tracePath);

      // Scenario 11 assertions.
      expect(splitPart1Buf).toContain("PRE1_");
      expect(splitPart1Buf).not.toContain("\x1b");
      expect(splitPart1Buf).not.toContain("[3");
      expect(splitFinal?.state).toBe("completed");
      expect(splitPart2Buf).toContain("SPLIT_OK");
      expect(splitPart2Buf).not.toContain("2m");
      expect(splitPart2Buf).not.toContain("\x1b");

      assertValidTraceEvents(f.tracePath, "stop-split");
    } finally {
      cleanupFixture(f);
    }
  }, TIMEOUT);
});
