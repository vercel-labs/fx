// Input cases: a paste and an escape sequence split across reads, a paste cut
// by a resize, and wide characters in the composer. Each checks what the
// composer and the prompt's row show, and the prompt the session saved.
import { expect } from "bun:test";
import type { Case, Ctx } from "../lib/case";
import { Reply } from "../lib/gateway";
import { texts } from "../lib/screen";
import { rootSession, saved, userTexts, waitForTurnsEnded, endedTurns } from "../lib/state";
import type { Tui } from "../lib/tui";
import { exitAndCheckTerminal, startTui } from "./common";

const INPUT_FILES = [
  "src/main.zig",
  "src/ui/input/**",
  "src/ui/event_loop.zig",
  "src/core/input/**",
  "src/core/app/app_input_runtime.zig",
  "src/core/app/input_paste_runtime.zig",
  "src/ui/footer/**",
  "src/ui/terminal/**",
  "src/core/shared/display_width.zig",
];

const ESCAPE_TIMEOUT_MS = 30;

/// Thrown when the pieces of an escape sequence reached fx further apart than
/// its escape timeout, so the run did not test what it meant to: the case
/// runs again.
class PiecesTooFarApart extends Error {}

/// Writes `bytes` cut at `cuts` and checks that each cut inside an escape
/// sequence (`escapeCuts`) reached fx within its escape timeout.
async function writeEscapeSplit(tui: Tui, bytes: Buffer, cuts: number[], escapeCuts: number[]): Promise<void> {
  const points = [...new Set(cuts)].filter((cut) => cut > 0 && cut < bytes.length).sort((a, b) => a - b);
  const times = await tui.writeCut(bytes, points, 1);
  for (const [index, cut] of points.entries()) {
    if (!escapeCuts.includes(cut)) continue;
    const gap = times[index + 1]! - times[index]!;
    if (gap >= ESCAPE_TIMEOUT_MS) throw new PiecesTooFarApart(`the pieces at byte ${cut} reached fx ${gap} ms apart`);
  }
}

/// Runs `attempt` again, up to three times, while its pieces reach fx too far
/// apart.
async function withEscapeWindow<T>(ctx: Ctx, attempt: () => Promise<T>): Promise<T> {
  for (let left = 3; ; left -= 1) {
    try {
      return await attempt();
    } catch (error) {
      if (!(error instanceof PiecesTooFarApart) || left === 1) throw error;
      ctx.note(`retried: ${error.message}`);
    }
  }
}

const PASTE_TEXT = "héllo 世界\nsecond line 😀";
const PASTE = Buffer.concat([Buffer.from("\x1b[200~"), Buffer.from(PASTE_TEXT, "utf8"), Buffer.from("\x1b[201~")]);
const PASTE_END = PASTE.length - 6;
/// Byte offsets: inside the start marker, inside é, and inside the end marker.
const MARKER_CUTS = [3, 6 + 2, PASTE_END + 4];

/// The cuts of each split of the paste, and which of them fall inside a marker.
function pasteCuts(split: string): { cuts: number[]; escapeCuts: number[] } {
  if (split === "whole") return { cuts: [], escapeCuts: [] };
  if (split === "every-byte") {
    const cuts = Array.from({ length: PASTE.length - 1 }, (_, index) => index + 1);
    return { cuts, escapeCuts: cuts.filter((cut) => cut < 6 || cut > PASTE_END) };
  }
  return { cuts: MARKER_CUTS, escapeCuts: [3, PASTE_END + 4] };
}

