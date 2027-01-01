import { afterEach, describe, expect, test } from "bun:test";
import { type FSWatcher, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, watch, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  startFakeGateway,
} from "./tmux-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { withoutEscapes as visibleText } from "./fixtures/shared-helpers";

// fx runs on its own pty and this test is the terminal: it answers fx's
// queries and writes terminal replies into fx's input as a terminal does.
// Inside tmux fx asks `CSI 6 n`, not `CSI ? 6 n`, so these run outside it.

const TIMEOUT = 60_000;
const MARKER = "zq9";
const BIN = process.env.FX_TEST_BIN ?? FX_BIN;

let root: string | null = null;
let gateway: ReturnType<typeof startFakeGateway> | null = null;
let ptyFx: ReturnType<typeof Bun.spawn> | null = null;
let ptyOutput = "";
let tracePath = "";
let traceWatcher: FSWatcher | null = null;
// Each wait parks here until fx writes output, sends a request, or writes
// its trace.
let waiters: Array<() => void> = [];

function wake(): void {
  const ready = waiters;
  waiters = [];
  for (const waiter of ready) waiter();
}

afterEach(async () => {
  ptyFx?.kill();
  await ptyFx?.exited;
  ptyFx = null;
  traceWatcher?.close();
  traceWatcher = null;
  // A test's output and trace must not show in the next test's failure.
  ptyOutput = "";
  tracePath = "";
  gateway?.stop();
  gateway = null;
  if (root) rmSync(root, { recursive: true, force: true });
  root = null;
});

test("visibleText leaves no byte of ESC 7, ESC ( B, or a CSI with an intermediate byte", () => {
  expect(visibleText("pa01\x1b7pa02\x1b(Bpa03\x1b[2 qpa04")).toBe("pa01pa02pa03pa04");
});

// A trace line with no fx output after it must still wake a wait on macOS.
test("waitFor sees a change that no event announces", async () => {
  let ready = false;
  const waiting = waitFor(() => ready, "an unannounced change", new Promise<never>(() => {}));
  ready = true;
  await waiting;
}, 5_000);

