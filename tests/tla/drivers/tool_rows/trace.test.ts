// Runs the built fx along tests/tla/tool_rows/ToolRows.tla, code to spec:
// each scenario starts fx in tmux with a held fake AI Gateway stream, fills
// the screen with one long reply, so each transcript update repaints slowly
// and fx can paint between the lifecycle events of a call, then streams one
// step's tool calls the way a provider does: a call's start with its tool's
// name, then its arguments a few characters at a time. fx records the
// terminal (FX_RECORD); once the turn ends, the tape is replayed into frames,
// and in each frame the driver counts the lines of the live tool group above
// the activity line. TLC then checks that the trace, each call's Start and
// Facts and every change of that count, is a behavior of the model's design:
// the model takes the same driver actions in the same order, its own steps
// (the pending label, the label that names a call, the runs, the ends, the
// paints) at any time, and its Lines passes through each recorded count in
// the same order. A frame can skip a count the model passes through between
// two paints, but every count it showed must be one the model says at that
// point. fx applies an event well after the driver sends it, since every
// repaint of the full screen is slow, so a frame painted after a send can
// still show the state before it: the send's time only says that each frame
// painted before it comes before the action.
//
// A trace TLC cannot find is a bug in fx or in the model; the failure names
// the first recorded count no behavior shows, and the frames.txt beside the
// trace holds the screen at each count. fx before design B paints a row for a
// call that later folds into a row that already shows, so the group then
// shows fewer lines than a frame it painted, which leaves a blank line above
// the activity line. Design "b", the default, never shows that row, and its
// lines never shrink. FX_TLA_TOOL_ROWS_DESIGN=current checks the same traces
// against the model of that fx instead.
//
//   bun test ./tests/tla/drivers/tool_rows/
//
// Needs tmux, Java with tla2tools.jar, and a built fx (FX_TLA_BIN or
// zig-out/bin/fx).
import { expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, targetModule } from "../lib/context";

const TIMEOUT = 120_000;
const DESIGN = process.env.FX_TLA_TOOL_ROWS_DESIGN ?? "b";
// A reply this long fills the screen before the first call starts.
const PLAN_LINES = 2_500;
const PLAN_END = "PLAN_END_MARKER";
const START_GAP_MS = 20;
const ARGUMENT_CHUNK_CHARS = 4;
const ARGUMENT_CHUNK_GAP_MS = 40;
const SLOW_COMMAND = "sleep 2; echo done";
const FINAL_TEXT = "TOOL_ROWS_DONE";
// Where a tape's header holds the time, in Unix milliseconds, that the first
// frame's delta counts from (`src/core/workspace/record_tape.zig` buildHeader).
const TAPE_START_OFFSET = 9;

type Call = { tool: "toolbox" | "shell"; input: Record<string, unknown> };
type Act = { act: "Start" | "Facts"; call: number; at: number };
type Seen = { lines: number; at: number; frame: number };

const SKILLS = ["atlas", "beacon", "cinder"];
const skill = (name: string): Call => ({ tool: "toolbox", input: { open: name } });
const command: Call = { tool: "shell", input: { action: "run", command: SLOW_COMMAND } };

// Each scenario's calls in stream order, named after the call list in
// ToolRows.tla that holds their row keys.
const SCENARIOS = {
  SkillsAroundCommand: [skill("atlas"), command, skill("beacon"), skill("cinder")],
  Mixed: [skill("atlas"), command, skill("beacon"), command],
} satisfies Record<string, Call[]>;
type ScenarioName = keyof typeof SCENARIOS;

function canRun(): boolean {
  try {
    execFileSync("tmux", ["-V"], { stdio: "ignore" });
    return true;
  } catch {
    return false;
  }
}

const ACTIVITY_LINE = /^. ?(Working|Running|Generating|Thinking) \(\d+s\)/;

// The rows the live tool group shows in one frame, in the model's words
// (`ToolRows.tla` Lines), or null when the frame shows no live group. The
// group is the block of lines that ends just above the activity line, blank
// lines aside, from its `● ` line down. A group of several rows draws each
// as a `├ ` or `└ ` line under a header; a group of one row is its `● ` line
// alone. A group with no row shows nothing, so such a frame says nothing.
export function groupLines(grid: string[]): number | null {
  const lines = grid.map((line) => line.trimEnd());
  const activity = lines.findLastIndex((line) => ACTIVITY_LINE.test(line));
  let at = activity - 1;
  while (at >= 0 && lines[at] === "") at -= 1;
  let rows = 0;
  for (; at >= 0 && lines[at] !== ""; at -= 1) {
    if (lines[at]!.startsWith("● ")) return Math.max(rows, 1);
    if (/^[├└] /.test(lines[at]!)) rows += 1;
  }
  return null;
}

