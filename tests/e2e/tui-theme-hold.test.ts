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
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, startDynamicFakeGateway, startFakeGateway } from "./tmux-helpers";

const OSC11_QUERY = "\x1b]11;?\x1b\\";
const DA1_QUERY = "\x1b[c";
const SCHEME_QUERY = "\x1b[?996n";
const CPR_QUERY = "\x1b[6n";
const FOCUS_ON = "\x1b[?1004h";
const FOCUS_OFF = "\x1b[?1004l";
const FOCUS_IN = "\x1b[I";
const FOCUS_OUT = "\x1b[O";
const NOTIFY_ON = "\x1b[?2031h";
const NOTIFY_OFF = "\x1b[?2031l";
const CLEAR_SCREEN = "\x1b[2J";
const RIS = "\x1bc";
/// Every query the terminal answers.
const QUERIES = [OSC11_QUERY, DA1_QUERY, SCHEME_QUERY, CPR_QUERY];
const LIGHT_REPLY = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const DARK_REPLY = "\x1b]11;rgb:0000/0000/0000\x1b\\";
const LIGHT_REPORT = "\x1b[?997;2n";
const DARK_REPORT = "\x1b[?997;1n";
const DA1_REPLY = "\x1b[?1;2c";
const COOLDOWN_WAIT_MS = 2_300;

