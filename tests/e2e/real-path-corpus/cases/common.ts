// Steps that many cases share: a TUI run of scripted replies, the reply rows
// of one turn, and the checks every TUI run ends with.
import { expect } from "bun:test";
import { startFakeGateway, type FakeGatewayResponse } from "../../tmux-helpers";
import type { Ctx } from "../lib/case";
import { describe, screenOf, type Line, type Screen } from "../lib/screen";
import { assistantTexts, endedTurns, logRecords, rootSession, saved, waitForTurnsEnded } from "../lib/state";
import { Tui } from "../lib/tui";

/// The row that ends a turn: its time and token counts, such as `  0s (↑1 ↓5)`,
/// or only `  0s` on a narrow screen.
const TURN_SUMMARY = /^ {2}\d+(?:\.\d+)?s(?: |$)/;

/// The rows of the reply to `prompt`: after the prompt's own row and the blank
/// row under it, up to the turn's summary row, without the blank rows around.
export function replyRows(screen: Screen, prompt: string): Line[] {
  const promptRow = screen.lines.map((line) => line.text).lastIndexOf(`┃ ${prompt}`);
  if (promptRow < 0) throw new Error(`no row for the prompt ${JSON.stringify(prompt)}:\n${describe(screen)}`);
  const summary = screen.lines.findIndex((line, index) => index > promptRow && TURN_SUMMARY.test(line.text));
  if (summary < 0) throw new Error(`no turn summary after ${JSON.stringify(prompt)}:\n${describe(screen)}`);
  const rows = screen.lines.slice(promptRow + 1, summary);
  while (rows.length > 0 && rows[0]!.text === "") rows.shift();
  while (rows.length > 0 && rows.at(-1)!.text === "") rows.pop();
  return rows;
}

export function rowTexts(rows: readonly Line[]): string[] {
  return rows.map((row) => row.text);
}

/// Starts fx at `cols` by `rows` against a gateway that answers each turn in
/// order.
export async function startTui(ctx: Ctx, cols: number, rows: number, replies: FakeGatewayResponse[], extra: Record<string, string | undefined> = {}, args: string[] = []) {
  const gateway = startFakeGateway(replies);
  const tui = await Tui.start(ctx.run, { bin: ctx.bin, cols, rows, env: ctx.run.env(gateway, extra), args });
  return { gateway, tui };
}

/// Sends `prompt` and waits until the session saved the turn and fx stopped
/// drawing.
export async function turn(ctx: Ctx, tui: Tui, prompt: string): Promise<void> {
  const before = endedTurns(ctx.run.home);
  await tui.submit(prompt);
  await waitForTurnsEnded(ctx.run.home, before);
  await tui.settle();
}

/// The saved session's replies, as the next fx reads them, and a log that
/// ended whole.
export async function savedReplies(ctx: Ctx): Promise<string[]> {
  const id = rootSession(ctx.run.home);
  logRecords(ctx.run.home, id);
  return assistantTexts(await saved(ctx.run.home, id));
}

/// Ends fx as a person does and checks that it gave the terminal back:
/// autowrap on, the cursor shown, no alternate screen, mouse, keypad, insert,
/// or origin mode, no extended keys (from tmux 3.5 or later), no bracketed
/// paste, focus reports, keyboard protocol, or synchronized update left on
/// (from the tape), and nothing on stderr.
export async function exitAndCheckTerminal(ctx: Ctx, tui: Tui, exitTimeoutMs?: number): Promise<Screen> {
  expect(await tui.exit(exitTimeoutMs)).toBe(0);
  const terminal = tui.terminalModes();
  expect(terminal).toEqual({
    wrap_flag: "1",
    cursor_flag: "1",
    alternate_on: "0",
    mouse_any_flag: "0",
    keypad_flag: "0",
    keypad_cursor_flag: "0",
    insert_flag: "0",
    origin_flag: "0",
    ...("pane_key_mode" in terminal ? { pane_key_mode: "VT10x" } : {}),
  });
  const final = screenOf(ctx.run.tape);
  const { autowrap: _autowrap, ...modes } = final.modes;
  expect(modes).toEqual({
    alternate_screen: false,
    bracketed_paste: false,
    mouse_tracking: false,
    focus_tracking: false,
    application_cursor_keys: false,
    keyboard_protocol: false,
    synchronized_updates: false,
  });
  expect(ctx.run.stderrText()).toBe("");
  return final;
}

/// Every non-blank character of `expected`, in order, and nothing else, in
/// the rows without their gutter: no character lost, doubled, or moved.
export function expectSameCharacters(rows: readonly Line[], expected: string): void {
  const strip = (text: string) => text.replace(/\s+/gu, "");
  expect(strip(rows.map((row) => row.text).join(""))).toBe(strip(expected));
}
