// Runs the built fx along tests/tla/activity_row/ActivityRow.tla, code to
// spec: each scenario types a prompt in the interactive app, feeds the
// prompt's request from a held fake AI Gateway stream one event at a time,
// and records what the activity row says after Enter and after each event,
// every change, from the first frame on. TLC then checks that the trace is a
// behavior of the model's design: the model takes the same driver actions
// (Enter, a reasoning start, reasoning text, answer text, the end, Esc) in
// the same order, its own steps (the admission, the grace, the next step,
// each phase update reaching the screen) at any time, and its Row says each
// recorded word in the same order. The screen can skip a word the model
// passes through within one frame, such as the grace's bullet when the
// provider takes the request before fx paints, but every word it showed must
// be one the model says at that point.
//
// A trace TLC cannot find is a bug in fx or in the model. fx before this
// change shows a bare bullet, then Thinking before the model reasons, which
// design "a" never does; FX_TLA_ACTIVITY_DESIGN=current checks the same
// traces against the model of that fx instead.
//
//   bun test ./tests/tla/drivers/activity_row/
//
// Needs tmux, Java with tla2tools.jar, and a built fx (FX_TLA_BIN or
// zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers } from "../lib/context";

const TIMEOUT = 60_000;
// How long the row must stay the same after a driver action before the next.
const SETTLE_MS = 800;
const DESIGN = process.env.FX_TLA_ACTIVITY_DESIGN ?? "a";

type Kind = "off" | "text" | "encrypted";
type Action = "Enter" | "ReasonStart" | "ReasonText" | "Text" | "Tool" | "Finish" | "Cancel";
type Word = "none" | "dot" | "Starting" | "Working" | "Thinking" | "Generating" | "Running" | "Retrying";
type TraceEvent = { act: Action } | { row: Word };

