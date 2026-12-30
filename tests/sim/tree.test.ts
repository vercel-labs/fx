// The tree check must fail for each way that a turn can go wrong.
import { expect, test } from "bun:test";
import type { Seen } from "./fx";
import { compare } from "./tree";

const log = (name: string, data: object): Seen => ({ at: 0, room: "trace", name, data, log: `1798425439951 [x] event=${name}` });
const at = { turn_id: "1", step_id: "1" }, call = { ...at, call_id: "call_1" };
const good = [
  log("prompt_start", { turn_id: "1" }),
  log("step_begin", { ...at, step_index: "1" }),
  log("synced_before_send", at),
  log("after_request_send", at),
  log("tool_call", { ...call, name: "shell" }),
  log("permission_decision", { ...call, decision: "once" }),
  log("execution_start", call),
  log("prompt_finish", { turn_id: "1" }),
];
const expected = `
  turn
    step 1
      chat saved
      request sent
      tool shell
        permission: once
        tool starts
    turn ends
`;
const without = (n: number) => good.filter((_, i) => i !== n);
const swapped = (a: number, b: number) => good.map((e, i) => (i === a ? good[b]! : i === b ? good[a]! : e));

test("the right turn passes, and an unknown log line changes nothing", () => {
  expect(compare(good, expected)).toBeUndefined();
  expect(compare([...good, log("something_new", at)], expected)).toBeUndefined();
});
test("a missing step fails", () => expect(compare(without(2), expected)).toContain("-     chat saved   <- fx did not do this"));
test("a step in the wrong order fails", () => expect(compare(swapped(5, 6), expected)).toContain("fx did this"));
test("one step too many fails, and shows its log line", () => {
  const twice = compare([...good.slice(0, 4), good[3]!, ...good.slice(4)], expected);
  expect(twice).toContain("+     request sent   <- fx did this");
  expect(twice).toContain("log: [x] event=after_request_send");
});
test("a step of a tool call that never began fails", () => expect(compare(without(4), expected)).toContain('"permission: once" has no call'));
test("a subagent's steps stay in its own turn, also when both run at once", () => {
  const child = good.map((e) => ({ ...e, data: { ...e.data, turn_id: "2", step_id: e.data.step_id && "2", subagent_id: "1" } }));
  const mixed = good.flatMap((e, i) => [e, child[i]!]);
  expect(compare(mixed, expected + expected.replace("turn", "subagent turn"))).toBeUndefined();
});
test("a recovery wait, the person's answer, and fx's own poll show under the step that waited", () => {
  const wait = { event: "failed", status: "need_user", send: "false" };
  const answer = { event: "user_continue", status: "none", send: "true" };
  const poll = { event: "tick", status: "need_user", send: "true" };
  const withWait = [...good.slice(0, 4), log("step", { ...at, ...wait }), log("step", { ...at, ...answer }), log("step", { ...at, ...poll }), ...good.slice(4)];
  expect(compare(withWait, `
    turn
      step 1
        chat saved
        request sent
        needs the user
        user sends again
        fx sends again on its own
        tool shell
          permission: once
          tool starts
      turn ends
  `)).toBeUndefined();
});
test("a recovery tick that changed only the countdown leaves the tree alone", () => {
  const tick = { event: "tick", status: "need_user", send: "false" };
  expect(compare([...good.slice(0, 4), log("step", { ...at, ...tick }), ...good.slice(4)], expected)).toBeUndefined();
});
test("a recovery wait in the wrong place fails", () => {
  const wait = log("step", { ...at, event: "failed", status: "need_user", send: "false" });
  const moved = [...good.slice(0, 2), wait, ...good.slice(2)];
  expect(compare(moved, expected)).toContain("needs the user   <- fx did this");
});
test("a content filter resend shows under the step that resends", () => {
  const resend = log("content_filter_resend", { ...at, attempt: "2", model: "anthropic/claude-opus-5.5" });
  expect(compare([...good.slice(0, 4), resend, ...good.slice(4)], `
    turn
      step 1
        chat saved
        request sent
        content filter blocked, sends again
        tool shell
          permission: once
          tool starts
      turn ends
  `)).toBeUndefined();
});

