// A resumed session's history fills scrollback a byte budget a frame while
// the live turn stays on screen (`tests/tla/flow_ledger/FlowLedger.tla`).
// Each test checks what the person sees, frame by frame, from fx's own
// terminal tape: the live turn after every frame (LiveShown), every history
// row once and in order at the end (ScrollbackOrdered), no frame over the
// budget (FrameBudget), and a fill that finishes (Completes). Set
// `FX_RESUME_FILL_KEEP=1` to keep each case's trace, tape and scrollback.
import { describe, expect, test } from "bun:test";
import { FX_BIN } from "../evals/eval-helpers";
import { BUSY_REDRAW_MESSAGE, FRAME_BYTES, TIMEOUT, TRANSCRIPT_VIEW_HINT, measureResizes, refusalAfterStop, resumeWithLiveTurn } from "./resume-fill-harness";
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

describe("the harness reads only what fx traces after the stop", () => {
  // A cut and its recovering commit from before the stop must not satisfy the
  // wait for a write the stopped terminal refused, nor move where the frames
  // planned while it is stopped are counted from.
  const cut = (at: string) =>
    `${at} [frame_commit] wire_frame bytes=136721 accepted_bytes=22721 applied_scroll_rows=197 cleanup=none err=WouldBlock\n` +
    `${at} [scroll] transcript_transition_commit state=recovering accepted_semantic_rows=197 remaining_semantic_rows=1212\n`;
  const beforeStop = "1 [scroll] document_append_plan raw_bytes=131045\n" + cut("2") + "3 [scroll] transcript_transition_commit state=stable start=11980\n";

  test("a cut from before the stop is not a refusal after it", () => {
    expect(refusalAfterStop(beforeStop + "4 [terminal] progress owed bytes=71\n", beforeStop.length)).toBeNull();
  });

  test("a recovering commit after the stop needs a refused write after the stop", () => {
    const trace = beforeStop + "4 [scroll] transcript_transition_commit state=recovering accepted_semantic_rows=0\n";
    expect(refusalAfterStop(trace, beforeStop.length)).toBeNull();
  });

  test("a cut after the stop is found at its recovering commit", () => {
    const trace = beforeStop + cut("4") + "5 [terminal] progress owed bytes=71\n";
    const commit = trace.lastIndexOf("transcript_transition_commit state=recovering");
    expect(commit).toBeGreaterThan(beforeStop.length);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(commit);
  });

  test("a recovering commit after the stop that comes before its refused write is not a refusal", () => {
    // The refused write's own frame has not committed yet.
    const trace = beforeStop +
      "4 [scroll] transcript_transition_commit state=recovering accepted_semantic_rows=0\n" +
      "5 [frame_commit] wire_frame bytes=4078 accepted_bytes=3585 applied_scroll_rows=0 cleanup=none err=WouldBlock\n";
    expect(refusalAfterStop(trace, beforeStop.length)).toBeNull();
  });

  test("two cuts after the stop are found at the second one's recovering commit", () => {
    const trace = beforeStop + cut("4") + cut("5") + "6 [terminal] progress owed bytes=71\n";
    const first = trace.indexOf("transcript_transition_commit state=recovering", beforeStop.length);
    const last = trace.lastIndexOf("transcript_transition_commit state=recovering");
    expect(last).toBeGreaterThan(first);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(last);
  });
});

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

  test("a busy terminal stopped at fx's start: the cut inside the history append is owed, and the fill finishes once, in order", async () => {
    // fx's writes do not wait (FXC-3067). Nothing reads the terminal, so the
    // first history slice is cut inside its append and its cleanup is
    // refused too; both stay owed until the terminal takes bytes again.
    const result = await resumeWithLiveTurn({ lines: 3000, send: "launch", busyTerminal: true, stopReader: "at_start" });
    expect(result.stop?.owed_at_stop).toBe(true);
    expect(result.partial_frames.inside_append).toBeGreaterThan(0);
    expect(result.partial_frames.cleanup_owed).toBeGreaterThan(0);
    // fx builds no frame for a terminal that cannot take bytes: a frame
    // while it is stopped runs only when the poll shows room, and takes some.
    expect(result.stop!.frames_taking_nothing).toBe(0);
    expect(result.stop!.cpu_seconds).toBeLessThan(1);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test("a busy terminal stopped while the turn runs: the turn's rows land while fx recovers, and the recovery ends stable", async () => {
    // The turn's tool rows and the first lines of its reply land after a
    // frame the terminal took only part of, so the frame that recovers from
    // the cut finds rows it never planned for.
    const result = await resumeWithLiveTurn({
      lines: 6000,
      send: "launch",
      busyTerminal: true,
      sliceBytes: 16 * 1024,
      stopReader: "after_turn_starts",
      toolWhileStopped: true,
      textWhileStopped: "reply line one\nreply line two\nreply line three\n",
    });
    expect(result.stop?.owed_at_stop).toBe(true);
    expect(result.partial_frames.live_while_recovering).toBeGreaterThan(0);
    expect(result.stop!.frames_taking_nothing).toBe(0);
    expect(result.stop!.cpu_seconds).toBeLessThan(1);
    expect(result.scrollback).toEqual({ history_rows: 6000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 8);

  for (const replyRows of [1500, 4000]) {
    test(`a busy terminal stopped while a reply of ${replyRows} rows streams: the cut inside its live append is recovered, and every reply row lands once, in order`, async () => {
      // FXC-3246: the frame after the cut started its append where the cut
      // frame's append had started, so it wrote the rows the cut had
      // scrolled into scrollback a second time, and fx ended with "invalid
      // frame scroll plan". The reply is several times the terminal's
      // buffer, so the cut falls inside its append.
      const result = await resumeWithLiveTurn({
        lines: 20,
        send: "launch",
        busyTerminal: true,
        stopReader: "after_turn_starts",
        replyWhileStopped: replyRows,
      });
      // A cut always comes; whether one falls inside the 1500 rows' append
      // depends on how much tmux buffers, so only the 4000 rows must have one.
      expect(result.partial_frames.cut).toBeGreaterThan(0);
      if (replyRows >= 4000) expect(result.partial_frames.inside_append).toBeGreaterThan(0);
      expect(result.stop!.frames_taking_nothing).toBe(0);
      expect(result.stop!.cpu_seconds).toBeLessThan(1);
      expect(result.reply).toEqual({ history_rows: replyRows, repeats: 0, out_of_order: 0, first_missing: [] });
      expect(result.reply_damaged).toEqual({ damaged: 0, first_damaged: [] });
      expect(result.language_retries).toBe(0);
      expect(result.scrollback).toEqual({ history_rows: 20, repeats: 0, out_of_order: 0, first_missing: [] });
      expect(result.prompt_rows).toBe(1);
      expect(result.key_shown).toBe(true);
    }, TIMEOUT * 6);
  }

  // Characters a terminal draws other than one cell each: East Asian Wide,
  // 41 of them after the row's number and its indent, so the last one ends
  // exactly at the last of the 100 columns; emoji joined by ZWJ, with a
  // variation selector, and flags; combining marks; and East Asian
  // Ambiguous characters, which a terminal draws one cell or two by its own
  // setting. Rows of one paragraph can rewrap while the reply grows, so the
  // reply ends before the run waits for them. Each row must reach tmux's
  // grid whole wherever the cut falls in it (FXC-3248, FXC-3228). A reply in
  // Japanese needs a prompt in Japanese, or fx's response-language check
  // drops it and asks again.
  const wideRows: { what: string; text: string; prompt?: string }[] = [
    { what: "wide CJK that ends at the last column", text: "日本語テスト".repeat(6) + "日本語テス", prompt: "3つのファイルを読んでください。" },
    { what: "emoji joined by ZWJ, with a variation selector, and flags", text: "👩‍💻 ❤️ 🇯🇵 ".repeat(8) },
    { what: "combining marks", text: "e\u0301a\u0308o\u0302 ".repeat(10) },
    { what: "East Asian Ambiguous characters", text: "“quoted” — ±×÷ ─│ … ".repeat(3) },
  ];
  for (const { what, text, prompt } of wideRows) {
    test(`a busy terminal stopped while a reply of ${what} streams: every row reaches the terminal whole`, async () => {
      const result = await resumeWithLiveTurn({
        lines: 20,
        send: "launch",
        prompt,
        busyTerminal: true,
        stopReader: "after_turn_starts",
        replyWhileStopped: 600,
        replyRowText: text,
        replyEndsBeforeFill: true,
      });
      expect(result.partial_frames.cut).toBeGreaterThan(0);
      expect(result.stop!.frames_taking_nothing).toBe(0);
      expect(result.language_retries).toBe(0);
      expect(result.reply).toEqual({ history_rows: 600, repeats: 0, out_of_order: 0, first_missing: [] });
      expect(result.reply_damaged).toEqual({ damaged: 0, first_damaged: [] });
      expect(result.prompt_rows).toBe(1);
    }, TIMEOUT * 6);
  }

  test("a screen cleared outside fx after it recovered from a cut: the next key's cursor check sees the clear", async () => {
    // While its terminal holds a cut frame, fx starts no cursor check and
    // ignores the answer to one it started before, since the cursor is not
    // where the footer says. Once the recovery commits, checks count again.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "at_start",
      clearAfterRecovery: true,
    });
    expect(result.native_clear?.cuts_before_clear).toBeGreaterThan(0);
    expect(result.native_clear!.recovering_at_clear).toBe(false);
    expect(result.native_clear!.checks_after_clear[0]).toBe("mismatch");
    expect(result.native_clear!.recovery_requested).toBe(true);
    expect(result.native_clear!.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test("progress reports a stopped terminal cannot take for a minute: fx keeps running, owes only the newest, and sends it once", async () => {
    // A running turn reports its progress (OSC 9;4) again every 5 s. The
    // terminal needs only the newest, so a report that waits whole gives way
    // to the next one, and the queue of bytes fx owes stays small however
    // long the stall (`tests/tla/flow_ledger/OwedQueue.tla` ProgressBounded).
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "after_turn_starts",
      progressWhileStopped: { reports: 11 },
    });
    expect(result.progress!.owed_reports).toBeGreaterThanOrEqual(11);
    expect(result.progress!.most_owed_progress).toBe(1);
    expect(result.progress!.most_owed_bytes).toBeLessThan(1024);
    expect(result.progress!.sent_after_resume).toBe(1);
    expect(result.stop!.cpu_seconds).toBeLessThan(2);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 10);

  test("a busy terminal stopped while fx resizes: fx ends, saying the terminal could not take the redraw", async () => {
    // A resize redraws the whole flow in one frame. A busy terminal takes only
    // part of it, and the next frame would redraw it all again from the start,
    // so fx ends instead of trying forever (FXC-3067 recovers only fill and
    // live frames).
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "at_start",
      resizeWhileStopped: { cols: 90, rows: 36 },
      expectExit: true,
    });
    expect(result.exit?.ended).toBe(true);
    expect(result.exit!.reset_cuts).toBeGreaterThan(0);
    expect(result.exit!.stderr).toStartWith(`fx: ${BUSY_REDRAW_MESSAGE}\n`);
  }, TIMEOUT * 6);

  test("a theme change on a busy terminal: fx ends, saying the terminal could not take the redraw", async () => {
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      // fx reads the terminal's theme reports once its composer shows.
      duringFill: async (terminal, _trace, steps) => {
        await terminal.waitForComposer(TIMEOUT);
        steps.switchTheme();
      },
      expectExit: true,
    });
    expect(result.exit?.ended).toBe(true);
    expect(result.exit!.reset_cuts).toBeGreaterThan(0);
    expect(result.exit!.stderr).toStartWith(`fx: ${BUSY_REDRAW_MESSAGE}\n`);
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