function canRun(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

// What the activity row says, in the model's words (`ActivityRow.tla` Row):
// the row just above the composer that names the turn, or none.
export function rowWord(pane: string): Word {
  const lines = pane.split("\n").map((line) => line.trimEnd());
  const composer = lines.findLastIndex((line) => line.startsWith("┃"));
  const above = composer < 0 ? lines : lines.slice(0, composer);
  for (let index = above.length - 1; index >= 0; index -= 1) {
    const line = above[index]!;
    if (line.trim() === "") continue;
    if (line.trim() === "•") return "dot";
    if (/retrying/.test(line)) return "Retrying";
    const word = /^[• ] ?(Starting|Working|Thinking|Generating|Running)\b/.exec(line)?.[1];
    if (word) return word as Word;
    if (/^● /.test(line) && index === above.length - 1) return "Running";
    return "none";
  }
  return "none";
}

type PaneWaiter = { waitForPane(predicate: (pane: string) => boolean, timeoutMs?: number): Promise<string> };

// Records each change of the row in every pane the session's waits capture.
class RowRecorder {
  readonly events: TraceEvent[] = [];
  private last: Word = "none";
  private changedAt = Date.now();

  constructor(private readonly session: PaneWaiter) {}

  act(action: Action) {
    this.events.push({ act: action });
    this.changedAt = Date.now();
  }

  private note(pane: string): Word {
    const word = rowWord(pane);
    if (word !== this.last) {
      this.events.push({ row: word });
      this.last = word;
      this.changedAt = Date.now();
    }
    return word;
  }

  // Records the row until `until` holds for a captured pane.
  async watch(until: (word: Word) => boolean, what: string): Promise<Word> {
    try {
      return rowWord(await this.session.waitForPane((pane) => until(this.note(pane)), TIMEOUT));
    } catch (error) {
      throw new Error(`${what}; trace so far: ${JSON.stringify(this.events)}\n${error}`);
    }
  }

  // Waits until `done` holds and the row has not changed for SETTLE_MS, so a
  // word the event must bring cannot pass unseen. No fx signal says that no
  // later word is coming, so the quiet window is part of the condition.
  settle(done: (word: Word) => boolean = () => true): Promise<Word> {
    return this.watch((word) => done(word) && Date.now() - this.changedAt >= SETTLE_MS, "the row did not settle");
  }
}

function tlaString(value: string): string {
  return `"${value}"`;
}

function traceModule(kind: Kind, events: TraceEvent[]): string {
  const items = events.map((event) => ("act" in event
    ? `<<"act", ${tlaString(event.act)}>>`
    : `<<"row", ${tlaString(event.row)}>>`));
  return `---- MODULE ActivityRowTrace ----
\\* Generated by tests/tla/drivers/activity_row/trace.test.ts: one run of fx.
EXTENDS ActivityRow
VARIABLE i

TraceKind == ${tlaString(kind)}
Trace == << ${items.join(",\n  ")} >>

Act(a) ==
  CASE a = "Enter" -> Enter
    [] a = "ReasonStart" -> ReasonStart
    [] a = "ReasonText" -> ReasonText
    [] a = "Text" -> Text
    [] a = "Tool" -> Tool
    [] a = "Finish" -> Finish
    [] a = "Cancel" -> Cancel

\\* The steps fx takes on its own, which the driver does not mark.
Own == Deliver \\/ GraceEnds \\/ Admit \\/ NextStep

\\* A step keeps the row, changes it to the next recorded word, or changes it
\\* to a word that showed for no frame.
Follow(j) ==
  IF Row' = Row THEN i' = j
  ELSE IF j <= Len(Trace) /\\ Trace[j] = <<"row", Row'>> THEN i' = j + 1
  ELSE i' = j

TInit == Init /\\ kind = TraceKind /\\ i = 1
TNext ==
  \\/ /\\ i <= Len(Trace)
     /\\ Trace[i][1] = "act"
     /\\ Act(Trace[i][2])
     /\\ Follow(i + 1)
  \\/ Own /\\ Follow(i)

\\* TLC reports this broken when the whole trace is a behavior of the model.
NotDone == i <= Len(Trace)
====
`;
}

async function checkTrace(name: string, kind: Kind, events: TraceEvent[]) {
  const dir = join(artifacts, name);
  mkdirSync(dir, { recursive: true });
  copyFileSync(join(TLA_ROOT, "activity_row", "ActivityRow.tla"), join(dir, "ActivityRow.tla"));
  writeFileSync(join(dir, "ActivityRowTrace.tla"), traceModule(kind, events));
  writeFileSync(join(dir, "Trace.cfg"), [
    "INIT TInit",
    "NEXT TNext",
    "CONSTANTS",
    `  Design = ${tlaString(DESIGN)}`,
    '  Mutant = "none"',
    '  Class = "all"',
    "  MaxSends = 3",
    "INVARIANT NotDone",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n"));
  writeFileSync(join(dir, "trace.json"), `${JSON.stringify({ kind, design: DESIGN, events }, null, 2)}\n`);
  const run = await runTlc(dir, "ActivityRowTrace", "Trace.cfg", [], dir);
  if (run.violated !== "NotDone") {
    throw new Error(
      `TLC found no behavior of design ${DESIGN} for the ${name} trace (exit ${run.exitCode}); see ${dir}\n` +
        `${JSON.stringify(events)}\n${run.output.slice(-2000)}`,
    );
  }
}

type Stream = {
  send: (event: object) => void;
  close: () => void;
  /** The held stream of the newest request. */
  current: () => object | null;
};

async function runScenario(name: string, kind: Kind, steps: (fx: {
  stream: Stream;
  recorder: RowRecorder;
  session: any;
}) => Promise<void>) {
  const helpers = await targetHelpers();
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-activity-row-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  let keepAlive: ReturnType<typeof setInterval> | undefined;
  const gateway = helpers.startDynamicFakeGateway(() => new Response(
    new ReadableStream<Uint8Array>({
      start(c) {
        controller = c;
        keepAlive = setInterval(() => c.enqueue(encoder.encode(": hold\n\n")), 50);
      },
      cancel() {
        if (keepAlive) clearInterval(keepAlive);
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  ));
  const stream: Stream = {
    current: () => controller,
    send: (event) => controller!.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`)),
    close: () => {
      if (keepAlive) clearInterval(keepAlive);
      controller!.enqueue(encoder.encode("data: [DONE]\n\n"));
      controller!.close();
    },
  };
  const session = await helpers.TmuxSession.create({
    cmd: shellQuote(binary),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-activity-row-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_PERMISSION_MODE: "full-access",
    },
    stderrPath: join(root, "stderr.log"),
    width: 100,
    height: 30,
  });
  const recorder = new RowRecorder(session);
  try {
    await session.waitForComposer(TIMEOUT);
    await session.sendLiteral(`Scenario ${name}.`);
    await session.waitForPane((pane: string) => pane.includes(`Scenario ${name}.`), TIMEOUT);
    recorder.act("Enter");
    session.sendKeysImmediate(["Enter"]);
    await recorder.watch(() => controller !== null, "the prompt's request never came");
    await recorder.settle();
    await steps({ stream, recorder, session });
    expect(readFileSync(join(root, "stderr.log"), "utf8")).toBe("");
  } finally {
    if (keepAlive) clearInterval(keepAlive);
    await session.kill();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
  await checkTrace(name, kind, recorder.events);
  return recorder.events;
}

// Answer text, its end, and the stream's end: the turn finishes.
async function answer(stream: Stream, recorder: RowRecorder, session: any, text: string) {
  recorder.act("Text");
  stream.send({ type: "text-start", id: "answer_1" });
  stream.send({ type: "text-delta", id: "answer_1", delta: `${text} begins` });
  await recorder.settle((word) => word === "Generating");
  recorder.act("Finish");
  stream.send({ type: "text-delta", id: "answer_1", delta: " and ends.\n" });
  stream.send({ type: "text-end", id: "answer_1" });
  stream.send({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 4 }, outputTokens: { total: 6 } } });
  stream.close();
  await session.waitForReplyAndTurnEnd(text, TIMEOUT);
  await recorder.settle((word) => word === "none");
}

test.skipIf(!canRun())("a model that does not reason: Working from Enter, then Generating", async () => {
  await runScenario("off", "off", async ({ stream, recorder, session }) => {
    await answer(stream, recorder, session, "OFF_ANSWER");
  });
}, TIMEOUT * 3);

test.skipIf(!canRun())("encrypted reasoning: a start with no text says Thinking", async () => {
  await runScenario("encrypted", "encrypted", async ({ stream, recorder, session }) => {
    recorder.act("ReasonStart");
    stream.send({ type: "reasoning-start", id: "reasoning_1", providerMetadata: { openai: { itemId: "rs_1", reasoningEncryptedContent: "opaque" } } });
    await recorder.settle((word) => word === "Thinking");
    stream.send({ type: "reasoning-end", id: "reasoning_1" });
    await answer(stream, recorder, session, "ENCRYPTED_ANSWER");
  });
}, TIMEOUT * 3);

test.skipIf(!canRun())("reasoning text: the start says Thinking, and the text keeps it", async () => {
  await runScenario("text", "text", async ({ stream, recorder, session }) => {
    recorder.act("ReasonStart");
    stream.send({ type: "reasoning-start", id: "reasoning_1" });
    await recorder.settle((word) => word === "Thinking");
    recorder.act("ReasonText");
    stream.send({ type: "reasoning-delta", id: "reasoning_1", delta: "Plan the answer." });
    await recorder.settle((word) => word === "Thinking");
    stream.send({ type: "reasoning-end", id: "reasoning_1" });
    await answer(stream, recorder, session, "TEXT_ANSWER");
  });
}, TIMEOUT * 3);

test.skipIf(!canRun())("a step after a tool keeps Running until the model writes", async () => {
  await runScenario("tool", "off", async ({ stream, recorder, session }) => {
    recorder.act("Tool");
    stream.send({ type: "tool-call", toolCallId: "call_1", toolName: "shell", input: JSON.stringify({ action: "run", command: "true" }) });
    stream.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
    const first = stream.current();
    stream.close();
    // The next step's request comes once the tool ran; its stream holds.
    await recorder.watch(() => stream.current() !== first, "the next step's request never came");
    // The model decides whether the row may say Working here, not the driver.
    await recorder.settle();
    await answer(stream, recorder, session, "TOOL_ANSWER");
  });
}, TIMEOUT * 3);

test.skipIf(!canRun())("Esc while Working clears the row", async () => {
  await runScenario("cancel", "off", async ({ recorder, session }) => {
    recorder.act("Cancel");
    await session.sendInterruptEscapePair();
    await session.waitForText("What can fx do differently?", TIMEOUT);
    await recorder.settle((word) => word === "none");
  });
}, TIMEOUT * 3);

test("the row reader names each row the screen can show", () => {
  const composer = "\n\n┃\n\nfooter";
  expect(rowWord(`┃ hello\n\n•${composer}`)).toBe("dot");
  expect(rowWord(`┃ hello\n\n• Working${composer}`)).toBe("Working");
  expect(rowWord(`┃ hello\n\n  Working (2s)${composer}`)).toBe("Working");
  expect(rowWord(`┃ hello\n\n• Starting (1s)${composer}`)).toBe("Starting");
  expect(rowWord(`┃ hello\n\n• Thinking (3s) (↑4 ↓0)${composer}`)).toBe("Thinking");
  expect(rowWord(`  ANSWER\n\n• Generating (3s)${composer}`)).toBe("Generating");
  expect(rowWord(`  ANSWER\n\n  1s (↑4 ↓6)${composer}`)).toBe("none");
  expect(rowWord(`┃ hello${composer}`)).toBe("none");
});
