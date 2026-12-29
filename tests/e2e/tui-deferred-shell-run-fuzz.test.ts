import { describe, expect, test } from "bun:test";
import { join } from "node:path";
import {
  cleanupFixture, createFixture, fastCmd, gatedCmd, parseTrace, readCount, readStderr,
  releaseGates, sseCalls, startTui, TIMEOUT, traceTail, verifyBindings,
} from "./deferred-shell-helpers";
import { waitForPath } from "./fixtures/shared-helpers";
import { waitForRootTurnCommitted } from "./saved-sessions";
import { fakeGatewayFinalText, startFakeGateway, tmuxAvailable, type TmuxSession } from "./tmux-helpers";
import { parseToolResultJson } from "./tool-result-json";

const SEED = Number.parseInt(process.env.FX_DEFERRED_SHELL_FUZZ_SEED ?? "", 10) || 0x5a17_f001;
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

describe(`deferred shell execution fixed-seed fuzz (seed=0x${SEED.toString(16)})`, () => {
  tTui("randomized steer batches (2, 4, 4, 4 shells) yield with 0 Not executed", async () => {
    const sizes = [2, 4, 4, 4];
    for (let i = 0; i < sizes.length; i += 1) {
      const rng = mulberry32((SEED ^ 0x5555_6666) + i * 97);
      const tag = `stf${i}`;
      const f = createFixture(`fz-${tag}`);
      const calls = Array.from({ length: sizes[i]! }, (_, j) => {
        const id = `${tag}_s${j}`;
        const cmd = j < 2 || rng() < 0.6 ? gatedCmd(f, id, `rel_${tag}`, `T_${id}`, 400) : fastCmd(f, id, `T_${id}`);
        return { id, name: "shell", input: { action: "run", command: cmd, yield_time_ms: 30_000 } };
      });
      const mode = rng() < 0.5 ? "auto" : "full-access";
      const gw = startFakeGateway([sseCalls(calls, `Steer fuzz ${tag}.`), fakeGatewayFinalText(`ACK_${tag}`)]);
      let s: TmuxSession | undefined;
      try {
        s = await startTui(f, gw, { FX_PERMISSION_MODE: mode, FX_TEST_STEER_YIELD_GRACE_MS: "150" });
        await s.sendText(`Start ${tag}.`);
        await waitForPath(join(f.markers, `${tag}_s0.ready`), TIMEOUT);
        await s.sendText("status?");
        await s.waitForReplyAndTurnEnd(`ACK_${tag}`, TIMEOUT);
        await waitForRootTurnCommitted(f.home, 0, TIMEOUT);
        releaseGates(f);
        expect(readStderr(f)).toBe("");

        const req2 = gw.requests[1]!.body;
        const pane = await s.capturePane();
        expect(req2, `${tag} missing <user_steering>`).toContain("<user_steering>");
        expect(pane, `${tag} pane`).not.toMatch(/not executed/i);
        expect(req2, `${tag} gw`).not.toMatch(/not executed/i);

        const { gwMap } = await verifyBindings({ home: f.home, requestBody: req2, expected: calls.map((c) => ({ id: c.id, toolName: "shell" })), label: tag });
        for (const c of calls) {
          const p = parseToolResultJson(gwMap.get(c.id)!.rawOutput);
          expect(["running", "completed"]).toContain(p.state);
          if (p.state === "running") {
            expect(typeof p.session_id).toBe("string");
            expect(typeof p.steering_notice).toBe("string");
          }
          expect(readCount(f, c.id), `${tag}: count ${c.id}`).toBe(1);
        }
        const events = parseTrace(f.tracePath);
        expect(events.some((e) => e.event === "steering_tool_yield_requested"), traceTail(f.tracePath)).toBe(true);
        expect(events.some((e) => e.event === "execution_result" && e.fields.result_kind === "steering_yield_deferred"), traceTail(f.tracePath)).toBe(false);
      } finally { releaseGates(f); gw.stop(); if (s) await s.kill(); cleanupFixture(f); }
    }
  }, 120_000);
});