/// Pastes for the split, checks the composer, submits, and checks the
/// prompt's row and the saved prompt.
async function pasteAndSubmit(ctx: Ctx, tui: Tui, paste: () => Promise<void>): Promise<void> {
  await paste();
  await tui.settle();
  const composer = tui.composer();
  expect(composer).toEqual(["┃ héllo 世界", "┃ second line 😀"]);
  const before = endedTurns(ctx.run.home);
  await tui.write("\r");
  await waitForTurnsEnded(ctx.run.home, before);
  await tui.settle();
  const rows = texts(tui.screen());
  const prompt = rows.indexOf("┃ héllo 世界");
  expect(prompt).toBeGreaterThanOrEqual(0);
  expect(rows[prompt + 1]).toBe("┃ second line 😀");
  expect(rows.join("\n")).not.toMatch(/\[20[01]~|\ufffd/);
  expect(userTexts(await saved(ctx.run.home, rootSession(ctx.run.home)))).toEqual([PASTE_TEXT]);
}

const c21: Case = {
  id: "C21",
  title: "a bracketed paste split across reads reaches the composer and the session whole",
  bugs: ["interrupted paste class"],
  covers: INPUT_FILES,
  splits: ["whole", "markers-and-utf8", "every-byte"],
  async run(ctx) {
    return withEscapeWindow(ctx, async () => {
      const { gateway, tui } = await startTui(ctx, 80, 30, [() => new Reply([{ text: "PASTE_OK" }]).response()]);
      try {
        const { cuts, escapeCuts } = pasteCuts(ctx.split);
        await pasteAndSubmit(ctx, tui, () => writeEscapeSplit(tui, PASTE, cuts, escapeCuts));
        await exitAndCheckTerminal(ctx, tui);
        return {};
      } finally {
        await tui.kill();
        gateway.stop();
      }
    });
  },
};

const c22: Case = {
  id: "C22",
  title: "a paste that a resize cuts in two reaches the composer and the session whole",
  bugs: ["paste interrupted by resize"],
  covers: [...INPUT_FILES, "src/ui/resize_runtime.zig"],
  splits: ["resize-mid-paste"],
  async run(ctx) {
    const { gateway, tui } = await startTui(ctx, 80, 30, [() => new Reply([{ text: "PASTE_OK" }]).response()]);
    try {
      const middle = 6 + Buffer.byteLength("héllo ");
      await pasteAndSubmit(ctx, tui, async () => {
        // The terminal goes on sending the paste after the resize; fx holds
        // the resize until the paste ends.
        await tui.write(PASTE.subarray(0, middle));
        tui.resizeNow(50, 30);
        await tui.write(PASTE.subarray(middle));
        await tui.resized(50, 30);
      });
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

const c23: Case = {
  id: "C23",
  title: "an arrow key split across reads moves the cursor, and leaves no text",
  bugs: ["split escape sequence"],
  covers: INPUT_FILES,
  splits: ["whole", "after-esc", "after-bracket"],
  async run(ctx) {
    return withEscapeWindow(ctx, async () => {
      const { gateway, tui } = await startTui(ctx, 80, 30, [() => new Reply([{ text: "KEYS_OK" }]).response()]);
      try {
        await tui.write("abc");
        const left = Buffer.from("\x1b[D");
        const cut = ctx.split === "after-esc" ? [1] : ctx.split === "after-bracket" ? [2] : [];
        await writeEscapeSplit(tui, left, cut, cut);
        await tui.write("X");
        await tui.settle();
        expect(tui.composer()).toEqual(["┃ abXc"]);
        const before = endedTurns(ctx.run.home);
        await tui.write("\r");
        await waitForTurnsEnded(ctx.run.home, before);
        expect(userTexts(await saved(ctx.run.home, rootSession(ctx.run.home)))).toEqual(["abXc"]);
        await exitAndCheckTerminal(ctx, tui);
        return {};
      } finally {
        await tui.kill();
        gateway.stop();
      }
    });
  },
};

const c24: Case = {
  id: "C24",
  title: "wide characters in the composer never split across rows, before and after a resize",
  bugs: ["wide characters in the composer"],
  covers: [...INPUT_FILES, "src/ui/resize_runtime.zig"],
  splits: ["typed", "pasted"],
  async run(ctx) {
    const wide = "世".repeat(30);
    const { gateway, tui } = await startTui(ctx, 21, 30, [() => new Reply([{ text: "WIDE_OK" }]).response()]);
    try {
      if (ctx.split === "typed") await tui.writeCut(wide, Array.from({ length: 29 }, (_, index) => (index + 1) * 3));
      else await tui.write(Buffer.concat([Buffer.from("\x1b[200~"), Buffer.from(wide), Buffer.from("\x1b[201~")]));
      await tui.settle();
      const check = () => {
        const rows = tui.composer();
        // Each row holds the bar, its space or indent, and whole wide characters only.
        for (const row of rows) expect(row).toMatch(/^┃ ?世*$/u);
        expect(rows.join("").replace(/[^世]/gu, "")).toBe(wide);
      };
      check();
      await tui.resize(20, 30);
      await tui.settle();
      check();
      const before = endedTurns(ctx.run.home);
      await tui.write("\r");
      await waitForTurnsEnded(ctx.run.home, before);
      expect(userTexts(await saved(ctx.run.home, rootSession(ctx.run.home)))).toEqual([wide]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

export const inputCases: Case[] = [c21, c22, c23, c24];
