import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, renameSync, symlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import {
  assertEveryCallTraced,
  assertExecutionStartOverlap,
  assertSavedAndRequestCallIdsMatch,
  barrierShellCommand,
  cleanupParallelFixture,
  createParallelFixture,
  DEFAULT_TIMEOUT_MS,
  extractGatewayToolResults,
  fastShellCommand,
  formatTraceDiagnostic,
  fxTestEnv,
  gatedShellCommand,
  isSubagentRequest,
  killOwnedPids,
  lastUserText,
  markerTimesMs,
  maybeSaveScreen,
  measureSessionDiskBytes,
  MinimalAcpClient,
  parseTraceLog,
  readCountFile,
  readPidFile,
  readStderr,
  registerPidFile,
  releaseAllGates,
  runFxAsk,
  sampleRssKb,
  sseToolCalls,
  traceEventsNamed,
  traceLogsContaining,
  type GatewayHandle,
  type ParallelFixture,
} from "./deferred-shell-helpers";
import { processAlive } from "./process-alive";
import {
  commandReplays,
  endedLogLines,
  onlySessionId,
  rootSessionIds,
  savedSession,
  savedToolCallIds,
  savedToolResults,
  waitForRootTurnCommitted,
} from "./saved-sessions";
import {
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { expectCallDetails } from "./ask-tool-calls";
import { parseToolResultJson } from "./tool-result-json";

const tTui = test.skipIf(!tmuxAvailable());

async function startTui(
  fixture: ParallelFixture,
  gateway: GatewayHandle,
  envOverrides: Record<string, string | undefined> = {},
  cmd = shellQuote(FX_BIN),
): Promise<TmuxSession> {
  const session = await TmuxSession.create({
    cmd,
    cwd: fixture.workspace,
    width: 120,
    height: 40,
    isolated: true,
    remainOnExit: true,
    stderrPath: fixture.stderrPath,
    env: fxTestEnv(fixture, gateway, envOverrides),
  });
  await session.waitForComposer(DEFAULT_TIMEOUT_MS);
  return session;
}

describe("deferred shell execution", () => {
  test("T0: read_only parallel batch preserves exact call_id -> output in gateway, saved v2, and trace", async () => {
    const fixture = createParallelFixture("t0");
    writeFileSync(join(fixture.workspace, "alpha.txt"), "TOKEN_ALPHA_111\n");
    writeFileSync(join(fixture.workspace, "beta.txt"), "TOKEN_BETA_222\n");
    writeFileSync(join(fixture.workspace, "gamma.txt"), "TOKEN_GAMMA_333\n");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "r_alpha", name: "read_file", input: { path: "alpha.txt" } },
        { id: "r_beta", name: "read_file", input: { path: "beta.txt" } },
        { id: "r_gamma", name: "read_file", input: { path: "gamma.txt" } },
      ]),
      fakeGatewayFinalText("T0_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Read three files."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      expect(json.reply ?? json.text ?? res.stdout).toContain("T0_DONE");
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "r_alpha", toolName: "read_file", outputIncludes: "TOKEN_ALPHA_111" },
          { id: "r_beta", toolName: "read_file", outputIncludes: "TOKEN_BETA_222" },
          { id: "r_gamma", toolName: "read_file", outputIncludes: "TOKEN_GAMMA_333" },
        ],
        label: "T0",
      });
      const events = parseTraceLog(fixture.tracePath);
      const starts = traceEventsNamed(events, "parallel_tool_group_start");
      expect(starts.some((e) => e.fields.kind === "read_only" && e.fields.count === "3"), formatTraceDiagnostic(fixture.tracePath)).toBe(true);
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T_toolbox: toolbox call preserves toolName === 'toolbox' in gateway and saved v2", async () => {
    const fixture = createParallelFixture("t-toolbox");
    const skillDir = join(fixture.home, ".fx", "skills", "demo-check");
    mkdirSync(skillDir, { recursive: true });
    writeFileSync(
      join(skillDir, "SKILL.md"),
      "---\nname: demo-check\ndescription: Minimal fixture skill for toolbox verification.\n---\n\n# demo-check\n\nTOOLBOX_FIXTURE_BODY\n",
    );
    const gw = startFakeGateway([
      fakeGatewayToolCall("tb_1", "toolbox", { open: "demo-check" }),
      fakeGatewayFinalText("T_TOOLBOX_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Inspect demo-check skill."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [{ id: "tb_1", toolName: "toolbox", outputIncludes: "TOOLBOX_FIXTURE_BODY", expectSuccess: true }],
        label: "T_toolbox",
      });
      assertEveryCallTraced(fixture.tracePath, ["tb_1"], { label: "T_toolbox" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T_steer_reject: shell rejects unknown steer_yield_immediate JSON field", async () => {
    const fixture = createParallelFixture("t-steer-reject");
    const gw = startFakeGateway([
      fakeGatewayToolCall("sh_bad_field", "shell", {
        action: "run",
        command: fastShellCommand(fixture, "never", "SHOULD_NOT_RUN"),
        steer_yield_immediate: true,
      }),
      fakeGatewayFinalText("T_REJECT_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Run with invalid field."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [{ id: "sh_bad_field", toolName: "shell" }],
        label: "T_steer_reject",
      });
      expect(gwMap.get("sh_bad_field")!.outputText).toMatch(/steer_yield_immediate|unknown|invalid_shell_request/i);
      expect(readCountFile(fixture, "never")).toBe(0);
      assertEveryCallTraced(fixture.tracePath, ["sh_bad_field"], { label: "T_steer_reject" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T1a: 3 commands overlap in time (TUI, barrier clock + trace)", async () => {
    const fixture = createParallelFixture("t1a");
    const peers = ["s1", "s2", "s3"];
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "c_s1", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s1", peers, "TOK_S1") } },
          { id: "c_s2", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s2", peers, "TOK_S2") } },
          { id: "c_s3", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s3", peers, "TOK_S3") } },
        ],
        "Running 3 commands.",
      ),
      fakeGatewayFinalText("T1A_DONE"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw);
      await session.sendText("Run 3 shells.");
      await session.waitForReplyAndTurnEnd("T1A_DONE", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T1a_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).not.toMatch(/not executed/i);
      expect(readStderr(fixture)).toBe("");

      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "c_s1", toolName: "shell", outputIncludes: "TOK_S1" },
          { id: "c_s2", toolName: "shell", outputIncludes: "TOK_S2" },
          { id: "c_s3", toolName: "shell", outputIncludes: "TOK_S3" },
        ],
        label: "T1a",
      });
      for (const n of peers) {
        expect(readCountFile(fixture, n)).toBe(1);
        expect(existsSync(join(fixture.markers, `${n}.barrier_ok`)), `${n} missed barrier`).toBe(true);
      }
      expect(gw.classifierRequests.length).toBe(3);

      const times = peers.map((n) => markerTimesMs(fixture, n));
      const maxStart = Math.max(...times.map((t) => t.startMs!));
      const minEnd = Math.min(...times.map((t) => t.endMs!));
      // Use `<=` because a peer exiting on barrier iteration 0 can share the same coarse Linux mtime tick.
      expect(maxStart, `expected clock overlap: ${JSON.stringify(times)}`).toBeLessThanOrEqual(minEnd);

      const events = assertEveryCallTraced(fixture.tracePath, ["c_s1", "c_s2", "c_s3"], { label: "T1a" });
      assertExecutionStartOverlap(events, ["c_s1", "c_s2", "c_s3"], ["c_s1", "c_s2", "c_s3"], fixture.tracePath, "T1a");
    } finally {
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  test("T1b: 3 commands overlap in time (fx ask --json, barrier clock + trace)", async () => {
    const fixture = createParallelFixture("t1b");
    const peers = ["s1", "s2", "s3"];
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "a_s1", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s1", peers, "ASK_S1") } },
        { id: "a_s2", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s2", peers, "ASK_S2") } },
        { id: "a_s3", name: "shell", input: { action: "run", command: barrierShellCommand(fixture, "s3", peers, "ASK_S3") } },
      ]),
      fakeGatewayFinalText("T1B_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Run 3 shells."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      expect(res.stderr).not.toMatch(/panic|SIGABRT|segmentation|fatal/i);
      const json = JSON.parse(res.stdout);
      const toolCalls = json.tool_calls ?? [];
      expect(toolCalls.length).toBe(3);
      for (const tc of toolCalls) expectCallDetails(tc);

      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "a_s1", toolName: "shell", outputIncludes: "ASK_S1" },
          { id: "a_s2", toolName: "shell", outputIncludes: "ASK_S2" },
          { id: "a_s3", toolName: "shell", outputIncludes: "ASK_S3" },
        ],
        label: "T1b",
      });

      for (const n of peers) {
        expect(existsSync(join(fixture.markers, `${n}.barrier_ok`)), `${n} missed barrier`).toBe(true);
      }

      const times = peers.map((n) => markerTimesMs(fixture, n));
      const maxStart = Math.max(...times.map((t) => t.startMs!));
      const minEnd = Math.min(...times.map((t) => t.endMs!));
      // Use `<=` because a peer exiting on barrier iteration 0 can share the same coarse Linux mtime tick.
      expect(maxStart, `expected clock overlap: ${JSON.stringify(times)}`).toBeLessThanOrEqual(minEnd);

      const events = assertEveryCallTraced(fixture.tracePath, ["a_s1", "a_s2", "a_s3"], { label: "T1b" });
      assertExecutionStartOverlap(events, ["a_s1", "a_s2", "a_s3"], ["a_s1", "a_s2", "a_s3"], fixture.tracePath, "T1b");
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T2a: steer while 3 commands run yields all without Not executed", async () => {
    const fixture = createParallelFixture("t2a");
    const g1 = gatedShellCommand(fixture, "s1", "rel", "T2A_S1");
    const g2 = gatedShellCommand(fixture, "s2", "rel", "T2A_S2");
    const c3 = fastShellCommand(fixture, "s3", "T2A_S3");
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "st_1", name: "shell", input: { action: "run", command: g1.command, yield_time_ms: 30_000 } },
          { id: "st_2", name: "shell", input: { action: "run", command: g2.command, yield_time_ms: 30_000 } },
          { id: "st_3", name: "shell", input: { action: "run", command: c3, yield_time_ms: 30_000 } },
        ],
        "Starting 3 shells.",
      ),
      fakeGatewayFinalText("T2A_STEER_ACK"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await session.sendText("Start 3 shells.");
      await waitForPath(join(fixture.markers, "s1.ready"), DEFAULT_TIMEOUT_MS);
      const s3DoneBeforeSteer = await waitForCondition(() => existsSync(join(fixture.markers, "s3.end")), 2_000);
      const beforeSteerPane = s3DoneBeforeSteer
        ? await session.waitForPane((p) => p.includes("└ Ran "), DEFAULT_TIMEOUT_MS)
        : await session.waitForPane((p) => p.includes("Running") || p.includes("Writing"), DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T2a_before_steer", session);
      if (s3DoneBeforeSteer) {
        expect(beforeSteerPane).toContain("└ Ran ");
        expect(beforeSteerPane).not.toContain("└ Running ");
      }
      await session.sendText("status?");
      await session.waitForReplyAndTurnEnd("T2A_STEER_ACK", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T2a_after_steer", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      releaseAllGates(fixture);
      expect(readStderr(fixture)).toBe("");

      const req2 = gw.requests[1]!.body;
      expect(req2).toContain("<user_steering>");
      expect(req2).toContain("status?");
      const pane = await session.capturePane();
      expect(pane).not.toMatch(/not executed/i);
      expect(req2).not.toMatch(/not executed/i);

      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: req2,
        expected: [
          { id: "st_1", toolName: "shell" },
          { id: "st_2", toolName: "shell" },
          { id: "st_3", toolName: "shell" },
        ],
        forbidNotExecuted: true,
        label: "T2a",
      });
      for (const id of ["st_1", "st_2"]) {
        const payload = parseToolResultJson(gwMap.get(id)!.rawOutput);
        expect(payload.state).toBe("running");
        expect(typeof payload.session_id).toBe("string");
        expect(typeof payload.steering_notice).toBe("string");
      }
      const p3 = parseToolResultJson(gwMap.get("st_3")!.rawOutput);
      expect(["completed", "running"]).toContain(p3.state);
      if (p3.state === "running") {
        expect(typeof p3.session_id).toBe("string");
        expect(typeof p3.steering_notice).toBe("string");
      } else {
        expect(p3.output_delta).toContain("T2A_S3");
      }
      for (const n of ["s1", "s2", "s3"]) expect(readCountFile(fixture, n), `count for ${n}`).toBe(1);

      const events = assertEveryCallTraced(fixture.tracePath, ["st_1", "st_2", "st_3"], { label: "T2a" });
      assertExecutionStartOverlap(events, ["st_1", "st_2", "st_3"], ["st_1", "st_2"], fixture.tracePath, "T2a");
      expect(traceEventsNamed(events, "steering_tool_yield_requested").length).toBeGreaterThanOrEqual(1);
      const deferred = traceEventsNamed(events, "execution_result").filter(
        (e) => e.fields.result_kind === "steering_yield_deferred",
      );
      expect(deferred.length, formatTraceDiagnostic(fixture.tracePath)).toBe(0);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T2b: steer with 20 calls (>16 cap) stays within 16 active slots and leaves 0 Not executed", async () => {
    const fixture = createParallelFixture("t2b");
    const calls = Array.from({ length: 20 }, (_, i) => {
      const n = `c${String(i + 1).padStart(2, "0")}`;
      const g = gatedShellCommand(fixture, n, "rel20", `TOK_${n}`, 300);
      return { id: n, name: "shell", input: { action: "run", command: g.command, yield_time_ms: 30_000 } };
    });
    const gw = startFakeGateway([
      sseToolCalls(calls, "Running 20 shells."),
      fakeGatewayFinalText("T2B_STEER_ACK"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_TEST_STEER_YIELD_GRACE_MS: "150",
      });
      await session.sendText("Run 20 shells.");
      await waitForPath(join(fixture.markers, "c01.ready"), DEFAULT_TIMEOUT_MS);
      await session.sendText("status?");
      await session.waitForReplyAndTurnEnd("T2B_STEER_ACK", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T2b_after_steer", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      releaseAllGates(fixture);
      const startedExited = await waitForCondition(
        () =>
          calls.every(
            (c) => !existsSync(join(fixture.markers, `${c.id}.pid`)) || existsSync(join(fixture.markers, `${c.id}.end`)),
          ),
        10_000,
      );
      expect(startedExited, "started shells did not exit after gate release").toBe(true);
      expect(readStderr(fixture)).toBe("");

      const req2 = gw.requests[1]!.body;
      expect(req2).toContain("<user_steering>");
      expect(req2).toContain("status?");
      const pane = await session.captureFullScrollback();
      expect(pane).not.toMatch(/not executed/i);
      expect(req2).not.toMatch(/not executed/i);

      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: req2,
        expected: calls.map((c) => ({ id: c.id, toolName: "shell" })),
        forbidNotExecuted: true,
        label: "T2b",
      });
      let runningCount = 0;
      for (const c of calls) {
        const p = parseToolResultJson(gwMap.get(c.id)!.rawOutput);
        expect(["running", "completed"]).toContain(p.state);
        if (p.state === "running") {
          runningCount += 1;
          expect(typeof p.session_id).toBe("string");
          expect(typeof p.steering_notice).toBe("string");
        }
        expect(readCountFile(fixture, c.id), `count for ${c.id}`).toBe(1);
      }
      expect(runningCount, "expected at least one shell running after steer").toBeGreaterThanOrEqual(1);

      const events = assertEveryCallTraced(fixture.tracePath, calls.map((c) => c.id), { label: "T2b" });
      expect(traceEventsNamed(events, "steering_tool_yield_requested").length).toBeGreaterThanOrEqual(1);
      const ids = calls.map((c) => c.id);
      assertExecutionStartOverlap(events, ids.slice(0, 16), ids.slice(0, 16), fixture.tracePath, "T2b_window16");
      const firstResultIdx = Math.min(
        ...ids.slice(0, 16).map((id) => events.findIndex((e) => e.event === "execution_result" && e.fields.call_id === id)),
      );
      const firstOverflowStartIdx = Math.min(
        ...ids.slice(16).map((id) => events.findIndex((e) => e.event === "execution_start" && e.fields.call_id === id)),
      );
      expect(
        firstOverflowStartIdx,
        `T2b: expected #17..#20 start (${firstOverflowStartIdx}) after first #1..#16 result (${firstResultIdx})\n${formatTraceDiagnostic(fixture.tracePath)}`,
      ).toBeGreaterThan(firstResultIdx);
      const deferred = traceEventsNamed(events, "execution_result").filter(
        (e) => e.fields.result_kind === "steering_yield_deferred",
      );
      expect(deferred.length).toBe(0);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 45_000);

  test("T3a: edit and test in two steps sees edited file", async () => {
    const fixture = createParallelFixture("t3a");
    writeFileSync(join(fixture.workspace, "val.txt"), "BEFORE_VAL\n");
    const gw = startFakeGateway([
      fakeGatewayToolCall("e1", "edit_file", { path: "val.txt", old_string: "BEFORE_VAL", new_string: "AFTER_VAL" }),
      fakeGatewayToolCall("sh1", "shell", { action: "run", command: "cat val.txt" }),
      fakeGatewayFinalText("T3A_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Edit then test."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[2]!.body,
        expected: [
          { id: "e1", toolName: "edit_file", outputIncludes: "edited val.txt" },
          { id: "sh1", toolName: "shell", outputIncludes: "AFTER_VAL" },
        ],
        label: "T3a",
      });
      const steps = traceEventsNamed(parseTraceLog(fixture.tracePath), "step_begin").map((e) => e.fields.step_id);
      expect(steps).toContain("1");
      expect(steps).toContain("2");
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T3c: ordered shell commands chained with && execute sequentially", async () => {
    const fixture = createParallelFixture("t3c");
    const gw = startFakeGateway([
      fakeGatewayToolCall("ch1", "shell", { action: "run", command: "echo CHAIN_V1 > f.txt && cat f.txt" }),
      fakeGatewayFinalText("T3C_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Chain command."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [{ id: "ch1", toolName: "shell", outputIncludes: "CHAIN_V1" }],
        label: "T3c",
      });
      assertEveryCallTraced(fixture.tracePath, ["ch1"], { label: "T3c" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T4a: two chained edits of one file serialize cleanly and render Edited + diff", async () => {
    const fixture = createParallelFixture("t4a");
    writeFileSync(join(fixture.workspace, "target.txt"), "head\nLINE_A\ntail\n");
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "ed_1", name: "edit_file", input: { path: "target.txt", old_string: "LINE_A", new_string: "MID_LINE" } },
          { id: "ed_2", name: "edit_file", input: { path: "target.txt", old_string: "MID_LINE", new_string: "FINAL_LINE" } },
        ],
        "Applying two chained edits.",
      ),
      fakeGatewayFinalText("T4A_DONE"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw);
      await session.sendText("Edit target.txt twice.");
      await session.waitForReplyAndTurnEnd("T4A_DONE", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T4a_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      expect(readFileSync(join(fixture.workspace, "target.txt"), "utf8")).toBe("head\nFINAL_LINE\ntail\n");
      const pane = await session.capturePane();
      expect(pane).toContain("Edited");
      expect(pane).toContain("1 file changed");
      expect(pane).not.toMatch(/not executed/i);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "ed_1", toolName: "edit_file", outputIncludes: "edited target.txt", expectSuccess: true },
          { id: "ed_2", toolName: "edit_file", outputIncludes: "edited target.txt", expectSuccess: true },
        ],
        label: "T4a",
      });
      const events = assertEveryCallTraced(fixture.tracePath, ["ed_1", "ed_2"], { label: "T4a" });
      const ed1Done = events.findIndex((e) => e.event === "execution_result" && e.fields.call_id === "ed_1");
      const ed2Start = events.findIndex((e) => e.event === "execution_start" && e.fields.call_id === "ed_2");
      expect(ed1Done).toBeGreaterThanOrEqual(0);
      expect(ed2Start).toBeGreaterThan(ed1Done);
    } finally {
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  });

  test("T4b_correctness: two edits of different files both update with 0 not executed", async () => {
    const fixture = createParallelFixture("t4bc");
    writeFileSync(join(fixture.workspace, "left.txt"), "LEFT_OLD\n");
    writeFileSync(join(fixture.workspace, "right.txt"), "RIGHT_OLD\n");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "ed_l", name: "edit_file", input: { path: "left.txt", old_string: "LEFT_OLD", new_string: "LEFT_NEW" } },
        { id: "ed_r", name: "edit_file", input: { path: "right.txt", old_string: "RIGHT_OLD", new_string: "RIGHT_NEW" } },
      ]),
      fakeGatewayFinalText("T4BC_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Edit two files."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      expect(readFileSync(join(fixture.workspace, "left.txt"), "utf8")).toBe("LEFT_NEW\n");
      expect(readFileSync(join(fixture.workspace, "right.txt"), "utf8")).toBe("RIGHT_NEW\n");
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "ed_l", toolName: "edit_file", outputIncludes: "edited left.txt", expectSuccess: true },
          { id: "ed_r", toolName: "edit_file", outputIncludes: "edited right.txt", expectSuccess: true },
        ],
        label: "T4b_correctness",
      });
      assertEveryCallTraced(fixture.tracePath, ["ed_l", "ed_r"], { label: "T4b_correctness" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T4c: write then edit (existing + absent file) and two writes in missing parent dir", async () => {
    const fixture = createParallelFixture("t4c");
    writeFileSync(join(fixture.workspace, "x.txt"), "init\n");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "w_exist", name: "write_file", input: { path: "x.txt", content: "hello\n" } },
        { id: "e_exist", name: "edit_file", input: { path: "x.txt", old_string: "hello", new_string: "world" } },
        { id: "w_new", name: "write_file", input: { path: "new.txt", content: "hello\n" } },
        { id: "e_new", name: "edit_file", input: { path: "new.txt", old_string: "hello", new_string: "world" } },
        { id: "w_da", name: "write_file", input: { path: "d/a.txt", content: "A\n" } },
        { id: "w_db", name: "write_file", input: { path: "d/b.txt", content: "B\n" } },
      ]),
      fakeGatewayFinalText("T4C_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Write and edit files."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      expect(readFileSync(join(fixture.workspace, "x.txt"), "utf8")).toBe("world\n");
      expect(readFileSync(join(fixture.workspace, "new.txt"), "utf8")).toBe("hello\n");
      expect(readFileSync(join(fixture.workspace, "d/a.txt"), "utf8")).toBe("A\n");
      expect(readFileSync(join(fixture.workspace, "d/b.txt"), "utf8")).toBe("B\n");
      // Documented pre-existing behavior (tool_preparation.zig:228-240): edit_file on absent file fails upfront.
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "w_exist", toolName: "write_file" },
          { id: "e_exist", toolName: "edit_file", outputIncludes: "edited x.txt" },
          { id: "w_new", toolName: "write_file" },
          { id: "e_new", toolName: "edit_file", outputIncludes: "file_not_found" },
          { id: "w_da", toolName: "write_file" },
          { id: "w_db", toolName: "write_file", expectSuccess: true },
        ],
        label: "T4c",
      });
      assertEveryCallTraced(fixture.tracePath, ["w_exist", "e_exist", "w_new", "e_new", "w_da", "w_db"], { label: "T4c" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T5a: one command fails (exit 1) while siblings complete", async () => {
    const fixture = createParallelFixture("t5a");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "f_fail", name: "shell", input: { action: "run", command: "echo BOOM_1; exit 1" } },
        { id: "f_ok1", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "ok1", "SIB_OK1") } },
        { id: "f_ok2", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "ok2", "SIB_OK2") } },
      ]),
      fakeGatewayFinalText("T5A_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Run 3 with 1 failure."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "f_fail", toolName: "shell", outputIncludes: "BOOM_1" },
          { id: "f_ok1", toolName: "shell", outputIncludes: "SIB_OK1" },
          { id: "f_ok2", toolName: "shell", outputIncludes: "SIB_OK2" },
        ],
        label: "T5a",
      });
      expect(parseToolResultJson(gwMap.get("f_fail")!.rawOutput).exit_code).toBe(1);
      expect(parseToolResultJson(gwMap.get("f_ok1")!.rawOutput).exit_code).toBe(0);
      expect(parseToolResultJson(gwMap.get("f_ok2")!.rawOutput).exit_code).toBe(0);
      assertEveryCallTraced(fixture.tracePath, ["f_fail", "f_ok1", "f_ok2"], { label: "T5a" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T5b: yield_time_ms=0 detaches cleanly, and interact does not replay delivered output_delta", async () => {
    const fixture = createParallelFixture("t5b");
    const g = gatedShellCommand(fixture, "hold", "rel_hold", "HELD_END");
    const relChunk = join(fixture.markers, "rel_chunk");
    fixture.releaseFiles.push(relChunk);
    registerPidFile(fixture, "chunk");
    const chunkCmd =
      `printf %s $$ > .m/chunk.pid; echo CHUNK_ONE_UNIQUE; : > .m/chunk1.ready; ` +
      `i=0; while [ $i -lt 200 ] && [ ! -f .m/rel_chunk ]; do sleep 0.05; i=$((i+1)); done; ` +
      `echo CHUNK_TWO_UNIQUE; : > .m/chunk.end`;
    writeFileSync(join(fixture.workspace, "pad.txt"), "PAD\n");

    let step = 0;
    const gw = startDynamicFakeGateway((raw) => {
      step += 1;
      if (step === 1) {
        return sseToolCalls([
          { id: "y_hold", name: "shell", input: { action: "run", command: g.command, yield_time_ms: 0 } },
          { id: "y_fast", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "yfast", "YFAST_OK") } },
        ]);
      }
      if (step === 2) {
        // With a trailing sibling, yield_time_ms is not floored to 10s
        return sseToolCalls([
          { id: "y_chunk", name: "shell", input: { action: "run", command: chunkCmd, yield_time_ms: 250 } },
          { id: "y_pad", name: "read_file", input: { path: "pad.txt" } },
        ]);
      }
      if (step === 3) {
        const res = extractGatewayToolResults(raw).find((r) => r.toolCallId === "y_chunk")!;
        const sid = parseToolResultJson(res.rawOutput).session_id as string;
        writeFileSync(relChunk, "go\n");
        return fakeGatewayToolCall("y_interact", "shell", { action: "interact", session_id: sid, yield_time_ms: 30_000 });
      }
      return fakeGatewayFinalText("T5B_DONE");
    });
    try {
      const res = await runFxAsk(["--json", "Test yield and interact."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const r1 = extractGatewayToolResults(gw.requests[1]!.body);
      const holdP = parseToolResultJson(r1.find((r) => r.toolCallId === "y_hold")!.rawOutput);
      expect(holdP.state).toBe("running");
      expect(typeof holdP.session_id).toBe("string");
      expect(r1.find((r) => r.toolCallId === "y_fast")!.outputText).toContain("YFAST_OK");

      const r2 = extractGatewayToolResults(gw.requests[2]!.body);
      const chunkP = parseToolResultJson(r2.find((r) => r.toolCallId === "y_chunk")!.rawOutput);
      expect(chunkP.state).toBe("running");
      expect(chunkP.output_delta).toContain("CHUNK_ONE_UNIQUE");

      const r3 = extractGatewayToolResults(gw.requests[3]!.body);
      const interP = parseToolResultJson(r3.find((r) => r.toolCallId === "y_interact")!.rawOutput);
      expect(interP.state).toBe("completed");
      expect(interP.output_delta).toContain("CHUNK_TWO_UNIQUE");
      expect(interP.output_delta).not.toContain("CHUNK_ONE_UNIQUE");
      const json = JSON.parse(res.stdout);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[3]!.body,
        expected: [
          { id: "y_hold", toolName: "shell", outputIncludes: "session_id" },
          { id: "y_fast", toolName: "shell", outputIncludes: "YFAST_OK" },
          { id: "y_chunk", toolName: "shell", outputIncludes: "CHUNK_ONE_UNIQUE" },
          { id: "y_pad", toolName: "read_file", outputIncludes: "PAD" },
          { id: "y_interact", toolName: "shell", outputIncludes: "CHUNK_TWO_UNIQUE" },
        ],
        label: "T5b",
      });
      assertEveryCallTraced(fixture.tracePath, ["y_hold", "y_fast", "y_chunk", "y_pad", "y_interact"], { label: "T5b" });
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T5c: one command hits timeout_ms, terminates child PID, while sibling succeeds", async () => {
    const fixture = createParallelFixture("t5c");
    registerPidFile(fixture, "to");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "to_slow", name: "shell", input: { action: "run", command: "printf %s $$ > .m/to.pid; exec sleep 10", timeout_ms: 300 } },
        { id: "to_fast", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "tofast", "TOFAST_OK") } },
      ]),
      fakeGatewayFinalText("T5C_DONE"),
    ]);
    try {
      const res = await runFxAsk(["--json", "Timeout one shell."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      const json = JSON.parse(res.stdout);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "to_slow", toolName: "shell" },
          { id: "to_fast", toolName: "shell", outputIncludes: "TOFAST_OK" },
        ],
        label: "T5c",
      });
      expect(gwMap.get("to_slow")!.outputText).toMatch(/timed_out|timed out|timeout/i);
      const pid = readPidFile(join(fixture.markers, "to.pid"));
      expect(pid, "to_slow must have recorded its child PID").not.toBeNull();
      const dead = await waitForCondition(() => !processAlive(pid!), 5_000);
      expect(dead, `timed-out PID ${pid} still alive`).toBe(true);
      assertEveryCallTraced(fixture.tracePath, ["to_slow", "to_fast"], { label: "T5c" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T6a: Esc during active turn cancels cleanly, kills child PIDs, and logs trace", async () => {
    const fixture = createParallelFixture("t6a");
    const g = gatedShellCommand(fixture, "esc1", "rel_esc", "ESC_NEVER", 400);
    const gw = startFakeGateway([
      fakeGatewayToolCall("esc_sh", "shell", { action: "run", command: g.command, yield_time_ms: 30_000 }),
      fakeGatewayFinalText("UNEXPECTED"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw);
      await session.sendText("Start gated shell.");
      await waitForPath(join(fixture.markers, "esc1.ready"), DEFAULT_TIMEOUT_MS);
      const pid = readPidFile(join(fixture.markers, "esc1.pid"))!;
      expect(processAlive(pid)).toBe(true);
      await session.sendInterruptEscapePair(DEFAULT_TIMEOUT_MS);
      await session.waitForPane((p) => p.includes("Cancelled"), DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T6a_after_esc", session);
      const dead = await waitForCondition(() => !processAlive(pid), 5_000);
      expect(dead, `Esc left child PID ${pid} alive`).toBe(true);

      const events = parseTraceLog(fixture.tracePath);
      expect(traceEventsNamed(events, "cancel_requested").length).toBeGreaterThanOrEqual(1);
      expect(
        traceEventsNamed(events, "finish_event_emitted").some((e) => e.fields.outcome_kind === "interrupted"),
        formatTraceDiagnostic(fixture.tracePath),
      ).toBe(true);
      const detachedStops = traceLogsContaining(events, "steering-detached command stops done");
      expect(detachedStops.length, formatTraceDiagnostic(fixture.tracePath)).toBeGreaterThanOrEqual(1);
      expect(detachedStops.some((e) => /count=\d+/.test(e.message)), formatTraceDiagnostic(fixture.tracePath)).toBe(true);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T6a_steer_esc: double-Esc while steered turn streams stops steering-detached command (count=1)", async () => {
    const fixture = createParallelFixture("t6a-se");
    const g = gatedShellCommand(fixture, "se1", "rel_se", "SE_NEVER", 400);
    const held = heldFakeGatewayFinalText();
    const gw = startFakeGateway([
      fakeGatewayToolCall("se_sh", "shell", { action: "run", command: g.command, yield_time_ms: 30_000 }),
      () => held.response,
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await session.sendText("Start steered shell.");
      await waitForPath(join(fixture.markers, "se1.ready"), DEFAULT_TIMEOUT_MS);
      const pid = readPidFile(join(fixture.markers, "se1.pid"))!;
      await session.sendText("status?");
      const gotReq2 = await waitForCondition(() => gw.requests.length >= 2, DEFAULT_TIMEOUT_MS);
      expect(gotReq2, "REQ#2 carrying steer did not arrive").toBe(true);
      expect(processAlive(pid), "detached shell should still run while steered reply streams").toBe(true);
      await session.sendInterruptEscapePair(DEFAULT_TIMEOUT_MS);
      await session.waitForPane((p) => p.includes("Cancelled"), DEFAULT_TIMEOUT_MS);
      const dead = await waitForCondition(() => !processAlive(pid), 5_000);
      expect(dead, `Esc left steering-detached PID ${pid} alive`).toBe(true);
      const events = parseTraceLog(fixture.tracePath);
      const detachedStops = traceLogsContaining(events, "steering-detached command stops done");
      expect(
        detachedStops.some((e) => e.fields.count === "1"),
        formatTraceDiagnostic(fixture.tracePath),
      ).toBe(true);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T6b: /clear and Ctrl+D with backgrounded command match baseline behavior", async () => {
    const fixture = createParallelFixture("t6b");
    const g = gatedShellCommand(fixture, "cl1", "rel_cl", "CL_NEVER", 400);
    const gw = startFakeGateway([
      fakeGatewayToolCall("cl_sh", "shell", { action: "run", command: g.command, yield_time_ms: 30_000 }),
      fakeGatewayFinalText("T6B_STEER_ACK"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await session.sendText("Start background shell.");
      await waitForPath(join(fixture.markers, "cl1.ready"), DEFAULT_TIMEOUT_MS);
      const pid = readPidFile(join(fixture.markers, "cl1.pid"))!;
      await session.sendText("status?");
      await session.waitForReplyAndTurnEnd("T6B_STEER_ACK", DEFAULT_TIMEOUT_MS);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: gw.requests[1]!.body,
        expected: [{ id: "cl_sh", toolName: "shell", outputIncludes: "session_id" }],
        label: "T6b",
      });
      const eventsBeforeClear = assertEveryCallTraced(fixture.tracePath, ["cl_sh"], { label: "T6b" });
      expect(traceEventsNamed(eventsBeforeClear, "steering_tool_yield_requested").length).toBeGreaterThanOrEqual(1);
      const aliveBeforeClear = processAlive(pid);
      expect(aliveBeforeClear).toBe(true);

      await session.sendText("/clear");
      await session.waitForPane(
        (p) => p.includes("Run /help for commands") && !p.includes("T6B_STEER_ACK"),
        DEFAULT_TIMEOUT_MS,
      );
      await session.waitForComposer(DEFAULT_TIMEOUT_MS);
      const aliveAfterClear = processAlive(pid);
      await maybeSaveScreen("T6b_after_clear", session);
      console.log(`[T6b_METRICS] aliveBeforeClear=${aliveBeforeClear} aliveAfterClear=${aliveAfterClear}`);
      expect(aliveAfterClear, "baseline /clear preserves backgrounded managed execution").toBe(true);
      expect(session.isPaneAlive()).toBe(true);

      await session.sendKeys("C-d");
      const exited = await waitForCondition(() => !session!.isPaneAlive(), 10_000);
      expect(exited, "fx pane did not exit after Ctrl+D").toBe(true);
      expect(session.paneStatus().status).toBe(0);
      expect(readStderr(fixture)).toBe("");
      const deadAfterExit = await waitForCondition(() => !processAlive(pid), 5_000);
      expect(deadAfterExit, `Ctrl+D left child PID ${pid} alive`).toBe(true);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T6c: kill -9 while command runs and resume does not duplicate execution", async () => {
    const fixture = createParallelFixture("t6c");
    const g = gatedShellCommand(fixture, "cr", "rel_cr", "CR_END", 400);
    const gw = startDynamicFakeGateway((raw) => {
      if (lastUserText(raw).includes("Continue after crash.")) {
        return fakeGatewayFinalText("T6C_RESUMED_OK");
      }
      return fakeGatewayToolCall("cr_sh", "shell", { action: "run", command: g.command, yield_time_ms: 30_000 });
    });
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw);
      await session.sendText("Start crash shell.");
      await waitForPath(join(fixture.markers, "cr.ready"), DEFAULT_TIMEOUT_MS);
      const synced = await waitForCondition(
        () => traceEventsNamed(parseTraceLog(fixture.tracePath), "synced_before_tools").length >= 1,
        10_000,
      );
      expect(synced, "synced_before_tools was not traced before kill -9").toBe(true);
      const fxPid = session.processPid();
      const shPid = readPidFile(join(fixture.markers, "cr.pid"))!;
      process.kill(fxPid, "SIGKILL");
      const fxDead = await waitForCondition(() => !processAlive(fxPid), 5_000);
      expect(fxDead, `fx PID ${fxPid} did not die after SIGKILL`).toBe(true);
      releaseAllGates(fixture);
      killOwnedPids(fixture);
      const shDead = await waitForCondition(() => !processAlive(shPid), 5_000);
      expect(shDead, `shell PID ${shPid} still alive after cleanup`).toBe(true);
      await session.kill();
      session = undefined;

      expect(readCountFile(fixture, "cr")).toBe(1);
      const sid = rootSessionIds(fixture.home)[0] ?? onlySessionId(fixture.home);
      expect(endedLogLines(fixture.home, sid).length).toBeGreaterThan(0);

      const resume = await runFxAsk(["--json", "--resume", sid, "Continue after crash."], fixture, gw);
      expect(resume.code, resume.stderr).toBe(0);
      expect(resume.stdout).toContain("T6C_RESUMED_OK");
      expect(readCountFile(fixture, "cr"), "resumed session must not re-run cr_sh").toBe(1);

      const resumedReq = gw.requests.at(-1)!.body;
      const resumedResults = extractGatewayToolResults(resumedReq);
      const crIds = resumedResults.filter((r) => r.toolCallId === "cr_sh");
      expect(crIds.length).toBe(1);
      expect(
        crIds[0]!.outputText.includes("fx stopped while this tool was running") ||
          resumedReq.includes("fx stopped while this tool was running") ||
          resumedReq.includes("session_id handles no longer exist"),
        `expected unfinished_call_output or stale_shell_handles_note; got ${crIds[0]!.outputText.slice(0, 200)}`,
      ).toBe(true);

      const saved = await savedSession(fixture.home, sid);
      const savedIds = savedToolCallIds(saved.history);
      expect(savedIds.filter((id) => id === "cr_sh").length).toBe(1);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T7: 16 loud commands keep RSS, log.jsonl, and saved session size bounded", async () => {
    const fixture = createParallelFixture("t7");
    const calls = Array.from({ length: 16 }, (_, i) => {
      const n = `v${String(i + 1).padStart(2, "0")}`;
      registerPidFile(fixture, n);
      return {
        id: n,
        name: "shell",
        input: {
          action: "run",
          command:
            `printf %s $$ > .m/${n}.pid; ` +
            `perl -e 'print "\\e[32m[${n.toUpperCase()}] " . ("A" x 200) . "\\e[0m\\n" for 1..9800'; ` +
            `echo END_${n.toUpperCase()}; : > .m/${n}.end`,
          yield_time_ms: 60_000,
        },
      };
    });
    const gw = startFakeGateway([
      sseToolCalls(calls, "Running 16 verbose commands."),
      fakeGatewayFinalText("T7_DONE"),
    ]);
    let session: TmuxSession | undefined;
    let peakRssKb = 0;
    let sampler: ReturnType<typeof setInterval> | undefined;
    try {
      session = await startTui(fixture, gw);
      const fxPid = session.processPid();
      sampler = setInterval(() => {
        const kb = sampleRssKb(fxPid);
        if (kb !== null && kb > peakRssKb) peakRssKb = kb;
      }, 100);
      await session.sendText("Run 16 loud shells.");
      await session.waitForReplyAndTurnEnd("T7_DONE", 60_000);
      clearInterval(sampler);
      sampler = undefined;
      await maybeSaveScreen("T7_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      const pane = await session.captureFullScrollback();
      expect(pane).not.toContain("\\x1b[");
      expect(pane).not.toContain("\x1b[");
      expect(readStderr(fixture)).toBe("");

      const sid = rootSessionIds(fixture.home)[0] ?? onlySessionId(fixture.home);
      const disk = measureSessionDiskBytes(fixture.home, sid);
      const peakRssMib = Math.round((peakRssKb / 1024) * 100) / 100;
      const replays = commandReplays(fixture.home, sid);
      console.log(
        `[T7_METRICS] peakRssMib=${peakRssMib} peakRssKb=${peakRssKb} logBytes=${disk.logBytes} totalBytes=${disk.totalBytes} replays=${replays.length}`,
      );

      expect(peakRssKb, "RSS sampler recorded no samples").toBeGreaterThan(0);
      expect(peakRssMib).toBeLessThanOrEqual(256);
      expect(disk.logBytes).toBeLessThanOrEqual(1024 * 1024);
      expect(disk.totalBytes).toBeLessThanOrEqual(40 * 1024 * 1024);
      expect(replays.length).toBe(16);

      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: sid,
        requestBody: gw.requests[1]!.body,
        expected: calls.map((c) => ({
          id: c.id,
          toolName: "shell",
          outputIncludes: `[${c.id.toUpperCase()}]`,
        })),
        label: "T7",
      });
      assertEveryCallTraced(fixture.tracePath, calls.map((c) => c.id), { label: "T7" });
    } finally {
      if (sampler) clearInterval(sampler);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 90_000);

  tTui("T8a: ask mode shows approval modal and Esc cancels without popping a second modal", async () => {
    const fixture = createParallelFixture("t8a");
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "ask_1", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "a1", "A1") } },
          { id: "ask_2", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "a2", "A2") } },
        ],
        "Running 2 shells in ask mode.",
      ),
      fakeGatewayFinalText("UNEXPECTED"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_PERMISSION_MODE: "ask" });
      await session.sendText("Run 2 shells.");
      await session.waitForPane((p) => p.includes("Permission needed"), DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T8a_modal", session);
      await session.sendKeys("Escape");
      await session.waitForPane((p) => p.includes("Cancelled"), DEFAULT_TIMEOUT_MS);
      await session.waitForComposer(DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T8a_after_esc", session);
      const pane = await session.capturePane();
      expect(pane).not.toContain("Permission needed");
      expect(readCountFile(fixture, "a1")).toBe(0);
      expect(readCountFile(fixture, "a2")).toBe(0);
      const events = parseTraceLog(fixture.tracePath);
      expect(traceEventsNamed(events, "cancel_requested").length, formatTraceDiagnostic(fixture.tracePath)).toBeGreaterThanOrEqual(1);
    } finally {
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T8b: auto mode holds caution command and renders Held while allowed sibling runs", async () => {
    const fixture = createParallelFixture("t8b");
    const heldHandler = fakeGatewayHeldDecision("perm_held", "fixture hold");
    const gw = startFakeGateway(
      [
        sseToolCalls(
          [
            { id: "h_1", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "held", "HELD_TOKEN_XYZ") } },
            { id: "h_2", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "ok", "OK_SIBLING_XYZ") } },
          ],
          "Running held and allowed.",
        ),
        fakeGatewayFinalText("T8B_DONE"),
      ],
      {
        classifierResponses: [
          (body) => (body.includes("HELD_TOKEN_XYZ") ? heldHandler(body) : fakeGatewayPermissionDecision("clear")),
          (body) => (body.includes("HELD_TOKEN_XYZ") ? heldHandler(body) : fakeGatewayPermissionDecision("clear")),
          (body) => (body.includes("HELD_TOKEN_XYZ") ? heldHandler(body) : fakeGatewayPermissionDecision("clear")),
        ],
      },
    );
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_PERMISSION_MODE: "auto" });
      await session.sendText("Run held and ok.");
      await session.waitForReplyAndTurnEnd("T8B_DONE", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T8b_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).toContain("Held");
      expect(readCountFile(fixture, "held")).toBe(0);
      expect(readCountFile(fixture, "ok")).toBe(1);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "h_1", toolName: "shell" },
          { id: "h_2", toolName: "shell", outputIncludes: "OK_SIBLING_XYZ" },
        ],
        label: "T8b",
      });
      expect(gwMap.get("h_1")!.outputType).toBe("execution-denied");
      const events = assertEveryCallTraced(fixture.tracePath, ["h_1", "h_2"], { label: "T8b" });
      const reviews = traceEventsNamed(events, "auto_review_result");
      expect(reviews.some((e) => e.fields.call_id === "h_1" && e.fields.decision === "caution"), formatTraceDiagnostic(fixture.tracePath)).toBe(true);
      expect(reviews.some((e) => e.fields.call_id === "h_2" && e.fields.decision === "clear"), formatTraceDiagnostic(fixture.tracePath)).toBe(true);
    } finally {
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  });

  test("T9_ask: fx ask plain and --json both complete with expected schema", async () => {
    const fixture = createParallelFixture("t9-ask");
    const gw = startFakeGateway([
      fakeGatewayToolCall("p1", "shell", { action: "run", command: "echo PLAIN_OK" }),
      fakeGatewayFinalText("PLAIN_REPLY"),
      fakeGatewayToolCall("j1", "shell", { action: "run", command: "echo JSON_OK" }),
      fakeGatewayFinalText("JSON_REPLY"),
    ]);
    try {
      const plain = await runFxAsk(["Run plain."], fixture, gw);
      expect(plain.code, plain.stderr).toBe(0);
      expect(plain.stdout).toContain("PLAIN_REPLY");

      const asJson = await runFxAsk(["--json", "Run json."], fixture, gw);
      expect(asJson.code, asJson.stderr).toBe(0);
      const parsed = JSON.parse(asJson.stdout);
      expect(Array.isArray(parsed.tool_calls)).toBe(true);
      expect(parsed.tool_calls.length).toBe(1);
      expectCallDetails(parsed.tool_calls[0]);
      expect(parsed.tool_calls[0].call_id).toBe("j1");
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: parsed.session_id,
        requestBody: gw.requests[3]!.body,
        expected: [{ id: "j1", toolName: "shell", outputIncludes: "JSON_OK" }],
        label: "T9_ask",
      });
      assertEveryCallTraced(fixture.tracePath, ["p1", "j1"], { label: "T9_ask" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  test("T9_acp: fx acp JSON-RPC runs multi-tool step with 1:1 call_ids", async () => {
    const fixture = createParallelFixture("t9-acp");
    writeFileSync(join(fixture.workspace, "acp.txt"), "ACP_FILE_VAL\n");
    const gw = startFakeGateway([
      sseToolCalls([
        { id: "acp_r", name: "read_file", input: { path: "acp.txt" } },
        { id: "acp_s", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "acps", "ACP_SH_VAL") } },
      ]),
      fakeGatewayFinalText("T9_ACP_DONE"),
    ]);
    const client = MinimalAcpClient.start(fixture, gw);
    try {
      const init = await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
      expect(init.error).toBeUndefined();
      const created = await client.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
      expect(created.error).toBeUndefined();
      const sessionId = created.result.sessionId as string;
      const prompted = await client.request("session/prompt", {
        sessionId,
        prompt: [{ type: "text", text: "Run ACP batch." }],
      });
      expect(prompted.error).toBeUndefined();
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: gw.requests[1]!.body,
        expected: [
          { id: "acp_r", toolName: "read_file", outputIncludes: "ACP_FILE_VAL", expectSuccess: true },
          { id: "acp_s", toolName: "shell", outputIncludes: "ACP_SH_VAL" },
        ],
        label: "T9_acp",
      });
      assertEveryCallTraced(fixture.tracePath, ["acp_r", "acp_s"], { label: "T9_acp" });
    } finally {
      await client.close();
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  });

  tTui("T9_subagent: hosted subagent alongside shell reports completion cleanly", async () => {
    const fixture = createParallelFixture("t9-sub");
    let mainStep = 0;
    const gw = startDynamicFakeGateway((raw) => {
      if (isSubagentRequest(raw)) {
        return fakeGatewayFinalText("HELPER_REPORT_TOKEN");
      }
      mainStep += 1;
      if (mainStep === 1) {
        return sseToolCalls(
          [
            { id: "sub_sh", name: "shell", input: { action: "run", command: fastShellCommand(fixture, "subsh", "SUB_SH_TOKEN") } },
            { id: "sub_m", name: "subagent", input: { action: "message", agent: "helper", message: "Report token." } },
          ],
          "Running shell and helper.",
        );
      }
      if (raw.includes("HELPER_REPORT_TOKEN")) {
        return fakeGatewayFinalText("T9_SUB_ALL_DONE");
      }
      return fakeGatewayFinalText("T9_SUB_FIRST_ACK");
    });
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw);
      await session.sendText("Run shell and subagent.");
      await session.waitForReplyAndTurnEnd("T9_SUB_ALL_DONE", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T9_subagent_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).toContain("helper");
      expect(pane).not.toMatch(/not executed/i);
      const mainReqs = gw.requests.filter((r) => !isSubagentRequest(r.body));
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: mainReqs[1]!.body,
        expected: [
          { id: "sub_sh", toolName: "shell", outputIncludes: "SUB_SH_TOKEN" },
          { id: "sub_m", toolName: "subagent", outputIncludes: "Sent to helper" },
        ],
        label: "T9_subagent",
      });
      assertEveryCallTraced(fixture.tracePath, ["sub_sh", "sub_m"], { label: "T9_subagent" });
    } finally {
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T_interleaved: [shell_0(slow), edit_1, shell_2(fast)] finishes fast siblings immediately and preserves call order", async () => {
    const fixture = createParallelFixture("t-interleaved");
    const targetPath = join(fixture.workspace, "interleaved.txt");
    writeFileSync(targetPath, "BEFORE_INTERLEAVED\n");
    const g0 = gatedShellCommand(fixture, "s0", "rel_int", "INT_S0_OK", 300);
    const c2 = fastShellCommand(fixture, "s2", "INT_S2_OK");
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "int_s0", name: "shell", input: { action: "run", command: g0.command, yield_time_ms: 30_000 } },
          { id: "int_e1", name: "edit_file", input: { path: "interleaved.txt", old_string: "BEFORE_INTERLEAVED", new_string: "AFTER_INTERLEAVED" } },
          { id: "int_s2", name: "shell", input: { action: "run", command: c2, yield_time_ms: 30_000 } },
        ],
        "Starting interleaved turn.",
      ),
      fakeGatewayFinalText("T_INTERLEAVED_DONE"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_PERMISSION_MODE: "full-access" });
      await session.sendText("Run interleaved calls.");
      await waitForPath(join(fixture.markers, "s0.ready"), DEFAULT_TIMEOUT_MS);
      const fastDoneWhileS0Runs = await waitForCondition(
        () =>
          existsSync(join(fixture.markers, "s2.end")) &&
          readFileSync(targetPath, "utf8").includes("AFTER_INTERLEAVED"),
        2_000,
      );
      let midPane = "";
      let s0StillRunningAtMid = false;
      if (fastDoneWhileS0Runs) {
        midPane = await session.waitForPane(
          (p) => p.includes("├ Running ") && p.includes("├ Edited interleaved.txt") && p.includes("└ Ran "),
          DEFAULT_TIMEOUT_MS,
        );
        s0StillRunningAtMid = !existsSync(join(fixture.markers, "s0.end"));
        await maybeSaveScreen("T_interleaved_mid", session);
      }
      releaseAllGates(fixture);
      await session.waitForReplyAndTurnEnd("T_INTERLEAVED_DONE", DEFAULT_TIMEOUT_MS);
      await maybeSaveScreen("T_interleaved_final", session);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      expect(readStderr(fixture)).toBe("");

      expect(fastDoneWhileS0Runs, "expected edit_1 and shell_2 to finish while shell_0 was still running").toBe(true);
      expect(s0StillRunningAtMid, "expected shell_0 to still be running when edit_1 and shell_2 rendered as finished").toBe(true);
      expect(midPane).toContain("├ Running ");
      expect(midPane).toContain("├ Edited interleaved.txt");
      expect(midPane).toContain("└ Ran ");

      const pane = await session.capturePane();
      expect(pane).not.toMatch(/not executed/i);
      expect(readFileSync(targetPath, "utf8")).toBe("AFTER_INTERLEAVED\n");

      const req2 = gw.requests[1]!.body;
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: req2,
        expected: [
          { id: "int_s0", toolName: "shell", outputIncludes: "INT_S0_OK" },
          { id: "int_e1", toolName: "edit_file", outputIncludes: "edited interleaved.txt", expectSuccess: true },
          { id: "int_s2", toolName: "shell", outputIncludes: "INT_S2_OK" },
        ],
        forbidNotExecuted: true,
        label: "T_interleaved",
      });
      const expectedOrder = ["int_s0", "int_e1", "int_s2"];
      expect(extractGatewayToolResults(req2).map((r) => r.toolCallId)).toEqual(expectedOrder);
      const sid = onlySessionId(fixture.home);
      const saved = await savedSession(fixture.home, sid);
      expect(savedToolResults(saved.history).map((r) => r.tool_call_id)).toEqual(expectedOrder);

      const events = assertEveryCallTraced(fixture.tracePath, expectedOrder, { label: "T_interleaved" });
      assertExecutionStartOverlap(events, expectedOrder, ["int_s0"], fixture.tracePath, "T_interleaved");
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T_ask_overlap: ask mode runs shell_1 while shell_2 modal is open and yields both on steer", async () => {
    const fixture = createParallelFixture("t-ask-overlap");
    const g1 = gatedShellCommand(fixture, "s1", "rel_ask", "ASK_S1_OK", 300);
    const g2 = gatedShellCommand(fixture, "s2", "rel_ask", "ASK_S2_OK", 300);
    const gw = startFakeGateway([
      sseToolCalls(
        [
          { id: "ask_s1", name: "shell", input: { action: "run", command: g1.command, yield_time_ms: 30_000 } },
          { id: "ask_s2", name: "shell", input: { action: "run", command: g2.command, yield_time_ms: 30_000 } },
        ],
        "Running 2 shells in ask mode.",
      ),
      fakeGatewayFinalText("T_ASK_OVERLAP_DONE"),
    ]);
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, {
        FX_PERMISSION_MODE: "ask",
        FX_TEST_STEER_YIELD_GRACE_MS: "150",
      });
      await session.sendText("Run 2 shells with approval.");
      await session.waitForPane((p) => p.includes("Permission needed"), DEFAULT_TIMEOUT_MS);
      // Single `1` key confirms option 1 without sending a trailing Enter that could confirm modal 2.
      await session.sendKeys("1");
      await waitForPath(join(fixture.markers, "s1.pid"), DEFAULT_TIMEOUT_MS);
      let modal2WhileS1Runs = false;
      try {
        await session.waitForPane(
          (p) => p.includes("Permission needed") && p.includes("s2.pid"),
          1_500,
        );
        modal2WhileS1Runs = true;
      } catch {
        modal2WhileS1Runs = false;
      }
      if (modal2WhileS1Runs) {
        await maybeSaveScreen("T_ask_overlap_modal2", session);
        expect(existsSync(join(fixture.markers, "s1.pid"))).toBe(true);
        expect(existsSync(join(fixture.markers, "s1.end"))).toBe(false);
        await session.sendKeys("1");
        await waitForPath(join(fixture.markers, "s2.ready"), DEFAULT_TIMEOUT_MS);
        await session.sendText("status?");
      } else {
        releaseAllGates(fixture);
        await session.waitForPane((p) => p.includes("Permission needed"), DEFAULT_TIMEOUT_MS);
        await session.sendKeys("1");
      }
      await session.waitForReplyAndTurnEnd("T_ASK_OVERLAP_DONE", DEFAULT_TIMEOUT_MS);
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      releaseAllGates(fixture);
      expect(readStderr(fixture)).toBe("");

      expect(modal2WhileS1Runs, "expected shell_2 Permission needed modal while shell_1 was still running").toBe(true);
      const pane = await session.capturePane();
      expect(pane).not.toMatch(/not executed/i);
      const req2 = gw.requests[1]!.body;
      expect(req2).toContain("<user_steering>");
      expect(req2).not.toMatch(/not executed/i);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: req2,
        expected: [
          { id: "ask_s1", toolName: "shell" },
          { id: "ask_s2", toolName: "shell" },
        ],
        forbidNotExecuted: true,
        label: "T_ask_overlap",
      });
      for (const id of ["ask_s1", "ask_s2"]) {
        const payload = parseToolResultJson(gwMap.get(id)!.rawOutput);
        expect(payload.state).toBe("running");
        expect(typeof payload.session_id).toBe("string");
        expect(typeof payload.steering_notice).toBe("string");
      }
      expect(readCountFile(fixture, "s1")).toBe(1);
      expect(readCountFile(fixture, "s2")).toBe(1);
      const events = assertEveryCallTraced(fixture.tracePath, ["ask_s1", "ask_s2"], { label: "T_ask_overlap" });
      assertExecutionStartOverlap(events, ["ask_s1", "ask_s2"], ["ask_s1", "ask_s2"], fixture.tracePath, "T_ask_overlap");
      expect(
        traceEventsNamed(events, "execution_result").filter((e) => e.fields.result_kind === "steering_yield_deferred").length,
      ).toBe(0);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  test("T_symlink_pin: symlink retargeted after step prep refuses read_file and reissue reads new target", async () => {
    const fixture = createParallelFixture("t-symlink-pin");
    mkdirSync(join(fixture.workspace, "old"), { recursive: true });
    mkdirSync(join(fixture.workspace, "new"), { recursive: true });
    writeFileSync(join(fixture.workspace, "old", "target.txt"), "OLD_SYMLINK_PAYLOAD\n");
    writeFileSync(join(fixture.workspace, "new", "target.txt"), "NEW_SYMLINK_PAYLOAD\n");
    const linkPath = join(fixture.workspace, "link");
    const tmpLink = join(fixture.workspace, "link.tmp");
    symlinkSync("old", linkPath, "dir");
    const expectedReason =
      "Not executed: the target of this call changed after this step was prepared. " +
      "Reissue the call to run it on the current target.";
    let retargeted = false;
    const gw = startFakeGateway(
      [
        sseToolCalls([
          { id: "sym_sh", name: "shell", input: { action: "run", command: "echo SYM_PREP_TOKEN", profile: "clean" } },
          { id: "sym_rd", name: "read_file", input: { path: "link/target.txt" } },
        ]),
        fakeGatewayToolCall("sym_rd_retry", "read_file", { path: "link/target.txt" }),
        fakeGatewayFinalText("T_SYMLINK_PIN_DONE"),
      ],
      {
        classifierResponses: [
          (body) => {
            if (!retargeted && body.includes("SYM_PREP_TOKEN")) {
              symlinkSync("new", tmpLink, "dir");
              renameSync(tmpLink, linkPath);
              retargeted = true;
            }
            return fakeGatewayPermissionDecision("clear");
          },
          () => fakeGatewayPermissionDecision("clear"),
        ],
      },
    );
    try {
      const res = await runFxAsk(["--auto", "--json", "Prepare and read link/target.txt."], fixture, gw);
      expect(res.code, res.stderr).toBe(0);
      expect(retargeted, "expected auto-review callback to retarget symlink").toBe(true);
      expect(gw.requests.length).toBe(3);

      const req2 = gw.requests[1]!.body;
      expect(req2).not.toContain("OLD_SYMLINK_PAYLOAD");
      expect(req2).not.toContain("NEW_SYMLINK_PAYLOAD");
      const r2 = extractGatewayToolResults(req2);
      expect(r2.find((r) => r.toolCallId === "sym_rd")!.outputText).toBe(expectedReason);

      const json = JSON.parse(res.stdout);
      const req3 = gw.requests[2]!.body;
      await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        sessionId: json.session_id,
        requestBody: req3,
        expected: [
          { id: "sym_sh", toolName: "shell", outputIncludes: "SYM_PREP_TOKEN" },
          { id: "sym_rd", toolName: "read_file", outputIncludes: expectedReason },
          { id: "sym_rd_retry", toolName: "read_file", outputIncludes: "NEW_SYMLINK_PAYLOAD", expectSuccess: true },
        ],
        forbidNotExecuted: false,
        label: "T_symlink_pin",
      });
      assertEveryCallTraced(fixture.tracePath, ["sym_sh", "sym_rd", "sym_rd_retry"], { label: "T_symlink_pin" });
    } finally {
      gw.stop();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);

  tTui("T_mix_steer: [shell, read_file, edit_file, subagent] finishes fast calls immediately and yields shell on steer", async () => {
    const fixture = createParallelFixture("t-mix-steer");
    const readPath = join(fixture.workspace, "read_target.txt");
    const editPath = join(fixture.workspace, "edit_target.txt");
    writeFileSync(readPath, "READ_TARGET_ALPHA\nline 2\n");
    writeFileSync(editPath, "EDIT_BEFORE\nkeep this\n");
    const gm = gatedShellCommand(fixture, "mix", "rel_mix", "MIX_SHELL_DONE", 300);
    let mainStep = 0;
    const gw = startDynamicFakeGateway((raw) => {
      if (isSubagentRequest(raw)) {
        return fakeGatewayFinalText("MIX_HELPER_DONE");
      }
      mainStep += 1;
      if (mainStep === 1) {
        return sseToolCalls(
          [
            { id: "mix_shell", name: "shell", input: { action: "run", command: gm.command, yield_time_ms: 30_000 } },
            { id: "mix_read", name: "read_file", input: { path: "read_target.txt" } },
            { id: "mix_edit", name: "edit_file", input: { path: "edit_target.txt", old_string: "EDIT_BEFORE", new_string: "EDIT_AFTER" } },
            { id: "mix_subagent", name: "subagent", input: { action: "message", agent: "helper", message: "Report completion." } },
          ],
          "Starting mixed batch.",
        );
      }
      if (raw.includes("MIX_HELPER_DONE")) {
        return fakeGatewayFinalText("T_MIX_STEER_ACK T_MIX_STEER_HELPER_DONE");
      }
      return fakeGatewayFinalText("T_MIX_STEER_ACK");
    });
    let session: TmuxSession | undefined;
    try {
      session = await startTui(fixture, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await session.sendText("Run mixed batch.");
      await waitForPath(join(fixture.markers, "mix.ready"), DEFAULT_TIMEOUT_MS);
      const fastFinishedWhileShellRuns = await waitForCondition(
        () => readFileSync(editPath, "utf8").includes("EDIT_AFTER"),
        2_000,
      );
      if (fastFinishedWhileShellRuns) {
        await session.waitForPane(
          (p) => p.includes("Read read_target.txt") && p.includes("Edited edit_target.txt") && p.includes("Started helper"),
          DEFAULT_TIMEOUT_MS,
        );
        await maybeSaveScreen("T_mix_steer_mid", session);
      }
      await session.sendText("status?");
      if (fastFinishedWhileShellRuns) {
        await session.waitForReplyAndTurnEnd("T_MIX_STEER_HELPER_DONE", DEFAULT_TIMEOUT_MS);
        await maybeSaveScreen("T_mix_steer_final", session);
      } else {
        await session.waitForReplyAndTurnEnd("T_MIX_STEER_ACK", DEFAULT_TIMEOUT_MS);
        await maybeSaveScreen("T_mix_steer_after_steer", session);
      }
      await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
      releaseAllGates(fixture);
      expect(readStderr(fixture)).toBe("");

      expect(fastFinishedWhileShellRuns, "expected read/edit/subagent to finish while shell was still running").toBe(true);
      const pane = await session.captureFullScrollback();
      expect(pane).not.toMatch(/not executed/i);
      expect(pane).toContain("helper finished");
      expect(readFileSync(editPath, "utf8")).toBe("EDIT_AFTER\nkeep this\n");

      const mainReqs = gw.requests.filter((r) => !isSubagentRequest(r.body));
      const req2 = mainReqs[1]!.body;
      expect(req2).toContain("<user_steering>");
      expect(req2).not.toMatch(/not executed/i);
      const expectedOrder = ["mix_shell", "mix_read", "mix_edit", "mix_subagent"];
      expect(extractGatewayToolResults(req2).map((r) => r.toolCallId)).toEqual(expectedOrder);
      const { gwMap } = await assertSavedAndRequestCallIdsMatch({
        home: fixture.home,
        requestBody: req2,
        expected: [
          { id: "mix_shell", toolName: "shell" },
          { id: "mix_read", toolName: "read_file", outputIncludes: "READ_TARGET_ALPHA", expectSuccess: true },
          { id: "mix_edit", toolName: "edit_file", outputIncludes: "edited edit_target.txt", expectSuccess: true },
          { id: "mix_subagent", toolName: "subagent", outputIncludes: "Sent to helper", expectSuccess: true },
        ],
        forbidNotExecuted: true,
        label: "T_mix_steer",
      });
      const shPayload = parseToolResultJson(gwMap.get("mix_shell")!.rawOutput);
      expect(shPayload.state).toBe("running");
      expect(typeof shPayload.session_id).toBe("string");
      expect(typeof shPayload.steering_notice).toBe("string");
      expect(readCountFile(fixture, "mix")).toBe(1);

      const events = assertEveryCallTraced(fixture.tracePath, expectedOrder, { label: "T_mix_steer" });
      assertExecutionStartOverlap(events, expectedOrder, ["mix_shell"], fixture.tracePath, "T_mix_steer");
      expect(
        traceEventsNamed(events, "execution_result").filter((e) => e.fields.result_kind === "steering_yield_deferred").length,
      ).toBe(0);
    } finally {
      releaseAllGates(fixture);
      gw.stop();
      if (session) await session.kill();
      cleanupParallelFixture(fixture);
    }
  }, 30_000);
});
