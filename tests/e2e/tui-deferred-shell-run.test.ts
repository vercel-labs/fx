import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, readlinkSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { expectCallDetails } from "./ask-tool-calls";
import {
  assertPendingCardFrameStability, barrierCmd, cleanupFixture, createFixture, fastCmd, fxEnv, gatedCmd, gwToolResults, mtimeMs, parseTrace, readCount, readPid, readStderr,
  releaseGates, replayTapeStdoutFrames, runAsk, saveScreen, sseCalls, startTui, TIMEOUT, traceTail, verifyBindings, verifyTraceOverlap, isSubagentReq, type Fixture, type Gateway,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { imitatedMessage } from "./fixtures/imitated-turn";
import { bunSpawnFx, bunSpawnFxSync } from "./fx-spawn";
import { processAlive } from "./process-alive";
import { waitForRootTurnCommitted } from "./saved-sessions";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewayPermissionDecision, heldFakeGatewayFinalText, shellQuote, startDynamicFakeGateway, startFakeGateway, tmuxAvailable, TmuxSession } from "./tmux-helpers";
import { contentText, parseToolResultJson } from "./tool-result-json";

const tTui = test.skipIf(!tmuxAvailable());
const shellCall = (id: string, command: string) => ({ id, name: "shell", input: { action: "run", command, yield_time_ms: 30_000 } });

