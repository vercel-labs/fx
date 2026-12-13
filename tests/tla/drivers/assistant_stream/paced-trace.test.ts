// Code-to-spec driver for the interactive TUI pacer (src/ui/assistant/pacer.zig)
// along StreamTail.tla / StreamTailTrace.tla.
//
// Runs the built fx in tmux (FX_PERMISSION_MODE=ask, FX_SOUND=0) against a fake
// gateway across three streaming fixtures, counts on fixture (a) the words each
// frame shows for the first time, from fx's own terminal tape (FX_RECORD),
// parses FX_TRACE_LOG (FX_TRACE_SCOPES=pacer), and checks each trace with TLC.
// The tape holds each write fx made, so a pane poll that runs late under load,
// and sees two frames as one, cannot make a frame look larger than it was
// (FXC-3800). A paint fx wrote in two writes counts as one frame (FXC-3825).
import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { artifacts, binary, targetHelpers, targetModule } from "../lib/context";
import { TLA_ROOT, runTlc, writeJson } from "../lib/tlc";
import { observedScreen } from "./screen";

const { readWholeStdoutFrames } = await targetModule("render-lab/tape.ts");

const TIMEOUT_MS = 30_000;

// FXC-4133: the driver's screen reader took ESC and one byte as an escape,
// so the B of ESC ( B stayed on the row as a cell.
test("the screen reader leaves no byte of ESC 7 or ESC ( B on a row", () => {
  const row = observedScreen("w1 \x1b7w2\x1b(B w3\x1b$(B", { headingKey: "none" }, 1).rows[0]!;
  expect({ text: row.text, cells: row.cells.map((cell) => cell.text) }).toEqual({ text: "w1 w2 w3", cells: ["w1", "w2", "w3"] });
});
// The pane is read only to see the reply end; the tape counts the frames.
const PANE_POLL_MS = 20;
const MAX_NEW_WORDS_PER_FRAME_A = 12;
// pacer.zig's reveal_window_frames: ceil(reveal_drain_window_ns / reveal_frame_ns) = ceil(100 / 16) = 7.
// A step that waited W - 1 reveals shows on the next one; the pacer shows it
// once it waited (W - 1) frames, 96 ms (reveal_age_cap_ns), which a tick that
// reveals at most once a frame reaches by then.
const PACER_WINDOW_FRAMES = Math.ceil(100 / 16);
// The words fixture (a) sends.
const FIXTURE_A_WORDS = /\b(?:pa\d{2}|ps\d{2})\b/g;
// Fixture (d) counts only the line after the rule. Before #5614 its words
// showed 9 or 10 at once; paced, they show a few a frame. A release build
// shows about 2, and up to 4 on a busy machine. A Debug build, whose frames
// are slower, shows up to 4 on an idle machine, and on a busy machine its late
// frame can show the words that waited past the age cap at once and pass the
// limit. So run this fixture on a release build, as CI does.
const FIXTURE_D_WORDS = /\bpe\d{2}\b/g;
const MAX_NEW_WORDS_PER_FRAME_D = 6;

type PacerEvent =
  | { type: "slot_queued"; backlog: number }
  | { type: "reveal"; k: number; backlog: number; rate: number; window: number; finish: number; finishing: number }
  | { type: "finish_deferred"; backlog: number }
  | { type: "finish_fired"; pending: number; slots: number };

function words(prefix: string, start: number, count: number): string {
  return Array.from({ length: count }, (_, i) => `${prefix}${String(start + i).padStart(2, "0")}`).join(" ");
}

// An SGR, a cursor move, or any other control sequence, an OSC, or any other
// escape: ESC, bytes 0x20 to 0x2F, and a final byte 0x30 to 0x7E (ECMA-35),
// such as the cursor probe's ESC 7 and ESC 8, the reset's ESC c, and the
// exit's ESC >.
const CONTROL_SEQUENCE = /\x1b\[[0-?]*[ -\/]*[@-~]|\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)|\x1b[ -\/]*[0-~]/g;

type TapeFrame = { payload: Uint8Array };

// fx brackets each paint in a synchronized update (`terminal_diff.zig`).
const SYNC_BEGIN = "\x1b[?2026h";
const SYNC_END = "\x1b[?2026l";

