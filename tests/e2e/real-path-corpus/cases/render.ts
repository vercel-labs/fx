// Rendering cases: the reply wrap and the pacer, through the TUI. Each reply
// comes from the fake model cut at the split's points, and each case checks
// the rows fx drew (through its VT engine) and the reply the session saved.
import { expect } from "bun:test";
import { readFileSync } from "node:fs";
import type { Case, Ctx } from "../lib/case";
import { Reply, cutText, gate, perCodePoint, type Part } from "../lib/gateway";
import { Run } from "../lib/run";
import { waitForTurnsEnded } from "../lib/state";
import { frameGrids, texts, type Line } from "../lib/screen";
import { Tui } from "../lib/tui";
import { exitAndCheckTerminal, expectSameCharacters, replyRows, rowTexts, savedReplies, startTui, turn } from "./common";

const WRAP_FILES = [
  "src/ui/render_engine/assistant_wrap.zig",
  "src/ui/render_engine/markdown_document.zig",
  "src/ui/render_engine/transcript_*.zig",
  "src/ui/assistant/**",
  "src/ui/transcript/**",
  "src/core/shared/display_width.zig",
];

const RESIZE_FILES = [
  ...WRAP_FILES,
  "src/ui/resize_runtime.zig",
  "src/ui/render_engine.zig",
  "src/ui/render_engine/**",
  "src/core/app/app_render_runtime.zig",
];

/// The parts of `text` for a split: `whole`, `cut` at `cuts`, or `code-points`.
function partsFor(split: string, text: string, cuts: readonly number[]): Part[] {
  if (split === "whole") return [{ text }];
  if (split === "code-points") return perCodePoint(text);
  return cutText(text, cuts);
}

/// Runs one turn per text at `cols`, each reply cut for the split, and checks
/// that the session saved each reply exactly. Returns each reply's rows.
async function replies(ctx: Ctx, cols: number, rows: number, texts: { text: string; cuts: number[] }[]): Promise<Line[][]> {
  const { gateway, tui } = await startTui(ctx, cols, rows, texts.map(({ text, cuts }) => () => new Reply(partsFor(ctx.split, text, cuts)).response()));
  try {
    for (const [index] of texts.entries()) await turn(ctx, tui, `q${index + 1}`);
    const screen = tui.screen();
    const blocks = texts.map((_, index) => replyRows(screen, `q${index + 1}`));
    expect(await savedReplies(ctx)).toEqual(texts.map(({ text }) => text));
    await exitAndCheckTerminal(ctx, tui);
    return blocks;
  } finally {
    await tui.kill();
    gateway.stop();
  }
}

const c01: Case = {
  id: "C01",
  title: "zero-width marks a break leaves alone stay off reply rows",
  bugs: ["#5572", "#5687"],
  covers: WRAP_FILES,
  splits: ["whole", "around-mark", "code-points"],
  sameAcrossSplits: true,
  async run(ctx) {
    const [first, second] = await replies(ctx, 5, 30, [
      { text: "abc \u200b def", cuts: [4, 5] },
      { text: "ab \u0301c", cuts: [3, 4] },
    ]);
    // "abc \u200b def" at 5 columns draws abc / def; "ab \u0301c" at 5 columns draws ab, c, not ab, \u0301c.
    expect(rowTexts(first!)).toEqual(["  abc", "  def"]);
    expect(rowTexts(second!)).toEqual(["  ab", "  c"]);
    return { rows: [...rowTexts(first!), ...rowTexts(second!)] };
  },
};

const c02: Case = {
  id: "C02",
  title: "a tab that a reflow moves draws from its new column",
  bugs: ["#5964"],
  covers: WRAP_FILES,
  splits: ["whole", "tab-alone"],
  sameAcrossSplits: true,
  async run(ctx) {
    const [moved, alone] = await replies(ctx, 14, 30, [
      { text: "aaaaa bbbbbb\tcc", cuts: [12, 13] },
      { text: "bbbbbb\tcc", cuts: [6, 7] },
    ]);
    // The moved row draws what the same text draws when it starts a row,
    // never "  bbbbbbcc" with the words touching.
    expect(rowTexts(moved!)[0]).toBe("  aaaaa");
    expect(rowTexts(moved!).slice(1)).toEqual(rowTexts(alone!));
    expect(rowTexts(moved!).join("\n")).not.toContain("bbbbbbc");
    return { rows: rowTexts(moved!) };
  },
};

