// Reads the JSONL traces that `/trace` writes: one JSON object per line, the
// first a `fx_trace` header and the last an `end` record. The schema is
// documented in src/core/app/trace_report.zig.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

export type TraceRecord = { type: string; [field: string]: unknown };

export function isTraceReportName(name: string): boolean {
  return name.startsWith("fx-trace-") && name.endsWith(".jsonl");
}

/** The trace files in `dir`, by name; the name starts with the UTC time. */
export function traceReportNames(dir: string): string[] {
  return readdirSync(dir).filter(isTraceReportName).sort();
}

/** The trace file in `dir` that was written last. */
export function latestTraceReportPath(dir: string): string {
  const newest = traceReportNames(dir)
    .map((name) => ({ path: join(dir, name), mtimeMs: statSync(join(dir, name)).mtimeMs }))
    .sort((a, b) => b.mtimeMs - a.mtimeMs)[0];
  if (!newest) throw new Error(`no fx-trace-*.jsonl file in ${dir}`);
  return newest.path;
}

export class TraceReport {
  constructor(
    readonly path: string,
    readonly text: string,
    readonly records: TraceRecord[],
  ) {}

  /** Every record of one type, in file order. */
  all(type: string): TraceRecord[] {
    return this.records.filter((record) => record.type === type);
  }

  /** The one record of a type; fails when there is none or more than one. */
  one(type: string): TraceRecord {
    const found = this.all(type);
    if (found.length !== 1) throw new Error(`${this.path}: expected one ${type} record, found ${found.length}`);
    return found[0]!;
  }

  /** The problem records of one kind. */
  problems(kind: string): TraceRecord[] {
    return this.all("problem").filter((record) => record.kind === kind);
  }
}

/**
 * Parses a whole trace. Returns null while the file is still being written,
 * that is, until its last line is the `end` record. Throws when a line is not
 * a JSON object with a string `type`, or the header or end record is wrong.
 */
export function parseTraceReport(path: string, text: string): TraceReport | null {
  if (!text.endsWith("\n")) return null;
  const lines = text.slice(0, -1).split("\n");
  const records = lines.map((line, index) => {
    const value: unknown = JSON.parse(line);
    if (typeof value !== "object" || value === null || Array.isArray(value)) {
      throw new Error(`${path}:${index + 1}: not a JSON object`);
    }
    const record = value as TraceRecord;
    if (typeof record.type !== "string") throw new Error(`${path}:${index + 1}: no string type`);
    if (Object.keys(record)[0] !== "type") throw new Error(`${path}:${index + 1}: type is not the first key`);
    return record;
  });
  const last = records[records.length - 1];
  if (last?.type !== "end") return null;
  if (records[0]?.type !== "fx_trace" || records[0].format_version !== 1) {
    throw new Error(`${path}: the first record is not an fx_trace header with format_version 1`);
  }
  if (last.records !== records.length - 1) {
    throw new Error(`${path}: the end record counts ${String(last.records)} records, the file has ${records.length - 1}`);
  }
  return new TraceReport(path, text, records);
}

/** Reads a finished trace; fails when it is cut off or malformed. */
export function readTraceReport(path: string): TraceReport {
  const report = parseTraceReport(path, readFileSync(path, "utf8"));
  if (!report) throw new Error(`${path}: the trace has no end record`);
  return report;
}

/** Waits for a finished trace in `dir` whose name is not in `before`. */
export async function waitForNewTraceReport(
  dir: string,
  before: Set<string> = new Set(),
  timeoutMs = 15_000,
): Promise<TraceReport> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const fresh = traceReportNames(dir).filter((name) => !before.has(name));
    const name = fresh[fresh.length - 1];
    if (name) {
      const path = join(dir, name);
      const report = parseTraceReport(path, readFileSync(path, "utf8"));
      if (report) return report;
    }
    await new Promise((resolve) => setTimeout(resolve, 100));
  }
  throw new Error(`no finished fx-trace-*.jsonl file appeared in ${dir}`);
}

/** What `runTrace` needs of a terminal session (`TmuxSession`): a way to type, and a wait on the whole scrollback. */
export type TraceSession = {
  sendText(text: string): Promise<unknown>;
  waitForStableScrollback(predicate: (scrollback: string) => boolean, timeoutMs?: number): Promise<string>;
};

