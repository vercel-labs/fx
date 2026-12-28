import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

const TIMEOUT = 20_000;
const MARKER = "MARKER_ABOVE";
// Runs fx on a terminal that answers late (`fixtures/slowtty.py`).
const SLOWTTY = join(import.meta.dir, "fixtures", "slowtty.py");
// Later than fx used to wait for the launch cursor answer, and well within
// the time it waits now.
const ANSWER_DELAY_MS = 600;

function gatewayEnv(home: string, gateway: ReturnType<typeof startFakeGateway>) {
  return {
    HOME: home,
    AI_GATEWAY_API_KEY: "fake-tui-slow-terminal-key",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    NO_COLOR: "1",
  };
}

// The empty rows between the shell's marker line and the first row fx wrote.
function emptyRowsBelowMarker(scrollback: string): number {
  const rows = scrollback.split("\n");
  const marker = rows.findIndex((row) => row.includes(MARKER));
  if (marker < 0) throw new Error(`no ${MARKER} row in:\n${scrollback}`);
  let empty = 0;
  for (const row of rows.slice(marker + 1)) {
    if (row.trim() !== "") return empty;
    empty += 1;
  }
  return empty;
}

type SlowTerminal = {
  delayMs?: number;
  // Only the terminal's answers are late, in order; keys and pastes reach fx at once.
  answersOnly?: boolean;
  // The terminal never answers the cursor query, but answers every other query.
  dropCursorAnswers?: boolean;
  // Gets the line "answer" each time the terminal answers a cursor query, and "burst" when `burst` goes.
  log?: string;
  // Bytes, as hex, the terminal sends in one write with its answers to fx's
  // launch queries, held until it answers the device attributes query.
  burst?: string;
  // Once fx wrote the bytes `typeAfter[0]` (hex), the terminal sends the bytes `typeAfter[1]` (hex), on their own.
  typeAfter?: [string, string];
};

// The shell prints the marker, then starts fx through the slow terminal.
function slowLaunch(args: string, terminal: SlowTerminal = {}): string {
  const options = [
    `--delay-ms ${terminal.delayMs ?? ANSWER_DELAY_MS}`,
    ...(terminal.answersOnly ? ["--answers-only"] : []),
    ...(terminal.dropCursorAnswers ? ["--drop-cursor-answers"] : []),
    ...(terminal.burst ? [`--burst ${terminal.burst}`] : []),
    ...(terminal.typeAfter ? [`--type-after ${terminal.typeAfter[0]} ${terminal.typeAfter[1]}`] : []),
    ...(terminal.log ? [`--log ${shellQuote(terminal.log)}`] : []),
  ].join(" ");
  const launch = `printf '${MARKER}\\n'; exec python3 ${shellQuote(SLOWTTY)} ${options} -- ${shellQuote(FX_BIN)}${args}`;
  return `/bin/sh -c ${shellQuote(launch)}`;
}

// How often `cursorAnswered` reads the terminal's log.
const ANSWER_POLL_MS = 25;

// Resolves once the terminal answered fx's cursor query: it has then read
// every byte fx wrote before the query, and fx waits for that late answer.
// It waits on the log's state, as `waitForPane` waits on the pane: it reads
// the log every `ANSWER_POLL_MS` until `timeoutMs`, then fails with the log
// and the pane. It does not wait on the folder's change events: Bun can
// report the log's creation and not the write right after it, so a check
// that ran between the two never ran again. The poll sees the answer within
// `ANSWER_POLL_MS` of its write, and the terminal holds it for 600 or 900 ms
// (`SlowTerminal.delayMs`) before fx reads it, so the keys and the paste a
// test sends right after this still reach fx while it waits.
async function cursorAnswered(log: string, session: TmuxSession, timeoutMs = TIMEOUT): Promise<void> {
  const answered = () => existsSync(log) && readFileSync(log, "utf8").includes("answer");
  const deadline = Date.now() + timeoutMs;
  while (!answered()) {
    if (Date.now() >= deadline) {
      const text = existsSync(log) ? readFileSync(log, "utf8") : "(no log file)";
      throw new Error(`the terminal did not answer fx's cursor query within ${timeoutMs} ms\nlog:\n${text}\npane:\n${await session.capturePane()}`);
    }
    await Bun.sleep(ANSWER_POLL_MS);
  }
}

