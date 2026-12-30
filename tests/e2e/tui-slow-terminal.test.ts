import { describe, expect, test } from "bun:test";
import {
  closeSync,
  constants,
  existsSync,
  mkdirSync,
  mkdtempSync,
  openSync,
  readFileSync,
  realpathSync,
  rmSync,
  writeFileSync,
  writeSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { NONBLOCKING_TTY, owesTerminal, requireTerminalScope } from "./busy-terminal";
import { waitForCondition } from "./fixtures/shared-helpers";
import { exitStatus } from "./resume-fill-harness";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  heldFakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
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

// Holds PTY master reads while forwarding stdin (via a FIFO for low-jitter key
// delivery), fills the slave PTY output buffer with spaces under O_NONBLOCK
// until EAGAIN on SIGUSR1, and resumes reads on SIGUSR2.
const BACKPRESSURE_RELAY = String.raw`
import errno, fcntl, os, pty, select, signal, subprocess, sys, termios, tty
folder, stderr_path, argv = sys.argv[1], sys.argv[2], sys.argv[3:]
fifo_path = os.path.join(folder, "cmd.fifo")
os.mkfifo(fifo_path)
fifo_fd = os.open(fifo_path, os.O_RDONLY | os.O_NONBLOCK)
master, slave = pty.openpty()
slave_fill = os.open(os.ttyname(slave), os.O_WRONLY | os.O_NONBLOCK)
def follow_size():
    fcntl.ioctl(master, termios.TIOCSWINSZ, fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8)))
follow_size()
err_fd = open(stderr_path, "wb", buffering=0)
fx = subprocess.Popen(argv, stdin=slave, stdout=slave, stderr=err_fd, start_new_session=True)
os.close(slave)
with open(os.path.join(folder, "fx.pid"), "w") as f: f.write(str(fx.pid))
with open(os.path.join(folder, "relay.pid.tmp"), "w") as f: f.write(str(os.getpid()))
os.replace(os.path.join(folder, "relay.pid.tmp"), os.path.join(folder, "relay.pid"))
wake_read, wake_write = os.pipe()
os.set_blocking(wake_write, False)
signal.set_wakeup_fd(wake_write)
state = {"hold": False, "ended": False, "filled": False}
def on_winch(*_):
    follow_size()
    try: os.kill(fx.pid, signal.SIGWINCH)
    except ProcessLookupError: pass
def on_usr1(*_):
    state["hold"] = True
    state["filled"] = False
def on_usr2(*_):
    state["hold"] = False
    state["filled"] = False
signal.signal(signal.SIGUSR1, on_usr1)
signal.signal(signal.SIGUSR2, on_usr2)
signal.signal(signal.SIGCHLD, lambda *_: state.update(ended=fx.poll() is not None))
signal.signal(signal.SIGWINCH, on_winch)
tty.setraw(0)
held_file = os.path.join(folder, "held")
chunk = b" " * 4096
while True:
    if state["ended"] or fx.poll() is not None:
        break
    if state["hold"] and not state["filled"]:
        total = 0
        while True:
            try:
                n = os.write(slave_fill, chunk)
                if n <= 0: break
                total += n
            except OSError as e:
                if e.errno in (errno.EAGAIN, errno.EWOULDBLOCK): break
                raise
        with open(held_file, "w") as hf: hf.write(str(total))
        state["filled"] = True
    reading = not state["hold"]
    if reading and os.path.exists(held_file): os.remove(held_file)
    ready, _, _ = select.select([0, wake_read, fifo_fd] + ([master] if reading else []), [], [], 0.05)
    if wake_read in ready:
        try: os.read(wake_read, 64)
        except OSError: pass
    if fifo_fd in ready:
        try: cmd_bytes = os.read(fifo_fd, 4096)
        except OSError: cmd_bytes = b""
        if cmd_bytes:
            os.write(master, cmd_bytes)
        else:
            os.close(fifo_fd)
            fifo_fd = os.open(fifo_path, os.O_RDONLY | os.O_NONBLOCK)
    if 0 in ready:
        keys = os.read(0, 4096)
        if keys: os.write(master, keys)
    if master in ready:
        try: out = os.read(master, 65536)
        except OSError: out = b""
        if not out: break
        view = memoryview(out)
        while view:
            view = view[os.write(1, view):]
status = fx.wait()
err_fd.close()
os.close(slave_fill)
os.close(fifo_fd)
os.set_blocking(master, False)
try:
    while os.read(master, 65536): pass
except OSError: pass
with open(os.path.join(folder, "exit.tmp"), "w") as f: f.write(str(status))
os.replace(os.path.join(folder, "exit.tmp"), os.path.join(folder, "exit"))
sys.exit(0)
`;

const BACKPRESSURE_SCOPES = "scroll,frame_commit,terminal,transcript";
const BACKPRESSURE_INVALIDATION_LINE = "retention invalidated materialized endpoint after projection change";

function paceMs(ms: number): Promise<void> {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function writeFifoNonBlocking(fifoPath: string, data: string, exitPath: string): Promise<boolean> {
  const tryWrite = (): "ok" | "retry" => {
    let fd: number;
    try {
      fd = openSync(fifoPath, constants.O_WRONLY | constants.O_NONBLOCK);
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "ENXIO") return "retry";
      throw err;
    }
    try {
      writeSync(fd, data);
      return "ok";
    } catch (err) {
      if ((err as NodeJS.ErrnoException).code === "EPIPE") return "retry";
      throw err;
    } finally {
      closeSync(fd);
    }
  };
  if (tryWrite() === "ok") return true;
  let wrote = false;
  await waitForCondition(
    () => {
      if (exitStatus(exitPath) !== undefined) return true;
      if (tryWrite() === "ok") {
        wrote = true;
        return true;
      }
      return false;
    },
    1_000,
    5,
  );
  if (wrote) return true;
  if (exitStatus(exitPath) !== undefined) return false;
  throw new Error(`fifo write returned no reader while waiting for ${exitPath}`);
}

function backpressureDepsAvailable(): boolean {
  return tmuxAvailable() && Bun.which("python3") !== null && Bun.which("perl") !== null;
}

function nextSeededUint(state: { value: number }): number {
  state.value = (Math.imul(state.value, 1664525) + 1013904223) >>> 0;
  return state.value;
}

function parseTransitionPlanRows(line: string): { source: number; target: number } | null {
  const src = line.match(/source_total_visual_rows=(\d+)/);
  const dst = line.match(/target_total_visual_rows=(\d+)/);
  if (src === null || dst === null) return null;
  return { source: Number(src[1]), target: Number(dst[1]) };
}

type BackpressureTrialOptions = {
  delayMs: number;
  headerLen: number;
  width: number;
  height: number;
  initialTheme: "dark" | "light";
  targetTheme: "dark" | "light";
  prefix: string;
  trigger: string;
  triggerRest: string;
  requireRebaseCheckWhenMissed: boolean;
};

type BackpressureTrialResult = {
  coalesced: boolean;
  shrink: boolean;
  geom: boolean;
  noRebase: boolean;
  docAppendAbsent: boolean;
  zeroByteWouldBlock: boolean;
  recovering: boolean;
  crashed: boolean;
  drained: boolean;
  sawDone: boolean;
  exitCode: number | undefined;
  stderr: string;
  tracePath: string;
  keepRoot: () => void;
  cleanup: () => void;
  planLine: string;
  frame2Segment: string;
  step5Segment: string;
};

async function runBackpressureShrinkTrial(opts: BackpressureTrialOptions): Promise<BackpressureTrialResult> {
  requireTerminalScope(BACKPRESSURE_SCOPES);
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-slow-term-bp-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const relayDir = join(root, "relay");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  mkdirSync(relayDir, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ model: FAKE_GATEWAY_MODEL, auto_upgrade: false, theme: opts.initialTheme }),
  );
  const tracePath = join(root, "trace.log");
  const stderrPath = join(root, "stderr.log");
  const exitPath = join(relayDir, "exit");
  const heldPath = join(relayDir, "held");
  const fifoPath = join(relayDir, "cmd.fifo");
  writeFileSync(tracePath, "");
  writeFileSync(stderrPath, "");

  const hold = heldFakeGatewayFinalText();
  const gateway = startDynamicFakeGateway(
    (body) => {
      if (!body.includes('"read_file"')) return fakeGatewayFinalText("Shrink probe");
      return hold.response;
    },
    { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 1_000_000, max_tokens: 8192 }] },
  );

  // Leave NO_COLOR unset so switching themes actually redraws ANSI-styled rows.
  const fxEnv: Record<string, string> = {
    HOME: home,
    PATH: "/usr/bin:/bin",
    TERM: "xterm-256color",
    COLORTERM: "truecolor",
    AI_GATEWAY_API_KEY: "fake-slow-terminal-bp-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_PERMISSION_MODE: "full-access",
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: BACKPRESSURE_SCOPES,
  };
  const python = Bun.which("python3")!;
  const perl = Bun.which("perl")!;
  const envArgs = Object.entries(fxEnv).map(([key, value]) => shellQuote(`${key}=${value}`)).join(" ");
  const cmd = `/usr/bin/env -i ${envArgs} ${shellQuote(python)} -c ${shellQuote(BACKPRESSURE_RELAY)} ${shellQuote(relayDir)} ${shellQuote(stderrPath)} ${shellQuote(perl)} -e ${shellQuote(NONBLOCKING_TTY)} ${shellQuote(FX_BIN)}`;
  const session = await TmuxSession.create({
    cmd,
    cwd: workspace,
    width: opts.width,
    height: opts.height,
    isolated: true,
    env: { HOME: home, FX_SOUND: "0", TERM: "xterm-256color" },
  });
  const trace = () => readFileSync(tracePath, "utf8");
  let keep = false;
  const cleanup = () => {
    if (!keep) rmSync(root, { recursive: true, force: true });
  };
  let relayPid: number | undefined;
  try {
    await session.waitForComposer(TIMEOUT);
    const relayPidPath = join(relayDir, "relay.pid");
    let parsedRelayPid = NaN;
    const hasRelay = await waitForCondition(
      () => {
        if (!existsSync(relayPidPath)) return false;
        parsedRelayPid = Number(readFileSync(relayPidPath, "utf8").trim());
        return Number.isInteger(parsedRelayPid) && parsedRelayPid > 0;
      },
      5_000,
      10,
    );
    if (!hasRelay || !Number.isInteger(parsedRelayPid) || parsedRelayPid <= 0) {
      throw new Error(`relay did not write a valid relay.pid; trace=${tracePath}`);
    }
    relayPid = parsedRelayPid;

    // A pipe-containing header without a leading `|` renders in the provisional
    // tail until the delimiter row `---|---` confirms it as a held table,
    // dropping those tail rows without invalidating the stable commit anchor.
    const marker = "HDRMARK";
    hold.send(`${opts.prefix}\n\n${"A".repeat(opts.headerLen)}${marker} | col\n`);
    await session.sendText("Show stream");
    const sawStable = await waitForCondition(
      () => trace().includes("transcript_transition_commit state=stable") && !owesTerminal(trace()),
      10_000,
      20,
    );
    if (!sawStable) throw new Error(`initial stable commit did not appear; trace=${tracePath}`);
    await session.waitForText(marker, 10_000);
    await waitForCondition(() => !owesTerminal(trace()), 5_000, 10);

    // Align right after a wire_frame write so an idle spinner beat does not
    // consume the WouldBlock before our two coalesced inputs arrive.
    const beforeWire = (trace().match(/\[frame_commit\] wire_frame /g) ?? []).length;
    await waitForCondition(
      () => (trace().match(/\[frame_commit\] wire_frame /g) ?? []).length > beforeWire && !owesTerminal(trace()),
      3_000,
      5,
    );

    const mark = trace().length;
    process.kill(relayPid, "SIGUSR1");
    await waitForCondition(() => existsSync(heldPath), 3_000, 2);

    // Pacing delay only: aligns the SSE delimiter row and slash-picker key in
    // the same render frame; trace events below prove whether they coalesced.
    hold.send("---|---\n");
    if (opts.delayMs > 0) await paceMs(opts.delayMs);
    await writeFifoNonBlocking(fifoPath, opts.trigger, exitPath);

    await waitForCondition(
      () => trace().slice(mark).includes("transcript_transition_commit state=recovering") || exitStatus(exitPath) !== undefined,
      3_000,
      10,
    );
    const frame2Segment = trace().slice(mark);
    const planLine = frame2Segment.split("\n").find((line) => line.includes("transcript_transition_plan")) ?? "";
    const commitLine = frame2Segment.split("\n").find((line) => line.includes("transcript_transition_commit state=recovering")) ?? "";
    const wireLine = frame2Segment.split("\n").find((line) => line.includes("[frame_commit] wire_frame ")) ?? "";
    const rows = parseTransitionPlanRows(planLine);
    const shrink =
      planLine.includes("source_state=stable") &&
      planLine.includes("source_compatible=false") &&
      rows !== null &&
      rows.source > rows.target;
    const geom = planLine.includes("footer_reservation_changed=true") && planLine.includes("geometry_rebase=true");
    const noRebase = planLine.includes("recovery_rebase=false");
    const finalizeAt = frame2Segment.indexOf("transcript_transition_finalize");
    const commitAt = frame2Segment.indexOf("transcript_transition_commit state=recovering");
    const betweenFinalizeAndCommit =
      finalizeAt !== -1 && commitAt > finalizeAt ? frame2Segment.slice(finalizeAt, commitAt) : frame2Segment;
    const docAppendAbsent = finalizeAt !== -1 && commitAt > finalizeAt && !betweenFinalizeAndCommit.includes("document_append_plan");
    const zeroByteWouldBlock =
      wireLine.includes("accepted_bytes=0") &&
      wireLine.includes("applied_scroll_rows=0") &&
      wireLine.includes("cleanup=none") &&
      wireLine.includes("err=WouldBlock");
    const recovering =
      commitLine.includes("state=recovering") &&
      commitLine.includes("recovery_rebase=false") &&
      commitLine.includes("append_committed=false") &&
      commitLine.includes("shadow_state=terminal_partial_write");
    const coalesced = shrink && geom && noRebase && docAppendAbsent && zeroByteWouldBlock && recovering;

    let step5Segment = "";
    if (coalesced || opts.requireRebaseCheckWhenMissed) {
      const step5Mark = trace().length;
      if (
        exitStatus(exitPath) === undefined &&
        (await writeFifoNonBlocking(fifoPath, `${opts.triggerRest} ${opts.targetTheme}\r`, exitPath))
      ) {
        await waitForCondition(
          () => trace().slice(step5Mark).includes("transcript_source_publication_rebased") || exitStatus(exitPath) !== undefined,
          5_000,
          15,
        );
      }
      step5Segment = trace().slice(step5Mark);
    }

    let exitCode = exitStatus(exitPath);
    let drained = false;
    let sawDone = false;
    if (exitCode === undefined) {
      try { process.kill(relayPid, "SIGUSR2"); } catch {}
      if (coalesced || opts.requireRebaseCheckWhenMissed) {
        drained = await waitForCondition(() => !owesTerminal(trace()) || exitStatus(exitPath) !== undefined, 5_000, 15);
        hold.release("x | y\n\nSTREAM_RECOVERED_DONE\n");
        if (exitStatus(exitPath) === undefined) {
          sawDone = await session.waitForText("STREAM_RECOVERED_DONE", 10_000).then(() => true, () => false);
        }
        exitCode = exitStatus(exitPath);
      }
    }
    const stderr = readFileSync(stderrPath, "utf8");
    const crashed = exitCode !== undefined || stderr.includes("panic");
    return {
      coalesced,
      shrink,
      geom,
      noRebase,
      docAppendAbsent,
      zeroByteWouldBlock,
      recovering,
      crashed,
      drained,
      sawDone,
      exitCode,
      stderr,
      tracePath,
      keepRoot: () => { keep = true; },
      cleanup,
      planLine,
      frame2Segment,
      step5Segment,
    };
  } finally {
    if (relayPid !== undefined) {
      try { process.kill(relayPid, "SIGUSR2"); } catch {}
    }
    hold.release("done");
    await session.kill();
    gateway.stop();
  }
}