/**
 * The notes that end a `/trace` job, with the spaces left out, so a note that wraps still counts
 * (`src/core/app/app_commands.zig` collectTraceFacts). "Clipboard copy failed. Trace saved. Review" holds "Trace
 * saved. Review". fx shows them in the status line, one at a time, and each goes after a few seconds
 * (`src/core/output/status_note.zig`). The transcript line that names a saved trace's path, "Trace saved at <path>.",
 * stays, and is not one of them.
 */
const TRACE_END_NOTICES = ["Tracecopiedtoclipboard.", "Tracesaved.Review", "Couldnotcreatetrace:", "Couldnotcreatetrace(", "Failedtobuildtrace."];

/** How long a note that ends a `/trace` can show, with a margin: a failure shows longest (`status_note.error_show_ms`). */
const TRACE_END_NOTE_GONE_MS = 12_000;

/** How many `/trace` end notes `scrollback` shows. */
export function traceEndNoticeCount(scrollback: string): number {
  const text = scrollback.replace(/\s+/g, "");
  return TRACE_END_NOTICES.reduce((count, notice) => count + text.split(notice).length - 1, 0);
}

/**
 * The part of a screen where fx shows its status line's notes: the lines under the composer, the last line that
 * starts with `┃` (`src/ui/footer/`). The transcript above it can hold any text, such as an answer that quotes a
 * note, so only this part says how a `/trace` job ended. A screen with no composer line, such as a test's fake
 * scrollback, is all status.
 */
export function statusArea(scrollback: string): string {
  const lines = scrollback.split("\n");
  for (let index = lines.length - 1; index >= 0; index -= 1) {
    if (lines[index]!.startsWith("┃")) return lines.slice(index + 1).join("\n");
  }
  return scrollback;
}

/** Whether `scrollback` holds the transcript line that names the trace at `path`, wrapped or not. */
function namesTrace(scrollback: string, path: string): boolean {
  return scrollback.replace(/\s+/g, "").includes(`Tracesavedat${path.replace(/\s+/g, "")}.`);
}

/**
 * Waits until no earlier `/trace` end note shows in the status line, sends `/trace`, runs `onSent`, such as a wait
 * for its file, then waits until that `/trace` is done: its end note shows in the status line, or, for the trace
 * file `onSent` returns, the transcript names that file.
 *
 * A `/trace` is done when its note shows, not when its file appears: the job names the file, then copies it to
 * the clipboard (osascript on macOS), and fx refuses another `/trace` until the tick has shown the job's note
 * ("/trace is still running. Wait for it to finish."). The same tick writes the transcript line that names a saved
 * file (`src/core/app/app_commands.zig` collectTraceFacts). Notes are read only in the status line
 * (`statusArea`), so an answer that quotes one never holds the helper back.
 */
async function sendTraceAndWaitForNotice(
  session: TraceSession,
  timeoutMs: number,
  onSent?: () => Promise<string | undefined>,
): Promise<void> {
  await session.waitForStableScrollback((scrollback) => traceEndNoticeCount(statusArea(scrollback)) === 0, TRACE_END_NOTE_GONE_MS);
  await session.sendText("/trace");
  const path = onSent ? await onSent() : undefined;
  await session.waitForStableScrollback(
    (scrollback) => traceEndNoticeCount(statusArea(scrollback)) > 0 || (path !== undefined && namesTrace(scrollback, path)),
    timeoutMs,
  );
}

/**
 * Runs `/trace` in `session` and returns the finished trace it wrote in `dir`, once the `/trace` is done: its file
 * is whole and its notice shows (`sendTraceAndWaitForNotice`). Use it for every `/trace` a test sends in a session
 * that may send another.
 */
export async function runTrace(session: TraceSession, dir: string, timeoutMs = 15_000): Promise<TraceReport> {
  const before = new Set(traceReportNames(dir));
  let report: TraceReport | undefined;
  await sendTraceAndWaitForNotice(session, timeoutMs, async () => {
    report = await waitForNewTraceReport(dir, before, timeoutMs);
    return report.path;
  });
  return report!;
}

/** Runs a `/trace` that writes no trace, such as one whose temp folder is missing, until its notice shows. */
export async function runFailingTrace(session: TraceSession, timeoutMs = 15_000): Promise<void> {
  await sendTraceAndWaitForNotice(session, timeoutMs);
}
