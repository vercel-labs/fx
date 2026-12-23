// A resumed session's history fills scrollback a byte budget a frame while
// the live turn stays on screen (`tests/tla/flow_ledger/FlowLedger.tla`).
// Each test checks what the person sees, frame by frame, from fx's own
// terminal tape: the live turn after every frame (LiveShown), every history
// row once and in order at the end (ScrollbackOrdered), no frame over the
// budget (FrameBudget), and a fill that finishes (Completes). Set
// `FX_RESUME_FILL_KEEP=1` to keep each case's trace, tape and scrollback.
import { describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import { owesTerminal, refusalAfterStop, refusalOfStoppedTerminal, requireTerminalScope, stopBusyReader } from "./busy-terminal";
import { DONE, FRAME_BYTES, PROMPT_ROW, TIMEOUT, TRANSCRIPT_VIEW_HINT, endedFrames, exitStatus, frameFacts, historyWritten, measureResizes, outputEvents, owedFrameTails, paintedRead, partialFrames, progressSent, resumeWithLiveTurn, scrollbackFacts, settledScrollbackRead, type OutputEvent } from "./resume-fill-harness";
import { composerContains, tmuxAvailable, turnSettled } from "./tmux-helpers";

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

describe("the harness reads fx's exit status only once the relay wrote it whole", () => {
  test("an exit file that holds no whole status yet is no status, never a clean exit", () => {
    const folder = mkdtempSync(join(tmpdir(), "fx-exit-status-"));
    try {
      const exitFile = join(folder, "exit");
      expect(exitStatus(exitFile)).toBeUndefined();
      for (const partial of ["", "-", " ", "1\n2"]) {
        writeFileSync(exitFile, partial);
        expect({ partial, status: exitStatus(exitFile) }).toEqual({ partial, status: undefined });
      }
      for (const [text, status] of [["0", 0], ["1", 1], ["130", 130], ["-2", -2]] as const) {
        writeFileSync(exitFile, text);
        expect(exitStatus(exitFile)).toBe(status);
      }
    } finally {
      rmSync(folder, { recursive: true, force: true });
    }
  });
});

describe("the harness reads only what fx traces after the stop", () => {
  // A refused write and its commit from before the stop must not satisfy the
  // wait for a write the stopped terminal refused, nor move where the frames
  // planned while it is stopped are counted from.
  // The lines fx traces: its tty writer's own `terminal_state` line follows
  // each change to what it owes the terminal (`OwedBytes.noteState`).
  const owed = (at: string) =>
    `${at} [terminal] frame owed bytes=114000\n` +
    `${at} [terminal] terminal_state owed_bytes=114000 blocked=true\n` +
    `${at} [frame_commit] wire_frame bytes=136721 accepted_bytes=22721 applied_scroll_rows=1413 cleanup=none err=WouldBlock owed_bytes=114000\n` +
    `${at} [scroll] transcript_transition_commit state=stable start=11980 visual_offset=11980 history_visual_offset=1413\n`;
  const blockedZero = (at: string) =>
    `${at} [terminal] terminal_state owed_bytes=0 blocked=true\n` +
    `${at} [frame_commit] wire_frame bytes=4078 accepted_bytes=0 applied_scroll_rows=0 cleanup=none err=WouldBlock\n` +
    `${at} [scroll] transcript_transition_commit state=recovering accepted_semantic_rows=0 remaining_semantic_rows=0\n`;
  const drained = (at: string) =>
    `${at} [terminal] terminal_state owed_bytes=0 blocked=false\n` +
    `${at} [terminal] owed bytes drained\n`;
  const beforeStop = "1 [scroll] document_append_plan raw_bytes=131045\n" + owed("2") + drained("3");

  test("a refused write from before the stop is not a refusal after it", () => {
    expect(refusalAfterStop(beforeStop + "4 [terminal] progress owed bytes=71\n", beforeStop.length)).toBeNull();
  });

  test("a commit after the stop needs a refused write after the stop", () => {
    const trace = beforeStop + "4 [scroll] transcript_transition_commit state=stable start=11980\n";
    expect(refusalAfterStop(trace, beforeStop.length)).toBeNull();
  });

  test("an owed frame write after the stop is found at its commit", () => {
    const trace = beforeStop + owed("4") + "5 [terminal] progress owed bytes=71\n";
    const commit = trace.lastIndexOf("transcript_transition_commit state=");
    expect(commit).toBeGreaterThan(beforeStop.length);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(commit);
  });

  test("a zero-byte refusal after the stop is found at its recovering commit", () => {
    const trace = beforeStop + blockedZero("4") + "5 [terminal] progress owed bytes=71\n";
    const commit = trace.lastIndexOf("transcript_transition_commit state=recovering");
    expect(commit).toBeGreaterThan(beforeStop.length);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(commit);
  });

  test("a commit after the stop that comes before its refused write is not a refusal", () => {
    // The refused write's own frame has not committed yet.
    const trace = beforeStop +
      "4 [scroll] transcript_transition_commit state=stable start=11980\n" +
      "5 [frame_commit] wire_frame bytes=4078 accepted_bytes=3585 applied_scroll_rows=0 cleanup=none err=WouldBlock owed_bytes=493\n";
    expect(refusalAfterStop(trace, beforeStop.length)).toBeNull();
  });

  test("two refusals after the stop are found at the second one's commit", () => {
    const trace = beforeStop + owed("4") + owed("5") + "6 [terminal] progress owed bytes=71\n";
    const first = trace.indexOf("transcript_transition_commit state=", beforeStop.length);
    const last = trace.lastIndexOf("transcript_transition_commit state=");
    expect(last).toBeGreaterThan(first);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(last);
  });

  test("a control write refused after the stop (progress owed with blocked=true) counts as a refusal", () => {
    // When the 5 s progress report is the first write to hit EAGAIN on a
    // stopped terminal, writeControlBytes sets blocked=true and queues the
    // control bytes without logging err=WouldBlock; fx then plans no frames.
    const controlRefusal =
      "4 [terminal] terminal_state owed_bytes=0 blocked=true\n" +
      "4 [terminal] terminal_state owed_bytes=11 blocked=true\n" +
      "4 [terminal] progress owed bytes=11 owed_total=11 owed_progress=1 owed_titles=0\n";
    const trace = beforeStop + controlRefusal;
    const expected = trace.indexOf("terminal_state owed_bytes=11 blocked=true", beforeStop.length);
    expect(refusalAfterStop(trace, beforeStop.length)).toBe(expected);
  });

  test("an in-flight frame tail before err=WouldBlock and commit is not mistaken for a control refusal", () => {
    const inFlightFrame =
      "4 [terminal] frame owed bytes=3054\n" +
      "4 [terminal] terminal_state owed_bytes=3054 blocked=true\n";
    expect(refusalAfterStop(beforeStop + inFlightFrame, beforeStop.length)).toBeNull();
  });

  test("dropped control or frame bytes after the stop never count as a control refusal", () => {
    const canDrop =
      "4 [terminal] terminal_state owed_bytes=1 blocked=true\n" +
      "4 [terminal] progress dropped bytes=11 owed_total=1: the queue is full\n";
    const deinitDrop =
      "4 [terminal] terminal_state owed_bytes=11 blocked=true\n" +
      "4 [terminal] progress owed bytes=11 owed_total=11 owed_progress=1 owed_titles=0\n" +
      "5 [terminal] owed control bytes dropped bytes=11 reason=deinit\n" +
      "5 [terminal] terminal_state owed_bytes=0 blocked=false\n";
    const queueFullDrop =
      "4 [terminal] terminal_state owed_bytes=4096 blocked=true\n" +
      "4 [terminal] progress owed bytes=11 owed_total=4096 owed_progress=1 owed_titles=0\n" +
      "5 [terminal] progress dropped bytes=11 owed_total=4096: the queue is full\n";
    const hangupDrop =
      "4 [terminal] terminal_state owed_bytes=11 blocked=true\n" +
      "5 [terminal] owed bytes dropped: the terminal hung up owed=11\n" +
      "5 [terminal] terminal_state owed_bytes=0 blocked=false\n";
    const frameDrop =
      "4 [terminal] terminal_state owed_bytes=11 blocked=true\n" +
      "5 [terminal] owed frame bytes dropped bytes=512 reason=deinit\n";
    const drainedLater =
      "4 [terminal] terminal_state owed_bytes=11 blocked=true\n" +
      "5 [terminal] terminal_state owed_bytes=0 blocked=false\n";
    for (const tail of [canDrop, deinitDrop, queueFullDrop, hangupDrop, frameDrop, drainedLater]) {
      expect(refusalAfterStop(beforeStop + tail, beforeStop.length)).toBeNull();
    }
  });

  // The reader stops only where fx owes the terminal nothing and is not
  // blocked on it: stopped then, fx writes nothing more, so no refusal follows.
  test("fx owes the terminal from a cut until its tty writer says it owes nothing", () => {
    expect(owesTerminal(beforeStop)).toBe(false);
    expect(owesTerminal(beforeStop + owed("4"))).toBe(true);
    const partly = beforeStop + owed("4") + "5 [terminal] terminal_state owed_bytes=111952 blocked=false\n5 [terminal] owed bytes sent bytes=2048 remaining=111952\n";
    expect(owesTerminal(partly)).toBe(true);
    expect(owesTerminal(partly + drained("6"))).toBe(false);
  });

  test("a write that took no byte blocks fx, though it owes nothing", () => {
    expect(owesTerminal(beforeStop + blockedZero("4"))).toBe(true);
    expect(owesTerminal(beforeStop + blockedZero("4") + "5 [terminal] terminal_state owed_bytes=0 blocked=false\n")).toBe(false);
  });

  test("a status report owed under a scope the run does not trace still shows", () => {
    // `[program_status] report owed bytes=29` is not traced here; the tty
    // writer's own line is.
    expect(owesTerminal(beforeStop + "4 [terminal] terminal_state owed_bytes=29 blocked=true\n")).toBe(true);
  });

  test("a cut frame's owed cleanup is owed too", () => {
    const cleanup = "4 [frame_commit] wire_frame bytes=4078 accepted_bytes=3585 applied_scroll_rows=0 cleanup=owed err=WouldBlock\n4 [terminal] terminal_state owed_bytes=48 blocked=true\n";
    expect(owesTerminal(beforeStop + cleanup)).toBe(true);
    expect(owesTerminal(beforeStop + cleanup + drained("5"))).toBe(false);
  });

  test("the reader is never stopped on a trace without the terminal scope", async () => {
    expect(() => requireTerminalScope("scroll,input,session")).toThrow('does not trace fx\'s "terminal" scope');
    expect(() => requireTerminalScope("scroll,terminal_progress")).toThrow();
    expect(() => requireTerminalScope("scroll, terminal ,frame_commit")).not.toThrow();
    // A process of the test's own stands in for the tmux server: the helper
    // must refuse before it signals anything.
    const stand_in = Bun.spawn(["sleep", "30"]);
    try {
      await expect(stopBusyReader(stand_in.pid, () => "", "scroll,input,session")).rejects.toThrow('does not trace fx\'s "terminal" scope');
      expect(stand_in.exitCode).toBeNull();
    } finally {
      stand_in.kill();
      await stand_in.exited;
    }
  });

  test("an open reply gets one more row each time fx commits a frame, until a write is refused", async () => {
    let trace = "1 [scroll] transcript_transition_commit state=stable start=1\n";
    let rows = 0;
    const more = () => {
      rows++;
      trace += rows < 3
        ? `${rows + 1} [scroll] transcript_transition_commit state=stable start=1\n`
        : `${rows + 1} [frame_commit] wire_frame bytes=4078 accepted_bytes=1024 cleanup=none err=WouldBlock owed_bytes=3054\n${rows + 1} [scroll] transcript_transition_commit state=stable start=1\n`;
    };
    const refusedAt = await refusalOfStoppedTerminal(() => trace, 0, more, 5_000, 1);
    expect(rows).toBe(3);
    expect(refusedAt).toBe(trace.lastIndexOf("transcript_transition_commit state="));
  });

  test("no row goes out while fx has not committed the last one", async () => {
    const trace = "1 [scroll] transcript_transition_commit state=stable start=1\n";
    let rows = 0;
    await expect(refusalOfStoppedTerminal(() => trace, 0, () => rows++, 100, 1)).rejects.toThrow("a write the stopped terminal refused");
    expect(rows).toBe(1);
  });
});

describe("the harness reads tmux only while fx owes the terminal nothing", () => {
  // The turn's end is one synchronized frame: it clears the status row and
  // writes the reply's end, then repaints the rows above it. A busy terminal
  // took only its first 1024 bytes, which end inside a reply row, and fx owed
  // the rest for 15 ms. The pane already showed the turn's end then.
  const turnEnded = (pane: string) => pane.includes(DONE) && turnSettled(pane);
  const pane = [
    "  reply row 03976 alpha beta gamma delta alpha beta gamma delta alpha beta gam",
    "  reply row 03977 alpha beta gamma delta alpha beta gamma delta alph",
    "  reply row 03978 alpha beta gamma delta alpha beta gamma delta alpha beta gam",
    `  ${DONE}`,
    "",
    "┃",
  ].join("\n");
  const drained = "1 [terminal] terminal_state owed_bytes=0 blocked=false\n1 [terminal] owed bytes drained\n";
  const cutTurnEnd = drained +
    "2 [terminal] frame owed bytes=2688\n" +
    "2 [terminal] terminal_state owed_bytes=2688 blocked=true\n" +
    "2 [frame_commit] wire_frame bytes=3712 accepted_bytes=1024 applied_scroll_rows=1 cleanup=none err=WouldBlock owed_bytes=2688\n";

  test("a turn's end in a cut frame does not count as painted, though the pane shows it", () => {
    expect(turnEnded(pane)).toBe(true);
    expect(paintedRead(pane, drained, cutTurnEnd, turnEnded)).toBe(false);
    expect(paintedRead(pane, cutTurnEnd, cutTurnEnd, turnEnded)).toBe(false);
  });

  test("a cut whose cleanup is owed and drains while tmux answers does not count", () => {
    // A cut that falls back to an owed cleanup (no frame tail) traces
    // `cleanup=owed`, not `frame owed bytes=`; fx's tty writer still traces
    // the cleanup it owes, and then the drain.
    const after = drained +
      "2 [frame_commit] wire_frame bytes=3712 accepted_bytes=1024 applied_scroll_rows=1 cleanup=owed err=WouldBlock\n" +
      "2 [terminal] terminal_state owed_bytes=48 blocked=true\n" +
      "3 [terminal] terminal_state owed_bytes=0 blocked=false\n3 [terminal] owed bytes drained\n";
    expect(paintedRead(pane, drained, after, turnEnded)).toBe(false);
    expect(paintedRead(pane, after, after, turnEnded)).toBe(true);
  });

  test("a frame cut and drained while tmux answered does not count either", () => {
    const after = cutTurnEnd + "3 [terminal] terminal_state owed_bytes=0 blocked=false\n3 [terminal] owed bytes drained\n";
    expect(paintedRead(pane, drained, after, turnEnded)).toBe(false);
    expect(paintedRead(pane, after, after, turnEnded)).toBe(true);
  });

  test("scrollback capture waits until history catchup is settled, no new commit lands, and tmux is outside a synchronized frame", () => {
    const pendingCatchup = drained +
      "2 [scroll] transcript_transition_commit state=stable start=14988 visual_offset=14988 history_visual_offset=14986\n";
    const settled = pendingCatchup +
      "3 [scroll] transcript_transition_commit state=stable start=14988 visual_offset=14988 history_visual_offset=14988\n";
    const nextFrame = settled +
      "4 [scroll] transcript_transition_commit state=stable start=14988 visual_offset=14988 history_visual_offset=14988\n";
    expect(settledScrollbackRead(pendingCatchup, pendingCatchup, true)).toBe(false);
    expect(settledScrollbackRead(settled, nextFrame, true)).toBe(false);
    expect(settledScrollbackRead(settled, settled, false)).toBe(false);
    expect(settledScrollbackRead(settled, settled, true)).toBe(true);
  });
});

describe("the harness counts the tails of the frames a busy terminal cut", () => {
  // A resize's replay that a busy terminal took 37,096 bytes of: fx owes the
  // rest and plans no frame until all of it went out (FlowLedger.tla
  // OneFrameOwed). A tail goes out before any other owed byte, so the owed
  // bytes sent after it add up to its size first.
  const resetCut =
    "1 [scroll] transcript_transition_plan source_state=reset target_visual_offset=11993 target_total_visual_rows=12017 planned_rows=0\n" +
    "1 [terminal] frame owed bytes=729794\n" +
    "1 [terminal] terminal_state owed_bytes=729794 blocked=true\n" +
    "1 [frame_commit] wire_frame bytes=766890 accepted_bytes=37096 applied_scroll_rows=11993 cleanup=none err=WouldBlock owed_bytes=729794\n";
  const sent = (at: string, bytes: number, remaining: number) => `${at} [terminal] owed bytes sent bytes=${bytes} remaining=${remaining}\n`;
  const plan = (at: string) =>
    `${at} [scroll] transcript_transition_plan source_state=stable source_start=11993 target_start=11993 source_visual_offset=11993\n`;

  test("a cut replay whose tail went out before the next frame", () => {
    const trace = resetCut + sent("2", 700000, 29794) + sent("3", 29794, 0) + plan("4");
    expect(owedFrameTails(trace)).toEqual({ resets_cut: 1, frames_while_owed: 0, tail_left: 0 });
  });

  test("a frame planned before the tail's last byte went out", () => {
    const trace = resetCut + sent("2", 700000, 29794) + plan("3") + sent("4", 29794, 0);
    expect(owedFrameTails(trace)).toEqual({ resets_cut: 1, frames_while_owed: 1, tail_left: 0 });
  });

  test("control bytes owed after the tail do not hold the next frame", () => {
    // A progress report written while the tail was owed waits behind it; the
    // tail is out once its own bytes are, though the report is still owed.
    const trace = resetCut + "2 [terminal] progress owed bytes=71\n" + sent("3", 729794, 71) + plan("4") + sent("5", 71, 0);
    expect(owedFrameTails(trace)).toEqual({ resets_cut: 1, frames_while_owed: 0, tail_left: 0 });
  });

  test("a cut frame that is no reset frame owes a tail too, and one fx ended with stays counted", () => {
    const trace = plan("1") + "1 [terminal] frame owed bytes=2688\n" + sent("2", 1000, 1688);
    expect(owedFrameTails(trace)).toEqual({ resets_cut: 0, frames_while_owed: 0, tail_left: 1688 });
    expect(owedFrameTails(trace + "3 [terminal] owed frame bytes dropped bytes=1688 reason=deinit\n").tail_left).toBe(0);
  });
});

describe("the harness checks that every refused whole frame enters recovery and retries", () => {
  const zeroRefusal = (at: string) =>
    `${at} [frame_commit] wire_frame bytes=4078 accepted_bytes=0 applied_scroll_rows=0 cleanup=none err=WouldBlock reset=none\n`;
  const recovering = (at: string) =>
    `${at} [scroll] transcript_transition_commit state=recovering accepted_resize_reflow_rows=0 accepted_semantic_rows=0\n`;
  const stable = (at: string) =>
    `${at} [scroll] transcript_transition_commit state=stable start=1 visual_offset=100 history_visual_offset=100\n`;

  test("a refused whole frame that enters recovering and later commits stable counts as retried", () => {
    const counts = partialFrames(zeroRefusal("1") + recovering("1") + stable("2"));
    expect(counts).toMatchObject({
      would_block: 1,
      owed_frames: 0,
      refused_whole_frames: 1,
      dropped_refused_whole_frames: 0,
      retried_refused_whole_frames: 1,
      recovering_commits: 1,
    });
  });

  test("consecutive refused whole frames that both enter recovering count as retried once stable commits", () => {
    const counts = partialFrames(zeroRefusal("1") + recovering("1") + zeroRefusal("2") + recovering("2") + stable("3"));
    expect(counts).toMatchObject({
      refused_whole_frames: 2,
      dropped_refused_whole_frames: 0,
      retried_refused_whole_frames: 2,
      recovering_commits: 2,
    });
  });

  test("a refused whole frame committed as stable without recovering counts as dropped", () => {
    const counts = partialFrames(zeroRefusal("1") + stable("1") + stable("2"));
    expect(counts).toMatchObject({
      refused_whole_frames: 1,
      dropped_refused_whole_frames: 1,
      retried_refused_whole_frames: 0,
      recovering_commits: 0,
    });
  });

  test("a refused whole frame that stays in recovering without a later stable commit is not retried", () => {
    const counts = partialFrames(zeroRefusal("1") + recovering("1"));
    expect(counts).toMatchObject({
      refused_whole_frames: 1,
      dropped_refused_whole_frames: 0,
      retried_refused_whole_frames: 0,
      recovering_commits: 1,
    });
  });
});

describe.skipIf(!existsSync(FX_BIN))("LiveShown checks the frames that paint, from a replayed tape", () => {
  // A busy terminal resized while a frame's owed tail went out: the rest of
  // that frame lands on the new size, and fx's cursor probe, owed behind it,
  // follows before the resize's replay shows the live view again.
  const SYNC_START = "\x1b[?2026h";
  const SYNC_END = "\x1b[?2026l";
  const CURSOR_PROBE = "\x1b[?2026h\x1b7\x1b[1G\x1b[?6n\x1b[2G\x1b[?6n\x1b8\x1b[?2026l";
  const screen = (rows: string[]) => `${SYNC_START}\x1b[H\x1b[2J${rows.join("\r\n")}${SYNC_END}`;
  const RECOVERY_START = "\x18\x1b]8;;\x1b\\\x1b[0m";
  const PROGRESS_REPORT = "\x1b]9;4;";
  const TAPE_START_MS = 1_000_000;
  function record(kind: number, payload: Buffer, deltaMs = 1): Buffer {
    const head = Buffer.alloc(9);
    head.writeInt32LE(deltaMs, 0);
    head.writeUInt8(kind, 4);
    head.writeUInt32LE(payload.length, 5);
    return Buffer.concat([head, payload]);
  }
  function resizeRecord(): Buffer {
    const resize = Buffer.alloc(4);
    resize.writeUInt16LE(30, 0);
    resize.writeUInt16LE(6, 2);
    return record(3, resize);
  }
  function withTape<T>(records: Buffer[], read: (tape: string, dir: string) => T): T {
    const dir = mkdtempSync(join(tmpdir(), "fx-live-shown-"));
    try {
      const header = Buffer.alloc(5 + 2 + 2 + 8 + 1);
      header.write("FXTP\x01", 0, "latin1");
      header.writeUInt16LE(40, 5);
      header.writeUInt16LE(6, 7);
      header.writeBigInt64LE(BigInt(TAPE_START_MS), 9);
      const tape = join(dir, "t.fxtape");
      writeFileSync(tape, Buffer.concat([header, ...records]));
      return read(tape, dir);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }
  function factsOfRecords(records: Buffer[]) {
    return withTape(records, (tape, dir) => frameFacts(tape, join(dir, "frames")));
  }
  function factsOf(afterTheStraddle: string, straddledEnd = `\r\nold size row${SYNC_END}`) {
    return factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      record(1, Buffer.from(`${SYNC_START}\x1b[H\x1b[2Jold size row`)),
      resizeRecord(),
      record(1, Buffer.from(straddledEnd)),
      record(1, Buffer.from(afterTheStraddle)),
      record(1, Buffer.from(screen(["history", PROMPT_ROW]).replace("\x1b[2J", "\x1b[3J\x1b[2J"))),
    ]);
  }
  // A busy terminal can take the first bytes of a sequence in one write and
  // the rest in the next, so a frame starts and ends in fx's output stream,
  // not in one write.
  const cutAt = (text: string, fromEnd: number) => [text.slice(0, text.length - fromEnd), text.slice(text.length - fromEnd)];

  test("a frame whose end is split across two writes is closed, so a later resize straddles nothing", () => {
    const [head, tail] = cutAt(screen(["history", "no prompt here"]), 3);
    expect(factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      record(1, Buffer.from(head!)),
      record(1, Buffer.from(tail!)),
      resizeRecord(),
      record(1, Buffer.from(screen(["history", "still no prompt after the resize"]))),
    ])).toMatchObject({ hidden: 2, straddled: 0 });
  });

  test("a frame whose start is split across two writes is open, so a resize inside it straddles it", () => {
    const [before, start] = cutAt(`\r\n${SYNC_START}`, 3);
    expect(factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      record(1, Buffer.from(before!)),
      record(1, Buffer.from(`${start}\x1b[H\x1b[2Jold size row`)),
      resizeRecord(),
      record(1, Buffer.from(`\r\nold size row${SYNC_END}`)),
      record(1, Buffer.from(screen(["history", PROMPT_ROW]).replace("\x1b[2J", "\x1b[3J\x1b[2J"))),
    ])).toMatchObject({ shown: true, hidden: 0, straddled: 1 });
  });

  test("a frame whose start is split across a resize straddles it", () => {
    for (const cut of [1, 3, 5, SYNC_START.length - 1]) {
      expect(factsOfRecords([
        record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
        record(1, Buffer.from(SYNC_START.slice(0, cut))),
        resizeRecord(),
        record(1, Buffer.from(`${SYNC_START.slice(cut)}\x1b[H\x1b[2Jold size row${SYNC_END}`)),
        record(1, Buffer.from(screen(["history", PROMPT_ROW]).replace("\x1b[2J", "\x1b[3J\x1b[2J"))),
      ])).toMatchObject({ shown: true, hidden: 0, straddled: 1 });
    }
  });

  test("a frame whose start is split across a resize straddles it, also when its body takes more writes", () => {
    expect(factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      record(1, Buffer.from(SYNC_START.slice(0, 3))),
      resizeRecord(),
      record(1, Buffer.from(`${SYNC_START.slice(3)}\x1b[H\x1b[2Jold size row`)),
      record(1, Buffer.from(`\r\nold size row${SYNC_END}`)),
      record(1, Buffer.from(screen(["history", PROMPT_ROW]).replace("\x1b[2J", "\x1b[3J\x1b[2J"))),
    ])).toMatchObject({ shown: true, hidden: 0, straddled: 1 });
  });

  test("a resize just before a frame's first byte does not straddle it", () => {
    expect(factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      resizeRecord(),
      record(1, Buffer.from(screen(["history", "no prompt here"]))),
    ])).toMatchObject({ shown: true, hidden: 1, straddled: 0 });
  });

  test("a cut frame's cleanup split between its RECOVERY_START and its SYNC_END ends no frame", () => {
    expect(factsOfRecords([
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      record(1, Buffer.from(`${SYNC_START}\x1b[H\x1b[2Jcut frame`)),
      record(1, Buffer.from(RECOVERY_START)),
      record(1, Buffer.from(`${SYNC_END}\x1b[?25h`)),
      record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
    ])).toMatchObject({ shown: true, hidden: 0, straddled: 0 });
  });

  test("a cut frame's cleanup whose RECOVERY_START is split across writes ends no frame", () => {
    for (let cut = 1; cut < RECOVERY_START.length; cut++) {
      const cleanup = `${RECOVERY_START}${SYNC_END}\x1b[?25h`;
      expect(factsOfRecords([
        record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
        record(1, Buffer.from(`${SYNC_START}\x1b[H\x1b[2Jcut frame${cleanup.slice(0, cut)}`)),
        record(1, Buffer.from(cleanup.slice(cut))),
        record(1, Buffer.from(screen(["history", PROMPT_ROW]))),
      ])).toMatchObject({ shown: true, hidden: 0, straddled: 0 });
    }
  });

  test("a progress report split across writes counts once, at the time of the write that finishes it", () => {
    // Writes at 1, 2, 3 and 4 ms after the tape's start: a report finished
    // at 2 ms, one split from 2 to 3 ms, and one whole at 4 ms. The frames
    // and a cut frame's cleanup around them are not reports.
    const report = `${PROGRESS_REPORT}1;50\x1b\\`;
    const records = [
      record(1, Buffer.from(`${SYNC_START}x${report.slice(0, 2)}`)),
      record(1, Buffer.from(`${report.slice(2)}${SYNC_END}y${report.slice(0, 4)}`)),
      record(1, Buffer.from(`${report.slice(4)}${RECOVERY_START}${SYNC_END}`)),
      record(1, Buffer.from(`${SYNC_START}z${report}${SYNC_END}`)),
    ];
    withTape(records, (tape) => {
      expect(progressSent(tape, TAPE_START_MS, TAPE_START_MS + 4)).toBe(3);
      expect(progressSent(tape, TAPE_START_MS + 3, TAPE_START_MS + 4)).toBe(2);
      expect(progressSent(tape, TAPE_START_MS + 4, TAPE_START_MS + 4)).toBe(1);
      expect(progressSent(tape, TAPE_START_MS, TAPE_START_MS + 1)).toBe(0);
    });
  });

  test("random streams, cut into random writes with resizes between them, match a whole-stream reference (20000 cases)", () => {
    let seed = 5374;
    const rand = (n: number) => {
      seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff;
      return (seed >>> 16) % n;
    };
    // How often the cases reach each edge, so a weak generator cannot pass.
    const seen = { straddled: 0, cleanup: 0, resizeInsideMark: 0, resizeAtFrameEnd: 0, recoveryBeforeStart: 0 };
    const marks = { sync_start: SYNC_START, sync_end: SYNC_END, recovery_start: RECOVERY_START, progress: PROGRESS_REPORT } as const;
    const pieces = [SYNC_START, SYNC_END, RECOVERY_START, PROGRESS_REPORT, "\x1b", "[", "?", "2026", "x", "\x18", "]8;;", "\r\n", "\xfc"];
    const rank = { resize: 0, write: 1, mark: 2 } as const;
    for (let c = 0; c < 20000; c++) {
      let stream = "";
      for (let i = rand(14); i > 0; i--) stream += pieces[rand(pieces.length)];
      // Records in order: writes of 0..13 bytes, with a resize before any of
      // them, as fx records them; `owner[i]` is the record of stream byte i.
      const records: { index: number; deltaMs: number; kind: number; payload: Buffer }[] = [];
      const expected: OutputEvent[] = [];
      const owner: number[] = [];
      const resizes: number[] = [];
      for (let at = 0; at < stream.length || rand(3) === 0;) {
        if (rand(4) === 0) {
          records.push({ index: records.length + 1, deltaMs: 1, kind: 3, payload: Buffer.alloc(4) });
          expected.push({ type: "resize", at, record: records.length });
          resizes.push(at);
          if (at >= stream.length) break;
          continue;
        }
        const bytes = stream.slice(at, at + rand(14));
        records.push({ index: records.length + 1, deltaMs: 1, kind: 1, payload: Buffer.from(bytes, "latin1") });
        expected.push({ type: "write", at, end: at + bytes.length, record: records.length });
        for (let i = 0; i < bytes.length; i++) owner.push(records.length);
        at += bytes.length;
        if (at >= stream.length && bytes.length === 0) break;
      }
      for (const [mark, bytes] of Object.entries(marks) as [keyof typeof marks, string][]) {
        for (let i = stream.indexOf(bytes); i !== -1; i = stream.indexOf(bytes, i + bytes.length)) {
          expected.push({ type: "mark", mark, at: i, record: owner[i + bytes.length - 1]! });
        }
      }
      expected.sort((x, y) => x.at - y.at || rank[x.type] - rank[y.type]);
      expect(outputEvents(records)).toEqual(expected);

      // The frames, from the whole stream: each SYNC_END ends the frame that
      // the first SYNC_START after the frame before it opened.
      const frames: { record: number; straddled: boolean; cleanup: boolean }[] = [];
      let from = 0;
      for (let end = stream.indexOf(SYNC_END); end !== -1; end = stream.indexOf(SYNC_END, end + SYNC_END.length)) {
        const body = stream.slice(from, end);
        const start = body.indexOf(SYNC_START);
        const opened = start === -1 ? -1 : from + start;
        const last = end + SYNC_END.length;
        const recovery = stream.indexOf(RECOVERY_START, opened === -1 ? from : opened);
        const frame = {
          record: owner[last - 1]!,
          straddled: opened !== -1 && resizes.some((resize) => opened < resize && resize < last),
          cleanup: recovery !== -1 && recovery < end,
        };
        frames.push(frame);
        if (frame.straddled) seen.straddled++;
        if (frame.cleanup) seen.cleanup++;
        if (opened !== -1 && resizes.some((resize) => resize >= end && resize < last)) seen.resizeAtFrameEnd++;
        const early = stream.indexOf(RECOVERY_START, from);
        if (opened !== -1 && early !== -1 && early < opened) seen.recoveryBeforeStart++;
        from = last;
      }
      for (const event of expected) {
        if (event.type !== "mark") continue;
        const length = marks[event.mark].length;
        if (resizes.some((resize) => event.at < resize && resize < event.at + length)) seen.resizeInsideMark++;
      }
      expect(endedFrames(outputEvents(records))).toEqual(frames);
    }
    for (const count of Object.values(seen)) expect(count).toBeGreaterThan(100);
  });

  test("the cursor probe paints nothing, so it ends no frame", () => {
    expect(factsOf(CURSOR_PROBE)).toMatchObject({ shown: true, hidden: 0, straddled: 1 });
  });

  test("a whole frame in the same write after the straddled frame's end is checked", () => {
    const later = `\r\nold size row${SYNC_END}${screen(["history", "no prompt here"])}`;
    expect(factsOf(CURSOR_PROBE, later)).toMatchObject({ shown: true, hidden: 1, straddled: 1 });
  });

  test("a write that changes one cell ends a frame, which must show the live view", () => {
    expect(factsOf(`${SYNC_START}\x1b[1;1Hx${SYNC_END}`)).toMatchObject({ shown: true, hidden: 1, straddled: 1 });
  });
});