// The text of each prompt fx sent, in order.
function promptsSent(gateway: ReturnType<typeof startFakeGateway>): string[] {
  return gateway.requests.map((request) => {
    const body = JSON.parse(request.body);
    const user = [...body.prompt].reverse().find((message: { role: string }) => message.role === "user");
    const parts = Array.isArray(user.content) ? user.content : [{ text: user.content }];
    return parts.filter((part: { text?: unknown }) => typeof part.text === "string").map((part: { text: string }) => part.text).join("");
  });
}

function hexBytes(text: string): string[] {
  return [...Buffer.from(text, "utf8")].map((byte) => byte.toString(16).padStart(2, "0"));
}

const PASTE_SUFFIX_DROPPED = "Input that arrived right after the paste was ignored.";

/** Fails unless `text` shows on the pane's last row, the status line, and on no row above it, where the transcript is. */
function expectOnStatusLineOnly(pane: string, text: string): void {
  const rows = pane.trimEnd().split("\n");
  expect(rows.at(-1) ?? "").toContain(text);
  expect(rows.slice(0, -1).join("\n")).not.toContain(text);
}

// Starts fx on a terminal that sends `burst`, a paste a person made while fx
// started, in one write with its answers to fx's launch queries, so fx's theme
// probe reads them together. Returns once that write went: the terminal logs
// it right after the answer, so the log's content is read, not its change
// events, which can run two writes into one.
async function launchWithBurst(root: string, gateway: ReturnType<typeof startFakeGateway>, burst: string, typeAfter?: [string, string]) {
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const stderrPath = join(root, "stderr.log");
  const log = join(root, "terminal.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(stderrPath, "");
  const session = await TmuxSession.create({
    cmd: slowLaunch("", { delayMs: 0, burst: hexBytes(burst).join(""), typeAfter: typeAfter && [hexBytes(typeAfter[0]).join(""), hexBytes(typeAfter[1]).join("")], log }),
    cwd: workspace,
    env: gatewayEnv(home, gateway),
    stderrPath,
    width: 100,
    height: 40,
    startupWaitMs: 0,
  });
  const sent = await waitForCondition(() => existsSync(log) && readFileSync(log, "utf8").includes("burst"), TIMEOUT);
  if (!sent) {
    const pane = await session.capturePane();
    await session.kill();
    throw new Error(`the terminal never sent its burst; log: ${existsSync(log) ? readFileSync(log, "utf8") : "none"}\n${pane}`);
  }
  return { session, stderrPath };
}

describe("a terminal that answers fx's launch cursor query late", () => {
  test.skipIf(!tmuxAvailable())(
    "a fresh launch starts right below the shell's text, with no empty rows",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-launch-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: slowLaunch(""),
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath,
          width: 100,
          height: 40,
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText("Run /help for commands", TIMEOUT);
        expect(emptyRowsBelowMarker(await session.captureFullScrollback())).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "the first frame draws before a 600 ms delayed terminal reply arrives, then corrects the layout when the answer lands",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-no-wait-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        const started = Date.now();
        session = await TmuxSession.create({
          cmd: slowLaunch("", { delayMs: ANSWER_DELAY_MS }),
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath,
          width: 100,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForText("Run /help for commands", TIMEOUT);
        const firstFrameMs = Date.now() - started;
        expect(firstFrameMs).toBeLessThan(ANSWER_DELAY_MS);
        const deadline = Date.now() + TIMEOUT;
        let emptyRows = emptyRowsBelowMarker(await session.captureFullScrollback());
        while (emptyRows !== 0 && Date.now() < deadline) {
          await Bun.sleep(25);
          emptyRows = emptyRowsBelowMarker(await session.captureFullScrollback());
        }
        expect(emptyRows).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a resume starts right below the shell's text, with no empty rows",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-resume-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const answer = "SLOW_TERMINAL_SAVED_ANSWER";
      const askGateway = startFakeGateway([fakeGatewayFinalText(answer)]);
      const resumeGateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        const ask = await runFx(["ask", "--json", "--auto", "Save this session."], {
          cwd: workspace,
          env: gatewayEnv(home, askGateway),
          timeoutMs: TIMEOUT,
        });
        expect(ask.code).toBe(0);

        session = await TmuxSession.create({
          cmd: slowLaunch(" --resume last"),
          cwd: workspace,
          env: gatewayEnv(home, resumeGateway),
          stderrPath,
          width: 100,
          height: 40,
        });
        await session.waitForComposer(TIMEOUT);
        await session.waitForText(answer, TIMEOUT);
        expect(emptyRowsBelowMarker(await session.captureFullScrollback())).toBe(0);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        askGateway.stop();
        resumeGateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "a multi-line paste while fx waits for the answer arrives as one prompt",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-paste-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const log = join(root, "terminal.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([fakeGatewayFinalText("PASTE_ONE_PROMPT"), fakeGatewayFinalText("PASTE_SECOND_PROMPT")]);
      let session: TmuxSession | null = null;
      try {
        session = await TmuxSession.create({
          cmd: slowLaunch("", { log }),
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath,
          width: 100,
          height: 40,
          startupWaitMs: 0,
        });
        // The terminal pastes as the person asks while fx waits: bracketed
        // only if fx turned bracketed paste on before its query.
        await cursorAnswered(log, session);
        await session.pasteText("pre L1\nL2 post");
        await session.waitForPane((pane) => pane.includes("L2 post"), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("PASTE_ONE_PROMPT", TIMEOUT);
        const prompts = promptsSent(gateway);
        expect(prompts[0]!.slice(0, "pre L1\nL2 post".length)).toBe("pre L1\nL2 post");
        expect(prompts).toHaveLength(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  // A terminal answers its queries in order, so once it answered the theme probe's device attributes fence, which fx
  // sends after its cursor query, the cursor answer can no longer come (`tests/tla/flow_ledger/FlowLedger.tla`
  // WaitEndsAtFence). fx used to wait for it until cursor_reply_deadline_ms, a second on every launch.
  test.skipIf(!tmuxAvailable())(
    "a terminal that never answers the cursor query starts fx at the theme probe's fence",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-no-cursor-")));
      const gateway = startFakeGateway([fakeGatewayFinalText("NO_CURSOR_ANSWER")]);
      let session: TmuxSession | null = null;
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const tracePath = join(root, "trace.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace);
        writeFileSync(stderrPath, "");
        session = await TmuxSession.create({
          cmd: slowLaunch("", { delayMs: 0, dropCursorAnswers: true }),
          cwd: workspace,
          env: { ...gatewayEnv(home, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "render" },
          stderrPath,
          width: 100,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForText("Run /help", TIMEOUT);
        const sawFence = await waitForCondition(
          () => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("launch_cursor_unknown reason=fence_first"),
          TIMEOUT,
        );
        expect(sawFence).toBe(true);
        const trace = readFileSync(tracePath, "utf8");
        expect(trace).toContain("launch_cursor_unknown reason=fence_first");
        expect(trace).not.toContain("reason=no_answer");
        await session.sendLiteralText("hello");
        await session.sendKeys("Enter");
        await session.waitForText("NO_CURSOR_ANSWER", TIMEOUT);
        expect(promptsSent(gateway)[0]!.startsWith("hello")).toBe(true);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "keys typed right after a paste while fx waits for the answer arrive",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-after-paste-")));
      const home = join(root, "home");
      const workspace = join(root, "workspace");
      const stderrPath = join(root, "stderr.log");
      const log = join(root, "terminal.log");
      mkdirSync(join(home, ".fx"), { recursive: true });
      mkdirSync(workspace);
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([fakeGatewayFinalText("AFTER_PASTE_ANSWER")]);
      let session: TmuxSession | null = null;
      try {
        // Only the answer is late, so the keys and the paste reach fx while it waits.
        session = await TmuxSession.create({
          cmd: slowLaunch("", { delayMs: 900, answersOnly: true, log }),
          cwd: workspace,
          env: gatewayEnv(home, gateway),
          stderrPath,
          width: 100,
          height: 40,
          startupWaitMs: 0,
        });
        await cursorAnswered(log, session);
        await session.sendLiteralText("hello");
        // A bracketed paste, as the terminal sends it with bracketed paste on.
        await session.sendHexBytes(hexBytes("\x1b[200~PASTE-A line\rPASTE-B line\x1b[201~"));
        await session.sendLiteralText("world");
        await session.waitForPane((pane) => pane.includes("lineworld"), TIMEOUT);
        await session.sendKeys("Enter");
        await session.waitForText("AFTER_PASTE_ANSWER", TIMEOUT);
        const pane = await session.capturePane();
        expect(pane).not.toContain("Input that arrived right after the paste was ignored.");
        const prompts = promptsSent(gateway);
        expect(prompts[0]!.slice(0, "helloPASTE-A line\nPASTE-B lineworld".length)).toBe("helloPASTE-A line\nPASTE-B lineworld");
        expect(prompts).toHaveLength(1);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  // "Input that arrived right after the paste was ignored." must not show when the person typed nothing more.
  // A terminal can write a paste and its answer to fx's color scheme
  // query in one write, so the report follows the paste's end marker in the same read. fx still drops it, as every
  // byte after an end marker in that read, but a terminal report is no input the person typed, so only the trace
  // says so, and names it a terminal report.
  test.skipIf(!tmuxAvailable())(
    "a paste in the same write as the terminal's color scheme report keeps the paste and shows no notice",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-paste-report-")));
      const gateway = startFakeGateway([fakeGatewayFinalText("PASTE_REPORT_ANSWER")]);
      let session: TmuxSession | null = null;
      try {
        const home = join(root, "home");
        const workspace = join(root, "workspace");
        const stderrPath = join(root, "stderr.log");
        const tracePath = join(root, "trace.log");
        mkdirSync(join(home, ".fx"), { recursive: true });
        mkdirSync(workspace);
        writeFileSync(stderrPath, "");
        const url = "https://example.com/tinyNeDO/";
        session = await TmuxSession.create({
          cmd: slowLaunch("", {
            delayMs: 0,
            typeAfter: [hexBytes("\x1b[?996n").join(""), hexBytes(`\x1b[200~${url}\x1b[201~\x1b[?997;1n`).join("")],
          }),
          cwd: workspace,
          env: { ...gatewayEnv(home, gateway), FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input" },
          stderrPath,
          width: 100,
          height: 40,
          startupWaitMs: 0,
        });
        await session.waitForPane((p) => p.includes(url), TIMEOUT);
        const dropped = await waitForCondition(() => existsSync(tracePath) && readFileSync(tracePath, "utf8").includes("paste suffix dropped"), TIMEOUT);
        expect(dropped).toBe(true);
        expect(readFileSync(tracePath, "utf8")).toContain("terminal_reports=1 report_bytes=9 other_bytes=0");
        const pane = await session.waitForStableScrollback(() => true, TIMEOUT, 300);
        expect(pane).not.toContain(PASTE_SUFFIX_DROPPED);
        await session.sendKeys("Enter");
        await session.waitForText("PASTE_REPORT_ANSWER", TIMEOUT);
        expect(promptsSent(gateway)[0]!.slice(0, url.length)).toBe(url);
        expect(readFileSync(stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  test.skipIf(!tmuxAvailable())(
    "keys typed after a paste that came in one burst with the terminal's answers arrive",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-burst-paste-")));
      const gateway = startFakeGateway([fakeGatewayFinalText("BURST_PASTE_ANSWER")]);
      let session: TmuxSession | null = null;
      try {
        // Typed once fx asks for the color scheme, right after its theme probe read the burst, while fx still starts:
        // a delivery of its own, not part of the paste's, which waits in the terminal for the input loop.
        const launched = await launchWithBurst(root, gateway, "\x1b[200~PASTE_A\x1b[201~", ["\x1b[?996n", "world"]);
        session = launched.session;
        const pane = await session.waitForPane((p) => p.includes("PASTE_Aworld") || p.includes(PASTE_SUFFIX_DROPPED), TIMEOUT);
        expect(pane).not.toContain(PASTE_SUFFIX_DROPPED);
        await session.sendKeys("Enter");
        await session.waitForText("BURST_PASTE_ANSWER", TIMEOUT);
        expect(promptsSent(gateway)[0]!.slice(0, "PASTE_Aworld".length)).toBe("PASTE_Aworld");
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );

  // A paste made while fx starts, then the terminal's answers to fx's launch queries, in one write. A 600-byte paste
  // fits the background probe's buffer, so the probe takes its answers out. A 6000-byte paste fills the probe's
  // buffer and the launch hold, so the input loop reads the answers right after the paste's end: the terminal owed
  // them, so they are no input the paste guard ignored.
  for (const size of [600, 6000]) {
    test.skipIf(!tmuxAvailable())(
      `a ${size}-byte paste that came in one burst with the terminal's answers shows no notice, and keys typed after it arrive`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-long-burst-paste-")));
        const gateway = startFakeGateway([fakeGatewayFinalText("LONG_BURST_PASTE_ANSWER")]);
        const body = "p".repeat(size);
        let session: TmuxSession | null = null;
        try {
          const launched = await launchWithBurst(root, gateway, `\x1b[200~${body}\x1b[201~`);
          session = launched.session;
          // The paste and a notice would show in the same frame, once the paste's delivery settles.
          const pane = await session.waitForPane((p) => p.includes("pppppppppp") || p.includes("[Pasted text") || p.includes(PASTE_SUFFIX_DROPPED), TIMEOUT);
          expect(pane).not.toContain(PASTE_SUFFIX_DROPPED);
          await session.sendLiteralText("world");
          await session.waitForPane((p) => p.includes("world"), TIMEOUT);
          await session.sendKeys("Enter");
          await session.waitForText("LONG_BURST_PASTE_ANSWER", TIMEOUT);
          expect(await session.capturePane()).not.toContain(PASTE_SUFFIX_DROPPED);
          const prompts = promptsSent(gateway);
          expect(prompts).toHaveLength(1);
          expect(prompts[0]!.slice(0, size + "world".length)).toBe(`${body}world`);
          expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT * 2,
    );
  }

  // A clipboard pasted while fx starts holds a paste end, then bytes shaped like one of the
  // terminal's launch answers, then Enter. Only the terminal's reads end a delivery, so the Enter stays part of the
  // paste's write, which the paste guard drops, and nothing is sent.
  for (const [forged, bytes] of [
    ["cursor answer", "\x1b[5;1R\x1b[5;2R"],
    ["background reply", "\x1b]11;rgb:0000/0000/0000\x1b\\"],
    ["device attributes fence", "\x1b[?62;22c"],
  ] as const) {
    test.skipIf(!tmuxAvailable())(
      `a paste that holds its end, a forged ${forged}, and Enter in one write sends nothing`,
      async () => {
        const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-forged-reply-")));
        const gateway = startFakeGateway([]);
        let session: TmuxSession | null = null;
        try {
          const launched = await launchWithBurst(root, gateway, `\x1b[200~SAFE\x1b[201~${bytes}EVIL\r\x1b[201~`);
          session = launched.session;
          // The notice comes as the paste's delivery settles, after the Enter was handled.
          const pane = await session.waitForPane((p) => p.includes(PASTE_SUFFIX_DROPPED), TIMEOUT);
          expect(pane).toMatch(/┃ SAFE\s*$/m);
          expectOnStatusLineOnly(pane, PASTE_SUFFIX_DROPPED);
          expect(pane).not.toContain("EVIL");
          expect(promptsSent(gateway)).toEqual([]);
          expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
        } finally {
          if (session) await session.kill();
          gateway.stop();
          rmSync(root, { recursive: true, force: true });
        }
      },
      TIMEOUT * 2,
    );
  }

  test.skipIf(!tmuxAvailable())(
    "bytes in the same write as a paste's end are still dropped when the paste came in one burst with the terminal's answers",
    async () => {
      const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-terminal-burst-suffix-")));
      const gateway = startFakeGateway([]);
      let session: TmuxSession | null = null;
      try {
        const launched = await launchWithBurst(root, gateway, "\x1b[200~SAFE\x1b[201~EVIL");
        session = launched.session;
        const pane = await session.waitForPane((p) => p.includes(PASTE_SUFFIX_DROPPED), TIMEOUT);
        expect(pane).toMatch(/┃ SAFE\s*$/m);
        expectOnStatusLineOnly(pane, PASTE_SUFFIX_DROPPED);
        expect(pane).not.toContain("SAFEEVIL");
        expect(readFileSync(launched.stderrPath, "utf8")).toBe("");
      } finally {
        if (session) await session.kill();
        gateway.stop();
        rmSync(root, { recursive: true, force: true });
      }
    },
    TIMEOUT * 2,
  );
});
