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
import {
  FAKE_GATEWAY_MODEL,
  type FakeGatewayResponse,
  fakeGatewayToolCall,
  heldFakeGatewayFinalText,
  startFakeGateway,
} from "./tmux-helpers";

const OSC11_QUERY = "\x1b]11;?\x1b\\";
const DA1_QUERY = "\x1b[c";
const SCHEME_QUERY = "\x1b[?996n";
const CPR_QUERY = "\x1b[6n";
/// Every query the terminal answers.
const QUERIES = [OSC11_QUERY, DA1_QUERY, SCHEME_QUERY, CPR_QUERY];
const LIGHT_REPLY = "\x1b]11;rgb:ffff/ffff/ffff\x1b\\";
const DARK_REPLY = "\x1b]11;rgb:0000/0000/0000\x1b\\";
const LIGHT_REPORT = "\x1b[?997;2n";
const DARK_REPORT = "\x1b[?997;1n";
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
  dark = false;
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
      const report = this.dark ? DARK_REPORT : LIGHT_REPORT;
      const reply = this.dark ? DARK_REPLY : LIGHT_REPLY;
      if (query === OSC11_QUERY) {
        const first = this.reportFirstFrom !== null && at >= this.reportFirstFrom && !this.reportedFirst;
        if (first) this.reportedFirst = true;
        this.pty.write((first ? report : "") + reply);
      } else if (query === DA1_QUERY) {
        this.pty.write(DA1_REPLY);
      } else if (query === SCHEME_QUERY) {
        if (this.reportFirstFrom === null) this.pty.write(report);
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

async function disposeRun(run: Run): Promise<void> {
  const idx = runs.indexOf(run);
  if (idx >= 0) runs.splice(idx, 1);
  await run.pty.dispose();
  run.gateway.stop();
  cleanupIsolatedTestHome(run.home);
}

afterEach(async () => {
  for (const run of runs.splice(0)) await disposeRun(run);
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

type LaunchOpts = {
  theme?: string;
  responses?: FakeGatewayResponse[];
  dark?: boolean;
  setup?: (home: string) => void;
  env?: Record<string, string>;
};

async function launchPinned(opts: LaunchOpts = {}): Promise<Run> {
  const home = createIsolatedTestHome();
  mkdirSync(join(home, ".fx"), { recursive: true });
  writeSettings(home, opts.theme ?? "off");
  opts.setup?.(home);
  const ptyDir = join(home, "pty");
  mkdirSync(ptyDir, { recursive: true });
  const tracePath = join(home, "trace.log");
  const gateway = startFakeGateway(opts.responses ?? []);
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
      ...opts.env,
    },
  });
  const terminal = new LightTerminal(pty);
  terminal.dark = opts.dark ?? false;
  const run = { pty, terminal, home, tracePath, gateway };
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

type HeldReply = ReturnType<typeof heldFakeGatewayFinalText>;

async function runPairedThemeTurn(
  tokens: string[],
  drive: (run: Run, held: HeldReply, flip: (dark: boolean) => Promise<void>) => Promise<void>,
): Promise<void> {
  const held = heldFakeGatewayFinalText();
  const rich = { fg: "#123", bg: "#def", bold: true, italic: true };
  const mkTheme = (type: string, slot: unknown, add: string, rem: string) =>
    JSON.stringify({
      type,
      colors: {
        statusline: slot,
        inline_code: slot,
        task_completed: slot,
        diff_added_marker: add,
        diff_removed_marker: rem,
      },
    });
  let run: Run | undefined;
  try {
    run = await launchPinned({
      theme: "pair-dark",
      dark: true,
      env: { FX_PERMISSION_MODE: "yolo" },
      setup: (home) => {
        const dir = join(home, ".fx", "themes");
        mkdirSync(dir, { recursive: true });
        writeFileSync(join(home, "note.txt"), "DIFF_OLD_1\n");
        writeFileSync(join(dir, "pair-dark.json"), mkTheme("dark", "#eee", "#0a0", "#a00"));
        writeFileSync(join(dir, "pair-light.json"), mkTheme("light", rich, "#060", "#600"));
      },
      responses: [
        fakeGatewayToolCall("call-edit-1", "write_file", { path: "note.txt", content: "DIFF_NEW_1\n" }),
        held.response,
      ],
    });
    const active = run;
    const flip = async (dark: boolean) => {
      const offset = trace(active).length;
      active.terminal.dark = dark;
      active.pty.write(dark ? DARK_REPORT : LIGHT_REPORT);
      const settled = `theme_update_settled light=${!dark}`;
      expect(await until(active, () => trace(active).slice(offset).includes(settled), 6_000)).toBe(true);
    };
    active.pty.write("go\r");
    const wroteFile = () => readFileSync(join(active.home, "note.txt"), "utf8") === "DIFF_NEW_1\n";
    expect(await until(active, wroteFile, 10_000)).toBe(true);
    await drive(active, held, flip);
    expect(await untilQuiet(active, 300)).toBe(true);
    active.pty.write("/exit\r");
    expect((await active.pty.waitForExit(10_000))?.code).toBe(0);
    expect(active.pty.stderr()).toBe("");

    const raw = active.pty.output();
    const plain = raw.replace(/\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)/g, "");
    const log = trace(active);
    for (const token of tokens) expect(plain).toContain(token);
    for (const line of log.split("\n")) {
      expect(line).not.toContain("sync=none");
      if (/event=theme\.(activate|snapshot\.read|styles\.publish|styles\.read)\b/.test(line)) {
        expect(line).toContain(" v=1 ");
        expect(line).toContain(" sync=mutex ");
      }
    }
    const required = [
      /event=theme\.activate\b[^\n]*light=true/,
      /event=theme\.activate\b[^\n]*light=false/,
      /event=theme\.styles\.publish\b/,
      /event=theme\.styles\.read\b/,
    ];
    for (const pattern of required) expect(log).toMatch(pattern);
    const readGens = new Set(
      [...log.matchAll(/event=theme\.snapshot\.read\b[^\n]*\bgen=(\d+)/g)].map((m) => m[1]),
    );
    expect(readGens.size).toBeGreaterThanOrEqual(2);
    expect(raw).not.toMatch(/\x1b\[[0-9;?]*\x1b/);
    expect(log).not.toMatch(/theme_transcript_retint_failed|applied_themes_left/);
    expectEachQueryTakenOnce(active);
  } catch (err) {
    if (run) console.error("tracePath:", run.tracePath);
    throw err;
  } finally {
    held.dispose();
    if (run) await disposeRun(run);
  }
}

describe("live theme flips during streaming", () => {
  test("streams markdown and diff cleanly across live theme flips", async () => {
    const tokens = [
      "CHUNK1_START", "alpha", "done_item", "CHUNK2_MID", "link_code",
      "Wrote note.txt +1/-1", "-FENCE_OLD_2", "+FENCE_NEW_2", "CHUNK3_END",
    ];
    await runPairedThemeTurn(tokens, async (run, held, flip) => {
      held.send("CHUNK1_START `alpha` \n- [x] done_item\n");
      expect(await until(run, () => run.pty.output().includes("CHUNK1_START"), 6_000)).toBe(true);
      await flip(false);
      expect(trace(run)).toContain("theme_variant_swapped from=pair-dark to=pair-light");
      held.send("CHUNK2_MID [`link_code`](https://example.com)\n```diff\n-FENCE_OLD_2\n+FENCE_NEW_2\n```\n");
      expect(await until(run, () => run.pty.output().includes("CHUNK2_MID"), 6_000)).toBe(true);
      for (const dark of [true, false, true]) await flip(dark);
      held.release("CHUNK3_END\n");
      expect(await until(run, () => run.pty.output().includes("CHUNK3_END"), 6_000)).toBe(true);
    });
  }, 40_000);

  const isNightly = process.env.GITHUB_EVENT_NAME === "schedule" || process.env.GITHUB_WORKFLOW === "Nightly";

  test("fuzzes seeded chunk splits and live theme flip order cleanly", async () => {
    const body = "FZ_HEAD `code_tok` **bold_tok**\n- [x] task_tok\n" +
      "[`link_tok`](https://example.com)\n```diff\n-FZ_OLD\n+FZ_NEW\n```\n";
    const tokens = [
      "FZ_HEAD", "code_tok", "bold_tok", "task_tok", "link_tok",
      "Wrote note.txt +1/-1", "-FZ_OLD", "+FZ_NEW", "FZ_TAIL",
    ];
    const allSeeds = [
      0x5f3759df, 0x7c19dcc6, 0x6b46c871, 0x1560f19f, 0xe5bda74b, 0x89e5f475, 0x4d7bc5ae, 0x07bb057b, 0x77898d4a, 0x125c5675,
      0x6052eefe, 0x9f916027, 0x20377a19, 0xf29cebfc, 0xf1794393, 0x57afd3cd, 0xd0162f54, 0x47fe8dfe, 0xc58c0aba, 0xe01463e9,
      0x1fc1c7ea, 0xde81b40b, 0x51341d9a, 0x51d10e97, 0x0dd35120, 0xf6f9a2e3, 0x62556957, 0x04064138, 0x0ab4d350, 0x6f8753f3,
      0xf7ea9b4e, 0xe5169ea4, 0x377f9433, 0x3001fd8f, 0x154006ed, 0xc862d4d6, 0xa610f233, 0xb65b415b, 0x9c5b0f58, 0x50974f23,
      0x88eebb81, 0xe4287cd2, 0xbf135eec, 0x64cde717, 0xd7c2a5b5, 0xdd07c774, 0xcfda401c, 0xda6ae5f9, 0xd9b017a3, 0x4dcd675e,
      0x2c42d318, 0xe0744c12, 0x72ff39f8, 0xfbf8c8cb, 0xfdd48303, 0x28183625, 0x9775e425, 0x724f9e76, 0xc2af4013, 0x6ba0750f,
    ] as const;
    for (const initialSeed of isNightly ? allSeeds : allSeeds.slice(0, 20)) {
      let seed = initialSeed >>> 0;
      const hex = seed.toString(16).padStart(8, "0");
      const next = () => {
        seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
        return seed;
      };
      const chunks: string[] = [];
      for (let pos = 0; pos < body.length; ) {
        const len = (next() % 11) + 1;
        chunks.push(body.slice(pos, pos + len));
        pos += len;
      }
      const steps: string[] = [];
      try {
        await runPairedThemeTurn(tokens, async (run, held, flip) => {
          let flips = 0;
          let idx = 0;
          while (idx < chunks.length) {
            if (flips < 6 && (next() % 4) === 0) {
              const dark = !run.terminal.dark;
              steps.push(`flip:${dark ? "dark" : "light"}`);
              await flip(dark);
              flips += 1;
            } else {
              const chunk = chunks[idx++]!;
              steps.push(`chunk:${chunk}`);
              held.send(chunk);
            }
          }
          while (flips < 2) {
            const dark = !run.terminal.dark;
            steps.push(`flip:${dark ? "dark" : "light"}`);
            await flip(dark);
            flips += 1;
          }
          held.release("FZ_TAIL\n");
          expect(await until(run, () => run.pty.output().includes("FZ_TAIL"), 6_000)).toBe(true);
        });
      } catch (err) {
        throw new Error(
          `seed=0x${hex} steps=${JSON.stringify(steps)}\n${err instanceof Error ? err.message : String(err)}`,
          { cause: err },
        );
      }
    }
  }, isNightly ? 300_000 : 120_000);
});