/// The paints in fx's tape frames. A write the terminal took only in part
/// leaves the rest of its paint to a later write, so the bytes from a
/// synchronized update's begin to its end are one paint, however many frames
/// they span and wherever a write cut them, its markers included. Outside
/// such a bracket, each frame is a paint, and so is the text before a begin
/// marker. A frame that ends inside an escape ends after it, as a terminal
/// reads the escape whole.
function paintsOf(frames: TapeFrame[]): Uint8Array[] {
  const stream = Buffer.concat(frames.map((frame) => frame.payload));
  let offset = 0;
  const frameEnds = frames.map((frame) => (offset += frame.payload.length));
  const escapes = [...stream.toString("latin1").matchAll(CONTROL_SEQUENCE)].map((match) => ({ start: match.index, end: match.index + match[0].length }));
  // Frame ends come in order, so the escape that holds one is never before
  // the escape that held the last.
  let nextEscape = 0;
  const afterEscape = (cut: number) => {
    while (nextEscape < escapes.length && escapes[nextEscape].end <= cut) nextEscape += 1;
    const escape = escapes[nextEscape];
    return escape !== undefined && escape.start < cut ? escape.end : cut;
  };
  const cuts: number[] = [];
  let open = false;
  let at = 0;
  let nextFrame = 0;
  for (;;) {
    const marker = open ? SYNC_END : SYNC_BEGIN;
    const found = stream.indexOf(marker, at, "latin1");
    const limit = found < 0 ? stream.length : open ? found + marker.length : found;
    for (; nextFrame < frameEnds.length && frameEnds[nextFrame] <= limit; nextFrame += 1) {
      if (!open) cuts.push(afterEscape(frameEnds[nextFrame]));
    }
    if (found < 0) break;
    at = found + marker.length;
    cuts.push(open ? at : found);
    open = !open;
  }
  const paints: Uint8Array[] = [];
  let start = 0;
  for (const cut of [...new Set(cuts)].sort((a, b) => a - b)) {
    if (cut > start) paints.push(stream.subarray(start, cut));
    start = cut;
  }
  if (start < stream.length) paints.push(stream.subarray(start));
  return paints;
}

/// The words matching `pattern` that each paint on fx's tape (`paintsOf`)
/// shows for the first time, one count for each paint that shows any, and
/// every word it saw. Control sequences read as spaces, so a cursor move
/// between two words keeps them apart; a word drawn again, as a repaint does,
/// counts once.
function newWordsPerFrame(frames: TapeFrame[], pattern: RegExp): { deltas: number[]; seen: Set<string> } {
  const seen = new Set<string>();
  const deltas: number[] = [];
  const decoder = new TextDecoder();
  for (const paint of paintsOf(frames)) {
    const text = decoder.decode(paint).replace(CONTROL_SEQUENCE, " ");
    let added = 0;
    for (const match of text.matchAll(pattern)) {
      if (!seen.has(match[0])) {
        seen.add(match[0]);
        added += 1;
      }
    }
    if (added > 0) deltas.push(added);
  }
  return { deltas, seen };
}

/// The words matching `pattern` that fx wrote outside a synchronized update.
/// There each write is a paint of its own (`paintsOf`), so a paint that a
/// write cut counts as two, and a burst too large for one frame can pass. fx
/// writes all its words there with `FX_SYNC_UPDATES=0` or `TERM=dumb`
/// (`shell_runtime.zig` `syncUpdatesEnabledForValues`). An update with no end
/// yet is the paint fx was writing when the tape was read.
function wordsOutsideSyncUpdates(frames: TapeFrame[], pattern: RegExp): string[] {
  const stream = Buffer.concat(frames.map((frame) => frame.payload));
  const decoder = new TextDecoder();
  const outside: string[] = [];
  let at = 0;
  for (;;) {
    const begin = stream.indexOf(SYNC_BEGIN, at, "latin1");
    outside.push(decoder.decode(stream.subarray(at, begin < 0 ? stream.length : begin)).replace(CONTROL_SEQUENCE, " "));
    if (begin < 0) break;
    const end = stream.indexOf(SYNC_END, begin + SYNC_BEGIN.length, "latin1");
    if (end < 0) break;
    at = end + SYNC_END.length;
  }
  return [...outside.join(" ").matchAll(pattern)].map((match) => match[0]);
}

