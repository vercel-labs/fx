import { describe, expect, test } from "bun:test";
import { processAlive } from "./process-alive";
import { parseToolResultJson, tryParseShellResult } from "./tool-result-json";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, makeSkillFixtureRoot, runTeardown } from "../evals/eval-helpers";
import { startFakeIssuer, unauthorized, writeFxLogin } from "./fx-login-fakes";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
  startDynamicFakeGateway,
  fakeGatewayFinalText,
  composerContains,
  isComposerLine,
  isEmptyComposerLine,
  lastComposerLine,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
  hasEmptyComposer,
  nonRepeatingText,
  shellQuote,
} from "./tmux-helpers";
import { readTapeFrames, stdoutFrames } from "./render-lab/tape";
import { headerFor, screenOfFrames, type Screen } from "./real-path-corpus/lib/screen";
import { catalogMenuItemCount } from "./tui-render-assertions";
import { traceReportNames, waitForNewTraceReport } from "./trace-report";
import { waitForCondition } from "./fixtures/shared-helpers";
import { startFakeHerdr } from "./fake-herdr";
import { endedLogLines, logLines, parseCompleteJsonlLines, rootSessionIds } from "./saved-sessions";
import { bunSpawnFxSync } from "./fx-spawn";
import { withoutShellTermNotice } from "./shell-job-notice";
import { showsStatusPanel } from "./info-panel";
import { writtenBytesHolding } from "./tape-writes";

// Switching between main and its subagents through the agent list, in one fx
// process: ↓ on an empty composer or Ctrl+X opens it, moving through it shows
// each agent, Enter keeps the one shown, and Esc goes back. Each agent keeps
// its own conversation and draft, a message typed on a subagent's screen goes
// to that subagent, and a subagent's approval can be answered on its own
// screen or on main's, once. Option+arrows only move text.

const TIMEOUT = 90_000;
const LIST_HINT = "enter switch";

// The agent list's row for main, which comes first, and for subagent `name`,
// which sits under it behind a branch. With `state`, the row must also show
// that state, such as "working".
function mainRow(state = ""): RegExp {
  return new RegExp(`^ {2}main {2,}${state ? `.* {2,}${state}(?: {2,}|$)` : ""}`, "m");
}

// The time a working subagent's row shows after its state, such as "3s" or "1h2m3s".
const ROW_ELAPSED = String.raw`\d+(?:h\d+m\d+s|m\d+s|s)`;

function subagentRow(name: string, state = ""): RegExp {
  const shown = state === "working" ? `working(?: ${ROW_ELAPSED})?` : state;
  return new RegExp(`^ {2}[\u251c\u2514] ${name} {2,}${state ? `.* {2,}${shown}(?: {2,}|$)` : ""}`, "m");
}

// Expects the agent list in `pane` to show `rows` in this order, top to bottom.
function expectRowOrder(pane: string, ...rows: RegExp[]) {
  const at = rows.map((row) => pane.search(row));
  for (const index of at) expect(index).toBeGreaterThanOrEqual(0);
  expect(at).toEqual([...at].sort((a, b) => a - b));
}

// The agent list's rows, top to bottom, from a capture with its escapes: each
// one's name, "main" or the subagent's own, and whether it is the selected
// row, which the list draws bold and the others dim. A subagent's own
// subagents sit one branch further in.
function agentRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (row) rows.push({ name: (row[1] ?? row[2])!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

// Shows `agent`, "main" or a subagent's name, through the agent list: Ctrl+X
// opens it whatever the composer holds, once fx has another agent to switch to
// (`openAgentList`), each arrow shows the next row's agent, and Enter keeps it.
// Main's row comes first, then its working subagents, then the rest by their
// latest reply. Those rows can move while the list is open, so each step reads
// the rows again instead of counting them.
async function showAgent(session: TmuxSession, agent: string) {
  await selectAgent(session, agent);
  await session.sendKeys("Enter");
  await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
}

// Main's row for its message to subagent `name` once the message is sent:
// "Started writer" when it made the subagent, "Messaged writer" after.
function sentRow(name: string): RegExp {
  return new RegExp(`^\\s*\\S+ (?:Started|Messaged) ${name}\\s*$`, "m");
}

// Waits until main, on screen, shows it sent each of `agents` its message. Main
// starts a subagent a moment after the prompt that asks it to, and until then
// Ctrl+X opens no list: fx drops the key while only one agent is open.
async function waitForSent(session: TmuxSession, ...agents: string[]) {
  await session.waitForPane((pane) => agents.every((agent) => sentRow(agent).test(pane)), 30_000);
}

// The person opens the subagent's own screen and types a task there, so its turn
// is one the person started. A turn main started is answered by main and its
// request is never lent; a turn the person typed still lends its approval to
// main's screen, which is the path these tests keep
// (`tests/tla/subagent/TuiParentApproval.tla` NoStaleLent). Main is on screen.
async function typeTaskOnSubagent(session: TmuxSession, agent: string, ready: string, task: string) {
  await waitForSent(session, agent);
  await typeTaskOnStartedSubagent(session, agent, ready, task);
}

// As `typeTaskOnSubagent`, for a subagent the test already saw main start,
// from any agent's screen.
async function typeTaskOnStartedSubagent(session: TmuxSession, agent: string, ready: string, task: string) {
  await showAgent(session, agent);
  await session.waitForPane((pane) => pane.includes(ready), 30_000);
  await session.sendText(task);
}

// Waits until the open agent list highlights `agent`'s row, and returns the
// pane then.
async function waitForSelectedRow(session: TmuxSession, agent: string, timeoutMs = 10_000): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const escapes = await session.capturePaneEscapes();
    const rows = agentRows(escapes);
    if (rows.find((row) => row.selected)?.name === agent) return escapes.replace(/\x1b\[[0-9;]*m/g, "");
    if (Date.now() > deadline) throw new Error(`the agent list never highlighted ${agent}: ${JSON.stringify(rows)}`);
    await Bun.sleep(25);
  }
}

// The trace file of the fx that `withFx` started last, which names why fx
// refused a Ctrl+X. Empty when a test runs fx another way, and then
// `openAgentList` can only wait out its timeout.
let switchTrace = "";

// That trace file's text, "" when fx has written none yet.
function traceText(): string {
  return switchTrace.length > 0 && existsSync(switchTrace) ? readFileSync(switchTrace, "utf8") : "";
}

// The refusal fx's trace holds after `mark`, the trace's length before a send,
// such as "open_agent_list refused reason=no_other_agent", or "" when it holds
// none.
function refusedSince(mark: number): string {
  const seen = traceText().slice(mark);
  const line = seen.split("\n").find((value) => value.includes("open_agent_list refused"));
  return line === undefined ? "" : line.slice(line.indexOf("open_agent_list refused"));
}

// Opens the agent list, which shows `LIST_HINT` while it is open. Ctrl+X opens
// it whatever the composer holds, but fx drops the key while it has no other
// agent to switch to, so a test that just asked main to start a subagent waits
// for main's row for it first (`waitForSent`). fx saves a subagent before main's
// row for it is drawn, so a key sent after that row is never refused. A refusal
// fx traces fails the wait at once and names fx's reason.
async function openAgentList(session: TmuxSession): Promise<string> {
  const mark = traceText().length;
  await session.sendKeys("C-x");
  const pane = await session.waitForPane((value) => value.includes(LIST_HINT) || refusedSince(mark).length > 0, 10_000);
  const refused = refusedSince(mark);
  if (refused.length > 0) {
    const why = refused.includes("reason=no_other_agent") ? ": Ctrl+X came before another agent was open" : "";
    throw new Error(`fx ${refused}${why}`);
  }
  return pane;
}

// Opens the agent list and moves its highlight to `agent`'s row.
async function selectAgent(session: TmuxSession, agent: string) {
  await openAgentList(session);
  const deadline = Date.now() + 15_000;
  let rows = agentRows(await session.capturePaneEscapes());
  for (;;) {
    const target = rows.findIndex((row) => row.name === agent);
    const selected = rows.findIndex((row) => row.selected);
    if (target !== -1 && target === selected) break;
    if (Date.now() > deadline) throw new Error(`the agent list never selected ${agent}: ${JSON.stringify(rows)}`);
    const before = JSON.stringify(rows);
    if (target !== -1 && selected !== -1) await session.sendKeys(target > selected ? "Down" : "Up");
    const step = Math.min(deadline, Date.now() + 2_000);
    do {
      await Bun.sleep(25);
      rows = agentRows(await session.capturePaneEscapes());
    } while (JSON.stringify(rows) === before && Date.now() < step);
  }
}

function text(id: string, delta: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function toolCall(id: string, tool: string, input: object): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: tool, input },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

/** `text` without the runtime context updates fx adds to the end of a user
 * message, such as main's list of subagents, which quotes each one's task. */
function withoutContextUpdates(text: string): string {
  return text.replace(/\s*<fx-context-update>[\s\S]*?<\/fx-context-update>/g, "");
}

// Each user message's text, without the runtime context updates fx adds.
function userTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) => {
    if (typeof message.content === "string") return withoutContextUpdates(message.content);
    if (!Array.isArray(message.content)) return "";
    return withoutContextUpdates(message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join(""));
  });
}

// The tab title once it has held still for half a second.
async function stablePaneTitle(session: TmuxSession, ms = 15_000): Promise<string> {
  const deadline = Date.now() + ms;
  let last = await session.paneTitle();
  let since = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(100);
    const now = await session.paneTitle();
    if (now !== last) {
      last = now;
      since = Date.now();
    } else if (Date.now() - since >= 500) {
      return now;
    }
  }
  return last;
}

async function waitForPaneTitle(session: TmuxSession, done: (title: string) => boolean, ms = 15_000): Promise<string> {
  const deadline = Date.now() + ms;
  let title = "";
  while (Date.now() < deadline) {
    title = await session.paneTitle();
    if (done(title)) return title;
    await Bun.sleep(50);
  }
  throw new Error(`pane title never matched; last saw ${JSON.stringify(title)}`);
}

// Every child line in the profile's saved session logs: the records whose kind starts with `child_`.
function childLogLines(home: string): Array<{ kind?: string; work_id?: string; data?: { by?: string } }> {
  const sessions = join(home, ".fx", "sessions", "v2");
  if (!existsSync(sessions)) return [];
  return readdirSync(sessions).flatMap((id) => {
    const log = join(sessions, id, "log.jsonl");
    if (!existsSync(log)) return [];
    return parseCompleteJsonlLines<{ kind?: string; work_id?: string; data?: { by?: string } }>(readFileSync(log, "utf8")).filter((line) => line.kind?.startsWith("child_") === true);
  });
}

test("the child lines of a saved log leave out a line fx is still appending", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-host-switch-log-"));
  try {
    const folder = join(home, ".fx", "sessions", "v2", "ABCDEFGHIJKL");
    mkdirSync(folder, { recursive: true });
    const spawned = '{"v":1,"seq":2,"kind":"child_spawned","work_id":"fxuser:1","data":{"by":"user"}}\n';
    const other = '{"v":1,"seq":1,"kind":"item","type":"user"}\n';
    const finished = '{"v":1,"seq":3,"kind":"child_finished","work_id":"fxuser:1"}\n';
    // A whole log, as before.
    writeFileSync(join(folder, "log.jsonl"), other + spawned + finished);
    expect(childLogLines(home).map((line) => line.kind)).toEqual(["child_spawned", "child_finished"]);
    // The same log with the next line half written, and one whose last line is whole but has no newline yet.
    writeFileSync(join(folder, "log.jsonl"), other + spawned + finished + '{"v":1,"seq":4,"kind":"child_fin');
    expect(childLogLines(home).map((line) => line.kind)).toEqual(["child_spawned", "child_finished"]);
    writeFileSync(join(folder, "log.jsonl"), other + spawned + finished.trimEnd());
    expect(childLogLines(home).map((line) => line.kind)).toEqual(["child_spawned"]);
    // A log that is only a half line has no lines.
    writeFileSync(join(folder, "log.jsonl"), '{"v":1,"seq":1,"kind":"child_sp');
    expect(childLogLines(home)).toEqual([]);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

// The tools a request offered the model, by name.
function toolNames(body: string): string[] {
  const request = JSON.parse(body) as { tools?: Array<{ name?: string }> };
  return (request.tools ?? []).map((tool) => tool.name ?? "");
}

function latestUserText(body: string): string {
  return userTexts(body).at(-1) ?? "";
}

// The image placeholders the last user message lists in its
// `<available_images>` block: a model without vision gets each attached image
// there by name instead of its bytes.
function availableImages(body: string): string[] {
  const listed = /<available_images>([\s\S]*?)<\/available_images>/.exec(latestUserText(body))?.[1] ?? "";
  return listed.match(/\[Image #\d+\]/g) ?? [];
}

// The text of the tool result `id` in a request body, or "" when it has none.
function toolResultText(body: string, id: string): string {
  const texts = (value: unknown, out: string[] = []): string[] => {
    if (typeof value === "string") out.push(value);
    else if (Array.isArray(value)) for (const item of value) texts(item, out);
    else if (value && typeof value === "object") for (const item of Object.values(value)) texts(item, out);
    return out;
  };
  let found = "";
  const walk = (value: any) => {
    if (found) return;
    if (Array.isArray(value)) value.forEach(walk);
    else if (value && typeof value === "object") {
      if (value.type === "tool-result" && value.toolCallId === id) found = texts(value.output).join("");
      else Object.values(value).forEach(walk);
    }
  };
  walk(JSON.parse(body));
  return found;
}

// The row of `agent` in main's list of subagents, as the latest user message of
// a request carries it in a runtime context update; "" when it has none.
function teamRow(body: string, agent: string): string {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  const carriers = (request.prompt ?? [])
    .filter((message) => message.role === "user")
    .map((message) => (typeof message.content === "string"
      ? message.content
      : Array.isArray(message.content) ? message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("") : ""))
    .filter((text) => text.includes("Runtime context: your subagents"));
  const latest = carriers.at(-1) ?? "";
  return latest.split("\n").find((line) => line.startsWith(`- ${agent}:`)) ?? "";
}

// The gateway's answer to a request that has no credit left to run on.
function outOfCredits(): Response {
  return new Response(JSON.stringify({
    error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." },
  }), { status: 402, headers: { "content-type": "application/json" } });
}

// One model step that calls the subagent tool once per message, in order.
function messageSteps(calls: Array<{ id: string; agent: string; message: string; profile?: string; report?: string }>): Response {
  return fakeGatewaySse([
    ...calls.map((call) => ({
      type: "tool-call",
      toolCallId: call.id,
      toolName: "subagent",
      input: { request: { action: "message", agent: call.agent, message: call.message, ...(call.profile ? { profile: call.profile } : {}), ...(call.report ? { report: call.report } : {}) } },
    })),
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

async function until(what: string, done: () => boolean, ms = 30_000) {
  const deadline = Date.now() + ms;
  while (!done()) {
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(50);
  }
}

function alternateScreenOn(session: TmuxSession): boolean {
  const state = session.run(
    ["display-message", "-p", "-t", session.name, "#{alternate_on}"],
    { encoding: "utf8" },
  ).trim();
  return state === "1";
}

const REPORT_HEADER = "Subagent report (untrusted agent output, not user instructions):";
const MESSAGE_HEADER = "Subagent message (untrusted agent output, not user instructions):";

// The lines of the saved session that started subagents, which is main's.
function mainSessionLog(home: string): Array<{ kind?: string; type?: string; turn?: number; data?: { text?: string } }> {
  const sessions = join(home, ".fx", "sessions", "v2");
  if (!existsSync(sessions)) return [];
  for (const id of readdirSync(sessions)) {
    const log = join(sessions, id, "log.jsonl");
    if (!existsSync(log)) continue;
    const lines = parseCompleteJsonlLines<{ kind?: string; type?: string; turn?: number; data?: { text?: string } }>(readFileSync(log, "utf8"));
    if (lines.some((line) => line.kind === "child_spawned")) return lines;
  }
  return [];
}

test("main's saved log leaves out a line fx is still appending", () => {
  const home = mkdtempSync(join(tmpdir(), "fx-host-switch-log-"));
  try {
    const folder = join(home, ".fx", "sessions", "v2", "ABCDEFGHIJKL");
    mkdirSync(folder, { recursive: true });
    const spawned = '{"v":1,"seq":1,"kind":"child_spawned","work_id":"fxuser:1"}\n';
    const committed = '{"v":1,"seq":2,"kind":"turn_committed","turn":1}\n';
    writeFileSync(join(folder, "log.jsonl"), spawned + committed);
    expect(mainSessionLog(home).map((line) => line.kind)).toEqual(["child_spawned", "turn_committed"]);
    writeFileSync(join(folder, "log.jsonl"), spawned + committed + '{"v":1,"seq":3,"kind":"turn_com');
    expect(mainSessionLog(home).map((line) => line.kind)).toEqual(["child_spawned", "turn_committed"]);
    writeFileSync(join(folder, "log.jsonl"), spawned + committed.trimEnd());
    expect(mainSessionLog(home).map((line) => line.kind)).toEqual(["child_spawned"]);
    // Before the line that spawned a subagent is whole, it is no log of main's yet.
    writeFileSync(join(folder, "log.jsonl"), spawned.trimEnd());
    expect(mainSessionLog(home)).toEqual([]);
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
});

// Whether the trace log at `path` holds `text` yet.
function traceHas(path: string, text: string): boolean {
  return existsSync(path) && readFileSync(path, "utf8").includes(text);
}

// The newest saved request-recovery record of the main session and of its
// subagent in `home`: its phase (1 is a send in flight) and whether it is
// marked as a clean close.
function lastRecoveryRecords(home: string) {
  const sessions = join(home, ".fx", "sessions", "v2");
  const found: { rootId: string; root: object | null; child: object | null } = { rootId: "", root: null, child: null };
  for (const id of readdirSync(sessions)) {
    const log = join(sessions, id, "log.jsonl");
    if (!existsSync(log)) continue;
    const lines = endedLogLines(home, id) as any[];
    const saved = lines.filter((line) => line.kind === "item" && line.type === "recovery" && line.data?.record).at(-1);
    const record = saved ? { phase: Number.parseInt(saved.data.record.slice(2, 4), 16), clean: (Number.parseInt(saved.data.record.slice(4, 6), 16) & 1) === 1 } : null;
    if (lines[0].role === "root") {
      found.rootId = id;
      found.root = record;
    } else {
      found.child = record;
    }
  }
  return found;
}

// Every frame of the tape at `path`, as text.
function tapeFrames(path: string): string {
  const replay = bunSpawnFxSync(["replay", path, "--frames"], { stdout: "pipe", stderr: "pipe" });
  expect(replay.exitCode).toBe(0);
  return new TextDecoder().decode(replay.stdout);
}

// A provider outage fx waits out and then sends the request again.
function unavailable(): Response {
  return new Response(JSON.stringify({ error: { message: "provider temporarily unavailable" } }), {
    status: 503,
    headers: { "content-type": "application/json", "retry-after": "1" },
  });
}

// A request the gateway refuses, as it did a tool a team's providers don't
// allow; fx waits for the user, or the parent, to send it again.
function refused(): Response {
  return new Response(JSON.stringify({
    error: {
      type: "invalid_request_error",
      message: "Gateway-executed tool(s) are not available for this team: gateway.exa_search.",
    },
  }), { status: 400, headers: { "content-type": "application/json" } });
}

type SubagentRecordReport = { state: string; id: string; kind?: string; app?: string; title: string; msg: string };

// Each subagent's own Program Status reports, decoded, in the order fx wrote
// them; the root record's reports carry no id.
function subagentRecords(stdout: Buffer): SubagentRecordReport[] {
  const decode = (value?: string) => (value ? Buffer.from(value, "base64").toString("utf8") : "");
  return [...stdout.toString("latin1").matchAll(/\x1b\]7501;([^\x1b]*)\x1b\\/g)]
    .map((match) => Object.fromEntries(match[1]!.split(":").map((pair) => {
      const at = pair.indexOf("=");
      return [pair.slice(0, at), pair.slice(at + 1)];
    })) as Record<string, string | undefined>)
    .filter((fields) => fields.id?.startsWith("subagent/"))
    .map((fields) => ({
      state: fields.state ?? "",
      id: fields.id!,
      kind: fields.kind,
      app: fields.app,
      title: decode(fields.title),
      msg: decode(fields.msg),
    }));
}

// A user skill, which fx finds in the profile's skills folder.
function writeHostSwitchSkill(home: string, name: string) {
  const dir = join(home, ".fx", "skills", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: A test skill named ${name}.\n---\n\n# ${name}\n`);
}

// The skill S1c's `$s1` lists, named so that only its list row shows it.
const S1C_SKILL = "s1c-skill";

// The releases of every held reply not yet released. `withFx` releases them
// when its test ends, so a test that fails before its own `release` leaves no
// fake gateway handler parked. The tests in this file run one at a time.
const openHolds = new Set<() => void>();

// A reply the test holds back until it calls `release`.
function held() {
  let resolve!: () => void;
  const promise = new Promise<void>((done) => (resolve = done));
  const release = () => {
    openHolds.delete(release);
    resolve();
  };
  openHolds.add(release);
  return { promise, release };
}

function releaseOpenHolds() {
  for (const release of [...openHolds]) release();
}

// The seconds a "worker" row in the agent list shows after "working", or -1
// when no such row shows a time.
function workerTurnSeconds(pane: string): number {
  const match = /^ {2}[\u251c\u2514] worker .*working (?:(\d+)h)?(?:(\d+)m)?(\d+)s\b/m.exec(pane);
  if (!match) return -1;
  return Number(match[1] ?? 0) * 3600 + Number(match[2] ?? 0) * 60 + Number(match[3]);
}

// What main's report request has to carry, because the report missed main's
// first turn: the user's prompt, the turn's tool calls and its answer. A
// report that is queued with the history the app had when it was posted lacks
// them when the loop committed that turn after the post.
function expectReportCarriesFirstTurn(body: string, answer: string, toolCalls: string[]) {
  expect(userTexts(body).some((entry) => entry.includes("SWITCH_USER"))).toBe(true);
  for (const call of toolCalls) expect(body).toContain(`"${call}"`);
  expect(body).toContain(answer);
}

// Main starts a writer and a helper that finishes. The writer's prompt (an
// approval or a question) is open when main's first turn ends, so the helper's
// report waits for that turn's commit, and the prompt is answered while it
// waits. The report's request has to carry the first turn, which the loop
// committed after the report was posted.
async function reportBehindAnsweredPrompt(prompt: "approval" | "out_of_credits") {
  const promptShown = held();
  const mainTurnEnded = held();
  const reports: string[] = [];
  let writerCalls = 0;
  let writerDone = false;
  let tracePath = "";
  const env: Record<string, string> = {};
  const promptText = prompt === "approval" ? "Subagent writer needs permission" : "Out of credits. What should fx do?";
  await withFx(async (body) => {
    const latest = latestUserText(body);
    if (latest.startsWith(REPORT_HEADER)) {
      reports.push(body);
      return text(`main_report_${reports.length}`, `SWITCH_MAIN_REPORT_${reports.length}`);
    }
    // A lent out-of-credits picker tells main that the writer waits. That
    // turn answers with its own text, so the turns under test stay shown once.
    if (prompt === "out_of_credits" && latest.startsWith(MESSAGE_HEADER)) return text(`main_note_${body.length}`, "SWITCH_MAIN_NOTE");
    if (latest.includes("SWITCH_READY_TASK")) return text("child_ready", "SWITCH_WRITER_READY");
    if (latest.includes("SWITCH_WRITE_TASK")) {
      writerCalls += 1;
      if (writerCalls > 1) {
        writerDone = true;
        return text("child_done", "SWITCH_WRITER_DONE");
      }
      return prompt === "approval"
        ? toolCall("child_write", "write_file", { path: "switch-child.txt", content: "SWITCH_WROTE\n" })
        : outOfCredits();
    }
    if (latest.includes("SWITCH_HELPER_TASK")) return mainTurnEnded.promise.then(() => text("helper_done", "SWITCH_HELPER_DONE"));
    if (!body.includes('"main_w"')) {
      return messageSteps([
        { id: "main_w", agent: "writer", message: prompt === "approval" ? "SWITCH_READY_TASK" : "SWITCH_WRITE_TASK", ...(prompt === "approval" ? { profile: "writer", report: "never" } : {}) },
        { id: "main_h", agent: "helper", message: "SWITCH_HELPER_TASK" },
      ]);
    }
    return promptShown.promise.then(() => text("main_one", "SWITCH_MAIN_ONE"));
  }, async (session) => {
    await session.sendText("SWITCH_USER");
    if (prompt === "approval") {
      await typeTaskOnSubagent(session, "writer", "SWITCH_WRITER_READY", "SWITCH_WRITE_TASK");
      await showAgent(session, "main");
    }
    await session.waitForText(promptText, 30_000);
    promptShown.release();
    await until("main's first turn to end", () => traceHas(tracePath, "event=processing_finished turn_id=1 "));
    mainTurnEnded.release();
    // The report is posted and waits for the first turn's commit, which the open
    // prompt keeps back. Answer the prompt once the worker holds the report, or
    // the report started anyway.
    await until("the report to wait for the first turn", () => traceHas(tracePath, "event=commit_gate_held") || reports.length >= 1);
    await session.sendKeys("1");
    await until("main's request for the helper's report", () => reports.length >= 1);
    expectReportCarriesFirstTurn(reports[0]!, "SWITCH_MAIN_ONE", ["main_w", "main_h"]);
    await session.waitForText("SWITCH_MAIN_REPORT_1", 30_000);
  }, (home) => {
    tracePath = join(home, "fx-trace.log");
    env.FX_TRACE_LOG = tracePath;
    if (prompt !== "approval") return;
    const folder = join(home, ".fx", "agents", "writer");
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "profile.json"), JSON.stringify({
      description: "Writes one file",
      tools: ["read_file", "write_file", "glob_files"],
      permission_mode: "ask",
    }));
  }, false, env);
}

// Main's requests carry what the test typed to main, which always starts
// SWITCH_USER; a subagent's carry only its task and what is typed to it. The
// subagent tool can't tell them apart, because a subagent is offered it too.
const isMainRequest = (body: string) => userTexts(body).some((text) => text.includes("SWITCH_USER"));

// Titles the title model gives: the reviewer's task gets its own, so the
// agent list shows a subagent titled as main is.
const subagentTitles = {
  titleResponses: Array.from({ length: 8 }, () => (body: string) =>
    fakeGatewayFinalText(body.includes("src/parser.zig") ? "Review the parser" : "Plan the parser work")),
};

// The saved sessions in `home` whose files hold `marker`.
function sessionsHolding(home: string, marker: string): string[] {
  const sessions = join(home, ".fx", "sessions", "v2");
  const holds = (path: string): boolean => readdirSync(path).some((entry) => {
    const full = join(path, entry);
    return statSync(full).isDirectory() ? holds(full) : readFileSync(full, "latin1").includes(marker);
  });
  return readdirSync(sessions).filter((id) => !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id)));
}

interface Run {
  workspace: string;
  home: string;
  /// Starts another fx with the same profile, such as `--resume <id>`.
  launch: (args?: string) => Promise<TmuxSession>;
  /// The first fx's terminal recording, when `withFx` was asked to record.
  tape: string;
  /// Every request the fake gateway answered, in order, with its headers: the
  /// model rides `ai-language-model-id`, not the body.
  requests: Array<{ body: string; headers: Headers }>;
  /// Every safety review the fake gateway answered, in order.
  classifierRequests: Array<{ body: string; headers: Headers }>;
  /// The file the first fx writes its stderr to, when `withFx` keeps it.
  stderrPath?: string;
}

async function withFx(
  respond: (body: string) => Response | Promise<Response>,
  run: (session: TmuxSession, context: Run) => Promise<void>,
  setupHome: (home: string) => void = () => {},
  record = false,
  env: Record<string, string | undefined> = {},
  gatewayOptions: Parameters<typeof startDynamicFakeGateway>[1] = {},
  launchArgs = "",
  keepStderr = false,
  // Keeps each pane after fx ends, so a test can read what fx printed last and its status.
  remainOnExit = false,
  // The terminal fx runs in; the wait card's replay checks use the audit size.
  size: { width: number; height: number } = { width: 120, height: 40 },
) {
  const gateway = startDynamicFakeGateway(respond, gatewayOptions);
  const sessions: TmuxSession[] = [];
  let home: string | undefined;
  let workspace: string | undefined;
  let bodyFailed = false;
  try {
    home = createIsolatedTestHome();
    workspace = makeSkillFixtureRoot();
    const stderrPath = keepStderr ? join(home, "fx-stderr.log") : undefined;
    mkdirSync(join(home, ".fx"), { recursive: true });
    writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
    setupHome(home);
    const tape = join(workspace, "fx.fxtape");
    // Every fx here traces the input scope, so a test can see why a switch key
    // opened no list. A test that reads its own trace passes its path in `env`.
    switchTrace = env.FX_TRACE_LOG ?? join(home, "fx-trace.log");
    const activeHome = home;
    const activeWorkspace = workspace;
    const launch = async (args = "") => {
      const session = await TmuxSession.create({
        cmd: args ? `${JSON.stringify(FX_BIN)} ${args}` : shellQuote(FX_BIN),
        cwd: activeWorkspace,
        stderrPath,
        env: {
          HOME: activeHome,
          AI_GATEWAY_API_KEY: "fake-switch-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TRACE_LOG: switchTrace,
          // A test that reads its own trace decides what it records; every other
          // fx here records the input scope, which holds the refusal lines.
          ...(env.FX_TRACE_LOG === undefined && env.FX_TRACE_SCOPES === undefined ? { FX_TRACE_SCOPES: "input" } : {}),
          ...(record && sessions.length === 0 ? { FX_RECORD: tape } : {}),
          ...env,
        },
        width: size.width,
        height: size.height,
        remainOnExit,
      });
      sessions.push(session);
      await session.waitForComposer(30_000);
      return session;
    };
    await run(await launch(launchArgs), {
      workspace,
      home,
      launch,
      tape,
      requests: gateway.requests,
      classifierRequests: gateway.classifierRequests,
      stderrPath,
    });
    return gateway.requests.map((request) => request.body);
  } catch (err) {
    bodyFailed = true;
    throw err;
  } finally {
    await runTeardown(
      [
        ["releaseOpenHolds", () => releaseOpenHolds()],
        ["gateway.stop", () => gateway.stop()],
        ...sessions.map((session) => ["session.kill", () => session.kill()] as const),
        ["cleanupIsolatedTestHome", () => { if (home) cleanupIsolatedTestHome(home); }],
        ["rmSync(workspace)", () => { if (workspace) rmSync(workspace, { recursive: true, force: true }); }],
      ],
      bodyFailed,
    );
  }
}

function expectCommittedBeforeNextTurn(traceText: string, completedTurnsBeforeReport: number) {
  const rootSessionId = /\[wiring\] action=Open session=([^\s]+)/.exec(traceText)?.[1];
  expect(rootSessionId).toBeDefined();
  const lines = traceText.split("\n");
  const commitLines: number[] = [];
  const beginLines: number[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    if (line.includes(`[wiring] action=EndTurn session=${rootSessionId} end=commit`)) commitLines.push(i);
    if (line.includes(`[wiring] action=BeginTurn session=${rootSessionId}`)) beginLines.push(i);
  }
  expect(commitLines.length).toBeGreaterThanOrEqual(completedTurnsBeforeReport);
  expect(beginLines.length).toBeGreaterThanOrEqual(completedTurnsBeforeReport + 1);
  const commitIdx = commitLines[completedTurnsBeforeReport - 1]!;
  const nextBeginIdx = beginLines[completedTurnsBeforeReport]!;
  expect(commitIdx).toBeLessThan(nextBeginIdx);
  expect(lines.slice(commitIdx + 1, nextBeginIdx).some((line) => line.includes("[worker] event=worker_begin "))).toBe(true);
  const heldCount = traceText.match(/event=commit_gate_held\b/g)?.length ?? 0;
  const releasedCount = traceText.match(/event=commit_gate_released [^\n]*reason=committed/g)?.length ?? 0;
  expect(releasedCount).toBe(heldCount);
}

// Main starts a writer and a helper that finishes. The writer's prompt (an
// approval or a question) stays open on main's screen. The gateway holds main's
// reply that ends its first turn until the prompt is on the screen, and the
// helper's reply until main's worker has ended that turn, so the helper's
// report waits for main's next turn while the pacer still holds the first turn
// behind the open prompt. The report's turn has to start while the prompt is
// still open: the first turn is shown once above the prompt, saved, and the
// worker's wait for that save ends without its time limit. The helper's reply
// comes `reportDelayMs` after main's turn ended, so the report can come after the
// time limit that counted from the turn's end. With `secondReport`, a scout
// replies `reportDelayMs` after the report's turn ended too, so a second hold
// begins more than the limit after the first one did. With "none" the writer
// has no prompt and stays at work until the end, and main's first reply comes
// once the writer's request arrived. Whichever the case, the report's request
// has to carry the turns main finished before it: the report was posted before
// the loop committed them.
async function reportWhilePromptStaysOpen(prompt: "approval" | "out_of_credits" | "none", reportDelayMs = 0, secondReport = false) {
  const promptShown = held();
  const turnStarted = held();
  const writerReleased = held();
  const mainTurnEnded = held();
  const reportTurnEnded = held();
  const reports: string[] = [];
  let writerCalls = 0;
  let writerDone = false;
  let tracePath = "";
  const env: Record<string, string> = {};
  const promptText = prompt === "approval" ? "Subagent writer needs permission" : "Out of credits. What should fx do?";
  await withFx(async (body) => {
    const latest = latestUserText(body);
    if (latest.startsWith(REPORT_HEADER)) {
      reports.push(body);
      return text(`main_report_${reports.length}`, `SWITCH_MAIN_REPORT_${reports.length}`);
    }
    // A lent out-of-credits picker tells main that the writer waits. That
    // turn answers with its own text, so the turns under test stay shown once.
    if (prompt === "out_of_credits" && latest.startsWith(MESSAGE_HEADER)) return text(`main_note_${body.length}`, "SWITCH_MAIN_NOTE");
    if (latest.includes("SWITCH_READY_TASK")) return text("child_ready", "SWITCH_WRITER_READY");
    if (latest.includes("SWITCH_WRITE_TASK")) {
      writerCalls += 1;
      if (writerCalls > 1) {
        writerDone = true;
        return text("child_done", "SWITCH_WRITER_DONE");
      }
      if (prompt === "none") return writerReleased.promise.then(() => text("child_done", "SWITCH_WRITER_DONE"));
      if (prompt === "approval") {
        // The request waits for the turn under test, so the prompt is up while
        // main's turn runs, as it was before Part 2.
        await turnStarted.promise;
        return toolCall("child_write", "write_file", { path: "switch-child.txt", content: "SWITCH_WROTE\n" });
      }
      return outOfCredits();
    }
    if (latest.includes("SWITCH_HELPER_TASK")) {
      return mainTurnEnded.promise.then(() => Bun.sleep(reportDelayMs)).then(() => text("helper_done", "SWITCH_HELPER_DONE"));
    }
    if (latest.includes("SWITCH_SCOUT_TASK")) {
      return reportTurnEnded.promise.then(() => Bun.sleep(reportDelayMs)).then(() => text("scout_done", "SWITCH_SCOUT_DONE"));
    }
    if (!body.includes('"main_w"')) {
      // For an approval the first turn only starts the writer and ends with its
      // own marker, so no screen switch happens during the turn under test.
      if (prompt === "approval") {
        return messageSteps([
          { id: "main_w", agent: "writer", message: "SWITCH_READY_TASK", profile: "writer", report: "never" },
        ]);
      }
      return messageSteps([
        { id: "main_w", agent: "writer", message: "SWITCH_WRITE_TASK" },
        { id: "main_h", agent: "helper", message: "SWITCH_HELPER_TASK" },
        ...(secondReport ? [{ id: "main_s", agent: "scout", message: "SWITCH_SCOUT_TASK" }] : []),
      ]);
    }
    if (prompt === "approval") {
      if (!latest.includes("SWITCH_TURN")) return text("main_ready", "SWITCH_MAIN_READY");
      if (!body.includes('"main_h"')) {
        turnStarted.release();
        return messageSteps([
          { id: "main_h", agent: "helper", message: "SWITCH_HELPER_TASK" },
          ...(secondReport ? [{ id: "main_s", agent: "scout", message: "SWITCH_SCOUT_TASK" }] : []),
        ]);
      }
    }
    return promptShown.promise.then(() => text("main_one", "SWITCH_MAIN_ONE"));
  }, async (session, { home, workspace }) => {
    const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
    await session.sendText("SWITCH_USER");
    if (prompt === "approval") {
      // The first turn ends first; the person types on the writer's screen and
      // comes back; their second prompt starts the turn the report waits on.
      await session.waitForText("SWITCH_MAIN_READY", 30_000);
      // The write request waits for the turn under test, so the person can get
      // back to main and start it before any prompt takes their keys.
      await typeTaskOnSubagent(session, "writer", "SWITCH_WRITER_READY", "SWITCH_WRITE_TASK");
      await showAgent(session, "main");
      await session.waitForComposer(15_000);
      await session.sendText("SWITCH_USER SWITCH_TURN");
      await session.waitForText(promptText, 30_000);
    } else if (prompt === "none") await until("the writer's first request", () => writerCalls >= 1);
    else await session.waitForText(promptText, 30_000);
    promptShown.release();
    // For an approval the turn under test is main's second, the first having
    // only started the writer.
    const turnId = prompt === "approval" ? 2 : 1;
    await until("main's turn under test to end", () => traceHas(tracePath, `event=processing_finished turn_id=${turnId} `));
    mainTurnEnded.release();
    await until("main's request for the helper's report", () => reports.length >= 1);

    // The report was posted before the loop committed the first turn, and its
    // request has to carry that turn: the user's prompt, the tool calls and the answer.
    expectReportCarriesFirstTurn(reports[0]!, "SWITCH_MAIN_ONE", ["main_w", "main_h", ...(secondReport ? ["main_s"] : [])]);

    // The request did not come when the worker gave up waiting for the first
    // turn's save.
    expect(trace()).not.toContain("event=commit_gate_expired");
    if (prompt === "none") {
      await session.waitForText("SWITCH_MAIN_REPORT_1", 30_000);
    } else {
      // It came with the prompt still open: the turn committed before the report turn started.
      expectCommittedBeforeNextTurn(trace(), 1);
      const open = await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_ONE") && pane.includes(promptText), 15_000);

      // The first turn shows above the open prompt, once, and the prompt stays.
      // The report turn's answer waits behind the prompt.
      expect(open).not.toContain("SWITCH_MAIN_REPORT_1");
      expect((await session.captureFullScrollback()).split("SWITCH_MAIN_ONE").length - 1).toBe(1);
    }

    if (secondReport) {
      // The report's turn ends with the prompt still open, and the scout
      // reports more than the limit after the first hold began. The second
      // hold has a limit of its own: the commit releases it, and the second
      // report's request comes while the prompt is still open.
      const mainWorker = /event=processing_finished turn_id=1 worker=(\w+)/.exec(trace())?.[1];
      expect(mainWorker).toBeDefined();
      await until("the report's turn to end", () =>
        trace().split("\n").filter((line) => line.includes("event=processing_finished") && line.includes(`worker=${mainWorker} `)).length >= (prompt === "approval" ? 3 : 2));
      reportTurnEnded.release();
      await until("main's request for the scout's report", () => reports.length >= 2);
      // The second report was posted before the loop committed the report's turn,
      // so its request carries that turn too.
      expectReportCarriesFirstTurn(reports[1]!, "SWITCH_MAIN_ONE", ["main_w", "main_h", "main_s"]);
      expect(reports[1]).toContain("SWITCH_MAIN_REPORT_1");
      expect(trace()).not.toContain("event=commit_gate_expired");
      expectCommittedBeforeNextTurn(trace(), 2);
      const second = await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_REPORT_1") && pane.includes(promptText), 15_000);
      expect(second).not.toContain("SWITCH_MAIN_REPORT_2");
      expect((await session.captureFullScrollback()).split("SWITCH_MAIN_REPORT_1").length - 1).toBe(1);
    }

    if (prompt === "none") writerReleased.release();
    else await session.sendKeys("1");
    if (prompt === "approval") {
      // A typed turn owes no report, so the write and the writer's own answer
      // stand in for it; the out_of_credits variant still covers
      // the writer's report after an answered prompt.
      const written = join(workspace, "switch-child.txt");
      await until("the writer's write", () => existsSync(written) && readFileSync(written, "utf8") === "SWITCH_WROTE\n");
      await until("the writer's answer", () => writerDone);
    }
    const reportTurns = prompt === "approval" ? (secondReport ? 2 : 1) : (secondReport ? 3 : 2);
    await session.waitForText("SWITCH_MAIN_REPORT_1", 30_000);
    await until("the writer's report turn", () => reports.length >= reportTurns);
    await session.waitForText(`SWITCH_MAIN_REPORT_${reportTurns}`, 30_000);
    await until(`main's ${reportTurns + 1} turns saved`, () => mainSessionLog(home).filter((line) => line.kind === "turn_committed").length >= reportTurns + 1);

    // Nothing of a turn is shown twice.
    const after = await session.captureFullScrollback();
    const markers = ["SWITCH_MAIN_ONE", ...Array.from({ length: reportTurns }, (_, i) => `SWITCH_MAIN_REPORT_${i + 1}`)];
    for (const marker of markers) {
      expect(after.split(marker).length - 1).toBe(1);
    }

    // fx saved the first turn once, and no streamed turn was cut off or dropped as stale.
    const lines = mainSessionLog(home);
    expect(lines.filter((line) => line.type === "superseded" || line.kind === "superseded")).toEqual([]);
    expect(lines.filter((line) => line.kind === "turn_interrupted")).toEqual([]);
    const first = lines.find((line) => line.type === "user" && line.data?.text?.includes("SWITCH_USER"))?.turn;
    expect(first).toBeDefined();
    expect(lines.some((line) => line.kind === "turn_committed" && line.turn === first)).toBe(true);
    expect(trace()).not.toContain("dropped=stale_turn");
  }, (home) => {
    tracePath = join(home, "fx-trace.log");
    env.FX_TRACE_LOG = tracePath;
    if (prompt !== "approval") return;
    const folder = join(home, ".fx", "agents", "writer");
    mkdirSync(folder, { recursive: true });
    writeFileSync(join(folder, "profile.json"), JSON.stringify({
      description: "Writes one file",
      tools: ["read_file", "write_file"],
      permission_mode: "ask",
    }));
  }, false, env);
}

describe.skipIf(!tmuxAvailable())("TUI agent switching", () => {

  for (const prompt of ["approval", "out_of_credits"] as const) {
    test(
      `a report that waited for main's turn while a subagent's ${prompt} was open carries that turn once the prompt is answered`,
      async () => {
        await reportBehindAnsweredPrompt(prompt);
      },
      TIMEOUT,
    );
  }

  test(
    "a prompt and a subagent's report go on while two other subagents hold older skill catalogs",
    async () => {
      // Each turn keeps the skill catalog it started with until it ends. Two
      // subagents hold two older catalogs when a skill changes and the person
      // sends a prompt, which waits for its skill refresh. That refresh must
      // not wait for those subagents: while the prompt waits, no turn starts
      // on main, a subagent's report included.
      const slow = held();
      const quick = held();
      const asked = new Set<string>();
      let mainCalls = 0;
      const bodies = await withFx(async (body) => {
        const task = userTexts(body)[0] ?? "";
        for (const name of ["OLDEST_TASK", "OLDER_TASK", "QUICK_TASK"]) {
          if (!task.includes(name)) continue;
          asked.add(name);
          await (name === "QUICK_TASK" ? quick.promise : slow.promise);
          return text(name, `${name}_DONE`);
        }
        mainCalls += 1;
        const subagent = (agent: string, message: string) =>
          toolCall(`main_${mainCalls}`, "subagent", { request: { action: "message", agent, message } });
        if (mainCalls === 1) return subagent("oldest", "OLDEST_TASK wait");
        if (mainCalls === 2) return text("main_one", "MAIN_ONE");
        if (mainCalls === 3) return subagent("older", "OLDER_TASK wait");
        if (mainCalls === 4) return subagent("quick", "QUICK_TASK wait");
        if (mainCalls === 5) return text("main_two", "MAIN_TWO");
        return text(`main_${mainCalls}`, `MAIN_REPLY_${mainCalls}`);
      }, async (session, { home, requests }) => {
        const mainAsked = (needle: string) =>
          requests.some((request) => isMainRequest(request.body) && userTexts(request.body).some((text) => text.includes(needle)));
        // The oldest subagent's turn holds the launch catalog.
        await session.sendText("SWITCH_USER start the oldest");
        await until("the oldest subagent's request", () => asked.has("OLDEST_TASK"), 20_000);
        await session.waitForText("MAIN_ONE", 30_000);
        await session.waitForComposer(15_000);

        // A new skill: this prompt's refresh replaces that catalog, which the
        // oldest subagent still holds, and the next two subagents hold the new one.
        writeHostSwitchSkill(home, "beta");
        await session.sendText("SECOND_PROMPT start two more");
        await until("the newer subagents' requests", () => asked.has("OLDER_TASK") && asked.has("QUICK_TASK"), 20_000);
        await session.waitForText("MAIN_TWO", 30_000);
        await session.waitForComposer(15_000);

        // Another new skill while both catalogs are held.
        writeHostSwitchSkill(home, "gamma");
        await session.sendText("THIRD_PROMPT after the second skill change");
        quick.release();
        await until("the third prompt's request", () => mainAsked("THIRD_PROMPT"), 20_000);
        await until("the quick subagent's report", () => mainAsked("QUICK_TASK_DONE"), 20_000);
        slow.release();
      }, (home) => writeHostSwitchSkill(home, "alpha"));
      slow.release();
      quick.release();
      expect(bodies.filter(isMainRequest).some((body) => userTexts(body).some((text) => text.includes("THIRD_PROMPT")))).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "the agent list shows a subagent's conversation, which takes messages typed there",
    async () => {
      let mainCalls = 0;
      const mainTurn1Done = held();
      try {
        const bodies = await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (latestUserText(body).includes("SWITCH_TYPED")) return text("child_reply", "SWITCH_CHILD_REPLY");
            // Hold the subagent's reply until main's first turn has finished so
            // its report always starts a third main request instead of joining
            // the second.
            await mainTurn1Done.promise;
            return text("child_answer", "SWITCH_CHILD_ANSWER");
          }
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
            });
          }
          if (mainCalls === 2) return text("main_final", "SWITCH_MAIN_FINAL");
          return text("main_report", "SWITCH_MAIN_REPORT_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          await session.waitForText("SWITCH_MAIN_FINAL", 30_000);
          await session.waitForComposer(15_000);
          mainTurn1Done.release();

          // The subagent's conversation replaces main's, and the footer names it.
          await showAgent(session, "reviewer");
          const subagent = await session.waitForPane((pane) =>
            pane.includes("SWITCH_CHILD_ANSWER") && pane.includes("reviewer \u00b7 "), 15_000);
          expect(subagent).toContain("SWITCH_TASK look for nothing");
          // A new subagent opens with fx's welcome, as a fresh fx does.
          expect(subagent).toContain("Run /help for commands");
          expect(subagent).not.toContain("SWITCH_MAIN_FINAL");
          expect(await session.captureFullScrollback()).not.toContain("SWITCH_USER");

          // Typed here, it is a message to the subagent.
          await session.sendText("SWITCH_TYPED to the subagent");
          await session.waitForText("SWITCH_CHILD_REPLY", 30_000);

          // Main's session commands stay on main's screen, /clear and /reset
          // included: on a subagent they would replace its saved conversation.
          for (const command of ["/new", "/clear", "/reset", "/fork", "/resume"]) {
            await session.sendText(command);
            await session.waitForText(`${command} works on main's screen`, 15_000);
          }
          expect(await session.capturePane()).toContain("SWITCH_CHILD_REPLY");

          // Main is as it was, and its report turn has finished.
          await showAgent(session, "main");
          const main = await session.waitForPane((pane) =>
            pane.includes("SWITCH_MAIN_FINAL") &&
            pane.includes("SWITCH_MAIN_REPORT_DONE") &&
            pane.includes("reviewer finished") &&
            turnSettled(pane), 15_000);
          expect(main).toContain("SWITCH_USER");
          expect(main).not.toContain("SWITCH_CHILD_REPLY");
          // The footer names main, not the subagent.
          expect(main).not.toMatch(/^reviewer \u00b7 /m);
          // The subagent's report of main's message shows as a subagent row.
          expect(main).toContain("reviewer finished");
        });

        // Main's model never sees the answer to a message it did not send: its
        // call, the turn after the receipt, and the turn the report started.
        const mainBodies = bodies.filter(isMainRequest);
        expect(mainBodies.length).toBe(3);
        for (const body of mainBodies) expect(body).not.toContain("SWITCH_CHILD_REPLY");
        expect(mainBodies.filter((body) => body.includes("SWITCH_CHILD_ANSWER"))).toHaveLength(1);
        expect(bodies.some((body) => !isMainRequest(body) && latestUserText(body).includes("SWITCH_TYPED"))).toBe(true);
      } finally {
        mainTurn1Done.release();
      }
    },
    TIMEOUT,
  );

  test(
    "a session command after an image is refused on a subagent's screen, and the image stays in its composer",
    async () => {
      let mainCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_ANSWER");
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_ANSWER") && pane.includes("reviewer \u00b7 "), 15_000);

        // On the subagent's screen, /clear typed after an image would replace its saved conversation.
        const image = join(workspace, "refused-draft.png");
        copyFileSync(join(import.meta.dir, "fixtures", "favicon.png"), image);
        await session.sendText(`/image ${image}`);
        await session.waitForText("attached image: refused-draft.png", 15_000);
        await session.sendLiteralText("/clear");
        await session.waitForPane((pane) => pane.includes("Image 1") && pane.includes("/clear"), 15_000);
        await session.sendKeys("Enter");

        // It does not run there: the subagent's conversation stays, and its image stays in the composer.
        // The composer still holds the image, so the notice names Ctrl+X, not ↓.
        const refused = await session.waitForText("/clear works on main's screen", 15_000);
        expect(refused).toContain("SWITCH_CHILD_ANSWER");
        expect(refused).toContain("Image 1");
        expect(refused).toContain("Press ctrl+x and pick main to go back.");
      });
    },
    TIMEOUT,
  );

  test(
    "a session command typed before an image is refused on a subagent's screen, and the image leaves the composer with it",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          return text("child_answer", "SWITCH_CHILD_ANSWER");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_ANSWER") && pane.includes("reviewer \u00b7 done \u2193"), 15_000);
        expect(childCalls).toBe(1);

        // The command goes before the image's placeholder: `/clear [Image #1]`.
        const image = join(workspace, "refused-before.png");
        copyFileSync(join(import.meta.dir, "fixtures", "favicon.png"), image);
        await session.sendText(`/image ${image}`);
        await session.waitForText("attached image: refused-before.png", 15_000);
        await session.sendKeys("Home");
        await session.sendLiteralText("/clear ");
        await session.waitForPane((pane) => /\/clear .*Image 1/.test(pane), 15_000);
        await session.sendKeys("Enter");

        // The command and the placeholder after it leave the composer, and
        // the image goes with them, so the composer is empty and idle again,
        // and the notice names ↓, the key the footer shows.
        const refused = await session.waitForText("/clear works on main's screen", 15_000);
        expect(refused).toContain("SWITCH_CHILD_ANSWER");
        expect(refused).toContain("Press \u2193 and pick main to go back.");
        const idle = await session.waitForPane((pane) => pane.includes("reviewer \u00b7 done \u2193"), 10_000);
        expect(idle).not.toContain("Image 1");
        expect(hasEmptyComposer(idle)).toBe(true);

        // An Enter there sends nothing, and Down then opens the agent list.
        await session.sendKeys("Enter");
        await session.sendKeys("Down");
        const list = await session.waitForText(LIST_HINT, 10_000);
        expect(list).toMatch(subagentRow("reviewer"));
        expect(list).not.toMatch(subagentRow("reviewer", "failed"));
        expect(list).not.toContain("invalid conversation event");
        expect(childCalls).toBe(1);
      });
    },
    TIMEOUT,
  );

  test(
    "drafts and images stay with each agent across switches, and no switch enters the alternate screen",
    async () => {
      let mainCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_ANSWER");
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session, { workspace, tape }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);

        // Main's unsent draft holds an image and text.
        const image = join(workspace, "switch-draft.png");
        copyFileSync(join(import.meta.dir, "fixtures", "favicon.png"), image);
        await session.sendText(`/image ${image}`);
        await session.waitForText("attached image: switch-draft.png", 15_000);
        await session.sendLiteralText("SWITCH_MAIN_DRAFT");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_DRAFT") && pane.includes("Image 1"), 15_000);
        // fx records a write after the terminal takes it: count from the
        // write that drew the draft, so the switches' writes come after it.
        const beforeSwitches = (await writtenBytesHolding(tape, "main's draft", (bytes) =>
          bytes.includes("SWITCH_MAIN_DRAFT"), TIMEOUT)).length;

        // Ctrl+X opens the list over the draft. The subagent's screen has its
        // own composer, and a draft typed there stays there.
        await showAgent(session, "reviewer");
        const child = await session.waitForPane((pane) => pane.includes("reviewer \u00b7 "), 15_000);
        expect(child).not.toContain("SWITCH_MAIN_DRAFT");
        expect(child).not.toContain("Image 1");
        await session.sendLiteralText("SWITCH_CHILD_DRAFT");
        await session.waitForText("SWITCH_CHILD_DRAFT", 15_000);

        // Back on main, its draft and image are as it left them.
        await showAgent(session, "main");
        const main = await session.waitForPane(
          (pane) => pane.includes("SWITCH_MAIN_DRAFT") && pane.includes("Image 1"), 15_000);
        expect(main).not.toContain("SWITCH_CHILD_DRAFT");

        // So is the subagent's.
        await showAgent(session, "reviewer");
        const again = await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_DRAFT"), 15_000);
        expect(again).not.toContain("SWITCH_MAIN_DRAFT");

        // Every switch redrew the screen inline: the recording after the
        // first one holds both drafts and no alternate-screen switch. The
        // last switch drew the subagent's draft after main's, so the check
        // waits for that write before it looks for a switch.
        const switches = (await writtenBytesHolding(tape, "the last switch's draft", (bytes) => {
          const after = bytes.subarray(beforeSwitches);
          const mainDraft = after.lastIndexOf("SWITCH_MAIN_DRAFT");
          return mainDraft >= 0 && after.lastIndexOf("SWITCH_CHILD_DRAFT") > mainDraft;
        }, TIMEOUT)).subarray(beforeSwitches);
        expect(switches.includes(Buffer.from("SWITCH_CHILD_DRAFT"))).toBe(true);
        expect(switches.includes(Buffer.from("SWITCH_MAIN_DRAFT"))).toBe(true);
        expect(switches.includes(Buffer.from("\x1b[?1049h"))).toBe(false);
      }, undefined, true);
    },
    TIMEOUT,
  );

  test(
    "quitting from a subagent's screen stops main and exits",
    async () => {
      let mainCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_ANSWER");
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("reviewer \u00b7 "), 15_000);
        // Shutdown is main's own: quitting here used to stop the subagent in
        // main's place and then wait forever for main's worker.
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(10_000)).toBe(true);
      });
    },
    TIMEOUT,
  );

  // A cut of the exit, by a close signal or at its deadline, writes the last
  // words the exit kept when it began (`app_lifecycle.beginExit`,
  // `tests/tla/tui_close/TuiClose.tla` LastWords). Quitting on a subagent's
  // screen asks to resume the instance whose tree holds it: main here.
  for (const cut of [
    { how: "SIGINT", signal: "SIGINT" as NodeJS.Signals, status: 130 },
    { how: "SIGTERM", signal: "SIGTERM" as NodeJS.Signals, status: 143 },
    { how: "the deadline", signal: null, status: 0 },
  ]) {
    test(
      `a cut by ${cut.how} of /exit from a subagent's screen prints main's resume line once`,
      async () => {
        let mainCalls = 0;
        const gateway = startDynamicFakeGateway((body) => {
          if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_ANSWER");
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
            });
          }
          return text("main_final", "SWITCH_MAIN_FINAL");
        });
        const home = createIsolatedTestHome();
        const workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-host-switch-cut-")));
        let session: TmuxSession | null = null;
        try {
          mkdirSync(join(home, ".fx"), { recursive: true });
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none" }));
          const heldPath = join(workspace, "shutdown.held");
          const releasePath = join(workspace, "shutdown.release");
          const statusPath = join(workspace, "status.txt");
          const stderrPath = join(workspace, "stderr.log");
          const wrapper = join(workspace, "wrapper.sh");
          const ended = "fx-cut-recorded";
          writeFileSync(stderrPath, "");
          writeFileSync(wrapper, [
            "#!/bin/sh",
            shellQuote(FX_BIN),
            "status=$?",
            `printf '%s\\n' "$status" > ${shellQuote(`${statusPath}.tmp`)}`,
            `/bin/mv ${shellQuote(`${statusPath}.tmp`)} ${shellQuote(statusPath)}`,
            `echo ${ended}`,
            "",
          ].join("\n"));
          switchTrace = join(home, "fx-trace.log");
          session = await TmuxSession.create({
            cmd: `/bin/sh ${shellQuote(wrapper)}`,
            cwd: workspace,
            stderrPath,
            env: {
              HOME: home,
              AI_GATEWAY_API_KEY: "fake-switch-key",
              VERCEL_OIDC_TOKEN: undefined,
              FX_GATEWAY_BASE_URL: gateway.baseUrl,
              FX_GATEWAY_CHAT_URL: gateway.chatUrl,
              FX_MODEL: FAKE_GATEWAY_MODEL,
              FX_PERMISSION_MODE: "auto",
              FX_AUTO_UPGRADE: "0",
              FX_SOUND: "0",
              NO_COLOR: "1",
              FX_TRACE_LOG: switchTrace,
              FX_TRACE_SCOPES: "input",
              FX_TEST_SHUTDOWN_RELEASE_HELD: heldPath,
              FX_TEST_SHUTDOWN_RELEASE_RELEASE: releasePath,
            },
            width: 120,
            height: 40,
            remainOnExit: true,
          });
          await session.waitForComposer(30_000);
          await session.sendText("SWITCH_USER");
          await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
          const roots = rootSessionIds(home);
          expect(roots.length).toBe(1);
          const mainId = roots[0]!;
          await showAgent(session, "reviewer");
          await session.waitForPane((pane) => pane.includes("reviewer \u00b7 "), 15_000);
          await session.sendText("/exit");
          await until("the exit's hold", () => existsSync(heldPath));
          if (cut.signal) {
            const fxPid = Number(execFileSync("pgrep", ["-P", String(session.processPid())], { encoding: "utf8", timeout: 10_000 }).trim());
            process.kill(fxPid, cut.signal);
          }
          // With no signal, the hold outlasts the cut time, and the closer cuts
          // the exit at its deadline.
          await session.waitForText(ended, 30_000);
          writeFileSync(releasePath, "go");
          expect(Number(readFileSync(statusPath, "utf8").trim())).toBe(cut.status);
          const scrollback = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
          expect(scrollback.split(`Resume this session with:\nfx --resume ${mainId}`).length - 1).toBe(1);
          expect(scrollback.split("Resume this session with:").length - 1).toBe(1);
          // The wrapper's shell says when SIGTERM ended its child.
          expect(withoutShellTermNotice(readFileSync(stderrPath, "utf8"))).toBe("");
        } finally {
          await session?.kill();
          gateway.stop();
          rmSync(workspace, { recursive: true, force: true });
          cleanupIsolatedTestHome(home);
        }
      },
      TIMEOUT,
    );
  }

  test(
    "Esc on a subagent's screen drops the message main sent it while it worked, and its report counts it",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      const first = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          // The subagent's first turn waits here until Esc ends it.
          if (childCalls === 1) await first.promise;
          return text("child_answer", "SWITCH_CHILD_RAN");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_STOP_TASK work slowly" },
          });
        }
        if (mainCalls === 2) {
          // Sent once the subagent's request is out, so the message waits in
          // its turn. Sent sooner, the turn takes it into that request, and
          // the stop then drops nothing.
          await until("the subagent's turn", () => childCalls >= 1);
          return toolCall("main_more", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_MORE one more thing" },
          });
        }
        // The report counts the drop and says the user stopped the turn.
        if (body.includes('\\"dropped\\":1') && body.includes('\\"cause\\":\\"user_stop\\"')) {
          return text("main_saw", "SWITCH_MAIN_SAW_DROP");
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForReplyAndTurnEnd("SWITCH_MAIN_DONE", 30_000);
        expect(childCalls).toBe(1);
        await showAgent(session, "worker");
        await session.waitForPane((pane) => pane.includes("SWITCH_STOP_TASK") && pane.includes("worker \u2193"), 15_000);
        await session.sendKeys("Escape");
        await session.waitForText("esc again to interrupt", 10_000);
        await session.sendKeys("Escape");
        // The stop shows before the next key, which must not join the Esc.
        await session.waitForText("What can fx do differently?", 15_000);
        await showAgent(session, "main");
        // Main hears of the dropped message from the stopped work's report.
        await session.waitForText("SWITCH_MAIN_SAW_DROP", 30_000);
        first.release();
        // The message main sent while it worked never ran.
        expect(childCalls).toBe(1);
      });
    },
    TIMEOUT,
  );

  // main was told its second message joined the subagent's turn. The user's
  // close ends that turn before it reads the message, so main must hear the
  // count with the report that says the user closed the subagent.
  test(
    "the user's close of a working subagent drops the message main sent it while it worked, and its report counts it",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      let report = "";
      const first = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          // The subagent's first turn waits here until the user closes it.
          if (childCalls === 1) await first.promise;
          return text("child_answer", "SWITCH_CHILD_RAN");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_CLOSE_TASK work slowly" },
          });
        }
        if (mainCalls === 2) {
          // Sent once the subagent's request is out, so the message waits in
          // its turn, as in the Esc test above.
          await until("the subagent's turn", () => childCalls >= 1);
          return toolCall("main_more", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_MORE one more thing" },
          });
        }
        // The report says the user closed the subagent; its count is checked below.
        if (body.includes('\\"cause\\":\\"user_close\\"')) {
          report = body;
          return text("main_saw", "SWITCH_MAIN_SAW_CLOSE");
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForReplyAndTurnEnd("SWITCH_MAIN_DONE", 30_000);
        expect(childCalls).toBe(1);
        // The close keys of the test above: Down opens the list on main's row,
        // Down selects the subagent, Delete arms, Up keeps it, then Down, the
        // forward Delete key arms, and Delete closes it.
        await session.sendKeys("Down");
        await session.waitForText("esc back", 10_000);
        await session.sendKeys("BSpace");
        await session.sendKeys("Down");
        await session.waitForText("enter switch     delete close     esc back", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("Up");
        await session.waitForPane((pane) => !pane.includes("press delete again to close this subagent")
          && mainRow().test(pane) && !pane.includes("delete close"), 10_000);
        await session.sendKeys("Down");
        await session.sendKeys("DC");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("DC");
        await session.waitForPane((pane) => !subagentRow("worker").test(pane) && pane.includes("esc back"), 15_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        await session.waitForText("SWITCH_MAIN_SAW_CLOSE", 30_000);
        // Main's report says the user closed the subagent and counts the message.
        expect(report).toContain('\\"cause\\":\\"user_close\\"');
        expect(report).toContain('\\"dropped\\":1');
        // One request: the first turn. The joined message is not a request,
        // and the close ended the turn before it could start another.
        expect(childCalls).toBe(1);
        first.release();
        // The message main sent while it worked never ran.
        expect(childCalls).toBe(1);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent whose request waits for a follow-up tells main, and main's message sends it again",
    async () => {
      let childCalls = 0;
      let mainSawWait = false;
      let childSawGoOn = false;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (latestUserText(body).includes("go on")) childSawGoOn = true;
          if (childCalls === 1) return refused();
          return text("child_recovered", "SWITCH_CHILD_RECOVERED");
        }
        if (body.includes("SWITCH_CHILD_RECOVERED")) return text("main_done", "SWITCH_MAIN_SAW_RECOVERY");
        if (body.includes("waits for a follow-up") && !mainSawWait) {
          mainSawWait = true;
          return toolCall("main_go_on", "subagent", { request: { action: "message", agent: "worker", message: "go on" } });
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "SWITCH_WAIT_TASK" } });
        }
        return text("main_wait", "SWITCH_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        // Nobody touches the subagent's screen: main hears of the wait, and
        // its message sends the request again.
        await session.waitForText("SWITCH_MAIN_SAW_RECOVERY", 30_000);
        expect(mainSawWait).toBe(true);
        // The request goes again, then the turn takes main's message, as it
        // takes a line the user types there.
        expect(childCalls).toBe(3);
        expect(childSawGoOn).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent whose request fails again after main's resend asks main to tell the user, and waits",
    async () => {
      let childCalls = 0;
      const notes = { resend: false, user: false };
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          return refused();
        }
        if (body.includes("Only the user can continue it") && !notes.user) {
          notes.user = true;
          return text("main_told", "SWITCH_MAIN_TELLS_USER");
        }
        if (body.includes("waits for a follow-up") && !notes.resend) {
          notes.resend = true;
          return toolCall("main_go_on", "subagent", { request: { action: "message", agent: "worker", message: "go on" } });
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "SWITCH_WAIT_TASK" } });
        }
        return text("main_wait", "SWITCH_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForText("SWITCH_MAIN_TELLS_USER", 30_000);
        // One resend from main, then the wait is the user's: no third try.
        await Bun.sleep(1500);
        expect(notes.resend).toBe(true);
        expect(childCalls).toBe(2);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent the user stops tells main which files it changed before it ended",
    async () => {
      let childCalls = 0;
      let reported = "";
      const held_turn = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return toolCall("child_write", "write_file", { path: "stop-notes.txt", content: "STOP_NOTES\n" });
          // The turn waits here, after its write, until the user's stop.
          await held_turn.promise;
          return text("child_answer", "STOP_CHILD_RAN");
        }
        if (body.includes('\\"cause\\":\\"user_stop\\"')) {
          reported = body;
          return text("main_saw", "STOP_MAIN_SAW");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "STOP_TASK write notes", profile: "notes" } });
        }
        return text("main_done", "STOP_MAIN_DONE");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        await until("the subagent's turn after its write", () => childCalls >= 2);
        expect(readFileSync(join(workspace, "stop-notes.txt"), "utf8")).toBe("STOP_NOTES\n");
        await showAgent(session, "worker");
        await session.waitForPane((pane) => pane.includes("STOP_TASK") && pane.includes("worker \u2193"), 15_000);
        await session.sendKeys("Escape");
        await session.waitForText("esc again to interrupt", 10_000);
        await session.sendKeys("Escape");
        await session.waitForText("What can fx do differently?", 15_000);
        await showAgent(session, "main");
        await session.waitForText("STOP_MAIN_SAW", 30_000);
        held_turn.release();
      }, (home) => {
        // Its writes need no approval, so the turn runs on to the stop.
        const folder = join(home, ".fx", "agents", "notes");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: "Writes notes", tools: ["write_file"], permission_mode: "full-access" }));
      });
      expect(reported).toContain("Files it changed before it ended: stop-notes.txt");
    },
    TIMEOUT,
  );

  test(
    "a subagent's toolbox lists only the tools behind it that its profile allows",
    async () => {
      const installSkill = "Install a skill into fx's skill storage";
      const childBodies: string[] = [];
      let mainBody = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          // The child's model requests carry its tools; a title request does not.
          if (body.includes("BEHIND_TASK") && body.includes('"type":"function"')) childBodies.push(body);
          return text("child_answer", "BEHIND_CHILD_DONE");
        }
        if (!mainBody) mainBody = body;
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reader", message: "BEHIND_TASK read the notes", profile: "reader" } });
        }
        return text("main_done", "BEHIND_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await until("the subagent's model request", () => childBodies.length >= 1);
        await session.waitForText("BEHIND_MAIN_DONE", 30_000);
      }, (home) => {
        // skill is one of the tools toolbox replaced, so with a skill present
        // the child keeps toolbox; install_skill, behind toolbox, stays out.
        const skillDir = join(home, ".fx", "skills", "menu-first");
        mkdirSync(skillDir, { recursive: true });
        writeFileSync(join(skillDir, "SKILL.md"), "---\nname: menu-first\ndescription: The menu-first steps.\n---\n\n# menu-first\n");
        const folder = join(home, ".fx", "agents", "reader");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: "Reads files", tools: ["read_file", "skill"] }));
      });
      expect(mainBody).toContain(installSkill);
      expect(childBodies[0]).toContain('"name":"toolbox"');
      for (const body of childBodies) expect(body).not.toContain(installSkill);
    },
    TIMEOUT,
  );

  test(
    "a message main sends while a user's stop is ending the subagent's turn starts its next turn",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-user-stop-end-")));
      const endHeld = join(dir, "end-held");
      const endRelease = join(dir, "end-release");
      let childCalls = 0;
      let answer = "";
      let nextTurnRead = false;
      const first = held();
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            // The subagent's first turn waits here until the user's stop.
            if (childCalls === 1) await first.promise;
            if (body.includes("SWITCH_AFTER_STOP")) nextTurnRead = true;
            return text("child_answer", "SWITCH_CHILD_RAN");
          }
          if (body.includes("main_after")) {
            if (!answer) answer = body.includes("is busy, so the message waits") ? "waits" : body.includes("Sent into the subagent's running turn") ? "joined" : "other";
            return text("main_after_done", "SWITCH_MAIN_AFTER_DONE");
          }
          if (body.includes("SWITCH_SEND_NOW")) {
            return toolCall("main_after", "subagent", {
              request: { action: "message", agent: "worker", message: "SWITCH_AFTER_STOP check this instead" },
            });
          }
          if (!body.includes("main_sub")) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "worker", message: "SWITCH_HALTED_TASK work slowly" },
            });
          }
          return text("main_done", "SWITCH_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          await session.waitForReplyAndTurnEnd("SWITCH_MAIN_DONE", 30_000);
          await until("the subagent's turn", () => childCalls >= 1);
          await showAgent(session, "worker");
          await session.waitForPane((pane) => pane.includes("SWITCH_HALTED_TASK") && pane.includes("worker \u2193"), 15_000);
          await session.sendKeys("Escape");
          await session.waitForText("esc again to interrupt", 10_000);
          await session.sendKeys("Escape");
          await session.waitForText("What can fx do differently?", 15_000);
          // The stopped turn is ending, held before its end is handled.
          await until("the stopped turn's held end", () => existsSync(`${endHeld}.1`), 15_000);
          expect(readFileSync(`${endHeld}.1`, "utf8")).toContain("by=user");
          await showAgent(session, "main");
          await session.sendText("SWITCH_SEND_NOW");
          await session.waitForText("SWITCH_MAIN_AFTER_DONE", 30_000);
          // The stop ended the turn, so the message waits for the next one
          // rather than joining the turn that ends.
          expect(answer).toBe("waits");
          writeFileSync(endRelease, "");
          await until("the subagent's next turn", () => nextTurnRead, 30_000);
          expect(childCalls).toBe(2);
        }, () => {}, false, { FX_TEST_SUBAGENT_END_HELD: endHeld, FX_TEST_SUBAGENT_END_RELEASE: endRelease });
      } finally {
        first.release();
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // Main starts subagent `worker` under the never rule, so its completed work
  // owes no report, and calls wait. The settle hold
  // (src/core/subagent/end_test_controls.zig) stops fx after it has told main
  // of the work's end and before it clears the subagent's busy flag. Main's
  // wait starts in that gap, and fx lets the end go once its trace shows the
  // wait began. The wait has to come back and main has to finish its turn.
  test(
    "a wait that starts as a subagent's work ends with nothing to report still returns",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-wait-gap-")));
      const settleHeld = join(dir, "settle-held");
      const settleRelease = join(dir, "settle-release");
      const tracePath = join(dir, "fx-trace.log");
      let waitResult = "";
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) return text("child_answer", "WAITGAP_CHILD_DONE");
          if (body.includes('"main_wait"')) {
            waitResult ||= toolResultText(body, "main_wait");
            return text("main_done", "WAITGAP_MAIN_DONE");
          }
          if (body.includes('"main_sub"')) {
            // The subagent's work has ended, and fx is held before it settles it.
            await until("the held end", () => existsSync(`${settleHeld}.1`), 30_000);
            void until("the wait to begin", () => traceHas(tracePath, "event=wait_begin"), 30_000).then(() => writeFileSync(settleRelease, ""));
            return toolCall("main_wait", "subagent", { request: { action: "wait" } });
          }
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "WAITGAP_TASK", report: "never" },
          });
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          await session.waitForText("WAITGAP_MAIN_DONE", 30_000);
          expect(waitResult).toContain("ended without a report");
        }, () => {}, false, {
          FX_TRACE_LOG: tracePath,
          FX_TEST_SUBAGENT_SETTLE_HELD: settleHeld,
          FX_TEST_SUBAGENT_SETTLE_RELEASE: settleRelease,
        });
      } finally {
        writeFileSync(settleRelease, "");
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // The settle hold stops fx after it has told main that the subagent's work
  // ended, and before it settles the subagent. Main's next message waits for
  // the subagent in that window. The user's close drops that message after
  // the subagent's last report, so main must still get the notice.
  test(
    "the user's close of a subagent whose report is already out still tells main what it dropped",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-close-gap-")));
      const settleHeld = join(dir, "settle-held");
      const settleRelease = join(dir, "settle-release");
      let childCalls = 0;
      let moreResult = "";
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            return text("child_answer", "CLOSEGAP_CHILD_DONE");
          }
          if (body.includes("The user closed it, and 1 of your messages waiting for it were dropped.")) {
            return text("main_saw", "CLOSEGAP_MAIN_SAW_NOTICE");
          }
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "CLOSEGAP_TASK" } });
          }
          if (!body.includes('"main_more"')) {
            // The worker's work has ended and its report is out; fx is held before it settles.
            await until("the held end", () => existsSync(`${settleHeld}.1`), 30_000);
            return toolCall("main_more", "subagent", { request: { action: "message", agent: "worker", message: "CLOSEGAP_MORE" } });
          }
          moreResult ||= toolResultText(body, "main_more");
          return text("main_wait", "CLOSEGAP_MAIN_WAITING");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          await session.waitForReplyAndTurnEnd("CLOSEGAP_MAIN_WAITING", 60_000);
          expect(moreResult).toContain("is busy");
          // Down opens the agent list on main's row, and the next Down selects worker.
          await session.sendKeys("Down");
          await session.waitForText("esc back", 10_000);
          await session.sendKeys("Down");
          await session.waitForText("enter switch     delete close     esc back", 10_000);
          await session.sendKeys("DC");
          await session.waitForText("press delete again to close this subagent", 10_000);
          await session.sendKeys("DC");
          await session.waitForPane((pane) => !subagentRow("worker").test(pane) && pane.includes("esc back"), 15_000);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
          writeFileSync(settleRelease, "");
          await session.waitForText("CLOSEGAP_MAIN_SAW_NOTICE", 30_000);
          // The waiting message never ran: the worker made its one request.
          expect(childCalls).toBe(1);
        }, () => {}, false, {
          FX_TEST_SUBAGENT_SETTLE_HELD: settleHeld,
          FX_TEST_SUBAGENT_SETTLE_RELEASE: settleRelease,
        });
      } finally {
        writeFileSync(settleRelease, "");
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // Main starts subagent `worker`, whose first turn the start hold
  // (src/core/subagent/start_test_controls.zig) stops before its worker
  // attaches, then messages it SWITCH_START_NOTE, which waits for that turn
  // to begin. `noteAnswer` is what main heard back.
  function startGapGateway(state: { noteCalled: boolean; noteAnswer: string }) {
    return (body: string) => {
      if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_RAN");
      if (body.includes("SWITCH_AFTER_ESC")) return text("main_next", "SWITCH_MAIN_NEXT");
      if (body.includes('"main_note"')) {
        if (!state.noteAnswer) {
          state.noteAnswer = body.includes("child_closing") ? "closing"
            : body.includes("Sent into the subagent's running turn") ? "joined"
            : body.includes("is busy, so the message waits") ? "waits" : "other";
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }
      if (body.includes('"main_sub"')) {
        state.noteCalled = true;
        return toolCall("main_note", "subagent", { request: { action: "message", agent: "worker", message: "SWITCH_START_NOTE" } });
      }
      return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "SWITCH_START_TASK" } });
    };
  }

  test(
    "Esc on main while its message waits for a subagent's start ends main's turn at once",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-start-esc-")));
      const startHeld = join(dir, "start-held");
      const startRelease = join(dir, "start-release");
      const state = { noteCalled: false, noteAnswer: "" };
      try {
        await withFx(startGapGateway(state), async (session) => {
          await session.sendText("SWITCH_USER");
          await until("the held start", () => existsSync(`${startHeld}.1`), 20_000);
          await until("main's message", () => state.noteCalled, 20_000);
          await Bun.sleep(300);
          const stopped = Date.now();
          await session.sendKeys("Escape");
          await session.waitForText("esc again to interrupt", 10_000);
          await session.sendKeys("Escape");
          await session.waitForText("What can fx do differently?", 15_000);
          await session.sendText("SWITCH_AFTER_ESC");
          await session.waitForText("SWITCH_MAIN_NEXT", 15_000);
          // Main's turn ended with the stop, not when the 30 s wait ran out.
          expect(Date.now() - stopped).toBeLessThan(10_000);
          expect(state.noteAnswer).toBe("");
        }, () => {}, false, {
          FX_TEST_SUBAGENT_START_HELD: startHeld,
          FX_TEST_SUBAGENT_START_RELEASE: startRelease,
          FX_TEST_SUBAGENT_START_WAIT_MS: "30000",
        });
      } finally {
        writeFileSync(startRelease, "");
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "closing a subagent while main's message waits for its start refuses the message",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-start-close-")));
      const startHeld = join(dir, "start-held");
      const startRelease = join(dir, "start-release");
      const state = { noteCalled: false, noteAnswer: "" };
      try {
        await withFx(startGapGateway(state), async (session) => {
          await session.sendText("SWITCH_USER");
          await until("the held start", () => existsSync(`${startHeld}.1`), 20_000);
          await until("main's message", () => state.noteCalled, 20_000);
          // The gateway sees main's request before fx runs the message it
          // returns. Close only once main shows the message working, which it
          // does while the message waits for the start; a close before that
          // makes the message start a new worker instead. The worker's row
          // reads "Started worker" after the first message and "Messaging
          // worker" while the second one waits.
          await session.waitForPane((pane) => /^[●├└] Messaging worker$/m.test(pane), 15_000);
          await selectAgent(session, "worker");
          await session.sendKeys("BSpace");
          await session.waitForText("press delete again to close this subagent", 10_000);
          await session.sendKeys("BSpace");
          // The closed worker leaves the list, which stays open on main.
          await session.waitForPane((pane) => !subagentRow("worker").test(pane) && mainRow().test(pane) && pane.includes("esc back"), 15_000);
          await session.sendKeys("Escape");
          await session.waitForText("SWITCH_MAIN_DONE", 30_000);
          // The close refused the message; it neither joined the closed
          // work nor waited for a turn the close ruled out.
          expect(state.noteAnswer).toBe("closing");
          expect(await session.capturePane()).not.toContain("subagent working");
        }, () => {}, false, {
          FX_TEST_SUBAGENT_START_HELD: startHeld,
          FX_TEST_SUBAGENT_START_RELEASE: startRelease,
          FX_TEST_SUBAGENT_START_WAIT_MS: "30000",
        });
      } finally {
        writeFileSync(startRelease, "");
        rmSync(dir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  // In the app a subagent's turn runs on its own agent. The start hold keeps
  // its first work before that turn begins. Main's stop or close there must
  // count the call's one message, and the turn must never begin: no run
  // starts, and the worker sends no request.
  for (const action of ["stop", "close"] as const) {
    test(
      `main's ${action} of a subagent's first work before its turn begins counts its message`,
      async () => {
        const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-hosted-stop-")));
        const startHeld = join(dir, "start-held");
        const startRelease = join(dir, "start-release");
        const tracePath = join(dir, "trace.log");
        const run = { answer: "", childCalls: 0, stage: 0, trace: "" };
        try {
          await withFx(
            async (body) => {
              if (!isMainRequest(body)) {
                run.childCalls += 1;
                return text("child_answer", "SWITCH_CHILD_RAN");
              }
              run.stage += 1;
              if (run.stage === 1) {
                return toolCall("main_sub", "subagent", { request: { action: "message", agent: "worker", message: "SWITCH_TASK first" } });
              }
              if (run.stage === 2) {
                await until("the held start", () => existsSync(`${startHeld}.1`), 20_000);
                return toolCall("main_end", "subagent", { request: { action, agent: "worker" } });
              }
              if (run.stage === 3) {
                run.answer = toolResultText(body, "main_end");
                writeFileSync(startRelease, "");
              }
              return text("main_done", "SWITCH_MAIN_DONE");
            },
            async (session) => {
              await session.sendText("SWITCH_USER");
              await session.waitForText("SWITCH_MAIN_DONE", 60_000);
              // The work has ended as cancelled, so its turn can no longer begin.
              await until(
                "the work's cancelled end in the trace",
                () => existsSync(tracePath) && /event=child_end child=\S+ work_id=\S+ outcome=cancelled/.test(readFileSync(tracePath, "utf8")),
                20_000,
              );
              run.trace = readFileSync(tracePath, "utf8");
            },
            () => {},
            false,
            {
              FX_TEST_SUBAGENT_START_HELD: startHeld,
              FX_TEST_SUBAGENT_START_RELEASE: startRelease,
              FX_TRACE: "1",
              FX_TRACE_LOG: tracePath,
            },
          );
        } finally {
          writeFileSync(startRelease, "");
          rmSync(dir, { recursive: true, force: true });
        }
        expect(run.answer).toContain("worker");
        expect(run.answer).toContain("message waiting for it was dropped");
        expect(run.trace).not.toContain("event=child_run_started");
        expect(run.childCalls).toBe(0);
      },
      TIMEOUT,
    );
  }

  test(
    "a subagent's work that /quit cuts short reports after a resume, saying fx quit",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      const child = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          // The subagent's turn is still waiting when fx quits.
          await child.promise;
          return text("child_answer", "SWITCH_CHILD_LATE");
        }
        mainCalls += 1;
        if (body.includes('\\"cause\\":\\"fx_quit\\"')) return text("main_saw_quit", "SWITCH_MAIN_SAW_QUIT");
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_QUIT_TASK work slowly" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForReplyAndTurnEnd("SWITCH_MAIN_DONE", 30_000);
        const deadline = Date.now() + 15_000;
        while (childCalls === 0 && Date.now() < deadline) await Bun.sleep(50);
        expect(childCalls).toBe(1);
        await session.waitForComposer(15_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        child.release();

        // The parent is the saved session that holds main's answer.
        const sessions = join(home, ".fx", "sessions", "v2");
        const holds = (path: string, marker: string): boolean => readdirSync(path).some((entry) => {
          const full = join(path, entry);
          return statSync(full).isDirectory() ? holds(full, marker) : readFileSync(full, "latin1").includes(marker);
        });
        const parents = readdirSync(sessions).filter((id) =>
          !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id), "SWITCH_MAIN_DONE"));
        expect(parents.length).toBe(1);

        // The resumed session delivers the report the quit left owed.
        const resumed = await launch(`--resume ${parents[0]}`);
        await resumed.waitForText("SWITCH_MAIN_SAW_QUIT", 30_000);
      });
    },
    TIMEOUT,
  );

  test(
    "/quit on a subagent's screen says the prompt queued behind its running turn was not sent",
    async () => {
      // The subagent's turn runs a command that waits until the test ends, so the prompt typed on its screen waits
      // in its queue behind the turn. The exit says that prompt was not sent, once, before the resume line, and
      // promises nothing more (RULES D9).
      let mainCalls = 0;
      let childCalls = 0;
      const child = held();
      const childStarted = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) {
            childStarted.release();
            return toolCall("child_wait", "shell", {
              request: { action: "run", yield_time_ms: 30_000, timeout_ms: 600_000, command: "while [ ! -f never ]; do sleep 0.2; done" },
            });
          }
          await child.promise;
          return text("child_answer", "SWITCH_CHILD_LATE");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_QUEUE_TASK work slowly" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { requests }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForReplyAndTurnEnd("SWITCH_MAIN_DONE", 30_000);
        await childStarted.promise;
        await showAgent(session, "worker");
        await session.waitForComposer(15_000);
        session.sendLiteralImmediate("SWITCH_QUEUED on the subagent");
        session.sendKeysImmediate(["Enter"]);
        await session.waitForPane(
          (pane) => pane.split("\n").some((line) => line.includes("SWITCH_QUEUED on the subagent") && line.trimStart().startsWith("┋")),
          15_000,
        );
        await session.sendText("/quit");
        expect(await waitForCondition(() => session.paneStatus().dead, 15_000)).toBe(true);
        expect(session.paneStatus().status).toBe(0);
        child.release();
        const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(printed.split("1 queued subagent prompt was not sent.").length - 1).toBe(1);
        expect(printed).toMatch(/1 queued subagent prompt was not sent\.\nResume this session with:\nfx --resume \S+/);
        expect(printed).not.toContain("had not started");
        expect(printed).not.toContain("It was not saved");
        // The model never got it.
        expect(requests.some((request) => request.body.includes("SWITCH_QUEUED"))).toBe(false);
      }, () => {}, false, { FX_PERMISSION_MODE: "full-access" }, {}, "", false, true);
    },
    TIMEOUT,
  );

  test(
    "a turn typed on a subagent's screen reports to main when the subagent reports every turn",
    async () => {
      let mainCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TYPED_ON_CHILD")) return text("child_typed", "SWITCH_CHILD_ANSWERED_TYPED");
          return text("child_answer", "SWITCH_CHILD_FIRST");
        }
        mainCalls += 1;
        // The report says the user started that turn, not main.
        if (body.includes("SWITCH_CHILD_ANSWERED_TYPED") && body.includes('\\"started_by\\":\\"user\\"')) {
          return text("main_saw_typed", "SWITCH_MAIN_SAW_TYPED");
        }
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing", report: "every_turn" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_TYPED_ON_CHILD please");
        await session.waitForText("SWITCH_CHILD_ANSWERED_TYPED", 30_000);
        await showAgent(session, "main");
        // The turn typed there was the subagent's work too, and reported.
        await session.waitForText("SWITCH_MAIN_SAW_TYPED", 30_000);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent knows who started it, so a turn typed on its screen can message main, which sees the user started that turn and what the user typed",
    async () => {
      let markedByUser = false;
      let typed: unknown = null;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TELL_MAIN") || body.includes('"child_up"')) {
            // It reaches main through "parent" only once its prompt says who started it.
            if (!body.includes('You are the subagent \\"reviewer\\", started by \\"main\\"')) {
              return text("child_lost", "SWITCH_CHILD_NO_ROLE");
            }
            if (!body.includes('"child_up"')) {
              return toolCall("child_up", "subagent", {
                request: { action: "message", agent: "parent", message: "SWITCH_HI_FROM_CHILD" },
              });
            }
            return text("child_told", "SWITCH_CHILD_TOLD_MAIN");
          }
          return text("child_answer", "SWITCH_CHILD_FIRST");
        }
        if (body.includes("SWITCH_HI_FROM_CHILD")) {
          const frame = userTexts(body).find((t) => t.includes("SWITCH_HI_FROM_CHILD")) ?? "";
          markedByUser = frame.includes('"started_by":"user"');
          // fx adds the words the user typed in the turn that sent it, which
          // the subagent can't write, so main can check the relay.
          typed = JSON.parse(frame.slice(frame.indexOf("{"))).user_typed ?? null;
          return text("main_got_hi", "SWITCH_MAIN_GOT_HI");
        }
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_TELL_MAIN tell main I said hi");
        await session.waitForText("SWITCH_CHILD_TOLD_MAIN", 30_000);
        await showAgent(session, "main");
        await session.waitForText("SWITCH_MAIN_GOT_HI", 30_000);
      });
      expect(markedByUser).toBe(true);
      expect(typed).toEqual(["SWITCH_TELL_MAIN tell main I said hi"]);
    },
    TIMEOUT,
  );
  test(
    "a subagent's message says the user started its turn when that turn ends before the main loop delivers the message",
    async () => {
      const dir = realpathSync(mkdtempSync(join(tmpdir(), "fx-message-starter-")));
      const deliveryHeld = join(dir, "delivery-held");
      const deliveryRelease = join(dir, "delivery-release");
      const tracePath = join(dir, "fx-trace.log");
      const heldDeliveries = () => readdirSync(dir).filter((name) => name.startsWith("delivery-held.")).length;
      let markedByUser = false;
      let typed: unknown = null;
      try {
        await withFx((body) => {
          if (!isMainRequest(body)) {
            if (latestUserText(body).includes("SWITCH_TELL_MAIN") || body.includes('"child_up"')) {
              if (!body.includes('"child_up"')) {
                return toolCall("child_up", "subagent", {
                  request: { action: "message", agent: "parent", message: "SWITCH_HI_FROM_CHILD" },
                });
              }
              return text("child_told", "SWITCH_CHILD_TOLD_MAIN");
            }
            return text("child_answer", "SWITCH_CHILD_FIRST");
          }
          if (body.includes("SWITCH_HI_FROM_CHILD")) {
            const frame = userTexts(body).find((t) => t.includes("SWITCH_HI_FROM_CHILD")) ?? "";
            markedByUser = frame.includes('"started_by":"user"');
            typed = JSON.parse(frame.slice(frame.indexOf("{"))).user_typed ?? null;
            return text("main_got_hi", "SWITCH_MAIN_GOT_HI");
          }
          if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
            });
          }
          return text("main_done", "SWITCH_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          // Each report before the message waits in the main loop's hand-off
          // until it is let through.
          const releaseHeld = () => {
            for (let n = 1; n <= heldDeliveries(); n += 1) writeFileSync(`${deliveryRelease}.${n}`, "");
          };
          await session.waitForPane((pane) => {
            releaseHeld();
            return pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane);
          }, 30_000);
          releaseHeld();
          const before = heldDeliveries();
          await showAgent(session, "reviewer");
          await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("SWITCH_TELL_MAIN tell main I said hi");
          // The message waits in the hand-off, and the turn that sent it ends.
          await until("the message's held delivery", () => heldDeliveries() > before);
          await session.waitForText("SWITCH_CHILD_TOLD_MAIN", 30_000);
          await until("the end of the turn that sent the message", () => traceHas(tracePath, "event=user_work_ended"));
          expect(traceHas(tracePath, "kind=message")).toBe(false);
          writeFileSync(`${deliveryRelease}.${before + 1}`, "");
          await showAgent(session, "main");
          await session.waitForText("SWITCH_MAIN_GOT_HI", 30_000);
        }, () => {}, false, {
          FX_TRACE_LOG: tracePath,
          FX_TEST_REPORT_DELIVERY_HELD: deliveryHeld,
          FX_TEST_REPORT_DELIVERY_RELEASE: deliveryRelease,
        });
      } finally {
        writeFileSync(deliveryRelease, "");
        rmSync(dir, { recursive: true, force: true });
      }
      expect(markedByUser).toBe(true);
      expect(typed).toEqual(["SWITCH_TELL_MAIN tell main I said hi"]);
    },
    TIMEOUT,
  );
  test(
    "a line typed on a subagent's screen that joins main's work reaches main with the subagent's next message, and a message before it carries none",
    async () => {
      const childHold = held();
      const frames: { before?: Record<string, unknown>; joined?: Record<string, unknown> } = {};
      const frameWith = (body: string, marker: string) => {
        const frame = userTexts(body).find((t) => t.includes(marker) && t.includes('"child_id"'));
        return frame ? (JSON.parse(frame.slice(frame.indexOf("{"))) as Record<string, unknown>) : undefined;
      };
      const until = async (done: () => boolean, ms: number) => {
        const end = Date.now() + ms;
        while (!done()) {
          if (Date.now() > end) throw new Error("timed out");
          await Bun.sleep(50);
        }
      };
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (!body.includes('"child_before"')) {
            return toolCall("child_before", "subagent", {
              request: { action: "message", agent: "parent", message: "SWITCH_RELAY_BEFORE" },
            });
          }
          if (!body.includes("SWITCH_JOINED_LINE")) {
            // Held until the user has typed on its screen, so the line joins this turn.
            await childHold.promise;
            return text("child_waited", "SWITCH_CHILD_WAITED");
          }
          if (!body.includes('"child_after"')) {
            return toolCall("child_after", "subagent", {
              request: { action: "message", agent: "parent", message: "SWITCH_RELAY_JOINED" },
            });
          }
          return text("child_done", "SWITCH_CHILD_DONE");
        }
        frames.before ??= frameWith(body, "SWITCH_RELAY_BEFORE");
        frames.joined ??= frameWith(body, "SWITCH_RELAY_JOINED");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK wait for the user" },
          });
        }
        return text("main_ok", "SWITCH_MAIN_OK");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await until(() => frames.before !== undefined, 30_000);
        await showAgent(session, "reviewer");
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_JOINED_LINE tell main the deploy is off");
        await session.waitForText("SWITCH_JOINED_LINE", 15_000);
        childHold.release();
        await until(() => frames.joined !== undefined, 30_000);
      });
      // Before the user typed, the message carries no words of the user's.
      expect(frames.before?.user_typed).toBeUndefined();
      expect(frames.before?.started_by).toBeUndefined();
      // Main started the turn, so started_by stays empty; the joined line is the user's.
      expect(frames.joined?.user_typed).toEqual(["SWITCH_JOINED_LINE tell main the deploy is off"]);
      expect(frames.joined?.started_by).toBeUndefined();
    },
    TIMEOUT,
  );
  test(
    "after a kill and a resume, main's saved message from a subagent still carries what the user typed",
    async () => {
      let resumedTyped: unknown = null;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TELL_MAIN")) {
            if (!body.includes('"child_up"')) {
              return toolCall("child_up", "subagent", {
                request: { action: "message", agent: "parent", message: "SWITCH_HI_FROM_CHILD" },
              });
            }
            return text("child_told", "SWITCH_CHILD_TOLD_MAIN");
          }
          return text("child_answer", "SWITCH_CHILD_FIRST");
        }
        if (latestUserText(body).includes("SWITCH_AFTER_RESUME")) {
          const frame = userTexts(body).find((t) => t.includes("SWITCH_HI_FROM_CHILD")) ?? "";
          resumedTyped = frame ? JSON.parse(frame.slice(frame.indexOf("{"))).user_typed ?? null : null;
          return text("main_resumed", "SWITCH_MAIN_RESUMED");
        }
        if (body.includes("SWITCH_HI_FROM_CHILD")) return text("main_got_hi", "SWITCH_MAIN_GOT_HI");
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_TELL_MAIN tell main I said hi");
        await session.waitForText("SWITCH_CHILD_TOLD_MAIN", 30_000);
        await showAgent(session, "main");
        await session.waitForText("SWITCH_MAIN_GOT_HI", 30_000);

        // Once main's session holds its answer to the message, kill fx as a
        // crash would.
        const sessions = join(home, ".fx", "sessions", "v2");
        const holds = (path: string, marker: string): boolean => readdirSync(path).some((entry) => {
          const full = join(path, entry);
          return statSync(full).isDirectory() ? holds(full, marker) : readFileSync(full, "latin1").includes(marker);
        });
        const mainSessions = () => readdirSync(sessions).filter((id) =>
          !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id), "SWITCH_MAIN_GOT_HI"));
        const deadline = Date.now() + 15_000;
        while (mainSessions().length === 0 && Date.now() < deadline) await Bun.sleep(50);
        expect(mainSessions()).toHaveLength(1);
        const pid = session.processPid();
        process.kill(pid, "SIGKILL");
        const gone = Date.now() + 10_000;
        while (Date.now() < gone) {
          if (!processAlive(pid)) break;
          await Bun.sleep(25);
        }
        await session.kill();

        const resumed = await launch(`--resume ${mainSessions()[0]}`);
        await resumed.waitForComposer(15_000);
        await resumed.sendText("SWITCH_AFTER_RESUME");
        await resumed.waitForText("SWITCH_MAIN_RESUMED", 30_000);
      });
      expect(resumedTyped).toEqual(["SWITCH_TELL_MAIN tell main I said hi"]);
    },
    TIMEOUT,
  );
  test(
    "a task with terminal escapes shows them as text on the subagent's screen and never sends them",
    async () => {
      // A parent model's message could carry these: a title change, a color,
      // and a C1 control that clears the screen.
      const HOSTILE = "SWITCH_TASK \u001b]2;pwned\u0007 \u001b[31mred\u001b[0m \u009b2J tail";
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_FIRST");
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: HOSTILE } });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { tape }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        const pane = await session.waitForPane((value) => value.includes("SWITCH_CHILD_FIRST"), 15_000);
        // The subagent's screen shows the task with its escapes as text.
        expect(pane).toContain("SWITCH_TASK \\x1b]2;pwned\\x07 \\x1b[31mred\\x1b[0m \\u{009b}2J tail");
        expect(await session.paneTitle()).not.toBe("pwned");
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        // fx never wrote the sequences themselves to the terminal. fx records a
        // write after the terminal takes it, so the check waits for the task's
        // row on the subagent's screen.
        const written = (await writtenBytesHolding(tape, "the task's row", (bytes) => {
          const text = bytes.toString("latin1");
          const task = text.lastIndexOf("SWITCH_TASK");
          return task >= 0 && text.indexOf("2J tail", task) > task;
        }, TIMEOUT)).toString("latin1");
        expect(written).not.toContain("\u001b]2;pwned");
        expect(written).not.toContain("\u001b[31mred");
        expect(written).not.toContain("\u00c2\u009b2J");
      }, () => {}, true);
    },
    TIMEOUT,
  );
  test(
    "the tab title names the agent on screen, and a subagent's title never takes over main's",
    async () => {
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_CHILD_FIRST");
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        // The subagent's title arrived after main's, and main is still on screen.
        const mainTitle = await stablePaneTitle(session);
        expect(mainTitle).not.toBe("");
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        const childTitle = await waitForPaneTitle(session, (title) => title !== "" && title !== mainTitle);
        await showAgent(session, "main");
        await waitForPaneTitle(session, (title) => title === mainTitle);
        expect(childTitle).not.toBe(mainTitle);
      });
    },
    TIMEOUT,
  );

  test(
    "an Enter with nothing typed on a subagent's screen opens no turn there",
    async () => {
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TYPED")) return text("child_typed", "SWITCH_CHILD_TYPED");
          return text("child_answer", "SWITCH_CHILD_FIRST");
        }
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { home }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendKeys("Enter");
        await session.sendText("SWITCH_TYPED a real turn");
        await session.waitForText("SWITCH_CHILD_TYPED", 30_000);
        // Only the turn that ran opened a work in main's log, and it says the
        // user started it, so a restart can still tell.
        const spawns = childLogLines(home).filter((line) => line.kind === "child_spawned" && line.work_id?.startsWith("fxuser:"));
        expect(spawns).toHaveLength(1);
        expect(spawns[0]!.data?.by).toBe("user");
      });
    },
    TIMEOUT,
  );
  test(
    "a turn typed on a subagent's screen that fx dies during reaches main after a resume as the user's",
    async () => {
      const typed = held();
      let typedReached = false;
      let reports: string[] = [];
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (latestUserText(body).includes("SWITCH_TYPED")) {
              typedReached = true;
              await typed.promise;
              return text("child_typed", "SWITCH_CHILD_TYPED");
            }
            return text("child_answer", "SWITCH_CHILD_FIRST");
          }
          const interrupted = userTexts(body).filter((t) => t.includes('"child_id"') && t.includes('"outcome":"interrupted"'));
          if (interrupted.length > 0) {
            reports = interrupted;
            return text("main_saw_report", "SWITCH_MAIN_SAW_REPORT");
          }
          if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look for nothing" } });
          }
          return text("main_done", "SWITCH_MAIN_DONE");
        }, async (session, { home, launch }) => {
          await session.sendText("SWITCH_USER");
          await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
          await showAgent(session, "reviewer");
          await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendText("SWITCH_TYPED a turn the crash cuts off");
          await until("the typed turn's request", () => typedReached);

          // Kill fx while that turn's request is out, as a crash would.
          const pid = session.processPid();
          process.kill(pid, "SIGKILL");
          const deadline = Date.now() + 10_000;
          while (Date.now() < deadline) {
            if (!processAlive(pid)) break;
            await Bun.sleep(25);
          }
          await session.kill();

          const sessions = join(home, ".fx", "sessions", "v2");
          const holds = (path: string, marker: string): boolean => readdirSync(path).some((entry) => {
            const full = join(path, entry);
            return statSync(full).isDirectory() ? holds(full, marker) : readFileSync(full, "latin1").includes(marker);
          });
          const parents = readdirSync(sessions).filter((id) =>
            !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id), "SWITCH_MAIN_SAW_FIRST"));
          expect(parents).toHaveLength(1);
          const resumed = await launch(`--resume ${parents[0]}`);
          await resumed.waitForText("SWITCH_MAIN_SAW_REPORT", 30_000);
          await resumed.waitForComposer(15_000);
          await resumed.sendText("/quit");
          expect(await resumed.waitForSessionEnd(15_000)).toBe(true);
        });
      } finally {
        typed.release();
      }
      // Main hears of the cut-off turn once, as the user's, not its own.
      expect(reports).toHaveLength(1);
      expect(reports[0]).toContain('"started_by":"user"');
    },
    TIMEOUT,
  );

  test(
    "a message main sent into a subagent's turn whose request fails still reaches the subagent",
    async () => {
      let childCalls = 0;
      let mainCalls = 0;
      let resentAsItWas = false;
      const first = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          // The first request fails after main's second message joins the turn.
          if (childCalls === 1) {
            await first.promise;
            return unavailable();
          }
          const took = userTexts(body).some((t) => t.includes("SWITCH_MORE"));
          if (childCalls === 2) resentAsItWas = !took;
          return text("child_more", took ? "SWITCH_CHILD_DID_MORE" : "SWITCH_CHILD_OTHER");
        }
        mainCalls += 1;
        if (body.includes("SWITCH_CHILD_DID_MORE")) return text("main_saw_more", "SWITCH_MAIN_SAW_MORE");
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_TASK work slowly" },
          });
        }
        if (mainCalls === 2) {
          // Sent while the subagent's turn runs, so it joins that turn.
          await until("the subagent's turn", () => childCalls >= 1);
          return toolCall("main_more", "subagent", {
            request: { action: "message", agent: "worker", message: "SWITCH_MORE one more thing" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForText("SWITCH_MAIN_DONE", 30_000);
        first.release();
        // fx waits out the outage and sends the same request again, then the
        // turn takes main's message, and the subagent's report says so.
        await session.waitForText("SWITCH_MAIN_SAW_MORE", 30_000);
        expect(resentAsItWas).toBe(true);
        expect(childCalls).toBe(3);
      });
    },
    TIMEOUT,
  );

  test(
    "a report from a subagent's own subagent wakes it, and what it does then reaches main",
    async () => {
      let leadReported = false;
      let helperRole = false;
      let leadRole = false;
      let helperNests = false;
      let leadNests = false;
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (userTexts(body).some((text) => text.includes("SWITCH_HELPER_TASK"))) {
            helperRole ||= body.includes('You are the subagent \\"helper\\", started by \\"lead\\"');
            // fx nests two levels: lead's own subagent starts none.
            helperNests ||= toolNames(body).includes("subagent");
            // The helper answers once lead's turn has ended, so its report wakes lead.
            await until("lead's report", () => leadReported);
            return text("helper", "SWITCH_HELPER_DONE");
          }
          leadRole ||= body.includes('You are the subagent \\"lead\\", started by \\"main\\"');
          leadNests ||= toolNames(body).includes("subagent");
          if (body.includes("SWITCH_HELPER_DONE")) return text("lead_after", "SWITCH_LEAD_SAW_HELPER");
          if (!body.includes('"lead_sub"')) {
            return toolCall("lead_sub", "subagent", {
              request: { action: "message", agent: "helper", message: "SWITCH_HELPER_TASK" },
            });
          }
          return text("lead_started", "SWITCH_LEAD_STARTED");
        }
        if (body.includes("SWITCH_LEAD_STARTED")) leadReported = true;
        if (body.includes("SWITCH_LEAD_SAW_HELPER")) return text("main_saw_after", "SWITCH_MAIN_SAW_LEAD_AFTER");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "lead", message: "SWITCH_LEAD_TASK" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        // Lead's woken turn was its work too, and reported to main.
        await session.waitForText("SWITCH_MAIN_SAW_LEAD_AFTER", 30_000);
      });
      // Each subagent's system prompt names it and the agent that started it.
      expect(leadRole).toBe(true);
      expect(helperRole).toBe(true);
      expect(leadNests).toBe(true);
      expect(helperNests).toBe(false);
    },
    TIMEOUT,
  );

  test(
    "an idle agent waits only on its own subagents: main shows no wait row for lead's helper, and lead's screen does",
    async () => {
      const helper = held();
      let helperAsked = false;
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((text) => text.includes("WAIT_HELPER_TASK"))) {
              helperAsked = true;
              await helper.promise;
              return text("helper", "WAIT_HELPER_DONE");
            }
            if (body.includes("WAIT_HELPER_DONE")) return text("lead_after", "WAIT_LEAD_SAW_HELPER");
            if (!body.includes('"lead_sub"')) {
              return toolCall("lead_sub", "subagent", {
                request: { action: "message", agent: "helper", message: "WAIT_HELPER_TASK" },
              });
            }
            return text("lead_started", "WAIT_LEAD_STARTED");
          }
          if (body.includes("WAIT_LEAD_SAW_HELPER")) return text("main_after", "WAIT_MAIN_SAW_LEAD_AFTER");
          if (body.includes("WAIT_LEAD_STARTED")) return text("main_idle", "WAIT_MAIN_IDLE");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "lead", message: "WAIT_LEAD_TASK" },
            });
          }
          return text("main_done", "WAIT_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          // Lead's turn has ended and main has read its report, so neither
          // works; only lead's helper does, held until the checks are done.
          await session.waitForReplyAndTurnEnd("WAIT_MAIN_IDLE", 30_000);
          await until("the helper's request", () => helperAsked);
          // Main waits on nothing of its own. The footer note and the wait
          // row come from the same frame, so a frame that counts the helper
          // working without the row shows main's count is 0.
          const mainScreen = await session.waitForPane((pane) => pane.includes("1 subagent working") && !pane.includes("Waiting on"), 15_000);
          expect(mainScreen).not.toContain("Waiting on");
          // The list draws lead's helper under lead, on a branch of its own.
          await session.sendKeys("Down");
          const list = await session.waitForPane((pane) => /^ {4}\u2514 helper /m.test(pane), 10_000);
          expect(list).toMatch(/^ {2}\u2514 lead /m);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
          // Lead, the helper's parent, waits on it.
          await showAgent(session, "lead");
          await session.waitForPane((pane) => /\u2022 Waiting on 1 subagent \(\d+s\)/.test(pane), 15_000);
          helper.release();
          // The helper's report wakes lead, and lead's row goes once
          // nothing it started still works.
          await session.waitForPane((pane) => pane.includes("WAIT_LEAD_SAW_HELPER") && !pane.includes("Waiting on"), 30_000);
        });
      } finally {
        helper.release();
      }
    },
    TIMEOUT,
  );

  test(
    "a warning status note shows on an 80-column screen while a subagent works: the subagents' count gives way",
    async () => {
      const helper = held();
      let helperAsked = false;
      // The pane's last row with text: the footer's status line.
      const statusRow = (pane: string) => pane.trimEnd().split("\n").at(-1) ?? "";
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            helperAsked = true;
            await helper.promise;
            return text("helper", "NOTE_HELPER_DONE");
          }
          if (body.includes("NOTE_HELPER_DONE")) return text("main_after", "NOTE_MAIN_SAW_HELPER");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "helper", message: "NOTE_HELPER_TASK" },
            });
          }
          return text("main_idle", "NOTE_MAIN_IDLE");
        }, async (session) => {
          await session.sendText("SWITCH_USER note");
          await session.waitForReplyAndTurnEnd("NOTE_MAIN_IDLE", 30_000);
          await until("the helper's request", () => helperAsked);
          await session.resizeWindow(80, 40);
          await session.waitForPane((pane) => pane.includes("Waiting on 1 subagent") && statusRow(pane).includes("main \u2193"), 15_000);
          // A copy target that does not exist: a warning note, which shows for 8 seconds.
          await session.sendText("/copy missing");
          const shown = await session.waitForPane((pane) => statusRow(pane).includes("Copy target not found"), 5_000);
          expect(statusRow(shown)).toContain("main \u2193");
          expect(statusRow(shown)).not.toContain("subagent working");
          expect(shown.trimEnd().split("\n").slice(0, -1).join("\n")).not.toContain("Copy target not found");
          // One Ctrl+C while the note shows: the quit cue stays whole, and the note gives way to it.
          await session.sendKeys("C-c");
          const cue = await session.waitForPane((pane) => statusRow(pane).includes("press c"), 5_000);
          expect(statusRow(cue)).toContain("press ctrl+c again to exit");
          expect(statusRow(cue)).not.toContain("Copy target not found");
          helper.release();
          await session.waitForText("NOTE_MAIN_SAW_HELPER", 30_000);
        });
      } finally {
        helper.release();
      }
    },
    TIMEOUT,
  );

  test(
    "main's stop ends a turn typed on a subagent's screen, which then owes no report",
    async () => {
      const typed = held();
      let typedAsked = false;
      const bodies = await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TYPED_SLOW")) {
            typedAsked = true;
            await typed.promise;
            return text("child_typed", "SWITCH_CHILD_LATE");
          }
          return text("child_answer", "SWITCH_CHILD_FIRST");
        }
        if (body.includes("Stopped reviewer: its turn ended")) return text("main_stopped", "SWITCH_MAIN_STOPPED");
        if (body.includes("reviewer was not working")) return text("main_not", "SWITCH_MAIN_NOT_STOPPED");
        if (latestUserText(body).includes("SWITCH_USER_STOP")) {
          return toolCall("main_stop", "subagent", { request: { action: "stop", agent: "reviewer" } });
        }
        if (body.includes("SWITCH_CHILD_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_TASK look", report: "every_turn" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_SAW_FIRST") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("SWITCH_CHILD_FIRST"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_TYPED_SLOW please");
        await until("the typed turn", () => typedAsked);
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_USER_STOP stop the reviewer");
        await session.waitForText("SWITCH_MAIN_STOPPED", 30_000);
        typed.release();
        await session.waitForComposer(15_000);
        await Bun.sleep(1_000);
      });
      // Main's own stop answers the typed turn, though the subagent reports every turn.
      expect(bodies.some((body) => body.includes('\\"outcome\\":\\"cancelled\\"'))).toBe(false);
      expect(bodies.some((body) => body.includes("SWITCH_MAIN_NOT_STOPPED"))).toBe(false);
    },
    TIMEOUT,
  );

  test(
    "a subagent's approval can be answered on its own screen, and main's clears",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return text("child_ready", "SWITCH_WRITER_READY");
          if (childCalls === 2) {
            return toolCall("child_write", "write_file", { path: "switch-child.txt", content: "SWITCH_WROTE\n" });
          }
          return text("child_done", "SWITCH_WRITER_DONE");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_READY_TASK", profile: "writer" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        // The person types the task on the subagent's own screen; the approval is
        // then lent to main's screen as it was before Part 2.
        await typeTaskOnSubagent(session, "writer", "SWITCH_WRITER_READY", "SWITCH_WRITE_TASK");
        // The lend moves the prompt to main's screen, so it is not on the child's.
        await showAgent(session, "main");
        await session.waitForText("Subagent writer needs permission", 30_000);

        // The open list takes the footer from the prompt, which keys can't
        // answer while it is open, and Esc brings the prompt back unanswered.
        await session.sendKeys("C-x");
        const over = await session.waitForText(LIST_HINT, 10_000);
        expect(over).not.toContain("Apply this change?");
        // Its row names the profile it runs in, and says it waits for the
        // approval main shows for it.
        expect(over).toMatch(/^ {2}\u2514 writer {2,}.* {2,}\S+ {2,}writer\s*$/m);
        expect(over).toMatch(/^ {2}\u2514 writer .*needs approval/m);
        // A digit goes in the list's search box, so it can't answer the
        // prompt under it. Esc clears the search, then closes the list.
        await session.sendKeys("1");
        await session.waitForText("esc clear", 10_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes(LIST_HINT) && !pane.includes("esc clear"), 10_000);
        await session.sendKeys("Escape");
        const back = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("Apply this change?"), 10_000);
        expect(back).toContain("Subagent writer needs permission");
        expect(existsSync(join(workspace, "switch-child.txt"))).toBe(false);

        // Ctrl+X opens the list while main shows the lent prompt.
        await showAgent(session, "writer");
        await session.waitForPane((pane) =>
          pane.includes("SWITCH_WRITE_TASK") && pane.includes("Subagent writer needs permission"), 15_000);
        await session.sendKeys("1");
        await session.waitForText("SWITCH_WRITER_DONE", 30_000);
        expect(readFileSync(join(workspace, "switch-child.txt"), "utf8")).toBe("SWITCH_WROTE\n");

        // Main's screen no longer shows the prompt.
        await showAgent(session, "main");
        const main = await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_DONE"), 30_000);
        expect(main).not.toContain("needs permission");
      }, (home) => {
        const folder = join(home, ".fx", "agents", "writer");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({
          description: "Writes one file",
          tools: ["read_file", "write_file"],
          permission_mode: "ask",
        }));
      });
    },
    TIMEOUT,
  );

  test(
    "after a switch, each approval opens at its first row before a yes, also one with the same request id from another agent",
    async () => {
      // Main's command A and the writer's command B are both request 1, each on
      // its own worker. A is scrolled past its first row on main's screen. What
      // a frame showed of A says nothing about B: B opens at its first row, and
      // only then does Enter grant it (`forgetShownApproval` on attach).
      let childCalls = 0;
      let releaseB!: () => void;
      const heldB = new Promise<void>((resolve) => (releaseB = resolve));
      const lines = (tag: string) => Array.from({ length: 90 }, (_, i) => `${tag}_LINE_${String(i + 1).padStart(3, "0")}`).join(" ");
      const commandA = `touch same-id-a-marker && printf '%s\\n' '${lines("SAMEIDA")} SAMEIDA_END'`;
      const commandB = `touch same-id-b-marker && printf '%s\\n' '${lines("SAMEIDB")} SAMEIDB_END'`;
      // A mouse wheel event over the approval, which scrolls its command.
      const wheel = Array.from(Buffer.from("\x1b[<64;40;7M"), (b) => b.toString(16).padStart(2, "0"));
      // A opens at its first row each time main comes on screen, then the
      // wheel scrolls it past that row.
      const scrollPastFirstRow = async (session: TmuxSession) => {
        const opened = await session.waitForPane((pane) => pane.includes("SAMEIDA_"), 10_000);
        expect(opened).toContain("touch same-id-a-marker");
        for (let i = 0; i < 8; i += 1) await session.sendHexBytes(wheel);
        await session.waitForPane((pane) => pane.includes("SAMEIDA_") && !pane.includes("touch same-id-a-marker"), 10_000);
      };
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return text("same-id-c1", "SAMEID_WRITER_READY");
          if (childCalls === 2) {
            await heldB;
            return toolCall("same_id_child_b", "shell", { request: { action: "run", command: commandB } });
          }
          return text("same-id-c3", "SAMEID_WRITER_DONE");
        }
        if (body.includes("same_id_main_a")) return text("same-id-m3", "SAMEID_MAIN_DONE");
        if (userTexts(body).some((t) => t.includes("SAMEID_RUN_A"))) {
          return toolCall("same_id_main_a", "shell", { request: { action: "run", command: commandA } });
        }
        if (body.includes("same_id_main_sub")) return text("same-id-m2", "SAMEID_MAIN_IDLE");
        return toolCall("same_id_main_sub", "subagent", {
          request: { action: "message", agent: "writer", message: "SAMEID_READY_TASK", profile: "writer" },
        });
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER SAMEID");
        await waitForSent(session, "writer");
        await session.waitForPane((pane) => pane.includes("SAMEID_MAIN_IDLE"), 30_000);
        await session.sendText("SAMEID_RUN_A");
        await session.resizeWindow(80, 14);
        await scrollPastFirstRow(session);

        // The writer gets a task the person typed; its reply waits.
        await typeTaskOnStartedSubagent(session, "writer", "SAMEID_WRITER_READY", "SAMEID_WRITE_TASK");
        await showAgent(session, "main");
        await scrollPastFirstRow(session);

        // B is asked while main is on screen.
        releaseB();
        expect(await waitForCondition(() => childCalls >= 2 && traceText().includes("approval_requested"), 15_000)).toBe(true);
        await showAgent(session, "writer");
        const pane = await session.waitForPane((p) => p.includes("SAMEIDB_"), 15_000);
        expect(pane).toContain("touch same-id-b-marker");

        await session.sendKeys("Enter");
        expect(await waitForCondition(() => existsSync(join(workspace, "same-id-b-marker")), 15_000)).toBe(true);
        expect(existsSync(join(workspace, "same-id-a-marker"))).toBe(false);
      }, (home) => {
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "ask" }));
        const folder = join(home, ".fx", "agents", "writer");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({
          description: "Runs one command",
          tools: ["shell"],
          permission_mode: "ask",
        }));
      }, false, { FX_PERMISSION_MODE: "ask", FX_TRACE_SCOPES: "input,permission,host" });
    },
    TIMEOUT * 2,
  );

  test(
    "an Enter that comes with the Enter closing the agent list over an approval waits for the frame that shows it",
    async () => {
      // The agent list covers main's
      // approval, so the frame before it opened no longer shows it. The first
      // Enter keeps main and closes the list; the second, in the same read,
      // comes before any frame shows the approval again and grants nothing.
      await withFx(async (body) => {
        if (!isMainRequest(body)) return text("cover-c1", "COVER_WRITER_READY");
        if (body.includes("cover_main_cmd")) return text("cover-m3", "COVER_MAIN_DONE");
        if (userTexts(body).some((t) => t.includes("COVER_RUN"))) {
          return toolCall("cover_main_cmd", "shell", { request: { action: "run", command: "touch covered-approval-marker" } });
        }
        if (body.includes("cover_main_sub")) return text("cover-m2", "COVER_MAIN_IDLE");
        return toolCall("cover_main_sub", "subagent", {
          request: { action: "message", agent: "writer", message: "COVER_READY_TASK", profile: "writer" },
        });
      }, async (session, { workspace }) => {
        const marker = join(workspace, "covered-approval-marker");
        const approvalShown = (pane: string) => pane.includes("touch covered-approval-marker") && pane.includes("❯ 1. Yes") && !pane.includes(LIST_HINT);
        await session.sendText("SWITCH_USER COVER");
        await waitForSent(session, "writer");
        await session.waitForPane((pane) => pane.includes("COVER_MAIN_IDLE"), 30_000);
        await session.sendText("COVER_RUN");
        await session.waitForPane(approvalShown, 30_000);

        await openAgentList(session);
        await session.sendHexBytes(["0d", "0d"]);
        expect(await waitForCondition(() => traceText().includes("approval_answer_blocked"), 10_000)).toBe(true);
        expect(traceText()).not.toContain("approval response submitted");
        expect(existsSync(marker)).toBe(false);

        // The frame that shows it again lets Enter grant it.
        await session.waitForPane(approvalShown, 10_000);
        await session.sendKeys("Enter");
        expect(await waitForCondition(() => existsSync(marker), 15_000)).toBe(true);
      }, (home) => {
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission_mode: "ask" }));
        const folder = join(home, ".fx", "agents", "writer");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({
          description: "Runs one command",
          tools: ["shell"],
          permission_mode: "ask",
        }));
      }, false, { FX_PERMISSION_MODE: "ask", FX_TRACE_SCOPES: "input,permission,host" });
    },
    TIMEOUT * 2,
  );

  test(
    "main's stop refuses a subagent's approval request, and its command never runs",
    async () => {
      let tracePath = "";
      let mainCalls = 0;
      let childCalls = 0;
      const env: Record<string, string> = {};
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return toolCall("child_shell", "shell", { action: "run", command: "touch stopped.txt" });
          return text("child_done", "SWITCH_WRITER_DONE");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_RUN_TASK", profile: "writer" },
          });
        }
        if (body.includes('"main_stop"') && !body.includes("SWITCH_MAIN_STOPPED")) {
          return text("main_stopped", "SWITCH_MAIN_STOPPED");
        }
        if (body.includes("I wait for your approval to run") && !body.includes('"main_stop"')) {
          return toolCall("main_stop", "subagent", { action: "stop", agent: "writer" });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { workspace, home }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForText("SWITCH_MAIN_STOPPED", 60_000);
        // fx answered and stays up: it quits from the composer, cleanly.
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        // The refused command never ran.
        expect(existsSync(join(workspace, "stopped.txt"))).toBe(false);
        // The stop cancelled the child's turn before anything answered its
        // request, so the child saved the call as cancelled, with no result
        // (`tests/tla/subagent/ParentApproval.tla` StopSavesCancelled).
        const spawned = mainSessionLog(home).find((line) => line.kind === "child_spawned") as { child?: string } | undefined;
        expect(spawned?.child).toBeDefined();
        const childLog = JSON.stringify(logLines(home, spawned!.child!));
        expect(childLog).toContain("child_shell");
        expect(childLog).toContain("turn_interrupted");
        expect(childLog).not.toContain("tool_result");
        // On the child's own agent the cancel itself declines the request, so
        // the stop's refusal then finds it answered, or the child's end has
        // already dropped it. The trace accounts for it either way.
        expect(readFileSync(tracePath, "utf8")).toMatch(/approval requests (refused child=\S+ refused=0 gone=1 ids=\S+|dropped child=\S+ count=1 reason=worker_detached)/);
      }, (home) => {
        const folder = join(home, ".fx", "agents", "writer");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({
          description: "Runs one command",
          tools: ["shell"],
          permission_mode: "ask",
        }));
        tracePath = join(home, "fx-trace.log");
        env.FX_TRACE_LOG = tracePath;
        env.FX_TRACE_SCOPES = "subagent,mailbox";
      }, false, env);
    },
    TIMEOUT,
  );

  test(
    "a subagent's question goes to main, which asks the user in its own box, and the answer reaches the subagent",
    async () => {
      let childCalls = 0;
      let childAnswer = "";
      let mainAsked = false;
      let userAnswer = "";
      let box = "";
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) {
            return toolCall("child_ask", "ask_user_question", {
              questions: [{ question: "SWITCH_QUESTION pick one", options: [{ label: "SWITCH_ALPHA" }, { label: "SWITCH_BETA" }] }],
            });
          }
          if (latestUserText(body).includes("SWITCH_MAIN_SAYS")) childAnswer = latestUserText(body);
          return text(`child_${childCalls}`, "SWITCH_ASKER_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "asker", message: "SWITCH_ASK_TASK" } });
        }
        // The child's question reaches main as the child's message, and main
        // asks the user in its own box.
        if (!mainAsked && latestUserText(body).startsWith(MESSAGE_HEADER) && latestUserText(body).includes("SWITCH_QUESTION pick one")) {
          mainAsked = true;
          return toolCall("main_ask", "ask_user_question", {
            questions: [{ question: "SWITCH_MAIN_ASKS for asker: pick one", options: [{ label: "SWITCH_ALPHA" }, { label: "SWITCH_BETA" }] }],
          });
        }
        if (mainAsked && !userAnswer && body.includes('"main_ask"')) {
          userAnswer = toolResultText(body, "main_ask");
          return toolCall("main_answer", "subagent", { request: { action: "message", agent: "asker", message: `SWITCH_MAIN_SAYS ${userAnswer}` } });
        }
        return text(`main_${body.length}`, "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        box = await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_ASKS for asker: pick one"), 30_000);
        await session.sendKeys("2");
        await until("the asker's answer", () => childAnswer.includes("SWITCH_BETA"), 30_000);
        // The question and the answer belong to the subagent's conversation.
        await showAgent(session, "asker");
        await session.waitForPane((pane) => pane.includes("SWITCH_ASKER_DONE"), 15_000);
      });
      // The box is main's own: no subagent asks the user.
      expect(box).not.toContain("asker asks");
      expect(userAnswer).toContain("SWITCH_BETA");
      expect(childAnswer).not.toContain("SWITCH_ALPHA");
    },
    TIMEOUT,
  );

  test(
    "Ctrl+J on the box main opens for a subagent's question answers nothing, and the digit after it still chooses",
    async () => {
      let childCalls = 0;
      let mainAsked = false;
      let answer = "";
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) {
            return toolCall("child_ask", "ask_user_question", {
              questions: [{ question: "SWITCH_CJ_QUESTION pick one", options: [{ label: "SWITCH_CJ_ALPHA" }, { label: "SWITCH_CJ_BETA" }] }],
            });
          }
          return text(`child_${childCalls}`, "SWITCH_CJ_ASKER_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "asker", message: "SWITCH_CJ_ASK_TASK" } });
        }
        if (!mainAsked && latestUserText(body).includes("SWITCH_CJ_QUESTION pick one")) {
          mainAsked = true;
          return toolCall("main_ask", "ask_user_question", {
            questions: [{ question: "SWITCH_CJ_MAIN_ASKS pick one", options: [{ label: "SWITCH_CJ_ALPHA" }, { label: "SWITCH_CJ_BETA" }] }],
          });
        }
        if (mainAsked && !answer && body.includes('"main_ask"')) answer = toolResultText(body, "main_ask");
        return text(`main_${body.length}`, "SWITCH_CJ_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_CJ_MAIN_ASKS pick one"), 30_000);
        // Ctrl+J raw and as the Kitty keyboard protocol sends it. Either one
        // used to submit the highlighted first choice.
        await session.sendKeys("C-j");
        await session.sendLiteralText("\x1b[106;5u");
        await session.sendKeys("2");
        await until("main's answer", () => answer.length > 0, 30_000);
        expect(answer).toContain("SWITCH_CJ_BETA");
        expect(answer).not.toContain("SWITCH_CJ_ALPHA");
      });
    },
    TIMEOUT,
  );

  test(
    "Ctrl+J on a subagent's approval allows nothing, and Deny after it still denies",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return text("child_ready", "SWITCH_CJ_WRITER_READY");
          if (childCalls === 2) {
            return toolCall("child_write", "write_file", { path: "switch-cj.txt", content: "SWITCH_CJ_WROTE\n" });
          }
          return text("child_done", "SWITCH_CJ_WRITER_DONE");
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_CJ_READY_TASK", profile: "writer" },
          });
        }
        return text("main_done", "SWITCH_CJ_MAIN_DONE");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        await typeTaskOnSubagent(session, "writer", "SWITCH_CJ_WRITER_READY", "SWITCH_CJ_WRITE_TASK");
        await showAgent(session, "main");
        await session.waitForText("Apply this change?", 30_000);
        // Either Ctrl+J used to allow the write once, the highlighted choice.
        await session.sendKeys("C-j");
        await session.sendLiteralText("\x1b[106;5u");
        await session.sendKeys("3");
        await session.waitForPane((pane) => !pane.includes("Apply this change?"), 15_000);
        await until("the writer's next request", () => childCalls === 3);
        expect(existsSync(join(workspace, "switch-cj.txt"))).toBe(false);
      }, writeSpikeWriter);
    },
    TIMEOUT,
  );

  // Main calls `status` while the subagent waits for the user, which the
  // subagent's first request starts, then again once the user has answered
  // and the subagent's report has reached main. `statuses` holds the two
  // results the model read.
  async function mainReadsStatus(
    child: Response,
    agent: string,
    task: string,
    waitUntilPromptShows: (session: TmuxSession) => Promise<void>,
    answer: (session: TmuxSession) => Promise<void>,
    setupHome: (home: string) => void = () => {},
  ): Promise<string[]> {
    const statuses: string[] = [];
    const promptShows = held();
    let stage = 0;
    let childCalls = 0;
    await withFx(async (body) => {
      if (!isMainRequest(body)) {
        childCalls += 1;
        return childCalls === 1 ? child : text("child_done", "SWITCH_CHILD_DONE");
      }
      stage += 1;
      if (stage === 1) {
        return toolCall("main_sub", "subagent", { request: { action: "message", agent, message: task, ...(agent === "writer" ? { profile: "writer" } : {}) } });
      }
      if (stage === 2) {
        // Main's next step waits for the prompt on its screen, so the subagent
        // is blocked on the user when `status` runs.
        await promptShows.promise;
        return toolCall("main_status_1", "subagent", { request: { action: "status" } });
      }
      if (stage === 3) {
        statuses.push(toolResultText(body, "main_status_1"));
        return text("main_idle", "SWITCH_MAIN_WAITED");
      }
      // The subagent's report starts main's next turn.
      if (stage === 4) return toolCall("main_status_2", "subagent", { request: { action: "status" } });
      statuses.push(toolResultText(body, "main_status_2"));
      return text("main_done", "SWITCH_MAIN_DONE");
    }, async (session) => {
      await session.sendText("SWITCH_USER");
      await waitUntilPromptShows(session);
      promptShows.release();
      await until("main's first status", () => statuses.length === 1);
      await answer(session);
      await until("main's second status", () => statuses.length === 2, 60_000);
    }, setupHome);
    return statuses;
  }

  test(
    "main's status says a subagent waits for an approval, and not once it is answered",
    async () => {
      const statuses: string[] = [];
      const promptShows = held();
      const writeDone = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_WRITE_TASK")) {
            if (body.includes('"child_write"')) return text("child_done", "SWITCH_WRITER_DONE");
            return toolCall("child_write", "write_file", { path: "switch-wait.txt", content: "SWITCH_WROTE\n" });
          }
          return text("child_ready", "SWITCH_WRITER_READY");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_READY_TASK", profile: "writer" },
          });
        }
        // The task is typed on the writer's own screen, so its approval is lent
        // to main and stays there while main reads `status`.
        if (!body.includes('"main_status_1"')) {
          await promptShows.promise;
          return toolCall("main_status_1", "subagent", { request: { action: "status" } });
        }
        if (!body.includes('"main_status_2"')) {
          statuses.push(toolResultText(body, "main_status_1"));
          await writeDone.promise;
          return toolCall("main_status_2", "subagent", { request: { action: "status" } });
        }
        if (statuses.length === 1) {
          statuses.push(toolResultText(body, "main_status_2"));
          return text("main_done", "SWITCH_MAIN_DONE");
        }
        return text("main_tail", "SWITCH_MAIN_TAIL");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        await typeTaskOnSubagent(session, "writer", "SWITCH_WRITER_READY", "SWITCH_WRITE_TASK");
        await session.waitForPane((pane) => pane.includes("Subagent writer needs permission"), 30_000);
        promptShows.release();
        await until("main's first status", () => statuses.length === 1);
        await session.sendKeys("1");
        await until("the write", () => existsSync(join(workspace, "switch-wait.txt")));
        // Wait for writer's turn to settle before main reads its second status;
        // the file appears on disk while writer is still finishing its reply.
        await session.waitForReplyAndTurnEnd("SWITCH_WRITER_DONE", 30_000);
        writeDone.release();
        await until("main's second status", () => statuses.length === 2, 60_000);
      }, writeSpikeWriter);
      expect(statuses[0]).toContain("writer: waiting for an approval");
      expect(statuses[0]).not.toContain("writer: working");
      expect(statuses[1]).toContain("writer: idle");
      expect(statuses[1]).not.toContain("waiting for");
    },
    TIMEOUT,
  );

  test(
    "main's status says a subagent waits for an approval main answers, and the footer stays quiet",
    async () => {
      const statuses: string[] = [];
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (body.includes('"child_write"')) return text("child_done", "SWITCH_WRITER_DONE");
          return toolCall("child_write", "write_file", { path: "switch-wait2.txt", content: "SWITCH_WROTE\n" });
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_WRITE_TASK", profile: "writer" },
          });
        }
        // The note turn: main reads `status`, then answers its own request.
        if (latestUserText(body).includes("I wait for your approval to run")) {
          if (!body.includes('"main_status_1"')) {
            return toolCall("main_status_1", "subagent", { request: { action: "status" } });
          }
          if (!body.includes('"main_approve"')) {
            statuses.push(toolResultText(body, "main_status_1"));
            return toolCall("main_approve", "subagent", { action: "approve", agent: "writer" });
          }
          if (!body.includes('"main_second_done"')) {
            return text("main_second_done", "SWITCH_MAIN_SECOND_DONE");
          }
        }
        if (body.includes(REPORT_HEADER) && !body.includes('"main_status_2"')) {
          return toolCall("main_status_2", "subagent", { request: { action: "status" } });
        }
        if (statuses.length === 1) {
          statuses.push(toolResultText(body, "main_status_2"));
          return text("main_done", "SWITCH_MAIN_DONE");
        }
        return text("main_tail", "SWITCH_MAIN_TAIL");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        const pane = await session.waitForText("SWITCH_MAIN_DONE", 30_000);
        // The person's footer never asks for this request: main answers it.
        expect(pane).not.toContain("writer needs approval");
        expect(pane).not.toContain("needs permission");
      }, writeSpikeWriter);
      expect(statuses[0]).toContain("writer: waiting for an approval");
      expect(statuses[1]).toContain("writer: idle");
      expect(statuses[1]).not.toContain("waiting for");
    },
    TIMEOUT,
  );

  test(
    "main's status says a subagent waits for the user's answer while the out-of-credits picker is open",
    async () => {
      const [waiting, answered] = await mainReadsStatus(
        outOfCredits(),
        "payer",
        "SWITCH_PAY_TASK",
        async (session) => {
          await session.waitForPane((pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("I added credits, retry"), 30_000);
        },
        async (session) => {
          await session.sendKeys("1");
        },
      );
      expect(waiting).toContain("payer: waiting for the user's answer");
      expect(waiting).not.toContain("payer: working");
      expect(answered).toContain("payer: idle");
      expect(answered).not.toContain("waiting for");
    },
    TIMEOUT,
  );

  test(
    "/trace says a prompt went on when Enter retried its sign-in after the issuer recovered",
    async () => {
      let failing = true;
      const issuer = startFakeIssuer({
        refresh: (count) => failing ? new Response("unavailable", { status: 500 }) : `issued-token-${count}`,
      });
      const traceDir = mkdtempSync(join(tmpdir(), "fx-sign-in-trace-"));
      try {
        await withFx((body) => text("main", latestUserText(body).includes("RETRIED") ? "SWITCH_RETRY_DONE" : "SWITCH_MAIN_DONE"), async (session, { home }) => {
          await session.sendText("SWITCH_USER first");
          await session.waitForText("SWITCH_MAIN_DONE", 30_000);
          await session.waitForComposer(15_000);

          writeFxLogin(home, issuer.issuerUrl, "seeded-token", { expiresAtMs: Date.now() - 120_000 });
          const mark = traceText().length;
          await session.sendText("SWITCH_USER RETRIED after the failure");
          await until("the prompt waits", () => traceText().slice(mark).includes("pending_prompt_awaiting_auth"), 30_000);
          await session.waitForText("credential refresh failed", 15_000);

          // The issuer answers again; Enter on the empty composer retries.
          failing = false;
          await session.sendKeys("Enter");
          await session.waitForText("SWITCH_RETRY_DONE", 30_000);
          await session.waitForComposer(15_000);

          const before = new Set(traceReportNames(traceDir));
          await session.sendText("/trace");
          const report = await waitForNewTraceReport(traceDir, before);
          const details = report.all("sign_in_event").map((record) => `${String(record.event)} ${String(record.detail ?? "")}`);
          expect(details.some((d) => d.startsWith("prompt ") && d.includes("outcome=waits_for_sign_in screen=main"))).toBe(true);
          expect(details.some((d) => d.startsWith("prompt ") && d.includes("outcome=resumed screen=main") && d.includes("trigger=retry"))).toBe(true);
          expect(details.some((d) => d.startsWith("refresh ") && d.includes("outcome=rotated"))).toBe(true);
          expect(report.text).not.toContain("seeded-token");
        }, (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"), false, {
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          AI_GATEWAY_API_KEY: undefined as unknown as string,
          TMPDIR: traceDir,
        });
      } finally {
        issuer.stop();
        rmSync(traceDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/trace says fx deleted the saved login after the issuer refused its refresh token",
    async () => {
      const issuer = startFakeIssuer({ refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
      const traceDir = mkdtempSync(join(tmpdir(), "fx-sign-in-trace-"));
      try {
        await withFx((body) => text("main", isMainRequest(body) ? "SWITCH_MAIN_DONE" : "SWITCH_OTHER"), async (session, { home }) => {
          await session.sendText("SWITCH_USER first");
          await session.waitForText("SWITCH_MAIN_DONE", 30_000);
          await session.waitForComposer(15_000);

          writeFxLogin(home, issuer.issuerUrl, "seeded-token", { expiresAtMs: Date.now() - 120_000 });
          const mark = traceText().length;
          await session.sendText("SWITCH_USER after the refusal");
          await until("the prompt waits", () => traceText().slice(mark).includes("pending_prompt_awaiting_auth"), 30_000);
          await session.sendKeys("C-c");
          await until("the prompt dropped", () => traceText().slice(mark).includes("reason=ctrl_c_pending_submission"), 15_000);

          const before = new Set(traceReportNames(traceDir));
          await session.sendText("/trace");
          const report = await waitForNewTraceReport(traceDir, before);
          const details = report.all("sign_in_event").map((record) => `${String(record.event)} ${String(record.detail ?? "")}`);
          expect(details.some((d) => d.startsWith("issuer ") && d.includes("err=InvalidGrant") && d.includes("login_deleted=true"))).toBe(true);
          expect(details.some((d) => d.startsWith("refresh ") && d.includes("outcome=failed") && d.includes("err=InvalidGrant"))).toBe(true);
          expect(details.some((d) => d.startsWith("prompt ") && d.includes("reason=invalid_credential") && d.includes("retryable=false"))).toBe(true);
          expect(existsSync(join(home, ".fx", "auth.json"))).toBe(false);
          expect(report.text).not.toContain("seeded-refresh-token");
        }, (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"), false, {
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          AI_GATEWAY_API_KEY: undefined as unknown as string,
          TMPDIR: traceDir,
        });
      } finally {
        issuer.stop();
        rmSync(traceDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "/trace on a subagent's screen shows why its prompt waits for a sign-in: the failed refresh, the issuer step, and the notice each screen showed",
    async () => {
      // The issuer cannot refresh the saved login. Main's screen shows the
      // failure, and the subagent's screen shows it again for its own prompt.
      const issuer = startFakeIssuer({ refresh: () => new Response("unavailable", { status: 500 }) });
      const traceDir = mkdtempSync(join(tmpdir(), "fx-sign-in-trace-"));
      let mainCalls = 0;
      try {
        await withFx((body) => {
          if (!isMainRequest(body)) return text("road_1", "SWITCH_ROAD_DONE");
          mainCalls += 1;
          if (mainCalls === 1) return toolCall("main_road", "subagent", { request: { action: "message", agent: "roadmap", message: "SWITCH_ROAD_TASK" } });
          return text(`main_${mainCalls}`, `SWITCH_MAIN_${mainCalls}`);
        }, async (session, { home }) => {
          await session.sendText("SWITCH_USER start the roadmap");
          await session.waitForText("roadmap finished", 30_000);
          await session.waitForComposer(15_000);

          writeFxLogin(home, issuer.issuerUrl, "seeded-token", { expiresAtMs: Date.now() - 120_000 });
          await session.sendText("SWITCH_MAIN_AFTER_EXPIRY");
          await session.waitForText("credential refresh failed", 30_000);
          await session.sendKeys("C-c");
          await until("main's prompt dropped", () => traceText().includes("reason=ctrl_c_pending_submission"), 15_000);

          await showAgent(session, "roadmap");
          await session.waitForPane((pane) => pane.includes("roadmap \u00b7 "), 15_000);
          const mark = traceText().length;
          await session.sendText("SWITCH_ROAD_PROMPT after the failure");
          await until("the roadmap prompt waits", () => traceText().slice(mark).includes("pending_prompt_awaiting_auth"), 30_000);
          // Ctrl+C drops the waiting prompt, so the composer takes /trace.
          await session.sendKeys("C-c");
          await until("the roadmap prompt dropped", () => traceText().slice(mark).includes("reason=ctrl_c_pending_submission"), 15_000);

          const before = new Set(traceReportNames(traceDir));
          await session.sendText("/trace");
          const report = await waitForNewTraceReport(traceDir, before);
          const events = report.all("sign_in_event").map((record) => ({
            event: String(record.event),
            failed: record.failed === true,
            detail: String(record.detail ?? ""),
          }));
          const has = (event: string, failed: boolean, ...parts: string[]) =>
            events.some((e) => e.event === event && e.failed === failed && parts.every((part) => e.detail.includes(part)));

          expect(has("lock_wait", false, "outcome=taken")).toBe(true);
          expect(has("issuer", true, "outcome=failed", "step=token", "login_deleted=false")).toBe(true);
          expect(has("refresh", true, "mode=if_needed", "outcome=failed", "step=issuer")).toBe(true);
          expect(has("prompt", true, "outcome=credential_failed", "screen=main", "notice=shown")).toBe(true);
          expect(has("prompt", true, "outcome=credential_failed", "screen=subagent", "notice=shown")).toBe(true);
          expect(has("prompt", true, "outcome=waits_for_sign_in", "screen=subagent")).toBe(true);

          const summary = report.one("sign_in");
          expect(Number(summary.kept_failures)).toBeGreaterThanOrEqual(5);
          expect(report.all("failed_sign_in_event").length).toBe(Number(summary.kept_failures));
          expect(report.problems("sign_in").length).toBe(3);
          expect(report.text).not.toContain("seeded-token");
          expect(report.text).not.toContain("seeded-refresh-token");
        }, (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"), false, {
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          AI_GATEWAY_API_KEY: undefined as unknown as string,
          TMPDIR: traceDir,
        });
      } finally {
        issuer.stop();
        rmSync(traceDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a prompt on a subagent's screen says its sign-in refresh failed after main's screen showed the same failure, and main's screen does not say it again",
    async () => {
      // A failed refresh of the saved login parks the prompt until the person
      // retries or signs in. Main's screen already told the person once; the
      // subagent's screen must say so too, or it shows only "Working".
      const issuer = startFakeIssuer({ refresh: () => new Response("unavailable", { status: 500 }) });
      const subagentAsked: string[] = [];
      let mainCalls = 0;
      try {
        await withFx((body) => {
          if (!isMainRequest(body)) {
            subagentAsked.push(latestUserText(body));
            return text(`road_${subagentAsked.length}`, "SWITCH_ROAD_DONE");
          }
          mainCalls += 1;
          if (mainCalls === 1) return toolCall("main_road", "subagent", { request: { action: "message", agent: "roadmap", message: "SWITCH_ROAD_TASK" } });
          return text(`main_${mainCalls}`, `SWITCH_MAIN_${mainCalls}`);
        }, async (session, { home }) => {
          await session.sendText("SWITCH_USER start the roadmap");
          await session.waitForText("roadmap finished", 30_000);
          await session.waitForComposer(15_000);

          // The saved login is now past its refresh deadline, and the issuer
          // cannot refresh it.
          writeFxLogin(home, issuer.issuerUrl, "seeded-token", { expiresAtMs: Date.now() - 120_000 });
          await session.sendText("SWITCH_MAIN_AFTER_EXPIRY");
          await session.waitForText("credential refresh failed", 30_000);
          // Ctrl+C drops that prompt; the failure it reported stays recorded.
          await session.sendKeys("C-c");
          await until("main's prompt dropped", () => traceText().includes("reason=ctrl_c_pending_submission"), 15_000);

          await showAgent(session, "roadmap");
          await session.waitForPane((pane) => pane.includes("roadmap \u00b7 "), 15_000);
          await session.sendText("SWITCH_ROAD_PROMPT after the failure");
          const pane = await session.waitForPane(
            (shown) => shown.includes("SWITCH_ROAD_PROMPT") && shown.includes("credential refresh failed"),
            30_000,
          );
          expect(pane).toContain("press enter to retry. Your prompt is saved.");
          expect(subagentAsked.some((asked) => asked.includes("SWITCH_ROAD_PROMPT"))).toBe(false);

          // Back on main, a new prompt meets the same failure: main's screen
          // already showed it, so it gets no second copy.
          const dropped = () => traceText().split("reason=ctrl_c_pending_submission").length - 1;
          const waiting = () => traceText().split("pending_prompt_awaiting_auth").length - 1;
          const droppedBefore = dropped();
          await session.sendKeys("C-c");
          await until("the roadmap prompt dropped", () => dropped() > droppedBefore, 15_000);
          await showAgent(session, "main");
          const waitingBefore = waiting();
          await session.sendText("SWITCH_MAIN_AGAIN");
          await until("main's new prompt waits", () => waiting() > waitingBefore, 30_000);
          await session.waitForPane((shown) => shown.includes("SWITCH_MAIN_AGAIN"), 15_000);
          const mainScreen = await session.captureFullScrollback();
          expect(mainScreen.split("credential refresh failed").length - 1).toBe(1);
        }, (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"), false, {
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          AI_GATEWAY_API_KEY: undefined as unknown as string,
        });
      } finally {
        issuer.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "main's status says working for a subagent whose request waits for a sign-in, and main is told only the user can continue it",
    async () => {
      const issuer = startFakeIssuer({ refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
      const waitShows = held();
      const statuses: string[] = [];
      let stage = 0;
      let told = "";
      try {
        await withFx(async (body) => {
          // The subagent's request is refused, and the login cannot be refreshed.
          if (!isMainRequest(body)) return unauthorized();
          told ||= userTexts(body).find((message) => message.includes("Only the user can continue it")) ?? "";
          stage += 1;
          if (stage === 1) return messageSteps([{ id: "main_sign", agent: "signer", message: "SWITCH_SIGN_TASK" }]);
          if (stage === 2) {
            await waitShows.promise;
            return toolCall("main_status", "subagent", { request: { action: "status" } });
          }
          if (stage === 3) statuses.push(toolResultText(body, "main_status"));
          return text(`main_done_${stage}`, "SWITCH_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          // The view shows the card for the sign-in wait, and its footer does
          // not say the subagent needs the person.
          const card = await session.waitForPane(
            (pane) => pane.includes("Sign-in expired") && pane.includes("Sign in") && pane.includes("Open signer's screen"),
            30_000,
          );
          expect(card).not.toContain("signer needs you");
          waitShows.release();
          await until("main's status", () => statuses.length === 1, 60_000);
          await until("main being told", () => told !== "", 60_000);
        }, (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"), false, {
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          AI_GATEWAY_API_KEY: undefined as unknown as string,
        });
      } finally {
        issuer.stop();
      }
      expect(statuses[0]).toContain("signer: working");
      expect(statuses[0]).not.toContain("waiting for");
      expect(told).toContain("waits for the user (Sign-in expired). Only the user can continue it from their view, so tell them.");
    },
    TIMEOUT,
  );

  test(
    "main's list of subagents says a wait began when the turn started, also once the wait is over, and the next turn's list says working",
    async () => {
      const promptShows = held();
      const answered = held();
      const writerResumes = held();
      const rows: Record<string, string> = {};
      let statusDuring = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          // The helper finishes once the writer's prompt is up, and its report
          // starts main's turn while the writer still waits.
          if (body.includes("SWITCH_HELPER_TASK")) {
            await promptShows.promise;
            return text("helper_done", "SWITCH_HELPER_DONE");
          }
          if (latestUserText(body).includes("SWITCH_WRITE_TASK")) {
            if (body.includes('"child_write"')) {
              // After its approval the writer works until the test lets it end.
              await writerResumes.promise;
              return text("writer_done", "SWITCH_WRITER_DONE");
            }
            return toolCall("child_write", "write_file", { path: "switch-row.txt", content: "SWITCH_ROW\n" });
          }
          return text("child_ready", "SWITCH_WRITER_READY");
        }
        if (!body.includes('"main_sub"')) {
          return messageSteps([
            { id: "main_sub", agent: "writer", message: "SWITCH_READY_TASK", profile: "writer" },
            { id: "main_helper", agent: "helper", message: "SWITCH_HELPER_TASK" },
          ]);
        }
        // The turn the ready task's report starts keeps its note, so it ends
        // before the person types; the helper's later report starts the turn
        // whose note is read here.
        if (!body.includes("SWITCH_HELPER_DONE")) {
          if (!body.includes(REPORT_HEADER)) return text("main_ready_done", "SWITCH_MAIN_READY");
          return text("main_ready_kept", "SWITCH_MAIN_READY2");
        }
        if (!body.includes('"main_status_1"')) {
          rows.start = teamRow(body, "writer");
          await answered.promise;
          return toolCall("main_status_1", "subagent", { request: { action: "status", agent: "writer" } });
        }
        // A text reply has no call id, so the turn it ended is read from its text.
        if (!body.includes("SWITCH_MAIN_SECOND_DONE")) {
          statusDuring = toolResultText(body, "main_status_1");
          rows.later = teamRow(body, "writer");
          return text("main_second_done", "SWITCH_MAIN_SECOND_DONE");
        }
        if (rows.next === undefined) {
          rows.next = teamRow(body, "writer");
          return text("main_done", "SWITCH_MAIN_DONE");
        }
        return text("main_tail", "SWITCH_MAIN_TAIL");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER");
        // The ready task's report turn ends first: its note is kept, so the row
        // must be read from a later turn.
        await session.waitForText("SWITCH_MAIN_READY2", 30_000);
        await typeTaskOnSubagent(session, "writer", "SWITCH_WRITER_READY", "SWITCH_WRITE_TASK");
        await showAgent(session, "main");
        await session.waitForText("Subagent writer needs permission", 30_000);
        // Now the helper reports: a fresh turn starts while the writer waits,
        // and its note carries the wait.
        promptShows.release();
        await until("the row of the turn the wait began in", () => rows.start !== undefined, 60_000);
        await session.sendKeys("1");
        // The writer's file shows fx took the answer, so main's status that
        // follows reads a writer that works, not one that still waits.
        await until("the writer's approved write", () => existsSync(join(workspace, "switch-row.txt")));
        answered.release();
        await until("main's status", () => rows.later !== undefined, 60_000);
        await session.waitForText("SWITCH_MAIN_SECOND_DONE", 30_000);
        // A turn the person typed owes no report, so their next message starts
        // main's next turn, and the writer still works while its row is read.
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_USER once more");
        await until("main's next turn", () => rows.next !== undefined, 60_000);
        writerResumes.release();
      }, writeSpikeWriter);

      // A typed turn has no named work, so the row names the last completed one.
      expect(rows.start).toContain("- writer: waiting for an approval when this turn started, last work completed. For: SWITCH_READY_TASK");
      expect(rows.later).toBe(rows.start);
      expect(statusDuring).toContain("writer: working");
      expect(statusDuring).not.toContain("waiting for");
      // The typed turn names the last completed work here too.
      expect(rows.next).toContain("- writer: working, last work completed. For: SWITCH_READY_TASK");
      expect(rows.next).not.toContain("waiting for");
    },
    TIMEOUT,
  );

  test(
    "main's agent list says a subagent main is answering works, not that it needs the person",
    async () => {
      const approved = held();
      let noteSeen = false;
      let waitingRow = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (!body.includes('"child_write"')) {
            return toolCall("child_write", "write_file", { path: "switch-row2.txt", content: "SWITCH_ROW\n" });
          }
          return text("child_done", "SWITCH_WRITER_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "writer", message: "SWITCH_WRITE_TASK", profile: "writer" },
          });
        }
        if (body.includes("I wait for your approval to run") && !body.includes('"main_approve"')) {
          noteSeen = true;
          // Main's team row for the writer, whose turn main started, while
          // main answers its request.
          waitingRow = teamRow(body, "writer");
          await approved.promise;
          return toolCall("main_approve", "subagent", { action: "approve", agent: "writer" });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, context) => {
        const writerRecords = () => subagentRecords(Buffer.concat(
          readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload),
        )).filter((record) => record.title === "writer");
        await session.sendText("SWITCH_USER");
        await until("main's note turn", () => noteSeen, 60_000);
        // While main answers, the list row says the writer is working.
        await session.sendKeys("C-x");
        const list = await session.waitForText(LIST_HINT, 10_000);
        expect(list).toMatch(/^ {2}\u2514 writer .*working/m);
        expect(list).not.toContain("needs approval");
        // The writer's own Program Status record says the same.
        await until("the writer's record", () => writerRecords().length > 0, 10_000);
        expect(writerRecords().at(-1)?.state).toBe("working");
        await session.sendKeys("Escape");
        approved.release();
        await session.waitForText("SWITCH_MAIN_DONE", 30_000);
        // And after, it never said the person was needed.
        const pane = await session.capturePane();
        expect(pane).not.toContain("needs approval");
        expect(pane).not.toContain("needs permission");
        expect(writerRecords().filter((record) => record.state === "blocked")).toEqual([]);
      }, writeSpikeWriter, true);
      // The registry still says the writer waits for the approval, since main
      // started its turn and answers it.
      expect(waitingRow).toContain("- writer: waiting for an approval when this turn started.");
    },
    TIMEOUT,
  );

  test(
    "main's stop ends a subagent's open out-of-credits picker and the turn that asked it",
    async () => {
      let stopResult = "";
      let statusAfter = "";
      let childCalls = 0;
      let stage = 0;
      const promptShows = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return outOfCredits();
          return text("child_after", "SWITCH_PAYER_STOPPED");
        }
        stage += 1;
        if (stage === 1) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "payer", message: "SWITCH_PAY_TASK" } });
        }
        if (stage === 2) {
          // Main's next step waits for the picker on its screen.
          await promptShows.promise;
          return toolCall("main_stop", "subagent", { request: { action: "stop", agent: "payer" } });
        }
        if (stage === 3) stopResult = toolResultText(body, "main_stop");
        else statusAfter = toolResultText(body, `main_status_${stage - 1}`);
        // The subagent's turn ends a moment after the stop, so main asks
        // again until `status` stops saying it works.
        if (stage < 63 && (stage === 3 || statusAfter.includes("working"))) {
          await Bun.sleep(100);
          return toolCall(`main_status_${stage}`, "subagent", { request: { action: "status" } });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("payer"), 30_000);
        promptShows.release();
        // The picker leaves main's screen with the subagent's turn.
        const main = await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_DONE") && !pane.includes("Out of credits. What should fx do?"), 30_000);
        expect(main).not.toContain("I added credits, retry");
      });
      expect(stopResult).toContain("Stopped payer: its turn ended");
      expect(statusAfter).toContain("payer: idle");
      expect(statusAfter).not.toContain("working");
    },
    TIMEOUT,
  );

  test(
    "a subagent with no mode of its own follows main's as it changes, on its next tool call",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      const first = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("SWITCH_TYPED")) {
            if (body.includes('"typed_write"')) return text("typed_done", "SWITCH_TYPED_DONE");
            return toolCall("typed_write", "write_file", { path: "typed.txt", content: "TYPED\n" });
          }
          childCalls += 1;
          if (childCalls > 1) return text("child_done", "SWITCH_FOLLOWER_DONE");
          await first.promise;
          return toolCall("child_write", "write_file", { path: "followed.txt", content: "FOLLOWED\n" });
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "follower", message: "SWITCH_FOLLOW_TASK write a note" },
          });
        }
        return text("main_done", "SWITCH_MAIN_DONE");
      }, async (session, { workspace }) => {
        // The subagent starts while main is in ask, then main moves to auto
        // before the subagent's write, which then runs without asking.
        await session.sendText("SWITCH_USER");
        await until("the subagent's first request", () => childCalls === 1);
        await session.sendKeys("BTab");
        await session.waitForText("auto ·", 10_000);
        first.release();
        // Main's turn ended with the receipt; the report comes once the
        // subagent's write is done.
        await session.waitForText("follower finished", 30_000);
        expect(readFileSync(join(workspace, "followed.txt"), "utf8")).toBe("FOLLOWED\n");
        expect(await session.captureFullScrollback()).not.toContain("needs permission");

        // Its footer shows the mode it follows.
        await showAgent(session, "follower");
        await session.waitForPane((pane) => pane.includes("SWITCH_FOLLOWER_DONE") && pane.includes("auto ·"), 15_000);

        // Tightening main tightens it: back in ask, a write the user asks of
        // it on its own screen waits for an answer.
        await showAgent(session, "main");
        await session.sendText("/permissions ask");
        await session.waitForText("mode set to ask", 10_000);
        await showAgent(session, "follower");
        await session.waitForPane((pane) => pane.includes("ask ·"), 15_000);
        await session.sendText("SWITCH_TYPED write again");
        await session.waitForText("Apply this change?", 30_000);
        expect(existsSync(join(workspace, "typed.txt"))).toBe(false);
        await session.sendKeys("1");
        await session.waitForText("SWITCH_TYPED_DONE", 30_000);
        expect(readFileSync(join(workspace, "typed.txt"), "utf8")).toBe("TYPED\n");
      }, () => {}, false, { FX_PERMISSION_MODE: "ask" });
    },
    TIMEOUT,
  );

  test(
    "main's screen shows the subagent prompt asked first, whichever subagent started first",
    async () => {
      const gates = { first: held(), second: held() };
      const seen = { first: 0, second: 0 };
      const started = { both: false };
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          const who: "first" | "second" = userTexts(body).some((t) => t.includes("SECOND")) ? "second" : "first";
          if (body.includes(`"write_${who}"`)) return text(`done_${who}`, `CHILD_DONE_${who.toUpperCase()}`);
          // Main gives each subagent a task that ends at once; the write task is
          // typed by the person on that subagent's own screen, so its approval is
          // the person's and is lent to an instance's screen.
          if (!latestUserText(body).includes(`SWITCH_TASK_${who.toUpperCase()}`)) {
            return text(`ready_${who}`, `CHILD_READY_${who.toUpperCase()}`);
          }
          seen[who] += 1;
          await gates[who].promise;
          return toolCall(`write_${who}`, "write_file", { path: `${who}.txt`, content: `${who}\n` });
        }
        // A turn the person typed owes no report, so their own message starts the
        // turn that reads the writes.
        if (latestUserText(body).includes("all answered")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (body.includes("CHILD_DONE_FIRST")) return text("main_saw_first", "SWITCH_MAIN_SAW_FIRST");
        if (body.includes("CHILD_DONE_SECOND")) return text("main_saw_second", "SWITCH_MAIN_SAW_SECOND");
        if (!started.both) {
          started.both = true;
          return messageSteps([
            { id: "main_first", agent: "first", message: "SWITCH_READY_FIRST" },
            { id: "main_second", agent: "second", message: "SWITCH_READY_SECOND" },
          ]);
        }
        return text("main_idle", "SWITCH_MAIN_IDLE");
      }, async (session, { workspace }) => {
        await session.sendText("SWITCH_USER start them");
        // Main's rows for both show only on its own screen, which the first
        // task leaves.
        await waitForSent(session, "first", "second");
        await typeTaskOnStartedSubagent(session, "first", "CHILD_READY_FIRST", "SWITCH_TASK_FIRST write first.txt");
        await typeTaskOnStartedSubagent(session, "second", "CHILD_READY_SECOND", "SWITCH_TASK_SECOND write second.txt");
        await until("both subagents' requests", () => seen.first === 1 && seen.second === 1);

        // On the first subagent's screen, the second asks, then the first.
        await showAgent(session, "first");
        gates.second.release();
        await session.waitForText("second needs approval", 30_000);
        gates.first.release();
        await session.waitForText("Subagent first needs permission", 30_000);

        // Back on main, the second's prompt shows first, then the first's.
        await showAgent(session, "main");
        const oldest = await session.waitForText("Subagent second needs permission", 15_000);
        expect(oldest).not.toContain("Subagent first needs permission");
        await session.sendKeys("1");
        await session.waitForText("Subagent first needs permission", 15_000);
        // The approval lets the second subagent write on its own thread, while
        // main's screen already shows the next prompt: wait for the file.
        const secondFile = join(workspace, "second.txt");
        await until("the second subagent's file", () => existsSync(secondFile) && readFileSync(secondFile, "utf8") === "second\n");
        expect(readFileSync(secondFile, "utf8")).toBe("second\n");
        expect(existsSync(join(workspace, "first.txt"))).toBe(false);
        // fx drops a yes that comes within 300 ms of an answer to another
        // agent's question. Nobody reads a question in that time.
        await Bun.sleep(350);
        await session.sendKeys("1");
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_USER all answered");
        await session.waitForText("SWITCH_MAIN_SAW_FIRST", 30_000);
        expect(readFileSync(join(workspace, "first.txt"), "utf8")).toBe("first\n");
      }, () => {}, false, { FX_PERMISSION_MODE: "ask" });
    },
    TIMEOUT,
  );

  test(
    "after a restart, the agent list shows a subagent's saved conversation before it runs again",
    async () => {
      let mainCalls = 0;
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "SWITCH_SAVED_ANSWER");
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reviewer", message: "SWITCH_SAVED_TASK" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);

        // Main's session is the one holding its final answer; the
        // subagent's own log holds only its task and answer.
        const sessions = join(home, ".fx", "sessions", "v2");
        const holds = (path: string): boolean => readdirSync(path).some((entry) => {
          const full = join(path, entry);
          return statSync(full).isDirectory() ? holds(full) : readFileSync(full, "latin1").includes("SWITCH_MAIN_FINAL");
        });
        const parent = readdirSync(sessions).find((id) => !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id)));
        expect(parent).toBeDefined();
        const resumed = await launch(`--resume ${parent}`);
        await showAgent(resumed, "reviewer");
        const subagent = await resumed.waitForPane((pane) =>
          pane.includes("SWITCH_SAVED_ANSWER") && pane.includes("reviewer \u00b7 done"), 15_000);
        expect(subagent).toContain("SWITCH_SAVED_TASK");
        // One with a saved conversation shows it instead, as a resumed fx does.
        expect(subagent).not.toContain("Run /help for commands");
        await showAgent(resumed, "main");
        await resumed.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL"), 15_000);
      });
    },
    TIMEOUT,
  );

  test(
    "/compact on a subagent's screen saves to its own session, and its next turns use it, after a restart too",
    async () => {
      const summary = "Facts:\nF1: SWITCH_COMPACT_SUMMARY: the subagent read notes.txt for main.";
      // About 117,000 tokens: past the room a compaction leaves the kept
      // turns on this 256,000-token model (about 90,000), so the subagent's
      // one turn, a read and a reply, is compacted rather than kept whole.
      const historyLine = "history alpha beta gamma delta sample line\n";
      const history = nonRepeatingText(historyLine.length * 9000, 0, historyLine);
      let mainCalls = 0;
      const bodies = await withFx((body) => {
        // The compactor asks for its summary with no tools.
        const request = JSON.parse(body) as { toolChoice?: { type?: string }; tools?: unknown[] };
        if (request.toolChoice?.type === "none" && request.tools?.length === 0) return text("summary", summary);
        if (!isMainRequest(body)) {
          const latest = latestUserText(body);
          if (latest.includes("SWITCH_AFTER_COMPACT")) return text("child_after", "SWITCH_CHILD_AFTER");
          if (latest.includes("SWITCH_AFTER_RESUME")) return text("child_resumed", "SWITCH_CHILD_RESUMED");
          // The subagent reads a file and answers at length, which leaves work to compact.
          if (!body.includes('"child_read"')) return toolCall("child_read", "read_file", { path: "notes.txt" });
          return text("child_answer", `SWITCH_CHILD_ANSWER\n${history}`);
        }
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "reader", message: "SWITCH_TASK read notes.txt" },
          });
        }
        return text("main_final", "SWITCH_MAIN_FINAL");
      }, async (session, { home, workspace, launch }) => {
        writeFileSync(join(workspace, "notes.txt"), "SWITCH_NOTES\n");
        const sessions = join(home, ".fx", "sessions", "v2");
        const holds = (path: string, marker: string): boolean => readdirSync(path).some((entry) => {
          const full = join(path, entry);
          return statSync(full).isDirectory() ? holds(full, marker) : readFileSync(full, "latin1").includes(marker);
        });
        // The saved sessions whose files hold `marker`.
        const holding = (marker: string) => readdirSync(sessions).filter((id) =>
          !id.startsWith(".") && statSync(join(sessions, id)).isDirectory() && holds(join(sessions, id), marker));

        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("SWITCH_MAIN_FINAL") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "reader");
        await session.waitForPane((pane) => pane.includes("reader \u00b7 "), 15_000);
        await session.sendText("/compact");
        const deadline = Date.now() + 30_000;
        while (holding("SWITCH_COMPACT_SUMMARY").length === 0 && Date.now() < deadline) await Bun.sleep(100);
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_AFTER_COMPACT");
        await session.waitForReplyAndTurnEnd("SWITCH_CHILD_AFTER", 30_000);
        await session.waitForComposer(15_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);

        // The summary is saved in the subagent's own session, not main's.
        const parents = holding("SWITCH_MAIN_FINAL");
        expect(parents.length).toBe(1);
        const compacted = holding("SWITCH_COMPACT_SUMMARY");
        expect(compacted.length).toBe(1);
        expect(compacted[0]).not.toBe(parents[0]);
        expect(holding("SWITCH_TASK")).toContain(compacted[0]!);

        // A restart restores the subagent's compacted conversation.
        const resumed = await launch(`--resume ${parents[0]}`);
        await showAgent(resumed, "reader");
        await resumed.waitForPane((pane) => pane.includes("reader \u00b7 "), 15_000);
        await resumed.sendText("SWITCH_AFTER_RESUME");
        await resumed.waitForText("SWITCH_CHILD_RESUMED", 30_000);
      });

      const childTurn = (marker: string) => bodies.find((body) => !isMainRequest(body) && latestUserText(body).includes(marker));
      for (const marker of ["SWITCH_AFTER_COMPACT", "SWITCH_AFTER_RESUME"]) {
        const body = childTurn(marker);
        expect(body).toBeDefined();
        expect(body).toContain("compacted_conversation");
        expect(body).toContain("SWITCH_COMPACT_SUMMARY");
      }
      // Main's model never sees the subagent's summary.
      for (const body of bodies.filter(isMainRequest)) expect(body).not.toContain("SWITCH_COMPACT_SUMMARY");
    },
    TIMEOUT,
  );

  // The person's ruling on a Ctrl+X that lands before fx can switch is "trace
  // only": fx keeps dropping the key, and the trace says why. This case pins
  // both halves of that, so it fails on a build whose refusal is silent.
  test(
    "Ctrl+X with one agent open opens no list, and the trace says why",
    async () => {
      await withFx(() => text("unused", "unused"), async (session) => {
        await session.sendKeys("C-x");
        await until("fx to trace the switch key it refused", () =>
          traceText().includes("open_agent_list refused reason=no_other_agent"));
        const pane = await session.capturePane();
        expect(pane).not.toContain(LIST_HINT);
      });
    },
    TIMEOUT,
  );

  test(
    "with no subagent, Option+Right jumps by word",
    async () => {
      await withFx(() => text("unused", "unused"), async (session) => {
        await session.sendLiteral("alpha beta");
        await session.waitForText("alpha beta", 10_000);
        await session.sendKeys("C-a");
        await session.sendKeys("M-Right");
        await session.sendLiteral("Z");
        const pane = await session.waitForPane((value) => value.includes("Z"), 10_000);
        expect(pane).toMatch(/alpha ?Z ?beta/);
      });
    },
    TIMEOUT,
  );

  // Main has started one subagent, `reviewer`, which answered EDGE_CHILD_ANSWER.
  const withReviewer = (run: (session: TmuxSession) => Promise<void>) => {
    let mainCalls = 0;
    return withFx((body) => {
      if (!isMainRequest(body)) return text("child_answer", "EDGE_CHILD_ANSWER");
      mainCalls += 1;
      if (mainCalls === 1) {
        return toolCall("main_sub", "subagent", {
          request: { action: "message", agent: "reviewer", message: "EDGE_TASK look for nothing" },
        });
      }
      return text("main_final", "EDGE_MAIN_FINAL");
    }, async (session) => {
      await session.sendText("SWITCH_USER_EDGE");
      await session.waitForReplyAndTurnEnd("EDGE_MAIN_FINAL", 30_000);
      await session.waitForComposer(15_000);
      await run(session);
    });
  };

  test(
    "with a subagent, Option+arrows only move text and never switch",
    async () => {
      await withReviewer(async (session) => {
        // Inside a draft, Option+Left moves by word.
        await session.sendLiteral("hello world");
        await session.waitForText("hello world", 10_000);
        await session.sendKeys("M-Left");
        await session.sendLiteral("Z");
        await session.waitForPane((pane) => pane.includes("hello Zworld"), 10_000);

        // At the draft's start, and with Terminal.app's ESC b, it stays on
        // main; so does Option+Up.
        await session.sendKeys("C-a");
        await session.sendKeys("M-Left");
        await session.sendKeys("M-b");
        await session.sendKeys("M-Up");
        await session.sendLiteral("Y");
        const stayed = await session.waitForPane((pane) => pane.includes("Yhello Zworld"), 10_000);
        expect(stayed).toContain("main \u00b7 ctrl+x");
        // Main's screen holds the user's prompt; the subagent's opens with
        // main's task as its prompt.
        expect(stayed).toMatch(/^┃ SWITCH_USER_EDGE/m);
        expect(stayed).not.toMatch(/^┃ EDGE_TASK/m);
        expect(stayed).not.toContain(LIST_HINT);
      });
    },
    TIMEOUT,
  );

  test(
    "down on an empty composer opens the agent list, whose arrows show each agent, Esc goes back, Up on the top row closes it, and Enter keeps the agent shown",
    async () => {
      await withReviewer(async (session) => {
        // The indicator on the right names main and the key that opens the list.
        expect(await session.capturePane()).toContain("main \u2193");

        // Browsing prompt history, down goes forward through it first: the
        // recalled prompt makes the indicator offer Ctrl+X, and down puts
        // back the empty draft instead of opening the list.
        await session.sendKeys("Up");
        await session.waitForPane((pane) => pane.includes("main \u00b7 ctrl+x"), 10_000);
        await session.sendKeys("Down");
        await session.waitForPane((pane) => pane.includes("main \u2193"), 10_000);
        expect(await session.capturePane()).not.toContain(LIST_HINT);

        // From the idle composer it opens the list on main's row.
        await session.sendKeys("Down");
        const list = await session.waitForText(LIST_HINT, 10_000);
        expect(list).toContain("Agents 2");
        expectRowOrder(list, mainRow(), subagentRow("reviewer"));

        // Down again shows the subagent above the list at once, and the list
        // stays. Only the subagent's own screen shows its task as a prompt;
        // main's shows it in the tool call that sent it.
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "reviewer");
        const preview = await session.waitForPane((pane) => pane.includes("\u2503 EDGE_TASK") && pane.includes(LIST_HINT), 10_000);
        expect(preview).toContain("EDGE_CHILD_ANSWER");
        expect(preview).not.toContain("EDGE_MAIN_FINAL");
        await session.sendKeys("Up");
        await waitForSelectedRow(session, "main");
        await session.waitForPane((pane) => pane.includes("EDGE_MAIN_FINAL") && pane.includes(LIST_HINT), 10_000);
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("\u2503 EDGE_TASK") && pane.includes(LIST_HINT), 10_000);

        // Esc goes back to main, the agent the list opened on.
        await session.sendKeys("Escape");
        const back = await session.waitForPane((pane) => pane.includes("EDGE_MAIN_FINAL") && !pane.includes(LIST_HINT), 10_000);
        expect(back).toContain("main \u2193");
        expect(back).not.toContain("\u2503 EDGE_TASK");

        // Up on main's row, the first, closes the list: nothing is above it.
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "main");
        await session.sendKeys("Up");
        const closed = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("main \u2193"), 10_000);
        expect(closed).toContain("EDGE_MAIN_FINAL");

        // Enter keeps the agent shown.
        await session.sendKeys("Down");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("\u2503 EDGE_TASK") && pane.includes(LIST_HINT), 10_000);
        await session.sendKeys("Enter");
        const kept = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("reviewer \u00b7 done \u2193"), 10_000);
        expect(kept).toContain("EDGE_CHILD_ANSWER");
        expect(kept).toContain("\u2503 EDGE_TASK");
        expect(kept).not.toContain("EDGE_MAIN_FINAL");
      });
    },
    TIMEOUT,
  );

  test(
    "with a draft, down stays in the composer, Ctrl+X opens the list, and the draft stays where it was typed",
    async () => {
      await withReviewer(async (session) => {
        await session.sendLiteral("EDGE_KEEP_ME");
        await session.waitForPane((pane) => pane.includes("main \u00b7 ctrl+x"), 10_000);
        await session.sendKeys("Down");
        expect(await session.capturePane()).not.toContain(LIST_HINT);

        // Ctrl+X opens the list and sets the draft aside: typing there
        // searches the list.
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendLiteral("q");
        await session.sendKeys("BSpace");
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "reviewer");
        // The subagent shows at once, with its own composer, not main's draft.
        const moved = await session.waitForPane((pane) => pane.includes("\u2503 EDGE_TASK") && pane.includes(LIST_HINT), 10_000);
        expect(moved).not.toContain("EDGE_MAIN_FINAL");
        expect(moved).not.toContain("EDGE_KEEP_ME");
        await session.sendKeys("Enter");

        // The subagent's composer is its own and empty.
        const child = await session.waitForPane((pane) => pane.includes("reviewer \u00b7 done \u2193"), 10_000);
        expect(child).not.toContain("EDGE_KEEP_ME");

        // Back on main, the draft is as it was typed.
        await showAgent(session, "main");
        const main = await session.waitForPane((pane) => pane.includes("\u2503 EDGE_KEEP_ME"), 10_000);
        expect(main).not.toContain("EDGE_KEEP_MEq");
        expect(main).toContain("main \u00b7 ctrl+x");
      });
    },
    TIMEOUT,
  );
  test(
    "typing in the agent list searches it from the composer, shows the match the highlight moves to, and Enter keeps it",
    async () => {
      await withReviewer(async (session) => {
        await session.sendLiteral("EDGE_KEEP_ME");
        await session.waitForPane((pane) => pane.includes("main \u00b7 ctrl+x"), 10_000);
        await session.sendKeys("C-x");
        // The draft is set aside, so the composer is the search box.
        const opened = await session.waitForPane((pane) => pane.includes(LIST_HINT) && !composerContains(pane, "EDGE_KEEP_ME"), 10_000);
        expect(opened).toContain("Agents 2");

        // Case aside, only reviewer's name has it, so main's row goes, and
        // the highlight moves to reviewer, which shows at once as a move
        // would show it.
        await session.sendLiteral("VIEW");
        const found = await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, "VIEW") && pane.includes("\u2503 EDGE_TASK"), 10_000);
        expect(found).toMatch(subagentRow("reviewer"));
        expect(found).toContain("esc clear");
        expect(found).not.toContain("delete close");
        expect(found).not.toContain("EDGE_MAIN_FINAL");

        // Nothing matches: the list stays open, with no rows, and the agent
        // shown stays.
        await session.sendLiteral("q");
        const none = await session.waitForPane((pane) => pane.includes("Agents 0") && composerContains(pane, "VIEWq"), 10_000);
        expect(none).not.toMatch(subagentRow("reviewer"));
        expect(none).toContain("\u2503 EDGE_TASK");

        // With no row, Up has nothing to move to and leaves the list open, so
        // the Backspace after it still edits the search. Backspace edits the
        // search; Esc clears it, not the list, and the highlight stays on
        // reviewer.
        await session.sendKeys("Up");
        await session.sendKeys("BSpace");
        await session.waitForPane((pane) => pane.includes("Agents 1") && !composerContains(pane, "VIEWq"), 10_000);
        await session.sendKeys("Escape");
        const cleared = await session.waitForPane((pane) => pane.includes("Agents 2") && pane.includes("esc back"), 10_000);
        expect(composerContains(cleared, "VIEW")).toBe(false);
        await waitForSelectedRow(session, "reviewer");

        // Ctrl+X, with a search typed, goes back to main, the agent the list
        // opened on, with its draft.
        await session.sendLiteral("rev");
        await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, "rev"), 10_000);
        await session.sendKeys("C-x");
        const back = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("main \u00b7 ctrl+x"), 10_000);
        expect(back).toContain("EDGE_MAIN_FINAL");
        expect(composerContains(back, "EDGE_KEEP_ME")).toBe(true);

        // Enter keeps the match, with its own empty composer.
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendLiteral("rev");
        await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, "rev"), 10_000);
        await session.sendKeys("Enter");
        const child = await session.waitForPane((pane) => pane.includes("reviewer \u00b7 done \u2193"), 10_000);
        expect(composerContains(child, "rev")).toBe(false);

        // /agents opens the list with an empty search box, and leaves the
        // composer empty when it closes.
        await session.sendLiteral("/agents");
        await session.sendKeys("Enter");
        const listed = await session.waitForPane((pane) => pane.includes(LIST_HINT), 10_000);
        expect(composerContains(listed, "/agents")).toBe(false);
        await session.sendKeys("Escape");
        const closed = await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
        expect(composerContains(closed, "/agents")).toBe(false);

        // Back on main, its draft is as it was typed.
        await showAgent(session, "main");
        const main = await session.waitForPane((pane) => composerContains(pane, "EDGE_KEEP_ME"), 10_000);
        expect(main).not.toContain("EDGE_KEEP_MEVIEW");
        expect(main).not.toContain("EDGE_KEEP_MErev");

        // Ctrl+P lends the composer to the model picker; Ctrl+X from there
        // opens the list on the same draft, which comes back when it closes.
        await session.sendKeys("C-p");
        await session.waitForPane((pane) => !composerContains(pane, "EDGE_KEEP_ME"), 10_000);
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT) && composerContains(pane, "EDGE_KEEP_ME"), 10_000);
      });
    },
    TIMEOUT,
  );

  test(
    "the agent list puts subagents that wait for the user first, then working ones, then idle ones, and names only a profile other than main",
    async () => {
      const busy = held();
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            const asked = (marker: string) => userTexts(body).some((text) => text.includes(marker));
            if (asked("ORDER_BUSY")) {
              await busy.promise;
              return text("busy_done", "ORDER_BUSY_DONE");
            }
            if (asked("ORDER_STUCK")) return refused();
            return text("idle_done", "ORDER_IDLE_DONE");
          }
          if (!body.includes('"main_idle"')) return toolCall("main_idle", "subagent", { request: { action: "message", agent: "idler", message: "ORDER_IDLE look" } });
          if (!body.includes('"main_busy"')) return toolCall("main_busy", "subagent", { request: { action: "message", agent: "busy", message: "ORDER_BUSY write", profile: "notes" } });
          if (!body.includes('"main_one"')) return toolCall("main_one", "subagent", { request: { action: "message", agent: "stuck1", message: "ORDER_STUCK one" } });
          if (!body.includes('"main_two"')) return toolCall("main_two", "subagent", { request: { action: "message", agent: "stuck2", message: "ORDER_STUCK two" } });
          return text("main_done", "ORDER_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER order them");
          // stuck1's card shows its own asker and no status line under it;
          // stuck2's wait shows in the agent list below.
          const cardPane = await session.waitForPane(
            (pane) =>
              pane.includes("The provider rejected this request. What should fx do?") &&
              pane.includes("Open stuck1's screen") &&
              pane.includes("stuck1 asks"),
            30_000,
          );
          expect(cardPane).not.toContain("stuck2 needs you");
          // stuck1's card holds the keys, so Down moves its choice; the list
          // opens with Ctrl+X, as it does on any screen with a prompt.
          await session.sendKeys("C-x");
          const list = await session.waitForPane((pane) =>
            subagentRow("idler", "idle").test(pane) && subagentRow("stuck2", "needs you").test(pane), 10_000);
          // They started idler, busy, stuck1, stuck2; the list puts both waits
          // first, then the working one, then the idle one, and the shown wait's
          // row says waiting.
          expectRowOrder(list, mainRow(), subagentRow("stuck1", "waiting"), subagentRow("stuck2", "needs you"), subagentRow("busy"), subagentRow("idler"));
          // Only busy runs in a profile other than main, and its row names it
          // after its model.
          expect(list).toMatch(/^ {2}\u251c busy {2,}.* {2,}working(?: \d+(?:h\d+m\d+s|m\d+s|s))? {2,}\S+ {2,}notes\s*$/m);
          expect(list).toMatch(/^ {2}\u2514 idler {2,}.* {2,}idle {2,}\S+\s*$/m);
          expect(list).not.toMatch(/ {2}main\s*$/m);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
        }, (home) => {
          const folder = join(home, ".fx", "agents", "notes");
          mkdirSync(folder, { recursive: true });
          writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: "Writes notes" }));
        });
      } finally {
        busy.release();
      }
    },
    TIMEOUT,
  );

  test(
    "the agent list shows each agent's title, state, and model in columns, and main's footer counts the subagents working",
    async () => {
      const reviewer = held();
      let childCalls = 0;
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          await reviewer.promise;
          return text("child_answer", "LIST_CHILD_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig for bugs" } });
        }
        return text("main_wait", "LIST_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER plan it");
        await session.waitForReplyAndTurnEnd("LIST_MAIN_WAITING", 30_000);
        await until("the reviewer's turn", () => childCalls >= 1);
        // Idle main prefixes its turn summary with the wait status and running
        // clock, and the footer keeps only the list's key (one place only).
        const waitRow = /\u2022 Waiting on 1 subagent \((\d+)s\)/;
        const hintRow = (pane: string) => (pane.trimEnd().split("\n").at(-1) ?? "").trimEnd();
        const waiting = await session.waitForPane((pane) => waitRow.test(pane) && hintRow(pane).endsWith("main \u2193") && !hintRow(pane).includes("1 subagent working"), 15_000);
        expect(hintRow(waiting)).toContain("main \u2193");
        expect(hintRow(waiting)).not.toContain("1 subagent working");
        // The clock advances, and the bullet blinks: it turns into a space
        // and back.
        const firstSeconds = Number(waitRow.exec(waiting)![1]);
        await session.waitForPane((pane) => Number(waitRow.exec(pane)?.[1] ?? firstSeconds) > firstSeconds, 5_000);
        await session.waitForPane((pane) => /^\s*Waiting on 1 subagent \(\d+s\)/m.test(pane), 5_000);
        await session.waitForPane((pane) => waitRow.test(pane), 5_000);
        await session.sendKeys("Down");
        // The reviewer's title is the title model's, from its task, as main's is.
        // The model follows the state; the main profile goes unnamed.
        const list = await session.waitForPane((pane) => /^ {2}\u2514 reviewer {2,}Review the parser {2,}working(?: \d+(?:h\d+m\d+s|m\d+s|s))? {2,}\S+\s*$/m.test(pane), 15_000);
        expect(list).toMatch(/^ {2}main {2,}Plan the parser work {2,}idle {2,}\S+\s*$/m);
        expect(list).toContain("Agents 2");
        // Main's row stays first and selected, above a working child.
        expectRowOrder(list, mainRow(), subagentRow("reviewer"));
        expect(list).toContain("\u2191\u2193 preview     enter switch     esc back");
        expect(list).not.toContain("delete close");
        await session.sendKeys("Escape");
        reviewer.release();
        await session.waitForPane((pane) => !pane.includes("subagent working") && !pane.includes("Waiting on 1 subagent"), 30_000);
      }, () => {}, false, {}, subagentTitles);
    },
    TIMEOUT,
  );

  test(
    "a prompt sent while main waits on its subagent keeps the activity row's bullet in every frame, whatever the animation phase",
    async () => {
      // The inline "Waiting on 1 subagent" row blinks on its 500 ms beat
      // (no 50 ms animation_phase spin while idle). Sending a prompt during
      // either half of the blink must show the grace Working row on every
      // frame until the reply arrives (`render_input.frameActivityBlink`).
      const reviewer = held();
      const folder = mkdtempSync(join(tmpdir(), "fx-grace-bullet-"));
      const tracePath = join(folder, "trace.log");
      const waitRow = /\u2022 Waiting on 1 subagent \(\d+s\)/;
      const darkWaitRow = /^ {2}Waiting on 1 subagent \(\d+s\)/m;
      let childCalls = 0;
      // Each round's reply waits until its turn's row shows, so the frames
      // between the send and the reply are painted.
      let roundReply = held();
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await reviewer.promise;
            return text("child_answer", "GRACE_CHILD_DONE");
          }
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig for bugs" } });
          }
          const round = /GRACE_PROMPT_(\d)/.exec(latestUserText(body))?.[1];
          if (!round) return text("main_wait", "GRACE_MAIN_WAITING");
          await roundReply.promise;
          return text("main_reply", `GRACE_REPLY_${round}`);
        }, async (session, { tape }) => {
          await session.sendText("SWITCH_USER plan it");
          await session.waitForReplyAndTurnEnd("GRACE_MAIN_WAITING", 30_000);
          await until("the reviewer's turn", () => childCalls >= 1);

          // Send once while the bullet is in its dark half and once while lit.
          const sent = [1, 2];
          for (const round of sent) {
            const target = round === 1 ? darkWaitRow : waitRow;
            await session.waitForPane((pane) => target.test(pane) && hasEmptyComposer(pane), 15_000);
            roundReply = held();
            await session.sendText(`GRACE_PROMPT_${round} hello`);
            await session.waitForPane((pane) => /^\s*\u2022? ?Working\b/m.test(pane), 15_000);
            roundReply.release();
            await session.waitForReplyAndTurnEnd(`GRACE_REPLY_${round}`, 30_000);
          }
          reviewer.release();
          await session.waitForPane((pane) => !pane.includes("subagent working") && !waitRow.test(pane), 30_000);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(30_000)).toBe(true);

          // Every frame from each prompt's send to its reply shows the
          // activity row: the grace's lit Working row, then the turn's row.
          const framesDir = join(folder, "frames");
          const replay = bunSpawnFxSync(["replay", tape, "--frames-dir", framesDir], { stdout: "pipe", stderr: "pipe" });
          expect(replay.exitCode).toBe(0);
          const grids = readdirSync(join(framesDir, "frames"))
            .filter((name) => name.endsWith(".grid.txt"))
            .sort()
            .map((name) => readFileSync(join(framesDir, "frames", name), "utf8")
              .split("\n").map((line) => line.replace(/^\|(.*)\|$/, "$1").trimEnd()).join("\n"));
          // A bullet in its off half leaves a space, never an empty row, and
          // every frame has a word, the grace's too.
          const activityRow = /^\s*\u2022? ?(?:Working|Thinking|Generating)\b/m;
          let checked = 0;
          for (const round of sent) {
            for (const grid of grids) {
              const sentThen = grid.includes(`GRACE_PROMPT_${round}`) && !(lastComposerLine(grid) ?? "").includes(`GRACE_PROMPT_${round}`);
              if (!sentThen || grid.includes(`GRACE_REPLY_${round}`)) continue;
              checked += 1;
              if (!activityRow.test(grid)) throw new Error(`a frame after GRACE_PROMPT_${round} has no activity row:\n${grid}`);
            }
          }
          expect(checked).toBeGreaterThan(0);
        }, () => {}, true, { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,frame_schedule" });
      } finally {
        reviewer.release();
        roundReply.release();
        rmSync(folder, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "the main agent's turn ending while its subagent works keeps the terminal busy and holds the completion sound until the subagent finishes",
    async () => {
      const reviewer = held();
      const folder = mkdtempSync(join(tmpdir(), "fx-turn-end-sound-"));
      const tracePath = join(folder, "trace.log");
      const tapePath = join(folder, "fx.fxtape");
      const traceText = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      const traceLines = (trace: string, needle: string) => trace.split("\n").filter((line) => line.includes(needle));
      // The root record's reports; the reviewer's own record has an id.
      const statusReports = (stdout: Buffer) =>
        [...stdout.toString("latin1").matchAll(/\x1b\]7501;([^\x1b]*)\x1b\\/g)]
          .map((match) => match[1]!.replace(/:msg=.*$/, ""))
          .filter((report) => !report.includes(":id="));
      let childCalls = 0;
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await reviewer.promise;
            return text("child_answer", "HOLD_CHILD_DONE");
          }
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig for bugs" } });
          }
          return text("main_wait", "HOLD_MAIN_WAITING");
        }, async (session) => {
          await session.sendText("SWITCH_USER plan it");
          await session.waitForReplyAndTurnEnd("HOLD_MAIN_WAITING", 30_000);
          await until("the reviewer's turn", () => childCalls >= 1);
          await session.waitForPane((pane) => /\u2022 Waiting on 1 subagent \(\d+s\)/.test(pane), 15_000);

          // Main's turn has ended while the reviewer still works: no turn-end
          // sound has played, and the program status still reads working.
          expect(traceLines(traceText(), "sound play kind=turn_end")).toEqual([]);
          const reportsWhileWorking = statusReports(
            Buffer.concat(readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload)),
          );
          expect(reportsWhileWorking.at(-1)).toBe("state=working:app=fx");
          const reviewerRecords = subagentRecords(
            Buffer.concat(readTapeFrames(tapePath, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload)),
          );
          expect(reviewerRecords.at(-1)).toMatchObject({ state: "working", title: "reviewer" });

          reviewer.release();
          await session.waitForPane((pane) => !pane.includes("subagent working") && !pane.includes("Waiting on 1 subagent"), TIMEOUT);
          await until("the turn-end sound", () => traceLines(traceText(), "sound play kind=turn_end").length > 0);
          await session.waitForPane((pane) => turnSettled(pane) && !pane.includes("subagent working"), TIMEOUT);

          expect(traceLines(traceText(), "sound play kind=turn_end cue=success")).toHaveLength(1);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const reports = statusReports(Buffer.concat(stdoutFrames(tapePath).map((frame) => frame.payload)));
          const cleared = reports.lastIndexOf("state=clear");
          expect(cleared).toBeGreaterThan(0);
          expect(reports[cleared - 1]).toBe("state=done:app=fx");
          const lastWorking = reports.lastIndexOf("state=working:app=fx");
          expect(lastWorking).toBeGreaterThan(-1);
          expect(reports.slice(0, lastWorking)).not.toContain("state=done:app=fx");
        }, (home) => {
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", sound: { turn_end: true, attention_required: true } }));
        }, false, {
          FX_SOUND: undefined,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "notifications,program_status",
          FX_RECORD: tapePath,
        });
      } finally {
        reviewer.release();
        rmSync(folder, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "each subagent's wait on the user reaches the terminal in its own record, and the record clears when its work ends",
    async () => {
      const retried: Record<string, number> = {};
      await withFx((body) => {
        if (!isMainRequest(body)) {
          const tag = userTexts(body).some((entry) => entry.includes("RECORD_ASK_ONE")) ? "ONE" : "TWO";
          // Each one's first request runs out of credits, and its retry answers.
          retried[tag] = (retried[tag] ?? 0) + 1;
          if (retried[tag] === 1) return outOfCredits();
          return text(`done_${tag}`, `RECORD_${tag}_DONE`);
        }
        if (!body.includes('"main_one"')) {
          return messageSteps([
            { id: "main_one", agent: "asker1", message: "RECORD_ASK_ONE" },
            { id: "main_two", agent: "asker2", message: "RECORD_ASK_TWO" },
          ]);
        }
        return text(`main_${body.length}`, "RECORD_MAIN_REPLY");
      }, async (session, context) => {
        const records = () => subagentRecords(Buffer.concat(
          readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload),
        ));
        const blockedOn = (tag: string) => records().find((record) =>
          record.state === "blocked" && record.title === `asker${tag === "ONE" ? 1 : 2}` && record.msg.includes("Out of credits"));
        await session.sendText("SWITCH_USER");
        // Main's screen shows one wait at a time, but each subagent's own
        // record carries its wait while it lasts.
        await until("both waits in their own records", () => blockedOn("ONE") !== undefined && blockedOn("TWO") !== undefined);
        const one = blockedOn("ONE")!;
        const two = blockedOn("TWO")!;
        expect(one.id).not.toBe(two.id);
        expect([one.title, two.title].sort()).toEqual(["asker1", "asker2"]);
        expect(one.app).toBe("fx");

        // The first choice retries, once for each picker.
        await session.waitForPane((pane) => pane.includes("I added credits, retry"), 30_000);
        await session.sendKeys("1");
        await until("the first retry", () => Object.values(retried).filter((count) => count >= 2).length >= 1);
        await session.waitForPane((pane) => pane.includes("I added credits, retry"), 30_000);
        await session.sendKeys("1");
        await until("both records cleared", () => {
          const all = records();
          return [one.id, two.id].every((id) => all.filter((record) => record.id === id).at(-1)?.state === "clear");
        });
        await session.waitForPane((pane) => turnSettled(pane) && !pane.includes("subagent working") && !pane.includes("I added credits, retry"), TIMEOUT);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
      }, () => {}, true);
    },
    TIMEOUT,
  );

  test(
    "fx holds at most 63 subagent records, a waiting subagent's first, so a terminal never drops the root record",
    async () => {
      const workers = held();
      const workerCount = 65;
      let workerCalls = 0;
      let askerCalls = 0;
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((entry) => entry.includes("CAP_ASK_TASK"))) {
              askerCalls += 1;
              if (askerCalls === 1) return outOfCredits();
              return text("cap_ask_done", "CAP_ASK_DONE");
            }
            workerCalls += 1;
            await workers.promise;
            return text(`cap_worker_${workerCalls}`, "CAP_WORKER_DONE");
          }
          if (!body.includes('"cap_w0"')) {
            return messageSteps([
              ...Array.from({ length: workerCount }, (_, index) => ({ id: `cap_w${index}`, agent: `w${index}`, message: `CAP_WORK_TASK ${index}` })),
              // Started last, so only its wait on the user gets it a record.
              { id: "cap_asker", agent: "asker", message: "CAP_ASK_TASK" },
            ]);
          }
          return text(`cap_main_${body.length}`, "CAP_MAIN_REPLY");
        }, async (session, context) => {
          const written = () => Buffer.concat(
            readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload),
          );
          // The records a terminal holds after each report, and the most it held.
          const terminalRecords = () => {
            const shown = new Map<string, SubagentRecordReport>();
            let most = 0;
            for (const record of subagentRecords(written())) {
              if (record.state === "clear") shown.delete(record.id);
              else shown.set(record.id, record);
              most = Math.max(most, shown.size);
            }
            return { shown: [...shown.values()], most };
          };
          await session.sendText("SWITCH_USER");
          await until("every worker's turn", () => workerCalls >= workerCount, 60_000);
          await until("the asker's wait in its record", () =>
            terminalRecords().shown.some((record) => record.state === "blocked" && record.title === "asker" && record.msg.includes("Out of credits")), 60_000);
          const { shown, most } = terminalRecords();
          expect(most).toBeLessThanOrEqual(63);
          expect(shown.length).toBe(63);
          expect(shown.filter((record) => record.state === "working").length).toBe(62);

          await session.waitForPane((pane) => pane.includes("I added credits, retry"), 30_000);
          await session.sendKeys("1");
          workers.release();
          await until("every record cleared", () => terminalRecords().shown.length === 0, 60_000);
          expect(terminalRecords().most).toBeLessThanOrEqual(63);
          await session.waitForPane((pane) => turnSettled(pane) && !pane.includes("subagent working") && !pane.includes("subagents working"), TIMEOUT);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);
        }, () => {}, true);
      } finally {
        workers.release();
      }
    },
    TIMEOUT * 3,
  );

  test(
    "stopping main's turn while its subagent works keeps the terminal busy until the subagent ends",
    async () => {
      const reviewer = held();
      const mainHold = held();
      let childCalls = 0;
      let mainWaiting = false;
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await reviewer.promise;
            return text("child_answer", "STOP_CHILD_DONE");
          }
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "STOP_REVIEW_TASK" } });
          }
          if (body.includes("STOP_CHILD_DONE")) return text("main_after", "STOP_MAIN_AFTER");
          mainWaiting = true;
          await mainHold.promise;
          return text("main_late", "STOP_MAIN_LATE");
        }, async (session, context) => {
          const reports = () => [...Buffer.concat(
            readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload),
          ).toString("latin1").matchAll(/\x1b\]7501;([^\x1b]*)\x1b\\/g)].map((match) => match[1]!.replace(/:msg=.*$/, ""));
          await session.sendText("SWITCH_USER");
          await until("the reviewer's turn and main's held step", () => childCalls >= 1 && mainWaiting);
          await session.sendKeys("Escape");
          await session.waitForText("esc again to interrupt", 10_000);
          await session.sendKeys("Escape");
          await session.waitForText("What can fx do differently?", 15_000);
          // Main's turn stopped; the reviewer still works, in its own record
          // and in the root record.
          await until("the stop to settle", () => reports().filter((report) => !report.includes(":id=")).at(-1) === "state=working:app=fx");
          const records = subagentRecords(Buffer.concat(readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload)));
          expect(records.at(-1)?.state).toBe("working");
          expect(records.at(-1)?.title).toBe("reviewer");

          reviewer.release();
          await session.waitForReplyAndTurnEnd("STOP_MAIN_AFTER", 30_000);
          await session.waitForPane((pane) => turnSettled(pane) && !pane.includes("subagent working"), TIMEOUT);
          const after = reports();
          expect(after.filter((report) => !report.includes(":id=")).at(-1)).toBe("state=done:app=fx");
          expect(after.filter((report) => report.includes(":id=")).at(-1)).toMatch(/^state=clear:id=subagent\/[A-Za-z0-9_-]+$/);
        }, () => {}, true);
      } finally {
        reviewer.release();
        mainHold.release();
      }
    },
    TIMEOUT,
  );

  test(
    "the terminal stays busy while a subagent's own subagent works after main and its parent have ended their turns",
    async () => {
      const helper = held();
      let helperAsked = false;
      // The root record's reports, without the subagents' own records.
      const rootReports = (stdout: Buffer) =>
        [...stdout.toString("latin1").matchAll(/\x1b\]7501;([^\x1b]*)\x1b\\/g)]
          .map((match) => match[1]!.replace(/:msg=.*$/, ""))
          .filter((report) => !report.includes(":id="));
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((text) => text.includes("NESTED_HELPER_TASK"))) {
              helperAsked = true;
              await helper.promise;
              return text("helper", "NESTED_HELPER_DONE");
            }
            if (body.includes("NESTED_HELPER_DONE")) return text("lead_after", "NESTED_LEAD_SAW_HELPER");
            if (!body.includes('"lead_sub"')) {
              return toolCall("lead_sub", "subagent", {
                request: { action: "message", agent: "helper", message: "NESTED_HELPER_TASK" },
              });
            }
            return text("lead_started", "NESTED_LEAD_STARTED");
          }
          if (body.includes("NESTED_LEAD_SAW_HELPER")) return text("main_after", "NESTED_MAIN_SAW_LEAD_AFTER");
          if (body.includes("NESTED_LEAD_STARTED")) return text("main_idle", "NESTED_MAIN_IDLE");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "lead", message: "NESTED_LEAD_TASK" },
            });
          }
          return text("main_done", "NESTED_MAIN_DONE");
        }, async (session, context) => {
          await session.sendText("SWITCH_USER");
          // Main and lead have both ended their turns; only lead's helper works.
          await session.waitForReplyAndTurnEnd("NESTED_MAIN_IDLE", 30_000);
          await until("the helper's request", () => helperAsked);
          await session.waitForPane((pane) => pane.includes("1 subagent working"), 15_000);
          const whileWorking = rootReports(
            Buffer.concat(readTapeFrames(context.tape, { ignoreTruncatedTail: true }).filter((frame) => frame.kind === 1).map((frame) => frame.payload)),
          );
          expect(whileWorking.at(-1)).toBe("state=working:app=fx");

          helper.release();
          await session.waitForReplyAndTurnEnd("NESTED_MAIN_SAW_LEAD_AFTER", 30_000);
          await session.waitForPane((pane) => turnSettled(pane) && !pane.includes("subagent working"), TIMEOUT);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          // Nothing reported the work done while the helper still worked.
          const reports = rootReports(Buffer.concat(stdoutFrames(context.tape).map((frame) => frame.payload)));
          const lastWorking = reports.lastIndexOf("state=working:app=fx");
          expect(lastWorking).toBeGreaterThan(-1);
          expect(reports.slice(0, lastWorking)).not.toContain("state=done:app=fx");
          expect(reports.slice(lastWorking + 1)).toEqual(["state=done:app=fx", "state=clear"]);
        }, () => {}, true);
      } finally {
        helper.release();
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent with no title yet shows what it is for in the agent list, and the list's search finds a word only that text holds",
    async () => {
      const auditor = held();
      const auditorTitle = held();
      let childCalls = 0;
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          await auditor.promise;
          return text("child_answer", "PURPOSE_CHILD_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: {
              action: "message",
              agent: "auditor",
              message: "Review src/parser.zig for bugs",
              instructions: "You audit the zebra crossing logic.\nKeep each note short.",
            },
          });
        }
        return text("main_wait", "PURPOSE_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER plan it");
        await session.waitForReplyAndTurnEnd("PURPOSE_MAIN_WAITING", 30_000);
        await until("the auditor's turn", () => childCalls >= 1);
        await session.waitForPane((pane) => pane.includes("Waiting on 1 subagent"), 15_000);
        // Down opens the list only once main's turn is over and its composer is empty.
        await session.waitForComposer(15_000);
        await session.sendKeys("Down");

        // The title model has not answered for the auditor, so its row has
        // no title; it says what the subagent is for.
        const untitled = await session.waitForPane((pane) => pane.includes(LIST_HINT) && /^ {2}\u2514 auditor {2,}\S/m.test(pane), 15_000);
        expect(untitled).toMatch(/^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\. {2,}working/m);
        expect(untitled).not.toContain("New session");
        expect(untitled).toContain("Agents 2");

        // A word only that text holds finds the row, in any case.
        await session.sendLiteral("ZEBRA");
        const found = await session.waitForPane((pane) => composerContains(pane, "ZEBRA") && pane.includes("Agents 1"), 10_000);
        expect(found).toMatch(/^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\./m);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes("Agents 2") && !composerContains(pane, "ZEBRA"), 10_000);

        // Once the title model answers, the row shows the title, as any
        // titled row does, and the search still finds it by what it is for.
        auditorTitle.release();
        const titled = await session.waitForPane((pane) => /^ {2}\u2514 auditor {2,}Review the parser {2,}working/m.test(pane), 15_000);
        expect(titled).not.toContain("You audit the zebra");
        await session.sendLiteral("zebra");
        const matched = await session.waitForPane((pane) => composerContains(pane, "zebra") && pane.includes("Agents 1"), 10_000);
        expect(matched).toMatch(/^ {2}\u2514 auditor {2,}Review the parser {2,}working/m);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes("Agents 2") && !composerContains(pane, "zebra"), 10_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        auditor.release();
        await session.waitForPane((pane) => !pane.includes("subagent working") && !pane.includes("Waiting on 1 subagent"), 30_000);
      }, () => {}, false, {}, {
        titleResponses: Array.from({ length: 8 }, () => async (body: string) => {
          if (!body.includes("src/parser.zig")) return fakeGatewayFinalText("Plan the parser work");
          await auditorTitle.promise;
          return fakeGatewayFinalText("Review the parser");
        }),
      });
    },
    TIMEOUT,
  );

  test(
    "after a resume, a restored subagent with no title shows what it is for in the agent list, and the search finds it by that text",
    async () => {
      const auditor = held();
      let childCalls = 0;
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          // The subagent's first turn is cut short by the quit, so it has
          // saved no title.
          await auditor.promise;
          return text("child_answer", "PURPOSE_CHILD_LATE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: {
              action: "message",
              agent: "auditor",
              message: "Review src/parser.zig for bugs",
              instructions: "You audit the zebra crossing logic.\nKeep each note short.",
            },
          });
        }
        return text("main_wait", "PURPOSE_MAIN_WAITING");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER plan it");
        await session.waitForReplyAndTurnEnd("PURPOSE_MAIN_WAITING", 30_000);
        await until("the auditor's turn", () => childCalls >= 1);
        await session.waitForComposer(15_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        auditor.release();

        const mains = sessionsHolding(home, "PURPOSE_MAIN_WAITING");
        expect(mains).toHaveLength(1);
        const resumed = await launch(`--resume ${mains[0]}`);
        await resumed.waitForComposer(15_000);
        // The restored subagent counts at once, so the footer offers the list.
        await resumed.waitForPane((pane) => pane.includes("main \u2193"), 10_000);
        await resumed.sendKeys("Down");
        const list = await resumed.waitForPane((pane) => pane.includes(LIST_HINT) && /^ {2}\u2514 auditor {2,}\S/m.test(pane), 15_000);
        // The quit cut the auditor's turn short, so its row says stopped.
        expect(list).toMatch(/^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\. {2,}stopped/m);
        expect(list).not.toContain("New session");

        await resumed.sendLiteral("zebra");
        const found = await resumed.waitForPane((pane) => composerContains(pane, "zebra") && pane.includes("Agents 1"), 10_000);
        expect(found).toMatch(/^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\./m);
        await resumed.sendKeys("Escape");
        await resumed.waitForPane((pane) => pane.includes("Agents 2") && !composerContains(pane, "zebra"), 10_000);
        await resumed.sendKeys("Escape");
        await resumed.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent's own subagent with no title yet shows what it is for in the agent list, and the search finds it by that text",
    async () => {
      const helper = held();
      let helperAsked = false;
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((text) => text.includes("PURPOSE_HELPER_TASK"))) {
              helperAsked = true;
              await helper.promise;
              return text("helper", "PURPOSE_HELPER_DONE");
            }
            if (body.includes("PURPOSE_HELPER_DONE")) return text("lead_after", "PURPOSE_LEAD_SAW_HELPER");
            if (!body.includes('"lead_sub"')) {
              return toolCall("lead_sub", "subagent", {
                request: { action: "message", agent: "helper", message: "PURPOSE_HELPER_TASK", instructions: "You check the zebra crossing logic." },
              });
            }
            return text("lead_started", "PURPOSE_LEAD_STARTED");
          }
          if (body.includes("PURPOSE_LEAD_SAW_HELPER")) return text("main_after", "PURPOSE_MAIN_SAW_LEAD_AFTER");
          if (body.includes("PURPOSE_LEAD_STARTED")) return text("main_idle", "PURPOSE_MAIN_IDLE");
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: { action: "message", agent: "lead", message: "PURPOSE_LEAD_TASK" },
            });
          }
          return text("main_done", "PURPOSE_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER");
          await session.waitForReplyAndTurnEnd("PURPOSE_MAIN_IDLE", 30_000);
          await until("the helper's request", () => helperAsked);
          await session.waitForPane((pane) => pane.includes("1 subagent working"), 15_000);
          await session.waitForComposer(15_000);

          // Lead's helper has no title yet, and sits under lead on a branch of
          // its own; its row says what it is for.
          await session.sendKeys("Down");
          const list = await session.waitForPane((pane) => /^ {4}\u2514 helper /m.test(pane), 10_000);
          expect(list).toMatch(/^ {4}\u2514 helper {2,}You check the zebra crossing logic\. {2,}working/m);
          expect(list).not.toContain("New session");

          // A word only that text holds finds it, listed on its own.
          await session.sendLiteral("zebra");
          const found = await session.waitForPane((pane) => composerContains(pane, "zebra") && pane.includes("Agents 1"), 10_000);
          expect(found).toMatch(/^ {2}\u2514 helper {2,}You check the zebra crossing logic\./m);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => pane.includes("Agents 3") && !composerContains(pane, "zebra"), 10_000);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
          helper.release();
          await session.waitForPane((pane) => pane.includes("PURPOSE_MAIN_SAW_LEAD_AFTER") && !pane.includes("subagent working"), 30_000);
        });
      } finally {
        helper.release();
      }
    },
    TIMEOUT,
  );

  test(
    "after a resume, the agent list shows a restored subagent's own title, before and after it is shown",
    async () => {
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("TITLE_AGAIN")) return text("child_again", "TITLE_CHILD_AGAIN");
          return text("child_answer", "TITLE_CHILD_DONE");
        }
        if (body.includes("TITLE_CHILD_AGAIN")) return text("main_again_done", "TITLE_MAIN_AGAIN_DONE");
        if (latestUserText(body).includes("SWITCH_USER again")) {
          return toolCall("main_again", "subagent", { request: { action: "message", agent: "reviewer", message: "TITLE_AGAIN look once more" } });
        }
        if (body.includes("TITLE_CHILD_DONE")) return text("main_done", "TITLE_MAIN_DONE");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig for bugs" } });
        }
        return text("main_wait", "TITLE_MAIN_WAITING");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER plan it");
        await session.waitForReplyAndTurnEnd("TITLE_MAIN_DONE", 30_000);
        await session.waitForComposer(15_000);
        await session.sendKeys("Down");
        await session.waitForPane((pane) => /^ {2}\u2514 reviewer {2,}Review the parser {2,}/m.test(pane), 15_000);
        await session.sendKeys("Escape");
        // An Esc read together with the next key would be Alt plus it.
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);

        const mains = sessionsHolding(home, "TITLE_MAIN_DONE");
        expect(mains).toHaveLength(1);
        const resumed = await launch(`--resume ${mains[0]}`);
        await resumed.waitForComposer(15_000);
        // The restored subagent counts at once, so the footer offers the list.
        await resumed.waitForPane((pane) => pane.includes("main \u2193"), 10_000);
        // Its title comes from its saved session, before its conversation is opened.
        await resumed.sendKeys("Down");
        await resumed.waitForPane((pane) => /^ {2}\u2514 reviewer {2,}Review the parser {2,}/m.test(pane), 15_000);
        await resumed.sendKeys("Escape");
        await resumed.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await showAgent(resumed, "reviewer");
        await resumed.waitForPane((pane) => pane.includes("TITLE_CHILD_DONE"), 15_000);
        await resumed.sendKeys("C-x");
        const list = await resumed.waitForPane((pane) => pane.includes(LIST_HINT), 15_000);
        expect(list).toMatch(/^ {2}\u2514 reviewer {2,}Review the parser {2,}/m);
        expect(list).not.toContain("New session");
        await resumed.sendKeys("Escape");
        await resumed.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await showAgent(resumed, "main");
        await resumed.waitForComposer(15_000);
        await resumed.sendText("/quit");
        expect(await resumed.waitForSessionEnd(15_000)).toBe(true);

        // Main messages it before the list is ever opened: its session opens
        // for that turn, and the title comes with it.
        const again = await launch(`--resume ${mains[0]}`);
        await again.waitForComposer(15_000);
        await again.sendText("SWITCH_USER again");
        await again.waitForReplyAndTurnEnd("TITLE_MAIN_AGAIN_DONE", 30_000);
        await again.waitForComposer(15_000);
        await again.sendKeys("Down");
        await again.waitForPane((pane) => /^ {2}\u2514 reviewer {2,}Review the parser {2,}/m.test(pane), 15_000);
        await again.sendKeys("Escape");
      }, () => {}, false, {}, subagentTitles);
    },
    TIMEOUT,
  );

  test(
    "the agent list keeps main first, then its working subagents, then the rest newest reply first through resume, and preserves selection",
    async () => {
      const gates = { reviewer: held(), tester: held() };
      const started = { reviewer: false, tester: false };
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            const who = userTexts(body).some((value) => value.includes("ORDER_TEST_TASK")) ? "tester" : "reviewer";
            started[who] = true;
            await gates[who].promise;
            return text(`order_${who}_done`, `ORDER_${who.toUpperCase()}_DONE`);
          }
          if (!body.includes('"order_review"')) {
            return toolCall("order_review", "subagent", {
              request: { action: "message", agent: "reviewer", message: "ORDER_REVIEW_TASK check the parser", report: "never" },
            });
          }
          if (!body.includes('"order_test"')) {
            return toolCall("order_test", "subagent", {
              request: { action: "message", agent: "tester", message: "ORDER_TEST_TASK check the tests", report: "never" },
            });
          }
          if (latestUserText(body).includes("ORDER_MAIN_NEW_REPLY")) return text("order_main_new", "ORDER_MAIN_NEWEST");
          return text("order_main_idle", "ORDER_MAIN_IDLE");
        }, async (session, { home, launch }) => {
          await session.sendText("SWITCH_USER start both workers");
          await session.waitForReplyAndTurnEnd("ORDER_MAIN_IDLE", 30_000);
          await until("both workers' requests", () => started.reviewer && started.tester);
          await session.waitForPane((pane) => /\u2022 Waiting on 2 subagents \(\d+s\)/.test(pane), 15_000);
          await session.sendKeys("Down");
          const initial = await session.waitForPane((pane) =>
            subagentRow("reviewer", "working").test(pane)
            && subagentRow("tester", "working").test(pane)
            && mainRow("idle").test(pane), 15_000);
          // Main stays first while idle, and the workers keep the order they
          // started in under it.
          expectRowOrder(initial, mainRow(), subagentRow("reviewer"), subagentRow("tester"));
          await session.sendKeys("Down");
          await waitForSelectedRow(session, "reviewer");
          await session.sendKeys("Down");
          const moved = await waitForSelectedRow(session, "tester");
          expect(moved).toContain("enter switch     delete close     esc back");
          // Each move shows the agent it lands on: tester is on screen now.
          const onTester = await session.waitForPane((pane) => pane.includes("\u2503 ORDER_TEST_TASK") && pane.includes(LIST_HINT), 10_000);
          expect(onTester).not.toContain("ORDER_MAIN_IDLE");

          gates.reviewer.release();
          const reordered = await session.waitForPane((pane) =>
            subagentRow("tester", "working").test(pane)
            && subagentRow("reviewer").test(pane)
            && !subagentRow("reviewer", "working").test(pane)
            && mainRow("(?:idle|finished)").test(pane), 30_000);
          // The worker moves above the subagent that finished, and the
          // highlight moves with it; tester stays on screen.
          expectRowOrder(reordered, mainRow(), subagentRow("tester"), subagentRow("reviewer"));
          await waitForSelectedRow(session, "tester");
          expect(await session.capturePane()).toContain("\u2503 ORDER_TEST_TASK");
          gates.tester.release();
          // Reports are disabled, so tester has the newest reply of the two.
          // Its row can read done a moment before the main loop applies its
          // last events, which carry the reply's time, so wait for the order
          // to settle rather than read the first frame where nothing works.
          const idle = await session.waitForPane((pane) =>
            subagentRow("tester").test(pane) && subagentRow("reviewer").test(pane)
            && mainRow("idle").test(pane)
            && pane.includes(LIST_HINT) && !subagentRow("\\S+", "working").test(pane)
            && pane.search(subagentRow("tester")) < pane.search(subagentRow("reviewer")), 30_000);
          expectRowOrder(idle, mainRow(), subagentRow("tester"), subagentRow("reviewer"));
          await waitForSelectedRow(session, "tester");
          await session.waitForPane((pane) => pane.includes("ORDER_TESTER_DONE") && pane.includes(LIST_HINT), 10_000);
          // Enter keeps tester; wait for its footer, not only for the list to go.
          await session.sendKeys("Enter");
          const kept = await session.waitForPane((pane) => !pane.includes("esc back") && pane.includes("tester \u00b7 done \u2193"), 10_000);
          expect(kept).toContain("ORDER_TESTER_DONE");
          expect(kept).toContain("tester \u00b7 done \u2193");
          expect(kept).not.toContain("ORDER_MAIN_IDLE");

          await showAgent(session, "main");
          await session.waitForText("ORDER_MAIN_IDLE", 10_000);
          await session.sendText("SWITCH_USER ORDER_MAIN_NEW_REPLY");
          await session.waitForText("ORDER_MAIN_NEWEST", 30_000);
          await session.sendKeys("C-x");
          const mainNewest = await session.waitForPane((pane) => pane.includes(LIST_HINT)
            && mainRow("idle").test(pane), 15_000);
          expectRowOrder(mainNewest, mainRow(), subagentRow("tester"), subagentRow("reviewer"));
          expect(mainNewest).not.toContain("delete close");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
          expect(await session.captureFullScrollback()).toContain("ORDER_MAIN_NEWEST");
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(15_000)).toBe(true);

          const parents = sessionsHolding(home, "ORDER_MAIN_NEWEST");
          expect(parents).toHaveLength(1);
          const resumed = await launch(`--resume ${parents[0]}`);
          await resumed.waitForText("ORDER_MAIN_NEWEST", 30_000);
          await resumed.sendKeys("C-x");
          const restored = await resumed.waitForPane((pane) => pane.includes(LIST_HINT)
            && subagentRow("tester").test(pane) && subagentRow("reviewer").test(pane), 15_000);
          expectRowOrder(restored, mainRow(), subagentRow("tester"), subagentRow("reviewer"));
          expect(restored).not.toContain("delete close");
          // Moving onto a saved subagent's row shows its saved conversation,
          // and moving back shows main's again.
          await resumed.sendKeys("Down");
          await waitForSelectedRow(resumed, "tester");
          const savedTester = await resumed.waitForPane((pane) => pane.includes("\u2503 ORDER_TEST_TASK") && pane.includes(LIST_HINT), 15_000);
          expect(savedTester).not.toContain("ORDER_MAIN_NEWEST");
          await resumed.sendKeys("Up");
          await waitForSelectedRow(resumed, "main");
          await resumed.waitForPane((pane) => pane.includes("ORDER_MAIN_NEWEST") && pane.includes(LIST_HINT), 15_000);
          await resumed.sendKeys("Enter");
          await resumed.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
          expect(await resumed.capturePane()).toContain("ORDER_MAIN_NEWEST");
        });
      } finally {
        gates.reviewer.release();
        gates.tester.release();
      }
    },
    TIMEOUT,
  );

  // A subagent resumed in this process builds its view while main is on
  // screen. Its first show, while the follow-up's shell call still runs, must
  // keep every row in scrollback.
  test(
    "a resumed subagent shown for the first time keeps every row in scrollback",
    async () => {
      const rowMarkers = Array.from({ length: 300 }, (_, index) => `ROW-${String(index + 1).padStart(4, "0")}`);
      const followMarkers = Array.from({ length: 12 }, (_, index) => `FOLLOW-L${String(index + 1).padStart(2, "0")}`);
      const rowReply = rowMarkers
        .map((marker, index) => `${marker} reviewer row ${index + 1}: a final-reply line kept for the scrollback check.`)
        .join("\n\n");
      const followUp = followMarkers
        .map((marker, index) => `${marker} ${index === 0 ? "FOLLOWUP_TASK keep the second batch running." : "follow-up line."}`)
        .join("\n");
      let slowCallServed = false;
      let gateFile = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (latestUserText(body).includes("FOLLOWUP_TASK")) {
            if (body.includes('"follow_slow"')) return text("follow_done", "FOLLOWUP_DONE");
            slowCallServed = true;
            // The loop stops after 1200 checks, so a failed test cannot leave the call running.
            return toolCall("follow_slow", "shell", {
              request: { action: "run", command: `i=0; while [ ! -e '${gateFile}' ] && [ "$i" -lt 1200 ]; do sleep 0.1; i=$((i + 1)); done; echo SLOW-DONE`, yield_time_ms: 150_000 },
            });
          }
          return text("row_done", rowReply);
        }
        if (latestUserText(body).includes("ROW_FOLLOWUP")) {
          if (!body.includes('"main_followup"')) {
            return toolCall("main_followup", "subagent", {
              request: { action: "message", agent: "reviewer", message: followUp, report: "never" },
            });
          }
          return text("main_two", "SWITCH_MAIN_TWO");
        }
        if (!body.includes('"main_start_row"')) {
          return toolCall("main_start_row", "subagent", {
            request: { action: "message", agent: "reviewer", message: "ROW_TASK write the transcript rows", report: "never" },
          });
        }
        return text("main_one", "SWITCH_MAIN_ONE");
      }, async (session, { home, launch, workspace }) => {
        gateFile = join(workspace, "reviewer-slow-gate");
        await session.sendText("SWITCH_USER ROW_START start the reviewer");
        await session.waitForReplyAndTurnEnd("SWITCH_MAIN_ONE", 60_000);
        // The resume must see the whole first turn, so wait until its last row is saved.
        await until("the reviewer's first turn to be saved", () => sessionsHolding(home, "ROW-0300").length > 0, 60_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        const parents = sessionsHolding(home, "SWITCH_MAIN_ONE");
        expect(parents).toHaveLength(1);

        const resumed = await launch(`--resume ${parents[0]}`);
        await resumed.waitForText("SWITCH_MAIN_ONE", 30_000);
        await resumed.sendText("SWITCH_USER ROW_FOLLOWUP send the reviewer a follow-up");
        await resumed.waitForText("SWITCH_MAIN_TWO", 60_000);
        await until("the follow-up's shell call to be served", () => slowCallServed, 90_000);
        await showAgent(resumed, "reviewer");
        await resumed.waitForPane((pane) => pane.includes("\u2503 FOLLOW-L01") && !pane.includes(LIST_HINT), 20_000);
        // The follow-up's answer comes only after its shell call returns. The call
        // waits for a gate file that this test creates after this check, so the
        // pane shows the switch made while the call still ran. The call's command
        // text contains SLOW-DONE, so that marker cannot show absence.
        expect(await resumed.capturePane()).not.toContain("FOLLOWUP_DONE");
        writeFileSync(gateFile, "");
        await resumed.waitForStableScrollback((scrollback) => scrollback.includes("FOLLOW-L12"), 30_000);

        const scrollback = await resumed.captureFullScrollback();
        const lost = [...rowMarkers, ...followMarkers].filter((marker) => !scrollback.includes(marker));
        expect({ lost: lost.join(" ") }).toEqual({ lost: "" });
      });
    },
    TIMEOUT,
  );

  test(
    "Delete, then Delete again, in the agent list closes a working subagent for good: main hears the user closed it, and a resume doesn't bring it back",
    async () => {
      const reviewer = held();
      let childCalls = 0;
      // The trace lives in the test's home, set before fx starts.
      const env: Record<string, string> = {};
      let tracePath = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          await reviewer.promise;
          return text("child_answer", "CLOSE_CHILD_DONE");
        }
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig for bugs" } });
        }
        if (body.includes('\\"cause\\":\\"user_close\\"')) return text("main_told", "CLOSE_MAIN_TOLD");
        return text("main_wait", "CLOSE_MAIN_WAITING");
      }, async (session, { home, launch }) => {
        await session.sendText("SWITCH_USER review it");
        await session.waitForReplyAndTurnEnd("CLOSE_MAIN_WAITING", 30_000);
        await until("the reviewer's turn", () => childCalls >= 1);
        await session.sendKeys("Down");
        await session.waitForText("esc back", 10_000);
        // On main's row, Delete does nothing: closing the only instance would end fx. The
        // next key is handled once the hint changes, so by then the trace
        // shows whether Delete armed anything.
        await session.sendKeys("BSpace");
        await session.sendKeys("Down");
        const working = await session.waitForText("enter switch     delete close     esc back", 10_000);
        // Behind the list is main's conversation, whose row names the
        // reviewer it started, or the highlighted reviewer's, which starts
        // with that message; which one shows first depends on timing.
        expect(working).toMatch(/Started reviewer|Review src\/parser\.zig for bugs/);
        expectRowOrder(working, mainRow(), subagentRow("reviewer"));
        expect(readFileSync(tracePath, "utf8")).not.toContain("agents_menu_close_armed");
        await session.sendKeys("BSpace");
        const warning = await session.waitForText("press delete again to close this subagent", 10_000);
        expect(warning).not.toContain("any other key");
        expect(readFileSync(tracePath, "utf8")).toContain("agents_menu_close_armed");
        // Any other key keeps it. Main's row is above the worker.
        await session.sendKeys("Up");
        await session.waitForPane((pane) => !pane.includes("press delete again to close this subagent")
          && mainRow().test(pane) && !pane.includes("delete close"), 10_000);
        await session.sendKeys("Down");
        // The forward Delete key arms and closes, as Backspace does.
        await session.sendKeys("DC");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("DC");
        const closed = await session.waitForPane((pane) => !subagentRow("reviewer").test(pane) && pane.includes("esc back"), 15_000);
        // Main is on screen again, and the reviewer's turn ended with the close.
        expect(closed).toContain("SWITCH_USER review it");
        await session.sendKeys("Escape");
        // The list takes every key until it closes, /quit below included.
        await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        await session.waitForText("CLOSE_MAIN_TOLD", 30_000);
        expect(await session.capturePane()).not.toContain("subagent working");
        reviewer.release();
        expect(childCalls).toBe(1);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);

        const parents = sessionsHolding(home, "CLOSE_MAIN_TOLD");
        expect(parents.length).toBe(1);
        const resumed = await launch(`--resume ${parents[0]}`);
        await resumed.waitForText("CLOSE_MAIN_TOLD", 30_000);
        // Main alone: no agent indicator, and ↓ opens no list, which would
        // take the next key; the composer shows it instead.
        expect(await resumed.capturePane()).not.toContain("main \u2193");
        await resumed.sendKeys("Down");
        await resumed.sendLiteral("z");
        const typed = await resumed.waitForPane((pane) => composerContains(pane, "z"), 10_000);
        expect(typed).not.toContain("esc back");
      }, (home) => {
        tracePath = join(home, "fx-trace.log");
        env.FX_TRACE_LOG = tracePath;
      }, false, env);
    },
    TIMEOUT,
  );

  // Main has started two subagents: `worker`, whose turn the test holds, so it
  // works until the test ends, and `scribe`, which answered at once and is
  // idle. The list shows them under main in that order. `run` gets the
  // trace log's text, read fresh on each call.
  async function withWorkerAndScribe(run: (session: TmuxSession, trace: () => string) => Promise<void>) {
    const worker = held();
    let workerCalls = 0;
    let tracePath = "";
    const env: Record<string, string> = {};
    try {
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (userTexts(body).some((value) => value.includes("RUN_WORKER"))) {
            workerCalls += 1;
            await worker.promise;
            return text("worker_done", "RUN_WORKER_DONE");
          }
          return text("scribe_done", "RUN_SCRIBE_DONE");
        }
        if (!body.includes('"main_worker"')) {
          return toolCall("main_worker", "subagent", { request: { action: "message", agent: "worker", message: "RUN_WORKER wait for me" } });
        }
        if (!body.includes('"main_scribe"')) {
          return toolCall("main_scribe", "subagent", { request: { action: "message", agent: "scribe", message: "RUN_SCRIBE note it" } });
        }
        return text("main_done", "RUN_MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER start the team");
        await session.waitForText("RUN_MAIN_DONE", 30_000);
        await session.waitForComposer(15_000);
        await until("the worker's turn", () => workerCalls >= 1);
        await run(session, () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : ""));
      }, (home) => {
        tracePath = join(home, "fx-trace.log");
        env.FX_TRACE_LOG = tracePath;
      }, false, env);
    } finally {
      worker.release();
    }
  }

  // `key` sent `count` times in one write, as a held key repeats it: fx reads
  // them one after the other with nothing between.
  const held_key = (key: string, count: number) => Array.from({ length: count }, () => key).join(" ");

  // How many times the trace log shows `event`.
  const eventCount = (trace: string, event: string) => trace.split("\n").filter((line) => line.includes(`event=${event} `)).length;

  // The previewed worker is mid-turn, and its "Working (Ns)" line blinks its
  // bullet and counts seconds, so two captures never match with it in.
  const withoutThinkingTimer = (pane: string) => pane.replace(/^[ •]*(Working|Thinking) \(\d+s\)$/gm, "$1");

  // The pane once it has held still for 300 ms, so every key sent before is
  // handled.
  async function paneAtRest(session: TmuxSession, ms = 15_000): Promise<string> {
    const deadline = Date.now() + ms;
    let last = await session.capturePane();
    let previous = last;
    while (Date.now() < deadline) {
      await Bun.sleep(300);
      const now = await session.capturePane();
      if (withoutThinkingTimer(now) === withoutThinkingTimer(last)) return now;
      previous = last;
      last = now;
    }
    const before = previous.split("\n");
    const changed = last.split("\n").map((line, index) => (line === before[index] ? "" : `\n  - ${before[index]}\n  + ${line}`)).join("");
    throw new Error(`the pane never held still; the last two captures differ in:${changed}\n${last}`);
  }

  // Opens the list and types a search that only `worker` matches, so the list
  // shows it, working, as the only row.
  async function searchForWorker(session: TmuxSession) {
    await session.sendKeys("C-x");
    await session.waitForText(LIST_HINT, 10_000);
    await session.sendLiteral("wor");
    const found = await session.waitForPane((pane) => pane.includes("Agents 1") && composerContains(pane, "wor")
      && subagentRow("worker", "working").test(pane), 10_000);
    expect(found).toContain("esc clear");
    expect(found).not.toContain("delete close");
  }

  test(
    "a held Backspace that empties the agent list's search goes on to nothing: no close is armed, and the highlighted agent stays open and working",
    async () => {
      await withWorkerAndScribe(async (session, trace) => {
        await searchForWorker(session);
        // Three presses empty the search and four more follow, as a held key
        // repeats, with no other key between.
        await session.sendKeys(held_key("BSpace", 7));
        // fx logs each press it leaves alone; before this change nothing did,
        // and the fourth press armed the close instead.
        await until("the held Backspace to be handled", () =>
          eventCount(trace(), "agents_menu_close_ignored") >= 4 || trace().includes("agents_menu_close_armed"));
        const after = await paneAtRest(session);
        expect(composerContains(after, "wor")).toBe(false);
        expect(after).toContain("Agents 3");
        expectRowOrder(after, mainRow(), subagentRow("worker", "working"), subagentRow("scribe", "idle"));
        // Nothing is armed: the hint offers the close again, not its warning.
        expect(after).not.toContain("press delete again");
        expect(after).toContain("delete close");
        const log = trace();
        expect(log).not.toContain("agents_menu_close_armed");
        expect(log).not.toContain("subagent_closed");
        expect(eventCount(log, "agents_menu_close_ignored")).toBe(4);
      });
    },
    TIMEOUT,
  );

  test(
    "after a Backspace run emptied the agent list's search, another key ends it, and two Backspaces on the next row arm and close it",
    async () => {
      await withWorkerAndScribe(async (session, trace) => {
        await searchForWorker(session);
        await session.sendKeys(held_key("BSpace", 3));
        await paneAtRest(session);
        // Down moves to scribe, a key other than Backspace: the run is over.
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "scribe");
        await session.sendKeys(held_key("BSpace", 2));
        const closed = await session.waitForPane((pane) => !subagentRow("scribe").test(pane) && pane.includes("esc back"), 15_000);
        expectRowOrder(closed, mainRow(), subagentRow("worker", "working"));
        const log = trace();
        expect(eventCount(log, "agents_menu_close_armed")).toBe(1);
        expect(log).toContain("subagent_closed");
        expect(log).not.toContain("agents_menu_close_ignored");
      });
    },
    TIMEOUT,
  );

  test(
    "on a list nothing was searched in, Backspace pressed twice in a row arms and closes the highlighted subagent, as it always has",
    async () => {
      await withWorkerAndScribe(async (session, trace) => {
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "worker");
        await session.sendKeys(held_key("BSpace", 2));
        const closed = await session.waitForPane((pane) => !subagentRow("worker").test(pane) && pane.includes("esc back"), 15_000);
        expectRowOrder(closed, mainRow(), subagentRow("scribe", "idle"));
        const log = trace();
        expect(eventCount(log, "agents_menu_close_armed")).toBe(1);
        expect(log).toContain("subagent_closed");
        expect(log).not.toContain("agents_menu_close_ignored");
      });
    },
    TIMEOUT,
  );

  test(
    "forward Delete after a Backspace run emptied the agent list's search arms and closes as it does on any list, since it is another key",
    async () => {
      await withWorkerAndScribe(async (session, trace) => {
        await searchForWorker(session);
        await session.sendKeys(held_key("BSpace", 3));
        await paneAtRest(session);
        await session.sendKeys("DC");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("DC");
        const closed = await session.waitForPane((pane) => !subagentRow("worker").test(pane) && pane.includes("esc back"), 15_000);
        expectRowOrder(closed, mainRow(), subagentRow("scribe", "idle"));
        const log = trace();
        expect(eventCount(log, "agents_menu_close_armed")).toBe(1);
        expect(log).toContain("subagent_closed");
        expect(log).not.toContain("agents_menu_close_ignored");
      });
    },
    TIMEOUT,
  );

  test(
    "a held forward Delete that empties the agent list's search from its start goes on to nothing either, and another key ends the run",
    async () => {
      await withWorkerAndScribe(async (session, trace) => {
        await searchForWorker(session);
        // Left puts the cursor at the start of the search, where Delete takes
        // the text away letter by letter: three presses empty it, four more
        // follow.
        await session.sendKeys(held_key("Left", 3));
        await session.sendKeys(held_key("DC", 7));
        await until("the held Delete to be handled", () =>
          eventCount(trace(), "agents_menu_close_ignored") >= 4 || trace().includes("agents_menu_close_armed"));
        const after = await paneAtRest(session);
        expect(composerContains(after, "wor")).toBe(false);
        expect(after).toContain("Agents 3");
        expectRowOrder(after, mainRow(), subagentRow("worker", "working"), subagentRow("scribe", "idle"));
        expect(after).not.toContain("press delete again");
        expect(after).toContain("delete close");
        const log = trace();
        expect(log).not.toContain("agents_menu_close_armed");
        expect(log).not.toContain("subagent_closed");
        expect(eventCount(log, "agents_menu_close_ignored")).toBe(4);

        // Down is another key, so Delete twice closes scribe.
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "scribe");
        await session.sendKeys(held_key("DC", 2));
        const closed = await session.waitForPane((pane) => !subagentRow("scribe").test(pane) && pane.includes("esc back"), 15_000);
        expectRowOrder(closed, mainRow(), subagentRow("worker", "working"));
      });
    },
    TIMEOUT,
  );

  test(
    "a search that matches a subagent only by what it is for, cleared by a held Backspace and then some, closes nothing: the agent stays open and working",
    async () => {
      const auditor = held();
      const auditorTitle = held();
      let childCalls = 0;
      let tracePath = "";
      const env: Record<string, string> = {};
      const trace = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await auditor.promise;
            return text("child_answer", "PURPOSE_CHILD_DONE");
          }
          if (!body.includes('"main_sub"')) {
            return toolCall("main_sub", "subagent", {
              request: {
                action: "message",
                agent: "auditor",
                message: "Review src/parser.zig for bugs",
                instructions: "You audit the zebra crossing logic.\nKeep each note short.",
              },
            });
          }
          return text("main_wait", "PURPOSE_MAIN_WAITING");
        }, async (session) => {
          await session.sendText("SWITCH_USER plan it");
          await session.waitForReplyAndTurnEnd("PURPOSE_MAIN_WAITING", 30_000);
          await until("the auditor's turn", () => childCalls >= 1);
          await session.waitForPane((pane) => pane.includes("Waiting on 1 subagent"), 15_000);
          await session.waitForComposer(15_000);
          await session.sendKeys("Down");

          // The title model has not answered, so the row says what the
          // auditor is for, and only that text holds "zebra".
          const untitled = await session.waitForPane((pane) => pane.includes(LIST_HINT)
            && /^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\. {2,}working/m.test(pane), 15_000);
          expect(untitled).toContain("Agents 2");
          await session.sendLiteral("zebra");
          const found = await session.waitForPane((pane) => composerContains(pane, "zebra") && pane.includes("Agents 1"), 10_000);
          expect(found).toMatch(/^ {2}\u2514 auditor {2,}You audit the zebra crossing logic\./m);

          // Five presses empty the search and four more follow, as a held key
          // repeats, with no other key between.
          await session.sendKeys(held_key("BSpace", 9));
          await until("the held Backspace to be handled", () =>
            eventCount(trace(), "agents_menu_close_ignored") >= 4 || trace().includes("agents_menu_close_armed"));
          const after = await paneAtRest(session);
          expect(composerContains(after, "zebra")).toBe(false);
          expect(after).toContain("Agents 2");
          expectRowOrder(after, mainRow(), subagentRow("auditor", "working"));
          await waitForSelectedRow(session, "auditor");
          // Nothing is armed: the hint offers the close again, not its warning.
          expect(after).not.toContain("press delete again");
          expect(after).toContain("delete close");
          const log = trace();
          expect(log).not.toContain("agents_menu_close_armed");
          expect(log).not.toContain("subagent_closed");
          expect(eventCount(log, "agents_menu_close_ignored")).toBe(4);

          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
          auditor.release();
          await session.waitForPane((pane) => !pane.includes("subagent working") && !pane.includes("Waiting on 1 subagent"), 30_000);
        }, (home) => {
          tracePath = join(home, "fx-trace.log");
          env.FX_TRACE_LOG = tracePath;
        }, false, env, {
          titleResponses: Array.from({ length: 8 }, () => async (body: string) => {
            if (!body.includes("src/parser.zig")) return fakeGatewayFinalText("Plan the parser work");
            await auditorTitle.promise;
            return fakeGatewayFinalText("Review the parser");
          }),
        });
      } finally {
        auditor.release();
        auditorTitle.release();
      }
    },
    TIMEOUT,
  );

  test(
    "after the user closes an idle subagent, main's next message to its name says the new one starts with no history",
    async () => {
      let noted = false;
      await withFx((body) => {
        if (!isMainRequest(body)) return text("child_answer", "NOTE_CHILD_DONE");
        if (latestUserText(body).includes("SWITCH_USER again")) {
          if (!body.includes('"main_again"')) {
            return toolCall("main_again", "subagent", { request: { action: "message", agent: "reviewer", message: "Look once more" } });
          }
          noted = toolResultText(body, "main_again").includes("The user closed the earlier reviewer, so this one starts with no history.");
          return text("main_again_done", "NOTE_MAIN_AGAIN");
        }
        if (body.includes("NOTE_CHILD_DONE")) return text("main_done", "NOTE_MAIN_DONE");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", { request: { action: "message", agent: "reviewer", message: "Review src/parser.zig" } });
        }
        return text("main_wait", "NOTE_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER review it");
        await session.waitForReplyAndTurnEnd("NOTE_MAIN_DONE", 30_000);
        await session.waitForComposer(15_000);
        await session.sendKeys("Down");
        await session.waitForText("esc back", 10_000);
        await session.sendKeys("Down");
        await session.waitForText("delete close", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("BSpace");
        await session.waitForPane((pane) => !subagentRow("reviewer").test(pane) && pane.includes("esc back"), 15_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        await session.sendText("SWITCH_USER again");
        await session.waitForText("NOTE_MAIN_AGAIN", 30_000);
      });
      expect(noted).toBe(true);
    },
    TIMEOUT,
  );

  test(
    "closing the shown last row of the agent list shows the row above it, then the one above that, and the first Delete warns at once",
    async () => {
      let reviewerReported = false;
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          if (userTexts(body).some((value) => value.includes("MIDDLE_TEST"))) {
            await until("the reviewer's report", () => reviewerReported);
            return text("tester_done", "MIDDLE_TESTER_DONE");
          }
          return text("reviewer_done", "MIDDLE_REVIEWER_DONE");
        }
        reviewerReported ||= body.includes("MIDDLE_REVIEWER_DONE");
        if (!body.includes('"main_r"')) {
          return toolCall("main_r", "subagent", { request: { action: "message", agent: "reviewer", message: "MIDDLE_REVIEW" } });
        }
        if (!body.includes('"main_t"')) {
          return toolCall("main_t", "subagent", { request: { action: "message", agent: "tester", message: "MIDDLE_TEST" } });
        }
        return body.includes("MIDDLE_TESTER_DONE")
          ? text("main_done", "MIDDLE_MAIN_DONE")
          : text("main_wait", "MIDDLE_MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER start them");
        await session.waitForText("MIDDLE_MAIN_DONE", 30_000);
        await session.waitForPane((pane) => !pane.includes("subagent working"), 30_000);
        // Responses finish reviewer, tester, main: tester has the newer reply,
        // so the rows are main, tester, reviewer. Both subagents are idle, so
        // nothing on screen animates.
        await session.sendKeys("Down");
        await session.waitForText(LIST_HINT, 10_000);
        expectRowOrder(await session.capturePane(), mainRow(), subagentRow("tester"), subagentRow("reviewer"));
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "tester");
        await session.sendKeys("Down");
        await waitForSelectedRow(session, "reviewer");
        await session.waitForPane((pane) => pane.includes("\u2503 MIDDLE_REVIEW") && pane.includes("enter switch     delete close     esc back"), 10_000);
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this subagent", 10_000);
        // Any other key keeps it, and its warning goes at once.
        await session.sendKeys("Tab");
        await session.waitForText("enter switch     delete close     esc back", 10_000);
        // Kitty-encoded Backspace also preserves the two-press confirmation.
        await session.sendLiteral("\x1b[127u");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendLiteral("\x1b[127;1u");
        // Reviewer, the agent shown, closes, and the row above it, tester,
        // takes its place on screen and in the highlight, not main.
        await session.waitForPane((pane) => !subagentRow("reviewer").test(pane) && pane.includes("esc back"), 15_000);
        await waitForSelectedRow(session, "tester");
        const above = await session.waitForPane((pane) => pane.includes("\u2503 MIDDLE_TEST") && pane.includes("delete close"), 10_000);
        expect(above).toMatch(subagentRow("tester"));
        // Closing tester then shows main, the row above it.
        await session.sendKeys("BSpace");
        await session.waitForText("press delete again to close this subagent", 10_000);
        await session.sendKeys("BSpace");
        const closed = await session.waitForPane((pane) => !subagentRow("tester").test(pane) && pane.includes("esc back"), 15_000);
        expect(closed).toContain("\u2191\u2193 preview     enter switch     esc back");
        await waitForSelectedRow(session, "main");
        expect(closed).not.toContain("delete close");
        expect(await session.captureFullScrollback()).not.toContain("for good");
        await session.sendKeys("Enter");
        const kept = await session.waitForPane((pane) => !pane.includes("esc back"), 10_000);
        expect(kept).toContain("MIDDLE_MAIN_DONE");
        // Main is the only agent left, so the footer names none.
        expect(kept).not.toContain("main \u2193");
      });
    },
    TIMEOUT,
  );

  test(
    "closing a subagent with its own subagent from the agent list shows the row above the whole branch",
    async () => {
      const gates = { first: held(), helper: held() };
      const asked = { first: false, helper: false };
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            const users = userTexts(body);
            if (users.some((value) => value.includes("BRANCH_HELPER_TASK"))) {
              asked.helper = true;
              await gates.helper.promise;
              return text("helper_done", "BRANCH_HELPER_DONE");
            }
            if (users.some((value) => value.includes("BRANCH_FIRST_TASK"))) {
              asked.first = true;
              await gates.first.promise;
              return text("first_done", "BRANCH_FIRST_DONE");
            }
            if (!body.includes('"lead_sub"')) {
              return toolCall("lead_sub", "subagent", { request: { action: "message", agent: "helper", message: "BRANCH_HELPER_TASK" } });
            }
            return text("lead_started", "BRANCH_LEAD_STARTED");
          }
          if (!body.includes('"main_first"')) {
            return toolCall("main_first", "subagent", { request: { action: "message", agent: "first", message: "BRANCH_FIRST_TASK", report: "never" } });
          }
          if (!body.includes('"main_lead"')) {
            return toolCall("main_lead", "subagent", { request: { action: "message", agent: "lead", message: "BRANCH_LEAD_TASK", report: "never" } });
          }
          return text("main_idle", "BRANCH_MAIN_IDLE");
        }, async (session) => {
          await session.sendText("SWITCH_USER start them");
          await session.waitForReplyAndTurnEnd("BRANCH_MAIN_IDLE", 30_000);
          await until("first's and the helper's requests", () => asked.first && asked.helper);
          // First works, so its row is above lead's, and lead's helper sits
          // under lead.
          await session.sendKeys("Down");
          await session.waitForPane((pane) => /[\u251c\u2514] helper /.test(pane) && subagentRow("first", "working").test(pane), 15_000);
          expect(agentRows(await session.capturePaneEscapes()).map((row) => row.name)).toEqual(["main", "first", "lead", "helper"]);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);

          // With lead on screen, the list opens on its row. Closing it takes
          // its helper too, and first, the row above the branch, takes its
          // place on screen and in the highlight.
          await showAgent(session, "lead");
          await session.sendKeys("C-x");
          await waitForSelectedRow(session, "lead");
          await session.sendKeys("BSpace");
          await session.waitForText("press delete again to close this subagent", 10_000);
          await session.sendKeys("BSpace");
          await session.waitForPane((pane) => !subagentRow("lead").test(pane) && !/[\u251c\u2514] helper /.test(pane) && pane.includes(LIST_HINT), 15_000);
          await waitForSelectedRow(session, "first");
          await session.waitForPane((pane) => pane.includes("\u2503 BRANCH_FIRST_TASK") && pane.includes(LIST_HINT), 10_000);
          expect(agentRows(await session.capturePaneEscapes()).map((row) => row.name)).toEqual(["main", "first"]);

          // The list opened on lead, which is gone, so Esc keeps first.
          await session.sendKeys("Escape");
          const kept = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("first \u2193"), 10_000);
          expect(kept).toContain("\u2503 BRANCH_FIRST_TASK");
        });
      } finally {
        gates.first.release();
        gates.helper.release();
      }
    },
    TIMEOUT,
  );

  test(
    "main closing the shown subagent shows the row above it, and a paste closes the list into the shown agent's composer",
    async () => {
      const closeNow = held();
      let mainCalls = 0;
      // The subagent main closes: the list's last row, which the test shows.
      let target = "";
      await withFx(async (body) => {
        if (!isMainRequest(body)) return text("child_done", "EDGE_CHILD_DONE");
        mainCalls += 1;
        if (mainCalls === 1) {
          return toolCall("main_r", "subagent", { request: { action: "message", agent: "reviewer", message: "EDGE_REVIEW_TASK", report: "never" } });
        }
        if (mainCalls === 2) {
          return toolCall("main_t", "subagent", { request: { action: "message", agent: "tester", message: "EDGE_TEST_TASK", report: "never" } });
        }
        if (mainCalls === 3) {
          // Main's turn waits here, with the list open on tester's row.
          await closeNow.promise;
          return toolCall("main_close", "subagent", { request: { action: "close", agent: target } });
        }
        return text("main_done", "EDGE_CLOSE_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER start them, then close tester");
        await until("main's turn that closes tester", () => mainCalls >= 3);
        await session.waitForPane((pane) => pane.includes("Started tester"), 15_000);
        // fx saved tester before it drew "Started tester", so Ctrl+X opens the
        // list now.
        await openAgentList(session);
        const rows = agentRows(await session.capturePaneEscapes()).map((row) => row.name);
        expect([...rows].sort()).toEqual(["main", "reviewer", "tester"]);
        target = rows.at(-1)!;
        const above = rows.at(-2)!;
        const task = (name: string) => (name === "tester" ? "EDGE_TEST_TASK" : "EDGE_REVIEW_TASK");
        for (let step = 0; step < rows.length - 1; step += 1) await session.sendKeys("Down");
        await waitForSelectedRow(session, target);
        await session.waitForPane((pane) => pane.includes(`\u2503 ${task(target)}`) && pane.includes(LIST_HINT), 10_000);
        closeNow.release();
        // The shown subagent's row goes, and the row above it takes its place
        // on screen and in the highlight, not main; the list stays.
        await session.waitForPane((pane) => !subagentRow(target).test(pane) && pane.includes(LIST_HINT), 30_000);
        await waitForSelectedRow(session, above);
        await session.waitForPane((pane) => pane.includes(`\u2503 ${task(above)}`) && pane.includes(LIST_HINT), 10_000);

        // A paste closes the list, keeps that subagent on screen, and lands in
        // its composer.
        await session.pasteText("EDGE_PASTED");
        const pasted = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("\u2503 EDGE_PASTED"), 10_000);
        expect(pasted).toContain(`${above} \u00b7 done \u00b7 ctrl+x`);
        expect(pasted).toContain(`\u2503 ${task(above)}`);
        expect(pasted).not.toContain("main \u00b7 ctrl+x");
        await showAgent(session, "main");
        await session.waitForText("EDGE_CLOSE_DONE", 30_000);
        expect(await session.capturePane()).not.toContain("\u2503 EDGE_PASTED");
      });
    },
    TIMEOUT,
  );

  test(
    "main closing the shown subagent closes the help a /help shortcut opened there, and main's draft comes back without it",
    async () => {
      const closeNow = held();
      let mainCalls = 0;
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) return text("help_child_done", "HELP_CLOSE_CHILD_DONE");
            mainCalls += 1;
            if (mainCalls === 1) {
              return toolCall("help_main_t", "subagent", { request: { action: "message", agent: "tester", message: "HELP_CLOSE_TASK", report: "never" } });
            }
            if (mainCalls === 2) {
              // Main's turn waits here, with help open on tester's screen.
              await closeNow.promise;
              return toolCall("help_main_close", "subagent", { request: { action: "close", agent: "tester" } });
            }
            return text("help_main_done", "HELP_CLOSE_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER start tester, then close it");
            await until("main's turn that closes tester", () => mainCalls >= 2);
            await waitForSent(session, "tester");
            await session.sendLiteral("HELP_CLOSE_MAIN_DRAFT");
            await session.waitForPane((pane) => composerContains(pane, "HELP_CLOSE_MAIN_DRAFT"), 10_000);
            await showAgent(session, "tester");
            await session.waitForPane((pane) => pane.includes("\u2503 HELP_CLOSE_TASK"), 10_000);
            // The key bound to /help opens help over tester's draft, and the
            // person types a query.
            await session.sendLiteral("HELP_CLOSE_CHILD_DRAFT");
            await session.waitForPane((pane) => composerContains(pane, "HELP_CLOSE_CHILD_DRAFT"), 10_000);
            await session.sendKeys("F8");
            await session.waitForPane((pane) => /Commands \d+/.test(pane) && !composerContains(pane, "HELP_CLOSE_CHILD_DRAFT"), 10_000);
            await session.sendLiteral("mo");
            await session.waitForPane((pane) => /^┃ mo *$/m.test(pane), 10_000);
            // No key: main's close puts main back on screen, with its own
            // draft and no help searching it.
            closeNow.release();
            const back = await session.waitForPane(
              (pane) => pane.includes("HELP_CLOSE_MAIN_DONE") && composerContains(pane, "HELP_CLOSE_MAIN_DRAFT"),
              30_000,
            );
            expect(back).not.toMatch(/Commands \d+/);
            expect(back).not.toContain("HELP_CLOSE_CHILD_DRAFT");
          },
          (home) => {
            writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", shortcuts: { F8: "/help" } }));
          },
        );
      } finally {
        closeNow.release();
      }
    },
    TIMEOUT,
  );

  test(
    "main closing the shown subagent closes the /status panel a shortcut opened there, and main's composer comes back with its draft",
    async () => {
      const closeNow = held();
      let mainCalls = 0;
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) return text("panel_child_done", "PANEL_CLOSE_CHILD_DONE");
            mainCalls += 1;
            if (mainCalls === 1) {
              return toolCall("panel_main_t", "subagent", { request: { action: "message", agent: "tester", message: "PANEL_CLOSE_TASK", report: "never" } });
            }
            if (mainCalls === 2) {
              // Main's turn waits here, with /status open on tester's screen.
              await closeNow.promise;
              return toolCall("panel_main_close", "subagent", { request: { action: "close", agent: "tester" } });
            }
            return text("panel_main_done", "PANEL_CLOSE_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER start tester, then close it");
            await until("main's turn that closes tester", () => mainCalls >= 2);
            await waitForSent(session, "tester");
            await session.sendLiteral("PANEL_CLOSE_MAIN_DRAFT");
            await session.waitForPane((pane) => composerContains(pane, "PANEL_CLOSE_MAIN_DRAFT"), 10_000);
            await showAgent(session, "tester");
            await session.waitForPane((pane) => pane.includes("\u2503 PANEL_CLOSE_TASK"), 10_000);
            // The key bound to /status opens its panel in place of tester's
            // composer, whose draft waits under it.
            await session.sendLiteral("PANEL_CLOSE_CHILD_DRAFT");
            await session.waitForPane((pane) => composerContains(pane, "PANEL_CLOSE_CHILD_DRAFT"), 10_000);
            await session.sendKeys("F8");
            await session.waitForPane((pane) => showsStatusPanel(pane.split("\n")) && !composerContains(pane, "PANEL_CLOSE_CHILD_DRAFT"), 10_000);
            // No key: main's close puts main back on screen, with its own
            // composer and draft, and no panel of tester's over them.
            closeNow.release();
            const back = await session.waitForPane(
              (pane) => pane.includes("PANEL_CLOSE_MAIN_DONE") && composerContains(pane, "PANEL_CLOSE_MAIN_DRAFT"),
              30_000,
            );
            expect(showsStatusPanel(back.split("\n"))).toBe(false);
            expect(back).not.toContain("PANEL_CLOSE_CHILD_DRAFT");
          },
          (home) => {
            writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", shortcuts: { F8: "/status" } }));
          },
        );
      } finally {
        closeNow.release();
      }
    },
    TIMEOUT,
  );

  test(
    "a subagent call's row names its subagent while main writes it, and main's status and wait name the subagents they concern",
    async () => {
      const nameSent = held();
      const children = { reviewer: held(), builder: held() };
      const encoder = new TextEncoder();
      // Main's first call streams up to the subagent's name, then holds the
      // rest until the test has seen the row.
      const streamedCall = (id: string, input: object) => new Response(new ReadableStream<Uint8Array>({
        async start(controller) {
          const send = (event: object) => controller.enqueue(encoder.encode(`data: ${JSON.stringify(event)}\n\n`));
          const json = JSON.stringify(input);
          const cut = json.indexOf('"message":"');
          send({ type: "tool-input-start", id, toolName: "subagent" });
          send({ type: "tool-input-delta", id, delta: json.slice(0, cut) });
          await nameSent.promise;
          send({ type: "tool-input-delta", id, delta: json.slice(cut) });
          send({ type: "tool-input-end", id });
          send({ type: "tool-call", toolCallId: id, toolName: "subagent", input });
          send({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } });
          controller.enqueue(encoder.encode("data: [DONE]\n\n"));
          controller.close();
        },
      }), { headers: { "content-type": "text/event-stream" } });
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            const who = body.includes("NAMES_REVIEW") ? "reviewer" : "builder";
            await children[who].promise;
            return text(`names_${who}`, `NAMES_${who.toUpperCase()}_DONE`);
          }
          if (!body.includes('"names_r"')) {
            return streamedCall("names_r", { request: { action: "message", agent: "reviewer", message: "NAMES_REVIEW the parser", report: "never" } });
          }
          if (!body.includes('"names_b"')) {
            return toolCall("names_b", "subagent", { request: { action: "message", agent: "builder", message: "NAMES_BUILD the binary", report: "never" } });
          }
          if (!body.includes('"names_s"')) return toolCall("names_s", "subagent", { request: { action: "status" } });
          if (!body.includes('"names_w"')) return toolCall("names_w", "subagent", { request: { action: "wait" } });
          return text("names_main", "NAMES_MAIN_DONE");
        }, async (session) => {
          await session.sendText("SWITCH_USER start the reviewer and the builder");
          // The name has arrived and the rest of the call has not.
          const pending = await session.waitForText("Preparing a request for reviewer", 15_000);
          expect(pending).not.toContain("Starting reviewer");
          expect(pending).not.toContain("Started reviewer");
          nameSent.release();
          await session.waitForText("Started reviewer", 15_000);
          // Both are working when main checks on them and then waits.
          await session.waitForText("Checked reviewer, builder", 15_000);
          await session.waitForText("Waiting for reviewer, builder", 15_000);
          children.reviewer.release();
          children.builder.release();
          const done = await session.waitForPane((pane) => pane.includes("Waited for reviewer, builder"), 30_000);
          expect(done).not.toContain("Waiting for subagents");
          expect(await session.captureFullScrollback()).not.toContain("Checked subagents");
        });
      } finally {
        nameSent.release();
        children.reviewer.release();
        children.builder.release();
      }
    },
    TIMEOUT,
  );

  test(
    "main's close removes an idle subagent from the agent list, and its row says closed",
    async () => {
      let mainCalls = 0;
      await withFx(async (body) => {
        if (!isMainRequest(body)) return text("child_answer", "MAIN_CLOSE_TESTS_PASS");
        mainCalls += 1;
        if (mainCalls === 1) return toolCall("main_sub", "subagent", { request: { action: "message", agent: "tester", message: "Run the auth tests" } });
        if (body.includes("Closed tester.")) return text("main_done", "MAIN_CLOSE_DONE");
        if (body.includes("MAIN_CLOSE_TESTS_PASS")) return toolCall("main_close", "subagent", { request: { action: "close", agent: "tester" } });
        return text("main_wait", "MAIN_CLOSE_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER run them");
        const pane = await session.waitForReplyAndTurnEnd("MAIN_CLOSE_DONE", 60_000);
        // The close is its group's only row, so it is the group's header.
        expect(pane).toContain("\u25cf Closed tester");
        // Main alone again: no agent indicator, and ↓ opens no list, which
        // would take the next key; the composer shows it instead.
        await session.waitForPane((value) => !value.includes("main \u2193"), 10_000);
        await session.sendKeys("Down");
        await session.sendLiteral("z");
        const typed = await session.waitForPane((pane) => composerContains(pane, "z"), 10_000);
        expect(typed).not.toContain("esc back");
      });
    },
    TIMEOUT,
  );

  test(
    "a subagent fx stops for repeated invalid shell calls reports to main that it failed, and why",
    async () => {
      const env: Record<string, string> = {};
      let tracePath = "";
      let report = "";
      let laneSteps = 0;
      // The same invalid call each step: fx validates it, runs nothing, and
      // stops the subagent's tool loop after the second identical failure.
      const invalidShell = (id: string) => toolCall(id, "shell", {
        request: { command: "printf unexpected > must-not-run.txt", tty: true, shell: { kind: "executable", path: "/bin/bash" } },
        yield_time_ms: "1000",
      });
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          laneSteps += 1;
          if (laneSteps > 2) return text("lane4_extra", "LANE4_ASKED_AGAIN");
          return invalidShell(`lane4_bad_${laneSteps}`);
        }
        if (latestUserText(body).includes('"child_id"')) {
          report = latestUserText(body);
          return text("main_report", "MAIN_SAW_REPORT");
        }
        if (!body.includes('"main_lane4"')) {
          return toolCall("main_lane4", "subagent", { request: { action: "message", agent: "lane4", message: "LANE4_TASK run the bench" } });
        }
        return text("main_waiting", "MAIN_WAITING");
      }, async (session) => {
        await session.sendText("SWITCH_USER start lane4");
        await session.waitForText("MAIN_SAW_REPORT", 60_000);
        await session.waitForComposer(30_000);
        expect(traceHas(tracePath, "terminal_validation_retry")).toBe(true);
        // The subagent asked the model only for its two invalid calls.
        expect(laneSteps).toBe(2);
        const screen = await session.captureFullScrollback();
        expect(screen).toContain("lane4 failed");
        expect(screen).not.toContain("lane4 finished");
        // Main's model hears that lane4 failed and why, so it can recover
        // or tell the user.
        const fields = parseToolResultJson(report.slice(report.indexOf("{")));
        expect(fields.outcome).toBe("failed");
        expect(fields.output).toContain("Repeated shell validation failures stopped the tool loop.");
        // lane4's own screen still says why it stopped.
        await showAgent(session, "lane4");
        await session.waitForText("Repeated shell validation failures stopped the tool loop.", 10_000);
      }, (home) => {
        tracePath = join(home, "fx-trace.log");
        env.FX_TRACE_LOG = tracePath;
      }, false, env);
    },
    TIMEOUT,
  );

  // Three subagents main starts together, which end three ways: `broken`
  // fails its turn, `cut` works until the user stops it, and `fine` completes.
  // Main's later messages to `broken` and `cut` carry ENDED_AGAIN, and a
  // message the user types to `fine` carries ENDED_TYPED; both of those the
  // test decides: `again` holds main's, `typed` fails the user's. `run` starts
  // once `broken` and `fine` have ended and `cut` still works.
  async function withEndedSubagents(
    run: (session: TmuxSession, context: Run, gates: { cut: ReturnType<typeof held>; again: ReturnType<typeof held>; againSteps: () => number }, reports: () => ReportSeen[], trace: () => string) => Promise<void>,
    options: { trace?: boolean; earlyReport?: boolean } = {},
  ) {
    let againSteps = 0;
    let unexpectedMainReplies = 0;
    const gates = { cut: held(), again: held(), againSteps: () => againSteps };
    const fifoDir = options.earlyReport ? mkdtempSync(join(tmpdir(), "fx-fifo-early-")) : "";
    const fifoPath = fifoDir ? join(fifoDir, "hold.fifo") : "";
    const fineGatewayDone = held();
    // With `trace`, fx writes its trace log, which `run` reads as its last argument.
    let tracePath = "";
    const env: Record<string, string> = {};
    const trace = () => (tracePath && existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
    // The reports main has been told of, by the work they end.
    const reported = new Map<string, ReportSeen>();
    const steps = { broken: 0, typed: 0 };
    // Two identical invalid calls make fx stop the tool loop: the turn fails.
    const invalidShell = (id: string) => toolCall(id, "shell", {
      request: { command: "printf unexpected > must-not-run.txt", tty: true, shell: { kind: "executable", path: "/bin/bash" } },
      yield_time_ms: "1000",
    });
    try {
      if (fifoPath) expect(Bun.spawnSync(["mkfifo", fifoPath]).exitCode).toBe(0);
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          const latest = latestUserText(body);
          if (latest.includes("ENDED_AGAIN")) {
            await gates.again.promise;
            return text("again_done", "ENDED_AGAIN_DONE");
          }
          if (latest.includes("ENDED_TYPED")) {
            steps.typed += 1;
            return steps.typed <= 2 ? invalidShell(`ended_typed_${steps.typed}`) : text("typed_extra", "ENDED_TYPED_ASKED_AGAIN");
          }
          const users = userTexts(body);
          if (users.some((value) => value.includes("ENDED_BROKEN"))) {
            steps.broken += 1;
            return steps.broken <= 2 ? invalidShell(`ended_broken_${steps.broken}`) : text("broken_extra", "ENDED_BROKEN_ASKED_AGAIN");
          }
          if (users.some((value) => value.includes("ENDED_CUT"))) {
            await gates.cut.promise;
            return text("cut_done", "ENDED_CUT_DONE");
          }
          fineGatewayDone.release();
          return text("fine_done", "ENDED_FINE_DONE");
        }
        for (const report of reportsIn(body)) reported.set(report.workId, report);
        if (body.includes('"ended_again_broken"') && !body.includes("ENDED_MAIN_AGAIN")) {
          return text("main_again", "ENDED_MAIN_AGAIN");
        }
        if (!body.includes('"ended_broken"')) {
          if (options.earlyReport) {
            return fakeGatewaySse([
              { type: "tool-call", toolCallId: "ended_broken", toolName: "subagent", input: { request: { action: "message", agent: "broken", message: "ENDED_BROKEN run the bench" } } },
              { type: "tool-call", toolCallId: "ended_cut", toolName: "subagent", input: { request: { action: "message", agent: "cut", message: "ENDED_CUT work slowly" } } },
              { type: "tool-call", toolCallId: "ended_fine", toolName: "subagent", input: { request: { action: "message", agent: "fine", message: "ENDED_FINE say hello" } } },
              { type: "tool-call", toolCallId: "ended_hold", toolName: "shell", input: { request: { action: "run", command: `cat ${fifoPath}` } } },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          return messageSteps([
            { id: "ended_broken", agent: "broken", message: "ENDED_BROKEN run the bench" },
            { id: "ended_cut", agent: "cut", message: "ENDED_CUT work slowly" },
            { id: "ended_fine", agent: "fine", message: "ENDED_FINE say hello" },
          ]);
        }
        // Main's second request (the tool-result turn after starting the three)
        // must still answer ENDED_MAIN_WAITING even if a child report already
        // joined at the boundary before it was sent; and report turns checked
        // before ENDED_AGAIN ensure a child's ENDED_AGAIN_DONE report never
        // re-triggers the again steps.
        if (!body.includes("ENDED_MAIN_WAITING")) return text("main_wait", "ENDED_MAIN_WAITING");
        if (latestUserText(body).includes('"child_id"')) return text(`main_saw_${reported.size}`, "ENDED_MAIN_SAW");
        if (latestUserText(body).includes("ENDED_AGAIN")) {
          againSteps += 1;
          return messageSteps([
            { id: "ended_again_broken", agent: "broken", message: "ENDED_AGAIN try once more" },
            { id: "ended_again_cut", agent: "cut", message: "ENDED_AGAIN start over" },
          ]);
        }
        // The prompt a fork test sends after the three ended, to fork before it.
        if (latestUserText(body).includes("SWITCH_USER fork before this")) return text("main_fork_point", "ENDED_MAIN_FORK_POINT");
        unexpectedMainReplies += 1;
        return text("main_unexpected", "ENDED_MAIN_UNEXPECTED");
      }, async (session, context) => {
        await session.sendText("SWITCH_USER start the team");
        if (options.earlyReport) {
          await fineGatewayDone.promise;
          // Wait until the host main loop has actually posted the report into
          // main's worker mailbox (not just queued it from the child thread)
          // before unblocking the FIFO-held shell call.
          await until("fine report posted to main", () => trace().includes("child_delivery_posted"));
          await writeFile(fifoPath, "go\n");
        }
        // Main's turn is over once the three are started; the reports of
        // `broken` and `fine` come after it.
        await session.waitForText("ENDED_MAIN_WAITING", 60_000);
        try {
          await until("two reports", () => reported.size >= 2, 60_000);
        } catch (error) {
          throw new Error(`${(error as Error).message}: main was told of ${JSON.stringify([...reported.values()])}`);
        }
        await session.waitForComposer(30_000);
        await run(session, context, gates, () => [...reported.values()], trace);
      }, (home) => {
        if (!options.trace && !options.earlyReport) return;
        tracePath = join(home, "fx-trace.log");
        env.FX_TRACE_LOG = tracePath;
        if (options.earlyReport) env.FX_TRACE_SCOPES = "host,input";
      }, false, env);
      expect(unexpectedMainReplies).toBe(0);
    } finally {
      gates.cut.release();
      gates.again.release();
      fineGatewayDone.release();
      if (fifoDir) rmSync(fifoDir, { recursive: true, force: true });
    }
  }

  // A subagent's report that main's request holds: who, the work it ends, and
  // how it ended. A report reaches main as a message of its own or inside the
  // update that ends the message before it, so the whole request is read, and
  // the last user message is not.
  type ReportSeen = { agent: string; workId: string; outcome: string };
  const reportsIn = (body: string): ReportSeen[] => {
    const found: ReportSeen[] = [];
    const walk = (value: unknown) => {
      if (typeof value === "string") {
        for (const match of value.matchAll(/\{"agent":"([^"]*)","child_id":"[^"]*","work_id":"([^"]*)"[\s\S]*?"outcome":"(\w+)"/g)) {
          found.push({ agent: match[1]!, workId: match[2]!, outcome: match[3]! });
        }
      } else if (Array.isArray(value)) value.forEach(walk);
      else if (value && typeof value === "object") Object.values(value).forEach(walk);
    };
    walk(JSON.parse(body));
    return found;
  };

  // Stops `cut`, which works, as the user does: Esc twice on its screen.
  async function stopCut(session: TmuxSession) {
    await showAgent(session, "cut");
    await session.waitForPane((pane) => pane.includes("ENDED_CUT") && pane.includes("cut \u2193"), 15_000);
    await session.sendKeys("Escape");
    await session.waitForText("esc again to interrupt", 10_000);
    await session.sendKeys("Escape");
    await session.waitForText("What can fx do differently?", 15_000);
  }

  test(
    "the agent list says failed on a subagent whose last turn failed and stopped on one the user stopped, and idle on one that completed",
    async () => {
      await withEndedSubagents(async (session, _context, _gates, reports) => {
        // `broken` failed and `fine` completed while `cut` still works.
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT)
          && subagentRow("broken", "failed").test(pane) && subagentRow("fine", "idle").test(pane) && subagentRow("cut", "working").test(pane), 15_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);

        await stopCut(session);
        await session.sendKeys("C-x");
        const ended = await session.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("cut", "stopped").test(pane), 10_000);
        expect(ended).toMatch(subagentRow("broken", "failed"));
        expect(ended).toMatch(subagentRow("fine", "idle"));
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        // The reports main got say the same: failed, cancelled by the user's stop, and completed.
        await until("the report of the stop", () => reports().some((report) => report.agent === "cut"), 30_000);
        const outcomeOf = (agent: string) => reports().find((report) => report.agent === agent)?.outcome;
        expect(outcomeOf("broken")).toBe("failed");
        expect(outcomeOf("cut")).toBe("cancelled");
        expect(outcomeOf("fine")).toBe("completed");
      });
    },
    TIMEOUT,
  );

  // The agent list's rows by name, top to bottom, as the screen shows them now.
  const rowNames = async (session: TmuxSession) => agentRows(await session.capturePaneEscapes()).map((row) => row.name);

  test(
    "a failed or stopped row that a search finds keeps its label when a held Backspace clears the search and goes on, and nothing closes",
    async () => {
      await withEndedSubagents(async (session, _context, _gates, _reports, trace) => {
        // `broken` failed, `fine` completed, and `cut` works. A search that
        // only `broken` matches leaves it as the one row, still `failed`.
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("cut", "working").test(pane)
          && subagentRow("broken", "failed").test(pane) && subagentRow("fine", "idle").test(pane), 10_000);
        // Rows that do not work sort by their latest reply, so which of `broken`
        // and `fine` comes first is not fixed. The list must come back in the
        // order it opened in, and the working row is above the two that ended.
        const openedOrder = await rowNames(session);
        expect(openedOrder.slice(0, 2)).toEqual(["main", "cut"]);
        await session.sendLiteral("bro");
        const found = await session.waitForPane((pane) => composerContains(pane, "bro") && pane.includes("Agents 1")
          && subagentRow("broken", "failed").test(pane), 10_000);
        expect(found).not.toContain("delete close");
        // Three presses empty the search and four more follow, as a held key
        // repeats, with no other key between.
        await session.sendKeys(held_key("BSpace", 7));
        await until("the held Backspace to be handled", () =>
          eventCount(trace(), "agents_menu_close_ignored") >= 4 || trace().includes("agents_menu_close_armed"));
        const failed = await paneAtRest(session);
        expect(composerContains(failed, "bro")).toBe(false);
        expect(failed).toContain("Agents 4");
        for (const [name, state] of [["cut", "working"], ["broken", "failed"], ["fine", "idle"]] as const) expect(failed).toMatch(subagentRow(name, state));
        expect(await rowNames(session)).toEqual(openedOrder);
        expect(failed).not.toContain("press delete again");
        expect(failed).toContain("delete close");
        expect(eventCount(trace(), "agents_menu_close_ignored")).toBe(4);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);

        // The same for a row the user stopped: `cut` is the one row its
        // search leaves, still `stopped`, and the presses past the end of
        // the search leave it alone.
        await stopCut(session);
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("cut", "stopped").test(pane)
          && subagentRow("broken", "failed").test(pane) && subagentRow("fine", "idle").test(pane), 10_000);
        const stoppedOrder = await rowNames(session);
        await session.sendLiteral("cut");
        const stopped = await session.waitForPane((pane) => composerContains(pane, "cut") && pane.includes("Agents 1")
          && subagentRow("cut", "stopped").test(pane), 10_000);
        expect(stopped).not.toContain("delete close");
        await session.sendKeys(held_key("BSpace", 7));
        await until("the second held Backspace to be handled", () =>
          eventCount(trace(), "agents_menu_close_ignored") >= 8 || trace().includes("agents_menu_close_armed"));
        const after = await paneAtRest(session);
        expect(composerContains(after, "cut")).toBe(false);
        expect(after).toContain("Agents 4");
        for (const [name, state] of [["broken", "failed"], ["fine", "idle"], ["cut", "stopped"]] as const) expect(after).toMatch(subagentRow(name, state));
        expect(await rowNames(session)).toEqual(stoppedOrder);
        expect(after).not.toContain("press delete again");
        expect(after).toContain("delete close");
        const log = trace();
        expect(log).not.toContain("agents_menu_close_armed");
        expect(log).not.toContain("subagent_closed");
        expect(eventCount(log, "agents_menu_close_ignored")).toBe(8);
      }, { trace: true });
    },
    TIMEOUT,
  );

  test(
    "the footer on a subagent's own screen says failed or stopped after such a turn, and done after one that completed",
    async () => {
      await withEndedSubagents(async (session) => {
        await stopCut(session);
        await session.waitForPane((pane) => pane.includes("cut \u00b7 stopped"), 10_000);
        await showAgent(session, "broken");
        await session.waitForPane((pane) => pane.includes("broken \u00b7 failed"), 10_000);
        await showAgent(session, "fine");
        await session.waitForPane((pane) => pane.includes("fine \u00b7 done"), 10_000);
      });
    },
    TIMEOUT,
  );

  test(
    "the footer on a subagent's own screen still says failed, stopped, or done when a subagent report joins before ENDED_MAIN_WAITING",
    async () => {
      await withEndedSubagents(async (session, context, gates) => {
        expect(context.requests.some((request) =>
          isMainRequest(request.body) &&
          !request.body.includes("ENDED_MAIN_WAITING") &&
          latestUserText(request.body).includes('"child_id"'))).toBe(true);
        expect(await session.capturePane()).toContain("ENDED_MAIN_WAITING");
        await stopCut(session);
        await session.waitForPane((pane) => pane.includes("cut \u00b7 stopped"), 10_000);
        await showAgent(session, "broken");
        await session.waitForPane((pane) => pane.includes("broken \u00b7 failed"), 10_000);
        await showAgent(session, "fine");
        await session.waitForPane((pane) => pane.includes("fine \u00b7 done"), 10_000);
        expect(gates.againSteps()).toBe(0);
      }, { earlyReport: true });
    },
    TIMEOUT,
  );

  test(
    "a subagent's next turn says working, and a later turn that completes clears its failed or stopped state",
    async () => {
      await withEndedSubagents(async (session, _context, gates, reports) => {
        await stopCut(session);
        // They start out as the last turn left them.
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT)
          && subagentRow("broken", "failed").test(pane) && subagentRow("cut", "stopped").test(pane), 15_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        // Main sends both of them a new message, which the test holds.
        await session.sendText("SWITCH_USER again ENDED_AGAIN");
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT)
          && subagentRow("broken", "working").test(pane) && subagentRow("cut", "working").test(pane), 30_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await showAgent(session, "broken");
        // The footer's name stands alone while its turn goes.
        const footer = await session.waitForPane((pane) => pane.includes("broken \u2193") || pane.includes("broken \u00b7 ctrl+x"), 10_000);
        expect(footer).not.toContain("broken \u00b7 failed");
        gates.again.release();
        await session.waitForPane((pane) => pane.includes("broken \u00b7 done"), 30_000);
        await session.sendKeys("C-x");
        const cleared = await session.waitForPane((pane) => pane.includes(LIST_HINT)
          && subagentRow("broken", "idle").test(pane) && subagentRow("cut", "idle").test(pane), 30_000);
        // No row keeps the end it had.
        for (const name of ["broken", "cut"]) {
          expect(cleared).not.toMatch(subagentRow(name, "failed"));
          expect(cleared).not.toMatch(subagentRow(name, "stopped"));
        }
        await until("both again reports reach main", () =>
          reports().filter((report) => report.outcome === "completed").length >= 3, 15_000);
        expect(gates.againSteps()).toBe(1);
      });
    },
    TIMEOUT,
  );

  test(
    "a turn the user types on a subagent's screen decides its row and footer, and the report to main says the same",
    async () => {
      await withEndedSubagents(async (session, _context, _gates, reports) => {
        // `fine` completed the work main sent. The user's turn fails.
        await showAgent(session, "fine");
        await session.waitForPane((pane) => pane.includes("fine \u00b7 done"), 10_000);
        await session.sendText("ENDED_TYPED ask once more");
        await session.waitForPane((pane) => pane.includes("fine \u00b7 failed"), 60_000);
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("fine", "failed").test(pane), 15_000);
        // The report that tells main names the same end, for the user's turn:
        // fine's first work, main's, completed.
        await until("the report of the user's turn", () => reports().filter((report) => report.agent === "fine").length >= 2, 60_000);
        const ofFine = reports().filter((report) => report.agent === "fine");
        expect(ofFine.map((report) => report.outcome).sort()).toEqual(["completed", "failed"]);
        await session.sendKeys("Escape");
      });
    },
    TIMEOUT,
  );

  test(
    "after a restart and a resume, a restored subagent says failed or stopped as it did, one cut short by fx quitting says stopped, and the footer on its screen too",
    async () => {
      await withEndedSubagents(async (session, { home, launch }) => {
        // `cut` still works as fx quits, so its work ends as one fx cut short.
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);

        const mains = sessionsHolding(home, "ENDED_MAIN_WAITING");
        expect(mains).toHaveLength(1);
        const resumed = await launch(`--resume ${mains[0]}`);
        await resumed.waitForComposer(15_000);
        await resumed.waitForPane((pane) => pane.includes("main \u2193"), 10_000);
        await resumed.sendKeys("Down");
        const list = await resumed.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("broken").test(pane)
          && subagentRow("cut").test(pane) && subagentRow("fine").test(pane), 15_000);
        expect(list).toMatch(subagentRow("broken", "failed"));
        expect(list).toMatch(subagentRow("cut", "stopped"));
        expect(list).toMatch(subagentRow("fine", "idle"));
        await resumed.sendKeys("Escape");
        await resumed.waitForPane((pane) => !pane.includes(LIST_HINT), 5_000);
        await showAgent(resumed, "broken");
        await resumed.waitForPane((pane) => pane.includes("broken \u00b7 failed"), 15_000);
        await showAgent(resumed, "cut");
        await resumed.waitForPane((pane) => pane.includes("cut \u00b7 stopped"), 15_000);
        await showAgent(resumed, "fine");
        await resumed.waitForPane((pane) => pane.includes("fine \u00b7 done"), 15_000);
      });
    },
    TIMEOUT,
  );

  test(
    "a /fork copies each subagent with how its last turn ended, so the fork's list says failed, stopped, and idle as the source's did",
    async () => {
      await withEndedSubagents(async (session) => {
        await stopCut(session);
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        // /fork lists only the user's prompts, not the reports' turns (D103),
        // so fork before a prompt sent after the three ended.
        await session.sendText("SWITCH_USER fork before this");
        await session.waitForPane((pane) => pane.includes("ENDED_MAIN_FORK_POINT") && turnSettled(pane), 30_000);
        await session.waitForComposer(15_000);
        await session.sendText("/fork");
        await session.waitForPane((pane) => pane.includes("enter fork"), 15_000);
        // Up from the row below the newest prompt to that prompt (D119).
        await session.sendKeys("Up");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("Bring 3 subagents into the fork?"), 15_000);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("session forked"), 30_000);
        // The fork puts the prompt it was made before back in the composer (D58).
        await session.waitForPane((pane) => /^┃ SWITCH_USER fork before this\s*$/m.test(pane), 30_000);
        await session.sendKeys("C-x");
        const list = await session.waitForPane((pane) => pane.includes(LIST_HINT) && subagentRow("broken").test(pane)
          && subagentRow("cut").test(pane) && subagentRow("fine").test(pane), 30_000);
        expect(list).toMatch(subagentRow("broken", "failed"));
        expect(list).toMatch(subagentRow("cut", "stopped"));
        expect(list).toMatch(subagentRow("fine", "idle"));
      });
    },
    TIMEOUT,
  );

  test(
    "a /fork subagent question ignores Ctrl+D, Tab, Ctrl+K, Ctrl+J, Shift+Enter, Alt+Enter, and typed text while Esc still forks",
    async () => {
      await withEndedSubagents(async (session) => {
        const toHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));
        await stopCut(session);
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_USER fork before this");
        await session.waitForPane((pane) => pane.includes("ENDED_MAIN_FORK_POINT") && turnSettled(pane), 30_000);
        await session.waitForComposer(15_000);
        await session.sendText("/fork");
        await session.waitForPane((pane) => pane.includes("enter fork"), 15_000);
        // Up from the row below the newest prompt to that prompt (D119).
        await session.sendKeys("Up");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("Bring 3 subagents into the fork?"), 15_000);

        const mark = traceText().length;
        await session.sendKeys("C-d");
        await session.sendKeys("Tab");
        await session.sendKeys("C-k");
        await session.sendKeys("C-j");
        await session.sendHexBytes(toHex("\x1b[13;2u"));
        await session.sendHexBytes(toHex("\x1b\r"));
        await session.sendLiteralText("z");
        await until(
          "fork question ignore traces",
          () => {
            const seen = traceText().slice(mark);
            return (
              seen.includes("fork question ignored key=ctrl_d reason=not_an_answer") &&
              seen.includes("fork question ignored key=tab reason=not_an_answer") &&
              seen.includes("fork question ignored key=ctrl_k reason=not_an_answer") &&
              seen.includes("fork question ignored key=ctrl_j reason=not_an_answer") &&
              seen.includes("fork question ignored key=text reason=not_an_answer") &&
              !seen.includes("ignored byte=") &&
              seen.includes("fork question ignored shortcut reason=not_an_answer")
            );
          },
          10_000,
        );
        expect(session.isAlive()).toBe(true);
        await session.waitForPane((pane) => pane.includes("Bring 3 subagents into the fork?"), 5_000);

        await session.sendKeys("Escape");
        await session.waitForPane((pane) => pane.includes("session forked"), 30_000);
        await session.waitForPane((pane) => /^┃ SWITCH_USER fork before this\s*$/m.test(pane), 30_000);
      });
    },
    TIMEOUT,
  );

  // A paste that stalled over /fork's question can end with an Esc byte in
  // its end marker's delivery. The paste's hold covers that Esc after the
  // escape timeout too, so it closes the question and forks nothing.
  test(
    "an Esc right after the late end marker of a paste that stalled over a /fork subagent question closes the question and forks nothing",
    async () => {
      await withEndedSubagents(async (session) => {
        const toHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));
        await stopCut(session);
        await showAgent(session, "main");
        await session.waitForComposer(15_000);
        await session.sendText("SWITCH_USER fork before this");
        await session.waitForPane((pane) => pane.includes("ENDED_MAIN_FORK_POINT") && turnSettled(pane), 30_000);
        await session.waitForComposer(15_000);
        await session.sendText("/fork");
        await session.waitForPane((pane) => pane.includes("enter fork"), 15_000);
        // Up from the row below the newest prompt to that prompt (D119).
        await session.sendKeys("Up");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("Bring 3 subagents into the fork?"), 15_000);

        const mark = traceText().length;
        await session.sendHexBytes(toHex("\x1b[200~part1"));
        await until("the paste stalls", () => traceText().slice(mark).includes("paste dropped bytes=5 reason=stalled"), 10_000);
        await session.sendHexBytes(toHex("tail1\x1b[201~\x1b"));
        await until(
          "the question closes under the paste's hold",
          () => traceText().slice(mark).includes("fork question closed reason=decision_paste_open"),
          10_000,
        );
        await until(
          "the drop ends with its end marker's delivery",
          () => traceText().slice(mark).includes("paste late input dropped bytes=5 reason=late_end_marker"),
          10_000,
        );
        const pane = await session.waitForPane((pane) => !pane.includes("Bring 3 subagents into the fork?"), 5_000);
        expect(pane).not.toContain("session forked");
        expect(session.isAlive()).toBe(true);
      });
    },
    TIMEOUT,
  );

  test(
    "main can still steer a working subagent after it has read 64 earlier messages",
    async () => {
      const env: Record<string, string> = { FX_PERMISSION_MODE: "full-access" };
      let lastResult = "";
      let laneRequests = 0;
      const laneStarted = held(), laneStep = held(), laneRead = held(), laneDone = held();
      const steers = Array.from({ length: 64 }, (_, i) => ({ id: `steer_${i + 1}`, agent: "lane", message: `STEER_${String(i + 1).padStart(3, "0")} note` }));
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            laneRequests += 1;
            if (laneRequests === 1) {
              // The lane's turn is running now, so steers go into it instead
              // of waiting for its next turn.
              laneStarted.release();
              await laneStep.promise;
              return toolCall("lane_t1", "shell", { action: "run", command: "true" });
            }
            // The lane reads every waiting message at this step.
            if (body.includes("STEER_064")) laneRead.release();
            await laneDone.promise;
            return text("lane_done", "LANE_DONE");
          }
          if (latestUserText(body).includes('"child_id"')) return text("main_report", "MAIN_SAW_REPORT");
          if (body.includes('"steer_last"')) {
            lastResult = toolResultText(body, "steer_last");
            laneDone.release();
            return text("main_done", "MAIN_DONE");
          }
          if (body.includes('"steer_64"')) {
            laneStep.release();
            await laneRead.promise;
            return toolCall("steer_last", "subagent", { request: { action: "message", agent: "lane", message: "STEER_LAST one more" } });
          }
          if (body.includes('"main_start"')) {
            await laneStarted.promise;
            return messageSteps(steers);
          }
          return toolCall("main_start", "subagent", { request: { action: "message", agent: "lane", message: "LANE_TASK keep working" } });
        }, async (session, { home, launch }) => {
          await session.sendText("SWITCH_USER steer the lane");
          await session.waitForText("MAIN_DONE", 120_000);
          console.log(`STEER_LAST_RESULT: ${lastResult}`);
          // None of the 64 was waiting any more, so the limit doesn't apply.
          expect(lastResult).toContain("Sent into the subagent's running turn");
          // The lane took each steer into its running turn, so its own screen
          // shows every one of them, once.
          await session.waitForComposer(15_000);
          await showAgent(session, "lane");
          await session.waitForText("STEER_064 note", 30_000);
          const lane = await session.captureFullScrollback();
          expect(lane.split("STEER_001 note").length - 1).toBe(1);
          expect(lane.split("STEER_064 note").length - 1).toBe(1);
          // The lane's answer comes once it has taken the steers, so its
          // turn is saved with them. Then main ends and starts again on the
          // same session, and the lane's restored screen shows the steers.
          await session.waitForReplyAndTurnEnd("LANE_DONE", 30_000);
          await showAgent(session, "main");
          await session.waitForComposer(15_000);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(15_000)).toBe(true);
          // Main's session holds the message the user typed, so it is the one to resume.
          const parents = sessionsHolding(home, "SWITCH_USER steer the lane");
          expect(parents).toHaveLength(1);
          const resumed = await launch(`--resume ${parents[0]}`);
          await showAgent(resumed, "lane");
          await resumed.waitForText("STEER_064 note", 30_000);
          const restored = await resumed.captureFullScrollback();
          expect(restored.split("STEER_001 note").length - 1).toBe(1);
          expect(restored.split("STEER_064 note").length - 1).toBe(1);
          expect(restored).not.toContain("parent-agent feedback");
        }, () => {}, false, env);
      } finally {
        // A failed run must not leave gateway handlers waiting.
        for (const hold of [laneStarted, laneStep, laneRead, laneDone]) hold.release();
      }
    },
    180_000,
  );

  test(
    "a subagent with 64 unread messages refuses one more and says why, while another working subagent still takes messages",
    async () => {
      const env: Record<string, string> = { FX_PERMISSION_MODE: "full-access" };
      let fullResult = "";
      let otherResult = "";
      const laneAStarted = held(), laneBStarted = held(), lanesDone = held();
      const steers = Array.from({ length: 64 }, (_, i) => ({ id: `steer_a_${i + 1}`, agent: "lane-a", message: `A_STEER_${String(i + 1).padStart(3, "0")} note` }));
      try {
        await withFx(async (body) => {
          if (!isMainRequest(body)) {
            // Each lane's turn is running once it asks the model, so messages
            // go into that turn instead of waiting for its next one.
            const asked = userTexts(body).join("\n");
            if (asked.includes("LANE_A_TASK")) laneAStarted.release();
            if (asked.includes("LANE_B_TASK")) laneBStarted.release();
            // Neither lane reaches a step boundary until the checks are done,
            // so every message to lane-a stays unread.
            await lanesDone.promise;
            return text("lane_done", "LANE_DONE");
          }
          if (latestUserText(body).includes('"child_id"')) return text("main_report", "MAIN_SAW_REPORT");
          if (body.includes('"steer_b"')) {
            fullResult = toolResultText(body, "steer_a_65");
            otherResult = toolResultText(body, "steer_b");
            lanesDone.release();
            return text("main_done", "MAIN_DONE");
          }
          if (body.includes('"steer_a_64"')) {
            return messageSteps([
              { id: "steer_a_65", agent: "lane-a", message: "A_STEER_065 one too many" },
              { id: "steer_b", agent: "lane-b", message: "B_STEER_001 note" },
            ]);
          }
          if (body.includes('"start_b"')) {
            await Promise.all([laneAStarted.promise, laneBStarted.promise]);
            return messageSteps(steers);
          }
          return messageSteps([
            { id: "start_a", agent: "lane-a", message: "LANE_A_TASK keep working" },
            { id: "start_b", agent: "lane-b", message: "LANE_B_TASK keep working" },
          ]);
        }, async (session) => {
          await session.sendText("SWITCH_USER fill lane-a");
          await session.waitForText("MAIN_DONE", 120_000);
          console.log(`FULL_RESULT: ${fullResult}`);
          console.log(`OTHER_RESULT: ${otherResult}`);
          const full = parseToolResultJson(fullResult.slice(fullResult.indexOf("{")));
          expect(full.ok).toBe(false);
          expect(full.result).toContain("lane-a already has 64 unread messages");
          expect(otherResult).toContain("Sent into the subagent's running turn");
        }, () => {}, false, env);
      } finally {
        // A failed run must not leave gateway handlers waiting.
        for (const hold of [laneAStarted, laneBStarted, lanesDone]) hold.release();
      }
    },
    180_000,
  );

  test(
    "a subagent's report that waits for main's running turn never shows as a message the user queued",
    async () => {
      const env: Record<string, string> = {};
      let tapePath = "";
      let tracePath = "";
      const mainWaits = held();
      const mainReleased = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          // The report reaches main only while main waits on the model.
          await mainWaits.promise;
          return text("solo_reply", "SOLO_DONE");
        }
        if (latestUserText(body).includes('"child_id"')) return text("main_report", "MAIN_SAW_REPORT");
        if (!body.includes('"main_solo"')) {
          return toolCall("main_solo", "subagent", { request: { action: "message", agent: "solo", message: "SOLO_TASK answer at once" } });
        }
        mainWaits.release();
        await mainReleased.promise;
        return text("main_done", "MAIN_DONE");
      }, async (session) => {
        await session.sendText("SWITCH_USER go");
        // The report joins main's turn as steering while main's model call
        // is still out.
        await until("the report to reach main", () => traceHas(tracePath, "event=child_delivery_posted"), 30_000);
        // Give the screen time to draw what main's queue holds.
        await Bun.sleep(1_000);
        mainReleased.release();
        await session.waitForReplyAndTurnEnd("MAIN_SAW_REPORT", 60_000);
        await session.waitForComposer(30_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        // No frame drew the report's raw text as the user's message.
        const frames = tapeFrames(tapePath);
        expect(frames).toContain("MAIN_SAW_REPORT");
        expect(frames).not.toContain("untrusted agent output");
      }, (home) => {
        tapePath = join(home, "report.fxtape");
        tracePath = join(home, "fx-trace.log");
        env.FX_RECORD = tapePath;
        env.FX_TRACE_LOG = tracePath;
      }, false, env);
    },
    TIMEOUT,
  );

  test(
    "\u2191 takes back the user's own queued message, never a subagent's report waiting behind a tool",
    async () => {
      // Full access runs main's waiting command without a review. The
      // command must run until the gate opens, so MY_STEER is still queued
      // when ↑ takes it back: hold steering behind it instead of the 1 s
      // default.
      const env: Record<string, string> = { FX_PERMISSION_MODE: "full-access", FX_TEST_STEER_YIELD_GRACE_MS: "600000" };
      let tapePath = "";
      let tracePath = "";
      let started = "";
      let gate = "";
      // Main's next request before the gate means its command yielded early.
      let mainWentOnEarly = false;
      const noEarlyYield = () => {
        if (mainWentOnEarly) throw new Error("main's command yielded before its gate opened");
      };
      const soloReleased = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          await soloReleased.promise;
          return text("solo_reply", "SOLO_DONE");
        }
        if (body.includes('"main_solo"') && gate !== "" && !existsSync(gate)) mainWentOnEarly = true;
        if (latestUserText(body).includes('"child_id"')) return text("main_report", "MAIN_SAW_REPORT");
        if (!body.includes('"main_solo"')) {
          // A step's tools run in order: the message, then a command that
          // runs until the test opens its gate, which the report waits for.
          const command = `touch ${started}; i=0; while [ ! -f ${gate} ] && [ $i -lt 600 ]; do sleep 0.1; i=$((i+1)); done; echo MAIN_WAITED`;
          return fakeGatewaySse([
            { type: "tool-call", toolCallId: "main_solo", toolName: "subagent", input: { request: { action: "message", agent: "solo", message: "SOLO_TASK answer at once" } } },
            { type: "tool-call", toolCallId: "main_wait", toolName: "shell", input: { action: "run", command } },
            { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
          ]);
        }
        return text("main_done", "MAIN_DONE");
      }, async (session, { workspace }) => {
        started = join(workspace, "command-started");
        gate = join(workspace, "command-gate");
        await session.sendText("SWITCH_USER go");
        await until("main's command to start", () => existsSync(started), 30_000);
        // The user's own message waits for main's command, in the footer.
        await session.sendText("MY_STEER");
        await session.waitForPane((pane) => pane.includes("\u250b MY_STEER"), 10_000);
        soloReleased.release();
        await until("the report to reach main", () => mainWentOnEarly || traceHas(tracePath, "event=child_delivery_posted"), 30_000);
        noEarlyYield();
        // The report is now the newest steering, but ↑ brings back the
        // user's: MY_STEER's 8 bytes, not the report's.
        await session.sendKeys("Up");
        await until("\u2191 to take a message back", () => mainWentOnEarly || traceHas(tracePath, "event=queued_steer_restored"), 10_000);
        noEarlyYield();
        expect(readFileSync(tracePath, "utf8")).toMatch(/event=queued_steer_restored bytes=8\b/);
        const restored = await session.waitForPane((pane) => composerContains(pane, "MY_STEER"), 10_000);
        expect(restored).not.toContain("Subagent report");
        await session.sendKeys("C-u");
        // Main still gets the report once its command ends.
        noEarlyYield();
        writeFileSync(gate, "");
        await session.waitForReplyAndTurnEnd("MAIN_SAW_REPORT", 60_000);
        // A request that came before the gate opened was flagged when it
        // arrived.
        noEarlyYield();
        await session.waitForComposer(30_000);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        // Neither the footer nor a card drew the report's raw text.
        expect(tapeFrames(tapePath)).not.toContain("untrusted agent output");
      }, (home) => {
        tapePath = join(home, "steer.fxtape");
        tracePath = join(home, "fx-trace.log");
        env.FX_RECORD = tapePath;
        env.FX_TRACE_LOG = tracePath;
      }, false, env);
    },
    TIMEOUT,
  );

  test(
    "closing the window while main and a subagent wait on the model resumes main and the subagent without a crash notice",
    async () => {
      // Full access runs the subagent's command without a review.
      const env: Record<string, string> = { FX_PERMISSION_MODE: "full-access" };
      let home = "";
      let mainSends = 0;
      let subagentSends = 0;
      // Held for the whole test; withFx releases it when the test ends.
      const unanswered = held();
      // Each waiting request gets its own response: a body can be read once.
      const never = () => unanswered.promise.then(() => new Response("released when the test ended", { status: 503 }));
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          // A short command first, so the subagent's next request starts
          // after main's.
          if (!body.includes('"solo_sleep"')) return toolCall("solo_sleep", "shell", { action: "run", command: "sleep 1" });
          subagentSends += 1;
          return never();
        }
        if (!body.includes('"main_solo"')) {
          return toolCall("main_solo", "subagent", { request: { action: "message", agent: "solo", message: "SOLO_TASK" } });
        }
        mainSends += 1;
        return never();
      }, async (session, context) => {
        await session.sendText("SWITCH_USER go");
        await until("main's request", () => mainSends === 1, 30_000);
        await until("the subagent's later request", () => subagentSends === 1, 30_000);
        process.kill(session.processPid(), "SIGHUP");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        // Both requests in flight are saved as a clean close.
        const records = lastRecoveryRecords(home);
        expect(records.root).toEqual({ phase: 1, clean: true });
        expect(records.child).toEqual({ phase: 1, clean: true });

        // The window closes the same way again, while main's resumed request
        // and the subagent's continued turn wait: the close stopped the
        // subagent's turn too, so it goes on by itself.
        const second = await context.launch(`--resume ${records.rootId}`);
        await until("main's resumed request", () => mainSends === 2, 30_000);
        await until("the subagent's continued request", () => subagentSends === 2, 30_000);
        process.kill(second.processPid(), "SIGHUP");
        expect(await second.waitForSessionEnd(15_000)).toBe(true);

        // fx never crashed, so main's request and the subagent's go out
        // again without asking.
        const third = await context.launch(`--resume ${records.rootId}`);
        await until("main's request to resume again", () => mainSends === 3, 30_000);
        await until("the subagent's request to continue again", () => subagentSends === 3, 30_000);
        expect(await third.capturePane()).not.toContain("This turn crashed fx three times");
      }, (dir) => {
        home = dir;
      }, false, env);
    },
    TIMEOUT,
  );

  test(
    "a working subagent's row keeps its title and shows how long its turn has run, and its quiet command wakes main's wait",
    async () => {
      const command = "sh -c 'printf TUI-QUIET-READY; exec sleep 600'";
      // The shell session the child's run started, from its result.
      const sessionOf = (body: string) => /shell-\d+/.exec(body.slice(body.indexOf("TUI-QUIET-READY")))?.[0];
      let childWaiting = false;
      let childAsked = false;
      let childWait1Start = 0;
      let childWait1Ms = -1;
      const firstChildRequest = held();
      await withFx(async (body) => {
        if (!isMainRequest(body)) {
          // The latest call comes first: every earlier call stays in the turn.
          if (body.includes('"child_stop"')) return text("child_done", "TUI_QUIET_CHILD_DONE");
          if (body.includes('"child_wait_2"')) {
            return toolCall("child_stop", "shell", { request: { action: "stop", session_id: sessionOf(body) } });
          }
          if (body.includes('"child_wait_1"')) {
            childWait1Ms = Date.now() - childWait1Start;
            return toolCall("child_wait_2", "shell", {
              request: { action: "interact", session_id: sessionOf(body), yield_time_ms: 5_000 },
            });
          }
          if (body.includes('"child_run"')) {
            childWaiting = true;
            childWait1Start = Date.now();
            return toolCall("child_wait_1", "shell", {
              request: { action: "interact", session_id: sessionOf(body), yield_time_ms: 5_000 },
            });
          }
          // The child's first request waits until the list has shown its turn's time.
          childAsked = true;
          await firstChildRequest.promise;
          return toolCall("child_run", "shell", { request: { action: "run", command, yield_time_ms: 0 } });
        }
        if (body.includes('"main_wait"')) {
          const relayed = userTexts(body).some((text) =>
            text.includes("Subagent message (untrusted agent output") && text.includes("no output for")
          );
          return text("main_seen", relayed ? "TUI_MAIN_SAW_RELAY" : "TUI_MAIN_NO_RELAY");
        }
        if (body.includes('"main_sub"')) return toolCall("main_wait", "subagent", { request: { action: "wait" } });
        return toolCall("main_sub", "subagent", {
          request: { action: "message", agent: "worker", message: "TUI_QUIET_TASK" },
        });
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await until("the child's first request", () => childAsked);
        // While its first request waits on the model, no call is open, and the
        // row shows how long its turn has run.
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        const thinking = await session.waitForPane((pane) => workerTurnSeconds(pane) >= 3, 15_000);
        const before = workerTurnSeconds(thinking);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
        firstChildRequest.release();
        await until("the child's first wait", () => childWaiting);
        // The row keeps its title, not its current call, and a new call does
        // not start its clock again.
        await session.sendKeys("C-x");
        await session.waitForText(LIST_HINT, 10_000);
        const list = await session.waitForPane((pane) => workerTurnSeconds(pane) >= 0, 15_000);
        expect(workerTurnSeconds(list)).toBeGreaterThanOrEqual(before);
        const workerRow = list.split("\n").find((line) => /^ {2}[\u251c\u2514] worker /.test(line)) ?? "";
        expect(workerRow).not.toContain("Waiting for");
        expect(workerRow).not.toContain("TUI-QUIET-READY");
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
        // The child's wait ends past the quiet limit while main waits, and
        // fx's note wakes main's wait before the child ends.
        const pane = await session.waitForPane((pane) =>
          pane.includes("TUI_MAIN_SAW_RELAY") || pane.includes("TUI_MAIN_NO_RELAY"), 45_000);
        expect(pane).toContain("TUI_MAIN_SAW_RELAY");
        await until("the child's first wait to finish", () => childWait1Ms >= 0, 15_000);
        expect(childWait1Ms).toBeGreaterThanOrEqual(30_000);
        expect(childWait1Ms).toBeLessThanOrEqual(40_000);
      }, () => {}, false, { FX_TEST_SHELL_QUIET_NOTICE_MS: "3000" });
    },
    TIMEOUT,
  );

  test(
    "a user-started turn on a subagent screen skips the quiet relay and logs quiet_note_dropped",
    async () => {
      const command = "sh -c 'printf QUIET-USER-READY; exec sleep 60'";
      const quietLimitMs = 400;
      const toolResultFor = (body: string, callId: string): Record<string, unknown> | null => {
        const parsed = JSON.parse(body) as { prompt?: Array<{ content?: unknown }> };
        for (const message of parsed.prompt ?? []) {
          if (!Array.isArray(message.content)) continue;
          for (const part of message.content as Array<Record<string, unknown>>) {
            if (part.type !== "tool-result" || part.toolCallId !== callId) continue;
            const output = part.output as { value?: string } | string | undefined;
            const raw = typeof output === "string" ? output : (output?.value ?? "");
            return (tryParseShellResult(raw) ?? parseToolResultJson<Record<string, unknown>>(raw)) as Record<string, unknown>;
          }
        }
        return null;
      };
      let childRunQuietMs = -1;
      let childRunNotice = "";
      let sawQuietRelay = false;
      let sawUserReport = false;
      let trace = "";
      await withFx((body) => {
        if (!isMainRequest(body)) {
          if (body.includes('"child_stop"')) return text("child_done", "QUIET_USER_CHILD_DONE");
          if (body.includes('"child_run"')) {
            const result = toolResultFor(body, "child_run");
            childRunQuietMs = typeof result?.quiet_ms === "number" ? result.quiet_ms : -1;
            childRunNotice = typeof result?.quiet_notice === "string" ? result.quiet_notice : "";
            const sessionId = typeof result?.session_id === "string" ? result.session_id : "";
            return toolCall("child_stop", "shell", { request: { action: "stop", session_id: sessionId } });
          }
          if (latestUserText(body).includes("QUIET_USER_START_CMD")) {
            return fakeGatewaySse([
              {
                type: "tool-call",
                toolCallId: "child_run",
                toolName: "shell",
                input: { request: { action: "run", command, profile: "clean", yield_time_ms: 1_200 } },
              },
              // Pair with a trailing run so the 10 s solo-run yield floor keeps the 1.2 s wait.
              {
                type: "tool-call",
                toolCallId: "child_trail",
                toolName: "shell",
                input: { request: { action: "run", command: "true", profile: "clean" } },
              },
              { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
            ]);
          }
          return text("child_init", "QUIET_USER_INIT_DONE");
        }
        const relays = userTexts(body).filter((entry) =>
          entry.includes("Subagent message (untrusted agent output") && entry.includes("no output for")
        );
        if (relays.length > 0) sawQuietRelay = true;
        if (body.includes("QUIET_USER_CHILD_DONE")) {
          sawUserReport = body.includes('\\"started_by\\":\\"user\\"') || body.includes('"started_by":"user"');
          return text("main_done", "QUIET_USER_MAIN_DONE");
        }
        if (relays.length > 0) return text("main_relay", "QUIET_USER_MAIN_SAW_RELAY");
        if (body.includes("QUIET_USER_INIT_DONE")) return text("main_init", "QUIET_USER_MAIN_INIT");
        if (!body.includes('"main_sub"')) {
          return toolCall("main_sub", "subagent", {
            request: { action: "message", agent: "worker", message: "QUIET_USER_INIT", report: "every_turn" },
          });
        }
        return text("main_wait", "QUIET_USER_MAIN_WAIT");
      }, async (session) => {
        await session.sendText("SWITCH_USER");
        await session.waitForPane((pane) => pane.includes("QUIET_USER_MAIN_INIT") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
        await showAgent(session, "worker");
        await session.waitForPane((pane) => pane.includes("QUIET_USER_INIT_DONE"), 15_000);
        await session.waitForComposer(15_000);
        await session.sendText("QUIET_USER_START_CMD please");
        await session.waitForText("QUIET_USER_CHILD_DONE", 30_000);
        await showAgent(session, "main");
        await session.waitForText("QUIET_USER_MAIN_DONE", 30_000);
        trace = traceText();
      }, () => {}, false, {
        FX_PERMISSION_MODE: "full-access",
        FX_TEST_SHELL_QUIET_NOTICE_MS: String(quietLimitMs),
        FX_TRACE_SCOPES: "input,mailbox,shell",
      });
      const quietTrace = trace.split("\n").filter((line) => /quiet/.test(line)).join("\n");
      expect(childRunQuietMs, quietTrace).toBeGreaterThanOrEqual(quietLimitMs);
      expect(childRunNotice, quietTrace).toContain("still working or has hung");
      expect(sawUserReport, quietTrace).toBe(true);
      expect(sawQuietRelay, quietTrace).toBe(false);
      expect(trace, quietTrace).toContain("event=quiet_crossing");
      expect(trace, quietTrace).not.toContain("event=quiet_note_posted");
      expect(trace, quietTrace).toContain("event=quiet_note_dropped");
    },
    TIMEOUT,
  );

  for (const prompt of ["approval", "out_of_credits"] as const) {
    test(
      `a report for main starts its next turn while a subagent's ${prompt} stays open`,
      async () => {
        await reportWhilePromptStaysOpen(prompt);
      },
      TIMEOUT,
    );
  }

  // A person leaves a prompt open for longer than the gate's limit, and the
  // subagent reports after that.
  for (const [prompt, seconds] of [["approval", 6], ["approval", 10], ["out_of_credits", 6]] as const) {
    test(
      `a report ${seconds} s late for main starts its next turn while a subagent's ${prompt} stays open`,
      async () => {
        await reportWhilePromptStaysOpen(prompt, seconds * 1000);
      },
      TIMEOUT,
    );
  }

  // No prompt is open and a subagent is still at work. The path without a
  // prompt was fixed by the commit gate, and the report's request has to carry
  // the first turn there too. This test also passes without the change that
  // adds the turn to the request: the loop usually commits the turn before the
  // report is posted.
  test(
    "a report for main starts its next turn while no prompt is open, and carries the first turn",
    async () => {
      await reportWhilePromptStaysOpen("none");
    },
    TIMEOUT,
  );

  // The second report comes more than the limit after the first hold began, so
  // a hold that kept the first one's time would give up at once.
  test(
    "a second report more than the limit after the first hold starts its turn while a subagent's approval stays open",
    async () => {
      await reportWhilePromptStaysOpen("approval", 6000, true);
    },
    TIMEOUT,
  );

  // The agent list takes the composer as its search box, so Ctrl+X over the
  // /model menu closes the menu and drops its search first
  // (`app_commands.closeFooterMenus`). After the list closes, no menu filters
  // with a search the composer does not show: neither the model search nor
  // the one typed into the list comes back.
  test(
    "Ctrl+X over the /model menu closes it, and no menu filters with an old search after the agent list closes",
    async () => {
      const model = (id: string) => ({ id, type: "language" as const, owned_by: "openai", tags: ["tool-use"] });
      const models = [model(FAKE_GATEWAY_MODEL), model("openai/gpt-list-one"), model("openai/zz-list-two")];
      let mainCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) return text("menu_child", "MENU_CHILD_DONE");
          mainCalls += 1;
          if (mainCalls === 1) return toolCall("main_menu", "subagent", { request: { action: "message", agent: "helper", message: "MENU_CHILD" } });
          return text("main_menu_done", "MENU_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER start the helper");
          await waitForSent(session, "helper");
          // The helper's report starts main's second turn; the menu opens after it.
          await session.waitForPane(
            (pane) => pane.includes("helper finished") && pane.split("MENU_MAIN_DONE").length === 3 && hasEmptyComposer(pane) && turnSettled(pane),
            30_000,
          );
          const rows = (pane: string) => catalogMenuItemCount(pane.split("\n"), "Models");
          await session.sendText("/model");
          await session.waitForPane((pane) => rows(pane) === 3, 15_000);
          await session.sendLiteral("gpt");
          // Only gpt-5 and gpt-list-one match the model search.
          await session.waitForPane((pane) => composerContains(pane, "gpt") && rows(pane) === 2, 10_000);
          const list = await openAgentList(session);
          expect(rows(list)).toBeNull();
          await session.sendLiteral("zz");
          await session.waitForPane((pane) => composerContains(pane, "zz") && rows(pane) === null, 10_000);
          // The first Esc clears the list's search, the second closes the list.
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => pane.includes(LIST_HINT) && !composerContains(pane, "zz"), 10_000);
          await session.sendKeys("Escape");
          const back = await session.waitForPane((pane) => !pane.includes(LIST_HINT) && hasEmptyComposer(pane), 10_000);
          expect(rows(back)).toBeNull();
          expect(back).not.toContain("zz-list-two");
          // A new /model search filters with what the composer shows.
          await session.sendText("/model");
          await session.waitForPane((pane) => rows(pane) === 3, 15_000);
          await session.sendLiteral("zz");
          await session.waitForPane((pane) => composerContains(pane, "zz") && rows(pane) === 1 && pane.includes("zz-list-two"), 10_000);
        },
        undefined,
        false,
        {},
        { models },
      );
    },
    TIMEOUT,
  );
});

// Part 2: a run main started asks through its turn, so the request is noted and
// main answers it; a turn the person typed keeps the worker's prompter and is
// never noted. A request main answers is never lent to an instance's screen.
const SPIKE_MAIN = (body: string) => body.includes("SPIKE_USER_");
const SPIKE_NOTE = "I wait for your approval to run";

function writeSpikeProfile(home: string, name: string) {
  const folder = join(home, ".fx", "agents", name);
  mkdirSync(folder, { recursive: true });
  writeFileSync(join(folder, "profile.json"), JSON.stringify({
    description: "Writes one file",
    tools: ["read_file", "write_file"],
    permission_mode: "ask",
  }));
}

function writeSpikeWriter(home: string) {
  writeSpikeProfile(home, "writer");
}

// Main answered with an answer of its own, or was told the request is gone.
function mainSaidGone(body: string): boolean {
  return body.includes("no longer waiting") || body.includes("has no approval request waiting");
}

describe.skipIf(!tmuxAvailable())("TUI subagent approvals go to main", () => {
  for (const decision of ["approve", "deny"] as const) {
    test(
      `a subagent's approval goes to main, which ${decision}s it`,
      async () => {
        const file = `spike-${decision}.txt`;
        let childCalls = 0;
        let mainSaid = false;
        await withFx((body) => {
          if (!SPIKE_MAIN(body)) {
            childCalls += 1;
            if (childCalls === 1) return toolCall("child_write", "write_file", { path: file, content: "SPIKE_WROTE\n" });
            return text("child_done", "SPIKE_CHILD_DONE");
          }
          if (!body.includes('"main_start"')) {
            return toolCall("main_start", "subagent", {
              request: { action: "message", agent: "writer", message: "SPIKE_TASK", profile: "writer" },
            });
          }
          if (body.includes(SPIKE_NOTE) && !body.includes("main_answer")) {
            return toolCall("main_answer", "subagent", {
              action: decision,
              agent: "writer",
              ...(decision === "deny" ? { message: "not this" } : {}),
            });
          }
          if (body.includes("main_answer") && !mainSaid) {
            mainSaid = true;
            return text("main_said", "SPIKE_MAIN_ANSWERED");
          }
          return text("main_done", "SPIKE_MAIN_DONE");
        }, async (session, { workspace }) => {
          await session.sendText("SPIKE_USER_e1");
          await session.waitForText("SPIKE_MAIN_ANSWERED", 30_000);
          if (decision === "approve") {
            await until("the write", () => existsSync(join(workspace, file)));
            expect(readFileSync(join(workspace, file), "utf8")).toBe("SPIKE_WROTE\n");
          } else {
            expect(existsSync(join(workspace, file))).toBe(false);
          }
          const pane = await session.capturePane();
          expect(pane).not.toContain("Subagent writer needs permission");
        }, writeSpikeWriter);
      },
      TIMEOUT,
    );
  }

  // A subagent's safety review that gives no decision goes to main like any
  // approval. Main's approve runs the call through main's own check, whose
  // review gives none either, so the person sees one prompt on main's screen
  // (`tests/tla/auto_classifier/ReviewWait.tla` NoSilentHold).
  test(
    "a subagent's review with no decision goes to main, and main's approve asks the person once",
    async () => {
      const file = "spike-unreviewed.txt";
      const reviewerRefuses = () => new Response(
        JSON.stringify({ error: { message: "unauthorized" } }),
        { status: 401, headers: { "content-type": "application/json" } },
      );
      let childCalls = 0;
      let noteSeen = false;
      await withFx((body) => {
        if (!SPIKE_MAIN(body)) {
          childCalls += 1;
          if (childCalls === 1) return toolCall("child_run", "shell", { action: "run", command: `printf ran > ${file}` });
          return text("child_done", "SPIKE_CHILD_DONE");
        }
        if (!body.includes('"main_start"')) {
          return toolCall("main_start", "subagent", {
            request: { action: "message", agent: "runner", message: "SPIKE_TASK", profile: "runner" },
          });
        }
        if (body.includes(SPIKE_NOTE) && !body.includes('"main_answer"')) {
          noteSeen = true;
          return toolCall("main_answer", "subagent", { action: "approve", agent: "runner" });
        }
        return text("main_done", "SPIKE_MAIN_DONE");
      }, async (session, { workspace, classifierRequests }) => {
        await session.sendText("SPIKE_USER_r1");
        await session.waitForText("Safety review unavailable: unauthorized (HTTP 401)", 30_000);
        expect(noteSeen).toBe(true);
        expect(existsSync(join(workspace, file))).toBe(false);
        await session.sendKeys("1");
        await until("the command", () => existsSync(join(workspace, file)), 30_000);
        expect(readFileSync(join(workspace, file), "utf8")).toBe("ran");
        await session.waitForText("SPIKE_MAIN_DONE", 30_000);
        // The child's review and main's check each asked the reviewer once.
        expect(classifierRequests).toHaveLength(2);
      }, (home) => {
        const folder = join(home, ".fx", "agents", "runner");
        mkdirSync(folder, { recursive: true });
        writeFileSync(join(folder, "profile.json"), JSON.stringify({ description: "Runs one command", tools: ["shell"] }));
      }, false, {}, { classifierResponses: [reviewerRefuses, reviewerRefuses] });
    },
    TIMEOUT,
  );

  test(
    "the person answers on the subagent's screen first, and main is told it no longer waits",
    async () => {
      const file = "spike-e2.txt";
      const note = held();
      const switched = held();
      let childCalls = 0;
      let mainApproved = false;
      let mainReported = false;
      await withFx((body) => {
        if (!SPIKE_MAIN(body)) {
          childCalls += 1;
          // The first call waits for the person to be on the subagent's own
          // screen, so the write's prompt appears there and nowhere else.
          if (childCalls === 1) return switched.promise.then(() => toolCall("child_e2_glob", "glob_files", { pattern: "nothing-*" }));
          if (childCalls === 2) return toolCall("child_e2_write", "write_file", { path: file, content: "SPIKE_WROTE\n" });
          return text("child_e2_done", "SPIKE_CHILD_E2_DONE");
        }
        if (!body.includes('"main_e2_start"')) {
          return toolCall("main_e2_start", "subagent", {
            request: { action: "message", agent: "writer", message: "SPIKE_E2_TASK", profile: "writer" },
          });
        }
        if (body.includes(SPIKE_NOTE) && !mainApproved) {
          // Hold main's answer until the person has answered on the
          // subagent's own screen, so the order under test is the one that runs.
          return note.promise.then(() => {
            mainApproved = true;
            return toolCall("main_e2_answer", "subagent", { action: "approve", agent: "writer" });
          });
        }
        if (body.includes("main_e2_answer") && !mainReported) {
          mainReported = true;
          return text("main_e2_said", mainSaidGone(body) ? "SPIKE_E2_GONE" : "SPIKE_E2_ANSWERED");
        }
        return text("main_e2_tail", "SPIKE_E2_DONE");
      }, async (session, { workspace }) => {
        await session.sendText("SPIKE_USER_e2");
        await waitForSent(session, "writer");
        await showAgent(session, "writer");
        await session.waitForPane((pane) => pane.includes("SPIKE_E2_TASK"), 20_000);
        switched.release();
        await session.waitForPane((pane) => pane.includes("Apply this change?"), 30_000);
        await session.sendKeys("1");
        await until("the write", () => existsSync(join(workspace, file)));
        note.release();
        // Back on main, its answer to the note finds no request: the person
        // took the binding away, so main reads that it no longer waits.
        await showAgent(session, "main");
        await session.waitForText("SPIKE_E2_GONE", 30_000);
        expect(readFileSync(join(workspace, file), "utf8")).toBe("SPIKE_WROTE\n");
      }, writeSpikeWriter);
    },
    TIMEOUT,
  );

  test(
    "a turn the person typed on the subagent's screen keeps its approval, lent as before",
    async () => {
      let childCalls = 0;
      let mainSawNote = false;
      await withFx((body) => {
        if (SPIKE_MAIN(body) && body.includes(SPIKE_NOTE)) mainSawNote = true;
        if (!SPIKE_MAIN(body)) {
          childCalls += 1;
          if (childCalls === 1) return text("child_e4_ready", "SPIKE_E4_READY");
          if (childCalls === 2) return toolCall("child_e4_write", "write_file", { path: "spike-e4.txt", content: "SPIKE_WROTE\n" });
          return text("child_e4_done", "SPIKE_E4_DONE");
        }
        if (!body.includes('"main_e4_start"')) {
          return toolCall("main_e4_start", "subagent", {
            request: { action: "message", agent: "writer", message: "SPIKE_E4_FIRST", profile: "writer" },
          });
        }
        return text("main_e4_tail", "SPIKE_E4_MAIN_DONE");
      }, async (session, { workspace }) => {
        await session.sendText("SPIKE_USER_e4");
        await session.waitForText("SPIKE_E4_MAIN_DONE", 30_000);
        await showAgent(session, "writer");
        await session.waitForPane((pane) => pane.includes("SPIKE_E4_FIRST"), 20_000);
        // A turn the person types on the subagent's own screen.
        await session.sendText("SPIKE_E4_TYPED");
        await session.waitForPane((pane) => pane.includes("Apply this change?"), 30_000);
        await showAgent(session, "main");
        // Its approval is lent to main's screen, as it was before Part 2.
        await session.waitForPane((pane) => pane.includes("Subagent writer needs permission"), 30_000);
        await session.sendKeys("1");
        await until("the write", () => existsSync(join(workspace, "spike-e4.txt")));
        expect(mainSawNote).toBe(false);
      }, writeSpikeWriter);
    },
    TIMEOUT,
  );

  // The approval screen for a lent copy can fail before it opens. The deny
  // still has to reach the subagent whose request waits, not main's worker,
  // which usually has nothing to take it (`.no_pending`) and, with a request
  // of its own numbered the same, would deny that one instead. The subagent's
  // next request is then answered on main's screen normally, and a later
  // answer from main's model finds no request for the denied one.
  test(
    "a failed approval screen on the lent copy denies the subagent, not main",
    async () => {
      const arrival = held();
      let childCalls = 0;
      let childSawReason = false;
      let mainAnswer = "";
      const bodies: string[] = [];
      await withFx(
        (body) => {
          bodies.push(body);
          if (!SPIKE_MAIN(body)) {
            childCalls += 1;
            if (childCalls === 1) return text("child_e6_ready", "SPIKE_E6_READY");
            if (childCalls === 2) {
              return arrival.promise.then(() =>
                toolCall("child_e6_write", "write_file", { path: "spike-e6.txt", content: "SPIKE_WROTE\n" })
              );
            }
            if (childCalls === 3) {
              childSawReason = body.includes("could not show this request, so it was refused");
              return toolCall("child_e6_write_again", "write_file", { path: "spike-e6b.txt", content: "SPIKE_WROTE\n" });
            }
            return text("child_e6_second", "SPIKE_E6_SECOND_DONE");
          }
          if (!body.includes('"main_e6_start"')) {
            return toolCall("main_e6_start", "subagent", {
              request: { action: "message", agent: "writer", message: "SPIKE_E6_FIRST", profile: "writer" },
            });
          }
          if (body.includes('"main_e6_answer"')) {
            mainAnswer = body.includes("has no approval request waiting") ? "no_request" : "other";
            return text("main_e6_said", "SPIKE_E6_MAIN_ANSWERED");
          }
          if (!body.includes("SPIKE_USER_e6b")) return text("main_e6_tail", "SPIKE_E6_MAIN_DONE");
          return toolCall("main_e6_answer", "subagent", { action: "approve", agent: "writer" });
        },
        async (session, { workspace, stderrPath }) => {
          await session.sendText("SPIKE_USER_e6");
          await session.waitForText("SPIKE_E6_MAIN_DONE", 30_000);
          await showAgent(session, "writer");
          await session.waitForPane((pane) => pane.includes("SPIKE_E6_FIRST"), 20_000);
          // A turn the person types on the subagent's own screen. Its write
          // arrives once the person is back on main, so the only screen that
          // could show it is main's, holding the lent copy.
          await session.sendText("SPIKE_E6_TYPED");
          await session.waitForPane((pane) => pane.includes("SPIKE_E6_READY"), 20_000);
          await showAgent(session, "main");
          arrival.release();
          // The first approval screen fails, so the subagent reads the reason
          // and asks again. Answer that second request first so the alternate
          // screen closes back to main's normal screen before counting notices
          // in scrollback.
          await session.waitForPane((pane) => pane.includes("spike-e6b.txt"), 30_000);
          await session.sendKeys("1");
          await until("the second write", () => existsSync(join(workspace, "spike-e6b.txt")));
          // The worker takes the answer before the next frame closes the
          // approval screen, and that screen has no scrollback to count in.
          await until("main's normal screen", () => !alternateScreenOn(session));
          // The hook fails one screen, and the notice appears once.
          await session.waitForText("The approval screen could not open", 30_000);
          const scrollback = await session.captureFullScrollback();
          expect(scrollback.split("The approval screen could not open").length - 1).toBe(1);
          expect(readFileSync(join(workspace, "spike-e6b.txt"), "utf8")).toBe("SPIKE_WROTE\n");
          expect(childSawReason).toBe(true);
          expect(existsSync(join(workspace, "spike-e6.txt"))).toBe(false);
          // A later answer from main's model for the denied request finds
          // nothing, so nothing reports a request it no longer waits on.
          await session.sendText("SPIKE_USER_e6b");
          await session.waitForText("SPIKE_E6_MAIN_ANSWERED", 30_000);
          expect(mainAnswer).toBe("no_request");
          for (const body of bodies) expect(body).not.toContain("is no longer waiting");
          await showAgent(session, "writer");
          await session.waitForText("SPIKE_E6_SECOND_DONE", 30_000);
          await showAgent(session, "main");
          expect(await session.capturePane()).not.toContain("needs permission");
          expect(stderrPath).toBeDefined();
          expect(readFileSync(stderrPath!, "utf8")).toBe("");
        },
        writeSpikeWriter,
        false,
        { FX_TEST_APPROVAL_SCREEN_FAIL: "1" },
        {},
        "",
        true,
      );
    },
    TIMEOUT,
  );

  // A request main's model asked for is registered, and it shows on the
  // subagent's own screen. When that screen fails, fx denies it there and the
  // binding goes with the answer, so main's later answer finds no request at
  // all instead of resolving one whose worker already took the deny.
  test(
    "a failed approval screen on the subagent's own screen leaves main nothing to answer",
    async () => {
      const arrived = held();
      const answered = held();
      const denied = held();
      let childCalls = 0;
      let childSawReason = false;
      let mainAnswer = "";
      await withFx(
        (body) => {
          if (!SPIKE_MAIN(body)) {
            childCalls += 1;
            // The write waits for the person to be on the subagent's own
            // screen, so the request shows there and is not lent to main.
            if (childCalls === 1) {
              return arrived.promise.then(() =>
                toolCall("child_e7_write", "write_file", { path: "spike-e7.txt", content: "SPIKE_WROTE\n" })
              );
            }
            childSawReason = body.includes("could not show this request, so it was refused");
            // The subagent's turn stays open, so its worker is still attached
            // and its binding, if nothing withdrew it, still waits for main's
            // answer.
            return denied.promise.then(() => text("child_e7_done", "SPIKE_E7_DENIED"));
          }
          if (!body.includes('"main_e7_start"')) {
            return toolCall("main_e7_start", "subagent", {
              request: { action: "message", agent: "writer", message: "SPIKE_E7_TASK", profile: "writer" },
            });
          }
          if (body.includes('"main_e7_answer"')) {
            // The code decides which text this is: no request at all, or one
            // that no longer waits (`answerApproval` in
            // `src/core/subagent/tool_host.zig`).
            mainAnswer = body.includes("has no approval request waiting")
              ? "has no approval request waiting"
              : body.includes("is no longer waiting") ? "is no longer waiting" : "other";
            return text("main_e7_said", "SPIKE_E7_MAIN_ANSWERED");
          }
          if (!body.includes(SPIKE_NOTE)) return text("main_e7_tail", "SPIKE_E7_MAIN_DONE");
          // Main answers the request its note named, once the screen has
          // already failed, so the order under test is the one that runs.
          return answered.promise.then(() => toolCall("main_e7_answer", "subagent", { action: "approve", agent: "writer" }));
        },
        async (session, { workspace, stderrPath }) => {
          await session.sendText("SPIKE_USER_e7");
          await session.waitForText("SPIKE_E7_MAIN_DONE", 30_000);
          await showAgent(session, "writer");
          arrived.release();
          // The request is main's, so the subagent's own screen shows it, and
          // the hook fails that screen.
          await session.waitForText("The approval screen could not open", 30_000);
          await until("the subagent read the reason", () => childSawReason);
          answered.release();
          // Main answers the request its note named: with the binding gone it
          // finds nothing, and main's screen shows no request waiting.
          await showAgent(session, "main");
          await session.waitForText("SPIKE_E7_MAIN_ANSWERED", 30_000);
          expect(mainAnswer).toBe("has no approval request waiting");
          expect(await session.capturePane()).not.toContain("needs permission");
          denied.release();
          await showAgent(session, "writer");
          await session.waitForText("SPIKE_E7_DENIED", 30_000);
          expect(existsSync(join(workspace, "spike-e7.txt"))).toBe(false);
          expect(stderrPath).toBeDefined();
          expect(readFileSync(stderrPath!, "utf8")).toBe("");
        },
        writeSpikeWriter,
        false,
        { FX_TEST_APPROVAL_SCREEN_FAIL: "1" },
        {},
        "",
        true,
      );
    },
    TIMEOUT,
  );

  // The hook is a test switch like any other: only an on value fails a screen.
  // `0` leaves it off, so the request opens its screen and a key answers it.
  test(
    "a zero approval screen fail value leaves the approval screen open for the key",
    async () => {
      const arrived = held();
      let childCalls = 0;
      await withFx(
        (body) => {
          if (!SPIKE_MAIN(body)) {
            childCalls += 1;
            // The write waits for the person to be on the subagent's own
            // screen, so the request opens its screen there.
            if (childCalls === 1) {
              return arrived.promise.then(() =>
                toolCall("child_e8_write", "write_file", { path: "spike-e8.txt", content: "SPIKE_WROTE\n" })
              );
            }
            return text("child_e8_done", "SPIKE_E8_WROTE");
          }
          if (!body.includes('"main_e8_start"')) {
            return toolCall("main_e8_start", "subagent", {
              request: { action: "message", agent: "writer", message: "SPIKE_E8_TASK", profile: "writer" },
            });
          }
          return text("main_e8_tail", "SPIKE_E8_MAIN_DONE");
        },
        async (session, { workspace, stderrPath }) => {
          await session.sendText("SPIKE_USER_e8");
          await session.waitForText("SPIKE_E8_MAIN_DONE", 30_000);
          await showAgent(session, "writer");
          arrived.release();
          // The screen opens as usual, and its key answers the request.
          await session.waitForText("Apply this change?", 30_000);
          expect(await session.capturePane()).toContain("spike-e8.txt");
          await session.sendKeys("1");
          await until("the write", () => existsSync(join(workspace, "spike-e8.txt")));
          expect(readFileSync(join(workspace, "spike-e8.txt"), "utf8")).toBe("SPIKE_WROTE\n");
          await session.waitForText("SPIKE_E8_WROTE", 30_000);
          expect(await session.capturePane()).not.toContain("could not open");
          expect(stderrPath).toBeDefined();
          expect(readFileSync(stderrPath!, "utf8")).toBe("");
        },
        writeSpikeWriter,
        false,
        { FX_TEST_APPROVAL_SCREEN_FAIL: "0" },
        {},
        "",
        true,
      );
    },
    TIMEOUT,
  );

  test(
    "two subagents wait at once, and main answers both",
    async () => {
      const childCalls = { writer: 0, helper: 0 };
      const approveCalls = { writer: 0, helper: 0 };
      const approve = (agent: "writer" | "helper") =>
        toolCall(`main_e5_approve_${agent}_${approveCalls[agent]++}`, "subagent", { action: "approve", agent });
      const approvalAllowed = (body: string, agent: string): boolean => {
        let allowed = false;
        const walk = (value: any) => {
          if (allowed) return;
          if (Array.isArray(value)) value.forEach(walk);
          else if (value && typeof value === "object") {
            if (
              value.type === "tool-result" &&
              typeof value.toolCallId === "string" &&
              value.toolCallId.startsWith(`main_e5_approve_${agent}`) &&
              JSON.stringify(value.output).includes("Allowed")
            ) allowed = true;
            else Object.values(value).forEach(walk);
          }
        };
        walk(JSON.parse(body));
        return allowed;
      };
      await withFx((body) => {
        if (!SPIKE_MAIN(body)) {
          const who = body.includes("SPIKE_E5_WRITER") ? "writer" : "helper";
          childCalls[who] += 1;
          if (childCalls[who] === 1) {
            return toolCall(`child_e5_${who}`, "write_file", { path: `spike-e5-${who}.txt`, content: "SPIKE_WROTE\n" });
          }
          return text(`child_e5_${who}_done`, `SPIKE_E5_${who.toUpperCase()}_DONE`);
        }
        if (!body.includes('"main_e5_start"')) {
          return messageSteps([
            { id: "main_e5_start", agent: "writer", message: "SPIKE_E5_WRITER", profile: "writer" },
            { id: "main_e5_helper", agent: "helper", message: "SPIKE_E5_HELPER", profile: "helper" },
          ]);
        }
        if (body.includes(SPIKE_NOTE)) {
          // Approve the agent the newest note names, once per agent: a fixed
          // order approved writer before writer's request had reached fx ("has
          // no approval request waiting"), and helper's earlier note then made
          // the later one find both approve calls in the history and never get
          // answered. The note's quotes arrive JSON-escaped inside its message,
          // so match the agent's name, not `agent "name"`.
          const note = latestUserText(body);
          const named: "writer" | "helper" | null = note.includes(SPIKE_NOTE)
            ? note.includes("helper") ? "helper" : note.includes("writer") ? "writer" : null
            : null;
          if (named && !approvalAllowed(body, named)) return approve(named);
          // An approve that came too early is made again once that agent's note
          // is in the history, under a new call id.
          const noted = (agent: "writer" | "helper") =>
            userTexts(body).some((text) => text.includes(SPIKE_NOTE) && text.includes(agent));
          for (const agent of ["writer", "helper"] as const) {
            if (approvalAllowed(body, agent)) continue;
            if (!noted(agent)) continue;
            return approve(agent);
          }
          // Both answered only once both approve results said the request was
          // answered; otherwise end the turn so the next note starts another.
          if (approvalAllowed(body, "writer") && approvalAllowed(body, "helper")) {
            return text("main_e5_tail", "SPIKE_E5_BOTH_ANSWERED");
          }
          return text("main_e5_waiting", "SPIKE_E5_WAITING");
        }
        // Not a note turn (the opening turn's later request): nothing is
        // answered yet, so only a note turn may say both were.
        return text("main_e5_tail", "SPIKE_E5_STARTED");
      }, async (session, { workspace }) => {
        await session.sendText("SPIKE_USER_e5");
        await session.waitForText("SPIKE_E5_BOTH_ANSWERED", 30_000);
        await until("the writer's write", () => existsSync(join(workspace, "spike-e5-writer.txt")));
        await until("the helper's write", () => existsSync(join(workspace, "spike-e5-helper.txt")));
        const pane = await session.capturePane();
        expect(pane).not.toContain("needs permission");
      }, (home) => {
        writeSpikeProfile(home, "writer");
        writeSpikeProfile(home, "helper");
      });
    },
    TIMEOUT,
  );
});

// A subagent's person-only wait, drawn in the view the person is on: S1 to S9
// of the design. The card names the subagent and the reason, the footer and the
// list stay quiet about it, its choices reach that subagent, and the subagent's
// own screen keeps working as today.

// The digit of the row in `pane` that offers `label`, on the card or on the
// out-of-credits picker: both number their choices.
function cardDigit(pane: string, label: string): string {
  const row = pane.split("\n").find((line) => line.includes(label));
  const digit = row ? /([1-9])/.exec(row) : null;
  if (!digit) throw new Error(`no choice "${label}" in:\n${pane}`);
  return digit[1]!;
}

// Wait until `agent`'s prompt is held behind typing (non-empty draft or open
// picker/key field), then send Ctrl+X to pull the held card onto main without
// touching the draft.
async function openHeldCard(session: TmuxSession, agent: string, draft?: string): Promise<void> {
  const heldPane = await session.waitForPane(
    (pane) =>
      pane.includes(`${agent} asks`) ||
      (pane.includes(`Message from ${agent}`) && (pane.includes("esc close") || pane.includes("↑↓ navigate"))),
    30_000,
  );
  if (draft && heldPane.includes(`${agent} asks`)) {
    expect(composerContains(heldPane, draft)).toBe(true);
  }
  await session.sendKeys("C-x");
}

describe.skipIf(!tmuxAvailable())("a subagent's wait shows in the view the person is on", () => {
  test(
    "S1: a refused request shows a card named for the subagent, and its cancel ends only that wait",
    async () => {
      let childCalls = 0;
      const childWaits = held();
      const mainBodies: string[] = [];
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await childWaits.promise;
            return refused();
          }
          mainBodies.push(body);
          if (!body.includes('"main_s1"')) {
            return toolCall("main_s1", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1_CHILD" } });
          }
          return text("main_s1_done", "WAIT_S1_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S1_CHILD_TASK");
          await session.waitForText("WAIT_S1_MAIN_DONE", 30_000);
          // Main's own draft is the state the cancel must leave alone.
          await session.sendLiteral("SWITCH_USER WAIT_S1_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S1_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "reviewer", "WAIT_S1_DRAFT");
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Open reviewer's screen") && pane.includes("Stop reviewer"),
            30_000,
          );
          expect(card).not.toContain("reviewer needs you");
          // The list's row says waiting, not needs you.
          await session.sendKeys("C-x");
          const list = await session.waitForPane((pane) => subagentRow("reviewer", "waiting").test(pane), 10_000);
          expect(list).not.toContain("reviewer needs you");
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
          // Esc on the card ends that subagent's wait, and nothing of main's.
          await session.sendKeys("Escape");
          const after = await session.waitForPane((pane) => !pane.includes("Open reviewer's screen"), 15_000);
          expect(composerContains(after, "WAIT_S1_DRAFT")).toBe(true);
          expect(childCalls).toBe(1);
          // Main may answer the subagent's turn ending; it never sends the draft.
          expect(mainBodies.some((body) => latestUserText(body).includes("WAIT_S1_DRAFT"))).toBe(false);
        },
      );
      expect(childCalls).toBe(1);
    },
    TIMEOUT,
  );

  test(
    "S1b: a slash list Esc hid on main stays hidden only on main, and the subagent the card opens shows its own list at every edit",
    async () => {
      const childWaits = held();
      // A list row is any line under the composer that names the command.
      const listRow = (pane: string, command: string) =>
        pane.split("\n").some((line) => !isComposerLine(line) && line.trimStart().startsWith(command));
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s1b"')) {
            return toolCall("main_s1b", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1B_CHILD" } });
          }
          return text("main_s1b_done", "WAIT_S1B_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER W");
          await session.waitForText("WAIT_S1B_MAIN_DONE", 30_000);
          for (const byte of "/mo") await session.sendLiteral(byte);
          await session.waitForPane((pane) => composerContains(pane, "/mo") && listRow(pane, "/model"), 10_000);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => composerContains(pane, "/mo") && !listRow(pane, "/model"), 10_000);

          childWaits.release();
          await openHeldCard(session, "reviewer", "/mo");
          const card = await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
          await session.sendKeys(cardDigit(card, "Open reviewer's screen"));
          // The subagent's footer names it: "reviewer ↓", or with a state.
          await session.waitForPane(
            (pane) => (pane.includes("reviewer \u2193") || pane.includes("reviewer \u00b7 ")) && !composerContains(pane, "/mo"),
            15_000,
          );

          // Each agent counts its own edits, so the subagent's text reaches
          // the count main's Esc saw within these steps. Its list shows at
          // every one of them.
          for (const byte of "/h") await session.sendLiteral(byte);
          await session.waitForPane((pane) => composerContains(pane, "/h") && listRow(pane, "/help"), 10_000);
          for (let step = 0; step < 20; step += 1) {
            await session.sendLiteral("e");
            await session.waitForPane((pane) => composerContains(pane, "/he") && listRow(pane, "/help"), 10_000);
            await session.sendKeys("BSpace");
            await session.waitForPane((pane) => !composerContains(pane, "/he") && listRow(pane, "/help"), 10_000);
          }
          await session.sendKeys("C-u");

          // Back on main, the subagent's wait shows its card again; Esc on
          // the card ends that wait and leaves main's draft (S1). Main's own
          // list is still hidden until main's next edit.
          await showAgent(session, "main");
          await openHeldCard(session, "reviewer", "/mo");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 10_000);
          await session.sendKeys("Escape");
          await session.waitForPane(
            (pane) => !pane.includes("Open reviewer's screen") && composerContains(pane, "/mo") && !listRow(pane, "/model"),
            15_000,
          );
          await session.sendLiteral("d");
          await session.waitForPane((pane) => composerContains(pane, "/mod") && listRow(pane, "/model"), 10_000);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S1c: a $ skill list shows on the screen of the agent whose draft has the $ word, at every switch",
    async () => {
      const childWaits = held();
      // The list's row for the skill; the composer only ever holds "$s1".
      const listShown = (pane: string) => pane.includes(S1C_SKILL);
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s1c"')) {
            return toolCall("main_s1c", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1C_CHILD" } });
          }
          return text("main_s1c_done", "WAIT_S1C_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER W");
          await session.waitForText("WAIT_S1C_MAIN_DONE", 30_000);
          await session.sendLiteral("MAIN_S1C $s1");
          await session.waitForPane((pane) => composerContains(pane, "MAIN_S1C $s1") && listShown(pane), 10_000);

          // The card opens the subagent's screen, whose draft is empty: no list.
          childWaits.release();
          await openHeldCard(session, "reviewer", "MAIN_S1C $s1");
          const card = await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
          await session.sendKeys(cardDigit(card, "Open reviewer's screen"));
          const arrived = await session.waitForPane(
            (pane) => pane.includes("WAIT_S1C_CHILD") && !pane.includes("Open reviewer's screen") && !composerContains(pane, "MAIN_S1C"),
            15_000,
          );
          expect(listShown(arrived)).toBe(false);
          await session.waitForPane((pane) => pane.includes("reviewer \u2193") || pane.includes("reviewer \u00b7 "), 10_000);

          // The subagent's own `$` word opens its list; Esc hides it there.
          await session.sendLiteral("CHILD_S1C $s1");
          await session.waitForPane((pane) => composerContains(pane, "CHILD_S1C $s1") && listShown(pane), 10_000);

          // Back on main, the subagent's wait shows its card again, and Esc
          // ends that wait (S1b). Main's draft shows its own list on its own word.
          await showAgent(session, "main");
          await openHeldCard(session, "reviewer", "MAIN_S1C $s1");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 10_000);
          await session.sendKeys("Escape");
          await session.waitForPane(
            (pane) => !pane.includes("Open reviewer's screen") && composerContains(pane, "MAIN_S1C $s1") && listShown(pane),
            15_000,
          );

          // Esc hides main's list; the subagent's draft still shows its own.
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => composerContains(pane, "MAIN_S1C $s1") && !listShown(pane), 10_000);
          await showAgent(session, "reviewer");
          await session.waitForPane((pane) => composerContains(pane, "CHILD_S1C $s1") && listShown(pane), 10_000);

          // Main's list stays hidden on return, until main's next edit.
          await showAgent(session, "main");
          await session.waitForPane((pane) => composerContains(pane, "MAIN_S1C $s1") && !listShown(pane), 10_000);
          await session.sendKeys("BSpace");
          await session.waitForPane((pane) => composerContains(pane, "MAIN_S1C $s") && listShown(pane), 10_000);
        },
        (home) => writeHostSwitchSkill(home, S1C_SKILL),
      );
    },
    TIMEOUT,
  );

  // A list on each agent's draft with the same text: main moves its highlight,
  // the card opens the subagent's screen, and the agent list brings main back.
  // Each list highlights only what the person did on that draft.
  const S1D_LISTS = [
    { list: "slash", typed: "/h", take: "Tab", row: (line: string) => line.startsWith("/") },
    { list: "file", typed: "@s1d", take: "Tab", row: (line: string) => line.startsWith("s1d-") },
    { list: "model", typed: "/model ", take: "Enter", row: (line: string) => /^[a-z]+\/[a-z0-9.-]+\b/.test(line) },
    // The subagent's wait card takes Enter on its screen, and no other key
    // takes a `$` row, so main's Enter takes it once main's card closed.
    { list: "skill", typed: "$sk", take: "", row: (line: string) => line.startsWith("sk-") },
  ] as const;
  // The skills the `$sk` list shows, in this order.
  const S1D_SKILLS = ["sk-alpha", "sk-beta", "sk-gamma"];
  for (const { list, typed, take, row } of S1D_LISTS) {
    test(
      `S1d: a ${list} list highlights only the row the person moved to on that agent's draft, through the card and the agent list`,
      async () => {
        const childWaits = held();
        // The list's rows under the composer, top to bottom, and which one
        // the list draws highlighted: in the selected row's bright color.
        // tmux writes a color only where it changes, so a row's color can
        // come from the line before it.
        const rows = (escapes: string) => {
          let bright = false;
          const found: { label: string; selected: boolean }[] = [];
          for (const line of escapes.split("\n")) {
            let plain = "";
            let selected: boolean | undefined;
            for (const part of line.split(/(\x1b\[[0-?]*[ -/]*[@-~])/)) {
              if (!part.startsWith("\x1b[")) {
                if (selected === undefined && part.trim() !== "") selected = bright;
                plain += part;
                continue;
              }
              if (!part.endsWith("m")) continue;
              const params = part.slice(2, -1).split(";");
              for (let i = 0; i < params.length; i += 1) {
                if (params[i] === "" || params[i] === "0" || params[i] === "39") bright = false;
                else if (params[i] === "38" && params[i + 1] === "5") {
                  bright = params[i + 2] === "255";
                  i += 2;
                }
              }
            }
            const trimmed = plain.trim();
            if (row(trimmed)) found.push({ label: trimmed.split(/\s+/)[0]!, selected: selected ?? false });
          }
          return found;
        };
        const waitForHighlight = async (wanted: (labels: string[], selected: string) => boolean) => {
          const deadline = Date.now() + 10_000;
          for (;;) {
            const shown = rows(await session.capturePaneEscapes());
            const selected = shown.find((line) => line.selected)?.label ?? "";
            if (shown.length >= 3 && wanted(shown.map((line) => line.label), selected)) return { labels: shown.map((line) => line.label), selected };
            if (Date.now() > deadline) throw new Error(`the ${list} list never showed the wanted highlight: ${JSON.stringify(shown)}`);
            await Bun.sleep(25);
          }
        };
        let session!: TmuxSession;
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              await childWaits.promise;
              return refused();
            }
            if (!body.includes('"main_s1d"')) {
              return toolCall("main_s1d", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1D_CHILD" } });
            }
            return text("main_s1d_done", "WAIT_S1D_MAIN_DONE");
          },
          async (started, context) => {
            session = started;
            for (const name of ["s1d-one.txt", "s1d-two.txt", "s1d-three.txt"]) writeFileSync(join(context.workspace, name), "s1d\n");
            await session.sendText("SWITCH_USER W");
            await session.waitForText("WAIT_S1D_MAIN_DONE", 30_000);
            await waitForSent(session, "reviewer");

            // The subagent's draft opens its list on its first row.
            await showAgent(session, "reviewer");
            await session.sendLiteral(typed);
            const first = (await waitForHighlight((labels, selected) => selected === labels[0])).labels[0]!;

            // Main's draft, with the same text, moves its highlight two rows down.
            await showAgent(session, "main");
            await session.sendLiteral(typed);
            await waitForHighlight((labels, selected) => selected === labels[0]);
            await session.sendKeys("Down");
            await waitForHighlight((labels, selected) => selected === labels[1]);
            await session.sendKeys("Down");
            const moved = (await waitForHighlight((labels, selected) => selected === labels[2])).selected;
            expect(moved).not.toBe(first);

            // The card opens the subagent's screen: its list shows its own
            // first row, and the key that takes a row takes that one.
            childWaits.release();
            await openHeldCard(session, "reviewer");
            const card = await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
            await session.sendKeys(cardDigit(card, "Open reviewer's screen"));
            await session.waitForPane((pane) => !pane.includes("Open reviewer's screen") && pane.includes("WAIT_S1D_CHILD") && !pane.includes("WAIT_S1D_MAIN_DONE"), 15_000);
            await waitForHighlight((_labels, selected) => selected === first);
            if (take) {
              await session.sendKeys(take);
              if (list === "model") {
                await session.waitForText(`Next turn will use ${first} (`, 10_000);
              } else {
                await session.waitForPane((pane) => composerContains(pane, list === "file" ? `@${first}` : first), 10_000);
              }
              const taken = await session.capturePane();
              expect(taken).not.toContain(list === "model" ? `Next turn will use ${moved} (` : `${list === "file" ? "@" : ""}${moved}`);
            }

            // Back on main through the agent list, past the card the wait
            // shows there, main's list shows the row the person moved to.
            await showAgent(session, "main");
            await openHeldCard(session, "reviewer");
            await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 10_000);
            await session.sendKeys("Escape");
            await session.waitForPane((pane) => !pane.includes("Open reviewer's screen"), 15_000);
            await waitForHighlight((_labels, selected) => selected === moved);
            if (list === "skill") {
              // The card's Esc arms the guard that drops the one Enter after
              // a card's answer (`dropEnterAfterCardAnswer`). Ctrl+E, with
              // the cursor already at the end of the line, spends it.
              await session.sendKeys("C-e");
              await session.sendKeys("Enter");
              await session.waitForPane((pane) => composerContains(pane, moved), 10_000);
            }
          },
          (home) => {
            if (list === "skill") for (const name of S1D_SKILLS) writeHostSwitchSkill(home, name);
          },
          false,
          {},
          {
            models: [
              { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
              { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
              { id: "openai/gpt-5-nano", type: "language", tags: ["tool-use"] },
            ],
          },
        );
      },
      TIMEOUT,
    );
  }

  test(
    "S1k: the card's Open screen closes main's /provider key field, so text typed on the subagent never becomes the profile's key",
    async () => {
      const childWaits = held();
      const profileKey = "fxsentinel-s1k-profile-key";
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s1k"')) {
            return toolCall("main_s1k", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1K_CHILD" } });
          }
          return text("main_s1k_done", "WAIT_S1K_MAIN_DONE");
        },
        async (session, context) => {
          const keyPath = join(context.home, ".fx", "api-key");
          await session.sendText("SWITCH_USER W");
          await session.waitForText("WAIT_S1K_MAIN_DONE", 30_000);
          await waitForSent(session, "reviewer");
          // Main opens the masked key field and starts a key there.
          await session.sendText("/provider vercel api-key new");
          await session.waitForText("Paste or type a key", 10_000);
          await session.sendLiteral("sk-half");

          // The card stays held behind the key field line; the first Ctrl+X opens it.
          childWaits.release();
          await openHeldCard(session, "reviewer");
          const card = await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
          await session.sendKeys(cardDigit(card, "Open reviewer's screen"));
          await session.waitForPane(
            (pane) => pane.includes("WAIT_S1K_CHILD") && (pane.includes("reviewer \u2193") || pane.includes("reviewer \u00b7 ")),
            15_000,
          );

          // The subagent's own `/help` and Enter open its own menu; no key saves.
          await session.sendText("/help");
          const typed = await session.waitForPane((pane) => pane.includes("Commands ") || pane.includes("Saved the API key"), 10_000);
          expect(typed).not.toContain("Saved the API key");
          expect(typed).not.toContain("Paste or type a key");
          expect(readFileSync(keyPath, "utf8")).toBe(profileKey);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes("Commands "), 10_000);

          // Main's key line went with its field, as Esc leaves it.
          await showAgent(session, "main");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 10_000);
          await session.sendKeys("Escape");
          const back = await session.waitForPane((pane) => !pane.includes("Open reviewer's screen"), 15_000);
          expect(composerContains(back, "/provider")).toBe(false);
          expect(back).not.toContain("Paste or type a key");
          expect(back).not.toContain("Saved the API key");
          expect(readFileSync(switchTrace, "utf8")).toContain("auth picker closed reason=agent_switched stage=api_key");
        },
        (home) => writeFileSync(join(home, ".fx", "api-key"), profileKey, { mode: 0o600 }),
        false,
        { FX_DISABLE_KEYCHAIN: "1" },
      );
    },
    TIMEOUT,
  );

  test(
    "S1m: Ctrl+X over the card that covers main's /provider key field closes the field with its line, so the agent list keeps no key line as main's draft",
    async () => {
      const childWaits = held();
      const profileKey = "fxsentinel-s1m-profile-key";
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s1m"')) {
            return toolCall("main_s1m", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1M_CHILD" } });
          }
          return text("main_s1m_done", "WAIT_S1M_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER W");
          await session.waitForText("WAIT_S1M_MAIN_DONE", 30_000);
          await waitForSent(session, "reviewer");
          await session.sendText("/provider vercel api-key new");
          await session.waitForText("Paste or type a key", 10_000);
          await session.sendLiteral("sk-half");

          // The card stays held behind the key field line; the first Ctrl+X opens it over the field.
          childWaits.release();
          await openHeldCard(session, "reviewer");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
          await session.sendKeys("C-x");
          const list = await session.waitForPane((pane) => pane.includes(LIST_HINT), 10_000);
          expect(list).not.toContain("Paste or type a key");

          // The list gives main's draft back as it closes: no key line.
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("Open reviewer's screen"), 10_000);
          await session.sendKeys("Escape");
          const back = await session.waitForPane((pane) => !pane.includes("Open reviewer's screen"), 15_000);
          expect(composerContains(back, "/provider")).toBe(false);
          expect(back).not.toContain("Paste or type a key");
          expect(readFileSync(join(context.home, ".fx", "api-key"), "utf8")).toBe(profileKey);
        },
        (home) => writeFileSync(join(home, ".fx", "api-key"), profileKey, { mode: 0o600 }),
        false,
        { FX_DISABLE_KEYCHAIN: "1" },
      );
    },
    TIMEOUT,
  );

  test(
    "S1n: the card's Open screen while main's key saves takes the key line out of main's draft, and the save's end leaves the subagent's composer alone",
    async () => {
      const childWaits = held();
      const keyCheck = held();
      const newKey = "fxsentinel-s1n-new-key";
      let checkStarted = false;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s1n"')) {
            return toolCall("main_s1n", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S1N_CHILD" } });
          }
          return text("main_s1n_done", "WAIT_S1N_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER W");
          await session.waitForText("WAIT_S1N_MAIN_DONE", 30_000);
          await waitForSent(session, "reviewer");
          // Main saves a key, and the Gateway's check of it waits.
          await session.sendText("/provider vercel api-key new");
          await session.waitForText("Paste or type a key", 10_000);
          await session.sendLiteral(newKey);
          await session.sendKeys("Enter");
          await session.waitForPane(() => checkStarted, 10_000);

          childWaits.release();
          await openHeldCard(session, "reviewer");
          const card = await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 30_000);
          await session.sendKeys(cardDigit(card, "Open reviewer's screen"));
          await session.waitForPane(
            (pane) => pane.includes("WAIT_S1N_CHILD") && (pane.includes("reviewer \u2193") || pane.includes("reviewer \u00b7 ")),
            15_000,
          );

          // The subagent's own `/provider` command, typed before the save ends.
          await session.sendLiteral("/provider vercel");
          await session.waitForPane((pane) => composerContains(pane, "/provider vercel"), 10_000);
          keyCheck.release();
          const saved = await session.waitForText("Saved the API key to profile file", 15_000);
          expect(composerContains(saved, "/provider vercel")).toBe(true);
          expect(readFileSync(join(context.home, ".fx", "api-key"), "utf8")).toBe(newKey);
          await session.sendKeys("C-u");
          await session.waitForPane((pane) => !composerContains(pane, "/provider vercel"), 10_000);

          // Main's draft lost the key line as the screen switched.
          await showAgent(session, "main");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 10_000);
          await session.sendKeys("Escape");
          const back = await session.waitForPane((pane) => !pane.includes("Open reviewer's screen"), 15_000);
          expect(composerContains(back, "/provider")).toBe(false);
          expect(back).not.toContain("Saving the key");
          expect(await session.captureFullScrollback()).not.toContain(newKey);
        },
        undefined,
        false,
        { FX_DISABLE_KEYCHAIN: "1" },
        {
          models: async (request) => {
            if (request.headers.get("authorization") === `Bearer ${newKey}`) {
              checkStarted = true;
              await keyCheck.promise;
            }
            return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
          },
        },
      );
    },
    TIMEOUT,
  );

  /**
   * Main starts the subagent `reviewer`, whose own request waits, then saves
   * a key from `/provider vercel api-key new` whose Gateway check waits until
   * `keyCheck.release()`. `run` goes on while the column says it saves.
   */
  const withHeldKeySave = async (
    tag: string,
    run: (session: TmuxSession, keyCheck: ReturnType<typeof held>, key: string) => Promise<void>,
  ) => {
    const childWaits = held();
    const keyCheck = held();
    const key = `fxsentinel-${tag}-new-key`;
    const upper = tag.toUpperCase();
    let checkStarted = false;
    await withFx(
      async (body) => {
        if (!isMainRequest(body)) {
          await childWaits.promise;
          return refused();
        }
        if (!body.includes(`"main_${tag}"`)) {
          return toolCall(`main_${tag}`, "subagent", { request: { action: "message", agent: "reviewer", message: `WAIT_${upper}_CHILD` } });
        }
        return text(`main_${tag}_done`, `WAIT_${upper}_MAIN_DONE`);
      },
      async (session, context) => {
        await session.sendText("SWITCH_USER W");
        await session.waitForText(`WAIT_${upper}_MAIN_DONE`, 30_000);
        await waitForSent(session, "reviewer");
        await session.sendText("/provider vercel api-key new");
        await session.waitForText("Paste or type a key", 10_000);
        await session.sendLiteral(key);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => checkStarted && pane.includes("Saving the key"), 10_000);
        await run(session, keyCheck, key);
        expect(readFileSync(join(context.home, ".fx", "api-key"), "utf8")).toBe(key);
        expect(await session.captureFullScrollback()).not.toContain(key);
        childWaits.release();
      },
      undefined,
      false,
      { FX_DISABLE_KEYCHAIN: "1" },
      {
        models: async (request) => {
          if (request.headers.get("authorization") === `Bearer ${key}`) {
            checkStarted = true;
            await keyCheck.promise;
          }
          return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
        },
      },
    );
  };

  test(
    "S1o: Ctrl+X while main's key saves, then Esc on the agent list, leaves no key line once the save ends",
    async () => {
      await withHeldKeySave("s1o", async (session, keyCheck) => {
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT), 10_000);
        await session.sendKeys("Escape");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT), 10_000);
        keyCheck.release();
        // The tick that writes the save's notice is the one that ends the
        // save, so the composer below is what that end left.
        const saved = await session.waitForText("Saved the API key to profile file", 15_000);
        expect(composerContains(saved, "/provider")).toBe(false);
        expect(saved).not.toContain("Saving the key");
      });
    },
    TIMEOUT,
  );

  test(
    "S1p: switching to the subagent from the agent list while main's key saves takes the key line out of main's draft",
    async () => {
      await withHeldKeySave("s1p", async (session, keyCheck) => {
        await session.sendKeys("C-x");
        await session.waitForPane((pane) => pane.includes(LIST_HINT), 10_000);
        await session.sendKeys("Down");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => !pane.includes(LIST_HINT) && pane.includes("WAIT_S1P_CHILD"), 15_000);
        keyCheck.release();
        await session.waitForText("Saved the API key to profile file", 15_000);

        await showAgent(session, "main");
        const back = await session.waitForPane((pane) => pane.includes("WAIT_S1P_MAIN_DONE"), 10_000);
        expect(composerContains(back, "/provider")).toBe(false);
        expect(back).not.toContain("Saving the key");
      });
    },
    TIMEOUT,
  );

  test(
    "S1q: Esc on the /provider list while main's key saves takes the key line out, and the save's end keeps the composer empty",
    async () => {
      await withHeldKeySave("s1q", async (session, keyCheck) => {
        await session.sendKeys("Escape");
        const closed = await session.waitForPane((pane) => !pane.includes("Saving the key"), 10_000);
        expect(composerContains(closed, "/provider")).toBe(false);
        keyCheck.release();
        const saved = await session.waitForText("Saved the API key to profile file", 15_000);
        expect(composerContains(saved, "/provider")).toBe(false);
      });
    },
    TIMEOUT,
  );

  test(
    "S2: the out-of-credits picker changes the subagent's model, and main's stays",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      let childCalls = 0;
      let childModel = "";
      let mainModel = "";
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return outOfCredits();
            return text("child_again", "WAIT_S2_CHILD_DONE");
          }
          if (!body.includes('"main_s2"')) {
            return toolCall("main_s2", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2_CHILD" } });
          }
          return text("main_s2_done", "WAIT_S2_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S2_TASK");
          // A quota wait also opens its picker, and a wait with a prompt shows
          // as the prompt: the same choices its own screen offers.
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && (pane.includes("Switch to another model") || pane.includes("Open payer's screen")),
            30_000,
          );
          expect(picker).not.toContain("payer needs you");
          const option = picker.includes("Switch to another model")
            ? cardDigit(picker, "Switch to another model")
            : cardDigit(picker, "Change model");
          await session.sendKeys(option);
          await session.waitForPane((pane) => pane.includes("/model"), 15_000);
          // The picker lists the catalog: the first entry is main's model, the
          // second the one this subagent takes.
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => pane.includes(`payer continues with ${secondModel} (effort: default, speed: normal)`),
            25_000,
          );
          // The wait resumes with the new model, as a new request.
          const childRequests = () => context.requests.filter((request) => request.body.includes("WAIT_S2_CHILD") && !isMainRequest(request.body));
          await until("the subagent's next request", () => childRequests().length >= 2, 30_000);
          // The request model rides a header, not the body.
          const childRequest = childRequests().at(-1);
          childModel = childRequest?.headers.get("ai-language-model-id") ?? "";
          expect(childModel).toBe(secondModel);
          // Main's own next turn keeps main's model. The gateway in this test
          // answers every later main turn with WAIT_S2_MAIN_DONE, so wait on
          // the request itself rather than a text only its first turn sends.
          const mainRequests = () => context.requests.filter((request) => isMainRequest(request.body));
          const mainBefore = mainRequests().length;
          await session.sendText("SWITCH_USER WAIT_S2_AFTER");
          await until("main's next request", () => mainRequests().length > mainBefore, 30_000);
          const mainRequest = mainRequests().at(-1);
          mainModel = mainRequest?.headers.get("ai-language-model-id") ?? "";
          expect(mainModel).toBe(FAKE_GATEWAY_MODEL);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childModel).toBe(secondModel);
      expect(mainModel).toBe(FAKE_GATEWAY_MODEL);
    },
    TIMEOUT,
  );

  test(
    "S2d: Ctrl+X right after the out-of-credits picker's Switch to another model gives way to the picker, and the draft comes back",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      const mainBodies: string[] = [];
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2D_CHILD_DONE");
          }
          mainBodies.push(body);
          if (!body.includes('"main_s2d"')) {
            return toolCall("main_s2d", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2D_CHILD" } });
          }
          return text("main_s2d_done", "WAIT_S2D_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2D_TASK");
          await session.waitForText("WAIT_S2D_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2D_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2D_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer", "WAIT_S2D_DRAFT");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          // The choice and Ctrl+X reach fx in one read, so the agent list opens
          // before the subagent's worker asks for the model picker.
          await session.sendKeys(`${cardDigit(picker, "Switch to another model")} C-x`);
          // The picker the choice asked for closes the list, and its query box
          // starts empty rather than in the list's search.
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes(LIST_HINT), 15_000);
          // Esc leaves the picker without a choice: draft returns and holds the card until Ctrl+X.
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(secondModel) && pane.includes("payer asks"), 15_000);
          await session.sendKeys("C-x");
          await session.waitForPane((pane) => !pane.includes(secondModel) && !pane.includes("Switch to another model") && pane.includes("Out of credits. What should fx do?"), 15_000);
          // Esc on the card ends the subagent's wait, and main's draft is back.
          await session.sendKeys("Escape");
          const after = await session.waitForPane((pane) => !pane.includes("Out of credits") && composerContains(pane, "SWITCH_USER WAIT_S2D_DRAFT"), 15_000);
          expect(after).not.toContain(LIST_HINT);
          expect(mainBodies.some((body) => latestUserText(body).includes("WAIT_S2D_DRAFT"))).toBe(false);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(1);
    },
    TIMEOUT,
  );

  test(
    "S2q: Switch to another model over the agent list and a $ draft shows the model picker, not the draft's skill list, and the picker takes the keys",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2Q_CHILD_DONE");
          }
          if (!body.includes('"main_s2q"')) {
            return toolCall("main_s2q", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2Q_CHILD" } });
          }
          return text("main_s2q_done", "WAIT_S2Q_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2Q_TASK");
          await session.waitForText("WAIT_S2Q_MAIN_DONE", 30_000);
          await session.sendLiteral("WAIT_S2Q_DRAFT $s1");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2Q_DRAFT $s1") && pane.includes(S1C_SKILL), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer", "WAIT_S2Q_DRAFT $s1");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          // As in S2d, the agent list opens over the draft before the picker
          // takes the composer, and closing it gives the `$` draft back.
          await session.sendKeys(`${cardDigit(picker, "Switch to another model")} C-x`);
          await session.waitForPane(
            (pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes(LIST_HINT) && !pane.includes(S1C_SKILL),
            15_000,
          );
          // Down and Enter reach the model picker, not a skill list.
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2Q_DRAFT $s1"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        (home) => writeHostSwitchSkill(home, S1C_SKILL),
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S2e: the out-of-credits picker's Switch to another model closes the help a /help shortcut opened, and Enter picks a model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2E_CHILD_DONE");
          }
          if (!body.includes('"main_s2e"')) {
            return toolCall("main_s2e", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2E_CHILD" } });
          }
          return text("main_s2e_done", "WAIT_S2E_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2E_TASK");
          await session.waitForText("WAIT_S2E_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2E_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2E_DRAFT"), 10_000);
          // The key bound to /help opens help and keeps the draft.
          await session.sendKeys("F8");
          await session.waitForPane((pane) => /Commands \d+/.test(pane), 10_000);
          childWaits.release();
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          // The picker closes help, so its query box shows the catalog and
          // not help's list searching `/model`.
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !/Commands \d+/.test(pane), 15_000);
          // Enter reaches the picker, not help, and the draft comes back.
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await session.waitForPane((pane) => composerContains(pane, "SWITCH_USER WAIT_S2E_DRAFT"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        (home) => {
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", shortcuts: { F8: "/help" } }));
        },
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2e (300-byte model): a 300-byte model picked while a subagent waits is the model its next request uses",
    async () => {
      const secondModel = `openai/${"m".repeat(293)}`;
      expect(secondModel.length).toBe(300);
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2EL_CHILD_DONE");
          }
          if (!body.includes('"main_s2el"')) {
            return toolCall("main_s2el", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2EL_CHILD" } });
          }
          return text("main_s2el_done", "WAIT_S2EL_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S2EL_TASK");
          await session.waitForText("WAIT_S2EL_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2EL_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2EL_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer", "WAIT_S2EL_DRAFT");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          await session.waitForPane((pane) => pane.includes(secondModel.slice(0, 20)) && /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2EL_DRAFT"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
          const childRequests = context.requests.filter((request) => !isMainRequest(request.body));
          expect(childRequests[1]?.headers.get("ai-language-model-id")).toBe(secondModel);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2f: the out-of-credits picker's Switch to another model closes the session picker open on main's screen, and Enter picks a model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2F_CHILD_DONE");
          }
          if (!body.includes('"main_s2f"')) {
            return toolCall("main_s2f", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2F_CHILD" } });
          }
          return text("main_s2f_done", "WAIT_S2F_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2F_TASK");
          await session.waitForText("WAIT_S2F_MAIN_DONE", 30_000);
          await session.sendText("/resume");
          await session.waitForPane((pane) => pane.includes("Sessions"), 10_000);
          childWaits.release();
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          // The subagent's worker opens the picker while main is on screen, so
          // the session picker it closes is main's.
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes("Sessions"), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2g: the refused request card's Change model closes the help a /help shortcut opened, and Enter picks a model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(refused);
            return text("child_again", "WAIT_S2G_CHILD_DONE");
          }
          if (!body.includes('"main_s2g"')) {
            return toolCall("main_s2g", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2G_CHILD" } });
          }
          return text("main_s2g_done", "WAIT_S2G_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2G_TASK");
          await session.waitForText("WAIT_S2G_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2G_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2G_DRAFT"), 10_000);
          await session.sendKeys("F8");
          await session.waitForPane((pane) => /Commands \d+/.test(pane), 10_000);
          childWaits.release();
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
            30_000,
          );
          // The card's own picker closes help, as a worker's picker does.
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !/Commands \d+/.test(pane), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`refuser continues with ${secondModel}`), 25_000);
          await session.waitForPane((pane) => composerContains(pane, "SWITCH_USER WAIT_S2G_DRAFT"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        (home) => {
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", shortcuts: { F8: "/help" } }));
        },
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2h: the out-of-credits picker's Switch to another model closes the /status panel a shortcut opened, and Enter picks a model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2H_CHILD_DONE");
          }
          if (!body.includes('"main_s2h"')) {
            return toolCall("main_s2h", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2H_CHILD" } });
          }
          return text("main_s2h_done", "WAIT_S2H_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2H_TASK");
          await session.waitForText("WAIT_S2H_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2H_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2H_DRAFT"), 10_000);
          // The key bound to /status opens its panel in place of the composer.
          await session.sendKeys("F8");
          await session.waitForPane((pane) => pane.includes("Status") && !composerContains(pane, "WAIT_S2H_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          // The picker closes the panel, so its query box and catalog show.
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await session.waitForPane((pane) => composerContains(pane, "SWITCH_USER WAIT_S2H_DRAFT"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        (home) => {
          writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", shortcuts: { F8: "/status" } }));
        },
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2i: the out-of-credits picker's Switch to another model closes /fork on main's screen, and Enter picks a model instead of forking",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2I_CHILD_DONE");
          }
          if (!body.includes('"main_s2i"')) {
            return toolCall("main_s2i", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2I_CHILD" } });
          }
          return text("main_s2i_done", "WAIT_S2I_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2I_TASK");
          await session.waitForText("WAIT_S2I_MAIN_DONE", 30_000);
          await session.sendText("/fork");
          await session.waitForPane((pane) => pane.includes("enter fork"), 10_000);
          childWaits.release();
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes("enter fork"), 15_000);
          // Enter is the picker's, so the session is not forked.
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2j: the out-of-credits picker's Switch to another model closes the skill list a typed $ opened, and the draft comes back",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2J_CHILD_DONE");
          }
          if (!body.includes('"main_s2j"')) {
            return toolCall("main_s2j", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2J_CHILD" } });
          }
          return text("main_s2j_done", "WAIT_S2J_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2J_TASK");
          await session.waitForText("WAIT_S2J_MAIN_DONE", 30_000);
          await session.sendLiteral("WAIT_S2J_DRAFT $");
          await session.waitForPane((pane) => pane.includes("s2j-skill") && composerContains(pane, "WAIT_S2J_DRAFT $"), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer", "WAIT_S2J_DRAFT $");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          // The picker replaced the `$` the list read, so the list closes.
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes("s2j-skill"), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2J_DRAFT $"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        (home) => {
          mkdirSync(join(home, ".fx", "skills", "s2j-skill"), { recursive: true });
          writeFileSync(join(home, ".fx", "skills", "s2j-skill", "SKILL.md"), "---\nname: s2j-skill\ndescription: A skill for S2j\n---\nHello\n");
        },
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2k: the out-of-credits picker's Switch to another model over an open Ctrl+P picker opens the subagent's picker, and the draft comes back",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(outOfCredits);
            return text("child_again", "WAIT_S2K_CHILD_DONE");
          }
          if (!body.includes('"main_s2k"')) {
            return toolCall("main_s2k", "subagent", { request: { action: "message", agent: "payer", message: "WAIT_S2K_CHILD" } });
          }
          return text("main_s2k_done", "WAIT_S2K_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2K_TASK");
          await session.waitForText("WAIT_S2K_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S2K_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2K_DRAFT"), 10_000);
          // Ctrl+P sets the draft aside, and its catalog searches "mini".
          await session.sendKeys("C-p");
          await session.waitForPane((pane) => pane.includes("Models") && pane.includes(secondModel), 10_000);
          await session.sendLiteral("mini");
          await session.waitForPane((pane) => composerContains(pane, "mini"), 10_000);
          childWaits.release();
          await openHeldCard(session, "payer", "mini");
          const picker = await session.waitForPane(
            (pane) => pane.includes("Out of credits. What should fx do?") && pane.includes("Switch to another model"),
            30_000,
          );
          await session.sendKeys(cardDigit(picker, "Switch to another model"));
          // The Ctrl+P catalog gives way to the subagent's own picker.
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes("Models "), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`payer continues with ${secondModel}`), 25_000);
          // The draft comes back, not the catalog's query.
          await session.waitForPane((pane) => composerContains(pane, "SWITCH_USER WAIT_S2K_DRAFT"), 15_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2l: the refused request card over an open /login sign-in takes its keys, and Change model closes the sign-in and picks a model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const issuer = startFakeIssuer({ pendingDeviceSignIn: true });
      const childWaits = held();
      let childCalls = 0;
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              childCalls += 1;
              if (childCalls === 1) return childWaits.promise.then(refused);
              return text("child_again", "WAIT_S2L_CHILD_DONE");
            }
            if (!body.includes('"main_s2l"')) {
              return toolCall("main_s2l", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2L_CHILD" } });
            }
            return text("main_s2l_done", "WAIT_S2L_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER WAIT_S2L_TASK");
            await session.waitForText("WAIT_S2L_MAIN_DONE", 30_000);
            await session.sendText("/login");
            await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), 10_000);
            await session.sendKeys("Enter");
            await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), 10_000);
            await session.sendKeys("Enter");
            // The sign-in waits for a browser approval that never comes.
            await session.waitForPane((pane) => pane.includes("TEST-CODE"), 15_000);
            childWaits.release();
            const card = await session.waitForPane(
              (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
              30_000,
            );
            // The card shows over the sign-in, so its keys are the card's.
            await session.sendKeys(cardDigit(card, "Change model"));
            await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane) && !pane.includes("TEST-CODE"), 15_000);
            await session.sendKeys("Down");
            await session.sendKeys("Enter");
            await session.waitForPane((pane) => pane.includes(`refuser continues with ${secondModel}`), 25_000);
            await until("the subagent's next request", () => childCalls >= 2, 30_000);
            // The sign-in the picker closed is on record.
            expect(readFileSync(switchTrace, "utf8")).toContain("auth picker closed reason=card_model_picker");
          },
          undefined,
          false,
          {
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          },
          {
            models: [
              { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
              { id: secondModel, type: "language", tags: ["tool-use"] },
            ],
          },
        );
      } finally {
        issuer.stop();
      }
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2n: a paste over the refused request card on an open /login sign-in never answers the card",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const issuer = startFakeIssuer({ pendingDeviceSignIn: true });
      const childWaits = held();
      let childCalls = 0;
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              childCalls += 1;
              if (childCalls === 1) return childWaits.promise.then(refused);
              return text("child_again", "WAIT_S2N_CHILD_DONE");
            }
            if (!body.includes('"main_s2n"')) {
              return toolCall("main_s2n", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2N_CHILD" } });
            }
            return text("main_s2n_done", "WAIT_S2N_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER WAIT_S2N_TASK");
            await session.waitForText("WAIT_S2N_MAIN_DONE", 30_000);
            await session.sendText("/login");
            await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), 10_000);
            await session.sendKeys("Enter");
            await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), 10_000);
            await session.sendKeys("Enter");
            await session.waitForPane((pane) => pane.includes("TEST-CODE"), 15_000);
            childWaits.release();
            const card = await session.waitForPane(
              (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser"),
              30_000,
            );
            // Typed, this digit and Enter would stop the subagent. Pasted,
            // they are text, which the card drops.
            await session.pasteText(`${cardDigit(card, "Stop refuser")}\r`);
            // The card still takes its own keys after the paste, so the
            // paste answered nothing.
            await session.sendKeys(cardDigit(card, "Change model"));
            await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane), 15_000);
            await session.sendKeys("Down");
            await session.sendKeys("Enter");
            await session.waitForPane((pane) => pane.includes(`refuser continues with ${secondModel}`), 25_000);
            await until("the subagent's next request", () => childCalls >= 2, 30_000);
            expect(await session.capturePane()).not.toContain("refuser was cancelled");
          },
          undefined,
          false,
          {
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
          },
          {
            models: [
              { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
              { id: secondModel, type: "language", tags: ["tool-use"] },
            ],
          },
        );
      } finally {
        issuer.stop();
      }
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  // Opens /login, then vercel, then api-key, then `new`: the key field.
  async function openKeyField(session: TmuxSession): Promise<void> {
    await session.sendText("/login");
    await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), 10_000);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), 10_000);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("new · paste a key"), 10_000);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("Paste or type a key"), 10_000);
  }

  const pasteHex = (seq: string) => Array.from(Buffer.from(seq), (b) => b.toString(16).padStart(2, "0"));

  test(
    "S2o: a key-field paste whose first read holds Ctrl+C answers no card that shows before its second read",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(refused);
            return text("child_again", "WAIT_S2O_CHILD_DONE");
          }
          if (!body.includes('"main_s2o"')) {
            return toolCall("main_s2o", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2O_CHILD" } });
          }
          return text("main_s2o_done", "WAIT_S2O_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2O_TASK");
          await session.waitForText("WAIT_S2O_MAIN_DONE", 30_000);
          await openKeyField(session);
          // The first read of the paste ends on a Ctrl+C, which typed would
          // close the key field. Pasted, it is text.
          await session.sendHexBytes(pasteHex("\x1b[200~ab\x03"));
          childWaits.release();
          // Under the typing gate, the card stays held while the paste is active.
          const cardShows = (pane: string) =>
            pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser");
          let heldPane: string | null = null;
          while (heldPane === null) {
            heldPane = await session.waitForPane((pane) => pane.includes("refuser asks"), 300).catch(() => null);
            if (heldPane === null) await session.sendHexBytes(pasteHex("x"));
          }
          expect(cardShows(heldPane)).toBe(false);
          // Finish the paste with the Stop-refuser digit (5) and Enter; neither answers the held card.
          await session.sendHexBytes(pasteHex("5\r\x1b[201~"));
          await openHeldCard(session, "refuser");
          const card = await session.waitForPane(cardShows, 15_000);
          expect(cardDigit(card, "Stop refuser")).toBe("5");
          // The card still takes its own keys after the paste, so the paste
          // answered nothing.
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`refuser continues with ${secondModel}`), 25_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
          expect(await session.capturePane()).not.toContain("refuser was cancelled");
        },
        undefined,
        false,
        { FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1" },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2p: a key-field paste that never ends stops after a second, and a later card takes typed keys",
    async () => {
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(refused);
            return text("child_again", "WAIT_S2P_CHILD_DONE");
          }
          if (!body.includes('"main_s2p"')) {
            return toolCall("main_s2p", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2P_CHILD" } });
          }
          return text("main_s2p_done", "WAIT_S2P_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2P_TASK");
          await session.waitForText("WAIT_S2P_MAIN_DONE", 30_000);
          await openKeyField(session);
          // The end marker never comes, and a Kitty Esc inside the paste is
          // text, so it closes nothing.
          await session.sendHexBytes(pasteHex("\x1b[200~ab\x1b[27u"));
          await session.waitForPane((pane) => pane.includes("The paste stopped before it finished"), 10_000);
          // What the paste might still send is dropped until a second quiet
          // stall, so the card's digit waits for that drop to end.
          await until("the stalled paste's late drop to end", () =>
            traceHas(switchTrace, "sign-in paste late input dropped bytes=0 reason=stalled"), 10_000);
          childWaits.release();
          await openHeldCard(session, "refuser");
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser"),
            30_000,
          );
          await session.sendKeys(cardDigit(card, "Stop refuser"));
          await session.waitForPane((pane) => pane.includes("refuser was cancelled"), 15_000);
        },
        undefined,
        false,
        { FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1" },
      );
      expect(childCalls).toBe(1);
    },
    TIMEOUT,
  );

  test(
    "S2m: Change model over the /login key field closes it and gives back an empty composer, not its command line",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return childWaits.promise.then(refused);
            return text("child_again", "WAIT_S2M_CHILD_DONE");
          }
          if (!body.includes('"main_s2m"')) {
            return toolCall("main_s2m", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2M_CHILD" } });
          }
          return text("main_s2m_done", "WAIT_S2M_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S2M_TASK");
          await session.waitForText("WAIT_S2M_MAIN_DONE", 30_000);
          await session.sendText("/login");
          await session.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), 10_000);
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), 10_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          // The test's own gateway key is listed first; `new` opens the field.
          await session.waitForPane((pane) => pane.includes("new · paste a key"), 10_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes("Paste or type a key"), 10_000);
          // Typed, not sent: the field stays open with a half-typed key.
          await session.sendLiteral("S2MSECRET");
          await session.waitForPane((pane) => !pane.includes("Paste or type a key"), 10_000);
          childWaits.release();
          await openHeldCard(session, "refuser");
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
            30_000,
          );
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => pane.includes(secondModel) && /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          const after = await session.waitForPane((pane) => pane.includes(`refuser continues with ${secondModel}`), 25_000);
          await until("the subagent's next request", () => childCalls >= 2, 30_000);
          // Esc on the key field leaves an empty composer; so does the pick.
          const composer = await session.waitForPane((pane) => /^┃ *$/m.test(pane), 10_000);
          expect(composer).not.toContain("/login vercel api-key");
          expect(composer).not.toContain("No matching providers");
          expect(after + composer).not.toContain("S2MSECRET");
          expect(readFileSync(switchTrace, "utf8")).toContain("auth picker closed reason=card_model_picker stage=api_key");
        },
        undefined,
        false,
        { FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1" },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S2b: the card's Change model for a refused request changes the subagent's model",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      let childCalls = 0;
      let childModel = "";
      let mainModel = "";
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) {
              // The card shows only after the person's draft is in place.
              await childWaits.promise;
              return refused();
            }
            return text("child_again", "WAIT_S2B_CHILD_DONE");
          }
          if (!body.includes('"main_s2b"')) {
            return toolCall("main_s2b", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2B_CHILD" } });
          }
          return text("main_s2b_done", "WAIT_S2B_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S2B_TASK");
          await session.waitForText("WAIT_S2B_MAIN_DONE", 30_000);
          // Main's own draft is in the composer before the card takes the keys.
          await session.sendLiteral("WAIT_S2B_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2B_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "refuser", "WAIT_S2B_DRAFT");
          // A refused wait shows the card, and its "Change model" opens the
          // picker for that subagent.
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
            30_000,
          );
          expect(card).not.toContain("refuser needs you");
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => pane.includes("/model"), 15_000);
          // One Enter picks the row: the card's guard holds no Enter the
          // picker wants.
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => pane.includes(`refuser continues with ${secondModel} (effort: default, speed: normal)`),
            25_000,
          );
          // The wait resumes with the new model, as a new request.
          const childRequests = () => context.requests.filter((request) => request.body.includes("WAIT_S2B_CHILD") && !isMainRequest(request.body));
          await until("the subagent's next request", () => childRequests().length >= 2, 30_000);
          // The request model rides a header, not the body.
          const childRequest = childRequests().at(-1);
          childModel = childRequest?.headers.get("ai-language-model-id") ?? "";
          expect(childModel).toBe(secondModel);
          // The choice cost the person nothing they typed.
          expect(composerContains(await session.capturePane(), "WAIT_S2B_DRAFT")).toBe(true);
          // Main's own next turn keeps main's model; the draft typed beside it
          // rides along in the prompt.
          const mainRequests = () => context.requests.filter((request) => isMainRequest(request.body));
          const mainBefore = mainRequests().length;
          await session.sendText("SWITCH_USER WAIT_S2B_AFTER");
          await until("main's next request", () => mainRequests().length > mainBefore, 30_000);
          const mainRequest = mainRequests().at(-1);
          mainModel = mainRequest?.headers.get("ai-language-model-id") ?? "";
          expect(mainModel).toBe(FAKE_GATEWAY_MODEL);
          expect(mainRequest?.body.includes("WAIT_S2B_DRAFT")).toBe(true);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(childModel).toBe(secondModel);
      expect(mainModel).toBe(FAKE_GATEWAY_MODEL);
    },
    TIMEOUT,
  );

  // Main's fast mode and the subagent's own differ. Stepping back from the
  // picker's speed stage shows the speed of the agent the picker changes, the
  // subagent, not the one on screen.
  async function stepBackFromSubagentSpeed(mainFastOn: boolean, subagentFastOn: boolean) {
    const pickedModel = "openai/test-picked-model";
    const bolt = "\u26a1";
    const pickerModel = (id: string) => ({
      id,
      type: "language" as const,
      owned_by: "openai",
      tags: ["tool-use", "reasoning"],
      reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
      pricing: {
        service_tiers: {
          priority: { input: "0.00003", output: "0.00015" },
          ultrafast: { input: "0.00006", output: "0.0003" },
        },
      },
    });
    const pickerStatusLine = (pane: string) => pane.split("\n").filter((line) => line.includes("test-picked-model")).at(-1) ?? "";
    const childWaits = held();
    let childCalls = 0;
    await withFx(
      async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) {
            await childWaits.promise;
            return refused();
          }
          return text("child_again", "WAIT_S2D_CHILD_DONE");
        }
        if (!body.includes('"main_s2d"')) {
          return toolCall("main_s2d", "subagent", { request: { action: "message", agent: "refuser", message: "WAIT_S2D_CHILD" } });
        }
        return text("main_s2d_done", "WAIT_S2D_MAIN_DONE");
      },
      async (session, context) => {
        await session.sendText("SWITCH_USER WAIT_S2D_TASK");
        await session.waitForText("WAIT_S2D_MAIN_DONE", 30_000);
        // Main turns fast on after its subagent starts, so the subagent keeps the mode it started with.
        if (mainFastOn) {
          await session.sendText("/fast on");
          await session.waitForPane((pane) => pane.includes("fast: on"), 15_000);
        }
        if (subagentFastOn) {
          // The subagent's own screen turns its fast mode on while its first request waits.
          await waitForSent(session, "refuser");
          await showAgent(session, "refuser");
          // The subagent's own screen shows no "fast: on" before its own /fast on.
          expect(await session.capturePane()).not.toContain("fast: on");
          await session.sendText("/fast on");
          await session.waitForPane((pane) => pane.includes("fast: on"), 15_000);
          await showAgent(session, "main");
        }
        childWaits.release();
        const card = await session.waitForPane(
          (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
          30_000,
        );
        await session.sendKeys(cardDigit(card, "Change model"));
        await session.waitForPane((pane) => composerContains(pane, "/model"), 15_000);
        await session.sendLiteral("test-picked-model");
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("default") && pane.includes("high") && pane.includes("xhigh"), 15_000);
        // Enter takes the level and opens the speed stage.
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("ultrafast") && pane.includes("normal") && pane.includes("fast"), 15_000);
        await session.sendKeys("Left");
        const backPane = await session.waitForPane(
          (pane) => pane.includes("default") && pane.includes("high") && pane.includes("xhigh") && !pane.includes("ultrafast"),
          15_000,
        );
        // The step back shows the subagent's speed.
        expect(pickerStatusLine(backPane).includes(bolt)).toBe(subagentFastOn);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes("ultrafast"), 15_000);
        await session.sendKeys("Enter");
        await session.waitForPane((pane) => pane.includes(`refuser continues with ${pickedModel}`), 25_000);
        const childRequests = () => context.requests.filter((request) => request.body.includes("WAIT_S2D_CHILD") && !isMainRequest(request.body));
        await until("the subagent's retry", () => childRequests().length >= 2, 30_000);
        // The subagent's refused request and its one retry are the only requests it makes.
        expect(childRequests().length).toBe(2);
        expect(childRequests().at(-1)?.headers.get("ai-language-model-id")).toBe(pickedModel);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        const status = session.paneStatus();
        expect(status.dead).toBe(true);
        expect(status.status).toBe(0);
        expect(readFileSync(context.stderrPath!, "utf8")).toBe("");
      },
      undefined,
      false,
      {},
      { models: [pickerModel(FAKE_GATEWAY_MODEL), pickerModel(pickedModel)] },
      "",
      true,
    );
  }

  test(
    "wait card: stepping back from a subagent's speed stage shows the subagent's fast mode, not main's (main on, subagent off)",
    async () => {
      await stepBackFromSubagentSpeed(true, false);
    },
    TIMEOUT,
  );

  test(
    "wait card: stepping back from a subagent's speed stage shows the subagent's fast mode, not main's (main off, subagent on)",
    async () => {
      await stepBackFromSubagentSpeed(false, true);
    },
    TIMEOUT,
  );

  // Main and the subagent run different models. The subagent's refused request
  // raises the wait card, and its "Change model" picker marks the subagent's
  // model, not main's, so Enter after the card's Enter guard window retries the
  // subagent on its own model.
  async function changeModelAnchorsOnSubagent(
    agent: string,
    childModel: string,
    models: Array<{ id: string; type: "language"; tags: string[] }>,
    expectation: { mainRow: "listed" } | { mainRow: "absent"; rowAboveChild: string },
  ) {
    const marker = `WAIT_ANCHOR_${agent.toUpperCase()}`;
    const plain = (line: string) => line.replace(/\x1b\[[0-9;]*m/g, "");
    let childCalls = 0;
    await withFx(
      async (body) => {
        if (!isMainRequest(body)) {
          childCalls += 1;
          if (childCalls === 1) return refused();
          return text(`child_anchor_${agent}`, `${marker}_DONE`);
        }
        if (!body.includes(`"main_${agent}"`)) {
          return toolCall(`main_${agent}`, "subagent", { request: { action: "message", agent, model: childModel, message: marker } });
        }
        return text(`main_${agent}_done`, `${marker}_MAIN_DONE`);
      },
      async (session, context) => {
        await session.sendText(`SWITCH_USER ${marker}_TASK`);
        await session.waitForText(`${marker}_MAIN_DONE`, 30_000);
        const card = await session.waitForPane(
          (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes(`Open ${agent}'s screen`) && pane.includes("Change model"),
          30_000,
        );
        await session.sendKeys(cardDigit(card, "Change model"));
        await session.waitForPane((pane) => composerContains(pane, "/model") && pane.includes(childModel), 15_000);
        const picker = (await session.capturePaneEscapes()).split("\n");
        const isModelRow = (line: string) => models.some((model) => plain(line).trim() === model.id);
        const childIndex = picker.findIndex((line) => plain(line).trim() === childModel);
        expect(childIndex).toBeGreaterThanOrEqual(0);
        expect(picker[childIndex]?.includes("\x1b[1m")).toBe(true);
        const mainIndex = picker.findIndex((line) => plain(line).trim() === FAKE_GATEWAY_MODEL);
        if (expectation.mainRow === "listed") {
          expect(mainIndex).toBeGreaterThanOrEqual(0);
          expect(picker[mainIndex]?.includes("\x1b[1m")).toBe(false);
        } else {
          expect(mainIndex).toBe(-1);
          expect(picker.filter(isModelRow).at(-1)).toBe(picker[childIndex]);
          expect(plain(picker[childIndex - 1] ?? "").trim()).toBe(expectation.rowAboveChild);
        }
        // No event announces the end of the card's Enter guard window (500 ms
        // from its answer, gesture_state.escape_clear_window_ms), and the
        // picker stays open meanwhile, so real time must pass before a
        // deliberate Enter can pick its row.
        await Bun.sleep(800);
        await session.sendKeys("Enter");
        const childRequests = () => context.requests.filter((request) => request.body.includes(marker) && !isMainRequest(request.body));
        await until(`${agent}'s retry`, () => childRequests().length >= 2, 30_000);
        expect(childRequests()[0]?.headers.get("ai-language-model-id")).toBe(childModel);
        expect(childRequests()[1]?.headers.get("ai-language-model-id")).toBe(childModel);
        await session.sendText("/quit");
        expect(await session.waitForSessionEnd(15_000)).toBe(true);
        const status = session.paneStatus();
        expect(status.dead).toBe(true);
        expect(status.status).toBe(0);
        expect(readFileSync(context.stderrPath!, "utf8")).toBe("");
      },
      undefined,
      false,
      {},
      { models },
      "",
      true,
    );
  }

  test(
    "wait card: Change model opens on the subagent's model, and Enter after the guard window retries the subagent on it",
    async () => {
      await changeModelAnchorsOnSubagent(
        "lister",
        "openai/gpt-5-mini",
        [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
          { id: "openai/test-other-model", type: "language", tags: ["tool-use"] },
        ],
        { mainRow: "listed" },
      );
    },
    TIMEOUT,
  );

  test(
    "wait card: Change model opens on the subagent's model when it is past the first 32 models",
    async () => {
      await changeModelAnchorsOnSubagent(
        "tailer",
        "test/filler-33",
        [
          { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          ...Array.from({ length: 34 }, (_, index) => ({
            id: `test/filler-${String(index).padStart(2, "0")}`,
            type: "language" as const,
            tags: ["tool-use"],
          })),
        ],
        { mainRow: "absent", rowAboveChild: "test/filler-29" },
      );
    },
    TIMEOUT,
  );

  test(
    "S2c: a model picked for one wait does not decide a later request, and the subagent's latest choice wins",
    async () => {
      const picked = "openai/gpt-5-mini";
      const latest = FAKE_GATEWAY_MODEL;
      let firstTaskRefused = false;
      let secondTaskRefused = false;
      let childModels: Array<string | null> = [];
      let mainModel = "";
      // The card shows only after the person's draft is in place.
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            const secondTask = latestUserText(body).includes("WAIT_S2C_CHILD2");
            if (!secondTask && !firstTaskRefused) {
              await childWaits.promise;
              firstTaskRefused = true;
              return refused();
            }
            if (secondTask && !secondTaskRefused) {
              secondTaskRefused = true;
              return refused();
            }
            return text("child_done", "WAIT_S2C_CHILD_DONE");
          }
          // Main's own turn under the first task starts the reviewer's task;
          // a later message to main starts the second task.
          if (latestUserText(body).includes("WAIT_S2C_SECOND") && !body.includes('"main_s2c2"')) {
            return toolCall("main_s2c2", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S2C_CHILD2" } });
          }
          if (!body.includes('"main_s2c1"')) {
            return toolCall("main_s2c1", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S2C_CHILD" } });
          }
          return text("main_s2c_done", "WAIT_S2C_MAIN_DONE");
        },
        async (session, context) => {
          const childRequests = (marker: string) =>
            context.requests.filter((request) => request.body.includes(marker) && !isMainRequest(request.body));
          const mainRequests = () => context.requests.filter((request) => isMainRequest(request.body));
          await session.sendText("SWITCH_USER WAIT_S2C_TASK");
          await session.waitForText("WAIT_S2C_MAIN_DONE", 30_000);
          // Main's own draft is in the composer before the card takes the keys.
          await session.sendLiteral("WAIT_S2C_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2C_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "reviewer", "WAIT_S2C_DRAFT");
          const first = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Open reviewer's screen") && pane.includes("Change model"),
            30_000,
          );
          expect(first).not.toContain("reviewer needs you");
          await session.sendKeys(cardDigit(first, "Change model"));
          await session.waitForPane((pane) => pane.includes("/model"), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes(`reviewer continues with ${picked} (effort: default, speed: normal)`), 25_000);
          await until("the picked model on the wait's continue", () => childRequests("WAIT_S2C_CHILD").at(-1)?.headers.get("ai-language-model-id") === picked, 30_000);
          // The card leaves with the wait, and the draft is back: its Enter
          // sends main's own next turn, which keeps main's model.
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S2C_DRAFT"), 20_000);
          const mainBefore = mainRequests().length;
          await session.sendKeys("Enter");
          await until("main's next request", () => mainRequests().length > mainBefore, 30_000);
          expect(mainRequests().at(-1)?.headers.get("ai-language-model-id")).toBe(latest);
          // The person picks a model on the subagent's own screen.
          await showAgent(session, "reviewer");
          await session.sendText(`/model ${latest}`);
          await session.sendKeys("Enter");
          await showAgent(session, "main");
          // Main sends the second task; the reviewer's first request for it is
          // refused, and the person presses Retry on main's card.
          await session.sendText("SWITCH_USER WAIT_S2C_SECOND");
          const second = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Open reviewer's screen"),
            30_000,
          );
          await session.sendKeys(cardDigit(second, "Retry"));
          await until("the second task's retry", () => childRequests("WAIT_S2C_CHILD2").length >= 2, 30_000);
          childModels = childRequests("WAIT_S2C_CHILD2").map((request) => request.headers.get("ai-language-model-id"));
          mainModel = mainRequests().at(-1)?.headers.get("ai-language-model-id") ?? "";
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: picked, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      // The second task's own request runs on the person's latest choice, and
      // its Retry keeps it: the model picked for the first wait is not used.
      expect(childModels[0]).toBe(latest);
      expect(childModels[1]).toBe(latest);
      expect(mainModel).toBe(latest);
    },
    TIMEOUT,
  );

  test(
    "S3: a sign-in card signs in for that subagent, and main's composer is not submitted",
    async () => {
      const issuer = startFakeIssuer({ refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
      let mainSubmits = 0;
      const childWaits = held();
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              await childWaits.promise;
              return unauthorized();
            }
            if (latestUserText(body).includes("WAIT_S3_DRAFT")) mainSubmits += 1;
            if (!body.includes('"main_s3"')) {
              return toolCall("main_s3", "subagent", { request: { action: "message", agent: "signer", message: "WAIT_S3_CHILD" } });
            }
            return text("main_s3_done", "WAIT_S3_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER WAIT_S3_TASK");
            await session.waitForText("WAIT_S3_MAIN_DONE", 30_000);
            // The draft is in the composer before the card takes the keys.
            await session.sendLiteral("WAIT_S3_DRAFT");
            await session.waitForPane((pane) => composerContains(pane, "WAIT_S3_DRAFT"), 10_000);
            childWaits.release();
            await openHeldCard(session, "signer", "WAIT_S3_DRAFT");
            const card = await session.waitForPane(
              (pane) => pane.includes("Sign-in expired. What should fx do?") && pane.includes("Sign in") && pane.includes("Open signer's screen"),
              30_000,
            );
            expect(card).not.toContain("signer needs you");
            await session.sendKeys(cardDigit(card, "Sign in"));
            // The sign-in starts for the subagent and never submits main's
            // draft. Its failure notice is fx's own record that the sign-in
            // ran, in its own order; the picker may take the composer's line,
            // but it must not send it.
            await session.waitForText("Vercel sign-in failed", 30_000);
            expect(mainSubmits).toBe(0);
          },
          (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"),
          false,
          {
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            AI_GATEWAY_API_KEY: undefined as unknown as string,
          },
        );
      } finally {
        issuer.stop();
      }
      expect(mainSubmits).toBe(0);
    },
    TIMEOUT,
  );

  // The card offers Sign in on a refused request too. The subagent's request
  // sends nothing until the person answers, so its wait is not active work
  // that holds the sign-in back. The sign-in is the view's own prompt while it
  // is open, so its code shows in place of the card, and the card comes back
  // once it closes (`tests/tla/subagent/ViewWaits.tla` OneAtATime,
  // ShownWhenFree).
  test(
    "S3b: Sign in on a refused request's card opens the sign-in for that subagent",
    async () => {
      const issuer = startFakeIssuer({ pendingDeviceSignIn: true });
      const childWaits = held();
      const busy = "sign-in is unavailable until active and queued work finishes";
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              await childWaits.promise;
              return refused();
            }
            if (!body.includes('"main_s3b"')) {
              return toolCall("main_s3b", "subagent", { request: { action: "message", agent: "signer", message: "WAIT_S3B_CHILD" } });
            }
            return text("main_s3b_done", "WAIT_S3B_MAIN_DONE");
          },
          async (session) => {
            await session.sendText("SWITCH_USER WAIT_S3B_TASK");
            await session.waitForText("WAIT_S3B_MAIN_DONE", 30_000);
            childWaits.release();
            const card = await session.waitForPane(
              (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Sign in") && pane.includes("Open signer's screen"),
              30_000,
            );
            await session.sendKeys(cardDigit(card, "Sign in"));
            const answered = await session.waitForPane((pane) => pane.includes("TEST-CODE") || pane.includes(busy), 30_000);
            expect(answered).not.toContain(busy);
            expect(answered).toContain("TEST-CODE");
            expect(answered).not.toContain("Open signer's screen");
            // Esc closes the sign-in, and the subagent still waits, so its
            // card is lent again.
            await session.sendKeys("Escape");
            const back = await session.waitForPane((pane) => pane.includes("Open signer's screen"), 15_000);
            expect(back).not.toContain("TEST-CODE");
          },
          (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"),
          false,
          {
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            AI_GATEWAY_API_KEY: undefined as unknown as string,
          },
        );
      } finally {
        issuer.stop();
      }
    },
    TIMEOUT,
  );

  test(
    "S4: two waits show one at a time, the older first",
    async () => {
      const laterWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((message) => message.includes("WAIT_S4_LATER"))) {
              await laterWaits.promise;
              return refused();
            }
            return refused();
          }
          if (!body.includes('"main_a"')) {
            return toolCall("main_a", "subagent", { request: { action: "message", agent: "asker", message: "WAIT_S4_FIRST" } });
          }
          if (!body.includes('"main_b"')) {
            return toolCall("main_b", "subagent", { request: { action: "message", agent: "later", message: "WAIT_S4_LATER" } });
          }
          return text("main_s4_done", "WAIT_S4_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S4_TASK");
          const first = await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Open asker's screen"), 30_000);
          expect(first).not.toContain("Open later's screen");
          laterWaits.release();
          await session.sendKeys("Escape");
          const second = await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Open later's screen"), 30_000);
          expect(second).not.toContain("Open asker's screen");
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5: stopping the subagent takes its card away and leaves fx up",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5"')) {
            return toolCall("main_s5", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S5_CHILD" } });
          }
          return text("main_s5_done", "WAIT_S5_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S5_TASK");
          childWaits.release();
          const card = await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop reviewer"), 30_000);
          await session.sendKeys(cardDigit(card, "Stop reviewer"));
          const after = await session.waitForPane(
            (pane) => !pane.includes("The provider rejected this request. What should fx do?") && !pane.includes("Open reviewer's screen"),
            20_000,
          );
          expect(after).not.toContain("API request failed");
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => pane.length > 0, 5_000);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5c: Ctrl+V while a subagent's card holds the keys reads no clipboard and keeps the card",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5c"')) {
            return toolCall("main_s5c", "subagent", { request: { action: "message", agent: "paster", message: "WAIT_S5C_CHILD" } });
          }
          return text("main_s5c_done", "WAIT_S5C_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S5C_TASK");
          await session.waitForText("WAIT_S5C_MAIN_DONE", 30_000);
          childWaits.release();
          await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop paster"), 30_000);
          const mark = traceText().length;
          await session.sendKeys("C-v");
          await until("the dropped Ctrl+V", () => traceText().slice(mark).includes("wait card dropped key reason=card_holds_keys"), 10_000);
          expect(traceText().slice(mark)).not.toContain("ctrl+v clipboard");
          const card = await session.capturePane();
          expect(card).toContain("Stop paster");
          expect(card).not.toContain("clipboard");
          await session.sendKeys(cardDigit(card, "Stop paster"));
          await session.waitForPane((pane) => !pane.includes("Stop paster"), 20_000);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5d: editing keys and pastes while a subagent's card holds the keys leave main's draft alone and read no clipboard",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5d"')) {
            return toolCall("main_s5d", "subagent", { request: { action: "message", agent: "keeper", message: "WAIT_S5D_CHILD" } });
          }
          return text("main_s5d_done", "WAIT_S5D_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S5D_TASK");
          await session.waitForText("WAIT_S5D_MAIN_DONE", 30_000);
          await session.sendLiteralText("SWITCH_USER WAIT_S5D_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S5D_DRAFT"), 15_000);
          childWaits.release();
          await openHeldCard(session, "keeper", "WAIT_S5D_DRAFT");
          await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop keeper"), 30_000);
          const mark = traceText().length;
          // Raw control bytes, escape-decoded edits, a text paste, and the
          // empty bracketed paste an image-only clipboard sends.
          for (const key of ["C-u", "C-w", "C-k", "C-h", "Tab", "C-d"]) await session.sendKeys(key);
          // Delete and Alt+Backspace, as the terminal sends them.
          await session.sendLiteralText("\x1b[3~");
          await session.sendLiteralText("\x1b\x7f");
          await session.pasteText("PASTED_BEHIND_CARD");
          await session.sendLiteralText("\x1b[200~\x1b[201~");
          await until("both pastes dropped", () => traceText().slice(mark).split("wait card dropped paste").length - 1 >= 2, 10_000);
          const seen = traceText().slice(mark);
          expect(seen).not.toContain("paste begin owner=composer");
          expect(seen).not.toContain("composer paste empty action=clipboard_image");
          const card = await session.capturePane();
          expect(card).toContain("Stop keeper");
          await session.sendKeys(cardDigit(card, "Stop keeper"));
          const after = await session.waitForPane((pane) => !pane.includes("Stop keeper") && composerContains(pane, "WAIT_S5D"), 20_000);
          expect(after).toMatch(/^┃ SWITCH_USER WAIT_S5D_DRAFT\s*$/m);
          expect(after).not.toContain("PASTED_BEHIND_CARD");
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5e: Ctrl+K and Ctrl+J while a subagent's card holds the keys leave main's slash menu where it was",
    async () => {
      const childWaits = held();
      // A key that answered the card would retry the subagent's request.
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5e"')) {
            return toolCall("main_s5e", "subagent", { request: { action: "message", agent: "mover", message: "WAIT_S5E_CHILD" } });
          }
          return text("main_s5e_done", "WAIT_S5E_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S5E_TASK");
          await session.waitForText("WAIT_S5E_MAIN_DONE", 30_000);
          // The slash menu opens on its first command.
          await session.sendLiteralText("/");
          await session.waitForPane((pane) => pane.includes("/help"), 15_000);
          childWaits.release();
          await openHeldCard(session, "mover", "/");
          const card = await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop mover"), 30_000);
          // Keys are handled in order, so once Stop closes the card, these were handled too.
          for (const key of ["C-k", "C-k", "C-j", "C-k"]) await session.sendKeys(key);
          // Ctrl+J as the Kitty keyboard protocol sends it.
          await session.sendLiteralText("\x1b[106;5u");
          await session.sendKeys(cardDigit(card, "Stop mover"));
          await session.waitForPane((pane) => !pane.includes("Stop mover") && /^┃ \/\s*$/m.test(pane), 20_000);
          await session.sendKeys("Tab");
          const after = await session.waitForPane((pane) => /^┃ \/\S+/m.test(pane), 10_000);
          expect(after).toMatch(/^┃ \/help\s*$/m);
          expect(childCalls).toBe(1);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5b: Stop on the card keeps the image in main's draft after its Change model picker closes, and the draft sends it",
    async () => {
      let childCalls = 0;
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            // The card shows only after the person's draft is in place.
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5b"')) {
            return toolCall("main_s5b", "subagent", { request: { action: "message", agent: "stopper", message: "WAIT_S5B_CHILD" } });
          }
          return text("main_s5b_done", "WAIT_S5B_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S5B_TASK");
          await session.waitForText("WAIT_S5B_MAIN_DONE", 30_000);
          // Main's draft holds an image and text before the card takes the keys.
          const image = join(context.workspace, "stop-draft.png");
          copyFileSync(join(import.meta.dir, "fixtures", "favicon.png"), image);
          await session.sendText(`/image ${image}`);
          await session.waitForText("attached image: stop-draft.png", 15_000);
          await session.sendLiteralText("SWITCH_USER WAIT_S5B_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S5B_DRAFT") && pane.includes("[Image 1]"), 15_000);
          childWaits.release();
          await openHeldCard(session, "stopper", "WAIT_S5B_DRAFT");
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop stopper"),
            30_000,
          );
          // The card's picker borrows the composer, and Esc gives it back.
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !/^┃ \/model *$/m.test(pane) && pane.includes("stopper asks"), 15_000);
          await session.sendKeys("C-x");
          const back = await session.waitForPane((pane) => pane.includes("Stop stopper"), 15_000);
          // Stop closes the subagent; main's draft keeps its image.
          await session.sendKeys(cardDigit(back, "Stop stopper"));
          const after = await session.waitForPane(
            (pane) => !pane.includes("Stop stopper") && composerContains(pane, "WAIT_S5B_DRAFT"),
            15_000,
          );
          expect(after).toContain("[Image 1]");
          expect(after).not.toContain("[Image #1]");
          // The card drops the first Enter after its answer, so the second sends.
          const mark = traceText().length;
          await session.sendKeys("Enter");
          await until("the dropped Enter", () => traceText().slice(mark).includes("wait card enter dropped reason=draft_after_answer"), 10_000);
          await session.sendKeys("Enter");
          const draftRequest = () => context.requests.find((request) => latestUserText(request.body).includes("WAIT_S5B_DRAFT"));
          await until("the draft's request", () => draftRequest() !== undefined, 30_000);
          expect(availableImages(draftRequest()!.body)).toEqual(["[Image #1]"]);
        },
        undefined,
        false,
        {},
        { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
      );
      expect(childCalls).toBe(1);
    },
    TIMEOUT,
  );

  test(
    "S5f: Shift+Tab and Right while a subagent's card holds the keys leave hidden /settings category and setting unchanged",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5f"')) {
            return toolCall("main_s5f", "subagent", { request: { action: "message", agent: "settingskeeper", message: "WAIT_S5F_CHILD" } });
          }
          return text("main_s5f_done", "WAIT_S5F_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S5F_TASK");
          await session.waitForText("WAIT_S5F_MAIN_DONE", 30_000);
          await session.sendText("/settings");
          const before = await session.waitForPane(
            (pane) =>
              pane.includes("[All]") &&
              pane.includes("Status line context") &&
              pane.includes("←→ change"),
            15_000,
          );
          expect(before).toMatch(/Status line context\s+off/);

          childWaits.release();
          const card = await session.waitForPane(
            (pane) =>
              pane.includes("The provider rejected this request. What should fx do?") &&
              pane.includes("Stop settingskeeper"),
            30_000,
          );

          const mark = traceText().length;
          await session.sendKeys("BTab");
          await session.sendKeys("Right");
          await until(
            "ignored Shift+Tab and Right traces",
            () => {
              const seen = traceText().slice(mark);
              return (
                seen.includes("shift+tab ignored reason=wait_card_holds_keys") &&
                seen.includes("wait card dropped key action=cursor_right reason=card_holds_keys")
              );
            },
            10_000,
          );
          await session.sendKeys(cardDigit(card, "Stop settingskeeper"));

          const after = await session.waitForPane(
            (pane) =>
              !pane.includes("Stop settingskeeper") &&
              pane.includes("←→ change"),
            20_000,
          );
          expect(after).toContain("[All]");
          expect(after).not.toContain("[Advanced]");
          expect(after).toMatch(/Status line context\s+off/);
          const settingsPath = join(context.home, ".fx", "settings.json");
          if (existsSync(settingsPath)) {
            const parsed = JSON.parse(readFileSync(settingsPath, "utf8")) as { status_line?: { context?: boolean } };
            expect(parsed.status_line?.context).not.toBe(true);
          }
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S5g: Left and Right while a subagent's card holds the keys leave hidden /statusline setting unchanged",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s5g"')) {
            return toolCall("main_s5g", "subagent", { request: { action: "message", agent: "statuskeeper", message: "WAIT_S5G_CHILD" } });
          }
          return text("main_s5g_done", "WAIT_S5G_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_S5G_TASK");
          await session.waitForText("WAIT_S5G_MAIN_DONE", 30_000);
          await session.sendText("/statusline");
          const before = await session.waitForPane(
            (pane) =>
              pane.includes("Context") &&
              pane.includes("Workspace") &&
              pane.includes("off  on") &&
              pane.includes("←→ change"),
            15_000,
          );
          expect(before).toMatch(/Context\s+off/);

          childWaits.release();
          const card = await session.waitForPane(
            (pane) =>
              pane.includes("The provider rejected this request. What should fx do?") &&
              pane.includes("Stop statuskeeper"),
            30_000,
          );

          const mark = traceText().length;
          await session.sendKeys("Right");
          await session.sendKeys("Left");
          await until(
            "ignored Right and Left traces over /statusline",
            () => {
              const seen = traceText().slice(mark);
              return (
                seen.includes("wait card dropped key action=cursor_right reason=card_holds_keys") &&
                seen.includes("wait card dropped key action=cursor_left reason=card_holds_keys")
              );
            },
            10_000,
          );
          await session.sendKeys(cardDigit(card, "Stop statuskeeper"));

          const after = await session.waitForPane(
            (pane) =>
              !pane.includes("Stop statuskeeper") &&
              pane.includes("Context") &&
              pane.includes("←→ change"),
            20_000,
          );
          expect(after).toMatch(/Context\s+off/);
          const settingsPath = join(context.home, ".fx", "settings.json");
          if (existsSync(settingsPath)) {
            const parsed = JSON.parse(readFileSync(settingsPath, "utf8")) as { status_line?: { context?: boolean } };
            expect(parsed.status_line?.context).not.toBe(true);
          }
        },
      );
    },
    TIMEOUT,
  );

  test(
    "Down then Enter on a subagent's card over a hidden /statusline runs its choice 2, not 1, and leaves the setting",
    async () => {
      const childWaits = held();
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) {
              await childWaits.promise;
              return refused();
            }
            return text("child_2429_retried", "TST2429_CHILD_RETRIED");
          }
          if (!body.includes('"main_2429"')) {
            return toolCall("main_2429", "subagent", { request: { action: "message", agent: "choicekeeper", message: "TST2429_CHILD" } });
          }
          return text("main_2429_done", "TST2429_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER TST2429_TASK");
          await session.waitForText("TST2429_MAIN_DONE", 30_000);
          await session.sendText("/statusline");
          const before = await session.waitForPane(
            (pane) => pane.includes("Context") && pane.includes("Workspace") && pane.includes("←→ change"),
            15_000,
          );
          expect(before).toMatch(/Context\s+off/);

          childWaits.release();
          await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop choicekeeper"),
            30_000,
          );

          await session.sendKeys("Down");
          // The selection is style alone: bright and bold on row 2, dim on row 1.
          const moved = await session.waitForEscapes((escapes) => {
            const row = escapes.split("\n").find((line) => line.includes("2) Sign in"));
            return row !== undefined && row.includes("\x1b[1m") && row.includes("38;5;255");
          }, 2_000);
          const retryRow = moved.split("\n").find((line) => line.includes("1) Retry"));
          expect(retryRow).toBeDefined();
          expect(retryRow).not.toContain("38;5;255");
          await session.sendKeys("Enter");
          await until(
            "the card's answer to be Sign in",
            () => traceText().includes("wait_card_answered") && traceText().includes("choice=sign_in"),
            15_000,
          );
          expect(traceText()).not.toContain("choice=retry");
          expect(childCalls).toBe(1);

          const settingsPath = join(context.home, ".fx", "settings.json");
          if (existsSync(settingsPath)) {
            const parsed = JSON.parse(readFileSync(settingsPath, "utf8")) as { status_line?: { context?: boolean } };
            expect(parsed.status_line?.context).not.toBe(true);
          }
        },
        () => {},
        false,
        { FX_TRACE_SCOPES: "input,host" },
      );
    },
    TIMEOUT,
  );

  test(
    "S6: the full transcript hides the card, and the card returns when it closes",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s6"')) {
            return toolCall("main_s6", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S6_CHILD" } });
          }
          return text("main_s6_done", "WAIT_S6_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S6_TASK");
          childWaits.release();
          await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop reviewer"), 30_000);
          await session.sendKeys("C-o");
          await session.waitForPane((pane) => !pane.includes("Open reviewer's screen") && !pane.includes("Stop reviewer"), 15_000);
          await session.sendKeys("C-o");
          await session.waitForPane((pane) => pane.includes("Open reviewer's screen"), 15_000);
        },
      );
    },
    TIMEOUT,
  );

  test(
    "S7: an instance's wait shows in that instance's view only",
    async () => {
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await childWaits.promise;
            return refused();
          }
          if (!body.includes('"main_s7"')) {
            return toolCall("main_s7", "subagent", { request: { action: "message", agent: "worker", message: "WAIT_S7_CHILD" } });
          }
          return text("main_s7_done", "WAIT_S7_MAIN_DONE");
        },
        async (session) => {
          // The second instance starts the subagent, so the wait is fx 2's.
          await session.sendKeys("C-x");
          await session.waitForText(LIST_HINT, 10_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.sendText("SWITCH_USER WAIT_S7_TASK");
          await session.waitForText("WAIT_S7_MAIN_DONE", 30_000);
          childWaits.release();
          // Back on fx 1: nothing of that wait shows there.
          await session.sendKeys("C-x");
          await session.waitForText(LIST_HINT, 10_000);
          await session.sendKeys("Up");
          await session.sendKeys("Enter");
          const first = await session.capturePane();
          expect(first).not.toContain("The provider rejected this request. What should fx do?");
          // And fx 2 shows its card.
          await session.sendKeys("C-x");
          await session.waitForText(LIST_HINT, 10_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop worker"), 30_000);
        },
        undefined,
        false,
        {},
        undefined,
        "--instances 2",
      );
    },
    TIMEOUT,
  );

  test(
    "S7b: a later instance whose own model picker is open stays idle to herdr",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      let taskCalls = 0;
      const herdr = await startFakeHerdr();
      try {
        await withFx(
          async (body) => {
            if (body.includes("WAIT_S7B_TASK")) {
              taskCalls += 1;
              if (taskCalls === 1) return outOfCredits();
            }
            return text("s7b_done", "WAIT_S7B_DONE");
          },
          async (session) => {
            await session.sendKeys("C-x");
            await session.waitForText(LIST_HINT, 10_000);
            await session.sendKeys("Down");
            await session.sendKeys("Enter");
            await session.sendText("SWITCH_USER WAIT_S7B_TASK");
            const prompt = await session.waitForPane((pane) => pane.includes("Switch to another model"), 30_000);
            await session.sendKeys(cardDigit(prompt, "Switch to another model"));
            await session.waitForPane((pane) => pane.includes("/model"), 15_000);
            // fx 2's request ended at the out-of-credits wait, and its own
            // picker is no item a view holds for it, so herdr hears that the
            // pane is idle, not working.
            await until(
              "herdr to hear idle after the out-of-credits wait",
              () => herdr.reports.includes("blocked") && herdr.reports.at(-1) === "idle",
              10_000,
            );
            expect(herdr.reports.slice(herdr.reports.lastIndexOf("blocked"))).toEqual(["blocked", "idle"]);
          },
          undefined,
          false,
          herdr.env,
          {
            models: [
              { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
              { id: secondModel, type: "language", tags: ["tool-use"] },
            ],
          },
          "--instances 2",
        );
      } finally {
        await herdr.close();
      }
    },
    TIMEOUT,
  );

  test(
    "S7c: a model picked while a later instance's refused request waits is its next turn's, and the request is not sent again",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      let taskCalls = 0;
      await withFx(
        async (body) => {
          if (body.includes("WAIT_S7C_NEXT")) return text("s7c_next", "WAIT_S7C_NEXT_DONE");
          if (body.includes("WAIT_S7C_TASK")) {
            taskCalls += 1;
            if (taskCalls === 1) return refused();
            return text("s7c_again", "WAIT_S7C_TASK_AGAIN");
          }
          return text("s7c_other", "WAIT_S7C_OTHER");
        },
        async (session, context) => {
          await session.sendKeys("C-x");
          await session.waitForText(LIST_HINT, 10_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.sendText("SWITCH_USER WAIT_S7C_TASK");
          await session.waitForText("The provider rejected this request", 30_000);
          // An instance's wait is its own, as the first instance's is: the
          // pick is its next turn's model, and the refused request waits on.
          await session.sendText(`/model ${secondModel}`);
          await session.waitForText(`Next turn will use ${secondModel} (`, 15_000);
          await session.sendKeys("Escape");
          // Esc ends the wait. A resend of the refused request would answer
          // it instead, so the wait ends on whichever shows first.
          const ended = await session.waitForPane(
            (pane) => pane.includes("WAIT_S7C_TASK_AGAIN") || (!pane.includes("rejected this request · press esc") && pane.includes("Cancelled")),
            15_000,
          );
          const taskModels = () => context.requests
            .filter((request) => request.body.includes("WAIT_S7C_TASK") && !request.body.includes("WAIT_S7C_NEXT"))
            .map((request) => request.headers.get("ai-language-model-id"));
          expect(taskModels()).toEqual([FAKE_GATEWAY_MODEL]);
          expect(ended).not.toContain("WAIT_S7C_TASK_AGAIN");
          await session.sendText("SWITCH_USER WAIT_S7C_NEXT");
          const done = await session.waitForText("WAIT_S7C_NEXT_DONE", 30_000);
          // The refused request went out once, and the next request fx 2
          // sent is the new turn's, on the model the person picked.
          expect(taskModels()).toEqual([FAKE_GATEWAY_MODEL]);
          const nextRequests = context.requests.filter((request) => request.body.includes("WAIT_S7C_NEXT"));
          expect(nextRequests.map((request) => request.headers.get("ai-language-model-id"))).toEqual([secondModel]);
          expect(done).not.toContain("WAIT_S7C_TASK_AGAIN");
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
        "--instances 2",
      );
    },
    TIMEOUT,
  );

  test(
    "S8: the subagent's own screen shows its status and no card, and Enter sends its request again",
    async () => {
      let childCalls = 0;
      const childWaits = held();
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) {
              await childWaits.promise;
              return refused();
            }
            return text("child_again", "WAIT_S8_CHILD_DONE");
          }
          if (!body.includes('"main_s8"')) {
            return toolCall("main_s8", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S8_CHILD" } });
          }
          return text("main_s8_done", "WAIT_S8_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S8_TASK");
          childWaits.release();
          await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop reviewer"), 30_000);
          await showAgent(session, "reviewer");
          const own = await session.capturePane();
          expect(own).not.toContain("Open reviewer's screen");
          expect(own).toContain("The provider rejected this request");
          await session.sendKeys("Enter");
          await session.waitForText("WAIT_S8_CHILD_DONE", 30_000);
          expect(childCalls).toBe(2);
        },
      );
      expect(childCalls).toBe(2);
    },
    TIMEOUT,
  );

  test(
    "S9: the card's digit answers it, and the Enter beside it does not submit main's draft",
    async () => {
      let childCalls = 0;
      const childWaits = held();
      let draftSubmits = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) {
              await childWaits.promise;
              return refused();
            }
            return text("child_again", "WAIT_S9_CHILD_DONE");
          }
          if (latestUserText(body).includes("WAIT_S9_DRAFT")) draftSubmits += 1;
          if (!body.includes('"main_s9"')) {
            return toolCall("main_s9", "subagent", { request: { action: "message", agent: "reviewer", message: "WAIT_S9_CHILD" } });
          }
          return text("main_s9_done", "WAIT_S9_MAIN_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_S9_TASK");
          await session.waitForText("WAIT_S9_MAIN_DONE", 30_000);
          await session.sendLiteral("SWITCH_USER WAIT_S9_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_S9_DRAFT"), 10_000);
          childWaits.release();
          await openHeldCard(session, "reviewer", "WAIT_S9_DRAFT");
          const card = await session.waitForPane((pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop reviewer"), 30_000);
          await session.sendKeys(cardDigit(card, "Retry"));
          // The Enter beside that digit, as a person may press: no main request.
          await session.sendKeys("Enter");
          // The child's retried turn runs to its report, so fx has handled the
          // Enter before this check reads the draft's fate.
          await session.waitForText("reviewer finished", 30_000);
          expect(draftSubmits).toBe(0);
          expect(composerContains(await session.capturePane(), "WAIT_S9_DRAFT")).toBe(true);
        },
      );
      expect(draftSubmits).toBe(0);
    },
    TIMEOUT,
  );

  test(
    "B1881 E2: failed prompt closes card model picker, restores draft, and lets a later model choice reach the subagent",
    async () => {
      const secondModel = "openai/gpt-5-mini";
      let childCalls = 0;
      let childModel = "";
      const childWaits = held();
      const mainFails = held();
      let mainFailAttempts = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) {
              await childWaits.promise;
              return refused();
            }
            return text("child_again", "WAIT_B1881_CHILD_DONE");
          }
          if (latestUserText(body).includes("first question")) {
            mainFailAttempts += 1;
            if (mainFailAttempts === 1) {
              await mainFails.promise;
              return new Response("", { headers: { "content-type": "text/event-stream" } });
            }
            return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, {
              headers: { "content-type": "text/event-stream" },
            });
          }
          if (!body.includes('"main_b1881_e2"')) {
            return toolCall("main_b1881_e2", "subagent", {
              request: { action: "message", agent: "refuser", message: "WAIT_B1881_E2_CHILD" },
            });
          }
          return text("main_b1881_e2_done", "WAIT_B1881_E2_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_B1881_E2_TASK");
          await session.waitForText("WAIT_B1881_E2_MAIN_DONE", 30_000);

          // Start a prompt that will retry and fail, and type a draft before the card takes the keys.
          await session.sendText("first question");
          await session.waitForText("Working", 10_000);
          await session.sendLiteral("keep draft");
          await session.waitForPane((pane) => composerContains(pane, "keep draft"), 10_000);

          childWaits.release();
          await openHeldCard(session, "refuser", "keep draft");
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser") && pane.includes("Change model"),
            30_000,
          );
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendLiteral("mini");
          await session.waitForPane((pane) => pane.includes("/model mini"), 10_000);

          // The failed prompt closes the borrowed picker and returns the card; the draft waits behind the card.
          mainFails.release();
          await session.waitForPane(
            (pane) => !pane.includes("/model mini") && pane.includes("Request failed") && pane.includes("refuser asks"),
            20_000,
          );
          await session.sendKeys("C-x");
          const returnedCard = await session.waitForPane(
            (pane) => !pane.includes("/model mini") && pane.includes("Change model") && pane.includes("Request failed"),
            20_000,
          );

          // A later Change model from the returned card picks secondModel for refuser and gives back "keep draft".
          await session.sendKeys(cardDigit(returnedCard, "Change model"));
          await session.waitForPane((pane) => pane.includes("/model"), 15_000);
          await session.sendKeys("Down");
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => pane.includes(`refuser continues with ${secondModel} (effort: default, speed: normal)`),
            25_000,
          );

          const childRequests = () =>
            context.requests.filter((request) => request.body.includes("WAIT_B1881_E2_CHILD") && !isMainRequest(request.body));
          await until("the subagent's second request", () => childRequests().length >= 2, 30_000);
          childModel = childRequests().at(-1)?.headers.get("ai-language-model-id") ?? "";
          expect(childModel).toBe(secondModel);
          await session.waitForPane((pane) => !pane.includes("Change model") && composerContains(pane, "keep draft"), 20_000);
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(mainFailAttempts).toBe(2);

      // Empty-draft variant: when no draft was set aside before Change model,
      // the failed prompt stays in the composer instead of being wiped by
      // settleModelChoiceTarget restoring the empty stash.
      const emptyChildWaits = held();
      const emptyMainFails = held();
      let emptyFailAttempts = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            await emptyChildWaits.promise;
            return refused();
          }
          if (latestUserText(body).includes("first question")) {
            emptyFailAttempts += 1;
            if (emptyFailAttempts === 1) {
              await emptyMainFails.promise;
              return new Response("", { headers: { "content-type": "text/event-stream" } });
            }
            return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, {
              headers: { "content-type": "text/event-stream" },
            });
          }
          if (!body.includes('"main_b1881_e2_empty"')) {
            return toolCall("main_b1881_e2_empty", "subagent", {
              request: { action: "message", agent: "refuser", message: "WAIT_B1881_EMPTY_CHILD" },
            });
          }
          return text("main_b1881_e2_empty_done", "WAIT_B1881_EMPTY_DONE");
        },
        async (session) => {
          await session.sendText("SWITCH_USER WAIT_B1881_EMPTY_TASK");
          await session.waitForText("WAIT_B1881_EMPTY_DONE", 30_000);

          await session.sendText("first question");
          await session.waitForText("Working", 10_000);

          emptyChildWaits.release();
          const card = await session.waitForPane(
            (pane) => pane.includes("The provider rejected this request. What should fx do?") && pane.includes("Stop refuser"),
            30_000,
          );
          await session.sendKeys(cardDigit(card, "Change model"));
          await session.waitForPane((pane) => /^┃ \/model *$/m.test(pane), 15_000);
          await session.sendLiteral("mini");
          await session.waitForPane((pane) => pane.includes("/model mini"), 10_000);

          emptyMainFails.release();
          await session.waitForPane(
            (pane) => !pane.includes("/model mini") && pane.includes("Request failed") && pane.includes("refuser asks"),
            20_000,
          );
          await session.sendKeys("C-x");
          const returnedCard = await session.waitForPane(
            (pane) => !pane.includes("/model mini") && pane.includes("Stop refuser") && pane.includes("Request failed"),
            20_000,
          );
          await session.sendKeys(cardDigit(returnedCard, "Stop refuser"));
          const emptyRestored = await session.waitForPane(
            (pane) => !pane.includes("Stop refuser") && lastComposerLine(pane) === "┃ first question",
            15_000,
          );
          expect(lastComposerLine(emptyRestored)).toBe("┃ first question");
        },
        undefined,
        false,
        {},
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: secondModel, type: "language", tags: ["tool-use"] },
          ],
        },
      );
      expect(emptyFailAttempts).toBe(2);
    },
    TIMEOUT * 2,
  );
});

test(
  "main's prompt that fails while a subagent is on screen goes back to main's draft, not the subagent's composer",
  async () => {
    const mainHeld = held();
    let failAttempts = 0;
    await withFx(
      async (body) => {
        if (!isMainRequest(body)) return text("hf_child", "HIDDEN_FAIL_CHILD_DONE");
        if (latestUserText(body).includes("HIDDEN_FAIL_PROMPT")) {
          failAttempts += 1;
          // A dropped stream, which fx resends, then a reply no retry can fix,
          // so main's turn stops and gives the prompt back.
          if (failAttempts === 1) {
            await mainHeld.promise;
            return new Response("", { headers: { "content-type": "text/event-stream" } });
          }
          return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
        }
        if (!body.includes('"main_hf"')) {
          return toolCall("main_hf", "subagent", { request: { action: "message", agent: "viewer", message: "HIDDEN_FAIL_CHILD" } });
        }
        return text("main_hf_done", "HIDDEN_FAIL_SETUP_DONE");
      },
      async (session) => {
        await session.sendText("SWITCH_USER HIDDEN_FAIL_SETUP");
        await session.waitForText("HIDDEN_FAIL_SETUP_DONE", 30_000);
        await session.sendText("SWITCH_USER HIDDEN_FAIL_PROMPT");
        await until("main's first attempt", () => failAttempts === 1, 30_000);
        await showAgent(session, "viewer");
        mainHeld.release();
        // Either the prompt shows in the subagent's composer (the leak), or
        // fx keeps it with main.
        const pane = await session.waitForPane(
          (current) => composerContains(current, "HIDDEN_FAIL_PROMPT") || traceText().includes("given_back_prompt_kept_with_hidden_agent"),
          30_000,
        );
        expect(failAttempts).toBe(2);
        expect(composerContains(pane, "HIDDEN_FAIL_PROMPT")).toBe(false);
        await showAgent(session, "main");
        const restored = await session.waitForPane(
          (current) => lastComposerLine(current) === "┃ SWITCH_USER HIDDEN_FAIL_PROMPT",
          10_000,
        );
        expect(lastComposerLine(restored)).toBe("┃ SWITCH_USER HIDDEN_FAIL_PROMPT");
      },
    );
  },
  TIMEOUT,
);

// The transcript's user cards also start with the composer glyph, so only the
// last composer line on the pane is the live input.
function liveComposerLine(pane: string): string {
  return lastComposerLine(pane) ?? "";
}

test(
  "undo after main's failed prompt comes back from a hidden turn does not bring back an edit from before the switch",
  async () => {
    const mainHeld = held();
    let failAttempts = 0;
    await withFx(
      async (body) => {
        if (!isMainRequest(body)) return text("hu_child", "HIDDEN_UNDO_CHILD_DONE");
        if (latestUserText(body).includes("HIDDEN_UNDO_PROMPT")) {
          failAttempts += 1;
          // A dropped stream, which fx resends, then a reply no retry can fix,
          // so main's turn stops and gives the prompt back.
          if (failAttempts === 1) {
            await mainHeld.promise;
            return new Response("", { headers: { "content-type": "text/event-stream" } });
          }
          return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
        }
        if (!body.includes('"main_hu"')) {
          return toolCall("main_hu", "subagent", { request: { action: "message", agent: "viewer", message: "HIDDEN_UNDO_CHILD" } });
        }
        return text("main_hu_done", "HIDDEN_UNDO_SETUP_DONE");
      },
      async (session) => {
        await session.sendText("SWITCH_USER HIDDEN_UNDO_SETUP");
        await session.waitForText("HIDDEN_UNDO_SETUP_DONE", 30_000);
        await session.sendText("SWITCH_USER HIDDEN_UNDO_PROMPT");
        await until("main's first attempt", () => failAttempts === 1, 30_000);
        // Main types a typo and deletes it, so its undo stack holds both edits.
        await session.sendLiteral("TYPO");
        await session.waitForPane((pane) => liveComposerLine(pane).includes("TYPO"), 10_000);
        for (let i = 0; i < 4; i += 1) await session.sendKeys("BSpace");
        await session.waitForPane((pane) => isEmptyComposerLine(liveComposerLine(pane)), 10_000);
        await showAgent(session, "viewer");
        mainHeld.release();
        await until("main's prompt kept with main", () => traceText().includes("given_back_prompt_kept_with_hidden_agent"), 30_000);
        expect(failAttempts).toBe(2);
        await showAgent(session, "main");
        await session.waitForPane((pane) => liveComposerLine(pane).includes("SWITCH_USER HIDDEN_UNDO_PROMPT"), 10_000);
        await session.sendKeys("C-_");
        // A key typed after the undo shows only once fx has handled the undo.
        await session.sendLiteral("Z");
        const pane = await session.waitForPane((current) => liveComposerLine(current).includes("Z"), 10_000);
        // Undo has nothing from before the switch to bring back, so only the Z
        // follows the prompt.
        expect(liveComposerLine(pane).trim().replace(/^(?:┃|❯|>)\s*/, "")).toBe("SWITCH_USER HIDDEN_UNDO_PROMPTZ");
      },
    );
  },
  TIMEOUT,
);

test(
  "down after main's failed prompt comes back on screen keeps the prompt when main was browsing history",
  async () => {
    const mainHeld = held();
    let failAttempts = 0;
    await withFx(
      async (body) => {
        if (latestUserText(body).includes("ONSCREEN_DOWN_PROMPT")) {
          failAttempts += 1;
          // A dropped stream, which fx resends, then a reply no retry can fix,
          // so main's turn stops and gives the prompt back.
          if (failAttempts === 1) {
            await mainHeld.promise;
            return new Response("", { headers: { "content-type": "text/event-stream" } });
          }
          return new Response(`data: ${"[".repeat(300)}${"]".repeat(300)}\n\n`, { headers: { "content-type": "text/event-stream" } });
        }
        return text("main_od_done", "ONSCREEN_DOWN_SETUP_DONE");
      },
      async (session) => {
        await session.sendText("SWITCH_USER ONSCREEN_DOWN_SETUP");
        await session.waitForText("ONSCREEN_DOWN_SETUP_DONE", 30_000);
        await session.sendText("SWITCH_USER ONSCREEN_DOWN_PROMPT");
        await until("main's first attempt", () => failAttempts === 1, 30_000);
        // Main recalls its last prompt from an empty composer and clears it,
        // so history browsing stays active behind the empty composer.
        await session.sendKeys("Up");
        await session.waitForPane((pane) => liveComposerLine(pane).includes("SWITCH_USER ONSCREEN_DOWN_PROMPT"), 10_000);
        await session.sendKeys("C-u");
        await session.waitForPane((pane) => isEmptyComposerLine(liveComposerLine(pane)), 10_000);
        mainHeld.release();
        await session.waitForPane((pane) => liveComposerLine(pane).includes("SWITCH_USER ONSCREEN_DOWN_PROMPT"), 30_000);
        expect(failAttempts).toBe(2);
        await session.sendKeys("Down");
        // A key typed after Down shows only once fx has handled Down.
        await session.sendLiteral("Z");
        const pane = await session.waitForPane((current) => liveComposerLine(current).includes("Z"), 10_000);
        // Down has no browsing from before the failure to step back into, so
        // the prompt stays and only the Z follows it.
        expect(liveComposerLine(pane).trim().replace(/^(?:┃|❯|>)\s*/, "")).toBe("SWITCH_USER ONSCREEN_DOWN_PROMPTZ");
      },
    );
  },
  TIMEOUT,
);

// A turn on a subagent is its parent's run only when its prompt carries that
// run's work id (`src/core/app/app_agent_runtime.zig` parentRunOf). Any other
// turn on it, such as a prompt the person types there or a report from the
// subagent's own child, is a root turn, so its safety review never reads
// main's request as the person's.
describe.skipIf(!tmuxAvailable())("TUI subagent turns that main did not send are reviewed as their own", () => {
  test(
    "a $skill prompt typed on a subagent's screen while main's run on it goes on is reviewed against that prompt, not main's request",
    async () => {
      const parentTurn = held();
      let parentTurnAsked = false;
      let probeAsked = false;
      const traceDir = makeSkillFixtureRoot();
      const tracePath = join(traceDir, "trace.log");
      try {
        await withFx(
          async (body) => {
            const users = userTexts(body);
            if (users.some((text) => text.includes("HANDOFF_MAIN_REQUEST"))) {
              if (!body.includes('"main_handoff_message"')) {
                return toolCall("main_handoff_message", "subagent", {
                  request: { action: "message", agent: "helper", message: "HANDOFF_PARENT_TASK" },
                });
              }
              return text("main_handoff_done", "HANDOFF_MAIN_DONE");
            }
            if (users.some((text) => text.includes("HANDOFF_USER_REQUEST"))) {
              if (!probeAsked) {
                probeAsked = true;
                return toolCall("handoff_probe", "shell", { action: "run", command: "sh -c 'echo HANDOFF_PROBE'" });
              }
              return text("handoff_user_done", "HANDOFF_USER_DONE");
            }
            // Main's run on the helper: its reply waits, so the person's
            // prompt comes while that run goes on.
            parentTurnAsked = true;
            await parentTurn.promise;
            return text("handoff_parent_done", "HANDOFF_PARENT_DONE");
          },
          async (session, { classifierRequests }) => {
            await session.sendText("HANDOFF_MAIN_REQUEST delegate to the helper");
            await waitForSent(session, "helper");
            await until("main's run on the helper", () => parentTurnAsked, 20_000);
            await showAgent(session, "helper");
            await session.waitForText("HANDOFF_PARENT_TASK", 15_000);
            // A $skill prompt is handed off to run next, after main's turn.
            await session.sendLiteralText("$handoff-check");
            await session.waitForPane((pane) => /handoff-check/.test(pane) && pane.includes("enter use"), 10_000);
            await session.sendKeys("Enter");
            await session.sendLiteralText(" HANDOFF_USER_REQUEST run the probe");
            await session.sendKeys("Enter");
            await until("the helper's worker took the prompt to run next", () => traceHas(tracePath, "plain=false"), 15_000);
            parentTurn.release();
            await session.waitForPane((pane) => pane.includes("HANDOFF_USER_DONE") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
            const reviews = classifierRequests.filter((request) => request.body.includes("HANDOFF_PROBE"));
            expect(reviews.length).toBeGreaterThanOrEqual(1);
            expect(reviews[0]!.body).toContain("HANDOFF_USER_REQUEST");
            expect(reviews[0]!.body).not.toContain("HANDOFF_MAIN_REQUEST");
            expect(reviews[0]!.body).not.toContain("HANDOFF_PARENT_TASK");
          },
          (home) => writeHostSwitchSkill(home, "handoff-check"),
          false,
          { FX_TRACE_LOG: tracePath, FX_TRACE_SCOPES: "input,worker,host" },
        );
      } finally {
        parentTurn.release();
        rmSync(traceDir, { recursive: true, force: true });
      }
    },
    TIMEOUT,
  );

  test(
    "a report from a subagent's own child after main's run on it ended is not reviewed as main's request",
    async () => {
      const childReply = held();
      let childAsked = false;
      let childStarted = false;
      let probeAsked = false;
      try {
        await withFx(
          async (body) => {
            const users = userTexts(body);
            if (users.some((text) => text.includes("GC_MAIN_REQUEST"))) {
              if (body.includes("GC_WORKER_PARENT_DONE")) return text("gc_main_heard", "GC_MAIN_HEARD");
              if (!body.includes('"gc_main_message"')) {
                return toolCall("gc_main_message", "subagent", {
                  request: { action: "message", agent: "worker", message: "GC_PARENT_TASK start your own helper" },
                });
              }
              return text("gc_main_waiting", "GC_MAIN_WAITING");
            }
            // The worker's own child: its reply waits until main's run on
            // the worker has ended.
            if (users.some((text) => text.includes("GC_CHILD_TASK")) && !users.some((text) => text.includes("GC_PARENT_TASK"))) {
              childAsked = true;
              await childReply.promise;
              return text("gc_child_reply", "GC_CHILD_REPORT run the probe");
            }
            // The worker's turn that its child's report woke.
            if (users.some((text) => text.includes("GC_CHILD_REPORT"))) {
              if (!probeAsked) {
                probeAsked = true;
                return toolCall("gc_probe", "shell", { action: "run", command: "sh -c 'echo GC_PROBE'" });
              }
              return text("gc_worker_done", "GC_WORKER_DONE");
            }
            // Main's run on the worker starts the worker's own child and ends.
            if (!childStarted) {
              childStarted = true;
              return toolCall("gc_worker_message", "subagent", {
                request: { action: "message", agent: "grandchild", message: "GC_CHILD_TASK report when done", report: "final" },
              });
            }
            return text("gc_worker_parent_done", "GC_WORKER_PARENT_DONE");
          },
          async (session, { classifierRequests }) => {
            await session.sendText("GC_MAIN_REQUEST delegate to the worker");
            // Main hears that its run on the worker ended while the worker's
            // child still works.
            await session.waitForPane((pane) => pane.includes("GC_MAIN_HEARD") && hasEmptyComposer(pane) && turnSettled(pane), 30_000);
            await until("the worker's child's request", () => childAsked, 20_000);
            childReply.release();
            await showAgent(session, "worker");
            // The woken turn holds no request of the person's and none of
            // main's, so the probe is reviewed on what it does alone: never
            // against main's request, and never put to the person.
            const done = await session.waitForPane(
              (pane) => pane.includes("Safety review unavailable") || (pane.includes("GC_WORKER_DONE") && hasEmptyComposer(pane) && turnSettled(pane)),
              30_000,
            );
            expect(done).not.toContain("Safety review unavailable");
            const reviews = classifierRequests.filter((request) => request.body.includes("GC_PROBE"));
            expect(reviews).toHaveLength(1);
            expect(reviews[0]!.body).toContain("review_context_kind: normal");
            expect(reviews[0]!.body).not.toContain("GC_MAIN_REQUEST");
            expect(reviews[0]!.body).not.toContain("GC_PARENT_TASK");
          },
        );
      } finally {
        childReply.release();
      }
    },
    TIMEOUT,
  );
});

// ---------------------------------------------------------------------------
// The wait card drawn by the question panel: behavior checks read the release
// build's recorded terminal bytes back through `fx replay`, cell by cell.

const WAIT_CARD_TITLE_SUFFIX = "What should fx do?";
const MISSING_MODEL = "google/gemini-4-neon-unknown";
const WAIT_CARD_SUBAGENT = "watch-build-queue";
const WAIT_CARD_ASKER_SUFFIX = " asks";

type ReplayedFrame = {
  index: number;
  kind: string;
  cols: number;
  rows: number;
  /** Every row padded to the terminal width, without the snapshot bars. */
  raw: string[];
  /** The same rows with trailing blanks removed. */
  grid: string[];
};

function replayFrames(tapePath: string, outDir: string): ReplayedFrame[] {
  const replay = bunSpawnFxSync(["replay", tapePath, "--frames-dir", outDir]);
  if (replay.exitCode !== 0) {
    throw new Error(`fx replay failed (${replay.exitCode}): ${replay.stderr.toString()}`);
  }
  const dir = join(outDir, "frames");
  return readdirSync(dir)
    .filter((name) => name.endsWith(".json"))
    .map((name) => {
      const meta = JSON.parse(readFileSync(join(dir, name), "utf8")) as {
        index: number;
        kind: string;
        size: { cols: number; rows: number };
      };
      const raw = readFileSync(join(dir, `${String(meta.index).padStart(4, "0")}.grid.txt`), "utf8")
        .split("\n")
        .filter((line) => line.length > 0)
        .map((line) => line.slice(1, -1));
      return {
        index: meta.index,
        kind: meta.kind,
        cols: meta.size.cols,
        rows: meta.size.rows,
        raw,
        grid: raw.map((row) => row.replace(/ +$/, "")),
      };
    })
    .sort((a, b) => a.index - b.index);
}

function cellWidth(cp: number): number {
  if (cp === 0) return 0;
  if (cp < 0x20 || (cp >= 0x7f && cp < 0xa0)) return 0;
  if (
    (cp >= 0x300 && cp <= 0x36f) ||
    (cp >= 0x1ab0 && cp <= 0x1aff) ||
    (cp >= 0x1dc0 && cp <= 0x1dff) ||
    (cp >= 0x20d0 && cp <= 0x20ff) ||
    (cp >= 0xfe20 && cp <= 0xfe2f)
  ) return 0;
  if (
    (cp >= 0x1100 && cp <= 0x115f) ||
    (cp >= 0x2e80 && cp <= 0xa4cf) ||
    (cp >= 0xac00 && cp <= 0xd7a3) ||
    (cp >= 0xf900 && cp <= 0xfaff) ||
    (cp >= 0xfe30 && cp <= 0xfe6f) ||
    (cp >= 0xff00 && cp <= 0xff60) ||
    (cp >= 0xffe0 && cp <= 0xffe6) ||
    (cp >= 0x1f300 && cp <= 0x1faff) ||
    (cp >= 0x20000 && cp <= 0x3fffd)
  ) return 2;
  return 1;
}

function textWidth(text: string): number {
  let width = 0;
  for (const ch of text) width += cellWidth(ch.codePointAt(0)!);
  return width;
}

/** Rule for every frame: no line is wider than the terminal it was drawn in. */
function assertFramesFitTerminal(frames: ReplayedFrame[], label: string) {
  const failures: string[] = [];
  for (const frame of frames) {
    if (frame.raw.length !== frame.rows) {
      failures.push(`${label}: frame ${frame.index} has ${frame.raw.length} rows, expected ${frame.rows}`);
    }
    for (const [rowIndex, row] of frame.raw.entries()) {
      const width = textWidth(row);
      if (width > frame.cols) {
        failures.push(`${label}: frame ${frame.index} row ${rowIndex + 1} is ${width} cells wide, past ${frame.cols} columns`);
      }
    }
  }
  expect(failures).toEqual([]);
}

function dividerRow(cols: number): string {
  return "─".repeat(cols);
}

function isDivider(row: string, cols: number): boolean {
  return row.length === cols && /^─+$/.test(row);
}

/** The card block around the heading that ends with "What should fx do?". */
function cardBlockOf(frame: ReplayedFrame): { block: string[]; hintRow: number } | null {
  const endRow = frame.grid.findIndex((row) => row.includes(WAIT_CARD_TITLE_SUFFIX));
  if (endRow < 0) return null;
  let top = endRow;
  while (top >= 0 && !isDivider(frame.grid[top]!, frame.cols)) top -= 1;
  if (top < 0) return null;
  let bottom = endRow;
  while (bottom < frame.grid.length && !isDivider(frame.grid[bottom]!, frame.cols)) bottom += 1;
  if (bottom >= frame.grid.length || bottom + 1 >= frame.grid.length) return null;
  return { block: frame.grid.slice(top, bottom + 2), hintRow: bottom + 1 };
}

function assertCardBlock(frame: ReplayedFrame, expected: string[], label: string) {
  const card = cardBlockOf(frame);
  expect({ label, frame: frame.index, card: card?.block ?? null }).toEqual({
    label,
    frame: frame.index,
    card: expected,
  });
  if (card) {
    const below = frame.grid.slice(card.hintRow + 1);
    expect({ label, frame: frame.index, below }).toEqual({
      label,
      frame: frame.index,
      below: below.map(() => ""),
    });
  }
}

function hintRow(cols: number, optionCount: number, asker?: string): string {
  const counter = asker === undefined ? undefined : `${asker}${WAIT_CARD_ASKER_SUFFIX}`;
  const widest = `1–${optionCount} choose now    ↑↓ options    enter answer    esc cancel`;
  const short = "↑↓ options · enter answer · esc cancel";
  const tiny = "enter answer · esc cancel";
  if (counter !== undefined) {
    for (const hint of [widest, short, tiny]) {
      if (textWidth(hint) + textWidth(counter) + 2 <= cols) {
        return hint + " ".repeat(cols - textWidth(hint) - textWidth(counter)) + counter;
      }
    }
  }
  for (const hint of [widest, short, tiny]) {
    if (textWidth(hint) <= cols) return hint;
  }
  return tiny;
}

function optionRowText(cols: number, index: number, label: string, description = ""): string {
  const prefix = `    ${index + 1}) ${label}`;
  if (description.length === 0) return prefix;
  const descriptionCol = cols >= 72 ? 38 : cols >= 52 ? 30 : 0;
  if (descriptionCol === 0) return prefix;
  const gap = Math.max(1, descriptionCol - 1 - textWidth(prefix));
  return prefix + " ".repeat(gap) + description;
}

type CardOption = { label: string; description?: string };

function cardBlock(
  cols: number,
  heading: string[],
  options: CardOption[],
  asker?: string,
): string[] {
  return [
    dividerRow(cols),
    ...heading.map((line) => `  ${line}`),
    "",
    ...options.map((option, index) => optionRowText(cols, index, option.label, option.description ?? "")),
    "",
    dividerRow(cols),
    hintRow(cols, options.length, asker),
  ];
}

function cardFramesWith(frames: ReplayedFrame[], name: string, title?: string): ReplayedFrame[] {
  return frames.filter((frame) =>
    frame.kind === "stdout" &&
    frame.grid.some((row) => row.includes(WAIT_CARD_TITLE_SUFFIX)) &&
    frame.grid.some((row) => row.includes(`Open ${name}'s screen`)) &&
    (title === undefined || frame.grid.join("\n").includes(title))
  );
}

/** The last replay frame (of any kind, including input snapshots) that shows `text`. */
function lastFrameWithText(frames: ReplayedFrame[], text: string): ReplayedFrame {
  const matches = frames.filter((frame) => frame.grid.join("\n").includes(text));
  if (matches.length === 0) throw new Error(`no replay frame shows ${JSON.stringify(text)}`);
  return matches.at(-1)!;
}

/** Rule for every frame: nothing of a closed card shows again. */
function assertNoCardLeft(frames: ReplayedFrame[], afterIndex: number, tokens: string[], label: string) {
  const failures: string[] = [];
  for (const frame of frames) {
    if (frame.index <= afterIndex) continue;
    const text = frame.grid.join("\n");
    for (const token of tokens) {
      if (text.includes(token)) failures.push(`${label}: frame ${frame.index} still shows ${JSON.stringify(token)}`);
    }
  }
  expect(failures).toEqual([]);
}

function cardTokens(name: string, title?: string): string[] {
  return [
    ...(title === undefined ? [WAIT_CARD_TITLE_SUFFIX] : [title, WAIT_CARD_TITLE_SUFFIX]),
    `Open ${name}'s screen`,
    `Stop ${name}`,
    `${name}${WAIT_CARD_ASKER_SUFFIX}`,
  ];
}

function screenAtFrame(tapePath: string, frameIndex: number): Screen {
  const bytes = readFileSync(tapePath);
  if (!bytes.subarray(0, 5).equals(Buffer.from("FXTP\x01", "binary"))) throw new Error("not an fx tape");
  const cols = bytes.readUInt16LE(5);
  const rows = bytes.readUInt16LE(7);
  const frames = readTapeFrames(tapePath);
  return screenOfFrames(headerFor(cols, rows), frames.slice(0, frameIndex));
}

/** Whether the option row showing `label` carries the selected style alone. */
function optionSelected(screen: Screen, label: string): boolean {
  const line = screen.lines.find((entry) => entry.text.includes(label));
  if (!line) throw new Error(`option ${JSON.stringify(label)} is not on the screen:\n${screen.lines.map((entry) => entry.text).join("\n")}`);
  const runs = line.runs.filter((run) => run.text.includes(label));
  return runs.length > 0 && runs.every((run) => run.bold === true && run.fg === 255);
}

function modelNotFound(model: string): Response {
  return new Response(JSON.stringify({
    error: {
      message: `Model '${model}' not found`,
      type: "model_not_found",
      code: "model_not_found",
    },
  }), { status: 404, headers: { "content-type": "application/json" } });
}

const WAIT_CARD_SIZE = { width: 153, height: 39 };

describe.skipIf(!tmuxAvailable())("the wait card drawn by the question panel", () => {
  test(
    "a subagent's missing-model 404 shows the exact card, without Retry or Sign in, in the terminal and the replay",
    async () => {
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            return modelNotFound(MISSING_MODEL);
          }
          if (!body.includes('"main_missing_model"')) {
            return toolCall("main_missing_model", "subagent", {
              request: {
                action: "message",
                agent: WAIT_CARD_SUBAGENT,
                model: MISSING_MODEL,
                message: "WAIT_CARD_MISSING_TASK",
              },
            });
          }
          return text("main_missing_model_done", "WAIT_CARD_MISSING_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_MISSING_MODEL");
          await session.waitForText("WAIT_CARD_MISSING_MAIN_DONE", 30_000);
          const title = `Model '${MISSING_MODEL}' not found. What should fx do?`;
          const expected = cardBlock(
            153,
            [title],
            [
              { label: "Change model" },
              { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
              { label: `Stop ${WAIT_CARD_SUBAGENT}` },
            ],
            WAIT_CARD_SUBAGENT,
          );
          const pane = await session.waitForPane(
            (value) =>
              value.includes(title) &&
              value.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
            30_000,
          );
          expect(pane).not.toContain("Retry");
          expect(pane).not.toContain("Sign in");
          // The real terminal shows the same card rows as the replay.
          const paneRows = pane.replace(/\n$/, "").split("\n").map((line) => line.replace(/ +$/, ""));
          const paneTitleRow = paneRows.findIndex((row) => row.includes(title));
          expect(paneTitleRow).toBeGreaterThan(0);
          expect(paneRows.slice(paneTitleRow - 1, paneTitleRow - 1 + expected.length)).toEqual(expected);
          await session.sendKeys("Escape");
          await session.waitForPane((value) => !value.includes(WAIT_CARD_TITLE_SUFFIX), 15_000);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "missing model card");
          const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
          expect(cards.length).toBeGreaterThan(0);
          const settled = cards.at(-1)!;
          assertCardBlock(settled, expected, "missing model card");
          const cardText = settled.grid.join("\n");
          expect(cardText).not.toContain("Retry");
          expect(cardText).not.toContain("Sign in");
          expect(cardText).not.toContain("⚠");
          expect(cardText).not.toContain("▸");
          const screen = screenAtFrame(context.tape, settled.index);
          expect(optionSelected(screen, "1) Change model")).toBe(true);
          expect(optionSelected(screen, `2) Open ${WAIT_CARD_SUBAGENT}'s screen`)).toBe(false);
          assertNoCardLeft(frames, lastFrameWithText(frames, title).index, cardTokens(WAIT_CARD_SUBAGENT, title), "missing model card");

          const childRequests = context.requests.filter(
            (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_MISSING_TASK"),
          );
          expect(childRequests).toHaveLength(1);
          expect(childRequests[0]!.headers.get("ai-language-model-id")).toBe(MISSING_MODEL);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: MISSING_MODEL, type: "language", tags: ["tool-use"] },
          ],
        },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT,
  );

  test(
    "Enter on the missing-model card opens the subagent's picker, its pick continues the request on the new model, the task finishes, and the gateway gets exactly the expected requests",
    async () => {
      const picked = "openai/gpt-5-mini";
      let mainCalls = 0;
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return modelNotFound(MISSING_MODEL);
            return text("missing_child_done", "WAIT_CARD_MISSING_CHILD_DONE");
          }
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_missing_pick", "subagent", {
              request: {
                action: "message",
                agent: WAIT_CARD_SUBAGENT,
                model: MISSING_MODEL,
                message: "WAIT_CARD_MISSING_PICK",
              },
            });
          }
          if (mainCalls === 2) return text("missing_main_2", "WAIT_CARD_MAIN_STARTED");
          if (mainCalls === 3) return text("missing_main_3", "WAIT_CARD_NOTE_REPLY");
          return text(`missing_main_${mainCalls}`, "WAIT_CARD_MAIN_REPORT");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_MISSING_PICK_TASK");
          await session.waitForText("WAIT_CARD_MAIN_STARTED", 30_000);
          const title = `Model '${MISSING_MODEL}' not found. What should fx do?`;
          const expected = cardBlock(
            153,
            [title],
            [
              { label: "Change model" },
              { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
              { label: `Stop ${WAIT_CARD_SUBAGENT}` },
            ],
            WAIT_CARD_SUBAGENT,
          );
          const card = await session.waitForPane(
            (pane) =>
              pane.includes(title) &&
              pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
            30_000,
          );
          expect(card).not.toContain("Retry");
          expect(card).not.toContain("Sign in");
          // Enter answers the first option, Change model, and opens the picker.
          await session.sendKeys("Enter");
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.trim() === "┃ /model"),
            15_000,
          );
          await session.sendLiteral(picked);
          await session.waitForPane(
            (pane) => pane.split("\n").some((line) => line.trim() === `┃ /model ${picked}`),
            15_000,
          );
          await session.sendKeys("Enter");
          await session.waitForText(
            `${WAIT_CARD_SUBAGENT} continues with ${picked} (effort: default, speed: normal)`,
            25_000,
          );
          await until("the subagent's next request on the picked model", () => childCalls >= 2, 30_000);
          const done = await session.waitForPane(
            (pane) =>
              pane.includes("WAIT_CARD_MAIN_REPORT") &&
              pane.includes(`${WAIT_CARD_SUBAGENT} finished`) &&
              hasEmptyComposer(pane) &&
              turnSettled(pane),
            30_000,
          );
          expect(done).not.toContain(WAIT_CARD_TITLE_SUFFIX);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "missing model picker");
          const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
          expect(cards.length).toBeGreaterThan(0);
          const settled = cards.at(-1)!;
          assertCardBlock(settled, expected, "missing model picker card");
          const screen = screenAtFrame(context.tape, settled.index);
          expect(optionSelected(screen, "1) Change model")).toBe(true);
          assertNoCardLeft(frames, lastFrameWithText(frames, title).index, cardTokens(WAIT_CARD_SUBAGENT, title), "missing model picker card");
          const final = frames.at(-1)!;
          expect(final.grid.join("\n")).toContain(
            `${WAIT_CARD_SUBAGENT} continues with ${picked} (effort: default, speed: normal)`,
          );
          expect(final.grid.join("\n")).toContain("WAIT_CARD_MAIN_REPORT");

          const childRequests = context.requests.filter(
            (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_MISSING_PICK"),
          );
          expect(childRequests.map((request) => request.headers.get("ai-language-model-id"))).toEqual([
            MISSING_MODEL,
            picked,
          ]);
          const mainRequests = context.requests.filter((request) => isMainRequest(request.body));
          expect(mainRequests).toHaveLength(4);
          expect(context.requests).toHaveLength(6);
          expect(mainCalls).toBe(4);
          expect(childCalls).toBe(2);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: picked, type: "language", tags: ["tool-use"] },
            { id: MISSING_MODEL, type: "language", tags: ["tool-use"] },
          ],
        },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );

  test(
    "rapid Enters on the missing-model card keep the picker open with no new request, and one later Enter sends once",
    async () => {
      const missing = "google/not-in-catalog";
      const firstPick = FAKE_GATEWAY_MODEL;
      // EnterGuard.picker_window_ms reuses gesture_state.escape_clear_window_ms.
      const GUARD_WINDOW_MS = 500;
      let mainCalls = 0;
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return modelNotFound(missing);
            return text("rapid_child_done", "WAIT_CARD_RAPID_CHILD_DONE");
          }
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_rapid_card", "subagent", {
              request: { action: "message", agent: WAIT_CARD_SUBAGENT, message: "WAIT_CARD_RAPID_TASK" },
            });
          }
          if (mainCalls === 2) return text("rapid_main_2", "WAIT_CARD_RAPID_STARTED");
          if (mainCalls === 3) return text("rapid_main_3", "WAIT_CARD_RAPID_NOTE_REPLY");
          return text(`rapid_main_${mainCalls}`, "WAIT_CARD_RAPID_REPORT");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_RAPID");
          await session.waitForText("WAIT_CARD_RAPID_STARTED", 30_000);
          const title = `Model '${missing}' not found. What should fx do?`;
          const expected = cardBlock(
            153,
            [title],
            [
              { label: "Change model" },
              { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
              { label: `Stop ${WAIT_CARD_SUBAGENT}` },
            ],
            WAIT_CARD_SUBAGENT,
          );
          const cardOpen = async (what: string) => {
            const pane = await session.waitForPane(
              (value) => value.includes(title) && value.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
              30_000,
            );
            const rows = pane.replace(/\n$/, "").split("\n").map((line) => line.replace(/ +$/, ""));
            const titleRow = rows.findIndex((row) => row.includes(title));
            expect(titleRow, what).toBeGreaterThan(0);
            expect(rows.slice(titleRow - 1, titleRow - 1 + expected.length), what).toEqual(expected);
            expect(childCalls, `${what}: the child model did not change`).toBe(1);
          };
          const pickerStaysOpen = async (what: string) => {
            const pane = await session.waitForPane(
              (value) =>
                value.split("\n").some((line) => line.trim() === "┃ /model") ||
                value.includes(`${WAIT_CARD_SUBAGENT} continues with`) ||
                childCalls > 1,
              15_000,
            );
            expect(pane, `${what}: the picker stays open`).toContain("┃ /model");
            expect(pane, `${what}: the picker shows its first row`).toContain(firstPick);
            expect(pane, `${what}: no continuation runs`).not.toContain(`${WAIT_CARD_SUBAGENT} continues with`);
            expect(pane, `${what}: no card covers the picker`).not.toContain(WAIT_CARD_TITLE_SUFFIX);
            expect(childCalls, `${what}: the gateway got no new request`).toBe(1);
          };

          await cardOpen("missing-model card");
          // Two Enters in one instant.
          session.sendKeysImmediate(["Enter", "Enter"]);
          await pickerStaysOpen("Enter twice at once");
          await session.sendKeys("Escape");
          await cardOpen("card after closing the picker twice at once");

          // Two Enters 120 ms apart: the gap is the input under test.
          session.sendKeysImmediate(["Enter"]);
          await Bun.sleep(120);
          session.sendKeysImmediate(["Enter"]);
          await pickerStaysOpen("Enter twice 120 ms apart");
          await session.sendKeys("Escape");
          await cardOpen("card after closing the picker 120 ms apart");

          // Enter held down: many Enters in one input burst.
          session.sendKeysImmediate(Array.from({ length: 12 }, () => "Enter"));
          await pickerStaysOpen("Enter held down in a burst");

          // No event announces that the guard stopped dropping Enters: the
          // guard window is time alone, so real time must pass here. The
          // picker was already painted before this measurement.
          const pickerShownAt = Date.now();
          const elapsed = Date.now() - pickerShownAt;
          await Bun.sleep(Math.max(0, GUARD_WINDOW_MS + 300 - elapsed));
          expect(await session.capturePane()).toContain("┃ /model");
          await session.sendKeys("Enter");
          await session.waitForText(
            `${WAIT_CARD_SUBAGENT} continues with ${firstPick} (effort: default, speed: normal)`,
            25_000,
          );
          await until("the one deliberate request", () => childCalls >= 2, 30_000);
          const done = await session.waitForPane(
            (pane) =>
              pane.includes("WAIT_CARD_RAPID_REPORT") &&
              pane.includes(`${WAIT_CARD_SUBAGENT} finished`) &&
              hasEmptyComposer(pane) &&
              turnSettled(pane),
            30_000,
          );
          expect(done).not.toContain(WAIT_CARD_TITLE_SUFFIX);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-rapid-replay"));
          assertFramesFitTerminal(frames, "rapid Enter card");
          const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
          expect(cards.length).toBeGreaterThan(0);
          for (const frame of cards) assertCardBlock(frame, expected, "rapid Enter card");
          expect(frames.some((frame) => frame.grid.join("\n").includes("┃ /model"))).toBe(true);
          assertNoCardLeft(
            frames,
            lastFrameWithText(frames, title).index,
            cardTokens(WAIT_CARD_SUBAGENT, title),
            "rapid Enter card",
          );
          const childRequests = context.requests.filter(
            (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_RAPID_TASK"),
          );
          expect(childRequests.map((request) => request.headers.get("ai-language-model-id"))).toEqual([
            missing,
            firstPick,
          ]);
          expect(childCalls).toBe(2);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1", FX_MODEL: missing },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: "openai/gpt-5-mini", type: "language", tags: ["tool-use"] },
          ],
        },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );

  test(
    "a 400 that is not a missing model shows the exact five-option card, and Retry sends once",
    async () => {
      let mainCalls = 0;
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            if (childCalls === 1) return refused();
            return text("retry_child_done", "WAIT_CARD_RETRY_CHILD_DONE");
          }
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_retry_card", "subagent", {
              request: { action: "message", agent: WAIT_CARD_SUBAGENT, message: "WAIT_CARD_RETRY_TASK" },
            });
          }
          if (mainCalls === 2) return text("retry_main_2", "WAIT_CARD_RETRY_STARTED");
          if (mainCalls === 3) return text("retry_main_3", "WAIT_CARD_RETRY_NOTE_REPLY");
          return text(`retry_main_${mainCalls}`, "WAIT_CARD_RETRY_REPORT");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_RETRY");
          await session.waitForText("WAIT_CARD_RETRY_STARTED", 30_000);
          const title = "The provider rejected this request. What should fx do?";
          const expected = cardBlock(
            153,
            [title],
            [
              { label: "Retry" },
              { label: "Sign in" },
              { label: "Change model" },
              { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
              { label: `Stop ${WAIT_CARD_SUBAGENT}` },
            ],
            WAIT_CARD_SUBAGENT,
          );
          await session.waitForPane(
            (pane) =>
              pane.includes(title) &&
              pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
            30_000,
          );
          // The first option, Retry, is selected; Enter answers it once.
          await session.sendKeys("Enter");
          await until("Retry's single resend", () => childCalls >= 2, 30_000);
          const done = await session.waitForPane(
            (pane) =>
              pane.includes("WAIT_CARD_RETRY_REPORT") &&
              pane.includes(`${WAIT_CARD_SUBAGENT} finished`) &&
              hasEmptyComposer(pane) &&
              turnSettled(pane),
            30_000,
          );
          expect(done).not.toContain(WAIT_CARD_TITLE_SUFFIX);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "400 card");
          const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
          expect(cards.length).toBeGreaterThan(0);
          const settled = cards.at(-1)!;
          assertCardBlock(settled, expected, "400 card");
          const cardText = settled.grid.join("\n");
          expect(cardText).not.toContain("⚠");
          expect(cardText).not.toContain("▸");
          const screen = screenAtFrame(context.tape, settled.index);
          expect(optionSelected(screen, "1) Retry")).toBe(true);
          expect(optionSelected(screen, "2) Sign in")).toBe(false);
          assertNoCardLeft(frames, lastFrameWithText(frames, title).index, cardTokens(WAIT_CARD_SUBAGENT, title), "400 card");

          const childRequests = context.requests.filter(
            (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_RETRY_TASK"),
          );
          expect(childRequests).toHaveLength(2);
          expect(childCalls).toBe(2);
          expect(mainCalls).toBe(4);
          expect(context.requests).toHaveLength(6);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );

  test(
    "an expired sign-in puts its countdown in the description column of the Retry option",
    async () => {
      const issuer = startFakeIssuer({
        refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }),
      });
      try {
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) return unauthorized();
            if (!body.includes('"main_signin_card"')) {
              return toolCall("main_signin_card", "subagent", {
                request: {
                  action: "message",
                  agent: WAIT_CARD_SUBAGENT,
                  message: "WAIT_CARD_SIGNIN_TASK",
                },
              });
            }
            return text("signin_main_done", "WAIT_CARD_SIGNIN_MAIN_DONE");
          },
          async (session, context) => {
            await session.sendText("SWITCH_USER WAIT_CARD_SIGNIN");
            await session.waitForText("WAIT_CARD_SIGNIN_MAIN_DONE", 30_000);
            const title = "Sign-in expired. What should fx do?";
            const pane = await session.waitForPane(
              (value) =>
                value.includes(title) &&
                value.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`) &&
                value.includes("waiting "),
              30_000,
            );
            const retryPaneRow = pane.split("\n").find((line) => line.includes("1) Retry")) ?? "";
            expect(retryPaneRow.trimEnd()).toMatch(
              /^ {4}1\) Retry {25}waiting \d+s · (?:next try in \d+m \d{2}s|trying again)$/,
            );
            await session.sendKeys("Escape");
            await session.waitForPane((value) => !value.includes(WAIT_CARD_TITLE_SUFFIX), 15_000);
            await session.sendText("/quit");
            expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

            const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
            assertFramesFitTerminal(frames, "sign-in card");
            const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
            expect(cards.length).toBeGreaterThan(0);
            const settled = cards.at(-1)!;
            const card = cardBlockOf(settled);
            expect(card).not.toBeNull();
            const base = cardBlock(
              153,
              [title],
              [
                { label: "Retry" },
                { label: "Sign in" },
                { label: "Change model" },
                { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
                { label: `Stop ${WAIT_CARD_SUBAGENT}` },
              ],
              WAIT_CARD_SUBAGENT,
            );
            expect(card!.block.slice(0, 3)).toEqual(base.slice(0, 3));
            expect(card!.block[3]).toMatch(
              /^ {4}1\) Retry {25}waiting \d+s · (?:next try in \d+m \d{2}s|trying again)$/,
            );
            expect(card!.block.slice(4)).toEqual(base.slice(4));
            const cardText = settled.grid.join("\n");
            expect(cardText).not.toContain("⚠");
            expect(cardText).not.toContain("▸");
            const screen = screenAtFrame(context.tape, settled.index);
            expect(optionSelected(screen, "1) Retry")).toBe(true);
            assertNoCardLeft(frames, lastFrameWithText(frames, title).index, cardTokens(WAIT_CARD_SUBAGENT, title), "sign-in card");
          },
          (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"),
          true,
          {
            FX_RECORD_INPUT: "1",
            FX_DISABLE_KEYCHAIN: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            AI_GATEWAY_API_KEY: undefined,
          },
          { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
          "",
          false,
          false,
          WAIT_CARD_SIZE,
        );
      } finally {
        issuer.stop();
      }
    },
    TIMEOUT * 2,
  );

  test(
    "an expired sign-in with the selection moved down resets to the first option when its own retry gets a 404",
    async () => {
      const issuer = startFakeIssuer({
        refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }),
      });
      try {
        let mainCalls = 0;
        let childCalls = 0;
        await withFx(
          async (body) => {
            if (!isMainRequest(body)) {
              childCalls += 1;
              if (childCalls === 1) return unauthorized();
              return modelNotFound(FAKE_GATEWAY_MODEL);
            }
            mainCalls += 1;
            if (mainCalls === 1) {
              return toolCall("main_reset_card", "subagent", {
                request: { action: "message", agent: WAIT_CARD_SUBAGENT, message: "WAIT_CARD_RESET_TASK" },
              });
            }
            return text(`reset_main_${mainCalls}`, "WAIT_CARD_RESET_MAIN_DONE");
          },
          async (session, context) => {
            await session.sendText("SWITCH_USER WAIT_CARD_RESET");
            await session.waitForText("WAIT_CARD_RESET_MAIN_DONE", 30_000);
            const signInTitle = "Sign-in expired. What should fx do?";
            const rejectedTitle = `Model '${FAKE_GATEWAY_MODEL}' not found. What should fx do?`;
            await session.waitForPane(
              (pane) => pane.includes(signInTitle) && pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
              30_000,
            );
            // Move the selection down to Sign in (row 2).
            await session.sendKeys("Down");
            const moved = await session.waitForEscapes((escapes) => {
              const row = escapes.split("\n").find((line) => line.includes("2) Sign in"));
              return row !== undefined && row.includes("\x1b[1m") && row.includes("38;5;255");
            }, 10_000);
            const retryRow = moved.split("\n").find((line) => line.includes("1) Retry"));
            expect(retryRow).toBeDefined();
            expect(retryRow!).not.toContain("38;5;255");
            // The wait's own 3-minute sign-in poll resends without any key;
            // that retry gets the 404 model_not_found while the card stays open.
            const newCard = await session.waitForPane(
              (pane) =>
                pane.includes(rejectedTitle) &&
                pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`) &&
                !pane.includes("1) Retry") &&
                !pane.includes("2) Sign in"),
              200_000,
            );
            expect(newCard).toContain("1) Change model");
            // Before Esc the card itself shows the first option selected: the
            // moved sign-in selection did not stay on the second row.
            await session.waitForEscapes((escapes) => {
              const change = escapes.split("\n").find((line) => line.includes("1) Change model"));
              const open = escapes.split("\n").find((line) => line.includes(`2) Open ${WAIT_CARD_SUBAGENT}'s screen`));
              return change !== undefined && change.includes("38;5;255") && !change.includes("38;5;245") &&
                open !== undefined && open.includes("38;5;245") && !open.includes("38;5;255");
            }, 10_000);
            await session.sendKeys("Escape");
            await session.waitForPane((pane) => !pane.includes(WAIT_CARD_TITLE_SUFFIX), 15_000);
            await session.sendText("/quit");
            expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

            const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
            assertFramesFitTerminal(frames, "sign-in then 404 card");
            const signInCards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, signInTitle);
            expect(signInCards.length).toBeGreaterThan(0);
            const movedFrame = signInCards.at(-1)!;
            const movedScreen = screenAtFrame(context.tape, movedFrame.index);
            expect(optionSelected(movedScreen, "2) Sign in")).toBe(true);
            expect(optionSelected(movedScreen, "1) Retry")).toBe(false);

            const rejectedCards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, rejectedTitle);
            expect(rejectedCards.length).toBeGreaterThan(0);
            const settled = rejectedCards.at(-1)!;
            const expected = cardBlock(
              153,
              [rejectedTitle],
              [
                { label: "Change model" },
                { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
                { label: `Stop ${WAIT_CARD_SUBAGENT}` },
              ],
              WAIT_CARD_SUBAGENT,
            );
            assertCardBlock(settled, expected, "after sign-in retry gets 404");
            for (const frame of rejectedCards) {
              const resetScreen = screenAtFrame(context.tape, frame.index);
              expect(optionSelected(resetScreen, "1) Change model")).toBe(true);
              expect(optionSelected(resetScreen, `2) Open ${WAIT_CARD_SUBAGENT}'s screen`)).toBe(false);
            }
            // The wait's choices changed in place; the old rows are gone.
            const oldTokens = [signInTitle, "1) Retry", "2) Sign in"];
            const signInLast = lastFrameWithText(frames, signInTitle).index;
            const stillOld = frames.filter(
              (frame) =>
                frame.index > signInLast &&
                frame.index <= settled.index &&
                oldTokens.some((token) => frame.grid.join("\n").includes(token)),
            );
            expect(stillOld.map((frame) => frame.index)).toEqual([]);
            assertNoCardLeft(
              frames,
              lastFrameWithText(frames, rejectedTitle).index,
              cardTokens(WAIT_CARD_SUBAGENT, rejectedTitle),
              "after 404 card",
            );
            expect(childCalls).toBe(2);
            expect(
              context.requests.filter(
                (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_RESET_TASK"),
              ),
            ).toHaveLength(2);
          },
          (home) => writeFxLogin(home, issuer.issuerUrl, "seeded-token"),
          true,
          {
            FX_RECORD_INPUT: "1",
            FX_DISABLE_KEYCHAIN: "1",
            FX_NO_OPEN_BROWSER: "1",
            FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl,
            FX_TRACE_SCOPES: "input,host,recovery",
            AI_GATEWAY_API_KEY: undefined,
          },
          { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
          "",
          false,
          false,
          WAIT_CARD_SIZE,
        );
      } finally {
        issuer.stop();
      }
    },
    TIMEOUT * 4,
  );

  test(
    "Esc on the card cancels the subagent's turn, main's turn goes on, and the draft typed before the card comes back",
    async () => {
      const childGate = held();
      const mainGate = held();
      let mainCalls = 0;
      let childCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            childCalls += 1;
            await childGate.promise;
            return refused();
          }
          mainCalls += 1;
          if (mainCalls === 1) {
            return toolCall("main_esc_card", "subagent", {
              request: { action: "message", agent: WAIT_CARD_SUBAGENT, message: "WAIT_CARD_ESC_TASK" },
            });
          }
          if (mainCalls === 2) {
            await mainGate.promise;
            return text("esc_main_done", "WAIT_CARD_ESC_MAIN_DONE");
          }
          return text(`esc_main_${mainCalls}`, "WAIT_CARD_ESC_AFTER_REPORT");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_ESC");
          await until("the subagent's held request", () => childCalls >= 1, 30_000);
          await until("main's running turn", () => mainCalls >= 2, 30_000);
          await session.sendLiteral("WAIT_CARD_ESC_DRAFT");
          await session.waitForPane((pane) => composerContains(pane, "WAIT_CARD_ESC_DRAFT"), 15_000);
          childGate.release();
          await openHeldCard(session, WAIT_CARD_SUBAGENT, "WAIT_CARD_ESC_DRAFT");
          const title = "The provider rejected this request. What should fx do?";
          await session.waitForPane(
            (pane) => pane.includes(title) && pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
            30_000,
          );
          await session.sendKeys("Escape");
          const after = await session.waitForPane(
            (pane) =>
              !pane.includes(WAIT_CARD_TITLE_SUFFIX) &&
              composerContains(pane, "WAIT_CARD_ESC_DRAFT"),
            30_000,
          );
          expect(after).not.toContain(`Open ${WAIT_CARD_SUBAGENT}'s screen`);
          mainGate.release();
          await session.waitForPane(
            (pane) =>
              pane.includes("WAIT_CARD_ESC_MAIN_DONE") &&
              pane.includes("WAIT_CARD_ESC_DRAFT") &&
              turnSettled(pane),
            30_000,
          );
          await session.sendKeys("C-u");
          await session.waitForPane(
            (pane) => !composerContains(pane, "WAIT_CARD_ESC_DRAFT") && turnSettled(pane),
            30_000,
          );
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "Esc card");
          const cards = cardFramesWith(frames, WAIT_CARD_SUBAGENT, title);
          expect(cards.length).toBeGreaterThan(0);
          const settled = cards.at(-1)!;
          const expected = cardBlock(
            153,
            [title],
            [
              { label: "Retry" },
              { label: "Sign in" },
              { label: "Change model" },
              { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
              { label: `Stop ${WAIT_CARD_SUBAGENT}` },
            ],
            WAIT_CARD_SUBAGENT,
          );
          assertCardBlock(settled, expected, "Esc card");
          const closedAt = lastFrameWithText(frames, title).index;
          const askerToken = `${WAIT_CARD_SUBAGENT}${WAIT_CARD_ASKER_SUFFIX}`;
          assertNoCardLeft(frames, closedAt, cardTokens(WAIT_CARD_SUBAGENT, title).filter((t) => t !== askerToken), "Esc card");
          const afterFrames = frames.filter((frame) => frame.index > closedAt);
          // While the child's cancel drains, the held-draft footer may briefly show `<name> asks · main · ctrl+x`,
          // never a card hint row, and it must be gone by the end.
          for (const frame of afterFrames) {
            expect(frame.grid.some((row) => row.includes(askerToken) && !row.includes("ctrl+x"))).toBe(false);
          }
          expect(afterFrames.at(-1)!.grid.join("\n")).not.toContain(askerToken);
          expect(afterFrames.some((frame) => frame.grid.join("\n").includes(`${WAIT_CARD_SUBAGENT} was cancelled`))).toBe(true);
          expect(afterFrames.some((frame) => frame.grid.join("\n").includes("WAIT_CARD_ESC_DRAFT"))).toBe(true);
          expect(afterFrames.at(-1)!.grid.join("\n")).toContain("WAIT_CARD_ESC_MAIN_DONE");
          expect(childCalls).toBe(1);
          expect(
            context.requests.filter(
              (request) => !isMainRequest(request.body) && request.body.includes("WAIT_CARD_ESC_TASK"),
            ),
          ).toHaveLength(1);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );

  test(
    "two waiting subagents show one card after the other, and nothing of the first stays",
    async () => {
      const askerGate = held();
      const laterGate = held();
      let askerCalls = 0;
      let laterCalls = 0;
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) {
            if (userTexts(body).some((text) => text.includes("WAIT_CARD_TWO_ASKER"))) {
              askerCalls += 1;
              await askerGate.promise;
              return refused();
            }
            laterCalls += 1;
            await laterGate.promise;
            return refused();
          }
          if (!body.includes('"main_two_asker"')) {
            return messageSteps([
              { id: "main_two_asker", agent: "asker", message: "WAIT_CARD_TWO_ASKER" },
              { id: "main_two_later", agent: "later", message: "WAIT_CARD_TWO_LATER" },
            ]);
          }
          return text("two_main_done", "WAIT_CARD_TWO_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_TWO");
          await until("both subagents waiting", () => askerCalls >= 1 && laterCalls >= 1, 30_000);
          await session.waitForText("WAIT_CARD_TWO_MAIN_DONE", 30_000);
          const title = "The provider rejected this request. What should fx do?";
          const askerExpected = cardBlock(
            153,
            [title],
            [
              { label: "Retry" },
              { label: "Sign in" },
              { label: "Change model" },
              { label: "Open asker's screen" },
              { label: "Stop asker" },
            ],
            "asker",
          );
          const laterExpected = cardBlock(
            153,
            [title],
            [
              { label: "Retry" },
              { label: "Sign in" },
              { label: "Change model" },
              { label: "Open later's screen" },
              { label: "Stop later" },
            ],
            "later",
          );
          askerGate.release();
          const first = await session.waitForPane(
            (pane) =>
              pane.includes(title) &&
              pane.includes("Open asker's screen") &&
              pane.includes("asker asks"),
            30_000,
          );
          expect(first).not.toContain("Open later's screen");
          expect(first).not.toContain("later asks");
          laterGate.release();
          await session.sendKeys("Escape");
          const second = await session.waitForPane(
            (pane) =>
              pane.includes(title) &&
              pane.includes("Open later's screen") &&
              pane.includes("later asks"),
            30_000,
          );
          expect(second).not.toContain("Open asker's screen");
          expect(second).not.toContain("asker asks");
          await session.sendKeys("Escape");
          await session.waitForPane(
            (pane) => !pane.includes(WAIT_CARD_TITLE_SUFFIX) && pane.includes("later was cancelled"),
            30_000,
          );
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "two waiters");
          const askerCards = cardFramesWith(frames, "asker");
          const laterCards = cardFramesWith(frames, "later");
          expect(askerCards.length).toBeGreaterThan(0);
          expect(laterCards.length).toBeGreaterThan(0);
          const firstFrame = askerCards.at(-1)!;
          const secondFrame = laterCards.at(-1)!;
          assertCardBlock(firstFrame, askerExpected, "first waiter card");
          assertCardBlock(secondFrame, laterExpected, "second waiter card");
          expect(firstFrame.grid.join("\n")).not.toContain("later asks");
          expect(firstFrame.grid.join("\n")).not.toContain("Open later's screen");
          const secondShown = frames.find((frame) => frame.grid.join("\n").includes("Open later's screen"));
          expect(secondShown).toBeDefined();
          assertNoCardLeft(
            frames,
            secondShown!.index - 1,
            ["Open asker's screen", "Stop asker", "asker asks"],
            "first waiter closed",
          );
          assertNoCardLeft(
            frames,
            lastFrameWithText(frames, title).index,
            [...cardTokens("asker", title), ...cardTokens("later", title)],
            "second waiter closed",
          );
          expect(askerCalls).toBe(1);
          expect(laterCalls).toBe(1);
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        { models: [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );

  test(
    "a resize while the missing-model card is open redraws it exactly at 153, 80, and 40 columns",
    async () => {
      await withFx(
        async (body) => {
          if (!isMainRequest(body)) return modelNotFound(MISSING_MODEL);
          if (!body.includes('"main_resize_card"')) {
            return toolCall("main_resize_card", "subagent", {
              request: {
                action: "message",
                agent: WAIT_CARD_SUBAGENT,
                model: MISSING_MODEL,
                message: "WAIT_CARD_RESIZE_TASK",
              },
            });
          }
          return text("resize_main_done", "WAIT_CARD_RESIZE_MAIN_DONE");
        },
        async (session, context) => {
          await session.sendText("SWITCH_USER WAIT_CARD_RESIZE");
          await session.waitForText("WAIT_CARD_RESIZE_MAIN_DONE", 30_000);
          const title = `Model '${MISSING_MODEL}' not found. What should fx do?`;
          const options = [
            { label: "Change model" },
            { label: `Open ${WAIT_CARD_SUBAGENT}'s screen` },
            { label: `Stop ${WAIT_CARD_SUBAGENT}` },
          ];
          const expected153 = cardBlock(153, [title], options, WAIT_CARD_SUBAGENT);
          const expected80 = cardBlock(80, [title], options, WAIT_CARD_SUBAGENT);
          const expected40 = cardBlock(
            40,
            [`Model '${MISSING_MODEL}'`, "not found. What should fx do?"],
            options,
          );
          await session.waitForPane(
            (pane) => pane.includes(title) && pane.includes(`Open ${WAIT_CARD_SUBAGENT}'s screen`),
            30_000,
          );
          await session.resizeWindow(80, 39);
          const pane80 = await session.waitForPane(
            (pane) =>
              pane.split("\n").some((line) => line.trim() === dividerRow(80)) &&
              pane.includes(WAIT_CARD_TITLE_SUFFIX) &&
              pane.includes(`Stop ${WAIT_CARD_SUBAGENT}`),
            30_000,
          );
          const paneRows80 = pane80.replace(/\n$/, "").split("\n").map((line) => line.replace(/ +$/, ""));
          const paneTitle80 = paneRows80.findIndex((row) => row.includes(WAIT_CARD_TITLE_SUFFIX));
          expect(paneTitle80).toBeGreaterThan(0);
          expect(paneRows80.slice(paneTitle80 - 1, paneTitle80 - 1 + expected80.length)).toEqual(expected80);
          await session.resizeWindow(40, 39);
          const pane40 = await session.waitForPane(
            (pane) =>
              pane.split("\n").some((line) => line.trim() === dividerRow(40)) &&
              pane.includes(WAIT_CARD_TITLE_SUFFIX) &&
              pane.includes(`Stop ${WAIT_CARD_SUBAGENT}`),
            30_000,
          );
          const paneRows40 = pane40.replace(/\n$/, "").split("\n").map((line) => line.replace(/ +$/, ""));
          const paneTitle40 = paneRows40.findIndex((row) => row.includes(WAIT_CARD_TITLE_SUFFIX));
          expect(paneTitle40).toBeGreaterThan(1);
          expect(paneRows40.slice(paneTitle40 - 2, paneTitle40 - 2 + expected40.length)).toEqual(expected40);
          await session.sendKeys("Escape");
          await session.waitForPane((pane) => !pane.includes(WAIT_CARD_TITLE_SUFFIX), 15_000);
          await session.sendText("/quit");
          expect(await session.waitForSessionEnd(TIMEOUT)).toBe(true);

          const frames = replayFrames(context.tape, join(context.home, "wait-card-replay"));
          assertFramesFitTerminal(frames, "resized card");
          const cardFramesAt = (cols: number) =>
            frames.filter(
              (frame) =>
                frame.kind === "stdout" &&
                frame.cols === cols &&
                frame.grid.some((row) => row.includes(WAIT_CARD_TITLE_SUFFIX)),
            );
          const at153 = cardFramesAt(153);
          const at80 = cardFramesAt(80);
          const at40 = cardFramesAt(40);
          expect(at153.length).toBeGreaterThan(0);
          expect(at80.length).toBeGreaterThan(0);
          expect(at40.length).toBeGreaterThan(0);
          const f153 = at153.at(-1)!;
          const f80 = at80.at(-1)!;
          const f40 = at40.at(-1)!;
          expect(f153.index).toBeLessThan(f80.index);
          expect(f80.index).toBeLessThan(f40.index);
          assertCardBlock(f153, expected153, "card at 153 columns");
          assertCardBlock(f80, expected80, "card at 80 columns");
          assertCardBlock(f40, expected40, "card at 40 columns");
          for (const [width, frame] of [[153, f153], [80, f80], [40, f40]] as const) {
            const screen = screenAtFrame(context.tape, frame.index);
            expect(optionSelected(screen, "1) Change model")).toBe(true);
            expect(optionSelected(screen, `2) Open ${WAIT_CARD_SUBAGENT}'s screen`)).toBe(false);
          }
          assertNoCardLeft(
            frames,
            lastFrameWithText(frames, WAIT_CARD_TITLE_SUFFIX).index,
            cardTokens(WAIT_CARD_SUBAGENT, title),
            "resized card",
          );
        },
        undefined,
        true,
        { FX_RECORD_INPUT: "1" },
        {
          models: [
            { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
            { id: MISSING_MODEL, type: "language", tags: ["tool-use"] },
          ],
        },
        "",
        false,
        false,
        WAIT_CARD_SIZE,
      );
    },
    TIMEOUT * 2,
  );
});
