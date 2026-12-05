// A resumed session's history fills scrollback a byte budget a frame while
// the live turn stays on screen (`tests/tla/flow_ledger/FlowLedger.tla`).
// Each test checks what the person sees, frame by frame, from fx's own
// terminal tape: the live turn after every frame (LiveShown), every history
// row once and in order at the end (ScrollbackOrdered), no frame over the
// budget (FrameBudget), and a fill that finishes (Completes). Set
// `FX_RESUME_FILL_KEEP=1` to keep each case's trace, tape and scrollback.
import { describe, expect, test } from "bun:test";
import { FX_BIN } from "../evals/eval-helpers";
import { FRAME_BYTES, TIMEOUT, TRANSCRIPT_VIEW_HINT, measureResizes, resumeWithLiveTurn } from "./resume-fill-harness";
import { tmuxAvailable } from "./tmux-helpers";

/// The stress cases run only with `FX_RESUME_FILL_STRESS=1`. They take
/// minutes, and the resize one reports numbers rather than checking them.
/// `FX_RESUME_FILL_BIN` points them at another build, such as main's.
const STRESS = process.env.FX_RESUME_FILL_STRESS === "1";
const STRESS_BIN = process.env.FX_RESUME_FILL_BIN ?? FX_BIN;

function expectFacts(result: Awaited<ReturnType<typeof resumeWithLiveTurn>>, lines: number) {
  expect(result.scrollback).toEqual({ history_rows: lines, repeats: 0, out_of_order: 0, first_missing: [] });
  expect(result.prompt_rows).toBe(1);
  expect(result.frames.largest_write).toBeLessThanOrEqual(FRAME_BYTES);
  expect({ shown: result.frames.shown, hidden: result.frames.hidden, first_hidden: result.frames.first_hidden })
    .toEqual({ shown: true, hidden: 0, first_hidden: "" });
}

describe.skipIf(!tmuxAvailable())("tui: a resumed history fills scrollback while the live turn stays on screen", () => {
  test("fx --resume with a prompt: the turn shows after every frame, and every row lands once, in order", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 3000, send: "launch" }), 3000);
  }, TIMEOUT * 6);

  test("a prompt typed while the history is written: the turn shows after every frame", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 3000, send: "typed", sliceBytes: 16 * 1024 }), 3000);
  }, TIMEOUT * 6);

  test("a session opened from the picker: every frame stays within the budget while it fills", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 3000, send: "picker", sliceBytes: 16 * 1024 }), 3000);
  }, TIMEOUT * 6);

  test("more than 65,535 owed rows (40,000 long lines): the fill finishes, once, in order", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 40_000, send: "launch" }), 40_000);
  }, TIMEOUT * 12);

  test("a tool row that replaces itself many times during the fill: the fill still finishes", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 6000, send: "launch", tool: "storm" }), 6000);
  }, TIMEOUT * 8);

  test("Ctrl+O opened and closed during the fill: the fill goes on after it closes", async () => {
    expectFacts(await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      duringFill: async (terminal) => {
        await terminal.waitForComposer(TIMEOUT);
        await terminal.sendKeys("C-o");
        await terminal.waitForText(TRANSCRIPT_VIEW_HINT, TIMEOUT);
        await terminal.sendKeys("C-o");
        await terminal.waitForComposer(TIMEOUT);
      },
    }), 3000);
  }, TIMEOUT * 6);

  test("Esc and a second prompt during the fill: both prompts land once, after the history", async () => {
    const result = await resumeWithLiveTurn({ lines: 3000, send: "launch", escThenSecond: true });
    expectFacts(result, 3000);
    expect(result.second_rows).toBe(1);
  }, TIMEOUT * 6);

  test("a resize during the fill keeps its one-frame replay: every row lands once, in order", async () => {
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      duringFill: async (terminal) => {
        await terminal.waitForComposer(TIMEOUT);
        await terminal.resizeWindow(70, 30);
        await terminal.waitForComposer(TIMEOUT);
        await terminal.resizeWindow(100, 40);
        await terminal.waitForComposer(TIMEOUT);
      },
    });
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
  }, TIMEOUT * 6);
});

describe.skipIf(!tmuxAvailable() || !STRESS)("tui: a resumed history fill under stress", () => {
  test("about 20 MB of history (55,000 long lines): the fill finishes, once, in order, a budget a frame", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 55_000, send: "launch", bin: STRESS_BIN }), 55_000);
  }, TIMEOUT * 20);

  test("resizes on a huge session after the fill: numbers only, and every row still lands once, in order", async () => {
    let numbers: Awaited<ReturnType<typeof measureResizes>> | undefined;
    const result = await resumeWithLiveTurn({
      lines: 40_000,
      send: "launch",
      bin: STRESS_BIN,
      afterFill: async (terminal) => {
        numbers = await measureResizes(terminal, [[60, 30], [160, 50], [60, 30], [160, 50], [100, 40]]);
      },
    });
    // Resize keeps its one-frame replay, so its numbers are reported, not
    // checked: compare them with the same run against main's build.
    console.log(JSON.stringify({ resize: numbers, bin: STRESS_BIN }));
    expect(result.scrollback).toEqual({ history_rows: 40_000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
  }, TIMEOUT * 20);
});
