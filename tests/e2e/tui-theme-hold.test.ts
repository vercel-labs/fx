// A switch out of a pinned theme reads the terminal's mode while a paste can
// hold fx's input. The test is the terminal: it answers each query fx writes,
// and it reads fx's own trace to know when fx has seen the paste start and
// the switch. The theme reads model checks the same rules
// (`tests/tla/theme/ThemeReads.tla` WritesHeld, HeldSent, ReadDone).
import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import { PtySession } from "./pty-session";
import { FAKE_GATEWAY_MODEL, startFakeGateway } from "./tmux-helpers";

const OSC11_QUERY = "\x1b]11;?\x1b\\";
const DA1_QUERY = "\x1b[c";
const SCHEME_QUERY = "\x1b[?996n";
const CPR_QUERY = "\x1b[6n";
/// Every query the terminal answers.
const QUERIES = [OSC11_QUERY, DA1_QUERY, SCHEME_QUERY, CPR_QUERY];
const LIGHT_REPLY = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const LIGHT_REPORT = "\x1b[?997;2n";
const DA1_REPLY = "\x1b[?1;2c";

/// Every byte sequence that reads the terminal's mode or sets its colors.
const THEME_BYTES: [string, string][] = [
  ["osc11_query", OSC11_QUERY],
  ["osc11_set", "\x1b]11;#"],
  ["osc111", "\x1b]111"],
  ["scheme_query", SCHEME_QUERY],
  ["notify_on", "\x1b[?2031h"],
  ["notify_off", "\x1b[?2031l"],
  ["da1", DA1_QUERY],
];

type ThemeByte = { at: number; kind: string };

function themeBytes(output: string, from: number): ThemeByte[] {
  const found: ThemeByte[] = [];
  for (const [kind, sequence] of THEME_BYTES) {
    let at = output.indexOf(sequence, from);
    while (at >= 0) {
      found.push({ at, kind });
      at = output.indexOf(sequence, at + sequence.length);
    }
  }
  return found.sort((a, b) => a.at - b.at);
}

function count(bytes: ThemeByte[], kind: string): number {
  return bytes.filter((byte) => byte.kind === kind).length;
}

function queryCount(output: string): number {
  let total = 0;
  for (const query of QUERIES) {
    let at = output.indexOf(query);
    while (at >= 0) {
      total += 1;
      at = output.indexOf(query, at + query.length);
    }
  }
  return total;
}

/// A light terminal that answers every query fx writes, in order. With
/// `reportFirstFrom`, its first background reply after that point comes
/// after a color-scheme report of the same mode, and it answers no
/// color-scheme request, as a terminal whose report went out early.
/// While `pasting`, it streams the paste on, as a terminal does for a long
/// one: fx ends a paste that stalls.
class LightTerminal {
  private scanned = 0;
  reportFirstFrom: number | null = null;
  private reportedFirst = false;
  pasting = false;
  private pastedAt = 0;
  /// The queries it took, also the color-scheme requests it leaves
  /// unanswered, and the output it last read them from.
  taken = 0;
  seen = "";

  constructor(private readonly pty: PtySession) {}

  answer(): void {
    if (this.pasting && Date.now() - this.pastedAt >= 100) {
      this.pastedAt = Date.now();
      this.pty.write("a");
    }
    const output = this.pty.output();
    this.seen = output;
    const queries: { at: number; query: string }[] = [];
    for (const query of QUERIES) {
      let at = output.indexOf(query, this.scanned);
      while (at >= 0) {
        queries.push({ at, query });
        at = output.indexOf(query, at + query.length);
      }
    }
    queries.sort((a, b) => a.at - b.at);
    // The next look starts past every query answered now, and reads the
    // last 16 bytes again, as a query there may not have all come yet.
    let next = output.length - 16;
    for (const { at, query } of queries) {
      next = Math.max(next, at + query.length);
      this.taken += 1;
      if (query === OSC11_QUERY) {
        const first = this.reportFirstFrom !== null && at >= this.reportFirstFrom && !this.reportedFirst;
        if (first) this.reportedFirst = true;
        this.pty.write((first ? LIGHT_REPORT : "") + LIGHT_REPLY);
      } else if (query === DA1_QUERY) this.pty.write(DA1_REPLY);
      else if (query === SCHEME_QUERY) {
        if (this.reportFirstFrom === null) this.pty.write(LIGHT_REPORT);
      }
      else {
        // The cursor is where the column move before the query put it.
        const column = /\x1b\[(\d+)G$/.exec(output.slice(Math.max(0, at - 8), at))?.[1] ?? "1";
        this.pty.write(`\x1b[1;${column}R`);
      }
    }
    this.scanned = Math.max(this.scanned, next);
  }
}

type Run = { pty: PtySession; terminal: LightTerminal; home: string; tracePath: string; gateway: ReturnType<typeof startFakeGateway> };

const runs: Run[] = [];

afterEach(async () => {
  for (const run of runs.splice(0)) {
    await run.pty.dispose();
    run.gateway.stop();
    cleanupIsolatedTestHome(run.home);
  }
});

function writeSettings(home: string, theme: string): void {
  const path = join(home, ".fx", "settings.json");
  writeFileSync(`${path}.tmp`, JSON.stringify({ theme }));
  renameSync(`${path}.tmp`, path);
}

function trace(run: Run): string {
  return existsSync(run.tracePath) ? readFileSync(run.tracePath, "utf8") : "";
}

/// Answers the terminal's queries until `ready` holds. False on timeout.
async function until(run: Run, ready: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    run.terminal.answer();
    if (ready()) return true;
    if (run.pty.exited()) return false;
    await Bun.sleep(5);
  }
  return ready();
}