// Each frame's time: the tape's start plus the deltas of every frame up to it.
function frameTimes(tape: string, frames: { index: number; deltaMs: number }[]): Map<number, number> {
  let at = Number(readFileSync(tape).readBigInt64LE(TAPE_START_OFFSET));
  const times = new Map<number, number>();
  for (const frame of frames) {
    at += frame.deltaMs;
    times.set(frame.index, at);
  }
  return times;
}

// Every change of the group's lines across the frames, in frame order. A
// frame that shows no live group says nothing about it.
function observe(grids: Map<number, string[]>, times: Map<number, number>): Seen[] {
  const seen: Seen[] = [];
  let last = 0;
  for (const [frame, grid] of grids) {
    const lines = groupLines(grid);
    if (lines === null || lines === last) continue;
    seen.push({ lines, at: times.get(frame)!, frame });
    last = lines;
  }
  return seen;
}

// How many recorded counts must come before each action: those first shown
// in frames painted before the driver sent it, since fx cannot paint what it
// has not received. A later frame can come before or after the action.
function countsBefore(acts: Act[], seen: Seen[]): number[] {
  return acts.map((act) => seen.filter((view) => view.at < act.at).length);
}

function firstShrink(seen: Seen[]): string | null {
  for (let index = 1; index < seen.length; index += 1) {
    const [before, after] = [seen[index - 1]!, seen[index]!];
    if (after.lines < before.lines) return `frame ${after.frame} shows ${after.lines} lines after frame ${before.frame} showed ${before.lines}`;
  }
  return null;
}

type Trace = { acts: Act[]; seen: Seen[]; before: number[] };

function traceModule({ acts, seen, before }: Trace): string {
  return `---- MODULE ToolRowsTrace ----
\\* Generated by tests/tla/drivers/tool_rows/trace.test.ts: one run of fx.
EXTENDS ToolRows
CONSTANT Upto
VARIABLES i, a

\\* The driver's actions, in the order it sent them.
Acts == << ${acts.map((act) => `<<"${act.act}", ${act.call}>>`).join(", ")} >>
\\* Before[k]: how many recorded counts frames showed before action k was sent.
Before == << ${before.join(", ")} >>
\\* Each change of the group's lines across the frames.
Seen == << ${seen.map((view) => view.lines).join(", ")} >>

Act(k) == IF Acts[k][1] = "Start" THEN Start(Acts[k][2]) ELSE Facts(Acts[k][2])

\\* The steps fx takes on its own, which the driver does not mark.
\\* Calls do not run until every Start/Facts action precedes the step's finish.
Own ==
  \\/ \\E c \\in Calls : Pending(c) \\/ Named(c) \\/ (a > Len(Acts) /\\ (Run(c) \\/ End(c)))
  \\/ Paint
  \\/ Finish

\\* A step keeps the group's lines, changes them to the next recorded count,
\\* or changes them to a count that showed in no frame.
Follow(j) ==
  IF Lines' = Lines THEN i' = j
  ELSE IF j <= Len(Seen) /\\ Seen[j] = Lines' THEN i' = j + 1
  ELSE i' = j

TInit == Init /\\ i = 1 /\\ a = 1
TNext ==
  \\/ /\\ a <= Len(Acts)
     /\\ i > Before[a]
     /\\ Act(a)
     /\\ a' = a + 1
     /\\ Follow(i)
  \\/ Own /\\ a' = a /\\ Follow(i)

\\* TLC reports this broken when a behavior passes through the first Upto
\\* recorded counts and takes every driver action; Trace.cfg sets Upto to all
\\* of the counts.
NotDone == i <= Upto \\/ a <= Len(Acts)
\\* TLC reports this broken when a behavior passes through the first Upto
\\* recorded counts.
NotCounted == i <= Upto
====
`;
}

