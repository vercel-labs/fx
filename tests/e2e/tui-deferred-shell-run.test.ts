import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, readlinkSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expectCallDetails } from "./ask-tool-calls";
import {
  barrierCmd, cleanupFixture, createFixture, fastCmd, gatedCmd, gwToolResults, mtimeMs, parseTrace, readCount, readPid, readStderr,
  releaseGates, runAsk, saveScreen, sseCalls, startTui, TIMEOUT, traceTail, verifyBindings, verifyTraceOverlap, isSubagentReq,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { processAlive } from "./process-alive";
import { waitForRootTurnCommitted } from "./saved-sessions";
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
});