/// The terminal took each query fx wrote once, as a terminal answers it.
function expectEachQueryTakenOnce(run: Run): void {
  run.terminal.answer();
  expect(run.terminal.taken).toBe(queryCount(run.terminal.seen));
}

/// Answers queries until fx has written nothing for `quietMs`.
async function untilQuiet(run: Run, quietMs: number): Promise<boolean> {
  let length = run.pty.output().length;
  let since = Date.now();
  return until(
    run,
    () => {
      const now = run.pty.output().length;
      if (now !== length) {
        length = now;
        since = Date.now();
      }
      return Date.now() - since >= quietMs;
    },
    10_000,
  );
}

async function launchPinned(): Promise<Run> {
  const home = createIsolatedTestHome();
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeSettings(home, "off");
  const ptyDir = join(home, "pty");
  mkdirSync(ptyDir, { recursive: true });
  const tracePath = join(home, "trace.log");
  // No test here sends a prompt; the gateway keeps fx off the network.
  const gateway = startFakeGateway([]);
  const pty = await PtySession.launch({
    bin: FX_BIN,
    cwd: home,
    dir: ptyDir,
    cols: 120,
    rows: 30,
    env: {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: home,
      TERM: "xterm-256color",
      COLORTERM: "truecolor",
      FX_SOUND: "0",
      FX_AUTO_UPGRADE: "0",
      AI_GATEWAY_API_KEY: "theme-hold-e2e-key",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_TRACE: "1",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "theme,input",
    },
  });
  const run = { pty, terminal: new LightTerminal(pty), home, tracePath, gateway };
  runs.push(run);
  expect(await until(run, () => pty.output().includes("Run /help for commands"), 15_000)).toBe(true);
  expect(await untilQuiet(run, 300)).toBe(true);
  return run;
}

describe("a switch out of a pinned theme while a paste can hold fx's input", () => {
  test("writes no theme byte during the paste, then reads the terminal once it ends", async () => {
    const run = await launchPinned();
    run.pty.write("\x1b[200~START_");
    run.terminal.pasting = true;
    expect(await until(run, () => trace(run).includes("paste begin"), 5_000)).toBe(true);
    const pasteAt = run.pty.output().length;
    writeSettings(run.home, "geist");
    // The loop looks at settings.json every 2 s.
    expect(await until(run, () => trace(run).includes("theme_setting_changed"), 6_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(themeBytes(run.pty.output(), pasteAt)).toEqual([]);

    run.terminal.pasting = false;
    const endAt = run.pty.output().length;
    run.pty.write("_END\x1b[201~");
    expect(await until(run, () => trace(run).includes("theme_held_writes_sent"), 5_000)).toBe(true);
    expect(await until(run, () => /theme_update_settled light=true rgb=terminal/.test(trace(run)), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    const after = themeBytes(run.pty.output(), endAt);
    expect({
      notify_on: count(after, "notify_on"),
      scheme_query: count(after, "scheme_query"),
      osc11_query: count(after, "osc11_query"),
    }).toEqual({ notify_on: 1, scheme_query: 1, osc11_query: 1 });
    expectEachQueryTakenOnce(run);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("settles on one query when the terminal reports the same mode before it answers", async () => {
    const run = await launchPinned();
    const switchAt = run.pty.output().length;
    run.terminal.reportFirstFrom = switchAt;
    writeSettings(run.home, "geist");
    expect(await until(run, () => trace(run).includes("theme_setting_changed"), 6_000)).toBe(true);
    expect(await until(run, () => /theme_update_settled light=true rgb=terminal/.test(trace(run)), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    const after = themeBytes(run.pty.output(), switchAt);
    expect({ osc11_query: count(after, "osc11_query"), da1: count(after, "da1") }).toEqual({ osc11_query: 1, da1: 1 });
    expectEachQueryTakenOnce(run);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);
});
