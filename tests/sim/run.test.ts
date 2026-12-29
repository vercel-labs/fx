import { describe, expect, test } from "bun:test";
import { cacheReady, waitUntil } from "./box";
import type { Fx, Setup } from "./fx";
import { one, runWithRetry, word, type Story } from "./run";

const okStory: Story = {
  name: "TEST-1: ok",
  async run(_fx, check) {
    check.way("ran", true);
    check.result("ok", true);
  },
};

function makeFakeFx(opts: { onStop?: () => Promise<void> | void; doing?: string; crash?: boolean } = {}): Fx {
  return {
    timeline: [],
    box: { doing: opts.doing ?? "idle" },
    crashed: async () => !!opts.crash,
    stop: async () => { await opts.onStop?.(); },
  } as unknown as Fx;
}

describe("simulator timeout and retry safety", () => {
  test("planted hanging start ends within limit, aborts signal, retries once, and reports ERROR (not BROKEN)", async () => {
    const unhandled: unknown[] = [];
    const onUnhandled = (e: unknown) => unhandled.push(e);
    process.on("unhandledRejection", onUnhandled);
    try {
      const ids: string[] = [];
      let aborted = 0;
      let lateStopped = 0;
      const start = async (setup: Setup = {}, id = "") => {
        ids.push(id);
        setup.signal?.addEventListener("abort", () => { aborted += 1; }, { once: true });
        await Bun.sleep(150);
        return makeFakeFx({ onStop: () => { lateStopped += 1; } });
      };
      const t0 = Date.now();
      const res = await runWithRetry("pr", okStory, "1-0", { start, limitMs: 60 });
      const elapsed = Date.now() - t0;
      expect(elapsed).toBeLessThan(400);
      expect(ids).toEqual(["1-0", "1-0-again"]);
      expect(aborted).toBe(2);
      expect(word(res)).toBe("ERROR");
      expect(res.ok).toBe(false);
      expect(res.error).toBe(true);
      await Bun.sleep(180);
      expect(lateStopped).toBe(2);
      expect(unhandled).toEqual([]);
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }
  });

  test("transient hanging start recovers on retry and reports holds", async () => {
    let attempt = 0;
    let stops = 0;
    const start = async (_setup: Setup = {}) => {
      attempt += 1;
      if (attempt === 1) await new Promise<never>(() => {});
      return makeFakeFx({ onStop: () => { stops += 1; } });
    };
    const res = await runWithRetry("pr", okStory, "2-0", { start, limitMs: 50 });
    expect(attempt).toBe(2);
    expect(word(res)).toBe("holds");
    expect(res.ok).toBe(true);
    expect(res.error).toBe(false);
    expect(stops).toBe(1);
  });

  test("hanging keep() and stop() do not hang one()", async () => {
    const hangStory: Story = {
      name: "TEST-2: hang",
      async run() { await new Promise<never>(() => {}); },
    };
    const start = async () => makeFakeFx({ doing: "stuck cmd", onStop: () => new Promise<never>(() => {}) });
    const t0 = Date.now();
    const res = await one("pr", hangStory, "3-0", {
      start,
      limitMs: 40,
      keepMs: 30,
      stopMs: 30,
      keepFn: () => new Promise<never>(() => {}),
    });
    expect(Date.now() - t0).toBeLessThan(400);
    expect(word(res)).toBe("ERROR");
    expect(res.lines.some((l) => l.includes("timed out"))).toBe(true);
  });

  test("cacheReady drops failed shared snapshot so retries start fresh, and shares in-flight healthy build", async () => {
    const map = new Map<string, Promise<void>>();
    let calls = 0;
    await expect(cacheReady("r1", async () => { calls += 1; throw new Error("boom"); }, map)).rejects.toThrow("boom");
    expect(map.has("r1")).toBe(false);
    await Promise.all([
      cacheReady("r1", async () => { calls += 1; await Bun.sleep(20); }, map),
      cacheReady("r1", async () => { calls += 1; }, map),
    ]);
    expect(calls).toBe(2);
    expect(map.has("r1")).toBe(true);
  });

  test("waitUntil bounds hung query-status loop, resolves when ready, and stops on abort", async () => {
    let polls = 0;
    const val = await waitUntil(async () => (++polls >= 3 ? { done: true, value: "running" } : { done: false, label: "inmigrate" }), 200, "query-status", undefined, 5);
    expect(val).toBe("running");

    await expect(waitUntil(async () => ({ done: false, label: "status=inmigrate" }), 40, "query-status", undefined, 5)).rejects.toThrow(/timed out after 40 ms waiting for query-status \(status=inmigrate\)/);

    const ac = new AbortController();
    setTimeout(() => ac.abort(), 15);
    await expect(waitUntil(async () => ({ done: false }), 500, "query-status", ac.signal, 5)).rejects.toThrow(/aborted/);
  });

  test("24 fixed-seed fuzz of random start outcomes never hangs, never leaks boxes, and reports ERROR on hangs", async () => {
    const unhandled: unknown[] = [];
    const onUnhandled = (e: unknown) => unhandled.push(e);
    process.on("unhandledRejection", onUnhandled);
    try {
      for (let i = 0; i < 24; i += 1) {
        let a = (0x51a7_0001 + i * 977) >>> 0;
        const rng = () => { a = (a + 0x6d2b_79f5) >>> 0; let t = Math.imul(a ^ (a >>> 15), 1 | a); t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t; return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296; };
        let created = 0, stopped = 0;
        const modes = [Math.floor(rng() * 5), Math.floor(rng() * 5)]; // 0=ok, 1=fast fail, 2=hang+late resolve, 3=hang+late reject, 4=story broken
        let attempt = 0;
        const start = async () => {
          const m = modes[attempt++]!;
          if (m === 1) throw new Error("fast fail");
          if (m === 2) { await Bun.sleep(40); created += 1; return makeFakeFx({ onStop: () => { stopped += 1; } }); }
          if (m === 3) { await Bun.sleep(40); throw new Error("late fail"); }
          created += 1;
          return makeFakeFx({ onStop: () => { stopped += 1; } });
        };
        const story: Story = {
          name: `FZ-${i}: mix`,
          async run(_fx, check) {
            const m = modes[attempt - 1]!;
            check.way("ran", true);
            check.result("ok", m !== 4);
          },
        };
        const res = await runWithRetry("pr", story, `f-${i}`, { start, limitMs: 20, keepMs: 20, stopMs: 20, keepFn: async () => "  kept none" });
        await Bun.sleep(50);
        expect(stopped).toBe(created);
        expect(attempt).toBeLessThanOrEqual(2);
        if (modes[0] === 0) expect(word(res)).toBe("holds");
        else if (modes[0] === 4) { expect(word(res)).toBe("BROKEN"); expect(attempt).toBe(1); }
        else if (modes[1] === 0) expect(word(res)).toBe("holds");
        else if (modes[1] === 4) expect(word(res)).toBe("BROKEN");
        else expect(word(res)).toBe("ERROR");
      }
      expect(unhandled).toEqual([]);
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }
  });
});
