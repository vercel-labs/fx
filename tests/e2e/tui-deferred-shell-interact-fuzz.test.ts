import { describe, expect, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  cleanupFixture, createFixture, fastCmd, gatedCmd, parseTrace, readPid, readStderr,
  releaseGates, runAsk, sseCalls, startTui, TIMEOUT, traceTail, type Fixture,
} from "./deferred-shell-helpers";
import { waitForCondition, waitForPath } from "./fixtures/shared-helpers";
import { processAlive } from "./process-alive";
import { fakeGatewayFinalText, startFakeGateway, tmuxAvailable, type TmuxSession } from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

const SEED = 0x5a17_b001;
const COUNT = 24;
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

function toolOutputs(reqBody: string): { map: Map<string, string>; order: string[] } {
  const map = new Map<string, string>();
  const order: string[] = [];
  const parsed = JSON.parse(reqBody);
  for (const msg of parsed.prompt ?? []) {
    if (msg?.role !== "tool") continue;
    for (const part of msg.content ?? []) {
      const id = String(part?.toolCallId ?? "");
      const o = part?.output;
      const raw = typeof o === "string" ? o : typeof o?.value === "string" ? o.value : JSON.stringify(o ?? "");
      map.set(id, raw);
      order.push(id);
    }
  }
  return { map, order };
}

const alive = (f: Fixture) => f.pids.map(readPid).filter((p): p is number => p !== null && processAlive(p));

