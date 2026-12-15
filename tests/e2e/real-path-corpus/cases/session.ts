// Session cases: a kill in the middle of a tool, a cancel in the middle of a
// reply's tool calls, the group row of those calls, and a cancel after
// resume. Each checks what the screen showed, frame by frame where a flash
// matters, and what the session saved for the next request.
import { expect } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { startDynamicFakeGateway } from "../../tmux-helpers";
import type { Case } from "../lib/case";
import { Held, shellCall } from "../lib/hold";
import { Reply, gate } from "../lib/gateway";
import { frameGrids, texts } from "../lib/screen";
import { logRecords, rootSession, saved, waitForTurnsEnded } from "../lib/state";
import { Tui, until } from "../lib/tui";
import { exitAndCheckTerminal, turn } from "./common";

const TURN_FILES = [
  "src/core/agent/**",
  "src/core/agents/**",
  "src/core/session/**",
  "src/core/session_manager/**",
  "src/core/continuation/**",
  "src/core/quiesce/**",
  "src/core/execution/**",
  "src/tools/shell/**",
  "src/ui/transcript/**",
  "src/ui/render_engine/transcript_*.zig",
  "src/core/app/app_session_runtime.zig",
  "src/core/app/app_worker_runtime.zig",
  "src/core/app/app_input_runtime.zig",
];

/// A gateway that answers the n-th model request with `answers[n]`, and any
/// later one with `REPLY_<n>`, and keeps every request body.
function scriptedGateway(answers: Array<() => Response>) {
  const bodies: string[] = [];
  const gateway = startDynamicFakeGateway((body) => {
    bodies.push(body);
    const next = answers[bodies.length - 1];
    return next ? next() : new Reply([{ text: `REPLY_${bodies.length}` }]).response();
  });
  return { gateway, bodies };
}

/// Every tool result the saved history holds, by call id.
function savedToolResults(history: any[]): Map<string, number> {
  const counts = new Map<string, number>();
  for (const entry of history) {
    for (const step of entry.execution?.tool_steps ?? []) {
      for (const result of step.results ?? step.tool_results ?? []) {
        const id = String(result.tool_call_id ?? result.id ?? "");
        counts.set(id, (counts.get(id) ?? 0) + 1);
      }
    }
  }
  return counts;
}

const c25: Case = {
  id: "C25",
  title: "a resume after kill -9 in the middle of a tool answers it as partly run, once",
  bugs: ["R3.4", "R3.3"],
  covers: TURN_FILES,
  splits: ["kill-mid-tool"],
  async run(ctx) {
    const hold = new Held(ctx.run.workspace, "hold");
    const ran = join(ctx.run.workspace, "ran.txt");
    const { gateway, bodies } = scriptedGateway([
      () => new Reply([shellCall("call_hold", `echo RAN >> ran.txt; ${hold.command}`)]).response(),
      () => new Reply([{ text: "AFTER_RESUME" }]).response(),
      () => new Reply([{ text: "AFTER_RESUME_2" }]).response(),
    ]);
    const first = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway) });
    let resumed: Tui | undefined;
    try {
      await first.submit("q1");
      await until(() => existsSync(ran) && hold.running(), "the command to start");
      process.kill(first.pid(), "SIGKILL");
      expect(await first.exited()).toBe(137);
      // The log a kill left is readable up to its last whole line.
      logRecords(ctx.run.home, rootSession(ctx.run.home), false);

      resumed = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway), args: ["-c"] });
      await resumed.settle();
      // fx resumes the interrupted request on its own.
      await waitForTurnsEnded(ctx.run.home, 1);
      await resumed.settle();
      await turn(ctx, resumed, "q2");
      // Every request after the kill answers the call as partly run, never as
      // a success, and the command did not run again.
      expect(bodies.length).toBeGreaterThan(1);
      for (const body of bodies.slice(1)) expect(body).toContain("fx stopped while this tool was running, so it may have partly run.");
      expect(readFileSync(ran, "utf8")).toBe("RAN\n");
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(JSON.stringify(session.history)).toContain("may have partly run");
      const rows = texts(resumed.screen());
      const callRows = rows.filter((row) => /^[●✗▪] .*\becho\b/.test(row));
      expect(callRows.length).toBe(1);
      // The call's result is unknown: its row claims no success.
      expect(callRows[0]).not.toContain("✓");
      await exitAndCheckTerminal(ctx, resumed);
      logRecords(ctx.run.home, rootSession(ctx.run.home));
      return {};
    } finally {
      hold.release();
      await first.kill();
      await resumed?.kill();
      gateway.stop();
    }
  },
};

/// The group row of a reply's calls in a frame, if it shows: `● Running ...`
/// or `● Ran ...`.
function groupRow(grid: readonly string[]): string | undefined {
  return grid.find((row) => /^● (Running|Ran) /.test(row));
}

