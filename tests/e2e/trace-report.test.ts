// Tests for the `/trace` helpers in `trace-report.ts`: `traceEndNoticeCount`, `statusArea`, `runTrace`, and
// `runFailingTrace`. A fake session stands in for tmux and fx, so each case runs in milliseconds. The test itself
// shows each notice at the moment it chooses, so a helper that returns too early is seen before the notice it should
// wait for.
import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runFailingTrace, runTrace, statusArea, type TraceSession, traceEndNoticeCount } from "./trace-report";

// What `src/core/app/app_commands.zig` shows in the status line when a `/trace` job ends, one shape for each way it
// ends. The note goes after a few seconds (`src/core/output/status_note.zig`).
const REDACT = "Review and redact it before sharing.";
const COPIED = `Trace copied to clipboard. ${REDACT}`;
const COPY_FAILED = (_path: string) => `Clipboard copy failed. Trace saved. ${REDACT}`;
const SAVED = (_path: string) => `Trace saved. ${REDACT}`;
// The transcript line that names a saved trace's path. It stays, and ends no job.
const PATH_LINE = (path: string) => `Trace saved at ${path}.`;
const UNAVAILABLE = "Could not create trace: the temp folder does not exist.";
const UNAVAILABLE_OTHER = "Could not create trace (error: InputOutput).";
// The transcript line that names the folder and the fix of a trace that could not be written. It stays, and ends
// no job.
const FAILURE_LINE = "Could not create trace in /tmp/missing: the folder does not exist. Set TMPDIR to a folder that you can write to, then run /trace again.";
const BUILD_FAILED = "Failed to build trace.";
// fx's answer to a `/trace` sent while another runs. It ends no job.
const STILL_RUNNING = "/trace is still running. Wait for it to finish.";

// A notice as a narrow pane shows it: the words wrap, and each line after the first starts with spaces
// (`src/ui/render_engine/transcript_blocks.zig`).
function wrapped(notice: string, width = 16): string {
  const lines: string[] = [];
  let line = "";
  for (const word of notice.split(" ")) {
    if (line && line.length + 1 + word.length > width) {
      lines.push(line);
      line = word;
    } else {
      line = line ? `${line} ${word}` : word;
    }
  }
  lines.push(line);
  return lines.map((text, index) => (index === 0 ? `• ${text}` : `  ${text}`)).join("\n");
}

// How many reads in a row must show the same scrollback, for which the predicate holds, before the fake's wait
// returns. The fake counts reads where `TmuxSession.waitForStableScrollback` measures time, so no case depends
// on a clock.
const STABLE_READS = 3;
// Reads the wait makes, once the helper waits for the notice, before a case shows it. A helper that took a
// notice it should not has returned by then: its wait is stable after STABLE_READS reads.
const READS_BEFORE_NOTICE = 20;

/** A `TraceSession` whose scrollback the test writes. Its wait follows `TmuxSession.waitForStableScrollback`. */
class FakeTraceSession implements TraceSession {
  readonly sent: string[] = [];
  reads = 0;
  private readWaiters: Array<{ reads: number; done: () => void }> = [];

  constructor(
    public scrollback = "",
    private readonly onSend: (text: string) => void = () => {},
  ) {}

  async sendText(text: string): Promise<void> {
    this.sent.push(text);
    this.onSend(text);
  }

  async captureFullScrollback(): Promise<string> {
    this.reads += 1;
    for (const waiter of this.readWaiters.filter((entry) => this.reads >= entry.reads)) waiter.done();
    this.readWaiters = this.readWaiters.filter((entry) => this.reads < entry.reads);
    return this.scrollback;
  }

  /** Resolves once the scrollback was read `count` more times. */
  readsMore(count: number): Promise<void> {
    return new Promise((done) => this.readWaiters.push({ reads: this.reads + count, done }));
  }

  show(line: string): void {
    this.scrollback += `\n${line}`;
  }

  /** Takes `line` away, as a status note goes when its time is up. */
  hide(line: string): void {
    this.scrollback = this.scrollback.replace(`\n${line}`, "");
  }

  async waitForStableScrollback(predicate: (scrollback: string) => boolean, timeoutMs = 15_000): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableReads = 0;
    let previous = "";
    while (Date.now() < deadline) {
      const scrollback = await this.captureFullScrollback();
      if (predicate(scrollback)) {
        stableReads = scrollback === previous ? stableReads + 1 : 1;
        previous = scrollback;
        if (stableReads >= STABLE_READS) return scrollback;
      } else {
        previous = "";
        stableReads = 0;
      }
      // Lets the case and the helper's other waits run between reads.
      await new Promise((resume) => setImmediate(resume));
    }
    throw new Error(`Timed out waiting for stable scrollback.\nLast scrollback:\n${this.scrollback}`);
  }
}

