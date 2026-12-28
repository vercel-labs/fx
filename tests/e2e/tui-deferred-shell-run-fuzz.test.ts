import { describe, expect, test } from "bun:test";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import {
  assertSavedAndRequestCallIdsMatch,
  cleanupParallelFixture,
  createParallelFixture,
  DEFAULT_TIMEOUT_MS,
  fastShellCommand,
  formatTraceDiagnostic,
  fxTestEnv,
  gatedShellCommand,
  isSubagentRequest,
  mulberry32,
  parseTraceLog,
  readCountFile,
  readPidFile,
  readStderr,
  releaseAllGates,
  runFxAsk,
  sseToolCalls,
  traceEventsNamed,
  type ExpectedCallBinding,
  type ParallelFixture,
} from "./deferred-shell-helpers";
import { processAlive } from "./process-alive";
import { endedLogLines, onlySessionId, rootSessionIds, waitForRootTurnCommitted } from "./saved-sessions";
import {
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

const tTui = test.skipIf(!tmuxAvailable());

const BASE_SEED = (() => {
  const raw = process.env.FX_DEFERRED_SHELL_FUZZ_SEED;
  if (!raw) return 0x5a17_f001;
  const parsed = Number.parseInt(raw, 0);
  return Number.isSafeInteger(parsed) ? parsed >>> 0 : 0x5a17_f001;
})();

function pick<T>(rng: () => number, items: readonly T[]): T {
  return items[Math.floor(rng() * items.length)]!;
}

type GeneratedBatch = {
  calls: Array<{ id: string; name: string; input: Record<string, unknown> }>;
  expected: ExpectedCallBinding[];
  permissionMode: "auto" | "full-access";
  hasSubagent: boolean;
  readyNames: string[];
};

function generateBatch(fixture: ParallelFixture, rng: () => number, tag: string, allowSubagent: boolean): GeneratedBatch {
  const count = 2 + Math.floor(rng() * 4); // 2..5 calls
  const permissionMode = rng() < 0.65 ? "auto" : "full-access";
  const calls: GeneratedBatch["calls"] = [];
  const expected: ExpectedCallBinding[] = [];
  const readyNames: string[] = [];
  let hasSubagent = false;

  const palette = [
    "shell_fast",
    "shell_fast",
    "shell_fail",
    "shell_yield0",
    "read_file",
    "edit_file",
    "write_file",
    "malformed_shell",
    ...(allowSubagent ? ["subagent"] : []),
  ] as const;

  let sameFileCreated = false;
  let sameFileStep = 0;

  for (let i = 0; i < count; i += 1) {
    const id = `${tag}_c${i}`;
    let kind = pick(rng, palette);
    if (kind === "subagent" && hasSubagent) kind = "shell_fast";

    if (kind === "shell_fast") {
      const m = `${tag}_s${i}`;
      const tok = `TOK_${tag}_${i}`;
      calls.push({ id, name: "shell", input: { action: "run", command: fastShellCommand(fixture, m, tok) } });
      expected.push({ id, toolName: "shell", outputIncludes: tok });
    } else if (kind === "shell_fail") {
      const tok = `ERR_${tag}_${i}`;
      calls.push({ id, name: "shell", input: { action: "run", command: `echo ${tok}; exit 1` } });
      expected.push({ id, toolName: "shell", outputIncludes: tok });
    } else if (kind === "shell_yield0") {
      const m = `${tag}_y${i}`;
      const g = gatedShellCommand(fixture, m, `rel_${tag}`, `YTOK_${tag}_${i}`, 150);
      calls.push({ id, name: "shell", input: { action: "run", command: g.command, yield_time_ms: 0 } });
      expected.push({ id, toolName: "shell", outputIncludes: "session_id" });
      readyNames.push(m);
    } else if (kind === "read_file") {
      const fname = `r_${tag}_${i}.txt`;
      const tok = `READ_${tag}_${i}`;
      writeFileSync(join(fixture.workspace, fname), `${tok}\n`);
      calls.push({ id, name: "read_file", input: { path: fname } });
      expected.push({ id, toolName: "read_file", outputIncludes: tok });
    } else if (kind === "edit_file") {
      // 35% chance to chain onto shared file; otherwise distinct file
      if (rng() < 0.35) {
        const fname = `shared_${tag}.txt`;
        if (!sameFileCreated) {
          writeFileSync(join(fixture.workspace, fname), `V0\n`);
          sameFileCreated = true;
        }
        const from = `V${sameFileStep}`;
        const to = `V${sameFileStep + 1}`;
        sameFileStep += 1;
        calls.push({ id, name: "edit_file", input: { path: fname, old_string: from, new_string: to } });
        expected.push({ id, toolName: "edit_file", outputIncludes: fname, expectSuccess: true });
      } else {
        const fname = `e_${tag}_${i}.txt`;
        writeFileSync(join(fixture.workspace, fname), `OLD_${i}\n`);
        calls.push({ id, name: "edit_file", input: { path: fname, old_string: `OLD_${i}`, new_string: `NEW_${i}` } });
        expected.push({ id, toolName: "edit_file", outputIncludes: fname, expectSuccess: true });
      }
    } else if (kind === "write_file") {
      const fname = `w_${tag}_${i}.txt`;
      calls.push({ id, name: "write_file", input: { path: fname, content: `W_${tag}_${i}\n` } });
      expected.push({ id, toolName: "write_file", outputIncludes: fname, expectSuccess: true });
    } else if (kind === "malformed_shell") {
      calls.push({ id, name: "shell", input: { action: "invalid_fuzz_action" } });
      expected.push({ id, toolName: "shell", outputIncludes: "invalid_shell_request" });
    } else if (kind === "subagent") {
      hasSubagent = true;
      const agent = `w${i}`;
      calls.push({ id, name: "subagent", input: { action: "message", agent, message: `Reply SUB_${tag}.` } });
      expected.push({ id, toolName: "subagent", outputIncludes: `Sent to ${agent}` });
    }
  }

  return { calls, expected, permissionMode, hasSubagent, readyNames };
}

function assertTraceInvariants(tracePath: string, expectedCallIds: readonly string[], label: string): void {
  const events = parseTraceLog(tracePath);
  const diag = formatTraceDiagnostic(tracePath);
  const invalidCtx = events.filter((e) => e.raw.includes("invalid_context"));
  expect(invalidCtx.length, `${label}: unexpected invalid_context in auto review\n${diag}`).toBe(0);

  const started = new Set(traceEventsNamed(events, "tool_call").map((e) => e.fields.call_id).filter(Boolean));
  const settled = new Set([
    ...traceEventsNamed(events, "execution_result").map((e) => e.fields.call_id).filter(Boolean),
    ...traceEventsNamed(events, "aborted_tool_persisted").map((e) => e.fields.call_id).filter(Boolean),
  ]);
  for (const id of started) {
    expect(settled.has(id), `${label}: trace tool_call ${id} lacks execution_result/aborted\n${diag}`).toBe(true);
  }
  for (const id of expectedCallIds) {
    expect(settled.has(id), `${label}: expected call_id ${id} missing from trace execution_result\n${diag}`).toBe(true);
  }
}

describe(`deferred shell execution fixed-seed fuzz (seed=0x${BASE_SEED.toString(16)})`, () => {
  test("preserved-invariant fuzz: 8 headless fx ask --json randomized batches", async () => {
    const rng = mulberry32(BASE_SEED ^ 0x1111_2222);
    for (let k = 0; k < 8; k += 1) {
      const tag = `ask${k}`;
      const fixture = createParallelFixture(`fz-${tag}`);
      const batch = generateBatch(fixture, rng, tag, false);
      const gw = startFakeGateway([
        sseToolCalls(batch.calls),
        fakeGatewayFinalText(`FUZZ_${tag}_DONE`),
      ]);
      try {
        const res = await runFxAsk(
          ["--json", `Run fuzz batch ${tag}.`],
          fixture,
          gw,
          { FX_PERMISSION_MODE: batch.permissionMode },
        );
        expect(res.code, `seed=0x${BASE_SEED.toString(16)} ${tag} stderr=${res.stderr}`).toBe(0);
        const json = JSON.parse(res.stdout);
        await assertSavedAndRequestCallIdsMatch({
          home: fixture.home,
          sessionId: json.session_id,
          requestBody: gw.requests[1]!.body,
          expected: batch.expected,
          label: `${tag} (seed=0x${BASE_SEED.toString(16)})`,
        });
        assertTraceInvariants(fixture.tracePath, batch.calls.map((c) => c.id), tag);
        releaseAllGates(fixture);
        for (const pf of fixture.pidFiles) {
          const pid = readPidFile(pf);
          if (pid !== null) {
            const exited = await waitForCondition(() => !processAlive(pid), 4_000);
            expect(exited, `${tag}: child PID ${pid} still alive after gate release`).toBe(true);
          }
        }
      } finally {
        releaseAllGates(fixture);
        gw.stop();
        cleanupParallelFixture(fixture);
      }
    }
  }, 120_000);

  tTui("preserved-invariant fuzz: 4 TUI randomized batches (incl. Esc on last)", async () => {
    const rng = mulberry32(BASE_SEED ^ 0x3333_4444);
    for (let k = 0; k < 4; k += 1) {
      const tag = `tui${k}`;
      const fixture = createParallelFixture(`fz-${tag}`);
      const doEsc = k === 3;
      let session: TmuxSession | undefined;
      if (doEsc) {
        const g = gatedShellCommand(fixture, `${tag}_esc`, `rel_${tag}`, "NEVER", 300);
        const gw = startFakeGateway([
          sseToolCalls(
            [
              { id: `${tag}_e0`, name: "shell", input: { action: "run", command: g.command, yield_time_ms: 30_000 } },
              { id: `${tag}_e1`, name: "shell", input: { action: "run", command: fastShellCommand(fixture, `${tag}_f`, "F") } },
            ],
            "Fuzz Esc batch.",
          ),
          fakeGatewayFinalText("UNEXPECTED"),
        ]);
        try {
          session = await TmuxSession.create({
            cmd: shellQuote(FX_BIN),
            cwd: fixture.workspace,
            width: 120,
            height: 40,
            isolated: true,
            remainOnExit: true,
            stderrPath: fixture.stderrPath,
            env: fxTestEnv(fixture, gw, { FX_PERMISSION_MODE: "auto" }),
          });
          await session.waitForComposer(DEFAULT_TIMEOUT_MS);
          await session.sendText(`Run ${tag}.`);
          await waitForPath(join(fixture.markers, `${tag}_esc.ready`), DEFAULT_TIMEOUT_MS);
          const pid = readPidFile(join(fixture.markers, `${tag}_esc.pid`))!;
          await session.sendInterruptEscapePair(DEFAULT_TIMEOUT_MS);
          await session.waitForPane((p) => p.includes("Cancelled"), DEFAULT_TIMEOUT_MS);
          expect(await waitForCondition(() => !processAlive(pid), 5_000)).toBe(true);
          expect(readStderr(fixture)).toBe("");
          const sid = rootSessionIds(fixture.home)[0] ?? onlySessionId(fixture.home);
          expect(endedLogLines(fixture.home, sid).length).toBeGreaterThan(0);
          const events = parseTraceLog(fixture.tracePath);
          expect(traceEventsNamed(events, "cancel_requested").length).toBeGreaterThanOrEqual(1);
        } finally {
          releaseAllGates(fixture);
          gw.stop();
          if (session) await session.kill();
          cleanupParallelFixture(fixture);
        }
        continue;
      }

      const batch = generateBatch(fixture, rng, tag, true);
      let mainIdx = 0;
      const gw = startDynamicFakeGateway((raw) => {
        if (isSubagentRequest(raw)) return fakeGatewayFinalText(`SUB_DONE_${tag}`);
        mainIdx += 1;
        if (mainIdx === 1) return sseToolCalls(batch.calls, `Fuzz ${tag}.`);
        return fakeGatewayFinalText(`FUZZ_${tag}_DONE_${mainIdx}`);
      });
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          width: 120,
          height: 40,
          isolated: true,
          remainOnExit: true,
          stderrPath: fixture.stderrPath,
          env: fxTestEnv(fixture, gw, { FX_PERMISSION_MODE: batch.permissionMode }),
        });
        await session.waitForComposer(DEFAULT_TIMEOUT_MS);
        await session.sendText(`Run ${tag}.`);
        await session.waitForReplyAndTurnEnd(`FUZZ_${tag}_DONE_2`, DEFAULT_TIMEOUT_MS);
        await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
        expect(readStderr(fixture)).toBe("");
        const mainReqs = gw.requests.filter((r) => !isSubagentRequest(r.body));
        await assertSavedAndRequestCallIdsMatch({
          home: fixture.home,
          requestBody: mainReqs[1]!.body,
          expected: batch.expected,
          label: `${tag} (seed=0x${BASE_SEED.toString(16)})`,
        });
        assertTraceInvariants(fixture.tracePath, batch.calls.map((c) => c.id), tag);
        releaseAllGates(fixture);
        for (const pf of fixture.pidFiles) {
          const pid = readPidFile(pf);
          if (pid !== null && existsSync(join(fixture.markers, `rel_${tag}`))) {
            const exited = await waitForCondition(() => !processAlive(pid), 4_000);
            expect(exited, `${tag}: child PID ${pid} still alive after gate release`).toBe(true);
          }
        }
      } finally {
        releaseAllGates(fixture);
        gw.stop();
        if (session) await session.kill();
        cleanupParallelFixture(fixture);
      }
    }
  }, 120_000);

  for (let s = 0; s < 4; s += 1) {
    tTui(`new-behavior fuzz #${s + 1}: TUI steer with randomized 2-4 shells yields 0 Not executed`, async () => {
      const rng = mulberry32((BASE_SEED ^ 0x5555_6666) + s * 97);
      const tag = `stf${s}`;
      const nShells = 2 + Math.floor(rng() * 3); // 2..4
      const fixture = createParallelFixture(`fz-${tag}`);
      const calls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
      for (let i = 0; i < nShells; i += 1) {
        const m = `${tag}_s${i}`;
        if (i < 2 || rng() < 0.6) {
          const g = gatedShellCommand(fixture, m, `rel_${tag}`, `T_${m}`, 250);
          calls.push({ id: m, name: "shell", input: { action: "run", command: g.command, yield_time_ms: 30_000 } });
        } else {
          calls.push({ id: m, name: "shell", input: { action: "run", command: fastShellCommand(fixture, m, `T_${m}`) } });
        }
      }
      const mode = rng() < 0.5 ? "auto" : "full-access";
      const gw = startFakeGateway([
        sseToolCalls(calls, `Steer fuzz ${tag}.`),
        fakeGatewayFinalText(`STF_${tag}_ACK`),
      ]);
      let session: TmuxSession | undefined;
      try {
        session = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: fixture.workspace,
          width: 120,
          height: 40,
          isolated: true,
          remainOnExit: true,
          stderrPath: fixture.stderrPath,
          env: fxTestEnv(fixture, gw, { FX_PERMISSION_MODE: mode, FX_TEST_STEER_YIELD_GRACE_MS: "150" }),
        });
        await session.waitForComposer(DEFAULT_TIMEOUT_MS);
        await session.sendText(`Start ${tag}.`);
        await waitForPath(join(fixture.markers, `${tag}_s0.ready`), DEFAULT_TIMEOUT_MS);
        await session.sendText("status?");
        await session.waitForReplyAndTurnEnd(`STF_${tag}_ACK`, DEFAULT_TIMEOUT_MS);
        await waitForRootTurnCommitted(fixture.home, 0, DEFAULT_TIMEOUT_MS);
        releaseAllGates(fixture);
        expect(readStderr(fixture)).toBe("");

        const req2 = gw.requests[1]!.body;
        expect(req2, `${tag} gateway missing <user_steering>`).toContain("<user_steering>");
        expect(req2, `${tag} gateway missing steer text`).toContain("status?");
        const pane = await session.capturePane();
        expect(pane, `${tag} (seed=0x${BASE_SEED.toString(16)}) pane`).not.toMatch(/not executed/i);
        expect(req2, `${tag} gateway`).not.toMatch(/not executed/i);

        const { gwMap } = await assertSavedAndRequestCallIdsMatch({
          home: fixture.home,
          requestBody: req2,
          expected: calls.map((c) => ({ id: c.id, toolName: "shell" })),
          forbidNotExecuted: true,
          label: tag,
        });
        for (const c of calls) {
          const p = parseToolResultJson(gwMap.get(c.id)!.rawOutput);
          expect(["running", "completed"]).toContain(p.state);
          if (p.state === "running") {
            expect(typeof p.session_id).toBe("string");
            expect(typeof p.steering_notice).toBe("string");
          }
          expect(readCountFile(fixture, c.id), `${tag}: count for ${c.id}`).toBe(1);
        }
        const events = parseTraceLog(fixture.tracePath);
        expect(
          traceEventsNamed(events, "steering_tool_yield_requested").length,
          formatTraceDiagnostic(fixture.tracePath),
        ).toBeGreaterThanOrEqual(1);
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
  }
});