/// Every byte sequence that reads the terminal's mode or sets its colors.
const THEME_BYTES: [string, string][] = [
  ["osc11_query", OSC11_QUERY],
  ["osc11_set", "\x1b]11;#"],
  ["osc111", "\x1b]111"],
  ["scheme_query", SCHEME_QUERY],
  ["notify_on", NOTIFY_ON],
  ["notify_off", NOTIFY_OFF],
  ["focus_on", FOCUS_ON],
  ["focus_off", FOCUS_OFF],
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

function countSubstring(text: string, needle: string): number {
  let total = 0;
  let at = text.indexOf(needle);
  while (at >= 0) {
    total += 1;
    at = text.indexOf(needle, at + needle.length);
  }
  return total;
}

type TerminalMode = "light" | "dark";

type MockTerminalOptions = {
  mode?: TerminalMode;
  answersOsc11?: boolean;
  answersScheme?: boolean;
  firstProbeDelayMs?: number;
};

/// A deterministic mock terminal that answers fx's queries in FIFO order.
/// With `reportFirstFrom`, its first background reply after that point comes
/// after a color-scheme report of the same mode, and it answers no
/// color-scheme request, as a terminal whose report went out early.
/// With `firstProbeDelayMs`, the first OSC 11 and any DA1 sent before it
/// flushes are delayed together in FIFO order while CPR answers stay immediate.
/// While `pasting`, it streams the paste on, as a terminal does for a long
/// one: fx ends a paste that stalls.
class LightTerminal {
  private scanned = 0;
  reportFirstFrom: number | null = null;
  private reportedFirst = false;
  pasting = false;
  private pastedAt = 0;
  mode: TerminalMode;
  answersOsc11: boolean;
  answersScheme: boolean;
  holdOsc11AndDa1 = false;
  private readonly firstProbeDelayMs: number;
  private firstProbeScheduled = false;
  private firstProbeDueAt: number | null = null;
  private readonly pendingWrites: { dueAt: number; payload: string }[] = [];
  /// The queries it took, also the color-scheme requests it leaves
  /// unanswered, and the output it last read them from.
  taken = 0;
  osc11Queries = 0;
  lastDa1ReplyAt = Date.now();
  seen = "";

  constructor(private readonly pty: PtySession, options: MockTerminalOptions = {}) {
    this.mode = options.mode ?? "light";
    this.answersOsc11 = options.answersOsc11 ?? true;
    this.answersScheme = options.answersScheme ?? true;
    this.firstProbeDelayMs = options.firstProbeDelayMs ?? 0;
  }

  private bgReply(): string {
    return this.mode === "light" ? LIGHT_REPLY : DARK_REPLY;
  }

  private schemeReport(): string {
    return this.mode === "light" ? LIGHT_REPORT : DARK_REPORT;
  }

  private flushPending(now: number): void {
    while (this.pendingWrites.length > 0 && now >= this.pendingWrites[0]!.dueAt) {
      const next = this.pendingWrites.shift()!;
      this.pty.write(next.payload);
      if (next.payload.includes(DA1_REPLY)) this.lastDa1ReplyAt = now;
    }
    if (this.firstProbeDueAt !== null && now >= this.firstProbeDueAt) {
      this.firstProbeDueAt = null;
    }
  }

  private enqueueFifo(payload: string, now: number, delayWithFirstProbe: boolean): void {
    if (delayWithFirstProbe && this.firstProbeDueAt !== null && now < this.firstProbeDueAt) {
      this.pendingWrites.push({ dueAt: this.firstProbeDueAt, payload });
      return;
    }
    if (this.pendingWrites.length > 0) {
      const dueAt = this.pendingWrites[this.pendingWrites.length - 1]!.dueAt;
      this.pendingWrites.push({ dueAt, payload });
      return;
    }
    this.pty.write(payload);
    if (payload.includes(DA1_REPLY)) this.lastDa1ReplyAt = now;
  }

  answer(): void {
    const now = Date.now();
    this.flushPending(now);
    if (this.pasting && now - this.pastedAt >= 100) {
      this.pastedAt = now;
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
        this.osc11Queries += 1;
        if (this.holdOsc11AndDa1) continue;
        const first = this.reportFirstFrom !== null && at >= this.reportFirstFrom && !this.reportedFirst;
        if (first) this.reportedFirst = true;
        const payload = (first ? this.schemeReport() : "") + (this.answersOsc11 ? this.bgReply() : "");
        if (!this.firstProbeScheduled && this.firstProbeDelayMs > 0) {
          this.firstProbeScheduled = true;
          this.firstProbeDueAt = now + this.firstProbeDelayMs;
        }
        if (payload !== "") this.enqueueFifo(payload, now, true);
      } else if (query === DA1_QUERY) {
        if (this.holdOsc11AndDa1) continue;
        this.enqueueFifo(DA1_REPLY, now, true);
      } else if (query === SCHEME_QUERY) {
        if (this.answersScheme && this.reportFirstFrom === null) {
          this.enqueueFifo(this.schemeReport(), now, false);
        }
      } else {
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

/// Waits for `ms` while continuing to answer terminal queries.
async function waitMs(run: Run, ms: number): Promise<boolean> {
  const target = Date.now() + ms;
  return until(run, () => Date.now() >= target, ms + 5_000);
}

/// Waits until the shared fallback cooldown has elapsed since the last DA1 reply.
async function waitPastCooldown(run: Run): Promise<boolean> {
  return until(run, () => Date.now() - run.terminal.lastDa1ReplyAt >= COOLDOWN_WAIT_MS, COOLDOWN_WAIT_MS + 5_000);
}

/// The text of each user prompt fx sent to the fake gateway, in order.
function promptsSent(gateway: ReturnType<typeof startFakeGateway>): string[] {
  return gateway.requests.map((request) => {
    const body = JSON.parse(request.body);
    const user = [...body.prompt].reverse().find((message: { role: string }) => message.role === "user");
    const parts = Array.isArray(user.content) ? user.content : [{ text: user.content }];
    return parts
      .filter((part: { text?: unknown }) => typeof part.text === "string")
      .map((part: { text: string }) => part.text)
      .join("");
  });
}

type LaunchOptions = MockTerminalOptions & {
  settingsTheme?: string;
  themes?: Record<string, object>;
  replyText?: string;
  extraEnv?: Record<string, string>;
};

async function launchSession(options: LaunchOptions = {}): Promise<Run> {
  const home = createIsolatedTestHome();
  mkdirSync(join(home, ".fx"), { recursive: true });
  if (options.themes) {
    const themesDir = join(home, ".fx", "themes");
    mkdirSync(themesDir, { recursive: true });
    for (const [name, content] of Object.entries(options.themes)) {
      writeFileSync(join(themesDir, name), JSON.stringify(content));
    }
  }
  writeSettings(home, options.settingsTheme ?? "fx");
  const ptyDir = join(home, "pty");
  mkdirSync(ptyDir, { recursive: true });
  const tracePath = join(home, "trace.log");
  const gateway = options.replyText !== undefined
    ? startDynamicFakeGateway(() => fakeGatewayFinalText(options.replyText!))
    : startFakeGateway([]);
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
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      AI_GATEWAY_API_KEY: "theme-hold-e2e-key",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_TRACE: "1",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "theme,input",
      ...options.extraEnv,
    },
  });
  const run = { pty, terminal: new LightTerminal(pty, options), home, tracePath, gateway };
  runs.push(run);
  expect(await until(run, () => pty.output().includes("Run /help for commands"), 15_000)).toBe(true);
  expect(await untilQuiet(run, 300)).toBe(true);
  return run;
}

async function launchPinned(): Promise<Run> {
  return launchSession({ settingsTheme: "off" });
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

describe("dynamic terminal theme detection", () => {
  test("non-2031 terminal enables 1004h, stays quiet unfocused, flips on focus-in and prompt submit", async () => {
    const run = await launchSession({
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
      replyText: "TURN_OK",
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    // Focus-out suppresses polling and never leaks into the composer.
    const queriesBeforeBlur = run.terminal.osc11Queries;
    const traceBeforeBlur = trace(run).length;
    run.terminal.mode = "light";
    run.pty.write(FOCUS_OUT);
    expect(await waitPastCooldown(run)).toBe(true);
    expect(await untilQuiet(run, 200)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(queriesBeforeBlur);
    expect(trace(run).slice(traceBeforeBlur)).not.toContain("theme_update_settled light=true");

    // Focus-in after cooldown triggers one OSC 11 probe and flips to light.
    const traceBeforeFocus = trace(run).length;
    run.pty.write(FOCUS_IN);
    expect(await until(run, () => /theme_update_settled light=true rgb=terminal/.test(trace(run).slice(traceBeforeFocus)), 5_000)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(queriesBeforeBlur + 1);
    expect(await untilQuiet(run, 300)).toBe(true);

    // Prompt submit after cooldown flips to dark without blocking the turn or leaking focus bytes.
    expect(await waitPastCooldown(run)).toBe(true);
    run.terminal.mode = "dark";
    const queriesBeforeSubmit = run.terminal.osc11Queries;
    const traceBeforeSubmit = trace(run).length;
    run.pty.write("hello theme\r");
    expect(await until(run, () => run.pty.output().includes("TURN_OK"), 10_000)).toBe(true);
    expect(await until(run, () => /theme_update_settled light=false rgb=terminal/.test(trace(run).slice(traceBeforeSubmit)), 5_000)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(queriesBeforeSubmit + 1);
    expect(promptsSent(run.gateway)).toEqual(["hello theme"]);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("/theme fx refreshes immediately without a redundant reset when unchanged", async () => {
    const run = await launchSession({
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    const sameTraceAt = trace(run).length;
    const sameQueries = run.terminal.osc11Queries;
    run.pty.write("/theme fx\r");
    expect(await until(run, () => run.terminal.osc11Queries >= sameQueries + 1, 5_000)).toBe(true);
    expect(await until(run, () => trace(run).slice(sameTraceAt).includes("theme_update_skipped"), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(sameQueries + 1);
    expect(countSubstring(trace(run).slice(sameTraceAt), "event=theme_change_redraw")).toBe(0);

    // Repeat with unchanged background to confirm manual refresh bypasses cooldown and emits zero theme redraws.
    const repeatTraceAt = trace(run).length;
    const repeatQueries = run.terminal.osc11Queries;
    run.pty.write("/theme fx\r");
    expect(await until(run, () => run.terminal.osc11Queries >= repeatQueries + 1, 5_000)).toBe(true);
    expect(await until(run, () => trace(run).slice(repeatTraceAt).includes("theme_update_skipped"), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(repeatQueries + 1);
    expect(countSubstring(trace(run).slice(repeatTraceAt), "event=theme_change_redraw")).toBe(0);

    // When the terminal's background did flip, /theme fx repaints once.
    run.terminal.mode = "light";
    const flipTraceAt = trace(run).length;
    run.pty.write("/theme fx\r");
    expect(await until(run, () => /theme_update_settled light=true rgb=terminal/.test(trace(run).slice(flipTraceAt)), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(countSubstring(trace(run).slice(flipTraceAt), "event=theme_change_redraw")).toBe(1);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("RIS restores 2031h and 1004h inside the reset frame", async () => {
    const run = await launchSession({
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
      extraEnv: { TERM_PROGRAM: "Apple_Terminal" },
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    const beforeRis = run.pty.output().length;
    run.pty.write("\x0c");
    expect(await until(run, () => run.pty.output().indexOf(RIS, beforeRis) >= 0, 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    const output = run.pty.output();
    const risAt = output.indexOf(RIS, beforeRis);
    const clearAt = output.indexOf(CLEAR_SCREEN, risAt);
    expect(risAt).toBeGreaterThanOrEqual(beforeRis);
    expect(clearAt).toBeGreaterThan(risAt);
    const resetPrefix = output.slice(risAt, clearAt);
    expect(resetPrefix).toContain(NOTIFY_ON);
    expect(resetPrefix).toContain(FOCUS_ON);
    expect(resetPrefix).not.toContain(FOCUS_OFF);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("1004l is emitted on pin and on exit", async () => {
    const run = await launchSession({
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    const beforePin = run.pty.output().length;
    run.pty.write("/theme dark\r");
    expect(await until(run, () => run.pty.output().indexOf(FOCUS_OFF, beforePin) >= 0, 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    const pinOffAt = run.pty.output().indexOf(FOCUS_OFF, beforePin);
    expect(run.pty.output().indexOf(FOCUS_ON, pinOffAt + FOCUS_OFF.length)).toBe(-1);

    const beforeUnpin = run.pty.output().length;
    run.pty.write("/theme fx\r");
    expect(await until(run, () => run.pty.output().indexOf(FOCUS_ON, beforeUnpin) >= 0, 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    const beforeQuit = run.pty.output().length;
    run.pty.write("/quit\r");
    expect(await run.pty.waitForExit(10_000)).toEqual({ code: 0, signal: null });
    expect(run.pty.output().indexOf(FOCUS_OFF, beforeQuit)).toBeGreaterThanOrEqual(beforeQuit);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("malformed OSC 11 bursts and stalled prefixes do not leak into the composer", async () => {
    const run = await launchSession({
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
      replyText: "CLEAN_OK",
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    const beforeBad = run.pty.output().length;
    run.pty.write("\x1b]11;rgba:LEAK_BAD_TOKEN\x07");
    expect(await untilQuiet(run, 150)).toBe(true);
    run.pty.write("\x1b]11;rgb:1234");
    expect(await waitMs(run, 150)).toBe(true);
    run.pty.write("\x1b]11;STALL");
    expect(await waitMs(run, 150)).toBe(true);

    const afterBad = run.pty.output().slice(beforeBad);
    expect(afterBad).not.toContain("LEAK_BAD_TOKEN");
    expect(afterBad).not.toContain("rgb:1234");
    expect(afterBad).not.toContain("11;STALL");
    expect(trace(run)).not.toContain("LEAK_BAD_TOKEN");

    // Per the burst rule (never swallow typing after an idle timeout), typing after 150 ms arrives intact.
    run.pty.write("AFTER_BAD\r");
    expect(await until(run, () => run.pty.output().includes("CLEAN_OK"), 10_000)).toBe(true);
    expect(promptsSent(run.gateway)).toEqual(["AFTER_BAD"]);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("pasted 997;1n during an unanswered OSC 11 probe is neither stripped nor forged", async () => {
    const run = await launchSession({
      mode: "light",
      answersScheme: false,
      answersOsc11: true,
      replyText: "PASTE_OK",
    });
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);

    run.terminal.holdOsc11AndDa1 = true;
    const queriesBefore = run.terminal.osc11Queries;
    const outBefore = run.pty.output().length;
    const traceBefore = trace(run).length;
    run.pty.write("/theme fx\r");
    expect(await until(run, () => run.terminal.osc11Queries >= queriesBefore + 1, 5_000)).toBe(true);
    expect(await waitMs(run, 50)).toBe(true);

    // Bracketed paste strips raw ESC via acceptsPastedByte while preserving the visible tail.
    run.pty.write(`\x1b[200~BEFORE_${DARK_REPORT}_AFTER\x1b[201~`);
    expect(await until(run, () => run.pty.output().slice(outBefore).includes("BEFORE_") && run.pty.output().slice(outBefore).includes("_AFTER"), 5_000)).toBe(true);
    expect(await waitMs(run, 1_100)).toBe(true);
    expect(trace(run).slice(traceBefore)).not.toContain("theme_update_settled light=false");
    expect(run.pty.output().slice(outBefore)).not.toContain(FOCUS_OFF);

    run.pty.write("\r");
    expect(await until(run, () => run.pty.output().includes("PASTE_OK"), 10_000)).toBe(true);
    expect(promptsSent(run.gateway)).toEqual(["BEFORE_[?997;1n_AFTER"]);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("a 350 ms late startup OSC 11 reply settles after handoff", async () => {
    const run = await launchSession({
      mode: "light",
      answersScheme: false,
      answersOsc11: true,
      firstProbeDelayMs: 350,
      extraEnv: { COLORFGBG: "15;0" },
    });
    expect(await until(run, () => /theme_update_settled light=true rgb=terminal/.test(trace(run)), 5_000)).toBe(true);
    expect(await until(run, () => run.pty.output().includes(FOCUS_ON), 5_000)).toBe(true);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("OSC 111 background reset uses BEL terminator", async () => {
    const run = await launchSession({
      settingsTheme: "xmas",
      themes: {
        "xmas.json": { type: "dark", background: "#0b3d0b", colors: { hint: "#FF0000" } },
      },
      mode: "dark",
      answersScheme: false,
      answersOsc11: true,
    });
    expect(run.pty.output()).toContain("\x1b]11;#0b3d0b\x1b\\");
    run.pty.write("/quit\r");
    expect(await run.pty.waitForExit(10_000)).toEqual({ code: 0, signal: null });
    expect(run.pty.output()).toContain("\x1b]111\x07");
    expect(run.pty.output()).not.toContain("\x1b]111\x1b\\");
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("notifying terminal stays silent without 1004h", async () => {
    const run = await launchSession({
      mode: "light",
      answersScheme: true,
      answersOsc11: true,
      replyText: "NOTIFY_OK",
    });
    expect(await waitPastCooldown(run)).toBe(true);
    expect(run.pty.output()).not.toContain(FOCUS_ON);

    const queriesBefore = run.terminal.osc11Queries;
    run.pty.write(FOCUS_IN);
    run.pty.write("ping\r");
    expect(await until(run, () => run.pty.output().includes("NOTIFY_OK"), 10_000)).toBe(true);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(queriesBefore);
    expect(run.pty.output()).not.toContain(FOCUS_ON);
    expect(run.pty.stderr()).toBe("");
  }, 40_000);

  test("non-answering terminal stops on bare DA1 without 1004h", async () => {
    const run = await launchSession({
      answersScheme: false,
      answersOsc11: false,
      extraEnv: { COLORFGBG: "0;15" },
    });
    expect(run.pty.output()).not.toContain(FOCUS_ON);

    const queriesBefore = run.terminal.osc11Queries;
    expect(await waitPastCooldown(run)).toBe(true);
    run.pty.write(FOCUS_IN);
    expect(await untilQuiet(run, 300)).toBe(true);
    expect(run.terminal.osc11Queries).toBe(queriesBefore);
    expect(run.pty.output()).not.toContain(FOCUS_ON);

    // Pin exit from a startup-pinned session (unknown terminal mode) re-probes once and closes on bare DA1 without timing out.
    const pinned = await launchSession({
      settingsTheme: "dark",
      answersScheme: false,
      answersOsc11: false,
      extraEnv: { COLORFGBG: "0;15" },
    });
    const traceBeforeUnpin = trace(pinned).length;
    const queriesBeforeUnpin = pinned.terminal.osc11Queries;
    pinned.pty.write("/theme fx\r");
    expect(await until(pinned, () => pinned.terminal.osc11Queries >= queriesBeforeUnpin + 1, 5_000)).toBe(true);
    expect(await until(pinned, () => trace(pinned).slice(traceBeforeUnpin).includes("theme_read_unanswered"), 5_000)).toBe(true);
    expect(await untilQuiet(pinned, 300)).toBe(true);
    expect(trace(pinned)).not.toContain("theme_query_timeout");
    expect(pinned.pty.output()).not.toContain(FOCUS_ON);
    expect(pinned.pty.stderr()).toBe("");
  }, 40_000);
});
