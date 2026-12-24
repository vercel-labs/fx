import { afterEach, expect, test } from "bun:test";
import { type FSWatcher, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, watch, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN, fxChildEnv } from "../evals/eval-helpers";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, startFakeGateway } from "./tmux-helpers";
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

for (const gapMs of [50, 60, 110]) {
  test(
    `bare Esc followed by /quit after ${gapMs}ms exits instead of pairing as Meta-/`,
    async () => {
      await startFx(40, ["ok"]);
      write("\x1b");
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
    write("\x1b");
    // Give fx a short moment (< 30 ms) to read 0x1b before stopping it so 0x1b
    // is held in-process across the 500 ms stall while /quit waits unread.
    await Bun.sleep(10);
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

test(
  "Esc and Ctrl+C recover at once from a never-ending private CSI reply and typing works",
  async () => {
    await startFx(40, ["ok", "ok"]);
    const keys = ["\x1b", "\x03"] as const;
    const words = ["zq9", "wq8"] as const;
    for (let index = 0; index < keys.length; index += 1) {
      write("\x1b[?5522;");
      await Bun.sleep(30);
      const sentAt = Date.now();
      write(keys[index]!);
      if (keys[index] === "\x1b") await Bun.sleep(60);
      write(`${words[index]}\r`);
      await waitForRequests(index + 1);
      expect(Date.now() - sentAt).toBeLessThan(1_500);
      expect(userText(index)).toBe(words[index]);
      await waitFor(() => turnsFinished() > index, "the end of the turn");
    }
    expect(ptyFx!.exitCode).toBeNull();
  },
  TIMEOUT,
);

test(
  "a never-ending private CSI reply drops after its hold and later typing works",
  async () => {
    await startFx(40, ["ok"]);
    write("\x1b[?5522;");
    await waitFor(() => trace().includes("clipboard reply start dropped"), "the reply to drop after its hold");
    const sentAt = Date.now();
    write("Rzq9\r");
    await waitForRequests(1);
    expect(Date.now() - sentAt).toBeLessThan(1_000);
    expect(userText(0)).toContain("zq9");
    expect(userText(0)).not.toContain("5522");
  },
  TIMEOUT,
);
