import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { existsSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupFixture, createFixture, runAsk, sseCalls } from "./deferred-shell-helpers";
import { fakeGatewayFinalText, startFakeGateway } from "./tmux-helpers";

const SEED = 0x7265_6164;
const COUNT = 24;
const TEN_MIB = 10 * 1024 * 1024;

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b_79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4_294_967_296;
  };
}

function toolOutputs(body: string): Map<string, string> {
  const map = new Map<string, string>();
  for (const msg of JSON.parse(body).prompt ?? []) {
    if (msg?.role !== "tool") continue;
    for (const part of msg.content ?? []) {
      const o = part?.output;
      map.set(String(part?.toolCallId ?? ""), typeof o === "string" ? o : typeof o?.value === "string" ? o.value : JSON.stringify(o ?? ""));
    }
  }
  return map;
}

function hasZeroSizeProcVersion(): boolean {
  try { return existsSync("/proc/version") && statSync("/proc/version").size === 0; } catch { return false; }
}

describe("read_file zero-size pseudo-files and 10 MiB snapshot cap fuzz (24 seeds)", () => {
  test.skipIf(!hasZeroSizeProcVersion())("reads zero-size /proc/version pseudo-file", async () => {
    const f = createFixture("rf-proc-version");
    const gw = startFakeGateway([
      sseCalls([{ id: "pv", name: "read_file", input: { path: "/proc/version" } }], "Read proc version"),
      fakeGatewayFinalText("OK_PV"),
    ]);
    try {
      const res = await runAsk(["--json", "--full-access", "read /proc/version"], f, gw);
      expect(res.code, res.stderr).toBe(0);
      const out = toolOutputs(gw.requests[1]!.body).get("pv") ?? "";
      expect(out, out).toContain("Linux");
      expect(out.length).toBeGreaterThan(20);
    } finally {
      gw.stop();
      cleanupFixture(f);
    }
  }, 30_000);

  test("24 fixed seeds cover empty, FIFO, /dev/zero, >10 MiB start_line, and Linux /proc pseudo-files", async () => {
    const f = createFixture("rf-cap-fuzz");
    try {
      const emptyPath = join(f.workspace, "empty.txt");
      const smallPath = join(f.workspace, "small.txt");
      const hugePath = join(f.workspace, "huge.txt");
      const fifoPath = join(f.workspace, "pipe.fifo");
      writeFileSync(emptyPath, "");
      writeFileSync(smallPath, "one\ntwo\nthree\n");
      // 10,240 lines of 1024 bytes = exactly 10 MiB, plus 10 extra lines past the cap.
      const line = `${"x".repeat(1023)}\n`;
      const hugeBuf = Buffer.alloc(TEN_MIB + 10 * 1024);
      for (let off = 0; off < hugeBuf.length; off += 1024) hugeBuf.write(line, off, "ascii");
      writeFileSync(hugePath, hugeBuf);
      spawnSync("mkfifo", [fifoPath]);
      const hasProcVersion = hasZeroSizeProcVersion();

      for (let i = 0; i < COUNT; i += 1) {
        const seed = (SEED + i * 7919) >>> 0;
        const rng = mulberry32(seed);
        const pastStart = 10_241 + Math.floor(rng() * 50_000);
        const pastCount = 1 + Math.floor(rng() * 200);
        const pastEnd = pastStart + pastCount - 1;
        const insideStart = 1 + Math.floor(rng() * 100);
        const smallPast = 4 + Math.floor(rng() * 20);
        const calls: Array<{ id: string; name: string; input: Record<string, unknown> }> = [
          { id: `empty_${i}`, name: "read_file", input: { path: "empty.txt" } },
          { id: `small_${i}`, name: "read_file", input: { path: "small.txt", start_line: smallPast, line_count: 5 } },
          { id: `in_${i}`, name: "read_file", input: { path: "huge.txt", start_line: insideStart, line_count: 3 } },
          { id: `past_${i}`, name: "read_file", input: { path: "huge.txt", start_line: pastStart, line_count: pastCount } },
          { id: `fifo_${i}`, name: "read_file", input: { path: "pipe.fifo" } },
          { id: `zero_${i}`, name: "read_file", input: { path: "/dev/zero" } },
        ];
        if (hasProcVersion) calls.push({ id: `proc_${i}`, name: "read_file", input: { path: "/proc/version" } });
        for (let a = calls.length - 1; a > 0; a -= 1) {
          const b = Math.floor(rng() * (a + 1));
          [calls[a], calls[b]] = [calls[b]!, calls[a]!];
        }
        const gw = startFakeGateway([sseCalls(calls, `Seed ${i}`), fakeGatewayFinalText(`OK_${i}`)]);
        try {
          const res = await runAsk(["--json", "--full-access", `read ${i}`], f, gw);
          expect(res.code, `seed=${seed} stderr=${res.stderr}`).toBe(0);
          expect(res.stderr, `seed=${seed}`).not.toMatch(/panic|SIGSEGV|SIGABRT|fatal/i);
          const outs = toolOutputs(gw.requests[1]!.body);
          expect(outs.get(`empty_${i}`), `seed=${seed} empty`).toBe("<path>empty.txt</path>\n<content>\n</content>");
          expect(outs.get(`small_${i}`), `seed=${seed} small`).toContain(`start_line ${smallPast} is beyond end of file; total lines 3`);
          expect(outs.get(`in_${i}`), `seed=${seed} in`).toContain("file snapshot was capped before EOF");
          const past = outs.get(`past_${i}`)!;
          expect(past, `seed=${seed} past`).toContain("fx read only the first 10 MiB");
          expect(past, `seed=${seed} past`).toContain(`start_line ${pastStart}`);
          expect(past, `seed=${seed} past`).toContain(`sed -n '${pastStart},${pastEnd}p'`);
          expect(past, `seed=${seed} past`).not.toContain("end of file");
          expect(past, `seed=${seed} past`).not.toContain("EOF");
          expect(past, `seed=${seed} past`).not.toContain("total lines");
          expect(outs.get(`fifo_${i}`), `seed=${seed} fifo`).toContain("NotRegularFile");
          expect(outs.get(`zero_${i}`), `seed=${seed} zero`).toContain("NotRegularFile");
          if (hasProcVersion) {
            expect(outs.get(`proc_${i}`), `seed=${seed} proc`).toContain("Linux");
          }
        } finally {
          gw.stop();
        }
      }
    } finally {
      cleanupFixture(f);
    }
  }, 120_000);
});