describe("deferred shell interact fixed-seed fuzz (24 seeds)", () => {
  tTui("24 fixed seeds cover run/interact/stop/read_file orders, same-session order, stop, and TUI Esc", async () => {
    for (let i = 0; i < COUNT; i += 1) {
      const seed = (SEED + i * 131) >>> 0;
      const rng = mulberry32(seed);
      const tag = `i${i}`;
      const f = createFixture(`fz-int-${tag}`);
      writeFileSync(join(f.workspace, "existing.txt"), `EXISTING_${tag}\n`);
      const mode = i < 18 ? "ask" : i < 21 ? "tui_esc" : "tui_steer";
      const numBg = mode === "ask" ? 1 + Math.floor(rng() * 3) : 2;
      const relFiles = Array.from({ length: numBg }, (_, k) => `rel_${tag}_${k}`);
      const startCalls = Array.from({ length: numBg }, (_, k) => ({
        id: `${tag}_bg${k}`,
        name: "shell",
        input: { action: "run", yield_time_ms: 0, command: gatedCmd(f, `${tag}_bg${k}`, relFiles[k]!, `DONE_${tag}_${k}`, 800) },
      }));
      let step2Calls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
      const expectedStopped: string[] = [];
      let expectedSids: string[] = [];
      let step2StartMs = 0;
      let step2ElapsedMs = 0;
      let reqCount = 0;
      const gw = startFakeGateway([
        sseCalls(startCalls, `Start ${tag}.`),
        (body) => {
          reqCount += 1;
          const outs = toolOutputs(body).map;
          expectedSids = startCalls.map((c) => {
            const p = parseToolResultJson(outs.get(c.id) ?? "");
            expect(typeof p.session_id, `${tag} ${c.id} sid`).toBe("string");
            return String(p.session_id);
          });
          step2StartMs = Date.now();
          if (mode === "tui_esc" || mode === "tui_steer") {
            step2Calls = [
              { id: `${tag}_int0`, name: "shell", input: { action: "interact", session_id: expectedSids[0], yield_time_ms: 30_000 } },
              { id: `${tag}_int1`, name: "shell", input: { action: "interact", session_id: expectedSids[1], yield_time_ms: 30_000 } },
            ];
            return sseCalls(step2Calls, `Wait ${tag}.`);
          }
          const ops: Array<{ id: string; name: string; input: Record<string, unknown> }> = [];
          const stopIdx = i % 3 === 0 ? Math.floor(rng() * numBg) : -1;
          const dupIdx = i % 4 === 1 ? 0 : -1;
          for (let k = 0; k < numBg; k += 1) {
            ops.push({ id: `${tag}_int_${k}`, name: "shell", input: { action: "interact", session_id: expectedSids[k], yield_time_ms: 30_000 } });
          }
          const toRelease = relFiles.filter((_, k) => k !== stopIdx);
          const releaseCmd = toRelease.length > 0
            ? `${toRelease.map((rf) => `echo go > '${join(f.markers, rf)}'`).join("; ")}; ${fastCmd(f, `${tag}_rel`, `REL_${tag}`)}`
            : fastCmd(f, `${tag}_rel`, `REL_${tag}`);
          const relCall = { id: `${tag}_rel`, name: "shell", input: { action: "run", yield_time_ms: 10_000, command: releaseCmd } };
          ops.push({ id: `${tag}_rd_ok`, name: "read_file", input: { path: "existing.txt" } });
          ops.push({ id: `${tag}_rd_miss`, name: "read_file", input: { path: `missing_${tag}.txt` } });
          for (let a = ops.length - 1; a > 0; a -= 1) {
            const b = Math.floor(rng() * (a + 1));
            [ops[a], ops[b]] = [ops[b]!, ops[a]!];
          }
          if (stopIdx >= 0 && stopIdx !== dupIdx) {
            expectedStopped.push(`${tag}_stop_${stopIdx}`);
            const pos = ops.findIndex((o) => o.id === `${tag}_int_${stopIdx}`);
            ops.splice(pos + 1 + Math.floor(rng() * (ops.length - pos)), 0, {
              id: `${tag}_stop_${stopIdx}`,
              name: "shell",
              input: { action: "stop", session_id: expectedSids[stopIdx], force: true },
            });
          }
          if (dupIdx >= 0) {
            const firstPos = ops.findIndex((o) => o.id === `${tag}_int_${dupIdx}`);
            ops.splice(firstPos + 1, 0, relCall);
            ops.push({ id: `${tag}_int_dup`, name: "shell", input: { action: "interact", session_id: expectedSids[dupIdx], yield_time_ms: 30_000 } });
          } else {
            ops.push(relCall);
          }
          step2Calls = ops;
          return sseCalls(step2Calls, `Mix ${tag}.`);
        },
        () => {
          step2ElapsedMs = Date.now() - step2StartMs;
          return fakeGatewayFinalText(`ACK_${tag}`);
        },
      ]);
      let s: TmuxSession | undefined;
      try {
        if (mode === "ask") {
          const res = await runAsk(["--json", "--full-access", `Run ${tag}.`], f, gw);
          expect(res.code, `${tag} stderr=${res.stderr}`).toBe(0);
          expect(res.stderr, tag).not.toMatch(/panic|SIGSEGV|SIGABRT|fatal/i);
          expect(reqCount, tag).toBe(1);
          expect(step2ElapsedMs, `${tag} serialized elapsed=${step2ElapsedMs}ms`).toBeLessThan(12_000);
          const { map, order } = toolOutputs(gw.requests[2]!.body);
          expect(order.slice(-step2Calls.length), `${tag} order`).toEqual(step2Calls.map((c) => c.id));
          for (const c of step2Calls) {
            const raw = map.get(c.id);
            expect(raw, `${tag} missing ${c.id}`).toBeDefined();
            expect(raw!, `${tag} ${c.id} busy`).not.toContain("ExecutionBusy");
          }
          for (const stopId of expectedStopped) {
            expect(map.get(stopId)!, `${tag} ${stopId}`).not.toContain("ExecutionNotFound");
          }
          expect(map.get(`${tag}_rd_ok`)!, `${tag} rd_ok`).toContain(`EXISTING_${tag}`);
        } else {
          s = await startTui(f, gw, { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "100" });
          await s.sendText(`Start ${tag}.`);
          await waitForCondition(() => gw.requests.length >= 2, TIMEOUT);
          await waitForPath(join(f.markers, `${tag}_bg0.ready`), TIMEOUT);
          await waitForPath(join(f.markers, `${tag}_bg1.ready`), TIMEOUT);
          if (mode === "tui_esc") {
            await s.sendInterruptEscapePair(TIMEOUT);
            await s.waitForPane((p) => p.includes("Cancelled"), TIMEOUT);
            expect(readStderr(f), `${tag} stderr`).toBe("");
          } else {
            await s.sendText("steer now");
            await waitForCondition(() => gw.requests.length >= 3, TIMEOUT);
            expect(step2ElapsedMs, `${tag} steer elapsed=${step2ElapsedMs}ms`).toBeLessThan(10_000);
            const { map } = toolOutputs(gw.requests[2]!.body);
            expect(map.get(`${tag}_int0`) ?? "", `${tag} int0`).not.toContain("ExecutionBusy");
            expect(map.get(`${tag}_int1`) ?? "", `${tag} int1`).not.toContain("ExecutionBusy");
          }
          await s.sendKeys("C-d");
          await waitForCondition(() => !s!.isPaneAlive(), 5_000);
        }
        const ev = parseTrace(f.tracePath);
        expect(ev.some((e) => e.raw.includes("invalid_context")), tag).toBe(false);
      } catch (err) {
        const msg = err instanceof Error ? err.message : String(err);
        throw new Error(`seed=0x${seed.toString(16)} ${tag} mode=${mode} elapsed=${step2ElapsedMs}ms: ${msg}\n${traceTail(f.tracePath)}`);
      } finally {
        releaseGates(f);
        gw.stop();
        if (s) await s.kill();
        await waitForCondition(() => alive(f).length === 0, 2_000);
        cleanupFixture(f);
      }
    }
  }, 180_000);
});