const c26: Case = {
  id: "C26",
  title: "a cancel during a reply's tool calls ends every call once, with no checkmark",
  bugs: ["cancel during tool calls", "triple cancel (today)"],
  covers: TURN_FILES,
  splits: ["cancel-first-call"],
  openBug: "trial 3 finding: a cancel during a reply's three calls shows its cancel notice three times",
  async run(ctx) {
    const holds = [1, 2, 3].map((n) => new Held(ctx.run.workspace, `call${n}`));
    const { gateway, bodies } = scriptedGateway([
      () => new Reply(holds.map((hold, index) => shellCall(`call_${index + 1}`, hold.command))).response(),
      () => new Reply([{ text: "AFTER_CANCEL" }]).response(),
    ]);
    const tui = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway) });
    try {
      await tui.submit("q1");
      await until(() => holds[0]!.running(), "the first call to start");
      await tui.write("\x1b");
      await tui.waitForText("esc again to interrupt");
      await tui.write("\x1b");
      await waitForTurnsEnded(ctx.run.home, 0);
      await tui.settle();
      // Cancel stops the running command (R2.4); the others never start.
      await until(() => holds.every((hold) => !hold.running()), "every command to stop");
      const grids = frameGrids(ctx.run.tape);
      const checked = grids.map(groupRow).filter((row) => row !== undefined && row.includes("✓"));
      expect(checked).toEqual([]);
      const finalRows = texts(tui.screen());
      const finalRow = groupRow(finalRows);
      expect(finalRow === undefined || !finalRow.startsWith("● Running")).toBe(true);
      expect(finalRows.filter((row) => row.includes("What can fx do differently?")).length).toBe(1);
      await turn(ctx, tui, "q2");
      expect(bodies[1]).toContain("<turn_aborted>");
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      const results = savedToolResults(session.history);
      for (const [id, count] of results) expect([id, count]).toEqual([id, 1]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      holds.forEach((hold) => hold.release());
      await tui.kill();
      gateway.stop();
    }
  },
};

const c27: Case = {
  id: "C27",
  title: "a group row shows its checkmark only after its last call",
  bugs: ["grouped-row checkmark flash (today)"],
  covers: TURN_FILES,
  splits: ["in-order"],
  openBug: "grouped-row checkmark flash (reported today; no fix in main yet)",
  async run(ctx) {
    const holds = [1, 2, 3].map((n) => new Held(ctx.run.workspace, `call${n}`));
    const { gateway } = scriptedGateway([
      () => new Reply(holds.map((hold, index) => shellCall(`call_${index + 1}`, hold.command))).response(),
      () => new Reply([{ text: "GROUP_DONE" }]).response(),
    ]);
    const tui = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway) });
    try {
      await tui.submit("q1");
      for (const hold of holds) {
        await hold.waitStarted();
        hold.release();
      }
      await waitForTurnsEnded(ctx.run.home, 0);
      await tui.settle();
      // From the first frame with the checkmark on, the group never runs again.
      const rows = frameGrids(ctx.run.tape).map(groupRow);
      const firstCheck = rows.findIndex((row) => row?.includes("✓"));
      expect(firstCheck).toBeGreaterThanOrEqual(0);
      const after = rows.slice(firstCheck).filter((row) => row?.startsWith("● Running"));
      expect(after).toEqual([]);
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      for (const [id, count] of savedToolResults(session.history)) expect([id, count]).toEqual([id, 1]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      holds.forEach((hold) => hold.release());
      await tui.kill();
      gateway.stop();
    }
  },
};

const c28: Case = {
  id: "C28",
  title: "after a resume, one interrupt (Esc, Esc) stops the turn and shows one notice",
  bugs: ["triple cancel after resume (today)"],
  covers: TURN_FILES,
  splits: ["resume-then-cancel"],
  async run(ctx) {
    const never = gate();
    const held = new Reply([{ text: "partial " }, { hold: never.promise }, { text: "never" }]);
    const { gateway, bodies } = scriptedGateway([
      () => new Reply([{ text: "FIRST_DONE" }]).response(),
      () => held.response(),
      () => new Reply([{ text: "AFTER_CANCEL" }]).response(),
    ]);
    const first = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway) });
    let resumed: Tui | undefined;
    try {
      await turn(ctx, first, "q1");
      expect(await first.exit()).toBe(0);
      resumed = await Tui.start(ctx.run, { bin: ctx.bin, cols: 90, rows: 30, env: ctx.run.env(gateway), args: ["-c"] });
      await resumed.settle();
      await resumed.submit("q2");
      await held.whenStarted;
      await resumed.waitForText("partial");
      await resumed.write("\x1b");
      await resumed.waitForText("esc again to interrupt");
      await resumed.write("\x1b");
      // The second Esc ends the turn: the reply's stream closes and the turn
      // is saved, with no third press.
      await until(() => held.cancelled, "the held reply to be cancelled after two presses", 5_000);
      await waitForTurnsEnded(ctx.run.home, 1, 10_000);
      await resumed.settle();
      const scrollback = await resumed.scrollback();
      expect(scrollback.split("What can fx do differently?").length - 1).toBe(1);
      await turn(ctx, resumed, "q3");
      expect(bodies.at(-1)).toContain("<turn_aborted>");
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(session.history.length).toBe(3);
      await exitAndCheckTerminal(ctx, resumed);
      return {};
    } finally {
      never.open();
      await first.kill();
      await resumed?.kill();
      gateway.stop();
    }
  },
};

export const sessionCases: Case[] = [c25, c26, c27, c28];