function parsePacerTrace(raw: string): PacerEvent[] {
  const out: PacerEvent[] = [];
  for (const line of raw.split("\n")) {
    if (!line.includes("[pacer]") && !line.includes("scope=pacer") && !/\bpacer\b/.test(line)) continue;
    const slotQueued = /\bslot_queued backlog=(\d+)/.exec(line);
    if (slotQueued) {
      out.push({ type: "slot_queued", backlog: Number(slotQueued[1]) });
      continue;
    }
    const reveal = /\breveal k=(\d+) backlog=(\d+) rate_steps=(\d+) window_steps=(\d+) finish_steps=(\d+) finishing=(\d+)/.exec(line);
    if (reveal) {
      out.push({
        type: "reveal",
        k: Number(reveal[1]),
        backlog: Number(reveal[2]),
        rate: Number(reveal[3]),
        window: Number(reveal[4]),
        finish: Number(reveal[5]),
        finishing: Number(reveal[6]),
      });
      continue;
    }
    const finishDeferred = /\bfinish_deferred backlog=(\d+)/.exec(line);
    if (finishDeferred) {
      out.push({ type: "finish_deferred", backlog: Number(finishDeferred[1]) });
      continue;
    }
    const finishFired = /\bfinish_fired pending=(\d+) slots=(\d+)/.exec(line);
    if (finishFired) {
      out.push({ type: "finish_fired", pending: Number(finishFired[1]), slots: Number(finishFired[2]) });
    }
  }
  return out;
}

function toTlaSeq(events: PacerEvent[]): string {
  const items = events.map((ev) => {
    switch (ev.type) {
      case "slot_queued":
        return `[type |-> "slot_queued", backlog |-> ${ev.backlog}]`;
      case "reveal":
        return `[type |-> "reveal", k |-> ${ev.k}, backlog |-> ${ev.backlog}, rate |-> ${ev.rate}, window |-> ${ev.window}, finish |-> ${ev.finish}, finishing |-> ${ev.finishing}]`;
      case "finish_deferred":
        return `[type |-> "finish_deferred", backlog |-> ${ev.backlog}]`;
      case "finish_fired":
        return `[type |-> "finish_fired", pending |-> ${ev.pending}, slots |-> ${ev.slots}]`;
    }
  });
  return `<<\n  ${items.join(",\n  ")}\n>>`;
}

async function checkTraceWithTlc(name: string, events: PacerEvent[]) {
  const specDir = mkdtempSync(join(tmpdir(), `fx-stream-trace-${name}-`));
  try {
    const streamTail = readFileSync(join(TLA_ROOT, "assistant_stream", "StreamTail.tla"), "utf8");
    const streamTailTrace = readFileSync(join(TLA_ROOT, "assistant_stream", "StreamTailTrace.tla"), "utf8");
    writeFileSync(join(specDir, "StreamTail.tla"), streamTail);
    writeFileSync(join(specDir, "StreamTailTrace.tla"), streamTailTrace);
    writeFileSync(
      join(specDir, "StreamTailTraceObserved.tla"),
      [
        "---------------------- MODULE StreamTailTraceObserved ----------------------",
        "EXTENDS Naturals, Sequences",
        `Observed == ${toTlaSeq(events)}`,
        "=============================================================================",
        "",
      ].join("\n"),
    );
    writeFileSync(
      join(specDir, "StreamTailTrace.cfg"),
      [
        "SPECIFICATION TraceSpec",
        "CONSTANTS",
        "    MaxLen = 1",
        '    Variant = "design_paced"',
        "    ScreenRows = 3",
        "    ScrollLag = 0",
        "    ChunkMax = 1",
        `    W = ${PACER_WINDOW_FRAMES}`,
        "INVARIANTS",
        "    RevealInBounds",
        "    TraceBoundedStall",
        "    TraceNoLossAtFinish",
        "    NotAllMatched",
        "",
      ].join("\n"),
    );
    return await runTlc(
      join(artifacts, `tlc-trace-${name}`),
      "StreamTailTrace",
      "StreamTailTrace.cfg",
      ["StreamTail.tla", "StreamTailTrace.tla", "StreamTailTraceObserved.tla", "StreamTailTrace.cfg"],
      specDir,
    );
  } finally {
    rmSync(specDir, { recursive: true, force: true });
  }
}

