// What fx saved on disk: the session's log as the store wrote it, and the
// session as the next fx reads it (`fx session --id <id> --json`, through this
// checkout's fx).
import { expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { parseCompleteJsonlLines, rootSessionIds, savedSession, sessionDir, type SavedSession } from "../../saved-sessions";

export type LogRecord = Record<string, any> & { kind: string; seq: number };

/// The one root session of the run's profile.
export function rootSession(home: string): string {
  const ids = rootSessionIds(home);
  expect(ids).toHaveLength(1);
  return ids[0]!;
}

/// Every complete line of the session's log. A log that fx ended on its
/// own has no torn last line and no superseded turn.
export function logRecords(home: string, id: string, ended = true): LogRecord[] {
  const text = readFileSync(join(sessionDir(home, id), "log.jsonl"), "utf8");
  if (ended) expect(text.length === 0 || text.endsWith("\n")).toBe(true);
  const lines = parseCompleteJsonlLines<LogRecord>(text);
  expect(lines.filter((line) => line.type === "superseded")).toEqual([]);
  return lines;
}

export async function saved(home: string, id: string): Promise<SavedSession> {
  return savedSession(home, id);
}

/// The text of each assistant reply in the saved history, in order.
export function assistantTexts(session: SavedSession): string[] {
  return session.history.filter((entry) => entry.kind === "assistant").map((entry) => String(entry.assistant ?? ""));
}

/// The user's text of each turn in the saved history, in order.
export function userTexts(session: SavedSession): string[] {
  return session.history.filter((entry) => entry.user).map((entry) => String(entry.user.text ?? ""));
}

/// How many turns the root sessions ended: committed or interrupted (a
/// cancel or a crash). A log fx has not made yet counts none.
export function endedTurns(home: string): number {
  let ids: string[];
  try {
    ids = rootSessionIds(home);
  } catch {
    return 0;
  }
  let sum = 0;
  for (const id of ids) {
    try {
      sum += logRecords(home, id, false).filter((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted").length;
    } catch {
      // A log fx is still creating holds no ended turn yet.
    }
  }
  return sum;
}

/// Waits until the root sessions ended more than `after` turns.
export async function waitForTurnsEnded(home: string, after: number, timeoutMs = 30_000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (endedTurns(home) <= after) {
    if (Date.now() > deadline) throw new Error(`no root session ended more than ${after} turns in ${timeoutMs} ms`);
    await Bun.sleep(20);
  }
}
