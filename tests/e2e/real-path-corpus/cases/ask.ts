// fx ask cases: a terminal that answers the startup probe late, a late answer
// before an outside prompt, a terminal that stops reading, Ctrl+C while fx ask
// waits for it, and a resize while it writes. Each checks the screen (fx's
// output replayed through its VT engine, and tmux's scrollback), what fx left
// on the terminal, and the session it saved.
import { expect } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { fakeGatewayFinalText, fakeShellRun, heldFakeGatewayFinalText } from "../../tmux-helpers";
import { owesTerminal, stopBusyReader } from "../../busy-terminal";
import type { Case } from "../lib/case";
import { Ask } from "../lib/ask";
import { texts } from "../lib/screen";
import { assistantTexts, rootSession, saved, userTexts } from "../lib/state";
import { until } from "../lib/tui";

const ASK_FILES = [
  "src/ui/ask_presentation.zig",
  "src/core/cli/cli_ask.zig",
  "src/ui/terminal/**",
  "src/ui/transcript/io.zig",
  "src/ui/transcript/runtime.zig",
  "src/ui/transcript/store.zig",
  "src/ui/shell_runtime.zig",
];

const busyRow = (n: number) => `busy-row-${String(n).padStart(5, "0")} ${"x".repeat(40)}`;
const ROW = /busy-row-(\d{5}) x{40}/;

function rows(from: number, to: number): string {
  return Array.from({ length: to - from + 1 }, (_, index) => busyRow(from + index)).join("\n") + "\n";
}

/// The reply rows in `text`, by number, in the order they show.
function rowsShown(text: string): number[] {
  const seen: number[] = [];
  for (const line of text.split("\n")) {
    const match = ROW.exec(line);
    if (match) seen.push(Number(match[1]));
  }
  return seen;
}

/// Whether `pid` ended: gone, or a zombie its parent has yet to reap.
function processEnded(pid: number): boolean {
  try {
    return readFileSync(`/proc/${pid}/stat`, "utf8").split(" ")[2] === "Z";
  } catch {
    return true;
  }
}