/// The quoted list: 16 items, a task item, a long word, and an item
/// whose text starts with a tab and a mark.
const QUOTED_LIST = (() => {
  const items = Array.from({ length: 16 }, (_, index) => `> - item${String(index + 1).padStart(2, "0")} alpha beta gamma delta epsilon`);
  return [
    "> 12. [ ] task alpha beta gamma delta",
    ...items.slice(0, 8),
    "> - superlongwordthatwr more words here",
    ...items.slice(8),
    "> - \t\u0301abc def ghi jkl mno pqr stu",
  ];
})();

/// Each quote row is an item's first row, with its marker, or a row of
/// its text under the item's text.
function expectItemRows(rows: readonly string[]): void {
  const bad: string[] = [];
  let indent = -1;
  for (const row of rows) {
    if (!row.startsWith("  │ ")) continue;
    const body = row.slice("  │ ".length);
    if (body.startsWith("• ")) indent = "• ".length;
    else if (body.startsWith("12. ☐ ")) indent = "12. ☐ ".length;
    else if (indent < 0 || !body.startsWith(" ".repeat(indent)) || body[indent] === " ") bad.push(row);
  }
  expect(bad).toEqual([]);
  expect(rows.filter((row) => row.startsWith("  │ • ")).length).toBe(18);
  expect(rows.filter((row) => row.startsWith("  │ 12. ☐ ")).length).toBe(1);
  expect(rows.join("\n")).not.toContain(" \u0301");
}