test("a hanging Fx.start ends at SIM_LIMIT_MS, retries once, and reports ERROR", () => {
  const { mkdtempSync, readFileSync, rmSync, writeFileSync } = require("node:fs"), { tmpdir } = require("node:os"), { join } = require("node:path");
  const dir = mkdtempSync(join(tmpdir(), "sim-hang-")), log = join(dir, "log"), preload = join(dir, "p.ts");
  try {
    writeFileSync(preload, `import { appendFileSync } from "node:fs"; import { Fx } from ${JSON.stringify(join(import.meta.dir, "fx"))};
      Fx.start = (async (_s: any, id = "") => { appendFileSync(${JSON.stringify(log)}, id + "\\n"); await new Promise(() => {}); }) as any;`);
    const r = Bun.spawnSync([process.execPath, "--preload", preload, "run.ts", "PERM-1", "--fx", "pr", "--jobs", "1"], { cwd: import.meta.dir, env: { ...process.env, SIM_LIMIT_MS: "60" }, timeout: 2_000 });
    const out = r.stdout.toString() + r.stderr.toString(), ids = readFileSync(log, "utf8").trim().split("\n");
    expect(r.exitCode).toBe(2);
    expect(ids.length).toBe(2);
    expect(ids[1]).toBe(`${ids[0]}-again`);
    expect(out).toContain("ERROR");
    expect(out).not.toContain("BROKEN");
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a story must check both result and way, not just one with screens", () => {
  const { mkdtempSync, rmSync, writeFileSync } = require("node:fs"), { tmpdir } = require("node:os"), { join } = require("node:path");
  const dir = mkdtempSync(join(tmpdir(), "sim-kinds-")), preload = join(dir, "p.ts");
  const runCase = (body: string) => {
    writeFileSync(preload, `import { Fx } from ${JSON.stringify(join(import.meta.dir, "fx"))};
      import perms from ${JSON.stringify(join(import.meta.dir, "stories", "permissions"))};
      Fx.start = (async () => ({ crashed: async () => false, stop: async () => {}, look: async () => {}, timeline: [], screens: async () => [], box: { doing: "", read: async () => "" } })) as any;
      perms[0]!.run = async (_fx, check) => { ${body} };`);
    return Bun.spawnSync([process.execPath, "--preload", preload, "run.ts", "PERM-1", "--fx", "pr", "--jobs", "1"], { cwd: import.meta.dir, timeout: 5_000 });
  };
  try {
    for (const [label, body] of [
      ["result+screens", 'check.result("ok", true); check.screens(["hi"], ["hi"]);'],
      ["way+screens", 'check.way("ok", true); check.screens(["hi"], ["hi"]);'],
    ] as const) {
      const r = runCase(body), out = r.stdout.toString() + r.stderr.toString();
      expect(r.exitCode, `${label}: ${out}`).toBe(1);
      expect(out, label).toContain("this story must check the result and the way");
    }
    const ok = runCase('check.result("ok", true); check.way("ok", true);');
    expect(ok.exitCode, ok.stdout.toString() + ok.stderr.toString()).toBe(0);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test("a hanging makeReady times out, kills its QEMU, and is removed from the cache so the next start retries", async () => {
  const { Box } = await import("./box");
  const orig = (Box as any).makeReady, prev = process.env.SIM_READY_TIMEOUT_MS;
  let calls = 0, killed = 0;
  process.env.SIM_READY_TIMEOUT_MS = "50";
  (Box as any).makeReady = async (_r: string, _m: number, _d: number, _f: string, maker?: any) => {
    if (++calls === 1) { if (maker) maker.qemu = { kill: () => { killed += 1; }, exited: Promise.resolve(0) }; await new Promise(() => {}); }
    throw new Error("second");
  };
  try {
    await expect(Box.start({ memoryMb: 12345, diskMb: 67, fx: "pr" }, "m1")).rejects.toThrow(/makeReady timed out/);
    expect(killed).toBe(1);
    await expect(Box.start({ memoryMb: 12345, diskMb: 67, fx: "pr" }, "m2")).rejects.toThrow("second");
    expect(calls).toBe(2);
  } finally { (Box as any).makeReady = orig; if (prev === undefined) delete process.env.SIM_READY_TIMEOUT_MS; else process.env.SIM_READY_TIMEOUT_MS = prev; }
}, 1_500);
