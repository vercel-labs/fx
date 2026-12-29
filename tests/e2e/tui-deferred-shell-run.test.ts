import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, readlinkSync, realpathSync, watch, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fxChildEnv } from "../evals/eval-helpers";
import { expectCallDetails } from "./ask-tool-calls";
import {
  barrierCmd, cleanupFixture, createFixture, fastCmd, fxEnv, gatedCmd, gwToolResults, mtimeMs, parseTrace, readCount, readPid, readStderr,
  releaseGates, runAsk, saveScreen, sseCalls, startTui, TIMEOUT, traceTail, verifyBindings, verifyTraceOverlap, isSubagentReq, type TraceEvent,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { spawnFx } from "./fx-spawn";
import { LineQueue } from "./line-queue";
import { processAlive } from "./process-alive";
import { onlySessionId, rootSessionIds, savedSession, savedText, savedToolResults, waitForRootTurnCommitted } from "./saved-sessions";
import { fakeGatewayFinalText, heldFakeGatewayFinalText, startDynamicFakeGateway, startFakeGateway, tmuxAvailable, type TmuxSession } from "./tmux-helpers";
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

  const shellYieldCall = (id: string, command: string, yieldMs: number) => ({
    id,
    name: "shell",
    input: { action: "run", command, yield_time_ms: yieldMs },
  });

  const shellStopCall = (id: string, sessionId: string) => ({
    id,
    name: "shell",
    input: { action: "stop", session_id: sessionId, force: true },
  });

  function assertUnpublishedEntriesDestroyed(
    tracePath: string,
    expectedMinCount: number,
    label: string,
    publishedIds: ReadonlySet<string> = new Set(),
  ): void {
    const events = parseTrace(tracePath);
    const diag = `${label}\n${traceTail(tracePath, 40)}`;
    const admitted = new Set<string>();
    const releasesById = new Map<string, TraceEvent[]>();
    for (const event of events) {
      const id = event.fields.id;
      if (!id) continue;
      if (event.event === "execution.entry.admitted" && event.fields.created === "true") {
        admitted.add(id);
      } else if (event.event === "execution.entry.released") {
        const list = releasesById.get(id);
        if (list) list.push(event);
        else releasesById.set(id, [event]);
      }
    }
    const unpublished = [...admitted].filter((id) => !publishedIds.has(id));
    expect(unpublished.length, `${diag}\nadmitted=${JSON.stringify([...admitted])}`).toBeGreaterThanOrEqual(expectedMinCount);
    for (const id of unpublished) {
      const releases = releasesById.get(id) ?? [];
      expect(releases.length, `${diag}\nmissing execution.entry.released for ${id}`).toBeGreaterThan(0);
      const destroyed = releases.some((e) => e.fields.pending_delete === "true" && e.fields.destroy === "true");
      expect(
        destroyed,
        `${diag}\nleaked unpublished entry ${id}: ${releases.map((e) => e.raw).join(" | ")}`,
      ).toBe(true);
    }
  }

  async function watchForFile(dir: string, filename: string, abortPromise: Promise<never>): Promise<void> {
    const target = join(dir, filename);
    if (existsSync(target)) return;
    let watcher: ReturnType<typeof watch> | undefined;
    try {
      await Promise.race([
        abortPromise,
        new Promise<void>((resolve, reject) => {
          watcher = watch(dir, () => {
            if (existsSync(target)) resolve();
          });
          watcher.on("error", reject);
          if (existsSync(target)) resolve();
        }),
      ]);
    } finally {
      watcher?.close();
    }
  }

  type AskJsonToolCall = {
    call_id?: string;
    name?: string;
    status?: string;
    command_result?: { exit_code?: number | null };
  };

  async function runShortYieldPair(label: string, shortFirst: boolean): Promise<void> {
    const f = createFixture(label);
    const longCall = shellYieldCall("c_long", "sleep 0.5; echo LONG_DONE", 5_000);
    const shortCall = shellYieldCall("c_short", "sleep 0.2; echo SHORT_DONE", 80);
    const batch = shortFirst ? [shortCall, longCall] : [longCall, shortCall];
    let gw: ReturnType<typeof startDynamicFakeGateway> | undefined;
    try {
      let step = 0;
      gw = startDynamicFakeGateway(() => {
        const cur = step;
        step += 1;
        if (cur === 0) return sseCalls(batch);
        return fakeGatewayFinalText(`${label}_DONE`);
      }, { classifierDecision: "clear" });

      const res = await runAsk(
        ["--permission-mode", "auto", "--json", "--no-save", "Run parallel shell yields."],
        f,
        gw,
        { FX_TRACE_SCOPES: "tool,managed-execution" },
      );
      const diag = `${label} exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
      expect(res.code, diag).toBe(0);
      expect(gw.requests.length, diag).toBeGreaterThanOrEqual(2);

      const req2 = new Map(gwToolResults(gw.requests[1]!.body).map((r) => [r.toolCallId, r]));
      const shortGw = req2.get("c_short");
      const longGw = req2.get("c_long");
      expect(shortGw, `${diag}\nmissing c_short tool-result`).toBeDefined();
      expect(longGw, `${diag}\nmissing c_long tool-result`).toBeDefined();

      const shortParsed = parseToolResultJson<Record<string, unknown>>(shortGw!.rawOutput);
      const longParsed = parseToolResultJson<Record<string, unknown>>(longGw!.rawOutput);
      expect(shortGw!.outputText, `${diag}\nshort=${shortGw!.outputText}`).toContain("SHORT_DONE");
      expect(shortParsed.state, `${diag}\nshort=${JSON.stringify(shortParsed)}`).toBe("completed");
      expect(shortParsed.exit_code, `${diag}\nshort=${JSON.stringify(shortParsed)}`).toBe(0);
      expect(longGw!.outputText, `${diag}\nlong=${longGw!.outputText}`).toContain("LONG_DONE");
      expect(longParsed.state, `${diag}\nlong=${JSON.stringify(longParsed)}`).toBe("completed");
      expect(longParsed.exit_code, `${diag}\nlong=${JSON.stringify(longParsed)}`).toBe(0);

      const askJson = JSON.parse(res.stdout) as { tool_calls?: AskJsonToolCall[] };
      const shortJson = (askJson.tool_calls ?? []).find((tc) => tc.call_id === "c_short");
      const longJson = (askJson.tool_calls ?? []).find((tc) => tc.call_id === "c_long");
      expect(shortJson?.command_result?.exit_code, `${diag}\nask=${res.stdout}`).toBe(0);
      expect(longJson?.command_result?.exit_code, `${diag}\nask=${res.stdout}`).toBe(0);

      assertUnpublishedEntriesDestroyed(f.tracePath, 2, label);
    } finally {
      gw?.stop();
      cleanupFixture(f);
    }
  }

  test("short-yield shell settles with completed output while sibling runs and survives cancel", async () => {
    // Subcase A: short-yield behind long-yield.
    await runShortYieldPair("short-behind", false);

    // Subcase B: short-yield ahead of long-yield.
    await runShortYieldPair("short-ahead", true);

    // Subcase C: cancel after c_short finished behind running c_long.
    {
      const f = createFixture("short-cancel");
      const longPidFile = join(f.markers, "subc_long.pid");
      f.pids.push(longPidFile);
      let gw: ReturnType<typeof startDynamicFakeGateway> | undefined;
      let proc: ReturnType<typeof spawnFx> | undefined;
      let closed = false;
      let exited: Promise<{ code: number | null; signal: NodeJS.Signals | null }> = Promise.resolve({ code: null, signal: null });
      let rejectEarly!: (err: Error) => void;
      const earlyExit = new Promise<never>((_, reject) => { rejectEarly = reject; });
      earlyExit.catch(() => {});
      let stderr = "";
      let stdoutAll = "";
      try {
        gw = startDynamicFakeGateway(() => sseCalls([
          shellYieldCall("c_long", "printf %s $$ > .m/subc_long.pid; exec sleep 30", 30_000),
          shellYieldCall("c_short", "echo SHORT_OK; : > short.end", 30_000),
        ]), { classifierDecision: "clear" });

        const queue = new LineQueue();
        let lineBuf = "";
        proc = spawnFx(
          ["ask", "--permission-mode", "auto", "--stream-events", "Run cancel batch."],
          {
            cwd: f.workspace,
            env: fxChildEnv({ NO_COLOR: "1", ...fxEnv(f, gw, { FX_TRACE_SCOPES: "tool,managed-execution,interrupt,agent" }) }),
            stdio: ["ignore", "pipe", "pipe"],
          },
        );
        exited = new Promise((resolve) => {
          proc!.on("close", (code, signal) => {
            closed = true;
            rejectEarly(new Error(`short-cancel exited before signal (code=${code}, signal=${signal}): ${stderr}`));
            resolve({ code, signal });
          });
        });
        proc.stderr!.on("data", (chunk: Buffer) => { stderr += chunk.toString("utf8"); });
        proc.stdout!.on("data", (chunk: Buffer) => {
          const text = chunk.toString("utf8");
          stdoutAll += text;
          lineBuf += text;
          const parts = lineBuf.split("\n");
          lineBuf = parts.pop() ?? "";
          for (const line of parts) if (line.trim().length > 0) queue.push(line);
        });

        const shortEndReady = watchForFile(f.workspace, "short.end", earlyExit);
        shortEndReady.catch(() => {});
        let turnSessionId = "";
        let shortEnded = false;
        while (!shortEnded) {
          const rawLine = await Promise.race([
            queue.next(TIMEOUT, () => new Error(`short-cancel timed out waiting for c_short tool_end\nstderr=${stderr}\n${traceTail(f.tracePath, 40)}`)),
            earlyExit,
          ]);
          const event = JSON.parse(rawLine) as { type?: string; session_id?: string; call_id?: string; status?: string };
          if (event.type === "turn_start" && typeof event.session_id === "string") {
            turnSessionId = event.session_id;
          } else if (event.type === "tool_end" && event.call_id === "c_short") {
            shortEnded = true;
          } else if (event.type === "tool_end" && event.call_id === "c_long") {
            throw new Error(`c_long ended before c_short: ${rawLine}`);
          }
        }
        await shortEndReady;
        expect(proc.kill("SIGINT"), "failed to deliver SIGINT to fx child").toBe(true);

        const exit = await exited;
        const diag = `short-cancel code=${exit.code} signal=${exit.signal} stderr=${stderr}\nstdout=${stdoutAll}\n${traceTail(f.tracePath, 40)}`;
        expect(exit.code === 130 || exit.signal === "SIGINT", diag).toBe(true);

        const sid = turnSessionId || rootSessionIds(f.home)[0] || onlySessionId(f.home);
        expect(sid.length, diag).toBeGreaterThan(0);
        const session = await savedSession(f.home, sid);
        const savedResults = savedToolResults(session.history);
        const shortSaved = savedResults.find((r) => String(r.tool_call_id ?? "") === "c_short");
        const rawSaved = savedText(f.home, sid);
        expect(shortSaved, `${diag}\nsaved_results=${JSON.stringify(savedResults)}\nlog=${rawSaved}`).toBeDefined();
        const shortOut = typeof shortSaved.output === "string" ? shortSaved.output : contentText(shortSaved.output);
        expect(shortOut, `${diag}\nshort_saved=${JSON.stringify(shortSaved)}`).toContain("SHORT_OK");
        expect(rawSaved, diag).toContain("SHORT_OK");
        expect(rawSaved, diag).not.toContain('"completed_tool_names":[]');

        const interruptedTurn = session.history.find((turn) => turn?.kind === "interrupted");
        expect(interruptedTurn, `${diag}\nhistory=${JSON.stringify(session.history)}`).toBeDefined();
        expect(interruptedTurn.tool_call?.id, diag).toBe("c_long");
        const toolSteps: Array<{ tool_calls?: Array<{ id?: string }>; tool_results?: Array<{ tool_call_id?: string; output?: unknown }> }> =
          interruptedTurn.execution?.tool_steps ?? [];
        const hasShortCall = toolSteps.some((step) => (step.tool_calls ?? []).some((call) => call.id === "c_short"));
        const shortStepResult = toolSteps
          .flatMap((step) => step.tool_results ?? [])
          .find((result) => result.tool_call_id === "c_short");
        expect(hasShortCall, `${diag}\nsteps=${JSON.stringify(toolSteps)}`).toBe(true);
        expect(shortStepResult, `${diag}\nsteps=${JSON.stringify(toolSteps)}`).toBeDefined();
        expect(
          typeof shortStepResult!.output === "string" ? shortStepResult!.output : contentText(shortStepResult!.output),
          `${diag}\nshort_step_result=${JSON.stringify(shortStepResult)}`,
        ).toContain("SHORT_OK");
        const interruptEvent = parseTrace(f.tracePath).find((e) => e.event === "interrupt_persisted");
        expect(interruptEvent, diag).toBeDefined();
        expect(interruptEvent!.fields.completed_tool_count, diag).toBe("1");
        expect(interruptEvent!.fields.completed_tool_names, diag).toBe("shell");

        assertUnpublishedEntriesDestroyed(f.tracePath, 2, "short-cancel");
      } finally {
        if (proc && !closed) {
          try { proc.kill("SIGKILL"); } catch {}
          await exited;
        }
        gw?.stop();
        cleanupFixture(f);
      }
    }

    // Subcase D: short-yield still running after sibling finishes -> yields running, then stopped.
    {
      const f = createFixture("short-still-running");
      const slowPidFile = join(f.markers, "subd_slow.pid");
      f.pids.push(slowPidFile);
      let gw: ReturnType<typeof startDynamicFakeGateway> | undefined;
      try {
        let step = 0;
        let slowSessionId = "";
        let req2Body = "";
        let req3Body = "";
        gw = startDynamicFakeGateway((body) => {
          const cur = step;
          step += 1;
          if (cur === 0) {
            return sseCalls([
              shellYieldCall("c_fast", "sleep 0.15; echo FAST", 5_000),
              shellYieldCall("c_slow", "printf %s $$ > .m/subd_slow.pid; exec sleep 30", 80),
            ]);
          }
          if (cur === 1) {
            req2Body = body;
            const slowRes = gwToolResults(body).find((r) => r.toolCallId === "c_slow");
            if (slowRes) {
              try {
                const parsed = parseToolResultJson<Record<string, unknown>>(slowRes.rawOutput);
                if (typeof parsed.session_id === "string") slowSessionId = parsed.session_id;
              } catch {}
            }
            if (slowSessionId.length > 0) {
              return sseCalls([shellStopCall("c_slow_stop", slowSessionId)]);
            }
            return fakeGatewayFinalText("SUBD_MISSING_SESSION");
          }
          req3Body = body;
          return fakeGatewayFinalText("SUBD_DONE");
        }, { classifierDecision: "clear" });

        const res = await runAsk(
          ["--permission-mode", "auto", "--json", "--no-save", "Run fast and slow shells."],
          f,
          gw,
          { FX_TRACE_SCOPES: "tool,managed-execution" },
        );
        const diag = `short-still-running exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
        expect(res.code, diag).toBe(0);
        expect(req2Body.length, diag).toBeGreaterThan(0);

        const req2 = new Map(gwToolResults(req2Body).map((r) => [r.toolCallId, r]));
        const fastGw = req2.get("c_fast");
        const slowGw = req2.get("c_slow");
        expect(fastGw, diag).toBeDefined();
        expect(slowGw, diag).toBeDefined();
        const fastParsed = parseToolResultJson<Record<string, unknown>>(fastGw!.rawOutput);
        const slowParsed = parseToolResultJson<Record<string, unknown>>(slowGw!.rawOutput);
        expect(fastParsed.state, diag).toBe("completed");
        expect(fastGw!.outputText, diag).toContain("FAST");
        expect(slowParsed.state, `${diag}\nslow=${JSON.stringify(slowParsed)}`).toBe("running");
        expect(slowSessionId.length, `${diag}\nslow=${JSON.stringify(slowParsed)}`).toBeGreaterThan(0);

        expect(req3Body.length, diag).toBeGreaterThan(0);
        const stopGw = gwToolResults(req3Body).find((r) => r.toolCallId === "c_slow_stop");
        expect(stopGw, diag).toBeDefined();
        const stopParsed = parseToolResultJson<Record<string, unknown>>(stopGw!.rawOutput);
        expect(["stopped", "completed"], `${diag}\nstop=${JSON.stringify(stopParsed)}`).toContain(stopParsed.state);

        assertUnpublishedEntriesDestroyed(f.tracePath, 1, "short-still-running", new Set([slowSessionId]));
      } finally {
        gw?.stop();
        cleanupFixture(f);
      }
    }
  }, TIMEOUT * 3);

  test("short-yield and long-yield deferred shells preserve completion and entry cleanup across fuzzed steps", async () => {
    const rng = mulberry32(0x27182818);
    const randInt = (min: number, max: number) => min + Math.floor(rng() * (max - min + 1));
    const sec = (ms: number) => (ms / 1_000).toFixed(3);
    const kinds = [
      "short_behind_long",
      "short_ahead_of_long",
      "three_shells_mixed_yields",
      "short_stays_running_then_stop",
    ] as const;

    type FuzzSpec = {
      id: string;
      command: string;
      yieldMs: number;
      expectState: "completed" | "running";
      marker?: string;
    };

    type FuzzTrial = {
      index: number;
      kind: (typeof kinds)[number];
      specs: FuzzSpec[];
      slowPidName?: string;
    };

    const shuffle = <T,>(items: T[]): T[] => {
      const copy = [...items];
      for (let i = copy.length - 1; i > 0; i -= 1) {
        const j = Math.floor(rng() * (i + 1));
        [copy[i], copy[j]] = [copy[j]!, copy[i]!];
      }
      return copy;
    };

    const trialCount = 20;
    const trials: FuzzTrial[] = Array.from({ length: trialCount }, (_, index) => {
      const kind = index < kinds.length ? kinds[index]! : kinds[Math.floor(rng() * kinds.length)]!;
      if (kind === "short_behind_long" || kind === "short_ahead_of_long") {
        const shortYield = randInt(40, 90);
        const shortMs = randInt(150, 240);
        const longMs = randInt(380, 520);
        const longSpec: FuzzSpec = {
          id: `fz_${index}_long`,
          command: `sleep ${sec(longMs)}; echo LONG_${index}`,
          yieldMs: 5_000,
          expectState: "completed",
          marker: `LONG_${index}`,
        };
        const shortSpec: FuzzSpec = {
          id: `fz_${index}_short`,
          command: `sleep ${sec(shortMs)}; echo SHORT_${index}`,
          yieldMs: shortYield,
          expectState: "completed",
          marker: `SHORT_${index}`,
        };
        return {
          index,
          kind,
          specs: kind === "short_ahead_of_long" ? [shortSpec, longSpec] : [longSpec, shortSpec],
        };
      }
      if (kind === "three_shells_mixed_yields") {
        const longMs = randInt(420, 560);
        const s1Ms = randInt(120, 200);
        const s2Ms = randInt(220, 300);
        return {
          index,
          kind,
          specs: shuffle<FuzzSpec>([
            {
              id: `fz_${index}_long`,
              command: `sleep ${sec(longMs)}; echo M3_LONG_${index}`,
              yieldMs: 5_000,
              expectState: "completed",
              marker: `M3_LONG_${index}`,
            },
            {
              id: `fz_${index}_s1`,
              command: `sleep ${sec(s1Ms)}; echo M3_S1_${index}`,
              yieldMs: randInt(30, 80),
              expectState: "completed",
              marker: `M3_S1_${index}`,
            },
            {
              id: `fz_${index}_s2`,
              command: `sleep ${sec(s2Ms)}; echo M3_S2_${index}`,
              yieldMs: randInt(40, 100),
              expectState: "completed",
              marker: `M3_S2_${index}`,
            },
          ]),
        };
      }
      const fastMs = randInt(100, 160);
      const slowYield = randInt(30, 80);
      const slowPidName = `fz_slow_${index}.pid`;
      const pair: FuzzSpec[] = [
        {
          id: `fz_${index}_fast`,
          command: `sleep ${sec(fastMs)}; echo FAST_${index}`,
          yieldMs: 5_000,
          expectState: "completed",
          marker: `FAST_${index}`,
        },
        {
          id: `fz_${index}_slow`,
          command: `printf %s $$ > .m/${slowPidName}; exec sleep 30`,
          yieldMs: slowYield,
          expectState: "running",
        },
      ];
      return {
        index,
        kind,
        specs: rng() < 0.5 ? pair : [pair[1]!, pair[0]!],
        slowPidName,
      };
    });

    async function runTrial(trial: FuzzTrial): Promise<void> {
      const tag = `fz-${trial.index}-${trial.kind}`;
      const f = createFixture(tag);
      if (trial.slowPidName) f.pids.push(join(f.markers, trial.slowPidName));
      let gw: ReturnType<typeof startDynamicFakeGateway> | undefined;
      try {
        let step = 0;
        let req2Body = "";
        let stopSessionId = "";
        const stopCallId = `fz_${trial.index}_stop`;
        gw = startDynamicFakeGateway((body) => {
          const cur = step;
          step += 1;
          if (cur === 0) {
            return sseCalls(trial.specs.map((s) => shellYieldCall(s.id, s.command, s.yieldMs)));
          }
          if (cur === 1) {
            req2Body = body;
            const runningSpec = trial.specs.find((s) => s.expectState === "running");
            if (runningSpec) {
              const found = gwToolResults(body).find((r) => r.toolCallId === runningSpec.id);
              if (found) {
                try {
                  const parsed = parseToolResultJson<Record<string, unknown>>(found.rawOutput);
                  if (parsed.state === "running" && typeof parsed.session_id === "string") {
                    stopSessionId = parsed.session_id;
                    return sseCalls([shellStopCall(stopCallId, stopSessionId)]);
                  }
                } catch {}
              }
            }
            return fakeGatewayFinalText(`FZ_${trial.index}_DONE`);
          }
          return fakeGatewayFinalText(`FZ_${trial.index}_DONE`);
        }, { classifierDecision: "clear" });

        const res = await runAsk(
          ["--permission-mode", "auto", "--json", "--no-save", "Run deferred shell fuzz step."],
          f,
          gw,
          { FX_TRACE_SCOPES: "tool,managed-execution" },
        );
        const diag = `${tag} exit=${res.code} stderr=${res.stderr}\n${traceTail(f.tracePath, 40)}`;
        expect(res.code, diag).toBe(0);
        expect(req2Body.length, diag).toBeGreaterThan(0);

        const req2 = new Map(gwToolResults(req2Body).map((r) => [r.toolCallId, r]));
        const publishedIds = new Set<string>();
        let expectedCompleted = 0;
        for (const spec of trial.specs) {
          const entry = req2.get(spec.id);
          expect(entry, `${diag}\nmissing ${spec.id}`).toBeDefined();
          const parsed = parseToolResultJson<Record<string, unknown>>(entry!.rawOutput);
          if (spec.expectState === "completed") {
            expectedCompleted += 1;
            expect(parsed.state, `${diag}\n${spec.id}=${JSON.stringify(parsed)}`).toBe("completed");
            expect(parsed.exit_code, `${diag}\n${spec.id}=${JSON.stringify(parsed)}`).toBe(0);
            expect(entry!.outputText, `${diag}\n${spec.id}=${entry!.outputText}`).toContain(spec.marker!);
          } else {
            expect(parsed.state, `${diag}\n${spec.id}=${JSON.stringify(parsed)}`).toBe("running");
            expect(typeof parsed.session_id, `${diag}\n${spec.id}=${JSON.stringify(parsed)}`).toBe("string");
            expect(String(parsed.session_id).length, diag).toBeGreaterThan(0);
            expect(stopSessionId, diag).toBe(String(parsed.session_id));
            publishedIds.add(String(parsed.session_id));
          }
        }

        assertUnpublishedEntriesDestroyed(f.tracePath, expectedCompleted, tag, publishedIds);
      } finally {
        gw?.stop();
        cleanupFixture(f);
      }
    }

    const concurrency = 5;
    let cursor = 0;
    let firstError: unknown = null;
    let hasError = false;
    const workers = Array.from({ length: Math.min(concurrency, trials.length) }, async () => {
      while (!hasError && cursor < trials.length) {
        const trial = trials[cursor]!;
        cursor += 1;
        try {
          await runTrial(trial);
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
          break;
        }
      }
    });
    await Promise.allSettled(workers);
    if (hasError) throw firstError;
  }, TIMEOUT * 3);
});