const c03: Case = {
  id: "C03",
  title: "a quoted list keeps its item rows when a delta ends inside a rail or marker",
  bugs: ["#6019", "#6084"],
  covers: WRAP_FILES,
  splits: ["two-lines", "inside-markers"],
  async run(ctx) {
    const text = QUOTED_LIST.join("\n") + "\n\nPACED_LIST_DONE";
    const parts: Part[] = [];
    if (ctx.split === "two-lines") {
      for (let index = 0; index < QUOTED_LIST.length; index += 2) parts.push({ text: QUOTED_LIST.slice(index, index + 2).join("\n") + "\n" });
    } else {
      // Each part ends inside the next line's rail or marker: after "> -".
      for (let index = 0; index < QUOTED_LIST.length; index++) {
        const line = QUOTED_LIST[index]!;
        const cut = line.startsWith("> - ") ? 3 : 1;
        parts.push({ text: line.slice(0, cut) });
        parts.push({ text: line.slice(cut) + "\n" });
      }
    }
    parts.push({ text: "\nPACED_LIST_DONE" });
    const { gateway, tui } = await startTui(ctx, 24, 80, [() => new Reply(parts, 150).response()]);
    try {
      await turn(ctx, tui, "q1");
      const rows = rowTexts(replyRows(tui.screen(), "q1"));
      expectItemRows(rows);
      // After a resize the same items draw the same way.
      await tui.resize(30, 80);
      await tui.settle();
      expectItemRows(rowTexts(replyRows(tui.screen(), "q1")));
      expect(await savedReplies(ctx)).toEqual([text]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

const c04: Case = {
  id: "C04",
  title: "a line's trailing tab and blanks add no row to the orphan rule",
  bugs: ["#6065"],
  covers: WRAP_FILES,
  splits: ["whole", "blanks-alone"],
  sameAcrossSplits: true,
  async run(ctx) {
    // The report's widths are without the reply's 2-column gutter.
    const [trailing, trimmed] = await replies(ctx, 16, 30, [
      { text: "aaaa bbbb cccc dddd \t", cuts: [19] },
      { text: "aaaa bbbb cccc dddd", cuts: [10] },
    ]);
    // Not "aaaa bbbb cccc" / "dddd": the trimmed text draws "aaaa bbbb" / "cccc dddd".
    expect(rowTexts(trailing!)).toEqual(["  aaaa bbbb", "  cccc dddd"]);
    expect(rowTexts(trailing!)).toEqual(rowTexts(trimmed!));
    return { rows: rowTexts(trailing!) };
  },
};

const c04b: Case = {
  id: "C04b",
  title: "a tab before the last word counts its columns in the orphan rule",
  bugs: ["#6065"],
  covers: WRAP_FILES,
  splits: ["whole", "tab-alone"],
  sameAcrossSplits: true,
  async run(ctx) {
    const [rows] = await replies(ctx, 18, 30, [{ text: "aaaa bbbbbbbbbbb \tcc", cuts: [17, 18] }]);
    // "aaaa bbbbbbbbbbb \tcc" at 16 columns draws the 2 rows that fit, not 3.
    expect(rows!.length).toBe(2);
    expectSameCharacters(rows!, "aaaa bbbbbbbbbbb cc");
    return { rows: rowTexts(rows!) };
  },
};

/// The cells of `row` after its last letter that carry a style or a link.
function styledTail(row: Line): string[] {
  const end = row.text.length;
  return row.runs.filter((run) => run.col + run.width > end || /\s$/.test(run.text)).map((run) => JSON.stringify(run));
}

const c05: Case = {
  id: "C05",
  title: "the orphan rule leaves no styled space where its wrap drops tabs",
  bugs: ["#6103", "#6164"],
  covers: WRAP_FILES,
  splits: ["whole", "tab-alone"],
  sameAcrossSplits: true,
  async run(ctx) {
    const [link] = await replies(ctx, 4, 30, [{ text: "[a  \t](https://x.example)cc", cuts: [4, 5] }]);
    // "a  \t" in a link, then cc (gutter), at 4: a in the link, never "a " in the link.
    expect(rowTexts(link!)).toEqual(["  a", "  cc"]);
    expect(link![0]!.runs.map((run) => [run.text, run.link])).toEqual([["a", "https://x.example"]]);
    expect(styledTail(link![0]!)).toEqual([]);
    return { rows: link!.map((row) => JSON.stringify(row)) };
  },
};

/// One reply of `text`, then Ctrl+O, in the run of `ctx`. Returns how far
/// fx's peak memory rose over its memory before the prompt. Ctrl+O must show
/// the record, not a failure notice.
async function pagedRecordPeak(ctx: Ctx, text: string, last: string): Promise<number> {
  const { gateway, tui } = await startTui(ctx, 80, 30, [() => new Reply([{ text }]).response()]);
  try {
    const before = memoryKib(tui.pid()).rss;
    await turn(ctx, tui, "q1");
    await tui.write("\x0f");
    await tui.settle(600, 120_000);
    const growthKib = memoryKib(tui.pid()).peak - before;
    const screen = texts(tui.screen());
    expect(screen.filter((line) => line.includes("preparation failed"))).toEqual([]);
    expect(screen.some((line) => line.includes(last))).toBe(true);
    await tui.write("\x1b");
    await tui.settle(400, 60_000);
    const replies = await savedReplies(ctx);
    expect(replies.map((reply) => reply.length)).toEqual([text.length]);
    await exitAndCheckTerminal(ctx, tui, 120_000);
    return growthKib;
  } finally {
    await tui.kill();
    gateway.stop();
  }
}

const c06: Case = {
  id: "C06",
  title: "a reply of tabs and zero-width marks stays bounded in the paged record",
  bugs: ["#6138"],
  covers: [...WRAP_FILES, "src/ui/full_transcript_screen.zig"],
  splits: ["whole"],
  openBug: "trial 3 finding: Ctrl+O fails (PreparedWindowTooLarge) on a prose row of tabs and marks",
  timeoutMs: 300_000,
  async run(ctx) {
    const pairs = 1024 * 1024;
    // The control has the same length with a letter for each tab, in a
    // profile of its own.
    const controlRun = new Run(ctx.run.caseId, "control");
    let control: number;
    try {
      control = await pagedRecordPeak({ ...ctx, run: controlRun }, "a" + "x\u200b".repeat(pairs) + "\nTABS_DONE", "TABS_DONE");
    } finally {
      controlRun.remove();
    }
    const tabs = await pagedRecordPeak(ctx, "a" + "\t\u200b".repeat(pairs) + "\nTABS_DONE", "TABS_DONE");
    ctx.note(`peak growth: control ${control} KiB, tabs ${tabs} KiB`);
    // 4 MiB of \t U+200B must cost little more through the paged record.
    expect(tabs - control).toBeLessThan(40 * 1024);
    return {};
  },
};

function memoryKib(pid: number): { rss: number; peak: number } {
  const status = readFileSync(`/proc/${pid}/status`, "utf8");
  const field = (name: string) => Number(status.match(new RegExp(`^${name}:\\s+(\\d+) kB`, "m"))?.[1] ?? NaN);
  return { rss: field("VmRSS"), peak: field("VmHWM") };
}

const c07: Case = {
  id: "C07",
  title: "a reply burst taller than the screen shows every line once",
  bugs: ["#5915"],
  covers: [...WRAP_FILES, "src/main.zig"],
  splits: ["one-delta", "three-deltas"],
  async run(ctx) {
    const lines = Array.from({ length: 300 }, (_, index) => `line ${String(index + 1).padStart(3, "0")} alpha`);
    const text = lines.join("\n") + "\nBURST_DONE";
    const parts = ctx.split === "one-delta" ? [{ text }] : cutText(text, [text.indexOf("line 101"), text.indexOf("line 201")]);
    const { gateway, tui } = await startTui(ctx, 60, 24, [() => new Reply(parts).response()]);
    try {
      await turn(ctx, tui, "q1");
      const scrollback = (await tui.scrollback()).split("\n");
      const seen = scrollback.filter((row) => /^ {2}line \d{3} alpha$/.test(row)).map((row) => row.trim());
      expect(seen).toEqual(lines);
      const screen = tui.screen();
      expect(screen.lines.some((line) => line.text === "  BURST_DONE")).toBe(true);
      expect(await savedReplies(ctx)).toEqual([text]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

/// Wide characters, emoji with modifiers and joiners, and a combining mark.
const WIDE_TEXT = "日本語のテキストを折り返す 😀😀 mixed ascii 世界 👨‍👩‍👧 ok ❤️ done e\u0301 end";

/// Cuts inside each grapheme: between a base and its modifier, joiner, or mark.
function graphemeCuts(text: string): number[] {
  const cuts: number[] = [];
  const units = [...text];
  let offset = 0;
  for (const unit of units) {
    if (/\u200d|\ufe0f|\u0301/u.test(unit)) cuts.push(offset, offset + unit.length);
    offset += unit.length;
  }
  return cuts;
}

const c08: Case = {
  id: "C08",
  title: "wide characters and graphemes wrap whole, at two widths and after resume",
  bugs: ["Unicode wrap class"],
  covers: RESIZE_FILES,
  splits: ["whole", "inside-graphemes"],
  sameAcrossSplits: true,
  async run(ctx) {
    const parts = ctx.split === "whole" ? [{ text: WIDE_TEXT }] : cutText(WIDE_TEXT, graphemeCuts(WIDE_TEXT));
    const { gateway, tui } = await startTui(ctx, 11, 40, [() => new Reply(parts).response()]);
    let resumed: Tui | undefined;
    try {
      await turn(ctx, tui, "q1");
      const narrow = replyRows(tui.screen(), "q1");
      expectSameCharacters(narrow, WIDE_TEXT);
      await tui.resize(13, 40);
      await tui.settle();
      const wider = replyRows(tui.screen(), "q1");
      expectSameCharacters(wider, WIDE_TEXT);
      expect(await savedReplies(ctx)).toEqual([WIDE_TEXT]);
      await exitAndCheckTerminal(ctx, tui);
      // The resumed session draws the reply as the resized screen did.
      resumed = await Tui.start(ctx.run, { bin: ctx.bin, cols: 13, rows: 40, env: ctx.run.env(gateway), args: ["-c"] });
      await resumed.settle();
      expect(rowTexts(replyRows(resumed.screen(), "q1"))).toEqual(rowTexts(wider));
      return { rows: [...rowTexts(narrow), "--", ...rowTexts(wider)] };
    } finally {
      await tui.kill();
      await resumed?.kill();
      gateway.stop();
    }
  },
};

const STORY = Array.from({ length: 12 }, (_, index) => `Sentence ${index + 1} has a few plain words in it${index === 2 ? " MARKA" : index === 6 ? " MARKB" : ""}.`).join(" ");

const c09: Case = {
  id: "C09",
  title: "a reply streamed across resizes ends as the resumed session draws it",
  bugs: ["resize while writing"],
  covers: RESIZE_FILES,
  splits: ["narrower-then-wider"],
  async run(ctx) {
    const thirds = [STORY.indexOf("Sentence 5"), STORY.indexOf("Sentence 9")];
    const first = gate();
    const second = gate();
    const parts: Part[] = [{ text: STORY.slice(0, thirds[0]) }, { hold: first.promise }, { text: STORY.slice(thirds[0], thirds[1]) }, { hold: second.promise }, { text: STORY.slice(thirds[1]) }];
    const { gateway, tui } = await startTui(ctx, 80, 40, [() => new Reply(parts).response()]);
    let resumed: Tui | undefined;
    try {
      await tui.submit("q1");
      await tui.waitForText("MARKA");
      await tui.resize(40, 40);
      first.open();
      await tui.waitForText("MARKB");
      await tui.resize(100, 40);
      second.open();
      await firstTurnEnded(ctx, tui);
      const live = replyRows(tui.screen(), "q1");
      expectSameCharacters(live, STORY);
      expect(await savedReplies(ctx)).toEqual([STORY]);
      await exitAndCheckTerminal(ctx, tui);
      resumed = await Tui.start(ctx.run, { bin: ctx.bin, cols: 100, rows: 40, env: ctx.run.env(gateway), args: ["-c"] });
      await resumed.settle();
      expect(rowTexts(live)).toEqual(rowTexts(replyRows(resumed.screen(), "q1")));
      return {};
    } finally {
      await tui.kill();
      await resumed?.kill();
      gateway.stop();
    }
  },
};

/// Waits until the run's first turn ended and fx stopped drawing.
async function firstTurnEnded(ctx: Ctx, tui: Tui): Promise<void> {
  await waitForTurnsEnded(ctx.run.home, 0);
  await tui.settle();
}

const c10: Case = {
  id: "C10",
  title: "a reply streamed while the terminal gets shorter keeps every line once",
  bugs: ["resize while writing"],
  covers: RESIZE_FILES,
  splits: ["shorter"],
  async run(ctx) {
    const lines = Array.from({ length: 60 }, (_, index) => `row ${String(index + 1).padStart(2, "0")} of the reply`);
    const half = gate();
    const parts: Part[] = [{ text: lines.slice(0, 30).join("\n") + "\n" }, { hold: half.promise }, { text: lines.slice(30).join("\n") }];
    const { gateway, tui } = await startTui(ctx, 60, 40, [() => new Reply(parts).response()]);
    try {
      await tui.submit("q1");
      await tui.waitForText("row 30 of the reply");
      await tui.resize(60, 12);
      half.open();
      await firstTurnEnded(ctx, tui);
      const scrollback = (await tui.scrollback()).split("\n").filter((row) => /^ {2}row \d{2} of the reply$/.test(row)).map((row) => row.trim());
      expect(scrollback).toEqual(lines);
      const screen = tui.screen();
      expect(screen.lines.some((line) => line.text.startsWith("┃"))).toBe(true);
      expect(await savedReplies(ctx)).toEqual([lines.join("\n")]);
      await exitAndCheckTerminal(ctx, tui);
      return {};
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

/// A five-column table whose frame needs 58 columns with its last cell's
/// finished text, `docs` or `R&D`, and 59 or more with that text unfinished,
/// `[docs]` or `R&amp`. At 60 columns, less the reply's 2-column gutter, the
/// frame holds the finished text only.
function frameTable(last: string): string {
  return [
    "| Area | File | Function | Notes | Link |",
    "|---|---|---|---|---|",
    `| render | transcript_blocks.zig | renderTableForTranscript | draws the boxed grid when every word fits | ${last} |`,
    "",
    "Done.",
  ].join("\n");
}

const c29: Case = {
  id: "C29",
  title: "a streaming table stays held while its last cell's link or entity is unfinished, then renders framed once closed",
  bugs: ["the frame of a streaming table dropped and came back while a row streamed"],
  covers: [...WRAP_FILES, "src/core/agent/presentation/inline_render.zig", "src/ui/render_engine/table_layout.zig"],
  splits: ["link-label", "entity"],
  async run(ctx) {
    const unfinished = ctx.split === "link-label" ? "[docs]" : "R&amp";
    const text = frameTable(ctx.split === "link-label" ? "[docs](https://example.com/docs)" : "R&amp;D");
    const holdAt = text.indexOf(unfinished) + unfinished.length;
    const held = gate();
    const parts: Part[] = [{ text: text.slice(0, holdAt) }, { hold: held.promise }, { text: text.slice(holdAt) }];
    const { gateway, tui } = await startTui(ctx, 60, 30, [() => new Reply(parts).response()]);
    try {
      await tui.submit("q1");
      // The table stays held while its last cell is unfinished; footer shows live table progress.
      await tui.waitForText("Writing table");
      await tui.settle();
      const waiting = texts(tui.screen());
      expect(waiting.some((row) => row.includes("renderTableFor"))).toBe(false);
      held.open();
      await firstTurnEnded(ctx, tui);
      const reply = rowTexts(replyRows(tui.screen(), "q1"));
      expect(reply.some((row) => row.startsWith("  ┌"))).toBe(true);
      // No frame drew the table's row without its frame.
      const unframed = frameGrids(ctx.run.tape).filter((grid) => grid.some((row) => row.includes("renderTableFor")) && !grid.some((row) => row.startsWith("  ┌")));
      expect(unframed).toEqual([]);
      expect(await savedReplies(ctx)).toEqual([text]);
      await exitAndCheckTerminal(ctx, tui);
      return { rows: reply };
    } finally {
      await tui.kill();
      gateway.stop();
    }
  },
};

export const renderCases: Case[] = [c01, c02, c03, c04, c04b, c05, c06, c07, c08, c09, c10, c29];