describe("deferred shell execution", () => {
  for (const row of [
    { id: "T1a", surface: "tui" as const, prefix: "c" },
    { id: "T1b", surface: "ask" as const, prefix: "a" },
  ]) {
    const run = row.surface === "tui" ? tTui : test;
    run(`${row.id}: 3 barrier commands overlap (${row.surface})`, async () => {
      const f = createFixture(row.id.toLowerCase());
      const peers = ["s1", "s2", "s3"];
      const calls = peers.map((n, i) => shellCall(`${row.prefix}_${n}`, barrierCmd(f, n, peers, `TOK_${i + 1}`)));
      const gw = startFakeGateway([sseCalls(calls, "Running 3 commands."), fakeGatewayFinalText(`${row.id}_DONE`)]);
      let s: TmuxSession | undefined;
      try {
        let sid: string | undefined;
        if (row.surface === "tui") {
          s = await startTui(f, gw);
          await s.sendText("Run 3 shells.");
          await s.waitForReplyAndTurnEnd(`${row.id}_DONE`, TIMEOUT);
          await saveScreen(`${row.id}_final`, s);
          await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
          expect(await s.capturePane()).not.toMatch(/not executed/i);
          expect(readStderr(f)).toBe("");
        } else {
          const res = await runAsk(["--json", "Run 3 shells."], f, gw);
          expect(res.code, res.stderr).toBe(0);
          const json = JSON.parse(res.stdout);
          expect(json.tool_calls).toHaveLength(3);
          for (const tc of json.tool_calls) expectCallDetails(tc);
          sid = json.session_id;
        }
        await verifyBindings({ home: f.home, sessionId: sid, requestBody: gw.requests[1]!.body, expected: calls.map((c, i) => ({ id: c.id, toolName: "shell", outputIncludes: `TOK_${i + 1}` })), label: row.id });
        for (const n of peers) {
          expect(readCount(f, n)).toBe(1);
          expect(existsSync(join(f.markers, `${n}.barrier_ok`)), `${n} missed barrier`).toBe(true);
        }
        expect(Math.max(...peers.map((n) => mtimeMs(f, `${n}.pid`)))).toBeLessThanOrEqual(Math.min(...peers.map((n) => mtimeMs(f, `${n}.end`))));
        const ids = calls.map((c) => c.id);
        verifyTraceOverlap(f.tracePath, ids, ids, ids, row.id);
      } finally { gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
    }, TIMEOUT);
  }

  for (const row of [
    { id: "T2a", count: 3, mode: "auto", fastLast: true, timeout: 30_000 },
    { id: "T2b", count: 20, mode: "full-access", fastLast: false, timeout: 45_000 },
  ]) {
    tTui(`${row.id}: steer while ${row.count} shells run yields without Not executed`, async () => {
      const f = createFixture(row.id.toLowerCase());
      const names = Array.from({ length: row.count }, (_, i) => `c${String(i + 1).padStart(2, "0")}`);
      const calls = names.map((n, i) => shellCall(n, row.fastLast && i === row.count - 1 ? fastCmd(f, n, `T_${n}`) : gatedCmd(f, n, `rel_${row.id}`, `T_${n}`, 500)));
      const gw = startFakeGateway([sseCalls(calls, `Starting ${row.count} shells.`), fakeGatewayFinalText(`${row.id}_ACK`)]);
      let s: TmuxSession | undefined;
      try {
        s = await startTui(f, gw, { FX_PERMISSION_MODE: row.mode, FX_TEST_STEER_YIELD_GRACE_MS: "150" });
        await s.sendText(`Start ${row.count} shells.`);
        await waitForPath(join(f.markers, `${names[0]}.ready`), TIMEOUT);
        if (row.fastLast) {
          const lastDone = await waitForCondition(() => existsSync(join(f.markers, `${names[2]}.end`)), 1_500);
          if (lastDone) {
            const pre = await s.waitForPane((p) => p.includes("└ Ran "), TIMEOUT);
            await saveScreen(`${row.id}_before_steer`, s);
            expect(pre).not.toContain("└ Running ");
          }
        }
        await s.sendText("status?");
        await s.waitForReplyAndTurnEnd(`${row.id}_ACK`, TIMEOUT);
        await saveScreen(`${row.id}_after_steer`, s);
        await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
        releaseGates(f);
        expect(await waitForCondition(() => names.every((n) => !existsSync(join(f.markers, `${n}.pid`)) || existsSync(join(f.markers, `${n}.end`))), 10_000)).toBe(true);
        expect(readStderr(f)).toBe("");

        const req2 = gw.requests[1]!.body;
        const pane = row.count > 10 ? await s.captureFullScrollback() : await s.capturePane();
        expect(req2).toContain("<user_steering>");
        expect(pane).not.toMatch(/not executed/i);
        expect(req2).not.toMatch(/not executed/i);

        const { gwMap } = await verifyBindings({ home: f.home, requestBody: req2, expected: calls.map((c) => ({ id: c.id, toolName: "shell" })), label: row.id });
        let running = 0;
        for (const n of names) {
          const p = parseToolResultJson(gwMap.get(n)!.rawOutput);
          expect(["running", "completed"]).toContain(p.state);
          if (p.state === "running") { running += 1; expect(typeof p.session_id).toBe("string"); expect(typeof p.steering_notice).toBe("string"); }
          expect(readCount(f, n), `count ${n}`).toBe(1);
        }
        expect(running).toBeGreaterThanOrEqual(row.fastLast ? 2 : 1);

        const { events, idx } = verifyTraceOverlap(f.tracePath, names, names.slice(0, Math.min(row.count, 16)), names.slice(0, row.fastLast ? 2 : 16), row.id);
        expect(events.some((e) => e.event === "steering_tool_yield_requested")).toBe(true);
        expect(events.some((e) => e.event === "execution_result" && e.fields.result_kind === "steering_yield_deferred")).toBe(false);
        if (row.count > 16) {
          const firstRes16 = Math.min(...names.slice(0, 16).map((id) => idx("execution_result", id)));
          const firstStartOver = Math.min(...names.slice(16).map((id) => idx("execution_start", id)));
          expect(firstStartOver, traceTail(f.tracePath)).toBeGreaterThan(firstRes16);
          expect(events.some((e) => e.message.includes("yielded for steering") && e.fields.grace_ms === "0"), traceTail(f.tracePath)).toBe(true);
        }
      } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
    }, row.timeout);
  }

  tTui("T_interleaved: [shell_0, edit_1, shell_2] renders fast siblings done while shell_0 runs", async () => {
    const f = createFixture("interleaved");
    const target = join(f.workspace, "interleaved.txt");
    writeFileSync(target, "BEFORE\n");
    const gw = startFakeGateway([
      sseCalls([
        shellCall("int_s0", gatedCmd(f, "s0", "rel_int", "INT_S0_OK", 500)),
        { id: "int_e1", name: "edit_file", input: { path: "interleaved.txt", old_string: "BEFORE", new_string: "AFTER" } },
        shellCall("int_s2", fastCmd(f, "s2", "INT_S2_OK")),
      ], "Starting interleaved turn."),
      fakeGatewayFinalText("INT_DONE"),
    ]);
    let s: TmuxSession | undefined;
    try {
      s = await startTui(f, gw, { FX_PERMISSION_MODE: "full-access" });
      await s.sendText("Run interleaved calls.");
      await waitForPath(join(f.markers, "s0.ready"), TIMEOUT);
      const fastDone = await waitForCondition(() => existsSync(join(f.markers, "s2.end")) && readFileSync(target, "utf8") === "AFTER\n", 1_500);
      let s0StillRunning = false;
      if (fastDone) {
        const mid = await s.waitForPane((p) => p.includes("├ Running ") && p.includes("├ Edited interleaved.txt") && p.includes("└ Ran "), TIMEOUT);
        s0StillRunning = !existsSync(join(f.markers, "s0.end"));
        await saveScreen("T_interleaved_mid", s);
        expect(mid).toContain("└ Ran ");
      }
      releaseGates(f);
      await s.waitForReplyAndTurnEnd("INT_DONE", TIMEOUT);
      await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
      expect(readStderr(f)).toBe("");
      expect(fastDone, "expected edit_1 and shell_2 to finish while shell_0 ran").toBe(true);
      expect(s0StillRunning, "expected shell_0 still running when └ Ran rendered").toBe(true);
      const order = ["int_s0", "int_e1", "int_s2"];
      const res = await verifyBindings({
        home: f.home, requestBody: gw.requests[1]!.body, label: "T_interleaved",
        expected: [
          { id: "int_s0", toolName: "shell", outputIncludes: "INT_S0_OK" },
          { id: "int_e1", toolName: "edit_file", outputIncludes: "edited interleaved.txt", expectSuccess: true },
          { id: "int_s2", toolName: "shell", outputIncludes: "INT_S2_OK" },
        ],
      });
      expect(res.gwIds).toEqual(order);
      expect(res.savedIds).toEqual(order);
      verifyTraceOverlap(f.tracePath, order, order, ["int_s0"], "T_interleaved");
    } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("T_mix_steer: [shell, read, edit, subagent] finishes fast calls and yields shell on steer", async () => {
    const f = createFixture("mix-steer");
    writeFileSync(join(f.workspace, "read_target.txt"), "READ_ALPHA\n");
    const editPath = join(f.workspace, "edit_target.txt");
    writeFileSync(editPath, "EDIT_BEFORE\n");
    let step = 0;
    const gw = startDynamicFakeGateway((raw) => {
      if (isSubagentReq(raw)) return fakeGatewayFinalText("MIX_HELPER_DONE");
      step += 1;
      if (step === 1) return sseCalls([
        shellCall("mix_sh", gatedCmd(f, "mix", "rel_mix", "MIX_SH_OK", 500)),
        { id: "mix_rd", name: "read_file", input: { path: "read_target.txt" } },
        { id: "mix_ed", name: "edit_file", input: { path: "edit_target.txt", old_string: "EDIT_BEFORE", new_string: "EDIT_AFTER" } },
        { id: "mix_sub", name: "subagent", input: { action: "message", agent: "helper", message: "Report." } },
      ], "Starting mixed batch.");
      return fakeGatewayFinalText(raw.includes("MIX_HELPER_DONE") ? "MIX_ACK MIX_ALL_DONE" : "MIX_ACK");
    });
    let s: TmuxSession | undefined;
    try {
      s = await startTui(f, gw, { FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await s.sendText("Run mixed batch.");
      await waitForPath(join(f.markers, "mix.ready"), TIMEOUT);
      const fastDone = await waitForCondition(() => readFileSync(editPath, "utf8") === "EDIT_AFTER\n", 1_500);
      if (fastDone) {
        await s.waitForPane((p) => p.includes("Read read_target.txt") && p.includes("Edited edit_target.txt") && p.includes("Started helper"), TIMEOUT);
        await saveScreen("T_mix_steer_mid", s);
      }
      await s.sendText("status?");
      await s.waitForReplyAndTurnEnd(fastDone ? "MIX_ALL_DONE" : "MIX_ACK", TIMEOUT);
      await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
      releaseGates(f);
      expect(readStderr(f)).toBe("");
      expect(fastDone, "expected read/edit/subagent to finish while shell ran").toBe(true);
      const pane = await s.captureFullScrollback();
      expect(pane).not.toMatch(/not executed/i);
      expect(pane).toContain("helper finished");
      const req2 = gw.requests.filter((r) => !isSubagentReq(r.body))[1]!.body;
      expect(req2).toContain("<user_steering>");
      const order = ["mix_sh", "mix_rd", "mix_ed", "mix_sub"];
      const res = await verifyBindings({
        home: f.home, requestBody: req2, label: "T_mix_steer",
        expected: [
          { id: "mix_sh", toolName: "shell" },
          { id: "mix_rd", toolName: "read_file", outputIncludes: "READ_ALPHA", expectSuccess: true },
          { id: "mix_ed", toolName: "edit_file", outputIncludes: "edited edit_target.txt", expectSuccess: true },
          { id: "mix_sub", toolName: "subagent", outputIncludes: "Sent to helper", expectSuccess: true },
        ],
      });
      expect(res.gwIds).toEqual(order);
      expect(parseToolResultJson(res.gwMap.get("mix_sh")!.rawOutput).state).toBe("running");
      verifyTraceOverlap(f.tracePath, order, order, ["mix_sh"], "T_mix_steer");
    } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("T_ask_overlap: ask mode runs shell_1 while shell_2 modal is open and yields both on steer", async () => {
    const f = createFixture("ask-overlap");
    const gw = startFakeGateway([
      sseCalls([shellCall("ask_1", gatedCmd(f, "s1", "rel_ask", "A1", 500)), shellCall("ask_2", gatedCmd(f, "s2", "rel_ask", "A2", 500))], "Running 2 shells."),
      fakeGatewayFinalText("ASK_DONE"),
    ]);
    let s: TmuxSession | undefined;
    try {
      s = await startTui(f, gw, { FX_PERMISSION_MODE: "ask", FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await s.sendText("Run 2 shells.");
      await s.waitForPane((p) => p.includes("Permission needed"), TIMEOUT);
      await s.sendKeys("1");
      await waitForPath(join(f.markers, "s1.pid"), TIMEOUT);
      let modal2Open = false;
      try { await s.waitForPane((p) => p.includes("Permission needed") && p.includes("s2.pid"), 1_500); modal2Open = true; } catch {}
      if (modal2Open) {
        expect(existsSync(join(f.markers, "s1.end"))).toBe(false);
        await s.sendKeys("1");
        await waitForPath(join(f.markers, "s2.ready"), TIMEOUT);
        await s.sendText("status?");
      } else {
        releaseGates(f);
        await s.waitForPane((p) => p.includes("Permission needed"), TIMEOUT);
        await s.sendKeys("1");
      }
      await s.waitForReplyAndTurnEnd("ASK_DONE", TIMEOUT);
      await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
      releaseGates(f);
      expect(readStderr(f)).toBe("");
      expect(modal2Open, "expected shell_2 Permission needed modal while shell_1 ran").toBe(true);
      expect(await s.capturePane()).not.toMatch(/not executed/i);
      const { gwMap } = await verifyBindings({ home: f.home, requestBody: gw.requests[1]!.body, expected: [{ id: "ask_1", toolName: "shell" }, { id: "ask_2", toolName: "shell" }], label: "T_ask_overlap" });
      for (const id of ["ask_1", "ask_2"]) expect(parseToolResultJson(gwMap.get(id)!.rawOutput).state).toBe("running");
      verifyTraceOverlap(f.tracePath, ["ask_1", "ask_2"], ["ask_1", "ask_2"], ["ask_1", "ask_2"], "T_ask_overlap");
    } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  tTui("T6a_steer_esc: double-Esc while steered turn streams stops both detached shells (count=2)", async () => {
    const f = createFixture("steer-esc");
    const held = heldFakeGatewayFinalText();
    const gw = startFakeGateway([
      sseCalls([shellCall("se_1", gatedCmd(f, "se1", "rel_se", "NEVER1", 800)), shellCall("se_2", gatedCmd(f, "se2", "rel_se", "NEVER2", 800))]),
      () => held.response,
    ]);
    let s: TmuxSession | undefined;
    try {
      s = await startTui(f, gw, { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "150" });
      await s.sendText("Start 2 steered shells.");
      await waitForPath(join(f.markers, "se1.ready"), TIMEOUT);
      const p1 = readPid(join(f.markers, "se1.pid"))!;
      await s.sendText("status?");
      expect(await waitForCondition(() => gw.requests.length >= 2, TIMEOUT), "missing REQ#2").toBe(true);
      const p2 = readPid(join(f.markers, "se2.pid"));
      expect(processAlive(p1)).toBe(true);
      await s.sendInterruptEscapePair(TIMEOUT);
      await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT);
      expect(await waitForCondition(() => !processAlive(p1), 5_000), `PID ${p1} survived Esc`).toBe(true);
      if (p2 !== null) expect(await waitForCondition(() => !processAlive(p2), 5_000), `PID ${p2} survived Esc`).toBe(true);
      expect(gw.requests[1]!.body).toContain("<user_steering>");
      expect(gw.requests[1]!.body).not.toMatch(/not executed/i);
      expect(p2, "expected shell_2 to start before steer").not.toBeNull();
      await waitForCondition(
        () => parseTrace(f.tracePath).some((e) => e.message.includes("steering-detached command stops done")),
        5_000,
      );
      const stops = parseTrace(f.tracePath).filter((e) => e.message.includes("steering-detached command stops done"));
      expect(stops.some((e) => e.fields.count === "2"), traceTail(f.tracePath)).toBe(true);
    } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
  }, TIMEOUT);

  type TtyCancelAction = "stop" | "close";
  type TtyStopRound = { tag: string; ttyCount: number; yieldMs: number; cancelAction: TtyCancelAction };

  function mulberry32(seed: number): () => number {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6d2b79f5) >>> 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function terminalFds(pid: number, home: string): string[] {
    const prefix = join(realpathSync(home), ".fx", "terminal");
    if (process.platform === "linux") {
      const out: string[] = [];
      for (const entry of readdirSync(`/proc/${pid}/fd`)) {
        try {
          const target = readlinkSync(`/proc/${pid}/fd/${entry}`);
          if (target.startsWith(prefix)) out.push(`${entry}:${target}`);
        } catch {}
      }
      return out;
    }
    const raw = execFileSync("lsof", ["-n", "-P", "-Fn", "-p", String(pid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
      timeout: 10_000,
    });
    const out: string[] = [];
    let fd = "";
    for (const line of raw.split("\n")) {
      if (line.startsWith("f")) fd = line.slice(1);
      else if (line.startsWith("n") && line.slice(1).startsWith(prefix)) out.push(`${fd}:${line.slice(1)}`);
    }
    return out;
  }

  async function runSubagentTtyStopRounds(tagPrefix: string, rounds: readonly TtyStopRound[], closeAfterWarmup: boolean) {
    const f = createFixture(tagPrefix);
    const warmup: TtyStopRound = { tag: "r0", ttyCount: 1, yieldMs: 200, cancelAction: "stop" };
    const allRounds = [warmup, ...rounds];
    const byTag = new Map(allRounds.map((r) => [r.tag, r]));
    const state = new Map(allRounds.map((r) => [r.tag, { yielded: false, states: [] as string[], hold: undefined as ReturnType<typeof heldFakeGatewayFinalText> | undefined }]));
    const routeErrors: string[] = [];

    const gw = startDynamicFakeGateway((raw) => {
      try {
        const prompt: any[] = JSON.parse(raw).prompt ?? [];
        if (isSubagentReq(raw)) {
          let jobTag: string | null = null;
          for (const m of prompt) {
            if (m?.role !== "user") continue;
            for (const match of contentText(m.content).matchAll(/\bSUB_JOB (r\d+)\b/g)) jobTag = match[1]!;
          }
          if (!jobTag || !byTag.has(jobTag)) throw new Error(`missing subagent job tag`);
          const round = byTag.get(jobTag)!;
          const st = state.get(jobTag)!;
          const results = gwToolResults(raw);
          const roundResults = Array.from({ length: round.ttyCount }, (_, i) => results.find((r) => r.toolCallId === `tty-${jobTag}-${i}`));
          if (roundResults.some((r) => !r)) {
            return sseCalls(Array.from({ length: round.ttyCount }, (_, i) => {
              const pidFile = join(f.markers, `${jobTag}_${i}.pid`);
              if (!f.pids.includes(pidFile)) f.pids.push(pidFile);
              return {
                id: `tty-${jobTag}-${i}`,
                name: "shell",
                input: { action: "run", tty: true, command: `printf %s $$ > .m/${jobTag}_${i}.pid; exec sleep 60`, yield_time_ms: round.yieldMs },
              };
            }));
          }
          st.states = roundResults.map((r) => String(parseToolResultJson(r!.rawOutput).state ?? ""));
          st.yielded = true;
          st.hold?.dispose();
          st.hold = heldFakeGatewayFinalText();
          return st.hold.response;
        }
        const last = prompt.at(-1);
        if (last?.role === "tool" && Array.isArray(last.content)) {
          const part = last.content.find((p: any) => p?.type === "tool-result");
          const id = String(part?.toolCallId ?? "");
          if (id.startsWith("msg-")) return fakeGatewayFinalText(`SUB_SENT_${id.slice(4)}`);
          if (id.startsWith("act-")) return fakeGatewayFinalText(`SUB_DONE_${id.slice(4)}`);
          if (id === "warm-close") return fakeGatewayFinalText("SUB_WARM_CLOSED");
        }
        const latestUser = contentText(prompt.findLast((m: any) => m?.role === "user")?.content);
        const startMatch = /\bSUB_START (r\d+)\b/.exec(latestUser);
        if (startMatch) {
          const tag = startMatch[1]!;
          return sseCalls([{ id: `msg-${tag}`, name: "subagent", input: { action: "message", agent: "worker", message: `SUB_JOB ${tag}` } }]);
        }
        const cancelMatch = /\bSUB_CANCEL (r\d+) (stop|close)\b/.exec(latestUser);
        if (cancelMatch) {
          return sseCalls([{ id: `act-${cancelMatch[1]!}`, name: "subagent", input: { action: cancelMatch[2]!, agent: "worker" } }]);
        }
        if (latestUser.includes("SUB_WARM_CLOSE")) {
          return sseCalls([{ id: "warm-close", name: "subagent", input: { action: "close", agent: "worker" } }]);
        }
        throw new Error(`unexpected parent prompt: ${latestUser}`);
      } catch (err) {
        routeErrors.push(String(err));
        return new Response("route error", { status: 422 });
      }
    });

    let s: TmuxSession | undefined;
    try {
      // Keep the trace file on for failure diagnostics, but omit the `shell`
      // scope: its per-worker `stopping steering-detached` log runs right
      // before `stopDetachedOnce` and serializes stop workers past the race.
      s = await startTui(f, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_TRACE_LOG: f.tracePath,
        FX_TRACE_SCOPES: "agent,subagent",
      });
      const fxPid = s.processPid();

      const executeRound = async (round: TtyStopRound) => {
        const st = state.get(round.tag)!;
        await s!.sendText(`SUB_START ${round.tag}`);
        await s!.waitForReplyAndTurnEnd(`SUB_SENT_${round.tag}`, TIMEOUT);
        const pidFiles = Array.from({ length: round.ttyCount }, (_, i) => join(f.markers, `${round.tag}_${i}.pid`));
        for (const pf of pidFiles) await waitForPath(pf, TIMEOUT);
        expect(await waitForCondition(() => st.yielded, TIMEOUT), `${round.tag}: subagent did not yield\n${traceTail(f.tracePath)}`).toBe(true);
        expect(st.states, `${round.tag}: expected all tty calls running`).toEqual(Array(round.ttyCount).fill("running"));
        const pids = pidFiles.map((pf) => readPid(pf)!);
        for (const pid of pids) expect(processAlive(pid), `${round.tag}: pid ${pid} died early`).toBe(true);

        await s!.sendText(`SUB_CANCEL ${round.tag} ${round.cancelAction}`);
        await s!.waitForReplyAndTurnEnd(`SUB_DONE_${round.tag}`, TIMEOUT);
        expect(await waitForCondition(() => pids.every((pid) => !processAlive(pid)), 10_000), `${round.tag}: pid survived ${round.cancelAction}\n${traceTail(f.tracePath)}`).toBe(true);
        st.hold?.dispose();
        expect(routeErrors).toEqual([]);
      };

      await executeRound(warmup);
      // Let the warmup stop job close its duplicate fds before reading baseline.
      await waitForCondition(() => {
        const cur = terminalFds(fxPid, f.home);
        return cur.length > 0 && cur.length === new Set(cur.map((e) => e.slice(e.indexOf(":") + 1))).size;
      }, 1_500);
      const baseOpenFds = terminalFds(fxPid, f.home);
      let baseClosedFds = baseOpenFds;
      if (closeAfterWarmup) {
        await s.sendText("SUB_WARM_CLOSE");
        await s.waitForReplyAndTurnEnd("SUB_WARM_CLOSED", TIMEOUT);
        await waitForCondition(() => terminalFds(fxPid, f.home).length === 0, 1_500);
        baseClosedFds = terminalFds(fxPid, f.home);
      }

      for (const round of rounds) {
        await executeRound(round);
        const limit = round.cancelAction === "close" ? baseClosedFds : baseOpenFds;
        await waitForCondition(() => terminalFds(fxPid, f.home).length <= limit.length, 1_500);
        const afterFds = terminalFds(fxPid, f.home);
        expect(
          afterFds.length,
          `${round.tag} (${round.cancelAction}, tty=${round.ttyCount}): leaked terminal fds (base=${limit.length}, after=${afterFds.length})\nbase=${JSON.stringify(limit)}\nafter=${JSON.stringify(afterFds)}\n${traceTail(f.tracePath)}`,
        ).toBeLessThanOrEqual(limit.length);
      }
      expect(readStderr(f)).toBe("");
    } finally {
      for (const st of state.values()) st.hold?.dispose();
      gw.stop();
      if (s) await s.kill();
      cleanupFixture(f);
    }
  }

  tTui("T_cap_tty_stop: subagent parallel tty stops do not leak terminal directory fds", async () => {
    await runSubagentTtyStopRounds("cap-tty-stop", [
      { tag: "r1", ttyCount: 2, yieldMs: 200, cancelAction: "stop" },
      { tag: "r2", ttyCount: 2, yieldMs: 200, cancelAction: "stop" },
      { tag: "r3", ttyCount: 2, yieldMs: 200, cancelAction: "stop" },
    ], false);
  }, 60_000);

  tTui("T_cap_tty_fuzz: fuzz subagent parallel tty stops across stop/close never leak terminal directory fds", async () => {
    const rng = mulberry32(0x5eedca94);
    const rounds: TtyStopRound[] = Array.from({ length: 20 }, (_, i) => ({
      tag: `r${i + 1}`,
      ttyCount: i === 0 ? 2 : 1 + Math.floor(rng() * 3),
      yieldMs: 150 + Math.floor(rng() * 101),
      cancelAction: rng() < 0.5 ? "stop" : "close",
    }));
    await runSubagentTtyStopRounds("cap-tty-fuzz", rounds, true);
  }, 120_000);
});

describe("deferred shell cancel outcomes", () => {
  const CANCEL_PERMS = [
    ["A", "B", "C"],
    ["A", "C", "B"],
    ["B", "A", "C"],
    ["B", "C", "A"],
    ["C", "A", "B"],
    ["C", "B", "A"],
  ] as const;

  const CANCEL_DURATIONS: Record<string, string> = { A: "6", B: "0.15", C: "6" };

  function cancelPrng(seed: number): () => number {
    let a = seed >>> 0;
    return () => {
      a = (a + 0x6d2b79f5) >>> 0;
      let t = Math.imul(a ^ (a >>> 15), 1 | a);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function installCancelMarkerScript(f: Fixture, labels: readonly string[]): void {
    const script = join(f.markers, "run.sh");
    writeFileSync(
      script,
      [
        "#!/bin/sh",
        'label="$1"',
        'dur="$2"',
        'printf \'%s\\n\' "$$" > ".m/$label.pid"',
        'printf \'RUN\\n\' >> ".m/$label.log"',
        'sleep "$dur" &',
        "sp=$!",
        'trap \'kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null; exit 143\' TERM INT',
        'wait "$sp"',
        'printf \'DONE_%s\\n\' "$label"',
        'printf \'DONE\\n\' > ".m/$label.done"',
      ].join("\n") + "\n",
    );
    chmodSync(script, 0o755);
    for (const label of labels) {
      f.pids.push(join(f.markers, `${label}.pid`));
    }
  }

  function readLogLines(f: Fixture, label: string): number {
    const p = join(f.markers, `${label}.log`);
    if (!existsSync(p)) return 0;
    return readFileSync(p, "utf8").split("\n").filter((line) => line.length > 0).length;
  }

  function gwToolCalls(rawBody: string): Array<{ toolCallId: string; toolName: string }> {
    const out: Array<{ toolCallId: string; toolName: string }> = [];
    for (const m of JSON.parse(rawBody).prompt ?? []) {
      if (m?.role !== "assistant" || !Array.isArray(m.content)) continue;
      for (const p of m.content) {
        if (p?.type !== "tool-call") continue;
        out.push({ toolCallId: String(p.toolCallId ?? ""), toolName: String(p.toolName ?? "") });
      }
    }
    return out;
  }

  const shellCancelCall = (id: string, command: string) => ({
    id,
    name: "shell",
    input: { action: "run", command, yield_time_ms: 30_000, profile: "clean" },
  });

  function cancelOutcomeEnv(f: Fixture, gw: Gateway): Record<string, string | undefined> {
    return fxEnv(f, gw, {
      FX_HOME: join(f.home, ".fx"),
      FX_SOUND: "0",
      FX_PERMISSION_MODE: "full-access",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_TRACE: "1",
      FX_TRACE_LOG: f.tracePath,
    });
  }

  function createCancelFixture(tag: string, shellLabels: readonly string[]): Fixture {
    const f = createFixture(tag);
    writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');
    installCancelMarkerScript(f, shellLabels);
    return f;
  }

  function startCancelOutcomeGateway(
    f: Fixture,
    initialCalls: ReadonlyArray<{ id: string; name: string; input: Record<string, unknown> }>,
    shellLabels: readonly string[],
  ) {
    const chatRequests: string[] = [];
    const reissued: string[] = [];
    const gw = startDynamicFakeGateway((raw) => {
      if (isSubagentReq(raw) || raw.includes("Generate a short title")) {
        return fakeGatewayFinalText("title");
      }
      chatRequests.push(raw);
      if (chatRequests.length === 1) {
        return sseCalls(initialCalls, "Running tools.");
      }
      if (chatRequests.length === 2) {
        const seen = new Set(gwToolResults(raw).map((r) => r.toolCallId));
        const missing = shellLabels.filter(
          (label) => existsSync(join(f.markers, `${label}.log`)) && !seen.has(`call_${label}`),
        );
        if (missing.length > 0) {
          reissued.push(...missing);
          return sseCalls(
            missing.map((label) => shellCancelCall(`retry_${label}`, `sh .m/run.sh ${label} 0.05`)),
            "Retrying missing tools.",
          );
        }
      }
      return fakeGatewayFinalText("All done.");
    });
    return { gw, chatRequests, reissued };
  }

  async function openCancelTui(
    f: Fixture,
    gw: Gateway,
    extraArgs: readonly string[] = [],
    stderrPath = f.stderrPath,
  ): Promise<TmuxSession> {
    const cmd = [shellQuote(FX_BIN), ...extraArgs.map(shellQuote)].join(" ");
    const s = await TmuxSession.create({
      cmd,
      cwd: f.workspace,
      width: 110,
      height: 40,
      isolated: true,
      remainOnExit: true,
      stderrPath,
      env: cancelOutcomeEnv(f, gw),
    });
    await s.waitForComposer(TIMEOUT);
    return s;
  }

  function assertSubsequence(actual: readonly string[], fullOrder: readonly string[], diag: string): void {
    let cursor = 0;
    for (const id of actual) {
      const idx = fullOrder.indexOf(id, cursor);
      expect(idx, `${diag}: ${id} out of order (actual=${JSON.stringify(actual)} expectedOrder=${JSON.stringify(fullOrder)})`).toBeGreaterThanOrEqual(0);
      cursor = idx + 1;
    }
  }

  function formatCancelDiag(
    label: string,
    f: Fixture,
    shellLabels: readonly string[],
    reqBody: string | undefined,
    reissued: readonly string[],
  ): string {
    const counts = Object.fromEntries(shellLabels.map((l) => [l, readLogLines(f, l)]));
    const done = shellLabels.filter((l) => existsSync(join(f.markers, `${l}.done`)));
    const calls = reqBody ? gwToolCalls(reqBody).map((c) => c.toolCallId) : [];
    const results = reqBody
      ? gwToolResults(reqBody).map((r) => ({ id: r.toolCallId, type: r.outputType, text: r.outputText.slice(0, 160) }))
      : [];
    return `${label}: counts=${JSON.stringify(counts)} done=${JSON.stringify(done)} reissued=${JSON.stringify(reissued)} calls=${JSON.stringify(calls)} results=${JSON.stringify(results)}\n${traceTail(f.tracePath, 30)}`;
  }

  function assertThreePermOutcomes(
    label: string,
    f: Fixture,
    perm: readonly string[],
    reqBody: string,
    reissued: readonly string[],
  ): void {
    const diag = formatCancelDiag(label, f, perm, reqBody, reissued);
    const expectedIds = perm.map((l) => `call_${l}`);
    const calls = gwToolCalls(reqBody);
    const results = gwToolResults(reqBody);
    const callIds = calls.map((c) => c.toolCallId);
    const resultIds = results.map((r) => r.toolCallId);

    for (const l of perm) {
      expect(readLogLines(f, l), `${diag}: ${l}.log line count`).toBe(1);
    }
    expect(reissued, `${diag}: gateway re-issued missing calls`).toEqual([]);
    expect(new Set(callIds).size, `${diag}: duplicate tool-call IDs`).toBe(callIds.length);
    expect(new Set(resultIds).size, `${diag}: duplicate tool-result IDs`).toBe(resultIds.length);
    expect(callIds, `${diag}: tool-call IDs/order mismatch`).toEqual(expectedIds);
    expect(resultIds, `${diag}: tool-result IDs/order mismatch`).toEqual(expectedIds);

    const byId = new Map(results.map((r) => [r.toolCallId, r]));
    for (const l of perm) {
      const res = byId.get(`call_${l}`)!;
      expect(res.toolName, `${diag}: call_${l} toolName`).toBe("shell");
      if (l === "B") {
        expect(res.outputType, `${diag}: call_B outputType`).not.toMatch(/^error|execution-denied/);
        expect(res.outputText, `${diag}: call_B must not be aborted`).not.toContain("aborted by user");
        expect(res.outputText, `${diag}: call_B missing DONE_B`).toContain("DONE_B");
        expect(parseToolResultJson(res.rawOutput).state, `${diag}: call_B state`).toBe("completed");
      } else {
        expect(res.outputType, `${diag}: call_${l} outputType`).toBe("error-text");
        expect(res.outputText, `${diag}: call_${l} expected aborted by user`).toContain("aborted by user");
      }
    }
  }

  async function waitForAllStartedAndBDone(f: Fixture, label: string): Promise<void> {
    const started = await waitForCondition(
      () =>
        existsSync(join(f.markers, "A.log")) &&
        existsSync(join(f.markers, "B.log")) &&
        existsSync(join(f.markers, "C.log")) &&
        existsSync(join(f.markers, "B.done")),
      TIMEOUT,
      20,
    );
    expect(started, `${label}: timed out waiting for A/B/C.log and B.done\n${traceTail(f.tracePath, 25)}`).toBe(true);
    await waitForCondition(() => {
      const bPid = readPid(join(f.markers, "B.pid"));
      return bPid === null || !processAlive(bPid);
    }, 5_000, 15);
  }

  test("fx ask + --resume last: all 6 permutations of A, B, C preserve outcomes without re-execution", async () => {
    for (const perm of CANCEL_PERMS) {
      const tag = `ask-cancel-${perm.join("").toLowerCase()}`;
      const f = createCancelFixture(tag, perm);
      const initialCalls = perm.map((l) => shellCancelCall(`call_${l}`, `sh .m/run.sh ${l} ${CANCEL_DURATIONS[l]!}`));
      const { gw, chatRequests, reissued } = startCancelOutcomeGateway(f, initialCalls, perm);
      let proc: ReturnType<typeof bunSpawnFx> | undefined;
      try {
        proc = bunSpawnFx(["ask", "--json", "--full-access", "Run the tools."], {
          cwd: f.workspace,
          env: fxChildEnv(cancelOutcomeEnv(f, gw)),
          stdin: "ignore",
          stdout: "pipe",
          stderr: "pipe",
        });
        await waitForAllStartedAndBDone(f, tag);
        // Pace SIGINT briefly after B.done so the runtime can reap B before cancellation.
        await Bun.sleep(200);
        proc.kill("SIGINT");
        const exited = await Promise.race([proc.exited.then(() => true), Bun.sleep(10_000).then(() => false)]);
        if (!exited) {
          proc.kill("SIGKILL");
          await proc.exited;
        }
        expect(exited, `${tag}: fx ask did not exit after SIGINT\n${traceTail(f.tracePath, 25)}`).toBe(true);
        expect(chatRequests.length, `${tag}: expected 1 request before SIGINT`).toBe(1);

        const resumed = await runAsk(
          ["--json", "--full-access", "--resume", "last", "--", "Go on."],
          f,
          gw,
          { FX_HOME: join(f.home, ".fx"), FX_SOUND: "0", FX_PERMISSION_MODE: "full-access", FX_TRACE: "1" },
        );
        expect(resumed.code, `${tag}: resume failed stderr=${resumed.stderr}\n${formatCancelDiag(tag, f, perm, chatRequests[1], reissued)}`).toBe(0);
        expect(chatRequests.length, formatCancelDiag(tag, f, perm, chatRequests[1], reissued)).toBeGreaterThanOrEqual(2);
        assertThreePermOutcomes(tag, f, perm, chatRequests[1]!, reissued);
        expect(chatRequests.length, `${tag}: expected no follow-up retry request`).toBe(2);
      } finally {
        if (proc && proc.exitCode === null) {
          try { proc.kill("SIGKILL"); } catch {}
          await proc.exited;
        }
        gw.stop();
        cleanupFixture(f);
      }
    }
  }, 90_000);

  tTui("TUI live + --resume last: all 6 permutations of A, B, C preserve outcomes on Escape cancel", async () => {
    for (const perm of CANCEL_PERMS) {
      const permKey = perm.join(",");
      const checkResume = permKey === "A,B,C" || permKey === "C,B,A";
      const tag = `tui-cancel-${perm.join("").toLowerCase()}`;
      const f = createCancelFixture(tag, perm);
      const initialCalls = perm.map((l) => shellCancelCall(`call_${l}`, `sh .m/run.sh ${l} ${CANCEL_DURATIONS[l]!}`));
      const { gw, chatRequests, reissued } = startCancelOutcomeGateway(f, initialCalls, perm);
      let s: TmuxSession | undefined;
      try {
        s = await openCancelTui(f, gw);
        await s.sendText("Run the tools.");
        await waitForAllStartedAndBDone(f, tag);
        // Pace Escape briefly after B.done so the runtime processes B's exit before cancelling.
        await Bun.sleep(300);
        await s.sendInterruptEscapePair(TIMEOUT);
        await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT);
        const persisted = await waitForCondition(
          () => {
            if (!existsSync(f.tracePath)) return false;
            const text = readFileSync(f.tracePath, "utf8");
            return text.includes("event=interrupt_persisted") || text.includes("event=prompt_finish ");
          },
          TIMEOUT,
          25,
        );
        expect(persisted, `${tag}: interrupted turn did not finish persisting\n${traceTail(f.tracePath, 25)}`).toBe(true);

        await s.sendText("Go on.");
        await s.waitForReplyAndTurnEnd("All done.", TIMEOUT);
        expect(chatRequests.length, formatCancelDiag(tag, f, perm, chatRequests[1], reissued)).toBeGreaterThanOrEqual(2);
        assertThreePermOutcomes(tag, f, perm, chatRequests[1]!, reissued);
        expect(chatRequests.length, `${tag}: expected no follow-up retry request`).toBe(2);

        if (checkResume) {
          await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
          await s.sendText("/quit");
          expect(await waitForCondition(() => s!.paneStatus().dead, TIMEOUT), `${tag}: TUI did not quit cleanly`).toBe(true);
          await s.kill();
          s = undefined;

          s = await openCancelTui(f, gw, ["--resume", "last"], join(f.root, "resume-stderr.log"));
          await s.waitForPane((p) => p.includes("All done."), TIMEOUT);
          const screen = await s.captureFullScrollback();
          const lines = screen.split("\n");
          const rowFor = (l: string) => lines.filter((line) => line.includes(`run.sh ${l}`));

          const bRows = rowFor("B");
          expect(bRows.length, `${tag} resume: expected 1 row for B\n${screen}`).toBe(1);
          expect(bRows[0]!, `${tag} resume: B must show Ran\n${screen}`).toContain("Ran");
          expect(bRows[0]!, `${tag} resume: B must not show Cancelled\n${screen}`).not.toContain("Cancelled");

          for (const l of ["A", "C"] as const) {
            const rows = rowFor(l);
            expect(rows.length, `${tag} resume: expected 1 row for ${l}\n${screen}`).toBe(1);
            expect(rows[0]!, `${tag} resume: ${l} must show Cancelled\n${screen}`).toContain("Cancelled");
            expect(rows[0]!, `${tag} resume: ${l} must not show Ran\n${screen}`).not.toContain("Ran");
          }

          const footerLines = lines.filter((line) => line.includes("Cancelled") && !line.includes("run.sh"));
          expect(footerLines.length, `${tag} resume: expected single Cancelled footer, got ${JSON.stringify(footerLines)}\n${screen}`).toBe(1);
        }
      } finally {
        gw.stop();
        if (s) await s.kill();
        cleanupFixture(f);
      }
    }
  }, 120_000);

  test("fx ask cancel timing fuzz: 20 fixed-seed trials keep started outcomes paired and single-run", async () => {
    const rng = cancelPrng(0x4a7b2c1d);
    let sawCompleted = 0;
    let sawAborted = 0;
    let sawCancelledTrial = 0;

    for (let trial = 0; trial < 20; trial += 1) {
      const perm =
        trial === 0 ? (["A", "B", "C"] as const)
          : trial === 1 ? (["B", "C", "A"] as const)
          : trial === 2 ? (["A", "B", "C"] as const)
          : trial === 3 ? (["C", "B", "A"] as const)
          : trial === 4 ? (["A", "C", "B"] as const)
          : CANCEL_PERMS[Math.floor(rng() * CANCEL_PERMS.length)]!;

      const durations: Record<string, string> =
        trial < 5
          ? { A: "4.00", B: trial === 4 ? "0.10" : trial <= 1 ? "0.08" : "0.05", C: "4.00" }
          : {
              A: (0.05 + rng() * 3.95).toFixed(2),
              B: (0.05 + rng() * 3.95).toFixed(2),
              C: (0.05 + rng() * 3.95).toFixed(2),
            };
      const cancelDelayMs =
        trial <= 1 ? 250
          : trial === 2 ? 0
          : trial === 3 ? 50
          : trial === 4 ? 100
          : Math.floor(rng() * 351);

      const addTrailingRead = trial === 2 || trial === 7;
      const addTrailingFastShell = trial === 3 || trial === 11;
      const shellLabels = addTrailingFastShell ? [...perm, "D"] : [...perm];
      if (addTrailingFastShell) durations.D = "0.05";

      const tag = `fuzz-cancel-t${trial}`;
      const f = createCancelFixture(tag, shellLabels);
      if (addTrailingRead) writeFileSync(join(f.workspace, "note.txt"), "TRAILING_NOTE\n");

      const initialCalls: Array<{ id: string; name: string; input: Record<string, unknown> }> = shellLabels.map((l) =>
        shellCancelCall(`call_${l}`, `sh .m/run.sh ${l} ${durations[l]!}`),
      );
      if (addTrailingRead) {
        initialCalls.push({ id: "call_read", name: "read_file", input: { path: "note.txt" } });
      }
      const allCallIds = initialCalls.map((c) => c.id);

      const { gw, chatRequests, reissued } = startCancelOutcomeGateway(f, initialCalls, shellLabels);
      let proc: ReturnType<typeof bunSpawnFx> | undefined;
      try {
        proc = bunSpawnFx(["ask", "--json", "--full-access", "Run the tools."], {
          cwd: f.workspace,
          env: fxChildEnv(cancelOutcomeEnv(f, gw)),
          stdin: "ignore",
          stdout: "pipe",
          stderr: "pipe",
        });

        const anyStarted = await waitForCondition(
          () => shellLabels.some((l) => existsSync(join(f.markers, `${l}.log`))) || proc!.exitCode !== null,
          TIMEOUT,
          10,
        );
        expect(anyStarted, `${tag}: timed out waiting for first marker\n${traceTail(f.tracePath, 20)}`).toBe(true);

        if (cancelDelayMs > 0 && proc.exitCode === null) {
          await Bun.sleep(cancelDelayMs);
        }

        let cancelledThisTrial = false;
        if (proc.exitCode === null) {
          proc.kill("SIGINT");
          cancelledThisTrial = true;
        }
        const exited = await Promise.race([proc.exited.then(() => true), Bun.sleep(10_000).then(() => false)]);
        if (!exited) {
          proc.kill("SIGKILL");
          await proc.exited;
        }
        expect(exited, `${tag}: fx ask did not exit\n${traceTail(f.tracePath, 20)}`).toBe(true);

        if (cancelledThisTrial && chatRequests.length === 1) {
          sawCancelledTrial += 1;
          const resumed = await runAsk(
            ["--json", "--full-access", "--resume", "last", "--", "Go on."],
            f,
            gw,
            { FX_HOME: join(f.home, ".fx"), FX_SOUND: "0", FX_PERMISSION_MODE: "full-access", FX_TRACE: "1" },
          );
          expect(resumed.code, `${tag}: resume failed stderr=${resumed.stderr}`).toBe(0);
        }

        const req1 = chatRequests[1];
        const diag = `${tag} (perm=${perm.join(",")} dur=${JSON.stringify(durations)} delay=${cancelDelayMs}ms) ${formatCancelDiag(tag, f, shellLabels, req1, reissued)}`;
        expect(req1, `${diag}: missing follow-up request`).toBeDefined();

        const calls = gwToolCalls(req1!);
        const results = gwToolResults(req1!);
        const callIds = calls.map((c) => c.toolCallId);
        const resultIds = results.map((r) => r.toolCallId);

        expect(new Set(callIds).size, `${diag}: duplicate tool-call IDs`).toBe(callIds.length);
        expect(new Set(resultIds).size, `${diag}: duplicate tool-result IDs`).toBe(resultIds.length);
        expect(callIds, `${diag}: tool-call and tool-result IDs must match 1:1 in order`).toEqual(resultIds);
        assertSubsequence(callIds, allCallIds, diag);
        assertSubsequence(resultIds, allCallIds, diag);

        const startedLabels = shellLabels.filter((l) => existsSync(join(f.markers, `${l}.log`)));
        expect(startedLabels.length, `${diag}: expected at least one started shell`).toBeGreaterThanOrEqual(1);
        const resultById = new Map(results.map((r) => [r.toolCallId, r]));
        for (const l of startedLabels) {
          const count = readLogLines(f, l);
          expect(count, `${diag}: started shell ${l} ran ${count} times`).toBe(1);
          expect(resultById.has(`call_${l}`), `${diag}: started shell call_${l} missing from follow-up request`).toBe(true);
        }
        expect(reissued, `${diag}: gateway re-issued missing calls`).toEqual([]);

        for (const r of results) {
          if (r.toolName !== "shell") continue;
          const l = r.toolCallId.replace(/^call_/, "");
          if (r.outputType !== "error-text" && r.outputText.includes(`DONE_${l}`)) sawCompleted += 1;
          if (r.outputType === "error-text" && r.outputText.includes("aborted by user")) sawAborted += 1;
        }
      } finally {
        if (proc && proc.exitCode === null) {
          try { proc.kill("SIGKILL"); } catch {}
          await proc.exited;
        }
        gw.stop();
        cleanupFixture(f);
      }
    }

    expect(sawCancelledTrial, "expected most fuzz trials to cancel mid-step").toBeGreaterThanOrEqual(10);
    expect(sawCompleted, "expected at least one completed shell outcome across fuzz trials").toBeGreaterThanOrEqual(1);
    expect(sawAborted, "expected at least one aborted shell outcome across fuzz trials").toBeGreaterThanOrEqual(1);
  }, 180_000);

  tTui("T_pending_steer_frame: consumed 12-line steer during 12 running shells keeps Still running, blank gap, and Working phase", async () => {
    const f = createFixture("pending-steer-frame");
    const tapePath = join(f.home, "session.fxtape");
    const assistantLine1 = "ASSISTANT_BATCH_INTRO_ALPHA";
    const assistantLine2 = "ASSISTANT_BATCH_INTRO_BETA";
    const calls = Array.from({ length: 12 }, (_, i) => {
      const k = String(i + 1).padStart(2, "0");
      return shellCall(
        `ps_${k}`,
        `seq 1 40; echo start_${k}; ${gatedCmd(f, `ps_${k}`, "rel_ps", `DONE_${k}`, 600)}`,
      );
    });
    const gw = startFakeGateway([
      fakeGatewayFinalText("WARMUP_REPLY_OK"),
      sseCalls(calls, `${assistantLine1}\n${assistantLine2}`),
      fakeGatewayFinalText("STEER_ACK_DONE"),
    ]);
    let s: TmuxSession | undefined;
    try {
      s = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        cwd: f.workspace,
        width: 98,
        height: 27,
        isolated: true,
        remainOnExit: true,
        stderrPath: f.stderrPath,
        env: fxEnv(f, gw, {
          FX_PERMISSION_MODE: "full-access",
          FX_RECORD: tapePath,
          FX_DEBUG_RECORD_SILENT_BANNER: "1",
          FX_TEST_STEER_YIELD_GRACE_MS: "0",
          FX_TRACE_SCOPES: "scroll,render,frame_plan,frame_commit,tool,worker,mailbox,agent,input",
        }),
      });
      await s.waitForComposer(TIMEOUT);
      await s.sendText("Warmup turn.");
      await s.waitForReplyAndTurnEnd("WARMUP_REPLY_OK", TIMEOUT);

      await s.sendText("Run 12 shell commands.");
      await waitForCondition(
        () => calls.every((_, i) => existsSync(join(f.markers, `ps_${String(i + 1).padStart(2, "0")}.ready`))),
        TIMEOUT,
      );
      await s.waitForPane((p) => p.includes("Running"), TIMEOUT);

      const steerLines = Array.from({ length: 12 }, (_, i) => `STEER_LINE_${String(i + 1).padStart(2, "0")}`).join("\n") + "\n";
      await s.pasteText(steerLines);
      await s.sendKeys("Enter");

      await s.waitForReplyAndTurnEnd("STEER_ACK_DONE", TIMEOUT);
      releaseGates(f);
      await s.sendKeys("C-d");
      await waitForCondition(() => !s!.isPaneAlive(), 5_000);
      expect(readStderr(f), `stderr not empty (trace=${f.tracePath})`).toBe("");

      const frames = replayTapeStdoutFrames(f, tapePath, "T_pending_steer_frame");
      expect(
        frames.some((fr) => fr.rows.some((r) => r.includes("Still running"))),
        `T_pending_steer_frame: never saw Still running in ${frames.length} frames (trace=${f.tracePath})`,
      ).toBe(true);
      // Deterministic entry into the undrained pending_feedback window is pinned by the Zig wire test in src/core/app/app_render_runtime.zig.
      assertPendingCardFrameStability({
        frames,
        cardMarker: "STEER_LINE_01",
        label: "T_pending_steer_frame",
        tracePath: f.tracePath,
        requireCardSeen: true,
      });
    } finally {
      releaseGates(f);
      gw.stop();
      if (s) await s.kill();
      cleanupFixture(f);
    }
  }, 60_000);
});

describe("step wait budget and mail yield interaction", () => {
  type BudgetCall = { id: string; name: string; input: Record<string, unknown> };
  const BUDGET_MODELS = [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];

  function budgetPrng(seed: number): () => number {
    let state = seed >>> 0;
    return () => {
      state = (state + 0x6d2b79f5) >>> 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }

  function createBudgetFixture(tag: string): Fixture {
    const f = createFixture(`swb-${tag}`);
    writeFileSync(join(f.home, ".fx", "settings.json"), '{"session_titles":false}\n');
    writeFileSync(join(f.workspace, "note.txt"), "NOTE_OK\n");

    const holdScript = join(f.markers, "hold.sh");
    writeFileSync(
      holdScript,
      [
        "#!/bin/sh",
        'name="$1"',
        'printf \'%s\\n\' "$$" > ".m/$name.pid.tmp" && mv ".m/$name.pid.tmp" ".m/$name.pid"',
        ': > ".m/$name.ready"',
        "exec sleep 60",
      ].join("\n") + "\n",
    );
    chmodSync(holdScript, 0o755);

    const shortScript = join(f.markers, "short.sh");
    writeFileSync(
      shortScript,
      [
        "#!/bin/sh",
        'idx="$1"',
        'dur="$2"',
        'printf \'%s\\n\' "$$" > ".m/short_$idx.pid.tmp" && mv ".m/short_$idx.pid.tmp" ".m/short_$idx.pid"',
        'sleep "$dur"',
        'printf \'DONE_%s\\n\' "$idx"',
        'printf \'DONE\\n\' > ".m/done_$idx"',
      ].join("\n") + "\n",
    );
    chmodSync(shortScript, 0o755);

    return f;
  }

  function budgetEnv(
    f: Fixture,
    budgetMs: number,
    overrides: Record<string, string | undefined> = {},
  ): Record<string, string | undefined> {
    return {
      FX_HOME: join(f.home, ".fx"),
      FX_SOUND: "0",
      FX_PERMISSION_MODE: "full-access",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_TEST_STEP_WAIT_BUDGET_MS: String(budgetMs),
      FX_TRACE: "1",
      FX_TRACE_LOG: f.tracePath,
      ...overrides,
    };
  }

  const runShell = (id: string, command: string, yieldMs: number): BudgetCall => ({
    id,
    name: "shell",
    input: { action: "run", command, yield_time_ms: yieldMs, profile: "clean" },
  });

  const interactShell = (id: string, sessionId: string, yieldMs: number): BudgetCall => ({
    id,
    name: "shell",
    input: { action: "interact", session_id: sessionId, yield_time_ms: yieldMs },
  });

  const stopShell = (id: string, sessionId: string): BudgetCall => ({
    id,
    name: "shell",
    input: { action: "stop", session_id: sessionId, force: true },
  });

  const readNote = (id: string): BudgetCall => ({
    id,
    name: "read_file",
    input: { path: "note.txt" },
  });

  function isAuxRequest(rawBody: string): boolean {
    return isSubagentReq(rawBody) || rawBody.includes("Generate a short title");
  }

  function assistantToolCallIds(rawBody: string): string[] {
    const ids: string[] = [];
    for (const msg of JSON.parse(rawBody).prompt ?? []) {
      if (msg?.role !== "assistant" || !Array.isArray(msg.content)) continue;
      for (const part of msg.content) {
        if (part?.type === "tool-call") ids.push(String(part.toolCallId ?? ""));
      }
    }
    return ids;
  }

  function parseShellJson(rawOutput: unknown, label: string): Record<string, unknown> {
    try {
      return parseToolResultJson<Record<string, unknown>>(rawOutput);
    } catch (err) {
      throw new Error(`${label}: expected JSON shell result, got ${JSON.stringify(contentText(rawOutput))} (${String(err)})`);
    }
  }

  function traceTimestampMs(raw: string): number {
    const space = raw.indexOf(" ");
    expect(space, `missing timestamp in trace line: ${raw}`).toBeGreaterThan(0);
    return Number(raw.slice(0, space));
  }

  function recordedMarkerPids(f: Fixture): Array<{ file: string; pid: number }> {
    if (!existsSync(f.markers)) return [];
    const out: Array<{ file: string; pid: number }> = [];
    for (const entry of readdirSync(f.markers)) {
      if (!entry.endsWith(".pid")) continue;
      const pid = readPid(join(f.markers, entry));
      if (pid !== null) out.push({ file: entry, pid });
    }
    return out;
  }

  function killAndCleanupBudgetFixture(f: Fixture): void {
    releaseGates(f);
    for (const { pid } of recordedMarkerPids(f)) {
      if (processAlive(pid)) {
        try { process.kill(pid, "SIGKILL"); } catch {}
      }
    }
    cleanupFixture(f);
  }

  function readTraceText(f: Fixture): string {
    return existsSync(f.tracePath) ? readFileSync(f.tracePath, "utf8") : "";
  }

  test("fx ask step wait budget clamps repeated interact, preserves completed at zero budget, excludes reviewer delay, and resets next step", async () => {
    // Subcase A: repeated same-session interact calls are clamped to the step budget.
    {
      const f = createBudgetFixture("a-clamp");
      f.pids.push(join(f.markers, "a1.pid"));
      const reqs: string[] = [];
      let step1SentAt = 0;
      let step1WallMs = 0;
      const gw = startDynamicFakeGateway((raw) => {
        if (isAuxRequest(raw)) return fakeGatewayFinalText("title");
        reqs.push(raw);
        if (reqs.length === 1) {
          step1SentAt = Date.now();
          return sseCalls([
            runShell("a_run", "sh .m/hold.sh a1", 100),
            interactShell("a_int1", "shell-1", 30_000),
            interactShell("a_int2", "shell-1", 30_000),
            interactShell("a_int3", "shell-1", 30_000),
          ]);
        }
        if (reqs.length === 2) {
          step1WallMs = Date.now() - step1SentAt;
          return sseCalls([stopShell("a_stop", "shell-1")]);
        }
        return fakeGatewayFinalText("DONE");
      });
      try {
        const res = await runAsk(["--json", "--full-access", "Run and wait."], f, gw, budgetEnv(f, 2_000));
        expect(res.code, `subcase A exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
        expect(reqs.length, "subcase A expected 3 requests").toBe(3);
        expect(step1WallMs, `subcase A step 1 wall=${step1WallMs}ms`).toBeLessThan(3_500);
        const results = gwToolResults(reqs[1]!);
        expect(results.map((r) => r.toolCallId)).toEqual(["a_run", "a_int1", "a_int2", "a_int3"]);
        for (const r of results) {
          expect(r.outputText, `subcase A busy on ${r.toolCallId}`).not.toContain("ExecutionBusy");
        }
        expect(readTraceText(f), "subcase A trace ExecutionBusy").not.toContain("ExecutionBusy");
        for (const id of ["a_int1", "a_int2", "a_int3"]) {
          const r = results.find((x) => x.toolCallId === id)!;
          const parsed = parseShellJson(r.rawOutput, `subcase A ${id}`);
          expect(parsed.state, `subcase A ${id}`).toBe("running");
        }
      } finally {
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }

    // Subcase B: a finished command interacted with at zero remaining budget returns completed, never running.
    {
      const f = createBudgetFixture("b-zero");
      f.pids.push(join(f.markers, "b1.pid"));
      const reqs: string[] = [];
      let sid1 = "";
      let sid2 = "";
      let step2SentAt = 0;
      let step2WallMs = 0;
      let gwError: unknown;
      const gw = startDynamicFakeGateway(async (raw) => {
        if (isAuxRequest(raw)) return fakeGatewayFinalText("title");
        reqs.push(raw);
        if (reqs.length === 1) {
          return sseCalls([
            runShell("b_hold", "sh .m/hold.sh b1", 100),
            runShell("b_zero", gatedCmd(f, "bz", "bz.go", "DONE_ZERO", 400), 0),
          ]);
        }
        if (reqs.length === 2) {
          try {
            const byId = new Map(gwToolResults(raw).map((r) => [r.toolCallId, r]));
            const hold = parseShellJson(byId.get("b_hold")!.rawOutput, "subcase B b_hold");
            const zero = parseShellJson(byId.get("b_zero")!.rawOutput, "subcase B b_zero");
            expect(hold.state, "subcase B b_hold state").toBe("running");
            expect(zero.state, "subcase B b_zero state").toBe("running");
            sid1 = String(hold.session_id);
            sid2 = String(zero.session_id);
            releaseGates(f);
            await waitForPath(join(f.markers, "bz.end"), TIMEOUT);
            expect(
              await waitForCondition(() => {
                const pid = readPid(join(f.markers, "bz.pid"));
                return pid !== null && !processAlive(pid);
              }, TIMEOUT, 15),
              "subcase B bz process did not exit",
            ).toBe(true);
          } catch (err) {
            gwError ??= err;
            return fakeGatewayFinalText("ABORT");
          }
          step2SentAt = Date.now();
          // Two interacts on sid1 force a conflict flush that exhausts the 250 ms step budget before b_check runs.
          return sseCalls([
            interactShell("b_burn1", sid1, 30_000),
            interactShell("b_burn2", sid1, 30_000),
            interactShell("b_check", sid2, 30_000),
          ]);
        }
        if (reqs.length === 3) {
          step2WallMs = Date.now() - step2SentAt;
          return sseCalls([stopShell("b_stop", sid1)]);
        }
        return fakeGatewayFinalText("DONE");
      });
      try {
        const res = await runAsk(["--json", "--full-access", "Run gated zero budget."], f, gw, budgetEnv(f, 250));
        if (gwError !== undefined) throw gwError;
        expect(res.code, `subcase B exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
        expect(reqs.length, "subcase B expected 4 requests").toBe(4);
        expect(step2WallMs, `subcase B step 2 wall=${step2WallMs}ms`).toBeLessThan(4_000);
        const byId = new Map(gwToolResults(reqs[2]!).map((r) => [r.toolCallId, r]));
        expect(parseShellJson(byId.get("b_burn1")!.rawOutput, "subcase B b_burn1").state).toBe("running");
        expect(parseShellJson(byId.get("b_burn2")!.rawOutput, "subcase B b_burn2").state).toBe("running");
        const check = parseShellJson(byId.get("b_check")!.rawOutput, "subcase B b_check");
        expect(check.state, `subcase B b_check=${JSON.stringify(check)}`).toBe("completed");
        expect(check.exit_code, "subcase B b_check exit_code").toBe(0);
        expect(String(check.output_delta ?? ""), "subcase B b_check output").toContain("DONE_ZERO");
        expect(check.steering_notice, "subcase B b_check steering_notice").toBeUndefined();
      } finally {
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }

    // Subcase C: auto-classifier reviewer delay does not count toward the step wait budget.
    {
      const f = createBudgetFixture("c-reviewer");
      const reqs: string[] = [];
      let classifierStartedAt: number | undefined;
      let classifierEndedAt = 0;
      const gw = startDynamicFakeGateway(
        (raw) => {
          if (isAuxRequest(raw)) return fakeGatewayFinalText("title");
          reqs.push(raw);
          if (reqs.length === 1) {
            return sseCalls([
              runShell("c_rev", 'sh -c \'sleep 0.25; printf "AFTER_REV\\n"; : > .m/rev.ok\'', 30_000),
            ]);
          }
          return fakeGatewayFinalText("DONE");
        },
        {
          models: BUDGET_MODELS,
          classifierResponses: Array.from({ length: 4 }, (_, idx) => async () => {
            classifierStartedAt ??= Date.now();
            await Bun.sleep(500);
            classifierEndedAt = Date.now();
            return fakeGatewayPermissionDecision("clear", `budget_rev_${idx + 1}`);
          }),
        },
      );
      try {
        const res = await runAsk(
          ["--json", "--auto", "Run reviewed command."],
          f,
          gw,
          budgetEnv(f, 700, { FX_PERMISSION_MODE: "auto", VERCEL_OIDC_TOKEN: undefined }),
        );
        expect(res.code, `subcase C exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
        expect(gw.classifierRequests.length, "subcase C must invoke auto classifier").toBeGreaterThanOrEqual(1);
        expect(classifierStartedAt, "subcase C classifier did not run").toBeDefined();
        expect(classifierEndedAt - classifierStartedAt!, "subcase C classifier delay").toBeGreaterThanOrEqual(450);
        const byId = new Map(gwToolResults(reqs[1]!).map((r) => [r.toolCallId, r]));
        const rev = parseShellJson(byId.get("c_rev")!.rawOutput, "subcase C c_rev");
        expect(rev.state, `subcase C c_rev=${JSON.stringify(rev)}`).toBe("completed");
        expect(rev.exit_code, "subcase C c_rev exit_code").toBe(0);
        expect(String(rev.output_delta ?? ""), "subcase C c_rev output").toContain("AFTER_REV");
        const events = parseTrace(f.tracePath);
        const startEv = events.find((e) => e.event === "execution_start" && e.fields.call_id === "c_rev");
        const endEv = events.find((e) => e.event === "execution_result" && e.fields.call_id === "c_rev");
        expect(startEv, `subcase C missing execution_start\n${traceTail(f.tracePath)}`).toBeDefined();
        expect(endEv, `subcase C missing execution_result\n${traceTail(f.tracePath)}`).toBeDefined();
        const execMs = traceTimestampMs(endEv!.raw) - traceTimestampMs(startEv!.raw);
        expect(execMs, `subcase C execMs=${execMs}`).toBeGreaterThanOrEqual(200);
        expect(execMs, `subcase C execMs=${execMs}`).toBeLessThan(1_000);
      } finally {
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }

    // Subcase D: budget resets on the next step and non-command read_file is excluded.
    {
      const f = createBudgetFixture("d-reset");
      f.pids.push(join(f.markers, "d1.pid"));
      const reqs: string[] = [];
      let step1SentAt = 0;
      let step1WallMs = 0;
      const gw = startDynamicFakeGateway((raw) => {
        if (isAuxRequest(raw)) return fakeGatewayFinalText("title");
        reqs.push(raw);
        if (reqs.length === 1) {
          step1SentAt = Date.now();
          return sseCalls([
            runShell("d_hold", "sh .m/hold.sh d1", 30_000),
            readNote("d_read"),
          ]);
        }
        if (reqs.length === 2) {
          step1WallMs = Date.now() - step1SentAt;
          return sseCalls([
            runShell("d_step2", 'sleep 0.2; printf "STEP2_OK\\n"', 30_000),
            stopShell("d_stop", "shell-1"),
          ]);
        }
        return fakeGatewayFinalText("DONE");
      });
      try {
        const res = await runAsk(["--json", "--full-access", "Exhaust then reset."], f, gw, budgetEnv(f, 400));
        expect(res.code, `subcase D exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
        expect(reqs.length, "subcase D expected 3 requests").toBe(3);
        expect(step1WallMs, `subcase D step 1 wall=${step1WallMs}ms`).toBeLessThan(4_000);
        const step1ById = new Map(gwToolResults(reqs[1]!).map((r) => [r.toolCallId, r]));
        expect(parseShellJson(step1ById.get("d_hold")!.rawOutput, "subcase D d_hold").state).toBe("running");
        expect(step1ById.get("d_read")!.outputText, "subcase D d_read").toContain("NOTE_OK");
        const step2ById = new Map(gwToolResults(reqs[2]!).map((r) => [r.toolCallId, r]));
        const step2 = parseShellJson(step2ById.get("d_step2")!.rawOutput, "subcase D d_step2");
        expect(step2.state, `subcase D d_step2=${JSON.stringify(step2)}`).toBe("completed");
        expect(step2.exit_code, "subcase D d_step2 exit_code").toBe(0);
        expect(String(step2.output_delta ?? ""), "subcase D d_step2 output").toContain("STEP2_OK");
      } finally {
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }

    // Subcase E: early mail yield during a long wait + same-step interact re-wait stays bounded with no ExecutionBusy.
    {
      const f = createBudgetFixture("e-mail-yield");
      f.pids.push(join(f.markers, "e1.pid"));
      const parentReqs: Array<{ raw: string; at: number }> = [];
      const workerHold = heldFakeGatewayFinalText();
      let workerStarted = false;
      let askDone = false;
      let step2SentAt = 0;
      let step2WallMs = 0;
      const gw = startDynamicFakeGateway(
        (raw) => {
          if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
          if (isSubagentReq(raw)) {
            workerStarted = true;
            return workerHold.response;
          }
          parentReqs.push({ raw, at: Date.now() });
          if (parentReqs.length === 1) {
            return sseCalls([
              { id: "e_spawn", name: "subagent", input: { action: "message", agent: "w1", message: "Report when ready." } },
            ]);
          }
          if (parentReqs.length === 2) {
            step2SentAt = Date.now();
            return sseCalls([
              runShell("e_run", "sh .m/hold.sh e1", 30_000),
              interactShell("e_int", "shell-1", 30_000),
            ]);
          }
          if (parentReqs.length === 3) {
            step2WallMs = Date.now() - step2SentAt;
            return sseCalls([stopShell("e_stop", "shell-1")]);
          }
          return fakeGatewayFinalText("DONE");
        },
        { classifierDecision: "clear", models: BUDGET_MODELS },
      );

      const askPromise = runAsk(
        ["--json", "--full-access", "Start worker and wait on shell."],
        f,
        gw,
        budgetEnv(f, 1_200, { FX_TEST_STEER_YIELD_GRACE_MS: "100" }),
      ).finally(() => {
        askDone = true;
      });

      try {
        expect(
          await waitForCondition(() => (existsSync(join(f.markers, "e1.ready")) && workerStarted) || askDone, TIMEOUT, 15),
          `subcase E shell/worker never started\n${traceTail(f.tracePath)}`,
        ).toBe(true);
        if (!askDone) {
          await Bun.sleep(100);
          workerHold.release("MAIL_YIELD_TOKEN");
        }
        const res = await askPromise;
        expect(res.code, `subcase E exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath)}`).toBe(0);
        expect(parentReqs.length, "subcase E expected 4 parent requests").toBe(4);
        expect(step2WallMs, `subcase E step 2 wall=${step2WallMs}ms`).toBeLessThan(5_000);
        expect(parentReqs[2]!.raw, "subcase E missing worker report").toContain("MAIL_YIELD_TOKEN");
        const step2Results = gwToolResults(parentReqs[2]!.raw);
        for (const r of step2Results) {
          expect(r.outputText, `subcase E busy on ${r.toolCallId}`).not.toContain("ExecutionBusy");
        }
        const byId = new Map(step2Results.map((r) => [r.toolCallId, r]));
        expect(parseShellJson(byId.get("e_run")!.rawOutput, "subcase E e_run").state).toBe("running");
        expect(parseShellJson(byId.get("e_int")!.rawOutput, "subcase E e_int").state).toBe("running");
        const trace = readTraceText(f);
        expect(trace, "subcase E trace ExecutionBusy").not.toContain("ExecutionBusy");
        expect(trace, `subcase E expected mail yield trace\n${traceTail(f.tracePath)}`).toContain("yielded for steering");
      } finally {
        workerHold.dispose();
        await askPromise.catch(() => {});
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }
  }, 60_000);

  test("fx ask step wait budget outside fuzz: 20 fixed-seed randomized steps stay within budget and never mark finished commands running", async () => {
    const rng = budgetPrng(0x5c3a91e7);
    let sawZeroBudgetCompleted = 0;

    for (let trial = 0; trial < 20; trial += 1) {
      const f = createBudgetFixture(`fuzz-t${trial}`);
      const pinned = trial < 5;
      const budgetMs = 1_300 + Math.floor(rng() * 501);
      const calls: BudgetCall[] = [];
      const expectedShortTokenByCallId = new Map<string, string>();
      const targetSidByCallId = new Map<string, string>();

      const addHold = (id: string, yieldMs: number, holdName: string) => {
        f.pids.push(join(f.markers, `${holdName}.pid`));
        calls.push(runShell(id, `sh .m/hold.sh ${holdName}`, yieldMs));
      };
      const addShort = (id: string, idx: number, yieldMs: number) => {
        f.pids.push(join(f.markers, `short_${idx}.pid`));
        expectedShortTokenByCallId.set(id, `DONE_${idx}`);
        calls.push(runShell(id, `sh .m/short.sh ${idx} 0.05`, yieldMs));
      };
      const addInteract = (id: string, sid: string) => {
        targetSidByCallId.set(id, sid);
        calls.push(interactShell(id, sid, 30_000));
      };

      if (pinned) {
        addHold(`t${trial}_h1`, 30_000, "h1");
        // yield_time_ms=0 publishes shell-2 running so its terminal snapshot remains available for interact after exit.
        addShort(`t${trial}_s2`, 2, 0);
        addInteract(`t${trial}_i1`, "shell-1");
        addInteract(`t${trial}_i2`, "shell-2");
        expectedShortTokenByCallId.set(`t${trial}_i2`, "DONE_2");
      } else {
        const totalCalls = 2 + Math.floor(rng() * 4);
        const restCount = totalCalls - 1;
        const interactCount = 1 + Math.floor(rng() * Math.min(3, restCount));
        addHold(`t${trial}_h1`, 30_000, "h1");

        const rest: BudgetCall[] = [];
        for (let k = 0; k < interactCount; k += 1) {
          const id = `t${trial}_i${k + 1}`;
          targetSidByCallId.set(id, "shell-1");
          rest.push(interactShell(id, "shell-1", 30_000));
        }
        let nextShell = 2;
        for (let k = interactCount; k < restCount; k += 1) {
          const pick = rng();
          if (pick < 0.4) {
            rest.push(readNote(`t${trial}_r${k}`));
          } else if (pick < 0.75) {
            const idx = nextShell;
            nextShell += 1;
            const id = `t${trial}_s${idx}`;
            f.pids.push(join(f.markers, `short_${idx}.pid`));
            expectedShortTokenByCallId.set(id, `DONE_${idx}`);
            rest.push(runShell(id, `sh .m/short.sh ${idx} 0.05`, 30_000));
          } else {
            const idx = nextShell;
            nextShell += 1;
            f.pids.push(join(f.markers, `h${idx}.pid`));
            rest.push(runShell(`t${trial}_h${idx}`, `sh .m/hold.sh h${idx}`, 30_000));
          }
        }
        for (let i = rest.length - 1; i > 0; i -= 1) {
          const j = Math.floor(rng() * (i + 1));
          const tmp = rest[i]!;
          rest[i] = rest[j]!;
          rest[j] = tmp;
        }
        calls.push(...rest);
      }

      const longHoldWaits = calls.filter(
        (c) =>
          c.name === "shell" &&
          c.input.yield_time_ms === 30_000 &&
          ((c.input.action === "run" && c.input.command === "sh .m/hold.sh h1") ||
            (c.input.action === "interact" && c.input.session_id === "shell-1")),
      ).length;
      expect(longHoldWaits, `trial=${trial} expected >= 2 long-yield waits on shell-1`).toBeGreaterThanOrEqual(2);

      const reqs: string[] = [];
      let step1SentAt = 0;
      let step1WallMs = 0;
      const gw = startDynamicFakeGateway((raw) => {
        if (isAuxRequest(raw)) return fakeGatewayFinalText("title");
        reqs.push(raw);
        if (reqs.length === 1) {
          step1SentAt = Date.now();
          return sseCalls(calls);
        }
        if (reqs.length === 2) {
          step1WallMs = Date.now() - step1SentAt;
          const latestStateBySid = new Map<string, string>();
          for (const r of gwToolResults(raw)) {
            if (r.toolName !== "shell" || r.outputType === "error-text" || r.outputType === "execution-denied") continue;
            try {
              const parsed = parseToolResultJson<Record<string, unknown>>(r.rawOutput);
              const sid = typeof parsed.session_id === "string" ? parsed.session_id : targetSidByCallId.get(r.toolCallId);
              if (sid && typeof parsed.state === "string") latestStateBySid.set(sid, parsed.state);
            } catch {}
          }
          const toStop = [...latestStateBySid.entries()].filter(([, state]) => state === "running").map(([sid]) => sid);
          if (toStop.length > 0) {
            return sseCalls(toStop.map((sid, idx) => stopShell(`t${trial}_stop${idx}`, sid)));
          }
        }
        return fakeGatewayFinalText("DONE");
      });

      try {
        const res = await runAsk(["--json", "--full-access", "Run fuzz step."], f, gw, budgetEnv(f, budgetMs));
        const diag = `trial=${trial} pinned=${pinned} budget=${budgetMs}ms calls=${calls.map((c) => c.id).join(",")} wall=${step1WallMs}ms`;
        expect(res.code, `${diag} exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 25)}`).toBe(0);
        expect(reqs.length, `${diag} missing follow-up request`).toBeGreaterThanOrEqual(2);
        expect(step1WallMs, `${diag} exceeded step wait budget bound`).toBeLessThan(budgetMs + 1_000);

        const req2 = reqs[1]!;
        const callIds = assistantToolCallIds(req2);
        const results = gwToolResults(req2);
        const expectedIds = calls.map((c) => c.id);
        expect(callIds, `${diag} 1:1 tool-call/tool-result pairing`).toEqual(results.map((r) => r.toolCallId));
        expect(callIds, `${diag} emitted call IDs mismatch`).toEqual(expectedIds);
        expect(readTraceText(f), `${diag} trace ExecutionBusy`).not.toContain("ExecutionBusy");

        const byId = new Map(results.map((r) => [r.toolCallId, r]));
        const pinnedRun2 = pinned ? parseShellJson(byId.get(`t${trial}_s2`)!.rawOutput, `${diag} shell-2 run`) : null;
        for (const r of results) {
          expect(r.outputText, `${diag} busy on ${r.toolCallId}`).not.toContain("ExecutionBusy");
          if (r.toolName !== "shell") continue;
          if (pinned && r.toolCallId === `t${trial}_i2` && pinnedRun2?.state === "completed") continue;
          const parsed = parseShellJson(r.rawOutput, `${diag} ${r.toolCallId}`);
          if (parsed.state === "completed") {
            expect(parsed.exit_code, `${diag} ${r.toolCallId} exit_code`).toBe(0);
            const token = expectedShortTokenByCallId.get(r.toolCallId);
            expect(token, `${diag} unexpected completed shell ${r.toolCallId}`).toBeDefined();
            const output =
              pinned && r.toolCallId === `t${trial}_i2`
                ? `${String(pinnedRun2?.output_delta ?? "")}${String(parsed.output_delta ?? "")}`
                : String(parsed.output_delta ?? "");
            expect(output, `${diag} ${r.toolCallId} output`).toContain(token!);
          }
        }

        if (pinned && pinnedRun2) {
          const int2Res = byId.get(`t${trial}_i2`)!;
          if (pinnedRun2.state === "running") {
            expect(existsSync(join(f.markers, "done_2")), `${diag} shell-2 did not finish before step end`).toBe(true);
            const int2 = parseShellJson(int2Res.rawOutput, `${diag} shell-2 interact`);
            expect(int2.state, `${diag} finished shell-2 interact must be completed`).toBe("completed");
            expect(int2.exit_code, `${diag} shell-2 interact exit_code`).toBe(0);
            const combined = `${String(pinnedRun2.output_delta ?? "")}${String(int2.output_delta ?? "")}`;
            expect(combined, `${diag} shell-2 interact output`).toContain("DONE_2");
            sawZeroBudgetCompleted += 1;
          } else {
            expect(pinnedRun2.state, `${diag} shell-2 run state`).toBe("completed");
            expect(String(pinnedRun2.output_delta ?? ""), `${diag} shell-2 run output`).toContain("DONE_2");
          }
        }

        const allDead = await waitForCondition(
          () => recordedMarkerPids(f).every(({ pid }) => !processAlive(pid)),
          3_000,
          20,
        );
        expect(
          allDead,
          `${diag} stray PIDs alive after stop: ${JSON.stringify(recordedMarkerPids(f).filter(({ pid }) => processAlive(pid)))}`,
        ).toBe(true);
      } finally {
        gw.stop();
        killAndCleanupBudgetFixture(f);
      }
    }

    expect(sawZeroBudgetCompleted, "expected at least 4 pinned trials to observe completed shell-2 at zero budget").toBeGreaterThanOrEqual(4);
  }, 180_000);
});

const EARLY_BIN = process.env.FX_TEST_BIN ?? FX_BIN;
const EARLY_TRACE_SCOPES = "agent,early,tool,worker,shell,managed-execution,interrupt,permission,session,subagent,input,mailbox";
const EARLY_WAIT_MS = 1_500;
const EARLY_NEG_POLL_MS = 150;

function detectEarlyBuildChannel(bin: string): string | null {
  if (!existsSync(bin)) return null;
  const home = createIsolatedTestHome();
  try {
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), "{}\n");
    const res = bunSpawnFxSync(["status", "--json"], {
      bin,
      cwd: home,
      env: fxChildEnv({ HOME: home, FX_HOME: join(home, ".fx"), FX_SOUND: "0", FX_DISABLE_KEYCHAIN: "1", FX_AUTO_UPGRADE: "0" }),
      stdout: "pipe",
      stderr: "pipe",
    });
    if (res.exitCode !== 0) return null;
    const parsed = JSON.parse(res.stdout.toString());
    return typeof parsed.build_channel === "string" ? parsed.build_channel : null;
  } catch {
    return null;
  } finally {
    cleanupIsolatedTestHome(home);
  }
}

const EARLY_BUILD_CHANNEL = detectEarlyBuildChannel(EARLY_BIN);
const EARLY_IS_DEV = EARLY_BUILD_CHANNEL === "dev";

type EarlySseWriter = {
  send: (event: object) => void;
  sendRaw: (chunk: string) => void;
  close: () => void;
  abort: (err?: unknown) => void;
};

function streamedSse(drive: (w: EarlySseWriter) => Promise<void> | void): Response {
  const encoder = new TextEncoder();
  let closed = false;
  let keepAlive: ReturnType<typeof setInterval> | undefined;
  const stopKeepAlive = () => {
    if (keepAlive !== undefined) clearInterval(keepAlive);
    keepAlive = undefined;
  };
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        const w: EarlySseWriter = {
          send(event) {
            if (closed) return;
            try { controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`)); } catch { closed = true; stopKeepAlive(); }
          },
          sendRaw(chunk) {
            if (closed) return;
            try { controller.enqueue(encoder.encode(chunk)); } catch { closed = true; stopKeepAlive(); }
          },
          close() {
            if (closed) return;
            closed = true;
            stopKeepAlive();
            try { controller.enqueue(encoder.encode("data: [DONE]\n\n")); } catch {}
            try { controller.close(); } catch {}
          },
          abort(err) {
            if (closed) return;
            closed = true;
            stopKeepAlive();
            try { controller.error(err ?? new Error("stream aborted")); } catch {}
          },
        };
        keepAlive = setInterval(() => {
          if (closed) return;
          try { controller.enqueue(encoder.encode(": hold\n\n")); } catch { closed = true; stopKeepAlive(); }
        }, 100);
        Promise.resolve(drive(w)).then(
          () => w.close(),
          (err) => w.abort(err),
        );
      },
      cancel() {
        closed = true;
        stopKeepAlive();
      },
    }),
    { headers: { "content-type": "text/event-stream", "cache-control": "no-cache" } },
  );
}

function spacedJson(fields: Record<string, unknown>): string {
  return `{${Object.entries(fields).map(([k, v]) => `${JSON.stringify(k)}: ${JSON.stringify(v)}`).join(", ")}}`;
}

function sendStreamedToolCall(w: EarlySseWriter, id: string, name: string, input: string | Record<string, unknown>): void {
  const delta = typeof input === "string" ? input : JSON.stringify(input);
  w.send({ type: "tool-input-start", id, toolName: name });
  w.send({ type: "tool-input-delta", id, delta });
  w.send({ type: "tool-input-end", id });
  w.send({ type: "tool-call", toolCallId: id, toolName: name, input });
}

function createEarlyFixture(tag: string, settings: Record<string, unknown> = {}): Fixture {
  const f = createFixture(`es-${tag}`);
  writeFileSync(join(f.home, ".fx", "settings.json"), `${JSON.stringify({ session_titles: false, ...settings })}\n`);
  return f;
}

function earlyGatedCmd(f: Fixture, name: string, gate: string, tok: string, steps = 400): string {
  f.pids.push(join(f.markers, `${name}.pid`));
  f.releases.push(join(f.markers, gate));
  return [
    `printf %s $$ > .m/${name}.pid.tmp && mv .m/${name}.pid.tmp .m/${name}.pid`,
    `echo x >> .m/${name}.count`,
    `: > .m/${name}.started.tmp && mv .m/${name}.started.tmp .m/${name}.started`,
    `i=0; while [ $i -lt ${steps} ] && [ ! -f .m/${gate} ]; do sleep 0.02; i=$((i+1)); done`,
    `echo ${tok}`,
    `: > .m/${name}.end`,
  ].join("; ");
}

function earlyFastCmd(f: Fixture, name: string, tok: string, extraPrefix = ""): string {
  f.pids.push(join(f.markers, `${name}.pid`));
  return [
    ...(extraPrefix ? [extraPrefix] : []),
    `printf %s $$ > .m/${name}.pid.tmp && mv .m/${name}.pid.tmp .m/${name}.pid`,
    `echo x >> .m/${name}.count`,
    `: > .m/${name}.started.tmp && mv .m/${name}.started.tmp .m/${name}.started`,
    `echo ${tok}`,
    `: > .m/${name}.end`,
  ].join("; ");
}

function earlyEnv(f: Fixture, gw: Gateway, overrides: Record<string, string | undefined> = {}): Record<string, string | undefined> {
  return fxEnv(f, gw, {
    FX_HOME: join(f.home, ".fx"),
    FX_SOUND: "0",
    FX_TRACE: "1",
    FX_TRACE_SCOPES: EARLY_TRACE_SCOPES,
    FX_TEST_SKIP_ONBOARDING: "1",
    ...overrides,
  });
}

function runEarlyAsk(args: string[], f: Fixture, gw: Gateway, overrides: Record<string, string | undefined> = {}) {
  return runFx(["ask", ...args], {
    bin: EARLY_BIN,
    cwd: f.workspace,
    env: earlyEnv(f, gw, overrides),
    timeoutMs: TIMEOUT,
  });
}

function countTraceEvents(tracePath: string, eventName: string): number {
  return parseTrace(tracePath).filter((e) => e.event === eventName).length;
}

function assistantToolCalls(rawBody: string): Array<{ toolCallId: string; toolName: string }> {
  const out: Array<{ toolCallId: string; toolName: string }> = [];
  for (const m of JSON.parse(rawBody).prompt ?? []) {
    if (m?.role !== "assistant" || !Array.isArray(m.content)) continue;
    for (const p of m.content) {
      if (p?.type !== "tool-call") continue;
      out.push({ toolCallId: String(p.toolCallId ?? ""), toolName: String(p.toolName ?? "") });
    }
  }
  return out;
}

describe.skipIf(!EARLY_IS_DEV)("[dev-experiment:early_start] early tool start v1", () => {
  test("two shell run calls with spaced JSON start call 0 before finish and run each once", async () => {
    const f = createEarlyFixture("two-spaced");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_C0_OK");
    const c1Cmd = fastCmd(f, "c1", "ES_C1_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_c0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_c1", toolName: "shell" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
          const c1Input = spacedJson({ action: "run", command: c1Cmd, yield_time_ms: 30_000 });
          w.send({ type: "tool-input-delta", id: "es_c1", delta: c1Input });
          w.send({ type: "tool-input-end", id: "es_c1" });
          w.send({ type: "tool-call", toolCallId: "es_c1", toolName: "shell", input: c1Input });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_TWO_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run two commands."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `expected call 0 to start while SSE stream stayed open\n${diag}`).toBe(true);
      expect(readCount(f, "c0"), diag).toBe(1);
      expect(readCount(f, "c1"), diag).toBe(1);
      expect(chatReqs.length, diag).toBe(2);
      const results = new Map(gwToolResults(chatReqs[1]!).map((r) => [r.toolCallId, r]));
      expect(results.get("es_c0")?.outputText, diag).toContain("ES_C0_OK");
      expect(results.get("es_c1")?.outputText, diag).toContain("ES_C1_OK");
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
      expect(countTraceEvents(f.tracePath, "early_carried"), diag).toBe(0);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("single shell run call with trailing text does not start early", async () => {
    const f = createEarlyFixture("trailing-text");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyFastCmd(f, "c0", "ES_TEXT_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_t0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "text-start", id: "txt_1" });
          w.send({ type: "text-delta", id: "txt_1", delta: "done" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_NEG_POLL_MS, 10);
          w.send({ type: "text-end", id: "txt_1" });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_TEXT_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run one command."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `trailing text must not start call 0 early\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readCount(f, "c0"), diag).toBe(1);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("contiguous prefix blocks shell run after edit_file until finish", async () => {
    const f = createEarlyFixture("prefix");
    const target = join(f.workspace, "target.txt");
    writeFileSync(target, "BEFORE\n");
    const c1Started = join(f.markers, "c1.started");
    const c1Cmd = earlyFastCmd(f, "c1", "ES_PREFIX_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_p0", "edit_file", { path: "target.txt", old_string: "BEFORE", new_string: "AFTER" });
          sendStreamedToolCall(w, "es_p1", "shell", spacedJson({ action: "run", command: c1Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_p2", toolName: "read_file" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c1Started), EARLY_NEG_POLL_MS, 10);
          const p2Input = JSON.stringify({ path: "target.txt" });
          w.send({ type: "tool-input-delta", id: "es_p2", delta: p2Input });
          w.send({ type: "tool-input-end", id: "es_p2" });
          w.send({ type: "tool-call", toolCallId: "es_p2", toolName: "read_file", input: { path: "target.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_PREFIX_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Edit, run, read."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `shell after edit_file must not start early\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readFileSync(target, "utf8"), diag).toBe("AFTER\n");
      expect(readCount(f, "c1"), diag).toBe(1);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("excluded shell forms (tty, interact, stop) and read_file never start early", async () => {
    const f = createEarlyFixture("excluded");
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    const ttyStarted = join(f.markers, "tty.started");
    const ttyCmd = earlyFastCmd(f, "tty", "ES_TTY_OK");
    let ttyStartedBeforeFinish = false;
    const steps: Array<{ id: string; name: string; input: string | Record<string, unknown>; checkMarker?: string }> = [
      { id: "ex_tty", name: "shell", input: spacedJson({ action: "run", tty: true, command: ttyCmd, yield_time_ms: 5_000 }), checkMarker: ttyStarted },
      { id: "ex_int", name: "shell", input: spacedJson({ action: "interact", session_id: "missing-session", chars: "x\n" }) },
      { id: "ex_stp", name: "shell", input: spacedJson({ action: "stop", session_id: "missing-session" }) },
      { id: "ex_rd", name: "read_file", input: spacedJson({ path: "note.txt" }) },
    ];
    let stepIdx = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      const current = steps[stepIdx++];
      if (!current) return fakeGatewayFinalText("ES_EXCL_DONE");
      return streamedSse(async (w) => {
        sendStreamedToolCall(w, current.id, current.name, current.input);
        const followId = `${current.id}_next`;
        w.send({ type: "tool-input-start", id: followId, toolName: "read_file" });
        if (current.checkMarker) {
          ttyStartedBeforeFinish = await waitForCondition(() => existsSync(current.checkMarker!), EARLY_NEG_POLL_MS, 10);
        } else {
          await waitForCondition(() => countTraceEvents(f.tracePath, "early_start") > 0, EARLY_NEG_POLL_MS, 10);
        }
        const followInput = JSON.stringify({ path: "note.txt" });
        w.send({ type: "tool-input-delta", id: followId, delta: followInput });
        w.send({ type: "tool-input-end", id: followId });
        w.send({ type: "tool-call", toolCallId: followId, toolName: "read_file", input: { path: "note.txt" } });
        w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      });
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run excluded calls."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(ttyStartedBeforeFinish, `tty shell must not start early\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("content_filter after call 0 starts early carries call 0 into retry request and json output", async () => {
    const f = createEarlyFixture("refusal");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_REFUSE_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_r0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_r1", toolName: "shell" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
          w.send({ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_REFUSE_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run before refusal."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `expected call 0 to start before content_filter\n${diag}`).toBe(true);
      expect(chatReqs.length, diag).toBeGreaterThanOrEqual(2);
      expect(assistantToolCalls(chatReqs[1]!).map((c) => c.toolCallId), diag).toContain("es_r0");
      expect(gwToolResults(chatReqs[1]!).map((r) => r.toolCallId), diag).toContain("es_r0");
      expect(readCount(f, "c0"), diag).toBe(1);
      const json = JSON.parse(res.stdout);
      expect(Array.isArray(json.tool_calls), diag).toBe(true);
      expect((json.tool_calls as Array<{ call_id?: string }>).some((tc) => tc.call_id === "es_r0"), diag).toBe(true);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
      expect(countTraceEvents(f.tracePath, "early_carried"), diag).toBe(1);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("length cut after call 0 starts early keeps call 0 single-run in follow-up request", async () => {
    const f = createEarlyFixture("length-cut");
    writeFileSync(join(f.workspace, "note.txt"), "hello\n");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_LEN_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_l0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_l1", toolName: "edit_file" });
          w.send({ type: "tool-input-delta", id: "es_l1", delta: '{"path":"note.txt","old_string":"hel' });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
          w.send({ type: "finish", finishReason: { unified: "length", raw: "MAX_TOKENS" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_LEN_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run before cut."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `expected call 0 to start before length cut\n${diag}`).toBe(true);
      expect(readCount(f, "c0"), diag).toBe(1);
      expect(chatReqs.length, diag).toBeGreaterThanOrEqual(2);
      expect(assistantToolCalls(chatReqs[1]!).map((c) => c.toolCallId), diag).toContain("es_l0");
      expect(gwToolResults(chatReqs[1]!).map((r) => r.toolCallId), diag).toContain("es_l0");
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("permission: ask mode without allow rule does not start early", async () => {
    const f = createEarlyFixture("perm-ask-deny");
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    const c0Started = join(f.markers, "c0.started");
    const script = join(f.markers, "run_c0.sh");
    writeFileSync(script, `#!/bin/sh\n${earlyFastCmd(f, "c0", "ES_ASK_NO")}\n`, { mode: 0o755 });
    let startedBeforeFinish = false;
    let step = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      step += 1;
      if (step === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_a0", "shell", spacedJson({ action: "run", command: "sh .m/run_c0.sh", yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_a1", toolName: "read_file" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_NEG_POLL_MS, 10);
          w.send({ type: "tool-call", toolCallId: "es_a1", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_ASK_NO_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--ask", "Run without allow."], f, gw, { FX_PERMISSION_MODE: "ask" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(startedBeforeFinish, `ask mode without allow rule must not start early\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readCount(f, "c0"), diag).toBe(0);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("permission: ask mode with configured bash allow rule starts early", async () => {
    const f = createEarlyFixture("perm-ask-allow", { permission: { bash: { "sh *": "allow" } } });
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    const c0Started = join(f.markers, "c0.started");
    const script = join(f.markers, "run_c0.sh");
    writeFileSync(script, `#!/bin/sh\n${earlyGatedCmd(f, "c0", "c0.go", "ES_ASK_YES")}\n`, { mode: 0o755 });
    let startedBeforeFinish = false;
    let step = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      step += 1;
      if (step === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_aa0", "shell", spacedJson({ action: "run", command: "sh .m/run_c0.sh", yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_aa1", toolName: "read_file" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
          w.send({ type: "tool-call", toolCallId: "es_aa1", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_ASK_YES_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--ask", "Run with allow."], f, gw, { FX_PERMISSION_MODE: "ask" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `ask mode with bash allow rule must start early\n${diag}`).toBe(true);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
      expect(readCount(f, "c0"), diag).toBe(1);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("permission: auto mode with git status does not start early", async () => {
    const f = createEarlyFixture("perm-auto-git");
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    execFileSync("git", ["init", "-q"], { cwd: f.workspace, stdio: "ignore" });
    let step = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      step += 1;
      if (step === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_g0", "shell", spacedJson({ action: "run", command: "git status", yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_g1", toolName: "read_file" });
          await waitForCondition(() => countTraceEvents(f.tracePath, "early_start") > 0, EARLY_NEG_POLL_MS, 10);
          w.send({ type: "tool-call", toolCallId: "es_g1", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_GIT_DONE");
    }, { classifierDecision: "clear" });

    try {
      const res = await runEarlyAsk(["--json", "--auto", "Check git status."], f, gw, { FX_PERMISSION_MODE: "auto" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("permission: auto mode with clean profile direct_read_only pwd starts early", async () => {
    const f = createEarlyFixture("perm-auto-clean");
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    let step = 0;
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      step += 1;
      if (step === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_cl0", "shell", spacedJson({ action: "run", command: "pwd", profile: "clean", yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_cl1", toolName: "read_file" });
          startedBeforeFinish = await waitForCondition(() => countTraceEvents(f.tracePath, "early_start") > 0, EARLY_WAIT_MS, 10);
          w.send({ type: "tool-call", toolCallId: "es_cl1", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_CLEAN_DONE");
    }, { classifierDecision: "clear" });

    try {
      const res = await runEarlyAsk(["--json", "--auto", "Print working directory."], f, gw, { FX_PERMISSION_MODE: "auto" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `clean profile pwd must start early in auto mode\n${diag}`).toBe(true);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("permission: enabled PreToolUse hook disables early start and runs before call 0", async () => {
    const f = createEarlyFixture("perm-hooks", { experimental: { hooks: true } });
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    const orderLog = join(f.markers, "order.log");
    const c0Started = join(f.markers, "c0.started");
    writeFileSync(
      join(f.home, ".fx", "hooks.json"),
      JSON.stringify({
        hooks: {
          PreToolUse: [
            {
              matcher: "shell",
              hooks: [{ type: "command", id: "early-guard", command: `printf 'hook\\n' >> ${shellQuote(orderLog)}` }],
            },
          ],
        },
      }),
      { mode: 0o600 },
    );
    const trust = await runFx(["hook", "trust"], {
      bin: EARLY_BIN,
      cwd: f.workspace,
      env: { HOME: f.home, FX_HOME: join(f.home, ".fx"), AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0" },
      timeoutMs: TIMEOUT,
    });
    expect(trust.code, trust.stderr).toBe(0);

    const c0Cmd = earlyFastCmd(f, "c0", "ES_HOOK_OK", `printf 'cmd\\n' >> ${shellQuote(orderLog)}`);
    let startedBeforeFinish = false;
    let hookBeforeFinish = false;
    let step = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      step += 1;
      if (step === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_h0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_h1", toolName: "read_file" });
          await waitForCondition(() => existsSync(c0Started) || existsSync(orderLog), EARLY_NEG_POLL_MS, 10);
          startedBeforeFinish = existsSync(c0Started);
          hookBeforeFinish = existsSync(orderLog);
          w.send({ type: "tool-call", toolCallId: "es_h1", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
        });
      }
      return fakeGatewayFinalText("ES_HOOK_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run with hook."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `call 0 must not start early with PreToolUse hook\n${diag}`).toBe(false);
      expect(hookBeforeFinish, `PreToolUse hook must wait for stream end\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readFileSync(orderLog, "utf8"), diag).toBe("hook\ncmd\n");
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("SIGINT while call 0 started early kills child and preserves outcome on resume", async () => {
    const f = createEarlyFixture("sigint");
    const c0Started = join(f.markers, "c0.started");
    const c0PidPath = join(f.markers, "c0.pid");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_INT_OK", 1_000);
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;
    let firstStreamClosed = false;

    let proc: ReturnType<typeof bunSpawnFx> | undefined;
    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_i0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_i1", toolName: "shell" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started) && existsSync(c0PidPath), EARLY_WAIT_MS, 10);
          if (startedBeforeFinish) {
            proc?.kill("SIGINT");
            await waitForCondition(() => firstStreamClosed || proc?.exitCode !== null, 5_000, 20);
            return;
          }
          const c1Input = spacedJson({ action: "run", command: "echo skip", yield_time_ms: 5_000 });
          w.send({ type: "tool-call", toolCallId: "es_i1", toolName: "shell", input: c1Input });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_INT_DONE");
    });

    try {
      proc = bunSpawnFx(["ask", "--json", "--yolo", "Run interruptible early call."], {
        bin: EARLY_BIN,
        cwd: f.workspace,
        env: fxChildEnv(earlyEnv(f, gw, { FX_PERMISSION_MODE: "full-access" })),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
      });

      const exited = await Promise.race([proc.exited.then(() => true), Bun.sleep(10_000).then(() => false)]);
      firstStreamClosed = true;
      if (!exited) {
        proc.kill("SIGKILL");
        await proc.exited;
      }
      const diag = `exit=${proc.exitCode} started=${startedBeforeFinish}\n${traceTail(f.tracePath, 40)}`;
      expect(exited, `fx ask did not exit after SIGINT\n${diag}`).toBe(true);
      expect(startedBeforeFinish, `expected call 0 to start before SIGINT\n${diag}`).toBe(true);

      const c0Pid = readPid(c0PidPath);
      expect(c0Pid, `missing c0 pid\n${diag}`).not.toBeNull();
      expect(await waitForCondition(() => !processAlive(c0Pid!), 5_000, 20), `c0 PID ${c0Pid} survived SIGINT\n${diag}`).toBe(true);

      const resumed = await runEarlyAsk(["--json", "--yolo", "--resume", "last", "--", "Go on."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const rdiag = `resumeCode=${resumed.code} stderr=${resumed.stderr} reqs=${chatReqs.length}\n${traceTail(f.tracePath, 40)}`;
      expect(resumed.code, rdiag).toBe(0);
      expect(chatReqs.length, rdiag).toBeGreaterThanOrEqual(2);
      expect(assistantToolCalls(chatReqs[1]!).map((c) => c.toolCallId), rdiag).toContain("es_i0");
      expect(gwToolResults(chatReqs[1]!).map((r) => r.toolCallId), rdiag).toContain("es_i0");
      expect(readCount(f, "c0"), rdiag).toBe(1);
      expect(countTraceEvents(f.tracePath, "early_start"), rdiag).toBe(1);
    } finally {
      firstStreamClosed = true;
      releaseGates(f);
      if (proc && proc.exitCode === null) {
        try { proc.kill("SIGKILL"); } catch {}
        await proc.exited;
      }
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("skipped call 0 with array input blocks call 1 from starting early", async () => {
    const f = createEarlyFixture("b1-array-skip");
    writeFileSync(join(f.workspace, "note.txt"), "NOTE\n");
    const c1Started = join(f.markers, "c1.started");
    const c1Cmd = earlyGatedCmd(f, "c1", "c1.go", "ES_B1_C1");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          w.send({ type: "tool-call", toolCallId: "es_b1_0", toolName: "shell", input: ["not-an-object"] });
          sendStreamedToolCall(w, "es_b1_1", "shell", spacedJson({ action: "run", command: c1Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_b1_2", toolName: "read_file" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c1Started), EARLY_NEG_POLL_MS, 10);
          w.send({ type: "tool-call", toolCallId: "es_b1_2", toolName: "read_file", input: { path: "note.txt" } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_B1_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run after array call."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(startedBeforeFinish, `call 1 must not start early after skipped array-input call 0\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      if (chatReqs.length >= 2) {
        expect(assistantToolCalls(chatReqs[1]!).map((c) => c.toolCallId), diag).toContain("es_b1_0");
      }
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("three consecutive imitated replies carrying an early call end at the cap", async () => {
    const f = createEarlyFixture("b3-imitated-cap");
    const chatReqs: string[] = [];

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      const n = chatReqs.length + 1;
      chatReqs.push(raw);
      return streamedSse(async (w) => {
        const cmd = earlyFastCmd(f, `im${n}`, `ES_IM_${n}`);
        sendStreamedToolCall(w, `es_im_${n}`, "shell", spacedJson({ action: "run", command: cmd, yield_time_ms: 30_000 }));
        w.send({ type: "tool-input-start", id: `es_im_next_${n}`, toolName: "read_file" });
        await waitForCondition(() => existsSync(join(f.markers, `im${n}.started`)), EARLY_WAIT_MS, 10);
        w.send({ type: "text-delta", id: `t_${n}`, delta: `\n\n${imitatedMessage("monitor")}` });
        w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      });
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Stop on imitated cap."], f, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_MAX_AGENT_STEPS: "6",
      });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(chatReqs.length, `expected imitated reply cap to stop turn at 3 requests\n${diag}`).toBe(3);
      for (let i = 1; i <= chatReqs.length; i += 1) {
        expect(readCount(f, `im${i}`), diag).toBe(1);
      }
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("rejected batch after early start emits no empty tool_start or duplicate tool_end", async () => {
    const f = createEarlyFixture("b4-dup-stream");
    const c0Started = join(f.markers, "c0.started");
    const c0End = join(f.markers, "c0.end");
    const c0Cmd = earlyFastCmd(f, "c0", "ES_DUP_OK");
    let startedBeforeFinish = false;
    let reqs = 0;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      reqs += 1;
      if (reqs > 1) return fakeGatewayFinalText("ES_DUP_DONE");
      return streamedSse(async (w) => {
        sendStreamedToolCall(w, "es_dup", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
        w.send({ type: "tool-input-start", id: "es_dup_trig", toolName: "read_file" });
        startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
        await waitForCondition(() => existsSync(c0End), EARLY_WAIT_MS, 10);
        w.send({ type: "tool-call", toolCallId: "es_dup_trig", toolName: "read_file", input: { path: "x" } });
        w.send({ type: "tool-call", toolCallId: "es_bad", toolName: "", input: {} });
        w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      });
    });

    try {
      const res = await runEarlyAsk(["--stream-events", "--yolo", "Run rejected batch."], f, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_MAX_AGENT_STEPS: "2",
      });
      const events = res.stdout.split("\n").map((l) => l.trim()).filter(Boolean).map((l) => JSON.parse(l) as Record<string, unknown>);
      const diag = `code=${res.code} reqs=${reqs} events=${JSON.stringify(events)} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(startedBeforeFinish, diag).toBe(true);
      expect(events.some((e) => e.type === "tool_start" && e.name === ""), diag).toBe(false);
      expect(events.filter((e) => e.type === "tool_end" && e.call_id === "es_dup").length, diag).toBe(1);
      expect(events.filter((e) => e.type === "tool_end" && e.call_id === "es_dup_trig").length, diag).toBe(1);
      expect(readCount(f, "c0"), diag).toBe(1);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("repeated unreadable replies after early start stop at the cap", async () => {
    const f = createEarlyFixture("m4-unreadable-cap");
    const chatReqs: string[] = [];

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      const n = chatReqs.length + 1;
      chatReqs.push(raw);
      return streamedSse(async (w) => {
        const cmd = earlyFastCmd(f, `ur${n}`, `ES_UR_${n}`);
        sendStreamedToolCall(w, `es_ur_${n}`, "shell", spacedJson({ action: "run", command: cmd, yield_time_ms: 30_000 }));
        w.send({ type: "tool-input-start", id: `es_ur_next_${n}`, toolName: "read_file" });
        await waitForCondition(() => existsSync(join(f.markers, `ur${n}.started`)), EARLY_WAIT_MS, 10);
        w.sendRaw("data: {not-json\n\n");
      });
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Stop on unreadable cap."], f, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_MAX_AGENT_STEPS: "6",
        FX_TRACE_SCOPES: `${EARLY_TRACE_SCOPES},gateway,recovery`,
      });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).not.toBe(0);
      expect(chatReqs.length, `expected unreadable reply cap to stop turn at <= 4 requests\n${diag}`).toBeLessThanOrEqual(4);
      expect(chatReqs.length, diag).toBeGreaterThanOrEqual(3);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("provider-executed tool-input-start after shell run does not start call 0 early", async () => {
    const f = createEarlyFixture("provider-exec-order");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_PE_C0_OK");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_pe_0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_pe_1", toolName: "exa_search", providerExecuted: true });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_NEG_POLL_MS, 10);
          w.send({ type: "tool-input-delta", id: "es_pe_1", delta: "{\"query\":\"fx\"}" });
          w.send({ type: "tool-input-end", id: "es_pe_1" });
          w.send({ type: "tool-call", toolCallId: "es_pe_1", toolName: "exa_search", input: { query: "fx" }, providerExecuted: true });
          w.send({ type: "tool-result", toolCallId: "es_pe_1", toolName: "exa_search", providerExecuted: true, result: { ok: true } });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_PE_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run shell then search."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `code=${res.code} reqs=${chatReqs.length} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `provider-executed call 1 must not trigger early start of call 0\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readCount(f, "c0"), diag).toBe(1);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("output-limit end_turn after early start does not duplicate carried prose", async () => {
    const f = createEarlyFixture("output-limit-end-prose");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyFastCmd(f, "c0", "ES_OL_C0_OK");
    const prose = "Running the check now before the output cap.";
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      const n = chatReqs.length + 1;
      chatReqs.push(raw);
      return streamedSse(async (w) => {
        if (n < 3) {
          w.send({ type: "tool-input-start", id: `es_ol_cut_${n}`, toolName: "read_file" });
          w.send({ type: "finish", finishReason: { unified: "length", raw: "max_tokens" } });
          return;
        }
        w.send({ type: "text-start", id: "es_ol_txt" });
        w.send({ type: "text-delta", id: "es_ol_txt", delta: prose });
        w.send({ type: "text-end", id: "es_ol_txt" });
        sendStreamedToolCall(w, "es_ol_0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
        w.send({ type: "tool-input-start", id: "es_ol_1", toolName: "read_file" });
        startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_WAIT_MS, 10);
        w.send({ type: "finish", finishReason: { unified: "length", raw: "max_tokens" } });
      });
    });

    try {
      const res = await runEarlyAsk(["--stream-events", "--yolo", "Hit output limit after early start."], f, gw, {
        FX_PERMISSION_MODE: "full-access",
        FX_MAX_AGENT_STEPS: "6",
      });
      const events = res.stdout.split("\n").map((l) => l.trim()).filter(Boolean).map((l) => JSON.parse(l) as Record<string, unknown>);
      const resultEv = events.find((e) => e.type === "result");
      const sessionId = typeof resultEv?.session_id === "string" ? resultEv.session_id : "";
      const savedRes = sessionId
        ? await runFx(["session", "--id", sessionId, "--json"], { bin: EARLY_BIN, cwd: f.workspace, env: earlyEnv(f, gw), timeoutMs: TIMEOUT })
        : null;
      const savedHistory = savedRes?.code === 0 ? JSON.stringify((JSON.parse(savedRes.stdout) as { history?: unknown }).history ?? []) : "";
      const stdoutHits = res.stdout.split(prose).length - 1;
      const savedHits = savedHistory.split(prose).length - 1;
      const diag = `code=${res.code} reqs=${chatReqs.length} stdoutHits=${stdoutHits} savedHits=${savedHits} stdout=${res.stdout}\nsaved=${savedHistory}\nstderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(chatReqs.length, diag).toBe(3);
      expect(startedBeforeFinish, diag).toBe(true);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(1);
      expect(countTraceEvents(f.tracePath, "early_carried"), diag).toBe(1);
      expect(readCount(f, "c0"), diag).toBe(1);
      expect(stdoutHits, `carried prose duplicated in stdout\n${diag}`).toBe(1);
      expect(savedRes?.code, diag).toBe(0);
      expect(savedHits, `carried prose duplicated in persisted turn\n${diag}`).toBe(1);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);

  test("outside fuzz with fixed seed splits SSE streams across random breaks and skips with zero double runs", async () => {
    const SEED = 0x5b6a_6022;
    const TRIALS = 20;
    const CONCURRENCY = 5;
    const PER_TRIAL_TIMEOUT_MS = 15_000;
    const ELIGIBLE_WAIT_MS = 600;
    const NEGATIVE_HOLD_MS = 25;
    const encoder = new TextEncoder();

    const mulberry32 = (seed: number): (() => number) => {
      let state = seed >>> 0;
      return () => {
        state = (state + 0x6d2b79f5) >>> 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
    };
    const randInt = (rng: () => number, min: number, max: number): number => min + Math.floor(rng() * (max - min + 1));
    const randPick = <T>(rng: () => number, items: readonly T[]): T => items[randInt(rng, 0, items.length - 1)]!;
    const sseLine = (event: object): string => `data: ${JSON.stringify(event)}\n\n`;

    type SkipKind = "array" | "malformed" | "provider" | "edit_file";
    type CallKind = "shell" | SkipKind;
    type Ending = "tool-calls" | "content-filter" | "length" | "abort";
    type TrialSpec = {
      index: number;
      k: number;
      calls: CallKind[];
      ending: Ending;
      cutSeed: number;
    };

    const masterRng = mulberry32(SEED);
    const skipKinds: readonly SkipKind[] = ["array", "malformed", "provider", "edit_file"];
    const endings: readonly Ending[] = ["tool-calls", "content-filter", "length", "abort"];
    const specs: TrialSpec[] = [];
    for (let i = 0; i < TRIALS; i++) {
      const k = randInt(masterRng, 1, 4);
      const calls: CallKind[] = Array.from({ length: k }, () => "shell");
      if (masterRng() < 0.55) {
        const skipIdx = k === 1 ? 0 : randInt(masterRng, 0, 1);
        calls[skipIdx] = randPick(masterRng, skipKinds);
      }
      specs.push({
        index: i,
        k,
        calls,
        ending: randPick(masterRng, endings),
        cutSeed: Math.floor(masterRng() * 0x1_0000_0000) >>> 0,
      });
    }

    const emitSplitBytes = async (
      controller: ReadableStreamDefaultController<Uint8Array>,
      bytes: Uint8Array,
      rng: () => number,
      isClosed: () => boolean,
    ): Promise<void> => {
      let offset = 0;
      let chunkCount = 0;
      while (offset < bytes.length && !isClosed()) {
        const size = rng() < 0.5 ? randInt(rng, 1, 7) : randInt(rng, 8, 40);
        const end = Math.min(bytes.length, offset + size);
        try {
          controller.enqueue(bytes.subarray(offset, end));
        } catch {
          return;
        }
        offset = end;
        chunkCount += 1;
        if (chunkCount % 6 === 0 && rng() < 0.35) {
          await new Promise<void>((r) => setTimeout(r, 0));
        }
      }
    };

    const encodeCallEvents = (f: Fixture, trialIdx: number, idx: number, kind: CallKind, cutMid: boolean): { id: string; startEvent: string; restEvents: string } => {
      const id = `es_fz_${trialIdx}_${idx}`;
      if (kind === "shell") {
        const cmd = earlyFastCmd(f, `c${idx}`, `ES_FZ_${trialIdx}_${idx}`);
        const input = spacedJson({ action: "run", command: cmd, yield_time_ms: 30_000 });
        const startEvent = sseLine({ type: "tool-input-start", id, toolName: "shell" });
        if (cutMid) {
          return { id, startEvent, restEvents: sseLine({ type: "tool-input-delta", id, delta: input.slice(0, 12) }) };
        }
        return {
          id,
          startEvent,
          restEvents: sseLine({ type: "tool-input-delta", id, delta: input }) + sseLine({ type: "tool-input-end", id }) + sseLine({ type: "tool-call", toolCallId: id, toolName: "shell", input }),
        };
      }
      if (kind === "array") {
        return { id, startEvent: sseLine({ type: "tool-call", toolCallId: id, toolName: "shell", input: ["not-an-object"] }), restEvents: "" };
      }
      if (kind === "malformed") {
        const startEvent = sseLine({ type: "tool-input-start", id, toolName: "shell" });
        if (cutMid) return { id, startEvent, restEvents: "" };
        return {
          id,
          startEvent,
          restEvents: sseLine({ type: "tool-input-delta", id, delta: "{\"action\":" }) + sseLine({ type: "tool-input-end", id }) + sseLine({ type: "tool-call", toolCallId: id }),
        };
      }
      if (kind === "provider") {
        const startEvent = sseLine({ type: "tool-input-start", id, toolName: "exa_search", providerExecuted: true });
        if (cutMid) return { id, startEvent, restEvents: "" };
        return {
          id,
          startEvent,
          restEvents:
            sseLine({ type: "tool-input-delta", id, delta: "{\"query\":\"fx\"}" }) +
            sseLine({ type: "tool-input-end", id }) +
            sseLine({ type: "tool-call", toolCallId: id, toolName: "exa_search", input: { query: "fx" }, providerExecuted: true }) +
            sseLine({ type: "tool-result", toolCallId: id, toolName: "exa_search", providerExecuted: true, result: { ok: true } }),
        };
      }
      const target = `target_${idx}.txt`;
      writeFileSync(join(f.workspace, target), "BEFORE\n");
      const input = { path: target, old_string: "BEFORE", new_string: "AFTER" };
      const startEvent = sseLine({ type: "tool-input-start", id, toolName: "edit_file" });
      if (cutMid) {
        return { id, startEvent, restEvents: sseLine({ type: "tool-input-delta", id, delta: `{"path":"${target}` }) };
      }
      return {
        id,
        startEvent,
        restEvents: sseLine({ type: "tool-input-delta", id, delta: JSON.stringify(input) }) + sseLine({ type: "tool-input-end", id }) + sseLine({ type: "tool-call", toolCallId: id, toolName: "edit_file", input }),
      };
    };

    let earlyStartTrials = 0;
    let earlyCarriedTrials = 0;
    let blockedPrefixTrials = 0;
    let singleCallTrials = 0;

    const runTrial = async (spec: TrialSpec): Promise<void> => {
      const f = createEarlyFixture(`fuzz-${spec.index}`);
      const cutRng = mulberry32(spec.cutSeed);
      const chatReqs: string[] = [];
      const encoded = spec.calls.map((kind, idx) => {
        const cutMid = spec.ending === "length" && idx === spec.k - 1 && spec.k >= 2;
        return encodeCallEvents(f, spec.index, idx, kind, cutMid);
      });
      const call0Ineligible = spec.calls[0] !== "shell";
      const earlyEligible = spec.k >= 2 && !call0Ineligible && spec.calls[1] !== "provider";
      const c0Started = join(f.markers, "c0.started");

      let prefixSse = "";
      let suffixSse = "";
      if (spec.k === 1) {
        prefixSse = encoded[0]!.startEvent + encoded[0]!.restEvents;
      } else {
        prefixSse = encoded[0]!.startEvent + encoded[0]!.restEvents + encoded[1]!.startEvent;
        suffixSse = encoded[1]!.restEvents + encoded.slice(2).map((e) => e.startEvent + e.restEvents).join("");
      }
      if (spec.ending === "tool-calls") {
        suffixSse += sseLine({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
      } else if (spec.ending === "content-filter") {
        suffixSse += sseLine({ type: "finish", finishReason: { unified: "content-filter", raw: "content_filter" } });
      } else if (spec.ending === "length") {
        suffixSse += sseLine({ type: "finish", finishReason: { unified: "length", raw: "max_tokens" } });
      }

      const gw = startDynamicFakeGateway((raw) => {
        if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
        chatReqs.push(raw);
        if (chatReqs.length > 1) return fakeGatewayFinalText("ES_FUZZ_DONE");
        let closed = false;
        return new Response(
          new ReadableStream<Uint8Array>({
            start(controller) {
              const isClosed = () => closed;
              void (async () => {
                await emitSplitBytes(controller, encoder.encode(prefixSse), cutRng, isClosed);
                if (!closed) {
                  if (earlyEligible) {
                    await waitForCondition(() => existsSync(c0Started), ELIGIBLE_WAIT_MS, 5);
                  } else {
                    await waitForCondition(() => existsSync(c0Started) || existsSync(join(f.markers, "c1.started")), NEGATIVE_HOLD_MS, 5);
                  }
                }
                if (spec.ending === "abort") {
                  if (!closed) {
                    closed = true;
                    try { controller.error(new Error("fuzz stream reset")); } catch {}
                  }
                  return;
                }
                await emitSplitBytes(controller, encoder.encode(suffixSse), cutRng, isClosed);
                if (!closed) {
                  closed = true;
                  try { controller.enqueue(encoder.encode("data: [DONE]\n\n")); } catch {}
                  try { controller.close(); } catch {}
                }
              })();
            },
            cancel() {
              closed = true;
            },
          }),
          { headers: { "content-type": "text/event-stream", "cache-control": "no-cache" } },
        );
      });

      try {
        const res = await runFx(["ask", "--stream-events", "--yolo", `Fuzz trial ${spec.index}.`], {
          bin: EARLY_BIN,
          cwd: f.workspace,
          env: earlyEnv(f, gw, { FX_PERMISSION_MODE: "full-access", FX_MAX_AGENT_STEPS: "4" }),
          timeoutMs: PER_TRIAL_TIMEOUT_MS,
        });
        const earlyStarts = countTraceEvents(f.tracePath, "early_start");
        const earlyCarried = countTraceEvents(f.tracePath, "early_carried");
        const tag = `seed=0x${SEED.toString(16)} trial=${spec.index} k=${spec.k} calls=${spec.calls.join(",")} ending=${spec.ending} cutSeed=0x${spec.cutSeed.toString(16)}`;
        const diag = `${tag} code=${res.code} reqs=${chatReqs.length} earlyStarts=${earlyStarts} earlyCarried=${earlyCarried} stderr=${res.stderr}\n${traceTail(f.tracePath, 25)}`;

        expect(res.timedOut, `trial timed out: ${diag}`).toBe(false);

        const startedIds = new Set<string>();
        for (let idx = 0; idx < spec.k; idx++) {
          if (spec.calls[idx] !== "shell") continue;
          const count = readCount(f, `c${idx}`);
          expect(count, `double run on c${idx}: ${diag}`).toBeLessThanOrEqual(1);
          if (count > 0) {
            startedIds.add(encoded[idx]!.id);
            expect(existsSync(join(f.markers, `c${idx}.end`)), `started shell c${idx} did not finish cleanly: ${diag}`).toBe(true);
          }
        }

        if (spec.k === 1 || call0Ineligible) {
          expect(earlyStarts, `ineligible/single-call trial started early: ${diag}`).toBe(0);
        }

        for (let r = 1; r < chatReqs.length; r++) {
          const seen = new Map<string, number>();
          for (const tr of gwToolResults(chatReqs[r]!)) {
            seen.set(tr.toolCallId, (seen.get(tr.toolCallId) ?? 0) + 1);
          }
          for (const id of startedIds) {
            expect(seen.get(id) ?? 0, `duplicate tool-result for ${id} in req ${r}: ${diag}`).toBeLessThanOrEqual(1);
          }
        }

        const events = res.stdout.split("\n").map((l) => l.trim()).filter(Boolean).map((l) => JSON.parse(l) as Record<string, unknown>);
        const toolEnds = new Map<string, number>();
        for (const ev of events) {
          if (ev.type === "tool_start") {
            expect(ev.name, `empty tool_start name: ${diag}`).not.toBe("");
          } else if (ev.type === "tool_end" && typeof ev.call_id === "string") {
            const next = (toolEnds.get(ev.call_id) ?? 0) + 1;
            toolEnds.set(ev.call_id, next);
            expect(next, `duplicate tool_end for ${ev.call_id}: ${diag}`).toBe(1);
          }
        }

        if (earlyStarts > 0) earlyStartTrials += 1;
        if (earlyCarried > 0) earlyCarriedTrials += 1;
        if (call0Ineligible && earlyStarts === 0) blockedPrefixTrials += 1;
        if (spec.k === 1 && earlyStarts === 0) singleCallTrials += 1;
      } finally {
        releaseGates(f);
        gw.stop();
        cleanupFixture(f);
      }
    };

    let nextIdx = 0;
    await Promise.all(
      Array.from({ length: Math.min(CONCURRENCY, specs.length) }, async () => {
        while (nextIdx < specs.length) {
          const idx = nextIdx++;
          await runTrial(specs[idx]!);
        }
      }),
    );

    const summary = `seed=0x${SEED.toString(16)} trials=${TRIALS} earlyStartTrials=${earlyStartTrials} earlyCarriedTrials=${earlyCarriedTrials} blockedPrefixTrials=${blockedPrefixTrials} singleCallTrials=${singleCallTrials}`;
    expect(earlyStartTrials, `expected >= 1 early_start trial (${summary})`).toBeGreaterThanOrEqual(1);
    expect(earlyCarriedTrials, `expected >= 1 early_carried trial (${summary})`).toBeGreaterThanOrEqual(1);
    expect(blockedPrefixTrials, `expected >= 1 blocked-prefix trial with 0 early_start (${summary})`).toBeGreaterThanOrEqual(1);
    expect(singleCallTrials, `expected >= 1 single-call trial with 0 early_start (${summary})`).toBeGreaterThanOrEqual(1);
  }, 120_000);
});

describe.skipIf(EARLY_IS_DEV)("early tool start stable gate", () => {
  test("never starts call 0 early on stable binary", async () => {
    const f = createEarlyFixture("stable-gate");
    const c0Started = join(f.markers, "c0.started");
    const c0Cmd = earlyGatedCmd(f, "c0", "c0.go", "ES_STABLE_C0");
    const c1Cmd = fastCmd(f, "c1", "ES_STABLE_C1");
    const chatReqs: string[] = [];
    let startedBeforeFinish = false;

    const gw = startDynamicFakeGateway((raw) => {
      if (raw.includes("Generate a short title")) return fakeGatewayFinalText("title");
      chatReqs.push(raw);
      if (chatReqs.length === 1) {
        return streamedSse(async (w) => {
          sendStreamedToolCall(w, "es_s0", "shell", spacedJson({ action: "run", command: c0Cmd, yield_time_ms: 30_000 }));
          w.send({ type: "tool-input-start", id: "es_s1", toolName: "shell" });
          startedBeforeFinish = await waitForCondition(() => existsSync(c0Started), EARLY_NEG_POLL_MS, 10);
          const c1Input = spacedJson({ action: "run", command: c1Cmd, yield_time_ms: 30_000 });
          w.send({ type: "tool-input-delta", id: "es_s1", delta: c1Input });
          w.send({ type: "tool-input-end", id: "es_s1" });
          w.send({ type: "tool-call", toolCallId: "es_s1", toolName: "shell", input: c1Input });
          w.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          releaseGates(f);
        });
      }
      return fakeGatewayFinalText("ES_STABLE_DONE");
    });

    try {
      const res = await runEarlyAsk(["--json", "--yolo", "Run two commands."], f, gw, { FX_PERMISSION_MODE: "full-access" });
      const diag = `channel=${EARLY_BUILD_CHANNEL} code=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 30)}`;
      expect(res.code, diag).toBe(0);
      expect(startedBeforeFinish, `stable binary must never start call 0 early\n${diag}`).toBe(false);
      expect(countTraceEvents(f.tracePath, "early_start"), diag).toBe(0);
      expect(readCount(f, "c0"), diag).toBe(1);
      expect(readCount(f, "c1"), diag).toBe(1);
    } finally {
      releaseGates(f);
      gw.stop();
      cleanupFixture(f);
    }
  }, TIMEOUT);
});