describe.skipIf(!tmuxAvailable())("tui: a resumed history fills scrollback while the live turn stays on screen", () => {
  test("fx --resume with a prompt: the turn shows after every frame, and every row lands once, in order", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 3000, send: "launch" }), 3000);
  }, TIMEOUT * 6);

  test("a prompt typed while the history is written: the turn shows after every frame", async () => {
    expectFacts(await resumeWithLiveTurn({ lines: 3000, send: "typed", sliceBytes: 16 * 1024 }), 3000);
  }, TIMEOUT * 6);

  test("a key typed while the history is owed: the frame that shows it writes no history row, and the fill goes on", async () => {
    // Hold the fill until the composer is visible, then release before typing
    // so `fill_yields_to_input` (not the test hold) keeps the key's frame free
    // of history rows while slices are actively running
    // (`tests/tla/flow_ledger/FlowLedger.tla` KeyBeforeSlices).
    const key = "Q";
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      sliceBytes: 4096,
      holdFill: true,
      typedKey: key,
      duringFill: async (terminal, trace, steps) => {
        await terminal.waitForComposer(TIMEOUT);
        if (historyWritten(trace())) throw new Error("The history was written before the key could land in it.");
        // Release the test hold right before typing so the key interrupts an
        // actively draining fill (`KeyBeforeSlices` / `fill_yields_to_input`).
        steps.releaseFill();
        await terminal.sendLiteral(key);
        await terminal.waitForPane((pane) => composerContains(pane, key), TIMEOUT);
        await terminal.sendKeys("BSpace");
        await terminal.waitForComposer(TIMEOUT);
      },
    });
    expectFacts(result, 3000);
    expect(result.key_frame).toMatchObject({ key_read: true, key_frame_shows_key: true, key_frame_catch_up_rows: 0 });
    expect(result.key_frame!.catch_up_rows_after).toBeGreaterThan(0);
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
    // A small budget keeps the fill going until Esc's "Cancelled" lands, so
    // the rewrite meets rows the fill still owes. With the default budget a
    // fast build wrote every row first and never met them.
    const result = await resumeWithLiveTurn({ lines: 3000, send: "launch", escThenSecond: true, sliceBytes: 4096 });
    expectFacts(result, 3000);
    expect(result.second_rows).toBe(1);
    expect(result.anchor_kept_rewrites).toBeGreaterThan(0);
  }, TIMEOUT * 6);

  test("Esc during the fill at 21 columns: the shorter \"Cancelled\" never leaves a blank row under the footer", async () => {
    // At 100 columns "Cancelling…" and "Cancelled" both take one row, so the
    // case above never meets the row a shorter line frees. At 21 columns
    // "Cancelling…" takes 3 rows and "Cancelled" 2, and with no prompt after
    // it the footer must not stay raised over a blank row until the fill
    // ends.
    const result = await resumeWithLiveTurn({ lines: 3000, send: "launch", prompt: "Read the files.", cols: 21, escOnly: true, sliceBytes: 4096 });
    expectFacts(result, 3000);
    expect(result.anchor_kept_rewrites).toBeGreaterThan(0);
    expect({ blank_bottom: result.frames.blank_bottom, first_blank_bottom: result.frames.first_blank_bottom })
      .toEqual({ blank_bottom: 0, first_blank_bottom: "" });
  }, TIMEOUT * 6);

  /// A stopped non-blocking terminal can refuse a frame mid-write (`owed_frames > 0`,
  /// whose unsent tail drains via POLLOUT) or on an exact PTY-buffer boundary
  /// (`refused_whole_frames > 0` with `accepted_bytes=0`, where fx leaves the frame
  /// uncommitted and redraws it once POLLOUT clears `would_block`,
  /// `src/ui/render_engine/terminal_diff.zig`).
  function expectTerminalRefusalRecovered(partial: ReturnType<typeof partialFrames>) {
    expect(partial.would_block).toBeGreaterThan(0);
    expect(partial.owed_frames + partial.refused_whole_frames).toBeGreaterThan(0);
    expect(partial.dropped_refused_whole_frames).toBe(0);
    expect(partial.retried_refused_whole_frames).toBe(partial.refused_whole_frames);
    if (partial.owed_frames > 0) {
      expect(partial.owed_bytes_sent).toBeGreaterThan(0);
      expect(partial.owed_drained).toBeGreaterThan(0);
    }
  }

  test("a busy terminal stopped at fx's start: the unsent tail of the partial frame is owed, drains in order, and the fill finishes once", async () => {
    // fx's writes do not wait (O_NONBLOCK). Nothing reads the terminal, so a
    // partial frame keeps its exact unsent tail and drains via POLLOUT once
    // the terminal takes bytes again, without re-sending or planning new frames
    // while stopped.
    const result = await resumeWithLiveTurn({ lines: 3000, send: "launch", busyTerminal: true, stopReader: "at_start" });
    expect(result.stop?.owed_at_stop).toBe(true);
    expectTerminalRefusalRecovered(result.partial_frames);
    // While stopped with owed bytes, fx builds no new frame and takes no empty write.
    expect(result.stop!.frames_while_stopped).toBe(0);
    expect(result.stop!.frames_taking_nothing).toBe(0);
    expect(result.stop!.cpu_seconds).toBeLessThan(1);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test("a busy terminal stopped while the turn runs: the turn's rows coalesce into the next frame after the owed tail drains", async () => {
    // The turn's tool rows and the first lines of its reply arrive while the
    // terminal is stopped and a frame tail is owed; once the owed tail drains,
    // the next frame paints them cleanly on top of the post-tail shadow.
    // The stop must come while the history is still being written, or no
    // write is refused: in 16 KiB slices, 6,000 lines were written whole
    // before the turn started on the macOS arm64 PGSO build. 4 KiB slices make
    // the fill four times longer, so it outlasts the turn's start.
    const result = await resumeWithLiveTurn({
      lines: 6000,
      send: "launch",
      busyTerminal: true,
      sliceBytes: 4 * 1024,
      stopReader: "after_turn_starts",
      toolWhileStopped: true,
      textWhileStopped: "reply line one\nreply line two\nreply line three\n",
    });
    expect(result.stop?.owed_at_stop).toBe(true);
    expectTerminalRefusalRecovered(result.partial_frames);
    expect(result.stop!.frames_while_stopped).toBe(0);
    expect(result.stop!.frames_taking_nothing).toBe(0);
    expect(result.stop!.cpu_seconds).toBeLessThan(1);
    expect(result.scrollback).toEqual({ history_rows: 6000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.scrollback_text).toContain("reply line one");
    expect(result.scrollback_text).toContain("reply line two");
    expect(result.scrollback_text).toContain("reply line three");
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 8);

  for (const replyRows of [1500, 4000]) {
    test(`a busy terminal stopped while a reply of ${replyRows} rows streams: the owed tail drains in order, and every reply row lands once`, async () => {
      const result = await resumeWithLiveTurn({
        lines: 20,
        send: "launch",
        busyTerminal: true,
        stopReader: "after_turn_starts",
        replyWhileStopped: replyRows,
      });
      expectTerminalRefusalRecovered(result.partial_frames);
      expect(result.stop!.frames_while_stopped).toBe(0);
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
  // reply ends before the run waits for them. Because partial writes keep the
  // exact unsent byte tail, every character and row reaches tmux's grid whole
  // without splitting UTF-8 or escape sequences. A reply in Japanese needs a
  // prompt in Japanese, or fx's response-language check drops it and asks again.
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
      expectTerminalRefusalRecovered(result.partial_frames);
      expect(result.stop!.frames_taking_nothing).toBe(0);
      expect(result.language_retries).toBe(0);
      expect(result.reply).toEqual({ history_rows: 600, repeats: 0, out_of_order: 0, first_missing: [] });
      expect(result.reply_damaged).toEqual({ damaged: 0, first_damaged: [] });
      expect(result.prompt_rows).toBe(1);
    }, TIMEOUT * 6);
  }

  test("a screen cleared outside fx after owed bytes drain: the next key's cursor check sees the clear", async () => {
    // While owed bytes wait to drain, fx starts no cursor check and ignores
    // any answer to one started earlier, since the cursor is not where the
    // committed footer says yet. Once the owed bytes drain, checks count again.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "at_start",
      clearAfterRecovery: true,
    });
    expect(result.native_clear?.owed_before_clear).toBeGreaterThan(0);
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
    // The stop needs a write the terminal refuses. Since a cut frame's tail is
    // owed instead of repainted, the turn's small frames alone may not
    // fill the stopped terminal within the wait (the Linux arm64 PGSO build did
    // not), so a reply streams right after the stop and its rows make the
    // refusal certain. The reply stays open, so the turn keeps reporting.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "after_turn_starts",
      replyWhileStopped: 1500,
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

  test("a busy terminal stopped while fx resizes: the owed tail drains, the resize redraw finishes cleanly, and every row lands once", async () => {
    // A resize arrives while the terminal is stopped and a frame tail is owed.
    // fx drains the old tail first, then plans and drains the resize reset
    // frame in order instead of failing with TerminalRedrawCut.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      stopReader: "at_start",
      resizeWhileStopped: { cols: 90, rows: 36 },
    });
    expect(result.reset_frames.planned).toBeGreaterThan(0);
    expect(result.reset_frames.committed).toBe(true);
    expectTerminalRefusalRecovered(result.partial_frames);
    expect(result.stop!.frames_while_stopped).toBe(0);
    expect(result.stop!.frames_taking_nothing).toBe(0);
    expect(result.stop!.cpu_seconds).toBeLessThan(1);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test("a theme change on a busy terminal: the theme redraw drains in order and finishes cleanly", async () => {
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      // fx reads the terminal's theme reports once its composer shows.
      duringFill: async (terminal, _trace, steps) => {
        await terminal.waitForComposer(TIMEOUT);
        steps.switchTheme();
      },
    });
    expect(result.reset_frames.planned).toBeGreaterThan(0);
    expect(result.reset_frames.committed).toBe(true);
    expectTerminalRefusalRecovered(result.partial_frames);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test.skipIf(!Bun.which("python3"))("a terminal that reads nothing while a resize redraw goes out: fx keeps running on little CPU, plans no frame, and the redraw lands whole once it reads again", async () => {
    // A terminal on a slow link stops reading fx's output while keys still
    // reach fx. The resize's redraw is cut, fx owes its tail, plans no frame
    // on top of it (`tests/tla/flow_ledger/FlowLedger.tla` OneFrameOwed), and
    // sends it once the terminal reads again (RedrawDrain). Two progress
    // reports of the running turn, 5 s apart, mark the time it reads nothing.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      heldRedraw: { progressReports: 2 },
    });
    expect(result.held_redraw!.resets_cut).toBeGreaterThan(0);
    expect(result.held_redraw!.frames_while_owed).toBe(0);
    expect(result.held_redraw!.progress_reports).toBeGreaterThanOrEqual(2);
    expect(result.held_redraw!.cpu_seconds).toBeLessThan(result.held_redraw!.held_seconds * 0.05);
    expect(result.owed_tails).toMatchObject({ frames_while_owed: 0, tail_left: 0 });
    expect(result.reset_frames.committed).toBe(true);
    expect(result.scrollback).toEqual({ history_rows: 3000, repeats: 0, out_of_order: 0, first_missing: [] });
    expect(result.prompt_rows).toBe(1);
    expect(result.key_shown).toBe(true);
  }, TIMEOUT * 6);

  test.skipIf(!Bun.which("python3"))("Ctrl+C while a terminal that reads nothing is owed a resize redraw: fx reads both presses and ends at once, cleanly", async () => {
    // The terminal never reads again. fx still reads keys, so the person's
    // Ctrl+C pair ends it, without waiting for the redraw it owes: on macOS,
    // whose pty queues that output, restoring the terminal's mode must not
    // wait for it to drain.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      heldRedraw: { quit: true },
    });
    expect(result.quit).toMatchObject({ ended: true, owed_at_quit: true, status: 0, stderr: "", frames_while_owed: 0 });
    expect(result.quit!.seconds_to_end).toBeLessThan(2);
  }, TIMEOUT * 4);

  test.skipIf(!Bun.which("python3"))("Ctrl+Z while a terminal that reads nothing is owed a redraw: fx stops at once and redraws after it continues", async () => {
    // fx runs under job control, as under a login shell, and the terminal
    // never reads before fx stops. Ctrl+Z still stops it at once: on macOS,
    // whose pty queues that output, restoring the terminal's mode must not
    // wait for it to drain.
    const result = await resumeWithLiveTurn({
      lines: 3000,
      send: "launch",
      busyTerminal: true,
      heldRedraw: { suspend: true },
    });
    expect(result.suspend).toMatchObject({ owed_at_suspend: true, resumed_before_continue: false, ended: true, status: 0, stderr: "" });
    expect(result.suspend!.seconds_to_stop).toBeLessThan(2);
  }, TIMEOUT * 4);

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

  test("a resize while FX_TEST_HISTORY_FILL_RELEASE is active keeps history held until release, then writes every row once", async () => {
    let traceAtHold = "";
    let rowsWhileHeld = -1;
    let traceAfterFill = "";
    // 1000 long lines wrap to ~7400 rows at 60 columns, fitting inside tmux's
    // 10000-row history-limit allocated for the initial 100-column pane.
    const result = await resumeWithLiveTurn({
      lines: 1000,
      send: "launch",
      holdFill: true,
      duringFill: async (terminal, trace, steps) => {
        await terminal.waitForComposer(TIMEOUT);
        if (historyWritten(trace())) throw new Error("History was written before resize while held.");
        await terminal.resizeWindow(100, 30);
        await terminal.waitForComposer(TIMEOUT);
        await terminal.resizeWindow(60, 20);
        await terminal.waitForComposer(TIMEOUT);
        // Paint and observe a key at the resized geometry so any post-resize
        // frame has committed before checking that history stayed held.
        await terminal.sendLiteral("R");
        await terminal.waitForPane((pane) => composerContains(pane, "R"), TIMEOUT);
        await terminal.sendKeys("BSpace");
        await terminal.waitForComposer(TIMEOUT);
        traceAtHold = trace();
        rowsWhileHeld = scrollbackFacts(await terminal.captureFullScrollback(), 1000).history_rows;
        if (historyWritten(traceAtHold)) throw new Error("History drained on resize while FX_TEST_HISTORY_FILL_RELEASE was held.");
        steps.releaseFill();
      },
      afterFill: async (_terminal) => {
        traceAfterFill = "settled";
      },
    });
    expect(traceAtHold).toContain("transcript_history_fill_hold state=held reason=test_history_fill_held");
    expect(rowsWhileHeld).toBeLessThan(100);
    expect(traceAfterFill).toBe("settled");
    expect(result.scrollback).toEqual({ history_rows: 1000, repeats: 0, out_of_order: 0, first_missing: [] });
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