/** Whether `helper` is still waiting once the session was read `reads` more times. */
async function stillWaitingAfter(session: FakeTraceSession, helper: Promise<unknown>, reads: number): Promise<boolean> {
  let returned = false;
  const watched = helper.then(
    () => (returned = true),
    () => (returned = true),
  );
  await Promise.race([watched, session.readsMore(reads)]);
  return !returned;
}

const folders: string[] = [];

afterEach(() => {
  for (const folder of folders.splice(0)) rmSync(folder, { recursive: true, force: true });
});

function traceFolder(): string {
  const folder = mkdtempSync(join(tmpdir(), "fx-trace-helpers-"));
  folders.push(folder);
  return folder;
}

/** Writes a whole trace file, its `fx_trace` header and its `end` record, and returns its path. */
function writeTrace(dir: string, name: string): string {
  const path = join(dir, name);
  writeFileSync(path, `${JSON.stringify({ type: "fx_trace", format_version: 1 })}\n${JSON.stringify({ type: "end", records: 1 })}\n`);
  return path;
}

describe("traceEndNoticeCount", () => {
  const shapes: Array<[string, string]> = [
    ["copied", COPIED],
    ["copy failed", COPY_FAILED("/tmp/fx-trace-a.jsonl")],
    ["saved", SAVED("/tmp/fx-trace-a.jsonl")],
    ["unavailable", UNAVAILABLE],
    ["unavailable for another error", UNAVAILABLE_OTHER],
    ["build failed", BUILD_FAILED],
  ];

  for (const [name, notice] of shapes) {
    test(`counts the ${name} notice once`, () => {
      expect(traceEndNoticeCount(`> /trace\n${notice}\n`)).toBe(1);
    });

    test(`counts the ${name} notice once when it wraps in a narrow pane`, () => {
      const scrollback = `> /trace\n${wrapped(notice, 8)}\n`;
      expect(scrollback.split("\n").length).toBeGreaterThan(3);
      expect(traceEndNoticeCount(scrollback)).toBe(1);
    });
  }

  test("counts every ended job in a scrollback, and nothing in an empty one", () => {
    expect(traceEndNoticeCount("")).toBe(0);
    expect(traceEndNoticeCount(shapes.map(([, notice]) => notice).join("\n"))).toBe(shapes.length);
    expect(traceEndNoticeCount(shapes.map(([, notice]) => wrapped(notice, 8)).join("\n"))).toBe(shapes.length);
  });

  test("does not count the transcript line that names a saved trace's path", () => {
    expect(traceEndNoticeCount(PATH_LINE("/tmp/fx-trace-a.jsonl"))).toBe(0);
    expect(traceEndNoticeCount(wrapped(PATH_LINE("/tmp/fx-trace-a.jsonl"), 8))).toBe(0);
  });

  test("does not count the transcript line that names the folder of a trace it could not write", () => {
    expect(traceEndNoticeCount(FAILURE_LINE)).toBe(0);
    expect(traceEndNoticeCount(wrapped(FAILURE_LINE, 8))).toBe(0);
  });

  test("does not count the notice that a /trace is still running", () => {
    expect(traceEndNoticeCount(STILL_RUNNING)).toBe(0);
    expect(traceEndNoticeCount(wrapped(STILL_RUNNING, 8))).toBe(0);
    expect(traceEndNoticeCount(`${SAVED("/tmp/fx-trace-a.jsonl")}\n${STILL_RUNNING}`)).toBe(1);
  });
});

describe("runTrace", () => {
  test("with an earlier note showing, sends only once it goes, and returns only after the new note that follows the file", async () => {
    const dir = traceFolder();
    const earlier = writeTrace(dir, "fx-trace-2026-01-01-000000-aaaaaaaaaaaa.jsonl");
    let written = "";
    const session = new FakeTraceSession(`> /trace\n${SAVED(earlier)}`, (text) => {
      if (text === "/trace") written = writeTrace(dir, "fx-trace-2026-01-01-000001-bbbbbbbbbbbb.jsonl");
    });

    const run = runTrace(session, dir, 5_000);
    // The earlier note still shows, so the helper has not sent yet: a new note would take its place unseen.
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    expect(session.sent).toEqual([]);

    session.hide(SAVED(earlier));
    // The file is whole and the wait for the note has begun.
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    expect(written).not.toBe("");

    // The job's clipboard copy ends after it wrote the file, in a narrow pane.
    session.show(wrapped(COPY_FAILED(written), 8));
    const report = await run;
    expect(report.path).toBe(written);
    expect(session.sent).toEqual(["/trace"]);
    expect(traceEndNoticeCount(session.scrollback)).toBe(1);
  });
});