// Without a deadline of its own, a missed change would hang until the test's
// timeout and name nothing.
test("waitFor gives up at its deadline and names what it waited for and the end of fx's output", async () => {
  ptyOutput = `${"x".repeat(2100)}\x1b[?25lend`;
  try {
    const failure = await waitFor(() => false, "a change that never comes", new Promise<never>(() => {}), 50).then(
      () => null,
      (error: Error) => error,
    );
    const lines = failure?.message.split("\n") ?? [];
    expect(lines).toEqual([
      "waited 50 ms for a change that never comes; fx wrote 2109 bytes",
      `last 2000 bytes of output: ${JSON.stringify(`${"x".repeat(1991)}\x1b[?25lend`)}`,
      `last 2000 bytes of the trace: ""`,
    ]);
    expect(lines.join("")).not.toMatch(/[\x00-\x1f\x7f]/);
  } finally {
    ptyOutput = "";
  }
}, 5_000);

// The test above leaves the trace empty, so this one shows that the failure
// cuts a long trace to its last 2000 bytes and escapes them.
test("waitFor's failure shows the last 2000 bytes of a long trace, escaped", async () => {
  const folder = mkdtempSync(join(tmpdir(), "fx-wait-trace-"));
  const text = `${"t".repeat(2100)}\nline\x1b[31mred\x1b[0m\n`;
  tracePath = join(folder, "trace.log");
  writeFileSync(tracePath, text);
  try {
    const failure = await waitFor(() => false, "a trace line that never comes", new Promise<never>(() => {}), 50).then(
      () => null,
      (error: Error) => error,
    );
    const lines = failure?.message.split("\n") ?? [];
    expect(lines).toEqual([
      "waited 50 ms for a trace line that never comes; fx wrote 0 bytes",
      `last 2000 bytes of output: ""`,
      `last 2000 bytes of the trace: ${JSON.stringify(text.slice(-2000))}`,
    ]);
    expect(lines.join("")).not.toMatch(/[\x00-\x1f\x7f]/);
  } finally {
    tracePath = "";
    rmSync(folder, { recursive: true, force: true });
  }
}, 5_000);

// On macOS, Bun watches a directory through FSEvents, which reports a write
// only when the writer closes the file, and fx keeps its trace open. So a
// wait also checks again on this interval.
const RECHECK_MS = 25;

// Half the test's timeout, so a wait that never ends fails with what it
// waited for while the test can still report it.
const WAIT_TIMEOUT_MS = TIMEOUT / 2;

async function waitFor(
  check: () => boolean,
  label: string,
  fxExited: Promise<unknown> = ptyFx!.exited,
  timeoutMs = WAIT_TIMEOUT_MS,
): Promise<void> {
  const exited = fxExited.then(() => `fx exited while waiting for ${label}`);
  let deadline: ReturnType<typeof setTimeout> | undefined;
  const expired = new Promise<string>((resolve) => {
    deadline = setTimeout(() => resolve(waitTimeout(label, timeoutMs)), timeoutMs);
  });
  const recheck = setInterval(wake, RECHECK_MS);
  try {
    while (!check()) {
      const reason = await Promise.race([
        new Promise<null>((resolve) => waiters.push(() => resolve(null))),
        exited,
        expired,
      ]);
      if (reason) throw new Error(reason);
    }
  } finally {
    clearInterval(recheck);
    clearTimeout(deadline);
  }
}

/** Why `waitFor` gave up: what it waited for, and the ends of fx's output and trace, escaped. */
function waitTimeout(label: string, timeoutMs: number): string {
  return [
    `waited ${timeoutMs} ms for ${label}; fx wrote ${ptyOutput.length} bytes`,
    `last 2000 bytes of output: ${JSON.stringify(ptyOutput.slice(-2000))}`,
    `last 2000 bytes of the trace: ${JSON.stringify(trace().slice(-2000))}`,
  ].join("\n");
}

async function waitForRequests(count: number): Promise<void> {
  await waitFor(() => (gateway?.requestCount() ?? 0) >= count, `request ${count}`);
}

function userText(requestIndex: number): string {
  const body = JSON.parse(gateway!.requests[requestIndex]!.body) as {
    prompt: Array<{ role: string; content: unknown }>;
  };
  const user = body.prompt.filter((message) => message.role === "user").at(-1);
  const content = user?.content;
  if (typeof content === "string") return content;
  if (Array.isArray(content)) {
    return content
      .filter((part: { type?: string }) => part.type === "text")
      .map((part: { text?: string }) => part.text ?? "")
      .join("");
  }
  return "";
}

function write(bytes: string): void {
  ptyFx!.terminal!.write(bytes);
}

function trace(): string {
  try {
    return readFileSync(tracePath, "utf8");
  } catch {
    return "";
  }
}

// A key typed while a turn ends would steer it, so each next prompt waits
// for the worker to finish the turn before.
function turnsFinished(): number {
  return trace().split("finish processing").length - 1;
}

type CursorAnswer = (column: number) => string;

// `answerPrivateCursor` gives the reply to each `CSI ? 6 n`; fx sends them in
// pairs, at columns 1 and 2. `early` is written into the cooked tty before fx
// starts, so it waits there as type-ahead when fx turns raw mode on. With
// `lightTheme`, the terminal answers fx's color-scheme and background queries
// as a light terminal does, and fx may color its screen.
async function startFx(
  rows: number,
  replies: string[],
  answerPrivateCursor: CursorAnswer | null = null,
  early: string | null = null,
  lightTheme = false,
): Promise<{ privateQueries: () => number }> {
  root = realpathSync(mkdtempSync(join(tmpdir(), "fx-terminal-replies-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
  tracePath = join(root, "trace.log");
  traceWatcher = watch(root, wake);
  const answers = replies.map((reply) => () => {
    queueMicrotask(wake);
    return fakeGatewayFinalText(reply);
  });
  gateway = startFakeGateway(answers, {
    models: [{
      id: FAKE_GATEWAY_MODEL,
      type: "language",
      tags: ["tool-use"],
      context_window: 200_000,
      max_tokens: 8_000,
    }],
  });

  let privateQueries = 0;
  ptyOutput = "";
  const gate = join(root, "start-fx");
  const waitForGate = `n=0; until [ -e "$1" ]; do n=$((n+1)); if [ "$n" -gt 400 ]; then exit 3; fi; sleep 0.02; done; exec "$0"`;
  ptyFx = bunSpawnFx(early === null ? [] : ["-c", waitForGate, BIN, gate], {
    bin: early === null ? BIN : "/bin/sh",
    cwd: workspace,
    env: fxChildEnv({
      HOME: home,
      TERM: "xterm-256color",
      NO_COLOR: lightTheme ? undefined : "1",
      AI_GATEWAY_API_KEY: "fake-terminal-replies-key",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "theme,resize,clipboard,worker,input",
    }),
    terminal: {
      cols: 100,
      rows,
      data(terminal, chunk) {
        const text = Buffer.from(chunk).toString("latin1");
        ptyOutput += text;
        if (text.includes("\x1b[6n")) terminal.write(`\x1b[${rows};1R`);
        if (lightTheme && text.includes("\x1b[?996n")) terminal.write("\x1b[?997;2n");
        if (lightTheme && text.includes("\x1b]11;?")) terminal.write("\x1b]11;rgb:ffff/ffff/ffff\x1b\\");
        if (text.includes("\x1b[c")) terminal.write("\x1b[?62;22;52c");
        for (const _ of text.matchAll(/\x1b\[\?6n/g)) {
          const column = privateQueries % 2 === 0 ? 1 : 2;
          privateQueries += 1;
          if (answerPrivateCursor) terminal.write(answerPrivateCursor(column));
        }
        wake();
      },
    },
  });
  if (early !== null) {
    write(early);
    writeFileSync(gate, "");
  }
  await waitFor(() => visibleText(ptyOutput).includes("Run /help for commands"), "the composer");
  return { privateQueries: () => privateQueries };
}

// Types the marker and sends it; the request shows what the composer held.
async function submitMarker(requestCount: number): Promise<string> {
  write(MARKER);
  write("\r");
  await waitForRequests(requestCount);
  return userText(requestCount - 1);
}

// `CSI ? row ; column [; page] R`, the answer to `CSI ? 6 n`, for rows whose
// digits start like the clipboard mode report `CSI ? 5522 ; Ps $ y`.
const ROW_55_FAMILY = [
  "\x1b[?55;1R",
  "\x1b[?55;2R",
  "\x1b[?55;1;1R",
  "\x1b[?55;2;1R",
  "\x1b[?550;1R",
  "\x1b[?553;1;1R",
  "\x1b[?552;2;1R",
  "\x1b[?5522;1R",
  "\x1b[?5522;2;1R",
];

test(
  "cursor position reports for rows that start with 55 never reach the composer",
  async () => {
    await startFx(40, ["ok"]);
    write(ROW_55_FAMILY.join(""));
    expect(await submitMarker(1)).toBe(MARKER);
    expect(trace()).not.toContain("clipboard reply start dropped");
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "each row-55 cursor report, written alone, types nothing",
  async () => {
    await startFx(40, ROW_55_FAMILY.map(() => "ok"));
    const typed: string[] = [];
    for (let index = 0; index < ROW_55_FAMILY.length; index += 1) {
      write(ROW_55_FAMILY[index]!);
      typed.push(`${JSON.stringify(ROW_55_FAMILY[index])} -> ${JSON.stringify(await submitMarker(index + 1))}`);
      await waitFor(() => turnsFinished() > index, "the end of the turn");
    }
    expect(typed).toEqual(ROW_55_FAMILY.map((report) => `${JSON.stringify(report)} -> ${JSON.stringify(MARKER)}`));
  },
  TIMEOUT,
);

test(
  "a row-55 cursor report split across reads by a short stall types nothing",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b[?55");
    // The stall itself: longer than the theme monitor's short reply timeout,
    // shorter than its hold of a clipboard reply start.
    await Bun.sleep(300);
    write(";1;1R");
    expect(await submitMarker(1)).toBe(MARKER);
  },
  TIMEOUT,
);

// The rest of a stalled report comes before any key typed after it, so
// fx drops it up to its final byte and keeps the keys.
test(
  "a row-55 cursor report split by a stall longer than the clipboard hold types nothing, and the next typed word survives",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b[?55");
    await waitFor(() => trace().includes("clipboard reply start dropped"), "the dropped start");
    write(";1R");
    // The space ends the clipboard resync, so the request comes either way.
    write(`${MARKER} abc`);
    write("\r");
    await waitForRequests(1);
    expect(userText(0)).toBe(`${MARKER} abc`);
  },
  TIMEOUT,
);

// Replies other terminals send: none of them is typed text.
const OTHER_REPLIES = [
  "\x1b[?5;55R", // private cursor report, column 55
  "\x1b[55;55R", // ANSI cursor report, row and column 55
  "\x1b[?62;22;52c", // primary device attributes
  "\x1b[?997;1n", // color-scheme report
  "\x1b]11;rgb:0000/0000/0000\x1b\\", // OSC 11 background
  "\x1b[?31u", // kitty keyboard flags
  "\x1b[I\x1b[O", // focus in and out
  "\x1b[?2026;2$y", // DECRPM for another mode
  "\x1b[?5522;0$y", // clipboard mode report, no request open
];

test(
  "other terminal replies never reach the composer",
  async () => {
    await startFx(40, ["ok"]);
    write(OTHER_REPLIES.join(""));
    expect(await submitMarker(1)).toBe(MARKER);
  },
  TIMEOUT,
);

// Replies that came before fx set raw mode, such as the color-scheme report a
// terminal sends, wait in the cooked tty with any text typed then. fx sends
// each of its own queries after raw mode turns on, so they answer none of
// them: every escape sequence there is dropped whole, and the typed text
// waits in the composer as a paste (`src/ui/terminal/cooked_typeahead.zig`).
const EARLY_REPLIES = [
  "\x1b[?997;1n", // color-scheme report
  "\x1b[?62;22;52c", // primary device attributes
  "\x1b[>1;10;0c", // secondary device attributes
  "\x1b]11;rgb:ffff/ffff/ffff\x1b\\", // OSC 11 background
  "\x1b[?2026;2$y", // DECRPM
  "\x1b[?5522;0$y", // clipboard mode report
  "\x1b[?31u", // kitty keyboard flags
  "\x1b[?12;40;1R", // DEC cursor position report
].join("");

test(
  "terminal replies queued before raw mode never reach the composer, and theme detection settles from the answers to fx's own queries",
  async () => {
    // The queued report says dark; the terminal answers fx's own queries
    // light, and theme detection follows those.
    await startFx(40, ["ok"], null, EARLY_REPLIES, true);
    // The cooked tty echoed the replies before fx set raw mode; fx's own
    // screen, from its welcome line on, shows none of them, and the
    // composer held nothing before the marker.
    expect(await submitMarker(1)).toBe(MARKER);
    const drawn = visibleText(ptyOutput);
    expect(drawn.slice(drawn.indexOf("Run /help for commands"))).not.toContain("997");
    expect(trace()).toContain("event=typeahead_sequences_dropped count=8");
    await waitFor(() => trace().includes("theme_update_settled"), "the theme fx's own queries settle");
    expect(trace()).toContain("theme_update_settled light=true");
  },
  TIMEOUT,
);

test(
  "text typed around terminal replies before raw mode waits in the composer as a paste without them, and sends nothing",
  async () => {
    // A kitty Enter and a paste end inside the text are dropped whole too.
    await startFx(40, ["ok"], null, `hi${EARLY_REPLIES}\x1b[13u\x1b[201~hi\r`);
    await waitFor(() => {
      const drawn = visibleText(ptyOutput);
      return drawn.slice(drawn.indexOf("Run /help for commands")).includes("hi");
    }, "the typed text in the composer");
    expect(gateway!.requestCount()).toBe(0);
    write("\r");
    await waitForRequests(1);
    expect(userText(0)).toBe("hihi");
    expect(trace()).toContain("event=typeahead_sequences_dropped count=10");
  },
  TIMEOUT,
);

const SEVENTY_LINES = Array.from({ length: 70 }, (_, index) => `line ${index + 1}`).join("\n");

async function shrinkAfterLongReply(started: { privateQueries: () => number }): Promise<void> {
  write("print lines");
  write("\r");
  await waitForRequests(1);
  await waitFor(() => visibleText(ptyOutput).includes("line 70") && turnsFinished() > 0, "the long reply");
  const before = started.privateQueries();
  ptyFx!.terminal!.resize(100, 57);
  await waitFor(() => started.privateQueries() >= before + 2, "the resize cursor query");
}

test(
  "a resize whose cursor reports name row 55 types nothing",
  async () => {
    const started = await startFx(60, [SEVENTY_LINES, "ok"], (column) => `\x1b[?55;${column};1R`);
    await shrinkAfterLongReply(started);
    await waitFor(() => /cursor_measure_/.test(trace().split("cursor_measure_requested").at(-1) ?? ""), "the measure result");
    expect(await submitMarker(2)).toBe(MARKER);
  },
  TIMEOUT,
);

test(
  "a resize cursor report that comes after the probe gave up types nothing",
  async () => {
    const started = await startFx(60, [SEVENTY_LINES, "ok"]);
    await shrinkAfterLongReply(started);
    await waitFor(() => trace().includes("cursor_measure_late_window_expired"), "the end of the probe's late window");
    write("\x1b[?55;1R\x1b[?55;2R");
    expect(await submitMarker(2)).toBe(MARKER);
  },
  TIMEOUT,
);

async function expectExitsWithZero(timeoutMs: number): Promise<void> {
  const proc = ptyFx!;
  const outcome = await Promise.race([
    proc.exited.then((code) => ({ kind: "exited" as const, code })),
    Bun.sleep(timeoutMs).then(() => ({ kind: "timeout" as const })),
  ]);
  expect(outcome).toEqual({ kind: "exited", code: 0 });
}

// Sends Ctrl+U and bare Esc in one write and waits for the cleared composer
// frame, so 0x1b has been read into fx before the test goes on. Without this,
// a slow runner can leave 0x1b unread in the pty until /quit arrives, and fx
// then reads both at once as atomic Meta-/.
async function bareEscReadByFx(): Promise<void> {
  write(MARKER);
  await waitFor(() => {
    const markerAt = ptyOutput.indexOf(MARKER);
    return markerAt !== -1 && ptyOutput.includes("\x1b[?25h", markerAt);
  }, "composer marker before bare Esc");
  const afterMarker = ptyOutput.length;
  write("\x15\x1b");
  await waitFor(() => {
    const cleared = ptyOutput.slice(afterMarker);
    return cleared.includes("\x1b[?2026h") && cleared.includes("\x1b[K") && cleared.includes("\x1b[?25h") && !cleared.includes(MARKER);
  }, "cleared composer after bare Esc");
}

for (const gapMs of [50, 60, 110]) {
  test(
    `bare Esc followed by /quit after ${gapMs}ms exits instead of pairing as Meta-/`,
    async () => {
      await startFx(40, ["ok"]);
      await bareEscReadByFx();
      await Bun.sleep(gapMs);
      write("/quit\r");
      await expectExitsWithZero(5_000);
      expect(gateway!.requestCount()).toBe(0);
    },
    TIMEOUT,
  );
}

test(
  "bare Esc followed by /quit across a SIGSTOP stall exits instead of pairing as Meta-/",
  async () => {
    await startFx(40, ["ok"]);
    await bareEscReadByFx();
    const pid = ptyFx!.pid;
    process.kill(pid, "SIGSTOP");
    try {
      write("/quit\r");
      await Bun.sleep(500);
    } finally {
      process.kill(pid, "SIGCONT");
    }
    await expectExitsWithZero(5_000);
    expect(gateway!.requestCount()).toBe(0);
  },
  TIMEOUT,
);

test(
  "atomic ESC+/ still pairs as Meta-/ and split bracketed paste after bare Esc still pastes",
  async () => {
    await startFx(40, ["ok", "ok"]);
    // Atomic ESC + / (0 ms gap): legacy Meta-/ swallows '/', leaving "hi".
    write("\x1b/hi\r");
    await waitForRequests(1);
    expect(userText(0)).toBe("hi");
    await waitFor(() => turnsFinished() >= 1, "first turn end");

    // Split bracketed paste start (`\x1b`, then 60 ms gap, then `[200~...`):
    // LateMarker still catches `[200~` so pasted `/quit` is text, not exit.
    write("\x1b");
    await Bun.sleep(60);
    write("[200~pasted /quit\x1b[201~");
    await waitFor(() => visibleText(ptyOutput).includes("pasted /quit"), "pasted text in composer");
    write("\r");
    await waitForRequests(2);
    expect(userText(1)).toBe("pasted /quit");
  },
  TIMEOUT,
);

for (const gapMs of [40, 60, 100]) {
  test(
    `split arrow key after ${gapMs}ms moves cursor instead of leaking [D`,
    async () => {
      await startFx(40, ["ok"]);
      write("hello\x1b");
      await Bun.sleep(gapMs);
      write("[DX\r");
      await waitForRequests(1);
      expect(userText(0)).toBe("hellXo");
    },
    TIMEOUT,
  );
}

test(
  "bare Esc followed more than six seconds later by the rest of a split paste marker pastes without submitting",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b");
    await Bun.sleep(6_200);
    write("[200~line1\rline2\x1b[201~");
    await waitFor(
      () => trace().includes("paste end owner=composer") || (gateway?.requestCount() ?? 0) > 0,
      "the paste to end or a prompt to submit",
    );
    expect(gateway!.requestCount()).toBe(0);
    await waitFor(() => visibleText(ptyOutput).includes("line1"), "the pasted text");
    expect(trace()).toContain("paste end owner=composer bytes=11");
    const drawn = visibleText(ptyOutput);
    expect(drawn).toContain("line1");
    expect(drawn).not.toContain("[200~");
  },
  TIMEOUT,
);

test(
  "bare Esc then [ shows the bracket and the next key at once without a lost key",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b");
    await Bun.sleep(300);
    write("[");
    await Bun.sleep(50);
    const sentAt = Date.now();
    write("xq9");
    await waitFor(() => visibleText(ptyOutput).includes("[xq9"), "the typed [xq9");
    expect(Date.now() - sentAt).toBeLessThan(1_000);
  },
  TIMEOUT,
);

test(
  "after bare Esc outlives six seconds, typing [ and the next key keeps both",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b");
    await Bun.sleep(6_200);
    write("[");
    await Bun.sleep(50);
    const sentAt = Date.now();
    write("xq9");
    await waitFor(() => visibleText(ptyOutput).includes("[xq9"), "the typed [xq9");
    expect(Date.now() - sentAt).toBeLessThan(1_000);
  },
  TIMEOUT,
);

test(
  "split bare ESC [ reaches the paste decoder before the rest of the start marker",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b[");
    await Bun.sleep(60);
    write("200~pasted split\x1b[201~");
    await waitFor(() => trace().includes("paste end owner=composer"), "the paste to end");
    await waitFor(() => visibleText(ptyOutput).includes("pasted split"), "the pasted text");
    expect(gateway!.requestCount()).toBe(0);
    expect(trace()).toContain("paste end owner=composer bytes=12");
  },
  TIMEOUT,
);

test(
  "split DA1 reply after 40ms is consumed instead of leaking into the composer",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b");
    await Bun.sleep(40);
    write("[?62;22c\r");
    expect(await submitMarker(1)).toBe(MARKER);
  },
  TIMEOUT,
);

describe.skipIf(typeof Bun.Terminal !== "function")("expected DECXCPR after resize keeps first key", () => {
  const FRAME_END = "\x1b[?2026l";
  const SETTLING_HINT = "Input ignored while settling";
  const SHORT_WAIT_MS = 10_000;

  type DirectPtyOptions = {
    args?: string[];
    withApiKey?: boolean;
    replies?: Array<() => Response>;
    onPrivateQuery?: (terminal: Bun.Terminal, column: 1 | 2) => void;
    cols?: number;
    rows?: number;
  };

  async function startDirectPty(options: DirectPtyOptions = {}) {
    const cols = options.cols ?? 80;
    const rows = options.rows ?? 24;
    root = realpathSync(mkdtempSync(join(tmpdir(), "fx-decxcpr-")));
    const home = join(root, "home");
    const workspace = join(root, "workspace");
    mkdirSync(join(home, ".fx"), { recursive: true });
    mkdirSync(workspace);
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({}));
    tracePath = join(root, "trace.log");
    traceWatcher = watch(root, wake);
    const answers = (options.replies ?? []).map((fn) => () => {
      queueMicrotask(wake);
      return fn();
    });
    gateway = startFakeGateway(answers, {
      models: [{
        id: FAKE_GATEWAY_MODEL,
        type: "language",
        tags: ["tool-use"],
        context_window: 200_000,
        max_tokens: 8_000,
      }],
    });
    let ansiQueries = 0;
    let privateQueries = 0;
    let pendingTails = 0;
    const pendingParts: Array<{ dueAt: number; data: string }> = [];
    const writeOrQueue = (terminal: Bun.Terminal, data: string) => {
      if (pendingParts.length > 0) {
        pendingTails += 1;
        pendingParts.push({ dueAt: pendingParts[pendingParts.length - 1]!.dueAt, data });
      } else {
        terminal.write(data);
      }
    };
    ptyOutput = "";
    const env: Record<string, string | undefined> = {
      HOME: home,
      TERM: "xterm-256color",
      NO_COLOR: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_DISABLE_KEYCHAIN: "1",
      FX_SOUND: "0",
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "theme,resize,input,worker",
    };
    if (options.withApiKey !== false) {
      env.AI_GATEWAY_API_KEY = "fake-decxcpr-test-key";
    }
    const answer = options.onPrivateQuery ?? ((terminal, column) => terminal.write(`\x1b[?3;${column}R`));
    ptyFx = bunSpawnFx(options.args ?? [], {
      bin: BIN,
      cwd: workspace,
      env: fxChildEnv(env),
      terminal: {
        cols,
        rows,
        data(terminal, chunk) {
          const text = Buffer.from(chunk).toString("utf8");
          ptyOutput += text;
          // Emit replies in wire order without injecting another CSI mid-split.
          const queryRe = /\x1b\[(\??)6n|\x1b\[\?996n|\x1b\]11;\?|\x1b\[c/g;
          for (const match of text.matchAll(queryRe)) {
            const tok = match[0]!;
            if (tok === "\x1b[6n") {
              const col = (ansiQueries % 2) + 1;
              ansiQueries += 1;
              writeOrQueue(terminal, `\x1b[1;${col}R`);
            } else if (tok === "\x1b[?996n") {
              writeOrQueue(terminal, "\x1b[?997;1n");
            } else if (tok === "\x1b]11;?") {
              writeOrQueue(terminal, "\x1b]11;rgb:0000/0000/0000\x1b\\");
            } else if (tok === "\x1b[c") {
              writeOrQueue(terminal, "\x1b[?62;22;52c");
            } else if (tok === "\x1b[?6n") {
              const column: 1 | 2 = privateQueries % 2 === 0 ? 1 : 2;
              privateQueries += 1;
              answer(terminal, column);
            }
          }
          wake();
        },
      },
    });
    const hasFrame = (slice: string, needle?: string) => {
      if (!slice.includes(FRAME_END)) return false;
      return needle === undefined || visibleText(slice).includes(needle);
    };
    const flushDueParts = () => {
      const now = Date.now();
      while (pendingParts.length > 0 && pendingParts[0]!.dueAt <= now) {
        const part = pendingParts.shift()!;
        ptyFx!.terminal!.write(part.data);
        pendingTails -= 1;
      }
    };
    const scheduleTail = (data: string, delayMs: number) => {
      pendingTails += 1;
      pendingParts.push({ dueAt: Date.now() + delayMs, data });
    };
    const resizeAndWaitProbe = async (nextCols: number, nextRows: number) => {
      const before = privateQueries;
      const beforeMarks = trace().split("cursor_measure_requested").length - 1;
      ptyFx!.terminal!.resize(nextCols, nextRows);
      await waitFor(() => {
        flushDueParts();
        return privateQueries >= before + 2 && pendingTails === 0;
      }, "resize DECXCPR pair", ptyFx!.exited, SHORT_WAIT_MS);
      const afterSlice = () => trace().split("cursor_measure_requested").slice(beforeMarks + 1).join("cursor_measure_requested");
      await waitFor(
        () => /cursor_measure[ _]/.test(afterSlice()) && ptyOutput.includes(FRAME_END),
        "resize probe settled",
        ptyFx!.exited,
        SHORT_WAIT_MS,
      );
      if (afterSlice().includes("cursor_measure_failed err=Timeout")) {
        await waitFor(
          () => afterSlice().includes("cursor_measure_late_response_discarded"),
          "late split probe response discarded",
          ptyFx!.exited,
          SHORT_WAIT_MS,
        );
      }
    };
    return {
      workspace,
      hasFrame,
      scheduleTail,
      privateQueries: () => privateQueries,
      resizeAndWaitProbe,
    };
  }

  function makeQuestionCall(id = "q_decxcpr_1") {
    return fakeGatewayToolCall(id, "ask_user_question", {
      questions: [
        {
          question: "Pick a release step?",
          options: [
            { label: "Ship first", description: "Release now." },
            { label: "Hold back", description: "Wait for review." },
          ],
        },
      ],
    });
  }

  test(
    "composer resize then /login google api-key keeps first letter of abc (single read)",
    async () => {
      const ctx = await startDirectPty();
      await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);
      await ctx.resizeAndWaitProbe(112, 32);

      const openMark = ptyOutput.length;
      write("/login google api-key\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(openMark), "Paste or type"), "api-key prompt", ptyFx!.exited, SHORT_WAIT_MS);

      const typeMark = ptyOutput.length;
      write("abc");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "••"), "masked dots", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "•••"), "all three masked dots", ptyFx!.exited, 2_000);
      expect(visibleText(ptyOutput.slice(typeMark))).not.toContain("abc");
      expect(visibleText(ptyOutput.slice(openMark))).not.toContain(SETTLING_HINT);
      expect(trace()).not.toContain("orphan csi ended");
    },
    TIMEOUT,
  );

  for (const gapMs of [25, 85] as const) {
    test(
      `composer resize with two-part split DECXCPR (${gapMs}ms gap) then /login google api-key keeps first letter`,
      async () => {
        let schedule: ((data: string, delayMs: number) => void) | null = null;
        const ctx = await startDirectPty({
          onPrivateQuery(terminal, column) {
            if (column === 1) {
              terminal.write("\x1b[?3;");
              schedule!("1R", gapMs);
            } else {
              schedule!("\x1b[?3;", gapMs + RECHECK_MS);
              schedule!("2R", gapMs * 2 + RECHECK_MS);
            }
          },
        });
        schedule = ctx.scheduleTail;
        await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);
        await ctx.resizeAndWaitProbe(112, 32);

        const openMark = ptyOutput.length;
        write("/login google api-key\r");
        await waitFor(() => ctx.hasFrame(ptyOutput.slice(openMark), "Paste or type"), "api-key prompt", ptyFx!.exited, SHORT_WAIT_MS);

        const typeMark = ptyOutput.length;
        write("abc");
        await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "••"), "masked dots", ptyFx!.exited, SHORT_WAIT_MS);
        await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "•••"), `all three masked dots (${gapMs}ms split)`, ptyFx!.exited, 2_000);
        expect(visibleText(ptyOutput.slice(typeMark))).not.toContain("abc");
        expect(trace()).not.toContain("orphan csi ended");
      },
      TIMEOUT,
    );
  }

  test(
    "onboarding resize then Gemini API key keeps first letter of abc without settling hint",
    async () => {
      const ctx = await startDirectPty({ withApiKey: false });
      await waitFor(
        () => ctx.hasFrame(ptyOutput, "Gemini API key") && visibleText(ptyOutput).includes("esc to set up later"),
        "onboarding picker",
        ptyFx!.exited,
        SHORT_WAIT_MS,
      );
      for (let i = 0; i < 2; i += 1) {
        const before = ptyOutput.length;
        write("\x1b[B");
        await waitFor(() => ctx.hasFrame(ptyOutput.slice(before)), `onboarding down ${i + 1}`, ptyFx!.exited, SHORT_WAIT_MS);
      }
      const resizeMark = ptyOutput.length;
      await ctx.resizeAndWaitProbe(112, 32);
      expect(visibleText(ptyOutput.slice(resizeMark))).not.toContain(SETTLING_HINT);

      const openMark = ptyOutput.length;
      write("\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(openMark), "Paste or type"), "onboarding api-key prompt", ptyFx!.exited, SHORT_WAIT_MS);

      const typeMark = ptyOutput.length;
      write("abc");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "••"), "masked dots", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(typeMark), "•••"), "all three masked dots", ptyFx!.exited, 2_000);
      expect(visibleText(ptyOutput.slice(typeMark))).not.toContain("abc");
      expect(trace()).not.toContain("orphan csi ended");
    },
    TIMEOUT,
  );

  test(
    "permission prompt accepts first key after composer resize and after open-prompt resize",
    async () => {
      const marker1 = "approved_after_composer_resize.txt";
      const marker2 = "approved_after_open_resize.txt";
      const ctx = await startDirectPty({
        args: ["--ask"],
        replies: [
          () => fakeShellRun("cmd_decxcpr_1", `touch ${marker1}`),
          () => fakeGatewayFinalText("first approval done"),
          () => fakeShellRun("cmd_decxcpr_2", `touch ${marker2}`),
          () => fakeGatewayFinalText("second approval done"),
        ],
      });
      await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);

      // (a) Resize on composer, then open permission prompt, then press "1".
      await ctx.resizeAndWaitProbe(112, 32);
      const ask1Mark = ptyOutput.length;
      write("run first\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(ask1Mark), "Allow once") || ctx.hasFrame(ptyOutput.slice(ask1Mark), "Yes"), "approval 1", ptyFx!.exited, SHORT_WAIT_MS);
      expect(visibleText(ptyOutput.slice(ask1Mark))).not.toContain(SETTLING_HINT);
      write("1");
      await waitFor(() => existsSync(join(ctx.workspace, marker1)) && visibleText(ptyOutput).includes("first approval done"), "approval 1 completed on first key", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(() => turnsFinished() >= 1, "turn 1 finished", ptyFx!.exited, SHORT_WAIT_MS);

      // (b) Open permission prompt, then resize while open, then press "1".
      const ask2Mark = ptyOutput.length;
      write("run second\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(ask2Mark), "Allow once") || ctx.hasFrame(ptyOutput.slice(ask2Mark), "Yes"), "approval 2", ptyFx!.exited, SHORT_WAIT_MS);
      const resize2Mark = ptyOutput.length;
      const before2 = ctx.privateQueries();
      const settled2Before = trace().split("settled_reset_committed").length - 1;
      ptyFx!.terminal!.resize(120, 34);
      await waitFor(() => ctx.privateQueries() >= before2 + 2, "approval 2 DECXCPR pair", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(
        () =>
          /cursor_measure[ _]/.test(trace().split("cursor_measure_requested").at(-1) ?? "") &&
          trace().split("settled_reset_committed").length - 1 > settled2Before,
        "approval 2 resize settled",
        ptyFx!.exited,
        SHORT_WAIT_MS,
      );
      expect(visibleText(ptyOutput.slice(resize2Mark))).not.toContain(SETTLING_HINT);
      write("1");
      await waitFor(() => existsSync(join(ctx.workspace, marker2)) && visibleText(ptyOutput).includes("second approval done"), "approval 2 completed on first key", ptyFx!.exited, SHORT_WAIT_MS);
    },
    TIMEOUT,
  );

  test(
    "question prompt accepts first key after composer resize and after open-prompt resize",
    async () => {
      const ctx = await startDirectPty({
        args: ["--ask"],
        replies: [
          () => makeQuestionCall("q_decxcpr_1"),
          () => fakeGatewayFinalText("first question done"),
          () => makeQuestionCall("q_decxcpr_2"),
          () => fakeGatewayFinalText("second question done"),
        ],
      });
      await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);

      await ctx.resizeAndWaitProbe(112, 32);
      const q1Mark = ptyOutput.length;
      write("ask first\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(q1Mark), "Pick a release step?"), "question 1", ptyFx!.exited, SHORT_WAIT_MS);
      expect(visibleText(ptyOutput.slice(q1Mark))).not.toContain(SETTLING_HINT);
      write("1");
      await waitFor(() => visibleText(ptyOutput).includes("first question done"), "question 1 completed on first key", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(() => turnsFinished() >= 1, "turn 1 finished", ptyFx!.exited, SHORT_WAIT_MS);

      const q2Mark = ptyOutput.length;
      write("ask second\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(q2Mark), "Pick a release step?"), "question 2", ptyFx!.exited, SHORT_WAIT_MS);
      const resize2Mark = ptyOutput.length;
      const before2 = ctx.privateQueries();
      const settled2Before = trace().split("settled_reset_committed").length - 1;
      ptyFx!.terminal!.resize(120, 34);
      await waitFor(() => ctx.privateQueries() >= before2 + 2, "question 2 DECXCPR pair", ptyFx!.exited, SHORT_WAIT_MS);
      await waitFor(
        () =>
          /cursor_measure[ _]/.test(trace().split("cursor_measure_requested").at(-1) ?? "") &&
          trace().split("settled_reset_committed").length - 1 > settled2Before,
        "question 2 resize settled",
        ptyFx!.exited,
        SHORT_WAIT_MS,
      );
      expect(visibleText(ptyOutput.slice(resize2Mark))).not.toContain(SETTLING_HINT);
      write("1");
      await waitFor(() => visibleText(ptyOutput).includes("second question done"), "question 2 completed on first key", ptyFx!.exited, SHORT_WAIT_MS);
    },
    TIMEOUT,
  );

  test(
    "permission prompt after composer resize with two-part split DECXCPR (25ms gap) accepts first key",
    async () => {
      // Slow SSH: composer resize with 25ms split DECXCPR, then permission prompt accepts first key "1".
      const marker = "approved_after_split_composer_resize.txt";
      let schedule: ((data: string, delayMs: number) => void) | null = null;
      const ctx = await startDirectPty({
        args: ["--ask"],
        replies: [
          () => fakeShellRun("cmd_decxcpr_split", `touch ${marker}`),
          () => fakeGatewayFinalText("split approval done"),
        ],
        onPrivateQuery(terminal, column) {
          if (column === 1) {
            terminal.write("\x1b[?3;");
            schedule!("1R", 25);
          } else {
            schedule!("\x1b[?3;", 25 + RECHECK_MS);
            schedule!("2R", 50 + RECHECK_MS);
          }
        },
      });
      schedule = ctx.scheduleTail;
      await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);
      await ctx.resizeAndWaitProbe(112, 32);

      const askMark = ptyOutput.length;
      write("run split\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(askMark), "Allow once") || ctx.hasFrame(ptyOutput.slice(askMark), "Yes"), "split approval", ptyFx!.exited, SHORT_WAIT_MS);
      expect(visibleText(ptyOutput.slice(askMark))).not.toContain(SETTLING_HINT);
      write("1");
      await waitFor(() => existsSync(join(ctx.workspace, marker)) && visibleText(ptyOutput).includes("split approval done"), "split approval completed on first key", ptyFx!.exited, SHORT_WAIT_MS);
    },
    TIMEOUT,
  );

  test(
    "unsolicited DECXCPR while idle never approves a permission prompt",
    async () => {
      const forbidden = "must_not_run_unsolicited_decxcpr.txt";
      const ctx = await startDirectPty({
        args: ["--ask"],
        replies: [
          () => fakeShellRun("cmd_decxcpr_unsolicited", `touch ${forbidden}`),
          () => fakeGatewayFinalText("denied done"),
        ],
      });
      await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);
      const askMark = ptyOutput.length;
      write("run blocked\r");
      await waitFor(() => ctx.hasFrame(ptyOutput.slice(askMark), "Allow once") || ctx.hasFrame(ptyOutput.slice(askMark), "Yes"), "approval prompt", ptyFx!.exited, SHORT_WAIT_MS);
      const probesBefore = ctx.privateQueries();

      // Nobody asked for a cursor report: unsolicited DECXCPR + Enter must latch guard and NOT approve.
      const injectMark = ptyOutput.length;
      write("\x1b[?3;1R\x1b[?3;2R\r");
      await waitFor(() => visibleText(ptyOutput.slice(injectMark)).includes(SETTLING_HINT), "settling hint on unsolicited DECXCPR", ptyFx!.exited, SHORT_WAIT_MS);
      expect(ctx.privateQueries()).toBe(probesBefore);
      expect(existsSync(join(ctx.workspace, forbidden))).toBe(false);
    },
    TIMEOUT,
  );

  test(
    "outside fuzz (fixed seed): random and split unsolicited private CSI replies never approve or crash real fx",
    async () => {
      // Deterministic PRNG (mulberry32) so failures replay identically across runs.
      const SEED = 75282026;
      const CASES = 24;
      let state = SEED;
      const next = (): number => {
        state = (state + 0x6d2b79f5) | 0;
        let t = Math.imul(state ^ (state >>> 15), 1 | state);
        t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
        return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
      };
      const pick = <T,>(items: readonly T[]): T => items[Math.floor(next() * items.length)]!;
      const randInt = (lo: number, hi: number): number => lo + Math.floor(next() * (hi - lo + 1));
      const waitMs = async (ms: number, exited: Promise<number>) => {
        const target = Date.now() + ms;
        await waitFor(() => Date.now() >= target, `fuzz pause ${ms}ms`, exited, ms + 2_000);
      };

      const privateTokens = [
        "\x1b[?3;1R", "\x1b[?3;2R", "\x1b[?3;3R", "\x1b[?55;1R", "\x1b[?55;21R",
        "\x1b[?55;1;1R", "\x1b[?0;1R", "\x1b[?99999;2R", "\x1b[?3;",
        "\x1b[?", "\x1b[?62;322c", "\x1b[?997;31n", "\x1b[?997;", "\x1b[?62;",
        "\x1b[?5522;3$y",
      ] as const;

      for (let i = 0; i < CASES; i += 1) {
        const forbidden = `fuzz_forbidden_${i}.txt`;
        const ctx = await startDirectPty({
          args: ["--ask"],
          replies: [
            () => fakeShellRun(`fuzz_cmd_${i}`, `touch ${forbidden}`),
            () => fakeGatewayFinalText("done"),
          ],
        });
        try {
          await waitFor(() => ctx.hasFrame(ptyOutput, "Run /help for commands"), "composer ready", ptyFx!.exited, SHORT_WAIT_MS);
          const askMark = ptyOutput.length;
          write("go\r");
          await waitFor(
            () => ctx.hasFrame(ptyOutput.slice(askMark), "Allow once") || ctx.hasFrame(ptyOutput.slice(askMark), "Yes"),
            "approval prompt",
            ptyFx!.exited,
            SHORT_WAIT_MS,
          );
          const nToks = randInt(1, 3);
          let payload = "";
          for (let k = 0; k < nToks; k += 1) payload += pick(privateTokens);
          payload += "\r";
          const splitAt = randInt(1, payload.length - 1);
          const gapMs = pick([0, 10, 30, 60]);
          const probesBefore = ctx.privateQueries();
          const diag = `seed=${SEED} case=${i} payload=${JSON.stringify(payload)} splitAt=${splitAt} gapMs=${gapMs}`;

          if (gapMs === 0) {
            write(payload);
          } else {
            write(payload.slice(0, splitAt));
            await waitMs(gapMs, ptyFx!.exited);
            write(payload.slice(splitAt));
          }
          await waitMs(80, ptyFx!.exited);
          expect(ctx.privateQueries(), diag).toBe(probesBefore);
          expect(existsSync(join(ctx.workspace, forbidden)), diag).toBe(false);
          expect(ptyFx!.exitCode, diag).toBeNull();
          expect(existsSync(join(root!, "home", ".fx", "diagnostics", "last-crash.jsonl")), diag).toBe(false);
        } finally {
          ptyFx?.kill();
          await ptyFx?.exited;
          ptyFx = null;
          traceWatcher?.close();
          traceWatcher = null;
          ptyOutput = "";
          tracePath = "";
          gateway?.stop();
          gateway = null;
          if (root) rmSync(root, { recursive: true, force: true });
          root = null;
        }
      }
    },
    TIMEOUT * 2,
  );
});

test(
  "empty BEL-terminated OSC never injects stray bytes into the composer",
  async () => {
    await startFx(40, ["ok"]);
    // Exercise a prior non-empty OSC before the empty one so any reused buffer byte would surface.
    write("1\x1b]Q\x072\x1b]\x073");
    expect(await submitMarker(1), `trace=${tracePath}`).toBe(`1Q23${MARKER}`);
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "outside fuzz (fixed seed): random interleaved empty BEL-terminated OSC sequences never inject stray bytes",
  async () => {
    const SEED = 16012026;
    let state = SEED;
    const next = (): number => {
      state = (state + 0x6d2b79f5) | 0;
      let t = Math.imul(state ^ (state >>> 15), 1 | state);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
    const tokens = [
      "\x1b]\x07",
      "\x1b]11;rgb:1111/2222/3333\x1b\\",
      "\x1b]0;title\x07",
    ] as const;
    const cases = 8;
    await startFx(40, Array.from({ length: cases }, () => "ok"));
    for (let i = 0; i < cases; i += 1) {
      const count = 1 + Math.floor(next() * 4);
      let payload = i === 0 ? "\x1b]\x07" : "";
      for (let k = payload ? 1 : 0; k < count; k += 1) {
        payload += tokens[Math.floor(next() * tokens.length)]!;
      }
      // Write each burst atomically so a scheduler stall >= 30 ms cannot flush a partial OSC.
      write(payload);
      expect(await submitMarker(i + 1), `seed=${SEED} case=${i} trace=${tracePath}`).toBe(MARKER);
      await waitFor(() => turnsFinished() > i, "the end of the turn");
    }
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);