function traceConfig(name: ScenarioName, upto: number, invariant: string): string {
  return [
    "INIT TInit",
    "NEXT TNext",
    "CONSTANTS",
    `  Design = "${DESIGN}"`,
    '  Mutant = "none"',
    `  Keys <- ${name}`,
    "  Fails = {}",
    '  Class = "nonideal"',
    `  Upto = ${upto}`,
    `INVARIANT ${invariant}`,
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
}

async function checkTrace(name: ScenarioName, trace: Trace) {
  const { seen } = trace;
  const dir = join(artifacts, name);
  mkdirSync(dir, { recursive: true });
  copyFileSync(join(TLA_ROOT, "tool_rows", "ToolRows.tla"), join(dir, "ToolRows.tla"));
  writeFileSync(join(dir, "ToolRowsTrace.tla"), traceModule(trace));
  writeFileSync(join(dir, "Trace.cfg"), traceConfig(name, seen.length, "NotDone"));
  writeFileSync(join(dir, "trace.json"), `${JSON.stringify({ scenario: name, design: DESIGN, ...trace }, null, 2)}\n`);
  const run = await runTlc(dir, "ToolRowsTrace", "Trace.cfg", [], dir);
  if (run.violated === "NotDone") return;
  // The most recorded counts a behavior passes through: the count after them
  // is the first one the design cannot explain.
  const probe = join(dir, "probe");
  mkdirSync(probe, { recursive: true });
  const passes = async (upto: number) => {
    writeFileSync(join(probe, "Probe.cfg"), traceConfig(name, upto, "NotCounted"));
    const probed = await runTlc(probe, "ToolRowsTrace", "Probe.cfg", ["ToolRows.tla", "ToolRowsTrace.tla"], dir);
    return probed.violated === "NotCounted";
  };
  let [passed, missed] = [0, seen.length + 1];
  while (missed - passed > 1) {
    const middle = Math.floor((passed + missed) / 2);
    if (await passes(middle)) passed = middle;
    else missed = middle;
  }
  const where = missed > seen.length
    ? "a behavior shows every recorded count but cannot take every driver action"
    : `no behavior shows recorded count ${missed}, ${seen[missed - 1]!.lines} lines in frame ${seen[missed - 1]!.frame}`;
  const shrink = firstShrink(seen);
  throw new Error(
    `TLC found no behavior of design ${DESIGN} for the ${name} trace (exit ${run.exitCode}); ${where}; ` +
      `the group's lines ${shrink ? `shrank: ${shrink}` : "never shrank"}; see ${dir}\n` +
      `counts: ${seen.map((view) => view.lines).join(" ")}\n${run.output.slice(-1500)}`,
  );
}

function longPlan(): string {
  const lines = Array.from({ length: PLAN_LINES }, (_, index) =>
    `Plan line ${String(index + 1).padStart(4, "0")}: check one module boundary and the tests that cover it again.`);
  return `${lines.join("\n")}\n${PLAN_END}\n`;
}

type Held = { send: (event: object) => void; close: () => void };

// Streams one call as a provider does: its start, which names only the tool,
// then its arguments in small chunks, then the whole call.
async function streamCall(step: Held, acts: Act[], call: number, spec: Call) {
  const id = `call_${call}`;
  const input = JSON.stringify(spec.input);
  acts.push({ act: "Start", call, at: Date.now() });
  step.send({ type: "tool-input-start", id, toolName: spec.tool });
  await Bun.sleep(START_GAP_MS);
  acts.push({ act: "Facts", call, at: Date.now() });
  for (let at = 0; at < input.length; at += ARGUMENT_CHUNK_CHARS) {
    step.send({ type: "tool-input-delta", id, delta: input.slice(at, at + ARGUMENT_CHUNK_CHARS) });
    await Bun.sleep(ARGUMENT_CHUNK_GAP_MS);
  }
  step.send({ type: "tool-input-end", id });
  step.send({ type: "tool-call", toolCallId: id, toolName: spec.tool, input });
}

async function runScenario(name: ScenarioName) {
  const helpers = await targetHelpers();
  const { replayGrids } = await targetModule("info-panel.ts");
  const { readTapeFrames } = await targetModule("render-lab/tape.ts");
  const root = realpathSync(mkdtempSync(join(tmpdir(), `fx-tla-tool-rows-${name}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const tape = join(root, "tool-rows.fxtape");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  for (const skillName of SKILLS) {
    mkdirSync(join(home, ".fx", "skills", skillName), { recursive: true });
    writeFileSync(
      join(home, ".fx", "skills", skillName, "SKILL.md"),
      `---\nname: ${skillName}\ndescription: The ${skillName} test skill.\n---\nThe ${skillName} skill body.\n`,
    );
  }
  const encoder = new TextEncoder();
  const streams: Held[] = [];
  const keepAlives: ReturnType<typeof setInterval>[] = [];
  const gateway = helpers.startDynamicFakeGateway(() => {
    let keepAlive: ReturnType<typeof setInterval> | undefined;
    return new Response(
      new ReadableStream<Uint8Array>({
        start(controller) {
          keepAlive = setInterval(() => controller.enqueue(encoder.encode(": hold\n\n")), 50);
          keepAlives.push(keepAlive);
          streams.push({
            send: (event) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`)),
            close: () => {
              clearInterval(keepAlive);
              controller.enqueue(encoder.encode("data: [DONE]\n\n"));
              controller.close();
            },
          });
        },
        cancel() {
          if (keepAlive) clearInterval(keepAlive);
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  });
  const session = await helpers.TmuxSession.create({
    cmd: shellQuote(binary),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-tool-rows-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_PERMISSION_MODE: "full-access",
      FX_RECORD: tape,
    },
    stderrPath: join(root, "stderr.log"),
    width: 100,
    height: 30,
  });
  const acts: Act[] = [];
  let seen: Seen[] = [];
  try {
    await session.waitForComposer(TIMEOUT);
    await session.sendLiteral(`Scenario ${name}.`);
    await session.waitForPane((pane: string) => pane.includes(`Scenario ${name}.`), TIMEOUT);
    session.sendKeysImmediate(["Enter"]);
    await session.waitForPane(() => streams.length === 1, TIMEOUT);
    const step = streams[0]!;
    step.send({ type: "text-start", id: "plan" });
    step.send({ type: "text-delta", id: "plan", delta: longPlan() });
    step.send({ type: "text-end", id: "plan" });
    await session.waitForText(PLAN_END, TIMEOUT);
    for (const [index, call] of SCENARIOS[name].entries()) await streamCall(step, acts, index + 1, call);
    step.send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
    step.close();
    // The next step's request comes once the calls ran.
    await session.waitForPane(() => streams.length === 2, TIMEOUT);
    const answer = streams[1]!;
    answer.send({ type: "text-start", id: "answer" });
    answer.send({ type: "text-delta", id: "answer", delta: `${FINAL_TEXT}\n` });
    answer.send({ type: "text-end", id: "answer" });
    answer.send({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: 4 }, outputTokens: { total: 6 } } });
    answer.close();
    await session.waitForReplyAndTurnEnd(FINAL_TEXT, TIMEOUT);
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(readFileSync(join(root, "stderr.log"), "utf8")).toBe("");
    const grids: Map<number, string[]> = replayGrids(binary, tape, join(root, "replay"));
    const times = frameTimes(tape, readTapeFrames(tape, { ignoreTruncatedTail: true }));
    seen = observe(grids, times);
    // The screen at each recorded change, for whoever reads a failure.
    mkdirSync(join(artifacts, name), { recursive: true });
    writeFileSync(join(artifacts, name, "frames.txt"), seen.map((view) =>
      `frame ${view.frame}, ${view.lines} lines:\n${grids.get(view.frame)!.map((line) => line.trimEnd()).join("\n")}\n`).join("\n"));
  } finally {
    for (const keepAlive of keepAlives) clearInterval(keepAlive);
    await session.kill();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
  await checkTrace(name, { acts, seen, before: countsBefore(acts, seen) });
}