// A screen as fx draws it: the transcript, the composer line, and under it the status line, which holds the notes.
function screen(transcript: string[], status = ""): string {
  return [...transcript, "", "┃", "", `full access · gpt-5   ${status}`].join("\n");
}

describe("statusArea", () => {
  test("is the whole screen when no line starts with the composer rail", () => {
    expect(statusArea("")).toBe("");
    expect(statusArea(`> /trace\n${UNAVAILABLE}`)).toBe(`> /trace\n${UNAVAILABLE}`);
    expect(statusArea(`  An answer that draws ┃ inside its text\n${UNAVAILABLE}`)).toBe(
      `  An answer that draws ┃ inside its text\n${UNAVAILABLE}`,
    );
  });

  test("is empty when the composer line is the last line", () => {
    expect(statusArea(`${UNAVAILABLE}\n┃ a draft`)).toBe("");
  });

  test("starts under the last composer line, past earlier prompt cards and every row of a long or scrolled draft", () => {
    const status = `full access · gpt-5   ${BUILD_FAILED}`;
    const lines = ["┃ say it", "", `  ${UNAVAILABLE}`, "", "┃↑ the draft's first row", "┃ its second row", "┃ its last row", "", status];
    expect(statusArea(lines.join("\n"))).toBe(`\n${status}`);
  });

  test("keeps a status line that holds the rail after its start", () => {
    const status = `full access · gpt-5   a note with ┃ in it`;
    expect(statusArea(`┃ a draft\n\n${status}`)).toBe(`\n${status}`);
  });
});

describe("an answer that quotes a /trace note", () => {
  const answer = "  The tool said: Could not create trace: the temp folder does not exist. Trace saved. Review and redact it before sharing.";

  test("does not hold runTrace back, which returns on the wrapped line that names the new trace, not an earlier one", async () => {
    const dir = join(traceFolder(), "trace dir with spaces");
    mkdirSync(dir);
    const earlier = writeTrace(dir, "fx-trace-2026-01-01-000001-bbbbbbbbbbbb.jsonl");
    // A narrow pane wraps the transcript lines and clips the status note, which then ends no job.
    const clipped = "Trace saved. Revie…";
    const transcript = ["┃ say it", "", answer, "", wrapped(PATH_LINE(earlier), 24)];
    let written = "";
    const session = new FakeTraceSession(screen(transcript), (text) => {
      if (text !== "/trace") return;
      written = writeTrace(dir, "fx-trace-2026-01-01-000002-cccccccccccc.jsonl");
      session.scrollback = screen(transcript, clipped);
    });

    const run = runTrace(session, dir, 5_000);
    // It sent at once, the new file is whole, and neither the clipped note nor the earlier trace's line ends the wait.
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    expect(session.sent).toEqual(["/trace"]);
    expect(written).not.toBe("");
    expect(traceEndNoticeCount(statusArea(session.scrollback))).toBe(0);

    const pathLine = wrapped(PATH_LINE(written), 24);
    expect(pathLine.split("\n").length).toBeGreaterThan(2);
    session.scrollback = screen([...transcript, "", pathLine], clipped);
    const report = await run;
    expect(report.path).toBe(written);
  });

  test("does not hold runFailingTrace back, which returns on the note in the status line", async () => {
    const session = new FakeTraceSession(screen(["┃ say it", "", answer]));
    const run = runFailingTrace(session, 5_000);
    // It sent at once, and waits for this /trace's own note.
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    expect(session.sent).toEqual(["/trace"]);
    session.scrollback = screen(["┃ say it", "", answer], UNAVAILABLE);
    await run;
  });
});

describe("runFailingTrace", () => {
  test("does not take the note that a /trace is still running, and returns on Failed to build trace.", async () => {
    const session = new FakeTraceSession(`> /trace\n${SAVED("/tmp/fx-trace-a.jsonl")}`);

    const run = runFailingTrace(session, 5_000);
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    expect(session.sent).toEqual([]);
    session.hide(SAVED("/tmp/fx-trace-a.jsonl"));
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    session.show(STILL_RUNNING);
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);

    session.show(BUILD_FAILED);
    await run;
    expect(session.sent).toEqual(["/trace"]);
  });

  test("returns on a wrapped Could not create trace: note", async () => {
    const session = new FakeTraceSession("");
    const run = runFailingTrace(session, 5_000);
    expect(await stillWaitingAfter(session, run, READS_BEFORE_NOTICE)).toBe(true);
    session.show(wrapped(UNAVAILABLE, 8));
    await run;
  });
});