describe("nonblocking terminal backpressure during shrink", () => {
  test.skipIf(!backpressureDepsAvailable())(
    "tail shrink coalesced with footer growth under zero-byte WouldBlock survives a theme rewrite",
    async () => {
      let lo = 0;
      let hi = 30;
      let delayMs = 8;
      let hit: BackpressureTrialResult | null = null;
      const maxAttempts = 25;
      for (let attempt = 0; attempt < maxAttempts; attempt += 1) {
        const result = await runBackpressureShrinkTrial({
          delayMs,
          headerLen: 250,
          width: 80,
          height: 24,
          initialTheme: "dark",
          targetTheme: "light",
          prefix: "kept prefix line",
          trigger: "/",
          triggerRest: "theme",
          requireRebaseCheckWhenMissed: false,
        });
        if (result.coalesced) {
          hit = result;
          break;
        }
        result.cleanup();
        if (result.geom && !result.shrink) {
          lo = delayMs;
          delayMs = (lo + hi) / 2;
        } else if (result.shrink && !result.geom) {
          hi = delayMs;
          delayMs = (lo + hi) / 2;
        }
        if (hi - lo < 0.5) {
          lo = 0;
          hi = 30;
          delayMs = 4 + (attempt % 12);
        }
      }
      if (hit === null) {
        throw new Error(`failed to coalesce tail shrink and footer growth within ${maxAttempts} attempts`);
      }
      const trial = hit;
      try {
        if (trial.crashed || trial.stderr !== "") {
          trial.keepRoot();
          throw new Error(
            `fx crashed during recovery rewrite (exit=${String(trial.exitCode)}, trace=${trial.tracePath}):\n${trial.stderr}`,
          );
        }
        expect(trial.shrink).toBe(true);
        expect(trial.geom).toBe(true);
        expect(trial.noRebase).toBe(true);
        expect(trial.docAppendAbsent).toBe(true);
        expect(trial.zeroByteWouldBlock).toBe(true);
        expect(trial.recovering).toBe(true);
        const rebaseAt = trial.step5Segment.indexOf("transcript_retention_rebase state=recovering");
        const publishedAt = trial.step5Segment.lastIndexOf("transcript_source_publication_rebased");
        if (rebaseAt === -1 || publishedAt === -1 || publishedAt < rebaseAt) {
          trial.keepRoot();
          throw new Error(`expected recovery retention rebase and publication; trace=${trial.tracePath}\n${trial.step5Segment}`);
        }
        const rebaseWindow = trial.step5Segment.slice(0, publishedAt);
        if (rebaseWindow.includes(BACKPRESSURE_INVALIDATION_LINE)) {
          trial.keepRoot();
          throw new Error(`unexpected stale materialized endpoint invalidation; trace=${trial.tracePath}\n${rebaseWindow}`);
        }
        expect(trial.drained).toBe(true);
        expect(trial.sawDone).toBe(true);
        expect(trial.stderr).toBe("");
      } finally {
        trial.cleanup();
      }
    },
    TIMEOUT * 6,
  );

  test.skipIf(!backpressureDepsAvailable())(
    "seeded shrink, backpressure, and theme rewrite timings never abort or keep a stale endpoint",
    async () => {
      const prng = { value: 20261229 };
      const widths = [72, 80, 96] as const;
      const heights = [22, 24, 28] as const;
      const triggers = [
        ["/", "theme"],
        ["/t", "heme"],
        ["/th", "eme"],
      ] as const;
      const delays = [0, 2, 4, 6, 7, 8, 9, 10, 11, 12, 14, 16, 20, 24] as const;
      for (let seed = 0; seed < 20; seed += 1) {
        const delayMs = delays[nextSeededUint(prng) % delays.length]!;
        const headerLen = 180 + (nextSeededUint(prng) % 140);
        const width = widths[nextSeededUint(prng) % widths.length]!;
        const height = heights[nextSeededUint(prng) % heights.length]!;
        const [trigger, triggerRest] = triggers[nextSeededUint(prng) % triggers.length]!;
        const darkToLight = seed % 2 === 0;
        const trial = await runBackpressureShrinkTrial({
          delayMs,
          headerLen,
          width,
          height,
          initialTheme: darkToLight ? "dark" : "light",
          targetTheme: darkToLight ? "light" : "dark",
          prefix: `kept seed ${seed}`,
          trigger,
          triggerRest,
          requireRebaseCheckWhenMissed: true,
        });
        try {
          if (trial.crashed || trial.stderr !== "") {
            trial.keepRoot();
            throw new Error(
              `seed=${seed} delayMs=${delayMs} coalesced=${trial.coalesced} crashed (exit=${String(trial.exitCode)}, trace=${trial.tracePath}):\n${trial.stderr}`,
            );
          }
          if (trial.coalesced) {
            const rebaseAt = trial.step5Segment.indexOf("transcript_retention_rebase state=recovering");
            const publishedAt = trial.step5Segment.lastIndexOf("transcript_source_publication_rebased");
            if (rebaseAt === -1 || publishedAt < rebaseAt) {
              trial.keepRoot();
              throw new Error(`seed=${seed} missed recovery rebase; trace=${trial.tracePath}`);
            }
            if (trial.step5Segment.slice(0, publishedAt).includes(BACKPRESSURE_INVALIDATION_LINE)) {
              trial.keepRoot();
              throw new Error(`seed=${seed} retained stale materialized endpoint; trace=${trial.tracePath}`);
            }
          }
        } finally {
          trial.cleanup();
        }
      }
    },
    TIMEOUT * 9,
  );
});