const upTo = (n: number) => Array.from({ length: n }, (_, index) => index + 1);
/// Probe answers, or a pty's echo of one, as text.
const ANSWER_TEXT = /\^\[|\[\?[0-9;]*c|\[[0-9]+;[0-9]+R|\]11;rgb/;

const c16: Case = {
  id: "C16",
  title: "probe answers that come after fx ask gave up show nowhere and are not left for the shell",
  bugs: ["#5870"],
  covers: ASK_FILES,
  splits: ["stopped-at-start"],
  async run(ctx) {
    const reply = rows(1, 200);
    const ask = await Ask.start(ctx.run, { bin: ctx.bin, prompt: "say many lines", replies: [fakeGatewayFinalText(reply)], nonBlocking: true });
    try {
      // The terminal is stopped before fx ask starts, so its probe gives up
      // before any answer comes; the answers come once it reads again.
      ask.stopTerminal();
      ask.go();
      // fx ask draws its first frame only after its probe gave up.
      await until(() => /\[frame_commit\]/.test(ask.trace()), "fx ask's first frame");
      ask.resumeTerminal();
      expect(await ask.exitStatus()).toBe(0);
      expect(ctx.run.stderrText()).toBe("");
      const scrollback = await ask.scrollback();
      expect(scrollback).not.toMatch(ANSWER_TEXT);
      expect(rowsShown(scrollback)).toEqual(upTo(200));
      expect(ask.leftover(scrollback)).toBe("");
      // fx's own output, through its VT engine, shows no answer either.
      const screen = texts(ask.screen());
      expect(screen.join("\n")).not.toMatch(ANSWER_TEXT);
      expect(screen.some((line) => line.includes(busyRow(200)))).toBe(true);
      expect(ask.modesMatch()).toBe(true);
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(userTexts(session)).toEqual(["say many lines"]);
      expect(assistantTexts(session).join("")).toContain(busyRow(200));
      return {};
    } finally {
      await ask.stop();
    }
  },
};

const c17: Case = {
  id: "C17",
  title: "late probe answers never answer an outside prompt: the person's y runs the command",
  bugs: ["#5971", "#6224"],
  covers: ASK_FILES,
  splits: ["stopped-at-start"],
  async run(ctx) {
    const approved = join(ctx.run.workspace, "approved");
    const ask = await Ask.start(ctx.run, {
      bin: ctx.bin,
      prompt: "run the command",
      replies: [fakeShellRun("approve_shell", "touch approved"), fakeGatewayFinalText("APPROVED_DONE")],
      askPermission: true,
    });
    try {
      ask.stopTerminal();
      ask.go();
      // fx draws its first frame only after the probe gave up.
      await until(() => /\[frame_commit\]/.test(ask.trace()), "fx ask's first frame");
      ask.resumeTerminal();
      await ask.session.waitForText("Approve? [y/N]");
      await ask.session.sendText("y");
      expect(await ask.exitStatus()).toBe(0);
      const scrollback = await ask.scrollback();
      expect(existsSync(approved)).toBe(true);
      expect(scrollback).toContain("Approve? [y/N] y");
      expect(scrollback).not.toContain("^[");
      expect((ask.leftover(scrollback)?.match(/../g) ?? [])).not.toContain("1b");
      const screen = texts(ask.screen());
      expect(screen.join("\n")).not.toMatch(ANSWER_TEXT);
      expect(screen.some((line) => line.includes("APPROVED_DONE"))).toBe(true);
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(JSON.stringify(session.history)).toContain("approve_shell");
      expect(assistantTexts(session).join("")).toContain("APPROVED_DONE");
      return {};
    } finally {
      await ask.stop();
    }
  },
};

const ROWS = 4000;

const c18: Case = {
  id: "C18",
  title: "rows a stopped terminal did not take land once and in order, and fx ask exits 0",
  bugs: ["#5735"],
  covers: ASK_FILES,
  splits: ["stop-mid-reply"],
  timeoutMs: 180_000,
  async run(ctx) {
    const held = heldFakeGatewayFinalText();
    const ask = await Ask.start(ctx.run, { bin: ctx.bin, prompt: "say many lines", replies: [() => held.response], nonBlocking: true, historyLines: ROWS + 200 });
    try {
      ask.go();
      held.send(rows(1, 20));
      await until(() => /\[frame_commit\] wire_frame /.test(ask.trace()), "fx ask's first frame");
      await stopBusyReader(ask.serverPid, () => ask.trace(), "terminal,frame_commit,ask");
      (ask as unknown as { stopped: boolean }).stopped = true;
      for (let first = 21; first <= ROWS; first += 20) held.send(rows(first, Math.min(first + 19, ROWS)));
      held.release("");
      // The stopped terminal refused a write: fx owes it bytes.
      await until(() => owesTerminal(ask.trace()), "fx ask to owe the terminal bytes", 60_000);
      ask.resumeTerminal();
      expect(await ask.exitStatus(120_000)).toBe(0);
      expect(ctx.run.stderrText()).toBe("");
      expect(rowsShown(await ask.scrollback())).toEqual(upTo(ROWS));
      const screen = texts(ask.screen());
      expect(screen.some((line) => line.includes(busyRow(ROWS)))).toBe(true);
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(rowsShown(assistantTexts(session).join(""))).toEqual(upTo(ROWS));
      return {};
    } finally {
      held.dispose();
      await ask.stop();
    }
  },
};

const c19: Case = {
  id: "C19",
  title: "Ctrl+C while fx ask waits for a stopped terminal ends it at once and gives the terminal back",
  bugs: ["#5898"],
  covers: ASK_FILES,
  splits: ["ctrl-c-while-owed"],
  async run(ctx) {
    const ask = await Ask.start(ctx.run, { bin: ctx.bin, prompt: "say many lines", replies: [fakeGatewayFinalText(rows(1, ROWS))], nonBlocking: true, historyLines: ROWS + 200 });
    try {
      ask.stopTerminal();
      ask.go();
      await until(() => ask.trace().includes("[ask] waiting for the terminal owed="), "fx ask to wait for the terminal", 60_000);
      const pid = await ask.fxPid();
      // The terminal driver sends Ctrl+C as SIGINT; the stopped terminal
      // cannot read the key itself.
      process.kill(pid, "SIGINT");
      const started = performance.now();
      await until(() => processEnded(pid), "fx ask to end", 5_000);
      ctx.note(`fx ask ended ${Math.round(performance.now() - started)} ms after SIGINT`);
      ask.resumeTerminal();
      expect(await ask.exitStatus(undefined, false)).toBe(130);
      expect(ask.trace()).toContain("[ask] wait for the terminal ended by a cancel");
      // It sent no more of the reply, and gave the terminal its mode back.
      const shown = rowsShown(await ask.scrollback());
      expect(shown.length).toBeLessThan(ROWS);
      expect(shown).toEqual(upTo(shown.length));
      expect(ask.modesMatch()).toBe(true);
      // The prompt is saved, so the turn is not lost.
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(userTexts(session)).toEqual(["say many lines"]);
      return {};
    } finally {
      await ask.stop();
    }
  },
};

const c20: Case = {
  id: "C20",
  title: "a resize while fx ask writes loses no row and shows none twice",
  bugs: ["FXC-3849", "#6511"],
  covers: ASK_FILES,
  splits: ["wider-narrower-shorter"],
  openBug: "#6511",
  timeoutMs: 120_000,
  async run(ctx) {
    const held = heldFakeGatewayFinalText();
    const total = 300;
    const ask = await Ask.start(ctx.run, { bin: ctx.bin, prompt: "say many lines", replies: [() => held.response], cols: 100, rows: 30, historyLines: total + 500 });
    try {
      ask.go();
      held.send(rows(1, 100));
      await ask.session.waitForText(busyRow(100).slice(0, 14));
      await ask.resize(60, 30);
      held.send(rows(101, 200));
      await ask.session.waitForText(busyRow(200).slice(0, 14));
      await ask.resize(60, 12);
      held.send(rows(201, total));
      held.release("");
      expect(await ask.exitStatus(60_000)).toBe(0);
      expect(rowsShown(await ask.scrollback())).toEqual(upTo(total));
      const session = await saved(ctx.run.home, rootSession(ctx.run.home));
      expect(rowsShown(assistantTexts(session).join(""))).toEqual(upTo(total));
      return {};
    } finally {
      held.dispose();
      await ask.stop();
    }
  },
};

export const askCases: Case[] = [c16, c17, c18, c19, c20];
