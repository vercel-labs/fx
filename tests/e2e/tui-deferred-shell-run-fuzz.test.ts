import { describe, expect, test } from "bun:test";
import { existsSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import {
  assertPendingCardFrameStability, cleanupFixture, createFixture, fastCmd, fxEnv, gatedCmd, parseTrace, readCount, readPid, readStderr,
  releaseGates, replayTapeStdoutFrames, runAsk, sseCalls, startTui, TIMEOUT, traceTail, verifyBindings, type Fixture,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { processAlive } from "./process-alive";
import { endedLogLines, onlySessionId, rootSessionIds, savedSession, savedToolResults, waitForRootTurnCommitted } from "./saved-sessions";
import { fakeGatewayFinalText, heldFakeGatewayFinalText, shellQuote, startFakeGateway, tmuxAvailable, TmuxSession } from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

function parseSeed(raw: string | undefined, fallback: number): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const trimmed = raw.trim();
  const match = /^(?:0[xX]([0-9a-fA-F]+)|([0-9]+))$/.exec(trimmed);
  if (!match) throw new Error(`Invalid FX_DEFERRED_SHELL_FUZZ_SEED: ${JSON.stringify(raw)} (expected decimal or 0x hex integer)`);
  const parsed = match[1] !== undefined ? Number.parseInt(match[1], 16) : Number.parseInt(match[2]!, 10);
  if (!Number.isSafeInteger(parsed)) throw new Error(`Invalid FX_DEFERRED_SHELL_FUZZ_SEED: ${JSON.stringify(raw)} (out of safe integer range)`);
  return parsed >>> 0;
}

function parseCount(raw: string | undefined, fallback: number, name = "FX_DEFERRED_SHELL_FUZZ_COUNT"): number {
  if (raw === undefined || raw.trim() === "") return fallback;
  const trimmed = raw.trim();
  if (!/^[0-9]+$/.test(trimmed)) throw new Error(`Invalid ${name}: ${JSON.stringify(raw)} (expected integer >= 1)`);
  const parsed = Number.parseInt(trimmed, 10);
  if (!Number.isSafeInteger(parsed) || parsed < 1) throw new Error(`Invalid ${name}: ${JSON.stringify(raw)} (expected integer >= 1)`);
  return parsed;
}

const SEED = parseSeed(process.env.FX_DEFERRED_SHELL_FUZZ_SEED, 0x5a17_f001);
const COUNT = parseCount(process.env.FX_DEFERRED_SHELL_FUZZ_COUNT, 24);
const tTui = test.skipIf(!tmuxAvailable());

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b_79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

type Kind = "early" | "late" | "fail" | "never" | "read" | "edit";
type Act = "ask" | "steer" | "esc1" | "esc2" | "steer_esc2" | "ask_ok" | "ask_deny" | "mix_steer" | "mix_done";
type Spec = { id: string; name: string; kind: Kind; sh: number; code?: number; deny?: boolean; file?: string };
const ASK_N = [1, 2, 3, 4, 8, 16, 17, 18, 20];
const TUI_N: ReadonlyArray<[Act, number]> = [["steer", 2], ["steer", 4], ["steer", 20], ["esc1", 2], ["esc1", 4], ["esc2", 2], ["esc2", 5], ["steer_esc2", 3], ["ask_ok", 2], ["ask_deny", 3], ["mix_steer", 3], ["mix_done", 17]];
const alive = (f: Fixture, ids?: readonly string[]) => (ids ? ids.map((id) => join(f.markers, `${id}.pid`)) : f.pids).map(readPid).filter((p): p is number => p !== null && processAlive(p));
const pick = <T,>(r: () => number, xs: readonly T[]) => xs[Math.floor(r() * xs.length)]!;

describe(`deferred shell execution fixed-seed fuzz (seed=0x${SEED.toString(16)})`, () => {
  tTui(`${COUNT} fixed seeds cover ask/TUI, 1..20 shells, steer, Esc1/Esc2, ask-mode, and file interleaving`, async () => {
    for (let i = 0; i < COUNT; i += 1) {
      const seed = ((SEED ^ 0x5555_6666) + i * 97) >>> 0, rng = mulberry32(seed), isTui = i >= 12;
      const [act, n]: [Act, number] = isTui ? TUI_N[(i - 12) % TUI_N.length]! : ["ask", i < 9 ? ASK_N[i]! : 1 + Math.floor(rng() * 20)];
      const tag = `s${i}`, rel = `rel_${tag}`, isAsk = act === "ask_ok" || act === "ask_deny", f = createFixture(`fz-${tag}`);
      const mode = isAsk ? "ask" : act === "steer" && n === 20 ? "full-access" : rng() < 0.5 ? "auto" : "full-access";
      const specs: Spec[] = Array.from({ length: n }, (_, j) => {
        const k: Kind = act === "steer" && n === 20 ? (j < 18 ? "late" : pick(rng, ["late", "early"] as const))
          : isTui && (j === 0 || ((act === "steer" || act === "steer_esc2") && j === 1)) ? "late"
          : isAsk ? (j === 1 ? "early" : pick(rng, ["early", "fail"] as const))
          : act === "esc1" || act === "mix_done" ? pick(rng, ["early", "late", "fail"] as const)
          : act === "mix_steer" && j === 1 ? "fail"
          : !isTui && i < 3 ? (i === 0 ? "never" : i === 1 ? (j === 0 ? "late" : "fail") : (["early", "late", "never"] as const)[j]!)
          : pick(rng, ["early", "late", "fail", "never"] as const);
        return { id: `${tag}_c${j}`, name: "shell", kind: k, sh: j, code: k === "fail" ? (rng() < 0.5 ? 1 : 7) : undefined, deny: act === "ask_deny" && j === 1 };
      });
      if ((!isTui && (i === 3 || i === 5 || i === 7 || (i >= 9 && rng() < 0.6))) || act === "mix_steer" || act === "mix_done") {
        (["read", "edit"] as const).forEach((fk, k) => { writeFileSync(join(f.workspace, `${tag}_${k}.txt`), `OLD_${tag}_${k}\n`); specs.splice(Math.min(specs.length, 1 + Math.floor(rng() * Math.max(1, specs.length))), 0, { id: `${tag}_f${k}`, name: `${fk}_file`, kind: fk, sh: -1, file: `${tag}_${k}.txt` }); });
      }
      const calls = specs.map((sp) => sp.kind === "read" ? { id: sp.id, name: sp.name, input: { path: sp.file! } }
        : sp.kind === "edit" ? { id: sp.id, name: sp.name, input: { path: sp.file!, old_string: "OLD_", new_string: "NEW_" } }
        : { id: sp.id, name: "shell", input: { action: "run", yield_time_ms: !isTui && sp.kind === "never" ? (n === 1 ? 0 : 80) : 30_000, command: sp.kind === "early" ? fastCmd(f, sp.id, `T_${sp.id}`) : sp.kind === "fail" ? `${fastCmd(f, sp.id, `F_${sp.id}`)}; exit ${sp.code}` : gatedCmd(f, sp.id, sp.kind === "never" ? `nev_${tag}` : rel, `T_${sp.id}`, 800) } });
      const desc = `seed=0x${seed.toString(16)} i=${i} ${isTui ? "tui" : "ask"} mode=${mode} act=${act} [${specs.map((x) => `${x.id}:${x.kind}${x.deny ? "!" : ""}`).join(",")}]`;
      const held = act === "steer_esc2" ? heldFakeGatewayFinalText() : null, gw = startFakeGateway([sseCalls(calls, `Fuzz ${tag}.`), held ? () => held.response : fakeGatewayFinalText(`ACK_${tag}`)]);
      const openRel = () => { if (!existsSync(join(f.markers, rel))) writeFileSync(join(f.markers, rel), "go\n"); };
      const shells = specs.filter((x) => x.name === "shell"), ids = specs.map((x) => x.id);
      const checkDone = async (req2: string, sid?: string) => {
        const b = await verifyBindings({ home: f.home, sessionId: sid, requestBody: req2, expected: specs.map((x) => ({ id: x.id, toolName: x.name, expectSuccess: x.kind === "read" || x.kind === "edit" })), label: desc });
        expect(b.gwIds, `${desc} gw order`).toEqual(ids); expect(b.savedIds, `${desc} saved order`).toEqual(ids);
        for (const x of shells) {
          const g = b.gwMap.get(x.id)!;
          if (x.deny) { expect(g.outputType, desc).toBe("execution-denied"); expect(readCount(f, x.id), desc).toBe(0); continue; }
          expect(g.outputType, `${desc} ${x.id}`).not.toBe("execution-denied");
          const p = parseToolResultJson(g.rawOutput);
          expect(["running", "completed"], desc).toContain(p.state);
          if (p.state === "running") { expect(typeof p.session_id, desc).toBe("string"); if (act === "steer" || act === "mix_steer") expect(typeof p.steering_notice, desc).toBe("string"); } else if (x.kind === "fail") expect(p.exit_code, `${desc} ${x.id} exit`).toBe(x.code);
          if (p.state === "running" && x.kind === "never") expect(readCount(f, x.id), desc).toBeLessThanOrEqual(1); else expect(readCount(f, x.id), `${desc} count ${x.id}`).toBe(1);
        }
        const ev = parseTrace(f.tracePath);
        expect(ev.some((e) => e.raw.includes("invalid_context") || (e.event === "execution_result" && e.fields.result_kind === "steering_yield_deferred")), desc).toBe(false);
        expect(ev.filter((e) => e.event === "execution_result" && ids.includes(e.fields.call_id ?? "")).length, `${desc} trace results`).toBe(specs.length);
        if (act === "steer" || act === "mix_steer") expect(ev.some((e) => e.event === "steering_tool_yield_requested"), desc).toBe(true);
        if (act === "steer" && n === 20) expect(ev.some((e) => e.message.includes("yielded for steering") && e.fields.grace_ms === "0"), desc).toBe(true);
      };
      let s: TmuxSession | undefined, pane = "";
      try {
        if (!isTui) {
          const late = shells.filter((x) => x.kind === "late"), fast16 = shells.filter((x) => (x.kind === "early" || x.kind === "fail") && x.sh < 16);
          const relP = late.length ? waitForCondition(() => late.some((x) => existsSync(join(f.markers, `${x.id}.ready`))) && fast16.every((x) => existsSync(join(f.markers, `${x.id}.end`))), TIMEOUT).then(openRel) : Promise.resolve();
          const [res] = await Promise.all([runAsk(["--json", `Run ${tag}.`], f, gw, { FX_PERMISSION_MODE: mode }), relP]);
          expect(res.code, `${desc} stderr=${res.stderr}`).toBe(0); expect(res.stderr, desc).not.toMatch(/panic|SIGSEGV|SIGABRT|fatal/i);
          await checkDone(gw.requests[1]!.body, JSON.parse(res.stdout).session_id);
        } else {
          s = await startTui(f, gw, { FX_PERMISSION_MODE: mode, FX_TEST_STEER_YIELD_GRACE_MS: "150" });
          await s.sendText(`Start ${tag}.`);
          const c0 = shells[0]!.id;
          if (isAsk) {
            for (const x of shells) { await s.waitForPane((p) => p.includes("Permission needed") && p.includes(`${x.id}.pid`), TIMEOUT); if (x.sh > 0) expect(readPid(join(f.markers, `${c0}.pid`)), `${desc} c0`).not.toBeNull(); await s.sendKeys(x.deny ? "3" : "1"); }
            await waitForPath(join(f.markers, `${c0}.ready`), TIMEOUT); openRel();
          } else {
            await waitForPath(join(f.markers, `${c0}.ready`), TIMEOUT);
            if (act === "esc1") { await s.sendKeys("Escape"); await s.waitForPane((p) => p.includes("esc again to interrupt") || p.includes("esc esc"), TIMEOUT); expect(alive(f, [c0]), desc).toHaveLength(1); openRel(); } else if (act === "mix_done") openRel(); else if (act === "steer" || act === "mix_steer" || act === "steer_esc2") await s.sendText("status?");
          }
          if (act === "esc2" || act === "steer_esc2") {
            let det = 0;
            if (act === "steer_esc2") { expect(await waitForCondition(() => gw.requests.length >= 2, TIMEOUT), desc).toBe(true); const r2 = gw.requests[1]!.body; expect(r2, desc).toContain("<user_steering>"); expect(r2, desc).not.toMatch(/not executed/i); det = shells.filter((x) => parseToolResultJson((JSON.parse(r2).prompt ?? []).flatMap((m: any) => m?.role === "tool" ? m.content : []).find((p: any) => p?.toolCallId === x.id)?.output).state === "running").length; }
            await s.sendInterruptEscapePair(TIMEOUT); await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT); pane = await s.capturePane();
            expect(await waitForCondition(() => alive(f).length === 0, 5_000), `${desc} alive=${alive(f)}`).toBe(true);
            const ev = parseTrace(f.tracePath), sid = rootSessionIds(f.home)[0] ?? onlySessionId(f.home);
            expect(ev.some((e) => e.event === "cancel_requested"), desc).toBe(true);
            if (act === "steer_esc2") {
              expect(ev.some((e) => e.event === "steering_tool_yield_requested"), desc).toBe(true);
              expect(await waitForCondition(() => parseTrace(f.tracePath).some((e) => e.message.includes("steering-detached command stops done") && e.fields.count === String(det)), 5_000), `${desc} det=${det}`).toBe(true);
            }
            const sr = savedToolResults((await savedSession(f.home, sid)).history).map((r) => String(r.tool_call_id ?? ""));
            expect(endedLogLines(f.home, sid).length, desc).toBeGreaterThan(0); expect(sr.length, `${desc} dup`).toBe(new Set(sr).size);
          } else {
            await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT); await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
            pane = n > 10 ? await s.captureFullScrollback() : await s.capturePane(); expect(readStderr(f), `${desc} stderr`).toBe("");
            const r2 = gw.requests[1]!.body; if (act === "steer" || act === "mix_steer") expect(r2, desc).toContain("<user_steering>");
            expect(pane, `${desc} pane`).not.toMatch(/not executed/i); await checkDone(r2);
          }
          await s.sendKeys("C-d"); expect(await waitForCondition(() => !s!.isPaneAlive(), 5_000), `${desc} exit`).toBe(true);
        }
        expect(await waitForCondition(() => alive(f).length === 0, 2_000), `${desc} leaked=${alive(f)}`).toBe(true);
      } catch (err) { if (s) try { pane = await s.capturePane(); } catch {} const msg = err instanceof Error ? err.message : String(err); throw new Error(`${msg.includes(desc) ? "" : `${desc}\n`}${msg}\n${traceTail(f.tracePath)}\nPANE:\n${pane}`); }
      finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
    }
  }, 180_000);

  const PAINT_COUNT = parseCount(process.env.FX_PENDING_STEER_PAINT_FUZZ_COUNT, 20, "FX_PENDING_STEER_PAINT_FUZZ_COUNT");
  tTui(`${PAINT_COUNT} fixed seeds verify pending card frame stability across widths, pastes, and flows`, async () => {
    const fixedWidths = [27, 40, 98, 160];
    const flows = ["steer", "perm_deny_feedback", "perm_allow", "esc_queued", "finished_prompt"] as const;
    for (let i = 0; i < PAINT_COUNT; i += 1) {
      const seed = (0x5a17_c001 + i * 131) >>> 0;
      const rng = mulberry32(seed);
      const width = i < fixedWidths.length ? fixedWidths[i]! : 27 + Math.floor(rng() * (160 - 27 + 1));
      const height = 20 + Math.floor(rng() * 11);
      const flow = flows[i % flows.length]!;
      const pasteLines = 1 + Math.floor(rng() * 20);
      const trailingNl = rng() < 0.5;
      const enterDelayMs = Math.floor(rng() * 120);
      const tag = `pf${i}`;
      const label = `${tag} seed=0x${seed.toString(16)} flow=${flow} ${width}x${height} lines=${pasteLines} nl=${trailingNl}`;
      const f = createFixture(tag);
      const tapePath = join(f.home, "session.fxtape");
      const marker0 = `STEER_LINE_01`;
      const pasteBody = Array.from({ length: pasteLines }, (_, j) => `STEER_LINE_${String(j + 1).padStart(2, "0")}`).join("\n") + (trailingNl ? "\n" : "");
      const assistantMarker = `AST_${tag.toUpperCase()}`;
      const rel = `rel_${tag}`;
      const held = flow === "esc_queued" ? heldFakeGatewayFinalText() : null;
      let s: TmuxSession | undefined;
      const gw = (() => {
        if (flow === "steer") {
          const n = 2 + Math.floor(rng() * 5);
          const calls = Array.from({ length: n }, (_, k) => ({
            id: `${tag}_c${k}`,
            name: "shell",
            input: { action: "run", command: `seq 1 20; ${gatedCmd(f, `${tag}_c${k}`, rel, `OK_${k}`, 500)}`, yield_time_ms: 30_000 },
          }));
          return startFakeGateway([sseCalls(calls, `${assistantMarker}_1\n${assistantMarker}_2`), fakeGatewayFinalText(`ACK_${tag}`)]);
        }
        if (flow === "perm_deny_feedback" || flow === "perm_allow") {
          const calls = [{
            id: `${tag}_p0`,
            name: "shell",
            input: { action: "run", command: fastCmd(f, `${tag}_p0`, `P0_${tag}`), yield_time_ms: 30_000 },
          }];
          return startFakeGateway([sseCalls(calls, `${assistantMarker}_1`), fakeGatewayFinalText(`ACK_${tag}`)]);
        }
        if (flow === "esc_queued") {
          const calls = [{
            id: `${tag}_e0`,
            name: "shell",
            input: { action: "run", command: gatedCmd(f, `${tag}_e0`, rel, `E0_${tag}`, 500), yield_time_ms: 30_000 },
          }];
          return startFakeGateway([sseCalls(calls, `${assistantMarker}_1`), () => held!.response]);
        }
        const calls = [{
          id: `${tag}_f0`,
          name: "shell",
          input: { action: "run", command: fastCmd(f, `${tag}_f0`, `F0_${tag}`), yield_time_ms: 30_000 },
        }];
        return startFakeGateway([
          sseCalls(calls, `${assistantMarker}_1`),
          fakeGatewayFinalText(`FIRST_${tag}`),
          fakeGatewayFinalText(`ACK_${tag}`),
        ]);
      })();
      try {
        s = await TmuxSession.create({
          cmd: shellQuote(FX_BIN),
          cwd: f.workspace,
          width,
          height,
          isolated: true,
          remainOnExit: true,
          stderrPath: f.stderrPath,
          env: fxEnv(f, gw, {
            FX_PERMISSION_MODE: flow === "perm_deny_feedback" || flow === "perm_allow" ? "ask" : "full-access",
            FX_RECORD: tapePath,
            FX_DEBUG_RECORD_SILENT_BANNER: "1",
            FX_TEST_STEER_YIELD_GRACE_MS: "0",
            FX_TRACE_SCOPES: "scroll,render,frame_commit,tool,worker,mailbox,agent,input",
          }),
        });
        await s.waitForComposer(TIMEOUT);
        await s.sendText(`Go ${tag}.`);
        if (flow === "steer") {
          await waitForPath(join(f.markers, `${tag}_c0.ready`), TIMEOUT);
          await s.pasteText(pasteBody);
          if (enterDelayMs > 0) await Bun.sleep(enterDelayMs);
          await s.sendKeys("Enter");
          await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT);
        } else if (flow === "perm_deny_feedback") {
          await s.waitForPane((p) => p.includes("Permission"), TIMEOUT);
          await s.sendKeys("Down");
          await s.sendKeys("Down");
          await s.sendKeys("Tab");
          await s.sendLiteralText("STEER_LINE_01 feedback");
          if (enterDelayMs > 0) await Bun.sleep(enterDelayMs);
          await s.sendKeys("Enter");
          await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT);
        } else if (flow === "perm_allow") {
          await s.waitForPane((p) => p.includes("Permission"), TIMEOUT);
          await s.sendKeys("Tab");
          await s.sendLiteralText("STEER_LINE_01 allow");
          if (enterDelayMs > 0) await Bun.sleep(enterDelayMs);
          await s.sendKeys("Enter");
          await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT);
        } else if (flow === "esc_queued") {
          await waitForPath(join(f.markers, `${tag}_e0.ready`), TIMEOUT);
          await s.pasteText(pasteBody);
          if (enterDelayMs > 0) await Bun.sleep(enterDelayMs);
          await s.sendKeys("Enter");
          if (width < 48) {
            await s.sendKeys("Escape");
            await Bun.sleep(150);
            await s.sendKeys("Escape");
          } else {
            await s.sendInterruptEscapePair(TIMEOUT);
          }
          await s.waitForPane((p) => p.includes("Cancelled") || p.includes("Interrupted"), TIMEOUT);
        } else {
          await s.waitForReplyAndTurnEnd(`FIRST_${tag}`, TIMEOUT);
          await s.pasteText(pasteBody);
          if (enterDelayMs > 0) await Bun.sleep(enterDelayMs);
          await s.sendKeys("Enter");
          await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT);
        }
        releaseGates(f);
        await s.sendKeys("C-d");
        await waitForCondition(() => !s!.isPaneAlive(), 5_000);
        expect(readStderr(f), `${label} stderr`).toBe("");

        const frames = replayTapeStdoutFrames(f, tapePath, label);
        assertPendingCardFrameStability({
          frames,
          cardMarker: marker0,
          label,
          tracePath: f.tracePath,
          requireCardSeen: flow === "steer" || flow === "finished_prompt",
        });
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        throw new Error(`${msg.includes(label) ? "" : `${label}\n`}${msg}\n${traceTail(f.tracePath)}`);
      } finally {
        releaseGates(f);
        gw.stop();
        if (s) await s.kill();
        cleanupFixture(f);
      }
    }
  }, 180_000);
});