for (const name of Object.keys(SCENARIOS) as ScenarioName[]) {
  test.skipIf(!canRun())(`${name}: the live group's lines follow design ${DESIGN}`, async () => {
    await runScenario(name);
  }, TIMEOUT * 4);
}

test("the group reader counts the rows each live group shows", () => {
  const plan = ["  Plan line 2499: check one module boundary.", "  Plan line 2500: check the tests.", "  PLAN_END_MARKER"];
  const below = ["", "• Running (3s) (↑7 ↓52k)", "", "┃", "", "full access · gpt-5"];
  expect(groupLines([...plan, "", "● Preparing a tool call", ...below])).toBe(1);
  expect(groupLines([...plan, "", "● Reading skill atlas", ...below.map((line) => line.replace("•", " "))])).toBe(1);
  const header = "● Reading a skill · preparing 1 call";
  expect(groupLines([...plan, "", header, "├ Reading skill atlas", "└ Writing a command: sleep, echo", ...below])).toBe(2);
  expect(groupLines([...plan, "", header, "├ Reading skill atlas", "├ Writing a command: sleep, echo", "└ Preparing a tool call", ...below])).toBe(3);
  // A row that folded leaves a blank line above the activity line.
  expect(groupLines([...plan, "", header, "├ Reading skill atlas", "└ Writing a command: sleep, echo", "", ...below])).toBe(2);
  // Before the first call, and once the answer follows the group.
  expect(groupLines([...plan, "", "• Generating (0s) (↑7 ↓52k)", "", "┃"])).toBe(null);
  expect(groupLines([...plan, "", "● Read skill atlas", "", "  TOOL_ROWS_DONE", "", "• Working (5s)", "", "┃"])).toBe(null);
  // After the turn, with no activity line.
  expect(groupLines([...plan, "", "● Read skill atlas", "", "┃"])).toBe(null);
});