function sseResponse(driver: (send: (delta: string) => void, finish: () => void) => Promise<void>): Response {
  const encoder = new TextEncoder();
  let closed = false;
  return new Response(
    new ReadableStream<Uint8Array>({
      start(controller) {
        const send = (delta: string) => {
          if (closed) return;
          controller.enqueue(encoder.encode(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta })}\n\n`));
        };
        const finish = () => {
          if (closed) return;
          closed = true;
          controller.enqueue(
            encoder.encode(
              `data: ${JSON.stringify({
                type: "finish",
                finishReason: { unified: "stop", raw: "stop" },
                usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
              })}\n\ndata: [DONE]\n\n`,
            ),
          );
          controller.close();
        };
        void driver(send, finish).catch((err) => {
          if (!closed) {
            closed = true;
            controller.error(err);
          }
        });
      },
      cancel() {
        closed = true;
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
}

async function runFixtureInTui(
  name: string,
  prompt: string,
  responseFactory: () => Response,
  options: { frameWords?: RegExp; expectedEndText: string },
) {
  const { startFakeGateway, FAKE_GATEWAY_MODEL, TmuxSession, turnSettled, hasEmptyComposer } = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-paced-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const tracePath = join(root, "trace.log");
  const tapePath = join(root, "session.fxtape");
  const stderrPath = join(root, "stderr.log");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  writeFileSync(tracePath, "");
  writeFileSync(stderrPath, "");

  const gateway = startFakeGateway([() => responseFactory()]);
  let session: InstanceType<typeof TmuxSession> | null = null;

  try {
    session = await TmuxSession.create({
      isolated: true,
      cmd: binary,
      cwd: workspace,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "fake-paced-trace-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        FX_PERMISSION_MODE: "ask",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "pacer",
        FX_RECORD: tapePath,
        // The words per paint need fx's synchronized updates
        // (`wordsOutsideSyncUpdates`), whatever the shell holds.
        FX_SYNC_UPDATES: "1",
        NO_COLOR: "1",
      },
      width: 140,
      height: 36,
      stderrPath,
    });

    await session.waitForComposer(TIMEOUT_MS);
    await session.sendLiteral(prompt);
    session.sendKeysImmediate(["Enter"]);

    const deadline = Date.now() + TIMEOUT_MS;
    let settledSince: number | null = null;
    while (Date.now() < deadline) {
      const pane = await session.capturePane();
      const done = pane.includes(options.expectedEndText) && turnSettled(pane) && hasEmptyComposer(pane);
      if (done) {
        settledSince ??= Date.now();
        if (Date.now() - settledSince >= 150) break;
      } else {
        settledSince = null;
      }
      await Bun.sleep(PANE_POLL_MS);
    }
    if (settledSince === null) {
      const lastPane = await session.capturePane();
      throw new Error(`fixture ${name} timed out waiting for ${options.expectedEndText}.\nPane:\n${lastPane}`);
    }

    // fx is still running, so the last frame on the tape can be half written.
    const frames: TapeFrame[] = await readWholeStdoutFrames(tapePath, TIMEOUT_MS);
    const unbracketed = options.frameWords ? wordsOutsideSyncUpdates(frames, options.frameWords) : [];
    if (unbracketed.length > 0) {
      throw new Error(
        `fixture ${name}: fx wrote ${unbracketed.length} words outside a synchronized update (${unbracketed.slice(0, 5).join(" ")}), so a paint that a write cut would count as two`,
      );
    }
    const { deltas: wordDeltas, seen: wordsSeen } = options.frameWords ? newWordsPerFrame(frames, options.frameWords) : { deltas: [], seen: new Set<string>() };
    const maxNewWordsPerFrame = Math.max(0, ...wordDeltas);
    const traceRaw = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    const stderr = existsSync(stderrPath) ? readFileSync(stderrPath, "utf8") : "";
    const events = parsePacerTrace(traceRaw);
    const fullScreen = await session.captureFullScrollback();
    writeJson(join(artifacts, `paced-${name}.json`), {
      name,
      binary,
      maxNewWordsPerFrame,
      wordDeltas,
      wordsSeen: [...wordsSeen],
      eventCount: events.length,
      events,
      stderr,
    });
    return { events, traceRaw, stderr, maxNewWordsPerFrame, wordDeltas, wordsSeen, fullScreen };
  } finally {
    await session?.kill();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

// FXC-3978: with no synchronized updates, as with FX_SYNC_UPDATES=0, the
// counts read each write as a paint and could not fail.
describe("wordsOutsideSyncUpdates", () => {
  const frame = (text: string): TapeFrame => ({ payload: Buffer.from(text, "utf8") });
  const update = (text: string): string => `${SYNC_BEGIN}\x1b[?25l${text}${SYNC_END}\x1b[?25h`;

  test("a 13-word paint with no synchronized update, cut in two, passes the counts and is refused here", () => {
    const burst = `${words("pa", 1, 13)}\x1b[1;1H`;
    const cut = burst.indexOf("pa08");
    const frames = [frame(burst.slice(0, cut)), frame(burst.slice(cut))];
    expect(newWordsPerFrame(frames, FIXTURE_A_WORDS).deltas).toEqual([7, 6]);
    expect(wordsOutsideSyncUpdates(frames, FIXTURE_A_WORDS)).toHaveLength(13);
  });

  test("words between two updates are found wherever a write cut the markers", () => {
    const stream = `${update("pa01 pa02")}pa03\x1b[2K${update("pa04")}`;
    for (let cut = 1; cut < stream.length; cut += 1) {
      const frames = [frame(stream.slice(0, cut)), frame(stream.slice(cut))];
      expect({ cut, outside: wordsOutsideSyncUpdates(frames, FIXTURE_A_WORDS) }).toEqual({ cut, outside: ["pa03"] });
    }
  });

  test("words inside updates, and in an update with no end yet, are not outside one", () => {
    const frames = [frame(update("pa01")), frame(`${SYNC_BEGIN}pa02 pa03`)];
    expect(wordsOutsideSyncUpdates(frames, FIXTURE_A_WORDS)).toEqual([]);
    expect(wordsOutsideSyncUpdates([], FIXTURE_A_WORDS)).toEqual([]);
  });
});

describe("paced TUI trace against StreamTailTrace", () => {
  test("fixture (a): 24-word burst then single words reveals smoothly and passes TLC", async () => {
    const burst = words("pa", 1, 24);
    const run = await runFixtureInTui(
      "burst24",
      "1111",
      () =>
        sseResponse(async (send, finish) => {
          send(`${burst} `);
          await Bun.sleep(220);
          for (let i = 1; i <= 4; i++) {
            send(`ps0${i} `);
            await Bun.sleep(30);
          }
          finish();
        }),
      { frameWords: FIXTURE_A_WORDS, expectedEndText: "ps04" },
    );

    const reveals = run.events.filter((e) => e.type === "reveal");
    const largestReveal = Math.max(0, ...reveals.map((e) => (e.type === "reveal" ? e.k : 0)));
    console.log(
      `[fixture a] binary=${binary} maxNewWordsPerFrame=${run.maxNewWordsPerFrame} deltas=${JSON.stringify(run.wordDeltas)} largestReveal=${largestReveal} events=${run.events.length}`,
    );
    expect(run.stderr).toBe("");
    expect(run.fullScreen).toContain("pa01");
    expect(run.fullScreen).toContain("ps04");
    // Every word reached the tape, so no frame was missed.
    expect(run.wordsSeen.size).toBe(28);
    expect(run.maxNewWordsPerFrame).toBeLessThanOrEqual(MAX_NEW_WORDS_PER_FRAME_A);

    expect(reveals.length).toBeGreaterThan(0);

    const tlc = await checkTraceWithTlc("burst24", run.events);
    console.log(`[fixture a TLC] violated=${tlc.violated} distinct=${tlc.distinctStates} ms=${tlc.durationMs}`);
    expect(tlc.violated).toBe("NotAllMatched");
  }, 60_000);

  test("fixture (b): prose, fenced code block in bursts, prose after passes TLC", async () => {
    const openProse = words("pb", 1, 12);
    const closeProse = words("pb", 13, 12);
    const run = await runFixtureInTui(
      "fenced",
      "2222",
      () =>
        sseResponse(async (send, finish) => {
          send(`${openProse}\n\n`);
          await Bun.sleep(220);
          send("```zig\nconst alpha = 1;\nconst beta = 2;\n");
          await Bun.sleep(40);
          send("const gamma = alpha + beta;\n```\n\n");
          await Bun.sleep(220);
          send(closeProse);
          finish();
        }),
      { expectedEndText: "pb24" },
    );

    console.log(`[fixture b] binary=${binary} events=${run.events.length}`);
    expect(run.stderr).toBe("");
    expect(run.fullScreen).toContain("pb01");
    expect(run.fullScreen).toContain("const gamma = alpha + beta;");
    expect(run.fullScreen).toContain("pb24");

    const reveals = run.events.filter((e) => e.type === "reveal");
    expect(reveals.length).toBeGreaterThan(0);

    const tlc = await checkTraceWithTlc("fenced", run.events);
    console.log(`[fixture b TLC] violated=${tlc.violated} distinct=${tlc.distinctStates} ms=${tlc.durationMs}`);
    expect(tlc.violated).toBe("NotAllMatched");
  }, 60_000);

  test("fixture (c): 60-word paragraph before finish exercises finish deadline and passes TLC", async () => {
    const para60 = words("pc", 1, 60);
    const run = await runFixtureInTui(
      "finish60",
      "3333",
      () =>
        sseResponse(async (send, finish) => {
          send(para60);
          finish();
        }),
      { expectedEndText: "pc60" },
    );

    console.log(`[fixture c] binary=${binary} events=${run.events.length}`);
    expect(run.stderr).toBe("");
    expect(run.fullScreen).toContain("pc01");
    expect(run.fullScreen).toContain("pc60");

    const reveals = run.events.filter((e) => e.type === "reveal");
    expect(reveals.length).toBeGreaterThan(0);
    expect(run.events.some((e) => e.type === "finish_deferred")).toBe(true);
    expect(run.events.some((e) => e.type === "finish_fired")).toBe(true);

    const tlc = await checkTraceWithTlc("finish60", run.events);
    console.log(`[fixture c TLC] violated=${tlc.violated} distinct=${tlc.distinctStates} ms=${tlc.durationMs}`);
    expect(tlc.violated).toBe("NotAllMatched");
  }, 60_000);

  test("fixture (d): the line after a rule reveals word by word, as the line before it", async () => {
    // From #5614's deep review: the rule dropped the tail the screen had let
    // go of, but the pacer still counted its words as shown, and the next
    // line waited behind the shown words typing again, so it showed whole.
    const before = words("pd", 1, 12);
    const after = words("pe", 1, 12);
    const run = await runFixtureInTui(
      "rule",
      "4444",
      () =>
        sseResponse(async (send, finish) => {
          send(`${before} `);
          await Bun.sleep(400);
          send(`\n\n---\n${after} `);
          await Bun.sleep(400);
          finish();
        }),
      { frameWords: FIXTURE_D_WORDS, expectedEndText: "pe12" },
    );

    console.log(`[fixture d] binary=${binary} maxNewWordsPerFrame=${run.maxNewWordsPerFrame} deltas=${JSON.stringify(run.wordDeltas)} events=${run.events.length}`);
    expect(run.stderr).toBe("");
    expect(run.fullScreen).toContain("pd12");
    expect(run.fullScreen).toContain("pe12");
    expect(run.wordsSeen.size).toBe(12);
    expect(run.maxNewWordsPerFrame).toBeLessThanOrEqual(MAX_NEW_WORDS_PER_FRAME_D);

    const tlc = await checkTraceWithTlc("rule", run.events);
    console.log(`[fixture d TLC] violated=${tlc.violated} distinct=${tlc.distinctStates} ms=${tlc.durationMs}`);
    expect(tlc.violated).toBe("NotAllMatched");
  }, 60_000);
});

describe("newWordsPerFrame", () => {
  const frame = (text: string): TapeFrame => ({ payload: Buffer.from(text, "utf8") });
  // As fx writes a paint (`terminal_diff.zig`): the cursor shows again after
  // the end marker.
  const paint = (text: string): string => `${SYNC_BEGIN}\x1b[?25l${text}\x1b[1;1H${SYNC_END}\x1b[?25h`;
  // Any word, so a piece of an escape that reads as text counts too.
  const ANY_WORD = /\b\w+\b/g;
  const burst = paint(words("pa", 1, 13));
  const next = paint("pa14 pa15");

  test("empty and blank frames show no words", () => {
    const { deltas, seen } = newWordsPerFrame([frame(""), frame("   \r\n"), frame(paint("")), frame("\x1b[2J\x1b[H")], FIXTURE_A_WORDS);
    expect(deltas).toEqual([]);
    expect(seen.size).toBe(0);
  });

  // The escapes below `@` and above `_`, and one with an intermediate byte.
  const OTHER_ESCAPES = ["\x1b7", "\x1b8", "\x1b=", "\x1b>", "\x1bc", "\x1b(B"];

  test("a CSI, an OSC, or any other escape between two words keeps them apart", () => {
    for (const between of ["\x1b[1C", "\x1b[38;5;1m", "\x1b]8;;https://x.example\x1b\\", "\x1b]0;title\x07", "\x1bM", ...OTHER_ESCAPES]) {
      for (const pattern of [FIXTURE_A_WORDS, ANY_WORD]) {
        const { deltas, seen } = newWordsPerFrame([frame(`pa01${between}pa02`)], pattern);
        expect({ between, pattern: pattern.source, deltas, seen: [...seen] }).toEqual({ between, pattern: pattern.source, deltas: [2], seen: ["pa01", "pa02"] });
      }
    }
  });

  test("a write cut inside an escape outside a paint leaves the escape whole", () => {
    // FXC-3978: ESC 7 was no escape to the counter, so the `7` began the
    // next paint and hid the word after it.
    for (const escape of OTHER_ESCAPES) {
      for (let cut = 1; cut < escape.length; cut += 1) {
        const frames = [frame(`pa01 ${escape.slice(0, cut)}`), frame(`${escape.slice(cut)}pa02`)];
        for (const pattern of [FIXTURE_A_WORDS, ANY_WORD]) {
          const { deltas, seen } = newWordsPerFrame(frames, pattern);
          expect({ escape, cut, pattern: pattern.source, deltas, seen: [...seen] }).toEqual({ escape, cut, pattern: pattern.source, deltas: [1, 1], seen: ["pa01", "pa02"] });
        }
      }
    }
  });

  test("a repaint counts each word once", () => {
    const frames = [frame(paint("pa01 pa02")), frame(paint("\x1b[2Jpa01 pa02 pa03")), frame(paint("pa01 pa02 pa03"))];
    expect(newWordsPerFrame(frames, FIXTURE_A_WORDS).deltas).toEqual([2, 1]);
  });

  test("13 new words in one frame pass fixture (a)'s limit of 12, and 12 do not", () => {
    for (const count of [12, 13]) {
      const { deltas } = newWordsPerFrame([frame(paint(words("pa", 1, count)))], FIXTURE_A_WORDS);
      expect(deltas).toEqual([count]);
      expect(Math.max(...deltas) > MAX_NEW_WORDS_PER_FRAME_A).toBe(count === 13);
    }
  });

  test("a word the tape never shows is missing from the words seen", () => {
    const { seen } = newWordsPerFrame([frame(paint("pa01 pa03")), frame(paint("ps01"))], FIXTURE_A_WORDS);
    expect([...seen].sort()).toEqual(["pa01", "pa03", "ps01"]);
  });

  test("a paint fx wrote in two writes counts as one frame, wherever the cut fell", () => {
    // FXC-3825: a write the terminal took only in part leaves the rest of the
    // paint to a later write, and 13 new words read as 7 and 6.
    const cuts = { between_words: burst.indexOf("pa08"), mid_word: burst.indexOf("pa08") + 2, in_begin: burst.indexOf(SYNC_BEGIN) + 3, in_end: burst.indexOf(SYNC_END) + 3 };
    for (const [where, cut] of Object.entries(cuts)) {
      for (const pattern of [FIXTURE_A_WORDS, ANY_WORD]) {
        const frames = [frame(burst.slice(0, cut)), frame(burst.slice(cut)), frame(next)];
        expect({ where, pattern: pattern.source, deltas: newWordsPerFrame(frames, pattern).deltas }).toEqual({ where, pattern: pattern.source, deltas: [13, 2] });
      }
    }
    // One write that ends a paint and starts the next keeps them apart.
    const joined = burst + next;
    const frames = [frame(joined.slice(0, burst.indexOf("pa08"))), frame(joined.slice(burst.indexOf("pa08")))];
    expect(newWordsPerFrame(frames, FIXTURE_A_WORDS).deltas).toEqual([13, 2]);
  });

  test("a write cut inside a paint's end marker leaves the paint whole", () => {
    // FXC-4004: the paint ended at the marker's first byte, so the rest of
    // the marker, `2026l`, began a paint of its own and read as a word.
    const end = burst.indexOf(SYNC_END) + SYNC_END.length;
    for (let cut = burst.indexOf(SYNC_END) + 1; cut < end; cut += 1) {
      const frames = [frame(burst.slice(0, cut)), frame(burst.slice(cut)), frame(next)];
      const paints = paintsOf(frames).map((bytes) => Buffer.from(bytes).toString("latin1"));
      expect({ cut, first: paints[0], deltas: newWordsPerFrame(frames, ANY_WORD).deltas }).toEqual({ cut, first: burst.slice(0, end), deltas: [13, 2] });
    }
  });

  test("one write cut anywhere in two paints counts them as 13 and 2", () => {
    // Also inside the cursor's escape after an end marker, which a terminal
    // reads whole.
    const joined = burst + next;
    const wrong: string[] = [];
    for (let cut = 1; cut < joined.length; cut += 1) {
      for (const pattern of [FIXTURE_A_WORDS, ANY_WORD]) {
        const { deltas } = newWordsPerFrame([frame(joined.slice(0, cut)), frame(joined.slice(cut))], pattern);
        if (deltas.join() !== "13,2") wrong.push(`${cut} ${pattern.source} [${deltas}]`);
      }
    }
    expect(wrong).toEqual([]);
  });

  test("words before a begin marker are a paint of their own", () => {
    const text = `pa01 ${paint("pa02")}`;
    expect(newWordsPerFrame([frame(text)], FIXTURE_A_WORDS).deltas).toEqual([1, 1]);
    // Also when a write cut the begin marker.
    const cut = text.indexOf(SYNC_BEGIN) + 3;
    expect(newWordsPerFrame([frame(text.slice(0, cut)), frame(text.slice(cut))], FIXTURE_A_WORDS).deltas).toEqual([1, 1]);
  });

  test("no frames, an unclosed begin marker, and an end marker with no begin", () => {
    expect(paintsOf([])).toEqual([]);
    expect(newWordsPerFrame([], ANY_WORD).deltas).toEqual([]);
    // A begin marker that never ends keeps the rest of the tape in its paint.
    expect(newWordsPerFrame([frame(`${SYNC_BEGIN}pa01 `), frame("pa02")], FIXTURE_A_WORDS).deltas).toEqual([2]);
    // An end marker with no begin ends nothing: each frame is a paint.
    expect(newWordsPerFrame([frame(`pa01${SYNC_END}`), frame("pa02")], FIXTURE_A_WORDS).deltas).toEqual([1, 1]);
  });

  test("a character a write cut in two stays whole in its paint", () => {
    const bytes = Buffer.from(paint("pa01 \u00e9 pa02"), "utf8");
    const cut = bytes.indexOf(Buffer.from("\u00e9", "utf8")) + 1;
    const frames = [{ payload: bytes.subarray(0, cut) }, { payload: bytes.subarray(cut) }];
    // The cursor's escape after the end marker is a paint of its own.
    const paints = paintsOf(frames).map((paintBytes) => new TextDecoder().decode(paintBytes));
    expect(paints).toEqual([paint("pa01 \u00e9 pa02").slice(0, -"\x1b[?25h".length), "\x1b[?25h"]);
    expect(newWordsPerFrame(frames, ANY_WORD).deltas).toEqual([2]);
  });

  test("writes outside a synchronized update count as frames of their own", () => {
    expect(newWordsPerFrame([frame("pa01 pa02"), frame("pa03")], FIXTURE_A_WORDS).deltas).toEqual([2, 1]);
  });
});
