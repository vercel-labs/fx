// Pins of the main agent's card rows and progress texts with their bytes, as
// fx's terminal draws them. fx writes each one to the file FX_TEST_TUI_ROWS
// names (`testRow` in src/core/app/tui_messages.zig), and a test compares a
// run's rows with its golden file in fixtures/tool-rows/, so a change to where
// a card's row comes from keeps the row's bytes, styles included.
// UPDATE_TOOL_ROWS=1 writes the goldens.
//
// What changes from run to run is taken out: the test's folders, clock
// times, durations, and where a call's number starts. Each call's texts keep
// their order, each text once, and calls are keyed by their id, since calls
// that run side by side end in any order and a running card can repeat the
// same progress text.
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { expect } from "bun:test";

const UPDATE = process.env.UPDATE_TOOL_ROWS === "1";
const GOLDEN_DIR = join(import.meta.dir, "fixtures", "tool-rows");

/** The rows files of one test's fx sessions, in the order the sessions started, and its folders. */
export class ToolRows {
  readonly files: string[] = [];
  readonly folders: string[] = [];

  /** A fresh rows file for one more fx session under `folder`, for its FX_TEST_TUI_ROWS. */
  file(folder: string): string {
    if (!this.folders.includes(folder)) this.folders.push(folder);
    const path = join(folder, `fx-rows-${this.files.length + 1}.jsonl`);
    this.files.push(path);
    return path;
  }

  /** Compares the sessions' rows with the golden file `<group>/<name>.json`. */
  expectGolden(group: string, name: string) {
    const rows = relativeCallIds(this.files.map((path) => sessionRows(path, this.folders)));
    const path = join(GOLDEN_DIR, group, `${slug(name)}.json`);
    const text = `${JSON.stringify(rows, null, 2)}\n`;
    if (UPDATE) {
      mkdirSync(join(GOLDEN_DIR, group), { recursive: true });
      writeFileSync(path, text);
      return;
    }
    expect(existsSync(path)).toBe(true);
    expect(text).toBe(readFileSync(path, "utf8"));
  }
}

type Row = { call: string; progress?: string; end?: string; row?: string };

/** One session's texts, by call, each in the order it first showed. */
function sessionRows(path: string, folders: string[]): Record<string, string[]> {
  const byCall: Record<string, string[]> = {};
  if (!existsSync(path)) return byCall;
  for (const line of readFileSync(path, "utf8").split("\n")) {
    if (!line.trim()) continue;
    const row = JSON.parse(line) as Row & { source?: string };
    // Where a card event came from is for tests/e2e/tui-card-source.test.ts.
    if (row.source !== undefined) continue;
    const text = row.end === undefined ? `progress ${row.progress ?? ""}` : `end ${row.end} ${row.row ?? ""}`;
    const texts = (byCall[row.call] ??= []);
    const normalized = normalize(text, folders);
    if (!texts.includes(normalized)) texts.push(normalized);
  }
  return Object.fromEntries(Object.keys(byCall).sort().map((call) => [call, byCall[call]!]));
}

/**
 * The sessions' rows with each call id that ends in a number counted from the smallest one with
 * the same start in the test, as `story_call_+0`: the story fixtures number calls across a file,
 * so a test run alone gets other numbers than the same test in its file.
 */
function relativeCallIds(sessions: Record<string, string[]>[]): Record<string, string[]>[] {
  const smallest = new Map<string, number>();
  for (const session of sessions) {
    for (const call of Object.keys(session)) {
      const match = /^(.*?)(\d+)$/.exec(call);
      if (!match) continue;
      const number = Number(match[2]);
      smallest.set(match[1]!, Math.min(smallest.get(match[1]!) ?? number, number));
    }
  }
  return sessions.map((session) => {
    const renamed = Object.entries(session).map(([call, texts]) => {
      const match = /^(.*?)(\d+)$/.exec(call);
      return [match ? `${match[1]}+${Number(match[2]) - smallest.get(match[1]!)!}` : call, texts] as const;
    });
    return Object.fromEntries(renamed.sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0)));
  });
}

function normalize(text: string, folders: string[]): string {
  let out = text;
  for (const folder of folders) {
    for (const form of new Set([folder, realpathOr(folder)])) out = out.replaceAll(form, "<root>");
  }
  return out
    .replace(/\b\d{2}:\d{2}:\d{2}\b/g, "HH:MM:SS")
    .replace(/\b(?:\d+h)?(?:\d+m)?\d+(?:\.\d+)?(?:ms|s)\b/g, "Ns");
}

function realpathOr(path: string): string {
  try {
    return realpathSync(path);
  } catch {
    return path;
  }
}

function slug(name: string): string {
  return name.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-|-$/g, "").slice(0, 120);
}
